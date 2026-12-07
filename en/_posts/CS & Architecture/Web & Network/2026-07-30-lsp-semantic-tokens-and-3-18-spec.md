---
title: "Decoding LSP semantic tokens and key additions in LSP 3.18"
description: "How LSP encodes semantic tokens into five-integer relative tuples, when to choose full, delta, or range modes, and how LSP 3.18 additions keep compatibility."
date: 2026-07-30 12:00:00 +0900
tags: [lsp, architecture, parsing, performance, dx]
alt_url: /posts/lsp-semantic-tokens-and-3-18-spec/
mermaid: true
---

> LSP packs semantic highlighting into a flat array of five-integer relative tuples so editors can color symbols accurately without parsing thousands of JSON objects per edit. This post covers `SemanticTokensLegend` and the five-integer delta rules, when to pick `full`, `full/delta`, or `range`, and how LSP 3.18 additions preserve backward compatibility through capability negotiation.

> This post follows the official Microsoft LSP 3.17 and 3.18 specifications. The encoded token array below was cross-checked with a Python 3 script on macOS implementing the spec's delta rules.
{: .prompt-info }

## Why regex grammars fall short and what semantic tokens solve

Most editors start with regex-based TextMate grammars for syntax highlighting. Regex rules color keywords and string literals quickly, yet they have no access to the AST or type checker. They can't tell whether an identifier is a local variable or a parameter, whether it's declared `readonly`, or whether a function belongs to the standard library.

Sending one JSON object per token (`{ "line": 0, "startChar": 4, "length": 5, "type": "variable", "modifiers": ["readonly"] }`) doesn't scale either. A large source file easily produces tens of thousands of tokens, and serializing repeated field names on every keystroke adds noticeable latency to editor rendering.

Introduced in LSP 3.16 and carried forward through 3.17 and 3.18, **Semantic Tokens** solves this with two compact design choices. First, the server declares its string vocabulary once during initialization in a `SemanticTokensLegend`. Second, each token response transmits a flat `uinteger[]` array (`data`) where every token is encoded as five integers relative to the previous token.

## How `SemanticTokensLegend` and 5-integer relative encoding work

During the `initialize` handshake, the server advertises its token types and modifiers under `capabilities.semanticTokensProvider.legend`:

```json
{
  "semanticTokensProvider": {
    "legend": {
      "tokenTypes": ["keyword", "variable", "function"],
      "tokenModifiers": ["readonly", "defaultLibrary"]
    },
    "full": { "delta": true },
    "range": true
  }
}
```

Once both sides agree on the legend, `SemanticTokens.data` contains no strings at all:

- **`tokenType`**: A 0-based index into `tokenTypes`. With the legend above, `keyword` is `0`, `variable` is `1`, and `function` is `2`.
- **`tokenModifiers`**: A bitmask (`1 << index`) over `tokenModifiers`. Here `readonly` is `0b01` (`1`), `defaultLibrary` is `0b10` (`2`), both together combine via bitwise OR into `0b11` (`3`), and no modifiers is `0`.

The `data` array length is always a multiple of 5, with each consecutive group representing one token:

```text
[deltaLine, deltaStartChar, length, tokenType, tokenModifiers]
```

The most common implementation bug is missing the conditional baseline for `deltaStartChar`:

- **`deltaLine == 0` (same line as the previous token)**: `deltaStartChar` is relative to the previous token's start column, so `startChar = prevStartChar + deltaStartChar`.
- **`deltaLine > 0` (new line)**: `deltaStartChar` resets to an absolute 0-based column on the new line, so `startChar = deltaStartChar`.

```mermaid
flowchart TD
    A["Read 5-int tuple"] --> B{"deltaLine == 0?"}
    B -->|"Yes (same line)"| C["line = prevLine<br/>col = prevStartChar + deltaStartChar"]
    B -->|"No (new line)"| D["line = prevLine + deltaLine<br/>col = deltaStartChar"]
    C --> E["Resolve legend index and bitmask"]
    D --> E
```

Let's trace a concrete two-line Kotlin snippet (Line 0 and Line 2, with a blank Line 1) using the legend above:

```kotlin
// Line 0
val count = 42

// Line 2 (indented by 2 spaces)
  println(count)
```

Encoding the four tokens (`val`, `count`, `println`, `count`) produces this 20-integer `data` array:

