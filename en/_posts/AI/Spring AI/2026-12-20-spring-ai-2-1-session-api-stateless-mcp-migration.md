---
title: "Migrating to Spring AI 2.1 Session API and Stateless MCP"
description: "Upgrade Spring AI 2.0.1 to 2.1.1 (Boot 4.2.1): migrate ChatMemory to Session API compaction and recall, adopt Stateless MCP 2026-07-28, and avoid 5 gotchas."
date: 2026-12-20 12:00:00 +0900
tags: [spring-ai, spring-boot, mcp, llm]
alt_url: /posts/spring-ai-2-1-session-api-stateless-mcp-migration/
mermaid: true
---

> Spring AI `2.1.0 GA` (November 2026) and its first maintenance release `2.1.1` (December 18, 2026) mark a structural shift toward production **agent harnesses**. Legacy `ChatMemory` is now deprecated in favor of the **Session API** with turn-aware compaction and recall, while MCP adds full support for the stateless **`2026-07-28` ("Modern") protocol**. This guide breaks down how to migrate cleanly from `2.0.1` to `2.1.1` without hitting silent regressions.

> Based on the official **Spring AI 2.1.1** (`Spring Boot 4.2.1`, `MCP Java SDK 2.2.1`, `Google GenAI Java SDK 2.7.0`) release announcements and Spring AI 2.1 Reference Documentation. Code snippets reflect the official 2.1 API signatures without separate runtime execution in this post; verify them with integration tests alongside the Spring Boot 4.2.1 upgrade notes.
{: .prompt-info }

## 1. Why upgrading from `2.0.1` to `2.1.1` matters now

Our earlier Spring AI posts—[Managing multi-turn chat sessions with MessageChatMemoryAdvisor and Redis](/en/posts/spring-ai-chat-memory-redis-gemini/), [Connecting external tools with Spring AI MCP Client](/en/posts/spring-ai-mcp-client-architecture/), and [Building Spring Boot MCP Servers over STDIO and Streamable HTTP](/en/posts/spring-ai-mcp-server-stdio-webmvc/)—all targeted `Spring AI 2.0.1` on `Spring Boot 4.1.1`. Between `2.0.1` and `2.1.1`, both the underlying SDKs and the security posture changed substantially:

| Area | `2.0.1` (previous series) | `2.1.1` (December 2026) | Production impact |
| :--- | :--- | :--- | :--- |
| **Framework baseline** | Spring Boot `4.1.1` | Spring Boot `4.2.1` | Upgrade Spring Boot and Spring AI together |
| **Conversation memory** | `ChatMemory` + `MessageChatMemoryAdvisor` | **`Session API`** (`ChatMemory` deprecated for 3.0) | Turn-boundary compaction + keyword recall |
| **MCP protocol** | Legacy (`2025-06-18`/`11-25`, stateful sessions) | **Modern (`2026-07-28`, stateless)** alongside legacy | No `Mcp-Session-Id`; `2.1.1` adds Modern STDIO clients |
| **Core SDKs** | MCP SDK 2.1.x / GenAI SDK 1.x | **MCP SDK `2.2.1`** / **GenAI SDK `2.7.0`** | Watch manual GenAI `Client` defaulting to `v1` |
| **Security fixes** | Unpatched CVEs | **16 CVEs fixed** (`2.1.0`: 13 + `2.1.1`: 3) | Directly impacts Redis memory and MCP transports |

If you already run Redis chat memory, PDF ingestion, or WebMVC MCP servers in production, four patched CVEs alone justify planning the upgrade:

- **`CVE-2026-59348`**: Incomplete escaping in `RedisChatMemoryRepository` query methods (fixed in `2.1.0` / `2.0.3`).
- **`CVE-2026-59490`**: Missing session idle timeout and max-session limits in MCP Server Streamable HTTP starters (fixed in `2.1.1` / `2.0.4`).
- **`CVE-2026-59491`**: Denial-of-service vulnerability in `ParagraphPdfDocumentReader` on crafted PDF input (fixed in `2.1.1` / `2.0.4`).
- **`CVE-2026-59493`**: Unbounded request body in Spring AI WebMVC MCP transport permitting remote heap exhaustion (fixed in `2.1.1` / `2.0.4`).

