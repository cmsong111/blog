---
title: "Toss Payments billing-key subscriptions and webhook verification"
description: "Implement Toss Payments billing-key renewals with ShedLock and deterministic order IDs, compare immediate reset vs. proration, and verify webhooks safely."
date: 2023-11-27 12:00:00 +0900
tags: [spring-boot, kotlin, architecture, security, concurrency]
alt_url: /posts/ai-subscription-billing-key-webhook-reconciliation/
mermaid: true
---

> Toss Payments billing-key APIs don't include a PG-side recurring scheduler, so your backend owns renewal scheduling and webhook synchronization. This post shows how to prevent duplicate charges with ShedLock and deterministic per-cycle `orderId`/`Idempotency-Key` values, compares immediate cycle reset against proration, and verifies webhooks with HMAC signatures, a 5-minute replay window, and PG cross-lookup.

> All code and measurements below come from integration tests on OpenJDK 21, Kotlin 1.9.25, Spring Boot 3.2.12, ShedLock 5.16.0, H2 (`MODE=PostgreSQL`), and OkHttp `MockWebServer` 4.12.0.
{: .prompt-info }

## 1. Why billing-key subscriptions and webhooks fail in production

A one-time checkout ends right after the user returns from the payment window and your server confirms the charge. Monthly AI subscriptions are harder: your backend has to charge stored cards while no user is online, and it has to reconcile asynchronous webhooks from the payment gateway.

Toss Payments billing runs in two steps. After the client verifies a card and returns a one-time `authKey`, your server exchanges it via `POST /v1/billing/authorizations/issue` for a reusable `billingKey`. On each renewal date, your server calls `POST /v1/billing/{billingKey}` with `customerKey`, `orderId`, `amount`, and `orderName`. Because **Toss Payments provides no recurring scheduler**, your own job runner triggers every renewal.

With two or more Spring Boot instances, a plain `@Scheduled` job scans the same due subscriptions concurrently and attempts double charges. Even with a distributed lock, a lock timeout or network read timeout leaves you unsure whether the PG already approved the charge.

`PAYMENT_STATUS_CHANGED` webhooks add three more failure modes. Toss Payments delivers them **at least once**, retrying non-`2xx` responses up to 7 times with exponential backoff (1m, 4m, 16m, 64m, 256m, 1024m, and 4096m):

- **Forgery and replay**: An attacker can post a fake `DONE` payload or replay a captured legitimate webhook later.
- **Duplicate delivery**: `tosspayments-webhook-transmission-id` changes on every retry, so using it as an idempotency key fails to block duplicates.
- **Out-of-order events**: A late `IN_PROGRESS` event arriving after `DONE` can roll back a finalized order if state transitions aren't guarded.

To grant credits and advance cycles strictly once, renewals, timeout retries, and webhooks must all converge into one state machine (`PaymentOrderService.applyPgState`).

```mermaid
flowchart TD
    A["Renewal Scheduler (ShedLock)"] -->|"Per-cycle orderId + Idempotency-Key"| B["POST /v1/billing/{billingKey}"]
    C["Webhook Endpoint (/webhooks/toss)"] -->|"HMAC, 5m window + GET lookup"| D["PaymentOrderService.applyPgState"]
    B -->|"Approval or UNKNOWN retry"| D
    D -->|"Single-tx DONE transition"| E["Advance Cycle + Reset Credits"]
```

---

## 2. Combining ShedLock with deterministic order IDs and idempotency keys

A distributed lock is an **optimization that avoids redundant work**, not a standalone correctness guarantee. If a node stalls in GC or a batch exceeds `lockAtMostFor`, another node can legally take the lock while the first call is still in flight.

I pair ShedLock for work deduplication with deterministic per-cycle `orderId` and `Idempotency-Key` values that block double charges even with no lock. For the DB-lease mechanics of ShedLock itself, see [my earlier post on building a lightweight distributed job runner with ShedLock](/en/posts/lightweight-distributed-job-runner-shedlock/).

