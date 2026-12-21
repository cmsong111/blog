---
title: "원격 MCP 서버의 OAuth 2.1 인가 구현과 보안 검증 및 CI 테스트"
description: "원격 Streamable HTTP MCP 서버에 OAuth 2.1(RFC 9728·8707·9207·CIMD), Tool별 Scope, Host·Origin 차단, 토큰 패스스루 금지, W3C traceparent, CI 테스트를 구현하고 검증합니다."
date: 2026-12-21 21:00:00 +0900
tags: [mcp, oauth2, security, typescript, testing]
alt_url: /en/posts/remote-mcp-oauth-2-1-security-testing/
mermaid: true
---

> 로컬 `stdio` 프로세스로만 돌던 MCP 서버를 원격 Streamable HTTP로 공개하는 순간, 인증·인가·브라우저 경계·하류 API 격리가 모두 서버 책임으로 바뀝니다. 이 글에서는 Node.js + TypeScript v2 모듈형 MCP SDK로 OAuth 2.1 인가(RFC 9728·PKCE `S256`·RFC 8707·RFC 9207·CIMD), Tool별 Scope 제어, DNS Rebinding 차단, 토큰 패스스루 금지, W3C `traceparent` 분산 추적, CI 통합 테스트까지 한 번에 구현하고 검증한 결과를 정리합니다.

> 본문의 코드와 실측 결과는 macOS(`Node.js v22.23.3`), `@modelcontextprotocol/server@2.6.0`, `@modelcontextprotocol/client@2.6.0`, `@modelcontextprotocol/express@2.0.3`, `@modelcontextprotocol/node@2.1.3`, `@modelcontextprotocol/inspector@2.20.0`, `express@^5.1.0`, `jose@^6.0.11`, `zod@^4.0.0` 환경에서 로컬 Mock OAuth 2.1 인가 서버와 Mock 하류 API를 띄워 직접 검증했습니다.
{: .prompt-info }

## 1. 원격 MCP 서버에 OAuth 2.1과 다층 보안 경계가 필요한 이유

로컬 에이전트가 자식 프로세스로 MCP 서버를 띄우는 `stdio` 전송에서는 운영체제의 프로세스 소유권이 사실상 접근 통제 역할을 합니다. 하지만 원격 Streamable HTTP 엔드포인트(`/api/mcp`)를 열면 이야기가 완전히 달라집니다. 외부 클라이언트가 네트워크 너머에서 도구를 호출할 수 있고, 개발자 PC의 `localhost` 포트조차 사용자가 열어 둔 악성 브라우저 탭의 DNS Rebinding 요청에 노출될 수 있습니다.

실제 생태계에서도 이 경계가 뚫린 보안 권고가 잇따라 보고되었습니다. `@modelcontextprotocol/sdk` 1.24.0 미만에서는 로컬 바인딩 HTTP 서버가 `Host` 헤더를 검증하지 않아 DNS Rebinding에 노출되는 **`CVE-2025-66414`**가 발생했고, OAuth 인가 응답의 발급자 검증과 리다이렉트 처리 취약점으로 **`GHSA-6qxp-vccf-f47h`**(1.31.0 / 2.2.0 패치)가 공개되었습니다. [MCP 스펙 필수 요건 체크리스트](/posts/mcp-spec-mandatory-requirements-checklist/)와 [Stateless MCP(2026-07-28) 프로토콜 구현](/posts/stateless-mcp-2026-07-28-protocol-implementation/)에서 프로토콜 계층의 계약을 다뤘다면, 원격 프로덕션 서버에서는 그 위에 **전송 보안(`Host`/`Origin`) → 인가 탐색(RFC 9728) → 토큰 검증(OAuth 2.1·RFC 8707·9207·CIMD) → 도구별 권한(`insufficient_scope`) → 하류 자격 증명 격리**라는 다층 방어선을 세워야 합니다.

