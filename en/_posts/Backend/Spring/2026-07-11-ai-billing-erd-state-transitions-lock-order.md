---
title: "Designing the ERD, states, and lock order for AI billing"
description: "Keep orders, subscriptions, and credits consistent with explicit states, conditional updates, and one lock order, plus the refund path that breaks the order."
date: 2026-07-11 12:00:00 +0900
tags: [spring-boot, kotlin, database, transaction, concurrency]
alt_url: /posts/ai-billing-erd-state-transitions-lock-order/
mermaid: true
redirect_from:
  - /posts/ai-payment-system-architecture-erd-state-machine-design/
---

> One confirmed payment changes an order, a subscription, credits, and a ledger together. In this design, I first decide when each state may change, then lock rows in one order: order, subscription, credit account. One refund path doesn't follow that order. I also look at why it's safe today and what would turn it into a deadlock.

> This is the design of an example built with Java 21, Kotlin 2.3.21, and Spring Boot 4.1.4. I describe database behavior for PostgreSQL 17 at its default isolation level, Read Committed. In the tests, every payment response came from a fake server built with MockWebServer; I didn't test against the real Toss Payments API. The code is excerpted, with comments and messages translated from Korean.
{: .prompt-info }

## 1. What goes wrong when one payment changes several tables

Suppose a renewal payment for a 10,000 KRW monthly subscription is approved. The server has to change four things:

- Mark the order as paid.
- Move the subscription to its next cycle.
- Clear the leftover credits and grant new ones.
- Record the grant in the ledger.

Putting these in one transaction prevents a partial save. But other requests arrive at the same moment. The customer clicks cancel, an AI request reserves credits, and a reconciliation batch checks the same order again. Three things can go wrong:

| Situation | Result | Rule you need |
| :--- | :--- | :--- |
| The approval response and the batch both apply the same payment | Credits are granted twice | Only the caller that changed the state grants |
| Two operations lock the subscription and the credits in opposite orders | They wait on each other until one fails | Everyone locks in the same order |
| The provider never responds | You took the money but recorded a failure | Store "unknown" as a state |

So I settled four rules before building features:

1. Each table owns one kind of fact, and its allowed state changes are written down.
2. Only the caller that changed a state does the follow-up work.
3. Code that changes several rows locks them in this order: **order → subscription → credit account**.
4. The payment provider is called outside any transaction, and an unknown result is stored as unknown.

## 2. How orders, subscriptions, and credits relate

Here are the six tables that decide where money and credits go. The full schema has more.

```mermaid
%%{init: {"er": {"minEntityWidth": 60, "minEntityHeight": 40, "entityPadding": 8, "nodeSpacing": 30, "rankSpacing": 50}}}%%
erDiagram
    subscriptions |o..o{ payment_orders : "charges"
    payment_orders |o..o| credit_lots : "grants"
    payment_orders ||..o{ credit_refunds : "refunded by"
    credit_accounts ||--o{ credit_lots : "owns"
    credit_accounts ||--o{ credit_holds : "reserves"
    credit_lots ||--o{ credit_refunds : "taken back by"
```

Solid lines have a foreign key. Dashed lines don't: the subscription ID, the order ID, and the `paymentKey` are stored as plain values. The database won't stop a wrong value there, so the server only generates these values itself or copies them from rows it already saved. Lots created without a payment, such as free grants and rollovers, have no order.

| Table | The fact it owns |
| :--- | :--- |
| `payment_orders` | How much you charged and whether it was paid. Signups, renewals, upgrades, and top-ups all live here |
| `subscriptions` | Which terms apply now, and which cycle the customer is in |
| `credit_accounts` | One row per user. Holds usage-limit settings and serves as the row to lock before changing credits |
| `credit_lots` | How much is left in each batch of credits, since batches expire on different dates |
| `credit_holds` | How many credits an in-progress AI request has set aside |
| `credit_refunds` | How far one refund request has gotten |

I left out the ledger (`ledger_entries` and `ledger_lines`), an append-only record of every credit change. `credit_hold_allocations` records how much each hold took from which lot. [Building AI credits with a double-entry ledger](/en/posts/ai-credit-double-entry-ledger-fefo/) covers how the ledger and the lots fit together.

