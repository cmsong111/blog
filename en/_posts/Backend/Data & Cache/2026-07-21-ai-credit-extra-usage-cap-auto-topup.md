---
title: "Capping extra usage and auto top-up for AI credits"
description: "Keep separate caps on credit usage and card charges, and stop auto top-up from exceeding the user's limit when runs overlap or a payment result is unknown."
date: 2026-07-21 12:00:00 +0900
tags: [spring-boot, kotlin, concurrency, transaction, batch]
alt_url: /posts/ai-credit-extra-usage-cap-auto-topup/
mermaid: true
---

> Auto top-up charges a card while nobody is watching. If you allow only one top-up in flight and count unknown results toward the monthly cap, overlapping runs and lost responses won't start a new charge beyond the amount the user set.

> I ran the same tests on H2 and PostgreSQL 17 with Java 21, Kotlin 2.3.21, and Spring Boot 4.1.4, and the output shown here was identical on both. I ran the deliberately broken versions only on H2. Every payment response came from a fake server built with MockWebServer; I didn't test against the real Toss Payments API. The tests move a fake clock forward instead of waiting. The code is excerpted, with imports and some comments omitted. Comments, messages, and test output labels are translated from Korean.
{: .prompt-info }

## 1. Why usage and charges need separate caps

When subscribers run out of their included AI allowance, you can let them continue on credits they bought separately. I call that **extra usage** here. **Auto top-up** refills those credits with a saved card when the balance runs low.

Both need a monthly cap, but the caps limit different things.

| | Extra usage cap | Auto top-up cap |
| :--- | :--- | :--- |
| What it limits | Purchased credits used this month, converted to won | Amount charged automatically this month |
| When it's checked | When an AI request reserves credits | When a top-up order is created |
| Credits bought by hand | Counted when used | The purchase isn't counted |
| When it's reached | Reject the request | Don't charge, and notify the user |

With an extra usage cap of 5,000 KRW and an auto top-up cap of 50,000 KRW, the card can still be charged 10,000 KRW. The reverse also happens. Capping auto top-up at 10,000 KRW doesn't stop someone from using more than that if they already hold plenty of credits. A label that says only "monthly cap" doesn't tell users which one they're setting. Spell it out, as in "amount to use this month" and "amount to charge automatically this month".

Real services draw the same line. OpenAI's help page says the monthly limit on automatic reload applies only to automatic purchases, and users can still buy credits separately. Claude's help page describes the monthly spend limit as the most you're willing to spend on usage credits, with auto-reload as a separate option.

{% linkpreview "https://help.openai.com/en/articles/12642688-chatgpt-rate-card-for-plus-pro-and-business" %}

{% linkpreview "https://support.claude.com/en/articles/12429409-manage-usage-credits-for-paid-claude-plans" %}

### Both are off by default

When the included credits run out, some users expect to wait and others expect to pay and keep going. The server can't tell which, so the option that costs money should require the user to turn it on.

```sql
-- Related columns from db/migration/V1__phase1.sql and V2__phase2.sql
    extra_usage_enabled  BOOLEAN DEFAULT FALSE NOT NULL,
    monthly_cap_krw      BIGINT  DEFAULT 0     NOT NULL CHECK (monthly_cap_krw >= 0)

ALTER TABLE credit_accounts ADD COLUMN auto_topup_enabled BOOLEAN DEFAULT FALSE NOT NULL;
ALTER TABLE credit_accounts ADD COLUMN auto_topup_threshold BIGINT DEFAULT 0 NOT NULL;
ALTER TABLE credit_accounts ADD COLUMN auto_topup_target BIGINT DEFAULT 0 NOT NULL;
ALTER TABLE credit_accounts ADD COLUMN auto_topup_cap_krw BIGINT DEFAULT 0 NOT NULL;
```

The caps default to 0 KRW too. Turning a feature on without setting an amount lets it use or charge nothing. The API accepts auto top-up only when extra usage is on and the user has an active subscription. The monthly cap must cover one full refill to the target, and the target must exceed the threshold by at least 100 credits. A smaller gap would cause frequent tiny charges.

In this example, one credit is worth 10 KRW and auto top-up charges the subscription card. The amounts, the caps, and the choice of card are all example policies.

## 2. Using purchased credits only after included credits run out

A request first goes through the five-hour, weekly, and per-model limits and the monthly included credits. If it fits all of them, it uses the included credits. If any one falls short, the code checks whether extra usage is possible. I cover the limits themselves in [the post on five-hour, weekly, and per-model limits](/en/posts/ai-usage-limits-five-hour-weekly-model/).

