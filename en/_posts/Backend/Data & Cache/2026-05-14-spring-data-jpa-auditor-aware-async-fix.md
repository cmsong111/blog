---
title: "Fixing JPA AuditorAware in async threads and scheduled jobs"
description: "Fix ScopeNotActiveException and missing SecurityContext errors in Spring Data JPA AuditorAware when persisting entities from schedulers and async threads."
date: 2026-05-14 12:00:00 +0900
tags: [spring-boot, kotlin, jpa, async, spring-security]
alt_url: /posts/spring-data-jpa-auditor-aware-async-fix/
mermaid: true
image:
  path: /assets/images/2026-05-14/auditor-aware-npe-stack-trace.png
  alt: Stack trace of ScopeNotActiveException in AuditorAware on a scheduler thread
---

> Spring Data JPA Auditing runs every time an entity is persisted—not just during HTTP requests, but also inside `@Scheduled` jobs, `@Async` workers, and batch runners. Injecting a request-scoped `HttpServletRequest` proxy into `AuditorAware` crashes those background threads with `ScopeNotActiveException`. Here is why it happens and how I fixed it in `demo-backend-server`.

---

## The problem: a batch job that worked locally crashed overnight

In `demo-backend-server`, I use Spring Data JPA Auditing to populate `@CreatedBy`, `@LastModifiedBy`, and `@CreatedDate` on every entity automatically.

During normal HTTP requests—such as an admin manually registering a court judgment or editing tags—`AuditorAware` combined the authenticated username with the client IP (`X-Forwarded-For`) and stored a clean audit string:

- `cmsong111 (192.168.1.15)`

Everything passed during manual testing in the browser. Then the overnight `@Scheduled` crawler ran to pull new judgments from the external court API. The moment it called `judgmentRepository.save(entity)`, the scheduler thread crashed with this stack trace:

![Stack trace of ScopeNotActiveException in AuditorAware on a scheduler thread](/assets/images/2026-05-14/auditor-aware-npe-stack-trace.png)
_Figure 1. `Scope 'request' is not active` thrown when persisting an entity from a scheduler thread._

```text
org.springframework.beans.factory.BeanCreationException: Error creating bean with name 'scopedTarget.request':
Scope 'request' is not active for the current thread; consider defining a scoped proxy for this bean
if you intend to refer to it from a singleton;
nested exception is java.lang.IllegalStateException: No thread-bound request found:
Are you referring to request attributes outside of an actual web request,
or processing a request outside of the originally receiving thread?
    at org.springframework.web.context.request.RequestContextHolder.currentRequestAttributes(RequestContextHolder.java:131)
    at org.springframework.web.context.support.WebApplicationContextUtils$RequestObjectFactory.getObject(WebApplicationContextUtils.java:323)
    at org.springframework.aop.framework.JdkDynamicAopProxy.invoke(JdkDynamicAopProxy.java:163)
    at jdk.proxy2/jdk.proxy2.$Proxy118.getHeader(Unknown Source)
    at com.example.server.common.AuditorAwareImpl.getClientIp(AuditorAwareImpl.kt:28)
    at com.example.server.common.AuditorAwareImpl.getCurrentAuditor(AuditorAwareImpl.kt:19)
    at org.springframework.data.jpa.domain.support.AuditingEntityListener.touchForCreate(AuditingEntityListener.java:101)
```

All the batch job did was save an entity. Why did JPA auditing blow up with a web request-scope exception? The answer lies in how `AuditingEntityListener` hooks into Hibernate's `@PrePersist` and `@PreUpdate` callbacks. Every `save()` call—regardless of which thread triggered it—invokes `AuditorAware.getCurrentAuditor()` before Hibernate flushes the SQL `INSERT` or `UPDATE`. When your `AuditorAware` bean reaches into servlet-only state, any non-HTTP thread fails immediately.

---

## Root cause: request-scoped proxies and `ThreadLocal` isolation

Looking at my original `AuditorAwareImpl` makes the bug obvious.

### 1. The broken implementation

```kotlin
// Before: unsafe AuditorAware implementation
@Component
class AuditorAwareImpl(
    private val request: HttpServletRequest // Request-scoped proxy injected into a singleton
) : AuditorAware<String> {

    override fun getCurrentAuditor(): Optional<String> {
        val authentication = SecurityContextHolder.getContext().authentication

        if (authentication == null || !authentication.isAuthenticated || authentication.name == "anonymousUser") {
            return Optional.of("SYSTEM (${getClientIp()})") // Still touches the request proxy!
        }

        return Optional.of("${authentication.name} (${getClientIp()})")
    }

    private fun getClientIp(): String {
        val xfHeader: String? = request.getHeader("X-Forwarded-For") // Crashes here outside HTTP threads
        return if (xfHeader == null) {
            request.remoteAddr
        } else {
            xfHeader.split(",")[0]
        }
    }
}
```

