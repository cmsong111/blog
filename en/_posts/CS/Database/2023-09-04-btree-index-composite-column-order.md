---
title: "Choosing column order for composite B-tree indexes"
description: "How B-Tree page layout, the leftmost prefix rule, equality vs. range column order, and covering indexes work in PostgreSQL 15 and MySQL 8.0."
date: 2023-09-04 10:00:00 +0900
tags: [database, postgresql, performance]
alt_url: /posts/btree-index-composite-column-order/
mermaid: true
---

> Putting "frequently queried columns first" isn't enough to make a composite index work. This post walks through B-Tree page ordering, the leftmost prefix rule, equality-before-range column placement, and covering indexes in PostgreSQL and InnoDB.

> The discussion uses PostgreSQL 15 and MySQL 8.0 InnoDB. The comparison below ran on PostgreSQL 17.11 in Docker with one million generated rows.
{: .prompt-info }

## Background

A query for one user’s recent orders can give a PostgreSQL index scan both a date range and a user ID. When the date leads the index, the scan still crosses the portion for all users within that date range. The position of the user ID determines how much of the index the executor can skip.

That mistake changed how I think about indexes. A B-Tree index isn't a magic lookup accelerator; it's a **sorted data structure**, and query performance comes down to how far your `WHERE` and `ORDER BY` clauses can follow that sort order.

## How B-Tree indexes work under the hood

A B-Tree index is a balanced tree made up of root, branch, and leaf pages. Leaf pages store **index keys in sorted order** and link to neighboring leaves via doubly linked pointers, so a range scan walks sideways across adjacent pages without climbing back up the tree. Because the tree height typically stays at 3 to 4 levels even on tables with millions of rows, finding a single key takes only a handful of page reads.

```mermaid
flowchart TD
    A["Root page"] --> B["Branch page"]
    B --> C["Leaf page (sorted keys)"]
    C --> D{"Storage engine"}
    D -->|"PostgreSQL"| E["Fetch heap tuple by TID"]
    D -->|"InnoDB"| F["Re-lookup clustered index by PK"]
```

One layer deeper, PostgreSQL and InnoDB store different pointers in their leaf pages, and that difference shapes how covering indexes and random I/O behave:

- **PostgreSQL**: Table data lives in an unordered heap. Each index leaf entry holds `(key, TID)`, where the Tuple Identifier (`TID`) is a `(block number, offset)` pair that jumps straight to the physical heap page. Pages are 8KB, and since PostgreSQL 13, B-Tree deduplication packs duplicate keys into posting lists to shrink index size.
- **InnoDB**: The table itself is a clustered index ordered by the primary key. Secondary index leaf entries store `(key, PK value)` instead of a physical row pointer. If a query needs columns outside the index, InnoDB performs a second lookup into the clustered index using that PK. The default page size is 16KB.

