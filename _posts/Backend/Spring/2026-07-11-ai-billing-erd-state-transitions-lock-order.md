---
title: "AI 결제 시스템의 ERD와 상태 전이, 잠금 순서 설계"
description: "주문, 구독, 크레딧, 환불이 서로 어긋나지 않도록 테이블 관계와 상태 전이를 정하고, 조건부 UPDATE와 잠금 순서를 적용하는 방법을 Kotlin 코드로 정리합니다. 순서를 지키지 않는 환불 경로도 분석합니다."
date: 2026-07-11 12:00:00 +0900
tags: [spring-boot, kotlin, database, transaction, concurrency]
alt_url: /en/posts/ai-billing-erd-state-transitions-lock-order/
mermaid: true
redirect_from:
  - /posts/ai-payment-system-architecture-erd-state-machine-design/
---

> 결제 하나가 확정되면 주문, 구독, 크레딧, 원장이 함께 바뀝니다. 이 글에서는 각 테이블의 상태가 언제 바뀔 수 있는지 먼저 정하고, 여러 행을 바꿀 때는 주문, 구독, 크레딧 계정 순서로 잠급니다. 이 순서를 따르지 않는 환불 경로가 지금은 왜 문제없고, 언제 교착으로 바뀌는지도 살펴봅니다.

> Java 21, Kotlin 2.3.21, Spring Boot 4.1.4로 만든 예제의 설계입니다. DB 동작은 PostgreSQL 17의 기본 격리 수준인 Read Committed를 기준으로 설명합니다. 테스트에서 결제사 응답은 모두 MockWebServer로 만든 가짜 서버가 보냈으며, 실제 토스페이먼츠 API로는 확인하지 않았습니다. 코드는 핵심만 발췌했습니다.
{: .prompt-info }

## 1. 결제 하나가 여러 테이블을 바꿀 때 생기는 문제

월 10,000원 구독의 갱신 결제가 승인됐다고 하겠습니다. 서버는 네 가지를 바꿔야 합니다.

- 주문을 완료로 바꿉니다.
- 구독을 다음 회차로 넘깁니다.
- 남은 크레딧을 정리하고 새 크레딧을 지급합니다.
- 지급 내역을 원장에 남깁니다.

한 트랜잭션으로 묶으면 일부만 저장되는 일은 막을 수 있습니다. 하지만 같은 순간에 다른 요청도 들어옵니다. 고객이 해지 버튼을 누르고, AI 요청이 크레딧을 예약하고, 조회 배치가 같은 주문을 다시 확인합니다. 이때 생길 수 있는 문제는 세 가지입니다.

| 상황 | 결과 | 필요한 규칙 |
| :--- | :--- | :--- |
| 승인 응답과 조회 배치가 같은 결제를 함께 반영 | 크레딧을 두 번 지급 | 상태를 바꾼 한쪽만 지급 |
| 두 작업이 구독과 크레딧을 반대 순서로 잠금 | 서로 기다리다 한쪽이 실패 | 모두 같은 순서로 잠금 |
| 결제사 응답이 오지 않음 | 돈을 받았는데 실패로 처리 | "모름"을 상태로 저장 |

그래서 기능을 만들기 전에 네 가지를 먼저 정했습니다.

1. 테이블마다 맡는 사실을 하나로 정하고, 바뀔 수 있는 상태를 적습니다.
2. 상태를 바꾼 실행자만 후속 작업을 합니다.
3. 여러 행을 바꿀 때는 **주문 → 구독 → 크레딧 계정** 순서로 잠급니다.
4. 결제사는 트랜잭션 밖에서 부르고, 결과를 모르면 모른다고 저장합니다.

## 2. 주문, 구독, 크레딧 테이블의 관계

전체 테이블 중 돈과 크레딧의 흐름을 정하는 여섯 개만 추렸습니다.

