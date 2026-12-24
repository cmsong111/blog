---
title: "AI 크레딧 추가 사용 상한과 자동 충전의 중복 결제 방지 구현"
description: "크레딧 사용 상한과 카드 결제 상한을 따로 두고, 자동 충전이 동시에 실행되거나 결제 결과를 모를 때도 사용자가 정한 금액을 넘겨 결제하지 않게 하는 방법을 코드와 테스트로 설명합니다."
date: 2026-07-21 12:00:00 +0900
tags: [spring-boot, kotlin, concurrency, transaction, batch]
alt_url: /en/posts/ai-credit-extra-usage-cap-auto-topup/
mermaid: true
---

> 자동 충전은 사용자가 화면을 보고 있지 않을 때 카드를 결제합니다. 진행 중인 충전을 하나로 제한하고 결과를 모르는 결제까지 월 상한에 넣으면, 배치가 동시에 돌거나 응답을 놓쳐도 사용자가 정한 금액 안에서만 새 결제를 시작합니다.

> Java 21, Kotlin 2.3.21, Spring Boot 4.1.4에서 H2와 PostgreSQL 17로 같은 테스트를 실행했고, 본문의 출력은 두 DB에서 같았습니다. 코드를 일부러 바꾼 비교는 H2에서만 했습니다. 결제 응답은 모두 MockWebServer로 만든 가짜 서버가 보냈으며, 실제 토스페이먼츠 API로는 확인하지 않았습니다. 시간 경과는 테스트용 시계를 옮겨 만들었습니다. 코드는 핵심만 발췌했고 import와 일부 주석은 생략했습니다.
{: .prompt-info }

## 1. 사용 상한과 결제 상한을 따로 두는 이유

AI 구독의 기본 제공량을 다 쓴 사용자에게는 따로 산 크레딧으로 계속 쓰는 길을 열어 줄 수 있습니다. 이 글에서는 이것을 **추가 사용**이라고 부릅니다. 산 크레딧이 줄어들 때 저장된 카드로 다시 채우는 기능은 **자동 충전**입니다.

둘 다 월 상한이 필요하지만 막는 대상이 다릅니다.

| 구분 | 추가 사용 상한 | 자동 충전 상한 |
| :--- | :--- | :--- |
| 제한하는 것 | 이번 달에 쓴 충전 크레딧(원화로 환산) | 이번 달에 자동으로 결제한 금액 |
| 확인하는 때 | AI 요청을 예약할 때 | 충전 주문을 만들 때 |
| 직접 산 크레딧 | 쓰면 포함 | 구매 금액은 포함하지 않음 |
| 상한에 걸리면 | 요청을 거절 | 결제하지 않고 알림 |

추가 사용 상한이 5,000원이어도 자동 충전 상한이 50,000원이면 카드에서는 10,000원이 나갈 수 있습니다. 반대로 자동 충전을 10,000원으로 막아도, 미리 사 둔 크레딧이 많으면 그보다 많이 쓸 수 있습니다. 화면에 "월 상한"이라고만 적으면 사용자가 어느 쪽을 정하는지 알 수 없습니다. "이번 달에 쓸 금액"과 "이번 달에 자동으로 결제할 금액"처럼 나눠 적어야 합니다.

실제 서비스도 이 둘을 구분합니다. OpenAI 도움말은 자동 충전의 월 상한이 자동 구매에만 적용되고, 크레딧을 따로 사는 것은 막지 않는다고 설명합니다. Claude 도움말은 월 지출 상한을 사용 크레딧에 쓸 최대 금액으로, 자동 충전을 별도의 선택 기능으로 안내합니다.

{% linkpreview "https://help.openai.com/en/articles/12642688-chatgpt-rate-card-for-plus-pro-and-business" %}

{% linkpreview "https://support.claude.com/en/articles/12429409-manage-usage-credits-for-paid-claude-plans" %}

### 기본값은 둘 다 꺼짐

