---
title: "A2A v1.0 architecture, Stateless MCP, and subagent boundaries"
description: "An architectural breakdown of A2A v1.0 (agent-card.json, TaskState, JSON-RPC/SSE) and where it separates from Stateless MCP and internal subagents."
date: 2026-12-26 12:00:00 +0900
tags: [ai-agent, mcp, architecture, sse, security]
alt_url: /posts/a2a-v1-protocol-stateless-mcp-subagent-boundaries/
mermaid: true
---

> Once you connect an agent to tools over MCP, scaling to multiple agents brings up an immediate design question: should agents talk to each other over MCP, adopt A2A, or stay inside a single runtime as internal subagents? Based on the official `a2aproject/A2A` `v1.0.1` specification and a local JSON-RPC and SSE reference implementation, this post breaks down A2A v1.0's core architecture, its breaking changes from `v0.3`, how it pairs with Stateless MCP (`2026-07-28`), and where internal subagents are still the better fit.

> This post references `a2aproject/A2A` **`v1.0.1`** (`specification/a2a.proto`, `docs/specification.md`) and the **MCP `2026-07-28`** specification. I verified the JSON-RPC 2.0, SSE streaming, and HTTP Bearer `401` flows against a local Node.js `v22.23.3` reference server on `127.0.0.1`. Details on live gRPC and HTTP+JSON servers, Webhook callbacks, OAuth 2.0 PKCE, mTLS, and JWS signature verification come directly from the official `v1.0.1` specification text.
{: .prompt-info }

## 1. Why A2A exists and how AAIF unified its governance

Cramming every prompt and tool into one LLM agent quickly leads to context pollution and bad tool selection. In [my earlier post on multi-agent orchestration patterns](/en/posts/multi-agent-orchestration-patterns-and-delegation/), I covered Supervisor-Worker, Router, and Handoff (Swarm) patterns alongside an in-process `AgentMessage` model. Those designs assume every agent runs inside the same application process and shares a single trust boundary.

Enterprise systems rarely look like that. A payments team builds on Spring AI, a data team runs LangGraph, and an external vendor exposes an agent built on Google ADK or a custom runtime. None of these teams can expose their internal prompts, memory stores, or tool bindings across the network. To delegate work and track state between **opaque, autonomous agents**, you need a wire protocol that doesn't depend on any single framework.

The Agent2Agent (A2A) protocol started to standardize that horizontal agent-to-agent layer. Between 2025 and 2026, it moved from a single-vendor proposal to a neutral open-governance standard.

| Date | Milestone | Architectural and governance impact |
| :--- | :--- | :--- |
| **April 2025** | Google introduces the A2A protocol | Proposes dynamic discovery via Agent Cards and a task-centric asynchronous collaboration model |
| **June 2025** | Transferred to the Linux Foundation and merged with IBM ACP | Consolidates competing agent-to-agent protocol drafts into one open-source project |
| **March 12, 2026** | **`v1.0.0`** stable release (`v1.0.1` patch on **May 28, 2026**) | Locks in the canonical `a2a.proto` spec and overhauls the experimental `v0.3` wire format |
| **August 2026** | Joins the Linux Foundation's **AAIF (Agentic AI Foundation)** | Formalizes a complementary relationship with MCP (a December 2025 founding member) under shared neutral governance |

Official SDKs have caught up with the `v1.0` specification. As of December 20, 2026, the official Python SDK `a2a-sdk` is at **`1.4.1`** (`requires_python >= 3.10`), and the official TypeScript/JavaScript SDK `@a2a-js/sdk` is at **`1.3.0`**. Both ship `v1.0` as the default wire format and include opt-in compatibility layers and migration guides for `v0.3` clients.

The catch is that many tutorials and code samples online still use 2025 `v0.3` paths (`/.well-known/agent.json`) and method names (`message/send`). Before writing any integration code, you need to separate `v0.3` habits from the `v1.0` wire contract.

## 2. Wire format and discovery changes from v0.3 to v1.0

A2A `v1.0` isn't a minor feature bump. It establishes **Protocol Buffers (`specification/a2a.proto`) as the single source of truth** so JSON-RPC, gRPC, and HTTP+JSON bindings stay aligned. That alignment introduced several breaking wire changes from `v0.3`.