```mermaid
%%{init: {"er": {"minEntityWidth": 60, "minEntityHeight": 40, "entityPadding": 8, "nodeSpacing": 30, "rankSpacing": 50}}}%%
erDiagram
    subscriptions |o..o{ payment_orders : "청구"
    payment_orders |o..o| credit_lots : "지급"
    payment_orders ||..o{ credit_refunds : "환불"
    credit_accounts ||--o{ credit_lots : "보유"
    credit_accounts ||--o{ credit_holds : "예약"
    credit_lots ||--o{ credit_refunds : "회수"
```

실선은 외래 키가 있는 관계입니다. 점선은 구독 ID, 주문번호, `paymentKey`를 값으로만 저장하고 외래 키는 두지 않은 관계입니다. 잘못된 값이 들어가도 DB가 막아 주지 않으므로, 이 값은 서버가 만들거나 이미 저장된 행에서만 가져옵니다. 무료 지급이나 이월처럼 결제 없이 생긴 크레딧 묶음에는 연결된 주문이 없습니다.

| 테이블 | 책임지는 사실 |
| :--- | :--- |
| `payment_orders` | 얼마를 청구했고 결제됐는가. 가입, 갱신, 업그레이드, 충전이 모두 여기에 남음 |
| `subscriptions` | 지금 어떤 조건으로 몇 번째 회차를 이용 중인가 |
| `credit_accounts` | 사용자당 한 행. 사용 한도 설정을 담고, 크레딧을 바꿀 때 잠그는 기준이 됨 |
| `credit_lots` | 지급 건마다 만료일이 다른 크레딧 묶음(로트)에 얼마나 남았는가 |
| `credit_holds` | 진행 중인 AI 요청이 크레딧을 얼마나 묶어 두었는가 |
| `credit_refunds` | 환불 요청 한 건이 어디까지 처리됐는가 |

그림에서 뺀 원장(`ledger_entries`, `ledger_lines`)은 크레딧이 바뀔 때마다 추가만 되는 기록입니다. 예약 하나가 어떤 로트에서 얼마씩 가져왔는지는 `credit_hold_allocations`에 있습니다. 원장과 로트의 관계는 [복식부기 원장과 만료순 차감](/posts/ai-credit-double-entry-ledger-fefo/)에서 설명합니다.

이 구조에서 중요한 결정은 두 가지입니다.

**주문과 구독의 상태를 나눴습니다.** 구독 테이블에 "결제 중"을 넣으면 갱신, 재시도, 업그레이드가 한 칸을 두고 다툽니다. 주문을 따로 두면 구독은 이용 상태만, 주문은 결제 결과만 표현합니다. 한 회차의 갱신이 두 번 거절되면 구독은 그대로 한 행이고, 그 회차의 주문이 두 행 생깁니다.

**잠금 기준을 계정 한 행으로 정했습니다.** 크레딧 하나를 쓰는 데도 여러 로트를 읽고 고릅니다. 로트를 하나씩 잠그면 작업마다 잠그는 순서를 또 정해야 합니다. 사용자당 한 행을 먼저 잠그면 그 아래의 로트, 예약, 한도를 한 번에 보호할 수 있습니다. 대신 같은 사용자의 크레딧 작업은 한 줄로 처리됩니다.

## 3. 상태 전이와 결과를 모르는 상태

주문의 주요 흐름은 다음과 같습니다.

```mermaid
flowchart TD
    A["READY<br/>주문 생성"] --> B["CONFIRMING<br/>결제사 요청"]
    B -->|"응답 없음"| C["UNKNOWN<br/>결과 모름"]
    B -->|"승인"| D["DONE<br/>결제 완료"]
    C -->|"승인 확인"| D
    C -->|"실패 확인"| F["FAILED<br/>결제 실패"]
    B -->|"거절"| F
    D -->|"환불"| E["CANCELED<br/>전액 취소"]
```

그림을 작게 유지하려고 일부 화살표를 뺐습니다. 허용하는 변경 전체는 코드 한 곳에 모아 두었습니다.

