---
title: "LiteLLM Proxy 커스텀 단가 정산과 프롬프트 비로깅 지출 추적하기"
description: "LiteLLM Proxy v1.112.0에서 커스텀 토큰 단가 설정, /spend/logs/v2 응답 ID 매칭, turn_off_message_logging의 PostgreSQL 원문 비저장 동작을 검증합니다."
date: 2026-10-31 10:00:00 +0900
tags: [ai, llm, api-gateway, postgresql, observability]
alt_url: /en/posts/litellm-proxy-spend-tracking-custom-pricing-privacy/
mermaid: true
image:
  path: /assets/images/2026-10-31/litellm-spend-custom-pricing-privacy.webp
  alt: LiteLLM Proxy v1.112.0에서 로컬 Ollama와 커스텀 단가 모델의 비용 헤더, /spend/logs/v2 ID 조회, PostgreSQL 원문 비저장 결과를 검증한 터미널 출력
redirect_from:
  - /posts/litellm-request-usage-and-cost/
---

> 자체 호스팅 Ollama 모델이나 내부 추론 서버를 LiteLLM Proxy에 연결하면 응답 `usage`에 토큰 수가 찍혀도 비용 헤더가 빠지거나 지출 로그가 `0`으로 기록됩니다. `model_info` 커스텀 단가와 `turn_off_message_logging: true`를 적용해 프롬프트·응답 원문은 PostgreSQL에 남기지 않으면서 요청별 토큰과 비용을 정확히 추적하는 구성을 `v1.112.0` 환경에서 직접 검증했습니다.

> 본 문서는 `ghcr.io/berriai/litellm:v1.112.0`, `postgres:17-alpine`, 로컬 Ollama `qwen2.5:1.5b` 실제 추론 호출, 고정 토큰을 반환하는 로컬 Python OpenAI 호환 Upstream 서버 환경에서 비스트리밍 요청을 기준으로 확인한 결과를 정리했습니다.
{: .prompt-info }

사내 사규·HR FAQ 어시스턴트(`policy-qa-bot`)처럼 민감한 질의가 오가는 백엔드 서비스에서는 두 가지 요구가 동시에 들어옵니다. 부서별 비용 정산을 위해 요청별 토큰과 금액은 데이터베이스에 정확히 남겨야 하지만, 컴플라이언스 규정상 사용자가 입력한 프롬프트나 모델이 생성한 응답 원문은 로그 테이블에 저장하면 안 됩니다. 여기에 로컬 Ollama나 사내 GPU 클러스터의 커스텀 모델까지 섞이면 기본 가격표에 없는 모델의 비용이 `0`으로 집계되는 문제가 겹칩니다.

## 비용이 0원으로 찍히는 이유와 추적 계층

LiteLLM Proxy는 요청이 끝나면 응답 JSON의 `usage`(`prompt_tokens`, `completion_tokens`)를 읽고 내장 가격표(`model_prices_and_context_window.json`)에서 해당 모델의 토큰 단가를 찾아 비용을 계산합니다. 상용 API 모델은 내장 가격표에 단가가 들어 있어 별도 설정 없이도 비용이 계산되지만, 로컬 Ollama 모델이나 사내 커스텀 엔드포인트는 가격표에 없거나 단가가 `0`으로 등록되어 있습니다. 그래서 응답 본문에 토큰 수가 정상적으로 들어와도 `x-litellm-response-cost` 헤더가 생략되고 PostgreSQL의 `LiteLLM_SpendLogs` 테이블에도 `spend = 0`으로 기록됩니다.

비용과 원문 저장을 다루는 지점은 크게 세 계층으로 나뉩니다.

```mermaid
flowchart TD
    A["policy-qa-bot 요청"] --> B["LiteLLM Proxy (v1.112.0)"]
    B --> C["단가 계산 (model_info)"]
    B --> D["원문 필터 (turn_off_message_logging)"]
    C --> E["응답 헤더 (x-litellm-response-cost, call-id)"]
    D --> F["PostgreSQL (LiteLLM_SpendLogs)"]
```

실무에서 어떤 지표를 어느 계층에서 읽을지 미리 정해 두면 정산 파이프라인이 단순해집니다.

