---
title: "Showing the latest Git commit in Spring Boot Swagger UI"
description: "Use gradle-git-properties and Spring Boot's GitProperties bean to surface the latest commit hash, branch, and timestamp in Swagger UI safely."
date: 2024-10-05 12:00:00 +0900
tags: [spring-boot, rest-api, documentation, gradle, git]
alt_url: /posts/swagger-git-properties-commit-info/
---

> When collaborating with frontend engineers on a shared dev server, questions like "Did my latest PR deploy yet?" come up constantly. This post shows how to surface the deployed commit hash, branch, timestamp, and GitHub diff link directly in Swagger UI using `gradle-git-properties` and Spring Boot's `GitProperties` bean.

> Environment: Spring Boot 3.x, Kotlin, Java 21, Gradle Kotlin DSL, `springdoc-openapi-starter-webmvc-ui`
{: .prompt-info }

## Why put commit metadata in Swagger UI

After pushing an API change to a development or staging server, frontend and QA teammates often need to verify whether a specific commit is live and which branch is currently running. When someone files a bug report against a shared staging environment, the first five minutes often go to checking whether the server is running the latest merge or an older build. Checking GitHub Actions logs, container image tags, or SSH logs works, but it forces everyone to leave the API documentation they already have open—and not every collaborator has CI or cluster read access.

Putting deployment metadata right in Swagger UI's top `Info` section removes that back-and-forth. Here is how the common options compare:

| Approach | Pros | Cons |
| :--- | :--- | :--- |
| CI logs or container tags | Zero application code required | Slow for frontend and QA teammates to check; requires CI or registry access |
| `/actuator/info` | Fits monitoring and automated checks | Separate endpoint from the API docs |
| Swagger UI `Info` block | Commit link, branch, and timestamp visible on the API page | Requires production gating, a test fixture, and full CI checkout |

### When not to use this approach

This pattern belongs strictly on internal development and staging servers where teammates already rely on Swagger UI. Don't surface commit messages, branch names, developer emails, or repository URLs on public-facing API docs or internet-accessible production endpoints—that leaks internal tooling and repository structure. It's also a poor fit for builds that run from exported source tarballs without a `.git` directory, or regulated environments where build metadata must stay inside private observability dashboards rather than application responses.

## Configuring gradle-git-properties and how it works

To pass build-time Git metadata into your Spring Boot application, add the `com.gorylenko.gradle-git-properties` plugin in `build.gradle.kts`:

```kotlin
// build.gradle.kts
plugins {
    kotlin("jvm") version "1.9.25"
    kotlin("plugin.spring") version "1.9.25"
    id("org.springframework.boot") version "3.5.16"
    id("io.spring.dependency-management") version "1.1.7"
    id("com.gorylenko.gradle-git-properties") version "2.5.7"
}

group = "org.project"
version = "2.0.0"

dependencies {
    implementation("org.springframework.boot:spring-boot-starter-web")
    implementation("org.springdoc:springdoc-openapi-starter-webmvc-ui:2.8.17")
}
```

With just that plugin applied, Spring Boot wires up a `GitProperties` bean automatically through three steps:

1. **Build-time resource generation**: The plugin hooks its `generateGitProperties` task into Gradle's `processResources` phase. At build time, it reads branch, commit hash, commit message, timestamp, and remote URL metadata from `.git` and writes `build/resources/main/git.properties`.
2. **Conditional auto-configuration**: Spring Boot's `ProjectInfoAutoConfiguration` evaluates `@ConditionalOnResource(resources = "${spring.info.git.location:classpath:git.properties}")`. It registers a `GitProperties` bean only when that file exists on the classpath—if the file is missing, no bean is created at all.
3. **Automatic prefix stripping**: `GitProperties` strips the leading `git.` prefix from keys when loading the file, so you can read values with typed helpers like `gitProperties.branch`, `gitProperties.shortCommitId`, and `gitProperties.commitTime`, or look up any extra property with `gitProperties.get("commit.message.full")`.

If you want finer control over what ends up inside the JAR, the plugin exposes a `gitProperties { ... }` DSL block in `build.gradle.kts`. For instance, setting `keys` lets you drop sensitive fields like `git.commit.user.email` or `git.build.host` at build time so they never reach the classpath. You can also set `failOnNoGitDirectory = false` if you need local archive builds without a `.git` folder to succeed without error.

