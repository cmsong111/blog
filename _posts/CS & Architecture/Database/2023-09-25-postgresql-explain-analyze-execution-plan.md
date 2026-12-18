---
title: "PostgreSQL EXPLAIN ANALYZE로 실행 계획 읽는 방법"
description: "PostgreSQL 17·18 기준 EXPLAIN ANALYZE 지표, 스캔·조인 비용 모델, CREATE STATISTICS 통계 보정, Prepared Statement의 Generic Plan 전환을 실행 결과로 정리합니다."
date: 2023-09-25 10:00:00 +0900
tags: [database, postgresql, performance, troubleshooting]
alt_url: /en/posts/postgresql-explain-analyze-execution-plan/
mermaid: true
---

> 느린 쿼리를 고칠 때 인덱스부터 추가하기 전에 실행 계획이 무엇을 말하는지 먼저 읽어야 합니다. 이 글에서는 PostgreSQL 17·18의 `EXPLAIN ANALYZE` 지표, 스캔·조인 비용 모델, `CREATE STATISTICS`로 행 수 추정 오차를 교정하는 방법, 그리고 Prepared Statement의 Generic Plan 전환 원리를 실행 결과로 정리합니다.

> 기능 기준은 PostgreSQL 17·18 공식 문서이며, 본문의 `EXPLAIN` 출력과 수치는 `PostgreSQL 19.0 (PGlite 0.6.3)`에서 직접 관찰한 결과입니다. `MEMORY`·`SERIALIZE`는 PostgreSQL 17에서, 기본 `BUFFERS` ON과 `Index Searches`는 PostgreSQL 18에서 도입되었습니다.
{: .prompt-info }

## 인덱스가 있는데도 느린 쿼리를 실행 계획으로 읽어야 하는 이유

토이 프로젝트의 게시판 목록 API가 데이터 10만 건을 넘기면서 응답 시간이 1초 가까이 치솟은 적이 있습니다. `WHERE` 절 컬럼에 인덱스가 이미 걸려 있으니 쿼리는 문제없을 거라 여겼지만, `EXPLAIN`을 찍어 보니 `cost=0.00..1834.00` 같은 숫자만 보였고 왜 `Seq Scan`이 선택되었는지 설명하지 못했습니다. 감으로 인덱스를 하나 더 붙였다가 쓰기 성능만 떨어뜨린 뒤에야 공식 문서의 "Using EXPLAIN"을 처음부터 읽으며 실행 계획 해석 기준을 정리했습니다.

실무에서 가장 흔한 실수는 플래너의 추정치와 실제 실행 결과를 구분하지 않는 것입니다. PostgreSQL 플래너는 테이블을 직접 읽지 않고 카탈로그 통계만으로 반환 행 수를 예측한 뒤 가장 저렴해 보이는 경로를 고릅니다. 통계가 낡았거나 두 컬럼 사이에 상관관계가 있으면 추정이 실제와 열 배 이상 어긋나고, 그 상태에서 인덱스를 추가해도 잘못된 조인 전략은 그대로 남습니다.

따라서 쿼리 튜닝의 출발점은 "인덱스를 타는가"를 확인하는 것이 아니라, 각 노드가 실제로 몇 페이지를 읽었고 예상 행 수와 실제 행 수가 얼마나 벌어졌는지 대조하는 데 있습니다. 버퍼 히트와 디스크 읽기, 필터로 버려진 행 수, 바인드 파라미터에 따른 계획 전환까지 함께 보아야 병목의 진짜 원인을 좁힐 수 있습니다. 아래에서는 실행 계획 트리의 핵심 지표부터 비용 모델, 확장 통계, 그리고 `psql`과 애플리케이션 계획이 갈리는 Prepared Statement의 Generic Plan 전환까지 순서대로 살펴봅니다.

## 실행 계획 트리 구조와 핵심 지표 해석

PostgreSQL 실행 계획은 **트리** 구조입니다. 들여쓴 자식 노드가 행을 생산해 부모 노드로 올리고, 부모 노드는 필터링·정렬·조인·`Limit`을 수행합니다. 가장 안쪽 노드부터 루트로 올라오며 추정치와 실측치를 대조합니다.

