---
title: "Transaction isolation levels and MVCC in PostgreSQL and InnoDB"
description: "Compare PostgreSQL 17/18 heap-based MVCC and MySQL 8.4 LTS InnoDB undo logs, and see why REPEATABLE READ handles write conflicts and Write Skew differently."
date: 2023-09-11 10:00:00 +0900
tags: [database, postgresql, transaction, concurrency]
alt_url: /posts/transaction-isolation-level-mvcc/
mermaid: true
---

> Two databases can share the exact same `REPEATABLE READ` isolation level and still behave completely differently under concurrent writes. PostgreSQL aborts a conflicting update with a serialization error, while InnoDB applies the update against the latest committed row. This post compares how both engines store row versions, evaluate snapshots, and handle write conflicts, Write Skew, and long-running transactions.

> Target versions are **PostgreSQL 17/18** and **MySQL 8.4 LTS (InnoDB)**. I ran the PostgreSQL tuple header (`ctid`, `xmin`, `xmax`) and `pg_current_snapshot()` checks directly in `PostgreSQL 19.0 (PGlite 0.6.3)`. Multi-session `REPEATABLE READ` conflicts (`40001`), `SERIALIZABLE` SSI Write Skew, and InnoDB Read View and purge behavior follow the official PostgreSQL 17/18 and MySQL 8.4 Reference Manual specifications.
{: .prompt-info }

## Why REPEATABLE READ behaves differently across engines

When you first study the ANSI SQL isolation table, it's easy to assume that a named isolation level guarantees identical behavior across every relational database. That assumption breaks down quickly once you migrate a service from MySQL InnoDB to PostgreSQL, or operate both engines side by side. Run the exact same balance-deduction logic under `REPEATABLE READ`, and PostgreSQL rejects a competing write with `could not serialize access due to concurrent update`. InnoDB runs without an error, either applying both deductions or silently overwriting the earlier commit depending on how the `UPDATE` statement is written.

The split happens because the ANSI SQL-92 standard only defines which read anomalies an isolation level must prevent—Dirty Read, Non-Repeatable Read, and Phantom Read—without prescribing how an engine should implement concurrency control. Early textbooks assumed lock-based two-phase locking (2PL), whereas modern PostgreSQL and InnoDB both implement **MVCC (Multi-Version Concurrency Control)** so ordinary reads don't block writes. Even though both use MVCC, they disagree on three core design choices: where old row versions live, when a transaction fixes its snapshot, and what happens when a transaction updates a row modified after that snapshot began.

Relying on the isolation level name alone isn't enough to prevent data corruption or production incidents. You need to know whether plain `SELECT` and `UPDATE` read the same row version in your engine, how write conflicts surface to the application, and how a single long-lived transaction can stall cleanup and degrade latency across the entire database.

## PostgreSQL heap-based MVCC and snapshot visibility

PostgreSQL never updates a row in place. Every `UPDATE` appends a brand-new tuple version to the **heap** and marks the old tuple as expired. A `DELETE` doesn't erase bytes immediately either; it just stamps the tuple header so readers and writers can proceed concurrently without blocking each other.

Each heap tuple carries system fields that drive visibility checks:

- **`xmin`**: The transaction ID (`xid`) that created this tuple version via `INSERT` or `UPDATE`.
- **`xmax`**: The transaction ID that deleted or replaced this tuple. An active, unlocked tuple leaves `xmax` at `0`.
- **`ctid`**: The physical `(page, offset)` location inside the heap. Because `UPDATE` writes a new tuple, `ctid` changes after every update.
- **`t_infomask` hint bits**: Flags inside the tuple header that cache whether `xmin` or `xmax` committed or rolled back.

Before executing a query, PostgreSQL captures a **snapshot** formatted as `xmin:xmax:xip_list`. Here `xmin` is the oldest transaction ID still running, `xmax` is the next unassigned transaction ID, and `xip_list` lists every transaction currently in progress between `xmin` and `xmax`. When scanning the heap, PostgreSQL treats a tuple as visible only if its `xmin` committed before the snapshot and its `xmax` is either empty or not yet visible. On the first read of a freshly written tuple, PostgreSQL checks the transaction status log (CLOG, `pg_xact`) and writes the outcome back into the tuple's hint bits so subsequent reads skip the CLOG lookup. That's why even a read-only `SELECT` can dirty heap pages and trigger background disk writes.

```mermaid
flowchart TD
    A["Transaction reads a row"] --> B{"Storage engine"}
    B -->|"PostgreSQL"| C["Compare heap tuple xmin, xmax against snapshot"]
    B -->|"InnoDB"| D["Compare clustered index DB_TRX_ID against Read View"]
    D --> E["If invisible, walk DB_ROLL_PTR undo chain"]
    C --> F["Return visible row version"]
    E --> F
```

