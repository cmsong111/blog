---
title: "AI credit double-entry ledger, resets, and Template metering"
description: "Build a unit-separated double-entry ledger, FOR UPDATE FEFO deduction, cycle resets, four-line refund reversals, and Template-Callback AI metering."
date: 2023-12-07 12:00:00 +0900
tags: [database, jpa, kotlin, concurrency, architecture]
alt_url: /posts/ai-credit-ledger-fefo-reset-metering-template-implementation/
mermaid: true
---

> A single mutable `credit_balance` column breaks down once an AI product mixes promotional credits, monthly grants, paid top-ups, partial refunds, and streaming metering. This post walks through a tested Kotlin and Spring Boot implementation of a unit-separated double-entry ledger, account-locked FEFO deduction, cycle resets, and `CreditMeteringTemplate` for `HOLD -> SETTLE / RELEASE` settlement.

> All excerpts and numbers below come from 28 passing JUnit 5 integration tests (`BUILD SUCCESSFUL`) on OpenJDK 21, Kotlin 1.9.25, Spring Boot 3.2.12, H2 (`MODE=PostgreSQL`), and OkHttp `MockWebServer` 4.12.0.
{: .prompt-info }

## 1. Implementing a unit-separated immutable double-entry ledger

When a user pays 10,000 KRW for 1,000 credits, two units move together: cash (`KRW`) flows in and a credit liability (`CREDIT`) is issued. Once 7-day promo grants, 30-day subscription grants, non-expiring top-ups, expirations, and partial refunds overlap, mutating `users.credit_balance` in place leaves no audit trail.

I implemented an append-only double-entry ledger that separates `KRW` and `CREDIT`. Each journal entry (`ledger_entries`) contains multiple lines (`ledger_lines`), and **within each unit (`KRW` and `CREDIT` separately), `SUM(debit)` must always equal `SUM(credit)`**. Six accounts cover the full lifecycle:

- `KRW`: `PG_CASH` (gateway cash receivable) and `DEFERRED_REVENUE` (unearned prepayment).
- `CREDIT`: `USER_CREDIT` (credit liability owed to the user, whose net credit balance equals lot `remaining + reserved`), `CREDIT_ISSUED`, `CREDIT_CONSUMED`, and `CREDIT_EXPIRED`.

`LedgerPoster` is the single write path. To enforce the `Propagation.MANDATORY` contract without proxy bypass, `post()` checks `TransactionSynchronizationManager.isActualTransactionActive()` directly.

```kotlin
// ledger/Ledger.kt
enum class LedgerUnit { KRW, CREDIT }

enum class LedgerAccount(val unit: LedgerUnit) {
    PG_CASH(LedgerUnit.KRW),
    DEFERRED_REVENUE(LedgerUnit.KRW),
    USER_CREDIT(LedgerUnit.CREDIT),
    CREDIT_ISSUED(LedgerUnit.CREDIT),
    CREDIT_CONSUMED(LedgerUnit.CREDIT),
    CREDIT_EXPIRED(LedgerUnit.CREDIT),
}

@Component
class LedgerPoster(private val jdbc: JdbcClient, private val clock: Clock) {
    fun post(idempotencyKey: String, type: String, lines: List<LedgerLine>): Long {
        if (lines.size < 2) throw UnbalancedLedgerException("An entry requires at least 2 lines")
        if (lines.any { it.debit < 0 || it.credit < 0 || (it.debit > 0) == (it.credit > 0) }) {
            throw UnbalancedLedgerException("Each line must have a positive debit or credit, not both")
        }
        lines.groupBy { it.account.unit }.forEach { (unit, group) ->
            val debit = group.sumOf { it.debit }
            val credit = group.sumOf { it.credit }
            if (debit != credit) throw UnbalancedLedgerException("Unbalanced $unit entry: debit=$debit, credit=$credit")
        }
        check(TransactionSynchronizationManager.isActualTransactionActive()) {
            "Ledger posting requires an active transaction"
        }

        val key = GeneratedKeyHolder()
        jdbc.sql("INSERT INTO ledger_entries (idempotency_key, type, created_at) VALUES (?, ?, ?)")
            .params(idempotencyKey, type, clock.now().toDb())
            .update(key, "id")
        val entryId = key.key!!.toLong()
        lines.forEach {
            jdbc.sql(
                """INSERT INTO ledger_lines (entry_id, account, unit, user_id, lot_id, debit_amount, credit_amount)
                   VALUES (:entry, :account, :unit, :user, :lot, :debit, :credit)""",
            )
                .param("entry", entryId).param("account", it.account.name).param("unit", it.account.unit.name)
                .param("user", it.userId).param("lot", it.lotId)
                .param("debit", it.debit).param("credit", it.credit)
                .update()
        }
        return entryId
    }
}

class ImmutableLedgerTrigger : Trigger {
    override fun fire(conn: Connection, oldRow: Array<out Any?>?, newRow: Array<out Any?>?) {
        throw SQLException("Ledger is append-only. Use a reversing entry for corrections.")
    }
}
```

