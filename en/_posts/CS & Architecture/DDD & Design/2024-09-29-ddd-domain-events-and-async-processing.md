---
title: "Publishing domain events and handling them in Spring"
description: "Use Kotlin and Spring to publish domain events, run handlers at the right transaction phase, and choose between async listeners, brokers, and an Outbox."
date: 2024-09-29 12:00:00 +0900
tags: [ddd, architecture, spring-boot, async, transaction]
alt_url: /posts/ddd-domain-events-and-async-processing/
mermaid: true
image:
  path: /assets/images/2024-09-01/ddd-book.png
  alt: Cover of Getting Started with Domain-Driven Development by Choi Beom-gyun
---

> Canceling an order can trigger refunds, notifications, and changes in other bounded contexts. While revisiting Chapter 10 of Choi Beom-gyun's *Getting Started with Domain-Driven Development*, I used this example to compare Spring's synchronous listeners, post-commit async handlers, and a transactional Outbox.

> The examples use **Kotlin 1.9, Java 21, Spring Boot 3.x, and Spring Data JPA with Hibernate 6**.
{: .prompt-info }

## Why an order cancellation becomes tightly coupled

Suppose `CancelOrderService` calls `Order.cancel()` and then directly invokes a remote `RefundService.refund()` and a notification sender inside the same method. Three problems surface immediately:

1. **Ambiguous rollback semantics**: If the refund API times out, the service cannot tell whether the payment provider already accepted the refund or dropped the request. Rolling back the local database transaction cannot undo a remote side effect that already succeeded.
2. **Held database connections and row locks**: While the request thread waits seconds for external HTTP calls, the open transaction holds onto its HikariCP connection and InnoDB row locks, dragging down throughput across unrelated requests.
3. **Growing domain pollution**: Every new downstream reaction—reversing loyalty points, updating analytics, or notifying sellers—forces another dependency and method call into `CancelOrderService`.

A **domain event** breaks that coupling by recording a meaningful fact that already happened in the model. The order simply publishes `OrderCanceledEvent`, and refund, loyalty, or notification handlers subscribe independently. Removing the direct calls cleans up `CancelOrderService`, while the dispatch mode and transaction phase determine whether a slow handler can still block the order transaction.

## Publishing an event from the order aggregate

The aggregate creates the event, `ApplicationEventPublisher` dispatches it, and handlers subscribe to the payload type. The event carries an order number and a timestamp. An identifier lets an async consumer load the data it needs in its own transaction. Passing a managed JPA entity across the boundary can expose lazy associations after the persistence context closes or introduce cycles during serialization.

```kotlin
// com/example/shop/common/event/Events.kt
package com.example.shop.common.event

import org.springframework.context.ApplicationEventPublisher

interface Event {
    val timestamp: Long
}

object Events {
    private var publisher: ApplicationEventPublisher? = null

    fun setPublisher(publisher: ApplicationEventPublisher) {
        this.publisher = publisher
    }

    fun raise(event: Any) {
        publisher?.publishEvent(event)
    }

    fun reset() {
        publisher = null
    }
}
```

```kotlin
// com/example/shop/common/event/EventsConfiguration.kt
package com.example.shop.common.event

import org.springframework.beans.factory.InitializingBean
import org.springframework.context.ApplicationContext
import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Configuration

@Configuration
class EventsConfiguration(
    private val applicationContext: ApplicationContext,
) {
    @Bean
    fun eventsInitializer(): InitializingBean = InitializingBean {
        Events.setPublisher(applicationContext)
    }
}
```

```kotlin
// com/example/shop/order/domain/OrderCanceledEvent.kt
package com.example.shop.order.domain

import com.example.shop.common.event.Event

data class OrderCanceledEvent(
    val orderNumber: String,
    override val timestamp: Long = System.currentTimeMillis(),
) : Event
```

