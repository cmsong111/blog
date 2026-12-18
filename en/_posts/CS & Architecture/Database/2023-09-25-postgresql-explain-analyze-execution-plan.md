---
title: "Reading PostgreSQL EXPLAIN ANALYZE execution plans"
description: "How to read PostgreSQL 17 and 18 EXPLAIN ANALYZE plans, fix row-count misestimates with CREATE STATISTICS, and diagnose Prepared Statement generic plans."
date: 2023-09-25 10:00:00 +0900
tags: [database, postgresql, performance, troubleshooting]
alt_url: /posts/postgresql-explain-analyze-execution-plan/
mermaid: true
---

> Before adding another index to a slow query, read what the execution plan actually says. This post walks through PostgreSQL 17 and 18 `EXPLAIN ANALYZE` metrics, scan and join cost models, fixing row-count misestimates with `CREATE STATISTICS`, and how prepared statements switch to generic plans.

> Feature behavior references the PostgreSQL 17 and 18 documentation, while the `EXPLAIN` outputs and numbers below were observed directly in `PostgreSQL 19.0 (PGlite 0.6.3)`. `MEMORY` and `SERIALIZE` arrived in PostgreSQL 17; default-on `BUFFERS` for `EXPLAIN ANALYZE` and `Index Searches` arrived in PostgreSQL 18.
{: .prompt-info }

## Why slow queries with indexes still need an execution plan

A bulletin board list API in one of my side projects crossed 100,000 rows and suddenly took nearly a full second per request. The columns in the `WHERE` clause already had an index, so I assumed the query itself was fine. When I finally ran `EXPLAIN`, I stared at lines like `cost=0.00..1834.00` and realized I couldn't explain what those numbers meant or why PostgreSQL kept picking a `Seq Scan`. I added another index by intuition, slowed down writes, and still saw the same latency. That pushed me to read the "Using EXPLAIN" chapter of the PostgreSQL documentation from top to bottom and build a reliable habit for reading plans.

The most common mistake in query tuning is mixing up the planner's estimates with actual execution numbers. PostgreSQL does not scan the table while planning. It reads catalog statistics, guesses how many rows each predicate will return, and picks the candidate plan with the lowest estimated cost. When statistics are stale or two filter columns are correlated, those row estimates can drift by an order of magnitude or more. Adding another index on top of bad estimates leaves the wrong join strategy or scan path intact.

Effective tuning starts by comparing what the planner expected against what the executor actually did: how many shared buffer pages each node touched, how far estimated rows drifted from actual rows, and how many rows a filter discarded after reading them. You also need to watch for bind-parameter plan caching, which can make a query run fast in `psql` and slow in your application. The sections below move from reading plan tree metrics and cost constants to fixing correlated statistics and diagnosing prepared statement generic plans.

## Reading the plan tree and core metrics

A PostgreSQL execution plan is a **tree**. Indented child nodes produce rows and feed them upward to their parent nodes, which filter, sort, join, or apply `LIMIT`. Start reading from the deepest child nodes and work upward toward the root, comparing estimates against measured values at every step.

- `cost=startup..total rows=estimated width=avg_bytes`: The planner's **estimate** derived from table statistics. Startup cost is the work required before the node can emit its first row (such as building a hash table or sorting an input). Total cost is the cumulative estimate to return all rows. Cost units are relative to `seq_page_cost` (default `1.0`), not milliseconds.
- `actual time=first_row_ms..last_row_ms rows=actual loops=iterations`: The **measured result** produced when `ANALYZE` runs the query. Both `actual time` and `rows` are **averages per loop**, not grand totals. To calculate a node's total work, multiply its `actual time` and `rows` by `loops`. Because every parent's `actual time` includes the time spent in its children, read the footer's `Execution Time` for overall runtime and subtract child times when isolating a single node's own overhead.
- `Buffers: shared hit=a read=b dirtied=c written=d`: The 8 KB page counts touched by the node. `hit` counts pages served from PostgreSQL's shared buffers, `read` counts pages fetched from the OS page cache or disk, `dirtied` counts pages modified during execution (including hint-bit updates on a `SELECT`), and `written` counts dirty pages evicted by this backend. Wall-clock execution time fluctuates with cache warmth and CPU noise, while buffer counts stay consistent and show how much data the plan really moved.

