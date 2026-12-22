---
title: "Spring Event와 MdcTaskDecorator로 구현하는 비동기 도메인 알림 처리"
description: "Spring Boot와 Kotlin 환경에서 ApplicationEventPublisher, TransactionalEventListener, Async, MdcTaskDecorator를 조합해 도메인 결합도를 낮추고 비동기 스레드에 MDC를 전파하는 방법을 정리합니다."
date: 2024-08-06 12:00:00 +0900
tags: [spring-boot, kotlin, async, logging]
alt_url: /en/posts/wanted-be-challenge-async-event-mdc/
mermaid: true
image:
  path: /assets/images/2024-08-01/wanted-challenge-banner.jpg
  alt: "Spring Event 비동기 알림 처리와 MDC 전파"
---

> 게시글·댓글 도메인에서 알림 도메인 직접 의존을 끊고, Spring Event와 `@Async`로 비동기 알림을 안전하게 처리하는 설계를 정리합니다. 비동기 스레드 전환 시 유실되는 MDC(`TRACE_ID`)를 `MdcTaskDecorator`로 전파하고 예외를 기록하는 방법까지 다룹니다.

> 본 문서는 Spring Boot 3.5 / Kotlin 1.9 / Java 21 환경을 기준으로 작성되었습니다.
{: .prompt-info }

## 도메인 결합을 끊는 이벤트 발행 설계

댓글 작성이나 9일차 수정 마감 시점에 `CommentCommandService`가 `NotificationCommandService`를 직접 호출하면 두 가지 구조적 문제가 생깁니다. 첫째, `article` 도메인이 `notification` 도메인에 컴파일 타임으로 강하게 결합되어 알림 로직이 바뀔 때마다 댓글 서비스와 테스트까지 함께 흔들립니다. 둘째, 알림 DB 저장이나 SSE 전송에서 발생하는 지연과 예외가 댓글 작성 트랜잭션에 그대로 전파됩니다. 사용자가 댓글을 등록했는데 알림 전송 실패 때문에 댓글까지 롤백되는 상황은 부자연스럽습니다.

이 결합을 끊기 위해 `ApplicationEventPublisher`로 도메인 이벤트를 발행하고 `notification` 모듈의 리스너가 이를 구독하도록 의존 방향을 역전했습니다. `article` 패키지는 알림의 존재를 알지 못한 채 사실(Fact)만 발행하고, 후속 알림 정책은 `notification` 패키지가 독립적으로 소유합니다.

이벤트 페이로드에는 JPA 엔티티 대신 필요한 필드만 복사한 불변 스냅샷 `data class`를 전달했습니다. 엔티티를 그대로 넘기면 비동기 스레드에서 이미 닫힌 영속성 컨텍스트의 지연 로딩 프록시에 접근해 `LazyInitializationException`이 터지거나, 다른 스레드에서 의도치 않은 상태 변경이 발생할 위험이 있기 때문입니다.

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

`CommentCommandService`는 댓글을 저장한 뒤 게시글 작성자와 댓글 작성자가 다를 때만(`article.authorId != user.id`) `CommentCreateEvent`를 발행합니다. 본인 게시글에 스스로 남긴 댓글까지 알림으로 보내는 노이즈를 발행 시점에서 차단하고, 알림 리스너는 전달받은 이벤트를 필터링 없이 전송하는 데 집중하도록 책임을 나누었습니다.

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

## TransactionalEventListener와 Async 조합의 동작 원리

일반 `@EventListener`는 `publishEvent()`를 호출하는 즉시 동기 실행됩니다. 이 방식에서는 댓글 저장 후 같은 트랜잭션의 후속 로직이 예외를 던져 롤백되더라도, 이미 발송된 알림은 되돌릴 수 없는 유령 알림(Ghost Notification)이 됩니다. 반대로 알림 저장이 느려지면 HTTP 응답 시간도 함께 늘어납니다. 이를 막기 위해 리스너에 `@TransactionalEventListener(phase = AFTER_COMMIT)`, `@Async("taskExecutor")`, `@Transactional(propagation = REQUIRES_NEW)` 세 가지 어노테이션을 조합했습니다.

```mermaid
flowchart TD
  A["HTTP 요청 / LoggingFilter\n(MDC에 TRACE_ID 설정)"] --> B["CommentCommandService\n(댓글 저장 및 이벤트 발행)"]
  B -->|"트랜잭션 커밋 완료"| C["AFTER_COMMIT 콜백\n(TransactionSynchronization)"]
  C -->|"MdcTaskDecorator\n(MDC 복사 및 복원)"| D["taskExecutor 워커 스레드\n(@Async / REQUIRES_NEW)"]
  D --> E["NotificationCommandService\n(알림 저장 및 SSE 전송)"]
```

내부 실행 순서는 세 단계로 나뉩니다.

