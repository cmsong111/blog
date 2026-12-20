---
title: "Comparing JSON-RPC 2.0, gRPC, and REST API architectures"
description: "How JSON-RPC 2.0 powers LSP and MCP without binding to HTTP, how it differs from gRPC and REST APIs on wire format and caching, and when to pick each."
date: 2026-08-01 12:00:00 +0900
tags: [rest-api, json, networking, architecture]
alt_url: /posts/json-rpc-vs-grpc-vs-rest-api/
mermaid: true
---

> Most backend engineers reach for REST APIs or gRPC by default, yet open developer protocols like [LSP](/en/posts/lsp-base-protocol-lifecycle-capabilities/) and [Stateless MCP](/en/posts/mcp-2026-07-28-stateless-modern-architecture/) consistently choose **JSON-RPC 2.0** instead. This post breaks down how JSON-RPC 2.0 works on the wire, how it contrasts with gRPC and REST APIs, and when each architecture fits best in production.

> Grounded in the **JSON-RPC 2.0 Specification**, **gRPC over HTTP/2**, and **RFC 9110 (HTTP Semantics)**. Payload and `.proto` snippets are illustrative examples used to compare wire contracts.
{: .prompt-info }

## 1. What JSON-RPC 2.0 is: a transport-agnostic lightweight RPC

**JSON-RPC 2.0** is a minimal remote procedure call specification encoded in JSON. Two design choices define everything else about it:

1. **Procedure-oriented calls**: Instead of mapping operations onto URL paths and HTTP verbs, the caller sends a JSON payload specifying a `method` name and `params`.
2. **Transport independence**: The specification does not require HTTP at all. The exact same JSON frames travel over `stdin`/`stdout` pipes, raw TCP sockets, WebSockets, or HTTP POST requests.

The entire protocol consists of just three message shapes—**Request**, **Response**, and **Notification**:

```jsonc
// 1. Request: includes an id and expects a matching response
{
  "jsonrpc": "2.0",
  "id": 1,
  "method": "orders.cancel",
  "params": { "orderId": "ORD-1002", "reason": "Customer requested" }
}

// 2. Success response: contains either result or error, never both
{
  "jsonrpc": "2.0",
  "id": 1,
  "result": { "status": "CANCELED", "refundId": "RF-8821" }
}

// 3. Notification: omitting id tells the server not to send any reply
{
  "jsonrpc": "2.0",
  "method": "notifications/progress",
  "params": { "percent": 60 }
}
```

When an invocation fails, the server replaces `result` with an `error` object containing an integer `code`, a `message`, and optional `data` (returning `"id": null` if the request `id` could not be determined, such as on a parse error). The specification defines five standard error codes—`-32700` (Parse error), `-32600` (Invalid Request), `-32601` (Method not found), `-32602` (Invalid params), and `-32603` (Internal error)—alongside a reserved server-defined range (`-32000` to `-32099`).

## 2. REST API vs. JSON-RPC 2.0 vs. gRPC at a glance

Each style draws a different boundary between API modeling, serialization, and the underlying transport:

```mermaid
flowchart TD
    B["REST API (HTTP URL + Verb + JSON)"] --> E["Public Web & Cacheable CRUD"]
    C["JSON-RPC 2.0 (Transport-Agnostic + method)"] --> F["Local stdio / LSP / MCP / Action RPC"]
    D["gRPC (HTTP/2 + Protobuf Binary)"] --> G["Internal High-Throughput & Streaming"]
```

