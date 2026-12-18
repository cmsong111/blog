---
title: "InnoDB 갭 락과 넥스트 키 락으로 데드락 진단하기"
description: "MySQL 8.4 InnoDB의 레코드·갭·넥스트 키 락 구간과 PostgreSQL 18 행 잠금 4모드를 비교하고, 데드락 로그 해석과 예방 기준을 정리합니다."
date: 2023-09-18 10:00:00 +0900
tags: [database, transaction, concurrency, troubleshooting]
alt_url: /en/posts/row-lock-gap-lock-deadlock-diagnosis/
mermaid: true
---

> 존재하지 않는 키를 `SELECT ... FOR UPDATE`로 조회했을 뿐인데 InnoDB에서는 데드락(에러 1213)이 발생하고 PostgreSQL에서는 중복 삽입이 통과합니다. MySQL 8.4 LTS InnoDB의 갭 락·넥스트 키 락 구간 계산과 PostgreSQL 18의 튜플 헤더 기반 행 잠금 구조를 비교하고, 데드락 진단과 실무 예방 기준을 정리합니다.

> 기준 버전: MySQL 8.4 LTS(InnoDB `REPEATABLE READ`), PostgreSQL 18 공식 문서. PostgreSQL `INSERT ... ON CONFLICT`와 `LockRows` 실행 계획은 `PostgreSQL 19.0 (PGlite 0.6.3)`에서 직접 실행해 확인했고, MySQL 8.4 InnoDB 및 2세션 경합 동작은 공식 문서 명세를 근거로 설명합니다.
{: .prompt-info }

## 없는 행을 잠갔는데 데드락이 터지는 이유

스터디에서 만든 좌석 예약 토이 프로젝트에서 "같은 좌석에 예약이 없으면 `INSERT`"하는 흐름을 작성한 적이 있습니다. 동시 요청이 같은 좌석을 중복 예약하지 못하도록 트랜잭션 안에서 `SELECT ... FOR UPDATE`로 좌석 번호를 먼저 조회하고, 결과가 비어 있으면 `INSERT`를 실행하는 흔한 비관적 잠금 패턴이었습니다. 단건 테스트는 문제없이 통과했습니다.

하지만 부하 테스트에서 두 요청이 같은 빈 좌석을 동시에 예약하자 MySQL InnoDB(`REPEATABLE READ`)에서 한쪽 트랜잭션이 `Deadlock found when trying to get lock; try restarting transaction`(에러 1213)으로 실패했습니다. 테이블에 아직 없는 행을 조회했을 뿐인데 두 세션이 서로를 기다리며 데드락에 빠진 것입니다.

같은 코드를 PostgreSQL(`READ COMMITTED`)에서 돌리자 정반대 결과가 나왔습니다. 데드락은 나지 않았지만, 유니크 제약이 없던 초기 스키마에서는 같은 좌석에 두 건의 예약이 모두 삽입되었습니다. 한 엔진에서는 없는 행 때문에 데드락이 터지고, 다른 엔진에서는 잠금 자체가 걸리지 않아 중복 데이터가 생긴 셈입니다. 이 차이는 "행 잠금이 실제로 무엇을 잠그는가"에서 비롯됩니다. InnoDB는 B-Tree 인덱스 레코드와 그 사이의 빈 구간까지 잠그고, PostgreSQL은 힙 페이지에 실제 존재하는 튜플의 헤더에만 잠금 정보를 기록합니다.

## InnoDB 인덱스 기반 잠금과 넥스트 키 락 구간 계산

MySQL 8.4 공식 매뉴얼 기준 InnoDB의 행 잠금은 테이블 행 자체가 아니라 **인덱스 레코드에 거는 잠금**입니다. 명시적 인덱스가 없어도 숨겨진 클러스터드 인덱스(`GEN_CLUST_INDEX`)를 만들어 그 위에서 잠금을 처리합니다. `REPEATABLE READ`에서는 팬텀 리드를 막기 위해 네 가지 인덱스 잠금을 조합합니다.

