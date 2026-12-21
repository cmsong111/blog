---
title: "PostgreSQL PGvector와 Google GenAI Embeddings 기반 RAG 질의응답"
description: Spring AI 2.0.1에서 PostgreSQL pgvector와 Google GenAI gemini-embedding-001을 연동하고, HNSW 인덱스 차원 한계를 해결해 QuestionAnswerAdvisor 기반 RAG 질의응답을 구축합니다.
date: 2026-07-09 12:00:00 +0900
tags: [spring-ai, gemini, rag, postgresql]
alt_url: /en/posts/spring-ai-rag-pgvector-gemini-embedding/
mermaid: true
image:
  path: /assets/images/2026-07-09/rag-pgvector-test-pass.png
  alt: PGvector 및 Gemini 임베딩 RAG 질의응답 단위 및 통합 테스트 통과 콘솔
---

> 별도의 벡터 전용 데이터베이스(Pinecone, Milvus, Qdrant 등)를 새롭게 도입하면 추가 인프라 운영 비용과 기존 RDBMS 데이터와의 트랜잭션 동기화 문제가 뒤따릅니다. **PostgreSQL**에 **`pgvector`** 확장을 활성화하면 익숙한 관계형 데이터베이스 안에서 벡터 유사도 검색과 비즈니스 메타데이터 필터링을 단일 인프라로 처리할 수 있습니다. 본 글에서는 Google GenAI의 **`gemini-embedding-001`**과 PostgreSQL 17의 **`pgvector` HNSW 인덱스**를 Spring AI 2.0.1로 연동하고, **`QuestionAnswerAdvisor`**로 사내 규정 근거 기반 RAG 질의응답을 구성하는 과정을 정리합니다.

