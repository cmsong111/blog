---
title: "토스페이먼츠 크레딧 부분 환불과 구독 환불의 멱등 처리"
description: "일부 사용한 크레딧 결제에서 환불 금액을 계산하고, 취소 응답을 놓치거나 멱등키가 만료돼도 한 번만 취소하도록 환불 요청별 멱등키와 남은 금액 조회를 Kotlin 코드와 테스트로 정리합니다."
date: 2026-07-18 12:00:00 +0900
tags: [spring-boot, kotlin, transaction, concurrency, database]
alt_url: /en/posts/credit-partial-refund-subscription-refund-idempotency/
mermaid: true
---

> 충전한 크레딧을 일부 쓴 사용자가 환불을 요청하면 남은 만큼만 돌려줘야 합니다. 이 글에서는 크레딧을 먼저 묶은 뒤 결제를 취소하고, 취소 응답을 놓쳤을 때 같은 멱등키 재시도와 남은 금액 조회로 두 번 취소하지 않는 방법을 정리합니다.

> Java 21, Kotlin 2.3.21, Spring Boot 4.1.4에서 H2와 PostgreSQL 17로 같은 테스트를 실행했습니다. 토스페이먼츠 응답은 모두 MockWebServer로 만든 가짜 서버가 보냈으며, 실제 토스페이먼츠 API로는 확인하지 않았습니다. 응답 유실은 읽기 타임아웃을 1초로 줄여 재현했습니다. 수정 전 코드나 코드를 일부러 지운 비교는 H2에서만 실행했습니다. 1크레딧 10원과 7일 환불 기간은 예시이고, 코드는 핵심만 발췌했습니다.
{: .prompt-info }

## 1. 환불에서 돈과 크레딧이 어긋나는 지점

사용자가 10,000원을 내고 1,000크레딧을 충전한 뒤 400을 썼습니다. 이 결제를 환불하려면 두 가지를 함께 바꿔야 합니다. 토스페이먼츠에서는 6,000원을 취소하고, 우리 DB에서는 600크레딧을 회수합니다. 한쪽은 외부 API이고 다른 쪽은 DB라서 한 트랜잭션으로 묶을 수 없습니다. 어긋날 수 있는 상황은 네 가지입니다.

| 상황 | 잘못 처리했을 때의 결과 |
| :--- | :--- |
| 400을 쓴 뒤 전액 환불을 요청 | 이미 쓴 크레딧의 값까지 돌려줌 |
| 취소하는 동안 남은 600을 사용 | 돈은 돌려줬는데 회수할 크레딧이 없음 |
| 환불 버튼을 두 번 누름 | 한 번만 하려던 환불이 두 번 실행됨 |
| 취소는 됐지만 응답이 오지 않음 | 다시 취소해 돈을 더 돌려주거나, 크레딧이 계속 묶임 |

앞의 두 가지는 **순서**의 문제입니다. 크레딧을 먼저 묶어 두고 결제를 취소하면 됩니다. 뒤의 두 가지는 **같은 환불인지 알아보는 방법**의 문제입니다. 환불 한 건을 DB에 한 행으로 저장하고, 그 행에 멱등키를 붙여 해결합니다.

환불 행은 다음 네 상태 중 하나입니다.

- `PENDING`: 크레딧을 묶었고 결제 취소를 요청하는 중
- `DONE`: 결제가 취소됐고 크레딧도 회수함
- `FAILED`: 토스페이먼츠가 거절해 크레딧을 돌려줌
- `UNKNOWN`: 취소됐는지 알 수 없어 크레딧을 묶어 둔 상태

이 글은 우리 서버에서 시작한 환불만 다룹니다. 결제사 관리 화면에서 담당자가 직접 취소한 결제는 [웹훅의 중복과 외부 취소 처리](/posts/toss-payments-webhook-duplicate-order-external-cancel/)에서 설명합니다.

## 2. 미사용분 계산과 누적 올림

환불 금액은 결제할 때 받은 크레딧 묶음, 즉 로트의 잔여로 계산합니다. 사용자의 전체 잔액을 쓰면 다른 결제나 무료로 받은 크레딧까지 섞입니다. 로트마다 `source_payment_key`를 저장했으므로 어느 결제에서 나온 크레딧인지 찾을 수 있습니다. 로트의 구조는 [복식부기 원장으로 구현하는 AI 크레딧](/posts/ai-credit-double-entry-ledger-fefo/)에서 다뤘습니다.

```kotlin
// ledger/CreditRefundService.kt 의 refundByUser() 일부
prepare(order, "사용자 요청", requestId) { lot, refunded ->
    // 구독은 전액만 환불한다. 크레딧을 조금이라도 썼다면 아래의 잔여 확인에서 거절된다.
    if (!order.type.isTopup) order.amount
    else Math.multiplyExact(creditsFor(order, refunded) + lot.remaining, order.amount) / order.credits - refunded
} to true
```

