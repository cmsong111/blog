---
title: "Handling duplicate, late, and externally canceled Toss webhooks"
description: "Verify Toss Payments webhooks against the raw body, look up the payment again, apply it once, and catch refunds made outside your own system."
date: 2026-07-13 12:00:00 +0900
tags: [spring-boot, kotlin, rest-api, transaction, concurrency]
alt_url: /posts/toss-payments-webhook-duplicate-order-external-cancel/
mermaid: true
---

> Payment webhooks can arrive more than once, arrive late, or report a cancellation your server never requested. Treat the body only as a signal to check the payment again. Then apply the state you look up from the provider once per transaction.

> I tested this on H2 and PostgreSQL 17 with Java 21, Kotlin 2.3.21, and Spring Boot 4.1.4. The test code signed and sent the webhooks itself, and a fake server built with MockWebServer answered the lookups. I didn't test with webhooks sent by the real Toss Payments. The code is excerpted, with imports and some comments omitted. Comments, messages, and test output labels are translated from Korean.
{: .prompt-info }

## 1. What goes wrong when you trust the webhook body

Toss Payments is a Korean payment provider. Suppose you sell 1,000 AI credits for 10,000 KRW. Your server asked Toss to confirm a payment but never got the response, so the order is in `UNKNOWN`, meaning you don't know the result. I explained why that state exists in [Keeping payment confirmation outside the DB transaction](/en/posts/ai-payment-toss-confirm-pipeline-connection-isolation/).

A moment later, a `PAYMENT_STATUS_CHANGED` webhook arrives. Its `data` field holds the payment, and `status` is `DONE`. Saving that status and granting the credits looks like enough, but it breaks in four situations:

| Situation | Result if you apply the body as is |
| :--- | :--- |
| Someone sends a fake `DONE` | You grant credits for an order nobody paid for |
| The same webhook arrives several times | You grant the credits several times |
| A webhook with an old status arrives late | A completed order goes back to an earlier status |
| Someone cancels the payment in the provider's admin console | The money is returned, but the credits remain |

Duplicates aren't a rare case. If Toss Payments doesn't get a 200 response within 10 seconds, it resends the webhook up to seven times. Even if your server finished the work, a late response brings the same content again. The Toss Payments pages linked in this post are in Korean.

{% linkpreview "https://docs.tosspayments.com/guides/v2/webhook" %}

So I process each webhook in this order:

```mermaid
flowchart TD
    A["Verify raw-body signature"] --> B["Check if already processed"]
    B --> C["Look up the payment"]
    C --> D["Claim the event row"]
    D --> E["Compare and apply status"]
    E --> F["Commit and return 200"]
```

The provider lookup runs outside any DB transaction. Claiming the event row, changing the status, and granting credits all share one transaction. If something fails partway, the event row rolls back too, and the next delivery starts from scratch.

## 2. Verifying the signature before parsing JSON

Every webhook event that Toss Payments supports carries a signature header. You verify it like this:

1. Compute an HMAC SHA-256 of `{body}:{tosspayments-webhook-transmission-time}` with your security key.
2. Base64-decode the value after `v1:` in the `tosspayments-webhook-signature` header.
3. Compare the two. The header can hold several signatures separated by commas, and one match is enough.

{% linkpreview "https://docs.tosspayments.com/reference/using-api/webhook-events" %}

The body must be exactly the string that was sent. If you bind it to a DTO and serialize it again, whitespace, field order, or number formatting can change. A single different character changes the hash, so the controller takes a `String`.

```kotlin
// webhook/TossWebhookService.kt, TossWebhookController
@PostMapping("/webhooks/toss")
fun receive(
    @RequestBody rawBody: String,
    @RequestHeader("tosspayments-webhook-signature", required = false) signature: String?,
    @RequestHeader("tosspayments-webhook-transmission-time", required = false) transmissionTime: String?,
    @RequestHeader("tosspayments-webhook-transmission-id", required = false) transmissionId: String?,
): Map<String, String> =
    mapOf("outcome" to service.handle(rawBody, signature, transmissionTime, transmissionId).name)
```