```kotlin
// com/example/shop/order/domain/Order.kt (excerpt)
package com.example.shop.order.domain

import com.example.shop.common.event.Events
import com.example.shop.common.model.Money
import jakarta.persistence.EmbeddedId
import jakarta.persistence.Entity
import jakarta.persistence.EnumType
import jakarta.persistence.Enumerated
import jakarta.persistence.Table

@Entity
@Table(name = "purchase_order")
class Order(
    @EmbeddedId
    val number: OrderNo,

    @Enumerated(EnumType.STRING)
    var state: OrderState,

    var totalAmounts: Money,
) {
    fun cancel() {
        verifyNotYetShipped()
        this.state = OrderState.CANCELED
        Events.raise(OrderCanceledEvent(number.number))
    }

    private fun verifyNotYetShipped() {
        check(state == OrderState.PAYMENT_WAITING || state == OrderState.PREPARING) {
            "Cannot cancel an order in state $state."
        }
    }
}
```

The `Events` holder keeps bean injection out of the entity. It brings global state, so tests that install a publisher should call `Events.reset()` in teardown. The nullable publisher lets a standalone domain test call `cancel()` without a Spring context. A test that expects publication must install a publisher first.

Spring Data also supports repository-triggered publication through `@DomainEvents` and `AbstractAggregateRoot`. If you use that approach, make sure the application calls a repository method that publishes the aggregate's events. JPA dirty checking alone does not trigger that repository callback.

## What Spring does at publication and commit

With the default `SimpleApplicationEventMulticaster`, a regular `@EventListener` runs inline on the publishing thread. If the publisher is inside a database transaction, the listener runs within that transaction's scope. A slow refund call delays `publishEvent()`, and an uncaught listener exception reaches the caller. The usual Spring rollback rules still determine whether the order transaction rolls back.

For thread-bound transactions, `TransactionalApplicationListenerMethodAdapter` registers a synchronization through `TransactionSynchronizationManager` when it receives the event. Spring invokes `BEFORE_COMMIT` while the transaction can still persist changes. It invokes `AFTER_COMMIT` only after a successful commit. A transaction-bound listener skips events published without an active transaction unless you opt in to `fallbackExecution`.

> A synchronous `AFTER_COMMIT` listener can still see resources from the completed transaction. If it needs to save refund history, call a separate Spring-managed method with `@Transactional(propagation = Propagation.REQUIRES_NEW)` so that write has its own commit. An `@Async` worker runs on another thread and does not inherit the publisher's transaction.
{: .prompt-warning }

## Three ways to run work asynchronously

| Strategy | Implementation effort | Where events can be lost | Replay and ordering | Fit |
| :--- | :--- | :--- | :--- | :--- |
| `AFTER_COMMIT` with `@Async` | Low | The process can exit before the queued task runs | Requires a separate mechanism | Best-effort notifications, cache invalidation, or logs |
| Direct publish to Kafka or RabbitMQ | Moderate | The database can commit before the broker accepts the message | Depends on broker retention, acknowledgments, and consumer setup | Fan-out across services when the database-to-broker handoff is addressed |
| Event store with a relay or polling API | Higher | A pending event survives process restarts once the database commits | Stored entries support replay. Ordering comes from the relay and consumer design. | Payments, refunds, and settlement |

For best-effort work, I’d register a dedicated `eventExecutor` bean, enable async handling with `@EnableAsync`, and attach the listener to `AFTER_COMMIT`. The handler below illustrates the timing with the same refund call. A refund that must eventually run needs the durable path in the next section.

```kotlin
// com/example/shop/order/infra/OrderCanceledEventHandler.kt
package com.example.shop.order.infra

import com.example.shop.order.domain.OrderCanceledEvent
import com.example.shop.order.domain.OrderNo
import com.example.shop.order.domain.RefundService
import org.springframework.scheduling.annotation.Async
import org.springframework.stereotype.Component
import org.springframework.transaction.event.TransactionPhase
import org.springframework.transaction.event.TransactionalEventListener

@Component
class OrderCanceledEventHandler(
    private val refundService: RefundService,
) {
    @Async("eventExecutor")
    @TransactionalEventListener(phase = TransactionPhase.AFTER_COMMIT)
    fun handle(event: OrderCanceledEvent) {
        refundService.refund(OrderNo(event.orderNumber))
    }
}
```

An async pool isolates the request thread from slow handlers, but it can fill under load. Bound the `ThreadPoolTaskExecutor` core/max pool size and queue explicitly—avoiding Spring's unbounded `SimpleAsyncTaskExecutor` fallback—and decide how to handle rejected tasks. Because a `Unit`-returning `@Async` handler cannot propagate exceptions back to the caller, configure an `AsyncUncaughtExceptionHandler` for visibility.

