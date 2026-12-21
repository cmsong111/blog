---
title: "A2A v1.0 프로토콜 아키텍처와 Stateless MCP·서브에이전트 경계"
description: "A2A v1.0의 agent-card.json, TaskState, JSON-RPC·SSE 바인딩과 Stateless MCP(2026-07-28)·내부 서브에이전트 간 역할 경계를 분석합니다."
date: 2026-12-26 12:00:00 +0900
tags: [ai-agent, mcp, architecture, sse, security]
alt_url: /en/posts/a2a-v1-protocol-stateless-mcp-subagent-boundaries/
mermaid: true
---

> MCP로 에이전트와 도구를 연결한 뒤 멀티 에이전트로 확장하려 할 때 가장 먼저 부딪히는 질문은 "에이전트끼리도 MCP로 묶을 것인가, A2A를 도입할 것인가, 아니면 내부 서브에이전트로 끝낼 것인가"입니다. 이 글에서는 `a2aproject/A2A` `v1.0.1` 공식 스펙과 로컬 JSON-RPC·SSE 참조 구현 검증 결과를 바탕으로 A2A v1.0의 핵심 구조, `v0.3` 대비 변경점, Stateless MCP(`2026-07-28`)와의 역할 분담, 그리고 내부 서브에이전트와의 선택 경계를 정리합니다.

> 본 문서는 `a2aproject/A2A` **`v1.0.1`**(`specification/a2a.proto`, `docs/specification.md`)과 **MCP `2026-07-28`** 스펙을 기준으로 작성했습니다. JSON-RPC 2.0, SSE 스트리밍, HTTP Bearer `401` 인증 차단 시나리오는 Node.js `v22.23.3` 로컬 참조 서버(`127.0.0.1`)에서 실제 호출로 검증했으며, gRPC·HTTP+JSON 실서버, Webhook 콜백, OAuth 2.0 PKCE·mTLS·JWS 서명 검증은 공식 `v1.0.1` 스펙 원문 대조를 근거로 서술합니다.
{: .prompt-info }

## 1. A2A 프로토콜의 등장 배경과 AAIF 거버넌스 통합

단일 LLM 에이전트에 모든 도구와 프롬프트를 몰아넣으면 컨텍스트 오염과 도구 선택 오류가 빠르게 누적됩니다. 앞서 [복합 에이전트 시스템: Multi-Agent 오케스트레이션과 역할 분담 패턴](/posts/multi-agent-orchestration-patterns-and-delegation/)에서 Supervisor-Worker, Router, Handoff(Swarm) 패턴과 인프로세스 `AgentMessage` 구조를 정리했지만, 그 구조는 어디까지나 같은 애플리케이션 프로세스와 단일 신뢰 경계 안에서 동작하는 설계였습니다.

현실의 엔터프라이즈 환경에서는 상황이 다릅니다. 결제 도메인 팀은 Spring AI로, 데이터 분석 팀은 LangGraph로, 외부 파트너사는 Google ADK나 독자 런타임으로 각자의 에이전트를 운영합니다. 이처럼 내부 프롬프트·메모리·도구 구성을 외부에 노출할 수 없는 **불투명한(Opaque) 자율 에이전트**끼리 네트워크를 넘어 작업을 위임하고 상태를 추적하려면, 프레임워크에 종속되지 않는 공통 통신 규약이 필요합니다.

A2A(Agent2Agent) 프로토콜은 바로 이 에이전트 간 수평 협업을 표준화하기 위해 출발했으며, 2025년과 2026년을 거치며 단일 기업 프로젝트에서 중립 오픈 거버넌스 표준으로 자리 잡았습니다.

| 시점 | 마일스톤 | 아키텍처·거버넌스 의미 |
| :--- | :--- | :--- |
| **2025년 4월** | Google이 A2A 프로토콜 최초 공개 | Agent Card 기반 동적 탐색과 Task 중심 비동기 협업 모델 제안 |
| **2025년 6월** | Linux Foundation 이관 및 IBM ACP 통합 | 파편화 우려가 있던 에이전트 간 프로토콜을 단일 오픈소스 프로젝트로 통합 |
| **2026년 3월 12일** | **`v1.0.0`** 안정화 릴리스 (`2026년 5월 28일` **`v1.0.1`** 패치) | `a2a.proto` 기반 정식 스펙 확정, `v0.3`의 실험적 와이어 포맷 대대적 정비 |
| **2026년 8월** | Linux Foundation 산하 **AAIF(Agentic AI Foundation)** 합류 | 2025년 12월 창립 멤버인 MCP와 동일한 중립 거버넌스 아래 보완 관계 공식화 |

SDK 생태계 역시 2026년 하반기 기준으로 `v1.0` 스펙을 기본 지원하는 단계에 도달했습니다. 2026년 12월 20일 조회 기준으로 Python 공식 SDK인 `a2a-sdk`는 **`1.4.1`**(`requires_python >= 3.10`), TypeScript/JavaScript 공식 SDK인 `@a2a-js/sdk`는 **`1.3.0`**이 최신 안정 릴리스입니다. 두 SDK 모두 `v1.0` 와이어 포맷을 기본으로 구현하면서 기존 `v0.3` 클라이언트와의 전환을 돕는 호환 레이어와 마이그레이션 가이드를 함께 제공합니다.

