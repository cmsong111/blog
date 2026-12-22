---
title: "Propagating MDC through Spring async domain events"
description: "Publish notification events after commit, carry SLF4J MDC into async workers, and handle executor, scheduler, and delivery failure modes."
date: 2024-08-06 12:00:00 +0900
tags: [spring-boot, kotlin, async, logging]
alt_url: /posts/wanted-be-challenge-async-event-mdc/
mermaid: true
image:
  path: /assets/images/2024-08-01/wanted-challenge-banner.jpg
  alt: "Wanted Backend Challenge banner for asynchronous notifications"
---

> A comment write used to depend directly on notification storage and SSE delivery. I moved that work behind a Spring domain event, and copied logging context into the async executor so the follow-up remained traceable.

> The examples use **Spring Boot 3.5, Kotlin 1.9, and Java 21**.
{: .prompt-info }

## Publishing a snapshot from the article domain

If `CommentCommandService` calls `NotificationCommandService` directly, the article domain takes a compile-time dependency on notification code. Every change to notification delivery or its constructor dependencies ripples back into article services and their unit tests. Direct calls also keep the comment transaction open while another service writes notification rows and pushes SSE frames. If the notification write fails or stalls, the user's comment rolls back even though the comment itself was valid.

To break that coupling, I inverted the dependency with `ApplicationEventPublisher`. The article domain publishes domain facts without importing any notification classes, and a subscriber inside the notification module owns all alert policies. Adding a second side effect later—such as an audit log or analytics counter—means registering another listener instead of editing the comment command.

Each event is an immutable Kotlin `data class` carrying only the scalar fields the listener needs, such as IDs, titles, and display names. Passing a managed JPA entity across threads is risky because an async worker runs outside the caller's persistence context. Accessing a lazy association there throws `LazyInitializationException`, and mutating a shared entity instance can produce unpredictable state.

```kotlin
// article/domain/event/CommentCreateEvent.kt
package org.project.portfolio.article.domain.event

data class CommentCreateEvent(
    val articleId: Long,
    val articleTitle: String,
    val articleAuthorId: Long,
    val commentId: Long,
    val commentAuthorId: Long,
    val commentAuthorName: String,
    val content: String,
)
```

```kotlin
// article/domain/event/ArticleEditDeadlineApproachingEvent.kt
package org.project.portfolio.article.domain.event

data class ArticleEditDeadlineApproachingEvent(
    val articleId: Long,
    val articleTitle: String,
    val authorId: Long,
)
```

After saving a comment, `CommentCommandService` compares `article.authorId` with `user.id` and publishes `CommentCreateEvent` only when another user wrote the comment. Filtering self-comments at the source keeps the notification listener focused on formatting and delivery rather than re-checking article rules. The hourly deadline scheduler follows the same pattern by publishing `ArticleEditDeadlineApproachingEvent` without importing notification code.

```kotlin
// article/application/CommentCommandService.kt
@Service
@Transactional
class CommentCommandService(
    private val articleRepository: ArticleRepository,
    private val commentRepository: CommentRepository,
    private val userRepository: UserRepository,
    private val eventPublisher: ApplicationEventPublisher,
) {
    fun createComment(
        email: String,
        articleId: Long,
        content: String,
    ): CommentResponse {
        val article = articleRepository.findByIdOrNull(articleId)
            ?: throw NotFoundException(Article::class.java, mapOf("articleId" to articleId))

        val user: User = userRepository.findByEmail(email)
            ?: throw NotFoundException(User::class.java, mapOf("email" to email))

        val comment = commentRepository.save(
            Comment.create(
                content = content,
                authorId = user.id,
                articleId = articleId,
            ),
        )

        if (article.authorId != user.id) {
            eventPublisher.publishEvent(
                CommentCreateEvent(
                    articleId = article.id,
                    articleTitle = article.title,
                    articleAuthorId = article.authorId,
                    commentId = comment.id,
                    commentAuthorId = user.id,
                    commentAuthorName = user.name,
                    content = comment.content,
                ),
            )
        }

        return CommentResponse.from(
            comment = comment,
            author = UserSummaryResponse.from(user),
        )
    }
}
```

## Scheduling the listener after commit

