---
title: "Designing a Spring Boot board with three layers and CQRS"
description: "Turn a backend challenge brief into domain boundaries, read and write services, JPA auditing, and environment profiles for a Spring Boot board."
date: 2024-08-01 12:00:00 +0000
tags: [spring-boot, kotlin, architecture, backend]
alt_url: /posts/Wanted-be-challenge-8-start/
mermaid: true
image:
  path: /assets/images/2024-08-01/wanted-challenge-banner.jpg
  alt: "Wanted Backend Challenge banner for the board architecture"
---

> I turned a bulletin-board assignment into a Spring Boot service with domain-oriented packages and separate read and write services. Those boundaries kept the database shared while making auditing, event publication, and deployment behavior explicit.

> The project uses **Java 21, Kotlin 1.9.25, Spring Boot 3.5.16, PostgreSQL 17, Redis 8, and Spring AI 1.1.8**.
{: .prompt-info }

## Turning the brief into domain boundaries

The Wanted Pre-onboarding Backend Challenge asked for a bulletin board with accounts, authentication, posts, comments, image attachments, view counts, and notifications. I also added a writing-tone analyzer powered by Spring AI so the project would exercise external LLM calls alongside traditional CRUD. Before writing controllers or entities, I grouped every requirement into six domains based on the state each owns and the failure modes it can introduce.

| Domain | Required behavior | Design constraint |
| :--- | :--- | :--- |
| Account and authentication | Registration, login, token refresh | Validate input and give authors and administrators distinct permissions |
| Post, comment, and tag | CRUD, tags, search, and sorting | Limit titles to 200 characters and bodies to 1,000, soft-delete records, and warn on day nine before the ten-day editing limit |
| Image upload | Attach several images | Enforce the 15 MB limit and validate formats at the boundary |
| View count | Count reads of the detail endpoint | Reserve counts in Redis to limit duplicate writes |
| Notification | Report comments, likes, and edit deadlines | Let domain events trigger notifications without a synchronous dependency from the board |
| Writing tone | Analyze posts and generate draft rewrites | Keep Spring AI and Google GenAI calls outside database transactions |

Separating those six domains upfront made cross-cutting trade-offs visible early. For example, image uploads and AI tone analysis both depend on remote HTTP services that can stall or fail, so neither belongs inside a database transaction that writes board rows. Notifications react to comments, likes, and edit-deadline schedules, so publishing domain events keeps the article service unaware of delivery channels.

To keep those boundaries intact as the codebase grew, I combined Kotest, MockK, Fixture Monkey, and ArchUnit. Unit tests cover domain invariants, Fixture Monkey supplies varied inputs without verbose builders, and ArchUnit checks package direction so presentation types don't leak into domain code. I also configured OpenAPI (Swagger) to mark endpoints with `SecurityRequirement` metadata and expose the latest Git commit hash, making it straightforward to match an API behavior to the exact deployed revision.

## Three layers with separate reads and writes

The top-level packages follow the six domains rather than technical layers. Inside each domain, `presentation` owns HTTP request/response contracts, `application` coordinates use cases and transaction boundaries, and `domain` holds entities, repositories, validators, and domain events. Only `writing/tone` adds an `infrastructure` package, because it wraps an external Google GenAI client that needs explicit isolation from domain rules.

```text
org.project.portfolio
├── article          # presentation / application(Command·Query·scheduler) / domain(event·validator)
├── auth / user / notification
├── writing/tone     # presentation / application / domain / infrastructure
├── common           # aop / domain / presentation / storage / utils
└── config           # Security, JWT, JPA Auditing, Redis, Async, Swagger
```

For the application layer, I compared three common patterns: one service per domain (actor-based), lightweight CQRS on a shared database, and full CQRS with separate read and write data stores.

| Design | Transaction boundary | Read behavior | Cost |
| :--- | :--- | :--- | :--- |
| One service per domain | Readers and writers live in the same class | Each method needs the appropriate transaction | Few classes |
| Separate command and query services | Each class owns one transaction policy | A query service can default to `readOnly = true` | More service classes and clear boundaries |
| Separate read store and write store | Each side has its own persistence path | A dedicated read model can serve projections | Synchronization and eventual consistency |