- **레코드 락(Record Lock)**: 특정 인덱스 레코드 하나만 잠급니다(`REC_NOT_GAP`).
- **갭 락(Gap Lock)**: 인덱스 레코드 사이의 빈 간격을 잠가 새 `INSERT`만 차단합니다.
- **넥스트 키 락(Next-Key Lock)**: 레코드 락과 그 레코드 앞쪽 갭 락을 합친 반개구간 잠금으로, `REPEATABLE READ` 잠금 읽기와 범위 스캔의 기본 단위입니다.
- **삽입 의도 락(Insert Intention Lock)**: `INSERT` 직전 대상 갭에 거는 특수 갭 락입니다. 같은 갭이라도 삽입 위치가 다르면 서로 대기하지 않습니다.

테이블 수준에서는 의도 잠금(`IS`, `IX`)이 함께 동작해 DDL 같은 테이블 전체 잠금이 행마다 전수 검사 없이 충돌을 판별할 수 있게 합니다.

넥스트 키 락 구간은 구체적인 숫자로 보면 명확합니다. MySQL 8.4 공식 문서의 예시처럼 인덱스에 `10`, `11`, `13`, `20`이 저장되어 있다면 키 공간은 다섯 구간으로 나뉩니다.

```text
(-∞, 10]   -- 레코드 10 넥스트 키 락
(10, 11]   -- 레코드 11 넥스트 키 락
(11, 13]   -- 레코드 13 넥스트 키 락
(13, 20]   -- 레코드 20 넥스트 키 락
(20, +∞)   -- supremum pseudo-record 잠금
```

인덱스 페이지 마지막 레코드 뒤에는 사용자가 넣은 행이 없지만, InnoDB는 페이지 끝에 **supremum 가상 레코드**를 둡니다. `WHERE id > 20 FOR UPDATE`처럼 끝단을 넘는 범위를 스캔하면 `supremum`이 잠겨 20보다 큰 새 행의 삽입을 막습니다.

네 가지 잠금의 호환성 규칙에서 핵심은 **갭 락끼리는 호환되지만 삽입 의도 락은 기존 갭 락과 충돌한다**는 점입니다.

| 기존 보유 \ 신규 요청 | Record (`S`) | Record (`X`) | Gap (`S,GAP` / `X,GAP`) | Insert Intention |
| :--- | :--- | :--- | :--- | :--- |
| **Record (`S`)** | 호환 | 충돌 | 호환 | 호환 |
| **Record (`X`)** | 충돌 | 충돌 | 호환 | 호환 |
| **Gap (`S,GAP` / `X,GAP`)** | 호환 | 호환 | **호환** | **충돌 (대기)** |
| **Insert Intention** | 호환 | 호환 | 호환 | 호환 |

갭 락은 오직 삽입 억제만 담당하므로 `S,GAP`과 `X,GAP`의 기능 차이가 없고, 두 트랜잭션이 같은 간격에 `X,GAP`을 동시에 쥘 수 있습니다. 그러나 이어서 `INSERT`가 삽입 의도 락을 요청하는 순간 상대의 갭 락과 충돌합니다. 쿼리 조건에 따라 어떤 잠금이 선택되는지는 아래 흐름으로 정리됩니다.

```mermaid
flowchart TD
    Q["SELECT ... FOR UPDATE 실행"] --> U{"유니크 인덱스<br/>등호(=) 조회인가?"}
    U -->|"예"| E{"대상 키가<br/>존재하는가?"}
    E -->|"예"| R["Record Lock만 획득<br/>(X,REC_NOT_GAP)"]
    E -->|"아니오"| G["인접 구간 Gap Lock 획득<br/>(X,GAP)"]
    U -->|"아니오 (비유니크/범위)"| N["스캔 구간 전체에<br/>Next-Key Lock + 끝단 Gap"]
```

유니크 인덱스(PK 포함)로 **존재하는 키**를 등호 조회할 때만 레코드 락(`X,REC_NOT_GAP`)으로 축소됩니다. 없는 키는 다음 레코드 앞쪽 간격에 `X,GAP`이 걸리고, 비유니크 인덱스나 범위 조회는 스캔한 레코드의 넥스트 키 락과 끝단 갭까지 잠깁니다.

## 없는 키 조회에서 데드락이 완성되는 과정

`seat_reservation` 테이블의 유니크 인덱스 `seat_no`에 `A-10`과 `A-20`만 들어 있다고 가정합니다. 두 세션(A, B)이 비어 있는 `A-12`를 동시에 예약할 때 공식 MySQL 8.4 잠금 모델에 따른 순서입니다.