| Area | A2A `v0.3` (legacy examples) | A2A `v1.0` / `v1.0.1` (current standard) |
| :--- | :--- | :--- |
| **Discovery path** | `/.well-known/agent.json` | **`/.well-known/agent-card.json`** (IANA-registered standard) |
| **Endpoint declaration** | Single top-level `AgentCard.url` | **`supportedInterfaces[]`** (`url`, `protocolBinding`, `protocolVersion`) |
| **Version negotiation** | No explicit header rule | HTTP/gRPC **`A2A-Version: 1.0`** header required (omission defaults to `0.3`) |
| **Polymorphic parts** | Discriminator field such as `"kind": "text"` | `kind` removed; **ProtoJSON `oneof`** (`text` / `data` / `raw` / `url`) |
| **JSON-RPC methods** | Lowercase slash (`message/send`, `tasks/get`) | **PascalCase** (`SendMessage`, `GetTask`, `CancelTask`) |
| **Response wrapper** | Raw Task or Message object | **`SendMessageResponse`** (`result.task` or `result.message`) |
| **Enum casing** | Lowercase/kebab (`working`, `input-required`) | **`SCREAMING_SNAKE_CASE`** (`TASK_STATE_WORKING`, `ROLE_AGENT`) |

In the local Node.js `v22.23.3` reference server built against `v1.0.1`, calling `GET /.well-known/agent-card.json` returns the following Agent Card. Notice that the top-level `url` field is gone; `supportedInterfaces` now declares the endpoint URL, transport binding, and protocol version together.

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

Version negotiation has an edge case that trips up many first implementations. Under `v1.0.1` (§3.6), **a missing or empty `A2A-Version` header is treated as a `0.3` client** for backward compatibility. That means a `v1.0`-only server must reject both unsupported versions (such as `A2A-Version: 9.9`) and requests that omit the header entirely with **`VersionNotSupportedError` (`-32009`)**. Here is the actual payload returned by the local reference server when sent `A2A-Version: 9.9`:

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

Because `error.data` follows the `google.rpc.ErrorInfo` schema (`@type`, `reason`, `domain`, `metadata`), clients can branch on `code` and `reason` directly instead of parsing human-readable `message` strings.

## 3. Three-layer protocol bindings and transport patterns

The A2A `v1.0` specification splits the protocol into **three distinct layers**:

1. **Canonical Data Model (`a2a.proto`)**: Defines every wire structure—`AgentCard`, `Task`, `Message`, `Part`, `Artifact`, and `StreamResponse`—as Protobuf messages.
2. **Abstract Operations**: Defines transport-agnostic operations (`SendMessage`, `SendStreamingMessage`, `GetTask`, `ListTasks`, `CancelTask`, `SubscribeToTask`, and `PushNotificationConfig` CRUD).
3. **Protocol Bindings**: Maps those abstract operations onto three concrete transports: **`JSONRPC`**, **`GRPC`**, and **`HTTP+JSON`**.

Here are the core abstract operations and their exact `HTTP+JSON` REST routes from `a2a.proto` `v1.0.1` (lines 19–140). Pay close attention to two details: `SubscribeToTask` uses `GET`, and the push notification CRUD methods carry explicit `Task` prefixes.

| Abstract operation (JSON-RPC method) | HTTP+JSON REST route (`v1.0.1` `a2a.proto`) | Purpose |
| :--- | :--- | :--- |
| `SendMessage` | `POST /message:send` | Single synchronous request or multi-turn follow-up message |
| `SendStreamingMessage` | `POST /message:stream` | Sends a message and immediately opens an SSE (`text/event-stream`) stream |
| `GetTask` / `ListTasks` | `GET /tasks/{id=*}` · `GET /tasks` | Polls a single asynchronous task or lists tasks |
| `CancelTask` | `POST /tasks/{id=*}:cancel` | Requests cancellation of an active or interrupted task |
| `SubscribeToTask` | **`GET /tasks/{id=*}:subscribe`** | Re-subscribes to an existing task's SSE event stream |
| `CreateTaskPushNotificationConfig` | `POST /tasks/{task_id=*}/pushNotificationConfigs` | Registers a Webhook callback for a long-running task |
| `GetTaskPushNotificationConfig` | `GET /tasks/{task_id=*}/pushNotificationConfigs/{id=*}` | Fetches a single registered Webhook configuration |
| `ListTaskPushNotificationConfigs` | `GET /tasks/{task_id=*}/pushNotificationConfigs` | Lists Webhook configurations attached to a task |
| `DeleteTaskPushNotificationConfig` | `DELETE /tasks/{task_id=*}/pushNotificationConfigs/{id=*}` | Removes a registered Webhook configuration |

