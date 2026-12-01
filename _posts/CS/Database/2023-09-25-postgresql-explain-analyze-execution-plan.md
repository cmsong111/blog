---
title: "PostgreSQL EXPLAIN ANALYZE로 실행 계획 읽는 방법"
description: "PostgreSQL 15의 EXPLAIN ANALYZE와 BUFFERS 출력을 읽는 순서, Seq·Index·Index Only·Bitmap 스캔과 Nested Loop·Hash·Merge 조인의 선택 기준, 예상과 실제 행 수가 어긋날 때 통계를 점검하는 방법을 정리합니다."
date: 2023-09-25 10:00:00 +0900
tags: [database, postgresql, performance, troubleshooting]
alt_url: /en/posts/postgresql-explain-analyze-execution-plan/
mermaid: true
---

> 느린 쿼리를 고칠 때 인덱스부터 추가하기 전에 실행 계획이 무엇을 말하는지 읽을 수 있어야 합니다. 이 글에서는 PostgreSQL `EXPLAIN ANALYZE` 출력의 각 숫자 의미, 스캔·조인 노드의 선택 기준, 예상과 실제 행 수가 어긋날 때 확인할 통계를 정리합니다.

> 기준 환경: PostgreSQL 15.4. PostgreSQL 15에서는 `ANALYZE`를 지정해도 `BUFFERS`가 자동으로 켜지지 않으므로 `EXPLAIN (ANALYZE, BUFFERS)`처럼 명시해야 합니다.
{: .prompt-info }

## 배경

토이 프로젝트의 게시판 목록 API가 데이터 10만 건을 넘기면서 1초 가까이 걸리기 시작했습니다. `EXPLAIN`을 찍어 보긴 했지만 `cost=0.00..1834.00`이 무엇을 뜻하는지, 왜 인덱스가 있는데 `Seq Scan`이 나오는지 설명하지 못했습니다. 그래서 공식 문서의 "Using EXPLAIN" 장을 처음부터 읽고, 직접 데이터를 만들어 노드를 하나씩 바꿔 보며 정리했습니다.

## 동작 원리

실행 계획은 **트리**입니다. 부모 노드는 들여쓴 자식 노드에서 행을 받아 처리합니다. 각 노드에는 두 종류의 숫자가 붙습니다.

- `cost=시작비용..총비용 rows=예상행수 width=평균바이트`: 플래너가 통계로 **추정한 값**입니다. 비용 단위는 `seq_page_cost`(기본 1.0) 기준 상대값입니다.
- `actual time=첫행ms..마지막행ms rows=실제행수 loops=반복횟수`: `ANALYZE`로 **실제 실행한 결과**입니다. `rows`와 `time`은 루프당 평균입니다. 노드별 총량은 `loops`를 곱합니다. 노드 시간에는 자식 실행도 포함되므로 전체 시간은 마지막의 `Execution Time`을 읽습니다.
- `Buffers: shared hit=a read=b`: 공유 버퍼에서 찾은 페이지(hit)와 디스크나 OS 캐시에서 읽어 온 페이지(read) 수입니다.

플래너는 `pg_statistic`(뷰는 `pg_stats`)에 저장된 컬럼 통계로 행 수를 추정하고, 그 추정치로 각 후보 계획의 비용을 계산해 가장 싼 것을 고릅니다.

```mermaid
flowchart TD
    A["ANALYZE가 표본 수집"] --> B["pg_stats 통계 저장"]
    B --> C["플래너가 예상 행 수 계산"]
    C --> D["후보 계획별 cost 비교"]
    D --> E["최저 cost 계획 실행"]
    E --> F["actual rows와 비교해 오차 확인"]
```

따라서 실행 계획이 나쁜 이유의 상당수는 비용 모델이 아니라 **예상 행 수가 틀린 것**에서 시작합니다. 예상 1건, 실제 5만 건이면 플래너는 Nested Loop를 고르고, 그 안쪽 인덱스 스캔이 5만 번 반복됩니다.

## 비교와 선택 기준

스캔 노드는 읽을 행의 비율에 따라 달라집니다.

| 스캔 노드 | 선택되는 상황 | 출력에서 볼 지점 |
| :--- | :--- | :--- |
| Seq Scan | 테이블의 상당 부분을 읽거나 테이블이 작을 때 | `Rows Removed by Filter` |
| Index Scan | 소수의 행을 인덱스 순서대로 읽을 때 | `Index Cond` |
| Index Only Scan | 필요한 컬럼이 모두 인덱스에 있을 때 | `Heap Fetches` (0에 가까울수록 좋음) |
| Bitmap Heap Scan | 중간 비율의 행, 또는 여러 인덱스를 OR/AND 결합할 때 | `Recheck Cond`, `Heap Blocks: exact/lossy` |

조인 노드는 양쪽 입력 크기와 정렬 여부로 결정됩니다.