TypeScript 생태계에서는 현재 v1 모놀리식(`@modelcontextprotocol/sdk@1.32.3`)과 v2 모듈형 패키지가 공존합니다. [공식 SDK 서버·클라이언트 가이드](/posts/mcp-official-sdk-server-client-guide/) 이후 v2 모듈형 라인이 정착하면서 원격 보안 미들웨어와 `2026-07-28` 스펙 API가 v2에 집중되었기 때문에, 이번 구현은 v2 모듈형을 단일 기준으로 선택했습니다.

| 비교 항목 | v1 모놀리식 (`@modelcontextprotocol/sdk@1.32.3`) | v2 모듈형 (`server@2.6.0` · `express@2.0.3` · `node@2.1.3` · `client@2.6.0`) |
| :--- | :--- | :--- |
| 패키지 구조 | 단일 패키지 subpath import | 역할별 패키지 분리 (`server`, `client`, `express`, `node`) |
| Express 보안 미들웨어 | `StreamableHTTPServerTransport`에 수동 미들웨어 조합 | `createMcpExpressApp`, `hostHeaderValidation`, `originValidation` 기본 제공 |
| Tool별 Scope `403` 챌린지 | 핸들러나 커스텀 미들웨어에서 `WWW-Authenticate` 직접 조립 | `registerTool(..., { scopeChallenge: requireScopes(...) })` 선언 시 자동 반환 |
| `2026-07-28` 보안·관측 API | 유지보수 라인 중심 | `TRACEPARENT_META_KEY`, `validateAuthorizationResponseIssuer`, `validateClientMetadataUrl`, `expectedResource` 내장 |

원격 MCP 요청이 서버에 들어와 하류 API까지 도달하기 전에 통과해야 하는 전체 경계는 다음과 같습니다.

```mermaid
flowchart TD
    A["Client Request (POST /api/mcp)"] --> B["Host & Origin Validation (403)"]
    B --> C["Bearer Auth & RFC 8707 aud (401 + RFC 9728)"]
    C --> D["Tool Scope Check (403 insufficient_scope)"]
    D --> E["Downstream API (Server Token + traceparent)"]
```

---

## 2. RFC 9728 메타데이터 탐색과 OAuth 2.1 인가 흐름

원격 MCP 클라이언트는 사전에 인가 서버(Authorization Server)의 URL을 하드코딩하지 않습니다. 대신 MCP 서버 자체가 **OAuth 2.1 리소스 서버(Resource Server)** 역할을 맡아, 미인증 요청이 오면 `401 Unauthorized` 응답의 `WWW-Authenticate` 헤더로 **RFC 9728 Protected Resource Metadata** 위치를 알려 줍니다.

특히 실무에서 자주 막히는 지점은 MCP 엔드포인트가 루트(`/`)가 아니라 `/api/mcp`처럼 **서브경로**에 호스팅될 때입니다. RFC 9728 규칙에 따라 메타데이터 경로는 `/.well-known/oauth-protected-resource` 뒤에 리소스 경로가 붙은 `/.well-known/oauth-protected-resource/api/mcp`가 됩니다. `@modelcontextprotocol/express@2.0.3`의 `getOAuthProtectedResourceMetadataUrl(resourceServerUrl)`과 `mcpAuthMetadataRouter`를 쓰면 이 서브경로 조합을 자동으로 맞춰 줍니다.

```ts
// src/mcp-server.ts (Express 보호 MCP 서버 구성)
// 필요 패키지: @modelcontextprotocol/express@2.0.3, @modelcontextprotocol/node@2.1.3, @modelcontextprotocol/server@2.6.0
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

// RFC 9728: /.well-known/oauth-protected-resource/api/mcp 자동 서빙
app.use(
  mcpAuthMetadataRouter({
    oauthMetadata,
    resourceServerUrl,
    scopesSupported: ['mcp:tools:read', 'mcp:tools:write'],
    resourceName: 'Secure Inventory MCP Server'
  })
);

// HTTP traceparent 헤더를 요청 스코프(AsyncLocalStorage)에 바인딩
app.use('/api/mcp', (req, _res, next) => {
  httpTraceStorage.run(
    { traceparent: req.header('traceparent'), tracestate: req.header('tracestate') },
    next
  );
});

// 서명·iss·RFC 8707 aud(expectedResource) 검증
app.use(
  '/api/mcp',
  requireBearerAuth({
    verifier,
    expectedResource: resourceServerUrl, // 문자열이 아니라 반드시 URL 객체 전달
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

위 서버를 띄우고 토큰 없이 `POST /api/mcp`를 호출하면 실제로 다음 헤더와 메타데이터 응답이 돌아옵니다.

```http
HTTP/1.1 401 Unauthorized
WWW-Authenticate: Bearer error="invalid_token", error_description="Missing Authorization header", resource_metadata="http://127.0.0.1:<port>/.well-known/oauth-protected-resource/api/mcp"
Content-Type: application/json

