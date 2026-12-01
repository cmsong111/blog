---
title: "LiteLLM 지출 로그에서 요청별 토큰 사용량과 비용 확인하기"
description: "LiteLLM의 요청 로그에서 모델과 키, 토큰과 비용을 확인하고 로컬 추론과 가격 설정을 적용한 모의 응답을 비교합니다."
date: 2026-12-01 03:20:00 +0900
tags: [ai, llm, observability, rest-api]
alt_url: /en/posts/litellm-request-usage-and-cost/
---

> LiteLLM에서 성공한 요청의 토큰은 보이는데 비용 헤더가 없었습니다. 응답 ID로 PostgreSQL에 저장된 로그 한 건을 찾고, 로컬 모델의 사용량과 테스트 단가를 적용한 요청의 비용을 비교했습니다.

> LiteLLM Proxy `v1.111.1`, PostgreSQL 17, Ollama 0.40.18, curl, jq에서 실행했습니다. 두 요청 모두 실행 중인 LiteLLM Proxy를 통과했습니다. 첫 응답은 Ollama가 생성했고, 둘째는 로컬 모의 서버가 고정 토큰 수를 반환해 LiteLLM의 비용 계산을 확인했습니다. [LiteLLM 릴리스](https://github.com/BerriAI/litellm/releases/tag/v1.111.1)
{: .prompt-info }

## 성공 응답에서 토큰을 먼저 읽기

[가상 키로 모델 접근을 제한한 실습](/posts/litellm-virtual-keys-model-access/)과 같은 게이트웨이와 Jekyll 4.4.0 릴리스 노트 발췌문을 사용했습니다. 실행 경로는 앱, LiteLLM, 상위 모델 순입니다. 앱은 응답 본문의 `usage`에서 입력·출력 토큰을 읽을 수 있습니다. LiteLLM은 요청이 끝난 뒤 비용과 호출 정보를 지출 로그에 기록합니다. 이번 실습에서는 요청문이나 응답 전문을 로그에 남기지 않도록 `turn_off_message_logging`을 켰습니다. [비용 추적](https://docs.litellm.ai/docs/proxy/cost_tracking) · [요청·응답 로깅 설정](https://docs.litellm.ai/docs/proxy/ui_logs)

| 확인하려는 것 | 먼저 보는 곳 |
| --- | --- |
| 방금 응답의 입력·출력 토큰 | 응답 JSON의 `usage` |
| 한 요청에 대해 프록시가 계산한 비용 | 값이 있다면 `x-litellm-response-cost`, 저장된 값은 지출 로그의 `spend` |
| 어느 앱 키와 모델에 기록됐는지 | 지출 로그의 `metadata.user_api_key_alias`와 `model_group` |

## 같은 게이트웨이에서 두 요청 보내기

`release-summary`에는 별도 단가를 지정하지 않았고 Ollama의 `smollm2:135m-instruct-q4_K_M`이 응답했습니다. `release-priced-check`는 OpenAI 호환 로컬 모의 서버에 연결했습니다. 모의 서버는 입력 80토큰과 출력 20토큰을 반환했습니다. 두 번째 모델 항목의 `model_info`에 아래 단가를 넣어 비용 계산값을 대조했습니다. 단위는 토큰당 USD입니다. [LiteLLM 사용자 지정 요금](https://docs.litellm.ai/docs/proxy/custom_pricing)

```yaml
model_info:
  input_cost_per_token: 0.000002
  output_cost_per_token: 0.000006
```

Bash에서 `GATEWAY`는 LiteLLM 주소, `APP_KEY`는 두 별칭을 허용한 가상 키입니다. `MODEL`에 테스트할 별칭을 넣고, 앞선 글의 발췌문을 `release-notes.md`로 저장한 뒤 실행했습니다. 결과를 비교할 때는 별칭별로 `response.json`과 `response.headers`를 따로 보관합니다.

```bash
jq -n --arg model "$MODEL" --rawfile notes release-notes.md '{
  model: $model,
  messages: [
    {role: "system", content: "Summarize the release notes in one short sentence."},
    {role: "user", content: $notes}
  ],
  max_tokens: 100, stream: false
}' |
  curl -fsS "$GATEWAY/v1/chat/completions" \
    -H "Authorization: Bearer ${APP_KEY:?}" -H 'Content-Type: application/json' \
    --data-binary @- -D response.headers -o response.json

jq '{id, model, usage}' response.json
```

## 응답 ID로 지출 로그에서 같은 요청 찾기

이 버전의 Chat Completions 실습에서는 응답 JSON의 `id`와 로그의 `request_id`가 두 건 모두 일치했습니다. `x-litellm-call-id` 헤더도 있었지만 값이 달랐고, 그 값을 `request_id` 필터에 넘겼을 때는 두 건 모두 결과가 없었습니다. 요청 추적에 쓰이는 여러 ID 중 어떤 필드가 로그 조회 키인지 실제로 대조할 필요가 있었습니다. [LiteLLM 응답 헤더](https://docs.litellm.ai/docs/proxy/response_headers) · [Spend Logs API](https://docs.litellm.ai/docs/proxy/cost_tracking)

조회에는 실습의 서버 관리자 키를 사용했습니다. `LOG_DAY`는 요청이 포함된 UTC 날짜입니다. 호출 직후 행이 비어 있으면 로그가 저장될 시간을 두고 같은 ID로 다시 조회합니다. 앱 코드에는 가상 키를 사용하고 관리자 키는 운영자가 로그를 확인할 때만 사용합니다.

```bash
REQUEST_ID=$(jq -er '.id' response.json)
curl -fsSG "$GATEWAY/spend/logs/v2" \
  -H "Authorization: Bearer ${LITELLM_MASTER_KEY:?}" \
  --data-urlencode "request_id=$REQUEST_ID" \
  --data-urlencode "start_date=$LOG_DAY 00:00:00" \
  --data-urlencode "end_date=$LOG_DAY 23:59:59" |
  jq '.data[] | {request_id, model_group, prompt_tokens,
                completion_tokens, spend,
                key_alias: .metadata.user_api_key_alias}'
```

## 두 로그 행에서 확인한 토큰과 비용

| 상위 응답 | 입력 / 출력 | 비용 헤더 | 로그의 `spend` |
| --- | --- | --- | --- |
| Ollama 실제 로컬 추론 | 84 / 22 | 헤더 없음 | USD 0 |
| 고정 토큰을 반환하는 모의 서버 | 80 / 20 | 0.00028 | USD 0.00028 |

모의 요청은 `80 × 0.000002 + 20 × 0.000006 = 0.00028`이었습니다. 게이트웨이 헤더와 저장된 지출 값이 모두 계산식과 일치했습니다. 로컬 모델은 토큰을 실제로 생성했고, 이 설정에서 기록한 프록시 비용은 0이었습니다. 이 값으로 로컬 장비의 운영 비용까지 계산할 수는 없습니다.

![LiteLLM에서 실제 로컬 추론과 가격을 적용한 모의 요청의 응답 ID, 토큰 수와 지출 로그를 나란히 확인한 실행 화면](/assets/images/2026-12-01/litellm-request-usage-and-cost.webp)
_그림 1. 실제 Ollama 생성과 고정 토큰 수를 반환한 모의 요청의 로그입니다. 두 실행에서 응답 ID와 지출 로그 ID가 일치했습니다. 그림에서는 ID를 줄였습니다._

## 비용이 없거나 0으로 보일 때 확인할 순서

먼저 본문에 `usage`가 들어 있는지 확인합니다. 토큰이 있는데 헤더가 비어 있다면 같은 요청의 지출 로그를 읽습니다. 외부 공급자를 쓴다면 프록시 모델의 가격 매핑과 해당 공급자의 청구 내역도 확인합니다. OpenRouter에 직접 요청한 브라우저 실습에서도 [OpenRouter 활동 로그에서 모델과 비용을 확인했습니다](/posts/openrouter-compare-models/#실제-요청-로그에서-모델과-비용-확인하기).

- 비교 요율의 단위가 USD/토큰인지 USD/백만 토큰인지 확인합니다.
- 로그가 늦게 보이면 요청이 속한 UTC 구간과 실제 조회 ID를 확인합니다.
- 로컬 또는 모의 실험의 비용은 실험에 사용한 가격 설정과 함께 기록합니다.
