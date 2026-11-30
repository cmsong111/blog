---
title: "Choosing providers and fallback models in OpenRouter"
description: "Configure provider selection and model fallback in OpenRouter, understand how the policies interact, and verify which model and provider served a request."
date: 2026-11-30 14:00:00 +0900
tags: [ai, llm, architecture, rest-api]
alt_url: /posts/openrouter-provider-routing-and-model-fallbacks/
---

> OpenRouter can send a request to a different provider while keeping the model fixed. It can also try a different model. I use the same release-note prompt for both requests so you can see which part of the route changes.

> The examples use OpenRouter’s Chat Completions API v1, Bash, curl 7.76 or later, and jq. The model and endpoint choices come from the public catalog checked on November 30, 2026.
{: .prompt-info }

## Separate the model from the provider

`google/gemma-4-31b-it` is a model ID. `kt` and `crusoe` identify two providers that can host that model on OpenRouter. Google developed Gemma. The hosting provider runs a deployment and serves the request. The same model can have different prices, quantization, and supported parameters across deployments. When building a provider policy, use the endpoint’s `tag` from the catalog. A display name is useful in a log, but it’s the slug that belongs in the request.

| What you want | What to set | What to inspect |
| --- | --- | --- |
| Prefer particular providers for one model | `model` with `provider.order` | Returned `provider` and `model` |
| Keep requests within an approved set of providers | `provider.only` | The allowlist and the actual provider |
| Try another model when the primary can’t serve the request | Ordered `models` array | The first requested model and the returned `model` |

