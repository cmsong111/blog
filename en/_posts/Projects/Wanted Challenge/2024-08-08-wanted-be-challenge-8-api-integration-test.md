---
title: "Testing Spring Boot APIs with Kotest and ArchUnit"
description: "Organize Spring Boot integration tests with Kotest and fixtures, catch false-positive MockMvc assertions, and enforce package boundaries with ArchUnit."
date: 2024-08-08 12:00:00 +0000
tags: [spring-boot, kotlin, testing, fixture-monkey, architecture]
alt_url: /posts/Wanted-be-challenge-8-api-Integration-test/
mermaid: true
image:
  path: /assets/images/2024-08-01/wanted-challenge-banner.jpg
  alt: "Wanted Backend Challenge banner for integration and architecture tests"
---

> Some of my Kotlin MockMvc tests passed even when the endpoint returned an error. I fixed the missing matcher registration, then separated HTTP integration tests, token unit tests, and architecture tests so each checked a different boundary.

> The examples use **Java 21, Kotlin 1.9.25, Spring Boot 3.5.16, Kotest 5.9.1, Fixture Monkey 1.2.4, and ArchUnit 1.4.1**.
{: .prompt-info }

## Reusing the Spring test context

Every REST endpoint branches into multiple HTTP outcomes: `200`, `201`, or `204` on success, and `400`, `401`, `403`, or `404` on validation and security failures. Writing those branches with deeply nested JUnit 5 `@Nested` classes quickly adds boilerplate. Kotest's `DescribeSpec` organizes each endpoint into a `describe` block with flat, readable `it` cases. Registering `SpringExtension` once inside `AbstractProjectConfig` removes repeated extension annotations from every integration test class.

```kotlin
// src/test/kotlin/org/project/portfolio/config/KotestProjectConfig.kt
package org.project.portfolio.config

import io.kotest.core.config.AbstractProjectConfig
import io.kotest.extensions.spring.SpringExtension

class KotestProjectConfig : AbstractProjectConfig() {
    override fun extensions() = listOf(SpringExtension)
}
```

Next, I removed `@DirtiesContext` from the integration tests. Marking test classes with `@DirtiesContext` creates two recurring headaches in a Spring Boot suite:

- **Broken context caching**: Spring discards and rebuilds the `ApplicationContext`, Hibernate `SessionFactory`, and Spring Security filter chain on every test class, multiplying CI runtime.
- **Shared H2 schema collisions**: Pairing `jdbc:h2:mem:testdb;MODE=PostgreSQL;DB_CLOSE_DELAY=-1` with `ddl-auto: create-drop` drops and recreates tables on every context teardown, which leaves shared in-memory state out of sync across specs.

| Isolation strategy | Strength | Trade-off to watch |
| :--- | :--- | :--- |
| `@DirtiesContext` | Resets every bean and singleton between classes | Invalidates Spring context cache and collides with shared H2 `create-drop` |
| `@Transactional` rollback | Reuses a single `ApplicationContext` for fast runs | Data committed by `REQUIRES_NEW` or `@Async` listeners escapes rollback |

Synchronous tests rely on `@Transactional` rollback so the entire suite shares one cached Spring context. Whenever a flow spawns a `REQUIRES_NEW` transaction or triggers an asynchronous event listener that commits on another thread, that write outlives the test transaction; those specific specs clean up their committed rows explicitly.

## Combining fixtures with explicit test inputs

Gradle's `java-test-fixtures` plugin isolates reusable factories under `src/testFixtures/kotlin`, keeping helper builders out of production artifacts while making them easy to share across test suites. Because test-fixture dependencies stay scoped to `testFixturesImplementation`, neither Fixture Monkey nor jqwik ever leaks onto the runtime classpath of the production JAR. I combined [Fixture Monkey](/en/posts/fixture-monkey/) with `KotlinPlugin`, `SimpleValueJqwikPlugin`, and `JakartaValidationPlugin` so generated request DTOs automatically satisfy Bean Validation constraints like `@NotBlank` and `@Size`. In `ArticleFixture`, I explicitly pin `images` to `null` and inject a real `authorId` so generated payloads don't fail on invalid multipart fields or nonexistent foreign keys.

{% linkpreview "https://docs.gradle.org/current/userguide/java_testing.html#sec:java_test_fixtures" %}