```json
{
  "resultId": "1",
  "data": [0, 0, 3, 0, 0, 0, 4, 5, 1, 1, 2, 2, 7, 2, 2, 0, 8, 5, 1, 1]
}
```

Decoding five integers at a time recovers the exact absolute coordinates:

| # | 5-int tuple | `deltaLine` branch | Decoded `(line, col, len)` | Token, type, modifiers |
| :--- | :--- | :--- | :--- | :--- |
| 1 | `[0, 0, 3, 0, 0]` | First token (`0 + 0`, `0 + 0`) | `(0, 0, 3)` | `val` · `keyword` · none (`0`) |
| 2 | `[0, 4, 5, 1, 1]` | `deltaLine == 0` (`0 + 4 = 4`) | `(0, 4, 5)` | `count` · `variable` · `readonly` (`1`) |
| 3 | `[2, 2, 7, 2, 2]` | `deltaLine > 0` (absolute col `2`) | `(2, 2, 7)` | `println` · `function` · `defaultLibrary` (`2`) |
| 4 | `[0, 8, 5, 1, 1]` | `deltaLine == 0` (`2 + 8 = 10`) | `(2, 10, 5)` | `count` · `variable` · `readonly` (`1`) |

Token 3 (`println`) jumps from Line 0 to Line 2 (`deltaLine = 2 > 0`), so `deltaStartChar = 2` is the absolute column `2` on Line 2—independent of the previous token's column (`4`). Token 4 (`count`) stays on Line 2 (`deltaLine = 0`), so `deltaStartChar = 8` adds to `println`'s start column `2` to yield column `10`.

Keep in mind that `deltaStartChar` and `length` use the negotiated `positionEncoding` (UTF-16 code units by default), as covered in [Understanding LSP document synchronization and UTF-16 position encoding](/en/posts/lsp-document-sync-utf16-position-encoding/).

Here is a minimal Kotlin decoder implementing those exact rules:

```kotlin
// SemanticTokenDecoder.kt (LSP 3.17/3.18 relative token decoding)
data class DecodedToken(
    val line: Int,
    val startChar: Int,
    val length: Int,
    val tokenType: String,
    val modifiers: List<String>,
)

fun decodeSemanticTokens(
    data: IntArray,
    tokenTypes: List<String>,
    tokenModifiers: List<String>,
): List<DecodedToken> {
    require(data.size % 5 == 0) { "Semantic token data length must be a multiple of 5" }
    val result = ArrayList<DecodedToken>(data.size / 5)
    var prevLine = 0
    var prevStartChar = 0

    for (i in data.indices step 5) {
        val deltaLine = data[i]
        val deltaStart = data[i + 1]
        val line = prevLine + deltaLine
        val startChar = if (deltaLine == 0) prevStartChar + deltaStart else deltaStart
        val modifierBits = data[i + 4]
        val modifiers = tokenModifiers.filterIndexed { bit, _ -> (modifierBits and (1 shl bit)) != 0 }

        result += DecodedToken(
            line = line,
            startChar = startChar,
            length = data[i + 2],
            tokenType = tokenTypes[data[i + 3]],
            modifiers = modifiers,
        )
        prevLine = line
        prevStartChar = startChar
    }
    return result
}
```

## Choosing between `full`, `full/delta`, and `range` requests

LSP defines three request methods for semantic tokens depending on file size and editing latency:

- **`textDocument/semanticTokens/full`**: Returns the complete `data` array for the entire document.
- **`textDocument/semanticTokens/full/delta`**: The client sends `previousResultId`, and the server returns a `SemanticTokensDelta` whose `edits` (`start`, `deleteCount`, `data`) patch only the changed slice of the flat integer array.
- **`textDocument/semanticTokens/range`**: Computes and returns tokens only within a requested `Range` (such as the visible viewport).

| Dimension | `full` | `full/delta` | `range` |
| :--- | :--- | :--- | :--- |
| **Payload size** | Entire document `data` every time | Changed integer slices (`edits`) only | Tokens inside the requested `Range` only |
| **Server state** | Can stay stateless | Must store per-document `resultId` and prior array | Can stay stateless |
| **Implementation complexity** | Low | High (array diffing and cache eviction) | Medium (range filtering / incremental parsing) |
| **Best fit** | Small to medium files, initial server build | Large files with frequent edits, remote transports | Fast first paint on multi-thousand-line files |

