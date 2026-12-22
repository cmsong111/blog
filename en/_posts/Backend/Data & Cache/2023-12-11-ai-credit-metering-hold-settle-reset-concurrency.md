---
title: "AI credit hold-settle metering and reset concurrency control"
description: "Implement Hold-Settle-Release credit metering for streaming LLM calls with orphan hold sweeping and pessimistic locking against concurrent monthly resets."
date: 2023-12-11 12:00:00 +0900
tags: [concurrency, database, kotlin, spring-boot, architecture]
alt_url: /posts/ai-credit-metering-hold-settle-reset-concurrency/
mermaid: true
---

> Streaming LLM calls don't reveal their final token count until generation finishes, so simple balance deduction either leaks negative balances under concurrency or locks credits permanently on crashes. This post walks through a `HOLD -> SETTLE / RELEASE` state machine, per-user account locking, orphan hold sweeping, and concurrency control against monthly `HARD_RESET` jobs, backed by multi-threaded test runs.

> All code snippets and concurrency tests in this post ran on OpenJDK `21.0.12.1 LTS`, Kotlin `1.9.25`, Spring Boot `3.2.12`, Gradle `8.10.2`, H2 (`MODE=PostgreSQL`), HikariCP, and ShedLock `5.16.0`.
{: .prompt-info }

## 1. Why post-deduction and upfront charging break for streaming AI

Most SaaS features know their exact cost before execution starts. If generating an image costs 10 credits, you check the balance inside a transaction and deduct 10 credits right away. Streaming LLM inference works differently. You can tokenize the input prompt ahead of time, but output tokens keep streaming until the model emits a stop sequence or hits `max_tokens`.

Because of that unknown ceiling, the two simplest billing designs fail quickly in production. **Post-deduction** checks whether the user has a positive balance before calling the model, then deducts the actual token cost after the stream ends. If a user with 100 credits fires five concurrent requests that each cost up to 60 credits, all five pass the initial check. Seconds later, the model bills you for all five responses while the user's balance drops below zero.

**Upfront charging** takes the opposite shortcut: it posts the worst-case cost straight to the ledger before calling the model. That stops over-spending, but every short reply forces a reversing refund entry to return the difference. Timeouts and server crashes pile up even more cancellation entries, turning the ledger into a noisy mix of usage and refund noise.

Here is how the three approaches compare:

| Dimension | Post-deduction | Upfront charge | Hold-Settle-Release |
| :--- | :--- | :--- | :--- |
| **Prevents concurrent overdraft** | No (race creates negative balances) | Yes | Yes (reserves worst-case ceiling from available balance) |
| **Actual usage accuracy** | Exact | Overcharges or requires refund entries per request | Exact (books only actual usage, returns remainder immediately) |
| **Crash and error recovery** | Nothing to unwind | Requires refund reversal entries | `RELEASE` or expiry sweep unwinds without ledger noise |
| **Implementation complexity** | Low | Medium | High (hold table, expiry sweeper, reset race handling) |
| **Best fit** | Post-paid contracts, internal tools | Fixed-price calls (image generation, embeddings) | Prepaid credit billing for streaming LLM inference |

For prepaid streaming AI products, the **Hold-Settle-Release** pattern—modeled after card authorization and capture—hits the right balance. Before calling the model, you place a `HOLD` for the worst-case cost derived from `max_tokens`. When the stream finishes, `SETTLE` books only the real token usage to the ledger and frees the unused portion immediately. If the model call fails or the client cancels, `RELEASE` returns the entire hold. If a worker dies mid-stream, an expiry sweeper reclaims the orphaned hold after its TTL passes.

## 2. State machine and schema for Hold-Settle-Release

Every hold follows a strict one-way state machine. A hold starts in `HOLDING` and moves to exactly one terminal state: `SETTLED`, `RELEASED`, or `EXPIRED`. Once it reaches a terminal state, no subsequent request can reopen or overwrite it.

