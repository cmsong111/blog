---
title: "JDBC 4.x DataSource pooling and transaction boundaries"
description: "Explore JSR-221 JDBC 4.x driver SPI loading, HikariCP pooling, Savepoint, PreparedStatement caching, LazyConnectionDataSourceProxy, and REQUIRES_NEW deadlocks."
date: 2026-11-13 09:00:00 +0900
tags: [java, jsr, jdbc, database, transaction]
alt_url: /posts/jsr-221-jdbc-datasource-and-transaction-boundary/
mermaid: true
---

> Every JPA repository, MyBatis mapper, and `JdbcClient` call runs on top of **JSR-221 (JDBC 4.x)**. This post traces driver SPI discovery, HikariCP pooling, `Savepoint` boundaries, `PreparedStatement` caching, `LazyConnectionDataSourceProxy` routing, and `REQUIRES_NEW` pool deadlocks from a production debugging angle.

> All examples and API references target **Java 21, JDBC 4.3, HikariCP 6.x, and Spring Framework 6.x**.
{: .prompt-info }

## 1. JSR-221 JDBC 4.x architecture beneath persistence frameworks

Most backend teams spend their day inside Spring Data JPA, Hibernate, MyBatis, or `JdbcClient`. When you work at that level, you rarely write a `java.sql.Connection` or `PreparedStatement` call by hand. Yet a large share of production database incidents originate in the JDBC layer underneath. Requests stalling for 30 seconds on an exhausted pool, batch jobs throwing `OutOfMemoryError` while loading large tables, and read-only transactions still hitting the primary database all trace back to how JDBC manages connections and transaction boundaries.

**JSR-221 (JDBC 4.x)** defines a vendor-neutral bridge in `java.sql` and `javax.sql`. Application code and persistence frameworks call those standard interfaces, while vendor JARs for PostgreSQL, MySQL, Oracle, or H2 translate each call into TCP packets and database-specific wire protocols. You don't rewrite business logic when you swap databases, because the contract stays fixed at the interface boundary.

Writing raw JDBC across an entire service creates heavy boilerplate: manual SQL strings, `ResultSet` column extraction, checked `SQLException` handling, and explicit resource cleanup. Teams adopt JPA or MyBatis to trade that low-level control for domain modeling speed. Still, as covered in [JSR-338 JPA and JSR-907 JTA transactions](/en/posts/jsr-338-jpa-and-jsr-907-jta-transactions/), every dirty entity flushed from a persistence context ends up borrowing a `Connection` from a `DataSource` and executing SQL through a `PreparedStatement`.

| Standard interface | Package | Role in production systems |
| :--- | :--- | :--- |
| `Driver` | `java.sql` | Parses the JDBC URL and opens a physical session over the vendor protocol |
| `DataSource` | `javax.sql` | Injectable connection factory implemented by pools like HikariCP and routing proxies |
| `Connection` | `java.sql` | Represents a database session and controls `autoCommit`, isolation, `commit`, and `rollback` |
| `Savepoint` | `java.sql` | Marks a partial rollback point inside a single physical transaction |
| `PreparedStatement` | `java.sql` | Sends parameterized SQL (`?`) to block literal injection and reuse query plans |
| `ResultSet` | `java.sql` | Iterates over returned rows through a cursor and maps SQL types to Java types |

```mermaid
flowchart TD
    APP["Application Service (@Transactional)"] --> ORM["JPA / MyBatis / JdbcClient"]
    ORM -->|"DataSourceUtils.getConnection()"| DS["DataSource (Proxy / HikariCP)"]
    DS -->|"Borrow / return logical connection"| CONN["Connection & PreparedStatement"]
    CONN -->|"JDBC 4.x standard API"| DRV["Vendor Driver (PostgreSQL / MySQL)"]
    DRV -->|"TCP / Wire Protocol"| DB["RDBMS"]
```

Keeping this stack in mind cuts debugging time. When a repository call times out, you can separate three distinct failure points immediately: waiting for a free pool slot inside `DataSource.getConnection()`, waiting on query execution inside `PreparedStatement`, or waiting on row locks during `Connection.commit()`.

---

## 2. DriverManager SPI discovery versus DataSource pooling

