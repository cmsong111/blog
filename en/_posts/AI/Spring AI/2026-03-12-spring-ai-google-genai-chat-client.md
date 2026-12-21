---
title: "Using Spring AI ChatClient with Google GenAI for sync calls"
description: "Configure spring-ai-starter-model-google-genai in Spring Boot 4 and Spring AI 2.0.1 for synchronous text generation and structured Kotlin DTO mapping."
date: 2026-03-12 12:00:00 +0900
tags: [spring-ai, gemini, spring-boot, llm]
alt_url: /posts/spring-ai-google-genai-chat-client/
mermaid: true
image:
  path: /assets/images/2026-03-12/spring-ai-text-generation-test-pass.png
  alt: Spring AI Google GenAI integration test pass console output
---

> Spring Boot 4.1 and Spring AI 2.0.1 ship with the official `spring-ai-starter-model-google-genai` starter and the `ChatClient` Fluent API. This post walks through configuring `gemini-3.5-flash-lite`, injecting system prompts, and mapping model responses directly into Kotlin data classes with `.entity()`.

> Tested with Spring Boot 4.1.1, Spring AI 2.0.1, Kotlin 2.3.21, and `gemini-3.5-flash-lite`.
{: .prompt-info }

## How Spring AI 2.0.1 ChatClient works

In early Spring AI 1.x codebases, calling a model meant injecting a provider-specific `ChatModel` (such as `GoogleGenAiChatModel`) and manually assembling `Prompt`, `Message`, and `ChatOptions` objects for every request. Spring AI 2.0.x standardizes on **`ChatClient`**, a fluent API modeled after Spring's `RestClient` and `WebClient` that keeps provider details behind one consistent builder interface.

Under the hood, `ChatClient` builds an immutable `ChatClientRequestSpec`, executes any registered advisor chain (logging, conversation memory, RAG retrieval) in order, and delegates the final prompt to the underlying `ChatModel`. When you terminate the chain with `.entity(T::class.java)`, Spring AI invokes `BeanOutputConverter` to append JSON Schema instructions to the prompt and deserialize the raw model output into a typed Kotlin object through Jackson.

```mermaid
flowchart TD
    Builder["ChatClient.Builder"] --> Client["ChatClient (Thread-Safe Bean)"]
    Client --> Prompt["prompt().system(...).user(...)"]
    Prompt --> Call["call() — Sync HTTP to Gemini"]
    Call --> Content["content() → String"]
    Call --> Entity["entity(DTO) → Kotlin Object"]
```

Choosing the right entry point depends on whether you need a plain string, a typed DTO, or incremental token streaming:

| API choice | Return type | Best fit | Trade-off |
| :--- | :--- | :--- | :--- |
| **`ChatClient.call().content()`** | `String` | Short summaries, background jobs, internal tools | Blocks the caller thread until generation completes |
| **`ChatClient.call().entity(T)`** | Typed DTO | Structured extraction, classification, forms | Adds schema instructions; fails if JSON is malformed |
| **`ChatClient.stream().content()`** | `Flux<String>` | Interactive chat UIs | Harder to parse into a single DTO mid-stream |
| **Raw `ChatModel`** | `ChatResponse` | Low-level metadata/token inspection | Verbose prompt assembly; bypasses `ChatClient` advisors |

**When not to use synchronous `call()`**: Don't use blocking `call()` for user-facing chat interfaces where responses take several seconds to finish. Holding a Servlet worker thread open while the user stares at a blank spinner hurts both perceived latency and thread-pool capacity—switch to reactive SSE streaming instead (see [Streaming Gemini chat responses with Spring AI and SSE](/en/posts/spring-ai-gemini-streaming-chat-sse/)).

## Project setup and auto-configuration