Two decisions matter most in this structure.

**Orders and subscriptions have separate states.** If the subscription table had a "payment in progress" state, renewals, retries, and upgrades would compete for that one column. With a separate order, the subscription only says whether the customer can use the service, and the order only says what happened to the payment. When one renewal is declined twice, there's still one subscription row, with two order rows for that cycle.

**One account row is the lock for all of a user's credits.** Spending a single credit means reading and choosing among several lots. If you locked lots one by one, you'd have to define another order for every operation. Locking one row per user first protects the lots, holds, and limits beneath it. The cost is that one user's credit operations run one at a time.

## 3. State transitions, including "unknown"

This is the main path of an order:

```mermaid
flowchart TD
    A["READY<br/>Created"] --> B["CONFIRMING<br/>Sent to provider"]
    B -->|"No response"| C["UNKNOWN<br/>Result unknown"]
    B -->|"Approved"| D["DONE<br/>Paid"]
    C -->|"Approval found"| D
    C -->|"Failure found"| F["FAILED<br/>Not paid"]
    B -->|"Declined"| F
    D -->|"Refund"| E["CANCELED<br/>Fully canceled"]
```

I dropped some arrows to keep the diagram small. One function in the code holds the full list of allowed changes.

```kotlin
// payment/PaymentOrder.kt, PaymentOrderStatus
fun canTransitionTo(next: PaymentOrderStatus): Boolean = next in when (this) {
    READY -> setOf(CONFIRMING, DONE, FAILED, CANCELED)
    CONFIRMING -> setOf(DONE, FAILED, UNKNOWN, CANCELED)
    UNKNOWN -> setOf(CONFIRMING, DONE, FAILED, CANCELED)
    // Recovery path: we recorded a failure, but a provider lookup confirmed the approval
    FAILED -> setOf(DONE)
    DONE -> setOf(PARTIAL_CANCELED, CANCELED)
    PARTIAL_CANCELED -> setOf(PARTIAL_CANCELED, CANCELED)
    CANCELED -> emptySet()
}
```

`FAILED` isn't final, because an approval can turn up after you've closed the order as failed. `DONE`, on the other hand, only moves toward cancellation. That property comes back in section 6, where I check the refund's lock order.

The other states are simpler:

| Record | Allowed changes |
| :--- | :--- |
| Subscription | `INCOMPLETE` → `ACTIVE`, `CANCELED`<br/>`ACTIVE` → `PAST_DUE`, `CANCELED`<br/>`PAST_DUE` → `ACTIVE`, `CANCELED`<br/>`CANCELED` → `ACTIVE` (only when a first payment closed as failed turns out to be approved) |
| Hold | `HOLDING` → `SETTLED`, `RELEASED`, `EXPIRED` |
| Refund | `PENDING` → `DONE`, `FAILED`, `UNKNOWN`<br/>`UNKNOWN` → `DONE`, `FAILED` |

Unlike orders, subscription changes aren't listed in one function. A successful renewal leaves the subscription `ACTIVE` and only advances its cycle, so it checks the cycle rather than the state. Section 7 covers the problem with coming back from `CANCELED`. [Handling renewal, retries, and cancellation](/en/posts/billing-key-subscription-renewal-retry-cancel/) covers what triggers each subscription change, and [Metering AI usage](/en/posts/ai-credit-metering-hold-settle-reset-concurrency/) covers holds.

### Decide what to block while you don't know

The provider call runs outside the transaction. Inside one, you'd keep a database connection and row locks for as long as the response takes. I measured how that drains the pool in [Keeping payment confirmation outside the DB transaction](/en/posts/ai-payment-toss-confirm-pipeline-connection-isolation/).

That leaves a window where you've sent the request but haven't saved a result. If you record a timeout as a failure, the user may pay again and be charged twice. If you record it as a success, you may grant credits nobody paid for. That's why `UNKNOWN` exists.

A name isn't enough, though. You also have to decide **what other operations must not do** in the meantime:

| Unfinished state | What it blocks |
| :--- | :--- |
| Subscription order in `READY`, `CONFIRMING`, or `UNKNOWN` | Cancellation, card changes, plan changes, new charges |
| Refund in `PENDING` or `UNKNOWN` | Spending the credits set aside. For a subscription payment, also subscription changes and charges |
| Subscription in `INCOMPLETE` | Another signup by the same user |

