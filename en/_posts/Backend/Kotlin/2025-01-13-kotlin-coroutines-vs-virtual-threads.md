---
title: "Choosing Kotlin Coroutines or Virtual Threads in Spring Boot"
description: "Compare Kotlin Coroutines and Java 21 Virtual Threads in Spring Boot 3.4, covering blocking JDBC, pinning, MDC propagation, and combining both."
date: 2025-01-13 10:00:00 +0900
tags: [kotlin, concurrency, spring-boot, async, logging]
alt_url: /posts/kotlin-coroutines-vs-virtual-threads/
mermaid: true
---

> While speeding up a club schedule dashboard API, I had to decide between Kotlin Coroutines and Java 21 Virtual Threads. This post breaks down how each yields threads, where blocking JDBC and MDC trip you up in Spring MVC, and why I ended up combining both.

> Tested with **Spring Boot 3.4.1, Java 21, Kotlin 2.1.0, and kotlinx.coroutines 1.9.0**. Spring Boot 3.4 manages `kotlinx.coroutines` 1.8.1 by default, so I overrode it with `extra["kotlin-coroutines.version"] = "1.9.0"`.
{: .prompt-info }

## Background

The dashboard endpoint in our club schedule service fetched data from three places one after another: the member profile via JPA, recent notices from an external bulletin board API, and upcoming events from a Google Calendar sync server. Each call took 100 to 300 ms, so total response time regularly crossed 600 ms. When event registration opened and traffic spiked, the Tomcat thread pool filled up with threads sitting idle on I/O.

Two fixes stood out right away. I could set `spring.threads.virtual.enabled=true` so Tomcat runs requests on Virtual Threads and stops paying for blocked OS threads. Or I could fan out the three calls in parallel using Coroutines' `async`. At first I treated this as an either-or choice. Once I looked at what each mechanism actually solves under the hood, combining them made much more sense.

## How they work under the hood

**Kotlin Coroutines** operate at the compiler and library level via Continuation-Passing Style (CPS). The Kotlin compiler rewrites every `suspend` function to accept a trailing `Continuation` parameter and compiles the body into a state machine with a `label` for each suspension point. When a suspending call like `delay()` or `await()` returns `COROUTINE_SUSPENDED`, the coroutine saves local variables in its heap-allocated `Continuation` frame, unwinds the call stack, and returns the carrier thread to its dispatcher. That means a coroutine only yields at **`suspend` points**. If it hits a regular blocking call such as JDBC, it holds onto the underlying thread until the database responds.

**Virtual Threads** operate inside the JVM runtime using internal continuations mounted on a shared ForkJoinPool of OS carrier threads. When code reaches a JDK blocking point—socket I/O, `LockSupport.park()`, or a blocking queue—the JVM copies the virtual thread's stack frames to the heap and unmounts it from the carrier thread automatically. Your existing blocking code runs unchanged without adding `suspend` anywhere. For a closer look at carrier scheduling and pinning diagnostics, see [my earlier post on Java 21 Virtual Threads scheduling and pinning](/en/posts/java-21-virtual-threads-carrier-pinning-guide/).

Put simply, Virtual Threads make waiting threads cheap, while Coroutines give you structured concurrency to start, cancel, and fail a group of tasks together. Java 21 ships `StructuredTaskScope` as a preview API, which requires enabling `--enable-preview` across build and runtime flags and wasn't something I wanted to depend on in this service. Using Coroutines' `coroutineScope` gave me stable structured concurrency for parallel calls today.

## Comparison and decision guide

| Criteria | Coroutines | Virtual Threads | Combined (Coroutines + VT Dispatcher) |
| :--- | :--- | :--- | :--- |
| Execution layer | Compiler and library | JVM runtime | Both |
| Blocking JDBC calls | Holds thread (needs `Dispatchers.IO`) | Automatic unmount | Runs on VT for automatic unmount |
| Parallel fan-out and cancellation | Structured via `async` and `coroutineScope` | Manual `Executor` and `Future` handling | Handled by Coroutines |
| Code changes required | `suspend` propagates up the call stack | Single property toggle | `suspend` only around parallel sections |
| `ThreadLocal` and MDC | Needs explicit context elements | Preserved per thread | Needs explicit context elements |

