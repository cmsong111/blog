---
title: "Building Gemini tool calling with @Tool in Spring AI 2.0.1"
description: "Expose Spring beans as Gemini tools using @Tool in Spring AI 2.0.1, cap tool loops, and fix Failed to parse JSON errors with a custom exception processor."
date: 2026-04-30 12:00:00 +0900
tags: [spring-ai, gemini, tool-calling, json-schema, rest-api]
alt_url: /posts/spring-ai-gemini-tool-calling-function-callbacks/
mermaid: true
image:
  path: /assets/images/2026-04-30/tool-calling-test-pass.png
  alt: Console output showing Spring AI Gemini tool calling unit and integration tests passing
---

> LLMs can't read your live database or query internal APIs on their own. Spring AI 2.0.1 bridges that gap by turning `@Tool`-annotated Spring bean methods into JSON Schema definitions that Gemini invokes during a chat turn. In this post, I'll wire up order lookup tools with call limits and fix a Spring AI 2.0.1 bug where tool exceptions crash `GoogleGenAiChatModel` with `Failed to parse JSON`.

> Tested with Spring Boot 4.1.1, Kotlin 2.3.21, Spring AI 2.0.1, and `gemini-3.5-flash-lite`.
{: .prompt-info }

---

## How the tool calling loop works

When you pass a `@Tool` bean to `ChatClient`, Spring AI's `ToolCallingAdvisor` runs a multi-turn loop between Gemini and your Spring application without exposing those intermediate round trips to the HTTP caller (for a deeper look at the underlying protocol, see [LLM tool use and function calling mechanisms](/en/posts/llm-tool-use-and-function-calling-mechanisms/)).

From the client's perspective, this is a single HTTP `POST`. Under the hood, Spring AI makes two LLM round trips: on turn 1, Gemini inspects the prompt and the generated JSON Schema and returns a structured `FunctionCall`; `ToolCallingAdvisor` invokes `getOrderStatus("ORD-1002")` reflectively, serializes the returned DTO as a `FunctionResponse` JSON payload, and sends it back on turn 2 so Gemini can synthesize the final answer.

```mermaid
flowchart TD
    Req["POST /api/tools/chat (Check ORD-1002)"] --> Turn1["Turn 1: prompt + @Tool JSON Schema"]
    Turn1 --> Call["Gemini FunctionCall (getOrderStatus)"]
    Call --> Exec["ToolCallingAdvisor invokes OrderTools bean"]
    Exec --> Turn2["Turn 2: send FunctionResponse JSON"]
    Turn2 --> Final["Gemini final natural-language answer -> 200 OK"]
```

### Choosing `@Tool` vs. `FunctionCallback` vs. MCP server

Spring AI offers three ways to expose tools, depending on whether tool definitions are static, tenant-scoped at runtime, or shared across services:

| Registration style | Definition timing | Best fit | Caveat |
| :--- | :--- | :--- | :--- |
| Declarative `@Tool` bean | Compile / startup time | In-process DB lookups and internal service calls in the same JVM | Hard to generate schemas dynamically per tenant at runtime |
| Programmatic `FunctionCallback` | Runtime | Per-tenant tool sets, OpenAPI-driven dynamic tool registration | More boilerplate and manual schema wiring than `@Tool` |
| MCP server (stdio / HTTP) | Separate process or service | Cross-team or multi-agent tool catalogs shared across languages | Extra network and operational overhead for 2–3 local methods |

**When not to use tool calling directly**: Don't expose destructive write operations (refunds, account deletion, bulk updates) to an unguarded tool loop without a human approval step and strict authorization checks—one prompt injection is enough to trigger unintended mutations. Also skip tool calling for deterministic workflows where a regular REST endpoint already knows which database query to run; paying for two LLM round trips just to route a fixed lookup adds latency and token cost for zero benefit.

---

## Project setup and loop guardrails

The complete working module is available in [spring-ai-examples (`tool-calling`)](https://github.com/cmsong111/spring-ai-examples/tree/master/tool-calling).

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
    implementation("tools.jackson.module:jackson-module-kotlin")

    testImplementation("org.springframework.boot:spring-boot-starter-test")
    testImplementation("org.jetbrains.kotlin:kotlin-test-junit5")
}
```

### `application.yaml`

Always cap tool invocations per request. A confused model retrying a failing lookup in a tight loop can burn through your token quota and hold Tomcat servlet threads open until timeout. Setting `on-limit-exceeded: return-error-response` ensures that when a loop hits either limit, Spring AI returns a structured limit-reached message back to Gemini so the model can stop cleanly and explain the issue to the user rather than aborting the HTTP request with a `500`:

```yaml
server:
  port: 8088

spring:
  application:
    name: tool-calling
  ai:
    google:
      genai:
        api-key: ${SPRING_AI_GOOGLE_GENAI_API_KEY:demo-key}
        chat:
          model: gemini-3.5-flash-lite
    tools:
      # Return tool errors to the model instead of aborting the whole request
      throw-exception-on-error: false
      limits:
        # Cap at 5 calls per tool and 10 total calls in a single request
        max-calls-per-tool-default: 5
        max-total-tool-calls: 10
        on-limit-exceeded: return-error-response

