---
title: "Configuring JWT authentication with Spring Resource Server"
description: "Configure Spring Security's Resource Server for stateless JWT authentication, separate access and refresh decoders, and consistent JSON errors."
date: 2024-08-02 15:00:00 +0000
tags: [spring-security, oauth2, jwt, spring-boot, kotlin]
alt_url: /posts/Wanted-be-challenge-8-security/
mermaid: true
image:
  path: /assets/images/2024-08-01/wanted-challenge-banner.jpg
  alt: "Wanted Backend Challenge banner for Spring Security JWT configuration"
---

> I replaced a custom JWT filter with Spring Security's OAuth 2.0 Resource Server. The standard filter chain handles Bearer authentication, while separate decoders enforce the intended use of access and refresh tokens.

> The examples use **Spring Boot 3.5, Kotlin 1.9, Java 21, and spring-boot-starter-oauth2-resource-server**.
{: .prompt-info }

## Replacing the custom JWT filter

A common first instinct in Spring Boot projects is to wire `OncePerRequestFilter` together with `jjwt`. In practice, that puts header parsing, signature and expiry checks, `SecurityContextHolder` population, and error responses into hand-written filter code. Small mistakes in exception handling are easy to miss: catching a `JwtException` and returning early can leave the servlet response at its default `200 OK` with an empty body, and writing JSON straight to `HttpServletResponse` without delegating to `AuthenticationEntryPoint` often produces inconsistent error shapes across endpoints.

`spring-boot-starter-oauth2-resource-server` replaces that boilerplate with Spring Security's standard pipeline: `BearerTokenAuthenticationFilter` extracts the credential, `NimbusJwtDecoder` verifies signatures and claims, and failures route cleanly through `AuthenticationEntryPoint`.

| Responsibility | Custom JWT filter | Resource Server |
| :--- | :--- | :--- |
| Extract the credential | Parse the authorization header manually | Resolve it through a `BearerTokenResolver` |
| Validate the credential | Compose checks in application code | Use `NimbusJwtDecoder` and the `JwtValidators` chain |
| Report authentication failure | Set status and body explicitly (easy to miss) | Delegate automatically to `AuthenticationEntryPoint` |
| Establish the principal | Build an `Authentication` object by hand | Convert a verified `Jwt` into `JwtAuthenticationToken` |

Because this API is stateless and authenticates through the standard `Authorization: Bearer` header, adopting Resource Server cut custom security code significantly. It also integrates directly with Spring Security's `SecurityContextHolder`, method-security SpEL expressions, and OpenAPI bearer schemes without extra glue code. The trade-off is clear when requirements diverge: if an application transports tokens in `HttpOnly` cookies, needs custom header names, or must reload mutable permissions from a database on every single request, you'll still need a custom `BearerTokenResolver` or a database-backed `JwtAuthenticationConverter` to express those rules explicitly.

In addition, pairing `spring-boot-starter-oauth2-resource-server` with `spring-boot-starter-validation` lets the same configuration layer validate JWT properties at startup and enforce request-level security rules consistently across every controller.

```kotlin
// build.gradle.kts
dependencies {
    implementation("org.springframework.boot:spring-boot-starter-security")
    implementation("org.springframework.boot:spring-boot-starter-oauth2-resource-server")
    implementation("org.springframework.boot:spring-boot-starter-validation")
}
```

## Validating configuration before issuing tokens

HMAC-SHA256 (`HS256`) requires a signing key of at least 32 bytes. If a deployment starts with a short or blank secret, the application boots cleanly and only blows up with a runtime exception on the first login request. To turn that misconfiguration into a startup failure (fail-fast), I annotated `JwtProperties` with `@Validated` and added Jakarta Validation constraints for the secret, issuer, and token lifetimes.

```kotlin
// src/main/kotlin/org/project/portfolio/auth/JwtProperties.kt
@Validated
@ConfigurationProperties(prefix = "jwt")
data class JwtProperties(
    @field:NotBlank(message = "The JWT secret must not be blank.")
    @field:Size(min = 32, message = "The JWT secret must contain at least 32 characters for HS256.")
    val secret: String,
    @field:NotBlank(message = "The JWT issuer must not be blank.")
    val issuer: String,
    @field:Positive(message = "accessExpiry must be positive.")
    val accessExpiry: Long = 3600,
    @field:Positive(message = "refreshExpiry must be positive.")
    val refreshExpiry: Long = 604800,
)
```

