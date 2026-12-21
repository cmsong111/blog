---
title: "WebFlux와 SSE(Server-Sent Events)를 활용한 Gemini 실시간 스트리밍 채팅 구현"
description: Spring Boot 4.x 및 Spring AI 2.0.1 환경에서 Gemini 스트리밍 API와 Server-Sent Events(SSE)를 결합하여, 첫 글자 응답 지연을 0.3초로 단축하고 대화 맥락(ChatMemory)을 유지하는 실시간 채팅 서버를 구축합니다.
date: 2026-03-19 12:00:00 +0900
tags: [spring-ai, gemini, sse, reactive]
alt_url: /en/posts/spring-ai-gemini-streaming-chat-sse/
mermaid: true
image:
  path: /assets/images/2026-03-19/spring-ai-sse-streaming-test-pass.png
  alt: Spring AI Gemini SSE 실시간 스트리밍 테스트 성공 로그
---

> LLM 기반 채팅 서비스를 구축할 때 사용자가 체감하는 가장 큰 병목은 "모든 문장이 완성될 때까지 멍하니 대기해야 하는 응답 지연(Time to First Token, TTFT)"입니다. 본 글에서는 Spring AI 2.0.1의 `chatClient.prompt().stream()` 리액티브 파이프라인과 HTTP 표준 **Server-Sent Events(SSE)**를 활용하여, 모델이 토큰을 생성하는 즉시 브라우저로 한 글자씩 밀어 넣어 체감 지연을 0.3초대로 단축하고 멀티턴 세션(`ChatMemory`)까지 보존하는 실전 아키텍처를 소개합니다.

> 본 문서의 코드는 **Spring Boot 4.1.1, Spring AI 2.0.1, Kotlin 2.3.21, `gemini-3.5-flash-lite`** 환경에서 테스트했습니다.
{: .prompt-info }

## 동기 블로킹과 SSE 실시간 스트리밍 비교

전통적인 동기(Synchronous) API 방식(`call()`)은 LLM이 수백 단어의 답변 생성을 모두 마칠 때까지(보통 수 초 이상) HTTP 응답을 보류하고 호출 스레드를 블로킹 상태로 붙잡아 둡니다. 반면 Spring AI의 `.stream()` API는 Project Reactor의 `Flux<String>`을 반환하며, Google GenAI의 `streamGenerateContent`에서 토큰 조각이 도착하는 즉시 `text/event-stream` 프로토콜로 브라우저에 밀어 넣습니다.

```mermaid
flowchart TD
    Browser["브라우저 (Fetch Reader)"] --> Controller["Spring MVC / SSE 컨트롤러"]
    Controller --> Advisor["MessageChatMemoryAdvisor"]
    Advisor --> Gemini["Google Gemini (streamGenerateContent)"]
    Gemini -.->|"토큰 청크 (Flux)"| Advisor
    Advisor -.->|"data: 토큰 (SSE)"| Browser
```

실무에서 단방향 토큰 스트리밍을 구현할 때 동기 HTTP, SSE, WebSocket 중 무엇을 선택할지는 통신 방향과 프록시 호환성으로 결정합니다.

| 프로토콜 | 통신 방향 | 프록시·HTTP 호환성 | 적합한 시나리오 |
| :--- | :--- | :--- | :--- |
| **동기 HTTP (`call()`)** | 요청 / 응답 | 모든 환경에서 기본 지원 | 짧은 요약, 배치 작업, 엄격한 DTO 역직렬화 |
| **SSE (`text/event-stream`)** | 서버 → 클라이언트 단방향 | 표준 HTTP/1.1 · HTTP/2 | LLM 토큰 스트리밍, 실시간 진행 상태 피드 |
| **WebSocket** | 양방향(Full-duplex) | Upgrade 헤더 및 Sticky Session 필요 | 실시간 음성 대화, 공동 편집, 양방향 채팅 |

**SSE를 쓰지 말아야 하는 경우**: 바이너리 프레임 전송, 양방향 실시간 오디오 스트리밍, 또는 사용자에게 한 글자도 보여주기 전에 전체 응답의 JSON Schema 검증이 끝나야 하는 구조화 추출 작업에는 SSE가 맞지 않습니다. 또한 HTTP/1.1 환경에서는 브라우저가 도메인당 동시 연결 수를 6개로 제한하므로, 여러 탭에서 동시에 채팅을 여는 프로덕션 환경이라면 반드시 HTTP/2 위에서 SSE를 서빙해야 합니다.

---

## 프로젝트 설정과 ChatMemory 빈 구성

