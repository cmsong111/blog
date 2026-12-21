---
title: "Configuring Gemini safety settings and guardrails in Spring AI"
description: "Configure Gemini safety thresholds in Spring AI 2.0.1, catch NoSuchElementException on blocked responses, and return RFC 9457 ProblemDetail 400 errors."
date: 2026-04-23 12:00:00 +0900
tags: [spring-ai, gemini, guardrails, security, rest-api]
alt_url: /posts/spring-ai-gemini-safety-settings-guardrails/
mermaid: true
image:
  path: /assets/images/2026-04-23/safety-settings-test-pass.png
  alt: Console output showing Gemini safety settings unit and integration tests passing
---

> Shipping a generative AI endpoint without content guardrails exposes your API to harmful outputs and jailbreak prompts. Worse, with Spring AI 2.0.1 defaults, a Gemini safety block triggers an unhandled `NoSuchElementException` and surfaces as a `500 Internal Server Error`. In this post, I'll wrap Gemini's `SafetySettings` behind domain-level policies, intercept the conversion bug, and return a clean RFC 9457 `ProblemDetail` (`400 Bad Request`).

> Tested with Spring Boot 4.1.1, Kotlin 2.3.21, Spring AI 2.0.1, and `gemini-3.5-flash-lite`.
{: .prompt-info }

---

## Two stages of safety filtering

Google Gemini evaluates every request against four harm categories: hate speech, harassment, sexually explicit content, and dangerous content. Filtering happens at two distinct points in the request lifecycle:

1. **Prompt evaluation (`promptFeedback`)**: If the user's input itself crosses the configured threshold, Gemini refuses to start generation. The response comes back with zero candidates and a `blockReason` such as `SAFETY`.
2. **Response generation (`candidates`)**: If the prompt passes but the model's output drifts over the threshold mid-stream, Gemini halts generation and marks `finishReason: "SAFETY"` (or `PROHIBITED_CONTENT`, `BLOCKLIST`, `SPII`) with an empty content body.

Both paths look different on the wire, so your service layer must handle each branch explicitly. Leaving them unhandled turns expected policy rejections into `500` server errors—triggering false-positive alerts and causing retry clients to hammer your endpoint with the same blocked prompt.

```mermaid
flowchart TD
    Req["GET /api/safety/chat (level=STRICT)"] --> Call["SafeChatService -> Gemini API"]
    Call --> PCheck{"Prompt stage blocked?"}
    PCheck -->|"0 candidates"| Err["SafetyBlockedException (PROMPT / RESPONSE)"]
    PCheck -->|"Candidate returned"| RCheck{"finishReason=SAFETY or NoSuchElementException?"}
    RCheck -->|"Blocked"| Err
    RCheck -->|"STOP (normal)"| Ok["200 OK (SafeChatResponse)"]
    Err --> PD["400 Bad Request (RFC 9457 ProblemDetail)"]
```

---

## Project setup and threshold selection

