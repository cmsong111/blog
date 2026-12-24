---
title: "Handling renewal, retries, and cancellation with billing keys"
description: "Charge a Toss Payments subscription once even when signups, declines, cancellations, and card changes overlap, and keep lost payments from getting stuck."
date: 2026-07-14 12:00:00 +0900
tags: [spring-boot, kotlin, transaction, concurrency, batch]
alt_url: /posts/billing-key-subscription-renewal-retry-cancel/
mermaid: true
redirect_from:
  - /posts/ai-subscription-billing-key-webhook-reconciliation/
---

> A Toss Payments billing key lets you charge a saved card, but your server decides when to charge and when to stop. This post builds a subscription flow that charges once even when signups, failed renewals, cancellations, and card changes overlap, and that doesn't get stuck on a payment with an unknown result.

> I ran the same tests on H2 and PostgreSQL 17 with Java 21, Kotlin 2.3.21, Spring Boot 4.1.4, and ShedLock 7.13.0. Every payment response came from a fake server built with MockWebServer; I didn't test against the real Toss Payments API. The tests move a fake clock forward instead of waiting, and they use a 1-second read timeout to reproduce lost responses. The code is excerpted, with imports and some comments omitted. Comments, messages, and test output labels are translated from Korean.
{: .prompt-info }

## 1. What your server owns after the billing key

Toss Payments is a Korean payment provider. When a customer registers a card, your server exchanges a one-time `authKey` for a `billingKey` and stores it. From then on, you can call `POST /v1/billing/{billingKey}` without the customer present.

That's where the provider's job ends. Toss Payments doesn't schedule recurring payments. It has no cancel-subscription call either: you cancel by not calling the charge API on the next billing date. The integration guide is in Korean.

{% linkpreview "https://docs.tosspayments.com/guides/v2/billing/integration" %}

That leaves your code to decide what happens in each of these cases:

- A customer double-clicks the signup button or signs up on two devices at once.
- The card is declined on the billing date. When do you retry, and when do you give up?
- The customer cancels just as the batch starts charging.
- The customer changes cards while a payment is overdue.
- You send a charge and never get a response.

I use four subscription states:

```mermaid
flowchart TD
    A["INCOMPLETE<br/>Before first payment"] -->|"Payment confirmed"| B["ACTIVE<br/>In use"]
    A -->|"Payment failed"| D["CANCELED<br/>Ended"]
    B -->|"Renewal failed"| C["PAST_DUE<br/>Overdue"]
    C -->|"Retry succeeded"| B
    C -->|"Retries used up or canceled"| D
    B -->|"Canceled period ended"| D
```

`INCOMPLETE` keeps you from treating a signup as active when you don't know whether you were paid. `PAST_DUE` means a renewal failed but retries remain.

The payment itself lives in a separate order that moves through `READY → CONFIRMING → DONE`. A clear rejection becomes `FAILED`, and an unknown result becomes `UNKNOWN`. I covered how to call the provider outside a transaction and classify its responses in [Keeping Toss Payments confirmation outside the DB transaction](/en/posts/ai-payment-toss-confirm-pipeline-connection-isolation/). This post is about how those order results change the subscription. I cover plan-change pricing and annual billing in [Versioning subscription plans](/en/posts/subscription-plan-versioning-upgrade-annual-billing/).

## 2. One subscription from concurrent signups

If you check for an existing subscription and then insert a new one, two requests can both read "none". I rely on a `UNIQUE` constraint instead of the check.

```sql
-- From subscriptions in db/migration/V1__phase1.sql
    user_id              VARCHAR(64)  NOT NULL,
    -- Holds user_id only while the subscription hasn't ended, so each user has at most one.
    active_user_id       VARCHAR(64)  UNIQUE,
```

`active_user_id` holds the user ID until the subscription ends, and then it becomes `NULL`. By default, a `UNIQUE` column in PostgreSQL and H2 accepts many `NULL` values, so past subscriptions stay in the table. Only the current one is limited to one per user.

The order of steps matters. The code claims this slot **before it issues the billing key**, not after the payment.

