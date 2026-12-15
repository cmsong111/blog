---
title: "JSR-338 JPA, JSR-907 JTA, and Spring transaction internals"
description: "Explore Jakarta Persistence 3.1/3.2, JTA two-phase commit, Spring ThreadLocal transaction binding, and why Outbox or Saga replaces XA in microservices."
date: 2026-11-05 09:00:00 +0900
tags: [java, jsr, jakarta-ee, jpa, transaction]
alt_url: /posts/jsr-338-jpa-and-jsr-907-jta-transactions/
mermaid: true
---

> Adding Spring Data JPA hides persistence management and transaction boundaries behind a single `@Transactional` annotation, yet JSR-338 (Jakarta Persistence), JSR-907 (Jakarta Transactions), and Spring's transaction abstraction own distinct responsibilities. This post traces how those layers interact through `ThreadLocal` resource binding and compares `RESOURCE_LOCAL`, JTA two-phase commit, and microservice alternatives.

> The examples and behavior below target **Spring Boot 3.x (Spring Framework 6.x), Jakarta Persistence 3.1 (noting 3.2 additions), Hibernate ORM 6.x, and Jakarta Transactions 2.0**.
{: .prompt-info }

## 1. Why separating JSR-338 and JSR-907 matters in production

When you add `spring-boot-starter-data-jpa` to a Spring Boot service, entity persistence, SQL generation, and transaction rollback start working immediately with minimal configuration. Because the starter bundles everything together, it's easy to treat JPA, Hibernate, `jakarta.transaction.Transactional`, and Spring's `@Transactional` as one monolithic mechanism. That mental shortcut breaks down as soon as you debug a subtle production failure.

One frequent failure starts with an IDE auto-import that pulls in `jakarta.transaction.Transactional` instead of Spring's annotation. The code compiles and opens a transaction at runtime, so the mistake passes a casual code review. Trouble surfaces later when someone tries to add `readOnly = true` and discovers the attribute doesn't exist, or when a checked exception fails to trigger a rollback because the two annotations use different attribute names (`rollbackOn` versus `rollbackFor`). Another common failure comes from confusing a JPA persistence context flush with a database transaction commit. Developers expect an in-memory entity update to be visible to a native query or a separate service call, or they hit an unexpected deadlock because Hibernate flushed pending `UPDATE` statements right before running a JPQL read query.

To diagnose these issues reliably, you need a clean boundary between the two Java specifications. **JSR-338** defines **Jakarta Persistence (JPA)**: the contract for object-relational mapping, entity lifecycle states, persistence contexts, and JPQL queries. **JSR-907** defines **Jakarta Transactions (JTA)**: the contract for demarcating transactions and coordinating atomic commits across one or more transactional resources such as databases and message brokers. JPA specifies how Java objects track state and synchronize with SQL, not how to run a distributed commit protocol. JTA specifies how to coordinate atomic commits and crash recovery, not how to map columns or generate SQL. Spring sits on top of both standards with its `PlatformTransactionManager` abstraction, letting your service code keep the same declarative model whether the runtime uses a single local database connection or a distributed XA coordinator.

---

## 2. Jakarta Persistence 3.1/3.2 contexts, dirty checking, and flush modes

JPA began under JSR-220 (JPA 1.0), matured through JSR-338 (JPA 2.1 and 2.2), and now evolves as **Jakarta Persistence 3.1 and 3.2**. The `jakarta.persistence` package contains only interfaces, enums, and annotations. Concrete providers such as **Hibernate ORM** or **EclipseLink** generate the SQL, manage entity state transitions, and talk to JDBC connections. Spring Data JPA adds another layer on top, generating repository proxies like `JpaRepository` so you don't write boilerplate CRUD queries by hand.

```mermaid
flowchart TD
    App["Application Service"] --> SDJ["Spring Data JPA<br/>(JpaRepository Proxy)"]
    SDJ --> JPA["Jakarta Persistence API<br/>(JSR-338 / EntityManager)"]
    JPA -->|"Default provider"| Hib["Hibernate ORM 6.x"]
    JPA -.->|"Alternative"| EL["EclipseLink"]
    Hib --> JDBC["JDBC DataSource / Pool"]
    EL --> JDBC
```