{"error":"invalid_token","error_description":"Missing Authorization header"}
```

클라이언트가 `resource_metadata` URL로 `GET` 요청을 보내면 `200 OK`와 함께 아래 JSON을 받습니다.

```json
{
  "resource": "http://127.0.0.1:<port>/api/mcp",
  "authorization_servers": ["http://127.0.0.1:<as-port>"],
  "scopes_supported": ["mcp:tools:read", "mcp:tools:write"],
  "resource_name": "Secure Inventory MCP Server"
}
```

> **`mcpAuthMetadataRouter`의 `bearer_methods_supported` 기본 생략 주의**: `@modelcontextprotocol/express@2.0.3`의 `mcpAuthMetadataRouter`는 `resource`, `authorization_servers`, `scopes_supported`, `resource_name`만 기본 직렬화하며 `bearer_methods_supported` 필드는 생략합니다. RFC 9728에서 해당 필드는 선택 사항이지만, 특정 게이트웨이나 클라이언트가 `bearer_methods_supported: ["header"]`를 필수로 요구한다면 커스텀 라우터로 필드를 추가해야 합니다.
{: .prompt-warning }

메타데이터 탐색이 끝나면 OAuth 2.1 인가 코드 흐름이 시작됩니다. [RFC 9700과 OAuth 2.1의 PKCE S256 필수화와 Implicit·ROPC 폐기](/posts/oauth2-1-rfc9700-pkce-s256-implicit-ropc/)에서 다룬 일반 OAuth 2.1 요건에 더해, MCP `2026-07-28` 스펙은 **RFC 8707 `resource` 바인딩**, **RFC 9207 `iss` 검증**, 그리고 **CIMD(Client ID Metadata Document)**를 핵심 방어선으로 요구합니다.

특히 기존에 널리 쓰이던 DCR(Dynamic Client Registration)에서 CIMD로 무게 중심이 옮겨간 이유가 분명합니다.

| 구분 | DCR (RFC 7591) | CIMD (HTTPS URL `client_id`) |
| :--- | :--- | :--- |
| 클라이언트 등록 방식 | 인가 서버 `/register` 엔드포인트에 동적 POST 등록 | 클라이언트가 자체 도메인에 JSON 메타데이터를 호스팅하고 그 HTTPS URL을 `client_id`로 사용 |
| 상태 저장 부담 | 인가 서버 DB에 무제한 클라이언트 레코드 누적(DoS 위험) | 인가 서버가 메타데이터를 캐시·검증만 하면 되어 상태 부담 최소화 |
| 식별 신뢰 경계 | 임의 등록 요청이 많아 스팸 클라이언트 제어 어려움 | 도메인(HTTPS) 소유권 기반 식별, 비루트 경로 필수 (`validateClientMetadataUrl`) |

실제 실험에서 `@modelcontextprotocol/client@2.6.0`의 검증 함수와 Mock OAuth 2.1 인가 서버를 연동해 5가지 경계 케이스를 확인했습니다.

| 검증 시나리오 | 요청/조건 | 실제 관찰 결과 |
| :--- | :--- | :--- |
| **CIMD URL 검증** | `https://client.example.test/oauth/mcp-client.json` vs `http://...` 또는 루트 `https://client.example.test/` | `validateClientMetadataUrl`에서 HTTPS 비루트 URL만 통과, HTTP·루트 경로는 예외 발생 |
| **PKCE `S256` 불일치** | `POST /token`에 오답 `code_verifier` 전달 | `400 Bad Request` (`{"error":"invalid_grant","error_description":"PKCE S256 code_verifier mismatch"}`) |
| **RFC 9207 `iss` 변조** | 콜백에 `iss=https://evil-as.example.test` 주입 | 클라이언트의 `validateAuthorizationResponseIssuer`가 **`IssuerMismatchError`**를 던지며 즉시 차단 |
| **RFC 8707 `aud` 불일치** | 다른 리소스용 `aud`가 담긴 유효 서명 JWT로 `POST /api/mcp` 호출 | `requireBearerAuth`가 `401 Unauthorized` (`"Token was not issued for this resource"`) 반환 |
| **정상 OAuth 2.1 흐름** | CIMD + PKCE `S256` + `resource` 일치 + `iss` 일치 | Access Token 발급 및 `POST /api/mcp` `200 OK` |

