---
title: "토스페이먼츠 빌링키 정기 구독과 즉시 리셋·일할 계산·웹훅 검증 구현"
description: "토스페이먼츠 빌링키 자동결제를 ShedLock과 결정적 orderId·Idempotency-Key로 중복 없이 청구하는 방법과 즉시 리셋·일할 계산 비교, HMAC 웹훅 검증 구현을 정리합니다."
date: 2023-11-27 12:00:00 +0900
tags: [spring-boot, kotlin, architecture, security, concurrency]
alt_url: /en/posts/ai-subscription-billing-key-webhook-reconciliation/
mermaid: true
---

> 토스페이먼츠 자동결제는 PG 자체 스케줄러가 없어 서버가 정기 청구와 웹훅 동기화를 직접 맡아야 합니다. ShedLock과 회차별 결정적 `orderId`·`Idempotency-Key`로 중복 청구를 막는 구조, 업그레이드 시 즉시 리셋과 일할 계산 비교, HMAC 서명·5분 리플레이 윈도우·교차 조회 기반 웹훅 검증 구현과 실행 결과를 정리합니다.

> 본문의 코드와 수치는 OpenJDK 21, Kotlin 1.9.25, Spring Boot 3.2.12, ShedLock 5.16.0, H2(`MODE=PostgreSQL`), OkHttp `MockWebServer` 4.12.0 통합 테스트 기준입니다.
{: .prompt-info }

## 1. 토스페이먼츠 빌링키 정기 구독과 웹훅 동기화가 까다로운 이유

단건 결제는 사용자가 결제창에서 인증한 직후 승인 API를 한 번 호출하면 끝납니다. 반면 월간 AI 구독은 사용자가 없는 시간대에 서버가 직접 카드를 청구하고, 상태 변경 시 PG가 보내는 비동기 웹훅까지 받아 정합성을 맞춰야 합니다.

토스페이먼츠 자동결제(빌링)는 두 단계로 나뉩니다. 클라이언트 카드 인증으로 받은 일회성 `authKey`를 서버가 `POST /v1/billing/authorizations/issue`로 교환해 `billingKey`를 발급받고, 매 주기마다 `POST /v1/billing/{billingKey}`에 `customerKey`, `orderId`, `amount`, `orderName`을 보내 청구합니다. 핵심 제약은 **PG가 정기 결제 스케줄러를 제공하지 않는다**는 점입니다.

인스턴스가 2대 이상일 때 단순 `@Scheduled`로 만기 구독을 조회하면 여러 노드가 같은 구독을 중복 청구합니다. 분산 락을 걸더라도 락 만료나 Read Timeout이 겹치면 이미 승인된 건을 다시 청구할 위험이 남습니다.

`PAYMENT_STATUS_CHANGED` 웹훅도 **최소 1회 전달(at-least-once)** 정책으로 `2xx`를 받지 못하면 최대 7회(1분 → 4분 → 16분 → 64분 → 256분 → 1024분 → 4096분) 재전송합니다. 이 과정에서 세 가지 문제가 생깁니다.

- **위변조와 리플레이**: 임의의 `DONE` 요청이나 과거 캡처 요청이 재전송될 수 있습니다.
- **중복 전달**: `tosspayments-webhook-transmission-id`는 재전송마다 새로 발급되므로 멱등 키로 쓰면 중복 차단이 뚫립니다.
- **순서 역전**: 이미 `DONE`인 주문에 지연된 `IN_PROGRESS` 이벤트가 덮어쓰여 상태를 되돌릴 수 있습니다.

따라서 정기 청구 배치, 타임아웃 재시도, 웹훅 수신 경로가 모두 단일 상태 머신(`PaymentOrderService.applyPgState`)으로 수렴해야 크레딧 지급과 주기 갱신이 정확히 한 번만 실행됩니다.