```kotlin
// From subscribe() in subscription/SubscriptionBillingService.kt
val id = subscriptions.claim(userId, customerKey, PlanContract(plans.current(plan, clock.now()), interval), rolloverCap, clock.now())
val billingKey = try {
    // authKey works only once and nothing has been charged yet, so a failure restarts card registration.
    toss.issueBillingKey(authKey, customerKey, "issue-$customerKey-$id").billingKey
} catch (e: Exception) {
    subscriptions.end(id, clock.now())
    throw e
}
check(subscriptions.saveBillingKey(id, billingKey)) { "Signup was interrupted: $id" }
chargeNextCycle(subscriptions.find(id))
return subscriptions.find(id)
```

`claim()` inserts an `INCOMPLETE` subscription. If the slot is taken, it turns the `DuplicateKeyException` into a conflict error. The losing request ends without sending anything to Toss Payments. Here's what happened when one user signed up four times at once:

```text
4 concurrent signups: success=1 conflict=3 pgApprovals=1 credits=1000
```

The first payment can end in three ways:

| First payment | Subscription | What the customer can do |
| :--- | :--- | :--- |
| Approved | `ACTIVE` | Start using it |
| Declined | `CANCELED` | Sign up again right away |
| No response | `INCOMPLETE` | Wait until the result is known |

I don't retry a declined first payment. You haven't provided any service yet, and the customer is still on the page. Asking for another card now beats a surprise charge a day later. Ending the subscription clears `active_user_id`, so the customer can try again immediately. In the test, the declined signup granted no credits and the next signup succeeded.

If the server stops before it gets the billing key or sends the charge, an `INCOMPLETE` subscription remains. The hourly batch cleans up signups older than 10 minutes, so the customer may wait up to about 70 minutes before signing up again.

## 3. Order IDs built from the cycle and attempt

Starting the same renewal twice has to collapse into one charge. Instead of generating a new order ID each time, I compute it from the subscription's current values.

```kotlin
// subscription/SubscriptionBillingService.kt
fun chargeNextCycle(sub: Subscription): PaymentOrderStatus = charge(sub) { current ->
    val cycle = current.currentCycle + 1
    val contract = current.pending ?: current.contract
    Charge(
        "sub-${current.id}-c$cycle-a${current.attempt}", PaymentOrderType.SUBSCRIPTION_CYCLE,
        cycle, contract, contract.price, contract.terms.monthlyCredits,
    )
}
```

`sub-8-c2-a1` is the second attempt at cycle 2 of subscription 8. The idempotency key is the same value with a `billing-` prefix. The attempt number goes up **only when an order is closed as failed**: after a decline, or when the server concludes that the payment doesn't exist (section 6).

- **Unknown result:** Keep the order ID and the idempotency key. Toss Payments returns the first response for a repeated key instead of processing the request again, so an approved payment isn't charged twice.
- **Closed as failed:** Raise the attempt number. The old key would keep returning the first decline, even after the customer fixes the card.

Toss Payments warns against retrying with a new key before you know what caused the error. The example doesn't treat 5xx or still-processing responses as declines; it keeps them as `UNKNOWN`. A key is valid for 15 days from its first use, so settle the result before then.

The header reference is in Korean.

{% linkpreview "https://docs.tosspayments.com/reference/using-api/authorization" %}

Only the worker that wins a conditional status change may send the request.

```kotlin
// From charge() in subscription/SubscriptionBillingService.kt
val before = order.status
if (before != PaymentOrderStatus.READY && before != PaymentOrderStatus.UNKNOWN) return before
val acquired = tx.inTx {
    orders.transition(order.orderId, listOf(before), PaymentOrderStatus.CONFIRMING, null, clock.now()) == 1
}
if (!acquired) return orders.findByOrderId(order.orderId)!!.status
```

`transition()` is an `UPDATE` that changes the row only if its status is still `before`. Zero updated rows means another worker has the order, so this one doesn't call Toss Payments.

### ShedLock isn't what keeps charges correct

The batch runs at the top of every hour. With several servers, ShedLock lets one of them run it. That alone can't prevent duplicate charges. The ShedLock README says that if a task takes longer than `lockAtMostFor`, more than one process can hold the lock.

In this example, the lock lasts at most 10 minutes and the read timeout for a billing-key charge is 65 seconds. The batch charges subscriptions one by one. Ten unanswered charges in a row take 650 seconds, which is already past the limit.

{% linkpreview "https://github.com/lukas-krecan/ShedLock" %}

Each mechanism has its own job:

| Mechanism | Job |
| :--- | :--- |
| ShedLock | An **optimization** that saves servers from running the same batch |
| Subscription row lock | Keeps a cancellation or card change out while the order is created |
| `UNIQUE` order ID | Allows one order per cycle and attempt |
| Conditional status update | Stops two workers from sending the same order at once |
| Idempotency key | Stops Toss Payments from treating a resend as a new payment |

I had four workers renew five subscriptions at the same time without ShedLock. A second test used the lock.

```text
No lock, 4 workers x 5 subscriptions: pgApprovals=5 duplicates=0 sampleOrderId=sub-3-c2-a0
ShedLock, 2 concurrent runners: acquired=1 skipped=1 pgApprovals=1
```

Each subscription was approved once even without the lock. For how ShedLock leases work and how to extend a lock for long jobs, see [my post on a lightweight distributed job runner](/en/posts/lightweight-distributed-job-runner-shedlock/).

## 4. Daily retries and card changes while overdue

When a renewal is declined, the server retries up to three times, one day apart. That's this example's policy, not a Toss Payments rule. The failure handler runs in the same transaction that marks the order `FAILED`.

```kotlin
// subscription/SubscriptionOrderHandler.kt
override fun onFailed(order: PaymentOrder) {
    val sub = subscriptions.lock(order.subscriptionId!!)
    when {
        order.type != PaymentOrderType.SUBSCRIPTION_CYCLE -> subscriptions.recordPlanChangeFailure(sub.id)
        sub.status == SubscriptionStatus.INCOMPLETE -> lifecycle.end(sub)
        sub.renewalFailures >= SubscriptionLifecycleService.MAX_RETRIES -> {
            lifecycle.end(sub)
            notify(order, "Your ${sub.plan} subscription ended after repeated payment failures.")
        }
        else -> {
            subscriptions.recordRenewalFailure(sub.id, clock.now().plus(SubscriptionLifecycleService.RETRY_INTERVAL))
            notify(order, "Your ${sub.plan} payment failed. We'll try again in a day. Please check your card.")
        }
    }
}
```

`recordRenewalFailure()` sets `PAST_DUE` and stores the next attempt time. The batch only picks up subscriptions whose time has passed, so an hourly batch never charges twice in a day. The next attempt is due 24 hours after the failure is recorded, so with an hourly batch the real gap can be close to 25 hours. The test ran the batch twice on each day to check this. `orders` counts the charges sent for the renewal.

```text
Renewal failure 1: status=PAST_DUE orders=1
Renewal failure 2: status=PAST_DUE orders=2
Renewal failure 3: status=PAST_DUE orders=3
After 3 retries: status=CANCELED chargeCalls=4 topupCredits=50
```

That's four charges: one on the billing date and three retries. When the subscription ends, the credits included in the plan expire and the 50 credits bought separately remain. Running the batch again a month later sent no more charges.

Retries don't block usage. The example sets subscription credits to expire three days after the paid period ends, so the customer can keep spending leftover credits under the same plan limits. In a test, an overdue subscriber could still spend 40 credits, and three days later a request was rejected because no monthly credits were left. New credits arrive only after a payment is confirmed. If every retry fails, you don't recover the cost of that usage. If usage is expensive for you, consider blocking it as soon as a payment is overdue.

The attempt number (`attempt`) and the failure count (`renewal_failures`) are separate columns. The first keeps order IDs unique, and the second decides when to give up. If you merge them, a declined plan-change payment also uses up a renewal retry.

### Charge the new card now, without using up a retry

A customer who changes cards after a failed-payment notice shouldn't have to wait for the next scheduled retry. Toss Payments has no way to update a billing key, so the server issues a new one for the new card. If the subscription is `PAST_DUE`, it charges right away.

The new card can be declined too. If that failure counted, each card change would leave the customer with fewer retries. So the card change gives one back:

```sql
-- From replaceBillingKey() in subscription/Subscription.kt
UPDATE subscriptions SET billing_key = ?, renewal_failures = CASE WHEN renewal_failures > 0 THEN renewal_failures - 1 ELSE 0 END WHERE id = ?
```

With one failure on record, changing the card takes the count to 0, and a decline puts it back to 1. Switching to a working card makes the subscription active immediately.

```text
Card change while overdue: renewalFailures=1 after the new card is declined, status=ACTIVE with a working card
```