다만 온라인에 남아 있는 많은 입문 자료와 예제 코드는 여전히 2025년 `v0.3` 시절의 경로(`/.well-known/agent.json`)와 메서드명(`message/send`)을 사용하고 있습니다. 실제 구현 전에 `v0.3`과 `v1.0`의 와이어 포맷 차이를 정확히 짚고 넘어가야 하는 이유입니다.

## 2. v0.3에서 v1.0으로 바뀐 와이어 포맷과 Discovery 구조

A2A `v1.0`은 단순한 기능 추가가 아니라 **Protocol Buffers(`specification/a2a.proto`)를 단일 진실 공급원(Single Source of Truth)으로 삼아 JSON-RPC, gRPC, HTTP+JSON 바인딩을 일관되게 정렬한 버전**입니다. 그 결과 `v0.3` 대비 호환성이 깨지는(Breaking) 와이어 변경이 여러 지점에 생겼습니다.

| 항목 | A2A `v0.3` (레거시 예제) | A2A `v1.0` / `v1.0.1` (현행 표준) |
| :--- | :--- | :--- |
| **Discovery 경로** | `/.well-known/agent.json` | **`/.well-known/agent-card.json`** (IANA 등록 표준) |
| **엔드포인트 선언** | 최상위 단일 `AgentCard.url` | **`supportedInterfaces[]`** (`url`, `protocolBinding`, `protocolVersion`) |
| **버전 협상** | 명시적 헤더 규약 부재 | HTTP/gRPC **`A2A-Version: 1.0`** 헤더 필수(누락 시 `0.3` 간주) |
| **다형성 직렬화** | `"kind": "text"` 등 discriminator 필드 | `kind` 제거, **ProtoJSON `oneof`** (`text` / `data` / `raw` / `url`) |
| **JSON-RPC 메서드명** | 소문자 슬래시 (`message/send`, `tasks/get`) | **PascalCase** (`SendMessage`, `GetTask`, `CancelTask`) |
| **응답 래핑** | Task 또는 Message 객체 직접 반환 | **`SendMessageResponse`** (`result.task` 또는 `result.message`) |
| **Enum 표기** | 소문자·케밥 (`working`, `input-required`) | **`SCREAMING_SNAKE_CASE`** (`TASK_STATE_WORKING`, `ROLE_AGENT`) |

로컬 Node.js `v22.23.3` 환경에서 `v1.0.1` 스펙에 맞춰 구현한 참조 서버에 `GET /.well-known/agent-card.json`을 요청하면 다음과 같은 Agent Card를 반환합니다. 최상위 `url` 필드가 사라지고 `supportedInterfaces` 배열로 전송 바인딩과 프로토콜 버전을 함께 선언하는 점이 핵심입니다.

```json
{
  "name": "Deployment Plan Reviewer",
  "description": "Reviews Kubernetes deployment plans and generates pre-flight checklists via A2A v1.0.",
  "supportedInterfaces": [
    {
      "url": "http://127.0.0.1:62146/a2a/v1/rpc",
      "protocolBinding": "JSONRPC",
      "protocolVersion": "1.0"
    }
  ],
  "version": "1.0.0",
  "capabilities": {
    "streaming": true,
    "pushNotifications": false,
    "extendedAgentCard": false
  },
  "securitySchemes": {
    "bearerAuth": {
      "httpAuthSecurityScheme": {
        "scheme": "Bearer",
        "bearerFormat": "Opaque",
        "description": "Bearer token passed in the Authorization HTTP header."
      }
    }
  },
  "securityRequirements": [
    { "schemes": { "bearerAuth": { "list": [] } } }
  ],
  "defaultInputModes": ["text/plain", "application/json"],
  "defaultOutputModes": ["text/plain", "application/json"],
  "skills": [
    {
      "id": "deploy-plan-review",
      "name": "Deployment Plan Review",
      "description": "Validates rollout parameters and returns a structured pre-flight checklist.",
      "tags": ["deployment", "kubernetes", "checklist"],
      "examples": ["Review rollout for payments-api on staging"]
    }
  ]
}
```

버전 협상 규칙에는 실무에서 놓치기 쉬운 경계 조건이 하나 있습니다. `v1.0.1` 스펙(§3.6)은 하위 호환성을 위해 **`A2A-Version` 헤더가 비어 있거나 누락된 요청을 `0.3` 클라이언트로 간주**합니다. 따라서 `v1.0` 전용 인터페이스를 운영하는 서버는 지원하지 않는 버전(`A2A-Version: 9.9`)뿐 아니라 헤더가 아예 빠진 요청도 **`VersionNotSupportedError` (`-32009`)**로 거부해야 합니다. 로컬 참조 서버에서 `A2A-Version: 9.9`를 보냈을 때 반환된 실제 오류 페이로드는 다음과 같습니다.

```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "error": {
    "code": -32009,
    "message": "Unsupported A2A protocol version: 9.9. Supported: 1.0",
    "data": [
      {
        "@type": "type.googleapis.com/google.rpc.ErrorInfo",
        "reason": "VERSION_NOT_SUPPORTED",
        "domain": "a2a-protocol.org",
        "metadata": {
          "requestedVersion": "9.9",
          "supportedVersion": "1.0"
        }
      }
    ]
  }
}
```

`error.data` 배열이 `google.rpc.ErrorInfo` 스키마(`@type`, `reason`, `domain`, `metadata`)를 따르기 때문에, 클라이언트는 사람용 `message` 문자열을 파싱하지 않고도 `code`와 `reason`만으로 프로토콜 오류를 기계적으로 분기할 수 있습니다.