충전은 `(이미 회수한 크레딧 + 남은 크레딧) × 결제 금액 ÷ 지급한 크레딧`에서 이미 환불한 금액을 뺍니다. 첫 환불이고 600이 남았다면 6,000원입니다. 나누어떨어지지 않으면 원 단위 아래는 버립니다. `refunded`에는 완료된 환불뿐 아니라 처리 중이거나 결과를 모르는 환불도 들어갑니다. 아직 결론이 나지 않은 돈을 다시 돌려줄 수 있다고 계산하면 안 되기 때문입니다.

반대로 취소 금액에서 회수할 크레딧을 구할 때도 나머지가 생길 수 있습니다. 여기서는 올림을 쓰되 이번 금액이 아니라 **누적 금액**에 적용합니다.

```kotlin
// ledger/CreditRefundService.kt
/** 누적 기준 올림으로 계산해 여러 번 나눠 취소해도 총 회수량이 지급량과 정확히 맞는다. */
private fun creditsFor(order: PaymentOrder, krw: Long) = Math.ceilDiv(Math.multiplyExact(krw, order.credits), order.amount)

// prepare() 일부
val credits = creditsFor(order, canceledAfter) - creditsFor(order, alreadyCanceled)
```

10,000원에 3,333크레딧을 판다고 가정하고 세 번에 나눠 전액을 취소하는 계산을 해 보겠습니다.

| 취소 금액 | 매번 따로 올림 | 누적 금액에 올림 |
| ---: | ---: | ---: |
| 3,333원 | 1,111 | 1,111 |
| 3,333원 | 1,111 | 2,222 - 1,111 = 1,111 |
| 3,334원 | 1,112 | 3,333 - 2,222 = 1,111 |
| 합계 | **3,334** | **3,333** |

매번 따로 올리면 지급한 것보다 1크레딧을 더 회수하려고 합니다. 로트에는 1,111만 남았으므로 마지막 환불이 잔여 부족으로 거절됩니다. 매번 버리면 반대로 회수하지 못한 크레딧이 남습니다. 누적값의 차이를 쓰면 환불이 차례로 완료됐을 때 총 회수량이 지급량과 같아집니다. 이 표는 식을 손으로 계산한 예입니다. 테스트는 모두 1크레딧 10원으로 실행했으므로 나머지가 생기는 비율은 직접 추가해 확인하는 편이 좋습니다.

## 3. 크레딧을 먼저 묶고 트랜잭션 밖에서 취소하기

환불은 세 단계입니다. 첫 트랜잭션에서 크레딧을 묶고 환불 행을 저장한 뒤 커밋합니다. 그다음 DB 커넥션을 쥐지 않은 상태에서 결제 취소 API를 부릅니다. 마지막 트랜잭션에서 결과를 반영합니다. 외부 호출을 트랜잭션 밖에 두는 이유는 [결제 승인 호출과 트랜잭션 분리](/posts/ai-payment-toss-confirm-pipeline-connection-isolation/)에서 측정한 결과와 같습니다.

```mermaid
sequenceDiagram
    participant S as 결제 서버
    participant D as DB
    participant T as 토스페이먼츠
    S->>D: 크레딧 묶기, PENDING 저장
    S->>D: 커밋
    S->>T: 취소 요청 (멱등키)
    T-->>S: 성공, 거절, 무응답
    S->>D: 회수, 복구, UNKNOWN 저장
    S->>D: 커밋
```

첫 단계인 `prepare()`는 사용자의 크레딧 계정 행을 잠근 뒤 확인과 예약을 한 번에 처리합니다.

```kotlin
// ledger/CreditRefundService.kt 의 prepare() 일부
return ledger.withAccountLock(userId) { now ->
    // 생략: 주문이 DONE 또는 PARTIAL_CANCELED 인지 확인
    val alreadyCanceled = activeRefundAmount(orderId)
    val lot = ledger.lots(userId).single { it.sourcePaymentKey == order.paymentKey }
    val cancelAmount = amountOf(lot, alreadyCanceled)
    // 생략: 금액이 0 이하이거나 결제 금액을 넘으면 거절하고, 회수할 credits 를 계산

    if (lot.isExpired(now) || credits > lot.remaining) {
        throw RefundRejectedException("미사용 잔여 부족: 필요=$credits, 잔여=${lot.remaining}")
    }
    ledger.reserve(lot.id, credits)
    // 생략: "cancel-${UUID.randomUUID()}" 를 멱등키로 하는 PENDING 행을 저장하고 돌려준다
}
```