```kotlin
// Part of reserve(), then checkExtraUsage(), in usage/AiUsageService.kt
val funding = if (limits.all { credits <= it.remaining }) CreditFunding.INCLUDED else {
    val blocked = checkExtraUsage(userId, credits, now)
    if (blocked != null) throw rejection(credits, terms.plan, limits, blocked, now)
    CreditFunding.EXTRA
}

private fun checkExtraUsage(userId: String, credits: Long, now: Instant): ExtraUsageStatus? {
    val account = accounts.find(userId)
    return when {
        !account.extraUsageEnabled -> ExtraUsageStatus.DISABLED
        spentThisMonth(userId, now) + credits * KRW_PER_CREDIT > account.monthlyCapKrw -> ExtraUsageStatus.CAP_REACHED
        ledger.available(userId, CreditFunding.EXTRA.lotTypes, now) < credits -> ExtraUsageStatus.INSUFFICIENT_CREDITS
        else -> null
    }
}
```

Each request draws from one source only. If 40 included credits remain and a request may cost 60, all 60 come from purchased credits and the 40 stay for a smaller request. Not mixing sources makes it easier to answer "why did this count as extra usage?" The cost is that extra usage can begin while a little allowance is left, so tell the user when it does.

The check and the reservation finish in one transaction that locks the user's credit account row with `FOR UPDATE`. `spentThisMonth` counts finished requests at their settled amount and running requests at their **reserved amount**. A streaming request whose cost isn't known yet therefore takes up its maximum under the cap. I explain that mechanism in [the post on hold and settle](/en/posts/ai-credit-metering-hold-settle-reset-concurrency/).

Before extra usage was turned on, requests were rejected even with 2,000 purchased credits. After turning it on with a 10,000 KRW cap and spending 5,000 KRW, the test confirmed the following:

- A request that may cost 5,010 KRW is rejected with `CAP_REACHED`.
- Of two concurrent 3,000 KRW requests, only one gets through.

## 3. Allowing one auto top-up in flight

A job runs every minute and tops up accounts whose purchased credits have dropped below the threshold. With a threshold of 200, a target of 1,000, and a balance of 100, it buys 900 credits for 9,000 KRW.

```mermaid
flowchart TD
    A["Lock account row"] --> B{"Enabled and<br/>below threshold?"}
    B -->|"Yes"| C{"No top-up<br/>in flight?"}
    C -->|"Yes"| D{"Within<br/>monthly cap?"}
    D -->|"Yes"| E["Save READY order<br/>release lock"]
    E --> F["Charge card<br/>outside the lock"]
```

A "no" at any step ends the run without a charge. Here's the code:

```kotlin
// usage/AutoTopupService.kt
/** Checks the balance, in-flight top-ups, and monthly cap under the account lock, so concurrent runs create one order. */
private fun createOrder(userId: String): PaymentOrder? = ledger.withAccountLock(userId) { now ->
    val account = accounts.find(userId)
    val setting = account.autoTopup
    val available = ledger.available(userId, CreditFunding.EXTRA.lotTypes, now)
    if (!setting.enabled || !account.extraUsageEnabled || available >= setting.thresholdCredits) return@withAccountLock null
    if (orders.existsByUserIdAndTypeAndStatusIn(userId, PaymentOrderType.AUTO_TOPUP, PaymentOrderStatus.IN_FLIGHT)) {
        return@withAccountLock null
    }
    val credits = setting.targetCredits - available
    val amount = credits * KRW_PER_CREDIT
    val month = UsageWindows.month(now)
    if (chargedBetween(userId, month) + amount > setting.monthlyCapKrw) {
        notifications.notify(
            userId, NotificationType.AUTO_TOPUP, "auto-topup-cap:${month.start}",
            "You've reached this month's auto top-up limit, so we didn't add credits.",
        )
        return@withAccountLock null
    }
    val orderId = "auto-${UUID.randomUUID()}"
    orders.saveAndFlush(
        PaymentOrder(
            orderId = orderId, userId = userId, type = PaymentOrderType.AUTO_TOPUP, amount = amount, credits = credits,
            idempotencyKey = "billing-$orderId", createdAt = now,
        ),
    )
}
```

`IN_FLIGHT` means `READY`, `CONFIRMING`, or `UNKNOWN`. That covers orders already sent to the payment provider, orders about to be sent, and orders with an unknown result.

**The account lock isn't enough by itself.** Holding it while waiting for the card payment would also tie up a DB connection, so the code saves the order, releases the lock, and then charges. The balance hasn't changed yet at that point. The next run gets the lock and still sees a balance below the threshold. The saved order is what stops the second charge.

The end of the payment can't leave a gap either. Marking the order `DONE` and granting the credits happen in one transaction. With two commits, another run could charge again in the moment when no order is in flight but the balance is still low.

This is the result of running auto top-up four times at once for one user:

```text
4 concurrent auto top-ups: charged=1 credits=1000
```

