---
title: "Deduplicating article views with Redis SETNX and JPA"
description: "Use an atomic Redis write and a JPQL bulk update to count article views once per 24 hours while preserving article reads during cache failures."
date: 2024-08-05 12:00:00 +0000
tags: [spring-boot, kotlin, redis, jpa]
alt_url: /posts/Wanted-be-challenge-view-count-redis/
mermaid: true
image:
  path: /assets/images/2024-08-01/wanted-challenge-banner.jpg
  alt: "Wanted Backend Challenge banner for article view counting"
---

> Repeated refreshes were inflating article view counts. I used Redis to reserve one count per article and client for 24 hours, then left the increment itself to the database.

> The examples use **Kotlin 1.9, Java 21, Spring Boot 3.5, Spring Data Redis, and Spring Data JPA**.
{: .prompt-info }

## Choosing the deduplication window

Preventing duplicate article views from repeated page refreshes comes down to choosing where to remember recent visits and how much write load you're willing to pay for an approximate counter.

| Approach | Storage | Advantage | Limitation |
| :--- | :--- | :--- | :--- |
| Cookie or localStorage | Client | No server-side record per visit | Easily bypassed by clearing cookies or calling the API with `curl` |
| Relational view log | Database | Durable history for analytics and auditing | Inserts a row on every qualifying view and requires retention cleanup |
| Redis keys with a TTL (`SETNX`) | In-memory store | Atomic claims and automatic expiration | Adds an infrastructure dependency that needs fault isolation |

I chose Redis keys with a 24-hour TTL because an article view counter doesn't need permanent per-visit rows in PostgreSQL, and automatic expiration avoids writing cleanup batch jobs. The 24-hour window starts when the first qualifying request writes the key; another visit 12 hours later doesn't extend the expiration.

To identify a visitor without forcing login, I combined the article ID, client IP address, and a hash of the `User-Agent` header. Relying on IP address alone collapses everyone behind the same office NAT or public Wi-Fi router into one visitor. Including `User-Agent` narrows that grouping, though visitors behind the same router on identical browsers can still collide.

```kotlin
// article/domain/ArticleView.kt
package org.project.portfolio.article.domain

import java.security.MessageDigest

data class ArticleView(
    val id: String,
    val articleId: Long,
    val ip: String,
    val userAgent: String,
) {
    companion object {
        fun createKey(
            articleId: Long,
            ip: String,
            userAgent: String,
        ): String {
            val newIp: String = ip.replace(':', '.')
            val hashUserAgent: String = MessageDigest.getInstance("SHA-256")
                .digest(userAgent.toByteArray())
                .joinToString("") { "%02x".format(it) }
                .take(10)
            return "$articleId:${newIp}_$hashUserAgent"
        }
    }
}
```

Two small details in `ArticleView.createKey` keep Redis keys clean: replacing colons (`:`) with dots (`.`) prevents IPv6 addresses from colliding with Redis's namespace delimiter, and taking the first 10 hex characters of the SHA-256 digest compresses verbose `User-Agent` strings to keep key memory bounded. Because visitors can still collide or switch clients, I treat this counter as approximate engagement data rather than an audit log.

## Making the claim atomic

My first implementation used Spring Data Redis's `@RedisHash` and `CrudRepository`, checking `findByIdOrNull` and then calling `save` on a miss. That approach has two flaws under real traffic:

1. **TOCTOU (Time-of-Check to Time-of-Use) race condition:** When two concurrent requests arrive for the same article and client, both threads can read `null` before either writes the key, letting both requests increment the database view count.
2. **Extra memory and round trips:** `@RedisHash` creates an auxiliary Redis `SET` index without a TTL alongside the data `HASH`, which lingers in memory even after individual hash entries expire.

![Redis showing the hash and auxiliary set created by a Redis repository](/assets/images/2024-08-05/screenshot-03.png)
_Figure 1. The `@RedisHash` repository mapping creates a data hash alongside an auxiliary set without a TTL._