1. **`@TransactionalEventListener(phase = AFTER_COMMIT)`**: `ApplicationListenerMethodTransactionalAdapter`가 `TransactionSynchronizationManager`에 `afterCommit()` 콜백을 등록합니다. 원본 트랜잭션이 커밋에 성공한 뒤에만 리스너를 기동하므로 롤백 시 알림이 발송되지 않습니다.
2. **`@Async("taskExecutor")`**: `AsyncExecutionInterceptor`가 작업을 `taskExecutor` 스레드 풀로 위임해 HTTP 요청 스레드가 알림 I/O를 기다리지 않고 즉시 응답을 반환하도록 합니다.
3. **`@Transactional(propagation = REQUIRES_NEW)`**: `AFTER_COMMIT` 시점에는 이미 이전 트랜잭션의 커밋이 끝난 상태입니다. 기본 전파 속성(`REQUIRED`)을 쓰면 닫힌 트랜잭션에 참여해 DB 쓰기가 커밋되지 않는 문제가 생기므로, `REQUIRES_NEW`로 독립된 새 트랜잭션을 열어 알림을 안전하게 영속화합니다.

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
                title = "새 댓글 알림",
                content = "'${event.articleTitle}' 게시글에 ${event.commentAuthorName}님이 댓글을 남겼습니다.",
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
                title = "게시글 수정 마감 알림",
                content = "게시글 '${event.articleTitle}'은(는) 내일까지 수정 가능합니다.",
                receiver = event.authorId,
                sender = "system",
            ),
            sender = "system",
        )
    }
}
```

마감 알림 리스너에만 `fallbackExecution = true`를 추가했습니다. 기본값(`false`)에서는 활성 트랜잭션이 없는 호출자가 이벤트를 발행하면 리스너가 조용히 무시됩니다. 댓글 알림은 반드시 커밋된 쓰기 트랜잭션 뒤에만 실행되어야 하므로 기본값을 유지했고, 스케줄러 기반 마감 알림은 트랜잭션 경계 밖에서 발행되더라도 누락되지 않도록 `fallbackExecution = true`를 명시했습니다. 트랜잭션 단계별 이벤트 처리 패턴은 [DDD 도메인 이벤트와 비동기 처리](/posts/ddd-domain-events-and-async-processing/) 글에서도 자세히 정리했습니다.

## 비동기 스레드 MDC 전파와 예외 처리

`LoggingFilter`는 매 HTTP 요청마다 `TRACE_ID`와 `requestId`를 SLF4J `MDC`에 기록하고 `finally`에서 `MDC.clear()`로 정리합니다.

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

하지만 `MDC`는 `ThreadLocal` 기반이라 `@Async` 워커 스레드로 실행이 넘어가면 `TRACE_ID`가 증발합니다. `AsyncConfig`에서 `MdcTaskDecorator`와 `AsyncUncaughtExceptionHandler`를 함께 등록해 추적성과 예외 관측성을 확보했습니다.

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

`MdcTaskDecorator`의 핵심은 실행 시점의 분리입니다. `decorate(runnable)` 메서드는 작업을 제출하는 **부모(HTTP) 스레드**에서 호출되므로 이 시점에 `MDC.getCopyOfContextMap()`으로 컨텍스트 스냅샷을 복사합니다. 반면 반환된 `Runnable`은 **워커 스레드**에서 실행되므로 작업 시작 전 `MDC.setContextMap()`으로 컨텍스트를 복원하고, 작업이 끝나면 `finally { MDC.clear() }`로 반드시 비웁니다. 스레드 풀은 워커 스레드를 재사용하기 때문에 `clear()`가 빠지면 이전 요청의 `TRACE_ID`가 다음 작업 로그에 그대로 남는 오염이 발생합니다.

예외 관측성도 함께 챙겨야 합니다. 반환 타입이 `Unit`인 `@Async` 메서드는 호출자에게 예외를 던질 경로가 없으므로, 별도 핸들러가 없으면 실패가 조용히 묻힙니다. `AsyncUncaughtExceptionHandler`를 등록해 실패한 클래스·메서드·파라미터를 에러 로그에 남기도록 구성했습니다. 다만 파라미터에 비밀번호나 개인정보가 포함될 수 있는 메서드는 `params.joinToString()`을 그대로 찍기 전에 민감 필드 마스킹 여부를 점검해야 합니다. 종료 시에는 `setWaitForTasksToCompleteOnShutdown(true)`와 `setAwaitTerminationSeconds(30)`을 설정해 배포나 재시작 중 큐에 남은 작업이 최대 30초까지 마무리되도록 했습니다.

## 스케줄러 기반 9일차 마감 알림과 타임존 설정

작성 9일차 게시글의 수정 마감 알림은 매시 정각 동작하는 스케줄러와 `ArticleCommandService`의 조회·발행 로직으로 분리했습니다.

```kotlin
// article/application/scheduler/ArticleDeleteNotificationScheduler.kt
@Component
class ArticleDeleteNotificationScheduler(
    private val articleCommandService: ArticleCommandService,
) {
    @Scheduled(cron = "0 0 * * * *", zone = "Asia/Seoul")
    fun sendArticleUpdateNotification() {
        logger.info { "게시글 수정가능 알림 전송 스케줄러 시작" }
        articleCommandService.sendArticleUpdateNotification()
        logger.info { "게시글 수정가능 알림 전송 스케줄러 종료" }
    }

    companion object {
        private val logger: KLogger = KotlinLogging.logger {}
    }
}
```

```kotlin
// article/application/ArticleCommandService.kt (발췌)
@Transactional(readOnly = true)
fun sendArticleUpdateNotification(
    start: Instant = Instant.now(clock).minusSeconds(9 * 24 * 60 * 60 + 1 * 60 * 60),
    end: Instant = Instant.now(clock).minusSeconds(9 * 24 * 60 * 60),
) {
    val articles: List<Article> = articleRepository.findByCreatedAtBetween(start, end)
    logger.debug { "9일차 수정 마감 알림 대상 게시글 수: ${articles.size}" }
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

컨테이너 기본 타임존은 대개 UTC이므로 `@Scheduled`에 `zone = "Asia/Seoul"`을 명시해 한국 시각 기준으로 실행되도록 고정했습니다. `Clock` 빈을 주입받으면 테스트에서 고정 시계로 경계 조건을 검증하기도 수월합니다.

## 인메모리 이벤트의 한계와 운영 시 주의사항

Spring 이벤트는 별도 브로커 없이 결합을 풀어주지만, JVM 메모리 기반이라는 명확한 한계가 있습니다.

| 구분 | Spring Event + `@Async` | Transactional Outbox + 브로커 |
| :--- | :--- | :--- |
| 인프라 복잡도 | 낮음 (별도 브로커 불필요) | 높음 (Outbox 테이블, 릴레이, 브로커) |
| 전달 보장 | 최대 1회 (JVM 장애 시 유실 가능) | 최소 1회 (DB 트랜잭션과 원자적 기록) |
| 적합한 용도 | 부가 알림, 로그·통계 집계 | 결제, 정산, 주문 상태 동기화 |

일시적 유실이 허용되는 알림에는 인메모리 이벤트가 실용적이지만, 결제·정산·재고 차감처럼 유실이 치명적인 도메인에는 적합하지 않습니다. 프로세스 비정상 종료나 OOM이 발생하면 큐에 대기 중이던 이벤트가 복구되지 않기 때문입니다. 강한 전달 보장이 필요하다면 DB에 이벤트를 비즈니스 데이터와 같은 트랜잭션으로 저장해 릴레이로 발행하는 [Transactional Outbox 패턴](/posts/transactional-outbox-pattern/)으로 확장해야 합니다.

> 운영 환경 주의사항
> 1. **프록시 자기 호출**: 같은 클래스 내부에서 `@Async` 메서드를 호출하면 Spring AOP 프록시를 거치지 않아 호출 스레드에서 동기 실행됩니다.
> 2. **큐 포화**: `queueCapacity = 100`과 `maxPoolSize = 16`이 모두 차면 기본 `AbortPolicy`에 의해 `TaskRejectedException`이 발생합니다. 트래픽 패턴에 맞춰 `CallerRunsPolicy` 적용이나 알림 드롭·메트릭 기록 정책을 정해 두어야 합니다.
> 3. **멀티 인스턴스 중복 발행**: 수평 확장 시 모든 인스턴스에서 `@Scheduled`가 동시 실행되므로 ShedLock 같은 분산 락이나 알림 중복 방지 키가 필요합니다.
{: .prompt-warning }

적용 전 점검할 체크리스트는 다음과 같습니다.

- [ ] 댓글 저장 트랜잭션을 강제로 롤백했을 때 `AFTER_COMMIT` 리스너가 실행되지 않는지 확인
- [ ] 요청 스레드와 `async-` 워커 스레드 로그의 `TRACE_ID` 일치 여부 및 재사용 스레드 MDC 비움 확인
- [ ] `Unit` 반환 `@Async` 리스너에서 예외를 발생시켜 `AsyncUncaughtExceptionHandler` 로그 출력 확인
- [ ] 다중 인스턴스 배포 환경에서 스케줄러 중복 실행 방지(분산 락 또는 중복 제거 키) 전략 점검

{% linkpreview "https://docs.spring.io/spring-framework/reference/data-access/transaction/event.html" %}
{% linkpreview "https://docs.spring.io/spring-framework/reference/integration/scheduling.html" %}
