---
title: "Fixing @AuthenticationPrincipal 500 errors in Kotlin Spring Boot"
description: "Why unauthenticated requests trigger HTTP 500 with Kotlin non-null @AuthenticationPrincipal parameters, plus how to fix it with a custom ArgumentResolver."
date: 2025-05-08 12:00:00 +0900
tags: [spring-boot, security, kotlin, spring-security]
alt_url: /posts/spring-kotlin-AuthenticationPrincipal/
mermaid: true
---

> In a Kotlin + Spring Boot app using `permitAll()` with JWT authentication, an unauthenticated request hitting a non-null `@AuthenticationPrincipal` parameter returns `500 Internal Server Error` instead of `401` or `403`. This post traces the clash between Spring Security's built-in resolver and Kotlin's null-safety, compares four ways to handle it, and shows how to build a clean custom `HandlerMethodArgumentResolver`.

> Environment: **Spring Boot 3.4 / Spring Security 6.4 / Kotlin 2.x (WebMVC)**
{: .prompt-info }

## The problem

When prototyping a JWT-authenticated API, it's common to leave `SecurityFilterChain` open with `anyRequest().permitAll()` and enforce authentication at the endpoint level via `@PreAuthorize` or controller parameters:

```kotlin
// config/SecurityConfig.kt
@Configuration
@EnableMethodSecurity
class SecurityConfig(
    private val jwtProvider: JwtProvider,
) {
    @Bean
    fun securityFilterChain(http: HttpSecurity): SecurityFilterChain {
        return http
            .csrf { it.disable() }
            .headers { it.disable() }
            .sessionManagement { it.sessionCreationPolicy(SessionCreationPolicy.STATELESS) }
            .authorizeHttpRequests { request ->
                request.anyRequest().permitAll()
            }
            .addFilterBefore(
                JwtTokenFilter(jwtProvider),
                BasicAuthenticationFilter::class.java,
            )
            .build()
    }
}
```

Now call this notification endpoint without an `Authorization` header. You'd expect `401 Unauthorized` or `403 Forbidden`, yet the server returns **HTTP 500** before the controller body even runs:

```kotlin
// controller/NotificationController.kt
@RestController
@RequestMapping("/api/v1/notifications")
class NotificationController(
    private val notificationService: NotificationService,
) {
    @GetMapping
    fun getNotifications(
        @AuthenticationPrincipal authenticatedUser: AuthenticatedUser,
        pageable: Pageable,
    ): ResponseEntity<PagedModel<NotificationResponse>> {
        val page = notificationService.findAllByUserId(authenticatedUser.id, pageable)
        return ResponseEntity.ok(PagedModel(page))
    }
}
```

The stack trace shows the failure happens at Kotlin's parameter null check right on method entry:

```text
java.lang.NullPointerException: Parameter specified as non-null is null:
    method com.example.notification.NotificationController.getNotifications, parameter authenticatedUser
    at com.example.notification.NotificationController.getNotifications(NotificationController.kt)
    at java.base/jdk.internal.reflect.DirectMethodHandleAccessor.invoke(DirectMethodHandleAccessor.java:103)
```

In Java, you'd hit an NPE later inside the method when calling `authenticatedUser.getId()`. Kotlin inserts `Intrinsics.checkNotNullParameter()` bytecode at compile time for every non-null parameter, so the moment Spring invokes the method with `null`, it throws `NullPointerException` and turns an auth failure into a `500`.

## Root cause: Spring Security's resolver silently returns null

The bug happens in the handoff between `SecurityFilterChain` and Spring MVC's `HandlerMethodArgumentResolver` pipeline:

```mermaid
flowchart TD
    REQ["Unauthenticated request (no JWT)"] --> ANON["AnonymousAuthenticationFilter (principal='anonymousUser')"]
    ANON -->|"passes permitAll"| RES["AuthenticationPrincipalArgumentResolver"]
    RES -->|"returns null on type mismatch"| INV["Kotlin checkNotNullParameter()"]
    INV -->|"NullPointerException"| ERR["HTTP 500 response"]
```

1. **Anonymous authentication**: Without a JWT header, `JwtTokenFilter` leaves `SecurityContextHolder` empty. `AnonymousAuthenticationFilter` runs next—even in stateless JWT chains unless you explicitly call `.anonymous { it.disable() }`—and populates an `AnonymousAuthenticationToken` whose `principal` is the String `"anonymousUser"`.
2. **Filter authorization passes**: Because `anyRequest().permitAll()` allows anonymous requests, `AuthorizationFilter` forwards the request straight to `DispatcherServlet`.
3. **Built-in resolver returns `null`**: Spring Security's auto-registered `org.springframework.security.web.method.annotation.AuthenticationPrincipalArgumentResolver` reads `authentication.principal` and checks via `ClassUtils.isAssignable` whether it matches the parameter type (`AuthenticatedUser`). `"anonymousUser"` (`String`) isn't assignable to `AuthenticatedUser`, and because `errorOnInvalidType` defaults to `false`, the resolver silently returns **`null`** instead of throwing. Disabling `AnonymousAuthenticationFilter` doesn't avoid this either: when `authentication` itself is `null`, the resolver returns `null` immediately without ever checking `errorOnInvalidType`.
4. **Kotlin non-null check fails**: `InvocableHandlerMethod` passes that `null` into `getNotifications(...)`. Because Spring MVC resolves arguments through Java reflection, the compiler can't catch the mismatch statically; Kotlin's generated `checkNotNullParameter()` immediately throws `NullPointerException`, producing HTTP `500`.

