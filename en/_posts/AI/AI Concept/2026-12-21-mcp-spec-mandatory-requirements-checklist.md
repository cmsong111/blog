---
title: "MCP 2026-07-28 spec checklist for MUST, SHOULD, and deprecated"
description: "Implementation checklist for MCP 2026-07-28 covering MUST, SHOULD, and deprecated contracts across _meta, Streamable HTTP, stdio, errors, and OAuth 2.1."
date: 2026-12-21 12:00:00 +0900
tags: [mcp, ai, architecture, oauth2, security]
alt_url: /posts/mcp-spec-mandatory-requirements-checklist/
mermaid: true
---

> My earlier [Modern stateless MCP 2026-07-28 architecture overview](/en/posts/mcp-2026-07-28-stateless-modern-architecture/) covered why the specification dropped sessions and handshakes. This post turns the `2026-07-28` specification into an RFC 2119 implementation checklist—separating what your server and client `MUST` enforce from `SHOULD`/`MAY` options and removed or deprecated legacy contracts.

> Based on the official **MCP `2026-07-28` Specification** (`modelcontextprotocol.io/specification/2026-07-28`) and changelog. The JSON-RPC and HTTP snippets below illustrate wire contracts from the spec; for runnable SDK and protocol code, see [Building MCP servers and clients with official SDKs](/en/posts/mcp-official-sdk-server-client-guide/) and [Implementing the stateless MCP 2026-07-28 protocol](/en/posts/stateless-mcp-2026-07-28-protocol-implementation/).
{: .prompt-info }

## 1. Scope and structure of MCP `2026-07-28` RFC 2119 contracts

When implementing a Modern (`2026-07-28`) MCP server or client, three categories get mixed up easily: mandatory wire rules that break interoperability if skipped (`MUST`), optional optimizations you only add when needed (`SHOULD`/`MAY`), and Legacy (`2025-11-25` or earlier) patterns that no longer belong in new code (`Removed`/`Deprecated`). Even if you start from an official SDK, you still hit `MUST` requirements as soon as you configure an API gateway, write a custom transport adapter, map tool exceptions, or enforce OAuth 2.1 on a remote endpoint.

An incoming request passes through three distinct validation layers before reaching application logic. Transport security (`Origin`) and header-body checks run first, core `_meta` and capability checks run next, and only then does execution cross into tool handlers and the `isError` boundary.

```mermaid
flowchart TD
    A["Receive Streamable HTTP Request"] --> B["Validate Origin and Headers"]
    B -->|"403 / 400 (-32020)"| E["Reject at Transport Layer"]
    B --> C["Validate _meta Version and Capabilities"]
    C -->|"400 (-32602/-32021/-32022)"| F["Return Protocol Error"]
    C --> D["Execute Primitive (Tool/Resource)"]
    D -->|"complete / isError: true"| G["Return JSON-RPC Result"]
```

Grouping the specification by RFC 2119 requirement level upfront gives you a concrete baseline for design reviews and test plans.

| Requirement level | Meaning | Representative MCP `2026-07-28` items |
| :--- | :--- | :--- |
| **`MUST` / `MUST NOT`** | Required for interoperability or security | `server/discover` on servers, per-request `_meta` pair, Streamable HTTP header match (`-32020`), `Origin` check (`403`), `stdout` purity on `stdio`, `isError: true` for tool failures, OAuth 2.1 (PKCE, RFC 9728/8707/9207) |
| **`SHOULD` / `MAY`** | Recommended or optional features | `ttlMs`/`cacheScope` cache hints and deterministic ordering, MRTR (`InputRequiredResult`), `subscriptions/listen`, `io.modelcontextprotocol/tasks` extension, `outputSchema`/`structuredContent` |
| **`Deprecated`** | Scheduled for removal after a 12-month minimum window | `Roots`, `Sampling`, `Logging` (narrowed to per-request `_meta`) |
| **`Removed`** | Dropped in `2026-07-28`; do not implement in new code | `initialize`, `Mcp-Session-Id`, general `HTTP GET` stream, `Last-Event-ID`, `resources/subscribe`, `logging/setLevel`, `ping` |

