---
title: "Promptfoo로 릴리스 노트 요약 프롬프트 비교하기"
description: "같은 입력을 두 프롬프트와 하나의 로컬 모델로 평가하고, Promptfoo 결과표에서 JSON 형식과 원문 누락을 확인합니다."
date: 2026-12-02 00:10:00 +0900
tags: [ai, prompt-engineering, ollama, testing]
alt_url: /en/posts/promptfoo-release-summary-eval/
---

> Jekyll 릴리스 노트 요약에 지시를 더했더니 모델이 Ruby 2.7을 호환성 변경에 넣었지만, 문자열 대신 객체를 반환했습니다. 같은 모델에 두 프롬프트를 보내고 Promptfoo 결과표에서 어디가 달라졌는지 확인했습니다.

> Promptfoo 0.126.0, Node.js 22.23.3, Ollama 0.40.18에서 실행했습니다. `qwen2.5:1.5b`에 로컬 HTTP 요청을 실제로 보냈습니다.
{: .prompt-info }

## 같은 모델에 같은 릴리스 노트 보내기

[TanStack AI로 React에 요약을 표시한 예제](/posts/tanstack-ai-react-streaming/)에서는 SmolLM2가 Ruby 2.7 최소 지원 조건을 빠뜨렸습니다. 이번에는 같은 Jekyll 발췌문을 사용하고, 두 프롬프트 모두 Qwen2.5 1.5B로 평가했습니다. Promptfoo의 `prompts`에 비교할 템플릿을, `providers`에 모델을, `tests`에 입력과 기대값을 둡니다. 결과표에서는 프롬프트마다 한 열이 생기고 테스트 입력마다 한 행이 생깁니다. [Promptfoo 빠른 시작](https://www.promptfoo.dev/docs/getting-started/) · [웹 뷰어](https://www.promptfoo.dev/docs/usage/web-ui/)

입력은 두 개입니다. Jekyll 4.4.0에는 Ruby 최소 버전 변경, Liquid의 강조 줄 선택, `csv`·`base64`·`json` 의존성이 있습니다. 두 번째 입력은 CSV 내보내기만 추가한 가상 1.2.0 릴리스입니다. 이 사례에서는 `breaking_changes`가 비어 있어야 합니다. 두 입력 모두 같은 모델과 같은 검사에 넣었습니다. [Jekyll 4.4.0 릴리스](https://github.com/jekyll/jekyll/releases/tag/v4.4.0)

## 프롬프트만 바꿔서 요청하기

`live.yaml`에서 첫 프롬프트는 JSON 필드와 자료형만 지정합니다. 상세 프롬프트는 원문의 기술 이름과 의존성을 보존하고, 최소 런타임 변경을 `breaking_changes`에 분류하도록 지시합니다. 두 프롬프트 모두 같은 공급자 설정을 쓰고, `{{notes}}`에는 각 테스트의 `vars.notes`가 들어갑니다. [프롬프트 구성](https://www.promptfoo.dev/docs/configuration/prompts/) · [Ollama 공급자](https://www.promptfoo.dev/docs/providers/ollama/)

```yaml
# live.yaml
prompts:
  - label: Short JSON instruction
    raw: |
      Summarize these release notes in a JSON object with version (string),
      features (string array), and breaking_changes (string array).
      {{notes}}
  - label: Required facts and fields
    raw: |
      Return a JSON object with version (string), features (string array),
      and breaking_changes (string array). Copy the exact version.
      Preserve each feature, its technology name, and every dependency name.
      Put minimum runtime version increases in breaking_changes and include
      the runtime name and version. Use [] if the notes say there is no
      breaking change. Use only facts from these notes.
      {{notes}}
providers:
  - id: 'ollama:chat:qwen2.5:1.5b'
    config:
      format: json
      temperature: 0
      seed: 42
      num_predict: 320
```

Ollama 서버를 `127.0.0.1:4432`에서 실행하고 같은 주소에 `qwen2.5:1.5b`를 내려받았습니다. 여기서 `format: json`은 모델 출력을 JSON 형식으로 제한합니다. 필드별 자료형도 제한하려면 모델 옵션에 JSON Schema를 직접 전달할 수 있습니다. 이번에는 JSON 모드를 두 프롬프트에 공통 적용해 두 출력을 같은 조건에서 검증했습니다. [Ollama 모델 태그](https://ollama.com/library/qwen2.5:1.5b) · [Ollama 구조화 출력](https://www.promptfoo.dev/docs/providers/ollama/#structured-outputs)

## JSON 스키마와 필수 사실 함께 검사하기

`defaultTest.assert`에 검사 두 개를 등록했습니다. `is-json`은 필수 키 세 개와 값의 자료형을 확인합니다. JavaScript 검사는 `vars.expected`를 읽어 릴리스 버전, 기능 목록의 필수 표현, 호환성 변경의 유무를 확인합니다. Jekyll에서는 `breaking_changes` 안에 `Ruby 2.7`이 있어야 통과합니다. 아래 두 파일의 핵심은 [JSON 요약에서 빠진 내용 찾기](/posts/promptfoo-json-summary-checks/)에 넣었습니다. [Promptfoo Assertions](https://www.promptfoo.dev/docs/configuration/expected-outputs/)

```yaml
defaultTest:
  assert:
    - type: is-json
      value: file://summary.schema.json
      metric: JSON schema
    - type: javascript
      value: file://release-facts.cjs
      metric: Release facts
```

`tests`에는 `description`과 `vars`를 가진 항목을 두 개 추가합니다. `vars.notes`에는 원문을, `vars.expected`에는 `version`과 `featureTerms`를 넣습니다. Jekyll에는 `breakingTerm: 'Ruby 2.7'`도 넣었습니다. 가상 릴리스는 이 키를 생략해 빈 배열을 요구합니다. Promptfoo를 임시 프로젝트에 `npm install --save-exact promptfoo@0.126.0`으로 설치했습니다. `.promptfoo` 폴더를 만들고 그 경로를 `PROMPTFOO_CONFIG_DIR`에 지정해 평가 이력과 뷰어가 같은 로컬 데이터베이스를 읽도록 했습니다. [구성 참조](https://www.promptfoo.dev/docs/configuration/reference/)

```bash
OLLAMA_BASE_URL=http://127.0.0.1:4432 \
  npx --no-install promptfoo eval -c live.yaml \
  --max-concurrency 1 --no-cache --no-table -o live-results.json

npx --no-install promptfoo view
```

## 실제 요청 네 건을 결과표에서 읽기

Ollama 로그에는 `POST /api/chat` 네 건이 모두 HTTP 200으로 남았습니다. 네 출력 모두 JSON으로 파싱됐고, 평가는 **1통과·3실패·0오류**였습니다. 결과표의 실패 세 건은 모두 응답에 적용한 assertion에서 나왔습니다. 검사 실패가 있어 CLI는 종료 코드 `100`을 반환했습니다. [CLI 종료 코드](https://www.promptfoo.dev/docs/usage/command-line/#promptfoo-eval)

| 입력 | 짧은 프롬프트 | 상세 프롬프트 |
| --- | --- | --- |
| Jekyll 4.4.0 | 스키마 통과. Ruby 2.7을 `features`에 넣고 `breaking_changes`를 비웠습니다. | 런타임을 호환성 변경에 넣었지만 배열 원소가 객체였습니다. 스키마와 필수 사실 검사 모두 실패했습니다. |
| 가상 CSV 내보내기 1.2.0 | `features`에 CSV 내보내기를 넣고 `breaking_changes`를 비워 두 검사 모두 통과했습니다. | 객체 배열을 반환하고 원문에 없는 1.1.0을 호환성 변경에 넣었습니다. 두 검사 모두 실패했습니다. |

![짧은 프롬프트는 Ruby 2.7을 기능 목록에 넣었고 상세 프롬프트는 기능 목록의 첫 원소가 문자열이어야 한다는 오류를 낸 Promptfoo 결과표](/assets/images/2026-12-02/promptfoo-live-comparison.webp)
_그림 1. 실제 Ollama 응답의 검사 결과입니다. Jekyll 행에서 왼쪽은 호환성 변경에 Ruby 2.7이 빠졌고, 오른쪽은 기능 목록의 첫 원소가 문자열이 아니어서 스키마 검사를 통과하지 못했습니다._

내보낸 `live-results.json`에서 전체 응답을 확인했습니다. 상세 프롬프트는 Jekyll의 호환성 변경 객체에서 Ruby와 2.7을 별도 필드의 값으로 반환했고, 가상 CSV 릴리스에는 원문에 없는 1.1.0을 넣었습니다. 사실 검사는 문자열 배열을 전제로 하므로 이때 나온 누락 메시지를 그대로 해석하기 어렵습니다. 먼저 스키마 오류를 보고 응답 객체를 열어 확인했습니다. 반면 짧은 프롬프트의 응답은 형태가 맞았으므로 필수 사실 검사에서 잘못 들어간 필드를 좁힐 수 있었습니다.

## 결과표를 보고 다음 실험 고르기

| 확인하고 싶은 것 | 실행 방법 |
| --- | --- |
| 프롬프트 변경이 생성 결과에 미치는 영향 | 모델과 입력을 고정하고 프롬프트만 바꿔 실행합니다. |
| 검사 코드가 계약 위반을 잡는지 | 고정 응답을 각 검사에 넣고 기대한 판정과 대조합니다. |
| 제품에서 파싱 가능한 형식을 확보할 방법 | 공급자의 스키마 제약을 별도로 시험하고 같은 assertion으로 응답을 검증합니다. |

여기서 관찰한 결과는 한 모델과 입력 두 개에 한정됩니다. 프롬프트를 바꿔 배포하기 전에는 변경이 없는 버전, 호환성을 깨는 버전, 긴 원문을 더 모아 같은 규칙으로 비교할 수 있습니다. 화면의 통과율과 함께 실패 셀의 원문, 응답, 어느 필드가 비었는지를 남겨야 다음 수정이 재현됩니다.
