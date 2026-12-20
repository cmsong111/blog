---
title: "Stateless MCP(2026-07-28) 아키텍처 분석: 스펙 변천사와 Modern 전환"
description: "MCP 2024-11-05에서 최신 2026-07-28 Stateless 스펙까지의 진화 과정과 initialize·Mcp-Session-Id 제거, server/discover, MRTR, subscriptions/listen, 확장·폐기 정책을 분석합니다."
date: 2026-07-31 12:00:00 +0900
tags: [ai, mcp, architecture]
alt_url: /en/posts/mcp-2026-07-28-stateless-modern-architecture/
mermaid: true
---

> 기존에 다룬 [Model Context Protocol(MCP) 아키텍처 분석](/posts/model-context-protocol-mcp-architecture/)이 초기 **`2024-11-05`** 스펙(HTTP+SSE와 `initialize` 핸드셰이크)을 기준으로 했다면, 2026년 7월 28일 확정된 **`2026-07-28`("Modern") 스펙**은 MCP 공개 이후 최대 규모의 구조 개편입니다. 프로토콜 레벨의 세션과 핸드셰이크를 걷어내고 완전한 **Stateless 코어**로 재설계된 배경과 핵심 메커니즘, 그리고 Legacy와의 공존 전략을 정리합니다.

> 본 문서는 공식 **MCP `2026-07-28` Specification** 및 변경 이력(`modelcontextprotocol.io/specification/2026-07-28/changelog`)을 기준으로 작성했습니다. JSON-RPC 페이로드는 공식 명세 구조를 반영한 예시이며, Spring Boot 기반 실제 코드 구현은 [Spring AI 2.1 Session API와 Stateless MCP 마이그레이션 가이드](/posts/spring-ai-2-1-session-api-stateless-mcp-migration/)에서 이어서 다룹니다.
{: .prompt-info }

## 1. MCP 스펙 버전 변천사 (`2024-11-05` → `2026-07-28`)

MCP는 시맨틱 버저닝(`1.0`, `2.0`) 대신 **날짜 기반 버전(`YYYY-MM-DD`)**을 사용합니다. 공식 버전 정책(`Versioning and Compatibility`)에서는 프로토콜을 크게 두 시대로 나눕니다. `initialize` 핸드셰이크로 세션을 수립하는 **`2025-11-25` 이하가 Legacy 시대**, 세션 없이 매 요청이 스스로를 서술하는 **`2026-07-28` 이상이 Modern(Stateless) 시대**입니다.

| 스펙 버전 | 시대 구분 | 핵심 변경점 |
| :--- | :--- | :--- |
| **`2024-11-05`** | Legacy (최초 공개) | `stdio` · `HTTP+SSE` 전송, `initialize` 핸드셰이크, Tools · Resources · Prompts 3대 프리미티브 |
| **`2025-03-26`** | Legacy | `HTTP+SSE` → **Streamable HTTP** 교체, OAuth 2.1 인가 프레임워크, Tool Annotations(`readOnlyHint` 등), 오디오·completions |
| **`2025-06-18`** | Legacy | JSON-RPC 배치 제거, **Structured Tool Output**, **Elicitation**, Resource Links, `MCP-Protocol-Version` 헤더 |
| **`2025-11-25`** | Legacy (마지막) | 실험적 비동기 **Tasks**, 공식 **Extensions** 개념, OpenID Connect Discovery · CIMD, URL-mode Elicitation |
| **`2026-07-28`** | **Modern (최신 정식)** | `initialize`·`Mcp-Session-Id` 제거(완전 Stateless), `_meta` 자가 서술, `server/discover`, MRTR(`InputRequiredResult`), `subscriptions/listen`, `Mcp-Method`/`Mcp-Name` 헤더, 캐시(`ttlMs`/`cacheScope`), `Tasks` 공식 확장화, `Roots`/`Sampling`/`Logging` Deprecated |

메인테이너들은 예측 가능한 정기 릴리스 주기를 도입해 차기 스펙 목표일을 **`2027-03-30`**으로 예고했으며, 신규 기능 폐기 시 최소 12개월 유예 기간을 보장하는 공식 라이프사이클 정책(`SEP-2596`)도 함께 채택했습니다.

## 2. 왜 세션과 `initialize` 핸드셰이크를 버렸는가