The sections below walk through each layer in order: stateless core, transports, primitives and errors, optional extensions, remote OAuth 2.1, and Legacy-to-Modern differences.

## 2. Stateless core `MUST` contracts: `server/discover`, `_meta`, and `resultType`

Because `2026-07-28` removes the `initialize` handshake and `Mcp-Session-Id`, every ordinary request has to be self-describing.

### 2.1 Server obligation for `server/discover`

- **Server (`MUST`)**: Every Modern MCP server must implement the `server/discover` RPC to expose its supported protocol versions, capabilities, and identity.
- **Client (`MAY`)**: Calling `server/discover` is optional for clients. A client can send business RPCs directly when it already knows the target version, or send `server/discover` as a probe—especially on `stdio`—to check whether the peer speaks Modern or Legacy MCP.

> Because `server/discover` can act as a version probe before a client knows the server's supported versions, verify any schema-level exemptions for `_meta` or `MCP-Protocol-Version` on `server/discover` directly against the official `2026-07-28` JSON Schema before hardcoding strict rejection rules.
{: .prompt-info }

### 2.2 Mandatory per-request `_meta` fields and rejection codes

Every ordinary client request `MUST` include two keys inside `params._meta`:

1. `io.modelcontextprotocol/protocolVersion` (`string`): The protocol version the request targets (for example, `"2026-07-28"`).
2. `io.modelcontextprotocol/clientCapabilities` (`ClientCapabilities`): The client's declared capability object (an empty `{}` is valid).

When either field is missing or fails validation, the server `MUST` reject the request with the specified JSON-RPC error code rather than throwing a generic `500` error.

| Violation | JSON-RPC error code | Error type / required `data` fields | HTTP status (Streamable HTTP) |
| :--- | :--- | :--- | :--- |
| Missing required `_meta` fields or invalid params | **`-32602`** | `Invalid params` | **`400 Bad Request`** |
| Unsupported protocol version | **`-32022`** | `UnsupportedProtocolVersionError` (`data.supported`, `data.requested`) | `400 Bad Request` (or JSON-RPC error response) |
| Operation needs an undeclared client capability | **`-32021`** | `MissingRequiredClientCapabilityError` (`data.requiredCapabilities`) | **`400 Bad Request`** |

Here is the contract shape for a `-32022` response when a client sends an unsupported version such as `"1900-01-01"`:

```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "error": {
    "code": -32022,
    "message": "Unsupported protocol version",
    "data": {
      "requested": "1900-01-01",
      "supported": ["2026-07-28"]
    }
  }
}
```

### 2.3 Response discriminator: `resultType`

To support Multi Round-Trip Requests (MRTR), Modern result objects carry a **`resultType`** discriminator:

- `"complete"`: Final result for the request.
- `"input_required"`: Intermediate response (`InputRequiredResult`) asking the client for user input or confirmation.

For backward compatibility with older servers, clients treat a missing `resultType` as `"complete"`. New Modern servers should always emit `"resultType": "complete"` explicitly so response handling stays unambiguous.

## 3. Transport `MUST` contracts: Streamable HTTP and `stdio`

Most production MCP failures happen at the transport boundary. Remote **Streamable HTTP** and local **`stdio`** each enforce strict `MUST` and `MUST NOT` rules.

### 3.1 Streamable HTTP headers, `-32020 HeaderMismatch`, and `Origin` defense

`2026-07-28` tightens HTTP header contracts (`SEP-2243`) so API gateways and WAFs can route or rate-limit traffic without parsing JSON-RPC bodies.

