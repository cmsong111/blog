---
title: "Reactive company Gradle plugins modeled on Spring Boot buildSrc"
description: "Porting Spring Boot's reactive ConventionsPlugin pattern to an internal Gradle plugin, verified with TestKit, configuration cache, and reproducible JARs."
date: 2026-08-20 10:00:00 +0900
tags: [gradle, spring-boot, build-tools, architecture, testing]
alt_url: /posts/spring-boot-buildsrc-conventions-reactive-platform/
mermaid: true
---

> As a multi-module Gradle repository grows, `subprojects {}` blocks break configuration caching and Project Isolation, while role-specific convention plugins multiply with every plugin combination. Porting Spring Boot's `buildSrc` `ConventionsPlugin` and `DeployedPlugin` reactive composition pattern into a single `com.company.conventions` plugin lets three distinct modules opt into only the rules they need—verified here with Gradle TestKit (4/4 passing), configuration cache reuse (10s down to 1s), and identical SHA-256 hashes across four JARs including an 11.1MB `bootJar`.

> All code and logs below come from runs on macOS (ARM64), Eclipse Temurin OpenJDK `21.0.12.1` LTS, Gradle `8.14.8`, Spring Boot Gradle Plugin `3.5.16`, and JUnit `5.11.4`, resolving real artifacts from Maven Central and the Gradle Plugin Portal. Publishing was verified locally via `generatePomFileForMavenJavaPublication` and `sourcesJar` without uploading to a remote Maven repository.
{: .prompt-info }

## Moving past `subprojects {}` and fragmented convention plugins

Teams standardizing Java toolchains, compiler flags, test frameworks, Maven POM metadata, and Spring Boot packaging across a multi-module build usually land on one of two patterns. Either they put shared rules inside a root `subprojects {}` block, or they split convention plugins by module role—`company.java-library`, `company.published-lib`, `company.spring-app`, and so on.

A root `subprojects {}` block is quick to start, but cross-project mutation breaks Gradle's Project Isolation and turns the root build script into a pile of `if (name.endsWith("-app"))` branches. Role-specific plugins inside a [multi-module `build-logic` setup](/en/posts/gradle-build-logic-convention-plugin-multimodule/) avoid cross-project coupling, yet every new combination (`java-library` + `maven-publish`, `java` + `spring-boot`, `java` + `spring-boot` + `maven-publish`) creates another plugin ID to maintain.

The `spring-projects/spring-boot` repository manages hundreds of modules without falling into either trap. Just as the `org.springframework.boot` plugin uses a [reactive `PluginApplicationAction` architecture](/en/posts/spring-boot-gradle-plugin-reactive-java-action/), Spring Boot's own `buildSrc` composes `JavaConventions`, `DeployedPlugin`, and sibling conventions behind a single `ConventionsPlugin` entry point. Each convention listens via `plugins.withType(...)` and activates only when its target technical plugin is present.

| Dimension | Root `subprojects {}` | Role-specific convention plugins | Single reactive entry (`com.company.conventions`) |
| :--- | :--- | :--- | :--- |
| Module `build.gradle.kts` | Implicit from root | Different plugin ID per role | Same `id("com.company.conventions")` line everywhere |
| Scaling combinations | Root `if/when` sprawl | New plugin ID per combination | Branches automatically by declared tech plugins |
| Project Isolation | Incompatible (cross-project config) | Compatible | Compatible (self-contained per project) |
| Side effects when unused | Evaluation-order sensitive | Eagerly applies bundled plugins | Pure no-op without matching tech plugins |

Reactive composition isn't the right tool for every repository. In a two- or three-module project, a pair of plain precompiled script plugins is shorter and easier to read. It's also a poor fit if your organization wants service modules to omit `java` or `org.springframework.boot` declarations altogether and inherit them imperatively. Reactive composition pays off when **each module declares its own technical plugins explicitly, while platform rules attach from one shared entry point**.