### Database-time ShedLock and per-cycle idempotency keys

Enable `usingDbTime()` on `JdbcTemplateLockProvider` so clock skew between app nodes can't break mutual exclusion, and keep `lockAtMostFor` (10 minutes) strictly greater than `lockAtLeastFor` (5 seconds).

```kotlin
// src/main/kotlin/com/namju/billing/config/BillingConfig.kt
fun jdbcLockProvider(jdbcTemplate: JdbcTemplate): LockProvider = JdbcTemplateLockProvider(
    JdbcTemplateLockProvider.Configuration.builder()
        .withJdbcTemplate(jdbcTemplate)
        .usingDbTime()
        .build(),
)
```

Each `subscriptions` row tracks `cycleNo`, `currentPeriodStart`, and `currentPeriodEnd`. Instead of generating a random UUID per attempt, derive `sub-{subscriptionId}-c{cycleNo + 1}` as the `orderId` and `billing-{orderId}` as the `Idempotency-Key` (valid 15 days, up to 300 chars in Toss Payments), backed by `UNIQUE` constraints on `payment_orders`.

```kotlin
// src/main/kotlin/com/namju/billing/subscription/SubscriptionBillingService.kt
fun runDueBillingWithLock(now: Instant, executor: LockingTaskExecutor): Boolean =
    executor.executeWithLock(
        LockingTaskExecutor.TaskWithResult { runDueBilling(now) },
        LockConfiguration(Instant.now(), LOCK_NAME, LOCK_AT_MOST, LOCK_AT_LEAST),
    ).wasExecuted()

private fun charge(subscription: Subscription, cycleStart: Instant): ConfirmResult {
    val orderId = cycleOrderId(subscription.id!!, subscription.cycleNo + 1)
    ensureOrder(subscription, orderId, cycleStart)
    // UNKNOWN is claimable too: resending with the same Idempotency-Key cannot charge twice.
    val claimed = orders.claim(orderId, PaymentStatus.READY) ||
        orders.claim(orderId, PaymentStatus.UNKNOWN)
    if (!claimed) return ConfirmResult(orderId, orders.get(orderId).status, acquired = false)
    return confirmService.callPgAndApply(orderId) { idempotencyKey ->
        toss.chargeBilling(
            subscription.billingKey, subscription.customerKey, orderId,
            "AI ${subscription.plan} subscription", subscription.plan.priceKrw, idempotencyKey,
        )
    }
}

@EventListener
fun onPaymentCompleted(event: PaymentCompletedEvent) {
    val order = event.order
    if (order.orderType != PaymentOrderType.SUBSCRIPTION) return
    val subscription = lock(order)
    if (subscription.cycleNo >= order.cycleNo!!) return
    subscription.cycleNo = order.cycleNo
    subscription.currentPeriodStart = order.cycleStart!!
    subscription.currentPeriodEnd = subscription.currentPeriodStart.plus(BILLING_PERIOD)
    subscription.status = SubscriptionStatus.ACTIVE
    credits.resetSubscription(
        order.userId, subscription.plan.resetPolicy, order.creditAmount,
        subscription.currentPeriodEnd.plus(RENEWAL_GRACE),
        "subscription:${order.orderId}", order.paymentKey, order.amount,
    )
}
```

`onPaymentCompleted` runs synchronously inside the same transaction where `applyPgState()` marks the order `DONE`. Locking the `subscriptions` row with `FOR UPDATE` and checking `subscription.cycleNo >= order.cycleNo` ensures the cycle advances and credits reset once, whichever completion path wins.

### Measured renewal test output

Running `C4SubscriptionBillingTest` across dual executors, lockless concurrency, and a simulated PG timeout produced:

```text
[EXP-C4] ShedLock executors=2 acquired=1 skipped=1
[EXP-C4] orderId=sub-2-c2 idempotencyKey=billing-sub-2-c2 charges=1
[EXP-C4] no lock, workers=4: pgCalls=1 charges=1 duplicates=0
[EXP-C4] billing timeout: UNKNOWN -> DONE pgCalls=2 charges=1
```