```kotlin
// payment/PaymentOrder.kt, PaymentOrderStatus
fun canTransitionTo(next: PaymentOrderStatus): Boolean = next in when (this) {
    READY -> setOf(CONFIRMING, DONE, FAILED, CANCELED)
    CONFIRMING -> setOf(DONE, FAILED, UNKNOWN, CANCELED)
    UNKNOWN -> setOf(CONFIRMING, DONE, FAILED, CANCELED)
    // 로컬은 실패로 봤지만 PG 조회로 승인이 확인된 경우의 복구 경로
    FAILED -> setOf(DONE)
    DONE -> setOf(PARTIAL_CANCELED, CANCELED)
    PARTIAL_CANCELED -> setOf(PARTIAL_CANCELED, CANCELED)
    CANCELED -> emptySet()
}
```

`FAILED`는 끝난 상태가 아닙니다. 우리가 실패로 닫은 뒤에 승인이 확인될 수 있기 때문입니다. 반대로 `DONE`은 취소 쪽으로만 움직입니다. 이 성질은 6절에서 환불의 잠금 순서를 따질 때 다시 나옵니다.

나머지 상태는 더 단순합니다.

| 대상 | 허용하는 변경 |
| :--- | :--- |
| 구독 | `INCOMPLETE` → `ACTIVE`, `CANCELED`<br/>`ACTIVE` → `PAST_DUE`, `CANCELED`<br/>`PAST_DUE` → `ACTIVE`, `CANCELED`<br/>`CANCELED` → `ACTIVE`(실패로 닫은 첫 결제의 승인이 뒤늦게 확인된 경우) |
| 예약 | `HOLDING` → `SETTLED`, `RELEASED`, `EXPIRED` |
| 환불 | `PENDING` → `DONE`, `FAILED`, `UNKNOWN`<br/>`UNKNOWN` → `DONE`, `FAILED` |

주문과 달리 구독의 변경은 한 함수에 모여 있지 않습니다. 갱신에 성공하면 구독은 `ACTIVE`인 채로 회차만 올라가며, 이때는 상태 대신 회차를 확인합니다. `CANCELED`에서 돌아올 때의 문제는 7절에서 다룹니다. 구독 상태가 바뀌는 조건은 [정기 구독의 갱신과 해지](/posts/billing-key-subscription-renewal-retry-cancel/), 예약은 [사용량 예약과 정산](/posts/ai-credit-metering-hold-settle-reset-concurrency/)에서 다룹니다.

### 모르는 동안 무엇을 막을지도 정한다

결제사 호출은 트랜잭션 밖에서 합니다. 안에서 부르면 응답을 기다리는 내내 DB 커넥션과 행 잠금을 쥐게 됩니다. 커넥션이 고갈되는 과정은 [결제 승인 호출과 트랜잭션 분리](/posts/ai-payment-toss-confirm-pipeline-connection-isolation/)에서 측정했습니다.

그러면 "요청은 보냈지만 결과는 저장하지 못한" 시간이 생깁니다. 이때 타임아웃을 실패로 저장하면 사용자가 다시 결제해 돈을 두 번 낼 수 있습니다. 성공으로 저장하면 받지 않은 돈으로 크레딧을 줍니다. 그래서 `UNKNOWN`을 둡니다.

이름만 붙이면 부족합니다. 모르는 동안 **다른 작업이 무엇을 하면 안 되는지**까지 정해야 합니다.

| 끝나지 않은 상태 | 그동안 막는 일 |
| :--- | :--- |
| 구독 주문이 `READY`, `CONFIRMING`, `UNKNOWN` | 해지, 카드 변경, 요금제 변경, 새 청구 |
| 환불이 `PENDING`, `UNKNOWN` | 묶어 둔 크레딧의 사용. 구독 결제의 환불이면 구독 변경과 청구도 막음 |
| 구독이 `INCOMPLETE` | 같은 사용자의 새 가입 |

