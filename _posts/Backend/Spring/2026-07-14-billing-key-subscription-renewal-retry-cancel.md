---
title: "토스페이먼츠 빌링키 정기 구독의 갱신, 재시도, 해지 처리"
description: "빌링키 정기결제를 직접 돌릴 때 동시 가입, 갱신 거절, 해지, 카드 변경이 겹쳐도 한 번만 청구하는 방법과, 결과를 모르는 결제가 UNKNOWN에 갇히지 않게 정리하는 방법을 코드와 테스트로 설명합니다."
date: 2026-07-14 12:00:00 +0900
tags: [spring-boot, kotlin, transaction, concurrency, batch]
alt_url: /en/posts/billing-key-subscription-renewal-retry-cancel/
mermaid: true
redirect_from:
  - /posts/ai-subscription-billing-key-webhook-reconciliation/
---

> 토스페이먼츠 빌링키는 저장한 카드로 결제하는 수단일 뿐, 언제 청구하고 언제 멈출지는 서버가 정해야 합니다. 이 글에서는 가입, 갱신 실패, 해지, 카드 변경이 겹쳐도 한 번만 청구하고, 결과를 모르는 결제 때문에 구독이 멈추지 않게 하는 구조를 만듭니다.

> Java 21, Kotlin 2.3.21, Spring Boot 4.1.4, ShedLock 7.13.0에서 H2와 PostgreSQL 17로 같은 테스트를 실행했습니다. 결제 응답은 모두 MockWebServer로 만든 가짜 서버가 보냈으며, 실제 토스페이먼츠 API로는 확인하지 않았습니다. 며칠이나 몇 분이 지난 상황은 테스트용 시계를 옮겨 만들었고, 응답 유실은 읽기 타임아웃을 1초로 줄여 재현했습니다. 코드는 핵심만 발췌했고 import와 일부 주석은 생략했습니다.
{: .prompt-info }

## 1. 빌링키를 발급받은 뒤 서버가 맡는 일

고객이 카드를 등록하면 서버는 일회성 `authKey`를 `billingKey`로 바꿔 저장합니다. 그다음부터는 고객이 없어도 `POST /v1/billing/{billingKey}`로 결제할 수 있습니다. 여기까지가 결제사의 역할입니다. 토스페이먼츠는 정기결제 스케줄링을 제공하지 않습니다. 해지 기능도 따로 없으며, 다음 결제일에 승인 API를 부르지 않는 것이 해지입니다.

{% linkpreview "https://docs.tosspayments.com/guides/v2/billing/integration" %}

그래서 다음 상황은 모두 서버 코드가 판단해야 합니다.

- 가입 버튼을 두 번 누르거나 두 기기에서 동시에 가입한다.
- 결제일에 카드가 거절된다. 언제 다시 시도하고 언제 포기할 것인가.
- 배치가 청구를 시작하는 순간 고객이 해지한다.
- 미납 상태에서 고객이 카드를 바꾼다.
- 청구 요청은 보냈는데 응답이 오지 않는다.

구독 상태는 네 가지로 나눴습니다.

```mermaid
flowchart TD
    A["INCOMPLETE<br/>첫 결제 전"] -->|"결제 확정"| B["ACTIVE<br/>이용 중"]
    A -->|"결제 실패"| D["CANCELED<br/>종료"]
    B -->|"갱신 실패"| C["PAST_DUE<br/>미납"]
    C -->|"재결제 성공"| B
    C -->|"재시도 소진, 해지"| D
    B -->|"해지 후 기간 만료"| D
```

`INCOMPLETE`가 있어야 돈을 받았는지 모르는 가입을 이용 중인 구독으로 취급하지 않습니다. `PAST_DUE`는 갱신에 실패했지만 아직 재시도할 기회가 남은 상태입니다.

결제 자체는 별도의 주문이 `READY → CONFIRMING → DONE`으로 관리합니다. 확실히 거절되면 `FAILED`, 결과를 모르면 `UNKNOWN`입니다. 결제 API를 트랜잭션 밖에서 호출하고 응답을 분류하는 방법은 [결제 승인 호출과 트랜잭션 분리](/posts/ai-payment-toss-confirm-pipeline-connection-isolation/)에서 다뤘습니다. 이 글은 그 주문 결과가 구독을 어떻게 바꾸는지에 집중합니다. 요금제 변경 금액과 연간 결제는 [요금제 버전 관리와 연간 결제](/posts/subscription-plan-versioning-upgrade-annual-billing/)에서 다룹니다.