In `schema.sql`, `ledger_lines` enforces a single-sided positive `CHECK` constraint, and `BEFORE UPDATE, DELETE` triggers block mutations on both tables. Corrections always happen through reversing entries.

In the integration test, an unbalanced 100/99 entry threw `UnbalancedLedgerException`, a combined flow (top-up 1,000, consume 250, expire 300, refund 200) stayed balanced with zero drift, and direct `UPDATE`/`DELETE` queries threw `DataAccessException` (test stdout keeps the original Korean labels; every metric is explained in English):

```text
[EXP-C6] 불균형 전표(100/99) 거부: CREDIT 불균형 전표: debit=100, credit=99
[EXP-C6] 충전1000·소비250·만료300·환불200 후: SUM(debit)=303049 SUM(credit)=303049 unbalancedEntries=0 ledger=550 lots=550
```

## 2. Account-row locking and FEFO credit lot deduction

Scanning `ledger_lines` on every request doesn't scale, so `credit_lots` tracks per-source balances in the same transaction as the ledger. Locking `credit_lots` rows directly risks deadlocks when concurrent transactions lock different lot subsets. As covered in [Transaction isolation levels and MVCC](/en/posts/transaction-isolation-level-mvcc/) and [Diagnosing InnoDB row-lock and gap-lock deadlocks](/en/posts/row-lock-gap-lock-deadlock-diagnosis/), multi-row writes stay deadlock-free only when lock order is fixed.

I placed a one-row-per-user `credit_accounts` table in front as the parent lock key. **Every mutation acquires `SELECT ... FOR UPDATE` on `credit_accounts` first**, and reads `clock.now()` **after** the lock is granted so a waiting thread never evaluates expiration against a stale timestamp from before a `HARD_RESET`.

```mermaid
flowchart TD
    A["Incoming credit request"] --> B["Lock credit_accounts FOR UPDATE"]
    B --> C["Read clock.now and sort lots FEFO"]
    C --> D{"Available >= requested"}
    D -->|"No"| E["Throw InsufficientCreditException"]
    D -->|"Yes"| F["Deduct lots and post CONSUME"]
```

`CreditLedgerService` sorts lots by `ORDER BY expires_at ASC NULLS LAST, id ASC`, draining `PROMO` before `SUBSCRIPTION` and non-expiring `TOPUP` lots (FEFO). When a user's first credit event arrives before a row exists in `credit_accounts`, `withAccountLock` inserts the parent row with `ON CONFLICT DO NOTHING` and immediately re-runs `SELECT ... FOR UPDATE`, so concurrent first-time grants still serialize cleanly on the winning row.