기본 제공량이 끝났을 때 사용자가 기대하는 것은 "잠시 못 쓴다"일 수도, "돈을 더 내고 계속 쓴다"일 수도 있습니다. 서버는 어느 쪽인지 알 수 없으므로 돈이 드는 쪽은 사용자가 직접 켜야 합니다.

```sql
-- db/migration/V1__phase1.sql, V2__phase2.sql 의 관련 컬럼
    extra_usage_enabled  BOOLEAN DEFAULT FALSE NOT NULL,
    monthly_cap_krw      BIGINT  DEFAULT 0     NOT NULL CHECK (monthly_cap_krw >= 0)

ALTER TABLE credit_accounts ADD COLUMN auto_topup_enabled BOOLEAN DEFAULT FALSE NOT NULL;
ALTER TABLE credit_accounts ADD COLUMN auto_topup_threshold BIGINT DEFAULT 0 NOT NULL;
ALTER TABLE credit_accounts ADD COLUMN auto_topup_target BIGINT DEFAULT 0 NOT NULL;
ALTER TABLE credit_accounts ADD COLUMN auto_topup_cap_krw BIGINT DEFAULT 0 NOT NULL;
```

상한의 기본값도 0원입니다. 켜기만 하고 금액을 정하지 않으면 아무것도 쓰거나 결제하지 못합니다. 자동 충전을 켜는 API는 추가 사용이 켜져 있고 이용 중인 구독이 있을 때만 받아 줍니다. 월 상한은 목표량을 한 번에 채울 금액 이상이어야 하고, 목표는 기준보다 100크레딧 이상 많아야 합니다. 차이가 너무 작으면 소액 결제가 잦아지기 때문입니다.

예제는 1크레딧을 10원으로 계산하고, 자동 충전에는 구독 카드를 씁니다. 금액과 상한, 카드 선택은 모두 예시 정책입니다.

## 2. 기본 제공량을 넘은 요청에만 충전 크레딧 사용

요청이 들어오면 먼저 5시간, 주간, 모델별 한도와 월 크레딧을 확인합니다. 모두 통과하면 기본 제공량을 쓰고, 하나라도 모자라면 추가 사용이 가능한지 봅니다. 여러 한도를 계산하는 방법은 [5시간, 주간, 모델별 사용 한도](/posts/ai-usage-limits-five-hour-weekly-model/)에서 다뤘습니다.

```kotlin
// usage/AiUsageService.kt 의 reserve() 일부와 checkExtraUsage()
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

요청 하나는 기본 제공량과 충전 크레딧 중 한쪽만 씁니다. 기본 제공량이 40 남았는데 최대 60이 드는 요청이 오면 60 전부를 충전 크레딧에서 예약하고, 40은 더 작은 요청을 위해 남깁니다. 두 재원을 섞지 않으면 "이 요청은 왜 추가 사용으로 계산됐는가"에 답하기 쉽습니다. 대신 기본 제공량이 조금 남아 있어도 추가 사용이 시작될 수 있으니 화면에서 알려 주어야 합니다.

확인과 예약은 사용자의 크레딧 계정 행을 `FOR UPDATE`로 잠근 한 트랜잭션에서 끝납니다. `spentThisMonth`는 끝난 요청을 정산량으로, 진행 중인 요청을 **예약량**으로 셉니다. 그래서 실제 비용을 아직 모르는 스트리밍 요청도 최대 금액만큼 상한을 차지합니다. 예약과 정산은 [스트리밍 사용량의 예약과 정산](/posts/ai-credit-metering-hold-settle-reset-concurrency/)에서 설명했습니다.

추가 사용을 켜기 전에는 충전 크레딧이 2,000 있어도 요청이 거절됐습니다. 상한을 10,000원으로 정해 켜고 5,000원을 쓴 뒤에는 다음을 확인했습니다.

- 5,010원이 드는 요청은 `CAP_REACHED`로 거절됩니다.
- 3,000원짜리 요청 두 개를 동시에 보내면 하나만 통과합니다.

## 3. 진행 중인 자동 충전을 하나로 제한하는 방법

자동 충전은 1분마다 도는 배치가 맡습니다. 충전 크레딧이 기준보다 적으면 목표까지 채웁니다. 기준이 200, 목표가 1,000인데 잔액이 100이면 900크레딧을 9,000원에 삽니다.

```mermaid
flowchart TD
    A["계정 행 잠금"] --> B{"켜져 있고<br/>기준 미만인가"}
    B -->|"예"| C{"진행 중인<br/>충전이 없는가"}
    C -->|"예"| D{"월 상한<br/>안인가"}
    D -->|"예"| E["READY 주문 저장<br/>잠금 해제"]
    E --> F["잠금 밖에서<br/>카드 결제"]
