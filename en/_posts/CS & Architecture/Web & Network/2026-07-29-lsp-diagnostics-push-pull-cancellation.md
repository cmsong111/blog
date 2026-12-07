---
title: "LSP push vs. pull diagnostics, cancellation, and ContentModified"
description: "Compare LSP push and 3.17+ pull diagnostics with resultId caching, plus $/cancelRequest, ContentModified (-32801), and $/progress handling."
date: 2026-07-29 12:00:00 +0900
tags: [lsp, architecture, async, concurrency, performance]
alt_url: /posts/lsp-diagnostics-push-pull-cancellation/
mermaid: true
---

> When you type fast in an editor, a language server often analyzes an older document snapshot while the client waits on stale results. This post explains how LSP 3.17/3.18 handles push vs. pull diagnostics, `previousResultId` caching, `$/cancelRequest`, `-32801 ContentModified`, and `WorkDoneProgress`.

> All message schemas, error codes, and state rules in this post follow the official LSP 3.17 and 3.18 specifications.
{: .prompt-info }

## Why diagnostics and async requests drift during rapid edits

Every keystroke sends a `textDocument/didChange` notification with a monotonically increasing document `version`, as covered in [LSP document synchronization and UTF-16 position encoding](/en/posts/lsp-document-sync-utf16-position-encoding/). Type checking and linting take far longer than a keystroke, so the server almost always lags behind the buffer.

That gap creates two recurring problems:

1. **Wasted analysis and stale squiggles**: Under the classic push model, the server decides when to analyze and broadcast diagnostics. It can waste CPU on background tabs or intermediate edits, and it must track when to clear diagnostics for closed or deleted files.
2. **Stale async requests**: Suppose the server starts computing completions or diagnostics for document version 10, and versions 11 and 12 arrive mid-flight. Returning a generic error triggers noisy popups in the editor UI, while silently dropping the request leaks pending request state on the client.

LSP addresses these two problems with **pull diagnostics (LSP 3.17+)** and explicit **cancellation (`$/cancelRequest`) and invalidation (`-32801 ContentModified`)** rules.

## How push and pull diagnostics work under the hood

### Push diagnostics: `textDocument/publishDiagnostics`

In the push model, the server sends a one-way **Notification** to the client whenever it finishes analyzing a file.

```json
{
  "jsonrpc": "2.0",
  "method": "textDocument/publishDiagnostics",
  "params": {
    "uri": "file:///workspace/src/Main.kt",
    "version": 12,
    "diagnostics": [
      {
        "range": {
          "start": { "line": 4, "character": 8 },
          "end": { "line": 4, "character": 15 }
        },
        "severity": 1,
        "source": "kotlin-lsp",
        "message": "Unresolved reference: compute"
      }
    ]
  }
}
```

Each push replaces the entire diagnostic list for that `uri`. To clear errors after a fix or a `didClose`, the server must explicitly push an empty `diagnostics: []` array. The optional `version` field (added in LSP 3.15) lets clients discard results for outdated document versions, but because `publishDiagnostics` is a notification, the client can't cancel an in-flight push or negotiate result caching.

### Pull diagnostics: `textDocument/diagnostic` and `previousResultId`

LSP 3.17 flips control to the client. When a server advertises `capabilities.diagnosticProvider` in `InitializeResult`, the client sends a `textDocument/diagnostic` **Request** only when it actually needs diagnostics—such as opening a file, switching focus, or after an edit debounce.

The key optimization is `resultId` caching. The server attaches a `resultId` to a `kind: "full"` report, and the client echoes it back as `previousResultId` on the next pull.

```mermaid
sequenceDiagram
    participant C as Client
    participant S as Server

    C->>S: textDocument/diagnostic (uri)
    S-->>C: kind: "full", resultId: "v1", items: [...]
    Note over C,S: Edit that does not change diagnostics
    C->>S: textDocument/diagnostic (previousResultId: "v1")
    S-->>C: kind: "unchanged", resultId: "v1"
    Note over S: External config change detected
    S->>C: workspace/diagnostic/refresh (request)
    C->>S: textDocument/diagnostic (previousResultId: "v1")
    S-->>C: kind: "full", resultId: "v2", items: [...]
```

If diagnostics haven't changed, the server skips re-serializing the full array and returns an `unchanged` report instead:

```json
{
  "jsonrpc": "2.0",
  "id": 18,
  "result": {
    "kind": "unchanged",
    "resultId": "v1"
  }
}
```

