---
title: "Context engineering and memory architecture in coding agents"
description: "How Claude Code, Codex, and Antigravity handle context rot, compaction, KV cache prefix stability, lazy MCP loading, and four-layer agent memory."
date: 2026-12-25 12:00:00 +0900
tags: [ai-agent, llm, caching, mcp, architecture]
alt_url: /posts/context-engineering-agent-memory-coding-agents/
mermaid: true
chart: true
---

> Even with 200K–1M token context windows, long coding-agent sessions lose early constraints and drive up token costs well before hitting the limit. This post breaks down how Claude Code, OpenAI Codex, and Google Antigravity address that failure across five architectural axes—context rot, compaction, prompt caching, progressive disclosure, and four-layer memory—backed by official docs and a deterministic 10-turn KV cache simulation.

> All agent features and API caching specifications in this post reflect **official documentation and engineering blogs verified on 2026-12-20**. Undisclosed internals—such as server-side compaction prompts, exact default threshold formulas, and proprietary cache routing—are separated explicitly from documented behavior.
{: .prompt-info }

---

## 1. Why coding agents drift inside a 1M-token window

Run a multi-file refactoring session for more than thirty minutes and you'll recognize the pattern. The context meter isn't even halfway full, yet the agent skips a test rule you agreed on at the start, rereads a file it just edited, or repeats a failed fix. Treating a 200K–1M token window as bottomless RAM breaks down fast in real engineering work.

Anthropic's engineering team frames this shift as moving from **prompt engineering** to **context engineering**. The core idea is to treat the context window as a finite **attention budget** with diminishing marginal returns rather than free storage. Because transformer self-attention weighs pairwise token interactions across the entire sequence, every stale stack trace and verbose tool dump competes with active constraints for model attention. Context engineering aims for the **smallest possible set of high-signal tokens** needed for the current step—not the largest dump of project history.

Empirical benchmarks back this up. Chroma Research's **Context Rot** study evaluated 18 frontier models and exposed the blind spot in classic Needle-in-a-Haystack (NIAH) tests. Standard NIAH relies heavily on **lexical matching**, where a model locates a nearly verbatim phrase in long text. When Chroma lowered lexical similarity to force **semantic reasoning**, injected plausible **distractors**, or evaluated long-horizon conversations (LongMemEval), model accuracy degraded **non-uniformly** as input length grew.

That degradation doesn't wait for a single cliff at 100K or 500K tokens. It starts well below the nominal 200K–1M ceiling and varies by model, task complexity, and distractor density. Coding-agent sessions happen to produce high distractor density: failed compiler output, similarly named test fixtures, and superseded diffs pile up turn after turn. Surviving long sessions depends less on raw window size and more on runtime mechanisms that **compress stale history (compaction), reuse stable prefixes (prompt caching), and defer heavy payloads until needed (progressive disclosure)**.

---

## 2. How compaction works and what survives a summary

Once active context crosses a threshold, coding agents run **compaction**. Rather than blindly dropping early messages, compaction condenses prior goals, edited files, and open tasks into a smaller starting state for subsequent turns. Claude Code, OpenAI Codex, and Google Antigravity take distinct approaches here.

### Claude Code: disk-backed rule re-injection and earlier trigger overrides

Claude Code offers manual `/compact [focus instructions]` alongside automatic compaction when the window nears its limit. Per official documentation, compaction replaces older conversational turns with a summary, while `CLAUDE.md` and the top index of auto-memory (`MEMORY.md`) are **re-read from disk and re-injected** into context. Repository-level build commands and coding conventions therefore survive compaction intact.

Verbal constraints given only in chat—such as "don't change the public signature of module A in this PR"—and raw tool outputs from earlier turns don't share that guarantee; summarization can generalize or drop them. Claude Code also exposes `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE` so you can trigger auto-compaction **earlier** than the default safety buffer. Pushing compaction past the built-in safety ceiling is capped internally, and both the exact default trigger percentage and server-side summarization prompt remain release-dependent or undisclosed.

### OpenAI Codex: encrypted compaction state via the Responses API

OpenAI Codex supports manual `/compact` and automatic compaction driven by `auto_compact_limit`. Its underlying mechanism differs from plain-text summarization. As described in OpenAI's *"Unrolling the Codex agent loop"* and the Compaction guide, Codex calls the dedicated Responses API endpoint (`/responses/compact`).