```mermaid
flowchart TD
    REQ["Inference request (max_tokens ceiling)"] --> HOLD["HOLDING (reserve from available)"]
    HOLD -->|"Stream completes"| SETTLE["SETTLED (book usage + return diff)"]
    HOLD -->|"Error or cancel"| RELEASE["RELEASED (return full reserve)"]
    HOLD -->|"Past TTL sweep"| EXPIRE["EXPIRED (reclaim orphan hold)"]
```

In the relational schema, two design choices keep accounting clean. First, each credit lot tracks `remaining_amount` and `reserved_amount` separately, so spendable balance is always `available = remaining_amount - reserved_amount`. Second, `credit_hold_allocations` records the exact amount reserved from each lot. When a user holds a mix of promotional, subscription, and top-up lots consumed in FEFO (First-Expired, First-Out) order, a single `HOLD` can span multiple lots. Recording lot-level allocations ensures `SETTLE` and `RELEASE` return unused credits to the exact lots they came from.

Below is the core DDL from `schema.sql`:

```sql
-- src/main/resources/schema.sql (core excerpt)
-- Per-user mutex row: locking lots alone cannot see lots inserted while waiting (phantoms).
CREATE TABLE IF NOT EXISTS credit_accounts (
    user_id BIGINT PRIMARY KEY
);

CREATE TABLE IF NOT EXISTS credit_lots (
    id                 BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
    user_id            BIGINT      NOT NULL,
    lot_type           VARCHAR(20) NOT NULL,
    initial_amount     BIGINT      NOT NULL CHECK (initial_amount > 0),
    remaining_amount   BIGINT      NOT NULL CHECK (remaining_amount >= 0),
    reserved_amount    BIGINT      NOT NULL CHECK (reserved_amount >= 0),
    paid_krw           BIGINT      NOT NULL CHECK (paid_krw >= 0),
    expires_at         TIMESTAMP(6) WITH TIME ZONE,
    source_payment_key VARCHAR(200),
    created_at         TIMESTAMP(6) WITH TIME ZONE NOT NULL,
    CHECK (reserved_amount <= remaining_amount),
    CHECK (remaining_amount <= initial_amount)
);
CREATE INDEX IF NOT EXISTS ix_credit_lots_fefo ON credit_lots (user_id, expires_at, id);

CREATE TABLE IF NOT EXISTS credit_holds (
    id              BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
    user_id         BIGINT       NOT NULL,
    request_id      VARCHAR(100) NOT NULL,
    status          VARCHAR(20)  NOT NULL,
    reserved_amount BIGINT       NOT NULL CHECK (reserved_amount > 0),
    actual_amount   BIGINT CHECK (actual_amount >= 0),
    expires_at      TIMESTAMP(6) WITH TIME ZONE NOT NULL,
    created_at      TIMESTAMP(6) WITH TIME ZONE NOT NULL,
    UNIQUE (user_id, request_id)
);
CREATE INDEX IF NOT EXISTS ix_credit_holds_expiry ON credit_holds (status, expires_at);

CREATE TABLE IF NOT EXISTS credit_hold_allocations (
    id              BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
    hold_id         BIGINT NOT NULL REFERENCES credit_holds (id),
    lot_id          BIGINT NOT NULL REFERENCES credit_lots (id),
    reserved_amount BIGINT NOT NULL CHECK (reserved_amount > 0),
    UNIQUE (hold_id, lot_id)
);
```

Four database constraints backstop the application code:

- `CHECK (reserved_amount <= remaining_amount)` on `credit_lots` stops a buggy release or deduction from driving available balance negative.
- `UNIQUE (user_id, request_id)` on `credit_holds` prevents duplicate holds when a client retries the same inference request.
- `ix_credit_holds_expiry (status, expires_at)` lets the orphan sweeper pull expired `HOLDING` rows without scanning completed history.
- `credit_accounts (user_id PRIMARY KEY)` acts as a per-user mutex row that serializes every hold, settlement, release, expiry, top-up, and subscription reset for that account.

## 3. Account-level locking and core Hold-Settle-Release implementation

