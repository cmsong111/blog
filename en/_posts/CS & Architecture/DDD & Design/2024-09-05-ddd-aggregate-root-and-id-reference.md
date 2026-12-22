---
title: "Designing DDD aggregates with references by ID"
description: "Use aggregate roots to protect order invariants in Kotlin, keep transactions focused, and weigh ID references against direct JPA associations."
date: 2024-09-05 12:00:00 +0900
tags: [ddd, architecture, kotlin, jpa, transaction]
alt_url: /posts/ddd-aggregate-root-and-id-reference/
mermaid: true
image:
  path: /assets/images/2024-09-01/ddd-book.png
  alt: Cover of Getting Started with Domain-Driven Development by Choi Beom-gyun
---

> An order total and its line items need to agree when a transaction commits. A customer's profile can change independently. In these notes on Chapter 3 of *Getting Started with Domain-Driven Development*, I use that distinction to draw aggregate boundaries and decide where a reference by ID is enough.

> The examples use **Kotlin 1.9, Java 21, Spring Boot 3.x, and Spring Data JPA with Hibernate 6**.
{: .prompt-info }

## Draw the boundary around a consistency rule

When a domain model grows to dozens of entities and value objects, a flat relationship diagram stops telling you which changes are safe. An **aggregate** groups closely related objects into a single consistency and transaction boundary so you can reason about invariants at a higher level.

A common mistake is putting object B inside object A's aggregate simply because "A has B" in the UI or database schema. For example, a `Product` can accumulate tens of thousands of `Review` records over its lifetime. If `Review` lives inside the `Product` aggregate, every new review loads or locks the `Product` root, creating lock contention on unrelated catalog edits and degrading write throughput.

True aggregate boundaries follow two criteria: **shared lifecycle** (created, modified, and deleted together) and **transactional invariants** (rules that must hold simultaneously at commit time). An `Order` fits both criteria. Its `OrderLine` items and `totalAmounts` must always match, and `ShippingInfo` can change only while the order is not yet shipped. `Order`, `OrderLine`, and `ShippingInfo` therefore belong in one aggregate, whereas `Member` and `Product` evolve on independent schedules and belong in separate aggregates.

```mermaid
flowchart TD
    ROOT["Order (aggregate root)"] --> LINE["OrderLine (value collection)"]
    ROOT --> SHIP["ShippingInfo (internal value)"]
    ROOT -.->|"MemberId reference"| MEM["Member (external aggregate)"]
    LINE -.->|"ProductId reference"| PROD["Product (external aggregate)"]
```

When I find a candidate boundary, I list the invariants and ask what happens if two callers run in parallel. This makes it easier to spot a separate object that only happens to share a screen. It also exposes a rule that spans two objects and would otherwise be enforced in whichever service happened to load them.

## Route every change through the root

`Order` acts as the **aggregate root** and the sole entry point for state changes. If an application service can obtain a `MutableList<OrderLine>` directly and call `add()` or `clear()`, it bypasses `verifyNotYetShipped()` and leaves `totalAmounts` out of sync with the lines. To close that loophole, the root keeps `_orderLines` private, exposes a defensive read-only copy via `_orderLines.toList()`, and channels all updates through domain methods like `changeShippingInfo()`, `cancel()`, and `replaceOrderLines()`. Because `OrderLine` and `Money` are immutable value objects, returning a shallow copy of the list is sufficient to block external mutation.

```kotlin
// com/example/shop/order/domain/Order.kt
package com.example.shop.order.domain

import com.example.shop.common.model.Money
import jakarta.persistence.CollectionTable
import jakarta.persistence.Column
import jakarta.persistence.ElementCollection
import jakarta.persistence.Embedded
import jakarta.persistence.EmbeddedId
import jakarta.persistence.Entity
import jakarta.persistence.EnumType
import jakarta.persistence.Enumerated
import jakarta.persistence.JoinColumn
import jakarta.persistence.OrderColumn
import jakarta.persistence.Table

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
    @ElementCollection
    @CollectionTable(name = "order_line", joinColumns = [JoinColumn(name = "order_number")])
    @OrderColumn(name = "line_idx")
    private val _orderLines: MutableList<OrderLine> = mutableListOf()

    val orderLines: List<OrderLine>
        get() = _orderLines.toList()

    @Column(name = "total_amounts")
    var totalAmounts: Money = Money(0)
        protected set

    @Embedded
    var shippingInfo: ShippingInfo = shippingInfo
        protected set

    @Enumerated(EnumType.STRING)
    @Column(name = "state")
    var state: OrderState = OrderState.PAYMENT_WAITING
        protected set

    init {
        replaceOrderLines(orderLines)
    }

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

    private fun replaceOrderLines(lines: List<OrderLine>) {
        require(lines.isNotEmpty()) { "An order requires at least one line." }
        _orderLines.clear()
        _orderLines.addAll(lines)
        this.totalAmounts = Money(lines.sumOf { it.amounts.value })
    }
}
```

The default rule is **one transaction per aggregate**. Inside a Spring `@Transactional` method, Hibernate's `DefaultFlushEntityEventListener` detects every dirty entity at flush time and emits `UPDATE` statements for each modified table. On InnoDB, each updated row holds an exclusive record lock (X-Lock) until the transaction commits or rolls back. Modifying multiple aggregates in one transaction widens the lock footprint and lengthens lock hold time, which directly increases lock wait timeouts and deadlocks when concurrent transactions touch the same tables in different orders.

When a change in one aggregate needs to update another—such as deducting points or notifying a fulfillment system after an order is placed—publish a [domain event](/en/posts/ddd-domain-events-and-async-processing/) and let the second aggregate catch up asynchronously via eventual consistency. If business requirements or missing async infrastructure genuinely force two aggregates to commit atomically, coordinate them explicitly in the application service by calling each repository there. Never let one aggregate root inject or mutate another root directly.