| 관측 계층 | 확인할 수 있는 정보 | 장점 | 주의할 한계 |
| :--- | :--- | :--- | :--- |
| 응답 본문 `usage` | `prompt_tokens`, `completion_tokens`, `total_tokens` | 추가 API 조회 없이 즉시 확인 | 금액 정보 없음 |
| 응답 헤더 `x-litellm-*` | `x-litellm-response-cost`, `x-litellm-call-id` | 요청 직후 서비스 로그에 바로 기록 가능 | 단가 미등록 모델은 비용 헤더 생략 |
| `/spend/logs/v2` · PostgreSQL | 요청별 `spend`, 토큰, `key_alias`, 메타데이터 | 기간·키·모델별 집계와 감사에 적합 | 비동기 기록 지연, API 조회 시 UTC 날짜 필수 |

모든 환경에 커스텀 단가와 DB 기반 지출 추적이 필요한 것은 아닙니다. 사내 GPU 인프라 비용을 요청 단위가 아니라 월 고정비로 회계 처리하거나, 단일 팀만 테스트용 로컬 모델을 호출하는 단계라면 PostgreSQL까지 붙여 지출 로그를 쌓을 실익이 적습니다. 반대로 여러 부서·서비스가 같은 게이트웨이를 공유하고, 내부 추론 모델에도 자체 환산 단가를 매겨 차지백(chargeback)이나 예산 통제를 적용해야 한다면 `model_info` 커스텀 단가와 DB 로깅 조합이 필요합니다.

## 커스텀 단가와 프롬프트 비로깅 환경 구성

검증은 `policy-qa-bot`이 두 모델 별칭을 동시에 호출하는 시나리오로 구성했습니다.

- `policy-local`: 호스트의 로컬 Ollama `qwen2.5:1.5b`를 실제로 호출하며 단가를 지정하지 않습니다.
- `policy-metered`: 사내 과금 단가가 책정된 내부 추론 엔드포인트를 모사하는 로컬 OpenAI 호환 서버(`:18103`)로, 항상 입력 120토큰·출력 40토큰과 고정 응답 ID(`chatcmpl-upstream-policy-001`)를 반환합니다.

`compose.yaml`은 PostgreSQL 17과 LiteLLM Proxy `v1.112.0`을 함께 띄우고, 컨테이너 내부에서 호스트의 Ollama와 로컬 Upstream 서버에 접근할 수 있도록 `host.docker.internal`을 매핑합니다.

```yaml
# compose.yaml
services:
  postgres:
    image: postgres:17-alpine
    environment:
      POSTGRES_DB: litellm
      POSTGRES_USER: litellm
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U litellm -d litellm"]
      interval: 2s
      timeout: 3s
      retries: 20

  litellm:
    image: ghcr.io/berriai/litellm:v1.112.0
    depends_on:
      postgres:
        condition: service_healthy
    ports:
      - "14003:4000"
    environment:
      LITELLM_MASTER_KEY: ${LITELLM_MASTER_KEY}
      DATABASE_URL: postgresql://litellm:${POSTGRES_PASSWORD}@postgres:5432/litellm
    volumes:
      - ./config.yaml:/app/config.yaml:ro
    command: ["--config", "/app/config.yaml", "--port", "4000"]
    extra_hosts:
      - "host.docker.internal:host-gateway"
```

핵심 설정은 `config.yaml`의 두 블록입니다. `policy-metered`의 `model_info`에 토큰당 USD 단가(`input_cost_per_token`, `output_cost_per_token`)를 지정하고, `litellm_settings`에서 `turn_off_message_logging: true`를 켭니다.

```yaml
# config.yaml
model_list:
  - model_name: policy-local
    litellm_params:
      model: ollama_chat/qwen2.5:1.5b
      api_base: http://host.docker.internal:11434
    model_info:
      id: policy-local-ollama

  - model_name: policy-metered
    litellm_params:
      model: openai/policy-metered-v1
      api_base: http://host.docker.internal:18103/v1
      api_key: dummy-upstream-key
    model_info:
      id: policy-metered-v1
      input_cost_per_token: 0.000002
      output_cost_per_token: 0.000006

litellm_settings:
  turn_off_message_logging: true

general_settings:
  master_key: os.environ/LITELLM_MASTER_KEY
  database_url: os.environ/DATABASE_URL
  store_model_in_db: false
```

`policy-metered` 뒤의 로컬 Upstream 서버(`upstream.py`)는 표준 라이브러리 `ThreadingHTTPServer`만으로 작성했습니다. 원문 비저장 검증을 위해 응답 본문에 고유한 더미 마커 문자열(`CONFIDENTIAL_HR_RESPONSE_MARKER_7319`)을 넣었고, 토큰 수는 입력 120·출력 40으로 고정해 단가 계산식이 오차 없이 맞는지 바로 대조할 수 있게 했습니다.

