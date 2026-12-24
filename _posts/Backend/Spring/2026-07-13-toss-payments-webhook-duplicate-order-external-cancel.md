---
title: "토스페이먼츠 웹훅의 중복, 순서 역전, 외부 취소 처리"
description: "토스페이먼츠 웹훅의 서명을 원문으로 검증하고, 결제를 다시 조회해 한 번만 반영합니다. 순서가 뒤바뀐 이벤트와 결제사 화면에서 취소된 결제를 처리하는 방법도 정리합니다."
date: 2026-07-13 12:00:00 +0900
tags: [spring-boot, kotlin, rest-api, transaction, concurrency]
alt_url: /en/posts/toss-payments-webhook-duplicate-order-external-cancel/
mermaid: true
---

> 결제 웹훅은 여러 번 오거나 늦게 올 수 있고, 우리 서버가 요청하지 않은 취소를 알려주기도 합니다. 본문은 "이 결제를 다시 확인하라"는 신호로만 쓰고, 결제사에서 조회한 상태를 거래마다 한 번만 반영하면 결제 상태를 맞출 수 있습니다.

> Java 21, Kotlin 2.3.21, Spring Boot 4.1.4에서 H2와 PostgreSQL 17로 테스트했습니다. 웹훅은 테스트 코드가 직접 서명해 보냈고, 조회 응답은 MockWebServer로 만든 가짜 서버가 보냈습니다. 실제 토스페이먼츠가 보낸 웹훅으로는 확인하지 않았습니다. 코드는 핵심만 발췌했고 import와 일부 주석은 생략했습니다.
{: .prompt-info }

## 1. 웹훅 본문을 그대로 저장하면 생기는 문제

AI 크레딧 1,000개를 10,000원에 파는 기능을 예로 들겠습니다. 서버가 결제 승인을 요청했는데 응답을 받지 못했습니다. 주문은 결과를 모른다는 뜻의 `UNKNOWN`으로 남아 있습니다. 이 상태를 만드는 이유는 [결제 승인 호출과 트랜잭션 분리](/posts/ai-payment-toss-confirm-pipeline-connection-isolation/)에서 다뤘습니다.

잠시 뒤 `PAYMENT_STATUS_CHANGED` 웹훅이 도착합니다. 본문의 `data`에는 결제 정보가 들어 있고 `status`는 `DONE`입니다. 이 값을 주문에 저장하고 크레딧을 지급하면 끝날 것 같지만, 네 가지 상황에서 틀어집니다.

| 상황 | 본문을 그대로 반영했을 때 |
| :--- | :--- |
| 누군가 가짜 `DONE`을 보냄 | 결제하지 않은 주문에 크레딧을 지급함 |
| 같은 웹훅이 여러 번 옴 | 크레딧을 여러 번 지급함 |
| 예전 상태를 담은 웹훅이 늦게 옴 | 완료된 주문이 이전 상태로 돌아감 |
| 결제사 관리 화면에서 결제가 취소됨 | 돈은 돌려줬는데 크레딧은 남아 있음 |

중복은 예외적인 상황이 아닙니다. 토스페이먼츠는 10초 안에 200 응답을 받지 못하면 웹훅을 최대 7번 다시 보냅니다. 우리 서버가 처리를 마쳤더라도 응답이 늦었다면 같은 내용이 또 옵니다.

{% linkpreview "https://docs.tosspayments.com/guides/v2/webhook" %}

그래서 웹훅을 다음 순서로 처리합니다.

```mermaid
flowchart TD
    A["원문으로 서명 검증"] --> B["처리한 거래인지 확인"]
    B --> C["결제사에 결제 조회"]
    C --> D["이벤트 행 선점"]
    D --> E["상태 비교 후 반영"]
    E --> F["커밋하고 200 응답"]
```

결제사 조회는 DB 트랜잭션 밖에서 합니다. 이벤트 행 선점부터 상태 변경과 크레딧 지급까지는 한 트랜잭션입니다. 중간에 실패하면 이벤트 행도 함께 롤백되므로, 다시 온 웹훅을 처음부터 처리할 수 있습니다.

