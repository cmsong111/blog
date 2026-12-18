---
title: "B-Tree 복합 인덱스의 컬럼 순서 정하기"
description: "B-Tree 페이지 구조와 PostgreSQL·InnoDB 리프 차이, 등호·범위·정렬 배치 기준, PostgreSQL 17 SAOP·18 Skip Scan, 커버링 인덱스와 Visibility Map 동작을 실행 결과와 함께 정리합니다."
date: 2023-09-04 10:00:00 +0900
tags: [database, postgresql, performance]
alt_url: /en/posts/btree-index-composite-column-order/
mermaid: true
---

> 복합 인덱스의 성능은 "자주 쓰는 컬럼을 앞에 두는가"가 아니라 B-Tree 리프 정렬 순서를 쿼리가 어디까지 따라갈 수 있는가에서 갈립니다. 20만 행 주문 테이블에서 `(created_at, user_id)`를 `(user_id, created_at)`으로 바꾸면 공유 버퍼 접근이 96페이지에서 23페이지로, `INCLUDE (id)`와 `VACUUM`을 더하면 4페이지로 줄어듭니다.

> 아키텍처 설명은 PostgreSQL 17·18과 MySQL 8.4 LTS 공식 문서를 기준으로 합니다. `EXPLAIN (ANALYZE, BUFFERS)` 수치는 로컬 `PostgreSQL 19.0 (PGlite 0.6.3)` 20만 행 `orders` 테이블에서 직접 측정했으며, 기능별 도입 버전(PG 17 SAOP, PG 18 Skip Scan·`Index Searches`)을 구분 표기합니다.
{: .prompt-info }

## 복합 인덱스 순서를 잘못 잡았을 때 벌어지는 일

주문 이력이나 감사 로그 테이블에서 가장 흔한 쿼리는 "특정 사용자의 최근 주문 20건"입니다. `WHERE user_id = 42 AND created_at >= '2026-05-01' ORDER BY created_at DESC LIMIT 20` 형태가 대표적입니다. 이때 최근 기간 조회가 많다는 이유로 `(created_at, user_id)` 순으로 복합 인덱스를 만들면 문제가 시작됩니다.

`EXPLAIN`에 `Index Scan Backward using idx_orders_created_user`가 뜨고 `Index Cond`에 두 컬럼이 모두 보여도 안심할 수 없습니다. `created_at`이 선두이면 스토리지 엔진은 지정한 시점 이후의 **모든 사용자 주문**을 역순으로 훑으며 `user_id = 42`인 행 20건을 채울 때까지 리프와 테이블 페이지를 계속 넘겨야 합니다.

개발 환경에서는 캐시된 몇십 페이지 차이가 숨겨지지만, 운영 환경에서 수백만 행이 쌓이면 버퍼 풀 경합과 랜덤 I/O로 이어집니다. 최근 주문이 없는 사용자를 조회할 때는 기간 내 전체 인덱스를 끝까지 훑어 응답 시간이 수백 밀리초까지 튀는 꼬리 지연(tail latency)이 발생합니다. 결국 복합 인덱스 설계의 핵심은 실행 계획에 인덱스 이름이 찍혔느냐가 아니라, 리프 스캔의 시작점과 종료점이 얼마나 좁게 잘리느냐입니다. 이 기준을 알면 쿼리 튜닝 시 불필요한 인덱스 추가를 막을 수 있습니다.

## B-Tree 페이지 구조와 PostgreSQL·InnoDB 리프 차이

관계형 DB의 기본 B-Tree 인덱스(B+Tree 변형)는 루트, 브랜치, 리프 페이지로 구성된 균형 트리입니다. 수천만 행에서도 트리 높이가 3~4단계에 머물러 단건 탐색이 일정한 페이지 접근으로 끝납니다. 리프 엔트리는 컬럼 순서대로 정렬되고 양방향 링크로 연결됩니다. PostgreSQL은 **Lehman-Yao 알고리즘**으로 페이지마다 **high key**와 오른쪽 링크를 유지해 페이지 분할 중에도 상위 노드를 잠그지 않고 스캔을 이어갑니다.

