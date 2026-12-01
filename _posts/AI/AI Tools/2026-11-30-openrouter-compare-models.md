---
title: "OpenRouter에서 응답 모델과 토큰 사용량 확인하기"
description: "브라우저에서 보낸 OpenRouter 무료 요청의 모델·제공업체·토큰·비용을 읽고, Python의 오류 처리와 결과 기록은 모의 응답으로 확인합니다."
date: 2026-11-30 12:00:00 +0900
tags: [ai, llm, rest-api, prompt-engineering]
alt_url: /en/posts/openrouter-compare-models/
---

> `openrouter/free`로 요청을 보내면 코드에 적은 모델 ID와 응답에 찍힌 모델 ID가 다를 수 있습니다. 브라우저로 Jekyll 릴리스 노트를 요약한 요청의 로그에서 모델과 토큰 사용량을 확인했습니다. Python 예제는 모의 응답으로 결과 기록을 검증했습니다.

> Python 3.14.7과 OpenAI Python SDK 3.60.0에서 본문의 응답 처리 코드를 모의 HTTP 응답으로 실행했습니다. 실제 무료 요청 로그는 별도의 브라우저 요약 실습에서 캡처했습니다. [OpenAI Python SDK](https://pypi.org/project/openai/3.60.0/)
{: .prompt-info }

## 요청에 넣은 ID와 응답에 찍힌 모델

OpenRouter의 OpenAI 호환 API에 `model: "openrouter/free"`를 보내면, OpenRouter가 요청을 처리할 수 있는 무료 모델을 고릅니다. 응답의 `model`에는 실제로 선택된 모델이, `provider`에는 추론을 실행한 제공업체가 기록됩니다. 같은 모델을 여러 제공업체가 실행할 수도 있어서, 모델 이름과 제공업체는 따로 보는 편이 좋습니다. [무료 모델 라우터](https://openrouter.ai/docs/guides/routing/routers/free-router) · [OpenRouter 응답 읽기](https://learn.openrouter.ai/courses/first-request/read-the-response)

| 확인하려는 것 | 요청 방식 |
| --- | --- |
| API 키와 요청 형식이 동작하는지 | `openrouter/free`로 한 번 요약하고 실제 모델과 사용량을 읽습니다. |
| 같은 입력에 대한 두 모델의 응답 차이 | 구체적인 모델 ID 두 개를 고르고 메시지와 출력 토큰 상한을 맞춥니다. |
| 같은 모델을 어느 제공업체가 실행했는지 | `model`을 고정하고 응답의 `provider`나 생성 기록을 확인합니다. |

## 무료 요청에 보낼 입력 준비하기

OpenRouter API 키가 필요합니다. 가상 환경을 만든 뒤 같은 Bash 또는 Zsh 세션에서 키를 입력합니다. 입력하는 동안 키는 화면에 표시되지 않습니다. 무료 라우터도 요청 한도가 있으므로, 여러 번 실행할 때는 현재 한도를 확인합니다. [API 키 만들기](https://learn.openrouter.ai/courses/first-request/create-an-api-key) · [OpenRouter 요청 한도](https://openrouter.ai/docs/api_reference/limits)

```bash
python3 -m venv .venv
source .venv/bin/activate
python -m pip install 'openai==3.60.0'

printf 'OpenRouter API key: '
IFS= read -r -s OPENROUTER_API_KEY
printf '\n'
export OPENROUTER_API_KEY
```

아래 텍스트를 `release-notes.md`로 저장합니다. Jekyll 4.4.0 공개 릴리스 노트에서 세 가지 변경을 발췌해 요약 입력을 고정했습니다. 이 파일을 그대로 쓰면 모델을 바꿀 때도 같은 내용을 보낼 수 있습니다. [Jekyll 4.4.0 릴리스](https://github.com/jekyll/jekyll/releases/tag/v4.4.0)

```text
Jekyll 4.4.0

The minimum supported Ruby version moved to 2.7.
Projects can select which lines to highlight in a code block through Liquid.
Jekyll now declares csv, base64, and json as runtime gem dependencies.
```

## Python에서 요청별로 결과 한 줄 남기기

아래 두 블록을 순서대로 같은 디렉터리의 `compare_models.py`에 넣습니다. 첫 블록은 클라이언트와 공통 메시지를 준비합니다. 자동 재시도를 끄면 어떤 요청이 실패했는지 결과에서 바로 확인할 수 있습니다.

```python
import json
import os
import sys
from pathlib import Path

from openai import APIError, APIStatusError, OpenAI

client = OpenAI(
    base_url="https://openrouter.ai/api/v1",
    api_key=os.environ["OPENROUTER_API_KEY"],
    max_retries=0,
    timeout=30.0,
)
notes = Path("release-notes.md").read_text(encoding="utf-8")
messages = [
    {"role": "system", "content": "입력에 나온 사실만 사용해 릴리스 노트를 항목 세 개로 요약하세요."},
    {"role": "user", "content": notes},
]
```

둘째 블록은 응답 JSON에서 실제 모델과 사용량을 꺼냅니다. HTTP 상태가 200이어도 본문이나 첫 선택지에 오류가 있을 수 있으므로 먼저 확인합니다. `choices[0]`과 `message`는 객체인지 확인한 뒤 읽습니다. 잘린 응답, 빈 요약, 거절은 `incomplete`로, 잘못된 응답 구조는 `error`로 남깁니다. [Chat Completions 요청 형식](https://openrouter.ai/docs/api/api-reference/chat/create-a-chat-completion) · [OpenRouter 오류 처리](https://openrouter.ai/docs/api_reference/errors-and-debugging)

```python
def read_reply(data):
    if not isinstance(data, dict):
        raise ValueError("Expected a response object")

    row = {
        "response_model": data.get("model"),
        "provider": data.get("provider"),
        "generation_id": data.get("id"),
        "usage": data.get("usage"),
    }
    if data.get("error"):
        return dict(row, status="error", error_type="response_error")

    choices = data.get("choices")
    if not isinstance(choices, list) or not choices or not isinstance(choices[0], dict):
        raise ValueError("Expected an object in choices[0]")

    choice = choices[0]
    reason = choice.get("finish_reason")
    if choice.get("error") or reason == "error":
        return dict(row, status="error", finish_reason=reason, error_type="choice_error")

    message = choice.get("message")
    if not isinstance(message, dict):
        raise ValueError("Expected a message object")

    summary = message.get("content")
    has_text = isinstance(summary, str) and bool(summary.strip())
    status = "ok" if reason == "stop" and has_text and not message.get("refusal") else "incomplete"
    return dict(row, status=status, finish_reason=reason, summary=summary)


failed = False
for model in sys.argv[1:] or ["openrouter/free"]:
    row = {"requested_model": model, "status": "error"}
    try:
        response = client.chat.completions.with_raw_response.create(
            model=model, messages=messages, max_completion_tokens=1024,
        )
        row["http_status"] = response.status_code
        row.update(read_reply(response.http_response.json()))
    except APIStatusError as exc:
        row.update(http_status=exc.status_code, retry_after=exc.response.headers.get("Retry-After"))
    except (APIError, ValueError) as exc:
        row["error_type"] = type(exc).__name__

    print(json.dumps(row, ensure_ascii=False))
    failed = failed or row["status"] != "ok"

raise SystemExit(1 if failed else 0)
```

인자 없이 실행하면 `openrouter/free`에 한 번 요청합니다. 출력 파일은 요청마다 JSON 객체 한 줄을 담습니다. 오류나 미완료 응답이 있으면 종료 코드가 `1`이고, 출력 파일은 그대로 읽을 수 있습니다.

```bash
python compare_models.py > results.jsonl
python -m json.tool --json-lines results.jsonl
```

## 실제 요청 로그에서 모델과 비용 확인하기

[브라우저에서 릴리스 노트를 실시간으로 요약한 실습](/posts/vercel-ai-sdk-openrouter-streaming/)에서도 같은 Jekyll 발췌문과 `openrouter/free`를 썼습니다. 2026년 12월 1일 00:12(한국 시간) OpenRouter 로그에 **Particle-1 (free)**와 **Particle AI**가 표시됐습니다. 이 요청의 입력은 196토큰, 출력은 190토큰, 비용은 US$0.00이었습니다. 모델과 사용량은 실행마다 달라질 수 있습니다.

![OpenRouter 무료 요청 로그에 Particle-1과 Particle AI, 입력 196토큰과 출력 190토큰, US$0.00이 표시된 화면](/assets/images/2026-12-01/openrouter-free-request-log.webp)
_그림 1. 브라우저 요약 실습에서 `openrouter/free`로 보낸 요청 한 건의 실제 OpenRouter 로그입니다._

| 결과 필드 | 읽는 방법 |
| --- | --- |
| `requested_model`, `response_model`, `provider` | 코드에서 보낸 ID와 실제 모델·제공업체를 대조합니다. |
| `generation_id` | OpenRouter에서 같은 요청을 찾을 때 사용합니다. |
| `usage.prompt_tokens`, `usage.completion_tokens`, `usage.cost` | 입력·출력 토큰과 청구된 크레딧을 읽습니다. `usage.cost`가 빠져 있으면 응답만으로는 비용을 알 수 없습니다. |
| `finish_reason`, `summary` | 종료 사유와 요약을 함께 봅니다. `length`라면 출력 토큰 한도에 도달한 결과입니다. |

같은 원문을 보내도 모델마다 토크나이저가 달라 토큰 수가 달라질 수 있습니다. 비용을 살펴볼 때는 요청마다 응답 모델과 사용량을 함께 기록합니다. [OpenRouter 사용량 집계](https://openrouter.ai/docs/cookbook/administration/usage-accounting)

## 두 모델을 비교할 때 같은 조건 맞추기

두 모델을 비교할 때는 [모델 카탈로그](https://openrouter.ai/models)에서 현재 사용 가능한 ID와 요금을 확인한 뒤, 아래 값 두 개를 바꿔 실행합니다. 유료 모델 ID를 넘기면 크레딧이 사용될 수 있습니다. 본문의 코드는 요청마다 같은 메시지와 `max_completion_tokens`를 사용합니다.

```bash
python compare_models.py 'FIRST_MODEL_ID' 'SECOND_MODEL_ID' > results.jsonl
```

모의 HTTP 테스트에서 첫 응답을 `{"choices":[null]}`로 바꿨습니다. 첫 줄에는 `status=error`와 `error_type=ValueError`가 기록됐고, 두 번째 모델의 정상 응답은 다음 줄에 남았습니다. 같은 방식으로 HTTP 200의 본문 오류, 요청 한도 초과, 잘린 출력, 거절도 확인했습니다. 두 모델을 비교하는 Python 실행에는 모의 응답을 사용했습니다. 위 콘솔 캡처는 별도의 브라우저 실습에서 보낸 실제 요청 한 건의 기록입니다.

두 요약이 정상이라면 원문에 대조합니다. Ruby 2.7은 최소 지원 버전입니다. Liquid의 강조 줄 선택과 `csv`·`base64`·`json` 세 의존성도 요약에 남았는지 확인합니다. `401`은 키, `402`는 크레딧과 예산, `429`는 요청 한도부터 확인합니다. `Retry-After`가 있으면 서버가 안내한 시점 이후에 재시도합니다. [오류별 대응](https://openrouter.ai/docs/api_reference/errors-and-debugging)

모델 하나를 고정한 채 어느 추론 제공업체가 응답하는지 보고 싶다면 [OpenRouter의 제공업체 라우팅과 모델 폴백](/posts/openrouter-provider-routing-and-model-fallbacks/)에서 요청 설정과 생성 기록을 대조할 수 있습니다.
