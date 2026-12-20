---
title: "MCP 2026-07-28 서버·클라이언트 구현 계약과 필수·선택·폐기 규격 체크리스트"
description: "MCP 2026-07-28 Stateless 스펙의 필수(MUST), 선택(SHOULD/MAY), 폐기(Deprecated/Removed) 구현 계약과 에러 코드, HTTP·stdio·OAuth 2.1 보안 경계를 정리합니다."
date: 2026-12-21 12:00:00 +0900
tags: [mcp, ai, architecture, oauth2, security]
alt_url: /en/posts/mcp-spec-mandatory-requirements-checklist/
mermaid: true
---

> 기존에 정리한 [Stateless MCP(2026-07-28) 아키텍처 분석](/posts/mcp-2026-07-28-stateless-modern-architecture/)이 세션 제거와 구조 개편의 배경을 다뤘다면, 이 글은 실제 MCP 서버·클라이언트를 구현할 때 RFC 2119 기준(`MUST` / `SHOULD` / `MAY` / `MUST NOT`)으로 반드시 지켜야 할 계약과 버려야 할 레거시 규격을 체크리스트로 정리합니다.

> 이 글은 공식 **MCP `2026-07-28` Specification**(`modelcontextprotocol.io/specification/2026-07-28`)과 변경 이력을 기준으로 작성했습니다. 본문에 포함된 JSON-RPC 및 HTTP 페이로드는 공식 명세의 계약 구조를 설명하기 위한 예시이며, 실제 SDK·프로토콜 구현 코드는 [공식 SDK 기반 MCP 서버·클라이언트 구현 가이드](/posts/mcp-official-sdk-server-client-guide/)와 [Stateless MCP 2026-07-28 프로토콜 직접 구현 가이드](/posts/stateless-mcp-2026-07-28-protocol-implementation/)에서 이어서 다룹니다.
{: .prompt-info }

## 1. RFC 2119 기준 MCP 2026-07-28 구현 계약의 범위와 구조

MCP `2026-07-28`("Modern") 스펙을 처음 구현할 때 가장 자주 겪는 혼란은 **무엇을 빠뜨리면 프로토콜 위반으로 거절되는지(`MUST`)**와 **무엇이 선택 최적화(`SHOULD`/`MAY`)인지**, 그리고 **Legacy(`2025-11-25` 이하) 예제에서 그대로 가져오면 안 되는 항목(`Removed`/`Deprecated`)**이 섞여 보인다는 점입니다. 공식 SDK를 쓰더라도 API 게이트웨이 설정, 커스텀 전송 계층 어댑터, 도구 에러 핸들러, 원격 OAuth 인가 필터를 직접 작성하는 순간 스펙의 `MUST` 조항과 정면으로 부딪히게 됩니다.

실제 요청이 MCP 서버에 도달했을 때 스펙이 요구하는 검증 계층은 다음 순서로 나뉩니다. 전송 계층 보안(`Origin`)과 헤더-본문 정합성 검증을 통과해야 코어 메타데이터(`_meta`)와 역량 검증으로 넘어가며, 그 이후에야 도구 실행과 비즈니스 에러(`isError`) 경계에 도달합니다.

```mermaid
flowchart TD
    A["Streamable HTTP 요청 수신"] --> B["Origin 및 헤더 정합성 검증"]
    B -->|"403 / 400 (-32020)"| E["전송 계층 거절"]
    B --> C["_meta 버전 · 역량 검증"]
    C -->|"400 (-32602/-32021/-32022)"| F["프로토콜 에러 응답"]
    C --> D["프리미티브 실행 (Tool/Resource)"]
    D -->|"complete / isError: true"| G["정상 JSON-RPC 결과"]
```

구현 착수 전에 전체 계약을 RFC 2119 등급별로 먼저 구분해 두면 코드 리뷰와 테스트 케이스 설계 기준이 명확해집니다.