In Kotlin 1.9, `@field:` is required on primary-constructor properties so Bean Validation sees the annotations on the backing fields rather than only on constructor parameters. Keep in mind that `@Size(min = 32)` checks character count on a UTF-16 string; if you inject a Base64-encoded secret in production, validate the decoded byte length before creating the `SecretKeySpec`, and source the key from secret management rather than static config files.

`JwtProvider` issues both access and refresh JWTs through Spring's `JwtEncoder`. Both tokens carry standard claims (`jti`, `iss`, `sub`, `iat`, `nbf`, `exp`) plus a custom `token_type` claim. Only access tokens include the `roles` claim, because refresh tokens exist solely to rotate credentials at the refresh endpoint and never authorize protected API calls directly.

```kotlin
// src/main/kotlin/org/project/portfolio/auth/JwtProvider.kt
@Component
class JwtProvider(
    private val jwtProperties: JwtProperties,
    private val jwtEncoder: JwtEncoder,
    @Qualifier("refreshJwtDecoder")
    private val refreshJwtDecoder: JwtDecoder,
) {
    fun createAccessToken(
        email: String,
        roles: Set<UserRole>,
        jit: String = UUID.randomUUID().toString(),
        issuedAt: Instant = Instant.now(),
        duration: Long = jwtProperties.accessExpiry,
    ): String {
        val claims = defaultClaims(email, jit, issuedAt, duration, TokenType.ACCESS_TOKEN)
            .claim("roles", roles.map { it.authority })
            .build()
        return encode(claims)
    }

    fun createRefreshToken(
        email: String,
        jit: String,
        issuedAt: Instant = Instant.now(),
        duration: Long = jwtProperties.refreshExpiry,
    ): String {
        val claims = defaultClaims(email, jit, issuedAt, duration, TokenType.REFRESH_TOKEN).build()
        return encode(claims)
    }

    fun decodeRefreshToken(token: String): RefreshToken {
        return try {
            val jwt = refreshJwtDecoder.decode(token)
            RefreshToken(email = jwt.subject, jit = jwt.id)
        } catch (e: JwtException) {
            throw UnauthorizedException("Invalid token")
        }
    }

    private fun defaultClaims(
        subject: String,
        jit: String,
        issuedAt: Instant,
        duration: Long,
        tokenType: TokenType,
    ): JwtClaimsSet.Builder = JwtClaimsSet.builder()
        .id(jit)
        .issuer(jwtProperties.issuer)
        .subject(subject)
        .issuedAt(issuedAt)
        .notBefore(issuedAt)
        .expiresAt(issuedAt.plusSeconds(duration))
        .claim("token_type", tokenType.name)

    private fun encode(claims: JwtClaimsSet): String {
        val header = JwsHeader.with(MacAlgorithm.HS256).type("JWT").build()
        return jwtEncoder.encode(JwtEncoderParameters.from(header, claims)).tokenValue
    }

    enum class TokenType { ACCESS_TOKEN, REFRESH_TOKEN }
}
```

## Enforcing the token's intended purpose

Because access and refresh tokens share the same signing key and issuer in this setup, signature verification alone isn't enough. Without a purpose check, a client could send a long-lived refresh token in the `Authorization: Bearer` header and pass authentication on protected endpoints. To close that token-confusion gap, `JwtConfig` defines two separate `NimbusJwtDecoder` beans: the `@Primary` `jwtDecoder` accepts only `ACCESS_TOKEN`, while `@Qualifier("refreshJwtDecoder")` accepts only `REFRESH_TOKEN`.

```mermaid
flowchart TD
    A["Bearer request"] --> B["BearerTokenAuthenticationFilter"]
    B --> C["Validate JWT claims"]
    C --> D["Check access token type"]
    D -->|"Invalid"| E["401 JSON ErrorResponse"]
    D -->|"Valid"| F["Convert JWT roles"]
```

