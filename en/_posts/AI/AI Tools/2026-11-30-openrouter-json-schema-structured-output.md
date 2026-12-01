---
title: "Validating OpenRouter structured output with JSON Schema"
description: "Request JSON Schema output from OpenRouter and use Python to distinguish a truncated completion, malformed JSON, and missing required fields."
date: 2026-11-30 16:00:00 +0900
tags: [ai, llm, structured-output, json-schema]
alt_url: /posts/openrouter-json-schema-structured-output/
---

> A Chat Completions request can carry a JSON Schema. Before storing the result, check how generation ended and whether the returned JSON contains the fields the application needs. I use the Jekyll 4.4.0 release notes to show which check catches each failure.

> I ran the snippets with Python 3.14.7, OpenAI Python SDK 3.60.0, and jsonschema 4.26.0 against mock HTTP responses. On December 1, 2026, I fetched the public endpoint catalog to check which parameters GPT-6 Luna supports. [OpenAI Python SDK](https://pypi.org/project/openai/3.60.0/) · [jsonschema package](https://pypi.org/project/jsonschema/4.26.0/)
{: .prompt-info }

## Define the format the next program will read

In my [OpenRouter release-note walkthrough](/en/posts/openrouter-compare-models/), I read the summaries as prose. If another program needs to show compatibility changes under a separate heading, I want a stable shape. The example uses a version string and two string arrays named `features` and `breaking_changes`. A release can have an empty list. Keeping the key present gives the application a way to distinguish that result from a missing field. [Jekyll 4.4.0 release](https://github.com/jekyll/jekyll/releases/tag/v4.4.0)

| Result you need | Request format |
| --- | --- |
| A summary for a person | Free-form text |
| A JSON object with flexible keys | `response_format.type: json_object` |
| Fixed keys and types | `response_format.type: json_schema` and application validation |

There are two JSON layers on this request path. The outer Chat Completions HTTP body is a JSON object. The model's generated text is inside `choices[0].message.content`. Parse that string before applying the schema. This division also gives an error handler enough context to tell a malformed API body from broken JSON in the generated text. [OpenRouter structured outputs](https://openrouter.ai/docs/guides/features/structured-outputs) · [Chat Completions API](https://openrouter.ai/docs/api/api-reference/chat/create-a-chat-completion)

## Check which endpoints advertise structured output

The public GPT-6 Luna endpoint response listed `response_format` and `structured_outputs` in `supported_parameters` for the endpoint tagged `openai`. I use those fields to identify a candidate that advertises the feature. An authenticated completion response identifies the route and result for an actual request. In the request below, `provider.require_parameters: true` narrows routing to providers that support the request parameters. [GPT-6 Luna endpoint response](https://openrouter.ai/api/v1/models/openai/gpt-6-luna/endpoints) · [Provider routing](https://openrouter.ai/docs/guides/routing/provider-selection)

## Reuse the same schema in the request and validator

Set up an OpenAI Python SDK client with `base_url` set to `https://openrouter.ai/api/v1` and read the key from the environment. I disabled retries for the tests. Prepare `messages` with the Jekyll excerpt and an instruction to preserve the version and put compatibility-breaking changes under `breaking_changes`. The first block uses that client and message list. A live completion with this model can use credits. [OpenRouter quickstart](https://openrouter.ai/docs/quickstart) · [GPT-6 Luna model details](https://openrouter.ai/openai/gpt-6-luna)

```python
from jsonschema import Draft202012Validator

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
validator = Draft202012Validator(SCHEMA)

response = client.chat.completions.with_raw_response.create(
    model="openai/gpt-6-luna",
    messages=messages,
    response_format={
        "type": "json_schema",
        "json_schema": {"name": "release_summary", "strict": True, "schema": SCHEMA},
    },
    extra_body={"provider": {"require_parameters": True}},
    max_completion_tokens=1024,
)
```

I request strict application of the schema with `strict: true`. All three properties are required, and `additionalProperties: false` rejects extra keys. The local `Draft202012Validator` gets the same schema object. A change to the app's expected fields can then be made in one place. Provider support for individual keywords can vary, so check the endpoint before extending the schema. [JSON Schema object rules](https://json-schema.org/understanding-json-schema/reference/object) · [jsonschema validation API](https://python-jsonschema.readthedocs.io/en/stable/validate/)

## Read the finish reason before parsing text

Check for errors on the response envelope and its first choice. Then read the finish reason and look for a refusal or missing text. The Python SDK raises `APIStatusError` for HTTP error statuses. This fragment handles the body of a successful HTTP response, including a provider error that may still appear inside it. [OpenRouter error handling](https://openrouter.ai/docs/api_reference/errors-and-debugging)

```python
import json

def parse_completion(body):
    if not isinstance(body, dict) or body.get("error"):
        raise ValueError("Invalid or failed completion response")

    choices = body.get("choices")
    if not isinstance(choices, list) or not choices or not isinstance(choices[0], dict):
        raise ValueError("No valid completion choice")
    choice = choices[0]
    if choice.get("error"):
        raise ValueError("Provider error in completion choice")

    reason = choice.get("finish_reason")
    if reason != "stop":
        raise ValueError(f"Completion finished with {reason}")
    message = choice.get("message")
    if not isinstance(message, dict) or message.get("refusal"):
        raise ValueError("Missing message or model refusal")

    content = message.get("content")
    if not isinstance(content, str) or not content.strip():
        raise ValueError("No text content to parse")
    summary = json.loads(content)
    validator.validate(summary)
    return summary

summary = parse_completion(response.http_response.json())
```

## Compare the failures on a fixed response set

I built the GPT-6 Luna completion request with the OpenAI SDK and tested it against local mock HTTP responses. The requests contained the schema and the provider parameter requirement. I then changed the returned body to check where a failure was caught.

| Mock response | Observed result |
| --- | --- |
| `stop` with all three expected fields | Returns the parsed object |
| JSON looks complete but the finish reason is `length` | Raises `ValueError` before parsing |
| `stop` with malformed generated JSON | Raises `JSONDecodeError` |
| Missing `breaking_changes` or a number in `features` | Raises `ValidationError` |
| Correct shape with version `4.5.0` | Returns the object. A source check must catch the version mismatch. |

A string field describes a type. Check separately that the value matches the release in the input. Here the source version is `4.4.0`, and the raised minimum Ruby version can break an existing deployment. When logging a parsing failure, keep the stage with the exception type. Both decoding the outer HTTP body and parsing the generated string can raise `JSONDecodeError`. The stage tells you which input to inspect. If you [configure fallback models](/en/posts/openrouter-provider-routing-and-model-fallbacks/), check structured-output support for each candidate and apply the same validation to every response.

- Keep HTTP errors, errors inside a completion, and output parsing errors separate.
- Check the output cap and request conditions when you see `finish_reason=length`.
- Verify the version and claims against the source after the shape passes validation.