- `cost=시작..총비용 rows=예상행수 width=평균바이트`: 통계 기반 **추정치**입니다. 시작 비용은 첫 행 반환 전 준비 비용(`Sort`, `Hash` 구축 등), 총 비용은 전체 반환까지의 누적 비용이며 `seq_page_cost`(기본 `1.0`) 기준 상대값입니다.
- `actual time=첫행ms..마지막행ms rows=실제행수 loops=반복횟수`: `ANALYZE` **실측치**입니다. `actual time`과 `rows`는 **루프 1회 평균**이므로 노드 총량은 `loops`를 곱합니다. 각 노드 시간에는 자식 시간이 포함되므로 전체 소요 시간은 하단 `Execution Time`을 읽습니다.
- `Buffers: shared hit=a read=b dirtied=c written=d`: 공유 버퍼 히트(`hit`), OS 캐시·디스크 읽기(`read`), 힌트 비트 갱신 등 페이지 수정(`dirtied`), 디스크 플러시(`written`) 페이지 수입니다. 실행 시간은 캐시에 따라 흔들리지만 버퍼 수는 쿼리 효율을 일관되게 보여줍니다.

PostgreSQL 17·18에서 추가된 진단 옵션은 다음과 같습니다.

| 도입 버전 | 옵션 / 지표 | 확인 가능한 정보 |
| :--- | :--- | :--- |
| PostgreSQL 17 | `EXPLAIN (MEMORY)` | 플래닝 메모리 사용량(`Planning: Memory: used=... allocated=...`) |
| PostgreSQL 17 | `EXPLAIN (ANALYZE, SERIALIZE)` | 결과 직렬화 시간·크기(`Serialization: time=... output=...`), TOAST 해제 비용 |
| PostgreSQL 18 | 기본 `BUFFERS` ON | `EXPLAIN ANALYZE`만으로 `Buffers` 자동 출력(17 이하는 명시 필요) |
| PostgreSQL 18 | `Index Searches` | 인덱스 스캔의 실제 B-Tree 탐색 횟수(`IN`/`ANY`, Skip Scan 확인) |

`EXPLAIN ANALYZE`는 결과를 버리므로 대형 `jsonb`·`text` 컬럼의 TOAST 해제 비용이 빠집니다. 앱 체감 지연과 `Execution Time`이 다르면 `SERIALIZE`를 켜서 확인합니다.

## 스캔 노드와 조인 알고리즘의 선택 기준

플래너는 `seq_page_cost = 1.0`, `random_page_cost = 4.0`, `cpu_tuple_cost = 0.01` 같은 비용 상수로 계획을 평가합니다. 기본 `random_page_cost = 4.0`은 HDD 기준이므로 SSD 서버에서는 `1.1`~`1.5`, `effective_cache_size`는 전체 RAM의 50~75%로 조정하는 것이 일반적입니다.

| 스캔 노드 | 선택되는 상황 | 확인할 핵심 지표 |
| :--- | :--- | :--- |
| `Seq Scan` | 소형 테이블 또는 전체 행의 상당 비율 조회 | `Rows Removed by Filter` |
| `Index Scan` | 소수 행 조회 또는 `ORDER BY ... LIMIT` 활용 | `Index Cond`, `Index Searches`(PG 18+) |
| `Index Only Scan` | 조회 컬럼이 인덱스 키·`INCLUDE`에 모두 포함 | `Heap Fetches` (`0`이 이상적) |
| `Bitmap Heap Scan` | 중간 비율 조회 또는 다중 인덱스 `AND`/`OR` 결합 | `Recheck Cond`, `Heap Blocks: exact/lossy` |

`Bitmap Heap Scan`은 비트맵이 `work_mem`을 넘기면 페이지 단위(`lossy`)로 격하되어 힙 페이지의 모든 행을 `Recheck Cond`로 다시 검사합니다.

| 조인 노드 | 유리한 상황 | 운영 주의점 |
| :--- | :--- | :--- |
| `Nested Loop` | 바깥 입력이 작고 안쪽에 조인 키 인덱스가 있을 때 | 바깥 행 수 과소 추정 시 안쪽 스캔이 수만 번 반복 |
| `Hash Join` | 등호 조인, 해시 테이블이 `work_mem × hash_mem_multiplier` 이내 | `Batches > 1`이면 디스크 임시 파일 스필 발생 |
| `Merge Join` | 양쪽 입력이 조인 키로 이미 정렬된 경우 | 정렬이 없으면 `Sort` 비용이 추가되어 불리 |

