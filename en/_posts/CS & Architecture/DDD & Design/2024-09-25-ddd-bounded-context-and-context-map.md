---
title: "Drawing bounded contexts and mapping their integrations"
description: "Define bounded contexts for a shop, compare REST and messaging, and use context maps, open host services, and an anti-corruption layer in Kotlin."
date: 2024-09-25 12:00:00 +0900
tags: [ddd, architecture, spring-boot, rest-api]
alt_url: /posts/ddd-bounded-context-and-context-map/
mermaid: true
image:
  path: /assets/images/2024-09-01/ddd-book.png
  alt: Cover of Getting Started with Domain-Driven Development by Choi Beom-gyun
---

> A catalog product and an order line refer to the same underlying item, but they answer different questions. In these notes on Chapter 9 of *Getting Started with Domain-Driven Development*, I use that distinction to draw bounded contexts and decide how their models should meet.

> The examples use **Kotlin 1.9, Java 21, Spring Boot 3.x, and Spring Data JPA with Hibernate 6**. The REST adapter uses Spring's `RestClient`, available with Spring Boot 3.2 and later.
{: .prompt-info }

## Let the meaning of a term change at a boundary

In the early days of an e-commerce project, creating one `Member` entity and one `Product` entity and sharing them everywhere feels fast and tidy. As the business grows, however, the same noun takes on completely different meanings and lifecycles in each subdomain:

- **Product**: In catalog it means display title, images, and options (`Product`); in orders it means a frozen purchase-price snapshot (`OrderLine`); in inventory it tracks available stock; in shipping it means parcel weight and tracking metadata.
- **Member**: Authentication works with credentials and roles (`Member`); orders record who placed the purchase (`Orderer`); reviews care about a display handle (`Writer`).

Cramming all of those responsibilities into a single universal JPA entity produces a bloated class where every team edits the same table. In Hibernate, unrelated lazy associations get dragged into queries, and changing an invariant for shipping or reviews can accidentally break checkout.

A **bounded context** defines the explicit boundary within which a domain model and its ubiquitous language keep one consistent meaning. Ideally a bounded context maps 1:1 to a subdomain, though in real organizations team boundaries or legacy schemas often lead to 1:N or N:1 groupings. Start by identifying which rules and lifecycles evolve together, who owns them, and how neighboring contexts need to consume their data.

## Keep ownership visible in a modular application

Separating bounded contexts lets each context choose the internal architecture and persistence stack that fits its workload. A rule-heavy order context (`com.example.shop.order.domain`) can enforce invariants with DDD aggregates and Spring Data JPA, while a search-heavy catalog read context can stay lightweight with CQRS projections or MyBatis. You do not need separate microservices to get this benefit: a **modular monolith** enforces package boundaries and model ownership inside one deployment, letting you refine contracts long before taking on network hops and distributed-deployment overhead.

In the example below, the order context defines its own `Orderer` value object holding only `MemberId` and a snapshot of the buyer's name instead of referencing the `Member` entity directly. That keeps the order model insulated from authentication or profile changes—see [aggregate references by ID](/en/posts/ddd-aggregate-root-and-id-reference/) for how ID references protect root boundaries.

```kotlin
// com/example/shop/order/domain/Orderer.kt
package com.example.shop.order.domain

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

    @Column(name = "orderer_name", nullable = false)
    val name: String,
)
```

```mermaid
flowchart TD
    M["Membership (Member)"] -->|"Look up member"| O["Orders (Order / Orderer)"]
    C["Catalog (Product)"] -->|"Read price and state"| O
    R["Recommendations (OHS)"] -->|"REST response"| A["Anti-corruption layer (ACL)"]
    A -->|"Map to ProductId"| C
    O -.->|"Order completed event"| C
```

## Choose an integration by when the answer is needed

Bounded contexts integrate in two main ways: **direct (synchronous) integration** over REST/gRPC, and **indirect (asynchronous) integration** through a message broker. The choice comes down to whether the caller needs an up-to-the-second answer during the request or needs failure isolation when the downstream system slows down.

| Concern | Direct REST integration | Indirect integration through messages |
| :--- | :--- | :--- |
| Contract | Depends on the endpoint and response | Depends on the broker and message schema |
| Visibility | Can query the upstream state during the request | Downstream state can lag behind the event |
| Failures | Latency or an error can propagate to the caller | A broker can buffer work while a consumer recovers |
| Common use | Immediate lookups and validation | State notifications and recommendation or analytics refreshes |

When the catalog page needs live product recommendations, the catalog domain declares `ProductRecommendationService` in its own terms, and an infrastructure adapter calls the external service with Spring Boot 3.2's `RestClient`, translating external item codes into local `ProductId` values.

```kotlin
// com/example/shop/catalog/domain/ProductRecommendationService.kt
package com.example.shop.catalog.domain

interface ProductRecommendationService {
    fun getRecommendationsOf(productId: ProductId): List<ProductId>
}
```

