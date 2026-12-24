---
title: "Idempotent partial refunds for credits and subscriptions"
description: "Refund only unused AI credits and cancel once even if a response is lost or an idempotency key expires, using per-refund keys and a balance lookup in Kotlin."
date: 2026-07-18 12:00:00 +0900
tags: [spring-boot, kotlin, transaction, concurrency, database]
alt_url: /posts/credit-partial-refund-subscription-refund-idempotency/
mermaid: true
---

> When a user who has spent part of a credit purchase asks for a refund, you should return only the unused part. This post sets the credits aside before canceling the payment. If the response is lost, it retries with the same idempotency key or checks the remaining balance, so the payment isn't canceled twice.

> I ran the same tests on H2 and PostgreSQL 17 with Java 21, Kotlin 2.3.21, and Spring Boot 4.1.4. Every Toss Payments response came from a fake server built with MockWebServer; I didn't test against the real API. I reproduced lost responses by cutting the read timeout to one second. I ran the comparisons with older or deliberately broken code on H2 only. The price of 10 KRW per credit and the seven-day refund window are examples. The code is excerpted, and comments, messages, and test output labels are translated from Korean.
{: .prompt-info }

## 1. Where money and credits drift apart in a refund

A user pays 10,000 KRW for 1,000 AI credits and spends 400. Refunding that payment means changing two things. Toss Payments, a Korean payment provider, has to cancel 6,000 KRW, and your database has to take back 600 credits. One is an external API and the other is a database, so a single transaction can't cover both. They can drift apart in four ways:

| Situation | What goes wrong if you mishandle it |
| :--- | :--- |
| The user asks for a full refund after spending 400 | You also pay back credits already spent |
| The user spends the remaining 600 during the cancellation | The money is returned, but there are no credits left to take back |
| The user clicks the refund button twice | A refund meant to happen once runs twice |
| The cancellation went through, but the response never arrived | You cancel again and return too much, or the credits stay locked |

The first two are about **order**. Set the credits aside first, then cancel the payment. The other two are about **recognizing the same refund**. I store each refund as one database row and attach an idempotency key to that row.

A refund row is in one of four states:

- `PENDING`: the credits are set aside and the cancellation is being requested
- `DONE`: the payment is canceled and the credits are taken back
- `FAILED`: Toss Payments rejected the cancellation and the credits were returned
- `UNKNOWN`: nobody knows whether the cancellation happened, so the credits stay set aside

This post covers refunds that start on your server. For payments that a staff member cancels in the provider's dashboard, see [handling duplicate, out-of-order, and external-cancel webhooks](/en/posts/toss-payments-webhook-duplicate-order-external-cancel/).

## 2. Calculating the unused part and rounding on the running total

The refund amount comes from what's left in the lot, the batch of credits granted by that payment. If you used the user's total balance, you'd mix in credits from other payments and free grants. Each lot stores a `source_payment_key`, so you can tell which payment its credits came from. I covered lots in [building AI credits with a double-entry ledger and FEFO](/en/posts/ai-credit-double-entry-ledger-fefo/).

```kotlin
// Part of refundByUser() in ledger/CreditRefundService.kt
prepare(order, "Requested by user", requestId) { lot, refunded ->
    // Subscriptions are refunded in full only. If any credit was spent, the remaining-credit check below rejects it.
    if (!order.type.isTopup) order.amount
    else Math.multiplyExact(creditsFor(order, refunded) + lot.remaining, order.amount) / order.credits - refunded
} to true
```

For purchased credits, the code computes `(credits already taken back + credits remaining) × payment amount ÷ credits granted` and subtracts what was already refunded. For a first refund with 600 credits left, that's 6,000 KRW. If the division isn't exact, the fraction of a won is dropped. `refunded` includes refunds that are in progress or unknown, not only completed ones. Money whose fate isn't settled shouldn't count as available to refund again.

Going the other way, from a cancel amount to the credits to take back, can also leave a remainder. The code rounds up, but it applies the rounding to the **running total** and not to each refund.

```kotlin
// ledger/CreditRefundService.kt
/** Rounds up on the running total, so the credits taken back match the credits granted even across several refunds. */
private fun creditsFor(order: PaymentOrder, krw: Long) = Math.ceilDiv(Math.multiplyExact(krw, order.credits), order.amount)

// Part of prepare()
val credits = creditsFor(order, canceledAfter) - creditsFor(order, alreadyCanceled)
```