구현 과정에서 두 가지 타입·클래스명 디테일을 정확히 챙겨야 합니다.
1. `@modelcontextprotocol/client@2.6.0`의 `validateAuthorizationResponseIssuer`가 `iss` 불일치 시 던지는 에러 클래스는 `AuthorizationServerMismatchError`가 아니라 **`IssuerMismatchError`** (`Issuer mismatch in authorization response (RFC 9207): expected "...", received "..."`)입니다.
2. `@modelcontextprotocol/express@2.0.3`의 `requireBearerAuth` 옵션 `expectedResource`는 문자열이 아니라 **`URL` 객체**(`new URL('/api/mcp', baseUrl)`)를 받습니다. 토큰 검증기(`OAuthTokenVerifier`)가 반환하는 `AuthInfo.resource` 역시 `new URL(rawAud)` 형태로 맞춰 두어야 리소스 바인딩 비교가 정상 작동합니다.

---

## 3. Tool별 Scope 권한 제어와 토큰 패스스루 금지 경계

유효한 토큰을 받았다고 해서 모든 도구 실행을 허용하면 최소 권한 원칙이 무너집니다. 예를 들어 재고 조회(`read_inventory`)는 `mcp:tools:read`만으로 충분하지만, 레코드 삭제(`delete_record`)는 `mcp:tools:write`를 요구해야 합니다.

권한 제어를 HTTP 미들웨어 레벨에서만 처리하면 `/api/mcp` 단일 엔드포인트로 들어오는 JSON-RPC 본문을 매번 파싱해 메서드와 도구 이름을 판별해야 합니다. 반면 v2 SDK(`@modelcontextprotocol/server@2.6.0`)에서는 도구 등록 시점에 `scopeChallenge: requireScopes('mcp:tools:write')`를 선언하는 것만으로 전송 계층이 권한 부족을 감지해 **RFC 6750 Section 3.1 Step-Up Authorization** 응답을 자동으로 내려 줍니다.

동시에 원격 MCP 서버가 지켜야 할 또 하나의 절대 규칙은 **토큰 패스스루(Token Passthrough) 금지**입니다. 클라이언트가 MCP 서버로 보낸 Bearer 토큰을 하류 REST API(GitHub, Slack, 사내 재고 API 등)에 그대로 포워딩하면, 하류 API 입장에서는 MCP 서버라는 중간 프록시가 토큰의 `aud` 경계를 깨뜨린 셈이 되며 감사 추적과 권한 격리가 무너집니다.

```ts
// src/mcp-server.ts (Tool별 Scope 강제 + 토큰 패스스루 금지 + W3C traceparent 전파)
import * as z from 'zod/v4';
import { McpServer, requireScopes } from '@modelcontextprotocol/server';
import { resolveTraceContext } from './trace.js';

server.registerTool(
  'delete_record',
  {
    title: 'Delete Record',
    description: 'Delete a record in the downstream API (requires mcp:tools:write)',
    inputSchema: z.object({ recordId: z.string().min(1) }),
    // mcp:tools:write 부재 시 전송 계층이 자동으로 403 + WWW-Authenticate insufficient_scope 반환
    scopeChallenge: requireScopes('mcp:tools:write')
  },
  async ({ recordId }, ctx) => {
    const trace = resolveTraceContext(ctx.mcpReq._meta as Record<string, unknown> | undefined);

    // 토큰 패스스루 금지: 클라이언트 토큰 대신 서버 전용 자격 증명 사용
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

실험에서 `mcp:tools:read`만 가진 토큰으로 `delete_record`를 호출했을 때 반환된 실제 HTTP 응답은 다음과 같습니다.

```http
HTTP/1.1 403 Forbidden
WWW-Authenticate: Bearer error="insufficient_scope", error_description="Insufficient scope", scope="mcp:tools:write", resource_metadata="http://127.0.0.1:<port>/.well-known/oauth-protected-resource/api/mcp"
Content-Type: application/json