**When not to use `full/delta` or rely only on Semantic Tokens:** If your typical files are a few hundred lines long or your server is stateless, `full/delta` adds memory overhead and subtle diff bugs for minimal bandwidth gain—an off-by-one `start` index shifts highlighting across the rest of the file. Likewise, don't discard TextMate grammars completely. Regex highlighting gives immediate feedback before the language server finishes initializing or type-checking, while Semantic Tokens refines colors once semantic analysis is ready.

## Key additions in LSP 3.18 and capability-based compatibility

**LSP 3.18** folds several modern editor workflows—AI inline suggestions, multi-range formatting, and snippet-aware code actions—into the core specification:

| Addition (`@since 3.18.0`) | Message / Type | Purpose | Negotiated Capability |
| :--- | :--- | :--- | :--- |
| **`textDocument/inlineCompletion`** | Client → Server Request | Inline ghost-text completions separate from dropdown `textDocument/completion` | `inlineCompletionProvider` / `textDocument.inlineCompletion` |
| **`textDocument/rangesFormatting`** | Client → Server Request | Format multiple disjoint `Range` segments in one request | `documentRangeFormattingProvider` (`rangesSupport`) |
| **`SnippetTextEdit`** | `WorkspaceEdit` extension | Allow snippet placeholders and tab stops inside workspace edits and code actions | `workspace.workspaceEdit.snippetEditSupport` |
| **`workspace/foldingRange/refresh`** | Server → Client Request | Ask the client to re-query folding ranges after config or project changes | `workspace.foldingRange.refreshSupport` |

The protocol adds these features without breaking older editors or servers because **compatibility is gated by capabilities, not by a strict protocol version bump**. As outlined in [How the LSP base protocol, lifecycle, and capability negotiation work](/en/posts/lsp-base-protocol-lifecycle-capabilities/), both sides exchange `ClientCapabilities` and `ServerCapabilities` during `initialize` and only use features that both parties advertise.

For example, even if your server implements LSP 3.18, it must fall back to plain `TextEdit` whenever a client doesn't set `workspace.workspaceEdit.snippetEditSupport: true`. The same applies to `workspace/foldingRange/refresh`: only send it when `workspace.foldingRange.refreshSupport` is `true`. Because editor clients (VS Code, Neovim, Helix) and LSP SDKs adopt 3.18 features at different speeds, runtime capability checks are what keep a single language server working across all of them.

## Implementation pitfalls and checklist

These recurring edge cases account for most bugs when shipping semantic tokens and LSP 3.18 features:

> **Warning: Token ordering and multiline tokens**
> Because `data` is an array of unsigned integers (`uinteger[]`), tokens must be strictly sorted by `(line, startChar)` ascending; out-of-order tokens produce negative deltas and violate the protocol. In addition, unless the client advertises `textDocument.semanticTokens.multilineTokenSupport: true`, you must split multiline constructs (block comments, multiline strings) into one token per line.
{: .prompt-warning }

> **Warning: Handling missing `previousResultId` in `full/delta`**
> Don't fail the request if the server restarted or evicted the cached token array for `previousResultId`. The LSP specification explicitly allows a `textDocument/semanticTokens/full/delta` handler to return a full `SemanticTokens` payload as a fallback.
{: .prompt-warning }

Before shipping Semantic Tokens or LSP 3.18 features, verify these five checks:

- **Bitmask width**: Keep `tokenModifiers` at 31 entries or fewer (bits `0..30`) so every modifier fits within LSP's `uinteger` range (`0` to `2^31 - 1`).
- **Round-trip delta tests**: Include unit tests covering same-line adjacent tokens and multi-line jumps across blank lines to catch `deltaLine == 0` reset bugs.
- **Position encoding consistency**: Compute `deltaStartChar` and `length` in the negotiated `positionEncoding` (UTF-16 code units by default), never raw UTF-8 byte counts.
- **Incremental rollout**: Ship `full` first for correctness, then add `full/delta` or `range` once profiling shows large-file transport or re-rendering bottlenecks.
- **Runtime capability guards**: Gate `SnippetTextEdit`, `workspace/foldingRange/refresh`, and `inlineCompletion` behind explicit `ClientCapabilities` checks with safe fallbacks for older clients.

## References

{% linkpreview "https://microsoft.github.io/language-server-protocol/specifications/lsp/3.18/specification/" %}

{% linkpreview "https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/" %}