*(In multi-tenant deployments, each REST route accepts a leading `/{tenant}` prefix—for example, `GET /{tenant}/tasks/{id=*}:subscribe`.)*

Choosing between **sync/polling**, **SSE streaming**, and **Webhook push** comes down to task duration and whether the caller can hold an open connection.

| Transport pattern | Operations | Best-fit workload | Operational trade-offs |
| :--- | :--- | :--- | :--- |
| **Sync / polling** | `SendMessage` + `GetTask` | Sub-second queries or simple status checks | Risks HTTP timeouts and polling lag on longer jobs |
| **Live SSE** | `SendStreamingMessage` / `SubscribeToTask` | Progress updates and artifact chunks lasting seconds to a few minutes | Requires idle-timeout tuning on proxies/load balancers and reconnect logic |
| **Disconnected Webhook** | `PushNotificationConfig` CRUD | Batch jobs or human-approval workflows spanning minutes to hours | Requires a reachable callback endpoint, retry handling, and idempotent receivers |

Calling `SendStreamingMessage` on the local JSON-RPC and SSE reference server produced the four-frame `text/event-stream` response below. Following `v1.0.1` (§3.1.2), the server emits the initial `task` (`TASK_STATE_SUBMITTED`) first, then `statusUpdate` (`TASK_STATE_WORKING`), `artifactUpdate` (`lastChunk: true`), and a final `statusUpdate` (`TASK_STATE_COMPLETED`).

```text
HTTP/1.1 200 OK
Content-Type: text/event-stream; charset=utf-8

data: {"jsonrpc":"2.0","id":6,"result":{"task":{"id":"task-8e253d31","contextId":"ctx-8eb2d7e1","status":{"state":"TASK_STATE_SUBMITTED","timestamp":"2026-12-20T15:21:52.746Z"},"artifacts":[]}}}

data: {"jsonrpc":"2.0","id":6,"result":{"statusUpdate":{"taskId":"task-8e253d31","contextId":"ctx-8eb2d7e1","status":{"state":"TASK_STATE_WORKING","timestamp":"2026-12-20T15:21:52.788Z","message":{"messageId":"msg-cbadd787","contextId":"ctx-8eb2d7e1","taskId":"task-8e253d31","role":"ROLE_AGENT","parts":[{"text":"Validating rollout manifest for staging...","mediaType":"text/plain"}]}}}}}

data: {"jsonrpc":"2.0","id":6,"result":{"artifactUpdate":{"taskId":"task-8e253d31","contextId":"ctx-8eb2d7e1","artifact":{"artifactId":"art-044c4cf3","name":"preflight-checklist-staging.json","parts":[{"text":"[STAGING] Pre-flight checks passed: health probe, PDB, rollback image verified.","mediaType":"text/plain"},{"data":{"environment":"staging","checks":["readinessProbe","podDisruptionBudget","rollbackTag"],"approved":true},"mediaType":"application/json"}]},"append":false,"lastChunk":true}}}

data: {"jsonrpc":"2.0","id":6,"result":{"statusUpdate":{"taskId":"task-8e253d31","contextId":"ctx-8eb2d7e1","status":{"state":"TASK_STATE_COMPLETED","timestamp":"2026-12-20T15:21:52.870Z","message":{"messageId":"msg-5ec66451","contextId":"ctx-8eb2d7e1","taskId":"task-8e253d31","role":"ROLE_AGENT","parts":[{"text":"Streaming review for staging completed.","mediaType":"text/plain"}]}}}}}
```