```mermaid
flowchart TD
    A["루트 페이지"] --> B["브랜치 페이지"]
    B --> C["리프 페이지 (정렬된 키 · 형제 링크)"]
    C --> D{"스토리지 엔진"}
    D -->|"PostgreSQL (8KB)"| E["TID로 힙 페이지 직접 조회"]
    D -->|"InnoDB (16KB)"| F["PK로 클러스터드 인덱스 재탐색"]
```

리프에 저장하는 포인터 구조는 두 엔진이 다릅니다. 이 차이가 인덱스 크기, 커버링 동작, PK 타입 선택을 결정합니다.

| 구분 | PostgreSQL 17·18 | MySQL 8.4 LTS (InnoDB) |
| :--- | :--- | :--- |
| 테이블 저장 구조 | 순서 없는 힙(Heap) | PK 기준 클러스터드 인덱스 |
| 기본 페이지 크기 | 8KB | 16KB |
| 세컨더리 리프 값 | `(인덱스 키, TID)` | `(인덱스 키, PK 값)` |
| 테이블 행 조회 | TID로 힙 페이지 1회 접근 | PK로 클러스터드 인덱스 2차 탐색 |
| 중복 키 압축 | B-Tree Deduplication (PG 13+) | 기본 prefix 압축 없음 |
| 큰 PK의 영향 | 세컨더리 인덱스에 PK 미복사 | 모든 세컨더리 리프에 PK 복사 |

PostgreSQL은 모든 인덱스 리프에 `(키, TID)`를 저장합니다. 6바이트 TID로 힙 페이지에 곧장 접근하고, PG 13+의 **B-Tree Deduplication**이 중복 키 TID를 posting list로 묶어 인덱스 크기를 줄입니다.

반면 MySQL 8.4 LTS InnoDB는 테이블 자체가 PK 순 클러스터드 인덱스이며 세컨더리 리프에 `(키, PK 값)`을 담습니다. 페이지 분할 시 세컨더리 갱신을 피하는 대신, 인덱스에 없는 컬럼을 읽을 때 PK로 클러스터드 인덱스를 다시 타는 **2차 탐색**이 발생하고, 8바이트 `BIGINT` 대신 36바이트 문자열 UUID(또는 무작위 `BINARY(16)` UUID v4)를 PK로 쓰면 모든 세컨더리 리프에 PK가 복사되어 페이지당 엔트리 수가 줄고 단편화가 심해집니다.

## 등호·범위·정렬 조건에 따른 컬럼 순서 기준

복합 인덱스 `(a, b, c)`는 `a`, 같은 `a` 안의 `b`, 같은 `(a, b)` 안의 `c` 순으로 정렬됩니다. 일반 B-Tree 범위 스캔은 **Leftmost Prefix** 제약을 따르므로, 선두 등호(`=`)로 구간을 좁히다가 **처음 만나는 범위 조건(`>=`, `BETWEEN`)**에서 연속 구간이 결정되고 그 뒤 컬럼은 필터링됩니다. 실무에서는 **ESR(Equality → Sort → Range)** 순으로 배치합니다.

| 쿼리 조건 | `(a, b, c)` 활용 | 동작 |
| :--- | :--- | :--- |
| `a = ? AND b = ? AND c = ?` | 세 컬럼 모두 경계 | 가장 좁은 구간 |
| `a = ? AND b >= ? AND c = ?` | `a`, `b` 경계, `c` 필터 | `c`가 구간에 흩어짐 |
| `a = ? AND b >= ? ORDER BY b DESC LIMIT 20` | `a` 고정, `b` 역방향 | 정렬 생략, 20건 중단 |
| `a = ? ORDER BY c` (`b` 없음) | `a` 조회 후 `Sort` | `c` 미정렬 |
| `a IN (?, ?, ?) AND b >= ?` | PG 17 SAOP / MySQL range | `IN` 값별 구간 탐색 |
| `b = ? AND c = ?` (`a` 누락) | 일반 범위 스캔 불가 | 저카디널리티면 Skip Scan |

이 구조에서 네 가지 실무 원칙이 나옵니다.

### 1. 등호(`=`)를 범위(`>=`, `BETWEEN`)보다 앞에 둡니다

