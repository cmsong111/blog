---
title: "토스페이먼츠 결제 승인 호출과 Spring 트랜잭션 분리"
description: "결제 승인 API를 트랜잭션 안에서 호출할 때 생기는 커넥션 고갈을 재현하고, 응답을 놓친 결제를 UNKNOWN 상태와 멱등키 재시도, 주문 조회로 한 번만 반영하는 방법을 정리합니다."
date: 2026-07-12 12:00:00 +0900
tags: [spring-boot, kotlin, transaction, concurrency, rest-client]
alt_url: /en/posts/ai-payment-toss-confirm-pipeline-connection-isolation/
mermaid: true
redirect_from:
  - /posts/ai-payment-toss-confirm-subscription-webhook-implementation/
---

> 결제 승인 API를 `@Transactional` 안에서 호출하면 응답을 기다리는 동안 DB 커넥션을 놓지 못합니다. 호출을 밖으로 빼면 커넥션 고갈은 사라지지만, 응답을 놓친 결제를 `UNKNOWN`으로 남기고 나중에 한 번만 반영하는 절차가 필요합니다.

> Java 21, Kotlin 2.3.21, Spring Boot 4.1.4에서 실행했습니다. 토스페이먼츠 응답은 모두 MockWebServer로 만든 가짜 서버가 보낸 것이며, 실제 토스페이먼츠 API로는 확인하지 않았습니다. 코드는 핵심만 발췌했고 import와 일부 주석은 생략했습니다.
{: .prompt-info }

## 1. 승인 응답을 기다리는 동안 묶이는 커넥션

AI 크레딧 1,000개를 10,000원에 파는 기능을 예로 들겠습니다. 사용자가 결제창에서 인증을 마치면 서버는 `paymentKey`, `orderId`, `amount`를 받아 결제 승인 API를 호출합니다. 승인되면 주문을 완료로 바꾸고 크레딧을 지급합니다.

주문 상태와 크레딧은 함께 바뀌어야 합니다. 그래서 다음처럼 전체를 한 트랜잭션으로 묶기 쉽습니다.

```kotlin
// payment/PaymentConfirmService.kt (비교용, 운영에서 사용하지 않음)
@Transactional
fun confirmInsideTransaction(orderId: String, paymentKey: String, amount: Long): ConfirmOutcome {
    acquire(orderId, paymentKey, amount) ?: return current(orderId)
    val payment = toss.confirm(paymentKey, orderId, amount, "confirm-$orderId")
    completion.complete(orderId, payment)
    return ConfirmOutcome(completion.status(orderId), true)
}
```

이 메서드는 시작할 때 HikariCP에서 커넥션을 하나 빌리고, 끝날 때 돌려줍니다. 가운데 있는 `toss.confirm()`은 DB를 쓰지 않지만 커넥션은 계속 이 요청에 묶여 있습니다. 결제사가 500ms 뒤에 응답하면 커넥션도 500ms 넘게 묶입니다.

풀 크기만큼의 요청이 동시에 결제사를 기다리면 남는 커넥션이 없습니다. 다음 요청은 `connection-timeout`까지 기다리다 실패합니다. 같은 풀을 쓰는 API라면 결제와 관계없는 단순 조회도 함께 기다립니다.

이 상황을 작은 풀로 재현했습니다.

| 조건 | 값 |
| :--- | ---: |
| HikariCP `maximum-pool-size` | 4 |
| HikariCP `connection-timeout` | 400ms |
| 가짜 토스 서버의 응답 지연 | 500ms |
| 동시에 보낸 승인 요청(주문은 서로 다름) | 8건 |

요청 4건이 커넥션을 모두 가져갔고, 나머지 4건은 400ms 안에 커넥션을 받지 못했습니다. 이 4건은 트랜잭션을 시작하지 못해 `CannotCreateTransactionException`으로 끝났습니다. 결제사 장애가 아니라 응답이 느려진 것만으로 요청 절반이 실패한 셈입니다.

풀을 키우면 버틸 수 있는 동시 요청이 늘지만, 외부 응답 시간에 커넥션 수가 끌려가는 구조는 그대로입니다. 풀 크기를 정하는 기준은 [HikariCP 커넥션 풀 크기 산정](/posts/hikaricp-connection-pool-sizing/)에서 다뤘습니다.

