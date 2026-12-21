---
title: "MCP 핵심 프리미티브 Tools, Resources, Prompts의 역할과 차이"
description: "MCP 서버의 3대 핵심 요소인 Tools(동적 실행), Resources(URI 읽기 전용 데이터·구독), Prompts(재사용 템플릿)의 역할 차이와 JSON-RPC 페이로드, 설계 기준을 비교합니다."
date: 2025-12-01 12:00:00 +0900
tags: [ai, mcp, tool-calling, prompt-engineering]
alt_url: /en/posts/mcp-primitives-tools-resources-prompts/
mermaid: true
---

> Model Context Protocol(MCP)을 처음 접하면 "도구(Tools), 데이터(Resources), 프롬프트(Prompts)를 왜 굳이 세 가지로 나누었을까?"라는 의문이 듭니다. 모든 외부 연동을 단일 함수로 포장하면 읽기 전용 조회와 상태 변경 작업의 보안 경계가 흐려지고 불필요한 LLM 왕복이 늘어납니다. 이 글에서는 MCP 3대 프리미티브의 제어 주체, JSON-RPC 2.0 페이로드, 그리고 Tool 대신 Resource나 Prompt를 선택해야 하는 실무 기준을 정리합니다.

> **스펙 버전 안내 (`2024-11-05`~`2025-11-25` Legacy 기준)**: Tools·Resources·Prompts 3대 프리미티브의 역할 분담은 최신 스펙에서도 그대로 유지됩니다. 다만 본문의 `resources/subscribe`는 최신 **`2026-07-28`** 스펙에서 `subscriptions/listen`으로 통합되었고 모든 응답에 `resultType`과 캐시 힌트(`ttlMs`/`cacheScope`)가 추가되었습니다. 최신 변경점은 [Stateless MCP(2026-07-28) 아키텍처 분석](/posts/mcp-2026-07-28-stateless-modern-architecture/)을 참고하세요.
{: .prompt-info }

---

## 1. 3대 프리미티브의 역할 분담과 비교

[Host-Client-Server 아키텍처](/posts/model-context-protocol-mcp-architecture/) 위에서 MCP 서버는 **Tools**, **Resources**, **Prompts**라는 세 가지 프리미티브(Primitives)로 기능을 노출합니다.

```mermaid
flowchart TD
    User["사용자 (Human)"] -->|"1. 템플릿 선택"| P["Prompts (워크플로우 템플릿)"]
    P -->|"지침 조립"| App["Host Application"]
    App -->|"2. URI 데이터 첨부"| R["Resources (읽기 전용 데이터)"]
    App -->|"통합 컨텍스트 전달"| LLM["LLM Engine"]
    LLM -->|"3. 자율 판단 후 실행"| T["Tools (부수 효과 행동)"]
```

세 프리미티브는 **누가 호출을 결정하는가(제어 주체)**, **시스템 상태를 변경하는가(부수 효과)**, **호스트 UI에 어떻게 노출되는가**에서 명확히 구분됩니다.

| 구분 | Tools (도구) | Resources (자원) | Prompts (프롬프트) |
| :--- | :--- | :--- | :--- |
| **제어 주체** | **모델(Model)**이 자율 판단 | **호스트 / 사용자**가 명시적 첨부 | **사용자(User)**가 명시적 선택 |
| **부수 효과** | **있음** (DB 수정, 환불, 알림 발송) | **없음** (읽기 전용, 멱등·안전) | **없음** (메시지 템플릿 조립) |
| **식별 체계** | 고유 함수 이름 (`name`) | RFC 3986 URI (`file://`, `postgres://`) | 고유 템플릿 이름 (`name`) |
| **호스트 UX** | [HITL 사용자 승인](/posts/human-in-the-loop-hitl-and-agent-safety/) 게이트 권장 | 백그라운드 프리페치·실시간 구독 | 슬래시 커맨드(`/`) 또는 메뉴 |
| **대표 예시** | `cancel_order`, `send_slack` | `file:///var/log/app.log`, DB 스키마 | `/code-review`, `/incident-triage` |

---

## 2. Tools: 모델이 주도하는 동적 실행과 부수 효과