`provider.order` gives OpenRouter a priority list. By default, `allow_fallbacks` is `true`, so OpenRouter can still try eligible providers outside that list. `provider.only` restricts the eligible set. With `only` and multiple eligible providers, OpenRouter applies its default routing within the set. Combine the two fields when you need both a preference and a boundary. [OpenRouter provider routing](https://openrouter.ai/docs/guides/routing/provider-selection)

## Check the catalog and prepare the request

Start with the public endpoint list. Its output pairs routing tags with provider display names. The available hosts can change. If KT or Crusoe disappears, pick two current tags for the same model and update both arrays in the first request.

```bash
curl --silent --show-error --fail-with-body \
  'https://openrouter.ai/api/v1/models/google/gemma-4-31b-it/endpoints' |
  jq -r '.data.endpoints[] | [.tag, .provider_name] | @tsv'
```

I’m using the same short paraphrase of the Jekyll 4.4.0 release notes as in the [model comparison exercise](/en/posts/openrouter-compare-models/). Keeping the prompt and output-token cap fixed makes the routing settings easier to compare. Run the setup in Bash and keep that shell open for both requests. The key prompt hides the value as you enter it. Model calls can use credits. [Jekyll 4.4.0 release](https://github.com/jekyll/jekyll/releases/tag/v4.4.0) · [OpenRouter usage and costs](https://openrouter.ai/docs/cookbook/administration/usage-accounting)

```bash
read -r -s -p 'OpenRouter API key: ' OPENROUTER_API_KEY
printf '\n'
set -o pipefail

release_notes='Jekyll 4.4.0

The minimum supported Ruby version moved to 2.7.
Projects can select which lines to highlight in a code block through Liquid.
Jekyll now declares csv, base64, and json as runtime gem dependencies.
'

openrouter_chat() {
  curl --silent --show-error --fail-with-body --max-time 60 \
    'https://openrouter.ai/api/v1/chat/completions' \
    -H "Authorization: Bearer ${OPENROUTER_API_KEY:?OpenRouter API key required}" \
    -H 'Content-Type: application/json' --data-binary @-
}

route_result() {
  jq '{
    id, model, provider,
    finish_reason: .choices[0].finish_reason,
    cost: .usage.cost,
    summary: .choices[0].message.content,
    error: (.error // .choices[0].error)
  }'
}
```

`--fail-with-body` keeps error details available to jq while curl reports a failed HTTP request. `pipefail` carries that failure through the pipeline. The filter also keeps the completion’s finish reason. That field can explain why a response is incomplete even when the HTTP request succeeds.

## Prefer one provider for a fixed model

This request asks OpenRouter to use a Gemma deployment at KT first and to try Crusoe next if KT can’t serve it. The matching `only` list keeps both candidates within that approved set. A base provider slug can match multiple endpoint variants. If you need a particular variant, copy the exact tag from the endpoint catalog.

```bash
jq -n --arg notes "$release_notes" '{
  model: "google/gemma-4-31b-it",
  provider: {order: ["kt", "crusoe"], only: ["kt", "crusoe"]},
  messages: [{
    role: "user",
    content: ("Summarize these release notes in two bullets:\n\n" + $notes)
  }],
  max_completion_tokens: 512
}' | openrouter_chat | route_result
```

On success, expect Gemma in `model`. If `provider` says Crusoe, Crusoe served the request. That leaves open whether KT attempted inference or was excluded before dispatch. If the completion omits `provider`, enter its `id` below to look up `data.provider_name`. [Generation metadata API](https://openrouter.ai/docs/api/api-reference/generations/get-generation)

```bash
read -r -p 'Generation ID from the response: ' generation_id
curl --silent --show-error --fail-with-body --get \
  'https://openrouter.ai/api/v1/generation' \
  -H "Authorization: Bearer ${OPENROUTER_API_KEY:?OpenRouter API key required}" \
  --data-urlencode "id=${generation_id:?Generation ID required}" |
  jq '.data | {model, provider_name}'
```

To inspect one provider in isolation, narrow `only` to a single slug. With `allow_fallbacks: false` and no `order`, OpenRouter keeps the top-ranked endpoint. If you supply `order`, it can still try several providers from that list, and private endpoints you can access can remain eligible. For an approved-provider requirement, check the request’s `only` filter and the account’s provider settings. [OpenRouter provider routing](https://openrouter.ai/docs/guides/routing/provider-selection)

## Give the request a backup model

For the second request, leave the provider policy at its default and send `models` in priority order. The first entry is the primary model. The second entry is the backup. Under the default routing policy, OpenRouter considers the backup when the primary model’s eligible providers can’t handle the request. If you later add a provider allowlist here, check that the backup has an endpoint in that list too.

```bash
jq -n --arg notes "$release_notes" '{
  models: ["google/gemma-4-31b-it", "google/gemini-3.1-flash-lite"],
  messages: [{
    role: "user",
    content: ("Summarize these release notes in two bullets:\n\n" + $notes)
  }],
  max_completion_tokens: 512
}' | openrouter_chat | route_result
```

A healthy route may return Gemma. That confirms the API accepted the request. It takes a response naming Gemini to observe an actual model fallback in this example. The price depends on the route that served the request, so read `usage.cost` alongside the winning model. OpenRouter responds to routing and upstream errors. A successful response with a poor summary needs a separate quality check. [OpenRouter model fallback](https://openrouter.ai/docs/guides/routing/model-fallbacks)

You can check the response-reading code without waiting for an outage. This local fixture supplies the backup model ID and prints `true` if the filter passes it through. It tests metadata extraction and makes no API call.

```bash
printf '%s\n' '{"id":"local-fixture","model":"google/gemini-3.1-flash-lite"}' |
  route_result |
  jq -e '.model == "google/gemini-3.1-flash-lite" and .error == null'
```

## Log the route that actually served the request

For each completion, keep the requested models, response `model`, generation ID, actual provider, and cost together. Count provider changes and model changes separately in your metrics. A jump in the fallback rate can change spend even when the number of requests stays steady. Read `finish_reason` when checking why a summary ended early.

- If data handling restricts which providers you can use, start with `provider.only` and the account policy.
- If the app needs tool calls or structured output, check those features in the backup models’ endpoint metadata. Consider `require_parameters: true` and validate the returned data in the app.
- For an evaluation that needs one specific model, pin it and omit the fallback array. For a service that uses fallbacks, run the same evaluation inputs against each backup before putting it into the route.

{% linkpreview "https://openrouter.ai/docs/guides/routing/provider-selection" %}
