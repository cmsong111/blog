---
title: "ToolSearchToolCallingAdvisor와 동적 도구 검색 최적화"
description: Spring AI 2.0의 ToolSearchToolCallingAdvisor와 LuceneToolIndex를 연동하여, 수십 개의 도구 중 사용자의 질문과 관련된 도구만 동적으로 모델에 주입함으로써 프롬프트 토큰 비용을 60% 이상 절감하는 엔지니어링 패턴을 구축합니다.
date: 2026-05-28 12:00:00 +0900
tags: [spring-ai, gemini, tool-calling, performance]
alt_url: /en/posts/spring-ai-gemini-tool-search-discovery/
mermaid: true
image:
  path: /assets/images/2026-05-28/tool-search-test-pass.png
  alt: 동적 도구 검색 단위 및 통합 토큰 비교 테스트 통과 콘솔
---

> AI 에이전트가 호출할 수 있는 사내 도구(`@Tool`)가 주문 조회, 취소, 반품, 배송 추적, 재고 확인, 쿠폰 발급 등으로 수십 개 이상 늘어나면, 모든 도구의 JSON Schema를 매 요청마다 프롬프트에 정적으로 실어 보내는 방식은 토큰 비용과 도구 오선택(Misrouting) 측면에서 한계에 부딪힙니다. Spring AI 2.0은 검색 메타 도구만 먼저 노출하고 필요한 도구만 런타임에 동적 주입하는 `ToolSearchToolCallingAdvisor`를 제공합니다. 이 글에서는 `LuceneToolIndex` 기반 동적 도구 검색을 구성하고, 20개 도구 환경에서 정적 등록 대비 프롬프트 토큰을 65.5% 절감한 측정 결과와 운영 기준을 정리합니다.

> Spring Boot 4.1.1, Spring AI 2.0.1, Apache Lucene 9.12.0, Kotlin 2.3.21, `gemini-3.5-flash-lite` 환경에서 검증한 내용입니다.
{: .prompt-info }

---

## 정적 도구 등록의 한계와 동적 도구 검색 선택 기준

도구가 20개만 되어도 전체 도구의 JSON Schema 명세는 단일 요청당 약 1,500~2,000 토큰에 달합니다. 더 큰 문제는 이 스키마 비용이 대화 시작 시 한 번만 과금되는 것이 아니라, 다회전(Multi-turn) 대화나 도구 호출 루프가 반복될 때마다 **모든 LLM 왕복 요청에 중복 포함**된다는 점입니다. 여기에 서로 비슷한 이름과 파라미터를 가진 도구가 수십 개 쌓이면, 모델이 유사한 도구를 잘못 호출하거나 파라미터를 혼동하는 오선택(Misrouting) 확률도 함께 높아집니다.

`ToolSearchToolCallingAdvisor`는 초기 등록 단계에서 모든 도구를 한꺼번에 주입하는 대신, **검색 → 선택 주입 → 실행**의 2단계 탐색 루프로 전환합니다:

```mermaid
sequenceDiagram
    autonumber
    actor User as 사용자
    participant App as ChatClient + LuceneToolIndex
    participant Gemini as Google Gemini
    participant Tool as CommerceTools
    User->>App: "운송장 4021-5678-0002 택배 어디쯤이야?"
    App->>Gemini: 1회차: [toolSearchTool]만 노출
    Gemini-->>App: toolSearchTool("택배 운송장 배송 추적")
    Note over App: BM25 검색 -> [trackParcel] 선택
    App->>Gemini: 2회차: [toolSearchTool, trackParcel] 주입
    Gemini-->>App: trackParcel("4021-5678-0002")
    App->>Tool: trackParcel 실행
    Tool-->>App: "대전 허브 간선상차"
    App->>Gemini: 도구 결과 전달 -> 최종 답변 생성
    App-->>User: 200 OK
```

1. **초기 노출 최소화**: 첫 턴에는 모델에게 검색 메타 도구인 `toolSearchTool` 단 1개만 노출해 프롬프트 크기를 최소화합니다.
2. **BM25 기반 필요 도구 검색**: 모델이 질문 의도에 맞는 검색 쿼리를 넘기면, 애플리케이션 내부의 `LuceneToolIndex`가 등록된 도구 설명을 BM25 점수로 평가해 상위 `maxResults`(예: 3개)만 추려냅니다.
3. **선택적 주입과 세션 캐싱**: 다음 턴에 검색된 도구 스키마만 주입해 실제 비즈니스 도구를 실행하며, 같은 세션 안에서는 이미 찾은 도구를 재사용합니다.

### 정적 전체 도구 주입 vs 동적 Tool Search 선택 기준

