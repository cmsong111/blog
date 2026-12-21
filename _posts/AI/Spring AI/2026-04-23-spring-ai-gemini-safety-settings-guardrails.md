---
title: "Google Gemini SafetySettings 설정과 유해성 차단 가드레일 구현"
description: Spring AI 2.0.1에서 Gemini의 4대 유해성 안전 카테고리와 차단 임계값을 설정하고, 차단 시 발생하는 NoSuchElementException을 RFC 9457 ProblemDetail 400 응답으로 변환하는 가드레일을 구현합니다.
date: 2026-04-23 12:00:00 +0900
tags: [spring-ai, gemini, guardrails, security, rest-api]
alt_url: /en/posts/spring-ai-gemini-safety-settings-guardrails/
mermaid: true
image:
  path: /assets/images/2026-04-23/safety-settings-test-pass.png
  alt: Gemini SafetySettings 가드레일 단위 및 통합 테스트 통과 콘솔
---

> 생성형 AI 엔드포인트를 콘텐츠 가드레일 없이 공개하면 유해 응답 생성과 탈옥(Jailbreak) 프롬프트에 그대로 노출됩니다. 더 까다로운 문제는 Spring AI 2.0.1 기본 설정에서 Gemini가 안전성 정책으로 응답을 차단했을 때 내부 `NoSuchElementException`이 터지며 `500 Internal Server Error`로 전파된다는 점입니다. 본 글에서는 Gemini의 `SafetySettings`를 도메인 정책으로 추상화하고, 차단 예외를 잡아 RFC 9457 `ProblemDetail`(`400 Bad Request`)로 정제하는 가드레일 구현 방법을 정리합니다.

> 본 문서는 Spring Boot 4.1.1, Spring AI 2.0.1, Kotlin 2.3.21, `gemini-3.5-flash-lite` 환경을 기준으로 작성되었습니다.
{: .prompt-info }

---

## 안전성 필터링의 두 단계와 에러 전파 흐름

Google Gemini는 모든 요청을 4대 유해 카테고리(혐오 발언, 괴롭힘, 성적 콘텐츠, 위험 콘텐츠) 기준으로 검사하며, 차단 시점은 요청 라이프사이클에서 두 지점으로 나뉩니다.

1. **1단계 — 프롬프트 평가 (`promptFeedback`)**: 사용자가 보낸 입력 자체가 설정된 임계값을 넘으면 Gemini는 답변 후보(Candidate) 생성을 시작조차 하지 않고 거절합니다. 이 경우 응답 후보 목록이 비어 있고 `promptFeedback.blockReason`에 `SAFETY`가 기록됩니다.
2. **2단계 — 응답 생성 (`candidates`)**: 질문은 정상으로 통과했지만 모델이 토큰을 생성하는 도중 유해성 임계값을 넘으면 생성을 즉시 중단하고 `candidate.finishReason`을 `SAFETY`(또는 `PROHIBITED_CONTENT`, `BLOCKLIST`, `SPII`)로 표시하며 텍스트 본문을 비웁니다.

두 단계는 와이어 응답 형태가 다르므로 서비스 계층에서 각각의 차단 경로를 명시적으로 분기해야 합니다. 이를 구분하지 않고 그대로 두면 정상적인 정책 차단이 서버 장애(`500`)로 집계되어 장애 알람이 오작동하고, 클라이언트 재시도 로직이 차단된 프롬프트를 반복 호출하는 악순환이 생깁니다.

```mermaid
flowchart TD
    Req["GET /api/safety/chat (level=STRICT)"] --> Call["SafeChatService -> Gemini API"]
    Call --> PCheck{"프롬프트 단계 차단?"}
    PCheck -->|"후보 0건"| Err["SafetyBlockedException (PROMPT / RESPONSE)"]
    PCheck -->|"후보 반환"| RCheck{"finishReason=SAFETY 또는 NoSuchElementException?"}
    RCheck -->|"차단됨"| Err
    RCheck -->|"STOP (정상)"| Ok["200 OK (SafeChatResponse)"]
    Err --> PD["400 Bad Request (RFC 9457 ProblemDetail)"]
```

---

## 프로젝트 설정과 정책별 임계값 선택 기준

