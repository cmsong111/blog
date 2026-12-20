---
title: "JSON-RPC 2.0과 gRPC, REST API의 구조적 차이와 선택 기준"
description: "LSP와 MCP의 기반 프로토콜인 JSON-RPC 2.0의 메시지 구조를 분석하고, gRPC(Protobuf·HTTP/2) 및 REST API(리소스·캐싱)와의 핵심 차이와 실무 선택 기준을 비교합니다."
date: 2026-08-01 12:00:00 +0900
tags: [rest-api, json, networking, architecture]
alt_url: /en/posts/json-rpc-vs-grpc-vs-rest-api/
mermaid: true
---

> 웹 백엔드 개발에서는 REST API와 gRPC가 익숙하지만, IDE 언어 서버([LSP](/posts/lsp-base-protocol-lifecycle-capabilities/))나 AI 에이전트 프로토콜([Stateless MCP](/posts/mcp-2026-07-28-stateless-modern-architecture/))을 들여다보면 어김없이 **JSON-RPC 2.0**이 등장합니다. 같은 RPC 계열인 gRPC와 무엇이 다르고, 같은 JSON을 쓰는 REST API와는 어떤 구조적 차별점이 있는지 프로토콜 설계 관점에서 정리합니다.

> 본 문서는 **JSON-RPC 2.0 Specification**, **gRPC over HTTP/2**, **RFC 9110(HTTP Semantics)** 공식 명세를 기준으로 작성했습니다. 본문의 메시지·`.proto` 예시는 프로토콜 구조 비교를 위한 개념 예시입니다.
{: .prompt-info }

## 1. JSON-RPC 2.0이란 무엇인가: 전송에 묶이지 않는 경량 RPC

**JSON-RPC 2.0**은 JSON 형식으로 원격 프로시저(함수)를 호출하기 위한 초경량 규격입니다. 핵심 철학은 단 두 가지입니다.

1. **함수 호출 모델**: URL 경로와 HTTP 메서드로 리소스를 표현하는 대신, 요청 본문에 실행할 함수 이름(`method`)과 인자(`params`)를 명시합니다.
2. **전송 계층 독립성(Transport-Agnostic)**: 명세 자체가 HTTP에 묶여 있지 않습니다. `stdin`/`stdout` 파이프, TCP 소켓, WebSocket, HTTP POST 등 바이트 스트림이나 메시지를 주고받을 수 있는 곳이라면 어디에든 똑같은 JSON 페이로드를 얹을 수 있습니다.

JSON-RPC 2.0의 메시지 구조는 **요청(Request)**, **응답(Response)**, **알림(Notification)** 세 가지뿐입니다.

```jsonc
// 1. 요청 (Request): id가 있으면 반드시 응답을 기대함
{
  "jsonrpc": "2.0",
  "id": 1,
  "method": "orders.cancel",
  "params": { "orderId": "ORD-1002", "reason": "고객 요청" }
}

// 2. 성공 응답 (Response): result 또는 error 중 하나만 포함
{
  "jsonrpc": "2.0",
  "id": 1,
  "result": { "status": "CANCELED", "refundId": "RF-8821" }
}

// 3. 단방향 알림 (Notification): id를 생략하면 서버는 응답을 보내지 않음
{
  "jsonrpc": "2.0",
  "method": "notifications/progress",
  "params": { "percent": 60 }
}
```

오류가 발생하면 `result` 대신 `error` 객체(`code`, `message`, 선택적 `data`)를 반환하며, 파싱 실패 등으로 요청의 `id`를 식별할 수 없을 때는 `"id": null`로 응답합니다. 규격에는 `-32700`(Parse error), `-32600`(Invalid Request), `-32601`(Method not found), `-32602`(Invalid params), `-32603`(Internal error) 5개 표준 에러 코드와 구현체 전용 서버 에러 대역(`-32000`~`-32099`)이 예약되어 있습니다.

## 2. REST API vs JSON-RPC 2.0 vs gRPC 한눈에 비교

세 프로토콜은 "무엇을 중심으로 API를 모델링하는가"와 "어디까지 전송 계층에 결합되는가"에서 명확히 갈립니다.

