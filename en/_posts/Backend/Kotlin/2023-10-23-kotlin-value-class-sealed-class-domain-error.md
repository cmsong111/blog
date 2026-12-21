---
title: "Kotlin value classes and sealed interfaces for domain modeling"
description: "How Kotlin value class boxing and name mangling work, modeling business failures with sealed interfaces vs. Result, and handling Spring and Jackson boundaries."
date: 2023-10-23 10:00:00 +0900
tags: [kotlin, ddd, architecture, json]
alt_url: /posts/kotlin-value-class-sealed-class-domain-error/
mermaid: true
---

> Swapping two `Long` arguments by accident and throwing generic exceptions for every business failure created subtle bugs in a course enrollment service. I introduced Kotlin `value class` and `sealed interface` to make those mistakes unrepresentable at compile time. This post covers boxing rules, name mangling, how `sealed interface` compares to `Result`, and the friction points at Spring and Jackson boundaries.

> Tested with **Kotlin 1.9.10, Spring Boot 3.1.4, jackson-module-kotlin 2.15 (Spring Boot managed), and Java 17**.
{: .prompt-info }

## Background

In a study project's course enrollment module, I accidentally swapped the arguments in `enroll(memberId: Long, courseId: Long)`. Because both parameters were plain `Long` values, the compiler stayed silent. Worse, the test fixture IDs happened to overlap, so the bug slipped past my first round of tests.

Error handling had a similar problem. The service threw `IllegalStateException` for every domain failure—"course full," "already enrolled," and "outside enrollment window." Nothing in the method signature told callers which failures could happen, and the controller ended up parsing exception message strings just to pick an HTTP status code.

In [my post on Kotlin JPA entity design](/en/posts/kotlin-jpa-entity-design-allopen-noarg/), I covered keeping JPA entities as plain `class` definitions. This time, the focus is on tightening the **value types and return types** flowing in and out of domain logic.

## How value class boxing and name mangling work

A `@JvmInline value class MemberId(val value: Long)` wraps a single read-only property and acts as a distinct type at compile time, while the Kotlin compiler unboxes it down to a raw `long` in bytecode wherever possible. Under the hood, the compiler generates static helper methods such as `constructor-impl`, `box-impl`, and `unbox-impl` so validation runs without allocating a wrapper object on the common path. You get compile-time type safety without paying for an extra heap allocation on every call.

Unboxing isn't guaranteed everywhere, though. Just like `Int` boxes into `java.lang.Integer` when an object reference is required, the Kotlin specification says a `value class` is **boxed into a wrapper object** whenever it is used as:

- A generic type argument (`List<MemberId>`, `Map<MemberId, Course>`)
- An interface type that the value class implements
- A nullable type (`MemberId?`) when wrapping a primitive like `Long`

The second detail that catches teams off guard is **name mangling**. In bytecode, `fun enroll(memberId: MemberId, courseId: CourseId)` and `fun enroll(memberId: Long, courseId: Long)` would collide into the same JVM method descriptor (`(JJ)L...;`). To prevent that collision, the compiler appends a short hash suffix to functions that accept a value class, turning `enroll` into something like `enroll-AbC12de`. Any Java caller or reflection-based framework looking up `enroll` by its Kotlin name will fail to find it.

```mermaid
flowchart TD
    A["Kotlin source: MemberId type"] --> B{"Usage site"}
    B -->|"Regular parameter or field"| C["Unboxed to primitive long"]
    B -->|"Generic, interface, or nullable"| D["Boxed as MemberId wrapper"]
    C --> E["Method name mangled with hash"]
```

## Modeling business failures with sealed interface

For expected domain failures, I replaced exceptions with a closed `sealed interface` hierarchy. I chose `sealed interface` over `sealed class` because subtypes stay flexible—they don't inherit a base constructor, can use `data object` for stateless cases, and can even implement another sealed hierarchy if a failure belongs to multiple flows. Because all direct subtypes must live in the same package and module, the compiler knows every possible branch. Since Kotlin 1.7, exhaustive checking applies to `when` **statements** as well as expressions—so adding a new failure case immediately breaks the build everywhere that doesn't handle it.

Putting `require(value > 0)` inside `MemberId`'s `init` block also pushes input validation to the type boundary. Once a caller holds a `MemberId`, downstream domain services don't have to repeat defensive positive-ID checks.

```kotlin
// src/main/kotlin/com/example/course/domain/EnrollmentResult.kt
package com.example.course.domain

@JvmInline
value class MemberId(val value: Long) {
    init {
        require(value > 0) { "MemberId must be positive: $value" }
    }
}

@JvmInline
value class CourseId(val value: Long)

sealed interface EnrollmentResult {
    data class Success(val enrollmentId: Long) : EnrollmentResult

    sealed interface Failure : EnrollmentResult {
        data class CapacityExceeded(val capacity: Int) : Failure
        data class AlreadyEnrolled(val memberId: MemberId) : Failure
        data object OutOfPeriod : Failure
    }
}
```

