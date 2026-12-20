---
title: "Implementing and testing Stateless MCP 2026-07-28 in TypeScript"
description: "Implement a Stateless MCP 2026-07-28 server in TypeScript and verify -32020 headers, multi-instance HMAC MRTR, ttlMs caching, and SSE streams."
date: 2026-12-23 12:00:00 +0900
tags: [mcp, typescript, sse, caching, testing]
alt_url: /posts/stateless-mcp-2026-07-28-protocol-implementation/
mermaid: true
---

> MCP `2026-07-28` ("Modern") drops the `initialize` handshake and `Mcp-Session-Id` header, moving to self-describing `_meta` fields, header-to-body cross-checks (`-32020`), HMAC-sealed MRTR (`requestState`), `ttlMs`/`cacheScope` caching, and `POST`-based `subscriptions/listen` streams. This guide inspects the exact `2026-07-28` support boundary in `@modelcontextprotocol/server@2.6.0` and verifies all six protocol rules at the HTTP/JSON-RPC wire level across two isolated Node.js instances (`instance-A` and `instance-B`).

> Every snippet and output below was run locally on loopback (`127.0.0.1`) with Node.js `v22.23.3`, npm `10.9.9`, `@modelcontextprotocol/core@2.6.0`, and `@modelcontextprotocol/server@2.6.0` across two separate HTTP server instances (ports `18781` and `18782`). OAuth 2.1 authorization servers and external LLM APIs are excluded so the transport and validation layer stays deterministic.
{: .prompt-info }

I covered the architectural shift behind Stateless MCP in [my overview of the MCP 2026-07-28 Stateless Modern architecture](/en/posts/mcp-2026-07-28-stateless-modern-architecture/) and the mandatory spec requirements in [the MCP specification mandatory requirements checklist](/en/posts/mcp-spec-mandatory-requirements-checklist/). Here, I drop down to the wire layer to verify what passes, what fails, and which exact HTTP status codes and JSON-RPC error payloads come back.

---

## 1. Where @modelcontextprotocol/sdk v1 ends and v2 packages begin

If you still have `@modelcontextprotocol/sdk` installed from earlier MCP projects, looking for `2026-07-28` features in it leads to a dead end. Checking the npm registry on `2026-12-20` shows a clean split between the legacy 1.x monolith and the modular v2 packages:

| Package | Verified version (`2026-12-20`) | Role and `2026-07-28` coverage |
| :--- | :--- | :--- |
| `@modelcontextprotocol/sdk` | `1.32.3` | Legacy 1.x maintenance line (2025-era Stateful focus) |
| `@modelcontextprotocol/core` | `2.6.0` | 173 exported Zod schemas (`zod@^4.2.0`) |
| `@modelcontextprotocol/server` | `2.6.0` | 92 exported server runtime symbols, handlers, and codecs |
| `@modelcontextprotocol/node` | `2.1.3` | Web Standard `Request`/`Response` to Node.js `http` bridge (`toNodeHandler`) |

Inspecting the actual runtime exports and `.d.mts`/`.mjs` bundles reveals four details you don't always catch from high-level docs:

1. **`@modelcontextprotocol/core@2.6.0` (173 exports)**: Exports `2026-07-28` Zod schemas directly, including `DiscoverRequestSchema`, `DiscoverResultSchema`, `SubscriptionsListenRequestSchema`, `SubscriptionsAcknowledgedNotificationSchema`, and `SubscriptionFilterSchema`.
2. **`@modelcontextprotocol/server@2.6.0` (92 exports)**: Exports `createMcpHandler`, `PerRequestHTTPServerTransport`, `createRequestStateCodec`, `inputRequired`, `inputResponse`, `isInputRequiredResult`, `UnsupportedProtocolVersionError`, `ProtocolErrorCode`, `PROTOCOL_VERSION_META_KEY`, `SERVER_INFO_META_KEY`, `SUBSCRIPTION_ID_META_KEY`, and `InMemoryServerEventBus`.
3. **Root version constants still point to `2025-11-25`**: In `@modelcontextprotocol/server@2.6.0`, the root `LATEST_PROTOCOL_VERSION` constant is still `'2025-11-25'`, and `SUPPORTED_PROTOCOL_VERSIONS` lists `['2025-11-25', '2025-06-18', '2025-03-26', '2024-11-05', '2024-10-07']`. The `2026-07-28` protocol lives behind the internal `FIRST_MODERN_PROTOCOL_VERSION = "2026-07-28"` path inside `createMcpHandler` and `PerRequestHTTPServerTransport`.
4. **`-32020` and `requestState` codec internals**: `ProtocolErrorCode` exposes `-32022 (UnsupportedProtocolVersion)`, while `-32020 (HeaderMismatch)` is only emitted inside the internal `validateStandardRequestHeaders` routine. Meanwhile, `createRequestStateCodec` uses Web Crypto (`globalThis.crypto.subtle`) HMAC-SHA256 with a 32-byte minimum key and a default `ttlSeconds: 600`.

