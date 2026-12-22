---
title: "Uploading to ImgBB outside Spring database transactions"
description: "Use Spring HTTP interfaces for ImgBB and bound the database transaction with TransactionTemplate so remote uploads do not hold connections idle."
date: 2024-08-04 12:00:00 +0900
tags: [spring-boot, kotlin, rest-client, transaction]
alt_url: /posts/wanted-be-challenge-imgbb-http-exchange/
mermaid: true
image:
  path: /assets/images/2024-08-01/wanted-challenge-banner.jpg
  alt: "Wanted Backend Challenge banner for image uploads and transactions"
---

> A slow image upload can hold a database connection idle if both operations sit inside one transaction. I used a Spring HTTP interface for ImgBB and opened the write transaction only after the upload returned.

> The examples use **Spring Boot 3.5, Spring Framework 6, Kotlin 1.9, and Java 21**.
{: .prompt-info }

## Keeping storage behind a profile-specific interface

Both article creation (`POST /api/v1/articles`) and updates (`PATCH /api/v1/articles/{articleId}`) accept multipart image attachments. Saving uploaded files onto a local container filesystem breaks as soon as you run more than one application instance, because replicas don't share local disks. On the other hand, calling an external storage SDK directly from `ArticleCommandService` tightly couples domain use cases to a single vendor and forces every integration test to deal with credentials or network availability.

To avoid both traps, I introduced a minimal `StorageService` interface and bound different implementations by Spring profile.

```kotlin
// common/storage/StorageService.kt
package org.project.portfolio.common.storage

import org.springframework.web.multipart.MultipartFile

interface StorageService {
    fun uploadFile(file: MultipartFile): String
}
```

Under `prod` and `local`, Spring injects the `ImgBB` implementation. Under `test`, it injects `MockStorage`, which returns a deterministic URL immediately without API keys or outbound HTTP calls.

```kotlin
// src/test/kotlin/org/project/portfolio/config/MockStorage.kt
package org.project.portfolio.config

import org.project.portfolio.common.storage.StorageService
import org.springframework.stereotype.Component
import org.springframework.web.multipart.MultipartFile

@Component
class MockStorage : StorageService {
    override fun uploadFile(file: MultipartFile): String {
        return "https://mock-storage.com/${file.originalFilename}"
    }
}
```

Keeping storage behind `StorageService` has two practical benefits. First, if the project later migrates from ImgBB to Amazon S3 or Cloudflare R2, `ArticleCommandService` doesn't change—only the adapter on the other side of the interface does. Second, the main test suite stays fast and deterministic, while a smaller, isolated integration test can still verify real ImgBB authentication, multipart encoding, and timeout handling separately.

## Configuring the HTTP interface

In a Spring MVC project, there are three common ways to declare an outbound HTTP client:

| Client setup | Extra dependency | Fit in a Spring MVC app |
| :--- | :--- | :--- |
| `RestClient` + `@HttpExchange` | None (built into `starter-web`) | Synchronous declarative interface; fits servlet apps cleanly |
| `WebClient` + `@HttpExchange` | `starter-webflux` required | Nonblocking reactive client; heavy dependency for pure MVC |
| OpenFeign | `spring-cloud-openfeign` required | Declarative, but adds Spring Cloud version management overhead |

Because this project is a standard servlet-based Spring MVC application, `RestClient` paired with Spring 6's `@HttpExchange` gives me a clean declarative interface without pulling in WebFlux or Spring Cloud.

```kotlin
// common/storage/ImgBB.kt
package org.project.portfolio.common.storage

import com.fasterxml.jackson.databind.JsonNode
import org.springframework.beans.factory.annotation.Value
import org.springframework.context.annotation.Profile
import org.springframework.http.MediaType
import org.springframework.http.client.SimpleClientHttpRequestFactory
import org.springframework.stereotype.Component
import org.springframework.web.bind.annotation.RequestParam
import org.springframework.web.bind.annotation.RequestPart
import org.springframework.web.client.RestClient
import org.springframework.web.client.support.RestClientAdapter
import org.springframework.web.multipart.MultipartFile
import org.springframework.web.service.annotation.HttpExchange
import org.springframework.web.service.annotation.PostExchange
import org.springframework.web.service.invoker.HttpServiceProxyFactory
import java.time.Duration

@Component
@Profile("prod", "local")
class ImgBB(
    @Value("\${storage.imgbb.api-key}")
    private val apiKey: String,
) : StorageService {
    private val requestFactory = SimpleClientHttpRequestFactory().apply {
        setConnectTimeout(Duration.ofSeconds(3))
        setReadTimeout(Duration.ofSeconds(10))
    }

    private val factory = HttpServiceProxyFactory.builder()
        .exchangeAdapter(
            RestClientAdapter.create(
                RestClient.builder()
                    .requestFactory(requestFactory)
                    .build(),
            ),
        )
        .build()

    private val imgbbClient = factory.createClient(ImgBBClient::class.java)

    override fun uploadFile(file: MultipartFile): String {
        return imgbbClient
            .uploadImage(
                key = apiKey,
                name = file.originalFilename,
                image = file,
            )["data"]["url"]
            .asText()
    }

    @HttpExchange(url = "https://api.imgbb.com/1")
    interface ImgBBClient {
        @PostExchange("/upload", contentType = MediaType.MULTIPART_FORM_DATA_VALUE)
        fun uploadImage(
            @RequestParam key: String,
            @RequestParam name: String? = null,
            @RequestParam expiration: Int? = null,
            @RequestPart image: MultipartFile,
        ): JsonNode
    }
}
```

