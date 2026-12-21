---
title: "문서 수집 ETL 파이프라인과 TokenTextSplitter를 활용한 사내 문서 청킹"
description: Spring AI 2.0.1의 DocumentReader와 TokenTextSplitter로 사내 PDF·Markdown 문서를 추출하고, 한글 깨짐을 막는 문장 단위 ChunkOverlapTransformer 기반 RAG 파이프라인을 구축합니다.
date: 2026-07-02 12:00:00 +0900
tags: [spring-ai, rag, ai]
alt_url: /en/posts/spring-ai-rag-etl-token-text-splitter/
mermaid: true
image:
  path: /assets/images/2026-07-02/rag-etl-test-pass.png
  alt: Spring AI RAG ETL 파이프라인 및 청킹 단위/통합 테스트 통과 콘솔
---

> RAG(검색 증강 생성) 시스템을 구축할 때 대다수의 엔지니어는 고성능 LLM이나 벡터 데이터베이스 선정에 집중하지만, 실제 검색 품질과 답변 정확도의 상당 부분은 **"사내 문서를 어떻게 읽고, 어떤 크기로 자르며, 어떤 메타데이터를 부여했는가(ETL 파이프라인)"**에서 결정됩니다. 문서를 너무 크게 자르면 불필요한 노이즈가 주입되어 LLM이 핵심을 놓치고, 너무 잘게 자르면 문맥(Context)이 유실되어 질문과 매칭되지 않습니다. 본 글에서는 Spring AI 2.0.1의 **`DocumentReader`**, **`TokenTextSplitter`**, 그리고 문장 경계를 보존하는 커스텀 **`ChunkOverlapTransformer`**를 결합해 사내 문서 수집 ETL 파이프라인을 구축하는 과정을 정리합니다.