## 2. 동시에 가입해도 구독과 첫 결제는 하나

가입할 때 "이용 중인 구독이 있는지" 조회한 뒤 새로 만들면 두 요청이 모두 "없음"을 읽을 수 있습니다. 조회 대신 DB의 `UNIQUE` 제약으로 막았습니다.

```sql
-- db/migration/V1__phase1.sql 의 subscriptions 일부
    user_id              VARCHAR(64)  NOT NULL,
    -- 끝나지 않은 구독에만 user_id 를 넣어 사용자당 한 개를 보장한다.
    active_user_id       VARCHAR(64)  UNIQUE,
```

`active_user_id`에는 끝나지 않은 구독만 사용자 ID를 넣고, 구독이 끝나면 `NULL`로 비웁니다. PostgreSQL과 H2의 기본 설정에서는 `NULL`이 여러 개 있어도 `UNIQUE`에 걸리지 않으므로 지난 구독 이력은 그대로 쌓입니다. 진행 중인 구독만 사용자당 하나로 제한됩니다.

중요한 것은 순서입니다. 결제한 뒤가 아니라 **빌링키를 발급하기 전에** 이 자리를 차지합니다.

```kotlin
// subscription/SubscriptionBillingService.kt 의 subscribe() 일부
val id = subscriptions.claim(userId, customerKey, PlanContract(plans.current(plan, clock.now()), interval), rolloverCap, clock.now())
val billingKey = try {
    // authKey 는 한 번만 쓸 수 있고 아직 청구 전이므로, 실패하면 카드 등록부터 다시 하게 한다.
    toss.issueBillingKey(authKey, customerKey, "issue-$customerKey-$id").billingKey
} catch (e: Exception) {
    subscriptions.end(id, clock.now())
    throw e
}
check(subscriptions.saveBillingKey(id, billingKey)) { "가입이 중단된 구독입니다: $id" }
chargeNextCycle(subscriptions.find(id))
return subscriptions.find(id)
```

`claim()`은 `INCOMPLETE` 구독을 `INSERT`합니다. 이미 자리가 있으면 `DuplicateKeyException`을 충돌 오류로 바꿔 던지므로, 진 요청은 토스에 아무것도 보내지 않고 끝납니다. 같은 사용자가 동시에 네 번 가입한 결과입니다.

```text
동시 가입 4건: success=1 conflict=3 pgApprovals=1 credits=1000
```

첫 결제의 결과는 세 갈래입니다.

| 첫 결제 결과 | 구독 상태 | 고객이 할 수 있는 일 |
| :--- | :--- | :--- |
| 승인 | `ACTIVE` | 바로 이용 |
| 거절 | `CANCELED` | 곧바로 다시 가입 |
| 응답 없음 | `INCOMPLETE` | 결과가 확인될 때까지 대기 |

거절은 재시도하지 않습니다. 아직 서비스를 제공한 적이 없으니 하루 뒤에 갑자기 청구하는 것보다, 지금 화면에 있는 고객에게 다른 카드를 받는 편이 낫습니다. 종료하면서 `active_user_id`를 비우므로 바로 다시 가입할 수 있습니다. 테스트에서도 거절된 가입에는 크레딧이 지급되지 않았고, 다음 가입은 정상으로 끝났습니다.

빌링키를 받기 전이나 청구 요청을 보내기 전에 서버가 멈추면 `INCOMPLETE` 구독이 남습니다. 매시 정각에 도는 배치가 10분이 지난 이런 가입을 정리하므로, 다시 가입할 수 있기까지 최대 70분가량 걸릴 수 있습니다.

## 3. 회차와 시도 번호로 정하는 주문번호

갱신에서는 같은 청구를 두 번 시작해도 하나로 합쳐져야 합니다. 주문번호를 매번 새로 만드는 대신 구독의 현재 값으로 계산했습니다.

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

