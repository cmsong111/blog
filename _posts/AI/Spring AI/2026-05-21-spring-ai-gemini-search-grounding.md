---
title: "Google Search Grounding을 활용한 Gemini 실시간 웹 검색 및 출처 메타데이터 연동"
description: Spring AI 2.0.1에서 Gemini의 Google Search Grounding을 활성화하여 실시간 웹 검색 기반의 최신 정보를 답변에 반영하고, 출처 URL·검색 쿼리·인용 메타데이터를 정밀하게 추출하는 아키텍처를 구현합니다.
date: 2026-05-21 12:00:00 +0900
tags: [spring-ai, gemini, search-grounding]
alt_url: /en/posts/spring-ai-gemini-search-grounding/
mermaid: true
image:
  path: /assets/images/2026-05-21/search-grounding-test-pass.png
  alt: Google Search Grounding 단위 및 통합 테스트 통과 콘솔
---

> 최신 웹 정보(환율, 주가, 법령 개정, IT 뉴스 등)를 LLM에 전달하려고 자체 웹 크롤러와 벡터 DB 기반 RAG를 구축하면 운영 비용과 지연 시간이 크게 늘어납니다. Google Gemini는 구글의 실시간 검색 인덱스를 추론 엔진에 직접 결합하는 **Google Search Grounding**을 네이티브로 제공합니다. 이 글에서는 Spring AI 2.0.1에서 Search Grounding을 연동하는 두 가지 방식, `ChatClient`에서 출처 메타데이터가 누락되는 한계, 그리고 자동 구성된 `com.google.genai.Client`로 출처 URL·인용 세그먼트·`strict` 정책을 구현하는 방법을 정리합니다.

> Spring Boot 4.1.1, Spring AI 2.0.1, Kotlin 2.3.21, `gemini-3.5-flash-lite` 환경에서 검증한 구성입니다.
{: .prompt-info }

---

## Google Search Grounding 아키텍처와 대안 비교

Gemini 모델은 사용자의 질문을 받으면 자체 지식만으로 답변할 수 있는지, 아니면 실시간 웹 검색이 필요한지 스스로 판단합니다:

```mermaid
sequenceDiagram
    autonumber
    actor Client as 사용자 (클라이언트)
    participant SpringApp as Spring Boot 백엔드
    participant Gemini as Google Gemini 3.5
    participant GoogleSearch as 구글 웹 검색 인덱스
    Client->>SpringApp: GET /api/search/grounded ("이번 주 IT 주요 소식 알려줘")
    SpringApp->>Gemini: generateContent(tools: [GoogleSearch])
    Note over Gemini: 질문 분석 결과 최신 웹 검색 필요 판단
    Gemini->>GoogleSearch: 내부 서버 도구 호출 (query: "2026 IT 주요 뉴스")
    GoogleSearch-->>Gemini: 검색 결과 스니펫 및 원본 URL 반환
    Note over Gemini: 검색 스니펫을 근거로 본문 합성 및 문장별 인용 태깅
    Gemini-->>SpringApp: 답변 텍스트 + groundingMetadata (출처, 쿼리, 인용 세그먼트)
    SpringApp->>SpringApp: GroundingMetadataMapper 변환 및 환각 필터링
    SpringApp-->>Client: 200 OK (GroundedAnswer JSON)
```

- **Grounding Chunks (`groundingChunks`)**: 모델이 참고한 실제 웹 페이지 제목, 도메인, 구글 리다이렉트 URI 목록
- **Grounding Supports (`groundingSupports`)**: 생성된 텍스트 중 어떤 문장(`segment`)이 몇 번 출처(`groundingChunkIndices`)를 근거로 작성되었는지, 신뢰도 점수(`confidenceScores`)와 함께 제공
- **Search Entry Point (`searchEntryPoint`)**: 구글 검색 규정에 따라 사용자 화면에 함께 노출하는 검색 추천 칩 HTML

### Search Grounding vs 사내 RAG vs 정적 프롬프트 선택 기준

