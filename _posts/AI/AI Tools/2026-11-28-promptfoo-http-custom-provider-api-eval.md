---
title: "Promptfoo HTTP·커스텀 프로바이더로 백엔드 AI API 평가하기"
description: "Promptfoo 0.126.0의 내장 http 프로바이더와 커스텀 JS 프로바이더로 백엔드 AI HTTP API를 평가하고, 디스크 캐시 오탐을 --no-cache로 막는 방법을 정리합니다."
date: 2026-11-28 09:00:00 +0900
tags: [ai, rest-api, testing, caching]
alt_url: /en/posts/promptfoo-http-custom-provider-api-eval/
mermaid: true
image:
  path: /assets/images/2026-11-28/promptfoo-api-providers-view.webp
  alt: Promptfoo 웹 UI에서 내장 http 프로바이더와 커스텀 JS 프로바이더의 백엔드 API 평가 결과를 비교한 화면
---

> 사내 RAG 검색과 후처리가 결합된 백엔드 AI HTTP API는 모델만 따로 호출해서는 실제 응답 품질을 검증할 수 없습니다. Promptfoo의 내장 `http` 프로바이더와 커스텀 JavaScript 프로바이더로 응답 본문·인용 메타데이터·토큰 사용량을 검증하고, 서버 로직 변경 시 발생하는 디스크 캐시 오탐을 `--no-cache`로 차단하는 방법을 정리합니다.

> 이 글의 모든 실행 결과와 수치는 `promptfoo@0.126.0`, `Node.js v22.23.3`, 로컬 Node.js HTTP API 서버(`http://127.0.0.1:4101/api/ask`) 환경에서 직접 실행해 확인했습니다. 전역 설정 오염을 막기 위해 실행 시 `PROMPTFOO_CONFIG_DIR`과 `PROMPTFOO_CACHE_PATH`를 임시 디렉터리로 격리했습니다.
{: .prompt-info }

## 모델 직접 호출과 백엔드 API 평가의 차이

실제 서비스에서 사용자가 마주하는 응답은 LLM 모델의 순수 출력이 아닙니다. 백엔드 API가 테넌트별 문서를 검색(RAG)하고, 시스템 프롬프트를 조립하고, 응답에서 인용 출처(`citations`)나 정책 버전(`policyVersion`)을 붙여 JSON으로 내려줍니다. 모델 프로바이더를 직접 호출하는 평가만 돌리면 검색 누락, 인증 헤더 처리, 응답 직렬화 버그처럼 백엔드 계층에서 생기는 회귀를 놓치게 됩니다.

Promptfoo는 외부 모델 ID 대신 HTTP 엔드포인트 자체를 평가 대상으로 지정하는 두 가지 경로를 제공합니다. YAML 설정만으로 호출하는 내장 `http` 프로바이더와, Node.js 모듈로 직접 요청·응답을 매핑하는 커스텀 JavaScript 프로바이더입니다.

```mermaid
flowchart TD
    A["Promptfoo Eval"] --> B["내장 http 프로바이더"]
    A --> C["커스텀 JS 프로바이더"]
    B --> D["디스크 캐시 (fetchWithCache)"]
    D --> E["백엔드 POST /api/ask"]
    C --> E
```

두 방식은 단순히 작성 편의성만 다른 것이 아니라, assertion 단계로 넘길 수 있는 데이터 범위와 캐시 동작이 다릅니다.

| 비교 항목 | 내장 `http` 프로바이더 | 커스텀 JS 프로바이더 (`file://*.cjs`) |
| :--- | :--- | :--- |
| 설정 방식 | YAML(`url`, `method`, `headers`, `body`) | CommonJS/ESM 클래스(`id()`, `callApi()`) |
| 본문 텍스트 추출 | `transformResponse: "json.answer"` | `return { output: data.answer }` |
| 도메인 메타데이터 전달 | HTTP 상태·헤더(`metadata.http`)만 기본 포함 | `metadata: { citations, policyVersion }` 자유 매핑 |
| 토큰 사용량 집계 | 기본 `tokenUsage = 0` | `tokenUsage: { prompt, completion, total }` 반영 |
| Promptfoo 디스크 캐시 | 기본 적용 (`fetchWithCache`) | 직접 `fetch()` 호출 시 미적용 |
| 적합한 상황 | 단순 텍스트 응답·상태 검증을 빠르게 붙일 때 | 인용 출처·토큰·복합 인증·재시도 로직이 필요할 때 |