## 2. Migrating `ChatMemory` to `Session API` (compaction and recall)

In `2.0.x`, `ChatMemory` persisted a flat list of messages per `conversationId`. When a long conversation triggered `MessageWindowChatMemory` eviction, slicing raw messages risked separating a tool call from its tool result—and once evicted, older context was gone permanently.

Spring AI `2.1` deprecates `ChatMemory`, its advisors, and its repositories for removal in `3.0.0` (only `VectorStoreChatMemoryAdvisor` stays for now because sessions don't have a built-in semantic recall counterpart yet). In its place sits the **Session API**, built around an **append-only log of structured `SessionEvent` records** where the active prompt is projected from that log:

```mermaid
flowchart TD
    A["User request + sessionId"] --> B["SessionAdvisors (project active view)"]
    B --> C{"TurnCountTrigger exceeded?"}
    C -->|"Yes"| D["WindowCompactionStrategy (turn-boundary cut + summary)"]
    C -->|"No"| E["ChatModel call (ordered MessageParts)"]
    D --> E
    E -->|"Needs older turn"| F["SessionRecallTools (keyword search over full log)"]
```

### Wiring `SessionAdvisors` and `SessionRecallTools`

Add `spring-ai-starter-model-session-jdbc` and wire both the session advisors and the recall tool. Deliberately, there is **no default session ID**—omitting it fails fast instead of silently merging histories across users:

```java
@Bean
ChatClient chatClient(ChatModel chatModel, SessionService sessionService) {
    return ChatClient.builder(chatModel)
        .defaultAdvisors(SessionAdvisors.builder(sessionService)
            .compaction(
                new TurnCountTrigger(20),
                WindowCompactionStrategy.builder().lastTurns(10).build()
            )
            .build())
        .defaultTools(SessionRecallTools.builder(sessionService).build())
        .build();
}

String answer = chatClient.prompt()
    .user("What did we decide about the invoice approval threshold?")
    .advisors(SessionAdvisors.session(sessionId))
    .toolContext(Map.of(SessionRecallTools.SESSION_ID_CONTEXT_KEY, sessionId))
    .call()
    .content();
```

Two design guarantees solve the real-world headaches of long-running agents:

1. **Turn-aware, non-destructive compaction**: `WindowCompactionStrategy` always shifts its cut to a **turn boundary**, guaranteeing the model never sees an assistant reply or tool result orphaned from the user turn that triggered it. Compaction never mutates or deletes past rows—it simply appends a `CompactionBoundary` event and optional summary events that redefine the active view going forward.
2. **Full-log recall via `conversation_search`**: Everything moved out of the active prompt view remains safely in the append-only log. `SessionRecallTools` exposes `conversation_search` to the model so it can run bounded keyword lookups across compacted turns of the same session whenever a user references an older decision.

### What if you currently run `RedisChatMemoryRepository`?

Spring AI `2.1.1` ships **`JdbcSessionRepository`** out of the box (supporting PostgreSQL, MySQL, MariaDB, SQL Server, and H2 with idempotent, version-checked appends, plus `JdbcSessionRepositoryBuilderCustomizer` in `2.1.1`). Session repositories for Redis, MongoDB, Cassandra, and Neo4j are planned in the **Spring AI Session Extensions** community project before `ChatMemory` is removed in `3.0.0`. If you already operate PostgreSQL or MySQL alongside your Spring Boot app, moving straight to `JdbcSessionRepository` is the cleanest path; otherwise, upgrade to `2.1.1` first for the security fixes and stage the repository switch once the Redis session store lands.

## 3. Moving from Legacy MCP to Stateless `2026-07-28` (`MODERN`)

Legacy MCP (`2025-11-25` and earlier) requires an `initialize` handshake and a server-side `Mcp-Session-Id` session. Behind a Kubernetes Service or auto-scaling group, rolling restarts drop in-memory sessions and force clients to reconnect.

Spring AI `2.1` introduces full server and client support for the **`2026-07-28` ("Modern") MCP specification** on top of MCP Java SDK `2.2.1`:

| Aspect | Legacy MCP (`<= 2025-11-25`) | Modern MCP (`2026-07-28`) |
| :--- | :--- | :--- |
| **Lifecycle & state** | `initialize` handshake + `Mcp-Session-Id` session | **Stateless** — every request carries version & capabilities in `_meta` |
| **HTTP transport** | `POST/GET /mcp` bound to session | **POST only** (`JSON`, or short-lived `text/event-stream` for progress) |
| **Capability discovery** | Handshake response + list calls | Independent `server/discover` requests |
| **Server-initiated input** | In-call elicitation / sampling | **Multi Round-Trip Request (MRTR)** via `InputRequiredResult` + `requestState` |
| **Interoperability** | Legacy client ↔ Legacy server | Modern client ↔ Modern server (**generations cannot interoperate**) |

### Server migration: keep your `@McpTool` beans intact

Your existing `@McpTool`, `@McpResource`, `@McpPrompt`, and `@McpComplete` beans require zero code changes. Switch `protocol` to `MODERN`, and—if you run multiple replicas behind a load balancer using `InputRequiredResult`—configure a shared 32+ byte HMAC secret so any instance can unseal a retried `requestState`:

```yaml
spring:
  ai:
    mcp:
      server:
        name: order-server
        version: 0.2.0
        type: sync               # sync (McpSyncNotifier) | async (McpAsyncNotifier progress)
        protocol: MODERN         # STREAMABLE | SSE | STATELESS | MODERN
        modern:
          request-state-secret: ${MCP_REQUEST_STATE_SECRET} # >= 32 bytes, shared across replicas
```

### Client migration: side-by-side connections and `2.1.1` Modern STDIO

On the client side, Legacy and Modern connections run side by side inside the same application, and a single `ToolCallbackProvider` aggregates tools from both. With **`2.1.1`**, Modern auto-configuration now covers **STDIO** connections in addition to Streamable HTTP:

```yaml
spring:
  ai:
    mcp:
      client:
        streamable-http:
          connections:
            legacy-billing:
              url: http://localhost:8081
            modern-tickets:
              url: http://localhost:8080
              protocol: MODERN
              client-scope: PER_REQUEST # default: cheap per-call client (use SHARED for single-identity STDIO)
              listen: true              # subscribe to live tool list changes
```

Because a Modern client holds no session state, creating one per `ChatClient` request (`PER_REQUEST`, the default) is lightweight and avoids identity leakage across callers. For local Modern STDIO processes running under one application identity, set `client-scope: SHARED` alongside `listen: true` so the cached tool listing stays valid until the server signals a change or exits.

## 4. Other agent harness building blocks in `2.1.0` and `2.1.1`

Beyond sessions and Stateless MCP, four additions directly improve production reliability:

- **Ordered `MessagePart` model**: `AssistantMessage`, `UserMessage`, and `ToolResponseMessage` now store ordered parts (`TextPart`, `ReasoningPart`, `ToolCallPart`, `ToolResultPart`, `MediaPart`, `UnknownPart`). Provider-specific reasoning signatures—such as Gemini thought signatures or Anthropic thinking blocks—travel inside an `OpaquePayload` and replay unchanged across tool calls.
- **Human-in-the-loop tool confirmation and turn limits**: Annotating a sensitive action with `@Tool(description = "Book a flight", requiresConfirmation = true)` pauses the tool loop before execution so your app can collect a `ToolCallDecision` and resume with `ToolCallingManager.executeToolCalls(prompt, reply, decisions)`—even across restarts if you persist the paused prompt and reply. Built-in loop guards cap execution at **40 calls per tool and 150 total calls per turn** by default (`spring.ai.tools.limits.*`).
- **Standardized guardrail refusals**: Both provider safety filters (`FinishReasonCategory.FILTERED`) and guardrail advisor blocks (`GuardrailRefusal`) now surface through **`ContentFilteredException`** (and its subclass `GuardrailRefusalException`) when calling `ChatClient.entity(...)`, while preventing `StructuredOutputValidationAdvisor` from retrying or `SemanticCacheAdvisor` from caching refused replies.
- **`DecisionModel` and `GoogleGenAiDecisionModel` (new in `2.1.1`)**: Dedicated typed yes/no, choice, and score classification APIs returning calibrated probabilities—now backed by OpenAI, Ollama (`d1-omni:600m`), System One, and (as of `2.1.1`) Gemini via `spring-ai-starter-model-google-genai-decision`.

## 5. Five upgrade gotchas to catch before production

Most `2.0.1` → `2.1.1` upgrades compile cleanly once Spring Boot is bumped to `4.2.1`, yet five behavioral changes can surprise teams at runtime:

1. **Session IDs leaking into MCP server metadata**: `SessionRecallTools` reads `SESSION_ID_CONTEXT_KEY` from `toolContext` rather than advisor parameters. Because Spring AI forwards `toolContext` entries to MCP servers as call metadata, passing the session ID (or enabling `SessionTurnAdvisor` auto-propagation) sends your internal session ID to every MCP server you call. Register a `ToolContextToMcpMetaConverter` bean to strip `SessionRecallTools.SESSION_ID_CONTEXT_KEY` before external calls.
2. **Modern MCP `403` rejections on `Origin` headers**: `DefaultServerTransportSecurityValidator` allows no origins by default and answers `403` to any request carrying an `Origin` header (such as browser-based clients). Supply a configured `ServerHttpHeaderValidator` bean if you intentionally serve browser origins, and register a `McpTransportContextExtractor` bean whenever handlers need incoming HTTP headers or the authenticated `Principal`.
3. **Manual Google GenAI SDK `2.7.0` clients defaulting to `v1`**: Spring AI's auto-configured Gemini clients stay on `v1beta`, but if your code instantiates a Google GenAI SDK `Client` manually, SDK 2.x defaults to `v1`, which rejects function calling and preview models unless you explicitly set the API version.
4. **Security-driven behavior changes in RAG and caching**: `SemanticCacheAdvisor` now requires a `SemanticCacheScopeResolver` bean (the `CVE-2026-59417` fix—otherwise auto-configuration skips it to prevent cross-user cache leaks). `RedisVectorStore.searchByText` now auto-escapes literal filter values (remove manual escaping or queries will stop matching), and `MarkdownDocumentReader(String)` rejects glob patterns like `classpath:docs/*.md` (resolve them via `ResourcePatternResolver` and pass `List<Resource>`).
5. **Retired OpenAI default models**: Following OpenAI's December 2026 retirements of `gpt-5-mini` and `gpt-image-1-mini`, `2.1.1` switched its defaults to `gpt-5.4-mini` and `gpt-image-2.6-flare`. Always pin explicit model IDs in `application.yaml` so maintenance upgrades never silently shift latency or pricing.

## 6. Migration checklist

> **Legacy MCP and Modern (`2026-07-28`) MCP cannot talk to each other.** Flipping a shared production MCP server to `protocol: MODERN` in place will immediately break every existing Legacy client. Take advantage of Spring AI's side-by-side client support to roll out Modern endpoints alongside Legacy ones—or coordinate server and client cutovers together.
{: .prompt-warning }

- [ ] **Co-upgrade Boot and Spring AI**: Move to `Spring Boot 4.2.1` and `Spring AI 2.1.1` together to pull in all 16 CVE patches (especially `CVE-2026-59348`, `59490`, and `59493`).
- [ ] **Isolate session IDs**: Pass an explicit `sessionId` per request and strip `SESSION_ID_CONTEXT_KEY` via `ToolContextToMcpMetaConverter` when calling external MCP servers.
- [ ] **Share `request-state-secret` across replicas**: Configure a 32+ byte `spring.ai.mcp.server.modern.request-state-secret` on every instance behind a load balancer.
- [ ] **Audit SDK and security changes**: Verify manual GenAI `Client` API versions, `SemanticCacheScopeResolver` registration, `RedisVectorStore` filter escaping, and pinned model names in staging before production cutover.

### References

{% linkpreview "https://spring.io/blog/2026/11/20/spring-ai-2-1-0-GA-available-now/" %}

{% linkpreview "https://spring.io/blog/2026/12/18/spring-ai-2-1-1-and-2-0-4-available-now" %}

{% linkpreview "https://docs.spring.io/spring-ai/reference/mcp/server/modern.html" %}