`sub-8-c2-a1`은 8번 구독의 2회차를 두 번째로 시도한 주문입니다. 멱등키는 앞에 `billing-`을 붙인 값입니다. 시도 번호는 주문을 **실패로 닫을 때만** 올립니다. 거절 응답을 받았을 때와, 6절처럼 결제가 없다고 판단했을 때입니다.

- **결과를 모를 때**: 주문번호와 멱등키를 그대로 둡니다. 토스는 같은 멱등키의 요청을 다시 처리하지 않고 첫 응답을 돌려주므로 이미 승인됐더라도 다시 결제되지 않습니다.
- **실패로 닫을 때**: 시도 번호를 올립니다. 같은 키로 다시 보내면 첫 거절 응답이 그대로 돌아오기 때문에, 카드 문제가 해결돼도 결제할 수 없습니다.

토스는 에러를 받은 뒤 원인을 확인하지 않고 멱등키만 바꿔 재시도하는 것은 위험하다고 안내합니다. 예제도 5xx나 처리 중이라는 응답은 거절로 보지 않고 `UNKNOWN`으로 둡니다. 멱등키는 처음 사용한 날부터 15일간 유효하므로 그 전에 결과를 정해야 합니다.

{% linkpreview "https://docs.tosspayments.com/reference/using-api/authorization" %}

실제 전송 권한은 주문 상태를 조건부로 바꾼 실행자 하나만 얻습니다.

```kotlin
// subscription/SubscriptionBillingService.kt 의 charge() 일부
val before = order.status
if (before != PaymentOrderStatus.READY && before != PaymentOrderStatus.UNKNOWN) return before
val acquired = tx.inTx {
    orders.transition(order.orderId, listOf(before), PaymentOrderStatus.CONFIRMING, null, clock.now()) == 1
}
if (!acquired) return orders.findByOrderId(order.orderId)!!.status
```

`transition()`은 `status`가 아직 `before`인 행만 바꾸는 `UPDATE`입니다. 바뀐 행이 0개면 다른 실행자가 처리하고 있다는 뜻이라 토스를 호출하지 않습니다.

### ShedLock은 정합성 장치가 아니다

배치는 매시 정각에 실행됩니다. 서버가 여러 대면 ShedLock으로 한 대만 실행하게 합니다. 하지만 이것만으로 중복 청구를 막을 수는 없습니다. ShedLock 문서는 작업이 `lockAtMostFor`보다 오래 걸리면 둘 이상의 프로세스가 락을 가질 수 있다고 설명합니다. 예제의 락은 최대 10분이고 자동결제 읽기 타임아웃은 65초입니다. 구독을 차례로 청구하므로 응답 없는 결제가 10건만 이어져도 650초로 10분을 넘깁니다.

{% linkpreview "https://github.com/lukas-krecan/ShedLock" %}

각 장치가 맡은 일은 다음과 같습니다.

| 장치 | 역할 |
| :--- | :--- |
| ShedLock | 여러 서버가 같은 배치를 도는 낭비를 줄이는 **최적화** |
| 구독 행 잠금 | 청구 주문을 만드는 동안 해지나 카드 변경이 끼어들지 못하게 함 |
| 주문번호 `UNIQUE` | 같은 회차, 같은 시도의 주문을 하나로 제한 |
| 상태 조건 갱신 | 한 주문을 동시에 두 번 보내지 않게 함 |
| 멱등키 | 다시 보낸 요청을 토스가 새 결제로 처리하지 않게 함 |

ShedLock을 거치지 않고 작업자 4개가 구독 5건을 동시에 갱신하게 했습니다. ShedLock을 쓴 경우도 함께 실행했습니다.

```text
락 없이 4워커 x 구독 5건: pgApprovals=5 duplicates=0 sampleOrderId=sub-3-c2-a0
ShedLock 동시 2실행자: acquired=1 skipped=1 pgApprovals=1
```

락이 없어도 구독마다 한 번만 승인됐습니다. ShedLock의 임대 방식과 긴 작업의 락 연장은 [경량 분산 Job Runner](/posts/lightweight-distributed-job-runner-shedlock/)에서 따로 정리했습니다.

## 4. 하루 간격 재시도와 미납 중 카드 변경