That endpoint compresses prior conversation items into an **opaque, encrypted `compaction` item (state blob)** designed to preserve latent context more densely than raw text truncation. Persistent instructions from hierarchical `AGENTS.md` files (merged from repository root to subdirectories, plus global `~/.codex/AGENTS.md`) remain managed and re-injected separately.

### Google Antigravity: checkpoint summaries, read caps, and artifact offloading

Google Antigravity's `/compact` compresses earlier conversation trajectories into a checkpoint summary to shrink subsequent model payloads. According to its documentation, compaction preserves physical workspace files, active rules (`AGENTS.md`, `GEMINI.md`, `.agents/rules/`), skill definitions, and UI scrollback history. (I covered Antigravity's CLI execution paths and external agent integrations separately in [Antigravity CLI with Pi and Orca integrations](/en/posts/antigravity-cli-pi-orca-integrations/).)

Antigravity also reduces context bloat before compaction triggers. Single-call file reads enforce line and byte caps so a massive log file doesn't flood the window in one shot, and long plans or analysis reports live in structured **artifacts** or scratch files instead of inline chat turns.

> **Post-compaction pitfalls**: Right after compaction, agents often fall into a re-exploration loop—re-running `grep` over directories they already inspected—or violate a verbal constraint that didn't make it into the summary. When switching to an unrelated task, a clean reset (such as `/clear`) beats compaction. When you do compact mid-task, write hard constraints into `AGENTS.md`, `CLAUDE.md`, or a plan file first, then pass explicit focus instructions to `/compact`.
{: .prompt-warning }

---

## 3. Prompt caching (KV cache) and prefix stability simulation

Compaction controls context quality, while **prompt caching (KV cache)** controls cost and time-to-first-token (TTFT). During transformer inference, if the leading token sequence of a new request matches a previous request exactly, the inference engine reuses the precomputed Key-Value tensors instead of running full prefill again. Anthropic, OpenAI, and Google Gemini all enforce **exact prefix matching**.

| Dimension (official docs, 2026-12-20) | Anthropic (Claude) | OpenAI (GPT / Responses API) | Google Gemini API |
| :--- | :--- | :--- | :--- |
| **Activation** | Explicit `cache_control` breakpoints (or auto-cache config) | Automatic at 1,024+ tokens (128-token increments) | **Implicit Caching** on by default (Explicit on select models) |
| **Evaluation order** | Fixed `tools → system → messages` | Sequential from request start (Codex uses append-only loop) | Sequential across leading system, tools, and messages |
| **Minimum prefix length** | Model-dependent minimum threshold | `1,024` tokens | Implicit: Gemini 2.5 `2,048` / Gemini 3 & 4 `4,096` tokens |
| **TTL & storage billing** | `ephemeral` TTL `5m` or `1h` (write surcharge applies) | Typically 5–10 min (up to 1h), no separate storage fee | Implicit: no storage fee (Explicit bills TTL storage) |
| **Cache read discount** | Up to 90% off | 50% up to 90–95% off (by model) | Gemini 2.5/3 up to 90% / Gemini 4 up to 95% off |

> Pricing, discount percentages, and minimum token thresholds reflect **provider documentation verified on 2026-12-20** and can change across model generations. Beyond OpenAI's published append-only loop design for Codex, exact internal breakpoint placements inside each coding-agent runtime are partially undisclosed.
{: .prompt-info }

Exact prefix matching follows one unforgiving rule: change a single byte or token at index `0`, and **every token after that diff misses the cache**. In practice, three mistakes break KV caches most often:

1. **Dynamic headers at the top of the prompt**: Injecting a per-second timestamp (`Current time: 14:23:05`) or live `git status` output at the top of the system prompt invalidates the prefix on every turn.
2. **Mutating the leading `tools` array mid-session**: Removing or reordering tools mid-conversation to restrict actions busts the cache. Under Anthropic's `tools → system → messages` evaluation order, changing `tools` wipes out cached `system` and `messages` blocks too. That's why OpenAI Codex enforces an append-only message loop and Anthropic recommends `tool_choice` or deferred tail loading (`defer_loading`) instead of mutating `tools`.
3. **Rewriting earlier turns too often**: Editing or summarizing prior messages on every turn continuously invalidates the prefix. Append-only growth until a single deliberate compaction yields far higher reuse.