Once no active snapshot can see an old tuple (a Dead Tuple), **`VACUUM` and `autovacuum`** reclaim its space. If a long-running transaction pins an old `backend_xmin`, `VACUUM` can't remove any Dead Tuples created after that horizon. Tables and indexes grow steadily—a problem known as **bloat**—and sequential or index scans have to wade through dead versions. Because PostgreSQL uses 32-bit transaction IDs that wrap around, starving `VACUUM` long enough also delays tuple freezing and risks **Transaction ID Wraparound**. PostgreSQL 17 replaced `VACUUM`'s fixed-size dead-tuple array with a dynamic `TidStore`, cutting memory overhead and reducing repeated index passes on large tables, but an old pinned snapshot still blocks reclamation just as before.

## InnoDB undo log MVCC and Read View mechanics

MySQL 8.4 LTS InnoDB takes the opposite storage layout. When you run an `UPDATE`, InnoDB modifies the record **in place inside the clustered index (the Primary Key B-Tree)** and writes the pre-update delta into the **undo log**. Only the newest version lives in the main table; older versions form a linked list in the undo log.

InnoDB attaches hidden system columns to every clustered index record:

- **`DB_TRX_ID` (6 bytes)**: The transaction ID that last inserted or updated the row.
- **`DB_ROLL_PTR` (7 bytes)**: A rollback pointer to the previous undo log record for this row.
- **`DB_ROW_ID` (6 bytes)**: An internal row identifier generated automatically when a table has no explicit Primary Key or `NOT NULL UNIQUE` index.

For a consistent nonlocking read, InnoDB evaluates row visibility using a **Read View**. A Read View records the list of active transaction IDs (`m_ids`), the lowest active ID (`m_up_limit_id`, low-water mark), and the next transaction ID to be assigned (`m_low_limit_id`, high-water mark). InnoDB checks a row's `DB_TRX_ID` against these bounds:

1. If `DB_TRX_ID` matches the current transaction's own ID, or if `DB_TRX_ID < m_up_limit_id`, the version committed before the Read View was created and is visible.
2. If `DB_TRX_ID >= m_low_limit_id`, a transaction that started after the Read View wrote this version, so it's invisible.
3. If `DB_TRX_ID` falls between `m_up_limit_id` and `m_low_limit_id`, InnoDB checks `m_ids`. If present, that transaction was still uncommitted when the Read View started, so the row is invisible; otherwise, it's visible.

When the current record isn't visible, InnoDB follows `DB_ROLL_PTR` backward through the undo chain until it reconstructs a version that passes the Read View test. Secondary index leaf pages don't store `DB_TRX_ID`, so InnoDB checks the page header's `PAGE_MAX_TRX_ID`. If that ID is newer than the Read View, even a covering index scan must fall back to the clustered index to verify visibility.

Two subtleties trip up engineers most often in production: **when InnoDB creates the Read View** and **how Current Reads bypass it**. According to the MySQL 8.4 Reference Manual, `REPEATABLE READ` does *not* create its Read View at `START TRANSACTION`; it creates it on the **first consistent nonlocking `SELECT`**. Meanwhile, `UPDATE`, `DELETE`, `SELECT ... FOR UPDATE`, and `SELECT ... FOR SHARE` don't use the Read View at all. They perform a **Current Read** against the latest committed record in the clustered index and acquire row locks.

Background **purge threads** clean up undo log records once no active Read View needs them. In `SHOW ENGINE INNODB STATUS`, **`History list length`** reports the number of unpurged undo log transaction entries. If a long-running `REPEATABLE READ` transaction holds onto an old Read View, purge stalls and `History list length` can climb into the hundreds of thousands or millions. Every subsequent read then walks a longer undo chain, driving up CPU usage, I/O latency, and undo tablespace size.

## Isolation anomalies and PostgreSQL vs. InnoDB comparison

The SQL standard frames isolation around Dirty Read, Non-Repeatable Read, and Phantom Read, but MVCC systems also require paying close attention to **Lost Update** and **Write Skew**:

- **Dirty Read**: Reading uncommitted changes from another transaction.
- **Non-Repeatable Read**: Reading the same row twice inside one transaction and getting different values because another transaction committed in between.
- **Phantom Read**: Running the same range query twice and seeing rows appear or disappear due to concurrent inserts or deletes.
- **Lost Update**: Two transactions read the same row, compute new values independently, and the second commit overwrites the first.
- **Write Skew**: Two transactions read overlapping data from the same snapshot, then update **different rows**, breaking a multi-row invariant (such as "at least one doctor must stay on call").

