---
title: "Comparing MCP primitives across Tools, Resources, and Prompts"
description: "Understand how MCP separates Tools for actions, Resources for read-only URI data, and Prompts for user-driven templates with JSON-RPC payloads."
date: 2025-12-01 12:00:00 +0900
tags: [ai, mcp, tool-calling, prompt-engineering]
alt_url: /posts/mcp-primitives-tools-resources-prompts/
mermaid: true
---

> When you first read the Model Context Protocol spec, it's fair to ask why MCP splits context into Tools, Resources, and Prompts instead of exposing everything as a function. Wrapping read-only data and reusable workflows inside generic functions blurs security boundaries and wastes LLM round-trips. This post compares the three primitives, their JSON-RPC 2.0 payloads, and the design criteria for picking the right one.

> **Specification version note (`2024-11-05`–`2025-11-25` Legacy baseline)**: The role split across Tools, Resources, and Prompts remains unchanged in newer revisions. However, `resources/subscribe` was replaced by `subscriptions/listen` in the **`2026-07-28`** spec, which also adds `resultType` and caching hints (`ttlMs`/`cacheScope`). See [Modern Stateless MCP 2026-07-28 architecture and spec evolution](/en/posts/mcp-2026-07-28-stateless-modern-architecture/) for the latest protocol changes.
{: .prompt-info }

---

## 1. Comparing the three MCP primitives

Over the [Host-Client-Server architecture](/en/posts/model-context-protocol-mcp-architecture/), an MCP server exposes capabilities through three distinct primitives: **Tools**, **Resources**, and **Prompts**.

```mermaid
flowchart TD
    User["User (Human)"] -->|"1. Pick template"| P["Prompts (Workflow Templates)"]
    P -->|"Assemble instructions"| App["Host Application"]
    App -->|"2. Attach URI data"| R["Resources (Read-only Data)"]
    App -->|"Send combined context"| LLM["LLM Engine"]
    LLM -->|"3. Trigger action"| T["Tools (Side-effect Actions)"]
```

Each primitive differs in **who initiates it**, **whether it mutates state**, and **how the host surfaces it in the UI**:

| Dimension | Tools | Resources | Prompts |
| :--- | :--- | :--- | :--- |
| **Control owner** | **Model-controlled** (LLM decides) | **Application-controlled** (Host or user attaches) | **User-controlled** (Human picks explicitly) |
| **Side effects** | **Yes** (DB writes, refunds, API mutations) | **No** (Read-only, safe and idempotent) | **No** (Message template assembly) |
| **Identifier** | Function `name` | RFC 3986 URI (`file://`, `postgres://`) | Template `name` |
| **Host UX** | Gate behind [HITL approval](/en/posts/human-in-the-loop-hitl-and-agent-safety/) | Background prefetch and live subscriptions | Slash commands (`/`) or UI menus |
| **Examples** | `cancel_order`, `send_slack` | `file:///var/log/app.log`, DB schema | `/code-review`, `/incident-triage` |

Keeping these three lanes separate lets the host apply strict confirmation prompts only where state changes can happen, while loading read-only context automatically without slowing the user down.

---

## 2. Tools for model-driven actions with side effects

**Tools** are executable actions that the LLM invokes on its own while solving a task. Because a tool can mutate databases, issue refunds, or send external notifications, it carries real side effects—and requires host-side guardrails like allowlists, audit logging, and human confirmation.

On the server side, treat every `tools/call` payload as untrusted input and validate `arguments` against both `inputSchema` and your domain rules. When a domain check fails—such as an order that's already refunded or an unknown ID—return `result.isError: true` with a clear text explanation inside `content` rather than a protocol-level JSON-RPC `error`. Keeping business failures inside `result` lets the LLM read the reason and recover on the next turn instead of treating the call as a broken transport.

### Discovering tools (`tools/list`)

After the initialization handshake, the client asks the server for its tool catalog and JSON Schema `inputSchema` definitions:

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
        "description": "Cancel payment and initiate a refund for the specified order ID.",
        "inputSchema": {
          "type": "object",
          "properties": {
            "orderId": {
              "type": "string",
              "description": "Unique identifier of the order to cancel"
            },
            "reason": {
              "type": "string",
              "description": "Cancellation and refund reason"
            }
          },
          "required": ["orderId", "reason"]
        }
      }
    ]
  }
}
```

### Invoking a tool (`tools/call`)

When the model decides to run `cancel_order`, the client forwards the structured call and the server returns a `content` array along with an `isError` flag:

```json
{
  "jsonrpc": "2.0",
  "id": 11,
  "method": "tools/call",
  "params": {
    "name": "cancel_order",
    "arguments": {
      "orderId": "ORD-20251124-001",
      "reason": "Customer requested immediate cancellation"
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
        "text": "Order ORD-20251124-001 has been canceled (Refund ID: RF-8821)."
      }
    ],
    "isError": false
  }
}
```

---

## 3. Resources for read-only URI data and subscriptions

**Resources** expose read-only context—source files, SQL schemas, error logs, or OpenAPI specs—addressed by standard RFC 3986 URIs (such as `postgres://production-db/tables/orders/schema` or `file:///workspace/README.md`).

Because reading a resource is safe and idempotent, the host can prefetch or attach it directly without interrupting the user for permission or spending an extra LLM turn asking for a `get_schema()` tool call.