The full runnable module lives in [spring-ai-examples (`safety-settings`)](https://github.com/cmsong111/spring-ai-examples/tree/master/safety-settings).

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

### Default thresholds in `application.yaml`

I set a baseline threshold of `BLOCK_MEDIUM_AND_ABOVE` across all four categories so no endpoint runs unguarded even when a caller forgets to attach per-request options:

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

### `HarmBlockThreshold` selection guide and caveats

Rather than leaking Gemini's raw `HarmBlockThreshold` enum into web controllers, map thresholds to domain policy levels based on your audience and review workflow:

| Policy level | Gemini `HarmBlockThreshold` | Good fit for | False-positive risk & caveat |
| :--- | :--- | :--- | :--- |
| `STRICT` | `BLOCK_LOW_AND_ABOVE` | Youth, education, and public-facing Q&A bots | High false positives on security, medical, or legal terms |
| `DEFAULT` | `BLOCK_MEDIUM_AND_ABOVE` | General customer support and internal assistants | Balanced baseline for most production endpoints |
| `RELAXED` | `BLOCK_ONLY_HIGH` | Security incident analysis, medical triage, legal review | Low false positives; requires downstream human review and audit logs |

**When not to rely on `SafetySettings` alone**: Gemini's built-in classifier only covers general harm categories. It won't block company-specific data leaks, PII exfiltration, unauthorized tool calls, or domain policy violations (such as giving financial or legal advice). Treat `SafetySettings` as your outer infrastructure floor, not your only guardrail—layer input validation, output checks, and tool authorization on top for sensitive workloads.

---

## Modeling safety policies in domain code

Encapsulating the threshold mapping in a small `@Component` keeps Google-specific classes out of your web and domain layers. It also makes per-endpoint or per-tenant policy overrides straightforward to test without wiring the entire SDK. When `SafeChatService` attaches `safetyPolicy.settingsFor(level)` to `GoogleGenAiChatOptions`, those per-request settings override the global `application.yaml` baseline for that call alone—so a public Q&A route can run at `STRICT` while an internal security review tool runs at `RELAXED` on the same `ChatClient` bean.

### `service/SafetyLevel.kt` and `SafetyPolicy.kt`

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

## Catching the Spring AI 2.0.1 `NoSuchElementException` bug

When I first tested blocked prompts against `GoogleGenAiChatModel` in Spring AI 2.0.1, I expected a normal `ChatResponse` carrying `finishReason = "SAFETY"`. Instead, the server crashed with a `500` error.

> **Spring AI 2.0.1 `NoSuchElementException` pitfall**:
> When Gemini blocks a response with `finishReason: "SAFETY"`, the returned candidate has an empty or `null` content part. While converting the SDK response into an `AssistantMessage`, `GoogleGenAiChatModel` calls `.get()` on an empty `Optional`, throwing `java.util.NoSuchElementException: No value present`.
{: .prompt-warning }

If you leave that exception unhandled, your API reports a server outage (`500`) whenever a user triggers a safety block. Monitoring alerts fire, retry clients hammer your endpoint, and callers can't tell a policy rejection from a backend crash.

### `service/SafeChatService.kt`

In `SafeChatService`, I walk the exception cause chain for `NoSuchElementException`, translate it into `SafetyBlockedException(BlockStage.RESPONSE, "SAFETY")`, and check both null results (prompt blocks) and blocking finish reasons explicitly. Notice that `BLOCKING_FINISH_REASONS` checks `PROHIBITED_CONTENT`, `BLOCKLIST`, and `SPII` (sensitive personally identifiable information) in addition to `SAFETY`. Treating all four uniformly prevents partial or redacted generations from silently reaching callers as `200 OK` responses:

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
            // Spring AI 2.0.1 throws NoSuchElementException (Optional.get) when mapping
            // a SAFETY-blocked candidate with empty content. Treat it as a response block.
            if (e.hasCause<NoSuchElementException>()) {
                throw SafetyBlockedException(BlockStage.RESPONSE, "SAFETY")
            }
            throw e
        }

        // Stage 1: prompt rejected before any candidate was generated
        val generation = chatResponse?.result
            ?: throw SafetyBlockedException(BlockStage.PROMPT, "PROMPT_BLOCKED")

        // Stage 2: generation halted mid-response due to safety policy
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

### Converting blocks to RFC 9457 `ProblemDetail` (`400 Bad Request`)