`WHERE user_id = 42 AND created_at >= '2026-05-01'`에서 `(user_id, created_at)`은 `user_id = 42` 구간으로 바로 점프해 날짜 경계까지만 읽습니다. `(created_at, user_id)`는 해당 기간의 모든 사용자 엔트리를 훑어야 합니다.

### 2. 등호 컬럼끼리는 단독 조회 패턴을 우선합니다

`WHERE tenant_id = ? AND status = ?`처럼 둘 다 항상 등호라면 `(tenant_id, status)`와 `(status, tenant_id)`가 읽는 리프 수는 비슷합니다. `WHERE tenant_id = ?` 단독 조회가 많다면 `tenant_id`를 선두에 두어 단일 인덱스를 대체합니다.

### 3. `IN` / `ANY`와 PostgreSQL 17 SAOP 최적화

선두 컬럼의 `IN (42, 43, 44)`는 PostgreSQL 내부에서 `ScalarArrayOpExpr`(SAOP)로 처리됩니다. **PostgreSQL 17**부터는 배열 키를 정렬·중복 제거한 뒤 다음 값이 현재 리프 안에 있으면 루트 재하강 없이 바로 이동합니다. 다만 `IN` 목록이 수백 개로 커지거나 여러 사용자의 결과를 `ORDER BY created_at DESC LIMIT 20`으로 합쳐 정렬해야 하면 `Bitmap Index Scan` + `Sort` 비용이 커집니다.

### 4. `ORDER BY ... LIMIT`과 혼합 정렬 방향

`WHERE user_id = 42 ORDER BY created_at DESC LIMIT 20`은 양방향 리프 링크 덕분에 `(user_id, created_at)`으로 `Index Scan Backward`를 타며 정렬을 생략합니다. 단 `ORDER BY priority ASC, created_at DESC`처럼 방향이 반대이면 인덱스 정의에 `(priority ASC, created_at DESC)`를 명시해야 합니다.

## PostgreSQL 18과 MySQL 8.4의 Skip Scan과 한계

선두 컬럼이 빠져도 복합 인덱스를 쓰는 예외가 **B-Tree Skip Scan**입니다. MySQL은 8.0부터 **Index Skip Scan**을 지원해 8.4 LTS에서도 Range Optimization으로 동작합니다. `(f1, f2)`에서 `WHERE f2 > 40`만 주어져도 `f1` 고유값마다 내부 범위 탐색을 반복하지만, MySQL 8.4 공식 문서 기준으로 단일 테이블·`GROUP BY`/`DISTINCT` 없음·**커버링 인덱스** 조건을 모두 만족해야 합니다.

**PostgreSQL 18**도 PG 17 SAOP 인프라를 확장해 B-Tree Skip Scan을 도입했습니다. `(status, created_at)`에서 `status`를 생략해도 고유값(`'CANCELLED'`, `'PAID'`, `'PENDING'`)을 건너뛰며 탐색합니다. 이때 `EXPLAIN`에 `Skip Scan` 노드가 따로 생기지 않고, 기존 `Index Scan`·`Index Only Scan`·`Bitmap Index Scan` 아래 **PG 18의 `Index Searches`가 1보다 큰 값**으로 출력됩니다.

그렇다고 컬럼 순서를 가볍게 봐서는 안 됩니다. Skip Scan이 깨지는 조건은 분명합니다.

- **높은 선두 카디널리티**: `status`(3개)는 3~4회 탐색으로 끝나지만, 고유값 10만 개인 `user_id`를 생략하면 `Seq Scan`으로 돌아섭니다.
- **전역 정렬(`ORDER BY ... LIMIT`)**: 선두 값별 조각을 모으므로 `created_at DESC LIMIT 20` 정렬을 생략하지 못합니다.
- **MySQL 8.4 비커버링 조회**: `SELECT *`처럼 미포함 컬럼을 읽는 순간 Skip Scan이 비활성화됩니다.

Skip Scan은 저카디널리티 선두 컬럼에서 보조 단일 인덱스를 줄이는 용도로만 기대하는 편이 안전합니다.

## 커버링 인덱스와 Visibility Map·HOT 업데이트

