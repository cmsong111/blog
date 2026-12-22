---
title: "Modeling a writing-tone feature with Spring AI ChatClient"
description: "Keep model adapters and prompt files separate from the domain, validate structured drafts, and release database connections before model calls."
date: 2024-08-10 12:00:00 +0900
tags: [spring-boot, spring-ai, gemini, kotlin, prompt-engineering]
alt_url: /posts/wanted-be-challenge-spring-ai-writing-tone/
mermaid: true
image:
  path: /assets/images/2024-08-01/wanted-challenge-banner.jpg
  alt: "Wanted Backend Challenge banner for the Spring AI writing-tone feature"
---

> I added a writing-tone profile based on a user's recent posts and comments. The service uses Spring AI to analyze and rewrite text, with model calls placed between short database transactions.

> The example project uses **Spring Boot 3.5.16, Kotlin 1.9.25, Java 21, and Spring AI 1.1.8 with the Google GenAI starter**.
{: .prompt-info }

## Configuring the model integration

The writing-tone feature splits into two distinct use cases: analyzing a user's recent posts and comments into a reusable tone profile, and rewriting a new draft using that saved profile. Before writing any Spring AI code, I set three design constraints:

1. **No vendor lock-in in the domain**: Switching from Google Gemini to OpenAI, Anthropic, or a local Ollama model should not touch domain or application service code.
2. **Externalized prompts**: Long system instructions belong in versioned Markdown files rather than Kotlin multiline strings interleaved with service logic.
3. **Database connection isolation**: A multi-second LLM request must never hold onto a HikariCP database connection while waiting for network I/O.

First, I added the Spring AI BOM and the Google GenAI model starter to `build.gradle.kts` so all Spring AI artifacts stay on a single aligned release line.

```kotlin
// build.gradle.kts
extra["springAiVersion"] = "1.1.8"

dependencies {
    implementation("org.springframework.ai:spring-ai-starter-model-google-genai")
}

dependencyManagement {
    imports {
        mavenBom("org.springframework.ai:spring-ai-bom:${property("springAiVersion")}")
    }
}
```

In `application.yml`, `spring.config.import: optional:file:.env[.properties]` loads local secrets from a properties-formatted `.env` file during development. The `optional:` prefix ensures CI pipelines and containers without a `.env` file fall back cleanly to standard environment variables. I also supplied `dummy-api-key` as a fallback so integration tests can boot the Spring `ApplicationContext` without real credentials. Any live model call still requires a valid `GEMINI_API_KEY` and a `GEMINI_MODEL` enabled for that account.

```yaml
# src/main/resources/application.yml
spring:
  config:
    import: optional:file:.env[.properties]
  jpa:
    open-in-view: false
  ai:
    google:
      genai:
        api-key: ${GEMINI_API_KEY:dummy-api-key}
        chat:
          options:
            model: ${GEMINI_MODEL:gemini-3.8-flash}
            temperature: 0.7
```

## Keeping providers and prompts out of the domain

Referencing vendor-specific types such as `GoogleGenAiChatModel` or `GoogleGenAiChatOptions` directly inside adapters ties the codebase to one provider. Instead, the domain package declares pure ports (`WritingToneAnalyzer`, `WritingToneGenerator`) and a plain value object (`WritingToneDraft`), while the infrastructure adapters rely exclusively on Spring AI's portable `ChatClient.Builder` and `ChatOptions`.

| Approach | Provider change | Available controls |
| :--- | :--- | :--- |
| Provider-specific model and option classes | Modify adapter imports, options, and setup | Full set of provider-specific parameters (e.g., vendor safety filters or caching flags) |
| `ChatClient.Builder` and common `ChatOptions` | Swap the Gradle starter and `application.yml` keys | Portable options such as `temperature`, `topP`, and `maxTokens` |

Unless you genuinely need a vendor-only parameter, sticking to the common abstraction keeps the maintenance surface small. Keep in mind that swapping models still requires behavioral verification: the same prompt and `temperature` can produce noticeably different tone summaries or JSON formatting compliance across providers.