```

어느 단계든 "아니요"면 결제하지 않고 끝납니다. 코드는 다음과 같습니다.

```kotlin
// usage/AutoTopupService.kt
/** 계정 잠금 안에서 잔액, 진행 중인 충전, 월 한도를 함께 확인해 동시에 실행돼도 한 번만 주문한다. */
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
            "이번 달 자동 충전 한도에 도달해 충전하지 않았습니다.",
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

`IN_FLIGHT`는 `READY`, `CONFIRMING`, `UNKNOWN`입니다. 결제사에 요청했거나 곧 요청할 주문, 결과를 모르는 주문이 모두 들어갑니다.

**계정 잠금만으로는 부족합니다.** 카드 결제를 기다리는 동안 잠금을 쥐고 있으면 DB 커넥션도 묶이므로, 주문을 저장하고 잠금을 푼 뒤 결제합니다. 그 사이 잔액은 아직 그대로입니다. 다음 실행자가 잠금을 얻으면 여전히 기준보다 적은 잔액을 봅니다. 이때 두 번째 결제를 막는 것이 저장해 둔 주문입니다.

끝나는 순간에도 틈이 없어야 합니다. 주문을 `DONE`으로 바꾸는 일과 크레딧 지급은 한 트랜잭션입니다. 두 커밋으로 나누면 "진행 중인 주문은 없는데 잔액은 아직 적은" 순간에 다시 결제할 수 있습니다.

같은 사용자의 자동 충전을 동시에 네 번 실행한 결과입니다.

```text
자동 충전 동시 4건: charged=1 credits=1000
```

계정 잠금은 그대로 두고 진행 중인 주문 확인만 빼면 네 번 모두 결제돼 4,000크레딧이 쌓였습니다. 이 테스트의 월 상한은 100,000원이라 네 번을 합쳐도 상한에 걸리지 않습니다. 상한은 피해의 크기를 정할 뿐 중복 결제를 막지는 못합니다.

### 배치 락과 역할이 다르다

```kotlin
// config/BillingScheduler.kt
@Scheduled(fixedDelayString = "PT1M", initialDelayString = "PT1M")
@SchedulerLock(name = "auto-topup")
fun autoTopup() = autoTopup.runAll()
```

ShedLock은 서버 여러 대가 같은 배치를 도는 일을 줄여 줍니다. 하지만 문서는 작업이 `lockAtMostFor`보다 길어지면 둘 이상의 프로세스가 락을 가질 수 있다고 안내합니다. 예제의 기본값은 10분이고, 사용자마다 최대 65초까지 결제 응답을 기다리며 차례로 처리합니다. 응답이 느린 결제가 이어지면 10분을 넘을 수 있습니다. 위 테스트가 ShedLock을 거치지 않고 서비스를 바로 부른 것도 이 때문입니다. ShedLock의 락 연장은 [경량 분산 Job Runner](/posts/lightweight-distributed-job-runner-shedlock/)에서, 락을 트랜잭션보다 먼저 풀었을 때의 문제는 [분산 락과 트랜잭션 경계](/posts/redis-distributed-lock-transaction-boundary/)에서 다뤘습니다.

{% linkpreview "https://github.com/lukas-krecan/ShedLock" %}

## 4. 월 상한을 넘는 충전은 줄이지 않고 건너뛰기

이번 달 결제액은 주문 테이블에서 계산합니다.