{"error":"insufficient_scope","error_description":"Insufficient scope"}
```

클라이언트는 이 `403` 응답의 `scope="mcp:tools:write"`를 읽고 사용자에게 추가 권한 동의(Step-Up)를 요청해 새 토큰을 발급받은 뒤 재시도할 수 있습니다. 이어서 토큰 패스스루 방지 경계도 두 방향에서 검증했습니다.

1. **인바운드 차단**: 하류 API용 `aud`(`https://downstream.example.test/v1`)로 서명된 외부 토큰을 MCP 서버로 보내면 `requireBearerAuth`가 `401` (`"Token was not issued for this resource"`)로 즉시 거부합니다.
2. **아웃바운드 격리**: 정상 MCP 토큰으로 `read_inventory`나 `delete_record`를 호출할 때 Mock 하류 API가 실제로 수신한 `Authorization` 헤더는 `Bearer svc_downstrea***`로, 클라이언트 원본 토큰과 완전히 분리(`authMatchesClientToken: false`)됨을 확인했습니다.

하류 API가 단순 서비스 계정이 아니라 최종 사용자 권한 위임까지 요구한다면, 클라이언트 토큰을 그대로 넘기는 대신 **RFC 8693 OAuth 2.0 Token Exchange**로 하류 API 전용 `aud`와 축소된 Scope를 가진 별도 토큰을 교환해 호출해야 합니다.

---

## 4. Host·Origin 헤더 검증으로 DNS Rebinding 차단하기

"어차피 개발용이라 `127.0.0.1`에만 바인딩했으니 안전하다"는 가정은 브라우저 환경에서 통하지 않습니다. 사용자가 공격자 페이지(`https://attacker.example.test`)를 방문했을 때, 공격자의 DNS 서버가 짧은 TTL로 도메인의 A 레코드를 `127.0.0.1`로 바꿔치기(DNS Rebinding)하면 브라우저는 동일 출처 정책(SOP)을 통과한 채 로컬 MCP 서버로 HTTP 요청을 보낼 수 있습니다. 바로 이 지점이 `CVE-2025-66414`의 핵심 원인이었습니다.

방어 원리는 두 개의 헤더를 화이트리스트로 모두 검증하는 것입니다.
- **`Host` 헤더 검증**: DNS Rebinding 요청은 `127.0.0.1`로 접속하더라도 브라우저가 `Host: attacker.example.test`를 실어 보냅니다. 허용된 호스트 목록(`allowedHosts`)과 일치하지 않으면 즉시 차단합니다.
- **`Origin` 헤더 검증**: 브라우저의 교차 출처 요청에는 `Origin` 헤더가 자동 부착됩니다. `Origin`이 존재하는 경우 허용된 출처(`allowedOrigins`)가 아니면 차단하고, CLI나 서버 간 호출처럼 `Origin` 헤더 자체가 없는 비브라우저 클라이언트는 통과시킵니다.

`@modelcontextprotocol/express@2.0.3`의 `createMcpExpressApp({ host, allowedHosts, allowedOrigins })`는 `hostHeaderValidation`과 `originValidation` 미들웨어를 MCP 핸들러 앞단에 자동 장착합니다. 이때 `allowedOrigins`는 스킴·포트를 포함한 전체 URL이 아니라 호스트명(`localhost`, `127.0.0.1` 등) 기준으로 매칭됩니다. 4가지 케이스를 로컬 서버로 실측한 결과는 아래와 같습니다.

