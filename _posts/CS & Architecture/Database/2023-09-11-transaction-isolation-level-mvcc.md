---
title: "PostgreSQL과 InnoDB의 트랜잭션 격리 수준과 MVCC 동작 비교"
description: "PostgreSQL 17·18의 힙 기반 MVCC와 MySQL 8.4 LTS InnoDB의 Undo Log·Read View 구조를 비교하고, 같은 REPEATABLE READ에서 쓰기 충돌과 Write Skew가 달라지는 이유를 정리합니다."
date: 2023-09-11 10:00:00 +0900
tags: [database, postgresql, transaction, concurrency]
alt_url: /en/posts/transaction-isolation-level-mvcc/
mermaid: true
---

> 같은 `REPEATABLE READ` 격리 수준을 써도 PostgreSQL은 동시 갱신에서 트랜잭션을 실패시키고, InnoDB는 최신 커밋 값을 기준으로 쓰기를 이어 갑니다. 이 글에서는 두 엔진의 MVCC 저장 구조와 스냅샷 규칙을 비교해 쓰기 충돌, Write Skew, 장기 트랜잭션 블로트를 다루는 기준을 정리합니다.

> 기준 버전은 **PostgreSQL 17/18**과 **MySQL 8.4 LTS(InnoDB)**입니다. 튜플 헤더(`ctid`, `xmin`, `xmax`)와 `pg_current_snapshot()` 변화는 `PostgreSQL 19.0 (PGlite 0.6.3)`에서 직접 실행해 확인했고, 두 세션 동시 갱신(`40001`), SSI Write Skew, InnoDB Read View·Purge 동작은 공식 문서 명세를 기준으로 설명합니다.
{: .prompt-info }

## 같은 REPEATABLE READ에서 다른 결과가 나오는 이유

격리 수준을 ANSI SQL 표로만 익히면 같은 이름의 격리 수준은 어느 RDBMS에서나 똑같이 동작할 것이라 기대하기 쉽습니다. 하지만 MySQL InnoDB 서비스를 PostgreSQL로 이전하거나 두 엔진을 함께 운영해 보면 곧 다른 결과를 마주합니다. 같은 잔액 차감 코드를 `REPEATABLE READ`로 실행했는데 PostgreSQL에서는 `could not serialize access due to concurrent update` 에러가 떨어지고, InnoDB에서는 에러 없이 커밋되거나 먼저 커밋된 변경이 덮어씌워지는 일이 생깁니다.

이 차이는 ANSI SQL-92 표준이 **구현 방식이 아니라 금지할 이상 현상**만 정의했기 때문입니다. PostgreSQL과 InnoDB는 모두 읽기가 쓰기를 막지 않도록 **MVCC(Multi-Version Concurrency Control)**를 채택했지만, 과거 버전을 저장하는 위치와 스냅샷 생성 시점, 쓰기 충돌 처리 정책을 다르게 설계했습니다.

따라서 실무에서 동시성 버그와 운영 장애를 피하려면 격리 수준 이름보다 내 엔진의 내부 동작을 기준으로 판단해야 합니다. 일반 `SELECT`와 `UPDATE`가 같은 버전을 보는지, 쓰기 충돌을 에러로 막는지 아니면 최신 값에 덮어쓰는지, 그리고 오래 열린 트랜잭션이 디스크 공간과 조회 지연 시간을 어떻게 악화시키는지까지 함께 짚어 보겠습니다.

## PostgreSQL 힙 기반 MVCC와 스냅샷 가시성 규칙

PostgreSQL은 `UPDATE` 시 기존 행을 덮어쓰지 않고 **힙(Heap) 페이지에 새 튜플을 추가(Append-only)**합니다. 삭제 역시 즉시 지우지 않고 삭제 표시만 남겨, 읽기와 쓰기가 행 잠금 없이 동시에 진행되도록 합니다.

각 힙 튜플 헤더에는 가시성 판정에 쓰이는 핵심 필드가 들어 있습니다.