`amountOf`는 2절에서 넘긴 계산식입니다. `ledger.reserve()`는 `remaining_amount`를 줄이고 `reserved_amount`를 같은 만큼 늘립니다. 커밋된 뒤에는 AI 요청이 이 크레딧을 고를 수 없습니다. 반대로 AI 요청이 이미 예약한 크레딧은 `remaining`에 없으므로 환불할 수 없습니다.

취소 결과에 따라 묶어 둔 크레딧의 처리가 갈립니다.

```kotlin
// ledger/CreditRefundService.kt
private fun execute(refund: Refund, isRetry: Boolean = false): RefundResult {
    try {
        toss.cancel(refund.paymentKey, refund.reason, refund.cancelAmount, refund.idempotencyKey)
    } catch (e: TossApiException) {
        // 같은 멱등키에는 첫 응답이 돌아오므로 재시도에서 받은 거절도 확정이다. 인증 오류(401)는 첫 응답이 아닐 수 있다.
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

`definitive`는 결과를 단정할 수 있는 4xx만 `true`입니다. 409나 `ALREADY_REFUNDING_PAYMENT`처럼 처리 중일 수 있는 응답, `ALREADY_CANCELED_PAYMENT`처럼 다른 취소가 있었다는 응답은 `UNKNOWN`으로 남깁니다. `finish()`는 상태가 `PENDING`이나 `UNKNOWN`일 때만 바꾸는 조건부 `UPDATE`를 실행하고, 그 갱신에 성공한 호출만 크레딧을 옮깁니다. 원래 요청과 재시도가 겹쳐도 회수나 복구는 한 번만 일어납니다.

- **성공:** `reverseReserved()`가 예약분을 없애고 지급 전표를 뒤집은 역분개를 남깁니다.
- **거절:** `returnReserved()`가 크레딧을 돌려줍니다. 기다리는 사이 로트가 만료됐다면 되살리지 않고 만료로 처리합니다.

400을 쓴 사용자의 결제를 환불한 테스트 결과입니다. 마지막 줄은 다른 사용자의 결제에서 취소가 거절된 경우입니다.

```text
400 사용 후 전액 취소 거부: pgCancelCalls=0 lotRemaining=600
6000원 부분 취소: status=DONE pgCancelCalls=1 lotRemaining=0 order=PARTIAL_CANCELED
역분개 4줄: [[DEFERRED_REVENUE, KRW, 6000, 0], [PG_CASH, KRW, 0, 6000], [USER_CREDIT, CREDIT, 600, 0], [CREDIT_ISSUED, CREDIT, 0, 600]]
PG 취소 거절: status=FAILED code=NOT_CANCELABLE_PAYMENT remaining=1000 reserved=0 order=DONE
```

전액 취소 요청은 결제사를 부르기 전에 거절됐습니다. 역분개의 숫자는 차변, 대변 순서입니다. 원화 6,000과 크레딧 600이 한 전표에서 함께 줄었습니다. 거절된 환불은 크레딧이 1,000으로 돌아왔고 전표도 남기지 않았습니다.

## 4. 환불 한 건마다 만드는 멱등키와 requestId

토스페이먼츠의 취소 API는 `Idempotency-Key` 헤더를 받습니다. 같은 키로 다시 요청하면 취소를 또 실행하지 않고 첫 응답을 돌려줍니다. 문서에 따르면 중복은 멱등키, API 키, API 주소, HTTP 메서드의 조합으로 판단합니다. 요청 본문은 기준에 없습니다.

{% linkpreview "https://docs.tosspayments.com/reference/using-api/authorization" %}

그래서 키를 **무엇마다 하나씩** 만드는지가 중요합니다. `cancel-{paymentKey}`처럼 결제마다 하나를 쓰면 두 번째 부분 환불도 같은 요청으로 보입니다. `cancel-{paymentKey}-3000`처럼 금액을 넣어도 3,000원씩 두 번 환불할 때 키가 겹칩니다. 두 번째 환불은 실행되지 않았는데 첫 번째의 성공 응답을 받아 `DONE`으로 저장될 수 있습니다.

예제는 환불 행을 만들 때 UUID로 키를 만들어 함께 저장합니다. 새 환불은 새 키를 쓰고, 같은 환불의 재시도는 저장한 키를 다시 읽습니다. 10,000원 결제에서 3,000원을 연달아 두 번 환불한 결과입니다.

```text
3000원씩 두 번: status=[DONE, DONE] pgCancelCalls=2 distinctKeys=2 pgBalance=4000 lotRemaining=400
```

이 키는 서버와 토스페이먼츠 사이의 중복만 막습니다. 사용자가 환불 버튼을 두 번 누르면 서버에 요청이 두 번 들어오고, 그대로 두면 환불 행과 키도 두 개가 됩니다. 이 구간에는 클라이언트가 만든 `requestId`를 따로 씁니다.

| 구분 | `requestId` | 토스페이먼츠 멱등키 |
| :--- | :--- | :--- |
| 만드는 곳 | 클라이언트, 환불 화면에서 한 번 | 서버, 환불 행을 저장할 때 |
| 막는 중복 | 클라이언트와 서버 사이의 재전송 | 서버와 결제사 사이의 재전송 |
| 확인하는 곳 | 우리 DB의 `UNIQUE (user_id, request_id)` | 토스페이먼츠 |
| 유효 기간 | 환불 행을 지울 때까지 | 처음 사용한 날부터 15일 |

```kotlin
// ledger/CreditRefundService.kt 의 refundByUser() 일부
val (refund, isNew) = tx.inTx {
    handler.lockForRefund(order)
    ledger.withAccountLock(order.userId) {
        val previous = findByRequest(order.userId, requestId)
        if (previous != null) previous to false
        else {
            if (reviews.hasOpen(order.orderId)) throw RefundRejectedException("외부에서 취소된 금액을 확인하고 있습니다")
            handler.requireRefundable(order)
            handler.onRefundRequested(order)
            // 생략: 2절의 계산식으로 prepare() 를 호출하고 true 를 함께 돌려준다
        }
    }
}
if (refund.orderId != order.orderId) throw RefundRejectedException("다른 주문에 이미 쓴 requestId 입니다")
return if (isNew) execute(refund) else RefundResult(refund.id, refund.status, refund.credits)
```

계정을 잠근 상태에서 기존 환불을 찾으므로 동시에 들어온 요청도 하나만 새 행을 만듭니다. 나머지는 결제사를 부르지 않고 그 환불의 현재 상태를 받습니다. 먼저 온 요청이 아직 처리 중이면 `PENDING`일 수 있어, API는 이때 `202 Accepted`를 돌려줍니다. 거절된 환불도 같은 `requestId`로는 계속 `FAILED`이므로, 다시 환불하려면 새 `requestId`가 필요합니다. 서버가 멱등키를 받는 쪽일 때의 일반적인 규칙은 [POST 재시도와 멱등키](/posts/http-idempotency-and-cors-preflight-mechanics/)에서 다뤘습니다.

1,000크레딧 중 300을 쓴 충전 결제에 같은 `requestId`로 3건을 동시에 보내자 취소는 한 번 실행됐고 가짜 토스 서버에는 3,000원이 남았습니다. 세 응답의 환불 크레딧은 모두 700이었습니다. 새 `requestId`로 다시 요청하면 돌려줄 크레딧이 없어 거절됐습니다.

그렇다면 `requestId`를 찾는 코드가 없으면 두 번 환불될까요? 프로젝트 복사본에서 이 부분을 지우고 구독 환불을 동시에 요청하자, 두 번째 요청은 `결제 금액을 초과한 취소입니다`로 거절됐습니다. 전액 환불에서 이중 환불을 막은 것은 금액 검사였습니다. `requestId`는 같은 요청에 오류 대신 처음의 환불을 돌려줍니다. 다만 금액을 직접 정하는 부분 환불은 다릅니다. 3,000원을 두 번 보내도 결제 금액 안이라 둘 다 통과합니다. 예제의 `refund(orderId, amount, reason)`은 `requestId`를 받지 않으며 API로도 공개하지 않았습니다. 운영자 화면 등에 연결한다면 `requestId`부터 추가해야 합니다.

### 외부 취소를 확인하는 동안은 환불을 막는다

위 코드의 `reviews.hasOpen()`은 결제사 관리 화면에서 취소된 금액을 담당자가 아직 확인하지 않았는지 봅니다. 환불 금액 계산은 우리가 시작한 환불만 빼므로, 이 검사가 없으면 쓴 크레딧의 값까지 돌려줄 수 있습니다. 10,000원 결제에서 400크레딧을 쓴 뒤 외부에서 4,000원이 취소된 상황을 만들었습니다. 검사가 없던 코드는 남은 600크레딧으로 6,000원을 더 환불해, 토스 쪽 잔액이 0원이 됐습니다. 지금은 담당자가 크레딧을 조정하고 확인을 마칠 때까지 거절합니다.

```text
400 사용, 외부 취소 4000원 뒤 사용자 환불: 외부에서 취소된 금액을 확인하고 있습니다 pgBalance=6000
```

## 5. 결과를 모르는 환불을 두 번 취소하지 않고 끝내기

타임아웃이 나면 취소가 실행됐는지 알 수 없습니다. 크레딧을 돌려주면 돈과 크레딧을 모두 가진 사용자가 생길 수 있고, 회수하면 돈도 못 받고 크레딧도 잃을 수 있습니다. 그래서 `UNKNOWN`으로 두고 크레딧은 묶어 둡니다.

예제의 스케줄러는 1분마다 `UNKNOWN` 환불을 다시 확인합니다. 결제사를 부르기 전후에 서버가 종료되면 `PENDING`에 멈추므로, 2분이 지난 `PENDING`도 `UNKNOWN`으로 옮깁니다. 이 종료 상황은 테스트로 재현하지 않았습니다.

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
    // 조회하는 사이 다른 환불이 끝났다면 남은 금액과 비교할 기준이 달라진다. 다음 확인으로 미룬다.
    if (refundTotals(refund.orderId) != before) return markUnknown(refund, "REFUNDS_CHANGED")
    if (before.active - before.done != refund.cancelAmount) return markUnknown(refund, "OTHER_REFUND_IN_FLIGHT")

    val expected = orders.findByOrderId(refund.orderId)!!.amount - before.done
    return when (balance) {
        expected - refund.cancelAmount -> complete(refund)
        expected -> resendWithNewKey(refund)
        else -> markUnknown(refund, "BALANCE_MISMATCH") // 외부 취소가 섞여 있어 사람이 확인해야 한다
    }
}
```