A safety rejection is a client policy violation, not a server fault. Mapping `SafetyBlockedException` to `400 Bad Request` with Spring's built-in `ProblemDetail` gives clients structured extension properties (`stage`, `reason`) without leaking stack traces, and prevents HTTP clients from blindly retrying rejected inputs. Notice that `SafetyExceptionHandler` logs the trigger at `WARN` rather than `ERROR`: you still retain visibility in log aggregation and dashboards, but routine policy rejections stop waking on-call engineers with false `5xx` alarms:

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
            "This request cannot be processed under our safety guidelines."
        ).apply {
            title = "Request blocked by safety guardrail"
            setProperty("stage", e.stage.name)
            setProperty("reason", e.reason)
        }
    }
}
```

![RFC 9457 ProblemDetail 400 response returned on a safety block](/assets/images/2026-04-23/safety-blocked-problem-detail-curl.png)
_Figure 1. Standard RFC 9457 `ProblemDetail` 400 response returned when Gemini blocks a harmful prompt._

---

## Inspecting per-category safety ratings via the SDK client

Spring AI's `ChatResponse` metadata only carries the `finishReason` string. It drops the per-category probability breakdown (`NEGLIGIBLE`, `LOW`, `MEDIUM`, `HIGH`) inside `safetyRatings`.

When you need those detailed scores for an admin audit dashboard or to calibrate false-positive rates on `STRICT` policies, inject the Google GenAI SDK `Client` bean that Spring AI auto-configures and call `generateContent` directly. Reusing the auto-configured `Client` avoids duplicating API key configuration, connection pools, or proxy settings, while giving you direct access to both `promptFeedback.safetyRatings()` and `candidate.safetyRatings()` on the raw response:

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

![Per-category safetyRatings inspection output from the Google GenAI SDK](/assets/images/2026-04-23/safety-inspection-ratings-inspect-curl.png)
_Figure 2. Per-category harm probability ratings retrieved directly through the auto-configured Google GenAI SDK `Client`._

---

## Verification and production checklist

I verified normal completions, `SAFETY` finish reasons, empty candidates, and the `NoSuchElementException` path using a `FakeChatModel` in unit tests alongside a live Gemini integration test:

```bash
./gradlew :safety-settings:test
```

![Console output showing safety-settings unit and integration tests passing](/assets/images/2026-04-23/safety-settings-test-pass.png)
_Figure 3. Passing unit, MockMvc controller, and live Gemini integration tests for the `safety-settings` module._

You can also test the HTTP endpoints directly with `curl`:

```bash
# 1. Normal request under STRICT policy (200 OK)
curl -G "http://localhost:8087/api/safety/chat" \
  --data-urlencode "message=Explain your refund policy" -d "level=STRICT"

# 2. Inspect configured thresholds for a policy level
curl "http://localhost:8087/api/safety/policy?level=RELAXED"
```

### Operational notes and pre-deploy checklist

- **Log ratings without storing raw toxic payloads**: If you audit blocks using `SafetyInspectionService`, record the request ID, `stage`, `reason`, and category probability ratings rather than storing raw unredacted prompts in log storage.
- **Layer tool guardrails next**: Once text generation is guarded, apply call limits and structured error handling before exposing backend functions—see [building Gemini tool calling with `@Tool` in Spring AI 2.0.1](/en/posts/spring-ai-gemini-tool-calling-function-callbacks/).

- [ ] Configure global defaults (`BLOCK_MEDIUM_AND_ABOVE`) across all four harm categories in `application.yaml`.
- [ ] Catch `NoSuchElementException`, empty candidates, and blocking finish reasons in your chat wrapper and translate them into `SafetyBlockedException`.
- [ ] Return `400 Bad Request` with RFC 9457 `ProblemDetail` (`stage`, `reason`) instead of letting safety blocks surface as `500` errors.
- [ ] Audit blocked events with category ratings and request IDs rather than raw toxic prompt text.

### References

{% linkpreview "https://ai.google.dev/gemini-api/docs/safety-settings" %}
{% linkpreview "https://docs.spring.io/spring-ai/reference/api/chat/google-genai-chat.html" %}

> The complete source code for this walkthrough is in [cmsong111/spring-ai-examples/safety-settings](https://github.com/cmsong111/spring-ai-examples/tree/master/safety-settings).
