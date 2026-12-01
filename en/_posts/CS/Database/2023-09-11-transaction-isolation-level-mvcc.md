---
title: "Transaction isolation levels and MVCC in PostgreSQL and InnoDB"
description: "Reproducing Non-Repeatable Read and Lost Update across two sessions, and why MVCC makes REPEATABLE READ behave differently in PostgreSQL and InnoDB."
date: 2023-09-11 10:00:00 +0900
tags: [database, postgresql, transaction, concurrency]
alt_url: /posts/transaction-isolation-level-mvcc/
mermaid: true
---

> Two databases can share the exact same isolation level name and still give you completely different concurrency guarantees. This post reproduces read and write anomalies across two sessions and explains why PostgreSQL and InnoDB handle `REPEATABLE READ` differently under the hood.

> The comparison uses PostgreSQL and MySQL InnoDB. I reran the two-session examples on PostgreSQL 17.11 and MySQL 8.4.13 in isolated containers.
{: .prompt-info }

## Background

When I first learned the isolation matrix, I expected the same isolation name to behave the same way in both databases. A two-session test exposes a difference: PostgreSQL can reject a concurrent update at `REPEATABLE READ`, while InnoDB can update the current row even when a plain `SELECT` still sees its earlier value.

That discrepancy exists because the SQL standard only specifies which anomalies an isolation level must forbid—it leaves the storage and concurrency mechanism up to each engine. Both PostgreSQL and InnoDB rely on MVCC (Multi-Version Concurrency Control), yet they store old row versions in different places and resolve concurrent write conflicts in fundamentally different ways.

## How MVCC works under the hood

The core idea behind MVCC is keeping **multiple versions of a row so readers never block writers and writers never block readers**. Each transaction picks the row version that is visible according to its own snapshot.

```mermaid
flowchart TD
    A["Transaction reads a row"] --> B{"Storage engine"}
    B -->|"PostgreSQL"| C["Compare heap tuple xmin and xmax against snapshot"]
    B -->|"InnoDB"| D["Compare latest DB_TRX_ID against Read View"]
    D --> E["If not visible, follow DB_ROLL_PTR in undo log"]
    C --> F["Return visible row version"]
    E --> F
```

**PostgreSQL** doesn't update tuples in place. Every `UPDATE` writes a brand-new tuple into the heap and marks the old tuple as expired. Each tuple header stores `xmin` (the transaction ID that created it) and `xmax` (the transaction ID that deleted or replaced it). A snapshot records `(xmin, xmax, active transaction list)`. When a transaction scans a tuple, it checks whether `xmin` was committed before the snapshot and `xmax` is either empty or not yet visible. Old versions stay in the heap until `VACUUM` reclaims them.

**InnoDB** updates the row directly inside the clustered index and writes the previous version to the undo log. Every row carries two hidden system columns: `DB_TRX_ID` (the last transaction that modified the row) and `DB_ROLL_PTR` (a pointer to the previous record in the undo log). When a query reads a row whose `DB_TRX_ID` isn't visible to its Read View, InnoDB walks the undo chain backward until it reconstructs a visible version. Once no active Read View needs those old records, background purge threads clean them up.