```kotlin
// writing/tone/domain/WritingToneDraft.kt
data class WritingToneDraft(
    val title: String,
    val content: String,
)

// writing/tone/domain/WritingToneAnalyzer.kt
interface WritingToneAnalyzer {
    fun analyze(text: List<String>): String
}

// writing/tone/domain/WritingToneGenerator.kt
interface WritingToneGenerator {
    fun generate(
        draft: WritingToneDraft,
        toneDescription: String,
        tokenLimit: Int = 2000,
    ): WritingToneDraft
}
```

System prompts live in `src/main/resources/prompts/writing-tone-analyze.md` and `writing-tone-generate.md`, injected via Spring's `@Value("classpath:...")` `Resource` binding. Externalizing prompts keeps Kotlin files focused on control flow and makes Git diffs during prompt tuning easy to review independently of code changes. `SpringAiWritingToneAnalyzer` binds the prompt resource at startup, configures moderate creativity (`temperature = 0.7`, `topP = 0.9`), and throws an `IllegalStateException` if the model returns an empty body.

```kotlin
// writing/tone/infrastructure/SpringAiWritingToneAnalyzer.kt
@Component
class SpringAiWritingToneAnalyzer(
    chatClientBuilder: ChatClient.Builder,
    @Value("classpath:prompts/writing-tone-analyze.md")
    systemPromptResource: Resource,
) : WritingToneAnalyzer {
    private val chatClient: ChatClient = chatClientBuilder
        .defaultSystem(systemPromptResource)
        .defaultOptions(
            ChatOptions.builder()
                .temperature(0.7)
                .topP(0.9)
                .build(),
        )
        .build()

    override fun analyze(text: List<String>): String {
        return chatClient.prompt()
            .user(
                """
                Analyze the tone and writing style in the following samples from one user:

                ${text.joinToString(separator = "\n")}
                """.trimIndent(),
            )
            .call()
            .content()
            ?: throw IllegalStateException("Failed to analyze writing tone")
    }
}
```

## Converting the generated draft into a response

Unlike tone analysis—which returns free-form prose—the draft rewriting endpoint must return a structured `title` and body so the client can populate separate form inputs. Calling `.entity(ArticleWritingForm::class.java)` on `ChatClient` delegates to Spring AI's `BeanOutputConverter`. Under the hood, `BeanOutputConverter` inspects Jackson annotations on the target class, generates a JSON Schema, appends formatting instructions to the prompt, and deserializes the model's JSON reply directly into `ArticleWritingForm`. Mapping Kotlin's `content` property to the JSON key `description` aligns the schema with both the external prompt template and the REST contract, while the adapter converts the parsed form back into `WritingToneDraft` before crossing the domain boundary.

```kotlin
// writing/tone/presentation/request/ArticleWritingForm.kt
@Schema(description = "Writing-style conversion form")
data class ArticleWritingForm(
    @field:NotBlank(message = "Enter a title.")
    @field:Size(max = 255, message = "The title must be at most 255 characters.")
    @field:JsonProperty(required = true, value = "title")
    @field:JsonPropertyDescription("Rewritten article title, up to 255 characters")
    val title: String,
    @field:NotBlank(message = "Enter the body text.")
    @field:Size(max = 2000, message = "The body must be at most 2,000 characters.")
    @field:JsonProperty(required = true, value = "description")
    @field:JsonPropertyDescription("Rewritten article body, up to 2,000 characters")
    val content: String,
)
```

