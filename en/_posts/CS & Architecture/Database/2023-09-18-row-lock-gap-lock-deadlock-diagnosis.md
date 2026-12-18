---
title: "Diagnosing deadlocks with InnoDB gap and next-key locks"
description: "Compare MySQL 8.4 InnoDB gap and next-key lock intervals with PostgreSQL 18 row lock modes, and learn how to read deadlock logs and prevent lock contention."
date: 2023-09-18 10:00:00 +0900
tags: [database, transaction, concurrency, troubleshooting]
alt_url: /posts/row-lock-gap-lock-deadlock-diagnosis/
mermaid: true
---

> Running `SELECT ... FOR UPDATE` on a key that doesn't exist can trigger deadlock error `1213` in MySQL InnoDB while letting duplicate inserts slip through in PostgreSQL. This post breaks down how MySQL 8.4 LTS InnoDB calculates gap and next-key lock intervals, how PostgreSQL 18 stores row locks in heap tuple headers, and how to inspect and prevent deadlocks in production.

> Reference versions: MySQL 8.4 LTS (InnoDB `REPEATABLE READ`) and PostgreSQL 18 official documentation. The PostgreSQL `INSERT ... ON CONFLICT` and `LockRows` plan outputs below were executed locally on `PostgreSQL 19.0 (PGlite 0.6.3)`. InnoDB gap-lock behavior and two-session contention scenarios follow the official MySQL 8.4 and PostgreSQL 18 specifications.
{: .prompt-info }

## Why locking a missing row triggers a deadlock

In a seat-reservation toy project from a study group, I wrote an "insert if not reserved" flow inside a single transaction. First, I ran `SELECT ... FOR UPDATE` on the requested `seat_no` to check whether someone had already claimed it. If zero rows came back, I ran `INSERT` to book the seat. It looked like a textbook pessimistic lock, and every single-request test passed without a hitch.

Under a load test, two concurrent requests targeted the same empty seat and broke in ways I didn't expect. On MySQL InnoDB (`REPEATABLE READ`), one transaction failed immediately with `Deadlock found when trying to get lock; try restarting transaction` (error `1213`). Neither transaction had touched an existing row, yet both sessions stalled waiting on each other until InnoDB rolled one back.

Running the same code against PostgreSQL (`READ COMMITTED`) produced the opposite failure. No deadlock occurred, and before I added a unique constraint to the schema, both inserts succeeded and created two reservations for the same seat. One engine deadlocked over a row that wasn't there, while the other locked nothing at all and allowed duplicate data.

Both surprises come from a single misconception about what a row lock actually locks. Developers tend to picture a lock attached to an abstract table row. In reality, InnoDB locks B-tree index records and the empty intervals between them, whereas PostgreSQL records lock ownership directly inside the header of physical heap tuples that already exist on disk. Because the two engines lock completely different structures, their concurrency behavior diverges sharply on missing keys, range scans, and unindexed updates.

## How InnoDB index locks and next-key intervals work

According to the MySQL 8.4 Reference Manual, InnoDB row-level locks are **index-record locks**, not standalone table-row locks. Even if you create a table with no explicit indexes, InnoDB builds a hidden clustered index (`GEN_CLUST_INDEX`) and places every row lock on that index. Under `REPEATABLE READ`, InnoDB prevents phantom reads by combining four index-level lock types:

- **Record lock**: Locks a single existing index record (`REC_NOT_GAP` in `performance_schema.data_locks`).
- **Gap lock**: Locks the empty space between index records, before the first record, or after the last record. Its only job is to block other transactions from inserting new records into that interval.
- **Next-key lock**: Combines a record lock on an index entry with a gap lock on the interval immediately preceding it. This half-open interval is InnoDB's default lock unit for locking reads (`FOR UPDATE`, `FOR SHARE`) and range updates under `REPEATABLE READ`.
- **Insert intention lock**: A specialized gap lock acquired right before an `INSERT`. Multiple transactions inserting into different positions within the same gap don't block each other—they only block if another transaction already holds a plain gap lock covering that range.

At the table level, InnoDB pairs these with **intention locks** (`IS` for shared intention, `IX` for exclusive intention). Before acquiring a row lock, a transaction places `IS` or `IX` on the table so table-wide operations such as DDL or `LOCK TABLES` can detect conflicts immediately without scanning every locked row.