```kotlin
// src/main/kotlin/com/example/course/application/EnrollmentService.kt
package com.example.course.application

import com.example.course.domain.CourseId
import com.example.course.domain.EnrollmentResult
import com.example.course.domain.EnrollmentResult.Failure
import com.example.course.domain.MemberId

class EnrollmentService(
    private val enrolledMembers: MutableSet<Long> = mutableSetOf(),
    private val capacity: Int = 30,
    private val isOpen: () -> Boolean = { true },
) {
    fun enroll(memberId: MemberId, courseId: CourseId): EnrollmentResult = when {
        !isOpen() -> Failure.OutOfPeriod
        memberId.value in enrolledMembers -> Failure.AlreadyEnrolled(memberId)
        enrolledMembers.size >= capacity -> Failure.CapacityExceeded(capacity)
        else -> {
            enrolledMembers += memberId.value
            EnrollmentResult.Success(enrollmentId = courseId.value * 1_000 + enrolledMembers.size)
        }
    }
}

fun EnrollmentResult.toHttpStatus(): Int = when (this) {
    is EnrollmentResult.Success -> 201
    is Failure.CapacityExceeded -> 409
    is Failure.AlreadyEnrolled -> 409
    Failure.OutOfPeriod -> 400
}
```

`data object`, stabilized in Kotlin 1.9.0, gives singleton failure cases like `OutOfPeriod` a clean `toString()` instead of an object hash, along with consistent `equals()` and `hashCode()` semantics across deserialization or reflection. With `MemberId` and `CourseId` in place, calling `enroll(courseId, memberId)` fails to compile immediately, and `toHttpStatus()` stays synchronized with every new `Failure` subtype the moment you add it.

## Comparing exceptions, Result, and sealed interfaces

| Mechanism | Failure representation | Compiler check | Best fit |
| :--- | :--- | :--- | :--- |
| Exceptions (`throw`) | Hidden from signature | None | Unrecoverable errors and programming bugs |
| `kotlin.Result<T>` | Fixed to `Throwable` | Success / failure only | Wrapping an external call that throws |
| `sealed interface` | Typed data classes per case | Exhaustive `when` | Expected business failures callers must branch on |

`kotlin.Result<T>` only stores a `Throwable` on the failure path, so carrying structured payload data—like the current capacity on `CapacityExceeded`—still forces you back into custom exception classes and loses exhaustive `when` checking at the call site. On top of that, `runCatching` catches every `Throwable`, which can swallow coroutine `CancellationException` and break structured cancellation if you aren't careful.

It's just as important to draw a clear line for **when not to use them**. Wrapping unrecoverable infrastructure failures like database connection drops or null-pointer bugs in a sealed result only clutters every caller with branches that can't actually recover. Keep expected, caller-recoverable domain outcomes (which map cleanly to HTTP `400` or `409` responses) in `sealed interface`, and leave unexpected faults as exceptions handled centrally in `@RestControllerAdvice`. The same rule applies to `value class`: wrapping arbitrary counters or plain numbers with no validation or mix-up risk adds boilerplate for zero gain. Reserve `value class` for **identifiers that must not be swapped** and **domain values with invariants**.

## Handling Spring and Jackson boundaries

Inside the domain layer, both features worked cleanly. The friction showed up right at the framework edges. My solution was to keep `@PathVariable` parameters, `@RequestBody` DTOs, response payloads, and JPA entity fields as raw primitives (`Long` or `String`). Execution converts inputs into `MemberId(request.memberId)` right at the application service entry point and unwraps `.value` when mapping back out to DTOs or entities. That boundary also keeps JPA mapping simple, since you don't have to fight Hibernate's proxy or identifier-type assumptions for inline classes.

> Be careful exposing value classes directly to frameworks. Because methods taking a `value class` have mangled names, Spring Framework 6.0 controller handlers, `@Transactional` proxies, and Java-based library callbacks can fail to invoke them as expected via reflection. Jackson serialization of `value class` and `sealed` hierarchies also varies across `jackson-module-kotlin` versions, so lock down the exact JSON wire format with tests before exposing them in DTOs. If you genuinely need to serialize a sealed hierarchy, declare `@JsonTypeInfo` with an explicit discriminator property so deserialization can resolve the subtype.
{: .prompt-warning }

If Java code needs to call a Kotlin function that accepts a `value class`, you can attach `@JvmName("enrollByIds")` to replace the mangled name with a stable JVM symbol. Because doing so shifts JVM signature-collision management onto you whenever overloads share the same erased primitive types, I limit `@JvmName` to deliberate Java-interop boundaries rather than applying it across internal domain services.

## Checklist

- [ ] Apply `@JvmInline value class` only to identifiers that shouldn't be mixed up (`MemberId`, `CourseId`) or values with real validation rules.
- [ ] Avoid placing value classes in collections, nullable positions, or behind interfaces on allocation-sensitive paths.
- [ ] Model expected business failures as a `sealed interface` and leave unrecoverable infrastructure faults as exceptions.
- [ ] Keep `when` blocks free of catch-all `else` branches so the compiler flags unhandled failure subtypes.
- [ ] Convert to and from primitives at controller, DTO, and JPA entity boundaries, and pin the JSON format with tests.

{% linkpreview "https://kotlinlang.org/docs/inline-classes.html" %}
{% linkpreview "https://kotlinlang.org/docs/sealed-classes.html" %}