- **`xmin`**: 튜플을 생성한 트랜잭션 ID(`xid`)입니다.
- **`xmax`**: 튜플을 삭제하거나 새 버전으로 교체한 트랜잭션 ID입니다. 수정되지 않은 최신 튜플은 `0`입니다.
- **`ctid`**: `(페이지 번호, 오프셋)` 형태의 물리적 위치입니다. `UPDATE`가 일어나면 새 위치에 기록되어 값이 바뀝니다.
- **`t_infomask` 힌트 비트**: `xmin`·`xmax` 트랜잭션의 커밋·롤백 결과를 튜플 헤더에 캐시하는 플래그입니다.

쿼리가 행을 읽을 때는 먼저 `xmin:xmax:xip_list` 형식의 **스냅샷**을 잡습니다. 여기서 `xmin`은 아직 끝나지 않은 가장 오래된 트랜잭션 ID, `xmax`는 다음에 할당될 트랜잭션 ID, `xip_list`는 그 사이에서 진행 중인 트랜잭션 목록입니다. 튜플의 `xmin`이 스냅샷 기준으로 커밋되었고 `xmax`가 비어 있거나 아직 커밋되지 않았다면 그 버전을 읽습니다. 첫 조회에서는 트랜잭션 상태 로그(CLOG, `pg_xact`)를 확인해 힌트 비트에 기록하므로, 단순 `SELECT`만으로도 힙 페이지가 더티(dirty) 상태가 될 수 있습니다.

```mermaid
flowchart TD
    A["트랜잭션 행 조회"] --> B{"스토리지 엔진"}
    B -->|"PostgreSQL"| C["힙 튜플 xmin, xmax와 스냅샷 비교"]
    B -->|"InnoDB"| D["클러스터드 인덱스 DB_TRX_ID와 Read View 비교"]
    D --> E["비가시 시 DB_ROLL_PTR로 Undo 역추적"]
    C --> F["가시 버전 반환"]
    E --> F
```

힙에 남은 이전 버전(Dead Tuple)은 어떤 스냅샷도 참조하지 않을 때 **`VACUUM`과 `autovacuum`**이 회수합니다. 장시간 열린 트랜잭션이 오래된 `backend_xmin`을 붙잡고 있으면 Dead Tuple이 정리되지 않아 **테이블 블로트(Bloat)**가 커지고, 32비트 트랜잭션 ID의 동결(Freeze)이 밀리면 **Transaction ID Wraparound** 위험까지 이어집니다. PostgreSQL 17에서는 `VACUUM`의 Dead Tuple 추적 자료구조가 동적 `TidStore`로 바뀌어 대용량 정리의 메모리 효율이 개선되었지만, 오래된 스냅샷이 회수를 막는 구조 자체는 동일합니다.

## InnoDB Undo Log 기반 MVCC와 Read View 구조

MySQL 8.4 LTS의 InnoDB는 `UPDATE` 시 **클러스터드 인덱스 레코드를 제자리에서 갱신(In-place Update)**하고, 변경 전 데이터를 **Undo Log**에 남깁니다. 최신 버전은 인덱스에 하나만 두고 과거 버전은 Undo 체인으로 연결하는 방식입니다.

클러스터드 인덱스 레코드에는 숨겨진 시스템 컬럼이 붙습니다. **`DB_TRX_ID`(6바이트)**는 마지막 수정 트랜잭션 ID, **`DB_ROLL_PTR`(7바이트)**은 직전 Undo 레코드 포인터, **`DB_ROW_ID`(6바이트)**는 명시적 PK가 없을 때 내부적으로 부여하는 행 ID입니다.

InnoDB가 일관된 비잠금 읽기(Consistent Nonlocking Read)를 할 때는 **Read View**를 만듭니다. Read View는 활성 트랜잭션 목록(`m_ids`), 그 최솟값(`m_up_limit_id`), 다음에 할당될 트랜잭션 ID(`m_low_limit_id`)로 가시성을 판정합니다.

1. `DB_TRX_ID`가 현재 트랜잭션 ID와 같거나 `m_up_limit_id`보다 작으면 읽을 수 있습니다.
2. `DB_TRX_ID >= m_low_limit_id`이면 Read View 이후 시작된 트랜잭션의 변경이므로 보이지 않습니다.
3. 두 경계 사이라면 `m_ids` 포함 여부를 확인해, 목록에 있으면 미커밋으로 건너뛰고 없으면 읽습니다.