The most common concurrency mistake here is locking only `credit_lots` with `SELECT ... FOR UPDATE`. That breaks in two ways. First, while one transaction waits on existing lots, another transaction can `INSERT` a brand-new lot (for example, a monthly renewal grant or a top-up). Under `READ COMMITTED`, locking existing rows does not serialize against newly inserted phantom lots. I covered how MVCC snapshots and isolation levels behave under row locks in [Transaction isolation levels and MVCC mechanics](/en/posts/transaction-isolation-level-mvcc/).

Second, **Hibernate's first-level cache** will serve stale state if you load a `CreditHold` entity before taking the lock. If another transaction commits `HOLDING -> SETTLED` while you wait, Hibernate won't automatically refresh an entity that is already in the persistence context. To avoid stale reads, `finish()` queries only the scalar `userId` projection (`holds.findUserId(holdId)`), acquires the account lock, and only then loads the `CreditHold` entity.

```kotlin
// src/main/kotlin/com/namju/billing/ledger/CreditLot.kt (core excerpt)
@Component
class CreditAccountLock(private val jdbc: JdbcTemplate) {
    @Transactional(propagation = Propagation.MANDATORY)
    fun acquire(userId: Long) {
        if (tryLock(userId)) return
        jdbc.update("INSERT INTO credit_accounts (user_id) VALUES (?) ON CONFLICT DO NOTHING", userId)
        check(tryLock(userId)) { "Credit account $userId could not be locked" }
    }

    private fun tryLock(userId: Long): Boolean = jdbc.queryForList(
        "SELECT user_id FROM credit_accounts WHERE user_id = ? FOR UPDATE", Long::class.java, userId,
    ).isNotEmpty()
}
```

On the domain side, `CreditLot` enforces its own reservation invariants. `reserve()` bumps `reservedAmount` within `available`, and `endReservation()` drops the full reserved amount while deducting only `consumed` from `remainingAmount`. The unused difference (`reserved - consumed`) becomes spendable again without writing any refund entry.

```kotlin
// src/main/kotlin/com/namju/billing/ledger/CreditLot.kt (domain methods)
val available: Long get() = remainingAmount - reservedAmount

fun reserve(amount: Long) {
    check(amount in 0..available) { "Lot $id: cannot reserve $amount of $available available" }
    reservedAmount += amount
}

fun endReservation(reserved: Long, consumed: Long) {
    check(reserved in 0..reservedAmount && consumed in 0..reserved) {
        "Lot $id: cannot end reservation $reserved/$consumed of $reservedAmount reserved"
    }
    reservedAmount -= reserved
    remainingAmount -= consumed
}
```

`AiCreditMeteringService` wraps each phase in a short `TransactionTemplate` block. The external LLM HTTP call never runs inside a database transaction: commit `hold()`, stream the model response, and then call `settle()` or `release()` in a separate transaction.

