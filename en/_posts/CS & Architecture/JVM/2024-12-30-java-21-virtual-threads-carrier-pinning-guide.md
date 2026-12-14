---
title: "Java virtual threads scheduling and pinning from JDK 21 to 25"
description: "How virtual threads schedule on ForkJoinPool carriers, what JEP 491 fixes in JDK 24/25 LTS, what still pins, and how to diagnose them with JFR."
date: 2024-12-30 12:00:00 +0900
tags: [java, concurrency, spring-boot, performance]
alt_url: /posts/java-21-virtual-threads-carrier-pinning-guide/
mermaid: true
---

> Java 21 Virtual Threads (JEP 444) let you scale blocking I/O to tens of thousands of concurrent requests without rewriting synchronous code into reactive chains. This post explains how Carrier Threads and Continuations schedule virtual threads, what JEP 491 fixes in JDK 24 and 25 LTS versus what still pins, and how to diagnose pinning and production pitfalls with JFR and `jcmd`.

> Originally written for **Java 21 LTS (JEP 444)** and **Spring Boot 3.2+**, and updated to cover **JDK 24 / JDK 25 LTS** changes: **JEP 491 (Synchronize Virtual Threads without Pinning)** and **JEP 506 (Scoped Values finalized)**.
{: .prompt-info }

## 1. Why platform threads bottleneck on blocking I/O

In a traditional Spring MVC application running on Tomcat, the thread-per-request model assigns one **Platform Thread** to each incoming HTTP request. Each platform thread maps 1:1 to an OS kernel thread. That design keeps business logic linear and produces complete, readable stack traces when an exception occurs. The downside is cost. Under default JVM settings (`-Xss`), every platform thread reserves roughly 1 MB of native stack memory. As thread counts climb, kernel context switching and CPU cache invalidation grow fast enough that most teams cap `server.tomcat.threads.max` around 200 threads.

That 200-thread ceiling becomes a bottleneck because typical backend services spend most of their time waiting, not computing. A request hits a database query, waits on a downstream payment API, or reads from a remote cache. If an upstream REST call takes 300 ms, 200 OS threads fill up in fractions of a second and sit parked on socket reads. Your container's CPU utilization hovers around 10% to 20%, yet incoming traffic queues up inside Tomcat and starts timing out. By **Little's Law** (`Throughput = Concurrency / Average Latency`), when you can't cut downstream latency any further, raising throughput requires raising concurrency—and 1:1 OS threads hit memory and kernel limits long before the hardware saturates.

Reactive frameworks like Spring WebFlux tried to solve this by running thousands of connections on a small set of non-blocking event-loop threads. That architecture achieves high density, but it forces you to rewrite every layer into asynchronous pipelines (`Mono` and `Flux`), breaks linear stack traces, and leaves blocking JDBC drivers and JPA behind. (If you want to see how kernel-level blocking and non-blocking I/O behave under `epoll`, see [blocking and non-blocking I/O with epoll in Tomcat vs. Netty](/en/posts/blocking-non-blocking-io-epoll-tomcat-vs-netty/).)

**Virtual Threads** take a different route. They are **M:N user-mode threads managed by the JVM**, not the OS kernel. You keep writing ordinary synchronous code with `RestClient`, JDBC, and blocking streams. Whenever a virtual thread blocks on I/O, the JVM detaches it from the OS thread and hands that OS thread to another runnable request. You get reactive-scale I/O concurrency while keeping standard debugging tools and the existing blocking library ecosystem.

## 2. How Carrier Threads and Continuations schedule virtual threads

The OS kernel doesn't know virtual threads exist. Instead, the JVM schedules them on an internal **FIFO-mode `ForkJoinPool`** whose default parallelism (`jdk.virtualThreadScheduler.parallelism`) equals the number of available CPU cores. The platform thread that actually executes bytecode on a core is called a **Carrier Thread**. Rather than allocating a fixed 1 MB OS stack, each virtual thread stores its call stack on the **JVM heap** inside a `Continuation` backed by `StackChunk` objects. A freshly parked virtual thread starts at a few hundred bytes to a few kilobytes and grows or shrinks dynamically with call depth, which is why tens of thousands of them fit comfortably in heap memory.

