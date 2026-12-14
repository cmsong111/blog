---
title: "How Java standards evolve across JCP, JEP, and Jakarta EE"
description: "How JCP, JSRs, JEPs, RIs, and TCKs govern Java standards, why Jakarta EE moved from javax to jakarta, and how Spring Boot 3 and 4 adopt EE 10/11."
date: 2026-11-01 09:00:00 +0900
tags: [java, jsr, jakarta-ee, spring-boot]
alt_url: /posts/jcp-jsr-jep-jakarta-ee-overview/
mermaid: true
---

> A typical Spring Boot service imports `@Entity`, `@NotBlank`, `@PostConstruct`, and `HttpServletRequest` alongside `org.springframework.*` types. None of those four belong to Spring. This guide traces how JCP, JSRs, JEPs, RIs, and TCKs govern Java standards, why Jakarta EE moved from `javax.*` to `jakarta.*`, how Jakarta EE 10 and 11 map to Spring Boot 3 and 4, and how to read specifications and catch namespace conflicts in production projects.

> This guide targets **Java 21 LTS** and **Spring Boot 3.4 through 4.x** (Jakarta EE 10 and 11 baselines).
{: .prompt-info }

## 1. Why the boundary between standard APIs and frameworks matters

Open almost any Spring Boot controller or entity class and you'll see `org.springframework.*` and `jakarta.*` (formerly `javax.*`) imports sitting next to each other. A controller validates a request body with `jakarta.validation.Valid`, a service opens a transaction with `org.springframework.transaction.annotation.Transactional`, and an entity maps database columns with `jakarta.persistence.Entity`. Because Spring Boot wires all of them through autoconfiguration, teams routinely lump these types together as "Spring annotations."

Blurring that boundary creates three recurring problems in production services. First, **debugging starts in the wrong layer**. When a request DTO skips validation, you need to know whether the gap sits in the Jakarta Validation provider, in Spring MVC's `RequestResponseBodyMethodProcessor`, or in the difference between standard `@Valid` and Spring's group-aware `@Validated`. I break down that pipeline in [my guide to Jakarta Bean Validation](/en/posts/jsr-380-jakarta-bean-validation/). The same applies when a bean initialization callback fires in an unexpected order: understanding the [JSR-250 lifecycle contract](/en/posts/jsr-250-jakarta-annotations-lifecycle/) alongside Spring's `CommonAnnotationBeanPostProcessor` points directly to the cause instead of guesswork.

Second, **upgrades and runtime swaps fail before business logic even runs**. During Spring Boot 2-to-3 migrations, teams hit `NoClassDefFoundError` and silently skipped constraints because the JVM treats `javax.validation.constraints.NotBlank` and `jakarta.validation.constraints.NotBlank` as completely unrelated binary types even though their simple names match. Similarly, swapping an embedded Tomcat server for Jetty or Undertow preserves standard `jakarta.servlet.*` code, while vendor-specific connector properties, thread pools, and error-page hooks still break if nobody separates the standard layer from the container layer.

Third, **identical annotation names carry different runtime semantics**. `jakarta.transaction.Transactional` and `org.springframework.transaction.annotation.Transactional` share a simple class name, yet they differ on attribute names, rollback configuration, and support for `readOnly = true` hints. Whenever you inspect a standard-backed feature in Spring, split it mentally into three layers: **Specification API** (the compile-time contract), **Compatible Implementation** (the runtime engine), and **Framework Adapter** (the Spring bridge that integrates both).

## 2. How JCP, JSRs, JEPs, and Jakarta EE govern Java

Java standards don't come from a single committee or document format. Three distinct governance tracks handle different parts of the ecosystem: the **JCP (Java Community Process)** governs platform umbrella releases and traditional standalone specifications, **OpenJDK JEPs (JDK Enhancement Proposals)** drive language features, JVM internals, and core libraries on the six-month release train, and the **Eclipse Foundation Specification Process (EFSP)** governs enterprise APIs under Jakarta EE.

