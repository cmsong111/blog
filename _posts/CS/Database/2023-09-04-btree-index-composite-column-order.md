---
title: "B-Tree 복합 인덱스의 컬럼 순서 정하기"
description: "B-Tree 인덱스의 페이지 구조와 탐색 방식, 복합 인덱스의 leftmost prefix 규칙, 선택도와 범위 조건에 따른 컬럼 순서 결정, 커버링 인덱스 활용법을 PostgreSQL 15와 MySQL 8.0 기준으로 정리합니다."
date: 2023-09-04 10:00:00 +0900
tags: [database, postgresql, performance]
alt_url: /en/posts/btree-index-composite-column-order/
mermaid: true
---

> 복합 인덱스는 "자주 쓰는 컬럼을 앞에" 두는 것만으로는 제대로 동작하지 않습니다. 이 글에서는 B-Tree의 정렬 구조에서 출발해 leftmost prefix 규칙, 등호와 범위 조건의 배치, 커버링 인덱스까지 컬럼 순서를 정하는 기준을 정리합니다.

> PostgreSQL 15와 MySQL 8.0 InnoDB의 동작을 설명합니다. 아래 인덱스 비교는 Docker의 PostgreSQL 17.11에 생성한 100만 행에서 실행했습니다.
{: .prompt-info }

## 배경

사용자별 최근 주문을 찾는 쿼리는 날짜 범위와 사용자 ID를 모두 인덱스 조건에 표시할 수 있습니다. 날짜가 선두라면 해당 기간의 다른 사용자 주문까지 훑습니다. 두 조건이 실행 계획에 보일 때에도 어떤 조건이 탐색 범위를 좁히는지 확인해야 합니다.

이 경험 이후로 인덱스를 "검색 속도를 높여 주는 마법"이 아니라 **정렬된 자료구조**로 이해하고, 쿼리 조건이 그 정렬 순서를 얼마나 활용하는지 따져 보는 습관을 들이게 되었습니다.

## 동작 원리

B-Tree 인덱스는 루트, 브랜치, 리프 페이지로 이루어진 균형 트리입니다. 리프 페이지에는 **인덱스 키가 정렬된 상태**로 저장되고, 리프끼리는 양방향 링크로 연결되어 범위 스캔 시 옆 페이지로 바로 이동합니다. 트리 높이가 보통 3~4 단계라서 수백만 건 테이블에서도 키 하나를 찾는 데 몇 번의 페이지 접근이면 충분합니다.

```mermaid
flowchart TD
    A["루트 페이지"] --> B["브랜치 페이지"]
    B --> C["리프 페이지 (정렬된 키)"]
    C --> D{"엔진 구분"}
    D -->|"PostgreSQL"| E["TID로 힙 튜플 조회"]
    D -->|"InnoDB"| F["PK로 클러스터드 인덱스 재탐색"]
```

한 단계 더 들어가 보면 두 엔진의 리프 구조가 다릅니다.

- **PostgreSQL**: 테이블은 순서 없는 힙(Heap)이고, 인덱스 리프는 `(키, TID)`를 가집니다. TID는 `(블록 번호, 오프셋)`이라 인덱스에서 바로 힙 위치로 점프합니다. 페이지 크기는 8KB이며, PostgreSQL 13부터는 중복 키를 묶는 deduplication으로 인덱스 크기가 줄었습니다.
- **InnoDB**: 테이블 자체가 PK 기준 클러스터드 인덱스입니다. 세컨더리 인덱스 리프에는 `(키, PK 값)`이 들어 있어서, 다른 컬럼이 필요하면 PK로 클러스터드 인덱스를 한 번 더 탐색합니다. 페이지 크기는 기본 16KB입니다.

