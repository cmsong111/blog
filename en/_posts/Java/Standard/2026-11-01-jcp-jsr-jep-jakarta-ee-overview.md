---
title: "How Java standards evolve from JCP to Jakarta EE"
description: "Follow JSRs, JEPs, reference implementations, and TCKs, then trace how Jakarta EE moved from javax to jakarta and what it means for Spring Boot upgrades."
date: 2026-11-01 09:00:00 +0900
tags: [java, jsr, jakarta-ee]
alt_url: /posts/jcp-jsr-jep-jakarta-ee-overview/
mermaid: true
---

> A Spring Boot application can use `@Entity`, `@NotBlank`, `@PostConstruct`, and `HttpServletRequest` in the same request flow. I start a standards review by checking which API owns each type and which implementation runs it.

> This series uses **Java 21 LTS and Spring Boot 3.4 through 4.x**, with Jakarta EE 10 or 11 APIs depending on the Boot release.
{: .prompt-info }

## Why the boundary matters

Imports often tell you where to start looking. The `jakarta.*` packages expose standard APIs, and `org.springframework.*` exposes Spring's own programming model. A validation issue involving Jakarta `@Valid` may originate in the validation provider, in MVC's binding path, or in how the application applied the annotation. Spring's `@Validated` adds its own entry points and group selection.

The same boundary explains why a servlet application can switch between supported embedded containers. Standard servlet code can carry over. Server dependencies, configuration, and implementation-specific extensions still need inspection. Likewise, a migration from Boot 2 to Boot 3 can fail before application logic runs if an older library still expects an EE type in `javax.*`.

## How Java specifications get defined and tested

| Term | Role | Example |
| :--- | :--- | :--- |
| **JCP** | Java Community Process governance for Java specifications | JCP Executive Committee |
| **JSR** | Java Specification Request, the formal specification proposal and its resulting contract | JSR 330 for dependency injection, JSR 380 for Bean Validation |
| **JEP** | JDK Enhancement Proposal, used to plan and track changes in OpenJDK | JEP 395 for records, JEP 444 for virtual threads |
| **RI** | Reference implementation that demonstrates a specification | Hibernate Validator for Bean Validation, EclipseLink for JPA |
| **TCK** | Technology Compatibility Kit that verifies behavior against the specification | Jakarta EE Platform TCK |

A JEP tracks a change to the JDK, such as a language feature, JVM change, or library addition. A JSR defines a specification through the JCP. A modern Java SE release can include changes delivered through several JEPs under its platform JSR. Enterprise APIs now evolve through the Jakarta EE specification process at Eclipse.

The practical division is among the API, a concrete implementation, and compatibility tests. An application can compile against the specification and run against a compatible implementation. Implementation-specific features can still be useful. Each one is a dependency to identify before switching providers.

```mermaid
flowchart TD
    GOV["Standards governance"] --> SPEC["API specification"]
    SPEC --> RI["Reference implementation"]
    SPEC --> VENDOR["Compatible provider"]
    TCK["Compatibility suite"] -.-> RI
    TCK -.-> VENDOR
    APP["Application"] --> SPEC
    APP -.-> VENDOR
```

## How Java EE moved from javax to jakarta

Oracle began transferring Java EE to the Eclipse Foundation in 2017. Jakarta EE 8 preserved the existing `javax.*` EE namespaces so applications could move to the Eclipse-governed platform without changing imports. Trademark and namespace restrictions limited how Jakarta could evolve the existing APIs under those names. Jakarta EE 9 switched the affected EE packages to `jakarta.*`, giving later releases a namespace they could evolve.

Spring Boot 2.x uses the older Java EE API family. Spring Boot 3.x moved to Jakarta packages with Spring Framework 6. A type name with the same simple class name can still denote a different binary type after the migration.

```mermaid
flowchart TD
    EE["Java EE 8 (Oracle)"] --> J8["Jakarta EE 8 (javax.*)"]
    J8 -->|"Legacy API family"| B2["Spring Boot 2.x"]
    J8 -->|"Namespace change"| J9["Jakarta EE 9 (jakarta.*)"]
    J9 --> J10["Jakarta EE 10 and 11"]
    J10 -->|"Jakarta APIs"| B3["Spring Boot 3.x and later"]
```

## Where the change appears in a Spring project

An entity that also uses Bean Validation and lifecycle annotations shows how the transition cuts across several specifications.

```java
// src/main/java/com/example/standard/MemberEntity.java
package com.example.standard;

// Spring Boot 2.x (Java EE 8 / Jakarta EE 8)
// import javax.persistence.Entity;
// import javax.persistence.Id;
// import javax.validation.constraints.NotBlank;
// import javax.annotation.PostConstruct;

// Spring Boot 3.x+ (Jakarta EE 10)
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

> Java SE packages such as `javax.sql`, `javax.crypto`, `javax.net.ssl`, and the Java SE XML APIs under `javax.xml` retain their names. Check who owns a package before replacing imports.
{: .prompt-warning }

I start with the resolved dependency tree and look for libraries compiled against the older EE APIs. Updating an import in application source will not repair an incompatible dependency. In a larger codebase, OpenRewrite can handle repeatable source changes while dependency checks and tests catch the remaining gaps.

```kotlin
// build.gradle.kts
plugins {
    java
    id("org.springframework.boot") version "3.4.0"
    id("io.spring.dependency-management") version "1.1.6"
    // Automate the javax-to-jakarta migration in larger projects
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
    // OpenRewrite recipe for the Jakarta EE 10 migration
    rewrite("org.openrewrite.recipe:rewrite-migrate-java:2.28.0")
}

rewrite {
    activeRecipe("org.openrewrite.java.migrate.jakarta.JavaxMigrationToJakarta")
}
```

## Reading the Java standards series

| Topic | What the example covers |
| :--- | :--- |
| [Jakarta dependency injection](/en/posts/jsr-330-jakarta-inject-vs-spring-autowired/) | `@Inject`, qualifiers, providers, and Spring's injection pipeline |
| [Jakarta annotations](/en/posts/jsr-250-jakarta-annotations-lifecycle/) | Bean lifecycle callbacks and name-based resolution |
| [Jakarta Validation](/en/posts/jsr-380-jakarta-bean-validation/) | Request validation, method validation, and custom constraints |
| [JPA and JTA](/en/posts/jsr-338-jpa-and-jsr-907-jta-transactions/) | Persistence providers and transaction boundaries |
| [Jakarta Servlet](/en/posts/jsr-340-jakarta-servlet-filter-vs-interceptor/) | Containers, filters, and MVC interceptors |
| [JCache](/en/posts/jsr-107-jcache-spring-cache-abstraction/) | Portable caching APIs and Spring's cache abstraction |
| [Java Time](/en/posts/jsr-310-java-time-api-and-clock-testing/) | Date and time types and deterministic clock tests |
| [Java Memory Model](/en/posts/jsr-133-java-memory-model-happens-before/) | Visibility, ordering, and happens-before |
| [Java concurrency](/en/posts/jsr-166-java-util-concurrent-and-flow/) | Executors, futures, and Flow |
| [Annotation processing](/en/posts/jsr-269-pluggable-annotation-processing/) | Compile-time generation, MapStruct, and Lombok |
| [JSpecify](/en/posts/jsr-305-to-jspecify-java-nullability/) | Java nullness contracts and Kotlin interop |

When an upgrade breaks one of these layers, identify the API in the import, the provider on the runtime classpath, and the framework adapter on the call path. Check the dependency graph for both EE namespaces before changing application behavior.