The JSON-RPC binding and four-frame SSE stream above were verified live against the local reference server. The gRPC binary transport, HTTP+JSON live server routes, and Webhook callback delivery were cross-checked directly against `a2a.proto` and `specification.md` (`v1.0.1`).

## 4. Task lifecycle state machine and local reference verification

What separates A2A from a generic RPC wrapper is its **explicit task lifecycle state machine (`enum TaskState`)**. Alongside the default `TASK_STATE_UNSPECIFIED`, `a2a.proto` `v1.0.1` (lines 187–208) defines eight execution states across three groups. Some secondary articles refer to an initial `TASK_STATE_PENDING`, but the official proto defines the initial accepted state as `TASK_STATE_SUBMITTED`.

```mermaid
flowchart TD
    S["TASK_STATE_SUBMITTED<br/>(Task accepted)"] --> W["TASK_STATE_WORKING<br/>(Agent processing)"]
    W -->|"More input or auth needed"| I["Interrupted states<br/>INPUT_REQUIRED / AUTH_REQUIRED"]
    I -->|"Follow-up SendMessage (same taskId)"| W
    W -->|"Done + Artifact"| C["TASK_STATE_COMPLETED<br/>(Terminal)"]
    W -->|"Error, rejection, or cancel"| T["Other Terminal states<br/>FAILED / REJECTED / CANCELED"]
    I -->|"CancelTask"| T
```

The core invariant in this state machine is the **boundary between interrupted (non-terminal) states and terminal states**:

- **Interrupted states (`TASK_STATE_INPUT_REQUIRED`, `TASK_STATE_AUTH_REQUIRED`)**: The remote agent paused because it needs clarification or secondary authorization. The client resumes work by sending a follow-up `SendMessage` with the same `taskId` and `contextId`, or aborts it with `CancelTask`.
- **Terminal states (`TASK_STATE_COMPLETED`, `TASK_STATE_FAILED`, `TASK_STATE_CANCELED`, `TASK_STATE_REJECTED`)**: The task is finished and immutable. Calling `CancelTask` on a terminal task must return **`TaskNotCancelableError` (`-32002`)**, and sending a follow-up `SendMessage` must return **`UnsupportedOperationError` (`-32004`)** per `specification.md` §3.1.1.

Here is the complete A2A-specific JSON-RPC error code table from `v1.0.1` (§5.4 and §9.5):

| Error code | Official name | Primary trigger |
| :--- | :--- | :--- |
| `-32001` | `TaskNotFoundError` | Querying, canceling, or messaging a nonexistent `taskId` |
| `-32002` | **`TaskNotCancelableError`** | Calling `CancelTask` on a task already in a terminal state |
| `-32003` | `PushNotificationNotSupportedError` | Requesting Webhook config when `capabilities.pushNotifications` is `false` |
| `-32004` | **`UnsupportedOperationError`** | Sending a follow-up `SendMessage` to a terminal task or invoking an unsupported op |
| `-32005` | `ContentTypeNotSupportedError` | Sending an unsupported media type |
| `-32006` | `InvalidAgentResponseError` | Agent produced a response that violates the spec |
| `-32007` | `ExtendedAgentCardNotConfiguredError` | Requesting an extended Agent Card when none is configured |
| `-32008` | `ExtensionSupportRequiredError` | Client omitted a required protocol extension |
| `-32009` | **`VersionNotSupportedError`** | Unsupported `A2A-Version` header or missing header on a `v1.0`-only server |

To verify these guards without external dependencies, I built a minimal reference server (`server.mjs`) using Node.js `v22.23.3` built-ins (`node:http`, `node:crypto`). In the full test harness, `createA2AServer()` serves both `GET /.well-known/agent-card.json` and `POST /a2a/v1/rpc` backed by an in-memory `Map` of tasks. Below are the version negotiation check and the terminal-state guard excerpted from `server.mjs`:

