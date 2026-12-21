---
title: "TypeScript 공식 MCP SDK로 STDIO와 Streamable HTTP 서버 구축하기"
description: "@modelcontextprotocol/sdk@1.32.3과 Zod v4로 STDIO·Streamable HTTP MCP 서버·클라이언트를 구현하고, stdout 오염·오류 래핑·세션 수명 함정을 실측 검증합니다."
date: 2026-12-21 15:00:00 +0900
tags: [mcp, typescript, json-schema, sse, testing]
alt_url: /en/posts/mcp-official-sdk-server-client-guide/
mermaid: true
---

> `@modelcontextprotocol/sdk@1.32.3`과 `zod@4.6.7`로 STDIO와 Streamable HTTP MCP 서버·클라이언트를 구축하고, 실무에서 자주 부딪히는 `stdout` 프레임 손상, `McpServer` 오류 자동 래핑, 싱글턴 재사용 충돌, 세션 수명 관리까지 로컬 실행으로 확인한 결과를 정리합니다.

> 본 글의 모든 코드와 출력은 macOS `26.7.1`, Node.js `v22.23.3`, TypeScript `5.8.3`, `@modelcontextprotocol/sdk@1.32.3`, `zod@4.6.7`, `@modelcontextprotocol/inspector@2.20.0` 환경에서 외부 API 없이 로컬 STDIO 파이프와 `127.0.0.1` 루프백 HTTP로 직접 실행해 확인했습니다.
{: .prompt-info }

---

## 1. SDK 버전 경계와 전송 계층 선택 기준

TypeScript로 MCP(Model Context Protocol) 서버를 처음 구현할 때 가장 먼저 확인해야 할 사항은 **설치한 SDK 패키지가 어떤 MCP 스펙 버전을 구현하는지**입니다. npm의 `latest` 태그로 배포되는 `@modelcontextprotocol/sdk@1.32.3`의 `LATEST_PROTOCOL_VERSION`은 **`2025-11-25`**이며, 지원 버전 목록은 `['2025-11-25', '2025-06-18', '2025-03-26', '2024-11-05', '2024-10-07']`입니다. `initialize` 핸드셰이크, `Mcp-Session-Id`, Streamable HTTP, `outputSchema`/`structuredContent`를 모두 이 패키지 하나로 다룰 수 있습니다.

반면 `initialize`와 세션을 제거한 `2026-07-28` Modern Stateless 스펙은 v1 통합 패키지가 아니라 v2 분리 패키지(`@modelcontextprotocol/server`, `@modelcontextprotocol/client`)에서 제공합니다. 프로토콜 차원의 필수 요구사항은 [MCP 스펙 필수 요구사항 체크리스트](/posts/mcp-spec-mandatory-requirements-checklist/)에서, `2026-07-28` Stateless 프로토콜 구현은 [Stateless MCP 2026-07-28 프로토콜 구현](/posts/stateless-mcp-2026-07-28-protocol-implementation/)에서 별도로 다룹니다. Java/Kotlin 백엔드에서 프레임워크 어노테이션으로 MCP 서버를 띄우는 방식이 필요하다면 [Spring Boot MCP Server(STDIO / Streamable HTTP) 구축 가이드](/posts/spring-ai-mcp-server-stdio-webmvc/)가 더 적합합니다.

전송 계층은 배포 환경과 세션 요구사항에 따라 아래 기준으로 고릅니다.

| 기준 | STDIO (`StdioServerTransport`) | Streamable HTTP Stateless | Streamable HTTP Stateful |
| :--- | :--- | :--- | :--- |
| 실행 모델 | 호스트가 자식 프로세스 직접 실행 | 원격 HTTP `POST /mcp` 독립 처리 | 원격 HTTP `POST`/`GET`/`DELETE /mcp` |
| 세션 헤더(`mcp-session-id`) | 없음 (프로세스 수명 = 연결 수명) | 미발급 (`sessionIdGenerator: undefined`) | `initialize` 시 UUID 발급 및 검증 |
| `McpServer` 인스턴스 수명 | 프로세스당 1개 | **요청당 1개 생성 후 `close()`** | **세션당 1개 생성 후 종료 시 `close()`** |
| 수평 확장(멀티 인스턴스) | 해당 없음 (로컬 단일 사용자) | 로드밸런서 뒤 무상태 확장 용이 | Sticky Session 또는 외부 상태 스토어 필요 |
| 적합한 용도 | 로컬 CLI, IDE, 데스크톱 에이전트 | 단순 조회/실행 API, 서버리스, 사내 게이트웨이 | 서버 푸시 알림, 장기 SSE 스트림, 세션 상태 유지 |

