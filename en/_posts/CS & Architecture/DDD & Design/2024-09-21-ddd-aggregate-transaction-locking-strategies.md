---
title: "Choosing JPA locking strategies for DDD aggregates"
description: "Compare pessimistic locks, optimistic versions, and expiring edit leases in Kotlin, then test order updates for deadlocks and stale writes."
date: 2024-09-21 12:00:00 +0900
tags: [ddd, jpa, kotlin, transaction, concurrency]
alt_url: /posts/ddd-aggregate-transaction-locking-strategies/
mermaid: true
image:
  path: /assets/images/2024-09-01/ddd-book.png
  alt: Cover of Getting Started with Domain-Driven Development by Choi Beom-gyun
---

> A shipping change can pass every domain check and still commit after the order has started shipping. In these notes on Chapter 8 of *Getting Started with Domain-Driven Development*, I use that race to compare JPA locking modes and a lease that spans multiple HTTP requests.

> The examples use **Kotlin 1.9, Java 21, Spring Boot 3.x, and Spring Data JPA with Hibernate 6**.
{: .prompt-info }

## Reproduce a stale shipping decision

Aggregate invariants that pass every unit test can still break under concurrent requests. A classic race happens when an operator marks an order as shipped at the exact moment the customer updates the shipping address:

1. Thread A (start shipping) and Thread B (change shipping address) both read `Order(state = PREPARING)`.
2. Thread A transitions the order to `SHIPPED` and commits.
3. Thread B still holds its in-memory copy in `PREPARING`, passes `verifyNotYetShipped()`, overwrites the shipping address, and commits.

Plain `SELECT` statements under MySQL InnoDB `REPEATABLE READ` (MVCC snapshot reads) or PostgreSQL `READ COMMITTED` do not take row locks. The [aggregate invariant](/en/posts/ddd-aggregate-root-and-id-reference/) still guards single-threaded logic, but without a concurrency control strategy it cannot reject a decision made against stale state. Choosing the right lock starts by separating single-transaction updates from multi-request editing sessions and estimating how often conflicts actually happen.

```mermaid
flowchart TD
    Start["Concurrent aggregate edits"]
    Span{"One transaction<br/>for read and write?"}
    Freq{"Frequent conflicts?"}
    Pess["Pessimistic write lock"]
    Opt["Optimistic version check"]
    Off["Offline edit lease"]

    Start --> Span
    Span -->|"Yes"| Freq
    Span -->|"No, user editing"| Off
    Freq -->|"High"| Pess
    Freq -->|"Low"| Opt
```

## Serialize conflicting changes with a write lock

**Pessimistic locking** acquires an exclusive database row lock as soon as the aggregate is loaded, forcing competing transactions to wait until the holder commits or rolls back. In Spring Data JPA, annotate the query method with `@Lock(LockModeType.PESSIMISTIC_WRITE)`. With a compatible SQL dialect, Hibernate 6 emits `SELECT ... FROM purchase_order WHERE order_number = ? FOR UPDATE`. Use `PESSIMISTIC_WRITE` rather than `PESSIMISTIC_READ` (`FOR SHARE`) whenever both concurrent callers intend to update the row: if two transactions first acquire a shared lock and then try to upgrade to an exclusive lock on commit, they immediately deadlock. With `PESSIMISTIC_WRITE`, once Thread A commits the transition to `SHIPPED`, Thread B unblocks, reads the committed `SHIPPED` state, and fails cleanly inside `verifyNotYetShipped()`.

```kotlin
// com/example/shop/order/domain/OrderRepository.kt
package com.example.shop.order.domain

import jakarta.persistence.LockModeType
import jakarta.persistence.QueryHint
import org.springframework.data.jpa.repository.Lock
import org.springframework.data.jpa.repository.Query
import org.springframework.data.jpa.repository.QueryHints
import org.springframework.data.repository.Repository
import org.springframework.data.repository.query.Param

interface OrderRepository : Repository<Order, OrderNo> {
    fun findById(id: OrderNo): Order?

    @Lock(LockModeType.PESSIMISTIC_WRITE)
    @QueryHints(
        QueryHint(name = "jakarta.persistence.lock.timeout", value = "2000")
    )
    @Query("select o from Order o where o.number = :id")
    fun findByIdForUpdate(@Param("id") id: OrderNo): Order?

    fun save(order: Order): Order
}
```

Preventing **deadlocks** is the primary operational concern with pessimistic locks. If two transactions lock two rows in opposite orders, they enter a circular wait. Whenever a transaction must lock multiple aggregates, enforce a deterministic acquisition order (such as ascending identifier order) and cap wait time with `jakarta.persistence.lock.timeout`. Because `FOR UPDATE WAIT N` support varies by DBMS dialect, verify both the generated SQL and database-level settings such as MySQL's `innodb_lock_wait_timeout` in integration tests. [Spring Data JPA locking](https://docs.spring.io/spring-data/jpa/reference/jpa/locking.html)

