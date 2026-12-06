---
title: "OpenRouter 공개 모델 API 필터링과 요청 비용·오류 집계 구현하기"
description: "무인증 OpenRouter 공개 모델 API로 후보 모델을 자동 선별하고, usage.cost·BYOK 비용과 HTTP·본문 오류를 JSONL로 집계하는 배치 워커 구현 과정을 정리합니다."
date: 2026-10-30 10:00:00 +0900
tags: [ai, llm, rest-api, batch, observability]
alt_url: /en/posts/openrouter-model-catalog-cost-and-error-tracking/
mermaid: true
image:
  path: /assets/images/2026-10-30/openrouter-catalog-cost-audit.webp
  alt: OpenRouter 공개 모델 API 실시간 필터링과 로컬 모의 서버 9개 시나리오 비용·오류 집계 터미널 실행 결과
---

> OpenRouter를 배치 워커에 연동할 때 콘솔에서 모델 이름만 복사해 쓰면 단가 변동과 파라미터 미지원에 쉽게 노출되고, `usage.cost`만 합산하면 BYOK 비용이 누락됩니다. 무인증 공개 카탈로그 API로 후보 모델을 선별하고, 요청별 비용과 HTTP·본문 오류를 JSONL로 집계하는 클라이언트를 Python으로 구현해 검증했습니다.

> **검증 환경과 범위 안내**: 본문의 공개 카탈로그(`GET /api/v1/models`, `GET /api/v1/providers`) 수치는 `2026-12-02T12:42:15Z`에 실제 OpenRouter 서버를 무인증 호출해 측정한 값입니다. 반면 `POST /api/v1/chat/completions`와 `GET /api/v1/generation?id=...` 9개 시나리오는 `OPENROUTER_API_KEY` 없이 Python `3.14.7` 클라이언트와 **로컬 OpenRouter 호환 Mock HTTP 서버**로 재현한 결과입니다. 실제 운영에서는 클라이언트의 `base_url`을 `https://openrouter.ai/api/v1`로 바꾸고 API 키를 주입하면 같은 코드 구조로 동작합니다.
{: .prompt-info }

## 모델 선택과 비용 추적이 어긋나는 지점

매일 수천 건의 고객 문의를 카테고리와 긴급도로 분류하는 **고객지원 티켓 자동 분류 배치 워커**를 운영한다고 가정해 봅니다. OpenRouter는 단일 엔드포인트로 수백 개 모델을 호출할 수 있어 배치 파이프라인에 도입하기 편하지만, 실무에 올리면 세 가지 지점에서 어긋남이 생깁니다.

첫째, 콘솔 화면에서 저렴해 보이는 모델 ID를 한 번 골라 설정 파일에 고정해 두면 단가 변경이나 변형 모델(`:free`, `:batch`) 특성을 놓치기 쉽습니다. 둘째, 무료 모델이나 BYOK(Bring Your Own Key) 키를 섞어 쓸 때 응답의 `usage.cost`만 더하면 OpenRouter 차감액은 `0`으로 찍히는데 실제 업스트림 제공업체 청구액은 따로 쌓여 총비용 집계가 틀어집니다. 셋째, OpenRouter는 `401`, `402`, `429`, `502` 같은 HTTP 오류 외에도 스트림이나 업스트림이 중간에 깨지면 **HTTP `200` 본문 안에 `error` 객체나 `finish_reason: "error"`**를 실어 보낼 수 있습니다. 상태 코드만 보고 성공으로 처리하면 빈 분류 결과가 그대로 적재됩니다.

| 운영 방식 | 적합한 상황 | 한계 |
| :--- | :--- | :--- |
| 모델 ID 수동 고정 + HTTP 상태 코드만 검사 | 프로토타입, 단발성 스크립트 | 단가 급등·출력 단가 함정 탐지 불가, HTTP `200` 오류 누락 |
| 공개 카탈로그 사전 필터링 + `usage.include` + JSONL 감사 | 일일 배치 워커, 비용 상한이 있는 사내 자동화 | 모델 메타데이터 주기 동기화 필요, 실시간 지연(TTFT)은 별도 측정 필요 |
| 단일 제공업체 SDK 직접 연동 | 특정 벤더 1곳과 고정 계약, 최저 지연 필수 | 멀티 모델 전환 비용 증가, OpenRouter 통합 카탈로그 불필요 |

