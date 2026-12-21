---
title: "Monitoring Spring AI with Micrometer and RelevancyEvaluator"
description: "Track Spring AI 2.0.1 token usage and latency in Prometheus and Grafana via Micrometer, and automate quality checks with RelevancyEvaluator."
date: 2026-07-23 12:00:00 +0900
tags: [spring-ai, gemini, prometheus, observability, testing]
alt_url: /posts/spring-ai-observability-micrometer-evaluator/
mermaid: true
image:
  path: /assets/images/2026-07-23/observability-evaluation-test-pass.png
  alt: Console output showing passing Micrometer observability and RelevancyEvaluator quality tests
---

> Shipping a generative AI feature to production leaves you with two blind spots standard HTTP metrics can't answer: how fast you're burning token budget, and whether a prompt tweak silently introduced hallucinations. Spring AI 2.0.1 instruments `ChatModel` and `ChatClient` through Micrometer Observation out of the box, and pairs that telemetry with `RelevancyEvaluator` and `FactCheckingEvaluator` for automated LLM-as-a-Judge checks.

> Tested with Spring Boot 4.1.1, Spring AI 2.0.1, Kotlin 2.3.21, Prometheus, Grafana, and Zipkin. Full source is in [spring-ai-examples (`observability-evaluation`)](https://github.com/cmsong111/spring-ai-examples/tree/master/observability-evaluation).
{: .prompt-info }

---

## Observability and evaluation architecture

Telemetry and quality checks run on two complementary tracks: Micrometer records real-time token counts, inference latency, and distributed spans on every live request, while `EvaluationService` scores sampled or CI test cases and exports pass/fail counters back into the same registry.

```mermaid
flowchart TD
    User["Client (POST /api/ask)"] --> Service["AssistantService (RAG + ChatClient)"]
    Service --> Gemini["Google Gemini (gemini-3.5-flash-lite)"]
    Service -.->|"Micrometer Observation"| Meter["Micrometer Core"]
    Meter -->|"/actuator/prometheus"| Prom["Prometheus (9090) -> Grafana (3000)"]
    Meter -->|"Brave Spans"| Zipkin["Zipkin Tracing (9411)"]
    Eval["EvaluationService (Relevancy / FactCheck)"] -.->|"Pass / Fail Counters"| Meter
```

### Micrometer metrics vs. distributed traces vs. evaluators

Wiring every telemetry layer at once without clear boundaries makes it harder to know which signal answers which incident. Each layer covers a distinct question and carries a different runtime cost:

| Layer | What it captures | Execution & cost | Questions it answers | Main weakness |
| :--- | :--- | :--- | :--- | :--- |
| **Micrometer metrics** | Token counters, `p95`/`p99` latency histograms, eval pass/fail rates | Synchronous on every request (negligible overhead) | Token burn rate per minute, latency drift, runaway-spend alerts | Cannot inspect individual prompt context or pinpoint which step stalled |
| **Distributed traces** | Spans for `ChatClient`, advisors, `VectorStore`, and model calls | Asynchronous export at a configured sampling rate (5–10% in prod) | Whether a slow turn came from vector search or Gemini inference | Unsampled requests are invisible; logging payloads risks PII leakage |
| **Evaluators (`RelevancyEvaluator`)** | Grounding and fact-checking scores against reference documents | 1 extra LLM call per evaluated response | Whether a prompt or model upgrade increased hallucinations | Non-deterministic scoring; self-confirmation bias if generator equals judge |

**When not to run `RelevancyEvaluator`**: Never invoke an LLM evaluator synchronously on the hot path of every production user request. Doing so doubles both your latency and your token bill. Run deterministic checks (JSON schema validation, required fields, tool argument bounds) inline, run LLM evaluators asynchronously on a 1–5% traffic sample, and gate prompt or model upgrades with them in CI.

---

## Project setup and configuration

### Dependencies in `build.gradle.kts`

Add Spring Boot Actuator, the Prometheus Micrometer registry, and Brave/Zipkin tracing (if you already run an OpenTelemetry Collector, you can bridge Micrometer tracing to OTel as covered in my [Spring Boot OpenTelemetry guide](/en/posts/opentelemetry-distributed-tracing-spring-boot/)):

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

    // Metrics and distributed tracing
    implementation("io.micrometer:micrometer-registry-prometheus")
    implementation("io.micrometer:micrometer-tracing-bridge-brave")
    implementation("io.zipkin.reporter2:zipkin-reporter-brave")

    developmentOnly("org.springframework.boot:spring-boot-docker-compose")

    testImplementation("org.springframework.boot:spring-boot-starter-test")
    testImplementation("org.jetbrains.kotlin:kotlin-test-junit5")
}
```

### Exposing metrics and tracing in `application.yaml`

Enable the Prometheus Actuator endpoint and Zipkin span exporter. Setting `probability: 1.0` captures every trace during local development and staging, while production clusters should drop this to `0.05`–`0.1` to keep trace storage predictable:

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
      probability: 1.0 # 100% sampling for dev/staging; lower to 0.05-0.1 in production
  zipkin:
    tracing:
      endpoint: http://localhost:9411/api/v2/spans
```