Comparing PostgreSQL 17/18 and MySQL 8.4 LTS side by side makes the behavioral differences clear:

| Dimension | PostgreSQL 17 / 18 | MySQL 8.4 LTS (InnoDB) |
| :--- | :--- | :--- |
| Default isolation level | `READ COMMITTED` | `REPEATABLE READ` |
| Old version storage | Heap pages (append-only tuples) | Undo log (in-place clustered index update) |
| Version cleanup | `VACUUM` / `autovacuum` (`TidStore` since PG 17) | Background purge threads |
| `READ UNCOMMITTED` | Identical to `READ COMMITTED` (no Dirty Read) | Allows Dirty Read |
| `READ COMMITTED` snapshot | New snapshot per SQL statement | New Read View per consistent read |
| `REPEATABLE READ` snapshot | Fixed at first non-control statement | Fixed at first consistent nonlocking `SELECT` |
| `REPEATABLE READ` write conflict | Aborts with `SQLSTATE 40001` | `UPDATE` runs as Current Read on latest commit |
| `REPEATABLE READ` phantoms | Prevented by snapshot reads | Read View for plain `SELECT`; gap/next-key locks for locking range reads |
| Write Skew protection | Blocked only at `SERIALIZABLE` (SSI, `40001`) | Blocked at `SERIALIZABLE` or with explicit locks |

The sharpest contrast is **write-conflict handling under `REPEATABLE READ`**. PostgreSQL enforces strict Snapshot Isolation with a First-Committer-Wins rule: if another transaction commits a change to a row after your snapshot began, your `UPDATE` fails immediately with `SQLSTATE 40001`. InnoDB lets plain `SELECT` read from the old Read View while `UPDATE` operates on the latest committed row, so the value you read and the value you overwrite can belong to different points in time.

**When not to raise the isolation level:** Switching PostgreSQL to `REPEATABLE READ` or `SERIALIZABLE` makes serialization failures (`40001`) a normal part of everyday traffic. Without an idempotent retry loop in the application layer, raising the isolation level turns healthy concurrency into 500 errors. Long-running `REPEATABLE READ` transactions on read-heavy reporting endpoints also pin snapshots, triggering heap bloat in PostgreSQL and `History list length` spikes in InnoDB. And for hot single-row counters—inventory, coupon quotas, or account balances—raising isolation to `SERIALIZABLE` causes excessive aborts; staying on `READ COMMITTED` with an atomic relative update or explicit row lock delivers far better throughput and predictability.

## Inspecting PostgreSQL tuple versions and concurrent conflicts

To verify how PostgreSQL appends new heap tuples on update, I ran a minimal `account` table test in `PostgreSQL 19.0 (PGlite 0.6.3)` and inspected the system columns and snapshot boundary before and after an `UPDATE`.

```sql
CREATE TABLE account (
  id INTEGER PRIMARY KEY,
  balance INTEGER NOT NULL
);
INSERT INTO account (id, balance) VALUES (1, 1000);

SELECT ctid, xmin, xmax, balance FROM account WHERE id = 1;
SELECT pg_current_snapshot();

UPDATE account SET balance = 900 WHERE id = 1;

SELECT ctid, xmin, xmax, balance FROM account WHERE id = 1;
SELECT pg_current_snapshot();
```

Here is the actual output observed in `PostgreSQL 19.0 (PGlite 0.6.3)`:

```text
Before UPDATE: { ctid: '(0,1)', xmin: '662', xmax: '0', balance: 1000 } snapshot: 663:663:
After UPDATE:  { ctid: '(0,2)', xmin: '663', xmax: '0', balance: 900 }  snapshot: 664:664:
```

A single `UPDATE` moved row `id = 1` from physical location `(0,1)` to `(0,2)` and bumped `xmin` from `662` to `663`. The old `(0,1)` tuple remained in the heap with `xmax = 663` while `pg_current_snapshot()` advanced from `663:663:` to `664:664:`. Because this ran in a single session, `xip_list` after the second colon is empty.

PGlite runs a single-connection backend mutex, so concurrent transactions execute serially rather than interleaving. Because of that constraint, the two-session `REPEATABLE READ` conflict and `SERIALIZABLE` Write Skew walkthroughs below follow the official **PostgreSQL 17/18 documentation (`transaction-iso.html`) specification** rather than a live multi-session capture.