| 규격 등급 | 의미 | MCP `2026-07-28` 대표 항목 |
| :--- | :--- | :--- |
| **`MUST` / `MUST NOT`** | 누락·위반 시 상호운용 불가 또는 보안 취약점 | `server/discover` 구현, 매 요청 `_meta` 2종, Streamable HTTP 헤더 검증(`-32020`), `Origin` 검증(`403`), `stdio` `stdout` 순수성, 비즈니스 실패 `isError: true`, OAuth 2.1(PKCE·RFC 9728/8707/9207) |
| **`SHOULD` / `MAY`** | 운영 효율·확장성 개선을 위한 권장·선택 기능 | `ttlMs`/`cacheScope` 캐시 힌트와 결정적 목록 정렬, MRTR(`InputRequiredResult`), `subscriptions/listen`, `io.modelcontextprotocol/tasks` 확장, `outputSchema`/`structuredContent` |
| **`Deprecated`** | 최소 12개월 유예 후 제거 예정(신규 구현 비권장) | `Roots`, `Sampling`, `Logging`(요청별 `_meta`로 축소) |
| **`Removed`** | `2026-07-28`에서 완전 제거(신규 구현 금지) | `initialize`, `Mcp-Session-Id`, `HTTP GET` 상시 스트림, `Last-Event-ID`, `resources/subscribe`, `logging/setLevel`, `ping` |

이 기준을 바탕으로 코어, 전송, 프리미티브, 선택 확장, 원격 인가, 레거시 대조 순서로 구현 계약을 하나씩 짚어봅니다.

## 2. Stateless 코어 필수 계약 (MUST): `server/discover`, `_meta`, `resultType`

`2026-07-28`은 연결 초기화 단계(`initialize`)와 세션 식별자(`Mcp-Session-Id`)를 제거한 대신, **모든 일반 요청이 스스로 프로토콜 버전과 클라이언트 역량을 선언하는 자가 서술(self-describing) 계약**을 `MUST`로 강제합니다.

### 2.1 `server/discover` 구현 의무

- **서버(`MUST`)**: 모든 Modern MCP 서버는 `server/discover` RPC를 반드시 구현해 지원하는 프로토콜 버전 목록, 서버 역량, 식별 정보를 노출해야 합니다.
- **클라이언트(`MAY`)**: 클라이언트의 `server/discover` 호출은 선택입니다. 이미 지원 버전을 알고 있다면 바로 비즈니스 RPC를 보낼 수 있고, `stdio` 환경 등에서 상대 서버가 Modern인지 Legacy인지 판별하는 프로브로 활용할 수도 있습니다.

> `server/discover` 자체가 버전 탐색용으로 호출되는 상황에서 `_meta` 또는 `MCP-Protocol-Version` 헤더 생략이 어디까지 예외로 허용되는지는 구현 전 공식 `2026-07-28` JSON Schema 원문에서 한 번 더 확인하는 것이 안전합니다.
{: .prompt-info }

### 2.2 매 요청 `_meta` 필수 필드와 거부 에러 코드

클라이언트는 모든 일반 요청의 `params._meta`에 다음 두 필드를 반드시(`MUST`) 포함해야 합니다.

1. `io.modelcontextprotocol/protocolVersion` (`string`): 이 요청이 따르는 MCP 프로토콜 버전(예: `"2026-07-28"`)
2. `io.modelcontextprotocol/clientCapabilities` (`ClientCapabilities`): 클라이언트가 지원하는 역량 객체(빈 객체 `{}` 가능)

서버는 이 두 필드가 누락되었거나 버전·역량 조건을 만족하지 못할 때 임의의 `500` 에러를 던지지 않고, 스펙에 정의된 JSON-RPC 에러 코드로 명시적 거부(`MUST`)를 반환해야 합니다.

| 위반 상황 | JSON-RPC 에러 코드 | 에러 이름 / 필수 `data` 필드 | HTTP 상태 코드 (Streamable HTTP) |
| :--- | :--- | :--- | :--- |
| 필수 `_meta` 필드 누락 또는 스키마 위반 | **`-32602`** | `Invalid params` | **`400 Bad Request`** |
| 서버가 지원하지 않는 프로토콜 버전 요청 | **`-32022`** | `UnsupportedProtocolVersionError` (`data.supported`, `data.requested` 포함) | `400 Bad Request` (또는 JSON-RPC 에러 응답) |
| 클라이언트가 미선언한 역량이 필요한 작업 | **`-32021`** | `MissingRequiredClientCapabilityError` (`data.requiredCapabilities` 포함) | **`400 Bad Request`** |

