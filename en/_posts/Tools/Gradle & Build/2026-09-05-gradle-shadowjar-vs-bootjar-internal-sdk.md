---
title: "Comparing Gradle shadowJar and bootJar for internal SDKs"
description: "Compare Gradle shadowJar and Spring Boot bootJar layouts, fix mergeServiceFiles drops, isolate conflicts with relocate, and publish clean Nexus POMs."
date: 2026-09-05 10:00:00 +0900
tags: [gradle, spring-boot, build-tools, java]
alt_url: /posts/gradle-shadowjar-vs-bootjar-internal-sdk/
mermaid: true
---

> Spring Boot's `bootJar` packs nested JARs for standalone apps, which makes it a poor fit for shared internal SDKs across multiple repositories. Combining `com.gradleup.shadow` with `relocate`, `duplicatesStrategy = INCLUDE` + `mergeServiceFiles()`, and `components["shadow"]` lets you publish an SDK to Nexus that coexists with conflicting consumer dependencies.

> All build outputs, bytecode diffs, and runtime checks below were run on **Gradle 8.14.3, OpenJDK 21, Spring Boot 3.5.0, `com.gradleup.shadow` 9.2.2, Guava 33.4.0-jre / 18.0, and SLF4J 2.0.16**. Nexus publishing was verified against a local file-based Maven repository to test `.pom`, Gradle Module Metadata (`.module`), and consumer resolution without a live HTTP server.
{: .prompt-info }

## Why internal SDKs use shadowJar instead of bootJar

When multiple microservices live in separate repositories, platform teams often package shared authentication, logging, or HTTP client logic into an internal SDK and publish it to Sonatype Nexus. The first packaging question is usually whether to build with Spring Boot's `bootJar` or the `com.gradleup.shadow` plugin's `shadowJar`. Both bundle dependencies into a single JAR, but their internal layouts serve different jobs.

Building the same project (`spring-boot-starter` plus `com.google.guava:guava:33.4.0-jre`) with both tasks and inspecting `jar tf` and `MANIFEST.MF` shows the structural split right away.

```text
=== BOOTJAR MANIFEST ===
Main-Class: org.springframework.boot.loader.launch.JarLauncher
Start-Class: com.company.demo.DemoApplication
Spring-Boot-Version: 3.5.0
Spring-Boot-Classes: BOOT-INF/classes/
Spring-Boot-Lib: BOOT-INF/lib/

=== BOOTJAR LAYOUT (sample) ===
org/springframework/boot/loader/launch/JarLauncher.class
BOOT-INF/classes/com/company/demo/DemoApplication.class
BOOT-INF/lib/guava-33.4.0-jre.jar
BOOT-INF/lib/spring-core-6.2.7.jar

=== SHADOWJAR MANIFEST ===
Main-Class: com.company.demo.DemoApplication
Multi-Release: true

=== SHADOWJAR LAYOUT (sample) ===
com/company/demo/DemoApplication.class
com/google/common/base/Strings.class
org/springframework/boot/SpringApplication.class
```

`bootJar` keeps dependency JARs intact under `BOOT-INF/lib/*.jar` and boots through `org.springframework.boot.loader.launch.JarLauncher` (the Spring Boot 3.2+ launcher package). That layout works well for executable services, but other Gradle builds can't consume a `bootJar` as a standard library dependency, and `bootJar` provides no package relocation API.

`shadowJar` unpacks every dependency and flattens all `.class` files into the root namespace. In this test, both artifacts weighed 14 MB, yet `bootJar` held **154** ZIP entries while `shadowJar` held **10,146**. Because classes sit at the root, any JVM consumer can put the JAR directly on its classpath, and Shadow can rewrite internal package references with `relocate`.

```mermaid
flowchart TD
    A["Shared source + deps (Guava 33.4.0)"] --> B["bootJar (154 entries)"]
    A --> C["shadowJar (10,146 entries)"]
    B --> D["Nested BOOT-INF/lib/*.jar + JarLauncher"]
    C --> E["Flattened root .class + relocate"]
    D --> F["Executable Spring Boot apps"]
    E --> G["Internal SDKs, CLIs, and agents"]
```

Use this matrix to pick the right packaging strategy:

| Criterion | `bootJar` (Spring Boot 3.5.0) | `shadowJar` (`com.gradleup.shadow` 9.2.2) | `java-platform` BOM |
| :--- | :--- | :--- | :--- |
| Archive layout | Nested `BOOT-INF/lib/*.jar` | Flattened root `.class` files | Metadata only (no JAR) |
| ZIP entries (same deps) | 154 | 10,146 | N/A |
| `Main-Class` | `JarLauncher` (delegates to `Start-Class`) | Direct application main class | N/A |
| Package relocation | Not supported | Supported (`relocate`) | Not supported |
| Best fit | Standalone Spring Boot services | Isolated internal SDKs, CLIs, Lambdas | Aligning shared versions across repos |

**When not to use `shadowJar`**: Running a Spring Boot application built with `shadowJar` and only `mergeServiceFiles()` starts up, but Spring Boot's `META-INF/spring.factories`, `AutoConfiguration.imports`, and default logging files aren't merged by default. In this test, logging silently fell back from Spring Boot's format to raw Logback output. Keep `bootJar` for executable Spring Boot apps, and use a `java-platform` BOM instead of shading whenever services should converge on one shared library version.

## The mergeServiceFiles() and duplicatesStrategy default trap

Bundling multiple modules or libraries into a shaded JAR often breaks `ServiceLoader` discovery. JDBC drivers, auth providers, and serializers each ship a file under `META-INF/services/<interface-name>`.

In `com.gradleup.shadow` 9.2.2, **both the default `shadowJar` task and custom `ShadowJar` tasks default to `duplicatesStrategy = DuplicatesStrategy.EXCLUDE`**. Calling `mergeServiceFiles()` without changing that strategy fails silently: Gradle's copy pipeline filters out duplicate files before `ServiceFileTransformer` ever sees them, so every provider after the first disappears.

Packing two modules (`:provider-oauth` and `:provider-jwt`) that both declare `META-INF/services/com.company.spi.AuthProvider` reproduces the drop cleanly:

```text
# Shadow 9.2.2 default (duplicatesStrategy = EXCLUDE) + mergeServiceFiles()
> Task :sdk-bundle:shadowJar
DEFAULT shadowJar duplicatesStrategy = EXCLUDE
--- META-INF/services/com.company.spi.AuthProvider ---
com.company.spi.oauth.OAuthProvider
--- java -jar output ---
Loaded providers (1): [oauth2 (com.company.spi.oauth.OAuthProvider)]
```

The build succeeds with no error, yet `JwtProvider` is missing at runtime. Set the task's `duplicatesStrategy` to `INCLUDE` so `mergeServiceFiles()` receives every matching SPI file, then restore `EXCLUDE` for all other resources via `filesNotMatching`.

```kotlin
// sdk-bundle/build.gradle.kts
plugins {
    java
    id("com.gradleup.shadow") version "9.2.2"
}

tasks.shadowJar {
    // 1. Switch from default EXCLUDE to INCLUDE so the transformer sees duplicate SPI files
    duplicatesStrategy = DuplicatesStrategy.INCLUDE

    // 2. Merge META-INF/services/** entries
    mergeServiceFiles()

    // 3. Keep EXCLUDE for non-SPI duplicate resources
    filesNotMatching("META-INF/services/**") {
        duplicatesStrategy = DuplicatesStrategy.EXCLUDE
    }
}
```

Rebuilding with this configuration merges both implementations and loads them via `ServiceLoader`:

```text
# duplicatesStrategy = INCLUDE + mergeServiceFiles() + filesNotMatching(...)
--- META-INF/services/com.company.spi.AuthProvider ---
com.company.spi.oauth.OAuthProvider
com.company.spi.jwt.JwtProvider
--- java -jar output ---
Loaded providers (2): [oauth2 (com.company.spi.oauth.OAuthProvider), jwt (com.company.spi.jwt.JwtProvider)]
```

## Isolating dependency conflicts at bytecode level with relocate

Multi-repo SDKs quickly run into diamond dependency conflicts. Consider a legacy consumer service pinned to `guava:18.0` (`strictly("18.0")`) because it still calls `Objects.firstNonNull` (removed in Guava 21), while the internal auth SDK uses `Strings.lenientFormat` from `guava:33.4.0-jre` (added in Guava 25.1).