```mermaid
flowchart TD
    A["만기 구독 스케줄러 (ShedLock)"] -->|"회차별 orderId + Idempotency-Key"| B["POST /v1/billing/{billingKey}"]
    C["웹훅 수신 (/webhooks/toss)"] -->|"HMAC·5분 윈도우 + GET 조회"| D["PaymentOrderService.applyPgState"]
    B -->|"승인 응답 또는 UNKNOWN 재시도"| D
    D -->|"단일 트랜잭션 DONE 전이"| E["구독 주기 갱신 + 크레딧 리셋"]
```

---

## 2. ShedLock과 결정적 orderId·Idempotency-Key 이중 방어 구현

분산 락은 **중복 작업 실행을 줄이는 최적화 계층**이지, 락 만료나 GC 정지 상황에서까지 이중 청구를 단독 차단하는 장치가 아닙니다. 1차로 ShedLock이 단일 인스턴스만 배치를 돌리게 제한하고, 2차로 **회차별 결정적 `orderId`와 `Idempotency-Key`**가 락 없이도 중복 청구를 원천 차단하도록 설계해야 합니다. DB 리스 기반 락 자체의 동작은 [ShedLock 기반 경량 분산 Job Runner 설계 글](/posts/lightweight-distributed-job-runner-shedlock/)에 정리해 두었습니다.

### DB 시각 기준 ShedLock과 회차별 멱등 키

노드 간 시계 오차로 락 만료 판정이 어긋나지 않도록 `JdbcTemplateLockProvider`에 `usingDbTime()`을 켜고, `lockAtMostFor`(10분) > `lockAtLeastFor`(5초) 관계를 유지합니다.

```kotlin
// src/main/kotlin/com/namju/billing/config/BillingConfig.kt
fun jdbcLockProvider(jdbcTemplate: JdbcTemplate): LockProvider = JdbcTemplateLockProvider(
    JdbcTemplateLockProvider.Configuration.builder()
        .withJdbcTemplate(jdbcTemplate)
        .usingDbTime()
        .build(),
)
```

구독 테이블(`subscriptions`)은 마지막 결제 회차(`cycleNo`)와 주기(`currentPeriodStart`, `currentPeriodEnd`)를 보관합니다. 다음 회차 청구 시 랜덤 UUID 대신 `sub-{구독ID}-c{회차}` 형식의 결정적 `orderId`와 `billing-{orderId}` `Idempotency-Key`(토스페이먼츠 15일 유효, 최대 300자)를 생성하고 `payment_orders`에 `UNIQUE` 제약을 겁니다.

```kotlin
// src/main/kotlin/com/namju/billing/subscription/SubscriptionBillingService.kt
fun runDueBillingWithLock(now: Instant, executor: LockingTaskExecutor): Boolean =
    executor.executeWithLock(
        LockingTaskExecutor.TaskWithResult { runDueBilling(now) },
        LockConfiguration(Instant.now(), LOCK_NAME, LOCK_AT_MOST, LOCK_AT_LEAST),
    ).wasExecuted()

private fun charge(subscription: Subscription, cycleStart: Instant): ConfirmResult {
    val orderId = cycleOrderId(subscription.id!!, subscription.cycleNo + 1)
    ensureOrder(subscription, orderId, cycleStart)
    // UNKNOWN도 재선점 가능: 동일 Idempotency-Key 재전송은 중복 청구되지 않는다.
    val claimed = orders.claim(orderId, PaymentStatus.READY) ||
        orders.claim(orderId, PaymentStatus.UNKNOWN)
    if (!claimed) return ConfirmResult(orderId, orders.get(orderId).status, acquired = false)
    return confirmService.callPgAndApply(orderId) { idempotencyKey ->
        toss.chargeBilling(
            subscription.billingKey, subscription.customerKey, orderId,
            "AI ${subscription.plan} subscription", subscription.plan.priceKrw, idempotencyKey,
        )
    }
}

@EventListener
fun onPaymentCompleted(event: PaymentCompletedEvent) {
    val order = event.order
    if (order.orderType != PaymentOrderType.SUBSCRIPTION) return
    val subscription = lock(order)
    if (subscription.cycleNo >= order.cycleNo!!) return
    subscription.cycleNo = order.cycleNo
    subscription.currentPeriodStart = order.cycleStart!!
    subscription.currentPeriodEnd = subscription.currentPeriodStart.plus(BILLING_PERIOD)
    subscription.status = SubscriptionStatus.ACTIVE
    credits.resetSubscription(
        order.userId, subscription.plan.resetPolicy, order.creditAmount,
        subscription.currentPeriodEnd.plus(RENEWAL_GRACE),
        "subscription:${order.orderId}", order.paymentKey, order.amount,
    )
}
```

