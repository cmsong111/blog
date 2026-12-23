---
title: "AI 결제 시스템 검수 전략과 동시성·타임아웃·리셋 경합 통합 테스트 검증"
description: "AI 결제 시스템의 요구사항(FR/NFR)을 28개 JUnit 5 통합 테스트로 전수 추적하고, HikariCP 고갈·리셋 경합·Spring AOP 누수를 실측 검증한 검수 기록입니다."
date: 2023-12-14 12:00:00 +0900
tags: [testing, concurrency, spring-boot, kotlin, database]
alt_url: /en/posts/ai-payment-system-qa-concurrency-failure-verification/
mermaid: true
---

> 결제 시스템의 치명적 결함은 Mock Repository 단위 테스트가 아니라 커넥션 풀 고갈, HTTP Read Timeout, 행 잠금 경합, 프록시 우회처럼 인프라 경계가 맞물리는 지점에서 터집니다. 이 글에서는 AI 결제 시스템의 FR/NFR을 28개 JUnit 5 통합 테스트(`C1`~`C11`)로 전수 추적하고, 실측 결과와 운영 배포 전 Go/No-Go 기준을 정리합니다.

> 모든 실측 수치는 OpenJDK `21.0.12.1 LTS`, Kotlin `1.9.25`, Spring Boot `3.2.12`, Gradle `8.10.2`, H2(`MODE=PostgreSQL`), HikariCP, ShedLock `5.16.0`, OkHttp `MockWebServer` `4.12.0` 환경에서 `./gradlew test --rerun-tasks --info`로 28개 전원 통과(`BUILD SUCCESSFUL in 15s`, 실패 0·스킵 0)를 확인한 결과입니다.
{: .prompt-info }

## 1. 단위 테스트만으로 결제 시스템을 검수할 수 없는 이유

Mock Repository와 Mock HTTP 클라이언트로 서비스 메서드를 검증하는 단위 테스트는 계산식이나 예외 분기를 빠르게 확인하는 데 적합합니다. 그러나 운영 결제 장애는 단일 메서드 내부가 아니라 인프라 경계에서 발생합니다.

`@Transactional` 내부에서 외부 PG 승인 API를 호출하는 코드는 Mock 단위 테스트에서는 통과하지만, 실제 HikariCP 풀과 소켓 지연이 만나면 커넥션 고갈로 번집니다. `SELECT ... FOR UPDATE` 행 잠금 순서에 따른 동시 차감, `HOLD`와 월간 `HARD_RESET` 경합, Spring AOP Self-Invocation 누수 역시 실제 스프링 컨텍스트·트랜잭션·멀티스레드가 함께 올라와야 드러납니다.

그래서 검수 피라미드의 무게중심을 **상태 기반 Mock PG(`FakeTossServer`) + 실제 스프링 트랜잭션·커넥션 풀 + `CyclicBarrier` 동시성 하네스** 조합의 통합 테스트에 두었습니다. 순수 단위 테스트는 `PlanChangeCalculator` 같은 계산기에만 한정했습니다.

```mermaid
flowchart TD
    A["JUnit 5 + CyclicBarrier\n(동시 요청·경합 유도)"] --> B["Spring Boot 앱\n(HikariCP · Tx · ShedLock · AOP)"]
    B --> C["H2 (MODE=PostgreSQL)\n(FOR UPDATE · 불변성 트리거)"]
    B --> D["FakeTossServer\n(지연 · 멱등키 · 거절 시뮬레이션)"]
    C --> E["원장·로트 불변식 검증\n(SUM debit == credit)"]
```

공통 테스트는 `BillingTestSupport`를 상속해 단일 스프링 컨텍스트를 재사용하고, HikariCP 풀을 `4`로 축소하는 `C01ConnectionPoolTest`와 스케줄러를 켜는 `SchedulerWiringTest`만 `@TestPropertySource`로 별도 DB URL을 분리했습니다. 컨텍스트 캐시 분리 기준은 [Spring 테스트 슬라이스와 컨텍스트 캐싱 전략](/posts/spring-test-slice-context-caching/)에서 다룬 원칙을 그대로 적용했습니다.

