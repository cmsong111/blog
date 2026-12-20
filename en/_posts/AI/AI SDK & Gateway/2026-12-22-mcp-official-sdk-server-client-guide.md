---
title: "Building STDIO and Streamable HTTP MCP servers in TypeScript"
description: "Build STDIO and Streamable HTTP MCP servers with @modelcontextprotocol/sdk 1.32.3 and Zod 4, covering stdout framing, error wrapping, and sessions."
date: 2026-12-22 12:00:00 +0900
tags: [mcp, typescript, json-schema, sse, testing]
alt_url: /posts/mcp-official-sdk-server-client-guide/
mermaid: true
---

> This guide builds STDIO and Streamable HTTP MCP servers and clients with `@modelcontextprotocol/sdk@1.32.3` and `zod@4.6.7`, and verifies four common production traps locally: `stdout` framing corruption, `McpServer` error auto-wrapping, singleton transport collisions, and HTTP session lifecycles.

> All snippets and outputs below were run locally on macOS `26.7.1` with Node.js `v22.23.3`, TypeScript `5.8.3`, `@modelcontextprotocol/sdk@1.32.3`, `zod@4.6.7`, and `@modelcontextprotocol/inspector@2.20.0` over local STDIO pipes and `127.0.0.1` loopback HTTP without external API calls.
{: .prompt-info }

---

## 1. SDK version boundaries and transport selection