Suppose you sell 3,333 credits for 10,000 KRW and cancel the whole payment in three parts:

| Cancel amount | Rounding up each time | Rounding up the running total |
| ---: | ---: | ---: |
| 3,333 KRW | 1,111 | 1,111 |
| 3,333 KRW | 1,111 | 2,222 - 1,111 = 1,111 |
| 3,334 KRW | 1,112 | 3,333 - 2,222 = 1,111 |
| Total | **3,334** | **3,333** |

Rounding up each time tries to take back one more credit than you granted. Only 1,111 are left in the lot, so the last refund is rejected for insufficient credits. Rounding down each time has the opposite problem and leaves credits behind. With differences of the running total, the credits taken back equal the credits granted once the refunds complete one after another. I worked this table out by hand. All of my tests used 10 KRW per credit, so add a test with an uneven ratio if you sell credits that way.

## 3. Setting credits aside, then canceling outside the transaction

A refund takes three steps. The first transaction sets the credits aside, saves the refund row, and commits. The server then calls the cancel API without holding a database connection. The last transaction applies the result. The reason for keeping the external call out of the transaction is the one I measured in [keeping Toss Payments confirmation outside the DB transaction](/en/posts/ai-payment-toss-confirm-pipeline-connection-isolation/).

```mermaid
sequenceDiagram
    participant S as Server
    participant D as DB
    participant T as Toss Payments
    S->>D: Reserve credits, save PENDING
    S->>D: Commit
    S->>T: Cancel (idempotency key)
    T-->>S: OK, rejected, or silence
    S->>D: Reverse, return, or UNKNOWN
    S->>D: Commit
```

The first step, `prepare()`, locks the user's credit account row and then does its checks and the reservation together.

```kotlin
// Part of prepare() in ledger/CreditRefundService.kt
return ledger.withAccountLock(userId) { now ->
    // Omitted: check that the order is DONE or PARTIAL_CANCELED
    val alreadyCanceled = activeRefundAmount(orderId)
    val lot = ledger.lots(userId).single { it.sourcePaymentKey == order.paymentKey }
    val cancelAmount = amountOf(lot, alreadyCanceled)
    // Omitted: reject amounts of 0 or less or above the payment amount, then compute the credits to take back

    if (lot.isExpired(now) || credits > lot.remaining) {
        throw RefundRejectedException("Not enough unused credits: needed=$credits, remaining=${lot.remaining}")
    }
    ledger.reserve(lot.id, credits)
    // Omitted: save and return a PENDING row whose idempotency key is "cancel-${UUID.randomUUID()}"
}
```

`amountOf` is the calculation passed in from section 2. `ledger.reserve()` lowers `remaining_amount` and raises `reserved_amount` by the same amount. After the commit, no AI request can pick those credits. It works the other way too: credits an AI request has already reserved aren't in `remaining`, so they can't be refunded.

What happens to the reserved credits depends on the result of the cancellation.

```kotlin
// ledger/CreditRefundService.kt
private fun execute(refund: Refund, isRetry: Boolean = false): RefundResult {
    try {
        toss.cancel(refund.paymentKey, refund.reason, refund.cancelAmount, refund.idempotencyKey)
    } catch (e: TossApiException) {
        // The same key returns the first response, so a rejection on a retry is final too. An auth error (401) may not be the first response.
        if (!e.definitive || (isRetry && e.status == 401)) {
            if (e.status !in RETRY_SAME_KEY) recordFirstError(refund)
            return markUnknown(refund, e.code)
        }
        return finish(refund, RefundStatus.FAILED, e.code) { now ->
            ledger.returnReserved(refund.lotId, refund.credits, now)
        }
    } catch (e: TossAmbiguousException) {
        return markUnknown(refund, NO_RESPONSE)
    }
    return complete(refund)
}
```

`definitive` is `true` only for 4xx responses that settle the outcome. Responses that may mean "still processing", such as 409 or `ALREADY_REFUNDING_PAYMENT`, leave the refund as `UNKNOWN`. So do responses such as `ALREADY_CANCELED_PAYMENT`, which point to another cancellation. `finish()` runs a conditional `UPDATE` that changes the state only from `PENDING` or `UNKNOWN`. Only the call whose update succeeds moves credits. If the original request and a retry overlap, the credits are still taken back or returned only once.

