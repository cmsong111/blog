---
title: "Spring AI Micrometer 메트릭 연동과 RelevancyEvaluator 기반 응답 품질 검증"
description: Spring AI 2.0.1의 Micrometer Observation 계측을 프로메테우스·그라파나에 연동해 토큰 비용과 지연 시간을 추적하고, RelevancyEvaluator 기반 LLM 품질 회귀 테스트를 자동화합니다.
date: 2026-07-23 12:00:00 +0900
tags: [spring-ai, gemini, prometheus, observability, testing]
alt_url: /en/posts/spring-ai-observability-micrometer-evaluator/
mermaid: true
image:
  path: /assets/images/2026-07-23/observability-evaluation-test-pass.png
  alt: Micrometer 관측성 및 RelevancyEvaluator 품질 평가 테스트 통과 콘솔
---

> 생성형 AI 기능을 프로덕션에 배포하면 기존 HTTP 상태 코드와 응답 시간 모니터링만으로는 답할 수 없는 두 가지 문제가 남습니다. **"실시간으로 토큰 비용이 얼마나 빠르게 소모되고 있는가"**와 **"프롬프트나 모델 변경 후 답변이 검색 문서에서 벗어나 환각(Hallucination)을 일으키지 않는가"**입니다. Spring AI 2.0.1은 **Micrometer Observation**으로 토큰 사용량과 분산 추적(Tracing)을 자동 계측하며, **`RelevancyEvaluator`**와 **`FactCheckingEvaluator`**로 답변 품질을 자동 채점하는 LLM-as-a-Judge 파이프라인을 제공합니다. 본 글에서는 이 둘을 결합해 프로덕션 관측성과 CI 품질 회귀 테스트를 구축하는 과정을 정리합니다.