```kotlin
// ledger/CreditLedgerService.kt
fun <T> withAccountLock(userId: String, block: (now: Instant) -> T): T = tx.inTx {
    if (!lockAccount(userId)) {
        try {
            jdbc.sql("INSERT INTO credit_accounts (user_id) VALUES (?) ON CONFLICT DO NOTHING")
                .param(userId).update()
        } catch (_: DuplicateKeyException) {
            // Lost the insert race; lock the winner's row below.
        }
        check(lockAccount(userId)) { "Failed to lock account: $userId" }
    }
    block(clock.now())
}

private fun lockAccount(userId: String): Boolean =
    jdbc.sql("SELECT user_id FROM credit_accounts WHERE user_id = ? FOR UPDATE")
        .param(userId).query(String::class.java).optional().isPresent

fun consume(userId: String, amount: Long, refKey: String): List<LotSlice> = withAccountLock(userId) { now ->
    val slices = selectFefo(userId, amount, now)
    slices.forEach { adjust(it.lot.id, remaining = -it.amount) }
    postConsumption(userId, slices.map { it.lot.id to it.amount }, "consume:$refKey")
    slices
}

private fun selectFefo(userId: String, amount: Long, now: Instant): List<LotSlice> {
    require(amount > 0) { "Amount must be positive" }
    val usable = lots(userId).filter { it.remaining > 0 && !it.isExpired(now) }
    val available = usable.sumOf { it.remaining }
    if (available < amount) throw InsufficientCreditException(userId, amount, available)
    var left = amount
    return buildList {
        for (lot in usable) {
            if (left == 0L) break
            val take = minOf(left, lot.remaining)
            add(LotSlice(lot, take))
            left -= take
        }
    }
}
```

Inserting `TOPUP` (1,000), `SUBSCRIPTION` (500, 30d), and `PROMO` (300, 7d) in reverse expiration order and launching 20 threads of 100-credit deductions yielded 18 successes, 2 `InsufficientCreditException` rejections, strict FEFO order, and zero deadlocks:

```text
[EXP-C7] 20스레드 x 100: success=18 insufficient=2 fefo={PROMO=3, SUBSCRIPTION=5, TOPUP=10} remaining=0
```

## 3. Hard reset, rollover with cap, and four-line partial refund reversals

Subscription renewals typically use **hard reset (`HARD_RESET`)** or **banked rollover (`ROLLOVER_WITH_CAP`)**. Neither policy touches `TOPUP`/`PROMO` lots or active `reserved` credits. Switching between them is a sealed `CreditResetPolicy` strategy on the same schema:

```kotlin
// ledger/CreditLedgerService.kt
sealed interface CreditResetPolicy {
    data object HardReset : CreditResetPolicy
    data class RolloverWithCap(val cap: Long) : CreditResetPolicy {
        init { require(cap >= 0) }
    }
}

fun reset(
    userId: String,
    policy: CreditResetPolicy,
    monthlyGrant: Long,
    newExpiresAt: Instant,
    refKey: String,
    source: PaymentSource? = null,
): ResetResult = withAccountLock(userId) { now ->
    if (poster.exists("grant:$refKey")) return@withAccountLock ResetResult(0, 0, 0)
    val cycleLots = lots(userId).filter { it.type == CreditLotType.SUBSCRIPTION || it.type == CreditLotType.BANKED }
    var carryLeft = when (policy) {
        CreditResetPolicy.HardReset -> 0L
        is CreditResetPolicy.RolloverWithCap ->
            minOf(policy.cap, cycleLots.filterNot { it.isExpired(now) }.sumOf { it.remaining })
    }
    val carried = carryLeft
    val bankedLotId = if (carried > 0) insertLot(userId, CreditLotType.BANKED, carried, newExpiresAt, null) else null
    var expired = 0L
    cycleLots.forEach { lot ->
        val carry = if (lot.isExpired(now)) 0 else minOf(carryLeft, lot.remaining)
        if (carry > 0) {
            carryLeft -= carry
            adjust(lot.id, remaining = -carry)
            poster.post(
                "rollover:$refKey:${lot.id}", "ROLLOVER",
                listOf(
                    LedgerLine(LedgerAccount.USER_CREDIT, userId, debit = carry, lotId = lot.id),
                    LedgerLine(LedgerAccount.USER_CREDIT, userId, credit = carry, lotId = bankedLotId),
                ),
            )
        }
        val rest = lot.copy(remaining = lot.remaining - carry)
        if (rest.remaining > 0) {
            expireRemaining(rest)
            expired += rest.remaining
        }
        if (policy == CreditResetPolicy.HardReset && !lot.isExpired(now)) close(lot.id, now)
    }
    doGrant(userId, CreditLotType.SUBSCRIPTION, monthlyGrant, newExpiresAt, refKey, source)
    ResetResult(expired, carried, monthlyGrant)
}
```

