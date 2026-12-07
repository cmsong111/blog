---
title: "Spring Boot Gradle plugin wiring for AOT, BuildInfo, and SBOM"
description: "How the Spring Boot Gradle plugin wires AOT processing, reproducible bootBuildInfo, and CycloneDX SBOM packaging, plus JAR path and version traps."
date: 2026-08-23 10:00:00 +0900
tags: [gradle, spring-boot, build-tools, aot, sbom]
alt_url: /posts/spring-boot-gradle-plugin-aot-buildinfo-sbom/
mermaid: true
---

> The `org.springframework.boot` Gradle plugin extends its reactive wiring well beyond `java` and BOMs. It detects `org.graalvm.buildtools.native` and `org.cyclonedx.bom` to plug AOT code generation, build metadata, and SBOM packaging straight into `bootJar`—but JAR path relocation and plugin version boundaries can silently break caching or drop your SBOM.

> All commands, outputs, and bytecode checks below were verified on **Gradle 8.14.3** (Kotlin DSL), **OpenJDK 21.0.12.1 LTS** (standard JVM), **Spring Boot 3.5.16**, **`io.spring.dependency-management` 1.1.7**, **`org.graalvm.buildtools.native` 0.10.6**, and **`org.cyclonedx.bom` 2.3.1 / 2.4.1 / 3.6.1**. Because GraalVM `native-image` wasn't installed locally, `nativeCompile` and Docker-based `bootBuildImage` were not executed.
{: .prompt-info }

