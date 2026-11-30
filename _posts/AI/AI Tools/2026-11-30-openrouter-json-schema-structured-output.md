---
title: "OpenRouter 응답을 JSON 스키마로 검증하기"
description: "Jekyll 릴리스 노트를 OpenRouter의 구조화 출력으로 변환합니다. 요청에 JSON 스키마를 넣고 Python에서 잘린 출력과 필드가 누락된 응답을 검증합니다."
date: 2026-11-30 16:00:00 +0900
tags: [ai, llm, structured-output, json-schema]
alt_url: /en/posts/openrouter-json-schema-structured-output/
---

> Jekyll 4.4.0 릴리스 노트를 `version`, `features`, `breaking_changes`가 있는 JSON으로 변환합니다. OpenRouter에 스키마를 보내고, Python에서 잘린 응답과 필드 누락을 구별합니다.

> 예제는 Python 3.10 이상, OpenAI Python SDK 3.60.0, jsonschema 4.26.0을 사용합니다. [OpenAI Python SDK](https://pypi.org/project/openai/3.60.0/) · [jsonschema 패키지](https://pypi.org/project/jsonschema/4.26.0/)
{: .prompt-info }

## 요약을 프로그램 입력으로 받기

[두 모델을 비교한 실습](/posts/openrouter-compare-models/)에서는 사람이 요약을 읽고 빠진 변경점을 찾았습니다. 프로그램에서 받아 쓰려면 호환성을 깨뜨리는 변경을 따로 꺼낼 수 있어야 합니다. 여기서는 `version`을 문자열로, 일반 변경을 담는 `features`와 호환성 변경을 담는 `breaking_changes`를 문자열 배열로 정합니다. 해당 항목이 없으면 빈 배열을 사용합니다.

| 응답을 쓸 곳 | 선택 |
| --- | --- |
| 사람이 화면에서 읽는 요약 | 자유 형식 텍스트 |
| 호출마다 키 구성이 달라도 되는 JSON 객체 | `response_format.type: json_object` |
| 고정된 키와 타입을 읽는 앱 | `response_format.type: json_schema`와 앱의 스키마 검증 |

`json_object`는 JSON 형식을 요청합니다. 세 필드의 존재와 타입까지 지정하려면 `json_schema`에 출력 계약을 넣습니다. Chat Completions의 외부 응답과 그 안의 모델 출력은 구분합니다. HTTP 본문을 JSON으로 읽은 후, `choices[0].message.content`에 있는 모델 출력 문자열을 다시 파싱합니다. 스키마는 이 두 번째 값에 적용합니다. [OpenRouter 구조화 출력](https://openrouter.ai/docs/guides/features/structured-outputs) · [Chat Completions API](https://openrouter.ai/docs/api/api-reference/chat/create-a-chat-completion)

## 입력과 모델 준비하기

실습에는 1편에서 재구성한 Jekyll 릴리스 노트를 그대로 씁니다. 아래 명령으로 독립된 실습 디렉터리에서도 같은 파일을 만들 수 있습니다. [Jekyll 4.4.0 릴리스](https://github.com/jekyll/jekyll/releases/tag/v4.4.0)

```bash
python3 -m venv .venv
source .venv/bin/activate
python -m pip install 'openai==3.60.0' 'jsonschema==4.26.0'

cat > release-notes.md <<'EOF'
Jekyll 4.4.0

The minimum supported Ruby version moved to 2.7.
Projects can select which lines to highlight in a code block through Liquid.
Jekyll now declares csv, base64, and json as runtime gem dependencies.
EOF
```

2026년 11월 30일 기준으로, 1편의 `openai/gpt-6-luna` 공개 엔드포인트 목록에서 `supported_parameters`에 `structured_outputs`가 있는 것을 확인할 수 있습니다. 코드의 `provider.require_parameters: true`는 요청 파라미터를 지원하는 엔드포인트로 후보를 좁힙니다. `strict: true`는 제공업체에 스키마 적용을 요청하며, 강제 범위와 지원 키워드는 엔드포인트마다 다를 수 있습니다. [GPT-6 Luna 엔드포인트](https://openrouter.ai/api/v1/models/openai/gpt-6-luna/endpoints) · [제공업체 라우팅](https://openrouter.ai/docs/guides/routing/provider-selection)

## 한 스키마로 요청하고 검증하기

아래 코드를 `structured_release_notes.py`로 저장합니다. 세 필드는 `required`로 지정하고, `additionalProperties: false`로 정의에 없는 필드를 거부합니다. 같은 스키마를 요청의 `response_format`과 로컬의 `Draft202012Validator`에 전달합니다. 앱에서 키와 타입을 바꾸면 요청 계약도 함께 바뀝니다. [JSON Schema 객체 규칙](https://json-schema.org/understanding-json-schema/reference/object) · [jsonschema 검증 API](https://python-jsonschema.readthedocs.io/en/stable/validate/)

```python
# structured_release_notes.py
import json
import os
from pathlib import Path

from jsonschema import Draft202012Validator, ValidationError

SCHEMA = {
    "type": "object",
    "properties": {
        "version": {"type": "string"},
        "features": {"type": "array", "items": {"type": "string"}},
        "breaking_changes": {"type": "array", "items": {"type": "string"}},
    },
    "required": ["version", "features", "breaking_changes"],
    "additionalProperties": False,
}
VALIDATOR = Draft202012Validator(SCHEMA)


def parse_completion(body):
    if not isinstance(body, dict):
        raise ValueError("Expected an object in the API response body")
    if body.get("error"):
        raise ValueError("Provider error in the completion body")

    choices = body.get("choices")
    if not isinstance(choices, list) or not choices or not isinstance(choices[0], dict):
        raise ValueError("No valid completion choice")

    choice = choices[0]
    if choice.get("error"):
        raise ValueError("Provider error inside the completion choice")

    message = choice.get("message")
    if isinstance(message, dict) and message.get("refusal"):
        raise ValueError("The model refused the request")

    reason = choice.get("finish_reason")
    if reason != "stop":
        raise ValueError(f"Completion ended with finish_reason={reason}")

    content = message.get("content") if isinstance(message, dict) else None
    if not isinstance(content, str) or not content.strip():
        raise ValueError("No text content to parse")

    summary = json.loads(content)
    VALIDATOR.validate(summary)
    return summary


def main():
    from openai import APIError, APIStatusError, OpenAI

    api_key = os.environ.get("OPENROUTER_API_KEY")
    if not api_key:
        raise SystemExit("Set OPENROUTER_API_KEY before sending a request.")

    notes = Path("release-notes.md").read_text(encoding="utf-8")
    with OpenAI(
        base_url="https://openrouter.ai/api/v1",
        api_key=api_key,
        timeout=30.0,
        max_retries=0,
    ) as client:
        try:
            response = client.chat.completions.with_raw_response.create(
                model="openai/gpt-6-luna",
                messages=[
                    {
                        "role": "system",
                        "content": (
                            "입력에 있는 사실만 한국어로 정리하세요. "
                            "버전을 그대로 기록하고 기존 설치를 깨뜨릴 수 있는 변경은 "
                            "breaking_changes에, 다른 변경은 features에 넣으세요. "
                            "변경이 없는 배열은 비워 두세요."
                        ),
                    },
                    {"role": "user", "content": notes},
                ],
                response_format={
                    "type": "json_schema",
                    "json_schema": {
                        "name": "release_summary",
                        "strict": True,
                        "schema": SCHEMA,
                    },
                },
                extra_body={"provider": {"require_parameters": True}},
                max_completion_tokens=1024,
            )
            try:
                body = response.http_response.json()
            except ValueError:
                raise ValueError("Invalid JSON in the API response body") from None
            summary = parse_completion(body)
        except APIStatusError as exc:
            raise SystemExit(f"HTTP error {exc.status_code}") from None
        except APIError as exc:
            raise SystemExit(type(exc).__name__) from None
        except json.JSONDecodeError as exc:
            raise SystemExit(
                f"Invalid JSON in model output at line {exc.lineno}, column {exc.colno}"
            ) from None
        except ValidationError as exc:
            raise SystemExit(
                f"Schema validation failed at {exc.json_path}: {exc.validator}"
            ) from None
        except ValueError as exc:
            raise SystemExit(str(exc)) from None

    print(json.dumps(summary, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
```

실제 요청은 키를 준비한 뒤 아래 명령으로 보냅니다. 예제 모델 호출에는 크레딧이 사용될 수 있습니다. 검증을 통과한 JSON은 표준 출력에 표시되고, 오류가 나면 명령이 0이 아닌 코드로 종료합니다. [GPT-6 Luna 모델 정보](https://openrouter.ai/openai/gpt-6-luna)

```bash
printf 'OpenRouter API key: '
IFS= read -r -s OPENROUTER_API_KEY
printf '\n'
export OPENROUTER_API_KEY
python structured_release_notes.py
```

## 응답이 멈춘 단계 확인하기

| 받은 응답 | 처리 |
| --- | --- |
| HTTP 오류 또는 본문 안의 공급자 오류 | 전송이나 생성 실패로 처리합니다. HTTP 200에도 최상위나 선택지의 `error`가 올 수 있습니다. |
| 거절, 빈 내용, `finish_reason=length` | 파싱 전에 중단합니다. 토큰 한도 때문에 끝나지 않은 출력은 조각이 JSON처럼 보여도 저장하지 않습니다. |
| HTTP 본문을 JSON으로 읽을 수 없음 | API 응답 형식 오류로 처리합니다. |
| `stop`으로 끝났지만 모델 출력의 JSON 문법이 잘못됨 | 모델 출력의 줄과 열을 기록합니다. |
| 모델 출력의 필수 키나 타입이 스키마와 다름 | 실패한 필드 경로와 규칙을 기록합니다. |

`finish_reason=stop`은 생성을 끝냈다는 신호입니다. 코드에서는 선택지에 오류나 거절이 있는지 확인한 뒤, 결과를 JSON으로 읽고 스키마를 적용합니다. 실패가 반복되면 종료 사유, 응답 ID, 응답 모델과 스키마 버전을 기록해 어느 단계에서 멈췄는지 비교할 수 있습니다. [OpenRouter 오류 형식](https://openrouter.ai/docs/api_reference/errors-and-debugging) · [OpenAI 구조화 출력의 거절 응답](https://developers.openai.com/api/docs/guides/structured-outputs)

## 로컬 응답으로 정상과 실패 재현하기

아래 테스트는 직접 만든 응답을 검증 함수에 전달합니다. 키나 외부 호출은 필요 없습니다. 정상 결과가 통과하는지 확인한 뒤, 토큰 한도로 잘린 응답과 잘못된 JSON을 비교합니다. 필수 키 누락, 추가 키, 배열 항목의 타입 오류도 각각 검증합니다.

```bash
python - <<'PY'
import json

from jsonschema import ValidationError

from structured_release_notes import parse_completion

valid = {
    "version": "4.4.0",
    "features": [
        "Select the lines to highlight in a code block through Liquid.",
        "Declare csv, base64, and json as runtime gem dependencies.",
    ],
    "breaking_changes": ["Raise the minimum supported Ruby version to 2.7."],
}


def completion(text, reason="stop"):
    return {"choices": [{"finish_reason": reason, "message": {"content": text}}]}


assert parse_completion(completion(json.dumps(valid))) == valid

cases = [
    ("token limit", completion('{"version":', "length"), ValueError),
    ("invalid JSON", completion('{"version":'), json.JSONDecodeError),
    ("missing field", completion('{"version":"4.4.0","features":[]}'), ValidationError),
    ("extra field", completion(json.dumps(dict(valid, confidence=0.9))), ValidationError),
    ("wrong item type", completion(json.dumps(dict(valid, features=[42]))), ValidationError),
]
for name, body, expected in cases:
    try:
        parse_completion(body)
    except expected as exc:
        assert type(exc) is expected, name
        print(f"{name}: {type(exc).__name__}")
    else:
        raise AssertionError(f"Expected failure: {name}")

wrong = {**valid, "version": "4.5.0"}
assert parse_completion(completion(json.dumps(wrong)))["version"] != valid["version"]
print("Schema check passed. Source version check failed.")
PY
```

마지막의 `4.5.0`은 문자열이라 스키마를 통과하지만 입력의 버전은 `4.4.0`입니다. 같은 이유로 최소 지원 Ruby 버전이 2.7로 올라갔다는 사실이 `features`에 들어가도 배열 타입은 올바릅니다. 이 예제에서는 Ruby 2.7보다 낮은 버전에서 실행하던 환경이 영향을 받으므로 `breaking_changes`에 두는 편이 적절합니다.

- 버전을 이미 알고 있다면 기대 값과 일치하는지 별도로 확인합니다.
- 호환성 변경은 릴리스 노트와 대조하거나, 정답을 붙인 입력으로 분류를 평가합니다.
- [라우팅에 대체 모델을 추가할 때](/posts/openrouter-provider-routing-and-model-fallbacks/)는 후보마다 구조화 출력 지원과 같은 스키마의 검증 결과를 확인합니다.

