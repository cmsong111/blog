---
title: "Mapping DDD aggregates with Spring Data JPA"
description: "Map Kotlin aggregate roots with Spring Data JPA, choose value and collection mappings, and control lifecycle, fetching, and proxy configuration."
date: 2024-09-09 12:00:00 +0900
tags: [ddd, spring-boot, kotlin, jpa, database]
alt_url: /posts/ddd-spring-data-jpa-repository-mapping/
mermaid: true
image:
  path: /assets/images/2024-09-01/ddd-book.png
  alt: Cover of Getting Started with Domain-Driven Development by Choi Beom-gyun
---

> Spring Data JPA can persist an order aggregate while giving its callers a narrow API. These notes on Chapter 4 of *Getting Started with Domain-Driven Development* cover the repository interface, value mappings, and Kotlin settings behind that boundary.

> The examples use **Kotlin 1.9, Java 21, Spring Boot 3.x, and Spring Data JPA with Hibernate 6**.
{: .prompt-info }

## Expose the operations the aggregate needs

In DDD, the repository interface lives in the domain package (`com.example.shop.order.domain`) while Spring Data JPA provides the infrastructure implementation at runtime. Extending `JpaRepository` directly pulls persistence-specific methods like `flush()`, `saveAndFlush()`, and `deleteAllInBatch()` into domain callers. Extending the marker interface `org.springframework.data.repository.Repository<Order, OrderNo>` instead lets you declare only the exact operations the domain requires (`findById`, `save`, `delete`). This still leaves a compile-time dependency on the Spring Data marker interface; if a core domain module must stay completely framework-free, declare a plain Kotlin interface in the domain and wrap a Spring Data repository inside an infrastructure adapter.

```kotlin
// com/example/shop/order/domain/OrderRepository.kt
package com.example.shop.order.domain

import org.springframework.data.repository.Repository

interface OrderRepository : Repository<Order, OrderNo> {
    fun findById(id: OrderNo): Order?
    fun save(order: Order): Order
    fun delete(order: Order)
}
```

At startup, `JpaRepositoriesRegistrar` scans repository interfaces and registers a `JpaRepositoryFactoryBean` for each one. That factory bean builds a JDK dynamic proxy wrapping `SimpleJpaRepository`, which delegates every persistence operation to the underlying `EntityManager`. Because the proxy handles query execution and persistence-context delegation behind the interface, application services work with `OrderRepository` without coupling to Hibernate or JPA session internals.

```mermaid
flowchart TD
    APP["Application (OrderService)"] --> REPO["OrderRepository (domain interface)"]
    REPO --> FACTORY["JpaRepositoryFactoryBean (proxy factory)"]
    FACTORY --> SIMPLE["SimpleJpaRepository (infrastructure implementation)"]
    SIMPLE --> DB["EntityManager / RDBMS"]
```

## Map each value according to the columns it owns

