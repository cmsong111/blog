---
title: "TypeScript로 Stateless MCP 2026-07-28 프로토콜 구현 및 검증"
description: "Node.js와 TypeScript로 MCP 2026-07-28 Stateless 서버를 구현하고, 헤더 검증(-32020), 멀티 인스턴스 HMAC MRTR, 캐시 힌트, subscriptions/listen SSE 스트림을 검증합니다."
date: 2026-12-21 18:00:00 +0900
tags: [mcp, typescript, sse, caching, testing]
alt_url: /en/posts/stateless-mcp-2026-07-28-protocol-implementation/
mermaid: true
---

> MCP `2026-07-28`("Modern") 스펙은 `initialize` 핸드셰이크와 `Mcp-Session-Id`를 제거하고, 요청당 자가 서술형 `_meta`, 헤더-본문 교차 검증(`-32020`), HMAC 봉인 기반 MRTR(`requestState`), `ttlMs`/`cacheScope` 캐싱, `POST` 기반 `subscriptions/listen` 스트림으로 서버를 완전히 Stateless하게 재편합니다. 이 글에서는 Node.js `v22.23.3`과 TypeScript로 `@modelcontextprotocol/server@2.6.0`의 실제 지원 경계를 확인하고, 메모리를 공유하지 않는 2개 인스턴스(`instance-A`, `instance-B`) 환경에서 6가지 핵심 규격을 HTTP/JSON-RPC 와이어 레벨까지 직접 구현하고 검증한 결과를 정리합니다.

> 본문의 모든 코드와 실행 로그는 로컬 루프백(`127.0.0.1`), Node.js `v22.23.3`, npm `10.9.9`, `@modelcontextprotocol/core@2.6.0`, `@modelcontextprotocol/server@2.6.0` 환경에서 2개의 독립 HTTP 인스턴스(포트 `18781`, `18782`)를 기동해 실측한 결과입니다. OAuth 2.1 인증 서버나 외부 LLM API 호출은 제외하고 전송·검증 계층을 결정론적으로 검증했습니다.
{: .prompt-info }

MCP `2026-07-28`의 아키텍처 전환 배경과 개념은 [MCP 2026-07-28 Stateless Modern 아키텍처 정리](/posts/mcp-2026-07-28-stateless-modern-architecture/)에서, 스펙 필수 준수 사항은 [MCP 스펙 필수 요구사항 체크리스트](/posts/mcp-spec-mandatory-requirements-checklist/)에서 다루었습니다. 이번 글은 개념 설명에서 한 걸음 더 들어가, 실제 HTTP 요청과 JSON-RPC 페이로드가 오가는 와이어 레벨에서 무엇이 통과하고 무엇이 거부되는지 코드와 `curl` 출력으로 확인합니다.

---

## 1. @modelcontextprotocol/sdk v1과 v2 분할 패키지 지원 경계

기존 Node.js/TypeScript 환경에서 `@modelcontextprotocol/sdk`를 사용하던 개발자가 `2026-07-28` 기능을 찾으면 첫 단계에서 혼란을 겪기 쉽습니다. `2026-12-20` 기준 npm 레지스트리에서 조회한 최신 패키지 버전은 다음과 같이 v1 유지보수 라인과 v2 분할 패키지로 나뉘어 있습니다.

| 패키지명 | 실측 버전 (`2026-12-20`) | 역할 및 `2026-07-28` 지원 성격 |
| :--- | :--- | :--- |
| `@modelcontextprotocol/sdk` | `1.32.3` | 구 모놀리식 1.x 유지보수 라인(2025-era Legacy 중심) |
| `@modelcontextprotocol/core` | `2.6.0` | 공식 스펙 Zod 스키마(`zod@^4.2.0`) 173개 export |
| `@modelcontextprotocol/server` | `2.6.0` | 서버 런타임·핸들러·코덱 등 92개 심볼 export |
| `@modelcontextprotocol/node` | `2.1.3` | Web Standard `Request`/`Response` ↔ Node.js `http` 브리지(`toNodeHandler`) |

패키지를 설치한 뒤 런타임 export와 `.d.mts`/`.mjs` 번들을 직접 검사해 보면, 문서만 읽었을 때는 놓치기 쉬운 중요한 경계가 드러납니다.

