---
title: "Designing Gradle settings and Spring convention plugins"
description: "Enforce internal repositories with a Gradle Settings plugin and standardize Spring Boot JARs, dependency policies, and Configuration Cache across repositories."
date: 2026-08-30 10:00:00 +0900
tags: [gradle, spring-boot, build-tools, architecture, testing]
alt_url: /posts/gradle-settings-plugin-and-publishable-conventions/
mermaid: true
---

> Standardizing Spring Boot builds across multiple Git repositories takes two layers: a `Plugin<Settings>` that locks down repository declarations and a publishable convention plugin that controls `bootJar`, blocks forbidden dependencies, and stays compatible with Configuration Cache. This post walks through a working setup verified on Gradle 8.14 and Spring Boot 3.4.5, from local Maven publishing to Gradle TestKit verification.

> All snippets and logs were verified on macOS (Apple Silicon) with Eclipse Temurin OpenJDK 21, Gradle 8.14, Spring Boot Gradle Plugin 3.4.5, and JUnit 5.11.4. The internal Sonatype Nexus repository was simulated with a local file-based Maven repository, while Maven Central and Gradle Plugin Portal dependencies were resolved over the network.
{: .prompt-info }

## Why build-logic stops scaling across repositories

In a single multi-module repository, a [`build-logic` convention plugin setup](/en/posts/gradle-build-logic-convention-plugin-multimodule/) keeps build scripts clean without extra publishing overhead. Once services split into separate Git repositories, copying `build-logic` into each repo causes gradual drift: Nexus URLs diverge, Java toolchains fall behind, and security rules get skipped.

Moving shared build logic into a dedicated `company-gradle-plugins` repository and publishing it to an internal Maven repository lets every service pull updates by bumping one version. The architecture splits into two distinct layers.

```mermaid
flowchart TD
    A["Plugin repo (company-gradle-plugins)"] -->|"maven-publish"| B["Internal Maven repo (Nexus)"]
    B -->|"id com.company.settings"| C["Consumer settings.gradle.kts"]
    C -->|"FAIL_ON_PROJECT_REPOS"| D["Library module (:core)"]
    C -->|"FAIL_ON_PROJECT_REPOS"| E["Executable module (:app)"]
```

- **Settings layer (`Plugin<Settings>`)**: Runs during `settings.gradle.kts` evaluation to register internal repositories and enforce `RepositoriesMode.FAIL_ON_PROJECT_REPOS`.
- **Project layer (`Plugin<Project>`)**: Applies Java toolchain defaults, the Spring Boot BOM, `bootJar`/plain `jar` switching, forbidden dependency checks, and custom tasks to each module.

Not every team should start with publishable plugins. Choose based on repository topology and release overhead.

| Criterion | `build-logic` (Composite Build) | Publishable Settings + Convention Plugins |
| :--- | :--- | :--- |
| **Best fit** | Single monorepo, 1–3 services | Multi-repo MSA, 5+ services |
| **Change propagation** | Immediate on commit | Requires Nexus release and version bump |
| **Repository enforcement** | Manual per `settings.gradle.kts` | Single-line `Plugin<Settings>` enforcement |
| **Maintenance cost** | Low | Needs versioning and TestKit regression suite |

If you maintain one or two services or work inside a monorepo, publishing binary plugins adds release friction without real payoff. Introduce publishable plugins once you need consistent repository policies and build gates across multiple repositories.

## Enforcing repository policies with a Settings plugin

Repository declarations are usually the first standard to break in multi-repo setups. When an individual module adds `mavenLocal()` or an unapproved third-party repository inside `build.gradle.kts`, builds lose reproducibility and bypass internal mirrors.

Implementing `Plugin<Settings>` with `RepositoriesMode.FAIL_ON_PROJECT_REPOS` rejects any project-level repository block before configuration finishes.

```kotlin
// company-gradle-plugins/src/main/kotlin/com/company/build/CompanySettingsPlugin.kt
package com.company.build

import org.gradle.api.Plugin
import org.gradle.api.initialization.Settings
import org.gradle.api.initialization.resolve.RepositoriesMode
import java.net.URI

class CompanySettingsPlugin : Plugin<Settings> {

    override fun apply(settings: Settings) {
        val nexusUrl = settings.providers.gradleProperty("company.nexus.url")
            .orElse("https://nexus.company.internal/repository/maven-public/")

        settings.dependencyResolutionManagement {
            repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
            repositories {
                maven {
                    name = "companyNexus"
                    url = URI.create(nexusUrl.get())
                }
                mavenCentral()
            }
        }
    }
}
```

