---
title: "Building Spring Data JPA read models with CQRS"
description: "Build Kotlin read models with Spring Data JPA specifications, projections, and Hibernate Subselect, and learn when to separate read and write storage."
date: 2024-09-13 12:00:00 +0900
tags: [ddd, architecture, spring-boot, jpa, performance]
alt_url: /posts/ddd-jpa-query-specification-and-cqrs/
mermaid: true
image:
  path: /assets/images/2024-09-01/ddd-book.png
  alt: Cover of Getting Started with Domain-Driven Development by Choi Beom-gyun
---

> An order write model can enforce cancellation rules and still be a poor fit for a list view. In these notes on Chapters 5 and 11 of *Getting Started with Domain-Driven Development*, I use Spring Data JPA specifications, DTO projections, and a Hibernate read mapping to separate the two concerns.

> The examples use **Kotlin 1.9, Java 21, Spring Boot 3.x, and Spring Data JPA with Hibernate 6**.
{: .prompt-info }

## Give writes and reads room to evolve separately

An `Order` aggregate is tuned to protect write-time invariants such as total calculation and pre-shipment cancellation rules. To keep boundaries clean, it references `Member` and `Product` only through `MemberId` and `ProductId`. An order list screen, however, needs the customer's name, a representative product name, and the total amount in a single row.

Forcing the write model to serve complex list queries creates three compounding problems:

- **Lazy loading and N+1 queries**: Walking a page of orders and fetching related customer or product records one by one triggers extra round trips. Switching to `FetchType.EAGER` pushes unnecessary joins into write transactions that only need order state.
- **Broken aggregate boundaries**: Linking `Order`, `Member`, and `Product` with direct entity associations just to satisfy a UI join undermines their independent lifecycles.
- **UI-driven domain pollution**: Adding search-only columns, sorting flags, and fetch-join hints to the domain entity couples core business rules to presentation changes.

Command Query Responsibility Segregation (CQRS) resolves this tension by giving writes and reads separate models. State changes stay behind the [aggregate boundary](/en/posts/ddd-aggregate-root-and-id-reference/), while read queries select the exact columns each screen needs.

```mermaid
flowchart TD
    Client["Client request"]
    Cmd["Command model (JPA aggregate)"]
    Qry["Read model (DAO / Subselect)"]
    WriteDB["Write store (RDB)"]
    ReadDB["Read store (same DB / search engine)"]

    Client -->|"Change state"| Cmd
    Client -->|"List or detail"| Qry
    Cmd --> WriteDB
    WriteDB -.->|"Sync if separated"| ReadDB
    Qry --> ReadDB
```

| Read architecture | Implementation cost | Visibility after writes | Useful when |
| :--- | :--- | :--- | :--- |
| Separate models in one database | Reuses the database and its transactions | A query against the primary can see committed writes | The read complexity comes from joins or projections |
| Separate stores such as a replica or search index | Needs a synchronization path such as replication, CDC, or messaging | A read can lag behind the write | The workload needs separate scaling, full-text search, or expensive aggregation |

Start with a logically separated query model on the same database before considering a physical split. Introducing a read replica or search index brings synchronization lag, CDC or message-broker maintenance, and retry handling. **When not to use CQRS**: For simple CRUD subdomains with minimal invariants and straightforward single-table lookups, splitting command and query models doubles class count and mapping code for little gain. Apply logical separation incrementally only where aggregate boundaries genuinely conflict with read requirements.

## Compose filters with Spring Data Specifications

Search and admin screens rarely use a fixed set of filters. Spring Data JPA's `JpaSpecificationExecutor<T>` and `Specification<T>` let you compose optional criteria predicates dynamically. Chaining `and()` and `or()` manually becomes noisy when callers must guard against `null` inputs at every branch. Wrapping that assembly in a small Kotlin DSL (`SpecBuilder`) keeps filter composition declarative and easy to scan.

```kotlin
// com/example/shop/order/query/SpecBuilder.kt
package com.example.shop.order.query

import org.springframework.data.jpa.domain.Specification

class SpecBuilder<T> {
    private val specs = mutableListOf<Specification<T>>()

    fun ifHasText(value: String?, supplier: (String) -> Specification<T>) {
        if (!value.isNullOrBlank()) specs.add(supplier(value))
    }

    fun <V : Any> ifNotNull(value: V?, supplier: (V) -> Specification<T>) {
        if (value != null) specs.add(supplier(value))
    }

    fun toSpec(): Specification<T> =
        specs.fold(Specification.where(null)) { acc, spec -> acc.and(spec) }
}

fun <T> specBuilder(block: SpecBuilder<T>.() -> Unit): Specification<T> =
    SpecBuilder<T>().apply(block).toSpec()
```

