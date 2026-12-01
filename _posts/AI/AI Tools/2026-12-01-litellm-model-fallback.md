---
title: "LiteLLM에서 기본 모델 재시도와 폴백 순서 확인하기"
description: "모의 상위 서버에서 오류를 반환하고 LiteLLM이 대체 모델을 선택하는 과정을 응답 헤더와 호출 기록에서 확인합니다."
date: 2026-12-01 03:10:00 +0900
tags: [ai, llm, architecture, rest-api]
alt_url: /en/posts/litellm-model-fallback/
---

> 실행 중인 LiteLLM Proxy에 요약을 요청했습니다. 로컬 모의 서버는 기본 경로에서 503을, 대체 경로에서 고정 요약과 HTTP 200을 반환했습니다. 재시도 설정을 바꾸고 상위 서버의 호출 순서와 최종 응답 헤더를 대조했습니다.

> LiteLLM Proxy `v1.111.1`과 Docker Compose에서 HTTP 요청을 실제로 보냈습니다. 기본 경로의 503과 대체 경로의 성공 응답은 같은 로컬 모의 서버에서 만들었습니다. [LiteLLM 릴리스](https://github.com/BerriAI/litellm/releases/tag/v1.111.1)
{: .prompt-info }

## 재시도와 대체 모델 호출이 달라지는 지점

앱은 두 실험 모두 `release-summary`를 요청했습니다. 재시도는 실패한 기본 경로에 한 번 더 요청할 수 있게 합니다. 모델 폴백은 기본 경로에서 응답을 얻지 못했을 때 다른 모델 그룹을 사용하도록 정합니다. 같은 모델 그룹에 배포를 두 개 등록해서 어느 쪽에 보낼지 고르는 부하 분산도 있지만, 이번에는 그룹 이름이 바뀌는 경로를 확인했습니다. [LiteLLM 폴백 설정](https://docs.litellm.ai/docs/proxy/reliability) · [라우팅 전략](https://docs.litellm.ai/docs/routing)

| 필요한 동작 | 확인할 설정 |
| --- | --- |
| 일시적인 오류 뒤 같은 경로에 다시 요청 | `num_retries` 및 오류와 타임아웃 정책 |
| 기본 모델 실패 뒤 다른 모델 그룹 사용 | `fallbacks`와 대체 후보 |
| 같은 모델 그룹의 여러 배포 중 하나 선택 | `routing_strategy`와 모델 그룹의 배포 목록 |

[OpenRouter의 제공업체와 대체 모델 실습](/posts/openrouter-provider-routing-and-model-fallbacks/)에서는 공개 목록에서 제공업체 태그를 찾고 모의 응답에서 최종 모델과 제공업체를 읽었습니다. LiteLLM 뒤에 별도 게이트웨이를 연결하면 두 계층에 재시도가 있을 수 있습니다. 이번에는 모의 상위 서버 하나를 사용해 LiteLLM에서 발생하는 호출만 셌습니다.

## 기본 경로만 503을 반환하게 설정하기

Docker Compose의 `fixture` 서비스에 OpenAI 호환 HTTP 응답을 내는 작은 서버를 띄웠습니다. `POST /primary/v1/chat/completions`는 항상 503과 오류 본문을 반환합니다. `POST /backup/v1/chat/completions`는 같은 Jekyll 4.4.0 입력을 받아 고정된 요약으로 200을 반환합니다. 메인 프록시는 호스트 루프백의 `18476` 포트에만 연결했습니다. [LiteLLM Docker 빠른 시작](https://docs.litellm.ai/docs/proxy/docker_quick_start)

아래는 프록시 설정에서 모델 연결과 라우팅을 정한 부분입니다. `FIXTURE_API_KEY`는 모의 서버로 보내는 환경 변수 값입니다. LiteLLM의 관리자 키는 별도로 설정했습니다. 두 설정을 비교하면서 `num_retries`만 `1`과 `0`으로 바꾸고 케이스마다 프록시를 다시 시작했습니다. `disable_cooldowns`는 테스트에서 이전 실패가 다음 호출에 영향을 주는 변수를 줄이기 위한 설정입니다.

```yaml
model_list:
  - model_name: release-summary
    litellm_params:
      model: openai/fixture-primary
      api_base: http://fixture:8080/primary/v1
      api_key: os.environ/FIXTURE_API_KEY
    model_info:
      id: fixture-primary
  - model_name: release-summary-backup
    litellm_params:
      model: openai/fixture-backup
      api_base: http://fixture:8080/backup/v1
      api_key: os.environ/FIXTURE_API_KEY
    model_info:
      id: fixture-backup

router_settings:
  num_retries: 1
  max_fallbacks: 1
  disable_cooldowns: true
  fallbacks:
    - release-summary: [release-summary-backup]
```

## 클라이언트는 같은 별칭으로 한 번 요청하기

Bash에서 `LITELLM_MASTER_KEY`를 설정한 뒤, 앞서 쓴 공개 릴리스 노트 발췌문을 `release-notes.md`로 저장합니다. 이 격리된 실험에서는 한 번 호출할 때마다 응답 헤더와 JSON을 저장했습니다. 애플리케이션에 키를 배포할 때는 [가상 키에 모델 권한을 설정하는 방식](/posts/litellm-virtual-keys-model-access/)을 사용합니다.

```bash
jq -n --rawfile notes release-notes.md '{
  model: "release-summary",
  messages: [{role: "user", content: ("Summarize these release notes: " + $notes)}],
  stream: false
}' |
  curl --silent --show-error --max-time 30 --dump-header response.headers \
    'http://127.0.0.1:18476/v1/chat/completions' \
    -H 'Content-Type: application/json' \
    -H "Authorization: Bearer ${LITELLM_MASTER_KEY:?}" --data-binary @- > response.json
```

응답에서 최종 모델 그룹과 모델 ID, LiteLLM 버전과 재시도·폴백 헤더를 확인합니다. 이 값은 클라이언트에 반환된 한 응답의 기록입니다. [LiteLLM 응답 헤더](https://docs.litellm.ai/docs/proxy/response_headers)

```bash
awk 'tolower($0) ~ /^http\/|^x-litellm-(attempted-retries|attempted-fallbacks|model-id|model-group|version):/ {
  sub(/\r$/, ""); print
}' response.headers
jq -r '"body.model: \(.model)", "body.content: \(.choices[0].message.content)"' response.json
```

## 응답 헤더와 상위 서버의 호출 순서 대조하기

| 설정 | 모의 상위 서버에서 기록한 요청 순서 | 최종 응답 |
| --- | --- | --- |
| `num_retries: 1` | 기본 503 → 기본 503 → 대체 200 | HTTP 200, `release-summary-backup` |
| `num_retries: 0` | 기본 503 → 대체 200 | HTTP 200, `release-summary-backup` |

두 응답의 `x-litellm-model-id`는 `fixture-backup`이고, `x-litellm-attempted-fallbacks`는 `1`이었습니다. 이번 실행에서 `x-litellm-attempted-retries`는 두 경우 모두 `0`이었습니다. 그런데 상위 서버 기록에는 재시도를 한 케이스에서 기본 경로가 두 번 나타났습니다. 최종 헤더를 보는 것만으로 앞선 기본 경로의 호출 횟수까지 확인하기 어려웠습니다. 그래서 헤더에는 최종 결과를, 상위 로그에는 각 경로가 받은 요청을 대조했습니다.

![LiteLLM 폴백 테스트에서 재시도 설정에 따라 기본 503 호출 횟수가 달라지고 두 경우 모두 대체 경로가 200을 반환한 실행 화면](/assets/images/2026-12-01/litellm-model-fallback.webp)
_그림 1. 두 재시도 설정에서 기록한 모의 상위 서버의 호출 순서와 LiteLLM의 최종 응답 헤더를 실행 출력에서 발췌했습니다._

## 운영에서 모델이 바뀌었을 때 남길 기록

대체 경로가 200을 반환하면 서비스는 답변을 계속 제공할 수 있습니다. 이때 실제로 쓰인 모델 그룹이 무엇인지 남겨야 응답 형식이나 지연이 달라졌을 때 확인할 곳이 생깁니다. 상위 모델이 도구 호출이나 JSON 스키마를 지원해야 한다면 대체 모델도 같은 입력에서 검증합니다. 이 실습에서는 설정이 통제된 로컬 응답으로 순서를 확인했습니다.

- 요청 별칭과 최종 모델 그룹·배포 ID를 함께 기록합니다.
- 호출 횟수가 중요하면 프록시의 최종 헤더와 각 상위 경로의 기록을 함께 봅니다.
- 실제 게이트웨이가 두 겹이면 각 계층의 재시도 횟수와 타임아웃을 함께 확인합니다.