```kotlin
// src/test/kotlin/com/namju/billing/support/BillingTestSupport.kt
fun assertLedgerMatchesLots(userId: String) {
    assertEquals(owned(userId), ledger.ledgerBalance(userId), "원장 잔액 != 로트 합계")
    ledger.lots(userId).forEach {
        val balance = count(
            """SELECT COALESCE(SUM(credit_amount - debit_amount), 0) FROM ledger_lines
               WHERE lot_id = ? AND account = 'USER_CREDIT'""", it.id,
        )
        assertEquals(it.held(), balance, "로트 ${it.id} 원장 불일치")
    }
}

fun <T> race(vararg tasks: () -> T): List<Result<T>> {
    val barrier = CyclicBarrier(tasks.size)
    val pool = Executors.newFixedThreadPool(tasks.size)
    try {
        return tasks.map { task -> pool.submit<Result<T>> { barrier.await(); runCatching(task) } }
            .map { it.get(60, TimeUnit.SECONDS) }
    } finally {
        pool.shutdown()
        assertTrue(pool.awaitTermination(10, TimeUnit.SECONDS))
    }
}
```

## 2. 요구사항(FR/NFR)과 28개 통합 테스트 전수 추적 매트릭스

검수의 첫 산출물은 요구사항(FR/NFR)과 자동화 테스트를 1:1로 묶는 추적 매트릭스입니다. 아래 8개 클래스, **28개 JUnit 5 테스트**가 `C1`~`C11`과 스케줄러 배선을 빠짐없이 검증합니다.

| ID | 구분 | 검수 항목 | 테스트 클래스 (수) | 결과 |
| :---: | :--- | :--- | :--- | :---: |
| **C1** | NFR-격리 | `@Transactional` vs `TransactionTemplate` HikariCP 점유 비교 | `C01ConnectionPoolTest` (1) | 통과 |
| **C2** | FR-복구 | Read Timeout → `UNKNOWN`, 멱등키 재시도·주문 조회 대사 | `C02C03PaymentTest` (2) | 통과 |
| **C3** | FR-보안 | 금액 위변조 차단(`PG 0회`), 10스레드 동시 승인 1건 획득 | `C02C03PaymentTest` (1) | 통과 |
| **C4** | FR-구독 | ShedLock, 락리스 4워커, 카드 거절 재청구, 플랜 변경 2종 | `C04SubscriptionTest` (5) | 통과 |
| **C5** | FR-웹훅 | HMAC·5분 리플레이, 3회 중복·역전·지연 503·동시 6건 | `C05WebhookTest` (4) | 통과 |
| **C6** | FR-원장 | 불균형 전표 거부, 차대 일치, DB 불변성 트리거 | `C06toC09LedgerTest` (1) | 통과 |
| **C7** | NFR-동시성 | 20스레드 `FOR UPDATE` 음수 방지 및 FEFO 소진 | `C06toC09LedgerTest` (1) | 통과 |
| **C8** | FR-리셋 | `HARD_RESET` vs `ROLLOVER_WITH_CAP(300)` 분기·멱등성 | `C06toC09LedgerTest` (1) | 통과 |
| **C9** | FR-환불 | 초과 환불 거부, 부분 취소 4줄 역분개, PG 거절 복구 | `C06toC09LedgerTest` (2) | 통과 |
| **C10** | NFR-경합 | 동시 `HOLD` 차단, `SETTLE` 반환, Sweeper, 리셋 70R 경합 | `C10HoldTest` (3) | 통과 |
| **C11** | NFR-구조 | Spring AOP 누수 vs `CreditMeteringTemplate` 방어 | `C11MeteringComparisonTest` (6) | 통과 |
| **배선** | NFR-배치 | `BillingScheduler` AOP 프록시 및 ShedLock 3건 등록 | `SchedulerWiringTest` (1) | 통과 |

## 3. 결제·장애·구독 검수 (C1~C5)

`C01ConnectionPoolTest`는 `pool=4, connection-timeout=400ms, pgDelay=500ms` 조건에서 8건 동시 승인 중 `HikariPoolMXBean.activeConnections`를 직접 샘플링합니다.