```kotlin
// src/main/kotlin/com/namju/billing/metering/AiCreditMeteringService.kt (core excerpt)
fun hold(userId: Long, requestId: String, maxEstimatedCredits: Long): CreditHold = tx.inTx {
    accountLock.acquire(userId)
    holds.findByUserIdAndRequestId(userId, requestId)?.let { existing ->
        // A finished hold no longer backs anything, so it must not authorize another model call.
        if (existing.status != HoldStatus.HOLDING || existing.reservedAmount != maxEstimatedCredits) {
            throw HoldConflictException("Request $requestId already has a ${existing.status} hold")
        }
        return@inTx existing
    }
    val now = clock.instant()
    val selected = allocate(userId, lots.findSpendableForUpdate(userId, now), maxEstimatedCredits)
    val hold = holds.save(CreditHold(userId, requestId, maxEstimatedCredits, now.plus(HOLD_TTL), now))
    selected.forEach {
        it.lot.reserve(it.amount)
        allocations.save(CreditHoldAllocation(hold.id!!, it.lot.id!!, it.amount))
    }
    hold
}

fun settle(holdId: Long, actualCredits: Long): CreditHold =
    finish(holdId, HoldStatus.SETTLED, actualCredits)

fun release(holdId: Long): CreditHold =
    finish(holdId, HoldStatus.RELEASED, 0)

private fun finish(holdId: Long, target: HoldStatus, actual: Long): CreditHold = tx.inTx {
    val userId = holds.findUserId(holdId) ?: throw HoldNotFoundException(holdId)
    accountLock.acquire(userId)
    val hold = holds.findByIdOrNull(holdId) ?: throw HoldNotFoundException(holdId)
    if (hold.status == target && hold.actualAmount == actual) return@inTx hold
    if (hold.status != HoldStatus.HOLDING) {
        throw HoldConflictException("Hold $holdId is already ${hold.status}")
    }
    require(actual in 0..hold.reservedAmount) {
        "actual $actual is outside 0..${hold.reservedAmount}"
    }

    val reservations = allocations.findByHoldIdOrderById(holdId)
    val lotsById = lots.findByIdsForUpdate(reservations.map { it.lotId }).associateBy { it.id!! }
    var left = actual
    val consumed = reservations.mapNotNull { reservation ->
        val used = minOf(left, reservation.reservedAmount)
        left -= used
        lotsById.getValue(reservation.lotId).endReservation(reservation.reservedAmount, used)
        (reservation.lotId to used).takeIf { used > 0 }
    }
    if (consumed.isNotEmpty()) {
        ledger.postOutflow(userId, LedgerEntryType.USAGE, "hold:$holdId", LedgerAccount.REVENUE_USAGE, consumed)
    }
    hold.finish(target, actual)
    hold
}
```

Three design details matter in production:

1. **Idempotent `hold()` with terminal-hold rejection**: Retrying the same `(userId, requestId)` returns the existing hold only when it is still `HOLDING` with the same `reservedAmount`. Reusing a `requestId` that already ended in `SETTLED`, `RELEASED`, or `EXPIRED` throws `HoldConflictException` (HTTP 409) instead of authorizing another model call.
2. **Rejecting settlement above the reservation**: `require(actual in 0..hold.reservedAmount)` refuses to settle more than was reserved. Your model gateway must cap `max_tokens` to the exact ceiling covered by `hold()`.
3. **Ledger posting happens only on `SETTLE`**: `HOLD` updates `credit_lots.reserved_amount` without writing to `ledger_entries`. Only real consumption posts a `DEFERRED_REVENUE -> REVENUE_USAGE` journal entry, keeping cancellations and crashes out of the financial ledger.

## 4. Sweeping orphaned holds and handling concurrent monthly resets

Handling the happy path is only half the work. Two failure and race scenarios show up quickly once real traffic hits the system.

### Reclaiming orphaned holds with a ShedLock sweeper

If an inference worker commits `hold()` and then dies from an OOM kill or pod restart while streaming, neither `settle()` nor `release()` ever runs. Without recovery, those credits stay frozen in `reserved_amount` forever.

Every hold records `expiresAt = now + HOLD_TTL` (10 minutes in this implementation). A scheduled sweeper queries expired `HOLDING` IDs and closes **each hold in its own transaction** with `HoldStatus.EXPIRED`. In a multi-instance deployment, ShedLock prevents multiple nodes from sweeping the same batch at once. I covered DB-leased ShedLock job coordination in [Building a lightweight distributed job runner with ShedLock](/en/posts/lightweight-distributed-job-runner-shedlock/).

```kotlin
// src/main/kotlin/com/namju/billing/metering/AiCreditMeteringService.kt
fun sweepExpiredHolds(now: Instant): Int = holds.findExpiredIds(now).count { id ->
    try {
        finish(id, HoldStatus.EXPIRED, 0)
        true
    } catch (e: HoldConflictException) {
        false // settled or released right after the query
    }
}

// src/main/kotlin/com/namju/billing/config/BillingJobs.kt
@Scheduled(fixedDelayString = "PT30S")
@SchedulerLock(name = "credit-hold-sweep")
fun sweepHolds() {
    metering.sweepExpiredHolds(clock.instant())
}
```