```mermaid
flowchart TD
    B["REST API (HTTP URL + Verb + JSON)"] --> E["Public Web & Cacheable CRUD"]
    C["JSON-RPC 2.0 (Transport-Agnostic + method)"] --> F["Local stdio / LSP / MCP / Action RPC"]
    D["gRPC (HTTP/2 + Protobuf Binary)"] --> G["Internal High-Throughput & Streaming"]
```

| 비교 항목 | REST API | JSON-RPC 2.0 | gRPC |
| :--- | :--- | :--- | :--- |
| **설계 모델** | 리소스(명사) + HTTP 메서드 | 프로시저/함수(동사) 호출 | 프로시저/함수(동사) 호출 |
| **페이로드 포맷** | 주로 JSON (텍스트) | JSON (텍스트) | **Protocol Buffers (바이너리)** |
| **전송 계층** | HTTP/1.1 · HTTP/2 · HTTP/3 | **무관** (`stdio`, HTTP, WebSocket 등) | **HTTP/2 고정** |
| **스키마 · 계약** | OpenAPI (선택) | JSON Schema 등 (선택) | **`.proto` IDL 필수 (코드 생성)** |
| **에러 표현** | HTTP 상태 코드 (`404`, `409` 등) | 본문 `error` 객체 (`-32601` 등) | gRPC 상태 코드 (`NOT_FOUND` 등) |
| **스트리밍** | SSE · WebSocket 별도 조합 | 전송 계층에 위임 | **네이티브 양방향 스트리밍** |
| **가독성 · 디버깅** | 매우 높음 (`curl`, 브라우저) | 매우 높음 (`curl`, 터미널 파이프) | 낮음 (`grpcurl`, 디코더 필요) |

## 3. JSON-RPC vs gRPC: 같은 RPC인데 무엇이 다른가

JSON-RPC와 gRPC는 모두 "리소스 CRUD가 아니라 원격 함수를 호출한다"는 공통점을 갖지만, 설계 목표가 정반대입니다. gRPC는 **내부 분산 시스템의 최대 처리량과 엄격한 타입 계약**을, JSON-RPC는 **최소 진입 장벽과 전송 독립성**을 최우선으로 둡니다.

### 1) 텍스트 JSON vs 바이너리 Protobuf (코드 생성 비용)

gRPC는 `.proto` 파일에 서비스와 메시지를 선언하고 `protoc`로 언어별 스텁 코드를 생성합니다. 필드 이름이 숫자인 태그 번호(`1`, `2`)로 인코딩되어 페이로드가 작고 직렬화 속도가 빠릅니다.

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

반면 JSON-RPC는 스텁 생성 과정이 전혀 필요 없습니다. JSON 객체 하나만 조립해 보내면 끝이므로 Python, Node.js, Go, Rust, Java 등 언어 생태계가 제각각인 환경에서 누구나 몇 줄만으로 클라이언트를 붙일 수 있습니다. 대신 대용량 트래픽에서는 JSON 파싱 CPU 비용과 텍스트 페이로드 크기가 gRPC보다 불리합니다.

### 2) HTTP/2 고정 + 네이티브 스트리밍 vs 전송 계층 자유도

gRPC는 [HTTP/2](/posts/http-1-1-to-http-2-and-http-3-quic-evolution/)의 바이너리 프레이밍, 헤더 압축(HPACK), 단일 TCP 연결 멀티플렉싱을 전제로 설계되었습니다. 덕분에 클라이언트 스트리밍, 서버 스트리밍, 양방향 스트리밍이 프로토콜 수준에서 기본 제공됩니다. 다만 브라우저가 HTTP/2 프레임과 트레일러(Trailers)를 직접 제어할 수 없어 웹 프런트엔드에서는 `gRPC-Web` 프록시가 필요하며, 로컬 자식 프로세스(`stdio`) 통신에도 적합하지 않습니다.

JSON-RPC는 반대로 스트리밍이나 다중화 기능을 스스로 정의하지 않는 대신, **전송 계층을 자유롭게 갈아 끼울 수 있습니다**. 로컬에서는 `stdio` 파이프로, 원격에서는 HTTP POST나 WebSocket으로 옮겨도 상위 JSON-RPC 메시지 처리 로직을 거의 그대로 유지합니다.

