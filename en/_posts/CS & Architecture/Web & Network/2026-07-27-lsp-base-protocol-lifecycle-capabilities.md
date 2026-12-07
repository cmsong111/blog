---
title: "How the LSP base protocol, lifecycle, and capabilities work"
description: "A walkthrough of the LSP 3.17/3.18 base protocol: Content-Length byte framing, JSON-RPC 2.0 messages, lifecycle exit codes, and static vs. dynamic capabilities."
date: 2026-07-27 12:00:00 +0900
tags: [lsp, architecture, networking, json, dx]
alt_url: /posts/lsp-base-protocol-lifecycle-capabilities/
mermaid: true
---

> When an editor and a language server talk over `stdio`, computing `Content-Length` as a character count or printing debug logs to `stdout` breaks message framing immediately. This post explains how the LSP 3.17/3.18 base protocol frames JSON-RPC 2.0 payloads, enforces lifecycle state transitions, and negotiates static and dynamic capabilities.

> This guide follows the **Language Server Protocol 3.17 / 3.18 official specification**. The UTF-8 byte-length examples below were verified directly with Python 3 on macOS.
{: .prompt-info }

## Why LSP separates editors from language servers

Before LSP, supporting N languages across M editors required M × N editor-specific plugins. Each editor had to reimplement completion, go-to-definition, and diagnostics for every language it wanted to support. The Language Server Protocol moves language analysis into a standalone **language server** process and defines a standard wire protocol between that server and the editor (**client**), reducing the integration matrix from M × N to M + N.

The LSP specification doesn't lock you into a single transport. In practice, most setups pick one of three transports depending on where the server runs:

| Transport | Mechanism | Typical use case | Main caveat |
| :--- | :--- | :--- | :--- |
| **`stdio`** | Client spawns the server as a child process and pipes `stdin`/`stdout` | Default for local editors (VS Code, Neovim, Helix) | Any accidental write to `stdout` corrupts the protocol stream |
| **TCP socket** | Bidirectional byte stream over a TCP port | Containerized or remote servers, or attaching to a running server during debugging | Bind to `127.0.0.1` and manage port conflicts |
| **IPC (Named Pipe / Unix Socket)** | OS-native pipe or domain socket for local IPC | Node.js-based clients (`vscode-languageclient`) | Platform-specific path conventions |

Regardless of the transport, both sides exchange identical **Base Protocol** frames carrying **JSON-RPC 2.0** messages.

## Base protocol framing and JSON-RPC 2.0 messages

A `stdio` pipe or TCP socket is a continuous byte stream with no built-in message boundaries. The LSP Base Protocol frames each message with an HTTP-style header part followed by `\r\n\r\n` (two CRLF sequences) and the JSON-RPC content part:

```http
Content-Length: 122\r\n
\r\n
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"processId":null,"rootUri":"file:///workspace","capabilities":{}}}
```

`Content-Length` is mandatory. `Content-Type` is optional and defaults to `application/vscode-jsonrpc; charset=utf-8`. The most common framing bug is computing `Content-Length` from string character length instead of **UTF-8 byte length**.

Checking two payloads in Python 3 on macOS shows why this bug hides during ASCII-only testing and breaks as soon as non-ASCII text appears:

| Payload type | JSON-RPC body | Character count (`len`) | UTF-8 byte length | Delta |
| :--- | :--- | :---: | :---: | :---: |
| ASCII only | `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"processId":null,"rootUri":"file:///workspace","capabilities":{}}}` | `122` | `122` | `0` |
| Korean + emoji | `{"jsonrpc":"2.0","method":"window/logMessage","params":{"type":3,"message":"초기화 완료 🚀"}}` | `87` | **`100`** | **`13` bytes** |

For the ASCII `initialize` request, character count and UTF-8 byte length match at `122`. For the Korean and emoji `window/logMessage` notification, each Korean character takes 3 bytes in UTF-8 and the rocket emoji `🚀` takes 4 bytes, pushing the payload from 87 characters to **100 bytes**. If the sender writes `Content-Length: 87`, the receiver slices right through the middle of `'완'` at byte 87 (leaving an incomplete, corrupted JSON body) and treats the leftover 13 bytes (the trailing bytes of `'완'` plus `료 🚀"}}`) as the start of the next header. The parser then fails to find `Content-Length` or hangs waiting for `\r\n\r\n`.

Inside the content part, LSP uses three **JSON-RPC 2.0** message types:

| Message type | Required fields | Expects response? | Example LSP methods |
| :--- | :--- | :---: | :--- |
| **Request** | `jsonrpc`, `id`, `method` (optional `params`) | Yes (`Response`) | `initialize`, `textDocument/hover`, `shutdown` |
| **Response** | `jsonrpc`, `id`, plus `result` or `error` | No | Result payload or JSON-RPC error object |
| **Notification** | `jsonrpc`, `method` (optional `params`, no `id`) | No (must not reply) | `initialized`, `textDocument/didChange`, `exit` |

The `id` field distinguishes a Request from a Notification. Sending a Response to a Notification violates the protocol, and altering the `id` type (integer vs. string) in a Response prevents the client from matching the reply to its pending request. Note that while wire framing always uses UTF-8 bytes, cursor positions inside documents (`Position.character`) follow a separate position encoding negotiation—covered in [LSP document synchronization and UTF-16 position encoding](/en/posts/lsp-document-sync-utf16-position-encoding/).

## Lifecycle state transitions and exit codes

An LSP session can't jump straight into hover or completion requests. Both sides must follow a strict **initialize → active session → shutdown → exit** state machine:

```mermaid
sequenceDiagram
    participant C as Client (Editor)
    participant S as Language Server

    C->>S: Request: initialize (ClientCapabilities)
    S-->>C: Response: InitializeResult (ServerCapabilities)
    C->>S: Notification: initialized
    Note over C,S: Active session (sync, diagnostics, dynamic registration)
    C->>S: Request: shutdown
    S-->>C: Response: result = null
    C->>S: Notification: exit
    Note over S: Exit code 0 (after shutdown)
```

Three lifecycle rules enforce this sequence:

1. **Rejecting pre-initialization requests (`-32002`)**: Until the server receives `initialize`, it must reject any other Request with error code **`-32002` (`ServerNotInitialized`)**. Notifications received before `initialize` (other than `exit`) must be dropped silently.
2. **Separating the `initialize` response from `initialized`**: Before sending `InitializeResult`, the server can't send arbitrary requests or notifications back to the client (the spec allows only `window/showMessage`, `window/logMessage`, `telemetry/event`, `window/showMessageRequest`, and `$/progress` when `workDoneToken` was provided). Once the client processes `InitializeResult`, it sends the `initialized` notification to signal that it's ready for server-initiated requests such as `client/registerCapability`.
3. **Two-step teardown (`shutdown` then `exit`)**: Splitting teardown into a Request and a Notification lets the server flush indexes and release file handles while the client waits for confirmation:
   - On `shutdown`, the server cleans up resources and replies with `result: null`. Any subsequent request must fail with **`-32600` (`InvalidRequest`)**, and the client must not send any message other than the `exit` notification.
   - On `exit`, the server terminates immediately with exit code **`0`** if it already received `shutdown`, or exit code **`1`** if `exit` arrived without a prior `shutdown`.

This exit-code contract gives the editor a reliable signal to distinguish a clean shutdown from an aborted startup or protocol error.

## Static vs. dynamic capability negotiation

Not every editor or language server implements the full LSP 3.17/3.18 surface. Capability negotiation lets both sides declare what they support before exchanging feature requests.

### Static registration

During `initialize`, the client sends `ClientCapabilities` (for example, whether it renders hierarchical document symbols or snippet completions). The server inspects those flags and returns `ServerCapabilities` in `InitializeResult`:

```json
{
  "capabilities": {
    "textDocumentSync": 2,
    "hoverProvider": true,
    "definitionProvider": true,
    "completionProvider": {
      "triggerCharacters": [".", ":"]
    }
  }
}
```

### Dynamic registration

Some capabilities depend on workspace configuration files that aren't known until after startup, or need to be toggled as project settings change. After receiving `initialized`, the server can send a **`client/registerCapability`** request to register a feature at runtime and `client/unregisterCapability` to remove it later:

```json
{
  "jsonrpc": "2.0",
  "id": 10,
  "method": "client/registerCapability",
  "params": {
    "registrations": [
      {
        "id": "watch-kotlin-files",
        "method": "workspace/didChangeWatchedFiles",
        "registerOptions": {
          "watchers": [{ "globPattern": "**/*.kt" }]
        }
      }
    ]
  }
}
```

Here is how the two mechanisms compare:

| Dimension | Static registration (`InitializeResult`) | Dynamic registration (`client/registerCapability`) |
| :--- | :--- | :--- |
| **Timing** | Fixed once in the `initialize` response | Registered or unregistered at any point after `initialized` |
| **Prerequisite** | Supported by all LSP clients | Requires `dynamicRegistration: true` for that capability in `ClientCapabilities` |
| **Scoping** | Applies globally to the server | Supports fine-grained `documentSelector` or file `watchers` |
| **Complexity** | Low (no extra round-trips or ID tracking) | Higher (must track registration IDs and handle unsupported clients) |

**When not to use dynamic registration:** Skip it if the client doesn't advertise `dynamicRegistration: true` for that capability—otherwise the client rejects or ignores the request. Also skip it for single-language servers whose feature set never changes at runtime; static capabilities avoid extra round-trips and registration-state bookkeeping. Reserve dynamic registration for runtime-dependent features like `workspace/didChangeWatchedFiles` or multi-language servers that activate providers per workspace config.

## Common protocol pitfalls and verification checklist

Most early LSP integration failures happen at the wire boundary rather than inside language analysis logic.

> **Warning: `stdout` is reserved exclusively for protocol frames in `stdio` mode.**
> A single `println()`, `console.log()`, or `print()` written to `stdout` breaks the client's `Content-Length` header parser. Route all server diagnostics to **`stderr`** or send them as **`window/logMessage`** notifications.
{: .prompt-warning }

Before debugging higher-level features like completions or diagnostics, check these five protocol boundaries:

- **Byte-accurate framing**: Verify `Content-Length` uses UTF-8 byte length (for example, `len(body.encode("utf-8"))`) and headers terminate with `\r\n\r\n`, not `\n\n`.
- **Clean `stdout` stream**: Confirm logging frameworks (such as Logback or SLF4J) and runtime startup banners write to `stderr`, never `stdout`.
- **Pre-initialization guard**: Check that requests before `initialize` return `-32002` (`ServerNotInitialized`) and non-`exit` notifications are dropped.
- **Clean teardown and orphan prevention**: Verify `shutdown` + `exit` returns code `0`, `exit` alone returns code `1`, and `stdin` EOF terminates the server so crashed editors don't leave orphan processes behind.
- **Dynamic registration fallback**: Inspect `dynamicRegistration: true` in `ClientCapabilities` before calling `client/registerCapability`, and fall back to static `ServerCapabilities` when it's absent or `false`.

## References

{% linkpreview "https://microsoft.github.io/language-server-protocol/specifications/lsp/3.18/specification/" %}

{% linkpreview "https://www.jsonrpc.org/specification" %}
