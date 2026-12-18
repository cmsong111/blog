---
title: "HikariCP 커넥션 풀 크기 산정과 커넥션 대기 시간 분석"
description: "HikariCP ConcurrentBag 내부 대여 경로, 풀 크기 산정 공식과 Little's Law, Java 21·25 가상 스레드 환경 변화, REQUIRES_NEW 풀 데드락을 실제 실행 결과와 함께 정리합니다."
date: 2023-10-02 10:00:00 +0900
tags: [database, jdbc, spring-boot, performance, monitoring]
alt_url: /en/posts/hikaricp-connection-pool-sizing/
mermaid: true
---

> 커넥션 풀은 크게 잡을수록 처리량이 늘 것 같지만, DB가 동시에 소화할 수 있는 범위를 넘기면 대기열 위치만 바뀌고 응답 시간은 오히려 길어집니다. 이 글에서는 HikariCP `ConcurrentBag`의 대여 경로, 풀 크기 공식과 가상 스레드 환경의 제약, `REQUIRES_NEW` 중첩 트랜잭션이 만드는 풀 데드락을 실제 측정 결과와 함께 정리합니다.

> 본문의 재현 실험은 OpenJDK Temurin `21.0.12.1 LTS`, `HikariCP 7.1.0`, `H2 2.5.252` 인메모리 JDBC 환경에서 실행한 결과입니다. Java 24/25 JEP 491, HikariCP 6.3.0~7.1.0 변경 사항, Spring Boot 3.4+/4.x 설정은 공식 JEP와 릴리스 노트를 근거로 서술합니다.
{: .prompt-info }

## 커넥션 풀을 늘렸는데 응답 시간이 더 느려지는 이유

행사 신청이나 선착순 발급처럼 짧은 시간에 요청이 몰리는 구간에서는 커넥션 풀의 모든 슬롯이 순식간에 점유됩니다. 요청 스레드가 `connectionTimeout` 기본값(30초) 안에 유휴 커넥션을 얻지 못하면 애플리케이션 로그에 다음 예외가 쏟아집니다.

```text
java.sql.SQLTransientConnectionException: HikariPool-1 - Connection is not available, request timed out after 30000ms (total=10, active=10, idle=0, waiting=18)
```

이 예외를 처음 마주하면 `maximumPoolSize`를 10에서 50이나 100으로 키우기 쉽습니다. 당장 커넥션 획득 타임아웃은 줄어드는 것처럼 보이지만, 트래픽이 다시 몰리면 DB 서버 CPU가 100%에 붙고 평소 20ms면 끝나던 단순 조회까지 수백 밀리초씩 밀리며 p95·p99 지연 시간이 오히려 악화됩니다.

원인은 대기열의 위치만 바뀌었을 뿐 DB의 동시 처리 용량이 늘어난 것이 아니기 때문입니다. 풀이 작을 때는 초과 요청이 JVM 메모리의 가벼운 대기열에서 차례를 기다리며, 실행 중인 소수의 쿼리가 빠르게 끝나 커넥션을 곧바로 반납합니다. 반면 풀을 DB 코어 수보다 크게 열면 수십 개 세션이 동시에 CPU, 버퍼 풀 래치, 디스크 I/O 대역폭을 두고 경합하면서 컨텍스트 스위칭과 CPU 캐시 미스가 급증합니다. 결국 각 쿼리의 실행 시간 자체가 길어져 커넥션 점유 시간이 더 늘어나고, 전체 시스템이 연쇄적으로 느려집니다. 따라서 풀 크기는 동시 HTTP 요청 수가 아니라 DB가 손실 없이 최대 처리량을 내는 동시 실행 수를 기준으로 잡아야 합니다.

## ConcurrentBag 내부 구조와 커넥션 대여 경로

HikariCP가 낮은 오버헤드로 동작하는 핵심은 내부 자료구조인 `ConcurrentBag`에 있습니다. 중앙 큐에 전역 락을 거는 대신 스레드 지역 캐시, CAS(Compare-And-Swap) 상태 전이, 직접 전달 큐를 조합해 락 경합을 줄입니다.

