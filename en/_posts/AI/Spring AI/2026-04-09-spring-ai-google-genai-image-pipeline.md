---
title: "Building an async Gemini image pipeline with Spring AI"
description: "Build an async Spring AI 2.0.1 image generation pipeline with Google GenAI ImageModel, @Async workers, and persistent file storage."
date: 2026-04-09 12:00:00 +0900
tags: [spring-ai, gemini, multimodal, storage]
alt_url: /posts/spring-ai-google-genai-image-pipeline/
mermaid: true
image:
  path: /assets/images/2026-04-09/image-job-async-worker-test-pass.png
  alt: Console output showing the async ImageModel worker and storage pipeline test passing
---

> Generating images from text prompts typically takes 5 to 15 seconds per request—far too long to block a servlet thread or risk a mobile client timeout. This post builds an asynchronous image generation pipeline with Spring AI 2.0.1's `GoogleGenAiImageModel`, a `202 Accepted` job API backed by `@Async` workers, and a date-partitioned file storage abstraction.

> Tested with Spring Boot 4.1.1, Spring AI 2.0.1, Kotlin 2.3.21, and `gemini-2.5-flash-image`.
{: .prompt-info }

---

## Why synchronous image endpoints fail under load

Image generation models run multi-step diffusion inference, so response times are both much longer and far more variable than text chat completions. Exposing image generation through a synchronous `POST /api/images/generate` endpoint causes two immediate production failures:

1. **Servlet thread pool exhaustion**: Holding Tomcat worker threads open for 10+ seconds per call starves unrelated fast endpoints (such as authentication or list queries) under modest concurrency.
2. **Client timeouts and duplicate billing**: Mobile clients, browsers, and reverse proxies (Nginx, ALB, Cloudflare) commonly enforce 10–30 second read timeouts. When the socket closes early, clients retry automatically and you end up paying twice for the same prompt.

Splitting job submission from model execution fixes both issues. The controller saves a `PENDING` job record and returns `202 Accepted` right away, while a background `@Async` worker calls Gemini, decodes the Base64 bytes, writes the binary to storage, and updates the job status to `COMPLETED`.

```mermaid
flowchart TD
    Submit["POST /api/images/jobs"] --> Pending["Save PENDING job & return 202 Accepted"]
    Pending --> Worker["@Async ImageJobWorker (PROCESSING)"]
    Worker --> Model["GoogleGenAiImageModel (Base64 response)"]
    Model --> Storage["Local or S3 ImageStorage"]
    Storage --> Done["Mark COMPLETED & serve via /download"]
```

### Sync vs. `@Async` vs. external message broker

Pick the execution model based on your concurrency profile and restart tolerance:

| Approach | Servlet thread impact | Survives app restart | Operational complexity | Best fit |
| :--- | :--- | :--- | :--- | :--- |
| Synchronous HTTP call | High (blocks 5–15s) | No | Lowest | Internal tools, single-user prototypes |
| Spring `@Async` + DB job table | Low (returns `202` immediately) | Partial (in-flight jobs need recovery) | Low | Moderate traffic, single or few app instances |
| External queue (Kafka / SQS / Redis Streams) | Low | Yes (durable retries & DLQ) | Higher | High throughput, strict retry SLAs, multi-worker scaling |

**When not to use `@Async` alone**: If you run auto-scaled pods that terminate frequently or need guaranteed retries after a JVM crash, an in-process `@Async` executor isn't enough. Move the worker trigger to SQS, Kafka, or a transactional outbox poller while keeping the same `ImageGenerationService` and `ImageStorage` interfaces intact.

---

## Project setup and configuration