```python
# upstream.py (do_POST 핵심 발췌, :18103)
payload = {
    "id": "chatcmpl-upstream-policy-001",
    "object": "chat.completion",
    "created": int(time.time()),
    "model": model,
    "choices": [
        {
            "index": 0,
            "message": {
                "role": "assistant",
                "content": "CONFIDENTIAL_HR_RESPONSE_MARKER_7319: 반차는 사용 최소 1영업일 전 사내 HR 포털에서 팀장 사전 승인을 받아야 합니다.",
            },
            "finish_reason": "stop",
        }
    ],
    "usage": {
        "prompt_tokens": 120,
        "completion_tokens": 40,
        "total_tokens": 160,
    },
}
```

## 로컬 모델과 커스텀 단가 모델의 비용 계산 비교

프록시를 기동한 뒤 마스터 키로 `policy-qa-bot` 가상 키를 발급해 `key_alias` 메타데이터까지 함께 기록되도록 했습니다. 이어서 프롬프트에도 더미 민감 마커(`[CONFIDENTIAL_HR_POLICY_MARKER_9482] 반차 사용 시 팀장 사전 승인 기준을 한 문장으로 요약하세요.`)를 담아 두 모델에 각각 한 번씩 요청을 보냈습니다.

```bash
# 1. policy-qa-bot 가상 키 발급
SERVICE_KEY=$(curl -sS -X POST http://127.0.0.1:14003/key/generate \
  -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" \
  -H "Content-Type: application/json" \
  -d '{"key_alias":"policy-qa-bot","models":["policy-local","policy-metered"]}' \
  | jq -r '.key')

# 2. 단가 미지정 로컬 Ollama 호출 (-i로 응답 헤더 확인)
curl -i -sS -X POST http://127.0.0.1:14003/v1/chat/completions \
  -H "Authorization: Bearer ${SERVICE_KEY}" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "policy-local",
    "messages": [{"role": "user", "content": "[CONFIDENTIAL_HR_POLICY_MARKER_9482] 반차 사용 시 팀장 사전 승인 기준을 한 문장으로 요약하세요."}],
    "max_tokens": 48
  }'

# 3. 커스텀 단가 모델 호출
curl -i -sS -X POST http://127.0.0.1:14003/v1/chat/completions \
  -H "Authorization: Bearer ${SERVICE_KEY}" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "policy-metered",
    "messages": [{"role": "user", "content": "[CONFIDENTIAL_HR_POLICY_MARKER_9482] 반차 사용 시 팀장 사전 승인 기준을 한 문장으로 요약하세요."}]
  }'
```

두 요청 모두 HTTP `200`으로 완료되었고, 비동기 로그가 PostgreSQL에 기록된 뒤 결과를 대조해 보니 차이가 분명하게 갈렸습니다.

| 모델 별칭 | 백엔드 대상 | 응답 `usage` (입력/출력/합계) | `x-litellm-response-cost` 헤더 | DB `spend` (USD) |
| :--- | :--- | :--- | :--- | :--- |
| `policy-local` | Ollama `qwen2.5:1.5b` (실제 추론) | `66 / 42 / 108` | 헤더 없음 | `0` |
| `policy-metered` | 로컬 Upstream (고정 토큰, 커스텀 단가) | `120 / 40 / 160` | `0.00047999999999999996` | `0.00047999999999999996` |

`policy-metered`의 기대 금액은 `120 × 0.000002 + 40 × 0.000006 = 0.00048` USD입니다. 실제 응답 헤더와 `/spend/logs/v2`, PostgreSQL `spend` 컬럼에 모두 `0.00047999999999999996`이 기록되었습니다. Python의 IEEE 754 이진 부동소수점 연산(`120 * 2e-6 = 0.00023999999999999998`, `40 * 6e-6 = 0.00024`) 결과가 그대로 저장된 값이며, 정산 배치에서는 반올림 자리수를 명시해 집계하는 편이 안전합니다. 반면 단가를 지정하지 않은 `policy-local`은 응답 본문에 `108`토큰이 정상 반환되었음에도 `x-litellm-response-cost` 헤더 자체가 내려오지 않았고 DB `spend`도 `0`으로 남았습니다.