Between two `DefaultLockingTaskExecutor` nodes, one ran (`acquired=1`) and one skipped (`skipped=1`). Even with ShedLock disabled and 4 workers racing, the `UNIQUE` order constraint and atomic `claim()` kept PG calls to 1 and `duplicates=0`. Injecting a 1,300 ms timeout delay left the order `UNKNOWN`; the retry sent the same `Idempotency-Key` (`pgCalls=2`), converged to `DONE`, and recorded `charges=1`.

---

## 3. Comparing immediate reset, proration, and next-cycle upgrades

When a subscriber upgrades mid-cycle from `BASIC` (10,000 KRW / 1,000 credits) to `PRO` (30,000 KRW / 4,000 credits), three policies cover most SaaS requirements:

| Criterion | Immediate cycle reset | Proration | Next-cycle change |
| :--- | :--- | :--- | :--- |
| **Immediate charge** | Full new plan price (`30,000 KRW`) | Proportional price delta (`10,000 KRW`) | `0 KRW` (next renewal) |
| **Credits granted** | Full new allowance (`4,000`) | Proportional delta (`1,500`) | Current allowance until end |
| **Next renewal date** | Upgrade time + 30 days | Unchanged | Unchanged |
| **Billing & refund complexity** | Low (reuses `charge()` path) | High (rounding, partial refunds) | Low (updates scheduled plan) |
| **Best fit** | Early credit exhaustion upgrades | Fixed-date B2B seat contracts | Default for downgrades |

```kotlin
// src/main/kotlin/com/namju/billing/subscription/PlanChangeCalculator.kt
object PlanChangeCalculator {
    fun immediateCycleReset(newPlan: Plan, now: Instant): PlanChangeQuote =
        PlanChangeQuote(newPlan.priceKrw, newPlan.monthlyCredits, now, now.plus(BILLING_PERIOD))

    fun proration(
        current: Plan, newPlan: Plan, periodStart: Instant, periodEnd: Instant, now: Instant,
    ): PlanChangeQuote {
        require(newPlan.priceKrw >= current.priceKrw) { "Proration quotes are for upgrades only" }
        require(now >= periodStart && now < periodEnd) { "now must be inside the billing period" }
        val total = Duration.between(periodStart, periodEnd).seconds
        val unused = Duration.between(now, periodEnd).seconds
        return PlanChangeQuote(
            chargeKrw = (newPlan.priceKrw - current.priceKrw) * unused / total,
            creditsToGrant = (newPlan.monthlyCredits - current.monthlyCredits) * unused / total,
            periodStart = periodStart,
            periodEnd = periodEnd,
        )
    }
}
```

Quoting a `BASIC -> PRO` upgrade on day 15 of a 30-day cycle (`2026-01-01` to `2026-01-31`) gave:

```text
[EXP-C4] BASIC(10000) -> PRO(30000) on day 15/30: immediateReset charge=30000 credits=4000 renewsAt=2026-02-15T00:00:00Z
[EXP-C4] BASIC(10000) -> PRO(30000) on day 15/30: proration charge=10000 credits=1500 renewsAt=2026-01-31T00:00:00Z
```

Immediate reset charges 30,000 KRW, grants 4,000 credits, shifts renewal to `2026-02-15T00:00:00Z`, and reuses `charge()` via `resetCycleNow()`. Proration charges half the 20,000 KRW delta (10,000 KRW), adds 1,500 credits, and keeps `2026-01-31T00:00:00Z`. Unless B2B contracts demand a fixed billing day, pairing immediate reset for upgrades with next-cycle scheduling for downgrades keeps ledgers and refunds much simpler.

---

## 4. Verifying webhooks with HMAC signatures, replay windows, and PG lookup

Because `/webhooks/toss` is public, verify authenticity, freshness, idempotency, and current PG state before mutating any order.

### Raw-byte HMAC verification and the 5-minute replay window