```mermaid
flowchart TD
    A["com.company.conventions<br/>(ConventionsPlugin)"] --> B["JavaConventions<br/>(withType JavaBasePlugin)"]
    A --> C["DeployedConventions<br/>(withType MavenPublishPlugin)"]
    A --> D["SpringBootConventions<br/>(withPlugin org.springframework.boot)"]
    B --> E["Toolchain 21 · UTF-8 · -parameters<br/>JUnit 5 · Reproducible JAR"]
    C --> F["sourcesJar · Shared POM metadata"]
    D --> G["bootBuildInfo without time<br/>plain jar disabled"]
```

## Implementing `ConventionsPlugin` and three reactive convention classes

To port this design into an internal platform, I created a `build-logic` included build and registered `com.company.conventions`. Declaring `spring-boot-gradle-plugin:3.5.16` as an `implementation` dependency in `build-logic/build.gradle.kts` makes `SpringBootExtension` available at compile time.

```kotlin
// build-logic/build.gradle.kts
plugins {
    `kotlin-dsl`
}

group = "com.company.buildlogic"
version = "1.0.0"

java {
    toolchain {
        languageVersion.set(JavaLanguageVersion.of(21))
    }
}

dependencies {
    implementation("org.springframework.boot:spring-boot-gradle-plugin:3.5.16")

    testImplementation(platform("org.junit:junit-bom:5.11.4"))
    testImplementation("org.junit.jupiter:junit-jupiter")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
}

gradlePlugin {
    plugins {
        register("companyConventions") {
            id = "com.company.conventions"
            implementationClass = "com.company.conventions.ConventionsPlugin"
            displayName = "Company Reactive Conventions Plugin"
            description = "Reactively applies Java, Maven Publish, and Spring Boot conventions."
        }
    }
}

tasks.withType<Test>().configureEach {
    useJUnitPlatform()
}
```

The entry point `ConventionsPlugin` never calls `project.plugins.apply(...)` on a technical plugin. It hands `project` to three convention classes that register reactive callbacks. Applied alone to an empty module, it registers zero Java, publishing, or Spring Boot tasks.

```kotlin
// build-logic/src/main/kotlin/com/company/conventions/ConventionsPlugin.kt
package com.company.conventions

import org.gradle.api.Plugin
import org.gradle.api.Project

class ConventionsPlugin : Plugin<Project> {

    override fun apply(project: Project) {
        JavaConventions().apply(project)
        DeployedConventions().apply(project)
        SpringBootConventions().apply(project)
    }
}
```

### `JavaConventions`: reacting to `JavaBasePlugin`

Hooking into `JavaBasePlugin` instead of `JavaPlugin` covers `java`, `java-library`, and `application` modules in one place without forcing any of them onto non-Java modules. Every task rule uses `configureEach` to stay lazy and configuration-cache friendly.

```kotlin
// build-logic/src/main/kotlin/com/company/conventions/JavaConventions.kt
package com.company.conventions

import org.gradle.api.Project
import org.gradle.api.plugins.JavaBasePlugin
import org.gradle.api.plugins.JavaPluginExtension
import org.gradle.api.tasks.bundling.AbstractArchiveTask
import org.gradle.api.tasks.compile.JavaCompile
import org.gradle.api.tasks.testing.Test
import org.gradle.jvm.toolchain.JavaLanguageVersion

class JavaConventions {

    fun apply(project: Project) {
        project.plugins.withType(JavaBasePlugin::class.java) {
            configureToolchain(project)
            configureJavaCompile(project)
            configureTesting(project)
            configureReproducibleArchives(project)
        }
    }

    private fun configureToolchain(project: Project) {
        project.extensions.configure(JavaPluginExtension::class.java) {
            toolchain.languageVersion.set(JavaLanguageVersion.of(21))
        }
    }

    private fun configureJavaCompile(project: Project) {
        project.tasks.withType(JavaCompile::class.java).configureEach {
            options.encoding = "UTF-8"
            if (!options.compilerArgs.contains("-parameters")) {
                options.compilerArgs.add("-parameters")
            }
        }
    }

    private fun configureTesting(project: Project) {
        project.tasks.withType(Test::class.java).configureEach {
            useJUnitPlatform()
        }
    }

    private fun configureReproducibleArchives(project: Project) {
        project.tasks.withType(AbstractArchiveTask::class.java).configureEach {
            isPreserveFileTimestamps = false
            isReproducibleFileOrder = true
        }
    }
}
```

