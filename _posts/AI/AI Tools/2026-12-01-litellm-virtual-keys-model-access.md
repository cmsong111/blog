---
title: "LiteLLM 가상 키로 앱마다 호출할 모델 제한하기"
description: "같은 LiteLLM Proxy에서 두 가상 키에 모델 별칭을 다르게 허용하고, Jekyll 릴리스 노트 요청의 허용과 거부를 확인합니다."
date: 2026-12-01 03:00:00 +0900
tags: [ai, llm, docker, rest-api]
alt_url: /en/posts/litellm-virtual-keys-model-access/
---

> LiteLLM Proxy에 연결한 앱 두 개에 가상 키를 따로 발급했습니다. 같은 로컬 모델을 가리키는 별칭이라도, 키에 허용한 이름에 따라 모델 목록과 요청 결과가 달라졌습니다.

> LiteLLM Proxy `v1.111.1`, PostgreSQL 17, Ollama 0.40.18, Bash, curl 8.7.1, jq 1.7.1 환경에서 확인했습니다. 모델은 로컬의 `smollm2:135m-instruct-q4_K_M`입니다. [LiteLLM 릴리스](https://github.com/BerriAI/litellm/releases/tag/v1.111.1) · [Ollama 연동](https://docs.litellm.ai/docs/providers/ollama)
{: .prompt-info }

## 같은 게이트웨이에서 앱마다 모델을 제한하기

[OpenRouter에 요약 요청을 보낸 실습](/posts/openrouter-compare-models/)에서는 한 앱이 API 키로 모델을 직접 호출했습니다. 요약 앱과 검토 앱을 같이 운영하면 앱마다 쓸 수 있는 모델을 정하고 싶어집니다. LiteLLM Proxy는 앱이 보낸 가상 키에 연결된 모델 목록을 확인합니다. 이 목록에는 앱에서 요청하는 `model_name`이 들어갑니다. 서버가 상위 추론 서비스에 보낼 모델 ID는 프록시 설정의 `litellm_params.model`에 둡니다. [LiteLLM 가상 키](https://docs.litellm.ai/docs/proxy/virtual_keys) · [모델 설정](https://docs.litellm.ai/docs/proxy/configs)

| 필요한 것 | 선택 |
| --- | --- |
| 앱 하나에서 공급자의 API 호출 | 공급자 API를 직접 호출합니다. |
| 공통 엔드포인트에서 앱마다 다른 모델 권한 | LiteLLM Proxy에서 별칭을 만들고 앱마다 가상 키를 발급합니다. |
| 여러 앱에서 팀 단위 정책을 공유 | 팀이 사용할 모델과 키의 상속 범위를 함께 정합니다. |

## 모델 하나를 두 별칭으로 등록하기

Docker Compose로 프록시와 PostgreSQL을 띄웠습니다. PostgreSQL 연결은 `DATABASE_URL`로 전달하고 프록시 포트는 호스트의 `127.0.0.1:4419`에 연결했습니다. Ollama는 호스트의 포트 `4418`에서 실행했습니다. 아래 `api_base`는 Docker Desktop의 컨테이너에서 호스트의 Ollama로 접근하는 주소입니다. 다른 배포 환경에서는 프록시에서 연결할 수 있는 Ollama 주소를 사용합니다. [LiteLLM Docker 빠른 시작](https://docs.litellm.ai/docs/proxy/docker_quick_start) · [Ollama 공급자 설정](https://docs.litellm.ai/docs/providers/ollama)

실습 설정 중 권한 확인에 쓴 두 별칭입니다. 두 요청이 같은 Ollama 모델에 도착하도록 구성해, 실험에서 바뀌는 항목을 모델 별칭과 키로 좁혔습니다.

```yaml
model_list:
  - model_name: release-summary
    litellm_params:
      model: ollama_chat/smollm2:135m-instruct-q4_K_M
      api_base: http://host.docker.internal:4418
  - model_name: release-review
    litellm_params:
      model: ollama_chat/smollm2:135m-instruct-q4_K_M
      api_base: http://host.docker.internal:4418
```

## 앱별 가상 키에 허용할 모델 넣기

Bash에서 `GATEWAY`는 `http://127.0.0.1:4419`로 두고, `LITELLM_MASTER_KEY`에는 프록시에 설정한 관리자 키를 넣습니다. 같은 세션에서 `set -o pipefail`를 켜면 파이프라인 중간에 실패한 명령의 종료 코드를 확인할 수 있습니다. 아래 요청은 가상 키 생성 응답의 `.key`만 변수에 담습니다. 관리자 키는 발급할 때 쓰고, 각 앱에는 해당 앱의 가상 키를 전달합니다. 실습 키는 `duration: "1h"`로 발급했습니다. [가상 키 발급 API](https://docs.litellm.ai/docs/proxy/virtual_keys)

```bash
issue_key() {
  local alias=$1
  shift
  jq -nc --arg alias "$alias" --args \
    '{key_alias: $alias, models: $ARGS.positional, duration: "1h"}' "$@" |
    curl -fsS "$GATEWAY/key/generate" \
      -H "Authorization: Bearer ${LITELLM_MASTER_KEY:?}" \
      -H 'Content-Type: application/json' --data-binary @- |
    jq -er '.key'
}

READER_KEY=$(issue_key reader-app release-summary)
REVIEWER_KEY=$(issue_key reviewer-app release-summary release-review)
```

`models` 값은 프록시가 노출하는 이름입니다. `reader-app`은 `release-summary`만, `reviewer-app`은 `release-summary`와 `release-review`를 허용합니다. 실제 모델이 같아도 두 이름의 접근 권한은 키별로 다르게 설정할 수 있습니다.

## 모델 목록과 호출 결과를 같은 키로 비교하기

입력은 앞서 사용한 공개 Jekyll 4.4.0 릴리스 노트 발췌문을 `release-notes.md`로 저장해 썼습니다. `list_models`는 키로 보이는 이름을 읽습니다. `ask`는 같은 파일과 메시지에서 `model`만 바꾸고, 응답 본문은 세 번째 인자의 파일에 저장합니다. 상태 코드는 표준 출력에 남기므로 403 응답도 본문과 함께 확인할 수 있습니다. [Jekyll 4.4.0 릴리스](https://github.com/jekyll/jekyll/releases/tag/v4.4.0) · [LiteLLM 클라이언트 설정](https://docs.litellm.ai/docs/proxy/client_setup/overview)

```bash
list_models() {
  curl -fsS "$GATEWAY/v1/models" -H "Authorization: Bearer $1" |
    jq -r '[.data[].id] | sort | join(", ")'
}

ask() {
  jq -nc --arg model "$2" --rawfile notes release-notes.md '{
    model: $model,
    messages: [{role:"user", content: ("Summarize in one sentence:\n\n" + $notes)}],
    temperature: 0, max_tokens: 96
  }' |
    curl -sS "$GATEWAY/v1/chat/completions" \
      -H "Authorization: Bearer $1" -H 'Content-Type: application/json' \
      --data-binary @- -o "$3" -w '%{http_code}\n'
}
```

`list_models "$READER_KEY"`에는 `release-summary`만 나왔습니다. `list_models "$REVIEWER_KEY"`에는 두 별칭이 모두 표시됐습니다. 같은 키로 실제 요약까지 요청해 목록과 호출 결과를 대조했습니다.

| 키 | 요청한 모델 별칭 | 실제 응답 |
| --- | --- | --- |
| `reader-app` | `release-summary` | HTTP 200, 요약 텍스트 |
| `reader-app` | `release-review` | HTTP 403, `key_model_access_denied` |
| `reviewer-app` | `release-review` | HTTP 200, 요약 텍스트 |

`ask "$READER_KEY" release-review reader-review.json`으로 보낸 요청은 403이었습니다. 같은 별칭에 `REVIEWER_KEY`를 사용하니 200을 받았습니다. 거부 응답은 `jq -r '.error.type' reader-review.json`으로 확인했습니다. 검증에 쓴 출력에서는 키와 응답 본문을 제외하고, 목록과 HTTP 상태만 남겼습니다.

![LiteLLM 모델 목록에서 앱 키별 별칭과 같은 release-review 요청의 HTTP 403 및 200 결과가 보이는 터미널](/assets/images/2026-12-01/litellm-virtual-key-access.webp)
_그림 1. 로컬 LiteLLM Proxy에서 조회한 모델 목록과 HTTP 상태입니다. 200 응답 두 건은 Ollama가 생성했고, 403은 프록시가 반환했습니다._

## 앱 키를 바꿀 때 함께 확인할 항목

모델 별칭을 변경하면 앱에서 보내는 `model`과 가상 키의 `models` 값을 함께 확인합니다. 여러 팀이 게이트웨이를 공유한다면 키가 속한 팀의 정책도 적용 범위에 포함됩니다. 이번 테스트는 모델 접근 권한을 검증했습니다. 예산과 요청 한도는 다른 설정에 해당합니다. [키가 상속하는 정책](https://docs.litellm.ai/docs/proxy/virtual_keys#what-a-key-inherits-from-its-owner) · [예산과 호출 제한](https://docs.litellm.ai/docs/proxy/users)

- 앱에 가상 키를 배포하고 관리자 키는 운영자가 관리합니다.
- 같은 앱 키로 `GET /v1/models`와 허용·거부 요청을 직접 확인합니다.
- 교체한 키를 배포한 뒤에는 이전 키를 폐기하고, 앱 키의 만료 시간과 관리 책임을 기록합니다.