| Term | Full Name | Governing Body | Scope and Responsibility | Representative Examples |
| :--- | :--- | :--- | :--- | :--- |
| **JCP** | Java Community Process | Oracle and Executive Committee | Formal governance process that reviews and ratifies platform umbrella JSRs and standalone Java specifications | JCP Executive Committee |
| **JSR** | Java Specification Request | JCP Expert Group | Formal specification proposal and normative API contract for a Java platform release or standalone API | JSR 396 (Java SE 21), JSR 330 (DI), JSR 380 (Validation) |
| **JEP** | JDK Enhancement Proposal | OpenJDK Community | Design and roadmap document tracking a JDK language feature, JVM change, GC update, or core library addition | JEP 395 (Records), JEP 444 (Virtual Threads) |
| **Jakarta EE Spec** | Jakarta EE Specification | Eclipse Foundation (EFSP) | Enterprise backend API specifications migrated from Java EE and evolved independently under Eclipse | Jakarta Servlet 6.1, Jakarta Persistence 3.2 |
| **RI / Compatible Impl** | Reference / Compatible Implementation | Spec Project or Vendor | Concrete runtime library or server that proves a specification works and runs production workloads | Hibernate Validator, Hibernate ORM, Apache Tomcat |
| **TCK** | Technology Compatibility Kit | Spec Project (JCP / Eclipse) | Official automated test suite that verifies whether an implementation obeys every normative rule | Jakarta EE Platform TCK, JCK (Java SE) |

The pair that trips up engineers most often is **JSR versus JEP**. Since Java 9 established the six-month release cadence, individual language and JVM features no longer go through standalone JSR ballots. Instead, engineers design and ship them as **OpenJDK JEPs**. A JEP moves through `Draft -> Candidate -> Targeted -> Integrated -> Closed/Delivered`. Features that need real-world API feedback spend one or more releases as **Incubator** modules or **Preview** features behind `--enable-preview` before finalizing. Once a JDK release freezes, all delivered JEPs roll up into that release's **platform umbrella JSR** (for instance, JSR 396 for Java SE 21) for formal ratification.

By contrast, a standalone JSR historically moved through `Initiation -> Early Draft Review -> Public Review -> Proposed Final Draft -> Final Approval Ballot`. Most enterprise APIs that backend engineers touch daily—Servlet, JPA, Bean Validation, Dependency Injection, and Common Annotations—started life as JCP JSRs (JSR 340, JSR 338, JSR 380, JSR 330, and JSR 250). After the move to the Eclipse Foundation, those same specifications continued evolving under EFSP with their own Jakarta EE version numbers, so you'll often see legacy JSR numbers in older articles alongside current Jakarta spec versions in modern release notes.

## 3. Specification, RI, and TCK in runtime binding

Java's longevity in backend engineering rests on a strict three-way separation: **the specification (API contract)**, **the implementation (runtime engine)**, and **the TCK (compatibility test suite)**. Application code compiles against interfaces and annotations published in a small API JAR. At runtime, a verified provider executes the actual work.

One historical shift here is easy to miss if you learned Java during the JCP era. Under the JCP, every JSR had to designate a single official **RI (Reference Implementation)**—Hibernate Validator served as the RI for Bean Validation 2.0 (JSR 380), and EclipseLink served as the RI for JPA 2.x. When the Eclipse Foundation introduced EFSP for Jakarta EE, it retired the privileged single-RI model in favor of **Compatible Implementations**. To publish a Jakarta EE specification release, at least one open-source implementation must pass 100% of the open-source TCK. After that, any vendor—Hibernate ORM, EclipseLink, Tomcat, Jetty, Undertow, or Open Liberty—that passes the same TCK and publishes its certification record holds equal standing as a compatible implementation.

How does a compile-time `jakarta.*` API JAR locate its runtime provider when the application starts? One layer down, Java relies on the **JDK Service Provider Interface (`java.util.ServiceLoader`)** paired with framework bootstrap adapters.

```mermaid
flowchart TD
    APP["Application code<br/>(depends on jakarta.* API)"] -->|"Compile-time contract"| SPEC["Specification API JAR<br/>(interfaces & annotations)"]
    SPEC -->|"SPI lookup / bootstrap"| BRIDGE["ServiceLoader or<br/>Spring adapter bean"]
    BRIDGE -->|"Runtime delegation"| IMPL["Compatible implementation<br/>(Hibernate, Tomcat, Jetty)"]
    TCK["Official TCK test suite"] -.->|"Certifies compliance"| IMPL
    SPEC -.->|"Defines testable rules"| TCK
```

