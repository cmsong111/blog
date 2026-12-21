---
title: "How LLM function calling and tool use work under the hood"
description: "Learn how LLMs invoke external tools via JSON Schema definitions, structured tool_calls tokens, host-side execution, and tool result injection."
date: 2025-11-10 12:00:00 +0900
tags: [ai, llm, tool-calling, json-schema]
alt_url: /posts/llm-tool-use-and-function-calling-mechanisms/
mermaid: true
---

> An LLM is an autoregressive text predictor, not an execution runtime—it can't query a database or call an HTTP endpoint on its own. This post walks through the four-step feedback loop behind function calling, from JSON Schema injection and structured `tool_calls` tokens to host-side dispatch, result injection, and practical selection criteria.

---

## 1. Why LLMs need external tools

Even frontier language models share three structural limits because of how they're trained and served:

1. **Knowledge cutoff**: Weights freeze at training time, so the model can't know live order statuses, current inventory, or anything published after training.
2. **No deterministic computation**: A model predicts likely next tokens rather than running an ALU. Multi-step arithmetic, date math, and strict rule evaluation drift as chains grow longer.
3. **No external side effects**: A standalone model can't send a Slack alert, update a database row, or trigger a refund through a payment gateway.

Early integrations worked around these limits with prompt engineering—asking the model to emit text like `Action: search[query]` and parsing it with regular expressions. In practice, those parsers broke regularly on missing quotes, trailing commas, or unexpected prose wrapped around the payload.

**Function calling** (also called **tool use**) addresses this at the model and API level. Instead of relying on fragile free-form text, the model is trained to emit structured invocation payloads whenever an external lookup or action is required.

```text
[Common misconception]
"The LLM connects directly to PostgreSQL and executes SQL." (False)

[What actually happens]
"The LLM reads a tool specification and outputs structured JSON asking the host
to run a specific function with specific arguments. The host application performs
all network calls, database queries, authorization checks, and side effects." (True)
```

---

## 2. The four-step tool calling feedback loop

Tool use isn't a single API call. It runs as a four-stage ping-pong loop between your host application and the model API.

```mermaid
flowchart TD
    A["1. Host: Send prompt + JSON Schema"] --> B{"2. LLM: Need a tool?"}
    B -->|"No"| F["Return final natural-language answer"]
    B -->|"Yes"| C["3. LLM: Emit tool_calls JSON"]
    C --> D["4. Host: Validate args & run function"]
    D --> E["5. Host: Inject tool result"]
    E --> F
```

The host application owns execution privileges at every step. The model only decides *which* tool to request and extracts the *arguments* from the conversation. Whether a tool call is allowed, rate-limited, rejected, or filtered before the result goes back is completely under host control.

---

## 3. Defining tool specs and generating call tokens

### Step 1: Injecting JSON Schema tool definitions

When I send a user prompt to the model, I attach the list of available tools formatted as **JSON Schema** (Draft 7 or 2020-12). The model relies on three fields to decide whether and how to call a tool:

- `name`: The unique identifier the host uses to route the call to a local handler.
- `description`: When and why to invoke the tool, including edge conditions.
- `parameters`: Expected types, formats, defaults, and `required` keys.

Here's a complete tool definition for looking up a customer order and optional courier tracking data:

```json
{
  "type": "function",
  "function": {
    "name": "lookup_customer_order",
    "description": "Look up a customer order by orderId and return payment status, line items, and tracking info. Call this when the user asks about order status or delivery progress.",
    "parameters": {
      "type": "object",
      "properties": {
        "orderId": {
          "type": "string",
          "description": "Order identifier starting with ORD- (example: ORD-20251110-01)"
        },
        "includeTrackingDetails": {
          "type": "boolean",
          "description": "Whether to include live carrier hub location and transit events",
          "default": false
        }
      },
      "required": ["orderId"],
      "additionalProperties": false
    }
  }
}
```

> Treat `description` as part of your system prompt. The model never sees your Kotlin or Java source code, so vague descriptions trigger false-positive tool calls or malformed arguments. State the exact trigger condition, give a concrete format example, and set `additionalProperties: false` to discourage unrequested keys.
{: .prompt-info }

### Step 2: Structured `tool_calls` token generation

Suppose a user asks: `"Where is my order ORD-20251110-01 right now?"`

The model matches `ORD-20251110-01` against `orderId` and infers that `"where is ... right now"` requires `includeTrackingDetails: true`. Instead of returning natural language in `content`, it leaves `content` as `null`, populates `tool_calls`, and sets `finish_reason` to `"tool_calls"`.