## 로컬 문서 Q&A API와 테스트 시나리오 구성

두 프로바이더의 동작 차이를 외부 모델 변동성 없이 결정적으로 확인하기 위해, 사내 기술 문서 Q&A 백엔드를 모사한 로컬 HTTP 서버(`docs-api-server.cjs`)를 띄웠습니다. 서버는 `POST /api/ask` 요청에서 `X-Internal-Token` 헤더를 검증하고, 질문과 테넌트에 따라 `{ answer, citations, policyVersion, usage }` JSON을 반환합니다. 캐시 동작을 확인하기 위해 누적 요청 횟수를 조회하는 `GET /__stats`와 오류 모드를 전환하는 `POST /__mode`도 함께 두었습니다.

```javascript
// docs-api-server.cjs (핵심 응답 분기 및 서버 라우팅 발췌)
const http = require('node:http');

const PORT = Number(process.env.PORT || 4101);
const EXPECTED_TOKEN = process.env.DOCS_API_TOKEN || 'dev-docs-token';

let mode = process.env.API_MODE || 'v1';
let requestCount = 0;

function buildAnswer(question, tenant) {
  const q = String(question || '').toLowerCase();

  if (q.includes('rollback')) {
    if (mode === 'v2-bug') {
      return {
        answer: 'Restart the container manually and clear the Redis cache.',
        citations: [],
        policyVersion: '2026.11-buggy',
        usage: { promptTokens: 118, completionTokens: 14, totalTokens: 132 },
      };
    }
    return {
      answer: 'Run `kubectl rollout undo deployment/api` and verify `/healthz` returns HTTP 200 before reopening traffic.',
      citations: ['runbook-deploy.md#rollback'],
      policyVersion: '2026.11',
      usage: { promptTokens: 120, completionTokens: 45, totalTokens: 165 },
    };
  }

  if (q.includes('migration') || q.includes('lock')) {
    return {
      answer: 'Set `lock_timeout = 3s` and create indexes with `CREATE INDEX CONCURRENTLY` to avoid blocking writes.',
      citations: ['runbook-db.md#zero-downtime-migration'],
      policyVersion: '2026.11',
      usage: { promptTokens: 115, completionTokens: 38, totalTokens: 153 },
    };
  }

  return {
    answer: `For tenant ${tenant || 'default'}, temporary admin access is usually approved in Slack within 24 hours.`,
    citations: [],
    policyVersion: '2026.11',
    usage: { promptTokens: 110, completionTokens: 29, totalTokens: 139 },
  };
}
```

테스트 시나리오는 세 가지 질문으로 구성했습니다.

1. **배포 롤백 절차**: `kubectl rollout undo` 키워드와 `runbook-deploy.md#rollback` 인용을 반환하는 정상 케이스입니다.
2. **무중단 DB 마이그레이션**: `CREATE INDEX CONCURRENTLY` 키워드와 `runbook-db.md#zero-downtime-migration` 인용을 반환하는 정상 케이스입니다.
3. **미문서화 임시 관리자 정책**: 답변 문장은 내려주지만 `citations`가 빈 배열(`[]`)인 케이스로, 근거 없는 응답을 메타데이터 assertion이 잡아내는지 확인합니다.

## 내장 http 프로바이더와 transformResponse 적용

내장 `http` 프로바이더를 JSON API에 처음 연결할 때 자주 겪는 문제는 `Content-Type: application/json` 응답에서 `transformResponse`를 생략하면 파싱된 JSON 객체(`{ answer, citations, ... }`) 전체가 그대로 `output`으로 전달된다는 점입니다. 이 상태에서는 문자열 메서드(`output.trim()`)를 전제하는 JavaScript assertion이나 텍스트 기반 채점 로직이 예상과 달리 예외를 일으킵니다.