If you publish an unrelocated SDK (`company-auth-sdk-unrelocated:1.0.0`), Gradle downgrades the SDK's transitive Guava to `18.0` to satisfy the consumer's constraint. Calling the SDK at runtime throws `NoSuchMethodError` and exits with code `1`:

```text
# :app-conflict:run (EXIT_CODE=1)
Consumer Guava source: file:/.../guava-18.0.jar
Consumer result: legacy-guava-18
Exception in thread "main" java.lang.NoSuchMethodError: 'java.lang.String com.google.common.base.Strings.lenientFormat(java.lang.String, java.lang.Object[])'
	at com.company.sdk.AuthTokenFormatter.formatHeader(AuthTokenFormatter.java:12)
	at com.company.app.ConsumerApp.main(ConsumerApp.java:15)
```

Adding `relocate("com.google.common", "com.company.sdk.shaded.guava")` rewrites both the archive paths and the JVM bytecode constant pool inside the SDK. Inspecting the relocated `company-auth-sdk-1.0.0.jar` with `jar tf` confirms **0** entries remain under `com/google/common/`, while **2,037** entries moved under `com/company/sdk/shaded/guava/`. Running `javap -c` on `AuthTokenFormatter.formatHeader` shows the rewritten call site:

```text
# Before relocate (company-auth-sdk-unrelocated-1.0.0.jar)
14: invokestatic  #9  // Method com/google/common/base/Strings.lenientFormat:(Ljava/lang/String;[Ljava/lang/Object;)Ljava/lang/String;

# After relocate (company-auth-sdk-1.0.0.jar)
14: invokestatic  #23 // Method com/company/sdk/shaded/guava/base/Strings.lenientFormat:(Ljava/lang/String;[Ljava/lang/Object;)Ljava/lang/String;
```

With the relocated SDK on the classpath, the same Guava `18.0` consumer runs cleanly (exit code `0`): the app loads `guava-18.0.jar`, and the SDK invokes its shaded copy.

```text
# :app-isolated:run (EXIT_CODE=0)
Consumer Guava source: file:/.../guava-18.0.jar
Consumer result: legacy-guava-18
[main] INFO com.company.sdk.AuthTokenFormatter - Formatted auth header for user=namju
SDK result: Bearer namju:ADMIN
```

Relocation has clear boundaries. Dynamic string reflection (`Class.forName("com.google.common...")`) and JNI native symbols can miss automatic rewriting. Also, never expose relocated types in your SDK's public method parameters or return types; keep shaded libraries strictly internal.

## Publishing clean POM and module metadata to Nexus with components["shadow"]

Relocating bytecode only solves half the problem if your published `.pom` and `.module` files still leak bundled dependencies. A common mistake is publishing `from(components["java"])` with `artifact(tasks.shadowJar)` attached. That leaves `guava:33.4.0-jre` in the POM, so consumers still pull the conflicting transitive dependency.

Publish `from(components["shadow"])` instead and split your dependency configurations by role:

- `implementation(...)`: Bundled and relocated inside the Shadow JAR, and stripped from the published `.pom` and `.module`.
- `shadow(...)` + `compileOnly(...)`: Excluded from the Shadow JAR and published as a `runtime` dependency for the consumer to supply. Shared facades like `slf4j-api`, `jakarta.*`, and Spring APIs belong here.

If you already organize single-repo build rules with [Gradle `build-logic` convention plugins](/en/posts/gradle-build-logic-convention-plugin-multimodule/), a multi-repo SDK publisher combines `java-library`, `maven-publish`, and `com.gradleup.shadow` like this:

```kotlin
// sdk-relocated/build.gradle.kts
plugins {
    `java-library`
    `maven-publish`
    id("com.gradleup.shadow") version "9.2.2"
}

group = "com.company"
version = "1.0.0"

dependencies {
    // Bundled + relocated into the Shadow JAR, stripped from published POM
    implementation("com.google.guava:guava:33.4.0-jre")

    // Kept out of the Shadow JAR, delegated to consumer runtime (POM runtime scope)
    shadow("org.slf4j:slf4j-api:2.0.16")
    compileOnly("org.slf4j:slf4j-api:2.0.16")
}

tasks.shadowJar {
    archiveClassifier.set("")
    duplicatesStrategy = DuplicatesStrategy.INCLUDE
    mergeServiceFiles()
    filesNotMatching("META-INF/services/**") {
        duplicatesStrategy = DuplicatesStrategy.EXCLUDE
    }
    relocate("com.google.common", "com.company.sdk.shaded.guava")
}

tasks.jar {
    archiveClassifier.set("plain")
}

publishing {
    publications {
        create<MavenPublication>("shadow") {
            artifactId = "company-auth-sdk"
            from(components["shadow"])
        }
    }
    repositories {
        maven {
            name = "companyNexus"
            url = uri("https://nexus.company.internal/repository/maven-releases/")
        }
    }
}
```