**언제 각 방식을 쓰지 말아야 하는지도 분명합니다.** STDIO는 멀티 테넌트 원격 서비스에 맞지 않으며, 프로세스 표준 출력이 곧 프로토콜 채널이라 서드파티 라이브러리의 `console.log()` 한 줄로도 연결이 깨질 수 있습니다. 반대로 Streamable HTTP Stateless 모드는 서버가 클라이언트에게 비동기 알림(`notifications/...`)이나 Elicitation을 보내야 하는 시나리오에 쓸 수 없습니다. Stateful 모드 역시 단일 프로세스 인메모리 `Map`에 세션을 보관하면 인스턴스가 2대 이상으로 늘어나는 순간 다른 파드로 라우팅된 요청이 `404 Session not found`로 실패합니다.

이 글에서는 도메인 로직을 전송 계층에서 분리하기 위해 `createIssueServer()` 팩토리 함수를 중심에 두고, STDIO·Stateless HTTP·Stateful HTTP 진입점을 얇게 얹는 구조를 사용합니다.

```mermaid
flowchart TD
    F["createIssueServer() 팩토리"]
    S["StdioServerTransport (로컬 파이프)"]
    HS["StreamableHTTP Stateless (요청별 인스턴스)"]
    HF["StreamableHTTP Stateful (세션별 인스턴스)"]
    C["Client / Inspector CLI"]

    F --> S
    F --> HS
    F --> HF
    S --> C
    HS --> C
    HF --> C
```

---

## 2. 프로젝트 구성과 공통 McpServer 팩토리 구현

`@modelcontextprotocol/sdk@1.32.3`은 `peerDependencies`로 `zod ^3.25 || ^4.0`을 선언합니다. 이번 실험에서는 Node.js `v22.23.3`, TypeScript `5.8.3`, `zod@4.6.7` 단일 버전 조합으로 프로젝트를 구성했고, `tsc --noEmit`과 `tsc` 빌드 모두 타입 오류나 `TS2589`(과도한 타입 인스턴스화) 없이 통과하는 것을 확인했습니다.

```json
// package.json
{
  "name": "issue-tracker-mcp",
  "version": "1.0.0",
  "private": true,
  "type": "module",
  "scripts": {
    "typecheck": "tsc --noEmit",
    "build": "tsc",
    "start:stdio": "tsx src/stdio-server.ts",
    "start:http-stateless": "tsx src/http-stateless-server.ts",
    "start:http-stateful": "tsx src/http-stateful-server.ts"
  },
  "dependencies": {
    "@modelcontextprotocol/sdk": "1.32.3",
    "zod": "4.6.7"
  },
  "devDependencies": {
    "@types/node": "^22.15.0",
    "tsx": "^4.19.3",
    "typescript": "^5.8.3"
  }
}
```

```json
// tsconfig.json
{
  "compilerOptions": {
    "target": "ES2022",
    "module": "NodeNext",
    "moduleResolution": "NodeNext",
    "strict": true,
    "esModuleInterop": true,
    "skipLibCheck": true,
    "outDir": "dist",
    "rootDir": "src"
  },
  "include": ["src/**/*.ts"]
}
```

이제 도구(Tools), 리소스(Resources), 프롬프트(Prompts)를 모두 등록하는 `src/server-factory.ts`를 작성합니다. 도메인은 외부 키 없이 로컬에서 재현할 수 있는 인메모리 이슈 트래커(`ISS-101`, `ISS-102`)입니다.