```mermaid
flowchart TD
    P["Static Prefix (tools + system + rules)"] --> D{"Prefix Changed?"}
    D -->|"No: Append-Only at Tail"| H["KV Cache Hit (Reuse Prior Turns)"]
    D -->|"Yes: Timestamp or tools Mutated"| M["KV Cache Miss (Recompute All After Diff)"]
    H --> C1["Low Latency & Read Discount"]
    M --> C2["Full Prefill Cost & Latency Spike"]
```

To quantify these patterns without relying on live API receipts, I ran a **deterministic 10-turn simulation in Python (3.10+ standard library)** modeling exact prefix matching. Here is the core lookup logic:

```python
# kv_cache_simulator.py (Python 3.10+ standard library)
from dataclasses import dataclass
from typing import Sequence


@dataclass(frozen=True)
class PromptSegment:
    name: str
    content_hash: str
    tokens: int


class ExactPrefixKVCache:
    """Exact-prefix-match KV cache model (simulation, not live API billing)."""

    def __init__(self, min_cacheable_tokens: int = 1024) -> None:
        self.min_cacheable_tokens = min_cacheable_tokens
        self._cached_sequences: list[tuple[PromptSegment, ...]] = []

    def lookup_and_store(self, segments: Sequence[PromptSegment]) -> int:
        best_match_tokens = 0
        for cached in self._cached_sequences:
            matched = 0
            for cur_seg, prev_seg in zip(segments, cached):
                if cur_seg == prev_seg:
                    matched += cur_seg.tokens
                else:
                    break  # First mismatch invalidates the entire remaining prefix
            best_match_tokens = max(best_match_tokens, matched)

        if best_match_tokens < self.min_cacheable_tokens:
            best_match_tokens = 0

        self._cached_sequences.append(tuple(segments))
        return best_match_tokens
```

The simulation models a 10-turn coding-agent loop. The shared static prefix totals `5,500` tokens (`1,800` core tools + `1,200` for 40 lazy MCP stubs at 30 tokens each + `1,500` system prompt + `1,000` `AGENTS.md`), clearing OpenAI's `1,024`, Gemini 2.5's `2,048`, and Gemini 3/4's `4,096` minimums. Turn 1 adds a `500`-token user prompt; turns 2–10 append `1,000` tokens each. In the lazy baseline, turn 5 appends full schemas for 2 needed MCP tools (`600` tokens) at the tail of the conversation. By contrast, **D-Eager** replaces the `1,200`-token lazy stubs with all 40 full MCP schemas (`12,000` tokens) upfront, raising the static prefix to `16,300` tokens (`+10,800` net per turn vs. A) with no turn-5 `600`-token tail append.

> **Simulation scope**: The table and chart below come from a **deterministic exact-prefix-match simulation (10 turns, `0.1x` cache read cost / 90% discount)**—not live production API billing. They omit OpenAI's 128-token block alignment, server-side TTL evictions, node routing misses, and tokenizer subword boundary shifts. Scenario B models a dynamic header at prompt index `0`; under Anthropic's `tools → system → messages` order, mutating only the top of `system` keeps the leading `tools` block cached while invalidating `system` and everything after it.
{: .prompt-info }

| Scenario (10-turn total, deterministic simulation) | Total input tokens | Cached tokens | Prefix hit rate | Effective input cost (`0.1x` read) | Cost ratio vs A (`0.1x` read) | Cost ratio vs A (`1.25x` write) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| **A. Static prefix + Append-Only + Lazy MCP** (baseline) | 108,600 | 93,000 | **85.64%** | **24,900.0** | **1.00x** | **1.00x** |
| **B. Dynamic timestamp / `git status` at top every turn** | 109,100 | 0 | **0.00%** | **109,100.0** | **4.38x** | **4.74x** |
| **C. Leading `tools` array mutated on Turn 5** (bust & rebuild) | 108,600 | 84,000 | **77.35%** | **33,000.0** | **1.33x** | **1.36x** |
| **D-Eager. 40 Eager MCP tools (12,000 tokens) loaded at Turn 0** | 213,000 | 187,200 | **87.89%** | **44,520.0** | **1.79x** | **1.77x** |