- **Success:** `reverseReserved()` removes the reserved credits and posts an entry that reverses the original grant.
- **Rejection:** `returnReserved()` gives the credits back. If the lot expired in the meantime, it expires them and doesn't revive them.

Here's the test for the user who spent 400. The last line is a different user, whose cancellation was rejected.

```text
Full cancel after spending 400 rejected: pgCancelCalls=0 lotRemaining=600
Partial cancel of 6000 KRW: status=DONE pgCancelCalls=1 lotRemaining=0 order=PARTIAL_CANCELED
Reversal, 4 lines: [[DEFERRED_REVENUE, KRW, 6000, 0], [PG_CASH, KRW, 0, 6000], [USER_CREDIT, CREDIT, 600, 0], [CREDIT_ISSUED, CREDIT, 0, 600]]
Cancel rejected by provider: status=FAILED code=NOT_CANCELABLE_PAYMENT remaining=1000 reserved=0 order=DONE
```

The full cancellation was rejected before the provider was called. The numbers in the reversal are the debit side and then the credit side, so 6,000 KRW and 600 AI credits were reversed in one entry. After the rejected refund, the balance was back to 1,000, and no ledger entry was written.

## 4. One idempotency key per refund, and a separate requestId

The Toss Payments cancel API accepts an `Idempotency-Key` header. If you repeat a request with the same key, it returns the first response and doesn't cancel again. According to the docs, duplicates are detected by the combination of idempotency key, API key, API address, and HTTP method. The request body isn't on that list. The page below is in Korean.

{% linkpreview "https://docs.tosspayments.com/reference/using-api/authorization" %}

So it matters **what each key stands for**. With one key per payment, such as `cancel-{paymentKey}`, a second partial refund looks like the same request. Adding the amount, as in `cancel-{paymentKey}-3000`, still collides when you refund 3,000 KRW twice. The second refund never runs, but it receives the first one's success response and can be saved as `DONE`.

The example generates a UUID key when it creates the refund row and stores the two together. A new refund gets a new key. A retry of the same refund reads the stored key. This is the result of refunding 3,000 KRW twice in a row from a 10,000 KRW payment:

```text
3000 KRW twice: status=[DONE, DONE] pgCancelCalls=2 distinctKeys=2 pgBalance=4000 lotRemaining=400
```

That key only covers duplicates between your server and Toss Payments. If the user clicks the refund button twice, your server receives two requests and would create two rows with two keys. For that part, the client sends a `requestId`.

| | `requestId` | Toss Payments idempotency key |
| :--- | :--- | :--- |
| Created by | The client, once per refund screen | The server, when it saves the refund row |
| Covers resends between | The client and your server | Your server and the provider |
| Checked by | `UNIQUE (user_id, request_id)` in your database | Toss Payments |
| Valid for | As long as you keep the refund row | 15 days from first use |

```kotlin
// Part of refundByUser() in ledger/CreditRefundService.kt
val (refund, isNew) = tx.inTx {
    handler.lockForRefund(order)
    ledger.withAccountLock(order.userId) {
        val previous = findByRequest(order.userId, requestId)
        if (previous != null) previous to false
        else {
            if (reviews.hasOpen(order.orderId)) throw RefundRejectedException("We're checking an amount canceled outside this service")
            handler.requireRefundable(order)
            handler.onRefundRequested(order)
            // Omitted: call prepare() with the calculation from section 2 and return it with true
        }
    }
}
if (refund.orderId != order.orderId) throw RefundRejectedException("This requestId was already used for another order")
return if (isNew) execute(refund) else RefundResult(refund.id, refund.status, refund.credits)
```

The lookup for an earlier refund happens under the account lock, so only one of several simultaneous requests creates a row. The others get that refund's current state without calling the provider. If the first request is still running, that state may be `PENDING`, and the API answers `202 Accepted`. A rejected refund stays `FAILED` for the same `requestId`, so trying again takes a new one. For the general rules when your server is the one receiving the key, see [retrying POST requests with idempotency keys](/en/posts/http-idempotency-and-cors-preflight-mechanics/).