```ts
// src/server-factory.ts
import {
  McpServer,
  ResourceTemplate,
} from "@modelcontextprotocol/sdk/server/mcp.js";
import { ErrorCode, McpError } from "@modelcontextprotocol/sdk/types.js";
import { z } from "zod";

export interface Issue {
  id: string;
  title: string;
  status: "open" | "in_progress" | "closed";
  priority: "low" | "medium" | "high";
  assignee: string;
}

const initialIssues: Issue[] = [
  {
    id: "ISS-101",
    title: "Fix STDIO stdout pollution from debug logger",
    status: "open",
    priority: "high",
    assignee: "alice",
  },
  {
    id: "ISS-102",
    title: "Add stateless Streamable HTTP factory lifecycle",
    status: "in_progress",
    priority: "medium",
    assignee: "bob",
  },
];

export function createIssueServer(): McpServer {
  const issues = new Map<string, Issue>(
    initialIssues.map((issue) => [issue.id, { ...issue }]),
  );

  const server = new McpServer({
    name: "issue-tracker-mcp",
    version: "1.0.0",
  });

  const issueSchema = {
    id: z.string(),
    title: z.string(),
    status: z.enum(["open", "in_progress", "closed"]),
    priority: z.enum(["low", "medium", "high"]),
    assignee: z.string(),
  };

  // 1. Tool: inputSchema + outputSchema + structuredContent
  server.registerTool(
    "get_issue",
    {
      title: "Get Issue",
      description: "Fetch an issue by ID (e.g. ISS-101).",
      inputSchema: {
        id: z
          .string()
          .regex(/^ISS-\d+$/, "Issue ID must match ISS-<number> format"),
      },
      outputSchema: issueSchema,
    },
    async ({ id }) => {
      const issue = issues.get(id);
      if (!issue) {
        return {
          isError: true,
          content: [
            {
              type: "text",
              text: `Issue ${id} not found. Available IDs: ${[...issues.keys()].join(", ")}`,
            },
          ],
        };
      }

      return {
        content: [{ type: "text", text: JSON.stringify(issue) }],
        structuredContent: { ...issue },
      };
    },
  );

  server.registerTool(
    "create_issue",
    {
      title: "Create Issue",
      description: "Create a new issue in the in-memory tracker.",
      inputSchema: {
        title: z.string().min(3),
        priority: z.enum(["low", "medium", "high"]).default("medium"),
        assignee: z.string().default("unassigned"),
      },
      outputSchema: issueSchema,
    },
    async ({ title, priority, assignee }) => {
      const id = `ISS-${101 + issues.size}`;
      const created: Issue = { id, title, status: "open", priority, assignee };
      issues.set(id, created);

      return {
        content: [{ type: "text", text: JSON.stringify(created) }],
        structuredContent: { ...created },
      };
    },
  );

  // 2. Resource: 고정 URI와 ResourceTemplate
  server.registerResource(
    "issue-list",
    "issue://list",
    {
      title: "Issue List",
      description: "All issues currently stored in the tracker",
      mimeType: "application/json",
    },
    async (uri) => ({
      contents: [
        {
          uri: uri.href,
          mimeType: "application/json",
          text: JSON.stringify([...issues.values()], null, 2),
        },
      ],
    }),
  );

  server.registerResource(
    "issue-detail",
    new ResourceTemplate("issue://{id}", {
      list: async () => ({
        resources: [...issues.values()].map((issue) => ({
          uri: `issue://${issue.id}`,
          name: issue.id,
          title: issue.title,
          mimeType: "application/json",
        })),
      }),
    }),
    {
      title: "Issue Detail",
      description: "Single issue resource addressed by ID",
      mimeType: "application/json",
    },
    async (uri, variables) => {
      const id = Array.isArray(variables.id) ? variables.id[0] : variables.id;
      const issue = issues.get(id);
      if (!issue) {
        throw new McpError(
          ErrorCode.InvalidParams,
          `Resource not found: ${uri.href}`,
        );
      }
      return {
        contents: [
          {
            uri: uri.href,
            mimeType: "application/json",
            text: JSON.stringify(issue, null, 2),
          },
        ],
      };
    },
  );

  // 3. Prompt: 인자 스키마를 포함한 프롬프트 템플릿
  server.registerPrompt(
    "triage_issue",
    {
      title: "Triage Issue",
      description: "Generate a triage checklist prompt for an issue ID",
      argsSchema: {
        id: z.string(),
        tone: z.enum(["concise", "detailed"]).optional(),
      },
    },
    ({ id, tone }) => {
      const style = tone ?? "concise";
      return {
        messages: [
          {
            role: "user",
            content: {
              type: "text",
              text: `Review issue ${id} in a ${style} style. Summarize impact, root cause hypothesis, and next action.`,
            },
          },
        ],
      };
    },
  );

  return server;
}
```

여기서 `registerTool()`의 `outputSchema`와 `structuredContent` 규칙을 눈여겨봐야 합니다. `outputSchema`를 선언하면 `tools/list` 응답에 JSON Schema Draft-07 형식의 `inputSchema`와 `outputSchema`가 함께 노출됩니다. 핸들러가 정상 결과를 반환할 때는 **`structuredContent`와 `content`를 둘 다 돌려주는 편이 안전**합니다. `structuredContent`를 생략하거나 `outputSchema` 규격에 어긋나는 값(예: `status` enum에 없는 `"archived"`나 필수 필드 누락, 타입 불일치)을 반환하면 SDK의 `validateToolOutput()` 단계에서 즉시 차단되며 `MCP error -32602: Output validation error: ...` 메시지가 생성됩니다. 반대로 `structuredContent`를 아직 읽지 못하는 구형 클라이언트를 위해 직렬화한 텍스트를 `content`에 함께 담아 두면 호환성이 유지됩니다.

---

## 3. 오류 처리 경계: 스펙 원칙과 McpServer 실측 차이

MCP 도구 핸들러를 작성할 때 가장 흔한 질문은 “비즈니스 실패 시 `{ isError: true }`를 반환해야 하는가, `throw new McpError(...)`를 던져야 하는가”입니다.

MCP 스펙의 원칙은 명확합니다. 존재하지 않는 ID 조회나 외부 API 실패 같은 **도구 실행(비즈니스) 오류**는 JSON-RPC `result` 채널에 `isError: true`로 담아 LLM이 오류 메시지를 읽고 재시도·복구할 수 있게 합니다. 반면 잘못된 JSON-RPC 요청이나 프로토콜 위반은 JSON-RPC `error` 채널(`code: -32601`, `-32602` 등)로 내려보내 호스트/클라이언트 계층이 예외로 처리하도록 구분합니다.

그런데 **`@modelcontextprotocol/sdk@1.32.3`의 고수준 `McpServer`로 실제 와이어 응답을 측정해 보니, 스펙의 원칙적 구분과 다른 중요한 동작이 확인**되었습니다.

`node_modules/@modelcontextprotocol/sdk/dist/esm/server/mcp.js`의 `McpServer.setToolRequestHandlers()` 내부를 보면 `CallToolRequestSchema` 핸들러 전체가 `try ... catch`로 감싸여 있습니다.

```js
// @modelcontextprotocol/sdk@1.32.3 — dist/esm/server/mcp.js (발췌)
catch (error) {
  if (error instanceof McpError) {
    if (error.code === ErrorCode.UrlElicitationRequired) {
      throw error; // CallToolResult로 감싸지 않고 호출자에게 그대로 전달
    }
  }
  return this.createToolError(
    error instanceof Error ? error.message : String(error),
  );
}
```

즉, `McpServer.registerTool()`을 사용하면 **`ErrorCode.UrlElicitationRequired`를 제외한 모든 오류**(존재하지 않는 도구, 입력·출력 스키마 위반, 핸들러 내부의 `throw new McpError(...)`, 일반 `throw new Error(...)`)가 JSON-RPC `error` 채널이 아니라 **`isError: true`를 포함한 HTTP 200 JSON-RPC `result` 채널로 자동 래핑**됩니다.

실제 Stateless HTTP 서버(`enableJsonResponse: true`)에 9가지 실패 케이스를 직접 보내고 와이어 응답과 `Client` SDK 거동을 대조한 결과는 다음과 같습니다.

| 호출 케이스 | HTTP 상태 | JSON-RPC 채널 | 실제 와이어 응답 요약 | `Client` SDK 거동 |
| :--- | :---: | :---: | :--- | :--- |
| 비즈니스 실패 (`get_issue("ISS-999")`, `isError: true` 반환) | `200` | `result` | `{"result":{"content":[{"type":"text","text":"Issue ISS-999 not found..."}],"isError":true}}` | `callTool()` 정상 resolve (`result.isError === true`) |
| 핸들러 내 `throw new McpError(InvalidParams, ...)` | `200` | `result` | `{"result":{"content":[{"type":"text","text":"MCP error -32602: Explicit McpError: bad filter"}],"isError":true}}` | `callTool()` 정상 resolve (`result.isError === true`) |
| 입력 스키마 위반 (`get_issue("INVALID-ID")`) | `200` | `result` | `{"result":{"content":[{"type":"text","text":"MCP error -32602: Input validation error: ..."}],"isError":true}}` | `callTool()` 정상 resolve (`result.isError === true`) |
| 존재하지 않는 도구 (`non_existent_tool`) | `200` | `result` | `{"result":{"content":[{"type":"text","text":"MCP error -32602: Tool non_existent_tool not found"}],"isError":true}}` | `callTool()` 정상 resolve (`result.isError === true`) |
| 핸들러 내 일반 `throw new Error(...)` | `200` | `result` | `{"result":{"content":[{"type":"text","text":"Unexpected internal failure: db timeout"}],"isError":true}}` | `callTool()` 정상 resolve (`result.isError === true`) |
| `outputSchema` 위반 / `structuredContent` 누락 | `200` | `result` | `{"result":{"content":[{"type":"text","text":"MCP error -32602: Output validation error: ..."}],"isError":true}}` | `callTool()` 정상 resolve (`result.isError === true`) |
| `resources/read` 내 `throw new McpError(InvalidParams, ...)` | `200` | **`error`** | `{"error":{"code":-32602,"message":"MCP error -32602: Resource not found: issue://ISS-999"}}` | **`readResource()`가 `McpError(-32602)` 예외 throw** |
| 알 수 없는 JSON-RPC 메서드 (`unknown/method`) | `200` | **`error`** | `{"error":{"code":-32601,"message":"Method not found"}}` | **`McpError(-32601)` 예외 throw** |
| `tools/call` 요청 구조 위반 (`params.name` 누락) | `200` | **`error`** | `{"error":{"code":-32603,"message":"[...expected string, received undefined...]"}}` | **`McpError(-32603)` 예외 throw** |

> **실무 주의사항 두 가지**
> 1. **클라이언트 측**: `McpServer` 기반 서버를 호출할 때 `try { await client.callTool(...) } catch`만 작성하면 스키마 위반·없는 도구·핸들러 예외를 전혀 잡지 못합니다. 반환 객체의 `result.isError === true`를 반드시 분기해야 합니다.
> 2. **서버 측**: 핸들러 안에서 잡지 않은 일반 `Error`는 `error.message`가 그대로 `createToolError()`를 통해 LLM 컨텍스트로 노출됩니다. DB 접속 정보나 내부 예외 메시지가 새지 않도록 핸들러 경계에서 명시적으로 `try/catch`해 정제된 `{ isError: true, content: [...] }`를 반환해야 합니다. 저수준 `Server.setRequestHandler(CallToolRequestSchema, ...)`를 직접 쓰는 경우에만 `throw new McpError(...)`가 JSON-RPC `error` 채널로 직행합니다.
{: .prompt-warning }

---

## 4. STDIO 서버 구현과 stdout 오염 함정 검증

STDIO 전송은 서버 프로세스의 `stdin`으로 JSON-RPC 요청을 받고 `stdout`으로 줄 단위 JSON-RPC 응답을 내보냅니다. 따라서 `src/stdio-server.ts`에서는 모든 진단 로그를 `console.error()`(`stderr`)로 격리해야 합니다.

```ts
// src/stdio-server.ts
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { createIssueServer } from "./server-factory.js";

