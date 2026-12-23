---
title: "QA and multi-threaded verification for an AI payment system"
description: "Tracing AI payment FR/NFR requirements to 28 JUnit 5 integration tests covering HikariCP exhaustion, reset races, and Spring AOP billing leaks."
date: 2023-12-14 12:00:00 +0900
tags: [testing, concurrency, spring-boot, kotlin, database]
alt_url: /posts/ai-payment-system-qa-concurrency-failure-verification/
mermaid: true
---

> The costliest bugs in a payment system rarely show up in mock-based unit tests; they surface where connection pools, HTTP read timeouts, row locks, and Spring proxies collide. This post maps every FR/NFR of an AI payment system to 28 JUnit 5 integration tests (`C1`–`C11`), reviews the measured results, and closes with a pre-production Go/No-Go checklist.

> All numbers come from running `./gradlew test --rerun-tasks --info` on OpenJDK `21.0.12.1 LTS`, Kotlin `1.9.25`, Spring Boot `3.2.12`, Gradle `8.10.2`, H2 (`MODE=PostgreSQL`), HikariCP, ShedLock `5.16.0`, and OkHttp `MockWebServer` `4.12.0` (`BUILD SUCCESSFUL in 15s`, 28 passed, 0 failed, 0 skipped).
{: .prompt-info }

## 1. Why unit tests alone cannot verify a payment system

Unit tests with mocked repositories and mocked HTTP clients verify pure math and branching in milliseconds, but production billing outages almost never happen inside a single isolated method.

Calling a payment gateway inside `@Transactional` passes a mock unit test because there is no HikariCP pool and no real socket delay. The same blind spot hides `SELECT ... FOR UPDATE` ordering under concurrent deductions, races between an active `HOLD` and a monthly `HARD_RESET`, and Spring AOP self-invocation leaks. None of those fail until a real Spring context, transaction manager, connection pool, and worker threads run together.

I therefore centered the QA pyramid on **integration tests combining a stateful mock gateway (`FakeTossServer`), real Spring transactions and HikariCP pools, and a `CyclicBarrier` concurrency harness**. Pure unit tests stay scoped to deterministic calculators such as `PlanChangeCalculator`.

```mermaid
flowchart TD
    A["JUnit 5 + CyclicBarrier\n(Multi-threaded races)"] --> B["Spring Boot App\n(HikariCP · Tx · ShedLock · AOP)"]
    B --> C["H2 (MODE=PostgreSQL)\n(FOR UPDATE · Immutability triggers)"]
    B --> D["FakeTossServer\n(Delays · Idempotency · Declines)"]
    C --> E["Ledger & Lot Invariants\n(SUM debit == credit)"]
```

Most test classes inherit `BillingTestSupport` and share one Spring context. Only `C01ConnectionPoolTest` (pool size `4`) and `SchedulerWiringTest` (scheduling enabled) declare `@TestPropertySource` with separate H2 database URLs—following the context caching trade-offs I covered in [Spring test slices and context caching](/en/posts/spring-test-slice-context-caching/).

In `BillingTestSupport`, `race` parks every worker thread at a `CyclicBarrier` and releases them simultaneously to force real lock contention. After every test case, `assertLedgerMatchesLots` checks both user-wide totals and per-lot balances so even a single-credit drift fails the build immediately.

