---
title: "Designing account and token endpoints in Spring Boot"
description: "Build Kotlin registration and account endpoints with Hibernate soft deletes, Jakarta Validation, and Redis-backed refresh token rotation."
date: 2024-08-02 12:00:00 +0000
tags: [spring-boot, kotlin, jwt, backend]
alt_url: /posts/Wanted-be-challenge-8-auth/
image:
  path: /assets/images/2024-08-01/wanted-challenge-banner.jpg
  alt: "Wanted Backend Challenge banner for account and authentication APIs"
---

> The account API had to preserve old posts and comments after an account closed while allowing the same email to register again. I paired Hibernate soft deletes with separate query and command services, and used Redis-backed refresh token rotation for sessions.

> The examples use **Kotlin 1.9, Spring Boot 3.5, Java 21, Hibernate 6, and Spring Data Redis**.
{: .prompt-info }

## Keeping account history after deletion

Hard-deleting a `User` row in a bulletin board either breaks foreign keys from existing posts and comments or forces cascading deletes that wipe out historical discussions. To keep those references intact, `User` inherits `BaseTimeEntity` for JPA-audited `createdAt` and `updatedAt` timestamps and uses Hibernate 6.4's `@SoftDelete(columnName = "is_deleted")`. When `userRepository.delete(user)` runs, Hibernate issues an `UPDATE` that marks `is_deleted = true` instead of a `DELETE`, and automatically appends `is_deleted = false` to standard entity queries.

```kotlin
// src/main/kotlin/org/project/portfolio/user/domain/User.kt
@Entity
@Table(name = "users")
@SoftDelete(columnName = "is_deleted")
class User(
    @Id @GeneratedValue(strategy = GenerationType.IDENTITY)
    val id: Long = 0L,
    @Column(unique = true)
    var email: String,
    var name: String,
    var phone: String,
    var profileImage: String? = null,
    var password: String,
    @ElementCollection(fetch = FetchType.LAZY)
    @Enumerated(EnumType.STRING)
    var roles: MutableSet<UserRole> = mutableSetOf(UserRole.USER),
) : BaseTimeEntity() {
    companion object {
        fun create(email: String, name: String, phone: String, password: String): User {
            return User(
                email = email,
                name = name,
                phone = phone,
                password = password,
                profileImage = "https://i.pravatar.cc/300?img=${(1..70).random()}",
            )
        }
    }

    fun addRole(role: UserRole) {
        roles.add(role)
    }

    fun changePassword(encodedPassword: String) {
        this.password = encodedPassword
    }
}
```

I mapped `roles` with `@ElementCollection(fetch = FetchType.LAZY)` rather than `FetchType.EAGER`. Eager loading fires an extra `user_roles` query on every user lookup—even when rendering a public profile or author summary that never inspects roles. Keeping `roles` lazy restricts that extra read to login, token refresh, and private account details. Because `spring.jpa.open-in-view` is `false` across the project, every service converts the `User` entity into a response DTO inside the active transaction so JSON serialization never touches a detached `roles` proxy or throws `LazyInitializationException`.

## Validating Kotlin request properties

When you annotate a Kotlin `data class` primary-constructor property with Jakarta Validation annotations, omitting the `@field:` use-site target creates a subtle bug. In Kotlin 1.9, the compiler resolves ambiguous targets in `param -> property -> field` order. Because Jakarta constraints are valid on parameters as well as fields, the annotation lands on the constructor parameter instead of the backing field, and Hibernate Validator skips it when validating an already-deserialized request DTO. Adding `@field:` forces the constraint onto the backing field where Bean Validation inspects it.