> Spring Boot 4.1.1, Spring AI 2.0.1, Kotlin 2.3.21, PostgreSQL 17(`pgvector/pgvector:pg17`), `gemini-embedding-001` 환경에서 테스트했습니다. 전체 코드는 [spring-ai-examples (`rag-pgvector`)](https://github.com/cmsong111/spring-ai-examples/tree/master/rag-pgvector) 모듈에 있습니다.
{: .prompt-info }

---

## PGvector 기반 RAG 아키텍처와 흐름

서비스 계층에서 질문 임베딩, 벡터 검색, 프롬프트 문자열 합성을 매번 직접 작성하면 비즈니스 코드가 금방 복잡해집니다. Spring AI의 `QuestionAnswerAdvisor`는 질문 수신부터 임베딩 변환, `VectorStore` 유사도 검색, 프롬프트 컨텍스트 주입까지를 `ChatClient`의 단일 Advisor로 캡슐화합니다.

```mermaid
flowchart TD
    Client["클라이언트 (POST /api/rag/ask)"] --> RagService["RagService + QuestionAnswerAdvisor"]
    RagService -->|"1. 질문 임베딩 (768차원)"| Embedding["Google GenAI (gemini-embedding-001)"]
    Embedding -->|"2. 코사인 검색 (topK=3, filter)"| PgVector["PostgreSQL 17 (pgvector HNSW)"]
    PgVector -->|"3. 검색 청크 + 프롬프트 조합"| Gemini["Google Gemini (gemini-3.5-flash-lite)"]
    Gemini -->|"4. 답변 + qa_retrieved_documents"| Client
```

`chatClient.prompt().user(question).call()`이 실행되면 `QuestionAnswerAdvisor`가 요청을 가로채 설정된 `EmbeddingModel`로 질문을 벡터화합니다. 이어서 지정한 `topK`, `similarityThreshold`, `filterExpression` 조건으로 `pgvector`를 조회해 매칭된 청크를 `{question_answer_context}` 자리에 주입하고, 검색된 원본 `Document` 목록을 응답 메타데이터(`QuestionAnswerAdvisor.RETRIEVED_DOCUMENTS`)에 함께 담아 반환합니다.

### pgvector 인덱스·거리 지표와 전용 벡터 DB 선택 기준

`pgvector`를 운영에 올릴 때는 인덱스 유형과 거리 함수, 그리고 아예 전용 벡터 DB로 분리할지 여부를 먼저 결정해야 합니다.

| 비교 항목 | 선택지 A | 선택지 B | 실무 선택 기준 |
| :--- | :--- | :--- | :--- |
| **인덱스 유형** | **HNSW** (그래프 기반) | **IVFFlat** (클러스터 기반) | HNSW는 초기 빌드 비용과 메모리가 더 들지만 데이터 증분 추가 후에도 재현율(Recall)과 조회 속도가 안정적이어서 기본 권장. IVFFlat은 메모리 제약이 크고 배치 재빌드가 가능한 정적 데이터에 적합 |
| **거리 함수** | **Cosine Distance (`<=>`)** | **L2 / Euclidean (`<->`)** | 텍스트 임베딩은 벡터 크기보다 방향(의미 유사성)이 중요하므로 코사인 거리가 기본. 벡터가 이미 L2 정규화되어 있다면 내적(`inner-product`)이나 L2도 동일한 순위를 제공 |
| **인프라 선택** | **PostgreSQL `pgvector`** | **전용 벡터 DB (Qdrant / Milvus / Pinecone)** | 수천~수천만 건 규모에서 기존 RDBMS와 ACID 트랜잭션·SQL 조인이 중요하면 `pgvector`, 수억 건 이상 수평 샤딩과 초저지연(p99 < 20ms)이 필요하면 전용 벡터 DB |

**언제 `pgvector`를 쓰지 말아야 하는가**: 수억 건 이상의 벡터를 대상으로 20ms 이하의 테일 지연시간을 보장해야 하거나, 대규모 벡터 인덱싱과 동시 쓰기 트래픽이 핵심 OLTP PostgreSQL 인스턴스의 CPU·메모리를 잠식하는 환경이라면 전용 벡터 DB를 도입하거나 최소한 벡터 전용 PostgreSQL 인스턴스로 물리 분리해야 합니다.

---

## 프로젝트 환경 및 의존성 구성

### build.gradle.kts

`spring-ai-starter-vector-store-pgvector`, PostgreSQL JDBC 드라이버, 그리고 실제 DB 기반 통합 테스트를 위한 Testcontainers 의존성을 추가합니다. Testcontainers의 `@ServiceConnection` 생명주기 설정은 [Testcontainers `@ServiceConnection` 가이드](/posts/testcontainers-service-connection/)에서 자세히 다뤘습니다.

```kotlin
plugins {
    kotlin("jvm") version "2.3.21"
    kotlin("plugin.spring") version "2.3.21"
    id("org.springframework.boot") version "4.1.1"
    id("io.spring.dependency-management") version "1.1.7"
}

dependencies {
    implementation("org.springframework.boot:spring-boot-starter-web")
    implementation("org.springframework.boot:spring-boot-starter-jdbc")
    implementation("org.springframework.ai:spring-ai-starter-model-google-genai")
    implementation("org.springframework.ai:spring-ai-starter-vector-store-pgvector")
    implementation("tools.jackson.module:jackson-module-kotlin")

    developmentOnly("org.springframework.boot:spring-boot-docker-compose")
    runtimeOnly("org.postgresql:postgresql")

    testImplementation("org.springframework.boot:spring-boot-starter-test")
    testImplementation("org.springframework.boot:spring-boot-testcontainers")
    testImplementation("org.testcontainers:postgresql")
}
```

### compose.yaml (로컬 개발용 pgvector 17 컨테이너)

```yaml
services:
  pgvector:
    image: pgvector/pgvector:pg17
    environment:
      POSTGRES_DB: rag
      POSTGRES_USER: rag
      POSTGRES_PASSWORD: rag
    ports:
      - "5432:5432"
```

---

## 실무 필수 함정과 application.yaml 튜닝

Spring AI 2.0.1 환경에서 Google GenAI 임베딩과 `pgvector`를 연동할 때 기동 직후 바로 마주치는 **두 가지 설정 함정**이 있습니다.

### 1. 임베딩 API 키 설정 분리

> **Spring AI 2.0.1 임베딩 프로퍼티 분리 문제**: 챗 모델은 `spring.ai.google.genai.api-key`를 읽지만, 임베딩 자동 구성은 **`spring.ai.google.genai.embedding.api-key`**를 별도 프로퍼티로 참조합니다. 상위 챗 키만 선언하면 임베딩 빈 초기화 시 API 키 누락 예외로 기동에 실패하므로 두 프로퍼티를 모두 명시해야 합니다.
{: .prompt-warning }

### 2. gemini-embedding-001 차원 축소 (3072차원 ➔ 768차원)

> **pgvector HNSW 2,000차원 상한 제약**: `gemini-embedding-001`의 기본 출력 차원은 3,072차원이지만, PostgreSQL `pgvector`의 `vector` 타입 HNSW 인덱스는 최대 **2,000차원**까지만 지원합니다. 3,072차원 그대로 테이블과 인덱스를 생성하면 `ERROR: column cannot be indexed with HNSW (maximum 2000 dimensions)` 오류가 발생합니다. Gemini 임베딩은 MRL(Matryoshka Representation Learning)을 지원하므로 모델과 벡터 스토어의 `dimensions`를 **768**로 맞추면 검색 품질을 유지하면서도 HNSW 인덱싱과 약 4배의 저장 공간 절감을 함께 얻을 수 있습니다.
{: .prompt-warning }

### application.yaml

임베딩 설정의 `dimensions`와 `pgvector`의 `dimensions`가 정확히 일치해야 적재 시 차원 불일치 오류가 나지 않습니다.

```yaml
server:
  port: 8094

spring:
  application:
    name: rag-pgvector
  datasource:
    url: jdbc:postgresql://localhost:5432/rag
    username: rag
    password: rag
  ai:
    google:
      genai:
        api-key: ${SPRING_AI_GOOGLE_GENAI_API_KEY}
        embedding:
          api-key: ${SPRING_AI_GOOGLE_GENAI_API_KEY} # 임베딩 전용 키 명시
          text:
            model: gemini-embedding-001
            dimensions: 768                           # 768차원으로 축소
    vectorstore:
      pgvector:
        initialize-schema: true                      # vector_store 테이블 자동 생성
        index-type: hnsw
        distance-type: cosine-distance
        dimensions: 768                              # 임베딩 차원과 반드시 일치
```

![PostgreSQL pgvector 테이블 스키마 및 HNSW 인덱스](/assets/images/2026-07-09/rag-pgvector-schema-hnsw-psql.png)
_그림 1. psql 콘솔에서 확인한 vector(768) 컬럼 및 vector_cosine_ops 기반 HNSW 인덱스 정의_

---

## QuestionAnswerAdvisor와 RAG 서비스 구현

`RagService`는 [문서 수집 ETL 파이프라인](/posts/spring-ai-rag-etl-token-text-splitter/)에서 심어 둔 부서 메타데이터(`department == 'HR'`)를 `filterExpression`으로 받아 `SearchRequest`를 구성합니다. 이후 `QuestionAnswerAdvisor`가 검색한 청크를 한국어 프롬프트에 주입하고, 응답 메타데이터에서 원본 문서 목록을 꺼내 출처와 유사도 점수(`score`)를 함께 돌려줍니다.

### service/RagService.kt

```kotlin
@Service
class RagService(
    private val vectorStore: VectorStore,
    private val chatClientBuilder: ChatClient.Builder
) {

    fun ask(question: String, filterExpression: String?): RagAnswerResponse {
        val searchRequestBuilder = SearchRequest.builder()
            .topK(3)
            .similarityThreshold(0.6)

        if (!filterExpression.isNullOrBlank()) {
            searchRequestBuilder.filterExpression(filterExpression)
        }

        val qaAdvisor = QuestionAnswerAdvisor.builder(vectorStore)
            .searchRequest(searchRequestBuilder.build())
            .userTextAdvise(
                """
                [참고 문서]
                {question_answer_context}

                [질문]
                {user_text}

                반드시 위 참고 문서의 내용에만 근거하여 한국어로 친절하게 답변하세요.
                문서에 나와 있지 않은 내용은 추측하지 말고 솔직하게 알 수 없다고 답하세요.
                """.trimIndent()
            )
            .build()

        val chatClient = chatClientBuilder.defaultAdvisors(qaAdvisor).build()
        val chatResponse = chatClient.prompt().user(question).call().chatResponse()

        val answer = chatResponse?.result?.output?.text ?: ""
        
        // Advisor가 프롬프트에 주입했던 원본 Document 목록 추출
        @Suppress("UNCHECKED_CAST")
        val retrievedDocs = chatResponse?.metadata?.get(QuestionAnswerAdvisor.RETRIEVED_DOCUMENTS) 
            as? List<Document> ?: emptyList()

        val sources = retrievedDocs.map { doc ->
            SourceDocument(
                id = doc.id,
                score = doc.score,
                text = doc.text ?: "",
                metadata = doc.metadata
            )
        }

        return RagAnswerResponse(answer, sources)
    }
}
```

---

## 실행 및 검증

### 단위 테스트 및 Testcontainers 통합 테스트 수행

Testcontainers의 `pgvector/pgvector:pg17` 컨테이너에서 스키마 자동 생성, HNSW 코사인 검색, 메타데이터 필터링, 그리고 실제 Gemini E2E RAG 흐름을 검증합니다.

```bash
./gradlew :rag-pgvector:test
```

![PGvector RAG 단위 및 통합 테스트 통과 화면](/assets/images/2026-07-09/rag-pgvector-test-pass.png)
_그림 2. PgVectorStoreContainerTests 및 Gemini RAG 질의응답 통합 테스트 통과 콘솔_

### RAG 질의응답 API 호출 및 출처 확인

사내 규정 문서를 적재한 뒤 `department == 'HR'` 필터와 함께 연차 이월 질문을 전송합니다.

```bash
curl -s -X POST http://localhost:8094/api/rag/ask \
  -H "Content-Type: application/json" \
  -d '{"question": "남은 연차는 내년으로 이월할 수 있나요?", "filterExpression": "department == '\''HR'\''"}' | jq .
```

![QuestionAnswerAdvisor 질의응답 결과 JSON 콘솔](/assets/images/2026-07-09/rag-pgvector-ask-curl.png)
_그림 3. Gemini가 검색된 취업규칙 제14조를 근거로 작성한 답변과 출처 메타데이터 JSON_

```json
{
  "answer": "아니요, 사내 취업규칙 제14조에 따라 미사용 연차는 다음 해로 이월되지 않으며, 당해 연도 내에 모두 소진하셔야 합니다.",
  "sources": [
    {
      "id": "6f0c2a81-e2bc-4189-9132-7f289d0012ab",
      "score": 0.824,
      "text": "제14조 (연차 유급휴가의 소멸) 발생일로부터 1년간 행사하지 아니한 미사용 연차유급휴가는 소멸하며 익년도로 이월되지 아니한다.",
      "metadata": {
        "author": "김남주",
        "department": "HR",
        "file_name": "employee-handbook.pdf",
        "page_number": 3
      }
    }
  ]
}
```

---

## 운영 함정 및 정리

> **운영 환경에서는 `initialize-schema: true` 비활성화 및 HNSW 필터링 주의**: 앱 기동 시 테이블을 자동 생성하는 옵션은 로컬 개발에만 두고, 프로덕션에서는 Flyway나 Liquibase 마이그레이션으로 `vector_store` 테이블과 HNSW 인덱스를 관리해야 합니다. 또한 선택도가 높은 메타데이터 필터를 HNSW 검색과 결합하면 포스트 필터링 과정에서 `topK`보다 적은 행이 반환될 수 있습니다. `pgvector` 0.8 이상에서는 `hnsw.iterative_scan = relaxed_order` 설정으로 반복 스캔을 활성화해 누락을 줄일 수 있습니다.
{: .prompt-warning }

`pgvector` 기반 RAG 서비스를 프로덕션에 배포하기 전에 아래 항목을 점검합니다.

- [ ] **임베딩·벡터 스토어 차원 일치**: `embedding.text.dimensions`와 `vectorstore.pgvector.dimensions`를 모두 `768`(또는 `vector` HNSW 상한인 2,000 이하)로 통일했는가?
- [ ] **챗·임베딩 API 키 모두 설정**: `spring.ai.google.genai.api-key`와 `spring.ai.google.genai.embedding.api-key`를 빠짐없이 주입했는가?
- [ ] **유사도 임계값(`similarityThreshold`) 보정**: 실제 사용자 질문 셋으로 코사인 임계값(보통 `0.55`~`0.65`에서 시작)을 검증해 경계 문서가 조용히 탈락하지 않는지 확인했는가?
- [ ] **스키마 마이그레이션 분리**: 운영 환경에서 `initialize-schema: false`로 전환하고 HNSW 인덱스 DDL을 마이그레이션 도구로 버전 관리하는가?

{% linkpreview "https://docs.spring.io/spring-ai/reference/api/vectordbs/pgvector.html" %}
{% linkpreview "https://github.com/pgvector/pgvector" %}