If a slow stream finishes and commits `settle()` right after `findExpiredIds()` runs, `finish(id, EXPIRED, 0)` acquires the account lock, sees `SETTLED`, throws `HoldConflictException`, and the sweeper skips it cleanly. Conversely, if the sweeper wins and marks the hold `EXPIRED`, any late `settle()` call fails with `HoldConflictException` instead of double-charging.

### Racing monthly HARD_RESET against active holds

The trickiest race happens when a monthly subscription renewal runs `HARD_RESET` while an AI request is mid-flight.

Suppose a user has 100 subscription credits left, with 30 locked in an active `HOLD`, and the monthly reset job arrives to expire old credits and grant 1,000 new ones. If the reset wipes all 100 from `remaining_amount`, the in-flight `settle(30)` will violate `reserved_amount <= remaining_amount` or charge the new cycle's lot by mistake. On the other hand, if the reset leaves the old lot open, any credits returned after the reset—say 10 from `settle(20)` or 30 from `release()`—would become spendable again in the new cycle, breaking the `HARD_RESET` policy.

`CreditLedgerService.resetSubscription()` closes both loopholes:

```kotlin
// src/main/kotlin/com/namju/billing/ledger/CreditLedgerService.kt (core excerpt)
fun resetSubscription(
    userId: Long,
    policy: CreditResetPolicy,
    credits: Long,
    expiresAt: Instant,
    grantKey: String,
    sourcePaymentKey: String? = null,
    paidKrw: Long = 0,
): ResetResult = tx.inTx {
    accountLock.acquire(userId)
    if (ledger.isPosted(grantKey)) return@inTx ResetResult(0, 0, 0)

    val now = clock.instant()
    val old = lots.findRemainingByTypeForUpdate(userId, listOf(LotType.SUBSCRIPTION, LotType.BANKED))
    val live = old.filter { !it.isExpired(now) }.sumOf { it.available }
    val carried = policy.carryOver(live)

    var toExpire = live - carried
    val expirations = old.mapNotNull { lot ->
        val amount = if (lot.isExpired(now)) lot.available else minOf(toExpire, lot.available).also { toExpire -= it }
        LotAllocation(lot, amount).takeIf { amount > 0 }
    }
    expirations.forEach { it.lot.deduct(it.amount) }
    if (expirations.isNotEmpty()) {
        postOutflow(userId, LedgerEntryType.EXPIRE, "$grantKey:expire", BREAKAGE_EXPIRE, expirations)
    }

    if (carried > 0) {
        old.filter { !it.isExpired(now) && it.available > 0 }.forEach { bank(it, expiresAt, grantKey, now) }
    } else {
        // Close the old cycle: credits returned later by an in-flight hold must not become spendable again.
        old.filter { !it.isExpired(now) }.forEach { it.expiresAt = now }
    }

    createLot(userId, LotType.SUBSCRIPTION, credits, expiresAt, grantKey, sourcePaymentKey, paidKrw)
    ResetResult(expirations.sumOf { it.amount }, carried, credits)
}
```

Here is how the pieces fit together:

1. `resetSubscription()` acquires the same `accountLock.acquire(userId)` row lock, serializing cleanly against `hold()`, `settle()`, and `release()`.
2. It expires only the unreserved portion (`available = 70`) to `BREAKAGE_EXPIRE` and leaves the in-flight reservation (`reserved_amount = 30`) untouched.
3. For `HARD_RESET` (`carried == 0`), it sets `expiresAt = now` on the old subscription lot. When the in-flight hold later returns 10 or 30 credits to that lot, `findSpendableForUpdate()` immediately ignores the lot because `expiresAt <= now`.
4. The periodic lot-expiry sweep (`expireLots`) then books those returned old-cycle credits to `BREAKAGE_EXPIRE`. Regardless of whether `HARD_RESET` or `SETTLE`/`RELEASE` wins the lock first, the user's spendable balance converges to exactly `1,000` and double-entry ledger balance (`SUM(debit) == SUM(credit)`) holds with zero drift.

## 5. Multi-threaded concurrency test results and verification limits

To test these invariants under real thread contention, `C10MeteringTest.kt` runs five test methods covering six detailed scenarios repeatedly using a multi-threaded `race()` helper:

```bash
./gradlew test --rerun-tasks --info
```

All 25 tests in the project passed in 11 seconds with zero failures or skips. Below is the exact log output from `C10MeteringTest`:

```text
[EXP-C10] balance=100, 2 concurrent holds of 60: held=1 rejected=1 available=40
[EXP-C10] settle actual=25: returned=35 remaining=75 reserved=0 available=75
[EXP-C10] next hold of 60: HOLDING
[EXP-C10] orphan hold=80: available before expiry=20 after sweep=100 hold=EXPIRED
[EXP-C10] HARD_RESET with HOLD 30 of 100: expired=70 reservedKept=30
[EXP-C10] settle 30 after reset: usage=30 balance=1000
[EXP-C10] HARD_RESET vs SETTLE rounds=25: resetFirst=5 holdFirst=20 usage=20 breakage=80 finalBalance=1000 violations=0
[EXP-C10] HARD_RESET vs RELEASE rounds=25: resetFirst=5 holdFirst=20 usage=0 breakage=100 finalBalance=1000 violations=0
[EXP-C10] HARD_RESET vs 2 new holds rounds=20: all holds succeeded, violations=0
```

Summarizing what each scenario verified:

| Scenario | Test setup | Observed output | Invariant verified |
| :--- | :--- | :--- | :--- |
| **Concurrent hold blocking** | Balance 100, 2 threads each request a hold of 60 | `held=1`, `rejected=1`, `available=40` | Zero overcommits (`InsufficientCreditException` HTTP 402) |
| **Settle + immediate return** | Hold 60, settle actual 25, then hold 60 again | `returned=35`, `available=75`, next `HOLDING` succeeds | Unused 35 freed immediately; ledger `REVENUE_USAGE=25` |
| **Orphan hold sweep** | Hold 80, sweep before and at `expiresAt` | Before expiry `available=20`, after sweep `100`, `hold=EXPIRED` | Late `settle(10)` rejected with `HoldConflictException` |
| **HARD_RESET with active hold** | Balance 100 with 30 held, reset to 1,000 | `expired=70`, `reservedKept=30`, after settle `balance=1000` | In-flight hold protected; new cycle balance stays exact |
| **Reset vs SETTLE / RELEASE race** | 25 rounds each with jittered interleaving | `SETTLE`: `resetFirst=5`/`holdFirst=20`, `usage=20`, `breakage=80`<br>`RELEASE`: `resetFirst=5`/`holdFirst=20`, `usage=0`, `breakage=100` | Both execution orders converge to `finalBalance=1000`, `violations=0` |
| **Reset vs 2 new holds race** | 20 rounds (1 reset + 2 concurrent holds of 30) | All 3 operations succeeded every round, `reserved=60` | `violations=0`, zero phantom misses or negative balances |

> **Verification limit (H2 vs. PostgreSQL 16)**
> These tests ran against H2 in-memory (`MODE=PostgreSQL`) for fast local execution. H2 is sufficient to verify lock acquisition order, Hibernate first-level cache avoidance, state transition guards, and double-entry ledger invariants, but it does not replicate PostgreSQL 16's exact MVCC snapshot behavior, high-contention row-lock queues, or `lock_timeout` aborts. Before shipping to production, run load tests against a real PostgreSQL 16 instance (or Testcontainers) and verify your `lock_timeout` settings under contention.
{: .prompt-warning }

## 6. DB pessimistic locking vs Redis Lua + Outbox and when not to use it

Serializing per-user mutations on `credit_accounts` keeps the architecture simple and strongly consistent, but it isn't the right choice for every throughput profile. At higher single-account concurrency, teams typically compare it against **Redis Lua scripts for atomic hold/settle paired with a Transactional Outbox or async worker to update the relational ledger**.