```kotlin
// usage/AutoTopupService.kt
/** 환불해도 한도는 돌아오지 않는다. 결과를 모르는 결제도 청구된 것으로 센다. */
private fun chargedBetween(userId: String, window: TimeWindow): Long =
    jdbc.sql(
        """SELECT COALESCE(SUM(amount), 0) FROM payment_orders WHERE user_id = ? AND type = 'AUTO_TOPUP'
           AND (status IN ('READY', 'CONFIRMING', 'UNKNOWN') OR paid_at IS NOT NULL) AND created_at >= ? AND created_at < ?""",
    ).params(userId, window.start.toDb(), window.end.toDb()).query(Long::class.java).single()
```

`paid_at`은 한 번 승인되면 환불 뒤에도 남습니다. 그래서 환불한 금액만큼 상한이 다시 열리지 않습니다. 거절돼 `FAILED`로 닫은 주문은 `paid_at`이 없으므로 세지 않습니다. 달은 한국 시간을 기준으로 나누고, 결제가 끝난 시각이 아니라 주문을 만든 시각으로 셉니다.

상한은 15,000원이고 첫 충전에 10,000원을 썼다고 해 보겠습니다. 다음 충전에 9,000원이 필요하면 5,000원어치만 사는 방법과 아예 사지 않는 방법이 있습니다.

| 방식 | 장점 | 단점 |
| :--- | :--- | :--- |
| 남은 금액만큼 줄여서 결제 | 상한까지 크레딧을 채움 | 정한 목표에 못 미치고, 소액 결제가 생길 수 있음 |
| 결제하지 않고 알림 | 결제 금액을 예상하기 쉬움 | 상한이 남아 있어도 충전이 멈춤 |

OpenAI는 월 상한 때문에 구매량이 줄어들 수 있다고 안내하므로 첫 번째 방식에 가깝습니다. 저는 두 번째를 골랐습니다. 사용자가 정한 것은 "목표까지 채우기"라서, 정하지 않은 금액을 결제하는 것보다 멈추고 물어보는 편이 설명하기 쉽다고 보았습니다. 크레딧이 끊기면 안 되는 서비스라면 첫 번째가 나을 수 있습니다.

테스트에서는 첫 충전 뒤 900크레딧을 쓰고 배치를 세 번 더 실행했습니다. 이어서 시계를 다음 달 1일로 옮겨 다시 실행했습니다.

```text
월 상한 15000원, 회당 10000원: 이번 달 결제=1 다음 달 결제=1
```

출력의 10,000원은 첫 충전 금액이고, 이후 충전은 쓴 만큼인 9,000원입니다. 세 번을 실행해도 한도 알림은 하나만 남았습니다. 알림의 중복 방지 키에 달의 시작 시각을 넣었기 때문입니다. 배치가 1분마다 돌기 때문에 이 처리가 없으면 알림이 1분에 하나씩 쌓입니다.

## 5. 카드가 거절되거나 결과를 모를 때

결제 요청은 `READY`를 `CONFIRMING`으로 바꾼 실행자만 보냅니다. 결과에 따른 처리는 다음과 같습니다.

| 결과 | 주문 | 자동 충전 | 월 상한 |
| :--- | :--- | :--- | :--- |
| 승인 | `DONE`, 크레딧 지급 | 유지 | 포함 |
| 카드 거절 | `FAILED` | 끄고 알림 | 제외 |
| 응답 없음 | `UNKNOWN` | 유지하되 다음 충전은 막음 | 포함 |

```kotlin
// usage/TopupOrderHandler.kt
/** 거절된 카드로 계속 청구하지 않도록 자동 충전을 끈다. */
override fun onFailed(order: PaymentOrder) {
    if (order.type != PaymentOrderType.AUTO_TOPUP) return
    accounts.disableAutoTopup(order.userId)
    notify(order, "자동 충전 결제에 실패해 자동 충전을 껐습니다. 카드를 확인한 뒤 다시 켜 주세요.")
}
```

