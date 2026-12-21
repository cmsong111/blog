---
title: "Routing readOnly JPA transactions to a PostgreSQL replica"
description: "Why readOnly JPA transactions leak to Primary in Spring Boot 4.0, how LazyConnectionDataSourceProxy fixes routing, and how replication lag breaks reads."
date: 2026-03-02 10:00:00 +0900
tags: [jpa, spring-boot, postgresql, transaction, database]
alt_url: /posts/readonly-transaction-replica-routing/
mermaid: true
---

> I wired up `@Transactional(readOnly = true)` routing to offload read traffic to a PostgreSQL replica, only to watch monitoring show almost every query still hitting Primary. This post reproduces why routing leaks to Primary, compares two ways to fix it with `LazyConnectionDataSourceProxy`, and measures both replication lag failures and what `readOnly` actually changes inside Hibernate.

> Tested on **Spring Boot 4.0.3, Hibernate ORM 7.2.4.Final, Kotlin 2.2.21, JDK 21, and PostgreSQL 18.1 (1 Primary + 1 async streaming replica built with `pg_basebackup -R`)**. I ran Primary (`172.19.0.2`) and Replica (`172.19.0.3`) in Docker containers on a 12-core, 32GB RAM machine (Windows with Docker Desktop/WSL2).
{: .prompt-info }

## The problem

In read-heavy services, adding a PostgreSQL streaming replica and routing `@Transactional(readOnly = true)` methods to it is a standard way to take CPU and I/O pressure off Primary. I started with the classic `AbstractRoutingDataSource` snippet that checks `TransactionSynchronizationManager.isCurrentTransactionReadOnly()` and returns either `"replica"` or `"primary"`:

```kotlin
// src/main/kotlin/lab/DataSourceConfig.kt
class ReplicationRoutingDataSource : AbstractRoutingDataSource() {
    override fun determineCurrentLookupKey(): Any {
        val readOnly = TransactionSynchronizationManager.isCurrentTransactionReadOnly()
        return if (readOnly) "replica" else "primary"
    }
}
```

The deceptive part of this bug is that **nothing fails**. Primary happily answers read queries, every unit and integration test stays green, and the application looks healthy until you check replica pool metrics or query the database node identity directly. To verify which PostgreSQL node actually handled each transaction, I ran `select pg_is_in_recovery(), inet_server_addr()` inside both a read-only and a read-write transaction. A hot-standby streaming replica always reports `pg_is_in_recovery() = true` and responds from its own container address (`172.19.0.3`). Here is what came back:

```text
readOnly tx  -> Where(txReadOnly=true,  inRecovery=false, serverAddr=172.19.0.2/32)
readWrite tx -> Where(txReadOnly=false, inRecovery=false, serverAddr=172.19.0.2/32)
```

Inside the service method body, Spring confirmed `txReadOnly=true`, yet the database connection still reported `inRecovery=false` and pointed straight at Primary (`172.19.0.2`). Every read-only transaction was silently leaking to Primary.

## Why routing leaks to Primary

The bug comes down to execution order inside `AbstractPlatformTransactionManager.startTransaction()`. Spring invokes `doBegin()` first and only calls `prepareSynchronization()` afterward. When `JpaTransactionManager.doBegin()` starts a transaction, it delegates to `HibernateJpaDialect.beginTransaction()`, which immediately fetches a JDBC connection from the `DataSource` so it can call `connection.setReadOnly(true)` and disable auto-commit. That eager `getConnection()` call triggers `determineCurrentLookupKey()` before the transaction metadata is bound to thread-local storage.

The catch is that Spring doesn't populate `TransactionSynchronizationManager`'s `readOnly` flag until `prepareSynchronization()` runs—**after** `doBegin()` returns. At the moment `AbstractRoutingDataSource` asks whether the transaction is read-only, the thread-local flag is still `false`, so every transaction falls back to `"primary"`. Even worse, once Hibernate binds that Primary connection to the `EntityManager` for the lifetime of the transaction, subsequent queries inside the same transaction stay pinned to Primary.

```mermaid
sequenceDiagram
    participant TM as JpaTransactionManager
    participant R as RoutingDataSource
    participant S as SyncManager
    TM->>R: getConnection() inside doBegin
    R->>S: isCurrentTransactionReadOnly()
    S-->>R: false (not set yet)
    R-->>TM: Primary connection
    TM->>S: prepareSynchronization(readOnly=true)
```