| 비교 항목 | 정적 전체 도구 주입 (Static) | 동적 도구 검색 (`ToolSearchToolCallingAdvisor`) |
| :--- | :--- | :--- |
| **적합한 도구 규모** | 소규모 카탈로그 (5~10개 이하) | 중·대규모 카탈로그 (15~20개 이상, MCP 서버 다중 연동) |
| **턴당 프롬프트 토큰** | 도구 수에 비례해 매 왕복마다 선형 증가 | `toolSearchTool` + 검색된 소수 도구만 전송 |
| **초기 응답 지연(왕복 수)** | 최소 2회 왕복 (도구 호출 → 최종 답변) | 최소 3회 왕복 (도구 검색 1회 추가) |
| **도구 오선택(Misrouting) 위험** | 도구 수가 많을수록 급증 | 후보를 상위 2~3개로 좁혀 오선택 완화 |
| **Context Caching 궁합** | 고정 스키마에 Context Caching 결합 유리 | 턴마다 주입 도구가 달라 프리픽스 캐시 적중률 저하 |

**언제 동적 도구 검색을 쓰지 말아야 하는가**: 노출할 도구가 5~10개 이하로 작고 스키마도 단순하다면, 검색 왕복 1회를 추가하는 동적 방식보다 모든 도구를 정적으로 등록하는 편이 응답 속도와 비용 모두 유리합니다. 특히 고정된 소수 도구 세트를 반복 호출하는 워크로드라면 정적 등록과 Context Caching을 결합하는 것이 더 효과적입니다. 동적 검색은 도구 수가 15~20개를 넘거나 여러 [MCP 서버](/posts/spring-ai-mcp-client-architecture/)에서 수십 개의 도구를 집계할 때 실질적인 이득을 냅니다.

---

## 프로젝트 환경 및 도구 호출 상한 설정

