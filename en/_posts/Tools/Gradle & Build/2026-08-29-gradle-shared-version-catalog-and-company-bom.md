---
title: "Sharing Gradle version catalogs and company BOMs across repos"
description: "Publish a shared Gradle version catalog and java-platform BOM to Nexus, then compare platform(), enforcedPlatform(), and extra overrides in consumer builds."
date: 2026-08-29 10:00:00 +0900
tags: [gradle, spring-boot, build-tools, architecture, java]
alt_url: /posts/gradle-shared-version-catalog-and-company-bom/
mermaid: true
---

> Copying `libs.versions.toml` and Spring Boot versions into every service repository causes version drift as soon as a security patch lands. This guide publishes a shared `version-catalog` and a `java-platform` BOM to a Maven repository, then verifies how consumer services resolve versions using native `platform()` and `enforcedPlatform()` without `io.spring.dependency-management`.

> Verified with **Gradle 8.14.8 (Wrapper), Eclipse Temurin OpenJDK 21 (`21.0.12.1+1-LTS`), and Spring Boot 3.5.16 on macOS arm64**. External artifacts were resolved live from Maven Central and the Gradle Plugin Portal, while the internal Sonatype Nexus Maven2 repository was simulated locally via a `file://` repository (`COMPANY_MAVEN_URL`). Live Nexus HTTPS certificates and proxy routing were outside the local test scope; the snippets below use the same environment-variable pattern for both CI and local runs.
{: .prompt-info }

## Why version management drifts across multiple repositories

Inside a single repository, a local `gradle/libs.versions.toml` and [Gradle build-logic convention plugins](/en/posts/gradle-build-logic-convention-plugin-multimodule/) keep every module aligned. Once services live in separate Git repositories, copying the catalog file stops scaling. One team bumps `commons-lang3` to `3.18.0`, another stays on `3.17.0`, and CVE remediation turns into dozens of manual pull requests.

Teams often try to fix this with either a **shared Version Catalog** or a **company BOM (`java-platform`)** alone, then hit the limits of whichever one they picked. They solve different layers of the problem:

| Aspect | Shared Version Catalog (`version-catalog`) | Company BOM (`java-platform`) | Combined setup |
| :--- | :--- | :--- | :--- |
| **Primary job** | Share dependency aliases, bundles, and plugin IDs/versions | Enforce version constraints and align transitive dependencies | Catalog owns **coordinates & bundles**; BOM owns **versions** |
| **Transitive control** | Applies only to direct declarations | Applies constraints across the entire dependency graph | Inherits Spring Boot BOM and upgrades patched libs globally |
| **Maven compatibility** | Gradle only (`.toml`) | Generates a standard Maven `.pom` (`<dependencyManagement>`) | Works for both Gradle and Maven services |
| **IDE autocomplete** | Type-safe accessors (`companyLibs.*`) | None (raw string coordinates) | Clean, versionless `build.gradle.kts` files |

**When not to use this:** If all your services live in a single monorepo, keep using a local `libs.versions.toml` with `build-logic`. Even in a multi-repo setup, if you only maintain one or two services, running a separate platform repository and Nexus release cycle adds more friction than it removes. This pattern pays off once three or more independent repositories share the same Spring Boot and internal library baseline.

## Architecture and separation of responsibilities

A dedicated producer repository (`company-platform`) publishes two artifacts—`company-bom` and `company-catalog`—to Sonatype Nexus. Consumer service repositories (`order-service`, etc.) import the catalog in `settings.gradle.kts` and apply the BOM in `build.gradle.kts`.

```mermaid
flowchart TD
    P["Producer repo (company-platform)"] --> BOM["company-bom (java-platform)"]
    P --> CAT["company-catalog (version-catalog)"]
    BOM -->|"publish (.pom / .module)"| NEXUS["Internal Nexus Maven2 repo"]
    CAT -->|"publish (.toml)"| NEXUS
    NEXUS -->|"from() + platform()"| SVC["Consumer repo (order-service)"]
```

The key rule is keeping **one source of truth for library versions inside the BOM**. If you declare library versions in both `libs.versions.toml` and `company-bom`, you'll eventually ship conflicting numbers. Instead, put only the `company-bom` version and Gradle plugin versions in `libs.versions.toml`, and register regular libraries as versionless coordinates.

Under the hood, publishing a `java-platform` module produces two metadata files:
1. **`company-bom-1.0.0.pom`**: Contains standard Maven `<dependencyManagement>` entries and `<scope>import</scope>`, so Maven projects in the same organization can import it directly.
2. **`company-bom-1.0.0.module`**: Gradle Module Metadata recording `org.gradle.category: platform` and `dependencyConstraints`. Gradle consumers read these constraints during dependency graph resolution.