```kotlin
// webhook/TossWebhookService.kt, TossWebhookVerifier
fun verify(rawBody: String, signatureHeader: String?, transmissionTime: String?) {
    if (props.webhookSecret.isBlank()) throw WebhookAuthenticationException("Webhook secret not configured")
    if (signatureHeader == null || transmissionTime == null) throw WebhookAuthenticationException("Missing signature header")
    val sentAt = runCatching { OffsetDateTime.parse(transmissionTime).toInstant() }
        .getOrElse { throw WebhookAuthenticationException("Malformed transmission time") }
    if (Duration.between(sentAt, clock.instant()).abs() > REPLAY_WINDOW) {
        throw WebhookAuthenticationException("Outside the replay window")
    }
    val expected = sign(rawBody, transmissionTime, props.webhookSecret)
    val valid = signatureHeader.removePrefix("v1:").split(",").any { candidate ->
        runCatching { Base64.getDecoder().decode(candidate.trim().removePrefix("v1:")) }
            .map { MessageDigest.isEqual(it, expected) }.getOrDefault(false)
    }
    if (!valid) throw WebhookAuthenticationException("Signature mismatch")
}

companion object {
    val REPLAY_WINDOW: Duration = Duration.ofMinutes(5)

    fun sign(rawBody: String, transmissionTime: String, secret: String): ByteArray =
        Mac.getInstance("HmacSHA256")
            .apply { init(SecretKeySpec(secret.toByteArray(), "HmacSHA256")) }
            .doFinal("$rawBody:$transmissionTime".toByteArray())
}
```

`WebhookAuthenticationException` becomes a 401 response. `REPLAY_WINDOW` stops an attacker from capturing a webhook and sending it again later. It follows the docs, which recommend ignoring a webhook whose transmission time differs from the time you received it by more than five minutes. The endpoint is open without login, so this check is its only authentication.

```text
forged signature=401 6 minutes old=401 local=UNKNOWN
```

A request signed with a different key and a request signed six minutes earlier both got a 401. The order stayed in `UNKNOWN`.

> **I couldn't confirm how to turn the security key into bytes.** The key is a 64-character hexadecimal string, and the code above uses the bytes of that string as they are. The webhook docs don't say whether you should hex-decode it first. The payout docs hex-decode the key when encrypting a request body, but I can't tell whether webhook signatures work the same way. My tests use the same `sign()` to sign and to verify, so they can't catch a difference. Before you rely on this, register your endpoint in the Toss Payments developer center, make a test payment, and check which form matches the webhook you receive.
{: .prompt-warning }

{% linkpreview "https://docs.tosspayments.com/guides/v2/payouts" %}

## 3. A deduplication key for events without an eventId

The `tosspayments-webhook-transmission-id` header looks like a good deduplication key, but Toss issues a new one for every delivery and tells you not to use it for that. If the body has an `eventId`, use it. `PAYMENT_STATUS_CHANGED` doesn't have one.

