---
title: "Optimizing article and comment queries with Spring Data JPA"
description: "Separate read and write services, batch author and collection lookups, and test a ten-day editing limit using an injected Clock in Kotlin."
date: 2024-08-03 12:00:00 +0900
tags: [spring-boot, kotlin, jpa, architecture]
alt_url: /posts/wanted-be-challenge-article-comment-cqrs/
mermaid: true
image:
  path: /assets/images/2024-08-01/wanted-challenge-banner.jpg
  alt: "Wanted Backend Challenge banner for article and comment CQRS"
---

> Article and comment endpoints exposed two separate problems. The list response fetched collections and authors one query at a time, and updates mixed remote uploads with database work. I split query and command services around the same database and gave both paths explicit transaction boundaries.

> The examples use **Kotlin 1.9.25, Spring Boot 3.5, Java 21, and Spring Data JPA with Hibernate 6**.
{: .prompt-info }

## Separating query and command services

In a bulletin board, read endpoints and write endpoints stress the database in very different ways. List and detail views suffer from N+1 queries across authors, images, and tags, while create and update flows mix external image uploads with transactional persistence. I split the application layer into `ArticleQueryService` / `ArticleCommandService` and `CommentQueryService` / `CommentCommandService` while keeping both sides on the same PostgreSQL database.

```mermaid
flowchart TD
    C["ArticleController / CommentController"]
    Q["QueryService (readOnly)"]
    M["Command service"]
    S["External storage"]
    D["Repository & PostgreSQL"]

    C -->|"GET"| Q
    C -->|"POST / PATCH / DELETE"| M
    M -->|"Upload image"| S
    Q -->|"Batch fetch"| D
    M -->|"TransactionTemplate"| D
```

I intentionally stopped at service-level (lightweight) CQRS instead of introducing a separate read database or event sourcing. Splitting physical stores brings projection synchronization, backfill pipelines, and eventual-consistency trade-offs that this board's traffic doesn't warrant. Splitting the service classes alone still gives each path an explicit transaction policy and cleaner constructor dependencies.

| Aspect | Query service | Command service |
| :--- | :--- | :--- |
| Transaction | `@Transactional(readOnly = true)` at class level | Writable `@Transactional` or `TransactionTemplate` |
| Hibernate behavior | Skips dirty-checking snapshots and uses `MANUAL` flush mode | Full dirty checking on managed entities |
| Collaborators | Repositories and `StringRedisTemplate` | Repositories, `StorageService`, `ApplicationEventPublisher`, and `Clock` |

On the command side, `ArticleCommandService` uploads every attachment through `StorageService` before opening a database transaction. Wrapping only the persistence block in `TransactionTemplate` keeps HikariCP connections out of slow remote HTTP calls. [The ImgBB integration](/en/posts/wanted-be-challenge-imgbb-http-exchange/) walks through that transaction boundary and its partial-failure trade-offs in detail.

```kotlin
// src/main/kotlin/org/project/portfolio/article/application/ArticleCommandService.kt
@Service
class ArticleCommandService(
    private val articleRepository: ArticleRepository,
    private val userRepository: UserRepository,
    private val storageService: StorageService,
    private val eventPublisher: ApplicationEventPublisher,
    private val transactionTemplate: TransactionTemplate,
    private val clock: Clock,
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
}
```

## Mapping ordered images and distinct tags

`Article` owns two value collections with different semantics. Uploaded images must render in the exact order the author attached them, so I mapped `images` as `List<String>` with `@OrderColumn(name = "image_order")`. Tags must be unique and have no display order requirement, so I mapped `tags` as `MutableSet<String>`.