A plain `@EventListener` runs synchronously inside `publishEvent()`, before the comment transaction commits. If a later step in the same transaction throws an exception and rolls back, the listener has already sent a ghost notification for a comment that does not exist. Synchronous execution also adds notification I/O latency directly onto the HTTP response time. To avoid both issues, I combined three annotations on the listener: `@TransactionalEventListener(phase = AFTER_COMMIT)`, `@Async("taskExecutor")`, and `@Transactional(propagation = REQUIRES_NEW)`.

```mermaid
flowchart TD
  A["HTTP trace setup"] --> B["Save and publish"]
  B -->|"Commit"| C["AFTER_COMMIT"]
  C -->|"Copy MDC"| D["Async worker"]
  D --> E["Store and send"]
```

Under the hood, the three annotations run in a specific order:

1. **`@TransactionalEventListener(phase = AFTER_COMMIT)`**: `ApplicationListenerMethodTransactionalAdapter` registers an `afterCommit()` callback with `TransactionSynchronizationManager`. Spring invokes the listener only if the originating transaction commits cleanly.
2. **`@Async("taskExecutor")`**: `AsyncExecutionInterceptor` submits the listener invocation to the `taskExecutor` pool so the HTTP servlet thread returns the comment response without waiting for notification storage or SSE delivery.
3. **`@Transactional(propagation = REQUIRES_NEW)`**: By the time `AFTER_COMMIT` fires, the original transaction has already committed and closed. Using the default `REQUIRED` propagation can join a completed transaction context and silently skip committing new database writes. `REQUIRES_NEW` opens a fresh transaction on the worker thread so the notification insert commits reliably.

```kotlin
// notification/application/ArticleNotificationEventListener.kt
@Component
class ArticleNotificationEventListener(
    private val notificationCommandService: NotificationCommandService,
) {
    @Async("taskExecutor")
    @TransactionalEventListener(phase = TransactionPhase.AFTER_COMMIT)
    @Transactional(propagation = Propagation.REQUIRES_NEW)
    fun handleCommentCreated(event: CommentCreateEvent) {
        notificationCommandService.sendNotification(
            notificationRequestDto = NotificationRequestDto(
                title = "New comment",
                content = "${event.commentAuthorName} commented on '${event.articleTitle}'.",
                receiver = event.articleAuthorId,
                sender = "system",
            ),
            sender = "system",
        )
    }

    @Async("taskExecutor")
    @TransactionalEventListener(phase = TransactionPhase.AFTER_COMMIT, fallbackExecution = true)
    @Transactional(propagation = Propagation.REQUIRES_NEW)
    fun handleArticleEditDeadlineApproaching(event: ArticleEditDeadlineApproachingEvent) {
        notificationCommandService.sendNotification(
            notificationRequestDto = NotificationRequestDto(
                title = "Article editing deadline",
                content = "You can edit '${event.articleTitle}' until tomorrow.",
                receiver = event.authorId,
                sender = "system",
            ),
            sender = "system",
        )
    }
}
```

For deadline reminders, I added `fallbackExecution = true`. By default (`fallbackExecution = false`), Spring silently drops an event if the publisher runs without an active transaction. Comment notifications must stay tied to a committed write, so they keep the default behavior. Deadline reminders, however, may be triggered from a scheduler or maintenance path without a write transaction, so `fallbackExecution = true` ensures they still run immediately when no transaction is active. See [domain events and transaction phases](/en/posts/ddd-domain-events-and-async-processing/) for a deeper look at both completion paths.

## Carrying the trace into worker logs

`LoggingFilter` extends `OncePerRequestFilter` so each HTTP dispatch receives a single `TRACE_ID` alongside the incoming `requestId`, request URI, HTTP method, and optional query string. It also echoes `TRACE_ID` back in the response header for client-side debugging and clears SLF4J MDC inside a `finally` block before returning the servlet thread to the pool. Without a matching trace on the async side, though, every notification failure shows up in logs as an orphan entry with no link to the HTTP request that triggered it.

