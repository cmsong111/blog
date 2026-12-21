---
title: "Grounding Gemini responses with Google Search in Spring AI"
description: "Configure Google Search Grounding in Spring AI 2.0.1 with Gemini, extract citation URLs via the GenAI SDK, and enforce strict anti-hallucination rules."
date: 2026-05-21 12:00:00 +0900
tags: [spring-ai, gemini, search-grounding]
alt_url: /posts/spring-ai-gemini-search-grounding/
mermaid: true
image:
  path: /assets/images/2026-05-21/search-grounding-test-pass.png
  alt: Console output showing Google Search Grounding unit and integration tests passing
---

> Building a custom web crawler and vector database just to feed current exchange rates, legal updates, or tech news into an LLM adds heavy operational overhead. Google Gemini supports **Google Search Grounding** natively, returning both live web-backed answers and structured citation metadata. This post covers the two ways to wire Search Grounding in Spring AI 2.0.1, why `ChatClient` drops citation links today, and how to extract full metadata safely with the auto-configured GenAI SDK client.

> Tested with Spring Boot 4.1.1, Spring AI 2.0.1, Kotlin 2.3.21, and `gemini-3.5-flash-lite`.
{: .prompt-info }

---

## How Google Search Grounding works and when to choose it

When you attach the `GoogleSearch` tool to a Gemini request, the model decides on its own whether parametric memory is enough or whether it needs fresh web results:

```mermaid
sequenceDiagram
    autonumber
    actor Client as Client
    participant SpringApp as Spring Boot Backend
    participant Gemini as Google Gemini 3.5
    participant GoogleSearch as Google Search Index
    Client->>SpringApp: GET /api/search/grounded
    SpringApp->>Gemini: generateContent(tools: [GoogleSearch])
    Note over Gemini: Detects need for live web info
    Gemini->>GoogleSearch: Server-side search query
    GoogleSearch-->>Gemini: Web snippets and source URLs
    Note over Gemini: Synthesizes answer with sentence citations
    Gemini-->>SpringApp: Answer text + groundingMetadata
    SpringApp->>SpringApp: Map metadata and apply strict policy
    SpringApp-->>Client: 200 OK (GroundedAnswer JSON)
```

Along with the generated text, Gemini populates three structured fields inside `groundingMetadata`:

- **Grounding Chunks (`groundingChunks`)**: The actual web pages the model relied on, including title, domain, and a Google redirect URI.
- **Grounding Supports (`groundingSupports`)**: Sentence-level mappings linking each generated text `segment` to `groundingChunkIndices` and `confidenceScores`.
- **Search Entry Point (`searchEntryPoint`)**: Pre-rendered HTML containing Google search suggestion chips required by Google's display policy.

### Choosing between Search Grounding, custom RAG, and static prompts

Before wiring external search into every endpoint, weigh freshness against privacy, latency, and infrastructure cost:

| Decision factor | Google Search Grounding | Custom RAG (Crawler + Vector DB) | Static Prompt (No Retrieval) |
| :--- | :--- | :--- | :--- |
| **Data scope** | Public web indexed by Google | Private internal docs, DBs, intranets | Model parametric memory up to training cutoff |
| **Infrastructure cost** | Zero crawler or index maintenance | Crawler, embedding pipeline, vector store | No retrieval infrastructure |
| **Freshness** | Near real-time | Bounded by your sync schedule | Frozen at training cutoff |
| **Citation granularity** | Sentence-level chunk indices & confidence scores | Depends on your chunking metadata | No verifiable source links |
| **Best fit** | Live news, FX rates, public docs, regulatory updates | Internal wikis, customer history, private policies | Formatting, translation, fixed-rule classification |

**When not to use Google Search Grounding**: Skip it for private corporate knowledge bases or any request that contains PII or confidential identifiers, because generated search queries leave your VPC for Google Search. It's also a poor fit for deterministic offline batch pipelines that can't tolerate shifting web results, or tight-SLA APIs that can't absorb multi-second search round-trips and per-request grounding charges.

---

## Project setup and dependencies

