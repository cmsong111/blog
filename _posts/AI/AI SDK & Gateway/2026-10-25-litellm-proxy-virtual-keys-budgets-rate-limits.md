---
title: "LiteLLM Proxy 가상 키와 팀 정책으로 모델 접근·예산·RPM 제한하기"
description: "LiteLLM Proxy v1.112.0에서 팀과 가상 키를 발급해 모델 화이트리스트(403), 분당 요청 제한(429), 예산 초과 차단(422)과 DB 반영 지연을 직접 검증합니다."
date: 2026-10-25 10:00:00 +0900
tags: [ai, llm, api-gateway, docker, postgresql]
alt_url: /en/posts/litellm-proxy-virtual-keys-budgets-rate-limits/
mermaid: true
image:
  path: /assets/images/2026-10-25/litellm-virtual-key-limits.webp
  alt: LiteLLM Proxy v1.112.0 가상 키 모델 허용 목록(403), RPM 제한(429), 예산 초과(422) 검증 터미널 출력
redirect_from:
  - /posts/litellm-virtual-keys-model-access/
---

> 여러 백엔드 서비스가 하나의 LiteLLM Proxy를 공유할 때 팀(`/team/new`)과 가상 키(`/key/generate`)를 분리하면 모델 접근(`403`), 분당 요청 수(`429`), 예산 상한(`422`)을 상위 모델 호출 전에 각각 차단할 수 있습니다. `ghcr.io/berriai/litellm:v1.112.0`과 `postgres:17-alpine` 환경에서 세 가지 경계가 동작하는 순서와 메모리 차단 대비 DB 반영 지연(`0.009초` vs `13.2초`)을 직접 확인했습니다.

> 본 글의 설정과 실행 결과는 `ghcr.io/berriai/litellm:v1.112.0`, `postgres:17-alpine`, 로컬 결정적 OpenAI 호환 Upstream 서버(고정 토큰 `100/40`) 환경에서 검증했습니다. 단일 프록시 인스턴스 기준이며, 멀티 레플리카 Redis 분산 동기화와 Enterprise SSO/RBAC는 범위에서 제외합니다.
{: .prompt-info }

## 팀·가상 키 정책 계층과 도입 기준

사내 플랫폼 팀이 하나의 LLM 게이트웨이를 운영하면서 고객 문의 분류 서비스(`support-triage-svc`)와 코드 리뷰 봇(`code-review-bot`)을 함께 붙이면 곧바로 세 가지 운영 문제가 생깁니다. 저비용 분류 서비스가 실수로 고가 추론 모델을 호출하거나, 특정 서비스의 재시도 루프가 분당 요청 한도를 소진하거나, 한 봇의 과도한 토큰 사용이 팀 전체 월 예산을 깎아 먹는 상황입니다.

LiteLLM Proxy는 마스터 키 아래에 **팀(Team)**과 **가상 키(Virtual Key)** 두 계층을 두고 PostgreSQL에 정책과 누적 지출(`spend`)을 저장합니다. 요청이 `/v1/chat/completions`에 도착하면 프록시는 상위 모델로 전달하기 전에 인증, 모델 화이트리스트, 분당 요청 제한(`rpm_limit`), 키·팀 예산(`max_budget`)을 차례로 검사합니다.

```mermaid
flowchart TD
    A["클라이언트 요청<br/>(Bearer Virtual Key)"] --> B["키 인증 및 모델 허용 검사"]
    B -->|"미허용 모델"| B1["HTTP 403<br/>key_model_access_denied"]
    B -->|"허용"| C["RPM 한도 검사<br/>(rpm_limit)"]
    C -->|"한도 초과"| C1["HTTP 429<br/>throttling_error"]
    C -->|"통과"| D["키·팀 예산 검사<br/>(max_budget)"]
    D -->|"예산 초과"| D1["HTTP 422<br/>budget_exceeded"]
    D -->|"통과"| E["상위 LLM 모델 호출"]
```

게이트웨이에서 정책을 제어하는 방식은 서비스마다 Provider API 키를 직접 나눠 주거나 애플리케이션 내부에 제한 로직을 넣는 방식과 트레이드오프가 뚜렷합니다.

| 구분 | Provider API 키 직접 배포 | 애플리케이션별 자체 제한 | LiteLLM Proxy 팀·가상 키 |
| :--- | :--- | :--- | :--- |
| 모델 접근 통제 | 벤더 콘솔에서 프로젝트 분리 필요 | 코드·설정 변경 후 재배포 필요 | `/key/generate`의 `models`로 즉시 제한 |
| RPM·예산 통합 관리 | 서비스별 격리 어려움 | 서비스 간 팀 합산 예산 집계 불가 | 키별 상한과 팀 공유 예산을 중앙에서 동시 적용 |
| 인프라 운영 부담 | 없음 | 낮음 (Redis 등 별도 구성 시 증가) | 프록시 컨테이너 + PostgreSQL 운영 필요 |
| 적합한 상황 | 단일 앱, 소규모 실험 | 사내 공통 게이트웨이 도입 전 단기 대응 | 2개 이상 서비스가 멀티 모델과 예산을 공유할 때 |