Legacy MCP(`2025-11-25` 이하)에서는 Streamable HTTP로 전환된 뒤에도 클라이언트가 먼저 `initialize`와 `notifications/initialized`를 주고받아 서버로부터 `Mcp-Session-Id`를 발급받아야 했습니다. 로컬 `stdio` 프로세스에서는 문제가 없었지만, 원격 프로덕션 인프라에 올리는 순간 세 가지 운영 병목이 드러났습니다.

1. **스티키 세션과 수평 확장 제약**: 로드밸런서 뒤에 MCP 서버 인스턴스를 여러 대 두면, 특정 파드 메모리에 묶인 `Mcp-Session-Id` 때문에 스티키 라우팅이나 별도 분산 세션 저장소가 필요했습니다.
2. **롤링 배포·서버리스 환경과의 충돌**: 쿠버네티스 파드가 교체되거나 Cloud Run·AWS Lambda 같은 서버리스 컨테이너가 스케일 투 제로(scale-to-zero)로 내려가면 세션이 사라져 클라이언트가 매번 재초기화를 거쳐야 했습니다.
3. **연결별 목록 변형으로 인한 캐시 불가**: 연결마다 `tools/list`가 달라질 수 있는 세션 모델에서는 CDN이나 API 게이트웨이 계층에서 도구 목록을 안전하게 캐싱할 수 없었습니다.

`2026-07-28` 스펙(`SEP-2567`, `SEP-2575`)은 이 문제를 프로토콜 코어에서 근본적으로 해결합니다.

```mermaid
flowchart TD
    A["Client Request (POST /mcp + _meta)"] --> B["API Gateway (Mcp-Method / Mcp-Name)"]
    B --> C["Any Stateless MCP Server Replica"]
    C -->|"Need discovery"| D["server/discover (versions & capabilities)"]
    C -->|"Need user input"| E["InputRequiredResult (MRTR retry)"]
    C -->|"Completed"| F["Complete Result (ttlMs & cacheScope)"]
```

- **매 요청 자가 서술(`_meta`)**: 기존에 핸드셰이크 때 한 번 주고받던 버전과 클라이언트 역량이 이제 모든 요청의 `_meta` 필드에 실립니다(`io.modelcontextprotocol/protocolVersion`, `io.modelcontextprotocol/clientCapabilities`, 선택적으로 `io.modelcontextprotocol/clientInfo`). 서버도 각 응답 `_meta`에 `io.modelcontextprotocol/serverInfo`를 담아 돌려주며, 버전 불일치 시 `UnsupportedProtocolVersionError`로 명시적 실패를 반환합니다.
- **필수 탐색 RPC `server/discover`**: 서버는 자신이 지원하는 프로토콜 버전과 기능을 알리는 `server/discover`를 반드시 구현해야 합니다. 클라이언트는 첫 호출 전 버전 선택용으로 사용하거나, `stdio` 환경에서 상대 서버가 Modern인지 Legacy인지 판별하는 프로브로 활용할 수 있습니다.
- **상태가 필요한 도구의 설계 방식**: 프로토콜 세션이 없어졌다고 해서 비즈니스 상태까지 금지된 것은 아닙니다. 장바구니나 트랜잭션처럼 여러 호출에 걸친 상태가 필요하면, 서버가 명시적 핸들(예: `basket_id`)을 발급해 도구 반환값으로 돌려주고 다음 호출에서 일반 도구 인자로 다시 받는 방식으로 전환합니다.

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

## 3. 서버 주도 요청의 재설계: MRTR (`InputRequiredResult`)

세션이 사라지면서 서버가 열린 SSE 스트림을 통해 클라이언트에게 역으로 질문하던 기존 방식(`elicitation/create`, `sampling/createMessage` 등)도 유지할 수 없게 되었습니다.

`2026-07-28`은 이를 **Multi Round-Trip Requests(MRTR, `SEP-2322`)** 패턴으로 바꿨습니다. 모든 MCP 결과 객체는 이제 **`resultType`** 필드를 필수로 가집니다.

| `resultType` 값 | 의미 | 클라이언트 동작 |
| :--- | :--- | :--- |
| **`"complete"`** | 일반 완료 응답 (구버전 서버가 필드를 생략하면 `"complete"`로 간주) | 최종 결과로 처리 |
| **`"input_required"`** | 서버가 추가 사용자 입력이나 확인을 요구하는 중간 응답(`InputRequiredResult`) | `inputRequests`를 사용자에게 표시한 뒤, 원래 요청을 `inputResponses`와 함께 재시도 |