```mermaid
flowchart TD
    A["Choose request concurrency model"] --> B{"Parallel calls per request?"}
    B -->|"No"| C["Enable Virtual Threads only"]
    B -->|"Yes"| D{"Using WebFlux and R2DBC?"}
    D -->|"Yes"| E["Use Coroutines alone"]
    D -->|"No"| F["Combine Coroutines with VT Dispatcher"]
```

Knowing **when not to use them** matters just as much. If an endpoint is straightforward CRUD with no parallel fan-out, introducing Coroutines just spreads `suspend` across controllers, services, and repositories for no real gain—enabling Virtual Threads alone is simpler and cleaner. Neither model speeds up CPU-bound work like image resizing, where adding more concurrent tasks only adds context-switching overhead; keep CPU work on `Dispatchers.Default` or a fixed pool sized to your core count. Finally, if a downstream API enforces strict per-second rate limits, letting Virtual Threads open thousands of simultaneous requests will trigger `429` errors or trip circuit breakers, so cap concurrency explicitly with a `Semaphore`.

## Combining both in Spring MVC

When `kotlinx-coroutines-reactor` is on the classpath, Spring MVC adapts `suspend` controller methods into a Reactor `Mono` and executes them through Servlet async support. Inside the parallel fan-out, I wrap `Executors.newVirtualThreadPerTaskExecutor()` with `asCoroutineDispatcher()` so each blocking call runs on its own Virtual Thread. That avoids hitting `Dispatchers.IO`'s default parallelism cap (`max(64, CPU cores)`) when many requests wait on slow JDBC or HTTP calls at once, while `withContext(MDCContext())` snapshots the caller's SLF4J MDC map and restores it across every dispatcher hop.

```kotlin
// build.gradle.kts (excerpt)
extra["kotlin-coroutines.version"] = "1.9.0"

dependencies {
    implementation("org.springframework.boot:spring-boot-starter-web")
    implementation("org.springframework.boot:spring-boot-starter-data-jpa")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-core")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-reactor")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-slf4j")
}
```

```kotlin
// src/main/kotlin/com/example/club/dashboard/DashboardService.kt
package com.example.club.dashboard

import java.util.concurrent.Executors
import kotlinx.coroutines.ExecutorCoroutineDispatcher
import kotlinx.coroutines.async
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.slf4j.MDCContext
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.springframework.beans.factory.DisposableBean
import org.springframework.stereotype.Service
import org.springframework.web.client.RestClient
import org.springframework.web.client.body

data class Dashboard(val profile: MemberProfile, val notices: List<String>, val schedules: List<String>)

@Service
class DashboardService(
    private val memberQueryService: MemberQueryService,
    restClientBuilder: RestClient.Builder,
) : DisposableBean {
    private val restClient = restClientBuilder.baseUrl("https://club-api.example.com").build()
    private val vtDispatcher: ExecutorCoroutineDispatcher =
        Executors.newVirtualThreadPerTaskExecutor().asCoroutineDispatcher()

    suspend fun load(memberId: Long): Dashboard = withTimeout(2_000) {
        withContext(MDCContext()) {
            val profile = async(vtDispatcher) { memberQueryService.findProfile(memberId) }
            val notices = async(vtDispatcher) { fetchList("/notices") }
            val schedules = async(vtDispatcher) { fetchList("/members/$memberId/schedules") }
            Dashboard(profile.await(), notices.await(), schedules.await())
        }
    }

    private fun fetchList(uri: String): List<String> =
        restClient.get().uri(uri).retrieve().body<List<String>>().orEmpty()

    override fun destroy() = vtDispatcher.close()
}
```