1. **`@modelcontextprotocol/core@2.6.0` (173개 export)**: `DiscoverRequestSchema`, `DiscoverResultSchema`, `SubscriptionsListenRequestSchema`, `SubscriptionsAcknowledgedNotificationSchema`, `SubscriptionFilterSchema` 등 `2026-07-28` 도메인 Zod 스키마를 공개 export로 제공합니다.
2. **`@modelcontextprotocol/server@2.6.0` (92개 export)**: `createMcpHandler`, `PerRequestHTTPServerTransport`, `createRequestStateCodec`, `inputRequired`, `inputResponse`, `isInputRequiredResult`, `UnsupportedProtocolVersionError`, `ProtocolErrorCode`, `PROTOCOL_VERSION_META_KEY`, `SERVER_INFO_META_KEY`, `SUBSCRIPTION_ID_META_KEY`, `InMemoryServerEventBus`를 export합니다.
3. **루트 상수와 에러 코드의 실제 경계**: `@modelcontextprotocol/server@2.6.0`의 루트 상수 `LATEST_PROTOCOL_VERSION`은 여전히 `'2025-11-25'`이고, `SUPPORTED_PROTOCOL_VERSIONS` 역시 `['2025-11-25', '2025-06-18', '2025-03-26', '2024-11-05', '2024-10-07']`로 유지됩니다. `2026-07-28`은 내부 상수 `FIRST_MODERN_PROTOCOL_VERSION = "2026-07-28"`과 `createMcpHandler` / `PerRequestHTTPServerTransport`의 modern 경로로 구현되어 있습니다.
4. **`-32020`과 `requestState` 코덱**: `ProtocolErrorCode` enum에는 `-32022 (UnsupportedProtocolVersion)`가 공개되어 있지만, `-32020 (HeaderMismatch)`는 공개 enum에 노출되지 않고 내부 `validateStandardRequestHeaders` 경로에서만 반환됩니다. 또한 `createRequestStateCodec`은 Web Crypto API(`globalThis.crypto.subtle`) 기반 HMAC-SHA256으로 동작하며 최소 32바이트 키와 기본 `ttlSeconds: 600`을 요구합니다.

실무에서 프로덕션 서버를 띄울 때와 프로토콜 와이어 동작을 학습·검증할 때는 구현 전략을 구분해야 합니다. 공식 SDK v2로 빠르게 서버·클라이언트를 조립하는 방법은 [공식 MCP SDK 서버·클라이언트 구현 가이드](/posts/mcp-official-sdk-server-client-guide/)에서 다루며, 두 접근 방식의 선택 기준은 아래와 같습니다.

| 기준 | `@modelcontextprotocol/server@2.6.0` (`createMcpHandler`) | 직접 구현 (`node:http` + `node:crypto` + `core@2.6.0` 스키마) |
| :--- | :--- | :--- |
| **적합한 상황** | 프로덕션 MCP 서버 빠른 구축, 레거시/모던 공존 운영 | 와이어 프로토콜 검증, 게이트웨이 정책 테스트, 경계 실패 재현 |
| **Node.js HTTP 연동** | `@modelcontextprotocol/node@2.1.3`의 `toNodeHandler` 브리지 필요 | 표준 `node:http` 서버에 바로 바인딩(추가 브리지 불필요) |
| **레거시 차단 방식** | `legacy: 'reject'` 옵션 설정 | `GET /mcp` 405, 미지원 버전 `-32022`를 명시적으로 제어 |
| **실패 케이스 투명성** | 내부 검증기(`validateStandardRequestHeaders`)가 추상화됨 | 헤더·버전·토큰 변조·SSE 프레임 순서를 줄 단위로 관찰 가능 |

**언제 직접 HTTP 핸들러를 작성하지 말아야 하는가**: 프로덕션 환경에서 도구를 수십 개 이상 운영하거나, JSON-RPC 배치 처리·프로그레스 알림·표준 에러 매핑을 팀 전체가 유지보수해야 한다면 직접 HTTP 핸들러를 짜는 것은 비효율적입니다. 스펙 마이너 개정이 나올 때마다 파서와 헤더 규칙을 수동으로 따라가야 하기 때문입니다. 프로덕션 서비스에는 `@modelcontextprotocol/server@2.6.0`의 `createMcpHandler`와 `@modelcontextprotocol/node@2.1.3`의 `toNodeHandler` 조합을 기본으로 두고, 이 글의 직접 구현 코드는 **게이트웨이·리버스 프록시 연동 테스트나 프로토콜 계약 검증용 레퍼런스**로 활용하는 편이 안전합니다.