`onPaymentCompleted`는 `applyPgState()`가 주문을 `DONE`으로 바꾸는 단일 트랜잭션 안에서 동기 실행됩니다. `subscriptions` 행을 `FOR UPDATE`로 잠근 뒤 `subscription.cycleNo >= order.cycleNo`를 검사하므로, API 응답·웹훅·대사 중 어느 경로가 먼저 도착해도 주기 갱신과 크레딧 리셋은 한 번만 커밋됩니다.

### 정기 청구 실험 결과

`C4SubscriptionBillingTest`에서 다중 실행자, 락 제거 경합, PG Read Timeout 재시도를 실행한 결과입니다.

```text
[EXP-C4] ShedLock executors=2 acquired=1 skipped=1
[EXP-C4] orderId=sub-2-c2 idempotencyKey=billing-sub-2-c2 charges=1
[EXP-C4] no lock, workers=4: pgCalls=1 charges=1 duplicates=0
[EXP-C4] billing timeout: UNKNOWN -> DONE pgCalls=2 charges=1
```

2개 실행자가 동시에 진입했을 때 1개만 실행(`acquired=1, skipped=1`)되었고, 락을 끄고 4개 워커가 경합해도 `UNIQUE` 제약과 원자적 `claim()` 덕분에 `pgCalls=1, duplicates=0`을 유지했습니다. 첫 요청에 1,300ms 지연을 주입해 타임아웃이 난 경우에도 `UNKNOWN` 상태에서 동일 `Idempotency-Key`로 재시도해 `pgCalls=2`이지만 실제 청구는 `charges=1`로 `DONE` 수렴을 확인했습니다.

---

## 3. 플랜 업그레이드 시 즉시 리셋, 일할 계산, 다음 주기 예약 비교

구독자가 월 중간에 `BASIC`(10,000원 / 1,000 크레딧)에서 `PRO`(30,000원 / 4,000 크레딧)로 올릴 때 선택할 수 있는 세 가지 정책을 비교했습니다.

| 비교 항목 | 즉시 리셋 (Immediate Reset) | 일할 계산 (Proration) | 다음 주기 예약 (Next-Cycle) |
| :--- | :--- | :--- | :--- |
| **즉시 청구 금액** | 새 플랜 정가 전액 (`30,000원`) | 잔여 기간 차액 (`10,000원`) | `0원` (다음 결제일 반영) |
| **크레딧 지급** | 새 플랜 전액 (`4,000`) | 잔여 기간 차액 (`1,500`) | 현재 주기 종료까지 유지 |
| **다음 결제일** | 업그레이드 시점 + 30일 | 기존 결제일 유지 | 기존 결제일 유지 |
| **구현·환불 복잡도** | 낮음 (기존 `charge()` 재사용) | 높음 (절사·부분 환불 복잡) | 낮음 (예약 필드만 갱신) |
| **적합한 상황** | 크레딧 조기 소진 후 업그레이드 | 고정 결제일 B2B 계약 | 다운그레이드 기본 정책 |

```kotlin
// src/main/kotlin/com/namju/billing/subscription/PlanChangeCalculator.kt
object PlanChangeCalculator {
    fun immediateCycleReset(newPlan: Plan, now: Instant): PlanChangeQuote =
        PlanChangeQuote(newPlan.priceKrw, newPlan.monthlyCredits, now, now.plus(BILLING_PERIOD))

    fun proration(
        current: Plan, newPlan: Plan, periodStart: Instant, periodEnd: Instant, now: Instant,
    ): PlanChangeQuote {
        require(newPlan.priceKrw >= current.priceKrw) { "Proration quotes are for upgrades only" }
        require(now >= periodStart && now < periodEnd) { "now must be inside the billing period" }
        val total = Duration.between(periodStart, periodEnd).seconds
        val unused = Duration.between(now, periodEnd).seconds
        return PlanChangeQuote(
            chargeKrw = (newPlan.priceKrw - current.priceKrw) * unused / total,
            creditsToGrant = (newPlan.monthlyCredits - current.monthlyCredits) * unused / total,
            periodStart = periodStart,
            periodEnd = periodEnd,
        )
    }
}
```

