---
title: "Toss Payments confirm, billing-key subscriptions, and webhooks"
description: "Build three-step Toss Payments confirmation, ShedLock billing-key subscriptions, plan upgrade math, and HMAC webhook verification in Spring Boot 3.2 and Kotlin."
date: 2023-11-30 12:00:00 +0900
tags: [spring-boot, kotlin, transaction, concurrency, security]
alt_url: /posts/ai-payment-toss-confirm-subscription-webhook-implementation/
mermaid: true
---

> Calling a payment gateway inside `@Transactional` turns slow gateway responses into HikariCP connection pool exhaustion. Splitting confirmation into three steps—and combining deterministic `orderId` values, `Idempotency-Key` headers, raw-payload HMAC verification, and gateway cross-checks—keeps single charges, recurring billing, and timeout recovery consistent.

> All code and measurements come from local integration tests on OpenJDK 21.0.12.1 LTS, Kotlin 1.9.25, Spring Boot 3.2.12, ShedLock 5.16.0, H2 (`MODE=PostgreSQL`), and OkHttp `MockWebServer` 4.12.0. These runs exclude live Toss Payments network latency and production PostgreSQL lock contention; every claim below stays within what the local suite verified.
{: .prompt-info }

AI billing rarely breaks on the happy path. It breaks when a confirmation times out and leaves the gateway state unknown, when two app instances run the same billing cron concurrently, or when webhooks arrive twice and out of order. This post walks through a tested Spring Boot 3.2 and Kotlin implementation against the Toss Payments v1 REST API: `RestClient` error classification, three-step confirmation with reconciliation, ShedLock billing-key subscriptions, plan upgrade math, and webhook handling.

---

## 1. TossPaymentsClient: RestClient timeouts, auth, and error classification

A gateway client needs three invariants upfront: explicit connect/read timeouts to prevent thread starvation, `Basic` auth with a trailing colon (`Base64("{secretKey}:")`) plus an `Idempotency-Key` header (up to 300 chars, valid 15 days) on mutating POSTs, and clean separation between definite rejections and ambiguous transport failures.

Among 4xx responses, `408`, `409`, `429`, and `ALREADY_PROCESSED_PAYMENT` don't prove the gateway rejected the charge, so `definitive` returns `false`. Socket timeouts, dropped connections, and empty bodies all map to `TossAmbiguousException` so callers record `UNKNOWN` instead of guessing. I covered Spring 6.1's `RestClient` timeout layers in [configuring RestClient timeouts and connection pools](/en/posts/restclient-timeout-connection-pool/). The tests use `SimpleClientHttpRequestFactory`; swap in an Apache HttpClient 5 or Jetty Client pooled factory for production traffic.

```kotlin
// config/BillingConfig.kt (excerpt)
@ConfigurationProperties("toss")
data class TossProperties(
    val baseUrl: String,
    val secretKey: String,
    val webhookSecret: String,
    val connectTimeout: Duration = Duration.ofSeconds(2),
    val readTimeout: Duration = Duration.ofSeconds(30),
)
```