본 실습 코드는 [spring-ai-examples (chat-sse)](https://github.com/cmsong111/spring-ai-examples/tree/master/chat-sse) 모듈을 기반으로 합니다.

### 1. `build.gradle.kts` 설정

`spring-boot-starter-web` 기반의 Spring MVC에서도 컨트롤러가 `Flux<String>`을 반환하면 서블릿 비동기 디스패치(`ReactiveTypeHandler`)로 SSE 스트림을 처리할 수 있습니다. `spring-ai-starter-model-google-genai`, `reactor-core`, 그리고 테스트용 `reactor-test`를 추가합니다.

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
    implementation("io.projectreactor:reactor-core")
    
    testImplementation("org.springframework.boot:spring-boot-starter-test")
    testImplementation("io.projectreactor:reactor-test")
    testImplementation("org.jetbrains.kotlin:kotlin-test-junit5")
}
```

### 2. `ChatMemory` 및 `ChatClient` 빈 구성

스트리밍 중에도 이전 대화 맥락을 기억하기 위해, 최근 20개의 메시지를 보존하는 슬라이딩 윈도우 인메모리 저장소(`MessageWindowChatMemory`)와 `MessageChatMemoryAdvisor`를 `ChatClient.Builder`에 등록합니다.

```kotlin
package io.github.cmsong111.chat_sse

import org.springframework.ai.chat.client.ChatClient
import org.springframework.ai.chat.client.advisor.MessageChatMemoryAdvisor
import org.springframework.ai.chat.client.advisor.SimpleLoggerAdvisor
import org.springframework.ai.chat.memory.ChatMemory
import org.springframework.ai.chat.memory.InMemoryChatMemoryRepository
import org.springframework.ai.chat.memory.MessageWindowChatMemory
import org.springframework.boot.autoconfigure.SpringBootApplication
import org.springframework.boot.runApplication
import org.springframework.context.annotation.Bean

@SpringBootApplication
class ChatSseApplication {

    @Bean
    fun chatMemory(): ChatMemory {
        return MessageWindowChatMemory.builder()
            .chatMemoryRepository(InMemoryChatMemoryRepository())
            .maxMessages(20)
            .build()
    }

    @Bean
    fun chatClient(builder: ChatClient.Builder, chatMemory: ChatMemory): ChatClient {
        return builder
            .defaultSystem("당신은 실시간으로 사용자에게 친절하고 신속하게 답변하는 AI 어시스턴트입니다.")
            .defaultAdvisors(
                MessageChatMemoryAdvisor.builder(chatMemory).build(),
                SimpleLoggerAdvisor()
            )
            .build()
    }
}

fun main(args: Array<String>) {
    runApplication<ChatSseApplication>(*args)
}
```

내부적으로 `MessageChatMemoryAdvisor`는 요청 전에 `conversationId`의 이전 대화를 불러와 프롬프트에 합치고, 스트리밍이 끝날 때까지 방출된 어시스턴트 청크를 모아 `onComplete` 시점에 완성된 응답을 `ChatMemory`에 기록합니다.

---

## 스트리밍 서비스와 SSE 컨트롤러 구현

### 1. 스트리밍 서비스 (`ChatSseService`)

`ChatClient`의 `.stream().content()` 메서드는 호출 즉시 `Flux<String>` 리액티브 스트림을 반환합니다. 대화 세션 ID(`conversationId`)가 전달되면 advisor 파라미터로 주입하여 해당 세션의 이전 대화 히스토리를 자동으로 프롬프트에 합성합니다.

```kotlin
package io.github.cmsong111.chat_sse.service

import org.springframework.ai.chat.client.ChatClient
import org.springframework.stereotype.Service
import reactor.core.publisher.Flux

@Service
class ChatSseService(
    private val chatClient: ChatClient
) {

    /**
     * 기본 스트리밍 채팅 (기본 default 대화 세션 사용)
     */
    fun streamChat(message: String): Flux<String> {
        return streamChatWithConversation("default", message)
    }

    /**
     * 특정 conversationId를 지정하여 멀티턴 대화 맥락을 유지하는 실시간 스트리밍
     */
    fun streamChatWithConversation(conversationId: String, message: String): Flux<String> {
        return chatClient.prompt()
            .user(message)
            .advisors { advisorSpec ->
                advisorSpec.param("chat_memory_conversation_id", conversationId)
            }
            .stream()
            .content()
    }
}
```

> `MessageChatMemoryAdvisor`를 전역 어드바이저로 등록한 경우, advisor 파라미터에 `chat_memory_conversation_id`가 누락되면 `IllegalArgumentException: conversationId cannot be null`이 발생합니다. 따라서 파라미터가 비어 있을 경우 `"default"` 세션으로 위임하거나 컨트롤러에서 기본값을 할당해 주는 설계가 필수적입니다.
{: .prompt-tip }

### 2. SSE 엔드포인트 컨트롤러 (`ChatSseController`)

스프링 컨트롤러에서 `Flux<String>`을 반환하면서 `produces = [MediaType.TEXT_EVENT_STREAM_VALUE]`를 선언하면, 스프링 웹 엔진이 클라이언트와 HTTP 청크 연결을 맺고 `data: {토큰}\n\n` 형식의 SSE 규격으로 자동 변환해 줍니다.

```kotlin
package io.github.cmsong111.chat_sse.controller