## 3. 3계층 프로토콜 바인딩과 전송 패턴 선택

A2A `v1.0` 스펙은 프로토콜을 **3개 계층**으로 분리해 정의합니다.

1. **Canonical Data Model (`a2a.proto`)**: `AgentCard`, `Task`, `Message`, `Part`, `Artifact`, `StreamResponse` 등 프로토콜의 모든 데이터 구조를 Protobuf 메시지로 정의합니다.
2. **Abstract Operations**: 전송 방식과 무관한 추상 연산(`SendMessage`, `SendStreamingMessage`, `GetTask`, `ListTasks`, `CancelTask`, `SubscribeToTask`, `PushNotificationConfig` CRUD)을 정의합니다.
3. **Protocol Bindings**: 추상 연산을 **`JSONRPC`**, **`GRPC`**, **`HTTP+JSON`** 3가지 실제 전송 프로토콜에 매핑합니다.

`a2a.proto` `v1.0.1` 원문(L19–140)에서 확정된 주요 추상 연산과 `HTTP+JSON` REST 경로 매핑은 다음과 같습니다. 특히 실시간 태스크 구독(`SubscribeToTask`)이 `GET` 메서드라는 점과 Push 알림 설정의 4개 CRUD 메서드명을 정확히 구분해야 합니다.

| 추상 연산 (JSON-RPC 메서드명) | HTTP+JSON REST 경로 (`v1.0.1` `a2a.proto`) | 용도 |
| :--- | :--- | :--- |
| `SendMessage` | `POST /message:send` | 단발 동기 요청 또는 멀티턴 후속 메시지 전송 |
| `SendStreamingMessage` | `POST /message:stream` | 요청과 동시에 SSE(`text/event-stream`) 스트림 개시 |
| `GetTask` / `ListTasks` | `GET /tasks/{id=*}` · `GET /tasks` | 비동기 태스크 단건 상태 조회 및 목록 조회 |
| `CancelTask` | `POST /tasks/{id=*}:cancel` | 진행 중·일시 중단 태스크 취소 요청 |
| `SubscribeToTask` | **`GET /tasks/{id=*}:subscribe`** | 기존 태스크의 SSE 이벤트 스트림 재구독 |
| `CreateTaskPushNotificationConfig` | `POST /tasks/{task_id=*}/pushNotificationConfigs` | 장기 실행 태스크용 Webhook 콜백 등록 |
| `GetTaskPushNotificationConfig` | `GET /tasks/{task_id=*}/pushNotificationConfigs/{id=*}` | 등록된 Webhook 설정 단건 조회 |
| `ListTaskPushNotificationConfigs` | `GET /tasks/{task_id=*}/pushNotificationConfigs` | 태스크의 Webhook 설정 목록 조회 |
| `DeleteTaskPushNotificationConfig` | `DELETE /tasks/{task_id=*}/pushNotificationConfigs/{id=*}` | 등록된 Webhook 설정 삭제 |

*(멀티테넌트 환경에서는 위 REST 경로 앞에 `/{tenant}` 접두사가 붙습니다. 예: `GET /{tenant}/tasks/{id=*}:subscribe`)*

실제 에이전트 간 통신에서는 작업 소요 시간과 네트워크 유지 가능 여부에 따라 **동기/폴링**, **SSE 스트리밍**, **Webhook 푸시** 중 하나를 고릅니다.

| 전송 패턴 | 사용 연산 | 적합한 작업 특성 | 주의할 운영 제약 |
| :--- | :--- | :--- | :--- |
| **동기 / 폴링** | `SendMessage` + `GetTask` | 수 초 내 끝나는 질의, 단순 상태 확인 | 긴 작업에서 HTTP 타임아웃과 폴링 지연 증가 |
| **실시간 SSE** | `SendStreamingMessage` / `SubscribeToTask` | 수 초~수 분 단위의 진행률·아티팩트 청크 스트리밍 | 프록시·로드밸런서의 유휴 연결 타임아웃 및 재연결 관리 필요 |
| **비연결 Webhook** | `PushNotificationConfig` CRUD | 수 분~수 시간 이상 걸리는 배치·승인 대기 작업 | 클라이언트 측 공개 콜백 엔드포인트, 재시도·중복 수신(Idempotency) 처리 필요 |

로컬 JSON-RPC + SSE 참조 서버에서 `SendStreamingMessage`를 호출했을 때 관찰된 실제 SSE 응답입니다. `v1.0.1` 스펙(§3.1.2)에 따라 첫 프레임으로 초기 `task`(`TASK_STATE_SUBMITTED`)를 방출한 뒤, `statusUpdate`(`TASK_STATE_WORKING`), `artifactUpdate`(`lastChunk: true`), 최종 `statusUpdate`(`TASK_STATE_COMPLETED`) 순서로 4개 이벤트가 도착합니다.

