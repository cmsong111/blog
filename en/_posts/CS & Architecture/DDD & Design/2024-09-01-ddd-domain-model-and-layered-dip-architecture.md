---
title: "Modeling a domain and its layers in Kotlin"
description: "Model entities and immutable values in Kotlin, then apply dependency inversion across the presentation, application, domain, and infrastructure layers."
date: 2024-09-01 12:00:00 +0900
tags: [ddd, architecture, kotlin, spring]
alt_url: /posts/ddd-domain-model-and-layered-dip-architecture/
mermaid: true
image:
  path: /assets/images/2024-09-01/ddd-book.png
  alt: Cover of Getting Started with Domain-Driven Development by Choi Beom-gyun
---

> In my notes on Chapters 1 and 2 of Choi Beom-gyun's *Getting Started with Domain-Driven Development*, I use a shop to separate entity behavior from immutable values and keep infrastructure dependencies out of the rules that drive an order.

> The examples use **Kotlin 1.9, Java 21, Spring Boot 3.x, and Spring Data JPA with Hibernate 6**.
{: .prompt-info }

## Start with the terms the business uses

A domain is the problem area a system serves. An online shop has several subdomains, including catalog, membership, orders, payments, and shipping. Each subdomain has its own rules, data, and cadence of change. If they all live inside a single service, a change to shipping rules can ripple through unrelated checkout or catalog code, making every deployment harder to verify.

Domain modeling splits into two layers of work: a **conceptual model** used to align with stakeholders and an **implementation model** that actually runs in production. Trying to perfect the conceptual model up front before writing code usually stalls the project in analysis. Instead, I start with a small conceptual model that names the decisions the system must make and the facts those decisions depend on. As I implement the rules and discover edge cases—such as partial cancellations or shipping address edits after preparation starts—I revise the model and code together. The implementation model grows out of those iterations rather than a one-shot blueprint.

Ubiquitous language keeps that conversation grounded across product managers, operators, and engineers. If the team says an order is waiting for payment, naming the enum value `STEP_1` forces every reader to mentally translate a workflow number into business meaning. `PAYMENT_WAITING` conveys the exact state the team discusses. `PREPARING`, `SHIPPED`, and `cancel()` do the same for the next business decision. When a unit test fails or a production log prints an exception, the name immediately tells you which business rule broke without opening a separate specification document.

## Give entities behavior and values equality

An entity has an identity that survives state changes. An order is still the same order after its shipping address changes. A value object describes a value at a point in time. Two addresses with the same components are interchangeable wherever the address is used.

| Concern | Entity | Value object |
| :--- | :--- | :--- |
| Equality | Stable identifier such as `OrderNo` | Values of its attributes |
| Lifetime | Changes state while retaining identity | Replaced when a value changes |
| Kotlin representation | A class with methods that express behavior | A `data class` with immutable properties where appropriate |
| Examples | `Order`, `Member`, `Product` | `Money`, `Address`, `ShippingInfo`, `Receiver` |

If two objects hold a reference to the same mutable `Address`, modifying the zip code through one reference silently alters the other. That kind of aliasing bug is hard to trace in multi-step checkout flows. The example value objects avoid it by declaring every property as `val` and constructing a new instance whenever a value changes. In `Money`, the `plus` and `times` operators return fresh instances instead of mutating state in place. The `init` block enforces the shop's domain rule that an amount cannot be negative (`require(value >= 0)`). If another subdomain—such as ledger accounting or refunds—allows negative balances, it should model that rule explicitly rather than weakening `Money` for every caller.

Notice also that `OrderNo` implements `Serializable`. In JPA, an `@EmbeddedId` composite or wrapped identifier must be serializable so the persistence provider can use it as a cache key and identity handle. Wrapping raw strings in dedicated value types like `OrderNo` prevents parameter-order mix-ups at compile time when a method accepts multiple identifiers.

```kotlin
// com/example/shop/common/model/Money.kt
package com.example.shop.common.model

data class Money(val value: Int) {
    init {
        require(value >= 0) { "Money cannot be negative: $value" }
    }

    operator fun plus(other: Money): Money = Money(value + other.value)
    operator fun times(multiplier: Int): Money = Money(value * multiplier)
}
```