When I removed the part that gives the retry back, the same test ended with a failure count of 2.

This has a cost. Each declined new card pushes the next attempt to a day later, and the count doesn't grow. Someone could keep registering bad cards to stay overdue. Put a cap on card changes or on the time a subscription can stay overdue. The example has neither.

## 5. When cancellation meets renewal

Cancellation depends on the current state:

- **In use:** Mark the subscription to end when the paid period does. If the billing date has passed and the renewal hasn't gone through, end it immediately. If the customer changes their mind within the period, the server clears the mark. There's no new charge, and the billing date stays the same.
- **Overdue:** End it immediately, since the paid period is already over. Any credits still in the grace period and the remaining retries go with it, so a customer who has canceled isn't charged by a retry days later.

The hard case is a customer who cancels after the batch has read the subscription. If the batch trusts what it read, it charges a canceled subscription. So the code locks the row and checks again just before it creates the order.

```kotlin
// subscription/SubscriptionBillingService.kt
private fun createOrLoad(snapshot: Subscription, describe: (Subscription) -> Charge): PaymentOrder? = tx.inTx {
    val current = subscriptions.lock(snapshot.id)
    if (current.currentCycle != snapshot.currentCycle || current.attempt != snapshot.attempt) return@inTx null
    val charge = describe(current)
    orders.findByOrderId(charge.orderId)?.let { return@inTx it }
    if (current.status == SubscriptionStatus.CANCELED || current.cancelAtPeriodEnd) {
        throw SubscriptionConflictException("Canceled subscriptions aren't charged")
    }
    // Omitted: reject if a refund or another payment is in progress; otherwise save a READY order
}
```

Cancellations and card changes lock the same row first, and they're rejected while an order is in progress.

```kotlin
// From change() in subscription/SubscriptionLifecycleService.kt
val sub = subscriptions.lock(current.id)
if (sub.status == SubscriptionStatus.CANCELED) throw SubscriptionNotFoundException()
// Changing terms while a request may already be at the provider could charge a canceled subscription.
if (sub.status == SubscriptionStatus.INCOMPLETE || orders.existsBySubscriptionIdAndStatusIn(sub.id, PaymentOrderStatus.IN_FLIGHT)) {
    throw SubscriptionConflictException("A payment is in progress. Please try again shortly.")
}
```

`IN_FLIGHT` means `READY`, `CONFIRMING`, or `UNKNOWN`. The row lock lasts only for the short transaction that creates the order. While the server waits for Toss Payments, the order itself blocks the cancellation. That leaves two outcomes:

- **The cancellation locks first.** The batch sees a canceled subscription and creates no order.
- **The charge locks first.** The cancellation is rejected until the payment finishes. If the charge is approved, a later cancellation takes effect at the end of the newly paid period. If it's declined, the subscription is overdue and ends immediately.

I ran a cancellation and the batch at the same time on a subscription that was due, 15 times. I delayed the cancellation a little more each round so that both orders would occur.

```text
Cancel vs. renewal, 15 rounds: {CANCELED(charged=0)=5, ACTIVE(charged=1)=10}
```

The split means nothing. It's from one run on H2. The same test on PostgreSQL 17 gave 11 and 4, and the numbers change from run to run. What matters is that no canceled subscription was charged and none was charged twice. When I removed the cancellation check before the charge, this test failed.

Because cancellation is rejected during a charge, the page should say that the payment is being checked and ask the customer to try again shortly. To keep that wait short, every `UNKNOWN` order has to end. If the server stops after sending a charge, the order stays in `CONFIRMING`. After two minutes, the example moves it to `UNKNOWN` so the same cleanup applies. I didn't reproduce this path in a test.

## 6. No completion webhook, and orders stuck in UNKNOWN

According to the Toss Payments docs, a billing-key payment is approved as part of the request, so **no webhook is sent when it completes.** If you lose the response and wait for a webhook, you'll never find out. Your server has to look the payment up by order ID. The docs say this only about completion. I don't read it as saying that cancellations or failed approvals send nothing. The page is in Korean.

{% linkpreview "https://docs.tosspayments.com/reference/using-api/webhook-events" %}

Toss Payments also says that approving a billing-key payment can take up to 60 seconds and tells you to set the timeout to at least that. The example uses 65 seconds for these charges only. With a shorter timeout, payments that are still being processed normally turn into `UNKNOWN`.