With 600 remaining subscription credits, 500 `TOPUP` credits, a 1,000 monthly grant, and `cap = 300`, both policies matched expectations and ignored duplicate `refKey` calls:

```text
[EXP-C8] HARD_RESET: expired=600 carried=0 planCredits=1000 topup=500
[EXP-C8] ROLLOVER_WITH_CAP(300): expired=300 carried=300 planCredits=1300 topup=500
```

Refunds call Toss Payments (`POST /v1/payments/{paymentKey}/cancel`), so `CreditRefundService` splits them into three steps:

1. `prepare`: Under `withAccountLock`, compute credit clawback using cumulative `Math.ceilDiv` to avoid rounding drift across multiple partial cancels, reserve credits from `remaining`, and commit `credit_refunds(PENDING)`.
2. `execute`: Call `toss.cancel(...)` outside any DB transaction with a dedicated `Idempotency-Key`.
3. `finish`: Restore reserved credits on definitive gateway rejection (`FAILED`), keep them reserved in `UNKNOWN` on ambiguous failures for idempotent retry, or post a **four-line reversing entry** via `reverseReserved` on success.

```kotlin
// ledger/CreditRefundService.kt & CreditLedgerService.kt (excerpt)
private fun execute(refund: Refund, isRetry: Boolean = false): RefundResult {
    try {
        toss.cancel(refund.paymentKey, refund.reason, refund.cancelAmount, refund.idempotencyKey)
    } catch (e: TossApiException) {
        if (!e.definitive || isRetry) return markUnknown(refund, e.code)
        return finish(refund, RefundStatus.FAILED, e.code) { now ->
            ledger.returnReserved(refund.lotId, refund.credits, now)
        }
    } catch (e: TossAmbiguousException) {
        return markUnknown(refund, "PG_NO_RESPONSE")
    }
    return finish(refund, RefundStatus.DONE, null) {
        ledger.reverseReserved(refund.userId, refund.lotId, refund.credits, refund.cancelAmount, refund.id.toString())
        val fullyCanceled = completedRefundAmount(refund.orderId) == orders.findByOrderId(refund.orderId)!!.amount
        completion.transition(
            refund.orderId,
            if (fullyCanceled) PaymentOrderStatus.CANCELED else PaymentOrderStatus.PARTIAL_CANCELED,
        )
    }
}

fun reverseReserved(userId: String, lotId: Long, credits: Long, amountKrw: Long, refKey: String): Long {
    adjust(lotId, reserved = -credits)
    return poster.post(
        "refund:$refKey", "REFUND",
        listOf(
            LedgerLine(LedgerAccount.DEFERRED_REVENUE, userId, debit = amountKrw),
            LedgerLine(LedgerAccount.PG_CASH, userId, credit = amountKrw),
            LedgerLine(LedgerAccount.USER_CREDIT, userId, debit = credits, lotId = lotId),
            LedgerLine(LedgerAccount.CREDIT_ISSUED, userId, credit = credits),
        ),
    )
}
```

After topping up 10,000 KRW (1,000 credits) and spending 400, the test verified full-cancel rejection, 6,000 KRW four-line reversal, and reserved credit restoration on gateway rejection:

```text
[EXP-C9] 400 사용 후 전액 취소 거부: pgCancelCalls=0 lotRemaining=600
[EXP-C9] 6000원 부분 취소: status=DONE pgCancelCalls=1 lotRemaining=0 order=PARTIAL_CANCELED
[EXP-C9] 역분개 4줄: [[DEFERRED_REVENUE, KRW, 6000, 0], [PG_CASH, KRW, 0, 6000], [USER_CREDIT, CREDIT, 600, 0], [CREDIT_ISSUED, CREDIT, 0, 600]]
[EXP-C9] PG 취소 거절: status=FAILED code=NOT_CANCELABLE_PAYMENT remaining=1000 reserved=0 order=DONE
```

## 4. Real-time AI metering with Hold-Settle-Release and reset race safety

LLM inference hides the final token count until generation finishes. Post-charging allows concurrent double-spending, while holding a DB transaction across a long stream exhausts the pool. `AiCreditMeteringService` separates metering into `HOLDING -> SETTLED | RELEASED | EXPIRED`:

- `hold`: Reserves `maxCredits` in FEFO order under `withAccountLock` and records per-lot rows in `credit_hold_allocations`. Reusing a `requestId` throws `DuplicateHoldException`.
- `settle`: Posts `CONSUME` for actual usage and returns unused credits to their source lots. If `actualCredits > hold.held` because the upfront estimate was too low, you cannot undo tokens the model has already streamed back to the user. Billing is therefore capped at `hold.held`, and the unbilled delta is recorded in `overage_amount` with a warning log so you can tune your estimation formula.
- `release` / `sweepExpiredHolds`: Errors release immediately; a scheduled sweeper reclaims orphaned holds where `expires_at <= now` as `EXPIRED`.

```kotlin
// metering/AiCreditMeteringService.kt (excerpt)
fun settle(holdId: Long, actualCredits: Long): CreditHold {
    require(actualCredits >= 0) { "Actual credits cannot be negative" }
    return transition(holdId, "settle", HoldStatus.SETTLED) { hold, allocations, now ->
        val charge = minOf(actualCredits, hold.held)
        val overage = actualCredits - charge
        if (overage > 0) log.warn("HOLD overage hold={} overage={}", holdId, overage)
        var left = charge
        val consumed = mutableListOf<Pair<Long, Long>>()
        allocations.forEach { (lotId, amount) ->
            val used = minOf(left, amount)
            left -= used
            if (used > 0) consumed += lotId to used
            if (amount > used) ledger.returnReserved(lotId, amount - used, now)
        }
        if (consumed.isNotEmpty()) ledger.consumeReserved(hold.userId, consumed, "hold:$holdId")
        jdbc.sql("UPDATE credit_holds SET settled_amount = ?, overage_amount = ? WHERE id = ?")
            .params(charge, overage, holdId).update()
    }
}

fun sweepExpiredHolds(): Int =
    jdbc.sql("SELECT id FROM credit_holds WHERE status = 'HOLDING' AND expires_at <= ? ORDER BY id")
        .param(clock.now().toDb()).query(Long::class.java).list().filterNotNull()
        .count { id ->
            runCatching { close(id, "sweep", HoldStatus.EXPIRED) }
                .onFailure { log.info("Skipped hold sweep hold={}: {}", id, it.message) }.isSuccess
        }
```

The subtle edge case is **`HARD_RESET` racing with an in-flight `HOLD`**. Because `reset()` closes old lots via `close(lot.id, now)` without touching `reserved`, `returnReserved()` checks `lot.isExpired(now)` immediately after returning unused credits and expires them on the spot—preventing old-cycle credits from reviving in the new cycle.

```kotlin
// ledger/CreditLedgerService.kt
fun returnReserved(lotId: Long, amount: Long, now: Instant) {
    adjust(lotId, remaining = amount, reserved = -amount)
    val lot = lot(lotId)
    if (lot.isExpired(now)) expireRemaining(lot)
}
```

Concurrent holds, settlement, orphan sweeping, and 70 race rounds against `HARD_RESET` all completed with zero violations:

```text
[EXP-C10] 잔액 1000, 동시 HOLD 300 x 5: held=3 blocked=2 available=100 reserved=900
[EXP-C10] SETTLE 300->120: status=SETTLED returned=180 available=280
[EXP-C10] 고아 HOLD 500 Sweeper: swept=1 status=EXPIRED available=880
[EXP-C10] HARD_RESET 경합 정산 25R: violations=0 (reset 선행 13)
[EXP-C10] HARD_RESET 경합 해제 25R: violations=0 (reset 선행 13)
[EXP-C10] HARD_RESET 경합 신규 HOLD 20R: violations=0 (reset 선행 10)
```

## 5. Comparing CreditMeteringTemplate against Spring AOP

To keep billing boilerplate out of AI services, I compared a Spring AOP annotation (`MeteredCreditAspect`) against a Kotlin Template-Callback helper (`CreditMeteringTemplate`).

```kotlin
// metering/MeteredCreditAspect.kt (comparison only)
@Aspect
@Component
class MeteredCreditAspect(private val metering: AiCreditMeteringService) {
    @Around("@annotation(metered)")
    fun meter(joinPoint: ProceedingJoinPoint, metered: MeteredCredit): Any? {
        val hold = metering.hold(joinPoint.args[0] as String, joinPoint.args[1] as String, metered.maxCredits)
        val usage = try {
            joinPoint.proceed() as CreditUsage
        } catch (e: Throwable) {
            metering.releaseSuppressing(hold.id, e)
            throw e
        }
        metering.settle(hold.id, usage.creditsUsed) // Runs immediately on method return
        return usage
    }
}
```

Spring AOP fails in three structural ways here:

1. **Self-invocation leak**: Calling `this.innerGenerate()` inside the same bean skips the proxy, running with zero holds and zero charges.
2. **Streaming lifecycle mismatch**: Returning a handle (`SseEmitter`, `Flux`, `Iterator`) triggers `settle()` immediately while `streamDone` is still `false`, billing 0 credits even when 40 tokens arrive later.
3. **Weak boundaries**: Relying on `args[0] as String` is brittle, and AOP doesn't stop callers from invoking an LLM inside an open `@Transactional` block.

`CreditMeteringTemplate` removes proxy indirection completely and guards both `executeWithHold` and `wrapStream` with `requireNoTransaction()` before creating a hold.

```kotlin
// metering/CreditMeteringTemplate.kt
@Component
class CreditMeteringTemplate(private val metering: AiCreditMeteringService) {

    fun <T> executeWithHold(
        userId: String,
        requestId: String,
        maxCredits: Long,
        action: () -> T,
        actualCost: (T) -> Long,
    ): T {
        requireNoTransaction()
        val hold = metering.hold(userId, requestId, maxCredits)
        val (result, cost) = releasingOnError(hold.id) {
            val result = action()
            result to actualCost(result).also { require(it >= 0) { "Usage cannot be negative" } }
        }
        // Keep the HOLD for investigation if settle() itself fails.
        metering.settle(hold.id, cost)
        return result
    }

    fun <T> wrapStream(
        userId: String,
        requestId: String,
        maxCredits: Long,
        streamFactory: () -> Iterator<T>,
        onToken: (T) -> Long,
        onComplete: (Long) -> Unit = {},
    ): MeteredStream<T> {
        requireNoTransaction()
        val hold = metering.hold(userId, requestId, maxCredits)
        val source = releasingOnError(hold.id, streamFactory)
        return MeteredStream(source, hold.id, metering, onToken, onComplete)
    }

    private fun requireNoTransaction() = check(!TransactionSynchronizationManager.isActualTransactionActive()) {
        "Invoke outside a DB transaction so AI latency does not hold a connection"
    }
}
```

`MeteredStream` implements `Iterator<T>` and `AutoCloseable`: `next()` accumulates `onToken`, reaching `hasNext() == false` settles the accumulated total, and any exception thrown mid-stream calls `releaseSuppressing` so the original error is never masked. If the caller disconnects early and exits a `use { }` block, `close()` settles whatever tokens were already generated because the upstream LLM cost has already been incurred. In the comparison suite, consuming one 10-credit chunk and closing early settled exactly `10` credits.