```kotlin
// src/testFixtures/kotlin/ArticleFixture.kt
import com.navercorp.fixturemonkey.FixtureMonkey
import com.navercorp.fixturemonkey.api.plugin.SimpleValueJqwikPlugin
import com.navercorp.fixturemonkey.jakarta.validation.plugin.JakartaValidationPlugin
import com.navercorp.fixturemonkey.kotlin.KotlinPlugin
import com.navercorp.fixturemonkey.kotlin.giveMeBuilder
import org.project.portfolio.article.domain.Article
import org.project.portfolio.article.presentation.request.ArticleForm
import java.time.Instant

object ArticleFixture {
    private val fixtureMonkey: FixtureMonkey = FixtureMonkey.builder()
        .plugin(KotlinPlugin())
        .plugin(SimpleValueJqwikPlugin())
        .plugin(JakartaValidationPlugin())
        .build()

    fun getRandomArticle(authorId: Long): ArticleForm {
        return fixtureMonkey.giveMeBuilder<ArticleForm>()
            .set("images", null)
            .set("authorId", authorId)
            .sample()
    }

    fun createArticle(
        articleForm: ArticleForm? = getRandomArticle(1)[0],
        authorId: Long = 1L,
        articleId: Long = 1L,
        createdAt: Instant = Instant.now(),
    ): Article {
        return Article(
            id = articleId,
            title = articleForm?.title ?: "An article title",
            content = articleForm?.content ?: "The article body",
            images = listOf(),
            authorId = authorId,
        ).apply {
            this.createdAt = createdAt
        }
    }
}
```

Random fixture generation is great for surfacing unexpected characters or boundary lengths, but it becomes a source of flaky tests if you randomize the exact fields your assertion depends on. A keyword search test needs a deterministic search token and a known matching title; a sorting test needs fixed timestamps or explicit values. I pin the fields under test to explicit constants and let Fixture Monkey fill only the surrounding valid noise.

## Registering the MockMvc assertions

The worst bug I ran into while writing the API suite was a silent **false-positive**: a test that stayed green even when the endpoint returned `404 Not Found` or `500 Internal Server Error`.

```kotlin
// Incorrect: this does not register an assertion
mockMvc.get("/api/v1/articles") {
    contentType = MediaType.APPLICATION_JSON
}.andExpect {
    status().isOk // The Java method creates a ResultMatcher that is discarded
}
```

The root cause sits inside Spring's Kotlin MockMvc DSL. `ResultActionsDsl.andExpect` executes a `MockMvcResultMatchersDsl` lambda and collects matchers into an internal list only when you invoke Kotlin DSL builder functions such as `status { isOk() }` or `jsonPath("...") { value(...) }`. Calling the Java static method `MockMvcResultMatchers.status().isOk` inside that lambda simply instantiates a `ResultMatcher` and discards the return value. Because the internal matcher list remains empty, the assertion loop runs zero checks and reports a pass.

| Call pattern | Matcher registered? | Behavior |
| :--- | :--- | :--- |
| `mockMvc.get { }.andExpect { status().isOk }` | No (false positive) | Returned Java `ResultMatcher` is discarded; always passes |
| `mockMvc.get { }.andExpectAll { status { isOk() } }` | Yes (Kotlin DSL) | Registers every matcher and reports all failures together |
| `mockMvc.perform(...).andExpectAll(status().isCreated)` | Yes (Java API) | Passes Java `ResultMatcher` varargs directly to MockMvc |

Switching to `andExpectAll` fixes both visibility and reliability: instead of stopping on the first mismatch, MockMvc evaluates every status and JSON path check in a single run. For multipart uploads that use `mockMvc.perform`, you are in the Java API, so passing `status().isCreated` and `jsonPath(...)` as varargs to `andExpectAll(...)` is valid and executes normally. In the article tests below, the search keyword is pinned while the user registration data comes from a fixture.