At runtime, JPA splits work cleanly between `EntityManagerFactory` and `EntityManager`. An `EntityManagerFactory` parses entity metadata and builds internal mapping structures once at application startup. It's expensive to construct and **thread-safe**, so the application shares a single instance per persistence unit. An `EntityManager`, by contrast, is lightweight, short-lived, and **not thread-safe**. Each unit of work creates or binds its own `EntityManager`, which owns a **persistence context** tracking entities across four lifecycle states: new (transient), managed, detached, and removed.

That persistence context delivers three behaviors that shape almost every JPA performance or correctness investigation:

1. **First-level cache and repeatable identity**: Reading the same entity by primary key twice inside one persistence context hits the database once and returns the exact same Java object reference (`a == b`). This guarantees repeatable reads within the session even before database isolation rules come into play.
2. **Dirty checking via snapshots**: When an entity enters the managed state, the provider stores a snapshot of its initial property values. At flush time, Hibernate compares each managed entity's current fields against its snapshot and emits `UPDATE` statements only for changed entities. That's why mutating a managed field inside a transaction persists without calling an explicit `update()` method.
3. **Write-behind buffering and `FlushModeType`**: Calls to `persist()`, `remove()`, and field mutations queue SQL actions in memory rather than hitting the database immediately. The provider pushes those queued statements during a **flush**. The specification defines two modes: `FlushModeType.AUTO` (the default) and `FlushModeType.COMMIT`. Under `AUTO`, the provider flushes not only before transaction commit, but also before executing a JPQL query that might read stale rows. Under `COMMIT`, the provider skips pre-query flushes and synchronizes only at commit time. `COMMIT` can reduce flush overhead in read-heavy flows, but a JPQL query in the same transaction won't see earlier in-memory changes unless you flush manually.

**Jakarta Persistence 3.2** (part of Jakarta EE 11) tightened the standalone and framework-integration APIs significantly. It introduced programmatic configuration via `PersistenceConfiguration` (removing the requirement for `persistence.xml`), a standard `SchemaManager` for schema creation and validation, lambda-based transaction helpers (`EntityManagerFactory.runInTransaction()` and `callInTransaction()`), and broader support for Java `record` types in queries and embeddables. Even with those improvements, I keep domain entities anchored to standard `jakarta.persistence.*` annotations and add Hibernate-specific extensions like `@DynamicUpdate` or `@BatchSize` only when profiling confirms a measurable benefit.

```java
// src/main/java/com/example/ledger/domain/Account.java
package com.example.ledger.domain;

import jakarta.persistence.Column;
import jakarta.persistence.Entity;
import jakarta.persistence.GeneratedValue;
import jakarta.persistence.GenerationType;
import jakarta.persistence.Id;
import jakarta.persistence.Table;
import jakarta.persistence.Version;
import org.hibernate.annotations.DynamicUpdate; // Hibernate-specific extension

@Entity
@Table(name = "accounts")
@DynamicUpdate // Limit UPDATE columns on wide tables when profiling justifies it
public class Account {

    @Id
    @GeneratedValue(strategy = GenerationType.IDENTITY)
    private Long id;

    @Column(nullable = false, unique = true, length = 32)
    private String accountNumber;

    @Column(nullable = false)
    private long balance;

    @Version // Standard JPA optimistic locking column
    private long version;

    protected Account() {}

    public Account(String accountNumber, long balance) {
        this.accountNumber = accountNumber;
        this.balance = balance;
    }

    public void withdraw(long amount) {
        if (amount <= 0) {
            throw new IllegalArgumentException("Withdrawal amount must be positive.");
        }
        if (this.balance < amount) {
            throw new IllegalStateException("Insufficient balance.");
        }
        this.balance -= amount; // Tracked by dirty checking on flush
    }
}
```

Notice one practical detail in the snippet above: `GenerationType.IDENTITY` disables insert batching and write-behind for new rows. Because the database assigns the primary key only when the `INSERT` runs, Hibernate must execute the `INSERT` immediately during `persist()` to populate the entity's identifier inside the first-level cache.

---

## 3. JSR-907 Jakarta Transactions and XA two-phase commit

When an application talks to a single relational database, one JDBC connection handles atomicity directly via `setAutoCommit(false)`, `commit()`, and `rollback()`. As I covered in [JSR-221 JDBC DataSource and transaction boundaries](/en/posts/jsr-221-jdbc-datasource-and-transaction-boundary/), a resource-local transaction is fast, predictable, and easy to operate.

That simplicity disappears once a single business operation must update **two separate databases** (such as an orders database and a settlement database) or combine a **database write with a JMS broker publish** atomically. Committing each resource independently leaves a failure window where the first commit succeeds and the second fails due to a timeout or crash, leaving data permanently inconsistent. **JSR-907 (Jakarta Transactions / JTA)** defines the Java standard for coordinating atomic outcomes across multiple resources.

