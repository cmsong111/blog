---
title: "Keeping Toss Payments confirmation outside the DB transaction"
description: "Reproduce connection pool exhaustion caused by a payment call inside a transaction, then recover lost responses exactly once with UNKNOWN, retries, and lookups."
date: 2026-07-12 12:00:00 +0900
tags: [spring-boot, kotlin, transaction, concurrency, rest-client]
alt_url: /posts/ai-payment-toss-confirm-pipeline-connection-isolation/
mermaid: true
redirect_from:
  - /posts/ai-payment-toss-confirm-subscription-webhook-implementation/
---

> If you call a payment confirmation API inside `@Transactional`, the request holds a DB connection for as long as the provider takes to answer. Moving the call out fixes the pool, but you then need an `UNKNOWN` state and a way to apply a lost response only once.

> I ran this on Java 21, Kotlin 2.3.21, and Spring Boot 4.1.4. Every Toss Payments response came from a fake server built with MockWebServer; I didn't test against the real API. The code is excerpted, with imports and some comments omitted. Comments, messages, and test output labels are translated from Korean.
{: .prompt-info }

## 1. The connection held while waiting for confirmation

Toss Payments is a Korean payment provider with a two-step flow. The customer authenticates in a payment window, and then your server confirms the payment with an API call. Suppose you sell 1,000 AI credits for 10,000 KRW. Your server receives `paymentKey`, `orderId`, and `amount`, calls the confirmation API, marks the order as done, and grants the credits.

The order status and the credits must change together, so wrapping everything in one transaction looks natural:

```kotlin
// payment/PaymentConfirmService.kt (for comparison only, not for production)
@Transactional
fun confirmInsideTransaction(orderId: String, paymentKey: String, amount: Long): ConfirmOutcome {
    acquire(orderId, paymentKey, amount) ?: return current(orderId)
    val payment = toss.confirm(paymentKey, orderId, amount, "confirm-$orderId")
    completion.complete(orderId, payment)
    return ConfirmOutcome(completion.status(orderId), true)
}
```

This method borrows a HikariCP connection when it starts and returns it when it ends. `toss.confirm()` doesn't touch the database, but the connection stays tied to the request. If the provider takes 500 ms to respond, the connection is held for more than 500 ms.

Once as many requests as the pool size are waiting on the provider, no connections are left. The next request waits until `connection-timeout` and fails. Any API that shares the pool waits too, even a simple read that has nothing to do with payments.

I reproduced this with a small pool:

| Condition | Value |
| :--- | ---: |
| HikariCP `maximum-pool-size` | 4 |
| HikariCP `connection-timeout` | 400 ms |
| Response delay on the fake Toss server | 500 ms |
| Concurrent confirmations, each for a different order | 8 |

Four requests took all the connections. The other four couldn't get one within 400 ms, so they never started a transaction and failed with `CannotCreateTransactionException`. The provider wasn't down. A slow response alone failed half of the requests.

A larger pool absorbs more concurrent requests, but the number of connections you need still depends on someone else's response time. I covered how to choose a pool size in [Sizing HikariCP connection pools](/en/posts/hikaricp-connection-pool-sizing/).

There's a second problem. If the provider approves the payment but the response times out, the exception rolls the transaction back. The order returns to `READY`, and nothing records that you asked for confirmation. A DB rollback can't undo an approval that already happened at the provider.

## 2. Splitting confirmation into three steps

The fix is to call the provider between two separate DB transactions.

```mermaid
sequenceDiagram
    participant S as Server
    participant D as DB
    participant T as Toss Payments
    S->>D: Begin transaction 1
    S->>D: Check amount, save CONFIRMING
    S->>D: Commit (release connection)
    S->>T: Request confirmation
    T-->>S: Response or timeout
    S->>D: Begin transaction 2
    S->>D: Save result, grant credits
    S->>D: Commit (release connection)
```

1. The first transaction checks the amount, moves the order to `CONFIRMING`, and commits.
2. The server calls the provider without holding a connection.
3. The second transaction saves the result. If the payment was approved, it also grants the credits.