아래 설정은 같은 `POST /api/ask` 엔드포인트에 대해 `transformResponse`를 생략한 프로바이더와 `transformResponse: "json.answer"`를 지정한 프로바이더를 나란히 비교합니다.

```yaml
# config-http-raw-vs-transform.yaml
description: "Built-in http provider: raw JSON vs transformResponse"

prompts:
  - "{{question}}"

providers:
  - id: http
    label: "http (raw response)"
    config:
      url: "http://127.0.0.1:4101/api/ask"
      method: POST
      headers:
        Content-Type: application/json
        X-Internal-Token: "{{env.DOCS_API_TOKEN}}"
      body:
        question: "{{prompt}}"
        tenant: "{{tenant}}"
  - id: http
    label: "http (transformResponse)"
    config:
      url: "http://127.0.0.1:4101/api/ask"
      method: POST
      headers:
        Content-Type: application/json
        X-Internal-Token: "{{env.DOCS_API_TOKEN}}"
      body:
        question: "{{prompt}}"
        tenant: "{{tenant}}"
      transformResponse: "json.answer"

tests:
  - description: "Deploy rollback procedure"
    vars:
      question: "How do I rollback a broken API deployment?"
      tenant: "platform"
    assert:
      - type: icontains
        value: "kubectl rollout undo"
        metric: Answer keyword
      - type: javascript
        value: "!output.trim().startsWith('{')"
        metric: Plain text answer
  - description: "Zero-downtime DB migration"
    vars:
      question: "How can we avoid table locks during a DB migration?"
      tenant: "platform"
    assert:
      - type: icontains
        value: "CREATE INDEX CONCURRENTLY"
        metric: Answer keyword
      - type: javascript
        value: "!output.trim().startsWith('{')"
        metric: Plain text answer
```

`DOCS_API_TOKEN=dev-docs-token`을 설정하고 `--no-cache`로 실행하면 두 프로바이더의 차이가 명확하게 갈립니다.

```bash
DOCS_API_TOKEN=dev-docs-token npx promptfoo eval \
  -c config-http-raw-vs-transform.yaml --no-cache -o results-c4.json
```

| 프로바이더 설정 | `output` 형태 | `Answer keyword` | `Plain text answer` | 최종 통과 |
| :--- | :--- | :---: | :---: | :---: |
| `http (raw response)` | 파싱된 JSON 객체 (`{ answer, citations, ... }`) | 2/2 | 0/2 (`TypeError: output.trim is not a function`) | **0/2** |
| `http (transformResponse)` | 순수 문자열 (`Run \`kubectl rollout undo ...`) | 2/2 | 2/2 | **2/2** |

`transformResponse`를 생략한 프로바이더는 `output`이 문자열이 아닌 객체로 들어와 `output.trim()` 호출에서 `TypeError: output.trim is not a function` 예외로 0/2 실패했습니다. 반면 `transformResponse: "json.answer"`를 지정하면 순수 답변 문자열이 추출되어 2/2 통과합니다. 다만 `answer`만 꺼내는 순간 응답 JSON에 함께 있던 `citations`, `policyVersion`, `usage` 필드는 평가 컨텍스트로 전달되지 않습니다.

## 커스텀 JS 프로바이더로 metadata와 토큰 사용량 검증하기

내장 `http` 프로바이더로 `transformResponse: "json.answer"`를 쓰면 `context.providerResponse.metadata`에는 HTTP 상태 코드와 헤더(`metadata.http.{status, statusText, headers}`)만 채워지고, 토큰 집계(`tokenUsage`)도 `0`으로 남습니다. RAG API처럼 **답변 텍스트와 인용 출처·토큰 사용량을 한 번에 검증**해야 한다면 커스텀 JavaScript 프로바이더가 필요합니다.