Execution alternates between two states: **mounting** and **unmounting**. When the scheduler pulls a runnable virtual thread from the queue and assigns it to an idle carrier thread, it **mounts** the virtual thread by restoring its `StackChunk` onto the carrier's execution stack. The moment that code hits a JDK-aware blocking operation—socket I/O, `Thread.sleep()`, `LockSupport.park()`, or `BlockingQueue.take()`—the runtime calls `VirtualThread.park()`. The JVM freezes the `Continuation`, copies the active stack frames back to the heap, **unmounts** the virtual thread from the carrier, and hands socket readiness tracking to an internal `Poller` backed by `epoll` on Linux or `kqueue` on macOS.

```mermaid
flowchart TD
    A["Virtual thread runs (mounted on Carrier)"] --> B["JDK blocking I/O call (VirtualThread.park)"]
    B --> C["Copy StackChunk to heap and unmount"]
    C --> D["Carrier immediately mounts another VT"]
    C -->|"I/O ready (Poller signal)"| E["Re-enqueue in ForkJoinPool and mount"]
```

Once unmounted, the waiting virtual thread holds zero OS threads—it's just a small object graph on the heap. The freed carrier immediately picks up the next virtual thread from the `ForkJoinPool` queue. When the network packet arrives, the `Poller` unparks the waiting virtual thread and submits it back to the scheduler, where any available carrier mounts it and resumes right after the blocking call.

The scheduler also exposes two safety-valve properties: `jdk.virtualThreadScheduler.maxPoolSize` (default `256`) and `jdk.virtualThreadScheduler.minRunnable`. When carriers get temporarily blocked by pinning or `ForkJoinPool.ManagedBlocker`, the pool can spin up extra carrier threads up to `maxPoolSize` to prevent deadlocks. Those compensation threads are still real OS threads, though, so relying on them defeats the purpose of virtual threads. Clean unmounting remains the goal.

## 3. Comparing platform threads, virtual threads, and WebFlux

Choosing a concurrency model comes down to your workload's I/O ratio, your existing codebase, and how your team debugs incidents. The table below compares the three main options on the JVM.

| Dimension | Platform Threads (Spring MVC) | Virtual Threads (JDK 21+) | Reactive (Spring WebFlux) |
| :--- | :--- | :--- | :--- |
| **Thread mapping** | 1:1 OS kernel threads | M:N (`ForkJoinPool` carriers) | Small fixed event-loop pool |
| **Memory and creation cost** | High (~1 MB fixed native stack) | Low (few KB dynamic heap `StackChunk`) | No per-request thread allocation |
| **Blocking I/O behavior** | Holds OS thread until I/O finishes | Auto-unmounts for high concurrency | Blocking stalls the event loop |
| **Code and debugging** | Straightforward synchronous traces | Keeps synchronous code and traces | Async chains, harder trace correlation |
| **Library ecosystem** | Full JDBC, JPA, and blocking SDKs | Works directly with JDBC and JPA | Requires non-blocking drivers (R2DBC) |
| **Best-fit workloads** | Low-concurrency admin APIs, CPU work | I/O-heavy MVC services (DB, REST) | Ultra-high-density streaming, gateways |

