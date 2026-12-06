---
title: "OpenRouter 제공업체 라우팅과 모델 폴백 정책 설계하기"
description: "같은 모델 ID에서도 제공업체마다 단가와 정책이 다른 이유를 공개 API로 확인하고, OpenRouter의 provider 라우팅과 models 폴백 조합 기준을 정리합니다."
date: 2026-11-23 10:00:00 +0900
tags: [ai, llm, rest-api, backend, architecture]
alt_url: /en/posts/openrouter-provider-routing-and-fallback-policies/
image:
  path: /assets/images/2026-11-23/openrouter-routing-endpoints-test.webp
  alt: "OpenRouter llama-3.3-70b-instruct 7개 엔드포인트 실측 표와 로컬 라우터 6개 시나리오 통과 결과"
mermaid: true
---

> OpenRouter에서 모델 ID만 지정하면 같은 모델이라도 추론 제공업체에 따라 입력 단가가 7배 이상 벌어지고 데이터 보존 정책도 달라집니다. 공개 엔드포인트 API 실측 데이터와 로컬 라우터 테스트를 바탕으로 `provider` 라우팅 옵션과 `models` 폴백 배열을 충돌 없이 조합하는 기준을 정리합니다.

> **검증 환경 및 범위**: 이 글의 엔드포인트 단가·양자화·지원 파라미터 표는 `2026-12-02`(`12:43:22Z`) 기준 OpenRouter 공개 REST API(`GET /api/v1/models/meta-llama/llama-3.3-70b-instruct/endpoints`)를 API 키 없이 직접 호출해 수집한 실측값입니다. 반면 6개 라우팅·폴백 시나리오(`S1`~`S6`)는 `OPENROUTER_API_KEY` 없이 재현한 Node.js `v22.23.3` 로컬 라우터 시뮬레이터(`node:http` + `node:test`) 검증 결과이며, 실제 원격 엔드포인트의 실시간 응답 지연(TTFT)이나 업스트림 장애 전환 시간은 측정 범위에 포함되지 않습니다.
{: .prompt-info }

## 같은 모델 ID인데 비용과 응답이 달라지는 이유

고객사 계약서 초안에서 배상 책임이나 해지 조항을 검토하는 보조 API를 만든다고 가정합니다. 모델은 `meta-llama/llama-3.3-70b-instruct`로 고정했는데, 어느 날부터 요청당 비용이 급격히 늘거나 JSON 형식 파라미터가 거부되는 일이 생길 수 있습니다. OpenRouter는 하나의 모델 ID 뒤에 여러 추론 제공업체(Inference Provider) 엔드포인트를 연결해 두고, 별도 제약이 없으면 가용성과 기본 라우팅 규칙에 따라 엔드포인트를 선택하기 때문입니다.

실제로 `2026-12-02`에 `meta-llama/llama-3.3-70b-instruct`의 공개 엔드포인트 목록을 조회해 보면 7개 엔드포인트의 편차가 뚜렷합니다.

| 엔드포인트 태그 (`tag`) | 제공업체 (`provider_name`) | 양자화 (`quantization`) | 입력 단가 ($/M) | 출력 단가 ($/M) | 30분 업타임 | `response_format` | `structured_outputs` |
| :--- | :--- | :--- | ---: | ---: | ---: | :---: | :---: |
| `deepinfra/turbo` | DeepInfra | `fp8` | `$0.10` | `$0.32` | `100.0%` | YES | YES |
| `akashml/fp8` | AkashML | `fp8` | `$0.20` | `$0.52` | `100.0%` | YES | YES |
| `parasail/fp8` | Parasail | `fp8` | `$0.22` | `$0.50` | `100.0%` | YES | YES |
| `cloudflare/fp8` | Cloudflare | `fp8` | `$0.29` | `$2.25` | `100.0%` | YES | NO |
| `groq` | Groq | `unknown` | `$0.59` | `$0.79` | `100.0%` | YES | NO |
| `coreweave/fp16` | CoreWeave | `fp16` | `$0.71` | `$0.71` | `100.0%` | YES | YES |
| `amazon-bedrock/us-east-1` | Amazon Bedrock | `unknown` | `$0.72` | `$0.72` | `100.0%` | NO | NO |

