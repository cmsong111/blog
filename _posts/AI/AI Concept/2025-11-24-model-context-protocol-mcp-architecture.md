---
title: "Model Context Protocol(MCP) 아키텍처와 JSON-RPC 통신 구조"
description: "LLM과 외부 시스템 결합도를 N×M에서 N+M으로 낮추는 MCP의 배경, Host-Client-Server 구조, stdio·SSE 전송 계층, JSON-RPC 2.0 라이프사이클을 분석합니다."
date: 2025-11-24 12:00:00 +0900
tags: [ai, mcp, architecture]
alt_url: /en/posts/model-context-protocol-mcp-architecture/
mermaid: true
---

> LLM이 외부 시스템과 상호작용하는 도구 연동 방식은 클라이언트와 모델 제공자마다 파편화되어 N×M 결합 복잡도를 만들어냈습니다. **Model Context Protocol(MCP)**은 개발 도구의 언어 서버 프로토콜(LSP)처럼 AI 호스트와 컨텍스트 제공자 사이의 통신 규격을 개방형 표준으로 통일합니다. 이 글에서는 MCP의 Host-Client-Server 3계층 책임 분리, `stdio`와 SSE 전송 계층, JSON-RPC 2.0 초기화 핸드셰이크, 그리고 실무 도입 기준을 정리합니다.

> **스펙 버전 안내 (`2024-11-05` Legacy 기준)**: 이 글은 초기 MCP 스펙(`2024-11-05`, HTTP+SSE 및 `initialize` 세션 핸드셰이크)을 기준으로 작성되었습니다. `initialize` 핸드셰이크와 `Mcp-Session-Id`가 제거되고 완전 무상태로 개편된 최신 **`2026-07-28` Modern MCP** 구조는 [Stateless MCP(2026-07-28) 아키텍처 분석](/posts/mcp-2026-07-28-stateless-modern-architecture/)에서, 프로덕션 구현 시 반드시 지켜야 할 최신 규격 항목은 [MCP 2026-07-28 필수 스펙 체크리스트](/posts/mcp-spec-mandatory-requirements-checklist/)에서 확인할 수 있습니다.
{: .prompt-info }

---

## 1. 등장 배경: N×M 파편화에서 N+M 개방형 표준으로

초기 LLM 애플리케이션에서 외부 데이터베이스를 조회하거나 사내 API를 호출하려면, 각 모델 제공자(OpenAI, Anthropic, Google)와 클라이언트 프레임워크의 규격에 맞추어 도구 어댑터를 매번 따로 작성해야 했습니다. 단일 챗봇에서는 관리할 수 있었지만 클라이언트가 늘어나면서 세 가지 병목이 드러났습니다.

1. **도구 재사용 불가**: Claude Desktop용으로 만든 PostgreSQL 조회 도구를 Cursor, VS Code, 사내 Spring Boot 백엔드 에이전트에서 재사용하려면 클라이언트마다 어댑터를 다시 구현해야 했습니다.
2. **인증·보안 로직 중복**: M개의 외부 시스템(DB, GitHub, Slack 등)에 대한 토큰 갱신과 권한 검증 코드가 N개의 AI 클라이언트마다 중복 분산되었습니다.
3. **N × M 연동 비용 폭증**: N개의 호스트와 M개의 데이터 소스를 연결하는 유지보수 비용이 N × M으로 커졌습니다.

```text
[기존 방식: N x M 개별 결합]
Claude Desktop / Cursor IDE / Spring AI App  <-- 각각 개별 어댑터 작성 -->  PostgreSQL / GitHub / Slack

[MCP 표준 도입: N + M 선형 결합]
모든 MCP 호스트  <-- 단일 JSON-RPC 표준 프로토콜 -->  각 도메인 MCP 서버
```

```mermaid
flowchart TD
    C1["Claude Desktop"] --> BUS["MCP 표준 프로토콜"]
    C2["Cursor IDE"] --> BUS
    C3["Spring AI App"] --> BUS
    BUS --> S1["MCP Server (PostgreSQL)"]
    BUS --> S2["MCP Server (GitHub)"]
```

