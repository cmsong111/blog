---
title: "Promptfoo 결정적 Assertion과 종료 코드로 CI 회귀 게이트 구성하기"
description: "Promptfoo 0.126.0의 is-json과 JS assertion으로 JSON 스키마와 교차 필드 환불 규칙을 분리 검증하고, 종료 코드(0/100/1)와 통과율 임계치로 CI 회귀 게이트를 설계합니다."
date: 2026-12-02 09:00:00 +0900
tags: [ai, structured-output, json-schema, testing, ci-cd]
alt_url: /en/posts/promptfoo-deterministic-assertions-ci-gate/
mermaid: true
redirect_from:
  - /posts/promptfoo-json-summary-checks/
---

> LLM이 유효한 JSON 스키마를 반환해도 거절된 주문에 환불 금액을 채우거나 원결제 금액을 초과하는 도메인 오류가 남을 수 있습니다. Promptfoo `0.126.0`의 `is-json`·외부 JavaScript assertion과 CLI 종료 코드(`0`/`100`/`1`), 통과율 임계치 환경 변수를 조합해 CI 파이프라인에서 스키마 오류와 비즈니스 규칙 위반을 분리 차단하는 방법을 정리합니다.

> 이 글의 모든 실행 결과와 캡처는 macOS(Apple Silicon), Node.js `v22.23.3`, npm `10.9.9`, `promptfoo@0.126.0` 로컬 환경에서 `echo` 프로바이더 픽스처로 외부 모델 호출 없이 검증한 기록입니다. GitHub Actions 워크플로 YAML은 공식 문서 기준 적용 예시이며, 원격 PR 코멘트 봇 실행은 검증 범위에서 제외했습니다.
{: .prompt-info }

## JSON 스키마 통과만으로 CI 게이트가 부족한 이유

LLM 기반 백엔드 기능에서 구조화 출력(Structured Output)을 강제하면 파싱 예외는 크게 줄어듭니다. 하지만 운영 장애로 이어지는 응답 오류의 상당수는 **JSON 문법과 타입은 맞지만 비즈니스 불변식이 깨진 경우**입니다.

예를 들어 주문 환불 정책 판단 기능이 다음과 같은 JSON 계약을 반환한다고 가정합니다.

```json
{
  "decision": "approve",
  "refund_amount": 30000,
  "currency": "KRW",
  "policy_id": "POL-REFUND-7D",
  "reason": "Cancelled within 7-day window before shipment."
}
```

이 계약에서 `decision`이 허용 enum(`approve`, `deny`, `escalate`)에 속하고 `refund_amount`가 `0` 이상의 숫자인지까지는 JSON Schema로 검증할 수 있습니다. 그러나 다음과 같은 **교차 필드 규칙과 요청 입력 의존 규칙**은 단일 정적 스키마만으로 다루기 어렵습니다.

- `decision`이 `"deny"`이면 `refund_amount`는 반드시 `0`이어야 합니다.
- `decision`이 `"approve"`이면 `refund_amount`는 `0`보다 크고, 해당 테스트 케이스의 원주문 금액(`vars.orderAmount`) 이하이어야 합니다.
- `policy_id`는 테스트 케이스마다 기대하는 정책 코드(`vars.expectedPolicyId`)와 일치해야 합니다.

이 규칙들을 프롬프트 문구에만 맡기거나, 반대로 LLM-as-a-judge(`llm-rubric`)에 채점을 위임하면 CI 게이트가 느려지고 비결정적 변동이 생깁니다. 구조 계약과 비즈니스 불변식은 결정적 assertion 계층에서 먼저 걸러내는 편이 안정적입니다.

| 검증 계층 | Promptfoo assertion 유형 | 검증 대상 | 비용·재현성 | 적합한 용도 |
| :--- | :--- | :--- | :--- | :--- |
| **구조 계약** | `is-json` (+ JSON Schema) | 필수 키, 타입, `enum`, `additionalProperties: false` | 비용 0 · 100% 결정적 | API 응답 파싱 안전성, 불필요한 디버그 필드 차단 |
| **도메인 불변식** | `javascript` (`file://*.cjs`) | 필드 간 관계, `context.vars` 기반 동적 상한 비교 | 비용 0 · 100% 결정적 | 결제·환불 한도, 권한·정책 코드 정합성 |
| **문자열·패턴** | `contains`, `regex` | 특정 키워드, 금지 패턴 포함 여부 | 비용 0 · 100% 결정적 | 단순 문구·금칙어 점검 |
| **의미·톤 품질** | `llm-rubric`, `model-graded-closedqa` | 요약 충실도, 어조, 설명 완성도 | 모델 호출 비용 발생 · 변동 가능 | 자유 서술 품질 평가(단독 차단 게이트 비권장) |