반면 **단일 백엔드 서비스가 하나의 벤더 API만 호출하는 소규모 환경**이라면 LiteLLM Proxy와 PostgreSQL을 굳이 앞단에 둘 이유가 없습니다. 네트워크 홉과 데이터베이스 장애 지점만 늘어나기 때문에 벤더 콘솔의 프로젝트 예산 한도로도 충분합니다. 또한 초저지연 스트리밍이 최우선이고 팀별 과금이나 모델 권한 격리가 필요 없는 워크로드에도 프록시 계층은 과한 선택입니다.

## PostgreSQL 기반 프록시와 검증 환경 구성

가상 키 발급과 팀 예산 추적은 인메모리만으로는 유지되지 않으므로 PostgreSQL 연결이 필수입니다. `compose.yaml`에서 `postgres:17-alpine` 헬스체크가 통과한 뒤 `ghcr.io/berriai/litellm:v1.112.0` 컨테이너가 기동하도록 구성했습니다. 마스터 키와 DB 비밀번호는 실행 환경 변수로 주입합니다.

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
      - "14001:4000"
    environment:
      LITELLM_MASTER_KEY: ${LITELLM_MASTER_KEY}
      DATABASE_URL: postgresql://litellm:${POSTGRES_PASSWORD}@postgres:5432/litellm
    volumes:
      - ./config.yaml:/app/config.yaml:ro
    command: ["--config", "/app/config.yaml", "--port", "4000"]
    extra_hosts:
      - "host.docker.internal:host-gateway"
```

`config.yaml`에는 두 개의 논리 모델 별칭(`triage-fast`, `review-deep`)을 등록했습니다. 차단 경계와 상위 서버 실호출 횟수를 오차 없이 재현하기 위해 로컬 Python OpenAI 호환 Upstream 서버(`:18101`)를 띄우고, 모든 정상 응답이 고정 토큰(`prompt_tokens: 100`, `completion_tokens: 40`)을 반환하면서 모델별 수신 횟수를 카운트하도록 했습니다.

```yaml
# config.yaml
model_list:
  - model_name: triage-fast
    litellm_params:
      model: openai/triage-fast-v1
      api_base: http://host.docker.internal:18101/v1
      api_key: dummy-upstream-key
    model_info:
      id: triage-fast-v1
      input_cost_per_token: 0.000001
      output_cost_per_token: 0.0000045

  - model_name: review-deep
    litellm_params:
      model: openai/review-deep-v1
      api_base: http://host.docker.internal:18101/v1
      api_key: dummy-upstream-key
    model_info:
      id: review-deep-v1
      input_cost_per_token: 0.000001
      output_cost_per_token: 0.0000045

general_settings:
  master_key: os.environ/LITELLM_MASTER_KEY
  database_url: os.environ/DATABASE_URL
  store_model_in_db: false
```

단가를 입력 토큰당 `$0.000001`, 출력 토큰당 `$0.0000045`로 지정했으므로 1회 호출 비용은 정확히 `100 × 0.000001 + 40 × 0.0000045 = $0.00028`이 됩니다. 이 고정 단가 덕분에 예산 상한에 도달하는 시점을 1회 단위로 예측하고 검증할 수 있습니다.

## 팀 생성과 서비스별 가상 키 발급

프록시가 기동하면 마스터 키로 `platform-ai` 팀을 만들고, 그 아래에 정책이 서로 다른 두 서비스의 가상 키를 발급합니다.

```bash
# 1. 팀 생성 (허용 모델 2종, 팀 예산 $1.0)
TEAM_ID=$(curl -sS -X POST http://127.0.0.1:14001/team/new \
  -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "team_alias": "platform-ai",
    "models": ["triage-fast", "review-deep"],
    "max_budget": 1.0
  }' | jq -r '.team_id')

# 2. support-triage-svc 키 발급 (triage-fast 전용, 분당 2회 제한)
TRIAGE_KEY=$(curl -sS -X POST http://127.0.0.1:14001/key/generate \
  -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
  -H "Content-Type: application/json" \
  -d "{
    \"team_id\": \"$TEAM_ID\",
    \"key_alias\": \"support-triage-svc\",
    \"models\": [\"triage-fast\"],
    \"rpm_limit\": 2
  }" | jq -r '.key')