When I kept the account lock and removed only the in-flight check, all four runs charged the card and the user ended up with 4,000 credits. The monthly cap in this test is 100,000 KRW, so four charges don't reach it. A cap limits the size of the damage. It doesn't prevent duplicate charges.

### What the job lock does and doesn't do

```kotlin
// config/BillingScheduler.kt
@Scheduled(fixedDelayString = "PT1M", initialDelayString = "PT1M")
@SchedulerLock(name = "auto-topup")
fun autoTopup() = autoTopup.runAll()
```

ShedLock keeps several servers from running the same job most of the time. Its documentation warns that if a task outlasts `lockAtMostFor`, more than one process can hold the lock. The default in this example is 10 minutes, and the job handles users one by one, waiting up to 65 seconds for each payment. A run of slow payments can exceed 10 minutes. That's why the test above calls the service directly, without ShedLock. I cover extending the lock in [the post on a lightweight distributed job runner](/en/posts/lightweight-distributed-job-runner-shedlock/), and what goes wrong when a lock is released before the transaction commits in [the post on distributed locks and transaction boundaries](/en/posts/redis-distributed-lock-transaction-boundary/).

{% linkpreview "https://github.com/lukas-krecan/ShedLock" %}

## 4. Skipping a top-up that would exceed the cap

The amount charged this month comes from the orders table.

```kotlin
// usage/AutoTopupService.kt
/** Refunds don't restore the cap. Payments with an unknown result count as charged. */
private fun chargedBetween(userId: String, window: TimeWindow): Long =
    jdbc.sql(
        """SELECT COALESCE(SUM(amount), 0) FROM payment_orders WHERE user_id = ? AND type = 'AUTO_TOPUP'
           AND (status IN ('READY', 'CONFIRMING', 'UNKNOWN') OR paid_at IS NOT NULL) AND created_at >= ? AND created_at < ?""",
    ).params(userId, window.start.toDb(), window.end.toDb()).query(Long::class.java).single()
```

Once a payment is approved, `paid_at` stays set even after a refund, so refunding doesn't reopen the cap. A declined order closed as `FAILED` has no `paid_at` and isn't counted. Months follow Korean time, and an order belongs to the month it was created in, not the month its payment finished.

Say the cap is 15,000 KRW and the first top-up used 10,000 KRW. If the next one needs 9,000 KRW, you can buy only 5,000 KRW worth or buy nothing.

| Approach | Upside | Downside |
| :--- | :--- | :--- |
| Shrink the purchase to fit | Uses the full cap | Misses the target and can create tiny charges |
| Skip it and notify | Charge amounts stay predictable | Top-ups stop with some cap left |

OpenAI says a monthly limit can reduce the amount purchased, which is closer to the first approach. I chose the second. The user asked to refill to a target, and I find it easier to justify stopping and asking than charging an amount they never picked. If running out of credits is unacceptable in your service, the first may suit you better.

The test used 900 credits after the first top-up and ran the job three more times. Then it moved the clock to the first day of the next month and ran the job again.

```text
monthly cap 15000 KRW, 10000 KRW per top-up: charges this month=1 charges next month=1
```

The 10,000 KRW in the output is the first top-up. Later ones are 9,000 KRW, matching the credits used. Those three runs left only one cap notification, because its deduplication key includes the start of the month. The job runs every minute, so without that key the user would get a notification every minute.

## 5. When the card is declined or the result is unknown

Only the run that moves the order from `READY` to `CONFIRMING` sends the payment request. The result decides what happens next.

| Result | Order | Auto top-up | Monthly cap |
| :--- | :--- | :--- | :--- |
| Approved | `DONE`, credits granted | Stays on | Counted |
| Card declined | `FAILED` | Turned off, user notified | Not counted |
| No response | `UNKNOWN` | Stays on, but blocks the next top-up | Counted |

```kotlin
// usage/TopupOrderHandler.kt
/** Turns auto top-up off so a declined card isn't charged over and over. */
override fun onFailed(order: PaymentOrder) {
    if (order.type != PaymentOrderType.AUTO_TOPUP) return
    accounts.disableAutoTopup(order.userId)
    notify(order, "Your auto top-up payment failed, so we turned auto top-up off. Check your card and turn it back on.")
}
```

A declined subscription renewal is [retried a day later](/en/posts/billing-key-subscription-renewal-retry-cancel/), but auto top-up turns off right away. The balance is still below the threshold after a decline, so leaving it on would charge the same card again a minute later. `onFailed` runs inside the transaction that marks the order `FAILED`. Other runs see the order leave the in-flight set and the setting turn off at the same time, so no new order can slip in between.