To eliminate both issues, I kept the JSON-serialized `RedisTemplate` in `RedisConfig` for general caching and switched view flags to Spring Boot's auto-configured `StringRedisTemplate`. Calling `opsForValue().setIfAbsent(viewKey, "1", Duration.ofHours(24))` executes a single atomic Redis command (`SET key "1" NX EX 86400`). Because Redis executes commands on a single-threaded event loop, only one concurrent caller receives `true` for an absent key, while every subsequent request within 24 hours gets `false` and skips the database write.

```mermaid
flowchart TD
    A["GET /api/v1/articles/{id}"] --> B["Redis SET NX EX 86400"]
    B -->|"First view"| C["Increment count"]
    B -->|"Duplicate"| D["Skip increment"]
    B -.->|"Cache error"| E["Log and continue"]
    C --> F["Return article"]
    D --> F
    E --> F
```

## Incrementing the counter in the database

Even after Redis deduplicates repeat requests from the same client, two distinct visitors can still pass `SETNX` for the same article at the exact same moment. Updating the counter via JPA dirty checking (`article.viewCount++`) fails in two ways: two concurrent transactions can read the same initial value and overwrite each other (lost update), and mutating a managed `Article` triggers `BaseTimeEntity`'s `@LastModifiedDate`, polluting `updatedAt` on plain read traffic.

Instead, I moved the increment to a JPQL bulk update in `ArticleRepository`:

```kotlin
// article/domain/ArticleRepository.kt
@Repository
interface ArticleRepository : JpaRepository<Article, Long> {
    @Modifying(clearAutomatically = true, flushAutomatically = true)
    @Query(
        """
        update Article a
        set a.viewCount = a.viewCount + 1
        where a.id = :id""",
    )
    fun increaseViewCount(id: Long): Int
}
```

Running `set a.viewCount = a.viewCount + 1` in SQL delegates atomicity to the database row lock and bypasses JPA Auditing, so `updatedAt` keeps reflecting actual content edits instead of shifting every time someone opens the page. Because JPQL bulk updates execute directly against the database and bypass Hibernate's first-level (L1) cache, both `@Modifying` flags matter: `flushAutomatically = true` flushes any pending persistence-context writes before the update runs so earlier changes aren't lost or out of order, and `clearAutomatically = true` detaches loaded entities immediately afterward so a subsequent read in the same persistence context fetches the incremented `viewCount` from PostgreSQL instead of returning a stale cached instance.

One trade-off of `clearAutomatically = true` is that any managed entity loaded earlier in the same transaction becomes detached after `increaseViewCount` runs. In this design, `increaseArticleViewCount` runs in its own short write transaction and only checks `existsById` beforehand, so clearing the L1 cache has no side effects on other managed entities.

## Keeping the article read available

Incrementing a view count is secondary to serving the article body. If Redis goes down or times out, `GET /api/v1/articles/{articleId}` shouldn't fail with `500 Internal Server Error`. In `ArticleQueryService`, I placed `existsById` outside the `try-catch` block so missing articles still return `404 Not Found`, and isolated Redis failures inside `try-catch` with a warning log.

```kotlin
// article/application/ArticleQueryService.kt
@Service
@Transactional(readOnly = true)
class ArticleQueryService(
    private val articleRepository: ArticleRepository,
    private val stringRedisTemplate: StringRedisTemplate,
) {
    @Transactional
    fun increaseArticleViewCount(
        articleId: Long,
        ip: String,
        userAgent: String,
    ) {
        if (!articleRepository.existsById(articleId)) {
            throw NotFoundException(Article::class.java, mapOf("articleId" to articleId))
        }

        try {
            val viewKey = "$ARTICLE_VIEW_KEY_PREFIX${ArticleView.createKey(articleId, ip, userAgent)}"
            val isFirstView = stringRedisTemplate.opsForValue()
                .setIfAbsent(viewKey, "1", VIEW_TTL) == true

            if (isFirstView) {
                articleRepository.increaseViewCount(articleId)
                logger.info {
                    mapOf("articleId" to articleId, "ip" to ip, "userAgent" to userAgent)
                }
            }
        } catch (e: Exception) {
            logger.warn(e) { "Could not update the article view count: articleId=$articleId" }
        }
    }

    companion object {
        private const val ARTICLE_VIEW_KEY_PREFIX = "article_views:"
        private val VIEW_TTL: Duration = Duration.ofHours(24)
        private val logger: KLogger = KotlinLogging.logger {}
    }
}
```

