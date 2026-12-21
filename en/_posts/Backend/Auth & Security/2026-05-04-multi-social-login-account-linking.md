---
title: "Modeling 1:N social account linking and separate admin OAuth2"
description: "Model 1:N social accounts with JPA, prevent account takeover via one-time link tickets, and isolate stateless API OAuth2 from session-based admin login."
date: 2026-05-04 12:00:00 +0900
tags: [spring-boot, kotlin, oauth2, jpa]
alt_url: /posts/multi-social-login-account-linking/
mermaid: true
image:
  path: /assets/images/2026-05-04/user-profile-multi-social-chips.png
  alt: User profile screen showing linked Kakao and Google social accounts with Naver available to link
---

> Storing `oauth_provider` and `oauth_id` directly on the `User` table works until you need a second social provider. This post walks through splitting `User` and `SocialAccount` into a 1:N model, enforcing safe account linking with one-time tickets, and separating stateless SPA OAuth2 from session-based admin login in Spring Security.

---

## Requirements: linking and unlinking multiple providers safely

Early in a project, it's tempting to add `oauth_provider` and `oauth_id` columns straight onto the `users` table for a single provider like Kakao or Google. The shortcut breaks down as soon as you support multiple Identity Providers (IdPs). Adding `kakao_id`, `google_id`, and `naver_id` columns forces a schema migration every time a new provider arrives and scatters authentication logic across the `User` entity.

In production, multi-provider social login needs four firm rules:

1. **1:N account linking**: One user can link Kakao, Google, and Naver to the same account and sign in with any of them.
2. **No cross-user collision**: A social identity already linked to User A can't be linked to User B.
3. **Protect the last login method**: If a social-only user has no local password, block them from unlinking their final social provider so they don't lock themselves out permanently.
4. **No silent email-based merging**: Never auto-link a social login to an existing account just because the email addresses match. Without verifying ownership of both sides, an attacker using an unverified IdP email can take over an existing user's account.

---

## Domain model: separating `User` and `SocialAccount` (1:N)

To enforce those rules cleanly, I split `SocialAccount` into its own entity under the `User` aggregate root.

```mermaid
erDiagram
    users ||--o{ social_accounts : "1 : N"
    users {
        uuid id PK
        varchar email UK "Nullable"
        varchar password "Nullable (social-only)"
        varchar nickname
        timestamp created_at
    }
    social_accounts {
        uuid id PK
        uuid user_id FK
        varchar provider "KAKAO, GOOGLE, NAVER"
        varchar provider_id "Provider-scoped unique ID"
        varchar provider_email
        timestamp created_at
    }
```

### Composite unique constraints

Application-level checks alone aren't enough under concurrent requests, so `social_accounts` enforces two composite unique constraints at the database level:

- `uk_social_account_provider_id (provider, provider_id)`: One external social identity can belong to at most one user in the system.
- `uk_social_account_user_provider (user_id, provider)`: One user can't link two accounts from the same provider (for example, two separate Google accounts).

```kotlin
// src/main/kotlin/com/example/server/user/domain/SocialAccount.kt
package com.example.server.user.domain

import com.example.server.common.BaseEntity
import jakarta.persistence.Column
import jakarta.persistence.Entity
import jakarta.persistence.EnumType
import jakarta.persistence.Enumerated
import jakarta.persistence.FetchType
import jakarta.persistence.GeneratedValue
import jakarta.persistence.Id
import jakarta.persistence.JoinColumn
import jakarta.persistence.ManyToOne
import jakarta.persistence.Table
import jakarta.persistence.UniqueConstraint
import java.util.UUID
import org.hibernate.annotations.UuidGenerator

@Entity
@Table(
    name = "social_accounts",
    uniqueConstraints = [
        UniqueConstraint(name = "uk_social_account_provider_id", columnNames = ["provider", "provider_id"]),
        UniqueConstraint(name = "uk_social_account_user_provider", columnNames = ["user_id", "provider"]),
    ]
)
class SocialAccount(
    @Id
    @GeneratedValue
    @UuidGenerator(style = UuidGenerator.Style.VERSION_7)
    @Column(columnDefinition = "UUID", updatable = false)
    var id: UUID? = null,

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "user_id", nullable = false)
    val user: User,

    @Enumerated(EnumType.STRING)
    @Column(nullable = false)
    val provider: Provider,

    @Column(name = "provider_id", nullable = false)
    val providerId: String,

    @Column(nullable = true)
    var providerEmail: String? = null,
) : BaseEntity()
```