```kotlin
// payment/TossPaymentsClient.kt (excerpt)
class TossApiException(val status: Int, val code: String, message: String) :
    RuntimeException("Toss $status $code: $message") {
    /** True when the gateway definitely rejected the charge; false requires reconciliation. */
    val definitive: Boolean
        get() = status in 400..499 &&
            status !in setOf(408, 409, 429) &&
            code != "ALREADY_PROCESSED_PAYMENT"
}

class TossAmbiguousException(cause: Throwable) :
    RuntimeException("Gateway outcome unknown: ${cause.message}", cause)

@Component
class TossPaymentsClient(
    builder: RestClient.Builder,
    props: TossProperties,
    private val objectMapper: ObjectMapper,
) {
    private val client: RestClient = builder
        .baseUrl(props.baseUrl)
        .requestFactory(
            SimpleClientHttpRequestFactory().apply {
                setConnectTimeout(props.connectTimeout)
                setReadTimeout(props.readTimeout)
            },
        )
        .defaultHeader(
            HttpHeaders.AUTHORIZATION,
            "Basic " + Base64.getEncoder().encodeToString("${props.secretKey}:".toByteArray()),
        )
        .defaultStatusHandler(HttpStatusCode::isError) { _, response ->
            val body = runCatching { objectMapper.readValue(response.body, TossErrorBody::class.java) }
                .getOrDefault(TossErrorBody())
            throw TossApiException(response.statusCode.value(), body.code, body.message)
        }
        .build()

    fun confirm(paymentKey: String, orderId: String, amount: Long, idempotencyKey: String): TossPayment =
        post(
            "/v1/payments/confirm", emptyList(), idempotencyKey,
            mapOf("paymentKey" to paymentKey, "orderId" to orderId, "amount" to amount),
            TossPayment::class.java,
        )

    fun getByOrderId(orderId: String): TossPayment = get("/v1/payments/orders/{orderId}", orderId)

    fun getByPaymentKey(paymentKey: String): TossPayment = get("/v1/payments/{paymentKey}", paymentKey)

    fun chargeBilling(
        billingKey: String, customerKey: String, orderId: String,
        orderName: String, amount: Long, idempotencyKey: String,
    ): TossPayment = post(
        "/v1/billing/{billingKey}", listOf(billingKey), idempotencyKey,
        mapOf("customerKey" to customerKey, "orderId" to orderId, "orderName" to orderName, "amount" to amount),
        TossPayment::class.java,
    )

    private fun <T : Any> post(
        uri: String, vars: List<Any>, idempotencyKey: String, body: Any, type: Class<T>,
    ): T = translating {
        client.post().uri(uri, *vars.toTypedArray())
            .contentType(MediaType.APPLICATION_JSON)
            .header("Idempotency-Key", idempotencyKey)
            .body(body)
            .retrieve()
            .body(type)
    }

    private fun <T : Any> translating(call: () -> T?): T = try {
        call() ?: throw TossAmbiguousException(IllegalStateException("Empty response"))
    } catch (e: RestClientException) {
        throw TossAmbiguousException(e)
    }
}
```

---

## 2. Three-step payment confirmation and UNKNOWN reconciliation

Calling `toss.confirm()` inside `@Transactional` holds a HikariCP connection for the entire gateway round trip, starving unrelated APIs, and rolls the order back to `READY` on a read timeout—erasing the attempt. With `maximum-pool-size=4`, `connection-timeout=400ms`, a `500ms` mock gateway delay, and 8 concurrent requests, the difference was immediate:

| Metric (`pool=4, connTimeout=400ms, pgDelay=500ms, 8 requests`) | Inside `@Transactional` | 3-step `TransactionTemplate` |
| :--- | :---: | :---: |
| Confirmed / pool exhaustion (`CannotCreateTransactionException`) | 4 / 4 | 8 / 0 |
| Active DB connections during PG wait (`activeDuringPg`) | 4 | 0 |
| Total elapsed time (`elapsedMs`) | 688 ms | 563 ms |

Split confirmation into three steps: commit amount verification and a conditional CAS (`READY -> CONFIRMING`) first to release the connection, call the gateway outside any transaction, then commit `DONE`, `FAILED`, or `UNKNOWN`.

```mermaid
flowchart TD
    A["1. Verify amount + CAS claim<br/>(READY -> CONFIRMING)"] --> B["2. Call PG outside TX<br/>(POST /v1/payments/confirm)"]
    B -->|"DONE response"| C["3a. Commit DONE + handler<br/>(single CAS winner)"]
    B -->|"Definitive 4xx"| D["3b. Transition to FAILED"]
    B -->|"Timeout / 5xx / unknown"| E["3c. Record UNKNOWN<br/>(retry or reconcile)"]
```