복합 인덱스 `(a, b, c)`는 `a`, 같은 `a` 안의 `b`, 같은 `(a, b)` 안의 `c` 순으로 정렬합니다. PostgreSQL 15의 일반 B-Tree 범위 스캔에서는 선두 컬럼의 등호 조건과 처음 만나는 범위 조건이 탐색 구간을 결정합니다. 뒤쪽 컬럼 조건도 인덱스에서 검사할 수 있습니다. [PostgreSQL 복합 인덱스](https://www.postgresql.org/docs/15/indexes-multicolumn.html)

## 비교와 선택 기준

컬럼 순서를 정할 때 제가 확인하는 기준은 다음과 같습니다.

| 조건 형태 | `(a, b, c)` 인덱스 활용 | 설명 |
| :--- | :--- | :--- |
| `a = ? AND b = ? AND c = ?` | 세 컬럼 모두 탐색 조건 | 가장 이상적 |
| `a = ? AND b > ? AND c = ?` | `a`, `b`만 탐색 조건, `c`는 필터 | `c`는 각 `(a, b)` 안에서 정렬됨 |
| `b = ? AND c = ?` | 선두 컬럼 누락 | PostgreSQL 15는 테이블 스캔을 선택할 수 있고, MySQL은 쿼리 조건에 따라 skip scan을 고려 |
| `a = ? ORDER BY b` | 정렬 생략 가능 | 인덱스 순서가 곧 정렬 순서 |
| `a IN (?, ?) AND b = ?` | 여러 범위로 탐색 | IN 목록이 짧을 때 유리 |

여기서 나오는 설계 원칙은 세 가지입니다.

1. **등호 조건 컬럼을 앞에, 범위 조건 컬럼을 뒤에** 둡니다. `a = ? AND b BETWEEN ...` 쿼리라면 `(a, b)`가 맞고 `(b, a)`는 `b` 범위 안에서 `a`를 하나하나 걸러야 합니다.
2. **등호 조건끼리는 다른 쿼리도 봅니다.** 두 컬럼에 늘 등호 조건이 함께 들어오면 어느 순서든 같은 키 조합을 찾습니다. 단독으로 조회하는 컬럼과 필요한 정렬 순서를 함께 확인합니다.
3. **ORDER BY와 LIMIT**이 있는 쿼리는 정렬 순서에 맞는 인덱스를 고려합니다. 플래너가 순서대로 읽는 계획을 선택하고 조건에 맞는 행을 충분히 얻으면 한도에서 멈출 수 있습니다.

커버링 인덱스는 쿼리에 필요한 컬럼이 모두 인덱스에 있어서 테이블 접근을 줄일 수 있는 방식입니다. PostgreSQL은 페이지 가시성을 확인하기 위해 힙에 접근할 수 있습니다. PostgreSQL에서는 `Index Only Scan`, MySQL에서는 `Extra: Using index`로 표시됩니다. PostgreSQL 11부터는 `INCLUDE` 절로 탐색에 쓰지 않는 컬럼을 리프에만 실어 둘 수 있습니다.

쓰기 비율이 높은 테이블에는 인덱스가 늘수록 유지 비용과 저장 공간이 커집니다. `(a, b)`가 있어도 `(a)`를 지우기 전에 제약, 조건, 실행 계획을 비교합니다. 값 종류가 적은 컬럼도 한 값이 드물고 그 값만 자주 찾는다면 인덱스가 유용할 수 있습니다.

## 진단과 적용

빈 PostgreSQL 실습 DB에서 아래 스크립트를 실행합니다. 데이터와 날짜를 고정하고 인덱스의 컬럼 순서만 바꿨습니다. 두 인덱스에 `id`를 포함하지 않아 커버링 여부를 비교에 섞지 않았습니다.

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

| 인덱스 컬럼 순서 | Limit 아래 실행 계획 | Shared hit | Shared read |
| --- | --- | ---: | ---: |
| `(created_at, user_id)` | 역방향 인덱스 스캔 | 18 | 323 |
| `(user_id, created_at)` | 비트맵 힙 스캔 및 정렬 | 12 | 3 |

두 계획은 모두 9행을 반환했습니다. 사용자 ID가 선두인 계획에는 정렬이 있었지만 접근한 버퍼는 줄었습니다. 수치는 이 실행의 `Limit` 노드에서 읽었습니다. `hit`는 PostgreSQL 공유 버퍼에서 찾은 블록 수이고, `read`는 공유 버퍼로 가져온 블록 수입니다. `read`에도 운영체제 캐시를 통해 읽은 블록이 포함될 수 있습니다. 계획과 수치는 데이터, 통계, 캐시 상태에 따라 달라집니다. [실행 계획 읽기](/posts/postgresql-explain-analyze-execution-plan/) · [PostgreSQL EXPLAIN](https://www.postgresql.org/docs/17/sql-explain.html)

MySQL 8.0에서는 `id`가 PK인 InnoDB `orders` 테이블을 따로 준비한 뒤 쿼리를 `EXPLAIN FORMAT=TREE` 또는 `EXPLAIN ANALYZE`(8.0.18+)로 확인합니다.

```sql
-- MySQL 8.0
CREATE INDEX idx_orders_user_created ON orders (user_id, created_at);
EXPLAIN FORMAT=TREE
SELECT id, created_at FROM orders
WHERE user_id = 42 AND created_at >= NOW() - INTERVAL 30 DAY
ORDER BY created_at DESC LIMIT 20;
```

InnoDB 세컨더리 인덱스에는 PK가 자동으로 포함되므로 `id`를 따로 넣지 않아도 커버링이 됩니다.

## 운영 함정 및 정리

> 주의: 인덱스 컬럼을 함수나 형변환으로 감싸면(`WHERE date(created_at) = ...`, 문자열 컬럼에 숫자 비교 등) 해당 컬럼의 일반적인 범위 스캔을 사용하기 어려울 수 있습니다. 날짜 조건은 원래 컬럼에 범위로 적용해 비교합니다. 또 PostgreSQL의 `Index Only Scan`은 visibility map에 all-visible로 표시된 페이지에서만 힙 접근을 생략하므로, 갱신이 잦은 테이블은 `Heap Fetches` 수치가 커져 기대한 효과가 나지 않을 수 있습니다.
{: .prompt-warning }

복합 인덱스 설계는 결국 "이 쿼리가 B-Tree의 정렬 순서를 어디까지 따라갈 수 있는가"를 묻는 일이었습니다. 인덱스를 추가하기 전에 아래 항목을 점검합니다.

- [ ] 등호 조건 컬럼이 범위 조건 컬럼보다 앞에 있는가?
- [ ] 선두 컬럼 없이 실행되는 쿼리가 따로 존재하지 않는가?
- [ ] `ORDER BY ... LIMIT` 쿼리의 정렬 컬럼이 인덱스 순서와 일치하는가?
- [ ] 기존 인덱스의 prefix와 겹치는 중복 인덱스는 없는가?
- [ ] `EXPLAIN (ANALYZE, BUFFERS)`로 읽은 버퍼 수가 실제로 줄었는가?