갱신이 거절되면 하루 간격으로 최대 3번 다시 시도합니다. 토스가 정한 횟수가 아니라 이 예제의 정책입니다. 결제 실패 처리는 주문을 `FAILED`로 바꾸는 트랜잭션 안에서 실행됩니다.

```kotlin
// subscription/SubscriptionOrderHandler.kt
override fun onFailed(order: PaymentOrder) {
    val sub = subscriptions.lock(order.subscriptionId!!)
    when {
        order.type != PaymentOrderType.SUBSCRIPTION_CYCLE -> subscriptions.recordPlanChangeFailure(sub.id)
        sub.status == SubscriptionStatus.INCOMPLETE -> lifecycle.end(sub)
        sub.renewalFailures >= SubscriptionLifecycleService.MAX_RETRIES -> {
            lifecycle.end(sub)
            notify(order, "결제에 계속 실패해 ${sub.plan} 구독을 종료했습니다.")
        }
        else -> {
            subscriptions.recordRenewalFailure(sub.id, clock.now().plus(SubscriptionLifecycleService.RETRY_INTERVAL))
            notify(order, "${sub.plan} 구독 결제에 실패했습니다. 하루 뒤 다시 시도합니다. 카드를 확인해 주세요.")
        }
    }
}
```

`recordRenewalFailure()`는 `PAST_DUE`로 바꾸고 다음 시도 시각을 저장합니다. 배치는 이 시각이 지난 구독만 조회하므로 매시간 실행돼도 하루에 두 번 청구하지 않습니다. 다음 시도 시각은 실패를 기록한 때부터 24시간 뒤이므로, 매시 정각에 도는 배치에서는 실제 간격이 25시간 가까이 될 수 있습니다. 테스트는 같은 날 배치를 두 번씩 돌려 이 점도 확인했습니다. `orders`는 갱신을 위해 보낸 청구 수입니다.

```text
갱신 실패 1: status=PAST_DUE orders=1
갱신 실패 2: status=PAST_DUE orders=2
갱신 실패 3: status=PAST_DUE orders=3
3번 재시도 후: status=CANCELED chargeCalls=4 topupCredits=50
```

결제일의 첫 청구 1번과 재시도 3번을 합쳐 4번입니다. 구독이 끝나면 요금제에 포함된 크레딧은 만료되고, 따로 충전한 50은 남습니다. 한 달 뒤 배치를 다시 돌려도 추가 청구는 없었습니다.

재시도하는 동안에도 이용은 막지 않습니다. 예제는 구독 크레딧의 만료일을 이용 기간이 끝난 뒤 3일로 잡아, 지난 기간에 남은 크레딧을 기존 요금제의 한도 안에서 계속 쓸 수 있게 했습니다. 테스트에서도 미납 상태에서 40크레딧을 쓸 수 있었고, 3일이 지나자 월 크레딧이 없어 거절됐습니다. 새 크레딧은 결제가 확정돼야 지급합니다. 끝내 결제되지 않으면 그동안 쓴 비용은 받지 못하므로, 원가가 큰 서비스라면 미납 즉시 막는 정책도 검토해야 합니다.

시도 번호(`attempt`)와 실패 횟수(`renewal_failures`)는 따로 저장합니다. 앞의 값은 주문번호를 겹치지 않게 하고, 뒤의 값은 언제 포기할지 정합니다. 하나로 합치면 요금제 변경 결제가 거절됐을 때도 갱신 재시도 기회가 줄어듭니다.

### 새 카드는 바로 결제하고 기회는 줄이지 않는다

고객이 미납 알림을 보고 카드를 바꿨는데 다음 재시도까지 기다리게 할 이유는 없습니다. 토스에는 빌링키를 갱신하는 절차가 없으므로 새 카드로 빌링키를 다시 발급하고, `PAST_DUE`라면 곧바로 청구합니다.

새 카드도 거절될 수 있습니다. 이 실패를 그대로 세면 고객이 카드를 바꿀수록 남은 기회가 줄어듭니다. 그래서 카드를 바꿀 때 실패 횟수를 하나 돌려줍니다.

```sql
-- subscription/Subscription.kt 의 replaceBillingKey()
UPDATE subscriptions SET billing_key = ?, renewal_failures = CASE WHEN renewal_failures > 0 THEN renewal_failures - 1 ELSE 0 END WHERE id = ?
```

