---
title: "Migrating from JSR-305 to JSpecify for Java nullability"
description: "Why JSR-305 failed on JPMS and generics, and how JSpecify 1.0 integrates with Spring Framework 7, Kotlin 2.1+ strict mode, and NullAway CI gates."
date: 2026-11-12 09:00:00 +0900
tags: [java, jsr, spring, kotlin]
alt_url: /posts/jsr-305-to-jspecify-java-nullability/
mermaid: true
---

> JSR-305 stalled as a dormant specification and left Java with JPMS split-package conflicts and missing generic support. JSpecify 1.0 replaces that patchwork with four `TYPE_USE` annotations adopted across Spring Framework 7, Kotlin 2.1+, and NullAway.

> The examples and compiler behavior below target **JSpecify 1.0.0, Java 21, Spring Framework 7 (Spring Boot 4), Kotlin 2.1+, and NullAway 0.12+**.
{: .prompt-info }

`NullPointerException` remains one of the most frequent production failures in Java services because reference types are nullable by default. Kotlin solves this in its type system by separating `String` from `String?`, while Java relies on annotations and static analyzers to express the same contract. For nearly two decades, however, Java projects had no single answer to a basic question: which `@Nullable` should you import? Large codebases routinely mixed `javax.annotation.Nullable`, `org.jetbrains.annotations.Nullable`, and `org.springframework.lang.Nullable` in the same module, leaving IDEs, compilers, and static analyzers to disagree on what a signature actually meant.

---

## 1. Why JSR-305 stalled on JPMS and Java generics

Proposed through the JCP in 2006, **JSR-305 (Annotations for Software Defect Detection)** tried to standardize `javax.annotation.Nullable`, `javax.annotation.Nonnull`, and related defect-detection annotations. FindBugs popularized those types early on, and libraries like Guava pulled `com.google.code.findbugs:jsr305` onto countless classpaths as a transitive dependency. Yet JSR-305 never reached a Final Release and became **Dormant**. Relying on an unfinished specification created three structural problems that get worse as Java versions advance.

First, JSR-305 triggers **split-package conflicts under the Java Platform Module System (JPMS)** introduced in Java 9. The FindBugs artifact places its annotations inside `javax.annotation`, the exact package owned by the JDK's `java.xml.ws.annotation` module and the pre-Jakarta `javax.annotation-api` artifact (`@PostConstruct`, `@Resource`). As covered in [my note on JPMS](/en/posts/jsr-376-jpms-java-platform-module-system/), the module system forbids two named modules from exporting the same package. Builds that worked silently on the classpath suddenly fail module resolution or compilation when a library moves onto the module path.

Second, JSR-305 lacked a clean, standardized way to declare package-level non-null defaults, so ecosystems leaned heavily on **`@TypeQualifierDefault`**. Spring Framework 5 and 6, along with several other libraries, built custom meta-annotations like `@NonNullApi` by combining JSR-305's `@Nonnull` with `@TypeQualifierDefault({ElementType.METHOD, ElementType.PARAMETER})`. Because JSR-305 never finalized exact semantics for meta-annotated defaults, IntelliJ IDEA, SpotBugs, Error Prone, and the Kotlin compiler each implemented slightly different edge-case rules around generic bounds, overrides, and nested classes.

Third, JSR-305 predates **Java 8's `ElementType.TYPE_USE`** by eight years. Its annotations only target declarations such as methods, fields, and parameters. You could annotate a method returning `List<String>` to say the list itself might be `null`, but you had no valid syntax to say the list is non-null while its `String` elements can be `null` (`List<@Nullable String>`). The same limitation applied to array elements versus array references. With JSR-305 frozen in place, JetBrains, Spring, SpotBugs, and the Checker Framework each maintained separate annotation jars, fragmenting the ecosystem further.

```mermaid
flowchart TD
    J305["JSR-305 (2006, Dormant)<br/>javax.annotation / no TYPE_USE"] --> FRAG["Fragmented annotations<br/>JetBrains · Spring lang · SpotBugs"]
    J305 --> SPLIT["JPMS split package<br/>javax.annotation conflict"]
    FRAG --> SPEC["JSpecify 1.0 (2024)<br/>org.jspecify.annotations"]
    SPLIT --> SPEC
    SPEC --> ADOPT["Shared adoption<br/>Spring 7 · Kotlin 2.1+ · NullAway"]
```