```kotlin
// src/test/kotlin/com/namju/billing/C01ConnectionPoolTest.kt
val pool = dataSource.unwrap(HikariDataSource::class.java).hikariPoolMXBean
val orderIds = List(8) { id("c1") }.onEach { confirm.createTopupOrder(it, "user-$it", 10_000, 1_000) }
val active = CompletableFuture.supplyAsync {
    while (FakeTossServer.confirmCalls() < 4) Thread.sleep(5)
    Thread.sleep(200) // PG 응답 대기 중 활성 커넥션 샘플링
    pool.activeConnections
}
val results = raceN(8) { call(orderIds[it], "pk-${orderIds[it]}") }
```

| 측정 항목 (`pool=4, timeout=400ms, pgDelay=500ms, 8 req`) | `@Transactional` 내부 | `TransactionTemplate` 분리 |
| :--- | :---: | :---: |
| 승인 성공 (`success`) | `4 / 8` | `8 / 8` |
| 풀 고갈 (`poolExhausted`) | `4` | `0` |
| PG 대기 중 활성 커넥션 (`activeDuringPg`) | `4` | `0` |
| 소요 시간 (`elapsedMs`) | `688 ms` | `563 ms` |

`@Transactional` 내부 호출은 4개 스레드가 풀을 100% 점유해 나머지 4건이 `CannotCreateTransactionException`으로 실패하지만, 트랜잭션을 분리하면 `activeDuringPg=0`으로 8건 모두 `563ms`에 완료됩니다.

`C2`~`C5`는 승인 원장·멱등키 캐시·지연/거절 플래그를 갖춘 `FakeTossServer`(`MockWebServer`)로 실측했습니다.

```text
[EXP-C1] pool=4 connTimeout=400ms pgDelay=500ms requests=8
[EXP-C1] @Transactional 내부 호출: success=4 poolExhausted=4 activeDuringPg=4 elapsedMs=688
[EXP-C1] TransactionTemplate 분리: success=8 poolExhausted=0 activeDuringPg=0 elapsedMs=563
[EXP-C2] 재시도: timeout->UNKNOWN httpCalls=2 idempotencyKeys=1 pgApprovals=1 local=DONE credits=1000
[EXP-C2] 대사(PG=DONE): pgApprovals=1 local=DONE credits=1000
[EXP-C2] 대사(PG=ABORTED): pgApprovals=0 local=FAILED credits=0
[EXP-C3] 금액 위변조(10000->100): pgCalls=0 local=READY
[EXP-C3] 동시 10스레드: confirmingAcquired=1 rejected=9 pgCalls=1 local=DONE credits=1000
[EXP-C4] ShedLock 동시 2실행자: acquired=1 skipped=1 pgApprovals=1
[EXP-C4] 락 없이 4워커 x 구독 5건: pgApprovals=5 duplicates=0 sampleOrderId=sub-3-c2-a0
[EXP-C4] 카드 거절 후 재청구: status=ACTIVE cycle=2 orderId=sub-8-c2-a1 credits=1300 (cap=300 이월)
[EXP-C4] BASIC(10000)->PRO(30000) 15/30일 즉시 리셋: charge=25000 credits=3000 nextBilling=2026-02-15T00:00:00Z
[EXP-C4] BASIC(10000)->PRO(30000) 15/30일 일할 계산: charge=10000 credits=1000 nextBilling=2026-01-31T00:00:00Z
[EXP-C5] 위조 서명=401 6분 경과=401 local=UNKNOWN
[EXP-C5] 다른 transmission-id 3회: outcomes=[APPLIED, DUPLICATE, DUPLICATE] grants=1 local=DONE credits=1000
[EXP-C5] DONE 이후 구 상태: event=IGNORED_STALE lookup=IGNORED_STALE local=DONE
[EXP-C5] 동시 6건: applied=1 duplicate=5 grants=1 credits=1000
```