행 잠금은 커밋하면 풀리므로 결제사를 기다리는 동안의 보호는 상태가 맡습니다. **짧은 구간은 잠금이, 긴 구간은 저장된 상태가 지키는 구조**입니다. `UNKNOWN`을 끝내는 방법은 결제와 환불이 서로 다르며, 환불은 [부분 환불의 멱등 처리](/posts/credit-partial-refund-subscription-refund-idempotency/)에 정리했습니다.

## 4. 조건부 UPDATE와 행 잠금의 구분

상태를 읽고 비교한 뒤 저장하면, 두 요청이 같은 상태를 읽고 둘 다 저장할 수 있습니다. 주문은 비교와 변경을 SQL 한 문장으로 처리합니다. 이런 방식을 CAS(compare-and-set)라고 부릅니다.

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

수정 건수가 1이면 이 호출이 상태를 바꾼 것이고, 0이면 다른 실행자가 먼저 바꾼 것입니다. 승인은 같은 조건에 `paymentKey`까지 저장하는 `markDone()`이 맡고, 환불도 환불 행을 같은 방식으로 바꿉니다. 크레딧은 `markDone()`에서 1을 받은 쪽만 지급하고, 환불 행을 `DONE`으로 바꾼 쪽만 회수합니다.

두 `UPDATE`가 겹치면 뒤의 것은 앞 트랜잭션이 끝날 때까지 기다립니다. PostgreSQL의 Read Committed에서는 앞 트랜잭션이 커밋하면 바뀐 행으로 `WHERE`를 다시 검사합니다. 상태가 이미 `DONE`이면 조건에 맞지 않아 0건이 됩니다. Repeatable Read에서는 0건 대신 직렬화 오류가 나므로 재시도 방법이 달라집니다.

{% linkpreview "https://www.postgresql.org/docs/17/transaction-iso.html" %}

모든 상태를 이 방식으로 바꾸지는 않습니다. 판단에 필요한 정보가 한 행에 있는지에 따라 나눴습니다.

| 대상 | 방식 | 이유 |
| :--- | :--- | :--- |
| 주문, 환불 | 조건부 `UPDATE` | 이전 상태만 맞으면 바꿀 수 있음 |
| 구독 | 행을 `FOR UPDATE`로 잠그고 다시 읽음 | 해지 여부, 회차, 진행 중인 주문과 환불을 함께 봐야 함 |
| 크레딧, 예약 | 계정 행을 `FOR UPDATE`로 잠금 | 여러 로트와 예약의 합계를 봐야 함 |

구독과 계정은 잠금을 **얻은 뒤에** 값을 다시 읽습니다. 잠그기 전에 읽은 값은 기다리는 사이 바뀌었을 수 있습니다. Read Committed에서는 잠금을 얻은 뒤 실행한 조회가 앞 트랜잭션이 커밋한 내용을 봅니다. 격리 수준을 올렸을 때 이 방식이 깨지는 예는 [AI 사용 한도 구현](/posts/ai-usage-limits-five-hour-weekly-model/)에 있습니다.

## 5. 잠금 순서와 갱신 결제 따라가기

교착은 두 트랜잭션이 서로 가진 잠금을 기다릴 때 생깁니다. PostgreSQL은 교착을 발견하면 한쪽을 중단시킵니다. 문서가 권하는 예방법은 모든 코드가 같은 순서로 잠그는 것입니다. 트랜잭션을 연 채 오래 기다리지 말라고도 안내합니다.

{% linkpreview "https://www.postgresql.org/docs/17/explicit-locking.html" %}

예제의 순서는 주문 → 구독 → 크레딧 계정입니다. 결제가 확정되는 흐름이 이 방향이라 그대로 규칙으로 삼았습니다. 주의할 점은 `SELECT ... FOR UPDATE`만 잠금이 아니라는 것입니다. **조건부 `UPDATE`도 바꾼 행을 커밋할 때까지 잠급니다.** 그래서 주문의 상태 변경도 순서에 넣어야 합니다.