1. 트랜잭션 A가 `WHERE seat_no = 'A-12' FOR UPDATE`를 실행합니다. 키가 없으므로 다음 레코드 `A-20` 앞쪽 구간 `(A-10, A-20)`에 `X,GAP`을 얻고 0행을 받습니다.
2. 트랜잭션 B도 같은 쿼리를 실행합니다. 갭 락끼리는 호환되므로 B 역시 `(A-10, A-20)`에 `X,GAP`을 대기 없이 획득합니다.
3. A가 `INSERT`를 실행하며 `X,INSERT_INTENTION`을 요청하지만, B의 `X,GAP`과 충돌해 대기합니다.
4. B도 `INSERT`를 실행하며 `X,INSERT_INTENTION`을 요청하고, A의 `X,GAP`과 충돌해 대기합니다.

```mermaid
sequenceDiagram
    participant A as 트랜잭션 A
    participant DB as InnoDB (RR)
    participant B as 트랜잭션 B
    A->>DB: "WHERE seat_no='A-12' FOR UPDATE"
    DB-->>A: "0행, (A-10, A-20) X,GAP 획득"
    B->>DB: "WHERE seat_no='A-12' FOR UPDATE"
    DB-->>B: "0행, (A-10, A-20) X,GAP 호환"
    A->>DB: "INSERT 'A-12' (INSERT_INTENTION)"
    B->>DB: "INSERT 'A-12' (INSERT_INTENTION)"
    DB-->>B: "데드락 감지 → 에러 1213 롤백"
```

기본 활성화된 `innodb_deadlock_detect`는 순환 대기를 즉시 감지하고, 삽입·수정·삭제한 행 수가 적은 쪽을 희생자로 골라 `ERROR 1213`을 반환합니다. 변경량이 같다면 어느 쪽이든 롤백될 수 있으며, 한쪽이 갭 락을 반납하는 즉시 다른 쪽 `INSERT`가 완료됩니다.

MySQL 격리 수준을 `READ COMMITTED`로 내리면 검색·인덱스 스캔의 갭 락이 비활성화되어 이 데드락은 사라집니다. 단, 외래키 검사와 중복 키 검사에서는 `READ COMMITTED`에서도 갭 락이 남습니다. 또한 `REPEATABLE READ`의 일관된 스냅샷이나 팬텀 억제에 의존하던 코드와 바이너리 로그 형식(`ROW`)을 함께 점검해야 합니다. 두 엔진의 격리 수준 차이는 [트랜잭션 격리 수준과 MVCC](/posts/transaction-isolation-level-mvcc/)에서 다루었습니다.

## PostgreSQL 행 잠금 구조와 4가지 잠금 모드

PostgreSQL은 행 잠금을 별도 메모리 락 테이블이 아니라 **힙 페이지 튜플 헤더의 `xmax` 필드와 `infomask` 플래그에 직접 기록**합니다. 덕분에 수백만 행을 잠가도 잠금 메모리 폭발(lock escalation)이 없지만, 반대로 힙에 존재하지 않는 행에는 잠금을 적을 자리 자체가 없습니다. 여러 트랜잭션이 한 행에 공유 행 잠금을 동시에 걸 때는 여러 트랜잭션 ID를 묶는 **MultiXact ID**를 생성해 `xmax`에 저장합니다.

PostgreSQL 18 공식 문서(`explicit-locking.html`)는 외래키 경합을 줄이기 위해 네 가지 행 잠금 모드를 구분합니다.

| 행 잠금 모드 | 주된 용도 | 충돌 모드 | 공존 가능 모드 |
| :--- | :--- | :--- | :--- |
| **`FOR UPDATE`** | `DELETE`, 키 컬럼(PK/유니크) 변경 `UPDATE` | 4종 전부 | 없음 |
| **`FOR NO KEY UPDATE`** | 키 컬럼을 건드리지 않는 일반 `UPDATE` 기본 잠금 | `FOR UPDATE`, `FOR NO KEY UPDATE`, `FOR SHARE` | **`FOR KEY SHARE`** |
| **`FOR SHARE`** | 조회한 행의 변경·삭제 방지 | `FOR UPDATE`, `FOR NO KEY UPDATE` | `FOR SHARE`, `FOR KEY SHARE` |
| **`FOR KEY SHARE`** | 자식 행 `INSERT`/`UPDATE` 시 부모 키 보호(외래키 자동 사용) | **`FOR UPDATE`만 충돌** | `FOR NO KEY UPDATE`, `FOR SHARE`, `FOR KEY SHARE` |