Before JDBC 4.0, Java applications had to call `Class.forName("com.mysql.cj.jdbc.Driver")` before opening a connection. Forcing the JVM to load the class triggered its `static` initializer block, which called `DriverManager.registerDriver()` to register the implementation.

**JSR-221 (JDBC 4.0)** replaced that boilerplate with the standard Java **SPI (`java.util.ServiceLoader`)**. On the first `DriverManager.getConnection(url, user, password)` call, `DriverManager.ensureDriversInitialized()` runs `ServiceLoader.load(Driver.class)`. The loader scans every JAR on the classpath for `META-INF/services/java.sql.Driver`, instantiates each listed driver class, and lets its static registration hook complete automatically.

```text
# Path inside postgresql-42.7.x.jar
# META-INF/services/java.sql.Driver
org.postgresql.Driver
```

When a service fails at startup with `java.sql.SQLException: No suitable driver found for jdbc:...`, check three causes in order. First, verify the driver JAR is actually present on the runtime classpath, not just in `compileOnly`. Second, check the JDBC URL prefix—a typo like `jdbc:postgres://` instead of `jdbc:postgresql://` makes every registered driver return `false` from `acceptsURL()`. Third, inspect fat or shaded JAR builds. Both Gradle Shadow and Maven Shade can overwrite `META-INF/services/java.sql.Driver` when packaging multiple drivers unless you enable service file merging (`mergeServiceFiles()` or `ServicesResourceTransformer`).

Even with automatic driver loading, you shouldn't call `DriverManager` directly in a server process. Every `DriverManager.getConnection()` call runs a fresh TCP handshake, TLS negotiation, database authentication, and backend session allocation, then tears down the socket on `close()`. Under concurrent traffic, connection setup latency spikes quickly and drives the database straight into its `max_connections` ceiling.

| Dimension | `java.sql.DriverManager` | `javax.sql.DataSource` (HikariCP) |
| :--- | :--- | :--- |
| Connection lifecycle | Opens a new TCP session and authenticates on every call | Borrows pre-opened physical sessions and returns them on `close()` |
| Concurrency cap | No client-side limit; traffic spikes flood the database | Enforces `maximumPoolSize` to bound active DB sessions |
| State hygiene & health | Caller must reset flags and detect dead sockets manually | Resets `autoCommit`/`readOnly` on return and runs `keepalive` checks |
| DI & proxy composition | Static API; hard to wrap, mock, or instrument | Standard interface; composes cleanly with routing and lazy proxies |
| Best fit | Short-lived single-threaded CLI tools or migration scripts | Any concurrent web, API, or batch server |

HikariCP implements `javax.sql.DataSource` and wraps each physical socket in a `HikariProxyConnection`. When your code exits a `try-with-resources` block and calls `conn.close()`, the proxy doesn't drop the TCP socket. Instead, it resets any mutated session state—such as `autoCommit`, `readOnly`, `transactionIsolation`, and `networkTimeout`—and returns the underlying entry to its `ConcurrentBag`. For the pool sizing formula based on CPU cores and disk spindles, see [HikariCP connection pool sizing and tuning](/en/posts/hikaricp-connection-pool-sizing/).

There's also a clear case for **not** using a connection pool. If you're writing a single-threaded CLI script that runs once a day, executes two SQL statements, and exits, adding HikariCP only pays pool warm-up and background housekeeper shutdown overhead for zero reuse. In that scenario, `DriverManager` or Spring's `SimpleDriverDataSource` keeps the tool simpler and faster to start.

---

## 3. Physical transaction boundaries with autoCommit and Savepoint

A freshly opened JDBC `Connection` starts with `autoCommit = true`. In that mode, the database treats every `executeUpdate()` as its own standalone transaction and commits immediately. If a money transfer withdraws from account A and then fails before crediting account B, the withdrawal is already permanent and your ledger is out of balance.

To make multiple statements atomic, call `conn.setAutoCommit(false)` before the first write. Every statement executed on that same `Connection` now shares one physical database transaction, holding undo logs and row locks until you call `conn.commit()` on success or `conn.rollback()` on failure. Restoring `conn.setAutoCommit(previousAutoCommit)` inside a `finally` block guarantees you don't leak dirty session state even if you swap out the underlying `DataSource` implementation.