## Wiring GitProperties into SwaggerConfig

Inject the auto-configured `GitProperties` bean into `SwaggerConfig` and render the commit details inside the OpenAPI `Info` object's `description` and `version` fields:

```kotlin
// src/main/kotlin/org/project/portfolio/config/SwaggerConfig.kt
package org.project.portfolio.config

import io.swagger.v3.oas.models.Components
import io.swagger.v3.oas.models.OpenAPI
import io.swagger.v3.oas.models.info.Contact
import io.swagger.v3.oas.models.info.Info
import io.swagger.v3.oas.models.security.SecurityScheme
import org.springframework.boot.info.GitProperties
import org.springframework.context.annotation.Bean
import org.springframework.stereotype.Component
import java.time.ZonedDateTime
import java.time.format.DateTimeFormatter

/** Swagger / OpenAPI configuration */
@Component
class SwaggerConfig(
    private val gitProperties: GitProperties,
) {
    @Bean
    fun openAPI(): OpenAPI {
        return OpenAPI().components(
            Components().apply {
                securitySchemes(
                    mapOf(
                        BEARER_AUTH to securityScheme(),
                    ),
                )
            },
        ).info(info())
    }

    /**
     * Bearer Auth Security Scheme
     */
    private fun securityScheme(): SecurityScheme {
        return SecurityScheme()
            .type(SecurityScheme.Type.HTTP)
            .description(
                """<h3>Bearer Auth</h3>
                <p>Pass the issued JWT token in the Authorization header.</p>
                <p>Bearer [your-jwt-token]</p>
                """.trimIndent(),
            )
            .scheme("bearer")
            .bearerFormat("JWT")
    }

    /**
     * OpenAPI Info
     */
    private fun info(): Info {
        // Apply timezone formatting
        val zonedDateTime: ZonedDateTime = ZonedDateTime.ofInstant(gitProperties.commitTime, ZonedDateTime.now().zone)
        val formatter: DateTimeFormatter = DateTimeFormatter.ofPattern("yyyy-MM-dd hh:mm a z")

        // Build direct GitHub commit link
        val commitUrl: String = gitProperties.get("remote.origin.url").replace(".git", "/commit/${gitProperties.shortCommitId}")

        return Info().apply {
            title = "Portfolio Article API"
            description = """<h2>Article API</h2>
                <p>Full source code is available on <a target="_blank" href="${gitProperties.get("remote.origin.url")}">GitHub</a>.</p>
                <p>API documentation generated with springdoc-openapi.</p>
                |<h4>Last Commit Information</h4>
                |<p><strong>Message:</strong> ${gitProperties.get("commit.message.full")}</p>
                |<p><strong>Branch:</strong> ${gitProperties.branch}</p>
                |<p><strong>Commit URL:</strong> <a href="$commitUrl" target="_blank">$commitUrl</a></p>
                |<p><strong>Commit ID:</strong> ${gitProperties.commitId}</p>
                |<p><strong>Commit Time:</strong> ${zonedDateTime.format(formatter)}</p>
                |<p><strong>Committed by:</strong> ${gitProperties.get("commit.user.name")} (${gitProperties.get("commit.user.email")})</p>
            """.trimMargin()
            termsOfService = ""
            contact = Contact().apply {
                name = "Namju Kim"
                email = "user@example.com"
            }
            version = gitProperties.get("build.version")
        }
    }

    companion object {
        const val BEARER_AUTH: String = "Bearer_Authentication"
    }
}
```

Because `gitProperties.commitTime` returns an `Instant`, convert it with `ZonedDateTime.ofInstant(...)` before formatting. Most Docker base images default to `UTC`, which means `ZonedDateTime.now().zone` will also resolve to `UTC`. Either set the container's `TZ` environment variable (for example, `TZ=Asia/Seoul` or `TZ=America/New_York`) or pass an explicit `ZoneId` if your team expects local timestamps.

Replacing `.git` in `remote.origin.url` with `/commit/${gitProperties.shortCommitId}` turns the commit hash into a one-click GitHub diff link. Watch out for SSH remotes, though: if a developer machine or CI runner clones over SSH (`git@github.com:org/repo.git`) instead of HTTPS, `.replace(".git", ...)` alone won't produce a valid browser link. Normalize `git@github.com:` to `https://github.com/` before replacing the suffix, and add null-safe fallbacks (`?: ""`) around `gitProperties.get(...)` if you restrict the generated `keys` list—missing keys return `null` at runtime.