## Producer repo: publishing the company BOM and shared version catalog

The `company-platform` repository contains two subprojects: `company-bom` and `company-catalog`.

### Company BOM (`company-bom/build.gradle.kts`)

A `java-platform` project rejects dependencies by default. To import another BOM such as `spring-boot-dependencies`, you must enable `javaPlatform { allowDependencies() }`.

```kotlin
// company-platform/company-bom/build.gradle.kts
plugins {
    `java-platform`
    `maven-publish`
}

group = "com.company.platform"
version = "1.0.0"

javaPlatform {
    // Required to import external BOMs such as spring-boot-dependencies
    allowDependencies()
}

dependencies {
    // 1. Inherit the baseline framework BOM (Spring Boot 3.5.16)
    api(platform("org.springframework.boot:spring-boot-dependencies:3.5.16"))

    // 2. Pin company-standard library versions and override Spring Boot defaults
    constraints {
        // Bump commons-lang3 from Spring Boot's 3.17.0 default to 3.18.0
        api("org.apache.commons:commons-lang3:3.18.0")
        // Manage a shared library not covered by Spring Boot BOM
        api("com.google.guava:guava:33.7.2-jre")
    }
}

publishing {
    publications {
        create<MavenPublication>("companyBom") {
            from(components["javaPlatform"])
            artifactId = "company-bom"
        }
    }
    repositories {
        maven {
            name = "CompanyNexus"
            // Production CI: default Nexus URL + NEXUS_USERNAME / NEXUS_PASSWORD
            // Local test: COMPANY_MAVEN_URL=file:///tmp/gradle-exp-1/local-nexus-repo
            val repoUrl = providers.environmentVariable("COMPANY_MAVEN_URL")
                .orElse("https://nexus.company.internal/repository/maven-releases/")
                .get()
            url = uri(repoUrl)
            if (repoUrl.startsWith("http://") || repoUrl.startsWith("https://")) {
                credentials {
                    username = providers.environmentVariable("NEXUS_USERNAME").orNull
                    password = providers.environmentVariable("NEXUS_PASSWORD").orNull
                }
            }
        }
    }
}
```

### Shared version catalog (`company-catalog`)

In `libs.versions.toml`, declare versions only for `companyBom` and plugins. Leave individual library entries versionless so `company-bom` stays in control, and group common stacks under `[bundles]`.

```toml
# company-platform/company-catalog/libs.versions.toml
[versions]
companyBom = "1.0.0"
springBoot = "3.5.16"

[libraries]
company-bom = { module = "com.company.platform:company-bom", version.ref = "companyBom" }
# Versions come from company-bom; register coordinates only
spring-boot-starter-web = { module = "org.springframework.boot:spring-boot-starter-web" }
spring-boot-starter-test = { module = "org.springframework.boot:spring-boot-starter-test" }
commons-lang3 = { module = "org.apache.commons:commons-lang3" }
guava = { module = "com.google.guava:guava" }

[bundles]
spring-web-standard = ["spring-boot-starter-web", "commons-lang3", "guava"]

[plugins]
spring-boot = { id = "org.springframework.boot", version.ref = "springBoot" }
```

The `company-catalog/build.gradle.kts` module packages this TOML file using the `version-catalog` plugin and publishes `components["versionCatalog"]` with the same repository configuration:

```kotlin
// company-platform/company-catalog/build.gradle.kts
plugins {
    `version-catalog`
    `maven-publish`
}

group = "com.company.platform"
version = "1.0.0"

catalog {
    versionCatalog {
        from(files("libs.versions.toml"))
    }
}

publishing {
    publications {
        create<MavenPublication>("companyCatalog") {
            from(components["versionCatalog"])
            artifactId = "company-catalog"
        }
    }
    repositories {
        maven {
            name = "CompanyNexus"
            val repoUrl = providers.environmentVariable("COMPANY_MAVEN_URL")
                .orElse("https://nexus.company.internal/repository/maven-releases/")
                .get()
            url = uri(repoUrl)
            if (repoUrl.startsWith("http://") || repoUrl.startsWith("https://")) {
                credentials {
                    username = providers.environmentVariable("NEXUS_USERNAME").orNull
                    password = providers.environmentVariable("NEXUS_PASSWORD").orNull
                }
            }
        }
    }
}
```