같은 모델 ID인데도 입력 단가는 `deepinfra/turbo`(`$0.10/M`)와 `amazon-bedrock/us-east-1`(`$0.72/M`) 사이에 **7.2배** 차이가 납니다. 출력 단가는 `deepinfra/turbo`(`$0.32/M`)와 `cloudflare/fp8`(`$2.25/M`) 사이에 **7.0배** 벌어집니다. 양자화 정밀도도 `fp8`, `fp16`, `unknown`으로 제각각이며, `amazon-bedrock/us-east-1`은 `response_format`과 `structured_outputs`를 모두 지원하지 않습니다.

계약서 검토 API처럼 프롬프트가 길고 출력 품질·보안 요건이 분명한 서비스에서는 모델 ID만 고정하는 것으로 충분하지 않습니다. 어떤 제공업체를 우선 시도할지, 조건에 맞지 않는 엔드포인트를 어떻게 제외할지, 장애 시 어디까지 폴백을 허용할지 코드 레벨의 정책으로 명시해야 합니다.

## 공개 엔드포인트 API로 제공업체 조건 확인하기

라우팅 정책을 작성하기 전에 먼저 대상 모델에 실제로 어떤 엔드포인트 태그가 열려 있는지 확인해야 합니다. OpenRouter의 `GET /api/v1/models/:author/:slug/endpoints` 엔드포인트는 인증 헤더 없이 호출할 수 있어 배포 전 검증 스크립트나 CI 점검에 바로 넣기 좋습니다.

아래는 Node.js `v22.23.3`의 내장 `fetch`만으로 7개 엔드포인트의 태그, 양자화, 백만 토큰당 단가, 지원 파라미터를 출력하는 스크립트입니다. 외부 패키지는 필요하지 않습니다.

```javascript
// inspect-endpoints.mjs (Node.js v22.23.3, 외부 의존성 없음)
const MODEL_ID = "meta-llama/llama-3.3-70b-instruct";
const URL = `https://openrouter.ai/api/v1/models/${MODEL_ID}/endpoints`;

function toPerMillion(raw) {
  const n = Number(raw);
  if (!Number.isFinite(n) || n < 0) return null;
  return n * 1_000_000;
}

const res = await fetch(URL, {
  headers: {
    Accept: "application/json",
    "User-Agent": "openrouter-endpoint-inspector/1.0",
  },
});

if (!res.ok) {
  throw new Error(`HTTP ${res.status} from ${URL}`);
}

const payload = await res.json();
const endpoints = payload?.data?.endpoints ?? [];