- **`C2`·`C3`**: `1,500ms` 지연으로 `UNKNOWN`에 빠진 주문은 동일 멱등키 재시도·대사로 이중 지급 없이 수렴합니다. 금액 위변조(`10,000→100`)는 PG 호출 `0`회로 차단되고, 10스레드 동시 승인은 `1`건만 `CONFIRMING`을 획득합니다.
- **`C4`**: ShedLock 2실행자 배타 실행뿐 아니라, 락 없이 워커 4개가 구독 5건을 동시 청구해도 결정적 `orderId`(`sub-3-c2-a0`)로 중복이 `0`건입니다. 카드 거절 후 재청구(`sub-8-c2-a1`)와 15/30일 업그레이드(즉시 리셋 `25,000원` vs 일할 `10,000원`)도 정확히 일치했습니다.
- **`C5`**: 위조 서명·6분 경과 요청은 `401`, 다른 `transmission-id` 3회 중복과 동시 6건 전송은 원장 반영 `1`회로 방어됩니다. `DONE` 이후 구 상태는 `IGNORED_STALE`, PG 조회가 뒤처지면 `503`을 반환해 재전송을 유도합니다.

## 4. 원장·리셋·실시간 경합 검수 (C6~C10)

원장·크레딧 영역은 모든 테스트 끝에서 `SUM(debit) == SUM(credit)`과 로트 합계 일치를 강제합니다.

```text
[EXP-C6] 불균형 전표(100/99) 거부: CREDIT 불균형 전표: debit=100, credit=99
[EXP-C6] 충전1000·소비250·만료300·환불200 후: SUM(debit)=303049 SUM(credit)=303049 unbalancedEntries=0 ledger=550 lots=550
[EXP-C7] 20스레드 x 100: success=18 insufficient=2 fefo={PROMO=3, SUBSCRIPTION=5, TOPUP=10} remaining=0
[EXP-C8] HARD_RESET: expired=600 carried=0 planCredits=1000 topup=500
[EXP-C8] ROLLOVER_WITH_CAP(300): expired=300 carried=300 planCredits=1300 topup=500
[EXP-C9] 400 사용 후 전액 취소 거부: pgCancelCalls=0 lotRemaining=600
[EXP-C9] 6000원 부분 취소: status=DONE pgCancelCalls=1 lotRemaining=0 order=PARTIAL_CANCELED
[EXP-C9] 역분개 4줄: [[DEFERRED_REVENUE, KRW, 6000, 0], [PG_CASH, KRW, 0, 6000], [USER_CREDIT, CREDIT, 600, 0], [CREDIT_ISSUED, CREDIT, 0, 600]]
[EXP-C9] PG 취소 거절: status=FAILED code=NOT_CANCELABLE_PAYMENT remaining=1000 reserved=0 order=DONE
```

- **`C6`·`C7`**: 불균형 전표(`100/99`)는 즉시 롤백되고 `UPDATE`/`DELETE` SQL은 불변성 트리거가 차단합니다. 역순 삽입한 3종 로트에 20스레드가 동시 `100`씩 차감하면 `18`건 성공·`2`건 부족, `PROMO(3) → SUBSCRIPTION(5) → TOPUP(10)` FEFO 순서를 지킵니다.
- **`C8`·`C9`**: `HARD_RESET`(만료 `600`)과 `ROLLOVER_WITH_CAP(300)`(만료 `300`, 이월 `300`) 모두 충전 로트 `500`을 보존합니다. 400 사용 후 전액 취소는 PG 호출 `0`회로 막히고, 6,000원 부분 취소는 `KRW`/`CREDIT` 4줄 역분개를 남깁니다. PG 취소 거절 시 선점 `reserved`는 `0`으로 복구됩니다.

실시간 추론 과금(`C10`)에서 가장 까다로운 경합은 **`HOLD` 진행 중 `HARD_RESET`이 겹치는 순간**입니다. 리셋이 먼저 구 로트를 만료시켰을 때 뒤늦은 `SETTLE`/`RELEASE`가 차액을 구 로트에 되돌리면 만료 크레딧이 부활합니다. `C10HoldTest`는 라운드마다 0.5ms씩 교차 지연시켜 양쪽 순서를 모두 유도하는 70라운드 경합을 실행했습니다.