### `DeployedConventions`: reacting to `MavenPublishPlugin`

Modeled after Spring Boot's `DeployedPlugin`, `DeployedConventions` activates only when `maven-publish` is present. Inside that callback, it checks for `JavaPlugin` before calling `withSourcesJar()`, so BOM (`java-platform`) or non-Java modules don't fail or create empty source archives. Every `MavenPublication` receives the company's `<organization>`, `<licenses>`, and `<scm>` metadata automatically.

```kotlin
// build-logic/src/main/kotlin/com/company/conventions/DeployedConventions.kt
package com.company.conventions

import org.gradle.api.Project
import org.gradle.api.plugins.JavaPlugin
import org.gradle.api.plugins.JavaPluginExtension
import org.gradle.api.publish.PublishingExtension
import org.gradle.api.publish.maven.MavenPublication
import org.gradle.api.publish.maven.plugins.MavenPublishPlugin

class DeployedConventions {

    fun apply(project: Project) {
        project.plugins.withType(MavenPublishPlugin::class.java) {
            configureSourcesJar(project)
            configurePomMetadata(project)
        }
    }

    private fun configureSourcesJar(project: Project) {
        project.plugins.withType(JavaPlugin::class.java) {
            project.extensions.configure(JavaPluginExtension::class.java) {
                withSourcesJar()
            }
        }
    }

    private fun configurePomMetadata(project: Project) {
        project.extensions.configure(PublishingExtension::class.java) {
            publications.withType(MavenPublication::class.java).configureEach {
                pom {
                    organization {
                        name.set("Company Platform Engineering")
                        url.set("https://company.example.com")
                    }
                    licenses {
                        license {
                            name.set("Apache License, Version 2.0")
                            url.set("https://www.apache.org/licenses/LICENSE-2.0")
                        }
                    }
                    scm {
                        connection.set("scm:git:https://github.com/company-example/platform.git")
                        developerConnection.set("scm:git:ssh://git@github.com/company-example/platform.git")
                        url.set("https://github.com/company-example/platform")
                    }
                }
            }
        }
    }
}
```

### `SpringBootConventions`: `bootBuildInfo` and single executable archive defaults

For external plugins, `project.pluginManager.withPlugin("org.springframework.boot")` keeps the trigger clean. One detail matters for reproducible builds: `bootBuildInfo` writes a `build.time` timestamp into `META-INF/build-info.properties` by default. Even if `AbstractArchiveTask` strips ZIP entry timestamps, a changing `build.time` property still changes the `bootJar` SHA-256 on every build. Excluding `"time"` and disabling the plain `jar` task keeps executable service modules reproducible with a single `bootJar` output.

```kotlin
// build-logic/src/main/kotlin/com/company/conventions/SpringBootConventions.kt
package com.company.conventions

import org.gradle.api.Project
import org.gradle.api.plugins.JavaPlugin
import org.gradle.api.tasks.bundling.Jar
import org.springframework.boot.gradle.dsl.SpringBootExtension

class SpringBootConventions {

    fun apply(project: Project) {
        project.pluginManager.withPlugin("org.springframework.boot") {
            configureBuildInfo(project)
            configureExecutableAppDefaults(project)
        }
    }

    private fun configureBuildInfo(project: Project) {
        project.extensions.configure(SpringBootExtension::class.java) {
            buildInfo {
                excludes.set(setOf("time"))
            }
        }
    }

    private fun configureExecutableAppDefaults(project: Project) {
        project.plugins.withType(JavaPlugin::class.java) {
            // Keep bootJar as the single archive artifact for executable apps
            project.tasks.named("jar", Jar::class.java) {
                enabled = false
            }
        }
    }
}
```

