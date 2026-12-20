---
title: "Securing remote MCP servers with OAuth 2.1 and CI testing"
description: "Implement OAuth 2.1 (RFC 9728, 8707, 9207, CIMD), per-tool scopes, DNS rebinding guards, W3C traceparent propagation, and CI tests for remote MCP servers."
date: 2026-12-24 12:00:00 +0900
tags: [mcp, oauth2, security, typescript, testing]
alt_url: /posts/remote-mcp-oauth-2-1-security-testing/
mermaid: true
---

> Moving an MCP server from local `stdio` to remote Streamable HTTP shifts authentication, authorization, browser isolation, and downstream credential boundaries onto your server. This guide implements and verifies OAuth 2.1 (RFC 9728, PKCE `S256`, RFC 8707, RFC 9207, CIMD), per-tool scope enforcement, DNS rebinding protection, token passthrough blocking, W3C `traceparent` propagation, and CI integration tests using the modular TypeScript v2 MCP SDK.

> Every snippet and response below was verified on macOS (`Node.js v22.23.3`) with `@modelcontextprotocol/server@2.6.0`, `@modelcontextprotocol/client@2.6.0`, `@modelcontextprotocol/express@2.0.3`, `@modelcontextprotocol/node@2.1.3`, `@modelcontextprotocol/inspector@2.20.0`, `express@^5.1.0`, `jose@^6.0.11`, and `zod@^4.0.0`, running against a local mock OAuth 2.1 authorization server and mock downstream API.
{: .prompt-info }

## 1. Why remote MCP servers need OAuth 2.1 and layered defenses

When a local AI host spawns an MCP server over `stdio`, OS process ownership acts as the access boundary. Once you expose a Streamable HTTP endpoint such as `/api/mcp`, external clients can invoke tools over the network, and even a `localhost`-bound dev server becomes reachable from malicious browser tabs through DNS rebinding.

Real advisories in the ecosystem show how fast those gaps get exploited. In `@modelcontextprotocol/sdk` versions below `1.24.0`, **`CVE-2025-66414`** exposed locally bound HTTP servers to DNS rebinding because `Host` headers weren't checked. Later, **`GHSA-6qxp-vccf-f47h`** (patched in `1.31.0` and `2.2.0`) addressed OAuth authorization response issuer validation and redirect handling weaknesses. Earlier notes covered the protocol contract in [MCP specification mandatory requirements](/en/posts/mcp-spec-mandatory-requirements-checklist/) and [Stateless MCP 2026-07-28 protocol implementation](/en/posts/stateless-mcp-2026-07-28-protocol-implementation/). For a remote production server, you need five explicit layers on top of that transport: **Host/Origin validation -> RFC 9728 discovery -> OAuth 2.1 token verification (PKCE, RFC 8707, RFC 9207, CIMD) -> per-tool scopes -> downstream credential isolation**.

In TypeScript, the monolithic v1 line (`@modelcontextprotocol/sdk@1.32.3`) currently coexists with the modular v2 packages introduced after the [official MCP SDK server and client guide](/en/posts/mcp-official-sdk-server-client-guide/). I standardized on the v2 modular packages here because they ship the `2026-07-28` security primitives and Express middleware out of the box.

| Area | v1 monolithic (`@modelcontextprotocol/sdk@1.32.3`) | v2 modular (`server@2.6.0`, `express@2.0.3`, `node@2.1.3`, `client@2.6.0`) |
| :--- | :--- | :--- |
| Package layout | Single package with subpath imports | Dedicated packages (`server`, `client`, `express`, `node`) |
| Express security middleware | Manual middleware around `StreamableHTTPServerTransport` | Built-in `createMcpExpressApp`, `hostHeaderValidation`, `originValidation` |
| Per-tool `403` scope challenges | Manual `WWW-Authenticate` assembly in handlers or middleware | Automatic `403 insufficient_scope` via `registerTool(..., { scopeChallenge: requireScopes(...) })` |
| `2026-07-28` security & tracing APIs | Maintenance line | Built-in `TRACEPARENT_META_KEY`, `validateAuthorizationResponseIssuer`, `validateClientMetadataUrl`, `expectedResource` |

Here is the full request path a remote MCP call must clear before it touches a downstream API:

```mermaid
flowchart TD
    A["Client Request (POST /api/mcp)"] --> B["Host & Origin Validation (403)"]
    B --> C["Bearer Auth & RFC 8707 aud (401 + RFC 9728)"]
    C --> D["Tool Scope Check (403 insufficient_scope)"]
    D --> E["Downstream API (Server Token + traceparent)"]
```

---

## 2. RFC 9728 discovery and OAuth 2.1 authorization flow

Remote MCP clients don't hardcode your identity provider's endpoints. Instead, the MCP server acts as an **OAuth 2.1 Resource Server**: when an unauthenticated request arrives, it responds with `401 Unauthorized` and points the client to its **RFC 9728 Protected Resource Metadata** URL inside `WWW-Authenticate`.

Subpath deployments are where many implementations break. If your endpoint lives at `/api/mcp` rather than `/`, RFC 9728 places the metadata document at `/.well-known/oauth-protected-resource/api/mcp`. Using `getOAuthProtectedResourceMetadataUrl(resourceServerUrl)` and `mcpAuthMetadataRouter` from `@modelcontextprotocol/express@2.0.3` keeps the challenge header and the served metadata path aligned automatically.

```ts
// src/mcp-server.ts (Protected Express MCP server setup)
// Packages: @modelcontextprotocol/express@2.0.3, @modelcontextprotocol/node@2.1.3, @modelcontextprotocol/server@2.6.0
import {
  createMcpExpressApp,
  getOAuthProtectedResourceMetadataUrl,
  mcpAuthMetadataRouter,
  requireBearerAuth
} from '@modelcontextprotocol/express';
import { NodeStreamableHTTPServerTransport } from '@modelcontextprotocol/node';
import { httpTraceStorage } from './trace.js';

const app = createMcpExpressApp({
  host: '127.0.0.1',
  allowedHosts: ['127.0.0.1', 'localhost', '[::1]'],
  allowedOrigins: ['127.0.0.1', 'localhost', '[::1]']
});

const resourceServerUrl = new URL('/api/mcp', baseUrl);
const resourceMetadataUrl = getOAuthProtectedResourceMetadataUrl(resourceServerUrl);

// Serves RFC 9728 metadata at /.well-known/oauth-protected-resource/api/mcp
app.use(
  mcpAuthMetadataRouter({
    oauthMetadata,
    resourceServerUrl,
    scopesSupported: ['mcp:tools:read', 'mcp:tools:write'],
    resourceName: 'Secure Inventory MCP Server'
  })
);

// Bind HTTP traceparent header into AsyncLocalStorage for handler fallback
app.use('/api/mcp', (req, _res, next) => {
  httpTraceStorage.run(
    { traceparent: req.header('traceparent'), tracestate: req.header('tracestate') },
    next
  );
});

// Verify JWT signature, iss, and RFC 8707 aud (expectedResource)
app.use(
  '/api/mcp',
  requireBearerAuth({
    verifier,
    expectedResource: resourceServerUrl, // Must be a URL object, not a string
    resourceMetadataUrl
  })
);

app.post('/api/mcp', async (req, res) => {
  const mcpServer = createInventoryMcpServer(deps);
  const transport = new NodeStreamableHTTPServerTransport({
    sessionIdGenerator: undefined,
    enableJsonResponse: true
  });
  res.on('close', () => {
    void transport.close();
    void mcpServer.close();
  });
  await mcpServer.connect(transport);
  await transport.handleRequest(req, res, req.body);
});
```

Sending an unauthenticated `POST /api/mcp` against this server returns:

```http
HTTP/1.1 401 Unauthorized
WWW-Authenticate: Bearer error="invalid_token", error_description="Missing Authorization header", resource_metadata="http://127.0.0.1:<port>/.well-known/oauth-protected-resource/api/mcp"
Content-Type: application/json

{"error":"invalid_token","error_description":"Missing Authorization header"}
```

Following the `resource_metadata` URL with `GET` returns `200 OK` and this JSON payload:

```json
{
  "resource": "http://127.0.0.1:<port>/api/mcp",
  "authorization_servers": ["http://127.0.0.1:<as-port>"],
  "scopes_supported": ["mcp:tools:read", "mcp:tools:write"],
  "resource_name": "Secure Inventory MCP Server"
}
```