```kotlin
// src/test/kotlin/com/namju/billing/C10HoldTest.kt
private fun raceWithReset(rounds: Int, prepare: (String) -> CreditHold?, action: (String, CreditHold?) -> Unit, valid: (String) -> Boolean): RaceStats {
    val stats = RaceStats()
    repeat(rounds) { round ->
        val user = userWith(1_000)
        val hold = prepare(user)
        race<Any?>(
            { if (round % 2 == 0) Thread.sleep(0, 500_000); action(user, hold) },
            { if (round % 2 == 1) Thread.sleep(0, 500_000); hardReset(user) },
        ).forEach { it.getOrThrow() }
        // 원장 EXPIRE 기록으로 reset 선행 여부 판별 후 불변식 검증
        assertLedgerMatchesLots(user)
        val closedLotRevived = ledger.lots(user).any { it.isExpired(Instant.now()) && it.remaining > 0 }
        if (closedLotRevived || !valid(user)) stats.violations++
    }
    return stats
}
```

```text
[EXP-C10] 잔액 1000, 동시 HOLD 300 x 5: held=3 blocked=2 available=100 reserved=900
[EXP-C10] SETTLE 300->120: status=SETTLED returned=180 available=280
[EXP-C10] 고아 HOLD 500 Sweeper: swept=1 status=EXPIRED available=880
[EXP-C10] HARD_RESET 경합 정산 25R: violations=0 (reset 선행 13)
[EXP-C10] HARD_RESET 경합 해제 25R: violations=0 (reset 선행 13)
[EXP-C10] HARD_RESET 경합 신규 HOLD 20R: violations=0 (reset 선행 10)
```

정산 25R(리셋 선행 13), 해제 25R(리셋 선행 13), 신규 `HOLD` 20R(리셋 선행 10) 총 70라운드에서 위반은 **0건**이었습니다.

## 5. 과금 분리 방식 검수 — Spring AOP와 Kotlin Template-Callback 비교 (C11)

`C11MeteringComparisonTest`는 `@MeteredCredit` AOP 어노테이션과 `CreditMeteringTemplate`을 같은 조건에서 비교했습니다.

```kotlin
// src/test/kotlin/com/namju/billing/C11MeteringComparisonTest.kt
@Component
class AopChatService {
    @MeteredCredit(maxCredits = 100)
    fun innerGenerate(userId: String, requestId: String): Completion = Completion("answer", 25)

    fun outerGenerate(userId: String, requestId: String): Completion = this.innerGenerate(userId, requestId)

    @MeteredCredit(maxCredits = 100)
    fun stream(userId: String, requestId: String, gate: CountDownLatch): StreamHandle {
        val tokens = AtomicLong()
        return StreamHandle(tokens, CompletableFuture.runAsync { gate.await(10, TimeUnit.SECONDS); repeat(4) { tokens.addAndGet(10) } })
    }
}
```

```text
[EXP-C11] (1) AOP 외부 호출: creditsUsed=25 holds=1
[EXP-C11] (2) AOP Self-Invocation: actual=25 creditsUsed=0 holds=0 -> 누수
[EXP-C11] (3) AOP 비동기 반환: streamDone=false 시점에 hold=SETTLED, actualTokens=40 creditsUsed=0 -> 미반영
[EXP-C11] (4) Template 내부 호출: SETTLED(25) creditsUsed=25, 예외: RELEASED available=975
[EXP-C11] (5) wrapStream 완료: 도중=HOLDING 완료=SETTLED(40) onComplete=40 creditsUsed=40
[EXP-C11] (5) wrapStream 도중 오류: RELEASED tokensBeforeError=20 available=960
```

| 비교 항목 | Spring AOP (`@MeteredCredit`) | Kotlin Template-Callback (`CreditMeteringTemplate`) |
| :--- | :--- | :--- |
| 동기 외부 호출 | 정상 (`creditsUsed=25, holds=1`) | 정상 (`SETTLED(25), creditsUsed=25`) |
| 내부 호출 (`this.inner()`) | **프록시 우회 누수** (`actual=25, creditsUsed=0`) | 누수 없음 (`SETTLED(25)`) |
| 비동기·SSE 스트림 | **즉시 0원 조기 정산** (`streamDone=false`에 `SETTLED`) | `wrapStream`으로 완료 시 `SETTLED(40)` |
| 스트림 오류 / 조기 종료 | 별도 훅 없음 | 오류 시 `RELEASED(available=960)`, 조기 종료 시 `10` 정산 |
| 활성 DB 트랜잭션 차단 | 어노테이션 순서 실수 위험 | `HOLD` 진입 전 `IllegalStateException` 차단 |