for (const ep of endpoints) {
  const tag = String(ep.tag ?? "-");
  const provider = String(ep.provider_name ?? "-");
  const quant = String(ep.quantization ?? "unknown");
  const inPm = toPerMillion(ep.pricing?.prompt);
  const outPm = toPerMillion(ep.pricing?.completion);
  const params = new Set(ep.supported_parameters ?? []);

  console.log({
    tag,
    provider,
    quant,
    inPerM: inPm !== null ? `$${inPm.toFixed(2)}` : "-",
    outPerM: outPm !== null ? `$${outPm.toFixed(2)}` : "-",
    structuredOutputs: params.has("structured_outputs"),
    responseFormat: params.has("response_format"),
  });
}
```

응답에서 가장 눈여겨볼 필드는 `tag`입니다. 제공업체 이름(`DeepInfra`) 대신 `deepinfra/turbo`나 `coreweave/fp16`처럼 변형·양자화가 포함된 태그를 사용하면, 같은 제공업체 내에서도 특정 배포 단위를 정밀하게 지정할 수 있습니다. `pricing.prompt`와 `pricing.completion`은 토큰 1개당 달러 문자열로 내려오므로 `1_000_000`을 곱해 백만 토큰당 단가로 환산해 비교합니다.

엔드포인트 목록과 단가는 제공업체 사정에 따라 수시로 바뀝니다. 하드코딩한 제공업체 목록이 실제로 남아 있는지 배포 전 `node inspect-endpoints.mjs` 같은 명령으로 점검해 두면 런타임 `503` 장애를 미리 줄일 수 있습니다.

## provider 객체의 우선순위·허용 범위·프라이버시 규칙

요청 본문의 `provider` 객체는 크게 **후보 필터링**, **정렬·우선순위 지정**, **폴백 허용 제어** 세 가지 역할을 합니다. 각 필드의 역할과 대표 함정을 정리하면 다음과 같습니다.

| 필드 | 역할 | 자주 겪는 함정 및 선택 기준 |
| :--- | :--- | :--- |
| `order` | 시도할 제공업체·태그 우선순위 배열 | `allow_fallbacks` 기본값이 `true`이므로 목록이 모두 실패하면 **목록 밖 제공업체로 넘어감** |
| `only` | 허용할 제공업체·태그 화이트리스트 | 목록에 없는 엔드포인트는 완전히 제외. 후보가 모두 죽으면 즉시 `503` 반환 |
| `ignore` | 제외할 제공업체·태그 블랙리스트 | 출력 단가가 비정상적으로 높거나 특정 리전 이슈가 있는 엔드포인트 배제에 적합 |
| `allow_fallbacks` | 우선순위 목록 외 폴백 허용 여부 (기본 `true`) | 규정 준수·비용 상한 때문에 제공업체를 고정해야 한다면 반드시 `false` 명시 |
| `sort` | 후보 정렬 기준 (`"price"`, `"throughput"`, `"latency"`) | `order`와 함께 쓰면 `order` 우선순위가 먼저 적용되고 남은 후보 정렬에 영향 |
| `data_collection` | 프롬프트 학습·수집 정책 (`"allow"` / `"deny"`) | `"deny"` 설정 시 데이터 수집 정책을 거부하지 않는 엔드포인트 제외 |
| `zdr` | Zero Data Retention 강제 여부 (`true`) | 프롬프트·응답을 보존하지 않는 ZDR 지원 엔드포인트로만 제한 |

실무에서 가장 많이 어긋나는 지점은 `order`만으로 제공업체를 고정했다고 착각하는 경우입니다. `provider: { order: ["deepinfra/turbo", "fireworks/fp8"] }`처럼 `allow_fallbacks`를 생략하면 기본값 `true`가 적용됩니다. 1·2순위가 `502`나 `429`를 반환하는 순간 OpenRouter는 목록에 없는 3순위 제공업체로 요청을 넘깁니다. 가용성이 최우선인 일반 챗봇이라면 괜찮지만, 계약서 검토처럼 승인된 제공업체만 써야 하는 API에서는 보안 정책 위반으로 이어집니다.

반대로 계약서 원문이 외부 학습이나 로그 저장에 남지 않아야 한다면 `zdr: true`와 `data_collection: "deny"`를 함께 거는 편이 안전합니다. 여기에 `only`와 `allow_fallbacks: false`를 결합하면 승인되지 않은 제공업체로 조용히 넘어가는 대신 명확한 `503` 오류를 받아 서비스 계층에서 차단하거나 재시도 큐로 보낼 수 있습니다.

**언제 이 제약을 과도하게 쓰지 말아야 하는가**도 분명히 짚어야 합니다. `only`에 엔드포인트를 1개만 넣고 `allow_fallbacks: false`와 `zdr: true`까지 동시에 걸면, 해당 제공업체가 잠시 점검에 들어가거나 ZDR 목록에서 빠졌을 때 전체 API가 즉시 `503`을 반환합니다. 가용성이 우선이고 민감 데이터가 없는 요약·분류 작업이라면 `allow_fallbacks: false`로 묶기보다 `ignore`로 문제 있는 엔드포인트만 빼고 폴백을 열어 두는 편이 운영 부담이 적습니다.

## 모델 폴백 배열과 변형 접미사 조합하기

특정 모델의 모든 허용 엔드포인트가 동시에 장애를 겪거나 레이트리밋에 걸리면 제공업체 라우팅만으로는 요청을 살릴 수 없습니다. 이때 요청 본문에 단일 `model` 대신 `models` 배열을 전달하면 1순위 모델의 후보 엔드포인트가 모두 실패했을 때 다음 모델로 자동 전환합니다.

전체 요청이 필터링과 폴백을 거치는 순서는 아래 흐름도와 같습니다.

```mermaid
flowchart TD
    A["요청 수신 (models / provider)"] --> B["후보 필터링 (only / ignore / zdr / data_collection)"]
    B --> C["정렬 및 우선순위 (order / sort / :floor / :nitro)"]
    C --> D{"현재 모델 엔드포인트 성공?"}
    D -->|"200 OK"| E["응답 반환 및 model·provider 기록"]
    D -->|"실패 (502/429) + 다음 모델 있음"| B
    D -->|"후보 소진 (allow_fallbacks: false 포함)"| F["HTTP 503 반환"]