실시간 초저지연 스트리밍이 최우선이거나 단일 벤더와 전용 약정으로 묶여 있다면 OpenRouter 계층을 거치지 않고 해당 벤더 API를 직접 호출하는 편이 단순합니다. 반대로 여러 모델을 예산과 기능 기준으로 교체하면서 요청 단위 비용 감사가 필요한 배치 워커라면 아래 세 단계를 코드로 고정해 두는 편이 안전합니다.

## 공개 모델 API로 후보 모델 자동 필터링하기

OpenRouter의 `GET https://openrouter.ai/api/v1/models`와 `GET https://openrouter.ai/api/v1/providers`는 API 키 없이 호출할 수 있습니다. 응답의 `pricing.prompt`와 `pricing.completion`은 **토큰 1개당 USD 문자열**이므로 `1_000_000`을 곱해 백만 토큰당 단가로 환산하면 예산 기준과 비교하기 쉽습니다.

티켓 배치 워커 기준으로 컨텍스트 길이 `128,000` 이상, `structured_outputs` 파라미터 지원, 입력 단가 `$0.50/M` 이하라는 조건을 걸어 Python 표준 라이브러리(`urllib.request`)만으로 필터링 스크립트를 작성했습니다.

```python
# catalog_filter.py (Python 3.14.7, 표준 라이브러리만 사용)
import json
import urllib.request

MODELS_URL = "https://openrouter.ai/api/v1/models"
PROVIDERS_URL = "https://openrouter.ai/api/v1/providers"

MIN_CONTEXT = 128_000
MAX_PROMPT_USD_PER_M = 0.50
REQUIRED_PARAM = "structured_outputs"


def fetch_json(url: str) -> dict:
    req = urllib.request.Request(
        url,
        headers={
            "Accept": "application/json",
            "User-Agent": "openrouter-catalog-filter/1.0",
        },
    )
    with urllib.request.urlopen(req, timeout=20) as resp:
        if resp.status != 200:
            raise RuntimeError(f"Unexpected HTTP {resp.status} from {url}")
        return json.loads(resp.read().decode("utf-8"))


def price_per_million(raw_value: str | None) -> float | None:
    if raw_value is None:
        return None
    try:
        val = float(raw_value)
    except (TypeError, ValueError):
        return None
    return None if val < 0 else val * 1_000_000.0
```

각 모델 항목에서 `context_length`, `supported_parameters`, `pricing`을 확인해 유료 후보와 `:free` 후보를 나누어 정렬합니다. 음수 단가(동적 라우터 등 특수 항목)는 `price_per_million`에서 제외합니다.

`2026-12-02T12:42:15Z` 시점에 `python3 catalog_filter.py`를 실행해 실제 공개 API 응답을 확인한 결과, 전체 모델은 **465개**, 제공업체는 **124개**, `:free` 변형은 **10개**, `structured_outputs` 지원 모델은 **404개**였습니다. 위 조건을 모두 만족한 후보는 **190개**(유료 187개, `:free` 3개)였습니다.

| 모델 ID (유료 상위 8개, 입력 단가 오름차순) | 컨텍스트 길이 | 입력 단가 (`$/M`) | 출력 단가 (`$/M`) | 확인된 특징 |
| :--- | ---: | ---: | ---: | :--- |
| `z-ai/glm-5.2` | 1,048,576 | `$0.007` | `$5.800` | 입력은 최저가지만 출력 단가가 매우 높음 |
| `upstage/solar-mini-4-5` | 524,288 | `$0.010` | `$0.040` | 입·출력 단가 모두 최저가권 |
| `deepseek/deepseek-v4.1-flash-1017` | 1,048,576 | `$0.020` | `$0.200` | 1M 컨텍스트 지원 |
| `~deepseek/deepseek-flash-latest` | 1,048,576 | `$0.020` | `$0.200` | 에일리어스 ID |
| `inclusionai/ling-3.0-flash` | 262,144 | `$0.021` | `$0.063` | 256K 컨텍스트 |
| `z-ai/glm-5.3-flash:batch` | 1,048,576 | `$0.023` | `$0.068` | `:batch` 전용 변형 |
| `openai/gpt-oss-20b:batch` | 131,072 | `$0.024` | `$0.112` | `:batch` 전용 변형 |
| `openai/gpt-5-nano:batch` | 400,000 | `$0.025` | `$0.200` | `:batch` 전용 변형 |