I chose lightweight CQRS on a single PostgreSQL database, splitting core domains into `ArticleCommandService` and `ArticleQueryService` (and the same for comments and users). Read paths in a board spend most of their work assembling DTOs, batching authors, and paginating comments, while write paths validate invariants, talk to storage, and emit events. Keeping both paths in one service class invites accidental writable transactions on read methods and bloats constructor dependencies. Full CQRS with separate stores, on the other hand, would introduce projection lag, backfill logic, and operational overhead that this project's scale doesn't justify.

```mermaid
flowchart TD
    Client["Client request"] --> Pres["Presentation (Controller)"]
    Pres -->|"Write"| Cmd["Command transaction"]
    Pres -->|"Read"| Qry["Read-only query"]
    Cmd --> Dom["Domain (Entity / Repository)"]
    Qry --> Dom
    Dom --> Infra["PostgreSQL 17 & Redis 8"]
```

Putting `@Transactional(readOnly = true)` at the class level on every `QueryService` makes intent explicit and lets Hibernate skip dirty-checking snapshots on read sessions. It also leaves a clean seam if the service ever needs read-replica routing later. Still, I didn't split every package mechanically: smaller domains whose reads and writes share the same dependencies stay in a single service so the codebase doesn't drown in boilerplate classes. See [the article and comment CQRS implementation](/en/posts/wanted-be-challenge-article-comment-cqrs/) for how the read side handles batching and pagination.

## Sharing audit columns and publishing events

Every persistent entity needs creation and update timestamps. I placed `createdAt` and `updatedAt` in a shared `BaseTimeEntity` annotated with `@MappedSuperclass` and `@EntityListeners(AuditingEntityListener::class)`. I picked `Instant` over `LocalDateTime` because `Instant` represents an unambiguous point on the UTC timeline and avoids server-timezone drift across local machines, CI runners, and production containers. Because Kotlin classes are `final` by default, I added `@MappedSuperclass` to the `allOpen` plugin configuration in `build.gradle.kts` so Hibernate can generate proxies reliably.

```kotlin
// src/main/kotlin/org/project/portfolio/common/domain/BaseTimeEntity.kt
package org.project.portfolio.common.domain

import jakarta.persistence.Column
import jakarta.persistence.EntityListeners
import jakarta.persistence.MappedSuperclass
import org.springframework.data.annotation.CreatedDate
import org.springframework.data.annotation.LastModifiedDate
import org.springframework.data.jpa.domain.support.AuditingEntityListener
import java.time.Instant

@MappedSuperclass
@EntityListeners(AuditingEntityListener::class)
abstract class BaseTimeEntity(
    @CreatedDate
    @Column(nullable = false, updatable = false)
    var createdAt: Instant = Instant.now(),
    @LastModifiedDate
    @Column(nullable = false)
    var updatedAt: Instant = Instant.now(),
)
```

I enabled JPA auditing in a dedicated `JpaAuditingConfiguration` class instead of placing `@EnableJpaAuditing` on the `@SpringBootApplication` main class. When `@EnableJpaAuditing` sits on the main class, slice tests like `@WebMvcTest` load that annotation without a JPA context and fail looking for a `jpaMappingContext` bean. Moving it to its own configuration class keeps web slice tests fast and isolated.

```kotlin
// src/main/kotlin/org/project/portfolio/config/JpaAuditingConfiguration.kt
package org.project.portfolio.config

import org.springframework.context.annotation.Configuration
import org.springframework.data.jpa.repository.config.EnableJpaAuditing

@Configuration
@EnableJpaAuditing
class JpaAuditingConfiguration
```

I also evaluated Spring Data's `AbstractAggregateRoot` for domain events and decided against it for two practical reasons. First, `@DomainEvents` fires only when you explicitly invoke a Spring Data repository method such as `save()` or `delete()`. In JPA, many updates happen through Hibernate dirty checking inside a `@Transactional` method without an explicit `save()` call, which causes registered events to vanish silently. Second, Kotlin supports single class inheritance, so an entity can't extend both `BaseTimeEntity` and `AbstractAggregateRoot`. Publishing events explicitly via `ApplicationEventPublisher` inside each `CommandService` avoids both traps and keeps event emission visible at the use-case boundary.