```text
HTTP/1.1 200 OK
Content-Type: text/event-stream; charset=utf-8

data: {"jsonrpc":"2.0","id":6,"result":{"task":{"id":"task-8e253d31","contextId":"ctx-8eb2d7e1","status":{"state":"TASK_STATE_SUBMITTED","timestamp":"2026-12-20T15:21:52.746Z"},"artifacts":[]}}}

data: {"jsonrpc":"2.0","id":6,"result":{"statusUpdate":{"taskId":"task-8e253d31","contextId":"ctx-8eb2d7e1","status":{"state":"TASK_STATE_WORKING","timestamp":"2026-12-20T15:21:52.788Z","message":{"messageId":"msg-cbadd787","contextId":"ctx-8eb2d7e1","taskId":"task-8e253d31","role":"ROLE_AGENT","parts":[{"text":"Validating rollout manifest for staging...","mediaType":"text/plain"}]}}}}}

data: {"jsonrpc":"2.0","id":6,"result":{"artifactUpdate":{"taskId":"task-8e253d31","contextId":"ctx-8eb2d7e1","artifact":{"artifactId":"art-044c4cf3","name":"preflight-checklist-staging.json","parts":[{"text":"[STAGING] Pre-flight checks passed: health probe, PDB, rollback image verified.","mediaType":"text/plain"},{"data":{"environment":"staging","checks":["readinessProbe","podDisruptionBudget","rollbackTag"],"approved":true},"mediaType":"application/json"}]},"append":false,"lastChunk":true}}}

data: {"jsonrpc":"2.0","id":6,"result":{"statusUpdate":{"taskId":"task-8e253d31","contextId":"ctx-8eb2d7e1","status":{"state":"TASK_STATE_COMPLETED","timestamp":"2026-12-20T15:21:52.870Z","message":{"messageId":"msg-5ec66451","contextId":"ctx-8eb2d7e1","taskId":"task-8e253d31","role":"ROLE_AGENT","parts":[{"text":"Streaming review for staging completed.","mediaType":"text/plain"}]}}}}}
```

이 중 JSON-RPC 바인딩과 SSE 4프레임 스트림은 로컬 참조 구현에서 직접 실행해 검증했고, gRPC 바이너리 전송·HTTP+JSON 실서버·Webhook 콜백 수신은 공식 `v1.0.1` `a2a.proto` 및 `specification.md` 원문 대조를 기준으로 정리했습니다.

## 4. Task 생명주기 상태 기계와 로컬 검증 구현

A2A가 단순한 RPC 래퍼와 다른 가장 큰 이유는 **원격 에이전트 작업의 생명주기를 명시적인 상태 기계(`enum TaskState`)로 모델링**한다는 점입니다. `a2a.proto` `v1.0.1`(L187–208)은 기본값 `TASK_STATE_UNSPECIFIED` 외에 8개 실행 상태를 3개 그룹으로 나눕니다. 일부 2차 자료에서 `TASK_STATE_PENDING`이라는 명칭이 등장하기도 하지만, 공식 `a2a.proto`에 정의된 초기 접수 상태는 `TASK_STATE_SUBMITTED`입니다.

```mermaid
flowchart TD
    S["TASK_STATE_SUBMITTED<br/>(작업 접수)"] --> W["TASK_STATE_WORKING<br/>(에이전트 처리 중)"]
    W -->|"추가 정보·인증 필요"| I["Interrupted 비종료 상태<br/>INPUT_REQUIRED / AUTH_REQUIRED"]
    I -->|"동일 taskId로 후속 SendMessage"| W
    W -->|"정상 완료 + Artifact"| C["TASK_STATE_COMPLETED<br/>(Terminal)"]
    W -->|"오류·거절·취소"| T["기타 Terminal 상태<br/>FAILED / REJECTED / CANCELED"]
    I -->|"CancelTask 요청"| T
```

이 상태 기계에서 반드시 지켜야 할 불변 조건은 **비종료 일시 중단(Interrupted) 상태와 종료(Terminal) 상태의 경계**입니다.

- **Interrupted 상태(`TASK_STATE_INPUT_REQUIRED`, `TASK_STATE_AUTH_REQUIRED`)**: 에이전트가 작업을 끝내지 못하고 추가 정보나 보조 인증을 기다리는 상태입니다. 클라이언트는 같은 `taskId`와 `contextId`를 실어 후속 `SendMessage`를 보내 작업을 재개하거나, `CancelTask`로 취소할 수 있습니다.
- **Terminal 상태(`TASK_STATE_COMPLETED`, `TASK_STATE_FAILED`, `TASK_STATE_CANCELED`, `TASK_STATE_REJECTED`)**: 이미 끝난 작업입니다. Terminal 상태의 태스크에 `CancelTask`를 호출하면 **`TaskNotCancelableError` (`-32002`)**를, 후속 `SendMessage`를 보내면 `specification.md` §3.1.1에 따라 **`UnsupportedOperationError` (`-32004`)**를 반환해야 합니다.

참고로 `v1.0.1` JSON-RPC 바인딩이 정의하는 A2A 전용 에러 코드 체계(§5.4, §9.5)는 다음과 같습니다.

| 에러 코드 | 공식 명칭 | 주요 발생 조건 |
| :--- | :--- | :--- |
| `-32001` | `TaskNotFoundError` | 존재하지 않는 `taskId` 조회·취소·후속 메시지 |
| `-32002` | **`TaskNotCancelableError`** | 이미 Terminal 상태에 진입한 Task에 `CancelTask` 호출 |
| `-32003` | `PushNotificationNotSupportedError` | `capabilities.pushNotifications: false` 서버에 Webhook 설정 요청 |
| `-32004` | **`UnsupportedOperationError`** | Terminal 상태 Task에 후속 `SendMessage` 호출 등 미지원 연산 |
| `-32005` | `ContentTypeNotSupportedError` | 지원하지 않는 미디어 타입 입력 |
| `-32006` | `InvalidAgentResponseError` | 에이전트가 규격에 맞지 않는 응답 생성 |
| `-32007` | `ExtendedAgentCardNotConfiguredError` | 확장 Agent Card 미설정 서버에 확장 카드 조회 |
| `-32008` | `ExtensionSupportRequiredError` | 필수 확장(`extensions`) 미지원 클라이언트 요청 |
| `-32009` | **`VersionNotSupportedError`** | 미지원 `A2A-Version` 헤더 또는 v1.0 전용 서버에 헤더 누락 |