## Reject stale writes with an optimistic version

Acquiring database row locks on low-contention endpoints wastes connection time, and pessimistic locks cannot span two separate HTTP requests (load form, then submit edit). **Optimistic locking** solves both by adding a `@Version` column to the aggregate root. At flush time, Hibernate emits `UPDATE purchase_order SET ..., version = version + 1 WHERE order_number = ? AND version = ?`. If another transaction already incremented the version, the database reports zero affected rows, Hibernate raises `OptimisticLockException`, and Spring translates it to `ObjectOptimisticLockingFailureException`.

```kotlin
// com/example/shop/order/domain/Order.kt (excerpt)
package com.example.shop.order.domain

import jakarta.persistence.EmbeddedId
import jakarta.persistence.Entity
import jakarta.persistence.EnumType
import jakarta.persistence.Enumerated
import jakarta.persistence.Table
import jakarta.persistence.Version

@Entity
@Table(name = "purchase_order")
class Order(
    @EmbeddedId val number: OrderNo,
    @Enumerated(EnumType.STRING) var state: OrderState,
    @Version var version: Long = 0,
) {
    fun matchVersion(expectedVersion: Long): Boolean = this.version == expectedVersion

    fun changeShippingInfo(newShippingInfo: ShippingInfo) {
        verifyNotYetShipped()
        // Update the shipping address here
    }

    private fun verifyNotYetShipped() {
        check(state == OrderState.PAYMENT_WAITING || state == OrderState.PREPARING) {
            "Cannot change an order after shipment starts."
        }
    }
}
```

```kotlin
// com/example/shop/order/application/ChangeShippingService.kt
package com.example.shop.order.application

import com.example.shop.order.domain.OrderNo
import com.example.shop.order.domain.OrderRepository
import com.example.shop.order.domain.ShippingInfo
import org.springframework.stereotype.Service
import org.springframework.transaction.annotation.Transactional

data class ChangeShippingRequest(
    val orderNumber: String,
    val shippingInfo: ShippingInfo,
    val version: Long,
)

@Service
class ChangeShippingService(
    private val orderRepository: OrderRepository,
) {
    @Transactional
    fun changeShipping(request: ChangeShippingRequest) {
        val order = orderRepository.findById(OrderNo(request.orderNumber))
            ?: throw NoOrderException(request.orderNumber)
        if (!order.matchVersion(request.version)) {
            throw VersionConflictException("Another user has already updated the order.")
        }
        order.changeShippingInfo(request.shippingInfo)
    }
}
```

Passing `version` in `ChangeShippingRequest`—much like an HTTP `ETag` and `If-Match` precondition—catches edits based on an older page load before running domain logic, while the database `WHERE version = ?` predicate protects against a race that commits right after `matchVersion()`. Handle `ObjectOptimisticLockingFailureException` outside the `@Transactional` boundary (for example, in a controller advice or thin facade) because JPA only flushes the `UPDATE` at commit time; catching it there lets you map the conflict cleanly to an HTTP `409 Conflict` response carrying the latest order state.

One subtle trap occurs when an operation updates only a child table (such as `order_line`) without modifying any column on `purchase_order`. By default, Hibernate does not increment the root `@Version` when the root table itself is untouched, letting concurrent child edits slip past version checks. Loading the root with `LockModeType.OPTIMISTIC_FORCE_INCREMENT` forces Hibernate to bump the root `version` on commit, preserving aggregate-wide consistency. Always verify your collection mapping against actual SQL logs.

## Use an expiring lease for long edit sessions

If a back-office operator opens an order edit screen and takes several minutes to review changes, holding a database transaction open across HTTP requests would exhaust the connection pool. **Offline pessimistic locking** bridges that gap by storing a lease row in a dedicated `locks` table keyed by a composite primary key `(type, id)` along with an `expiration_time` column.

```kotlin
// com/example/shop/lock/LockManager.kt
package com.example.shop.lock

data class LockId(val value: String)

interface LockManager {
    fun tryLock(type: String, id: String): LockId
    fun checkLock(lockId: LockId)
    fun releaseLock(lockId: LockId)
    fun extendLockExpiration(lockId: LockId, incMillis: Long)
}
```