컬럼 순서를 맞춰도 `SELECT` 절에 미포함 컬럼이 있으면 테이블을 다시 읽어야 합니다. **커버링 인덱스**는 이를 줄이며, PostgreSQL 11+의 `INCLUDE` 절은 탐색·정렬용 **키 컬럼**과 리프 전용 **페이로드 컬럼**을 분리합니다.

```sql
-- 탐색/정렬 키: (user_id, created_at), 리프 페이로드: id
CREATE INDEX idx_orders_user_created_inc
  ON orders (user_id, created_at) INCLUDE (id);
```

`INCLUDE (id)`는 루트·브랜치에 들어가지 않아 fan-out과 트리 높이를 유지하고, 유니크 인덱스의 유일성 범위를 넓히지 않고 페이로드만 붙일 수 있습니다.

하지만 PostgreSQL의 MVCC 가시성 정보(`xmin`, `xmax`)는 **힙 튜플 헤더**에만 있습니다. `Index Only Scan`이 힙 접근을 건너뛰려면 **Visibility Map(VM)**에서 해당 페이지가 `all-visible` 상태여야 합니다. 최근 `INSERT`·`UPDATE`·`DELETE`로 비트가 꺼진 페이지는 힙을 다시 읽어 `Heap Fetches`가 늘어나며, `VACUUM`이 돌기 전까지 회복되지 않습니다.

또 하나의 비용은 **HOT(Heap-Only Tuple) 업데이트** 방해입니다. `UPDATE` 시 인덱싱된 컬럼이 바뀌지 않고 같은 페이지에 여유가 있으면 인덱스를 수정하지 않고 새 튜플만 연결하지만, 자주 바뀌는 `status`나 `amount`를 `INCLUDE`에 넣으면 HOT가 깨져 **모든 인덱스에 새 엔트리를 삽입**하는 쓰기 증폭이 발생합니다.

> 언제 커버링 인덱스를 쓰지 말아야 할까요? 갱신이 잦은 컬럼을 넣거나 조회 컬럼이 많아 인덱스가 테이블만큼 커진다면 역효과가 납니다. `LIMIT 20`처럼 소수 행만 읽는다면 일반 `(user_id, created_at)`이 쓰기·메모리 면에서 유리할 때가 많습니다.
{: .prompt-warning }

MySQL 8.4 LTS InnoDB는 모든 세컨더리 리프에 PK가 자동 포함되어 `SELECT id, user_id, created_at`이 `(user_id, created_at)`만으로 `Extra: Using index` 커버링이 됩니다.

## PostgreSQL 실행 환경에서 확인한 인덱스 순서별 버퍼 비교

로컬 `PostgreSQL 19.0 (PGlite 0.6.3)`에 200,000행 `orders` 테이블을 만들고 인덱스만 바꿔 `EXPLAIN (ANALYZE, BUFFERS)`를 비교했습니다. 각 인덱스 생성 후 `VACUUM ANALYZE orders`로 통계와 Visibility Map을 정리했습니다.

```sql
-- 200,000행 고정 데이터 생성 (PostgreSQL 19.0 / PGlite 0.6.3)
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

먼저 `SELECT id, user_id, created_at, amount ... ORDER BY created_at DESC LIMIT 20` 쿼리로 `(created_at, user_id)`와 `(user_id, created_at)`을 비교했습니다(`amount` 포함으로 커버링 배제).

```text
# 1) 범위 선두: (created_at, user_id)
Limit  (cost=0.42..546.99 rows=20 width=20) (actual time=0.025..0.366 rows=20.00 loops=1)
  Buffers: shared hit=96
  ->  Index Scan Backward using idx_orders_created_user on orders  (cost=0.42..2323.34 rows=85 width=20) (actual time=0.023..0.355 rows=20.00 loops=1)
        Index Cond: ((created_at >= '2026-05-01 00:00:00+00'::timestamp with time zone) AND (user_id = 42))
        Index Searches: 1
        Buffers: shared hit=96
Execution Time: 0.405 ms