Concrete index values make next-key intervals much easier to reason about. Following the classic example from the MySQL 8.4 documentation, suppose an index contains the values `10`, `11`, `13`, and `20`. InnoDB partitions the key space into five next-key intervals:

```text
(-∞, 10]   -- next-key lock on record 10
(10, 11]   -- next-key lock on record 11
(11, 13]   -- next-key lock on record 13
(13, 20]   -- next-key lock on record 20
(20, +∞)   -- lock on the page's supremum pseudo-record
```

Pay close attention to `(20, +∞)`. Because no user record exists past `20`, InnoDB locks the **supremum pseudo-record** at the end of the index page. Any locking scan above the highest key—such as `WHERE id > 20 FOR UPDATE`—locks `supremum` to block new rows greater than `20`.

The compatibility matrix below shows why missing-key lookups deadlock: **two gap locks are compatible with each other, but an insert intention lock conflicts with any existing gap lock held by another transaction.**

| Held lock \ Requested lock | Record (`S`) | Record (`X`) | Gap (`S,GAP` / `X,GAP`) | Insert Intention |
| :--- | :--- | :--- | :--- | :--- |
| **Record (`S`)** | Compatible | Conflict | Compatible | Compatible |
| **Record (`X`)** | Conflict | Conflict | Compatible | Compatible |
| **Gap (`S,GAP` / `X,GAP`)** | Compatible | Compatible | **Compatible** | **Conflict (waits)** |
| **Insert Intention** | Compatible | Compatible | Compatible | Compatible |

Because gap locks only block inserts, `S,GAP` and `X,GAP` behave identically. Transaction B can acquire `X,GAP` on an interval where Transaction A already holds `X,GAP` without waiting. The collision happens when either transaction runs `INSERT` and requests an insert intention lock inside that gap.

Which lock InnoDB chooses depends on the index type and whether the target key exists:

```mermaid
flowchart TD
    Q["Run SELECT ... FOR UPDATE"] --> U{"Equality (=) on<br/>a unique index?"}
    U -->|"Yes"| E{"Does the key<br/>exist?"}
    E -->|"Yes"| R["Acquire Record Lock only<br/>(X,REC_NOT_GAP)"]
    E -->|"No"| G["Acquire Gap Lock on<br/>surrounding interval (X,GAP)"]
    U -->|"No (non-unique/range)"| N["Acquire Next-Key Locks<br/>across scan + trailing Gap"]
```

InnoDB shrinks a next-key lock to a record lock (`X,REC_NOT_GAP`) only on a unique-index equality lookup where the row exists. A missing key acquires `X,GAP` before the next higher record. Non-unique indexes and range predicates (`BETWEEN`, `>=`, `<`) place next-key locks across scanned records plus the trailing gap, blocking far more inserts than expected.

## How a missing-key lookup deadlocks two sessions

Applying those compatibility rules to the seat-reservation table exposes the exact deadlock cycle. Suppose `seat_reservation` has a unique index on `seat_no` containing only `A-10` and `A-20`. Two sessions, Transaction A and Transaction B, try to book the empty seat `A-12` at the same time under MySQL 8.4 `REPEATABLE READ`:

1. Transaction A runs `SELECT * FROM seat_reservation WHERE seat_no = 'A-12' FOR UPDATE`. Because `A-12` isn't in the index, InnoDB places an `X,GAP` lock on the interval `(A-10, A-20)` before record `A-20` and returns zero rows.
2. Transaction B runs the exact same query. InnoDB requests `X,GAP` on `(A-10, A-20)`. Because gap locks are mutually compatible, Transaction B acquires the same gap lock immediately and also receives zero rows.
3. Transaction A runs `INSERT INTO seat_reservation (seat_no, user_id) VALUES ('A-12', 101)`. InnoDB requests `X,INSERT_INTENTION` inside `(A-10, A-20)`, which conflicts with Transaction B's `X,GAP` lock, so Transaction A blocks.
4. Transaction B runs `INSERT INTO seat_reservation (seat_no, user_id) VALUES ('A-12', 202)` and requests `X,INSERT_INTENTION` in the same gap. It conflicts with Transaction A's `X,GAP` lock, so Transaction B blocks as well.

At that moment, A waits for B to release its gap lock while B waits for A to release its gap lock—a classic circular wait.