| 테스트 케이스 | 전송 헤더 | HTTP 상태 | 응답 본문 / 결과 |
| :--- | :--- | :---: | :--- |
| **비브라우저 정상 호출** | 유효 `Host: 127.0.0.1:<port>`, `Origin` 없음 | `200` | 정상 통과 (MCP 도구 실행) |
| **DNS Rebinding 시도** | `Host: attacker.example.test` | `403` | `{"jsonrpc":"2.0","error":{"code":-32000,"message":"Invalid Host: attacker.example.test"},"id":null}` |
| **비허용 교차 출처** | `Origin: https://evil.example.test` | `403` | `{"jsonrpc":"2.0","error":{"code":-32000,"message":"Invalid Origin: evil.example.test"},"id":null}` |
| **허용된 로컬 UI 출처** | `Origin: http://localhost:6274` | `200` | 정상 통과 (MCP Inspector 등 허용 출처) |

로컬 개발 중 `curl`로 차단 동작을 바로 확인하려면 다음과 같이 위조 헤더를 주입해 볼 수 있습니다.

```bash
# 위조 Host 헤더 → 403 Forbidden (Invalid Host)
curl -i -X POST http://127.0.0.1:3000/api/mcp \
  -H "Host: attacker.example.test" \
  -H "Content-Type: application/json" \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}'

# 비허용 Origin 헤더 → 403 Forbidden (Invalid Origin)
curl -i -X POST http://127.0.0.1:3000/api/mcp \
  -H "Origin: https://evil.example.test" \
  -H "Content-Type: application/json" \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}'
```

> Nginx나 ALB 같은 리버스 프록시 뒤에 원격 MCP 서버를 배치할 때는 `Host` 헤더를 내부 컨테이너 이름(`mcp:3000`)으로 덮어쓰지 말고 `proxy_set_header Host $host;`로 원본 도메인을 전달한 뒤, `allowedHosts`에 프로덕션 도메인 화이트리스트를 명시해야 정상 트래픽이 `403`으로 막히지 않습니다.
{: .prompt-warning }

---

## 5. W3C traceparent와 MCP Inspector로 요청 흐름 디버깅하기

에이전트 → MCP 클라이언트 → 원격 MCP 서버 → 하류 REST API로 이어지는 다단계 호출에서 권한 오류나 지연이 발생하면, 요청 단위의 분산 추적 ID 없이는 원인을 찾기 어렵습니다. MCP `2026-07-28` 스펙(`SEP-414`)은 JSON-RPC 요청의 `params._meta`에 W3C Trace Context(`traceparent`, `tracestate`, `baggage`)를 표준 키로 실어 보내는 규격을 도입했습니다.

구현할 때 한 가지 중요한 SDK 내부 동작을 확인했습니다. `@modelcontextprotocol/server@2.6.0`의 도구 핸들러 컨텍스트 `ctx.http`는 인증 결과인 `authInfo`만 노출하고 원시 Express `req.headers`를 직접 넘기지 않습니다. 따라서 JSON-RPC `params._meta.traceparent`(`TRACEPARENT_META_KEY`)를 1순위로 읽되, `_meta`를 보내지 않는 구형 클라이언트의 **HTTP `traceparent` 헤더 폴백**까지 지원하려면 Node.js 표준 `AsyncLocalStorage`로 Express 미들웨어에서 요청 스코프에 헤더를 바인딩해 두어야 합니다.