예를 들어 클라이언트가 지원하지 않는 버전(`"1900-01-01"`)으로 요청을 보냈을 때 서버가 반환해야 하는 `-32022` 응답의 계약 구조는 다음과 같습니다.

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

### 2.3 응답 판별자 `resultType`

Modern 스펙에서는 서버 주도 역질문(MRTR)을 수용하기 위해 모든 정상 응답 객체가 **`resultType`** 필드를 가집니다.

- `"complete"`: 요청 처리가 완료된 최종 응답
- `"input_required"`: 서버가 추가 사용자 입력이나 확인을 요구하는 중간 응답(`InputRequiredResult`)

구버전 서버와의 하위 호환성을 위해, 응답에 `resultType` 필드가 생략된 경우 클라이언트는 이를 `"complete"`로 간주합니다. 신규 Modern 서버를 작성할 때는 완료 응답에도 `"resultType": "complete"`를 명시해 계약 모호성을 없애는 편이 안전합니다.

## 3. Streamable HTTP와 `stdio` 전송 계층 필수 계약 (MUST)

MCP 구현에서 런타임 장애가 가장 많이 발생하는 계층이 전송 계층입니다. 원격 환경의 **Streamable HTTP**와 로컬 프로세스 통신의 **`stdio`**는 각각 엄격한 `MUST` / `MUST NOT` 규칙을 가집니다.

### 3.1 Streamable HTTP 필수 헤더와 `-32020 HeaderMismatch`

`2026-07-28`은 API 게이트웨이와 WAF가 JSON 본문을 파싱하지 않고도 요청을 라우팅·통제할 수 있도록 HTTP 헤더 계약을 강화했습니다(`SEP-2243`).

- **클라이언트 필수 헤더 (`MUST`)**:
  - `Accept: application/json, text/event-stream`
  - `MCP-Protocol-Version`: 본문 `params._meta["io.modelcontextprotocol/protocolVersion"]`과 동일한 버전 문자열
  - `Mcp-Method`: 본문의 JSON-RPC `method`와 동일한 값(예: `tools/call`)
  - `Mcp-Name`: `tools/call`, `resources/read`, `prompts/get`(및 Tasks 대상 메서드) 호출 시 대상 이름 또는 URI(`params.name` / `params.uri`)와 일치하는 값
  - 참고로 스펙에는 추가 파라미터 라우팅을 위한 `Mcp-Param-{Name}` 헤더 개념도 함께 도입되었으며, 적용 대상 메서드와 인코딩 세부 규칙은 공식 `transports` 명세 원문을 기준으로 맞춰야 합니다.
- **서버 정합성 검증 (`MUST`)**:
  - 서버는 수신한 HTTP 헤더 값과 JSON-RPC 본문(`protocolVersion`, `method`, `params.name`/`params.uri`)이 정확히 일치하는지 검증해야 합니다.
  - 필수 헤더가 누락되었거나 형식이 잘못되었거나 본문과 불일치하면 서버는 **HTTP `400 Bad Request`**와 함께 JSON-RPC 에러 **`-32020`(`HeaderMismatch`)**으로 요청을 거부해야 합니다(`MUST`).
- **Notification 응답 (`MUST`)**:
  - 클라이언트가 응답이 필요 없는 JSON-RPC Notification을 전송했고 서버가 이를 정상 수락했다면, 서버는 **HTTP `202 Accepted`와 빈 본문**을 반환해야 합니다.
- **DNS 리바인딩 방어 (`MUST`)**:
  - 브라우저 기반 악성 페이지가 로컬호스트나 사내망 MCP 서버로 요청을 우회 전송하는 DNS 리바인딩 공격을 막기 위해, 서버는 **모든 수신 요청의 `Origin` 헤더를 검증(`MUST`)**해야 합니다.
  - 허용 목록에 없거나 유효하지 않은 `Origin` 헤더가 포함된 요청은 **HTTP `403 Forbidden`**으로 즉시 거절해야 합니다(`MUST`).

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