```kotlin
// src/main/kotlin/com/example/club/dashboard/DashboardController.kt
package com.example.club.dashboard

import org.springframework.web.bind.annotation.GetMapping
import org.springframework.web.bind.annotation.PathVariable
import org.springframework.web.bind.annotation.RestController

@RestController
class DashboardController(private val dashboardService: DashboardService) {
    @GetMapping("/api/members/{memberId}/dashboard")
    suspend fun dashboard(@PathVariable memberId: Long): Dashboard = dashboardService.load(memberId)
}
```

```kotlin
// src/main/kotlin/com/example/club/dashboard/MemberQueryService.kt
package com.example.club.dashboard

import org.springframework.stereotype.Service
import org.springframework.transaction.annotation.Transactional

data class MemberProfile(val id: Long, val name: String)

@Service
class MemberQueryService(private val memberRepository: MemberRepository) {
    @Transactional(readOnly = true)
    fun findProfile(memberId: Long): MemberProfile {
        val member = memberRepository.findById(memberId).orElseThrow()
        return MemberProfile(requireNotNull(member.id), member.name)
    }
}
```

Notice that `MemberQueryService.findProfile()` stays a plain blocking method rather than becoming `suspend`. Likewise, Spring's synchronous `RestClient` works naturally inside `vtDispatcher` because its blocking socket reads unmount the virtual thread automatically while waiting on the remote API.

Wrapping the entire `withContext(MDCContext())` block in `withTimeout(2_000)` enforces a single end-to-end latency budget across all three downstream calls instead of letting individual client timeouts stack sequentially. All three `async` calls run as children of that scope, so if any call throws an exception or the total runtime crosses the 2-second limit, the sibling tasks cancel right away instead of leaking work in the background. Implementing `DisposableBean` also ensures `vtDispatcher.close()` shuts down the executor cleanly when the Spring context stops. After deploying this setup, dashboard response times dropped from over 600 ms down to the 300 ms range, matching the slowest single downstream call.

## Production pitfalls and checklist

> Warning: Spring's `TransactionSynchronizationManager` binds JPA transactions, JDBC connections, and `EntityManager` instances to `ThreadLocal`. Annotating a `suspend` function with `@Transactional` and switching dispatchers inside it breaks transaction boundaries because the resumed coroutine can land on a different thread with no bound connection. Keep the entire transaction inside a regular blocking function and call that function as a unit from your dispatcher. SLF4J MDC is also `ThreadLocal`, so switching dispatchers without `MDCContext()` drops request IDs from logs; pass any custom `ThreadLocal` values using `ThreadLocal.asContextElement()`. Finally, on Java 21, blocking I/O inside a `synchronized` block pins the carrier thread, so test older JDBC drivers and connection pools with `-Djdk.tracePinnedThreads=full` before rolling out.
{: .prompt-warning }

On the Kotlin side, calling a `suspend` function such as `delay()` inside a `synchronized` block fails to compile, so your own coroutine code rarely triggers carrier pinning. In practice, pinning almost always hides inside third-party Java libraries—such as older JDBC drivers, connection pools, or logging appenders—that your coroutines invoke. Upgrading those libraries or switching internal locks to `ReentrantLock` removes the pinning without changing your coroutine orchestration.

- [ ] Did you check whether `spring.threads.virtual.enabled=true` alone is enough for endpoints without parallel calls?
- [ ] Are parallel tasks grouped inside `coroutineScope` or `withContext` with `async` so failures and timeouts cancel sibling work?
- [ ] Do blocking JDBC and HTTP calls run on a Virtual Thread dispatcher or `Dispatchers.IO` instead of `Dispatchers.Default`?
- [ ] Does `@Transactional` live on a plain blocking method, with all dispatcher switches kept outside the transaction boundary?
- [ ] Did you verify that `MDCContext()` preserves request IDs in logs and that `-Djdk.tracePinnedThreads=full` shows no pinning events?

{% linkpreview "https://docs.spring.io/spring-framework/reference/languages/kotlin/coroutines.html" %}
{% linkpreview "https://docs.oracle.com/en/java/javase/21/core/virtual-threads.html" %}