```kotlin
// src/test/kotlin/org/project/portfolio/article/ArticlesApiTest.kt (excerpt)
@Transactional
@DisplayName("Articles API integration tests")
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT)
@AutoConfigureMockMvc
class ArticlesApiTest(
    private val mockMvc: MockMvc,
    private val authService: AuthService,
    private val articleService: ArticleCommandService,
) : DescribeSpec({
    val userRegisterForm = UsersFixture.getRandomRegisterRequest()
    val author = authService.register(userRegisterForm)
    val authorToken = authService.login(userRegisterForm.email, userRegisterForm.password)

    describe("GET /api/v1/articles - List articles") {
        it("200 OK - filters results by keyword") {
            val uniqueKeyword = "UNIQUE_SEARCH_KEYWORD_999"
            articleService.createArticle(
                email = author.email,
                articleForm = ArticleForm(
                    title = "Title $uniqueKeyword",
                    content = "Body for the search test",
                    tags = listOf("kotlin", "spring"),
                ),
            )

            mockMvc.get("/api/v1/articles") {
                param("keyword", uniqueKeyword)
                contentType = MediaType.APPLICATION_JSON
            }.andExpectAll {
                status { isOk() }
                jsonPath("$.content.length()") { value(1) }
                jsonPath("$.content[0].title") { value("Title $uniqueKeyword") }
                jsonPath("$.content[0].tags[0]") { value("kotlin") }
            }
        }
    }

    describe("POST /api/v1/articles - Create an article") {
        it("201 Created - creates an article with images and tags") {
            val file = MockMultipartFile(
                "images", "image.jpg", "image/jpeg", "fake-image-content".toByteArray(),
            )

            mockMvc.perform(
                multipart("/api/v1/articles")
                    .file(file)
                    .param("title", "Test title")
                    .param("content", "Test body")
                    .param("tags", "spring", "kotlin")
                    .withJwt(authorToken)
                    .contentType(MediaType.MULTIPART_FORM_DATA),
            ).andExpectAll(
                status().isCreated,
                jsonPath("$.title").value("Test title"),
                jsonPath("$.tags[0]").value("spring"),
                jsonPath("$.tags[1]").value("kotlin"),
            )
        }
    }
})
```

In the notification API tests, I also assert that the nested `receiver` entity does not appear in the JSON payload by checking `doesNotExist()`. That single assertion guards against accidental entity serialization that would leak password hashes or phone numbers. The same spec verifies role-based authorization on the admin broadcast endpoint (`202 Accepted` for admins versus `403 Forbidden` for regular users).

```kotlin
// src/test/kotlin/org/project/portfolio/notification/NotificationsApiTest.kt (excerpt)
mockMvc.get("/api/v1/notifications") {
    withJwt(userToken)
}.andExpectAll {
    status { isOk() }
    content { contentType(MediaType.APPLICATION_JSON) }
    jsonPath("$.content[0].title") { value("Test notification") }
    jsonPath("$.content[0].receiverId") { value(user.id) }
    jsonPath("$.content[0].receiver") { doesNotExist() }
}
```

> Never mix Java static matchers (`status()`, `jsonPath()`) inside a Kotlin MockMvc DSL block. When adopting an unfamiliar DSL pattern, temporarily flip one expected status or value to a wrong one and confirm the test actually fails before trusting a green run.
{: .prompt-warning }

## Testing token rules outside the web layer

Booting a full `@SpringBootTest` context just to test JWT signing, expiration, and claim validation wastes time and obscures failure causes. In `JwtProviderTest`, I instantiate `JwtConfig` and `JwtProvider` directly in plain Kotlin without starting Spring. The core security invariant here is **strict separation between access tokens and refresh tokens**: if the decoder forgets to enforce a token-type claim, an attacker holding a refresh token could call protected APIs directly, or replay an access token against the token-refresh endpoint.

```kotlin
// src/test/kotlin/org/project/portfolio/auth/JwtProviderTest.kt (excerpt)
class JwtProviderTest :
    DescribeSpec({
        val jwtProperties = JwtProperties(
            secret = "test-secret-key-at-least-32-bytes-long-for-hs256",
            issuer = "test-issuer",
            accessExpiry = 3600,
            refreshExpiry = 604800,
        )
        val jwtConfig = JwtConfig(jwtProperties)
        val accessDecoder = jwtConfig.jwtDecoder()
        val refreshDecoder = jwtConfig.refreshJwtDecoder()
        val authConverter = jwtConfig.jwtAuthenticationConverter()
        val jwtProvider = JwtProvider(
            jwtProperties = jwtProperties,
            jwtEncoder = jwtConfig.jwtEncoder(),
            refreshJwtDecoder = refreshDecoder,
        )

        describe("Spring OAuth2 Resource Server JWT") {
            it("issues and verifies an access token and converts roles") {
                val token = jwtProvider.createAccessToken("user@test.com", setOf(UserRole.USER, UserRole.ADMIN))
                val jwt = accessDecoder.decode(token)
                val auth = authConverter.convert(jwt)!!

                jwt.subject shouldBe "user@test.com"
                auth.authorities.map { it.authority } shouldContainExactlyInAnyOrder listOf("ROLE_USER", "ROLE_ADMIN")
            }

            it("rejects a refresh token in the access decoder") {
                val refreshToken = jwtProvider.createRefreshToken("user@test.com", "refresh-jit-123")
                shouldThrow<JwtValidationException> { accessDecoder.decode(refreshToken) }
            }

            it("rejects an access token in the refresh decoder") {
                val accessToken = jwtProvider.createAccessToken("user@test.com", setOf(UserRole.USER))
                shouldThrow<UnauthorizedException> { jwtProvider.decodeRefreshToken(accessToken) }
            }

            it("rejects an expired access token") {
                val expiredToken = jwtProvider.createAccessToken(
                    email = "user@test.com",
                    roles = setOf(UserRole.USER),
                    issuedAt = Instant.now().minusSeconds(7200),
                    duration = 60,
                )
                shouldThrow<JwtValidationException> { accessDecoder.decode(expiredToken) }
            }
        }
    })
```