```kotlin
// com/example/shop/order/query/OrderSummarySpecs.kt
package com.example.shop.order.query

import com.example.shop.order.domain.OrderState
import org.springframework.data.jpa.domain.Specification
import java.time.LocalDateTime

object OrderSummarySpecs {
    fun ordererId(ordererId: String): Specification<OrderSummary> =
        Specification { root, _, cb -> cb.equal(root.get<String>("ordererId"), ordererId) }

    fun state(state: OrderState): Specification<OrderSummary> =
        Specification { root, _, cb -> cb.equal(root.get<OrderState>("state"), state) }

    fun orderDateBetween(from: LocalDateTime, to: LocalDateTime): Specification<OrderSummary> =
        Specification { root, _, cb -> cb.between(root.get("orderDate"), from, to) }
}
```

Internally, `SimpleJpaRepository.applySpecificationToCriteria()` invokes each `Specification.toPredicate()` with the JPA `Root`, `CriteriaQuery`, and `CriteriaBuilder` to build a criteria tree. Starting `specs.fold` from `Specification.where(null)` acts as a neutral seed: if the user submits an empty search form, the builder returns an unrestricted specification instead of throwing or requiring special-case branching in the caller. Each factory function in `OrderSummarySpecs` stays small and composable across admin and customer search endpoints. In Hibernate 6, that criteria tree passes through the Semantic Query Model (SQM) and compiles into parameterized SQL. The main weakness of string-based paths such as `root.get("ordererId")` is fragility during refactoring: renaming a property breaks the query at runtime rather than compile time. Once filter combinations grow complex or span multiple joins, migrating to the generated JPA Metamodel or Querydsl catches broken field paths at compile time.

## Match the return type to the pagination contract

Spring Data JPA lets you pass `Sort` and `Pageable` into repository queries, and the return type you pick directly determines whether an extra count query runs:

- **`Page<T>`**: Computes total elements and total pages by issuing a separate `SELECT COUNT(*)` query. Reserve it for admin tables that explicitly display a total count or jump-to-last-page control.
- **`Slice<T>`**: Queries `LIMIT size + 1` rows to detect whether a next page exists and skips the count query altogether. It is the right default for infinite scrolling and large lists.
- **`List<T>`**: Fetches only the requested slice with no pagination metadata or count query.

When a screen needs selected columns from multiple entities, a **JPQL constructor expression (`select new ...`)** maps the result set straight into a DTO. Here, `OrderView` defines a secondary constructor that unwraps `OrderNo`, `MemberId`, and `Money` into primitives, while `OrderViewDao` joins `Order` and `Member` and returns a `Slice<OrderView>`.

```kotlin
// com/example/shop/order/query/OrderView.kt
package com.example.shop.order.query

import com.example.shop.common.model.Money
import com.example.shop.member.domain.MemberId
import com.example.shop.order.domain.OrderNo
import com.example.shop.order.domain.OrderState

data class OrderView(
    val number: String,
    val state: OrderState,
    val memberName: String,
    val memberId: String,
    val totalAmounts: Int,
) {
    constructor(
        number: OrderNo,
        state: OrderState,
        memberName: String,
        memberId: MemberId,
        totalAmounts: Money,
    ) : this(number.number, state, memberName, memberId.id, totalAmounts.value)
}
```

```kotlin
// com/example/shop/order/query/OrderViewDao.kt
package com.example.shop.order.query

import org.springframework.data.domain.Pageable
import org.springframework.data.domain.Slice
import org.springframework.data.jpa.repository.Query
import org.springframework.data.repository.Repository
import org.springframework.data.repository.query.Param

interface OrderViewDao : Repository<OrderSummary, String> {
    @Query(
        """
        select new com.example.shop.order.query.OrderView(
            o.number, o.state, m.name, m.id, o.totalAmounts
        )
        from Order o
        join Member m on o.orderer.memberId = m.id
        where o.orderer.memberId.id = :ordererId
        order by o.number.number desc
        """
    )
    fun findByOrdererId(
        @Param("ordererId") ordererId: String,
        pageable: Pageable,
    ): Slice<OrderView>
}
```