아래 코드는 외부 의존성 없이 Node.js `v22.23.3`(`node:http`, `node:crypto`)만으로 작성해 검증한 로컬 참조 서버(`server.mjs`)의 핵심 발췌입니다. 실제 실행 환경에서는 `createA2AServer()`가 `GET /.well-known/agent-card.json`과 `POST /a2a/v1/rpc`를 함께 서빙하며, 인메모리 `Map`으로 `tasks`를 보관합니다.

```javascript
// server.mjs (Node.js v22.23.3 표준 라이브러리 기반 A2A v1.0.1 참조 구현 발췌)
const SUPPORTED_VERSION = '1.0';
const TERMINAL_STATES = new Set([
  'TASK_STATE_COMPLETED',
  'TASK_STATE_FAILED',
  'TASK_STATE_CANCELED',
  'TASK_STATE_REJECTED',
]);

// 1) 버전 협상: 헤더 누락 시 v1.0.1 스펙(§3.6)에 따라 0.3 간주 -> v1.0 전용 서버는 -32009 거부
const requestedVersion = (req.headers['a2a-version'] || '0.3').toString().trim();
if (requestedVersion !== SUPPORTED_VERSION) {
  return sendJson(
    res,
    200,
    jsonRpcError(
      rpcId,
      -32009,
      `Unsupported A2A protocol version: ${requestedVersion}. Supported: ${SUPPORTED_VERSION}`,
      'VERSION_NOT_SUPPORTED',
      { requestedVersion, supportedVersion: SUPPORTED_VERSION },
    ),
  );
}

// 2) SendMessage 멀티턴 가드: Terminal 상태 Task에는 후속 메시지 거부 (-32004)
if (msg.taskId) {
  task = tasks.get(msg.taskId);
  if (!task) {
    return sendJson(res, 200, jsonRpcError(rpcId, -32001, 'Task not found', 'TASK_NOT_FOUND'));
  }
  if (TERMINAL_STATES.has(task.status.state)) {
    return sendJson(
      res,
      200,
      jsonRpcError(
        rpcId,
        -32004,
        `Task ${task.id} is in terminal state ${task.status.state} and cannot accept further messages`,
        'UNSUPPORTED_OPERATION',
        { taskId: task.id, currentState: task.status.state },
      ),
    );
  }
  task.history.push({ ...msg, contextId: task.contextId, taskId: task.id });
}
```

이 참조 서버에 대해 자동화 계약 테스트 6종(`node --test a2a.test.mjs`, 205ms 내 6/6 통과)과 E2E 데모를 실행했을 때 관찰된 멀티턴 전이와 Terminal 취소 거부 로그입니다. Turn 1에서 배포 환경(`staging` / `prod`)이 빠진 모호한 요청을 보내면 `TASK_STATE_INPUT_REQUIRED`가 반환되고, Turn 2에서 같은 `taskId`/`contextId`로 환경을 보완하면 `TASK_STATE_COMPLETED`와 함께 구조화된 `artifacts[]`가 생성됩니다. 이후 완료된 태스크에 `CancelTask`를 호출하면 `-32002`(`TaskNotCancelableError`)가 반환됩니다.

```json
// Turn 1 (환경 정보 누락) -> TASK_STATE_INPUT_REQUIRED
{
  "jsonrpc": "2.0",
  "id": 2,
  "result": {
    "task": {
      "id": "task-7764970d",
      "contextId": "ctx-630c32d6",
      "status": {
        "state": "TASK_STATE_INPUT_REQUIRED",
        "message": {
          "messageId": "msg-b3454d76",
          "contextId": "ctx-630c32d6",
          "taskId": "task-7764970d",
          "role": "ROLE_AGENT",
          "parts": [
            {
              "text": "Target environment is missing. Please specify either \"staging\" or \"prod\".",
              "mediaType": "text/plain"
            }
          ]
        },
        "timestamp": "2026-12-20T15:21:52.741Z"
      },
      "artifacts": []
    }
  }
}

// Turn 2 (동일 taskId/contextId로 "Target environment is prod" 전달) -> TASK_STATE_COMPLETED
{
  "jsonrpc": "2.0",
  "id": 3,
  "result": {
    "task": {
      "id": "task-7764970d",
      "contextId": "ctx-630c32d6",
      "status": { "state": "TASK_STATE_COMPLETED", "timestamp": "2026-12-20T15:21:52.742Z" },
      "artifacts": [
        {
          "artifactId": "art-80d0bbb5",
          "name": "preflight-checklist-prod.json",
          "parts": [
            { "text": "[PROD] Pre-flight checks passed: health probe, PDB, rollback image verified.", "mediaType": "text/plain" },
            { "data": { "environment": "prod", "checks": ["readinessProbe", "podDisruptionBudget", "rollbackTag"], "approved": true }, "mediaType": "application/json" }
          ]
        }
      ]
    }
  }
}

// 완료된 Task에 CancelTask 호출 -> TaskNotCancelableError (-32002)
{
  "jsonrpc": "2.0",
  "id": 4,
  "error": {
    "code": -32002,
    "message": "Task task-7764970d is already in terminal state TASK_STATE_COMPLETED",
    "data": [
      {
        "@type": "type.googleapis.com/google.rpc.ErrorInfo",
        "reason": "TASK_NOT_CANCELABLE",
        "domain": "a2a-protocol.org",
        "metadata": { "taskId": "task-7764970d", "currentState": "TASK_STATE_COMPLETED" }
      }
    ]
  }
}
```