```ts
// src/trace.ts (SEP-414 _meta.traceparent 우선 + AsyncLocalStorage HTTP 폴백)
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

이 구조에서는 `_meta.traceparent`와 HTTP `traceparent` 어느 쪽으로 `00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01`이 들어오든 동일한 32자리 `trace-id`(`4bf92f3577b34da6a3ce929d0e0e4736`)를 유지하고, 서버에서 새 16자리 자식 `span-id`를 발급해 구조화 로그와 하류 API 요청 헤더에 그대로 전파합니다.

대화형 브라우저 없이 터미널에서 이 흐름을 바로 디버깅할 때는 **`@modelcontextprotocol/inspector@2.20.0 --cli`** 모드가 유용합니다. Bearer 토큰과 `--tool-metadata traceparent=...`를 함께 넘겨 실행한 실제 명령과 출력은 다음과 같습니다.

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

응답 본문의 `source: "mcp_meta"`, 동일한 `traceId`, 새로 생성된 `spanId`(`259768e60ed8876c`)가 일치하며, Mock 하류 API에도 동일한 `childTraceparent` 헤더가 전달되었음을 확인했습니다.

---

## 6. CI 파이프라인용 MCP 보안·계약 통합 테스트 자동화

MCP 서버의 OAuth 2.1 인가와 보안 경계는 PR마다 자동으로 검증해야 회귀를 막을 수 있습니다. 다만 MCP Inspector GUI를 그대로 쓰거나 고정 포트(`6276`)에 의존하면 CI 병렬 잡에서 포트 충돌이 나고, 대화형 OAuth 브라우저 로그인 창이 뜨며 잡이 멈출 수 있습니다. 따라서 역할을 3개 계층으로 분리해 조합하는 구성이 가장 안정적입니다.

| 테스트 계층 | 도구 / 전송 | 검증 대상 | 실행 속도·격리 특성 |
| :--- | :--- | :--- | :--- |
| **1. 단위·계약 테스트** | `InMemoryTransport.createLinkedPair()` | 도구 스키마, 핸들러 비즈니스 로직, `_meta.traceparent` 전파 | 포트 오픈 없음, 밀리초 단위 실행 |
| **2. 보안 경계 통합 테스트** | `node --import tsx --test` + `port: 0` Express + Mock AS/Downstream | RFC 9728, PKCE `S256`, `aud`/`iss`/CIMD, Tool Scope `403`, `Host`/`Origin` `403`, 토큰 패스스루 차단 | 임시 포트(`0`) 바인딩으로 병렬 충돌 없음, 외부 SaaS 불필요 |
| **3. 프로토콜 CLI 스모크** | `@modelcontextprotocol/inspector --cli` | 실제 외부 CLI 클라이언트 호환성, `--header`, `--stored-auth-only` 비대화형 실패 코드 | 실제 배포 직전 또는 CI 마지막 단계 스모크 검증 |

1계층의 `InMemoryTransport.createLinkedPair()`를 사용하면 소켓을 전혀 열지 않고도 `Client`와 `McpServer`를 메모리 파이프로 연결해 도구 계약과 `_meta.traceparent`를 검증할 수 있습니다.

```ts
// test/security.test.ts (InMemoryTransport 단위·계약 테스트 발췌)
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

2계층 통합 테스트까지 포함해 7개 시나리오 전체를 `node --import tsx --test`로 실행한 결과, 외부 네트워크 호출 없이 **약 363ms 만에 7/7 통과**했습니다.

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

3계층에서 CI 환경에 `@modelcontextprotocol/inspector@2.20.0 --cli`를 붙일 때는 두 가지 실무 주의점을 기억해야 합니다.
- **`--stored-auth-only` 플래그와 종료 코드 `3`**: CI에서 미인증 상태를 검증하거나 저장된 토큰이 만료됐을 때 브라우저 OAuth 창이나 로컬 콜백 포트(`6276`)가 열려 잡이 행(hang)에 걸리지 않도록 `--stored-auth-only`를 붙입니다. 실측 결과 미인증 엔드포인트에 `--stored-auth-only`로 요청하면 브라우저를 띄우지 않고 즉시 **`exit code 3`**과 `{"error":{"code":"auth_required","message":"Error POSTing to endpoint: ..."}}`를 반환합니다.
- **Node.js `EBADENGINE` 경고**: `@modelcontextprotocol/inspector@2.20.0`의 `package.json`은 `engines.node`로 `^22.23.4 || ^24.22.1 || >=26.12.1`을 선언합니다. Node `v22.23.3`에서 `npx`로 첫 실행하면 `npm warn EBADENGINE`이 출력되지만 실제 `tools/list`, `tools/call`, `--stored-auth-only` 명령은 정상 동작합니다. 다만 CI 로그를 깔끔하게 유지하고 미래 패치 호환성을 확보하려면 CI 러너를 Node `22.23.4+` 또는 `24.x` LTS로 맞추는 편이 안전합니다.

