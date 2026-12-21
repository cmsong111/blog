---
title: "Building a RAG document ETL pipeline with TokenTextSplitter"
description: "Parse PDF and Markdown files with Spring AI 2.0.1 DocumentReader, TokenTextSplitter, a custom ChunkOverlapTransformer, and metadata enrichment."
date: 2026-07-02 12:00:00 +0900
tags: [spring-ai, rag, ai]
alt_url: /posts/spring-ai-rag-etl-token-text-splitter/
mermaid: true
image:
  path: /assets/images/2026-07-02/rag-etl-test-pass.png
  alt: Console output showing passing unit and integration tests for the Spring AI RAG ETL pipeline
---

> When teams build RAG systems, they spend weeks debating models and vector databases, yet most retrieval quality problems trace back to how documents are parsed, chunked, and tagged during ingestion. This post walks through building a Spring AI 2.0.1 document ETL pipeline with `DocumentReader`, `TokenTextSplitter`, a sentence-aware `ChunkOverlapTransformer`, and business metadata enrichment.

> Tested with Spring Boot 4.1.1, Spring AI 2.0.1, Kotlin 2.3.21, and Java 25. Source code lives in the [spring-ai-examples (`rag-etl`)](https://github.com/cmsong111/spring-ai-examples/tree/master/rag-etl) module.
{: .prompt-info }

---

## How the Spring AI document ETL pipeline flows

Spring AI models document ingestion around three functional interfaces—`DocumentReader` (Extract), `DocumentTransformer` (Transform), and `DocumentWriter` (Load). Keeping each stage small and composable lets you test chunking and metadata logic without spinning up a vector database or paying for embedding API calls.

```mermaid
flowchart TD
    File["Source Document (PDF / Markdown / TXT)"] --> Reader["1. DocumentReader (Extract)"]
    Reader --> Splitter["2. TokenTextSplitter (Token Chunking)"]
    Splitter --> Overlap["3. ChunkOverlapTransformer (Sentence Overlap)"]
    Overlap --> Enricher["4. SourceMetadataEnricher (Department / Author)"]
    Enricher --> Chunks["5. Enriched Chunks (DTO / VectorStore)"]
```

1. **Extract (`DocumentReader`)**: Pulls raw text and structural metadata (file name, page number) from binary files into `Document` instances.
2. **Token chunking (`TokenTextSplitter`)**: Splits documents by tokenizer count (`chunkSize`) so every chunk fits comfortably inside your embedding model's context window.
3. **Context preservation (`ChunkOverlapTransformer`)**: Carries the trailing 1–2 complete sentences from chunk `N-1` into the head of chunk `N` so boundary facts aren't lost.
4. **Metadata enrichment (`SourceMetadataEnricher`)**: Attaches access-control and audit fields (`department`, `author`, `chunk_index`, `ingested_at`) needed later for vector-store filtering.

### Choosing a chunking strategy and when not to chunk

| Strategy | How it splits | Best for | Main weakness |
| :--- | :--- | :--- | :--- |
| **Fixed character length** | `String.length` slices | Quick ASCII prototypes | Breaks multi-byte characters and ignores token limits |
| **Token-based (`TokenTextSplitter`)** | Tokenizer budget + punctuation hint | General PDFs, handbooks, mixed-language docs | No built-in overlap in Spring AI 2.0.1 |
| **Semantic / heading-based** | Embedding similarity shifts or Markdown headers (`#`, `##`) | Clean technical docs, wikis, multi-topic long text | Semantic splits cost extra embedding calls; oversized sections still exceed token caps |
| **No chunking (full context)** | Send whole file as-is | Static docs under ~50k–100k tokens queried repeatedly | High per-request cost without [Gemini Context Caching](/en/posts/spring-ai-gemini-context-caching/) |

**When not to build a chunking ETL pipeline**: If your knowledge base is a single 40-page handbook that changes once a quarter, splitting it into chunks and managing a vector store adds unnecessary failure modes. Passing the full document with server-side context caching often yields higher accuracy with far less code. Once your corpus grows to hundreds of documents with department-level access rules and incremental updates, a dedicated ETL pipeline becomes necessary.

---

## Project setup and dependencies

Add `spring-ai-pdf-document-reader` (backed by Apache PDFBox) and `spring-ai-markdown-document-reader` alongside the Spring AI starter:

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

## Selecting a `DocumentReader` by file extension

Dispatch uploaded files to the appropriate reader based on extension so the rest of the pipeline only sees `List<Document>`:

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

`PagePdfDocumentReader` emits one `Document` per PDF page and automatically populates `page_number` in its metadata map. Preserving that field early is what lets your RAG endpoint cite exact page numbers when answering user questions later. `MarkdownDocumentReader` splits along headings, code blocks, and horizontal rules, while `TextReader` handles plain text files—setting `customMetadata["file_name"]` explicitly on `TextReader` gives every downstream transformer a consistent file identifier for auditing and re-ingestion cleanup.

---

## `TokenTextSplitter` and sentence-aware overlap

### Why token splitting beats character splitting

Splitting on `String.length` works poorly as soon as documents mix English with CJK or Korean text. One English word averages ~1.3 tokens, whereas a single Korean syllable can take 2–3 tokens depending on the tokenizer. `TokenTextSplitter` uses JTokkit (`cl100k_base` by default) to slice text by actual token budgets, then scans past `minChunkSizeChars` for a sentence-ending punctuation mark (`.?!\n`) so chunks break cleanly when possible:

```kotlin
val splitter = TokenTextSplitter.builder()
    .withChunkSize(chunkSize)             // Default: 800 tokens
    .withMinChunkSizeChars(350)           // Minimum char length before cutting at punctuation
    .withKeepSeparator(true)
    .build()
```

### Working around the missing `chunkOverlap` in Spring AI 2.0.1

> **Spring AI 2.0.1 `TokenTextSplitter` limitation**: Unlike LangChain's splitters, Spring AI 2.0.1's `TokenTextSplitter` doesn't expose a `chunkOverlap` parameter. Worse, when a chunk hits the token ceiling mid-sentence or mid-word in multi-byte scripts (splitting a word across chunk 0 and chunk 1), both chunks produce degraded embeddings and drop the connecting context.
{: .prompt-warning }

To fix this without replacing `TokenTextSplitter`, I chain a custom `DocumentTransformer` right after it. `ChunkOverlapTransformer` extracts the last one or two complete sentences from the previous chunk (capped by a token budget) and prepends them to the next chunk:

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

            // Extract the last 1-2 sentences of the current chunk for the next chunk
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

By copying complete sentences rather than raw byte or token slices, the overlap prefix stays readable and avoids injecting broken multi-byte fragments at the start of chunk `N`. Recording `has_overlap` in each chunk's metadata also makes it straightforward to inspect overlap behavior in tests or strip duplicated prefixes during post-processing if needed.

![Debug log comparing chunks with sentence-level overlap enabled](/assets/images/2026-07-02/rag-etl-chunk-overlap-comparison.png)
_Figure 1. Debug output showing `ChunkOverlapTransformer` carrying complete trailing sentences into the next chunk without breaking multi-byte characters._

---

## Metadata enrichment for filtering and RBAC

After chunking, attach business metadata to every `Document`. Copying `doc.metadata` into a new `HashMap` keeps the original `page_number` intact without mutating shared maps, while adding the fields you'll filter on later with `Filter.Expression` in [a pgvector store](/en/posts/spring-ai-rag-pgvector-gemini-embedding/). Storing `chunk_index` alongside `total_chunks` also helps when you want to fetch neighboring chunks or debug why a specific section ranked lower than expected:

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

## Verifying the ETL pipeline

### Running unit and integration tests

The test suite generates an in-memory PDF via PDFBox and a sample Markdown file, then asserts chunk counts, sentence overlap flags, and preserved metadata keys:

```bash
./gradlew :rag-etl:test
```

![Console output showing passing RAG ETL unit and integration tests](/assets/images/2026-07-02/rag-etl-test-pass.png)
_Figure 2. Passing tests covering PDF parsing, `TokenTextSplitter` chunking, sentence overlap, and metadata preservation._

### Calling the PDF chunking endpoint

Upload a real PDF with custom `chunkSize`, `overlapTokens`, `department`, and `author` query parameters:

```bash
curl -s -F "file=@handbook.pdf" \
  "http://localhost:8093/api/etl/chunks?chunkSize=300&overlapTokens=50&department=HR&author=NamjuKim" | jq .
```

![JSON response showing 7 enriched chunks from handbook.pdf](/assets/images/2026-07-02/rag-etl-chunks-curl-json.png)
_Figure 3. JSON output showing `handbook.pdf` split into 7 chunks with `chunk_index`, `page_number`, and `department` metadata populated._

---

## Production caveats and checklist

> **Watch out for scanned PDFs and tables**: `PagePdfDocumentReader` extracts embedded text streams via PDFBox. If someone uploads a scanned image-only PDF, it returns empty strings without throwing an error. Similarly, complex multi-column tables can scramble reading order. Always assert non-blank extracted text before writing to your vector store, and route scanned files through OCR or a multimodal extraction step first.
{: .prompt-warning }

Before running this ingestion pipeline on production documents, double-check these items:

- [ ] **Empty-text guard**: Reject or flag documents where `PagePdfDocumentReader` extracts zero characters (common with scanned PDFs).
- [ ] **Sentence-boundary overlap**: Chain `ChunkOverlapTransformer` after `TokenTextSplitter` so boundary facts and multi-byte words stay intact.
- [ ] **Stable document IDs**: If you re-ingest an updated handbook, generate deterministic IDs (or delete old chunks by `file_name` metadata first) so stale policy versions don't linger in vector search.
- [ ] **RBAC metadata at ingest time**: Populate `department`, `tenant_id`, or `access_level` during ETL—retrofitting access filters after embedding millions of rows is painful.

{% linkpreview "https://docs.spring.io/spring-ai/reference/api/etl-pipeline.html" %}