**Tools**는 LLM이 문제를 해결하는 도중 외부 시스템과 상호작용하기 위해 스스로 호출을 결정하는 **행동(Action) 프리미티브**입니다. 데이터베이스 레코드 변경, 결제 취소, 외부 API 쓰기처럼 영구적인 부수 효과(Side Effect)를 일으킬 수 있으므로 호스트 측 허용 목록(Allowlist), 감사 로그, 사용자 확인 절차가 필수입니다.

서버 측에서는 `tools/call` 핸들러에 들어온 `arguments`를 `inputSchema`와 비즈니스 규칙으로 다시 검증해야 합니다. 존재하지 않는 주문 번호나 이미 취소된 주문처럼 도메인 예외가 발생했을 때는 JSON-RPC 프로토콜 레벨의 `error`로 연결 오류처럼 처리하지 말고, `result.isError: true`와 함께 모델이 해석할 수 있는 구체적 사유를 `content`에 담아 반환해야 다음 턴에서 복구할 수 있습니다.

### 도구 목록 조회 (`tools/list`)

초기화 핸드셰이크가 끝나면 클라이언트는 서버가 제공하는 도구 목록과 JSON Schema 기반 `inputSchema`를 조회합니다.

```json
{
  "jsonrpc": "2.0",
  "id": 10,
  "method": "tools/list",
  "params": {}
}
```

```json
{
  "jsonrpc": "2.0",
  "id": 10,
  "result": {
    "tools": [
      {
        "name": "cancel_order",
        "description": "지정한 주문 번호의 결제를 취소하고 환불을 접수합니다.",
        "inputSchema": {
          "type": "object",
          "properties": {
            "orderId": {
              "type": "string",
              "description": "취소할 주문 고유 식별자"
            },
            "reason": {
              "type": "string",
              "description": "취소 및 환불 사유"
            }
          },
          "required": ["orderId", "reason"]
        }
      }
    ]
  }
}
```

### 도구 실행 요청 (`tools/call`)

모델이 `cancel_order` 호출을 결정하면 클라이언트가 JSON-RPC 요청으로 전달하고, 서버는 실행 결과와 `isError` 플래그를 반환합니다.

```json
{
  "jsonrpc": "2.0",
  "id": 11,
  "method": "tools/call",
  "params": {
    "name": "cancel_order",
    "arguments": {
      "orderId": "ORD-20251124-001",
      "reason": "고객 변심에 의한 즉시 취소"
    }
  }
}
```

```json
{
  "jsonrpc": "2.0",
  "id": 11,
  "result": {
    "content": [
      {
        "type": "text",
        "text": "주문번호 ORD-20251124-001의 취소 처리가 완료되었습니다. (환불 승인 번호: RF-8821)"
      }
    ],
    "isError": false
  }
}
```

---

## 3. Resources: URI 기반 읽기 전용 데이터와 실시간 구독

**Resources**는 소스 파일, SQL 스키마, 에러 로그, OpenAPI 명세처럼 호스트나 모델이 참조할 수 있는 **읽기 전용 데이터 소스**입니다. 모든 리소스는 RFC 3986 표준 URI(예: `postgres://production-db/tables/orders/schema`, `file:///workspace/README.md`)로 식별됩니다.

리소스 읽기는 시스템 상태를 바꾸지 않는 안전한(Safe & Idempotent) 연산이므로, 호스트가 매번 사용자 승인을 묻지 않고 백그라운드에서 미리 읽어 컨텍스트에 첨부할 수 있습니다.

데이터가 테이블이나 로그 파티션처럼 동적으로 늘어나는 경우에는 모든 항목을 `resources/list`에 나열하는 대신 **Resource Templates**(RFC 6570 URI 템플릿, 예: `postgres://production-db/tables/{table}/schema`)를 노출합니다. 클라이언트가 필요한 식별자만 채워 `resources/read`를 호출하므로 목록 응답이 비대해지는 문제를 피할 수 있습니다.

### 리소스 조회 (`resources/read`)

```json
{
  "jsonrpc": "2.0",
  "id": 20,
  "method": "resources/read",
  "params": {
    "uri": "postgres://production-db/tables/orders/schema"
  }
}
```

서버는 MIME 타입과 함께 텍스트(`text`) 또는 base64 인코딩 바이너리(`blob`)를 응답합니다.