> **`mcpAuthMetadataRouter` omits `bearer_methods_supported` by default**: In `@modelcontextprotocol/express@2.0.3`, the default RFC 9728 response includes `resource`, `authorization_servers`, `scopes_supported`, and `resource_name`, while leaving out `bearer_methods_supported`. The field is optional in RFC 9728, so compliant MCP clients work without it, but if an enterprise gateway requires `"bearer_methods_supported": ["header"]`, you'll need a custom metadata handler.
{: .prompt-warning }

Once discovery finishes, the client runs the OAuth 2.1 authorization code flow. Beyond the baseline covered in [OAuth 2.1 and RFC 9700 PKCE S256 requirements](/en/posts/oauth2-1-rfc9700-pkce-s256-implicit-ropc/), MCP `2026-07-28` adds **RFC 8707 `resource` audience binding**, **RFC 9207 `iss` verification**, and **CIMD (Client ID Metadata Document)**.

CIMD replaces Dynamic Client Registration (DCR) for most public MCP ecosystems because it removes unbounded registration state from the authorization server:

| Dimension | DCR (RFC 7591) | CIMD (HTTPS URL `client_id`) |
| :--- | :--- | :--- |
| Client onboarding | Dynamic `POST /register` to the authorization server | Client hosts JSON metadata on its own domain and uses that HTTPS URL as `client_id` |
| Server-side state | Unbounded client records stored in the IdP database (DoS risk) | Stateless verification with standard HTTP caching |
| Trust boundary | Open registration invites spam clients | Tied to HTTPS domain ownership; non-root path required (`validateClientMetadataUrl`) |

Running the mock OAuth 2.1 authorization server against `@modelcontextprotocol/client@2.6.0` and our protected MCP server verified five boundary cases:

| Test case | Input / condition | Observed result |
| :--- | :--- | :--- |
| **CIMD URL validation** | `https://client.example.test/oauth/mcp-client.json` vs `http://...` or root `https://client.example.test/` | `validateClientMetadataUrl` accepts only HTTPS non-root URLs and throws on HTTP or root paths |
| **Wrong PKCE `S256` verifier** | Mismatched `code_verifier` on `POST /token` | `400 Bad Request` (`{"error":"invalid_grant","error_description":"PKCE S256 code_verifier mismatch"}`) |
| **Spoofed RFC 9207 `iss`** | Callback contains `iss=https://evil-as.example.test` | `validateAuthorizationResponseIssuer` throws **`IssuerMismatchError`** and aborts the exchange |
| **Wrong RFC 8707 `aud`** | Validly signed JWT issued for a different resource URL | `requireBearerAuth` rejects with `401 Unauthorized` (`"Token was not issued for this resource"`) |
| **Valid OAuth 2.1 flow** | CIMD + PKCE `S256` + matching `resource` + matching `iss` | Access token issued and `POST /api/mcp` returns `200 OK` |

Watch two exact SDK details when wiring this up:
1. `@modelcontextprotocol/client@2.6.0` throws **`IssuerMismatchError`** (`Issuer mismatch in authorization response (RFC 9207): expected "...", received "..."`) on `iss` mismatches—not `AuthorizationServerMismatchError`.
2. `@modelcontextprotocol/express@2.0.3` expects a **`URL` instance** for `requireBearerAuth({ expectedResource: resourceServerUrl })`, not a plain string. Your `OAuthTokenVerifier` should likewise return `resource: new URL(rawAud)` inside `AuthInfo` so audience comparison succeeds.

---

## 3. Per-tool scope enforcement and blocking token passthrough

Accepting any valid token for every tool breaks least privilege. Reading inventory (`read_inventory`) should require only `mcp:tools:read`, while deleting a record (`delete_record`) must require `mcp:tools:write`.

Enforcing per-tool scopes purely in HTTP middleware forces you to parse JSON-RPC bodies before the MCP router runs. In `@modelcontextprotocol/server@2.6.0`, declaring `scopeChallenge: requireScopes('mcp:tools:write')` on `registerTool` delegates that check to the transport layer, which automatically emits an **RFC 6750 Section 3.1 Step-Up Authorization** response when a scope is missing.

The second hard boundary is **prohibiting token passthrough**. Never forward the client's MCP bearer token to downstream REST APIs (GitHub, Slack, or internal services). Doing so violates RFC 8707 audience isolation, confuses downstream audit logs, and turns your MCP server into a confused deputy.