In one test, a user had spent 300 of 1,000 purchased credits, and three requests with the same `requestId` arrived together. One cancellation ran, and 3,000 KRW was left at the fake Toss server. All three responses reported 700 credits for the refund. A request with a new `requestId` was rejected because nothing was left to refund.

Would the user be refunded twice without the `requestId` lookup? I removed it in a copy of the project and sent simultaneous subscription refunds. The second request was rejected with "the cancellation exceeds the payment amount." For a full refund, the amount check was what prevented the double refund. What `requestId` adds is that a repeated request gets the original refund back instead of an error.

Partial refunds with a caller-chosen amount are different. Two requests for 3,000 KRW both fit within the payment, so both pass. In the example, `refund(orderId, amount, reason)` doesn't take a `requestId`, and I haven't exposed it as an API. If you connect it to something like an admin page, add a `requestId` first.

### Block refunds while an external cancellation is under review

`reviews.hasOpen()` in the code above checks whether staff still have to review an amount canceled in the provider's dashboard. The refund calculation subtracts only refunds that you started, so without this check you can pay back credits already spent. I set up a 10,000 KRW payment with 400 credits spent and 4,000 KRW canceled externally. Without the check, the code refunded another 6,000 KRW for the remaining 600 credits, which left 0 KRW at the fake Toss server. Now the refund is rejected until staff adjust the credits and close the review.

```text
User refund after spending 400 and an external cancel of 4000 KRW: We're checking an amount canceled outside this service pgBalance=6000
```

## 5. Settling unknown refunds without canceling twice

After a timeout, you can't tell whether the cancellation ran. If you return the credits, the user might end up with both the money and the credits. If you take them back, the user might lose both. So the refund stays `UNKNOWN` and the credits stay set aside.

A scheduler in the example checks `UNKNOWN` refunds again every minute. If the server stops around the provider call, a refund is stuck in `PENDING`, so any `PENDING` refund older than two minutes is moved to `UNKNOWN` too. I didn't reproduce that shutdown in a test.

```kotlin
// ledger/CreditRefundService.kt
fun retryUnknown(refundId: Long): RefundResult {
    val refund = load(refundId)
    if (refund.status != RefundStatus.UNKNOWN) return RefundResult(refundId, refund.status, refund.credits)
    val now = clock.now()
    val sameKeyHelps = now < refund.keyIssuedAt.plus(IDEMPOTENCY_WINDOW) &&
        (refund.errorAt == null || now < refund.errorAt.plus(ERROR_GRACE))
    if (sameKeyHelps) return execute(refund, isRetry = true)

    val before = refundTotals(refund.orderId)
    val balance = try {
        toss.getByPaymentKey(refund.paymentKey).balanceAmount
    } catch (e: TossApiException) {
        return markUnknown(refund, e.code)
    } catch (e: TossAmbiguousException) {
        return markUnknown(refund, NO_RESPONSE)
    }
    // If another refund finished during the lookup, the baseline has moved. Wait for the next check.
    if (refundTotals(refund.orderId) != before) return markUnknown(refund, "REFUNDS_CHANGED")
    if (before.active - before.done != refund.cancelAmount) return markUnknown(refund, "OTHER_REFUND_IN_FLIGHT")

    val expected = orders.findByOrderId(refund.orderId)!!.amount - before.done
    return when (balance) {
        expected - refund.cancelAmount -> complete(refund)
        expected -> resendWithNewKey(refund)
        else -> markUnknown(refund, "BALANCE_MISMATCH") // An external cancellation is mixed in, so a person has to check
    }
}
```

`NO_RESPONSE` is the failure code for a lost response. `IDEMPOTENCY_WINDOW` is 14 days and `ERROR_GRACE` is 10 minutes. `refundTotals()` reads the total including unfinished refunds (`active`) and the completed total (`done`). `RETRY_SAME_KEY` from section 3 is 401, 408, 409, and 429. `ALREADY_REFUNDING_PAYMENT` is a 400, so it isn't in that set and moves on to the lookup after 10 minutes.

### No response: resend with the same key