Calling `cancel()` or `changeShippingInfo()` asks the order to enforce its own shipping invariant through `verifyNotYetShipped()`. Declaring `protected set` on `shippingInfo`, `totalAmounts`, and `state` keeps JPA able to populate fields while stopping outside callers from assigning `order.state = OrderState.CANCELED` directly. When an entity exposes public setters, business rules leak into whichever application service touches the object, turning the domain into an anemic data container. With behavior methods on `Order`, unit tests can verify state transitions without starting Spring or a database: cancellation succeeds while the order is `PAYMENT_WAITING` or `PREPARING`, and throws an `IllegalStateException` once the order is `SHIPPED`.

```kotlin
// com/example/shop/order/domain/OrderModels.kt
package com.example.shop.order.domain

import com.example.shop.common.model.Money
import jakarta.persistence.Column
import jakarta.persistence.Embeddable
import jakarta.persistence.Embedded
import jakarta.persistence.EmbeddedId
import jakarta.persistence.Entity
import jakarta.persistence.EnumType
import jakarta.persistence.Enumerated
import jakarta.persistence.Table
import java.io.Serializable

@Embeddable
data class OrderNo(
    @Column(name = "order_number")
    val number: String
) : Serializable

enum class OrderState {
    PAYMENT_WAITING, PREPARING, SHIPPED, DELIVERING, DELIVERY_COMPLETED, CANCELED
}

@Embeddable
data class Receiver(
    @Column(name = "receiver_name") val name: String,
    @Column(name = "receiver_phone") val phone: String
)

@Embeddable
data class Address(
    @Column(name = "shipping_zip_code") val zipCode: String,
    @Column(name = "shipping_addr1") val address1: String,
    @Column(name = "shipping_addr2") val address2: String
)

@Embeddable
data class ShippingInfo(
    @Embedded val receiver: Receiver,
    @Embedded val address: Address,
    @Column(name = "shipping_message") val message: String
)

@Entity
@Table(name = "purchase_order")
class Order(
    @EmbeddedId
    val number: OrderNo,
    shippingInfo: ShippingInfo,
    totalAmounts: Money
) {
    @Embedded
    var shippingInfo: ShippingInfo = shippingInfo
        protected set

    @Column(name = "total_amounts")
    var totalAmounts: Money = totalAmounts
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

When several objects must change together, I put their invariants behind an [aggregate root](/en/posts/ddd-aggregate-root-and-id-reference/).

## Point infrastructure dependencies inward

DDD organizes an application into four layers by responsibility:
- **Presentation**: parses HTTP requests, validates input format, and formats responses.
- **Application**: coordinates transactions, loads aggregates, and delegates work to the domain.
- **Domain**: owns business rules, state transitions, and domain concepts.
- **Infrastructure**: implements persistence, messaging, rule engines, and external API clients.

In a naive layered design, high-level application and domain classes import concrete infrastructure classes directly. If `CalculateDiscountService` depends on `DroolsRuleDiscounter`, swapping the rule engine forces changes in business code, and testing the discount use case requires booting or mocking the underlying engine's runtime.

The dependency inversion principle (DIP) flips that compile-time arrow. Instead of the high-level module depending on a low-level implementation, the domain defines an abstraction in its own vocabulary—`RuleDiscounter`—and the infrastructure layer implements it. `CalculateDiscountService` calls `RuleDiscounter`, while `DroolsRuleDiscounter` adapts the concrete rule engine to that contract.

```mermaid
flowchart TD
    UI["Presentation (OrderController)"] --> APP["Application (CalculateDiscountService)"]
    APP -->|"Uses interface"| PORT["Domain (RuleDiscounter)"]
    APP -->|"Delegates rules"| DOM["Domain (Order / Money)"]
    INFRA["Infrastructure (DroolsRuleDiscounter)"] -.->|"Implements"| PORT
```

```kotlin
// com/example/shop/order/domain/RuleDiscounter.kt
package com.example.shop.order.domain

import com.example.shop.common.model.Money