```kotlin
// src/test/kotlin/com/namju/billing/support/BillingTestSupport.kt
fun assertLedgerMatchesLots(userId: String) {
    assertEquals(owned(userId), ledger.ledgerBalance(userId), "Ledger balance != lot total")
    ledger.lots(userId).forEach {
        val balance = count(
            """SELECT COALESCE(SUM(credit_amount - debit_amount), 0) FROM ledger_lines
               WHERE lot_id = ? AND account = 'USER_CREDIT'""", it.id,
        )
        assertEquals(it.held(), balance, "Lot ${it.id} ledger mismatch")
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

## 2. Requirement-to-test traceability matrix across 28 integration tests

The first QA artifact is a 1:1 traceability matrix linking requirements (FR/NFR) to automated tests. Without an explicit map, late pre-release changes make regression scoping guesswork. Eight test classes (**28 JUnit 5 tests**) cover `C1`–`C11` and scheduler proxy wiring, running from scratch in 15 seconds via `./gradlew test --rerun-tasks --info`.

| ID | Category | Verification scope | Test class (count) | Status |
| :---: | :--- | :--- | :--- | :---: |
| **C1** | NFR-Isolation | HikariCP occupancy: `@Transactional` vs `TransactionTemplate` | `C01ConnectionPoolTest` (1) | Pass |
| **C2** | FR-Recovery | Read Timeout → `UNKNOWN`, idempotent retry & order reconciliation | `C02C03PaymentTest` (2) | Pass |
| **C3** | FR-Integrity | Tampered amount (`0` PG calls), 10-thread concurrent confirm (`1/10`) | `C02C03PaymentTest` (1) | Pass |
| **C4** | FR-Subscriptions | ShedLock, lockless 4-worker billing, decline retry, plan changes | `C04SubscriptionTest` (5) | Pass |
| **C5** | FR-Webhooks | HMAC & 5m replay, 3x duplicates, stale order, PG lag `503`, 6 concurrent | `C05WebhookTest` (4) | Pass |
| **C6** | FR-Ledger | Unbalanced entry rejection, debit/credit identity, DB triggers | `C06toC09LedgerTest` (1) | Pass |
| **C7** | NFR-Concurrency | 20-thread `FOR UPDATE` deduction with zero negatives & FEFO | `C06toC09LedgerTest` (1) | Pass |
| **C8** | FR-Reset | `HARD_RESET` vs `ROLLOVER_WITH_CAP(300)` & idempotent re-run | `C06toC09LedgerTest` (1) | Pass |
| **C9** | FR-Refunds | Over-refund block, 4-line partial reversal, PG decline rollback | `C06toC09LedgerTest` (2) | Pass |
| **C10** | NFR-Live Races | Concurrent `HOLD` cap, `SETTLE` refund, sweeper, 70R reset races | `C10HoldTest` (3) | Pass |
| **C11** | NFR-Metering | Spring AOP leaks vs `CreditMeteringTemplate` safeguards | `C11MeteringComparisonTest` (6) | Pass |
| **Wiring** | NFR-Scheduler | `BillingScheduler` AOP proxy & 3 ShedLock rows | `SchedulerWiringTest` (1) | Pass |

## 3. Verifying payments, timeouts, subscriptions, and webhooks (C1–C5)

`C01ConnectionPoolTest` runs 8 concurrent confirmation requests with `pool=4, connection-timeout=400ms, pgDelay=500ms` and samples `HikariPoolMXBean.activeConnections` while the gateway is waiting.

```kotlin
// src/test/kotlin/com/namju/billing/C01ConnectionPoolTest.kt
val pool = dataSource.unwrap(HikariDataSource::class.java).hikariPoolMXBean
val orderIds = List(8) { id("c1") }.onEach { confirm.createTopupOrder(it, "user-$it", 10_000, 1_000) }
val active = CompletableFuture.supplyAsync {
    while (FakeTossServer.confirmCalls() < 4) Thread.sleep(5)
    Thread.sleep(200) // Sample while all 4 PG calls are waiting
    pool.activeConnections
}
val results = raceN(8) { call(orderIds[it], "pk-${orderIds[it]}") }
```

| Metric (`pool=4, timeout=400ms, pgDelay=500ms, 8 req`) | Inside `@Transactional` | Separated via `TransactionTemplate` |
| :--- | :---: | :---: |
| Confirmed (`success`) | `4 / 8` | `8 / 8` |
| Pool exhaustion (`poolExhausted`) | `4` | `0` |
| Active DB connections during PG wait (`activeDuringPg`) | `4` | `0` |
| Elapsed (`elapsedMs`) | `688 ms` | `563 ms` |

Holding `@Transactional` across the HTTP call pins all 4 connections so 4 requests fail with `CannotCreateTransactionException`. Separating DB transitions with `TransactionTemplate` drops `activeDuringPg` to `0`, finishing all 8 requests in `563 ms`.

`C2`–`C5` run against `FakeTossServer` (`MockWebServer`) with an approval store, `Idempotency-Key` cache, and fault toggles (test stdout keeps the original Korean labels; every metric is explained in English):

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

- **`C2` & `C3`**: A `1,500 ms` delay against a `1 s` timeout leaves orders `UNKNOWN`; idempotent retries and order reconciliation converge without duplicate grants. Tampering (`10,000 → 100`) fails with `0` PG calls, and 10 concurrent confirms yield `1` winner and `9` rejections.
- **`C4`**: ShedLock admits `1` of `2` runners, and even with no lock, 4 workers billing 5 subscriptions produce `0` duplicates via deterministic `orderId`s (`sub-3-c2-a0`). Card decline recovery (`sub-8-c2-a1`, `1,300` credits with `cap=300`) and mid-cycle upgrades (`25,000` immediate reset vs `10,000` proration) match policy.
- **`C5`**: Forged HMAC signatures and 6-minute-old timestamps return `401`. Three deliveries with distinct `transmission-id` headers and 6 concurrent deliveries each grant credits once. Stale events after `DONE` return `IGNORED_STALE`; a lagging PG lookup returns `503` to trigger retry.

## 4. Verifying double-entry ledger, resets, refunds, and live races (C6–C10)

Every ledger test asserts `SUM(debit) == SUM(credit)` and exact parity between ledger balances and active credit lots.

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

- **`C6` & `C7`**: Unbalanced entries (`100/99`) roll back and direct `UPDATE`/`DELETE` SQL fails on DB triggers. Against reverse-inserted lots, 20 threads deducting `100` each yield `18` successes, `2` rejections, and strict `PROMO(3) → SUBSCRIPTION(5) → TOPUP(10)` FEFO ordering.
- **`C8` & `C9`**: Both `HARD_RESET` (`expired=600`) and `ROLLOVER_WITH_CAP(300)` (`expired=300, carried=300`) preserve `topup=500`. After spending `400`, a full cancel fails with `0` PG calls; a `6,000` KRW partial cancel posts a 4-line `KRW`/`CREDIT` reversal; a PG rejection restores `reserved=0`.

The hardest live race (`C10`) is an in-flight `HOLD` colliding with `HARD_RESET`. If the reset closes the old lot first, a late `SETTLE` or `RELEASE` must expire unused reservations instead of reviving the closed lot. `C10HoldTest` runs 70 rounds with an alternating `0.5 ms` stagger to trigger both orders.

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
        // Verify invariants regardless of which thread won the lock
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

Across 70 rounds (25 settle, 25 release, 20 new hold; `resetFirst` = 13, 13, 10), `violations` remained **0**. The harness determines which thread won the lock by inspecting `EXPIRE` ledger entries rather than trusting wall-clock timestamps, confirming that both orderings ran roughly half the time without reviving any closed lot.

## 5. Verifying metering boundaries with Spring AOP and Kotlin Template-Callback (C11)

`C11MeteringComparisonTest` compares `@MeteredCredit` (Spring AOP) against `CreditMeteringTemplate` under identical workloads.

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

| Criterion | Spring AOP (`@MeteredCredit`) | Kotlin Template-Callback (`CreditMeteringTemplate`) |
| :--- | :--- | :--- |
| External sync call | Charges (`creditsUsed=25, holds=1`) | Charges (`SETTLED(25), creditsUsed=25`) |
| Internal call (`this.inner()`) | **Proxy bypass leak** (`actual=25, creditsUsed=0`) | Explicit call, no leak (`SETTLED(25)`) |
| Async / SSE stream | **Premature 0-credit settle** (`streamDone=false`) | `wrapStream` settles on completion (`SETTLED(40)`) |
| Mid-stream error / early close | No lifecycle hook | Releases on error (`available=960`), settles `10` on early close |
| Active DB transaction guard | Ordering risk with `@Transactional` | Throws `IllegalStateException` before `HOLD` |

**When not to use Spring AOP:** Don't place revenue-critical metering behind a proxy. A routine refactor into a same-bean helper silently bypasses billing via self-invocation, and streaming endpoints (`SseEmitter`, `Flux`) return before tokens exist, settling `0` credits prematurely. Keep billing explicit at compile time with `executeWithHold` and `wrapStream`.

## 6. Limits of local verification and the pre-production Go/No-Go checklist

Passing 28 tests on **H2 (`MODE=PostgreSQL`) + `MockWebServer`** is fast feedback, not a production sign-off.

> **Structural limits of local H2 + MockWebServer QA**
> 1. **Real PostgreSQL 16 engine**: H2's compatibility mode doesn't fully match PostgreSQL 16 MVCC visibility, `SELECT ... FOR UPDATE` with `lock_timeout`, or native `BEFORE UPDATE OR DELETE` immutability triggers. Re-run the full suite against a real PostgreSQL 16 container using [Testcontainers and `@ServiceConnection`](/en/posts/testcontainers-service-connection/).
> 2. **Live Toss Payments webhook headers**: Confirm which sandbox/production events include `tosspayments-webhook-signature` and always cross-check with `GET /v1/payments/{paymentKey}`.
> 3. **Billing key encryption and console refunds**: Production requires KMS/AES-GCM encryption for stored billing keys and a manual review queue when merchant-console cancellations collide with already-spent credits.
{: .prompt-warning }

Pre-production Go/No-Go checklist:

- [ ] **PostgreSQL 16 engine run**: Pass `C1`–`C11` on real PostgreSQL 16 (Testcontainers or staging) with `lock_timeout` and native immutability triggers.
- [ ] **Toss Payments sandbox check**: Verify `Idempotency-Key` retries, billing-key charges, partial cancels, live webhook signatures, and `GET /v1/payments/{paymentKey}` cross-checks.
- [ ] **Pool & timeout load test**: Confirm `RestClient` timeouts and HikariCP sizing prevent pool exhaustion under injected gateway latency.
- [ ] **Secrets & batch alerts**: Confirm env/secret-manager injection, encrypted billing keys (KMS/AES-GCM), and failure alerts for the orphan `HOLD` sweeper and `UNKNOWN` reconciliation jobs.
- [ ] **Edge-case policy sign-off**: Confirm product and finance sign-off on `overage_amount` handling, console-refund manual review, and immediate-reset upgrade deductions.

## 7. References

{% linkpreview "https://github.com/brettwooldridge/HikariCP" %}

{% linkpreview "https://docs.tosspayments.com/reference/error-codes" %}

{% linkpreview "https://docs.spring.io/spring-boot/docs/3.2.12/reference/html/io.html" %}