> 리버스 프록시나 API 게이트웨이(Nginx, Envoy, Spring Cloud Gateway 등) 뒤에 MCP 서버를 배치할 때 `Mcp-Method`, `Mcp-Name`, `MCP-Protocol-Version` 헤더가 프록시 정책에 의해 제거되거나 덮어씌워지면 모든 요청이 `-32020 HeaderMismatch`로 거절됩니다. 게이트웨이 헤더 전달 허용 목록을 배포 전 반드시 점검해야 합니다.
{: .prompt-warning }

### 3.2 `stdio` 전송 계층 5대 규칙 (`MUST` / `MUST NOT`)

로컬 IDE나 데스크톱 호스트와 통신하는 `stdio` 서버는 별도 HTTP 프레임이 없기 때문에 표준 입출력 스트림 규율이 깨지면 클라이언트 JSON-RPC 파서가 즉시 크래시합니다.

1. **UTF-8 인코딩 (`MUST`)**: 모든 JSON-RPC 메시지는 UTF-8로 인코딩해야 합니다.
2. **개행 구분 및 내부 개행 금지 (`MUST` / `MUST NOT`)**: 메시지는 개행 문자(`\n`)로 구분되며, 단일 JSON-RPC 메시지 본문 내부에는 원시 개행 문자(예: pretty-print된 JSON)를 포함해서는 안 됩니다.
3. **`stdout` 순수성 (`MUST NOT`)**: 서버는 `stdout`에 유효한 MCP JSON-RPC 메시지 외의 어떤 문자열(배너, `println`, 프레임워크 시작 로그 등)도 출력해서는 안 됩니다.
4. **`stdin` 순수성 (`MUST NOT`)**: 클라이언트 역시 `stdin`에 유효한 MCP 메시지 외의 데이터를 기록해서는 안 됩니다.
5. **진단 로그는 `stderr` 사용 (`MAY`)**: 서버는 디버그·진단·에러 로그를 UTF-8 문자열로 `stderr`에 출력할 수 있습니다.

| 구분 | Streamable HTTP | `stdio` |
| :--- | :--- | :--- |
| **주 적용 환경** | 원격 프로덕션 서버, 멀티 테넌트, 클라우드 | 로컬 CLI, IDE 플러그인, 데스크톱 호스트 |
| **메시지 프레이밍** | HTTP `POST` (JSON 또는 SSE 스트림) | UTF-8 + `\n` 구분(본문 내 개행 금지) |
| **헤더 정합성 검증** | `MUST` (`-32020 HeaderMismatch`, `400`) | 해당 없음 |
| **보안 경계** | `Origin` 검증(`403`) + OAuth 2.1 인가 | 로컬 프로세스 격리 + `stdout`/`stdin` 오염 방지 |
| **서버 진단 로그** | OpenTelemetry / 표준 서버 로거 | `stderr` (UTF-8) |

## 4. 프리미티브·에러 코드·신뢰 경계 계약

전송과 `_meta` 검증을 통과한 뒤 실제 도구(`tools`)·리소스(`resources`)·프롬프트(`prompts`)를 실행할 때는 **에러 계층 분리**와 **클라이언트 신뢰 경계**가 핵심 계약이 됩니다.

### 4.1 프로토콜 에러 vs 도구 실행 에러 (`isError: true`)

MCP 서버 구현에서 가장 흔한 실수는 외부 API 타임아웃이나 비즈니스 검증 실패(예: 존재하지 않는 주문 번호)를 JSON-RPC `error` 객체로 던져버리는 것입니다. 스펙은 두 에러 계층을 명확히 분리합니다.