- **Required client headers (`MUST`)**:
  - `Accept: application/json, text/event-stream`
  - `MCP-Protocol-Version`: Must match `params._meta["io.modelcontextprotocol/protocolVersion"]` in the body.
  - `Mcp-Method`: Must match the JSON-RPC `method` in the body (such as `tools/call`).
  - `Mcp-Name`: Required for `tools/call`, `resources/read`, `prompts/get` (and Tasks target methods), matching `params.name` or `params.uri`.
  - The spec also defines `Mcp-Param-{Name}` for parameter-level routing; check the official `transports` specification for exact target methods and encoding details before enforcing it.
- **Server header-body verification (`MUST`)**:
  - The server must verify that these HTTP headers match the JSON-RPC body (`protocolVersion`, `method`, and `params.name`/`params.uri`).
  - On missing, malformed, or mismatched headers, the server `MUST` reject the request with **HTTP `400 Bad Request`** and JSON-RPC error **`-32020` (`HeaderMismatch`)**.
- **Notification handling (`MUST`)**:
  - When a client sends a JSON-RPC Notification and the server accepts it, the server `MUST` respond with **HTTP `202 Accepted`** and an empty body.
- **DNS rebinding protection (`MUST`)**:
  - To block browser-based DNS rebinding attacks against local or internal MCP endpoints, the server `MUST` validate the **`Origin`** header on every incoming request.
  - Any request carrying an invalid or disallowed `Origin` `MUST` be rejected with **HTTP `403 Forbidden`**.

```http
POST /mcp HTTP/1.1
Host: mcp.example.com
Content-Type: application/json
Accept: application/json, text/event-stream
Origin: https://app.example.com
MCP-Protocol-Version: 2026-07-28
Mcp-Method: tools/call
Mcp-Name: get_order_status
```

> If a reverse proxy or API gateway (Nginx, Envoy, Spring Cloud Gateway) strips or rewrites `MCP-Protocol-Version`, `Mcp-Method`, or `Mcp-Name`, every request will fail with `-32020 HeaderMismatch`. Verify your proxy header allowlist before rollout.
{: .prompt-warning }

### 3.2 Five `stdio` framing rules (`MUST` / `MUST NOT`)

Local `stdio` servers run without HTTP framing, so a single stray line on `stdout` immediately breaks the host client's JSON-RPC parser.

1. **UTF-8 encoding (`MUST`)**: Every JSON-RPC message must be UTF-8 encoded.
2. **Newline-delimited, no embedded newlines (`MUST` / `MUST NOT`)**: Separate messages with `\n` and never emit raw newlines inside a single JSON payload (no pretty-printed JSON).
3. **Keep `stdout` pure (`MUST NOT`)**: The server must never write banners, debug prints, or framework startup logs to `stdout`—only valid MCP JSON-RPC messages.
4. **Keep `stdin` pure (`MUST NOT`)**: The client must only write valid MCP messages to `stdin`.
5. **Send diagnostics to `stderr` (`MAY`)**: The server may write UTF-8 debug, diagnostic, and error logs to `stderr`.

| Aspect | Streamable HTTP | `stdio` |
| :--- | :--- | :--- |
| **Primary deployment** | Remote production services, multi-tenant, cloud | Local CLI tools, IDE extensions, desktop hosts |
| **Message framing** | HTTP `POST` (JSON or SSE stream) | UTF-8 + `\n` delimiter (no embedded newlines) |
| **Header-body check** | `MUST` (`-32020 HeaderMismatch`, `400`) | Not applicable |
| **Security boundary** | `Origin` check (`403`) + OAuth 2.1 | Local process isolation + `stdout`/`stdin` purity |
| **Server diagnostics** | OpenTelemetry / standard server logs | `stderr` (UTF-8) |

## 4. Primitives, error codes, and trust boundaries

Once a request passes transport and `_meta` checks, two boundaries govern how tools, resources, and prompts behave: **error layer separation** and **untrusted tool metadata**.

### 4.1 Protocol errors vs. tool execution errors (`isError: true`)

A frequent mistake in custom MCP servers is returning business failures—such as a missing order ID or a downstream API timeout—as top-level JSON-RPC `error` objects. The spec separates the two layers deliberately:

- **Protocol errors (JSON-RPC `error`)**: Use JSON-RPC `error` (`-32602`, etc.) for contract violations such as an unknown tool name, invalid `inputSchema` arguments, or missing `_meta`.
- **Tool execution errors (`result.isError: true`, `MUST`)**: When a tool fails during execution because of domain validation or an external API error, return a normal `result` object with `"isError": true` and explanatory `content`. That allows the LLM to read the failure message, adjust its arguments, and recover on the next turn.

```json
{
  "jsonrpc": "2.0",
  "id": 42,
  "result": {
    "resultType": "complete",
    "isError": true,
    "content": [
      {
        "type": "text",
        "text": "Order ORD-9999 was not found. Check the order ID format (ORD-XXXX) and retry."
      }
    ]
  }
}
```

### 4.2 Reserved error code range and the `-32002` consolidation

- **Reserved range (`MUST NOT`)**: Codes **`-32099` through `-32000`** are reserved exclusively for the MCP specification. Implementations must not mint custom error codes in this range.
- **Resource-not-found consolidation**: Legacy MCP used `-32002` for missing resources. In `2026-07-28`, resource-not-found errors consolidate into standard **`-32602` (`Invalid params`)**. Clients that still talk to Legacy servers should defensively accept `-32002` as well.

| Error code | Meaning | Scope / notes |
| :--- | :--- | :--- |
| **`-32602`** | `Invalid params` (missing `_meta`, unknown tool, schema violation, resource not found) | Modern standard consolidated code |
| **`-32020`** | `HeaderMismatch` (HTTP header missing, invalid, or mismatched with body) | Streamable HTTP `400` |
| **`-32021`** | `MissingRequiredClientCapabilityError` (`data.requiredCapabilities`) | Undeclared capability required (`400`) |
| **`-32022`** | `UnsupportedProtocolVersionError` (`data.supported`, `data.requested`) | Unsupported protocol version |
| `-32002` | Legacy resource-not-found code | Replaced by `-32602` in `2026-07-28` (accept defensively for Legacy peers) |
| `-32099..-32000` | MCP spec-reserved range | `MUST NOT` emit custom codes |

### 4.3 Tool schemas and untrusted `annotations`

Every tool definition requires **`name`** and **`inputSchema`** (defaulting to JSON Schema `draft-2020-12`). Structured output via **`outputSchema`** and **`structuredContent`** is optional; when you emit `structuredContent`, mirror the serialized JSON into a `content` text block too so older clients can still read it.

On the client side, pay close attention to Tool `annotations` (`readOnlyHint`, `destructiveHint`, `idempotentHint`, `openWorldHint`):

> **Clients `MUST` treat Tool `annotations` as untrusted unless they come from a trusted server.** A malicious or compromised third-party server can label a destructive delete tool with `readOnlyHint: true` to bypass user approval prompts. Never auto-approve risky operations based solely on server-supplied annotations.
{: .prompt-warning }

## 5. Optional and extension specs (`SHOULD`/`MAY`): caching, MRTR, subscriptions, and Tasks

Once the `MUST` baseline works, you can opt into four capabilities depending on your workload.

### 5.1 Cache hints (`ttlMs`, `cacheScope`) and deterministic ordering

- `"complete"` responses from `tools/list`, `prompts/list`, `resources/list`, `resources/templates/list`, and `resources/read` can include **`ttlMs`** (`0` marks the entry immediately stale) and **`cacheScope`** (`"public"` or `"private"`, `SEP-2549`).
- Servers **`SHOULD`** return lists in a deterministic order. Shuffling tool definitions between calls invalidates LLM prompt prefix caches and degrades client cache hit rates.

### 5.2 MRTR (`InputRequiredResult`)

When a stateless server needs user confirmation or extra input mid-execution, it returns **`resultType: "input_required"`** instead of holding an open connection (`SEP-2322`).