Under the hood, `HttpServiceProxyFactory.createClient()` generates a dynamic proxy for `ImgBBClient`. When `uploadImage()` runs, the proxy maps `@RequestParam` arguments (`key`, `name`, `expiration`) to query parameters and `@RequestPart` (`image`) to a `multipart/form-data` part, delegating execution to `RestClientAdapter`. Returning `JsonNode` directly keeps the adapter concise when I only need `["data"]["url"]`, without defining a tree of single-use ImgBB response DTOs.

The most important configuration line in `ImgBB` is the explicit timeout pair on `SimpleClientHttpRequestFactory`: 3 seconds to connect and 10 seconds to read. Java's default `HttpURLConnection` has no timeout by default, meaning a stalled upstream endpoint can pin worker threads indefinitely and cascade into a full outage. Even with Java 21 virtual threads enabled elsewhere in the app, unbounded remote waits still pile up in-flight requests, heap buffers for multipart payloads, and client-side retries. Note the distinction between the two limits: connect timeout bounds TCP handshake wait, while read timeout bounds an individual blocking socket read rather than capping total elapsed time for a large multi-packet upload. Upload size limits (`15MB` per file and per request) and the API key stay externalized in `application.yml`, so container environments can override `IMGBB_API_KEY` without rebuilding the image.

```yaml
# src/main/resources/application.yml
spring:
  servlet:
    multipart:
      max-file-size: 15MB
      max-request-size: 15MB

storage:
  imgbb:
    api-key: ${IMGBB_API_KEY:your-api-key}
```

## Putting the database write after the upload

If `storageService.uploadFile()` executes inside an `@Transactional` service method, Spring acquires a HikariCP database connection before the upload even begins and holds it idle until ImgBB finishes responding. With HikariCP's default pool size of 10 connections, just 10 concurrent image uploads taking 2–10 seconds each exhaust the entire pool. Unrelated read endpoints (`GET /api/v1/articles`) then queue behind the uploads and fail with `SQLTransientConnectionException` even though PostgreSQL itself is completely idle.

To protect the connection pool, I moved image uploads outside the database transaction and wrapped only the repository write inside a short transaction.

```mermaid
flowchart TD
    A["Multipart request"] --> B["Upload before transaction"]
    B --> C["Begin database transaction"]
    C --> D["Save article"]
    D --> E["Commit and release"]
```

Moving `@Transactional` onto a private or helper method in the same `ArticleCommandService` class doesn't work, because internal self-calls bypass Spring's AOP proxy and skip transaction management altogether. Splitting a tiny helper bean just to get a proxy fragments the control flow and makes reading a single use case jump across files. Injecting `TransactionTemplate` solves this directly: one method reads top-to-bottom while keeping the database connection checked out only during the `execute { ... }` lambda. Notice also that `updateArticle` follows the exact same pattern—if `articleUpdateForm.images` is `null`, it skips storage completely and enters `TransactionTemplate` immediately, whereas if new images are present, every upload finishes before PostgreSQL is touched.

One detail worth checking before adopting this pattern is validation order. Because `storageService.uploadFile(it)` runs before `transactionTemplate.execute`, request-level `@Valid` checks on `ArticleForm` and `@PreAuthorize` ownership/deadline checks on `updateArticle` must run at the controller boundary first. That way, malformed payloads or unauthorized callers fail with `400` or `403` before the server spends bandwidth uploading files to ImgBB.

