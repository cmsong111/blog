---
title: "Spring Boot Gradle plugin reactive actions for Java and BOMs"
description: "See how the Spring Boot Gradle plugin uses PluginApplicationAction to react to Java and dependency-management plugins and wire bootJar, classpaths, and BOMs."
date: 2026-08-22 10:00:00 +0900
tags: [gradle, spring-boot, build-tools, java]
alt_url: /posts/spring-boot-gradle-plugin-reactive-java-action/
mermaid: true
---

> Applying `org.springframework.boot` by itself creates neither `bootJar` nor `bootRun`. The plugin reacts to other Gradle plugins such as `java` and `io.spring.dependency-management` through `PluginApplicationAction` callbacks, wiring tasks, classpaths, and BOM constraints on demand.

> All commands, outputs, and source references below were verified on **Gradle 8.14.8**, **OpenJDK 21.0.12.1 LTS**, **Spring Boot 3.5.16**, and **`io.spring.dependency-management` 1.1.7**. Changes in Spring Boot 4.x or Gradle 9.x are outside this scope.
{: .prompt-info }

In multi-module Gradle builds, `org.springframework.boot` often surprises teams at first glance. A subproject declares the plugin yet has no `bootJar` task, versionless starter coordinates fail to resolve, or `spring-boot-devtools` disappears from tests and fat JARs without an explicit exclusion rule.

Every one of those behaviors comes from the plugin's reactive `PluginApplicationAction` design.

## Why applying org.springframework.boot alone creates no tasks

If you declare only `org.springframework.boot` in `build.gradle.kts` without `java` or another JVM plugin, Gradle registers zero executable Boot tasks.

```kotlin
// build.gradle.kts
plugins {
    id("org.springframework.boot") version "3.5.16"
}
```

Running `./gradlew tasks --all --no-daemon` lists only standard Gradle setup and help tasks—no `bootJar`, `bootRun`, `bootTestRun`, or `bootBuildImage`. Running `./gradlew dependencies --no-daemon` shows a single non-resolvable (`canBeResolved = false`, marked `(n)`) configuration:

```text
> Task :dependencies

------------------------------------------------------------
Root project 's1-boot-only'
------------------------------------------------------------

bootArchives - Configuration for Spring Boot archive artifacts. (n)
No dependencies
```

Inspecting `SpringBootPlugin.apply(Project)` in `spring-boot-gradle-plugin-3.5.16` explains why. `apply()` does only three things:

1. `createExtension(project)` registers the `springBoot` DSL extension.
2. `createBootArchivesConfiguration(project)` creates the `bootArchives` configuration.
3. `registerPluginActions(project, bootArchives)` registers seven `PluginApplicationAction` callbacks.

Those seven actions are `JavaPluginAction`, `WarPluginAction`, `DependencyManagementPluginAction`, `ApplicationPluginAction`, `KotlinPluginAction`, `NativeImagePluginAction`, and `CycloneDxPluginAction`. Each callback hooks into `project.getPlugins().withType(pluginClass, (plugin) -> action.execute(project))`.

```mermaid
flowchart TD
    A["SpringBootPlugin.apply()"] --> B["Create springBoot extension and bootArchives"]
    B --> C["Register 7 plugins.withType() callbacks"]
    C -->|"JavaPlugin applied"| D["JavaPluginAction\nbootJar, bootRun, dev/prod classpaths"]
    C -->|"DependencyManagementPlugin applied"| E["DependencyManagementPluginAction\nAuto-import BOM_COORDINATES"]
    C -->|"War, Application, Kotlin, Native, CycloneDX"| F["5 remaining actions react on demand"]
```

Because `withType()` fires whether the target plugin is applied before or after `org.springframework.boot`, plugin declaration order doesn't matter. Optional plugin classes missing from the buildscript classpath (such as Kotlin or GraalVM Native) are skipped quietly inside `withPluginClassOfAction` via `try / catch (Throwable)`.

## How JavaPluginAction wires tasks and classpaths

As soon as you add the `java` plugin, `JavaPluginAction` executes.