```mermaid
sequenceDiagram
    participant A as Transaction A
    participant DB as InnoDB (RR)
    participant B as Transaction B
    A->>DB: "WHERE seat_no='A-12' FOR UPDATE"
    DB-->>A: "0 rows, holds X,GAP on (A-10, A-20)"
    B->>DB: "WHERE seat_no='A-12' FOR UPDATE"
    DB-->>B: "0 rows, holds compatible X,GAP"
    A->>DB: "INSERT 'A-12' (requests INSERT_INTENTION)"
    B->>DB: "INSERT 'A-12' (requests INSERT_INTENTION)"
    DB-->>B: "Deadlock detected -> Error 1213 rollback"
```

With `innodb_deadlock_detect = ON` (default in MySQL 8.4), InnoDB detects the cycle immediately, rolls back the smaller transaction (fewer rows modified), and returns `ERROR 1213 (40001)`. When both modified zero rows, either one can be rolled back; once it drops its gap lock, the other `INSERT` proceeds.

Lowering MySQL to `READ COMMITTED` disables gap locking for searches and index scans, which avoids this deadlock. Gap locks still apply during **foreign-key checks** and **duplicate-key checks**, though. Before changing isolation levels, confirm `ROW` binary logging and check whether any code relies on `REPEATABLE READ` snapshots. See [transaction isolation levels and MVCC in PostgreSQL and InnoDB](/en/posts/transaction-isolation-level-mvcc/) for snapshot differences across both engines.

## PostgreSQL row locking internals and its four lock modes

PostgreSQL didn't deadlock on the same code because it stores row locks in a completely different way. Rather than keeping a separate in-memory lock table of index records and gaps, **PostgreSQL writes row lock state directly into each physical heap tuple's header—specifically the `xmax` field and `infomask` flags**.

Two architectural consequences follow immediately. First, locking millions of rows in PostgreSQL never exhausts lock-table memory or triggers lock escalation, because the metadata lives on the heap pages themselves. Second, **if no heap tuple exists, there is nowhere to write a lock.** Running `SELECT ... FOR UPDATE` on a missing key in PostgreSQL returns zero rows and leaves zero locks behind. When multiple concurrent transactions need to hold shared row locks on the same tuple, PostgreSQL can't fit multiple transaction IDs into a single `xmax` slot, so it allocates a **MultiXact ID** that represents the group of lock holders and stores that ID in `xmax`.

The PostgreSQL 18 explicit locking documentation defines **four row-level lock modes**, designed primarily to prevent unnecessary contention between regular updates and foreign-key checks:

| Row lock mode | Primary use case | Conflicts with | Compatible with |
| :--- | :--- | :--- | :--- |
| **`FOR UPDATE`** | `DELETE`, or `UPDATE` that modifies primary/unique key columns | All four modes | None |
| **`FOR NO KEY UPDATE`** | Default lock for `UPDATE` that doesn't change key columns | `FOR UPDATE`, `FOR NO KEY UPDATE`, `FOR SHARE` | **`FOR KEY SHARE`** |
| **`FOR SHARE`** | Shared lock preventing updates or deletes on the selected row | `FOR UPDATE`, `FOR NO KEY UPDATE` | `FOR SHARE`, `FOR KEY SHARE` |
| **`FOR KEY SHARE`** | Automatically acquired on parent rows during child `INSERT`/`UPDATE` foreign-key checks | **`FOR UPDATE` only** | `FOR NO KEY UPDATE`, `FOR SHARE`, `FOR KEY SHARE` |

That distinction matters on tables with foreign keys. Updating a non-key column like `last_login_at` on `users` with `FOR NO KEY UPDATE` lets concurrent child `orders` inserts (`FOR KEY SHARE`) run without blocking. Using `FOR UPDATE` by default forces foreign-key checks to queue unnecessarily.

Two wait-control clauses further tune `LockRows`:

- **`NOWAIT`**: Fails immediately with `SQLSTATE 55P03` (`lock_not_available`) instead of waiting on a locked row.
- **`SKIP LOCKED`**: Skips locked rows and returns the next unlocked row—ideal for multi-worker job queues, but never safe for billing or reporting queries that need a complete view.

I verified missing-key `FOR UPDATE`, `INSERT ... ON CONFLICT DO NOTHING`, and `SKIP LOCKED` / `NOWAIT` plans locally on `PostgreSQL 19.0 (PGlite 0.6.3)`:

```sql
CREATE TABLE seat_reservation (
  id SERIAL PRIMARY KEY,
  seat_no VARCHAR(20) NOT NULL UNIQUE,
  user_id INTEGER NOT NULL
);

SELECT * FROM seat_reservation WHERE seat_no = 'A-12' FOR UPDATE;

INSERT INTO seat_reservation (seat_no, user_id)
VALUES ('A-12', 101)
ON CONFLICT (seat_no) DO NOTHING
RETURNING *;

INSERT INTO seat_reservation (seat_no, user_id)
VALUES ('A-12', 202)
ON CONFLICT (seat_no) DO NOTHING
RETURNING *;
```

Here is the observed output from the single-session `PostgreSQL 19.0 (PGlite 0.6.3)` run:

```text
SELECT ... FOR UPDATE (missing key) rowCount: 0
1st INSERT ON CONFLICT DO NOTHING RETURNING *: [ { id: 1, seat_no: 'A-12', user_id: 101 } ]
2nd INSERT ON CONFLICT DO NOTHING RETURNING *: []
```

The missing-key `FOR UPDATE` returned `0` rows with nothing to lock. With `UNIQUE` on `seat_no`, the first `INSERT ... ON CONFLICT DO NOTHING RETURNING *` returned the inserted row, and the second duplicate attempt returned an empty set without throwing a deadlock or duplicate-key error. Because PGlite runs a single-connection backend, it doesn't interleave two concurrent sessions; under real concurrency, PostgreSQL 18 uses **speculative insertion** internally—when two sessions race to insert the same unique key, the second waits briefly for the first to commit or abort and then cleanly resolves the `DO NOTHING` or `DO UPDATE` branch.

Next, I checked how `EXPLAIN` plans `FOR UPDATE SKIP LOCKED` and `FOR NO KEY UPDATE NOWAIT` on a 100-row `job_queue` table indexed on `(status, id)`:

```sql
EXPLAIN SELECT id, payload
FROM job_queue
WHERE status = 'READY'
ORDER BY id
LIMIT 1
FOR UPDATE SKIP LOCKED;

EXPLAIN SELECT id, payload
FROM job_queue
WHERE status = 'READY'
ORDER BY id
LIMIT 1
FOR NO KEY UPDATE NOWAIT;
```

Both statements produced the same node hierarchy, placing `LockRows` directly beneath `Limit`:

```text
Limit  (cost=0.14..0.25 rows=1 width=16)
  ->  LockRows  (cost=0.14..10.89 rows=100 width=16)
        ->  Index Scan using idx_job_queue_status_id on job_queue  (cost=0.14..9.89 rows=100 width=16)
              Index Cond: (status = 'READY'::text)
```

