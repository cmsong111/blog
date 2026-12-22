---
title: "How POST retries and CORS preflight work"
description: "How to distinguish safe and idempotent HTTP methods for retries, use Idempotency-Key on POST APIs, and configure CORS preflight cleanly in Spring Security 6."
date: 2024-07-29 12:00:00 +0900
tags: [networking, rest-api, security, frontend]
alt_url: /posts/http-idempotency-and-cors-preflight-mechanics/
mermaid: true
---

> Building reliable API retries requires a clear line between safe and idempotent HTTP methods, and connecting a browser frontend requires understanding how SOP and CORS preflight interact with Spring Security. This post covers both mechanisms under RFC 9110 and the Fetch Standard, along with Spring Security 6 configuration and common pitfalls.

> Reference environment: **RFC 9110 (HTTP Semantics)**, **Fetch Standard (CORS)**, **Spring Boot 3.x / Spring Security 6 / Kotlin 1.9**
{: .prompt-info }

## Safe vs. idempotent HTTP methods

RFC 9110 calls a method safe when the client does not request a state change. A method is idempotent when repeating the same request has the same intended effect on the server as sending it once. Incidental side effects, such as request logging, may still occur each time.

A common misconception is that idempotent means "returns the same HTTP status code and body every time." It doesn't. Calling `DELETE /api/orders/10` the first time might return `204 No Content`, while a second call returns `404 Not Found`. The response differs, but the server's end state is identical—order 10 is gone—so `DELETE` is still idempotent.

| Method | Safe | Idempotent | Practical API design note |
| :--- | :---: | :---: | :--- |
| `GET` | Yes | Yes | Read-only; never trigger state mutations |
| `HEAD` | Yes | Yes | Metadata headers only, no response body |
| `PUT` | No | Yes | Replaces the entire resource with the given payload |
| `DELETE` | No | Yes | Removes the resource (404 on retry keeps the same state) |
| `POST` | No | No | Creates resources or triggers actions; retries can duplicate |
| `PATCH` | No | No | Partial update; relative ops (`+1000`) break idempotency |

Notice why `PATCH` isn't idempotent by specification: a patch that sets `status = "PAID"` happens to be idempotent, while a patch that increments `balance += 1000` isn't. Unless you explicitly constrain a `PATCH` endpoint to absolute assignments, treat it as non-idempotent for retry logic.

## Timeout retries and the Idempotency-Key pattern

When a client hits a `ReadTimeout`, it has no way of knowing whether the server dropped the request before processing or already committed the database transaction and lost the response on the way back. Retrying `GET`, `PUT`, or `DELETE` with exponential backoff is safe because repeating the operation won't corrupt state. Blindly retrying a `POST /api/payments` call, however, can double-charge a customer.

For APIs that support retries, send the same `Idempotency-Key` for the same logical action. This example assumes the payment API supports the header. The IETF draft proposes a quoted Structured Field string. Follow the documented format when calling a real API.

```bash
curl -i -X POST https://api.example.com/api/payments \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer <ACCESS_TOKEN>" \
  -H 'Idempotency-Key: "9b1deb4d-3b7d-4bad-9bdd-2b0d7b3dcb6d"' \
  -d '{"orderId": "ORD-20240729-01", "amount": 25000}'
```

The server checks the key in its own scope alongside the request data and prevents concurrent execution of the same operation. Always scope stored keys by authenticated tenant or user ID (for example, `(userId, endpoint, idempotencyKey)`) rather than globally, so one client cannot probe or collide with another client's key. The IETF draft proposes `409 Conflict` while the original request is still in flight and `422 Unprocessable Content` if the same key arrives with a different payload. Once an operation has completed, the server can return its stored result. The API contract defines retention and what happens to retries after expiration.

## Same-Origin Policy and CORS preflight mechanics

Browsers enforce the **Same-Origin Policy (SOP)**, which treats two URLs as the same origin only when **Scheme + Host + Port** all match. By default, scripts on `https://app.example.com` can't read responses from `https://api.example.com`. **CORS (Cross-Origin Resource Sharing)** lets the server opt in via response headers, using one of two browser flows:

- **Simple request**: Uses `GET`, `HEAD`, or `POST` with only CORS-safelisted headers and a `Content-Type` of `application/x-www-form-urlencoded`, `multipart/form-data`, or `text/plain`. The browser sends the request directly without a preflight check.
- **Preflight request**: Triggered by most modern REST APIs—anything using `application/json`, an `Authorization` header, custom headers like `Idempotency-Key`, or `PUT`/`DELETE` methods. Before sending the real request, the browser sends an `OPTIONS` preflight to ask the server for permission.

```mermaid
sequenceDiagram
    participant Browser as Browser
    participant Security as Spring Security
    participant API as API Controller

    Browser->>Security: OPTIONS /api/orders + Origin
    Note over Browser,Security: Access-Control-Request-Method: POST<br/>Access-Control-Request-Headers: authorization, content-type, idempotency-key
    Security-->>Browser: 200 OK + Access-Control-Allow-Origin
    Note over Browser,Security: Access-Control-Allow-Methods: POST allowed<br/>Access-Control-Allow-Headers: requested headers allowed

    Note over Browser,Security: Preflight passes, then send the actual request
    Browser->>Security: POST /api/orders + Authorization
    Security->>API: Forward after auth
    API-->>Security: 201 Created
    Security-->>Browser: 201 Created + Access-Control-Allow-Origin
```

The diagram assumes the API implements authentication and order creation. Because every uncached preflight adds an extra round trip, return `Access-Control-Max-Age` so the browser caches the preflight result. Keep in mind that browsers cap this value regardless of what you send (Chromium caps it at 7,200 seconds / 2 hours, Firefox at 86,400 seconds / 24 hours).

