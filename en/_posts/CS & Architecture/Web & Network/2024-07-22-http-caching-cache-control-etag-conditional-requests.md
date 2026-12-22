---
title: "When ETags return 304 and CDN caches refresh"
description: "How private browser caches and CDN shared caches work under RFC 9111, key Cache-Control directives, ETag 304 revalidation, and Spring Boot caching pitfalls."
date: 2024-07-22 12:00:00 +0900
tags: [networking, caching, cdn, performance, rest-api]
alt_url: /posts/http-caching-cache-control-etag-conditional-requests/
mermaid: true
---

> HTTP caching lets browsers and CDNs reuse responses to cut latency and protect your origin servers. This post covers `Cache-Control` directives under RFC 9111, `ETag` conditional requests, how `ShallowEtagHeaderFilter` actually works in Spring Boot, and the production caching bugs I watch out for.

> Reference environment: **RFC 9111 (HTTP Caching)**, **Spring Boot 3.x / Kotlin 1.9 / Java 21**
{: .prompt-info }

## Private browser caches vs. shared CDN caches

HTTP caches operate in two distinct tiers based on who can read the stored response: **private caches** and **shared caches**. A private cache lives inside a single user's browser and holds personalized responses meant only for that session. A shared cache sits at a CDN edge or reverse proxy (such as CloudFront, Cloudflare, or Nginx) and serves the same cached copy to many users.

When a browser cache hits, the client skips the network request completely. When the browser copy expires but the CDN holds a fresh copy, the edge responds without touching your application servers or database. Under the hood, a shared cache keys each stored entry by request URL plus any headers listed in `Vary`, so two users requesting the same path with compatible headers share one cached copy.

Every cache policy balances **freshness against origin load**. Long TTLs keep origin traffic flat, but updates take longer to reach users. Short TTLs surface changes faster, but drop hit ratios. That's why I split cache headers by two questions: how often the resource changes, and whether the response varies per user.

## Key Cache-Control directives and when to avoid them

`Cache-Control` replaced the legacy `Expires` header, which broke easily when client and server clocks drifted. It expresses relative lifetimes, storage scope, and revalidation behavior in one header.

| Directive | Scope | Core behavior | Typical use case |
| :--- | :--- | :--- | :--- |
| `max-age=N` | All | Reuse a fresh copy for `N` seconds | Static assets, short-lived read APIs |
| `s-maxage=N` | Shared cache | Overrides `max-age` on CDNs/proxies | Long CDN TTL with short browser TTL |
| `no-cache` | All | **May store. Validation is required before reuse** | `index.html`, dynamic APIs |
| `no-store` | All | **HTTP caches must not store the response** | Payments, tokens, sensitive PII |
| `public` | Shared cache | Explicitly permits shared caching | Public catalogs, static files |
| `private` | Private caches | Forbids storage in shared caches | User profiles, personalized APIs |
| `immutable` | All | Avoid unnecessary revalidation while fresh | Content-hashed JS/CSS bundles |
| `stale-while-revalidate=N` | All | Serves stale copy for `N` seconds while refreshing async | Latency-tolerant feeds and lists |

`no-cache` permits storage and requires validation before reuse. Without an `ETag` or `Last-Modified` validator, the cache can fetch the response again without a condition. `no-store` tells HTTP caches to avoid storing the response. Add `must-revalidate` when a cache must never serve a stale entry once `max-age` expires—even if the origin is temporarily unreachable.

With `public, max-age=10, s-maxage=300`, the shared cache uses a freshness lifetime of 300 seconds. A browser can check again after 10 seconds and still receive the older representation from a fresh CDN entry. The browser also counts the `Age` header reported by the CDN: if a CDN serves a cached copy with `Age: 8` alongside `max-age=10`, the browser treats that copy as having only 2 seconds of remaining freshness. See [the Caffeine and Redis cache example](/en/posts/caffeine-redis-two-tier-cache-pubsub-invalidation/) for a separate example of how invalidation reaches each cache layer.

## ETag and 304 conditional requests

For GET or HEAD, if the current representation matches the tag in `If-None-Match`, the response is a bodyless `304 Not Modified`. When both validators are present, `If-None-Match` takes precedence over `If-Modified-Since`. The diagram shows both the browser and CDN copies expiring, so the CDN revalidates with the origin.

```mermaid
sequenceDiagram
    participant C as Browser
    participant CDN as CDN Cache
    participant O as Origin

    Note over C,CDN: Revalidation after cache expiry
    C->>CDN: GET + If-None-Match W/"v1"
    CDN->>O: GET + If-None-Match W/"v1"
    O-->>CDN: 304 Not Modified
    CDN-->>C: 304 Not Modified (0 B body)
```

ETags come in two strengths:
- **Strong ETag (`"v42-9f86d08"`)**: A strong tag must change whenever the representation bytes change. A compressed and an uncompressed representation need distinct strong tags. An ETag used with `If-Range` for resumable downloads or `If-Match` for optimistic concurrency control on `PUT`/`PATCH` writes must be strong—if another client updated the resource in the meantime, the server rejects the stale write with `412 Precondition Failed` instead of silently overwriting newer data.
- **Weak ETag (`W/"v42"`)**: Means the representations are semantically equivalent even if bytes differ (for example, gzip vs. Brotli compression). Weak ETags work fine for `If-None-Match` cache revalidation on `GET` and `HEAD`, where byte-for-byte identity isn't required.