The complete runnable module is in [spring-ai-examples (image-generation)](https://github.com/cmsong111/spring-ai-examples/tree/master/image-generation).

### `build.gradle.kts`

Add Spring Data JPA and H2 for job state persistence alongside `spring-ai-starter-model-google-genai` for `ImageModel` auto-configuration:

```kotlin
plugins {
    kotlin("jvm") version "2.3.21"
    kotlin("plugin.spring") version "2.3.21"
    id("org.springframework.boot") version "4.1.1"
    id("io.spring.dependency-management") version "1.1.7"
}

dependencies {
    implementation("org.springframework.boot:spring-boot-starter-web")
    implementation("org.springframework.boot:spring-boot-starter-data-jpa")
    implementation("org.springframework.ai:spring-ai-starter-model-google-genai")
    runtimeOnly("com.h2database:h2")

    testImplementation("org.springframework.boot:spring-boot-starter-test")
    testImplementation("org.jetbrains.kotlin:kotlin-test-junit5")
}
```

### `application.yaml`

Configure `gemini-2.5-flash-image`, a default `1:1` aspect ratio, an H2 database for job tracking, and a local base directory for generated images:

```yaml
server:
  port: 8085

spring:
  application:
    name: image-generation
  ai:
    google:
      genai:
        api-key: ${SPRING_AI_GOOGLE_GENAI_API_KEY}
        image:
          model: gemini-2.5-flash-image
          aspect-ratio: "1:1"
  datasource:
    url: jdbc:h2:mem:image-generation
  jpa:
    hibernate:
      ddl-auto: create-drop

image:
  storage:
    local:
      base-dir: ./generated-images
```

> Do not set the `person-generation` option when authenticating with a standard Google AI Studio API key. That option is supported only in Google Cloud Vertex AI mode and throws an `IllegalArgumentException` otherwise.
{: .prompt-tip }

---

## Calling `ImageModel` and decoding Base64 output

Google GenAI's image model returns generated binaries as Base64-encoded strings (`b64Json`). `ImageGenerationService` builds per-request `GoogleGenAiImageOptions`, invokes `ImageModel`, extracts the MIME type from `GoogleGenAiImageGenerationMetadata`, and decodes the payload into raw bytes:

```kotlin
package io.github.cmsong111.image_generation.service

import io.github.cmsong111.image_generation.dto.GeneratedImage
import io.github.cmsong111.image_generation.dto.ImageGenerationRequest
import org.springframework.ai.google.genai.image.GoogleGenAiImageGenerationMetadata
import org.springframework.ai.google.genai.image.GoogleGenAiImageOptions
import org.springframework.ai.image.ImageModel
import org.springframework.ai.image.ImagePrompt
import org.springframework.stereotype.Service
import java.util.Base64

@Service
class ImageGenerationService(
    private val imageModel: ImageModel,
) {

    fun generate(request: ImageGenerationRequest): GeneratedImage {
        val options = GoogleGenAiImageOptions.builder()
            .aspectRatio(request.aspectRatio)
            .imageSize(request.imageSize)
            .build()

        val response = imageModel.call(ImagePrompt(request.prompt, options))
        val modelText = response.metadata.get<String>("text")

        val generation = response.results.firstOrNull { it.output.b64Json != null }
            ?: throw ImageGenerationException("No image was generated: ${modelText ?: "empty response"}")

        val mimeType = (generation.metadata as? GoogleGenAiImageGenerationMetadata)?.mimeType
            ?: "image/png"

        return GeneratedImage(
            bytes = Base64.getDecoder().decode(generation.output.b64Json),
            mimeType = mimeType,
            modelText = modelText,
        )
    }
}
```

Reading `response.metadata.get<String>("text")` pays off quickly during debugging. When Gemini refuses a prompt or responds with text instead of an image, that field captures the model's explanation so you can record a concrete failure reason on the job row instead of logging an empty null error. Keep heap sizing in mind as well: decoding a 2–4 MB image means holding both the Base64 string and the decoded `ByteArray` in memory simultaneously until `ImageStorage.store()` flushes it to disk or object storage, which is another reason to cap worker concurrency.

---

## Persistent storage and the `@Async` worker

Storing generated binaries directly in database BLOB columns bloats backups and holds DB connections open during large reads. Putting persistence behind an `ImageStorage` interface lets you develop against the local filesystem and swap in S3 or GCS in production without touching the worker.

### Choosing a storage and delivery strategy

| Storage & delivery pattern | Multi-pod sharing | App server bandwidth load | Best fit |
| :--- | :--- | :--- | :--- |
| Local filesystem + MVC streaming | No (single node only) | High (JVM proxies bytes) | Local dev, single-instance internal tools |
| S3 / GCS + presigned URL | Yes | Low (client downloads directly) | Multi-pod production APIs |
| S3 / GCS + CDN (CloudFront, etc.) | Yes | Minimal (edge cached) | Public thumbnails, repeat reads |

### Date-partitioned local storage

Partitioning files under `YYYY-MM-DD/<uuid>.<ext>` stops a single directory from accumulating hundreds of thousands of files and makes scheduled retention cleanup as simple as deleting expired date directories:

```kotlin
package io.github.cmsong111.image_generation.storage

import org.springframework.beans.factory.annotation.Value
import org.springframework.stereotype.Component
import java.nio.file.Files
import java.nio.file.Path
import java.time.LocalDate

@Component
class LocalFileSystemImageStorage(
    @Value("\${image.storage.local.base-dir}") baseDir: String
) : ImageStorage {
    private val root: Path = Path.of(baseDir).toAbsolutePath().normalize()

    override fun store(bytes: ByteArray, extension: String): String {
        val today = LocalDate.now().toString()
        val dir = root.resolve(today)
        Files.createDirectories(dir)

        val filename = "${java.util.UUID.randomUUID()}.$extension"
        val target = dir.resolve(filename)
        Files.write(target, bytes)

        return "$today/$filename"
    }

    override fun load(storedPath: String): ByteArray {
        return Files.readAllBytes(root.resolve(storedPath))
    }
}
```

### Background job worker (`@Async`)

The worker runs on a dedicated `imageJobExecutor` thread pool so slow image generation calls never compete with Spring's default `applicationTaskExecutor`. Persisting explicit state transitions (`PENDING` → `PROCESSING` → `COMPLETED` or `FAILED`) keeps client status polling idempotent and makes stuck jobs easy to spot:

```kotlin
@Component
class ImageJobWorker(
    private val imageGenerationService: ImageGenerationService,
    private val imageStorage: ImageStorage,
    private val jobRepository: ImageJobRepository,
) {
    private val log = LoggerFactory.getLogger(javaClass)

    @Async("imageJobExecutor")
    fun process(jobId: String) {
        val job = jobRepository.findById(jobId).orElse(null) ?: return
        job.markProcessing()
        jobRepository.save(job)

        try {
            val generated = imageGenerationService.generate(
                ImageGenerationRequest(prompt = job.prompt, aspectRatio = job.aspectRatio)
            )
            val extension = if (generated.mimeType.contains("jpeg")) "jpg" else "png"
            val storedPath = imageStorage.store(generated.bytes, extension)

            job.markCompleted(storedPath, generated.mimeType, generated.modelText)
            jobRepository.save(job)
            log.info("Image job {} completed: {}", jobId, storedPath)
        } catch (ex: Exception) {
            log.error("Image job {} failed", jobId, ex)
            job.markFailed(ex.message ?: "Unknown error")
            jobRepository.save(job)
        }
    }
}
```

---

## Testing and end-to-end verification

`ImageJobFlowTests` verifies the full state machine (`PENDING` → `PROCESSING` → `COMPLETED`) and storage persistence using `@MockitoBean` for `ImageModel`:

```kotlin
@SpringBootTest(properties = ["image.storage.local.base-dir=build/test-generated-images"])
class ImageJobFlowTests {

    @MockitoBean
    private lateinit var imageModel: ImageModel

    @Autowired
    private lateinit var imageJobService: ImageJobService

    @Test
    fun `submits job and stores generated image asynchronously`() {
        val submitted = imageJobService.submit(ImageGenerationRequest(prompt = "Blog thumbnail"))
        assertThat(submitted.status).isEqualTo(ImageJobStatus.PENDING)

        val completed = awaitTerminalState(submitted.id)
        assertThat(completed.status).isEqualTo(ImageJobStatus.COMPLETED)
        assertThat(completed.mimeType).isEqualTo("image/png")
    }
}
```

### Test execution output

![Console output showing the async ImageModel worker and storage pipeline test passing](/assets/images/2026-04-09/image-job-async-worker-test-pass.png)
_Figure 1. JUnit 5 test confirming async job execution and persistent file storage._

### Polling the REST API with curl

Submitting a job returns `202 Accepted` with a job ID. Polling `GET /api/images/jobs/{id}` returns the `downloadUrl` once the worker marks the job `COMPLETED`:

![cURL output showing 202 Accepted submission and status polling to COMPLETED](/assets/images/2026-04-09/image-generation-job-status-flow.png)
_Figure 2. REST polling flow from `202 Accepted` (`PENDING`) through `COMPLETED`._

### Browser preview of the stored image

Opening `/api/images/jobs/{id}/download` streams the stored `image/png` binary back to the browser:

![Browser preview of the 16:9 image generated by Gemini and served from storage](/assets/images/2026-04-09/generated-image-storage-browser-preview.png)
_Figure 3. Generated 16:9 image served directly from local storage via the download endpoint._

---

## Production caveats and checklist

Before deploying this pattern to production, harden four operational areas:

> **Trigger `@Async` only after the transaction commits**: If `ImageJobService.submit()` saves the `PENDING` row inside `@Transactional` and immediately calls `worker.process(jobId)`, the background thread can query the database before the commit is visible, get `null`, and exit silently. Dispatch the worker from a `TransactionSynchronization.afterCommit` callback or `@TransactionalEventListener(phase = AFTER_COMMIT)`.
{: .prompt-warning }

- **Guard against path traversal in `load(storedPath)`**: Always resolve `storedPath` against `root`, normalize it, and verify `resolved.startsWith(root)` before reading bytes from disk.
- **Bound the `imageJobExecutor` pool and queue**: An unbounded queue lets traffic spikes pile Base64 buffers onto the JVM heap until OOM. Set explicit `corePoolSize`, `maxPoolSize`, and `queueCapacity` with `AbortPolicy` mapped to `429 Too Many Requests`.
- **Swap local disk for object storage in multi-pod deployments**: Local files aren't shared across pods. Replace `LocalFileSystemImageStorage` with S3 or GCS and return short-lived presigned URLs instead of streaming binaries through Spring MVC. If your service also needs the reverse flow—reading user-uploaded images and audio—see [parsing receipts and audio meetings with Spring AI and Gemini](/en/posts/spring-ai-gemini-multimodal-vision-audio/).

### Pre-deploy checklist

- [ ] Configure a dedicated, bounded `ThreadPoolTaskExecutor` with a rejection policy for `imageJobExecutor`.
- [ ] Dispatch async workers only after the `PENDING` job transaction commits (`AFTER_COMMIT`).
- [ ] Omit `person-generation` unless authenticating against Google Cloud Vertex AI.
- [ ] Validate resolved storage paths against `root` (or switch to S3/GCS with presigned URLs).

### References

{% linkpreview "https://docs.spring.io/spring-ai/reference/api/imageclient.html" %}
{% linkpreview "https://ai.google.dev/gemini-api/docs/image-generation" %}

> The complete source code for this walkthrough is in [cmsong111/spring-ai-examples/image-generation](https://github.com/cmsong111/spring-ai-examples/tree/master/image-generation).