```javascript
// server.mjs (excerpt from local Node.js v22.23.3 A2A v1.0.1 reference server)
const SUPPORTED_VERSION = '1.0';
const TERMINAL_STATES = new Set([
  'TASK_STATE_COMPLETED',
  'TASK_STATE_FAILED',
  'TASK_STATE_CANCELED',
  'TASK_STATE_REJECTED',
]);

// 1) Version negotiation: missing header defaults to 0.3 per v1.0.1 (§3.6) -> reject with -32009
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

// 2) SendMessage multi-turn guard: reject follow-up messages on terminal tasks (-32004)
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

Running six automated contract tests (`node --test a2a.test.mjs`, 6/6 passing in 205 ms) and the end-to-end client demo against this server confirmed the multi-turn lifecycle and terminal rejection behavior. In Turn 1, omitting the target environment (`staging` or `prod`) pauses the task in `TASK_STATE_INPUT_REQUIRED`. In Turn 2, sending `"Target environment is prod"` with the same `taskId` and `contextId` completes the task with structured `artifacts[]`. Calling `CancelTask` afterward triggers `-32002` (`TaskNotCancelableError`).

```json
// Turn 1 (missing environment) -> TASK_STATE_INPUT_REQUIRED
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

// Turn 2 (same taskId/contextId with "Target environment is prod") -> TASK_STATE_COMPLETED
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

// CancelTask on a completed task -> TaskNotCancelableError (-32002)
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

You can also see the ProtoJSON `oneof` rule in action here: `Part` drops the legacy `kind` field, serializing plain text under `text` and structured JSON payloads under `data`.

## 5. Enterprise security model and Agent Card trust

When agents communicate across organizational boundaries, authentication and card integrity have to be explicit at the protocol level. In `a2a.proto` `v1.0.1` (lines 495–645), `SecurityScheme` aligns with the **OpenAPI 3.2 Security Scheme Object**.

Because A2A serializes through ProtoJSON, `SecurityScheme` wraps each scheme inside a `oneof scheme` field. That's why the Agent Card in Section 2 nested `"httpAuthSecurityScheme"` under `"bearerAuth"` and encoded `securityRequirements` as `[{ "schemes": { "bearerAuth": { "list": [] } } }]` instead of flat OpenAPI YAML.

Four design rules govern A2A `v1.0.1` security:

1. **Transport-layer authentication only**: Credentials—API keys, HTTP Bearer tokens, OAuth 2.0 (PKCE and Device Code; legacy `implicit` and `password` flows are deprecated), OpenID Connect (OIDC), and mTLS—travel in **HTTP/gRPC headers or TLS**, never inside JSON-RPC `params`. In the local reference server, any request missing a valid `Authorization: Bearer <token>` header is rejected with HTTP `401` before JSON-RPC parsing runs:
   ```text
   HTTP/1.1 401 Unauthorized
   WWW-Authenticate: Bearer realm="a2a-v1"
   {"error":"unauthorized","message":"Missing or invalid Bearer token in Authorization header."}
   ```
2. **Secondary authorization pause (`TASK_STATE_AUTH_REQUIRED`)**: Even after a client authenticates to the remote agent, the agent may need user-scoped permissions for a downstream SaaS API mid-task. It transitions to `TASK_STATE_AUTH_REQUIRED`, pauses execution, and returns instructions for completing the secondary consent step.
3. **Signed public Agent Cards (`AgentCardSignature`)**: Because `/.well-known/agent-card.json` is often publicly readable for discovery, `v1.0.1` defines an optional `signatures[]` (`AgentCardSignature`) field combining JWS (RFC 7515) with JSON Canonicalization Scheme (JCS, RFC 8785) to detect proxy tampering or agent spoofing.
4. **Two-tier disclosure (`capabilities.extendedAgentCard`)**: You can expose minimal metadata and auth schemes in the public card, then serve sensitive internal skills and schemas only to authenticated clients through the extended Agent Card operation.

*(Verification scope: I tested the HTTP Bearer `401` rejection directly on the local reference server. OAuth 2.0 PKCE, mTLS handshakes, JWS+JCS signature verification, and extended card retrieval are summarized from the official `a2a.proto` `v1.0.1` definition.)*

## 6. How Stateless MCP (2026-07-28) and A2A v1.0 divide responsibilities

Developers asked "MCP or A2A?" back in 2025, and the question got sharper in 2026. As I covered in [Stateless MCP (2026-07-28) architecture](/en/posts/mcp-2026-07-28-stateless-modern-architecture/) and the [MCP specification mandatory requirements checklist](/en/posts/mcp-spec-mandatory-requirements-checklist/), **MCP `2026-07-28` also supports asynchronous `io.modelcontextprotocol/tasks` extensions and mid-flight user input via MRTR (`InputRequiredResult`)**.