logging:
  level:
    # Log tool arguments and serialized responses during local debugging
    org.springframework.ai.model.tool: DEBUG
```

---

## Writing business tools with `@Tool` and `@ToolParam`

The `description` strings on `@Tool` and `@ToolParam` aren't documentation comments—they are the prompt contract Gemini uses to decide **when** to call a method and **how** to format its arguments. Under the hood, Spring AI scans `@Tool` methods with `MethodToolCallbackProvider`, inspects parameter types and `@ToolParam` metadata via reflection, and generates the JSON Schema attached to every turn. Vague descriptions or missing format examples lead to malformed inputs or skipped tool calls.

### `tools/OrderTools.kt`

```kotlin
package io.github.cmsong111.tool_calling.tools

import io.github.cmsong111.tool_calling.dto.DeliveryStatus
import io.github.cmsong111.tool_calling.dto.OrderStatus
import org.slf4j.LoggerFactory
import org.springframework.ai.tool.annotation.Tool
import org.springframework.ai.tool.annotation.ToolParam
import org.springframework.stereotype.Component
import java.time.LocalDate

@Component
class OrderTools {

    private val log = LoggerFactory.getLogger(javaClass)

    private val orders: Map<String, OrderStatus> = listOf(
        OrderStatus("ORD-1001", "Namju Kim", "Mechanical Keyboard", DeliveryStatus.DELIVERED, "UPS", "6894-1234-0001", LocalDate.of(2026, 10, 8)),
        OrderStatus("ORD-1002", "Namju Kim", "27-inch Monitor", DeliveryStatus.SHIPPED, "FedEx", "4021-5678-0002", LocalDate.of(2026, 10, 13)),
        OrderStatus("ORD-1003", "Younghee Lee", "Wireless Mouse", DeliveryStatus.PREPARING, null, null, LocalDate.of(2026, 10, 15)),
        OrderStatus("ORD-1004", "Chulsoo Park", "USB-C Hub", DeliveryStatus.CANCELLED, null, null, null),
    ).associateBy { it.orderId }

    @Tool(description = "Look up an order's item name, delivery status, carrier, tracking number, and estimated delivery date by order ID. Order IDs use the format 'ORD-' followed by 4 digits.")
    fun getOrderStatus(
        @ToolParam(description = "Order ID to look up (example: ORD-1002)") orderId: String
    ): OrderStatus {
        log.info("[Tool] getOrderStatus(orderId={})", orderId)

        val normalized = orderId.trim().uppercase()
        require(ORDER_ID_PATTERN.matches(normalized)) {
            "Invalid order ID format: '$orderId'. Expected 'ORD-' followed by 4 digits (example: ORD-1002)."
        }

        return orders[normalized] ?: throw OrderNotFoundException(normalized)
    }

    @Tool(description = "List all orders placed by a customer using their full name.")
    fun findOrdersByCustomer(
        @ToolParam(description = "Customer full name (example: Namju Kim)") customerName: String
    ): List<OrderStatus> {
        log.info("[Tool] findOrdersByCustomer(customerName={})", customerName)
        require(customerName.isNotBlank()) { "Customer name must not be blank." }

        return orders.values.filter { it.customerName == customerName.trim() }
    }

    companion object {
        private val ORDER_ID_PATTERN = Regex("^ORD-\\d{4}$")
    }
}
```

Notice the defensive input validation inside `getOrderStatus`. Treat model-supplied arguments exactly like untrusted user input: trim whitespace, normalize case, and validate against a strict regex (`^ORD-\d{4}$`) before querying any repository.

---

## Fixing the Spring AI 2.0.1 JSON parsing bug on tool exceptions

During integration testing, I asked the chatbot about a nonexistent order (`ORD-9999`). Even with `throw-exception-on-error: false`, the entire request failed with an unhandled `500` error.

> **Spring AI 2.0.1 `GoogleGenAiChatModel` tool exception bug**:
> When `OrderTools` throws `OrderNotFoundException`, Spring AI's default `DefaultToolExecutionExceptionProcessor` returns the raw exception message as a plain string (`"Order ORD-9999 not found"`).
> However, the Google GenAI SDK requires every `FunctionResponse` payload to be a JSON object (`Map`). `GoogleGenAiChatModel` runs `JsonParser.fromJson` unconditionally on the tool result string, throwing `org.springframework.ai.retry.NonTransientAiException: Failed to parse JSON` whenever a plain string comes back.
{: .prompt-warning }

The fix is a one-line custom `ToolExecutionExceptionProcessor` bean that wraps every tool exception message in a valid JSON object (`{"error": "..."}`) before handing it back to the model.

### `ToolCallingApplication.kt`

```kotlin
@SpringBootApplication
class ToolCallingApplication {