In the producer repository's `build.gradle.kts`, apply `kotlin-dsl` and `maven-publish`, register both plugins under `gradlePlugin`, and point `publishing` to your internal Nexus repository.

```kotlin
// company-gradle-plugins/build.gradle.kts
plugins {
    `kotlin-dsl`
    `maven-publish`
}

group = "com.company.build"
version = "1.0.0"

repositories {
    mavenCentral()
    gradlePluginPortal()
}

java {
    toolchain {
        languageVersion.set(JavaLanguageVersion.of(21))
    }
}

dependencies {
    implementation("org.springframework.boot:spring-boot-gradle-plugin:3.4.5")

    testImplementation(platform("org.junit:junit-bom:5.11.4"))
    testImplementation("org.junit.jupiter:junit-jupiter")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
}

gradlePlugin {
    plugins {
        create("companySettings") {
            id = "com.company.settings"
            implementationClass = "com.company.build.CompanySettingsPlugin"
            displayName = "Company Settings Plugin"
        }
        create("companySpringService") {
            id = "com.company.spring-service"
            implementationClass = "com.company.build.CompanySpringServicePlugin"
            displayName = "Company Spring Service Convention Plugin"
        }
    }
}

publishing {
    repositories {
        maven {
            name = "companyNexus"
            val nexusUrl = providers.gradleProperty("company.nexus.url")
                .orElse("https://nexus.company.internal/repository/maven-releases/")
            url = uri(nexusUrl.get())
            credentials {
                username = providers.environmentVariable("NEXUS_USERNAME").orNull
                password = providers.environmentVariable("NEXUS_PASSWORD").orNull
            }
        }
    }
}

tasks.test {
    useJUnitPlatform()
}
```

A consumer repository (`payment-service`) configures `pluginManagement` once in `settings.gradle.kts` and applies `com.company.settings`.

```kotlin
// payment-service/settings.gradle.kts
pluginManagement {
    repositories {
        maven {
            name = "companyNexus"
            url = uri("https://nexus.company.internal/repository/maven-public/")
        }
        gradlePluginPortal()
    }
}

plugins {
    id("com.company.settings") version "1.0.0"
}

rootProject.name = "payment-service"
include(":core", ":app")
```

If someone adds `repositories { mavenCentral() }` inside `:app/build.gradle.kts` and runs `./gradlew :app:help`, Gradle aborts immediately:

```text
* Where:
Build file '/.../payment-service/app/build.gradle.kts' line: 14

* What went wrong:
Build was configured to prefer settings repositories over project repositories but repository 'MavenRepo' was added by build file 'app/build.gradle.kts'

BUILD FAILED in 588ms
```

> **Omit versions in submodules when bundling Settings and Project plugins in one JAR**: When `com.company.settings` and `com.company.spring-service` ship inside the same artifact (`company-gradle-plugins:1.0.0`), loading the Settings plugin puts that JAR on the build classpath. Repeating `id("com.company.spring-service") version "1.0.0"` in a submodule fails with `The request for this plugin could not be satisfied because the plugin is already on the classpath with an unknown version`. Declare `id("com.company.spring-service")` without a version so every submodule inherits the single version from `settings.gradle.kts`, or publish the two plugins as separate artifacts if you need independent versioning.
{: .prompt-warning }

## Controlling bootJar outputs and forbidden dependencies

Most Spring Boot services mix executable application modules (`:app`) with shared domain or utility library modules (`:core`). A typed Extension DSL exposes only the knobs that legitimately differ per module while keeping defaults strict.

```kotlin
// company-gradle-plugins/src/main/kotlin/com/company/build/CompanyServiceExtension.kt
package com.company.build

import org.gradle.api.provider.Property
import org.gradle.api.provider.SetProperty

abstract class CompanyServiceExtension {
    abstract val executable: Property<Boolean>
    abstract val javaVersion: Property<Int>
    abstract val forbiddenModules: SetProperty<String>

    init {
        executable.convention(true)
        javaVersion.convention(21)
        forbiddenModules.convention(
            setOf(
                "log4j:log4j",
                "commons-logging:commons-logging",
                "com.company.legacy:old-auth-client"
            )
        )
    }
}
```