Keep Little's Law in mind here: virtual threads **don't make a single request faster**. If a SQL query takes 50 ms on a platform thread, it still takes 50 ms on a virtual thread. What changes is the concurrency ceiling. Instead of queuing requests once 200 threads are busy waiting on sockets, the server keeps accepting and progressing thousands of in-flight I/O operations at once. (If you're writing Kotlin and weighing virtual threads against coroutines, I compared both models in [Kotlin coroutines vs. Java 21 virtual threads](/en/posts/kotlin-coroutines-vs-virtual-threads/).)

Knowing **when not to use virtual threads** matters just as much. First, skip them for **CPU-bound workloads** such as password hashing (BCrypt/Argon2), encryption, video or image transcoding, and heavy in-memory data crunching. Four CPU cores can only execute four threads simultaneously; spawning thousands of virtual threads adds mount/unmount scheduling overhead and heap pressure without speeding up computation. Second, for ultra-high-density API gateways or long-lived SSE/WebSocket proxies that need strict reactive backpressure and zero-copy Netty pipelines, WebFlux or raw Netty still holds an edge.

## 4. Synchronized pinning in Java 21 and the ReentrantLock pattern

On **Java 21 LTS**, the primary operational trap is **carrier pinning**. Normally, a virtual thread unmounts whenever it blocks on I/O. In Java 21, however, if a virtual thread enters a **`synchronized` block (object monitor)** and performs a blocking I/O call while holding that monitor, the JVM can't detach monitor ownership from the underlying carrier thread. Unmounting is blocked, and the carrier stays locked to that virtual thread until the I/O finishes.

Because the carrier pool defaults to your CPU core count, pinning hurts fast. Picture a 4-core container where a payment client wraps an external HTTP call inside a `synchronized` method and the remote server takes 2 seconds to respond. Four concurrent requests pin all four carrier threads. Even completely unrelated endpoints stall until a carrier frees up or `ForkJoinPool` spawns compensation OS threads up to `maxPoolSize`. Under sustained traffic, pinning turns a virtual-threaded service back into an OS-thread bottleneck.

The standard workaround on Java 21 LTS is to **replace `synchronized` blocks that guard I/O or long waits with `java.util.concurrent.locks.ReentrantLock`**. Because `ReentrantLock` builds on `AbstractQueuedSynchronizer` (AQS) and `LockSupport.park()`, virtual threads unmount cleanly both while waiting to acquire the lock and while blocking on I/O inside the critical section. You don't need to rewrite short in-memory `synchronized` blocks that finish in nanoseconds—focus strictly on monitors that wrap network calls, disk I/O, or `Object.wait()`.

In Spring Boot 3.2+, enabling virtual threads for embedded Tomcat request handling and `@Async` tasks takes one configuration property:

```yaml
# src/main/resources/application.yml
spring:
  threads:
    virtual:
      enabled: true
```

When fanning out parallel outbound HTTP calls, skip fixed thread pools and combine `Executors.newVirtualThreadPerTaskExecutor()` with a `ReentrantLock` for shared token refresh and a `Semaphore` to cap downstream concurrency:

```kotlin
// src/main/kotlin/com/example/demo/VirtualThreadClient.kt
package com.example.demo

import java.net.URI
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.time.Duration
import java.util.concurrent.Executors
import java.util.concurrent.Semaphore
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

class VirtualThreadClient {
    private val httpClient = HttpClient.newBuilder()
        .connectTimeout(Duration.ofSeconds(3))
        .build()

    private val cacheLock = ReentrantLock()
    private val tokenCache = mutableMapOf<String, String>()
    private val concurrencyLimit = Semaphore(50)

    fun fetchAll(urls: List<String>): List<String> {
        Executors.newVirtualThreadPerTaskExecutor().use { executor ->
            val futures = urls.map { url ->
                executor.submit<String> {
                    concurrencyLimit.acquire()
                    try {
                        callExternalApi(url)
                    } finally {
                        concurrencyLimit.release()
                    }
                }
            }
            return futures.map { it.get() }
        }
    }

    private fun callExternalApi(url: String): String {
        val token = cacheLock.withLock {
            // ReentrantLock lets the virtual thread unmount cleanly during token I/O
            tokenCache.getOrPut("api") { fetchAccessToken() }
        }
        val request = HttpRequest.newBuilder()
            .uri(URI.create(url))
            .header("Authorization", token)
            .GET()
            .build()
        return httpClient.send(request, HttpResponse.BodyHandlers.ofString()).body()
    }

    private fun fetchAccessToken(): String {
        val req = HttpRequest.newBuilder()
            .uri(URI.create("https://auth.example.com/oauth/token"))
            .POST(HttpRequest.BodyPublishers.noBody())
            .build()
        return httpClient.send(req, HttpResponse.BodyHandlers.ofString()).body()
    }
}
```

## 5. What JEP 491 fixes in JDK 24 and 25 LTS—and what still pins

When Java 21 shipped, the biggest adoption blocker wasn't application code—it was third-party libraries. Older MySQL and PostgreSQL JDBC drivers, legacy HTTP clients, and logging appenders all had `synchronized` blocks wrapping socket reads or file flushes. **JEP 491 (Synchronize Virtual Threads without Pinning)**, delivered in **JDK 24** and included in **JDK 25 LTS**, removes that barrier at the JVM level.

JEP 491 re-engineered the JVM's `ObjectMonitor` implementation so virtual threads can acquire, hold, and release object monitors independently of their carrier threads. On JDK 24 and JDK 25 LTS, a virtual thread unmounts cleanly when it blocks waiting to enter a contended `synchronized` block (`monitorenter`), when it performs blocking I/O while holding a monitor, and when it waits inside `Object.wait()`. You no longer need to rewrite `synchronized` into `ReentrantLock` just to avoid carrier starvation. JEP 491 also removed the `-Djdk.tracePinnedThreads` diagnostic flag that JDK 21 introduced, making JFR the sole built-in pinning tracker going forward.

Even on JDK 24 and 25 LTS, **pinning isn't completely gone**. Whenever the call stack contains frames that the JVM can't safely copy onto a heap `StackChunk`, the virtual thread stays pinned to its carrier. Two cases remain active:

First, **native frames from JNI or the Foreign Function & Memory (FFM) API**. If a virtual thread calls into a C/C++ native library and that native code makes an upcall back into Java that blocks on I/O or a lock, the native C frame sits right in the middle of the stack. The JVM can't relocate native stack frames to the heap, so the carrier stays pinned until the native call returns. Second, **class initialization (`<clinit>`)**. If a virtual thread blocks inside a static initializer or blocks waiting for another thread to finish initializing a class, it pins its carrier for the duration of that wait.

| Pinning scenario | Java 21 LTS (JEP 444) | JDK 24 / JDK 25 LTS (JEP 491) |
| :--- | :--- | :--- |
| **Blocking I/O inside `synchronized`** | **Pins carrier** (switch to `ReentrantLock`) | **Unmounts cleanly** |
| **`synchronized` contention / `Object.wait()`** | **Pins carrier** | **Unmounts cleanly** |
| **Blocking inside JNI / FFM native frames** | **Pins carrier** | **Still pins carrier** |
| **Blocking during class initialization (`<clinit>`)** | **Pins carrier** | **Still pins carrier** |
| **Diagnostic mechanism** | JFR `jdk.VirtualThreadPinned` + `-Djdk.tracePinnedThreads` | JFR `jdk.VirtualThreadPinned` (`tracePinnedThreads` removed) |

In practice, this changes your upgrade calculus. If you're staying on **Java 21 LTS**, auditing your code and upgrading JDBC drivers (such as MySQL Connector/J 9.0+ or recent PostgreSQL JDBC releases) is mandatory. If you're moving to **JDK 25 LTS**, you can skip refactoring `synchronized` purely for pinning and focus your JFR checks on native calls and static initializers.

## 6. Diagnosing pinning and virtual threads with JFR and jcmd

Enabling virtual threads also changes how you inspect a live JVM. A common surprise is running `jstack` or `jcmd <pid> Thread.print` during an incident and seeing none of your request threads. Because an application can hold hundreds of thousands of virtual threads at once, `Thread.print` intentionally omits them to avoid flooding stdout and causing long safepoint pauses.

For pinning diagnostics, **Java Flight Recorder (JFR)** and its `jdk.VirtualThreadPinned` event are the standard tool across JDK 21, 24, and 25 LTS. Under the default JFR configuration, any pinning event lasting 20 ms or longer is recorded with low enough overhead to run during staging load tests or continuous production profiling. On Java 21, `-Djdk.tracePinnedThreads=full` can help during local debugging, but it can cause stdout lock contention or deadlocks under heavy load and no longer exists in JDK 24+. Relying on JFR gives you one consistent workflow across versions.

```bash
# 1. Start a 60-second JFR recording on a live JVM
jcmd <pid> JFR.start name=vt-audit settings=profile duration=60s filename=/tmp/vt-audit.jfr

# 2. Filter pinning events and print exact stack traces
jfr print --events jdk.VirtualThreadPinned /tmp/vt-audit.jfr

# 3. Dump all virtual threads grouped by Executor hierarchy into JSON
jcmd <pid> Thread.dump_to_file -format=json /tmp/vt-threads.json
```

Running `jfr print --events jdk.VirtualThreadPinned` outputs the pinning duration along with the exact frame that held the carrier thread:

```text
jdk.VirtualThreadPinned {
  startTime = 14:22:10.412
  duration = 184 ms
  eventThread = "virtual-4821" (javaThreadId = 5104, virtual)
  stackTrace = [
    java.base/java.lang.VirtualThread.parkOnCarrierThread(boolean, long)
    java.base/java.lang.VirtualThread.park()
    ...
    com.example.legacy.LegacyPaymentClient.charge(LegacyPaymentClient.java:64)
  ]
}
```

Whenever you need a full thread dump, use `jcmd <pid> Thread.dump_to_file`. Writing to a file with `-format=json` groups virtual threads by the `ExecutorService` or `StructuredTaskScope` that created them, so you can pipe the output through `jq` and immediately spot which executor is leaking threads or piling up on a slow downstream dependency.

## 7. ThreadLocal bloat, connection pools, and a production checklist

> Warning: Flipping `spring.threads.virtual.enabled=true` while keeping old thread-pooling, `ThreadLocal` caching, and unguarded database pool habits can trigger heap OOMs or overload downstream services.
{: .prompt-warning }

Three operational pitfalls show up repeatedly in production, even after pinning is solved.

First, **never pool virtual threads**. We pooled platform threads because creating an OS thread was expensive. Creating a virtual thread costs microseconds and a few kilobytes; the right lifecycle is one new virtual thread per task, discarded when the task finishes. If a legacy `ThreadPoolExecutor` of size 50 was secretly acting as a concurrency cap in front of a fragile downstream API, replace that pool with a **`Semaphore(50)`** or a Resilience4j `Bulkhead` instead.

Second, **strip heavy object caches out of `ThreadLocal`**. Caching a 64 KB buffer or XML parser in a `ThreadLocal` consumed roughly 12.8 MB across 200 platform threads. Across 50,000 concurrent virtual threads, that exact same cache consumes `64 KB × 50,000 ≈ 3.2 GB` and triggers an `OutOfMemoryError`. Remove per-thread object pools, and for immutable request metadata like trace IDs or authenticated principals, move to **Scoped Values**. Introduced as a preview in Java 21 and **finalized in JDK 25 LTS (JEP 506)**, `ScopedValue` binds an immutable value to a lexical scope, cleans it up automatically when the scope exits, and shares it safely with child threads in structured concurrency without leaking memory.

```java
// ScopedValue immutable context propagation (finalized in JDK 25 LTS / JEP 506)
private static final ScopedValue<String> REQUEST_ID = ScopedValue.newInstance();

void handleRequest(String reqId) {
    ScopedValue.where(REQUEST_ID, reqId).run(() -> {
        // Readable within this scope and across structured child threads
        log.info("processing request={}", REQUEST_ID.get());
        processOrder();
    }); // Automatically unbound on exit—no ThreadLocal.remove() leak risk
}
```

Third, **virtual threads don't fix a tiny database connection pool**. If Tomcat accepts 5,000 concurrent requests on virtual threads while HikariCP has `maximumPoolSize=10`, 4,990 virtual threads simply pile up waiting on HikariCP and fail with `connectionTimeout`. Inflating the DB pool to hundreds of connections usually makes things worse by thrashing database CPU and lock tables. Keep HikariCP sized to your database's physical capacity, move slow external HTTP calls outside `@Transactional` boundaries, and put explicit `Semaphore` or rate-limit backpressure in front of hot database paths.

Before enabling virtual threads in production, walk through these five checks:

- [ ] Capture a JFR recording (`jdk.VirtualThreadPinned`) under staging load and confirm zero long pinning events across hot paths, JDBC drivers, HTTP clients, and logging appenders.
- [ ] On **Java 21 LTS**, replace `synchronized` blocks wrapping I/O with `ReentrantLock`; on **JDK 25 LTS**, verify no JNI/FFM native calls or static initializers are pinning carriers.
- [ ] Audit `ThreadLocal` fields to eliminate per-thread buffer/parser caches, and plan migration to `ScopedValue` (JDK 25+) for immutable request context.
- [ ] Replace any thread-pool-based concurrency limits with explicit `Semaphore` or rate limiters, and verify HikariCP sizing and transaction boundaries.
- [ ] Update incident runbooks and diagnostic scripts from `jstack` to `jcmd <pid> Thread.dump_to_file -format=json`.

### References

{% linkpreview "https://openjdk.org/jeps/444" %}

{% linkpreview "https://openjdk.org/jeps/491" %}

{% linkpreview "https://openjdk.org/jeps/506" %}

{% linkpreview "https://docs.spring.io/spring-boot/reference/features/spring-application.html" %}