JTA divides its responsibilities across three primary interfaces:

- **`jakarta.transaction.UserTransaction`**: The application-facing interface used to call `begin()`, `commit()`, and `rollback()` explicitly when managing transactions programmatically.
- **`jakarta.transaction.TransactionManager`**: The system-level interface used by containers and frameworks like Spring to associate a `Transaction` with the current thread, inspect status, and `suspend()` or `resume()` transactions during propagation changes.
- **`javax.transaction.xa.XAResource`**: The Java mapping of the X/Open XA protocol. Database `XADataSource` drivers and XA-capable message brokers implement this interface so the transaction manager can drive `start`, `end`, `prepare`, `commit`, `rollback`, and `recover` calls.

When the application commits a global JTA transaction, the transaction manager acts as the coordinator and executes **two-phase commit (2PC)** across every enlisted `XAResource`.

```mermaid
sequenceDiagram
    participant App as "Application"
    participant TM as "JTA TransactionManager"
    participant DB1 as "XA Resource A"
    participant DB2 as "XA Resource B"

    App->>TM: "commit()"
    TM->>DB1: "Phase 1: prepare(xid)"
    TM->>DB2: "Phase 1: prepare(xid)"
    DB1-->>TM: "XA_OK (logged and locked)"
    DB2-->>TM: "XA_OK (logged and locked)"
    TM->>DB1: "Phase 2: commit(xid)"
    TM->>DB2: "Phase 2: commit(xid)"
    TM-->>App: "Global commit complete"
```

In **Phase 1 (Prepare)**, each participant writes its changes durably to its transaction log, holds all row and table locks needed to guarantee the outcome, and replies with `XA_OK` (or `XA_RDONLY` if no write occurred). Once every participant votes `XA_OK`, the coordinator writes the commit decision to its own durable recovery log and moves to **Phase 2 (Commit)**. If any participant rejects the prepare call or times out, the coordinator sends `rollback(xid)` to all participants instead.

The operational pain of JTA lives in the gap between Phase 1 and Phase 2. Suppose Resource A replies `XA_OK` and holds its locks, and the coordinator process crashes or loses network connectivity before sending Phase 2. Resource A enters an **in-doubt** state: it cannot commit and it cannot roll back until the coordinator restarts, reads its durable recovery log, and calls `XAResource.recover()` to resolve the pending transaction branch (`Xid`). Meanwhile, other queries touching those locked rows block. If an operator manually forces a rollback on Resource A to restore availability and the coordinator later replays a commit decision, the system splits into a **heuristic outcome** (`HeuristicMixedException` or `HeuristicRollbackException`), corrupting cross-resource consistency. Adopting JTA means operating durable coordinator logs, recovery scans, and DBA runbooks—not just swapping a Spring bean.

---

## 4. Spring PlatformTransactionManager and ThreadLocal binding

In Spring, service code looks identical whether the application runs on `JpaTransactionManager` or `JtaTransactionManager`. Two mechanisms make that transparency possible: the **`PlatformTransactionManager`** strategy interface and **`TransactionSynchronizationManager`**, which binds active resources to the current execution thread via `ThreadLocal`.

When a caller invokes a `@Transactional` method on a Spring bean, the AOP proxy intercepts the call and delegates to `TransactionInterceptor`. That interceptor calls `TransactionAspectSupport.invokeWithinTransaction()`, which resolves the `TransactionAttribute` metadata and asks the configured `PlatformTransactionManager` for a transaction via `getTransaction()`.

Tracing **`JpaTransactionManager`** in a standard single-database Spring Boot application shows how JPA and JDBC stay aligned on the same thread:

1. `JpaTransactionManager.doBegin()` obtains a new `EntityManager` from the `EntityManagerFactory`.
2. It wraps that `EntityManager` in an `EntityManagerHolder` and stores it in a `ThreadLocal<Map<Object, Object>>` by calling **`TransactionSynchronizationManager.bindResource(emf, emHolder)`**.
3. It starts the local JPA transaction via `em.getTransaction().begin()`. Under the hood, Hibernate borrows a JDBC connection from the `DataSource` and disables `autoCommit`.
4. `JpaTransactionManager` also exposes the underlying JDBC connection by binding a `ConnectionHolder` keyed by the `DataSource` into `TransactionSynchronizationManager`. That extra binding lets `JdbcTemplate` or MyBatis calls inside the same `@Transactional` method participate in the exact same database connection and rollback boundary as your JPA repositories.

