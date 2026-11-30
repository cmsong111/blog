---
title: "OpenRouter에서 제공업체 순서와 대체 모델 정하기"
description: "OpenRouter에서 제공업체 순서와 허용 범위를 정하고 대체 모델을 지정하는 요청을 구성합니다. 공개 엔드포인트와 모의 응답에서 실제 경로를 확인할 필드를 짚습니다."
date: 2026-11-30 14:00:00 +0900
tags: [ai, llm, architecture, rest-api]
alt_url: /en/posts/openrouter-provider-routing-and-model-fallbacks/
---

> OpenRouter에서 같은 모델의 제공업체가 바뀌는 경우와 다른 모델로 폴백하는 경우를 구분합니다. Jekyll 릴리스 노트 요약 요청을 두 가지로 구성하고, 응답에서 실제로 선택된 모델과 제공업체를 읽습니다.

> 공개 엔드포인트 목록은 2026년 12월 1일 확인했습니다. Bash와 jq 1.7.1에서 본문의 요청 구성과 응답 처리를 실행했고, curl의 HTTP 응답은 모의 데이터로 대체했습니다. 명령을 실제로 보낼 때는 curl 7.76 이상이 필요합니다.
{: .prompt-info }

## 모델과 제공업체를 따로 기록하는 이유