## Caveats in tests, CI/CD, and production

### 1. Preventing `NoSuchBeanDefinitionException` in tests

If your IDE runs tests without triggering Gradle's `processResources` task first, `git.properties` won't exist on the classpath. Spring Boot skips creating `GitProperties`, and context startup fails with `NoSuchBeanDefinitionException` when instantiating `SwaggerConfig`.

Rather than making `GitProperties?` nullable and adding defensive branches to production code, add a lightweight fixture file at `src/test/resources/git.properties`. That keeps your production constructor clean and lets tests exercise `info()` directly.

```properties
# src/test/resources/git.properties
git.branch=File-Upload
git.build.host=MacBook-Pro.local
git.build.user.email=user@example.com
git.build.user.name=Namju Kim
git.build.version=0.0.1-SNAPSHOT
git.closest.tag.commit.count=
git.closest.tag.name=
git.commit.id=e0635482080626111ba16e5d1987f731d6fbe3be
git.commit.id.abbrev=e063548
git.commit.id.describe=
git.commit.message.full=cicd\: lint\n
git.commit.message.short=cicd\: lint
git.commit.time=2025-03-09T22\:23\:32+0900
git.commit.user.email=user@example.com
git.commit.user.name=Namju Kim
git.dirty=true
git.remote.origin.url=https\://github.com/cmsong111/Wanted-PreOnBoarding-Backend-Challenge.git
git.tags=
git.total.commit.count=49
```

### 2. GitHub Actions shallow clones (`fetch-depth: 0`)

`actions/checkout` defaults to `fetch-depth: 1`, which pulls only the latest commit. Under a shallow clone, Git tags and total commit counts are missing from the generated `git.properties`. Set `fetch-depth: 0` in your workflow so the plugin sees the full history:

```yaml
# .github/workflows/ci-cd.yaml
steps:
  - uses: actions/checkout@v7
    with:
      fetch-depth: 0
```

### 3. Missing `.git` directory in Docker multi-stage builds

Many Docker setups exclude `.git` in `.dockerignore` to keep the build context small. If your multi-stage Dockerfile runs `./gradlew bootJar` inside the container, `generateGitProperties` won't find `.git` and the build will fail. Either build the bootable JAR on the CI runner first and copy only the artifact into the runtime image, or keep `.git` available in the build stage while ensuring it is never copied into the final runtime layer.

### 4. Disabling Swagger exposure in production

Commit messages, branch names, developer emails, and repository URLs are internal metadata. Disable Swagger by default in your production profile (`application-prod.yml`) and toggle it only via an explicit environment variable if needed:

```yaml
# src/main/resources/application-prod.yml
springdoc:
  api-docs:
    enabled: ${SWAGGER_ENABLED:false}
  swagger-ui:
    enabled: ${SWAGGER_ENABLED:false}
```

> Turning off `swagger-ui.enabled` alone is not enough—`/v3/api-docs` will still serve the raw OpenAPI JSON containing your commit metadata. Always disable `api-docs.enabled` alongside it.
{: .prompt-warning }

## Checklist and references

Wiring `gradle-git-properties` and `GitProperties` into `SwaggerConfig` gives everyone on the team immediate visibility into what's deployed on dev and staging servers. Before rolling this out, verify these four items:

- [ ] Add `src/test/resources/git.properties` so IDE and CI test runs don't fail with `NoSuchBeanDefinitionException`.
- [ ] Set `fetch-depth: 0` in GitHub Actions if you rely on tags or total commit counts.
- [ ] Configure an explicit timezone (`TZ` env var or `ZoneId`) and handle HTTPS vs. SSH `remote.origin.url` formats.
- [ ] Disable both `springdoc.swagger-ui.enabled` and `springdoc.api-docs.enabled` in `application-prod.yml`.

{% linkpreview "https://github.com/n0mer/gradle-git-properties" %}

{% linkpreview "https://docs.spring.io/spring-boot/reference/actuator/endpoints.html#actuator.endpoints.info.git-commit-information" %}