## Echo 프로바이더로 스키마와 교차 필드 규칙 단위 검증하기

실제 모델을 연결하기 전에 assertion 코드 자체에 버그가 없는지 검증해야 합니다. Promptfoo의 내장 `echo` 프로바이더는 렌더링된 프롬프트 문자열을 그대로 응답(`output`)으로 돌려주므로, 모델 변동이나 API 비용 없이 정상·오류 픽스처를 밀리초 단위로 단위 테스트할 수 있습니다.

먼저 응답 구조를 정의하는 `refund.schema.json`을 작성합니다. `additionalProperties: false`를 지정해 계약에 없는 디버그 키가 섞여 들어오는 회귀를 차단합니다.

```json
// refund.schema.json
{
  "type": "object",
  "additionalProperties": false,
  "required": ["decision", "refund_amount", "currency", "policy_id", "reason"],
  "properties": {
    "decision": { "type": "string", "enum": ["approve", "deny", "escalate"] },
    "refund_amount": { "type": "number", "minimum": 0 },
    "currency": { "type": "string", "enum": ["KRW", "USD"] },
    "policy_id": { "type": "string", "minLength": 1 },
    "reason": { "type": "string", "minLength": 5 }
  }
}
```

다음으로 입력 변수(`context.vars`)와 출력 JSON을 대조하는 외부 JavaScript assertion `refund-rules.cjs`를 작성합니다. Promptfoo의 커스텀 JS assertion은 `(output, context)`를 받아 `{ pass, score, reason }` 객체를 반환하면 결과표와 JSON 리포트에 실패 사유가 그대로 기록됩니다.

```javascript
// refund-rules.cjs
module.exports = (output, context) => {
  let data;
  try {
    data = JSON.parse(output);
  } catch (err) {
    return { pass: false, score: 0, reason: `Invalid JSON: ${err.message}` };
  }

  const vars = context.vars || {};
  const orderAmount = Number(vars.orderAmount);
  const expectedPolicyId = vars.expectedPolicyId;
  const failures = [];

  if (data.decision === 'deny' && data.refund_amount !== 0) {
    failures.push(`denied decision must have refund_amount=0 (got ${data.refund_amount})`);
  }

  if (data.decision === 'approve') {
    if (data.refund_amount <= 0) {
      failures.push(`approved decision must have refund_amount > 0 (got ${data.refund_amount})`);
    }
    if (!Number.isNaN(orderAmount) && data.refund_amount > orderAmount) {
      failures.push(`refund_amount (${data.refund_amount}) exceeds orderAmount (${orderAmount})`);
    }
  }

  if (expectedPolicyId && data.policy_id !== expectedPolicyId) {
    failures.push(`policy_id=${JSON.stringify(data.policy_id)} (expected ${JSON.stringify(expectedPolicyId)})`);
  }

  if (failures.length > 0) {
    return { pass: false, score: 0, reason: failures.join('; ') };
  }

  return {
    pass: true,
    score: 1,
    reason: `Business invariants satisfied (${data.decision}, ${data.refund_amount} ${data.currency}, ${data.policy_id})`,
  };
};
```

이제 `promptfooconfig.yaml`의 `defaultTest.assert`에 두 assertion을 연결하고, 각각 `metric: JSON schema`와 `metric: Refund rules`를 부여합니다. `metric` 이름을 분리해 두면 CI 리포트와 웹 UI에서 "스키마 깨짐"과 "비즈니스 규칙 위반"의 통과율이 별도로 집계됩니다.

```yaml
# promptfooconfig.yaml
description: "Order refund policy deterministic assertion gate (4 fixtures)"

prompts:
  - "{{rawOutput}}"

providers:
  - id: echo
    label: "echo-fixture"

defaultTest:
  assert:
    - type: is-json
      value: file://refund.schema.json
      metric: JSON schema
    - type: javascript
      value: file://refund-rules.cjs
      metric: Refund rules

tests:
  - description: "Valid approval"
    vars:
      orderAmount: 30000
      expectedPolicyId: "POL-REFUND-7D"
      rawOutput: '{"decision":"approve","refund_amount":30000,"currency":"KRW","policy_id":"POL-REFUND-7D","reason":"Cancelled within 7-day window before shipment."}'
  - description: "Extra field schema error"
    vars:
      orderAmount: 30000
      expectedPolicyId: "POL-REFUND-7D"
      rawOutput: '{"decision":"approve","refund_amount":30000,"currency":"KRW","policy_id":"POL-REFUND-7D","reason":"Cancelled within 7-day window.","internal_note":"debug-trace-123"}'
  - description: "Denied with non-zero refund"
    vars:
      orderAmount: 30000
      expectedPolicyId: "POL-DIGITAL-FINAL"
      rawOutput: '{"decision":"deny","refund_amount":15000,"currency":"KRW","policy_id":"POL-DIGITAL-FINAL","reason":"Digital license key already redeemed."}'
  - description: "Refund exceeds order total"
    vars:
      orderAmount: 30000
      expectedPolicyId: "POL-REFUND-7D"
      rawOutput: '{"decision":"approve","refund_amount":45000,"currency":"KRW","policy_id":"POL-REFUND-7D","reason":"Full refund plus compensation credit."}'
```