---

## 2. The four JSpecify 1.0 annotations and TYPE_USE rules

To end that fragmentation, engineers from Google, JetBrains, Broadcom (Spring), Meta, Oracle, and Uber formed the **JSpecify** working group and released version `1.0.0` in 2024. JSpecify isn't a static analyzer itself; it's a vendor-neutral specification plus a zero-dependency artifact (`org.jspecify:jspecify:1.0.0`) containing four annotations. Its `module-info.class` declares a dedicated module name (`org.jspecify`) and package (`org.jspecify.annotations`), eliminating any risk of JPMS split packages.

| Annotation | Allowed Targets (`@Target`) | Contract & Semantics |
| :--- | :--- | :--- |
| `@NullMarked` | `MODULE`, `PACKAGE`, `TYPE`, `METHOD`, `CONSTRUCTOR` | Makes all unannotated type usages in the scope **non-null by default** |
| `@NullUnmarked` | `MODULE`, `PACKAGE`, `TYPE`, `METHOD`, `CONSTRUCTOR` | Resets a nested class or method back to **unspecified nullness** inside a `@NullMarked` scope |
| `@Nullable` | `TYPE_USE` | Marks a specific type usage as accepting `null` |
| `@NonNull` | `TYPE_USE` | Explicitly marks a type usage as non-null inside `@NullUnmarked` code or on type variables |

All four annotations carry `RetentionPolicy.RUNTIME`. That choice doesn't make the JVM enforce null checks at runtime; instead, it preserves the annotations inside bytecode (`RuntimeVisibleTypeAnnotations`) so downstream Kotlin compilers, static analyzers, and reflection-based frameworks can read exact type contracts from compiled JARs without needing the original Java source files.

The real power of JSpecify shows up when you combine `@NullMarked` with `ElementType.TYPE_USE` across generics, type variables, arrays, and nested classes. Java's type-use placement rules (JLS 9.7.4) catch many developers off guard at first, so it pays to look at all four cases side by side.

```java
// Inside a @NullMarked package
package com.example.catalog;

import java.util.List;
import java.util.Map;
import org.jspecify.annotations.NonNull;
import org.jspecify.annotations.Nullable;

public interface CatalogQueries<T extends @Nullable Object> {

    // 1. Generic type arguments are annotated independently of the container
    List<@Nullable String> nonNullListWithNullableElements();
    @Nullable List<String> nullableListWithNonNullElements();
    Map<String, @Nullable List<@Nullable String>> nestedGenericContract();

    // 2. Type variables and non-null projection
    // T allows nullable type arguments because its bound is @Nullable Object.
    // @NonNull T promises that this method never returns null even when T is @Nullable String.
    @NonNull T requirePresent(String key);

    // 3. Array TYPE_USE placement
    // The annotation directly before [] modifies the array reference itself.
    @Nullable String[] nonNullArrayOfNullableStrings();
    String @Nullable [] nullableArrayOfNonNullStrings();
    @Nullable String @Nullable [] nullableArrayOfNullableStrings();

    // 4. Static nested types
    // Place @Nullable right before the nested type name, not before the enclosing qualifier.
    Outer.@Nullable Inner findNestedEntry(String code);

    final class Outer {
        public static final class Inner {}
    }
}
```

Array syntax looks backwards until you remember one rule: a `TYPE_USE` annotation always applies to the **type component immediately to its right**. In `String @Nullable []`, `@Nullable` sits immediately before `[]`, so the array reference itself can be `null` while every `String` element inside it is non-null. In `@Nullable String[]`, the annotation sits before `String`, so the array reference is non-null while individual elements can be `null`. The same rule governs nested types: in `Outer.Inner`, `Outer` is only a scoping qualifier, not the referenced type, so `@Nullable Outer.Inner` fails to compile and you must write `Outer.@Nullable Inner`.