실패 횟수가 1일 때 카드를 바꾸면 0이 되고, 새 카드가 거절되면 다시 1이 됩니다. 정상 카드로 한 번 더 바꾸면 바로 이용 상태로 돌아옵니다.

```text
미납 중 카드 변경: 새 카드 거절 후 renewalFailures=1, 정상 카드 status=ACTIVE
```

횟수를 돌려주는 부분을 일부러 빼면 같은 테스트에서 실패 횟수가 2가 됩니다.

이 방식에는 대가가 있습니다. 새 카드가 거절될 때마다 다음 시도가 그 시점부터 하루 뒤로 밀리고 횟수는 늘지 않습니다. 거절되는 카드를 계속 등록하면 미납 상태를 끌 수 있으므로, 카드 변경 횟수나 미납 유지 기간의 상한을 두는 것이 좋습니다. 예제에는 이 제한이 없습니다.

## 5. 해지와 갱신이 겹칠 때

해지는 상태에 따라 다르게 처리합니다.

- **이용 중**: 해지 예약만 표시하고, 이미 결제한 기간이 끝나면 종료합니다. 결제일이 지났는데 아직 갱신되지 않았다면 바로 종료합니다. 기간 안에 철회하면 표시만 지웁니다. 새로 청구하지 않고 원래 결제일을 유지합니다.
- **미납**: 이미 결제한 기간이 끝났으므로 바로 종료합니다. 유예로 남아 있던 크레딧과 재시도도 함께 사라집니다. 해지한 고객에게 며칠 뒤 재시도 결제가 되는 일을 막습니다.

문제는 배치가 구독을 조회한 뒤에 고객이 해지하는 경우입니다. 조회 결과만 믿으면 이미 해지한 구독을 청구합니다. 그래서 주문을 만들기 직전에 구독 행을 잠그고 다시 확인합니다.

```kotlin
// subscription/SubscriptionBillingService.kt
private fun createOrLoad(snapshot: Subscription, describe: (Subscription) -> Charge): PaymentOrder? = tx.inTx {
    val current = subscriptions.lock(snapshot.id)
    if (current.currentCycle != snapshot.currentCycle || current.attempt != snapshot.attempt) return@inTx null
    val charge = describe(current)
    orders.findByOrderId(charge.orderId)?.let { return@inTx it }
    if (current.status == SubscriptionStatus.CANCELED || current.cancelAtPeriodEnd) {
        throw SubscriptionConflictException("해지했거나 해지 예정인 구독은 청구하지 않습니다")
    }
    // 생략: 환불이나 다른 결제가 처리 중이면 거절하고, 아니면 READY 주문을 저장
}
```

해지와 카드 변경도 같은 행을 먼저 잠그고, 진행 중인 주문이 있으면 거절합니다.

```kotlin
// subscription/SubscriptionLifecycleService.kt 의 change() 일부
val sub = subscriptions.lock(current.id)
if (sub.status == SubscriptionStatus.CANCELED) throw SubscriptionNotFoundException()
// 결제사에 이미 요청했을 수 있는 동안 조건을 바꾸면 해지했는데도 청구되는 일이 생긴다.
if (sub.status == SubscriptionStatus.INCOMPLETE || orders.existsBySubscriptionIdAndStatusIn(sub.id, PaymentOrderStatus.IN_FLIGHT)) {
    throw SubscriptionConflictException("결제를 처리하고 있습니다. 잠시 후 다시 시도해 주세요")
}
```

`IN_FLIGHT`는 `READY`, `CONFIRMING`, `UNKNOWN`입니다. 행 잠금은 주문을 만드는 짧은 트랜잭션에서만 유지하고, 토스 응답을 기다리는 동안에는 이 주문이 해지를 막습니다. 그래서 결과는 둘 중 하나로 정해집니다.

- **해지가 먼저 잠그면** 배치는 해지된 구독을 보고 주문을 만들지 않습니다.
- **청구가 먼저 잠그면** 해지는 결제가 끝날 때까지 거절됩니다. 승인된 뒤 들어온 해지는 새로 결제한 기간의 끝으로 예약되고, 거절됐다면 미납 상태이므로 바로 종료됩니다.