## 2. JSON으로 바꾸기 전의 원문으로 서명 검증

토스페이먼츠는 지원하는 모든 웹훅 이벤트에 서명 헤더를 붙입니다. 검증 방법은 다음과 같습니다.

1. `{본문}:{tosspayments-webhook-transmission-time}` 문자열을 보안 키로 HMAC SHA-256 해싱합니다.
2. `tosspayments-webhook-signature` 헤더에서 `v1:` 뒤의 값을 Base64로 디코딩합니다.
3. 둘을 비교합니다. 서명이 쉼표로 여러 개 올 수 있으며, 하나만 맞으면 됩니다.

{% linkpreview "https://docs.tosspayments.com/reference/using-api/webhook-events" %}

여기서 본문은 전송된 문자열 그대로여야 합니다. DTO로 받은 뒤 다시 JSON으로 만들면 공백, 필드 순서, 숫자 표기가 달라질 수 있습니다. 한 글자만 달라도 해시가 바뀌므로 컨트롤러는 `String`으로 받습니다.

```kotlin
// webhook/TossWebhookService.kt, TossWebhookController
@PostMapping("/webhooks/toss")
fun receive(
    @RequestBody rawBody: String,
    @RequestHeader("tosspayments-webhook-signature", required = false) signature: String?,
    @RequestHeader("tosspayments-webhook-transmission-time", required = false) transmissionTime: String?,
    @RequestHeader("tosspayments-webhook-transmission-id", required = false) transmissionId: String?,
): Map<String, String> =
    mapOf("outcome" to service.handle(rawBody, signature, transmissionTime, transmissionId).name)
```

```kotlin
// webhook/TossWebhookService.kt, TossWebhookVerifier
fun verify(rawBody: String, signatureHeader: String?, transmissionTime: String?) {
    if (props.webhookSecret.isBlank()) throw WebhookAuthenticationException("웹훅 시크릿 미설정")
    if (signatureHeader == null || transmissionTime == null) throw WebhookAuthenticationException("서명 헤더 누락")
    val sentAt = runCatching { OffsetDateTime.parse(transmissionTime).toInstant() }
        .getOrElse { throw WebhookAuthenticationException("전송 시각 형식 오류") }
    if (Duration.between(sentAt, clock.instant()).abs() > REPLAY_WINDOW) {
        throw WebhookAuthenticationException("재전송 허용 시간 초과")
    }
    val expected = sign(rawBody, transmissionTime, props.webhookSecret)
    val valid = signatureHeader.removePrefix("v1:").split(",").any { candidate ->
        runCatching { Base64.getDecoder().decode(candidate.trim().removePrefix("v1:")) }
            .map { MessageDigest.isEqual(it, expected) }.getOrDefault(false)
    }
    if (!valid) throw WebhookAuthenticationException("서명 불일치")
}

companion object {
    val REPLAY_WINDOW: Duration = Duration.ofMinutes(5)

    fun sign(rawBody: String, transmissionTime: String, secret: String): ByteArray =
        Mac.getInstance("HmacSHA256")
            .apply { init(SecretKeySpec(secret.toByteArray(), "HmacSHA256")) }
            .doFinal("$rawBody:$transmissionTime".toByteArray())
}
```

`WebhookAuthenticationException`은 401 응답으로 바뀝니다. `REPLAY_WINDOW`는 가로챈 웹훅을 나중에 다시 보내는 공격을 막습니다. 전송 시각과 수신 시각이 5분 넘게 차이 나면 처리하지 말라는 문서의 권장값을 따랐습니다. 웹훅 주소는 로그인 없이 열어 두므로 이 검증이 유일한 인증입니다.

```text
위조 서명=401 6분 경과=401 local=UNKNOWN
```

다른 키로 서명한 요청과 6분 전에 서명한 요청은 모두 401로 거절됐고, 주문은 `UNKNOWN` 그대로였습니다.