30일 주기(`2026-01-01` ~ `2026-01-31`)의 15일 차에 `BASIC -> PRO` 업그레이드를 계산한 결과는 다음과 같습니다.

```text
[EXP-C4] BASIC(10000) -> PRO(30000) on day 15/30: immediateReset charge=30000 credits=4000 renewsAt=2026-02-15T00:00:00Z
[EXP-C4] BASIC(10000) -> PRO(30000) on day 15/30: proration charge=10000 credits=1500 renewsAt=2026-01-31T00:00:00Z
```

즉시 리셋은 30,000원을 청구해 4,000 크레딧을 즉시 지급하고 갱신일을 `2026-02-15T00:00:00Z`로 옮기며, `SubscriptionBillingService.resetCycleNow()`처럼 일반 `charge()` 경로를 그대로 재사용합니다. 일할 계산은 차액의 절반인 10,000원과 1,500 크레딧만 반영하고 기존 갱신일(`2026-01-31T00:00:00Z`)을 유지합니다. 고정 결제일 계약이 없는 크레딧형 AI 서비스라면 업그레이드는 즉시 리셋, 다운그레이드는 다음 주기 예약을 기본으로 두는 편이 회계와 환불 처리를 단순하게 유지합니다.

---

## 4. HMAC 서명·리플레이 윈도우·교차 조회로 웹훅 검증하기

웹훅 엔드포인트는 외부 인터넷에 열려 있으므로 인증, 신선도, 멱등성, PG 원본 상태를 모두 검증해야 합니다.

### 원문 바이트 HMAC 서명과 5분 리플레이 윈도우

`tosspayments-webhook-signature`는 `{RAW_PAYLOAD}:{tosspayments-webhook-transmission-time}`의 HMAC SHA-256 결과를 Base64 인코딩해 `v1:` 접두사로 전달하며, 키 교체 시 쉼표로 여러 서명이 올 수 있습니다. DTO로 파싱한 뒤 재직렬화하면 공백·키 순서가 바뀌어 서명이 깨지므로 반드시 `@RequestBody rawBody: ByteArray`로 원본 바이트를 받고 `MessageDigest.isEqual`로 상수 시간 비교를 수행합니다.

```kotlin
// src/main/kotlin/com/namju/billing/webhook/TossWebhookController.kt
@RestController
class TossWebhookController(private val webhooks: TossWebhookService) {
    @PostMapping("/webhooks/toss")
    fun receive(
        @RequestBody rawBody: ByteArray,
        @RequestHeader("tosspayments-webhook-signature") signature: String,
        @RequestHeader("tosspayments-webhook-transmission-time") transmissionTime: String,
        @RequestHeader("tosspayments-webhook-transmission-id", required = false) transmissionId: String?,
    ): Map<String, WebhookOutcome> =
        mapOf("outcome" to webhooks.handle(String(rawBody, Charsets.UTF_8), signature, transmissionTime, transmissionId))
}
```

서명 통과 후 `tosspayments-webhook-transmission-time`과 현재 시각의 차이가 5분(`REPLAY_WINDOW`)을 넘으면 리플레이 공격으로 간주해 HTTP 401을 반환합니다.

### `(paymentKey, lastTransactionKey)` 멱등성과 PG 교차 조회