```kotlin
// src/main/kotlin/org/project/portfolio/auth/presentation/request/RegisterForm.kt
@Schema(description = "Registration form")
data class RegisterForm(
    @field:Schema(description = "Email", example = "test12345@test.com")
    @field:Size(max = 254, message = "Email must be at most 254 characters.")
    @field:Pattern(
        regexp = "^[A-Za-z0-9._%+-]{1,64}@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$",
        message = "Enter a valid email address.",
    )
    val email: String,
    @field:Pattern(
        regexp = "^01(?:0|1|[6-9])-(?:\\d{3}|\\d{4})-\\d{4}\$",
        message = "Enter a valid phone number.",
    )
    @field:Schema(description = "Phone number", example = "010-1234-5678")
    @field:NotNull(message = "Enter your phone number.")
    val phone: String,
    @field:Schema(description = "Name", example = "JaneDoe")
    @field:NotBlank(message = "Enter your name.")
    @field:Pattern(
        regexp = "^[\uAC00-\uD7A3a-zA-Z]{2,10}\$",
        message = "Use Korean or English letters in the name.",
    )
    val name: String,
    @field:Schema(description = "Password", example = "Password1234~!")
    @field:NotBlank(message = "Enter your password.")
    @field:Size(min = 8, max = 72, message = "Password must be 8 to 72 characters.")
    @field:Pattern(
        regexp = "^(?=.*[a-z])(?=.*[A-Z])(?=.*\\d)(?=.*[^\\da-zA-Z]).{5,}\$",
        message = "Use at least five characters with uppercase and lowercase letters, a number, and a symbol.",
    )
    val password: String,
)
```

Each constraint maps to a concrete domain or protocol limit: the 254-character email ceiling follows RFC 5321, the phone pattern validates Korean mobile numbers, and the name rule restricts input to 2–10 Korean or English letters. `PasswordChangeRequest` reuses the exact same `@field:` password policy for the new password alongside a non-blank check on the current password.

```kotlin
// src/main/kotlin/org/project/portfolio/user/presentation/request/PasswordChangeRequest.kt
@Schema(description = "Password change request")
data class PasswordChangeRequest(
    @field:Schema(description = "Current password", example = "Password1234~!")
    @field:NotBlank(message = "Enter your current password.")
    val currentPassword: String,
    @field:Schema(description = "New password", example = "NewPassword1234~!")
    @field:NotBlank(message = "Enter your new password.")
    @field:Size(min = 8, max = 72, message = "Password must be 8 to 72 characters.")
    @field:Pattern(
        regexp = "^(?=.*[a-z])(?=.*[A-Z])(?=.*\\d)(?=.*[^\\da-zA-Z]).{5,}\$",
        message = "Use at least five characters with uppercase and lowercase letters, a number, and a symbol.",
    )
    val newPassword: String,
)
```

The 72-character password maximum reflects `BCryptPasswordEncoder`'s 72-byte input ceiling. Keep one edge case in mind: `@Size` counts UTF-16 code units (characters), not UTF-8 bytes. If your API permits multibyte characters in passwords, add an explicit UTF-8 byte-length check before calling BCrypt so passwords aren't truncated or rejected unexpectedly. Notice also that while the regex allows five or more characters, `@Size(min = 8, max = 72)` enforces the effective 8-character minimum.

## Refresh token rotation and endpoint behavior

`AuthController` and `AuthService` handle registration, email availability checks, login, token refresh, and logout with explicit HTTP status codes for each branch.

| Operation | Endpoint | Success | Expected failure |
| :--- | :--- | :--- | :--- |
| Register | `POST /api/v1/auth/register` | `201 Created` with `UserSummaryResponse` | `409 Conflict` |
| Check email | `POST /api/v1/auth/register/email` | `200 OK` with `EmailCheckResponse` | `409 Conflict` |
| Log in | `POST /api/v1/auth/login` | `200 OK` with `TokenResponse` | `400 Bad Request` |
| Rotate refresh token | `POST /api/v1/auth/refresh` | `200 OK` with `TokenResponse` | `401 Unauthorized` |
| Log out | `POST /api/v1/auth/logout` | `204 No Content` | `401 Unauthorized` |

Registration responds with `201 Created` and a `Location: /api/v1/users/{id}` header. Login intentionally returns the same error message whether the email doesn't exist or the password fails to match, preventing account enumeration on the login path. By contrast, `POST /api/v1/auth/register/email` exists specifically to check availability during sign-up, so in production it needs its own rate limiting or bot protection.