## Prefer roots for repositories and IDs for references

Repositories exist **only for aggregate roots**. Create `OrderRepository` and omit `OrderLineRepository`. Exposing a write repository for a child table invites callers to insert or update lines without loading `Order`, bypassing every root invariant.

For cross-aggregate references, I prefer **ID value objects** (`MemberId`, `ProductId`) over JPA `@ManyToOne` entity associations. Wrapping the raw `String` key in an `@Embeddable` type keeps the target aggregate explicit at compile time, and `@AttributeOverride` maps the embedded column cleanly when the table column name differs (such as `orderer_id` instead of `member_id`).

| Concern | JPA object association such as `@ManyToOne` | Value reference such as `MemberId` |
| :--- | :--- | :--- |
| Aggregate access | The object graph makes another root reachable | The application explicitly loads the root it needs |
| Loading | Depends on fetch strategy and proxy initialization | Each lookup is visible in the use case |
| Storage | The mapping often assumes one database | The identity can survive a move to separate databases |
| Reads | Navigation is direct | Combining data needs a dedicated query or read model |

```kotlin
// com/example/shop/member/domain/MemberId.kt
package com.example.shop.member.domain

import jakarta.persistence.Column
import jakarta.persistence.Embeddable
import java.io.Serializable

@Embeddable
data class MemberId(
    @Column(name = "member_id")
    val id: String
) : Serializable
```

```kotlin
// com/example/shop/catalog/domain/ProductId.kt
package com.example.shop.catalog.domain

import jakarta.persistence.Column
import jakarta.persistence.Embeddable
import java.io.Serializable

@Embeddable
data class ProductId(
    @Column(name = "product_id")
    val id: String
) : Serializable
```

```kotlin
// com/example/shop/order/domain/OrdererAndLine.kt
package com.example.shop.order.domain

import com.example.shop.catalog.domain.ProductId
import com.example.shop.common.model.Money
import com.example.shop.member.domain.MemberId
import jakarta.persistence.AttributeOverride
import jakarta.persistence.Column
import jakarta.persistence.Embeddable
import jakarta.persistence.Embedded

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
```

**When not to use ID references**: ID references are not mandatory everywhere. In a small CRUD module or internal back-office tool that lives in a single database with low write contention and minimal domain invariants, direct `@ManyToOne(fetch = FetchType.LAZY)` associations can reduce boilerplate for simple joins and navigation. The trade-off flips as soon as multiple teams share the model, write invariants grow complex, or you anticipate splitting storage per subdomain. Across aggregate boundaries in a core domain, making every lookup explicit in the application service pays off quickly because you can see at a glance whether a use case depends on orders, products, or both.

## Keep read paths and large collections predictable

The main cost of ID references is **read-path N+1 queries**. If a screen loads 20 orders and then calls `ProductRepository.findById()` inside a loop for each line's `productId`, the database executes 1 + 20 queries. Keep ID references on the command (write) side to protect aggregate boundaries, and handle cross-aggregate list or detail screens with a dedicated read query—such as a JPQL DTO projection or Querydsl join, covered in [Spring Data JPA read models](/en/posts/ddd-jpa-query-specification-and-cqrs/). That way the write path stays decoupled while the read path fetches everything in one join.

High-cardinality **1-N and M-N associations** between aggregates also deserve care. If `Category` holds a `List<Product>`, loading a single category can pull tens of thousands of products into memory. Flip the direction for 1-N so the `N` side (`Product`) stores `CategoryId` and queries filter by category. For M-N, store a bounded `Set<CategoryId>` value collection on the owning side (`Product`) instead of mapping a bidirectional entity collection.

When creating one aggregate depends on validating the state of another, a **domain factory method** keeps the rule attached to the state it inspects. In the example below, `Store.createProduct()` enforces that a blocked store cannot register new products, preventing that check from being duplicated across application services. The application service still loads `Store`, calls `createProduct()`, and saves the returned `Product` through `ProductRepository`.

```kotlin
// com/example/shop/catalog/domain/Store.kt
package com.example.shop.catalog.domain

import com.example.shop.common.model.Money

class Store(
    val id: String,
    var blocked: Boolean = false
) {
    fun createProduct(newProductId: ProductId, name: String, price: Money): Product {
        check(!blocked) { "A blocked store cannot register products. storeId=$id" }
        return Product(id = newProductId, storeId = id, name = name, price = price)
    }
}

class Product(
    val id: ProductId,
    val storeId: String,
    val name: String,
    val price: Money
)
```

## Check invariants, queries, and referential integrity

A frequent Kotlin pitfall is accidentally exposing `MutableList<OrderLine>` as a public property. Even if the setter is private, callers can still mutate the list in place and skip `totalAmounts` recalculation. Always back collection fields with a private `MutableList` and expose an immutable snapshot.

> An ID reference in the object model does not dictate whether to keep a database foreign key (FK). In a single database, a physical FK guarantees referential integrity even if application code has a bug. Under heavy write traffic, however, parent-row shared locks (S-Locks) on FK checks can add contention, and splitting databases later removes cross-DB FK enforcement anyway—requiring application-level checks and reconciliation.
{: .prompt-warning }

- [ ] Verify that every state change routes through the aggregate root and no mutable collection leaks to callers.
- [ ] Inspect SQL logs on list and detail endpoints to confirm ID references do not trigger per-row N+1 lookups.
- [ ] Document the exact business reason whenever a single transaction modifies two or more aggregates instead of using eventual consistency.
- [ ] Decide upfront whether to keep physical foreign keys or replace them with application-level validation and repair jobs.

{% linkpreview "https://martinfowler.com/bliki/DDD_Aggregate.html" %}
