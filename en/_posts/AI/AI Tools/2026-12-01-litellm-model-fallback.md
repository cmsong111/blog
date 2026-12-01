---
title: "Tracing retries and model fallback in LiteLLM"
description: "Trace a LiteLLM fallback from a failing mock upstream to its backup using the proxy response and the upstream call order."
date: 2026-12-01 03:10:00 +0900
tags: [ai, llm, architecture, rest-api]
alt_url: /posts/litellm-model-fallback/
---

> I sent summary requests through a running LiteLLM Proxy. A local fixture returned HTTP 503 on the primary route and a fixed HTTP 200 completion on the backup. I changed the retry setting and compared the call order with the final response headers.

> I ran LiteLLM Proxy `v1.111.1` under Docker Compose and sent real HTTP requests to it. A local fixture supplied both upstream responses: the primary's failure and the backup's completion. [LiteLLM release](https://github.com/BerriAI/litellm/releases/tag/v1.111.1)
{: .prompt-info }

## Decide when a retry should become a fallback

The app requests `release-summary` in both runs. A retry gives the primary route another chance after a failure. A fallback sends the request to a different model group when the primary can't serve it. LiteLLM can also choose among several deployments of one model group. Here I gave each route a different group name so the change would be visible in the response. [LiteLLM fallbacks](https://docs.litellm.ai/docs/proxy/reliability) · [Routing strategies](https://docs.litellm.ai/docs/routing)

| What the app needs | Setting to inspect |
| --- | --- |
| Send another attempt to the primary after an eligible failure | `num_retries` and the error and timeout policies |
| Move to a different model group after the primary fails | `fallbacks` and its ordered list of alternatives |
| Choose a deployment within the same group | `routing_strategy` and the deployments in that model group |

In the [OpenRouter routing exercise](/en/posts/openrouter-provider-routing-and-model-fallbacks/), I looked up provider tags in the public catalog and read the final route from mock completions. When LiteLLM sits in front of another gateway, each layer can add attempts. A single local fixture made it possible to count the calls LiteLLM sent in this experiment.

## Make the primary route return a controlled 503

I ran an OpenAI-compatible fixture as the `fixture` service in Docker Compose. It always returns HTTP 503 on `POST /primary/v1/chat/completions` and returns HTTP 200 with a fixed completion on `POST /backup/v1/chat/completions`. Both paths use the same public Jekyll 4.4.0 excerpt. The LiteLLM port was bound to the host loopback on `18476`. [LiteLLM Docker quickstart](https://docs.litellm.ai/docs/proxy/docker_quick_start)

This is the model and routing section of the proxy configuration. The fixture uses a disposable `FIXTURE_API_KEY` environment value, and LiteLLM has its own administrator key. I restarted the proxy for each run and changed `num_retries` from `1` to `0`. I disabled cooldowns for the lab so a previous failure would have less influence on a later attempt.

```yaml
model_list:
  - model_name: release-summary
    litellm_params:
      model: openai/fixture-primary
      api_base: http://fixture:8080/primary/v1
      api_key: os.environ/FIXTURE_API_KEY
    model_info:
      id: fixture-primary
  - model_name: release-summary-backup
    litellm_params:
      model: openai/fixture-backup
      api_base: http://fixture:8080/backup/v1
      api_key: os.environ/FIXTURE_API_KEY
    model_info:
      id: fixture-backup

router_settings:
  num_retries: 1
  max_fallbacks: 1
  disable_cooldowns: true
  fallbacks:
    - release-summary: [release-summary-backup]
```

## Send one request with the original model alias

Set `LITELLM_MASTER_KEY` in Bash and save the public release-note excerpt as `release-notes.md`. This sample sends one POST, then saves the headers and response body for inspection. In the isolated lab I used the administrator key. For app traffic, use a [virtual key with model access](/en/posts/litellm-virtual-keys-model-access/) scoped to the model groups the app needs.

```bash
jq -n --rawfile notes release-notes.md '{
  model: "release-summary",
  messages: [{role: "user", content: ("Summarize these release notes: " + $notes)}],
  stream: false
}' |
  curl --silent --show-error --max-time 30 --dump-header response.headers \
    'http://127.0.0.1:18476/v1/chat/completions' \
    -H 'Content-Type: application/json' \
    -H "Authorization: Bearer ${LITELLM_MASTER_KEY:?}" --data-binary @- > response.json
```

I extracted the status, deployment and model group, and the retry and fallback headers from that response. The body shows the completion that the app got. [LiteLLM response headers](https://docs.litellm.ai/docs/proxy/response_headers)

```bash
awk 'tolower($0) ~ /^http\/|^x-litellm-(attempted-retries|attempted-fallbacks|model-id|model-group|version):/ {
  sub(/\r$/, ""); print
}' response.headers
jq -r '"body.model: \(.model)", "body.content: \(.choices[0].message.content)"' response.json
```

## Compare the final response with the upstream call order

| Setting | Calls in the mock upstream log | Final response |
| --- | --- | --- |
| `num_retries: 1` | Primary 503 → primary 503 → backup 200 | HTTP 200 from `release-summary-backup` |
| `num_retries: 0` | Primary 503 → backup 200 | HTTP 200 from `release-summary-backup` |

The response's `x-litellm-model-id` was `fixture-backup` and `x-litellm-attempted-fallbacks` was `1` in both runs. I also saw `x-litellm-attempted-retries: 0` in both final responses. The fixture log still showed two primary calls in the first run and one in the second. In this test, the final header had less information about the primary's call count than the log of each upstream request. I use the final model group to identify the route that served the reply and the upstream events to count its attempts.

![LiteLLM test output showing two primary 503 responses with one retry configured and one primary 503 with retries disabled, followed by backup success in both cases](/assets/images/2026-12-01/litellm-model-fallback.webp)
_Figure 1. This excerpt from the run output pairs the mock upstream call order with the final LiteLLM response headers for each retry setting._

## Keep enough detail to explain a model change

A successful fallback can keep the app working and still change the provider's response shape or latency. Save the requested alias and the actual model group and deployment so you can trace that change back to a route. If the primary is expected to use tools or produce a schema, exercise those features with the fallback model and the same input. This local fixture established the order under two known settings, which gives me a baseline to compare with an upstream's own records.

- Keep the requested alias, final model group, and deployment ID together.
- Use records from the upstream attempts when you need a total call count.
- Account for retries and timeouts at each layer if one gateway calls another.