Even with those additions, the two protocols don't replace each other. They solve **vertical** and **horizontal** problems:

- **MCP (vertical / depth)**: Connects one agent to **tools, data sources, and prompts**—databases, internal APIs, filesystems, and CI systems. Modern MCP (`2026-07-28`) dropped `initialize` and `Mcp-Session-Id` in favor of a **fully stateless core** where every request describes itself through `_meta`. Its `tasks` extension and MRTR handle long-running tool calls or missing tool arguments; the tool server doesn't own an autonomous conversation or multi-step reasoning state.
- **A2A (horizontal / reach)**: Connects **autonomous agents** that have independent implementations, prompts, and toolsets. A remote agent manages its own multi-turn state via `contextId` and `taskId`, returns structured `Artifact` outputs, advertises capabilities through `/.well-known/agent-card.json` with optional JWS signatures, and pushes updates over SSE or Webhooks.

| Comparison axis | Stateless MCP (`2026-07-28`) | A2A `v1.0` (`v1.0.1`) |
| :--- | :--- | :--- |
| **Direction and target** | Vertical (agent → tools, data, prompts) | Horizontal (client agent ↔ remote autonomous agent) |
| **State ownership** | **Stateless core** (self-describing `_meta`, no session state) | **Stateful task lifecycle** (`contextId`, `taskId`, `TaskState`) |
| **Dynamic discovery** | `server/discover`, `tools/list` (tool schemas) | `/.well-known/agent-card.json` + `skills` + `AgentCardSignature` |
| **Async and mid-flight input** | `io.modelcontextprotocol/tasks` extension, MRTR (`InputRequiredResult`) | Core `TaskState` (`INPUT_REQUIRED` / `AUTH_REQUIRED`), SSE, Webhook |
| **Trust and encapsulation** | Caller directly controls tool inputs and outputs (transparent call) | Remote agent hides internal reasoning, tools, and memory (opaque delegation) |
| **Transport bindings** | `stdio`, Streamable HTTP (`Mcp-Method` / `Mcp-Name`) | `JSONRPC`, `GRPC`, `HTTP+JSON` (SSE + Webhook push) |

In production, you pair them in a **two-tier stack: A2A on the outside, MCP on the inside**. An orchestrator delegates a rollout check to a remote deployment-review agent over A2A v1.0. Internally, that review agent calls Stateless MCP servers to inspect Kubernetes cluster state and Git diffs, then returns only the final pre-flight checklist `Artifact` over A2A.

```mermaid
flowchart TD
    U["Client agent<br/>(Orchestrator)"] -->|"A2A v1.0 (horizontal)<br/>SendMessage / SSE"| R["Remote deployment reviewer<br/>(Opaque boundary)"]
    R -->|"Stateless MCP (vertical)<br/>tools/call"| M1["Kubernetes MCP server"]
    R -->|"Stateless MCP (vertical)<br/>tools/call"| M2["Git / CI MCP server"]
    M1 --> D1["Cluster API"]
    M2 --> D2["Repo & pipeline"]
```

Keeping this boundary intact lets each agent hide its internal MCP tool catalog behind a stable A2A contract, while MCP servers scale horizontally without sticky sessions.

## 7. Choosing between coding-agent subagents and external A2A

One practical question remains: should you use A2A for coding-agent subagents—such as Claude Code Subagents (`.claude/agents/`) and Agent Teams, OpenAI Codex Subagents, or Antigravity Subagents and Swarm—or for multi-agent workflows inside a single application?

No. **Skip A2A for coding-agent subagents and in-process multi-agent apps.** As discussed in [context engineering and coding-agent memory design](/en/posts/context-engineering-agent-memory-coding-agents/) and [multi-agent orchestration patterns](/en/posts/multi-agent-orchestration-patterns-and-delegation/), coding-agent subagents exist to **isolate Git worktrees and context windows with minimal latency inside a single trust boundary**, not to bridge independent organizations.

You can draw the boundary cleanly using three criteria: trust boundary, runtime heterogeneity, and deployment independence.