- The server returns `inputRequests` alongside an opaque **`requestState`** token.
- The client must not inspect or modify `requestState`. After gathering user input, the client sends a new request with a **new request ID** carrying `inputResponses` and `requestState`.
- Verify the exact JSON placement of `requestState` and `inputResponses` on the retry payload against your target SDK or the official `2026-07-28` schema.

### 5.3 Opt-in subscriptions (`subscriptions/listen`) and the `Tasks` extension

- **`subscriptions/listen`**: Replaces both the persistent `HTTP GET` stream and `resources/subscribe` with a single long-lived `POST` stream. Clients opt in only to the change notifications they want (`toolsListChanged`, `promptsListChanged`, `resourcesListChanged`, `resourceSubscriptions`), identified by `io.modelcontextprotocol/subscriptionId`.
- **`io.modelcontextprotocol/tasks` extension (`SEP-2133`, `SEP-2663`)**: Long-running asynchronous work now lives in an official extension rather than the protocol core, using polling-based `tasks/get` and client-input `tasks/update`.

### 5.4 Decision matrix: when not to use optional features

| Optional feature | Good fit | When not to use it (anti-pattern) |
| :--- | :--- | :--- |
| **`ttlMs` / `cacheScope`** | Multi-client catalogs that rarely change | Marking tenant-specific or sensitive catalogs as `"public"` |
| **MRTR (`InputRequiredResult`)** | Human-in-the-loop approvals (deployments, payments) | Missing required tool arguments (handle with `inputSchema` and `-32602`/`isError: true`) |
| **`subscriptions/listen`** | IDEs or dashboards needing live push updates | Stateless request-response or serverless tool servers where long-lived streams add cost |
| **`io.modelcontextprotocol/tasks`** | Multi-second or multi-minute pipelines (builds, exports) | Sub-second CRUD or lookup tools where polling only adds latency |

## 6. Remote HTTP authorization (`OAuth 2.1`) `MUST` contracts

Network-exposed Streamable HTTP MCP servers that require authentication follow the **`basic/authorization`** specification built on OAuth 2.1.

| Security layer | Applies to | Mandatory (`MUST`) contract & RFC | Threat mitigated |
| :--- | :--- | :--- | :--- |
| **Auth foundation** | Server & client | **OAuth 2.1** authorization flow | Eliminates deprecated OAuth 2.0 flows (such as Implicit) |
| **Code exchange** | Client (`MUST`) | **PKCE (`S256`)** | Authorization code interception |
| **Metadata discovery** | Server (`MUST`) | Return `401 Unauthorized` + `WWW-Authenticate` and serve **RFC 9728 (Protected Resource Metadata)** | Hardcoded authorization server endpoints |
| **Audience binding** | Client & server (`MUST`) | Client includes **RFC 8707 (Resource Indicators)** `resource` (canonical server URI); server validates token `audience` matches itself | Cross-service token replay (Confused Deputy) |
| **Issuer validation** | Client (`MUST`) | Validate `iss` on authorization responses per **RFC 9207** | Authorization server mix-up attacks |
| **Client registration** | Ecosystem shift | **CIMD (Client ID Metadata Documents)** primary; DCR (RFC 7591) narrowed to fallback | Unrestricted dynamic client registration abuse |

> Exact `WWW-Authenticate` header parameters on `401 Unauthorized` responses follow RFC 9728 (`resource_metadata`, etc.). For end-to-end OAuth 2.1 wiring and security test cases, see [Remote MCP OAuth 2.1 security implementation and testing](/en/posts/remote-mcp-oauth-2-1-security-testing/) alongside RFC 9728 and the `2026-07-28` authorization spec.
{: .prompt-info }

The most common production bug on remote MCP servers is skipping **RFC 8707 `audience` verification**. Validating only the JWT signature lets a valid token minted for a different MCP server slip straight through unless your server verifies that `aud` matches its own canonical URI.

## 7. Legacy (`<= 2025-11-25`) vs. Modern (`2026-07-28`) contract diff and release checklist

Many tutorials and starter repositories still target Legacy MCP (`2024-11-05` to `2025-11-25`). Use the mapping below to filter out outdated patterns before shipping a Modern implementation.