Publishing to the local Maven repository produces a `company-auth-sdk-1.0.0.pom` with `guava` gone and only `slf4j-api` retained at `runtime` scope. Inside the published JAR, `org/slf4j/` has **0** entries, so the consumer's `slf4j-simple:2.0.16` (or Logback in production) binds with no warnings.

```xml
<!-- company-auth-sdk-1.0.0.pom (generated via components["shadow"]) -->
<dependencies>
  <dependency>
    <groupId>org.slf4j</groupId>
    <artifactId>slf4j-api</artifactId>
    <version>2.0.16</version>
    <scope>runtime</scope>
  </dependency>
</dependencies>
```

Running `./gradlew dependencies --configuration runtimeClasspath` on the two consumer modules confirms the transitive graph difference:

```text
# Consumer :app-conflict runtimeClasspath (unrelocated SDK -> forced Guava downgrade)
+--- com.google.guava:guava:{strictly 18.0} -> 18.0
+--- com.company:company-auth-sdk-unrelocated:1.0.0
|    +--- com.google.guava:guava:33.4.0-jre -> 18.0
|    \--- org.slf4j:slf4j-api:2.0.16
\--- org.slf4j:slf4j-simple:2.0.16

# Consumer :app-isolated runtimeClasspath (relocated SDK -> no transitive Guava)
+--- com.google.guava:guava:{strictly 18.0} -> 18.0
+--- com.company:company-auth-sdk:1.0.0
|    \--- org.slf4j:slf4j-api:2.0.16
\--- org.slf4j:slf4j-simple:2.0.16
```

This local Maven repository test verifies `.pom` generation, `.module` metadata, and consumer dependency resolution. Against a live Nexus server, you'll also configure HTTP `credentials`, internal CA certificates, and release or SNAPSHOT overwrite rules.

## Production pitfalls and pre-release checklist

> **Three production caveats to check before rollout**
> 1. **Strict Gradle–Shadow version ranges**: `com.gradleup.shadow` pins tightly to Gradle versions. Gradle 8.11–8.x pairs with Shadow `9.0.x`–`9.2.x`; Shadow `9.3.0+` requires Gradle 9.0+, and `9.5.0+` requires Gradle 9.2+.
> 2. **Artifact size growth and `minimize()`**: Shading all of Guava grew `company-auth-sdk-1.0.0.jar` from a `1.2 KB` thin JAR to **3.3 MB**. Consider `minimize()` in production to drop unused classes, but protect dynamically loaded SPI or reflection targets with `exclude(dependency(...))` (not benchmarked separately in this test).
> 3. **Avoiding duplicate publication artifacts**: `com.gradleup.shadow` 9.x can also attach a shadow variant to the `java` component. When publishing only the `shadow` publication, set `tasks.jar { archiveClassifier.set("plain") }` or `shadow { addShadowVariantIntoJavaComponent = false }` to avoid filename collisions.
{: .prompt-warning }

Run through these five checks before pushing an internal SDK release to Nexus:

- [ ] Confirm with `jar tf` that 0 original relocated packages (`com/google/common/`) and 0 shared facade classes (`org/slf4j/`) appear inside the JAR.
- [ ] Run `unzip -p <sdk>.jar META-INF/services/<SPI>` to verify every service implementation survived merging.
- [ ] Run `javap -c` on key SDK classes to verify bytecode calls target the relocated package.
- [ ] Inspect the generated `.pom` and `.module` to confirm bundled dependencies are absent and `shadow(...)` dependencies appear under `runtime` scope.
- [ ] Verify that no public SDK method signatures expose relocated types.

{% linkpreview "https://gradleup.com/shadow/" %}

{% linkpreview "https://docs.spring.io/spring-boot/gradle-plugin/packaging.html" %}