# 2) 등호 선두: (user_id, created_at)
Limit  (cost=0.42..79.88 rows=20 width=20) (actual time=0.007..0.025 rows=20.00 loops=1)
  Buffers: shared hit=23
  ->  Index Scan Backward using idx_orders_user_created on orders  (cost=0.42..338.12 rows=85 width=20) (actual time=0.006..0.016 rows=20.00 loops=1)
        Index Cond: ((user_id = 42) AND (created_at >= '2026-05-01 00:00:00+00'::timestamp with time zone))
        Index Searches: 1
        Buffers: shared hit=23
Execution Time: 0.037 ms
```

두 계획은 동일한 20행(`id: 199893`~`180893`)을 반환했지만 공유 버퍼는 **96페이지 → 23페이지(4.2배 감소)**, 실행 시간은 0.405ms → 0.037ms로 줄었습니다. 인메모리 WASM 환경이므로 밀리초보다 **버퍼 페이지 수(96 vs 23)**가 핵심 근거입니다.

다음으로 `SELECT id, user_id, created_at`에 `(user_id, created_at) INCLUDE (id)`를 적용해 `VACUUM` 전후 `Heap Fetches`를 비교했습니다.

```text
# 3-1) INCLUDE (id) — VACUUM ANALYZE 직후
Index Only Scan Backward using idx_orders_user_created_inc on orders  (cost=0.42..6.10 rows=84 width=16) (actual time=0.059..0.063 rows=20.00 loops=1)
  Heap Fetches: 0
  Index Searches: 1
  Buffers: shared hit=1 read=3

# 3-2) 대상 행 UPDATE (amount = amount + 100) 직후 — VACUUM 전
Index Only Scan Backward using idx_orders_user_created_inc on orders  (cost=0.42..10.10 rows=84 width=16) (actual time=0.016..0.072 rows=20.00 loops=1)
  Heap Fetches: 39
  Index Searches: 1
  Buffers: shared hit=44

# 3-3) VACUUM orders 재실행 후
Index Only Scan Backward using idx_orders_user_created_inc on orders  (cost=0.42..6.10 rows=84 width=16) (actual time=0.009..0.115 rows=20.00 loops=1)
  Heap Fetches: 0
  Index Searches: 1
  Buffers: shared hit=4
```

![PostgreSQL PGlite 환경에서 복합 인덱스 컬럼 순서와 커버링 인덱스에 따른 공유 버퍼 수와 Heap Fetches 비교](/assets/images/2026-12-16/btree-index-buffer-compare.png)
_그림 1. PostgreSQL 19.0(PGlite 0.6.3) 20만 행 `orders`에서 `(created_at, user_id)`(96p), `(user_id, created_at)`(23p), `INCLUDE (id)`(4p, `UPDATE` 직후 44p) 비교._

`VACUUM` 직후 `Heap Fetches: 0`, 접근 버퍼 **4페이지**였지만 `UPDATE` 직후 비트가 꺼지며 `Heap Fetches: 39`, `shared hit=44`로 뛰었고 재 `VACUUM` 후 4페이지로 복귀했습니다.

```mermaid
xychart-beta
    title "인덱스 구성별 접근 버퍼 페이지 수 (orders 20만 행, LIMIT 20)"
    x-axis ["(created_at, user_id)", "(user_id, created_at)", "INCLUDE(id) + VACUUM", "INCLUDE(id) UPDATE 직후"]
    y-axis "Shared Buffers (pages)" 0 --> 110
    bar [96, 23, 4, 44]
```

같은 환경에서 PG 17 SAOP(`IN`)와 PG 18 Skip Scan도 확인했습니다.

```text
# 4) SAOP (PG 17+): WHERE user_id IN (42, 43, 44) AND created_at >= '2026-05-01 00:00:00+00'
->  Bitmap Index Scan on idx_orders_user_created  (cost=0.00..15.81 rows=255 width=0) (actual time=0.125..0.125 rows=255.00 loops=1)
      Index Cond: ((user_id = ANY ('{42,43,44}'::integer[])) AND (created_at >= '2026-05-01 00:00:00+00'::timestamp with time zone))
      Index Searches: 1
      Buffers: shared hit=3 read=2

