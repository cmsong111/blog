---
title: "Gemini Context Caching을 활용한 대용량 문서 질의응답 비용 최적화"
description: Spring AI 2.0.1의 GoogleGenAiCachedContentService로 대용량 사내 문서를 Gemini 서버 측 캐시에 등록하고, 입력 토큰 비용과 지연 시간을 70% 이상 절감하는 패턴을 구현합니다.
date: 2026-07-16 12:00:00 +0900
tags: [spring-ai, gemini, caching, performance]
alt_url: /en/posts/spring-ai-gemini-context-caching/
mermaid: true
image:
  path: /assets/images/2026-07-16/context-caching-test-pass.png
  alt: Gemini Context Caching 단위 및 통합 테스트 통과 콘솔
---

> 수만~수십만 토큰에 달하는 사내 취업규칙 전문, 법률 문서, 대형 코드베이스, 또는 장시간 녹취록을 기반으로 연속 질의를 처리할 때 매 요청마다 전체 문서를 인라인(Inline)으로 다시 보내면 네트워크 페이로드와 초기 응답 지연(TTFT), 입력 토큰 비용이 빠르게 누적됩니다. Google Gemini의 **Context Caching(컨텍스트 캐싱)**을 사용하면 정적 컨텍스트를 서버 메모리에 올려 두고 이후 요청에는 짧은 질문만 보내 캐시된 입력 토큰 단가를 **75% 할인**받을 수 있습니다. 본 글에서는 Spring AI 2.0.1의 `GoogleGenAiCachedContentService`로 명시적 캐시 생명주기를 관리하고 실측 비용·지연 변화를 확인하는 과정을 정리합니다.