For session renewal, I implemented **Refresh Token Rotation (RTR)** backed by Redis. On login, `AuthService` generates a random UUID, stores it in Redis with a seven-day TTL, and embeds it in the refresh JWT. (The Kotlin model names the property `jit`, which maps to the standard JWT `jti` claim.) When a client calls `POST /api/v1/auth/refresh` with the `Refresh-Token` header, the service decodes the token, verifies that the `jit` exists in Redis, deletes the old key, and saves a fresh UUID before issuing a new token pair. Logout deletes the `jit` immediately without issuing a replacement.

```kotlin
// src/main/kotlin/org/project/portfolio/auth/application/AuthService.kt
@Service
class AuthService(
    private val userRepository: UserRepository,
    private val refreshTokenRepository: RefreshTokenRedisRepository,
    private val jwtProvider: JwtProvider,
    private val passwordEncoder: PasswordEncoder,
) {
    @Transactional
    fun login(email: String, password: String): TokenResponse {
        val user: User = userRepository.findByEmail(email)
            ?: throw BadRequestException(message = "The email or password is incorrect.")
        if (!passwordEncoder.matches(password, user.password)) {
            throw BadRequestException(message = "The email or password is incorrect.")
        }

        val refreshToken: String = UUID.randomUUID().toString()
        refreshTokenRepository.save(RefreshToken(jit = refreshToken, email = user.email))

        return TokenResponse(
            accessToken = jwtProvider.createAccessToken(email = user.email, roles = user.roles),
            refreshToken = jwtProvider.createRefreshToken(email = user.email, jit = refreshToken),
        )
    }

    @Transactional
    fun reissueAccessToken(token: String): TokenResponse {
        val refreshToken: RefreshToken = jwtProvider.decodeRefreshToken(token)
        if (!refreshTokenRepository.existsById(refreshToken.jit)) {
            throw UnauthorizedException("The refresh token is unavailable.")
        }

        val user: User = userRepository.findByEmail(refreshToken.email)
            ?: throw UnauthorizedException("The account does not exist.")

        refreshTokenRepository.deleteById(refreshToken.jit)

        val newRefreshToken: String = UUID.randomUUID().toString()
        refreshTokenRepository.save(RefreshToken(jit = newRefreshToken, email = user.email))

        return TokenResponse(
            accessToken = jwtProvider.createAccessToken(email = user.email, roles = user.roles),
            refreshToken = jwtProvider.createRefreshToken(email = user.email, jit = newRefreshToken),
        )
    }

    @Transactional
    fun logout(token: String) {
        val refreshToken: RefreshToken = jwtProvider.decodeRefreshToken(token)
        refreshTokenRepository.deleteById(refreshToken.jit)
    }
}
```

Notice the concurrency trade-off in `reissueAccessToken`: `existsById` followed by `deleteById` is two separate Redis round trips. If two tabs from the same session send refresh requests simultaneously, both can pass the existence check before either deletes the key. If strict single-use guarantees under concurrent traffic matter for your app, replace the check-and-delete pair with an atomic Redis operation (such as `GETDEL` or a Lua script) and issue new tokens only when that atomic consume succeeds. Keep in mind that if a network error drops the response after the old token is consumed, the client must log in again. See the [Resource Server configuration](/en/posts/wanted-be-challenge-8-security/) for how access and refresh JWT decoders are isolated.

## Separating private account data from public profiles

Following the project's lightweight CQRS split, `UserQueryService` runs under class-level `@Transactional(readOnly = true)` while `UserCommandService` owns password changes and account closure. That keeps Hibernate from maintaining dirty-checking snapshots on read paths and leaves a clean boundary if reads move to a replica later.

```kotlin
// src/main/kotlin/org/project/portfolio/user/application/UserQueryService.kt
@Service
@Transactional(readOnly = true)
class UserQueryService(
    private val userRepository: UserRepository,
) {
    fun getUser(email: String): User {
        return userRepository.findByEmail(email)
            ?: throw NotFoundException(User::class.java, mapOf("email" to email))
    }

    fun getUser(userId: Long): User {
        return userRepository.findByIdOrNull(userId)
            ?: throw NotFoundException(User::class.java, mapOf("userId" to userId))
    }
}
```