async function main() {
  const server = createIssueServer();
  const transport = new StdioServerTransport();

  // STDIO 모드에서는 stdout이 JSON-RPC 전용 채널이므로 로그는 반드시 stderr로 출력
  console.error("MCP STDIO server started on stderr");

  await server.connect(transport);
}

main().catch((error) => {
  console.error("Fatal STDIO server error:", error);
  process.exit(1);
});
```

실제로 `stdout`이 오염될 때 어떤 현상이 벌어지는지 두 가지 패턴으로 재현해 보았습니다.

1. **줄 단위 평문 출력(`console.log("MCP STDIO server started")`)**: 클라이언트의 `StdioClientTransport.onerror`에 즉시 JSON 파싱 오류가 기록됩니다. Node.js 공식 `StdioClientTransport`는 해당 줄을 버리고 다음 줄 JSON을 이어 파싱할 수 있지만, 엄격한 호스트(Claude Desktop 등)에서는 연결이 끊어지는 원인이 됩니다.
2. **개행 없는 평문 출력(`process.stdout.write("DEBUG ")`)**: 평문이 바로 뒤따르는 JSON-RPC `initialize` 응답 프레임 앞에 붙어 버리면서 프레임 자체가 손상됩니다. 이 경우 클라이언트는 파싱 실패에 이어 핸드셰이크 타임아웃으로 완전히 실패합니다.

```text
# 패턴 1: console.log("MCP STDIO server started") 실행 시 StdioClientTransport.onerror
SyntaxError: Unexpected token 'M', "MCP STDIO "... is not valid JSON