## /spend/logs/v2 응답 ID 매칭과 DB 원문 비저장 검증

서비스 애플리케이션이 응답을 받은 뒤 사후 감사나 장애 분석을 위해 지출 로그 API(`/spend/logs/v2`)에서 특정 요청을 찾으려면 두 가지 동작을 정확히 알아야 합니다.

첫째, `/spend/logs/v2`는 `request_id`만 넘겨서는 조회되지 않습니다. UTC 기준 `start_date`와 `end_date`를 생략하면 HTTP `400 Bad Request`(`"Start date and end date are required"`)를 반환합니다.

둘째, 같은 요청에서 내려오는 응답 JSON의 `.id`와 응답 헤더의 `x-litellm-call-id`는 서로 다른 값입니다. `policy-metered` 호출에서는 응답 JSON `.id`가 Upstream이 만든 `chatcmpl-upstream-policy-001`이었고, 응답 헤더 `x-litellm-call-id`는 프록시가 생성한 UUID(`16d3aa70-5a33-4a21-b33f-2ecd5c4e7bbb`)였습니다. `policy-local`에서도 `.id`(`chatcmpl-2d35e763-5379-489c-ba05-b0dda836aff3`)와 `x-litellm-call-id`(`4fc29fad-f7d0-42b3-93cb-7d7e777d904b`)가 서로 달랐습니다.

```bash
# UTC 날짜 범위를 포함해 두 ID로 각각 /spend/logs/v2 조회
curl -sS "http://127.0.0.1:14003/spend/logs/v2?start_date=2026-12-01&end_date=2026-12-03&request_id=chatcmpl-upstream-policy-001" \
  -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" | jq '.total, .data[0].request_id, .data[0].litellm_call_id, .data[0].spend'

curl -sS "http://127.0.0.1:14003/spend/logs/v2?start_date=2026-12-01&end_date=2026-12-03&request_id=16d3aa70-5a33-4a21-b33f-2ecd5c4e7bbb" \
  -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" | jq '.total, .data[0].request_id, .data[0].litellm_call_id, .data[0].spend'
```

`v1.112.0`에서는 UTC 날짜 범위를 함께 넘겼을 때 `.id`와 `x-litellm-call-id` 어느 쪽을 `request_id` 파라미터에 넣어도 각각 HTTP `200`으로 정확히 1건이 매칭되었습니다. 다만 API 응답의 호환성과 실제 데이터베이스 컬럼 구조는 구분해야 합니다. PostgreSQL `"LiteLLM_SpendLogs"` 테이블의 `request_id` 컬럼에 직접 저장되는 값은 **응답 JSON `.id`**이고, `x-litellm-call-id`는 `metadata->>'litellm_call_id'`와 API 응답의 별도 `litellm_call_id` 필드에 들어 있습니다. 따라서 DB를 직접 SQL로 조인하거나 구버전 LiteLLM을 병행 운영한다면 응답 JSON `.id`를 기본 추적 키로 저장해 두는 편이 일관됩니다.

이제 핵심인 원문 비저장 검증입니다. `turn_off_message_logging: true`가 API 응답에서만 마스킹하는 것이 아니라 실제 PostgreSQL 테이블에도 원문을 쓰지 않는지 `psql`로 직접 조회했습니다.

```bash
docker compose exec -T postgres psql -U litellm -d litellm -x -c '
  SELECT request_id, model_group, prompt_tokens, completion_tokens, spend,
         messages::text AS messages_col, response::text AS response_col,
         metadata->>'\''user_api_key_alias'\'' AS key_alias
  FROM "LiteLLM_SpendLogs"
  ORDER BY "startTime" ASC;
'
```

실제 `psql` 조회 결과는 다음과 같았습니다.

```text
-[ RECORD 1 ]-----+----------------------------------------------
request_id        | chatcmpl-2d35e763-5379-489c-ba05-b0dda836aff3
model_group       | policy-local
prompt_tokens     | 66
completion_tokens | 42
spend             | 0
messages_col      | {}
response_col      | {}
key_alias         | policy-qa-bot
-[ RECORD 2 ]-----+----------------------------------------------
request_id        | chatcmpl-upstream-policy-001
model_group       | policy-metered
prompt_tokens     | 120
completion_tokens | 40
spend             | 0.00047999999999999996
messages_col      | {}
response_col      | {}
key_alias         | policy-qa-bot
```

