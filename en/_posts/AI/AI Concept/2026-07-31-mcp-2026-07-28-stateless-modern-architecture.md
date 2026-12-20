---
title: "Modern stateless MCP 2026-07-28 architecture and spec evolution"
description: "How MCP 2026-07-28 drops initialize and Mcp-Session-Id for a stateless core, adds server/discover, MRTR, subscriptions/listen, caching, and deprecates 3 APIs."
date: 2026-07-31 12:00:00 +0900
tags: [ai, mcp, architecture]
alt_url: /posts/mcp-2026-07-28-stateless-modern-architecture/
mermaid: true
---

> My earlier [Model Context Protocol architecture overview](/en/posts/model-context-protocol-mcp-architecture/) covered the original **`2024-11-05`** specification built around HTTP+SSE and a stateful `initialize` handshake. On July 28, 2026, MCP shipped **`2026-07-28`**—the largest revision since launch—dropping protocol-level sessions and handshakes in favor of a **stateless ("Modern") core**. This post traces the specification's evolution across all five releases, explains what changed under the hood, and outlines how to run Legacy and Modern stacks side by side.

> Grounded in the official **MCP `2026-07-28` Specification** and changelog (`modelcontextprotocol.io/specification/2026-07-28/changelog`). Illustrative JSON-RPC examples follow the official wire schema; for Spring Boot implementation details, see [Migrating to Spring AI 2.1 Session API and Stateless MCP](/en/posts/spring-ai-2-1-session-api-stateless-mcp-migration/).
{: .prompt-info }

## 1. How the MCP specification evolved (`2024-11-05` to `2026-07-28`)

Instead of semantic versioning (`1.0`, `2.0`), MCP versions its specification by release date (`YYYY-MM-DD`). The official `Versioning and Compatibility` guide now divides the protocol into two distinct eras: **Legacy** (`2025-11-25` and earlier, where clients open a stateful session via an `initialize` handshake) and **Modern** (`2026-07-28` and later, where every request is self-describing and stateless).

| Spec revision | Protocol era | Major milestones |
| :--- | :--- | :--- |
| **`2024-11-05`** | Legacy (initial) | `stdio` and `HTTP+SSE` transports, `initialize` handshake, Tools, Resources, and Prompts |
| **`2025-03-26`** | Legacy | Replaced `HTTP+SSE` with **Streamable HTTP**, added OAuth 2.1, tool annotations (`readOnlyHint`, `destructiveHint`), audio content, and completions |
| **`2025-06-18`** | Legacy | Removed JSON-RPC batching, added **Structured Tool Output**, **Elicitation**, Resource Links, and the `MCP-Protocol-Version` header |
| **`2025-11-25`** | Legacy (final) | Added experimental async **Tasks**, formal **Extensions**, OpenID Connect Discovery, CIMD, and URL-mode elicitation |
| **`2026-07-28`** | **Modern (latest)** | Removed `initialize` and `Mcp-Session-Id` (stateless core), per-request `_meta`, `server/discover`, MRTR (`InputRequiredResult`), `subscriptions/listen`, `Mcp-Method`/`Mcp-Name` headers, caching (`ttlMs`/`cacheScope`), Tasks moved to an official extension, and `Roots`/`Sampling`/`Logging` deprecated |

Alongside `2026-07-28`, the maintainers introduced a predictable release cadence targeting **`2027-03-30`** for the next revision and adopted a formal feature lifecycle policy (`SEP-2596`) guaranteeing at least a twelve-month window between deprecation and removal.

## 2. Why MCP dropped sessions and the `initialize` handshake

Even after `2025-03-26` replaced split `HTTP+SSE` endpoints with Streamable HTTP, Legacy MCP remained stateful at the transport layer: a client still had to run `initialize` and `notifications/initialized` to obtain a `Mcp-Session-Id`. That worked smoothly for local `stdio` subprocesses, yet it created three recurring friction points in distributed production clusters:

1. **Sticky sessions and horizontal scaling**: Putting multiple MCP server replicas behind a load balancer meant pinning `Mcp-Session-Id` traffic to one pod or standing up a shared session store just to track protocol state.
2. **Rolling deployments and serverless cold starts**: Whenever a Kubernetes pod restarted or a serverless container (Cloud Run, AWS Lambda) scaled to zero, in-memory sessions vanished and forced clients through a full reconnect and handshake cycle.
3. **Uncacheable discovery responses**: Because `tools/list` and `resources/list` were allowed to vary per connection, gateways and clients could not safely cache tool catalogs across requests.