```kotlin
// com/example/shop/catalog/infra/RecSystemClient.kt
package com.example.shop.catalog.infra

import com.example.shop.catalog.domain.ProductId
import com.example.shop.catalog.domain.ProductRecommendationService
import org.springframework.core.ParameterizedTypeReference
import org.springframework.http.client.JdkClientHttpRequestFactory
import org.springframework.stereotype.Component
import org.springframework.web.client.RestClient
import java.net.http.HttpClient
import java.time.Duration

@Component
class RecSystemClient(
    builder: RestClient.Builder,
) : ProductRecommendationService {

    private val restClient: RestClient = builder
        .baseUrl("https://rec.internal.example.com")
        .requestFactory(
            JdkClientHttpRequestFactory(
                HttpClient.newBuilder()
                    .connectTimeout(Duration.ofSeconds(1))
                    .build()
            ).apply {
                setReadTimeout(Duration.ofSeconds(2))
            }
        )
        .build()

    override fun getRecommendationsOf(productId: ProductId): List<ProductId> {
        val items = restClient.get()
            .uri("/api/v1/recommendations/{id}", productId.id)
            .retrieve()
            .body(object : ParameterizedTypeReference<List<RecItemResponse>>() {})
            ?: emptyList()

        return items.map { ProductId(it.itemCode) }
    }
}

data class RecItemResponse(
    val itemCode: String,
    val score: Double,
)
```

Under the hood, `RestClient` opens connections through the configured `ClientHttpRequestFactory`, deserializes responses through its `HttpMessageConverter` chain, and checks status codes via `ResponseErrorHandler` (throwing exceptions on 4xx/5xx when using `retrieve()`). Relying on default client factories without explicit timeouts risks exhausting servlet threads when an upstream stalls, so setting explicit connect (1s) and read (2s) timeouts is mandatory. The `?: emptyList()` guard handles an empty response body, while timeouts and HTTP failures still need an explicit fallback or circuit-breaker policy. [Spring REST clients](https://docs.spring.io/spring-framework/reference/integration/rest-clients.html)

## Map upstream and downstream relationships

A **context map** visualizes dependency directions and integration contracts across bounded contexts. The context supplying data or services is **upstream**, and the consumer is **downstream**. Selecting a relationship pattern reflects team dynamics and ownership as much as network protocols:

| Pattern | Relationship | Trade-off |
| :--- | :--- | :--- |
| Open host service (OHS) | An upstream provides a common contract to several downstreams | Consumers integrate predictably, while upstream must maintain backward compatibility |
| Anti-corruption layer (ACL) | A downstream translates the upstream model at its boundary | Shields local domain from outside vocabulary, at the cost of extra mapping and test code |
| Shared kernel | Teams jointly own a small common model | Removes duplicate value types, but any change requires cross-team coordination and synchronized release |
| Separate ways | Contexts avoid integration | Zero coupling and fast independent delivery, accepting duplicated features or manual handoffs |

`RecSystemClient` is a textbook **ACL**: it translates the upstream `itemCode` field inside `RecItemResponse` into the catalog's `ProductId`, ensuring external API renames stop at the adapter boundary instead of leaking into services and controllers. Conversely, keep any **shared kernel** strictly limited to stable, low-churn value primitives such as `Money` in `com.example.shop.common.model`; sharing mutable entities across teams turns every schema change into a release bottleneck. Do not overlook **separate ways** either: for low-overlap back-office tools or one-off reporting utilities, accepting minor duplication or a manual export is often cheaper than maintaining a live cross-team API contract.

```kotlin
// com/example/shop/common/model/Money.kt
package com.example.shop.common.model

data class Money(val value: Int) {
    operator fun plus(other: Money): Money = Money(value + other.value)
    operator fun times(multiplier: Int): Money = Money(value * multiplier)
}
```

## Check failure isolation before splitting deployment

Three operational traps show up repeatedly when teams adopt bounded contexts:

1. **Premature microservice extraction (when not to split deployments)**: A bounded context is a logical model boundary, not an automatic mandate for a separate deployable service. Splitting into microservices before team ownership, CI/CD, and distributed tracing are mature trades in-process method calls for network latency, partial failures, and distributed-transaction headaches. Prove the boundary inside a modular monolith first.
2. **Leaking external DTOs without an ACL**: Passing `RecItemResponse` directly into domain services or controllers couples your entire downstream context to upstream field renames and schema quirks.
3. **Cascading failures on synchronous optional calls**: Calling a secondary feature like recommendations synchronously during a core product detail page request can take down product views whenever the recommendation service slows down.

> When calling an optional bounded context synchronously, pair short connect/read timeouts with a graceful fallback (such as an empty recommendation list) and a circuit breaker so core domain availability stays protected.
{: .prompt-warning }

- [ ] Validate vocabulary, model ownership, and integration contracts inside modular monolith packages before splitting into separate services.
- [ ] Keep external response DTOs (`RecItemResponse`) confined to the ACL adapter and test translation against extra or missing upstream fields.
- [ ] Inject timeouts and 5xx errors against optional synchronous dependencies to verify the core product page still renders cleanly.
- [ ] Restrict any shared kernel to stable primitives like `Money`, and document acceptable freshness lag for asynchronous integrations.

{% linkpreview "https://martinfowler.com/bliki/BoundedContext.html" %}