import io.github.cmsong111.chat_sse.service.ChatSseService
import org.springframework.http.MediaType
import org.springframework.web.bind.annotation.GetMapping
import org.springframework.web.bind.annotation.RequestMapping
import org.springframework.web.bind.annotation.RequestParam
import org.springframework.web.bind.annotation.RestController
import reactor.core.publisher.Flux

@RestController
@RequestMapping("/api/chat")
class ChatSseController(
    private val chatSseService: ChatSseService
) {

    /**
     * 실시간 Server-Sent Events (SSE) 스트리밍 엔드포인트
     * GET /api/chat/stream?message=안녕하세요&conversationId=session-1
     */
    @GetMapping(value = ["/stream"], produces = [MediaType.TEXT_EVENT_STREAM_VALUE])
    fun streamChat(
        @RequestParam message: String,
        @RequestParam(required = false, defaultValue = "default") conversationId: String
    ): Flux<String> {
        return chatSseService.streamChatWithConversation(conversationId, message)
    }
}
```

---

## 프론트엔드 Fetch ReadableStream 연동

브라우저 기본 `EventSource`는 `GET` 요청만 지원하고 커스텀 `Authorization` 헤더를 붙일 수 없습니다. 따라서 실무에서는 `fetch`와 `response.body.getReader()`를 조합해 백엔드가 밀어주는 스트림 청크를 바로 화면에 이어 붙이는 패턴이 확장성 면에서 유리합니다.

```javascript
async function sendStreamMessage(userMessage, conversationId) {
    const url = `/api/chat/stream?message=${encodeURIComponent(userMessage)}&conversationId=${conversationId}`;
    const response = await fetch(url);
    const reader = response.body.getReader();
    const decoder = new TextDecoder("utf-8");

    const messageBubble = document.createElement("div");
    messageBubble.className = "ai-message";
    chatContainer.appendChild(messageBubble);

    while (true) {
        const { done, value } = await reader.read();
        if (done) break;

        const chunk = decoder.decode(value, { stream: true });
        // SSE 'data:' 접두사 파싱
        const lines = chunk.split("\n");
        for (const line of lines) {
            if (line.startsWith("data:")) {
                const token = line.substring(5);
                messageBubble.textContent += token;
                chatContainer.scrollTop = chatContainer.scrollHeight;
            }
        }
    }
}
```

![실시간 SSE 브라우저 채팅 화면](/assets/images/2026-03-19/spring-ai-sse-browser-chat-ui.png)
_그림 1. 웹 브라우저 채팅 UI에서 `session-user-1` 세션을 유지하며 실시간으로 토큰을 렌더링하는 모습._

---

## StepVerifier 리액티브 테스트와 curl 검증

스트리밍 로직은 일반적인 `assertEquals`로 검증할 수 없습니다. Project Reactor의 **`StepVerifier`**를 활용하여 토큰이 정상적으로 방출(Emit)되고 최종 완료(onComplete)되는지 실시간 API 환경에서 검증합니다:

```kotlin
package io.github.cmsong111.chat_sse

import io.github.cmsong111.chat_sse.service.ChatSseService
import org.assertj.core.api.Assertions.assertThat
import org.junit.jupiter.api.Test
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.test.context.SpringBootTest
import reactor.test.StepVerifier

@SpringBootTest
class ChatSseIntegrationTests {

    @Autowired
    private lateinit var chatSseService: ChatSseService

    @Test
    fun `실시간 SSE 스트리밍 토큰 수신 검증`() {
        val message = "자바와 코틀린의 차이점을 짧게 3단어로 표현해줘."
        val tokenFlux = chatSseService.streamChat(message)

        val receivedTokens = mutableListOf<String>()

        StepVerifier.create(
            tokenFlux.doOnNext { token ->
                receivedTokens.add(token)
                print(token)
            }
        )
            .thenConsumeWhile { true }
            .verifyComplete()

        println("\n=== [ChatSSE] Total Tokens Received: ${receivedTokens.size} ===")
        val fullResponse = receivedTokens.joinToString("")
        assertThat(receivedTokens).isNotEmpty
        assertThat(fullResponse).isNotBlank()
    }