`Limit` sits above `LockRows`, so `SKIP LOCKED` keeps scanning candidates until it locks one row. Under two-session contention, `NOWAIT` raises `SQLSTATE 55P03` immediately (per PostgreSQL 18 docs; not reproduced locally due to PGlite's single-connection limit).

## Comparing InnoDB and PostgreSQL locking and common anti-patterns

Putting both engines side by side across everyday query shapes makes the operational trade-offs clear:

| Scenario | MySQL 8.4 InnoDB (`RR`) | PostgreSQL 18 (`RC`) | Recommended approach |
| :--- | :--- | :--- | :--- |
| **Lock existing row by PK / unique key** | Record lock (`X,REC_NOT_GAP`) | Heap tuple `xmax` lock | Safe as-is (use `FOR NO KEY UPDATE` in PG when keys don't change) |
| **Locking read on a missing key** | Gap lock (`X,GAP`) -> deadlock (`1213`) risk on concurrent `INSERT` | Nothing locked (`0` rows returned) | **Unique constraint + `ON CONFLICT` or duplicate-key handling** |
| **Non-unique index range lock** | Next-key locks + trailing gap (may include `supremum`) | Locks matching heap tuples only | Narrow the range or evaluate InnoDB `READ COMMITTED` |
| **Unindexed `WHERE` on `UPDATE`/`DELETE`** | Full clustered index scan locking every scanned record and gap | Locks matching rows only (still a full table scan) | Add an index on the filter column (mandatory on InnoDB) |
| **Child `INSERT` foreign-key check** | Shared (`S`) record lock on parent index entry | `FOR KEY SHARE` on parent tuple | Use `FOR NO KEY UPDATE` on parent non-key updates in PG |
| **Deadlock detection** | Immediate (`innodb_deadlock_detect = ON`), error `1213` | Checked after `deadlock_timeout` (default `1s`), `40P01` | Consistent PK lock ordering + bounded retry |
| **Non-blocking lock control** | Supports `NOWAIT` and `SKIP LOCKED` | Supports `NOWAIT` (`55P03`) and `SKIP LOCKED` | `SKIP LOCKED` for job queues; `NOWAIT` for fast fail |

The single biggest anti-pattern to eliminate is **implementing "check then insert" with `SELECT ... FOR UPDATE`**. It fails on both engines for opposite reasons: InnoDB deadlocks on gap-lock upgrades, and PostgreSQL permits duplicate rows unless a unique constraint stops them. You should also never treat InnoDB gap locks as a domain-level uniqueness mechanism. Gap locking is an internal engine safeguard against phantoms—the moment someone switches the database to `READ COMMITTED` or migrates to PostgreSQL, any business invariant that quietly leaned on gap locks breaks.

For uniqueness rules like seat reservations, one-per-user coupon claims, or idempotency keys, declare a `UNIQUE` constraint in the schema and go straight to `INSERT`. In PostgreSQL, `INSERT ... ON CONFLICT DO NOTHING RETURNING *` tells you in one round trip whether your request won the slot. In MySQL, catch duplicate-key error `1062` at the application boundary and treat it as an already-claimed resource; only reach for `INSERT ... ON DUPLICATE KEY UPDATE` when you genuinely need an upsert and have verified its lock footprint.

## Diagnosing deadlocks and verifying lock behavior

When deadlocks or sudden lock waits hit production, guessing usually makes things worse. Start with the built-in lock views and logs on each engine.

In MySQL 8.4 LTS, four commands cover both historical deadlocks and live lock waits:

```sql
-- 1. Most recent deadlock report (LATEST DETECTED DEADLOCK section)
SHOW ENGINE INNODB STATUS\G

-- 2. All currently held and waiting InnoDB locks (MySQL 8.4)
SELECT engine_transaction_id, object_name, index_name,
       lock_type, lock_mode, lock_status, lock_data
FROM performance_schema.data_locks
ORDER BY engine_transaction_id, lock_type;

-- 3. Who is blocking whom right now
SELECT waiting_trx_id, waiting_query, blocking_trx_id, blocking_query
FROM sys.innodb_lock_waits\G

-- 4. Persist every deadlock to the MySQL error log
SET GLOBAL innodb_print_all_deadlocks = ON;
```

Because `SHOW ENGINE INNODB STATUS\G` keeps only the **single most recent deadlock**, enabling `innodb_print_all_deadlocks = ON` in production is non-negotiable if you want a full history. When reading the `LATEST DETECTED DEADLOCK` section, skip the raw page hex dumps and trace four markers in order (per MySQL 8.4 documentation):

1. **`*** (1) TRANSACTION:` and `*** (2) TRANSACTION:`**: Check each transaction ID, its active SQL statement, and its table/lock counts.
2. **`*** (1) HOLDS THE LOCK(S):`** and **`*** (2) HOLDS THE LOCK(S):`**: Look for the index name and lock mode. Seeing `lock_mode X locks gap before rec` confirms a held gap lock.
3. **`*** (1) WAITING FOR THIS LOCK TO BE GRANTED:`** and **`*** (2) WAITING FOR THIS LOCK TO BE GRANTED:`**: Seeing `lock_mode X locks gap before rec insert intention waiting` confirms the transaction stalled waiting on the other session's gap lock.
4. **`*** WE ROLL BACK TRANSACTION (N)`**: Identifies which transaction InnoDB chose as the rollback victim.

For live contention in `performance_schema.data_locks`, read `lock_mode` alongside `lock_status` and `lock_data` whenever `lock_type = 'RECORD'`:

| `lock_mode` value | Meaning | How to read it |
| :--- | :--- | :--- |
| `X,REC_NOT_GAP` / `S,REC_NOT_GAP` | Record lock | Locks only the single key listed in `lock_data` |
| `X,GAP` / `S,GAP` | Gap lock | Locks the open interval immediately before `lock_data` |
| `X` / `S` (no suffix) | Next-key lock | Locks `lock_data` plus the preceding gap; if `lock_data = 'supremum pseudo-record'`, it locks the open gap after the last user record |
| `X,GAP,INSERT_INTENTION` | Insert intention lock | When `lock_status = 'WAITING'`, an `INSERT` is blocked by another transaction's gap lock |

In PostgreSQL 18, join `pg_stat_activity` with `pg_locks` and `pg_blocking_pids()` to map out active blocking chains:

```sql
SELECT a.pid,
       pg_blocking_pids(a.pid) AS blocked_by,
       a.state,
       l.locktype,
       l.relation::regclass AS rel,
       l.mode,
       l.granted,
       left(a.query, 120) AS query
FROM pg_stat_activity a
JOIN pg_locks l ON l.pid = a.pid
WHERE NOT l.granted
   OR cardinality(pg_blocking_pids(a.pid)) > 0
ORDER BY a.pid;
```

For post-incident analysis, enable `log_lock_waits = on` in `postgresql.conf`. PostgreSQL doesn't run deadlock detection on every lock wait; it waits until a session has been blocked for `deadlock_timeout` (default `1s`), then checks for cycles and logs wait details if `log_lock_waits` is enabled. That saves CPU under normal traffic, but it also means a real deadlock takes at least one second before returning `ERROR: deadlock detected` (`SQLSTATE 40P01`).

## Production pitfalls and deadlock prevention checklist

> In MySQL InnoDB, an `UPDATE` or `DELETE` with an unindexed `WHERE` clause scans the entire clustered index and locks every scanned record and gap along the way. One careless batch `UPDATE` can freeze writes across the whole table. Because `innodb_lock_wait_timeout` defaults to `50` seconds, the incident often shows up as stalled requests and timeouts rather than an immediate deadlock error.
{: .prompt-warning }

The most dangerous operational failure isn't a single rolled-back deadlock—it's **lock waits cascading into connection pool exhaustion**. With InnoDB's 50-second `innodb_lock_wait_timeout` or PostgreSQL's unbounded default `lock_timeout = 0`, a traffic spike behind one locked row pins database connections to waiting threads. Within seconds, unrelated read endpoints can't borrow a connection from HikariCP and start failing with `Connection is not available`. Set `lock_timeout` and `innodb_lock_wait_timeout` to tight values aligned with your API SLA, and size your pool with lock waits in mind. I covered connection pool saturation and wait-time diagnosis in detail in [sizing HikariCP connection pools and diagnosing wait times](/en/posts/hikaricp-connection-pool-sizing/).

Keeping external HTTP calls—such as payment gateway approvals or webhook notifications—inside `@Transactional` boundaries is another reliable way to manufacture lock incidents. Every second an upstream API stalls is another second your transaction holds record and gap locks open. Move external I/O outside the transaction and keep the database transaction scoped strictly to short state transitions (for example, `PENDING` to `CONFIRMED`).

Finally, inconsistent lock ordering across code paths causes deadlocks on every RDBMS regardless of isolation level. If one service updates accounts `(1 -> 2)` while another updates `(2 -> 1)`, they will eventually collide. Always acquire multi-row locks in a deterministic ascending primary-key order—for example, `WHERE id IN (?, ?) ORDER BY id ASC FOR UPDATE`. Even with clean lock ordering and unique constraints, high-concurrency workloads can still hit occasional deadlocks, so wrap the transaction boundary in a bounded retry loop (two to three attempts with short jittered backoff) on MySQL `1213` and PostgreSQL `40P01`.

Thinking in terms of **which index interval is locked and for how long** instead of "which row is locked" makes database concurrency predictable. Before shipping locking queries, run through these five checks:

- [ ] Does the `WHERE` clause on every `FOR UPDATE`, `UPDATE`, and `DELETE` use an index, and do you know whether it acquires a record lock or a gap/next-key lock?
- [ ] Have you replaced every "select then insert" flow with a `UNIQUE` constraint plus `ON CONFLICT` (PostgreSQL) or duplicate-key `1062` handling (MySQL)?
- [ ] Do all multi-row update paths lock rows in the same ascending primary-key order?
- [ ] Are `innodb_print_all_deadlocks = ON` (MySQL) or `log_lock_waits = on` (PostgreSQL) and bounded lock timeouts configured in production?
- [ ] Does the application retry cleanly outside the transaction boundary on MySQL `1213` and PostgreSQL `40P01`?

### References

{% linkpreview "https://dev.mysql.com/doc/refman/8.4/en/innodb-locking.html" %}

{% linkpreview "https://dev.mysql.com/doc/refman/8.4/en/innodb-deadlocks.html" %}

{% linkpreview "https://www.postgresql.org/docs/18/explicit-locking.html" %}
