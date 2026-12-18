---
title: "Sizing HikariCP connection pools and diagnosing wait times"
description: "How HikariCP ConcurrentBag borrows connections, why larger pools hurt latency, Java 21/25 virtual threads, and REQUIRES_NEW pool deadlocks."
date: 2023-10-02 10:00:00 +0900
tags: [database, jdbc, spring-boot, performance, monitoring]
alt_url: /posts/hikaricp-connection-pool-sizing/
mermaid: true
---

> Making a connection pool larger sounds like the fastest way to clear request timeouts, but pushing past what the database can execute in parallel only moves the queue and stretches tail latency. This post breaks down HikariCP's `ConcurrentBag` borrow path, the limits of the classic sizing formula, virtual thread behavior on Java 21 and 25, and `REQUIRES_NEW` pool deadlocks backed by local runs.

> All measurements in this post come from local runs on OpenJDK Temurin `21.0.12.1 LTS`, `HikariCP 7.1.0`, and `H2 2.5.252` in-memory JDBC. Notes on Java 24/25 JEP 491, HikariCP 6.3.0–7.1.0 release changes, and Spring Boot 3.4+/4.x settings follow the official JEPs and release notes.
{: .prompt-info }

## Why enlarging the pool can make latency worse

When traffic spikes—think flash sales, event registrations, or batch webhooks arriving together—every slot in the connection pool fills up in milliseconds. Once a request thread waits longer than the 30-second default `connectionTimeout`, the application logs flood with this exception:

```text
java.sql.SQLTransientConnectionException: HikariPool-1 - Connection is not available, request timed out after 30000ms (total=10, active=10, idle=0, waiting=18)
```

The instinctive fix is to bump `maximumPoolSize` from 10 to 50 or 100. For a moment, connection timeout errors drop on the application side. Then the next traffic burst hits: database CPU pins at 100%, simple 20 ms point lookups stall for hundreds of milliseconds, and end-to-end p95 and p99 latency ends up worse than before the change.

Raising the pool size doesn't add database capacity; it only relocates the wait queue. With a small, well-sized pool, excess requests wait in a lightweight JVM queue while active queries finish quickly and hand connections back. When you open dozens of concurrent sessions beyond the database's physical core count, those sessions fight over CPU cores, buffer-pool latches, and storage bandwidth at the same time. The OS scheduler burns cycles context-switching between active workers, CPU L1/L2 cache hit rates drop, and every query slows down together. You should size a connection pool around the concurrency level where the database sustains peak throughput without thrashing—not around peak incoming HTTP requests.

## ConcurrentBag internals and the connection borrow path

HikariCP stays fast under contention because of `ConcurrentBag`, its lock-light internal data structure. Traditional pools often guard checkout and return paths behind a single central queue lock. `ConcurrentBag` avoids that bottleneck by combining a per-thread local cache, atomic compare-and-swap (CAS) state transitions, and a zero-capacity handoff queue.

When application code calls `dataSource.getConnection()`, `HikariPool.getConnection()` delegates to `ConcurrentBag.borrow()`, which checks three layers in order:

```mermaid
flowchart TD
    A["Thread calls getConnection()"] --> B["Check threadList (ThreadLocal)"]
    B -->|"CAS to IN_USE"| E["Return connection"]
    B -->|"Miss"| C["Scan sharedList with CAS"]
    C -->|"Idle entry acquired"| E
    C -->|"All entries busy"| D["Wait on handoffQueue"]
    D -->|"Entry handed off"| E
    D -->|"Timeout expires"| F["SQLTransientConnectionException"]
```

Each component plays a specific role in that borrow path:

- **`threadList` (`ThreadLocal<List<Object>>`)**: Stores references to `PoolEntry` instances that the same worker thread recently returned. In a classic platform thread pool where the same HTTP worker threads repeatedly execute database calls, a thread often reclaims its previous connection without contending with any other thread.
- **`sharedList` (`CopyOnWriteArrayList<T>`)**: Holds every `PoolEntry` managed by the pool. If the thread-local cache misses, the borrower scans `sharedList` for an entry in `STATE_NOT_IN_USE` and claims it via `compareAndSet(STATE_NOT_IN_USE, STATE_IN_USE)`.
- **`handoffQueue` (`SynchronousQueue<T>`)**: When every entry in `sharedList` is busy, the thread increments the `waiters` counter and blocks in `handoffQueue.poll(timeout, NANOSECONDS)`. As soon as another thread closes its connection and invokes `requite()`, HikariCP sees active waiters and passes the entry directly through `handoffQueue.offer()`.
- **Four `BagEntry` states**: Each `PoolEntry` moves atomically across `STATE_NOT_IN_USE` (idle), `STATE_IN_USE` (borrowed), `STATE_RESERVED` (reserved for eviction or validation), and `STATE_REMOVED` (evicted from the pool).