When you need a **partial rollback** inside a single physical transaction, JDBC provides `java.sql.Savepoint`. Calling `conn.setSavepoint("before_audit")` sends a `SAVEPOINT` command to the database session. If a secondary step fails later, `conn.rollback(savepoint)` discards only the changes made after that marker while preserving the earlier writes for the final `commit()`. Under Spring's `DataSourceTransactionManager`, `@Transactional(propagation = Propagation.NESTED)` is built directly on JDBC `Savepoint`. Because everything stays on one physical connection, it avoids the pool exhaustion hazard of opening a second connection.

> `JpaTransactionManager` (Hibernate) doesn't support `Propagation.NESTED` or JDBC `Savepoint` by default. Rolling back rows to a savepoint in the database can't partially rewind dirty entity instances already tracked in Hibernate's first-level persistence context. If you need partial failure isolation with JPA, move the optional step to a plain JDBC boundary or split the transactions cleanly.
{: .prompt-warning }

The standalone HikariCP and H2 example below verifies both a full rollback on missing deposit account and a `Savepoint` partial rollback when an optional audit insert fails.

```kotlin
// build.gradle.kts
plugins {
    java
}

dependencies {
    implementation("com.zaxxer:HikariCP:6.2.1")
    runtimeOnly("com.h2database:h2:2.3.232")
    testImplementation("org.junit.jupiter:junit-jupiter:5.11.4")
}

tasks.test {
    useJUnitPlatform()
}
```

```java
// src/main/java/com/example/jdbc/AccountTransferService.java
package com.example.jdbc;

import javax.sql.DataSource;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Savepoint;

public class AccountTransferService {

    private final DataSource dataSource;

    public AccountTransferService(DataSource dataSource) {
        this.dataSource = dataSource;
    }

    public void transferWithOptionalAudit(
            long fromId, long toId, long amount, boolean failAudit
    ) throws SQLException {
        try (Connection conn = dataSource.getConnection()) {
            boolean previousAutoCommit = conn.getAutoCommit();
            conn.setAutoCommit(false);

            try {
                withdraw(conn, fromId, amount);
                deposit(conn, toId, amount);

                // Mark a savepoint before the non-critical audit insert
                Savepoint beforeAudit = conn.setSavepoint("before_audit");
                try {
                    recordAuditLog(conn, fromId, toId, amount, failAudit);
                    conn.releaseSavepoint(beforeAudit);
                } catch (RuntimeException auditError) {
                    // Roll back only the audit row and keep the transfer intact
                    conn.rollback(beforeAudit);
                }

                conn.commit();
            } catch (Exception e) {
                conn.rollback();
                throw e;
            } finally {
                conn.setAutoCommit(previousAutoCommit);
            }
        }
    }

    private void withdraw(Connection conn, long accountId, long amount) throws SQLException {
        String sql = "UPDATE accounts SET balance = balance - ? WHERE id = ? AND balance >= ?";
        try (PreparedStatement ps = conn.prepareStatement(sql)) {
            ps.setLong(1, amount);
            ps.setLong(2, accountId);
            ps.setLong(3, amount);
            if (ps.executeUpdate() != 1) {
                throw new IllegalStateException("Insufficient balance or missing account: id=" + accountId);
            }
        }
    }

    private void deposit(Connection conn, long accountId, long amount) throws SQLException {
        String sql = "UPDATE accounts SET balance = balance + ? WHERE id = ?";
        try (PreparedStatement ps = conn.prepareStatement(sql)) {
            ps.setLong(1, amount);
            ps.setLong(2, accountId);
            if (ps.executeUpdate() != 1) {
                throw new IllegalStateException("Deposit account not found: id=" + accountId);
            }
        }
    }

    private void recordAuditLog(
            Connection conn, long fromId, long toId, long amount, boolean failAudit
    ) throws SQLException {
        String sql = "INSERT INTO transfer_audits (from_id, to_id, amount) VALUES (?, ?, ?)";
        try (PreparedStatement ps = conn.prepareStatement(sql)) {
            ps.setLong(1, fromId);
            ps.setLong(2, toId);
            ps.setLong(3, amount);
            ps.executeUpdate();
        }
        if (failAudit) {
            throw new IllegalStateException("Audit post-processing failed");
        }
    }

    public long getBalance(long accountId) throws SQLException {
        String sql = "SELECT balance FROM accounts WHERE id = ?";
        try (Connection conn = dataSource.getConnection();
             PreparedStatement ps = conn.prepareStatement(sql)) {
            ps.setLong(1, accountId);
            try (ResultSet rs = ps.executeQuery()) {
                if (!rs.next()) {
                    throw new IllegalArgumentException("Account not found: id=" + accountId);
                }
                return rs.getLong("balance");
            }
        }
    }

    public long countAuditLogs() throws SQLException {
        String sql = "SELECT COUNT(*) FROM transfer_audits";
        try (Connection conn = dataSource.getConnection();
             PreparedStatement ps = conn.prepareStatement(sql);
             ResultSet rs = ps.executeQuery()) {
            rs.next();
            return rs.getLong(1);
        }
    }
}
```