## Configuring CORS in Spring Security 6

A classic Spring Boot bug happens when you only configure `@CrossOrigin` or `WebMvcConfigurer.addCorsMappings()` on an app that uses Spring Security. A cross-origin preflight arrives without an `Authorization` header or session cookie. It can get a `401` or `403` if an authentication filter runs before CORS handling.

Enabling `http.cors {}` with a `CorsConfigurationSource` bean puts Spring's `CorsFilter` **ahead of** the authentication and authorization filters, letting `DefaultCorsProcessor` answer preflight requests first.

```kotlin
// src/main/kotlin/com/example/security/SecurityConfig.kt
package com.example.security

import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Configuration
import org.springframework.security.config.annotation.web.builders.HttpSecurity
import org.springframework.security.config.annotation.web.configuration.EnableWebSecurity
import org.springframework.security.web.SecurityFilterChain
import org.springframework.web.cors.CorsConfiguration
import org.springframework.web.cors.UrlBasedCorsConfigurationSource

@Configuration(proxyBeanMethods = false)
@EnableWebSecurity
class SecurityConfig {

    @Bean
    fun securityFilterChain(
        http: HttpSecurity,
        corsConfigurationSource: UrlBasedCorsConfigurationSource,
    ): SecurityFilterChain {
        http
            .cors { it.configurationSource(corsConfigurationSource) }
            .csrf { it.disable() } // Stateless Bearer-token API only
            .authorizeHttpRequests { auth ->
                auth.requestMatchers("/api/public/**").permitAll()
                    .anyRequest().authenticated()
            }
        return http.build()
    }

    @Bean
    fun corsConfigurationSource(): UrlBasedCorsConfigurationSource {
        val config = CorsConfiguration().apply {
            allowedOrigins = listOf("https://app.example.com")
            allowedMethods = listOf("GET", "POST", "PUT", "DELETE", "OPTIONS")
            allowedHeaders = listOf("Authorization", "Content-Type", "Idempotency-Key")
            allowCredentials = false
            maxAge = 3600L
        }
        return UrlBasedCorsConfigurationSource().apply {
            registerCorsConfiguration("/api/**", config)
        }
    }
}
```

This example configures CORS. If the frontend sets a Bearer token in the `Authorization` header, include that name in the allowed headers. The actual request still needs authentication, such as an OAuth 2.0 resource server, and an API controller. This command checks the server’s preflight response headers.

```bash
curl -i -X OPTIONS http://localhost:8080/api/orders \
  -H "Origin: https://app.example.com" \
  -H "Access-Control-Request-Method: POST" \
  -H "Access-Control-Request-Headers: Authorization, Content-Type, Idempotency-Key"
```

**Local browser check.** I ran the equivalent Java filter configuration on Spring Boot 3.5.16 and Spring Security 6.5.11. The page and test API used two different loopback ports. Chromium 156 received 200 for `OPTIONS` on both the public and protected routes. The subsequent `POST` returned 201 on the public test route and 403 on the protected route, which had no Bearer authenticator configured. I checked the Kotlin CORS configuration separately with a mock servlet request for the allowed origin and `Authorization` header. The payment `curl` command illustrates the header format.

## Common CORS security pitfalls and checklist

> **Warning**: CORS is a **browser enforcement mechanism**, not a server firewall. `curl`, Postman, and server-to-server HTTP clients ignore CORS headers completely. Never treat CORS as a substitute for authentication, authorization, or CSRF protection.
{: .prompt-warning }

1. **Cookies and wildcard origins.** With Fetch credentials mode `include`, the response needs an explicit `Access-Control-Allow-Origin` and `Access-Control-Allow-Credentials: true`. Setting `Authorization` in the script does not change the credentials mode. When a server dynamically reflects an allowed origin from a whitelist behind a CDN, include `Vary: Origin` so the edge doesn't serve Origin A's CORS header to Origin B.
2. **Assuming CORS blocks CSRF on cookie-based sessions**: Simple `POST` requests (such as form submissions) reach your server without a preflight check. If your API relies on session cookies, enforce `SameSite` cookie attributes and CSRF token validation.
3. **Duplicate CORS headers from a reverse proxy and the backend**: If both Nginx and Spring Boot append `Access-Control-Allow-Origin`, the duplicated header causes browsers to reject the response. Own CORS headers in **one layer only**—either the API gateway or the application.

### Idempotency and CORS checklist

- [ ] Restrict automatic client retries to idempotent methods (`GET`, `PUT`, `DELETE`) or `POST` endpoints protected by `Idempotency-Key`.
- [ ] Validate payload consistency, scope keys per caller, and set a bounded TTL on stored idempotency keys.
- [ ] Wire CORS through `SecurityFilterChain` (`http.cors {}`) so preflight `OPTIONS` requests aren't blocked by auth filters.
- [ ] Emit CORS headers from a single layer (gateway or backend, never both) and include `Vary: Origin` when echoing allowed origins.

## References

{% linkpreview "https://developer.mozilla.org/en-US/docs/Web/HTTP/Guides/CORS" %}

{% linkpreview "https://httpwg.org/specs/rfc9110.html" %}

- [WHATWG Fetch Standard - CORS](https://fetch.spec.whatwg.org/#http-cors-protocol)
- [Spring Security Reference - CORS](https://docs.spring.io/spring-security/reference/servlet/integrations/cors.html)
- [IETF Internet-Draft - The Idempotency-Key HTTP Header Field](https://datatracker.ietf.org/doc/draft-ietf-httpapi-idempotency-key-header/)