### Encapsulating link and unlink invariants on `User`

Linking, unlinking, and protecting the last login method all live directly on `User` rather than leaking into service classes:

```kotlin
// src/main/kotlin/com/example/server/user/domain/User.kt
package com.example.server.user.domain

import com.example.server.common.BaseEntity
import com.example.server.common.BusinessException
import jakarta.persistence.CascadeType
import jakarta.persistence.Column
import jakarta.persistence.Entity
import jakarta.persistence.GeneratedValue
import jakarta.persistence.Id
import jakarta.persistence.OneToMany
import jakarta.persistence.Table
import java.time.Instant
import java.util.UUID
import org.hibernate.annotations.UuidGenerator

@Entity
@Table(name = "users")
class User(
    @Id
    @GeneratedValue
    @UuidGenerator(style = UuidGenerator.Style.VERSION_7)
    @Column(columnDefinition = "UUID", updatable = false)
    var id: UUID? = null,

    @Column(unique = true, nullable = true)
    var email: String? = null,

    @Column(nullable = true)
    var password: String? = null,

    @Column(nullable = false)
    var nickname: String,

    @OneToMany(mappedBy = "user", cascade = [CascadeType.ALL], orphanRemoval = true)
    val socialAccounts: MutableSet<SocialAccount> = mutableSetOf(),
) : BaseEntity() {

    fun linkSocialAccount(provider: Provider, providerId: String, providerEmail: String?): SocialAccount {
        if (socialAccounts.any { it.provider == provider }) {
            throw BusinessException(SocialErrorCode.PROVIDER_ALREADY_LINKED)
        }
        val account = SocialAccount(
            user = this,
            provider = provider,
            providerId = providerId,
            providerEmail = providerEmail,
        )
        socialAccounts.add(account)
        return account
    }

    fun unlinkSocialAccount(provider: Provider) {
        val account = socialAccounts.find { it.provider == provider }
            ?: throw BusinessException(SocialErrorCode.SOCIAL_ACCOUNT_NOT_FOUND)

        // Block unlinking the sole login method for social-only users without a password
        if (password == null && socialAccounts.size == 1) {
            throw BusinessException(SocialErrorCode.LAST_LOGIN_METHOD)
        }
        socialAccounts.remove(account)
    }

    override fun onDelete(at: Instant) {
        socialAccounts.clear()
        email = email?.let { deletedEmail(it, at) }
    }
}
```

---

## Explicit account-linking workflow with one-time tickets

Social OAuth2 flows fall into two distinct modes: **Sign In** (unauthenticated) and **Link** (an already-authenticated user connecting an extra provider). Before writing any callback handler, decide whether to merge accounts automatically by email or require an explicit linking token.

| Criteria | Auto-merge by email | Explicit one-time `link_ticket` (chosen) |
| :--- | :--- | :--- |
| **Account takeover risk** | High (unverified IdP emails can hijack existing accounts) | Low (only an authenticated user can mint a short-lived ticket) |
| **Providers without verified email** | Fails when email is optional, hidden, or a private relay | Works regardless of email because it binds `userId` to `(provider, provider_id)` |
| **User flow** | Single sign-in click with no extra step | Explicit "Link" click from profile settings plus one IdP consent |
| **State complexity** | Low (lookup by email in callback) | Moderate (60-second Redis ticket + signed cookie state attribute) |
| **Best fit** | Internal apps backed by one trusted IdP with enforced email verification | Consumer apps supporting multiple external IdPs (Kakao, Google, Naver) |