```kotlin
// src/main/kotlin/org/project/portfolio/article/domain/Article.kt
@Entity
@SoftDelete(columnName = "is_deleted")
class Article(
    @Id
    @GeneratedValue(strategy = GenerationType.IDENTITY)
    var id: Long = 0L,
    @Column(length = 400)
    var title: String,
    @Column(columnDefinition = "TEXT")
    var content: String,
    @ElementCollection
    @CollectionTable(name = "article_images")
    @OrderColumn(name = "image_order")
    var images: List<String> = mutableListOf(),
    @ElementCollection
    @CollectionTable(name = "article_tags")
    var tags: MutableSet<String> = mutableSetOf(),
    var authorId: Long,
    var viewCount: Long = 0,
) : BaseTimeEntity() {
    fun update(
        title: String?,
        content: String?,
        images: List<String>? = null,
        tags: List<String>? = null,
    ) {
        title?.let { this.title = it }
        content?.let { this.content = it }
        images?.let { this.images = it }
        tags?.let {
            this.tags.clear()
            this.tags.addAll(it.map { tag -> tag.trim() }.filter { tag -> tag.isNotEmpty() })
        }
    }
}
```

Choosing the right Kotlin collection type directly affects the SQL Hibernate generates on updates:

| Mapping | Hibernate collection type | Update SQL behavior | Best fit |
| :--- | :--- | :--- | :--- |
| `List` (no `@OrderColumn`) | `PersistentBag` | Can delete every row and reinsert the whole collection | Avoid for mutable element collections |
| `List` + `@OrderColumn` | `PersistentList` | Persists and updates explicit position indices | Ordered lists like attached images |
| `MutableSet` | `PersistentSet` | Diffs against snapshot and emits row-level `DELETE`/`INSERT` | Unordered, unique values like tags |

Because `tags` is a `MutableSet`, mutating the existing Hibernate-managed `PersistentSet` via `clear()` and `addAll()` keeps the collection wrapper intact. At flush time, Hibernate compares the final set against its initial snapshot and deletes or inserts only the changed rows instead of wiping the whole `article_tags` group. Always verify the emitted SQL when collection size grows, because mapping details still control the exact query plan.

For keyword search across titles and bodies, I placed a single JPQL query (`searchByKeyword`) in `ArticleRepository` and normalized blank inputs in the service with `keyword?.trim()?.takeIf { it.isNotEmpty() }`.

```kotlin
// src/main/kotlin/org/project/portfolio/article/domain/ArticleRepository.kt
@Query(
    """
    SELECT a FROM Article a
    WHERE :keyword IS NULL OR :keyword = ''
       OR a.title LIKE CONCAT('%', :keyword, '%')
       OR a.content LIKE CONCAT('%', :keyword, '%')
    """,
)
fun searchByKeyword(
    @Param("keyword") keyword: String? = null,
    pageable: Pageable,
): Page<Article>
```

The trade-off with `LIKE '%keyword%'` is well known: a leading wildcard prevents PostgreSQL from using a standard B-tree index range scan. For a small board, one JPQL query keeps search simple and avoids extra infrastructure. Once table size makes substring scans slow, inspect `EXPLAIN ANALYZE` before choosing between a PostgreSQL `pg_trgm` GIN index (for literal substrings) and a dedicated full-text search engine (for tokenized relevance ranking).

## Batching collections and author lookups

To keep DDD aggregate boundaries loose, `Article` and `Comment` store `authorId: Long` instead of holding a `@ManyToOne` reference to `User`. Even without that ORM association, list responses still need each author's summary plus each article's lazy `images` and `tags` collections. That creates two distinct N+1 paths that need separate fixes:

1. **Collection N+1 (`images`, `tags`):** Setting `default_batch_fetch_size: 100` in `application.yml` tells Hibernate to batch lazy collection initializations into `IN (...)` queries of up to 100 article IDs at a time.
2. **Author N+1 (`authorId`):** In `ArticleQueryService`, I collect distinct `authorId` values from the current page, load all matching users in a single `userRepository.findAllById(authorIds)` call, index them into a `Map<Long, User>` with `associateBy { it.id }`, and join them in memory while building DTOs.

```yaml
# src/main/resources/application.yml
spring:
  jpa:
    open-in-view: false
    properties:
      hibernate:
        default_batch_fetch_size: 100
```