## Comparing the four ways to fix it

Choosing the right fix comes down to **which layer should own authentication enforcement**:

| Approach | How it works | Status code control | Best fit |
| :--- | :--- | :--- | :--- |
| **1. Explicit auth rules (`authenticated()` / `@PreAuthorize`)** | Blocks unauthenticated requests in the filter chain or AOP before the controller | Consistent `401` via `AuthenticationEntryPoint` | **Production default** (defense in depth) |
| **2. Nullable parameter (`AuthenticatedUser?`)** | Accepts `null` and branches inside the handler | Custom per-endpoint behavior | Public endpoints that work for both guests and signed-in users |
| **3. `@AuthenticationPrincipal(errorOnInvalidType = true)`** | Throws `ClassCastException` on type mismatch | Map to `401` in `@RestControllerAdvice` | Quick distinction for anonymous mismatch (still doesn't catch `principal == null`) |
| **4. Custom `ArgumentResolver` + dedicated annotation** | Throws a domain `UnauthorizedException` during argument binding | Unified `401` via global exception handler | `permitAll()` setups or explicit separation of required vs. optional user parameters |

Note the subtle gap in option 3: `errorOnInvalidType = true` only throws `ClassCastException` when `authentication.principal` is non-null and has the wrong type (such as the `"anonymousUser"` String). If `AnonymousAuthenticationFilter` is disabled or a `MockMvc` test runs without populating `SecurityContextHolder`, `authentication` itself is `null`, so Spring Security skips the type check and returns `null` anyway—bringing back the exact same Kotlin `NullPointerException`. Option 1 avoids that boundary altogether by rejecting unauthenticated calls before `DispatcherServlet` invokes the controller.

> **When not to use a custom `ArgumentResolver`**
>
> If your goal is simply to block unauthenticated access to protected routes, enforce it in `SecurityFilterChain` or with `@PreAuthorize("isAuthenticated()")`. Deferring authentication checks to MVC argument binding leaves a security gap: any protected endpoint whose controller forgets to declare the user parameter becomes publicly accessible. For separating public and protected routes cleanly, use the whitelist pattern I covered in [configuring multiple Spring Security filter chains](/en/posts/spring-security-multi-filter-chain-jwt-session/).
{: .prompt-warning }

## Building and registering a custom ArgumentResolver

If you want argument binding itself to throw a clean `401 Unauthorized` on unauthenticated calls, you can implement `HandlerMethodArgumentResolver`. There is one subtle trap to avoid first.

### Watch out: overriding `@AuthenticationPrincipal` causes ordering conflicts

Spring Security's `WebMvcSecurityConfiguration` registers its built-in `AuthenticationPrincipalArgumentResolver` through `WebMvcConfigurer.addArgumentResolvers()`—the exact same hook your custom config uses. At runtime, `RequestMappingHandlerAdapter` wraps all resolvers in a `HandlerMethodArgumentResolverComposite` and caches the first resolver whose `supportsParameter()` returns `true` for each `MethodParameter`. If your custom resolver also matches `@AuthenticationPrincipal`, bean registration order can place Spring Security's resolver ahead of yours, leaving you with the same silent `null` return value and a `500` error.

The safest fix is to introduce a dedicated annotation like `@CurrentUser` so the two resolvers never compete:

```kotlin
// security/CurrentUser.kt
@Target(AnnotationTarget.VALUE_PARAMETER)
@Retention(AnnotationRetention.RUNTIME)
annotation class CurrentUser
```

```kotlin
// security/CurrentUserArgumentResolver.kt
@Component
class CurrentUserArgumentResolver : HandlerMethodArgumentResolver {
    override fun supportsParameter(parameter: MethodParameter): Boolean {
        return parameter.hasParameterAnnotation(CurrentUser::class.java) &&
            AuthenticatedUser::class.java.isAssignableFrom(parameter.parameterType)
    }

    override fun resolveArgument(
        parameter: MethodParameter,
        mavContainer: ModelAndViewContainer?,
        webRequest: NativeWebRequest,
        binderFactory: WebDataBinderFactory?,
    ): Any? {
        val auth = SecurityContextHolder.getContext().authentication
        val principal = auth?.principal as? AuthenticatedUser

        if (principal == null) {
            if (parameter.isOptional || isKotlinNullable(parameter)) {
                return null
            }
            throw UnauthorizedException("Authentication is required.")
        }
        return principal
    }

    private fun isKotlinNullable(parameter: MethodParameter): Boolean {
        val kParam = parameter.method?.kotlinFunction?.valueParameters
            ?.getOrNull(parameter.parameterIndex)
        return kParam?.type?.isMarkedNullable == true
    }
}
```

This resolver handles both required and optional authentication cleanly:
- Declaring `@CurrentUser user: AuthenticatedUser` (non-null) immediately throws `UnauthorizedException` whenever authentication is missing or anonymous.
- Declaring `@CurrentUser user: AuthenticatedUser?` (nullable) returns `null` without throwing, so public endpoints can reuse the exact same annotation.

Under the hood, `isKotlinNullable` uses `kotlin-reflect` (included by default in Spring Boot's Kotlin setup) to inspect the Kotlin `KParameter`'s `type.isMarkedNullable` flag. Checking `parameter.isOptional` alongside it keeps Java's `Optional` or Spring's `@Nullable` metadata working too, and if `kotlinFunction` ever returns `null` (for example on a Java-authored controller), the expression safely evaluates to `false` and treats the parameter as required.

### Registering with `WebMvcConfigurer` and mapping to `401`

Annotating the resolver with `@Component` alone doesn't plug it into Spring MVC—you must register it in `WebMvcConfigurer.addArgumentResolvers()`:

```kotlin
// config/WebMvcConfig.kt
@Configuration
class WebMvcConfig(
    private val currentUserArgumentResolver: CurrentUserArgumentResolver,
) : WebMvcConfigurer {
    override fun addArgumentResolvers(resolvers: MutableList<HandlerMethodArgumentResolver>) {
        resolvers.add(currentUserArgumentResolver)
    }
}
```

Next, map `UnauthorizedException` to a `401 Unauthorized` `ProblemDetail` response in your global exception handler and switch the controller parameter to `@CurrentUser`. Using Spring Framework 6's `ProblemDetail` (RFC 9457 `application/problem+json`) keeps argument-resolver auth failures in the same JSON error shape as filter-level `AuthenticationEntryPoint` responses, so API clients don't need two separate error parsers:

```kotlin
// exception/GlobalExceptionHandler.kt
class UnauthorizedException(message: String) : RuntimeException(message)

@RestControllerAdvice
class GlobalExceptionHandler {
    @ExceptionHandler(UnauthorizedException::class)
    fun handleUnauthorized(ex: UnauthorizedException): ResponseEntity<ProblemDetail> {
        val detail = ProblemDetail.forStatusAndDetail(HttpStatus.UNAUTHORIZED, ex.message ?: "Unauthorized")
        return ResponseEntity.status(HttpStatus.UNAUTHORIZED).body(detail)
    }
}
```

```kotlin
// controller/NotificationController.kt
@GetMapping
fun getNotifications(
    @CurrentUser authenticatedUser: AuthenticatedUser,
    pageable: Pageable,
): ResponseEntity<PagedModel<NotificationResponse>> {
    val page = notificationService.findAllByUserId(authenticatedUser.id, pageable)
    return ResponseEntity.ok(PagedModel(page))
}
```

## Verification

Call the endpoint without a token using `curl` and confirm it returns a `401 Unauthorized` `ProblemDetail` payload instead of `500`:

```bash
curl -i http://localhost:8080/api/v1/notifications
```

```http
HTTP/1.1 401 Unauthorized
Content-Type: application/problem+json

{
  "type": "about:blank",
  "title": "Unauthorized",
  "status": 401,
  "detail": "Authentication is required.",
  "instance": "/api/v1/notifications"
}
```

Lock the behavior in with a `MockMvc` regression test covering unauthenticated requests (for details on wiring Spring Security test contexts, see my [Spring Security MockMvc testing guide](/en/posts/spring-security-mockmvc-complete-guide/)). If you also expose mixed guest/signed-in endpoints with `@CurrentUser user: AuthenticatedUser?`, add a companion test verifying that an unauthenticated request still succeeds with `200 OK` and a `null` principal so future resolver changes don't accidentally break guest access:

```kotlin
// controller/NotificationControllerTest.kt
@Test
fun `returns 401 instead of 500 when calling notifications API without a token`() {
    mockMvc.get("/api/v1/notifications")
        .andExpect {
            status { isUnauthorized() }
            jsonPath("$.detail") { value("Authentication is required.") }
        }
}
```

## Production caveats and checklist

Kotlin's compile-time null-safety catches real bugs, but at the boundary with Java framework resolvers that return `null`, it can mask an authentication failure as a `500` server error. Keep these four checks in mind before shipping:

- [ ] **Default to deny in production**: Avoid `anyRequest().permitAll()` in production `SecurityFilterChain` configs—whitelist public paths explicitly and default to `anyRequest().authenticated()`.
- [ ] **Avoid resolver ordering collisions**: Use a dedicated annotation like `@CurrentUser` instead of trying to intercept Spring Security's `@AuthenticationPrincipal`.
- [ ] **Respect Kotlin nullability**: Check `isMarkedNullable` inside your resolver so `AuthenticatedUser?` continues working on mixed guest/authenticated endpoints.
- [ ] **Keep a `401` regression test**: Add at least one unauthenticated `MockMvc` test per protected controller to ensure missing tokens return `401`, never `500`.

{% linkpreview "https://docs.spring.io/spring-security/reference/servlet/integrations/mvc.html" %}

{% linkpreview "https://docs.spring.io/spring-security/reference/servlet/architecture.html" %}