This `ThreadLocal` binding also explains why injecting an `EntityManager` into a singleton service or repository bean via `@PersistenceContext` is thread-safe. Spring doesn't inject a raw `EntityManager`. Instead, it injects a dynamic proxy built by **`SharedEntityManagerCreator`**. On every method call, the proxy asks `EntityManagerFactoryUtils.doGetTransactionalEntityManager()` to look up the current thread's `EntityManagerHolder` from `TransactionSynchronizationManager` and delegates to it. Each HTTP request thread therefore talks to its own isolated persistence context while sharing the same singleton service bean.

When you switch to **`JtaTransactionManager`**, the resource lifecycle changes even though the service annotations don't. `JtaTransactionManager` delegates `begin()`, `commit()`, and `rollback()` to the container's or embedded library's `UserTransaction` and `TransactionManager` (for example, Narayana). The JPA persistence unit switches its transaction type from `RESOURCE_LOCAL` to `JTA`, and the `EntityManager` enlists automatically in the active global JTA transaction as a 2PC participant.

---

## 5. Comparing jakarta.transaction.Transactional and Spring @Transactional

Spring's transaction infrastructure recognizes both `org.springframework.transaction.annotation.Transactional` and the JSR-907 standard `jakarta.transaction.Transactional` via `JtaTransactionAnnotationParser`. Both trigger the same AOP proxy interceptor in a Spring Boot application, which is why mixing them doesn't fail loudly at startup. The real differences show up in the configuration surface each annotation exposes.

| Feature | `jakarta.transaction.Transactional` (JSR-907) | `org.springframework...Transactional` (Spring) |
| :--- | :--- | :--- |
| **Propagation** | `TxType` (6 values: `REQUIRED`, `REQUIRES_NEW`, `MANDATORY`, `SUPPORTS`, `NOT_SUPPORTED`, `NEVER`) | `Propagation` (7 values: same 6 plus **`NESTED`**) |
| **Isolation level** | Not supported | Supported via **`isolation`** (`READ_COMMITTED`, `REPEATABLE_READ`, etc.) |
| **Read-only hint** | Not supported | Supported via **`readOnly`** (`true` / `false`) |
| **Timeout** | Not supported | Supported via **`timeout`** (in seconds) |
| **Rollback rules** | `rollbackOn` / `dontRollbackOn` | `rollbackFor` / `noRollbackFor` |
| **Manager selection** | Not supported (uses default container manager) | Supported via **`transactionManager`** (`value`) bean name |

In day-to-day Spring JPA development, **`readOnly`**, **`isolation`**, **`NESTED`**, and **`transactionManager`** make the biggest difference.

Setting `readOnly = true` does real work inside `JpaTransactionManager` and Hibernate. When Spring starts a read-only transaction, Hibernate switches the session flush mode to `FlushMode.MANUAL` and skips creating dirty-checking snapshots for loaded entities. On read-heavy endpoints that load hundreds or thousands of rows, skipping snapshot allocation cuts both heap pressure and flush CPU time. If your application also wires `LazyConnectionDataSourceProxy` with an `AbstractRoutingDataSource`, the routing key reads `TransactionSynchronizationManager.isCurrentTransactionReadOnly()` to send queries to a read replica. Keep in mind that `readOnly = true` is a **hint**: without explicit routing configuration, it won't magically send queries to a replica, and not every JDBC driver enforces read-only SQL at the database level.

`Propagation.NESTED` uses JDBC savepoints so an inner call can roll back without aborting the outer transaction. One catch trips up JPA teams often: standard JPA and Hibernate's default `JpaDialect` don't support savepoint-based nested transactions, so combining `JpaTransactionManager` with `Propagation.NESTED` throws `NestedTransactionNotSupportedException`. If you need partial rollback inside a larger flow, either handle that step with `DataSourceTransactionManager` at the JDBC layer or evaluate the connection-pool trade-off of `REQUIRES_NEW`.