현재 레코드가 보이지 않으면 `DB_ROLL_PTR`을 따라 Undo 체인을 역추적해 과거 버전을 재구성합니다. MySQL 8.4 Reference Manual에 따르면 `REPEATABLE READ`의 Read View는 `START TRANSACTION` 시점이 아니라 **첫 일관된 비잠금 읽기(`SELECT`) 시점**에 생성됩니다. 반면 `UPDATE`, `DELETE`, `SELECT ... FOR UPDATE`는 Read View 대신 클러스터드 인덱스의 **최신 커밋 버전(Current Read)**을 읽고 잠급니다.

불필요해진 Undo Log는 백그라운드 **Purge 스레드**가 정리합니다. `SHOW ENGINE INNODB STATUS`의 **`History list length`**는 아직 Purge되지 않은 Undo 트랜잭션 수를 보여 줍니다. 장기 `REPEATABLE READ` 트랜잭션이 초기 Read View를 붙잡으면 Purge가 멈춰 `History list length`가 급증하고, 모든 조회가 긴 Undo 체인을 거슬러 올라가느라 응답 시간이 크게 느려집니다.

## 격리 수준별 이상 현상과 두 엔진 비교

SQL 표준은 Dirty Read, Non-Repeatable Read, Phantom Read 세 가지로 격리 수준을 나누지만, 실무 MVCC 환경에서는 **Lost Update**(같은 행에 먼저 커밋된 변경을 덮어쓰는 현상)와 **Write Skew**(같은 스냅샷을 읽은 두 트랜잭션이 서로 다른 행을 수정해 업무 불변식을 깨는 현상)까지 함께 따져야 합니다.

| 비교 항목 | PostgreSQL 17 / 18 | MySQL 8.4 LTS (InnoDB) |
| :--- | :--- | :--- |
| 기본 격리 수준 | `READ COMMITTED` | `REPEATABLE READ` |
| 과거 버전 저장 위치 | 힙 페이지 (새 튜플 추가) | Undo Log (인덱스 제자리 갱신) |
| 과거 버전 회수 | `VACUUM` / `autovacuum` (PG 17 `TidStore`) | 백그라운드 Purge 스레드 |
| `READ UNCOMMITTED` | `READ COMMITTED`와 동일 (Dirty Read 불가) | Dirty Read 허용 |
| `REPEATABLE READ` 스냅샷 | 트랜잭션 제어문 외 첫 문장에서 고정 | 첫 일관된 비잠금 읽기에서 고정 |
| `REPEATABLE READ` 동시 갱신 | 스냅샷 이후 커밋 행 수정 시 `40001` 에러 | `UPDATE`가 최신 커밋 값(Current Read) 적용 |
| `REPEATABLE READ` 팬텀 | 스냅샷 격리로 일반 조회에서 방지 | 일반 읽기는 Read View, 잠금 범위 읽기는 갭·넥스트 키 락 |
| Write Skew 방지 | `SERIALIZABLE`(SSI)에서만 `40001`로 차단 | `SERIALIZABLE` 또는 명시적 잠금으로 차단 |

가장 큰 차이는 **`REPEATABLE READ`의 쓰기 충돌 정책**입니다. PostgreSQL은 내 스냅샷 이후 다른 트랜잭션이 커밋한 행을 수정하려 하면 First-Committer-Wins 규칙에 따라 즉시 `SQLSTATE 40001` 에러를 냅니다. 반면 InnoDB는 일반 `SELECT`는 과거 Read View를 보면서 `UPDATE`는 최신 커밋 버전에 적용되므로, 한 트랜잭션 안에서 읽은 값과 쓰는 기준 값이 어긋날 수 있습니다.

**언제 높은 격리 수준을 쓰지 말아야 하는가**도 중요합니다. PostgreSQL에서 `REPEATABLE READ`나 `SERIALIZABLE`을 쓰면 직렬화 실패(`40001`)가 정상 동작으로 발생하므로, 애플리케이션에 멱등한 재시도 루프가 없다면 그대로 500 에러가 됩니다. 또한 단순 조회 API나 대용량 집계에 긴 `REPEATABLE READ`를 열면 테이블 블로트와 `History list length` 폭증을 부릅니다. 재고·잔액처럼 경합이 몰리는 단일 행은 격리 수준을 올리기보다 `READ COMMITTED`에서 원자적 상대 갱신이나 행 잠금을 쓰는 편이 낫습니다.