커스텀 프로바이더는 `id()`와 `async callApi(prompt, context)` 메서드를 구현하고 `{ output, tokenUsage, metadata }` 객체를 반환합니다.

```javascript
// docs-api-provider.cjs
class DocsApiProvider {
  constructor(options = {}) {
    this.providerId = options.id || 'custom-docs-api';
    this.config = options.config || {};
  }

  id() {
    return this.providerId;
  }

  async callApi(prompt, context) {
    const endpoint = this.config.url || 'http://127.0.0.1:4101/api/ask';
    const token = process.env.DOCS_API_TOKEN || 'dev-docs-token';
    const tenant = (context && context.vars && context.vars.tenant) || 'platform';

    const res = await fetch(endpoint, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'X-Internal-Token': token,
      },
      body: JSON.stringify({ question: prompt, tenant }),
    });

    if (!res.ok) {
      return { error: `HTTP ${res.status}: ${await res.text()}` };
    }

    const data = await res.json();
    return {
      output: data.answer,
      tokenUsage: {
        prompt: data.usage?.promptTokens ?? 0,
        completion: data.usage?.completionTokens ?? 0,
        total: data.usage?.totalTokens ?? 0,
      },
      metadata: {
        citations: data.citations || [],
        policyVersion: data.policyVersion || 'unknown',
      },
    };
  }
}

module.exports = DocsApiProvider;
```

이제 JavaScript assertion 파일(`check-citations.cjs`)에서 `context.providerResponse.metadata.citations`를 읽어 인용 배열이 비어 있지 않은지와 기대 문서 접두사(`expectedCitationPrefix`)가 맞는지 검사합니다.

```javascript
// check-citations.cjs
module.exports = (output, context) => {
  const metadata = context?.providerResponse?.metadata;
  if (!metadata) {
    return {
      pass: false,
      score: 0,
      reason: 'No providerResponse.metadata available (http provider returns text only)',
    };
  }

  const citations = Array.isArray(metadata.citations) ? metadata.citations : [];
  if (citations.length === 0) {
    return {
      pass: false,
      score: 0,
      reason: `Missing citations in metadata (policyVersion=${metadata.policyVersion})`,
    };
  }

  const expectedPrefix = context?.vars?.expectedCitationPrefix;
  if (expectedPrefix && !citations.some((c) => c.startsWith(expectedPrefix))) {
    return {
      pass: false,
      score: 0,
      reason: `Citations ${JSON.stringify(citations)} do not match prefix "${expectedPrefix}"`,
    };
  }

  return {
    pass: true,
    score: 1,
    reason: `Verified ${citations.length} citation(s): ${citations.join(', ')}`,
  };
};
```

`config-providers-compare.yaml`에서 내장 `http (transformResponse)`와 `file://docs-api-provider.cjs`를 같은 3개 테스트 케이스로 실행해 비교했습니다.

```yaml
# config-providers-compare.yaml (프로바이더 및 테스트 핵심 발췌)
providers:
  - id: http
    label: "http (transformResponse)"
    config:
      url: "http://127.0.0.1:4101/api/ask"
      method: POST
      headers:
        Content-Type: application/json
        X-Internal-Token: "{{env.DOCS_API_TOKEN}}"
      body:
        question: "{{prompt}}"
        tenant: "{{tenant}}"
      transformResponse: "json.answer"
  - id: file://docs-api-provider.cjs
    label: "custom JS provider (metadata)"
    config:
      url: "http://127.0.0.1:4101/api/ask"

tests:
  - description: "Deploy rollback procedure"
    vars:
      question: "How do I rollback a broken API deployment?"
      tenant: "platform"
      expectedCitationPrefix: "runbook-deploy.md"
    assert:
      - type: icontains
        value: "kubectl rollout undo"
        metric: Answer keyword
      - type: javascript
        value: file://check-citations.cjs
        metric: Citations metadata
```

실행 결과를 `promptfoo view`로 열어 보면 두 프로바이더의 관측 범위 차이가 한눈에 드러납니다.