```java
// src/main/java/com/example/ledger/service/AccountService.java
package com.example.ledger.service;

import com.example.ledger.domain.Account;
import com.example.ledger.repository.AccountRepository;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Transactional;

@Service
public class AccountService {

    private final AccountRepository accountRepository;

    public AccountService(AccountRepository accountRepository) {
        this.accountRepository = accountRepository;
    }

    // 1. Spring @Transactional: skips dirty-checking snapshots and signals read-replica routing
    @Transactional(readOnly = true)
    public Account findAccount(Long id) {
        return accountRepository.findById(id)
            .orElseThrow(() -> new IllegalArgumentException("Account not found: " + id));
    }

    // 2. Spring @Transactional: controls isolation, timeout, checked-exception rollback, and manager bean
    @Transactional(
        transactionManager = "ledgerTransactionManager",
        isolation = Isolation.READ_COMMITTED,
        timeout = 5,
        rollbackFor = Exception.class
    )
    public void withdraw(Long id, long amount) {
        Account account = accountRepository.findById(id)
            .orElseThrow(() -> new IllegalArgumentException("Account not found: " + id));
        account.withdraw(amount);
    }

    // 3. Jakarta standard @Transactional (shown for comparison in portable modules)
    @jakarta.transaction.Transactional(
        value = jakarta.transaction.Transactional.TxType.REQUIRES_NEW,
        rollbackOn = Exception.class
    )
    public void recordAuditWithJakarta(Long accountId) {
        // Reserve for shared libraries that must run across Quarkus, WildFly, and Spring
    }
}
```

For any Spring Boot application, I standardize on **`org.springframework.transaction.annotation.Transactional`**. Use `jakarta.transaction.Transactional` only when you publish a framework-agnostic domain library that must run unchanged across Quarkus, Jakarta EE servers (WildFly, Open Liberty), and Spring. Mixing both imports in one repository invites silent bugs around `rollbackOn` versus `rollbackFor`, so enforce a single package with an ArchUnit test or Checkstyle rule.

---

## 6. RESOURCE_LOCAL versus JTA 2PC and microservice alternatives

Choosing a transaction model across multiple datastores or services comes down to consistency guarantees, lock duration, and operational complexity. Here is how the four main patterns compare.

| Dimension | `RESOURCE_LOCAL` (Single DB) | `JTA` (XA 2PC) | Transactional Outbox | Saga (Choreography / Orchestration) |
| :--- | :--- | :--- | :--- | :--- |
| **Consistency model** | Strong (single-DB ACID) | Strong (cross-resource atomicity) | Eventual (at-least-once delivery) | Eventual (compensating actions) |
| **Supported targets** | Single RDBMS connection | XA-capable RDBMS + JMS broker | RDBMS + Kafka / RabbitMQ / HTTP | Independent microservices |
| **Lock duration** | Short (released on local commit) | **Long** (held across prepare and commit) | Short (business row + outbox row commit locally) | Short (each service commits locally) |
| **Failure recovery** | Database undo/redo logs | Coordinator recovery log + `XAResource.recover()` | Relay/CDC retries + idempotent consumers | Reverse compensating transactions |
| **Primary limit** | No atomicity outside one DB | No non-XA resources, lower throughput, in-doubt locks | Delivery lag, duplicate handling required | Complex compensation logic, no cross-service isolation |

There are clear cases where you **should not use JTA (XA 2PC)**:

First, **any workflow that touches non-XA systems** such as external REST APIs, Apache Kafka, Redis, or DynamoDB. Kafka has its own transactional producer API, but it does not implement X/Open `XAResource`, so you can't enlist a relational database and Kafka in the same 2PC transaction. Second, **high-throughput or latency-sensitive microservices**. Two-phase commit adds extra network round-trips and forces every participating database to hold locks until the slowest participant completes Phase 1, shrinking connection pool capacity under load. Third, **ephemeral container platforms like Kubernetes**. A JTA coordinator relies on a persistent local transaction log to resolve in-doubt branches after a crash. Running stateful recovery logs across autoscaled pods adds operational fragility, and Spring Boot 3.x removed its built-in JTA starters (`spring-boot-starter-jta-atomikos` and `bitronix`), leaving integration and upgrades on your team.

When a microservice needs to persist state and publish an event reliably, write both the domain state and an outbox row in a single `RESOURCE_LOCAL` transaction and let a relay or CDC pipeline publish the event—the [Transactional Outbox pattern](/en/posts/transactional-outbox-pattern/). When a business workflow spans multiple services, use a **Saga** where each service commits locally and defines compensating actions for downstream failures. JTA 2PC still makes sense in a narrower niche: legacy financial or ERP monoliths running inside one data center where strict immediate consistency across two XA-capable RDBMS instances or a JMS broker is a hard compliance requirement.

---