[OpenRouter 요청에서 실제 모델과 사용량을 확인한 실습](/posts/openrouter-compare-models/)에서는 응답의 `model`과 `provider`를 함께 읽었습니다. 둘을 같이 보면 요청을 처리한 곳이 바뀌었는지, 모델 자체가 달라졌는지 구분할 수 있습니다. 여기서 `google/gemma-4-31b-it`는 모델 ID이고, `kt`와 `crusoe`는 그 모델을 실행하는 제공업체의 태그입니다. [OpenRouter 제공업체 라우팅](https://openrouter.ai/docs/guides/routing/provider-selection) · [OpenRouter 폴백 동작](https://openrouter.ai/blog/insights/reliability-failover/)

| 원하는 동작 | 요청 설정 | 응답에서 볼 값 |
| --- | --- | --- |
| 같은 모델을 실행하는 제공업체에 우선순위 지정 | `model`과 `provider.order` | `provider` |
| 허용한 제공업체에만 전송 | `provider.only` | `provider`와 허용 목록 |
| 기본 모델로 처리할 수 없을 때 대체 모델 시도 | 순서대로 나열한 `models` | 요청 첫 모델과 응답 `model` |

## 공개 목록에서 요청에 쓸 태그 확인하기

OpenRouter의 공개 엔드포인트 응답에서 Gemma에 `kt`와 `crusoe`가 있는 것을 확인했습니다. 표시 이름은 각각 **KT**, **Crusoe**였습니다. 아래 명령으로 태그와 표시 이름을 나란히 읽을 수 있습니다. 목록 조회에는 API 키가 필요하지 않습니다. 시간이 지나 제공업체가 달라지면 현재 응답에 있는 태그를 사용합니다. [Gemma 공개 엔드포인트 응답](https://openrouter.ai/api/v1/models/google/gemma-4-31b-it/endpoints) · [엔드포인트 목록 API](https://openrouter.ai/docs/api/api-reference/endpoints/list-endpoints)

```bash
set -o pipefail
curl --silent --show-error --fail-with-body \
  'https://openrouter.ai/api/v1/models/google/gemma-4-31b-it/endpoints' |
  jq -r '.data.endpoints[] | [.tag, .provider_name] | @tsv'
```

제공업체에 기본·지역·서비스 등급별 엔드포인트가 여러 개 있을 수 있습니다. 특정 엔드포인트만 써야 한다면 카탈로그의 세부 태그를 확인합니다. 공개 목록에 표시돼도 계정의 제한 정책이나 현재 가용 상태 때문에 요청 후보에서 빠질 수 있습니다. [제공업체 슬러그와 엔드포인트](https://openrouter.ai/docs/guides/routing/provider-selection)

## 같은 모델의 제공업체에 순서와 범위 지정하기

Bash에서 `OPENROUTER_API_KEY`를 설정하고, 앞에서 링크한 글의 Jekyll 발췌문을 `release-notes.md`로 저장합니다. 아래 요청은 Gemma에 KT를 우선하고 Crusoe를 다음 후보로 둡니다. `order`로 우선순위를 정하고 `only`로 허용 범위를 제한합니다. 실제 모델 호출에는 크레딧이 사용될 수 있습니다. [Jekyll 4.4.0 릴리스](https://github.com/jekyll/jekyll/releases/tag/v4.4.0) · [OpenRouter 사용량 집계](https://openrouter.ai/docs/cookbook/administration/usage-accounting)

```bash
set -o pipefail
openrouter_chat() {
  curl --silent --show-error --fail-with-body --max-time 60 \
    'https://openrouter.ai/api/v1/chat/completions' \
    -H "Authorization: Bearer ${OPENROUTER_API_KEY:?Set OPENROUTER_API_KEY}" \
    -H 'Content-Type: application/json' --data-binary @- |
    jq '{id, model, provider, cost: .usage.cost,
         finish_reason: .choices[0].finish_reason,
         error: (.error // .choices[0].error)}'
}

jq -n --rawfile notes release-notes.md '{
  model: "google/gemma-4-31b-it",
  provider: {order: ["kt", "crusoe"], only: ["kt", "crusoe"]},
  messages: [{role: "user", content: ("Summarize in two bullets:\n\n" + $notes)}],
  max_completion_tokens: 512
}' | openrouter_chat
```

응답에 `model=google/gemma-4-31b-it`, `provider=Crusoe`가 함께 나온다면 Crusoe가 Gemma를 실행한 것입니다. 이 두 필드는 최종 결과를 알려줍니다. KT가 후보에서 제외됐는지, 요청을 받은 뒤 실패했는지까지 구분하려면 해당 요청의 라우팅 기록이 필요합니다. 응답에 제공업체가 없으면 생성 ID로 메타데이터를 조회해 `data.provider_name`을 확인할 수 있습니다. [생성 요청 메타데이터 API](https://openrouter.ai/docs/api/api-reference/generations/get-generation)

## 대체 모델로 넘어갔는지 응답에서 확인하기

같은 Bash 세션에서 아래 요청을 실행합니다. 메시지와 출력 토큰 한도는 유지하고, `models`에 Gemma와 Gemini를 순서대로 넣습니다. 기본 모델을 처리할 수 없으면 OpenRouter가 다음 모델을 시도할 수 있습니다. 응답이 Gemma이면 주 모델이 처리한 것이고, Gemini이면 대체 모델이 처리한 것입니다. [OpenRouter 모델 폴백](https://openrouter.ai/docs/guides/routing/model-fallbacks)

```bash
jq -n --rawfile notes release-notes.md '{
  models: ["google/gemma-4-31b-it", "google/gemini-3.1-flash-lite"],
  messages: [{role: "user", content: ("Summarize in two bullets:\n\n" + $notes)}],
  max_completion_tokens: 512
}' | openrouter_chat
```

모의 테스트에서는 첫 요청에 Crusoe가 실행한 Gemma 응답을, 둘째에는 Gemini 응답을 넣었습니다. 요청 본문에는 의도한 제공업체 목록과 모델 순서가 각각 들어갔고, 두 결과에서 `model`과 `provider`를 읽었습니다. HTTP 503을 흉내 낸 응답에서는 오류 본문과 실패 종료 코드가 남았습니다. HTTP 200의 선택지에 넣은 오류도 출력의 `error`에 나타났습니다. `--fail-with-body`는 HTTP 오류에서 본문을 유지하고, `pipefail`은 앞선 명령의 실패가 파이프라인의 종료 코드에 반영되게 합니다. OpenRouter의 실제 장애 전환은 인증된 요청의 기록에서 확인해야 합니다. [curl 옵션 설명](https://curl.se/docs/manpage.html#--fail-with-body) · [OpenRouter 오류 형식](https://openrouter.ai/docs/api_reference/errors-and-debugging)

## 폴백을 켜기 전에 확인할 조건

제공업체 제한을 대체 모델에도 적용한다면 그 허용 범위 안에서 대체 모델을 실행할 수 있는지 확인합니다. 같은 모델을 고정해야 하는 평가에서는 모델 ID 하나를 쓰고 실행한 제공업체도 기록합니다. 폴백으로 가용성을 높이는 요청에서는 대체 모델이 요약 길이와 품질 기준을 어느 정도 만족하는지 따로 평가할 수 있습니다. 성공 응답의 내용이 부실한 경우도 평가에서 다룹니다. [OpenRouter 모델 폴백](https://openrouter.ai/docs/guides/routing/model-fallbacks)

- 요청한 모델 또는 `models` 배열과 실제 `model`, `provider`, 생성 ID를 함께 남깁니다.
- `usage.cost`가 없으면 비용을 확인할 수 없는 상태로 기록합니다.
- 출력 형식에 의존하는 앱에서는 대체 모델의 지원 여부와 [반환 JSON의 스키마 검증](/posts/openrouter-json-schema-structured-output/)을 확인합니다.