`NO_RESPONSE`는 응답을 받지 못했다는 실패 코드입니다. `IDEMPOTENCY_WINDOW`는 14일, `ERROR_GRACE`는 10분입니다. `refundTotals()`는 진행 중인 환불까지 더한 금액(`active`)과 완료된 금액(`done`)을 읽습니다. 3절의 `RETRY_SAME_KEY`는 401, 408, 409, 429입니다. `ALREADY_REFUNDING_PAYMENT`는 400이므로 여기에 들지 않고, 10분 뒤 조회로 넘어갑니다.

### 응답을 못 받았다면 같은 키로 다시 보내기

첫 요청이 닿지 않았다면 이번에 처리되고, 이미 처리됐다면 첫 응답이 돌아옵니다. 토스페이먼츠 문서는 [오류도 같은 응답으로 돌려준다](https://docs.tosspayments.com/en/api-guide)고 설명합니다. 예제는 이 설명을 믿고 재시도에서 받은 확실한 거절을 환불 실패로 확정합니다. 실제 토스에서 확인한 동작은 아닙니다. 수정하기 전 코드는 재시도의 거절을 `UNKNOWN`으로 되돌렸습니다. 그러면 거절 응답을 한 번 놓친 환불은 끝나지 않고 크레딧도 계속 묶입니다.

결제 승인에서는 재시도의 거절을 실패로 확정하지 않고 주문 조회에 맡겼습니다. 승인된 결제는 주문번호 하나로 찾을 수 있고, 계속 조회되지 않으면 10분 뒤 실패로 닫는 규칙도 두었기 때문입니다. 환불은 결제를 조회해도 어느 취소가 우리 요청인지 바로 알 수 없으므로, 같은 키로 받은 응답을 먼저 근거로 삼았습니다. 401은 인증 단계의 오류라 첫 응답이 아닐 수 있으므로 `UNKNOWN`으로 둡니다.

### 같은 키로 끝낼 수 없다면 남은 금액을 조회하기

같은 키가 도움이 되지 않는 경우가 두 가지 있습니다.

- **첫 응답이 일시적인 오류였다:** `400 PROVIDER_ERROR`나 `500 COMMON_ERROR`를 받았다면 같은 키에는 그 오류가 계속 돌아옵니다. 이 키로 오류를 **처음 받은 때**(`error_at`)부터 10분을 기다려 늦게라도 처리될 시간을 준 뒤 조회합니다. 인증 실패나 처리 중(409)처럼 다시 보내면 달라질 수 있는 응답은 이 시각을 기록하지 않습니다.
- **키가 곧 만료된다:** 멱등키는 처음 사용한 날부터 15일 동안만 유효합니다. 그 뒤에 같은 키를 보내면 새 취소가 될 수 있어, 하루 여유를 두고 14일부터 조회합니다.

조회 응답의 `balanceAmount`는 아직 취소할 수 있는 금액입니다. 3,000원 환불이 `UNKNOWN`이고 다른 환불은 없는 10,000원 결제라면 다음처럼 판단합니다.

| 조회한 남은 금액 | 판단 | 처리 |
| ---: | :--- | :--- |
| 7,000원 | 이미 취소됨 | 다시 취소하지 않고 `DONE` |
| 10,000원 | 취소되지 않음 | 새 키로 취소를 요청 |
| 그 밖의 금액 | 외부 취소 등이 섞임 | `UNKNOWN`으로 두고 사람이 확인 |

조회하는 사이 같은 금액의 다른 환불이 끝나면 이 비교가 틀어집니다. 그래서 조회 전후에 환불 합계를 읽고, 달라졌다면 다음 확인으로 미룹니다. 이 비교가 없던 코드에서는 3,000원씩 두 건의 환불이 세 번 취소돼 1,000원만 남았습니다.

### 새 키는 한 실행자만 만든다

취소되지 않은 것을 확인하고 다시 보낼 때는 새 키가 필요합니다. 토스페이먼츠는 오류의 원인을 확인하지 않고 키만 바꿔 재시도하는 것은 위험하다고 안내합니다. 예제는 남은 금액 조회로 확인을 대신하며, 이것으로 충분한지는 실제 환경에서 확인해야 합니다.

같은 환불을 두 서버가 동시에 확인하면 키도 두 개가 될 수 있으므로, 예전 키가 그대로일 때만 바꿉니다.

```kotlin
// ledger/CreditRefundService.kt
/**
 * 취소되지 않은 것을 확인한 환불을 새 키로 보낸다. 새 키를 커밋한 다음 보내야 응답을 놓쳐도 같은 키로 재시도할 수 있다.
 * 동시에 확인한 실행자 중 키를 바꾼 하나만 보낸다.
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

처음 작성한 코드에는 `idempotency_key = ?` 조건이 없었습니다. 재확인 4건을 동시에 실행하자 3,000원 환불이 네 번 취소돼, 가짜 서버의 잔액이 -2,000원이 됐습니다. 가짜 서버는 잔액을 넘는 취소를 막지 않아 음수까지 내려갔습니다. 조건을 넣은 뒤에는 다섯 번 반복해도 한 번만 취소됐습니다. 예전 키로 받은 늦은 거절이 새 키로 보낸 환불을 `FAILED`로 끝내지 않도록, 거절을 저장하는 갱신에도 같은 조건을 넣었습니다.

수정 전후를 같은 조건에서 비교했습니다. 만료는 가짜 서버가 저장한 멱등키 기록을 지우고, 멱등키를 만든 시각(수정 전에는 환불 생성 시각)을 15일 전으로 바꿔 만들었습니다.

| 10,000원 중 3,000원 환불 | 수정 전 | 수정 후 |
| :--- | :--- | :--- |
| 거절 응답을 놓침 | 재시도해도 `UNKNOWN`, 300크레딧이 묶여 700만 사용 가능 | `FAILED`, 1,000크레딧으로 복구 |
| 취소됐지만 응답을 놓치고 키가 만료됨 | 다시 취소돼 남은 금액 4,000원 | 조회만 하고 `DONE`, 7,000원 |
| 외부에서 1,000원이 취소되고 키가 만료됨 | 그대로 취소돼 6,000원 | `UNKNOWN` 유지, 9,000원 |
| 첫 응답이 `PROVIDER_ERROR` | 11분 뒤에도 `UNKNOWN`, 10,000원 | 새 키로 취소하고 `DONE`, 7,000원 |
| 조회하는 사이 다른 3,000원 환불이 완료됨 | 한 번 더 취소돼 1,000원 | 다음 확인에서 `DONE`, 4,000원 |

두 번째와 마지막 줄의 수정 전 코드는 3,000원을 한 번 더 돌려줬습니다. 11분은 오류를 받은 시각을 과거로 바꿔 만들었습니다(이 시각이 없던 수정 전에는 환불 생성 시각). 수정 후의 테스트 출력은 다음과 같습니다.

```text
닿지 않은 환불: 처음=UNKNOWN 선점=300 재시도=DONE pgBalance=7000
놓친 거절: 처음=UNKNOWN 재시도=FAILED code=NOT_CANCELABLE_PAYMENT remaining=1000
15일 뒤 처리된 환불: 처음=UNKNOWN 재확인=DONE code=null pgBalance=7000
15일 뒤 닿지 않은 환불: 처음=UNKNOWN 재확인=DONE code=null pgBalance=7000
15일 뒤 외부 취소가 섞인 환불: 처음=UNKNOWN 재확인=UNKNOWN code=BALANCE_MISMATCH pgBalance=9000
일시적 오류: 처음=UNKNOWN/PROVIDER_ERROR 바로 재시도=UNKNOWN 11분 뒤=DONE pgBalance=7000 remaining=700
조회 중 다른 환불 완료: B=DONE A=UNKNOWN/REFUNDS_CHANGED pgBalance=4000 다음 확인=DONE pgBalance=4000
동시 재확인 4건 x 5회: pgBalance=[7000, 7000, 7000, 7000, 7000]
```

취소 요청에 `refundableAmount`를 함께 보내면 남은 금액이 다를 때 취소를 막을 수 있습니다. 하지만 이 요청 값은 문서에 DEPRECATED로 표시돼 있어 쓰지 않았습니다.

## 6. 구독 환불 조건과 처리 중 변경 차단

구독 결제는 일부만 돌려주지 않고, 조건이 맞을 때 전액을 환불하고 구독을 끝냅니다. 예제가 정한 조건은 다음과 같습니다.

- 구독이 이용 중이고, 현재 회차의 결제다.
- 이번 회차에 요금제를 바꾸지 않았다.
- 결제한 지 7일이 지나지 않았다.
- 이 구독에 처리 중인 다른 결제가 없다.
- 이 결제로 받은 크레딧을 전혀 쓰지 않았다.

> 7일과 "전혀 쓰지 않았을 때"는 코드를 설명하려고 정한 예시 정책입니다. 법에서 정한 환불 기준을 옮긴 것이 아니며, 실제 서비스의 환불 조건은 출시 전에 법률 검토를 받아 정해야 합니다.
{: .prompt-warning }

```kotlin
// subscription/SubscriptionOrderHandler.kt
override fun requireRefundable(order: PaymentOrder) {
    val sub = subscriptions.find(order.subscriptionId!!)
    val reason = when {
        sub.status != SubscriptionStatus.ACTIVE || order.cycleNo != sub.currentCycle -> "이용 중인 기간의 결제만 환불할 수 있습니다"
        order.type != PaymentOrderType.SUBSCRIPTION_CYCLE || orders.existsBySubscriptionIdAndCycleNoAndTypeAndStatusIn(
            sub.id, sub.currentCycle, PaymentOrderType.PLAN_CHANGE_PRORATION, setOf(PaymentOrderStatus.DONE),
        ) -> "요금제를 바꾼 기간의 결제는 고객센터에서 환불할 수 있습니다"
        clock.now() > (order.paidAt ?: order.updatedAt).plus(REFUND_WINDOW) -> "결제 후 ${REFUND_WINDOW.toDays()}일이 지났습니다"
        orders.existsBySubscriptionIdAndStatusIn(sub.id, PaymentOrderStatus.IN_FLIGHT) -> "다른 결제를 처리하고 있습니다"
        else -> return
    }
    throw RefundRejectedException(reason)
}
```

마지막 조건인 크레딧 사용 여부는 여기서 보지 않습니다. 전액 환불에는 지급한 크레딧 전부가 필요하므로, 1크레딧이라도 썼다면 `prepare()`의 잔여 확인에서 거절됩니다. 판단 기준은 이 결제의 로트입니다. 지난 회차에서 이월한 크레딧만 썼다면 환불할 수 있으므로, 이월을 허용하는 서비스는 이 경우도 정책으로 정해야 합니다.

환불이 완료되면 `onFullyRefunded()`가 구독을 끝내고 남은 구독 크레딧을 만료시킵니다. 따로 충전한 크레딧은 남습니다. 결제 6일 뒤 같은 환불 요청 3건을 동시에 보낸 결과입니다. 6일은 테스트용 시계를 옮겨 만들었습니다.

```text
구독 환불 같은 요청 3건: refunds=1 pgCancelCalls=1 subscription=CANCELED topupCredits=50
```

크레딧을 1만 쓴 구독, 요금제를 바꾼 구독, 7일하고 1초가 지난 구독은 모두 거절됐고 결제사도 부르지 않았습니다. 결제사가 취소를 거절한 구독은 이용 중 상태와 크레딧이 그대로 남았습니다.

환불 결과를 모르는 동안에는 구독도 움직이면 안 됩니다. 이미 환불된 구독이 갱신 결제일에 다시 청구될 수 있기 때문입니다. 해지, 요금제 변경, 갱신 청구는 구독 행을 잠근 뒤 다음 조회로 끝나지 않은 환불이 있는지 확인합니다.

```sql
SELECT COUNT(*) FROM credit_refunds r JOIN payment_orders o ON o.order_id = r.order_id
WHERE o.subscription_id = ? AND r.status IN ('PENDING', 'UNKNOWN')
```

환불도 `lockForRefund()`에서 같은 구독 행을 먼저 잠그고 그다음 크레딧 계정을 잠급니다. 그래서 환불을 시작하는 순간과 청구를 시작하는 순간이 겹쳐도 한쪽이 먼저 커밋한 내용을 다른 쪽이 읽습니다.

```text
환불 타임아웃: refund=UNKNOWN 이후 갱신 청구=0 재확인=DONE subscription=CANCELED
```

환불 응답을 놓친 구독에서 해지와 요금제 변경은 거절됐습니다. 시계를 30일 뒤로 옮겨 갱신 작업을 실행해도 새 청구는 없었습니다. 같은 멱등키로 재확인하자 환불이 완료되고 구독도 끝났습니다. 복사본에서 이 확인을 지우면 환불 결과를 모르는데도 구독 변경이 성공했습니다.

충전 환불에도 비슷한 문제가 있습니다. 환불로 잔액이 줄면 자동 충전이 곧바로 다시 결제할 수 있습니다. 예제는 환불을 접수할 때 자동 충전을 끄며, 자세한 내용은 [추가 사용 상한과 자동 충전](/posts/ai-credit-extra-usage-cap-auto-topup/)에서 다룹니다.

## 7. 적용하기 전에 확인할 것

남은 금액 조회는 두 번 취소하는 위험을 줄이지만 모든 경우를 가려내지는 못합니다. 이 구현의 한계는 다음과 같습니다.

- **같은 금액의 외부 취소:** 우리 환불은 닿지 않았는데 담당자가 관리 화면에서 똑같이 3,000원을 취소했다면, 남은 금액은 7,000원입니다. 잔액만으로는 우리 환불이 성공한 경우와 구분할 수 없어 `DONE`으로 처리합니다. 조회 응답의 `cancels` 배열에는 취소 사유가 들어 있으므로, `cancelReason`에 환불 번호를 넣고 대조하는 방법을 검토할 수 있습니다. 예제에서 확인한 방법은 아닙니다.
- **알려 주지 않는 `BALANCE_MISMATCH`:** 이 상태를 담당자 목록에 올리는 기능은 없습니다. 묶인 크레딧은 사람이 처리할 때까지 풀리지 않고, 구독 환불이라면 해지와 청구도 계속 막힙니다. 한 결제에 조회로 확인해야 하는 `UNKNOWN`이 둘 이상이면 서로를 기다리느라 끝나지 않습니다. 오래된 `UNKNOWN`을 알리는 기능이 필요합니다.
- **10분이 넘게 걸리는 취소:** 오류 응답을 받고 10분 뒤에도 남은 금액이 그대로면 취소되지 않았다고 봅니다. 그 뒤에 첫 요청이 처리되는 예외가 있다면 두 번 취소될 수 있습니다. 실제 토스에서 얼마나 걸리는지는 확인하지 못했습니다.
- **웹훅보다 빠른 환불:** 외부 취소는 웹훅을 받아야 알 수 있습니다. 웹훅이 오기 전에 사용자가 환불하면 4절의 검사를 통과합니다. 금액이 큰 환불이라면 요청하기 전에 결제를 조회해 비교하는 편이 안전합니다.
- **시크릿 키 교체:** 멱등성은 API 키까지 묶어 판단합니다. 환불 재시도가 남은 상태에서 시크릿 키를 바꾸면 같은 멱등키도 새 요청이 될 수 있습니다. 교체하기 전에 `UNKNOWN`부터 정리해야 합니다.
- **4xx의 의미:** 예제는 재시도에서 401만 예외로 둡니다. `403 FORBIDDEN_REQUEST`처럼 첫 응답이 아닐 수 있는 오류는 크레딧을 돌려주기 전에 결제를 조회하는 편이 안전합니다. 예제에는 이 처리가 없습니다.

{% linkpreview "https://docs.tosspayments.com/reference/error-codes" %}

결제수단에 따라서도 다릅니다. 응답의 `isPartialCancelable`이 `false`이면 전액 취소만 가능하고, 가상계좌는 환불받을 계좌 정보를 함께 보내야 합니다. 계좌이체는 180일, 휴대폰 결제는 당월처럼 취소 기한도 있습니다. 예제는 이런 조건을 검사하지 않습니다.

{% linkpreview "https://docs.tosspayments.com/guides/v2/cancel-payment" %}

모든 결제가 전액 환불만 허용하고 크레딧처럼 회수할 것이 없다면 누적 계산과 예약은 필요 없습니다. 그래도 환불 행과 멱등키를 먼저 저장하고 결과 불명을 실패와 구분하는 부분은 남겨야 합니다.

- [ ] 환불 금액을 전체 잔액이 아니라 해당 결제로 지급한 크레딧의 잔여로 계산하는가
- [ ] 크레딧을 묶고 커밋한 뒤, 트랜잭션 밖에서 결제를 취소하는가
- [ ] 멱등키를 결제나 금액이 아니라 환불 한 건마다 만들어 저장하는가
- [ ] 사용자의 중복 요청을 `requestId`로 따로 막는가
- [ ] 오류 응답을 받았거나 키가 만료될 때는 남은 금액을 확인한 뒤에만 새 키를 쓰고, 오래된 `UNKNOWN`을 담당자가 알 수 있는가
- [ ] 확인하지 않은 외부 취소가 있는 결제의 환불을 막는가
- [ ] 환불 결과를 모르는 동안 구독 변경과 갱신 청구를 막는가
- [ ] 환불 조건을 법률 검토로 확정했는가