```mermaid
flowchart TD
    Start["Authenticated link request (POST /social-accounts/{provider}/link)"] --> Ticket["Mint 1-time link_ticket (Redis, 60s)"]
    Ticket --> IdP["IdP login and consent (state cookie + link_ticket)"]
    IdP --> Callback["Callback code exchange and profile fetch"]
    Callback --> Link["Consume link_ticket and run User.linkSocialAccount()"]
    Link --> Done["302 Redirect (?linked={provider}) and refresh UI"]
```

When an authenticated user starts linking a provider, the backend mints a 60-second, single-use `link_ticket` mapped to their `userId` in Redis. `LinkTicketAuthorizationRequestResolver` wraps Spring Security's `DefaultOAuth2AuthorizationRequestResolver`, reads the `link_ticket` query parameter on the authorization request, and stores it inside the `OAuth2AuthorizationRequest` attributes before serialization. Because those attributes are persisted inside the HMAC-signed state cookie, the client can't forge or swap the target `userId` while bouncing through the IdP. When the IdP redirects back, `ApiSocialLoginHandler` reads the removed authorization request, consumes the ticket once from Redis, recovers the verified `userId`, and links the social profile—with zero server-side `HttpSession` state.

### When not to build this yourself

If your product only supports a single OAuth2 provider, or if you already delegate authentication to a managed identity broker like Keycloak, Auth0, or Amazon Cognito that handles federated account linking out of the box, building custom `link_ticket` storage and a cookie-based `OAuth2AuthorizationRequestRepository` adds unnecessary moving parts. This architecture pays off when your Spring Boot backend talks directly to multiple social IdPs while serving both a stateless SPA and a stateful admin console from one codebase.

---

## Isolating user API OAuth2 from admin web OAuth2

In a single Spring Boot application serving both a public SPA and an internal back-office, user login and admin login have opposite security requirements:

| Aspect | Public API (SPA) | Admin Console (Thymeleaf) |
| :--- | :--- | :--- |
| **Session policy** | `STATELESS` (JWT access/refresh tokens) | `IF_REQUIRED` (Redis-backed `HttpSession`) |
| **CSRF & fixation** | CSRF disabled on stateless token endpoints | CSRF enabled + `changeSessionId()` fixation protection |
| **Auto sign-up** | Allowed (`allowSignUp = true`) | Blocked (`allowSignUp = false`; pre-linked admins only) |
| **OAuth2 state store** | Signed `HttpOnly` cookie (`SameSite=Lax`) | Default `HttpSession` repository |

### Splitting `SecurityFilterChain` beans

As I covered in [my guide on multiple Spring Security filter chains](/en/posts/spring-security-multi-filter-chain-jwt-session/), separating these entry points into ordered `SecurityFilterChain` beans keeps stateless and stateful rules from leaking into each other.