결제일이 된 구독에 해지와 배치를 동시에 실행하기를 15번 반복했습니다. 두 순서가 모두 나오도록 해지 요청을 회차마다 조금씩 늦췄습니다.

```text
해지와 갱신 경합 15R: {CANCELED(charged=0)=5, ACTIVE(charged=1)=10}
```

이 분포는 H2에서 한 번 실행한 값이며 의미가 없습니다. 같은 테스트가 PostgreSQL 17에서는 11과 4로 나왔고, 실행할 때마다 달라집니다. 확인할 것은 `CANCELED`인데 청구된 경우와 두 번 청구된 경우가 한 번도 없었다는 점입니다. 청구 직전의 해지 확인을 일부러 지우면 이 테스트가 실패합니다.

청구 중에는 해지가 거절되므로 화면은 "결제를 확인하고 있으니 잠시 후 다시 시도해 달라"고 안내해야 합니다. 이 거절이 오래가지 않으려면 `UNKNOWN`이 반드시 끝나야 합니다. 요청을 보낸 뒤 서버가 멈춰 `CONFIRMING`에 남은 주문도 2분이 지나면 `UNKNOWN`으로 옮겨 함께 정리합니다. 이 경로는 테스트로 재현하지 않았습니다.

## 6. 완료 웹훅이 없는 자동결제와 UNKNOWN 정리

토스 문서에 따르면 자동결제는 요청에 이어 바로 승인되므로 **결제가 완료돼도 웹훅을 보내지 않습니다.** 응답을 놓쳤을 때 웹훅을 기다리면 영원히 알 수 없습니다. 서버가 주문번호로 직접 조회해야 합니다. 문서의 이 설명은 완료에 관한 것이며, 자동결제의 취소나 승인 실패까지 웹훅이 없다고 넓혀 읽지는 않았습니다.

{% linkpreview "https://docs.tosspayments.com/reference/using-api/webhook-events" %}

토스는 자동결제 승인에 최대 60초가 걸리니 타임아웃을 60초 이상으로 잡으라고 안내합니다. 예제는 자동결제만 65초로 늘렸습니다. 더 짧으면 정상 처리 중인 결제까지 `UNKNOWN`이 됩니다.

하지만 조회만 반복하면 끝나지 않는 주문이 있습니다. 테스트에서 다음 두 경우를 재현했습니다. 주문번호 조회는 승인된 결제를 찾는 API입니다. 가짜 서버는 승인되지 않은 결제에 `404 NOT_FOUND_PAYMENT`를 돌려주는데, 처음 코드는 404를 "아직 모름"으로만 처리했습니다.

| 상황 | 수정 전, 11분 뒤 | 수정 후, 11분 뒤 |
| :--- | :--- | :--- |
| 첫 결제 요청이 토스에 닿지 않음 | 주문 `UNKNOWN`, 구독 `INCOMPLETE`. 다시 가입할 수 없음 | 주문 `FAILED`. 다시 가입할 수 있음 |
| 갱신 거절 응답을 놓침 | 주문 `UNKNOWN`, 구독 `ACTIVE`. 재시도가 시작되지 않음 | 주문 `FAILED`, 구독 `PAST_DUE` |

첫 번째는 2절의 `active_user_id`가 자리를 계속 차지해서 생깁니다. 동시 가입을 막던 제약이 고객을 가둔 셈입니다.

두 번째는 같은 멱등키로 다시 보내도 풀리지 않습니다. 첫 거절이 그대로 돌아오지만, 코드는 재시도에서 받은 거절을 최초 요청이 실패했다는 증거로 보지 않고 `UNKNOWN`을 유지합니다. 조회도 404이므로 어느 쪽으로도 끝나지 않습니다.

수정한 코드는 404가 충분히 오래 이어지면 실패로 닫습니다.