## Verifying reactive branching across three modules

In the sample multi-module build, three modules with different roles—`:pure-java-util`, `:published-lib`, and `:web-app`—each apply the exact same `id("com.company.conventions")` line.

```kotlin
// pure-java-util/build.gradle.kts
plugins {
    `java-library`
    id("com.company.conventions")
}
```

```kotlin
// published-lib/build.gradle.kts
plugins {
    `java-library`
    `maven-publish`
    id("com.company.conventions")
}

// DeployedConventions only injects shared pom {} metadata; each module declares its own publication.
publishing {
    publications {
        create<MavenPublication>("mavenJava") {
            from(components["java"])
        }
    }
}
```

```kotlin
// web-app/build.gradle.kts
plugins {
    java
    id("org.springframework.boot")
    id("com.company.conventions")
}
```

Running `./gradlew ":<module>:tasks" --all`, `assemble`, and `:published-lib:generatePomFileForMavenJavaPublication` produced the following task and artifact matrix:

| Convention / Task | `:pure-java-util` (`java-library`) | `:published-lib` (`java-library` + `maven-publish`) | `:web-app` (`java` + `org.springframework.boot`) |
| :--- | :---: | :---: | :---: |
| `JavaConventions` | Active | Active | Active |
| `DeployedConventions` | Inactive | Active | Inactive |
| `SpringBootConventions` | Inactive | Inactive | Active |
| `compileJava` / `test` | Registered | Registered | Registered |
| `jar` | Registered (`pure-java-util-1.0.0.jar`) | Registered (`published-lib-1.0.0.jar`) | Disabled (`enabled = false`, `SKIPPED`) |
| `sourcesJar` | Not created | Auto-created (`published-lib-1.0.0-sources.jar`) | Not created |
| `publish` / POM generation | Not created | Registered (shared POM metadata) | Not created |
| `bootJar` / `bootBuildInfo` | Not created | Not created | Registered (`web-app-1.0.0.jar`, no `build.time`) |

Inspecting the outputs confirmed each branch worked end to end. A JUnit 5 test in `:pure-java-util` verified via reflection that `-parameters` preserved parameter names (`recipientName`, `localeCode`). `:published-lib` generated `pom-default.xml` with all three shared metadata blocks even though its module script contained no `pom {}` block:

```xml
<!-- published-lib/build/publications/mavenJava/pom-default.xml (excerpt) -->
<organization>
  <name>Company Platform Engineering</name>
  <url>https://company.example.com</url>
</organization>
<licenses>
  <license>
    <name>Apache License, Version 2.0</name>
    <url>https://www.apache.org/licenses/LICENSE-2.0</url>
  </license>
</licenses>
<scm>
  <connection>scm:git:https://github.com/company-example/platform.git</connection>
  <developerConnection>scm:git:ssh://git@github.com/company-example/platform.git</developerConnection>
  <url>https://github.com/company-example/platform</url>
</scm>
```

In `:web-app`, `META-INF/build-info.properties` omitted `build.time` as configured, and `:web-app:jar` reported `SKIPPED`:

```properties
# web-app/build/resources/main/META-INF/build-info.properties
build.artifact=web-app
build.group=com.company.sample
build.name=web-app
build.version=1.0.0
```

## Verifying with TestKit, configuration cache, and reproducible JARs

A broken internal convention plugin blocks every service in the organization. Before rolling it out, test every reactive branch with Gradle TestKit, check configuration cache reuse, and confirm archive reproducibility.

### 1. Functional tests for all four branches with Gradle TestKit

`ConventionsPluginFunctionalTest` inside `build-logic/src/test/kotlin` runs `GradleRunner` with `withPluginClasspath()` across four isolated test projects:

1. Standalone `com.company.conventions` registers none of `compileJava`, `sourcesJar`, `publish`, `bootJar`, or `bootBuildInfo`.
2. `java-library` enables Java 21 toolchain, UTF-8, `-parameters`, JUnit Platform, and reproducible archives without creating publish or boot tasks.
3. `maven-publish` enables `sourcesJar` and injects shared POM metadata without creating boot tasks.
4. `org.springframework.boot` configures `bootBuildInfo` without `time` and disables plain `jar` without creating publish tasks.

```kotlin
// build-logic/src/test/kotlin/com/company/conventions/ConventionsPluginFunctionalTest.kt (excerpt)
class ConventionsPluginFunctionalTest {

    @TempDir
    lateinit var testProjectDir: File

    private fun runner(vararg args: String): GradleRunner {
        return GradleRunner.create()
            .withProjectDir(testProjectDir)
            .withPluginClasspath()
            .withArguments(*args, "--stacktrace")
            .forwardOutput()
    }

    @Test
    fun `applying conventions alone registers no java publish or boot tasks`() {
        File(testProjectDir, "settings.gradle.kts").writeText("""rootProject.name = "empty-module"""")
        File(testProjectDir, "build.gradle.kts").writeText(
            """
            plugins {
                id("com.company.conventions")
            }

            tasks.register("inspectTasks") {
                doLast {
                    val names = project.tasks.names
                    println("HAS_COMPILE_JAVA=" + ("compileJava" in names))
                    println("HAS_BOOT_JAR=" + ("bootJar" in names))
                }
            }
            """.trimIndent()
        )
        val result = runner("inspectTasks").build()
        assertEquals(TaskOutcome.SUCCESS, result.task(":inspectTasks")?.outcome)
        assertTrue(result.output.contains("HAS_COMPILE_JAVA=false"))
        assertTrue(result.output.contains("HAS_BOOT_JAR=false"))
    }
}
```

Running `./gradlew -p build-logic test --rerun-tasks --no-daemon` passed all 4 tests in `4.972s` (0 failures, 0 skipped).

### 2. Configuration cache store and reuse

Running `./gradlew check --configuration-cache --no-daemon` twice in a row on the multi-module build (with `org.gradle.configuration-cache.problems=fail`) stored the cache entry on the first run (`10s`) and reused it on the second (`1s`) with zero configuration cache problems:

```text
=== RUN 1 (Store CC) ===
Calculating task graph as no cached configuration is available for tasks: check
> Task :web-app:bootBuildInfo
> Task :pure-java-util:compileJava
...
BUILD SUCCESSFUL in 10s
16 actionable tasks: 12 executed, 4 up-to-date
Configuration cache entry stored.

=== RUN 2 (Reuse CC) ===
Reusing configuration cache.
> Task :web-app:bootBuildInfo UP-TO-DATE
> Task :pure-java-util:compileJava UP-TO-DATE
...
BUILD SUCCESSFUL in 1s
12 actionable tasks: 12 up-to-date
Configuration cache entry reused.
```

### 3. Reproducible JAR SHA-256 check across a 2-second gap

To verify that stripping archive timestamps and excluding `build.time` produce byte-identical archives, I hashed all four JARs, slept 2 seconds, ran `./gradlew clean assemble --no-build-cache --no-daemon -q`, and compared the SHA-256 outputs with `diff -u`:

```text
=== BUILD 1 SHA-256 ===
525606047d7fd2bf59f1aa35d3ec080293f63dc400459ff38273a9f42acbc2e4  pure-java-util/build/libs/pure-java-util-1.0.0.jar
5cb5ccc9c2bcacee7bdc063acb939b0fe8779dfe850d1994530d056e0740f4d2  published-lib/build/libs/published-lib-1.0.0.jar
a70ea03bcc41d9d9020bba1594647dd94aa902b2d126146a7aa0285c6e1452ab  published-lib/build/libs/published-lib-1.0.0-sources.jar
2854e5741859ec544bf93fa3a3310a9ac13813c60a9a2ae8a4542096aee1320d  web-app/build/libs/web-app-1.0.0.jar

=== BUILD 2 SHA-256 (after clean + 2s) ===
525606047d7fd2bf59f1aa35d3ec080293f63dc400459ff38273a9f42acbc2e4  pure-java-util/build/libs/pure-java-util-1.0.0.jar
5cb5ccc9c2bcacee7bdc063acb939b0fe8779dfe850d1994530d056e0740f4d2  published-lib/build/libs/published-lib-1.0.0.jar
a70ea03bcc41d9d9020bba1594647dd94aa902b2d126146a7aa0285c6e1452ab  published-lib/build/libs/published-lib-1.0.0-sources.jar
2854e5741859ec544bf93fa3a3310a9ac13813c60a9a2ae8a4542096aee1320d  web-app/build/libs/web-app-1.0.0.jar
```

All four archives—two library JARs, one `sources.jar`, and the 11.1MB executable `web-app-1.0.0.jar` `bootJar`—matched with zero diff bytes.

## Production caveats and adoption checklist

> **Warning: external plugins still need a version in `pluginManagement`.**
> Adding `implementation("org.springframework.boot:spring-boot-gradle-plugin:3.5.16")` to `build-logic/build.gradle.kts` does not let submodules write `plugins { id("org.springframework.boot") }` without a version. During testing, omitting the version from root `settings.gradle.kts` failed with `Plugin [id: 'org.springframework.boot'] was not found`. Declare the version in `pluginManagement { plugins { ... } }` (or in the root `build.gradle.kts` with `apply false`).
{: .prompt-warning }

```kotlin
// settings.gradle.kts
pluginManagement {
    includeBuild("build-logic")
    plugins {
        id("org.springframework.boot") version "3.5.16"
    }
    repositories {
        gradlePluginPortal()
        mavenCentral()
    }
}
```

One more detail showed up during TestKit runs on Gradle 8.14.8: temporary test tasks that referenced `project` inside `doLast` triggered Gradle 9.0 deprecation warnings (`Deprecated Gradle features were used in this build`). The plugin classes themselves used lazy configuration APIs and passed `--configuration-cache` with zero warnings, but if you plan to move to Gradle 9.x, capture task inputs or `providers` in TestKit helper tasks rather than touching `project` at execution time.

Keep the test boundaries in mind before copying this into production. These results cover Gradle 8.14.8, OpenJDK 21.0.12.1, and Spring Boot 3.5.16 on a single macOS ARM64 machine. Gradle 9.x compatibility, Kotlin/JVM multi-language modules, cross-OS/JDK byte reproducibility, and authenticated uploads to a remote Maven repository were outside the scope of this run.

Before rolling out a reactive company conventions plugin, run through this checklist:

- [ ] **Keep the entry plugin purely reactive**: Confirm `ConventionsPlugin` only registers `plugins.withType(...)` / `pluginManager.withPlugin(...)` listeners and never eagerly applies `java` or `org.springframework.boot`.
- [ ] **Align external plugin versions**: Keep the plugin dependency version in `build-logic` and the version in `settings.gradle.kts` `pluginManagement` (or your version catalog) in sync.
- [ ] **Strip dynamic build metadata**: Pair `AbstractArchiveTask` timestamp normalization with `bootBuildInfo { excludes.set(setOf("time")) }` and any similar dynamic properties so `bootJar` hashes stay stable.
- [ ] **Gate changes on TestKit and configuration cache**: Require a TestKit case per reactive branch plus a two-run `--configuration-cache` check in CI.

### References

{% linkpreview "https://docs.gradle.org/8.14.8/userguide/sharing_build_logic_between_subprojects.html" %}

{% linkpreview "https://docs.gradle.org/8.14.8/userguide/configuration_cache.html" %}

{% linkpreview "https://docs.spring.io/spring-boot/gradle-plugin/reacting.html" %}