Keep two edge cases in mind with this `try-catch` boundary. First, it wraps both the Redis call and `articleRepository.increaseViewCount(articleId)`; if a database exception marks the active transaction rollback-only, Spring can still raise an error when committing the transaction. Second, Redis and PostgreSQL don't share a distributed transaction—if `setIfAbsent` succeeds and the SQL update fails, that visitor's view won't be retried until the 24-hour key expires. For a board counter that trade-off is acceptable; for metered billing or strict analytics, use a durable event pipeline instead.

```kotlin
// article/presentation/ArticleController.kt
@GetMapping("/{articleId}")
@Operation(summary = "Get article details")
fun getArticle(
    @PathVariable @Parameter(description = "Article ID") articleId: Long,
    request: HttpServletRequest,
): ResponseEntity<ArticleResponse> {
    articleQueryService.increaseArticleViewCount(
        articleId = articleId,
        ip = request.remoteAddr,
        userAgent = request.getHeader("User-Agent") ?: "Unknown User-Agent",
    )
    return ResponseEntity.ok(
        articleQueryService.getArticle(articleId),
    )
}
```

Calling `increaseArticleViewCount` and `getArticle` separately from `ArticleController` is deliberate. Because `ArticleQueryService` is annotated with class-level `@Transactional(readOnly = true)`, invoking the writable `@Transactional` method from inside `getArticle` would bypass Spring's AOP proxy (self-invocation) and run under the read-only transaction. Invoking both methods from the controller keeps the writable increment and the read-only detail query in clean, separate transaction boundaries.

## Testing the counter behind a proxy

Behind Nginx or an AWS Application Load Balancer, `request.remoteAddr` defaults to the proxy's internal IP address, which groups every visitor under the same deduplication key and suppresses legitimate views from different networks. Enabling `server.forward-headers-strategy: framework` in `application-prod.yml` activates Spring's `ForwardedHeaderFilter` so `request.remoteAddr` resolves the real client IP from `X-Forwarded-For` without rewriting controller code. Keep this setting scoped to the production profile (or environments behind a reverse proxy) so local development and direct test calls don't trust arbitrary forwarded headers by default.

```yaml
# src/main/resources/application-prod.yml
server:
  forward-headers-strategy: framework
```

> **Security caveat:** Only enable `forward-headers-strategy: framework` behind a trusted reverse proxy that overwrites client-supplied `X-Forwarded-For` headers. Otherwise a caller can spoof `X-Forwarded-For` on every request to inflate view counts. If strict integrity is required (such as revenue-sharing or settlement counts), pair this with authenticated account-based tracking.
{: .prompt-warning }

Before deploying view-count deduplication to production, verify these four behaviors:

- [ ] Send concurrent requests with the same article ID, IP, and `User-Agent`, confirming `viewCount` increments only once before the 24-hour TTL expires.
- [ ] Change either the article ID or client identity and verify that each combination tracks independently.
- [ ] Compare `updatedAt` before and after a detail request to confirm viewing an article doesn't modify its timestamp.
- [ ] Stop Redis and verify that an existing article still returns `200 OK` while a nonexistent article ID still returns `404 Not Found`.

{% linkpreview "https://redis.io/docs/latest/commands/set/" %}

{% linkpreview "https://github.com/cmsong111/Wanted-PreOnBoarding-Backend-Challenge" %}