두 행 모두 `messages`와 `response` 컬럼이 빈 JSON 객체(`{}`)로 저장되었습니다. 프롬프트 마커(`CONFIDENTIAL_HR_POLICY_MARKER_9482`)와 응답 마커(`CONFIDENTIAL_HR_RESPONSE_MARKER_7319`)를 대상으로 `"LiteLLM_SpendLogs"` 전체에 `LIKE` 검색을 돌려도 일치 행은 `0`건이었습니다. 동시에 `prompt_tokens`, `completion_tokens`, `spend`, 그리고 `metadata->>'user_api_key_alias'`(`policy-qa-bot`)는 모두 온전히 남아 부서·서비스별 정산에 그대로 활용할 수 있었습니다.

![LiteLLM Proxy v1.112.0 커스텀 단가 계산, /spend/logs/v2 ID 매칭, PostgreSQL 원문 비저장 검증 터미널 출력](/assets/images/2026-10-31/litellm-spend-custom-pricing-privacy.webp)
_그림 1. `ghcr.io/berriai/litellm:v1.112.0`과 `postgres:17-alpine` 환경에서 로컬 Ollama(`qwen2.5:1.5b`) 실제 호출과 고정 토큰 로컬 Upstream 서버를 대조하고, `/spend/logs/v2` ID 조회 및 `psql` 원문 비저장(`messages_col={}`, `response_col={}`, `marker_hits=0`)을 검증한 결과._

## 운영 함정과 적용 전 체크리스트

> **단위 혼동, UTC 경계, 스트리밍·외부 콜백 범위에 주의해야 합니다.**
> 1. **토큰당 USD 단위**: `input_cost_per_token`과 `output_cost_per_token`은 100만 토큰(1M) 기준이 아니라 **1토큰당 USD**입니다. 1M 토큰당 `$2.00`이라면 `2.0`이 아니라 `0.000002`를 적어야 합니다. 단위를 잘못 넣으면 단 한 번의 요청으로도 예산 상한이 즉시 소진될 수 있습니다.
> 2. **UTC 조회 구간과 비동기 플러시**: `/spend/logs/v2`의 `start_date`·`end_date`는 UTC 기준입니다. KST 자정 전후 요청을 조회할 때 로컬 날짜만 넣으면 행이 누락될 수 있고, 요청 직후에는 DB 배치 기록 완료까지 수 초 지연이 생길 수 있습니다.
> 3. **스트리밍과 외부 콜백 범위**: 이번 검증은 비스트리밍 요청과 기본 PostgreSQL `"LiteLLM_SpendLogs"` 테이블 기준입니다. 스트리밍 요청은 응답 시작 시점에 최종 토큰 수가 확정되지 않아 `x-litellm-response-cost` 헤더 동작이 달라질 수 있고, Langfuse나 Datadog 같은 외부 옵저버빌리티 콜백을 별도로 연결했다면 해당 콜백의 페이로드 비로깅 설정도 따로 점검해야 합니다.
{: .prompt-warning }

프로덕션에 커스텀 단가 정산과 프롬프트 비로깅을 배포하기 전에 아래 항목을 순서대로 확인합니다.

- [ ] 자체 호스팅·커스텀 모델마다 `model_info.input_cost_per_token`과 `output_cost_per_token`이 **1토큰당 USD** 단위로 들어갔는지 계산식으로 검증했는가?
- [ ] 정산 배치에서 부동소수점 표현(`0.00047999999999999996`)을 `Decimal` 또는 고정 소수점 반올림으로 정규화해 집계하는가?
- [ ] 서비스 로그에 응답 JSON `.id`와 `x-litellm-call-id`를 함께 남기고, `/spend/logs/v2` 조회 시 UTC 기준 `start_date`·`end_date`를 전달하는가?
- [ ] 배포 직후 더미 민감 마커를 포함한 테스트 요청을 1건 보내고 `psql`로 `"LiteLLM_SpendLogs"`의 `messages`·`response` 컬럼이 `{}`인지 직접 확인했는가?

## 참고 자료

{% linkpreview "https://docs.litellm.ai/docs/proxy/cost_tracking" %}

{% linkpreview "https://docs.litellm.ai/docs/proxy/custom_pricing" %}

{% linkpreview "https://docs.litellm.ai/docs/proxy/response_headers" %}

{% linkpreview "https://docs.litellm.ai/docs/proxy/ui_logs" %}