```java
// src/test/java/com/example/jdbc/AccountTransferServiceTest.java
package com.example.jdbc;

import com.zaxxer.hikari.HikariConfig;
import com.zaxxer.hikari.HikariDataSource;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

import java.sql.Connection;
import java.sql.Statement;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;

class AccountTransferServiceTest {

    private HikariDataSource dataSource;
    private AccountTransferService service;

    @BeforeEach
    void setUp() throws Exception {
        HikariConfig config = new HikariConfig();
        config.setJdbcUrl("jdbc:h2:mem:jdbc_test;DB_CLOSE_DELAY=-1");
        config.setUsername("sa");
        config.setPassword("");
        config.setMaximumPoolSize(4);
        config.setLeakDetectionThreshold(3_000);

        dataSource = new HikariDataSource(config);
        service = new AccountTransferService(dataSource);

        try (Connection conn = dataSource.getConnection();
             Statement stmt = conn.createStatement()) {
            stmt.execute("DROP TABLE IF EXISTS transfer_audits");
            stmt.execute("DROP TABLE IF EXISTS accounts");
            stmt.execute("CREATE TABLE accounts (id BIGINT PRIMARY KEY, balance BIGINT NOT NULL)");
            stmt.execute("CREATE TABLE transfer_audits (from_id BIGINT, to_id BIGINT, amount BIGINT)");
            stmt.execute("INSERT INTO accounts VALUES (1, 10000), (2, 5000)");
        }
    }

    @AfterEach
    void tearDown() {
        dataSource.close();
    }

    @Test
    void missingDepositAccountRollsBackWithdrawal() throws Exception {
        assertThrows(
                IllegalStateException.class,
                () -> service.transferWithOptionalAudit(1L, 999L, 3_000L, false)
        );
        assertEquals(10_000L, service.getBalance(1L));
    }

    @Test
    void auditFailureRollsBackOnlySavepointAndCommitsTransfer() throws Exception {
        service.transferWithOptionalAudit(1L, 2L, 3_000L, true);
        assertEquals(7_000L, service.getBalance(1L));
        assertEquals(8_000L, service.getBalance(2L));
        assertEquals(0L, service.countAuditLogs());
    }
}
```

Run `./gradlew test` to execute both assertions. The first test confirms that a failed deposit rolls back the prior withdrawal completely. The second test confirms that even though `recordAuditLog()` already ran an `INSERT`, `conn.rollback(beforeAudit)` undoes only that row so the transfer commits cleanly.

---

## 4. PreparedStatement parameter binding and server-side caching

`PreparedStatement` does two jobs: it separates SQL grammar from literal input values, and it lets the driver and database avoid reparsing identical queries.

On the security side, `?` placeholders transmit bind values separately from the SQL template so the database parser never interprets user input as SQL syntax. Passing `' OR '1'='1` into `WHERE email = ?` stays a plain string comparison. Still, `PreparedStatement` has a strict boundary that teams often miss: **you can only bind data literals with `?`.** Table names, column names, `ORDER BY` fields, and sort directions (`ASC`/`DESC`) are structural identifiers and cannot be parameterized. Whenever an API accepts dynamic sort keys or filter columns, map the user input through an explicit allowlist (`Map<String, String>` or an `enum`) before building the SQL string.

On the performance side, client-side emulation and server-side prepared statements behave very differently across JDBC drivers. When a server executes the same statement thousands of times per minute, server-side preparation parses the query once per session and executes subsequent calls by statement handle over the binary protocol.