# 패턴 2: process.stdout.write("DEBUG ") 실행 시 핸드셰이크 완전 실패
CONNECT FAILED: McpError -32001 MCP error -32001: Request timed out
TRANSPORT ONERROR: [ 'SyntaxError: Unexpected token \'D\', "DEBUG {"re"... is not valid JSON' ]
```

로그를 `console.error()`로만 출력했을 때는 `transport.onerror`가 0건으로 유지되었고, `StdioClientTransport({ stderr: "pipe" })`를 통해 클라이언트 쪽에서 서버의 `stderr` 로그만 별도로 수집할 수 있었습니다. 서드파티 라이브러리(`dotenv` 배너 등)가 `stdout`에 출력하는 경우에도 동일한 문제가 생기므로 실행 직전 초기화 로그를 반드시 점검해야 합니다.

---

## 5. Streamable HTTP 서버의 Stateless와 Stateful 수명 관리

원격 MCP 서버를 구축할 때 가장 자주 만나는 런타임 오류는 `Already connected to a transport`입니다. `McpServer` 내부의 `Protocol` 인스턴스는 한 번에 하나의 `Transport`만 소유하도록 설계되어 있습니다.

싱글턴 `McpServer` 인스턴스 하나를 여러 HTTP 요청에 재사용하면 두 가지 지점에서 즉시 충돌합니다.

- 요청 종료 시 `transport.close()`를 호출하지 않은 경우: **2번째 순차 요청**에서 바로 실패합니다.
- `res.on("close", () => transport.close())`를 붙였더라도: 비동기 I/O(실험에서는 80ms 지연 도구)를 처리하는 도중 **동시 요청 2건이 겹치면 2번째 요청**이 HTTP 500으로 실패합니다.

```json
// 싱글턴 McpServer 재사용 시 실제 HTTP 500 응답
{
  "jsonrpc": "2.0",
  "error": {
    "code": -32603,
    "message": "Already connected to a transport. Call close() before connecting to a new transport, or use a separate Protocol instance per connection."
  },
  "id": null
}
```

### Stateless Streamable HTTP: 요청별 팩토리 생성

Stateless 모드에서는 `sessionIdGenerator: undefined`로 두고, 요청마다 `createIssueServer()`와 `StreamableHTTPServerTransport`를 새로 생성해 연결한 뒤 응답이 닫힐 때 정리합니다. 아래는 Express 같은 추가 프레임워크 없이 Node.js 내장 `node:http`만으로 구성한 `src/http-stateless-server.ts`입니다.

```ts
// src/http-stateless-server.ts
import { createServer as createHttpServer, IncomingMessage } from "node:http";
import { StreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/streamableHttp.js";
import { createIssueServer } from "./server-factory.js";

const PORT = Number(process.env.PORT ?? 3101);
const ENABLE_JSON_RESPONSE = process.env.JSON_RESPONSE === "1";

async function readJsonBody(req: IncomingMessage): Promise<unknown> {
  const chunks: Buffer[] = [];
  for await (const chunk of req) {
    chunks.push(typeof chunk === "string" ? Buffer.from(chunk) : chunk);
  }
  const raw = Buffer.concat(chunks).toString("utf8");
  return raw ? JSON.parse(raw) : undefined;
}

const httpServer = createHttpServer(async (req, res) => {
  const url = new URL(req.url ?? "/", `http://${req.headers.host ?? "127.0.0.1"}`);
  if (url.pathname !== "/mcp") {
    res.writeHead(404, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ error: "Not Found" }));
    return;
  }

  if (req.method !== "POST") {
    res.writeHead(405, { "Content-Type": "application/json" });
    res.end(
      JSON.stringify({
        jsonrpc: "2.0",
        error: { code: -32000, message: "Method not allowed in stateless mode." },
        id: null,
      }),
    );
    return;
  }

  const server = createIssueServer();
  const transport = new StreamableHTTPServerTransport({
    sessionIdGenerator: undefined,
    enableJsonResponse: ENABLE_JSON_RESPONSE,
  });

  try {
    const body = await readJsonBody(req);
    res.on("close", () => {
      void transport.close();
      void server.close();
    });

    await server.connect(transport);
    await transport.handleRequest(req, res, body);
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    console.error("Stateless HTTP request error:", message);
    if (!res.headersSent) {
      res.writeHead(500, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify({
          jsonrpc: "2.0",
          error: { code: -32603, message },
          id: null,
        }),
      );
    }
  }
});