조건을 만족한 `:free` 후보 3개는 `baidu/ernie-5.5-flash-preview:free`(1,024,000), `nvidia/nemotron-3.5-super-vl:free`(1,000,000), `liquid/lfm-3-1.7b:free`(262,144)였습니다.

실측 결과에서 눈에 띄는 함정이 두 가지 드러났습니다. 첫째, 입력 단가만 기준으로 정렬하면 1위에 오른 `z-ai/glm-5.2`는 입력이 `$0.007/M`인 대신 출력이 `$5.800/M`에 달합니다. 둘째, 상위권에 `:batch` 접미사 변형이 섞여 들어옵니다. 운영 배포 전 필터링 스크립트에는 **출력 단가 상한(`completion_pm <= MAX_COMPLETION_USD_PER_M`)과 원치 않는 변형 접미사(`:batch` 등) 제외 조건**을 반드시 함께 넣어야 합니다.

## 요청별 비용과 사후 감사 메타데이터 집계하기

후보 모델을 골랐다면 이제 실제 요청의 비용을 빠짐없이 기록해야 합니다. OpenRouter 채팅 완료 요청 본문에 `"usage": {"include": true}`를 넣으면 응답의 `usage` 객체에 `cost`(OpenRouter 크레딧 차감액), `is_byok`(BYOK 여부), `cost_details.upstream_inference_cost`(업스트림 추론 비용)가 포함됩니다.

배치 비용 정산에서 가장 자주 틀리는 부분이 BYOK 요청입니다. BYOK 키를 연결해 호출하면 OpenRouter 플랫폼 차감액(`usage.cost`)은 `0`으로 반환되더라도 업스트림 제공업체에는 실제 추론 요금이 청구되며, 이 금액이 `usage.cost_details.upstream_inference_cost`에 기록됩니다. 따라서 감사 로그에는 **OpenRouter 차감액(`openrouter_cost_usd`)**과 **실질 총비용(`effective_cost_usd`)**을 분리해 저장해야 합니다.

| 요청 유형 | `usage.is_byok` | `usage.cost` (OpenRouter 차감) | `cost_details.upstream_inference_cost` | 실질 비용 집계 기준 |
| :--- | :---: | ---: | ---: | :--- |
| 일반 유료 호출 | `false` | `> 0` | `> 0` | `usage.cost` 사용 |
| `:free` 무료 변형 | `false` | `0` | `0` | `0` (일일 한도 별도 관리) |
| BYOK 키 호출 | `true` | `0` | `> 0` | `upstream_inference_cost` 합산 |

또한 응답 최상위의 `id`(`gen-...`)를 저장해 두면 사후에 `GET /api/v1/generation?id=<gen_id>`를 호출해 최종 정산 금액(`total_cost`), 제공업체(`provider_name`), `is_byok`, 실제 토큰 수를 대조할 수 있습니다. 아래는 `triage_client.py`에서 비용을 분리 계산하고 `generation` 메타데이터를 교차 검증하는 핵심 구간입니다.

```python
# triage_client.py — 비용 분리 집계 및 generation 사후 감사 발췌
usage = body.get("usage") or {}
cost_details = usage.get("cost_details") or {}
is_byok = bool(usage.get("is_byok", False))
openrouter_cost = float(usage.get("cost") or 0.0)
upstream_cost = float(cost_details.get("upstream_inference_cost") or 0.0)
effective_cost = upstream_cost if is_byok and openrouter_cost == 0.0 else openrouter_cost

gen_id = body.get("id")
gen_meta = self.fetch_generation(gen_id) if gen_id else None
gen_verified = bool(
    gen_meta
    and gen_meta.get("id") == gen_id
    and bool(gen_meta.get("is_byok", False)) == is_byok
)
```

## HTTP 상태 코드와 200 본문 오류 분기 처리하기

배치 워커는 실패한 티켓을 재시도 큐에 넣을지, 아니면 즉시 배치를 중단하고 알림을 보낼지 자동으로 결정해야 합니다. 인증 오류(`401`)나 잔액 부족(`402`)을 재시도하면 수천 건의 티켓이 같은 실패를 반복하며 로그만 채웁니다. 반대로 업스트림 레이트리밋(`429`)이나 일시적 제공업체 장애(`502`, `503`)는 `Retry-After` 헤더를 존중해 백오프 후 재시도해야 합니다.