![Promptfoo 웹 UI에서 내장 http 프로바이더와 커스텀 JS 프로바이더의 백엔드 API 평가 결과를 비교한 화면](/assets/images/2026-11-28/promptfoo-api-providers-view.webp)
_그림 1. 로컬 문서 Q&A API(`127.0.0.1:4101`)를 대상으로 `promptfoo view`에서 비교한 결과. 내장 `http` 프로바이더는 `citations` 메타데이터가 없어 0/3 실패하고 토큰 집계가 비어 있는 반면, 커스텀 JS 프로바이더는 인용 검증(2/3)과 총 457 토큰 사용량을 함께 표시합니다._

| 프로바이더 | `Answer keyword` | `Citations metadata` | `Total Tokens` | 미문서화 정책 케이스 판정 |
| :--- | :---: | :---: | :---: | :--- |
| `http (transformResponse)` | 3/3 | 0/3 (`policyVersion=undefined`) | 0 | 메타데이터 부재로 전체 실패 |
| `custom JS provider (metadata)` | 3/3 | **2/3** | **457** (`165+153+139`) | `citations: []`만 정확히 실패 |

커스텀 JS 프로바이더에서는 문서화된 2건(배포 롤백, DB 마이그레이션)이 모두 통과했고, 근거 출처가 비어 있는 3번째 미문서화 정책 케이스만 `Citations metadata` 실패로 정확히 분리되었습니다.

## 로컬 API 변경 시 디스크 캐시 오탐과 --no-cache 확인

내장 `http` 프로바이더로 백엔드 API를 반복 평가할 때 가장 흔히 겪는 함정은 **Promptfoo의 기본 디스크 캐시**입니다. Promptfoo는 내부 `fetchWithCache`를 통해 요청 URL, 메서드, 헤더, 바디를 캐시 키로 삼아 응답을 디스크(`PROMPTFOO_CACHE_PATH`)에 저장합니다.

문제는 프롬프트와 입력 변수는 그대로 둔 채 **백엔드 서버의 코드나 검색 로직만 수정**했을 때 발생합니다. Promptfoo 입장에서는 HTTP 요청 페이로드가 이전과 동일하므로, 서버에 새 요청을 보내지 않고 캐시된 과거 응답(`cached: true`)을 꺼내 통과 처리합니다.

이 현상을 로컬 서버의 `/__mode` 엔드포인트로 직접 재현했습니다.

1. **1차 실행(`mode=v1`, 캐시 활성)**: 정상 롤백 안내를 반환하는 서버에 2건의 테스트를 실행합니다. `2 passed (100%)`, 종료 코드 `0`, 서버 요청 카운트는 `requestCount: 2`가 됩니다.
2. **서버 회귀 주입 후 2차 실행(`mode=v2-bug`, 캐시 활성)**: `POST /__mode`로 롤백 질문에 잘못된 답변(`Restart the container manually...`)을 내려주도록 서버 동작을 바꾼 뒤 같은 명령으로 재실행합니다. 결과는 여전히 `2 passed (100%)`, `2 cache hits (100%)`, 종료 코드 `0`이며 서버의 `requestCount`는 `2`에서 전혀 늘어나지 않습니다. 결과 JSON에도 `cached: true`가 기록됩니다.
3. **3차 실행(`mode=v2-bug`, `--no-cache`)**: `--no-cache` 옵션을 붙여 실행하면 디스크 캐시를 우회해 서버에 새 요청 2건이 전달됩니다(`requestCount: 4`). 이때서야 잘못된 롤백 응답이 감지되어 `1 passed (50.00%)`, `1 failed (50.00%)`, 종료 코드 `100`이 반환됩니다.

![로컬 HTTP API 회귀 주입 시 디스크 캐시 유지 재실행(STALE PASS)과 --no-cache 재실행(REGRESSION CAUGHT)을 대조한 터미널 출력](/assets/images/2026-11-28/promptfoo-cache-invalidation.webp)
_그림 2. 로컬 HTTP API(`127.0.0.1:4101`)에서 서버 모드를 `v1`에서 `v2-bug`로 변경한 뒤 캐시 유지 실행과 `--no-cache` 실행을 비교한 실제 터미널 출력 요약._