httpServer.listen(PORT, "127.0.0.1", () => {
  console.error(
    `Stateless MCP HTTP server listening on http://127.0.0.1:${PORT}/mcp (jsonResponse=${ENABLE_JSON_RESPONSE})`,
  );
});
```

`enableJsonResponse` 옵션에 따른 와이어 응답 차이와 동시성 검증 결과도 확인했습니다. 기본값(`false`)은 `Content-Type: text/event-stream`으로 `event: message` 프레임을 돌려주고, `true`로 켜면 `Content-Type: application/json`으로 단일 JSON을 반환합니다. 두 모드 모두 `mcp-session-id` 헤더 없이 `Promise.all` 동시 5건 요청이 전부 `[200, 200, 200, 200, 200]`과 `structuredContent`를 반환했습니다.

```text
# 기본 SSE 모드 (enableJsonResponse: false) -> Content-Type: text/event-stream
event: message
data: {"result":{"content":[{"type":"text","text":"..."}],"structuredContent":{...}},"jsonrpc":"2.0","id":1}

# JSON 응답 모드 (enableJsonResponse: true) -> Content-Type: application/json
{"result":{"content":[{"type":"text","text":"..."}],"structuredContent":{...}},"jsonrpc":"2.0","id":1}
```

### Stateful Streamable HTTP: 세션 맵과 종료 정리

세션 상태를 유지하거나 서버 푸시 스트림(`GET /mcp`)이 필요하다면 `sessionIdGenerator: () => randomUUID()`로 Stateful 모드를 구성합니다. 핵심은 **`initialize` 요청만 새 세션을 만들도록 `isInitializeRequest(body)`로 막고**, 발급된 `mcp-session-id`를 `Map`에 `{ server, transport }` 쌍으로 저장했다가 `DELETE /mcp`나 `transport.onclose` 시점에 확실히 정리하는 것입니다.

```ts
// src/http-stateful-server.ts (핵심 발췌 — readJsonBody와 /mcp 경로 검사는 Stateless와 동일)
import { randomUUID } from "node:crypto";
import { createServer as createHttpServer } from "node:http";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/streamableHttp.js";
import { isInitializeRequest } from "@modelcontextprotocol/sdk/types.js";
import { createIssueServer } from "./server-factory.js";

interface SessionEntry {
  server: McpServer;
  transport: StreamableHTTPServerTransport;
}

const PORT = Number(process.env.PORT ?? 3102);
const sessions = new Map<string, SessionEntry>();

// 요청 핸들러 내부에서 세션 헤더 추출
const sessionIdHeader = req.headers["mcp-session-id"];
const sessionId = Array.isArray(sessionIdHeader) ? sessionIdHeader[0] : sessionIdHeader;

// POST /mcp 처리 분기
if (req.method === "POST") {
  const body = await readJsonBody(req);

  if (sessionId) {
    const existing = sessions.get(sessionId);
    if (!existing) {
      res.writeHead(404, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify({
          jsonrpc: "2.0",
          error: { code: -32001, message: `Session not found: ${sessionId}` },
          id: null,
        }),
      );
      return;
    }
    await existing.transport.handleRequest(req, res, body);
    return;
  }

  if (!isInitializeRequest(body)) {
    res.writeHead(400, { "Content-Type": "application/json" });
    res.end(
      JSON.stringify({
        jsonrpc: "2.0",
        error: {
          code: -32000,
          message: "Bad Request: Missing mcp-session-id header for non-initialize request",
        },
        id: null,
      }),
    );
    return;
  }

  const server = createIssueServer();
  const transport = new StreamableHTTPServerTransport({
    sessionIdGenerator: () => randomUUID(),
    onsessioninitialized: (id) => {
      sessions.set(id, { server, transport });
    },
    onsessionclosed: (id) => {
      sessions.delete(id);
    },
  });

  transport.onclose = () => {
    if (transport.sessionId && sessions.has(transport.sessionId)) {
      sessions.delete(transport.sessionId);
    }
    void server.close();
  };

  await server.connect(transport);
  await transport.handleRequest(req, res, body);
  return;
}