```kotlin
// src/main/kotlin/com/example/server/security/api/ApiSecurityConfig.kt
@Configuration
class ApiSecurityConfig(
    private val apiSecurityHandlers: ApiSecurityHandlers,
    @Value("\${app.frontend.url}") private val frontendUrl: String,
) {
    @Bean
    @Order(1)
    fun apiSocialLoginFilterChain(
        http: HttpSecurity,
        clientRegistrationRepository: ClientRegistrationRepository,
        authorizationRequestRepository: CookieOAuth2AuthorizationRequestRepository,
        socialOAuth2UserService: SocialOAuth2UserService,
        apiSocialLoginHandler: ApiSocialLoginHandler,
    ): SecurityFilterChain {
        http
            .securityMatcher(
                OrRequestMatcher(
                    PathPatternRequestMatcher.withDefaults().matcher(HttpMethod.GET, "/api/v1/auth/social/{provider}"),
                    PathPatternRequestMatcher.withDefaults().matcher(HttpMethod.GET, "/api/v1/auth/social/{provider}/callback"),
                )
            )
            .csrf { it.disable() }
            .sessionManagement { it.sessionCreationPolicy(SessionCreationPolicy.STATELESS) }
            .securityContext { it.securityContextRepository(NullSecurityContextRepository()) }
            .oauth2Login { oauth2 ->
                oauth2.authorizationEndpoint {
                    it.baseUri("/api/v1/auth/social")
                    it.authorizationRequestRepository(authorizationRequestRepository)
                    it.authorizationRequestResolver(
                        ApiSocialLoginHandler.LinkTicketAuthorizationRequestResolver(
                            clientRegistrationRepository,
                            "/api/v1/auth/social",
                        )
                    )
                }
                oauth2.redirectionEndpoint { it.baseUri("/api/v1/auth/social/*/callback") }
                oauth2.userInfoEndpoint { it.userService(socialOAuth2UserService) }
                oauth2.successHandler(apiSocialLoginHandler)
                oauth2.failureHandler(apiSocialLoginHandler)
            }
        return http.build()
    }
}
```

```kotlin
// src/main/kotlin/com/example/server/security/admin/AdminWebSecurityConfig.kt
@Configuration
class AdminWebSecurityConfig {
    @Bean
    @Order(3)
    fun adminWebFilterChain(
        http: HttpSecurity,
        clientRegistrationRepository: ClientRegistrationRepository,
        socialOAuth2UserService: SocialOAuth2UserService,
        adminSocialLoginHandler: AdminSocialLoginHandler,
    ): SecurityFilterChain {
        http
            .securityMatcher("/admin/**")
            .authorizeHttpRequests {
                it.requestMatchers("/admin/login", "/admin/403").permitAll()
                it.anyRequest().hasRole(UserRole.ADMIN.name)
            }
            .formLogin {
                it.loginPage("/admin/login")
                it.defaultSuccessUrl("/admin/dashboard")
            }
            .oauth2Login { oauth2 ->
                oauth2.loginPage("/admin/login")
                oauth2.authorizationEndpoint {
                    it.baseUri("/admin/oauth2/authorization")
                    it.authorizationRequestResolver(
                        AdminSocialLoginHandler.AdminAuthorizationRequestResolver(
                            clientRegistrationRepository,
                            "/admin/oauth2/authorization",
                            "/admin/login/oauth2/code",
                        )
                    )
                }
                oauth2.redirectionEndpoint { it.baseUri("/admin/login/oauth2/code/*") }
                oauth2.userInfoEndpoint { it.userService(socialOAuth2UserService) }
                oauth2.successHandler(adminSocialLoginHandler)
                oauth2.failureHandler(adminSocialLoginHandler)
            }
            .sessionManagement {
                it.sessionCreationPolicy(SessionCreationPolicy.IF_REQUIRED)
                it.sessionFixation { fixation -> fixation.changeSessionId() }
            }
        return http.build()
    }
}
```

### Cookie-based OAuth2 state and one-time code exchange

Because the API chain uses `SessionCreationPolicy.STATELESS` and `NullSecurityContextRepository`, Spring Security's default `HttpSessionOAuth2AuthorizationRequestRepository` won't work—there is no session to hold the `state` parameter across the IdP redirect. Instead, `CookieOAuth2AuthorizationRequestRepository` serializes the authorization request (`state`, `code_verifier`, and optional `link_ticket`) into a short-lived, HMAC-signed `HttpOnly` cookie with `SameSite=Lax`. Signing the cookie prevents tampering, `HttpOnly` keeps it out of JavaScript, and `SameSite=Lax` allows the top-level GET callback from Kakao or Google while still blocking cross-site login CSRF.