When code calls `Validation.buildDefaultValidatorFactory()`, the Jakarta Validation API scans the runtime classpath for `META-INF/services/jakarta.validation.spi.ValidationProvider` and instantiates `HibernateValidator`. Jakarta Persistence follows the same pattern through `META-INF/services/jakarta.persistence.spi.PersistenceProvider` to discover Hibernate ORM or EclipseLink. In Spring Boot, you rarely call those bootstrap factories directly. Autoconfiguration registers adapter beans—`LocalValidatorFactoryBean`, `LocalContainerEntityManagerFactoryBean`, `CommonAnnotationBeanPostProcessor`, and `ServletWebServerFactory`—that bridge the Jakarta SPI lifecycle into Spring's `ApplicationContext`.

Knowing this architecture doesn't mean you should force pure standard APIs everywhere. Decide by layer rather than by dogma:

| Decision Factor | Favor Standard API (`jakarta.*`) | Favor Framework or Provider Extension (`org.springframework.*`, Hibernate) |
| :--- | :--- | :--- |
| **Primary benefit** | Portability across containers and providers, widely understood contract | Practical controls and performance features omitted from lowest-common-denominator specs |
| **Best-fit areas** | Entity mapping (`@Entity`), field constraints (`@NotBlank`), servlet filters (`Filter`), lifecycle hooks (`@PostConstruct`) | Transaction tuning (Spring `@Transactional`), group/method validation (`@Validated`), ORM query tuning (`@BatchSize`) |
| **Main trade-off** | Missing advanced knobs; edge-case behavior can still vary in non-normative areas | Tighter coupling to Spring or Hibernate major release cycles |

**When not to force pure standard APIs:** Most production Spring Boot teams will never swap out Spring for a full Jakarta EE application server. Giving up Spring's `@Transactional(readOnly = true)` just to import `jakarta.transaction.Transactional`, or avoiding Hibernate's batch fetching annotations in the name of theoretical JPA portability, usually adds code and hurts database performance without delivering a real migration benefit. Keep standard APIs on domain models and boundary contracts where readability and neutrality pay off, and deliberately choose Spring or Hibernate extensions where runtime behavior and performance matter.

## 4. The Eclipse transfer and the javax-to-jakarta namespace split

The `javax.*` to `jakarta.*` migration that hit every Spring Boot 3 upgrade didn't happen because engineers wanted cleaner package names. It happened because of **governance transfer and trademark law**.

In 2017, Oracle contributed Java EE to the **Eclipse Foundation** (initially under the EE4J umbrella) so the enterprise platform could evolve under open vendor-neutral governance. During the legal transfer, however, Oracle kept ownership of the "Java" trademark and legal control over the `javax.*` namespace. The agreement allowed Eclipse to ship **Jakarta EE 8 (2019)** with the exact `javax.*` APIs frozen from Java EE 8, but Eclipse wasn't legally permitted to add a single new class, method, or annotation attribute inside `javax.*`.

Because a frozen namespace meant enterprise Java couldn't evolve, the Eclipse community made a hard call in **Jakarta EE 9 (2020)**: move every enterprise EE package to `jakarta.*` in one big-bang release. Doing it all at once was painful, yet spreading the rename across three or four releases would have forced library maintainers to support fractured mixed-namespace APIs for years. Jakarta EE 9 deliberately added almost no functional changes so tooling and frameworks could focus purely on the namespace switch, and **Jakarta EE 9.1 (2021)** followed shortly with Java 11 runtime support.

```mermaid
flowchart TD
    JEE8["Java EE 8<br/>(Oracle, javax.*)"] -->|"2017 Eclipse transfer"| JKE8["Jakarta EE 8<br/>(javax.* frozen)"]
    JKE8 -->|"Spring Framework 5"| SB2["Spring Boot 2.7<br/>(Java 8-17)"]
    JKE8 -->|"2020 big-bang rename"| JKE9["Jakarta EE 9 / 9.1<br/>(jakarta.* baseline)"]
    JKE9 -->|"New features, Java 11+"| JKE10["Jakarta EE 10<br/>(Spring Boot 3.x)"]
    JKE10 -->|"Java 17+, modernized APIs"| JKE11["Jakarta EE 11<br/>(Spring Boot 4.x)"]
```