| Dimension | REST API | JSON-RPC 2.0 | gRPC |
| :--- | :--- | :--- | :--- |
| **API model** | Resources (nouns) + HTTP verbs | Remote procedure (verb) calls | Remote procedure (verb) calls |
| **Wire format** | Typically JSON (text) | JSON (text) | **Protocol Buffers (binary)** |
| **Transport** | HTTP/1.1, HTTP/2, HTTP/3 | **Any** (`stdio`, HTTP, WebSocket, TCP) | **HTTP/2 required** |
| **Contract & schema** | OpenAPI (optional) | JSON Schema (optional) | **`.proto` IDL mandatory (code-gen)** |
| **Error signaling** | HTTP status codes (`404`, `409`, etc.) | JSON `error` object (`-32601`, etc.) | gRPC status codes (`NOT_FOUND`, etc.) |
| **Streaming** | External (SSE or WebSockets) | Delegated to transport | **Native bidirectional streaming** |
| **Human debuggability** | High (`curl`, browser DevTools) | High (`curl`, shell pipes) | Lower (`grpcurl`, binary decoders) |

## 3. JSON-RPC vs. gRPC: two RPC models with opposite priorities

Both JSON-RPC and gRPC treat remote interactions as function calls rather than resource trees, yet they optimize for completely different operational constraints.

### 1) Text JSON vs. binary Protobuf and code generation

gRPC requires defining services and messages in `.proto` files and generating language-specific client and server stubs with `protoc`. Field names are compiled into compact numeric field tags (`1`, `2`), giving gRPC tiny payloads and fast binary decoding:

```protobuf
syntax = "proto3";

service OrderService {
  rpc CancelOrder (CancelOrderRequest) returns (CancelOrderResponse);
}

message CancelOrderRequest {
  string order_id = 1;
  string reason = 2;
}
```

JSON-RPC skips code generation entirely. Any language with a standard JSON library can call a JSON-RPC endpoint in a few lines, and engineers can inspect raw traffic directly in terminal logs. The trade-off shows up under heavy internal throughput, where JSON text parsing and larger payloads cost noticeably more CPU and bandwidth than Protobuf.

### 2) Mandatory HTTP/2 streaming vs. transport freedom

gRPC builds directly on [HTTP/2](/en/posts/http-1-1-to-http-2-and-http-3-quic-evolution/)—using binary framing, HPACK header compression, and multiplexed streams over one TCP connection. That gives you client streaming, server streaming, and bidirectional streaming out of the box. The catch is portability: browsers cannot manipulate raw HTTP/2 trailers directly (requiring a `gRPC-Web` proxy), and gRPC doesn't fit local child-process `stdio` pipes.

JSON-RPC deliberately leaves framing and streaming to whatever transport carries it. That means the same JSON-RPC handler logic can run over a local `stdio` pipe during desktop development and move behind HTTP POST or WebSockets in production without redesigning the message layer.

## 4. JSON-RPC vs. REST API: why JSON over HTTP behaves differently

When both REST and JSON-RPC carry JSON over HTTP, it is tempting to treat them as interchangeable. In practice, they diverge sharply on URL modeling, caching, observability, and notifications.

### 1) Resource nouns vs. action verbs

REST models state as addressable resources (`/orders/1002`) manipulated by standard HTTP verbs (`GET`, `PUT`, `PATCH`, `DELETE`). That fits CRUD domains cleanly, but action-heavy workflows—approving an invoice, jumping to a symbol definition, or invoking an AI tool—often turn into awkward hybrid endpoints like `POST /orders/1002/cancel`. JSON-RPC embraces verbs from the start: every call hits a single endpoint (`POST /rpc` or `POST /mcp`) with an explicit `method` name.

### 2) HTTP caching and gateway routing

REST's biggest operational advantage is getting the entire HTTP ecosystem for free. A `GET /products/42` response works directly with browser caches, CDNs, and reverse proxies via [`Cache-Control` and `ETag`](/en/posts/http-caching-cache-control-etag-conditional-requests/). API gateways and WAFs can route, rate-limit, and audit traffic by inspecting the URL path and HTTP method alone.

JSON-RPC over HTTP gives up those defaults because almost every call arrives as a `POST` to one URL:

- **No default HTTP caching**: `POST` responses aren't cached by default by standard HTTP intermediaries unless the protocol or application adds explicit caching semantics.
- **No path-based routing**: A load balancer cannot distinguish `orders.get` from `orders.delete` without parsing the JSON body.