```json
{
  "jsonrpc": "2.0",
  "id": 20,
  "result": {
    "contents": [
      {
        "uri": "postgres://production-db/tables/orders/schema",
        "mimeType": "application/sql",
        "text": "CREATE TABLE orders (\n  order_id VARCHAR(32) PRIMARY KEY,\n  customer_id VARCHAR(32) NOT NULL,\n  total_amount NUMERIC(12, 2) NOT NULL,\n  status VARCHAR(20) NOT NULL,\n  created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()\n);"
      }
    ]
  }
}
```

### 변경 구독 및 알림 (`resources/subscribe`)

정적 함수 반환값과 달리 리소스는 원본 데이터가 갱신될 때 서버가 클라이언트로 알림을 밀어주는 구독 모델을 지원합니다. 실시간 에러 로그나 모니터링 지표를 추적할 때 유용합니다.

```json
{
  "jsonrpc": "2.0",
  "id": 21,
  "method": "resources/subscribe",
  "params": {
    "uri": "log://server/errors/today"
  }
}
```

신규 에러가 기록되면 서버가 단방향 알림(`notifications/resources/updated`)을 보내 호스트가 컨텍스트를 최신 상태로 다시 읽도록 유도합니다.

```json
{
  "jsonrpc": "2.0",
  "method": "notifications/resources/updated",
  "params": {
    "uri": "log://server/errors/today"
  }
}
```

---

## 4. Prompts: 사용자 주도의 재사용 가능한 워크플로우 템플릿

**Prompts**는 서버 개발팀이 사전에 설계해 둔 **매개변수화(Parameterized)된 대화·워크플로우 템플릿**입니다. LLM이 임의로 고르는 것이 아니라 사용자가 호스트 UI의 슬래시 커맨드(`/incident-triage`, `/code-review`)나 메뉴에서 직접 선택해 실행합니다.

프롬프트 템플릿은 `prompts/list`로 이름·설명·필수 인자 메타데이터를 먼저 광고한 뒤, 사용자가 선택할 때 `prompts/get`으로 완성된 메시지를 조립합니다. 템플릿 내부에 필요한 Resource URI 참조를 함께 바인딩할 수 있어, 팀원마다 서로 다른 지침이나 오래된 로그 경로를 붙여 넣는 편차를 줄이고 일관된 분석 컨텍스트를 보장합니다.

### 프롬프트 템플릿 가져오기 (`prompts/get`)

```json
{
  "jsonrpc": "2.0",
  "id": 30,
  "method": "prompts/get",
  "params": {
    "name": "incident-triage",
    "arguments": {
      "ticketId": "INC-9942",
      "severity": "CRITICAL"
    }
  }
}
```

서버는 입력 인자를 채워 넣어 바로 LLM에 전달할 수 있는 `messages` 배열로 렌더링해 반환합니다.

```json
{
  "jsonrpc": "2.0",
  "id": 30,
  "result": {
    "description": "장애 티켓 분석 및 초동 조치 가이드 템플릿",
    "messages": [
      {
        "role": "user",
        "content": {
          "type": "text",
          "text": "현재 발생한 심각도 CRITICAL 등급의 장애 티켓(INC-9942)을 분석합니다. 아래 제공된 시스템 리소스와 진단 도구를 활용하여 원인을 진단하고 즉각적인 조치 방안을 제시하세요."
        }
      }
    ]
  }
}
```

---

## 5. 실무 결합 시나리오와 안티패턴·선택 기준

프로덕션 환경에서는 세 프리미티브가 하나의 워크플로우 안에서 맞물려 동작합니다. 예를 들어 운영 엔지니어가 사내 장애 대응 MCP 서버로 DB 커넥션 풀 고갈을 처리하는 흐름은 다음과 같습니다.

```mermaid
sequenceDiagram
    autonumber
    actor Engineer as 운영 엔지니어
    participant Host as Host (MCP Client)
    participant Server as MCP Server
    participant LLM as LLM Engine

    Engineer->>Host: /incident-triage (INC-9942)
    Host->>Server: prompts/get + resources/read
    Server-->>Host: 대응 템플릿 + 장애 로그 반환
    Host->>LLM: 지침과 로그 컨텍스트 전달
    LLM-->>Host: Tool 요청: scale_connection_pool(50)
    Host->>Engineer: 상태 변경 승인 요청 (HITL)
    Engineer-->>Host: 승인
    Host->>Server: tools/call 실행
    Server-->>Host: 성공 응답 -> 최종 리포트 반환
```