# 3. code-review-bot 키 발급 (모델 2종 허용, 키 예산 $0.0005)
REVIEW_KEY=$(curl -sS -X POST http://127.0.0.1:14001/key/generate \
  -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
  -H "Content-Type: application/json" \
  -d "{
    \"team_id\": \"$TEAM_ID\",
    \"key_alias\": \"code-review-bot\",
    \"models\": [\"triage-fast\", \"review-deep\"],
    \"max_budget\": 0.0005
  }" | jq -r '.key')
```

키에 지정한 `models`는 팀의 허용 목록 안에서 서비스별로 권한을 더 좁히는 역할을 합니다. `support-triage-svc`는 분류 전용 모델(`triage-fast`)만 호출할 수 있고, `code-review-bot`은 두 모델 모두 쓸 수 있지만 키 자체 예산이 `$0.0005`로 묶입니다.

## 모델 접근·RPM·예산 차단 실측 결과

발급한 두 키로 세 가지 제한을 차례로 검증했습니다. 고객 문의 분류 프롬프트(`"결제 중복 승인 문의: 주문번호 ORD-2026-1025 환불 요청"`)와 PR 리뷰 요청을 전송하고, 프록시 응답 코드·에러 JSON과 함께 로컬 Upstream 서버의 실제 수신 카운트(`/_admin/stats`)를 대조했습니다.

### 1. 모델 화이트리스트 (`403 key_model_access_denied`)

먼저 `GET /v1/models`를 각 키로 조회하면 키의 `models` 설정이 노출 목록에 그대로 반영됩니다. `support-triage-svc`에는 `["triage-fast"]`만 보이고, `code-review-bot`에는 `["triage-fast", "review-deep"]`가 모두 반환됩니다.

이어서 `support-triage-svc` 키로 미허용 모델인 `review-deep`을 호출하면 프록시가 즉시 HTTP `403`을 반환하며, Upstream 서버의 `review-deep-v1` 호출 카운트는 `0`건으로 유지됩니다. 반면 `code-review-bot` 키로 같은 요청을 보내면 HTTP `200`, `x-litellm-response-cost: 0.00028`을 받고 Upstream 카운트가 `1`건 증가합니다.

```json
{
  "error": {
    "message": "The requested model 'review-deep' is not available for this API key, or the model name is invalid. Check the models available to you and try again.",
    "type": "key_model_access_denied",
    "param": "model",
    "code": "403"
  }
}
```

### 2. 분당 요청 제한 (`429 throttling_error`)

`rpm_limit: 2`로 발급한 `support-triage-svc` 키로 1분 안에 `triage-fast`를 3회 연속 호출했습니다. 1·2회차는 HTTP `200`(회당 `$0.00028`)으로 통과하고, 3회차는 즉시 HTTP `429`로 거절됩니다. 이때 Upstream 서버의 `triage-fast-v1` 수신 카운트는 `2`건에서 멈춰 초과 트래픽이 상류로 새지 않음을 확인했습니다.

```json
{
  "error": {
    "message": "Rate limit exceeded for api_key: <key_hash>. Limit type: requests. Current limit: 2, Remaining: 0. Limit resets at: 2026-12-02 13:12:25 UTC",
    "type": "throttling_error",
    "param": null,
    "code": "429"
  }
}
```

### 3. 키·팀 예산 초과 (`422 budget_exceeded`)와 DB 반영 지연

`code-review-bot` 키는 `max_budget: 0.0005`이고 1회 호출 비용은 `$0.00028`입니다. 첫 호출(`$0.00028`)에 이어 두 번째 호출을 보내면 응답 자체는 HTTP `200`으로 완료되지만 인메모리 누적 비용이 `$0.00056`이 되어 한도(`$0.0005`)를 넘깁니다.

직후 `0.009초` 만에 보낸 세 번째 요청은 구버전 문서에 종종 적힌 `400`이나 `429`가 아니라 **HTTP `422`**(`type: "budget_exceeded"`)로 즉시 차단되었고, Upstream 서버의 `review-deep-v1` 카운트는 `2`건에서 멈췄습니다.

```json
{
  "error": {
    "message": "Budget has been exceeded! Key=code-review-bot (sk-...<redacted>) Current cost: 0.0005600000000000029, Max budget: 0.0005",
    "type": "budget_exceeded",
    "param": null,
    "code": "422"
  }
}
```

주목할 점은 **차단 시점과 관리 API 조회 시점의 시간차**입니다. 세 번째 요청이 `0.009초` 만에 메모리 기준으로 차단된 뒤 `/key/info`를 1초 간격으로 폴링해 보니 `t=0s..10s` 구간에서는 DB의 `spend`가 여전히 `0.0`으로 조회되었고, 기본 배치 쓰기 주기가 지난 **`t=13.2초`** 시점에 `$0.00056`으로 갱신되었습니다. 이후 `/team/info`로 조회한 `platform-ai` 팀 누적 지출은 두 키 합계인 `$0.00112`(`$0.00056 + $0.00056`)와 정확히 일치했습니다.

별도로 팀 예산 차단 자체를 검증하기 위해 `max_budget: 0.0002`인 `qa-sandbox` 팀과 소속 키를 만들어 `triage-fast`를 호출했을 때도 1회차(`200`, `$0.00028`) 이후 2회차 요청이 동일하게 **HTTP `422`**(`Budget has been exceeded! Team=...`)로 차단되었습니다.

![LiteLLM Proxy v1.112.0 가상 키 모델 허용 목록(403), RPM 제한(429), 예산 초과(422) 검증 터미널 출력](/assets/images/2026-10-25/litellm-virtual-key-limits.webp)
_그림 1. LiteLLM Proxy v1.112.0과 로컬 OpenAI 호환 Upstream 서버에서 확인한 모델 거부(403), RPM 초과(429), 키·팀 예산 초과(422) 및 `/key/info` DB 반영 지연 실측 출력_

## 운영 함정과 적용 체크리스트

실제 검증 과정에서 문서만 읽고 넘기면 운영 장애로 이어질 수 있는 세 가지 함정을 확인했습니다.

> **소액 팀 예산의 Pre-call 예약 차단 주의**: 초기 테스트에서 `platform-ai` 팀 예산을 `$0.005`처럼 아주 작게 설정했을 때, 실제 누적 지출이 `$0.00056`에 불과한 시점에도 두 번째 요청이 팀 예산 초과(`422`)로 거절되는 현상이 나타났습니다. 프록시가 요청 실행 전에 최대 토큰 기준 예상 비용을 선점(pre-call budget check)하기 때문입니다. 팀과 키 예산은 단일 요청의 최대 예상 비용보다 충분히 여유 있게 설정해야 합니다.
{: .prompt-warning }

1. **예산 초과 상태 코드는 `422`**: `v1.112.0` 기준 예산 초과는 `429`가 아니라 `422`(`type: "budget_exceeded"`)입니다. 클라이언트 재시도 인터셉터나 알림 규칙이 `429`만 감지하도록 되어 있으면 예산 소진을 일반 입력 오류로 오인할 수 있으므로, `error.type` 기준으로 `throttling_error`와 `budget_exceeded`를 분기해야 합니다.
2. **예산 차단은 Soft Cap 성격**: 2회차 호출처럼 한도(`$0.0005`) 직전에 시작된 요청은 완료된 뒤 누적 비용(`$0.00056`)이 한도를 소폭 넘기고, 그다음 요청부터 차단됩니다. 동시 요청이 많은 서비스에서는 한도보다 약간 더 과금될 수 있다는 전제로 여유분을 두는 편이 안전합니다.
3. **DB 배치 반영 지연과 관리 대시보드 해석**: 프록시 메모리 차단은 밀리초 단위로 작동하지만, `/key/info`·`/team/info`가 읽는 PostgreSQL `spend` 컬럼은 기본 배치 주기(이번 실측 `13.2초`)만큼 늦게 반영됩니다. 자동화 스크립트나 정산 테스트에서 호출 직후 `/key/info`를 조회해 `0`이 나온다고 비용 추적이 고장 난 것은 아닙니다.

실무에 LiteLLM Proxy 가상 키와 팀 정책을 도입하기 전에 아래 항목을 점검하면 시행착오를 줄일 수 있습니다.

- [ ] 서비스마다 별도 `key_alias`와 최소 권한 `models` 화이트리스트를 부여해 의도치 않은 고가 모델 호출을 막았는가
- [ ] 팀 `max_budget`이 단일 요청의 최대 예상 비용보다 충분히 크고, 키별 `rpm_limit`과 `max_budget`이 함께 설정되었는가
- [ ] 클라이언트·모니터링에서 `403`(`key_model_access_denied`), `429`(`throttling_error`), `422`(`budget_exceeded`)를 구분해 재시도 여부와 알림을 분기했는가
- [ ] PostgreSQL 헬스체크와 백업을 구성하고, 다중 프록시 레플리카로 확장할 때 Redis 분산 상태 동기화 계획을 세웠는가

## 참고 자료

{% linkpreview "https://docs.litellm.ai/docs/proxy/virtual_keys" %}

{% linkpreview "https://docs.litellm.ai/docs/proxy/users" %}

{% linkpreview "https://docs.litellm.ai/docs/proxy/configs" %}