| Criterion | DB pessimistic lock (`credit_accounts FOR UPDATE`) | Redis Lua + Outbox async ledger |
| :--- | :--- | :--- |
| **Consistency and atomicity** | Single DB transaction guarantees strict hold, lot, and ledger consistency | Eventual consistency between Redis and RDB (requires reconciliation) |
| **Per-account concurrency** | Serialized per `user_id` (a few milliseconds per transaction) | Tens of thousands of ops/sec per Redis shard |
| **Multi-lot FEFO and resets** | Straightforward with SQL ordering and `FOR UPDATE` | Must mirror lot expiries and reset boundaries into Redis state |
| **Operational complexity** | Minimal (RDB + ShedLock only) | High (Redis failover/persistence, Outbox consumer, drift reconciliation) |
| **Target scale** | B2C and SMB B2B AI apps (a few to dozens of concurrent calls per user) | Large enterprise API keys (hundreds to thousands of RPS on one account) |

### When not to use this pattern

Skip DB-locked `Hold-Settle-Release` in three situations:

1. **A single enterprise API key firing hundreds of concurrent LLM calls per second**: Locking `credit_accounts` serializes every `HOLD` and `SETTLE` for the same `user_id` (or workspace ID). Tens of thousands of individual users calling concurrently lock different rows and scale fine, but one shared org account hammering the same row will queue up lock waits and exhaust your HikariCP pool. At that point, move hot-path reservation into Redis Lua and flush settled usage to the RDB ledger asynchronously.
2. **Fixed-cost, non-streaming APIs**: If an endpoint always costs a known amount up front—like generating one image or embedding a fixed document—splitting into `HOLD` and `SETTLE` doubles your database writes for no benefit. A single atomic `consume()` transaction is simpler and faster.
3. **Post-paid enterprise billing without hard real-time caps**: If customers pay by monthly invoice based on total usage, don't put synchronous locks on the inference path. Emit append-only usage events to a queue and aggregate them asynchronously.

## 7. Production pitfalls and pre-launch checklist

Three operational pitfalls account for most credit-metering incidents in production:

> **Three production pitfalls to watch for**
> 1. **Uncapped `max_tokens` causing over-reservation usage**: If your model gateway doesn't enforce an output token cap matching the `HOLD` amount, actual usage can exceed `reservedAmount` and fail `settle()`. Either clamp `max_tokens` to the reserved ceiling before calling the model, or define an explicit overage/debt ledger policy.
> 2. **`HOLD_TTL` shorter than long streaming responses**: Reasoning models can stream for several minutes. If `HOLD_TTL` expires before the response finishes, the sweeper marks the hold `EXPIRED`, and `settle()` fails with `HoldConflictException`—leaking real API cost. Set `HOLD_TTL` above your model client's read timeout with a safety buffer, or extend `expiresAt` with a heartbeat while chunks arrive.
> 3. **Missing PostgreSQL `lock_timeout`**: Without a lock timeout, one stalled transaction holding `credit_accounts` blocks every other request for that user and ties up HikariCP connections. Configure a bounded timeout (such as `SET LOCAL lock_timeout = '2s'`) so contended requests fail fast and retry cleanly.
{: .prompt-warning }

Before rolling this out to production, verify these five items:

- [ ] Do `hold()`, `settle()`, `release()`, and `resetSubscription()` all keep external LLM calls outside database transactions and lock `credit_accounts` before loading JPA entities?
- [ ] Does the LLM gateway clamp `max_tokens` so actual usage can never exceed the `reservedAmount` locked by `hold()`?
- [ ] Does `sweepExpiredHolds` run under ShedLock to prevent duplicate multi-instance sweeps, with each expired hold reclaimed in its own transaction?
- [ ] Does `HARD_RESET` set `expiresAt = now` on old-cycle lots so credits returned later by `SETTLE` or `RELEASE` cannot be spent in the new cycle and are booked to `BREAKAGE_EXPIRE`?
- [ ] Have you tested `lock_timeout` and concurrent contention against a real PostgreSQL 16 instance (not just H2) to verify deadlock and connection-pool behavior under load?

### References

{% linkpreview "https://www.postgresql.org/docs/16/explicit-locking.html" %}
{% linkpreview "https://docs.spring.io/spring-framework/reference/data-access/transaction/programmatic.html" %}
{% linkpreview "https://github.com/lukas-krecan/ShedLock" %}