Type variables deserve equal attention. Inside a `@NullMarked` class, declaring `interface Box<T>` means `T` has an implicit non-null upper bound (`T extends Object`), so callers can't instantiate `Box<@Nullable String>`. When a generic container or query interface legitimately stores nullable values, declare `<T extends @Nullable Object>` explicitly, and use `@NonNull T` on methods that strip nulls before returning.

---

## 3. Comparing nullability annotation sets and where JSpecify stops

If you maintain an existing backend repository, you'll probably encounter several nullability annotation sets at once. Choosing between them comes down to JPMS safety, generic precision, and whether your compiler and CI tools agree on their meaning.

| Annotation Set | Package Non-Null Default | `TYPE_USE` Generics & Arrays | JPMS Safety | Ecosystem Support |
| :--- | :--- | :--- | :--- | :--- |
| **JSR-305 (`findbugs:jsr305`)** | Non-standard (`@TypeQualifierDefault`) | No | Split-package risk | Legacy compatibility only |
| **JetBrains (`org.jetbrains.annotations`)** | None built in | Yes (`TYPE_USE`) | Safe | IntelliJ, Kotlin (not Spring standard) |
| **Spring 5–6 (`org.springframework.lang`)** | `@NonNullApi` (wraps JSR-305) | No | Transitive JSR-305 risk | Deprecated in Spring Framework 7 |
| **Checker Framework** | Tool-specific defaults | Yes (`TYPE_USE`) | Safe | Strictest analysis, higher build cost |
| **JSpecify 1.0 (`org.jspecify.annotations`)** | Standard `@NullMarked` | Full (`TYPE_USE`) | Dedicated `org.jspecify` module | **Spring 7, Kotlin 2.1+, IntelliJ, NullAway, Error Prone** |

Teams also mix up JSpecify with **Jakarta Bean Validation (`jakarta.validation.constraints.NotNull`)**. They operate at completely different layers. As I covered in [my guide to Jakarta Bean Validation](/en/posts/jsr-380-jakarta-bean-validation/), `@NotNull` validates untrusted input at runtime—typically on HTTP request DTOs or service boundaries—and produces `ConstraintViolationException` or an HTTP `400 Bad Request`. JSpecify's `@NullMarked` and `@Nullable` describe compile-time type contracts inside your codebase. If you remove `@NotNull` from a JSON request DTO because the package is `@NullMarked`, a client sending `{"email": null}` will still pass deserialization via Jackson reflection and inject `null` into a supposedly non-null field. Use Bean Validation at external I/O boundaries and JSpecify for internal code contracts.

JSpecify isn't a silver bullet, and there are three situations where you should hold back or limit its scope:

- **Pure Java codebases with no static checker and no Kotlin callers**: Adding `@NullMarked` without wiring NullAway or another analyzer into CI gives you zero compile-time enforcement. Worse, future maintainers may assume fields and parameters can't be `null` when nothing actually prevents a caller from passing `null`.
- **Legacy toolchains tied to pre-Java 8 bytecode processors**: JSpecify 1.0 requires Java 8+ `TYPE_USE` metadata and ships a `module-info.class`. Very old bytecode enhancers or outdated code generators occasionally choke on `RuntimeVisibleTypeAnnotations`.
- **Thin adapters wrapping unannotated third-party libraries**: Inside a `@NullMarked` package, return values from unannotated external libraries still have **unspecified nullness** under JSpecify rules. Dropping defensive checks around unannotated SDK calls just because your own package is marked will leak `null` into your domain layer.

---

## 4. How Spring Framework 7 and Spring Boot 4 adopt JSpecify

Spring Framework 5 introduced `org.springframework.lang.Nullable`, `@NonNull`, `@NonNullApi`, and `@NonNullFields` to give Java and Kotlin users better null safety. Under the hood, however, those annotations were meta-annotated with JSR-305's `@javax.annotation.Nonnull` and `@TypeQualifierDefault`. That design worked well enough for top-level parameters and return types, but it inherited JSR-305's inability to annotate generic type arguments (`ResponseEntity<@Nullable Body>`, `Map<String, @Nullable Object>`) and kept Spring tied to a dormant specification.