`Part` 객체에 더 이상 `kind` 필드가 없고, 텍스트는 `text`로, 구조화 JSON은 `data`로 직렬화되는 ProtoJSON `oneof` 규약도 이 출력에서 바로 확인할 수 있습니다.

## 5. 엔터프라이즈 보안 모델과 Agent Card 신뢰 검증

조직 경계를 넘는 에이전트 통신에서는 인증 방식과 카드 무결성을 프로토콜 수준에서 명확히 합의해야 합니다. A2A `v1.0.1`의 `a2a.proto`(L495–645)는 `SecurityScheme`을 **OpenAPI 3.2 Security Scheme Object**에 정렬해 정의합니다.

다만 ProtoJSON 직렬화 규칙 때문에 일반 OpenAPI YAML/JSON과 달리 `oneof scheme` 래핑이 들어갑니다. 앞서 2절의 Agent Card 응답에서 `"bearerAuth"` 아래 `"httpAuthSecurityScheme"` 객체가 한 겹 더 감싸져 있고, `securityRequirements`가 `[{ "schemes": { "bearerAuth": { "list": [] } } }]` 형태였던 이유가 바로 이 Protobuf `oneof` 정의 때문입니다.

`v1.0.1`이 지원하는 인증 스킴과 보안 계층의 핵심 원칙은 다음 네 가지로 요약됩니다.

1. **전송 계층 인증 강제**: API Key, HTTP Bearer 토큰, OAuth 2.0(PKCE, Device Code — 구형 implicit·password 플로우는 폐기), OpenID Connect(OIDC), mTLS 자격 증명은 JSON-RPC 본문(`params`)이 아니라 **HTTP/gRPC 헤더 또는 TLS 계층**으로 전달합니다. 로컬 참조 서버에서도 `Authorization: Bearer <token>` 헤더가 빠지거나 틀린 요청은 JSON-RPC 파싱 전에 즉시 HTTP `401`로 차단했습니다.
   ```text
   HTTP/1.1 401 Unauthorized
   WWW-Authenticate: Bearer realm="a2a-v1"
   {"error":"unauthorized","message":"Missing or invalid Bearer token in Authorization header."}
   ```
2. **보조 인증 중단 상태(`TASK_STATE_AUTH_REQUIRED`)**: 에이전트 자체 호출은 인증을 통과했지만, 원격 에이전트가 작업 도중 사용자의 외부 SaaS 권한이나 2차 인가를 추가로 요구해야 할 때는 `TASK_STATE_AUTH_REQUIRED` 상태로 작업을 잠시 멈추고 인증 절차를 안내합니다.
3. **공개 Agent Card 무결성 서명(`AgentCardSignature`)**: `/.well-known/agent-card.json`은 탐색을 위해 공개로 두는 경우가 많습니다. 공식 `v1.0.1` 스펙은 프록시 변조나 에이전트 사칭을 막기 위해 JWS(RFC 7515)와 JSON 정규화 규격인 JCS(RFC 8785)를 결합한 선택적 `signatures[]`(`AgentCardSignature`) 필드를 제공합니다.
4. **인증 후 확장 카드 노출(`capabilities.extendedAgentCard`)**: 공개 카드에는 최소한의 기본 정보와 인증 스킴만 노출하고, 민감한 사내 스킬 목록이나 상세 스키마는 인증을 마친 클라이언트에만 별도 확장 카드 조회 연산으로 제공하는 2단계 공개 패턴을 지원합니다.

*(검증 범위: 위 네 항목 중 HTTP Bearer 전송 계층 `401` 차단은 로컬 참조 구현에서 실측했고, OAuth 2.0 PKCE·mTLS 핸드셰이크와 JWS+JCS 서명 검증·확장 카드 조회는 `a2a.proto` `v1.0.1` 공식 스펙 원문 기준으로 정리했습니다.)*

## 6. Stateless MCP(2026-07-28)와 A2A v1.0의 역할 분담

"MCP도 있고 A2A도 있는데 둘 중 무엇을 써야 하는가"라는 질문은 2025년에도 자주 나왔지만, 2026년 들어서는 한층 구체적인 혼동으로 바뀌었습니다. 앞서 [Stateless MCP(2026-07-28) 아키텍처 분석](/posts/mcp-2026-07-28-stateless-modern-architecture/)과 [MCP 스펙 필수 요구사항 체크리스트](/posts/mcp-spec-mandatory-requirements-checklist/)에서 살펴보았듯, **MCP `2026-07-28` 스펙 역시 비동기 `io.modelcontextprotocol/tasks` 확장과 중간 입력을 요청하는 MRTR(`InputRequiredResult`)을 갖추고 있기 때문**입니다.

결론부터 말하면 두 프로토콜은 대체 관계가 아니라 **수직(Vertical)과 수평(Horizontal)의 보완 관계**입니다.