When the underlying dataset grows dynamically—such as hundreds of database tables or daily log partitions—don't enumerate every URI in `resources/list`. Expose **Resource Templates** using RFC 6570 URI templates (for example, `postgres://production-db/tables/{table}/schema`) so clients fill in the exact identifier at read time without bloating the initial discovery payload.

### Reading a resource (`resources/read`)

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

The server returns either plain `text` or base64-encoded binary `blob` content paired with its MIME type:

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

### Subscribing to live updates (`resources/subscribe`)

Unlike static function outputs, resources support server-pushed notifications when underlying data changes—handy for tailing error logs or live operational metrics:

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

Whenever a new error lands, the server sends a one-way notification so the host can re-read the URI and keep its context fresh:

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

## 4. Prompts for user-driven workflow templates

**Prompts** are parameterized conversation templates authored by the server team and surfaced in the host UI—most commonly as slash commands like `/incident-triage` or `/code-review`.

The user—not the LLM—explicitly chooses a prompt and supplies its arguments. Clients first call `prompts/list` to discover available slash commands and their required parameters, then invoke `prompts/get` when the user picks one. Because a prompt can embed references to relevant Resources, the host assembles both the team's versioned instructions and the exact context files in one predictable step, preventing drift across individual chat windows.

### Fetching an assembled prompt (`prompts/get`)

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

The server renders the template into a structured `messages` array ready to hand straight to the LLM:

```json
{
  "jsonrpc": "2.0",
  "id": 30,
  "result": {
    "description": "Incident ticket root-cause analysis and initial mitigation template",
    "messages": [
      {
        "role": "user",
        "content": {
          "type": "text",
          "text": "Analyze CRITICAL incident ticket INC-9942. Inspect the attached system resources and diagnostic tools to identify the root cause and propose an immediate mitigation."
        }
      }
    ]
  }
}
```

---

## 5. Combining primitives, trade-offs, and anti-patterns

In production, these three primitives work together in one workflow rather than in isolation. Here's how an on-call engineer triages a database connection pool outage through an internal MCP server:

```mermaid
sequenceDiagram
    autonumber
    actor Engineer as On-call Engineer
    participant Host as Host (MCP Client)
    participant Server as MCP Server
    participant LLM as LLM Engine

    Engineer->>Host: Run /incident-triage (INC-9942)
    Host->>Server: prompts/get + resources/read
    Server-->>Host: Triage messages + incident log
    Host->>LLM: Send instructions and log context
    LLM-->>Host: Request Tool: scale_connection_pool(50)
    Host->>Engineer: Confirm state change (HITL)
    Engineer-->>Host: Approved
    Host->>Server: Execute tools/call
    Server-->>Host: Success -> return final report
```

### When to use Resources or Prompts instead of Tools

Teams coming from classic function calling tend to model every endpoint as a Tool. That habit creates avoidable latency, prompt drift, and weak security boundaries: turning read-only schemas into `get_schema()` Tools burns extra LLM turns on predictable context, while hiding mutations inside a Resource read lets host prefetching trigger unintended writes. Use this matrix to spot common anti-patterns and pick the right primitive:

| Requirement | Common anti-pattern | Better primitive | Why |
| :--- | :--- | :--- | :--- |
| Reading DB schemas, config files, or logs | Exposing a `get_schema()` Tool | **Resource** | Host prefetches directly, saving LLM round-trips and avoiding approval prompts |
| Shared SRE triage or code review playbooks | Copy-pasting prompts across chats | **Prompt** | Centralizes version-controlled instructions behind a slash command |
| Dynamic search with LLM-chosen filters | Forcing ad-hoc queries into static URIs | **Tool** | Dynamic parameter synthesis at runtime belongs in `tools/call` |
| DB writes, refunds, or scaling actions | Hiding side effects inside a Resource read | **Tool (+ HITL)** | Keeps state mutations isolated behind approval gates and audit logs |

> **Production pitfall: Client capability gaps and leaky Resource reads**  
> Not every MCP host implements all three primitives today—several clients only wire up `tools/call` and ignore `resources/subscribe` or `prompts/get`. Inspect the host's declared `capabilities` before betting a user workflow on Prompts or live Resource updates. On the server side, never hide state changes (like incrementing counters or busting caches) inside a `resources/read` handler, because hosts may prefetch or refresh resources automatically in the background.
{: .prompt-warning }

---

## 6. Summary and design checklist

Splitting MCP into Tools, Resources, and Prompts isn't just taxonomy—it gives hosts a protocol-level way to separate safe reads from state-changing actions, cut redundant round-trips, and share versioned team playbooks.

Before finalizing an MCP server's interface, run through this checklist:

- [ ] Model state mutations and dynamic, model-parameterized queries as `Tools` with explicit approval rules where needed.
- [ ] Model addressable, read-only context (schemas, configs, logs) as side-effect-free `Resources` identified by RFC 3986 URIs.
- [ ] Model repeatable team workflows (runbooks, review checklists, triage steps) as parameterized `Prompts`.
- [ ] Check your target MCP clients' `capabilities` upfront before relying on `prompts/get` or `resources/subscribe`.

### References

- Model Context Protocol Official Documentation:
  {% linkpreview "https://modelcontextprotocol.io/introduction" %}
- Model Context Protocol Specification on GitHub:
  {% linkpreview "https://github.com/modelcontextprotocol/specification" %}
- RFC 3986 — Uniform Resource Identifier (URI) Generic Syntax:
  {% linkpreview "https://www.rfc-editor.org/rfc/rfc3986" %}