I combine `paymentKey` and `lastTransactionKey` instead. The latter is the key of the most recent transaction. According to the [Payment object reference](https://docs.tosspayments.com/reference), it distinguishes approvals from cancellations, and after two partial cancellations it holds the key of the last one. Redeliveries of one transaction collapse into one row, while consecutive partial cancellations stay separate.

```sql
-- db/migration/V1__phase1.sql
CREATE TABLE IF NOT EXISTS webhook_events (
    payment_key          VARCHAR(200) NOT NULL,
    last_transaction_key VARCHAR(100) NOT NULL,
    transmission_id      VARCHAR(100),
    outcome              VARCHAR(30)  NOT NULL,
    received_at          TIMESTAMP(6) WITH TIME ZONE NOT NULL,
    PRIMARY KEY (payment_key, last_transaction_key)
);
```

I store `transmission_id` only to match rows against the delivery history at Toss Payments.

```kotlin
// webhook/TossWebhookService.kt
fun handle(rawBody: String, signature: String?, transmissionTime: String?, transmissionId: String?): WebhookOutcome {
    verifier.verify(rawBody, signature, transmissionTime)
    val data = objectMapper.readTree(rawBody).path("data")
    val paymentKey = data.text("paymentKey") ?: return WebhookOutcome.IGNORED_UNKNOWN_ORDER
    val eventStatus = data.text("status")
    val transactionKey = data.text("lastTransactionKey") ?: "status:$eventStatus"
    // transmission-id can change on every redelivery, so it isn't used as the idempotency key.
    if (alreadyProcessed(paymentKey, transactionKey)) return WebhookOutcome.DUPLICATE

    val payment = toss.getByPaymentKey(paymentKey)
    val target = payment.status.orderStatus
    // ... check whether the lookup lags behind the event (section 4)

    return tx.inTx {
        // Claim the idempotency row before recording a result, so concurrent deliveries run one at a time.
        val isNew = jdbc.sql(
            """INSERT INTO webhook_events (payment_key, last_transaction_key, transmission_id, outcome, received_at)
               VALUES (?, ?, ?, 'PROCESSING', ?) ON CONFLICT DO NOTHING""",
        ).params(listOf(paymentKey, transactionKey, transmissionId, clock.now().toDb())).update() == 1
        if (!isNew) return@inTx WebhookOutcome.DUPLICATE
        val outcome = apply(payment, target)
        jdbc.sql("UPDATE webhook_events SET outcome = ? WHERE payment_key = ? AND last_transaction_key = ?")
            .params(outcome.name, paymentKey, transactionKey).update()
        outcome
    }
}
```

`lastTransactionKey` is nullable, so the code falls back to the status when it's missing. `tx.inTx` is an extension function that runs the block in one transaction with `TransactionTemplate`.

The early `alreadyProcessed()` check only saves a lookup. Two simultaneous requests can both pass it. The primary key is what blocks duplicates. Once one request inserts the row, the others wait for its transaction to end. If it commits, `ON CONFLICT DO NOTHING` gives them a count of 0. If it rolls back, one of them takes over.

At first I wrapped the whole transaction in a `try` and treated any `DuplicateKeyException` as a duplicate. That also swallows constraint violations from inside `apply()`. I set up a first payment that was closed as failed and then approved after the user had signed up again. The subscription's `UNIQUE` constraint rolled the change back, but the handler still answered `DUPLICATE`. Automatic payments don't send a completion webhook, so the test created this one itself, but any other constraint violation would be hidden the same way. With a 200 response, the provider won't resend the event either. Now only the event row's insert count decides what's a duplicate, and any other exception propagates and is recorded as an error.

```text
3 deliveries, different transmission-id: outcomes=[APPLIED, DUPLICATE, DUPLICATE] grants=1 local=DONE credits=1000
6 concurrent: applied=1 duplicate=5 grants=1 credits=1000
```

Three deliveries that differed only in `transmission-id` granted the credits once. So did six copies sent at the same time.

## 4. Applying the looked-up state without moving backward

A valid signature tells you that Toss Payments sent the body. It doesn't tell you that the body describes the payment **now**. Toss also advises checking the amount and status with the lookup API after verifying the signature. I found nothing in the docs that promises payment webhooks arrive in order.

The example reads only `paymentKey`, `lastTransactionKey`, and `status` from the body. The order ID, the amounts, and the status to save all come from the lookup. The body's `status` is never saved to the order. It only helps detect a lookup that is older than the event and stands in for a missing transaction key.

```kotlin
// webhook/TossWebhookService.kt, the part of handle() omitted above
val claimed = TossPaymentStatus.entries.find { it.name == eventStatus }?.orderStatus
if (claimed != null && (target == null || target.priority < claimed.priority)) {
    throw WebhookRetryLaterException("Lookup is behind the event: event=$claimed, pg=${payment.status}")
}
if (target == null) return WebhookOutcome.IGNORED_NOT_FINAL
```

`orderStatus` maps a Toss status to an order status. `ABORTED` and `EXPIRED` become `FAILED`, and unfinished statuses such as `READY` and `IN_PROGRESS` become `null`. If both the event and the lookup are unfinished, the code returns 200 without applying anything.

If the event says `DONE` but the lookup says `IN_PROGRESS`, there's nothing to apply yet. Returning 200 here would give up the chance to check again. `WebhookRetryLaterException` returns a 503 to trigger a redelivery, and the event isn't recorded. In the test, the first delivery ended with a 503. After I changed the lookup result to `DONE` and sent it again, it was applied.

Order statuses have a rank, and an order never moves to a lower one.

```kotlin
// payment/PaymentOrder.kt
enum class PaymentOrderStatus(val priority: Int) {
    READY(0), CONFIRMING(1), UNKNOWN(2), FAILED(3), DONE(4), PARTIAL_CANCELED(5), CANCELED(6);
    // ... canTransitionTo() and other members omitted
}
```

`FAILED` ranks below `DONE`, so an order you closed as failed can still become `DONE` if the approval is confirmed later. A completed order can't go back to failed. The rank comparison isn't the only guard: the change itself is a conditional `UPDATE` that succeeds only from an allowed previous status. The confirmation response, the reconciliation job (which looks up unresolved orders), and the webhook all call the same `complete()`, so only the path that changes the status grants credits.

```text
old status after DONE: event=IGNORED_STALE lookup=IGNORED_STALE local=DONE
```

In the `event` case, only the body says `IN_PROGRESS`. In the `lookup` case, both the body and the lookup say `ABORTED`. The order stayed `DONE` in both.

A payment can also be fully canceled before you learn that it was approved. The lookup then returns `CANCELED`, and the code closes the order without granting credits. I tested that case. By the logic of the code, a late `DONE` webhook after that grants nothing either, because the lookup still says `CANCELED`.

> Billing-key payments don't send a webhook when they complete. If you lose the response to a subscription charge, look it up by order ID instead of waiting. I cover that flow in [Handling renewal, retries, and cancellation with billing keys](/en/posts/billing-key-subscription-renewal-retry-cancel/).
{: .prompt-info }

## 5. Sending external cancellations to a person

If a support agent cancels a payment directly in the Toss Payments merchant console, your server receives a cancellation webhook for something it never requested. Refunds you did request also show up as cancellations, so you need to tell them apart:

```text
externally canceled = amount paid - amount left at Toss - refunds in our system
```

`balanceAmount` is what remains after cancellations. `activeRefundAmount()` sums our own refunds that haven't failed, including those in progress or with an unknown result. If we requested every cancellation, the result is 0. In a test that refunded 1,000 KRW through our service and then sent the webhook, nothing was added to the review list.

```kotlin
// webhook/TossWebhookService.kt
private fun apply(payment: TossPayment, target: PaymentOrderStatus): WebhookOutcome {
    val order = orders.findByOrderId(payment.orderId) ?: return WebhookOutcome.IGNORED_UNKNOWN_ORDER
    // A cancellation in the provider's console calls for reclaiming credits, but they may be spent, so a person checks.
    // Consecutive partial cancellations keep the same status, so check this before the rank.
    val external = payment.totalAmount - payment.balanceAmount - refunds.activeRefundAmount(order.orderId)
    val needsReview = order.status.priority >= PaymentOrderStatus.DONE.priority && external > 0
    if (needsReview) {
        log.error("External cancellation, review needed order={} canceled={}", order.orderId, external)
        reviews.open(order, external)
    }
    if (target.priority <= order.status.priority) {
        return if (needsReview) WebhookOutcome.APPLIED_NEEDS_REVIEW else WebhookOutcome.IGNORED_STALE
    }
    val changed = when (target) {
        PaymentOrderStatus.DONE -> completion.complete(order.orderId, payment)
        PaymentOrderStatus.FAILED -> completion.fail(order.orderId, "PG_${payment.status}")
        else ->
            if (target == PaymentOrderStatus.CANCELED && order.status in PaymentOrderStatus.IN_FLIGHT) completion.cancelUnpaid(order.orderId)
            else completion.transition(order.orderId, target)
    }
    if (needsReview) return WebhookOutcome.APPLIED_NEEDS_REVIEW
    return if (changed) WebhookOutcome.APPLIED else WebhookOutcome.IGNORED_STALE
}
```

I don't reclaim the credits automatically, because a webhook can't answer these questions:

- **Are the credits already spent?** If 10,000 KRW is fully canceled after the customer used 900 of 1,000 credits, only 100 are left to take back. Whether to allow a negative balance or accept the loss is a policy decision.
- **Why was it canceled?** Support may have returned the money to make up for an outage and meant to leave the credits. The amount alone doesn't say.
- **Can you undo a mistake?** If you reclaim credits wrongly, a customer can't use what they paid for.

So the order status follows Toss Payments, the credits stay untouched, and one row goes into the `payment_reviews` table. An operator reads the list through an admin API, adjusts the credits if needed, and closes the item with a note. Closing updates only `OPEN` rows, so the same item can't be closed twice.

```kotlin
// payment/PaymentReviewService.kt
fun open(order: PaymentOrder, canceledAmount: Long) {
    jdbc.sql(
        """INSERT INTO payment_reviews (order_id, user_id, canceled_amount, status, created_at) VALUES (?, ?, ?, 'OPEN', ?)
           ON CONFLICT DO NOTHING""",
    ).params(order.orderId, order.userId, canceledAmount, clock.now().toDb()).update()
}
```

The table has `UNIQUE (order_id, canceled_amount)`, so two different webhooks that find the same canceled amount leave one row. I wrote more about designing a manual step in [Building a human-in-the-loop review and approval pipeline](/en/posts/human-in-the-loop-admin-approval-system/). Refunds that users request inside your service are different: you can calculate usage and process them automatically, as I describe in [the credit refund post](/en/posts/credit-partial-refund-subscription-refund-idempotency/). The exception is an order with an open review: user refunds on it are rejected until someone closes the review.

## 6. The bug that dropped consecutive partial cancellations

At first, the check that filters out-of-order webhooks came before the external cancellation check.

```kotlin
// The start of apply() before the fix
val order = orders.findByOrderId(payment.orderId) ?: return WebhookOutcome.IGNORED_UNKNOWN_ORDER
if (target.priority <= order.status.priority) return WebhookOutcome.IGNORED_STALE
// ... the external cancellation check came after this
```

A single cancellation doesn't reveal the problem, because the rank rises from `DONE` to `PARTIAL_CANCELED`. On the second partial cancellation, both the order and the lookup are `PARTIAL_CANCELED`. The ranks are equal, so the code treats the webhook as stale and drops it. It also returns 200 and records the event as processed, which means no redelivery will fix it.

I compared both versions by canceling 1,000 KRW and then 2,000 KRW externally on a 10,000 KRW payment.

| | Before the fix | After the fix |
| :--- | :--- | :--- |
| First cancellation, 1,000 KRW | Added to the review list | Added to the review list |
| Second cancellation, 2,000 KRW | Dropped as `IGNORED_STALE` | Added to the review list |

For the "before" column, I put the old check order back into a copy of the project and ran it on H2. The fixed version passes on both H2 and PostgreSQL.

```text
external partial cancellations of 1000 KRW and 2000 KRW: reviews=[1000, 3000] order=PARTIAL_CANCELED credits=1000
```

The second value is 3,000 rather than 2,000 because it's the **running total** canceled externally. An operator who adds the two rows gets 4,000 KRW, which is wrong. If they already reclaimed 1,000 KRW worth of credits for the first item, only the 2,000 KRW difference is left for the second. Label the amount as a running total on the admin screen.

Comparing statuses can't show you a change in amount within the same status. If you filter webhooks by status rank, also check the values that can change inside each status.

> **I couldn't confirm that a second partial cancellation sends a webhook.** The status diagram in the Toss Payments docs shows only the change from `DONE` to `PARTIAL_CANCELED`, not another cancellation of a payment that is already `PARTIAL_CANCELED`. My test sent the second webhook itself. To catch the case where none arrives, compare the amount left at Toss Payments with your own refund records on a schedule.
{: .prompt-warning }

## 7. The 10-second limit and the lookup timeout

Looking up the payment inside the webhook request ties your response time to the lookup. The lookup originally shared the 30-second read timeout used for confirmation. With a slow lookup, 10 seconds pass while your server is still waiting, and Toss Payments counts the delivery as failed and sends it again. I cut the timeout to 5 seconds for lookups only.

```properties
# application.properties
toss.connect-timeout=2s
toss.read-timeout=30s
toss.lookup-read-timeout=5s
```

Two seconds to connect plus five to read makes seven, which leaves about three for the database. A read timeout limits the time spent waiting without data, though. If the response trickles in or the DB makes you wait on a lock, the total can still pass 10 seconds. I didn't measure webhook response times in this setup.

If the lookup fails, the server returns a 500 and doesn't record the event, so the next delivery processes it again. I checked this path in the code but didn't test it. The redelivery interval grows fourfold each time, from 1 minute to 4, 16, and so on, and the last attempt comes 3 days and 19 hours after the first delivery. If you don't want payments left unresolved that long, look up `UNKNOWN` orders on a schedule instead of relying on webhooks alone.

If you receive many webhooks, you can store the raw body, return 200 right away, and look the payment up in a separate job.

| Approach | Benefit | What it requires |
| :--- | :--- | :--- |
| Look up and apply inside the request | Simple, and the provider resends on failure | A lookup limit well below 10 seconds |
| Store the raw body and process it later | The response doesn't depend on the lookup | Your own retries, failure alerts, and ordering after the 200 |

With the second approach, retries become your job the moment you return 200. The direction is reversed, but a worker that picks up stored messages needs the same kind of retries and deduplication as the relay in the [Transactional Outbox pattern](/en/posts/transactional-outbox-pattern/). The example makes only one lookup, so I chose the first approach.

## 8. What to check before you use this

Webhooks don't replace reconciliation. If the signature setup is wrong or your server is down for long enough, you miss them all. The job that looks up `UNKNOWN` orders, in turn, can't find an external cancellation of an order that's already `DONE`. Each path finds problems the other can't, so keep both.

> **I couldn't confirm whether `transmission-time` changes on a redelivery.** The docs only describe it as the time the webhook was sent. If redeliveries keep the original time, the five-minute limit rejects every late one with a 401. In the test environment, return a failure on purpose and log `tosspayments-webhook-transmission-retried-count` together with the transmission time.
{: .prompt-warning }

There are cases the example doesn't handle. I found these three by reading the code and haven't reproduced them in tests:

- **A partial cancellation before the approval is known:** If the lookup for an `UNKNOWN` order already says `PARTIAL_CANCELED`, that isn't an allowed change, so nothing is applied. The scheduled lookup also skips this status, and the order stays `UNKNOWN`. Alert someone about old `UNKNOWN` orders.
- **An external cancellation that overlaps our own refund:** The calculation subtracts refunds in progress. If that refund fails later, the external cancellation can go unnoticed.
- **A stale lookup with the same status:** Only the status triggers the 503. If the lookup's amount lags during consecutive partial cancellations, the code won't notice.

To find the last two, you need to compare the amount left at Toss Payments with your own refund records on a schedule. The example has no such job. I also couldn't confirm from the docs that canceling a billing-key payment sends a webhook, so don't assume webhooks will reveal external cancellations of subscription charges.

- [ ] Do you verify the signature against the raw body, and have you confirmed the key format with a real test webhook?
- [ ] Is there a primary key or `UNIQUE` constraint on a key that identifies the transaction, not on `transmission-id`?
- [ ] Do the status and amounts come from the payment lookup instead of the body?
- [ ] Are the event record, the status change, and the credit grant in one transaction?
- [ ] Have you tested two or more partial cancellations in a row?
- [ ] Do you respond within 10 seconds including the lookup, and get an alert when 401s or 5xx responses rise?
