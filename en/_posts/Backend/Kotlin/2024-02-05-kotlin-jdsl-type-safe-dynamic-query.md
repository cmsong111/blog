---
title: "Type-safe dynamic JPA queries with Kotlin JDSL 3 and Spring Data"
description: "Write type-safe dynamic JPA queries in Kotlin JDSL 3.x without QueryDSL kapt code generation, how JPQL rendering works, and when to choose other tools."
date: 2024-02-05 10:00:00 +0900
tags: [kotlin, jpa, spring-boot, database]
alt_url: /posts/kotlin-jdsl-type-safe-dynamic-query/
mermaid: true
---

> When building a book search API with optional filter parameters, I didn't want fragile JPQL string concatenation or QueryDSL's kapt code-generation overhead. I adopted Kotlin JDSL 3.x instead, which builds type-safe JPQL directly from Kotlin property references. This post walks through the setup, dynamic query implementation, internal rendering flow, and where other tools fit better.

> Tested with **Kotlin JDSL 3.3.1, Spring Boot 3.2.2, Kotlin 1.9.22, Hibernate ORM 6.4, and Java 17**. Kotlin JDSL 3.0.0 shipped in October 2023 with completely new packages and APIs compared to 2.x.
{: .prompt-info }

## Why Kotlin JDSL 3

In a semester book-rental project, I needed a search endpoint that combined optional filters for title, author name, minimum price, and publication date. Every filter was optional, so encoding every combination into Spring Data derived query method names was out of the question.

My first attempt stitched JPQL strings together with `StringBuilder`. As soon as I renamed an entity field, the project compiled cleanly and blew up at runtime with a query syntax error. QueryDSL was my next candidate, but generating Q-classes in Kotlin requires `kapt`. Because `kapt` generates Java stubs from every Kotlin source file before running Java annotation processors, it slows down incremental Gradle builds and sometimes leaves stale Q-classes behind after refactoring. Kotlin's official documentation already puts `kapt` in maintenance mode, so adding it to a new Kotlin project felt like taking on unnecessary build friction. Kotlin JDSL 3 solved both problems by using standard Kotlin property references (`KProperty1`) like `Book::title` with zero generated sources.

| Approach | Type safety | Code generation | Kotlin ergonomics | Best fit |
| :--- | :--- | :--- | :--- | :--- |
| String JPQL | None | None | Fair | Fixed, simple queries |
| JPA Criteria API | High (with metamodel) | Metamodel generation | Low (verbose) | Environments restricted to standard JPA APIs |
| QueryDSL | High | Q-classes (`kapt`) | Fair | Mixed Java/Kotlin codebases with existing QueryDSL |
| Kotlin JDSL 3.x | High | None | High | Kotlin-only projects needing dynamic queries |

## Project setup

To integrate Kotlin JDSL 3 with Spring Data JPA, add three dependencies that share the same release version: `jpql-dsl` supplies the Kotlin query builder DSL, `jpql-render` serializes query models into JPQL strings and parameter maps, and `spring-data-jpa-support` integrates the renderer with Spring Data repositories. Your JPA entities should be plain `class` definitions configured with the `all-open` and `no-arg` compiler plugins, as covered in [my post on Kotlin JPA entity design](/en/posts/kotlin-jpa-entity-design-allopen-noarg/).

```kotlin
// build.gradle.kts (dependencies excerpt)
dependencies {
    implementation("org.springframework.boot:spring-boot-starter-data-jpa")
    implementation("com.linecorp.kotlin-jdsl:jpql-dsl:3.3.1")
    implementation("com.linecorp.kotlin-jdsl:jpql-render:3.3.1")
    implementation("com.linecorp.kotlin-jdsl:spring-data-jpa-support:3.3.1")
}
```

Auto-configuration in `spring-data-jpa-support` registers the `JpqlRenderContext` bean automatically. Once your repository interface extends `KotlinJdslJpqlExecutor`, Spring Data wires the executor fragment implementation for you, giving you `findAll`, `findPage`, `findSlice`, `update`, and `delete` methods directly on the repository.

## Building a dynamic search query

The cleanest feature for dynamic filters is that `whereAnd(vararg predicates: Predicatable?)` filters out `null` predicates automatically and joins the remaining ones with `AND`. Grouping optional request parameters into a `BookSearchCondition` data class also keeps controller bindings decoupled from repository predicates. You turn each optional field into a predicate with `?.let`, and any missing filter simply evaluates to `null` and drops out of the generated `WHERE` clause without manual `if` branches or mutable lists.

```kotlin
// src/main/kotlin/com/example/library/book/BookRepository.kt
package com.example.library.book

import com.linecorp.kotlinjdsl.support.spring.data.jpa.repository.KotlinJdslJpqlExecutor
import org.springframework.data.jpa.repository.JpaRepository

interface BookRepository : JpaRepository<Book, Long>, KotlinJdslJpqlExecutor
```