If the response is lost, the payment may have gone through. A new order would carry a new idempotency key, so the provider wouldn't recognize it as a duplicate. The code waits until a lookup settles the existing order. In the test, with a 1-second read timeout and an approval delayed by 1.5 seconds, the order became `UNKNOWN` and another run didn't charge. A later lookup found the approval and granted 1,000 credits, with one approval in total.

### Orders that never reached the provider

If the request never reached the provider, a lookup finds no payment. My first version left such an order in `UNKNOWN` forever. It never left the in-flight set, so every later top-up was blocked. Now, if the lookup still returns `404 NOT_FOUND_PAYMENT` 10 minutes after the last status change, the order closes as failed. From there it's handled like a declined card.

```text
auto top-up that never reached Toss: after 11 minutes autoTopupEnabled=false
```

Once the user turned auto top-up back on, the next charge succeeded.

> I couldn't confirm that the real Toss Payments API returns the same 404 for unapproved orders. If a payment is approved after the order was closed at 10 minutes, its amount is missing from the cap calculation. When the user turns auto top-up back on and it charges again, that's a double charge, and the total can exceed the cap. In production, it's safer to keep looking up closed orders for a while.
{: .prompt-warning }

## 6. The bug that recharged right after a refund

Auto top-up asks whether the balance is below the threshold. But using AI isn't the only thing that lowers a balance. Refunding an auto top-up does too.

My first version didn't touch the setting during a refund, which allowed this sequence:

1. Auto top-up charges 10,000 KRW and grants 1,000 credits.
2. The user gets a full refund, and the balance drops to 0.
3. The job sees that 0 is below the threshold of 200 and charges 10,000 KRW again.

When I restored the old behavior and ran the test, the auto top-up right after the refund ended in `DONE`. It recharged the card of a user who had just asked for their money back. Every safeguard so far had worked correctly. No top-up was in flight, and the cap wasn't exceeded.

A refund is hardly a request to keep topping up. So when a user asks to refund a top-up, the code turns auto top-up off.

```kotlin
// usage/TopupOrderHandler.kt
/** Turns auto top-up off so the lower balance after a refund doesn't trigger another charge. */
override fun onRefundRequested(order: PaymentOrder) = accounts.disableAutoTopup(order.userId)
```

```text
rerun right after refunding an auto top-up: result=null autoTopupEnabled=false
```

This happens **in the transaction that reserves the credits to refund**, not after the refund completes. Reserving them already lowers the available balance. If you wait for the refund to finish, the job can charge the card while you're waiting for the provider. If the provider rejects the refund, the credits come back but auto top-up stays off. I'd rather make the user turn it back on than charge them when they don't want it. The refund flow itself is in [the post on idempotent partial refunds](/en/posts/credit-partial-refund-subscription-refund-idempotency/).

The same thing can happen when an operator takes purchased credits back. I added the same step to that code, and the test confirmed that auto top-up doesn't run after 900 of 1,000 credits are revoked.

Look for other paths that lower the balance as well. I found these two by reading the code and haven't tested them:

- **Expiry:** Auto top-up also runs when purchased credits expire and the balance falls below the threshold. Decide whether to charge someone who hasn't used the service all month.
- **Large reservations:** Credits held by a running request don't count as available. A request that reserves a lot and uses little can trigger a top-up, and the balance can end up above the target when the unused part comes back.

## 7. What to check before you ship it

If users can pay on screen when they run low, it's simpler to start without auto top-up. Add it for cases where stopping midway hurts, such as long jobs that run on the server.

The example has these limits. I tested the first one. I found the others in the code and didn't reproduce them.

- **Orders that were never sent:** If the server dies right after saving a `READY` order, the next top-up is blocked. The hourly subscription job closes such orders once they're more than 10 minutes old, then turns auto top-up off and notifies the user, as it does for a declined card. Nothing is charged, but top-ups can stop for a little over an hour, and the user has to turn them back on.
- **Late setting changes:** Lowering the cap or turning auto top-up off after an order is created doesn't stop that payment. Show users when a top-up is in progress.
- **When the subscription is read:** The subscription status and billing key are read before the account lock. If the subscription ends or the card changes at that moment, the charge can use the old information. A subscription set to cancel stays `ACTIVE` until the hourly job or the user's next request ends it, so auto top-up can still run shortly after the period is over.

What this design protects is **the monthly total of automatic charges**. It doesn't include the subscription fee or credits bought by hand, so don't describe it as a cap on everything the card is charged in a month.

- [ ] The screen separates the usage cap from the automatic charge cap.
- [ ] Extra usage and auto top-up are off by default and can't do anything without a cap.
- [ ] You've tested that concurrent runs charge once even without the job lock.
- [ ] Payments with an unknown result count toward the cap and block new charges until they're settled.
- [ ] For each path that lowers the balance without usage, such as refunds, revocations, and expiry, you've decided whether to charge again.