```kotlin
// src/main/kotlin/org/project/portfolio/config/JwtConfig.kt
@Configuration
@EnableConfigurationProperties(JwtProperties::class)
class JwtConfig(
    private val jwtProperties: JwtProperties,
) {
    private val secretKey: SecretKey = SecretKeySpec(
        jwtProperties.secret.toByteArray(Charsets.UTF_8),
        "HmacSHA256",
    )

    @Bean
    fun jwtEncoder(): JwtEncoder = NimbusJwtEncoder(ImmutableSecret<SecurityContext>(secretKey))

    @Bean
    @Primary
    fun jwtDecoder(): JwtDecoder = buildDecoder(JwtProvider.TokenType.ACCESS_TOKEN)

    @Bean
    @Qualifier("refreshJwtDecoder")
    fun refreshJwtDecoder(): JwtDecoder = buildDecoder(JwtProvider.TokenType.REFRESH_TOKEN)

    @Bean
    fun jwtAuthenticationConverter(): JwtAuthenticationConverter {
        val authoritiesConverter = JwtGrantedAuthoritiesConverter().apply {
            setAuthoritiesClaimName("roles")
            setAuthorityPrefix("")
        }
        return JwtAuthenticationConverter().apply {
            setJwtGrantedAuthoritiesConverter(authoritiesConverter)
            setPrincipalClaimName("sub")
        }
    }

    private fun buildDecoder(expectedType: JwtProvider.TokenType): JwtDecoder {
        val decoder = NimbusJwtDecoder.withSecretKey(secretKey)
            .macAlgorithm(MacAlgorithm.HS256)
            .build()

        val defaultValidator = JwtValidators.createDefaultWithIssuer(jwtProperties.issuer)
        val tokenTypeValidator = OAuth2TokenValidator<Jwt> { jwt ->
            if (jwt.getClaimAsString("token_type") == expectedType.name) {
                OAuth2TokenValidatorResult.success()
            } else {
                OAuth2TokenValidatorResult.failure(
                    OAuth2Error("invalid_token", "Expected ${expectedType.name} token", null),
                )
            }
        }
        decoder.setJwtValidator(DelegatingOAuth2TokenValidator(defaultValidator, tokenTypeValidator))
        return decoder
    }
}
```

Spring Security's Resource Server picks up the `@Primary` `jwtDecoder` automatically for incoming API requests, while `JwtProvider.decodeRefreshToken()` explicitly injects `@Qualifier("refreshJwtDecoder")`. Wrapping `JwtValidators.createDefaultWithIssuer(...)` and the custom `token_type` validator in `DelegatingOAuth2TokenValidator` guarantees that issuer, expiration, `nbf` clock skew, and token purpose are always checked together. Even if both tokens share the same symmetric secret and issuer string, a refresh token sent to any Bearer-protected route fails validation immediately with an `invalid_token` OAuth2 error before reaching a controller. See [the account API](/en/posts/wanted-be-challenge-8-auth/) for the Redis-backed refresh rotation that runs right after decoding.

Authority mapping is another place where defaults can trip you up. Out of the box, `JwtGrantedAuthoritiesConverter` reads the `scope` (or `scp`) claim and prepends `SCOPE_` to every entry. Since my tokens store `ROLE_USER` and `ROLE_ADMIN` in a `roles` claim, I configured `setAuthoritiesClaimName("roles")` and `setAuthorityPrefix("")`, along with `setPrincipalClaimName("sub")` so `authentication.name` resolves to the user's email. If you forget to clear the default prefix, `ROLE_ADMIN` becomes `SCOPE_ROLE_ADMIN` and every `hasRole('ROLE_ADMIN')` check fails with `403`. Similarly, omitting `setPrincipalClaimName("sub")` won't break email lookup in this setup because `sub` is already the default, but declaring it explicitly documents the contract that `@articleValidator.isEditable(#articleId, authentication.name)` relies on.

## Returning consistent JSON errors

URL authorization follows a **default-deny** policy: only explicitly listed public routes (`OPTIONS`, auth endpoints, public `GET` article/comment/profile endpoints, Swagger, and `/actuator/health`) are permitted, and `anyRequest().authenticated()` guards everything else. Session management stays `STATELESS`, and CSRF is disabled because the API uses Bearer tokens rather than session cookies.