```kotlin
// payment/PaymentConfirmService.kt (excerpt)
@Service
class PaymentConfirmService(
    private val orders: PaymentOrderRepository,
    private val toss: TossPaymentsClient,
    private val completion: PaymentCompletionService,
    private val executor: PaymentExecutor,
    private val tx: TransactionTemplate,
    private val clock: Clock,
) {
    fun confirmWithSeparatedTransactions(
        orderId: String, paymentKey: String, amount: Long,
    ): ConfirmOutcome {
        val order = tx.inTx { acquire(orderId, paymentKey, amount) } ?: return current(orderId)
        val status = executor.execute(orderId, isRetry = false) {
            toss.confirm(paymentKey, orderId, amount, order.idempotencyKey)
        }
        return ConfirmOutcome(status, true)
    }

    fun retryUnknown(orderId: String): ConfirmOutcome {
        val order = tx.inTx {
            val won = orders.transition(
                orderId, listOf(PaymentOrderStatus.UNKNOWN),
                PaymentOrderStatus.CONFIRMING, null, clock.now(),
            ) == 1
            if (won) orders.findByOrderId(orderId) else null
        } ?: return current(orderId)
        val paymentKey = checkNotNull(order.paymentKey) { "Missing paymentKey: $orderId" }
        val status = executor.execute(orderId, isRetry = true) {
            toss.confirm(paymentKey, orderId, order.amount, order.idempotencyKey)
        }
        return ConfirmOutcome(status, true)
    }

    private fun acquire(orderId: String, paymentKey: String, amount: Long): PaymentOrder? {
        val order = orders.findByOrderId(orderId) ?: throw NoSuchElementException("Order not found: $orderId")
        if (order.amount != amount) throw AmountMismatchException(orderId)
        return order.takeIf { orders.acquireForConfirm(orderId, paymentKey, amount, clock.now()) == 1 }
    }
}
```

Tampering with `amount` (`10000 -> 100`) threw `AmountMismatchException` with `0` gateway calls and kept the order `READY`. Under 10 concurrent threads on the same `orderId`, `confirmingAcquired=1`, `rejected=9`, `pgCalls=1`, ending at `DONE` with `1,000` credits.

```kotlin
// payment/PaymentConfirmService.kt & PaymentCompletionService.kt (excerpt)
@Service
class PaymentExecutor(private val completion: PaymentCompletionService) {
    fun execute(orderId: String, isRetry: Boolean, pgCall: () -> TossPayment): PaymentOrderStatus {
        val payment = try {
            pgCall()
        } catch (e: TossApiException) {
            if (e.definitive && !isRetry) completion.fail(orderId, e.code)
            else completion.transition(orderId, PaymentOrderStatus.UNKNOWN, e.code)
            return completion.status(orderId)
        } catch (e: TossAmbiguousException) {
            completion.transition(orderId, PaymentOrderStatus.UNKNOWN, "PG_NO_RESPONSE")
            return completion.status(orderId)
        }
        if (payment.status == TossPaymentStatus.DONE) completion.complete(orderId, payment)
        else completion.transition(orderId, PaymentOrderStatus.UNKNOWN, "PG_${payment.status}")
        return completion.status(orderId)
    }
}

@Service
class PaymentCompletionService(
    private val orders: PaymentOrderRepository,
    private val handlers: List<PaymentOrderHandler>,
    private val tx: TransactionTemplate,
    private val clock: Clock,
) {
    fun complete(orderId: String, payment: TossPayment): Boolean = tx.inTx {
        val order = require(orderId)
        check(payment.orderId == orderId && payment.totalAmount == order.amount) {
            "Gateway mismatch: order=$orderId/${order.amount}, pg=${payment.orderId}/${payment.totalAmount}"
        }
        val won = orders.markDone(
            orderId, payment.paymentKey, payment.lastTransactionKey,
            PaymentOrderStatus.sourcesOf(PaymentOrderStatus.DONE), clock.now(),
        ) == 1
        if (won) require(orderId).let { done -> handlerOf(done).onCompleted(done) }
        won
    }
}
```

A 4xx on a retry (`isRetry = true`) doesn't prove the original attempt failed, so retries stay `UNKNOWN`. `PaymentReconciliationService` converges both `UNKNOWN` orders and `CONFIRMING` orders stale for more than two minutes via `GET /v1/payments/orders/{orderId}`:

```kotlin
// payment/PaymentReconciliationService.kt (excerpt)
fun reconcile(orderId: String): PaymentOrderStatus {
    if (completion.status(orderId) != PaymentOrderStatus.UNKNOWN) return completion.status(orderId)
    val payment = try {
        toss.getByOrderId(orderId)
    } catch (e: TossApiException) {
        return PaymentOrderStatus.UNKNOWN
    } catch (e: TossAmbiguousException) {
        return PaymentOrderStatus.UNKNOWN
    }
    when (payment.status.orderStatus) {
        PaymentOrderStatus.DONE -> completion.complete(orderId, payment)
        PaymentOrderStatus.FAILED -> completion.fail(orderId, "PG_${payment.status}")
        PaymentOrderStatus.CANCELED -> completion.transition(orderId, PaymentOrderStatus.CANCELED, "PG_CANCELED")
        else -> log.warn("Reconciliation deferred order={} pgStatus={}", orderId, payment.status)
    }
    return completion.status(orderId)
}
```

In the read-timeout test (`1s` timeout, `1.5s` delay), retrying with the same `Idempotency-Key` produced `httpCalls=2`, `idempotencyKeys=1`, `pgApprovals=1`, `local=DONE`, and `credits=1000`. Running `reconcile()` twice against a `DONE` gateway kept `pgApprovals=1` and `credits=1000`; against `ABORTED`, it converged to `FAILED` and `credits=0`.

---

## 3. Billing-key subscription batch with ShedLock and deterministic keys

Toss Payments exposes `POST /v1/billing/authorizations/issue` and `POST /v1/billing/{billingKey}` but provides no recurring scheduler. Across multiple app instances, treat ShedLock (`JdbcTemplateLockProvider` + `usingDbTime()`) as a contention-reduction layer only. True duplicate-charge protection comes from a deterministic `orderId` (`sub-{id}-c{cycle}-a{attempt}` with a `UNIQUE` constraint), order CAS, and `Idempotency-Key` (`billing-{orderId}`), which still hold if a lock expires during a long batch. See [running distributed jobs with ShedLock](/en/posts/lightweight-distributed-job-runner-shedlock/) for the lease details.

```kotlin
// config/BillingConfig.kt (excerpt)
@Bean
fun lockProvider(jdbcTemplate: JdbcTemplate): LockProvider = JdbcTemplateLockProvider(
    JdbcTemplateLockProvider.Configuration.builder()
        .withJdbcTemplate(jdbcTemplate)
        .usingDbTime()
        .build(),
)
```

```kotlin
// subscription/SubscriptionBillingService.kt (excerpt)
fun runDueChargesWithLock(lockAtLeastFor: Duration = Duration.ofSeconds(5)): Boolean {
    val config = LockConfiguration(
        clock.instant(), "subscription-billing", Duration.ofMinutes(10), lockAtLeastFor,
    )
    return locking.executeWithLock(
        LockingTaskExecutor.TaskWithResult<Int> { runDueCharges() }, config,
    ).wasExecuted()
}

fun chargeNextCycle(sub: Subscription): PaymentOrderStatus {
    val cycle = sub.currentCycle + 1
    return charge(
        sub, "sub-${sub.id}-c$cycle-a${sub.attempt}", PaymentOrderType.SUBSCRIPTION_CYCLE,
        cycle, sub.plan, sub.plan.price, sub.plan.monthlyCredits,
    )
}

private fun charge(
    sub: Subscription, orderId: String, type: PaymentOrderType,
    cycle: Int, plan: Plan, amount: Long, credits: Long,
): PaymentOrderStatus {
    val order = createOrLoad(
        PaymentOrder(
            orderId = orderId, userId = sub.userId, type = type, amount = amount, credits = credits,
            idempotencyKey = "billing-$orderId", createdAt = clock.now(),
            subscriptionId = sub.id, cycleNo = cycle, planCode = plan.name,
        ),
    )
    val before = order.status
    if (before != PaymentOrderStatus.READY && before != PaymentOrderStatus.UNKNOWN) return before
    val acquired = tx.inTx {
        orders.transition(orderId, listOf(before), PaymentOrderStatus.CONFIRMING, null, clock.now()) == 1
    }
    if (!acquired) return orders.findByOrderId(orderId)!!.status
    return executor.execute(orderId, isRetry = before == PaymentOrderStatus.UNKNOWN) {
        toss.chargeBilling(
            sub.billingKey, sub.customerKey, orderId, "AI ${plan.name} 구독",
            order.amount, order.idempotencyKey,
        )
    }
}
```