본 실습 코드는 [spring-ai-examples (tool-search)](https://github.com/cmsong111/spring-ai-examples/tree/master/tool-search) 모듈을 기반으로 합니다.

### build.gradle.kts

Lucene 기반의 BM25 키워드 색인을 위해 `lucene-core` 및 `lucene-queryparser` 의존성을 추가합니다:

```kotlin
plugins {
    kotlin("jvm") version "2.3.21"
    kotlin("plugin.spring") version "2.3.21"
    id("org.springframework.boot") version "4.1.1"
    id("io.spring.dependency-management") version "1.1.7"
}

dependencies {
    implementation("org.springframework.boot:spring-boot-starter-web")
    implementation("org.springframework.ai:spring-ai-starter-model-google-genai")
    implementation("tools.jackson.module:jackson-module-kotlin")

    // Lucene 기반 도구 색인
    implementation("org.apache.lucene:lucene-core:9.12.0")
    implementation("org.apache.lucene:lucene-queryparser:9.12.0")

    testImplementation("org.springframework.boot:spring-boot-starter-test")
    testImplementation("org.jetbrains.kotlin:kotlin-test-junit5")
}
```

### application.yaml 설정

동적 검색은 모델이 원하는 도구를 찾지 못할 때 `toolSearchTool`을 반복 호출할 위험이 있으므로, 도구별·전체 호출 횟수 상한과 초과 시 동작(`return-error-response`)을 반드시 함께 지정합니다:

```yaml
server:
  port: 8090

spring:
  application:
    name: tool-search
  ai:
    google:
      genai:
        api-key: ${SPRING_AI_GOOGLE_GENAI_API_KEY:demo-key}
        chat:
          model: gemini-3.5-flash-lite
    tools:
      throw-exception-on-error: false
      limits:
        max-calls-per-tool-default: 3
        max-total-tool-calls: 10
        max-calls-per-tool:
          toolSearchTool: 5
        on-limit-exceeded: return-error-response
```

---

## LuceneToolIndex와 ToolSearchToolCallingAdvisor 구성

Spring AI는 세 가지 `ToolIndex` 구현체를 제공합니다. 도구 수와 임베딩 인프라 유무에 따라 선택합니다:

| `ToolIndex` 구현체 | 매칭 방식 | 추가 의존성 | 적합한 환경 |
| :--- | :--- | :--- | :--- |
| **`RegexToolIndex`** | 단순 정규식·키워드 매칭 | 없음 | 네이밍 규칙이 고정된 소규모 프로토타입 |
| **`LuceneToolIndex`** | 인메모리 역색인 + BM25 점수 | `lucene-core` | **20~500개 도구, 네트워크 지연 0ms (권장)** |
| **`VectorToolIndex`** | 임베딩 코사인 유사도 | `VectorStore` + 임베딩 모델 | 표현이 매우 다양한 대규모 카탈로그 |

또한 세션별로 색인된 도구 캐시가 무한정 증식하지 않도록 **LRU(최대 500 세션)**와 **TTL(30분)** 정책을 결합한 `CompositeEvictionStrategy`를 설정합니다:

### config/ChatClientConfig.kt

```kotlin
package io.github.cmsong111.tool_search.config

import io.github.cmsong111.tool_search.advisor.ToolTraceAdvisor
import org.springframework.ai.chat.client.ChatClient
import org.springframework.ai.chat.client.advisor.toolsearch.ToolSearchToolCallingAdvisor
import org.springframework.ai.model.tool.ToolCallingManager
import org.springframework.ai.tool.toolsearch.ToolIndex
import org.springframework.ai.tool.toolsearch.eviction.CompositeEvictionStrategy
import org.springframework.ai.tool.toolsearch.eviction.LruEvictionStrategy
import org.springframework.ai.tool.toolsearch.eviction.TtlEvictionStrategy
import org.springframework.ai.tool.toolsearch.index.lucene.LuceneToolIndex
import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Configuration
import java.time.Duration

@Configuration
class ChatClientConfig {

    private val systemPrompt = "당신은 쇼핑몰 통합 고객 지원 AI 어시스턴트입니다. 실시간 정보는 도구를 사용해 확인 후 답변하세요."

    @Bean
    fun toolIndex(): ToolIndex = LuceneToolIndex(0.25f) // 최소 유사도 점수 0.25 이상만 반환

    @Bean
    fun dynamicChatClient(
        builder: ChatClient.Builder,
        toolCallingManager: ToolCallingManager,
        toolIndex: ToolIndex
    ): ChatClient {
        val toolSearchAdvisor = ToolSearchToolCallingAdvisor.builder()
            .toolCallingManager(toolCallingManager)
            .toolIndex(toolIndex)
            .maxResults(3) // 검색 1회당 주입할 최대 도구 수
            .evictionStrategy(
                CompositeEvictionStrategy(
                    LruEvictionStrategy(500),
                    TtlEvictionStrategy(Duration.ofMinutes(30))
                )
            )
            .build()

        return builder
            .defaultSystem(systemPrompt)
            // ToolSearchAdvisor가 기본 ToolCallingAdvisor를 대체함
            .defaultAdvisors(toolSearchAdvisor, ToolTraceAdvisor())
            .build()
    }
}
```

---

## 턴별 주입 도구 추적: ToolTraceAdvisor 구현

도구 호출 루프가 진행되는 동안 각 반복(Iteration)마다 모델에게 실제로 전달된 도구 목록과 토큰 사용량을 관측하기 위해 `CallAdvisor`를 구현합니다:

### advisor/ToolTraceAdvisor.kt

```kotlin
package io.github.cmsong111.tool_search.advisor

import org.slf4j.LoggerFactory
import org.springframework.ai.chat.client.ChatClientRequest
import org.springframework.ai.chat.client.ChatClientResponse
import org.springframework.ai.chat.client.advisor.ToolCallingAdvisor
import org.springframework.ai.chat.client.advisor.api.CallAdvisor
import org.springframework.ai.chat.client.advisor.api.CallAdvisorChain
import org.springframework.ai.model.tool.ToolCallingChatOptions

class ToolTraceAdvisor : CallAdvisor {

    private val log = LoggerFactory.getLogger(javaClass)

    override fun adviseCall(chatClientRequest: ChatClientRequest, callAdvisorChain: CallAdvisorChain): ChatClientResponse {
        val toolNames = (chatClientRequest.prompt().options as? ToolCallingChatOptions)
            ?.toolCallbacks
            ?.map { it.toolDefinition.name() }
            .orEmpty()

        val response = callAdvisorChain.nextCall(chatClientRequest)

        val usage = response.chatResponse()?.metadata?.usage
        val round = IterationTrace(
            toolsSentToModel = toolNames,
            promptTokens = usage?.promptTokens ?: 0,
            completionTokens = usage?.completionTokens ?: 0
        )
        (chatClientRequest.context()[TRACE_KEY] as? ToolTrace)?.iterations?.add(round)
        log.debug("[ToolTrace] tools sent ({}): {}, promptTokens={}", toolNames.size, toolNames, round.promptTokens)

        return response
    }

    override fun getName(): String = "ToolTraceAdvisor"

    // ToolCallingAdvisor 안쪽에서 반복마다 실행되도록 순서 지정
    override fun getOrder(): Int = ToolCallingAdvisor.DEFAULT_ORDER + 1

    companion object {
        const val TRACE_KEY = "toolTrace"
    }
}

class ToolTrace {
    val iterations: MutableList<IterationTrace> = mutableListOf()
}

data class IterationTrace(
    val toolsSentToModel: List<String>,
    val promptTokens: Int,
    val completionTokens: Int
)
```

![ToolTraceAdvisor 반복 실행 및 도구 주입 로그](/assets/images/2026-05-28/tool-search-advisor-iteration-trace.png)
_그림 1. ToolTraceAdvisor를 통해 1회차(toolSearchTool 1개) ➔ 2회차(trackParcel 2개)로 최소 도구만 주입되는 로그_

---

## 실행 및 검증: 정적 등록 vs 동적 검색 토큰 비교

### 단위 테스트 및 통합 테스트

20개의 비즈니스 도구(주문 5종, 고객 5종, 유틸리티 10종) 환경에서 정적 등록과 동적 검색의 도구 노출 흐름을 검증합니다:

```bash
./gradlew :tool-search:test
```

![동적 도구 검색 테스트 통과 콘솔](/assets/images/2026-05-28/tool-search-test-pass.png)
_그림 2. ToolSearchFlowTests 및 실제 Gemini 토큰 사용량 비교 통합 테스트 통과 화면_

### 비교 엔드포인트 호출

동일한 질문(`"운송장 4021-5678-0002 택배 지금 어디쯤이야?"`)에 대해 두 모드를 연속 실행하여 토큰 차이를 비교합니다:

```bash
curl -s -G "http://localhost:8090/api/tool-search/compare" \
  --data-urlencode "question=운송장 4021-5678-0002 택배 어디쯤이야?" | jq .
```

![정적 등록 vs 동적 도구 검색 토큰 비교 API 결과](/assets/images/2026-05-28/tool-search-compare-api-curl.png)
_그림 3. 20개 도구 정적 등록(3,420 토큰) 대비 동적 도구 검색(1,180 토큰)의 토큰 소모량 비교_

```json
{
  "question": "운송장 4021-5678-0002 택배 어디쯤이야?",
  "static": {
    "mode": "static",
    "registeredToolCount": 20,
    "totalPromptTokens": 3420
  },
  "dynamic": {
    "mode": "dynamic",
    "totalPromptTokens": 1180
  }
}
```

### 토큰 절감 분석

- **정적 등록**: 매 턴마다 20개 도구의 스키마(약 1,700 토큰)가 고정 전달되어 2회 왕복 시 총 **3,420 프롬프트 토큰**이 소모되었습니다.
- **동적 검색**: 1회차에는 `toolSearchTool` 1개(320 토큰), 2회차와 3회차에는 검색된 `trackParcel`을 포함한 2개(430 토큰)만 전달되어 총 **1,180 프롬프트 토큰**으로 처리되었습니다.
- **결과**: 도구가 20개인 환경에서 약 **65.5%의 프롬프트 토큰 절감**을 달성했으며, 사내 도구가 50~100개 이상으로 늘어날수록 절감 효과는 더욱 극대화됩니다.

---

## 운영 함정과 프로덕션 체크리스트

> **운영 함정: BM25 어휘 불일치와 무제한 검색 루프**  
> `LuceneToolIndex`는 도구 이름과 `@Tool(description = ...)` 문자열에 대한 BM25 어휘 매칭으로 동작합니다. 설명을 `"주문 처리"`처럼 추상적으로 적어두면 사용자가 `"택배"`, `"운송장"`, `"배송 조회"`라고 물을 때 검색 점수가 임계값(`0.25f`)에 미달해 도구를 찾지 못합니다. 도메인 동의어를 `@Tool` 설명에 명시하고, `spring.ai.tools.limits`로 `toolSearchTool` 최대 호출 횟수를 제한해 검색 실패 시 무한 루프에 빠지지 않도록 방어해야 합니다.
{: .prompt-warning }

프로덕션에 동적 도구 검색을 도입하기 전에 아래 항목을 점검합니다:

- [ ] `spring.ai.tools.limits`(`max-calls-per-tool`, `max-total-tool-calls`, `on-limit-exceeded: return-error-response`)로 검색 무한 루프를 차단했는가?
- [ ] `CompositeEvictionStrategy`(LRU + TTL)를 적용해 세션별 발견 도구 캐시의 힙 메모리 누수를 막았는가?
- [ ] `@Tool(description = ...)`에 도메인 동의어를 충분히 기재하고, 실제 사용자 질의로 `LuceneToolIndex` 최소 점수(`0.25f`)를 검증했는가?
- [ ] 토큰 절감뿐 아니라 추가 검색 왕복 1회로 늘어나는 지연 시간(p50/p95)을 함께 측정해 도구 수 임계점(15~20개 이상)에 맞는지 확인했는가?

### 참고 자료

{% linkpreview "https://docs.spring.io/spring-ai/reference/api/tools.html" %}

{% linkpreview "https://docs.spring.io/spring-ai/reference/api/advisors.html" %}