**언제 `EXPLAIN ANALYZE`를 쓰지 말아야 하는가**: 프로덕션에서 비용도 모르는 무거운 조회나 쓰기 쿼리에 바로 `EXPLAIN ANALYZE`를 돌려서는 안 됩니다. `EXPLAIN ANALYZE`는 쿼리를 실제로 끝까지 실행하므로, 무거운 조회는 `EXPLAIN`으로 계획부터 확인하고 쓰기 쿼리는 스테이징에서 `BEGIN; EXPLAIN ANALYZE ...; ROLLBACK;`으로 감싸야 합니다. 롤백하더라도 실행 중 행 잠금이 걸리고 시퀀스(`nextval`) 같은 비-트랜잭션 부수 효과는 유지됩니다.

## 플래너 통계와 행 수 추정 오차가 계획을 망치는 과정

실행 계획이 나쁜 이유의 상당수는 비용 모델이 아니라 **예상 행 수 오차**입니다. `ANALYZE`는 테이블 표본 페이지를 읽어 `pg_statistic`(뷰는 `pg_stats`)에 컬럼별 통계를 저장합니다.

- `n_distinct`: 고유값 개수 추정치입니다. 양수는 고유값 개수, 음수는 전체 행 대비 비율(`-1`은 전 행 고유)입니다.
- `most_common_vals`(MCV) · `most_common_freqs`: 최빈값과 빈도로, 편향 컬럼의 선택도 계산에 쓰입니다.
- `histogram_bounds`: MCV 외 값들의 동일 빈도 경계값으로, 범위 조건 추정에 쓰입니다.
- `correlation`: 컬럼 논리 순서와 힙 물리 순서의 상관계수(`-1.0`~`1.0`)로, `1`에 가까울수록 `Index Scan` 비용이 낮아집니다.

인덱스를 바꾸기 전에 먼저 마지막 통계 갱신 시점과 `pg_stats`에 저장된 값을 직접 확인합니다.

```sql
-- 마지막 ANALYZE 시점과 이후 변경된 행 수 확인
SELECT relname, last_analyze, last_autoanalyze, n_live_tup, n_mod_since_analyze
FROM pg_stat_user_tables
WHERE relname = 'posts';

-- 컬럼별 플래너 통계 조회
SELECT attname, n_distinct, most_common_vals, most_common_freqs, correlation
FROM pg_stats
WHERE tablename = 'posts' AND attname IN ('board_id', 'status');
```

문제는 기본 `ANALYZE`가 **각 컬럼을 독립으로만 수집**한다는 점입니다. 전체 10만 행에서 `board_id = 1`과 `status = 'status_1'`이 각각 10%이고 실제로는 1:1 상관관계가 있다면, 플래너는 두 조건을 독립으로 보고 확률을 곱합니다.

$$0.1 \times 0.1 = 0.01 \quad (100{,}000 \times 0.01 = 1{,}000\text{행})$$

실제 10,000행을 1,000행으로 10배 과소 추정하면 후속 조인에서 `Nested Loop`가 선택되어 성능이 무너집니다. 이를 보정하는 도구가 **확장 통계(`CREATE STATISTICS`)**입니다. `dependencies`는 컬럼 간 기능적 종속 관계를 기록해 다중 등호 조건을 교정하고, `ndistinct`는 `GROUP BY` 복합 그룹 수를, `mcv`는 다중 컬럼 값 쌍의 빈도를 직접 저장해 `AND`/`OR`/`IN` 조건까지 정밀하게 추정합니다. 단일 컬럼 표본 자체가 부족할 때는 `ALTER TABLE ... ALTER COLUMN ... SET STATISTICS 1000`으로 표본 타깃을 높인 뒤 `ANALYZE`를 실행합니다.

## PostgreSQL에서 직접 확인하는 통계와 실행 계획 변화

`PostgreSQL 19.0 (PGlite 0.6.3)` 환경에서 강한 상관관계를 가진 10만 행 `posts` 테이블을 만들고 확장 통계 전후와 신규 `EXPLAIN` 옵션을 직접 측정했습니다.