### 2. How the `HttpServletRequest` proxy works under the hood

When you constructor-inject `HttpServletRequest` into a singleton `@Component`, Spring doesn't inject a real servlet request. It injects a **JDK dynamic proxy (`$Proxy...`)**.

Every method call on that proxy delegates to `RequestContextHolder.currentRequestAttributes()`, which looks up the active `ServletRequestAttributes` bound to the current thread's `ThreadLocal`.

```mermaid
sequenceDiagram
    autonumber
    participant App as AuditorAwareImpl
    participant Proxy as HttpServletRequest Proxy
    participant Holder as RequestContextHolder
    Note over App,Holder: HTTP thread (http-nio-exec)
    App->>Proxy: getHeader("X-Forwarded-For")
    Proxy->>Holder: currentRequestAttributes()
    Holder-->>Proxy: ServletRequestAttributes
    Proxy-->>App: "192.168.1.15"
    Note over App,Holder: Scheduler thread (scheduling-1)
    App->>Proxy: getHeader("X-Forwarded-For")
    Proxy->>Holder: currentRequestAttributes()
    Holder-->>Proxy: null (no bound request)
    Proxy-->>App: IllegalStateException
```

- **HTTP servlet threads (`http-nio-exec`)**: `DispatcherServlet` binds the incoming request to `RequestContextHolder` at the start of the request lifecycle and clears it in a `finally` block, so proxy calls resolve cleanly.
- **Background threads (`scheduling-1`, `@Async`, batch workers)**: They execute on independent thread pools and never pass through `DispatcherServlet`. Their `ThreadLocal` has no request attributes attached.
- Touching any method on the proxy (`getHeader`, `getRemoteAddr`, even `toString`) forces `RequestObjectFactory` to call `RequestContextHolder.currentRequestAttributes()`, which immediately throws `IllegalStateException: No thread-bound request found`, wrapped by Spring as `BeanCreationException` / `ScopeNotActiveException`.

### 3. `SecurityContextHolder` is also thread-local

`SecurityContextHolder` defaults to `MODE_THREADLOCAL`. Authentication details are stored on the servlet thread by `SecurityContextHolderFilter` and cleared after the response is sent—they never cross into `@Scheduled` or `@Async` worker pools automatically.

In a background thread, `authentication` is `null`. My fallback branch caught `authentication == null` and tried to return `SYSTEM (${getClientIp()})`, which still invoked `request.getHeader(...)` on the request-scoped proxy and triggered the exact same crash. That subtle bug is easy to miss in controller tests using `MockMvc`, because `MockMvc` always binds a mock `ServletRequestAttributes` to the test thread.

---

## The fix: context-safe `RequestUtils` and defensive `AuditorAware`

Fixing this cleanly requires two changes:

1. Remove the injected `HttpServletRequest` proxy from the singleton and read `RequestContextHolder.getRequestAttributes()` statically instead (unlike `currentRequestAttributes()`, `getRequestAttributes()` returns `null` rather than throwing).
2. Fall back cleanly to a deterministic system auditor whenever either `request` or `authentication` is absent.

### Step 1: Null-safe `RequestUtils`

```kotlin
// src/main/kotlin/com/example/server/utils/RequestUtils.kt
package com.example.server.utils

import jakarta.servlet.http.HttpServletRequest
import org.springframework.web.context.request.RequestContextHolder
import org.springframework.web.context.request.ServletRequestAttributes

object RequestUtils {

    /**
     * Safely returns the HttpServletRequest bound to the current thread,
     * or null when invoked from a scheduler, @Async task, or batch thread.
     */
    val currentRequest: HttpServletRequest?
        get() = (RequestContextHolder.getRequestAttributes() as? ServletRequestAttributes)?.request

    /**
     * Extracts the client IP behind reverse proxies (e.g. Nginx Proxy Manager).
     * Returns "unknown" outside of an HTTP request.
     */
    fun getClientIp(request: HttpServletRequest? = currentRequest): String {
        if (request == null) return "unknown"

        val xfHeader = request.getHeader("X-Forwarded-For")
        return if (xfHeader.isNullOrBlank()) {
            request.remoteAddr ?: "unknown"
        } else {
            // The leftmost entry is the original client IP when multiple proxies append headers
            xfHeader.split(",")[0].trim()
        }
    }
}
```