Row locks are released at commit, so stored states do the protecting while you wait for the provider. **Locks guard the short steps, and saved states guard the long ones.** Payments and refunds get out of `UNKNOWN` in different ways. For refunds, see [Idempotent partial refunds](/en/posts/credit-partial-refund-subscription-refund-idempotency/).

## 4. When to use a conditional UPDATE and when to lock

If you read a state, compare it, and then save, two requests can read the same state and both save. For orders, I compare and change in one SQL statement. This is often called compare-and-set (CAS).

```kotlin
// payment/PaymentOrder.kt, PaymentOrderRepository
@Modifying(clearAutomatically = true, flushAutomatically = true)
@Query(
    """update PaymentOrder o set o.status = :to, o.failureCode = :failureCode, o.updatedAt = :now
       where o.orderId = :orderId and o.status in :from""",
)
fun transition(
    orderId: String,
    from: Collection<PaymentOrderStatus>,
    to: PaymentOrderStatus,
    failureCode: String?,
    now: Instant,
): Int
```

A count of 1 means this call changed the state. A count of 0 means someone else got there first. Approvals use `markDone()`, which has the same condition and also stores the `paymentKey`. Refund rows change the same way. Only the caller that gets 1 from `markDone()` grants credits, and only the caller that changes the refund to `DONE` takes them back.

When two of these `UPDATE`s overlap, the second waits for the first transaction to finish. Under Read Committed, PostgreSQL then checks the `WHERE` clause again on the updated row. If the order is already `DONE`, it no longer matches and the count is 0. Under Repeatable Read, you get a serialization error instead of 0, so you need a different retry strategy.

{% linkpreview "https://www.postgresql.org/docs/17/transaction-iso.html" %}

Not every state changes this way. It depends on whether one row holds everything the decision needs.

| Record | Method | Why |
| :--- | :--- | :--- |
| Orders, refunds | Conditional `UPDATE` | The previous state is all you need to check |
| Subscriptions | Lock the row with `FOR UPDATE`, then read it again | The decision also needs the cancellation flag, the cycle, and any open orders and refunds |
| Credits, holds | Lock the account row with `FOR UPDATE` | The decision needs totals across lots and holds |

For subscriptions and accounts, the code reads the values again **after** it gets the lock. Anything read earlier may have changed while it waited. Under Read Committed, a query that runs after the lock is acquired sees what the previous transaction committed. [Enforcing AI usage limits](/en/posts/ai-usage-limits-five-hour-weekly-model/) shows how this breaks at a higher isolation level.

## 5. The lock order, followed through a renewal

A deadlock happens when two transactions each wait for a lock the other holds. PostgreSQL detects it and aborts one of them. Its docs recommend having all code acquire locks in a consistent order, and they warn against holding transactions open for long periods.

{% linkpreview "https://www.postgresql.org/docs/17/explicit-locking.html" %}

The order here is order → subscription → credit account. Confirming a payment naturally flows that way, so I made it the rule. Keep in mind that `SELECT ... FOR UPDATE` isn't the only thing that locks. **A conditional `UPDATE` also locks the row it changes until commit.** Changing an order's state therefore belongs in the lock order too.

When a renewal payment is approved, one transaction does the following:

1. Change the order to `DONE`. If the count is 0, stop here.
2. Lock the subscription row and move it to the next cycle.
3. Lock the account row, reset the credits, and grant new ones.
4. Add the ledger entries and commit.

A handler for each order type does steps 2 and 3.

```kotlin
// subscription/SubscriptionOrderHandler.kt
override fun onCompleted(order: PaymentOrder) {
    val sub = subscriptions.lock(order.subscriptionId!!)
    // ... omitted: read the order's terms, handle and return for prorated upgrades, compute the start time
    check(subscriptions.advance(sub.id, cycle, contract, start)) { "Subscription cycle mismatch: ${order.orderId}" }
    val policy = if (isPlanChange) CreditResetPolicy.HardReset else sub.resetPolicy
    ledger.reset(
        order.userId, policy, order.credits, creditExpiry(contract.interval.creditPeriodEnd(start, 1)), order.orderId, source,
    )
}
```