### 언제 Tool 대신 Resource·Prompt를 써야 하는가

Function Calling에 익숙하면 모든 엔드포인트를 Tool로 만들어 버리는 실수를 하기 쉽습니다. 그러나 읽기 전용 스키마 조회까지 Tool로 노출하면 모델이 매번 도구를 탐색·호출하는 데 불필요한 왕복과 토큰을 쓰게 되고, 반대로 상태 변경을 Resource에 섞으면 호스트의 자동 프리페치가 데이터 변조를 일으킬 수 있습니다. 아래 기준표로 안티패턴을 피하고 올바른 프리미티브를 선택합니다.

| 요구 사항 | 흔한 안티패턴 | 권장 프리미티브 | 이유 |
| :--- | :--- | :--- | :--- |
| DB 스키마·설정 파일·로그 조회 | `get_schema()` Tool로 노출 | **Resource** | 호스트가 사전 첨부 가능해 LLM 왕복과 토큰을 절약하고 승인 팝업 불필요 |
| 팀 공용 장애 대응·코드 리뷰 절차 | 개인 채팅창에 프롬프트 복붙 | **Prompt** | Git으로 버전 관리되는 중앙 템플릿을 슬래시 커맨드로 표준화 |
| 모델이 검색어·필터를 동적 조합하는 조회 | 억지로 정적 URI Resource화 | **Tool** | 실행 시점의 동적 파라미터 추론이 필요하면 Tool이 적합 |
| DB 수정·환불·인프라 스케일링 | Resource 읽기에 부수 효과 숨김 | **Tool (+ HITL)** | 상태 변경은 반드시 Tool로 격리해 승인 게이트와 감사 로그 적용 |

> **운영 함정: 클라이언트 지원 기능(Capabilities) 불일치와 Resource 부수 효과**  
> 현재 생태계의 일부 MCP 클라이언트는 `tools/call`만 지원하고 `resources/subscribe`나 `prompts/get` UI를 제공하지 않습니다. 서버를 설계하기 전에 대상 호스트가 `initialize` 응답에서 어떤 `capabilities`를 지원하는지 반드시 확인해야 합니다. 또한 `resources/read` 핸들러 내부에 상태 변경 로직(예: 조회 카운트 증가, 캐시 강제 리셋)을 넣으면 호스트의 자동 프리페치가 예기치 않은 부수 효과를 일으키므로 엄격히 금지해야 합니다.
{: .prompt-warning }

---

## 6. 정리 및 설계 체크리스트

MCP의 3대 프리미티브 분리는 단순한 분류 체계가 아니라 **보안 경계(읽기 vs 쓰기)**, **왕복 효율(사전 첨부 vs 모델 호출)**, **지침 거버넌스(중앙 템플릿)**를 프로토콜 수준에서 강제하는 설계 장치입니다.

MCP 서버의 인터페이스를 설계할 때 아래 항목을 점검해 보시기 바랍니다.

- [ ] 상태를 변경하거나 모델이 동적 파라미터를 추론해야 하는 기능만 `Tools`로 정의했는가?
- [ ] URI로 식별 가능한 정적·읽기 전용 컨텍스트(스키마, 로그, 설정)를 부수 효과 없는 `Resources`로 분리했는가?
- [ ] 팀 전체가 반복 사용하는 리뷰·장애 대응 워크플로우를 매개변수화된 `Prompts` 템플릿으로 중앙화했는가?
- [ ] 연결 대상 호스트가 `resources`, `prompts`, `subscribe` 기능을 실제로 지원하는지 `capabilities`를 사전 검증했는가?

### 참고 자료

- Model Context Protocol 공식 문서:
  {% linkpreview "https://modelcontextprotocol.io/introduction" %}
- Model Context Protocol 공식 명세 저장소 (GitHub):
  {% linkpreview "https://github.com/modelcontextprotocol/specification" %}
- RFC 3986 — Uniform Resource Identifier (URI) Generic Syntax:
  {% linkpreview "https://www.rfc-editor.org/rfc/rfc3986" %}