- **MCP(수직 · Depth)**: 하나의 에이전트가 데이터베이스, API, 파일 시스템, 사내 도구 같은 **리소스와 기능(Tool)**에 접근하는 표준입니다. `2026-07-28` Modern MCP는 `initialize`와 `Mcp-Session-Id`를 없애고 매 요청이 `_meta`로 스스로를 서술하는 **완전 Stateless 코어**로 진화했습니다. `tasks` 확장이나 MRTR도 본질적으로는 "오래 걸리는 도구 실행"이나 "도구 파라미터 보완·사용자 승인"을 처리하기 위한 장치이지, 도구 서버가 자율적인 대화 컨텍스트나 장기 추론 상태를 소유하는 구조가 아닙니다.
- **A2A(수평 · Reach)**: 서로 다른 내부 구현과 프롬프트를 가진 **자율 에이전트끼리 목표를 위임하고 결과를 주고받는 표준**입니다. 원격 에이전트는 `contextId`와 `taskId` 단위로 멀티턴 대화와 중간 산출물(`Artifact`)을 스스로 관리하며, `/.well-known/agent-card.json`과 JWS 서명으로 동적 탐색·신뢰 검증을 수행하고, 비연결 장기 작업을 Webhook으로 통지합니다.

| 비교 축 | Stateless MCP (`2026-07-28`) | A2A `v1.0` (`v1.0.1`) |
| :--- | :--- | :--- |
| **통신 방향과 대상** | 수직 (에이전트 → 도구·데이터·프롬프트) | 수평 (클라이언트 에이전트 ↔ 원격 자율 에이전트) |
| **상태 소유 모델** | **Stateless 코어** (`_meta` 자가 서술, 세션 제거) | **Stateful Task 생명주기** (`contextId` · `taskId` · `TaskState`) |
| **동적 탐색** | `server/discover`, `tools/list` (도구 스키마 중심) | `/.well-known/agent-card.json` + `skills` + `AgentCardSignature` |
| **비동기·중간 입력** | `io.modelcontextprotocol/tasks` 확장, MRTR(`InputRequiredResult`) | 코어 `TaskState` (`INPUT_REQUIRED` / `AUTH_REQUIRED`), SSE, Webhook |
| **신뢰·캡슐화 경계** | 호출자가 도구 입력·출력을 직접 제어 (투명한 함수 호출) | 원격 에이전트 내부 추론·도구·메모리 비공개 (불투명 위임) |
| **전송 바인딩** | `stdio`, Streamable HTTP (`Mcp-Method` / `Mcp-Name`) | `JSONRPC`, `GRPC`, `HTTP+JSON` (SSE + Webhook Push) |

실무 아키텍처에서는 두 프로토콜을 배타적으로 고르지 않고 **상위 A2A + 내부 MCP의 2계층 스택**으로 조합합니다. 오케스트레이터 에이전트가 A2A v1.0으로 배포 리뷰 전문 에이전트에 작업을 위임하면, 배포 리뷰 에이전트는 내부에서 Stateless MCP 서버를 호출해 Kubernetes 클러스터 상태와 Git 저장소 변경분을 읽은 뒤 최종 체크리스트 `Artifact`만 A2A로 돌려주는 식입니다.

```mermaid
flowchart TD
    U["클라이언트 에이전트<br/>(오케스트레이터)"] -->|"A2A v1.0 (수평)<br/>SendMessage / SSE"| R["원격 배포 리뷰 에이전트<br/>(불투명 경계)"]
    R -->|"Stateless MCP (수직)<br/>tools/call"| M1["Kubernetes MCP 서버"]
    R -->|"Stateless MCP (수직)<br/>tools/call"| M2["Git / CI MCP 서버"]
    M1 --> D1["클러스터 API"]
    M2 --> D2["저장소 · 파이프라인"]
```

이 경계가 지켜지면 각 에이전트는 자신의 내부 MCP 도구 목록을 외부에 노출하지 않고도 표준 인터페이스로 협업할 수 있고, MCP 서버는 세션 부담 없이 수평 확장할 수 있습니다.

## 7. 코딩 에이전트 서브에이전트와 외부 A2A의 선택 경계

A2A v1.0의 구조를 이해하고 나면 또 하나의 실무 질문이 남습니다. Claude Code(Subagents `.claude/agents/` 및 Agent Teams), OpenAI Codex(Subagents), Antigravity(Subagents / Swarm) 같은 코딩 에이전트나 단일 애플리케이션 안의 멀티 에이전트에도 A2A를 도입해야 하는가 하는 문제입니다.

답은 명확합니다. **코딩 에이전트 내부의 서브에이전트나 단일 앱 내부 오케스트레이션에는 A2A를 쓰지 않는 편이 맞습니다.** 직전 글 [컨텍스트 엔지니어링과 코딩 에이전트 메모리 설계](/posts/context-engineering-agent-memory-coding-agents/)와 [복합 에이전트 시스템: Multi-Agent 오케스트레이션과 역할 분담 패턴](/posts/multi-agent-orchestration-patterns-and-delegation/)에서 다루었듯, 코딩 에이전트가 서브에이전트를 띄우는 목적은 조직 간 연동이 아니라 **단일 신뢰 경계 안에서 Git worktree와 컨텍스트 윈도우를 저지연으로 격리**하는 데 있습니다.

네트워크 프로토콜인 A2A가 힘을 발휘하는 경계와 그렇지 않은 경계는 신뢰 경계, 런타임 이질성, 배포 독립성 세 가지 기준으로 나눌 수 있습니다.