**Spring Framework 7 (the foundation of Spring Boot 4)** replaces that layer wholesale. The `org.springframework.lang` nullability annotations are deprecated, and the Spring portfolio—including Spring Core, Web MVC, WebFlux, Spring Data, and Spring Security—migrates to **JSpecify 1.0** using package-level `@NullMarked` and `TYPE_USE` `@Nullable`.

In day-to-day application code, three practical improvements stand out:

1. **Accurate generic contracts on Spring APIs**: Clients like `RestClient`, `JdbcClient`, and `ConversionService` now express nullability on generic arguments directly. When an API accepts or returns `Map<String, @Nullable Object>`, both your IDE and Kotlin know that keys are non-null while individual values can be `null`.
2. **Cleaner Spring Data repository contracts**: Historically, teams had to remember whether a single-result repository method returned `null` or threw an exception unless it returned `Optional<T>`. With Spring Data 4+ and JSpecify, a `@NullMarked` repository makes the contract explicit in the signature: `@Nullable Member findByEmail(String email)` clearly allows missing rows, while `Member getById(String id)` promises a non-null result or an exception.
3. **Simpler dependency hygiene during upgrades**: Spring Framework 7 exposes `org.jspecify:jspecify` as part of its API classpath. You don't need to pull in `findbugs:jsr305` to declare package defaults anymore, and automated migration tools like OpenRewrite can rewrite `org.springframework.lang.Nullable` and `@NonNullApi` directly to JSpecify's `@Nullable` and `@NullMarked`.

> You don't have to wait for Spring Boot 4 to start using JSpecify. You can add `org.jspecify:jspecify:1.0.0` to a Spring Boot 3.x (Spring Framework 6) project today and annotate your own domain packages first. Keeping your domain packages on JSpecify now reduces the diff when you later upgrade to Spring Boot 4.
{: .prompt-tip }

---

## 5. Eliminating Kotlin platform types with JSpecify strict mode

In mixed Java/Kotlin repositories—or Kotlin services calling Java libraries and Spring APIs—the biggest source of surprise NPEs is the **Kotlin platform type (`T!`)**. When Kotlin calls an unannotated Java method returning `String`, the compiler infers `String!`. Because Kotlin lets you assign `String!` to either `String` or `String?` without a compile error, a `null` returned from Java slips past Kotlin's type system and crashes at runtime.

Pairing JSpecify 1.0 with **Kotlin 2.1+** closes that gap by default. Starting with Kotlin 2.1, the compiler enables **strict mode** for JSpecify annotations out of the box. In Kotlin 1.9 and 2.0, JSpecify mismatches only triggered warnings unless you opted in with `-Xjspecify-annotations=strict`. From Kotlin 2.1 onward, passing `null` into a `@NullMarked` Java parameter or dereferencing a `@Nullable` return value without a safe call fails compilation immediately.

Here's a minimal multi-language Gradle setup showing a `@NullMarked` Java package called from Kotlin 2.1+.

```kotlin
// build.gradle.kts (Java 21 + Kotlin 2.1+)
dependencies {
    // Lightweight, zero-dependency JSpecify 1.0.0 artifact (JPMS module: org.jspecify)
    implementation("org.jspecify:jspecify:1.0.0")
}
```

Declare `@NullMarked` once in `package-info.java` so every interface and class in that package defaults to non-null.

```java
// src/main/java/com/example/member/package-info.java
@NullMarked
package com.example.member;

import org.jspecify.annotations.NullMarked;
```

In the Java repository interface, annotate only the exact type usages where `null` is allowed.

```java
// src/main/java/com/example/member/MemberRepository.java
package com.example.member;

import java.util.List;
import org.jspecify.annotations.Nullable;

public interface MemberRepository {

    // Non-null parameter and return value via @NullMarked: (String) -> Member in Kotlin
    Member getById(String id);

    // Explicitly nullable lookup result: (String) -> Member? in Kotlin
    @Nullable Member findByEmail(String email);

    // Non-null list containing nullable elements: (String) -> List<String?> in Kotlin
    List<@Nullable String> findNicknamesByTeam(String teamId);
}
```