Response DTOs are separated by caller audience rather than reusing one `UserResponse` everywhere.

| Audience | Endpoint | DTO | Fields |
| :--- | :--- | :--- | :--- |
| Account owner | `GET /api/v1/user` | `UserResponse` | `id`, `email`, `name`, `phone`, `profileImage`, `roles`, `createdAt`, `updatedAt` |
| Public profile | `GET /api/v1/users/{userId}` | `UserPublicResponse` | `id`, `email`, `name`, `profileImage`, `createdAt` |

The private endpoint injects `@AuthenticationPrincipal jwt: Jwt` directly from Spring Security and looks up the owner by `jwt.subject`. The public profile omits phone numbers, roles, and modification timestamps. Because this challenge included `email` in `UserPublicResponse`, review that field against your own product's privacy policy before exposing it to unauthenticated callers.

```kotlin
// src/main/kotlin/org/project/portfolio/user/presentation/UserController.kt
@GetMapping("/user")
@PreAuthorize("isAuthenticated()")
fun getUserInfo(@AuthenticationPrincipal jwt: Jwt): ResponseEntity<UserResponse> {
    return ResponseEntity.ok(UserResponse.from(userQueryService.getUser(email = jwt.subject)))
}

@GetMapping("/users/{userId}")
fun getUserPublicProfile(@PathVariable userId: Long): ResponseEntity<UserPublicResponse> {
    return ResponseEntity.ok(UserPublicResponse.from(userQueryService.getUser(userId = userId)))
}
```

## Releasing an email address on account closure

Combining `@Column(unique = true)` on `email` with `@SoftDelete` creates a classic re-registration trap: the archived row still sits in the table, so a standard `UNIQUE` index rejects any new sign-up with the same email. Instead of relying on a PostgreSQL-only partial unique index (`WHERE is_deleted = false`) that behaves differently in H2 tests, `UserCommandService.deleteUser()` appends `.deleted.<timestamp>` to the email right before calling `userRepository.delete(user)`. That frees the original email slot cleanly across both H2 and PostgreSQL.

```kotlin
// src/main/kotlin/org/project/portfolio/user/application/UserCommandService.kt
@Service
@Transactional
class UserCommandService(
    private val userRepository: UserRepository,
    private val passwordEncoder: PasswordEncoder,
) {
    fun changePassword(email: String, currentPassword: String, newPassword: String) {
        val user: User = userRepository.findByEmail(email)
            ?: throw NotFoundException(User::class.java, mapOf("email" to email))
        if (!passwordEncoder.matches(currentPassword, user.password)) {
            throw BadRequestException("The current password does not match.")
        }
        user.changePassword(passwordEncoder.encode(newPassword))
    }

    fun deleteUser(email: String) {
        val user: User = userRepository.findByEmail(email)
            ?: throw NotFoundException(User::class.java, mapOf("email" to email))

        user.email = "${user.email}.deleted.${System.currentTimeMillis()}"
        userRepository.delete(user)
    }
}
```

> **Operational caveats:** Allow room for the `.deleted.<timestamp>` suffix (22 characters) when sizing the `email` column—setting the column length to at least 320 characters prevents `Data truncation` errors on 254-character addresses. Closing an account should also revoke its active refresh tokens in Redis; if existing access tokens must stop working before their TTL expires, add a Redis-backed revocation check.
{: .prompt-warning }

Before deploying the account and auth endpoints, verify these four behaviors:

- [ ] Compare the login failure status and message for an unknown email versus a wrong password to confirm they match.
- [ ] Submit the same refresh token twice and confirm the second request returns `401`; test concurrent refreshes if strict single-use behavior is required.
- [ ] Close an account using a 254-character email, re-register with the same address, and verify that previous posts still resolve their author references.
- [ ] Inspect the public profile payload for private fields and confirm that detached lazy `roles` collections never trigger serialization errors.

{% linkpreview "https://docs.hibernate.org/orm/6.4/userguide/html_single/Hibernate_User_Guide.html" %}

{% linkpreview "https://github.com/cmsong111/Wanted-PreOnBoarding-Backend-Challenge" %}