서버 주도 요청은 이제 클라이언트의 활성 요청을 처리하는 도중에만 발생할 수 있습니다(`SEP-2260`). 배포 도구가 "어느 환경에 배포할까요?"라고 물어야 한다면, 서버는 연결을 붙잡아 두는 대신 `resultType: "input_required"`와 불투명 상태 토큰 **`requestState`**(클라이언트가 해석·수정해서는 안 되며, 서버가 서명·암호화 등으로 무결성을 검증)를 돌려주고 즉시 HTTP 요청을 종료합니다. 사용자가 답을 고르면 클라이언트가 `inputResponses`와 함께 원래 요청을 재시도하고, 로드밸런서 뒤의 **어느 서버 인스턴스든** 이어서 작업을 완료할 수 있습니다.

## 4. 전송·구독·운영 표준화: 웹 인프라와 맞물리는 4가지 변화

`2026-07-28`의 또 다른 축은 MCP 트래픽을 일반 HTTP/웹 운영 도구(게이트웨이, WAF, 캐시, OpenTelemetry)로 그대로 다룰 수 있게 만든 점입니다.

1. **HTTP GET 및 `Last-Event-ID` 재개 제거 → `subscriptions/listen` 통합**: 기존에는 일반 서버 알림용 `HTTP GET` 상시 스트림과 리소스별 `resources/subscribe`가 이원화되어 있었고, 끊긴 SSE 스트림을 이어받기 위한 `Last-Event-ID` 재전송 상태도 서버가 들고 있어야 했습니다. 신 스펙은 `HTTP GET`, `resources/subscribe`·`resources/unsubscribe`, `Last-Event-ID`(및 `ping`, `notifications/roots/list_changed`)를 모두 제거하고, 클라이언트가 원하는 변경 알림(`toolsListChanged`, `promptsListChanged`, `resourcesListChanged`, `resourceSubscriptions`)만 옵트인하는 단일 장기 POST 스트림 **`subscriptions/listen`**으로 통합했습니다(`io.modelcontextprotocol/subscriptionId`로 식별). 단, `notifications/progress`와 `notifications/message` 같은 요청 스코프 알림은 `subscriptions/listen`이 아니라 해당 요청의 응답 스트림으로 흐르며, 스트림이 끊기면 클라이언트가 새 요청 ID로 재요청합니다.
2. **게이트웨이 라우팅용 표준 헤더 (`MCP-Protocol-Version`, `Mcp-Method`, `Mcp-Name`)**: Streamable HTTP 요청은 이제 `MCP-Protocol-Version`·`Mcp-Method`를 표준 필수로 포함하며, `tools/call`·`resources/read`·`prompts/get` 요청에는 대상 이름·URI를 담은 **`Mcp-Name`** 헤더가 필수로 붙습니다(`SEP-2243`). API 게이트웨이나 WAF가 JSON 본문을 파싱하지 않고도 특정 도구 호출만 레이트 리밋을 걸거나 별도 업스트림으로 라우팅할 수 있으며, 헤더와 본문이 불일치하면 서버가 요청을 거부합니다.
3. **표준 응답 캐싱 (`ttlMs`, `cacheScope`)**: `tools/list`, `resources/read` 같은 조회 결과에 HTTP `Cache-Control`에서 착안한 `ttlMs`와 `cacheScope`가 도입되었습니다(`SEP-2549`). 연결별 목록 변형이 금지된 덕분에 클라이언트는 유효 시간 동안 불필요한 목록 재조회를 생략할 수 있습니다.
4. **W3C Trace Context와 OAuth 인가 강화**: `_meta`의 `traceparent`, `tracestate`, `baggage` 키가 공식 문서화되어(`SEP-414`) 호스트→MCP 클라이언트→MCP 서버→하위 DB까지 하나의 OpenTelemetry 스팬 트리로 추적할 수 있습니다. 원격 인가에서는 RFC 9207 발급자(issuer) 검증이 추가되었고, 동적 클라이언트 등록(DCR)에서 **CIMD(Client ID Metadata Documents)** 중심으로 전환되었습니다.

## 5. 공식 Extensions 체계와 Deprecated 3종

프로토콜 코어를 가볍게 유지하기 위해 `2026-07-28`은 **공식 Extensions 트랙(`SEP-2133`)**과 **폐기 레지스트리(`SEP-2596`)**를 정식 제도화했습니다.