갱신 결제의 승인이 확인되면 다음 순서로 진행합니다. 모두 한 트랜잭션입니다.

1. 주문을 `DONE`으로 바꿉니다. 0건이면 여기서 끝냅니다.
2. 구독 행을 잠그고 다음 회차로 넘깁니다.
3. 계정 행을 잠그고 크레딧을 초기화한 뒤 새로 지급합니다.
4. 원장에 전표를 추가하고 커밋합니다.

2번과 3번은 주문 종류별 처리기가 맡습니다.

```kotlin
// subscription/SubscriptionOrderHandler.kt
override fun onCompleted(order: PaymentOrder) {
    val sub = subscriptions.lock(order.subscriptionId!!)
    // ... 생략: 주문 조건 읽기, 차액 결제 처리 후 반환, 시작 시각 계산
    check(subscriptions.advance(sub.id, cycle, contract, start)) { "구독 회차 불일치: ${order.orderId}" }
    val policy = if (isPlanChange) CreditResetPolicy.HardReset else sub.resetPolicy
    ledger.reset(
        order.userId, policy, order.credits, creditExpiry(contract.interval.creditPeriodEnd(start, 1)), order.orderId, source,
    )
}
```

`lock()`은 `SELECT ... FOR UPDATE`이고, `ledger.reset()`은 안에서 계정 행을 잠급니다. `creditExpiry()`는 갱신이 늦어져도 이월할 크레딧이 먼저 만료되지 않도록 기간 끝에 3일을 더합니다. `advance()`에는 `WHERE current_cycle = :cycle - 1` 조건이 있습니다. 회차가 맞지 않으면 예외가 나서 주문의 `DONE`까지 함께 롤백됩니다. 구독은 그대로인데 결제만 완료로 남는 일을 막기 위해서입니다.

다른 작업은 필요한 행만 골라 잠급니다. 소스에서 두 행 이상을 바꾸는 경로를 찾아 정리하면 다음과 같습니다. 마지막 세 줄을 빼면 모두 같은 순서입니다. 괄호는 경우에 따라 잠그는 행입니다.

| 작업 | 잠그는 순서 |
| :--- | :--- |
| 구독 결제 확정, 실패, 승인 확인 전 취소 | 주문 → 구독 → (계정) |
| 충전 결제 확정, 자동 충전 실패와 승인 확인 전 취소 | 주문 → 계정 |
| 구독 종료, 연간 구독의 월별 지급 | 구독 → 계정 |
| 환불 접수 | (구독) → 계정 → 새 환불 추가 |
| 환불 거절 반영 | (구독) → 계정 → 환불 |
| 구독 청구 시작 | 구독 → 새 주문 추가 |
| 자동 충전 시작 | 계정 → 새 주문 추가 |
| **환불 확정** | (구독) → 계정 → 환불 → **주문** |

웹훅은 이벤트 행을 먼저 추가한 뒤 주문부터 같은 순서를 따릅니다. AI 요청의 예약과 정산, 운영자의 크레딧 조정은 계정만 잠급니다. 해지 예약이 지난 구독을 정리하는 일도 예약 전에 별도 트랜잭션으로 끝냅니다. 계정을 쥔 채 구독을 잠그지 않기 위해서입니다.

아래 세 줄은 주문이 뒤에 나옵니다. 이 중 두 줄은 새 행을 추가합니다. 커밋하기 전의 새 주문은 다른 트랜잭션에 보이지 않으므로, 그 주문을 먼저 잠근 채 구독이나 계정을 기다리는 상대가 있을 수 없습니다. 같은 주문번호를 동시에 추가하는 경우도 구독 행 잠금이나 매번 새로 만드는 번호 때문에 생기지 않습니다. 마지막 줄은 이미 있는 주문을 바꾸므로 따로 따져 봐야 합니다.