```kotlin
// writing/tone/infrastructure/SpringAiWritingToneGenerator.kt
@Component
class SpringAiWritingToneGenerator(
    chatClientBuilder: ChatClient.Builder,
    @Value("classpath:prompts/writing-tone-generate.md")
    systemPromptResource: Resource,
) : WritingToneGenerator {
    private val chatClient: ChatClient = chatClientBuilder
        .defaultSystem(systemPromptResource)
        .build()

    override fun generate(
        draft: WritingToneDraft,
        toneDescription: String,
        tokenLimit: Int,
    ): WritingToneDraft {
        val result = chatClient.prompt()
            .user(
                """
                Rewrite the draft below using the supplied writing style:

                --- style description
                $toneDescription
                --- title
                ${draft.title}
                --- content
                ${draft.content}
                ---
                """.trimIndent(),
            )
            .options(
                ChatOptions.builder()
                    .temperature(0.9)
                    .topP(0.95)
                    .maxTokens(tokenLimit)
                    .build(),
            )
            .call()
            .entity(ArticleWritingForm::class.java)
            ?: throw IllegalStateException("Failed to parse generated writing tone response")

        return WritingToneDraft(title = result.title, content = result.content)
    }
}
```

Notice that `SpringAiWritingToneGenerator` overrides sampling options per call (`temperature = 0.9`, `topP = 0.95`, `maxTokens = tokenLimit`) instead of sharing the analyzer's more conservative `0.7` / `0.9` defaults. Style analysis needs consistent, grounded summaries of a user's existing habits, whereas rewriting a draft benefits from slightly more expressive phrasing while staying inside the JSON structure.

Keep in mind that `@JsonPropertyDescription` only guides the model—it does not enforce constraints at runtime. A response that parses cleanly into `ArticleWritingForm` can still contain an empty string or exceed the 255-character title limit. Equally important, setting a tight `maxTokens` budget (such as `tokenLimit = 1000`) can cut the model off mid-JSON before the closing brace, causing `BeanOutputConverter` deserialization to fail. Leave comfortable headroom between the prompt's length target and `maxTokens`.

## Releasing the connection during inference

Annotating the entire `analyzeWritingTone()` method with `@Transactional` is one of the easiest ways to bring down a Spring Boot service under AI workloads. While the thread waits several seconds for an external LLM response, it holds onto a borrowed HikariCP database connection. A handful of concurrent tone-analysis requests quickly exhausts the connection pool and stalls unrelated read and write endpoints across the application.

To eliminate connection pinning, I replaced method-level `@Transactional` with two short `TransactionTemplate` blocks and placed the `ChatClient` call strictly between them.

```mermaid
flowchart TD
    A["POST /api/v1/writing-tones"] --> B["Read writing samples"]
    B -->|"Release connection"| C["Call ChatClient"]
    C -->|"Obtain description"| D["Save writing tone"]
    D --> E["Return result"]
```

The first transaction fetches at most ten recent articles and ten recent comments, extracts `user.id` and plain text strings, and returns the connection immediately. Extracting plain values inside the transaction is essential when `spring.jpa.open-in-view: false` is enabled, because passing a managed JPA entity outside the block would trigger `LazyInitializationException`. After `writingToneAnalyzer.analyze()` returns, the second short transaction persists `WritingTone` and maps it to `WritingToneResponse`. The generation flow follows the same pattern: read the latest saved tone in a short transaction, release the connection, and then invoke `writingToneGenerator.generate()`.

