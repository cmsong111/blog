---
title: "Sizing HikariCP connection pools and diagnosing wait times"
description: "How HikariCP pool sizing works, how to spot pool exhaustion with Micrometer metrics, and why REQUIRES_NEW causes pool deadlocks in Spring Boot."
date: 2023-10-02 10:00:00 +0900
tags: [database, jdbc, spring-boot, performance, monitoring]
alt_url: /posts/hikaricp-connection-pool-sizing/
mermaid: true
---

> Making a connection pool larger sounds like an easy way to speed up a database-backed app, but pushing past what the database can process at once only shifts the queue and increases latency. This post covers the reasoning and limits behind the HikariCP sizing formula, how to diagnose exhaustion with metrics, and how nested `REQUIRES_NEW` transactions cause pool deadlocks.

> Reference versions are Spring Boot 3.1.3, Java 17, HikariCP 5.0.1, and PostgreSQL 15.4. The pool-blocking scenario below illustrates what to reproduce and which Actuator metrics to read.
{: .prompt-info }

## Background

An event registration service can exhaust its pool when many requests arrive together. If a request waits past the default acquisition timeout, HikariCP can report an exception like this:

```text
java.sql.SQLTransientConnectionException: HikariPool-1 - Connection is not available, request timed out after 30000ms.
```

A larger pool can shorten the queue while sending more work to the database. When testing a size change, compare acquisition wait with database throughput and CPU utilization.

## How HikariCP borrows connections

Borrowing a connection in HikariCP follows a fast path before falling back to a wait queue. When a thread calls `getConnection()`, HikariCP first checks a `ThreadLocal` list of connections that the same thread recently returned. If none are free there, it scans the shared list of idle connections. When every connection is busy, the thread blocks in a wait queue until a connection frees up or `connectionTimeout` (30 seconds by default) expires.

```mermaid
flowchart TD
    A["Thread calls getConnection()"] --> B["Check ThreadLocal recent list"]
    B -->|"Hit"| E["Return connection"]
    B -->|"Miss"| C["Scan shared list for idle connection"]
    C --> D{"Idle connection available?"}
    D -->|"Yes"| E["Return connection"]
    D -->|"No"| F["Wait in queue until connectionTimeout"]
```

HikariCP implements this lock-light structure in `ConcurrentBag`. The number of threads waiting in that queue is exposed via `HikariPoolMXBean.getThreadsAwaitingConnection()`, which Micrometer publishes as the `hikaricp.connections.pending` gauge.

The HikariCP wiki's "About Pool Sizing" page suggests this formula as a starting point:

```text
connections = (core_count * 2) + effective_spindle_count
```

Use the database server’s physical core count. When too many queries compete for CPU, context-switching overhead can rise. The spindle term accounts for query work that can run while other queries wait on disk I/O.

This formula has clear limits, though. If your working set fits in RAM, the spindle term approaches zero, and on NVMe or SSD storage the idea of a physical "spindle" barely applies. More importantly, the heuristic is an aggregate starting point for concurrently active database connections. Consider the combined load when several application instances use the same server. I treat the formula as an initial baseline for load testing, not a fixed answer.

## Diagnosing pool symptoms and deadlocks

Before touching pool size, match the symptom to the metrics so you fix the actual bottleneck instead of masking it.

| Symptom | Key metrics | Likely cause | Fix |
| :--- | :--- | :--- | :--- |
| `SQLTransientConnectionException` after 30s | `pending` rises, `active` hits max | Slow queries or long transactions | Tune queries, shrink transaction scope |
| Higher pool size increases latency | DB CPU saturated | Pool exceeds DB throughput | Shrink pool, optimize queries |
| All requests freeze at once | `active` at max, DB shows no running queries | Nested transaction pool deadlock | Recalculate pool size or refactor |
| Active connections stay checked out | `active` and leak logs | Slow use or a suspected leak | Inspect the checkout path |