```kotlin
// build.gradle.kts (key excerpt)
import org.springframework.boot.gradle.plugin.SpringBootPlugin
import org.springframework.boot.gradle.tasks.bundling.BootJar

plugins {
    java
    id("org.springframework.boot") version "3.5.16"
}

dependencies {
    val bootBom = platform(SpringBootPlugin.BOM_COORDINATES)
    implementation(bootBom)
    developmentOnly(bootBom)
    testAndDevelopmentOnly(bootBom)

    implementation("org.springframework.boot:spring-boot-starter-web")
    developmentOnly("org.springframework.boot:spring-boot-devtools")
    testAndDevelopmentOnly("org.springframework.boot:spring-boot-docker-compose")
}
```

Running `./gradlew tasks --all --no-daemon` now shows `bootRun`, `bootTestRun`, `bootBuildImage`, `bootJar`, `resolveMainClassName`, and `resolveTestMainClassName`. At the same time, `JavaPluginAction` creates three configurations: `developmentOnly`, `testAndDevelopmentOnly` (introduced in Spring Boot 3.2.0), and `productionRuntimeClasspath`.

The call order inside `JavaPluginAction.execute()` drives how those classpaths stay isolated:

1. `configureProductionRuntimeClasspathConfiguration` copies `runtimeClasspath.getExtendsFrom()` into `productionRuntimeClasspath` and calls `shouldResolveConsistentlyWith(runtimeClasspath)`. **This runs before `runtimeClasspath` extends either dev configuration.**
2. `configureDevelopmentOnlyConfiguration` adds `runtimeClasspath.extendsFrom(developmentOnly)`.
3. `configureTestAndDevelopmentOnlyConfiguration` adds both `runtimeClasspath.extendsFrom(testAndDevelopmentOnly)` and `testImplementation.extendsFrom(testAndDevelopmentOnly)`.

Inspecting each classpath with `./gradlew dependencies --configuration <name> --no-daemon` confirms the split:

```text
=== runtimeClasspath ===
+--- org.springframework.boot:spring-boot-devtools -> 3.5.16
+--- org.springframework.boot:spring-boot-starter-web -> 3.5.16
\--- org.springframework.boot:spring-boot-docker-compose -> 3.5.16

=== testRuntimeClasspath ===
+--- org.springframework.boot:spring-boot-starter-web -> 3.5.16
\--- org.springframework.boot:spring-boot-docker-compose -> 3.5.16

=== productionRuntimeClasspath ===
+--- org.springframework.boot:spring-boot-starter-web -> 3.5.16
+--- org.springframework.boot:spring-boot-starter-web:{strictly 3.5.16} -> 3.5.16 (c)
```

Notice the `{strictly 3.5.16}` constraint (`(c)`) on `productionRuntimeClasspath`. `shouldResolveConsistentlyWith(runtimeClasspath)` pins production dependencies to the same resolved versions as `runtimeClasspath` even after dev-only libraries are excluded.

| Declared dependency | `runtimeClasspath` (`bootRun`) | `testRuntimeClasspath` (`test`, `bootTestRun`) | `productionRuntimeClasspath` | Default `bootJar` | Custom `bootJar` (`+developmentOnly`) |
| :--- | :---: | :---: | :---: | :---: | :---: |
| `implementation` (`spring-boot-starter-web`) | Included | Included | Included (`{strictly 3.5.16}`) | Included (transitive JARs) | Included |
| `developmentOnly` (`spring-boot-devtools`) | Included | Excluded | Excluded | Excluded | Included (`spring-boot-devtools-3.5.16.jar`) |
| `testAndDevelopmentOnly` (`spring-boot-docker-compose`) | Included | Included | Excluded | Excluded | Excluded |

## Inside bootJar classpath filtering and JarTypeFileSpec

`JavaPluginAction.configureBootJarTask` computes the `bootJar` classpath with two layers of filtering:

```java
// JavaPluginAction.java (Spring Boot 3.5.16)
Callable<FileCollection> classpath = () -> mainSourceSet.getRuntimeClasspath()
    .minus((developmentOnly.minus(productionRuntimeClasspath)))
    .minus((testAndDevelopmentOnly.minus(productionRuntimeClasspath)))
    .filter(new JarTypeFileSpec());
```

First, it doesn't subtract `developmentOnly` raw. It subtracts `developmentOnly.minus(productionRuntimeClasspath)`. If a dev-only dependency shares a transitive library with `implementation`, that shared library stays in the archive instead of being stripped out.