For wiring up a production server quickly with the official v2 SDK, see [the official MCP SDK server and client implementation guide](/en/posts/mcp-official-sdk-server-client-guide/). Here is how the two implementation paths compare:

| Criterion | `@modelcontextprotocol/server@2.6.0` (`createMcpHandler`) | Custom handler (`node:http` + `node:crypto` + `core@2.6.0` schemas) |
| :--- | :--- | :--- |
| **Best fit** | Production MCP servers, dual legacy/modern rollouts | Wire-level verification, gateway policy testing, failure reproduction |
| **Node.js HTTP bridge** | Needs `toNodeHandler` from `@modelcontextprotocol/node@2.1.3` | Binds directly to `node:http` with no bridge layer |
| **Blocking legacy clients** | Pass `legacy: 'reject'` | Explicit `GET /mcp` 405 and `-32022` version checks |
| **Failure visibility** | Header validation is encapsulated internally | Every header check, token check, and SSE frame is visible line by line |

**When not to write your own HTTP handler**: Don't maintain a custom JSON-RPC HTTP handler for a production server that exposes dozens of tools, progress notifications, or batch requests. Every minor spec update will force you to patch parsers and header checks by hand. Use `createMcpHandler` with `@modelcontextprotocol/node@2.1.3`'s `toNodeHandler` in production, and treat the custom handler below as a transparent reference for gateway testing and contract verification.

---

## 2. Stateless discovery, self-describing _meta, and -32022 version checks

Because `initialize` and `Mcp-Session-Id` are gone, every `POST /mcp` request carries its own protocol version in both `params._meta["io.modelcontextprotocol/protocolVersion"]` and the `MCP-Protocol-Version` header.

At the top of the request handler, check the claimed version first. If the client sends an unsupported version, reject it with `HTTP 400`, JSON-RPC `-32022 (UnsupportedProtocolVersionError)`, and `data.supported`.

```typescript
// src/stateless-mcp-server.ts (version negotiation excerpt)
import { DiscoverResultSchema } from '@modelcontextprotocol/core';

export const MODERN_PROTOCOL_VERSION = '2026-07-28';
export const SUPPORTED_MODERN_VERSIONS = [MODERN_PROTOCOL_VERSION] as const;
export const PROTOCOL_VERSION_META_KEY = 'io.modelcontextprotocol/protocolVersion';
export const SERVER_INFO_META_KEY = 'io.modelcontextprotocol/serverInfo';
export const ERROR_UNSUPPORTED_PROTOCOL_VERSION = -32022;

const claimedVersion =
  bodyVersion ?? (typeof headerVersion === 'string' ? headerVersion : undefined);

if (!claimedVersion || !SUPPORTED_MODERN_VERSIONS.includes(claimedVersion as '2026-07-28')) {
  sendJsonRpcError(
    res,
    400,
    reqId,
    ERROR_UNSUPPORTED_PROTOCOL_VERSION,
    `Unsupported protocol version: ${claimedVersion ?? '(missing)'}`,
    {
      supported: [...SUPPORTED_MODERN_VERSIONS],
      requested: claimedVersion ?? '(missing)'
    }
  );
  return;
}
```

For `server/discover`, validate the domain payload against `DiscoverResultSchema.parse()` from `@modelcontextprotocol/core@2.6.0` before returning the `complete` response with caching hints:

```typescript
// src/stateless-mcp-server.ts (server/discover handler)
case 'server/discover': {
  stats.discoverCalls += 1;
  const discoverPayload = {
    supportedVersions: [...SUPPORTED_MODERN_VERSIONS],
    capabilities,
    _meta: { [SERVER_INFO_META_KEY]: serverInfo }
  };
  // Validate against official @modelcontextprotocol/core@2.6.0 schema
  DiscoverResultSchema.parse(discoverPayload);

  sendJson(res, 200, {
    jsonrpc: '2.0',
    id: reqId,
    result: {
      resultType: 'complete',
      ...discoverPayload,
      ttlMs: 60_000,
      cacheScope: 'public'
    }
  });
  return;
}
```

Running `curl` against `instance-A` (`127.0.0.1:18781`) confirms there is no `Mcp-Session-Id` header in the response:

```bash
# 1) Stateless server/discover call (no session header)
curl -sS -i -X POST http://127.0.0.1:18781/mcp \
  -H 'Content-Type: application/json' \
  -H 'MCP-Protocol-Version: 2026-07-28' \
  -H 'Mcp-Method: server/discover' \
  -d '{"jsonrpc":"2.0","id":"curl-disc-1","method":"server/discover","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}'
```

```http
HTTP/1.1 200 OK
Content-Type: application/json; charset=utf-8
Content-Length: 360

{"jsonrpc":"2.0","id":"curl-disc-1","result":{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{"tools":{"listChanged":true},"resources":{"subscribe":true,"listChanged":true}},"_meta":{"io.modelcontextprotocol/serverInfo":{"name":"namju-stateless-mcp","version":"1.0.0","instanceId":"instance-A"}},"ttlMs":60000,"cacheScope":"public"}}
```

Calling `tools/call` (`echo_status`) directly on `instance-B` where `discoverCalls === 0` also succeeds with `HTTP 200`. `server/discover` is an optional metadata lookup, not a required handshake.

Sending an older protocol version (`2024-11-05`) returns `HTTP 400` and `-32022`:

```bash
# 2) Unsupported protocol version -> HTTP 400 + JSON-RPC -32022
curl -sS -i -X POST http://127.0.0.1:18781/mcp \
  -H 'Content-Type: application/json' \
  -H 'MCP-Protocol-Version: 2024-11-05' \
  -H 'Mcp-Method: server/discover' \
  -d '{"jsonrpc":"2.0","id":"curl-ver-1","method":"server/discover","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2024-11-05"}}}'
```

```http
HTTP/1.1 400 Bad Request
Content-Type: application/json; charset=utf-8

{"jsonrpc":"2.0","id":"curl-ver-1","error":{"code":-32022,"message":"Unsupported protocol version: 2024-11-05","data":{"supported":["2026-07-28"],"requested":"2024-11-05"}}}
```

---

## 3. Gateway-friendly header cross-checks and -32020 HeaderMismatch

Because every JSON-RPC call hits the same `POST /mcp` URL, reverse proxies and API gateways (NGINX, Envoy, Kong) can't route, authorize, or rate-limit individual tools without parsing the request body. MCP `2026-07-28` (SEP-2243) fixes this by requiring standard HTTP headers and forcing the server to cross-check them against the JSON-RPC body.

| HTTP header | Required on | Must match in JSON-RPC body | On mismatch or omission |
| :--- | :--- | :--- | :--- |
| `MCP-Protocol-Version` | All requests | `params._meta["io.modelcontextprotocol/protocolVersion"]` | `HTTP 400` + `-32020` |
| `Mcp-Method` | All requests | `body.method` | `HTTP 400` + `-32020` |
| `Mcp-Name` | `tools/call`, `prompts/get` | `params.name` | `HTTP 400` + `-32020` |
| `Mcp-Name` | `resources/read` | `params.uri` | `HTTP 400` + `-32020` |

Skip this cross-check on the server and you open a **header-body smuggling** hole: a client can pass a gateway rule with `Mcp-Name: echo_status` while smuggling `params.name: "deploy_service"` inside the JSON body.

```typescript
// src/stateless-mcp-server.ts (-32020 header cross-check excerpt)
export const ERROR_HEADER_MISMATCH = -32020;

const NAME_REQUIRED_METHODS: Record<string, 'name' | 'uri'> = {
  'tools/call': 'name',
  'prompts/get': 'name',
  'resources/read': 'uri'
};

if (typeof headerMethod !== 'string' || !headerMethod.trim()) {
  sendJsonRpcError(res, 400, reqId, ERROR_HEADER_MISMATCH, 'HeaderMismatch: missing Mcp-Method', {
    reason: 'method-header-missing',
    header: 'Mcp-Method',
    expected: rpc.method
  });
  return;
}
if (headerMethod.trim() !== rpc.method) {
  sendJsonRpcError(
    res,
    400,
    reqId,
    ERROR_HEADER_MISMATCH,
    `HeaderMismatch: Mcp-Method "${headerMethod.trim()}" does not match body method "${rpc.method}"`,
    { reason: 'method-header-mismatch', header: 'Mcp-Method', expected: rpc.method, received: headerMethod.trim() }
  );
  return;
}

const nameField = NAME_REQUIRED_METHODS[rpc.method];
if (nameField) {
  const expectedName = typeof params[nameField] === 'string' ? (params[nameField] as string) : undefined;
  if (expectedName !== undefined && (typeof headerName !== 'string' || headerName.trim() !== expectedName)) {
    sendJsonRpcError(
      res,
      400,
      reqId,
      ERROR_HEADER_MISMATCH,
      typeof headerName !== 'string' || !headerName.trim()
        ? 'HeaderMismatch: missing Mcp-Name'
        : `HeaderMismatch: Mcp-Name "${headerName.trim()}" does not match params.${nameField} "${expectedName}"`,
      {
        reason: typeof headerName !== 'string' || !headerName.trim() ? 'name-header-missing' : 'name-header-mismatch',
        header: 'Mcp-Name',
        expected: expectedName,
        ...(typeof headerName === 'string' ? { received: headerName.trim() } : {})
      }
    );
    return;
  }
}
```