**When not to introduce a Transactional Outbox**: Do not add an `event_entry` table, polling relay, and offset tracking for best-effort side effects such as push notifications, cache invalidation, or non-critical metrics where rare loss during a JVM crash is acceptable or easily recomputed. Use `AFTER_COMMIT` with a bounded `@Async` executor for lightweight reactions, and reserve the Outbox pattern for financial or compliance-critical flows like payments, refunds, and settlement where dropping an event causes real inconsistency.

## Keeping the refund event in the same commit

The transactional Outbox moves the handoff into the database. A `BEFORE_COMMIT` listener writes an `event_entry` row in the same transaction and database as the `purchase_order` update, serializing the event to JSON with `ObjectMapper` alongside its fully qualified class name (`event::class.java.name`) and timestamp. Storing a uniform envelope lets one `event_entry` table and polling `EventForwarder` handle multiple domain event types without altering the table schema for each new event. If that write fails, the cancellation rolls back with it. If the commit succeeds, `EventForwarder` polls pending rows on a `@Scheduled` interval and either publishes them to a broker or exposes them through a polling API.

```mermaid
flowchart TD
    S["Begin order transaction"] --> O["Cancel order"]
    O --> E["Store event before commit"]
    E --> DB["Commit both writes"]
    DB -.-> F["Poll pending events"]
    F --> MQ["Deliver to refund consumer"]
```

```kotlin
// com/example/shop/common/event/EventStoreHandler.kt
package com.example.shop.common.event

import com.fasterxml.jackson.databind.ObjectMapper
import org.springframework.stereotype.Component
import org.springframework.transaction.event.TransactionPhase
import org.springframework.transaction.event.TransactionalEventListener

@Component
class EventStoreHandler(
    private val eventEntryRepository: EventEntryRepository,
    private val objectMapper: ObjectMapper,
) {
    @TransactionalEventListener(phase = TransactionPhase.BEFORE_COMMIT)
    fun store(event: Event) {
        val entry = EventEntry(
            type = event::class.java.name,
            contentType = "application/json",
            payload = objectMapper.writeValueAsString(event),
            timestamp = event.timestamp,
        )
        eventEntryRepository.save(entry)
    }
}
```

The relay can still crash after the broker accepts a message and before it advances its offset. Plan for at-least-once delivery. Reuse the same event ID on retries and enforce uniqueness on the consumer's processed-event record. If a remote refund API supports idempotency keys, pass that same stable ID so a crash between sending the refund and recording it locally cannot cause a second refund. My [Transactional Outbox write-up](/en/posts/transactional-outbox-pattern/) shows the polling relay and duplicate-handling details for an HTTP integration.

## Checks before enabling refunds

- [ ] **Commit**: Call the cancellation service through its Spring proxy and confirm in a separate transaction that both the canceled order and its Outbox `event_entry` row committed together.
- [ ] **Rollback**: Force an unchecked exception after `Order.cancel()` and verify that the Outbox row rolls back and the `AFTER_COMMIT` handler never fires (preventing phantom refunds).
- [ ] **Retry and idempotency**: Interrupt the relay after broker delivery and before offset update, replay the same event, and verify unique constraints or idempotency keys prevent duplicate refunds.
- [ ] **Pool saturation and errors**: Fill the bounded `eventExecutor` queue in a test and confirm rejected tasks and `Unit`-returning listener exceptions surface through your `AsyncUncaughtExceptionHandler` or DLQ.

### References

Chapter 10 of the original Korean book covers events. [Hanbit Media's book listing](https://www.hanbit.co.kr/books/%EB%8F%84%EB%A9%94%EC%9D%B8-%EC%A3%BC%EB%8F%84-%EA%B0%9C%EB%B0%9C-%EC%8B%9C%EC%9E%91%ED%95%98%EA%B8%B0?code=E4309942517)

{% linkpreview "https://docs.spring.io/spring-framework/reference/data-access/transaction/event.html" %}

{% linkpreview "https://docs.spring.io/spring-boot/3.5/reference/features/task-execution-and-scheduling.html" %}