---

## Auto-instrumented Spring AI metrics in Prometheus

With Actuator and `micrometer-registry-prometheus` on the classpath, Spring AI automatically wraps every `ChatModel` and `ChatClient` call in a Micrometer `Observation` following OpenTelemetry GenAI semantic conventions. Three metrics matter most in day-to-day operations:

1. **`gen_ai.client.token.usage` (Counter)**: Tagged with `gen_ai.system="google_genai"`, `gen_ai.request.model="gemini-3.5-flash-lite"`, and `gen_ai.token.type` (`input`, `output`, or `total`). This drives real-time cost dashboards and runaway-spend alerts.
2. **`gen_ai.client.operation` (Timer)**: Measures raw model network round-trip and inference duration.
3. **`spring.ai.chat.client` (Timer)**: Measures end-to-end `ChatClient` duration including advisor overhead (RAG retrieval, chat memory lookups, and tool calls). Comparing `spring.ai.chat.client` against `gen_ai.client.operation` immediately shows whether a slowdown came from your vector database or from Gemini itself.

![Prometheus metrics output from /actuator/prometheus showing Spring AI counters](/assets/images/2026-07-23/observability-prometheus-metrics-curl.png)
_Figure 1. `/actuator/prometheus` output exposing auto-instrumented token counters and operation timers._

### Ready-to-use Grafana PromQL queries

Import these two queries into a Grafana panel backed by Prometheus to track token burn rate and inference tail latency side by side. Splitting `gen_ai_client_token_usage_total` by `gen_ai_token_type` makes it obvious when prompt bloat—such as oversized RAG chunks or growing chat history—drives up input costs faster than output generation:

- **Tokens consumed per minute by type**:
  ```promql
  sum by (gen_ai_token_type) (rate(gen_ai_client_token_usage_total[1m])) * 60
  ```
- **Model inference p95 latency**:
  ```promql
  histogram_quantile(0.95, sum by (le) (rate(gen_ai_client_operation_seconds_bucket[5m])))
  ```

---

## Automating quality checks with `RelevancyEvaluator`

To catch [hallucinations and ungrounded answers](/en/posts/llm-hallucination-ground-truth-verification/) automatically, I wire Spring AI's `RelevancyEvaluator` (does the answer address the question using the retrieved context?) and `FactCheckingEvaluator` (is a specific claim supported by the reference documents?) into `EvaluationService`, and export custom Micrometer counters for pass/fail rates. Exporting `ai.evaluation.result` alongside standard token metrics lets you graph grounding pass rates directly next to deployments and model version rollouts in Grafana, so quality regressions show up on the same dashboard as latency and cost:

```kotlin
@Service
class EvaluationService(
    private val assistantService: AssistantService,
    private val chatClientBuilder: ChatClient.Builder,
    meterRegistry: MeterRegistry
) {

    // 1. Relevancy evaluator (is the answer grounded in the retrieved context?)
    private val relevancyEvaluator = RelevancyEvaluator.builder()
        .chatClientBuilder(chatClientBuilder)
        .build()

    // 2. Fact-checking evaluator (is the claim supported by reference documents?)
    private val factCheckingEvaluator = FactCheckingEvaluator.builder()
        .chatClientBuilder(chatClientBuilder)
        .build()

    // Custom evaluation pass/fail counters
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

![JSON response from RelevancyEvaluator and FactCheckingEvaluator endpoints](/assets/images/2026-07-23/observability-evaluator-curl-response.png)
_Figure 2. Evaluator JSON responses marking a grounded answer as `pass: true (1.0)` and a fabricated claim as `pass: false (0.0)`._

---

## CI/CD quality regression workflow

Running evaluation integration tests on pull requests that touch prompts, advisors, or model versions catches quality regressions before they merge. Scoping the trigger with `paths` ensures you only spend live judge-model tokens when the relevant module actually changes, while `if: always()` on the artifact upload step preserves the JUnit HTML report even when a quality assertion fails:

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

## Verification

Run the unit and integration tests to verify that `gen_ai.client.token.usage` increments, `ai.evaluation.result` records pass/fail counts, and both evaluators flag fabricated claims reliably:

```bash
./gradlew :observability-evaluation:test
```

![Console output showing passing observability and evaluator unit and integration tests](/assets/images/2026-07-23/observability-evaluation-test-pass.png)
_Figure 3. Passing unit and integration tests for Micrometer token counters, `RelevancyEvaluator`, and `FactCheckingEvaluator`._

---

## Production caveats and checklist

> **Watch out for prompt logging and PII in traces**: Spring AI's observation config lets you enable `spring.ai.chat.client.observations.log-prompt=true` and `log-completion=true` for debugging. Leave both **disabled** in production unless your tracing backend is scrubbed for PII—otherwise raw user prompts and internal handbook excerpts end up in Zipkin or Grafana Tempo in plaintext. Also avoid using the exact same lightweight model to both generate and judge complex answers; pairing a fast generator with a stronger judge model in CI reduces self-confirmation bias.
{: .prompt-warning }

In CI pipelines, keep two practical guardrails in mind for LLM-as-a-Judge tests. First, LLM judges are non-deterministic even at low temperature, so gating a pull request on a single binary pass/fail check causes flaky builds—track a pass-rate threshold across your golden dataset (for example, failing the build only if relevancy drops below your baseline across at least 20–50 cases) rather than letting one borderline phrasing block a release. Second, separate your evaluation API key and budget alert from production traffic so a high-frequency PR loop never exhausts the quota serving live users.

Before rolling out observability and evaluation in production, verify these four items:

- [ ] **Cost alerts configured**: Alert on sudden spikes in `rate(gen_ai_client_token_usage_total[5m])` per model so a buggy retry loop can't drain your API budget overnight.
- [ ] **Sampling tuned**: Drop `management.tracing.sampling.probability` from `1.0` to `0.05`–`0.1` in production and keep prompt/completion logging off by default.
- [ ] **Evaluators off the critical path**: Run `RelevancyEvaluator` asynchronously on sampled traffic or inside CI pull-request gates, never blocking user responses.
- [ ] **Stable golden dataset**: Keep a small, version-controlled set of 20–50 representative Q&A pairs (including known unanswerable questions) so CI regression scores stay comparable across model upgrades.

{% linkpreview "https://docs.spring.io/spring-ai/reference/observability/index.html" %}
{% linkpreview "https://docs.spring.io/spring-ai/reference/api/testing.html" %}