## Implementing ETag in Spring Boot and ShallowEtagHeaderFilter

This example reads the product and its version together. A write between two separate reads could pair an old ETag with a new body. When `checkNotModified()` finds a match, Spring can skip body serialization.

```kotlin
// src/main/kotlin/com/example/catalog/ProductController.kt
package com.example.catalog

import java.util.concurrent.TimeUnit
import org.springframework.http.CacheControl
import org.springframework.http.ResponseEntity
import org.springframework.web.bind.annotation.GetMapping
import org.springframework.web.bind.annotation.PathVariable
import org.springframework.web.bind.annotation.RequestMapping
import org.springframework.web.bind.annotation.RestController
import org.springframework.web.context.request.WebRequest

@RestController
@RequestMapping("/api/products")
class ProductController(
    private val productQueryService: ProductQueryService,
) {
    @GetMapping("/{id}")
    fun getProduct(@PathVariable id: Long, webRequest: WebRequest): ResponseEntity<ProductResponse> {
        val product = productQueryService.findDetail(id)
        val etag = "W/\"product-$id-v${product.version}\""
        val cacheControl = CacheControl.maxAge(10, TimeUnit.SECONDS)
            .cachePublic()
            .sMaxAge(60, TimeUnit.SECONDS)

        if (webRequest.checkNotModified(etag)) {
            return ResponseEntity.status(304)
                .cacheControl(cacheControl)
                .build()
        }

        return ResponseEntity.ok()
            .cacheControl(cacheControl)
            .eTag(etag)
            .body(product)
    }
}
```

`ShallowEtagHeaderFilter` buffers the controller's entire rendered response body in memory and computes an MD5 hash as the ETag. That saves outbound network bandwidth when returning `304`, but it doesn't save database queries, service logic, or JSON serialization CPU—and buffering large payloads raises heap pressure. By contrast, a version-based ETag checked through `webRequest.checkNotModified(etag)` skips JSON serialization as soon as the version matches. The example above still executes the product lookup; if you fetch the version through a cheaper query or cache, make sure the tag and body still describe the same snapshot.

Run the local example and copy the `ETag` from the first response. `checkNotModified()` already writes the ETag for a 304, so the 304 branch only needs to set the cache policy.

```bash
curl -i http://localhost:8080/api/products/42

# Replace the value with the ETag from the first response
curl -i -H 'If-None-Match: W/"product-42-v3"' http://localhost:8080/api/products/42
```

**Local HTTP check.** I ran the equivalent Java logic on Spring Boot 3.5.16 and Spring Framework 6.2.19 with an in-memory product. The first GET returned 200. Repeating it with the same tag returned 304 with one `ETag` field, the same `Cache-Control` policy, and zero body bytes. I also checked the Kotlin controller’s 200 and 304 branches with mock servlet requests. The CDN sequence illustrates the standard behavior.

## Common HTTP caching pitfalls and checklist

> **Warning**: Putting `public` or `s-maxage` on an authenticated, personalized endpoint can cause a CDN shared cache to serve User A's response to User B. That's a severe data leak, not just a stale cache bug.
{: .prompt-warning }

1. **Leaking personalized responses into shared caches**: Endpoints backed by session cookies or `Authorization` headers (like `/api/me`) must return `private, no-cache`. Sensitive responses like payment receipts or OAuth tokens need `no-store`.
2. **Missing `Vary` headers**: If your response changes based on `Accept-Encoding` (gzip vs. Brotli), `Accept-Language`, or `Origin`, omitting `Vary` makes the CDN serve the wrong compressed payload or a mismatched CORS header to other clients.
3. **Long `max-age` on unhashed static files**: Attaching `max-age=31536000, immutable` to a fixed filename like `app.js` traps users on old code after a release. Reserve long-lived `immutable` caching for content-hashed filenames (`app.8f3a2c.js`), and serve `index.html` with `no-cache`.

### HTTP caching checklist

- [ ] Mark personalized endpoints `private, no-cache` and sensitive endpoints `no-store`.
- [ ] Set `Vary` whenever responses differ by encoding, language, or `Origin`.
- [ ] Use a version-based `ETag` with `checkNotModified()` to skip serialization when the validator matches.
- [ ] Apply `immutable` only to content-hashed asset URLs, never to `index.html`.

## References

{% linkpreview "https://httpwg.org/specs/rfc9111.html" %}

{% linkpreview "https://developer.mozilla.org/en-US/docs/Web/HTTP/Guides/Caching" %}

- [Spring Framework - HTTP Caching](https://docs.spring.io/spring-framework/reference/web/webmvc/mvc-caching.html)
- [RFC 9110 - HTTP validators](https://www.rfc-editor.org/rfc/rfc9110.html#section-8.8)
- [RFC 8246 - Immutable responses](https://www.rfc-editor.org/rfc/rfc8246.html)