여기서 놓치기 쉬운 경로가 **HTTP `200` 응답 내부 오류**입니다. 요청이 OpenRouter를 거쳐 업스트림으로 전달된 뒤 중간에 끊기면 HTTP 상태 코드는 `200`이지만 본문 최상위에 `error` 객체가 오거나 `choices[0].finish_reason`이 `"error"`로 설정될 수 있습니다. 클라이언트는 HTTP 상태 코드와 `200` 본문을 아래 순서로 함께 검사해야 합니다.

```mermaid
flowchart TD
    Req["POST /api/v1/chat/completions"] --> HttpCheck{"HTTP 상태 코드"}
    HttpCheck -->|"401 / 402"| Abort["즉시 중단 (abort)"]
    HttpCheck -->|"429 / 502 / 503"| RetryHttp["백오프 재시도 (retry)"]
    HttpCheck -->|"200 OK"| BodyCheck{"본문 error 또는\nfinish_reason == error"}
    BodyCheck -->|"예"| RetryBody["재시도 큐 등록 (retry)"]
    BodyCheck -->|"아니오"| Audit["비용 집계 및 generation 검증 (ok)"]
```

특히 `429` 응답에서는 `error.metadata.provider_name` 유무를 함께 보면 OpenRouter 자체 한도 초과(`openrouter_rate_limit`)인지 특정 업스트림 제공업체의 한도 초과(`upstream_rate_limit`)인지 구분할 수 있습니다. 아래는 `triage_client.py`의 오류 분기 로직입니다.

```python
# triage_client.py — HTTP 200 본문 오류 검사 발췌
if "error" in body and body["error"]:
    return AuditRecord(
        ticket_id=ticket_id, scenario=scenario or "", http_status=status,
        action="retry", error_class="http_200_body_error", retry_after_sec=None,
        generation_id=body.get("id"), model=body.get("model"), provider=body.get("provider"),
        is_byok=False, openrouter_cost_usd=0.0, upstream_cost_usd=0.0,
        effective_cost_usd=0.0, generation_verified=False,
    )

choices = body.get("choices") or []
finish_reason = choices[0].get("finish_reason") if choices else None
if finish_reason == "error":
    return AuditRecord(
        ticket_id=ticket_id, scenario=scenario or "", http_status=status,
        action="retry", error_class="finish_reason_error", retry_after_sec=None,
        generation_id=body.get("id"), model=body.get("model"), provider=body.get("provider"),
        is_byok=False, openrouter_cost_usd=0.0, upstream_cost_usd=0.0,
        effective_cost_usd=0.0, generation_verified=False,
    )
```

```python
# triage_client.py — _classify_http_error 핵심 분기
retry_after_raw = headers.get("Retry-After") if headers else None
retry_after = int(retry_after_raw) if retry_after_raw and retry_after_raw.isdigit() else None

if status == 401:
    action, err_class = "abort", "auth_invalid_key"
elif status == 402:
    action, err_class = "abort", "insufficient_credits"
elif status == 429:
    meta = (err_body.get("error") or {}).get("metadata") or {}
    err_class = "upstream_rate_limit" if meta.get("provider_name") else "openrouter_rate_limit"
    action = "retry"
elif status in (502, 503):
    action, err_class = "retry", f"provider_http_{status}"
else:
    action, err_class = "abort", f"http_{status}"
```

## 로컬 호환 서버로 9가지 시나리오 검증하기

실제 API 키 없이도 클라이언트 분기와 비용 합산 로직이 정확히 동작하는지 검증하기 위해 `http.server.ThreadingHTTPServer` 기반의 로컬 OpenRouter 호환 Mock HTTP 서버(`127.0.0.1` 임시 포트)를 띄우고 `unittest`로 9개 시나리오를 한 번에 실행했습니다. 테스트는 각 티켓 요청 결과를 `audit_log.jsonl`에 한 줄씩 기록한 뒤 합계와 분기 결과를 검증합니다.

```bash
python3 catalog_filter.py
PRINT_TABLE=1 python3 -m unittest -v test_triage_client.py
```

실행 결과 9개 시나리오 모두 의도한 `action`과 `error_class`로 분류되었고, 정상 3건은 `GET /api/v1/generation?id=...` 교차 검증까지 통과했습니다.

