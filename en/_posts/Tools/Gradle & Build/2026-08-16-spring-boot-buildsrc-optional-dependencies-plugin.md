---
title: "Spring Boot optional dependencies vs Gradle Feature Variants"
description: "Reproducing Spring Boot's OptionalDependenciesPlugin in buildSrc and comparing its POM, GMM, and single-JAR behavior against Gradle Feature Variants."
date: 2026-08-16 10:00:00 +0900
tags: [gradle, spring-boot, build-tools, java]
alt_url: /posts/spring-boot-buildsrc-optional-dependencies-plugin/
mermaid: true
---

> Gradle has no built-in configuration that directly mirrors Maven's `<optional>true</optional>` scope for a single JAR. I reproduced Spring Boot's `OptionalDependenciesPlugin` from `buildSrc` and compared its POM, Gradle Module Metadata, and Gradle 9.0 compatibility against `java.registerFeature`.

> All builds, published metadata, and consumer tests in this post ran on **Gradle 8.14.8**, **OpenJDK 21.0.12.1 LTS**, **`jackson-databind` 2.18.3**, and **JUnit 5.11.4** using an isolated local Maven repository.
{: .prompt-info }

When you maintain a shared Java library, you often want a core feature to run with zero extra dependencies while enabling optional integrations—such as JSON serialization with Jackson—only when the consumer puts that library on the classpath.

Gradle's standard configurations don't map cleanly to that contract. Using `implementation` leaks `jackson-databind` onto every consumer's `runtimeClasspath`. Using `compileOnly` breaks the library's own `runtimeClasspath` and unit tests unless you duplicate every entry in `testImplementation`, and it omits the dependency from the published `.pom` altogether.

Spring Boot solves this inside `spring-projects/spring-boot` with a custom `OptionalDependenciesPlugin` in `buildSrc`. Meanwhile, Gradle provides Feature Variants (`java.registerFeature`) out of the box. Comparing both side by side shows why they produce different metadata and why Spring Boot hasn't replaced its custom plugin with `registerFeature`.

## How OptionalDependenciesPlugin works