```kotlin
// com/example/shop/lock/SpringLockManager.kt
package com.example.shop.lock

import org.springframework.dao.DuplicateKeyException
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.stereotype.Component
import org.springframework.transaction.annotation.Propagation
import org.springframework.transaction.annotation.Transactional
import java.sql.Timestamp
import java.util.UUID

@Component
class SpringLockManager(
    private val jdbcTemplate: JdbcTemplate,
) : LockManager {
    private val lockTimeoutMillis: Long = 5 * 60 * 1000L

    @Transactional(propagation = Propagation.REQUIRES_NEW)
    override fun tryLock(type: String, id: String): LockId {
        val rows = jdbcTemplate.query(
            "select expiration_time from locks where type = ? and id = ?",
            { rs, _ -> rs.getTimestamp("expiration_time").time },
            type, id,
        )
        if (rows.isNotEmpty()) {
            if (rows.first() > System.currentTimeMillis()) throw AlreadyLockedException()
            jdbcTemplate.update("delete from locks where type = ? and id = ?", type, id)
        }
        val lockId = LockId(UUID.randomUUID().toString())
        try {
            jdbcTemplate.update(
                "insert into locks (type, id, lockid, expiration_time) values (?, ?, ?, ?)",
                type, id, lockId.value, Timestamp(System.currentTimeMillis() + lockTimeoutMillis),
            )
        } catch (ex: DuplicateKeyException) {
            throw LockingFailException(ex)
        }
        return lockId
    }

    @Transactional(propagation = Propagation.REQUIRES_NEW)
    override fun checkLock(lockId: LockId) {
        val rows = jdbcTemplate.query(
            "select expiration_time from locks where lockid = ?",
            { rs, _ -> rs.getTimestamp("expiration_time").time },
            lockId.value,
        )
        if (rows.isEmpty() || rows.first() < System.currentTimeMillis()) {
            throw LockExpiredException()
        }
    }

    @Transactional(propagation = Propagation.REQUIRES_NEW)
    override fun releaseLock(lockId: LockId) {
        jdbcTemplate.update("delete from locks where lockid = ?", lockId.value)
    }

    @Transactional(propagation = Propagation.REQUIRES_NEW)
    override fun extendLockExpiration(lockId: LockId, incMillis: Long) {
        val updated = jdbcTemplate.update(
            "update locks set expiration_time = ? where lockid = ?",
            Timestamp(System.currentTimeMillis() + incMillis),
            lockId.value,
        )
        if (updated == 0) throw LockExpiredException()
    }
}
```

`Propagation.REQUIRES_NEW` commits lock acquisition and release independently of the surrounding business transaction, while the `(type, id)` unique primary key atomically rejects concurrent `INSERT` races. If an outer service transaction later rolls back on a validation error, the lock table state still reflects the actual lease operation cleanly. Because a user can close a browser tab without calling `releaseLock()`, `expiration_time` prevents permanent orphaned locks, and a periodic heartbeat endpoint calling `extendLockExpiration()` keeps active editing sessions alive. In production, make expired-row replacement atomic as well (for example, conditional `DELETE ... WHERE expiration_time <= ?`) so one client cannot delete a newer lease acquired in the meantime, and validate ownership on both refresh and save so an expired token can never overwrite a subsequent editor's changes.

## Choose by the contention you can tolerate

| Concern | Pessimistic write lock | Optimistic version | Offline edit lease |
| :--- | :--- | :--- | :--- |
| Conflict handling | Contenders wait or fail on the database lock | A stale update fails its version check | Only a holder of a valid token may edit |
| Duration | One short database transaction | One transaction or a version passed across requests | Multiple HTTP requests until release or expiration |
| Operational risk | Long waits and deadlocks if locks are taken in different orders | Retries under contention; SQL writes can still wait on row locks | Orphaned or stale leases if expiration and ownership are mishandled |
| Typical use | Frequent conflicts over inventory or settlement rows | Infrequent order or profile changes | An exclusive back-office editing session |

> A transaction holding a pessimistic lock ties up both a database row lock and a HikariCP connection. Keep the critical section minimal, exclude external HTTP calls, and set an explicit lock timeout.
{: .prompt-warning }

**When not to use pessimistic or offline locks**: Avoid defaulting to `PESSIMISTIC_WRITE` on low-contention endpoints where optimistic `@Version` handles rare conflicts without blocking threads or shrinking connection-pool headroom. In read-heavy flows, row locks turn concurrent requests into a serial queue and magnify tail latency even when two callers rarely touch the same order. Likewise, skip building a `locks` table and heartbeat renewal API for back-office forms if occasional overlapping edits are acceptable and returning `409 Conflict` with a reload prompt is enough. Start with the simplest concurrency control that matches your contention profile and user workflow.

- [ ] Reproduce the concurrent shipping-vs-address race in a two-transaction integration test and verify the stale update fails.
- [ ] Keep external network I/O out of `PESSIMISTIC_WRITE` transactions and standardize lock acquisition order and timeouts across multi-row updates.
- [ ] Verify whether child-table edits increment the aggregate root version, and apply `OPTIMISTIC_FORCE_INCREMENT` where aggregate-wide concurrency matters.
- [ ] Distinguish retryable field conflicts from domain state changes (`409 Conflict`), and pair offline leases with expiration timestamps and heartbeat renewal.

{% linkpreview "https://docs.spring.io/spring-data/jpa/reference/jpa/locking.html" %}