부모 테이블의 일반 컬럼을 갱신할 때 `FOR UPDATE` 대신 `FOR NO KEY UPDATE`를 쓰면 자식 테이블의 외래키 삽입(`FOR KEY SHARE`)과 충돌하지 않습니다. 대기 제어 옵션도 목적이 분명합니다. `NOWAIT`은 잠긴 행을 만나면 즉시 `SQLSTATE 55P03`(`lock_not_available`)으로 실패하고, `SKIP LOCKED`는 이미 잠긴 행을 건너뛰어 작업 큐 워커 간 경합을 없앱니다. 단 `SKIP LOCKED`는 잠긴 행을 건너뛰므로 정산·집계에는 쓰지 않습니다.

`PostgreSQL 19.0 (PGlite 0.6.3)` 환경에서 없는 키 `FOR UPDATE`와 `INSERT ... ON CONFLICT DO NOTHING`의 동작을 직접 실행해 보았습니다.

```sql
CREATE TABLE seat_reservation (
  id SERIAL PRIMARY KEY,
  seat_no VARCHAR(20) NOT NULL UNIQUE,
  user_id INTEGER NOT NULL
);

SELECT * FROM seat_reservation WHERE seat_no = 'A-12' FOR UPDATE;

INSERT INTO seat_reservation (seat_no, user_id)
VALUES ('A-12', 101) ON CONFLICT (seat_no) DO NOTHING RETURNING *;

INSERT INTO seat_reservation (seat_no, user_id)
VALUES ('A-12', 202) ON CONFLICT (seat_no) DO NOTHING RETURNING *;
```

실행 결과는 다음과 같습니다.

```text
SELECT ... FOR UPDATE (missing key) rowCount: 0
1st INSERT ON CONFLICT DO NOTHING RETURNING *: [ { id: 1, seat_no: 'A-12', user_id: 101 } ]
2nd INSERT ON CONFLICT DO NOTHING RETURNING *: []
```

없는 키 조회는 0행을 반환해 아무 잠금도 남기지 않으며, `ON CONFLICT DO NOTHING RETURNING *`은 1회차에 1행, 2회차 중복 시도에 0행을 반환합니다. PGlite는 단일 연결 구조라 동시 충돌 순간은 재현하지 못했지만, PostgreSQL 18 공식 문서에 따르면 동시 `ON CONFLICT`는 내부적으로 추측 삽입(speculative insertion)을 수행해 충돌 시 선발 트랜잭션 완료를 기다린 뒤 안전하게 분기합니다.

같은 환경에서 작업 큐 테이블(`job_queue`, 100행, 인덱스 `(status, id)`)에 `SKIP LOCKED`와 `NOWAIT` 실행 계획도 확인했습니다.

```sql
EXPLAIN SELECT id, payload FROM job_queue
WHERE status = 'READY' ORDER BY id LIMIT 1 FOR UPDATE SKIP LOCKED;

EXPLAIN SELECT id, payload FROM job_queue
WHERE status = 'READY' ORDER BY id LIMIT 1 FOR NO KEY UPDATE NOWAIT;
```

두 쿼리 모두 `Limit` 아래에 `LockRows` 노드가 배치되었습니다.

```text
Limit  (cost=0.14..0.25 rows=1 width=16)
  ->  LockRows  (cost=0.14..10.89 rows=100 width=16)
        ->  Index Scan using idx_job_queue_status_id on job_queue  (cost=0.14..9.89 rows=100 width=16)
              Index Cond: (status = 'READY'::text)
```

`Limit`이 `LockRows` 바깥에 있으므로 `SKIP LOCKED`는 잠긴 행을 건너뛰어도 요청한 개수만큼 잠금 성공 행을 채울 때까지 다음 후보를 받습니다. 2세션 경합 시 `NOWAIT`의 `55P03` 실패는 PostgreSQL 18 공식 명세 기준입니다.

## InnoDB와 PostgreSQL 잠금 비교와 안티패턴

실무에서 자주 만나는 잠금 시나리오를 두 엔진 기준으로 정리하면 다음과 같습니다.