A timeout (`UNKNOWN`) keeps `attempt` unchanged to reuse the same `Idempotency-Key`, while a card decline (`FAILED`) moves the subscription to `PAST_DUE`, increments `attempt`, and schedules a retry one day later under a fresh `orderId`.

- **ShedLock with 2 concurrent runners**: `acquired=1`, `skipped=1`, `pgApprovals=1`
- **4 workers across 5 due subscriptions without a lock**: `pgApprovals=5`, `duplicates=0` (`sampleOrderId=sub-3-c2-a0`)
- **Card decline then retry**: moved to `PAST_DUE`, then succeeded with `orderId=sub-8-c2-a1`, `status=ACTIVE`, `cycle=2`, `credits=1300` (`cap=300` rollover)

---

## 4. Plan upgrade billing: immediate reset vs. proration

Upgrading from `BASIC` (`10,000` KRW / `1,000` credits) to `PRO` (`30,000` KRW / `3,000` credits) at day 15 of a 30-day cycle (`2026-01-01` to `2026-01-31`, upgraded at `2026-01-16T00:00:00Z`) behaves differently under **immediate reset** vs. **proration**.

```kotlin
// subscription/PlanChangeCalculator.kt (excerpt)
object PlanChangeCalculator {
    val CYCLE: Duration = Duration.ofDays(30)

    /** Immediate reset: start a new 30-day cycle today, crediting back the unused old plan value. */
    fun immediateReset(
        old: Plan, new: Plan, periodStart: Instant, periodEnd: Instant, now: Instant,
    ): PlanChangeQuote {
        val unused = prorate(old.price, periodStart, periodEnd, now)
        return PlanChangeQuote(
            PlanChangeMode.IMMEDIATE_RESET, unused, new.price - unused, new.monthlyCredits, now.plus(CYCLE),
        )
    }

    /** Proration: keep the billing date and charge only the remaining-period delta. */
    fun proration(
        old: Plan, new: Plan, periodStart: Instant, periodEnd: Instant, now: Instant,
    ): PlanChangeQuote = PlanChangeQuote(
        PlanChangeMode.PRORATION,
        prorate(old.price, periodStart, periodEnd, now),
        prorate(new.price - old.price, periodStart, periodEnd, now),
        prorate(new.monthlyCredits - old.monthlyCredits, periodStart, periodEnd, now),
        periodEnd,
    )

    private fun prorate(amount: Long, start: Instant, end: Instant, now: Instant): Long {
        require(now in start..end) { "Timestamp outside current cycle" }
        val total = Duration.between(start, end).toSeconds()
        val left = Duration.between(now, end).toSeconds()
        return Math.floorDiv(Math.multiplyExact(amount, left), total)
    }
}
```

Immediate reset here deducts the unused `5,000` KRW from `BASIC` and charges `25,000` KRW (a non-deducting reset policy charges the full `30,000` KRW). Proration charges the remaining 15-day delta of `10,000` KRW and adds `1,000` credits. On retries, `SubscriptionBillingService.charge` always sends the persisted `order.amount` rather than recalculating, preventing 1-KRW drift from colliding with the `Idempotency-Key`.

| Criterion | Immediate reset (deducted / full) | Proration |
| :--- | :--- | :--- |
| **Charge at day 15/30** | `25,000` KRW (`30,000` KRW without deduction) | `10,000` KRW |
| **Credits granted** | Expires old lot, grants `3,000` | Keeps balance, adds `1,000` |
| **Next billing date** | `2026-02-15T00:00:00Z` (+30 days) | `2026-01-31T00:00:00Z` (unchanged) |
| **When to pick** | Consumer credit-quota apps (watch burn-then-upgrade discount abuse) | B2B plans needing fixed billing dates (watch tiny sub-minimum charges) |

