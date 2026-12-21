---
title: "Running local Ollama models with Spring Boot and Spring AI"
description: "Connect Spring Boot to local Ollama models with Spring AI for text generation, vision image analysis, and JSON-schema structured outputs in Kotlin."
date: 2025-04-29 12:00:00 +0000
tags: [spring-boot, spring-ai, ollama, llm, kotlin]
alt_url: /posts/spring-ollama/
image:
  path: /assets/images/2025-04-29/spring-ai-integration-diagram-3.svg
  alt: Spring AI and Ollama integration diagram
---

> Running LLMs locally with Ollama lets you prototype chat, vision, and structured-output features in Spring Boot without paying per-token API fees or sending private data off your machine. This post walks through setting up Spring AI with Ollama in Kotlin across three working examples: basic chat, multimodal vision, and JSON-schema structured output.

> Written against **Spring AI `1.0.0-M7`**. For newer Spring AI 1.0 GA and 2.0.x patterns (including `ChatClient` and cloud model integrations), see my [Spring AI series](/en/categories/spring-ai/).
{: .prompt-info }

## Why pair Spring AI with local Ollama

When building AI features in a Spring Boot backend, you don't always want every integration test or local experiment hitting a hosted API. Ollama runs open-weight models like Llama 3.2 directly on your laptop or homelab GPU and exposes a local HTTP API on `http://localhost:11434`.

| Aspect | Local Ollama | Hosted LLM API (Gemini / OpenAI) |
| :--- | :--- | :--- |
| Cost | Free after local hardware | Pay per input/output token |
| Data privacy | Prompts never leave your machine | Sent to external provider |
| Latency & throughput | Bound by local GPU/VRAM | High concurrency, managed scaling |
| Model quality | Good for 3B–11B local tasks | Stronger reasoning and long context |
| Operations | Manage model weights, GPU memory, and daemon | Manage API keys, quotas, and spend |

Local Ollama works well for offline prototyping, privacy-sensitive internal tools, and zero-cost local development. **When not to use local Ollama**: don't rely on a single local Ollama instance for high-concurrency production traffic or complex multi-step reasoning unless you have dedicated GPU capacity and proper request queueing.

Two hardware limits show up quickly once you go past single-request tests. First, alternating between a text model (`llama3.2`) and an 11B vision model (`llama3.2-vision`) on a single VRAM-constrained GPU triggers model swapping—Ollama unloads one model from memory to load the other, causing sharp latency spikes. Second, Ollama's default HTTP listener on port `11434` ships without authentication, so exposing it directly on `0.0.0.0` outside a private network is unsafe.

## Project setup and prerequisites

Before running the Spring Boot app, install Ollama and pull both models ahead of time. Pulling weights before startup prevents the first HTTP request from stalling and hitting a client read timeout while Ollama downloads gigabytes of data:

```bash
ollama pull llama3.2
ollama pull llama3.2-vision
```

Next, add the Spring AI BOM and the Ollama starter to `build.gradle.kts`. When the starter is on the classpath, Spring AI's `OllamaAutoConfiguration` registers an `OllamaApi` client and an `OllamaChatModel` bean pointing to `http://localhost:11434` by default. If you host Ollama on a separate homelab box or container, override the endpoint with `spring.ai.ollama.base-url` in `application.yml`.

```kotlin
extra["springAiVersion"] = "1.0.0-M7"

dependencies {
    implementation("org.springframework.ai:spring-ai-starter-model-ollama")
}

dependencyManagement {
    imports {
        mavenBom("org.springframework.ai:spring-ai-bom:${property("springAiVersion")}")
    }
}
```

## Step 1: Basic text generation endpoint

Inject `OllamaChatModel` into a REST controller and pass a `Prompt` with `OllamaOptions` specifying the target model (`OllamaModel.LLAMA3_2`).

```kotlin
@RestController
class AiController(
    private val ollamaChatModel: OllamaChatModel
) {
    @PostMapping("/ollama")
    fun ollama(
        @RequestBody messageForm: MessageForm,
    ): ChatResponse {
        return ollamaChatModel.call(
            Prompt(
                listOf(
                    AssistantMessage(messageForm.assistantMessage),
                    UserMessage(
                        messageForm.userMessage,
                        emptyList()
                    )
                ),
                OllamaOptions.builder()
                    .model(OllamaModel.LLAMA3_2)
                    .build()
            ),
        )
    }

    data class MessageForm(
        val assistantMessage: String,
        val userMessage: String,
    )
}
```

> In production prompts, use `SystemMessage` rather than `AssistantMessage` for role instructions so the model treats them as system-level directives instead of prior assistant turns.
{: .prompt-tip }

### Testing with curl

Send a `POST` request to the endpoint:

```bash
curl -X POST http://localhost:8080/ollama \
-H "Content-Type: application/json" \
-d '{
  "assistantMessage": "You are a helpful assistant with expertise in geography?",
  "userMessage": "Can you tell me what the capital of France is?"
}'
```