```yaml
# .github/workflows/mcp-security-ci.yml (최소 발췌)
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

## 7. 운영 함정과 배포 전 보안 체크리스트

원격 MCP 서버라고 해서 모든 환경에 OAuth 2.1 풀 스택(RFC 9728 + CIMD + 외부 IdP)을 무조건 도입할 필요는 없습니다. **언제 OAuth 2.1 풀 스택을 쓰지 말아야 하는가**를 먼저 구분하는 편이 운영 비용을 줄입니다. 내부 VPC 안에서 단일 백엔드 서비스가 사내 MCP 서버를 호출하는 서버-대-서버(M2M) 구조라면, 브라우저 리다이렉트 기반 OAuth 2.1 인가 코드 흐름 대신 **사내 API 게이트웨이 + mTLS** 또는 **Client Credentials + 단명 JWT**가 훨씬 단순하고 안전합니다. OAuth 2.1 + RFC 9728 + CIMD는 데스크톱·웹·외부 AI 에이전트처럼 다양한 최종 사용자 클라이언트가 동적으로 접속해 사용자별 위임 권한을 행사해야 할 때 진가를 발휘합니다. (외부 사용자 과금·미터링 계층까지 함께 설계해야 한다면 [유료 MCP 서버 수익화 아키텍처](/posts/paid-mcp-server-monetization-architecture/)의 탐색/실행 분리 구조를 함께 참고할 수 있습니다.)

프로덕션 배포 전 자주 발생하는 운영 함정은 세 가지입니다.

> 1. **`tools/list` 노출 범위**: `registerTool`의 `scopeChallenge`는 도구 **실행(`tools/call`) 시점**에 `403 insufficient_scope`를 반환합니다. `mcp:tools:read` 사용자에게 `delete_record` 도구의 존재 자체를 숨겨야 하는 보안 정책이라면 목록 응답 필터링을 별도로 구현해야 합니다.
> 2. **구조화 로그 내 토큰·민감정보 유출**: `traceparent`와 `authInfo.extra.sub`·`scopes`는 로그에 남겨도 되지만, `Authorization` 원문 헤더나 `authInfo.token`, 하류 서비스 토큰은 로그 직렬화 전에 반드시 마스킹해야 합니다.
> 3. **서브경로 메타데이터와 리버스 프록시 불일치**: 외부 URL은 `https://api.example.com/api/mcp`인데 내부 앱이 `/mcp`로만 마운트되어 있으면 `mcpAuthMetadataRouter`가 생성하는 `resource`와 `/.well-known/oauth-protected-resource/...` 경로가 어긋납니다. 외부 공개 Canonical URL을 기준으로 `resourceServerUrl`을 고정하세요.
{: .prompt-warning }

마지막으로 원격 MCP 서버를 프로덕션에 올리기 전 확인할 5가지 체크리스트입니다.

- [ ] 미인증 요청 시 `401 Unauthorized`와 함께 서브경로까지 정확히 일치하는 `WWW-Authenticate: Bearer ... resource_metadata="..."` 헤더를 반환하는가?
- [ ] `requireBearerAuth`에 `expectedResource: new URL(...)`을 전달해 다른 리소스용 `aud` 토큰을 `401`로 차단하는가?
- [ ] 읽기/쓰기 도구에 `scopeChallenge: requireScopes(...)`를 분리 적용하고, 권한 부족 시 `403 insufficient_scope`가 반환되는가?
- [ ] `allowedHosts`와 `allowedOrigins`를 프로덕션 도메인 화이트리스트로 제한하고, 하류 API 호출 시 클라이언트 토큰을 패스스루하지 않는가?
- [ ] PR CI에서 `InMemoryTransport` 계약 테스트와 `port: 0` 보안 경계 통합 테스트(및 필요 시 `--stored-auth-only` 스모크)가 자동 실행되는가?

### 참고 자료

{% linkpreview "https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization" %}

{% linkpreview "https://github.com/modelcontextprotocol/typescript-sdk" %}

{% linkpreview "https://github.com/modelcontextprotocol/inspector" %}