스레드가 `dataSource.getConnection()`을 호출하면 `HikariPool.getConnection()`은 `ConcurrentBag.borrow()`로 진입해 세 단계로 커넥션을 찾습니다.

```mermaid
flowchart TD
    A["getConnection 호출"] --> B["threadList(ThreadLocal) 탐색"]
    B -->|"CAS로 IN_USE 전환"| E["커넥션 반환"]
    B -->|"없음"| C["sharedList 전체 순회 및 CAS"]
    C -->|"유휴 엔트리 획득"| E
    C -->|"모두 사용 중"| D["handoffQueue 대기"]
    D -->|"반납 수신"| E
    D -->|"timeout 초과"| F["SQLTransientConnectionException"]
```

- **`threadList` (`ThreadLocal`)**: 같은 워커 스레드가 직전에 반납한 `PoolEntry`를 보관해 경합 없이 재획득합니다.
- **`sharedList` (`CopyOnWriteArrayList`)**: 전체 `PoolEntry` 목록을 순회하며 `STATE_NOT_IN_USE` 항목을 CAS로 `STATE_IN_USE`로 바꿉니다.
- **`handoffQueue` (`SynchronousQueue`)**: 유휴 항목이 없으면 대기하고, 다른 스레드가 `requite()`로 반납할 때 `offer()`로 직접 넘겨받습니다.
- **`BagEntry` 4상태**: 각 `PoolEntry`는 `STATE_NOT_IN_USE`, `STATE_IN_USE`, `STATE_RESERVED`(검증·폐기 예약), `STATE_REMOVED` 상태를 원자적으로 전이합니다.

이 구조는 모니터링 지표와 직결됩니다. `ConcurrentBag.getWaitingThreadCount()`는 `HikariPoolMXBean.getThreadsAwaitingConnection()`과 Micrometer `hikaricp.connections.pending`으로 노출됩니다. 획득 대기는 `acquire`, 점유 시간은 `usage` 타이머에 기록되는데 `usage`는 반납 시점에 기록되므로 누수나 데드락 구간에서는 `active`, `pending`, `leakDetectionThreshold` 경고를 함께 봐야 합니다.

## 풀 크기 산정 공식의 근거와 실무 한계

HikariCP 위키의 "About Pool Sizing" 문서는 풀 크기의 출발점으로 다음 공식을 제시합니다.

```text
connections = (core_count * 2) + effective_spindle_count
```

`core_count`는 애플리케이션 서버가 아니라 **DB 서버의 물리 CPU 코어 수**입니다. 곱하기 2는 쿼리가 짧은 메모리·I/O 대기에 들어갈 때 다른 세션이 코어를 활용하는 여유이며, `effective_spindle_count`는 HDD 시대의 동시 디스크 채널 수를 반영한 항입니다.

현대 운영 환경에 이 공식을 그대로 대입하면 세 가지 한계가 드러납니다.

1. **NVMe와 메모리 캐시 비중**: NVMe SSD에는 물리 스핀들이 없고, 대부분 OLTP 워킹 셋은 PostgreSQL `shared_buffers`나 InnoDB 버퍼 풀에 상주해 `effective_spindle_count`가 0에 가깝습니다.
2. **단일 인스턴스가 아닌 DB 전체 예산**: 이 공식은 앱 인스턴스 1개가 아니라 **DB 서버 전체의 활성 커넥션 총합** 기준입니다. 8코어 DB의 출발점이 16~20개라면 API 파드 4대, 배치, 관리자 서버에 나눠 배정해야 하므로 파드당 `maximumPoolSize`는 4~5 이하가 됩니다.
3. **롤링 배포와 예약 슬롯**: 롤링 배포 중에는 구·신 파드가 동시에 떠 커넥션이 두 배로 늘어납니다. PostgreSQL `superuser_reserved_connections`(기본 3)와 모니터링·마이그레이션 슬롯까지 뺀 여유 안에서 전체 합을 통제해야 `too many clients already` 장애를 막을 수 있습니다.