```ts
// src/mcp-server.ts (Per-tool scope check, credential isolation, and trace propagation)
import * as z from 'zod/v4';
import { McpServer, requireScopes } from '@modelcontextprotocol/server';
import { resolveTraceContext } from './trace.js';

server.registerTool(
  'delete_record',
  {
    title: 'Delete Record',
    description: 'Delete a record in the downstream API (requires mcp:tools:write)',
    inputSchema: z.object({ recordId: z.string().min(1) }),
    // Transport automatically returns 403 + WWW-Authenticate insufficient_scope if missing
    scopeChallenge: requireScopes('mcp:tools:write')
  },
  async ({ recordId }, ctx) => {
    const trace = resolveTraceContext(ctx.mcpReq._meta as Record<string, unknown> | undefined);

    // Token passthrough is forbidden: call downstream API with server-owned credentials only
    const upstreamRes = await fetch(
      `${deps.downstreamApiUrl}/v1/records/${encodeURIComponent(recordId)}`,
      {
        method: 'DELETE',
        headers: {
          authorization: `Bearer ${deps.downstreamServiceToken}`,
          traceparent: trace.childTraceparent,
          ...(trace.tracestate ? { tracestate: trace.tracestate } : {})
        }
      }
    );

    const body = await upstreamRes.json();
    return {
      content: [
        {
          type: 'text',
          text: JSON.stringify({ status: upstreamRes.status, data: body, trace })
        }
      ]
    };
  }
);
```

Calling `delete_record` with a token scoped only to `mcp:tools:read` produced this exact HTTP response:

```http
HTTP/1.1 403 Forbidden
WWW-Authenticate: Bearer error="insufficient_scope", error_description="Insufficient scope", scope="mcp:tools:write", resource_metadata="http://127.0.0.1:<port>/.well-known/oauth-protected-resource/api/mcp"
Content-Type: application/json

{"error":"insufficient_scope","error_description":"Insufficient scope"}
```

A compliant client reads `scope="mcp:tools:write"` from the header, prompts the user for step-up consent, and retries with the upgraded token. I also verified both sides of the token passthrough boundary:

1. **Inbound rejection**: Sending a validly signed token whose `aud` is `https://downstream.example.test/v1` fails at `requireBearerAuth` with `401` (`"Token was not issued for this resource"`).
2. **Outbound isolation**: When a valid MCP token invokes `read_inventory` or `delete_record`, the mock downstream API receives only the server-owned token (`Bearer svc_downstrea***`), confirming `authMatchesClientToken: false`.

If a downstream API requires per-user delegation instead of a server service account, exchange the incoming token via **RFC 8693 OAuth 2.0 Token Exchange** for a downscoped token whose `aud` explicitly targets that downstream API.

---

## 4. Blocking DNS rebinding with Host and Origin validation

Binding a dev server to `127.0.0.1` doesn't protect it from a user's browser. In a DNS rebinding attack (`CVE-2025-66414`), an attacker serves a page on `attacker.example.test`, waits for a short DNS TTL to expire, and flips the domain's A record to `127.0.0.1`. Because the origin string stays `attacker.example.test`, the browser lets the script send requests straight to your local MCP port.

Blocking this requires validating both headers against allowlists:
- **`Host` validation**: Even when the TCP socket hits `127.0.0.1`, the browser sends `Host: attacker.example.test`. Rejecting any host outside `allowedHosts` stops the rebinding attempt immediately.
- **`Origin` validation**: Browsers attach `Origin` to cross-origin requests. Reject disallowed origins while still permitting non-browser clients (CLI tools, backend services) that omit `Origin`.

In `@modelcontextprotocol/express@2.0.3`, `createMcpExpressApp({ host, allowedHosts, allowedOrigins })` wires `hostHeaderValidation` and `originValidation` ahead of your MCP route. Note that `allowedOrigins` matches hostnames (such as `localhost` or `127.0.0.1`) rather than full scheme-and-port origin strings. Testing all four cases against our local server gave:

| Test case | Sent headers | HTTP status | Response body / outcome |
| :--- | :--- | :---: | :--- |
| **Non-browser client** | Valid `Host: 127.0.0.1:<port>`, no `Origin` | `200` | Allowed (MCP tool executes) |
| **DNS rebinding attempt** | `Host: attacker.example.test` | `403` | `{"jsonrpc":"2.0","error":{"code":-32000,"message":"Invalid Host: attacker.example.test"},"id":null}` |
| **Disallowed browser origin** | `Origin: https://evil.example.test` | `403` | `{"jsonrpc":"2.0","error":{"code":-32000,"message":"Invalid Origin: evil.example.test"},"id":null}` |
| **Allowed local UI origin** | `Origin: http://localhost:6274` | `200` | Allowed (e.g., local MCP Inspector UI) |