# 5) B-Tree Skip Scan (PG 18+): Index (status, created_at), 선두 status 생략
Bitmap Heap Scan on orders  (cost=20.13..787.85 rows=315 width=19) (actual time=0.075..0.143 rows=321.00 loops=1)
  Heap Blocks: exact=4
  Buffers: shared hit=9 read=12
  ->  Bitmap Index Scan on idx_orders_status_created  (cost=0.00..20.05 rows=315 width=0) (actual time=0.066..0.066 rows=321.00 loops=1)
        Index Cond: (created_at >= '2026-07-28 00:00:00+00'::timestamp with time zone)
        Index Searches: 4
        Buffers: shared hit=5 read=12
```

4번은 `user_id = ANY ('{42,43,44}')`로 `Index Searches: 1`, 인덱스 버퍼 5페이지(`hit=3 read=2`)만으로 255행을 찾았고, 5번은 `status` 생략에도 **`Bitmap Index Scan` 아래 `Index Searches: 4`**로 Skip Scan이 동작했습니다. `cost`, `rows`, `Buffers`, `Index Searches`의 상세 해석은 [PostgreSQL EXPLAIN ANALYZE로 실행 계획 읽는 방법](/posts/postgresql-explain-analyze-execution-plan/)에서 다룹니다.

로컬에 MySQL 8.4 LTS 서버가 없어 직접 실행 로그는 생략했지만, MySQL 8.4 공식 문서 기준으로 `id`가 PK인 InnoDB `orders` 테이블의 `(user_id, created_at)`은 리프에 `id`를 자동 포함해 `SELECT id, created_at`을 커버링 스캔으로 처리합니다.

## 운영 함정과 인덱스 설계 체크리스트

컬럼 순서를 맞춰도 운영에서 인덱스가 무력화되는 흔한 함정들이 있습니다.

> **주의: 인덱스 컬럼 가공과 암묵적 형변환**
> `WHERE date(created_at) = '2026-05-01'`처럼 컬럼을 함수로 감싸거나 `varchar` 컬럼을 숫자와 비교하면 B-Tree 범위 스캔이 깨집니다. 날짜는 `created_at >= '2026-05-01' AND created_at < '2026-05-02'` 반열린 구간으로 풀고, 함수가 불가피하면 표현식 인덱스를 검토합니다.
{: .prompt-warning }

**중복 인덱스 정리**도 신중해야 합니다. 기존 `(user_id)`를 지우기 전 `UNIQUE`·외래키 참조를 확인하고, 명확한 접두어 중복은 `pg_stat_user_indexes.idx_scan`을 관찰한 뒤 `DROP INDEX CONCURRENTLY`로 정리합니다. 99%가 `'DONE'`이고 1%가 `'FAILED'`처럼 편향이 심하면 PostgreSQL **부분 인덱스**(`WHERE status = 'FAILED'`)가 크기와 쓰기 비용을 줄입니다.

새 복합 인덱스를 PR에 올리기 전 아래 다섯 가지를 점검합니다.

- [ ] **등호 → 정렬 → 범위**: 등호(`=`) 컬럼이 범위보다 앞이며, 혼합 `ASC`/`DESC` 방향이 인덱스와 일치하는가?
- [ ] **단독 조회와 Skip Scan**: 선두 컬럼 없는 쿼리를 점검했고, Skip Scan 의존 시 선두가 저카디널리티인가?
- [ ] **커버링과 HOT 균형**: `INCLUDE` 컬럼의 갱신이 드물고 `autovacuum`이 `Heap Fetches`를 낮게 유지하는가?
- [ ] **엔진별 PK·접두어**: InnoDB PK가 세컨더리 인덱스를 키우지 않으며, PostgreSQL 접두어 중복이 없는가?
- [ ] **버퍼 실측**: `EXPLAIN (ANALYZE, BUFFERS)`에서 `shared hit/read`와 `Heap Fetches`가 줄었는가?

### 참고 자료

{% linkpreview "https://www.postgresql.org/docs/18/indexes-multicolumn.html" %}

{% linkpreview "https://www.postgresql.org/docs/18/indexes-index-only-scans.html" %}

{% linkpreview "https://dev.mysql.com/doc/refman/8.4/en/multiple-column-indexes.html" %}