Using `OrderNo` with `@EmbeddedId` instead of a bare `String` gives method signatures compile-time type safety and expresses domain intent directly. Under the [Jakarta Persistence 3.1](https://jakarta.ee/specifications/persistence/3.1/jakarta-persistence-spec-3.1) specification, a primary key class used as a first-level cache key must implement `Serializable` and define value-based `equals()` and `hashCode()`. An immutable Kotlin `data class` satisfies both requirements concisely without hand-written boilerplate.

Multi-column composite values such as `Orderer`, `ShippingInfo`, and `OrderLine` map cleanly with `@Embeddable`. When two embedded types share a column name—or when a table column differs from the default property name, such as `orderer_id` for `MemberId.id`—`@AttributeOverride` remaps it cleanly at the owning side. For single-column value objects like `Money`, implementing `AttributeConverter<Money, Int>` with `@Converter(autoApply = true)` converts every `Money` field to and from an integer column automatically without repeating `@Embedded` or `@AttributeOverride` across entities. Both converter methods preserve `null` inputs (`attribute?.value` and `dbData?.let { Money(it) }`), so optional monetary columns deserialize safely without null-pointer exceptions. Inside `Order`, `totalAmounts` is derived from `orderLines` at construction and guarded by `protected set`, ensuring Hibernate can still hydrate the column while application code cannot modify the total independently of the lines.

```kotlin
// com/example/shop/common/model/MoneyConverter.kt
package com.example.shop.common.model

import jakarta.persistence.AttributeConverter
import jakarta.persistence.Converter

@Converter(autoApply = true)
class MoneyConverter : AttributeConverter<Money, Int> {
    override fun convertToDatabaseColumn(attribute: Money?): Int? = attribute?.value
    override fun convertToEntityAttribute(dbData: Int?): Money? = dbData?.let { Money(it) }
}
```

```kotlin
// com/example/shop/order/domain/OrderMapping.kt
package com.example.shop.order.domain

import com.example.shop.catalog.domain.ProductId
import com.example.shop.common.model.Money
import com.example.shop.member.domain.MemberId
import jakarta.persistence.AttributeOverride
import jakarta.persistence.CollectionTable
import jakarta.persistence.Column
import jakarta.persistence.ElementCollection
import jakarta.persistence.Embeddable
import jakarta.persistence.Embedded
import jakarta.persistence.EmbeddedId
import jakarta.persistence.Entity
import jakarta.persistence.EnumType
import jakarta.persistence.Enumerated
import jakarta.persistence.FetchType
import jakarta.persistence.JoinColumn
import jakarta.persistence.OrderColumn
import jakarta.persistence.Table
import java.io.Serializable

@Embeddable
data class OrderNo(
    @Column(name = "order_number")
    val number: String
) : Serializable

@Embeddable
data class Orderer(
    @Embedded
    @AttributeOverride(name = "id", column = Column(name = "orderer_id"))
    val memberId: MemberId,
    @Column(name = "orderer_name")
    val name: String
)

@Embeddable
data class OrderLine(
    @Embedded
    val productId: ProductId,
    @Column(name = "price")
    val price: Money,
    @Column(name = "quantity")
    val quantity: Int,
    @Column(name = "amounts")
    val amounts: Money = price * quantity
)

@Entity
@Table(name = "purchase_order")
class Order(
    @EmbeddedId
    val number: OrderNo,
    @Embedded
    val orderer: Orderer,
    orderLines: List<OrderLine>,
    shippingInfo: ShippingInfo
) {
    @ElementCollection(fetch = FetchType.LAZY)
    @CollectionTable(name = "order_line", joinColumns = [JoinColumn(name = "order_number")])
    @OrderColumn(name = "line_idx")
    private val _orderLines: MutableList<OrderLine> = orderLines.toMutableList()

    val orderLines: List<OrderLine>
        get() = _orderLines.toList()

    @Column(name = "total_amounts")
    var totalAmounts: Money = Money(orderLines.sumOf { it.amounts.value })
        protected set

    @Embedded
    var shippingInfo: ShippingInfo = shippingInfo
        protected set

    @Enumerated(EnumType.STRING)
    @Column(name = "state")
    var state: OrderState = OrderState.PAYMENT_WAITING
        protected set

    fun changeShippingInfo(newShippingInfo: ShippingInfo) {
        verifyNotYetShipped()
        this.shippingInfo = newShippingInfo
    }

    fun cancel() {
        verifyNotYetShipped()
        this.state = OrderState.CANCELED
    }

    fun verifyNotYetShipped() {
        check(state == OrderState.PAYMENT_WAITING || state == OrderState.PREPARING) {
            "Cannot change or cancel the order in its current state: $state"
        }
    }
}
```

## Choose a collection mapping by how rows change

| Mapping | Storage | SQL to watch for | Useful when |
| :--- | :--- | :--- | :--- |
| `@ElementCollection` with `@CollectionTable` | Child rows such as `order_line` | Hibernate may delete and reinsert rows when it cannot target individual values | The collection is small and its values need SQL queries |
| Converter to a single column | Delimited or JSON value on the parent row | A parent-row update replaces the serialized value | The values are read and written as a unit |
| Separate entities with `@OneToMany` | Child rows with their own primary keys | Independently identified rows can be updated individually | Collections are large, frequently edited, or need their own history |

Values in an `@ElementCollection` have no independent primary key. When you remove or replace an element, Hibernate often cannot issue a targeted single-row `UPDATE` and instead deletes every child row for that parent key before reinserting all remaining elements. Adding `@OrderColumn` preserves list order, yet deleting an item from the middle still triggers index-renumbering updates across subsequent rows.

**When not to use `@ElementCollection`**: Avoid `@ElementCollection` for collections that grow beyond a few dozen rows, undergo frequent partial edits, or require their own audit trail and lifecycle. In those cases, promote the child type to an entity mapped with `@OneToMany` so each row carries its own primary key and updates touch only the modified row. Always inspect the generated SQL for the real edit pattern before locking in a collection mapping.

## Control fetching, cascading, and identifiers

It is tempting to mark aggregate associations as `FetchType.EAGER` so loading `Order` pulls every child at once. In practice, keeping `FetchType.LAZY` as the default and fetching child data selectively with Fetch Join or `@EntityGraph` per use case is far safer. Eager associations run unnecessary joins even on scalar status checks, trigger 1+N queries on JPQL list fetches, and cause Hibernate's `HHH90003004` warning (in-memory pagination after loading the full result set) when combined with `Pageable`. For screens that span multiple aggregates, switch to a dedicated read model as covered in [Spring Data JPA read models](/en/posts/ddd-jpa-query-specification-and-cqrs/).

Lifecycle propagation behaves differently for values and entities. `@Embeddable` values and `@ElementCollection` tables automatically follow their owning root without explicit `cascade` attributes. Reserve `CascadeType.ALL` and `orphanRemoval = true` strictly for child `@Entity` objects that truly share the aggregate root's lifecycle. In production, avoid physically deleting core records like orders because settlement, accounting, and audit logs depend on them; model cancellation as a state transition (`OrderState.CANCELED`) or record a `deletedAt` soft-delete timestamp instead.

Identifier generation also shapes runtime SQL. Identifiers can come from user input, a domain generator (`OrderNo`), or the database (`GenerationType.IDENTITY`). On MySQL, `IDENTITY` forces Hibernate to execute `INSERT` immediately on `persist()` just to retrieve the generated key, disabling transactional write-behind and JDBC batch inserts. Generating `OrderNo` in the domain before persistence keeps IDs available for domain events and fast unit tests without touching the database.

## Configure Kotlin for JPA and verify at runtime

Kotlin classes are `final` by default and lack a parameterless constructor unless you declare default values for every parameter. Hibernate needs a no-arg constructor for reflection instantiation and non-final classes to generate ByteBuddy lazy-loading proxies. Adding both `kotlin("plugin.jpa")` and an `allOpen` block in `build.gradle.kts` resolves both requirements at compile time, keeping entity definitions idiomatic without scattering manual `open` modifiers or dummy secondary constructors across the domain model.

```kotlin
// build.gradle.kts
plugins {
    kotlin("jvm") version "1.9.25"
    kotlin("plugin.spring") version "1.9.25"
    kotlin("plugin.jpa") version "1.9.25"
}

allOpen {
    annotation("jakarta.persistence.Entity")
    annotation("jakarta.persistence.MappedSuperclass")
    annotation("jakarta.persistence.Embeddable")
}
```

Two subtle pitfalls catch Kotlin JPA teams in production. First, enabling `plugin.jpa` without `allOpen` leaves `@Entity` classes `final`, which silently degrades `@ManyToOne(fetch = FetchType.LAZY)` associations into eager queries because Hibernate cannot build a subclass proxy. Always verify lazy loading in SQL logs instead of trusting annotations alone. Second, mixing field-level and property-level JPA annotations can trigger missing-setter errors on immutable `val` properties; keep all mapping annotations consistently on fields and expose mutable state through `var ... protected set` and domain methods.

> The `plugin.jpa` no-arg compiler plugin synthesizes a `protected` no-arg constructor at the bytecode level that bypasses `init { ... }` blocks by default. Because database hydration will not run `init`, keep state-initialization logic out of `init` blocks and enforce invariants in explicit constructors or factory methods. [Kotlin no-arg compiler plugin](https://kotlinlang.org/docs/no-arg-plugin.html)
{: .prompt-warning }

## Checks before accepting the mapping

- [ ] Extend `Repository` instead of `JpaRepository` so domain callers only see aggregate-appropriate methods.
- [ ] Inspect generated SQL for collection updates, paged lists, and single-aggregate fetches to catch delete-and-reinsert or `HHH90003004` warnings.
- [ ] Verify that both `plugin.jpa` and `allOpen` are configured and that `LAZY` associations actually produce proxies at runtime.
- [ ] Keep repository methods at the [aggregate root boundary](/en/posts/ddd-aggregate-root-and-id-reference/) and prefer state transitions or soft deletes over physical deletion.

{% linkpreview "https://docs.spring.io/spring-data/jpa/reference/repositories/core-concepts.html" %}