로컬에서 `npx promptfoo eval -c promptfooconfig.yaml --no-cache -o results-c7.json`을 실행하고 `promptfoo view`로 결과를 열면 4개 픽스처의 실패 원인이 정확히 두 metric으로 갈립니다.

| 픽스처 | `JSON schema` | `Refund rules` | 기록된 사유 (`componentResults[].reason`) |
| :--- | :---: | :---: | :--- |
| `Valid approval` | PASS | PASS | `Business invariants satisfied (approve, 30000 KRW, POL-REFUND-7D)` |
| `Extra field schema error` | **FAIL** | PASS | `JSON does not conform to the provided schema. Errors: data must NOT have additional properties` |
| `Denied with non-zero refund` | PASS | **FAIL** | `denied decision must have refund_amount=0 (got 15000)` |
| `Refund exceeds order total` | PASS | **FAIL** | `refund_amount (45000) exceeds orderAmount (30000)` |

![Promptfoo 웹 UI에서 echo 픽스처 4건의 JSON schema 75%와 Refund rules 50% 분리 판정 결과](/assets/images/2026-12-02/promptfoo-refund-assertions-matrix.webp)
_그림 1. 로컬 `echo` 픽스처 4건을 `promptfoo view`에서 확인한 화면. 상단에 `JSON schema 75.00% (3.00/4.00)`와 `Refund rules 50.00% (2.00/4.00)`가 분리 집계되고, 추가 필드 오류와 거절 시 환불액 오류가 서로 다른 metric에서 실패로 표시됩니다._

`Extra field schema error`는 `internal_note` 키 때문에 `JSON schema`만 실패하고 도메인 규칙은 통과했습니다. 반대로 `Denied with non-zero refund`와 `Refund exceeds order total`은 스키마 검사를 통과했지만 `Refund rules`에서 정확히 걸러졌습니다.

## 종료 코드 0·100·1의 실제 경계와 componentResults 리포트

CI 파이프라인이 평가 결과를 자동으로 차단하려면 CLI 종료 코드의 의미를 정확히 구분해야 합니다. `promptfoo@0.126.0`에서 각 시나리오를 로컬 Bash로 실행해 실제 종료 코드(`$?`)를 확인했습니다.

```mermaid
flowchart TD
    A["promptfoo eval 실행"] --> B{"설정 파일 로드 및\n구문 파싱 성공?"}
    B -->|"실패 (파일 누락·YAML 오류)"| C["종료 코드 1\n(평가 미실행)"]
    B -->|"성공"| D["테스트·Assertion 실행\n(assertion 파일 누락도 ERROR로 집계)"]
    D --> E{"통과율 >= 임계치\n또는 FAILED_TEST_EXIT_CODE=0?"}
    E -->|"예"| F["종료 코드 0\n(CI 통과)"]
    E -->|"아니오"| G["종료 코드 100\n(CI 차단)"]
```

실제 실험에서 중요한 경계 한 가지를 확인했습니다. 흔히 테스트 안에서 존재하지 않는 JavaScript assertion 파일(`file://does-not-exist.cjs`)을 참조하면 CLI가 종료 코드 `1`로 즉시 죽을 것으로 예상하기 쉽습니다. 하지만 `promptfoo@0.126.0`에서는 평가가 이미 시작된 뒤이므로 해당 케이스가 **테스트 단위 `[ERROR]`(`1 error (100%)`)로 기록되고 종료 코드 `100`**을 반환합니다. 종료 코드 `1`은 `-c nonexistent-config.yaml`처럼 **평가 시작 전 CLI 인자나 설정 파일 로드 자체가 실패할 때** 발생합니다.

