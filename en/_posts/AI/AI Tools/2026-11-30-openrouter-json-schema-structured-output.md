---
title: "Validating OpenRouter responses with JSON Schema"
description: "Turn Jekyll release notes into structured output with OpenRouter, then validate the JSON in Python and handle truncated responses and missing fields."
date: 2026-11-30 16:00:00 +0900
tags: [ai, llm, structured-output, json-schema]
alt_url: /posts/openrouter-json-schema-structured-output/
---

> Turn the Jekyll 4.4.0 release notes into a JSON object with a version, features, and breaking changes. Request the shape from OpenRouter and validate the returned data in Python before passing it downstream.

> The example uses Python 3.10 or later, OpenAI Python SDK 3.60.0, and jsonschema 4.26.0. [OpenAI Python SDK](https://pypi.org/project/openai/3.60.0/) · [jsonschema package](https://pypi.org/project/jsonschema/4.26.0/)
{: .prompt-info }

## Define what the next program needs

In the [two-model comparison](/en/posts/openrouter-compare-models/), I treated the summary as prose and compared it with the release notes by hand. Suppose a second program needs to show compatibility changes under their own heading. I give it a version string and two lists. `features` holds changes that don’t break existing installations. `breaking_changes` holds changes that can. Both keys remain present when their lists are empty, so the program can treat an empty list as a result and a missing key as an error.

| What will read the response | Format to start with |
| --- | --- |
| A person reading a summary | Free-form text |
| Code that needs a JSON object with flexible keys | `response_format.type: json_object` |
| Code that expects known keys and types | `response_format.type: json_schema` followed by local validation |

JSON mode requests JSON format. A schema also describes the fields and their types. With Chat Completions there are two layers to read. The HTTP response body is JSON, and the model’s output arrives as text in `choices[0].message.content`. The release-summary schema applies to the parsed contents of that string. The other fields in the API response still tell you how generation ended and what route was used. [OpenRouter structured outputs](https://openrouter.ai/docs/guides/features/structured-outputs) · [Chat Completions API](https://openrouter.ai/docs/api/api-reference/chat/create-a-chat-completion)

## Reuse the release notes and pick an endpoint

Keep the same release fixture as the first exercise. This uses a short paraphrase of the official Jekyll entry, with the compatibility change and two other changes close enough to check manually. Install the pinned libraries and create the file in the working directory. It will be read as UTF-8 when the script makes a request. [Jekyll 4.4.0 release](https://github.com/jekyll/jekyll/releases/tag/v4.4.0)

```bash
python3 -m venv .venv
source .venv/bin/activate
python -m pip install 'openai==3.60.0' 'jsonschema==4.26.0'

cat > release-notes.md <<'EOF'
Jekyll 4.4.0

The minimum supported Ruby version moved to 2.7.
Projects can select which lines to highlight in a code block through Liquid.
Jekyll now declares csv, base64, and json as runtime gem dependencies.
EOF
```

I use `openai/gpt-6-luna` again. Its public endpoint catalog shows `structured_outputs` in `supported_parameters` as of November 30, 2026. Check that list if you substitute a model. The `provider.require_parameters` flag restricts routing to endpoints that support the request parameters. Within the requested format, `strict: true` asks the provider to enforce the schema. Provider support for strict enforcement and individual keywords varies, so I keep this schema to ordinary objects, strings, and arrays. [GPT-6 Luna endpoints](https://openrouter.ai/api/v1/models/openai/gpt-6-luna/endpoints) · [Provider parameter requirements](https://openrouter.ai/docs/guides/routing/provider-selection) · [Structured output support](https://openrouter.ai/docs/guides/features/structured-outputs)

## Use the same schema in the request and the app

Save the script as `structured_release_notes.py`. The object schema requires all three fields and rejects any undeclared keys. Each element in either array must be a string. The same Python dictionary goes into the OpenRouter request and the local `Draft202012Validator`. That keeps the contract in one place when an app adds or removes a field. The API key and the client are only used inside `main`, so the parser can be imported for the offline check. [JSON Schema object rules](https://json-schema.org/understanding-json-schema/reference/object) · [jsonschema validation API](https://python-jsonschema.readthedocs.io/en/stable/validate/)

```python
# structured_release_notes.py
import json
import os
from pathlib import Path

from jsonschema import Draft202012Validator, ValidationError

SCHEMA = {
    "type": "object",
    "properties": {
        "version": {"type": "string"},
        "features": {"type": "array", "items": {"type": "string"}},
        "breaking_changes": {"type": "array", "items": {"type": "string"}},
    },
    "required": ["version", "features", "breaking_changes"],
    "additionalProperties": False,
}
VALIDATOR = Draft202012Validator(SCHEMA)


def parse_completion(body):
    if not isinstance(body, dict):
        raise ValueError("Expected an object in the API response body")
    if body.get("error"):
        raise ValueError("Provider error in the completion body")

    choices = body.get("choices")
    if not isinstance(choices, list) or not choices or not isinstance(choices[0], dict):
        raise ValueError("No valid completion choice")

    choice = choices[0]
    if choice.get("error"):
        raise ValueError("Provider error inside the completion choice")

    message = choice.get("message")
    if isinstance(message, dict) and message.get("refusal"):
        raise ValueError("The model refused the request")

    reason = choice.get("finish_reason")
    if reason != "stop":
        raise ValueError(f"Completion ended with finish_reason={reason}")

    content = message.get("content") if isinstance(message, dict) else None
    if not isinstance(content, str) or not content.strip():
        raise ValueError("No text content to parse")

    summary = json.loads(content)
    VALIDATOR.validate(summary)
    return summary


def main():
    from openai import APIError, APIStatusError, OpenAI

    api_key = os.environ.get("OPENROUTER_API_KEY")
    if not api_key:
        raise SystemExit("Set OPENROUTER_API_KEY before sending a request.")

    notes = Path("release-notes.md").read_text(encoding="utf-8")
    with OpenAI(
        base_url="https://openrouter.ai/api/v1",
        api_key=api_key,
        timeout=30.0,
        max_retries=0,
    ) as client:
        try:
            response = client.chat.completions.with_raw_response.create(
                model="openai/gpt-6-luna",
                messages=[
                    {
                        "role": "system",
                        "content": (
                            "Use only facts in the release notes. Copy the version. "
                            "Put changes that can break existing installations in "
                            "breaking_changes and other changes in features. "
                            "Use an empty list when a category has no changes."
                        ),
                    },
                    {"role": "user", "content": notes},
                ],
                response_format={
                    "type": "json_schema",
                    "json_schema": {
                        "name": "release_summary",
                        "strict": True,
                        "schema": SCHEMA,
                    },
                },
                extra_body={"provider": {"require_parameters": True}},
                max_completion_tokens=1024,
            )
            try:
                body = response.http_response.json()
            except ValueError:
                raise ValueError("Invalid JSON in the API response body") from None
            summary = parse_completion(body)
        except APIStatusError as exc:
            raise SystemExit(f"HTTP error {exc.status_code}") from None
        except APIError as exc:
            raise SystemExit(type(exc).__name__) from None
        except json.JSONDecodeError as exc:
            raise SystemExit(
                f"Invalid JSON in model output at line {exc.lineno}, column {exc.colno}"
            ) from None
        except ValidationError as exc:
            raise SystemExit(
                f"Schema validation failed at {exc.json_path}: {exc.validator}"
            ) from None
        except ValueError as exc:
            raise SystemExit(str(exc)) from None

    print(json.dumps(summary, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
```

To make a live request, enter your OpenRouter key at the hidden prompt. The model can use credits. The script prints the JSON object after it passes validation and exits with a nonzero status on failure. [GPT-6 Luna model details](https://openrouter.ai/openai/gpt-6-luna)

```bash
printf 'OpenRouter API key: '
IFS= read -r -s OPENROUTER_API_KEY
printf '\n'
export OPENROUTER_API_KEY
python structured_release_notes.py
```

## Identify which check failed

| What arrives | What to do |
| --- | --- |
| An HTTP error or an error inside the body | Treat it as a request or generation failure. Even HTTP 200 can carry a top-level or choice-level `error`. |
| A refusal, empty content, or `finish_reason=length` | Stop before parsing. A fragment can look like useful JSON while still representing an incomplete result. |
| An API response body that can’t be parsed as JSON | Report a response format error. |
| `stop` with broken JSON syntax in the model output | Report the line and column in the model output. |
| Valid JSON that violates the required keys or types | Report the data path and the schema rule that failed. |

A finish reason of `stop` says how generation ended. The script still checks the response and then runs both parsing and schema validation. For recurring failures, I’d keep the response ID, returned model, finish reason, and schema version in the request log. Those are enough to distinguish a change in the route from a new validation error without logging the whole prompt or output. [OpenRouter error formats](https://openrouter.ai/docs/api_reference/errors-and-debugging) · [Refusals in OpenAI structured outputs](https://developers.openai.com/api/docs/guides/structured-outputs)

## Reproduce the cases locally

This test supplies handwritten completion bodies to the same parser. It needs no key and makes no network request. The successful object checks what the downstream program will receive. The other cases cover a generation that hit its token limit, broken syntax after a reported `stop`, a missing field, an unexpected field, and an array item of the wrong type.

```bash
python - <<'PY'
import json

from jsonschema import ValidationError

from structured_release_notes import parse_completion

valid = {
    "version": "4.4.0",
    "features": [
        "Select the lines to highlight in a code block through Liquid.",
        "Declare csv, base64, and json as runtime gem dependencies.",
    ],
    "breaking_changes": ["Raise the minimum supported Ruby version to 2.7."],
}


def completion(text, reason="stop"):
    return {"choices": [{"finish_reason": reason, "message": {"content": text}}]}


assert parse_completion(completion(json.dumps(valid))) == valid

cases = [
    ("token limit", completion('{"version":', "length"), ValueError),
    ("invalid JSON", completion('{"version":'), json.JSONDecodeError),
    ("missing field", completion('{"version":"4.4.0","features":[]}'), ValidationError),
    ("extra field", completion(json.dumps(dict(valid, confidence=0.9))), ValidationError),
    ("wrong item type", completion(json.dumps(dict(valid, features=[42]))), ValidationError),
]
for name, body, expected in cases:
    try:
        parse_completion(body)
    except expected as exc:
        assert type(exc) is expected, name
        print(f"{name}: {type(exc).__name__}")
    else:
        raise AssertionError(f"Expected failure: {name}")

wrong = {**valid, "version": "4.5.0"}
assert parse_completion(completion(json.dumps(wrong)))["version"] != valid["version"]
print("Schema check passed. Source version check failed.")
PY
```

The final assertion accepts `4.5.0` because it’s a string. The source says `4.4.0`, so the content is wrong even though its shape is valid. The same problem can arise when a compatibility change lands in `features`. Raising the minimum supported Ruby version to 2.7 affects installations running an older version, so it belongs under `breaking_changes` in this exercise.

- Check the returned version against the expected value when the source version is already known.
- Compare compatibility claims with the source, or evaluate the categorization against inputs with expected answers attached.
- When you [add fallback models to the route](/en/posts/openrouter-provider-routing-and-model-fallbacks/), confirm each candidate supports the format and test each with the same schema.