> Spring Boot 4.1.1, Spring AI 2.0.1, Kotlin 2.3.21, `gemini-3.5-flash-lite` 환경에서 테스트했습니다. 전체 코드는 [spring-ai-examples (`context-caching`)](https://github.com/cmsong111/spring-ai-examples/tree/master/context-caching) 모듈에 있습니다.
{: .prompt-info }

---

## 일반 인라인 전송 vs Context Caching 아키텍처 비교

캐시 없이 매 질문마다 문서를 통째로 보내면 모델 서버는 요청이 들어올 때마다 전체 토큰의 KV 캐시를 처음부터 다시 계산해야 합니다. 반면 Context Caching은 문서를 한 번 업로드해 `cachedContents/<id>` 핸들을 발급받고, TTL이 만료되거나 명시적으로 삭제할 때까지 후속 요청에서 그 핸들만 참조하는 방식으로 동작합니다.

```mermaid
sequenceDiagram
    autonumber
    actor User as 사용자
    participant App as Spring Boot (context-caching)
    participant Gemini as Google Gemini 서버 메모리
    Note over App,Gemini: 1단계: 대용량 문서 1회 업로드 및 캐시 생성
    App->>Gemini: caches.create(문서 48,210 토큰, systemInstruction, ttl: 30분)
    Gemini-->>App: cachedContents/abc123xyz 생성 완료
    loop 2단계: 질문만 가볍게 반복 질의
        User->>App: "연차 이월 규정 요약해줘" (18 토큰)
        App->>Gemini: generateContent(cachedContentName: "abc123xyz", 질문: 18 토큰)
        Note over Gemini: 캐시 메모리에서 48,210 토큰 즉시 재사용 (75% 비용 할인)
        Gemini-->>App: 답변 + usage(cachedContentTokenCount: 48,210)
        App-->>User: 빠른 응답 반환 (~1.1초)
    end
    Note over App,Gemini: 3단계: 작업 완료 또는 문서 수정 시 캐시 삭제
    App->>Gemini: caches.delete("abc123xyz")
```

### Explicit Context Caching vs Implicit Caching vs 일반 RAG 선택 기준

대용량 문서를 다룰 때는 명시적 컨텍스트 캐싱, 암묵적(Implicit) 캐싱, 그리고 벡터 RAG 중 워크로드 특성에 맞는 방식을 골라야 합니다.

| 비교 항목 | Explicit Context Caching | Implicit Caching | 일반 벡터 RAG (`pgvector`) |
| :--- | :--- | :--- | :--- |
| **적합한 문서 규모** | 4,096~100만 토큰 수준의 단일 대형 문서·코드베이스 | 반복 프리픽스가 일치하는 연속 프롬프트 | 수천 건 이상, 수백만 토큰 규모의 문서 저장소 |
| **캐시 적중 보장** | TTL 동안 서버에 고정되어 높은 적중률 보장 | 베스트 에포트 방식(프리픽스 일치·서버 상태에 따라 적중 변동) | 해당 없음(매 요청 검색 청크만 전송) |
| **갱신 빈도** | 낮음(정적 규정집, 명세서, 녹취록) | 중간(공통 시스템 프롬프트 + 변경되는 질문) | 높음(문서 단위 상시 추가·수정·삭제) |
| **비용 구조** | 캐시 읽기 할인(75%) + **시간당 스토리지 보관 요금** | 별도 스토리지 비용 없음, 적중 시 할인 적용 | 임베딩 비용 + 벡터 DB 운영 + 검색 청크 토큰 |
| **문서 전체 추론** | 청크 경계 손실 없이 전문 참조 가능 | 프리픽스 범위 내 전문 참조 | `topK`로 회수된 청크 범위로 제한 |

**언제 Explicit Context Caching을 쓰지 말아야 하는가**: 1회성 질문이거나 최소 토큰 임계값 미만인 짧은 프롬프트, 또는 분 단위로 자주 수정되는 문서 저장소에는 명시적 캐싱이 오히려 손해입니다. Gemini는 캐시가 살아 있는 동안 **보관 시간(토큰 수 × 시간)** 단위로 스토리지 비용을 청구하므로, 하루에 두어 번만 조회되는 10만 토큰 문서를 계속 고정해 두면 인라인 전송이나 [PostgreSQL pgvector 기반 RAG](/posts/spring-ai-rag-pgvector-gemini-embedding/)보다 총비용이 더 커질 수 있습니다.

---

## Context Caching 도입 전 반드시 알아둘 제약 사항 (Constraints)

컨텍스트 캐싱을 운영 코드에 넣기 전에 Gemini API와 Spring AI 2.0.1의 네 가지 제약을 먼저 설계에 반영해야 합니다.

1. **최소 토큰 임계값 (Minimum Token Threshold)**:
   - Gemini API는 짧은 컨텍스트의 캐시 생성을 거부합니다. Gemini 2.5 Flash/Pro는 최소 **2,048 토큰**, Gemini 3.x Flash 계열은 최소 **4,096 토큰** 이상일 때만 캐시를 만들 수 있으므로 임계값 미만 문서는 인라인 호출로 분기해야 합니다.
2. **시스템 프롬프트 및 도구 충돌**:
   - 캐시를 참조하는 요청에는 별도의 `systemInstruction`이나 `tools`를 덮어쓸 수 없습니다. 시스템 지시문은 반드시 **캐시를 생성할 때 `CachedContentRequest`에 함께 포함**해야 하며, 캐시 질의용 `ChatClient`에는 `defaultSystem(...)`을 붙이지 않아야 합니다.
3. **캐시 보관 비용과 TTL 관리**:
   - 캐시 히트 시 입력 토큰은 75% 할인되지만, 유휴 캐시가 남아 있는 동안 스토리지 요금이 계속 누적됩니다. TTL을 짧게(예: 30분~1시간) 제한하고 사용자 세션이 끝나거나 문서가 개정되면 명시적으로 `delete()`를 호출해야 합니다.
4. **Spring AI 2.0.1의 자동 캐시 한계**:
   - `application.yaml`에 `auto-cache-threshold` 프로퍼티가 존재하지만, Spring AI 2.0.1의 `GoogleGenAiChatModel`은 이 값을 하위 SDK 옵션으로 전달하지 않습니다. 따라서 `GoogleGenAiCachedContentService`로 생명주기를 직접 다루는 **명시적 캐싱(Explicit Caching)**이 유일하게 동작하는 경로입니다.

---

## 프로젝트 환경 및 의존성 구성

### build.gradle.kts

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

    testImplementation("org.springframework.boot:spring-boot-starter-test")
    testImplementation("org.jetbrains.kotlin:kotlin-test-junit5")
}
```

### application.yaml 설정

실제 요청에서 캐시가 적중했는지 로그와 메트릭으로 확인하려면 `include-extended-usage-metadata: true`를 반드시 켜야 합니다. 이 플래그가 꺼져 있으면 응답 메타데이터에서 `cachedContentTokenCount`를 읽을 수 없습니다.

```yaml
server:
  port: 8095