If the first request never arrived, it's processed now. If it was already processed, you get the first response. The Toss Payments docs say the same key returns the same response [even in the case of an error](https://docs.tosspayments.com/en/api-guide). The example relies on that statement and treats a definite rejection on a retry as a failed refund. I haven't confirmed this against the real API. Before I fixed it, the code put a refund rejected on a retry back to `UNKNOWN`. A refund that lost its rejection response once never finished, and its credits stayed locked.

For payment confirmation, I didn't treat a rejected retry as final and left it to an order lookup. An approved payment can be found by its order ID, and an order that still can't be found after 10 minutes is closed as failed. A payment lookup doesn't tell you right away which cancellation was yours, so refunds rely first on the response to the same key. A 401 fails at authentication and may not be the first response, so it leaves the refund as `UNKNOWN`.

### When the same key can't settle it: look up the remaining amount

The same key doesn't help in two cases:

- **The first response was a temporary error.** After `400 PROVIDER_ERROR` or `500 COMMON_ERROR`, the same key keeps returning that error. The code waits 10 minutes from the **first** error on that key (`error_at`), in case the cancellation still goes through, then looks up the payment. Responses that a resend might change, such as an auth failure or a 409 for a request in progress, don't set that time.
- **The key is about to expire.** An idempotency key is valid for 15 days from its first use. After that, the same key might start a new cancellation, so the code switches to a lookup at 14 days, with one day of margin.

`balanceAmount` in the lookup response is the amount that can still be canceled. Take a 10,000 KRW payment with one `UNKNOWN` refund of 3,000 KRW and no others:

| Remaining amount | Conclusion | Action |
| ---: | :--- | :--- |
| 7,000 KRW | Already canceled | Mark `DONE` without canceling again |
| 10,000 KRW | Not canceled | Request the cancellation with a new key |
| Anything else | Mixed with an external cancellation or similar | Keep `UNKNOWN` for a person to check |

This comparison breaks if another refund for the same amount finishes during the lookup. The code reads the refund totals before and after the lookup and waits for the next check if they changed. Without that step, two refunds of 3,000 KRW were canceled three times, leaving only 1,000 KRW.

### Only one run creates the new key

Resending after confirming that nothing was canceled takes a new key. Toss Payments warns against retrying with a new key before you know what caused the error. The example uses the balance lookup as that check, and you should confirm it's enough in your own environment.

If two servers check the same refund at once, they could create two keys, so the code replaces the key only if the old one is still there.

```kotlin
// ledger/CreditRefundService.kt
/**
 * Resends a refund confirmed as not canceled, with a new key. The key is committed first, so a lost response can be retried with it.
 * If several runs check at once, only the one that replaces the key sends.
 */
private fun resendWithNewKey(refund: Refund): RefundResult {
    val replaced = jdbc.sql(
        """UPDATE credit_refunds SET idempotency_key = ?, key_issued_at = ?, error_at = NULL, failure_code = NULL
           WHERE id = ? AND status = 'UNKNOWN' AND idempotency_key = ?""",
    ).params("cancel-${UUID.randomUUID()}", clock.now().toDb(), refund.id, refund.idempotencyKey).update() == 1
    val current = load(refund.id)
    return if (replaced) execute(current, isRetry = true) else RefundResult(current.id, current.status, current.credits)
}
```

My first version didn't have the `idempotency_key = ?` condition. When four rechecks ran at once, a 3,000 KRW refund was canceled four times and the fake server's balance reached -2,000 KRW. It went negative because the fake server doesn't block cancellations beyond the balance. With the condition in place, the payment was canceled once in each of five rounds. The update that saves a rejection has the same condition, so a late rejection on the old key can't mark a refund sent with the new key as `FAILED`.