---

## 5. Webhook signature verification, idempotency, and cross-checks

Toss Payments delivers `PAYMENT_STATUS_CHANGED` at least once and retries non-2xx responses up to 7 times (1m, 4m, 16m, 64m, 256m, 1024m, 4096m). Four rules keep the handler safe:

1. **Verify the raw payload**: never deserialize into a DTO and re-serialize before computing HMAC-SHA256 over `{rawBody}:{transmissionTime}`. The tested controller binds `@RequestBody rawBody: String` and signs its bytes; to eliminate charset conversion completely, bind `@RequestBody rawBody: ByteArray`, verify the raw bytes directly, and then call `objectMapper.readTree(rawBody)`.
2. **5-minute replay window and constant-time check**: reject timestamps outside `±5` minutes and compare comma-separated `v1:` signatures with `MessageDigest.isEqual`.
3. **Composite idempotency key**: `tosspayments-webhook-transmission-id` changes on every retry, so insert into `webhook_events` keyed by `(payment_key, last_transaction_key)` before applying state changes.
4. **Cross-check and monotonicity**: treat the webhook as a signal only, fetch authoritative state via `GET /v1/payments/{paymentKey}`, and ignore stale transitions using `PaymentOrderStatus.priority`. If the gateway lookup lags behind the event, throw `WebhookRetryLaterException` (HTTP `503`) so Toss retries.

```kotlin
// webhook/TossWebhookService.kt (excerpt)
@Component
class TossWebhookVerifier(private val props: TossProperties, private val clock: Clock) {
    fun verify(rawBody: String, signatureHeader: String?, transmissionTime: String?) {
        if (props.webhookSecret.isBlank()) throw WebhookAuthenticationException("Webhook secret not configured")
        if (signatureHeader == null || transmissionTime == null) throw WebhookAuthenticationException("Missing signature headers")
        val sentAt = runCatching { OffsetDateTime.parse(transmissionTime).toInstant() }
            .getOrElse { throw WebhookAuthenticationException("Invalid transmission time") }
        if (Duration.between(sentAt, clock.instant()).abs() > REPLAY_WINDOW) {
            throw WebhookAuthenticationException("Replay window exceeded")
        }
        val expected = sign(rawBody, transmissionTime, props.webhookSecret)
        val valid = signatureHeader.removePrefix("v1:").split(",").any { candidate ->
            runCatching { Base64.getDecoder().decode(candidate.trim().removePrefix("v1:")) }
                .map { MessageDigest.isEqual(it, expected) }.getOrDefault(false)
        }
        if (!valid) throw WebhookAuthenticationException("Invalid signature")
    }

    companion object {
        val REPLAY_WINDOW: Duration = Duration.ofMinutes(5)
        fun sign(rawBody: String, transmissionTime: String, secret: String): ByteArray =
            Mac.getInstance("HmacSHA256")
                .apply { init(SecretKeySpec(secret.toByteArray(), "HmacSHA256")) }
                .doFinal("$rawBody:$transmissionTime".toByteArray())
    }
}
```

```kotlin
// webhook/TossWebhookService.kt (excerpt)
fun handle(
    rawBody: String, signature: String?, transmissionTime: String?, transmissionId: String?,
): WebhookOutcome {
    verifier.verify(rawBody, signature, transmissionTime)
    val data = objectMapper.readTree(rawBody).path("data")
    val paymentKey = data.text("paymentKey") ?: return WebhookOutcome.IGNORED_UNKNOWN_ORDER
    val eventStatus = data.text("status")
    val transactionKey = data.text("lastTransactionKey") ?: "status:$eventStatus"
    if (alreadyProcessed(paymentKey, transactionKey)) return WebhookOutcome.DUPLICATE

    val payment = toss.getByPaymentKey(paymentKey)
    val target = payment.status.orderStatus
    val claimed = TossPaymentStatus.entries.find { it.name == eventStatus }?.orderStatus
    if (claimed != null && (target == null || target.priority < claimed.priority)) {
        throw WebhookRetryLaterException("PG lookup lags behind event: event=$claimed, pg=${payment.status}")
    }
    if (target == null) return WebhookOutcome.IGNORED_NOT_FINAL

    return try {
        tx.inTx {
            jdbc.sql(
                """INSERT INTO webhook_events (payment_key, last_transaction_key, transmission_id, outcome, received_at)
                   VALUES (?, ?, ?, 'PROCESSING', ?)""",
            ).params(paymentKey, transactionKey, transmissionId, clock.now().toDb()).update()
            val outcome = apply(payment, target)
            jdbc.sql("UPDATE webhook_events SET outcome = ? WHERE payment_key = ? AND last_transaction_key = ?")
                .params(outcome.name, paymentKey, transactionKey).update()
            outcome
        }
    } catch (_: DuplicateKeyException) {
        WebhookOutcome.DUPLICATE
    }
}
```