Second, `.filter(new JarTypeFileSpec())` drops any starter JAR whose `MANIFEST.MF` declares `Spring-Boot-Jar-Type: dependencies-starter`. When you build the sample with `./gradlew clean bootJar --no-daemon` and list `BOOT-INF/lib/` via `jar tf`, `spring-boot-starter-web-3.5.16.jar` isn't there—you see its **31** transitive runtime JARs (`spring-webmvc-6.2.19.jar`, `spring-web-6.2.19.jar`, `tomcat-embed-core`, and so on). For a deeper look at how `bootJar` packaging differs from standard library JARs and `shadowJar`, see [ShadowJar vs. BootJar for internal SDK packaging](/en/posts/gradle-shadowjar-vs-bootjar-internal-sdk/).

If you intentionally need `developmentOnly` inside an executable archive (for remote debugging, for instance), opt in on the `bootJar` task:

```kotlin
// build.gradle.kts
tasks.named<BootJar>("bootJar") {
    classpath(configurations.developmentOnly)
}
```

Diffing `BOOT-INF/lib/` before and after adding that block shows the count move from 31 to 32 JARs—adding only `spring-boot-devtools-3.5.16.jar` while keeping `spring-boot-docker-compose` excluded:

```diff
--- bootjar-default-libs.txt (31 JARs)
+++ bootjar-devonly-libs.txt (32 JARs)
@@ -19,6 +19,7 @@
 BOOT-INF/lib/spring-beans-6.2.19.jar
 BOOT-INF/lib/spring-boot-3.5.16.jar
 BOOT-INF/lib/spring-boot-autoconfigure-3.5.16.jar
+BOOT-INF/lib/spring-boot-devtools-3.5.16.jar
 BOOT-INF/lib/spring-boot-jarmode-tools-3.5.16.jar
 BOOT-INF/lib/spring-context-6.2.19.jar
 BOOT-INF/lib/spring-core-6.2.19.jar
```

## DependencyManagementPluginAction vs. Gradle native platform()

`org.springframework.boot` doesn't import any BOM by itself. If you apply `java` and `org.springframework.boot` without `io.spring.dependency-management` or `platform(...)`, declaring `implementation("org.springframework.boot:spring-boot-starter")` without a version fails `./gradlew compileJava --no-daemon` with exit code `1`:

```text
> Task :compileJava FAILED

* What went wrong:
Execution failed for task ':compileJava'.
> Could not resolve all files for configuration ':compileClasspath'.
   > Could not find org.springframework.boot:spring-boot-starter:.
```

Add `id("io.spring.dependency-management") version "1.1.7"`—with no `dependencyManagement { imports { ... } }` block—and `compileJava` succeeds immediately. `DependencyManagementPluginAction` detects `DependencyManagementPlugin` and imports `SpringBootPlugin.BOM_COORDINATES` (`org.springframework.boot:spring-boot-dependencies:3.5.16`) automatically:

```java
// DependencyManagementPluginAction.java (Spring Boot 3.5.16)
final class DependencyManagementPluginAction implements PluginApplicationAction {

    @Override
    public void execute(Project project) {
        project.getExtensions()
            .findByType(DependencyManagementExtension.class)
            .imports((importsHandler) -> importsHandler.mavenBom(SpringBootPlugin.BOM_COORDINATES));
    }

    @Override
    public Class<? extends Plugin<Project>> getPluginClass() {
        return DependencyManagementPlugin.class;
    }
}
```

Remove `io.spring.dependency-management` and declare Gradle's native `implementation(platform(SpringBootPlugin.BOM_COORDINATES))`, and `compileJava` succeeds as well. Running `./gradlew dependencyInsight --dependency spring-boot-starter --configuration compileClasspath --no-daemon` exposes how differently the two mechanisms resolve the version:

```text
# With io.spring.dependency-management
org.springframework.boot:spring-boot-starter:3.5.16 (selected by rule)
org.springframework.boot:spring-boot-starter -> 3.5.16
\--- compileClasspath

# With Gradle native platform(SpringBootPlugin.BOM_COORDINATES)
org.springframework.boot:spring-boot-starter:3.5.16 (by constraint)
org.springframework.boot:spring-boot-starter:3.5.16
\--- org.springframework.boot:spring-boot-dependencies:3.5.16
     \--- compileClasspath
```