// GET /mcp (SSE 스트림) 및 DELETE /mcp (세션 종료)는 유효한 mcp-session-id 검증 후 위임
if (req.method === "GET" || req.method === "DELETE") {
  if (!sessionId) {
    res.writeHead(400, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ jsonrpc: "2.0", error: { code: -32000, message: "Bad Request: Missing mcp-session-id header" }, id: null }));
    return;
  }
  const existing = sessions.get(sessionId);
  if (!existing) {
    res.writeHead(404, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ jsonrpc: "2.0", error: { code: -32001, message: `Session not found: ${sessionId}` }, id: null }));
    return;
  }
  await existing.transport.handleRequest(req, res);
}
```

이 Stateful 서버에 세션 수명 전체를 순차 호출한 실측 결과는 다음과 같습니다.

```text
Missing session ID        => HTTP 400 (code: -32000)
Invalid session ID        => HTTP 404 (code: -32001)
initialize                => HTTP 200, mcp-session-id: <uuid>, protocolVersion: "2025-11-25"
notifications/initialized => HTTP 202
Valid session tools/list  => HTTP 200
DELETE /mcp               => HTTP 200
Post-DELETE tools/list    => HTTP 404 (code: -32001)
```

---

## 6. TypeScript Client와 MCP Inspector CLI로 종단 간 검증

서버 구현이 끝나면 Claude Desktop 같은 외부 호스트를 띄우기 전에 **공식 `Client` SDK 통합 테스트**와 **`@modelcontextprotocol/inspector --cli`** 두 단계로 계약을 검증할 수 있습니다.

### 공식 TypeScript Client로 STDIO·HTTP 계약 패리티 검증

동일한 `createIssueServer()` 팩토리를 STDIO와 Streamable HTTP 양쪽에 연결했을 때, 리소스 목록·URI 템플릿·리소스 읽기·프롬프트 목록·프롬프트 조회 5가지 API 응답이 완전히 같은지 `assert.deepStrictEqual`로 검증했습니다.

```ts
// src/verify-parity.ts (통합 검증 발췌)
import assert from "node:assert/strict";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";

const stdioTransport = new StdioClientTransport({
  command: "npx",
  args: ["tsx", "src/stdio-server.ts"],
  stderr: "pipe",
});
const stdioClient = new Client({ name: "parity-stdio", version: "1.0.0" });
await stdioClient.connect(stdioTransport);

const httpTransport = new StreamableHTTPClientTransport(
  new URL("http://127.0.0.1:3102/mcp"),
);
const httpClient = new Client({ name: "parity-http", version: "1.0.0" });
await httpClient.connect(httpTransport);

const [stdioResList, httpResList] = await Promise.all([
  stdioClient.listResources(),
  httpClient.listResources(),
]);
const [stdioTemplates, httpTemplates] = await Promise.all([
  stdioClient.listResourceTemplates(),
  httpClient.listResourceTemplates(),
]);
const [stdioRead, httpRead] = await Promise.all([
  stdioClient.readResource({ uri: "issue://ISS-101" }),
  httpClient.readResource({ uri: "issue://ISS-101" }),
]);
const [stdioPrompts, httpPrompts] = await Promise.all([
  stdioClient.listPrompts(),
  httpClient.listPrompts(),
]);
const [stdioPromptGet, httpPromptGet] = await Promise.all([
  stdioClient.getPrompt({
    name: "triage_issue",
    arguments: { id: "ISS-101", tone: "detailed" },
  }),
  httpClient.getPrompt({
    name: "triage_issue",
    arguments: { id: "ISS-101", tone: "detailed" },
  }),
]);

assert.deepStrictEqual(stdioResList, httpResList);
assert.deepStrictEqual(stdioTemplates, httpTemplates);
assert.deepStrictEqual(stdioRead, httpRead);
assert.deepStrictEqual(stdioPrompts, httpPrompts);
assert.deepStrictEqual(stdioPromptGet, httpPromptGet);

await httpTransport.terminateSession();
await httpClient.close();
await stdioClient.close();
```

5개 호출 모두 `assert.deepStrictEqual`을 통과했으며, Stateful HTTP 클라이언트의 `httpTransport.terminateSession()` 호출 시 서버 측 `DELETE /mcp`와 세션 맵 삭제가 함께 실행되는 것도 확인했습니다.

### MCP Inspector CLI로 코드 없이 즉시 검증

클라이언트 코드를 따로 쓰지 않고 CI 파이프라인이나 터미널에서 바로 서버를 점검하려면 `@modelcontextprotocol/inspector@2.20.0 --cli`가 유용합니다.

```bash
# 1. STDIO 서버 tools/list 및 tools/call 검증
npx -y @modelcontextprotocol/inspector@2.20.0 --cli \
  npx tsx src/stdio-server.ts --method tools/list