Sending a mismatched `Mcp-Name: other_tool` header for a `deploy_service` body fails immediately with `HTTP 400` and `-32020`:

```bash
curl -sS -i -X POST http://127.0.0.1:18781/mcp \
  -H 'Content-Type: application/json' \
  -H 'MCP-Protocol-Version: 2026-07-28' \
  -H 'Mcp-Method: tools/call' \
  -H 'Mcp-Name: other_tool' \
  -d '{"jsonrpc":"2.0","id":"curl-hdr-2","method":"tools/call","params":{"name":"deploy_service","arguments":{"service":"billing","targetEnv":"prod"},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}'
```

```http
HTTP/1.1 400 Bad Request
Content-Type: application/json; charset=utf-8

{"jsonrpc":"2.0","id":"curl-hdr-2","error":{"code":-32020,"message":"HeaderMismatch: Mcp-Name \"other_tool\" does not match params.name \"deploy_service\"","data":{"reason":"name-header-mismatch","header":"Mcp-Name","expected":"deploy_service","received":"other_tool"}}}
```

The automated test suite verifies all four failure modes—missing `Mcp-Method`, mismatched `Mcp-Method` (`tools/list` vs `tools/call`), missing `Mcp-Name`, and mismatched `Mcp-Name`—and confirms each returns `HTTP 400` with `error.code === -32020`.

---

## 4. Multi-instance MRTR with HMAC-SHA256 sealed requestState

Removing sessions raises an immediate question: how does a tool ask the user for approval (elicitation) mid-execution without holding an HTTP connection open?

MCP `2026-07-28` answers this with MRTR (Multi-Round Trip Requests, SEP-2322). When `instance-A` handles Round 1 of `deploy_service`, it seals the pending execution context into an opaque HMAC-SHA256 token (`requestState`), returns `resultType: "input_required"` with `inputRequests`, and closes the HTTP response. After the client collects user approval, it sends Round 2 with `requestState` and `inputResponses`. Even if the load balancer routes Round 2 to `instance-B`—which shares zero in-memory state with `instance-A`—`instance-B` verifies the HMAC signature with the shared `REQUEST_STATE_SECRET` and finishes the job.

```mermaid
sequenceDiagram
    participant Client
    participant InstanceA as "Instance A (:18781)"
    participant InstanceB as "Instance B (:18782)"

    Client->>InstanceA: "POST /mcp tools/call (deploy_service)"
    InstanceA-->>Client: "200 input_required + HMAC requestState"
    Note over Client: "Collect user approval (elicitation)"
    Client->>InstanceB: "POST /mcp tools/call + requestState + inputResponses"
    InstanceB->>InstanceB: "Verify HMAC & exp (zero shared memory)"
    InstanceB-->>Client: "200 complete (initiatedBy=A, completedBy=B)"
```

The sealing and verification helper uses `node:crypto` HMAC-SHA256 with `crypto.timingSafeEqual` to avoid timing leaks:

```typescript
// src/request-state.ts (HMAC-SHA256 seal and verify excerpt)
import crypto from 'node:crypto';

export interface SealedStatePayload {
  tool: string;
  service: string;
  targetEnv: string;
  issuedBy: string;
  exp: number;
}

export function sealRequestState(
  data: Omit<SealedStatePayload, 'exp'>,
  secret: string,
  ttlMs = 300_000,
  nowMs = Date.now()
): string {
  const payload: SealedStatePayload = { ...data, exp: nowMs + ttlMs };
  const encodedPayload = Buffer.from(JSON.stringify(payload), 'utf8').toString('base64url');
  const signature = crypto
    .createHmac('sha256', secret)
    .update(encodedPayload)
    .digest('base64url');
  return `${encodedPayload}.${signature}`;
}

export function verifyRequestState(
  token: string,
  secret: string,
  nowMs = Date.now()
): { ok: true; payload: SealedStatePayload } | { ok: false; reason: string } {
  const parts = token.split('.');
  if (parts.length !== 2 || !parts[0] || !parts[1]) {
    return { ok: false, reason: 'malformed_token' };
  }
  const [encodedPayload, receivedSig] = parts;
  const expectedSig = crypto
    .createHmac('sha256', secret)
    .update(encodedPayload)
    .digest('base64url');

  const receivedBuf = Buffer.from(receivedSig, 'utf8');
  const expectedBuf = Buffer.from(expectedSig, 'utf8');
  if (receivedBuf.length !== expectedBuf.length || !crypto.timingSafeEqual(receivedBuf, expectedBuf)) {
    return { ok: false, reason: 'invalid_signature' };
  }

  const payload = JSON.parse(Buffer.from(encodedPayload, 'base64url').toString('utf8')) as SealedStatePayload;
  if (nowMs > payload.exp) {
    return { ok: false, reason: 'expired_token' };
  }
  return { ok: true, payload };
}
```