```kotlin
// article/application/ArticleCommandService.kt
@Service
class ArticleCommandService(
    private val articleRepository: ArticleRepository,
    private val userRepository: UserRepository,
    private val storageService: StorageService,
    private val transactionTemplate: TransactionTemplate,
) {
    fun createArticle(
        email: String,
        articleForm: ArticleForm,
    ): ArticleResponse {
        val uploadedImages = articleForm.images.map { storageService.uploadFile(it) }

        return checkNotNull(
            transactionTemplate.execute {
                val user: User = userRepository.findByEmail(email)
                    ?: throw NotFoundException(User::class.java, mapOf("email" to email))

                val article: Article = articleRepository.save(
                    Article.create(
                        title = articleForm.title,
                        content = articleForm.content,
                        authorId = user.id,
                        images = uploadedImages,
                        tags = articleForm.tags,
                    ),
                )

                ArticleResponse.from(
                    article = article,
                    author = UserSummaryResponse.from(user),
                )
            },
        )
    }

    fun updateArticle(
        articleId: Long,
        articleUpdateForm: ArticleUpdateForm,
    ): ArticleResponse {
        val uploadedImages = articleUpdateForm.images?.map { storageService.uploadFile(it) }

        return checkNotNull(
            transactionTemplate.execute {
                val article: Article = articleRepository.findByIdOrNull(articleId)
                    ?: throw NotFoundException(Article::class.java, mapOf("articleId" to articleId))

                article.update(
                    title = articleUpdateForm.title,
                    content = articleUpdateForm.content,
                    images = uploadedImages,
                    tags = articleUpdateForm.tags,
                )

                ArticleResponse.from(
                    article = article,
                    author = UserSummaryResponse.from(
                        userRepository.findByIdOrNull(article.authorId),
                    ),
                )
            },
        )
    }
}
```

In `ArticleController`, `consumes = ["multipart/form-data"]` paired with `@ModelAttribute` binds both text fields and the `List<MultipartFile>` into `ArticleForm` cleanly. Returning `201 Created` with a `Location: /api/v1/articles/{id}` header gives clients the canonical resource URI as soon as the transaction commits, while the response body already includes the resolved image URLs.

```kotlin
// article/presentation/ArticleController.kt (excerpt)
@PostMapping(consumes = ["multipart/form-data"])
@PreAuthorize("isAuthenticated()")
fun createArticle(
    @AuthenticationPrincipal jwt: Jwt,
    @Valid @ModelAttribute articleForm: ArticleForm,
): ResponseEntity<ArticleResponse> {
    return articleCommandService.createArticle(
        email = jwt.subject,
        articleForm = articleForm,
    ).let {
        ResponseEntity
            .created(URI.create("/api/v1/articles/${it.id}"))
            .body(it)
    }
}
```

Separating external I/O from the database transaction protects HikariCP, but it introduces a clear trade-off: the remote upload and the local database commit are no longer atomic. If `userRepository.findByEmail()` throws `NotFoundException` or a database constraint fails after the upload returns, the uploaded file remains in external storage with no database row referencing it.

## Recovering from partial failure

> **Partial-failure warning:** External storage uploads and PostgreSQL transactions commit independently. Always design for orphan files left behind when a local database write rolls back.
{: .prompt-warning }

In production, pair this transaction boundary with three operational safeguards:

- **Compensating deletion and scheduled cleanup.** If your storage provider exposes a delete API, attempt a best-effort compensating delete when `transactionTemplate.execute` throws. When immediate cleanup fails (for instance, due to a transient network error), record the uploaded URL in a cleanup table and let a scheduled job sweep unreferenced objects periodically.
- **Direct client uploads with presigned URLs.** As upload volume grows, proxying megabytes of image bytes through the Spring Boot server consumes heap and network bandwidth. Switching to short-lived presigned upload URLs (on S3 or R2) lets clients upload directly to object storage and submit only the verified object keys to the article API.
- **Bounded sequential uploads and OSIV disabled.** Because `articleForm.images.map { ... }` uploads attachments sequentially, enforce a maximum file count in the request DTO alongside the 15 MB size limit so a single request can't hold a worker thread indefinitely. Keep `spring.jpa.open-in-view: false` so response serialization never re-extends database connection lifetimes.

## Verifying the boundary

Before shipping an upload path backed by `TransactionTemplate`, verify both the happy path under contention and the partial-failure path:

- [ ] Replace `StorageService` with a slow fake in a test and send an unrelated read request while uploads are in flight, confirming reads aren't blocked waiting on HikariCP.
- [ ] Verify that `SimpleClientHttpRequestFactory` enforces the 3-second connect and 10-second read timeouts and that requests exceeding `15MB` fail at the servlet multipart boundary.
- [ ] Make the fake storage upload succeed while forcing the repository write to throw, and confirm your orphan-file logging or compensating cleanup triggers.
- [ ] Confirm DTO validation caps the maximum attachment count per request and that `spring.jpa.open-in-view: false` remains active.

{% linkpreview "https://docs.spring.io/spring-framework/reference/integration/rest-clients.html#rest-http-interface" %}

{% linkpreview "https://github.com/cmsong111/Wanted-PreOnBoarding-Backend-Challenge" %}