Anthropic이 2024년 11월 공개한 **Model Context Protocol(MCP)**은 마이크로소프트의 LSP(Language Server Protocol)가 IDE와 언어 분석기를 분리한 방식과 같은 전략을 취합니다. AI 호스트와 컨텍스트 서버를 단일 JSON-RPC 프로토콜로 분리해 연동 복잡도를 N × M에서 **N + M**으로 낮추었습니다.

---

## 2. MCP 3계층 아키텍처: Host, Client, Server

MCP 런타임은 책임과 보안 경계를 명확히 나누기 위해 **Host**, **Client**, **Server**의 3계층으로 구성됩니다.

```mermaid
flowchart TD
    LLM["LLM Engine"] <--> Host["Host App (IDE / Desktop / Backend)"]
    Host --> CA["MCP Client 1"]
    Host --> CB["MCP Client 2"]
    CA <-->|"stdio (stdin/stdout)"| SL["Local MCP Server (FS, SQLite)"]
    CB <-->|"HTTP + SSE"| SR["Remote MCP Server (GitHub, Order DB)"]
```

### 1) Host (호스트)
- **역할**: 최종 사용자 인터페이스를 제공하고 LLM의 추론 루프를 총괄하는 상위 애플리케이션입니다(예: Claude Desktop, Cursor, 사내 Spring Boot 에이전트).
- **책임**:
  - LLM 모델과의 직접 통신(프롬프트 전달, 응답 수신, 추론 루프 제어).
  - 하나 이상의 MCP Client 인스턴스 생성 및 생명주기(기동·재시작·종료) 관리.
  - 보안 경계 통제: 도구 허용 목록(Allowlist) 필터링과 파괴적 호출 전 사용자 승인([HITL](/posts/human-in-the-loop-hitl-and-agent-safety/)) 강제.

### 2) Client (클라이언트)
- **역할**: 호스트 내부에서 동작하며 **단 하나의 MCP 서버와 1:1 세션**을 유지하는 프로토콜 어댑터입니다.
- **책임**:
  - 전송 계층(Transport)을 추상화해 서버와 JSON-RPC 2.0 세션을 수립.
  - 프로토콜 버전 및 기능 협상(Capability Negotiation), 도구·리소스·프롬프트 목록 동기화.
  - 모델의 도구 호출 요청을 JSON-RPC 메시지로 인코딩하고, 서버 응답을 역직렬화해 호스트에 전달.

### 3) Server (서버)
- **역할**: 특정 데이터 소스나 업무 도메인의 기능을 격리해 노출하는 경량 서비스 프로세스입니다.
- **책임**:
  - 외부에 공개할 3대 프리미티브([Tools, Resources, Prompts](/posts/mcp-primitives-tools-resources-prompts/))의 메타데이터와 JSON Schema 정의.
  - 클라이언트 요청에 따라 실제 SQL 실행, 파일 읽기, 외부 API 호출을 수행하고 표준 포맷으로 응답.
  - 호스트 UI나 LLM 내부 상태를 알 필요 없이 들어오는 JSON-RPC 요청에만 응답하는 독립 컴포넌트로 동작.

---

## 3. 전송 계층(Transport Layer): stdio vs SSE

MCP는 JSON-RPC 메시지 규격과 실제 바이트가 이동하는 전송 계층을 분리합니다. 로컬 환경과 원격 환경을 위해 두 가지 전송 방식을 표준으로 제공합니다.

| 비교 항목 | 로컬 프로세스 (`stdio`) | 원격 네트워크 (SSE / Streamable HTTP) |
| :--- | :--- | :--- |
| **통신 메커니즘** | 자식 프로세스의 `stdin` / `stdout` 파이프 | 클라이언트 송신: HTTP POST / 서버 스트리밍: SSE |
| **실행 주체** | MCP Client가 서버 바이너리를 직접 fork | 독립적인 원격 웹 서버로 상시 구동 |
| **네트워크 지연** | 거의 없음 (동일 머신 내 OS 파이프) | 네트워크 RTT, 타임아웃, 재연결 처리 필요 |
| **보안 모델** | OS 사용자 권한 및 로컬 샌드박스 정책 | HTTPS, OAuth / Bearer 토큰, mTLS |
| **적합한 사례** | 로컬 파일 탐색, Git CLI, SQLite 조회 | 사내 공용 DB, 클라우드 API, 팀 공유 마이크로서비스 |