```kotlin
// writing/tone/application/WritingToneCommandService.kt
@Service
class WritingToneCommandService(
    private val userRepository: UserRepository,
    private val articleRepository: ArticleRepository,
    private val commentRepository: CommentRepository,
    private val writingToneAnalyzer: WritingToneAnalyzer,
    private val writingToneGenerator: WritingToneGenerator,
    private val writingToneRepository: WritingToneRepository,
    private val transactionTemplate: TransactionTemplate,
) {
    fun analyzeWritingTone(email: String): WritingToneResponse {
        val (userId, texts) = checkNotNull(
            transactionTemplate.execute {
                val user = userRepository.findByEmail(email)
                    ?: throw NotFoundException(User::class.java, mapOf("email" to email))
                val recentPage = PageRequest.of(0, 10, Sort.by(Sort.Direction.DESC, "createdAt"))
                val articles = articleRepository.findByAuthorId(user.id, recentPage).content
                val comments = commentRepository.findByAuthorId(user.id, recentPage).content
                val collected = articles.map { it.title } +
                    articles.map { it.content } +
                    comments.map { it.content }
                if (collected.isEmpty()) {
                    throw BadRequestException("There are no articles or comments to analyze.")
                }
                user.id to collected
            },
        )

        val analyzedText = writingToneAnalyzer.analyze(texts)

        return checkNotNull(
            transactionTemplate.execute {
                val saved = writingToneRepository.save(
                    WritingTone(userId = userId, description = analyzedText),
                )
                WritingToneResponse.from(saved)
            },
        )
    }

    fun generateWithWritingTone(
        email: String,
        articleWritingForm: ArticleWritingForm,
    ): ArticleWritingForm {
        val toneDescription = checkNotNull(
            transactionTemplate.execute {
                val user = userRepository.findByEmail(email)
                    ?: throw NotFoundException(User::class.java, mapOf("email" to email))
                writingToneRepository.findByUserId(
                    userId = user.id,
                    pageable = PageRequest.of(0, 1, Sort.by(Sort.Direction.DESC, "createdAt")),
                ).content.firstOrNull()?.description
                    ?: throw NotFoundException(WritingTone::class.java, mapOf("userId" to user.id))
            },
        )

        val generated = writingToneGenerator.generate(
            draft = WritingToneDraft(articleWritingForm.title, articleWritingForm.content),
            toneDescription = toneDescription,
            tokenLimit = 1000,
        )
        return ArticleWritingForm(title = generated.title, content = generated.content)
    }
}
```

A separate `WritingToneQueryService` uses `@Transactional(readOnly = true)` for history. The controller exposes analysis and history at `/api/v1/writing-tones` and generation at `POST /api/v1/writing-tones/generate`. Both use cases can return a model failure without leaving a database transaction open.

## Testing failure and resource boundaries

Shipping an LLM-backed endpoint introduces failure modes that ordinary database-backed APIs rarely hit. Three operational boundaries deserve explicit guardrails:

- **Output truncation vs. `maxTokens`**: Ensure `maxTokens` leaves enough room for JSON wrapper keys plus the longest allowed body, and define how the service handles a parse failure when the model still truncates output.
- **OSIV disabled (`open-in-view: false`)**: Keep entity-to-scalar extraction inside the first `TransactionTemplate` block so neither the adapter nor the controller touches lazy associations after the persistence context closes.
- **Bounded input context**: Capping queries with `PageRequest.of(0, 10, ...)` limits row count, token spend, and latency spikes. If individual articles can be very long, add a character or token ceiling on top of the row limit.

> Warning: Length limits written inside `@JsonPropertyDescription` (255 characters for titles, 2,000 for bodies) are hints to the model, not hard guarantees. Treat every `BeanOutputConverter` result as untrusted input at the application boundary and validate it explicitly before persisting or returning it.
{: .prompt-warning }

> Isolating LLM network I/O outside database transactions and hiding the model behind domain ports keeps both provider swaps and traffic spikes manageable.
{: .prompt-tip }

Before deploying this feature to production, verify four checks:

- [ ] Confirm `maxTokens` comfortably covers the JSON schema and maximum requested text length, and test how your handler responds to truncated JSON.
- [ ] Run an integration test with a deliberately slow model stub to verify that no database transaction or HikariCP connection stays open during inference.
- [ ] Assert that application-level validation rejects blank or oversize fields even when `BeanOutputConverter` parses valid JSON.
- [ ] Mock the model ports in regular CI tests and run a targeted live-model verification suite whenever changing providers or model versions.

{% linkpreview "https://docs.spring.io/spring-ai/reference/api/chatclient.html" %}
{% linkpreview "https://docs.spring.io/spring-ai/reference/api/structured-output-converter.html" %}