Wrapping the routing data source in `LazyConnectionDataSourceProxy` fixes the order. Instead of grabbing a real connection during `doBegin()`, the proxy returns a lightweight handle that merely records `setReadOnly` and `setAutoCommit` calls. It waits until the first SQL statement actually executes to acquire the physical connection and replay those settings. By then, `prepareSynchronization()` has already finished, so `isCurrentTransactionReadOnly()` returns `true` and routing picks the replica.

Since Spring Framework 6.1.2, `LazyConnectionDataSourceProxy` also provides `setReadOnlyDataSource(...)`, letting you route read-only transactions without writing a custom `AbstractRoutingDataSource` subclass at all. If you only have one Primary and one Replica (or a single read endpoint behind a load balancer), `setReadOnlyDataSource` removes boilerplate completely. Keep `AbstractRoutingDataSource` when you need custom lookup keys—such as round-robin across multiple replicas, tenant-based routing, or an explicit annotation to force Primary inside a read-only flow.

## Fixing connection acquisition order

Here is the minimal configuration comparing both proxy setups.

```kotlin
// build.gradle.kts
dependencies {
    implementation("org.springframework.boot:spring-boot-starter-data-jpa")
    implementation("org.jetbrains.kotlin:kotlin-reflect")
    runtimeOnly("org.postgresql:postgresql")
}
```

```yaml
# src/main/resources/application.yml
app:
  datasource:
    primary:
      jdbc-url: jdbc:postgresql://localhost:15444/lab
      username: lab
      password: ${DB_PASSWORD}
    replica:
      jdbc-url: jdbc:postgresql://localhost:15445/lab
      username: lab
      password: ${DB_PASSWORD}
```

```kotlin
// src/main/kotlin/lab/DataSourceConfig.kt
package lab

import com.zaxxer.hikari.HikariDataSource
import org.springframework.boot.context.properties.ConfigurationProperties
import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Configuration
import org.springframework.context.annotation.Primary
import org.springframework.jdbc.datasource.LazyConnectionDataSourceProxy
import javax.sql.DataSource

@Configuration
class DataSourceConfig {

    @Bean
    @ConfigurationProperties("app.datasource.primary")
    fun primaryDataSource() = HikariDataSource().apply { poolName = "primary" }

    @Bean
    @ConfigurationProperties("app.datasource.replica")
    fun replicaDataSource() = HikariDataSource().apply { poolName = "replica" }

    @Bean
    @Primary
    fun dataSource(primaryDataSource: DataSource, replicaDataSource: DataSource): DataSource {
        val routing = ReplicationRoutingDataSource().apply {
            setTargetDataSources(mapOf<Any, Any>("primary" to primaryDataSource, "replica" to replicaDataSource))
            setDefaultTargetDataSource(primaryDataSource)
            afterPropertiesSet()
        }
        // Defer physical connection acquisition until the first SQL statement runs
        return LazyConnectionDataSourceProxy(routing)
        // Spring Framework 6.1.2+ alternative without a routing class:
        // LazyConnectionDataSourceProxy(primaryDataSource).apply { setReadOnlyDataSource(replicaDataSource) }
    }
}
```

Running the same service method against all three configurations confirmed the fix. One configuration detail worth checking alongside `LazyConnectionDataSourceProxy` is `spring.jpa.open-in-view: false`. When Open Session in View is enabled, a view or serializer executing a lazy query outside a `@Transactional` boundary acquires a connection with `isCurrentTransactionReadOnly() == false`, sending those reads back to Primary even after your routing proxy is fixed.

| Configuration | `readOnly` transaction target | `readWrite` transaction target |
| :--- | :--- | :--- |
| Routing data source only | Primary (`inRecovery=false`) | Primary (`172.19.0.2`) |
| `LazyConnectionDataSourceProxy` + routing | Replica (`172.19.0.3`, `inRecovery=true`) | Primary (`172.19.0.2`) |
| `LazyConnectionDataSourceProxy#setReadOnlyDataSource` | Replica (`172.19.0.3`, `inRecovery=true`) | Primary (`172.19.0.2`) |