You can reproduce both `403` rejections directly with `curl`:

```bash
# Spoofed Host header -> 403 Forbidden (Invalid Host)
curl -i -X POST http://127.0.0.1:3000/api/mcp \
  -H "Host: attacker.example.test" \
  -H "Content-Type: application/json" \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}'

# Disallowed Origin header -> 403 Forbidden (Invalid Origin)
curl -i -X POST http://127.0.0.1:3000/api/mcp \
  -H "Origin: https://evil.example.test" \
  -H "Content-Type: application/json" \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}'
```

> When running behind Nginx or an ALB, preserve the external `Host` header (`proxy_set_header Host $host;`) rather than rewriting it to an internal container name, and list your production hostnames explicitly in `allowedHosts`. Otherwise valid external traffic gets blocked with `403`.
{: .prompt-warning }

---

## 5. Debugging requests with W3C traceparent and MCP Inspector

Tracing a failure across an agent, MCP client, remote MCP server, and downstream REST API is guesswork without a shared trace ID. MCP `2026-07-28` (`SEP-414`) standardizes W3C Trace Context fields (`traceparent`, `tracestate`, `baggage`) inside JSON-RPC `params._meta`.

There is one important SDK detail to handle when supporting both `_meta` and legacy HTTP headers. In `@modelcontextprotocol/server@2.6.0`, the tool handler's `ctx.http` exposes `authInfo`, not raw Express `req.headers`. To prioritize `params._meta.traceparent` (`TRACEPARENT_META_KEY`) while still falling back to the incoming HTTP `traceparent` header, bind the HTTP header into Node's `AsyncLocalStorage` inside an Express middleware:

```ts
// src/trace.ts (SEP-414 _meta.traceparent primary + AsyncLocalStorage HTTP fallback)
import { AsyncLocalStorage } from 'node:async_hooks';
import { randomBytes } from 'node:crypto';
import { TRACEPARENT_META_KEY, TRACESTATE_META_KEY } from '@modelcontextprotocol/server';

const TRACEPARENT_RE = /^00-([0-9a-f]{32})-([0-9a-f]{16})-([0-9a-f]{2})$/;

export interface HttpTraceContext {
  traceparent?: string;
  tracestate?: string;
}

export const httpTraceStorage = new AsyncLocalStorage<HttpTraceContext>();

export function parseTraceparent(value: unknown) {
  if (typeof value !== 'string') return undefined;
  const match = TRACEPARENT_RE.exec(value.trim());
  if (!match) return undefined;
  const [, traceId, parentSpanId, traceFlags] = match;
  if (traceId === '0'.repeat(32) || parentSpanId === '0'.repeat(16)) return undefined;
  return { traceId, parentSpanId, traceFlags };
}

export function resolveTraceContext(meta?: Record<string, unknown>) {
  const httpCtx = httpTraceStorage.getStore();
  const metaTrace = parseTraceparent(meta?.[TRACEPARENT_META_KEY]);
  const httpTrace = parseTraceparent(httpCtx?.traceparent);
  const tracestate =
    typeof meta?.[TRACESTATE_META_KEY] === 'string'
      ? (meta[TRACESTATE_META_KEY] as string)
      : httpCtx?.tracestate;

  const spanId = randomBytes(8).toString('hex');
  const picked = metaTrace ?? httpTrace;
  const source = metaTrace ? 'mcp_meta' : httpTrace ? 'http_header' : 'generated';
  const traceId = picked?.traceId ?? randomBytes(16).toString('hex');
  const traceFlags = picked?.traceFlags ?? '01';

  return {
    source,
    traceId,
    parentSpanId: picked?.parentSpanId,
    spanId,
    traceFlags,
    childTraceparent: `00-${traceId}-${spanId}-${traceFlags}`,
    tracestate
  };
}
```

Whether `00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01` arrives via `params._meta.traceparent` or the HTTP `traceparent` header, the handler preserves the 32-hex `trace-id`, mints a fresh 16-hex child `span-id`, logs the correlation metadata, and forwards the child `traceparent` to the downstream API.