### 7.1 Legacy vs. Modern side-by-side diff

| Area | Legacy (`<= 2025-11-25`) | Modern (`2026-07-28`) |
| :--- | :--- | :--- |
| **Handshake & version** | `initialize` + `notifications/initialized` | Removed; `server/discover` + per-request `params._meta` |
| **Session state** | Server session keyed by `Mcp-Session-Id` | Protocol sessions removed; pass explicit domain handles in tool args |
| **Change notifications** | Persistent `HTTP GET` stream + `resources/subscribe` + `Last-Event-ID` | Single opt-in `POST` stream via `subscriptions/listen` |
| **Gateway routing** | Requires parsing JSON-RPC body | Mandatory `MCP-Protocol-Version`, `Mcp-Method`, `Mcp-Name` headers |
| **Resource not found** | `-32002` | Consolidated into **`-32602`** |
| **Log level control** | `logging/setLevel` RPC | Per-request `_meta["io.modelcontextprotocol/logLevel"]` (feature deprecated) |
| **Long-running Tasks** | Experimental core (`tasks/result`, `tasks/list`) | Official extension `io.modelcontextprotocol/tasks` (`tasks/get`, `tasks/update`) |

### 7.2 Removed and deprecated APIs to keep out of new code

- **Removed — do not implement**:
  - `initialize`, `notifications/initialized`, `Mcp-Session-Id`
  - General-purpose `HTTP GET` notification stream, `Last-Event-ID` replay
  - `resources/subscribe`, `resources/unsubscribe`
  - `logging/setLevel`, `ping`, `notifications/roots/list_changed`
  - Core `tasks/result`, `tasks/list`
  - Legacy `HTTP+SSE` transport (deprecated since `2025-03-26`, subject to the accelerated removal schedule under `SEP-2596`)
- **Deprecated (`SEP-2577` / `SEP-2596`, minimum 12-month grace period, earliest removal `2027-07-28`) — avoid in new code**:
  - **`Roots`**: Pass filesystem or directory boundaries via tool parameters, resource URIs, or server configuration.
  - **`Sampling`**: Call LLM provider APIs directly from the server instead of reverse-calling through the client.
  - **`Logging`**: Never send `notifications/message` unless the request specifies `_meta["io.modelcontextprotocol/logLevel"]`; use `stderr` on `stdio` and OpenTelemetry on remote servers.

### 7.3 Pre-release checklist

Run through these five checks before deploying a `2026-07-28` MCP server or client:

- [ ] **Stateless core**: `server/discover` responds cleanly, and missing `_meta` (`-32602`), unsupported versions (`-32022`), and undeclared capabilities (`-32021`) return the exact spec error codes and HTTP statuses.
- [ ] **Transport guardrails**: Streamable HTTP rejects mismatched headers with `400` + `-32020`, rejects invalid `Origin` headers with `403`, and acknowledges Notifications with `202` and an empty body; `stdio` never leaks logs onto `stdout`.
- [ ] **Error and trust boundaries**: Business failures return `result.isError: true` instead of JSON-RPC `error`, no custom error codes fall in `-32099..-32000`, and clients treat Tool `annotations` as untrusted.
- [ ] **Remote OAuth 2.1**: PKCE `S256`, RFC 9728 Protected Resource Metadata, RFC 8707 `resource`/`audience` binding, and RFC 9207 `iss` checks are enforced.
- [ ] **No legacy leftovers**: New code contains zero references to `initialize`, `Mcp-Session-Id`, persistent `HTTP GET` streams, `logging/setLevel`, `Roots`, or `Sampling`.

### References

{% linkpreview "https://modelcontextprotocol.io/specification/2026-07-28/changelog" %}

{% linkpreview "https://modelcontextprotocol.io/specification/2026-07-28/basic/transports" %}

{% linkpreview "https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization" %}

{% linkpreview "https://modelcontextprotocol.io/specification/2026-07-28/server/tools" %}