```sql
-- 100,000행 생성: board_id 1..10과 status 'status_1'..'status_10'이 1:1 대응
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

확장 통계 없이 다음 쿼리에 `EXPLAIN (ANALYZE, BUFFERS)`를 실행한 결과입니다.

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

예상 `rows=1005` 대비 실제 `rows=10000.00`으로 약 10배 오차가 발생했습니다. 이제 `dependencies` 확장 통계를 만들고 `ANALYZE` 후 같은 쿼리를 다시 측정했습니다.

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

추정치가 `rows=9700`으로 교정되어 오차가 3% 수준으로 줄었습니다. 이 데이터는 1:1 기능적 종속 합성 셋이므로 부분 상관 데이터에서는 `dependencies, mcv`를 함께 지정해 비교하는 편이 좋습니다. 복합 인덱스 컬럼 순서별 버퍼 변화는 [B-Tree 복합 인덱스의 컬럼 순서 정하기](/posts/btree-index-composite-column-order/)에서 다뤘습니다.

같은 테이블에서 PostgreSQL 17의 `MEMORY`·`SERIALIZE`와 PostgreSQL 18의 기본 `BUFFERS`·`Index Searches`도 확인했습니다.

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

`Planning: Memory: used=17kB allocated=24kB`, `Serialization: time=0.014 ms output=2kB format=text`, `Index Searches: 1`이 함께 출력됩니다. `BUFFERS`를 뺀 `EXPLAIN ANALYZE` 단독 실행에서도 `Buffers: shared hit=7`과 `Index Searches: 1`이 자동 표시되었습니다.

![PostgreSQL PGlite 터미널에서 CREATE STATISTICS 전후 예상 행 수 변화(rows=1005에서 rows=9700)와 EXPLAIN MEMORY, SERIALIZE, Index Searches 출력을 확인한 화면](/assets/images/2026-12-16/pg-explain-stats-memory.png)
_그림 1. PostgreSQL 19.0 (PGlite 0.6.3)에서 관찰한 `CREATE STATISTICS (dependencies)` 전후 추정 행 수 변화와 `MEMORY`·`SERIALIZE`·`Index Searches` 출력._

## Prepared Statement와 Generic Plan 함정

`psql`에서 상수로 찍으면 빠른 쿼리가 JDBC·Spring 애플리케이션에서만 느려지는 현상은 대부분 **Prepared Statement 계획 캐싱** 때문입니다. 기본 `plan_cache_mode = auto`에서 플래너는 처음 5회까지 실제 바인드 값을 대입한 **Custom Plan**을 만들고 평균 비용을 기록합니다. 6회차에는 파라미터 값에 의존하지 않는 **Generic Plan**을 생성해 보고, 그 비용이 Custom Plan 평균 이하이면 Generic Plan으로 전환해 캐시합니다.

```mermaid
flowchart TD
    A["Prepared Statement 실행"] --> B{"실행 횟수 <= 5회?"}
    B -->|"예 (1~5회)"| C["Custom Plan 생성 및 평균 비용 누적"]
    B -->|"아니오 (6회 이상)"| D{"Generic 비용 <= Custom 평균?"}
    D -->|"예"| E["Generic Plan 전환 및 캐시"]
    D -->|"아니오"| F["Custom Plan 유지"]
```

데이터가 고르게 분포하면 플래닝 CPU를 아끼는 좋은 최적화지만, **특정 값에 행이 몰린 편향 테이블**에서는 역효과가 납니다. `PostgreSQL 19.0 (PGlite 0.6.3)`에서 10만 행 `events` 테이블(`tenant_id = 1`에 99,000행, `2..1001`에 각 1행)로 직접 확인했습니다.

```sql
CREATE TABLE events (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, payload TEXT NOT NULL);

INSERT INTO events (id, tenant_id, payload)
SELECT g, CASE WHEN g <= 99000 THEN 1 ELSE (g - 99000) + 1 END, 'payload-' || g
FROM generate_series(1, 100000) AS g;

CREATE INDEX idx_events_tenant ON events (tenant_id);
ANALYZE events;

PREPARE q_hot(int) AS SELECT id, payload FROM events WHERE tenant_id = $1;
```

`EXPLAIN EXECUTE q_hot(1)`을 1~6회 실행한 결과입니다.

```text
-- [Run 1..5: Custom Plan]
Seq Scan on events  (cost=0.00..1887.00 rows=99053 width=17)
  Filter: (tenant_id = 1)

