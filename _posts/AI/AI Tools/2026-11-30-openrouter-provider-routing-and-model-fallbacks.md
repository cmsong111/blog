---
title: "OpenRouter에서 추론 제공업체를 고르고 대체 모델을 지정하기"
description: "OpenRouter에서 같은 모델의 추론 제공업체를 선택하는 설정과 대체 모델로 넘어가는 폴백 설정을 나누어 구성하고, 실제 응답 모델과 제공업체를 확인합니다."
date: 2026-11-30 14:00:00 +0900
tags: [ai, llm, architecture, rest-api]
alt_url: /en/posts/openrouter-provider-routing-and-model-fallbacks/
---

> OpenRouter에서 모델을 고른 뒤에는 그 모델을 실행할 제공업체를 정할 수 있습니다. Jekyll 릴리스 노트를 같은 모델의 여러 제공업체로 보내는 요청과, 필요할 때 다른 모델로 넘어가는 요청을 만들어 각각 어디로 갔는지 확인합니다.

> 실습은 OpenRouter Chat Completions API v1과 Bash, curl 7.76 이상, jq를 사용합니다. 모델과 엔드포인트는 2026년 11월 30일 공개 목록을 기준으로 골랐습니다.
{: .prompt-info }

## 모델과 제공업체를 구분하기

`google/gemma-4-31b-it`는 모델 ID입니다. `kt`와 `crusoe`는 OpenRouter에서 그 모델을 실행하는 제공업체의 슬러그입니다. 모델을 개발한 조직과 요청을 받아 추론하는 업체가 꼭 일치하지는 않습니다. 같은 모델이라도 제공업체의 요율과 양자화, 지원 파라미터는 달라질 수 있습니다. 제공업체의 표시 이름을 보고 요청 값을 추측하기보다 모델의 엔드포인트 목록에서 `tag`를 확인합니다.

| 원하는 동작 | 설정 | 확인할 값 |
| --- | --- | --- |
| 모델을 고정하고 제공업체를 우선순위대로 선택 | `model`과 `provider.order` | `provider`와 `model` |
| 정해진 제공업체 범위 내에서만 요청 처리 | `provider.only` | 허용 목록과 실제 제공업체 |
| 기본 모델로 처리할 수 없을 때 다른 모델로 전환 | 우선순위대로 나열한 `models` | 배열의 첫 모델과 실제 응답 `model` |