`tosspayments-webhook-signature` carries `v1:` followed by the Base64 HMAC SHA-256 of `{RAW_PAYLOAD}:{tosspayments-webhook-transmission-time}` (comma-separated during secret rotation). Bind `@RequestBody rawBody: ByteArray` so JSON re-serialization can't alter whitespace or key order, and compare digests with `MessageDigest.isEqual`.

```kotlin
// src/main/kotlin/com/namju/billing/webhook/TossWebhookController.kt
@RestController
class TossWebhookController(private val webhooks: TossWebhookService) {
    @PostMapping("/webhooks/toss")
    fun receive(
        @RequestBody rawBody: ByteArray,
        @RequestHeader("tosspayments-webhook-signature") signature: String,
        @RequestHeader("tosspayments-webhook-transmission-time") transmissionTime: String,
        @RequestHeader("tosspayments-webhook-transmission-id", required = false) transmissionId: String?,
    ): Map<String, WebhookOutcome> =
        mapOf("outcome" to webhooks.handle(String(rawBody, Charsets.UTF_8), signature, transmissionTime, transmissionId))
}
```

If `tosspayments-webhook-transmission-time` differs from `clock.instant()` by more than 5 minutes (`REPLAY_WINDOW`), `verify()` rejects the request with HTTP 401.

### `(paymentKey, lastTransactionKey)` idempotency and PG cross-lookup

Instead of `transmission-id`, `webhook_events` uses `(payment_key, last_transaction_key)` as its composite primary key (falling back to `"NONE:${event.status}"` when `lastTransactionKey` is null). Treat the payload as a hint only: fetch authoritative state outside any DB transaction via `GET /v1/payments/{paymentKey}`, then record the event and call `orders.applyPgState(payment)` in one `TransactionTemplate` block—the same single-transaction atomicity pattern I used in [my note on the Transactional Outbox pattern](/en/posts/transactional-outbox-pattern/).

```kotlin
// src/main/kotlin/com/namju/billing/webhook/TossWebhookService.kt
fun handle(rawBody: String, signature: String, transmissionTime: String, transmissionId: String?): WebhookOutcome {
    verify(rawBody, signature, transmissionTime)
    val event = objectMapper.readValue<TossWebhookBody>(rawBody).data
    val transactionKey = event.lastTransactionKey ?: "NONE:${event.status}"
    if (alreadyProcessed(event.paymentKey, transactionKey)) return WebhookOutcome.DUPLICATE

    val payment = toss.getByPaymentKey(event.paymentKey)
    if (payment.localStatus == null && TossPayment.toLocalStatus(event.status) != null) {
        throw WebhookNotYetConsistentException("PG still reports ${payment.status} for event ${event.status}")
    }
    return try {
        tx.inTx {
            record(event, transactionKey, transmissionId)
            if (orders.applyPgState(payment)) WebhookOutcome.APPLIED else WebhookOutcome.IGNORED_STALE
        }
    } catch (e: DuplicateKeyException) {
        if (!alreadyProcessed(event.paymentKey, transactionKey)) throw e
        WebhookOutcome.DUPLICATE
    }
}
```

If the PG lookup lags behind the webhook event, `WebhookNotYetConsistentException` returns HTTP 503 so Toss Payments retries later. If applying the state throws a DB error, `record()` rolls back too so retries aren't lost.

### Measured webhook test output

`C5WebhookTest` produced the following results:

```text
[EXP-C5] forgedSignature -> HTTP 401, sentSixMinutesAgo -> HTTP 401, order=READY
[EXP-C5] same event, 3 transmission ids -> [{"outcome":"APPLIED"}, {"outcome":"DUPLICATE"}, {"outcome":"DUPLICATE"}] credits=1000
[EXP-C5] late IN_PROGRESS after DONE -> {"outcome":"IGNORED_STALE"}, with stale PG lookup -> {"outcome":"IGNORED_STALE"}, order=DONE
[EXP-C5] 6 concurrent deliveries -> applied=1 credits=1000
```