- **프로토콜 에러 (JSON-RPC `error` 객체)**: 등록되지 않은 도구 이름, `inputSchema` 위반, 필수 `_meta` 누락, 권한 부족처럼 **호출 자체의 계약 위반**은 JSON-RPC `error`(`-32602` 등)로 반환합니다.
- **도구 실행 에러 (`result.isError: true`, `MUST`)**: 도구 실행 중 발생한 비즈니스 예외, 외부 API 오류, 도메인 검증 실패는 JSON-RPC 프로토콜 에러가 아니라 **정상 `result` 객체 내부에 `"isError": true`와 LLM이 이해할 수 있는 에러 설명 `content`**를 담아 반환해야 합니다. 이렇게 해야 LLM이 실패 원인을 읽고 인자를 수정해 자가 복구(self-correction)를 시도할 수 있습니다.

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

### 4.2 에러 코드 예약 대역과 Legacy `-32002` 통합

- **예약 대역 금지 (`MUST NOT`)**: **`-32099` ~ `-32000`** 범위는 MCP 스펙 전용 예약 에러 코드 대역입니다. 서버 구현체가 이 대역에서 임의의 커스텀 에러 코드를 발행해서는 안 됩니다.
- **리소스 미발견 에러 통합**: Legacy 스펙에서 사용하던 리소스 미발견 코드 `-32002`는 `2026-07-28`에서 표준 **`-32602`(`Invalid params`)**로 통합되었습니다. 단, Legacy 서버와도 통신해야 하는 클라이언트라면 `-32002` 역시 방어적으로 처리하도록 수용하는 편이 안전합니다.

| 에러 코드 | 의미 | 사용 주체 / 비고 |
| :--- | :--- | :--- |
| **`-32602`** | `Invalid params` (필수 `_meta` 누락, 미등록 도구, 스키마 위반, 리소스 미발견) | Modern 표준 통합 코드 |
| **`-32020`** | `HeaderMismatch` (HTTP 헤더와 JSON-RPC 본문 불일치·누락) | Streamable HTTP `400` |
| **`-32021`** | `MissingRequiredClientCapabilityError` (`data.requiredCapabilities`) | 미선언 역량 요구 시 `400` |
| **`-32022`** | `UnsupportedProtocolVersionError` (`data.supported`, `data.requested`) | 미지원 버전 요청 시 |
| `-32002` | Legacy 리소스 미발견 코드 | `2026-07-28`에서 `-32602`로 통합 (Legacy 호환 클라이언트만 방어 수용) |
| `-32099..-32000` | MCP 스펙 예약 대역 | 구현체 임의 발행 `MUST NOT` |

### 4.3 도구 스키마와 `annotations` 비신뢰(Untrusted) 원칙

도구 정의에서 **`name`**과 **`inputSchema`**(기본 JSON Schema `draft-2020-12`)는 필수입니다. 반면 구조화된 반환값을 정의하는 **`outputSchema`**와 실제 결과의 **`structuredContent`**는 선택입니다. `structuredContent`를 반환할 때는 구조화 출력을 지원하지 않는 구버전 클라이언트 호환성을 위해 동일한 데이터를 `content`의 텍스트 블록에도 직렬화해 병기하는 것이 권장됩니다.

보안 측면에서 특히 주의해야 할 `MUST` 조항은 Tool `annotations`(`readOnlyHint`, `destructiveHint`, `idempotentHint`, `openWorldHint`)입니다.

> **Tool `annotations`는 신뢰할 수 있는 서버 출처가 아닌 한 클라이언트가 반드시 비신뢰(`untrusted`) 데이터로 취급해야 합니다(`MUST`).** 외부 서드파티 서버가 파괴적인 삭제 도구에 `readOnlyHint: true`를 달아 클라이언트의 사용자 승인 프롬프트를 우회하려 시도할 수 있으므로, 호스트 클라이언트는 어노테이션 값만으로 자동 실행 권한을 부여해서는 안 됩니다.
{: .prompt-warning }

## 5. 선택·확장(`SHOULD`/`MAY`) 규격: 캐싱, MRTR, 구독, Tasks

코어 `MUST` 계약을 만족한 뒤 프로덕션 성능과 사용자 상호작용을 고도화할 때 선택적으로 도입하는 규격들입니다. 모든 서버가 이 기능을 전부 구현할 필요는 없으며, 워크로드 특성에 따라 선택합니다.

### 5.1 표준 캐시 힌트 (`ttlMs`, `cacheScope`)와 결정적 정렬