Repeating the lookup isn't enough, because some orders never end that way. I reproduced two cases in tests. The order ID lookup finds approved payments. My fake server returns `404 NOT_FOUND_PAYMENT` for a payment that wasn't approved, and the first version of the code treated every 404 as "not known yet".

| Situation | Before the fix, 11 minutes later | After the fix, 11 minutes later |
| :--- | :--- | :--- |
| The first charge never reached Toss Payments | Order `UNKNOWN`, subscription `INCOMPLETE`. The customer can't sign up again | Order `FAILED`. The customer can sign up again |
| The response to a declined renewal was lost | Order `UNKNOWN`, subscription `ACTIVE`. Retries never start | Order `FAILED`, subscription `PAST_DUE` |

The first case happens because `active_user_id` from section 2 still holds the slot. The constraint that stopped concurrent signups also locked the customer out.

In the second case, resending with the same idempotency key doesn't help. The first decline comes back, but the code doesn't accept a decline on a retry as proof that the original request failed, so it keeps `UNKNOWN`. The lookup returns 404 as well, so neither path ends the order.

The fix closes the order as failed once the 404 has lasted long enough.

```kotlin
// From reconcile() in payment/PaymentReconciliationService.kt
} catch (e: TossApiException) {
    // A payment that never arrived or was declined never shows up. Allow time for late processing, then close it as failed.
    if (e.paymentNotFound && orders.findByOrderId(orderId)!!.updatedAt <= clock.now().minus(NOT_FOUND_GRACE)) {
        completion.fail(orderId, "PG_NOT_FOUND")
        return completion.status(orderId)
    }
    log.warn("Reconciliation deferred order={} code={}", orderId, e.code)
    return PaymentOrderStatus.UNKNOWN
}
```

`NOT_FOUND_GRACE` is 10 minutes, well above the documented 60-second maximum. `completion.fail()` calls `onFailed()` from section 4, so the result is the same as a decline you received directly. A first payment ends the subscription, and a renewal is retried a day later. A timeout or any other error doesn't mean the payment is missing, so those don't close the order.

```text
First payment never reached Toss: after 11 min order=FAILED current=null
Lost renewal decline: after 11 min order=FAILED subscription=PAST_DUE
```

In the renewal test, the card worked again a day later and cycle 2 was paid. The subscription had two approvals in total: the first payment and the renewal.

The 10 minutes count from the last status change. Each resend updates that time too, so if you resend more often than every 10 minutes, the order never closes. The example runs the lookup every minute and the charge batch every hour.

> I couldn't confirm that the real Toss Payments API returns 404 for an order ID that was declined or never arrived. And if a payment were approved after you closed it as failed, the next attempt could charge the customer twice. The example doesn't look up `FAILED` orders again. In production, consider looking up the previous order ID once more before you create a new attempt.
{: .prompt-warning }

## 7. What to check before you use this

You need this structure when you decide the charge dates and retries yourself, and with billing keys you can't hand that job back. If you sell one plan to a small number of subscribers, compare it first with a service that manages recurring billing for you.

The example leaves a few things out:

- **Deleting old billing keys:** It doesn't delete the old key when the card changes or the subscription ends. Add a step that calls `DELETE /v1/billing/{billingKey}`. Delete the old key after you save the new one, so a failure in between still leaves a card to charge.
- **Encrypting billing keys:** It stores them in plain text. A billing key is a secret that can be used to charge a card, so encrypt it in production.
- **Separating environments:** An order ID like `sub-1-c1-a0` can appear again when you recreate the database. If several development databases share one secret key, add an environment prefix so their idempotency keys don't collide.

The `customerKey` must also be hard to guess. Toss Payments requires 22 to 255 characters and warns against sequential numbers, email addresses, and other predictable values. The API reference is in Korean.

{% linkpreview "https://docs.tosspayments.com/reference" %}

- [ ] A `UNIQUE` constraint reserves one subscription per user before the billing key is issued.
- [ ] The attempt number goes up only when an order is closed as failed. Unknown results keep the order ID and idempotency key.
- [ ] A test shows no duplicate charges with ShedLock turned off.
- [ ] Charges, cancellations, and card changes lock the same subscription row and check for orders in progress.
- [ ] The server looks up billing-key payments itself, and you've set when an `UNKNOWN` order ends.