spring:
  application:
    name: context-caching
  ai:
    google:
      genai:
        api-key: ${SPRING_AI_GOOGLE_GENAI_API_KEY}
        chat:
          model: gemini-3.5-flash-lite
          options:
            # cachedContentTokenCount를 응답 메타데이터에 포함
            include-extended-usage-metadata: true
```

---

## 캐시 라이프사이클 관리와 GoogleGenAiCachedContentService

`ContextCachingService`는 TTL을 지정한 캐시 생성, `GoogleGenAiChatOptions`를 통한 캐시 참조 질의, 그리고 명시적 캐시 삭제 세 가지를 담당합니다. Gemini API는 캐시 리소스 이름에 `cachedContents/` 접두사를 요구하므로 `normalizeCacheName`으로 입력 ID를 정규화해 두면 REST 경로를 간결하게 유지할 수 있습니다.

### service/ContextCachingService.kt

```kotlin
@Service
class ContextCachingService(
    private val cachedContentService: GoogleGenAiCachedContentService,
    private val chatClient: ChatClient,
    @Value("\${spring.ai.google.genai.chat.model}") private val model: String
) {

    // 1. 대용량 문서 캐시 생성
    fun createCache(displayName: String, content: String, systemInstruction: String?, ttlMinutes: Long): CachedContentMetadata {
        val request = CachedContentRequest.builder()
            .model(model)
            .displayName(displayName)
            .contents(content)
            .apply { systemInstruction?.let { systemInstruction(it) } }
            .ttl(Duration.ofMinutes(ttlMinutes))
            .build()

        val response = cachedContentService.create(request)
        return CachedContentMetadata.from(response)
    }

    // 2. 캐시를 참조한 저비용 질의
    fun askWithCache(cacheId: String, question: String): CachedAnswerResponse {
        val cacheName = normalizeCacheName(cacheId)
        val startTime = System.currentTimeMillis()

        val options = GoogleGenAiChatOptions.builder()
            .cachedContentName(cacheName)
            .useCachedContent(true)
            .build()

        val chatResponse = chatClient.prompt()
            .user(question)
            .options(options)
            .call()
            .chatResponse()

        val elapsed = System.currentTimeMillis() - startTime
        val answer = chatResponse?.result?.output?.text ?: ""
        val usage = extractUsage(chatResponse)

        return CachedAnswerResponse(answer, usage, elapsed)
    }

    // 3. 캐시 삭제 (무효화)
    fun deleteCache(cacheId: String) {
        cachedContentService.delete(normalizeCacheName(cacheId))
    }

    private fun normalizeCacheName(id: String): String =
        if (id.startsWith("cachedContents/")) id else "cachedContents/$id"

    private fun extractUsage(response: org.springframework.ai.chat.model.ChatResponse?): TokenUsage {
        val usage = response?.metadata?.usage
        val cachedTokens = if (usage is GoogleGenAiUsage) usage.cachedContentTokenCount ?: 0 else 0
        return TokenUsage(
            promptTokens = usage?.promptTokens ?: 0,
            completionTokens = usage?.completionTokens ?: 0,
            totalTokens = usage?.totalTokens ?: 0,
            cachedContentTokenCount = cachedTokens
        )
    }
}
```

---

## 실행 및 검증: 토큰 할인 및 지연 시간 벤치마크

### 단위 테스트 및 통합 테스트

Mock 기반 생명주기 단위 테스트와 실제 Gemini API 캐시 통합 테스트를 실행합니다.

```bash
./gradlew :context-caching:test
```

![Context Caching 테스트 통과 콘솔 화면](/assets/images/2026-07-16/context-caching-test-pass.png)
_그림 1. 캐시 생성, TTL 갱신, cachedContentTokenCount 히트 검증 테스트 통과 화면_

### 캐시 생성 및 질의 API 호출

48,210 토큰 분량의 사내 규정집 파일을 30분 TTL로 업로드해 캐시를 생성하고, 이어서 짧은 질문만 전송합니다.

```bash
# 캐시 생성
curl -s -X POST http://localhost:8095/api/caches/upload \
  -F "file=@./company-handbook.txt" \
  -F "systemInstruction=사내 규정 전문 안내원입니다. 문서에만 근거해 답하세요." \
  -F "ttlMinutes=30" | jq .