### `stdio` 전송 방식의 운영 함정

`stdio` 모드에서는 클라이언트가 서버 프로세스를 fork한 뒤 `stdin`으로 JSON-RPC 요청을 쓰고, `stdout`에서 줄 단위로 응답을 파싱합니다.

> `stdio` 기반 MCP 서버에서 가장 흔하게 발생하는 장애는 `System.out.println`, `console.log`, Spring Boot 기본 배너 같은 일반 로그가 `stdout`으로 출력되는 경우입니다. 비정형 문자열이 `stdout`에 한 줄이라도 섞이면 클라이언트의 JSON-RPC 파서가 즉시 깨집니다. 모든 애플리케이션 로그는 반드시 표준 에러(`stderr`) 또는 파일로 리다이렉트하고 프레임워크 시작 배너를 꺼야 합니다.
{: .prompt-warning }

---

## 4. JSON-RPC 2.0 생명주기와 Initialize 핸드셰이크

MCP 클라이언트와 서버 사이의 모든 메시지는 **JSON-RPC 2.0** 규격을 따릅니다. `2024-11-05` 기준 세션에서는 실제 도구 요청을 보내기 전에 3단계 초기화 핸드셰이크로 지원 버전과 기능(Capabilities)을 협상합니다.

```mermaid
sequenceDiagram
    autonumber
    participant Client as MCP Client
    participant Server as MCP Server

    Note over Client, Server: 1. 전송 계층 연결 (stdio 또는 HTTP/SSE)

    Client->>Server: Request ("initialize")
    Note over Server: 버전 및 Capabilities 확인
    Server-->>Client: Response (protocolVersion, capabilities)

    Client->>Server: Notification ("notifications/initialized")
    Note over Client, Server: 2. 세션 초기화 완료

    Client->>Server: Request ("tools/list")
    Server-->>Client: Response (도구 목록 + 스키마)

    Client->>Server: Request ("tools/call", name, arguments)
    Server-->>Client: Response (실행 결과 content)
```

### Step 1. 연결 초기화 요청 (`initialize`)
클라이언트는 지원하는 프로토콜 버전, 클라이언트 기능, 식별 정보를 담아 `initialize` 요청을 보냅니다.

```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "method": "initialize",
  "params": {
    "protocolVersion": "2024-11-05",
    "capabilities": {
      "roots": {
        "listChanged": true
      },
      "sampling": {}
    },
    "clientInfo": {
      "name": "NamjuBlogAgent",
      "version": "1.0.0"
    }
  }
}
```

### Step 2. 서버 초기화 응답
서버는 협상된 버전과 서버 정보, 제공하는 프리미티브(Tools, Resources, Prompts) 지원 여부를 응답합니다.

```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "result": {
    "protocolVersion": "2024-11-05",
    "capabilities": {
      "tools": {
        "listChanged": true
      },
      "resources": {
        "subscribe": true,
        "listChanged": true
      },
      "prompts": {
        "listChanged": false
      }
    },
    "serverInfo": {
      "name": "enterprise-inventory-server",
      "version": "2.1.0"
    }
  }
}
```

### Step 3. 초기화 완료 선언 (`notifications/initialized`)
클라이언트는 협상이 완료되었음을 알리는 단방향 알림(Notification, `id` 없음)을 전송합니다.

```json
{
  "jsonrpc": "2.0",
  "method": "notifications/initialized",
  "params": {}
}
```

이 알림 이후부터 `tools/list`, `resources/list` 같은 실제 업무 요청을 보낼 수 있습니다. 초기화 완료 전에 다른 메서드가 들어오면 서버는 JSON-RPC 에러 코드 `-32600`(Invalid Request)을 반환해야 합니다.