All snippets below come from the [generate-text module in spring-ai-examples](https://github.com/cmsong111/spring-ai-examples/tree/master/generate-text). Using `spring-ai-starter-model-google-genai` wires up Google's official GenAI Java SDK directly instead of routing through Vertex AI or custom REST wrappers.

### 1. Gradle dependencies (`build.gradle.kts`)

Import `spring-ai-bom:2.0.1` so all Spring AI transitive modules stay aligned, add `spring-ai-starter-model-google-genai`, and include `jackson-module-kotlin` plus `kotlin-reflect` so Kotlin data classes deserialize cleanly:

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

### 2. Model and API key configuration (`application.yaml`)

Wire in the API key issued in [Google AI Studio API key setup, free Gemini tier, and $10 credits](/en/posts/google-ai-studio-api-key-developer-credits/) through an environment variable, and set `gemini-3.5-flash-lite` as the default model. Setting `temperature: 0.7` gives balanced natural-language responses; if a service focuses purely on deterministic JSON extraction, you can override `temperature` lower per request or in a dedicated bean:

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

At startup, `GoogleGenAiAutoConfiguration` reads these properties and registers both `GoogleGenAiChatModel` and a prototype `ChatClient.Builder` bean. Because the builder is prototype-scoped, you can safely inject `ChatClient.Builder` into multiple `@Bean` methods to create distinct clients with different default prompts or advisors without state leaking between them:

![ChatClient Builder auto-configuration log](/assets/images/2026-03-12/spring-ai-chat-client-builder-debug.png)
_Figure 1. Spring Boot startup log showing GoogleGenAiChatModel auto-configured with gemini-3.5-flash-lite._

## Registering a shared ChatClient bean

Once built, `ChatClient` is immutable and thread-safe across concurrent HTTP requests. Registering a shared bean with a `defaultSystem(...)` persona keeps service classes focused on business prompts. Calling `.system(...)` on an individual request overrides the default only for that call without mutating the shared bean:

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
            .defaultSystem("You are a helpful and concise backend software engineering assistant.")
            .build()
    }
}

fun main(args: Array<String>) {
    runApplication<GenerateTextApplication>(*args)
}
```

## Implementing text generation and structured output

Next, I built a service and REST controller covering three everyday backend patterns: a plain user prompt using the default system instruction, a per-request system prompt override, and structured DTO deserialization via `.entity()`.

### 1. Kotlin DTO for structured output

Define a flat Kotlin `data class` with descriptive property names—`BeanOutputConverter` derives the JSON Schema keys directly from these field names and types:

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

### 2. Service implementation (`TextGenerationService`)

```kotlin
package io.github.cmsong111.generate_text.service

import io.github.cmsong111.generate_text.dto.BookRecommendation
import org.springframework.ai.chat.client.ChatClient
import org.springframework.stereotype.Service

@Service
class TextGenerationService(
    private val chatClient: ChatClient
) {

    // Plain synchronous text generation with a user prompt
    fun generateSimple(prompt: String): String {
        return chatClient.prompt()
            .user(prompt)
            .call()
            .content() ?: ""
    }

    // Overrides the default system prompt for a single request
    fun generateWithSystem(systemPrompt: String, userPrompt: String): String {
        return chatClient.prompt()
            .system(systemPrompt)
            .user(userPrompt)
            .call()
            .content() ?: ""
    }

    // Deserializes the model's JSON response directly into a Kotlin DTO
    fun recommendBook(topic: String): BookRecommendation? {
        return chatClient.prompt()
            .system("You are a technical book curator. Return book details in the requested JSON format.")
            .user("Recommend one top book for the following topic or interest: '$topic'")
            .call()
            .entity(BookRecommendation::class.java)
    }
}
```

> Calling `.entity(BookRecommendation::class.java)` triggers `BeanOutputConverter`, which appends a generated JSON Schema to the prompt and deserializes the model's JSON output with Jackson. Including `jackson-module-kotlin` ensures Kotlin's non-null primary constructors bind cleanly without extra annotations.
{: .prompt-info }

### 3. REST controller (`TextGenerationController`)

Expose all three service methods over HTTP. Notice that `/api/generate/book` guards against a nullable `BookRecommendation?` return value rather than letting a null payload bubble up silently, and `/api/generate/custom` falls back to the shared `defaultSystem` whenever `systemPrompt` is omitted:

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

## Verifying with integration tests and curl

To verify both plain text generation and DTO deserialization against the live Gemini API, I wrote a `@SpringBootTest` integration suite:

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
    fun `generates plain text from live Gemini API`() {
        val prompt = "Summarize the main value of combining Spring Boot with Spring AI in one sentence."
        val result = textGenerationService.generateSimple(prompt)

        println("=== [TextGeneration] Simple Generation Result ===")
        println(result)
        assertThat(result).isNotBlank()
    }

    @Test
    fun `parses structured book recommendation into DTO`() {
        val topic = "Object-oriented design and refactoring"
        val recommendation = textGenerationService.recommendBook(topic)

        println("=== [TextGeneration] Structured Output Result ===")
        println(recommendation)
        assertThat(recommendation).isNotNull
        assertThat(recommendation?.title).isNotBlank()
    }
}
```