| 조인 노드 | 유리한 상황 | 주의점 |
| :--- | :--- | :--- |
| Nested Loop | 바깥 입력이 작고 안쪽에 인덱스가 있을 때 | 바깥 행 수 추정이 틀리면 급격히 느려짐 |
| Hash Join | 등호 조인, 해시 테이블이 `work_mem × hash_mem_multiplier`에 들어갈 때 | `Batches`가 1보다 크면 디스크 사용 |
| Merge Join | 양쪽이 이미 조인 키로 정렬되어 있을 때 | 정렬 비용이 추가되면 불리 |

부하가 큰 쿼리는 먼저 일반 `EXPLAIN`으로 계획만 봅니다. 읽기 쿼리는 읽기 복제본에서 확인할 수 있고, 쓰기 쿼리는 쓰기 가능한 테스트 DB에서 실행합니다. `EXPLAIN ANALYZE`는 문장을 실행합니다. 트랜잭션으로 감싸 롤백하더라도 실행 중에는 잠금을 잡고 시퀀스 값이 소비될 수 있습니다. [PostgreSQL EXPLAIN](https://www.postgresql.org/docs/15/sql-explain.html) · [시퀀스 함수](https://www.postgresql.org/docs/15/functions-sequence.html)

## 진단과 적용

아래는 게시판 목록 쿼리와 설명용으로 단순화한 실행 계획입니다. 수치는 노드를 읽기 위한 예시입니다.

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT p.id, p.title, u.nickname
FROM post p JOIN users u ON u.id = p.user_id
WHERE p.board_id = 3
ORDER BY p.created_at DESC
LIMIT 20;
```

```text
Limit  (cost=4120.55..4120.60 rows=20 width=52) (actual time=812.4..812.4 rows=20 loops=1)
  Buffers: shared hit=1204 read=7310
  ->  Sort  (cost=4120.55..4170.55 rows=20000 width=52) (actual time=812.4..812.4 rows=20 loops=1)
        Sort Key: p.created_at DESC
        Sort Method: top-N heapsort  Memory: 30kB
        ->  Hash Join  (actual time=3.1..790.2 rows=33412 loops=1)
              ->  Seq Scan on post p  (actual time=0.0..760.8 rows=33412 loops=1)
                    Filter: (board_id = 3)
                    Rows Removed by Filter: 66588
```

예시의 `Seq Scan`은 66,588행을 버리고 33,412행을 다음 노드에 전달합니다. 위쪽의 top-N heapsort는 들어온 행을 모두 검사하면서 상위 후보 20개만 유지합니다. `read=7310`은 공유 버퍼에 가져온 블록 수입니다. `(board_id, created_at)` 인덱스를 붙이면 순서대로 읽는 계획을 고려할 수 있습니다. 실제 인덱스 전후 버퍼 비교는 [복합 인덱스 컬럼 순서 실습](/posts/btree-index-composite-column-order/)에 정리했습니다.

예상과 실제 행 수가 크게 다르면 통계를 먼저 확인합니다.

```sql
-- 마지막 통계 수집 시각
SELECT relname, last_analyze, last_autoanalyze, n_live_tup, n_mod_since_analyze
FROM pg_stat_user_tables WHERE relname = 'post';

-- 컬럼 분포 통계
SELECT attname, n_distinct, most_common_vals, correlation
FROM pg_stats WHERE tablename = 'post' AND attname = 'board_id';

-- 표본 크기를 키우고 다시 수집
ALTER TABLE post ALTER COLUMN board_id SET STATISTICS 1000;
ANALYZE post;

-- board_id = 3 AND status = 'PUBLISHED'처럼 같은 테이블의 두 등호 조건에 사용
CREATE STATISTICS st_post_board_status (dependencies) ON board_id, status FROM post;
ANALYZE post;
```

## 운영 함정 및 정리

> 주의: 대량 INSERT나 데이터 이관 직후에는 autovacuum의 자동 ANALYZE가 돌기 전이라 통계가 비어 있거나 낡아 있습니다. 이 상태에서는 예상 행 수가 수천 배 틀려 Nested Loop가 선택되기 쉽습니다. 마이그레이션 스크립트 마지막에는 수동 `ANALYZE`를 넣어 두는 것이 좋습니다. 또 바인드 파라미터를 쓰는 prepared statement는 여러 번 실행된 뒤 generic plan으로 바뀔 수 있어서, `psql`에서 상수로 찍은 계획과 애플리케이션 계획이 다를 수 있습니다.
{: .prompt-warning }

실행 계획은 안쪽 노드부터, 예상과 실제의 차이부터 읽는 것이 핵심이었습니다.

- [ ] `EXPLAIN (ANALYZE, BUFFERS)`로 `BUFFERS`까지 함께 확인했는가?
- [ ] 각 노드의 `rows` 예상값과 실제값 차이가 10배 이상 나는 곳은 없는가?
- [ ] 반복 횟수를 확인했는가? 전체 `Execution Time`과 자식을 포함한 노드 시간을 따로 읽었는가?
- [ ] `Rows Removed by Filter`, `Heap Fetches`, `Batches` 같은 낭비 지표를 확인했는가?
- [ ] 쓰기 쿼리는 트랜잭션 안에서 실행하고 롤백했는가?