Accepting `issuedAt` and `duration` as parameters on `createAccessToken` lets the test mint a token that expired two hours ago in microseconds. That avoids `Thread.sleep` completely and removes timing jitter near clock boundaries.

## Enforcing dependencies at build time

Architectural conventions—such as keeping the `domain` layer free of framework imports or forcing `article` to talk to `notification` only through domain events—erode quietly when left solely to human code reviews. Adding ArchUnit to the Kotest suite inspects the compiled JVM bytecode during every Gradle test run and fails the build the moment an illegal import slips in.

```mermaid
flowchart TD
    P["presentation / infrastructure"] --> A["application"]
    A --> D["Domain"]
    D -.->|"Reverse dependency blocked"| P
    ART["Article domain"] -.->|"Use events"| NOTI["Notification domain"]
```

```kotlin
// src/test/kotlin/org/project/portfolio/ArchitectureTest.kt
package org.project.portfolio

import com.tngtech.archunit.core.importer.ClassFileImporter
import com.tngtech.archunit.core.importer.ImportOption
import com.tngtech.archunit.lang.syntax.ArchRuleDefinition.noClasses
import io.kotest.core.spec.style.DescribeSpec

class ArchitectureTest :
    DescribeSpec({
        val classes = ClassFileImporter()
            .withImportOption(ImportOption.DoNotIncludeTests())
            .importPackages("org.project.portfolio")

        describe("Three-layer architecture dependencies") {
            it("domain packages cannot depend on application, presentation, or infrastructure") {
                noClasses()
                    .that().resideInAPackage("..domain..")
                    .should().dependOnClassesThat().resideInAnyPackage(
                        "..application..",
                        "..presentation..",
                        "..infrastructure..",
                    )
                    .allowEmptyShould(true)
                    .check(classes)
            }

            it("article communicates with notification through events") {
                noClasses()
                    .that().resideInAPackage("org.project.portfolio.article..")
                    .should().dependOnClassesThat().resideInAPackage("org.project.portfolio.notification..")
                    .check(classes)
            }
        }
    })
```

`ImportOption.DoNotIncludeTests()` keeps test helpers from triggering false violations while scanning production bytecode. `.allowEmptyShould(true)` prevents false failures when an optional package slice is still empty early in a project. Treat that flag with care, though: a mistyped package pattern can also match zero classes and pass silently, so verify that new packages are actually scanned when you add them. Combining HTTP integration specs, fast token unit tests, and ArchUnit bytecode checks catches both functional regressions and architectural drift in CI.

Before shipping a test suite with this setup, walk through four checks:

- [ ] Pin search and sort inputs to explicit constants (both matching and non-matching rows) so random fixtures never cause flaky assertions.
- [ ] Deliberately break one expected HTTP status when adding a new Kotlin MockMvc DSL pattern to confirm the matcher is registered and fails loudly.
- [ ] Cover expired tokens and cross-type token rejection (`access` vs `refresh`) in fast unit tests without booting Spring.
- [ ] Run ArchUnit layer and module boundary rules alongside functional tests in CI so reverse dependencies fail the build immediately.

{% linkpreview "https://www.archunit.org/userguide/html/000_Index.html" %}
{% linkpreview "https://github.com/cmsong111/Wanted-PreOnBoarding-Backend-Challenge" %}