```json
{
  "id": "chatcmpl-A1B2C3D4E5",
  "object": "chat.completion",
  "created": 1762743600,
  "model": "gpt-4o",
  "choices": [
    {
      "index": 0,
      "message": {
        "role": "assistant",
        "content": null,
        "tool_calls": [
          {
            "id": "call_9x8w7v6u5t4s",
            "type": "function",
            "function": {
              "name": "lookup_customer_order",
              "arguments": "{\"orderId\":\"ORD-20251110-01\",\"includeTrackingDetails\":true}"
            }
          }
        ]
      },
      "finish_reason": "tool_calls"
    }
  ]
}
```

Notice that `arguments` is a **stringified JSON payload**, not a nested JSON object. Because the model emits tokens sequentially, the API returns raw JSON text that your host must deserialize defensively—handling malformed JSON or missing required fields cleanly instead of assuming the payload is always valid.

---

## 4. Executing tools on the host and injecting results

### Step 3: Intercepting and dispatching on the host

When my Spring Boot service sees `finish_reason == "tool_calls"`, it doesn't return anything to the user yet. It intercepts the response, looks up the registered handler by `name`, deserializes `arguments` into a strongly typed DTO, and runs the backing service logic.

```kotlin
// src/main/kotlin/com/example/ai/tool/OrderToolDispatcher.kt
package com.example.ai.tool

import com.fasterxml.jackson.databind.ObjectMapper
import com.fasterxml.jackson.module.kotlin.readValue
import org.slf4j.LoggerFactory
import org.springframework.stereotype.Component

data class OrderLookupArgs(
    val orderId: String,
    val includeTrackingDetails: Boolean = false
)

data class OrderLookupResult(
    val orderId: String,
    val status: String,
    val items: List<String>,
    val courier: String?,
    val currentLocation: String?
)

@Component
class OrderToolDispatcher(
    private val objectMapper: ObjectMapper,
    private val orderService: OrderService
) {
    private val log = LoggerFactory.getLogger(javaClass)

    fun executeTool(toolName: String, argumentsJson: String): String {
        log.info("Received tool execution request: name={}, args={}", toolName, argumentsJson)

        return when (toolName) {
            "lookup_customer_order" -> {
                val args = objectMapper.readValue<OrderLookupArgs>(argumentsJson)
                val result = orderService.findOrderDetails(args.orderId, args.includeTrackingDetails)
                objectMapper.writeValueAsString(result)
            }
            else -> {
                log.error("Unknown tool requested: {}", toolName)
                throw IllegalArgumentException("Unsupported tool: $toolName")
            }
        }
    }
}
```

> Treat every argument coming from an LLM as untrusted external input. Prompt injection or hallucinated IDs can attempt unauthorized lookups across tenants or pass invalid parameters. Always enforce input validation and session-scoped authorization checks inside your host service—never inside the prompt alone.
{: .prompt-warning }

### Step 4: Tool result injection and final synthesis

After `orderService.findOrderDetails` returns, I append a `tool` role message to the conversation history and send the full history back to the model.

The `tool_call_id` field must match the `id` from the assistant's `tool_calls` entry **one-to-one**. Most LLM APIs reject the second request with a `400 Bad Request` if any `tool_call_id` is missing, duplicated, or out of sync.

```json
{
  "model": "gpt-4o",
  "messages": [
    {
      "role": "user",
      "content": "Where is my order ORD-20251110-01 right now?"
    },
    {
      "role": "assistant",
      "content": null,
      "tool_calls": [
        {
          "id": "call_9x8w7v6u5t4s",
          "type": "function",
          "function": {
            "name": "lookup_customer_order",
            "arguments": "{\"orderId\":\"ORD-20251110-01\",\"includeTrackingDetails\":true}"
          }
        }
      ]
    },
    {
      "role": "tool",
      "tool_call_id": "call_9x8w7v6u5t4s",
      "content": "{\"orderId\":\"ORD-20251110-01\",\"status\":\"SHIPPING\",\"items\":[\"Ergonomic Keyboard\"],\"courier\":\"UPS\",\"currentLocation\":\"Louisville Hub - Arrived at Facility\"}"
    }
  ]
}
```

With ground-truth data sitting in its context window, the model synthesizes a direct response without guessing:

```text
[Final model response]
"Your order ORD-20251110-01 (Ergonomic Keyboard) is currently in transit via UPS.
It arrived at the Louisville Hub facility and is moving on schedule."
```

If a tool fails with a domain error (such as an unknown order ID), don't crash the entire request with a 500 error. Return a concise error string bound to that `tool_call_id` so the model can explain the failure clearly or ask the user to double-check the ID.

---

## 5. Parallel tool calling and approach trade-offs

### Parallel tool calling

When a user asks for multiple independent lookups in a single turn—such as `"Compare tomorrow's weather in Seoul and Tokyo"`—modern models don't waste two sequential round-trips. They emit multiple entries in one `tool_calls` array:

```json
"tool_calls": [
  {
    "id": "call_weather_seoul_01",
    "function": { "name": "get_weather", "arguments": "{\"city\":\"Seoul\"}" }
  },
  {
    "id": "call_weather_tokyo_02",
    "function": { "name": "get_weather", "arguments": "{\"city\":\"Tokyo\"}" }
  }
]
```

On the host side, I dispatch these calls concurrently using `CompletableFuture` or Kotlin coroutines (`async`/`awaitAll`), then append both `tool` result messages before issuing the follow-up LLM request. That cuts network round-trips in half without complicating the prompt.

### Comparing tool integration approaches

Not every external integration needs the same abstraction layer. Choose between prompt parsing, native function calling, and MCP based on reuse and operational boundaries:

| Dimension | Prompt-based JSON parsing | Native function calling | MCP tool calling |
| :--- | :--- | :--- | :--- |
| **Parsing reliability** | Low (frequent format drift and regex breaks) | High (trained tool-call tokens + schema) | High (JSON-RPC 2.0 + standard schemas) |
| **Setup complexity** | Minimal | Low (in-process host handlers) | Moderate (Client/Server split + transport) |
| **Cross-host reuse** | None | Low (rewritten per host or framework) | High (shared across IDEs, desktop, backend) |
| **Auth and isolation** | Managed inside host app | Managed inside host app | Isolated per MCP server boundary |
| **Best fit** | Legacy models without tool APIs or quick prototypes | Domain APIs owned by one backend service | Shared internal tools across multiple AI hosts |

### When not to use function calling

Tool calling adds latency (at least two LLM calls per turn) and recurring input token overhead (every attached JSON Schema is sent on every request). Skip it in these cases:

- **Deterministic UI actions**: If the user clicks a button or submits a structured form, call the REST or RPC endpoint directly. Paying LLM latency and risking malformed arguments adds no value.
- **Predictable data needed on every turn**: If you always need the signed-in user's profile or active tenant rules, fetch them on the host and inject them into the initial prompt instead of burning an extra round-trip on a tool call.
- **Oversized tool catalogs**: Attaching 40+ tool schemas to every request inflates input token spend and lowers tool-selection accuracy. Scope the tool list per endpoint or workflow so the model only sees relevant options.
- **Multi-step workflows with branching**: Single-turn tool use stops short when step 2 depends on step 1's output or when a failed call needs recovery. Move to a [ReAct reasoning loop](/en/posts/react-pattern-agentic-reasoning-loop/) for dynamic multi-turn tasks, or adopt [MCP architecture](/en/posts/model-context-protocol-mcp-architecture/) when multiple hosts need the same tools.

> **Production pitfall: Dumping raw payloads into tool results**  
> Serializing entire database entities or 40 KB JSON arrays straight into a `tool` message burns context budget fast and buries the fields the model actually needs. Project each tool response in your host dispatcher down to the smallest set of fields required for synthesis.
{: .prompt-warning }

---

## 6. Summary and production checklist

Function calling turns a text generator into a controlled interface over your backend systems, provided you keep execution authority and validation firmly inside the host.

Before shipping function calling to production, run through this checklist:

- [ ] Write concrete trigger conditions and format examples in every `description`, and set `additionalProperties: false` on parameter schemas.
- [ ] Treat LLM-generated `arguments` as untrusted input—enforce DTO validation and tenant/user authorization inside the host dispatcher.
- [ ] Pair every `tool_calls[i].id` with a matching `tool_call_id` response, including structured error messages when execution fails.
- [ ] Scope the tool catalog per endpoint and project tool outputs to strip unused columns before injecting them into conversation history.

### References

- OpenAI Function Calling Guide:
  {% linkpreview "https://platform.openai.com/docs/guides/function-calling" %}
- JSON Schema Specification:
  {% linkpreview "https://json-schema.org/specification" %}