npx -y @modelcontextprotocol/inspector@2.20.0 --cli \
  npx tsx src/stdio-server.ts --method tools/call \
  --tool-name get_issue --tool-arg id=ISS-101

# 2. Streamable HTTP 서버 검증 (Stateless 3101 / Stateful 3102 동일 플래그)
npx -y @modelcontextprotocol/inspector@2.20.0 --cli \
  http://127.0.0.1:3101/mcp --transport http \
  --method tools/call --tool-name get_issue --tool-arg id=ISS-101
```

STDIO와 Stateless/Stateful HTTP 모두 종료 코드 `0`으로 통과했고, `get_issue` 호출 시 `content`와 `structuredContent`가 아래처럼 함께 반환됩니다.

```json
{
  "content": [
    {
      "type": "text",
      "text": "{\"id\":\"ISS-101\",\"title\":\"Fix STDIO stdout pollution from debug logger\",\"status\":\"open\",\"priority\":\"high\",\"assignee\":\"alice\"}"
    }
  ],
  "structuredContent": {
    "id": "ISS-101",
    "title": "Fix STDIO stdout pollution from debug logger",
    "status": "open",
    "priority": "high",
    "assignee": "alice"
  }
}
```

---

## 7. 운영 적용 체크리스트와 정리

이번 예제는 로컬 루프백(`127.0.0.1`)과 인메모리 데이터를 기준으로 핵심 프로토콜 동작을 검증했습니다. 실제 원격 서비스로 배포할 때는 전송 계층 바깥의 보안과 운영 경계를 반드시 보강해야 합니다.

> **프로덕션 배포 전 주의사항**
> - **Origin 검증 및 DNS 리바인딩 방어**: 원격 Streamable HTTP 서버는 `Origin` 헤더를 화이트리스트로 검증하고, 로컬 개발 서버는 반드시 `127.0.0.1`에만 바인딩해야 합니다.
> - **원격 인증(OAuth 2.1)**: 공개 네트워크에 노출하는 MCP 서버는 Bearer 토큰 검증과 OAuth 2.1 흐름이 필수입니다. 원격 인증 설계와 보안 테스트는 [원격 MCP OAuth 2.1 보안 구현과 테스트](/posts/remote-mcp-oauth-2-1-security-testing/)에서 이어서 다룹니다.
> - **Zod 단일 버전 고정**: `@modelcontextprotocol/sdk@1.32.3`은 `zod ^3.25 || ^4.0`을 지원하지만, 워크스페이스 안에 v3와 v4가 혼재하면 스키마 변환 시 예기치 않은 타입·런타임 충돌이 날 수 있으므로 단일 메이저 버전으로 고정합니다.
> - **멀티 인스턴스 세션**: Stateful 모드의 인메모리 `Map`은 단일 프로세스 전용입니다. 수평 확장 환경이라면 Stateless 모드를 기본으로 채택하거나 Sticky Session·외부 상태 저장소를 함께 설계합니다.
{: .prompt-warning }

실무에 바로 적용하기 전 아래 5가지를 점검하면 대부분의 초기 시행착오를 줄일 수 있습니다.

- [ ] **SDK 버전 경계 확인**: `2025-11-25` 스펙 기반인지(`@modelcontextprotocol/sdk@1.32.3`), `2026-07-28` Modern Stateless 스펙이 필요한지(v2 분리 패키지) 먼저 결정했는가
- [ ] **STDIO `stdout` 격리**: 서버와 의존성 전체에서 `console.log()`/`process.stdout.write()`가 호출되지 않고 로그가 `stderr`로만 흐르는가
- [ ] **오류 처리 계약 확인**: `McpServer.registerTool()`이 내부 예외를 `isError: true`로 래핑한다는 점을 전제로, 서버에서는 민감한 예외 메시지를 정제하고 클라이언트에서는 `result.isError`를 반드시 검사하는가
- [ ] **HTTP 인스턴스 수명 분리**: Stateless에서는 요청마다 `createServer()`를 호출하고 `res.on("close")`로 정리하며, Stateful에서는 `isInitializeRequest()` 검증과 `DELETE /mcp`·`onclose` 정리가 빠짐없이 연결되어 있는가
- [ ] **자동화 검증 연결**: `Client` 통합 테스트 또는 `npx @modelcontextprotocol/inspector --cli` 명령을 CI에 포함해 스키마 변경과 도구 회귀를 배포 전에 확인하는가

### 참고 자료

{% linkpreview "https://modelcontextprotocol.io/docs/develop/build-server" %}

{% linkpreview "https://modelcontextprotocol.io/specification/2025-11-25/server/tools" %}

{% linkpreview "https://github.com/modelcontextprotocol/typescript-sdk" %}