In MockMvc + MockWebServer tests, both a forged signature and a 6-minute-old replay returned `401` (`local=UNKNOWN`); 3 deliveries with distinct `transmission-id` values returned `[APPLIED, DUPLICATE, DUPLICATE]` (`grants=1`, `credits=1000`); stale events and stale lookups after `DONE` both returned `IGNORED_STALE`; and 6 concurrent deliveries yielded `applied=1`, `duplicate=5`, and `grants=1`.

---

## 6. When not to build your own scheduler and direct PG integration

If you're launching a global B2C AI product or operating with one or two backend engineers, evaluate managed billing or a Merchant of Record (Stripe Billing, Paddle, Lemon Squeezy) before building your own scheduler. Owning direct billing means owning dunning retries, expiring-card alerts, VAT invoicing, and chargebacks. Direct integration pays off when domestic Korean payment methods drive conversion or when usage-based credit ledgers, rollovers, and refunds must commit atomically in your own database.

Because these measurements ran on H2 (`MODE=PostgreSQL`) and `MockWebServer`, validate HikariCP sizing, `lock_timeout` behavior on PostgreSQL 16, and real Toss Payments sandbox responses before production rollout.

> **Production warnings**
> - **Confirm webhook signature header coverage per event**: Header availability can vary across Toss Payments event types and integration modes. Verify live sandbox/production headers and always keep the `GET /v1/payments/{paymentKey}` cross-check active.
> - **Encrypt `billing_key` at rest**: `subscriptions.billing_key` can initiate charges without user interaction. Encrypt it in the application layer with KMS-backed AES-GCM rather than storing plaintext.
> - **Send external console cancellations to manual review**: Console cancellations are flagged as `APPLIED_NEEDS_REVIEW`. Avoid blind automatic credit clawbacks inside the webhook because users may already have spent those credits; alert operators instead.
{: .prompt-warning }

---

## 7. Summary and production checklist

Payment reliability comes from converging every failure path idempotently. Check these five items before shipping:

- [ ] `POST /v1/payments/confirm` and `POST /v1/billing/{billingKey}` run outside `@Transactional`, after amount verification and `READY -> CONFIRMING` CAS commit.
- [ ] Every mutating gateway call sends a persisted `Idempotency-Key`, and reconciliation recovers both `UNKNOWN` and stale `CONFIRMING` orders.
- [ ] Recurring billing pairs ShedLock (`usingDbTime()`) with deterministic `orderId` (`sub-{id}-c{cycle}-a{attempt}`) `UNIQUE` constraints.
- [ ] Webhooks verify raw-payload HMAC-SHA256 with a 5-minute replay window, deduplicate on `(payment_key, last_transaction_key)`, and cross-check `GET /v1/payments/{paymentKey}`.
- [ ] `billing_key` encryption at rest and manual review alerts for external console cancellations (`APPLIED_NEEDS_REVIEW`) are in the runbook.

### References

{% linkpreview "https://docs.tosspayments.com/guides/v2/billing/integration" %}

{% linkpreview "https://docs.tosspayments.com/guides/v2/webhook" %}

{% linkpreview "https://github.com/lukas-krecan/ShedLock" %}