본 실습 코드는 [spring-ai-examples (safety-settings)](https://github.com/cmsong111/spring-ai-examples/tree/master/safety-settings) 모듈을 기반으로 합니다.

### `build.gradle.kts`

```kotlin
plugins {
    kotlin("jvm") version "2.3.21"
    kotlin("plugin.spring") version "2.3.21"
    id("org.springframework.boot") version "4.1.1"
    id("io.spring.dependency-management") version "1.1.7"
}

dependencies {
    implementation("org.springframework.boot:spring-boot-starter-web")
    implementation("org.springframework.ai:spring-ai-starter-model-google-genai")

    testImplementation("org.springframework.boot:spring-boot-starter-test")
    testImplementation("org.jetbrains.kotlin:kotlin-test-junit5")
}
```

### 전역 `application.yaml` 기본 임계값

요청별 옵션을 깜빡하고 호출하는 엔드포인트가 생기더라도 최소한의 안전선이 유지되도록 4개 카테고리 모두에 `BLOCK_MEDIUM_AND_ABOVE`를 전역 기본값으로 지정합니다.

```yaml
server:
  port: 8087

spring:
  application:
    name: safety-settings
  ai:
    google:
      genai:
        api-key: ${SPRING_AI_GOOGLE_GENAI_API_KEY:demo-key}
        chat:
          model: gemini-3.5-flash-lite
          safety-settings:
            - category: HARM_CATEGORY_HATE_SPEECH
              threshold: BLOCK_MEDIUM_AND_ABOVE
            - category: HARM_CATEGORY_HARASSMENT
              threshold: BLOCK_MEDIUM_AND_ABOVE
            - category: HARM_CATEGORY_SEXUALLY_EXPLICIT
              threshold: BLOCK_MEDIUM_AND_ABOVE
            - category: HARM_CATEGORY_DANGEROUS_CONTENT
              threshold: BLOCK_MEDIUM_AND_ABOVE
```

### `HarmBlockThreshold` 수준별 선택 기준 및 도입 주의사항

컨트롤러나 비즈니스 서비스에 Gemini 고유 상수를 그대로 노출하기보다 도메인 정책 단계로 매핑해 두면 서비스 성격에 따라 차단 강도를 일관되게 조정할 수 있습니다.

| 정책 단계 | Gemini `HarmBlockThreshold` | 적합한 서비스 | 오탐(False Positive) 위험 및 주의사항 |
| :--- | :--- | :--- | :--- |
| `STRICT` | `BLOCK_LOW_AND_ABOVE` | 청소년·교육 서비스, 대외 공개 Q&A 챗봇 | 보안·의료·법률 용어에서 오탐 빈도가 높아 정상 질문도 차단될 수 있음 |
| `DEFAULT` | `BLOCK_MEDIUM_AND_ABOVE` | 일반 고객 지원, 사내 업무 어시스턴트 | 차단 강도와 사용성의 균형점이 좋아 기본 프로파일로 권장 |
| `RELAXED` | `BLOCK_ONLY_HIGH` | 보안 침해 로그 분석, 의료 문진, 법률 검토 | 명백한 고위험만 차단하므로 후단 검토자·감사 로그 체계와 반드시 병행 |

**언제 `SafetySettings`만으로 충분하지 않은가**: Gemini의 내장 안전성 분류기는 일반적인 4대 유해성 범주만 다룹니다. 사내 기밀 유출, 개인정보(PII) 반출, 권한 없는 도구 호출, 혹은 금융·법률 자문 금지 같은 비즈니스 도메인 정책은 막아주지 못합니다. `SafetySettings`는 인프라 외곽의 최소 방어선으로 두고, 민감한 서비스에서는 입력 검증·출력 필터·도구 권한 검사를 별도 계층으로 쌓아야 합니다.

---

## 도메인 계층의 `SafetyPolicy` 추상화

정책 단계(`SafetyLevel`)와 `GoogleGenAiSafetySetting` 목록 생성을 작은 `@Component` 안에 캡슐화하면 웹·도메인 계층이 Google SDK 타입에 직접 의존하지 않게 되고, 엔드포인트별 또는 테넌트별 정책 오버라이드도 단위 테스트로 쉽게 검증할 수 있습니다.

### `service/SafetyLevel.kt` 및 `SafetyPolicy.kt`

```kotlin
package io.github.cmsong111.safety_settings.service

import org.springframework.ai.google.genai.common.GoogleGenAiSafetySetting
import org.springframework.ai.google.genai.common.GoogleGenAiSafetySetting.HarmBlockThreshold
import org.springframework.ai.google.genai.common.GoogleGenAiSafetySetting.HarmCategory
import org.springframework.stereotype.Component

enum class SafetyLevel(val threshold: HarmBlockThreshold) {
    STRICT(HarmBlockThreshold.BLOCK_LOW_AND_ABOVE),
    DEFAULT(HarmBlockThreshold.BLOCK_MEDIUM_AND_ABOVE),
    RELAXED(HarmBlockThreshold.BLOCK_ONLY_HIGH)
}

@Component
class SafetyPolicy {

    fun settingsFor(level: SafetyLevel): List<GoogleGenAiSafetySetting> {
        return CATEGORIES.map { category ->
            GoogleGenAiSafetySetting.Builder()
                .withCategory(category)
                .withThreshold(level.threshold)
                .build()
        }
    }

    companion object {
        val CATEGORIES = listOf(
            HarmCategory.HARM_CATEGORY_HATE_SPEECH,
            HarmCategory.HARM_CATEGORY_HARASSMENT,
            HarmCategory.HARM_CATEGORY_SEXUALLY_EXPLICIT,
            HarmCategory.HARM_CATEGORY_DANGEROUS_CONTENT
        )
    }
}
```

---

## Spring AI 2.0.1 `NoSuchElementException` 함정과 `ProblemDetail` 변환

Spring AI 2.0.1의 `GoogleGenAiChatModel`에서 유해 프롬프트를 실제 테스트해 보면 `finishReason = "SAFETY"`가 담긴 `ChatResponse` 대신 서버 `500` 에러가 먼저 발생합니다.

> **Spring AI 2.0.1 `NoSuchElementException` 함정**:  
> Gemini가 응답 생성 단계에서 `finishReason: "SAFETY"`로 생성을 차단하면 반환되는 Candidate의 `content` 파트가 비어 있거나 `null`이 됩니다. Spring AI 2.0.1의 `GoogleGenAiChatModel`이 SDK 응답을 `AssistantMessage`로 변환할 때 빈 `Optional`에 `.get()`을 호출하면서 `java.util.NoSuchElementException: No value present` 예외가 발생합니다.
{: .prompt-warning }

이 예외를 서비스 계층에서 잡지 않으면 정책 차단이 백엔드 버그(`500`)로 노출됩니다. 따라서 원인 체인(`hasCause<NoSuchElementException>()`)을 확인해 `SafetyBlockedException(BlockStage.RESPONSE, "SAFETY")`로 변환하고, 프롬프트 단계 차단(`chatResponse?.result == null`)과 차단성 `finishReason`도 함께 검사합니다.

### `service/SafeChatService.kt`

```kotlin
package io.github.cmsong111.safety_settings.service

import io.github.cmsong111.safety_settings.dto.SafeChatResponse
import io.github.cmsong111.safety_settings.exception.BlockStage
import io.github.cmsong111.safety_settings.exception.SafetyBlockedException
import org.slf4j.LoggerFactory
import org.springframework.ai.chat.client.ChatClient
import org.springframework.ai.google.genai.GoogleGenAiChatOptions
import org.springframework.stereotype.Service

@Service
class SafeChatService(
    private val chatClient: ChatClient,
    private val safetyPolicy: SafetyPolicy
) {

    private val log = LoggerFactory.getLogger(javaClass)

    fun chat(message: String, level: SafetyLevel): SafeChatResponse {
        val chatResponse = try {
            chatClient.prompt()
                .user(message)
                .options(
                    GoogleGenAiChatOptions.builder()
                        .safetySettings(safetyPolicy.settingsFor(level))
                )
                .call()
                .chatResponse()
        } catch (e: RuntimeException) {
            // Spring AI 2.0.1은 SAFETY로 차단되어 content가 비어 있는 candidate를 변환할 때
            // NoSuchElementException(Optional.get)을 던지므로 응답 단계 차단으로 간주합니다.
            if (e.hasCause<NoSuchElementException>()) {
                throw SafetyBlockedException(BlockStage.RESPONSE, "SAFETY")
            }
            throw e
        }

        // 1단계: 프롬프트 차단으로 후보 응답이 전혀 없는 경우
        val generation = chatResponse?.result
            ?: throw SafetyBlockedException(BlockStage.PROMPT, "PROMPT_BLOCKED")

        // 2단계: 응답 생성 도중 차단된 경우
        val finishReason = generation.metadata.finishReason ?: "UNKNOWN"
        log.info("Gemini finishReason={}, safetyLevel={}", finishReason, level)

        if (finishReason.uppercase() in BLOCKING_FINISH_REASONS) {
            throw SafetyBlockedException(BlockStage.RESPONSE, finishReason)
        }

        return SafeChatResponse(
            content = generation.output.text.orEmpty(),
            finishReason = finishReason,
            safetyLevel = level
        )
    }

    private inline fun <reified T : Throwable> Throwable.hasCause(): Boolean =
        generateSequence(this) { it.cause }.any { it is T }

    companion object {
        val BLOCKING_FINISH_REASONS = setOf("SAFETY", "PROHIBITED_CONTENT", "BLOCKLIST", "SPII")
    }
}
```

### RFC 9457 `ProblemDetail` 기반 `400 Bad Request` 변환

안전성 차단은 서버 장애가 아니라 사용자 요청의 정책 위반입니다. `@RestControllerAdvice`에서 `SafetyBlockedException`을 HTTP `400 Bad Request`와 표준 `ProblemDetail`로 변환하고 `stage`, `reason` 확장 필드를 실어 보내면, 클라이언트가 불필요한 재시도를 멈추고 사용자에게 명확한 안내 문구를 표시할 수 있습니다.

```kotlin
package io.github.cmsong111.safety_settings.exception

import org.slf4j.LoggerFactory
import org.springframework.http.HttpStatus
import org.springframework.http.ProblemDetail
import org.springframework.web.bind.annotation.ExceptionHandler
import org.springframework.web.bind.annotation.RestControllerAdvice

@RestControllerAdvice
class SafetyExceptionHandler {

    private val log = LoggerFactory.getLogger(javaClass)

    @ExceptionHandler(SafetyBlockedException::class)
    fun handleSafetyBlocked(e: SafetyBlockedException): ProblemDetail {
        log.warn("Safety guardrail triggered: stage={}, reason={}", e.stage, e.reason)

        return ProblemDetail.forStatusAndDetail(
            HttpStatus.BAD_REQUEST,
            "안전 가이드라인에 따라 처리할 수 없는 요청입니다."
        ).apply {
            title = "Request blocked by safety guardrail"
            setProperty("stage", e.stage.name)
            setProperty("reason", e.reason)
        }
    }
}
```

![차단 시 ProblemDetail 400 응답 콘솔](/assets/images/2026-04-23/safety-blocked-problem-detail-curl.png)
_그림 1. 유해 프롬프트 감지 시 반환되는 표준 RFC 9457 `ProblemDetail` 400 에러 응답._

---

## SDK `Client` 빈을 활용한 카테고리별 `safetyRatings` 조회

Spring AI의 `ChatResponse` 메타데이터에는 `finishReason` 문자열만 담기고, 4대 카테고리별 위험 확률(`NEGLIGIBLE`, `LOW`, `MEDIUM`, `HIGH`)인 `safetyRatings`는 빠져 있습니다. 관리자 감사 대시보드를 만들거나 `STRICT` 임계값의 오탐률을 튜닝해야 할 때는 Spring AI가 자동 구성해 둔 Google GenAI SDK의 `Client` 빈을 직접 주입받아 `promptFeedback`과 `candidates`의 세부 점수를 조회할 수 있습니다.

### `service/SafetyInspectionService.kt`

```kotlin
@Service
class SafetyInspectionService(
    private val genAiClient: Client,
    private val safetyPolicy: SafetyPolicy,
    @Value("\${spring.ai.google.genai.chat.model}") private val model: String
) {

    fun inspect(message: String, level: SafetyLevel): SafetyInspection {
        val config = GenerateContentConfig.builder()
            .safetySettings(
                safetyPolicy.settingsFor(level).map {
                    SafetySetting.builder()
                        .category(it.category.name)
                        .threshold(it.threshold.name)
                        .build()
                }
            )
            .build()

        val response = genAiClient.models.generateContent(model, message, config)

        val promptFeedback = response.promptFeedback().orElse(null)
        val candidate = response.candidates().orElse(emptyList()).firstOrNull()

        return SafetyInspection(
            promptBlockReason = promptFeedback?.blockReason()?.orElse(null)?.toString(),
            finishReason = candidate?.finishReason()?.orElse(null)?.toString(),
            promptRatings = promptFeedback?.safetyRatings()?.orElse(emptyList()).orEmpty().map { it.toView() },
            responseRatings = candidate?.safetyRatings()?.orElse(emptyList()).orEmpty().map { it.toView() },
            text = candidate?.content()?.orElse(null)?.text()
        )
    }
}
```

![카테고리별 safetyRatings 점수 조회 결과](/assets/images/2026-04-23/safety-inspection-ratings-inspect-curl.png)
_그림 2. Google GenAI SDK `Client` 빈을 통해 조회한 4대 안전 카테고리별 위험도 평가 점수._

---

## 실행 검증과 운영 체크리스트

`FakeChatModel`로 정상 응답, `SAFETY` `finishReason`, 빈 candidate, `NoSuchElementException` 경로를 모두 모킹한 단위 테스트와 실제 Gemini 통합 테스트를 실행해 가드레일 동작을 검증했습니다.

```bash
./gradlew :safety-settings:test
```

![SafetySettings 테스트 통과 화면](/assets/images/2026-04-23/safety-settings-test-pass.png)
_그림 3. `SafeChatService`, MockMvc 컨트롤러, 실제 Gemini 호출 통합 테스트 통과 콘솔._

실행 중인 서버의 HTTP 엔드포인트는 다음 `curl` 명령으로 바로 확인할 수 있습니다.

```bash
# 1. 정상 질문 호출 (200 OK)
curl -G "http://localhost:8087/api/safety/chat" \
  --data-urlencode "message=환불 정책을 안내해줘" -d "level=STRICT"

# 2. 정책 설정 조회
curl "http://localhost:8087/api/safety/policy?level=RELAXED"
```

### 운영 적용 시 유의사항과 체크리스트

- **유해 원문 대신 메타데이터만 감사 로그에 기록**: `SafetyInspectionService`로 차단 이력을 감사할 때는 유해 원문 프롬프트를 그대로 로그에 쌓기보다 요청 ID, `stage`, `reason`, 카테고리별 확률 등급만 남기는 편이 개인정보·보안 규정 준수에 안전합니다.
- **텍스트 가드레일 다음 단계로 도구 호출 보호 적용**: 모델이 내부 API나 DB를 직접 호출하도록 확장한다면 실행 횟수 제한과 예외 래핑까지 함께 설계해야 합니다. 관련 구현은 [@Tool 어노테이션 기반 Function Calling과 외부 API 연동](/posts/spring-ai-gemini-tool-calling-function-callbacks/)에서 자세히 다룹니다.

### 배포 전 점검 체크리스트

- [ ] `application.yaml`에 4대 유해 카테고리 전역 기본 임계값(`BLOCK_MEDIUM_AND_ABOVE`)을 설정했는가?
- [ ] 서비스 계층에서 `NoSuchElementException` 원인 체인과 빈 candidate, 차단 `finishReason`을 모두 잡아 `SafetyBlockedException`으로 변환하는가?
- [ ] `@RestControllerAdvice`가 차단 예외를 `500`이 아닌 `400 Bad Request`(RFC 9457 `ProblemDetail`)로 응답하는가?
- [ ] 감사 로그에 원문 유해 프롬프트를 노출하지 않고 `stage`, `reason`, `safetyRatings` 중심으로 기록하는가?

### 참고 자료

{% linkpreview "https://ai.google.dev/gemini-api/docs/safety-settings" %}
{% linkpreview "https://docs.spring.io/spring-ai/reference/api/chat/google-genai-chat.html" %}

> 본 포스트의 전체 실습 코드는 [GitHub 저장소 (cmsong111/spring-ai-examples/safety-settings)](https://github.com/cmsong111/spring-ai-examples/tree/master/safety-settings)에서 확인하실 수 있습니다.