Casting `RequestContextHolder.getRequestAttributes()` with Kotlin's safe cast (`as? ServletRequestAttributes`) returns `null` without triggering Spring's scoped-proxy exception. Notice the difference between the two static methods on `RequestContextHolder`: `currentRequestAttributes()` throws `IllegalStateException` when no request is bound, whereas `getRequestAttributes()` simply returns `null`. Also make sure your reverse proxy (such as Nginx or a cloud load balancer) strips untrusted client-supplied `X-Forwarded-For` headers before appending the real remote address; otherwise clients can spoof the leftmost IP recorded in audit logs.

### Step 2: Defensive `AuditorAwareImpl`

Now `AuditorAwareImpl` has zero web-layer constructor dependencies and works identically across HTTP threads, schedulers, and tests.

```kotlin
// src/main/kotlin/com/example/server/common/AuditorAwareImpl.kt
package com.example.server.common

import com.example.server.utils.RequestUtils
import java.util.Optional
import org.springframework.data.domain.AuditorAware
import org.springframework.security.core.context.SecurityContextHolder
import org.springframework.stereotype.Component

@Component
class AuditorAwareImpl : AuditorAware<String> {

    override fun getCurrentAuditor(): Optional<String> {
        val authentication = SecurityContextHolder.getContext()?.authentication
        // Outside a web request (batch, scheduler, startup), currentRequest is null -> "unknown"
        val clientIp = RequestUtils.getClientIp()

        // 1. Unauthenticated request or background thread fallback
        if (authentication == null || !authentication.isAuthenticated || authentication.name == "anonymousUser") {
            return Optional.of("SYSTEM ($clientIp)")
        }

        // 2. Authenticated HTTP request (principal + client IP)
        return Optional.of("${authentication.name} ($clientIp)")
    }
}
```

> `AuditorAware` can legally return `Optional.empty()`, but if your `@CreatedBy` column has a `NOT NULL` constraint, returning empty causes a `DataIntegrityViolationException` on insert. Returning an explicit fallback like `SYSTEM (unknown)` keeps inserts safe and makes batch writes easy to distinguish in audit logs.
{: .prompt-info }

### Step 3: JPA Auditing config and `BaseEntity`

```kotlin
// src/main/kotlin/com/example/server/config/JpaAuditConfig.kt
package com.example.server.config

import org.springframework.context.annotation.Configuration
import org.springframework.data.jpa.repository.config.EnableJpaAuditing

@Configuration
@EnableJpaAuditing(auditorAwareRef = "auditorAwareImpl")
class JpaAuditConfig
```

```kotlin
// src/main/kotlin/com/example/server/common/BaseEntity.kt
package com.example.server.common

import jakarta.persistence.Column
import jakarta.persistence.EntityListeners
import jakarta.persistence.MappedSuperclass
import jakarta.persistence.Version
import java.time.Instant
import org.hibernate.annotations.ColumnDefault
import org.springframework.data.annotation.CreatedBy
import org.springframework.data.annotation.CreatedDate
import org.springframework.data.annotation.LastModifiedBy
import org.springframework.data.annotation.LastModifiedDate
import org.springframework.data.jpa.domain.support.AuditingEntityListener

@MappedSuperclass
@EntityListeners(AuditingEntityListener::class)
abstract class BaseEntity(
    @CreatedDate
    @Column(updatable = false, nullable = false)
    var createdAt: Instant = Instant.now(),

    @LastModifiedDate
    @Column(nullable = false)
    var updatedAt: Instant = Instant.now(),

    @CreatedBy
    @Column(updatable = false, nullable = false, length = 100)
    var createdUser: String? = null,

    @LastModifiedBy
    @Column(nullable = false, length = 100)
    var updatedUser: String? = null,

    @Version
    @ColumnDefault("0")
    var version: Long = 0,
)
```

---

## Verification: testing both background and web contexts

I added an integration test that clears `SecurityContextHolder` and persists an entity outside any mock web request:

```kotlin
// src/test/kotlin/com/example/server/common/AuditorAwareIntegrationTest.kt
@SpringBootTest
class AuditorAwareIntegrationTest @Autowired constructor(
    private val judgmentRepository: JudgmentRepository,
    private val auditorAware: AuditorAware<String>
) {

    @Test
    @DisplayName("Persists with SYSTEM fallback outside a web request")
    fun persistOutsideWebRequest() {
        // Given: simulate a background thread with no SecurityContext or RequestContext
        SecurityContextHolder.clearContext()

        // When
        val auditor = auditorAware.currentAuditor
        val judgment = judgmentRepository.save(
            Judgment(caseNumber = "2026No1842", courtName = "Seoul High Court")
        )

        // Then
        assertThat(auditor).contains("SYSTEM (unknown)")
        assertThat(judgment.createdUser).isEqualTo("SYSTEM (unknown)")
        assertThat(judgment.updatedUser).isEqualTo("SYSTEM (unknown)")
    }
}
```