To inspect this behavior from a terminal without opening a browser UI, run **`@modelcontextprotocol/inspector@2.20.0 --cli`** with `--header` and `--tool-metadata`:

```bash
npx -y @modelcontextprotocol/inspector@2.20.0 --cli http://127.0.0.1:<port>/api/mcp \
  --transport http \
  --header "Authorization: Bearer <ACCESS_TOKEN>" \
  --method tools/call \
  --tool-name read_inventory \
  --tool-arg sku=SKU-100 \
  --tool-metadata traceparent=00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01
```

```json
{
  "content": [
    {
      "type": "text",
      "text": "{\"status\":200,\"data\":{\"sku\":\"SKU-100\",\"stock\":42,\"warehouse\":\"ICN-A\"},\"trace\":{\"source\":\"mcp_meta\",\"traceId\":\"4bf92f3577b34da6a3ce929d0e0e4736\",\"spanId\":\"259768e60ed8876c\",\"childTraceparent\":\"00-4bf92f3577b34da6a3ce929d0e0e4736-259768e60ed8876c-01\"}}"
    }
  ]
}
```

The output confirms `source: "mcp_meta"`, the unchanged `traceId`, and the newly generated child `spanId` (`259768e60ed8876c`), which matched the header received by the mock downstream API.

---

## 6. Automating MCP security and contract tests in CI

Security regressions slip in quickly if you only test them manually in a browser UI. Relying on MCP Inspector's interactive mode or a fixed port (`6276`) inside CI causes port collisions across parallel jobs and hangs waiting for browser OAuth logins. Splitting verification into three layers avoids both problems:

| Test layer | Tool / transport | What it verifies | Isolation & speed |
| :--- | :--- | :--- | :--- |
| **1. Unit & contract tests** | `InMemoryTransport.createLinkedPair()` | Tool schemas, handler logic, `_meta.traceparent` propagation | Zero sockets opened, millisecond runtime |
| **2. Security boundary integration** | `node --import tsx --test` + `port: 0` Express + mock AS/downstream | RFC 9728, PKCE `S256`, `aud`/`iss`/CIMD, per-tool `403`, `Host`/`Origin` `403`, no token passthrough | Ephemeral port (`0`), no external IdP needed |
| **3. Protocol CLI smoke check** | `@modelcontextprotocol/inspector --cli` | Real CLI compatibility, `--header`, `--stored-auth-only` non-interactive failure code | Runs as a final smoke step before deploy |

For layer 1, `InMemoryTransport.createLinkedPair()` connects `Client` and `McpServer` in memory so you can assert tool contracts and `_meta` propagation without binding a port:

```ts
// test/security.test.ts (InMemoryTransport contract test excerpt)
import { Client, InMemoryTransport } from '@modelcontextprotocol/client';
import { TRACEPARENT_META_KEY } from '@modelcontextprotocol/server';

const server = createInventoryMcpServer({
  downstreamApiUrl: downstream.url,
  downstreamServiceToken: downstream.serviceToken,
  traceLogs: []
});
const client = new Client({ name: 'ci-unit-client', version: '1.0.0' });
const [clientTransport, serverTransport] = InMemoryTransport.createLinkedPair();

await Promise.all([server.connect(serverTransport), client.connect(clientTransport)]);

const result = await client.callTool({
  name: 'read_inventory',
  arguments: { sku: 'SKU-100' },
  _meta: {
    [TRACEPARENT_META_KEY]: '00-abcdef0123456789abcdef0123456789-fedcba9876543210-01'
  }
});
```

Running the full 7-test suite (`node --import tsx --test`) covering layers 1 and 2 passed **7/7 in 362.56 ms** with zero external network calls:

```text
▶ Remote MCP Server OAuth 2.1, Security Boundaries, Tracing, and CI Tests (C1~C7)
  ✔ C1: Unauthenticated POST /api/mcp returns 401 + WWW-Authenticate and serves RFC 9728 metadata at subpath (22.56ms)
  ✔ C2: OAuth 2.1 PKCE S256 + RFC 8707 resource/aud + RFC 9207 iss + CIMD validation (26.49ms)
  ✔ C3: Per-tool scope enforcement returns 403 insufficient_scope for Step-Up Authorization (10.24ms)
  ✔ C4: Host and Origin header validation blocks DNS rebinding and unauthorized cross-origin requests with 403 (5.91ms)
  ✔ C5: Token passthrough is prohibited; foreign tokens are rejected and downstream receives server-owned credentials (4.50ms)
  ✔ C6: W3C traceparent propagates from params._meta (SEP-414) and HTTP header fallback with a new child span-id (5.46ms)
  ✔ C7: InMemoryTransport.createLinkedPair() verifies tool contracts and _meta.traceparent without opening ports (12.27ms)
ℹ tests 7 | pass 7 | fail 0 | duration_ms 362.56
```