Running `./gradlew publish` in the producer repo generates and publishes the `.pom`, `.module`, and `.toml` artifacts together:

```text
> Task :company-bom:generateMetadataFileForCompanyBomPublication
> Task :company-bom:generatePomFileForCompanyBomPublication
> Task :company-bom:publishCompanyBomPublicationToCompanyNexusRepository
> Task :company-bom:publish
> Task :company-catalog:generateCatalogAsToml
> Task :company-catalog:generateMetadataFileForCompanyCatalogPublication
> Task :company-catalog:generatePomFileForCompanyCatalogPublication
> Task :company-catalog:publishCompanyCatalogPublicationToCompanyNexusRepository
> Task :company-catalog:publish

BUILD SUCCESSFUL in 6s
```

Inspecting the generated `company-bom-1.0.0.pom` confirms that Gradle emitted a standard Maven BOM with both our constraints and the imported `spring-boot-dependencies` BOM:

```xml
<!-- Excerpt from company-bom-1.0.0.pom -->
<packaging>pom</packaging>
<dependencyManagement>
  <dependencies>
    <dependency>
      <groupId>org.apache.commons</groupId>
      <artifactId>commons-lang3</artifactId>
      <version>3.18.0</version>
    </dependency>
    <dependency>
      <groupId>com.google.guava</groupId>
      <artifactId>guava</artifactId>
      <version>33.7.2-jre</version>
    </dependency>
    <dependency>
      <groupId>org.springframework.boot</groupId>
      <artifactId>spring-boot-dependencies</artifactId>
      <version>3.5.16</version>
      <type>pom</type>
      <scope>import</scope>
    </dependency>
  </dependencies>
</dependencyManagement>
```

## Consumer repo: wiring the catalog and BOM in a service

In a separate consumer repository (`order-service`), configure `settings.gradle.kts` to resolve from your Nexus group repository (`maven-public`) and import the published catalog via `from(...)`:

```kotlin
// order-service/settings.gradle.kts
rootProject.name = "order-service"

dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        maven {
            name = "CompanyNexus"
            val repoUrl = providers.environmentVariable("COMPANY_MAVEN_URL")
                .orElse("https://nexus.company.internal/repository/maven-public/")
                .get()
            url = uri(repoUrl)
            if (repoUrl.startsWith("http://") || repoUrl.startsWith("https://")) {
                credentials {
                    username = providers.environmentVariable("NEXUS_USERNAME").orNull
                    password = providers.environmentVariable("NEXUS_PASSWORD").orNull
                }
            }
        }
        mavenCentral()
    }
    versionCatalogs {
        create("companyLibs") {
            from("com.company.platform:company-catalog:1.0.0")
        }
    }
}
```

Then, in `order-service/build.gradle.kts`, drop `io.spring.dependency-management` and apply the BOM with Gradle's native `platform()` function:

```kotlin
// order-service/build.gradle.kts
plugins {
    java
    alias(companyLibs.plugins.spring.boot)
    // io.spring.dependency-management intentionally omitted
}

version = "0.1.0"

dependencies {
    implementation(platform(companyLibs.company.bom))

    // No version strings needed; use catalog aliases and bundles
    implementation(companyLibs.bundles.spring.web.standard)
    testImplementation(companyLibs.spring.boot.starter.test)
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
}

tasks.test {
    useJUnitPlatform()
}
```

Running `./gradlew clean test bootJar` passes with exit code `0` and packages the 24 MB executable JAR (`order-service-0.1.0.jar`) without `io.spring.dependency-management`. You can verify exact version selection with `dependencyInsight`:

```bash
./gradlew dependencyInsight --dependency commons-lang3 --configuration compileClasspath
```

```text
> Task :dependencyInsight
org.apache.commons:commons-lang3:3.18.0
   Selection reasons:
      - By constraint
      - By conflict resolution: between versions 3.18.0 and 3.17.0

org.apache.commons:commons-lang3:3.18.0
\--- com.company.platform:company-bom:1.0.0
     \--- compileClasspath

org.apache.commons:commons-lang3 -> 3.18.0
\--- compileClasspath

org.apache.commons:commons-lang3:3.17.0 -> 3.18.0
\--- org.springframework.boot:spring-boot-dependencies:3.5.16
     \--- com.company.platform:company-bom:1.0.0
          \--- compileClasspath
```

Gradle resolved the conflict between Spring Boot's `3.17.0` and `company-bom`'s `3.18.0` in favor of `3.18.0`. Running the same command for `jackson-databind` and `guava` confirmed `2.21.4` (via `spring-boot-dependencies:3.5.16`) and `33.7.2-jre` (via `company-bom:1.0.0`), both selected `By constraint`.

