---
title: "Spring Boot Gradle actions for WAR, Application, and Kotlin"
description: "See how Spring Boot's Gradle plugin reacts to war, application, and Kotlin plugins to wire bootWar, boot distributions, Kotlin versions, and javaParameters."
date: 2026-08-25 10:00:00 +0900
tags: [gradle, spring-boot, kotlin, build-tools, java]
alt_url: /posts/spring-boot-gradle-plugin-war-application-kotlin/
mermaid: true
---

> When you apply `war`, `application`, or `org.jetbrains.kotlin.jvm` alongside `org.springframework.boot`, the plugin fires `WarPluginAction`, `ApplicationPluginAction`, and `KotlinPluginAction` to reshape packaging and compiler defaults. This post verifies `WEB-INF/lib-provided/` isolation, `installBootDist` single-JAR scripts, Kotlin version alignment, and `-java-parameters` with live builds and bytecode checks.

> All builds, command outputs, and bytecode checks below ran on **macOS (Apple Silicon)** with **Gradle 8.14.8**, **OpenJDK 21.0.12.1 LTS**, **Spring Boot 3.5.16**, **`io.spring.dependency-management` 1.1.7**, and the **Kotlin JVM plugin 2.1.21**. External standalone Apache Tomcat deployment, Windows `.bat` execution, and AOT builds were not run in this test environment.
{: .prompt-info }

Adding `war`, `application`, or `kotlin("jvm")` to a Spring Boot Gradle build immediately introduces new tasks and compiler flags without extra DSL configuration. As covered in [Spring Boot Gradle plugin reactive actions for Java and BOMs](/en/posts/spring-boot-gradle-plugin-reactive-java-action/), `SpringBootPlugin.apply()` registers `plugins.withType(...)` callbacks so each `PluginApplicationAction` activates only when its target plugin is present.

Here is what `WarPluginAction`, `ApplicationPluginAction`, and `KotlinPluginAction` actually configure under the hood, and where their defaults can surprise you.

## How Spring Boot reacts to WAR, Application, and Kotlin plugins

In `spring-boot-gradle-plugin-3.5.16`, `SpringBootPlugin.apply(Project)` registers seven `PluginApplicationAction` callbacks. Three of them handle WAR packaging, distribution archives, and Kotlin builds:

```mermaid
flowchart TD
    A["SpringBootPlugin.apply()"] --> B["Register plugins.withType() callbacks"]
    B -->|"WarPlugin applied"| C["WarPluginAction\nbootWar and lib-provided isolation"]
    B -->|"ApplicationPlugin applied"| D["ApplicationPluginAction\nboot distribution and jvmArgs"]
    B -->|"KotlinPluginWrapper applied"| E["KotlinPluginAction\nkotlin.version and javaParameters"]
```

Because `withType()` triggers regardless of declaration order, placing `org.springframework.boot` before or after `war`, `application`, or `kotlin("jvm")` produces the same configuration.

## How WarPluginAction builds a dual-purpose executable WAR

Teams that deploy to an external servlet container while still running the same artifact locally often add Gradle's `war` plugin. When `WarPluginAction` detects `WarPlugin`, it registers `bootWar`, sets `archiveClassifier = "plain"` on the standard `war` task so filenames don't collide, and updates `bootArchives` to publish the executable `.war`. Running `assemble` then executes both `bootWar` and `war`.

```kotlin
// build.gradle.kts
plugins {
    java
    war
    id("org.springframework.boot") version "3.5.16"
    id("io.spring.dependency-management") version "1.1.7"
}

java {
    toolchain {
        languageVersion = JavaLanguageVersion.of(21)
    }
}

repositories {
    mavenCentral()
}

dependencies {
    implementation("org.springframework.boot:spring-boot-starter-web")
    providedRuntime("org.springframework.boot:spring-boot-starter-tomcat")
}
```

For an external servlet container to bootstrap the application, add a `SpringBootServletInitializer` subclass:

```java
// src/main/java/com/example/war/ServletInitializer.java
package com.example.war;

import org.springframework.boot.builder.SpringApplicationBuilder;
import org.springframework.boot.web.servlet.support.SpringBootServletInitializer;

public class ServletInitializer extends SpringBootServletInitializer {

    @Override
    protected SpringApplicationBuilder configure(SpringApplicationBuilder application) {
        return application.sources(DemoWarApplication.class);
    }
}
```

Inspecting both WAR archives produced by `./gradlew assemble --no-daemon` shows how `providedRuntime` isolates embedded Tomcat:

| Property | `bootWar` (`exp-war-0.0.1-SNAPSHOT.war`) | `war` (`exp-war-0.0.1-SNAPSHOT-plain.war`) |
| :--- | :--- | :--- |
| `archiveClassifier` | `""` (registered in `bootArchives`) | `"plain"` (`WarPluginAction.classifyWarTask`) |
| Archive size | 20M | 14M |
| `MANIFEST.MF` `Main-Class` | `org.springframework.boot.loader.launch.WarLauncher` | None (`Manifest-Version: 1.0` only) |
| `WEB-INF/lib/` JAR count | 26 (Tomcat JARs: **0**) | 29 (includes 4 empty starter JARs; excludes `providedRuntime`) |
| `WEB-INF/lib-provided/` JAR count | **4** (3 `tomcat-embed-*` JARs + `jakarta.annotation-api`) | **0** (directory absent) |
| Standalone `java -jar` run | Supported (`WarLauncher` loads `lib-provided`) | Fails (`no main manifest attribute`) |

Checking the manifest and `WEB-INF/lib-provided/` inside the `bootWar` archive confirms the layout:

```text
# unzip -p build/libs/exp-war-0.0.1-SNAPSHOT.war META-INF/MANIFEST.MF
Manifest-Version: 1.0
Main-Class: org.springframework.boot.loader.launch.WarLauncher
Start-Class: com.example.war.DemoWarApplication
Spring-Boot-Version: 3.5.16
Spring-Boot-Classes: WEB-INF/classes/
Spring-Boot-Lib: WEB-INF/lib/

# jar tf build/libs/exp-war-0.0.1-SNAPSHOT.war | grep '^WEB-INF/lib-provided/'
WEB-INF/lib-provided/
WEB-INF/lib-provided/jakarta.annotation-api-2.1.1.jar
WEB-INF/lib-provided/tomcat-embed-websocket-10.1.55.jar
WEB-INF/lib-provided/tomcat-embed-core-10.1.55.jar
WEB-INF/lib-provided/tomcat-embed-el-10.1.55.jar
```

Zero Tomcat JARs land in `WEB-INF/lib/`, while the four servlet container dependencies stay isolated in `WEB-INF/lib-provided/`. An external servlet container ignores `WEB-INF/lib-provided/` and avoids classpath clashes, whereas `java -jar` invokes `WarLauncher`, which adds `WEB-INF/lib-provided/` to the runtime classpath and boots embedded Tomcat.

Running `java -jar build/libs/exp-war-0.0.1-SNAPSHOT.war --server.port=18087` started embedded Tomcat in 0.588 seconds and returned `ok-from-boot-war` from `/ping`. This test verified the archive structure, `ServletInitializer.class` packaging, and standalone `java -jar` execution; deploying the `.war` into a separate standalone Apache Tomcat 10.1.x server was outside this local test run.

## How ApplicationPluginAction wires the boot distribution

When you apply Gradle's `application` plugin to generate start scripts and `.tar`/`.zip` bundles, `ApplicationPluginAction` creates a second distribution named `boot` (`distributions["boot"]`, base name `<project>-boot`) alongside Gradle's default `main` distribution. It registers `bootStartScripts`, `bootDistTar`, `bootDistZip`, and `installBootDist`.

```kotlin
// build.gradle.kts
plugins {
    application
    id("org.springframework.boot") version "3.5.16"
    id("io.spring.dependency-management") version "1.1.7"
}

application {
    mainClass = "com.example.app.DemoAppApplication"
    applicationDefaultJvmArgs = listOf("-Ddemo.greeting=hello-from-application-plugin")
}

dependencies {
    implementation("org.springframework.boot:spring-boot-starter-web")
}
```

`ApplicationPluginAction` also propagates `application.applicationDefaultJvmArgs` into `bootRun` and `bootTestRun` `jvmArgs`, not just the generated start scripts.

Running `./gradlew installBootDist installDist bootDistZip distZip --no-daemon` highlights the difference between the two distributions:

| Property | `installBootDist` (`distributions["boot"]`) | `installDist` (`distributions["main"]`) |
| :--- | :--- | :--- |
| Install directory | `build/install/exp-application-boot/` | `build/install/exp-application/` |
| Distribution ZIP size | 18M (`exp-application-boot-0.0.1-SNAPSHOT.zip`) | 18M (`exp-application-0.0.1-SNAPSHOT.zip`) |
| `lib/` contents | **1 fat `bootJar`** (20M) | **35 separate JARs** (`-plain.jar` + 34 dependencies) |
| Start script size | `bin/exp-application` 5.2K (`.bat` 2.2K) | `bin/exp-application` 10K (`.bat` 4.4K) |
| Launch command | `java $DEFAULT_JVM_OPTS ... -jar "$JARPATH"` | Long `CLASSPATH=...` listing all 35 JARs |

Instead of assembling a sprawling `CLASSPATH` across 35 loose JARs, `bootStartScripts` uses a custom template that launches the single `bootJar` with `-jar "$JARPATH"`. Running the installed script passes `applicationDefaultJvmArgs` straight to the JVM:

```text
# ./build/install/exp-application-boot/bin/exp-application --spring.main.web-application-type=none
... INFO ... com.example.app.DemoAppApplication : Started DemoAppApplication in 0.382 seconds (process running for 0.547)
DEMO_OUTPUT greeting=hello-from-application-plugin
```

Because these checks ran on macOS, I verified that `exp-application.bat` was generated (2.2K vs 4.4K) but didn't execute the `.bat` script on Windows.

## How KotlinPluginAction aligns versions and enables javaParameters

Spring Boot 3.5.16's BOM (`spring-boot-dependencies:3.5.16`) still declares `<kotlin.version>1.9.25</kotlin.version>`. Yet if you apply Kotlin `2.1.21` and declare versionless `implementation("org.jetbrains.kotlin:kotlin-reflect")`, Gradle resolves `2.1.21` instead of downgrading to `1.9.25`.

Disassembling `KotlinPluginAction` from `spring-boot-gradle-plugin-3.5.16.jar` with `javap -c` shows three steps executed whenever `KotlinPluginWrapper` is applied:

1. `configureKotlinVersionProperty(Project)`: If `project.extra.has("kotlin.version")` is `false`, it sets `project.extra["kotlin.version"]` to the applied Kotlin plugin version (`2.1.21`).
2. `enableJavaParametersOption(Project)`: It configures every `KotlinCompile` task with `javaParameters = true`.
3. `repairDamageToAotCompileConfigurations(Project)`: If `org.springframework.boot.aot` is also applied, it repairs AOT compile configurations (verified only in bytecode here; an AOT build wasn't executed).

Testing three dependency setups exposes a subtle difference between `io.spring.dependency-management` and Gradle's native `platform()`:

```kotlin
// kotlin-with-dm/build.gradle.kts
plugins {
    kotlin("jvm") version "2.1.21"
    id("org.springframework.boot") version "3.5.16"
    id("io.spring.dependency-management") version "1.1.7"
}

dependencies {
    implementation("org.springframework.boot:spring-boot-starter")
    implementation("org.jetbrains.kotlin:kotlin-reflect")
}
```

| Scenario | `project.extra["kotlin.version"]` | `kotlin-stdlib` resolved | `kotlin-reflect` resolved | `javaParameters` |
| :--- | :--- | :--- | :--- | :--- |
| `io.spring.dependency-management` (default) | `2.1.21` (auto-set) | `2.1.21` (`selected by rule`) | `2.1.21` (`Selected by rule`) | `true` |
| DM + `-Pkotlin.version=2.0.21` | `2.0.21` (user value kept) | — | `2.0.21` (`2.1.21 -> 2.0.21`) | `true` |
| `platform(SpringBootPlugin.BOM_COORDINATES)` | `2.1.21` (set, not read by `platform()`) | `2.1.21` (`1.9.25 -> 2.1.21`) | `2.1.21` (`1.9.25 -> 2.1.21`) | `true` |

With `io.spring.dependency-management`, the plugin reads `project.extra["kotlin.version"]` and overrides the BOM property, so both `kotlin-stdlib` and `kotlin-reflect` resolve to `2.1.21` via `Selected by rule`. If you pass `-Pkotlin.version=2.0.21`, `extra.has("kotlin.version")` is already `true`, so `KotlinPluginAction` leaves your override intact and `kotlin-reflect` resolves to `2.0.21`.

With Gradle's native `platform(SpringBootPlugin.BOM_COORDINATES)`, the resolution path changes:

```text
# ./gradlew :kotlin-with-platform:dependencyInsight --configuration compileClasspath --dependency kotlin-reflect --no-daemon --quiet
org.jetbrains.kotlin:kotlin-reflect:2.1.21
   Selection reasons:
      - By constraint
      - By conflict resolution: between versions 2.1.21 and 1.9.25

org.jetbrains.kotlin:kotlin-reflect:1.9.25 -> 2.1.21
\--- org.springframework.boot:spring-boot-dependencies:3.5.16
```

`platform()` ignores `project.extra["kotlin.version"]`. The BOM's `1.9.25` constraint enters the graph, and Gradle picks `2.1.21` only through standard conflict resolution (`between versions 2.1.21 and 1.9.25`). That works when the Kotlin plugin is newer than the BOM, but `-Pkotlin.version` won't downgrade or pin Kotlin libraries when you rely on `platform()`.

To verify `enableJavaParametersOption`, I compiled `DemoKotlinApplication.kt` with no manual `freeCompilerArgs` and inspected the bytecode with `javap -v`:

```text
# javap -v kotlin-with-dm/build/classes/kotlin/main/com/example/kt/DemoKotlinApplication.class | grep -A 6 "MethodParameters:"
    MethodParameters:
      Name                           Flags
      userName
      repeatCount
```

The `MethodParameters` attribute retains `userName` and `repeatCount` automatically, which Spring MVC (`@RequestParam`, `@PathVariable`) and Jackson rely on for parameter name reflection.

## Choosing the right packaging and Kotlin dependency setup

Each reactive action solves a concrete deployment or build constraint, so match the plugin to how you actually ship the service:

| Use case | Recommended setup | Why |
| :--- | :--- | :--- |
| Containers (Docker, Kubernetes) | Default `bootJar` (`java` plugin only) | Simplest artifact for layered JARs or Buildpacks without extra scripts or WAR boilerplate |
| External Tomcat/JBoss plus local standalone run | `war` + `providedRuntime` + `ServletInitializer` | `bootWar` isolates Tomcat in `WEB-INF/lib-provided/` so both modes work from one archive |
| VM or bare-metal delivery with shell scripts and JVM flags | `application` + `bootDistZip`/`installBootDist` | Bundles a single `bootJar` with a short `-jar` wrapper and shared `DEFAULT_JVM_OPTS` |
| Kotlin builds that override versions via `-Pkotlin.version` | Keep `io.spring.dependency-management` | Respects `extra["kotlin.version"]` set by `KotlinPluginAction` or user properties |
| Multi-module Gradle builds using Version Catalogs and native constraints | `platform(SpringBootPlugin.BOM_COORDINATES)` | Avoids `extra` property coupling and keeps Gradle's standard conflict resolution rules |

Know **when not to use these plugins**. Don't add `war` to a greenfield containerized service—it leaves you maintaining a `ServletInitializer` and extra `-plain.war` artifacts you never deploy. Skip the `application` plugin if your Dockerfile already invokes `java -jar app.jar` directly, since `installDist` and wrapper scripts add build overhead without value. And if you migrate from `io.spring.dependency-management` to `platform()`, don't expect `kotlin.version` in `gradle.properties` to control resolved Kotlin artifacts.

## Production pitfalls and verification checklist

> **Warning**: If you apply `war` without moving `spring-boot-starter-tomcat` to `providedRuntime`, Tomcat JARs land in `WEB-INF/lib/` and conflict with an external servlet container. Likewise, if your CI pipeline runs `installDist` or `distZip` instead of `installBootDist` or `bootDistZip`, you ship 35 loose JARs and a long `CLASSPATH` script instead of the single `bootJar` bundle.
{: .prompt-warning }

Before rolling out changes that touch these plugins, run through four quick checks:

- **Verify `WEB-INF/lib-provided/` in WAR builds**: Run `jar tf build/libs/*.war | grep tomcat` and confirm zero Tomcat JARs appear under `WEB-INF/lib/`.
- **Check which distribution task CI publishes**: Confirm your release workflow calls `bootDistZip` or `installBootDist`, and check that `applicationDefaultJvmArgs` matches what you want in both `bootRun` and the generated scripts.
- **Inspect Kotlin resolution after switching to `platform()`**: Run `./gradlew dependencyInsight --configuration compileClasspath --dependency kotlin-reflect` to confirm whether `Selected by rule` or conflict resolution picked the version.
- **Remove redundant `-java-parameters` flags**: Since `KotlinPluginAction` already sets `javaParameters = true` on `KotlinCompile` tasks, you can drop duplicate manual compiler flags from `build.gradle.kts`.

{% linkpreview "https://docs.spring.io/spring-boot/gradle-plugin/reacting.html" %}