All code in this post comes from the [search-grounding module in spring-ai-examples](https://github.com/cmsong111/spring-ai-examples/tree/master/search-grounding).

### `build.gradle.kts`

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

### `application.yaml`

```yaml
server:
  port: 8089

spring:
  application:
    name: search-grounding
  ai:
    google:
      genai:
        api-key: ${SPRING_AI_GOOGLE_GENAI_API_KEY:demo-key}
        chat:
          model: gemini-3.5-flash-lite
```

---

## Two ways to enable grounding in Spring AI 2.0.1

Before writing service code, you need to know what Spring AI 2.0.1 exposes and what it drops.

### Option 1: `ChatClient` with `GoogleGenAiChatOptions`

Spring AI's `GoogleGenAiChatOptions` builder lets you turn on Google Search Retrieval with two flags:

```kotlin
val options = GoogleGenAiChatOptions.builder()
    .googleSearchRetrieval(true)
    .includeServerSideToolInvocations(true)
    .build()

val chatResponse = chatClient.prompt()
    .user("What is today's USD to KRW exchange rate?")
    .options(options)
    .call()
    .chatResponse()
```

This keeps your code on Spring AI's standard fluent `ChatClient` API. Setting `includeServerSideToolInvocations(true)` also populates `AssistantMessage.metadata["serverSideToolInvocations"]`, so you can confirm whether Google Search actually ran.

**The catch**: In Spring AI 2.0.1, `GoogleGenAiChatModel` discards Gemini's `groundingMetadata` instead of mapping it onto `ChatResponse`. You get the grounded text, but you lose the source URLs, executed search queries, sentence-level citations, and `searchEntryPoint` HTML.

![GoogleGenAiChatOptions debug log showing server-side tool invocations](/assets/images/2026-05-21/search-grounding-chatclient-options-debug.png)
_Figure 1. Enabling `googleSearchRetrieval` in `GoogleGenAiChatOptions` and verifying server-side tool invocation in logs._

| Capability | Spring AI `ChatClient` (2.0.1) | Direct `com.google.genai.Client` |
| :--- | :---: | :---: |
| **Live Google Search grounding** | Yes | Yes |
| **Server-side invocation flag** | Yes | Yes |
| **Source URLs (`groundingChunks`)** | Dropped | Full access |
| **Sentence citations & confidence** | Dropped | Full access |
| **`searchEntryPoint` HTML** | Dropped | Full access |

---

## Extracting full citation metadata and enforcing strict grounding

If your UI needs clickable source links—which is also required to comply with Google's grounding guidelines—inject the `com.google.genai.Client` bean that `spring-ai-starter-model-google-genai` already auto-configures in the Spring context. Because you reuse the starter's managed client bean, you don't have to duplicate API keys, HTTP client pools, or timeout configuration across two separate SDK setups. (I compare this hybrid pattern in more detail in [Spring AI vs. Google GenAI SDK for grounding](/en/posts/spring-ai-vs-google-genai-sdk-grounding/).)

### `dto/GroundedAnswer.kt`

```kotlin
package io.github.cmsong111.search_grounding.dto

data class GroundedAnswer(
    val answer: String,
    val grounded: Boolean,
    val webSearchQueries: List<String>,
    val sources: List<GroundingSource>,
    val citations: List<Citation>,
    val searchEntryPointHtml: String?
)

data class GroundingSource(
    val index: Int,
    val title: String?,
    val uri: String?,
    val domain: String?
)

data class Citation(
    val text: String,
    val sourceIndices: List<Int>,
    val confidenceScores: List<Double>
)
```

### `service/GroundingMetadataMapper.kt`

This mapper converts the raw `GenerateContentResponse` into our API DTO, handling missing `Optional` fields safely. Because the Google GenAI Java SDK wraps nearly every nested metadata field (`candidates`, `groundingMetadata`, `groundingChunks`, `web`, `segment`) in Java `Optional`, chaining `.orElse(emptyList())` and `.flatMap(...)` prevents `NullPointerException` when Gemini answers without triggering search or returns partial chunk metadata. Notice that `grounded` is derived strictly from `sources.isNotEmpty()` rather than trusting a boolean flag from the model, and each `Citation` keeps `sourceIndices` aligned with `GroundingSource.index` so a frontend can render inline footnote badges directly against the answer text:

```kotlin
package io.github.cmsong111.search_grounding.service

import com.google.genai.types.GenerateContentResponse
import io.github.cmsong111.search_grounding.dto.Citation
import io.github.cmsong111.search_grounding.dto.GroundedAnswer
import io.github.cmsong111.search_grounding.dto.GroundingSource

object GroundingMetadataMapper {

    fun toGroundedAnswer(response: GenerateContentResponse): GroundedAnswer {
        val answer = response.text() ?: ""
        val metadata = response.candidates().orElse(emptyList())
            .firstOrNull()
            ?.groundingMetadata()
            ?.orElse(null)
            ?: return GroundedAnswer(answer, false, emptyList(), emptyList(), emptyList(), null)

        val sources = metadata.groundingChunks().orElse(emptyList())
            .mapIndexedNotNull { index, chunk ->
                chunk.web().map { web ->
                    GroundingSource(
                        index = index,
                        title = web.title().orElse(null),
                        uri = web.uri().orElse(null),
                        domain = web.domain().orElse(null)
                    )
                }.orElse(null)
            }

        val citations = metadata.groundingSupports().orElse(emptyList())
            .map { support ->
                Citation(
                    text = support.segment().flatMap { it.text() }.orElse(""),
                    sourceIndices = support.groundingChunkIndices().orElse(emptyList()),
                    confidenceScores = support.confidenceScores().orElse(emptyList())
                )
            }

        return GroundedAnswer(
            answer = answer,
            grounded = sources.isNotEmpty(),
            webSearchQueries = metadata.webSearchQueries().orElse(emptyList()),
            sources = sources,
            citations = citations,
            searchEntryPointHtml = metadata.searchEntryPoint().flatMap { it.renderedContent() }.orElse(null)
        )
    }
}
```

### Enforcing a strict anti-hallucination policy

Even with the `GoogleSearch` tool attached, Gemini can skip web search and answer from stale training data if it thinks it already knows the answer. For freshness-critical endpoints, I added a `strict` flag in `SearchGroundingService`: when `strict` is enabled and `sources` is empty, the service suppresses the ungrounded response and returns a clear fallback message instead. If your domain also requires verifying extracted identifiers against an authoritative database, pair this layer with deterministic server rules and API cross-checks (see [verifying LLM search outputs against public API ground truth](/en/posts/llm-hallucination-ground-truth-verification/)).

```kotlin
package io.github.cmsong111.search_grounding.service

import com.google.genai.Client
import com.google.genai.types.*
import io.github.cmsong111.search_grounding.dto.GroundedAnswer
import org.springframework.beans.factory.annotation.Value
import org.springframework.stereotype.Service

@Service
class SearchGroundingService(
    private val genAiClient: Client,
    @Value("\${spring.ai.google.genai.chat.model:gemini-3.5-flash-lite}")
    private val model: String
) {

    fun askWithGrounding(question: String, strict: Boolean): GroundedAnswer {
        val config = GenerateContentConfig.builder()
            .systemInstruction(Content.fromParts(Part.fromText(SYSTEM_INSTRUCTION)))
            .tools(Tool.builder().googleSearch(GoogleSearch.builder().build()).build())
            .build()

        val response = genAiClient.models.generateContent(model, question, config)
        val groundedAnswer = GroundingMetadataMapper.toGroundedAnswer(response)

        return applyGroundingPolicy(groundedAnswer, strict)
    }

    companion object {
        private const val SYSTEM_INSTRUCTION =
            "You are an AI assistant that delivers accurate, up-to-date information. Always base your answers on Google Search results."
        const val UNGROUNDED_MESSAGE =
            "No verified search sources were found for this query. Please make your question more specific."

        fun applyGroundingPolicy(answer: GroundedAnswer, strict: Boolean): GroundedAnswer {
            if (!strict || answer.grounded) return answer
            return answer.copy(answer = UNGROUNDED_MESSAGE)
        }
    }
}
```

---

## Verification and inspecting citation payloads

Run the unit tests (metadata mapping and `strict` policy) together with the live Gemini Search integration test:

```bash
./gradlew :search-grounding:test
```

![Console output showing Google Search Grounding unit and integration tests passing](/assets/images/2026-05-21/search-grounding-test-pass.png)
_Figure 2. Unit and integration tests passing for source mapping, search queries, citation segments, and strict grounding._

Next, query the running endpoint with `strict=true` and inspect the returned JSON:

```bash
curl -s -G "http://localhost:8089/api/search/grounded" \
  --data-urlencode "question=What are the top tech industry headlines this week?" \
  --data-urlencode "strict=true" | jq .
```

![JSON response with Google Search grounding sources and citation confidence scores](/assets/images/2026-05-21/search-grounding-curl-citations.png)
_Figure 3. Grounded JSON response including source URLs, search queries, and per-sentence citation confidence scores._

Each `sources[i].uri` is a Google redirect URL (`https://vertexaisearch.cloud.google.com/grounding-api-redirect/...`) that forwards users to the original article or documentation page. Don't try to pre-resolve or strip these redirect URLs in your backend—Google's grounding terms require preserving them intact, and scraping them server-side adds unnecessary latency and brittle failure modes.

---

## Google branding requirements, production caveats, and checklist

> **Operational pitfalls: Branding compliance, latency spikes, and billing**:
> Google AI Studio's grounding terms require you to preserve the returned source links without rewriting or stripping them, and to render the `searchEntryPointHtml` search suggestion chips alongside grounded results in user-facing UIs. On the backend, grounded calls add an external web-search round-trip and separate per-request grounding charges—leaving grounding enabled on high-traffic endpoints without explicit HTTP timeouts and budget alerts can quietly inflate both p99 latency and monthly spend.
{: .prompt-warning }

Keep these operational checks in mind before rolling Search Grounding out to production:

- [ ] Use the auto-configured `com.google.genai.Client` bean whenever your UI needs clickable citations or `searchEntryPointHtml`, since Spring AI 2.0.1 `ChatResponse` omits `groundingMetadata`.
- [ ] Enable a `strict` fallback check (`sources.isEmpty()`) on time-sensitive endpoints so ungrounded parametric guesses never slip through.
- [ ] Isolate `searchEntryPointHtml` inside your frontend container so it complies with your CSP and XSS policies without altering Google's required styling or links.
- [ ] Set an explicit HTTP timeout and budget alert—grounded calls add external search latency and separate grounding billing per request.

### References

{% linkpreview "https://ai.google.dev/gemini-api/docs/google-search" %}

{% linkpreview "https://docs.spring.io/spring-ai/reference/api/chat/google-genai-chat.html" %}