## Comparing `platform()`, `enforcedPlatform()`, and `extra` overrides

Spring Boot's documentation recommends Gradle's native `platform()` over the legacy `io.spring.dependency-management` plugin. When migrating, the biggest behavioral difference shows up in how version overrides work.

Here are the `dependencyInsight` results for `commons-lang3` across five configurations in `order-service`:

| Consumer BOM declaration | Consumer override request | Selected version | Key `dependencyInsight` reason |
| :--- | :--- | :---: | :--- |
| `platform(company-bom)` | None (catalog alias) | `3.18.0` | `By constraint`, `conflict resolution: 3.18.0 and 3.17.0` |
| `platform(company-bom)` | `commons-lang3:3.20.0` (higher) | `3.20.0` | `conflict resolution: 3.20.0, 3.18.0 and 3.17.0` (`3.18.0 -> 3.20.0`) |
| `platform(company-bom)` | `commons-lang3:3.14.0` (lower) | `3.18.0` | `conflict resolution: 3.18.0, 3.14.0 and 3.17.0` (`3.14.0 -> 3.18.0`) |
| `enforcedPlatform(company-bom)` | `commons-lang3:3.20.0` (higher) | `3.18.0` | `By constraint`, **`Forced`** (`3.20.0 -> 3.18.0`) |
| `platform(company-bom)` | `extra["commons-lang3.version"] = "3.20.0"` | `3.18.0` | `ext` property completely ignored; BOM constraint stands |

With `enforcedPlatform()`, Gradle marks the constraint as `Forced` and downgrades even an explicit higher version requested by the consumer:

```text
> Task :dependencyInsight
org.apache.commons:commons-lang3:3.18.0
   Selection reasons:
      - By constraint
      - Forced

org.apache.commons:commons-lang3:3.18.0
\--- com.company.platform:company-bom:1.0.0
     \--- compileClasspath (requested com.company.platform:company-bom:{strictly 1.0.0})

org.apache.commons:commons-lang3:3.20.0 -> 3.18.0
\--- compileClasspath
```

That gives you a straightforward rule of thumb:
- **Default to `platform()`.** It protects your floor against accidental downgrades (`3.14.0 -> 3.18.0`) while letting an individual service opt into a newer patch (`3.20.0`) through Gradle's normal highest-version-wins resolution.
- **Reserve `enforcedPlatform()` for strict locks.** Because it forces downgrades (`3.20.0 -> 3.18.0`), it can break transitive dependencies that rely on newer APIs and cause `NoSuchMethodError` at runtime.
- **Don't leave `extra["...version"]` properties behind.** Native `platform()` silently ignores Spring's `io.spring.dependency-management` property overrides. Migrate them to `constraints {}` or explicit dependency versions when removing the plugin.

## Operational caveats and checklist

> **Three production pitfalls to watch out for**
> 1. **Never expose `enforcedPlatform()` via `api` in a shared library:** Applying `enforcedPlatform()` in an application module (`order-service`) is a local choice, but leaking it through a published library's `api` scope forces versions on every downstream service.
> 2. **Release the BOM and catalog together:** Because `libs.versions.toml` pins `companyBom = "1.0.0"`, bump and publish both modules from the same release pipeline so consumers only update a single version string in `from("com.company.platform:company-catalog:1.0.1")`.
> 3. **Separate publish and consume Nexus URLs:** Publish to a hosted repository (`maven-releases`) and consume from a group repository (`maven-public`) that aggregates hosted and proxy repositories. Always inject credentials via CI environment variables rather than `gradle.properties` committed to Git.
{: .prompt-warning }

Before rolling this out across your repositories, check off these four items:

- [ ] Split responsibilities cleanly: version constraints in `company-bom`, versionless aliases and bundles in `company-catalog`.
- [ ] Enable `javaPlatform { allowDependencies() }` in `company-bom` before importing `spring-boot-dependencies`.
- [ ] Audit consumer builds for `extra["...version"]` overrides before removing `io.spring.dependency-management`.
- [ ] Pass `NEXUS_USERNAME` and `NEXUS_PASSWORD` through CI secrets and verify version resolution with `./gradlew dependencyInsight`.

{% linkpreview "https://docs.gradle.org/current/userguide/platforms.html" %}

{% linkpreview "https://docs.gradle.org/current/userguide/java_platform_plugin.html" %}

{% linkpreview "https://docs.spring.io/spring-boot/gradle-plugin/managing-dependencies.html" %}
