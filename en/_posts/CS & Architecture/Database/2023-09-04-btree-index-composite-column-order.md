---
title: "Choosing column order for composite B-tree indexes"
description: "How B-tree page layout, equality-before-range ordering, PG 17 SAOP, PG 18 Skip Scan, covering indexes, and InnoDB leaf structure shape query I/O."
date: 2023-09-04 10:00:00 +0900
tags: [database, postgresql, performance]
alt_url: /posts/btree-index-composite-column-order/
mermaid: true
---

> Composite index performance depends on how far a query can walk along sorted B-tree leaf pages—not on putting "frequently queried columns" first. On a 200,000-row orders table, flipping `(created_at, user_id)` to `(user_id, created_at)` cut shared buffer reads from 96 pages to 23, and adding `INCLUDE (id)` with `VACUUM` dropped them to 4 pages.

> Architectural explanations follow PostgreSQL 17, PostgreSQL 18, and MySQL 8.4 LTS (InnoDB) official docs. The `EXPLAIN (ANALYZE, BUFFERS)` numbers below were measured locally on `PostgreSQL 19.0 (PGlite 0.6.3)` against a 200,000-row `orders` table, with each feature's introduction release (PostgreSQL 17 for SAOP, PostgreSQL 18 for Skip Scan and `Index Searches`) distinguished clearly.
{: .prompt-info }

## What goes wrong when composite column order is reversed

Append-heavy tables—order histories, audit logs, payment ledgers—almost always serve the same query: fetch one user's 20 most recent records. The predicate filters `user_id = 42 AND created_at >= '2026-05-01'` with `ORDER BY created_at DESC LIMIT 20`. A common mistake when tuning this query is indexing `(created_at, user_id)` because date-range queries feel like the main access pattern.

At a glance, `EXPLAIN` can hide the problem. It reports `Index Scan Backward using idx_orders_created_user`, and both `created_at` and `user_id` show up in `Index Cond`. Turn on `BUFFERS`, however, and the wasted work stands out. Because `created_at` leads the key, the engine walks backward through **every user's orders** from the newest timestamp onward, discarding non-matching entries until it collects 20 rows for `user_id = 42`.

In a quiet staging database with warm caches, reading a few dozen extra pages goes unnoticed. In production, once the table grows to tens of millions of rows and competes for buffer pool memory, those discarded entries drive buffer churn and random I/O. Worse, if a user hasn't placed an order recently, the scan traverses the entire date window before returning zero rows, causing sharp tail-latency spikes. Good composite index design ignores whether the index name appears in the plan and asks instead how tightly the leaf scan's start and stop boundaries are bounded.

## B-Tree page layout and leaf differences in PostgreSQL and InnoDB

Most relational databases use a B+tree variant as their default index: a balanced tree of root, branch, and leaf pages. Every leaf sits at the same depth from the root, typically three or four levels even on tables with tens of millions of rows, so single-key lookups need only a small, predictable number of page reads.