---

## 2. server/discover와 _meta 자가 서술, -32022 버전 협상

Stateless MCP `2026-07-28`에서 가장 큰 변화는 연결 상태를 유지하던 `initialize` 핸드셰이크와 `Mcp-Session-Id` 헤더가 사라진 점입니다. 대신 클라이언트는 매 요청의 `params._meta["io.modelcontextprotocol/protocolVersion"]`과 `MCP-Protocol-Version` 헤더로 자신이 사용하는 스펙 버전을 스스로 선언합니다.

서버는 모든 `POST /mcp` 요청의 진입부에서 먼저 프로토콜 버전을 검증합니다. 지원하지 않는 버전이 들어오면 JSON-RPC `-32022 (UnsupportedProtocolVersionError)`와 함께 서버가 지원하는 버전 목록(`data.supported`)을 내려줍니다.

```typescript
// src/stateless-mcp-server.ts (핵심 발췌 — 버전 협상 및 server/discover)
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

버전 검증을 통과한 `server/discover` 요청에는 `supportedVersions`, `capabilities`, `_meta["io.modelcontextprotocol/serverInfo"]`를 채워 응답합니다. 응답 전 공식 `@modelcontextprotocol/core@2.6.0`의 `DiscoverResultSchema.parse()`를 통과시켜 도메인 페이로드가 스펙 스키마와 어긋나지 않도록 보증합니다.

```typescript
// src/stateless-mcp-server.ts (server/discover 분기)
case 'server/discover': {
  stats.discoverCalls += 1;
  const discoverPayload = {
    supportedVersions: [...SUPPORTED_MODERN_VERSIONS],
    capabilities,
    _meta: { [SERVER_INFO_META_KEY]: serverInfo }
  };
  // 공식 @modelcontextprotocol/core@2.6.0 스키마로 도메인 페이로드 검증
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

실제 로컬 인스턴스(`127.0.0.1:18781`)에 `server/discover`를 호출하고, 미지원 버전(`2024-11-05`)을 전송해 본 `curl` 결과는 다음과 같습니다.

```bash
# 1) 정상 server/discover 호출 (세션 헤더 없음)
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

응답 헤더에 `Mcp-Session-Id`가 전혀 없고, 본문에 `resultType: "complete"`, `ttlMs: 60000`, `cacheScope: "public"`이 함께 반환됩니다. 또한 `server/discover`를 한 번도 호출하지 않은(`discoverCalls === 0`) 별도 인스턴스 B에 곧바로 `tools/call (echo_status)`을 보내도 `HTTP 200`으로 즉시 성공합니다. 즉 `server/discover`는 필수 선행 핸드셰이크가 아니라 선택적 메타데이터 조회입니다.

반대로 구 버전(`2024-11-05`)을 보내면 서버는 즉시 `HTTP 400`과 `-32022`를 반환합니다.

```bash
# 2) 미지원 프로토콜 버전 전송 -> HTTP 400 + JSON-RPC -32022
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

## 3. 게이트웨이 친화 헤더 검증과 -32020 HeaderMismatch 차단

JSON-RPC over HTTP는 모든 요청이 동일한 `POST /mcp` 엔드포인트로 들어오기 때문에, 리버스 프록시나 API 게이트웨이(NGINX, Envoy, Kong 등)가 본문을 파싱하지 않고서는 어떤 도구가 호출되는지 라우팅·인가·속도 제한을 걸기 어렵습니다. MCP `2026-07-28`(SEP-2243)은 이를 해결하기 위해 표준 요청 헤더를 의무화하고, 서버가 헤더와 JSON-RPC 본문의 일치를 교차 검증하도록 규정합니다.

| HTTP 요청 헤더 | 적용 대상 메서드 | 본문 대조 대상 | 위반 시 응답 |
| :--- | :--- | :--- | :--- |
| `MCP-Protocol-Version` | 모든 요청 | `params._meta["io.modelcontextprotocol/protocolVersion"]` | `HTTP 400` + `-32020` |
| `Mcp-Method` | 모든 요청 | `body.method` | `HTTP 400` + `-32020` |
| `Mcp-Name` | `tools/call`, `prompts/get` | `params.name` | `HTTP 400` + `-32020` |
| `Mcp-Name` | `resources/read` | `params.uri` | `HTTP 400` + `-32020` |

만약 서버가 이 교차 검증을 생략하면 공격자가 게이트웨이에는 `Mcp-Name: echo_status`처럼 안전한 헤더를 보내 인가를 통과한 뒤, 실제 JSON-RPC 본문에는 `params.name: "deploy_service"`를 실어 보내는 **헤더-본문 스머글링(header-body smuggling)**이 성립합니다. 따라서 서버는 헤더 누락과 불일치를 모두 `HTTP 400` + `-32020 (HeaderMismatch)`로 차단해야 합니다.

```typescript
// src/stateless-mcp-server.ts (핵심 발췌 — -32020 헤더 교차 검증)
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

실제로 `Mcp-Name` 헤더를 `other_tool`로 위조하고 본문에는 `deploy_service`를 넣어 전송하면 서버가 즉시 `-32020`으로 차단합니다.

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

`Mcp-Method` 누락, `Mcp-Method` 본문 불일치(`tools/list` vs `tools/call`), `Mcp-Name` 누락까지 총 4가지 실패 케이스 모두 동일하게 `HTTP 400` + `-32020`을 반환하는 것을 자동화 테스트로 확인했습니다.

---

## 4. 멀티 인스턴스 MRTR과 HMAC-SHA256 requestState 봉인

세션이 사라졌을 때 가장 까다로운 문제는 "도구 실행 도중에 사용자 승인(Elicitation)이나 추가 입력이 필요한 경우"입니다. 기존 Stateful MCP에서는 서버가 HTTP 스트림을 붙잡고 클라이언트로 역방향 요청을 보냈지만, 오토스케일링이나 서버리스 환경에서는 이 방식이 연결 고정(sticky session)과 타임아웃 문제를 일으킵니다.

MCP `2026-07-28`의 MRTR(Multi-Round Trip Requests, SEP-2322)은 이를 두 번의 독립적인 HTTP 요청으로 쪼갭니다. 1차 요청을 받은 `instance-A`는 실행에 필요한 중간 컨텍스트를 HMAC-SHA256으로 서명한 불투명 토큰 `requestState`에 담아 `resultType: "input_required"`로 즉시 응답하고 연결을 닫습니다. 이후 클라이언트가 사용자 승인을 받아 `requestState`와 `inputResponses`를 실어 재요청하면, 로드밸런서가 메모리를 전혀 공유하지 않는 `instance-B`로 라우팅하더라도 동일한 공유 시크릿(`REQUEST_STATE_SECRET`)으로 서명을 검증해 작업을 완료합니다.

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

`requestState` 봉인과 검증에는 `node:crypto`의 HMAC-SHA256과 타이밍 공격을 막는 `crypto.timingSafeEqual`을 사용합니다.

```typescript
// src/request-state.ts (핵심 발췌 — HMAC-SHA256 봉인 및 검증)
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

`deploy_service` 도구 핸들러는 `params.requestState`가 없으면 Round 1(`resultType: "input_required"`)을 반환하고, `params.requestState`가 들어오면 Round 2에서 서명과 만료 시각을 검증한 뒤 배포를 완료합니다. 여기서 Round 1 응답에는 `ttlMs`와 `cacheScope`를 넣지 않습니다.

```bash
# Round 1: Instance A (:18781) -> input_required + requestState 발급
R1_BODY=$(curl -sS -X POST http://127.0.0.1:18781/mcp \
  -H 'Content-Type: application/json' \
  -H 'MCP-Protocol-Version: 2026-07-28' \
  -H 'Mcp-Method: tools/call' \
  -H 'Mcp-Name: deploy_service' \
  -d '{"jsonrpc":"2.0","id":"curl-mrtr-1","method":"tools/call","params":{"name":"deploy_service","arguments":{"service":"payment-api","targetEnv":"production"},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}')

REQ_STATE=$(node -e "console.log(JSON.parse(process.argv[1]).result.requestState);" "$R1_BODY")

# Round 2: 메모리 미공유 Instance B (:18782)로 재시도 -> complete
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

토큰의 첫 글자만 1바이트 변조해 `instance-B`로 다시 보내면 서명 검증이 즉시 실패합니다. 다른 시크릿으로 서명한 토큰과 만료된 토큰(`ttlMs < 0`) 역시 동일한 경로에서 차단됩니다.

```http
HTTP/1.1 400 Bad Request
Content-Type: application/json; charset=utf-8

{"jsonrpc":"2.0","id":"curl-mrtr-tamper","error":{"code":-32602,"message":"Invalid requestState: invalid_signature","data":{"reason":"invalid_signature","rejectedBy":"instance-B"}}}
```

> HMAC-SHA256은 토큰의 **무결성(변조 방지)**을 보장하지만 페이로드 자체는 Base64URL 인코딩이므로 클라이언트가 디코딩해 읽을 수 있습니다. `requestState` 안에 내부 DB 키나 민감한 비즈니스 파라미터를 넣어야 한다면 HMAC 대신 **AES-256-GCM(AEAD)** 같은 인증 암호화를 적용해 기밀성까지 함께 보호해야 합니다. 원격 MCP 서버의 OAuth 2.1 토큰 검증과 보안 테스트 설계는 [원격 MCP 서버 OAuth 2.1 보안 테스트 가이드](/posts/remote-mcp-oauth-2-1-security-testing/)에서 이어서 다룹니다.
{: .prompt-warning }

---

## 5. ttlMs와 cacheScope 기반 응답 캐싱 제어

Stateless 환경에서는 매 요청이 독립적이므로 클라이언트가 `tools/list`나 정적 `resources/read`를 매번 서버에 다시 묻는 오버헤드가 커질 수 있습니다. MCP `2026-07-28`(SEP-2549)은 `CacheableResult`의 `"complete"` 응답에 `ttlMs`(밀리초 단위 유효 시간, 0 이상)와 `cacheScope`(`"public"` 또는 `"private"`)를 실어 보내 클라이언트가 안전하게 응답을 재사용하도록 설계했습니다.

- **`cacheScope: "public"`**: 모든 호출자가 동일한 결과를 받는 메타데이터(`server/discover`, `tools/list` 등)에 사용합니다. 다른 사용자 컨텍스트에서도 캐시 히트가 허용됩니다.
- **`cacheScope: "private"`**: 호출자 권한이나 테넌트별로 응답이 달라지는 `resources/read` 등에 사용합니다. 캐시 키에 호출자 식별자를 포함해 교차 노출을 막아야 합니다.
- **`ttlMs: 0` 및 `resultType: "input_required"`**: 실시간 리소스(`ttlMs: 0`)와 중간 입력 대기 응답(`input_required`, 캐시 필드 부재)은 캐시에 저장하지 않습니다.

클라이언트 측 캐시 로직은 `resultType === 'complete'`와 `ttlMs > 0` 조건을 모두 만족할 때만 캐시에 기록합니다.

```typescript
// src/caching-client.ts (핵심 발췌 — ttlMs / cacheScope 캐시 저장 및 조회)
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

// ... fetch POST /mcp 실행 후 ...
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

결정론적 가상 시계(`now`)를 주입해 캐시 히트·스코프 격리·만료 경계를 검증한 서버 호출 카운터 실측 결과는 아래와 같습니다.

| 시나리오 | 호출자 / 경과 시각 | 응답 `ttlMs` / `cacheScope` | 캐시 결과 | 서버 누적 호출 수 |
| :--- | :--- | :--- | :--- | :--- |
| `tools/list` 1차 호출 | `user-1` / `t=0ms` | `30000` / `public` | Miss | `toolsListCalls = 1` |
| `tools/list` 2차 호출 | `user-2` / `t=10000ms` | `30000` / `public` | **Hit (타 사용자 공유)** | `toolsListCalls = 1` |
| `resources/read` (`config://app/prod`) 1차 | `user-1` / `t=0ms` | `5000` / `private` | Miss | `resourcesReadCalls = 1` |
| `resources/read` (`config://app/prod`) 2차 | `user-1` / `t=2000ms` | `5000` / `private` | **Hit (동일 사용자)** | `resourcesReadCalls = 1` |
| `resources/read` (`config://app/prod`) 3차 | `user-2` / `t=2000ms` | `5000` / `private` | **Miss (스코프 격리)** | `resourcesReadCalls = 2` |
| `resources/read` (`config://app/prod`) 4차 | `user-1` / `t=6000ms` | `5000` / `private` | **Miss (TTL 만료)** | `resourcesReadCalls = 3` |
| `resources/read` (`config://app/realtime`) ×2 | `user-1` / `t=6000ms` | `0` / `private` | **매회 Miss** | `resourcesReadCalls = 5` |
| `tools/call` (`deploy_service`, Round 1) ×2 | `user-1` / `t=6000ms` | `undefined` (`input_required`) | **매회 Miss** | `toolsCallCalls` `+2` |

`private` 리소스가 `user-2` 요청에서 캐시 히트되지 않고 별도 서버 호출(`resourcesReadCalls = 2`)로 이어진 점과, `input_required` 응답이 `ttlMs`/`cacheScope` 필드를 아예 포함하지 않아 재호출마다 새로운 `requestState`를 발급한다는 점이 핵심입니다.

---

## 6. subscriptions/listen POST SSE 스트림과 옵트인 필터링

구 스펙에서 서버 푸시를 받기 위해 열어 두던 독립형 `HTTP GET /mcp` SSE 스트림과 개별 `resources/subscribe` 호출은 `2026-07-28`에서 단일 `POST /mcp` `subscriptions/listen` 스트림으로 통합되었습니다.

구현 시 반드시 지켜야 하는 규칙은 세 가지입니다.

1. **레거시 `GET /mcp` 거부**: `POST`가 아닌 요청에는 `HTTP 405 Method Not Allowed`와 `Allow: POST` 헤더를 반환합니다.
2. **Acknowledgment 선행 전송**: 서버가 `Content-Type: text/event-stream` 스트림을 연 직후, 어떤 변경 알림보다 먼저 `notifications/subscriptions/acknowledged` 이벤트를 보내야 합니다. 이때 `_meta["io.modelcontextprotocol/subscriptionId"]`는 원래 요청의 `id`와 일치해야 클라이언트가 어떤 구독 스트림의 수락 응답인지 매칭할 수 있습니다.
3. **엄격한 옵트인 필터링**: 클라이언트가 요청한 `resourceSubscriptions` URI 목록과 `toolsListChanged` 플래그에 해당하는 이벤트만 스트림으로 흘려보내고, 옵트인하지 않은 변경 사항은 차단합니다.

```typescript
// src/stateless-mcp-server.ts (핵심 발췌 — subscriptions/listen SSE 스트림)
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

  // 1) Acknowledgment를 모든 변경 알림보다 먼저 전송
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

  // 2) 옵트인한 URI만 전달하고 미구독 리소스·비활성화 알림은 차단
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

실제 `curl`로 `subscriptions/listen`을 호출하고 레거시 `GET /mcp`를 요청해 확인한 와이어 출력은 다음과 같습니다.

```bash
# 1) POST /mcp subscriptions/listen -> 첫 프레임으로 acknowledgment 수신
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
# 2) 레거시 GET /mcp -> HTTP 405 Method Not Allowed
curl -sS -i -X GET http://127.0.0.1:18781/mcp
```

```http
HTTP/1.1 405 Method Not Allowed
Allow: POST
Content-Type: application/json; charset=utf-8

{"error":"Method Not Allowed","detail":"MCP 2026-07-28 uses POST /mcp (including subscriptions/listen)"}
```

통합 테스트에서는 스트림을 연 뒤 `config://app/prod` → `config://app/dev`(미구독) → `tools/list_changed`(비활성화) → `config://app/prod` 순으로 이벤트를 발생시켰습니다. 클라이언트가 수신한 프레임은 정확히 3개(`acknowledged` → `config://app/prod` → `config://app/prod`)뿐이었으며, 중간에 발생한 미구독 이벤트 2건은 스트림이 살아 있는 상태에서 완전히 필터링되었습니다.

---

## 7. 통합 검증 결과와 프로덕션 운영 체크리스트

Node.js 내장 테스트 러너(`node --test`)로 C2~C6 6개 스위트(10개 테스트)를 실행한 결과, TypeScript strict 타입 검사(`tsc --noEmit`) 오류 0건과 함께 10개 테스트가 모두 통과했습니다(`221.84ms`).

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

전체 검증 항목과 적용 한계를 표로 정리하면 다음과 같습니다.

| 검증 항목 | 핵심 확인 결과 | 적용 범위 및 한계 |
| :--- | :--- | :--- |
| **SDK v2 분할** | `core@2.6.0`(173) · `server@2.6.0`(92) export 확인, 루트 `LATEST_PROTOCOL_VERSION`은 `'2025-11-25'` | `2.6.0` 기준 실측이며 향후 마이너/메이저에서 승격 가능 |
| **무핸드셰이크 / `-32022`** | `Mcp-Session-Id` 없는 `server/discover`(`DiscoverResultSchema` 통과), 직접 `tools/call` 200, 구 버전 `-32022` | 자체 HTTP 핸들러 검증(`DiscoverResultSchema`는 공식 패키지 사용) |
| **헤더 검증 `-32020`** | `Mcp-Method`·`Mcp-Name` 누락/불일치 4종 모두 `HTTP 400` + `-32020` | `Mcp-Param-*` Base64 센티넬 인코딩은 검증 범위 제외 |
| **멀티 인스턴스 MRTR** | `instance-A` 발급 → `instance-B` 완료, 1바이트 변조·타 시크릿·만료 토큰 `-32602` 거부 | HMAC-SHA256 무결성 검증(기밀성 필요 시 AES-GCM 확장) |
| **응답 캐싱** | `public` 공유 히트, `private` 격리·만료, `ttlMs: 0` 및 `input_required` 미캐시 확인 | 가상 시계(`now`)로 만료 경계 결정론적 검증 |
| **SSE 구독 스트림** | `GET /mcp` 405, `acknowledged` 선행 + `subscriptionId` 매칭, 엄격 옵트인 필터링 | 단일 프로세스 `EventEmitter` 기준(멀티 인스턴스는 브로커 필요) |

> **프로덕션 운영 시 자주 마주치는 함정**
> 1. **리버스 프록시의 커스텀 헤더 제거**: 일부 API 게이트웨이나 WAF는 허용 목록에 없는 `Mcp-Method`, `Mcp-Name`, `MCP-Protocol-Version` 헤더를 업스트림 전달 전에 삭제합니다. 프록시 설정에서 세 헤더를 명시적으로 포워딩하지 않으면 정상 클라이언트 요청이 모두 `-32020`으로 실패합니다.
> 2. **멀티 인스턴스 SSE 팬아웃**: 본문 예제의 `EventEmitter`는 단일 프로세스 내부에서만 이벤트를 전파합니다. Pod를 여러 개 띄운 상태에서 `subscriptions/listen` 알림을 모든 구독자에게 전달하려면 Redis Pub/Sub이나 NATS 같은 외부 이벤트 브로커를 연결해야 합니다.
> 3. **HMAC 시크릿 키 길이와 로테이션**: `@modelcontextprotocol/server@2.6.0`의 `createRequestStateCodec`은 최소 32바이트 키를 강제합니다. 무중단 시크릿 로테이션이 필요하다면 검증 단계에서 `[currentSecret, previousSecret]` 순서로 키 링을 순회하도록 설계해야 배포 직후 진행 중인 MRTR Round 2가 실패하지 않습니다.
{: .prompt-warning }

프로덕션에 Stateless MCP `2026-07-28` 서버를 올리기 전에 아래 5가지를 점검해 두면 운영 장애를 크게 줄일 수 있습니다.

- [ ] `@modelcontextprotocol/sdk` 1.x가 아닌 v2 분할 패키지(`@modelcontextprotocol/server`, `@modelcontextprotocol/node`)를 사용하고 있으며, 레거시 차단이 필요할 때 `legacy: 'reject'`를 명시했는가?
- [ ] API 게이트웨이/프록시가 `MCP-Protocol-Version`, `Mcp-Method`, `Mcp-Name` 헤더를 손실 없이 전달하며, 서버가 본문과 불일치 시 `-32020`으로 차단하는가?
- [ ] 모든 서버 인스턴스가 동일한 32바이트 이상 `REQUEST_STATE_SECRET`을 공유하고, `requestState` 만료(`exp`)와 변조 거부 테스트가 CI에 포함되어 있는가?
- [ ] 사용자별 데이터 응답에 `cacheScope: "private"`를 지정하고, `input_required` 중간 응답에는 `ttlMs`/`cacheScope`를 절대 포함하지 않는가?
- [ ] `subscriptions/listen` 스트림에서 `notifications/subscriptions/acknowledged`가 첫 프레임으로 전송되며, 멀티 인스턴스 환경의 이벤트 팬아웃 브로커가 준비되어 있는가?

{% linkpreview "https://modelcontextprotocol.io/specification/2026-07-28" %}

{% linkpreview "https://github.com/modelcontextprotocol/typescript-sdk" %}