## 6. 순서를 거꾸로 밟는 환불 확정

구독 결제의 환불을 처음부터 따라가 보겠습니다.

1. **접수:** 구독과 계정을 잠급니다. 환불 조건을 확인하고 크레딧을 묶은 뒤, 환불을 `PENDING`으로 저장하고 커밋합니다.
2. **결제사 호출:** 트랜잭션 없이 취소를 요청합니다. 이 동안 구독 변경과 청구는 `PENDING` 상태가 막습니다.
3. **확정:** 구독과 계정을 다시 잠급니다. 환불을 `DONE`으로 바꾼 호출만 크레딧을 회수하고, 주문을 취소로 바꾸고, 전액 환불이면 구독을 끝냅니다.

확정 단계의 코드입니다.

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

`lockForRefund()`는 구독 결제면 구독 행을 잠그고, 충전 결제면 아무것도 하지 않습니다. `finish()` 첫 줄의 주문 조회는 잠그지 않는 일반 조회입니다. 주문 행은 계정을 잠근 뒤 `completion.transition()`에서야 잠깁니다. 결제 확정과 **반대 방향**입니다.

교착이 되려면 상대가 **같은 주문을 쥔 채** 구독이나 계정을 기다려야 합니다. 주문을 바꾼 뒤 구독이나 계정으로 넘어가는 것은 결제의 완료, 실패, 승인 확인 전 취소를 처리하는 세 메서드뿐입니다. 이들은 주문이 `READY`, `CONFIRMING`, `UNKNOWN`, `FAILED` 중 하나일 때만 상태를 바꿉니다. 반면 환불은 `DONE`이나 `PARTIAL_CANCELED`인 주문에서만 시작하고, 한 번 `DONE`이 된 주문은 앞의 네 상태로 돌아가지 않습니다. 환불 중인 주문에 결제 확정이 다시 들어와도 0건을 받고 끝나므로 구독 잠금까지 가지 않습니다.

즉 이 경로를 지켜 주는 것은 잠금 순서가 아니라 **상태 전이 규칙**입니다. 그래서 규칙이 바뀌면 안전도 사라집니다. 예를 들어 결제사 화면에서 취소된 결제를 [웹훅](/posts/toss-payments-webhook-duplicate-order-external-cancel/)이 반영할 때, 지금은 주문 상태만 바꾸고 크레딧은 담당자에게 맡깁니다. 여기에 크레딧 자동 회수를 넣으면 웹훅은 주문 → 계정, 환불은 계정 → 주문으로 잠급니다. 같은 주문에서 겹치면 교착이 될 수 있습니다.

이런 기능을 더할 계획이라면 환불 확정도 주문부터 잠그도록 바꾸는 편이 낫습니다. 예외가 없어지므로 상태 조합을 따질 필요도 없어집니다. 예외를 남긴다면 왜 안전한지 코드 옆에 적어 두어야 합니다. 이 예제도 환불에서 행을 잠그는 메서드의 주석에 주문이 마지막에 오는 이유와 전제를 남겼습니다.

> 위 판단은 소스의 잠금 지점을 모두 읽고 내린 것입니다. 한 사용자에게 결제, 환불, 갱신, 해지 등을 섞어 실행한 테스트에서도 PostgreSQL이 센 교착은 0건이었지만, 이 테스트는 웹훅을 포함하지 않습니다. 기록한 실행에서 구독 환불은 40번 중 한 번만 성공했으므로 교착이 없다는 증명도 아닙니다. 방법과 한계는 [PostgreSQL 동시성 검증](/posts/billing-h2-to-postgresql-concurrency-verification/)에 있습니다.
{: .prompt-info }

## 7. 조회와 변경 사이의 틈, 적용 전 점검