```

`models` 배열은 보통 2~3개 수준으로 구성합니다. 예를 들어 주 모델로 `meta-llama/llama-3.3-70b-instruct`를 두고, 장애 시 동급 컨텍스트와 지시 이행 능력을 갖춘 `qwen/qwen-2.5-72b-instruct`로 넘기는 식입니다.

단축 변형 접미사(Model Variants)는 `provider.sort`를 모델 ID 뒤에 간결하게 붙이는 역할을 합니다.

- `:floor` — 최저가 우선 정렬(`provider.sort: "price"`에 대응). 배치 처리나 비용 민감 워크로드에 적합합니다.
- `:nitro` — 처리량 우선 정렬(`provider.sort: "throughput"`에 대응, 우선순위 티어 허용). 실시간 대화나 빠른 초안 응답이 필요할 때 씁니다.
- `:exacto` — 도구 호출(tool calling) 정확도가 검증된 엔드포인트 집합으로 라우팅할 때 사용합니다.

주의할 점이 하나 있습니다. 최상위 `provider` 객체의 `zdr: true`나 `data_collection: "deny"`, `only` 제약은 `models` 배열의 **모든 대체 모델에도 함께 적용**됩니다. 만약 `only: ["deepinfra/turbo"]`처럼 1순위 모델에만 존재하는 태그를 화이트리스트에 넣어 두면, 2순위 모델로 넘어가도 일치하는 태그가 없어 곧바로 `503`으로 실패합니다. 대체 모델까지 고려한다면 `only`에는 특정 모델 전용 태그보다 공통 제공업체 슬러그를 쓰거나, `zdr`·`data_collection` 같은 정책 기반 필터를 중심으로 구성하는 편이 안전합니다.

## 로컬 라우터 시뮬레이터로 6가지 정책 검증하기

실제 프로덕션 키 없이도 요청 페이로드와 라우팅·폴백 분기가 의도대로 동작하는지 먼저 테스트할 수 있습니다. 아래 예제는 Node.js `v22.23.3`의 `node:http`로 OpenRouter 호환 로컬 라우터 서버를 띄우고, `node:test`로 6개 시나리오를 검증합니다.

로컬 시뮬레이터 카탈로그에는 앞서 실측한 단가 구간(`deepinfra/turbo` `$0.10/M`, `groq` `$0.59/M`)을 반영하고, ZDR·프라이버시 필터와 다중 모델 전환을 검증하기 위해 `fireworks/fp8`, `together/fp8`과 대체 모델 `qwen/qwen-2.5-72b-instruct` 항목을 함께 구성했습니다. 실제 서비스로 전환할 때는 클라이언트의 `baseUrl`만 `https://openrouter.ai/api/v1/chat/completions`로 바꾸고 `OPENROUTER_API_KEY`를 주입하면 요청 본문 구조는 그대로 유지됩니다.

먼저 로컬 라우터가 후보 엔드포인트를 필터링·정렬하고 `order`와 `allow_fallbacks`를 처리하는 핵심 함수입니다.