```kotlin
// src/main/kotlin/org/project/portfolio/article/application/ArticleQueryService.kt
@Service
@Transactional(readOnly = true)
class ArticleQueryService(
    private val articleRepository: ArticleRepository,
    private val stringRedisTemplate: StringRedisTemplate,
    private val commentRepository: CommentRepository,
    private val userRepository: UserRepository,
) {
    fun getArticles(
        keyword: String?,
        pageable: Pageable,
    ): Page<ArticleSummaryResponse> {
        val articles = articleRepository.searchByKeyword(
            keyword = keyword?.trim()?.takeIf { it.isNotEmpty() },
            pageable = pageable,
        )
        val authorIds = articles.content.map { it.authorId }.distinct()
        val authorsById = userRepository.findAllById(authorIds).associateBy { it.id }

        return articles.map { article ->
            ArticleSummaryResponse.from(
                article = article,
                author = UserSummaryResponse.from(authorsById[article.authorId]),
            )
        }
    }

    fun getArticle(id: Long): ArticleResponse {
        val article = articleRepository.findByIdOrNull(id)
            ?: throw NotFoundException(Article::class.java, mapOf("articleId" to id))

        val comments = commentRepository.findByArticleId(id)
        val userIds = (comments.map { it.authorId } + article.authorId).distinct()
        val usersById = userRepository.findAllById(userIds).associateBy { it.id }

        return ArticleResponse.from(
            article = article,
            author = UserSummaryResponse.from(usersById[article.authorId]),
            comments = comments.map { comment ->
                CommentResponse.from(
                    comment = comment,
                    author = UserSummaryResponse.from(usersById[comment.authorId]),
                )
            },
        )
    }
}
```

Notice that `getArticle` combines the article author and all comment authors into a single deduplicated `userIds` list so `users` is queried only once instead of issuing separate batches for the post and its replies. Because `open-in-view` is `false`, every lazy collection (`images`, `tags`) must be accessed inside the `@Transactional(readOnly = true)` service method while building `ArticleSummaryResponse` or `ArticleResponse`. Finishing DTO conversion inside the read transaction guarantees Jackson never touches a detached Hibernate proxy during HTTP response serialization and avoids `LazyInitializationException`. It also keeps the persistence context short-lived so database connections return to HikariCP immediately after query execution rather than waiting for slow clients to read the JSON stream.

## Serving comments as a page

Embedding every comment directly inside the article detail payload works on small threads, but payloads grow unbounded as discussions get longer. To keep response sizes predictable, I added a dedicated paged comments endpoint at `GET /api/v1/articles/{articleId}/comments`.

```kotlin
// src/main/kotlin/org/project/portfolio/article/presentation/CommentController.kt
@GetMapping
@Operation(summary = "List article comments by page")
fun getComments(
    @PathVariable articleId: Long,
    @PageableDefault(page = 0, size = 20, sort = ["createdAt"], direction = Sort.Direction.ASC)
    @ParameterObject pageable: Pageable,
): ResponseEntity<PagedModel<CommentResponse>> {
    return ResponseEntity.ok(
        PagedModel(
            commentQueryService.getComments(
                articleId = articleId,
                pageable = pageable,
            ),
        ),
    )
}
```

```kotlin
// src/main/kotlin/org/project/portfolio/article/application/CommentQueryService.kt
@Service
@Transactional(readOnly = true)
class CommentQueryService(
    private val articleRepository: ArticleRepository,
    private val commentRepository: CommentRepository,
    private val userRepository: UserRepository,
) {
    fun getComments(
        articleId: Long,
        pageable: Pageable,
    ): Page<CommentResponse> {
        if (!articleRepository.existsById(articleId)) {
            throw NotFoundException(Article::class.java, mapOf("articleId" to articleId))
        }

        val comments = commentRepository.findByArticleId(articleId, pageable)
        val authorIds = comments.content.map { it.authorId }.distinct()
        val authorsById = userRepository.findAllById(authorIds).associateBy { it.id }

        return comments.map { comment ->
            CommentResponse.from(
                comment = comment,
                author = UserSummaryResponse.from(authorsById[comment.authorId]),
            )
        }
    }
}
```