| 상황 | MySQL 8.4 InnoDB (`RR`) | PostgreSQL 18 (`RC`) | 권장 대응 |
| :--- | :--- | :--- | :--- |
| **PK·유니크 존재하는 행 잠금** | 레코드 락 (`X,REC_NOT_GAP`) | 튜플 `xmax` 잠금 | 그대로 사용 (PG 비키 갱신은 `FOR NO KEY UPDATE`) |
| **존재하지 않는 키 잠금 조회** | 갭 락 (`X,GAP`) → 데드락(1213) 위험 | 잠글 튜플 없음 (0행) | **유니크 제약 + `ON CONFLICT` / 중복 키 처리** |
| **비유니크 인덱스 범위 잠금** | 넥스트 키 락 + 끝단 갭 (`supremum` 포함) | 조건 일치 튜플만 잠금 | 범위 축소 또는 InnoDB `RC` 검토 |
| **인덱스 없는 `UPDATE`/`DELETE`** | 클러스터드 인덱스 전수 레코드·갭 잠금 | 조건 일치 행만 잠금 | 조건 컬럼에 인덱스 추가 |
| **외래키 자식 `INSERT` 시 부모** | 부모 레코드 공유(`S`) 락 | 부모 `FOR KEY SHARE` | PG는 `FOR NO KEY UPDATE`로 경합 완화 |
| **데드락 감지** | 즉시 감지, 에러 `1213` | `deadlock_timeout`(1초) 후 검사, `40P01` | 잠금 순서 통일 + 유한 재시도 |

가장 피해야 할 안티패턴은 **"없으면 `INSERT`"를 `SELECT ... FOR UPDATE`로 구현하는 것**입니다. InnoDB에서는 갭 락 데드락을, PostgreSQL에서는 중복 삽입을 만듭니다. 갭 락에 기대어 유일성을 지키려 해도 MySQL을 `READ COMMITTED`로 바꾸거나 엔진을 옮기면 깨집니다. 좌석 예약·쿠폰 발급·멱등성 키는 스키마에 `UNIQUE` 제약을 두고 바로 `INSERT`합니다. PostgreSQL은 `ON CONFLICT DO NOTHING RETURNING *`, MySQL은 중복 키 에러(`1062`) 처리로 결론을 내는 쪽이 단순하고 안전합니다.

## 데드락 진단 명령과 로그 해석

MySQL 8.4에서는 다음 명령으로 데드락 이력과 실시간 잠금 대기를 확인합니다.

```sql
-- 1. 마지막 데드락 상세 (LATEST DETECTED DEADLOCK)
SHOW ENGINE INNODB STATUS\G

-- 2. 현재 보유·대기 중인 InnoDB 잠금 조회
SELECT engine_transaction_id, object_name, index_name,
       lock_type, lock_mode, lock_status, lock_data
FROM performance_schema.data_locks
ORDER BY engine_transaction_id, lock_type;

-- 3. 블로킹 관계 조회 및 전체 데드락 에러 로그 기록
SELECT waiting_trx_id, waiting_query, blocking_trx_id, blocking_query
FROM sys.innodb_lock_waits\G
SET GLOBAL innodb_print_all_deadlocks = ON;
```

`SHOW ENGINE INNODB STATUS\G`는 마지막 1건만 보관하므로 운영에서는 `innodb_print_all_deadlocks = ON`이 필수입니다. `LATEST DETECTED DEADLOCK`에서는 `(1)`·`(2)` 트랜잭션의 SQL, 각 `HOLDS THE LOCK(S)`(`locks gap before rec` 여부), 각 `WAITING FOR THIS LOCK TO BE GRANTED`(`insert intention waiting` 여부), 그리고 마지막 `WE ROLL BACK TRANSACTION` 네 지점만 따라가면 원인이 드러납니다.

실시간 대기 분석 시 `performance_schema.data_locks`의 `lock_type = 'RECORD'` 행은 다음과 같이 해석합니다.

| `lock_mode` 값 | 의미 | 해석 포인트 |
| :--- | :--- | :--- |
| `X,REC_NOT_GAP` / `S,REC_NOT_GAP` | 레코드 락 | `lock_data` 키 레코드 하나만 잠금 |
| `X,GAP` / `S,GAP` | 갭 락 | `lock_data` 앞쪽 빈 간격 잠금 |
| `X` / `S` (접미사 없음) | 넥스트 키 락 | 레코드 + 앞쪽 갭. `lock_data = 'supremum pseudo-record'`면 페이지 끝 뒤쪽 갭 |
| `X,GAP,INSERT_INTENTION` | 삽입 의도 락 | `WAITING`이면 상대의 갭 락 해제 대기 |