| 비교 항목 | Google Search Grounding | 사내 RAG (크롤러 + 벡터 DB) | 정적 프롬프트 (검색 미사용) |
| :--- | :--- | :--- | :--- |
| **데이터 범위** | 구글이 색인한 공개 웹 | 사내 문서, 비공개 DB, 인트라넷 | 모델 학습 시점 이전의 사전 지식 |
| **인프라 유지 비용** | 크롤러·인덱스 운영 부담 없음 | 크롤러·임베딩 파이프라인·벡터 스토어 필수 | 추가 검색 인프라 없음 |
| **정보 최신성** | 실시간에 근접 | 동기화 배치 주기에 종속 | 학습 컷오프에 고정 |
| **인용(Citation) 정밀도** | 문장 단위 출처 인덱스 및 신뢰도 제공 | 청킹·메타데이터 설계에 따라 직접 구현 | 출처 검증 불가 |
| **적합한 유스케이스** | 최신 뉴스·환율·법령 개정·공개 기술 문서 | 사내 규정·고객 이력·폐쇄망 문서 검색 | 코드 변환·문서 요약·고정 규칙 분류 |

**언제 Search Grounding을 쓰지 말아야 하는가**: 사내 비공개 문서를 다루거나, 사용자 질문에 개인정보(PII)·기밀 정보가 포함되어 외부 검색 엔진으로 쿼리가 나가면 안 되는 환경에서는 사용할 수 없습니다. 또한 웹 검색 결과 변동성을 허용할 수 없는 결정론적 오프라인 배치나, 요청당 추가 검색 과금과 외부 검색 지연 시간(수 초)을 감당할 수 없는 저지연 API에도 적합하지 않습니다.

---

## 프로젝트 환경 및 의존성 구성

본 실습 코드는 [spring-ai-examples (search-grounding)](https://github.com/cmsong111/spring-ai-examples/tree/master/search-grounding) 모듈을 기반으로 합니다.

### build.gradle.kts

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
    implementation("tools.jackson.module:jackson-module-kotlin")

    testImplementation("org.springframework.boot:spring-boot-starter-test")
    testImplementation("org.jetbrains.kotlin:kotlin-test-junit5")
}
```

### application.yaml

```yaml
server:
  port: 8089

spring:
  application:
    name: search-grounding
  ai:
    google:
      genai:
        api-key: ${SPRING_AI_GOOGLE_GENAI_API_KEY:demo-key}
        chat:
          model: gemini-3.5-flash-lite
```

---

## Spring AI 2.0.1의 두 가지 구현 방식과 한계

Spring AI 2.0.1 환경에서 Search Grounding을 구현할 때는 프레임워크의 지원 범위를 정확히 이해해야 합니다:

### 1. ChatClient 방식 (기본 지원)

Spring AI의 `GoogleGenAiChatOptions` 빌더는 `googleSearchRetrieval(true)` 옵션을 제공합니다:

```kotlin
val options = GoogleGenAiChatOptions.builder()
    .googleSearchRetrieval(true)
    .includeServerSideToolInvocations(true)
    .build()

val chatResponse = chatClient.prompt()
    .user("오늘 원달러 환율 알려줘")
    .options(options)
    .call()
    .chatResponse()
```

- **장점**: Spring AI 표준 Fluent API(`ChatClient`)를 그대로 사용 가능
- **서버 측 호출 내역 확인**: `includeServerSideToolInvocations(true)`를 지정하면 `AssistantMessage.metadata["serverSideToolInvocations"]`를 통해 구글 검색 도구가 호출되었는지 확인할 수 있습니다.
- **한계점 (Pitfall)**: Spring AI 2.0.1의 `GoogleGenAiChatModel`은 Gemini 응답 객체에 포함된 **`groundingMetadata`(출처 웹사이트 URL, 세그먼트별 인용 번호, 검색 쿼리)**를 `ChatResponse`로 매핑해주지 않고 버립니다!

![ChatClient 옵션 및 serverSideToolInvocations 디버그 로그](/assets/images/2026-05-21/search-grounding-chatclient-options-debug.png)
_그림 1. GoogleGenAiChatOptions의 googleSearchRetrieval 활성화 및 서버 측 도구 호출 로그_

| 기능 항목 | Spring AI `ChatClient` (2.0.1) | 직접 `com.google.genai.Client` 호출 |
| :--- | :---: | :---: |
| **실시간 Google Search Grounding** | 지원 | 지원 |
| **서버 측 도구 호출 여부 확인** | 지원 | 지원 |
| **출처 URL (`groundingChunks`)** | 누락됨 | 전체 접근 가능 |
| **문장별 인용·신뢰도 (`groundingSupports`)** | 누락됨 | 전체 접근 가능 |
| **`searchEntryPoint` HTML** | 누락됨 | 전체 접근 가능 |

---

## Google GenAI SDK로 출처 메타데이터 추출과 Strict 정책 적용

엔터프라이즈 포털이나 챗봇 UI에서 사용자가 답변의 근거가 된 뉴스 기사나 공식 문서를 직접 클릭해 확인할 수 있는 출처 링크를 제공하려면, `spring-ai-starter-model-google-genai` 스타터가 스프링 컨텍스트에 이미 자동 등록해 둔 `com.google.genai.Client` 빈을 주입받아 직접 호출해야 합니다. API 키와 HTTP 클라이언트를 중복 구성할 필요가 없습니다. (Spring AI와 GenAI SDK 하이브리드 비교는 [Spring AI vs Google GenAI SDK Grounding 비교 글](/posts/spring-ai-vs-google-genai-sdk-grounding/)에서 별도로 다룹니다.)

### dto/GroundedAnswer.kt

```kotlin
package io.github.cmsong111.search_grounding.dto