Running Round 1 against `instance-A` (`:18781`) and Round 2 against `instance-B` (`:18782`) proves cross-instance handoff without sticky sessions:

```bash
# Round 1: Instance A (:18781) -> input_required + requestState
R1_BODY=$(curl -sS -X POST http://127.0.0.1:18781/mcp \
  -H 'Content-Type: application/json' \
  -H 'MCP-Protocol-Version: 2026-07-28' \
  -H 'Mcp-Method: tools/call' \
  -H 'Mcp-Name: deploy_service' \
  -d '{"jsonrpc":"2.0","id":"curl-mrtr-1","method":"tools/call","params":{"name":"deploy_service","arguments":{"service":"payment-api","targetEnv":"production"},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}')

REQ_STATE=$(node -e "console.log(JSON.parse(process.argv[1]).result.requestState);" "$R1_BODY")

# Round 2: Isolated Instance B (:18782, zero shared memory) -> complete
curl -sS -i -X POST http://127.0.0.1:18782/mcp \
  -H 'Content-Type: application/json' \
  -H 'MCP-Protocol-Version: 2026-07-28' \
  -H 'Mcp-Method: tools/call' \
  -H 'Mcp-Name: deploy_service' \
  -d "{\"jsonrpc\":\"2.0\",\"id\":\"curl-mrtr-2\",\"method\":\"tools/call\",\"params\":{\"name\":\"deploy_service\",\"arguments\":{\"service\":\"payment-api\",\"targetEnv\":\"production\"},\"requestState\":\"$REQ_STATE\",\"inputResponses\":{\"confirmDeploy\":{\"action\":\"accept\",\"content\":{\"approved\":true}}},\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"}}}"
```

```http
HTTP/1.1 200 OK
Content-Type: application/json; charset=utf-8

{"jsonrpc":"2.0","id":"curl-mrtr-2","result":{"resultType":"complete","content":[{"type":"text","text":"Deployed payment-api to production (initiatedBy=instance-A, completedBy=instance-B)"}],"structuredContent":{"status":"deployed","service":"payment-api","targetEnv":"production","initiatedBy":"instance-A","completedBy":"instance-B"},"_meta":{"io.modelcontextprotocol/serverInfo":{"name":"namju-stateless-mcp","version":"1.0.0","instanceId":"instance-B"}}}}
```

Flipping a single byte in `requestState` causes `instance-B` to reject the request with `HTTP 400` and JSON-RPC `-32602` (`invalid_signature`). Tokens signed with a different secret or past `exp` hit the same rejection path:

```http
HTTP/1.1 400 Bad Request
Content-Type: application/json; charset=utf-8

{"jsonrpc":"2.0","id":"curl-mrtr-tamper","error":{"code":-32602,"message":"Invalid requestState: invalid_signature","data":{"reason":"invalid_signature","rejectedBy":"instance-B"}}}
```

> HMAC-SHA256 guarantees **integrity** (tamper detection), not **confidentiality**—a client can still base64url-decode the payload. If `requestState` needs to carry internal IDs or sensitive parameters, encrypt it with an AEAD cipher such as **AES-256-GCM**. For OAuth 2.1 token validation and remote MCP security testing, see [the remote MCP OAuth 2.1 security testing guide](/en/posts/remote-mcp-oauth-2-1-security-testing/).
{: .prompt-warning }

---

## 5. Response caching with ttlMs and cacheScope

Without long-lived sessions, clients would otherwise hammer `tools/list` and static `resources/read` on every turn. MCP `2026-07-28` (SEP-2549) adds `ttlMs` (milliseconds, `>= 0`) and `cacheScope` (`"public"` or `"private"`) to `"complete"` `CacheableResult` payloads:

- **`cacheScope: "public"`**: Shared metadata (`server/discover`, `tools/list`) that any caller can reuse until `ttlMs` expires.
- **`cacheScope: "private"`**: Caller- or tenant-specific `resources/read` payloads. The cache key must include the caller identity to prevent cross-tenant leaks.
- **`ttlMs: 0` and `resultType: "input_required"`**: Real-time resources (`ttlMs: 0`) and intermediate MRTR responses (which omit `ttlMs` and `cacheScope` altogether) are never cached.