A nested `REQUIRES_NEW` audit call suspends the outer transaction and borrows a second connection while the outer one stays checked out. If ten outer transactions hold all ten connections, the inner calls wait. When a timeout unwinds one outer transaction and returns its connection, another waiter can proceed. HikariCP records `usage` when the connection comes back. [Spring transaction propagation](https://docs.spring.io/spring-framework/reference/data-access/transaction/declarative/tx-propagation.html) · [HikariCP 5.0.1 pool source](https://github.com/brettwooldridge/HikariCP/blob/HikariCP-5.0.1/src/main/java/com/zaxxer/hikari/pool/HikariPool.java)

The HikariCP wiki gives a formula for the minimum pool size needed to avoid that deadlock:

```text
pool size = Tn x (Cm - 1) + 1
Tn: maximum concurrent threads, Cm: max simultaneous connections held per thread
```

If 8 worker threads can each hold 2 connections at the same time, you need `8 x (2 - 1) + 1 = 9` connections so at least one thread can always finish and release its pair.

**When you should not enlarge the pool**: If your transactions run slow queries or wait on external HTTP calls while holding a database connection, raising `maximumPoolSize` only moves the queue from the app onto the database server. Move external API calls outside `@Transactional`, and replace `REQUIRES_NEW` with the same transaction or an asynchronous domain event whenever possible.

## Configuration and verification

I updated `application.yml` to fail faster, catch leaks early, disable OSIV, and expose Micrometer metrics:

```yaml
# src/main/resources/application.yml
spring:
  datasource:
    hikari:
      maximum-pool-size: 10
      connection-timeout: 3000      # Default 30s delays failure detection
      leak-detection-threshold: 10000
      pool-name: app-pool
  jpa:
    open-in-view: false             # Disable Open EntityManager in View
management:
  endpoints:
    web:
      exposure:
        include: health,metrics
```

With the Actuator metrics endpoint exposed in a test app, query these metrics to inspect the pool state and acquisition time:

```bash
curl -s localhost:8080/actuator/metrics/hikaricp.connections.pending
curl -s localhost:8080/actuator/metrics/hikaricp.connections.active
curl -s localhost:8080/actuator/metrics/hikaricp.connections.acquire
curl -s localhost:8080/actuator/metrics/hikaricp.connections.timeout
```

This is an illustrative service excerpt. To reproduce the wait with a pool of two, ensure both outer transactions execute SQL and hold a connection. Synchronize them at a barrier before entering `REQUIRES_NEW` so neither inner call can borrow a connection early.

```java
// src/main/java/com/example/apply/ApplyService.java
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

On the database side, checking `pg_stat_activity` for sessions stuck in `idle in transaction` shows you where a transaction stays open without executing SQL. If lock waits inside transactions are stretching your connection hold times, see my note on [row locks, gap locks, and deadlock diagnosis](/en/posts/row-lock-gap-lock-deadlock-diagnosis/).

## Production pitfalls and checklist

> Open EntityManager in View keeps the EntityManager open for the web request. Lazy loading during rendering can issue SQL, and JDBC connection lifetime depends on the provider’s handling mode. Budget the sum of pools across old and new instances during rolling deployments. Leave room for other database clients and PostgreSQL’s reserved connection slots. [Spring Boot OSIV](https://docs.spring.io/spring-boot/docs/3.1.3/reference/html/data.html#data.sql.jpa-and-spring-data.open-entity-manager-in-view) · [PostgreSQL connection settings](https://www.postgresql.org/docs/15/runtime-config-connection.html)
{: .prompt-warning }

The workflow that worked best for me is simple: pick a starting size with the formula, verify it under load using HikariCP metrics, and shorten how long each request holds a connection.

- [ ] Does the combined `maximumPoolSize` across all instances—including rolling-deploy overlap—stay safely below the database `max_connections`?
- [ ] Are `hikaricp.connections.pending` and `hikaricp.connections.acquire` visible on your monitoring dashboard?
- [ ] Is `connectionTimeout` shorter than upstream HTTP and gateway timeouts?
- [ ] If any path holds two connections per thread (such as `REQUIRES_NEW`), does the pool satisfy `Tn x (Cm - 1) + 1` or can you remove the nested transaction?
- [ ] Are external API calls and long waits kept outside `@Transactional` boundaries?