Running `./gradlew test` completes in about 4 seconds on the `standard` paid tier and confirms both the plain text response and `BookRecommendation` deserialization:

![TextGeneration integration test pass output](/assets/images/2026-03-12/spring-ai-text-generation-test-pass.png)
_Figure 2. JUnit 5 integration test passing with live Gemini responses and DTO binding._

Sample console output:

```text
=== [TextGeneration] Simple Generation Result ===
Combining Spring Boot with Spring AI lets backend engineers integrate LLM features using familiar Spring abstractions without rewriting their existing Java or Kotlin stack.
=================================================

=== [TextGeneration] Structured Output Result ===
BookRecommendation(
  title=Refactoring: Improving the Design of Existing Code (2nd Edition),
  author=Martin Fowler,
  genre=Software Engineering,
  summary=A practical catalog of refactoring techniques for improving internal code structure without changing external behavior.,
  reasonsToRead=[
    Teaches concrete steps to keep code readable and maintainable.,
    Shows how object-oriented principles apply to real-world codebases.,
    Builds habits for improving legacy code incrementally.
  ]
)
=================================================
```

Starting the server and hitting `/api/generate` and `/api/generate/book` with `curl` returns clean JSON payloads:

![cURL HTTP API response console](/assets/images/2026-03-12/spring-ai-generate-api-curl-response.png)
_Figure 3. Live curl responses from /api/generate and /api/generate/book._

## Production caveats and checklist

Synchronous `ChatClient` calls are easy to wire up and test, but keep these operational traps in mind before shipping to production:

> Synchronous LLM calls can stall for several seconds or longer when a model is under heavy load or generating long outputs. If you leave HTTP client timeouts unbounded on a Servlet stack, slow completions tie up Tomcat worker threads and can starve unrelated API endpoints on the same service.
{: .prompt-warning }

- **Guard live API tests in CI**: Annotate live `@SpringBootTest` classes with `@EnabledIfEnvironmentVariable(named = "SPRING_AI_GOOGLE_GENAI_API_KEY", matches = ".+")` or a dedicated JUnit tag so PR builds don't fail or burn credits unexpectedly.
- **Handle JSON conversion failures**: Prompt-based `.entity()` conversion can still fail if a model wraps JSON in extra prose or markdown fences. For strict schemas, lower the temperature or pair it with Gemini's native structured output mode (see [Structured JSON Schema outputs with Spring AI](/en/posts/spring-ai-gemini-structured-output-json-schema/)).
- **Set explicit timeouts and retries**: Configure HTTP client read timeouts and circuit breakers or fallbacks so transient upstream 5xx/429 errors degrade cleanly instead of hanging caller threads.
- **Move interactive chat to SSE**: When users wait on multi-paragraph answers, switch from `.call()` to reactive streaming—see [Streaming Gemini chat responses with Spring AI and SSE](/en/posts/spring-ai-gemini-streaming-chat-sse/).

### Pre-deploy checklist

- [ ] Inject `SPRING_AI_GOOGLE_GENAI_API_KEY` via environment variables or a secret manager with no plaintext keys in `application.yaml`.
- [ ] Confirm `jackson-module-kotlin` and `kotlin-reflect` are on the runtime classpath so `.entity()` binds Kotlin data classes without extra annotations.
- [ ] Isolate live Gemini `@SpringBootTest` suites with JUnit tags or `@EnabledIfEnvironmentVariable` so CI runs stay deterministic and free of surprise charges.
- [ ] Configure explicit HTTP read timeouts and error handling around synchronous `.call()` paths.

Official documentation and full sample repository:

{% linkpreview "https://docs.spring.io/spring-ai/reference/api/chatclient.html" %}

{% linkpreview "https://github.com/cmsong111/spring-ai-examples/tree/master/generate-text" %}