## 4. JSON-RPC vs REST API: 같은 JSON인데 무엇이 다른가

실무에서 JSON-RPC를 처음 볼 때 가장 많이 나오는 질문은 "어차피 JSON을 HTTP로 보낼 거면 그냥 REST API를 쓰면 되지 않나?"입니다. 두 방식은 **URL 설계, HTTP 캐싱, 에러 처리, 알림 모델**에서 뚜렷한 차이를 보입니다.

### 1) 명사(리소스) 중심 vs 동사(행위) 중심

REST는 `/orders/1002`라는 리소스 식별자에 `GET`·`PUT`·`PATCH`·`DELETE` 메서드를 결합합니다. CRUD 중심 도메인에서는 직관적이지만, "인보이스 승인", "코드 심볼 정의로 이동", "결제 취소 및 환불"처럼 상태 전이나 복합 동작이 많아지면 결국 `POST /orders/1002/cancel` 같은 RPC성 엔드포인트가 늘어나게 됩니다. JSON-RPC는 처음부터 단일 엔드포인트(`POST /rpc` 또는 `POST /mcp`)에 `method: "orders.cancel"`을 전달하므로 동사형 명령을 억지 리소스로 포장할 필요가 없습니다.

### 2) HTTP 캐싱과 게이트웨이 라우팅

REST의 가장 큰 실무 강점은 **HTTP 인프라의 표준 기능을 공짜로 쓴다**는 점입니다. `GET /products/42` 요청은 [Cache-Control과 ETag](/posts/http-caching-cache-control-etag-conditional-requests/)만으로 브라우저·CDN·리버스 프록시 캐시가 즉시 동작하며, API 게이트웨이나 WAF도 URL 경로만 보고 라우팅·레이트 리밋·접근 제어를 걸 수 있습니다.

반면 JSON-RPC over HTTP는 거의 모든 요청이 `POST /rpc` 하나로 들어오기 때문에 다음 제약이 생깁니다.

- **HTTP 기본 캐시 불가**: `POST` 요청은 기본적으로(by default) HTTP 캐시 대상이 아니므로 애플리케이션이나 프로토콜 차원에서 별도 캐시 규칙을 두어야 합니다.
- **본문 파싱 없는 라우팅 불가**: URL만 봐서는 `orders.get`인지 `orders.delete`인지 알 수 없어, 게이트웨이에서 메서드별 제한을 걸려면 JSON 본문을 파싱해야 합니다.

실제로 최신 **`MCP 2026-07-28`** 스펙이 HTTP 요청에 `Mcp-Method`·`Mcp-Name` 헤더를 도입하고 목록·조회 응답(`tools/list`, `resources/read` 등)에 `ttlMs`·`cacheScope` 캐시 힌트를 추가한 것도, 바로 이 JSON-RPC over HTTP의 태생적 약점을 보완하기 위한 설계입니다.

### 3) 에러 표현과 단방향 알림(Notification)

REST는 `400 Bad Request`, `404 Not Found`, `409 Conflict`, `429 Too Many Requests`처럼 HTTP 상태 코드로 처리 결과를 전달합니다. 반면 JSON-RPC는 전송 계층에 독립적이기 때문에 HTTP 응답 자체는 `200 OK`를 내려보내고 본문 안에 `"error": { "code": -32602, "message": "Invalid params" }`를 담는 경우가 흔합니다. HTTP 모니터링 도구가 상태 코드 `5xx`만 감시하고 있으면 JSON-RPC 내부 에러를 놓칠 수 있으므로 별도 메트릭 계측이 필요합니다.

대신 JSON-RPC는 요청에서 `id`를 생략하는 것만으로 **응답 없는 단방향 Notification**을 표현할 수 있어, 진행률 보고나 변경 알림처럼 양방향 이벤트가 섞이는 프로토콜에서 REST보다 훨씬 간결합니다.

## 5. 왜 LSP와 MCP는 REST나 gRPC 대신 JSON-RPC 2.0을 택했는가