문제는 하나 더 있습니다. 결제사가 승인을 마쳤는데 응답만 늦어 타임아웃 예외가 나면 트랜잭션이 롤백됩니다. 주문은 `READY`로 돌아가고, 승인을 요청했다는 기록도 남지 않습니다. DB 롤백은 결제사에서 끝난 승인을 되돌리지 못합니다.

## 2. 승인을 세 단계로 나누기

해결 방법은 DB 작업 두 번 사이에서 결제사를 호출하는 것입니다.

```mermaid
sequenceDiagram
    participant S as 결제 서버
    participant D as DB
    participant T as 토스페이먼츠
    S->>D: 트랜잭션 1 시작
    S->>D: 금액 확인, CONFIRMING 저장
    S->>D: 커밋 (커넥션 반환)
    S->>T: 승인 요청
    T-->>S: 응답 또는 타임아웃
    S->>D: 트랜잭션 2 시작
    S->>D: 결과 저장, 크레딧 지급
    S->>D: 커밋 (커넥션 반환)
```

1. 첫 트랜잭션에서 금액을 확인하고 주문을 `CONFIRMING`으로 바꾼 뒤 커밋합니다.
2. 커넥션을 돌려준 상태에서 결제사를 호출합니다.
3. 두 번째 트랜잭션에서 결과를 저장합니다. 승인됐다면 크레딧도 함께 지급합니다.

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

`tx`는 주입받은 `TransactionTemplate`입니다. `executor.execute()`는 결제사를 호출한 뒤 결과를 저장하며, 5절에서 살펴봅니다.

`acquire()`에 `@Transactional`을 붙이는 방법은 여기서 통하지 않습니다. Spring의 기본 방식에서는 프록시를 거친 호출만 트랜잭션이 적용됩니다. 같은 클래스의 메서드를 직접 부르면 프록시를 거치지 않으므로 애너테이션이 있어도 트랜잭션이 시작되지 않습니다. 메서드를 다른 빈으로 옮겨도 되지만, `TransactionTemplate`을 쓰면 어디서 커밋하고 어디서 결제사를 부르는지 한 메서드에서 읽을 수 있습니다.

{% linkpreview "https://docs.spring.io/spring-framework/reference/data-access/transaction/declarative/annotations.html" %}

코드를 나눴어도 커넥션이 계속 묶이는 경우가 두 가지 있습니다.