```kotlin
// payment/PaymentConfirmService.kt
fun confirmWithSeparatedTransactions(orderId: String, paymentKey: String, amount: Long): ConfirmOutcome {
    val order = tx.inTx { acquire(orderId, paymentKey, amount) } ?: return current(orderId)
    val status = executor.execute(orderId, isRetry = false) {
        toss.confirm(paymentKey, orderId, amount, order.idempotencyKey)
    }
    return ConfirmOutcome(status, true)
}

// config/BillingConfig.kt
fun <T> TransactionTemplate.inTx(block: () -> T): T = execute { block() }
```

`tx` is an injected `TransactionTemplate`. `executor.execute()` calls the provider and saves the result; section 5 shows its code.

Putting `@Transactional` on `acquire()` wouldn't work here. In Spring's default proxy mode, only calls that pass through the proxy get a transaction. A method that calls another method of the same class bypasses the proxy, so the annotation has no effect. You could move the method to another bean. I prefer `TransactionTemplate` here because one method shows where each commit and the provider call happen.

{% linkpreview "https://docs.spring.io/spring-framework/reference/data-access/transaction/declarative/annotations.html" %}

Two things can still keep the connection busy after the split:

- **An outer transaction:** By default, `TransactionTemplate` joins a transaction that already exists. If the caller of `confirmWithSeparatedTransactions()` has `@Transactional`, the steps merge back into one.
- **Open Session in View:** By default, a Spring Boot web application keeps the `EntityManager` open until the request ends. [Spring's Hibernate adapter](https://docs.spring.io/spring-framework/docs/current/javadoc-api/org/springframework/orm/jpa/vendor/HibernateJpaVendorAdapter.html) also defaults to a mode in which the session keeps its connection. The connection may therefore stay out of the pool after the first transaction commits. The example sets `spring.jpa.open-in-view=false`.

## 3. Measurements before and after the split

I ran both methods under the conditions from section 1. I read the active connection count from HikariCP while the fake server was delaying its responses.

| Metric | Call inside the transaction | Separate transactions |
| :--- | ---: | ---: |
| Confirmed payments | 4 | 8 |
| Requests that got no connection | 4 | 0 |
| Active connections while waiting on the provider | 4 | 0 |
| Time until all 8 requests ended | 524 ms | 522 ms |

After the split, there were zero active connections even with all eight requests waiting on the provider. Other APIs could use the whole pool during that time.

The total time barely changed, because the split doesn't make the provider faster. Response time alone won't reveal this problem. Watch failed requests and the pool's active and pending connections as well.

These numbers come from H2. PostgreSQL 17 gave the same success and connection counts, with times of 550 ms and 557 ms. I chose a tiny pool to make exhaustion visible, so don't read the numbers as production performance. The test called the service directly, which means it doesn't cover web requests with Open Session in View turned on.

## 4. Blocking tampered amounts and concurrent confirmations

Before calling the provider, check two things: the amount matches the original order, and no other request is already processing it.

The `amount` value comes back through the browser, so a user can change it. Toss Payments tells you to store the order ID and amount on your server before requesting the payment and to compare them before confirming it. Its payment flow guide is in Korean.

{% linkpreview "https://docs.tosspayments.com/guides/v2/get-started/payment-flow" %}

```kotlin
// payment/PaymentConfirmService.kt
private fun acquire(orderId: String, paymentKey: String, amount: Long): PaymentOrder? {
    val order = orders.findByOrderId(orderId) ?: throw NoSuchElementException("Order not found: $orderId")
    if (order.amount != amount) throw AmountMismatchException(orderId)
    return order.takeIf { orders.acquireForConfirm(orderId, paymentKey, amount, clock.now()) == 1 }
}
```

```kotlin
// payment/PaymentOrder.kt, PaymentOrderRepository
@Modifying(clearAutomatically = true, flushAutomatically = true)
@Query(
    """update PaymentOrder o set o.status = com.namju.billing.payment.PaymentOrderStatus.CONFIRMING,
       o.paymentKey = :paymentKey, o.updatedAt = :now
       where o.orderId = :orderId and o.amount = :amount
         and o.status = com.namju.billing.payment.PaymentOrderStatus.READY""",
)
fun acquireForConfirm(orderId: String, paymentKey: String, amount: Long, now: Instant): Int
```

A conditional `UPDATE` stops concurrent requests. The status changes to `CONFIRMING` only if it's still `READY`, so exactly one request gets an update count of 1. A request that gets 0 returns the current status without calling the provider. Reading the status first and comparing it in application code isn't enough, because two requests can both read `READY`. The check and the change must happen in one SQL statement.

The same statement saves `paymentKey`. You need it to repeat the request if the response is lost.

```text
Tampered amount (10000->100): pgCalls=0 local=READY
10 concurrent threads: confirmingAcquired=1 rejected=9 pgCalls=1 local=DONE credits=1000
```

The request that changed the amount from 10,000 KRW to 100 KRW was rejected with no provider calls. When 10 threads confirmed the same order, one of them called the provider and the user received 1,000 credits once.

The controller also checks that the order belongs to the signed-in user. A matching amount doesn't give someone the right to confirm another user's order.

## 5. Recording a lost response as UNKNOWN

After the split, there's a window in which the provider has approved the payment but your database doesn't know it. If you save a timeout as a failure there, the customer has paid and received nothing. If they try again with a new order, they may pay twice.

So the result needs three outcomes: success, failure, and unknown.

| What came back | Saved status | Why |
| :--- | :--- | :--- |
| A response with payment status `DONE` | `DONE` | Approval is confirmed |
| A clear 4xx rejection of the first request | `FAILED` | Treated as not approved |
| Timeout, dropped connection, or 5xx | `UNKNOWN` | The provider may have processed it |
| 408, 409, 429, or a code in `AMBIGUOUS_CODES` below | `UNKNOWN` | It may be finished, still in progress, or a temporary error |
| A 4xx rejection of a retry | `UNKNOWN` | It doesn't prove the first request failed |

```kotlin
// payment/TossPaymentsClient.kt, TossApiException
val definitive: Boolean
    get() = status in 400..499 && status !in setOf(408, 409, 429) && code !in AMBIGUOUS_CODES

val paymentNotFound: Boolean get() = status == 404 && code == "NOT_FOUND_PAYMENT"

private companion object {
    val AMBIGUOUS_CODES = setOf(
        "ALREADY_PROCESSED_PAYMENT", "ALREADY_COMPLETED_PAYMENT", "ALREADY_PROCESSING_REQUEST", "ALREADY_REFUNDING_PAYMENT",
        "ALREADY_CANCELED_PAYMENT", "ALREADY_REFUND_PAYMENT",
        "PROVIDER_ERROR", "CARD_PROCESSING_ERROR", "FORBIDDEN_CONSECUTIVE_REQUEST",
    )
}
```

```kotlin
// payment/PaymentConfirmService.kt, PaymentExecutor
fun execute(orderId: String, isRetry: Boolean, pgCall: () -> TossPayment): PaymentOrderStatus {
    val payment = try {
        pgCall()
    } catch (e: TossApiException) {
        // A rejected retry doesn't prove that the first request failed, so leave it to reconciliation.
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
```

The client throws `TossAmbiguousException` when it can't read a complete HTTP response. Without a timeout, the thread would keep waiting and never reach that branch. The example uses a 2-second connect timeout. Read timeouts are 30 seconds for confirmation, 65 seconds for automatic billing-key charges, and 5 seconds for lookups. See [Configuring Spring RestClient timeouts and connection pools](/en/posts/restclient-timeout-connection-pool/) for the setup.

`ALREADY_REFUNDING_PAYMENT`, `ALREADY_CANCELED_PAYMENT`, and `ALREADY_REFUND_PAYMENT` are there for refunds, which use the same client and shouldn't assume a result either. The lookup in section 6 uses `paymentNotFound`.

Don't treat every 4xx as a final failure. The confirmation errors that Toss Payments lists include `400 PROVIDER_ERROR`, a temporary error, and `400 ALREADY_PROCESSING_REQUEST`, which means the request is already being processed. By status code alone they look like rejections, but the example saves them as `UNKNOWN` and checks again. Go through the error list and add any code that doesn't settle the result to `AMBIGUOUS_CODES`.

{% linkpreview "https://docs.tosspayments.com/reference/error-codes" %}

Don't tell the customer that the payment failed, either. The example API returns `202 Accepted` for `UNKNOWN` and `CONFIRMING`. The page should say that the payment is being checked and keep the customer from paying again.

## 6. Applying the result once with retries and lookups

There are two ways to find out what happened to an `UNKNOWN` order.

### Retry with the same idempotency key

Toss Payments accepts an `Idempotency-Key` header on its POST APIs. If you repeat a request with the same key, it returns the first response instead of processing the payment again. A key can be up to 300 characters long and stays valid for 15 days after its first use. If the first request is still running, you get `409 IDEMPOTENT_REQUEST_PROCESSING`. The header reference is in Korean, and the [English API guide](https://docs.tosspayments.com/en/api-guide) has a summary.

{% linkpreview "https://docs.tosspayments.com/reference/using-api/authorization" %}

The key must stay the same when you retry. The example saves `confirm-{orderId}` when it creates the order and reuses that value. `orderId` contains a UUID, so each order has its own key.

If the first response was an error, repeating the request with the same key returns the same error. Changing the key would make it a new request, so use the lookup below to find the result instead.

```kotlin
// payment/PaymentConfirmService.kt
fun retryUnknown(orderId: String): ConfirmOutcome {
    val order = tx.inTx {
        val won = orders.transition(
            orderId, listOf(PaymentOrderStatus.UNKNOWN), PaymentOrderStatus.CONFIRMING, null, clock.now(),
        ) == 1
        if (won) orders.findByOrderId(orderId) else null
    } ?: return current(orderId)
    val paymentKey = checkNotNull(order.paymentKey) { "Order has no paymentKey: $orderId" }
    val status = executor.execute(orderId, isRetry = true) {
        toss.confirm(paymentKey, orderId, order.amount, order.idempotencyKey)
    }
    return ConfirmOutcome(status, true)
}
```

### Look up the payment by order ID

The other way is to read the payment with `GET /v1/payments/orders/{orderId}` and bring your order in line with it. This is reconciliation. A lookup never creates a payment, which makes it a good fit for an automatic job.

```kotlin
// payment/PaymentReconciliationService.kt
fun reconcile(orderId: String): PaymentOrderStatus {
    if (completion.status(orderId) != PaymentOrderStatus.UNKNOWN) return completion.status(orderId)
    val payment = try {
        toss.getByOrderId(orderId)
    } catch (e: TossApiException) {
        // A payment that never arrived or was rejected stays missing. Allow time for late processing, then close it as failed.
        if (e.paymentNotFound && orders.findByOrderId(orderId)!!.updatedAt <= clock.now().minus(NOT_FOUND_GRACE)) {
            completion.fail(orderId, "PG_NOT_FOUND")
            return completion.status(orderId)
        }
        log.warn("Reconciliation deferred order={} code={}", orderId, e.code)
        return PaymentOrderStatus.UNKNOWN
    } catch (e: TossAmbiguousException) {
        log.warn("Reconciliation deferred order={} {}", orderId, e.message)
        return PaymentOrderStatus.UNKNOWN
    }
    when (payment.status.orderStatus) {
        PaymentOrderStatus.DONE -> completion.complete(orderId, payment)
        PaymentOrderStatus.FAILED -> completion.fail(orderId, "PG_${payment.status}")
        PaymentOrderStatus.CANCELED -> completion.cancelUnpaid(orderId)
        else -> log.warn("Reconciliation deferred order={} pgStatus={}", orderId, payment.status)
    }
    return completion.status(orderId)
}
```

`payment.status.orderStatus` maps a Toss Payments status to an order status. `ABORTED` and `EXPIRED` become `FAILED`. `IN_PROGRESS` has no final result yet, so the order stays `UNKNOWN`.

The scheduler in the example looks up `UNKNOWN` orders every minute. If the server stops after calling the provider, the order is stuck in `CONFIRMING`. The job therefore also moves any `CONFIRMING` order that hasn't changed for two minutes to `UNKNOWN` and looks it up. Two minutes is longer than 65 seconds, the longest read timeout.

A payment request that never reached the provider won't show up no matter how long you wait. Leaving it `UNKNOWN` means the order never ends. If the lookup still returns `404 NOT_FOUND_PAYMENT` 10 minutes (`NOT_FOUND_GRACE`) after the last status change, the job closes the order as `FAILED`. Before that, it stays `UNKNOWN` because the provider may still be processing it. A timeout or any other error doesn't mean the payment is missing, so those never close the order, even after 10 minutes.

| Situation | What to do |
| :--- | :--- |
| Automatic recovery job | Look up the order |
| The lookup says `IN_PROGRESS` and you still need to confirm | Retry with the same idempotency key |
| `404 NOT_FOUND_PAYMENT`, 10 minutes or more after the last change | Close as `FAILED` |
| An earlier 404, a timeout, or any other lookup error | Keep `UNKNOWN` and look again in the next run |

You must call the confirmation API within 10 minutes of customer authentication. If the first request never reached the provider, a retry can only rescue the payment within that window.

### Grant credits once, whichever path finishes first

The confirmation response, the retry, the lookup, and [webhooks](/en/posts/toss-payments-webhook-duplicate-order-external-cancel/) all end in the same `complete()` method once the approval is confirmed:

```kotlin
// payment/PaymentCompletionService.kt
fun complete(orderId: String, payment: TossPayment): Boolean = tx.inTx {
    val order = require(orderId)
    check(payment.orderId == orderId && payment.totalAmount == order.amount) {
        "PG payment mismatch: order=$orderId/${order.amount}, pg=${payment.orderId}/${payment.totalAmount}"
    }
    val won = orders.markDone(
        orderId, payment.paymentKey, payment.lastTransactionKey, payment.receipt?.url,
        PaymentOrderStatus.sourcesOf(PaymentOrderStatus.DONE), clock.now(),
    ) == 1
    if (won) require(orderId).let { done -> handlerOf(done).onCompleted(done) }
    won
}
```

`require(orderId)` is a private method that loads the order or throws, and `sourcesOf(DONE)` returns the statuses that can change to `DONE`. `markDone()` is another conditional `UPDATE`. Only the call that changes the status to `DONE` runs `onCompleted()`, which grants the credits. The status change and the grant commit in the same transaction. The idempotency key prevents a second approval at the provider, and this condition prevents a second grant on your side. You need both. [Building AI credits with a double-entry ledger](/en/posts/ai-credit-double-entry-ledger-fefo/) covers how the credits are recorded.

For the test, I cut the read timeout to 1 second. The fake server processed each payment right away but sent its response 1.5 seconds later.

```text
Retry: timeout->UNKNOWN httpCalls=2 idempotencyKeys=1 pgApprovals=1 local=DONE credits=1000
Reconcile (PG=DONE): pgApprovals=1 local=DONE credits=1000
Reconcile (PG=ABORTED): pgApprovals=0 local=FAILED credits=0
```

The retry sent two HTTP requests with one idempotency key, and the payment was approved once. For the approved payment, running reconciliation twice in a row still left 1,000 credits. The second run stops early because the order is already `DONE`, so this test doesn't cover several paths calling `complete()` at the same time. The order that failed at the provider ended as `FAILED` with no credits. This test didn't reproduce a server that stops and leaves an order in `CONFIRMING`.

## 7. What to check before you use this

You don't need this structure for every external call. If the call is a read that you can simply repeat, an `UNKNOWN` state and a reconciliation job are too much. Use it when the outside system has already done something, such as taking a payment, that a DB rollback can't undo.

> The order ID lookup only works with secret keys for individual API integration (`test_sk`, `live_sk`). Keys for the order form and payment window products (`test_gsk`, `live_gsk`) can't call it. If you configure a single secret key, as the example does, check which kind you have first.
{: .prompt-warning }

{% linkpreview "https://docs.tosspayments.com/reference" %}

The official reference (Korean) describes this API as a lookup for approved payments. However, it also says the `failure` field is available when you look up a failed payment. I couldn't confirm whether a payment that wasn't approved comes back as `ABORTED` or as `404 NOT_FOUND_PAYMENT`. The example handles both, but I only tested it against a fake server. Check the real responses in the Toss Payments test environment. I tested the 10-minute rule with subscription payments and automatic top-ups, which use the same reconciliation code.

The 10-minute limit isn't a documented guarantee either. It's a margin I chose. If a payment were approved after its order had been closed as failed, a customer who paid again with a new order could be charged twice. Other errors can still leave an order in `UNKNOWN`, so decide how old one can get before someone is alerted.

- [ ] No caller wraps the provider call in `@Transactional`, and Open Session in View is off.
- [ ] The server checks the stored amount and the order's owner, then moves `READY → CONFIRMING` with a conditional `UPDATE`.
- [ ] The idempotency key and `paymentKey` are saved before the provider call and reused on retries.
- [ ] Timeouts and 5xx responses are saved as `UNKNOWN`, and stuck `CONFIRMING` orders are recovered too.
- [ ] You have set a time limit for closing payments that can't be found and checked it against real provider responses.
- [ ] Order completion and the credit grant share one transaction, and only the request that changed the status grants credits.