When Kotlin 2.1+ compiles against `MemberRepository`, platform types (`Member!`, `List<String!>!`) disappear completely.

```kotlin
// src/main/kotlin/com/example/member/MemberService.kt
package com.example.member

class MemberService(
    private val memberRepository: MemberRepository
) {
    fun resolveDisplayName(email: String): String {
        // Inferred as Member?, so ?. or ?: is enforced at compile time
        val member: Member? = memberRepository.findByEmail(email)
        return member?.name ?: "Guest"
    }

    fun collectValidNicknames(teamId: String): List<String> {
        // Inferred as List<String?>; returning List<String> without filtering won't compile
        val nicknames: List<String?> = memberRepository.findNicknamesByTeam(teamId)
        return nicknames.filterNotNull()
    }

    fun loadRequiredMember(id: String): Member {
        // Non-null contract holds across the boundary—no !! or redundant null check needed
        return memberRepository.getById(id)
    }
}
```

Watch out for one version nuance if your team is still transitioning between Kotlin releases. On Kotlin 2.0.x, add `freeCompilerArgs.add("-Xjspecify-annotations=strict")` in your Gradle `compilerOptions` block so CI enforces errors rather than printing ignored warnings. Conversely, if upgrading to Kotlin 2.1+ breaks an existing build because legacy Java code had inaccurate annotations, you can temporarily dial it back with `-Xjspecify-annotations=warn` while fixing the broken signatures, then remove the flag to restore strict mode.

---

## 6. Enforcing JSpecify contracts in CI with Error Prone and NullAway

Remember that `RetentionPolicy.RUNTIME` only keeps annotations in bytecode—it never instructs `javac` or the JVM to insert runtime null checks. If your service is pure Java, or if you want to catch null violations inside Java implementations rather than only at Kotlin call sites, you need a static checker wired into CI. The most practical pairing for production Gradle builds is Google's **Error Prone** with Uber's **NullAway**.

Unlike a [JSR-269 annotation processor](/en/posts/jsr-269-pluggable-annotation-processing/) that runs in rounds to generate new source files, Error Prone hooks directly into `javac` as a compiler plugin and inspects the AST and resolved type symbols. NullAway runs on top of Error Prone and focuses on intra-procedural control flow and field initialization rather than expensive whole-program analysis. In practice, that keeps compilation overhead around 10% while catching the overwhelming majority of null bugs.

Here's how to configure Error Prone and NullAway with JSpecify mode enabled in `build.gradle.kts`.

```kotlin
// build.gradle.kts
import net.ltgt.gradle.errorprone.errorprone

plugins {
    java
    id("net.ltgt.errorprone") version "4.1.0"
}

dependencies {
    implementation("org.jspecify:jspecify:1.0.0")

    errorprone("com.google.errorprone:error_prone_core:2.36.0")
    errorprone("com.uber.nullaway:nullaway:0.12.3")
}

tasks.withType<JavaCompile>().configureEach {
    options.errorprone {
        // Fail the build instead of emitting warnings
        error("NullAway")

        // Target specific packages (or replace with OnlyNullMarked=true for gradual adoption)
        option("NullAway:AnnotatedPackages", "com.example.member")

        // Enable full JSpecify 1.0 generic and TYPE_USE checking (JDK 21+ recommended)
        option("NullAway:JSpecifyMode", "true")
    }
}
```

Two options make this configuration work cleanly for real teams. First, `NullAway:JSpecifyMode=true` turns on JSpecify 1.0 semantics for generic type arguments, array elements, and `@NullUnmarked` overrides—without it, NullAway treats generic arguments loosely. Second, swapping `AnnotatedPackages` for `NullAway:OnlyNullMarked=true` tells NullAway to check **only packages and classes annotated with `@NullMarked`**, so you don't have to maintain a growing package list in Gradle as you migrate.

When Java code inside a `@NullMarked` package dereferences a `@Nullable` value without a guard or passes a nullable variable into a non-null parameter, `./gradlew compileJava` stops the build with clear diagnostics:

```text
> Task :compileJava FAILED
src/main/java/com/example/member/MemberNotifier.java:18: error: [NullAway] dereferenced expression member is @Nullable
        return member.getEmail().toLowerCase();
                     ^
    (see http://t.uber.com/nullaway )
src/main/java/com/example/member/MemberNotifier.java:24: error: [NullAway] passing @Nullable parameter 'nickname' where @NonNull is required
        sendGreeting(nickname);
                     ^
    (see http://t.uber.com/nullaway )
2 errors
```

One pragmatic tip for test suites: Mockito matchers like `any()` return `null` at runtime, which triggers false positives in `compileTestJava`. Most teams enforce `error("NullAway")` strictly on `compileJava` first and either disable Error Prone on `compileTestJava` (`isEnabled.set(false)`) or enable it later once test fixtures are cleaned up.

---

## 7. Gradual migration for legacy codebases and production checklist

Turning on `@NullMarked` and NullAway across a 100,000-line legacy repository in a single pull request will drown your team in hundreds of compiler errors. The safest rollout strategy works **package by package from the inside out**.

Start with a self-contained domain package or a brand-new feature package. Add `@NullMarked` to its `package-info.java` and enable `NullAway:OnlyNullMarked=true` in Gradle. If one messy legacy class or builder inside that package isn't ready for refactoring, resist the urge to scatter `@SuppressWarnings("NullAway")` everywhere. Instead, put **`@NullUnmarked`** on that specific class or method. Unlike a suppression annotation, `@NullUnmarked` tells both NullAway and the Kotlin compiler honestly that the contract is still unspecified, preventing false non-null assumptions from leaking to callers.

The biggest production trap after adopting JSpecify is **reflection-driven object creation and deserialization**. JPA entity no-arg constructors, Jackson JSON deserialization, and Spring `@Value` field injection bypass standard constructor checks. NullAway flags uninitialized non-null fields during compilation, while Jackson happily assigns `null` to a non-null DTO field at runtime if a JSON key is missing. To close that gap, prefer Java `record` types with constructor binding and Bean Validation `@NotNull` at controller and messaging boundaries, and keep JPA entity initialization rules explicit rather than hiding them behind uninitialized fields.

> `@NullMarked` does not stop Jackson, Gson, or JPA reflection from writing `null` into fields at runtime. Keep Jakarta Bean Validation (`@NotNull`, `@NotBlank`) or explicit defensive checks on every external input boundary—HTTP DTOs, Kafka payloads, and third-party API responses.
{: .prompt-warning }

Before rolling JSpecify out across your team, run through this five-point checklist:

- **Audit and remove JSR-305**: Run `./gradlew dependencies` to spot transitive `com.google.code.findbugs:jsr305` dependencies, and add a Checkstyle or ArchUnit rule forbidding new imports from `javax.annotation.Nullable` or `org.springframework.lang.Nullable`.
- **Roll out `@NullMarked` per package with `@NullUnmarked` escape hatches**: Mark new and core packages first in `package-info.java`, isolate unmigrated legacy classes with `@NullUnmarked`, and burn down `@NullUnmarked` usages over time.
- **Wire CI enforcement early**: Pair `NullAway:JSpecifyMode=true` and `NullAway:OnlyNullMarked=true` with `error("NullAway")` on `compileJava`, and verify Kotlin modules run on Kotlin 2.1+ strict mode (or pass `-Xjspecify-annotations=strict` on 2.0.x).
- **Review `TYPE_USE` placement on arrays and nested types**: During code review, verify that `String @Nullable []` (nullable array reference) isn't confused with `@Nullable String[]` (nullable elements), and that nested types use `Outer.@Nullable Inner`.
- **Keep runtime validation on I/O boundaries**: Treat JSpecify as your compile-time contract and preserve `@NotNull` / Bean Validation on external request DTOs and deserialized models.

### References

{% linkpreview "https://jspecify.dev/docs/user-guide/" %}

{% linkpreview "https://jspecify.dev/docs/spec/" %}

{% linkpreview "https://docs.spring.io/spring-framework/reference/core/null-safety.html" %}

{% linkpreview "https://kotlinlang.org/docs/java-interop.html#nullability-annotations" %}

{% linkpreview "https://github.com/uber/NullAway/wiki/JSpecify-Support" %}