The plugin injects versions via a custom resolution rule (`selected by rule`), whereas `platform()` places `spring-boot-dependencies` directly in the dependency graph and applies standard Gradle constraints (`by constraint`). If you're aligning Spring Boot's BOM with an internal catalog, see [Sharing a Version Catalog and company BOM across Gradle repositories](/en/posts/gradle-shared-version-catalog-and-company-bom/).

| Dimension | `io.spring.dependency-management` | Gradle native `platform(SpringBootPlugin.BOM_COORDINATES)` |
| :--- | :--- | :--- |
| Resolution mechanism | Custom resolution rule (`selected by rule`) | Standard Gradle dependency constraint (`by constraint`) |
| Configuration scope | Global across every configuration | Only the declared configuration and those extending from it |
| Maven `<exclusions>` | Mimics Maven BOM exclusion semantics | Follows native Gradle metadata and conflict resolution |
| Version overrides | Supports `ext["...version"]` properties | Uses Version Catalogs, `enforcedPlatform`, or explicit constraints |
| Best fit | Legacy builds relying on Maven-style `ext` property overrides | Greenfield Gradle builds and shared Version Catalog / BOM setups |

**When not to use each approach**: Don't keep `io.spring.dependency-management` in a new Gradle project out of habit if you don't need Maven-style `ext["...version"]` overrides; mixing its resolution rules with native Gradle constraints makes `dependencyInsight` harder to read. Conversely, don't rip the plugin out of an existing multi-module build before auditing every `ext` version override and every root configuration that needs `platform()`.

## Production pitfalls to watch out for

Three edge cases come up regularly once you know how these actions work.

> **Warning: `platform()` doesn't cover `developmentOnly` or `testAndDevelopmentOnly` automatically**
> Unlike `io.spring.dependency-management`, Gradle's native `platform()` applies only to the configuration where you declare it and configurations that extend from it. Because `JavaPluginAction` resolves `developmentOnly` and `testAndDevelopmentOnly` directly when computing the `bootJar` classpath, omitting versions on those configurations fails unless you also declare `platform(SpringBootPlugin.BOM_COORDINATES)` on `developmentOnly`, `testAndDevelopmentOnly`, and `annotationProcessor` where used.
{: .prompt-warning }

1. **Transitive activation of `JavaPluginAction`**: Even if a library module doesn't list `java` explicitly, applying `kotlin("jvm")`, `groovy`, or `application` applies `java` transitively and triggers `JavaPluginAction`. For non-executable library modules, either declare `org.springframework.boot` with `apply false` or explicitly set `tasks.bootJar { enabled = false }` and `tasks.jar { enabled = true }`.
2. **Checking `bootJar` contents for starter JAR names**: Missing `spring-boot-starter-web-*.jar` in `jar tf` output doesn't mean the dependency was dropped. `JarTypeFileSpec` strips `dependencies-starter` metadata JARs on purpose, so verify actual implementation JARs like `spring-webmvc` or `tomcat-embed-core`.
3. **Misreading `{strictly ...}` on `productionRuntimeClasspath`**: Those strict constraints aren't manual version locks. They come from `JavaPluginAction` calling `shouldResolveConsistentlyWith(runtimeClasspath)` to keep production resolution aligned with local runtime resolution.

## Checklist and references

Understanding `PluginApplicationAction` turns Spring Boot's Gradle behavior from magic into predictable wiring. Before shipping build changes, run through these checks:

- [ ] Confirm library modules that shouldn't produce fat JARs aren't accidentally triggering `JavaPluginAction` via `kotlin("jvm")` or `groovy`.
- [ ] Place local-only tools (`spring-boot-devtools`) in `developmentOnly` and tools needed in both local runs and tests (`spring-boot-docker-compose`) in `testAndDevelopmentOnly`.
- [ ] When using native `platform(SpringBootPlugin.BOM_COORDINATES)` without `io.spring.dependency-management`, declare the platform on `developmentOnly`, `testAndDevelopmentOnly`, and `annotationProcessor` as needed.
- [ ] Verify `bootJar` contents by checking transitive library JARs (not starter metadata JARs) and confirm version sources with `./gradlew dependencyInsight`.

{% linkpreview "https://docs.spring.io/spring-boot/gradle-plugin/reacting.html" %}
{% linkpreview "https://docs.spring.io/spring-boot/gradle-plugin/managing-dependencies.html" %}