> **보안 키를 바이트로 바꾸는 방법은 확인하지 못했습니다.** 보안 키는 64자 16진수 문자열입니다. 위 코드는 문자열을 그대로 바이트로 바꿉니다. 웹훅 문서에는 16진수로 디코딩해야 하는지 나와 있지 않습니다. 지급대행 문서의 암호화 예제는 보안 키를 16진수로 디코딩하지만, 웹훅 서명에도 같은 방법을 쓰는지는 알 수 없습니다. 테스트는 서명과 검증에 같은 `sign()`을 쓰므로 이 차이를 찾아내지 못합니다. 개발자센터에 웹훅 주소를 등록하고 테스트 결제를 해서, 실제로 받은 웹훅과 맞는 방식을 확인한 뒤 적용하세요.
{: .prompt-warning }

{% linkpreview "https://docs.tosspayments.com/guides/v2/payouts" %}

## 3. eventId가 없는 이벤트의 중복 판별 키

헤더의 `tosspayments-webhook-transmission-id`는 중복 판별에 맞아 보이지만, 웹훅을 보낼 때마다 새로 발급됩니다. 토스페이먼츠도 중복 처리에 쓰지 말라고 안내합니다. 본문에 `eventId`가 있으면 그 값을 쓰면 되는데, `PAYMENT_STATUS_CHANGED`에는 `eventId`가 없습니다.