```text
[EXP-C11] (1) AOP 외부 호출: creditsUsed=25 holds=1
[EXP-C11] (2) AOP Self-Invocation: actual=25 creditsUsed=0 holds=0 -> 누수
[EXP-C11] (3) AOP 비동기 반환: streamDone=false 시점에 hold=SETTLED, actualTokens=40 creditsUsed=0 -> 미반영
[EXP-C11] (4) Template 내부 호출: SETTLED(25) creditsUsed=25, 예외: RELEASED available=975
[EXP-C11] (5) wrapStream 완료: 도중=HOLDING 완료=SETTLED(40) onComplete=40 creditsUsed=40
[EXP-C11] (5) wrapStream 도중 오류: RELEASED tokensBeforeError=20 available=960
```

## 6. Architecture trade-offs and when to skip this pattern

This implementation pairs **DB pessimistic locking (`FOR UPDATE`) with a synchronous ledger**. Very high-throughput platforms often compare it with Redis Lua reservations plus an asynchronous Outbox ledger.

| Dimension | DB `FOR UPDATE` + synchronous ledger | Redis Lua reserve + Outbox async ledger |
| :--- | :--- | :--- |
| Consistency | Strong (lots and ledger in one tx) | Eventual (Redis-DB reconciliation required) |
| Latency | A few ms per DB round-trip (per user) | Sub-millisecond Redis round-trip |
| Single-account TPS | Tens to hundreds of TPS | Thousands of TPS |
| Operational complexity | Low (single DB backup/recovery) | High (failover rebuild, duplicate guards) |
| Best fit | AI SaaS with a few concurrent calls per user | High-TPS API gateways |

You can skip double-entry accounting and Hold-Settle altogether when:

- **Fixed-price single-shot APIs with no partial refunds**: Conditional `UPDATE ... WHERE balance >= :cost` plus a usage log is simpler.
- **Postpaid monthly B2B invoicing**: Idempotent `usage_events` ingestion is enough when you don't block at zero balance.
- **Pre-monetization MVPs**: Without real payments and refunds, six ledger accounts and four-line reversals add unnecessary overhead.

## 7. Production caveats and rollout checklist

Before running this on PostgreSQL 16 in production, address three operational details.

> **Production migration warnings**
> 1. **Port the H2 trigger to PostgreSQL**: Replace `ImmutableLedgerTrigger` with a PL/pgSQL `BEFORE UPDATE OR DELETE` trigger function on `ledger_entries` and `ledger_lines` that calls `RAISE EXCEPTION`.
> 2. **Set `lock_timeout`**: Unbounded `credit_accounts FOR UPDATE` waits can stall the connection pool. Set `SET LOCAL lock_timeout = '2s'` and fail fast with `429` or `503`.
> 3. **Keep `HOLD_TTL > LLM ReadTimeout`**: `DEFAULT_TTL` must exceed the maximum streaming timeout with margin, or the sweeper will expire active streams and cause `settle()` to throw `IllegalHoldStateException`.
{: .prompt-warning }

Pre-launch checklist:

- [ ] Both `ledger_entries` and `ledger_lines` have PostgreSQL `BEFORE UPDATE OR DELETE` immutability triggers and per-unit balance checks.
- [ ] Every credit mutation acquires `credit_accounts FOR UPDATE` first and reads `clock.now()` after acquiring the lock.
- [ ] `CreditMeteringTemplate` rejects active DB transactions via `requireNoTransaction()`.
- [ ] Alerts trigger when `credit_holds.overage_amount > 0` so you can calibrate `maxCredits` estimates.
- [ ] `sweepExpiredHolds()` and `credit_refunds(UNKNOWN)` retries run under a distributed lock (such as ShedLock) with `HOLD_TTL > LLM ReadTimeout`.

### References

{% linkpreview "https://www.postgresql.org/docs/16/explicit-locking.html" %}

{% linkpreview "https://docs.tosspayments.com/guides/v2/cancel-payment" %}

{% linkpreview "https://docs.spring.io/spring-framework/reference/data-access/transaction/programmatic.html" %}