`lock()` is a `SELECT ... FOR UPDATE`, and `ledger.reset()` locks the account row inside. `creditExpiry()` adds three days to the end of the period, so credits due to carry over don't expire before a late renewal. `advance()` has a `WHERE current_cycle = :cycle - 1` condition. If the cycle doesn't match, the exception rolls back everything, including the order's `DONE`. You never end up with a paid order and an unchanged subscription.

Other operations lock only the rows they need. I went through the source for paths that change two or more of these rows. All but the last three follow the same order. Parentheses mark rows that are locked only in some cases.

| Operation | Lock order |
| :--- | :--- |
| Subscription payment confirmed, failed, or canceled before approval was confirmed | order → subscription → (account) |
| Top-up confirmed; auto top-up failed or canceled before approval was confirmed | order → account |
| Subscription ended, monthly grant on an annual plan | subscription → account |
| Refund requested | (subscription) → account → insert new refund |
| Refund declined | (subscription) → account → refund |
| Subscription charge started | subscription → insert new order |
| Auto top-up started | account → insert new order |
| **Refund completed** | (subscription) → account → refund → **order** |

Webhooks insert an event row first and then follow the same order, starting with the order row. Reserving and settling an AI request locks only the account, and so do credit adjustments by an operator. If a scheduled cancellation is due, the code ends that subscription in a separate transaction before the reservation, so it never locks a subscription while holding the account.

In the last three rows, the order comes late. Two of them insert a new row. Other transactions can't see an order before it's committed, so nobody can be holding it while waiting for the subscription or the account. Two inserts with the same order ID can't collide either: subscription charges are serialized by the subscription lock, and auto top-ups generate a new ID each time. The last row changes an order that already exists, so it needs a closer look.

## 6. The refund path that runs in reverse

Here's a subscription refund from start to finish:

1. **Request:** Lock the subscription and the account. Check the refund rules, set the credits aside, save the refund as `PENDING`, and commit.
2. **Provider call:** Request the cancellation with no transaction open. The `PENDING` state blocks subscription changes and charges in the meantime.
3. **Completion:** Lock the subscription and the account again. Only the call that changes the refund to `DONE` takes back the credits, marks the order as canceled, and ends the subscription if the refund was in full.

This is the completion code:

```kotlin
// ledger/CreditRefundService.kt
private fun complete(refund: Refund): RefundResult =
    finish(refund, RefundStatus.DONE, null) {
        ledger.reverseReserved(refund.userId, refund.lotId, refund.credits, refund.cancelAmount, refund.id.toString())
        val fullyCanceled = completedRefundAmount(refund.orderId) == orders.findByOrderId(refund.orderId)!!.amount
        completion.transition(
            refund.orderId,
            if (fullyCanceled) PaymentOrderStatus.CANCELED else PaymentOrderStatus.PARTIAL_CANCELED,
        )
        if (fullyCanceled) orders.findByOrderId(refund.orderId)!!.let { completion.handlerOf(it).onFullyRefunded(it) }
    }

private fun finish(
    refund: Refund,
    to: RefundStatus,
    code: String?,
    effect: (Instant) -> Unit,
): RefundResult = tx.inTx {
    orders.findByOrderId(refund.orderId)!!.let { completion.handlerOf(it).lockForRefund(it) }
    ledger.withAccountLock(refund.userId) { now ->
        if (setStatus(refund, to, code)) effect(now)
        RefundResult(refund.id, load(refund.id).status, refund.credits, code)
    }
}
```

`lockForRefund()` locks the subscription row for a subscription payment and does nothing for a top-up. The order lookup on the first line of `finish()` is a plain read that takes no lock. The order row isn't locked until `completion.transition()`, after the account. That's the **reverse** of confirming a payment.

For a deadlock, another transaction would have to hold **the same order** while waiting for the subscription or the account. Only three methods change an order and then move on to those rows: the ones that complete a payment, fail it, or cancel it before approval was confirmed. They change the state only when the order is `READY`, `CONFIRMING`, `UNKNOWN`, or `FAILED`. A refund starts only from `DONE` or `PARTIAL_CANCELED`, and an order that has reached `DONE` never returns to those four states. If a confirmation arrives again for an order being refunded, it gets a count of 0 and stops before it reaches the subscription lock.