실무에서는 리틀의 법칙(Little's Law, $L = \lambda \times W$)으로 필요한 동시 커넥션 수를 역산하는 편이 직접적입니다. 인스턴스 1대가 초당 200건의 트랜잭션($\lambda = 200/\text{s}$)을 처리하고 평균 점유 시간이 15ms($W = 0.015\text{s}$)라면 평균 동시 점유 수는 $200 \times 0.015 = 3$개입니다. 버스트 여유를 2~3배 둬도 풀 크기 8~10개면 충분합니다. 반대로 평균 점유 시간이 150ms로 늘면 동시 점유 수가 30개로 치솟으므로, 풀을 키우기 전에 쿼리와 트랜잭션 경계부터 줄여야 합니다.

## Java 21·25 가상 스레드 환경과 HikariCP 6.x·7.x 변화

Spring Boot 3.4+/4.x에서 `spring.threads.virtual.enabled=true`를 켜면 요청마다 가상 스레드가 수천 개씩 생성됩니다. 이때 `maximumPoolSize`도 함께 키워야 할까요? 답은 **아니오**입니다.

가상 스레드는 JVM 안에서 I/O 대기 비용을 낮출 뿐 DB 코어나 락 처리량을 늘려 주지 않습니다. 오히려 기존 웹 스레드 풀의 동시 진입 상한(예: 200개)이 사라져 수천 개 요청이 동시에 `getConnection()`으로 몰릴 수 있으므로, 작은 `maximumPoolSize`가 DB를 지키는 백프레셔(backpressure) 관문 역할을 해야 합니다.

가상 스레드와 HikariCP를 함께 쓸 때는 JDK와 라이브러리 버전별 내부 동작 차이를 확인해야 합니다.

| 구성 요소 | 버전 경계 | 가상 스레드 관련 동작 및 변경점 |
| :--- | :--- | :--- |
| **OpenJDK Virtual Threads** | Java 21 LTS | `synchronized` 블록 내 블로킹 시 캐리어 스레드에서 언마운트되지 않는 **pinning** 발생 |
| **OpenJDK JEP 491** | Java 24 / 25 LTS | 모니터 락 대기 시 언마운트를 지원해 `synchronized` 기반 JDBC 드라이버 pinning 해소 |
| **HikariCP 6.3.0** | HikariCP 6.x | `10ms`, `20s` duration 문자열 설정 지원, `keepaliveTime` 분산 폭 20% 조정 |
| **HikariCP 7.0.1 ~ 7.1.0** | HikariCP 7.x | PR #2402로 `ConcurrentBag` 가상 스레드 대기 경로의 yield-spin 개선 |

가상 스레드는 작업마다 생성·소멸하므로 `threadList`(`ThreadLocal`) 재사용률이 낮아지고 `sharedList`·`handoffQueue` 경로를 자주 탑니다. 가상 스레드를 켠다면 HikariCP 7.1.0 이상과 최신 JDBC 드라이버를 쓰고, Java 21에서는 `-Djdk.tracePinnedThreads=short`로 pinning 여부를 점검합니다. Java 24/25 LTS로 올리면 JEP 491 덕분에 `synchronized` pinning 부담이 사라집니다.

## 중첩 트랜잭션 풀 데드락과 증상별 진단 기준

DB CPU는 한가하고 실행 중인 쿼리도 없는데 애플리케이션의 `hikaricp.connections.active`가 최대치에 고정되고 `pending`만 치솟는다면 **중첩 트랜잭션 풀 데드락(Pool Locking)**을 의심해야 합니다.

대표적인 원인은 `@Transactional` 안에서 감사 로그나 이벤트를 `@Transactional(propagation = Propagation.REQUIRES_NEW)`로 저장하는 구조입니다.

```java
// src/main/java/com/example/apply/ApplyService.java (설명용 발췌)
@Service
@RequiredArgsConstructor
public class ApplyService {

    private final ApplicationRepository applicationRepository;
    private final AuditService auditService;

    @Transactional
    public void apply(Long eventId, Long memberId) {
        applicationRepository.save(new Application(eventId, memberId)); // 커넥션 1 점유
        auditService.record("APPLY", memberId);                          // 커넥션 2 추가 요청
    }
}

// src/main/java/com/example/apply/AuditService.java
@Service
@RequiredArgsConstructor
public class AuditService {

    private final AuditLogRepository auditLogRepository;

    @Transactional(propagation = Propagation.REQUIRES_NEW)
    public void record(String action, Long memberId) {
        auditLogRepository.save(new AuditLog(action, memberId));
    }
}
```

`REQUIRES_NEW`는 바깥 트랜잭션을 일시 중단하고 새 트랜잭션을 엽니다. 바깥 커넥션은 스레드에 묶인 채 반납되지 않고, 안쪽 트랜잭션이 두 번째 커넥션을 새로 빌립니다. 풀 크기가 `N`이고 `N`개 스레드가 바깥 커넥션을 하나씩 잡은 뒤 일제히 `REQUIRES_NEW`에 진입하면, 모두가 1개씩 쥔 채 2번째 커넥션을 기다리며 `connectionTimeout`이 만료될 때까지 멈춰 섭니다.

HikariCP 위키는 이를 피하는 최소 풀 크기를 다음 공식으로 제시합니다.

```text
pool size = Tn * (Cm - 1) + 1
```

`Tn`은 최대 동시 스레드 수, `Cm`은 스레드 하나가 동시에 점유하는 최대 커넥션 수입니다. 8개 스레드가 각 2개를 잡는다면 `8 * (2 - 1) + 1 = 9`개 이상이어야 최소 한 스레드가 작업을 마치고 커넥션을 반납할 수 있습니다.

장애 시 풀 크기를 바꾸기 전에 증상과 지표를 먼저 대조합니다.

| 관찰 증상 | 핵심 지표 (`HikariCP` / DB) | 유력 원인 | 우선 대응 |
| :--- | :--- | :--- | :--- |
| `connectionTimeout` 후 예외 | `active`=최대, `pending`·`usage` 상승 | 느린 쿼리, 긴 트랜잭션, 락 대기 | 쿼리 튜닝, 트랜잭션 축소 |
| 풀 확대 후 지연 시간 악화 | DB CPU 90~100%, `active` 증가 | 풀이 DB 동시 처리량 초과 | 풀 축소, 읽기 분산, 쿼리 개선 |
| 모든 요청 멈춤, DB 한가함 | `active`=최대, DB 활성 쿼리 없음 | `REQUIRES_NEW` 중첩 풀 데드락 | 중첩 제거 또는 `Tn*(Cm-1)+1` |
| 트래픽 감소 후에도 `active` 고정 | `active` 유지, 누수 경고 로그 | `close()` 누락 또는 장시간 블로킹 | `try-with-resources`·스택 추적 |
| 가상 스레드 전환 후 대기 급증 | `active`=최대, `pending` 수십~수백 | 동시 진입 상한 해제 + 풀 병목 | 세마포어 제한, 점유 시간 단축 |

**풀을 키워서 해결하지 말아야 하는 경우**도 분명합니다. `@Transactional` 안에서 외부 API·LLM 호출을 기다리거나 DB 행 잠금으로 점유 시간이 길어진 상태라면 풀을 늘려도 장애만 커집니다. 외부 호출은 트랜잭션 밖으로 빼고, `REQUIRES_NEW` 감사 로그는 같은 트랜잭션이나 `@TransactionalEventListener(phase = AFTER_COMMIT)` 비동기 이벤트로 분리합니다. DB 행 잠금 대기가 커넥션 점유를 늘리는 과정은 [InnoDB 갭 락과 넥스트 키 락으로 데드락 진단하기](/posts/row-lock-gap-lock-deadlock-diagnosis/)에서 다뤘습니다.

## Java 21과 HikariCP 7.1.0으로 재현하는 대기 시간과 풀 데드락

`OpenJDK Temurin 21.0.12.1 LTS`, `HikariCP 7.1.0`, `H2 2.5.252` 인메모리 JDBC 조합으로 세 가지 시나리오를 직접 실행해 수치로 확인했습니다.

### 1) 풀 크기별 커넥션 대기 시간과 타임아웃

동시 스레드 12개가 `SELECT 1`을 실행하고 250ms 동안 커넥션을 점유하는 부하에서 `maximumPoolSize`를 2, 4, 8로 바꾸며 `HikariPoolMXBean` 대기 스레드 피크와 획득 대기 시간(p50, p95, max)을 측정했습니다.

```java
// HikariExperiments.java 발췌 (Java 21.0.12.1, HikariCP 7.1.0, H2 2.5.252)
HikariConfig config = new HikariConfig();
config.setPoolName("Wait-Pool-" + poolSize);
config.setJdbcUrl("jdbc:h2:mem:Wait-Pool-" + poolSize + ";DB_CLOSE_DELAY=-1");
config.setMaximumPoolSize(poolSize);
config.setMinimumIdle(poolSize);
config.setConnectionTimeout(timeoutMs);

long reqStart = System.nanoTime();
try (Connection conn = ds.getConnection()) {
    long waitMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - reqStart);
    acquireWaitsMs.add(waitMs);
    try (PreparedStatement ps = conn.prepareStatement("SELECT 1");
         ResultSet rs = ps.executeQuery()) {
        rs.next();
    }
    Thread.sleep(250); // 고정 작업 시간 시뮬레이션
}
```

```text
[Wait poolSize=2, threads=12, work=250ms, timeout=1000ms] elapsed=1039ms | ok=8, timeout=4 | peakActive=2, peakAwaiting=10 | acquireWait(ms) p50=517, p95=1020, max=1020
  Sample exception: SQLTransientConnectionException: Wait-Pool-2 - Connection is not available, request timed out after 1011ms (total=2, active=2, idle=0, waiting=1)
[Wait poolSize=2, threads=12, work=250ms, timeout=1500ms] elapsed=1552ms | ok=12, timeout=0 | peakActive=2, peakAwaiting=10 | acquireWait(ms) p50=515, p95=1292, max=1292
[Wait poolSize=4, threads=12, work=250ms, timeout=1500ms] elapsed=780ms  | ok=12, timeout=0 | peakActive=4, peakAwaiting=8  | acquireWait(ms) p50=260, p95=519, max=519
[Wait poolSize=8, threads=12, work=250ms, timeout=1500ms] elapsed=514ms  | ok=12, timeout=0 | peakActive=8, peakAwaiting=4  | acquireWait(ms) p50=0, p95=259, max=259
```

`poolSize=2, timeout=1000ms`에서는 6라운드(약 1500ms)가 필요해 뒤쪽 4건이 `SQLTransientConnectionException`으로 실패했습니다. `timeout=1500ms`에서 풀을 2 → 4 → 8로 늘리면 `peakAwaiting`은 `10 → 8 → 4`, 획득 대기 p50은 `515ms → 260ms → 0ms`로 줄어듭니다.

```mermaid
xychart-beta
    title "12스레드 x 250ms 작업 시 풀 크기별 획득 대기 p50 (ms)"
    x-axis ["pool=2", "pool=4", "pool=8"]
    y-axis "Acquire Wait p50 (ms)" 0 --> 600
    bar [515, 260, 0]
```

> 이 측정은 H2 인메모리 DB와 고정 대기(`Thread.sleep(250)`)로 DB CPU 경합이 없는 조건에서 대기열 변화만 격리한 결과입니다. 실제 운영 DB에서는 풀이 코어 용량을 넘기면 쿼리 실행 시간 자체가 늘어나므로 풀 확대가 항상 지연을 줄이지 않습니다.
{: .prompt-info }

### 2) 중첩 커넥션 풀 데드락과 `Tn * (Cm - 1) + 1` 검증

`Tn=2, Cm=2` 조건에서 `CyclicBarrier(2)`로 두 스레드가 바깥 커넥션을 잡은 직후 동시에 안쪽 커넥션을 요청하도록 재현했습니다.

```java
// HikariExperiments.java 발췌 — 중첩 커넥션 풀 데드락 재현
CyclicBarrier barrier = new CyclicBarrier(threads); // threads = 2
try (Connection outer = ds.getConnection()) {
    logs.add("Thread-" + id + " acquired outer connection");
    barrier.await(5, TimeUnit.SECONDS);
    try (Connection inner = ds.getConnection()) { // REQUIRES_NEW 동일 경로
        logs.add("Thread-" + id + " acquired inner connection -> OK");
        Thread.sleep(50);
        succeeded.incrementAndGet();
    }
}
```

```text
[Nested poolSize=2, Tn=2, Cm=2, timeout=1500ms] elapsed=1516ms | ok=0, timeout=2
  Thread-1 acquired outer connection
  Thread-2 acquired outer connection
  Thread-2 FAILED: SQLTransientConnectionException: Nested-Pool-2 - Connection is not available, request timed out after 1510ms (total=2, active=2, idle=0, waiting=0)
  Thread-1 FAILED: SQLTransientConnectionException: Nested-Pool-2 - Connection is not available, request timed out after 1510ms (total=2, active=2, idle=0, waiting=0)
[Nested poolSize=3, Tn=2, Cm=2, timeout=1500ms] elapsed=150ms | ok=2, timeout=0
  Thread-1 acquired outer connection
  Thread-2 acquired outer connection
  Thread-2 acquired inner connection -> OK
  Thread-1 acquired inner connection -> OK
```

![Java 21과 HikariCP 7.1.0에서 poolSize=2 중첩 커넥션 타임아웃 데드락과 poolSize=3 정상 완료를 비교한 터미널 출력](/assets/images/2026-12-16/hikaricp-pool-deadlock.png)
_그림 1. OpenJDK 21.0.12.1 + HikariCP 7.1.0 환경에서 Tn=2, Cm=2 중첩 커넥션 실행 시 poolSize=2 데드락(1510ms 타임아웃)과 poolSize=3 정상 완료(150ms) 비교_

`poolSize=2`에서는 두 스레드 모두 `1510ms` 타임아웃 데드락으로 실패했고, 커넥션을 1개 늘린 `poolSize=3`(`2*(2-1)+1`)에서는 `150ms` 만에 전원 성공했습니다.

### 3) 가상 스레드 32개와 작은 풀의 백프레셔 확인

`Executors.newVirtualThreadPerTaskExecutor()`로 가상 스레드 32개를 `maximumPoolSize=4`, 작업 250ms 풀에 동시 투입한 결과입니다.

```text
[VThread vThreads=32, poolSize=4, work=250ms, timeout=1500ms] elapsed=1689ms | ok=24, timeout=8 | peakActive=4, peakAwaiting=30 | acquireWait(ms) p50=852, p95=1507, max=1508
  Sample exception: SQLTransientConnectionException: VThread-Pool-4-T1500 - Connection is not available, request timed out after 1509ms (total=4, active=4, idle=0, waiting=6)
[VThread vThreads=32, poolSize=4, work=250ms, timeout=5000ms] elapsed=2197ms | ok=32, timeout=0 | peakActive=4, peakAwaiting=30 | acquireWait(ms) p50=853, p95=1847, max=1884
```

가상 스레드가 32개여도 `peakActive`는 4에 묶이고 나머지는 대기열(`peakAwaiting=30`)에 쌓입니다. 최소 8라운드(약 2000ms)가 걸리므로 `timeout=1500ms`에서 8건이 실패하고 `timeout=5000ms`에서는 `2197ms` 만에 전원 완료됩니다.

Spring Boot 3.4+/4.x 프로덕션에서는 고정 크기 풀, 빠른 타임아웃, 누수 감지, OSIV 비활성화를 함께 설정하고 Actuator 지표를 수집합니다.

```yaml
# src/main/resources/application.yml (Spring Boot 3.4+ / 4.x 기준)
spring:
  datasource:
    hikari:
      pool-name: app-pool
      maximum-pool-size: 10
      minimum-idle: 10               # 고정 크기 풀로 스파이크 시 생성 지연 방지
      connection-timeout: 3000       # 상위 타임아웃보다 짧게 잡아 빠른 실패 감지
      max-lifetime: 1740000          # DB wait_timeout(예: 1800초)보다 30~60초 짧게
      keepalive-time: 300000         # 방화벽·LB 유휴 끊김 방지 (< maxLifetime)
      leak-detection-threshold: 10000
  jpa:
    open-in-view: false
management:
  endpoints:
    web:
      exposure:
        include: health,metrics,prometheus
```

```bash
curl -s localhost:8080/actuator/metrics/hikaricp.connections.active
curl -s localhost:8080/actuator/metrics/hikaricp.connections.pending
curl -s localhost:8080/actuator/metrics/hikaricp.connections.acquire
curl -s localhost:8080/actuator/metrics/hikaricp.connections.timeout
```

## 운영 함정과 커넥션 풀 점검 체크리스트

> **운영 함정**: Spring Boot JPA 기본값인 `open-in-view: true`(OSIV)는 HTTP 응답 직렬화가 끝날 때까지 `EntityManager`를 열어 둡니다. 컨트롤러의 지연 로딩이나 트랜잭션 밖 외부 호출과 겹치면 커넥션 반납이 밀리므로, API 서버에서는 `open-in-view: false`를 명시하는 편이 안전합니다. 또한 `maxLifetime`이 DB `wait_timeout`이나 방화벽·LB 유휴 TCP 타임아웃보다 길면 이미 끊긴 커넥션을 빌려 `Connection is closed` 오류가 반복됩니다.
{: .prompt-warning }

PostgreSQL에서는 `pg_stat_activity`의 `state = 'idle in transaction'` 세션도 함께 봐야 합니다. 방치된 트랜잭션은 풀 슬롯과 MVCC 정리를 동시에 막으므로 `idle_in_transaction_session_timeout`을 10~30초 수준으로 걸어 두는 것이 안전합니다.

실무 적용 전 아래 다섯 가지를 점검합니다.

- [ ] 전체 인스턴스 `maximumPoolSize` 합계(롤링 배포 겹침 포함)가 DB `max_connections`에서 예약 슬롯을 뺀 값보다 여유 있게 작은가?
- [ ] `hikaricp.connections.pending`, `acquire`, `timeout` 지표가 대시보드와 알람에 등록되어 있는가?
- [ ] `connectionTimeout`이 상위 API 게이트웨이·클라이언트 타임아웃보다 짧아 재시도 폭풍을 막고 있는가?
- [ ] `maxLifetime`이 DB `wait_timeout`과 중간 장비(NAT/LB) 유휴 타임아웃보다 최소 30~60초 짧은가?
- [ ] `@Transactional` 내부에 외부 API 호출이 없으며, `REQUIRES_NEW` 중첩 경로를 제거했거나 `Tn * (Cm - 1) + 1`을 검증했는가?

### 참고 자료

{% linkpreview "https://github.com/brettwooldridge/HikariCP/wiki/About-Pool-Sizing" %}

{% linkpreview "https://github.com/brettwooldridge/HikariCP/wiki/Down-the-Rabbit-Hole" %}

{% linkpreview "https://docs.spring.io/spring-framework/reference/data-access/transaction/declarative/tx-propagation.html" %}