A composite index on `(a, b, c)` sorts by `a` first, by `b` within each value of `a`, and by `c` within each `(a, b)` pair. In an ordinary PostgreSQL 15 B-tree range scan, leading equalities and the first inequality set the bounds. Conditions on later columns can still be checked in the index. [PostgreSQL multicolumn indexes](https://www.postgresql.org/docs/15/indexes-multicolumn.html)

## Column order rules and trade-offs

Here is how a `(a, b, c)` composite index behaves across common query patterns:

| Query predicate | How `(a, b, c)` is used | Behavior |
| :--- | :--- | :--- |
| `a = ? AND b = ? AND c = ?` | All three columns narrow the search | Best case; direct range lookup |
| `a = ? AND b > ? AND c = ?` | `a` and `b` narrow the search; `c` is filtered | `c` is ordered within each `(a, b)` group |
| `b = ? AND c = ?` | Leading column missing | PostgreSQL 15 may choose a table scan. MySQL can consider skip scan for eligible queries. |
| `a = ? ORDER BY b` | Can skip sorting | Leaf order already matches `ORDER BY` |
| `a IN (?, ?) AND b = ?` | Multiple narrow range lookups | Effective when the `IN` list is short |

From this layout, I apply three ordering rules when designing a composite index:

1. **Place equality columns before range columns.** For `WHERE a = ? AND b BETWEEN ...`, `(a, b)` lets the engine jump directly to `a` and scan only the matching slice of `b`. Reversing it to `(b, a)` forces the engine to scan every entry in the `b` range and filter `a` row by row.
2. **Choose among equality columns by the other queries.** If both columns always have equality conditions, either order constrains the same pair. Check which column is queried alone and which order serves the sort.
3. **Match the order for `LIMIT` queries.** With a matching ordered scan and enough qualifying rows, `(user_id, created_at)` can return recent orders directly in order and stop at the limit.

A **covering index** takes this one step further by containing every column the query selects, making an index-only read possible. PostgreSQL may still check heap visibility. PostgreSQL reports this as an `Index Only Scan`, while MySQL shows `Extra: Using index`. Since PostgreSQL 11, you can use the `INCLUDE` clause to attach non-key payload columns to leaf pages without paying the cost of keeping them in branch pages or sorting on them.

On write-heavy tables, each additional index adds maintenance and space costs. Before removing an apparently redundant `(a)` index, check its constraints, predicates, and plans. Even a column with few distinct values can benefit from an index if a query regularly selects a rare value.

## Verifying with execution plans

Run this in a scratch PostgreSQL database. The input rows and cutoff are fixed, and the only index change is column order. Both queries select `id`, so neither index covers the projection.

```sql
CREATE TABLE orders (
    id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id    bigint NOT NULL,
    created_at timestamptz NOT NULL
);
INSERT INTO orders (user_id, created_at)
SELECT (i - 1) % 10000 + 1,
       TIMESTAMPTZ '2023-09-04 00:00:00+00' - i * interval '31 seconds'
FROM generate_series(1, 1000000) AS sample(i);
ANALYZE orders;

CREATE INDEX idx_orders_created_user ON orders (created_at, user_id);
EXPLAIN (ANALYZE, BUFFERS, TIMING OFF)
SELECT id, created_at FROM orders
WHERE user_id = 42 AND created_at >= TIMESTAMPTZ '2023-08-05 00:00:00+00'
ORDER BY created_at DESC LIMIT 20;

DROP INDEX idx_orders_created_user;
CREATE INDEX idx_orders_user_created ON orders (user_id, created_at);
EXPLAIN (ANALYZE, BUFFERS, TIMING OFF)
SELECT id, created_at FROM orders
WHERE user_id = 42 AND created_at >= TIMESTAMPTZ '2023-08-05 00:00:00+00'
ORDER BY created_at DESC LIMIT 20;
```

| Index order | Plan under the limit | Shared hit | Shared read |
| --- | --- | ---: | ---: |
| `(created_at, user_id)` | Backward index scan | 18 | 323 |
| `(user_id, created_at)` | Bitmap heap scan and sort | 12 | 3 |

Both plans returned 9 rows. The second plan visited fewer buffers, even though it used a sort. These are the execution buffers at the limit node from one run. A hit means the block was in PostgreSQL’s shared buffers. A read means it had to be loaded into those buffers and can still come from the OS cache. Counts and chosen nodes depend on data, statistics, and cache state. For more detail, see [reading PostgreSQL execution plans](/en/posts/postgresql-explain-analyze-execution-plan/). [PostgreSQL EXPLAIN](https://www.postgresql.org/docs/17/sql-explain.html)

In MySQL 8.0, with an existing InnoDB `orders` table and `id` primary key, you can inspect the query using `EXPLAIN FORMAT=TREE` or `EXPLAIN ANALYZE` (available since 8.0.18):

```sql
-- MySQL 8.0
CREATE INDEX idx_orders_user_created ON orders (user_id, created_at);
EXPLAIN FORMAT=TREE
SELECT id, created_at FROM orders
WHERE user_id = 42 AND created_at >= NOW() - INTERVAL 30 DAY
ORDER BY created_at DESC LIMIT 20;
```

Because InnoDB automatically appends the primary key (`id`) to every secondary index leaf entry, `(user_id, created_at)` is already a covering index for `SELECT id, created_at`—you don't need an `INCLUDE` clause.

## Production pitfalls and checklist

> Wrapping an indexed column in a function or triggering an implicit type cast—such as `WHERE date(created_at) = ...` or comparing a `varchar` column to an integer—can make an ordinary range scan on that column unavailable. Use bounds on the indexed column or check whether a matching expression index is appropriate. Also remember that PostgreSQL's `Index Only Scan` skips heap access only for pages marked all-visible in the visibility map. On heavily updated tables, a high `Heap Fetches` count means the scan is still hitting the heap frequently.
{: .prompt-warning }

Designing a composite index comes down to asking how far a query can walk along the B-Tree's sorted leaf pages. Before creating a new index, I run through this checklist:

- [ ] Are equality predicate columns placed ahead of range predicate columns?
- [ ] Do any other queries need to filter without the leading column?
- [ ] Does the index order match the `ORDER BY ... LIMIT` sort order?
- [ ] Does the new index duplicate the prefix of an existing index?
- [ ] Did `EXPLAIN (ANALYZE, BUFFERS)` confirm that buffer reads actually dropped?