> Spring Boot 4.1.1, Spring AI 2.0.1, Kotlin 2.3.21, Java 25 환경에서 테스트했습니다. 전체 예제 코드는 [spring-ai-examples (`rag-etl`)](https://github.com/cmsong111/spring-ai-examples/tree/master/rag-etl) 모듈에서 확인할 수 있습니다.
{: .prompt-info }

---

## Spring AI 문서 ETL 파이프라인 흐름

Spring AI는 문서 수집 과정을 `DocumentReader`(Extract), `DocumentTransformer`(Transform), `DocumentWriter`(Load)라는 세 가지 함수형 인터페이스로 추상화합니다. 각 단계를 작고 조합 가능한 컴포넌트로 분리해 두면 벡터 데이터베이스를 띄우거나 임베딩 API 비용을 쓰지 않고도 청킹 결과와 메타데이터 보존 여부를 단위 테스트로 빠르게 검증할 수 있습니다.

```mermaid
flowchart TD
    File["사내 문서 (PDF / Markdown / TXT)"] --> Reader["1. DocumentReader (Extract)"]
    Reader --> Splitter["2. TokenTextSplitter (토큰 청킹)"]
    Splitter --> Overlap["3. ChunkOverlapTransformer (문장 오버랩)"]
    Overlap --> Enricher["4. SourceMetadataEnricher (부서 / 작성자)"]
    Enricher --> Chunks["5. 정제된 Chunks (DTO / VectorStore)"]
```

1. **Extract (`DocumentReader`)**: 원본 파일 바이너리에서 텍스트와 기본 메타데이터(파일명, 페이지 번호)를 추출해 `Document` 객체 목록을 생성합니다.
2. **Transform (`TokenTextSplitter`)**: 임베딩 모델의 입력 토큰 한도에 맞추어 목표 토큰 수(`chunkSize`) 기준으로 본문을 분할합니다.
3. **Context Preservation (`ChunkOverlapTransformer`)**: 청크 경계에서 문맥이 끊어지는 문제를 줄이기 위해 직전 청크의 마지막 1~2문장을 다음 청크 앞에 덧붙입니다.
4. **Metadata Enrichment (`SourceMetadataEnricher`)**: 벡터 검색 필터링과 사내 권한 통제(RBAC)에 필요한 `department`, `author`, `chunk_index`, `ingested_at` 메타데이터를 주입합니다.

### 청킹 전략 비교와 도입을 피해야 하는 경우

문서 특성에 따라 청킹 방식의 장단점이 뚜렷하게 갈립니다. 아래 기준표로 팀의 문서 구조에 맞는 전략을 먼저 고릅니다.

| 청킹 전략 | 분할 기준 | 적합한 문서 유형 | 주요 한계 |
| :--- | :--- | :--- | :--- |
| **고정 크기 청킹** | 글자 수(`String.length`) | 영어 위주의 단순 프로토타입 | 한글·CJK 멀티바이트 토큰 편차를 무시하고 단어 중간을 절단 |
| **토큰 기반 (`TokenTextSplitter`)** | 토크나이저 토큰 예산 + 문장부호 힌트 | 일반 PDF, 사내 규정집, 한·영 혼용 문서 | Spring AI 2.0.1 기준 내장 `chunkOverlap` 옵션 부재 |
| **시맨틱 / 헤딩 기반 청킹** | 의미 유사도 급변 지점 또는 마크다운 헤딩(`#`, `##`) | 구조가 깔끔한 기술 문서·위키, 주제 전환이 잦은 장문 | 시맨틱 분할은 추가 임베딩 호출 비용 발생, 긴 섹션은 여전히 토큰 한도 초과 가능 |
| **청킹 생략 (전체 컨텍스트)** | 원본 문서 통째로 전달 | 분기 1회 수준으로 바뀌는 5만~10만 토큰 이하 단일 문서 | 반복 질의 시 [Gemini Context Caching](/posts/spring-ai-gemini-context-caching/) 없이는 입력 비용 급증 |

**언제 청킹 ETL 파이프라인을 쓰지 말아야 하는가**: 지식 베이스가 분기에 한 번 바뀌는 40페이지짜리 사내 규정집 한 권뿐이라면, 문서를 잘라 벡터 DB에 적재하는 파이프라인은 불필요한 운영 포인트만 늘립니다. 이 규모에서는 문서 전체를 서버 측 컨텍스트 캐싱에 올려 질의하는 편이 청크 경계 유실도 없고 구현 코드도 훨씬 단순합니다. 반대로 문서가 수백~수천 건으로 늘어나고 부서별 접근 제어나 부분 갱신이 필요하다면 지금 구성하는 ETL 파이프라인이 필수입니다.

---

## 프로젝트 환경 및 의존성 구성

### build.gradle.kts

PDF 파싱을 위한 `spring-ai-pdf-document-reader`(Apache PDFBox 기반)와 마크다운 파서(`spring-ai-markdown-document-reader`)를 추가합니다.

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
    implementation("org.springframework.ai:spring-ai-pdf-document-reader")
    implementation("org.springframework.ai:spring-ai-markdown-document-reader")
    implementation("tools.jackson.module:jackson-module-kotlin")

    testImplementation("org.springframework.boot:spring-boot-starter-test")
    testImplementation("org.jetbrains.kotlin:kotlin-test-junit5")
}
```

---

## 파일 포맷별 DocumentReader 선택

업로드된 파일의 확장자에 따라 적절한 `DocumentReader`를 선택하면 이후 변환 단계는 원본 포맷을 몰라도 일관된 `List<Document>`만 다루면 됩니다.

```kotlin
fun readDocuments(file: MultipartFile): List<Document> {
    val filename = file.originalFilename ?: "document.txt"
    val resource = ByteArrayResource(file.bytes)

    return when {
        filename.endsWith(".pdf", ignoreCase = true) -> {
            PagePdfDocumentReader(resource, PdfDocumentReaderConfig.builder().build()).read()
        }
        filename.endsWith(".md", ignoreCase = true) -> {
            MarkdownDocumentReader(resource, MarkdownDocumentReaderConfig.builder().build()).read()
        }
        else -> {
            TextReader(resource).apply { customMetadata["file_name"] = filename }.read()
        }
    }
}
```

- **`PagePdfDocumentReader`**: PDF의 각 페이지를 개별 `Document`로 생성하면서 `page_number` 메타데이터를 자동 기록합니다. 이 값을 수집 단계부터 보존해 두어야 이후 RAG 질의응답에서 정확한 출처 페이지를 함께 반환할 수 있습니다.
- **`MarkdownDocumentReader`**: 마크다운의 헤딩과 코드 블록, 수평선 구조를 읽어 문서 단위를 나눕니다. 일반 텍스트 파일(`TextReader`)처럼 별도 파일명 메타데이터가 자동으로 붙지 않는 경로에는 `customMetadata`에 `file_name`을 직접 넣어 두는 편이 재적재·삭제 관리에 유리합니다.

---

## TokenTextSplitter와 한글 보존 ChunkOverlapTransformer

### TokenTextSplitter의 내부 동작과 토큰 예산

단순 글자 수(`String.length`)로 문서를 자르면 영어와 한글이 섞인 사내 문서에서 토큰 수가 크게 흔들립니다. 영어 단어 하나가 평균 1.3토큰 안팎인 반면 한글은 토크나이저에 따라 음절 하나가 2~3토큰으로 쪼개지기 때문입니다. `TokenTextSplitter`는 내부적으로 JTokkit(`cl100k_base` 기본 인코딩)을 사용해 토큰 단위로 텍스트를 분할하고, `minChunkSizeChars` 이후에 등장하는 문장부호(`.?!\n`) 지점을 우선 찾아 청크를 끊습니다.

```kotlin
val splitter = TokenTextSplitter.builder()
    .withChunkSize(chunkSize)             // 기본 800 토큰
    .withMinChunkSizeChars(350)           // 문장부호에서 자를 때 최소 글자 수
    .withKeepSeparator(true)
    .build()
