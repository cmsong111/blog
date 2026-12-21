---
title: "Spring AI Google GenAI ChatClient Fluent API 기본 구성과 동기 호출"
description: Spring Boot 4.x와 Spring AI 2.0.1에서 Google GenAI 스타터를 설정하고, ChatClient Fluent API로 동기 텍스트 생성과 구조화된 객체 매핑을 구현하는 방법을 정리합니다.
date: 2026-03-12 12:00:00 +0900
tags: [spring-ai, gemini, spring-boot, llm]
alt_url: /en/posts/spring-ai-google-genai-chat-client/
mermaid: true
image:
  path: /assets/images/2026-03-12/spring-ai-text-generation-test-pass.png
  alt: Spring AI Google GenAI 실시간 테스트 통과 콘솔
---

> Spring Boot 4.x 및 Spring AI 2.0.1의 공식 Google GenAI 스타터(`spring-ai-starter-model-google-genai`)를 연동하여, `ChatClient` Fluent API를 구성하는 표준 패턴을 정리합니다. `gemini-3.5-flash-lite` 모델을 기반으로 시스템 프롬프트(페르소나) 주입, 동기 텍스트 호출, 그리고 `.entity()`를 활용한 DTO 구조화 매핑까지 실제 동작하는 예제 코드로 살펴봅니다.

> 본 문서의 코드는 **Spring Boot 4.1.1, Spring AI 2.0.1, Kotlin 2.3.21, `gemini-3.5-flash-lite`** 환경에서 테스트했습니다.
{: .prompt-info }

## Spring AI 2.0.1의 ChatClient Fluent API 동작 원리와 선택 기준

과거 Spring AI 1.x 초기에는 각 공급자별 `ChatModel` 구현체(예: `GoogleGenAiChatModel`)를 직접 주입받아 `Prompt` 객체, `Message` 리스트, `ChatOptions`를 매번 조립해야 했습니다. **Spring AI 2.0.x**에서는 스프링의 `RestClient`·`WebClient`와 동일한 설계 철학을 따르는 **`ChatClient` Fluent API**가 표준 진입점으로 자리 잡았습니다.

내부적으로 `ChatClient`는 불변 요청 스펙(`ChatClientRequestSpec`)을 구성한 뒤, 등록된 어드바이저 체인(로깅, 대화 메모리, RAG 등)을 순서대로 통과시켜 하위 `ChatModel`에 위임합니다. `.entity()`를 호출하면 `BeanOutputConverter` 같은 `StructuredOutputConverter`가 프롬프트에 JSON Schema 지침을 덧붙이고, 돌아온 문자열을 Jackson으로 대상 Kotlin DTO에 역직렬화합니다.

```mermaid
flowchart TD
    Builder["ChatClient.Builder"] --> Client["ChatClient (스레드 안전 빈)"]
    Client --> Prompt["prompt().system(...).user(...)"]
    Prompt --> Call["call() — Gemini 동기 HTTP 호출"]
    Call --> Content["content() → String"]
    Call --> Entity["entity(DTO) → Kotlin 객체"]
```

상황에 따라 어떤 호출 방식을 고를지 아래 표로 정리했습니다.

| 호출 방식 | 반환 타입 | 적합한 시나리오 | 주요 트레이드오프 |
| :--- | :--- | :--- | :--- |
| **`ChatClient.call().content()`** | `String` | 짧은 요약, 배치 작업, 사내 자동화 도구 | 전체 응답이 끝날 때까지 호출 스레드 블로킹 |
| **`ChatClient.call().entity(T)`** | 타입 지정 DTO | 구조화 데이터 추출, 분류, 폼 자동 채우기 | 스키마 지침 토큰 증가, 잘못된 JSON 시 변환 실패 |
| **`ChatClient.stream().content()`** | `Flux<String>` | 대화형 웹 채팅 UI | 스트리밍 도중 단일 DTO로 즉시 파싱하기 어려움 |
| **직접 `ChatModel` 호출** | `ChatResponse` | 저수준 메타데이터·토큰 상세 제어 | 코드가 장황해지고 `ChatClient` 어드바이저 우회 |