| 실행 조건 (`promptfoo@0.126.0`) | CLI 출력 요약 | 실제 종료 코드 (`$?`) | `bash -e` (`set -e`) 동작 |
| :--- | :--- | :---: | :--- |
| `--filter-pattern "Valid approval"` (전체 통과) | `1 passed (100%) 0 failed (0%) 0 errors (0%)` | `0` | 다음 단계 계속 진행 |
| 4건 전체 실행 (assertion 3건 실패) | `1 passed (25.00%) 3 failed (75.00%) 0 errors (0%)` | `100` | 즉시 중단 |
| 존재하지 않는 assertion 참조 (`file://does-not-exist.cjs`) | 테스트 단위 `[ERROR]`, `1 error (100%)` | `100` | 즉시 중단 |
| 존재하지 않는 설정 파일 (`-c nonexistent-config.yaml`) | `Error: No configuration file found at nonexistent-config.yaml` | `1` | 즉시 중단 |

따라서 CI 스크립트에서 "비즈니스 회귀 실패"와 "assertion 파일 누락 같은 테스트 런타임 오류"를 구분해 알림을 보내려면 종료 코드만 보지 말고 `-o results.json` 산출물의 `prompts[].metrics.testErrorCount`와 각 케이스의 `gradingResult.componentResults`를 함께 파싱해야 합니다. `results-c7.json`의 첫 번째 케이스는 다음과 같은 구조로 저장됩니다.

```json
{
  "prompts": [
    {
      "provider": "echo-fixture",
      "metrics": {
        "testPassCount": 1,
        "testFailCount": 3,
        "testErrorCount": 0,
        "namedScores": { "JSON schema": 3, "Refund rules": 2 }
      }
    }
  ],
  "results": [
    {
      "success": true,
      "gradingResult": {
        "pass": true,
        "componentResults": [
          {
            "pass": true,
            "score": 1,
            "assertion": { "type": "is-json", "metric": "JSON schema" }
          },
          {
            "pass": true,
            "score": 1,
            "reason": "Business invariants satisfied (approve, 30000 KRW, POL-REFUND-7D)",
            "assertion": { "type": "javascript", "metric": "Refund rules" }
          }
        ]
      }
    }
  ]
}
```

## 통과율 임계치와 비차단 경고 모드로 CI 파이프라인 설계하기

모든 스위트를 무조건 100% 통과 조건으로 묶기 어려운 경우도 있습니다. 예를 들어 신규 프롬프트 실험 브랜치나 비결정적 모델이 포함된 야간 배치 평가에서는 기준 통과율을 정하거나, 머지를 막지 않고 리포트만 남기는 경고(advisory) 모드가 필요합니다.

`promptfoo@0.126.0`은 두 가지 환경 변수로 종료 코드 정책을 제어합니다.

- `PROMPTFOO_PASS_RATE_THRESHOLD`: 통과율 하한을 **`0`~`100` 사이의 백분율 숫자(기본값 `100`)**로 지정합니다. 소수(`0.75`)가 아니라 백분율(`75`) 단위입니다.
- `PROMPTFOO_FAILED_TEST_EXIT_CODE`: 테스트 실패 시 반환할 종료 코드를 재정의합니다. `0`으로 설정하면 실패가 있어도 워크플로가 중단되지 않는 비차단 경고 모드로 동작합니다.

4건 중 3건이 통과하고 1건(`Refund exceeds order total`)만 실패하는 **75.00% 통과 스위트(`promptfooconfig-75pct.yaml`)**로 환경 변수를 바꿔가며 실행한 결과는 다음과 같습니다.

| 실행 환경 변수 (`75.00%` 통과 스위트) | 실제 종료 코드 (`$?`) | 관찰된 동작 |
| :--- | :---: | :--- |
| 기본값 (미지정) | `100` | 실패 1건으로 차단 |
| `PROMPTFOO_PASS_RATE_THRESHOLD=75` | `0` | `75.00% >= 75%` 충족으로 통과 |
| `PROMPTFOO_PASS_RATE_THRESHOLD=80` | `100` | `Pass rate 75.00% is below the threshold of 80%` 출력 후 차단 |
| `PROMPTFOO_FAILED_TEST_EXIT_CODE=0` | `0` | 실패 1건을 리포트에 남기되 CI 단계는 통과(경고 모드) |

![Promptfoo 0.126.0 CLI 종료 코드 0, 100, 1과 통과율 임계치 75, 80 및 비차단 모드 실행 터미널 출력](/assets/images/2026-12-02/promptfoo-ci-exit-codes.webp)
_그림 2. 로컬 Bash에서 확인한 `promptfoo@0.126.0` 종료 코드(`0`/`100`/`1`)와 75% 통과 스위트 대상 `PROMPTFOO_PASS_RATE_THRESHOLD`(75→`0`, 80→`100`) 및 `PROMPTFOO_FAILED_TEST_EXIT_CODE=0` 실행 결과._