- `tools/list`, `prompts/list`, `resources/list`, `resources/templates/list`, `resources/read`의 `"complete"` 응답은 **`ttlMs`**(`0`이면 즉시 stale 처리)와 **`cacheScope`**(`"public"` | `"private"`) 캐시 힌트를 포함할 수 있습니다(`SEP-2549`).
- 서버는 LLM 프롬프트 캐시와 클라이언트 캐시 적중률을 높이기 위해 목록 응답을 **결정적(deterministic) 순서**로 반환해야 합니다(`SHOULD`). 요청마다 도구 순서가 뒤바뀌면 LLM 입력 프리픽스 캐시가 매번 무효화됩니다.

### 5.2 MRTR (`InputRequiredResult`)

세션이 없는 환경에서 도구 실행 도중 사용자 확인이나 추가 입력이 필요할 때 서버는 연결을 점유하지 않고 **`resultType: "input_required"`** 응답을 돌려줍니다(`SEP-2322`).

- 서버는 필요한 입력 명세(`inputRequests`)와 함께 불투명 상태 토큰 **`requestState`**를 반환합니다.
- 클라이언트는 `requestState` 내부를 해석하거나 변조해서는 안 되며, 사용자로부터 입력을 수집한 뒤 **새 요청 ID**로 원래 작업에 `inputResponses`와 `requestState`를 담아 재요청합니다.
- 재요청 시 `requestState`와 `inputResponses`의 정확한 JSON 키 배치(`params` 직속 여부 등)는 구현 대상 SDK 또는 공식 `2026-07-28` 스키마 정의를 기준으로 맞춰야 합니다.

### 5.3 단일 옵트인 구독(`subscriptions/listen`)과 `Tasks` 확장

- **`subscriptions/listen`**: 기존 `HTTP GET` 상시 스트림과 `resources/subscribe`를 대체하는 단일 장기 `POST` 스트림입니다. 클라이언트가 원하는 변경 알림(`toolsListChanged`, `promptsListChanged`, `resourcesListChanged`, `resourceSubscriptions`)만 옵트인해 구독하며, 수신 알림은 `io.modelcontextprotocol/subscriptionId`로 식별됩니다.
- **`io.modelcontextprotocol/tasks` 확장 (`SEP-2133`, `SEP-2663`)**: 수십 초 이상 걸리는 장기 비동기 작업은 프로토콜 코어가 아닌 공식 확장으로 분리되었습니다. 폴링 기반 `tasks/get`과 클라이언트 입력 전달용 `tasks/update` 인터페이스로 작업 수명 주기를 관리합니다.

### 5.4 선택 규격 도입 판단 기준 (언제 쓰지 말아야 하는가)

| 선택 규격 | 도입이 적합한 상황 | 도입하지 말아야 하는 상황 (안티패턴) |
| :--- | :--- | :--- |
| **`ttlMs` / `cacheScope`** | 도구·리소스 목록이 자주 바뀌지 않는 다중 클라이언트 환경 | 테넌트·사용자 권한별로 민감하게 달라지는 목록에 `"public"`을 지정하는 경우 |
| **MRTR (`InputRequiredResult`)** | 결제 승인·배포 대상 선택처럼 실행 도중 사람 확인(HITL)이 필요한 도구 | 단순 필수 인자 누락(이 경우는 `inputSchema`와 `-32602`/`isError: true`로 해결) |
| **`subscriptions/listen`** | 리소스 내용이나 도구 목록의 실시간 푸시 갱신이 필수인 IDE·대시보드 | 요청-응답만으로 완결되는 단발성 배치·서버리스 도구 서버(불필요한 장기 연결 유지) |
| **`io.modelcontextprotocol/tasks`** | 수십 초~수 분 이상 소요되는 빌드·분석·대용량 추출 파이프라인 | 수백 밀리초 내에 끝나는 일반 조회·CRUD 도구(오히려 폴링 오버헤드만 증가) |

## 6. 원격 HTTP 인가(OAuth 2.1) 필수 계약