PostgreSQL 17 and 18 added four diagnostic improvements that directly close blind spots in earlier versions:

| Version introduced | Option / Metric | What it reveals |
| :--- | :--- | :--- |
| PostgreSQL 17 | `EXPLAIN (MEMORY)` | Memory consumed by the planner (`Planning: Memory: used=... allocated=...`) |
| PostgreSQL 17 | `EXPLAIN (ANALYZE, SERIALIZE)` | Time and byte volume spent serializing result rows (`Serialization: time=... output=...`), including TOAST decompression |
| PostgreSQL 18 | Default `BUFFERS` ON | `EXPLAIN ANALYZE` includes `Buffers` automatically without specifying `BUFFERS` (PostgreSQL 17 and older require it explicitly) |
| PostgreSQL 18 | `Index Searches` | Number of actual B-tree index descents per scan node (helpful for checking `IN`/`ANY` scans and B-tree Skip Scan) |

Standard `EXPLAIN ANALYZE` executes the query and immediately discards the output rows without converting them to wire format. That skips TOAST decompression on large `text` or `jsonb` columns, which can hide tens of milliseconds of CPU work. Whenever your application reports much higher query latency than `Execution Time` shows in `EXPLAIN ANALYZE`, add `SERIALIZE` (or `SERIALIZE BINARY` if your driver uses binary wire format) to measure the serialization gap. Likewise, if a query with dozens of partitions or complex joins shows a high `Planning Time`, `MEMORY` shows whether the planner itself is burning memory exploring candidate paths.

## How the planner picks scan and join nodes

To score candidate plans, PostgreSQL combines its row estimates with cost constants defined in `postgresql.conf`. The defaults assume spinning disks: `seq_page_cost = 1.0`, `random_page_cost = 4.0`, and `cpu_tuple_cost = 0.01`. On modern NVMe or cloud SSD storage, a 4x penalty for random reads often makes the planner overestimate index scan cost and fall back to a `Seq Scan` too early. Tuning `random_page_cost` down to `1.1`–`1.5` and setting `effective_cache_size` to roughly 50–75% of total system RAM gives the planner a more realistic picture of what the OS cache and storage layer can do.

Based on the estimated fraction of the table that matches the query, PostgreSQL chooses among four main scan nodes:

| Scan node | When the planner picks it | Key metric to inspect |
| :--- | :--- | :--- |
| `Seq Scan` | Small tables, or queries reading a large share of rows | `Rows Removed by Filter` |
| `Index Scan` | Fetching a small slice of rows, or satisfying `ORDER BY ... LIMIT` in index order | `Index Cond`, `Index Searches` (PG 18+) |
| `Index Only Scan` | Every referenced column exists in the index keys or `INCLUDE` payload | `Heap Fetches` (`0` is ideal) |
| `Bitmap Heap Scan` | Mid-sized row fractions, or combining multiple indexes with `AND`/`OR` | `Recheck Cond`, `Heap Blocks: exact/lossy` |

A `Bitmap Heap Scan` works in two phases. First, one or more `Bitmap Index Scan` nodes collect matching row locations (`TID`s) into an in-memory bitmap. Second, the `Bitmap Heap Scan` visits the table heap in physical block order to avoid scattered random I/O. If the bitmap grows larger than `work_mem`, PostgreSQL downgrades part of it from exact row offsets (`exact`) to page-level markers (`lossy`). For every lossy page, the executor must re-evaluate `Recheck Cond` against every single row on that heap page, driving up CPU and filter waste.

For joining two relations, the planner picks from three join algorithms based on input sizes, available indexes, and sort order:

| Join node | Best suited for | Operational watch-out |
| :--- | :--- | :--- |
| `Nested Loop` | Small outer input paired with an indexed join key on the inner table | If outer row count is underestimated, the inner scan repeats tens of thousands of times |
| `Hash Join` | Equality joins where the build-side hash table fits in `work_mem × hash_mem_multiplier` | `Batches > 1` signals the hash table spilled to temporary disk files |
| `Merge Join` | Both inputs are already sorted on the join key (via indexes or prior sort) | Extra `Sort` nodes wipe out the advantage if inputs arrive unsorted |

**When not to run `EXPLAIN ANALYZE`**: Never run `EXPLAIN ANALYZE` blindly against an unknown heavy read or any write statement in production. Unlike plain `EXPLAIN`, `EXPLAIN ANALYZE` executes the entire statement to completion. For slow read queries, run plain `EXPLAIN` first to inspect the shape and estimated cost; if you need real timings, run `EXPLAIN ANALYZE` on a read replica or staging snapshot with a protective `statement_timeout`. For `INSERT`, `UPDATE`, or `DELETE`, test on staging wrapped inside `BEGIN; EXPLAIN ANALYZE ...; ROLLBACK;`. Keep in mind that rolling back undoes the row changes, but it does **not** prevent row locks from blocking concurrent sessions during execution, nor does it revert non-transactional side effects such as `nextval()` sequence advances.

## Planner statistics and how row misestimates break plans