- **Tasks의 공식 확장 이관 (`io.modelcontextprotocol/tasks`, `SEP-2663`)**: `2025-11-25`에서 코어 실험 기능이었던 비동기 Tasks가 독립 확장으로 이동했습니다. 블로킹 방식의 `tasks/result`와 `tasks/list`가 제거되고, 폴링 기반 `tasks/get`과 클라이언트 입력 전달용 `tasks/update`로 재설계되었으며, 서버가 요청별 옵트인 없이도 장기 작업 핸들을 반환할 수 있습니다. 또한 서버 렌더링 UI를 다루는 **MCP Apps**도 확장 생태계의 대표 축으로 자리 잡았습니다.
- **코어 기능 3종 Deprecated (`SEP-2577`, 최소 12개월 유예)**: 다음 기능은 유예 기간 동안 계속 동작하지만 신규 구현에서는 사용하지 말 것을 권장합니다.
  - **`Roots`**: 파일·디렉터리 경계는 도구 파라미터, 리소스 URI, 또는 서버 설정으로 직접 전달
  - **`Sampling`**: 서버가 클라이언트를 통해 LLM을 역호출하는 대신 LLM 제공자 API를 직접 호출
  - **`Logging`**: `logging/setLevel`이 제거되고 요청별 `_meta`의 `io.modelcontextprotocol/logLevel`로 전환되었으며(미지정 요청에는 `notifications/message` 전송 금지), 기능 자체도 `stdio`는 `stderr`, 원격 서버는 **OpenTelemetry** 로깅으로 대체 권장
- **구 `HTTP+SSE` 전송의 단축 제거 일정**: `2025-03-26`부터 이미 폐기 예고된 `HTTP+SSE` 전송은 `SEP-2577`(12개월 유예)과 별도로 `SEP-2596` 전환 규정에 따른 단축 제거 일정이 적용됩니다.

## 6. Legacy ↔ Modern 공존(Dual-Era)과 실무 전환 체크리스트

> **Legacy(`<= 2025-11-25`)와 Modern(`2026-07-28`)은 프로토콜 세대가 달라 직접 호환되지 않습니다.** 다만 공식 발표대로 기존 Legacy 서버와 클라이언트가 당장 깨지는 것은 아니며, 전환기에는 **Dual-Era(이중 세대) 공존 전략**으로 점진 이행하는 것이 정석입니다.
{: .prompt-warning }

- [ ] **도구 목록의 연결 독립성 확보**: `tools/list`나 `resources/list`가 세션 상태에 따라 다르게 반환되는 로직이 있다면 제거하고, `ttlMs`/`cacheScope` 캐시 정책을 정의합니다.
- [ ] **세션 상태를 명시적 핸들로 전환**: 여러 도구 호출에 걸친 상태(예: 임시 장바구니, 초안 ID)는 `Mcp-Session-Id` 대신 서버가 발급한 식별자 인자로 주고받도록 설계합니다.
- [ ] **Elicitation · 장기 작업 분리**: 중간 사용자 입력이 필요하면 MRTR(`InputRequiredResult`)로, 수십 초 이상 걸리는 작업은 `io.modelcontextprotocol/tasks` 확장으로 분리합니다.
- [ ] **클라이언트/서버 점진 전환**: `stdio` 클라이언트는 `server/discover` 프로브로 세대를 판별하고, 원격 HTTP 서버는 기존 Legacy 엔드포인트를 유지하면서 Modern 엔드포인트를 병행 운영합니다.

Spring Boot와 Spring AI 환경에서 이 `2026-07-28` Modern 프로토콜(`protocol: MODERN`, `request-state-secret`, `client-scope: PER_REQUEST`, `2.1.1` Modern STDIO)을 실제 코드와 YAML로 적용하는 방법은 [Spring AI 2.1 Session API와 Stateless MCP 마이그레이션 가이드](/posts/spring-ai-2-1-session-api-stateless-mcp-migration/)에서 이어서 확인할 수 있습니다.

### 참고 자료

{% linkpreview "https://modelcontextprotocol.io/specification/2026-07-28/changelog" %}

{% linkpreview "https://blog.modelcontextprotocol.io/posts/2026-07-28/" %}

{% linkpreview "https://modelcontextprotocol.io/specification/2026-07-28/basic/versioning" %}