`OptionalDependenciesPlugin` follows the same reactive `plugins.withType(...)` pattern as [Spring Boot's main Gradle plugin](/en/posts/spring-boot-gradle-plugin-reactive-java-action/). Instead of assuming plugin application order, it creates a bucket configuration first and reacts only when `JavaPlugin` and `MavenPublishPlugin` are applied.

```kotlin
// buildSrc/src/main/kotlin/com/example/build/OptionalDependenciesPlugin.kt
package com.example.build

import groovy.util.Node
import groovy.util.NodeList
import org.gradle.api.Plugin
import org.gradle.api.Project
import org.gradle.api.artifacts.ExternalModuleDependency
import org.gradle.api.plugins.JavaPlugin
import org.gradle.api.publish.PublishingExtension
import org.gradle.api.publish.maven.MavenPublication
import org.gradle.api.publish.maven.plugins.MavenPublishPlugin
import org.gradle.api.tasks.SourceSetContainer

class OptionalDependenciesPlugin : Plugin<Project> {

    companion object {
        const val OPTIONAL_CONFIGURATION_NAME = "optional"
    }

    override fun apply(project: Project) {
        val optional = project.configurations.create(OPTIONAL_CONFIGURATION_NAME) {
            isCanBeConsumed = false
            isCanBeResolved = false
            description = "Optional dependencies that are not transitive to consumers"
        }

        project.plugins.withType(JavaPlugin::class.java) {
            val sourceSets = project.extensions.getByType(SourceSetContainer::class.java)
            sourceSets.all {
                project.configurations.getByName(compileClasspathConfigurationName).extendsFrom(optional)
                project.configurations.getByName(runtimeClasspathConfigurationName).extendsFrom(optional)
            }
        }

        project.plugins.withType(MavenPublishPlugin::class.java) {
            project.extensions.configure(PublishingExtension::class.java) {
                publications.withType(MavenPublication::class.java).configureEach {
                    pom.withXml {
                        val optionalDeps = optional.allDependencies
                            .withType(ExternalModuleDependency::class.java)
                        if (optionalDeps.isEmpty()) return@withXml

                        val rootNode = asNode()
                        val dependenciesNode = (rootNode.get("dependencies") as NodeList)
                            .firstOrNull() as? Node
                            ?: rootNode.appendNode("dependencies")

                        optionalDeps.forEach { dep ->
                            val depNode = dependenciesNode.appendNode("dependency")
                            depNode.appendNode("groupId", dep.group)
                            depNode.appendNode("artifactId", dep.name)
                            dep.version?.let { depNode.appendNode("version", it) }
                            depNode.appendNode("scope", "compile")
                            depNode.appendNode("optional", "true")
                        }
                    }
                }
            }
        }
    }
}
```

Registering this class in `buildSrc/build.gradle.kts` with the `kotlin-dsl` plugin and a `gradlePlugin` entry exposes the `optional(...)` configuration to any library module.

The key design detail is what `optional` connects to—and what it deliberately skips. It is a non-consumable, non-resolvable bucket (`isCanBeConsumed = false`, `isCanBeResolved = false`). When `JavaPlugin` is present, every `SourceSet` extends both `compileClasspath` and `runtimeClasspath` from `optional`, so main code and tests compile and run normally. Because `apiElements` and `runtimeElements` never extend `optional`, Gradle omits it from outbound variants.

```mermaid
flowchart TD
    A["optional Configuration\n(bucket only)"] -->|"JavaPlugin applied"| B["All SourceSets\ncompileClasspath & runtimeClasspath"]
    A -->|"MavenPublishPlugin applied"| C["pom.withXml\nscope=compile, optional=true"]
    A -.->|"Not wired"| D["apiElements & runtimeElements\n(omitted from .module)"]
    D --> E["Consumer runtimeClasspath\nnon-transitive"]
```

In the library module (`:company-core`), the build script stays clean:

```kotlin
// company-core/build.gradle.kts
plugins {
    `java-library`
    `maven-publish`
    id("com.example.optional-dependencies")
}

dependencies {
    optional("com.fasterxml.jackson.core:jackson-databind:2.18.3")

    testImplementation("org.junit.jupiter:junit-jupiter:5.11.4")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
}
```

Inspecting `:company-core` with `dependencies --configuration compileClasspath` and `runtimeClasspath` confirms `jackson-databind:2.18.3` is present on both classpaths, and the library's own tests pass.

## Verifying published metadata and consumer isolation

Publishing `:company-core` to a local Maven repository emits both `.pom` and `.module` files. Inside `company-core-1.0.0.pom`, the `pom.withXml` hook appends the expected Maven optional block:

```xml
<!-- company-core-1.0.0.pom -->
  <modelVersion>4.0.0</modelVersion>
  <groupId>com.example</groupId>
  <artifactId>company-core</artifactId>
  <version>1.0.0</version>
  <dependencies>
    <dependency>
      <groupId>com.fasterxml.jackson.core</groupId>
      <artifactId>jackson-databind</artifactId>
      <version>2.18.3</version>
      <scope>compile</scope>
      <optional>true</optional>
    </dependency>
  </dependencies>
</project>
```

Meanwhile, `company-core-1.0.0.module` (Gradle Module Metadata) contains only `apiElements` and `runtimeElements`, with no reference to `jackson-databind`. Maven consumers honor `<optional>true</optional>` in the POM, and Gradle consumers read the `.module` variants—both get the exact same non-transitive behavior.

In a separate `:consumer-app` module declaring only `implementation("com.example:company-core:1.0.0")`, `runtimeClasspath` stays clean:

```text
# Without Jackson (:consumer-app)
runtimeClasspath - Runtime classpath of source set 'main'.
\--- com.example:company-core:1.0.0
```

A JUnit test in `:consumer-app` verifies both runtime paths by toggling `-PincludeJackson=true`:

```java
// consumer-app/src/test/java/com/example/consumer/ConsumerAppTest.java
@Test
void jacksonTransitivityMatchesOptionalContract() {
    if (!includeJackson) {
        assertThrows(ClassNotFoundException.class,
            () -> Class.forName("com.fasterxml.jackson.databind.ObjectMapper"));
        NoClassDefFoundError error = assertThrows(NoClassDefFoundError.class,
            () -> OptionalJsonSerializer.toJson(Map.of("ok", true)));
        assertInstanceOf(ClassNotFoundException.class, error.getCause());
    } else {
        String json = OptionalJsonSerializer.toJson(Map.of("ok", true));
        assertEquals("{\"ok\":true}", json);
    }
}
```

Without Jackson, `CoreGreeter.greet("Gradle")` succeeds, `Class.forName("com.fasterxml.jackson.databind.ObjectMapper")` throws `ClassNotFoundException`, and `OptionalJsonSerializer.toJson(...)` throws `NoClassDefFoundError` caused by `ClassNotFoundException`. Adding `implementation("com.fasterxml.jackson.core:jackson-databind:2.18.3")` makes the same call return `{"ok":true}`.

## Comparing with Gradle Feature Variants

Gradle's built-in `java.registerFeature` models optional dependencies without a custom plugin. To compare the two approaches directly, I configured a parallel module (`:company-core-feature`) with a `jsonSupport` feature:

```kotlin
// company-core-feature/build.gradle.kts
plugins {
    `java-library`
    `maven-publish`
}

java {
    registerFeature("jsonSupport") {
        usingSourceSet(sourceSets["main"])
    }
}

dependencies {
    "jsonSupportImplementation"("com.fasterxml.jackson.core:jackson-databind:2.18.3")

    testImplementation("org.junit.jupiter:junit-jupiter:5.11.4")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
}
```

Without any `pom.withXml` customization, Gradle generates `company-core-feature-1.0.0.pom` with `<scope>runtime</scope>` and `<optional>true</optional>` (or `<scope>compile</scope>` if you use `jsonSupportApi`). The bigger difference lives in `company-core-feature-1.0.0.module`:

```json
{
  "name": "jsonSupportRuntimeElements",
  "attributes": {
    "org.gradle.category": "library",
    "org.gradle.usage": "java-runtime"
  },
  "dependencies": [
    {
      "group": "com.fasterxml.jackson.core",
      "module": "jackson-databind",
      "version": { "requires": "2.18.3" }
    }
  ],
  "capabilities": [
    {
      "group": "com.example",
      "name": "company-core-feature-json-support",
      "version": "1.0.0"
    }
  ]
}
```

Gradle publishes two extra variants (`jsonSupportApiElements` and `jsonSupportRuntimeElements`) carrying a dedicated capability. A Gradle consumer (`:consumer-feature-app`) doesn't need to know Jackson's coordinates or version—it just requests the capability:

```kotlin
// consumer-feature-app/build.gradle.kts
dependencies {
    implementation("com.example:company-core-feature:1.0.0")
    implementation("com.example:company-core-feature:1.0.0") {
        capabilities {
            requireCapability("com.example:company-core-feature-json-support")
        }
    }
}
```

When the consumer omits the capability block, `runtimeClasspath` contains only `company-core-feature:1.0.0`. When it requests the capability, Gradle pulls in `jackson-databind:2.18.3` automatically:

```text
# With capability requested (:consumer-feature-app)
runtimeClasspath - Runtime classpath of source set 'main'.
+--- com.example:company-core-feature:1.0.0
|    \--- com.fasterxml.jackson.core:jackson-databind:2.18.3
|         +--- com.fasterxml.jackson.core:jackson-annotations:2.18.3
|         +--- com.fasterxml.jackson.core:jackson-core:2.18.3
|         \--- com.fasterxml.jackson:jackson-bom:2.18.3 (*)
\--- com.example:company-core-feature:1.0.0 (*)
```

Running `:company-core-feature:publish` with `--warning-mode all`, however, exposes two critical constraints on Gradle 8.14.8:

```text
> Configure project :company-core-feature
The 'jsonSupport' feature was created using the main source set. This behavior has been deprecated. This will fail with an error in Gradle 9.0. The main source set is reserved for production code and should not be used for features. Use another source set instead.

> Task :company-core-feature:generatePomFileForMavenJavaPublication
Maven publication 'mavenJava' pom metadata warnings (silence with 'suppressPomMetadataWarningsFor(variant)'):
  - Variant jsonSupportApiElements:
      - Declares capability com.example:company-core-feature-json-support:1.0.0 which cannot be mapped to Maven
  - Variant jsonSupportRuntimeElements:
      - Declares capability com.example:company-core-feature-json-support:1.0.0 which cannot be mapped to Maven
```

The first warning is the architectural dealbreaker for single-JAR libraries. **`usingSourceSet(sourceSets["main"])` is deprecated in Gradle 8.14.8 and becomes a hard error in Gradle 9.0.** To keep using `registerFeature`, you must isolate each feature into its own source set (e.g., `sourceSets.create("jsonSupport")`) and publish a separate classifier JAR. For a module like `spring-boot-autoconfigure`, which ships hundreds of `@ConditionalOnClass` classes inside one main JAR, splitting every optional integration into separate source sets isn't practical. That's a major reason Spring Boot still maintains `OptionalDependenciesPlugin`.

## Decision matrix and when not to use each approach

| Dimension | `OptionalDependenciesPlugin` | `java.registerFeature` (Feature Variants) |
| :--- | :--- | :--- |
| **Implementation** | Custom plugin in `buildSrc` or convention plugin | Built-in `java` plugin DSL |
| **Dependency DSL** | `optional("...:jackson-databind:2.18.3")` | `"jsonSupportImplementation"("...:jackson-databind:2.18.3")` |
| **Published `.pom`** | `pom.withXml` injects `<scope>compile</scope>`, `<optional>true</optional>` | Auto-generates `<scope>runtime</scope>` (`compile` for `*Api`), `<optional>true</optional>` |
| **Published `.module` (GMM)** | Only `apiElements` and `runtimeElements` (optional omitted) | Adds `*ApiElements`, `*RuntimeElements`, and `capabilities` |
| **Gradle consumer opt-in** | Consumer declares library coordinates and version directly | Consumer declares `requireCapability(...)`; version comes from producer |
| **Maven consumer behavior** | Non-transitive via `<optional>true</optional>`; add manually | Capability cannot map to Maven (warning); add manually from `.pom` |
| **Single JAR (`main` source set)** | Supported with zero warnings (Gradle 9.0 safe) | Deprecated in Gradle 8.14, **fails in Gradle 9.0** (needs separate source set/JAR) |
| **Best fit** | Single JAR with `@ConditionalOnClass` and mixed Maven/Gradle consumers | Cleanly separable feature source sets/JARs targeting Gradle consumers |

**Skip `OptionalDependenciesPlugin`** when an optional feature requires consumers to coordinate multiple dependencies and compatible versions. If consumers have to copy three or four versioned coordinates from your README, splitting the feature into its own source set and exposing it via `registerFeature` prevents version drift.

**Skip `registerFeature` on `sourceSets["main"]`** if you need a single JAR that survives the Gradle 9.0 upgrade, or if most of your consumers use Maven and can't consume Gradle capabilities anyway. In those cases, either keep the `OptionalDependenciesPlugin` pattern or extract the optional integration into its own module.

## Production pitfalls and checklist

Two edge cases surfaced during verification and are worth catching before you publish an internal library.

> **Isolate optional types from core classes for JVM verification**: If a core class like `CoreGreeter` contains both `greet()` and a `catch (JsonProcessingException e)` block in another method, calling only `greet()` in a consumer without Jackson immediately fails during JVM bytecode verification with `NoClassDefFoundError: com/fasterxml/jackson/core/JsonProcessingException`. Always isolate optional dependency references into dedicated classes (`CoreGreeter` vs. `OptionalJsonSerializer`).
{: .prompt-warning }

> **BOM-managed versions leave `dep.version` null**: The minimal `OptionalDependenciesPlugin` above reads `dep.version` directly when writing XML. If your library delegates versions to a [shared BOM via `platform(...)`](/en/posts/gradle-shared-version-catalog-and-company-bom/) and writes `optional("com.fasterxml.jackson.core:jackson-databind")` without a version, `dep.version` is `null` and the generated POM misses `<version>`. Production plugins (like Spring Boot's publishing conventions) resolve the concrete version from `ResolvedComponentResult` before writing the POM.
{: .prompt-warning }

Before rolling out optional dependencies in a shared library, run through these checks:

- [ ] Decide upfront whether the optional code must live in the main JAR or can be split into a separate source set (classifier JAR) or module.
- [ ] Isolate all optional-dependency imports into separate classes, and test consumer behavior both with and without the dependency on `runtimeClasspath`.
- [ ] If you combine `optional(...)` with a BOM, verify that the published `.pom` includes concrete `<version>` elements rather than blank entries.
- [ ] Run publishing tasks with `--warning-mode all` to catch Gradle 9.0 deprecation errors and Maven capability mapping warnings early.

{% linkpreview "https://docs.gradle.org/8.14.8/userguide/feature_variants.html" %}

{% linkpreview "https://docs.gradle.org/8.14.8/userguide/upgrading_version_8.html#deprecate_register_feature_main_source_set" %}