```kotlin
// src/main/kotlin/org/project/portfolio/config/SecurityConfig.kt
@Configuration
@EnableMethodSecurity
class SecurityConfig(
    private val jwtAuthenticationConverter: JwtAuthenticationConverter,
    private val objectMapper: ObjectMapper,
) {
    @Bean
    fun securityFilterChain(http: HttpSecurity): SecurityFilterChain {
        return http
            .csrf { it.disable() }
            .headers { headers -> headers.frameOptions { it.sameOrigin() } }
            .sessionManagement { it.sessionCreationPolicy(SessionCreationPolicy.STATELESS) }
            .authorizeHttpRequests { auth ->
                auth
                    .requestMatchers(HttpMethod.OPTIONS, "/**").permitAll()
                    .requestMatchers(
                        "/api/v1/auth/login",
                        "/api/v1/auth/register",
                        "/api/v1/auth/register/email",
                        "/api/v1/auth/refresh",
                        "/api/v1/auth/logout",
                    ).permitAll()
                    .requestMatchers(
                        HttpMethod.GET,
                        "/api/v1/articles",
                        "/api/v1/articles/*",
                        "/api/v1/articles/*/comments",
                        "/api/v1/users/*",
                    ).permitAll()
                    .requestMatchers("/swagger-ui/**", "/swagger-ui.html", "/v3/api-docs/**", "/actuator/health")
                    .permitAll()
                    .anyRequest().authenticated()
            }
            .oauth2ResourceServer { oauth2 ->
                oauth2.jwt { it.jwtAuthenticationConverter(jwtAuthenticationConverter) }
                oauth2.authenticationEntryPoint(jsonAuthenticationEntryPoint())
                oauth2.accessDeniedHandler(jsonAccessDeniedHandler())
            }
            .exceptionHandling { exceptions ->
                exceptions.authenticationEntryPoint(jsonAuthenticationEntryPoint())
                exceptions.accessDeniedHandler(jsonAccessDeniedHandler())
            }
            .addFilterBefore(LoggingFilter(), UsernamePasswordAuthenticationFilter::class.java)
            .build()
    }

    private fun jsonAuthenticationEntryPoint(): AuthenticationEntryPoint =
        AuthenticationEntryPoint { _, response, _ ->
            response.status = HttpServletResponse.SC_UNAUTHORIZED
            response.contentType = MediaType.APPLICATION_JSON_VALUE
            objectMapper.writeValue(
                response.outputStream,
                ErrorResponse(code = "UNAUTHORIZED", message = "Authentication is required."),
            )
        }

    private fun jsonAccessDeniedHandler(): AccessDeniedHandler =
        AccessDeniedHandler { _, response, _ ->
            response.status = HttpServletResponse.SC_FORBIDDEN
            response.contentType = MediaType.APPLICATION_JSON_VALUE
            objectMapper.writeValue(
                response.outputStream,
                ErrorResponse(code = "FORBIDDEN", message = "Access is denied."),
            )
        }
}
```

Every error payload uses the same `ErrorResponse` data class, which reads `traceId` from SLF4J `MDC` and stamps the response time automatically.

```kotlin
// src/main/kotlin/org/project/portfolio/common/presentation/response/ErrorResponse.kt
data class ErrorResponse(
    val code: String,
    val message: String?,
    val properties: Map<String, Any?> = mapOf(),
    val traceId: String? = MDC.get(LoggingFilter.TRACE_ID),
    val timestamp: Instant = Instant.now(),
)
```

I registered `jsonAuthenticationEntryPoint()` and `jsonAccessDeniedHandler()` in both `oauth2ResourceServer` and `exceptionHandling` because different filters catch different failures. A malformed, tampered, or expired Bearer token fails inside `BearerTokenAuthenticationFilter`, which delegates to the Resource Server's entry point. By contrast, an unauthenticated request to a protected URL with no `Authorization` header reaches `AuthorizationFilter` and fails via `ExceptionTranslationFilter`, which delegates to `exceptionHandling`. Registering the same JSON handlers in both blocks prevents clients from receiving an empty `WWW-Authenticate` response on one path and a JSON body on another. On top of that, an `AccessDeniedException` thrown by `@PreAuthorize` inside a controller method can be intercepted by `@RestControllerAdvice` before it unwinds back to the filter chain, so `GlobalExceptionHandler` maps it to the exact same `403` `ErrorResponse` structure.