재전송마다 바뀌는 `transmission-id` 대신 `(payment_key, last_transaction_key)` 복합 키를 `webhook_events`의 `PRIMARY KEY`로 둡니다(`lastTransactionKey`가 없으면 `"NONE:${event.status}"`). 또한 웹훅 본문은 힌트로만 취급하고, DB 트랜잭션 밖에서 `GET /v1/payments/{paymentKey}`를 조회한 뒤 단일 트랜잭션에서 이벤트 기록과 `orders.applyPgState(payment)`를 함께 커밋합니다. 로컬 트랜잭션으로 이벤트 기록과 상태 변경의 원자성을 묶는 원리는 [Transactional Outbox 패턴 글](/posts/transactional-outbox-pattern/)과 같습니다.

```kotlin
// src/main/kotlin/com/namju/billing/webhook/TossWebhookService.kt
fun handle(rawBody: String, signature: String, transmissionTime: String, transmissionId: String?): WebhookOutcome {
    verify(rawBody, signature, transmissionTime)
    val event = objectMapper.readValue<TossWebhookBody>(rawBody).data
    val transactionKey = event.lastTransactionKey ?: "NONE:${event.status}"
    if (alreadyProcessed(event.paymentKey, transactionKey)) return WebhookOutcome.DUPLICATE

    val payment = toss.getByPaymentKey(event.paymentKey)
    if (payment.localStatus == null && TossPayment.toLocalStatus(event.status) != null) {
        throw WebhookNotYetConsistentException("PG still reports ${payment.status} for event ${event.status}")
    }
    return try {
        tx.inTx {
            record(event, transactionKey, transmissionId)
            if (orders.applyPgState(payment)) WebhookOutcome.APPLIED else WebhookOutcome.IGNORED_STALE
        }
    } catch (e: DuplicateKeyException) {
        if (!alreadyProcessed(event.paymentKey, transactionKey)) throw e
        WebhookOutcome.DUPLICATE
    }
}
```

PG 조회가 웹훅보다 늦어 아직 중간 상태라면 HTTP 503(`WebhookNotYetConsistentException`)을 던져 PG가 재전송하도록 유도하고, 적용 도중 DB 오류가 나면 `record()`도 함께 롤백되어 재전송 시 다시 처리됩니다.

### 웹훅 검증 실험 결과

`C5WebhookTest` 실행 결과입니다.

```text
[EXP-C5] forgedSignature -> HTTP 401, sentSixMinutesAgo -> HTTP 401, order=READY
[EXP-C5] same event, 3 transmission ids -> [{"outcome":"APPLIED"}, {"outcome":"DUPLICATE"}, {"outcome":"DUPLICATE"}] credits=1000
[EXP-C5] late IN_PROGRESS after DONE -> {"outcome":"IGNORED_STALE"}, with stale PG lookup -> {"outcome":"IGNORED_STALE"}, order=DONE
[EXP-C5] 6 concurrent deliveries -> applied=1 credits=1000
```

위조 서명과 6분 경과 요청은 모두 HTTP 401로 차단되었고, 서로 다른 `transmission-id` 3회 전송은 `APPLIED` 1회·`DUPLICATE` 2회로 크레딧 1,000만 지급되었습니다. `DONE` 이후 도착한 구 상태 `IN_PROGRESS`는 지연된 PG 조회 응답에서도 `IGNORED_STALE`로 무시되었으며, 6개 스레드 동시 전달에서도 `applied=1`(5건 `DUPLICATE`)만 반영되었습니다.

---

## 5. 언제 이 구조를 쓰지 말아야 하는가

애플리케이션 DB 안에서 구독 상태와 크레딧 원장을 강하게 결합해야 할 때 이 구조가 잘 맞습니다. 반면 아래 상황에서는 도입을 재고해야 합니다.

첫째, **국내 PG 특화 요건이나 자체 크레딧 원장이 없는 글로벌 SaaS**라면 Stripe Billing·Paddle 같은 매니지드 구독 플랫폼이 낫습니다. 재시도(Dunning), 세금, 인보이스, 일할 계산을 직접 유지보수하는 비용이 큽니다.

둘째, **만기 구독 수가 많아 실행 시간이 `lockAtMostFor`를 자주 넘는 규모**에서는 단일 `@Scheduled` + ShedLock 루프가 병목이 됩니다. 이때는 만기 ID를 SQS·Kafka나 Spring Batch 파티션으로 분산하고, 워커가 회차별 `orderId`·`Idempotency-Key`로 멱등 청구하는 구조로 옮겨야 합니다.