## PostgreSQL에서 직접 확인하는 튜플 버전과 스냅샷 전진

PostgreSQL 힙 튜플이 실제로 새 위치에 기록되는지 확인하기 위해 `PostgreSQL 19.0 (PGlite 0.6.3)` 환경에서 `account` 테이블의 `UPDATE` 전후 시스템 컬럼과 스냅샷을 조회했습니다.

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

`PostgreSQL 19.0 (PGlite 0.6.3)`에서 관찰한 실제 출력입니다.

```text
Before UPDATE: { ctid: '(0,1)', xmin: '662', xmax: '0', balance: 1000 } snapshot: 663:663:
After UPDATE:  { ctid: '(0,2)', xmin: '663', xmax: '0', balance: 900 }  snapshot: 664:664:
```

`UPDATE` 한 번으로 `id = 1` 행의 물리 위치 `ctid`가 `(0,1)`에서 `(0,2)`로 이동했고 `xmin`도 `662`에서 `663`으로 증가했습니다. 이전 `(0,1)` 튜플은 힙에 남은 채 `pg_current_snapshot()` 경계가 `663:663:`에서 `664:664:`로 전진했습니다. 단일 연결 환경이므로 `xip_list`는 비어 있습니다.

PGlite는 단일 백엔드 연결에 뮤텍스를 거는 구조여서 두 트랜잭션을 동시에 인터리빙할 수 없습니다. 따라서 아래의 **두 세션 동시 갱신(`40001`)과 Write Skew 시나리오**는 로컬 멀티 세션 실행 로그가 아니라 **PostgreSQL 17/18 공식 문서(`transaction-iso.html`) 명세** 기반 해설입니다.

```sql
-- [공식 명세 기반 시나리오: PostgreSQL 17/18 REPEATABLE READ]
-- 초기 상태: account(id=1, balance=1000)

-- 세션 A
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT balance FROM account WHERE id = 1; -- 1000 (스냅샷 고정)

-- 세션 B
BEGIN ISOLATION LEVEL REPEATABLE READ;
UPDATE account SET balance = balance - 300 WHERE id = 1;
COMMIT; -- 잔액 700 커밋

-- 세션 A
SELECT balance FROM account WHERE id = 1; -- 스냅샷 기준 여전히 1000
UPDATE account SET balance = balance - 500 WHERE id = 1;
-- 공식 명세 동작: ERROR: could not serialize access due to concurrent update (SQLSTATE 40001)
ROLLBACK;
```

`READ COMMITTED`라면 PostgreSQL이 최신 버전을 다시 평가(EPQ)해 갱신을 이어 가지만, `REPEATABLE READ`에서는 스냅샷 일관성을 지키기 위해 세션 A를 `40001` 에러로 중단합니다.

반면 두 트랜잭션이 **서로 다른 행**을 수정하는 **Write Skew**는 `REPEATABLE READ`에서도 통과합니다. 당직 의사 2명 중 최소 1명은 남아야 하는 규칙에서 의사 A와 B가 동시에 당직을 해제하는 흐름을 보겠습니다.

```mermaid
sequenceDiagram
    participant T1 as "트랜잭션 T1 (의사 A)"
    participant DB as "PostgreSQL DB"
    participant T2 as "트랜잭션 T2 (의사 B)"

    T1->>DB: "SELECT count(*) (결과: 2)"
    T2->>DB: "SELECT count(*) (결과: 2)"
    T1->>DB: "UPDATE doctor='A' SET on_duty=false"
    T2->>DB: "UPDATE doctor='B' SET on_duty=false"
    T1->>DB: "COMMIT (성공)"
    T2->>DB: "COMMIT (RR 성공, SSI 40001 실패)"
```