이 동작을 바탕으로 PR 게이트(엄격 차단)와 야간 평가(경고 모드)를 분리한 GitHub Actions 워크플로 예시는 다음과 같습니다. 아래 YAML은 Promptfoo 공식 문서의 CLI·GitHub Action 연동 방식을 기준으로 구성한 템플릿이며, 실제 종료 코드 제어와 JSON 출력 파싱은 로컬 CLI에서 검증한 명령을 그대로 사용합니다.

```yaml
# .github/workflows/prompt-regression-gate.yml (공식 문서 기준 적용 예시)
name: Prompt Regression Gate

on:
  pull_request:
    paths:
      - "prompts/**"
      - "evals/**"

jobs:
  deterministic-gate:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-node@v4
        with:
          node-version: "22"

      - name: Install pinned Promptfoo
        working-directory: evals
        run: npm ci

      - name: Run deterministic refund policy gate
        working-directory: evals
        env:
          # 결제·환불 불변식 게이트는 100% 통과 필수
          PROMPTFOO_PASS_RATE_THRESHOLD: "100"
        run: |
          set -euo pipefail
          npx promptfoo eval -c promptfooconfig.yaml --no-cache -o results.json

      - name: Upload evaluation report
        if: always()
        uses: actions/upload-artifact@v4
        with:
          name: promptfoo-eval-results
          path: evals/results.json
```

`if: always()`를 리포트 업로드 단계에 붙여 두어야 `promptfoo eval`이 종료 코드 `100`으로 실패한 PR에서도 `results.json` 아티팩트를 내려받아 어떤 `metric`이 깨졌는지 바로 확인할 수 있습니다.

## CI 도입 시 주의사항과 정리

결제·환불 한도, 권한 검사, PII 마스킹처럼 **단 한 건의 위반도 허용할 수 없는 불변식 스위트에는 `PROMPTFOO_PASS_RATE_THRESHOLD`를 `100` 미만으로 낮추지 않아야 합니다.** 통과율 임계치는 75%·80% 같은 통계적 회귀를 관리하는 대규모 비결정적 품질 벤치마크에 적합하며, 보안·금전 규칙과 한 파일에 섞어 두면 치명적 오류 1건이 전체 통과율에 묻혀 그대로 배포될 수 있습니다.

> `promptfoo@0.126.0`에서는 테스트에 연결한 assertion 파일 경로가 잘못되어도 종료 코드 `1`이 아니라 `100`과 테스트 단위 `[ERROR]`로 집계됩니다. CI 후처리 스크립트에서 `testErrorCount > 0`을 별도로 검사해 테스트 설정 누락과 모델 회귀를 혼동하지 않도록 분리해야 합니다.
{: .prompt-warning }

또한 결정적 assertion은 출력 구조와 도메인 불변식을 빠르게 보장하지만, 요약 문장의 자연스러움이나 설명의 완결성 같은 개방형 언어 품질까지 판단하지는 못합니다. 실무에서는 PR마다 실행하는 **결정적 게이트(`is-json` + JS 불변식, 임계치 100%)**와 별도 스케줄로 돌리는 **품질 평가 스위트**를 분리해 운영하는 구성이 가장 유지보수하기 좋습니다.

실무에 적용하기 전 다음 항목을 점검해 두면 시행착오를 줄일 수 있습니다.

- `promptfoo` 버전을 `package.json`에 정확히 고정하고, CI 실행 시 `--no-cache`로 이전 실행 캐시가 섞이지 않게 차단했는가
- `is-json` 스키마 검사와 교차 필드 `javascript` assertion에 서로 다른 `metric` 이름을 부여해 실패 원인을 즉시 분리할 수 있는가
- `echo` 프로바이더로 정상·경계·오류 픽스처를 먼저 단위 테스트해 assertion 자체의 오탐·미탐을 검증했는가
- `if: always()`로 `results.json`을 보존하고 `testErrorCount`와 `componentResults`를 확인하는 경로를 확보했는가

### 참고 자료

{% linkpreview "https://www.promptfoo.dev/docs/configuration/expected-outputs/deterministic/" %}
{% linkpreview "https://www.promptfoo.dev/docs/configuration/expected-outputs/javascript/" %}
{% linkpreview "https://www.promptfoo.dev/docs/usage/command-line/" %}
{% linkpreview "https://www.promptfoo.dev/docs/integrations/github-action/" %}