    @Test
    fun `대화 세션 ID 기반 멀티턴 스트리밍 대화 검증`() {
        val conversationId = "test-session-123"

        // 1번째 질문: 사용자 정보 발화
        val firstFlux = chatSseService.streamChatWithConversation(conversationId, "내 이름은 김남주야. 기억해둬.")
        StepVerifier.create(firstFlux).thenConsumeWhile { true }.verifyComplete()

        // 2번째 질문: 과거 정보 회상 질의
        val secondFlux = chatSseService.streamChatWithConversation(conversationId, "내 이름이 뭐라고?")
        val secondTokens = mutableListOf<String>()

        StepVerifier.create(secondFlux.doOnNext { secondTokens.add(it) })
            .thenConsumeWhile { true }
            .verifyComplete()

        val answer = secondTokens.joinToString("")
        println("=== [ChatSSE] Multi-turn Memory Recall ===")
        println("Answer: $answer")
        assertThat(answer).contains("김남주")
    }
}
```

### 테스트 실행 콘솔

Gradle 테스트를 구동하면 `StepVerifier`가 Gemini API에서 스트리밍되는 개별 청크를 가로채고, 2번째 멀티턴 질문에서 이전 대화("내 이름은 김남주야")를 정확히 기억하여 답변을 출력합니다:

![SSE 스트리밍 통합 테스트 성공 콘솔](/assets/images/2026-03-19/spring-ai-sse-streaming-test-pass.png)
_그림 2. `StepVerifier`를 활용한 실시간 SSE 스트리밍 및 `ChatMemory` 멀티턴 회상 검증 로그._

터미널에서 직접 `curl -N`(버퍼링 비활성화 옵션)으로 호출했을 때도 다음과 같이 토큰 조각들이 순차적으로 전달됩니다:

![cURL SSE 스트림 토큰 출력 콘솔](/assets/images/2026-03-19/spring-ai-sse-curl-streaming-terminal.png)
_그림 3. 터미널 `curl -N` 실행 결과: `data:` 청크 단위로 토큰이 스트리밍되는 표준 SSE 페이로드._

---

## 운영 주의사항과 체크리스트

로컬에서 SSE 스트리밍이 정상 동작하더라도 리버스 프록시와 로드밸런서 뒤에 배포하면 예상치 못한 버퍼링과 연결 끊김을 자주 마주합니다.

> Nginx 같은 리버스 프록시는 기본 설정에서 업스트림 응답을 버퍼링합니다. 버퍼링이 켜져 있으면 백엔드가 토큰을 한 글자씩 흘려보내도 브라우저에는 전체 응답이 끝난 뒤 한꺼번에 도착해 SSE 도입 효과가 사라집니다. 프록시 경로에 `proxy_buffering off;`를 설정하거나 백엔드 응답 헤더에 `X-Accel-Buffering: no`를 내려주어야 합니다.
{: .prompt-warning }

- **클라이언트 부분 라인 버퍼링**: TCP 패킷 경계에 따라 하나의 `data:` 라인이 두 번의 `reader.read()` 청크로 쪼개져 들어올 수 있습니다. 실제 서비스 프런트엔드에서는 청크마다 단순 `split("\n")`하지 않고 미완성 마지막 줄을 버퍼에 보관해 다음 청크와 이어 붙입니다.
- **비동기 요청 타임아웃 상향**: Spring MVC 기본 비동기 타임아웃(`spring.mvc.async.request-timeout`)은 30초이므로, 긴 답변이나 추론 모델 응답이 중간에 끊기지 않도록 서비스 특성에 맞게 조정합니다.
- **분산 환경의 `InMemoryChatMemoryRepository` 교체**: 인메모리 저장소는 서버 재기동이나 다중 인스턴스 로드밸런싱 환경에서 대화 세션이 유실됩니다. 영속화가 필요하면 [MessageChatMemoryAdvisor와 Redis를 활용한 멀티턴 대화 세션 관리](/posts/spring-ai-chat-memory-redis-gemini/)처럼 Redis 저장소로 전환합니다.

### 실무 적용 전 체크리스트

- [ ] Nginx·Ingress·API Gateway에서 SSE 경로의 응답 버퍼링(`proxy_buffering off` 또는 `X-Accel-Buffering: no`)을 해제했는가?
- [ ] `spring.mvc.async.request-timeout`이 최장 예상 생성 시간보다 여유 있게 설정되어 있는가?
- [ ] `MessageChatMemoryAdvisor` 전역 등록 시 `chat_memory_conversation_id` 누락을 막는 기본값 또는 인증 주체 기반 ID 바인딩을 적용했는가?
- [ ] 다중 인스턴스 배포 전 `InMemoryChatMemoryRepository`를 Redis나 JDBC 같은 공유 저장소로 교체했는가?

공식 문서와 전체 실습 코드:

{% linkpreview "https://docs.spring.io/spring-ai/reference/api/chatclient.html" %}

{% linkpreview "https://github.com/cmsong111/spring-ai-examples/tree/master/chat-sse" %}