Spring AI returns the full `ChatResponse` object, including the generated text (`result.output.text`), finish reason (`stop`), resolved model name, and token usage counters (`metadata.usage`). Even though local inference doesn't bill per token, tracking `promptTokens` and `completionTokens` helps you stay inside the model's context window and spot prompts that silently truncate.

```json
{
    "result": {
        "output": {
            "messageType": "ASSISTANT",
            "metadata": {
                "messageType": "ASSISTANT"
            },
            "toolCalls": [],
            "media": [],
            "text": "The capital of France is Paris."
        },
        "metadata": {
            "finishReason": "stop",
            "contentFilters": [],
            "empty": true
        }
    },
    "metadata": {
        "id": "",
        "model": "llama3.2",
        "rateLimit": {
            "requestsLimit": 0,
            "requestsRemaining": 0,
            "requestsReset": "PT0S",
            "tokensRemaining": 0,
            "tokensLimit": 0,
            "tokensReset": "PT0S"
        },
        "usage": {
            "promptTokens": 51,
            "completionTokens": 8,
            "totalTokens": 59
        },
        "promptMetadata": [],
        "empty": false
    },
    "results": [
        {
            "output": {
                "messageType": "ASSISTANT",
                "metadata": {
                    "messageType": "ASSISTANT"
                },
                "toolCalls": [],
                "media": [],
                "text": "The capital of France is Paris."
            },
            "metadata": {
                "finishReason": "stop",
                "contentFilters": [],
                "empty": true
            }
        }
    ]
}
```

## Step 2: Multimodal vision with image input

Ollama's vision models accept image attachments alongside text prompts for captioning, visual QA, or extracting structured facts from screenshots and photos. In Spring AI, wrap a `Resource` and `MimeType` in a `Media` instance and attach it to `UserMessage`; Spring AI encodes the binary payload and sends it in Ollama's `/api/chat` `images` array. I tested this with the landscape image below (`11-1600x900.jpg` placed in `src/main/resources`):

![Sample landscape photo used to test Ollama vision model analysis](/assets/images/2025-04-29/ollama-vision-sample.jpg)
_Figure 1. Sample landscape photo passed to the Ollama `llama3.2-vision` model._

Switch the model option to `OllamaModel.LLAMA3_2_VISION_11b` and pass the `Media` list into `UserMessage`. The `init` block below is a shortcut so the output prints immediately on local startup.

> Never call `ollamaChatModel.call(...)` inside a `@Service` `init` block in a real application. Loading an 11B vision model into VRAM blocks the Spring context initialization thread, and if the local Ollama daemon isn't running, bean creation fails and aborts application startup.
{: .prompt-warning }

```kotlin
@Service
class AiService2(
    private val ollamaChatModel: OllamaChatModel,
) {
    fun generate(
        assistantMessage: String,
        userMessage: String,
        medias: List<Media>,
    ): String {
        val response: ChatResponse = ollamaChatModel.call(
            Prompt(
                listOf(
                    AssistantMessage(assistantMessage),
                    UserMessage(
                        userMessage,
                        medias
                    )
                ),
                OllamaOptions.builder()
                    .model(OllamaModel.LLAMA3_2_VISION_11b)
                    .build()
            ),
        )

        return response.result.output.text!!
    }

    init {
        val response = generate(
            assistantMessage = "you are a helpful assistant",
            userMessage = "Explain the following image",
            medias = listOf(
                Media(
                    MimeType.valueOf("image/jpg"),
                    ClassPathResource("11-1600x900.jpg"),
                ),
            )
        )
        println("response: $response")
    }
}
```

### Model output

Running the service produced the following description directly from the local 11B vision model:

> The image depicts a serene and picturesque landscape, likely situated in a rural or wilderness area. The dominant feature of the scene is a winding stream that flows through the center of the image, its gentle curves creating a sense of movement and life. The stream's banks are lined with lush greenery, including trees and bushes, which add depth and texture to the image.
>
> In the foreground, a field of tall grasses and wildflowers stretches out towards the viewer, punctuated by a few scattered pink flowers that add a pop of color to the otherwise muted palette. A small tree stands sentinel on the left side of the stream, its branches stretching up towards the sky like nature's own cathedral.
>
> Beyond the stream, the landscape opens up into a vast expanse of rolling hills and mountains, their peaks shrouded in mist or cloud cover. The overall effect is one of tranquility and peace, as if the very essence of the natural world has been distilled into this single, breathtaking image.

## Step 3: Structured output with JSON Schema

Free-form text is hard to parse reliably in backend code, especially when a smaller local model wraps JSON in markdown code fences or adds commentary. Spring AI's `BeanOutputConverter` inspects a target Kotlin data class via Jackson and reflection, generates a JSON Schema, and passes it into Ollama's `.format(outputConverter.jsonSchemaMap)` option.

Unlike prompt-only formatting hints, Ollama's `format` schema option constrains token decoding at the sampler level so the output conforms to the schema, and `outputConverter.convert(...)` deserializes the payload straight into a typed `Person` instance.