- **바깥에 트랜잭션이 있는 경우:** `TransactionTemplate`의 기본 전파 방식은 이미 있는 트랜잭션에 참여하는 것입니다. `confirmWithSeparatedTransactions()`를 부르는 쪽에 `@Transactional`이 있으면 다시 하나로 합쳐집니다.
- **OSIV가 켜진 경우:** Spring Boot 웹 애플리케이션은 기본적으로 요청이 끝날 때까지 `EntityManager`를 열어 둡니다. [Spring의 Hibernate 설정](https://docs.spring.io/spring-framework/docs/current/javadoc-api/org/springframework/orm/jpa/vendor/HibernateJpaVendorAdapter.html)도 기본적으로 세션이 커넥션을 계속 갖는 방식을 씁니다. 그래서 첫 트랜잭션이 끝나도 커넥션이 반환되지 않을 수 있습니다. 예제는 `spring.jpa.open-in-view=false`로 껐습니다.

## 3. 분리 전후 측정 결과

1절과 같은 조건에서 두 메서드를 실행했습니다. 활성 커넥션 수는 가짜 서버가 응답을 미루고 있는 시점에 HikariCP에서 읽었습니다.

| 항목 | 트랜잭션 안에서 호출 | 트랜잭션 분리 |
| :--- | ---: | ---: |
| 승인 성공 | 4건 | 8건 |
| 커넥션을 얻지 못한 요청 | 4건 | 0건 |
| 결제사 응답 대기 중 활성 커넥션 | 4개 | 0개 |
| 8건이 모두 끝난 시간 | 524ms | 522ms |

분리한 뒤에는 8건이 모두 결제사를 기다리는 동안에도 활성 커넥션이 0개였습니다. 다른 API가 풀 전체를 쓸 수 있다는 뜻입니다.

전체 소요 시간은 거의 같습니다. 분리해도 결제사가 빨라지지는 않기 때문입니다. 따라서 응답 시간만 봐서는 문제를 찾기 어렵고, 실패한 요청 수와 풀의 활성·대기 커넥션을 함께 봐야 합니다.

표는 H2에서 얻은 값입니다. PostgreSQL 17에서도 성공 건수와 활성 커넥션 수는 같았고, 시간은 각각 550ms와 557ms였습니다. 고갈이 잘 드러나도록 풀을 작게 잡은 실험이므로 이 숫자를 운영 성능으로 해석하면 안 됩니다. 테스트는 서비스를 직접 호출했으므로 OSIV를 켠 웹 요청도 측정 범위에 없습니다.

## 4. 금액 위변조와 동시 승인 차단

결제사를 호출하기 전에 확인할 것은 두 가지입니다. 금액이 처음 주문과 같은지, 그리고 이 주문을 다른 요청이 이미 처리하고 있지 않은지입니다.

`amount`는 브라우저를 거쳐 돌아오므로 사용자가 바꿀 수 있습니다. 토스페이먼츠도 결제를 요청하기 전에 주문번호와 금액을 서버에 저장하고, 승인하기 전에 비교하라고 안내합니다.

{% linkpreview "https://docs.tosspayments.com/guides/v2/get-started/payment-flow" %}

```kotlin
// payment/PaymentConfirmService.kt
private fun acquire(orderId: String, paymentKey: String, amount: Long): PaymentOrder? {
    val order = orders.findByOrderId(orderId) ?: throw NoSuchElementException("주문 없음: $orderId")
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

동시 요청은 조건부 `UPDATE`로 막습니다. 상태가 `READY`일 때만 `CONFIRMING`으로 바뀌므로 한 요청만 수정 건수 1을 받습니다. 0을 받은 요청은 결제사를 부르지 않고 현재 상태를 돌려줍니다. 상태를 먼저 읽고 애플리케이션에서 비교하기만 하면 두 요청이 모두 `READY`를 읽을 수 있으므로, 비교와 변경을 SQL 한 문장에서 처리해야 합니다.

이때 `paymentKey`도 함께 저장합니다. 응답을 놓친 뒤 같은 결제를 다시 요청하려면 이 값이 필요합니다.

```text
금액 위변조(10000->100): pgCalls=0 local=READY
동시 10스레드: confirmingAcquired=1 rejected=9 pgCalls=1 local=DONE credits=1000
```

금액을 10,000원에서 100원으로 바꾼 요청은 결제사를 한 번도 호출하지 않고 거절됐습니다. 같은 주문을 스레드 10개로 동시에 승인했을 때는 한 요청만 결제사를 호출했고, 크레딧도 1,000개만 지급됐습니다.

컨트롤러에서는 주문이 로그인한 사용자의 것인지도 확인합니다. 금액이 맞더라도 다른 사람의 주문을 승인하게 두면 안 됩니다.

## 5. 응답을 놓친 결제를 UNKNOWN으로 남기기

트랜잭션을 나누면 결제사는 승인했는데 우리 DB에는 결과가 없는 구간이 생깁니다. 이때 타임아웃을 실패로 저장하면 돈은 빠져나갔는데 크레딧은 받지 못한 주문이 됩니다. 사용자가 새 주문으로 다시 결제하면 두 번 결제될 수도 있습니다.

그래서 결과를 성공, 실패, 모름의 세 가지로 나눕니다.

| 받은 결과 | 저장할 상태 | 이유 |
| :--- | :--- | :--- |
| 결제 상태가 `DONE`인 응답 | `DONE` | 승인이 확인됨 |
| 최초 요청에 대한 명확한 4xx 거절 | `FAILED` | 승인되지 않은 것으로 판단 |
| 타임아웃, 연결 끊김, 5xx | `UNKNOWN` | 결제사가 처리했는지 알 수 없음 |
| 408, 409, 429, 아래 `AMBIGUOUS_CODES`의 코드 | `UNKNOWN` | 이미 처리됐거나, 처리 중이거나, 일시적인 오류일 수 있음 |
| 재시도에 대한 4xx 거절 | `UNKNOWN` | 첫 요청이 실패했다는 증거가 아님 |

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
        // 재시도의 거절은 '최초 요청이 성공하지 않았다'는 증거가 아니므로 대사에 맡긴다.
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

`TossAmbiguousException`은 HTTP 응답을 끝까지 읽지 못했을 때 클라이언트가 던지는 예외입니다. 타임아웃이 없으면 이 분기까지 오지 못하고 스레드가 계속 기다립니다. 예제의 연결 타임아웃은 2초이고, 읽기 타임아웃은 결제 승인 30초, 빌링키 자동결제 65초, 조회 5초로 나눴습니다. 설정 방법은 [RestClient 타임아웃과 커넥션 풀 설정](/posts/restclient-timeout-connection-pool/)을 참고하세요.

`ALREADY_REFUNDING_PAYMENT`, `ALREADY_CANCELED_PAYMENT`, `ALREADY_REFUND_PAYMENT`는 같은 클라이언트를 쓰는 환불에서 결과를 단정하지 않으려고 넣은 코드입니다. `paymentNotFound`는 6절의 조회에서 씁니다.

4xx를 모두 확실한 실패로 보면 안 됩니다. 토스페이먼츠의 승인 에러 목록에는 일시적인 오류를 뜻하는 `400 PROVIDER_ERROR`와 이미 처리 중이라는 `400 ALREADY_PROCESSING_REQUEST`도 있습니다. 상태 코드만 보면 거절이지만, 예제는 `UNKNOWN`으로 저장하고 다시 확인합니다. 이처럼 결과를 단정할 수 없는 코드는 에러 목록에서 골라 `AMBIGUOUS_CODES`에 넣습니다.

{% linkpreview "https://docs.tosspayments.com/reference/error-codes" %}

사용자에게도 실패라고 답하지 않습니다. 예제 API는 `UNKNOWN`과 `CONFIRMING`에 `202 Accepted`를 돌려줍니다. 화면에는 "결제를 확인하고 있습니다"라고 보여주고 다시 결제하지 않게 해야 합니다.

## 6. 멱등키 재시도와 주문 조회로 한 번만 반영하기

`UNKNOWN` 주문의 결과는 두 가지 방법으로 알아낼 수 있습니다.

### 같은 멱등키로 다시 요청하기

토스페이먼츠의 POST API는 `Idempotency-Key` 헤더를 지원합니다. 같은 키로 다시 요청하면 결제를 새로 처리하지 않고 첫 요청의 응답을 돌려줍니다. 키는 최대 300자이고 처음 사용한 날부터 15일 동안 유효합니다. 첫 요청이 아직 처리 중이면 `409 IDEMPOTENT_REQUEST_PROCESSING`이 돌아옵니다.

{% linkpreview "https://docs.tosspayments.com/reference/using-api/authorization" %}

중요한 것은 재시도할 때 키를 새로 만들지 않는 것입니다. 예제는 주문을 만들 때 `confirm-{orderId}`를 저장하고 재시도에도 같은 값을 씁니다. `orderId`에는 UUID가 들어 있어 주문마다 키가 다릅니다.

첫 응답이 오류였다면 같은 키로 다시 요청해도 [같은 오류가 돌아옵니다](https://docs.tosspayments.com/en/api-guide). 그렇다고 키를 바꾸면 새 요청으로 처리되므로, 이때는 아래의 조회로 결과를 확인합니다.

```kotlin
// payment/PaymentConfirmService.kt
fun retryUnknown(orderId: String): ConfirmOutcome {
    val order = tx.inTx {
        val won = orders.transition(
            orderId, listOf(PaymentOrderStatus.UNKNOWN), PaymentOrderStatus.CONFIRMING, null, clock.now(),
        ) == 1
        if (won) orders.findByOrderId(orderId) else null
    } ?: return current(orderId)
    val paymentKey = checkNotNull(order.paymentKey) { "paymentKey 없는 주문: $orderId" }
    val status = executor.execute(orderId, isRetry = true) {
        toss.confirm(paymentKey, orderId, order.amount, order.idempotencyKey)
    }
    return ConfirmOutcome(status, true)
}
```

### 주문번호로 조회하기

`GET /v1/payments/orders/{orderId}`로 결제 상태를 조회해 우리 주문에 맞추는 방법입니다. 이렇게 양쪽 기록을 비교해 맞추는 일을 대사라고 합니다. 조회는 결제를 새로 만들지 않으므로 자동으로 반복하기에 적합합니다.

```kotlin
// payment/PaymentReconciliationService.kt
fun reconcile(orderId: String): PaymentOrderStatus {
    if (completion.status(orderId) != PaymentOrderStatus.UNKNOWN) return completion.status(orderId)
    val payment = try {
        toss.getByOrderId(orderId)
    } catch (e: TossApiException) {
        // 요청이 닿지 않았거나 거절된 결제는 계속 조회되지 않는다. 늦게 처리될 시간을 충분히 준 뒤 실패로 닫는다.
        if (e.paymentNotFound && orders.findByOrderId(orderId)!!.updatedAt <= clock.now().minus(NOT_FOUND_GRACE)) {
            completion.fail(orderId, "PG_NOT_FOUND")
            return completion.status(orderId)
        }
        log.warn("대사 보류 order={} code={}", orderId, e.code)
        return PaymentOrderStatus.UNKNOWN
    } catch (e: TossAmbiguousException) {
        log.warn("대사 보류 order={} {}", orderId, e.message)
        return PaymentOrderStatus.UNKNOWN
    }
    when (payment.status.orderStatus) {
        PaymentOrderStatus.DONE -> completion.complete(orderId, payment)
        PaymentOrderStatus.FAILED -> completion.fail(orderId, "PG_${payment.status}")
        PaymentOrderStatus.CANCELED -> completion.cancelUnpaid(orderId)
        else -> log.warn("대사 보류 order={} pgStatus={}", orderId, payment.status)
    }
    return completion.status(orderId)
}
```

`payment.status.orderStatus`는 토스페이먼츠의 상태를 주문 상태로 바꾼 값입니다. `ABORTED`와 `EXPIRED`는 `FAILED`가 되고, `IN_PROGRESS`는 아직 결론이 없으므로 `UNKNOWN`으로 남습니다.

예제의 스케줄러는 1분마다 `UNKNOWN` 주문을 조회합니다. 결제사 호출 뒤 서버가 종료되면 주문이 `CONFIRMING`에 멈추므로, 2분 넘게 바뀌지 않은 `CONFIRMING`도 `UNKNOWN`으로 옮겨 함께 조회합니다. 2분은 가장 긴 읽기 타임아웃인 65초보다 길게 잡은 값입니다.

요청이 결제사에 닿지 않은 결제는 아무리 기다려도 조회되지 않습니다. 계속 `UNKNOWN`으로 두면 주문이 끝나지 않으므로, `404 NOT_FOUND_PAYMENT`가 마지막 상태 변경 후 10분(`NOT_FOUND_GRACE`)이 지나도 나오면 `FAILED`로 닫습니다. 그 전에는 결제사가 늦게 처리할 수 있으니 `UNKNOWN`을 유지합니다. 타임아웃이나 다른 오류는 결제가 없다는 뜻이 아니므로 10분이 지나도 실패로 닫지 않습니다.

| 상황 | 선택 |
| :--- | :--- |
| 자동 복구 작업 | 주문 조회 |
| 조회 결과가 `IN_PROGRESS`이고 승인을 마쳐야 할 때 | 같은 멱등키로 재시도 |
| `404 NOT_FOUND_PAYMENT`이고 마지막 변경 후 10분이 지났을 때 | `FAILED`로 닫기 |
| 10분이 지나지 않은 404, 타임아웃, 그 밖의 조회 오류 | `UNKNOWN` 유지, 다음 주기에 다시 조회 |

승인 API는 결제 인증 후 10분 안에 호출해야 합니다. 요청이 결제사에 도착하지 못한 주문을 재시도로 살릴 수 있는 시간도 그 안으로 제한됩니다.

### 어느 경로로 와도 한 번만 지급하기

승인 응답, 재시도, 조회에 [웹훅](/posts/toss-payments-webhook-duplicate-order-external-cancel/)까지, 승인이 확인되면 모두 같은 `complete()`로 끝납니다.

```kotlin
// payment/PaymentCompletionService.kt
fun complete(orderId: String, payment: TossPayment): Boolean = tx.inTx {
    val order = require(orderId)
    check(payment.orderId == orderId && payment.totalAmount == order.amount) {
        "PG 결제 정보 불일치: order=$orderId/${order.amount}, pg=${payment.orderId}/${payment.totalAmount}"
    }
    val won = orders.markDone(
        orderId, payment.paymentKey, payment.lastTransactionKey, payment.receipt?.url,
        PaymentOrderStatus.sourcesOf(PaymentOrderStatus.DONE), clock.now(),
    ) == 1
    if (won) require(orderId).let { done -> handlerOf(done).onCompleted(done) }
    won
}
```

`require(orderId)`는 주문을 조회하고 없으면 예외를 던지는 비공개 메서드이고, `sourcesOf(DONE)`은 `DONE`으로 바뀔 수 있는 상태 목록입니다. `markDone()`도 조건부 `UPDATE`입니다. `DONE`으로 바꾼 호출만 `onCompleted()`를 실행해 크레딧을 지급하고, 상태 변경과 지급은 같은 트랜잭션에서 커밋됩니다. 멱등키는 결제사에서 승인이 두 번 일어나는 것을 막고, 이 조건은 우리 쪽에서 지급이 두 번 일어나는 것을 막습니다. 둘 다 필요합니다. 지급한 크레딧을 기록하는 방법은 [복식부기 원장으로 구현하는 AI 크레딧](/posts/ai-credit-double-entry-ledger-fefo/)에서 다룹니다.

읽기 타임아웃을 1초로 줄이고, 가짜 서버가 결제는 바로 처리하되 응답만 1.5초 늦게 보내도록 했습니다.

```text
재시도: timeout->UNKNOWN httpCalls=2 idempotencyKeys=1 pgApprovals=1 local=DONE credits=1000
대사(PG=DONE): pgApprovals=1 local=DONE credits=1000
대사(PG=ABORTED): pgApprovals=0 local=FAILED credits=0
```

재시도에서는 HTTP 요청이 두 번 갔지만 멱등키는 하나였고 승인도 한 번이었습니다. 승인된 결제는 대사를 연달아 두 번 실행해도 크레딧이 1,000개였습니다. 두 번째 대사는 주문이 이미 `DONE`이라 조회 없이 끝나므로, 여러 경로가 동시에 `complete()`를 부르는 상황까지 확인한 것은 아닙니다. 결제사에서 실패한 주문은 `FAILED`로 끝났고 크레딧은 지급되지 않았습니다. 서버 종료로 `CONFIRMING`에 멈춘 상황은 이 테스트에서 따로 재현하지 않았습니다.

## 7. 적용하기 전에 확인할 것

모든 외부 호출을 이렇게 나눌 필요는 없습니다. 실패해도 다시 읽으면 되는 조회라면 `UNKNOWN` 상태와 대사 작업은 과합니다. 결제처럼 외부에서 이미 일어난 일을 DB 롤백으로 되돌릴 수 없을 때 필요한 구조입니다.

> 주문번호 조회는 API 개별 연동 시크릿 키(`test_sk`, `live_sk`)로만 호출할 수 있습니다. 주문서형·결제창형 연동 키(`test_gsk`, `live_gsk`)로는 호출할 수 없습니다. 예제처럼 시크릿 키를 하나만 설정했다면 사용 중인 키의 종류부터 확인하세요.
{: .prompt-warning }

{% linkpreview "https://docs.tosspayments.com/reference" %}

공식 문서는 이 API를 "승인된 결제"를 조회하는 기능으로 설명합니다. 반면 응답의 `failure` 필드는 실패한 결제를 조회할 때 확인할 수 있다고 설명합니다. 승인되지 않은 결제가 `ABORTED`로 조회되는지, `404 NOT_FOUND_PAYMENT`로 돌아오는지는 확인하지 못했습니다. 예제는 두 경우를 모두 처리하지만, 가짜 서버로만 시험했으므로 토스페이먼츠 테스트 환경에서 실제 응답을 확인해야 합니다. 10분 뒤 실패로 닫는 동작은 같은 대사 코드를 쓰는 구독 결제와 자동 충전으로 확인했습니다.

10분도 공식 문서가 보장하는 값이 아니라 제가 여유를 두고 정한 기준입니다. 실패로 닫은 뒤에 결제가 승인되는 예외가 있다면, 사용자가 새 주문으로 결제해 두 번 청구될 수 있습니다. 다른 오류로 오래 남은 `UNKNOWN` 주문은 담당자에게 알리는 기준도 정해 두어야 합니다.

- [ ] 결제사를 호출하는 메서드의 바깥쪽에도 `@Transactional`이 없고, OSIV를 껐는가
- [ ] 저장된 주문의 금액과 소유자를 확인한 뒤 `READY → CONFIRMING`을 조건부 `UPDATE`로 바꾸는가
- [ ] 멱등키와 `paymentKey`를 결제사 호출 전에 저장하고, 재시도할 때 그대로 쓰는가
- [ ] 타임아웃과 5xx를 실패가 아니라 `UNKNOWN`으로 저장하고, 멈춘 `CONFIRMING`도 함께 복구하는가
- [ ] 조회되지 않는 결제를 실패로 닫는 시간을 정하고, 결제사의 실제 응답으로 확인했는가
- [ ] 주문 완료와 크레딧 지급을 한 트랜잭션에서 처리하고, 상태를 바꾼 요청만 지급하는가