In real application code, the critical rule is separating packages that moved from packages that never moved:

```java
// src/main/java/com/example/standard/MemberEntity.java
package com.example.standard;

// Java SE standard package -- lives in the JDK and stays javax.*
import javax.sql.DataSource;

// Legacy Java EE 8 / Jakarta EE 8 (Spring Boot 2.x)
// import javax.annotation.PostConstruct;
// import javax.persistence.Entity;
// import javax.persistence.Id;
// import javax.validation.constraints.NotBlank;

// Current Jakarta EE 10 / 11 (Spring Boot 3.x / 4.x)
import jakarta.annotation.PostConstruct;
import jakarta.persistence.Entity;
import jakarta.persistence.Id;
import jakarta.validation.constraints.NotBlank;

@Entity
public class MemberEntity {

    @Id
    private Long id;

    @NotBlank
    private String email;

    @PostConstruct
    public void init() {
        // Initialization callback
    }
}
```

> Warning: `javax.sql.DataSource`, `javax.crypto.*`, `javax.net.ssl.*`, `javax.xml.*`, `javax.naming.*`, and `javax.management.*` belong to **Java SE inside the JDK**, not Jakarta EE. They stay `javax.*` on Java 17, 21, and 25. Running a blind find-and-replace (`javax.` -> `jakarta.`) across a repository will break JDBC, TLS, and cryptography code immediately.
{: .prompt-warning }

## 5. How Jakarta EE 10 and 11 map to Spring Boot 3 and 4

Once the namespace transition finished in Jakarta EE 9.1, real specification work resumed in **Jakarta EE 10 (2022)** and **Jakarta EE 11 (2024–2025)**. Spring aligns each major Spring Framework and Spring Boot line with a specific Jakarta EE baseline so dependency versions stay coherent across the ecosystem.

| Area | Spring Boot 2.7 (Spring Framework 5.3) | Spring Boot 3.4 / 3.5 (Spring Framework 6.2) | Spring Boot 4.0 (Spring Framework 7.0) |
| :--- | :--- | :--- | :--- |
| **JDK baseline** | Java 8 – 17 | Java 17+ (Java 21 LTS recommended) | Java 17+ (Java 21 / 25 LTS recommended) |
| **Jakarta EE baseline** | Java EE 8 / Jakarta EE 8 (`javax.*`) | Jakarta EE 10 (`jakarta.*`, Servlet 6.0) | Jakarta EE 11 (`jakarta.*`) |
| **Jakarta Servlet** | Servlet 4.0 (`javax.servlet`) | Servlet 6.0 (Tomcat 10.1 / Jetty 12) | Servlet 6.1 (Tomcat 11 / Jetty 12.1) |
| **Jakarta Persistence (JPA)** | JPA 2.2 (Hibernate ORM 5.6) | JPA 3.1 (Hibernate ORM 6.6) | JPA 3.2 (Hibernate ORM 7.x) |
| **Jakarta Validation** | Bean Validation 2.0 (Hibernate Validator 6.2) | Validation 3.0 (Hibernate Validator 8.0) | Validation 3.1 (Hibernate Validator 9.x) |
| **Annotations / Inject** | `javax.annotation` 1.3 / `javax.inject` 1.0 | Annotations 2.1 / Inject 2.0 | Annotations 3.0 / Inject 2.0 |

Moving from Jakarta EE 10 (Spring Boot 3.x) to Jakarta EE 11 (Spring Boot 4.0 / Spring Framework 7.0) brings three practical changes that show up in day-to-day backend code. First, **Jakarta Persistence 3.2 with Hibernate ORM 7.x** modernizes programmatic `EntityManagerFactory` setup via `PersistenceConfiguration`, improves `java.time.Instant` and `Year` mapping, expands JPQL and Criteria operations, and makes `EntityManager` implement `AutoCloseable`.

Second, **Jakarta Servlet 6.1 with Tomcat 11 and Jetty 12.1** removes long-deprecated servlet APIs, tightens cookie and security-header semantics, and adds `ByteBuffer`-oriented I/O support. Custom servlet filters or older security libraries that still invoke deprecated Servlet 4/5 methods can fail when compiling or booting against Servlet 6.1.