`CompanySpringServicePlugin` wires the Java toolchain, applies Gradle's native `platform(SpringBootPlugin.BOM_COORDINATES)`, switches `bootJar` and plain `jar` based on `executable`, and enforces the forbidden dependency policy.

```kotlin
// company-gradle-plugins/src/main/kotlin/com/company/build/CompanySpringServicePlugin.kt
package com.company.build

import org.gradle.api.GradleException
import org.gradle.api.Plugin
import org.gradle.api.Project
import org.gradle.api.plugins.JavaPluginExtension
import org.gradle.api.tasks.bundling.Jar
import org.gradle.jvm.toolchain.JavaLanguageVersion
import org.springframework.boot.gradle.plugin.SpringBootPlugin
import org.springframework.boot.gradle.tasks.bundling.BootJar

class CompanySpringServicePlugin : Plugin<Project> {

    override fun apply(project: Project) {
        project.pluginManager.apply("java")
        project.pluginManager.apply("org.springframework.boot")

        val extension = project.extensions.create(
            "companyService",
            CompanyServiceExtension::class.java
        )

        // 1. Standardize Java toolchain (defaults to Java 21)
        project.extensions.configure(JavaPluginExtension::class.java) {
            toolchain.languageVersion.set(
                extension.javaVersion.map { JavaLanguageVersion.of(it) }
            )
        }

        // 2. Apply Spring Boot BOM via Gradle's native platform()
        project.dependencies.add(
            "implementation",
            project.dependencies.platform(SpringBootPlugin.BOM_COORDINATES)
        )

        // 3. Toggle bootJar vs plain jar
        project.tasks.named("jar", Jar::class.java) {
            archiveClassifier.set(extension.executable.map { isExec -> if (isExec) "plain" else "" })
        }

        project.afterEvaluate {
            val isExecutable = extension.executable.get()
            project.tasks.named("bootJar", BootJar::class.java) {
                enabled = isExecutable
            }
            project.tasks.named("jar", Jar::class.java) {
                enabled = !isExecutable
            }

            // 4. Block forbidden dependencies (capture an immutable Set for Configuration Cache safety)
            val forbidden = extension.forbiddenModules.get().toSet()
            project.configurations.configureEach {
                resolutionStrategy.eachDependency {
                    val coords = "${requested.group}:${requested.name}"
                    if (coords in forbidden) {
                        throw GradleException(
                            "[Company Policy] Forbidden dependency detected: $coords:${requested.version}. " +
                                "This module is disallowed by internal security policy. " +
                                "Replace it with SLF4J/Logback or an approved internal module."
                        )
                    }
                }
            }
        }

        // 5. Register a Configuration Cache-safe metadata task
        project.tasks.register("generateServiceMetadata", GenerateServiceMetadataTask::class.java) {
            group = "company"
            serviceName.set(project.name)
            serviceVersion.set(project.provider { project.version.toString() })
            stagingFile.set(project.layout.buildDirectory.file("company-meta/staging/service.properties"))
            publishDir.set(project.layout.buildDirectory.dir("company-meta/published"))
        }
    }
}
```

### Why library modules must disable `bootJar`

Leaving `executable.set(true)` on a library module (`:core`) breaks in two ways. Without a main class, `:core:bootJar` fails with `Main class name has not been configured and it could not be resolved`. Even if you add a dummy main class so `bootJar` succeeds, Spring Boot nests compiled classes under `BOOT-INF/classes/`. When `:app` compiles against that JAR, `javac` cannot see the package:

```text
$ jar tf core/build/libs/core-1.0.0.jar | grep MoneyFormatter
BOOT-INF/classes/com/company/payment/core/MoneyFormatter.class

> Task :app:compileJava FAILED
/.../PaymentApplication.java:3: error: package com.company.payment.core does not exist
import com.company.payment.core.MoneyFormatter;
                               ^
BUILD FAILED in 434ms
```

Setting `companyService { executable.set(false) }` in `core/build.gradle.kts` marks `:core:bootJar` as `SKIPPED` and produces a flat plain JAR (`core-1.0.0.jar`). `:app` then compiles cleanly and packages `core-1.0.0.jar` under `BOOT-INF/lib/`:

```text
$ jar tf core/build/libs/core-1.0.0.jar
META-INF/
META-INF/MANIFEST.MF
com/company/payment/core/MoneyFormatter.class

$ jar tf app/build/libs/app-1.0.0.jar | grep -E "^(BOOT-INF/classes/|BOOT-INF/lib/core|org/springframework/boot/loader/launch/JarLauncher)"
org/springframework/boot/loader/launch/JarLauncher.class
BOOT-INF/classes/com/company/payment/app/PaymentApplication.class
BOOT-INF/lib/core-1.0.0.jar
```

### Blocking forbidden dependencies before compilation

Attaching `resolutionStrategy.eachDependency` through `configurations.configureEach` stops banned coordinates during dependency resolution, before `javac` runs. Adding `implementation("log4j:log4j:1.2.17")` to `:app` fails with the policy message:

```text
> Task :app:compileJava FAILED
* What went wrong:
Execution failed for task ':app:compileJava'.
> Could not resolve all files for configuration ':app:compileClasspath'.
   > Could not resolve log4j:log4j:1.2.17.
     Required by:
         project :app
      > [Company Policy] Forbidden dependency detected: log4j:log4j:1.2.17. ...
```

Capturing `extension.forbiddenModules.get().toSet()` as an immutable `Set<String>` inside `afterEvaluate` avoids holding a reference to the mutable `Project` or `Extension` object inside the resolution lambda, keeping Configuration Cache serialization intact.

## Writing Configuration Cache-compatible custom tasks

Internal convention plugins often register helper tasks for service metadata or build manifests. Calling `project.layout.buildDirectory`, `project.name`, or `project.version` inside `@TaskAction` breaks `--configuration-cache`.

```kotlin
// company-gradle-plugins/src/main/kotlin/com/company/build/ServiceMetadataTasks.kt
package com.company.build

import org.gradle.api.DefaultTask
import org.gradle.api.file.DirectoryProperty
import org.gradle.api.file.FileSystemOperations
import org.gradle.api.file.RegularFileProperty
import org.gradle.api.provider.Property
import org.gradle.api.tasks.Input
import org.gradle.api.tasks.OutputDirectory
import org.gradle.api.tasks.OutputFile
import org.gradle.api.tasks.TaskAction
import javax.inject.Inject

// [Anti-pattern] Accessing Task.project inside @TaskAction
abstract class BrokenServiceMetadataTask : DefaultTask() {
    @TaskAction
    fun generate() {
        val outputFile = project.layout.buildDirectory
            .file("company-meta/broken-service.properties").get().asFile
        outputFile.parentFile.mkdirs()
        outputFile.writeText("service=${project.name}\nversion=${project.version}\n")
    }
}

// [Recommended] Property<T> + RegularFileProperty + @Inject FileSystemOperations
abstract class GenerateServiceMetadataTask : DefaultTask() {
    @get:Input abstract val serviceName: Property<String>
    @get:Input abstract val serviceVersion: Property<String>
    @get:OutputFile abstract val stagingFile: RegularFileProperty
    @get:OutputDirectory abstract val publishDir: DirectoryProperty
    @get:Inject abstract val fileSystemOperations: FileSystemOperations

    @TaskAction
    fun generate() {
        val metaFile = stagingFile.get().asFile
        metaFile.parentFile.mkdirs()
        metaFile.writeText("service=${serviceName.get()}\nversion=${serviceVersion.get()}\n")
        fileSystemOperations.copy {
            from(metaFile)
            into(publishDir)
        }
    }
}
```

Configuration Cache serializes the task graph and input properties at the end of the configuration phase. During execution, the `Project` instance doesn't exist, so referencing `Task.project` fails immediately. Because Gradle stores a separate cache entry per requested task list (such as `clean build` vs. `build`), run the exact same task list twice in a row to confirm reuse. Running `BrokenServiceMetadataTask` with `--configuration-cache` discards the entry with 3 problems, whereas `GenerateServiceMetadataTask` stores on the first run and reuses on the second:

```text
# Anti-pattern: ./gradlew :app:generateBrokenServiceMetadata --configuration-cache
- Task `:app:generateBrokenServiceMetadata` of type `com.company.build.BrokenServiceMetadataTask`: invocation of 'Task.project' at execution time is unsupported.
BUILD FAILED in 390ms
Configuration cache entry discarded with 3 problems.

# Recommended pattern — 1st run (store): ./gradlew build generateServiceMetadata --configuration-cache
> Task :core:bootJar SKIPPED
> Task :app:jar SKIPPED
BUILD SUCCESSFUL in 414ms
Configuration cache entry stored.

# Recommended pattern — 2nd run (reuse): ./gradlew build generateServiceMetadata --configuration-cache
Reusing configuration cache.
> Task :core:bootJar SKIPPED
> Task :app:jar SKIPPED
BUILD SUCCESSFUL in 315ms
Configuration cache entry reused.
```

Injecting `FileSystemOperations` with `@get:Inject` replaces `project.copy {}` cleanly and keeps the task cacheable.

## Verifying plugin rules with Gradle TestKit

A broken internal plugin release can halt builds across every consuming repository at once. Before publishing to Nexus, verify both negative policy checks and Configuration Cache reuse with `GradleRunner` in Gradle TestKit.

```kotlin
// company-gradle-plugins/src/test/kotlin/com/company/build/CompanyPluginsFunctionalTest.kt (excerpt)
class CompanyPluginsFunctionalTest {

    @TempDir
    lateinit var testProjectDir: File

    @Test
    fun `settings plugin blocks project-level repositories with FAIL_ON_PROJECT_REPOS`() {
        File(testProjectDir, "settings.gradle.kts").writeText(
            """
            plugins { id("com.company.settings") }
            rootProject.name = "test-consumer"
            """.trimIndent()
        )
        File(testProjectDir, "build.gradle.kts").writeText(
            """
            plugins { java }
            repositories { mavenCentral() }
            """.trimIndent()
        )

        val result = GradleRunner.create()
            .withProjectDir(testProjectDir)
            .withPluginClasspath()
            .withArguments("help", "--stacktrace")
            .buildAndFail()

        assertTrue(result.output.contains("prefer settings repositories over project repositories"))
    }
}
```

The JUnit 5 functional test suite passed all three scenarios via `gradle test --rerun-tasks`:

1. Confirming `FAIL_ON_PROJECT_REPOS` rejects project-level `repositories` blocks via `buildAndFail()`.
2. Confirming `log4j:log4j:1.2.17` fails `compileJava` with the internal policy error before compilation starts.
3. Confirming `BrokenServiceMetadataTask` fails `--configuration-cache`, while `GenerateServiceMetadataTask` prints `Configuration cache entry stored.` on run 1 and `Reusing configuration cache.` on run 2.

## Caveats and adoption checklist

Keep three boundaries in mind before rolling this pattern out in production:

- **Simulated Nexus scope**: This setup used a local file-based Maven repository (`file://`) to simulate Nexus publishing and consumption. In a live corporate network, validate HTTP/HTTPS credentials, custom internal CA certificates, and Nexus hosted/proxy group routing separately.
- **Allowlists for legacy migrations**: `eachDependency` inspects both direct and transitive dependencies. If a team needs a temporary exception while migrating off a legacy library, add an explicit, time-boxed allowlist property to `CompanyServiceExtension`.
- **`java` vs. `java-library`**: The example applies `java` alongside `org.springframework.boot`. If your shared library modules need strict `api` vs. `implementation` transitive separation, apply `java-library` when `executable` is `false`.

Before publishing your first internal plugin release, check these items:

- [ ] Decide whether to bundle Settings and Convention plugins in one JAR (single version) or split them into separate artifacts (independent versioning).
- [ ] Audit and remove project-level `repositories` blocks in existing consumer repos before enforcing `FAIL_ON_PROJECT_REPOS`.
- [ ] Document the `executable = false` convention for library modules so plain JARs don't get replaced by `bootJar`.
- [ ] Remove every `Task.project` reference from custom tasks and switch to `Property<T>` plus `@Inject FileSystemOperations`.
- [ ] Gate plugin releases in CI on a TestKit suite that runs `--configuration-cache` twice in a row.

### References

{% linkpreview "https://docs.gradle.org/8.14/userguide/custom_plugins.html" %}
{% linkpreview "https://docs.gradle.org/8.14/userguide/configuration_cache.html" %}
{% linkpreview "https://docs.spring.io/spring-boot/gradle-plugin/packaging.html" %}