```kotlin
// src/main/kotlin/org/project/portfolio/common/presentation/GlobalExceptionHandler.kt (excerpt)
@RestControllerAdvice
class GlobalExceptionHandler {
    @ExceptionHandler(UnauthorizedException::class)
    private fun handleUnauthorizedException(e: UnauthorizedException): ResponseEntity<ErrorResponse> =
        ResponseEntity.status(HttpStatus.UNAUTHORIZED)
            .body(ErrorResponse(code = e.code, message = e.message, properties = e.properties))

    @ExceptionHandler(AccessDeniedException::class)
    private fun handleAccessDeniedException(): ResponseEntity<ErrorResponse> =
        ResponseEntity.status(HttpStatus.FORBIDDEN)
            .body(ErrorResponse(code = "FORBIDDEN", message = "Access is denied."))
}
```

## Checking principal and role behavior

Once Resource Server authenticates a request, the security context holds a `Jwt` principal. Controllers can declare `@AuthenticationPrincipal jwt: Jwt` and read `jwt.subject` directly without touching headers or calling a token parser. Enabling `@EnableMethodSecurity` also lets me express fine-grained rules with `@PreAuthorize`—for example, allowing an article update only if the caller holds `ROLE_ADMIN` or passes `@articleValidator.isEditable(#articleId, authentication.name)`.

```kotlin
// UserController.kt & ArticleController.kt (excerpt)
@GetMapping("/user")
@PreAuthorize("isAuthenticated()")
fun getUserInfo(@AuthenticationPrincipal jwt: Jwt): ResponseEntity<UserResponse> =
    ResponseEntity.ok(UserResponse.from(userQueryService.getUser(email = jwt.subject)))

@PatchMapping("/{articleId}", consumes = ["multipart/form-data"])
@PreAuthorize("isAuthenticated() and (hasRole('ROLE_ADMIN') or @articleValidator.isEditable(#articleId, authentication.name))")
fun updateArticle(
    @AuthenticationPrincipal jwt: Jwt,
    @PathVariable articleId: Long,
    @Valid @ModelAttribute articleUpdateForm: ArticleUpdateForm,
): ResponseEntity<ArticleResponse> =
    ResponseEntity.ok(articleCommandService.updateArticle(articleId, articleUpdateForm))
```

> **Operational caveats:**
> 1. **`LoggingFilter` order and `401` trace IDs:** If `BearerTokenAuthenticationFilter` rejects a malformed token before `LoggingFilter` populates `MDC`, `traceId` comes back `null` in the `401` JSON body. Registering the trace filter earlier via a high-precedence `FilterRegistrationBean` avoids missing trace IDs on auth failures.
> 2. **Forgetting `setAuthorityPrefix("")`:** Leaving the default `SCOPE_` prefix turns `ROLE_ADMIN` into `SCOPE_ROLE_ADMIN`, causing every `hasRole('ROLE_ADMIN')` check to return `403`. Keep integration tests covering `200`/`401`/`403` and cross-token rejection.
{: .prompt-warning }

Before shipping the security chain, run these four checks:

- [ ] Confirm that a protected endpoint returns `401` for an unauthenticated caller and `403` for an authenticated non-owner who isn't an admin.
- [ ] Verify that the primary access decoder rejects a refresh token and that `refreshJwtDecoder` rejects an access token.
- [ ] Inspect the granted authorities for an admin token and confirm `ROLE_ADMIN` appears without a duplicate `SCOPE_` prefix.
- [ ] Compare the JSON `ErrorResponse` body and `traceId` across filter-chain `401` failures and `@PreAuthorize` `403` failures.

{% linkpreview "https://docs.spring.io/spring-security/reference/servlet/oauth2/resource-server/jwt.html" %}

{% linkpreview "https://github.com/cmsong111/Wanted-PreOnBoarding-Backend-Challenge" %}