---

## 5. 설계 트레이드오프와 언제 MCP를 쓰지 말아야 하는가

MCP는 프로세스·네트워크 홉, JSON-RPC 직렬화, 연결 생명주기 관리라는 운영 비용을 동반합니다. 모든 도구 호출에 MCP를 강제할 필요는 없으며, 아래 기준으로 도입 여부를 판단합니다.

| 시나리오 | MCP 도입 권장 여부 | 판단 근거 |
| :--- | :--- | :--- |
| IDE·데스크톱·백엔드 에이전트가 같은 사내 도구를 공유할 때 | 권장 | MCP 서버를 한 번만 구현해 모든 호환 호스트에 연결 가능 |
| 외부 SaaS나 사내 DB를 별도 인증 경계로 격리해 노출할 때 | 권장 | 자격 증명과 접근 제어를 호스트 앱 외부의 서버 단위로 분리 |
| 단일 Spring Boot 앱이 자기 내부 `@Service` 빈을 호출할 때 | 비권장 | 인프로세스 Function Calling이 지연 시간과 운영 복잡도 면에서 유리 |
| 마이크로서비스 간 초저지연(10ms 미만) 대량 내부 RPC | 비권장 | gRPC나 REST 사용; MCP는 LLM 컨텍스트 교환용 프로토콜 |

MCP 서버를 실제로 운영할 때는 다음 세 가지 설계 원칙을 지켜야 장애를 줄일 수 있습니다.

1. **보안 경계는 호스트에서 강제**: 외부 MCP 서버에는 상태를 변경하거나 데이터를 삭제하는 도구가 포함될 수 있습니다. 호스트에서 도구 허용 목록(Allowlist)을 필터링하고, 쓰기·삭제 도구에는 사용자 승인(HITL)을 필수로 거칩니다.
2. **비즈니스 예외는 JSON-RPC `error`가 아니라 `result.isError = true`로 반환**: 존재하지 않는 주문 번호 조회 같은 도메인 실패를 프로토콜 레벨 `error`로 던지면 클라이언트가 통신 장애로 오인할 수 있습니다. `result.isError = true`와 구체적인 텍스트 사유를 돌려줘야 모델이 원인을 읽고 다음 턴에 복구할 수 있습니다.
3. **원격 서버는 무상태(Stateless)로 설계**: 로드밸런서 뒤의 원격 HTTP/SSE 서버 내부에 대화 세션을 저장하면 수평 확장이 어려워집니다. 필요한 문맥은 모두 `tools/call` 인자로 명시 전달받는 구조로 설계합니다.

---

## 6. 정리 및 운영 체크리스트

MCP는 AI 호스트와 외부 컨텍스트 제공자 사이의 결합도를 N × M에서 N + M으로 낮추고, Host·Client·Server 3계층으로 보안과 전송 책임을 분리하는 표준 프로토콜입니다.

MCP 서버나 호스트 연동을 배포하기 전 아래 항목을 점검해 보시기 바랍니다.

- [ ] `stdio` 서버의 모든 로그를 `stderr`로 리다이렉트하고 프레임워크 시작 배너 출력을 비활성화했는가?
- [ ] `initialize` → 서버 응답 → `notifications/initialized` 3단계 완료 전 들어오는 요청을 `-32600`으로 차단하는가?
- [ ] 프로토콜 오류(JSON-RPC `error`)와 도구 실행 중 비즈니스 오류(`result.isError = true`)를 명확히 구분해 반환하는가?
- [ ] 원격 MCP 서버에 도구 허용 목록(Allowlist), 인증 헤더(`Authorization`/mTLS), 파괴적 호출 승인 절차를 적용했는가?

### 참고 자료

- Model Context Protocol 공식 문서:
  {% linkpreview "https://modelcontextprotocol.io/introduction" %}
- Model Context Protocol 공식 명세 저장소 (GitHub):
  {% linkpreview "https://github.com/modelcontextprotocol/specification" %}
- JSON-RPC 2.0 Specification:
  {% linkpreview "https://www.jsonrpc.org/specification" %}