In [my previous breakdown of Spring Boot's reactive Gradle plugin architecture](/en/posts/spring-boot-gradle-plugin-reactive-java-action/), I showed how `PluginApplicationAction` callbacks react to `java` and dependency-management plugins to wire `bootJar` and classpaths. The same mechanism powers three packaging features teams rely on in production: **Ahead-of-Time (AOT) processing**, **`bootBuildInfo` metadata**, and **CycloneDX SBOM packaging**.

Because these integrations wire themselves automatically, three subtle behaviors catch teams off guard on Spring Boot 3.5.16. Here is what actually happens under the hood and how to verify each piece.

```mermaid
flowchart TD
    A["Apply org.springframework.boot"] --> B["NativeImagePluginAction"]
    A --> C["springBoot.buildInfo DSL"]
    A --> D["CycloneDxPluginAction"]
    B -->|"processAot · aotClasses"| E["bootJar packaging"]
    C -->|"bootBuildInfo → classes"| E
    D -->|"cyclonedxBom → processResources"| E
    E -->|"BootJar.moveMetaInfToRoot"| F["JAR root META-INF/*"]
```

## How NativeImagePluginAction wires Spring Boot AOT

Adding `org.graalvm.buildtools.native` to `build.gradle.kts` activates Spring Boot's AOT pipeline without declaring `org.springframework.boot.aot` yourself.

```kotlin
// build.gradle.kts
plugins {
    java
    id("org.springframework.boot") version "3.5.16"
    id("io.spring.dependency-management") version "1.1.7"
    id("org.graalvm.buildtools.native") version "0.10.6"
}
```

Inspecting the registered plugins and source sets before and after adding `0.10.6` shows `NativeImagePluginAction` reacting to `org.graalvm.buildtools.gradle.NativeImagePlugin` and immediately applying `SpringBootAotPlugin`:

```text
# Before adding org.graalvm.buildtools.native
PLUGIN: org.springframework.boot.gradle.plugin.SpringBootPlugin
SOURCESET: main
SOURCESET: test

# After adding org.graalvm.buildtools.native 0.10.6
PLUGIN: org.springframework.boot.gradle.plugin.SpringBootPlugin
PLUGIN: org.graalvm.buildtools.gradle.NativeImagePlugin$Inject
PLUGIN: org.springframework.boot.gradle.plugin.SpringBootAotPlugin
SOURCESET: aot
SOURCESET: aotTest
SOURCESET: main
SOURCESET: test
```

Diffing `./gradlew tasks --all --no-daemon` reveals 20 newly registered tasks, including the AOT and GraalVM lifecycle tasks:

```diff
+aotClasses - Assembles aot classes.
+aotTestClasses - Assembles aot test classes.
+collectReachabilityMetadata - Obtains native reachability metadata for the runtime classpath configuration
+compileAotJava - Compiles aot Java source.
+compileAotTestJava - Compiles aot test Java source.
+nativeCompile - Compiles a native image for the main binary
+processAot
+processTestAot
```

You don't need a GraalVM JDK to run AOT code generation and compilation. On standard OpenJDK 21 LTS, `./gradlew processAot compileAotJava --no-daemon` boots the application context in AOT mode, generates bean definition code, and compiles it into `build/classes/java/aot/`:

```text
> Task :compileJava
> Task :processResources NO-SOURCE
> Task :classes
> Task :resolveMainClassName
> Task :processAot
  :: Spring Boot ::               (v3.5.16)
  INFO ... com.example.demo.DemoApplication : Starting DemoApplication using Java 21.0.12.1 ...
> Task :compileAotJava

BUILD SUCCESSFUL in 8s
4 actionable tasks: 4 executed
```

For a minimal web app, `processAot` generated 55 Java source files under `build/generated/aotSources/` and 3 native metadata files under `build/generated/aotResources/META-INF/native-image/`:

```text
build/generated/aotSources/com/example/demo/DemoApplication__ApplicationContextInitializer.java
build/generated/aotSources/com/example/demo/DemoApplication__BeanDefinitions.java
build/generated/aotSources/com/example/demo/DemoApplication__BeanFactoryRegistrations.java
... (55 files total)

build/generated/aotResources/META-INF/native-image/com.example/s4-native-aot/native-image.properties
build/generated/aotResources/META-INF/native-image/com.example/s4-native-aot/reflect-config.json
build/generated/aotResources/META-INF/native-image/com.example/s4-native-aot/resource-config.json
```

Inside `DemoApplication__BeanDefinitions.java`, Spring replaces runtime reflection with direct constructor references:

```java
// build/generated/aotSources/com/example/demo/DemoApplication__BeanDefinitions.java
@Generated
public class DemoApplication__BeanDefinitions {
  public static BeanDefinition getDemoApplicationBeanDefinition() {
    RootBeanDefinition beanDefinition = new RootBeanDefinition(DemoApplication.class);
    beanDefinition.setInstanceSupplier(DemoApplication::new);
    return beanDefinition;
  }
}
```

Running `./gradlew bootJar --no-daemon` automatically chains `processAot` → `compileAotJava` → `aotClasses` → `collectReachabilityMetadata` → `bootJar`. The resulting JAR carries `Spring-Boot-Native-Processed: true` in `META-INF/MANIFEST.MF` alongside the compiled AOT classes and `META-INF/native-image/` resources:

```text
Manifest-Version: 1.0
Spring-Boot-Native-Processed: true
Main-Class: org.springframework.boot.loader.launch.JarLauncher
Start-Class: com.example.demo.DemoApplication
Spring-Boot-Version: 3.5.16
```

Keep in mind the boundary of this test: standard OpenJDK 21 validates AOT generation, compilation, and `bootJar` packaging, but doesn't run `./gradlew nativeCompile` or Docker-based `./gradlew bootBuildImage`. Measuring binary size or native startup time still requires a GraalVM JDK 21 environment.

## Generating bootBuildInfo for reproducible builds

Declaring `springBoot { buildInfo { ... } }` registers the `bootBuildInfo` task and wires `classes.dependsOn(bootBuildInfo)` automatically. On every build, Gradle writes `build/resources/main/META-INF/build-info.properties` and bundles it into `bootJar` for Actuator's `/actuator/info` endpoint.

Two details in Spring Boot 3.5.16 contradict common assumptions from older tutorials.

### 1. The packaged file lives at JAR root `META-INF/`, not `BOOT-INF/classes/`

Because `bootBuildInfo` writes under `build/resources/main/META-INF/`, many CI checks look for `BOOT-INF/classes/META-INF/build-info.properties` inside the fat JAR. Running `unzip -p` on that path fails with `caution: filename not matched`.

In Spring Boot 3.5.16, `BootJar.moveMetaInfToRoot` relocates `META-INF/*` resources (excluding `META-INF/aop.xml`, `*.kotlin_module`, and `META-INF/services/**`) to the **JAR root**. You can verify the byte-for-byte match directly:

```bash
diff -u build/resources/main/META-INF/build-info.properties \
  <(unzip -p build/libs/s5-buildinfo-0.0.1-SNAPSHOT.jar META-INF/build-info.properties)
# Exit code: 0
```

### 2. Setting `time = null` no longer omits `build.time`

By default, `bootBuildInfo` writes `build.time=2026-12-07T12\:24\:05.340683Z` on every run. A changing timestamp invalidates downstream task hashes and hurts [Gradle build cache hit rates](/en/posts/gradle-remote-build-cache-docker-ci-local/).

Many Spring Boot 2.x guides recommend `properties { time = null }` to drop the timestamp. On Spring Boot 3.5.16, that idiom no longer works: running `clean bootBuildInfo` twice with `time = null` still writes a fresh `build.time` and produces different SHA-256 hashes (`07d46ff4...` vs `f905b5d9...`).

Inspecting `BuildInfoProperties` bytecode explains why. `time` is a Gradle `Property<String>`, and `getTimeIfNotExcluded()` falls back to `creationTime` (`Instant.now()`) whenever the property is empty. To strip `build.time` in Spring Boot 3.x, exclude it explicitly via `excludes`:

```kotlin
// build.gradle.kts
springBoot {
    buildInfo {
        excludes.set(setOf("time"))
        properties {
            artifact = "demo-service"
            version = "1.2.3"
            group = "com.example.demo"
            name = "Demo Service"
            additional.set(mapOf(
                "git.commit" to "abc1234",
                "team" to "platform"
            ))
        }
    }
}
```

With `excludes.set(setOf("time"))`, `build.time` disappears completely:

```properties
build.artifact=demo-service
build.git.commit=abc1234
build.group=com.example.demo
build.name=Demo Service
build.team=platform
build.version=1.2.3
```

Across repeated `clean` builds, the output keeps the exact same SHA-256 (`02079e080095556a584765734357ec28960ed61520068899d9356521bd5068f6`). Incremental builds report `> Task :bootBuildInfo UP-TO-DATE`, and a second run with `--configuration-cache` logs `Configuration cache entry reused.` alongside `UP-TO-DATE`.

| Configuration (Spring Boot 3.5.16) | `build.time` written? | SHA-256 across `clean` builds | Incremental build |
| :--- | :--- | :--- | :--- |
| Default (no `excludes`) | Yes (current timestamp) | Changes every run | Re-runs on input change |
| `properties { time = null }` | Yes (`creationTime` fallback) | Changes every run | Re-runs on input change |
| `buildInfo { excludes.set(setOf("time")) }` | No | Identical (`02079e08...`) | `UP-TO-DATE` |

> `BuildInfo` isn't annotated with `@CacheableTask`, so running `clean` with `--build-cache` re-executes `:bootBuildInfo` instead of pulling it `FROM-CACHE`. Even so, keeping its output bytes deterministic prevents downstream tasks from losing their cache hits.
{: .prompt-info }

## Automatic SBOM packaging with CycloneDxPluginAction and the 3.x trap

Since Spring Boot 3.3, adding `org.cyclonedx.bom` is enough to generate and package a CycloneDX SBOM inside `bootJar` without custom `Copy` tasks or manifest tweaks.

```kotlin
// build.gradle.kts
plugins {
    java
    id("org.springframework.boot") version "3.5.16"
    id("io.spring.dependency-management") version "1.1.7"
    id("org.cyclonedx.bom") version "2.4.1"
}
```

With `org.cyclonedx.bom` `2.3.1` or `2.4.1`, `./gradlew clean bootJar --no-daemon` triggers `CycloneDxPluginAction`, chaining `cyclonedxBom` → `processResources` → `classes` → `bootJar`:

```text
> Task :clean
> Task :compileJava
> Task :cyclonedxBom
> Task :processResources
> Task :classes
> Task :resolveMainClassName
> Task :bootJar
BUILD SUCCESSFUL in 9s
```

Just like `build-info.properties`, `BootJar.moveMetaInfToRoot` places the generated CycloneDX 1.6 JSON at the JAR root `META-INF/sbom/application.cdx.json` and writes two manifest attributes into `META-INF/MANIFEST.MF` (the JSON excerpt below is from the `2.3.1` run; `2.4.1` packages the same structure):

```text
# unzip -p build/libs/s6-cyclonedx-0.0.1-SNAPSHOT.jar META-INF/MANIFEST.MF
Manifest-Version: 1.0
Sbom-Format: CycloneDX
Sbom-Location: META-INF/sbom/application.cdx.json
Main-Class: org.springframework.boot.loader.launch.JarLauncher
Start-Class: com.example.demo.DemoApplication
Spring-Boot-Version: 3.5.16
```

```json
{
  "bomFormat" : "CycloneDX",
  "specVersion" : "1.6",
  "serialNumber" : "urn:uuid:714bc4e5-f931-41ce-bbbc-9ce91ea9fa54",
  "version" : 1,
  "metadata" : {
    "timestamp" : "2026-12-07T12:25:39Z",
    "tools" : {
      "components" : [
        {
          "type" : "application",
          "author" : "CycloneDX",
          "name" : "cyclonedx-gradle-plugin",
          "version" : "2.3.1"
        }
      ]
    }
  }
}
```

### Upgrading to CycloneDX 3.x (`3.6.1`) drops the SBOM silently

This is the easiest trap to hit when Renovate or Dependabot proposes plugin bumps. Change `org.cyclonedx.bom` from `2.4.1` to `3.6.1` and run `./gradlew clean bootJar --no-daemon`: **the build exits with code 0 and prints zero warnings**.

Yet `:cyclonedxBom` never ran. Both `Sbom-Format` and `Sbom-Location` disappear from `META-INF/MANIFEST.MF`, and `jar tf ... | grep -i sbom` returns nothing.

Comparing `CycloneDxPluginAction` bytecode against the classes inside `cyclonedx-gradle-plugin-3.6.1.jar` exposes the mismatch:

- **Classes expected by Spring Boot 3.5.16 `CycloneDxPluginAction`**: `org.cyclonedx.gradle.CycloneDxPlugin` (capital `D`) and `org.cyclonedx.gradle.CycloneDxTask`
- **Actual classes in CycloneDX 3.6.1**: `org.cyclonedx.gradle.CyclonedxPlugin` (lowercase `d`), `org.cyclonedx.gradle.CyclonedxDirectTask`, and `org.cyclonedx.gradle.CyclonedxAggregateTask`

Because `SpringBootPlugin` loads optional `PluginApplicationAction` implementations defensively and skips any action whose target plugin class isn't on the classpath, the rename turns into a silent no-op. For automatic SBOM wiring on Spring Boot 3.5.x, pin `org.cyclonedx.bom` to **2.x (`2.4.1`)**.

> **Warning**: If an automated dependency updater bumps `org.cyclonedx.bom` to 3.x on Spring Boot 3.5.x, your build stays green while shipping JARs with no SBOM. Add a CI assertion that verifies `META-INF/sbom/application.cdx.json` inside `bootJar`.
{: .prompt-warning }

## When to enable each feature and when to skip it

Each integration takes only a few lines to turn on, but each adds different build overhead and constraints.

| Feature | Trigger | Packaged artifacts (`bootJar`) | Good fit | Skip or defer when |
| :--- | :--- | :--- | :--- | :--- |
| **AOT (`NativeImagePluginAction`)** | Apply `org.graalvm.buildtools.native` | `aotSources`, `META-INF/native-image/*`, `Spring-Boot-Native-Processed: true` | Services targeting GraalVM native images or AOT startup optimization | Standard JVM services that don't need AOT startup gains and don't want `processAot` build time or reflection constraints |
| **BuildInfo (`bootBuildInfo`)** | Declare `springBoot { buildInfo { ... } }` | `META-INF/build-info.properties` | Exposing version and commit metadata via `/actuator/info` or logs | You don't read build metadata at runtime, or you omit `excludes` and hurt cache stability |
| **SBOM (`CycloneDxPluginAction`)** | Apply `org.cyclonedx.bom` 2.x | `META-INF/sbom/application.cdx.json`, `Sbom-*` in `MANIFEST.MF` | Production services audited by vulnerability scanners (e.g., Dependency-Track) | Throwaway internal prototypes, or builds running a standalone CycloneDX 3.x pipeline |

Avoid adding `org.graalvm.buildtools.native` to JVM-only services "just in case." Once applied, every `bootJar` invocation runs `processAot`, `compileAotJava`, and `collectReachabilityMetadata`, slowing down builds and failing whenever context initialization depends on runtime-only environment variables or external connections.

## Production pitfalls and pre-release checklist

Before rolling these settings out across your CI/CD pipelines, verify these four items:

1. **Check JAR root `META-INF/` paths**: Both `build-info.properties` and `application.cdx.json` live under JAR root `META-INF/`, not `BOOT-INF/classes/META-INF/`. Point inspection scripts at `unzip -p build/libs/*.jar META-INF/build-info.properties`.
2. **Use `excludes.set(setOf("time"))` instead of `time = null`**: Verify reproducibility by running two `clean` builds and comparing `shasum -a 256` on `build/resources/main/META-INF/build-info.properties`.
3. **Pin `org.cyclonedx.bom` to 2.x on Spring Boot 3.5.x and assert SBOM presence in CI**: Guard against silent skips with a post-build check such as `jar tf build/libs/*.jar | grep -q '^META-INF/sbom/application.cdx.json$'`.
4. **Separate JVM AOT checks from GraalVM native builds**: Standard OpenJDK 21 CI catches AOT code-generation errors via `processAot compileAotJava`, but missing reflection hints and native link failures still require a dedicated GraalVM `nativeCompile` and `nativeTest` job.

## References

{% linkpreview "https://docs.spring.io/spring-boot/gradle-plugin/packaging.html" %}

{% linkpreview "https://docs.spring.io/spring-boot/gradle-plugin/integrating-with-actuator.html" %}

{% linkpreview "https://docs.spring.io/spring-boot/gradle-plugin/aot.html" %}