## Replication lag and Hibernate readOnly behavior

Once read traffic actually reached the replica, a second issue surfaced immediately: **read-after-write inconsistency**. I ran a loop 1,000 times that saved a new member in a write transaction, committed, and immediately queried that ID in a `readOnly` transaction. Even though `pg_stat_replication.replay_lag` hovered around just 0.8ms on my local Docker network, the replica missed the freshly committed row **467, 444, and 429 times** across three runs (a 44.4% median miss rate). When I set `recovery_min_apply_delay = '100ms'` on the replica to simulate real network or load lag, all 1,000 reads missed.

```mermaid
xychart-beta
    title "Immediate read-after-write miss rate on replica (%, median of 1,000 runs)"
    x-axis ["Natural lag (~0.8ms replay_lag)", "recovery_min_apply_delay = 100ms"]
    y-axis "missing (%)" 0 --> 100
    bar [44.4, 100]
```

I also verified what `@Transactional(readOnly = true)` changes inside Hibernate 7.2 regardless of whether routing is enabled. All three data source setups behaved identically:

| Behavior | `readOnly` transaction | `readWrite` transaction |
| :--- | :--- | :--- |
| `session.hibernateFlushMode` | `MANUAL` | `AUTO` |
| `session.isDefaultReadOnly` / entity read-only | `true` / `true` | `false` / `false` |
| Mutating an entity field then committing | 0 `UPDATE` statements, value unchanged | 1 `UPDATE` statement, value persisted |
| Calling `save` on a new entity | `cannot execute INSERT in a read-only transaction` | Succeeds |

To check the memory and latency impact of skipping dirty checking, I loaded 100,000 entities from the same Primary node under both transaction modes. A `readOnly` transaction allocated **50.1MB** versus **55.1MB** for `readWrite`, because Hibernate skips creating dirty-checking snapshots for read-only entities. Median latency was 64.8ms vs. 64.3ms—well within measurement noise. In practice, `readOnly` pays off mainly by blocking accidental writes and trimming heap overhead, not by magically speeding up queries.

## Choosing when to route and checklist

| Scenario | Recommended routing |
| :--- | :--- |
| Lists, feeds, and analytics tolerating a few seconds of staleness | `readOnly` → Replica |
| Post-submit confirmation or redirect screens reading newly written data | Read inside the write transaction, or force Primary |
| Payments, inventory, and balance checks needing linearizable reads | Always Primary |
| Single-node database | Skip routing; still use `readOnly` for safety and memory |

**When not to use read/write routing**: If you don't have a replica or Primary CPU and I/O aren't under pressure, routing only adds failure modes. And if most of your user flows write a record and immediately read it back, sub-millisecond replication lag is enough to break nearly half of those reads. Keep in mind that routing also means maintaining two separate HikariCP pools—if you need to size both pools without exhausting PostgreSQL connections, see [HikariCP connection pool sizing and connection wait analysis](/en/posts/hikaricp-connection-pool-sizing/).

> Watch out for nested transactions and propagation: if a class is annotated with `@Transactional(readOnly = true)` and a write method overrides it with `@Transactional`, any internal `readOnly` method it calls joins the outer `REQUIRED` transaction and stays on Primary. The reverse is worse—calling a write method from inside an already-open `readOnly` transaction reuses the replica connection and fails with `cannot execute INSERT in a read-only transaction`. The outermost transaction always decides the route.
{: .prompt-warning }

- [ ] Wrap your routing `DataSource` with `LazyConnectionDataSourceProxy` (or use `setReadOnlyDataSource`).
- [ ] Add an integration test asserting `pg_is_in_recovery()` or `inet_server_addr()` for both transaction modes.
- [ ] Audit read-after-write flows and pin them to Primary.
- [ ] Monitor `pg_stat_replication.replay_lag` and define an acceptable lag threshold for alerts.
- [ ] Make "outermost transaction decides routing" part of your team's code review checklist.

## References

{% linkpreview "https://docs.spring.io/spring-framework/docs/current/javadoc-api/org/springframework/jdbc/datasource/LazyConnectionDataSourceProxy.html" %}

{% linkpreview "https://www.postgresql.org/docs/current/warm-standby.html" %}