> 내장 `http` 프로바이더로 사내 스테이징 API나 로컬 백엔드 서버를 평가할 때는 `--no-cache` 플래그(또는 환경 변수 `PROMPTFOO_CACHE_ENABLED=false`)를 기본값으로 두는 편이 안전합니다. 반대로 커스텀 JS 프로바이더에서 Node.js 기본 `fetch()`를 직접 호출하면 Promptfoo의 `fetchWithCache`를 거치지 않으므로 매 실행마다 서버에 실제 요청이 전달됩니다.
{: .prompt-warning }

## 적용 한계와 운영 점검 체크리스트

백엔드 AI API를 평가한다고 해서 모든 API 테스트를 Promptfoo로 대체해서는 안 됩니다. 아래 영역은 기존 통합 테스트 프레임워크(JUnit, Vitest, Supertest 등)에 두는 것이 훨씬 명확하고 유지보수 비용이 낮습니다.

- **HTTP 프로토콜·인증·인가 계약 검증**: 401/403 권한 거부, Rate Limit(429), 요청 스키마 검증(400), 타임아웃 처리처럼 결정적 백엔드 계약은 일반 통합 테스트가 빠르고 정확합니다.
- **트랜잭션·사이드 이펙트 검증**: DB 상태 변경, 큐 발행, 멱등성 키 검증처럼 요청 결과 외에 서버 내부 상태를 단언해야 하는 테스트는 Promptfoo의 평가 모델과 맞지 않습니다.
- **대규모 부하·지연시간 벤치마크**: Promptfoo의 `latencyMs`는 참고 지표일 뿐이며, p95/p99 부하 테스트는 k6 같은 전용 도구가 필요합니다.

Promptfoo는 **프롬프트·검색(RAG)·후처리 파이프라인이 결합된 AI 응답의 의미와 인용 근거 회귀를 확인하는 계층**에 집중해 쓰는 편이 효과적입니다. 팀 저장소나 CI에 도입하기 전에 아래 네 가지를 점검해 두면 시행착오를 줄일 수 있습니다.

1. **인증 토큰은 환경 변수로만 주입**: `X-Internal-Token: "{{env.DOCS_API_TOKEN}}"`처럼 YAML에 비밀 키를 직접 적지 않고, 결과 JSON(`-o results.json`)을 CI 아티팩트로 공유할 때 요청 헤더에 민감한 토큰이 남지 않는지 확인합니다.
2. **백엔드 대상 평가는 `--no-cache` 고정**: 서버 코드나 인덱스 데이터가 바뀌는 평가 파이프라인에서는 캐시 오탐을 막기 위해 `--no-cache` 또는 `PROMPTFOO_CACHE_ENABLED=false`를 명시합니다.
3. **메타데이터·토큰 요구사항에 따라 프로바이더 선택**: 답변 텍스트만 확인하면 내장 `http` + `transformResponse`로 충분하지만, 인용 출처(`citations`)·정책 버전·토큰 사용량까지 검증하려면 처음부터 커스텀 JS 프로바이더로 작성합니다.
4. **로컬·CI 실행 시 설정 디렉터리 격리**: `PROMPTFOO_CONFIG_DIR`과 `PROMPTFOO_CACHE_PATH`를 작업 디렉터리 내부 임시 경로로 분리해 개발자 로컬 캐시나 이전 실행 상태가 섞이지 않게 관리합니다.

## 참고 자료

{% linkpreview "https://www.promptfoo.dev/docs/providers/http/" %}
{% linkpreview "https://www.promptfoo.dev/docs/providers/custom-api/" %}
{% linkpreview "https://www.promptfoo.dev/docs/configuration/caching/" %}
{% linkpreview "https://www.promptfoo.dev/docs/configuration/expected-outputs/javascript/" %}