```kotlin
// config/LoggingFilter.kt
class LoggingFilter : OncePerRequestFilter() {
    override fun doFilterInternal(
        request: HttpServletRequest,
        response: HttpServletResponse,
        filterChain: FilterChain,
    ) {
        val traceId = UUID.randomUUID().toString()
        val requestId = request.getHeader(REQUEST_ID) ?: "unknown"
        val query: String? = request.queryString?.takeIf { it.isNotEmpty() }

        try {
            MDC.put(TRACE_ID, traceId)
            MDC.put(REQUEST_ID, requestId)
            MDC.put("uri", request.requestURI)
            MDC.put("method", request.method)
            if (query != null) {
                MDC.put("query", query)
            }
            response.setHeader(TRACE_ID, traceId)
            filterChain.doFilter(request, response)
        } finally {
            MDC.clear()
        }
    }

    companion object {
        const val TRACE_ID = "TRACE_ID"
        const val REQUEST_ID = "requestId"
    }
}
```

SLF4J MDC stores its map in a `ThreadLocal`. Once `@Async` hands the listener off to a pooled worker thread, that thread does not automatically inherit the HTTP thread's MDC entries. `MdcTaskDecorator` solves this by splitting capture and restoration across two threads: `decorate(runnable)` executes on the **submitting thread**, where it copies the map via `MDC.getCopyOfContextMap()`, while the returned `Runnable` executes on the **worker thread**, where it installs the snapshot and clears it in a `finally` block. Skipping `MDC.clear()` on a pooled worker leaks one user's `TRACE_ID` into unrelated background tasks that reuse the same thread later.

```kotlin
// config/AsyncConfig.kt
@Configuration
@EnableAsync
class AsyncConfig : AsyncConfigurer {
    @Bean(name = ["taskExecutor"])
    override fun getAsyncExecutor(): Executor {
        return ThreadPoolTaskExecutor().apply {
            corePoolSize = 4
            maxPoolSize = 16
            queueCapacity = 100
            setThreadNamePrefix("async-")
            setTaskDecorator(MdcTaskDecorator())
            setWaitForTasksToCompleteOnShutdown(true)
            setAwaitTerminationSeconds(30)
            initialize()
        }
    }

    override fun getAsyncUncaughtExceptionHandler(): AsyncUncaughtExceptionHandler {
        return AsyncUncaughtExceptionHandler { ex, method, params ->
            logger.error(ex) {
                "Uncaught async error in ${method.declaringClass.simpleName}.${method.name}(${params.joinToString()})"
            }
        }
    }

    class MdcTaskDecorator : TaskDecorator {
        override fun decorate(runnable: Runnable): Runnable {
            val contextMap = MDC.getCopyOfContextMap()
            return Runnable {
                try {
                    if (contextMap != null) {
                        MDC.setContextMap(contextMap)
                    } else {
                        MDC.clear()
                    }
                    runnable.run()
                } finally {
                    MDC.clear()
                }
            }
        }
    }

    companion object {
        private val logger = KotlinLogging.logger {}
    }
}
```

Exceptions thrown inside a `Unit`-returning `@Async` method never propagate back to the HTTP caller, because the caller has already moved on. Without a custom `AsyncUncaughtExceptionHandler`, those failures vanish or only surface in generic executor logs without domain context. My handler logs the declaring class, method name, and arguments alongside the stack trace. Before logging `params.joinToString()` in production, check whether any async method accepts tokens, passwords, or personal data so secrets do not end up in log aggregators.

I also enabled `setWaitForTasksToCompleteOnShutdown(true)` with a 30-second `awaitTerminationSeconds` window. During a normal rolling deployment, Spring stops accepting new tasks and gives queued notifications up to 30 seconds to finish before shutting down the pool. Hard crashes (`SIGKILL` or OOM kills) still lose in-memory tasks, which is an inherent trade-off of JVM-local queues.

## Scheduling the ninth-day reminder

Articles in this project remain editable for ten days, so an hourly scheduler warns authors on day nine. I separated the cron trigger (`ArticleDeleteNotificationScheduler`) from the query and event-publishing logic (`ArticleCommandService`). Keeping the scheduler thin makes the cron schedule easy to audit and lets unit tests invoke `sendArticleUpdateNotification()` directly with custom time bounds.