When a query picks a terrible execution plan, the culprit is rarely a bug in the cost formula. Most bad plans trace back to a **row-count misestimate**. Whenever `ANALYZE` (or `autovacuum`'s auto-analyze worker) runs, PostgreSQL samples pages from the table and writes per-column summaries into `pg_statistic`, which you can inspect through the human-readable `pg_stats` view:

- `n_distinct`: Estimated number of distinct non-null values. Positive values represent an absolute count (for example, `10` distinct boards), while negative values represent a fraction of total rows (`-1` means every row is unique).
- `most_common_vals` (MCV) and `most_common_freqs`: The most frequent values and their share of the table. Equality predicates on skewed columns rely heavily on this list.
- `histogram_bounds`: Equi-depth bucket boundaries for values not already listed in MCV, used to estimate range predicates (`<`, `>`, `BETWEEN`).
- `correlation`: Statistical correlation (`-1.0` to `1.0`) between the column's logical sort order and the physical row order in the heap. Values near `1.0` or `-1.0` tell the planner that an `Index Scan` will mostly read adjacent heap pages rather than jumping randomly across disk.

Before changing indexes, check when statistics were last updated and what `pg_stats` actually holds:

```sql
-- Check when ANALYZE last ran and how many rows changed since
SELECT relname, last_analyze, last_autoanalyze, n_live_tup, n_mod_since_analyze
FROM pg_stat_user_tables
WHERE relname = 'posts';

-- Inspect per-column planner statistics
SELECT attname, n_distinct, most_common_vals, most_common_freqs, correlation
FROM pg_stats
WHERE tablename = 'posts' AND attname IN ('board_id', 'status');
```

The structural blind spot of standard `ANALYZE` is that it collects **each column independently**. Suppose a 100,000-row table has `board_id = 1` on 10% of rows and `status = 'status_1'` on 10% of rows, and in reality those two conditions always appear together (a 1:1 relationship). Without cross-column statistics, the planner assumes independence and multiplies the two selectivities:

$$0.1 \times 0.1 = 0.01 \quad (100{,}000 \times 0.01 = 1{,}000\text{ rows})$$

Estimating 1,000 rows when 10,000 actually match is a 10x underestimate. On a single-table scan that error might look harmless, but feed that node into a join and the planner will gladly pick a `Nested Loop` expecting 1,000 iterations—only to run the inner index scan 10,000 times.

PostgreSQL solves this with **extended statistics (`CREATE STATISTICS`)**. You can attach three kinds of multivariate statistics to a column group: `dependencies` captures functional dependencies between columns and fixes multi-column equality filters; `ndistinct` tracks the number of distinct combinations for `GROUP BY` cardinality estimates; and `mcv` stores actual multi-column value pairs and their frequencies, covering `AND`, `OR`, and `IN` predicates with skewed combinations. If a single column's own distribution is under-sampled (for instance, a column with hundreds of important values exceeding the default 100-bucket sample), raise its target with `ALTER TABLE ... ALTER COLUMN ... SET STATISTICS 1000` and rerun `ANALYZE`.

## Measuring statistics and new EXPLAIN options in PostgreSQL

To verify both the row-estimate correction and the PostgreSQL 17/18 `EXPLAIN` outputs directly, I ran a reproducible test in `PostgreSQL 19.0 (PGlite 0.6.3)` using a 100,000-row `posts` table where `board_id` (`1..10`) and `status` (`'status_1'..'status_10'`) have a strict 1:1 correlation.

```sql
-- Create 100,000 rows where board_id 1..10 maps 1:1 to status_1..status_10
CREATE TABLE posts (
  id INTEGER PRIMARY KEY,
  board_id INTEGER NOT NULL,
  status TEXT NOT NULL,
  title TEXT NOT NULL
);

INSERT INTO posts (id, board_id, status, title)
SELECT g, ((g - 1) % 10) + 1, 'status_' || (((g - 1) % 10) + 1), 'post-' || g
FROM generate_series(1, 100000) AS g;

CREATE INDEX idx_posts_board_status ON posts (board_id, status);
ANALYZE posts;
```

First, run `EXPLAIN (ANALYZE, BUFFERS)` before creating any extended statistics:

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT id, title FROM posts WHERE board_id = 1 AND status = 'status_1';
```

```text
Bitmap Heap Scan on posts  (cost=14.59..804.58 rows=1005 width=14) (actual time=0.434..5.250 rows=10000.00 loops=1)
  Recheck Cond: ((board_id = 1) AND (status = 'status_1'::text))
  Heap Blocks: exact=736
  Buffers: shared hit=1471 read=10 dirtied=1 written=1
  ->  Bitmap Index Scan on idx_posts_board_status  (cost=0.00..14.34 rows=1005 width=0) (actual time=0.277..0.277 rows=10000.00 loops=1)
        Index Cond: ((board_id = 1) AND (status = 'status_1'::text))
        Index Searches: 1
        Buffers: shared read=10
```

The planner estimated `rows=1005` while the query returned `rows=10000.00`—almost an exact 10x underestimate caused by multiplying the two independent 10% selectivities. Next, create a `dependencies` extended statistics object, run `ANALYZE`, and execute the exact same query again:

```sql
CREATE STATISTICS posts_board_status_dep (dependencies) ON board_id, status FROM posts;
ANALYZE posts;

EXPLAIN (ANALYZE, BUFFERS)
SELECT id, title FROM posts WHERE board_id = 1 AND status = 'status_1';
```

```text
Bitmap Heap Scan on posts  (cost=135.72..1017.22 rows=9700 width=14) (actual time=0.191..2.343 rows=10000.00 loops=1)
  Recheck Cond: ((board_id = 1) AND (status = 'status_1'::text))
  Heap Blocks: exact=736
  Buffers: shared hit=746
```

The estimate jumped from `rows=1005` to `rows=9700` against `10000.00` actual rows, cutting the estimation error from ~90% down to 3%. Because this synthetic dataset has a clean 1:1 functional dependency, `dependencies` alone was enough; on production tables with partial or asymmetric correlations, define `(dependencies, mcv)` together and compare the resulting plans. If you also want to see how changing the column order inside a composite index affects shared buffer counts, see [choosing column order for composite B-tree indexes](/en/posts/btree-index-composite-column-order/).

On the same `posts` table, I also tested the PostgreSQL 17 `MEMORY` and `SERIALIZE` options alongside PostgreSQL 18's default `BUFFERS` and `Index Searches` output:

```sql
EXPLAIN (ANALYZE, BUFFERS, MEMORY, SERIALIZE)
SELECT id, board_id, status, title FROM posts
WHERE board_id = 1 AND status = 'status_1' ORDER BY id LIMIT 50;
```

```text
Limit  (cost=0.29..20.08 rows=50 width=27) (actual time=0.032..0.097 rows=50.00 loops=1)
  Buffers: shared hit=7
  ->  Index Scan using posts_pkey on posts  (cost=0.29..3839.29 rows=9700 width=27) (actual time=0.031..0.088 rows=50.00 loops=1)
        Filter: ((board_id = 1) AND (status = 'status_1'::text))
        Rows Removed by Filter: 441
        Index Searches: 1
        Buffers: shared hit=7
Planning:
  Buffers: shared hit=2
  Memory: used=17kB  allocated=24kB
Planning Time: 0.096 ms
Serialization: time=0.014 ms  output=2kB  format=text
Execution Time: 0.171 ms
```

Three details stand out in that output. First, `Planning: Memory: used=17kB allocated=24kB` reports the planner's working memory footprint (introduced in PostgreSQL 17). Second, `Serialization: time=0.014 ms output=2kB format=text` measures result formatting time and payload size (also PostgreSQL 17). Third, `Index Searches: 1` confirms the B-tree index descended once (introduced in PostgreSQL 18). Running plain `EXPLAIN ANALYZE` without the `BUFFERS` option on the same query still printed `Buffers: shared hit=7` and `Index Searches: 1` automatically, reflecting PostgreSQL 18's default-on `BUFFERS` behavior.

![Terminal output from PostgreSQL PGlite showing estimated rows changing from 1005 to 9700 after CREATE STATISTICS, along with EXPLAIN MEMORY, SERIALIZE, and Index Searches metrics](/assets/images/2026-12-16/pg-explain-stats-memory.png)
_Figure 1. `CREATE STATISTICS (dependencies)` row-estimate correction and `MEMORY`, `SERIALIZE`, and `Index Searches` output observed in `PostgreSQL 19.0 (PGlite 0.6.3)`._

## Prepared statements and the generic plan trap

One of the most frustrating surprises in production is a query that finishes in a few milliseconds when you paste hardcoded constants into `psql`, yet stalls when your JDBC or Spring Boot service executes it. The usual cause is **prepared statement plan caching**.

Under the default setting (`plan_cache_mode = auto`), PostgreSQL builds a fresh **custom plan** for the first five executions of a prepared statement, substituting the actual bind parameter values so the planner can consult MCV lists and histograms. It tracks the average estimated cost of those five custom plans. On the sixth execution, PostgreSQL builds a parameter-independent **generic plan** and compares its estimated cost (including planning overhead) against the custom plan average. If the generic plan looks cheaper or equal, PostgreSQL caches it and reuses it for all subsequent executions on that session.

```mermaid
flowchart TD
    A["Execute Prepared Statement"] --> B{"Execution count <= 5?"}
    B -->|"Yes (runs 1-5)"| C["Build Custom Plan and track average cost"]
    B -->|"No (run 6+)"| D{"Generic cost <= Custom average?"}
    D -->|"Yes"| E["Switch to cached Generic Plan"]
    D -->|"No"| F["Keep building Custom Plan"]
```

When column values are evenly distributed, switching to a generic plan saves planning CPU with no downside. On **skewed columns**—such as multi-tenant tables where one large tenant owns 99% of rows—the generic plan can make the exact opposite decision. I reproduced this in `PostgreSQL 19.0 (PGlite 0.6.3)` with a 100,000-row `events` table where `tenant_id = 1` holds 99,000 rows and `tenant_id` `2..1001` hold 1 row each:

```sql
CREATE TABLE events (
  id INTEGER PRIMARY KEY,
  tenant_id INTEGER NOT NULL,
  payload TEXT NOT NULL
);

INSERT INTO events (id, tenant_id, payload)
SELECT g, CASE WHEN g <= 99000 THEN 1 ELSE (g - 99000) + 1 END, 'payload-' || g
FROM generate_series(1, 100000) AS g;

CREATE INDEX idx_events_tenant ON events (tenant_id);
ANALYZE events;

PREPARE q_hot(int) AS SELECT id, payload FROM events WHERE tenant_id = $1;
```

Running `EXPLAIN EXECUTE q_hot(1)` six times in a row produced this transition:

```text
-- [Run 1..5: Custom Plan]
Seq Scan on events  (cost=0.00..1887.00 rows=99053 width=17)
  Filter: (tenant_id = 1)

-- [Run 6: Generic Plan switch]
Index Scan using idx_events_tenant on events  (cost=0.29..16.38 rows=348 width=17)
  Index Cond: (tenant_id = $1)
```

On runs 1 through 5, the planner knew `tenant_id = 1` was an MCV entry covering ~99,000 rows and rightly chose a `Seq Scan` (`cost=1887.00`). On run 6, the generic plan had no idea what `$1` would be, estimated an average of `rows=348` using `n_distinct`, and priced an `Index Scan` at `cost=16.38`. Because `16.38 <= 1887.00`, PostgreSQL switched to the generic plan and locked in an `Index Scan` even when fetching 99,000 rows for `tenant_id = 1`.

By contrast, repeating a rare tenant (`q_rare(2)`) stayed on a custom plan on run 6 because its custom `Index Scan` cost (`8.35`) was lower than the generic plan cost (`16.38`). On a separate uniformly distributed table (`uniform_events`, 1,000 tenants × 100 rows each), `q_uniform(42)` switched cleanly to `Recheck Cond: (tenant_id = $1)` on run 6 with identical `rows=100` estimates and no plan regression.

When an application query behaves differently from `psql`, reproduce it with `PREPARE` and six `EXPLAIN EXECUTE` calls, or inspect the generic plan immediately using `SET plan_cache_mode = force_generic_plan;`. If a skewed parameter is causing regressions, scope the fix narrowly: apply `SET LOCAL plan_cache_mode = force_custom_plan;` inside the affected transaction, or separate high-volume tenant queries. Avoid setting `force_custom_plan` globally, because simple primary-key lookups would pay repeated planning CPU on every call.

## Production pitfalls and execution plan checklist

> Right after a bulk `INSERT` or table migration, `autovacuum` has not yet run auto-analyze, leaving table statistics empty or severely stale. Row estimates can be off by thousands of times and lure the planner into a slow `Nested Loop`. Always end bulk-load and migration scripts with an explicit `ANALYZE`. Starting with PostgreSQL 18, `pg_upgrade` can preserve optimizer statistics across major upgrades, but on PostgreSQL 17 and earlier you still need to run `vacuumdb --all --analyze-in-stages` immediately after upgrading.
{: .prompt-warning }

Before touching indexes or rewriting SQL in production, run through these five checks in order:

- [ ] **Check buffers and serialization together**: On PostgreSQL 17 and older, always write `EXPLAIN (ANALYZE, BUFFERS)` explicitly (it is on by default in PostgreSQL 18+). Add `SERIALIZE` when app latency exceeds `Execution Time`, and `MEMORY` when `Planning Time` spikes.
- [ ] **Start from the deepest node and hunt for 10x row-estimate gaps**: When `rows` and `actual rows` diverge sharply, inspect `pg_stat_user_tables` and `pg_stats` first, and evaluate `CREATE STATISTICS` for correlated predicates.
- [ ] **Account for `loops` and inclusive node timings**: Remember that `actual time` and `rows` are per-loop averages; multiply by `loops` for node totals, and read the footer `Execution Time` separately from parent-node inclusive timings.
- [ ] **Inspect waste indicators**: `Rows Removed by Filter` points to weak index predicates, non-zero `Heap Fetches` points to `VACUUM` lag on the Visibility Map, and `Batches > 1` or `Heap Blocks: lossy` signals that `work_mem` is too small for the query.
- [ ] **Test under application conditions**: For parameterized JDBC or Spring queries on skewed columns, run `PREPARE`/`EXECUTE` six times to check for generic plan transitions, and wrap write-query diagnostics in `BEGIN ... ROLLBACK` on staging only.

### References

{% linkpreview "https://www.postgresql.org/docs/18/using-explain.html" %}

{% linkpreview "https://www.postgresql.org/docs/18/sql-explain.html" %}

{% linkpreview "https://www.postgresql.org/docs/18/planner-stats.html" %}