Leaf entries sit in sorted order by the declared index columns, and neighboring leaves connect via doubly linked sibling pointers. PostgreSQL uses the **Lehman-Yao algorithm**, storing a **high key** (each page's upper bound) and a right-sibling link so concurrent readers can follow splits safely without locking parent pages.

```mermaid
flowchart TD
    A["Root page"] --> B["Branch page"]
    B --> C["Leaf page (sorted keys & sibling links)"]
    C --> D{"Storage engine"}
    D -->|"PostgreSQL (8KB)"| E["Direct heap lookup via TID"]
    D -->|"InnoDB (16KB)"| F["Second B-tree lookup by PK"]
```

Drop one layer deeper into what leaf entries actually store, and the architectural split between PostgreSQL and MySQL 8.4 LTS InnoDB shapes index size, covering scans, and primary key design.

| Aspect | PostgreSQL 17 / 18 | MySQL 8.4 LTS (InnoDB) |
| :--- | :--- | :--- |
| Table storage layout | Unordered heap file | Clustered index sorted by PK |
| Default page size | 8 KB | 16 KB |
| Secondary leaf payload | `(index key, TID)` | `(index key, PK value)` |
| Table row lookup path | Direct jump to heap page via TID | Second B-tree lookup by PK |
| Duplicate key compaction | B-tree deduplication (PG 13+) | No default prefix deduplication |
| Wide PK impact | Secondary indexes don't copy PK | Every secondary leaf copies PK |

PostgreSQL stores rows in an unordered heap. Every index leaf stores `(key, TID)`, where the 6-byte Tuple Identifier (`TID`) points directly to `(heap block, offset)`. Since PostgreSQL 13, **B-tree deduplication** packs duplicate keys into posting lists, keeping indexes on low-cardinality columns like `status` or `user_id` compact.

InnoDB takes the opposite path. The table itself *is* a clustered index sorted by the primary key, and every secondary index leaf stores `(index key, PK value)` instead of a physical row address. That avoids updating secondary indexes when a clustered page splits, at two costs: reading unindexed columns triggers a **second B-tree lookup (bookmark lookup)** by PK, and choosing a 36-byte string UUID—or random 16-byte `BINARY(16)` UUID v4—instead of an 8-byte `BIGINT` copies that wide key into every secondary index leaf, shrinking entries per 16 KB page and fragmenting interior clustered pages on random inserts.

## Ordering columns for equality, range, and sort predicates

A composite index `(a, b, c)` sorts by `a`, then by `b` within each `a`, and by `c` within each `(a, b)`. Standard B-tree range scans obey the **leftmost prefix** rule: leading equality predicates (`=`) narrow the scan to one contiguous slice, and the **first range predicate** (`>=`, `BETWEEN`, etc.) sets that slice's boundaries. Later columns scatter across the range and fall back to filtering. A practical ordering mnemonic is **ESR: Equality, Sort, Range**.

| Query predicate | How `(a, b, c)` is used | Scan behavior |
| :--- | :--- | :--- |
| `a = ? AND b = ? AND c = ?` | All three columns bound the scan | Narrowest single slice |
| `a = ? AND b >= ? AND c = ?` | `a` and `b` bound the scan; `c` is filtered | `c` scatters across the `b` range |
| `a = ? AND b >= ? ORDER BY b DESC LIMIT 20` | Jump to `a`, scan `b` backward | Skips sort; stops at 20 rows |
| `a = ? ORDER BY c` (no `b` predicate) | Scan `a`, then run explicit `Sort` | `c` isn't globally sorted under `a` |
| `a IN (?, ?, ?) AND b >= ?` | Multi-value scan (PG 17 SAOP / MySQL range) | Walks sorted slices per `IN` value |
| `b = ? AND c = ?` (leading `a` missing) | Standard range scan unavailable | Skip Scan candidate if `a` is low-cardinality |

Four rules follow from this layout.

### 1. Put equality (`=`) columns ahead of range (`>=`, `BETWEEN`) columns

For `WHERE user_id = 42 AND created_at >= '2026-05-01'`, `(user_id, created_at)` jumps straight to `user_id = 42` and stops at the date bound. Reversing it to `(created_at, user_id)` scans every user's orders after May 1, touching multiples more leaf pages even when both columns appear in `Index Cond`.

### 2. Between equality columns, prioritize query reuse over selectivity

If a query always filters `WHERE tenant_id = ? AND status = ?`, both `(tenant_id, status)` and `(status, tenant_id)` pinpoint the exact same contiguous slice and read roughly the same leaf pages. Order equality columns by **which standalone queries and sorts the index also serves**: lead with `tenant_id` if you run standalone `WHERE tenant_id = ?` lookups, or lead with `status` if a worker polls `WHERE status = 'PENDING' ORDER BY created_at`.

### 3. `IN` / `ANY` predicates and PostgreSQL 17 SAOP optimization

PostgreSQL represents `user_id IN (42, 43, 44)` internally as a `ScalarArrayOpExpr` (SAOP). Older versions descended from the root independently for each array element, revisiting the same leaf pages. Since **PostgreSQL 17**, the B-tree engine sorts and deduplicates SAOP keys and moves directly within the current leaf page when the next array key lives there. When the `IN` list grows large or requires a global `ORDER BY created_at DESC LIMIT 20` across users, though, the planner still pays to combine and sort those slices, often switching to `Bitmap Index Scan` plus `Sort`.

### 4. `ORDER BY ... LIMIT` and mixed sort directions

`WHERE user_id = 42 ORDER BY created_at DESC LIMIT 20` avoids sorting on `(user_id, created_at)` because doubly linked leaves allow an `Index Scan Backward`. However, if you **mix sort directions**—such as `ORDER BY priority ASC, created_at DESC`—a default `(priority ASC, created_at ASC)` index won't match forward or backward. Declare `(priority ASC, created_at DESC)` explicitly to skip the sort.

## B-Tree Skip Scan in PostgreSQL 18 and MySQL 8.4

Both modern engines offer a narrow exception to the leftmost prefix rule: **B-tree Skip Scan**. MySQL has supported **Index Skip Scan** since 8.0, and it remains part of Range Optimization in MySQL 8.4 LTS. On `(f1, f2)`, a query with only `WHERE f2 > 40` can step through each distinct value of `f1` and run internal range lookups. Per the MySQL 8.4 Reference Manual, though, the query must hit a single table, avoid `GROUP BY` and `DISTINCT`, and be **fully covered by the index**.

**PostgreSQL 18** introduced B-tree Skip Scan on top of PG 17's SAOP machinery. When a query omits the leading `status` column on `(status, created_at)`, PostgreSQL advances across each distinct value of `status` (`'CANCELLED'`, `'PAID'`, `'PENDING'`) and seeks into the matching `created_at` slice. For diagnostics, note one detail: **`EXPLAIN` has no `Skip Scan` node name**: you still see `Index Scan`, `Index Only Scan`, or `Bitmap Index Scan`, paired with the new PostgreSQL 18 **`Index Searches`** counter showing a value greater than `1`.

Skip Scan doesn't make column order optional. It breaks down in three cases:

- **High-cardinality leading columns**: Stepping across 3 `status` values takes 3–4 probes, whereas omitting a 100,000-value `user_id` on `(user_id, created_at)` costs more than a `Seq Scan`.
- **Global `ORDER BY ... LIMIT`**: Because Skip Scan gathers slices per leading value, it can't stream rows in global `created_at DESC` order without sorting.
- **Non-covering queries in MySQL 8.4**: Selecting a single unindexed column (`SELECT *`) disables MySQL's Skip Scan immediately.

Treat Skip Scan as a way to skip an extra secondary index when the leading column is guaranteed to stay low-cardinality—never as a substitute for ordering your primary workload's columns properly.

## Covering indexes, the Visibility Map, and HOT updates

Selecting columns outside the index forces a base-table fetch for every matched leaf entry. A **covering index** eliminates those lookups. Since PostgreSQL 11, `INCLUDE` separates **key columns** (used for navigation and sorting) from **leaf-only payload columns**:

```sql
-- Key columns: (user_id, created_at); leaf-only payload: id
CREATE INDEX idx_orders_user_created_inc
  ON orders (user_id, created_at) INCLUDE (id);
```

Because `INCLUDE (id)` stays out of root and branch pages, interior fan-out stays high and tree depth stays low. You can also attach payload columns to a `UNIQUE` index without widening its uniqueness constraint.

In PostgreSQL, `Index Only Scan` doesn't automatically mean zero heap reads. MVCC visibility metadata (`xmin`, `xmax`) lives only in heap tuple headers, not in index leaves. To skip the heap, PostgreSQL checks the **Visibility Map (VM)**, which tracks two bits per heap page (`all-visible`, `all-frozen`). If `all-visible` is set, the scan skips the heap (`Heap Fetches: 0`). If recent `INSERT`, `UPDATE`, or `DELETE` activity cleared that bit, PostgreSQL reads the heap to verify visibility (`Heap Fetches` rises) until `VACUUM` or `autovacuum` restores it.

Covering indexes can also break **HOT (Heap-Only Tuple) updates**. When an `UPDATE` modifies no indexed columns and free space exists on the same heap page, PostgreSQL chains the new tuple in place without touching any index. Putting frequently updated columns like `status` or `amount` into `INCLUDE` disables HOT on those updates and forces PostgreSQL to write new entries into **every index on the table**.

> **When not to use a covering index:** Avoid `INCLUDE` for frequently updated columns or when five or more wide columns inflate the index close to table size. If a query returns at most `LIMIT 20` rows via `(user_id, created_at)`, fetching up to 20 heap pages is often cheaper than the write and memory overhead of a wide covering index.
{: .prompt-warning }

In MySQL 8.4 LTS InnoDB, every secondary leaf already appends the primary key automatically, so `(user_id, created_at)` covers `SELECT id, user_id, created_at` (`Extra: Using index`) without an `INCLUDE` clause.

## Comparing buffer reads across index orders in PostgreSQL

To verify these behaviors directly, I populated a 200,000-row `orders` table in `PostgreSQL 19.0 (PGlite 0.6.3)` and compared `EXPLAIN (ANALYZE, BUFFERS)` while changing only the index definition. Data and cutoff timestamps stayed fixed, with `VACUUM ANALYZE orders` run after each index build.

```sql
-- 200,000 deterministic rows (PostgreSQL 19.0 / PGlite 0.6.3)
CREATE TABLE orders (
    id         INTEGER PRIMARY KEY,
    user_id    INTEGER NOT NULL,
    status     TEXT NOT NULL,
    amount     INTEGER NOT NULL,
    created_at TIMESTAMPTZ NOT NULL
);

INSERT INTO orders (id, user_id, status, amount, created_at)
SELECT
    g AS id,
    ((g * 37) % 1000) + 1 AS user_id,
    CASE (g % 3) WHEN 0 THEN 'PAID' WHEN 1 THEN 'PENDING' ELSE 'CANCELLED' END,
    ((g * 13) % 50000) + 1000 AS amount,
    TIMESTAMPTZ '2026-01-01 00:00:00+00' + (g * INTERVAL '90 seconds')
FROM generate_series(1, 200000) AS g;
```

First, I ran `SELECT id, user_id, created_at, amount FROM orders WHERE user_id = 42 AND created_at >= TIMESTAMPTZ '2026-05-01 00:00:00+00' ORDER BY created_at DESC LIMIT 20` against `(created_at, user_id)` and `(user_id, created_at)`. Selecting `amount` keeps both plans non-covering.

```text
# 1) Range-first: (created_at, user_id)
Limit  (cost=0.42..546.99 rows=20 width=20) (actual time=0.025..0.366 rows=20.00 loops=1)
  Buffers: shared hit=96
  ->  Index Scan Backward using idx_orders_created_user on orders  (cost=0.42..2323.34 rows=85 width=20) (actual time=0.023..0.355 rows=20.00 loops=1)
        Index Cond: ((created_at >= '2026-05-01 00:00:00+00'::timestamp with time zone) AND (user_id = 42))
        Index Searches: 1
        Buffers: shared hit=96
Execution Time: 0.405 ms

# 2) Equality-first: (user_id, created_at)
Limit  (cost=0.42..79.88 rows=20 width=20) (actual time=0.007..0.025 rows=20.00 loops=1)
  Buffers: shared hit=23
  ->  Index Scan Backward using idx_orders_user_created on orders  (cost=0.42..338.12 rows=85 width=20) (actual time=0.006..0.016 rows=20.00 loops=1)
        Index Cond: ((user_id = 42) AND (created_at >= '2026-05-01 00:00:00+00'::timestamp with time zone))
        Index Searches: 1
        Buffers: shared hit=23
Execution Time: 0.037 ms
```

Both plans returned the exact same 20 rows (`id: 199893` through `180893`) using `Index Scan Backward`, yet shared buffer touches dropped from **96 pages to 23 pages (4.2x fewer)** and execution time fell from 0.405 ms to 0.037 ms. Because PGlite runs in-memory on WebAssembly, treat the hardware-independent **buffer count (96 vs. 23)** as the primary evidence.

Next, I narrowed the projection to `id, user_id, created_at`, created `(user_id, created_at) INCLUDE (id)`, and checked `Heap Fetches` right after `VACUUM ANALYZE`, right after an `UPDATE`, and after a second `VACUUM`.

```text
# 3-1) INCLUDE (id) — right after VACUUM ANALYZE
Index Only Scan Backward using idx_orders_user_created_inc on orders  (cost=0.42..6.10 rows=84 width=16) (actual time=0.059..0.063 rows=20.00 loops=1)
  Heap Fetches: 0
  Index Searches: 1
  Buffers: shared hit=1 read=3

# 3-2) Right after UPDATE (amount = amount + 100) — before VACUUM
Index Only Scan Backward using idx_orders_user_created_inc on orders  (cost=0.42..10.10 rows=84 width=16) (actual time=0.016..0.072 rows=20.00 loops=1)
  Heap Fetches: 39
  Index Searches: 1
  Buffers: shared hit=44

# 3-3) After running VACUUM orders again
Index Only Scan Backward using idx_orders_user_created_inc on orders  (cost=0.42..6.10 rows=84 width=16) (actual time=0.009..0.115 rows=20.00 loops=1)
  Heap Fetches: 0
  Index Searches: 1
  Buffers: shared hit=4
```

![Terminal output comparing shared buffers and Heap Fetches across composite index column orders and a covering index in PostgreSQL PGlite](/assets/images/2026-12-16/btree-index-buffer-compare.png)
_Figure 1. `EXPLAIN (ANALYZE, BUFFERS)` comparison on 200,000 `orders` rows in PostgreSQL 19.0 (PGlite 0.6.3): `(created_at, user_id)` reads 96 buffers, `(user_id, created_at)` reads 23, and `INCLUDE (id)` drops to 4 buffers after `VACUUM` (rising to 44 buffers and 39 heap fetches right after an `UPDATE`)._

Right after `VACUUM`, the Visibility Map kept `Heap Fetches: 0` and total buffers at **4 pages**. Updating `amount` on `user_id = 42`'s rows cleared the `all-visible` bits immediately, pushing `Heap Fetches` to 39 and buffers 11x higher to 44 pages until a second `VACUUM` restored `shared hit=4`.

```mermaid
xychart-beta
    title "Shared buffer pages accessed by index design (200k rows, LIMIT 20)"
    x-axis ["(created_at, user_id)", "(user_id, created_at)", "INCLUDE(id) + VACUUM", "INCLUDE(id) after UPDATE"]
    y-axis "Shared Buffers (pages)" 0 --> 110
    bar [96, 23, 4, 44]
```

In the same session, I also ran PostgreSQL 17 SAOP (`IN`) and PostgreSQL 18 B-tree Skip Scan queries:

```text
# 4) SAOP (PG 17+): WHERE user_id IN (42, 43, 44) AND created_at >= '2026-05-01 00:00:00+00'
->  Bitmap Index Scan on idx_orders_user_created  (cost=0.00..15.81 rows=255 width=0) (actual time=0.125..0.125 rows=255.00 loops=1)
      Index Cond: ((user_id = ANY ('{42,43,44}'::integer[])) AND (created_at >= '2026-05-01 00:00:00+00'::timestamp with time zone))
      Index Searches: 1
      Buffers: shared hit=3 read=2

# 5) B-Tree Skip Scan (PG 18+): Index (status, created_at), leading status omitted
Bitmap Heap Scan on orders  (cost=20.13..787.85 rows=315 width=19) (actual time=0.075..0.143 rows=321.00 loops=1)
  Heap Blocks: exact=4
  Buffers: shared hit=9 read=12
  ->  Bitmap Index Scan on idx_orders_status_created  (cost=0.00..20.05 rows=315 width=0) (actual time=0.066..0.066 rows=321.00 loops=1)
        Index Cond: (created_at >= '2026-07-28 00:00:00+00'::timestamp with time zone)
        Index Searches: 4
        Buffers: shared hit=5 read=12
```

Plan 4 resolves `user_id = ANY ('{42,43,44}')` in `Index Searches: 1` across five index buffers (`hit=3 read=2`). Plan 5 omits `status` completely, yet still uses `(status, created_at)` via a **`Bitmap Index Scan` with `Index Searches: 4`**. For a full breakdown of `cost`, `rows`, `Buffers`, and `Index Searches`, see [reading PostgreSQL EXPLAIN ANALYZE execution plans](/en/posts/postgresql-explain-analyze-execution-plan/).

Because no local MySQL 8.4 LTS server was available for this run, the InnoDB behavior comes from the official MySQL 8.4 Reference Manual: with `id` as the PK, `(user_id, created_at)` automatically carries `id` in its secondary leaves, making `SELECT id, created_at` a covering scan in `EXPLAIN FORMAT=TREE` or `EXPLAIN ANALYZE` with no extra clustered-index lookup.

## Production pitfalls and index design checklist

Even a well-ordered composite index stops helping when query predicates break B-tree ordering.

> **Warning: Functions and implicit casts on indexed columns**
> Wrapping an indexed column in a function (`WHERE date(created_at) = '2026-05-01'`) or comparing a `varchar` column to an integer literal (`WHERE order_no = 12345`) disables standard B-tree range scans. Rewrite date filters as half-open ranges (`created_at >= '2026-05-01' AND created_at < '2026-05-02'`), or add an expression index when the function call is unavoidable.
{: .prompt-warning }

Clean up **redundant prefix indexes** carefully. Before dropping `(user_id)` after adding `(user_id, created_at)`, verify that it doesn't back a `UNIQUE` constraint or foreign key. For clear duplicates like `(a, b)` alongside `(a, b, c)`, check `idx_scan` in `pg_stat_user_indexes` across a full traffic cycle and remove unused indexes with `DROP INDEX CONCURRENTLY`. On heavily skewed columns—such as 99% `'DONE'` and 1% `'FAILED'`—use a PostgreSQL **partial index** (`WHERE status = 'FAILED'`) to cut both storage and write overhead.

Before opening a migration PR for a composite index, I run through these five checks:

- [ ] **Equality, Sort, Range alignment**: Do equality (`=`) columns precede range (`>=`, `BETWEEN`) columns, and do mixed `ASC`/`DESC` directions match the index?
- [ ] **Standalone queries and Skip Scan limits**: Have you checked queries omitting the leading column, and if relying on Skip Scan, is the leading column guaranteed to stay low-cardinality?
- [ ] **Covering index vs. HOT update balance**: Are `INCLUDE` columns rarely updated so HOT updates survive, and can `autovacuum` keep `Heap Fetches` low?
- [ ] **Engine-specific PK and prefix impact**: On InnoDB, is the PK compact enough not to bloat secondary indexes? On PostgreSQL, does the index duplicate an existing prefix?
- [ ] **Buffer-level verification**: Did `EXPLAIN (ANALYZE, BUFFERS)` confirm that `shared hit/read` and `Heap Fetches` actually dropped?

### References

{% linkpreview "https://www.postgresql.org/docs/18/indexes-multicolumn.html" %}

{% linkpreview "https://www.postgresql.org/docs/18/indexes-index-only-scans.html" %}

{% linkpreview "https://dev.mysql.com/doc/refman/8.4/en/multiple-column-indexes.html" %}