```

### Spring AI 2.0.1의 한계: 청크 오버랩 부재와 해결책

> **Spring AI 2.0.1 `TokenTextSplitter`의 한계**: LangChain 등의 스플리터와 달리 Spring AI 2.0.1의 `TokenTextSplitter`에는 청크 간 문맥 유실을 막는 `chunkOverlap` 옵션이 없습니다. 또한 문장부호를 찾지 못한 채 토큰 상한에 걸리면 멀티바이트 한글 단어 중간(예: `스프[청크0] / 링[청크1]`)이 분단되어 양쪽 청크의 임베딩 품질이 모두 떨어집니다.
{: .prompt-warning }

`TokenTextSplitter`를 통째로 교체하는 대신, 바로 뒤 단계에 커스텀 `DocumentTransformer`를 체이닝해 문제를 해결합니다. `ChunkOverlapTransformer`는 직전 청크에서 끝나는 완성된 1~2문장을 `overlapTokenBudget` 범위 안에서 추출해 다음 청크 선두에 결합합니다.

```kotlin
package io.github.cmsong111.rag_etl.etl

import org.springframework.ai.document.Document
import org.springframework.ai.document.DocumentTransformer

class ChunkOverlapTransformer(
    private val overlapTokenBudget: Int = 50
) : DocumentTransformer {

    override fun apply(documents: List<Document>): List<Document> {
        if (overlapTokenBudget <= 0 || documents.size <= 1) return documents

        val enriched = mutableListOf<Document>()
        var previousTrailingSentences = ""

        for ((index, doc) in documents.withIndex()) {
            val text = doc.text ?: ""
            val newText = if (index > 0 && previousTrailingSentences.isNotBlank()) {
                "$previousTrailingSentences\n\n$text"
            } else {
                text
            }

            enriched += Document(
                doc.id,
                newText,
                HashMap(doc.metadata).apply { put("has_overlap", index > 0) }
            )

            // 다음 청크를 위해 현재 청크의 마지막 1~2 문장 추출
            previousTrailingSentences = extractTrailingSentences(text, overlapTokenBudget)
        }
        return enriched
    }

    private fun extractTrailingSentences(text: String, budget: Int): String {
        val sentences = text.split(Regex("(?<=[.?!\\n])\\s+"))
        return sentences.takeLast(2).joinToString(" ").take(budget * 4)
    }
}
```

이 방식은 임의의 바이트나 토큰 위치에서 잘라 붙이는 대신 문장 종결 부호와 개행을 기준으로 문장을 유지하므로, 오버랩 구간에 한글 음절이 깨진 조각이 섞이는 문제를 줄일 수 있습니다. 또한 메타데이터에 `has_overlap` 플래그를 남겨 두면 디버깅이나 후처리 단계에서 오버랩 적용 여부를 바로 확인할 수 있습니다.

![문장 단위 청크 오버랩 디버그 로그](/assets/images/2026-07-02/rag-etl-chunk-overlap-comparison.png)
_그림 1. ChunkOverlapTransformer를 통해 이전 청크의 문장 맥락이 보존되고 한글이 온전하게 유지되는 로그_

---

## 메타데이터 인리치먼트 (Enrichment)

청크 분할이 끝나면 사내 권한 통제(RBAC)와 벡터 검색 필터링에 필요한 비즈니스 메타데이터를 주입합니다. 기존 `doc.metadata`를 새 `HashMap`으로 복사한 뒤 필드를 추가해야 `PagePdfDocumentReader`가 심어 둔 `page_number`를 유지하면서도 원본 맵 변경으로 인한 부작용을 피할 수 있습니다. 여기서 기록한 `department`와 `author`는 다음 단계인 [PostgreSQL pgvector 기반 RAG 질의응답](/posts/spring-ai-rag-pgvector-gemini-embedding/)의 `Filter.Expression` 조건으로 바로 활용됩니다.

```kotlin
class SourceMetadataEnricher(
    private val department: String?,
    private val author: String?
) : DocumentTransformer {

    override fun apply(documents: List<Document>): List<Document> {
        val now = Instant.now().toString()
        val total = documents.size

        return documents.mapIndexed { index, doc ->
            val meta = HashMap(doc.metadata).apply {
                put("chunk_index", index)
                put("total_chunks", total)
                put("ingested_at", now)
                department?.let { put("department", it) }
                author?.let { put("author", it) }
            }
            Document(doc.id, doc.text, meta)
        }
    }
}
```

---

## 실행 및 검증

### 단위 테스트 및 통합 테스트 수행

PDFBox로 생성한 메모리 PDF와 Markdown 문서를 분할하고 청크 수, 오버랩 플래그, 메타데이터 보존 여부를 검증합니다.

```bash
./gradlew :rag-etl:test
```

![RAG ETL 테스트 통과 콘솔 화면](/assets/images/2026-07-02/rag-etl-test-pass.png)
_그림 2. PDF 파싱, TokenTextSplitter 분할, 문장 오버랩, 메타데이터 보존 테스트 통과 화면_

### PDF 청킹 API 호출

실제 사내 규정 PDF 파일에 `chunkSize`, `overlapTokens`, `department`, `author` 파라미터를 전달해 응답 JSON을 확인합니다.

```bash
curl -s -F "file=@handbook.pdf" \
  "http://localhost:8093/api/etl/chunks?chunkSize=300&overlapTokens=50&department=HR&author=김남주" | jq .