구독 갱신은 거절돼도 [하루 간격으로 다시 시도](/posts/billing-key-subscription-renewal-retry-cancel/)하지만 자동 충전은 바로 끕니다. 잔액은 거절 뒤에도 기준보다 적으므로, 켜 두면 1분 뒤 같은 카드로 또 청구합니다. `onFailed`는 주문을 `FAILED`로 바꾸는 트랜잭션 안에서 실행됩니다. 진행 중인 주문이 사라지는 것과 설정이 꺼지는 것이 동시에 보이므로 그 사이에 새 주문이 끼어들지 못합니다.

응답을 놓쳤을 때는 결제가 됐을 수도 있습니다. 새 주문은 멱등키도 다르므로 결제사가 중복으로 걸러 주지 않습니다. 그래서 기존 주문의 결과를 조회로 확인할 때까지 기다립니다. 읽기 타임아웃을 1초로 줄이고 승인을 1.5초 늦춘 테스트에서 주문은 `UNKNOWN`이 됐고, 다시 실행해도 결제하지 않았습니다. 이후 조회로 승인을 확인해 1,000크레딧을 지급했고 승인은 한 건이었습니다.

### 결제사에 닿지 않은 주문

요청이 결제사에 닿지 않았다면 조회해도 결제가 없습니다. 처음 코드는 이 주문을 `UNKNOWN`에 계속 두었고, 진행 중인 주문이 사라지지 않아 다음 충전도 계속 막혔습니다. 지금은 `404 NOT_FOUND_PAYMENT`가 마지막 상태 변경 후 10분이 지나도 나오면 실패로 닫습니다. 이후 처리는 카드 거절과 같습니다.

```text
토스에 닿지 않은 자동 충전: 11분 뒤 autoTopupEnabled=false
```

사용자가 자동 충전을 다시 켜자 정상으로 결제됐습니다.

> 실제 토스가 미승인 주문에 같은 404를 돌려주는지는 확인하지 못했습니다. 10분이 지나 실패로 닫은 뒤에야 승인되는 예외가 있다면, 그 금액은 상한 계산에서 빠져 있습니다. 사용자가 다시 켜서 새로 충전하면 이중 결제가 되고 상한도 넘을 수 있습니다. 운영에서는 닫은 주문도 일정 기간 더 조회하는 편이 안전합니다.
{: .prompt-warning }

## 6. 환불 직후 다시 결제되던 결함

자동 충전 조건은 "잔액이 기준보다 적은가"입니다. 그런데 잔액은 AI를 써서만 줄지 않습니다. 사용자가 자동 충전분을 환불받아도 줄어듭니다.

환불할 때 설정을 건드리지 않던 처음 코드에서는 다음 순서가 가능했습니다.

1. 자동 충전으로 10,000원을 결제해 1,000크레딧을 받습니다.
2. 사용자가 전액 환불해 잔액이 0이 됩니다.
3. 배치가 0은 기준 200보다 적다고 판단해 10,000원을 다시 결제합니다.

수정 전 동작을 되살려 실행하자 환불 직후의 자동 충전이 `DONE`으로 끝났습니다. 돈을 돌려 달라고 한 사용자의 카드를 바로 다시 결제한 것입니다. 앞에서 만든 장치는 모두 정상이었습니다. 진행 중인 충전도 없었고 상한도 넘지 않았습니다.

환불은 계속 충전해 달라는 요청으로 보기 어렵습니다. 그래서 사용자가 충전 환불을 요청하면 자동 충전을 끕니다.

```kotlin
// usage/TopupOrderHandler.kt
/** 환불로 잔액이 줄었다고 곧바로 다시 결제하지 않도록 자동 충전을 끈다. */
override fun onRefundRequested(order: PaymentOrder) = accounts.disableAutoTopup(order.userId)
```

```text
자동 충전분 환불 직후 재실행: result=null autoTopupEnabled=false
```