서로 다른 행을 고쳤기 때문에 행 충돌이 없고 `REPEATABLE READ`에서는 둘 다 커밋되어 당직자가 0명이 됩니다. 이를 격리 수준만으로 막으려면 `SERIALIZABLE`을 써야 합니다. PostgreSQL의 `SERIALIZABLE`은 **SSI(Serializable Snapshot Isolation)**로 읽기-쓰기 의존성(`rw-antidependency`)을 SIRead 잠금으로 추적하다가 직렬화 순환이 감지되면 한쪽을 `40001`로 롤백합니다.

## InnoDB Current Read와 Lost Update·Write Skew 방지 전략

같은 잔액 차감을 **MySQL 8.4 LTS Reference Manual(`innodb-consistent-read.html`) 명세** 기준으로 보면 결과가 달라집니다.

```sql
-- [공식 명세 기반 시나리오: MySQL 8.4 LTS InnoDB REPEATABLE READ]
-- 초기 상태: account(id=1, balance=1000)

-- 세션 A
SET TRANSACTION ISOLATION LEVEL REPEATABLE READ;
START TRANSACTION;
SELECT balance FROM account WHERE id = 1; -- 1000 (첫 조회에서 Read View 생성)

-- 세션 B
SET TRANSACTION ISOLATION LEVEL REPEATABLE READ;
START TRANSACTION;
UPDATE account SET balance = balance - 300 WHERE id = 1;
COMMIT; -- 클러스터드 인덱스 700 갱신, 1000은 Undo Log 저장

-- 세션 A
SELECT balance FROM account WHERE id = 1; -- Undo 역추적으로 여전히 1000
-- 케이스 1 (상대 갱신): Current Read 700 - 500 -> 최종 200
UPDATE account SET balance = balance - 500 WHERE id = 1;
-- 케이스 2 (절대값 대입): 1000 - 500 = 500 덮어쓰기 -> B의 -300 유실(Lost Update)
-- UPDATE account SET balance = 500 WHERE id = 1;
COMMIT;
```

실무에서 가장 흔한 사고는 **케이스 2**입니다. JPA 엔티티로 `1000`을 읽어 메모리에서 `500`을 계산해 덮어쓰면 InnoDB는 최신 행(`700`) 위에 `500`을 기록하고 세션 B의 `-300`이 에러 없이 사라집니다. 게다가 `UPDATE` 직후 같은 트랜잭션에서 다시 `SELECT`하면 방금 자신이 바꾼 `DB_TRX_ID`가 보이므로 갑자기 `500`이 조회됩니다.

따라서 동시성 보호는 격리 수준에만 기대지 않고 연산 특성에 맞춰 아래 전략 중 하나를 고릅니다.

| 보호 전략 | 차단 대상 | 적합한 상황 | 트레이드오프 |
| :--- | :--- | :--- | :--- |
| **원자적 상대 갱신** (`balance = balance - 500 WHERE balance >= 500`) | 단일 행 Lost Update | 재고·포인트·카운터 증감 | 다중 행 불변식 표현 불가 |
| **비관적 행 잠금** (`SELECT ... FOR UPDATE`) | Lost Update · Write Skew | 경합이 높고 재시도 비용이 큰 결제·좌석 | 잠금 대기 증가, InnoDB 갭 락 데드락 주의 |
| **낙관적 락** (`WHERE id = ? AND version = ?`) | 단일 행 Lost Update | 충돌이 드문 주문·프로필 수정 | 영향 행 수 0건 감지 및 재시도 필요 |
| **PostgreSQL `SERIALIZABLE` (SSI)** | 다중 행 Write Skew 포함 전체 | 복합 업무 불변식 검증 | `40001` 재시도 필수, False Positive 비용 |

InnoDB `REPEATABLE READ`에서 `SELECT ... FOR UPDATE`를 쓰면 인덱스 구간에 갭 락·넥스트 키 락이 걸려 없는 키 조회에서도 데드락이 생길 수 있습니다. 잠금 구간과 데드락 해석은 [InnoDB 갭 락과 넥스트 키 락으로 데드락 진단하기](/posts/row-lock-gap-lock-deadlock-diagnosis/)에 정리했습니다.

PostgreSQL에서 `REPEATABLE READ`나 `SERIALIZABLE`을 쓸 때는 트랜잭션 바깥에서 `SQLSTATE 40001`을 잡아 **트랜잭션 전체를 재시도**해야 합니다. 아래는 Spring/JDBC 환경의 재시도 경계 개념 예시이며, 내부에 외부 API 호출 같은 비멱등 작업을 두지 않아야 합니다.