`CommentQueryService` checks `articleRepository.existsById(articleId)` before querying comments so requests for a nonexistent article receive `404 Not Found` rather than a misleading empty `200 OK` page. Because `Article` uses `@SoftDelete(columnName = "is_deleted")`, that existence check automatically filters out soft-deleted posts too. The service then applies the same `findAllById` batch lookup for comment authors so a page of 20 comments from 20 different users still triggers only one `users` query. On the controller side, wrapping `Page<CommentResponse>` in Spring Data's `PagedModel` stabilizes the serialized JSON contract (`content` and `page` metadata) and eliminates Spring Data's warning about serializing `PageImpl` directly.

## Testing the ten-day editing rule

One domain requirement was that authors can edit an article only for the first ten days after creation. Calling `Instant.now()` directly inside an entity or service ties unit tests to the system clock and makes boundary conditions awkward to verify. Instead, I registered a `Clock.systemUTC()` bean in `ClockConfig` and encapsulated the rule in `Article.isEditableAt(now)`.

```kotlin
// src/main/kotlin/org/project/portfolio/config/ClockConfig.kt
@Configuration
class ClockConfig {
    @Bean
    fun clock(): Clock = Clock.systemUTC()
}
```

```kotlin
// src/main/kotlin/org/project/portfolio/article/domain/Article.kt (excerpt)
companion object {
    const val EDITABLE_DAYS: Long = 10L
}

fun isEditableAt(now: Instant): Boolean {
    return createdAt.until(now, ChronoUnit.DAYS) < EDITABLE_DAYS
}
```

```kotlin
// src/main/kotlin/org/project/portfolio/article/domain/validator/ArticleValidator.kt
@Component
class ArticleValidator(
    private val articleRepository: ArticleRepository,
    private val userRepository: UserRepository,
    private val clock: Clock = Clock.systemUTC(),
) {
    fun isEditable(
        articleId: Long,
        email: String,
    ): Boolean {
        val article = articleRepository.findByIdOrNull(articleId)
            ?: throw NotFoundException(Article::class.java, mapOf("articleId" to articleId))

        val user: User = userRepository.findByEmail(email)
            ?: throw NotFoundException(User::class.java, mapOf("email" to email))

        if (article.authorId != user.id) {
            return false
        }

        return article.isEditableAt(Instant.now(clock))
    }
}
```

In `ArticleController.updateArticle`, `@PreAuthorize("isAuthenticated() and (hasRole('ROLE_ADMIN') or @articleValidator.isEditable(#articleId, authentication.name))")` evaluates ownership and the ten-day window before the controller invokes `ArticleCommandService`. That rejects unauthorized or expired edits with `403` before wasting bandwidth uploading replacement images. In unit tests, injecting `Clock.fixed(...)` lets me assert the exact boundary around day 10 deterministically. If the ten-day invariant must also hold across a long-running upload, recheck `article.isEditableAt(Instant.now(clock))` inside the command's database transaction as well.

> **Operational caveat:** Keep `Clock.systemUTC()` aligned with the database session time zone (`UTC`) so timestamp comparisons don't drift across environments. Always test an instant just before the ten-day cutoff, the exact boundary, and an instant just after it.
{: .prompt-warning }

Before deploying the article and comment endpoints, verify these four items:

- [ ] Inspect Hibernate SQL logs for an article page with multiple authors, images, and tags to confirm collections and authors load in batched `IN` queries.
- [ ] Compare the emitted SQL when adding or removing a single tag (`MutableSet`) versus reordering images (`@OrderColumn`).
- [ ] Call `GET /api/v1/articles/{articleId}/comments` for both a missing article (`404`) and an existing article with zero comments (empty `PagedModel`).
- [ ] Verify that an expired edit returns `403` before any `StorageService` upload runs, and test the `ROLE_ADMIN` bypass separately.

{% linkpreview "https://docs.spring.io/spring-data/jpa/reference/jpa/query-methods.html" %}

{% linkpreview "https://github.com/cmsong111/Wanted-PreOnBoarding-Backend-Challenge" %}