| Driver | Default behavior | How to enable server-side caching | Production caveat |
| :--- | :--- | :--- | :--- |
| **PostgreSQL (`pgjdbc`)** | `prepareThreshold=5` (promotes to server-side on the 5th run) | Enabled by default after 5 executions per connection | Behind **PgBouncer transaction pooling**, named statements collide across backend sessions (`prepared statement already exists`)—set `prepareThreshold=0` unless PgBouncer 1.21+ protocol support is configured |
| **MySQL (`Connector/J`)** | Client-side string substitution (`useServerPrepStmts=false`) | Set `useServerPrepStmts=true`, `cachePrepStmts=true`, `prepStmtCacheSize=250`, and `prepStmtCacheSqlLimit=2048` | Each pooled connection keeps its own cache; uncalibrated sizes increase DB session memory |
| **Dynamic `IN` clauses** | Driver caches statements keyed by exact SQL string | `IN (?, ?)` and `IN (?, ?, ?)` occupy separate cache slots | Variable-length `IN` lists thrash the cache and inflate memory—pad `IN` clauses or bind an array (`ANY(?)` in PostgreSQL) |

Server-side statement caching isn't a blind "always on" switch. If your service runs behind PgBouncer in transaction pooling mode without prepared-statement tracking, or generates hundreds of distinct SQL shapes through unpadded `IN` lists, server-side caching creates errors or wastes database RAM. Measure query parse overhead and check your pooler topology before turning these flags on.

---

## 5. ThreadLocal connection binding in Spring @Transactional and DataSourceUtils

Passing a `Connection` argument into every helper method works in a small standalone class like `AccountTransferService`, but it falls apart as soon as a service orchestrates multiple repositories. Spring solves this with three cooperating components: `TransactionInterceptor` (the AOP proxy), `DataSourceTransactionManager`, and `TransactionSynchronizationManager`.

When a thread enters a `@Transactional` method, `DataSourceTransactionManager.doBegin()` borrows a `Connection` from the `DataSource`, calls `setAutoCommit(false)`, and binds a `ConnectionHolder` to the current thread inside `TransactionSynchronizationManager`'s `ThreadLocal` map keyed by the `DataSource` instance.

```mermaid
sequenceDiagram
    participant Proxy as "@Transactional Proxy"
    participant TM as "DataSourceTransactionManager"
    participant Pool as "HikariDataSource"
    participant TSM as "TSM (ThreadLocal) & Repo"

    Proxy->>TM: "getTransaction()"
    TM->>Pool: "getConnection() & setAutoCommit(false)"
    TM->>TSM: "bindResource(dataSource, ConnectionHolder)"
    Proxy->>TSM: "Run repos via DataSourceUtils.getConnection()"
    TSM-->>Proxy: "Execute SQL on the same Connection"
    Proxy->>TM: "commit() on success / rollback() on error"
    TM->>TSM: "unbindResource(dataSource)"
    TM->>Pool: "Reset autoCommit & close() to return"
```

The glue on the repository side is **`DataSourceUtils.getConnection(dataSource)`**. `JdbcTemplate`, `JdbcClient`, MyBatis-Spring, and Hibernate's `SpringSessionContext` all call `DataSourceUtils.getConnection(dataSource)` instead of calling `dataSource.getConnection()` directly. `DataSourceUtils` checks `TransactionSynchronizationManager.getResource(dataSource)` first; if a transaction is active on the current thread, it hands back the bound connection. Only when no transaction exists does it ask the pool for a fresh connection.

Calling `dataSource.getConnection()` directly inside a `@Transactional` method is a common source of silent data corruption:

```java
// Bug: bypasses TransactionSynchronizationManager and opens a second connection
@Transactional
public void processOrder(long orderId) throws SQLException {
    orderRepository.markPaid(orderId); // Uses ThreadLocal connection #1 (uncommitted)

    // dataSource.getConnection() ignores the active Spring transaction
    try (Connection rawConn = dataSource.getConnection();
         PreparedStatement ps = rawConn.prepareStatement(
                 "INSERT INTO order_events (order_id) VALUES (?)")) {
        ps.setLong(1, orderId);
        ps.executeUpdate(); // Runs on connection #2 (autoCommit=true) and commits immediately
    }

    throw new IllegalStateException("Post-check failed"); // Connection #1 rolls back; event stays committed
}
```