PostgreSQL `READ COMMITTED` takes a new snapshot for each statement. At `REPEATABLE READ`, it uses the snapshot from its first non-transaction-control statement. InnoDB takes a new snapshot for each consistent read at `READ COMMITTED` and reuses the first consistent nonlocking read’s snapshot at `REPEATABLE READ`. A transaction can see its own writes. [PostgreSQL transaction isolation](https://www.postgresql.org/docs/15/transaction-iso.html) · [InnoDB consistent reads](https://dev.mysql.com/doc/refman/8.4/en/innodb-consistent-read.html)

## PostgreSQL vs. InnoDB comparison

| Aspect | PostgreSQL 15 | MySQL 8.0 InnoDB |
| :--- | :--- | :--- |
| Default isolation level | `READ COMMITTED` | `REPEATABLE READ` |
| Old version storage | Heap (append-only tuple) | Undo log |
| Cleanup mechanism | `VACUUM` / `autovacuum` | Purge threads |
| `READ UNCOMMITTED` | Behaves like `READ COMMITTED` | Allows dirty reads |
| Concurrent update conflict in RR | Throws `could not serialize access` | Updates against latest committed row |
| Phantoms in RR | Prevented by snapshot reads | Snapshot reads prevent them; locking range scans can protect the scanned gaps with gap or next-key locks |

The biggest behavioral split shows up in **how `REPEATABLE READ` handles concurrent write conflicts**. In PostgreSQL, if your transaction tries to update a row that another transaction committed after your snapshot was taken, PostgreSQL rejects the update and asks the application to retry. In InnoDB, plain `SELECT` uses the Read View (consistent read), whereas `UPDATE` and `SELECT ... FOR UPDATE` perform a **current read** against the latest committed version. That means a plain `SELECT` and an `UPDATE` inside the same InnoDB transaction can see two different versions of the same row.

**When not to raise the isolation level:** Switching PostgreSQL to `REPEATABLE READ` or `SERIALIZABLE` makes serialization failures (`SQLSTATE 40001`) a normal part of operation. If your application doesn't have retry logic for `40001`, raising the isolation level turns concurrency into user-facing errors. Long-running `REPEATABLE READ` transactions also pin old snapshots, delaying removal of old row versions by `VACUUM` or InnoDB purge and driving table bloat or undo log growth. Bumping the isolation level on simple read-only APIs usually hurts more than it helps.

## Reproducing anomalies locally

Set up a minimal `account` table to test both engines side by side:

```sql
CREATE TABLE account (id int PRIMARY KEY, balance int NOT NULL);
INSERT INTO account VALUES (1, 1000);
```

First, reproduce a Non-Repeatable Read under PostgreSQL's default `READ COMMITTED` using two terminal sessions:

```sql
-- Session A (READ COMMITTED)
BEGIN;
SELECT balance FROM account WHERE id = 1;   -- returns 1000

-- Session B
UPDATE account SET balance = 900 WHERE id = 1;  -- auto-committed

-- Session A
SELECT balance FROM account WHERE id = 1;   -- returns 900 (new snapshot per statement)
COMMIT;
```

If you change Session A to `BEGIN ISOLATION LEVEL REPEATABLE READ`, the second `SELECT` still returns `1000`. Next, test a Lost Update scenario across two `REPEATABLE READ` sessions in PostgreSQL:

```sql
-- Reset balance
UPDATE account SET balance = 1000 WHERE id = 1;

-- Session A
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT balance FROM account WHERE id = 1;          -- returns 1000; snapshot starts here

-- Session B
BEGIN ISOLATION LEVEL REPEATABLE READ;
UPDATE account SET balance = balance - 300 WHERE id = 1;
COMMIT;

-- Session A
UPDATE account SET balance = balance - 500 WHERE id = 1;
-- ERROR:  could not serialize access due to concurrent update
ROLLBACK;
```

After PostgreSQL rejects the update and A rolls back, B’s deduction remains and the balance is `700`. In MySQL, issue the following statements in the labeled sessions.

```sql
-- Session B: reset outside a transaction (autocommit)
UPDATE account SET balance = 1000 WHERE id = 1;

-- Session A
SET TRANSACTION ISOLATION LEVEL REPEATABLE READ;
START TRANSACTION;
SELECT balance FROM account WHERE id = 1;

-- Session B
SET TRANSACTION ISOLATION LEVEL REPEATABLE READ;
START TRANSACTION;
UPDATE account SET balance = balance - 300 WHERE id = 1;
COMMIT;

-- Session A
SELECT balance FROM account WHERE id = 1;
UPDATE account SET balance = balance - 500 WHERE id = 1;
COMMIT;

-- Session B
SELECT balance FROM account WHERE id = 1;
```

In this run, the plain reads in A both showed `1000`. The relative update used the current value of `700`, so the final balance was `200`. Reset the row and repeat with A writing `SET balance = 500` based on its first read. The final balance is then `500`, losing B’s deduction.

You can inspect active snapshots and long-running transactions on both engines with these diagnostic queries:

```sql
-- MySQL: check current isolation level and active transactions
SELECT @@transaction_isolation;
SELECT trx_id, trx_state, trx_started, trx_isolation_level
FROM information_schema.innodb_trx;

-- PostgreSQL: check current snapshot and oldest active transactions
SELECT pg_current_snapshot();
SELECT pid, xact_start, state, backend_xmin
FROM pg_stat_activity
WHERE backend_xmin IS NOT NULL
ORDER BY xact_start;
```

The relative update preserves both deductions in this example. For a read-dependent decision, lock the row with `SELECT ... FOR UPDATE` and write in the same transaction. With an optimistic version check, verify the affected row count. See [InnoDB lock ranges and deadlock diagnosis](/en/posts/row-lock-gap-lock-deadlock-diagnosis/).

## Production pitfalls and checklist

> Under InnoDB `REPEATABLE READ`, the Read View isn't created at `START TRANSACTION`—it starts on the first consistent nonlocking read. If you need a snapshot anchored to the exact start of the transaction, run `START TRANSACTION WITH CONSISTENT SNAPSHOT`. Also watch `History list length` in `SHOW ENGINE INNODB STATUS`: a rising value indicates purge lag. Both a heavy write workload and long-lived snapshots can contribute.
{: .prompt-warning }

Knowing when your engine takes a snapshot and what it does on a write conflict is far more useful than memorizing the textbook isolation table. Before shipping concurrent write paths, I check these four items:

- [ ] Do you know your database's default isolation level (`READ COMMITTED` in PostgreSQL, `REPEATABLE READ` in MySQL)?
- [ ] Does every read-modify-write path use a row lock or an optimistic `version` check?
- [ ] If you use `REPEATABLE READ` or `SERIALIZABLE` in PostgreSQL, does the caller retry on `SQLSTATE 40001`?
- [ ] Are long-running transactions monitored through `pg_stat_activity` or `information_schema.innodb_trx`?
