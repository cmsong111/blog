---
title: "LSP document synchronization and UTF-16 position encoding"
description: "How LSP 3.17/3.18 syncs buffers with Full vs. Incremental edits, why positions default to UTF-16 code units, and how positionEncoding negotiation works."
date: 2026-07-28 12:00:00 +0900
tags: [lsp, architecture, parsing, json, troubleshooting]
alt_url: /posts/lsp-document-sync-utf16-position-encoding/
mermaid: true
---

> When diagnostic squiggles drift off target on lines with Korean text or emoji, or autocomplete slows down in large files, the cause is usually a mismatch between LSP document synchronization and UTF-16 position encoding. This post breaks down open-buffer ownership, `Full` vs. `Incremental` sync payloads, and `positionEncoding` negotiation in LSP 3.17 and 3.18.

> Based on the official Microsoft LSP 3.17 and 3.18 specifications. Payload sizes and character offsets were verified locally with Python 3 on macOS.
{: .prompt-info }

## Why document sync and position encoding break together

A language server has to compute diagnostics and completions while you type, long before you hit save. Because the file on disk is stale during active editing, the client streams buffer changes to the server as JSON-RPC notifications.

Those edits depend on a shared coordinate system. In `Incremental` sync mode, every edit specifies a `(line, character)` range to replace. If the client counts `character` in UTF-16 code units while the server indexes its in-memory text by UTF-8 bytes, the first multibyte character breaks more than hover highlights. Every subsequent incremental patch lands at the wrong byte boundary, corrupting the server's copy of the document until you close and reopen the file.

That is why document synchronization and position encoding must be designed and debugged as one unit.

## Document synchronization lifecycle and buffer ownership

In LSP, an open text document moves through four one-way JSON-RPC notifications. Because notifications expect no response, the client can send edits without stalling the editor UI.

```mermaid
sequenceDiagram
    participant C as Client
    participant S as Server
    C->>S: textDocument/didOpen (version: 1)
    Note over C,S: Source of truth: Client buffer
    C->>S: textDocument/didChange (version: 2)
    C->>S: textDocument/didChange (version: 5)
    C->>S: textDocument/didSave
    C->>S: textDocument/didClose
    Note over C,S: Source of truth: Disk file
```

The central rule is **buffer ownership transfer**:

1. **`textDocument/didOpen`**: When a file opens in the editor, the client sends its URI, language ID, initial `version`, and full `text`. From this point until `didClose`, the **client's in-memory buffer** is the sole source of truth—the server must not read the file from disk to override it.
2. **`textDocument/didChange`**: Each edit bumps `version` and sends the delta or full text. The spec requires `version` to be **strictly increasing**, not consecutive. Undo operations or batched edits can legitimately jump from version `2` to `5`.
3. **`textDocument/didSave`**: Sent when the user saves to disk. A server that wants the full text on save can set `TextDocumentSyncOptions.save.includeText` to `true` during initialization. If it needs to intervene before saving (such as formatting), it can opt into `willSave` or `willSaveWaitUntil`.
4. **`textDocument/didClose`**: Closing the tab hands ownership back to the filesystem. The server drops its in-memory buffer and falls back to disk if later analysis needs that file.

For how capabilities are advertised during startup, see [How the LSP base protocol, lifecycle, and capability negotiation work](/en/posts/lsp-base-protocol-lifecycle-capabilities/). For how version bumps cancel stale in-flight requests, see [LSP push vs. pull diagnostics, request cancellation, and ContentModified](/en/posts/lsp-diagnostics-push-pull-cancellation/).

## Full vs. Incremental sync: payload cost and trade-offs

During `initialize`, the server declares its sync mode in `capabilities.textDocumentSync` using `TextDocumentSyncKind`:

- **`None (0)`**: The server does not receive document sync notifications.
- **`Full (1)`**: Every `didChange` sends the entire document text.
- **`Incremental (2)`**: Every `didChange` sends only the changed `range` and replacement `text`.

The bandwidth difference shows up even on a modest file. Inserting a single character `0` at the end of a 101-line Kotlin file (`fun helper0..99` plus `val result = helper0(1)`) produces these JSON-RPC body sizes:

```mermaid
xychart-beta
    title "didChange JSON-RPC body size for a 1-char edit in a 101-line Kotlin file (bytes)"
    x-axis ["Full (1)", "Incremental (2)"]
    y-axis "Payload (bytes)" 0 --> 4000
    bar [3759, 236]
```

For the same single keystroke, `Full (1)` sends **3,759 bytes**, while `Incremental (2)` sends **236 bytes**—roughly **15.9× smaller**. In a multi-thousand-line source file, serializing and re-parsing the full text on every keystroke scales linearly with file size.

An `Incremental (2)` notification carries a `contentChanges` array of range-based edits:

```json
{
  "jsonrpc": "2.0",
  "method": "textDocument/didChange",
  "params": {
    "textDocument": {
      "uri": "file:///workspace/Main.kt",
      "version": 2
    },
    "contentChanges": [
      {
        "range": {
          "start": { "line": 100, "character": 23 },
          "end": { "line": 100, "character": 23 }
        },
        "text": "0"
      }
    ]
  }
}
```

The server must apply entries in `contentChanges` **sequentially in array order**. The second entry's `range` is computed against the document state *after* the first edit has been applied, not against the pre-change snapshot.

| Dimension | `None (0)` | `Full (1)` | `Incremental (2)` |
| :--- | :--- | :--- | :--- |
| Payload per edit | None | Entire document text | Changed `range` + replacement `text` |
| 1-char edit (101-line file) | 0 bytes | 3,759 bytes | 236 bytes |
| Server implementation cost | Minimal | Low (replace string) | High (line index / rope + encoding conversion) |
| Incremental parser fit (e.g., Tree-sitter) | N/A | Poor (full re-parse) | Strong (re-parse edited ranges) |
| Best fit | Disk-only linters | Config files, small DSLs, prototypes | General-purpose language servers, large files |

### When not to use `Incremental`

`Incremental (2)` isn't automatically the right choice. If your parser always re-parses the whole file from scratch and your target files are small configs or DSLs of a few hundred lines, `Full (1)` removes an entire class of state bugs. Supporting `Incremental` means maintaining an accurate line table or rope structure, applying batched edits sequentially, and converting position encodings without off-by-one errors. A single mistake causes silent sync drift where the server and editor disagree on file contents.

## Why LSP defaults to UTF-16 and how offsets diverge

LSP represents a cursor location as a zero-based `Position(line, character)`, and a `Range` as a half-open interval `[start, end)`. The spec's most frequent source of confusion is that **`Position.character` defaults to UTF-16 code units**.

LSP originated at Microsoft alongside VS Code and the TypeScript language server. JavaScript, TypeScript, Electron, Java, and C# all index strings by UTF-16 code units, so UTF-16 became the protocol's baseline.

Languages and parsers that store strings as UTF-8 bytes—such as Rust, Go, or byte-sliced C++ parsers—use a different index space. On pure ASCII lines, UTF-8, UTF-16, and UTF-32 offsets match. Once a line includes Hangul or emoji, each encoding counts different units:

| Character | Unicode code point | UTF-8 (bytes) | UTF-16 (code units) | UTF-32 (code points) |
| :--- | :--- | :--- | :--- | :--- |
| `'a'` (ASCII) | U+0061 | 1 byte | 1 unit | 1 code point |
| `'안'` (Hangul, BMP) | U+C548 | 3 bytes | 1 unit | 1 code point |
| `'🚀'` (Emoji, non-BMP) | U+1F680 | 4 bytes | 2 units (surrogate pair) | 1 code point |

Take the line `val msg = "안녕🚀"; foo()` and measure the offset of `foo` right after the prefix `val msg = "안녕🚀"; `. You can verify the three offsets locally with Python 3:

```python
# position_offset_check.py (Python 3)
line = 'val msg = "안녕🚀"; foo()'
prefix = line[:line.index('foo')]

utf8_offset = len(prefix.encode('utf-8'))
utf16_offset = len(prefix.encode('utf-16-le')) // 2
utf32_offset = len(prefix)

print(f"prefix       : {prefix!r}")
print(f"UTF-8 bytes  : {utf8_offset}")   # 24
print(f"UTF-16 units : {utf16_offset}")  # 18
print(f"UTF-32 points: {utf32_offset}")  # 17
```

The same position yields three different numbers:

- **UTF-8 byte offset**: `24` (2 Hangul chars × 3B + 1 emoji × 4B + 14 ASCII bytes)
- **UTF-16 code unit offset (LSP default)**: `18` (2 Hangul chars × 1 unit + 1 surrogate-pair emoji × 2 units + 14 ASCII units)
- **UTF-32 code point offset**: `17` (17 Unicode scalar values)

If a UTF-8 server sends `character: 24` without converting, a UTF-16 client places the marker 6 units past the real start of `foo` (`18`)—beyond the closing `()` at the end of the line. In the reverse direction, if the server applies an incremental edit at UTF-16 offset `18` as if it were UTF-8 byte `18`, it slices into the middle of `🚀` (byte 18 of bytes `17..20`), corrupting UTF-8 boundaries or triggering a runtime panic.

## Negotiating `positionEncoding` in LSP 3.17+

To eliminate unnecessary UTF-16 conversions in UTF-8-native servers like `rust-analyzer` or `clangd`, LSP 3.17 added explicit `positionEncoding` negotiation during `initialize`.

The handshake works in three steps:

1. The client lists the encodings it supports in `InitializeParams.capabilities.general.positionEncodings`, ordered by preference.
2. The server picks one supported value and returns it in `InitializeResult.capabilities.positionEncoding`.
3. The negotiated encoding applies to all `Position`, `Range`, document sync, diagnostic, and semantic token coordinates for the rest of the session.

Client `initialize` params advertising supported encodings:

```json
{
  "capabilities": {
    "general": {
      "positionEncodings": ["utf-8", "utf-16"]
    }
  }
}
```

Server `initialize` result selecting `"utf-8"` alongside incremental sync:

```json
{
  "capabilities": {
    "positionEncoding": "utf-8",
    "textDocumentSync": 2
  }
}
```

`PositionEncodingKind` defines three standard values: `"utf-8"`, `"utf-16"`, and `"utf-32"`. Two compatibility rules apply:

- **Mandatory fallback**: If the client omits `positionEncodings` or the server omits `positionEncoding`, both sides must fall back to `"utf-16"`.
- **Client baseline**: Every LSP client must support `"utf-16"`. A server that refuses to fall back to `"utf-16"` will break with older editors or clients that only advertise UTF-16.

In practice, a general-purpose server should negotiate `"utf-8"` when the client offers it, and keep a clean UTF-16 conversion layer ready when the client doesn't.

## Production pitfalls and checklist

Four edge cases account for most document-sync and cursor-offset bugs in production language servers:

> **Watch out for these four edge cases**
> 1. **Reading open files from disk**: Between `didOpen` and `didClose`, disk contents lag behind unsaved edits. Reading from disk produces stale diagnostics and broken completions.
> 2. **Ignoring full-text entries in `Incremental` mode**: Even when you negotiate `Incremental (2)`, a client can still send a `contentChanges` item without a `range` field. Treat any entry missing `range` as a full-document replacement.
> 3. **Assuming `version` increments by `+1`**: Rejecting a `didChange` notification because `version != prev + 1` breaks undo stacks and multi-edit batches. Check only that `version` is strictly greater than the previous one.
> 4. **Out-of-range `character` values and surrogate boundaries**: Per the spec, if `character` exceeds the line length, clamp it to the end of that line. Guard your UTF-16-to-UTF-8 mapper so a coordinate pointing inside a surrogate pair clamps safely instead of panicking.
{: .prompt-warning }

Before shipping a custom LSP server or debugging offset drift, run through this checklist:

- [ ] Treat the client's in-memory buffer as the source of truth from `didOpen` until `didClose`.
- [ ] Choose `Full (1)` vs. `Incremental (2)` based on file size and whether your parser actually supports incremental re-parsing.
- [ ] Apply `contentChanges` entries sequentially and handle missing `range` fields as full-buffer replacements.
- [ ] Unit-test line/character conversion with mixed ASCII, BMP multibyte characters (`안녕`), and non-BMP surrogate-pair emoji (`🚀`).
- [ ] Inspect `general.positionEncodings` during `initialize` and fall back to `"utf-16"` when negotiation is absent.

### References

{% linkpreview "https://microsoft.github.io/language-server-protocol/specifications/lsp/3.18/specification/" %}

{% linkpreview "https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/" %}