On callback success, `ApiSocialLoginHandler` never puts JWTs in the redirect query string—tokens in URLs leak through browser history, proxy access logs, and `Referer` headers. Instead, it redirects to the SPA callback route with a short-lived single-use code (`code`), which the frontend immediately exchanges via `POST /api/v1/auth/social/token` for the actual access and refresh token pair.

On the admin side, `AdminSocialLoginHandler` enforces the opposite contract. It passes `allowSignUp = false` so an unlinked external social account can never create an admin user. Notice also the `catch (BusinessException)` block: it explicitly saves an empty `SecurityContext` back to `HttpSessionSecurityContextRepository` before redirecting to `/admin/login?error=...`. Without that cleanup, Spring Security's default `OAuth2LoginAuthenticationFilter` leaves the temporary `OAuth2AuthenticationToken` in the session even though domain authorization failed.

```kotlin
// src/main/kotlin/com/example/server/auth/social/ApiSocialLoginHandler.kt
@Component
class ApiSocialLoginHandler(
    private val socialAccountService: SocialAccountService,
    private val oneTimeCodeStore: OneTimeCodeStore,
    @Value("\${app.frontend.url}") private val frontendUrl: String,
    @Value("\${app.frontend.callback-path}") private val callbackPath: String,
) : AuthenticationSuccessHandler {

    override fun onAuthenticationSuccess(
        request: HttpServletRequest,
        response: HttpServletResponse,
        authentication: Authentication,
    ) {
        val principal = authentication.principal as SocialPrincipal
        val authorizationRequest = request.getAttribute(
            CookieOAuth2AuthorizationRequestRepository.REMOVED_REQUEST_ATTRIBUTE
        ) as? OAuth2AuthorizationRequest
        val linkTicket = authorizationRequest?.getAttribute<String>(LINK_TICKET_PARAMETER)

        val params = try {
            if (linkTicket != null) {
                val userId = oneTimeCodeStore.consume(OneTimeCodeStore.Purpose.SOCIAL_LINK, linkTicket)
                    ?: throw BusinessException(SocialErrorCode.INVALID_LINK_TICKET)
                socialAccountService.link(userId, principal)
                mapOf("linked" to principal.provider.registrationId)
            } else {
                val user = socialAccountService.login(principal, allowSignUp = true)
                mapOf("code" to oneTimeCodeStore.issue(OneTimeCodeStore.Purpose.SOCIAL_LOGIN, user.id!!))
            }
        } catch (e: BusinessException) {
            mapOf("error" to (e.errorCode as Enum<*>).name)
        }

        val builder = UriComponentsBuilder.fromUriString("$frontendUrl$callbackPath")
        params.forEach { (key, value) -> builder.queryParam(key, value) }
        DefaultRedirectStrategy().sendRedirect(request, response, builder.encode().build().toUriString())
    }

    companion object {
        const val LINK_TICKET_PARAMETER = "link_ticket"
    }
}
```

```kotlin
// src/main/kotlin/com/example/server/auth/social/AdminSocialLoginHandler.kt
@Component
class AdminSocialLoginHandler(
    private val socialAccountService: SocialAccountService,
    private val userRepository: UserRepository,
) : AuthenticationSuccessHandler {
    private val securityContextRepository: SecurityContextRepository = HttpSessionSecurityContextRepository()

    override fun onAuthenticationSuccess(
        request: HttpServletRequest,
        response: HttpServletResponse,
        authentication: Authentication,
    ) {
        val principal = authentication.principal as SocialPrincipal

        try {
            // Admins must already exist and be pre-linked; reject unknown social accounts
            val user = socialAccountService.login(principal, allowSignUp = false)
            val authUser = AuthUser.from(user).also { it.eraseCredentials() }

            val context = SecurityContextHolder.createEmptyContext()
            context.authentication = UsernamePasswordAuthenticationToken.authenticated(authUser, null, authUser.authorities)
            SecurityContextHolder.setContext(context)
            securityContextRepository.saveContext(context, request, response)

            DefaultRedirectStrategy().sendRedirect(request, response, "/admin/dashboard")
        } catch (e: BusinessException) {
            val context = SecurityContextHolder.createEmptyContext()
            SecurityContextHolder.setContext(context)
            securityContextRepository.saveContext(context, request, response)
            DefaultRedirectStrategy().sendRedirect(request, response, "/admin/login?error=${(e.errorCode as Enum<*>).name}")
        }
    }
}
```