Forged signatures and 6-minute-old timestamps both returned HTTP 401 while leaving the order `READY`. Sending the same event with 3 distinct `transmission-id` headers returned `APPLIED` once and `DUPLICATE` twice (1,000 credits granted once). Late `IN_PROGRESS` events after `DONE` returned `IGNORED_STALE` even with a stale PG lookup, and 6 concurrent deliveries applied exactly once (`applied=1`, 5 `DUPLICATE`).

---

## 5. When not to use this architecture

This setup makes sense when subscription state and a custom credit ledger must live together inside one relational database. Skip it in three cases:

First, **global SaaS products without domestic Korean PG rules or custom credit ledgers** are better off on Stripe Billing or Paddle, which handle smart retries, tax, invoices, and proration out of the box.

Second, **high-volume renewals that regularly outrun `lockAtMostFor`** outgrow a single `@Scheduled` + ShedLock loop. Once thousands of subscriptions renew at midnight, partition due IDs onto a queue (SQS, Kafka) or Spring Batch workers and rely on the deterministic `orderId` and `Idempotency-Key` for deduplication.

Third, **credit-heavy B2C AI plans where users exhaust 100% of their quota early shouldn't use naive time-based proration**. Charging half the price delta on day 15 after the user burned all `BASIC` credits on day 1 undercharges; use immediate cycle reset or credit-ratio proration instead.

---

## 6. Production pitfalls and test environment limits

Before shipping to production, watch out for these operational gaps:

> **Check Toss Payments webhook signature header coverage**: In production Toss Payments, `tosspayments-webhook-signature` availability can vary by event type (such as `payout.changed` or `seller.changed`). For `PAYMENT_STATUS_CHANGED` webhooks, never rely solely on signature headers—always combine `GET /v1/payments/{paymentKey}` cross-lookup and `secret` field verification on the payment object.
{: .prompt-warning }

- **Dunning vs. immediate `PAST_DUE`**: The sample `onPaymentFailed` marks failed renewals `PAST_DUE` immediately. In production, add a retry schedule (e.g., days 1, 3, and 7) for soft declines before canceling or downgrading.
- **Credit expiry grace (`RENEWAL_GRACE`)**: Setting `expiresAt` to `currentPeriodEnd.plus(Duration.ofDays(1))` keeps unused credits alive if the renewal batch runs a few minutes late, so rollover vs. breakage math stays accurate.
- **H2 vs. PostgreSQL 16**: These tests ran on in-memory H2 (`MODE=PostgreSQL`) and `MockWebServer`. Validate real PostgreSQL 16 MVCC behavior, `SELECT ... FOR UPDATE` contention, `lock_timeout`, and live sandbox (`test_sk`) webhook latency before launch.

---

## 7. Summary and production checklist

Safe billing-key renewals and webhook handling come down to **never trusting locks or payloads alone—always converge through deterministic idempotency keys and one state machine**. Check these five items before deploying:

- [ ] Is `JdbcTemplateLockProvider` configured with `usingDbTime()` and `lockAtMostFor > lockAtLeastFor`?
- [ ] Are renewal `orderId` (`sub-{id}-c{cycleNo}`) and `Idempotency-Key` deterministic per cycle with DB `UNIQUE` constraints?
- [ ] Does your upgrade policy (immediate reset vs. proration) fit your credit consumption pattern and refund rules?
- [ ] Does the webhook controller verify `ByteArray` raw bytes and deduplicate on `(paymentKey, lastTransactionKey)` rather than `transmission-id`?
- [ ] Does the webhook handler fetch authoritative state via `GET /v1/payments/{paymentKey}` (and check `secret`) outside the DB transaction before committing the event and state update together?

### References

{% linkpreview "https://docs.tosspayments.com/guides/v2/billing/integration" %}

{% linkpreview "https://docs.tosspayments.com/guides/v2/webhook" %}

{% linkpreview "https://github.com/lukas-krecan/ShedLock" %}