```sql
-- [Specification walkthrough: PostgreSQL 17/18 REPEATABLE READ]
-- Initial state: account(id=1, balance=1000)

-- Session A
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT balance FROM account WHERE id = 1; -- 1000 (snapshot anchored here)

-- Session B
BEGIN ISOLATION LEVEL REPEATABLE READ;
UPDATE account SET balance = balance - 300 WHERE id = 1;
COMMIT; -- commits balance = 700

-- Session A
SELECT balance FROM account WHERE id = 1; -- still 1000 from snapshot
UPDATE account SET balance = balance - 500 WHERE id = 1;
-- Specified behavior: ERROR: could not serialize access due to concurrent update (SQLSTATE 40001)
ROLLBACK;
```

Under `READ COMMITTED`, PostgreSQL would re-evaluate the updated row (via EvalPlanQual) and apply the deduction to `700`. Under `REPEATABLE READ`, PostgreSQL refuses to silently mix snapshot reads with newer writes and aborts Session A with `40001`.

Even so, `REPEATABLE READ` doesn't catch **Write Skew**. Suppose an `on_call` table has two doctors (`A` and `B`) currently on duty (`on_duty = true`), and business rules require at least one doctor to remain on call at all times.

```mermaid
sequenceDiagram
    participant T1 as "Tx T1 (Doctor A)"
    participant DB as "PostgreSQL DB"
    participant T2 as "Tx T2 (Doctor B)"

    T1->>DB: "SELECT count(*) (returns 2)"
    T2->>DB: "SELECT count(*) (returns 2)"
    T1->>DB: "UPDATE doctor='A' SET on_duty=false"
    T2->>DB: "UPDATE doctor='B' SET on_duty=false"
    T1->>DB: "COMMIT (succeeds)"
    T2->>DB: "COMMIT (RR succeeds, SSI fails 40001)"
```

Because `T1` and `T2` modify **different rows**, no row-level write conflict occurs. Under `REPEATABLE READ`, both transactions commit and zero doctors remain on call. To prevent Write Skew purely through isolation levels, PostgreSQL provides `SERIALIZABLE` via **SSI (Serializable Snapshot Isolation)**. Instead of blocking readers with locks, SSI tracks read-write antidependencies (`rw-antidependency`) using lightweight SIRead locks and aborts one transaction with `SQLSTATE 40001` as soon as it detects a dangerous cycle.

## Handling InnoDB current reads, Lost Update, and Write Skew

Running the same balance deduction against the **MySQL 8.4 LTS Reference Manual (`innodb-consistent-read.html`) specification** produces a very different outcome because InnoDB splits consistent reads from current reads.

```sql
-- [Specification walkthrough: MySQL 8.4 LTS InnoDB REPEATABLE READ]
-- Initial state: account(id=1, balance=1000)

-- Session A
SET TRANSACTION ISOLATION LEVEL REPEATABLE READ;
START TRANSACTION;
SELECT balance FROM account WHERE id = 1; -- 1000 (creates Read View)

-- Session B
SET TRANSACTION ISOLATION LEVEL REPEATABLE READ;
START TRANSACTION;
UPDATE account SET balance = balance - 300 WHERE id = 1;
COMMIT; -- updates clustered index to 700, writes 1000 to undo log

-- Session A
SELECT balance FROM account WHERE id = 1; -- still 1000 via undo chain
-- Case 1 (relative update): Current Read sees 700 -> 700 - 500 = 200
UPDATE account SET balance = balance - 500 WHERE id = 1;
-- Case 2 (absolute overwrite): app computes 1000 - 500 = 500 -> loses B's -300 (Lost Update)
-- UPDATE account SET balance = 500 WHERE id = 1;
COMMIT;
```

**Case 2** is where most production bugs hide. When application code (such as a JPA entity load-modify-save flow) reads `1000`, calculates `500` in memory, and issues `UPDATE account SET balance = 500`, InnoDB applies that write directly on top of `700`. Session B's `-300` deduction disappears with no error. Worse yet, if Session A runs another plain `SELECT` right after its `UPDATE`, it suddenly sees `500` because a transaction can always read rows stamped with its own `DB_TRX_ID`.

Rather than leaning on isolation levels alone, pick the concurrency control pattern that fits the operation:

| Strategy | Prevents | Best fit | Trade-offs |
| :--- | :--- | :--- | :--- |
| **Atomic relative update** (`balance = balance - 500 WHERE balance >= 500`) | Single-row Lost Update | Counters, inventory, wallet balances | Can't express multi-row invariants |
| **Pessimistic row lock** (`SELECT ... FOR UPDATE`) | Lost Update & Write Skew | High-contention payments, seat booking | Lock waits; InnoDB gap-lock deadlocks |
| **Optimistic lock** (`WHERE id = ? AND version = ?`) | Single-row Lost Update | Low-contention profile or order updates | Must check affected row count and retry |
| **PostgreSQL `SERIALIZABLE` (SSI)** | All anomalies including Write Skew | Complex multi-row business invariants | Requires `40001` retry; SIRead false positives |

