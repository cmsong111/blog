---
title: "OpenRouter 구조화 응답을 Python과 JSON 스키마로 검증하기"
description: "Jekyll 릴리스 노트를 예로 OpenRouter에 JSON 스키마를 보내고, 생성이 잘린 경우와 JSON 문법 오류, 필수 필드 누락을 Python에서 구분합니다."
date: 2026-11-30 16:00:00 +0900
tags: [ai, llm, structured-output, json-schema]
alt_url: /en/posts/openrouter-json-schema-structured-output/
---

> OpenRouter에 JSON 스키마를 보내도 응답을 그대로 저장하기 전에 확인할 것이 있습니다. Jekyll 릴리스 노트 요약을 예로, 생성이 중간에 멈춘 경우와 필수 필드가 빠진 경우를 Python에서 구분합니다.

> Python 3.14.7, OpenAI Python SDK 3.60.0, jsonschema 4.26.0에서 본문의 코드를 모의 HTTP 응답으로 실행했습니다. 실제 HTTP 조회는 2026년 12월 1일 공개 엔드포인트 목록을 읽은 요청입니다. GPT-6 Luna의 구조화 출력 지원은 그 목록에서 확인했습니다. [OpenAI Python SDK](https://pypi.org/project/openai/3.60.0/) · [jsonschema 패키지](https://pypi.org/project/jsonschema/4.26.0/)
{: .prompt-info }

## 요약을 프로그램에서 읽을 때 필요한 형식

[OpenRouter로 릴리스 노트를 요약한 실습](/posts/openrouter-compare-models/)에서는 결과를 사람이 읽었습니다. 이번에는 프로그램에서 호환성 변경을 따로 꺼낼 수 있게 `version`을 문자열로, `features`와 `breaking_changes`를 문자열 배열로 정했습니다. 해당 변경이 없으면 키는 남겨 두고 값에 빈 배열을 씁니다. 이렇게 하면 읽는 쪽에서 변경이 없는 경우와 필요한 키를 받지 못한 경우를 구분할 수 있습니다. [Jekyll 4.4.0 릴리스](https://github.com/jekyll/jekyll/releases/tag/v4.4.0)

| 필요한 결과 | 요청 형식 |
| --- | --- |
| 사람이 읽을 요약 | 자유 형식 텍스트 |
| 키가 유동적인 JSON 객체 | `response_format.type: json_object` |
| 고정된 키와 타입 | `response_format.type: json_schema`와 애플리케이션 검증 |

Chat Completions의 바깥 HTTP 응답도 JSON입니다. 그 안의 `choices[0].message.content`는 모델이 생성한 문자열입니다. 스키마를 적용할 대상은 이 문자열을 다시 파싱한 값입니다. [OpenRouter 구조화 출력](https://openrouter.ai/docs/guides/features/structured-outputs) · [Chat Completions API](https://openrouter.ai/docs/api/api-reference/chat/create-a-chat-completion)

## 공개 목록에서 구조화 출력 지원 확인하기

GPT-6 Luna의 공개 응답에서 `tag=openai`인 엔드포인트의 `supported_parameters`에 `response_format`과 `structured_outputs`가 있는 것을 확인했습니다. 이 목록으로 해당 기능을 지원하는 후보를 찾을 수 있습니다. 특정 요청이 이 엔드포인트에 도착했는지나, 어떤 응답을 받았는지는 인증된 호출의 결과에서 확인해야 합니다. `provider.require_parameters: true`를 쓰면 요청 파라미터를 지원하는 엔드포인트로 후보를 좁힐 수 있습니다. [GPT-6 Luna 공개 엔드포인트 응답](https://openrouter.ai/api/v1/models/openai/gpt-6-luna/endpoints) · [제공업체 라우팅](https://openrouter.ai/docs/guides/routing/provider-selection)

## 같은 스키마를 요청과 검증에 쓰기

OpenAI Python SDK의 `OpenAI` 클라이언트에 `base_url`로 `https://openrouter.ai/api/v1`을 지정하고, 키는 환경 변수에서 읽습니다. 테스트에서는 자동 재시도를 껐습니다. `messages`에는 Jekyll 릴리스 노트 발췌문과 버전을 유지하고 호환성이 깨지는 변경을 `breaking_changes`에 분류하라는 지시를 담았습니다. 아래 블록은 이 클라이언트와 메시지를 준비한 위치에 이어 붙입니다. 예제 모델 호출에는 크레딧이 사용될 수 있습니다. [OpenRouter 빠른 시작](https://openrouter.ai/docs/quickstart) · [GPT-6 Luna 모델 정보](https://openrouter.ai/openai/gpt-6-luna)

```python
from jsonschema import Draft202012Validator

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
validator = Draft202012Validator(SCHEMA)

response = client.chat.completions.with_raw_response.create(
    model="openai/gpt-6-luna",
    messages=messages,
    response_format={
        "type": "json_schema",
        "json_schema": {"name": "release_summary", "strict": True, "schema": SCHEMA},
    },
    extra_body={"provider": {"require_parameters": True}},
    max_completion_tokens=1024,
)
```

`strict: true`로 스키마 적용을 요청합니다. 세 필드는 `required`에 넣고, `additionalProperties: false`로 정의에 없는 필드를 허용하지 않습니다. 응답을 읽을 때도 같은 사전을 `Draft202012Validator`에 넘깁니다. 제공업체별로 지원 키워드가 다를 수 있으므로 출력 계약을 확장할 때는 사용할 모델에서 확인합니다. [JSON Schema 객체 규칙](https://json-schema.org/understanding-json-schema/reference/object) · [jsonschema 검증 API](https://python-jsonschema.readthedocs.io/en/stable/validate/)

## 파싱하기 전에 종료 사유 읽기

먼저 응답의 최상위 오류와 첫 선택지 오류를 살핍니다. 그다음 생성이 `stop`으로 끝났는지, 메시지에 거절이나 빈 텍스트가 있는지 확인합니다. 요청에서 HTTP 오류가 반환되면 SDK가 `APIStatusError`를 올립니다. 아래 블록은 정상 HTTP 응답의 본문을 처리하는 부분입니다. [OpenRouter 오류 형식](https://openrouter.ai/docs/api_reference/errors-and-debugging)

```python
import json

def parse_completion(body):
    if not isinstance(body, dict) or body.get("error"):
        raise ValueError("Invalid or failed completion response")

    choices = body.get("choices")
    if not isinstance(choices, list) or not choices or not isinstance(choices[0], dict):
        raise ValueError("No valid completion choice")
    choice = choices[0]
    if choice.get("error"):
        raise ValueError("Provider error in completion choice")

    reason = choice.get("finish_reason")
    if reason != "stop":
        raise ValueError(f"Completion finished with {reason}")
    message = choice.get("message")
    if not isinstance(message, dict) or message.get("refusal"):
        raise ValueError("Missing message or model refusal")

    content = message.get("content")
    if not isinstance(content, str) or not content.strip():
        raise ValueError("No text content to parse")
    summary = json.loads(content)
    validator.validate(summary)
    return summary

summary = parse_completion(response.http_response.json())
```

## 모의 응답으로 확인한 실패와 실제 검증 범위

GPT-6 Luna 생성 요청은 OpenAI SDK로 구성하고 로컬 모의 HTTP 응답으로 검증했습니다. 전송된 요청에 `response_format`과 `require_parameters`가 담겼는지 확인하고, 응답은 아래처럼 바꿔 처리 결과를 비교했습니다.

| 모의 응답 | 실행 결과 |
| --- | --- |
| `stop`과 세 필드에 맞는 JSON | 객체 반환 |
| JSON은 온전해 보이지만 `finish_reason=length` | 파싱 전에 `ValueError` |
| `stop`으로 끝났으나 모델 출력의 JSON 문법이 잘못됨 | `JSONDecodeError` |
| `breaking_changes` 누락 또는 `features`에 숫자 포함 | `ValidationError` |
| 스키마를 지켰지만 버전이 `4.5.0` | 객체 반환. 원문 버전 검사에서 걸러야 합니다. |

스키마가 확인하는 대상은 키와 타입입니다. 원문에서 확인한 버전은 `4.4.0`이고, Ruby 최소 지원 버전이 올라간 변경은 기존 설치에 영향을 줄 수 있습니다. 버전 일치와 호환성 변경 분류는 원문을 기준으로 별도로 검증합니다. 파싱 실패를 기록할 때는 HTTP 본문을 처음 읽는 단계와 모델이 생성한 문자열을 읽는 단계의 위치도 함께 남깁니다. 두 단계에서 같은 `JSONDecodeError`가 나올 수 있습니다. [대체 모델을 구성하는 요청](/posts/openrouter-provider-routing-and-model-fallbacks/)이라면 후보마다 스키마 지원 여부와 반환 결과를 확인합니다.

- HTTP 오류, 정상 응답 안의 오류, 모델 출력의 JSON 문법 오류를 따로 기록합니다.
- 종료 사유가 `length`이면 결과를 저장하기 전에 출력 한도와 요청 조건을 봅니다.
- 필드 검증을 통과한 뒤에는 버전과 주요 사실이 입력과 맞는지 확인합니다.