```json
{
  "type": "bar",
  "data": {
    "labels": [
      "A. Static + Lazy (Baseline)",
      "B. Dynamic Top Header",
      "C. Turn-5 tools Mutation",
      "D-Eager. 40 MCP at Turn 0"
    ],
    "datasets": [
      {
        "label": "Effective input cost (0.1x cache read, token units)",
        "data": [24900, 109100, 33000, 44520],
        "backgroundColor": "#7aa2f7"
      },
      {
        "label": "Cumulative input tokens (Attention occupancy)",
        "data": [108600, 109100, 108600, 213000],
        "backgroundColor": "#9ece6a"
      }
    ]
  },
  "options": {
    "responsive": true,
    "plugins": {
      "title": {
        "display": true,
        "text": "10-turn KV cache simulation: effective input cost vs. total input tokens (exact prefix model)"
      }
    },
    "scales": {
      "y": {
        "beginAtZero": true,
        "title": {
          "display": true,
          "text": "Tokens / cost units"
        }
      }
    }
  }
}
```
{: .chart-js }

Three numbers stand out immediately:

- **Scenario B (50 dynamic tokens trigger a 4.38x bill)**: Changing just `50` tokens at index `0` adds only `+500` raw tokens (`+0.46%`) across 10 turns, yet drops cache hits to `0.00%` on every turn. Effective input cost jumps to **`4.38x`** (**`4.74x`** under Anthropic's `1.25x` 5-minute write surcharge model).
- **Scenario C (a single mid-session `tools` edit)**: Total raw input matches Scenario A (`108,600` tokens), but mutating `tools` once on Turn 5 drops that turn's hit rate to `0.00%` and spikes single-turn cost from `2,500` to `10,600` (**`4.24x`**). Even after the cache rebuilds on Turn 6, 10-turn effective cost ends at **`1.33x`** (**`1.36x`** with write surcharge).
- **Scenario D-Eager (the high cache hit rate illusion)**: Loading all 40 MCP schemas (`12,000` tokens) eagerly at Turn 0 inflates the static prefix so much that the cumulative prefix hit rate looks *better* than Lazy—**`87.89%`** versus **`85.64%`**. That percentage is an illusion. Even with a 90% cache read discount, D-Eager costs **`44,520.0` (`1.79x`, or `1.77x` with `1.25x` write)** and consumes **`213,000` cumulative input tokens (`1.96x`)** of model attention budget. Monitoring dashboards must track **absolute effective cost and total token occupancy alongside hit rate (%)**.

---

## 4. Progressive disclosure through skills, lazy MCP, and subagents

Scenario D demonstrates why stuffing everything into a cached static prefix still loses on both cost and attention quality. Modern coding agents solve this with **progressive disclosure**: keep a lightweight index in the stable prefix, and load heavy schemas, procedures, or search results only when a task calls for them.

### Lazy MCP and Tool Search: freeze the head, append at the tail

Connecting four or five MCP servers (GitHub, Jira, Slack, Postgres) quickly exposes 40 to 100 tools. At roughly 300 tokens per JSON Schema, eager loading burns `12,000` to `30,000` tokens on Turn 0 and degrades tool-selection accuracy when tool names overlap.

**Claude Code** addresses this with **Tool Search (deferred tool loading)**. The initial `tools` prefix holds lightweight stubs, and when the agent needs an external tool, `ToolSearch` fetches its full schema and injects it at the **tail of the conversation**. Turn 5 of Scenario A models this exact behavior: appending `600` tokens for two full schemas at the tail kept 100% of Turn 4's `9,000`-token prefix cached (`84.91%` hit rate on Turn 5). **Google Antigravity** similarly supports per-server **Lazy and Eager MCP loading policies** so rarely used servers stay out of the Turn-0 prefix.

### Skills (`SKILL.md`) and subagents: isolating procedures and search noise

Workflow procedures follow the same pattern. Claude Code (`.claude/skills/`), OpenAI Codex (`.agents/skills/`, following the `agentskills.io` convention), and Google Antigravity (`.agents/skills/`) expose only each skill's name and one-line description upfront, loading the full `SKILL.md` body and referenced files on activation. (For the three-tier hierarchy across prompts, tools, and skills, see [Tools, Skills, and Prompts conceptual hierarchy](/en/posts/tools-skills-prompts-conceptual-hierarchy/).)

Progressive loading alone doesn't solve tasks that generate massive intermediate noise—like sweeping an unfamiliar repository or triaging a huge test suite. That's where **subagents (isolated context windows)** come in. Claude Code's built-in `Explore`/`Plan` and custom `.claude/agents/`, along with Antigravity's `agents/<name>.md` subagent delegation, confine tens of thousands of grep hits and file reads to a separate window and return only a condensed summary to the main agent. Both the main attention budget and its KV cache prefix stay intact.

I detailed supervisor-worker and handoff structures in [Multi-agent orchestration patterns and delegation](/en/posts/multi-agent-orchestration-patterns-and-delegation/). When delegation crosses local process boundaries into external services or organizations, protocol boundaries shift—covered in [A2A v1 protocol, stateless MCP, and subagent boundaries](/en/posts/a2a-v1-protocol-stateless-mcp-subagent-boundaries/).

---

## 5. Mapping CoALA's four-layer agent memory to coding agents

Teams adopting coding agents soon ask where each piece of knowledge belongs: `AGENTS.md`, `SKILL.md`, auto-memory, or live search? Princeton's **CoALA (Cognitive Architectures for Language Agents, TMLR 2024)** paper gives a clean mental model with four memory layers. The layer definitions below come from CoALA; mapping them onto the three coding agents is an architectural interpretation.

```mermaid
flowchart TD
    WM["Working Memory (Active Context Window)"] -->|"Compaction / Log"| EM["Episodic Memory (Transcripts, MEMORY.md)"]
    SM["Semantic Memory (Code Search, Docs, Rules)"] -->|"On-Demand Read"| WM
    PM["Procedural Memory (SKILL.md, Scripts, Subagents)"] -->|"Lazy Activation"| WM
    EM -->|"Recall / Re-inject"| WM
```

- **Working memory**: The active context window sent to the model on the current turn—system prompt, recent messages, and tool outputs. This is the layer compaction shrinks.
- **Episodic memory**: Records of past sessions, decisions, and user corrections. Examples include Claude Code's auto-memory (`MEMORY.md`, loading the top 200 lines / 25KB index) and session logs, Antigravity's transcripts and artifacts, and—in backend applications—Spring AI 2.1's append-only `SessionEvent` store paired with `SessionRecallTools`.
- **Semantic memory**: Facts about the repository, domain rules, and API contracts. Rather than dumping everything upfront, agents retrieve semantic memory on demand via `grep`/`glob`, Docs MCP servers, or concise repository briefs (`AGENTS.md`/`CLAUDE.md`).
- **Procedural memory**: Step-by-step workflows, tool orchestration patterns, and deterministic helper scripts. `SKILL.md` bundles, workflow rules, and subagent specs act as explicit procedural memory, alongside implicit knowledge encoded in model weights.

Putting all five axes together across the three coding agents gives the following side-by-side matrix:

| Architecture axis | Claude Code (Anthropic) | OpenAI Codex | Google Antigravity | Verification status (2026-12-20) |
| :--- | :--- | :--- | :--- | :--- |
| **Persistent project rules** | `CLAUDE.md` (hierarchical discovery, re-injected from disk after compact) | `AGENTS.md` (root-to-subdir merge, global `~/.codex/AGENTS.md`) | `AGENTS.md`, `GEMINI.md`, `.agents/rules/*.md` | **Confirmed in official docs** |
| **Context compaction** | `/compact [focus]` + auto-compact (`CLAUDE_AUTOCOMPACT_PCT_OVERRIDE` earlier trigger) | `/compact` + `auto_compact_limit` calling `/responses/compact` encrypted `compaction` item | `/compact` checkpoint summary (keeps physical files, rules, skills, UI scrollback) | **Confirmed in official docs** (server summary prompt undisclosed) |
| **Prompt caching** | `cache_control` (`tools → system → messages`, 5m/1h TTL) | Automatic 1,024+ tokens (128-token increments, append-only loop) | Gemini Implicit Caching default (2,048–4,096+ min) + select Explicit | **API spec confirmed** (some runtime breakpoint placements undisclosed) |
| **Deferred MCP loading** | **Tool Search** (lightweight stubs + `ToolSearch` tail injection) | MCP (`~/.codex/config.toml`) combined with Docs MCP & skills | Per-server **Lazy / Eager** loading policy | **Confirmed in official docs** |
| **Skills & subagents** | `.claude/skills/`, built-in `Explore`/`Plan`, `.claude/agents/` | `.agents/skills/` (`agentskills.io` convention) | `.agents/skills/`, custom `agents/<name>.md` (unified token budget) | **Confirmed in official docs** |
| **Episodic / long-term memory** | Auto Memory (`MEMORY.md` top 200 lines / 25KB index) + session logs | Session history + encrypted compaction state + explicit `AGENTS.md` | Transcripts, structured artifacts (plans, walkthroughs), rule files | **Confirmed in official docs** |

These same boundaries apply when you build an internal agent harness on your own backend stack. Spring AI 2.1's `Session API`, for example, separates append-only `SessionEvent` logs, `WindowCompactionStrategy`, and `SessionRecallTools` along the exact same working-vs-episodic line. For a concrete Kotlin/Java implementation, see [Migrating to Spring AI 2.1 Session API and stateless MCP](/en/posts/spring-ai-2-1-session-api-stateless-mcp-migration/).

---

## 6. Placement guidelines and anti-patterns to avoid

Deciding where a rule, tool, or workflow belongs comes down to three variables: **how often it changes**, **whether every turn needs it**, and **how much intermediate noise it generates**.

| Target surface | Best fit | Context & cache impact | When not to use it |
| :--- | :--- | :--- | :--- |
| **`AGENTS.md` / `CLAUDE.md`** | Universal build/test commands, architectural invariants, security and Git rules | Cached stably in static prefix; survives compaction via disk re-injection | Task-specific tutorials or volatile ticket lists |
| **`SKILL.md` (+ `scripts/`)** | Conditional multi-step workflows (release checks, QA, doc templates) | Only name + one-line description loaded at Turn 0 (progressive disclosure) | Global hard prohibitions that must apply on every turn |
| **Lazy MCP / Tool Search** | External integrations (GitHub, Jira, DBs, browsers) | Prevents Turn-0 schema bloat; tail injection preserves KV cache prefix | Core local read/write tools invoked on nearly every turn |
| **Subagent (isolated context)** | Repo-wide discovery, multi-file reviews, long test-log triage | Keeps noisy search output out of main attention budget and KV cache | Trivial 1–2 file lookups where delegation overhead outweighs savings |
| **Auto Memory / Artifacts** | Cross-session preferences, design plans, verification reports, scratch data | Keeps working memory light; recalled via index or file read on demand | Team-wide standards that must live under Git version control |
| **On-demand search (`grep`/`glob`)** | Symbol definitions, live config values, current file state | Zero Turn-0 token cost; always reflects current disk ground truth | Blindly scanning hundreds of files with no structural guidance |

### Three anti-patterns that silently hurt quality and cost

**1. Dumping 1,000 lines of examples into `CLAUDE.md` or `AGENTS.md`**
Global rule files load on Turn 0 of every session. Filling them with one-off migration notes or verbose examples reproduces Scenario D-Eager: the cache hit rate looks healthy, while every single turn pays extra effective cost and loses attention budget to irrelevant text. Keep root rule files lean—universal invariants only—and move conditional playbooks into `SKILL.md`.

**2. Connecting every MCP server globally in Eager mode**
Each additional eager MCP server inflates the Turn-0 prefix and crowds the tool namespace with overlapping names. Default to Lazy/Deferred loading where supported, and scope servers to the specific workspace that actually needs them.

**3. Treating verbal chat instructions as durable rules**
In long sessions, constraints typed only in chat are prime candidates to be softened or dropped during compaction. Continuing an unrelated task in a compacted thread also leaves distractors from the previous task in context. Write non-negotiable constraints to a file (`AGENTS.md` or a plan artifact), and start a fresh session when switching tasks.

---

## 7. Context hygiene checklist and references

Before tuning a coding-agent workspace or custom agent harness, run through these five checks:

- [ ] **Trim global rules**: Do `AGENTS.md`/`CLAUDE.md` contain only universal build, test, and safety invariants, with conditional procedures moved to `SKILL.md`?
- [ ] **Freeze the prompt prefix**: Are dynamic timestamps, `git status` dumps, and per-turn IDs excluded from the top of the system prompt and appended at the conversation tail instead?
- [ ] **Stabilize the `tools` array**: Does the harness avoid deleting or reordering `tools` mid-session, using Lazy MCP / Tool Search or `tool_choice` instead?
- [ ] **Pair hit rate with absolute cost**: Do your observability dashboards track cumulative input tokens and effective input cost alongside cache hit rate (%)?
- [ ] **Separate compaction from reset**: Do you persist hard constraints to disk before running `/compact [focus]`, and reset to a fresh session when switching tasks?

### References

{% linkpreview "https://www.anthropic.com/engineering/effective-context-engineering-for-ai-agents" %}

{% linkpreview "https://research.trychroma.com/context-rot" %}

{% linkpreview "https://openai.com/index/unrolling-the-codex-agent-loop/" %}

{% linkpreview "https://platform.openai.com/docs/guides/prompt-caching" %}

{% linkpreview "https://ai.google.dev/gemini-api/docs/caching" %}

{% linkpreview "https://arxiv.org/abs/2309.02427" %}