```kotlin
// src/main/kotlin/com/example/library/book/BookSearchService.kt
package com.example.library.book

import java.time.LocalDate
import org.springframework.data.domain.Page
import org.springframework.data.domain.Pageable
import org.springframework.stereotype.Service
import org.springframework.transaction.annotation.Transactional

data class BookSearchCondition(
    val title: String? = null,
    val authorName: String? = null,
    val minPrice: Int? = null,
    val publishedFrom: LocalDate? = null,
)

@Service
@Transactional(readOnly = true)
class BookSearchService(
    private val bookRepository: BookRepository,
) {
    fun search(condition: BookSearchCondition, pageable: Pageable): Page<Book> =
        bookRepository.findPage(pageable) {
            select(
                entity(Book::class),
            ).from(
                entity(Book::class),
            ).whereAnd(
                condition.title?.takeIf { it.isNotBlank() }?.let { path(Book::title).like("%$it%") },
                condition.authorName?.let { path(Book::author)(Author::name).eq(it) },
                condition.minPrice?.let { path(Book::price).ge(it) },
                condition.publishedFrom?.let { path(Book::publishedAt).ge(it) },
            ).orderBy(
                path(Book::id).desc(),
            )
        }.map { requireNotNull(it) }
}
```

`path(Book::author)(Author::name)` traverses an association property through Kotlin's `invoke` operator overloading—the equivalent of `Book.author.name` in JPQL. For the title filter, `takeIf { it.isNotBlank() }` turns whitespace-only input into `null` so a query like `"   "` doesn't produce `LIKE '%   %'` and return zero rows unexpectedly. Adding `orderBy(path(Book::id).desc())` also keeps pagination deterministic across page transitions when multiple books share the same price or publication date.

Because JPQL projections can return nullable values in general, `findPage()` returns `Page<T?>`; mapping each element through `requireNotNull` keeps the service's return type non-null when selecting a full entity. Renaming any entity property now updates the query automatically during IDE refactoring, and passing a mismatched value type (such as comparing `Book::price` against a `String`) fails at compile time.

## How JPQL rendering works under the hood

Kotlin JDSL 2.x built queries on top of the JPA Criteria API, which meant dealing with Criteria's verbose object graph and subtle differences between JPA providers. Version 3.x replaced that layer completely: the DSL constructs an immutable query model and **renders it into a standard JPQL string**. That makes it work identically across any JPQL-compliant provider, whether Hibernate or EclipseLink, and lets you inspect or extend the exact JPQL output through custom serializers registered in `JpqlRenderContext`.

```mermaid
flowchart TD
    A["Execute jpql DSL lambda"] --> B["Build immutable SelectQuery model"]
    B --> C["JpqlRenderer + RenderContext"]
    C --> D["JPQL string + parameter map"]
    D --> E["EntityManager.createQuery execution"]
```

Inside the lambda, calls like `select`, `from`, and `whereAnd` only assemble an immutable AST of query elements—they don't touch `EntityManager` or open a database connection during DSL evaluation. `JpqlRenderer` then walks that tree using serializers registered in `JpqlRenderContext`, producing a parameterized query such as `SELECT Book FROM Book AS Book WHERE Book.title LIKE :param1` alongside a map of named bind parameters. Because user input is always bound as named parameters rather than concatenated into the string, you avoid JPQL injection by default, and unit tests can render a query against `JpqlRenderContext()` directly to assert the generated JPQL string without booting Hibernate.

When you call `findPage()`, expect two queries in your SQL log: the data query plus a separate `COUNT` query for total elements. If you're building infinite scroll or a "load more" button and don't need a total count, switch to `findSlice()`—it fetches `pageSize + 1` rows to determine `hasNext` while skipping the `COUNT` query altogether.

## Caveats and when not to use it

> Watch out for three common traps. First, if every predicate passed to `whereAnd()` is `null`, the clause resolves to `1 = 1` and scans the entire table—enforce at least one filter or a default date range on public search endpoints. Second, passing raw user input into `like` lets `%` and `_` act as wildcards, so escape those characters (for example, prefixing them with `\`) before wrapping in `%...%` and pass the matching `escape` character to `like`. Third, never combine `findPage()` with a `@OneToMany` collection fetch join: Hibernate logs `firstResult/maxResults specified with collection fetch; applying in memory`, drops SQL `LIMIT`/`OFFSET`, and loads every matching row into JVM heap to paginate in memory.
{: .prompt-warning }

Kotlin JDSL isn't the right tool for every query. For fixed, static lookups with one or two parameters, a Spring Data derived method name or `@Query` annotation is shorter and easier to scan at a glance. For reporting or analytics queries that rely on window functions, CTEs, or database-specific functions, you've outgrown JPQL—use native SQL or a SQL-first library like jOOQ instead. And if your repository layer is shared across Java and Kotlin modules, QueryDSL is often easier for the whole team to maintain than a Kotlin-only DSL, because Java callers can use generated Q-types directly without switching to Kotlin syntax.

## Checklist

- [ ] Keep `jpql-dsl`, `jpql-render`, and `spring-data-jpa-support` pinned to the exact same version.
- [ ] Convert optional filters with `?.let` so absent conditions pass `null` to `whereAnd()`.
- [ ] Guard against empty search conditions so a blank request can't trigger an unbounded full-table scan.
- [ ] Escape `%` and `_` in user-supplied `like` patterns and pass the matching `escape` character.
- [ ] Keep window functions, CTEs, and vendor-specific SQL out of JDSL by routing them to native SQL or jOOQ.

{% linkpreview "https://kotlin-jdsl.gitbook.io/docs" %}
{% linkpreview "https://github.com/line/kotlin-jdsl" %}
