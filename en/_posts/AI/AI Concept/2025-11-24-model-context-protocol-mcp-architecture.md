---
title: "Model Context Protocol architecture and JSON-RPC lifecycle"
description: "How MCP cuts tool integration from N×M to N+M through Host-Client-Server separation, stdio and SSE transports, and JSON-RPC 2.0 handshakes."
date: 2025-11-24 12:00:00 +0900
tags: [ai, mcp, architecture]
alt_url: /posts/model-context-protocol-mcp-architecture/
mermaid: true
---

> Connecting AI apps to external tools used to mean writing custom adapters for every client and data source—an N × M maintenance trap. Model Context Protocol (MCP) standardizes that boundary the same way LSP did for editors. This post covers MCP's Host-Client-Server architecture, `stdio` vs. SSE transports, the JSON-RPC 2.0 initialization handshake, and when MCP is worth the extra layer.

> **Specification version note (`2024-11-05` Legacy baseline)**: This post covers the original MCP `2024-11-05` specification (HTTP+SSE and the stateful `initialize` handshake). For the current stateless **`2026-07-28` Modern MCP** redesign that removes `initialize` and `Mcp-Session-Id`, see [Modern Stateless MCP 2026-07-28 architecture and spec evolution](/en/posts/mcp-2026-07-28-stateless-modern-architecture/), and for mandatory production compliance items, see the [MCP 2026-07-28 mandatory specification checklist](/en/posts/mcp-spec-mandatory-requirements-checklist/).
{: .prompt-info }

---

## 1. Moving from N×M custom adapters to an N+M standard

When I built early LLM integrations, every model provider (OpenAI, Anthropic, Google) and every host application expected its own tool wiring. That worked fine for a single chatbot, but it fell apart as soon as teams tried to share tools across environments:

1. **Zero tool reuse**: A PostgreSQL lookup tool written for Claude Desktop couldn't run inside Cursor, VS Code, or a Spring Boot backend agent without rewriting the adapter layer each time.
2. **Duplicated auth and security boundaries**: Credentials, token refresh, and authorization checks for M external systems ended up copied across N separate AI clients.
3. **N × M integration overhead**: Supporting N clients against M data sources required maintaining N × M bespoke connectors.

```text
[Before MCP: N x M custom adapters]
Claude Desktop / Cursor IDE / Spring AI App  <-- bespoke wiring per pair -->  PostgreSQL / GitHub / Slack

[With MCP: N + M standard protocol]
Any MCP Host  <-- single JSON-RPC protocol -->  Domain MCP Servers
```

```mermaid
flowchart TD
    C1["Claude Desktop"] --> BUS["MCP Standard Protocol"]
    C2["Cursor IDE"] --> BUS
    C3["Spring AI App"] --> BUS
    BUS --> S1["MCP Server (PostgreSQL)"]
    BUS --> S2["MCP Server (GitHub)"]
```

Open-sourced by Anthropic in November 2024, **Model Context Protocol (MCP)** borrows the Language Server Protocol (LSP) playbook. Just as LSP decoupled IDEs from language analyzers, MCP isolates AI hosts from context providers behind one JSON-RPC protocol, reducing integration complexity from N × M to **N + M**.

---

## 2. Host, Client, and Server responsibilities

MCP splits the runtime into three layers with strict boundaries: **Host**, **Client**, and **Server**.

```mermaid
flowchart TD
    LLM["LLM Engine"] <--> Host["Host App (IDE / Desktop / Backend)"]
    Host --> CA["MCP Client 1"]
    Host --> CB["MCP Client 2"]
    CA <-->|"stdio (stdin/stdout)"| SL["Local MCP Server (FS, SQLite)"]
    CB <-->|"HTTP + SSE"| SR["Remote MCP Server (GitHub, Order DB)"]
```

### 1. Host

The host is the top-level application users interact with—Claude Desktop, Cursor, or a custom Spring Boot agent service. It owns:

- Direct communication with the LLM (prompts, completions, and reasoning loops).
- Spawning, restarting, and tearing down one or more MCP Client instances.
- Security enforcement, including tool allowlists and [Human-in-the-Loop (HITL) approval prompts](/en/posts/human-in-the-loop-hitl-and-agent-safety/) before destructive calls run.

### 2. Client

An MCP Client lives inside the host and maintains a dedicated **1:1 session** with a single MCP Server. It handles:

- Transport abstraction and JSON-RPC 2.0 session framing.
- Capability negotiation during startup and syncing available tools, resources, and prompts.
- Encoding model tool requests into JSON-RPC messages and deserializing server responses back to the host.

### 3. Server

An MCP Server is a lightweight, isolated process exposing one domain or data source. It handles:

- Declaring metadata and JSON Schemas for its exposed primitives ([Tools, Resources, and Prompts](/en/posts/mcp-primitives-tools-resources-prompts/)).
- Running actual queries, file reads, or API calls and returning standardized payloads.
- Staying decoupled from host UI state or LLM internals—it only responds to incoming JSON-RPC requests.

---

## 3. Choosing between stdio and SSE transports

MCP decouples the JSON-RPC message layer from how bytes move across processes or networks. Two standard transports cover local and remote deployments:

| Dimension | Local process (`stdio`) | Remote network (SSE / Streamable HTTP) |
| :--- | :--- | :--- |
| **Mechanism** | Child process `stdin` / `stdout` pipes | Client sends HTTP POST; server streams via SSE / HTTP |
| **Process ownership** | Host/Client forks the server binary directly | Runs independently as a long-lived web service |
| **Latency** | Near-zero (in-memory OS pipe) | Network RTT, timeouts, and reconnect handling required |
| **Security model** | OS user permissions and local sandboxing | HTTPS, OAuth / Bearer tokens, mTLS |
| **Best fit** | Local filesystem, Git CLI, SQLite | Shared enterprise DBs, cloud APIs, internal microservices |

### The `stdout` pitfall in `stdio` servers

When a client launches a local MCP server over `stdio`, it writes JSON-RPC requests to `stdin` and parses every line coming back from `stdout`.

> The most common bug I see in `stdio` MCP servers is leaving `System.out.println`, `console.log`, or Spring Boot's default console banner pointed at `stdout`. Any non-JSON log line written to `stdout` crashes the client's JSON-RPC parser immediately. Route all application logs to `stderr` (or a file) and disable startup banners.
{: .prompt-warning }

---

## 4. JSON-RPC 2.0 lifecycle and initialization handshake

Every message between an MCP Client and Server follows **JSON-RPC 2.0**. In the `2024-11-05` stateful lifecycle, both sides complete a strict three-step handshake to negotiate protocol versions and capabilities before any tool or resource request can run.

```mermaid
sequenceDiagram
    autonumber
    participant Client as MCP Client
    participant Server as MCP Server

    Note over Client, Server: 1. Open transport (stdio fork or HTTP/SSE)

    Client->>Server: Request ("initialize")
    Note over Server: Check protocolVersion & capabilities
    Server-->>Client: Response (protocolVersion, capabilities)

    Client->>Server: Notification ("notifications/initialized")
    Note over Client, Server: 2. Session ready

    Client->>Server: Request ("tools/list")
    Server-->>Client: Response (available tools + schemas)

    Client->>Server: Request ("tools/call", name & arguments)
    Server-->>Client: Response (content payload)
```

### Step 1: Client sends `initialize`

The client opens the session by declaring its protocol version, supported features, and identity:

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

### Step 2: Server returns capabilities

The server confirms the negotiated version and advertises which primitives (Tools, Resources, Prompts) and change notifications it supports:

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

### Step 3: Client sends `notifications/initialized`

Once the client accepts the server's capabilities, it sends a one-way JSON-RPC notification (no `id` field, no response expected):

```json
{
  "jsonrpc": "2.0",
  "method": "notifications/initialized",
  "params": {}
}
```

Only after this notification may the client call `tools/list` or `resources/list`. If a client sends operational requests before initialization completes, the server must reject them with JSON-RPC error code `-32600` (Invalid Request).

---

## 5. Design trade-offs and when not to use MCP

MCP isn't free. It introduces process or network hops, JSON-RPC serialization, and lifecycle management. Evaluate whether the decoupling pays off before adding an MCP layer:

| Use case | Use MCP? | Why |
| :--- | :--- | :--- |
| Sharing internal tools across IDE, desktop, and backend agents | Yes | Build the server once and plug it into every compliant host |
| Exposing third-party SaaS or DB connectors with clear auth boundaries | Yes | Isolates credentials and permissions outside the host app |
| Single Spring Boot app calling its own local `@Service` bean | No | Direct in-process function calling is faster and simpler |
| High-throughput, sub-10ms internal RPC between microservices | No | Stick to gRPC or REST; MCP is designed for LLM context exchange |

When you do build an MCP server, three engineering rules prevent most production headaches:

1. **Enforce security boundaries in the Host**: External MCP servers may expose destructive tools. Filter available tools with an allowlist and require explicit user approval for state-changing operations.
2. **Return domain errors inside `result`, not JSON-RPC `error`**: If an order ID doesn't exist, return `result.isError = true` with a clear text explanation instead of a protocol-level `error` object. That lets the LLM read the failure and recover on the next turn.
3. **Keep remote servers stateless**: For HTTP/SSE servers behind a load balancer, don't store conversation history inside the MCP server. Pass everything needed as explicit `tools/call` arguments so instances scale horizontally.

---

## 6. Summary and production checklist

MCP reduces AI integration overhead from N × M to N + M by placing a standard JSON-RPC boundary between Hosts, Clients, and Servers.

Before deploying an MCP server or host integration, verify these checks:

- [ ] Redirect all `stdio` server logs to `stderr` and turn off framework startup banners.
- [ ] Enforce the three-step `initialize` -> response -> `notifications/initialized` sequence and reject premature calls with `-32600`.
- [ ] Distinguish protocol errors (JSON-RPC `error`) from domain execution errors (`result.isError = true`).
- [ ] Apply host-side tool allowlists, authentication headers (`Authorization`, mTLS), and HITL approval for state-changing remote tools.

To see how an MCP server models actions, read-only data, and reusable templates over this transport, check out the breakdown of [MCP's three primitives: Tools, Resources, and Prompts](/en/posts/mcp-primitives-tools-resources-prompts/).

### References

- Model Context Protocol Official Documentation:
  {% linkpreview "https://modelcontextprotocol.io/introduction" %}
- Model Context Protocol Specification on GitHub:
  {% linkpreview "https://github.com/modelcontextprotocol/specification" %}
- JSON-RPC 2.0 Specification:
  {% linkpreview "https://www.jsonrpc.org/specification" %}