These internals map directly onto the metrics you inspect during an incident. `ConcurrentBag.getWaitingThreadCount()` backs `HikariPoolMXBean.getThreadsAwaitingConnection()`, which Micrometer exposes as the `hikaricp.connections.pending` gauge. Time spent waiting in `borrow()` lands in `hikaricp.connections.acquire`, while time held between checkout and `close()` lands in `hikaricp.connections.usage`. Because HikariCP records `usage` only when a connection returns to the pool, a leaked or deadlocked connection won't show up in `usage` while the outage is happening. Watch `active`, `pending`, and `leakDetectionThreshold` warnings together.

## What the pool sizing formula assumes and where it breaks

The HikariCP wiki's "About Pool Sizing" guide introduces a well-known starting heuristic:

```text
connections = (core_count * 2) + effective_spindle_count
```

Here `core_count` refers to the **database server's physical CPU cores**, not your application server's cores and not hyper-threaded logical threads. Multiplying by two gives the scheduler another runnable query while one session stalls briefly on memory or I/O. The `effective_spindle_count` term comes from spinning-disk eras, representing how many independent disk heads could service I/O in parallel.

In modern production deployments, applying that formula blindly breaks down in three ways:

1. **NVMe storage and high cache hit ratios**: Cloud SSDs and NVMe drives don't have physical spindles, and most OLTP hot sets live inside PostgreSQL `shared_buffers` or the InnoDB buffer pool. When 99% of reads hit RAM, `effective_spindle_count` approaches zero.
2. **Global database budget, not per-instance size**: The formula estimates total active connections **across the entire database server**, not for a single Spring Boot pod. On an 8-core database, the aggregate baseline sits around 16–20 connections. If four API pods, a batch worker, and an admin service share that database, giving each pod a pool of 16 pushes total connections past 80 and defeats the heuristic. Divide the budget per service instance—often 4–5 connections per pod in that topology.
3. **Rolling deployments and reserved slots**: During a Kubernetes rolling update or autoscaling event, old and new replicas run side by side, briefly doubling open connections. Subtract PostgreSQL's `superuser_reserved_connections` (default 3), monitoring agents, and migration jobs from `max_connections` first; otherwise a routine deploy triggers `FATAL: sorry, too many clients already`.

A more direct way to sanity-check pool size under real traffic is Little's Law ($L = \lambda \times W$). Suppose one application instance runs 200 database transactions per second ($\lambda = 200/\text{s}$) and holds a connection for 15 ms on average ($W = 0.015\text{s}$). Average concurrent connections needed is just $200 \times 0.015 = 3$. Even with a 2–3x safety margin for bursts and p95 hold times, a pool of 8–10 connections is plenty. If average hold time creeps up to 150 ms under the same request rate, concurrency jumps to 30. Raising the pool to 30 hides the symptom; fixing the slow query or shrinking the transaction boundary solves the cause.

## Virtual threads on Java 21 and 25 with HikariCP 6.x and 7.x

Turning on `spring.threads.virtual.enabled=true` in Spring Boot 3.4+ or 4.x lets the JVM spawn thousands of virtual threads without running out of OS threads. A common follow-up question is whether you should raise `maximumPoolSize` to match the higher concurrency. You shouldn't.

Virtual threads make blocking I/O cheap inside the JVM, but they don't add a single CPU core or lock slot to your database. In fact, virtual threads remove the implicit concurrency ceiling that a 200-thread Tomcat platform pool used to provide. Thousands of virtual threads can hit `getConnection()` at once. Keeping `maximumPoolSize` small turns the connection pool into a healthy backpressure gate that protects the database from collapsing under burst traffic.

That said, running virtual threads with HikariCP requires paying attention to JDK and library version boundaries:

| Component | Version boundary | Virtual thread behavior and changes |
| :--- | :--- | :--- |
| **OpenJDK Virtual Threads** | Java 21 LTS | Blocking on socket I/O or locks inside a `synchronized` block **pins** the virtual thread to its carrier platform thread, preventing unmount |
| **OpenJDK JEP 491** | Java 24 / Java 25 LTS | Synchronizes virtual threads without pinning carrier threads on monitor entry or `Object.wait`, eliminating `synchronized`-based JDBC driver pinning |
| **HikariCP 6.3.0** | HikariCP 6.x | Adds human-readable duration strings (`10ms`, `20s`, `30m`) for config properties and widens `keepaliveTime` jitter to 20% to smooth idle checks |
| **HikariCP 7.0.1 – 7.1.0** | HikariCP 7.x | PR #2402 fixes unnecessary yield-spin loops in `ConcurrentBag` when virtual threads wait for connections and refines `ReentrantLock`-based synchronization |

`ConcurrentBag`'s `threadList` (`ThreadLocal`) also behaves differently with virtual threads. Platform worker pools reuse the same threads over and over, so thread-local hits stay high. Virtual threads are created per task and discarded afterward, so they rarely reuse a `ThreadLocal` entry and fall through to `sharedList` and `handoffQueue` more often. If you're enabling virtual threads in production, upgrade to HikariCP 7.1.0+ and a current JDBC driver. On Java 21, run load tests with `-Djdk.tracePinnedThreads=short` to verify your JDBC driver isn't pinning carrier threads; moving to Java 24 or 25 LTS removes `synchronized` monitor pinning at the JVM level via JEP 491.

## Nested transaction pool deadlocks and symptom triage

Sometimes an application stalls completely under light load even though the database CPU is idle and `pg_stat_activity` shows no active queries running. If `hikaricp.connections.active` sits pegged at `maximumPoolSize` while `pending` climbs until timeouts fire, look for a **nested transaction pool deadlock (pool locking)**.

The classic culprit in Spring applications is calling a `@Transactional(propagation = Propagation.REQUIRES_NEW)` method—often for audit logs or outbox records—from inside an active `@Transactional` method:

```java
// src/main/java/com/example/apply/ApplyService.java (illustrative excerpt)
@Service
@RequiredArgsConstructor
public class ApplyService {

    private final ApplicationRepository applicationRepository;
    private final AuditService auditService;

    @Transactional
    public void apply(Long eventId, Long memberId) {
        applicationRepository.save(new Application(eventId, memberId)); // Holds connection 1
        auditService.record("APPLY", memberId);                          // Requests connection 2
    }
}

// src/main/java/com/example/apply/AuditService.java
@Service
@RequiredArgsConstructor
public class AuditService {

    private final AuditLogRepository auditLogRepository;

    @Transactional(propagation = Propagation.REQUIRES_NEW)
    public void record(String action, Long memberId) {
        auditLogRepository.save(new AuditLog(action, memberId));
    }
}
```

`REQUIRES_NEW` suspends the outer transaction and starts an independent one, which means the outer transaction keeps holding its JDBC connection while the inner transaction borrows a second connection from the same pool. If your pool size is `N` and `N` concurrent threads each grab an outer connection before reaching `REQUIRES_NEW`, every thread holds one connection and blocks waiting for a second one that nobody can release. Progress halts until `connectionTimeout` kills a request and forces its outer connection back into the pool.

The HikariCP wiki states the minimum pool size needed to avoid pool locking:

```text
pool size = Tn * (Cm - 1) + 1
```

`Tn` is the maximum number of concurrent threads that can enter the nested path, and `Cm` is the maximum number of connections a single thread holds simultaneously. If 8 threads can each hold 2 connections at once, you need at least `8 * (2 - 1) + 1 = 9` connections so at least one thread can acquire its second connection, finish, and unwind the queue.

Before editing `maximumPoolSize` during an outage, match the observed symptom to the metrics:

| Observed symptom | Key metrics (`HikariCP` / DB) | Likely root cause | First action |
| :--- | :--- | :--- | :--- |
| `SQLTransientConnectionException` after `connectionTimeout` | `active` at max, `pending` climbing, `usage` high | Slow queries, long transactions, or lock waits | Tune slow queries, shrink transaction scope |
| Enlarging the pool makes API latency worse | DB CPU at 90–100%, higher `active` | Pool exceeds DB concurrent execution capacity | Shrink pool, offload reads, optimize queries |
| All requests freeze while DB sits idle | `active` at max, `pending` spikes, no running SQL | Nested connection deadlock (`REQUIRES_NEW`) | Remove nested tx or size for `Tn * (Cm - 1) + 1` |
| `active` never drops after traffic subsides | Flat high `active`, `leakDetectionThreshold` logs | Missing `close()` on manual checkout or hung call | Audit `try-with-resources`, inspect leak stack trace |
| Wait times and timeouts spike after enabling virtual threads | `active` at max, `pending` jumps to dozens/hundreds | Unbounded concurrent callers hitting narrow pool | Keep pool small, add concurrency limits, cut hold time |

**When you shouldn't enlarge the pool**: If a `@Transactional` method waits on an external payment gateway, an LLM API, or a slow row lock in the database, adding more connections only widens the blast radius. Move network I/O outside transaction boundaries, and replace `REQUIRES_NEW` audit writes with either the same transaction or an asynchronous handler triggered via `@TransactionalEventListener(phase = AFTER_COMMIT)`. If database row lock waits are stretching connection hold times, see my walkthrough on [diagnosing deadlocks with InnoDB gap and next-key locks](/en/posts/row-lock-gap-lock-deadlock-diagnosis/).

## Reproducing acquire wait times and pool deadlocks on Java 21 and HikariCP 7.1.0

To observe these behaviors directly rather than relying on theory alone, I ran three controlled scenarios on `OpenJDK Temurin 21.0.12.1 LTS`, `HikariCP 7.1.0`, and `H2 2.5.252` in-memory JDBC.

### 1) Pool size vs. acquire wait time and timeout

Twelve concurrent threads borrowed a connection simultaneously, ran `SELECT 1`, held the connection for 250 ms, and closed it. I varied `maximumPoolSize` across 2, 4, and 8 while sampling `HikariPoolMXBean` every 10 ms to capture peak waiting threads and acquisition latency percentiles.

```java
// Excerpt from HikariExperiments.java (Java 21.0.12.1, HikariCP 7.1.0, H2 2.5.252)
HikariConfig config = new HikariConfig();
config.setPoolName("Wait-Pool-" + poolSize);
config.setJdbcUrl("jdbc:h2:mem:Wait-Pool-" + poolSize + ";DB_CLOSE_DELAY=-1");
config.setMaximumPoolSize(poolSize);
config.setMinimumIdle(poolSize);
config.setConnectionTimeout(timeoutMs);

// Inside each worker thread
long reqStart = System.nanoTime();
try (Connection conn = ds.getConnection()) {
    long waitMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - reqStart);
    acquireWaitsMs.add(waitMs);
    try (PreparedStatement ps = conn.prepareStatement("SELECT 1");
         ResultSet rs = ps.executeQuery()) {
        rs.next();
    }
    Thread.sleep(250); // Simulated fixed work duration
}
```

Here is the raw output from the run:

```text
[Wait poolSize=2, threads=12, work=250ms, timeout=1000ms] elapsed=1039ms | ok=8, timeout=4 | peakActive=2, peakAwaiting=10 | acquireWait(ms) p50=517, p95=1020, max=1020
  Sample exception: SQLTransientConnectionException: Wait-Pool-2 - Connection is not available, request timed out after 1011ms (total=2, active=2, idle=0, waiting=1)
[Wait poolSize=2, threads=12, work=250ms, timeout=1500ms] elapsed=1552ms | ok=12, timeout=0 | peakActive=2, peakAwaiting=10 | acquireWait(ms) p50=515, p95=1292, max=1292
[Wait poolSize=4, threads=12, work=250ms, timeout=1500ms] elapsed=780ms  | ok=12, timeout=0 | peakActive=4, peakAwaiting=8  | acquireWait(ms) p50=260, p95=519, max=519
[Wait poolSize=8, threads=12, work=250ms, timeout=1500ms] elapsed=514ms  | ok=12, timeout=0 | peakActive=8, peakAwaiting=4  | acquireWait(ms) p50=0, p95=259, max=259
```