`provider.order`는 라우팅 순서를 지정합니다. 기본값인 `allow_fallbacks: true`에서는 순서에 적은 제공업체가 요청을 처리하지 못하면 목록 밖의 적격 제공업체도 시도할 수 있습니다. `provider.only`는 후보 범위를 거르는 허용 목록입니다. `only`만 설정하고 후보가 둘 이상 남으면 기본 라우팅이 그중 하나를 선택합니다. `order`와 `only`를 함께 설정하면 순서와 허용 범위를 모두 지정할 수 있습니다. [OpenRouter 제공업체 라우팅](https://openrouter.ai/docs/guides/routing/provider-selection)

## 엔드포인트를 조회하고 요청 준비하기

먼저 공개 엔드포인트 목록을 조회합니다. 출력에는 요청에 쓸 수 있는 태그와 사람이 읽기 쉬운 업체명이 함께 표시됩니다. 목록은 바뀔 수 있으니 `kt`와 `crusoe` 중 하나가 사라졌다면 같은 모델의 현재 태그 두 개를 골라 다음 예제를 조정합니다.

```bash
curl --silent --show-error --fail-with-body \
  'https://openrouter.ai/api/v1/models/google/gemma-4-31b-it/endpoints' |
  jq -r '.data.endpoints[] | [.tag, .provider_name] | @tsv'
```

[두 모델을 비교한 실습](/posts/openrouter-compare-models/)에서 사용한 공개 릴리스 노트의 발췌 요약을 그대로 넣습니다. 이 글에서는 입력과 출력 토큰 상한을 유지하고, 요청에 넣는 라우팅 설정만 바꿉니다. 아래 블록을 Bash에서 실행한 다음 같은 세션에서 두 요청을 실행합니다. API 키는 입력할 때 화면에 표시되지 않습니다. 앞의 목록 조회와 달리 모델 호출에는 크레딧이 사용될 수 있습니다. [Jekyll 4.4.0 릴리스](https://github.com/jekyll/jekyll/releases/tag/v4.4.0) · [OpenRouter 요금 및 사용량](https://openrouter.ai/docs/cookbook/administration/usage-accounting)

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

## 같은 모델의 제공업체 우선순위 지정하기

먼저 `model`에 Gemma ID 하나를 넣습니다. 아래 설정에서는 KT를 우선하고 Crusoe를 다음 후보로 둡니다. `only`에도 두 슬러그를 넣어서 다른 제공업체로 요청이 나가는 것을 막습니다. 각 제공업체의 안에서 어떤 엔드포인트까지 사용할지 제어해야 한다면 기본 슬러그 대신 카탈로그에서 복사한 세부 태그를 사용합니다.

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

성공 응답에서는 `model`에 Gemma가 표시됩니다. `provider`에 Crusoe가 나오면 이 요청을 Crusoe가 처리했다는 뜻입니다. 앞선 후보의 상태는 이 값만으로 구분하기 어렵습니다. 제공업체가 응답에서 빠졌다면 아래 명령에서 응답의 `id`를 입력해 `data.provider_name`을 조회합니다. [생성 요청 메타데이터 API](https://openrouter.ai/docs/api/api-reference/generations/get-generation)

```bash
read -r -p 'Generation ID from the response: ' generation_id
curl --silent --show-error --fail-with-body --get \
  'https://openrouter.ai/api/v1/generation' \
  -H "Authorization: Bearer ${OPENROUTER_API_KEY:?OpenRouter API key required}" \
  --data-urlencode "id=${generation_id:?Generation ID required}" |
  jq '.data | {model, provider_name}'
```

한 곳의 응답만 비교할 때는 `only`를 하나로 좁힐 수 있습니다. `allow_fallbacks: false`만 설정하면 `order`가 없을 때는 최상위 후보 하나를 선택합니다. `order`가 있으면 목록 안의 제공업체를 순서대로 시도할 수 있으며, 접근 권한이 있는 비공개 엔드포인트도 남을 수 있습니다. 운영에서 후보를 명시적으로 제한하려면 `only`와 계정의 제공업체 정책을 함께 확인합니다. [OpenRouter 제공업체 라우팅](https://openrouter.ai/docs/guides/routing/provider-selection)

## 대체 모델을 지정하기

이번 요청은 제공업체를 따로 제한하지 않고 `models` 배열에 Gemma와 Gemini를 순서대로 넣습니다. 아래 코드에서는 배열의 첫 항목이 주 모델이고 두 번째 항목이 대체 모델입니다. 일반적인 기본 경로에서는 주 모델의 가용한 제공업체가 요청을 처리할 수 없을 때 다음 모델을 고려합니다. 두 모델에 같은 제공업체 허용 목록을 강제하려면 그 목록이 대체 모델도 실행할 수 있는지 먼저 확인해야 합니다.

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

정상 요청에서는 첫 모델이 응답할 수 있습니다. 이 경우 `models`를 보내는 요청이 받아들여졌음을 확인한 것이고, 폴백이 실제로 일어났는지는 응답 `model`이 배열의 두 번째 값일 때 확인할 수 있습니다. 비용은 응답을 처리한 모델의 요율에 따라 달라집니다. 폴백은 라우팅 오류에 대응하는 기능이므로 모델이 답변을 성공적으로 반환했지만 내용이 부실한 경우에는 별도 품질 검사가 필요합니다. [OpenRouter 모델 폴백](https://openrouter.ai/docs/guides/routing/model-fallbacks)

응답을 처리하는 쪽의 로직은 장애를 기다리지 않고 점검할 수 있습니다. 아래는 로컬에서 만든 대체 모델 응답이며, 통과하면 `true`가 출력됩니다. 검증 범위는 응답에서 대체 모델 ID를 읽는 경로입니다.

```bash
printf '%s\n' '{"id":"local-fixture","model":"google/gemini-3.1-flash-lite"}' |
  route_result |
  jq -e '.model == "google/gemini-3.1-flash-lite" and .error == null'
```

## 운영에서 남겨야 할 기록

요청한 모델과 응답의 `model`, 생성 ID, 실제 제공업체, 비용을 한 건으로 묶어 기록합니다. 제공업체와 모델 전환율을 따로 보면 비용이 바뀌었을 때 원인을 좁힐 수 있습니다. 요약이 중간에 끊겼다면 `finish_reason`도 확인합니다.

- 데이터 제공업체에 대한 제약이 있으면 `provider.only`와 계정 정책부터 확인합니다.
- 도구 호출이나 구조화 응답이 필수라면 각 대체 모델의 엔드포인트 지원 목록을 확인하고 `require_parameters: true`를 검토합니다. 반환 데이터도 애플리케이션에서 검증합니다.
- 같은 모델로 결과를 재현해야 하는 평가에서는 모델 폴백 배열을 빼고 모델을 고정합니다. 서비스에서 폴백을 켜는 경우에는 대체 모델까지 같은 입력으로 검증합니다.

{% linkpreview "https://openrouter.ai/docs/guides/routing/provider-selection" %}