Because a constructor expression instantiates plain DTOs rather than managed entities, Hibernate skips first-level cache registration and dirty-checking snapshots, keeping heap overhead low on large list queries. Notice also that `OrderViewDao` extends `Repository<OrderSummary, String>` rather than `JpaRepository`, preventing callers from accidentally invoking `save()` or `delete()` on a read-only DAO, and applies an explicit `order by o.number.number desc` so consecutive slices stay deterministic. The trade-off is that the DTO's fully qualified class name lives inside a JPQL string, so moving packages or changing constructor parameters will not fail compilation. Cover every JPQL DTO query with a `@DataJpaTest` integration test.

## Map a read-only query with Hibernate Subselect

If you want to query a reusable multi-table join through `Specification` and `Pageable` without creating and migrating a physical database view, Hibernate lets you map a SQL query directly to a read-only entity with `@Subselect`, `@Immutable`, and `@Synchronize`.

```kotlin
// com/example/shop/order/query/OrderSummary.kt
package com.example.shop.order.query

import com.example.shop.order.domain.OrderState
import jakarta.persistence.Column
import jakarta.persistence.Entity
import jakarta.persistence.EnumType
import jakarta.persistence.Enumerated
import jakarta.persistence.Id
import org.hibernate.annotations.Immutable
import org.hibernate.annotations.Subselect
import org.hibernate.annotations.Synchronize
import java.time.LocalDateTime

@Entity
@Immutable
@Subselect(
    """
    select o.order_number as number, o.version as version,
           o.orderer_id as orderer_id, o.orderer_name as orderer_name,
           o.total_amounts as total_amounts, o.state as state,
           o.order_date as order_date, p.name as product_name
    from purchase_order o
    inner join order_line ol on o.order_number = ol.order_number
    inner join product p on ol.product_id = p.product_id
    where ol.line_idx = 0
    """
)
@Synchronize("purchase_order", "order_line", "product")
class OrderSummary(
    @Id @Column(name = "number") val number: String,
    @Column(name = "version") val version: Long,
    @Column(name = "orderer_id") val ordererId: String,
    @Column(name = "orderer_name") val ordererName: String,
    @Column(name = "total_amounts") val totalAmounts: Int,
    @Enumerated(EnumType.STRING) @Column(name = "state") val state: OrderState,
    @Column(name = "order_date") val orderDate: LocalDateTime,
    @Column(name = "product_name") val productName: String,
)
```

Two annotations make this pattern safe in a Hibernate session:
- **`@Immutable`**: Tells `StatefulPersistenceContext` not to store a `loadedState` snapshot for dirty checking, saving memory and ensuring Hibernate never emits `UPDATE` SQL even if fields are mutated in memory.
- **`@Synchronize`**: Lists the underlying tables (`purchase_order`, `order_line`, `product`) so `DefaultAutoFlushEventListener` flushes pending changes to those tables before querying `OrderSummary` within the same transaction, preventing stale reads.

## Check the generated queries and freshness

> Hibernate executes `@Subselect` by wrapping the SQL as an inline view (`FROM ( <subselect SQL> )`). Always verify the execution plan with `EXPLAIN` before shipping it to production.
{: .prompt-warning }

When the inner SQL contains `GROUP BY`, `DISTINCT`, or `UNION`, the database optimizer often cannot push outer `WHERE` or `ORDER BY` clauses into the derived table and instead materializes the entire subquery into a temporary table, bypassing indexes. Separately, if you move to physically separated write and read stores, synchronization lag means a newly created order may not appear immediately in the list view; return the essential summary in the command response for optimistic UI updates, or route immediate post-write single-item reads to the primary database.

- [ ] Run `EXPLAIN` on `@Subselect` queries with realistic filters and sort orders to confirm predicate pushdown and index usage.
- [ ] Inspect list-endpoint SQL to verify `Slice<T>` fetches one extra row without triggering an unnecessary `SELECT COUNT(*)`.
- [ ] Avoid introducing CQRS into simple CRUD subdomains; start with logical separation in one database only where aggregate reads conflict.
- [ ] On physically separated stores, plan how the UI handles replication lag immediately after a write command succeeds.

{% linkpreview "https://docs.spring.io/spring-data/jpa/reference/jpa/specifications.html" %}