그래서 `paymentKey`와 `lastTransactionKey`를 묶어 씁니다. `lastTransactionKey`는 마지막 거래의 키입니다. [결제 객체 설명](https://docs.tosspayments.com/reference)에 따르면 승인과 취소를 구분하는 데 쓰며, 부분 취소를 두 번 했다면 마지막 부분 취소의 값이 들어갑니다. 같은 거래의 재전송은 하나로 묶고, 이어지는 부분 취소는 서로 다른 거래로 볼 수 있습니다.

```sql
-- db/migration/V1__phase1.sql
CREATE TABLE IF NOT EXISTS webhook_events (
    payment_key          VARCHAR(200) NOT NULL,
    last_transaction_key VARCHAR(100) NOT NULL,
    transmission_id      VARCHAR(100),
    outcome              VARCHAR(30)  NOT NULL,
    received_at          TIMESTAMP(6) WITH TIME ZONE NOT NULL,
    PRIMARY KEY (payment_key, last_transaction_key)
);
```

`transmission_id`는 토스페이먼츠의 전송 기록과 대조할 때 쓰려고 저장만 합니다.

```kotlin
// webhook/TossWebhookService.kt
fun handle(rawBody: String, signature: String?, transmissionTime: String?, transmissionId: String?): WebhookOutcome {
    verifier.verify(rawBody, signature, transmissionTime)
    val data = objectMapper.readTree(rawBody).path("data")
    val paymentKey = data.text("paymentKey") ?: return WebhookOutcome.IGNORED_UNKNOWN_ORDER
    val eventStatus = data.text("status")
    val transactionKey = data.text("lastTransactionKey") ?: "status:$eventStatus"
    // transmission-id 는 재전송마다 바뀔 수 있어 멱등 키로 쓰지 않는다.
    if (alreadyProcessed(paymentKey, transactionKey)) return WebhookOutcome.DUPLICATE

    val payment = toss.getByPaymentKey(paymentKey)
    val target = payment.status.orderStatus
    // ... 조회가 이벤트보다 뒤처졌는지 확인 (4절)

    return tx.inTx {
        // 결과 기록보다 먼저 멱등 행을 선점해 동시 전송을 직렬화한다.
        val isNew = jdbc.sql(
            """INSERT INTO webhook_events (payment_key, last_transaction_key, transmission_id, outcome, received_at)
               VALUES (?, ?, ?, 'PROCESSING', ?) ON CONFLICT DO NOTHING""",
        ).params(listOf(paymentKey, transactionKey, transmissionId, clock.now().toDb())).update() == 1
        if (!isNew) return@inTx WebhookOutcome.DUPLICATE
        val outcome = apply(payment, target)
        jdbc.sql("UPDATE webhook_events SET outcome = ? WHERE payment_key = ? AND last_transaction_key = ?")
            .params(outcome.name, paymentKey, transactionKey).update()
        outcome
    }
}
```

`lastTransactionKey`는 `null`일 수 있는 필드라서, 값이 없으면 상태를 대신 씁니다. `tx.inTx`는 `TransactionTemplate`으로 블록을 한 트랜잭션에서 실행하는 확장 함수입니다.

앞쪽의 `alreadyProcessed()`는 불필요한 조회를 줄일 뿐입니다. 동시에 온 요청은 둘 다 이 검사를 통과할 수 있습니다. 실제로 중복을 막는 것은 기본 키입니다. 한 요청이 행을 먼저 넣으면 나머지는 그 트랜잭션이 끝날 때까지 기다립니다. 커밋되면 `ON CONFLICT DO NOTHING`에 따라 0건이 되고, 롤백되면 대신 처리합니다.

처음에는 트랜잭션 전체를 `try`로 감싸고 `DuplicateKeyException`이 나면 중복으로 처리했습니다. 이러면 `apply()` 안에서 난 다른 제약 위반까지 중복으로 오해합니다. 실패로 닫은 첫 결제가 사용자의 재가입 뒤에 승인되는 상황을 만들자, 구독의 `UNIQUE` 제약에 걸려 반영은 롤백됐는데 응답은 `DUPLICATE`였습니다. 자동결제는 완료 웹훅을 보내지 않으므로 이 웹훅은 테스트에서 직접 만든 것이지만, 다른 제약 위반도 똑같이 가려집니다. 200을 돌려주면 결제사도 다시 보내지 않습니다. 지금은 이벤트 행을 추가한 건수로만 중복을 판별하고, 나머지 예외는 그대로 던져 오류로 남깁니다.

```text
다른 transmission-id 3회: outcomes=[APPLIED, DUPLICATE, DUPLICATE] grants=1 local=DONE credits=1000
동시 6건: applied=1 duplicate=5 grants=1 credits=1000
```

`transmission-id`만 바꿔 세 번 보내도, 같은 웹훅 6건을 동시에 보내도 크레딧은 한 번만 지급됐습니다.

## 4. 다시 조회한 상태를 뒤로 돌아가지 않게 반영하기

서명이 맞으면 토스페이먼츠가 보낸 본문이라고 볼 수 있습니다. 하지만 그 본문이 **지금** 상태라는 뜻은 아닙니다. 토스페이먼츠도 서명을 검증한 뒤 조회 API로 금액과 상태를 한 번 더 확인하라고 안내합니다. 결제 웹훅이 일어난 순서대로 온다는 설명은 문서에서 찾지 못했습니다.

예제는 본문에서 `paymentKey`, `lastTransactionKey`, `status`만 읽습니다. 주문번호, 금액, 저장할 상태는 모두 조회 결과를 씁니다. 본문의 `status`는 주문에 저장하지 않습니다. 조회 결과가 이벤트보다 오래됐는지 판단할 때와, 거래 키가 없어 중복 판별 키를 대신할 때만 씁니다.

```kotlin
// webhook/TossWebhookService.kt, handle() 의 생략한 부분
val claimed = TossPaymentStatus.entries.find { it.name == eventStatus }?.orderStatus
if (claimed != null && (target == null || target.priority < claimed.priority)) {
    throw WebhookRetryLaterException("PG 조회가 이벤트보다 뒤처짐: event=$claimed, pg=${payment.status}")
}
if (target == null) return WebhookOutcome.IGNORED_NOT_FINAL
```

`orderStatus`는 토스페이먼츠 상태를 주문 상태로 바꾼 값입니다. `ABORTED`와 `EXPIRED`는 `FAILED`가 되고, `READY`나 `IN_PROGRESS`처럼 아직 끝나지 않은 상태는 `null`입니다. 이벤트와 조회 결과가 모두 끝나지 않은 상태면 반영하지 않고 200으로 응답합니다.

이벤트는 `DONE`인데 조회 결과가 `IN_PROGRESS`라면 아직 반영할 수 없습니다. 이때 200을 보내면 다시 확인할 기회가 사라집니다. `WebhookRetryLaterException`은 503으로 응답해 재전송을 받게 하고, 이벤트도 기록하지 않습니다. 테스트에서는 첫 전송이 503으로 끝났고, 조회 결과를 `DONE`으로 바꾼 뒤 다시 보내자 반영됐습니다.

주문 상태에는 순서를 매겼습니다. 숫자가 작은 쪽으로는 되돌아가지 않습니다.

```kotlin
// payment/PaymentOrder.kt
enum class PaymentOrderStatus(val priority: Int) {
    READY(0), CONFIRMING(1), UNKNOWN(2), FAILED(3), DONE(4), PARTIAL_CANCELED(5), CANCELED(6);
    // ... canTransitionTo() 등 생략
}
```

`FAILED`가 `DONE`보다 앞이므로 실패로 닫은 주문도 나중에 승인이 확인되면 `DONE`으로 바꿀 수 있습니다. 반대로 완료된 주문이 실패로 돌아가지는 않습니다. 실제 변경은 숫자 비교만 믿지 않고, 허용한 이전 상태에서만 성공하는 조건부 `UPDATE`로 합니다. 승인 응답, 주문 조회로 상태를 맞추는 작업(대사), 웹훅이 모두 같은 `complete()`를 부르므로 크레딧 지급도 상태를 바꾼 한 경로에서만 일어납니다.

```text
DONE 이후 구 상태: event=IGNORED_STALE lookup=IGNORED_STALE local=DONE
```

`event`는 본문만 `IN_PROGRESS`인 경우이고, `lookup`은 본문과 조회 결과가 모두 `ABORTED`인 경우입니다. 두 경우 모두 주문은 `DONE`을 유지했습니다.

승인 결과를 확인하기 전에 결제가 전액 취소될 수도 있습니다. 이때는 조회 결과가 `CANCELED`이므로 크레딧을 지급하지 않고 주문을 닫습니다. 이 동작도 테스트로 확인했습니다. 코드의 순서대로라면 그 뒤에 `DONE` 웹훅이 늦게 와도, 다시 조회한 상태는 `CANCELED`라서 지급하지 않습니다.

> 자동결제는 완료될 때 웹훅을 보내지 않습니다. 구독 결제의 응답을 놓쳤다면 웹훅을 기다리지 말고 주문번호로 조회해야 합니다. 자세한 절차는 [빌링키 정기 구독의 갱신과 재시도](/posts/billing-key-subscription-renewal-retry-cancel/)에서 다룹니다.
{: .prompt-info }

## 5. 결제사 화면에서 취소된 결제를 담당자에게 넘기기

고객센터 담당자가 토스페이먼츠 상점관리자에서 직접 결제를 취소하면, 우리 서버는 취소를 요청한 적이 없는데 취소 웹훅을 받습니다. 우리가 요청한 환불도 취소로 조회되므로 둘을 구분해야 합니다.

```text
외부 취소 금액 = 결제 금액 - 토스에 남은 금액 - 우리 시스템의 환불 금액
```

`balanceAmount`는 취소하고 남은 금액입니다. `activeRefundAmount()`는 실패로 끝나지 않은 우리 환불의 합계이며, 처리 중이거나 결과를 모르는 환불도 포함합니다. 우리가 요청한 환불만 있었다면 결과가 0입니다. 1,000원을 환불하고 웹훅을 보낸 테스트에서도 담당자 목록에 아무것도 추가되지 않았습니다.

```kotlin
// webhook/TossWebhookService.kt
private fun apply(payment: TossPayment, target: PaymentOrderStatus): WebhookOutcome {
    val order = orders.findByOrderId(payment.orderId) ?: return WebhookOutcome.IGNORED_UNKNOWN_ORDER
    // 결제사 화면에서 취소되면 크레딧 회수가 필요하지만, 이미 사용했을 수 있어 담당자가 확인하게 한다.
    // 부분 취소가 이어지면 상태는 그대로이므로 순서 검사보다 먼저 확인한다.
    val external = payment.totalAmount - payment.balanceAmount - refunds.activeRefundAmount(order.orderId)
    val needsReview = order.status.priority >= PaymentOrderStatus.DONE.priority && external > 0
    if (needsReview) {
        log.error("외부 취소 감지: 담당자 확인 필요 order={} canceled={}", order.orderId, external)
        reviews.open(order, external)
    }
    if (target.priority <= order.status.priority) {
        return if (needsReview) WebhookOutcome.APPLIED_NEEDS_REVIEW else WebhookOutcome.IGNORED_STALE
    }
    val changed = when (target) {
        PaymentOrderStatus.DONE -> completion.complete(order.orderId, payment)
        PaymentOrderStatus.FAILED -> completion.fail(order.orderId, "PG_${payment.status}")
        else ->
            if (target == PaymentOrderStatus.CANCELED && order.status in PaymentOrderStatus.IN_FLIGHT) completion.cancelUnpaid(order.orderId)
            else completion.transition(order.orderId, target)
    }
    if (needsReview) return WebhookOutcome.APPLIED_NEEDS_REVIEW
    return if (changed) WebhookOutcome.APPLIED else WebhookOutcome.IGNORED_STALE
}
```

크레딧을 자동으로 회수하지 않는 이유는 웹훅만으로 답할 수 없는 질문이 있기 때문입니다.

- **이미 쓴 크레딧인가:** 10,000원이 전액 취소됐는데 1,000개 중 900개를 썼다면 회수할 수 있는 것은 100개뿐입니다. 잔액을 음수로 만들지, 손실로 처리할지는 정책의 문제입니다.
- **왜 취소했는가:** 장애 보상으로 돈만 돌려주고 크레딧은 남겨 두기로 했을 수 있습니다. 취소 금액만으로는 알 수 없습니다.
- **되돌릴 수 있는가:** 잘못 회수하면 고객이 정상으로 결제한 크레딧을 쓰지 못합니다.

그래서 주문 상태는 토스페이먼츠에 맞추되 크레딧은 그대로 두고, `payment_reviews` 테이블에 한 건을 남깁니다. 담당자는 관리자 API로 목록을 보고 필요하면 크레딧을 조정한 뒤, 처리 내용을 적어 닫습니다. 닫을 때도 `OPEN`인 행만 바꾸므로 같은 건을 두 번 처리할 수 없습니다.

```kotlin
// payment/PaymentReviewService.kt
fun open(order: PaymentOrder, canceledAmount: Long) {
    jdbc.sql(
        """INSERT INTO payment_reviews (order_id, user_id, canceled_amount, status, created_at) VALUES (?, ?, ?, 'OPEN', ?)
           ON CONFLICT DO NOTHING""",
    ).params(order.orderId, order.userId, canceledAmount, clock.now().toDb()).update()
}
```

테이블에는 `UNIQUE (order_id, canceled_amount)`가 있어, 서로 다른 웹훅이 같은 취소 금액을 발견해도 한 건만 남습니다. 사람이 확인하는 단계를 설계할 때 고려할 점은 [관리자 검토 및 승인 파이프라인](/posts/human-in-the-loop-admin-approval-system/)에도 정리했습니다. 사용자가 우리 서비스에서 요청한 환불은 사용량을 계산해 자동으로 처리할 수 있으며, [크레딧 환불](/posts/credit-partial-refund-subscription-refund-idempotency/)에서 다룹니다. 다만 외부 취소를 담당자가 확인하는 동안에는 같은 주문의 사용자 환불도 거절합니다.

## 6. 이어지는 부분 취소를 놓치던 결함

처음에는 순서가 뒤바뀐 웹훅을 거르는 검사가 외부 취소 확인보다 앞에 있었습니다.

```kotlin
// 수정 전 apply() 의 앞부분
val order = orders.findByOrderId(payment.orderId) ?: return WebhookOutcome.IGNORED_UNKNOWN_ORDER
if (target.priority <= order.status.priority) return WebhookOutcome.IGNORED_STALE
// ... 이 아래에서 외부 취소를 확인
```

한 번만 취소하면 문제가 드러나지 않습니다. `DONE`에서 `PARTIAL_CANCELED`로 순서가 올라가기 때문입니다. 두 번째 부분 취소에서는 주문도 조회 결과도 `PARTIAL_CANCELED`입니다. 순서가 같으니 오래된 웹훅으로 판단하고 버립니다. 게다가 200으로 응답하고 이벤트도 처리한 것으로 기록하므로, 재전송으로 복구되지도 않습니다.

10,000원 결제에서 1,000원과 2,000원을 차례로 외부 취소해 비교했습니다.

| | 수정 전 | 수정 후 |
| :--- | :--- | :--- |
| 첫 번째 취소 1,000원 | 담당자 목록에 추가 | 담당자 목록에 추가 |
| 두 번째 취소 2,000원 | `IGNORED_STALE`로 버림 | 담당자 목록에 추가 |

수정 전 결과는 프로젝트 복사본에 예전 검사 순서를 되돌려 넣고 H2에서 얻었습니다. 수정 후 테스트는 H2와 PostgreSQL에서 모두 통과했습니다.

```text
외부 부분 취소 1000원, 2000원: reviews=[1000, 3000] order=PARTIAL_CANCELED credits=1000
```

두 번째 값이 2,000이 아니라 3,000인 것은 그때까지 외부에서 취소된 **누적 금액**이기 때문입니다. 담당자가 두 건을 더하면 4,000원으로 잘못 계산합니다. 첫 건에서 이미 1,000원어치를 회수했다면 두 번째 건에서는 차액인 2,000원만 확인해야 합니다. 화면에도 누적 금액이라고 표시하는 편이 안전합니다.

상태만 비교하면 "같은 상태에서 금액만 바뀌는" 변화를 볼 수 없습니다. 상태 순서로 웹훅을 거를 때는 그 상태 안에서 바뀔 수 있는 값도 확인해야 합니다.

> **두 번째 부분 취소에도 웹훅이 오는지는 확인하지 못했습니다.** 토스페이먼츠 문서의 상태 흐름도에는 `DONE`에서 `PARTIAL_CANCELED`로 바뀔 때만 나와 있고, 이미 `PARTIAL_CANCELED`인 결제를 또 취소하는 경우는 없습니다. 위 결과는 테스트가 두 번째 웹훅을 직접 보내서 얻었습니다. 웹훅이 오지 않는 경우까지 잡으려면 토스페이먼츠에 남은 금액과 우리 환불 기록을 주기적으로 비교해야 합니다.
{: .prompt-warning }

## 7. 10초 응답 제한과 조회 타임아웃

결제사 조회를 웹훅 요청 안에서 하면 응답 시간이 조회 시간에 묶입니다. 처음에는 조회 읽기 타임아웃도 승인과 같은 30초였습니다. 조회가 느리면 우리 서버가 기다리는 동안 10초가 지나고, 토스페이먼츠는 실패로 보고 다시 보냅니다. 그래서 조회만 5초로 줄였습니다.

```properties
# application.properties
toss.connect-timeout=2s
toss.read-timeout=30s
toss.lookup-read-timeout=5s
```

연결 2초와 읽기 5초를 더하면 7초이므로 DB 작업에 3초쯤 남습니다. 다만 읽기 타임아웃은 데이터가 오지 않는 시간을 제한하는 값입니다. 응답이 조금씩 나뉘어 오거나 DB 잠금을 오래 기다리면 전체 시간은 10초를 넘을 수 있습니다. 이 구성에서 웹훅 응답 시간을 따로 측정하지는 않았습니다.

조회에 실패하면 500으로 응답하고 이벤트를 기록하지 않으므로, 다음 재전송 때 다시 처리합니다. 이 경로는 코드로만 확인했고 테스트하지 않았습니다. 재전송 간격은 1분, 4분, 16분처럼 4배씩 늘어나 마지막은 최초 전송에서 3일 19시간 뒤입니다. 결제 결과를 오래 비워 두지 않으려면 웹훅만 기다리지 말고 `UNKNOWN` 주문을 주기적으로 조회해야 합니다.

웹훅이 많다면 원문만 저장하고 바로 200을 보낸 뒤, 별도 작업에서 조회하는 방법도 있습니다.

| 방식 | 장점 | 필요한 것 |
| :--- | :--- | :--- |
| 요청 안에서 조회하고 반영 | 구조가 단순하고, 실패하면 결제사가 다시 보냄 | 조회를 10초보다 충분히 짧게 제한 |
| 원문을 저장하고 나중에 처리 | 응답이 조회 시간에 영향받지 않음 | 200을 보낸 뒤의 재시도, 실패 알림, 순서 처리를 직접 구현 |

두 번째 방식에서는 200을 보낸 순간부터 재시도가 우리 책임입니다. 저장한 메시지를 꺼내 처리하는 작업은 방향만 다를 뿐 [Transactional Outbox](/posts/transactional-outbox-pattern/)의 릴레이와 비슷한 재시도와 중복 처리가 필요합니다. 예제는 조회가 한 번뿐이라 첫 번째 방식을 골랐습니다.

## 8. 적용하기 전에 확인할 것

웹훅으로 대사를 대신할 수는 없습니다. 서명 설정이 잘못되거나 서버가 오래 멈추면 웹훅을 모두 놓칩니다. 반대로 `UNKNOWN` 주문을 조회하는 작업은 이미 `DONE`인 주문의 외부 취소를 찾지 못합니다. 두 경로가 찾는 문제가 다르므로 함께 둬야 합니다.

> **재전송 때 `transmission-time`이 바뀌는지 확인하지 못했습니다.** 문서는 이 값을 "웹훅이 발송된 시간"이라고만 설명합니다. 재전송에도 처음 시각이 그대로 온다면 5분 제한 때문에 늦은 재전송은 모두 401로 거절됩니다. 테스트 환경에서 일부러 실패 응답을 보내고 `tosspayments-webhook-transmission-retried-count`와 전송 시각을 함께 기록해 확인하세요.
{: .prompt-warning }

예제가 처리하지 못하는 경우도 있습니다. 아래 세 가지는 코드를 읽고 찾은 한계이며 테스트로 재현하지는 않았습니다.

- **승인을 확인하기 전의 부분 취소:** `UNKNOWN` 주문을 조회했는데 이미 `PARTIAL_CANCELED`라면 허용한 변경이 아니어서 반영하지 않습니다. 주기적인 조회도 이 상태를 보류하므로 주문이 `UNKNOWN`에 남습니다. 오래된 `UNKNOWN`을 담당자에게 알려야 합니다.
- **우리 환불과 겹친 외부 취소:** 처리 중인 환불도 빼고 계산하므로, 그 환불이 나중에 실패하면 외부 취소를 놓칠 수 있습니다.
- **상태는 같지만 늦은 조회 결과:** 503으로 미루는 기준은 상태뿐입니다. 이어지는 부분 취소에서 조회 금액만 늦게 바뀐다면 알아채지 못합니다.

뒤의 두 경우는 토스페이먼츠에 남은 금액과 우리 환불 기록을 주기적으로 비교해야 찾을 수 있습니다. 예제에는 이 작업이 없습니다. 자동결제를 취소할 때도 웹훅이 오는지는 문서에서 확인하지 못했으므로, 구독 결제의 외부 취소를 웹훅으로 찾을 수 있다고 가정하지 마세요.

- [ ] JSON으로 바꾸기 전의 원문으로 서명을 검증하고, 실제 테스트 웹훅으로 보안 키 처리 방식을 확인했는가
- [ ] `transmission-id`가 아니라 거래를 구분하는 키에 기본 키나 `UNIQUE` 제약을 걸었는가
- [ ] 상태와 금액을 본문이 아니라 결제 조회 결과에서 가져오는가
- [ ] 이벤트 기록, 상태 변경, 크레딧 지급을 한 트랜잭션에서 처리하는가
- [ ] 부분 취소가 두 번 이상 이어지는 경우를 테스트했는가
- [ ] 조회 시간을 포함해 10초 안에 응답하고, 401이나 5xx 응답이 늘면 알림을 받는가