---

## Soft-delete pitfalls with unique constraints

Soft-deleting a user creates a classic trap when unique constraints exist on `social_accounts` and `users.email` (see [my earlier note on JPA soft deletes and unique index conflicts](/en/posts/jpa-soft-delete-unique-index-conflict-trash-bin/)).

> If you leave a withdrawn user's `SocialAccount` rows in the database, that person won't be able to sign up again with the same Kakao or Google account—PostgreSQL will reject the insert on `uk_social_account_provider_id`.
{: .prompt-warning }

In `User.onDelete(at)` above, I handle both columns explicitly:

1. **Hard-delete `SocialAccount` rows**: Calling `socialAccounts.clear()` with `orphanRemoval = true` removes the linked provider rows immediately, freeing `(provider, provider_id)` for future re-registration.
2. **Mangle the soft-deleted email**: Appending a timestamp suffix (`email@deleted_yyyyMMdd-HHmmss`) frees the `users.email` unique constraint while preserving the soft-deleted audit record.

---

## Verification

### Linked providers on the profile screen

On the user profile page, Kakao and Google show up as linked badges while Naver remains available to connect:

![User profile screen showing linked Kakao and Google social accounts with Naver available to link](/assets/images/2026-05-04/user-profile-multi-social-chips.png)
_Figure 1. Profile UI reflecting 1:N linked social accounts (Kakao and Google linked, Naver unlinked)._

### One-time code exchange for JWTs

After the OAuth2 redirect completes, the frontend exchanges the single-use `slc_...` code at `POST /api/v1/auth/social/token` to receive the access and refresh tokens:

![Terminal output showing one-time social authorization code exchanged for JWT tokens](/assets/images/2026-05-04/social-code-exchange-token-response.png)
_Figure 2. Exchanging a single-use social login code for an access/refresh token pair._

### User vs. admin OAuth2 flow comparison

The diagram below summarizes how the stateless SPA flow and the session-backed admin flow stay isolated inside the same Spring Boot service:

![Architecture diagram comparing stateless user API OAuth2 flow and session-based admin OAuth2 flow](/assets/images/2026-05-04/admin-vs-user-oauth-flow-diagram.png)
_Figure 3. Side-by-side comparison of stateless SPA OAuth2 and session-based admin OAuth2 entry points._

---

## Summary checklist

- [ ] **Model social accounts as 1:N**: Separate `SocialAccount` from `User` and enforce composite unique constraints on `(provider, provider_id)` and `(user_id, provider)` at the database level.
- [ ] **Require explicit linking**: Use a short-lived one-time `link_ticket` instead of merging accounts by email address, and block unlinking the last login method when `password == null`.
- [ ] **Isolate filter chains**: Keep stateless JWT OAuth2 (signed cookie state + one-time code exchange + `allowSignUp = true`) completely separate from session-backed admin OAuth2 (`allowSignUp = false` + CSRF + session fixation protection).
- [ ] **Clear social rows on soft delete**: Hard-delete `SocialAccount` children via `orphanRemoval = true` and mangle `users.email` on withdrawal so returning users don't hit unique-key errors.

### References

{% linkpreview "https://docs.spring.io/spring-security/reference/servlet/oauth2/login/core.html" %}

{% linkpreview "https://docs.spring.io/spring-security/reference/servlet/oauth2/login/advanced.html" %}