If you do call `DataSourceUtils.getConnection(dataSource)` manually in custom JDBC code, always pair it with `DataSourceUtils.releaseConnection(conn, dataSource)` in a `finally` block. Calling `conn.close()` directly on a transaction-bound connection can close it prematurely, while forgetting to release a non-transactional connection leaks it from the pool. Remember too that `TransactionSynchronizationManager` lives in a `ThreadLocal`: spawning work with `@Async`, `CompletableFuture.supplyAsync()`, or a parallel stream crosses the thread boundary. Child threads won't see uncommitted rows and will check out separate connections, so move async side effects to `@TransactionalEventListener(phase = TransactionPhase.AFTER_COMMIT)`.

---

## 6. Deferred connection checkout and read/write routing with LazyConnectionDataSourceProxy

Default `DataSourceTransactionManager` behavior has two subtle drawbacks in high-traffic systems. **First, eager connection acquisition**: `doBegin()` borrows a physical connection the instant a `@Transactional` method starts. If the method returns early on a Redis cache hit, fails input validation, or calls an external HTTP API before executing any SQL, it still holds a HikariCP slot while doing zero database work.

**Second, broken Primary/Replica routing**: teams often subclass `AbstractRoutingDataSource` and inspect `TransactionSynchronizationManager.isCurrentTransactionReadOnly()` inside `determineCurrentLookupKey()` to send `@Transactional(readOnly = true)` queries to a read replica. In the default `doBegin()` sequence, however, the transaction manager calls `dataSource.getConnection()` **before** the read-only synchronization state is visible to the routing key lookup. As a result, `isCurrentTransactionReadOnly()` evaluates to `false`, and every read-only request silently routes to the default primary pool.

Spring's **`LazyConnectionDataSourceProxy`** fixes both problems at once. When you wrap your `AbstractRoutingDataSource` (or plain `HikariDataSource`) in `LazyConnectionDataSourceProxy` and mark it `@Primary`, `doBegin()` receives a lightweight dynamic proxy `Connection` instead of a physical socket. The proxy buffers `setAutoCommit`, `setReadOnly`, and `setTransactionIsolation` calls in memory. Only when your code creates its first `Statement` or `PreparedStatement` does the proxy call `targetDataSource.getConnection()`, replay the buffered flags, and execute the SQL. By that point, `TransactionSynchronizationManager` has already recorded `readOnly = true`, so `AbstractRoutingDataSource` picks the replica pool reliably.

```java
// src/main/java/com/example/jdbc/DataSourceRoutingConfig.java
package com.example.jdbc;

import org.springframework.beans.factory.annotation.Qualifier;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.context.annotation.Primary;
import org.springframework.jdbc.datasource.LazyConnectionDataSourceProxy;
import org.springframework.jdbc.datasource.lookup.AbstractRoutingDataSource;
import org.springframework.transaction.support.TransactionSynchronizationManager;

import javax.sql.DataSource;
import java.util.Map;

@Configuration
public class DataSourceRoutingConfig {

    enum DbRole { PRIMARY, REPLICA }

    @Bean
    public DataSource routingDataSource(
            @Qualifier("primaryDataSource") DataSource primary,
            @Qualifier("replicaDataSource") DataSource replica
    ) {
        AbstractRoutingDataSource routing = new AbstractRoutingDataSource() {
            @Override
            protected Object determineCurrentLookupKey() {
                return TransactionSynchronizationManager.isCurrentTransactionReadOnly()
                        ? DbRole.REPLICA
                        : DbRole.PRIMARY;
            }
        };
        routing.setTargetDataSources(Map.of(
                DbRole.PRIMARY, primary,
                DbRole.REPLICA, replica
        ));
        routing.setDefaultTargetDataSource(primary);
        routing.afterPropertiesSet();
        return routing;
    }

    @Bean
    @Primary
    public DataSource dataSource(@Qualifier("routingDataSource") DataSource routingDataSource) {
        // Defer physical checkout and lookup key evaluation until the first SQL statement
        return new LazyConnectionDataSourceProxy(routingDataSource);
    }
}
```

There are still situations where you should skip `LazyConnectionDataSourceProxy`. If a workflow needs to fail fast when the database is unreachable—before running expensive local computation or external calls—deferring checkout delays the connectivity error until the first query. Likewise, if a single-database CRUD service rarely exits a transaction without running SQL, wrapping the `DataSource` adds proxy indirection without meaningful pool savings.

---