## Profiles and runtime defaults

I split runtime settings across profiles so local development stays fast while production defaults protect availability and observability.

- **Local and Test profiles.** Both run against an in-memory H2 database with `MODE=PostgreSQL` for quick feedback during unit and API tests. Because H2's compatibility mode doesn't match PostgreSQL's indexing, locking, or query planner behavior, the repository also ships a `docker-compose.yml` running `postgres:17-alpine` and `redis:8-alpine` for integration checks.
- **Production profile.** Connection details for PostgreSQL 17 and Redis 8 come from environment variables. Spring Boot Actuator binds to a separate management port (`8081`) with liveness/readiness probes and ECS-formatted JSON logs, while Swagger UI stays disabled by default so internal API docs aren't exposed publicly.

```yaml
# src/main/resources/application.yml
spring:
  application:
    name: portfolio
  profiles:
    default: local
  threads:
    virtual:
      enabled: true
  lifecycle:
    timeout-per-shutdown-phase: 30s
  jpa:
    open-in-view: false
    properties:
      hibernate:
        default_batch_fetch_size: 100
  data:
    redis:
      host: localhost
      port: 6379
      database: 2
server:
  shutdown: graceful
```

Three defaults in `application.yml` directly shaped how the rest of the codebase was written:

- **Virtual threads (`enabled: true`).** On Java 21, blocking I/O against ImgBB or the Gemini API can tie up servlet platform threads quickly. Enabling virtual threads lets waiting requests park cheaply. Because Java 21 pins a carrier thread when blocking I/O occurs inside a `synchronized` block, I keep synchronized sections free of I/O and reach for `ReentrantLock` when mutual exclusion is needed.
- **Graceful shutdown (`graceful`, `30s`).** When a deployment sends `SIGTERM`, the embedded server stops accepting new requests and allows in-flight transactions up to 30 seconds to finish cleanly. The orchestrator's termination grace period must be at least as long as this window.
- **Open Session in View disabled (`open-in-view: false`).** Leaving OSIV enabled holds a HikariCP database connection open through JSON serialization, which starves the pool under load. Turning it off alongside `default_batch_fetch_size: 100` forces every `QueryService` to materialize lazy collections and assemble DTOs inside the read transaction, eliminating detached-proxy surprises at the controller layer.

> **Operational caveats before moving to production**
> - **H2 compatibility gaps:** H2 in PostgreSQL mode won't catch PostgreSQL-specific index, lock, or SQL dialect issues. Re-run database-sensitive integration tests against the Compose PostgreSQL 17 instance.
> - **Virtual thread pinning and OSIV:** Audit blocking I/O paths for `synchronized` blocks on Java 21, and make sure every controller response DTO is fully built inside the service transaction when `open-in-view: false` is active.
{: .prompt-warning }

## Checks for the first deployment

Before treating the project skeleton as production-ready, walk through these four checks:

- [ ] Exercise both a `QueryService` read and a `CommandService` write through Spring-managed beans, verifying `readOnly = true` on reads and `BaseTimeEntity` timestamp updates on writes.
- [ ] Run database integration tests against PostgreSQL 17 in Docker Compose—not just H2—especially where queries rely on locks, indexes, or PostgreSQL dialect features.
- [ ] Serialize list and detail responses with `open-in-view: false` enabled, confirming no `LazyInitializationException` occurs and Hibernate batches collection loads.
- [ ] Verify that Actuator health probes respond on management port `8081` and that Swagger UI stays disabled under the production profile.

{% linkpreview "https://docs.spring.io/spring-data/jpa/reference/repositories/core-domain-events.html" %}

{% linkpreview "https://github.com/dev-mentoring/template" %}

{% linkpreview "https://github.com/cmsong111/Wanted-PreOnBoarding-Backend-Challenge" %}