With `poolSize=2` and `timeout=1000ms`, 12 tasks need six 250 ms waves (~1500 ms total), so the last four threads cross the 1000 ms ceiling and fail with `SQLTransientConnectionException`. Raising `timeout` to 1500 ms and stepping `poolSize` from 2 to 4 to 8 drops `peakAwaiting` from `10 -> 8 -> 4` and cuts median acquire wait (`p50`) from `515 ms -> 260 ms -> 0 ms`.

```mermaid
xychart-beta
    title "Acquire Wait p50 by Pool Size (12 threads x 250ms, timeout=1500ms)"
    x-axis ["pool=2", "pool=4", "pool=8"]
    y-axis "Acquire Wait p50 (ms)" 0 --> 600
    bar [515, 260, 0]
```

> This benchmark isolates queueing delay using H2 in-memory JDBC and a fixed `Thread.sleep(250)`, so there is no database CPU contention. On a real database server, query execution time itself increases once active sessions exceed core capacity, which is why blindly enlarging the pool eventually makes total latency worse.
{: .prompt-info }

### 2) Reproducing nested connection deadlock and verifying `Tn * (Cm - 1) + 1`

Next, I modeled the `REQUIRES_NEW` pattern with `Tn=2` threads and `Cm=2` connections per thread. A `CyclicBarrier(2)` forces both threads to hold their outer connection before either thread requests its inner connection:

```java
// Excerpt from HikariExperiments.java — deterministic nested connection deadlock
CyclicBarrier barrier = new CyclicBarrier(threads); // threads = 2
try (Connection outer = ds.getConnection()) {
    logs.add("Thread-" + id + " acquired outer connection");
    barrier.await(5, TimeUnit.SECONDS);
    try (Connection inner = ds.getConnection()) { // Mirrors REQUIRES_NEW checkout
        logs.add("Thread-" + id + " acquired inner connection -> OK");
        Thread.sleep(50);
        succeeded.incrementAndGet();
    }
}
```

Comparing `maximumPoolSize=2` against `maximumPoolSize=3` (`2 * (2 - 1) + 1`) produces a clean contrast:

```text
[Nested poolSize=2, Tn=2, Cm=2, timeout=1500ms] elapsed=1516ms | ok=0, timeout=2
  Thread-1 acquired outer connection
  Thread-2 acquired outer connection
  Thread-2 FAILED: SQLTransientConnectionException: Nested-Pool-2 - Connection is not available, request timed out after 1510ms (total=2, active=2, idle=0, waiting=0)
  Thread-1 FAILED: SQLTransientConnectionException: Nested-Pool-2 - Connection is not available, request timed out after 1510ms (total=2, active=2, idle=0, waiting=0)
[Nested poolSize=3, Tn=2, Cm=2, timeout=1500ms] elapsed=150ms | ok=2, timeout=0
  Thread-1 acquired outer connection
  Thread-2 acquired outer connection
  Thread-2 acquired inner connection -> OK
  Thread-1 acquired inner connection -> OK
```

![Terminal output showing HikariCP 7.1.0 nested connection deadlock at poolSize=2 timing out after 1510ms versus succeeding in 150ms at poolSize=3](/assets/images/2026-12-16/hikaricp-pool-deadlock.png)
_Figure 1. OpenJDK 21.0.12.1 + HikariCP 7.1.0 run with Tn=2, Cm=2: poolSize=2 deadlocks until the 1510 ms timeout, while poolSize=3 (Tn*(Cm-1)+1) finishes in 150 ms._

With `poolSize=2`, both threads hold one connection and time out after `1510 ms` with zero completions. Adding a single slot (`poolSize=3`) lets `Thread-2` borrow the third connection, complete its 50 ms inner work, and release both connections so `Thread-1` finishes immediately—cutting total runtime to `150 ms`.

### 3) 32 virtual threads hitting a 4-connection pool

Finally, I launched 32 concurrent virtual threads via `Executors.newVirtualThreadPerTaskExecutor()` against a pool of `maximumPoolSize=4` with 250 ms work per task:

```text
[VThread vThreads=32, poolSize=4, work=250ms, timeout=1500ms] elapsed=1689ms | ok=24, timeout=8 | peakActive=4, peakAwaiting=30 | acquireWait(ms) p50=852, p95=1507, max=1508
  Sample exception: SQLTransientConnectionException: VThread-Pool-4-T1500 - Connection is not available, request timed out after 1509ms (total=4, active=4, idle=0, waiting=6)
[VThread vThreads=32, poolSize=4, work=250ms, timeout=5000ms] elapsed=2197ms | ok=32, timeout=0 | peakActive=4, peakAwaiting=30 | acquireWait(ms) p50=853, p95=1847, max=1884
```