```kotlin
// article/application/scheduler/ArticleDeleteNotificationScheduler.kt
@Component
class ArticleDeleteNotificationScheduler(
    private val articleCommandService: ArticleCommandService,
) {
    @Scheduled(cron = "0 0 * * * *", zone = "Asia/Seoul")
    fun sendArticleUpdateNotification() {
        logger.info { "Starting the article editing reminder job" }
        articleCommandService.sendArticleUpdateNotification()
        logger.info { "Finished the article editing reminder job" }
    }

    companion object {
        private val logger: KLogger = KotlinLogging.logger {}
    }
}
```

```kotlin
// article/application/ArticleCommandService.kt (excerpt)
@Transactional(readOnly = true)
fun sendArticleUpdateNotification(
    start: Instant = Instant.now(clock).minusSeconds(9 * 24 * 60 * 60 + 1 * 60 * 60),
    end: Instant = Instant.now(clock).minusSeconds(9 * 24 * 60 * 60),
) {
    val articles: List<Article> = articleRepository.findByCreatedAtBetween(start, end)
    logger.debug { "Articles eligible for a day-nine reminder: ${articles.size}" }
    articles.forEach { article ->
        eventPublisher.publishEvent(
            ArticleEditDeadlineApproachingEvent(
                articleId = article.id,
                articleTitle = article.title,
                authorId = article.authorId,
            ),
        )
    }
}
```

The cron expression pins `zone = "Asia/Seoul"` because container images normally default to UTC. Without an explicit zone, time-of-day jobs shift silently between local development and production. Injecting `Clock` lets tests supply a fixed `Instant` and verify exact window boundaries (`9 days + 1 hour` ago through `9 days` ago) without sleeping or relying on the system clock.

In a multi-instance deployment, every replica runs the same `@Scheduled` method at the top of the hour. Without coordination, each author receives one reminder per replica. Adding a distributed scheduler lock such as ShedLock—or storing a deduplication key per `(articleId, reminderType)`—prevents duplicate sends. Deduplication also protects a single replica if a restart or delayed tick causes two windows to overlap.

## Choosing a delivery guarantee

Spring's in-process event bus removes coupling without adding a message broker, but it keeps pending work strictly inside JVM memory. That trade-off is worth stating up front before reusing the pattern for other domains.

| Aspect | Spring Event with `@Async` | Transactional Outbox and broker |
| :--- | :--- | :--- |
| Infrastructure | In-process dispatch and an executor | Database table, relay, and broker |
| Delivery guarantee | At-most-once (pending work disappears on JVM crash) | At-least-once (recorded atomically with the DB transaction) |
| Typical use | Best-effort notifications, logs, and counters | Payment, settlement, and order state synchronization |

I keep the in-memory path for secondary notifications where an occasional miss during a crash is acceptable. Do not use this pattern for billing, inventory updates, or state transitions that must never be dropped. When post-crash durability is required, record the event in the same database transaction with a [transactional Outbox](/en/posts/transactional-outbox-pattern/) and let a relay publish it to a durable broker.

> Operational caveats to watch before shipping:
> 1. **Self-invocation bypasses `@Async`**: Calling an `@Async` method from another method in the same bean skips the Spring AOP proxy and runs synchronously on the caller's thread.
> 2. **Executor queue saturation**: Once all 16 worker threads are busy and the 100-item queue fills up, the default `AbortPolicy` throws `TaskRejectedException`. Decide whether to drop non-critical alerts, apply `CallerRunsPolicy`, or emit a rejection metric under load.
> 3. **Duplicate scheduled runs**: Horizontal scaling executes `@Scheduled` on every replica unless guarded by a distributed lock or idempotent deduplication.
{: .prompt-warning }

Before rolling this setup out, verify four behaviors:

- [ ] Roll back a comment write and confirm the `AFTER_COMMIT` listener does not persist or send a notification.
- [ ] Verify that request logs and `async-` worker logs share the same `TRACE_ID`, then run an untraced task on a reused worker to confirm no stale MDC leaks.
- [ ] Force an exception in a `Unit`-returning `@Async` listener and inspect the `AsyncUncaughtExceptionHandler` error log.
- [ ] Run the reminder path across two instances and confirm your distributed lock or deduplication policy prevents duplicate reminders.

{% linkpreview "https://docs.spring.io/spring-framework/reference/data-access/transaction/event.html" %}
{% linkpreview "https://docs.spring.io/spring-framework/reference/integration/scheduling.html" %}