> Spring Boot 4.1.1, Spring AI 2.0.1, Kotlin 2.3.21, Prometheus, Grafana, Zipkin 환경에서 테스트했습니다. 전체 코드는 [spring-ai-examples (`observability-evaluation`)](https://github.com/cmsong111/spring-ai-examples/tree/master/observability-evaluation) 모듈에 있습니다.
{: .prompt-info }

---

## AI 관측성 및 품질 평가 통합 아키텍처

AI 서비스의 관측성과 품질 검증은 서로 보완하는 두 축으로 나누어 운영합니다. 실시간 사용자 트래픽에서는 Micrometer가 토큰 수, 추론 지연 시간, 분산 추적 Span을 자동 기록하고, 샘플링된 운영 로그나 CI 테스트 단계에서는 `EvaluationService`가 답변 품질을 채점해 통과/실패 카운터를 같은 `MeterRegistry`에 적재합니다.

```mermaid
flowchart TD
    User["클라이언트 (POST /api/ask)"] --> Service["AssistantService (RAG + ChatClient)"]
    Service --> Gemini["Google Gemini (gemini-3.5-flash-lite)"]
    Service -.->|"Micrometer Observation"| Meter["Micrometer Core"]
    Meter -->|"/actuator/prometheus"| Prom["Prometheus (9090) -> Grafana (3000)"]
    Meter -->|"Brave Spans"| Zipkin["Zipkin 분산 추적 (9411)"]
    Eval["EvaluationService (Relevancy / FactCheck)"] -.->|"통과 / 실패 카운터"| Meter
```

### Micrometer 메트릭 vs 분산 추적(Trace) vs Evaluator 역할 비교

관측성 도구를 한꺼번에 붙이면 어떤 질문에 어떤 신호를 봐야 하는지 흐려지기 쉽습니다. 세 계층의 역할과 비용 구조를 구분해 두어야 과도한 오버헤드를 피할 수 있습니다.

| 계층 | 수집 대상 | 실행 시점 및 비용 | 답할 수 있는 운영 질문 | 주요 한계 |
| :--- | :--- | :--- | :--- | :--- |
| **Micrometer 메트릭** | 토큰 카운터, `p95`/`p99` 지연 히스토그램, 평가 통과율 | 모든 요청 동기 기록 (오버헤드 매우 낮음) | 분당 토큰 소비율, 모델 응답 지연 추이, 비용 급증 알람 | 개별 요청의 프롬프트 맥락이나 병목 구간 세분화 불가 |
| **분산 추적 (Trace)** | `ChatClient`, Advisor, VectorStore, LLM 호출 Span | 샘플링 비율(운영 5~10%)에 따라 비동기 전송 | 특정 느린 요청이 벡터 DB 때문인지 Gemini 추론 때문인지 분해 | 샘플링 누락 요청은 추적 불가, 본문 기록 시 PII 노출 위험 |
| **Evaluator (`RelevancyEvaluator`)** | 질문·검색 문서·답변의 문맥 부합성과 사실 검증 점수 | 평가당 추가 LLM 호출 1회 발생 | 프롬프트·모델 변경 후 환각 증가 여부, RAG 근거 준수율 | 비결정적 채점 편차 존재, 생성 모델과 같은 심사 모델 사용 시 편향 |

**언제 `RelevancyEvaluator`를 쓰지 말아야 하는가**: 프로덕션 사용자 요청의 동기(Hot Path) 경로에서 매 응답마다 LLM 평가기를 호출해서는 안 됩니다. 응답 지연 시간과 토큰 비용이 즉시 두 배로 늘어납니다. JSON 형식이나 도구 인자처럼 결정적인 검증만 동기 경로에서 수행하고, `RelevancyEvaluator`는 운영 트래픽의 1~5% 비동기 샘플링 감사나 프롬프트·모델 업그레이드 시점의 CI 게이트에만 배치하는 것이 합리적입니다.

---

## 프로젝트 환경 및 의존성 구성

### build.gradle.kts

Spring Boot Actuator, Prometheus Micrometer 레지스트리, Brave/Zipkin 분산 추적 의존성을 추가합니다. 이미 OpenTelemetry Collector를 운영 중이라면 [Spring Boot OpenTelemetry 분산 추적 구성](/posts/opentelemetry-distributed-tracing-spring-boot/)처럼 Micrometer Tracing을 OTel 브리지로 연결할 수도 있습니다.

```kotlin
plugins {
    kotlin("jvm") version "2.3.21"
    kotlin("plugin.spring") version "2.3.21"
    id("org.springframework.boot") version "4.1.1"
    id("io.spring.dependency-management") version "1.1.7"
}

dependencies {
    implementation("org.springframework.boot:spring-boot-starter-web")
    implementation("org.springframework.boot:spring-boot-starter-actuator")
    implementation("org.springframework.ai:spring-ai-starter-model-google-genai")
    implementation("tools.jackson.module:jackson-module-kotlin")

    // 메트릭 및 분산 추적
    implementation("io.micrometer:micrometer-registry-prometheus")
    implementation("io.micrometer:micrometer-tracing-bridge-brave")
    implementation("io.zipkin.reporter2:zipkin-reporter-brave")

    developmentOnly("org.springframework.boot:spring-boot-docker-compose")

    testImplementation("org.springframework.boot:spring-boot-starter-test")
    testImplementation("org.jetbrains.kotlin:kotlin-test-junit5")
}
```

### application.yaml 설정

Spring AI의 관측성 계측을 활성화하고 `/actuator/prometheus` 엔드포인트와 Zipkin Span 전송을 설정합니다. 개발·검증 환경에서는 추적 확인을 위해 샘플링 확률을 `1.0`으로 두고, 트래픽이 많은 프로덕션에서는 `0.05`~`0.1` 수준으로 낮춥니다.

```yaml
server:
  port: 8096

spring:
  application:
    name: observability-evaluation
  ai:
    google:
      genai:
        api-key: ${SPRING_AI_GOOGLE_GENAI_API_KEY:demo-key}
        chat:
          model: gemini-3.5-flash-lite
          options:
            include-extended-usage-metadata: true

management:
  endpoints:
    web:
      exposure:
        include: health, info, prometheus
  tracing:
    sampling:
      probability: 1.0 # 개발/검증 환경에서는 100% 샘플링 (운영은 0.05~0.1 권장)
  zipkin:
    tracing:
      endpoint: http://localhost:9411/api/v2/spans
```

---

## Spring AI 자동 계측 메트릭과 Prometheus 수집

클래스패스에 Actuator와 `micrometer-registry-prometheus`가 있으면 Spring AI는 별도 AOP 코드 없이도 OpenTelemetry GenAI 시맨틱 컨벤션에 맞춰 모든 `ChatModel`과 `ChatClient` 호출을 Micrometer `Observation`으로 감쌉니다. 운영 대시보드에서 가장 먼저 살펴야 할 지표는 세 가지입니다.

1. **`gen_ai.client.token.usage` (카운터)**:
   - `gen_ai.system="google_genai"`, `gen_ai.request.model="gemini-3.5-flash-lite"`, `gen_ai.token.type` (`input`, `output`, `total`) 태그가 자동 부여됩니다. 실시간 토큰 소모 속도와 일일 과금 예측, 재시도 루프로 인한 비용 폭주 알람의 기준 지표입니다.
2. **`gen_ai.client.operation` (타이머)**:
   - 모델 API 네트워크 왕복과 순수 추론에 소요된 지연 시간을 측정합니다.
3. **`spring.ai.chat.client` (타이머)**:
   - Advisor 체인(RAG 벡터 검색, 메모리 조회, 도구 호출 등)을 포함한 백엔드 전체 처리 시간을 기록합니다. `spring.ai.chat.client`와 `gen_ai.client.operation`의 차이를 비교하면 지연 원인이 내부 벡터 DB인지 외부 Gemini API인지 즉시 구분할 수 있습니다.

![Prometheus 메트릭 curl 출력 화면](/assets/images/2026-07-23/observability-prometheus-metrics-curl.png)
_그림 1. /actuator/prometheus에서 확인한 Spring AI 자동 계측 토큰 사용량 및 작업 지연 시간 카운터_

### Grafana PromQL 대시보드 쿼리 가이드

- **분당 토큰 소비율 (Token Rate per Minute)**:
  ```promql
  sum by (gen_ai_token_type) (rate(gen_ai_client_token_usage_total[1m])) * 60
  ```
- **모델 추론 p95 지연 시간 (Latency)**:
  ```promql
  histogram_quantile(0.95, sum by (le) (rate(gen_ai_client_operation_seconds_bucket[5m])))
  ```

---

## LLM-as-a-Judge 품질 평가기: RelevancyEvaluator

문맥 기반 RAG 답변이 검색된 사내 문서를 벗어나거나 [근거 없는 환각](/posts/llm-hallucination-ground-truth-verification/)을 만들어내는지 자동 검출하기 위해 Spring AI의 **`RelevancyEvaluator`**(답변이 질문과 검색 문맥에 부합하는지)와 **`FactCheckingEvaluator`**(특정 주장이 기준 문서의 사실과 일치하는지)를 `EvaluationService`에 구성하고, 통과·실패 카운터를 Micrometer에 함께 기록합니다.

### service/EvaluationService.kt

```kotlin
@Service
class EvaluationService(
    private val assistantService: AssistantService,
    private val chatClientBuilder: ChatClient.Builder,
    meterRegistry: MeterRegistry
) {

    // 1. Relevancy Evaluator (답변이 문맥에 부합하는가?)
    private val relevancyEvaluator = RelevancyEvaluator.builder()
        .chatClientBuilder(chatClientBuilder)
        .build()

    // 2. Fact Checking Evaluator (주장이 문서에 명시된 사실인가?)
    private val factCheckingEvaluator = FactCheckingEvaluator.builder()
        .chatClientBuilder(chatClientBuilder)
        .build()

    // 평가 통과율 메트릭
    private val passCounter = meterRegistry.counter("ai.evaluation.result", "evaluator", "relevancy", "pass", "true")
    private val failCounter = meterRegistry.counter("ai.evaluation.result", "evaluator", "relevancy", "pass", "false")

    fun evaluateRelevancy(question: String): EvaluationView {
        val (answer, docs) = assistantService.askWithContext(question)

        val request = EvaluationRequest(question, docs, answer)
        val response = relevancyEvaluator.evaluate(request)

        if (response.isPass) passCounter.increment() else failCounter.increment()

        return EvaluationView(
            evaluator = "relevancy",
            target = question,
            answer = answer,
            pass = response.isPass,
            score = response.score,
            sourceDocumentIds = docs.map { it.id }
        )
    }

    fun evaluateFactCheck(claim: String): FactCheckView {
        val docs = assistantService.allReferenceDocuments()
        val request = EvaluationRequest(claim, docs, "")
        val response = factCheckingEvaluator.evaluate(request)

        return FactCheckView(
            evaluator = "fact_check",
            claim = claim,
            pass = response.isPass,
            score = response.score
        )
    }
}
```

![품질 평가기 Relevancy 및 FactCheck 결과 JSON](/assets/images/2026-07-23/observability-evaluator-curl-response.png)
_그림 2. 정상 문맥 답변은 pass: true (1.0), 거짓 주장(교육비 500만 원)은 pass: false (0.0)로 자동 판정된 콘솔_

---

## CI/CD 품질 회귀 테스트 자동화 파이프라인

프롬프트 템플릿, Advisor 설정, 모델 버전을 수정하는 PR마다 평가 통합 테스트를 자동 실행하면 품질 저하가 머지되기 전에 차단할 수 있습니다. `paths` 필터로 관련 모듈 변경 시에만 워크플로우가 돌도록 제한해 CI API 비용을 통제합니다.

### .github/workflows/ai-quality.yml

{% raw %}
```yaml
name: AI Quality Regression

on:
  pull_request:
    paths:
      - 'observability-evaluation/**'
  workflow_dispatch:

jobs:
  evaluate:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-java@v4
        with:
          distribution: temurin
          java-version: '25'
      - uses: gradle/actions/setup-gradle@v4

      - name: Run evaluation tests
        env:
          SPRING_AI_GOOGLE_GENAI_API_KEY: ${{ secrets.SPRING_AI_GOOGLE_GENAI_API_KEY }}
        run: ./gradlew :observability-evaluation:test --tests "*IntegrationTests"

      - name: Upload test report
        if: always()
        uses: actions/upload-artifact@v4
        with:
          name: evaluation-report
          path: observability-evaluation/build/reports/tests/test
```
{% endraw %}

---

## 실행 및 검증

### 단위 테스트 및 통합 테스트 수행

`gen_ai.client.token.usage` 카운터 증가, `ai.evaluation.result` 통과/실패 집계, 그리고 `RelevancyEvaluator`·`FactCheckingEvaluator`의 거짓 주장 검출 여부를 함께 검증합니다.

```bash
./gradlew :observability-evaluation:test
```

![관측성 및 품질 평가 테스트 통과 콘솔 화면](/assets/images/2026-07-23/observability-evaluation-test-pass.png)
_그림 3. 토큰 카운터 계측, RelevancyEvaluator, FactCheckingEvaluator 단위/통합 테스트 통과 콘솔_

---

## 운영 함정 및 정리

> **트레이스 내 프롬프트·PII 노출 및 동일 모델 자기 편향 주의**: Spring AI의 `spring.ai.chat.client.observations.log-prompt=true`와 `log-completion=true`는 디버깅에는 유용하지만, PII 마스킹 파이프라인이 없는 프로덕션에서 켜면 사용자 질문과 사내 기밀 발췌문이 Zipkin이나 Grafana Tempo에 평문으로 남습니다. 운영에서는 기본 비활성화 상태를 유지해야 합니다. 또한 복잡한 답변을 검증할 때 경량 생성 모델과 똑같은 모델을 심사(Judge) 모델로 쓰면 자기 확증 편향이 생길 수 있으므로, CI 회귀 테스트에서는 상위 추론 모델을 심사자로 분리하는 편이 신뢰도가 높습니다.
{: .prompt-warning }

프로덕션에 AI 관측성과 품질 평가를 적용하기 전에 아래 네 가지를 점검합니다.

- [ ] **토큰 급증 알람 설정**: 모델별 `rate(gen_ai_client_token_usage_total[5m])` 급증 알람을 걸어 재시도 버그로 인한 과금 폭주를 조기에 차단하는가?
- [ ] **운영 샘플링 및 프롬프트 로깅 통제**: `management.tracing.sampling.probability`를 `0.05`~`0.1`로 낮추고, `log-prompt`/`log-completion`은 기본 비활성화했는가?
- [ ] **평가기의 동기 경로 분리**: `RelevancyEvaluator`를 사용자 응답 경로에서 분리해 1~5% 비동기 샘플링 또는 CI PR 게이트에서만 실행하는가?
- [ ] **버전 관리되는 골든 데이터셋**: 답변 불가 질문을 포함한 20~50개의 대표 Q&A 세트를 저장소에 고정해 모델 업그레이드 전후 점수를 같은 기준으로 비교하는가?

{% linkpreview "https://docs.spring.io/spring-ai/reference/observability/index.html" %}
{% linkpreview "https://docs.spring.io/spring-ai/reference/api/testing.html" %}