data class GroundedAnswer(
    val answer: String,
    val grounded: Boolean,
    val webSearchQueries: List<String>,
    val sources: List<GroundingSource>,
    val citations: List<Citation>,
    val searchEntryPointHtml: String?
)

data class GroundingSource(
    val index: Int,
    val title: String?,
    val uri: String?,
    val domain: String?
)

data class Citation(
    val text: String,
    val sourceIndices: List<Int>,
    val confidenceScores: List<Double>
)
```

### service/GroundingMetadataMapper.kt

Google GenAI SDK 응답(`GenerateContentResponse`)의 `groundingMetadata`를 DTO로 변환하는 매퍼입니다:

```kotlin
package io.github.cmsong111.search_grounding.service

import com.google.genai.types.GenerateContentResponse
import io.github.cmsong111.search_grounding.dto.Citation
import io.github.cmsong111.search_grounding.dto.GroundedAnswer
import io.github.cmsong111.search_grounding.dto.GroundingSource

object GroundingMetadataMapper {

    fun toGroundedAnswer(response: GenerateContentResponse): GroundedAnswer {
        val answer = response.text() ?: ""
        val metadata = response.candidates().orElse(emptyList())
            .firstOrNull()
            ?.groundingMetadata()
            ?.orElse(null)
            ?: return GroundedAnswer(answer, false, emptyList(), emptyList(), emptyList(), null)

        val sources = metadata.groundingChunks().orElse(emptyList())
            .mapIndexedNotNull { index, chunk ->
                chunk.web().map { web ->
                    GroundingSource(
                        index = index,
                        title = web.title().orElse(null),
                        uri = web.uri().orElse(null),
                        domain = web.domain().orElse(null)
                    )
                }.orElse(null)
            }

        val citations = metadata.groundingSupports().orElse(emptyList())
            .map { support ->
                Citation(
                    text = support.segment().flatMap { it.text() }.orElse(""),
                    sourceIndices = support.groundingChunkIndices().orElse(emptyList()),
                    confidenceScores = support.confidenceScores().orElse(emptyList())
                )
            }

        return GroundedAnswer(
            answer = answer,
            grounded = sources.isNotEmpty(),
            webSearchQueries = metadata.webSearchQueries().orElse(emptyList()),
            sources = sources,
            citations = citations,
            searchEntryPointHtml = metadata.searchEntryPoint().flatMap { it.renderedContent() }.orElse(null)
        )
    }
}
```

### 환각 방지 Strict 정책과 서비스 구현

사용자가 최신 이슈를 질문했음에도 모델이 검색 도구를 건너뛰고 과거 사전 지식만으로 그럴듯하게 답변하는 환각을 막기 위해 `strict` 플래그 정책을 적용합니다. 출처가 하나도 없는 답변(`sources.isEmpty()`)은 강제로 차단하고 안내 문구를 반환합니다(웹 검색 결과를 공공 API와 2차 교차 대조하는 심화 패턴은 [LLM 환각 방지를 위한 Ground Truth 검증 파이프라인](/posts/llm-hallucination-ground-truth-verification/) 참고):

```kotlin
package io.github.cmsong111.search_grounding.service

import com.google.genai.Client
import com.google.genai.types.*
import io.github.cmsong111.search_grounding.dto.GroundedAnswer
import org.springframework.beans.factory.annotation.Value
import org.springframework.stereotype.Service