When adding `@modelcontextprotocol/inspector@2.20.0 --cli` to CI as layer 3, keep two operational details in mind:
- **Use `--stored-auth-only` for non-interactive failure**: Passing `--stored-auth-only` against an unauthenticated endpoint prevents the CLI from spawning a browser or binding callback port `6276`. In our test run, it exited immediately with **`exit code 3`** and printed `{"error":{"code":"auth_required","message":"Error POSTing to endpoint: ..."}}`.
- **Node.js `EBADENGINE` warning**: `@modelcontextprotocol/inspector@2.20.0` declares `engines.node` as `^22.23.4 || ^24.22.1 || >=26.12.1`. Running `npx` on Node `v22.23.3` prints `npm warn EBADENGINE` on first fetch even though `tools/list`, `tools/call`, and `--stored-auth-only` all succeed. Pin your CI runner to Node `22.23.4+` or `24.x` to keep logs clean.

```yaml
# .github/workflows/mcp-security-ci.yml (minimal excerpt)
name: MCP Security & Contract CI
on: [pull_request]
jobs:
  test:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-node@v4
        with:
          node-version: "22.23.4"
      - run: npm ci
      - run: npm run typecheck
      - run: npm test
```

---

## 7. Production pitfalls and pre-deployment checklist

You don't always need the full OAuth 2.1 + RFC 9728 + CIMD stack. **Know when not to use it**: if a single internal backend calls an internal MCP server inside a private VPC (service-to-service), browser-oriented OAuth 2.1 authorization code flows add unnecessary complexity. An **internal API gateway with mTLS** or **OAuth Client Credentials with short-lived JWTs** is simpler and easier to audit. Reserve full OAuth 2.1 + RFC 9728 + CIMD for remote MCP servers that must accept dynamic desktop, web, or third-party AI clients acting on behalf of individual end users. If you also need metering or billing on top of user authorization, see [paid MCP server monetization architecture](/en/posts/paid-mcp-server-monetization-architecture/) for separating discovery from paid tool execution.

Three production pitfalls come up repeatedly during rollout:

> 1. **`tools/list` visibility vs. execution**: `scopeChallenge` on `registerTool` enforces scopes at **`tools/call` time** (`403 insufficient_scope`). If your security policy forbids revealing the existence of `delete_record` to read-only users, filter `tools/list` separately.
> 2. **Token leakage in structured logs**: Logging `traceparent`, `authInfo.extra.sub`, and `scopes` is safe and useful for debugging, but never serialize raw `Authorization` headers, `authInfo.token`, or downstream service credentials into logs.
> 3. **Subpath mismatch behind reverse proxies**: If clients hit `https://api.example.com/api/mcp` externally while Express mounts `/mcp` internally, `mcpAuthMetadataRouter` generates mismatched `resource` and `.well-known` URLs. Always construct `resourceServerUrl` from the public canonical URL.
{: .prompt-warning }

Before deploying a remote MCP server to production, verify these five checks:

- [ ] Unauthenticated requests return `401 Unauthorized` with a `WWW-Authenticate: Bearer ... resource_metadata="..."` header matching your exact public subpath.
- [ ] `requireBearerAuth` receives `expectedResource: new URL(...)` and rejects tokens issued for any other audience with `401`.
- [ ] Read and write tools declare separate `scopeChallenge: requireScopes(...)` rules and return `403 insufficient_scope` on insufficient privileges.
- [ ] `allowedHosts` and `allowedOrigins` are locked to your production allowlists, and downstream API calls never forward the client's bearer token.
- [ ] PR CI runs `InMemoryTransport` contract tests and `port: 0` security boundary integration tests (plus `--stored-auth-only` smoke checks when using Inspector CLI).

### References

{% linkpreview "https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization" %}

{% linkpreview "https://github.com/modelcontextprotocol/typescript-sdk" %}

{% linkpreview "https://github.com/modelcontextprotocol/inspector" %}