```kotlin
// payment/PaymentReconciliationService.kt 의 reconcile() 일부
} catch (e: TossApiException) {
    // 요청이 닿지 않았거나 거절된 결제는 계속 조회되지 않는다. 늦게 처리될 시간을 충분히 준 뒤 실패로 닫는다.
    if (e.paymentNotFound && orders.findByOrderId(orderId)!!.updatedAt <= clock.now().minus(NOT_FOUND_GRACE)) {
        completion.fail(orderId, "PG_NOT_FOUND")
        return completion.status(orderId)
    }
    log.warn("대사 보류 order={} code={}", orderId, e.code)
    return PaymentOrderStatus.UNKNOWN
}
```

`NOT_FOUND_GRACE`는 10분입니다. 문서의 최대 처리 시간 60초보다 넉넉하게 잡았습니다. `completion.fail()`은 4절의 `onFailed()`를 부르므로, 직접 받은 거절과 똑같이 첫 결제는 종료되고 갱신은 하루 뒤 재시도로 이어집니다. 타임아웃이나 다른 오류는 결제가 없다는 뜻이 아니어서 닫지 않습니다.

```text
토스에 닿지 않은 첫 결제: 11분 뒤 order=FAILED current=null
놓친 갱신 거절: 11분 뒤 order=FAILED subscription=PAST_DUE
```

갱신 테스트에서는 하루 뒤 카드가 정상으로 돌아오자 2회차가 결제됐고, 이 구독의 승인은 첫 결제와 갱신을 합쳐 2건이었습니다.

10분은 마지막 상태 변경부터 셉니다. 같은 주문을 다시 보낼 때마다 이 시각도 갱신되므로, 재전송 간격이 10분보다 짧으면 주문이 영원히 닫히지 않습니다. 예제는 조회를 1분마다, 청구 배치를 1시간마다 실행합니다.

> 실제 토스가 거절됐거나 닿지 않은 주문번호에 404를 돌려주는지는 확인하지 못했습니다. 또한 실패로 닫은 뒤에야 승인되는 예외가 있다면 다음 시도와 합쳐 이중 청구가 될 수 있습니다. 예제는 `FAILED` 주문을 다시 조회하지 않으므로, 운영에서는 새 시도를 만들기 전에 이전 주문번호를 한 번 더 조회하는 방법을 검토해야 합니다.
{: .prompt-warning }

## 7. 적용하기 전에 확인할 것

이 구조는 청구 시점과 재시도를 직접 정해야 할 때 필요합니다. 빌링키 결제를 쓰면서 이 책임을 피할 수는 없으므로, 구독 상품이 하나이고 가입자가 적다면 정기결제 관리까지 맡아 주는 서비스를 먼저 비교하는 편이 나을 수 있습니다.

예제에 없는 부분도 있습니다.

- **이전 빌링키 삭제**: 카드를 바꾸거나 구독이 끝나도 기존 빌링키를 삭제하지 않습니다. 토스의 `DELETE /v1/billing/{billingKey}`를 부르는 단계를 추가해야 합니다. 새 키를 저장한 뒤에 지워야 중간에 실패해도 결제할 카드가 남습니다.
- **빌링키 암호화**: 예제는 평문으로 저장합니다. 빌링키는 결제에 바로 쓰이는 비밀이므로 운영에서는 암호화해야 합니다.
- **환경 구분**: `sub-1-c1-a0` 같은 주문번호는 DB를 새로 만들면 다시 나올 수 있습니다. 같은 시크릿 키로 여러 개발 DB를 쓴다면 앞에 환경 이름을 붙여 멱등키가 겹치지 않게 합니다.

`customerKey`도 추측할 수 없는 값이어야 합니다. 토스는 22~255자를 요구하며, 순번이나 이메일처럼 유추할 수 있는 값은 안전하지 않다고 안내합니다.

{% linkpreview "https://docs.tosspayments.com/reference" %}

- [ ] 빌링키를 발급하기 전에 `UNIQUE` 제약으로 사용자당 구독 하나를 확보하는가
- [ ] 주문을 실패로 닫을 때만 시도 번호를 올리고, 결과를 모를 때는 주문번호와 멱등키를 유지하는가
- [ ] ShedLock을 꺼도 중복 청구가 없는지 테스트했는가
- [ ] 청구, 해지, 카드 변경이 같은 구독 행을 잠그고 진행 중인 주문을 확인하는가
- [ ] 자동결제의 결과를 직접 조회하고, `UNKNOWN`이 끝나는 조건과 시간을 정했는가