So what protects this path is **the state rules**, not the lock order. If the rules change, the safety goes with them. For example, when a payment is canceled in the provider's dashboard, the [webhook handler](/en/posts/toss-payments-webhook-duplicate-order-external-cancel/) only changes the order's state today and leaves the credits to staff. If you made it take the credits back automatically, the webhook would lock order → account while a refund locks account → order. Two of those on the same order could deadlock.

If you plan to add something like that, change refund completion to lock the order first. The exception disappears, and you no longer have to reason about state combinations. If you keep an exception, write down why it's safe next to the code. The example does this in a comment on the method that locks rows for a refund: it says why the order comes last and what that depends on.

> I reached this conclusion by reading every lock point in the source. I also ran a test that mixes payments, refunds, renewals, cancellations, and more for one user, and PostgreSQL counted zero deadlocks. That test doesn't include webhooks, and in the recorded run a subscription refund succeeded only once in 40 rounds, so it doesn't prove that deadlocks can't happen. [Verifying billing concurrency on PostgreSQL](/en/posts/billing-h2-to-postgresql-concurrency-verification/) covers the method and its limits.
{: .prompt-info }

## 7. The gap between read and update, and a checklist

Even with an order and state rules, gaps can remain. Reading the source again, I found two in the batch that cleans up abandoned signups. I overlapped the batch with another transaction so that it committed after the batch had picked its targets, and both reproduced on H2 and PostgreSQL.

| What the batch read | What happened in between | Before the fix | After the fix |
| :--- | :--- | :--- | :--- |
| A `READY` order older than 10 minutes | A payment request started | Order `FAILED` | Order stays `CONFIRMING` |
| An `INCOMPLETE` subscription older than 10 minutes | The first payment was confirmed | Subscription `CANCELED` | Subscription stays `ACTIVE` |

The second test didn't run a full payment confirmation. It only overlapped the step that moves the subscription to its next cycle.

In the first case, the batch read `READY` orders, but its `UPDATE` also accepted `CONFIRMING` and `UNKNOWN`. I narrowed the condition to `READY`. In the second, it only checked that the subscription wasn't already `CANCELED` before ending it. Now it locks the subscription, then checks its state and any payment in progress again.

```kotlin
// subscription/SubscriptionBillingService.kt
private fun endIfStillAbandoned(id: Long) = tx.inTx {
    val abandoned = subscriptions.lock(id).status == SubscriptionStatus.INCOMPLETE &&
        !orders.existsBySubscriptionIdAndStatusIn(id, PaymentOrderStatus.IN_FLIGHT)
    if (abandoned) subscriptions.end(id, clock.now())
}
```

Both already used a conditional `UPDATE`, and it didn't help. **If the condition you read with differs from the condition you update with, CAS and locks still leave a gap.**

One gap is still open. If an approval turns up after the first payment was closed as failed, the `CANCELED` subscription becomes `ACTIVE` again. If the user has signed up again by then, the one-subscription-per-user constraint rolls the change back. You have the money, but the order stays `FAILED`, so someone has to refund it. The example doesn't look up `FAILED` orders again, so it wouldn't find such an approval on its own. When I had the fake provider approve late and sent the webhook from the test, the new subscription stayed active and the old order stayed `FAILED`, as expected. A real service needs a regular process that compares the provider's transactions with its orders.

Not every service needs this structure. If you only take one-time payments and the order is the only row that changes, a conditional `UPDATE` is enough. Define a lock order once other rows, such as subscriptions or credits, change along with it. For choosing between pessimistic and optimistic locks in JPA, see [Choosing JPA locking strategies for DDD aggregates](/en/posts/ddd-aggregate-transaction-locking-strategies/).

- [ ] Is the list of allowed next states written in one place?
- [ ] Does only the call that changed the state grant or take back credits?
- [ ] Have you decided what to block while a result is unknown?
- [ ] Does your lock order include the locks taken by conditional `UPDATE`s?
- [ ] For each path that breaks the order, did you record why it's safe and what would break it?
- [ ] Does each `UPDATE` check the same state you read?