| Architecture tier | Typical examples | Recommended mechanism | Why |
| :--- | :--- | :--- | :--- |
| **1. Single codebase / single trust boundary** | Claude Code / Codex / Antigravity subagents & swarms; single-service LangGraph or Spring AI graphs | **Built-in subagents / in-process delegation** | Shared repository and Git worktrees, zero serialization or auth overhead, low-latency context isolation |
| **2. Multi-team internal / heterogeneous runtimes** | Spring AI (payments) ↔ LangGraph (data) ↔ ADK (infra) microservices | **Internal A2A v1.0** (`GRPC` or `JSONRPC` + mTLS/OIDC) | Decouples frameworks, allows independent team deploys, unifies errors, cancellation, and retries via `TaskState` |
| **3. Cross-organization / B2B / vendor boundary** | External SaaS or partner specialist agents | **External A2A v1.0** (`agent-card.json` + JWS + OAuth 2.0 PKCE + Webhook) | Opaque black-box collaboration, verifiable public cards, disconnected long-running callbacks |

### When not to use A2A

Splitting a single-app prompt pipeline—say, a researcher, writer, and reviewer running inside one service owned by one team—into separate A2A servers is textbook over-engineering. You take on Agent Card lifecycle management, HTTP/gRPC serialization, version negotiation, transport auth, and distributed tracing without gaining the one thing A2A actually buys you: opaque collaboration across heterogeneous runtimes or organizational boundaries. Inside one trust boundary, function calls, framework-native subagents, or a plain message queue will be faster and simpler to operate.

> **Three production pitfalls when adopting A2A v1.0**
> 1. **Missing `A2A-Version` header**: Per `v1.0.1`, an empty header defaults to `0.3`. If a client omits it or an API gateway strips it in front of a `v1.0`-only server, calls fail with `-32009` (`VersionNotSupportedError`).
> 2. **Reusing terminal `taskId`s**: Sending a retry `SendMessage` to a `TASK_STATE_COMPLETED` or `TASK_STATE_FAILED` task fails with `-32004` (`UnsupportedOperationError`). Start a fresh `taskId` for retries or follow-ups, carrying over `contextId` only if you want shared conversation history.
> 3. **Mixing `v0.3` tutorial snippets with `v1.0` servers**: Legacy paths (`/.well-known/agent.json`), lowercase methods (`message/send`), and `kind: "text"` parts won't interoperate with `v1.0`. Standardize on `a2a-sdk >= 1.4` or `@a2a-js/sdk >= 1.3` from day one, and isolate legacy `v0.3` adapters if you must support older callers.
{: .prompt-warning }

### Pre-adoption checklist

1. **Verify the trust and deployment boundary**: Is the target agent deployed independently by another team, framework, or organization? If not, default to built-in subagents or in-process orchestration.
2. **Separate A2A from MCP**: Use A2A v1.0 for horizontal goal delegation between agents and Stateless MCP (`2026-07-28`) for vertical tool, database, and API access inside each agent.
3. **Lock the `v1.0.1` wire contract in tests**: Assert `/.well-known/agent-card.json`, `supportedInterfaces`, `A2A-Version: 1.0`, PascalCase JSON-RPC methods, `SCREAMING_SNAKE_CASE` state enums, and ProtoJSON `oneof` parts on both client and server.
4. **Match transport and guard terminal states**: Pick sync, SSE (`SendStreamingMessage` / `GET /tasks/{id}:subscribe`), or Webhook (`PushNotificationConfig` CRUD) based on runtime duration, and test `-32002` (`TaskNotCancelableError`) and `-32004` (`UnsupportedOperationError`) on terminal tasks.
5. **Keep credentials out of RPC payloads**: Pass OAuth 2.0 PKCE, mTLS, or Bearer tokens in transport headers, and decide up front whether public Agent Cards need `AgentCardSignature` (JWS+JCS) or `extendedAgentCard` separation.

### References

{% linkpreview "https://a2a-protocol.org/latest/specification/" %}

{% linkpreview "https://github.com/a2aproject/A2A" %}

{% linkpreview "https://modelcontextprotocol.io/specification/2026-07-28/changelog" %}
