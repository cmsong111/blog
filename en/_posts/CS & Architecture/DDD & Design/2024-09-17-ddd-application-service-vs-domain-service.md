---
title: "Separating application and domain services in DDD"
description: "Place request validation, authorization, transaction boundaries, and cross-aggregate business rules in the right layer using Kotlin and Spring."
date: 2024-09-17 12:00:00 +0900
tags: [ddd, architecture, spring-boot, kotlin, spring-security]
alt_url: /posts/ddd-application-service-vs-domain-service/
mermaid: true
image:
  path: /assets/images/2024-09-01/ddd-book.png
  alt: Cover of Getting Started with Domain-Driven Development by Choi Beom-gyun
---

> An order service can grow to parse HTTP requests, check permissions, calculate discounts, and call a payment provider. In these notes on Chapters 6 and 7 of *Getting Started with Domain-Driven Development*, I use Kotlin examples to give each responsibility a clear owner.

> The examples use **Kotlin 1.9, Java 21, Spring Boot 3.x, Spring Security 6, and Spring Data JPA**.
{: .prompt-info }

## Divide the request from the use case

In a layered architecture, the **application service** is the easiest layer to bloat. As features accumulate, HTTP parsing, state checks, discount formulas, and payment calls all tend to land in one sprawling `OrderService`. Splitting presentation, application, and domain responsibilities stops that drift early:

- **Presentation (`presentation`)**: Parses HTTP requests into DTOs, validates input shape, extracts the authenticated principal, calls the application service, and maps the result to an HTTP response.
- **Application (`application`)**: Loads aggregate roots, delegates business rules to entities or domain services, owns the `@Transactional` boundary, and coordinates domain event publication. It accepts plain Kotlin DTOs or value types—never `HttpServletRequest` or `HttpSession`—so controllers, batch jobs, and tests can invoke the same use case. For read-only endpoints, a controller can call `OrderViewDao` directly without wrapping it in a pass-through service.

```mermaid
flowchart TD
    Ctrl["Presentation (controller)"]
    AppSvc["Application service"]
    DomSvc["Domain service"]
    Agg["Aggregate"]
    Infra["Repositories and adapters"]

    Ctrl -->|"Passes DTO"| AppSvc
    AppSvc -->|"Delegates changes"| Agg
    AppSvc -->|"Delegates policy"| DomSvc
    AppSvc -->|"Loads and saves"| Infra
    DomSvc -.->|"Uses a port"| Infra
```

When an application service checks whether an order is already shipped, that exact `if` statement quickly gets duplicated across cancellation, address edit, and refund endpoints. Moving the rule onto the `Order` aggregate keeps cohesion high and prevents the entity from decaying into an anemic data holder. It also cuts test cost: you can verify `verifyNotYetShipped()` in milliseconds with plain Kotlin objects instead of booting a Spring context and mocking repositories. The [layered order model](/en/posts/ddd-domain-model-and-layered-dip-architecture/) shows how the entity exposes those behavior methods.

## Put validation and authorization at the right boundary

Three practical guidelines keep application services focused as a codebase grows:

- **Split by use case, not just by entity**: Once a single `OrderService` accumulates ten constructor dependencies that only one or two methods use, split it into cohesive use-case classes such as `CancelOrderService` and `ChangeShippingService`. Each class has a narrow blast radius and small test fixtures.
- **Skip ceremonial interfaces**: Do not create a 1:1 `CancelOrderService` interface when there is only one implementation. Introduce an interface only when multiple implementations or a clear architectural port are genuinely needed.
- **Keep return values minimal**: Return an identifier (`OrderNo`) or a small result DTO rather than exposing the full JPA entity to the presentation layer, which prevents accidental lazy-loading triggers during JSON serialization.