```

![청크 분할 및 메타데이터 인리치먼트 JSON 응답](/assets/images/2026-07-02/rag-etl-chunks-curl-json.png)
_그림 3. 사내 규정 PDF가 7개 청크로 분할되고 chunk_index, page_number, department 메타데이터가 완비된 결과_

---

## 운영 함정 및 정리

> **스캔된 이미지 PDF와 복잡한 표 처리 주의**: `PagePdfDocumentReader`는 PDFBox로 PDF 내부의 텍스트 스트림을 추출합니다. 스캔 이미지로만 구성된 PDF를 업로드하면 예외를 던지지 않고 빈 문자열을 반환할 수 있으며, 다단 레이아웃이나 복잡한 표는 읽기 순서가 뒤섞이기도 합니다. 벡터 스토어에 적재하기 전에 추출 텍스트가 비어 있지 않은지 반드시 검증하고, 스캔 문서는 OCR이나 멀티모달 추출 단계를 앞단에 분기해 두어야 합니다.
{: .prompt-warning }

운영 환경의 사내 문서를 대상으로 ETL 파이프라인을 돌리기 전에 아래 항목을 점검합니다.

- [ ] **빈 텍스트 방어 로직**: `PagePdfDocumentReader` 추출 결과가 비어 있는 스캔 PDF를 조용히 통과시키지 않고 거부하거나 OCR 경로로 분기했는가?
- [ ] **문장 경계 오버랩 적용**: `TokenTextSplitter` 뒤에 `ChunkOverlapTransformer`를 연결해 경계 문맥 유실과 한글 분단을 막았는가?
- [ ] **재적재 시 문서 ID 및 구버전 정리**: 사내 규정이 개정되어 같은 문서를 다시 올릴 때 결정적 ID를 쓰거나 기존 `file_name` 기준 청크를 먼저 삭제해 구버전 조항이 함께 검색되지 않도록 했는가?
- [ ] **수집 시점 RBAC 메타데이터 주입**: `department`, `tenant_id`, `access_level` 같은 권한 필터 키를 적재 단계에서 일괄 부여했는가?

{% linkpreview "https://docs.spring.io/spring-ai/reference/api/etl-pipeline.html" %}