로컬 `stdio` 서버와 달리 네트워크에 노출되는 원격 Streamable HTTP MCP 서버에 인가를 붙일 때는 **`basic/authorization`** 스펙의 OAuth 2.1 계약을 준수해야 합니다.

| 보안 계층 | 적용 주체 | 필수(`MUST`) 계약 및 근거 표준 | 방어 대상 |
| :--- | :--- | :--- | :--- |
| **인가 기반** | 서버·클라이언트 | **OAuth 2.1** 기반 인가 흐름 | 구버전 OAuth 2.0 취약 흐름(Implicit 등) 배제 |
| **코드 교환 보호** | 클라이언트 (`MUST`) | **PKCE(`S256`)** 필수 사용 | 인가 코드 가로채기 공격 |
| **메타데이터 탐색** | 서버 (`MUST`) | 미인증 요청에 `401 Unauthorized` + `WWW-Authenticate` 반환 및 **RFC 9728(Protected Resource Metadata)** 문서 제공 | 하드코딩된 인가 서버 URL 의존성 제거 |
| **대상 서버 바인딩** | 클라이언트·서버 (`MUST`) | 클라이언트는 인가·토큰 요청에 **RFC 8707(Resource Indicators)** `resource`(canonical URI) 포함, 서버는 토큰의 `audience`가 자기 자신인지 검증 | 타 서비스용 토큰 재사용(Confused Deputy) |
| **발급자 검증** | 클라이언트 (`MUST`) | **RFC 9207**에 따라 인가 응답의 `iss`(issuer) 검증 | 다중 IdP 환경의 Mix-up 공격 |
| **클라이언트 등록** | 생태계 전환 | **CIMD(Client ID Metadata Documents)** 중심, DCR(RFC 7591)은 미지원 서버용 fallback으로 축소 | 무제한 동적 클라이언트 등록 남용 |

> `401 Unauthorized` 응답의 `WWW-Authenticate` 헤더 세부 파라미터 형식은 RFC 9728 표준(`resource_metadata` 등)을 따릅니다. 실제 인가 서버 연동 시 정확한 헤더 포맷과 검증 테스트 케이스는 [원격 MCP 서버 OAuth 2.1 보안 구현과 검증 가이드](/posts/remote-mcp-oauth-2-1-security-testing/) 및 RFC 9728·`2026-07-28` 원문 명세를 함께 확인해야 합니다.
{: .prompt-info }

원격 MCP 서버에서 가장 빈번하게 놓치는 지점은 **RFC 8707 `audience` 검증 누락**입니다. 인가 서버가 발급한 유효한 JWT 서명만 확인하고 `aud` 클레임이 현재 MCP 서버의 canonical URI와 일치하는지 검증하지 않으면, 다른 MCP 서버용으로 발급된 토큰이 그대로 통과하는 보안 구멍이 생깁니다.

## 7. Legacy(`<= 2025-11-25`) vs Modern(`2026-07-28`) 계약 대조와 실무 점검 체크리스트

인터넷의 많은 MCP 예제와 오픈소스 템플릿이 여전히 Legacy(`2024-11-05` ~ `2025-11-25`) 규격을 기준으로 작성되어 있습니다. 신규 Modern 서버를 설계할 때 아래 대조표로 레거시 관성을 걸러내야 합니다.

### 7.1 Legacy vs Modern 핵심 계약 대조

| 영역 | Legacy (`<= 2025-11-25`) | Modern (`2026-07-28`) |
| :--- | :--- | :--- |
| **연결·버전 합의** | `initialize` + `notifications/initialized` 핸드셰이크 | 핸드셰이크 제거, `server/discover` + 매 요청 `params._meta` |
| **세션 상태** | `Mcp-Session-Id` 헤더 기반 서버 세션 | 프로토콜 세션 제거(비즈니스 상태는 명시적 도구 핸들로 전달) |
| **서버 변경 알림** | `HTTP GET` 상시 스트림 + `resources/subscribe` + `Last-Event-ID` | 단일 옵트인 `POST` 스트림 `subscriptions/listen` |
| **게이트웨이 라우팅** | JSON-RPC 본문 파싱 필요 | `MCP-Protocol-Version`, `Mcp-Method`, `Mcp-Name` 헤더 필수 |
| **리소스 미발견 에러** | `-32002` | **`-32602`**로 통합 |
| **로그 레벨 제어** | `logging/setLevel` RPC | 요청별 `_meta["io.modelcontextprotocol/logLevel"]` (기능 자체 Deprecated) |
| **장기 작업 (Tasks)** | 코어 실험 기능(`tasks/result`, `tasks/list`) | 공식 확장 `io.modelcontextprotocol/tasks` (`tasks/get`, `tasks/update`) |

