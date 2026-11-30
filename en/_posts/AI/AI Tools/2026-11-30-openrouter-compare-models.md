---
title: "Comparing GPT and Gemini on release notes with OpenRouter"
description: "Send the same public release notes to two models with OpenRouter’s OpenAI-compatible API, then inspect the responses and compare token usage."
date: 2026-11-30 12:00:00 +0900
tags: [ai, llm, rest-api, prompt-engineering]
alt_url: /posts/openrouter-compare-models/
---

> Send one public release note to two models through OpenRouter. Keep the input and instructions fixed, then compare what each summary preserves alongside its finish reason, token usage, and cost.

> The example uses Python 3.10 or later and OpenAI Python SDK 3.60.0. The model IDs come from the OpenRouter catalog as of November 30, 2026. [SDK package](https://pypi.org/project/openai/3.60.0/)
{: .prompt-info }

## One request path for both models

When I compare models for a small task like release-note summarization, I start with a source I can check by hand. A polished summary can still drop a compatibility requirement. The change that matters for this exercise is the model ID, so both runs use the same client, messages, and completion limit.

The OpenAI Python SDK serializes the request and posts it to OpenRouter at `/api/v1/chat/completions`. OpenRouter picks an eligible inference endpoint for that model and returns a chat completion. This lets me keep the same client code for both requests. The catalog and endpoint specifications still matter when an application needs a particular capability, such as tool calls or schema-constrained output. [OpenRouter quickstart](https://openrouter.ai/docs/quickstart) · [List models](https://openrouter.ai/docs/api/api-reference/models/get-models)

| Situation | Where I would start |
| --- | --- |
| Compare several models on a short text task | Send each model the same input through OpenRouter and save the individual results. |
| Depend on a provider-specific feature or error contract | Use the provider's SDK and manage those behaviors explicitly. |
| Work with inputs that have outbound-transfer restrictions | Check which inference environments and data paths the project permits before sending content. |

## Prepare an API key and a fixed input

Create an OpenRouter API key for the exercise. The dashboard lets you set a spending limit for the key. Both example models are paid, so check their catalog entries for current pricing and availability. In Bash or Zsh, read the key without echoing it to the terminal, then export it to the script's environment. The two model values are catalog IDs, including the prefix before the slash. [Create an API key](https://learn.openrouter.ai/courses/first-request/create-an-api-key) · [GPT-6 Luna](https://openrouter.ai/openai/gpt-6-luna) · [Gemini 3.1 Flash Lite](https://openrouter.ai/google/gemini-3.1-flash-lite)

```bash
python3 -m venv .venv
source .venv/bin/activate
python -m pip install 'openai==3.60.0'

printf 'OpenRouter API key: '
IFS= read -r -s OPENROUTER_API_KEY
printf '\n'
export OPENROUTER_API_KEY
export MODEL_A='openai/gpt-6-luna'
export MODEL_B='google/gemini-3.1-flash-lite'
```

I picked three changes from the Jekyll 4.4.0 release and rewrote them as a small input file. Keeping that input local means both models read the same text. It also gives the exercise a known reference to check against. Each summary should preserve the minimum Ruby version, the Liquid change to highlighting, and the three runtime dependencies. That makes a more useful first check than deciding which response sounds better. [Jekyll 4.4.0 release notes](https://github.com/jekyll/jekyll/releases/tag/v4.4.0)

```bash
cat > release-notes.md <<'EOF'
Jekyll 4.4.0

The minimum supported Ruby version moved to 2.7.
Projects can select which lines to highlight in a code block through Liquid.
Jekyll now declares csv, base64, and json as runtime gem dependencies.
EOF
```

## Make two calls with Python

Save the script as `compare_models.py` in the same directory. It sets a timeout option and disables the Python SDK's automatic retry policy to keep each recorded attempt easy to follow. Both calls have the same messages and completion-token limit. The script reads the JSON body through `with_raw_response` so standard fields and OpenRouter-specific usage data such as `usage.cost` are visible together. [SDK retries and raw responses](https://pypi.org/project/openai/3.60.0/) · [Chat Completions reference](https://openrouter.ai/docs/api/api-reference/chat/create-a-chat-completion)

```python
# compare_models.py
import json
import os
from pathlib import Path
from time import perf_counter

from openai import APIError, APIStatusError, OpenAI

api_key = os.environ.get("OPENROUTER_API_KEY")
models = [os.environ.get("MODEL_A"), os.environ.get("MODEL_B")]
if not api_key or not all(models) or models[0] == models[1]:
    raise SystemExit("Set OPENROUTER_API_KEY and two different model IDs in MODEL_A and MODEL_B.")

notes = Path("release-notes.md").read_text(encoding="utf-8")
messages = [
    {
        "role": "system",
        "content": "Summarize the release notes in three English bullets. Use only facts from the input.",
    },
    {"role": "user", "content": notes},
]
client = OpenAI(
    base_url="https://openrouter.ai/api/v1",
    api_key=api_key,
    max_retries=0,
    timeout=30.0,
)

failed = False
for model in models:
    started = perf_counter()
    row = {"requested_model": model}
    try:
        response = client.chat.completions.with_raw_response.create(
            model=model, messages=messages, max_completion_tokens=1024,
        )
        payload = response.http_response.json()
        if not isinstance(payload, dict):
            raise ValueError("Expected a JSON object")
    except APIStatusError as exc:
        row.update(
            status="error",
            http_status=exc.status_code,
            retry_after=exc.response.headers.get("Retry-After"),
        )
    except (APIError, ValueError) as exc:
        row.update(status="error", error_type=type(exc).__name__)
    else:
        choice = (payload.get("choices") or [{}])[0]
        message = choice.get("message") or {}
        finish_reason = choice.get("finish_reason")
        summary = message.get("content")
        error = payload.get("error") or choice.get("error")
        complete = (
            finish_reason == "stop"
            and isinstance(summary, str)
            and bool(summary.strip())
            and not message.get("refusal")
        )
        status = "ok" if complete else "incomplete"
        if error or finish_reason == "error":
            status = "error"
        row.update(
            status=status,
            http_status=response.status_code,
            response_model=payload.get("model"),
            generation_id=payload.get("id"),
            finish_reason=finish_reason,
            usage=payload.get("usage"),
            summary=summary,
        )
        if isinstance(error, dict):
            row["error_code"] = error.get("code")

    row["elapsed_seconds"] = round(perf_counter() - started, 3)
    print(json.dumps(row, ensure_ascii=False))
    failed = failed or row["status"] != "ok"

raise SystemExit(1 if failed else 0)
```

## Read the two response records

The script writes JSON Lines, one object per requested model. It returns exit code `0` when both runs complete with text. It returns `1` if either run fails or produces an incomplete summary, while retaining the other model's row. Run both commands in order to save and then pretty-print the records.

```bash
python compare_models.py > results.jsonl
python -m json.tool --json-lines results.jsonl
```

| Fields | What they tell me |
| --- | --- |
| `requested_model`, `response_model` | Which model I asked for and which one the response reports. `generation_id` lets me match the call against OpenRouter's records. |
| `status`, `finish_reason`, `summary` | Whether the response completed and what it actually says. `length` marks output that reached a token limit. |
| `usage.prompt_tokens`, `usage.completion_tokens` | The input and output token counts. Different tokenizers can assign different counts to the same text. |
| `usage.cost`, `elapsed_seconds` | The reported cost in credits and elapsed time measured by the script, including the network round trip. |

OpenRouter includes usage automatically in successful Chat Completions responses. Treat an absent `usage` value as missing data and leave any cost comparison blank for that call. Read the two summaries against the input before ranking them. For example, Ruby 2.7 is the **minimum supported version** in the note. A summary that says every installation must run exactly Ruby 2.7 changes the meaning. I also check that a generic line about dependencies still names `csv`, `base64`, and `json` if that detail matters to the reader. [OpenRouter usage accounting](https://openrouter.ai/docs/cookbook/administration/usage-accounting)

Elapsed time is the measurement for this particular request. Connection setup, provider load, and the order of the calls can all change it. If latency becomes a decision criterion, I would repeat the calls, vary the order, and record the test conditions before drawing a comparison.

## Diagnose errors before comparing quality

Start with the HTTP status when the client records one. A `401` points to the key. For a `402`, check the account's credit balance. If the response includes `Retry-After`, wait for the specified interval before retrying. A `200` can still carry an error at the top level or inside a choice. The script records both as `status=error`. An empty summary or a token-limited result deserves its own row, even when the HTTP response was successful. [OpenRouter error handling](https://openrouter.ai/docs/api_reference/errors-and-debugging)

- Keep the source fixture, prompt, and completion-token limit the same for both calls.
- Check each summary for missing changes and facts absent from the source.
- Save the model IDs, finish reasons, token counts, and costs with the outputs. Use more inputs and repeated runs before generalizing any differences.

OpenRouter can also select another inference provider for the same model or try a different model after a failure. Those two decisions have their own request options and diagnostics. [Provider routing and model fallback in OpenRouter](/en/posts/openrouter-provider-routing-and-model-fallbacks/)