Before writing a TypeScript MCP (Model Context Protocol) server, check which protocol version your SDK package actually implements. `@modelcontextprotocol/sdk@1.32.3` (currently published under npm's `latest` tag) sets `LATEST_PROTOCOL_VERSION` to **`2025-11-25`** and supports `['2025-11-25', '2025-06-18', '2025-03-26', '2024-11-05', '2024-10-07']`. It covers the `initialize` handshake, `Mcp-Session-Id`, Streamable HTTP, and `outputSchema`/`structuredContent` in a single package.

If you need the `2026-07-28` Modern Stateless spec (which removes `initialize` and server-side sessions), look at the v2 split packages (`@modelcontextprotocol/server` and `@modelcontextprotocol/client`) instead. For protocol-level compliance requirements, see the [MCP specification mandatory requirements checklist](/en/posts/mcp-spec-mandatory-requirements-checklist/). For the `2026-07-28` stateless protocol itself, see [implementing the Stateless MCP 2026-07-28 protocol](/en/posts/stateless-mcp-2026-07-28-protocol-implementation/). If you're working on the JVM with Spring Boot annotations, my earlier post on [building a Spring Boot MCP server over STDIO and Streamable HTTP](/en/posts/spring-ai-mcp-server-stdio-webmvc/) is a better fit.

Choose a transport based on deployment topology and session requirements:

| Dimension | STDIO (`StdioServerTransport`) | Streamable HTTP Stateless | Streamable HTTP Stateful |
| :--- | :--- | :--- | :--- |
| Execution model | Host spawns a child process | Independent remote `POST /mcp` | Remote `POST` / `GET` / `DELETE /mcp` |
| Session header (`mcp-session-id`) | None (process lifetime = connection) | Omitted (`sessionIdGenerator: undefined`) | UUID issued on `initialize` and validated |
| `McpServer` instance lifetime | One per process | **One per request, closed on finish** | **One per session, closed on termination** |
| Horizontal scaling | N/A (local single-user) | Scales cleanly behind any load balancer | Requires sticky sessions or shared state |
| Best fit | Local CLIs, IDEs, desktop agents | Read/write APIs, serverless, internal gateways | Server-push notifications, long-lived SSE streams |

**Knowing when not to use each mode prevents painful rewrites.** Don't use STDIO for multi-tenant remote services; because `stdout` is the JSON-RPC wire channel, a single stray `console.log()` from a dependency can break the session. Don't use Streamable HTTP Stateless mode if your server needs to push asynchronous `notifications/...` or trigger client elicitation. And don't deploy Stateful mode with an in-memory `Map` across multiple replicas without sticky sessions—any request routed to a different pod immediately fails with `404 Session not found`.

To keep domain logic independent of transport plumbing, put tool, resource, and prompt registration inside a `createIssueServer()` factory and attach thin STDIO and HTTP entrypoints on top.

```mermaid
flowchart TD
    F["createIssueServer() factory"]
    S["StdioServerTransport (local pipe)"]
    HS["StreamableHTTP Stateless (per-request)"]
    HF["StreamableHTTP Stateful (per-session)"]
    C["Client / Inspector CLI"]

    F --> S
    F --> HS
    F --> HF
    S --> C
    HS --> C
    HF --> C
```

---

## 2. Project setup and a shared McpServer factory

`@modelcontextprotocol/sdk@1.32.3` declares `zod ^3.25 || ^4.0` as a peer dependency. On Node.js `v22.23.3`, TypeScript `5.8.3`, and a single `zod@4.6.7` installation, both `tsc --noEmit` and `tsc` compile with zero errors—no `TS2589` excessive type instantiation errors occur.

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

Next, create `src/server-factory.ts` with a lightweight in-memory issue tracker (`ISS-101`, `ISS-102`) that registers tools, static and templated resources, and a prompt.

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

  // 1. Tools with inputSchema, outputSchema, and structuredContent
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

  // 2. Resources: static URI and URI template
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

  // 3. Prompt template with Zod argument validation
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

When you declare `outputSchema` on `registerTool()`, `tools/list` exposes JSON Schema Draft-07 definitions for both `inputSchema` and `outputSchema`. On a successful tool call, return **both** `structuredContent` and serialized JSON in `content`. If you omit `structuredContent` or return a value that violates `outputSchema` (for example, an invalid `status` enum value such as `"archived"`, a missing required field, or a type mismatch), the SDK's `validateToolOutput()` rejects it with `MCP error -32602: Output validation error: ...`. Keeping the JSON text in `content` preserves compatibility with older clients that don't read `structuredContent` yet.

---

## 3. Error boundaries: spec design vs. McpServer behavior

A frequent question when building MCP tools is when to return `{ isError: true, content: [...] }` versus throwing `new McpError(...)`.

In the MCP specification, the conceptual boundary is straightforward: **tool execution failures** (missing records, upstream API errors) belong in the JSON-RPC `result` channel with `isError: true` so the LLM can read the message and retry. **Protocol and request errors** belong in the JSON-RPC `error` channel (`-32601`, `-32602`, and so on) so the client SDK throws an exception.

**However, testing `@modelcontextprotocol/sdk@1.32.3`'s high-level `McpServer` on the wire reveals a major difference from that textbook assumption.**

Inside `node_modules/@modelcontextprotocol/sdk/dist/esm/server/mcp.js`, `McpServer.setToolRequestHandlers()` wraps the entire `CallToolRequestSchema` handler in a `try ... catch` block:

```js
// @modelcontextprotocol/sdk@1.32.3 — dist/esm/server/mcp.js (excerpt)
catch (error) {
  if (error instanceof McpError) {
    if (error.code === ErrorCode.UrlElicitationRequired) {
      throw error; // Return the error to the caller without wrapping in CallToolResult
    }
  }
  return this.createToolError(
    error instanceof Error ? error.message : String(error),
  );
}
```

In other words, **`McpServer.registerTool()` catches every failure except `ErrorCode.UrlElicitationRequired`**—including unknown tool names, input/output schema validation failures, explicit `throw new McpError(...)`, and plain `throw new Error(...)`—and wraps them into an **HTTP 200 JSON-RPC `result` with `isError: true`**. As a result, `client.callTool()` resolves normally instead of throwing.

Here are the actual wire payloads and `Client` behaviors measured across nine failure cases over Stateless HTTP (`enableJsonResponse: true`):

| Call case | HTTP | JSON-RPC channel | Observed wire payload summary | `Client` SDK behavior |
| :--- | :---: | :---: | :--- | :--- |
| Business failure (`get_issue("ISS-999")`, returns `isError: true`) | `200` | `result` | `{"result":{"content":[{"type":"text","text":"Issue ISS-999 not found..."}],"isError":true}}` | `callTool()` resolves (`result.isError === true`) |
| Handler throws `new McpError(InvalidParams, ...)` | `200` | `result` | `{"result":{"content":[{"type":"text","text":"MCP error -32602: Explicit McpError: bad filter"}],"isError":true}}` | `callTool()` resolves (`result.isError === true`) |
| Input schema violation (`get_issue("INVALID-ID")`) | `200` | `result` | `{"result":{"content":[{"type":"text","text":"MCP error -32602: Input validation error: ..."}],"isError":true}}` | `callTool()` resolves (`result.isError === true`) |
| Unknown tool (`non_existent_tool`) | `200` | `result` | `{"result":{"content":[{"type":"text","text":"MCP error -32602: Tool non_existent_tool not found"}],"isError":true}}` | `callTool()` resolves (`result.isError === true`) |
| Handler throws plain `new Error(...)` | `200` | `result` | `{"result":{"content":[{"type":"text","text":"Unexpected internal failure: db timeout"}],"isError":true}}` | `callTool()` resolves (`result.isError === true`) |
| `outputSchema` mismatch or missing `structuredContent` | `200` | `result` | `{"result":{"content":[{"type":"text","text":"MCP error -32602: Output validation error: ..."}],"isError":true}}` | `callTool()` resolves (`result.isError === true`) |
| `resources/read` throws `new McpError(InvalidParams, ...)` | `200` | **`error`** | `{"error":{"code":-32602,"message":"MCP error -32602: Resource not found: issue://ISS-999"}}` | **`readResource()` throws `McpError(-32602)`** |
| Unknown JSON-RPC method (`unknown/method`) | `200` | **`error`** | `{"error":{"code":-32601,"message":"Method not found"}}` | **Throws `McpError(-32601)`** |
| Malformed `tools/call` (missing `params.name`) | `200` | **`error`** | `{"error":{"code":-32603,"message":"[...expected string, received undefined...]"}}` | **Throws `McpError(-32603)`** |

> **Two practical consequences for production code**
> 1. **On the client side**: Wrapping `await client.callTool(...)` in `try/catch` won't catch invalid arguments, missing tools, or handler exceptions against an `McpServer`. Always check `result.isError === true`.
> 2. **On the server side**: Any uncaught `Error` inside a tool handler leaks `error.message` directly into the LLM's context via `createToolError()`. Catch internal failures at the handler boundary and return a sanitized `{ isError: true, content: [...] }` payload instead. Only the low-level `Server.setRequestHandler(CallToolRequestSchema, ...)` API lets `throw new McpError(...)` go straight to the JSON-RPC `error` channel.
{: .prompt-warning }

---

## 4. STDIO server and the stdout pollution trap

`StdioServerTransport` reads newline-delimited JSON-RPC messages from `stdin` and writes responses to `stdout`. Keep every diagnostic log on `stderr` using `console.error()`.

```ts
// src/stdio-server.ts
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { createIssueServer } from "./server-factory.js";

async function main() {
  const server = createIssueServer();
  const transport = new StdioServerTransport();

  // stdout is reserved for JSON-RPC frames; send all logs to stderr
  console.error("MCP STDIO server started on stderr");

  await server.connect(transport);
}

main().catch((error) => {
  console.error("Fatal STDIO server error:", error);
  process.exit(1);
});
```

I reproduced `stdout` corruption in two ways against `StdioClientTransport`:

1. **Line-delimited text (`console.log("MCP STDIO server started")`)**: `StdioClientTransport.onerror` immediately records a JSON `SyntaxError`. Node's client transport can discard that line and keep parsing subsequent lines, but stricter hosts (like Claude Desktop) drop the connection.
2. **Non-newline write (`process.stdout.write("DEBUG ")`)**: The prefix prepends directly onto the JSON-RPC `initialize` frame, corrupting the payload itself. The client logs a `SyntaxError` and then aborts with a handshake timeout.

```text
# Pattern 1: console.log("MCP STDIO server started") -> StdioClientTransport.onerror
SyntaxError: Unexpected token 'M', "MCP STDIO "... is not valid JSON

# Pattern 2: process.stdout.write("DEBUG ") -> complete handshake failure
CONNECT FAILED: McpError -32001 MCP error -32001: Request timed out
TRANSPORT ONERROR: [ 'SyntaxError: Unexpected token \'D\', "DEBUG {"re"... is not valid JSON' ]
```

Switching back to `console.error()` drops `transport.onerror` to zero and lets the client collect server diagnostics cleanly via `StdioClientTransport({ stderr: "pipe" })`. Watch out for third-party libraries (such as startup banners from config loaders) that write to `stdout` during import.

---

## 5. Streamable HTTP server lifecycles: Stateless vs. Stateful

The most common runtime error on HTTP MCP servers is `Already connected to a transport`. Each `McpServer` owns a single `Protocol` instance, which can only bind to one transport at a time.

Reusing a singleton `McpServer` across HTTP requests breaks in two scenarios:

- Without calling `transport.close()`, the **second sequential request** fails immediately with HTTP 500.
- Even with `res.on("close", () => transport.close())`, two **concurrent requests** overlapping during async I/O (tested with an 80 ms tool delay) collide on the second request with HTTP 500.

```json
// Actual HTTP 500 response when reusing a singleton McpServer
{
  "jsonrpc": "2.0",
  "error": {
    "code": -32603,
    "message": "Already connected to a transport. Call close() before connecting to a new transport, or use a separate Protocol instance per connection."
  },
  "id": null
}
```

### Stateless Streamable HTTP: per-request factory instances

In Stateless mode, pass `sessionIdGenerator: undefined`, create a fresh `McpServer` and `StreamableHTTPServerTransport` per `POST /mcp` request, and close both when `res` closes. The example below uses Node's built-in `node:http` with no framework dependencies.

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

Both response modes (`enableJsonResponse: false` returning `text/event-stream`, and `enableJsonResponse: true` returning `application/json`) handled five concurrent `Promise.all` requests with `[200, 200, 200, 200, 200]`, `mcp-session-id: null`, and valid `structuredContent`.

```text
# Default SSE mode (enableJsonResponse: false) -> Content-Type: text/event-stream
event: message
data: {"result":{"content":[{"type":"text","text":"..."}],"structuredContent":{...}},"jsonrpc":"2.0","id":1}

# JSON mode (enableJsonResponse: true) -> Content-Type: application/json
{"result":{"content":[{"type":"text","text":"..."}],"structuredContent":{...}},"jsonrpc":"2.0","id":1}
```

### Stateful Streamable HTTP: session map and teardown

When you need session state or server-initiated `GET /mcp` SSE streams, provide `sessionIdGenerator: () => randomUUID()`. Guard session creation with `isInitializeRequest(body)`, store `{ server, transport }` in a `Map`, and clean up on `onsessionclosed` and `transport.onclose`.

```ts
// src/http-stateful-server.ts (core excerpt; readJsonBody and /mcp check match Stateless)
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

// Extract session header inside the HTTP request handler
const sessionIdHeader = req.headers["mcp-session-id"];
const sessionId = Array.isArray(sessionIdHeader) ? sessionIdHeader[0] : sessionIdHeader;

// POST /mcp routing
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

// GET /mcp (SSE stream) and DELETE /mcp (session termination)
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

Walking through the full session lifecycle against this server produced the following status codes:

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

## 6. End-to-end verification with TypeScript Client and Inspector CLI

You don't need to wire up Claude Desktop or a full agent host to verify your server. Combine a programmatic `Client` parity test with `@modelcontextprotocol/inspector --cli`.

### Verifying STDIO and HTTP contract parity with `Client`

Connecting `StdioClientTransport` and `StreamableHTTPClientTransport` to the same `createIssueServer()` factory confirmed identical responses across five resource and prompt calls via `assert.deepStrictEqual`:

```ts
// src/verify-parity.ts (integration excerpt)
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

Calling `httpTransport.terminateSession()` sends `DELETE /mcp` and triggers the server-side session map cleanup before closing the client.

### Zero-code CLI checks with MCP Inspector

For quick terminal smoke tests or CI checks, `@modelcontextprotocol/inspector@2.20.0 --cli` inspects both STDIO and Streamable HTTP servers directly:

```bash
# 1. Inspect a STDIO server
npx -y @modelcontextprotocol/inspector@2.20.0 --cli \
  npx tsx src/stdio-server.ts --method tools/list

npx -y @modelcontextprotocol/inspector@2.20.0 --cli \
  npx tsx src/stdio-server.ts --method tools/call \
  --tool-name get_issue --tool-arg id=ISS-101

# 2. Inspect a Streamable HTTP server (same flag for Stateless 3101 and Stateful 3102)
npx -y @modelcontextprotocol/inspector@2.20.0 --cli \
  http://127.0.0.1:3101/mcp --transport http \
  --method tools/call --tool-name get_issue --tool-arg id=ISS-101
```

Both STDIO and HTTP runs exited with code `0` and returned `content` alongside `structuredContent`:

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

## 7. Production checklist and summary

The examples in this post run on `127.0.0.1` loopback with in-memory data to isolate SDK behavior. Before exposing a Streamable HTTP MCP server outside localhost, harden the boundary around it.

> **Production deployment caveats**
> - **Origin validation and DNS rebinding**: Validate the `Origin` header against an allowlist on remote HTTP servers, and bind local dev servers strictly to `127.0.0.1`.
> - **Remote authentication (OAuth 2.1)**: Publicly reachable MCP servers require Bearer token verification and OAuth 2.1 flows. See [remote MCP OAuth 2.1 security and testing](/en/posts/remote-mcp-oauth-2-1-security-testing/) for the full auth setup.
> - **Pin one Zod major version**: Although `@modelcontextprotocol/sdk@1.32.3` accepts `zod ^3.25 || ^4.0`, mixing v3 and v4 in the same workspace causes subtle schema conversion and typing mismatches. Pin a single major version.
> - **Multi-instance sessions**: An in-memory `Map` only works on a single process. Default to Stateless mode for horizontally scaled services, or pair Stateful mode with sticky sessions or external state.
{: .prompt-warning }

Before shipping your server, run through these five checks:

- [ ] **Confirm your SDK version boundary**: Decide upfront whether you target the `2025-11-25` spec (`@modelcontextprotocol/sdk@1.32.3`) or the `2026-07-28` Modern Stateless spec (v2 split packages).
- [ ] **Isolate STDIO `stdout`**: Confirm neither your code nor imported dependencies write to `stdout`; route all logs to `stderr`.
- [ ] **Align on `McpServer` error wrapping**: Sanitize internal errors inside tool handlers so raw messages don't leak to the LLM, and always inspect `result.isError` on the client side.
- [ ] **Match `McpServer` lifetime to transport mode**: Use a per-request factory with `res.on("close")` cleanup for Stateless HTTP, and enforce `isInitializeRequest()`, `DELETE /mcp`, and `onclose` teardown for Stateful HTTP.
- [ ] **Automate contract verification**: Run `Client` integration tests or `npx @modelcontextprotocol/inspector --cli` in CI to catch schema and tool regressions before deployment.

### References

{% linkpreview "https://modelcontextprotocol.io/docs/develop/build-server" %}

{% linkpreview "https://modelcontextprotocol.io/specification/2025-11-25/server/tools" %}

{% linkpreview "https://github.com/modelcontextprotocol/typescript-sdk" %}