**동기 `call()`을 쓰지 말아야 하는 경우**: 응답 생성에 수 초 이상 걸리는 사용자 대면 채팅 UI에서는 블로킹 `call()`을 피하는 편이 낫습니다. 사용자가 빈 로딩 화면을 보며 기다리는 동안 Servlet(Tomcat) 워커 스레드가 그대로 점유되므로, 체감 응답 속도와 서버 동시 처리량 모두 불리해집니다. 이 경우에는 [WebFlux와 SSE를 활용한 Gemini 실시간 스트리밍 채팅](/posts/spring-ai-gemini-streaming-chat-sse/)처럼 리액티브 스트리밍을 선택합니다.

---

## 프로젝트 환경 및 의존성 설정

본 예제는 최신 [spring-ai-examples (generate-text)](https://github.com/cmsong111/spring-ai-examples/tree/master/generate-text) 모듈을 기준으로 작성되었습니다.

### 1. build.gradle.kts 설정

`spring-ai-bom:2.0.1`을 임포트하고, Google GenAI 전용 스타터인 `spring-ai-starter-model-google-genai`를 추가합니다:

```kotlin
plugins {
    kotlin("jvm") version "2.3.21"
    kotlin("plugin.spring") version "2.3.21"
    id("org.springframework.boot") version "4.1.1"
    id("io.spring.dependency-management") version "1.1.7"
}

extra["springAiVersion"] = "2.0.1"

dependencyManagement {
    imports {
        mavenBom("org.springframework.ai:spring-ai-bom:${property("springAiVersion")}")
    }
}

dependencies {
    implementation("org.springframework.boot:spring-boot-starter-web")
    implementation("org.springframework.ai:spring-ai-starter-model-google-genai")
    implementation("com.fasterxml.jackson.module:jackson-module-kotlin")
    implementation("org.jetbrains.kotlin:kotlin-reflect")

    testImplementation("org.springframework.boot:spring-boot-starter-test")
    testImplementation("org.jetbrains.kotlin:kotlin-test-junit5")
}
```

### 2. application.yaml 모델 및 API 키 구성

[Google AI Studio API 키 발급 가이드](/posts/google-ai-studio-api-key-developer-credits/) 절차에 따라 발급받은 키를 환경 변수로 연결합니다. 모델은 속도와 가성비가 뛰어난 `gemini-3.5-flash-lite`를 기본으로 지정합니다:

```yaml
server:
  port: 8081

spring:
  application:
    name: generate-text
  ai:
    google:
      genai:
        api-key: ${SPRING_AI_GOOGLE_GENAI_API_KEY}
        chat:
          options:
            model: gemini-3.5-flash-lite
            temperature: 0.7
```

스프링 부트가 기동되면 `GoogleGenAiAutoConfiguration`이 위 프로퍼티를 감지하여 `GoogleGenAiChatModel`과 프로토타입 빈인 `ChatClient.Builder`를 자동 등록합니다:

![ChatClient Builder 자동 구성 로그](/assets/images/2026-03-12/spring-ai-chat-client-builder-debug.png)
_그림 1. Spring Boot 기동 로그에서 `GoogleGenAiChatModel`이 `gemini-3.5-flash-lite`로 자동 구성된 모습._

---

## ChatClient 빈 등록 및 기본 시스템 프롬프트 설정

Spring AI 자동 구성은 `ChatClient.Builder`를 프로토타입(prototype) 빈으로 등록하므로, 역할이 다른 여러 클라이언트가 필요하다면 각각 독립된 `ChatClient` 빈을 만들 수 있습니다. 빌드된 `ChatClient` 인스턴스 자체는 불변이고 스레드 안전(Thread-safe)하므로, 애플리케이션 전역에서 공용으로 사용할 기본 빈에 `defaultSystem(...)`을 지정해 두면 서비스 코드가 간결해집니다. 요청마다 `.system(...)`을 다시 호출해도 공용 빈의 기본값은 변하지 않고 해당 호출에만 덮어씌워집니다.

```kotlin
package io.github.cmsong111.generate_text

import org.springframework.ai.chat.client.ChatClient
import org.springframework.boot.autoconfigure.SpringBootApplication
import org.springframework.boot.runApplication
import org.springframework.context.annotation.Bean

@SpringBootApplication
class GenerateTextApplication {

    @Bean
    fun chatClient(builder: ChatClient.Builder): ChatClient {
        return builder
            .defaultSystem("당신은 친절하고 전문적인 백엔드 소프트웨어 엔지니어링 AI 어시스턴트입니다.")
            .build()
    }
}

fun main(args: Array<String>) {
    runApplication<GenerateTextApplication>(*args)
}
```

---

## 텍스트 생성 서비스와 컨트롤러 구현

`ChatClient`를 주입받아 세 가지 시나리오를 처리하는 서비스와 이를 노출하는 REST 컨트롤러를 구성합니다.

1. **단순 프롬프트 호출**: `generateSimple(prompt)`
2. **동적 시스템 프롬프트 오버라이드**: `generateWithSystem(systemPrompt, userPrompt)`
3. **구조화된 DTO 반환**: `recommendBook(topic)`

### 1. DTO 정의 (Kotlin Data Class)

```kotlin
package io.github.cmsong111.generate_text.dto

data class BookRecommendation(
    val title: String,
    val author: String,
    val genre: String,
    val summary: String,
    val reasonsToRead: List<String>
)
```

### 2. 서비스 로직 구현

```kotlin
package io.github.cmsong111.generate_text.service

import io.github.cmsong111.generate_text.dto.BookRecommendation
import org.springframework.ai.chat.client.ChatClient
import org.springframework.stereotype.Service

@Service
class TextGenerationService(
    private val chatClient: ChatClient
) {

    /**
     * 단순 텍스트 생성 (User 프롬프트 단독 동기 호출)
     */
    fun generateSimple(prompt: String): String {
        return chatClient.prompt()
            .user(prompt)
            .call()
            .content() ?: ""
    }

    /**
     * 시스템 프롬프트(페르소나 지정)와 사용자 입력을 결합한 생성
     */
    fun generateWithSystem(systemPrompt: String, userPrompt: String): String {
        return chatClient.prompt()
            .system(systemPrompt)
            .user(userPrompt)
            .call()
            .content() ?: ""
    }

    /**
     * 구조화된 출력 (Structured Output) 반환
     * LLM의 JSON 응답을 Kotlin 객체(DTO)로 직접 역직렬화
     */
    fun recommendBook(topic: String): BookRecommendation? {
        return chatClient.prompt()
            .system("당신은 전문 북 큐레이터입니다. 추천 도서 정보를 지정된 JSON 형식에 맞추어 제공하세요.")
            .user("다음 주제나 관심사에 어울리는 최고의 도서 1권을 추천해주세요: '$topic'")
            .call()
            .entity(BookRecommendation::class.java)
    }
}
```

> `.entity(BookRecommendation::class.java)`를 체이닝하면 Spring AI 내부의 `BeanOutputConverter`가 동작하여 프롬프트에 DTO의 JSON Schema 지침을 자동 주입하고, 모델이 반환한 JSON 문자열을 객체로 역직렬화합니다. `jackson-module-kotlin` 의존성이 있어야 Kotlin의 non-null 주 생성자가 별도 기본 생성자 없이도 매핑됩니다.
{: .prompt-info }

### 3. REST 컨트롤러 노출 (`TextGenerationController`)

외부 HTTP 클라이언트에서 세 가지 호출 패턴을 테스트할 수 있도록 웹 엔드포인트를 매핑합니다.

```kotlin
package io.github.cmsong111.generate_text.controller

import io.github.cmsong111.generate_text.dto.BookRecommendation
import io.github.cmsong111.generate_text.dto.GenerationRequest
import io.github.cmsong111.generate_text.service.TextGenerationService
import org.springframework.http.ResponseEntity
import org.springframework.web.bind.annotation.*

@RestController
@RequestMapping("/api/generate")
class TextGenerationController(
    private val textGenerationService: TextGenerationService
) {

    @GetMapping
    fun generateSimple(@RequestParam prompt: String): ResponseEntity<Map<String, String>> {
        val result = textGenerationService.generateSimple(prompt)
        return ResponseEntity.ok(mapOf("result" to result))
    }

    @PostMapping("/custom")
    fun generateCustom(@RequestBody request: GenerationRequest): ResponseEntity<Map<String, String>> {
        val result = if (request.systemPrompt != null) {
            textGenerationService.generateWithSystem(request.systemPrompt, request.prompt)
        } else {
            textGenerationService.generateSimple(request.prompt)
        }
        return ResponseEntity.ok(mapOf("result" to result))
    }

    @GetMapping("/book")
    fun recommendBook(@RequestParam topic: String): ResponseEntity<BookRecommendation> {
        val recommendation = textGenerationService.recommendBook(topic)
            ?: return ResponseEntity.notFound().build()
        return ResponseEntity.ok(recommendation)
    }
}
```

---

## 실제 동작 및 테스트 검증

실제 Google Gemini API(`gemini-3.5-flash-lite`)를 호출하는 통합 테스트를 실행하여 응답 품질과 매핑 무결성을 검증합니다:

```kotlin
package io.github.cmsong111.generate_text

import io.github.cmsong111.generate_text.service.TextGenerationService
import org.assertj.core.api.Assertions.assertThat
import org.junit.jupiter.api.Test
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.test.context.SpringBootTest

@SpringBootTest
class TextGenerationIntegrationTests {

    @Autowired
    private lateinit var textGenerationService: TextGenerationService

    @Test
    fun `단순 텍스트 생성 실시간 API 호출 검증`() {
        val prompt = "스프링 부트와 Spring AI의 결합이 백엔드 개발자에게 주는 가장 큰 가치를 한국어로 한 문장으로 요약해줘."
        val result = textGenerationService.generateSimple(prompt)

        println("=== [TextGeneration] Simple Generation Result ===")
        println(result)
        assertThat(result).isNotBlank()
    }

    @Test
    fun `구조화된 도서 추천 DTO 파싱 검증`() {
        val topic = "객체지향 설계와 리팩토링"
        val recommendation = textGenerationService.recommendBook(topic)

        println("=== [TextGeneration] Structured Output Result ===")
        println(recommendation)
        assertThat(recommendation).isNotNull
        assertThat(recommendation?.title).isNotBlank()
    }
}
```

### 테스트 실행 콘솔

Gradle 테스트를 실행하면 약 4초 만에 Google GenAI로부터 유료 표준 티어(`standard`)로 처리된 응답이 도착하며 테스트가 성공합니다:

![TextGeneration 통합 테스트 성공 로그](/assets/images/2026-03-12/spring-ai-text-generation-test-pass.png)
_그림 2. JUnit 5 실시간 통합 테스트 통과 및 `BookRecommendation` 객체 역직렬화 결과._

실제 출력된 로그 결과는 다음과 같습니다:

```text
=== [TextGeneration] Simple Generation Result ===
스프링 부트와 Spring AI의 결합은 백엔드 개발자가 기존에 익숙한 자바 표준 기술과 스프링 생태계 그대로를 활용하여, 복잡한 인공지능(AI) 기능을 애플리케이션에 빠르고 안정적으로 통합할 수 있게 해주는 것입니다.
=================================================

=== [TextGeneration] Structured Output Result ===
BookRecommendation(
  title=리팩토링(2판): 코드 구조를 체계적으로 개선하여 가독성 높이기, 
  author=마틴 파울러, 
  genre=기술/컴퓨터, 
  summary=소프트웨어의 내부 구조를 덩어리째 수정하지 않고 기능은 유지하면서 체계적으로 코드를 개선하는 리팩토링의 원리와 다양한 기법을 다룬 고전이자 바이블입니다., 
  reasonsToRead=[
    코드의 가독성을 높이고 유지보수를 쉽게 만드는 구체적인 기법을 배울 수 있습니다., 
    객체지향 원칙을 실제 코드에 어떻게 적용해야 하는지 명확한 예시를 통해 이해할 수 있습니다., 
    나쁜 코드를 좋은 코드로 점진적으로 개선하는 실전 역량을 기를 수 있습니다.
  ]
)
=================================================
```

### cURL 호출 결과

서버 기동 후 실제 HTTP 요청을 보내면 다음과 같이 깔끔한 JSON 응답을 얻을 수 있습니다:

![cURL HTTP API 호출 응답 콘솔](/assets/images/2026-03-12/spring-ai-generate-api-curl-response.png)
_그림 3. `/api/generate` 및 `/api/generate/book` REST 엔드포인트 `curl` 호출 결과._

---

## 운영 주의사항 및 정리

동기 `ChatClient` 호출은 코드가 단순하고 테스트하기 쉽지만, 프로덕션 환경에 적용하기 전에 다음 운영 함정을 먼저 점검해야 합니다.

> 외부 LLM 동기 호출은 모델 부하나 긴 응답 때문에 수 초에서 수십 초까지 지연될 수 있습니다. HTTP 클라이언트 타임아웃을 지정하지 않거나 Servlet 워커 스레드에서 무제한 대기하면, 트래픽이 몰릴 때 Tomcat 스레드 풀이 고갈되어 AI와 무관한 일반 API까지 연쇄 장애로 이어질 수 있습니다.
{: .prompt-warning }

- **CI 환경의 실시간 API 테스트 격리**: `@SpringBootTest`에서 실제 Gemini API를 호출하면 PR 빌드마다 지연과 비용이 발생합니다. `@EnabledIfEnvironmentVariable(named = "SPRING_AI_GOOGLE_GENAI_API_KEY", matches = ".+")`나 JUnit `@Tag("integration")`으로 기본 빌드와 분리합니다.
- **`.entity()` 역직렬화 실패 대비**: 프롬프트 기반 JSON 지침은 모델이 앞뒤에 설명 문장이나 코드 블록을 덧붙이면 파싱 예외를 낼 수 있습니다. 엄격한 스키마 보장이 필요하면 `temperature`를 낮추거나 Gemini 네이티브 Structured Output 옵션과 결합합니다([Spring AI Gemini 구조화된 응답 실전 적용](/posts/spring-ai-gemini-structured-output-json-schema/)).
- **대화형 UI는 SSE 스트리밍으로 전환**: 사용자가 긴 답변을 기다리는 화면에서는 블로킹 `.call()` 대신 [WebFlux와 SSE를 활용한 Gemini 실시간 스트리밍 채팅](/posts/spring-ai-gemini-streaming-chat-sse/) 패턴을 적용해 첫 토큰 지연(TTFT)을 줄입니다.

### 실무 적용 전 체크리스트

- [ ] `SPRING_AI_GOOGLE_GENAI_API_KEY`를 환경 변수로 주입하고 `application.yaml`에 평문 키가 없는지 확인했는가?
- [ ] Kotlin `data class` DTO 역직렬화를 위해 `jackson-module-kotlin`과 `kotlin-reflect`가 런타임 클래스패스에 포함되어 있는가?
- [ ] 실시간 외부 API 통합 테스트가 CI 기본 빌드에서 실수로 실행되지 않도록 조건부 실행 또는 태그로 분리했는가?
- [ ] 동기 `call()` 경로에 명시적인 HTTP 타임아웃과 예외 처리(폴백 응답)를 적용했는가?

공식 문서와 전체 실습 코드:

{% linkpreview "https://docs.spring.io/spring-ai/reference/api/chatclient.html" %}

{% linkpreview "https://github.com/cmsong111/spring-ai-examples/tree/master/generate-text" %}