@Service
class SearchGroundingService(
    private val genAiClient: Client,
    @Value("\${spring.ai.google.genai.chat.model:gemini-3.5-flash-lite}")
    private val model: String
) {

    fun askWithGrounding(question: String, strict: Boolean): GroundedAnswer {
        val config = GenerateContentConfig.builder()
            .systemInstruction(Content.fromParts(Part.fromText(SYSTEM_INSTRUCTION)))
            .tools(Tool.builder().googleSearch(GoogleSearch.builder().build()).build())
            .build()

        val response = genAiClient.models.generateContent(model, question, config)
        val groundedAnswer = GroundingMetadataMapper.toGroundedAnswer(response)

        return applyGroundingPolicy(groundedAnswer, strict)
    }

    companion object {
        private const val SYSTEM_INSTRUCTION = "당신은 최신 정보를 정확하게 전달하는 AI 어시스턴트입니다. 반드시 Google 검색 결과를 근거로 한국어로 답변하세요."
        const val UNGROUNDED_MESSAGE = "검색 출처를 확인할 수 없어 답변을 제공하지 않습니다. 질문을 더 구체적으로 작성해 주세요."

        fun applyGroundingPolicy(answer: GroundedAnswer, strict: Boolean): GroundedAnswer {
            if (!strict || answer.grounded) return answer
            return answer.copy(answer = UNGROUNDED_MESSAGE)
        }
    }
}
```

---

## 실행 및 출처 메타데이터 검증

### 단위 테스트 및 통합 테스트 수행

출처 매핑 로직 및 strict 정책을 검증하는 단위 테스트와, 실제 구글 검색 인덱스를 경유하는 통합 테스트를 실행합니다:

```bash
./gradlew :search-grounding:test
```

![Search Grounding 테스트 통과 화면](/assets/images/2026-05-21/search-grounding-test-pass.png)
_그림 2. 출처 웹사이트/검색 쿼리/인용 세그먼트 매핑 및 Gemini 검색 통합 테스트 통과 콘솔_

### API 호출 및 출처 메타데이터 확인

```bash
curl -s -G "http://localhost:8089/api/search/grounded" \
  --data-urlencode "question=이번 주 IT 업계 주요 소식 알려줘" \
  --data-urlencode "strict=true" | jq .
```

![출처 메타데이터 포함 JSON 응답 화면](/assets/images/2026-05-21/search-grounding-curl-citations.png)
_그림 3. Gemini가 구글 검색을 수행하고 원본 출처 URL과 문장별 신뢰도를 함께 반환한 JSON_

반환된 응답의 `sources[0].uri`는 `https://vertexaisearch.cloud.google.com/grounding-api-redirect/...` 형태의 구글 공식 리다이렉트 링크이며, 클릭 시 원본 기사나 블로그 포스트로 이동합니다.

---

## 구글 브랜딩 정책, 운영 함정과 프로덕션 체크리스트

> **운영 함정: 구글 Grounding 표시 규정과 지연 시간·과금 변동성**  
> Google AI Studio의 Grounding 정책에 따라 사용자 화면에 노출할 때는 반환된 `sources` URL을 임의로 수정하거나 제거하지 말고 클릭 가능한 링크로 제공해야 하며, `searchEntryPointHtml` 검색 추천 칩을 함께 렌더링해야 합니다. 또한 Search Grounding은 요청마다 외부 구글 검색 라운드트립과 별도 Grounding 과금이 발생하므로, 명시적 HTTP 타임아웃과 일일 예산 알림 없이 트래픽이 높은 엔드포인트에 기본 활성화하면 지연 시간 급증과 비용 폭증으로 이어질 수 있습니다.
{: .prompt-warning }

프로덕션에 Search Grounding을 배포하기 전에 아래 항목을 점검합니다:

- [ ] 출처 링크나 `searchEntryPointHtml`이 필요한 UI라면 Spring AI 2.0.1 `ChatClient` 대신 자동 구성된 `com.google.genai.Client` 빈으로 `groundingMetadata`를 직접 매핑했는가?
- [ ] 최신성이 중요한 엔드포인트에 `strict` 검증(`sources.isEmpty()` 차단)을 적용해 검색 없이 사전 지식으로 답변하는 환각을 막았는가?
- [ ] 프런트엔드에서 `searchEntryPointHtml`을 렌더링할 때 구글 필수 스타일·링크를 훼손하지 않으면서 CSP·XSS 정책에 맞게 격리했는가?
- [ ] 외부 검색 지연 시간 변동과 Grounding 요청당 과금을 고려해 HTTP 타임아웃과 예산 알림을 설정했는가?

### 참고 자료

{% linkpreview "https://ai.google.dev/gemini-api/docs/google-search" %}

{% linkpreview "https://docs.spring.io/spring-ai/reference/api/chat/google-genai-chat.html" %}