interface RuleDiscounter {
    fun applyRules(customerGrade: String, orderAmount: Money): Money
}
```

```kotlin
// com/example/shop/order/application/CalculateDiscountService.kt
package com.example.shop.order.application

import com.example.shop.common.model.Money
import com.example.shop.order.domain.RuleDiscounter
import org.springframework.stereotype.Service

@Service
class CalculateDiscountService(
    private val ruleDiscounter: RuleDiscounter
) {
    fun calculateDiscount(customerGrade: String, orderAmount: Money): Money {
        return ruleDiscounter.applyRules(customerGrade, orderAmount)
    }
}
```

```kotlin
// com/example/shop/order/infra/DroolsRuleDiscounter.kt
package com.example.shop.order.infra

import com.example.shop.common.model.Money
import com.example.shop.order.domain.RuleDiscounter
import org.springframework.stereotype.Component

@Component
class DroolsRuleDiscounter : RuleDiscounter {
    override fun applyRules(customerGrade: String, orderAmount: Money): Money {
        val discountRate = if (customerGrade == "VIP") 10 else 0
        return Money(orderAmount.value * discountRate / 100)
    }
}
```

At compile time, neither `order.domain` nor `order.application` imports `DroolsRuleDiscounter`. At startup, Spring's `DefaultListableBeanFactory` registers the `@Component` bean from the infrastructure package and injects it into `CalculateDiscountService` by the `RuleDiscounter` type. Compile-time dependencies point inward toward the domain, while runtime execution still flows outward to the concrete adapter. Replacing the rule engine only touches the adapter and its Spring wiring, and unit tests can pass a plain Kotlin fake implementing `RuleDiscounter` with zero Spring context startup.

For package layout, I group code by subdomain (`com.example.shop.order.{domain, application, infra}`) rather than top-level technical layers (`controller`, `service`, `repository`). When a feature changes, its controller, application service, domain model, and adapter sit in the same subtree. That layout keeps cohesion high and makes module boundaries visible long before a separate Gradle module or microservice split is warranted.

## Watch for equality and proxy surprises

A common mistake in Kotlin JPA projects is annotating a `data class` with `@Entity`. Value objects mapped with `@Embeddable` benefit from `data class` because value equality is their entire point. Entities are different, and `data class` causes four concrete problems with Hibernate:

1. **Broken lazy proxies**: Kotlin `data class` is `final` and cannot be subclassed, which blocks Hibernate's ByteBuddy subclass proxy generation for lazy loading.
2. **Accidental SQL and broken `HashSet` membership**: The generated `equals()` and `hashCode()` include every primary constructor property. Touching a lazy association inside `equals()` can trigger extra queries or throw `LazyInitializationException`, and mutating a property—or assigning a generated ID on insert—changes the hash code after the entity is already inside a `Set`.
3. **Infinite recursion in `toString()`**: Bidirectional associations can recurse until `StackOverflowError` when logged.
4. **Bypassed invariants via `copy()`**: Callers can clone an entity with an invalid state combination, skipping `verifyNotYetShipped()` and other domain guards.

> Use a regular `class` for `@Entity` with identity-based equality, and reserve `data class` for immutable value objects. If an identifier is generated on insert, account for the transient `null` state before storing the entity in a hash-based collection.
{: .prompt-warning }

**When not to apply DIP**: Avoid extracting a 1:1 interface for every single concrete class in the codebase. Mechanical interfaces add indirection and jump-to-definition overhead without providing a real architectural seam. Introduce a DIP interface only at boundaries that genuinely need technology isolation, multiple implementations, or lightweight test doubles—such as persistence, payment gateways, notification providers, or external rule engines.

## Checks before extending the model

- [ ] Name each enum state and behavior method using the team's ubiquitous language rather than generic step codes.
- [ ] Keep state-change invariants inside entity behavior methods (`cancel()`, `changeShippingInfo()`) and restrict direct property setters.
- [ ] Use regular classes for JPA `@Entity` types and reserve `data class` for immutable value objects.
- [ ] Apply DIP selectively at infrastructure boundaries and verify domain rules with fast unit tests that do not start Spring.

The original Java samples are maintained alongside the book.

{% linkpreview "https://github.com/madvirus/ddd-start2" %}