## 7. Connection leaks, REQUIRES_NEW pool deadlocks, and operational checklist

Once you know how JDBC connections bind to threads and pools, three recurring production outages become straightforward to prevent.

**1. `REQUIRES_NEW` connection pool self-deadlock.** Suppose an outer `@Transactional` method checks out connection #1, then calls an inner method annotated with `@Transactional(propagation = Propagation.REQUIRES_NEW)`. Spring suspends the outer transaction in `ThreadLocal` **without returning connection #1 to the pool**, and requests connection #2 for the inner transaction. Now imagine `maximumPoolSize` is `10` and `10` concurrent HTTP threads enter the outer transaction at the same time. All `10` connections are held by outer transactions, zero connections remain in the pool, and all `10` threads block waiting for a second connection. None of them can finish until another thread releases a slot.

Every thread sits frozen for the full `connectionTimeout` (30 seconds by default) before failing together with `SQLTransientConnectionException: Connection is not available, request timed out after 30000ms`. You have two defenses: size the pool so `maximumPoolSize >= concurrentThreads * (maxConnectionsPerThread - 1) + 1` (within your database's `max_connections` budget), or better yet, remove nested `REQUIRES_NEW` from high-concurrency request paths by splitting sequential transactions, using a `Savepoint` (`Propagation.NESTED`), or publishing work through a Transactional Outbox.

**2. Connection leaks, external I/O inside transactions, and OSIV.** Forgetting `try-with-resources` on a raw `Connection`, `PreparedStatement`, or `ResultSet`—or calling `DataSourceUtils.getConnection()` without `releaseConnection()`—drains the pool silently. Enabling `spring.datasource.hikari.leak-detection-threshold: 5000` in staging and production logs the exact checkout stack trace whenever a connection stays out longer than five seconds. Calling slow external payment gateways or webhooks inside `@Transactional` produces the same pool starvation even with zero leaks, because network wait time turns directly into connection hold time.

> Spring Boot enables `spring.jpa.open-in-view: true` (OSIV) by default, which keeps the Hibernate session and its underlying JDBC connection open through view rendering and JSON serialization. For API servers, fetch everything you need inside the service transaction and explicitly set `spring.jpa.open-in-view: false`.
{: .prompt-warning }

**3. Large result set OOM from default `fetchSize`.** PostgreSQL's `pgjdbc` defaults to `fetchSize = 0`, which buffers the entire query result into JVM heap memory before returning the first row. In batch jobs that scan millions of rows, open a transaction with `setAutoCommit(false)` and set a positive `setFetchSize(1000)` so the driver streams rows through a server-side cursor. MySQL Connector/J uses a different contract: either set `setFetchSize(Integer.MIN_VALUE)` for row-by-row streaming (which blocks other queries on that connection until the `ResultSet` closes) or add `useCursorFetch=true` to the JDBC URL alongside a positive `fetchSize`.

Before shipping a service to production, run through these five checks:

- **Turn on leak detection and pool metrics**: Set `leak-detection-threshold` slightly above your longest legitimate query (for example, `5000`–`10000` ms) and graph HikariCP `active`, `idle`, and `pending` counts together.
- **Keep external I/O and view rendering out of transactions**: Audit `@Transactional` methods for HTTP or message-broker calls and disable `spring.jpa.open-in-view` on REST APIs.
- **Audit nested `REQUIRES_NEW` calls**: Replace nested `REQUIRES_NEW` on hot paths with sequential transactions, `AFTER_COMMIT` events, or `Savepoint`, or verify your pool size cannot self-deadlock under peak concurrency.
- **Verify read/write routing under real transactions**: Confirm `LazyConnectionDataSourceProxy` wraps `AbstractRoutingDataSource` as the `@Primary` bean and write an integration test asserting `readOnly = true` hits the replica.
- **Match driver caching and cursor flags to your topology**: Verify `prepareThreshold` behind PgBouncer, MySQL's `useServerPrepStmts`/`cachePrepStmts` limits, and batch `fetchSize` settings against your target RDBMS driver.

### References

{% linkpreview "https://jcp.org/en/jsr/detail?id=221" %}

{% linkpreview "https://github.com/brettwooldridge/HikariCP" %}

{% linkpreview "https://docs.spring.io/spring-framework/reference/data-access/transaction/declarative.html" %}