| 시나리오 | HTTP | 액션 | 분류 코드 (`error_class`) | OpenRouter 차감 | 실질 총비용 | `generation` 검증 |
| :--- | ---: | :--- | :--- | ---: | ---: | :---: |
| `paid_normal` | `200` | `ok` | `-` | `$0.000182` | `$0.000182` | OK |
| `free_variant` | `200` | `ok` | `-` | `$0.000000` | `$0.000000` | OK |
| `byok_request` | `200` | `ok` | `-` | `$0.000000` | `$0.000245` | OK |
| `err_401` | `401` | `abort` | `auth_invalid_key` | `$0.000000` | `$0.000000` | - |
| `err_402` | `402` | `abort` | `insufficient_credits` | `$0.000000` | `$0.000000` | - |
| `err_429` (`Retry-After: 2`) | `429` | `retry` | `upstream_rate_limit` | `$0.000000` | `$0.000000` | - |
| `err_502` | `502` | `retry` | `provider_http_502` | `$0.000000` | `$0.000000` | - |
| `http_200_error` | `200` | `retry` | `http_200_body_error` | `$0.000000` | `$0.000000` | - |
| `http_200_finish_error` | `200` | `retry` | `finish_reason_error` | `$0.000000` | `$0.000000` | - |

9행 JSONL 로그를 합산하면 `openrouter_billed=$0.000182`, BYOK 업스트림 비용(`$0.000245`)을 포함한 `effective_total=$0.000427`로 분리 집계됩니다. 만약 `usage.cost`만 더했다면 실제 지출의 절반 이상이 누락되었을 것입니다.

![OpenRouter 공개 모델 API 실시간 필터링과 로컬 모의 서버 9개 시나리오 비용·오류 집계 터미널 실행 결과](/assets/images/2026-10-30/openrouter-catalog-cost-audit.webp)
_그림 1. 2026-12-02 실시간 공개 모델 API 필터링 결과(상단)와 로컬 OpenRouter 호환 Mock 서버 9개 시나리오 단위 테스트 및 JSONL 비용 합계(하단)._

## 운영 적용 시 점검 사항

> **주의**: 공개 카탈로그의 모델 수(465개), 제공업체 수(124개), 백만 토큰당 단가는 조회 시점(`2026-12-02`)의 스냅샷입니다. 또한 본문의 `POST /api/v1/chat/completions`와 `GET /api/v1/generation` 테스트는 로컬 Mock 서버에서 수행했으므로, 실제 원격 엔드포인트의 지연 시간이나 스트리밍 중단 빈도는 운영 키를 연결한 스테이징 환경에서 별도로 측정해야 합니다.
{: .prompt-warning }

배치 워커에 바로 적용하기 전에 아래 네 가지를 함께 챙겨두면 운영 중 예기치 않은 과금이나 중단을 줄일 수 있습니다.

1. **입·출력 단가와 변형 접미사 동시 필터링**: `z-ai/glm-5.2`처럼 입력 단가만 낮고 출력 단가가 높은 모델이나 `:batch` 변형이 자동 선택되지 않도록, 카탈로그 필터에 출력 단가 상한과 허용 접미사 규칙을 함께 둡니다.
2. **모델 만료일(`expiration_date`)과 무료 한도 모니터링**: 배포 파이프라인에서 `/api/v1/models`를 주기적으로 조회해 사용 중인 모델의 가격 변동·만료 여부를 점검하고, `:free` 모델을 쓴다면 `GET /api/v1/key`로 잔여 한도를 확인합니다.
3. **스트리밍 응답의 마지막 청크 처리**: 비스트리밍 배치와 달리 `stream: true`를 사용할 때는 `usage` 객체가 마지막 SSE 청크에 실려 오며, 스트림 도중 오류가 나면 HTTP `200` 상태에서 `error` 청크나 `finish_reason: "error"`가 전달됩니다.
4. **사후 감사 조회의 비동기 분리**: 티켓 처리 핫패스에서 매 요청마다 `GET /api/v1/generation?id=...`를 동기 호출하면 지연이 늘어나므로, 운영에서는 `generation_id`만 JSONL에 먼저 적고 정산 잡에서 비동기로 대조하는 편이 안정적입니다.

{% linkpreview "https://openrouter.ai/docs/api/api-reference/models/list-all-models-and-their-properties" %}

{% linkpreview "https://openrouter.ai/docs/cookbook/administration/usage-accounting" %}

{% linkpreview "https://openrouter.ai/docs/api_reference/errors-and-debugging" %}