-- [Run 6: Generic Plan 전환]
Index Scan using idx_events_tenant on events  (cost=0.29..16.38 rows=348 width=17)
  Index Cond: (tenant_id = $1)
```

1~5회차는 `tenant_id = 1`의 99,000행 MCV 통계를 알고 `Seq Scan(cost=1887.00)`을 골랐습니다. 반면 6회차 Generic Plan은 `$1`의 값을 몰라 평균 추정치 `rows=348`, `Index Scan(cost=16.38)`을 계산했고, 비용이 더 싸 보이므로 Generic Plan으로 전환했습니다. 결국 99,000행을 읽을 때도 `Seq Scan` 대신 `Index Scan`으로 접근하는 계획이 고정됩니다. 희귀 값 `q_rare(2)`는 Custom 비용(`8.35`)이 더 낮아 Custom Plan을 유지했고, 균등 분포 테이블(`uniform_events`, 1,000개 테넌트 × 100행)은 6회차에 자연스럽게 `$1` Generic Plan으로 전환되었습니다.

애플리케이션 계획이 의심되면 `PREPARE`/`EXECUTE`를 6회 돌려 보거나 `SET plan_cache_mode = force_generic_plan;`으로 확인합니다. 편향 쿼리만 문제라면 해당 트랜잭션에서 `SET LOCAL plan_cache_mode = force_custom_plan;`을 적용하거나 대형 테넌트 쿼리를 분리합니다. 전역 `force_custom_plan`은 단순 PK 조회까지 매번 플래닝 비용을 치르게 되므로 피해야 합니다.

## 운영 함정과 실행 계획 진단 체크리스트

> 대량 `INSERT`나 이관 직후에는 `autovacuum`의 자동 `ANALYZE`가 아직 돌지 않아 통계가 낡아 있습니다. 예상 행 수가 수천 배 틀려 `Nested Loop`가 선택되기 쉬우므로 마이그레이션 끝에 수동 `ANALYZE`를 반드시 넣어야 합니다. PostgreSQL 18부터는 `pg_upgrade` 시 통계 이전이 가능해졌지만, 17 이하 메이저 업그레이드 직후에는 `vacuumdb --all --analyze-in-stages`로 통계를 먼저 채워야 합니다.
{: .prompt-warning }

운영에서 느린 쿼리를 진단할 때는 아래 다섯 가지를 순서대로 확인합니다.

- [ ] **버퍼와 직렬화 비용을 함께 봤는가?**: PG 17 이하는 `EXPLAIN (ANALYZE, BUFFERS)`를 명시하고(18+ 기본 포함), 대형 컬럼은 `SERIALIZE`, 긴 플래닝 시간은 `MEMORY`로 확인합니다.
- [ ] **가장 안쪽 노드부터 예상·실제 `rows`가 10배 이상 벌어진 곳을 찾았는가?**: 오차가 크면 `pg_stat_user_tables`와 `pg_stats`를 확인하고, 상관 컬럼은 `CREATE STATISTICS`를 검토합니다.
- [ ] **`loops` 곱셈과 누적 시간을 구분했는가?**: `actual time`·`rows`는 루프 1회 평균이며, 전체 소요 시간은 하단 `Execution Time`과 노드별 순수 시간을 따로 읽습니다.
- [ ] **낭비 지표(`Rows Removed by Filter`, `Heap Fetches`, `Batches`, `lossy`)를 점검했는가?**: 각각 인덱스 조건, `VACUUM` 주기, 세션 `work_mem` 부족의 직접 신호입니다.
- [ ] **애플리케이션과 같은 조건으로 검증했는가?**: 편향 컬럼의 JDBC·Spring 쿼리는 `PREPARE`/`EXECUTE` 6회로 Generic Plan 전환을 확인하고, 쓰기 쿼리는 스테이징의 `BEGIN ... ROLLBACK` 안에서만 측정합니다.

### 참고 자료

{% linkpreview "https://www.postgresql.org/docs/18/using-explain.html" %}

{% linkpreview "https://www.postgresql.org/docs/18/sql-explain.html" %}

{% linkpreview "https://www.postgresql.org/docs/18/planner-stats.html" %}