### Cross-file dependencies and workspace diagnostics

Editing a function signature in one file can break callers in other files. Pull diagnostics handle cross-file impact with three mechanisms:

- **`interFileDependencies`**: Setting this flag to `true` in `DiagnosticOptions` tells the client that editing one file can invalidate diagnostics in other open files, so it should re-pull them.
- **`relatedDocuments`**: A `textDocument/diagnostic` response can include a `relatedDocuments` map containing `full` or `unchanged` reports for related files in the same round-trip.
- **`workspace/diagnostic` and `workspace/diagnostic/refresh`**: To collect diagnostics across unopened files, the client calls `workspace/diagnostic` with a list of per-file `previousResultIds` and receives large results incrementally via `PartialResultParams`. When external state changes outside editor edits—like a build file or dependency update—the server sends `workspace/diagnostic/refresh` to ask the client to re-pull.

## Push vs. pull diagnostics and when not to switch

Choosing between push and pull decides which side owns scheduling, caching, and lifecycle cleanup.

| Dimension | Push (`textDocument/publishDiagnostics`) | Pull (`textDocument/diagnostic`, `workspace/diagnostic`) |
| :--- | :--- | :--- |
| **Message flow & owner** | Server → Client Notification (server-driven) | Client → Server Request/Response (client-driven) |
| **Spec support** | LSP 3.0+ (universal client support) | LSP 3.17+ (requires `diagnosticProvider` negotiation) |
| **Deduplication** | None (re-sends full diagnostic array every time) | `previousResultId` + `kind: "unchanged"` skips payload |
| **Cancellation & retry** | Not cancellable per notification | Supports `$/cancelRequest` and `-32802` `retriggerRequest` |
| **Unopened files** | Server pushes and cleans up manually | Synced with client via `workspace/diagnostic` |
| **Server complexity** | Low (publish whenever analysis finishes) | Moderate (manage `resultId`, dependencies, and `refresh`) |

### When not to adopt pull diagnostics

Pull diagnostics are cleaner on paper, but they aren't the right default for every server:

- **Broad legacy editor support**: If a client doesn't advertise `ClientCapabilities.textDocument.diagnostic`, it won't send pull requests at all. Supporting older editors requires keeping push as a fallback or staying push-only.
- **Fast, single-file DSLs**: If parsing and validation finish in a couple of milliseconds with zero cross-file dependencies, tracking `resultId` tokens and `refresh` signals adds state without saving meaningful work.
- **External build-daemon architectures**: When an external compiler watcher already streams per-file errors on its own schedule, forwarding those updates through `publishDiagnostics` maps directly to the underlying process.

## Request cancellation (`$/cancelRequest`) and `ContentModified` (`-32801`)

Every async LSP request—completion, hover, semantic tokens, or pull diagnostics—faces edit races. LSP manages them through **client-initiated cancellation** and **server-initiated invalidation**.

```mermaid
sequenceDiagram
    participant C as Client
    participant S as Server

    C->>S: Request id=42 (textDocument/completion, v10)
    C->>S: textDocument/didChange (v11)
    C->>S: $/cancelRequest (id=42)
    S-->>C: Error id=42 (code: -32800 RequestCancelled)
    Note over C: No UI error; re-request for v11
    C->>S: Request id=43 (textDocument/completion, v11)
    S-->>C: Result id=43 (completions for v11)
```

### `$/cancelRequest` and `-32800 RequestCancelled`

When a client no longer needs an in-flight request, it sends a `$/cancelRequest` notification with the target `id`:

```json
{
  "jsonrpc": "2.0",
  "method": "$/cancelRequest",
  "params": { "id": 42 }
}
```

One spec requirement trips up many server implementations: **a cancelled request must still return a response.** Cancellation is best-effort. If the server already finished computing the result, it returns the normal `result`. If it aborted early, it returns error code `-32800 (RequestCancelled)`. Silently dropping the request leaves an unresolved entry in the client's request map.

### `-32801 ContentModified` and `-32802 ServerCancelled`

Sometimes the server detects stale state before any `$/cancelRequest` arrives—for example, a worker thread starts reading version 10 while version 11's `didChange` lands on the main loop.

Instead of returning stale data, the server aborts and responds with **`-32801 (ContentModified)`**:

```json
{
  "jsonrpc": "2.0",
  "id": 43,
  "error": {
    "code": -32801,
    "message": "Document version 10 was superseded by version 11"
  }
}
```