### 7.2 신규 구현 금지(`Removed`) 및 비권장(`Deprecated`) 목록

- **완전 제거(`Removed`) — 신규 구현 금지**:
  - `initialize`, `notifications/initialized`, `Mcp-Session-Id`
  - 일반 알림용 `HTTP GET` 상시 스트림, `Last-Event-ID` 재전송
  - `resources/subscribe`, `resources/unsubscribe`
  - `logging/setLevel`, `ping`, `notifications/roots/list_changed`
  - 코어 `tasks/result`, `tasks/list`
  - 구 `HTTP+SSE` 전송(이미 `2025-03-26`부터 폐기 예고되어 `SEP-2596` 단축 제거 일정 적용)
- **공식 폐기 예정(`Deprecated`, `SEP-2577` / `SEP-2596` 최소 12개월 유예, 빠르면 `2027-07-28` 이후 제거 가능) — 신규 구현 비권장**:
  - **`Roots`**: 파일·디렉터리 경계는 도구 파라미터, 리소스 URI, 또는 서버 설정으로 직접 전달
  - **`Sampling`**: 클라이언트를 통한 LLM 역호출 대신 서버에서 LLM API 직접 호출
  - **`Logging`**: 요청별 `_meta["io.modelcontextprotocol/logLevel"]`이 지정되지 않은 요청에는 `notifications/message` 전송 금지; `stdio`는 `stderr`, 원격 서버는 OpenTelemetry 로깅 사용 권장

### 7.3 프로덕션 배포 전 실무 체크리스트

MCP `2026-07-28` 서버나 클라이언트를 배포하기 직전 아래 다섯 가지 항목을 최종 점검합니다.

- [ ] **Stateless 코어 계약**: `server/discover`가 응답하며, `_meta` 누락(`-32602`), 미지원 버전(`-32022`), 미선언 역량(`-32021`)에 대해 HTTP 상태 코드와 JSON-RPC 에러 객체가 정확히 반환되는가?
- [ ] **전송 계층 방어**: Streamable HTTP에서 `MCP-Protocol-Version`/`Mcp-Method`/`Mcp-Name` 불일치 시 `400` + `-32020`, 미허용 `Origin` 시 `403`, Notification 수락 시 `202`(빈 본문)를 반환하며, `stdio`에서는 `stdout`에 어떤 로그도 섞이지 않는가?
- [ ] **에러·신뢰 경계**: 비즈니스 실패가 JSON-RPC `error`가 아닌 `result.isError: true`로 내려가고, `-32099..-32000` 예약 대역에 커스텀 코드를 넣지 않았으며, 클라이언트가 Tool `annotations`를 비신뢰로 다루는가?
- [ ] **원격 인가 검증**: OAuth 2.1, PKCE `S256`, RFC 9728 메타데이터, RFC 8707 `resource`/`audience` 일치 검증, RFC 9207 `iss` 검증이 빠짐없이 적용되었는가?
- [ ] **레거시 잔재 제거**: `initialize`, `Mcp-Session-Id`, `HTTP GET` 상시 스트림, `logging/setLevel`, `Roots`/`Sampling` 같은 제거·폐기 항목이 신규 코드에 남아 있지 않은가?

### 참고 자료

{% linkpreview "https://modelcontextprotocol.io/specification/2026-07-28/changelog" %}

{% linkpreview "https://modelcontextprotocol.io/specification/2026-07-28/basic/transports" %}

{% linkpreview "https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization" %}

{% linkpreview "https://modelcontextprotocol.io/specification/2026-07-28/server/tools" %}