    @Bean
    fun chatClient(builder: ChatClient.Builder): ChatClient {
        return builder
            .defaultSystem(
                """
                You are a customer support assistant for an online store.
                For any question requiring live data such as orders, shipping, or weather, always call the provided tools before answering.
                If a tool returns an error, explain it politely to the customer and never guess or fabricate details.
                """.trimIndent()
            )
            .build()
    }

    /**
     * Wrap tool exception messages as a JSON object to prevent
     * GoogleGenAiChatModel from throwing Failed to parse JSON.
     */
    @Bean
    fun toolExecutionExceptionProcessor(): ToolExecutionExceptionProcessor {
        return ToolExecutionExceptionProcessor { exception ->
            JsonParser.toJson(mapOf("error" to exception.message))
        }
    }
}
```

![Comparison of default tool exception parsing failure and custom JSON processor](/assets/images/2026-04-30/tool-calling-exception-json-handling.png)
_Figure 1. `DefaultToolExecutionExceptionProcessor` triggering `Failed to parse JSON` versus graceful recovery after wrapping errors as JSON._

With that bean registered, Gemini receives `{"error": "Order ORD-9999 not found"}` cleanly and responds to the user with a polite message asking them to double-check the order number. Pairing `throw-exception-on-error: false` with this JSON wrapper also keeps recoverable validation failures—like a mistyped order ID format—inside the conversation loop so the model can ask a clarifying question instead of aborting the session with a `500`.

---

## Binding tools in `ChatClient` and verifying locally

In the service layer, attach only the tool beans relevant to that endpoint using `.tools(...)`. Keeping a separate `chatWithoutTools` method also makes it easy to compare grounded tool responses against baseline model behavior during regression tests—confirming that live order queries actually hit `OrderTools` instead of hallucinating shipping numbers from the prompt.

### `service/ToolCallingService.kt`

```kotlin
@Service
class ToolCallingService(
    private val chatClient: ChatClient,
    private val orderTools: OrderTools,
    private val weatherTools: WeatherTools
) {

    fun chat(message: String): String {
        return chatClient.prompt()
            .user(message)
            .tools(orderTools, weatherTools)
            .call()
            .content() ?: ""
    }

    fun chatWithoutTools(message: String): String {
        return chatClient.prompt()
            .user(message)
            .call()
            .content() ?: ""
    }
}
```

### Running the Gradle suite and curl verification

Run the unit and integration suite to verify JSON Schema generation, the custom exception processor, and multi-tool orchestration:

```bash
./gradlew :tool-calling:test
```

![Console output showing tool calling unit and integration tests passing](/assets/images/2026-04-30/tool-calling-test-pass.png)
_Figure 2. Unit and integration test suite covering schema generation, JSON error wrapping, and live Gemini tool calls._

Now test the live endpoint with `curl` to confirm Gemini invokes `OrderTools.getOrderStatus("ORD-1002")` and returns the live shipping status:

```bash
curl -s -X POST http://localhost:8088/api/tools/chat \
  -H "Content-Type: application/json" \
  -d '{"message": "Check the delivery status for order ORD-1002"}' | jq .
```

![Curl output and backend logs for a live Gemini OrderTools call](/assets/images/2026-04-30/tool-calling-order-status-curl.png)
_Figure 3. Gemini invoking `OrderTools` with `ORD-1002` and returning a live shipping summary._

```json
{
  "answer": "Your 27-inch Monitor (ORD-1002) is currently shipped via FedEx with tracking number 4021-5678-0002. The estimated delivery date is October 13, 2026."
}
```

---

## Production caveats and checklist

- **Keep tool schemas scoped per endpoint**: Every `@Tool` bean you attach is serialized into the prompt on every turn. Registering all beans globally inflates input token counts and increases accidental tool invocations.
- **Need live web results instead of internal DB lookups?** For open-ended external facts, pair Gemini with built-in web search instead of maintaining custom scraper tools—see [Google Search Grounding with Spring AI and Gemini](/en/posts/spring-ai-gemini-search-grounding/).

### Pre-deploy checklist

- [ ] Register a custom `ToolExecutionExceptionProcessor` returning `{"error": "..."}` whenever running Spring AI 2.0.1 with `spring-ai-starter-model-google-genai`.
- [ ] Set `max-calls-per-tool-default` and `max-total-tool-calls` in `application.yaml` to cap runaway loops.
- [ ] Validate format regexes, authorization scopes, and read-only boundaries inside every `@Tool` method.
- [ ] Attach only the tool beans required for each endpoint rather than registering every tool globally.

### References

{% linkpreview "https://docs.spring.io/spring-ai/reference/api/tools.html" %}
{% linkpreview "https://ai.google.dev/gemini-api/docs/function-calling" %}

> The complete source code for this walkthrough is in [cmsong111/spring-ai-examples/tool-calling](https://github.com/cmsong111/spring-ai-examples/tree/master/tool-calling).