Third, **Jakarta EE 11 drops `SecurityManager` assumptions and aligns with Java 17+**, including better alignment with Java records and virtual threads. Spring Framework 7.0 pairs that cleanup with the removal of remaining legacy `javax.*` compatibility shims and older third-party adapters.

One distinction stays important across every version: **Spring Boot is not a Jakarta EE full-profile application server**. Servers like WildFly or Open Liberty implement the entire Jakarta EE platform, including EJB, Jakarta Faces, and a full CDI container. Spring selectively adopts the Jakarta EE specifications that add practical value in backend services—Servlet, Persistence, Validation, Inject, Annotations, Transaction, WebSocket, and Batch—and integrates them into Spring's own IoC container and AOP infrastructure. Reading "Spring Boot 4 supports Jakarta EE 11" accurately means Spring aligns its starter dependencies and adapters with those Jakarta EE 11 API baselines.

## 6. Reading spec documents and diagnosing namespace conflicts

When a framework behaves unexpectedly in production, blog summaries often lag behind your exact version or confuse Hibernate-specific behavior with the specification itself. A four-step lookup habit gets you to the ground truth much faster.

**Step 1: Identify the package owner from the import statement.** If the type lives under `java.*` or Java SE `javax.*` (`javax.sql.*`, `javax.crypto.*`), open the OpenJDK JEP index (`openjdk.org/jeps/`) and the Javadoc for your exact JDK LTS version. If it lives under `jakarta.*`, open `jakarta.ee/specifications/` and pick the exact minor version your Spring Boot BOM manages (for example, Jakarta Persistence 3.1 versus 3.2). If it lives under `org.springframework.*`, check the Spring Framework reference docs and adapter source code.

**Step 2: Separate normative rules from non-normative examples.** JSR and Jakarta EE specification documents rely on RFC 2119 wording (`MUST`, `MUST NOT`, `SHOULD`, `MAY`). Only normative clauses are enforced by the TCK. Whenever you see phrasing like *"portable applications should not rely on..."* or *"implementation-defined"*, you've found an area where Hibernate and EclipseLink—or Tomcat and Jetty—can legally behave differently while both passing the TCK. Most "it worked on Tomcat but broke on Jetty" bugs live in those exact clauses.

**Step 3: Inspect the Spring adapter class when spec text and runtime disagree.** If a Jakarta specification looks clear yet your Spring Boot app does something else, read the Spring bridge class. `CommonAnnotationBeanPostProcessor` explains when `@PostConstruct` runs relative to AOP proxies; `RequestResponseBodyMethodProcessor` and `MethodValidationPostProcessor` explain why controller validation and service-method validation throw different exception types.

**Step 4: Verify JEP status before adopting new JDK APIs.** Before shipping a new JDK API in a shared library, check whether its JEP is `Incubator`, `Preview` (requires `--enable-preview` and may break in the next release), or `Closed / Delivered` (finalized).

When diagnosing or preventing `javax.*` / `jakarta.*` collisions in a Gradle project, inspect the resolved `runtimeClasspath` before trusting source-code searches:

```bash
# 1. Check whether legacy javax.* enterprise artifacts still exist on the runtime classpath
./gradlew dependencies --configuration runtimeClasspath | grep -E "javax\.(persistence|validation|servlet|annotation|transaction|inject)"

# 2. Trace which transitive dependency pulled in an older javax API JAR
./gradlew dependencyInsight --configuration runtimeClasspath --dependency javax.validation:validation-api
```

For large multi-module codebases that still need source-level `javax.*` to `jakarta.*` conversion, use **OpenRewrite** rather than regex scripts so Java SE `javax.*` imports stay intact:

```kotlin
// build.gradle.kts
plugins {
    java
    id("org.springframework.boot") version "3.4.0"
    id("io.spring.dependency-management") version "1.1.6"
    // AST-aware javax-to-jakarta migration plugin
    id("org.openrewrite.rewrite") version "6.26.0"
}

java {
    toolchain {
        languageVersion = JavaLanguageVersion.of(21)
    }
}

dependencies {
    implementation("org.springframework.boot:spring-boot-starter-web")
    implementation("org.springframework.boot:spring-boot-starter-data-jpa")
    implementation("org.springframework.boot:spring-boot-starter-validation")
    // Jakarta EE 10 migration recipe (preserves Java SE javax.* packages)
    rewrite("org.openrewrite.recipe:rewrite-migrate-java:2.28.0")
}

rewrite {
    activeRecipe("org.openrewrite.java.migrate.jakarta.JavaxMigrationToJakarta")
}
```

Even after OpenRewrite finishes updating application source files, rerun the Gradle `runtimeClasspath` check above. Fixing your own imports won't stop a transitive third-party JAR from referencing `javax.servlet.Filter` in its compiled bytecode and throwing `ClassNotFoundException` at startup.

## 7. Production pitfalls and practical checklist

The nastiest standards-related bugs don't fail compilation—they compile cleanly, boot cleanly, and silently skip behavior in production.

> Warning: If a transitive dependency leaves `javax.validation` or `javax.annotation` on your compile classpath and an IDE auto-imports `javax.validation.constraints.NotBlank` or `javax.annotation.PostConstruct` inside a Spring Boot 3 or 4 service, **the build succeeds and the app starts without errors, yet Hibernate Validator 8+ and Spring Framework 6/7 completely ignore the annotation at runtime**. Requests bypass validation or lifecycle hooks never run. Add a Checkstyle or ArchUnit rule in CI to block enterprise `javax.*` imports while allowing Java SE packages.
{: .prompt-warning }

Two other failure modes come up repeatedly. Mixing up `jakarta.transaction.Transactional` with Spring's `@Transactional` silently drops `readOnly = true` optimizations and changes rollback configuration from `rollbackFor` to `rollbackOn`. Likewise, assuming that sticking to `jakarta.servlet.*` guarantees drop-in container swaps overlooks container-specific settings like multipart temporary directories, access logs, connector thread pools, and graceful shutdown timeouts, all of which differ across Tomcat, Jetty, and Undertow.

Run through these five checks whenever you maintain or upgrade a Spring Boot 3.x or 4.x service:

- **Audit the runtime dependency graph**: Run `./gradlew dependencies --configuration runtimeClasspath` and confirm zero legacy `javax.persistence`, `javax.validation`, `javax.servlet`, `javax.annotation`, or `javax.transaction` artifacts remain.
- **Enforce import guardrails in CI**: Block enterprise `javax.*` imports with ArchUnit or Checkstyle while explicitly allowing Java SE packages (`javax.sql.*`, `javax.crypto.*`, `javax.net.ssl.*`, `javax.xml.*`).
- **Standardize team conventions on Spring vs Jakarta**: Agree in code review guidelines where you use Spring extensions (`@Transactional`, `@Validated`) and where you stick to Jakarta contracts (`@Entity`, `@NotBlank`, `@PostConstruct`).
- **Check the Jakarta baseline diff before major Boot upgrades**: Review Servlet 6.0->6.1, JPA 3.1->3.2, and Validation 3.0->3.1 breaking changes when planning a Spring Boot 3-to-4 upgrade.
- **Follow the specification-specific deep dives**: To see how each standard wires into Spring internals with runnable code, continue with [JSR-330 Jakarta DI](/en/posts/jsr-330-jakarta-inject-vs-spring-autowired/), [JPA and JTA transactions](/en/posts/jsr-338-jpa-and-jsr-907-jta-transactions/), [Jakarta Servlet filters vs MVC interceptors](/en/posts/jsr-340-jakarta-servlet-filter-vs-interceptor/), [the Java Memory Model (JSR-133)](/en/posts/jsr-133-java-memory-model-happens-before/), [Java concurrency (JSR-166)](/en/posts/jsr-166-java-util-concurrent-and-flow/), and [JSpecify nullability](/en/posts/jsr-305-to-jspecify-java-nullability/).

### References

{% linkpreview "https://jcp.org/en/procedures/overview" %}

{% linkpreview "https://openjdk.org/jeps/1" %}

{% linkpreview "https://jakarta.ee/specifications/" %}

{% linkpreview "https://spring.io/projects/spring-boot" %}