순서와 상태를 정해도 틈은 남을 수 있습니다. 소스를 다시 읽으면서 중단된 가입을 정리하는 배치에서 두 곳을 찾았습니다. 배치가 대상을 조회한 뒤 다른 트랜잭션이 커밋되도록 겹쳐 실행하자 H2와 PostgreSQL에서 모두 재현됐습니다.

| 배치가 조회한 대상 | 그 사이 일어난 일 | 수정 전 | 수정 후 |
| :--- | :--- | :--- | :--- |
| 10분 넘은 `READY` 주문 | 결제 요청 시작 | 주문 `FAILED` | 주문 `CONFIRMING` 유지 |
| 10분 넘은 `INCOMPLETE` 구독 | 첫 결제 확정 | 구독 `CANCELED` | 구독 `ACTIVE` 유지 |

두 번째 테스트는 결제 확정 전체를 실행하지 않고, 확정이 하는 일 중 구독을 다음 회차로 넘기는 부분만 겹쳐 실행했습니다.

첫 번째는 `READY`를 조회하고도 `UPDATE`의 조건에 `CONFIRMING`과 `UNKNOWN`까지 허용한 탓이었습니다. 조건을 `READY` 하나로 좁혔습니다. 두 번째는 "아직 `CANCELED`가 아니다"만 확인하고 구독을 끝냈습니다. 이제 구독을 잠근 뒤 상태와 진행 중인 주문을 다시 확인합니다.

```kotlin
// subscription/SubscriptionBillingService.kt
private fun endIfStillAbandoned(id: Long) = tx.inTx {
    val abandoned = subscriptions.lock(id).status == SubscriptionStatus.INCOMPLETE &&
        !orders.existsBySubscriptionIdAndStatusIn(id, PaymentOrderStatus.IN_FLIGHT)
    if (abandoned) subscriptions.end(id, clock.now())
}
```

두 경우 모두 조건부 `UPDATE`를 쓰고 있었지만 막지 못했습니다. **조회한 조건과 변경할 때의 조건이 다르면 CAS나 잠금을 써도 틈이 생깁니다.**

아직 해결하지 않은 틈도 있습니다. 첫 결제를 실패로 닫은 뒤 승인이 확인되면 `CANCELED`였던 구독이 다시 `ACTIVE`가 됩니다. 그 사이 사용자가 새로 가입했다면 사용자당 구독 하나라는 제약에 걸려 반영이 롤백됩니다. 돈은 받았지만 주문은 `FAILED`로 남으므로 사람이 환불해야 합니다. 예제는 `FAILED` 주문을 다시 조회하지 않아서 이런 승인을 스스로 찾아내지도 못합니다. 가짜 결제사에서 늦게 승인하고 테스트가 웹훅을 직접 보내 보니 예상대로 새 구독만 유지되고 예전 주문은 `FAILED`로 남았습니다. 실제 서비스라면 결제사의 거래 내역과 주문을 정기적으로 대조하는 절차가 필요합니다.

모든 서비스에 이 구조가 필요하지는 않습니다. 단건 결제만 받고 결제 뒤에 바꿀 데이터가 주문 한 행이라면 조건부 `UPDATE`로 충분합니다. 구독이나 크레딧처럼 함께 바뀌는 행이 생길 때 잠금 순서를 정하면 됩니다. JPA의 비관적 잠금과 낙관적 잠금 중에서 고르는 기준은 [DDD 애그리거트의 잠금 전략](/posts/ddd-aggregate-transaction-locking-strategies/)에서 비교했습니다.

- [ ] 상태마다 다음에 갈 수 있는 상태를 한 곳에 적었는가
- [ ] 상태를 바꾼 호출만 지급과 회수를 실행하는가
- [ ] 결과를 모르는 동안 막아야 할 작업을 정했는가
- [ ] 조건부 `UPDATE`가 거는 잠금까지 포함해 순서를 적었는가
- [ ] 순서를 벗어난 경로마다 안전한 이유와 깨지는 조건을 남겼는가
- [ ] 조회한 상태와 `UPDATE`의 조건이 같은가