## 7. Production pitfalls and verification checklist

Even with a clear picture of JPA, JTA, and `TransactionSynchronizationManager`, four recurring traps still cause incidents in Spring Boot services.

> **Four transaction traps to watch in production**
> 1. **Proxy self-invocation**: Calling `this.withdraw()` from another method in the same bean bypasses the Spring AOP proxy completely. Any `@Transactional` or `REQUIRES_NEW` declaration on the inner method is silently ignored. Move the target method to a separate bean or use `TransactionTemplate`.
> 2. **Checked exceptions don't roll back by default**: Both Spring and Jakarta `@Transactional` roll back automatically only on `RuntimeException` and `Error`. If a method throws a checked exception such as `IOException` and must undo database changes, declare `rollbackFor = Exception.class`.
> 3. **`REQUIRES_NEW` connection pool starvation**: When an outer transaction holds one connection and calls a `REQUIRES_NEW` method, a single request thread occupies two connections at once. If concurrent requests approach HikariCP's `maximumPoolSize`, every thread holds its first connection while waiting for a second, creating a pool-level deadlock.
> 4. **OSIV (`spring.jpa.open-in-view`) enabled by default**: Spring Boot defaults `open-in-view` to `true`, keeping the `EntityManager` and its database connection open for the entire HTTP request—even while your controller calls slow downstream HTTP APIs after the transaction finishes. Set `spring.jpa.open-in-view: false` on high-traffic services and fetch required associations explicitly inside the service layer.
{: .prompt-warning }

Don't verify transaction boundaries by eyeballing annotations. Write an integration test that calls through the real Spring proxy and checks persisted state in a separate transaction. Avoid putting `@Transactional` on the test method itself when testing commit or rollback boundaries: a test-level transaction wraps the entire test in one uncommitted session and hides proxy mistakes, missed flushes, and lazy-loading failures. Using `TransactionTemplate` in the test gives you explicit setup, execution, and post-rollback verification boundaries.

```java
// src/test/java/com/example/ledger/service/AccountServiceTransactionTest.java
package com.example.ledger.service;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.example.ledger.domain.Account;
import com.example.ledger.repository.AccountRepository;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.transaction.support.TransactionTemplate;

@SpringBootTest
class AccountServiceTransactionTest {

    @Autowired
    private AccountService accountService;

    @Autowired
    private AccountRepository accountRepository;

    @Autowired
    private TransactionTemplate transactionTemplate;

    @Test
    void rollsBackBalanceChangeWhenWithdrawalExceedsBalance() {
        // Commit initial account state in an independent transaction
        Long accountId = transactionTemplate.execute(status ->
            accountRepository.save(new Account("100-001", 10_000L)).getId()
        );

        // Invoke through the Spring proxy and trigger rollback via RuntimeException
        assertThatThrownBy(() -> accountService.withdraw(accountId, 50_000L))
            .isInstanceOf(IllegalStateException.class);

        // Read back in a fresh transaction to confirm the database row stayed unchanged
        Long persistedBalance = transactionTemplate.execute(status ->
            accountRepository.findById(accountId).orElseThrow().getBalance()
        );
        assertThat(persistedBalance).isEqualTo(10_000L);
    }
}
```

Before shipping a new JPA module or auditing transaction behavior in an existing Spring service, run through these five checks:

- **Single annotation standard**: Have you standardized on `org.springframework.transaction.annotation.Transactional` and blocked accidental `jakarta.transaction.Transactional` imports via ArchUnit or Checkstyle?
- **Read-only and OSIV configuration**: Do read-only service methods declare `@Transactional(readOnly = true)`, and have you disabled `spring.jpa.open-in-view` where external I/O runs outside transactions?
- **Propagation and pool sizing**: For every `REQUIRES_NEW` call path, is HikariCP sized for two connections per concurrent request, or can the side effect move to an asynchronous `@TransactionalEventListener`?
- **Distributed consistency model**: When crossing database or broker boundaries, have you explicitly chosen between XA 2PC operational overhead and local transactions paired with Outbox or Saga?
- **Real boundary tests**: Do your integration tests omit `@Transactional` on the test method and verify committed or rolled-back rows in a fresh transaction?

### References

{% linkpreview "https://jakarta.ee/specifications/persistence/3.2/" %}
{% linkpreview "https://jakarta.ee/specifications/transactions/2.0/" %}
{% linkpreview "https://docs.spring.io/spring-framework/reference/data-access/transaction.html" %}