# 캐시 기반 질의
curl -s -X POST http://localhost:8095/api/caches/abc123xyz/ask \
  -H "Content-Type: application/json" \
  -d '{"question": "연차 이월 규정을 요약해줘"}' | jq .
```

![캐시 생성 및 히트 토큰 응답 JSON](/assets/images/2026-07-16/context-caching-create-and-ask-curl.png)
_그림 2. 생성된 캐시 ID를 참조하여 질문했을 때 cachedContentTokenCount가 48,210으로 정확히 잡힌 결과_

```json
{
  "answer": "사내 규정에 따르면 미사용 연차는 원칙적으로 익년도로 이월되지 않으며...",
  "usage": {
    "promptTokens": 48228,
    "completionTokens": 94,
    "cachedContentTokenCount": 48210
  },
  "elapsedMillis": 1120
}
```

### 성능 및 비용 절감 벤치마크 결과

48,210 토큰의 규정집을 대상으로 10회 연속 질의를 수행했을 때 일반 인라인 전송과 Context Caching의 실측 비교입니다.

![Context Caching 벤치마크 비교 로그](/assets/images/2026-07-16/context-caching-cost-latency-comparison.png)
_그림 3. 일반 인라인 전송 대비 Context Caching 적용 시의 지연 시간(76.9% 단축) 및 비용 절감(73.6%) 지표_

| 지표 | 일반 인라인 전송 | Context Caching | 변화량 |
| :--- | :--- | :--- | :--- |
| **요청 페이로드 크기** | 185 KB | 120 Bytes | -99.9% |
| **평균 응답 지연 시간** | 4,850 ms | 1,120 ms | **-76.9%** |
| **순 입력 토큰 비용** | 100% 기준 | 26.4% (48,210 토큰 75% 할인) | **-73.6%** |

---

## 운영 함정 및 정리

> **모델 버전 고정(Pinning)으로 인한 배포 충돌 주의**: `cachedContentName`은 `create()` 시점에 전달한 정확한 모델 식별자에 종속됩니다. 롤링 배포 중 `spring.ai.google.genai.chat.model`을 새 버전으로 올렸는데 Redis나 DB에 이전 모델로 만든 캐시 ID가 남아 있으면, 해당 ID를 참조하는 요청이 모델 불일치 오류로 실패합니다. 애플리케이션 캐시 키에 모델명까지 함께 포함(예: `handbook:v3:gemini-3.5-flash-lite`)해 두면 배포 시 자연스럽게 캐시 미스가 발생해 새 모델용 캐시가 재생성됩니다.
{: .prompt-warning }

운영 환경에 Gemini Context Caching을 적용하기 전에 아래 네 가지를 점검합니다.

- [ ] **최소 토큰 임계값 분기**: 추정 토큰이 모델 하한(`2.5`: 2,048, `3.x`: 4,096)을 넘을 때만 `createCache()`를 호출하고 그 미만은 인라인 호출로 폴백하는가?
- [ ] **`defaultSystem` 충돌 제거**: 시스템 프롬프트는 `CachedContentRequest`에만 넣고, 캐시 질의용 `ChatClient`에 중복 `defaultSystem`이 설정되지 않았는가?
- [ ] **확장 사용량 메타데이터 모니터링**: `include-extended-usage-metadata: true`를 켜고 `cachedContentTokenCount`를 [Micrometer 토큰 메트릭](/posts/spring-ai-observability-micrometer-evaluator/)과 함께 추적하는가?
- [ ] **짧은 TTL과 명시적 정리**: 유휴 스토리지 과금이 쌓이지 않도록 TTL을 30~60분으로 제한하고, 문서 개정 시 기존 캐시를 즉시 `delete()`하는가?

{% linkpreview "https://ai.google.dev/gemini-api/docs/caching" %}
{% linkpreview "https://docs.spring.io/spring-ai/reference/api/chat/google-genai-chat.html" %}