In Kotlin, annotate each property with `@field:JsonProperty(required = true, value = "...")`. Using the `@field:` use-site target ensures Jackson and the schema generator see the annotation on the backing field and mark every property as required in the generated schema:

```kotlin
@Service
class AiService(
    private val ollamaChatModel: OllamaChatModel,
) {
    fun generate(
        assistantMessage: String,
        userMessage: String,
        medias: List<Media> = emptyList(),
        outputConverter: BeanOutputConverter<Person> = BeanOutputConverter(Person::class.java),
    ): Person {
        val response: ChatResponse = ollamaChatModel.call(
            Prompt(
                listOf(
                    AssistantMessage(assistantMessage),
                    UserMessage(
                        userMessage,
                        medias
                    )
                ),
                OllamaOptions.builder()
                    .model(OllamaModel.LLAMA3_2)
                    .format(outputConverter.jsonSchemaMap)
                    .build()
            ),
        )

        return outputConverter.convert(response.result.output.text)
            ?: throw IllegalArgumentException("Failed to convert response to Person")
    }

    data class Person(
        @field:JsonProperty(required = true, value = "name")
        val name: String,
        @field:JsonProperty(required = true, value = "age")
        val age: Int,
        @field:JsonProperty(required = true, value = "height")
        val height: Double,
        @field:JsonProperty(required = true, value = "weight")
        val weight: Double,
        @field:JsonProperty(required = true, value = "hobbies")
        val hobbies: List<String>,
        @field:JsonProperty(required = true, value = "address")
        val address: String,
        @field:JsonProperty(required = true, value = "phone")
        val phone: String,
        @field:JsonProperty(required = true, value = "email")
        val email: String,
    )

    init {
        val response = generate(
            assistantMessage = "you are a helpful assistant",
            userMessage = "Can you create Dummy data for me?",
        )
        println("response: $response")
    }
}
```

### Deserialized output

```bash
response: Person(name=John Doe, age=30, height=72.0, weight=190.5, hobbies=[Reading, Hiking], address=123 Main St, phone=+1-555-1234, email=john.doe@example.com)
```

## Migrating to Spring AI 2.0.x and production caveats

The examples above preserve the exact `1.0.0-M7` behavior verified against local Ollama. When starting a new project on **Spring AI 2.0.1 (Spring Boot 4.x)** or moving past local prototypes, keep these four changes and operational limits in mind:

1. **Move to the `ChatClient` Fluent API**: Instead of manually constructing `Prompt` and `OllamaOptions` on `OllamaChatModel`, inject `ChatClient.Builder` and chain `.prompt().system(...).user(...).call().entity(Person::class.java)`. This also lets you attach advisors for logging, memory, and RAG without duplicating boilerplate.
2. **Externalize model names and upgrade the BOM**: Bump `spring-ai-bom` to `2.0.1` and configure the model name as a string (`"llama3.2"`) or via `spring.ai.ollama.chat.options.model` in `application.yml` instead of hardcoding `OllamaModel` enum constants, so swapping to a newer model requires no code change.
3. **Avoid calling models inside `init` blocks**: Calling `ollamaChatModel.call(...)` inside a `@Service` `init` block blocks Spring startup until the model finishes loading into memory. Trigger calls from a controller, `ApplicationRunner`, or an integration test instead.
4. **Budget for cold starts and HTTP read timeouts**: Loading `llama3.2-vision` (11B) takes noticeable VRAM and startup time on the first request. Configure your HTTP client read timeout generously if Ollama loads models on demand rather than keeping them pinned in memory.

> If you share an Ollama instance across a dev server or homelab, watch two operational traps. First, mixing text and vision models on one GPU causes repeated model unload/load cycles unless you size VRAM and cap `OLLAMA_MAX_LOADED_MODELS` and concurrent requests. Second, Ollama's default HTTP port has no built-in authentication—keep it bound to `localhost` or put it behind an authenticated reverse proxy.
{: .prompt-warning }

### Pre-deploy checklist

- [ ] Confirm all required models (`llama3.2`, `llama3.2-vision`) are pre-pulled and fit within available GPU VRAM.
- [ ] Use `SystemMessage` (or `ChatClient.system(...)`) instead of `AssistantMessage` for role and persona instructions.
- [ ] Externalize `spring.ai.ollama.base-url` and model names in `application.yml` rather than hardcoding enum values.
- [ ] Configure HTTP read timeouts for cold model loads and add fallback error handling when the local Ollama daemon is unreachable.

For Spring AI 2.0.1 `ChatClient`, structured outputs, and multimodal pipelines, see [Using Spring AI ChatClient with Google GenAI for sync calls](/en/posts/spring-ai-google-genai-chat-client/), [Structured JSON Schema outputs with Spring AI](/en/posts/spring-ai-gemini-structured-output-json-schema/), and [Multimodal vision and audio pipelines with Spring AI and Gemini](/en/posts/spring-ai-gemini-multimodal-vision-audio/).

{% linkpreview "https://docs.spring.io/spring-ai/reference/api/chat/ollama-chat.html" %}