```typescript
// src/caching-client.ts (ttlMs / cacheScope client cache excerpt)
const publicKey = this.cacheKey(options.method, options.params, '__public__');
const privateKey = this.cacheKey(options.method, options.params, callerId);

for (const key of [privateKey, publicKey]) {
  const hit = this.cache.get(key);
  if (hit && now() < hit.expiresAt) {
    return { status: 200, headers: new Headers({ 'content-type': 'application/json' }), body: hit.body, fromCache: true };
  }
  if (hit && now() >= hit.expiresAt) {
    this.cache.delete(key);
  }
}

// ... after POST /mcp ...
const result = body.result as Record<string, unknown> | undefined;
if (
  res.status === 200 &&
  result &&
  result.resultType === 'complete' &&
  typeof result.ttlMs === 'number' &&
  result.ttlMs > 0 &&
  (result.cacheScope === 'public' || result.cacheScope === 'private')
) {
  const storeKey = result.cacheScope === 'public' ? publicKey : privateKey;
  this.cache.set(storeKey, { expiresAt: now() + result.ttlMs, cacheScope: result.cacheScope, body });
}
```

Injecting a deterministic virtual clock (`now`) verifies cache hits, scope isolation, expiration, and non-caching directly against the server call counters:

| Step | Caller / virtual time | Response `ttlMs` / `cacheScope` | Cache outcome | Server call counter |
| :--- | :--- | :--- | :--- | :--- |
| `tools/list` #1 | `user-1` / `t=0ms` | `30000` / `public` | Miss | `toolsListCalls = 1` |
| `tools/list` #2 | `user-2` / `t=10000ms` | `30000` / `public` | **Hit (shared across callers)** | `toolsListCalls = 1` |
| `resources/read` (`config://app/prod`) #1 | `user-1` / `t=0ms` | `5000` / `private` | Miss | `resourcesReadCalls = 1` |
| `resources/read` (`config://app/prod`) #2 | `user-1` / `t=2000ms` | `5000` / `private` | **Hit (same caller)** | `resourcesReadCalls = 1` |
| `resources/read` (`config://app/prod`) #3 | `user-2` / `t=2000ms` | `5000` / `private` | **Miss (scope isolated)** | `resourcesReadCalls = 2` |
| `resources/read` (`config://app/prod`) #4 | `user-1` / `t=6000ms` | `5000` / `private` | **Miss (TTL expired)** | `resourcesReadCalls = 3` |
| `resources/read` (`config://app/realtime`) ×2 | `user-1` / `t=6000ms` | `0` / `private` | **Miss every time** | `resourcesReadCalls = 5` |
| `tools/call` (`deploy_service`, Round 1) ×2 | `user-1` / `t=6000ms` | `undefined` (`input_required`) | **Miss every time** | `toolsCallCalls` `+2` |

The key takeaways are that `private` resources stay isolated per caller (`user-2` triggers a separate server call, advancing `resourcesReadCalls` to `2`), and `input_required` responses omit `ttlMs`/`cacheScope` altogether so every retry receives a fresh `requestState`.

---

## 6. subscriptions/listen POST SSE streams and opt-in filtering

MCP `2026-07-28` replaces standalone `HTTP GET /mcp` SSE streams and separate `resources/subscribe` calls with a single long-lived `POST /mcp` `subscriptions/listen` stream. Three rules govern the wire behavior:

1. **Reject legacy `GET /mcp`**: Return `HTTP 405 Method Not Allowed` with `Allow: POST`.
2. **Send acknowledgment first**: Immediately after opening `Content-Type: text/event-stream`, emit `notifications/subscriptions/acknowledged` with `_meta["io.modelcontextprotocol/subscriptionId"]` matching the original request `id`. No change notification may precede it.
3. **Enforce opt-in filters strictly**: Only push events matching the client's `resourceSubscriptions` URIs and boolean flags (`toolsListChanged`, etc.). Drop everything else.