Even with 32 virtual threads running, `peakActive` stays capped at 4 and the remaining callers queue up (`peakAwaiting=30`). Processing 32 tasks across 4 connections takes eight 250 ms waves (~2000 ms minimum), so a `1500 ms` timeout rejects the last 8 tasks while a `5000 ms` timeout lets all 32 finish in `2197 ms`. Virtual threads keep waiting cheap, but `maximumPoolSize` still sets the hard concurrency limit toward the database.

In a Spring Boot 3.4+ / 4.x service, pair a fixed-size pool with fast failure detection, leak warnings, OSIV disabled, and Actuator metrics:

```yaml
# src/main/resources/application.yml (Spring Boot 3.4+ / 4.x)
spring:
  datasource:
    hikari:
      pool-name: app-pool
      maximum-pool-size: 10
      minimum-idle: 10               # Fixed-size pool avoids connection creation spikes
      connection-timeout: 3000       # Fail fast before upstream gateway timeouts expire
      max-lifetime: 1740000          # 30–60s shorter than DB wait_timeout (e.g., 1800s)
      keepalive-time: 300000         # Prevent firewall/LB idle drops (< maxLifetime)
      leak-detection-threshold: 10000
  jpa:
    open-in-view: false
management:
  endpoints:
    web:
      exposure:
        include: health,metrics,prometheus
```

```bash
curl -s localhost:8080/actuator/metrics/hikaricp.connections.active
curl -s localhost:8080/actuator/metrics/hikaricp.connections.pending
curl -s localhost:8080/actuator/metrics/hikaricp.connections.acquire
curl -s localhost:8080/actuator/metrics/hikaricp.connections.timeout
```

## Production pitfalls and pool sizing checklist

Even after you size the pool and wire up dashboards, a few configuration mismatches quietly drain connections in production.

> **Production pitfall**: Spring Boot JPA enables `open-in-view: true` (OSIV) by default, keeping the `EntityManager` and persistence context open until HTTP response serialization finishes. Lazy loading in controllers or external HTTP calls made outside service transactions can hold connections far longer than expected; disable OSIV (`open-in-view: false`) on high-traffic APIs and fetch what you need inside the service layer. Also check `maxLifetime`: if it exceeds your database `wait_timeout` or a NAT/load-balancer idle TCP timeout, HikariCP hands out dead sockets and logs recurring `Connection is closed` errors.
{: .prompt-warning }

On PostgreSQL, check `pg_stat_activity` for sessions stuck in `state = 'idle in transaction'`. An open transaction waiting on an upstream HTTP call or swallowed exception holds both a pool slot and an MVCC snapshot, blocking autovacuum cleanup at the same time. Setting `idle_in_transaction_session_timeout` to 10–30 seconds on the database side gives you a hard safety net against abandoned transactions.

Before shipping HikariCP changes to production, run through these five checks:

- [ ] Does the sum of `maximumPoolSize` across every pod—including rolling-deploy overlap—stay comfortably below database `max_connections` minus reserved admin and batch slots?
- [ ] Are `hikaricp.connections.pending`, `hikaricp.connections.acquire`, and `hikaricp.connections.timeout` graphed and alerted together?
- [ ] Is `connectionTimeout` shorter than upstream API gateway and client HTTP timeouts so failures don't trigger retry storms?
- [ ] Is `maxLifetime` at least 30–60 seconds shorter than both database `wait_timeout` and intermediate firewall or load-balancer idle timeouts?
- [ ] Are external API calls kept outside `@Transactional`, and have nested paths like `REQUIRES_NEW` either been removed or sized to satisfy `Tn * (Cm - 1) + 1`?

### References

{% linkpreview "https://github.com/brettwooldridge/HikariCP/wiki/About-Pool-Sizing" %}

{% linkpreview "https://github.com/brettwooldridge/HikariCP/wiki/Down-the-Rabbit-Hole" %}

{% linkpreview "https://docs.spring.io/spring-framework/reference/data-access/transaction/declarative/tx-propagation.html" %}
