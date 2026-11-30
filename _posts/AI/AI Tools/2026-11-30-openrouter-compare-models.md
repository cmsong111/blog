---
title: "OpenRouter로 GPT와 Gemini의 릴리스 노트 요약 비교"
description: "OpenRouter의 OpenAI 호환 API에 같은 공개 릴리스 노트를 보내 두 모델의 응답과 토큰 사용량을 확인하고, 비교 결과에서 확인할 항목을 정리합니다."
date: 2026-11-30 12:00:00 +0900
tags: [ai, llm, rest-api, prompt-engineering]
alt_url: /en/posts/openrouter-compare-models/
---

> 공개 릴리스 노트 하나를 OpenRouter로 두 모델에 보냅니다. 입력과 지시는 고정하고 모델 ID만 바꿔, 응답의 정확성부터 토큰 사용량과 종료 사유까지 비교합니다.

> 예제는 Python 3.10 이상과 OpenAI Python SDK 3.60.0을 사용합니다. 모델 카탈로그는 2026년 11월 30일 기준입니다. [SDK 패키지](https://pypi.org/project/openai/3.60.0/)
{: .prompt-info }

## 모델을 바꿔도 같은 요청 코드 쓰기

릴리스 노트를 요약하는 작은 스크립트에서 확인하고 싶은 것은 모델마다 어떤 변경을 남기고 무엇을 놓치는지입니다. OpenRouter의 OpenAI 호환 엔드포인트를 쓰면 한 클라이언트에서 `model`만 바꿔 두 요청을 보낼 수 있습니다. SDK가 요청을 직렬화해 `POST /api/v1/chat/completions`로 보내면 OpenRouter가 모델을 실행할 추론 엔드포인트를 고르고 응답을 돌려줍니다. API 호환성은 요청 형식을 공유한다는 뜻입니다. 제공업체와 모델이 지원하는 기능은 카탈로그에서 확인합니다. [OpenRouter 빠른 시작](https://openrouter.ai/docs/quickstart) · [모델 목록 API](https://openrouter.ai/docs/api/api-reference/models/get-models)

| 상황 | 먼저 고려할 방식 |
| --- | --- |
| 같은 짧은 작업에 여러 모델을 붙여 볼 때 | OpenRouter에 동일한 입력을 보내고 모델별 결과를 기록합니다. |
| 특정 공급자의 기능과 오류 동작에 깊이 의존할 때 | 해당 공급자의 SDK로 직접 연결해 기능과 응답 계약을 관리합니다. |
| 입력의 외부 전송에 제약이 있을 때 | 사용 가능한 추론 환경과 전송 정책부터 확인합니다. |

## API 키와 비교할 입력 준비하기

OpenRouter에서 실습 전용 API 키를 발급합니다. 키에 지출 한도를 설정할 수 있고, 아래 두 모델은 유료이므로 호출 전에 카탈로그에서 요금과 가용성을 확인합니다. 키를 화면에 출력하거나 소스에 적지 않도록 Bash 또는 Zsh에서 비표시 입력으로 받습니다. `MODEL_A`와 `MODEL_B`의 값은 카탈로그에 표시된 모델 ID입니다. [API 키 만들기](https://learn.openrouter.ai/courses/first-request/create-an-api-key) · [GPT-6 Luna](https://openrouter.ai/openai/gpt-6-luna) · [Gemini 3.1 Flash Lite](https://openrouter.ai/google/gemini-3.1-flash-lite)

```bash
python3 -m venv .venv
source .venv/bin/activate
python -m pip install 'openai==3.60.0'

printf 'OpenRouter API key: '
IFS= read -r -s OPENROUTER_API_KEY
printf '\n'
export OPENROUTER_API_KEY
export MODEL_A='openai/gpt-6-luna'
export MODEL_B='google/gemini-3.1-flash-lite'
```

실습 입력은 Jekyll 4.4.0 릴리스 노트에서 세 가지 변경을 골라 다시 쓴 텍스트입니다. 원본을 매번 다운로드하는 대신 파일로 고정하면 두 모델에 같은 내용을 보낼 수 있습니다. 이후에는 원문과 비교해 최소 Ruby 버전, Liquid 하이라이트 기능, 런타임 의존성 세 종류가 요약에 남았는지 확인합니다. [Jekyll 4.4.0 릴리스](https://github.com/jekyll/jekyll/releases/tag/v4.4.0)

```bash
cat > release-notes.md <<'EOF'
Jekyll 4.4.0

The minimum supported Ruby version moved to 2.7.
Projects can select which lines to highlight in a code block through Liquid.
Jekyll now declares csv, base64, and json as runtime gem dependencies.
EOF
```

## Python에서 두 번 호출하기

아래 코드를 같은 디렉터리에 `compare_models.py`로 저장합니다. 두 요청은 메시지와 최대 생성 토큰 수가 같습니다. SDK의 자동 재시도를 끄고 요청별 타임아웃 옵션을 지정해, 한쪽에서 오류가 나더라도 시도한 결과를 한 줄씩 남깁니다. `with_raw_response`로 JSON 본문을 읽으면 공통 응답 필드와 OpenRouter의 `usage.cost`를 함께 확인할 수 있습니다. [Python SDK 재시도·원본 응답](https://pypi.org/project/openai/3.60.0/) · [Chat Completions 요청 형식](https://openrouter.ai/docs/api/api-reference/chat/create-a-chat-completion)

```python
# compare_models.py
import json
import os
from pathlib import Path
from time import perf_counter

from openai import APIError, APIStatusError, OpenAI

api_key = os.environ.get("OPENROUTER_API_KEY")
models = [os.environ.get("MODEL_A"), os.environ.get("MODEL_B")]
if not api_key or not all(models) or models[0] == models[1]:
    raise SystemExit("OPENROUTER_API_KEY와 서로 다른 MODEL_A, MODEL_B를 설정하세요.")

notes = Path("release-notes.md").read_text(encoding="utf-8")
messages = [
    {
        "role": "system",
        "content": "입력에 나온 사실만 사용해 릴리스 노트를 한국어 항목 세 개로 요약하세요.",
    },
    {"role": "user", "content": notes},
]
client = OpenAI(
    base_url="https://openrouter.ai/api/v1",
    api_key=api_key,
    max_retries=0,
    timeout=30.0,
)

failed = False
for model in models:
    started = perf_counter()
    row = {"requested_model": model}
    try:
        response = client.chat.completions.with_raw_response.create(
            model=model, messages=messages, max_completion_tokens=1024,
        )
        payload = response.http_response.json()
        if not isinstance(payload, dict):
            raise ValueError("Expected a JSON object")
    except APIStatusError as exc:
        row.update(
            status="error",
            http_status=exc.status_code,
            retry_after=exc.response.headers.get("Retry-After"),
        )
    except (APIError, ValueError) as exc:
        row.update(status="error", error_type=type(exc).__name__)
    else:
        choice = (payload.get("choices") or [{}])[0]
        message = choice.get("message") or {}
        finish_reason = choice.get("finish_reason")
        summary = message.get("content")
        error = payload.get("error") or choice.get("error")
        complete = (
            finish_reason == "stop"
            and isinstance(summary, str)
            and bool(summary.strip())
            and not message.get("refusal")
        )
        status = "ok" if complete else "incomplete"
        if error or finish_reason == "error":
            status = "error"
        row.update(
            status=status,
            http_status=response.status_code,
            response_model=payload.get("model"),
            generation_id=payload.get("id"),
            finish_reason=finish_reason,
            usage=payload.get("usage"),
            summary=summary,
        )
        if isinstance(error, dict):
            row["error_code"] = error.get("code")

    row["elapsed_seconds"] = round(perf_counter() - started, 3)
    print(json.dumps(row, ensure_ascii=False))
    failed = failed or row["status"] != "ok"

raise SystemExit(1 if failed else 0)
```

## 응답 두 줄에서 비교할 항목

표준 출력은 모델당 JSON 한 줄인 JSON Lines 형식입니다. 두 호출 모두 정상적으로 끝나면 종료 코드는 `0`입니다. 한쪽이라도 실패하거나 요약이 완성되지 않으면 `1`을 반환하며, 정상적으로 받은 다른 모델의 결과도 파일에 남습니다.

```bash
python compare_models.py > results.jsonl
python -m json.tool --json-lines results.jsonl
```

| 확인할 필드 | 읽는 방법 |
| --- | --- |
| `requested_model`, `response_model` | 요청한 모델과 응답에 기록된 모델을 비교합니다. `generation_id`는 OpenRouter의 요청 기록과 대조할 때 사용합니다. |
| `status`, `finish_reason`, `summary` | 요약이 끝났는지 보고 원문과 대조합니다. `length`면 토큰 한도 때문에 중간에 끊긴 출력일 수 있습니다. |
| `usage.prompt_tokens`, `usage.completion_tokens` | 모델별 입력·출력 토큰 수를 확인합니다. 같은 텍스트도 토크나이저가 다르면 입력 토큰 수가 달라질 수 있습니다. |
| `usage.cost`, `elapsed_seconds` | 응답에 기록된 비용(크레딧)과 스크립트에서 측정한 경과 시간을 읽습니다. 연결과 응답 수신도 시간에 포함됩니다. |

OpenRouter는 사용량을 정상 응답에 자동으로 포함합니다. `usage`를 받지 못한 경우를 사용량이나 비용이 0인 경우와 구분합니다. 요약에 새로 등장한 변경은 원문을 확인하고 판단합니다. 예를 들어 Ruby 2.7은 **최소 지원 버전**이며, Jekyll 4.4.0의 모든 실행 환경이 Ruby 2.7에 고정된다는 뜻은 아닙니다. 단 한 번의 경과 시간은 연결과 제공업체 상태의 영향을 받으므로 한 요청의 기록으로 남깁니다. [사용량 집계](https://openrouter.ai/docs/cookbook/administration/usage-accounting)

## 오류가 나면 먼저 확인할 곳

`http_status`가 `401`이면 키를, `402`이면 크레딧 상태를 확인합니다. `retry_after`가 있으면 그 값만큼 기다린 뒤 다시 시도합니다. HTTP 상태가 `200`이어도 최상위 `error`나 선택지 안의 `error`가 있으면 실패로 기록합니다. 요약이 비어 있거나 종료 사유가 `length`면 비교표에서 별도로 표시합니다. [OpenRouter 오류 처리](https://openrouter.ai/docs/api_reference/errors-and-debugging)

- 같은 원문 파일과 같은 메시지가 두 모델에 전달됐는지 확인합니다.
- 요약에 세 가지 변경이 남았는지, 원문에 없는 사실이 추가됐는지 확인합니다.
- 모델 ID, 종료 사유, 토큰과 비용을 함께 남깁니다. 시간이나 품질 차이를 일반화하려면 입력을 늘리고 측정 조건을 고정합니다.

같은 모델 ID로 여러 추론 제공업체를 고르거나, 장애 시 다른 모델로 넘어가게 하는 설정도 있습니다. 제공업체를 고르는 조건과 모델이 바뀌는 조건은 [OpenRouter의 제공업체 라우팅과 모델 폴백](/posts/openrouter-provider-routing-and-model-fallbacks/)에서 요청 단위로 확인합니다.