```typescript
// src/stateless-mcp-server.ts (subscriptions/listen SSE excerpt)
case 'subscriptions/listen': {
  stats.subscriptionsOpened += 1;
  const subscriptionId = String(reqId ?? `sub-${stats.subscriptionsOpened}`);
  const requestedFilters = (params.notifications ?? {}) as {
    toolsListChanged?: boolean;
    resourcesListChanged?: boolean;
    promptsListChanged?: boolean;
    resourceSubscriptions?: string[];
  };

  const acceptedFilters = {
    toolsListChanged: requestedFilters.toolsListChanged === true,
    resourcesListChanged: requestedFilters.resourcesListChanged === true,
    promptsListChanged: requestedFilters.promptsListChanged === true,
    resourceSubscriptions: Array.isArray(requestedFilters.resourceSubscriptions)
      ? [...requestedFilters.resourceSubscriptions]
      : []
  };

  res.writeHead(200, {
    'Content-Type': 'text/event-stream; charset=utf-8',
    'Cache-Control': 'no-cache, no-transform',
    Connection: 'keep-alive'
  });

  // 1) Acknowledgment MUST be sent before any change notification
  writeSseEvent(res, {
    jsonrpc: '2.0',
    method: 'notifications/subscriptions/acknowledged',
    params: {
      notifications: acceptedFilters,
      _meta: {
        [SUBSCRIPTION_ID_META_KEY]: subscriptionId,
        [SERVER_INFO_META_KEY]: serverInfo
      }
    }
  });

  // 2) Push only opted-in resource updates
  const onResourceUpdated = (uri: string) => {
    if (!acceptedFilters.resourceSubscriptions.includes(uri)) return;
    writeSseEvent(res, {
      jsonrpc: '2.0',
      method: 'notifications/resources/updated',
      params: { uri, _meta: { [SUBSCRIPTION_ID_META_KEY]: subscriptionId } }
    });
  };
  events.on('resource:updated', onResourceUpdated);
  req.on('close', () => events.off('resource:updated', onResourceUpdated));
  return;
}
```

Checking both `POST /mcp` `subscriptions/listen` and legacy `GET /mcp` with `curl`:

```bash
# 1) POST /mcp subscriptions/listen -> acknowledgment arrives as first SSE frame
curl -sS -i -N --max-time 1 -X POST http://127.0.0.1:18781/mcp \
  -H 'Content-Type: application/json' \
  -H 'Accept: text/event-stream' \
  -H 'MCP-Protocol-Version: 2026-07-28' \
  -H 'Mcp-Method: subscriptions/listen' \
  -d '{"jsonrpc":"2.0","id":"sub-curl-1","method":"subscriptions/listen","params":{"notifications":{"resourceSubscriptions":["config://app/prod"],"toolsListChanged":false},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}'
```

```http
HTTP/1.1 200 OK
Content-Type: text/event-stream; charset=utf-8
Cache-Control: no-cache, no-transform
Connection: keep-alive

event: message
data: {"jsonrpc":"2.0","method":"notifications/subscriptions/acknowledged","params":{"notifications":{"toolsListChanged":false,"resourcesListChanged":false,"promptsListChanged":false,"resourceSubscriptions":["config://app/prod"]},"_meta":{"io.modelcontextprotocol/subscriptionId":"sub-curl-1","io.modelcontextprotocol/serverInfo":{"name":"namju-stateless-mcp","version":"1.0.0","instanceId":"instance-A"}}}}
```

```bash
# 2) Legacy GET /mcp -> HTTP 405 Method Not Allowed
curl -sS -i -X GET http://127.0.0.1:18781/mcp
```

```http
HTTP/1.1 405 Method Not Allowed
Allow: POST
Content-Type: application/json; charset=utf-8

{"error":"Method Not Allowed","detail":"MCP 2026-07-28 uses POST /mcp (including subscriptions/listen)"}
```

In the integration test, after opening the stream for `config://app/prod` with `toolsListChanged: false`, the server emits four events in order: `config://app/prod`, `config://app/dev` (not subscribed), `tools/list_changed` (disabled), and `config://app/prod` again. The client receives exactly three frames (`acknowledged` → `config://app/prod` → `config://app/prod`), confirming both stream liveness and strict filtering.

---

## 7. Verification results and production checklist

Running `tsc --noEmit` (zero errors) followed by Node's built-in test runner (`node --test`) passes all 6 suites and 10 integration tests in `221.84ms`:

```text
▶ Stateless MCP 2026-07-28 Protocol Verification (C2~C6)
  ▶ C2: server/discover, zero-handshake tools/call, and -32022 version negotiation
    ✔ returns server/discover metadata without initialize or Mcp-Session-Id (15.53ms)
    ✔ succeeds on direct tools/call without prior server/discover or initialize (2.10ms)
    ✔ rejects unsupported protocol version with HTTP 400 and JSON-RPC -32022 (1.39ms)
  ▶ C3: Mcp-Method / Mcp-Name / MCP-Protocol-Version header validation (-32020)
    ✔ rejects missing Mcp-Method header with HTTP 400 and -32020 (1.42ms)
    ✔ rejects mismatched Mcp-Method header with HTTP 400 and -32020 (1.13ms)
    ✔ rejects missing and mismatched Mcp-Name header on tools/call with HTTP 400 and -32020 (1.61ms)
  ▶ C4: Multi-instance MRTR (instance A -> instance B) with HMAC-SHA256 requestState
    ✔ completes round 2 on isolated instance B and rejects tampered/wrong-secret/expired tokens (5.71ms)
  ▶ C5: CacheableResult (ttlMs / cacheScope) vs expiration vs input_required non-caching
    ✔ caches public tools/list and private resources/read within ttlMs, expires properly, and skips input_required (4.72ms)
  ▶ C6: subscriptions/listen SSE stream (acknowledgment first, opt-in filter, GET 405)
    ✔ returns HTTP 405 Method Not Allowed on legacy GET /mcp (0.82ms)
    ✔ sends acknowledgment first with subscriptionId and strictly enforces opt-in filters (2.40ms)
ℹ tests 10 | suites 6 | pass 10 | fail 0 | duration_ms 221.84
```

Here is the summary of what was verified and where each test's scope stops:

| Area | Verified outcome | Scope and limits |
| :--- | :--- | :--- |
| **SDK v2 split** | `core@2.6.0` (173) and `server@2.6.0` (92) exports verified; root `LATEST_PROTOCOL_VERSION` is `'2025-11-25'` | Measured on `2.6.0`; future releases may promote the root constant |
| **Discovery & `-32022`** | Sessionless `server/discover` passes `DiscoverResultSchema`, direct `tools/call` succeeds, `2024-11-05` returns `-32022` | Custom HTTP handler validated against official `DiscoverResultSchema` |
| **Header checks (`-32020`)** | Missing/mismatched `Mcp-Method` and `Mcp-Name` (4 cases) all return `HTTP 400` + `-32020` | `Mcp-Param-*` Base64 sentinel encoding out of scope |
| **Multi-instance MRTR** | `instance-A` issues `requestState`, `instance-B` completes Round 2; tampered/wrong-secret/expired tokens return `-32602` | HMAC-SHA256 integrity only (add AES-GCM for confidentiality) |
| **Response caching** | `public` sharing, `private` isolation, TTL expiry, and `ttlMs: 0` / `input_required` bypass verified | Expiration boundary tested with deterministic virtual clock (`now`) |
| **SSE subscriptions** | `GET /mcp` returns 405, `acknowledged` arrives first with `subscriptionId`, opt-in filter blocks unsubscribed events | Single-process `EventEmitter` (multi-instance fan-out needs an external broker) |

> **Production pitfalls to watch for**
> 1. **Reverse proxies stripping custom headers**: Some API gateways and WAFs drop non-allowlisted headers (`MCP-Protocol-Version`, `Mcp-Method`, `Mcp-Name`) before forwarding upstream. Unless you allowlist all three headers, valid clients will fail with `-32020`.
> 2. **Multi-instance SSE fan-out**: An in-process `EventEmitter` only delivers notifications to streams connected to that single pod. Across multiple replicas, back `subscriptions/listen` with Redis Pub/Sub, NATS, or another external broker.
> 3. **HMAC key length and zero-downtime rotation**: `@modelcontextprotocol/server@2.6.0`'s `createRequestStateCodec` enforces a 32-byte minimum secret. To rotate keys without breaking in-flight MRTR Round 2 calls, verify against a key ring (`[currentSecret, previousSecret]`) while signing only with `currentSecret`.
{: .prompt-warning }

Before deploying a Stateless MCP `2026-07-28` server, run through these five checks:

- [ ] You depend on the modular v2 packages (`@modelcontextprotocol/server`, `@modelcontextprotocol/node`) rather than `@modelcontextprotocol/sdk` 1.x, and set `legacy: 'reject'` if you don't serve legacy clients.
- [ ] Your reverse proxy forwards `MCP-Protocol-Version`, `Mcp-Method`, and `Mcp-Name` untouched, and the server rejects any mismatch with `HTTP 400` + `-32020`.
- [ ] All server replicas share the same 32+ byte `REQUEST_STATE_SECRET`, and CI tests cover tampered, wrong-secret, and expired `requestState` tokens.
- [ ] User-scoped resources return `cacheScope: "private"`, while `input_required` responses omit `ttlMs` and `cacheScope`.
- [ ] `subscriptions/listen` emits `notifications/subscriptions/acknowledged` as frame 1, and multi-replica deployments wire notifications through a shared pub/sub broker.

{% linkpreview "https://modelcontextprotocol.io/specification/2026-07-28" %}

{% linkpreview "https://github.com/modelcontextprotocol/typescript-sdk" %}