끄는 시점은 환불이 끝난 뒤가 아니라 **환불할 크레딧을 묶는 트랜잭션 안**입니다. 크레딧을 묶는 순간 사용 가능한 잔액이 줄기 때문입니다. 환불 완료를 기다리면 결제사 응답을 기다리는 동안 배치가 먼저 결제할 수 있습니다. 결제사가 환불을 거절하면 크레딧은 돌아오지만 자동 충전은 꺼진 채로 남습니다. 사용자가 다시 켜야 하는 불편이 원하지 않는 결제보다 낫다고 보았습니다. 환불 자체의 처리 순서는 [크레딧 부분 환불의 멱등 처리](/posts/credit-partial-refund-subscription-refund-idempotency/)에서 다룹니다.

운영자가 충전 크레딧을 회수할 때도 같은 일이 생깁니다. 회수 코드에도 같은 처리를 넣었고, 1,000 중 900을 회수한 뒤 자동 충전이 실행되지 않는 것을 확인했습니다.

잔액이 줄어드는 다른 경로도 살펴봐야 합니다. 다음 둘은 코드를 읽고 찾은 것으로, 테스트하지 않았습니다.

- **만료:** 충전 크레딧이 만료돼 기준보다 적어져도 자동 충전이 실행됩니다. 한 달 내내 쓰지 않은 사용자에게도 다시 결제할지 정해야 합니다.
- **큰 예약:** 진행 중인 요청이 묶은 크레딧은 사용 가능한 잔액에서 빠집니다. 많이 예약하고 적게 쓰는 요청 때문에 충전했다가, 남은 예약이 돌아오면 잔액이 목표보다 많아질 수 있습니다.

## 7. 적용하기 전에 확인할 것

잔액이 부족할 때 사용자가 화면에서 직접 결제할 수 있다면 자동 충전 없이 시작하는 편이 단순합니다. 자동 충전은 서버에서 오래 도는 작업처럼 중간에 멈추면 곤란한 경우에 더하면 됩니다.

예제에는 다음 한계가 있습니다. 첫 번째는 테스트로 확인했고, 나머지는 코드에서 확인한 내용이며 따로 재현하지 않았습니다.

- **보내지 못한 주문:** `READY`를 저장한 직후 서버가 죽으면 다음 충전이 막힙니다. 매시 정각의 구독 배치가 10분 넘게 남은 이 주문을 실패로 닫고, 카드 거절 때처럼 자동 충전을 끄고 알립니다. 추가 결제는 없지만 길게는 한 시간 남짓 충전이 멈추고, 사용자가 다시 켜야 합니다.
- **설정 변경 시점:** 주문을 만든 뒤 상한을 낮추거나 자동 충전을 꺼도 그 결제는 멈추지 않습니다. 화면에 진행 중인 충전을 보여 주어야 합니다.
- **구독 확인 시점:** 구독 상태와 빌링키는 계정 잠금을 얻기 전에 읽습니다. 바로 그 순간 구독이 끝나거나 카드가 바뀌면 이전 정보로 결제할 수 있습니다. 해지를 예약한 구독은 종료 처리가 실행될 때까지 `ACTIVE`입니다. 매시 정각 배치가 처리하기 전이면 기간이 끝난 직후에도 자동 충전될 수 있습니다.

이 구조가 지키는 것은 **자동 결제의 월 합계**입니다. 구독료와 직접 산 크레딧은 포함하지 않으므로, 한 달 카드 결제 총액을 막는 상한으로 안내하면 안 됩니다.

- [ ] 사용 상한과 자동 결제 상한을 화면에서 구분하는가
- [ ] 추가 사용과 자동 충전이 기본으로 꺼져 있고, 상한을 정하지 않으면 쓰거나 결제하지 못하는가
- [ ] 배치 락 없이 동시에 실행해도 한 번만 결제하는지 테스트했는가
- [ ] 결과를 모르는 결제를 상한에 포함하고, 확인할 때까지 새 결제를 막는가
- [ ] 환불, 회수, 만료처럼 사용하지 않아도 잔액이 줄어드는 경로마다 다시 결제할지 정했는가