Validation and authorization also work best in layers. Use `@Valid` at the presentation boundary to reject missing fields and malformed formats in one pass. Inside the application and domain layers, verify record existence and state transitions (`verifyNotYetShipped()`) so invariants still hold when a command arrives from a message listener or batch job instead of HTTP. For authorization, let `SecurityFilterChain` enforce URL-level access and `@EnableMethodSecurity` handle role checks—Spring Security 6 evaluates `@PreAuthorize` expressions via `AuthorizationManagerBeforeMethodInterceptor` before entering the method and throws `AccessDeniedException` on failure. When permission depends on domain state, such as confirming that the requester actually owns the order, delegate to a domain policy like `CancelPolicy`. [Spring Security method security](https://docs.spring.io/spring-security/reference/6.5/servlet/authorization/method-security.html)

```kotlin
// com/example/shop/order/application/CancelOrderService.kt
package com.example.shop.order.application

import com.example.shop.order.domain.CancelPolicy
import com.example.shop.order.domain.Canceller
import com.example.shop.order.domain.OrderNo
import com.example.shop.order.domain.OrderRepository
import com.example.shop.order.domain.RefundService
import org.springframework.security.access.prepost.PreAuthorize
import org.springframework.stereotype.Service
import org.springframework.transaction.annotation.Transactional

@Service
class CancelOrderService(
    private val orderRepository: OrderRepository,
    private val cancelPolicy: CancelPolicy,
    private val refundService: RefundService,
) {
    @PreAuthorize("hasRole('USER') or hasRole('ADMIN')")
    @Transactional
    fun cancel(orderNo: OrderNo, canceller: Canceller) {
        val order = orderRepository.findById(orderNo)
            ?: throw NoOrderException(orderNo)
        if (!cancelPolicy.hasCancellationPermission(order, canceller)) {
            throw NoCancellablePermissionException()
        }
        order.cancel()
        refundService.refund(order.number)
    }
}
```

## Use a domain service for rules that span objects

Some business rules do not belong naturally to a single aggregate. Calculating a checkout discount requires `OrderLine` items, applied `Coupon`s, and the customer's `MemberGrade` at the same time. Forcing that formula into `Order` or `Coupon` creates awkward cross-aggregate dependencies. Instead, extract a **stateless domain service** that receives the required domain objects as parameters and performs the pure domain calculation.

```kotlin
// com/example/shop/order/domain/DiscountCalculationService.kt
package com.example.shop.order.domain

import com.example.shop.common.model.Money
import com.example.shop.member.domain.MemberGrade
import org.springframework.stereotype.Component

@Component
class DiscountCalculationService {
    fun calculateDiscountAmounts(
        orderLines: List<OrderLine>,
        coupons: List<Coupon>,
        grade: MemberGrade,
    ): Money {
        val couponDiscount = coupons.fold(Money(0)) { acc, c -> acc + c.discountAmount }
        val total = orderLines.fold(Money(0)) { acc, line -> acc + line.amounts }
        val gradeDiscount = Money(total.value * grade.discountRate / 100)
        return couponDiscount + gradeDiscount
    }
}
```

Notice how the aggregate collaborates with the service: the application service loads the inputs and calls `order.calculateAmounts(discountCalculationService, member.grade)` rather than injecting a Spring bean into the `Order` entity. Passing the domain service as a method parameter keeps entities free of framework wiring and trivial to instantiate in unit tests.

Domain services also model external system interactions through the dependency inversion principle (DIP). Payment refunds belong to the order domain vocabulary, so `RefundService` lives in `com.example.shop.order.domain`, while `PgRefundService` implements it in `com.example.shop.order.infra` using `PgHttpClient`. Swapping payment gateways or injecting an in-memory stub in tests leaves both domain and application code untouched.

```kotlin
// com/example/shop/order/domain/RefundService.kt
package com.example.shop.order.domain

interface RefundService {
    fun refund(orderNo: OrderNo)
}

// com/example/shop/order/infra/PgRefundService.kt
package com.example.shop.order.infra

import com.example.shop.order.domain.OrderNo
import com.example.shop.order.domain.RefundService
import org.springframework.stereotype.Component

@Component
class PgRefundService(
    private val pgClient: PgHttpClient,
) : RefundService {
    override fun refund(orderNo: OrderNo) {
        pgClient.requestCancel(orderNo.number)
    }
}
```

## Compare the two service responsibilities

| Concern | Application service | Domain service |
| :--- | :--- | :--- |
| Package in this example | `order.application` | `order.domain` |
| Main responsibility | Coordinates a use case, authorization, and event timing | Implements a policy or domain operation that spans objects |
| Transaction | Defines when the use case commits | Runs within the transaction established by the caller when one is needed |
| Data access | Loads and saves relevant roots | Typically accepts the domain objects needed for the operation |
| Examples | `CancelOrderService`, `ChangeShippingService` | `DiscountCalculationService`, `RefundService` |

Spring's `TransactionInterceptor` AOP proxy intercepts calls entering the `@Transactional` method, acquires a database connection and persistence context, and commits or rolls back when the method exits. Because atomicity belongs to the user-facing use case, transaction boundaries belong on the application service rather than inside a domain service. Keep in mind that internal self-invocation within the same class bypasses the Spring proxy and ignores `@Transactional` entirely.

**When not to introduce a domain service**: Do not pull single-aggregate rules like `order.cancel()` or `order.changeShippingInfo()` out into a domain service—doing so strips behavior out of entities and recreates an anemic domain model. Likewise, avoid mechanically layering an application service, a domain service, and a 1:1 interface on top of simple CRUD pass-throughs. Reach for a domain service only when a business rule genuinely spans multiple aggregates or needs a DIP port to an external system.

## Check transaction duration and service state

> Calling an external HTTP API synchronously inside `@Transactional` ties database connection hold time directly to remote network latency. In `CancelOrderService.cancel()`, a slow payment gateway holds a HikariCP connection open until it responds, and a remote refund cannot roll back if the local database commit subsequently fails.
{: .prompt-warning }

Three production pitfalls show up repeatedly in service layers:
1. **Database connections held across network I/O**: Under high traffic, synchronous PG calls inside a transaction quickly exhaust the HikariCP pool. Commit the order cancellation first, then trigger the refund asynchronously via domain events or a Transactional Outbox with a compensating action if the external call fails—see the [domain events and async processing example](/en/posts/ddd-domain-events-and-async-processing/).
2. **Mutable state inside singleton domain services**: Spring beans are singletons by default. Declaring a `var` property on a domain service causes concurrent threads to overwrite each other's intermediate calculation state. Keep domain services strictly stateless and hold intermediate values in local variables.
3. **Application services injecting each other**: Reusing logic by injecting one application service into another invites circular dependencies and unpredictable transaction propagation. Move any shared business rule down into an aggregate method or a stateless domain service instead.

- [ ] Confirm no `@Transactional` application method makes synchronous external HTTP calls that hold database connections open.
- [ ] Verify every domain service is strictly stateless with no mutable (`var`) properties shared across requests.
- [ ] Move shared rules into aggregates or domain services instead of letting application services inject one another.
- [ ] Test role-based authorization (`@PreAuthorize`), ownership policy (`CancelPolicy`), and aggregate state rules (`verifyNotYetShipped()`) independently.

{% linkpreview "https://docs.spring.io/spring-framework/reference/data-access/transaction/declarative/annotations.html" %}