When you use `SELECT ... FOR UPDATE` under InnoDB `REPEATABLE READ`, remember that InnoDB locks index ranges with gap and next-key locks—so even querying a nonexistent key can trigger a deadlock. I cover those lock ranges and deadlock logs in detail in [Diagnosing deadlocks with InnoDB gap and next-key locks](/en/posts/row-lock-gap-lock-deadlock-diagnosis/).

If you enable `REPEATABLE READ` or `SERIALIZABLE` in PostgreSQL, wrap the **entire transaction** in a `SQLSTATE 40001` retry boundary and keep non-idempotent side effects (external HTTP calls, message publishing) outside the transaction:

```kotlin
// Conceptual retry boundary outside a Spring / JDBC transaction for PostgreSQL SQLSTATE 40001
fun <T> executeWithSerializationRetry(maxAttempts: Int = 3, block: () -> T): T {
    repeat(maxAttempts) { attempt ->
        try {
            return block() // starts a fresh transaction and snapshot on each attempt
        } catch (e: DataAccessException) {
            if (findSqlState(e) != "40001" || attempt == maxAttempts - 1) throw e
            Thread.sleep(20L * (attempt + 1))
        }
    }
    error("Unreachable")
}
```

In a real Spring service, place this retry loop outside `TransactionTemplate` or a separate `@Transactional(isolation = Isolation.SERIALIZABLE)` bean so every retry acquires a fresh connection and a fresh snapshot.

## Production pitfalls and long-transaction checklist

> Warning: Under InnoDB `REPEATABLE READ`, the Read View starts at the first consistent nonlocking read, not at `START TRANSACTION`. If a backup or settlement job needs a snapshot anchored to the exact start of the transaction, run `START TRANSACTION WITH CONSISTENT SNAPSHOT`. Watch `History list length` in `SHOW ENGINE INNODB STATUS` and `backend_xmin` in PostgreSQL's `pg_stat_activity`—either value staying elevated signals that a long-running transaction is blocking version cleanup.
{: .prompt-warning }

Most MVCC outages in production don't come from picking the wrong isolation level; they come from **transactions left open too long**. Calling an external HTTP API inside a database transaction or leaving a failed batch job `idle in transaction` prevents both engines from reclaiming old versions. PostgreSQL accumulates uncollected Dead Tuples and bloats tables even while `autovacuum` runs, and InnoDB builds up a massive `History list length` that slows every read forced to walk the undo chain.

When latency climbs or storage grows unexpectedly, start with these diagnostic queries to spot pinned snapshots:

```sql
-- PostgreSQL: find active or idle transactions pinning an old snapshot
SELECT pid, usename, state, xact_start, backend_xmin,
       now() - xact_start AS duration, left(query, 80) AS query_head
FROM pg_stat_activity
WHERE backend_xmin IS NOT NULL
ORDER BY xact_start ASC;

SHOW idle_in_transaction_session_timeout;

-- MySQL 8.4 LTS: inspect isolation level, long-running transactions, and History list length
SELECT @@transaction_isolation;
SELECT trx_id, trx_state, trx_started, trx_isolation_level, trx_rows_modified
FROM information_schema.innodb_trx
ORDER BY trx_started ASC;

SHOW ENGINE INNODB STATUS;
```

Before shipping concurrent write paths or long-running batch queries, I run through five checks:

- [ ] Do the database defaults (`READ COMMITTED` in PostgreSQL, `REPEATABLE READ` in InnoDB) match your ORM and connection pool settings?
- [ ] Does every Read-Modify-Write path use a relative update, `SELECT ... FOR UPDATE`, or an optimistic `version` check?
- [ ] If PostgreSQL runs at `REPEATABLE READ` or `SERIALIZABLE`, does an outer retry loop handle `SQLSTATE 40001` cleanly and idempotently?
- [ ] Are external network calls kept out of database transactions, with `idle_in_transaction_session_timeout` enabled as a guardrail?
- [ ] Are `pg_stat_activity.backend_xmin` age and InnoDB `History list length` / `innodb_trx` wired into production alerts?

### References

{% linkpreview "https://www.postgresql.org/docs/18/transaction-iso.html" %}

{% linkpreview "https://dev.mysql.com/doc/refman/8.4/en/innodb-consistent-read.html" %}

{% linkpreview "https://dev.mysql.com/doc/refman/8.4/en/innodb-multi-versioning.html" %}