`2026-07-28` (`SEP-2567`, `SEP-2575`) removes protocol-level state altogether so any instance can serve any request:

```mermaid
flowchart TD
    A["Client Request (POST /mcp + _meta)"] --> B["API Gateway (Mcp-Method / Mcp-Name)"]
    B --> C["Any Stateless MCP Server Replica"]
    C -->|"Need discovery"| D["server/discover (versions & capabilities)"]
    C -->|"Need user input"| E["InputRequiredResult (MRTR retry)"]
    C -->|"Completed"| F["Complete Result (ttlMs & cacheScope)"]
```

- **Self-describing `_meta` on every request**: Protocol version and client capabilities move out of connection startup and into each request's `_meta` block (`io.modelcontextprotocol/protocolVersion`, `io.modelcontextprotocol/clientCapabilities`, and optionally `io.modelcontextprotocol/clientInfo`). Servers identify themselves in each response's `_meta` via `io.modelcontextprotocol/serverInfo`. Version mismatches fail explicitly with `UnsupportedProtocolVersionError`.
- **Mandatory `server/discover` RPC**: Every Modern server must implement `server/discover` to advertise its supported protocol versions, capabilities, and identity. Clients may call it upfront to pick a version, or send it as a backward-compatibility probe on `stdio` before falling back to Legacy `initialize`.
- **Stateless protocol, stateful applications**: Dropping protocol sessions does not ban stateful business workflows. If an application needs cross-call state (such as a shopping cart or draft transaction), the server mints an explicit handle—like `basket_id`—and returns it in tool output so subsequent calls pass it back as an ordinary tool argument. Making state explicit also makes it visible to the model instead of hiding it inside transport headers.

```json
{
  "jsonrpc": "2.0",
  "id": 101,
  "method": "tools/call",
  "params": {
    "name": "get_order_status",
    "arguments": { "orderId": "ORD-1002" },
    "_meta": {
      "io.modelcontextprotocol/protocolVersion": "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities": {},
      "io.modelcontextprotocol/clientInfo": {
        "name": "order-agent",
        "version": "2.1.0"
      }
    }
  }
}
```

## 3. Redesigning server-initiated input with MRTR (`InputRequiredResult`)

Without a persistent session, a server can no longer hold an open SSE stream to send arbitrary reverse requests (`elicitation/create`, `sampling/createMessage`) back to the client.

`2026-07-28` replaces open-stream callbacks with **Multi Round-Trip Requests (MRTR, `SEP-2322`)**. Every MCP result object now includes a required **`resultType`** discriminator:

| `resultType` value | Meaning | Client behavior |
| :--- | :--- | :--- |
| **`"complete"`** | Ordinary finished result (clients treat missing `resultType` from older servers as `"complete"`) | Consume final payload |
| **`"input_required"`** | Interim `InputRequiredResult` carrying `inputRequests` that the server needs before finishing | Collect user input, then retry the original request with `inputResponses` |

Server-initiated prompts may now occur **only** while the server is actively processing a client request (`SEP-2260`), ensuring every user prompt traces back to an action the user or agent triggered. When a deployment tool needs to ask "Which environment should I target?", it returns `resultType: "input_required"` along with an opaque **`requestState`** string (which clients must not interpret or modify, and servers typically sign or encrypt for integrity) and closes the HTTP request cleanly. Once the user answers, the client retries the call with `inputResponses`, and any replica behind the load balancer can complete the operation.

## 4. Transport, subscriptions, and operational standardization

Beyond removing sessions, `2026-07-28` aligns MCP traffic with standard web gateways, caches, and observability pipelines:

1. **HTTP GET and `Last-Event-ID` removed in favor of `subscriptions/listen`**: Legacy Streamable HTTP split change notifications across an always-on `HTTP GET` stream and per-resource `resources/subscribe`, while expecting servers to buffer messages for `Last-Event-ID` stream resumption. `2026-07-28` removes `HTTP GET`, `resources/subscribe`/`resources/unsubscribe`, and SSE resumability (along with `ping` and `notifications/roots/list_changed`). Instead, clients opt into specific change types (`toolsListChanged`, `promptsListChanged`, `resourcesListChanged`, `resourceSubscriptions`) over a single long-lived POST response stream called **`subscriptions/listen`** (tagged with `io.modelcontextprotocol/subscriptionId`). Request-scoped notifications such as `notifications/progress` and `notifications/message` still travel on the originating request's response stream, and if a response stream breaks mid-flight, the client re-issues the call with a new request ID.
2. **Header-based routing (`MCP-Protocol-Version`, `Mcp-Method`, and `Mcp-Name`)**: Streamable HTTP requests carry standard `MCP-Protocol-Version` and `Mcp-Method` headers, while `tools/call`, `resources/read`, and `prompts/get` requests also require **`Mcp-Name`** carrying the target name or URI (`SEP-2243`). API gateways, load balancers, and WAFs can route, audit, or rate-limit individual tool calls without parsing JSON bodies—and servers reject requests where headers and body disagree.
3. **Cacheable discovery and reads (`ttlMs`, `cacheScope`)**: List and resource read results now carry `ttlMs` and `cacheScope` hints modeled on HTTP `Cache-Control` (`SEP-2549`). Combined with the rule that list endpoints cannot vary per connection, clients no longer need a persistent notification stream just to avoid stale tool catalogs.
4. **W3C Trace Context and hardened OAuth**: Standardizing `traceparent`, `tracestate`, and `baggage` keys in `_meta` (`SEP-414`) lets a single OpenTelemetry trace follow a request from the host app through the MCP client, MCP server, and downstream services. On the authorization side, remote HTTP servers add RFC 9207 issuer validation and move away from Dynamic Client Registration (DCR) toward **Client ID Metadata Documents (CIMD)**.

## 5. First-class Extensions and the 3 deprecated features

To keep the core specification lean without blocking ecosystem innovation, `2026-07-28` formalizes an **Extensions Track (`SEP-2133`)** alongside a public **deprecated features registry (`SEP-2596`)**.

- **Tasks graduates to an official extension (`io.modelcontextprotocol/tasks`, `SEP-2663`)**: Experimental async Tasks from `2025-11-25` move out of core into a versioned extension. Blocking `tasks/result` and `tasks/list` are replaced by poll-based `tasks/get` and client-input `tasks/update`, and servers can return task handles unsolicited whenever a call turns out to be long-running. Alongside Tasks, **MCP Apps** establishes a dedicated extension path for server-rendered interactive UIs.
- **Three core features deprecated (`SEP-2577`, 12-month minimum window)**: These remain functional during the deprecation period, but new implementations should adopt their replacements:
  - **`Roots`**: Pass workspace directories or file paths via tool arguments, resource URIs, or server configuration.
  - **`Sampling`**: Call LLM provider APIs directly from the server instead of asking the client to run nested completions.
  - **`Logging`**: `logging/setLevel` is removed in favor of per-request `io.modelcontextprotocol/logLevel` in `_meta` (servers must not emit `notifications/message` unless the request specifies it), and the feature itself is deprecated in favor of `stderr` (for `stdio`) and **OpenTelemetry** (for remote servers).
- **Shorter removal schedule for legacy `HTTP+SSE`**: Already deprecated since `2025-03-26`, the old `HTTP+SSE` transport follows a shorter `SEP-2596` transition removal window rather than the full twelve-month `SEP-2577` clock.

## 6. Dual-Era coexistence and migration checklist

> **Legacy (`<= 2025-11-25`) and Modern (`2026-07-28`) generations cannot interoperate directly.** Existing Legacy servers and clients continue to work fine today, so production teams should plan a **Dual-Era** rollout rather than flipping shared endpoints overnight.
{: .prompt-warning }

- [ ] **Make list endpoints connection-independent**: Remove per-session branching inside `tools/list` and `resources/list`, and define `ttlMs` and `cacheScope` values for each catalog.
- [ ] **Replace session state with explicit handles**: Convert implicit session attributes into server-minted IDs returned by tools and passed back as normal arguments.
- [ ] **Separate mid-call prompts from long-running jobs**: Use MRTR (`InputRequiredResult`) for interactive confirmations and the `io.modelcontextprotocol/tasks` extension for multi-minute workflows.
- [ ] **Roll out Dual-Era transports safely**: On `stdio`, probe with `server/discover` before falling back to `initialize`; on HTTP, serve Modern endpoints alongside Legacy ones until every client upgrades.

For a concrete Spring Boot and Java/Kotlin walkthrough covering `protocol: MODERN`, shared `request-state-secret` keys across replicas, `client-scope: PER_REQUEST`, and `2.1.1` Modern STDIO clients, continue to [Migrating to Spring AI 2.1 Session API and Stateless MCP](/en/posts/spring-ai-2-1-session-api-stateless-mcp-migration/).

### References

{% linkpreview "https://modelcontextprotocol.io/specification/2026-07-28/changelog" %}

{% linkpreview "https://blog.modelcontextprotocol.io/posts/2026-07-28/" %}

{% linkpreview "https://modelcontextprotocol.io/specification/2026-07-28/basic/versioning" %}