```javascript
// mock-router-server.mjs (핵심 후보 선별 로직 발췌)
function selectCandidates(baseModel, providerCfg, variantSort) {
  let eps = [...(ENDPOINT_CATALOG[baseModel] ?? [])];
  const cfg = providerCfg ?? {};

  if (Array.isArray(cfg.only) && cfg.only.length > 0) {
    const onlySet = new Set(cfg.only);
    eps = eps.filter((e) => onlySet.has(e.tag) || onlySet.has(e.provider));
  }
  if (Array.isArray(cfg.ignore) && cfg.ignore.length > 0) {
    const ignSet = new Set(cfg.ignore);
    eps = eps.filter((e) => !ignSet.has(e.tag) && !ignSet.has(e.provider));
  }
  if (cfg.zdr === true) {
    eps = eps.filter((e) => e.zdr === true);
  }
  if (cfg.data_collection === "deny") {
    eps = eps.filter((e) => e.dataCollection === "deny");
  }

  const sortMode = cfg.sort ?? variantSort;
  if (sortMode === "price") {
    eps.sort((a, b) => a.inPricePerM - b.inPricePerM);
  } else if (sortMode === "throughput") {
    eps.sort((a, b) => b.throughputTps - a.throughputTps);
  }

  if (Array.isArray(cfg.order) && cfg.order.length > 0) {
    const ordered = [];
    const seen = new Set();
    for (const target of cfg.order) {
      const match = eps.find((e) => e.tag === target || e.provider === target);
      if (match && !seen.has(match.tag)) {
        ordered.push(match);
        seen.add(match.tag);
      }
    }
    if (cfg.allow_fallbacks !== false) {
      for (const e of eps) {
        if (!seen.has(e.tag)) ordered.push(e);
      }
    }
    return ordered;
  }

  return eps;
}
```

다음은 계약서 조항 검토 요청에 6가지 정책을 적용하고 `X-Fail-Providers` 헤더로 업스트림 `502` 장애를 주입해 검증하는 테스트 발췌입니다. `S2`와 `S3`은 `allow_fallbacks` 기본값의 차이를, `S4`는 저가 비-ZDR 엔드포인트 배제를, `S5`는 2순위 모델 전환을 검증합니다.

```javascript
// routing-policy.test.mjs (핵심 테스트 케이스 발췌)
it("S2: order with default allow_fallbacks=true falls back outside order list", async () => {
  const { status, data } = await callRouter(
    {
      model: "meta-llama/llama-3.3-70b-instruct",
      provider: {
        order: ["deepinfra/turbo", "fireworks/fp8"],
        allow_fallbacks: true,
      },
      messages: [{ role: "user", content: "Review indemnification clause 7.2." }],
    },
    ["deepinfra/turbo", "fireworks/fp8"]
  );
  assert.equal(status, 200);
  assert.equal(data.provider, "Together");
  assert.equal(data.routing_audit.selected_tag, "together/fp8");
  assert.equal(data.routing_audit.attempts.length, 3);
});

it("S3: allow_fallbacks=false + only returns HTTP 503 when locked providers fail", async () => {
  const { status, data } = await callRouter(
    {
      model: "meta-llama/llama-3.3-70b-instruct",
      provider: {
        only: ["deepinfra/turbo", "fireworks/fp8"],
        order: ["deepinfra/turbo", "fireworks/fp8"],
        allow_fallbacks: false,
      },
      messages: [{ role: "user", content: "Review indemnification clause 7.2." }],
    },
    ["deepinfra/turbo", "fireworks/fp8"]
  );
  assert.equal(status, 503);
  assert.equal(data.error.code, 503);
  assert.equal(data.error.metadata.attempts.length, 2);
});

it("S5: models array switches to 2nd model when all providers for 1st model fail", async () => {
  const { status, data } = await callRouter(
    {
      models: [
        "meta-llama/llama-3.3-70b-instruct",
        "qwen/qwen-2.5-72b-instruct",
      ],
      provider: { zdr: true, data_collection: "deny" },
      messages: [{ role: "user", content: "Review termination clause 9.4." }],
    },
    [
      "meta-llama/llama-3.3-70b-instruct:fireworks/fp8",
      "meta-llama/llama-3.3-70b-instruct:together/fp8",
    ]
  );
  assert.equal(status, 200);
  assert.equal(data.model, "qwen/qwen-2.5-72b-instruct");
  assert.equal(data.provider, "Fireworks");
  assert.equal(data.routing_audit.attempts.length, 3);
});
```

`node inspect-endpoints.mjs`와 `node --test --test-reporter=spec routing-policy.test.mjs`를 순서대로 실행한 전체 결과는 아래 요약 표와 캡처에서 확인할 수 있습니다.