**Spring AOP를 쓰지 말아야 할 기준**: 매출과 직결되는 과금 경계는 프록시 기반 AOP에 맡기면 안 됩니다. 같은 빈 내부로 메서드를 감싸는 단순 리팩토링만으로 무료 추론 구멍이 생기고, `SseEmitter`처럼 핸들을 즉시 반환하는 스트림은 토큰 생성 전에 `0` 크레딧으로 정산됩니다. 컴파일 타임에 경계가 드러나는 `executeWithHold` / `wrapStream` 템플릿-콜백을 표준으로 채택합니다.

## 6. 로컬 검수의 구조적 한계와 운영 배포 전 Go/No-Go 체크리스트

28개 테스트 통과가 곧 운영 배포 승인을 뜻하지는 않습니다. 로컬 스위트는 **H2(`MODE=PostgreSQL`) + `MockWebServer`** 기반이므로 아래 간극을 스테이징에서 반드시 메워야 합니다.

> **로컬 H2 + MockWebServer 검수의 구조적 한계**
> 1. **PostgreSQL 16 실엔진 차이**: H2 호환 모드는 실제 PostgreSQL 16의 MVCC 가시성, `SELECT ... FOR UPDATE` 경합 시 `lock_timeout` 대기, 네이티브 `BEFORE UPDATE OR DELETE` 불변성 트리거를 완전히 대체하지 못합니다. 스테이징 전 [Testcontainers `@ServiceConnection`으로 실제 PostgreSQL 16 컨테이너](/posts/testcontainers-service-connection/)에서 동일 스위트를 재검증해야 합니다.
> 2. **토스페이먼츠 실샌드박스 웹훅 헤더**: 실제 샌드박스·프로덕션에서 이벤트별 `tosspayments-webhook-signature` 제공 범위를 확인하고 `GET /v1/payments/{paymentKey}` 교차 조회를 병행해야 합니다.
> 3. **빌링키 암호화와 PG 콘솔 외부 취소**: 운영 DB 빌링키는 KMS/AES-GCM 암호화가 필수이며, 상점관리자 콘솔에서 직접 취소된 건은 기사용 크레딧 충돌 시 자동 차감 대신 수동 검토 큐로 분기해야 합니다.
{: .prompt-warning }

운영 배포 전 최종 Go/No-Go 체크리스트입니다.

- [ ] **PostgreSQL 16 실엔진 재검증**: Testcontainers 또는 스테이징 PostgreSQL 16에서 `C1`~`C11`, `lock_timeout`, 네이티브 불변성 트리거를 통과했는가?
- [ ] **토스페이먼츠 샌드박스 실연동**: `Idempotency-Key`, 빌링키 자동결제, 부분 취소, 실제 웹훅 서명과 `GET /v1/payments/{paymentKey}` 조회를 확인했는가?
- [ ] **풀·타임아웃 격리 부하 검증**: `RestClient` 타임아웃과 HikariCP 풀 크기 설정이 지연 주입 부하에서 커넥션 고갈을 막는가?
- [ ] **보안 및 배치 알람 배선**: 시크릿 키 환경 변수 주입, 빌링키 암호화(KMS/AES-GCM), 고아 `HOLD` Sweeper·미확정 대사 배치 실패 알람이 연결되었는가?
- [ ] **예외 정책 합의**: `HOLD` 초과 사용(`overage_amount`), PG 콘솔 외부 취소 수동 검토, 즉시 리셋 업그레이드 일할 공제 정책이 정산 팀과 합의되었는가?

## 7. 참고 자료

{% linkpreview "https://github.com/brettwooldridge/HikariCP" %}

{% linkpreview "https://docs.tosspayments.com/reference/error-codes" %}

{% linkpreview "https://docs.spring.io/spring-boot/docs/3.2.12/reference/html/io.html" %}