PostgreSQL 18은 `pg_stat_activity`, `pg_locks`, `pg_blocking_pids()`를 조인해 블로킹 사슬을 조회하고, `postgresql.conf`에서 `log_lock_waits = on`을 켜 `deadlock_timeout`(기본 1초) 이상 대기한 잠금을 로그에 남깁니다.

```sql
SELECT a.pid, pg_blocking_pids(a.pid) AS blocked_by,
       l.locktype, l.relation::regclass AS rel, l.mode, l.granted,
       left(a.query, 120) AS query
FROM pg_stat_activity a
JOIN pg_locks l ON l.pid = a.pid
WHERE NOT l.granted OR cardinality(pg_blocking_pids(a.pid)) > 0
ORDER BY a.pid;
```

## 운영 함정과 데드락 예방 체크리스트

> 주의: InnoDB에서 `WHERE` 조건 컬럼에 인덱스가 없으면 `UPDATE`·`DELETE`가 클러스터드 인덱스를 전부 스캔하며 스캔한 모든 레코드와 갭을 잠급니다. 배치 `UPDATE` 하나가 서비스 전체 쓰기를 멈출 수 있으며, 기본 `innodb_lock_wait_timeout = 50`초 동안 대기해 데드락이 아닌 "응답 지연"으로 보입니다.
{: .prompt-warning }

실무에서 데드락만큼 치명적인 함정은 **잠금 대기가 커넥션 풀 고갈로 번지는 현상**입니다. InnoDB의 50초 대기나 PostgreSQL의 기본 무제한 `lock_timeout = 0` 상태에서 요청이 한 락 뒤에 쌓이면 커넥션을 쥔 스레드가 묶여 무관한 조회 API까지 타임아웃됩니다. `lock_timeout`을 SLA에 맞게 줄이고 풀 대기열을 함께 설계해야 합니다. 커넥션 풀 고갈 진단은 [HikariCP 커넥션 풀 크기 산정과 커넥션 대기 시간 분석](/posts/hikaricp-connection-pool-sizing/)에 정리했습니다.

외부 HTTP 호출(결제 승인·알림 발송)을 트랜잭션 안에 두면 외부 응답이 지연되는 동안 레코드·갭 락을 계속 쥐게 되므로 반드시 트랜잭션 밖으로 분리합니다. 다중 행 갱신은 모든 경로에서 `ORDER BY id ASC FOR UPDATE`처럼 **동일한 PK 오름차순**으로 잠금을 획득해야 합니다. 그래도 고동시성 환경에서는 데드락을 완전히 없애기 어려우므로, MySQL `1213`·PostgreSQL `40P01` 발생 시 트랜잭션 바깥에서 2~3회 지터 백오프로 재시도합니다.

배포 전 아래 다섯 항목을 점검하면 대부분의 갭 락·데드락 사고를 예방할 수 있습니다.

- [ ] 잠금 읽기·`UPDATE`·`DELETE`의 `WHERE` 조건이 인덱스를 타며 유니크 등호인지 범위·비유니크인지 확인했는가?
- [ ] "없으면 `INSERT`" 로직을 `UNIQUE` 제약 + `ON CONFLICT`(또는 중복 키 `1062` 처리)로 바꾸었는가?
- [ ] 다중 행 갱신 경로가 모두 동일한 PK 오름차순으로 잠금을 획득하는가?
- [ ] `innodb_print_all_deadlocks = ON` 또는 `log_lock_waits = on`과 적절한 `lock_timeout`이 설정되어 있는가?
- [ ] 데드락 에러(MySQL `1213`, PostgreSQL `40P01`)에 대해 트랜잭션 외부에서 횟수 제한 재시도가 구현되어 있는가?

### 참고 자료

{% linkpreview "https://dev.mysql.com/doc/refman/8.4/en/innodb-locking.html" %}

{% linkpreview "https://dev.mysql.com/doc/refman/8.4/en/innodb-deadlocks.html" %}

{% linkpreview "https://www.postgresql.org/docs/18/explicit-locking.html" %}