| 시나리오 | 정책 설정 | 장애 주입 | 기대 및 검증 결과 |
| :--- | :--- | :--- | :--- |
| `S1` | `order: ["deepinfra/turbo", "fireworks/fp8"]` | 없음 | HTTP `200`, `DeepInfra` (`deepinfra/turbo`) 선택 |
| `S2` | `order` + `allow_fallbacks: true` | 1·2순위 실패 | HTTP `200`, 목록 외 `Together` (`together/fp8`)로 3회차 폴백 |
| `S3` | `only` + `order` + `allow_fallbacks: false` | 1·2순위 실패 | HTTP `503`, 2회 시도 후 즉시 실패 반환 |
| `S4` | `zdr: true` + `data_collection: "deny"` + `sort: "price"` | 없음 | HTTP `200`, 더 저렴한 비-ZDR 제외 후 `Fireworks` 선택 |
| `S5` | `models: [llama-3.3-70b, qwen-2.5-72b]` + ZDR 정책 | 1순위 모델 전체 실패 | HTTP `200`, `qwen/qwen-2.5-72b-instruct` (`Fireworks`) 전환 |
| `S6` | `:floor` vs `:nitro` 접미사 | 없음 | `:floor` → `deepinfra/turbo` (`$0.10/M`), `:nitro` → `groq` (`320 tok/s`) |

![Node.js v22.23.3 환경에서 실행한 OpenRouter 공개 엔드포인트 API 실측 표와 로컬 모의 라우터 6개 정책 테스트 통과 로그](/assets/images/2026-11-23/openrouter-routing-endpoints-test.webp)
_그림 1. 상단은 2026-12-02 실제 공개 엔드포인트 API 조회 결과(7개 엔드포인트, 입력 단가 7.2배 편차), 하단은 로컬 모의 라우터 시뮬레이터의 node:test 6개 시나리오 통과 결과(총 79.15ms)._

## 운영 적용 전 점검 사항

> **운영 시 주의할 3가지 함정**:
> 1. **프롬프트 캐시 히트율 저하**: 매 요청마다 제공업체가 바뀌면 업스트림의 프리픽스 캐시(Prompt Caching)가 깨져 비용과 지연이 함께 올라갑니다. 긴 시스템 프롬프트를 반복 전송하는 API라면 `order`로 주 제공업체를 앞세워 트래픽을 고정(pinning)하는 편이 유리합니다.
> 2. **대체 모델과 `only` 태그 충돌**: `models` 배열에 2~3개 모델을 넣었는데 `only`에 1순위 모델 전용 태그를 지정하면 폴백 모델이 후보를 찾지 못해 `503`이 발생합니다.
> 3. **응답의 `model`만 로깅하는 실수**: 제공업체 폴백과 모델 폴백을 사후에 구분하려면 응답 본문의 `model`과 `provider`를 반드시 함께 기록해야 합니다.
{: .prompt-warning }

프로덕션에 라우팅 정책을 반영하기 전에 아래 네 가지를 점검하면 예기치 않은 비용 급증과 `503` 장애를 크게 줄일 수 있습니다.

- **엔드포인트 정기 스냅샷**: 배포 파이프라인이나 주간 배치에서 `GET /api/v1/models/:author/:slug/endpoints`를 호출해 `only`/`order`에 적은 태그가 여전히 활성 상태인지, 단가나 지원 파라미터가 바뀌지 않았는지 확인합니다.
- **고정 정책 명시**: 컴플라이언스나 예산 상한 때문에 승인된 제공업체만 써야 한다면 `order`만 쓰지 말고 `only`와 `allow_fallbacks: false`를 함께 선언합니다.
- **ZDR 후보 수 확보**: `zdr: true`와 `data_collection: "deny"`를 켤 때는 해당 조건을 만족하는 엔드포인트가 최소 2개 이상인지, 혹은 `models` 배열의 대체 모델도 ZDR을 지원하는지 사전에 확인합니다.
- **감사 로그 필드 통일**: 모든 응답 로그에 요청 ID(`id`), 최종 실행 `model`, 최종 실행 `provider`, HTTP 상태 코드를 함께 남겨 제공업체 전환 빈도와 단가 변동을 추적합니다.

{% linkpreview "https://openrouter.ai/docs/guides/routing/provider-selection" %}
{% linkpreview "https://openrouter.ai/docs/guides/routing/model-fallbacks" %}
{% linkpreview "https://openrouter.ai/docs/guides/routing/model-variants/overview" %}
{% linkpreview "https://openrouter.ai/docs/api/api-reference/endpoints/list-all-endpoints-for-a-model" %}