```kotlin
// Spring / JDBC 트랜잭션 바깥쪽 SQLSTATE 40001 재시도 경계 예시 (개념 코드)
fun <T> executeWithSerializationRetry(maxAttempts: Int = 3, block: () -> T): T {
    repeat(maxAttempts) { attempt ->
        try {
            return block() // 매 시도마다 새 트랜잭션과 새 스냅샷으로 실행
        } catch (e: DataAccessException) {
            if (findSqlState(e) != "40001" || attempt == maxAttempts - 1) throw e
            Thread.sleep(20L * (attempt + 1))
        }
    }
    error("Unreachable")
}
```

## 운영 함정과 장기 트랜잭션 점검 체크리스트

> 주의: InnoDB `REPEATABLE READ`는 `START TRANSACTION`이 아니라 첫 일관된 비잠금 읽기 시점에 Read View를 만듭니다. 트랜잭션 시작 순간의 스냅샷이 필요하면 `START TRANSACTION WITH CONSISTENT SNAPSHOT`을 사용해야 합니다. 또한 `SHOW ENGINE INNODB STATUS`의 `History list length`가 계속 증가하거나 PostgreSQL `pg_stat_activity.backend_xmin`이 오래 고정되어 있다면 장기 트랜잭션이 버전 회수를 막고 있는 신호입니다.
{: .prompt-warning }

운영에서 MVCC 장애는 대부분 **오래 열린 트랜잭션**에서 시작됩니다. 트랜잭션 안에서 외부 HTTP 호출을 기다리거나 `idle in transaction` 세션이 방치되면 PostgreSQL은 테이블 블로트가 커지고, InnoDB는 `History list length`가 치솟아 모든 조회가 긴 Undo 체인을 역추적하게 됩니다. 이상 징후가 보이면 아래 쿼리로 오래된 스냅샷을 붙잡은 세션을 먼저 찾습니다.

```sql
-- PostgreSQL: 오래된 스냅샷을 붙잡고 있는 트랜잭션 조회
SELECT pid, usename, state, xact_start, backend_xmin,
       now() - xact_start AS duration, left(query, 80) AS query_head
FROM pg_stat_activity
WHERE backend_xmin IS NOT NULL
ORDER BY xact_start ASC;

SHOW idle_in_transaction_session_timeout;

-- MySQL 8.4 LTS: 격리 수준, 장기 트랜잭션, History list length 확인
SELECT @@transaction_isolation;
SELECT trx_id, trx_state, trx_started, trx_isolation_level, trx_rows_modified
FROM information_schema.innodb_trx
ORDER BY trx_started ASC;

SHOW ENGINE INNODB STATUS;
```

동시 쓰기 경로나 배치 작업을 배포하기 전에는 아래 다섯 가지를 점검합니다.

- [ ] 운영 DB 기본 격리 수준(`PostgreSQL: READ COMMITTED`, `MySQL InnoDB: REPEATABLE READ`)과 ORM·풀 설정이 일치하는가?
- [ ] Read-Modify-Write 경로에 상대 갱신, `SELECT ... FOR UPDATE`, 또는 낙관적 락 `version` 조건이 적용되어 있는가?
- [ ] PostgreSQL `REPEATABLE READ` 이상 사용 시 트랜잭션 바깥에 `SQLSTATE 40001` 재시도와 멱등성이 보장되는가?
- [ ] 트랜잭션 안에 외부 네트워크 호출이 없고 `idle_in_transaction_session_timeout` 같은 안전장치가 켜져 있는가?
- [ ] `pg_stat_activity.backend_xmin` 체류 시간과 InnoDB `History list length`·`innodb_trx`를 모니터링 알람에 연결했는가?

### 참고 자료

{% linkpreview "https://www.postgresql.org/docs/18/transaction-iso.html" %}

{% linkpreview "https://dev.mysql.com/doc/refman/8.4/en/innodb-consistent-read.html" %}

{% linkpreview "https://dev.mysql.com/doc/refman/8.4/en/innodb-multi-versioning.html" %}