| 아키텍처 계층 | 대표 사례 | 권장 통신 방식 | 핵심 이유 |
| :--- | :--- | :--- | :--- |
| **1. 단일 코드베이스 · 단일 신뢰 경계** | Claude Code / Codex / Antigravity 서브에이전트·스웜, 단일 서비스 내 LangGraph·Spring AI 워크플로 | **내장 서브에이전트 / 인프로세스 위임** | 같은 저장소·Git worktree 공유, 직렬화·인증 오버헤드 불필요, 초저지연 컨텍스트 격리 |
| **2. 사내 다팀 · 이기종 에이전트** | Spring AI(결제 팀) ↔ LangGraph(데이터 팀) ↔ ADK(인프라 팀) 마이크로서비스 | **사내 A2A v1.0** (`GRPC` 또는 `JSONRPC` + mTLS/OIDC) | 프레임워크 종속 제거, 팀별 독립 배포, 표준 `TaskState`로 장애·취소·재시도 일원화 |
| **3. 조직 외부 · B2B · 벤더 경계** | 외부 SaaS·파트너사 전문 에이전트 연동 | **외부 A2A v1.0** (`agent-card.json` + JWS + OAuth 2.0 PKCE + Webhook) | 불투명한 블랙박스 협업, 공개 카드 위변조 검증, 비연결 장기 작업 콜백 지원 |

### 언제 A2A를 쓰지 말아야 하는가

단일 애플리케이션 안에서 프롬프트 역할만 나눈 파이프라인(예: "리서처 → 작성자 → 검수자"를 한 프로세스나 한 팀의 단일 서비스 안에서 실행하는 경우)에 A2A 서버를 쪼개 올리는 것은 전형적인 과잉 설계입니다. Agent Card 관리, HTTP/gRPC 직렬화, 버전 협상, 전송 계층 인증, 분산 추적 비용이 고스란히 추가되지만, 정작 얻는 이점인 "이기종·타조직 간 불투명 협업"은 발생하지 않기 때문입니다. 이 경우에는 인프로세스 함수 호출이나 프레임워크 내장 서브에이전트, 혹은 단순 메시지 큐로 충분합니다.

> **A2A v1.0 도입 시 자주 밟는 운영 함정 3가지**
> 1. **`A2A-Version` 헤더 누락 함정**: v1.0.1 스펙상 헤더가 비어 있으면 `0.3` 클라이언트로 간주됩니다. v1.0 전용 서버나 API 게이트웨이에 이 규칙을 반영하지 않거나 클라이언트가 헤더를 빼먹으면 이유를 찾기 어려운 `-32009`(`VersionNotSupportedError`)가 발생합니다.
> 2. **Terminal Task 재사용 오류**: `TASK_STATE_COMPLETED`나 `TASK_STATE_FAILED`에 도달한 `taskId`로 재시도 `SendMessage`를 보내면 `-32004`(`UnsupportedOperationError`)로 거절됩니다. 재시도나 후속 작업은 새 `taskId`를 생성하고 필요 시 `contextId`만 이어받아야 합니다.
> 3. **v0.3 레거시 예제 혼용**: `/.well-known/agent.json`, `message/send`, `kind: "text"`가 섞인 코드는 `v1.0` 서버와 상호 운용되지 않습니다. 도입 초기부터 `a2a-sdk >= 1.4` 또는 `@a2a-js/sdk >= 1.3`의 `v1.0` 기본 포맷으로 통일하고, 레거시 연동이 꼭 필요할 때만 명시적 호환 어댑터를 분리해야 합니다.
{: .prompt-warning }

### 실무 도입 전 점검 체크리스트

1. **신뢰·배포 경계 확인**: 호출 대상 에이전트가 다른 팀·다른 프레임워크·다른 조직에서 독립 배포되는가? 단일 앱 내부라면 내장 서브에이전트나 인프로세스 오케스트레이션을 우선한다.
2. **A2A와 MCP 계층 분리**: 에이전트 간 목표 위임은 A2A v1.0으로, 각 에이전트 내부의 도구·DB·API 접근은 Stateless MCP(`2026-07-28`)로 분리해 설계했는가?
3. **v1.0.1 와이어 계약 고정**: `/.well-known/agent-card.json`, `supportedInterfaces`, `A2A-Version: 1.0`, PascalCase 메서드명, `SCREAMING_SNAKE_CASE` 상태 enum, ProtoJSON `oneof` 규약을 클라이언트·서버 양쪽 계약 테스트에 포함했는가?
4. **전송 패턴과 상태 가드 검증**: 작업 소요 시간에 맞춰 동기·SSE(`SendStreamingMessage` / `GET /tasks/{id}:subscribe`)·Webhook(`PushNotificationConfig` CRUD)을 선택하고, Terminal 상태에 대한 `TaskNotCancelableError`(`-32002`)와 `UnsupportedOperationError`(`-32004`) 처리를 테스트했는가?
5. **보안 계층 분리**: 자격 증명을 JSON-RPC 본문이 아닌 전송 계층 헤더(OAuth 2.0 PKCE / mTLS / Bearer)로 전달하고, 외부 공개 Agent Card에는 `AgentCardSignature`(JWS+JCS) 또는 `extendedAgentCard` 분리 적용 여부를 결정했는가?

### 참고 자료

{% linkpreview "https://a2a-protocol.org/latest/specification/" %}

{% linkpreview "https://github.com/a2aproject/A2A" %}

{% linkpreview "https://modelcontextprotocol.io/specification/2026-07-28/changelog" %}