셋째, **주기 초반에 크레딧을 100% 소진하는 B2C AI 서비스에 시간 기준 일할 계산을 그대로 적용하면 과소 청구**가 발생합니다. 1일 차에 `BASIC` 크레딧을 다 쓰고 15일 차에 업그레이드하는 패턴이 많다면 즉시 리셋이나 잔여 크레딧 비율 기반 정산이 안전합니다.

---

## 6. 운영 함정과 테스트 환경의 한계

로컬 테스트 통과 후 운영 배포 전 반드시 점검해야 할 함정입니다.

> **토스페이먼츠 웹훅 서명 헤더 적용 범위 주의**: 실제 토스페이먼츠 운영 환경에서는 HMAC 서명 헤더(`tosspayments-webhook-signature`) 제공 범위가 이벤트 유형(`payout.changed`, `seller.changed` 등)에 따라 다를 수 있습니다. 일반 결제 상태 웹훅(`PAYMENT_STATUS_CHANGED`)에서는 서명 헤더만 단독 신뢰하지 말고 반드시 `GET /v1/payments/{paymentKey}` 교차 조회와 결제 객체의 `secret` 필드 대조를 병행해야 합니다.
{: .prompt-warning }

- **결제 실패(`PAST_DUE`)와 Dunning 분리**: 예제의 `onPaymentFailed`는 실패 즉시 `PAST_DUE`로 제외하지만, 실무에서는 한도 초과·잔액 부족을 고려해 1일·3일·7일 재청구(Dunning) 후 해지·강등하는 정책이 필요합니다.
- **크레딧 만료 유예(`RENEWAL_GRACE`)**: 구독 크레딧 만료를 `currentPeriodEnd.plus(Duration.ofDays(1))`로 1일 여유 두어야 갱신 배치가 약간 늦게 돌아도 이전 주기 잔여량을 정확히 이월·소멸 계산할 수 있습니다.
- **테스트 환경 한계**: 본 실험은 H2(`MODE=PostgreSQL`)와 `MockWebServer` 기준입니다. 운영 PostgreSQL 16의 MVCC 스냅샷, `SELECT ... FOR UPDATE` 잠금 대기·`lock_timeout`, 실제 토스페이먼츠 테스트 키(`test_sk`) 환경의 웹훅 응답 지연은 배포 전 별도 검증이 필요합니다.

---

## 7. 정리 및 실무 적용 체크리스트

빌링키 정기 구독과 웹훅 동기화의 핵심은 **락이나 웹훅 본문을 단독 신뢰하지 않고 회차별 멱등 키와 단일 상태 머신으로 수렴시키는 것**입니다. 배포 전 아래 다섯 항목을 점검해보시길 권장합니다.

- [ ] ShedLock `JdbcTemplateLockProvider`에 `usingDbTime()`과 `lockAtMostFor > lockAtLeastFor`를 설정했는가
- [ ] 정기 청구 `orderId`(`sub-{id}-c{cycleNo}`)와 `Idempotency-Key`를 회차별로 고정하고 DB `UNIQUE` 제약을 걸었는가
- [ ] 플랜 업그레이드 정책(즉시 리셋 vs 일할 계산)이 크레딧 소진 패턴과 환불 기준에 맞는가
- [ ] 웹훅 컨트롤러가 `ByteArray` 원문 바이트로 서명을 검증하고 `(paymentKey, lastTransactionKey)`로 중복을 차단하는가
- [ ] 웹훅 처리 시 서명 헤더에만 의존하지 않고 트랜잭션 밖에서 `GET /v1/payments/{paymentKey}` 교차 조회(및 `secret` 대조) 후 단일 트랜잭션으로 상태를 반영하는가

### 참고 자료

{% linkpreview "https://docs.tosspayments.com/guides/v2/billing/integration" %}

{% linkpreview "https://docs.tosspayments.com/guides/v2/webhook" %}

{% linkpreview "https://github.com/lukas-krecan/ShedLock" %}