### 1. Test execution logs

![Safe AuditorAware fallback logs on scheduler and HTTP threads](/assets/images/2026-05-14/safe-auditor-aware-system-fallback-log.png)
_Figure 2. Integration test logs. The scheduler thread (`scheduling-1`) falls back to `SYSTEM (unknown)`, while the HTTP thread (`http-nio-exec-1`) records the authenticated user and client IP._

### 2. Persisted audit columns in PostgreSQL

Inspecting the `judgment` table in DataGrip confirms that manual admin entries and overnight crawler inserts are cleanly distinguished. Instead of failing halfway through a batch run, the scheduler commits every row with `SYSTEM (unknown)`, while web requests continue recording the exact operator account and IP address.

![PostgreSQL judgment table showing admin IP vs SYSTEM (unknown) in created_user](/assets/images/2026-05-14/background-batch-entity-created-by-db.png)
_Figure 3. PostgreSQL `judgment` table. Manual admin inserts store `username (IP)`, while scheduled crawler inserts store `SYSTEM (unknown)`._

---

## Context propagation trade-offs and checklist

Falling back to `SYSTEM (unknown)` is the right default for `@Scheduled` jobs, startup initializers, and queue consumers that run independently of any user session. However, if an HTTP request spawns an `@Async` task—such as generating a report or applying a bulk admin update—you often want the audit columns to record the user who triggered the work.

| Strategy | Best fit | Pros | Trade-offs and limits |
| :--- | :--- | :--- | :--- |
| **`AuditorAware` `SYSTEM` fallback** | `@Scheduled`, batch jobs, startup hooks | Zero web-context coupling, never throws | Cannot distinguish which user triggered an `@Async` task |
| **`DelegatingSecurityContextAsyncTaskExecutor`** | User-triggered `@Async` tasks | Propagates `SecurityContext` and clears it after execution | Does not carry `HttpServletRequest` (pass IP separately if needed) |
| **`MODE_INHERITABLETHREADLOCAL`** | Avoid in pooled executors | Automatically copies context to child threads on creation | **Leaks previous users' credentials when thread pools reuse threads** |
| **Explicit parameter / `TaskDecorator` snapshot** | Async jobs needing both user ID and client IP | Completely decoupled from servlet request lifecycle | Adds a snapshot DTO or custom `TaskDecorator` configuration |

**When to propagate context instead of falling back to `SYSTEM`**: If compliance or operational auditing requires tracing user-initiated background writes back to an individual operator, wrap your `TaskExecutor` with `DelegatingSecurityContextAsyncTaskExecutor` so Spring Security copies the `SecurityContext` onto the worker thread and wipes it in a `finally` block. If you also need the client IP or request ID, extract those strings on the HTTP thread first and pass them as immutable values into a `TaskDecorator` or method argument.

> Watch out for two dangerous shortcuts in async code: never pass `HttpServletRequest` to a background thread or enable `RequestContextHolder.setRequestAttributes(..., true)`, because Tomcat recycles the request object as soon as the HTTP response finishes—leading to empty headers or cross-request data corruption. Likewise, never set `SecurityContextHolder.MODE_INHERITABLETHREADLOCAL` on a pooled `TaskExecutor`, because reused pool threads retain stale authentication contexts across unrelated requests.
{: .prompt-warning }

### Production checklist

- [ ] Never constructor-inject `HttpServletRequest` into singleton beans invoked by JPA listeners, schedulers, or async workers.
- [ ] Use `RequestContextHolder.getRequestAttributes()` (null-safe) instead of `currentRequestAttributes()` (throws).
- [ ] Return an explicit fallback string (such as `SYSTEM (unknown)`) when `@CreatedBy` / `@LastModifiedBy` columns are `NOT NULL`.
- [ ] Add at least one `@SpringBootTest` that clears `SecurityContextHolder` and saves an entity without `MockMvc` so regressions fail in CI before hitting production.

## References

{% linkpreview "https://docs.spring.io/spring-data/jpa/reference/auditing.html" %}

{% linkpreview "https://docs.spring.io/spring-security/reference/features/integrations/concurrency.html" %}