개발 생태계의 대표 표준인 LSP(Language Server Protocol)와 MCP(Model Context Protocol)가 모두 JSON-RPC 2.0을 선택한 이유는 우연이 아닙니다.

1. **로컬 프로세스(`stdio`) 최우선 지원**: 에디터(VS Code)나 데스크톱 AI 클라이언트(Claude Desktop)는 언어 서버·도구 서버를 로컬 자식 프로세스로 띄워 `stdin`/`stdout`으로 통신합니다. HTTP를 전제로 한 REST나 HTTP/2가 필수인 gRPC는 로컬 파이프 통신에 불필요한 포트·네트워크 오버헤드를 끌고 들어옵니다.
2. **다국어 생태계의 낮은 구현 장벽**: 수천 개의 써드파티 언어 서버와 MCP 서버가 Python, TypeScript, Go, Java, Rust로 쏟아져 나오는 환경에서 `.proto` 컴파일 체인을 강제하면 진입 장벽이 급격히 올라갑니다. JSON-RPC는 표준 JSON 파서만으로 100줄 안에 서버를 만들 수 있습니다.
3. **도구 호출과 이벤트 알림의 자연스러운 공존**: `tools/call`, `textDocument/definition` 같은 전형적인 동사형 명령과 `notifications/progress` 같은 단방향 알림을 하나의 단순한 프레임으로 처리할 수 있습니다.

## 6. 실무 프로토콜 선택 기준과 체크리스트

| 상황 | 권장 프로토콜 | 핵심 이유 |
| :--- | :--- | :--- |
| **외부 공개 API · 웹/모바일 백엔드 · CRUD 중심** | **REST API** | CDN·브라우저 캐싱, 직관적인 HTTP 상태 코드, OpenAPI 생태계 |
| **내부 마이크로서비스 간 고성능 호출 · 양방향 스트리밍** | **gRPC** | Protobuf 바이너리 효율, HTTP/2 멀티플렉싱, `.proto` 컴파일 타임 계약 |
| **로컬 `stdio` 플러그인 · AI 도구/에디터 프로토콜 · 동사형 명령 API** | **JSON-RPC 2.0** | 전송 계층 독립성, 코드 생성 불필요, Notification 지원, 높은 디버깅 가독성 |

> **JSON-RPC over HTTP를 운영 환경에 올릴 때 주의할 점**: 모든 호출이 단일 `POST` 엔드포인트에 모이므로, HTTP 상태 코드 `200 OK` 안의 `error` 필드를 반드시 로깅·알람에 연동하고, 게이트웨이 계층에서 메서드별 레이트 리밋이나 인증 경계를 어떻게 분리할지(`Mcp-Method` 같은 커스텀 헤더 도입 등) 미리 설계해야 합니다.
{: .prompt-warning }

- [ ] **전송 환경 확인**: `stdio`·WebSocket·HTTP를 오가야 하면 JSON-RPC 2.0, 내부 HTTP/2 서비스 간 초저지연 통신이면 gRPC, 브라우저·CDN 친화적 웹 API면 REST를 선택했는가?
- [ ] **도메인 성격 구분**: 리소스 상태 조회·캐싱이 핵심이면 REST, 동사형 명령 실행과 단방향 알림이 중심이면 RPC 계열(JSON-RPC 또는 gRPC)이 더 자연스러운가?
- [ ] **운영 관측성 설계**: JSON-RPC over HTTP 도입 시 `200 OK` 본문 내 `error` 코드 모니터링과 메서드 단위 접근 제어 전략을 마련했는가?
- [ ] **스키마 검증 보완**: JSON-RPC의 유연함 때문에 런타임 계약이 깨지지 않도록 JSON Schema 검증과 버전 협상 규칙을 함께 두었는가?

### 참고 자료

{% linkpreview "https://www.jsonrpc.org/specification" %}

{% linkpreview "https://grpc.io/docs/what-is-grpc/introduction/" %}

{% linkpreview "https://datatracker.ietf.org/doc/html/rfc9110" %}

{% linkpreview "https://blog.modelcontextprotocol.io/posts/2026-07-28/" %}