I compared the code before and after the fix under the same conditions. To simulate expiry, I deleted the fake server's stored idempotency keys and set the key's creation time (the refund's creation time in the old code) to 15 days earlier.

| Refunding 3,000 of 10,000 KRW | Before | After |
| :--- | :--- | :--- |
| Rejection response lost | Still `UNKNOWN` after a retry; 300 credits locked, 700 usable | `FAILED`, back to 1,000 credits |
| Canceled, response lost, key expired | Canceled again, leaving 4,000 KRW | Lookup only, `DONE`, 7,000 KRW |
| 1,000 KRW canceled externally, key expired | Canceled anyway, leaving 6,000 KRW | Stays `UNKNOWN`, 9,000 KRW |
| First response was `PROVIDER_ERROR` | Still `UNKNOWN` after 11 minutes, 10,000 KRW | Canceled with a new key, `DONE`, 7,000 KRW |
| Another 3,000 KRW refund finished during the lookup | Canceled once more, leaving 1,000 KRW | `DONE` at the next check, 4,000 KRW |

In the second and last rows, the old code returned an extra 3,000 KRW. For the 11-minute case, I moved the time of the error into the past, or the refund's creation time in the old code, which didn't record errors. This is the test output after the fix:

```text
Refund that never arrived: first=UNKNOWN reserved=300 retry=DONE pgBalance=7000
Lost rejection: first=UNKNOWN retry=FAILED code=NOT_CANCELABLE_PAYMENT remaining=1000
Processed refund, 15 days later: first=UNKNOWN recheck=DONE code=null pgBalance=7000
Refund that never arrived, 15 days later: first=UNKNOWN recheck=DONE code=null pgBalance=7000
Refund mixed with an external cancel, 15 days later: first=UNKNOWN recheck=UNKNOWN code=BALANCE_MISMATCH pgBalance=9000
Temporary error: first=UNKNOWN/PROVIDER_ERROR immediate retry=UNKNOWN 11 min later=DONE pgBalance=7000 remaining=700
Another refund done during lookup: B=DONE A=UNKNOWN/REFUNDS_CHANGED pgBalance=4000 next check=DONE pgBalance=4000
4 concurrent rechecks x 5 rounds: pgBalance=[7000, 7000, 7000, 7000, 7000]
```

The cancel API also has a `refundableAmount` request field that blocks the cancellation if the remaining amount differs. The docs mark it as deprecated, so I didn't use it.

## 6. Subscription refund rules and blocking changes meanwhile

A subscription payment isn't refunded in part. If it meets the conditions, the full amount is refunded and the subscription ends. The example requires all of the following:

- The subscription is active and the payment is for the current cycle.
- The plan hasn't changed during this cycle.
- No more than seven days have passed since the payment.
- No other payment for this subscription is in progress.
- None of the credits from this payment have been spent.

> The seven days and the "no credits spent" rule are example policies I chose to explain the code. They don't restate any legal refund standard. Get a legal review before launch to decide the refund terms for a real service.
{: .prompt-warning }

```kotlin
// subscription/SubscriptionOrderHandler.kt
override fun requireRefundable(order: PaymentOrder) {
    val sub = subscriptions.find(order.subscriptionId!!)
    val reason = when {
        sub.status != SubscriptionStatus.ACTIVE || order.cycleNo != sub.currentCycle -> "Only payments for the current period can be refunded"
        order.type != PaymentOrderType.SUBSCRIPTION_CYCLE || orders.existsBySubscriptionIdAndCycleNoAndTypeAndStatusIn(
            sub.id, sub.currentCycle, PaymentOrderType.PLAN_CHANGE_PRORATION, setOf(PaymentOrderStatus.DONE),
        ) -> "Contact support to refund a period with a plan change"
        clock.now() > (order.paidAt ?: order.updatedAt).plus(REFUND_WINDOW) -> "More than ${REFUND_WINDOW.toDays()} days have passed since the payment"
        orders.existsBySubscriptionIdAndStatusIn(sub.id, PaymentOrderStatus.IN_FLIGHT) -> "Another payment is being processed"
        else -> return
    }
    throw RefundRejectedException(reason)
}
```

This method doesn't check the last condition, credit usage. A full refund needs every credit that was granted, so if even one was spent, the remaining-credit check in `prepare()` rejects it. That check looks at this payment's lot. A user who spent only credits carried over from the previous cycle can still get a refund. If your service allows carry-over, your policy needs to cover that case too.

When the refund completes, `onFullyRefunded()` ends the subscription and expires its remaining credits. Credits bought separately stay. This test sent three identical refund requests at once, six days after the payment. I moved a test clock to get to day six.

```text
Three identical subscription refund requests: refunds=1 pgCancelCalls=1 subscription=CANCELED topupCredits=50
```

A subscription with one credit spent, one with a plan change, and one that was seven days and one second old were all rejected without calling the provider. When the provider rejected the cancellation, the subscription stayed active and kept its credits.

While the result is unknown, the subscription mustn't move either. Otherwise a subscription that has already been refunded could be charged again on its renewal date. Cancellation, plan changes, and renewal charges lock the subscription row and then run this query to look for unfinished refunds:

```sql
SELECT COUNT(*) FROM credit_refunds r JOIN payment_orders o ON o.order_id = r.order_id
WHERE o.subscription_id = ? AND r.status IN ('PENDING', 'UNKNOWN')
```

A refund locks the same subscription row first, in `lockForRefund()`, and the credit account second. If a refund and a charge start at the same moment, whichever goes second reads what the first one committed.

```text
Refund timeout: refund=UNKNOWN later renewal charges=0 recheck=DONE subscription=CANCELED
```

With the refund response lost, cancellation and a plan change were both rejected. Moving the clock forward 30 days and running the renewal job produced no new charge. A recheck with the same idempotency key completed the refund and ended the subscription. When I removed this check in a copy of the project, a subscription change succeeded even though the refund result was unknown.

Purchased credits have a similar problem. A refund lowers the balance, and auto top-up could charge the card again right away. The example turns auto top-up off when it accepts the refund. I cover that in [capping extra usage and auto top-up for AI credits](/en/posts/ai-credit-extra-usage-cap-auto-topup/).

## 7. What to check before you adopt this

Looking up the remaining amount lowers the risk of canceling twice, but it can't tell every case apart. This implementation has these limits:

- **An external cancellation for the same amount.** Suppose your refund never arrived, but a staff member canceled exactly 3,000 KRW in the dashboard. The remaining amount is 7,000 KRW, the same as if your refund had succeeded, so the code marks it `DONE`. The `cancels` array in the lookup response includes each cancel reason, so you could put a refund number in `cancelReason` and match on it. I haven't tested that approach.
- **Nobody is told about `BALANCE_MISMATCH`.** The example doesn't add this state to a staff review list. The credits stay locked until someone steps in, and for a subscription refund, cancellation and billing stay blocked too. If one payment has two or more `UNKNOWN` refunds that need a lookup, they wait on each other and never finish. You need an alert for old `UNKNOWN` refunds.
- **Cancellations that take more than 10 minutes.** If the remaining amount hasn't changed 10 minutes after an error response, the code assumes nothing was canceled. If the first request could still go through after that, the payment would be canceled twice. I couldn't confirm how long the real API can take.
- **A refund that beats the webhook.** You learn about an external cancellation from its webhook. If the user asks for a refund before it arrives, the check in section 4 passes. For large refunds, it's safer to look up the payment and compare first.
- **Rotating the secret key.** The API key is part of how duplicates are detected. If you change the secret key while refund retries are pending, the same idempotency key may count as a new request. Settle the `UNKNOWN` refunds before you rotate.
- **What a 4xx means.** On a retry, the example makes an exception only for 401. Errors such as `403 FORBIDDEN_REQUEST` may not be the first response either, and deserve a payment lookup before you return credits. The example doesn't do that.

{% linkpreview "https://docs.tosspayments.com/reference/error-codes" %}

Payment methods differ as well. If `isPartialCancelable` is `false` in the response, only a full cancellation is possible. A virtual account refund needs the customer's bank account details. Some methods have a deadline: 180 days for bank transfers and the same calendar month for mobile carrier billing. The example checks none of these. The cancellation guide below is in Korean.

{% linkpreview "https://docs.tosspayments.com/guides/v2/cancel-payment" %}

If you only offer full refunds and have nothing like credits to take back, you don't need the running total or the reservation. Do keep the refund row and its idempotency key, saved before the call, and keep unknown results separate from failures.

- [ ] The refund amount comes from the unused credits of that payment, not from the total balance.
- [ ] Credits are set aside and committed first, and the payment is canceled outside the transaction.
- [ ] Each refund has its own stored idempotency key, not one per payment or amount.
- [ ] Duplicate user requests are caught separately with a `requestId`.
- [ ] After an error response or near key expiry, a new key is used only once the remaining amount is checked, and staff can see old `UNKNOWN` refunds.
- [ ] Refunds are blocked while an external cancellation is waiting for review.
- [ ] Subscription changes and renewal charges are blocked while a refund result is unknown.
- [ ] A legal review has settled your refund terms.