This exact limitation explains why the modern **`MCP 2026-07-28`** specification introduced `Mcp-Method` and `Mcp-Name` HTTP headers for gateway routing along with explicit `ttlMs` and `cacheScope` caching hints on list and read responses (`tools/list`, `resources/read`, and similar calls).

### 3) Error semantics and one-way notifications

REST reports failures through HTTP status codes (`400`, `404`, `409`, `429`), which monitoring dashboards and retry libraries already understand. Because JSON-RPC is transport-agnostic, an HTTP server frequently returns `200 OK` even when the JSON body contains an `error` object. If your alerting only watches HTTP `5xx` rates, JSON-RPC failures will go unnoticed unless you parse application-level error codes.

On the flip side, JSON-RPC's `Notification` format—simply omitting `id`—gives you fire-and-forget events with zero extra ceremony, which is handy for progress updates and change feeds where HTTP's strict request-response cycle feels heavy.

## 5. Why LSP and MCP chose JSON-RPC 2.0 over REST and gRPC

It is no accident that both the Language Server Protocol (LSP) and the Model Context Protocol (MCP) standardized on JSON-RPC 2.0:

1. **First-class local `stdio` communication**: Editors like VS Code and desktop AI hosts like Claude Desktop launch language and tool servers as local child processes over `stdin`/`stdout`. Requiring HTTP (REST) or HTTP/2 (gRPC) would force local tools to manage ports, sockets, and loopback security unnecessarily.
2. **Low barrier across polyglot ecosystems**: Thousands of community LSP and MCP servers are written in Python, TypeScript, Go, Java, and Rust. Avoiding mandatory `.proto` toolchains lets developers build a compliant server with nothing more than a standard JSON parser.
3. **Natural fit for commands and events**: Tool calls (`tools/call`), editor commands (`textDocument/definition`), and asynchronous progress notifications (`notifications/progress`) all fit cleanly inside one tiny specification.

## 6. Practical selection guide and production checklist

| Scenario | Recommended style | Primary reason |
| :--- | :--- | :--- |
| **Public web/mobile APIs and cacheable CRUD** | **REST API** | Native CDN/browser caching, HTTP status codes, OpenAPI ecosystem |
| **High-throughput internal microservices and bidirectional streaming** | **gRPC** | Compact Protobuf binary wire format, HTTP/2 multiplexing, strict `.proto` contracts |
| **Local `stdio` plugins, editor/AI protocols, and action-centric RPC** | **JSON-RPC 2.0** | Transport independence, zero code-gen setup, built-in notifications, easy log debugging |

> **Watch out for silent `200 OK` errors in JSON-RPC over HTTP**: Because every method shares a single `POST` route and application errors often arrive inside a `200 OK` HTTP response, wire up structured logging and metrics on the JSON `error.code` field—and consider surfacing method names in custom HTTP headers (such as `Mcp-Method`) if you need per-method rate limiting at the API gateway.
{: .prompt-warning }

- [ ] **Match the transport reality**: Choose JSON-RPC 2.0 when the same protocol must run over `stdio`, WebSockets, and HTTP; choose gRPC for internal HTTP/2 service-to-service performance; choose REST for browser-facing and cacheable web APIs.
- [ ] **Align with domain shape**: Pick REST when resource modeling and `GET` caching matter most, and RPC (JSON-RPC or gRPC) when operations are mostly verbs and commands.
- [ ] **Instrument application-level errors**: Track JSON-RPC `error.code` values explicitly so `200 OK` failures never slip past HTTP-only alerting.
- [ ] **Pair JSON-RPC with runtime schemas**: Because JSON-RPC does not enforce static types at compile time, validate `params` against JSON Schema and document version negotiation rules clearly.

### References

{% linkpreview "https://www.jsonrpc.org/specification" %}

{% linkpreview "https://grpc.io/docs/what-is-grpc/introduction/" %}

{% linkpreview "https://datatracker.ietf.org/doc/html/rfc9110" %}

{% linkpreview "https://blog.modelcontextprotocol.io/posts/2026-07-28/" %}
