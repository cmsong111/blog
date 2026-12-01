---
title: "Promptfoo Echo로 JSON 요약 검사와 종료 코드 확인하기"
description: "Promptfoo의 Echo 공급자에 고정 응답을 넣고, JSON 스키마와 필수 사실 검사가 서로 다른 오류를 잡는지 확인합니다."
date: 2026-12-02 00:30:00 +0900
tags: [ai, structured-output, testing, ci-cd]
alt_url: /en/posts/promptfoo-json-summary-checks/
---

> `breaking_changes: []`는 스키마를 만족해도 Jekyll 4.4.0의 Ruby 최소 버전 변경을 빠뜨립니다. 정상 응답과 두 가지 실패 응답을 만들어 Promptfoo에 넣고, 어떤 검사가 실패하는지와 셸의 종료 코드를 확인했습니다.

> Promptfoo 0.126.0과 Node.js 22.23.3에서 실행했습니다. 이 글의 응답은 Echo 공급자에 전달한 고정 문자열입니다. Promptfoo CLI와 로컬 뷰어는 실제로 실행했습니다.
{: .prompt-info }

## JSON 구조와 원문 사실에 다른 검사 적용하기

[OpenRouter 응답을 JSON Schema로 검증한 예제](/posts/openrouter-json-schema-structured-output/)에서는 모의 HTTP 응답으로 Python의 JSON 검증 동작을 확인했습니다. 이번에는 Jekyll 4.4.0 요약에서 `breaking_changes`의 자료형이 맞아도 필요한 사실이 그 안에 있는지 확인합니다. 원문에 따르면 Ruby 2.7은 최소 지원 버전입니다. 빈 배열이 반환되면 형식 검사를 통과하더라도 호환성 변경을 놓치게 됩니다. [Jekyll 4.4.0 릴리스](https://github.com/jekyll/jekyll/releases/tag/v4.4.0)

[실제 Ollama 프롬프트 비교](/posts/promptfoo-release-summary-eval/)에서는 모델이 Ruby 2.7을 다른 필드에 담았습니다. 이번 검사의 입력은 직접 작성한 정상·실패 응답입니다. 한 가지 조건만 바꾼 JSON을 차례로 통과시켜 어느 assertion이 반응하는지 볼 수 있습니다. [Promptfoo JSON 평가](https://www.promptfoo.dev/docs/guides/evaluate-json/)

## 스키마와 케이스별 조건 쓰기

`summary.schema.json`에서 세 키를 모두 필수로 두고 추가 키는 허용하지 않았습니다. 두 목록은 문자열 배열입니다. 호환성 변경이 없는 릴리스에서도 이 형식을 그대로 쓸 수 있도록 `breaking_changes`에는 최소 원소 개수를 두지 않았습니다.

```json
{
  "type": "object",
  "required": ["version", "features", "breaking_changes"],
  "additionalProperties": false,
  "properties": {
    "version": { "type": "string" },
    "features": { "type": "array", "items": { "type": "string" } },
    "breaking_changes": { "type": "array", "items": { "type": "string" } }
  }
}
```

Promptfoo는 `release-facts.cjs`의 함수를 `(output, context)`로 호출합니다. 함수는 출력을 파싱하고 `context.vars.expected`에 기록한 버전과 기능 키워드를 비교합니다. 아래는 호환성 변경을 검사하는 부분입니다. 이 케이스의 `breakingTerm`은 `Ruby 2.7`입니다. 그 키를 주지 않은 케이스는 빈 배열을 기대합니다. `result(failures)`는 실패 목록을 바탕으로 `{ pass, score, reason }`을 반환합니다. [사용자 정의 검사 반환값](https://www.promptfoo.dev/docs/configuration/expected-outputs/javascript/#external-script)

```javascript
// release-facts.cjs — breaking changes check
const breaking = data?.breaking_changes
if (!Array.isArray(breaking)) {
  failures.push('breaking_changes must be an array')
} else if (expected.breakingTerm) {
  if (!breaking.join(' ').toLowerCase().includes(expected.breakingTerm.toLowerCase())) {
    failures.push(`breaking_changes is missing "${expected.breakingTerm}"`)
  }
} else if (breaking.length !== 0) {
  failures.push('breaking_changes must be empty for this release')
}
```

이 조건은 Ruby 이름과 버전이 정해진 필드에 가까이 나오는지 확인합니다. 예를 들어 `Ruby 2.7`이 들어가도 문장 전체의 의미까지 확인하지는 않습니다. 표현 자유도가 더 큰 요약을 평가할 때는 용어 검사와 별도로 원문을 대조해 판정 기준을 맞춰야 합니다.

## Echo에 정상과 실패 응답 넣기

`echo.yaml`에서는 Echo가 `{{fixture}}`에 들어온 문자열을 그대로 돌려줍니다. `tests`의 각 항목에 `description`과 `vars.fixture`를 둡니다. 정상은 두 검사에 필요한 값이 있는 JSON입니다. 구조 실패용으로는 정상 JSON에 `debug: true`를 넣고, 사실 실패용으로는 `breaking_changes` 값만 `[]`로 바꿨습니다. [Echo 공급자](https://www.promptfoo.dev/docs/providers/echo/)

```yaml
# echo.yaml
prompts:
  - label: Fixed JSON response
    raw: '{{fixture}}'
providers:
  - echo
defaultTest:
  vars:
    expected:
      version: '4.4.0'
      featureTerms: [Liquid, csv, base64, json]
      breakingTerm: 'Ruby 2.7'
  assert:
    - type: is-json
      value: file://summary.schema.json
      metric: JSON schema
    - type: javascript
      value: file://release-facts.cjs
      metric: Release facts
```

| 고정 응답 | JSON 스키마 | 필수 사실 |
| --- | --- | --- |
| 정상 | 통과 | 통과 |
| `debug` 키 추가 | 실패 | 통과 |
| `breaking_changes: []` | 통과 | 실패 |

![Promptfoo Echo 결과표에서 정상 응답과 추가 필드 및 Ruby 요건 누락에 대한 별도 검사 결과가 표시된 화면](/assets/images/2026-12-02/promptfoo-echo-checks.webp)
_그림 1. 실제 Promptfoo 뷰어가 표시한 Echo 모의 평가입니다. 추가 키와 Ruby 요건 누락은 서로 다른 검사에서 실패했습니다._

## 셸에서 CI 단계의 성공과 실패 재현하기

먼저 전체 모의 케이스를 실행하고 JSON 결과를 저장했습니다. 정상만 다시 실행할 때는 설명을 `^Known good$`으로 필터링했습니다. Promptfoo 0.126.0에서 전체 실행은 **1통과·2실패·0오류**, 정상 실행은 **1통과·0실패·0오류**였습니다. [Promptfoo CLI](https://www.promptfoo.dev/docs/usage/command-line/) · [결과 파일 형식](https://www.promptfoo.dev/docs/configuration/outputs/)

```bash
npx --no-install promptfoo eval -c echo.yaml \
  --no-cache --no-table -o echo-results.json

npx --no-install promptfoo eval -c echo.yaml \
  --filter-pattern '^Known good$' --no-cache --no-table --no-write
```

같은 평가를 `set -e`를 켠 로컬 Bash에서 실행했습니다. 정상 케이스만 있는 실행은 `0`을 반환하고 평가 다음 줄을 실행했습니다. 실패를 섞은 실행은 `100`을 반환하면서 그 줄에 도달하기 전에 종료했습니다. CI에 옮길 때는 검사 명령의 종료 상태가 그대로 단계에 전달돼야 합니다. 결과 파일의 `gradingResult.componentResults`에는 검사마다 `pass`와 `reason`이 남습니다. 전체 통과율이 같아도 어느 조건이 실패했는지 이 배열에서 확인할 수 있습니다. [CLI 종료 코드](https://www.promptfoo.dev/docs/usage/command-line/#promptfoo-eval)

![Echo 정상 실행은 종료 상태 0으로 다음 줄을 실행하고 실패 응답이 섞인 실행은 종료 상태 100을 반환한 터미널 출력](/assets/images/2026-12-02/promptfoo-echo-exit.webp)
_그림 2. 로컬 Bash에서 실행한 실제 CLI 출력입니다. 위쪽의 정상 실행에서만 평가 다음 줄이 실행됐습니다._

## 정리

- 애플리케이션이 읽는 자료형은 스키마로, 릴리스 사례마다 요구하는 사실은 별도의 assertion으로 검사합니다.
- 고정 응답은 검사 자체를 검증하는 데 사용합니다. 프롬프트를 변경한 효과는 실제 생성 결과에 같은 검사를 적용해 확인합니다.
- CI에 연결하기 전에 정상·실패 응답으로 종료 상태와 보고서의 실패 사유를 함께 확인합니다.