The LSP spec states that clients **generally should not show an error message in the UI** for `-32801`. If the result is still needed, the client silently re-issues the request against the latest buffer state.

LSP 3.17 also defines **`-32802 (ServerCancelled)`** for requests that explicitly allow server-side cancellation. In pull diagnostics (`textDocument/diagnostic` and `workspace/diagnostic`), the server can attach `data: { "retriggerRequest": true }` to indicate whether to retry automatically; if `data` is omitted, `retriggerRequest: true` is the default.

| Error code | Constant | Trigger | Expected client behavior |
| :--- | :--- | :--- | :--- |
| `-32800` | `RequestCancelled` | Server honors client's `$/cancelRequest` | Hide from UI; discard request |
| `-32801` | `ContentModified` | Server detects document changed mid-request | Hide from UI; silently re-request if still needed |
| `-32802` | `ServerCancelled` | Server cancels work on its own (3.17+) | Hide from UI; retry if `retriggerRequest: true` |

## Reporting long-running work with WorkDoneProgress (`$/progress`)

Workspace indexing and full `workspace/diagnostic` runs can take several seconds. Without feedback, users assume the server froze. LSP standardizes progress reporting through `$/progress` notifications and `WorkDoneProgress`.

A `ProgressToken` (string or integer) is established in one of two ways:

1. **Client-initiated**: The client includes `workDoneToken` in request params (such as `initialize` or `workspace/diagnostic`). The server immediately streams `$/progress` notifications using that token.
2. **Server-initiated**: When the client advertises `ClientCapabilities.window.workDoneProgress: true`, the server can report background tasks not tied to a request by first sending a `window/workDoneProgress/create` request with a new `token`. Once the client acknowledges it, the server sends `$/progress` updates.

Every `WorkDoneProgress` sequence follows **`begin` → `report` (zero or more) → `end`**:

```json
{
  "jsonrpc": "2.0",
  "method": "$/progress",
  "params": {
    "token": "workspace-index-1",
    "value": {
      "kind": "begin",
      "title": "Indexing workspace",
      "cancellable": true,
      "message": "0 / 420 files",
      "percentage": 0
    }
  }
}
```

Setting `cancellable: true` in `begin` exposes a cancel button in the editor UI. The cancellation message depends on who created the token: for **server-initiated progress** (`window/workDoneProgress/create`), the client sends a `window/workDoneProgress/cancel` notification; for **client-initiated progress** (`workDoneToken`), the client cancels the underlying request with `$/cancelRequest`. In either case, the server must still send a final `kind: "end"` notification so the editor closes the progress indicator.

Methods prefixed with `$/` (like `$/cancelRequest` and `$/progress`) are protocol-level control messages. Per the spec, an implementation may ignore an unrecognized `$/` **notification**, but it must still reply with `-32601 (MethodNotFound)` to an unrecognized `$/` **request**.

## Production pitfalls and implementation checklist

Async diagnostics and cancellation bugs rarely show up in single-file happy paths—they surface under rapid typing and error recovery.

> **Warning: Missing responses and orphaned progress spinners**
> Dropping a response after `$/cancelRequest` leaks pending requests in the client. Skipping `kind: "end"` when a background task throws leaves a stuck spinner in the editor status bar. Wrap request handlers and progress tokens in `try/finally` or RAII guards so every request gets a reply and every token closes cleanly.
{: .prompt-warning }

Before shipping an LSP server or client integration, check these five items:

- [ ] **Decide your push/pull strategy explicitly**: Check `ClientCapabilities.textDocument.diagnostic` during `initialize` and decide whether to require pull or fall back to `publishDiagnostics`.
- [ ] **Pin immutable document snapshots**: Capture the document `version` when dispatching async work, and return `-32801 ContentModified` if a newer `didChange` arrives before completion.
- [ ] **Always reply to cancelled requests**: After handling `$/cancelRequest`, emit exactly one response—either the completed `result` or `-32800 RequestCancelled`.
- [ ] **Scope `resultId` hashes to dependencies**: When `interFileDependencies` is `true`, include upstream file and config versions in your `resultId` calculation so stale `unchanged` responses aren't returned.
- [ ] **Guarantee `WorkDoneProgress` `end` notifications**: Ensure normal completion, cancellation, and unexpected exceptions all emit `kind: "end"` for every created token.

## References

{% linkpreview "https://microsoft.github.io/language-server-protocol/specifications/lsp/3.18/specification/" %}
