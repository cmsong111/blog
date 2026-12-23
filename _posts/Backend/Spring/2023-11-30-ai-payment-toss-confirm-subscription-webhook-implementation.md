---
title: "Spring Boot와 토스페이먼츠로 AI 단건 결제·빌링키 구독·웹훅 구현하기"
description: "Spring Boot 3.2와 Kotlin으로 토스페이먼츠 단건 승인 3단계 커밋, ShedLock 빌링키 정기 구독, 플랜 업그레이드 계산, HMAC 웹훅 검증과 대사를 구현합니다."
date: 2023-11-30 12:00:00 +0900
tags: [spring-boot, kotlin, transaction, concurrency, security]
alt_url: /en/posts/ai-payment-toss-confirm-subscription-webhook-implementation/
mermaid: true
---

> PG 승인 호출을 `@Transactional` 안에 두면 응답 지연이 곧바로 HikariCP 커넥션 풀 고갈로 이어집니다. 트랜잭션을 3단계로 분리하고 결정적 `orderId`·`Idempotency-Key`, 원문 HMAC 웹훅 검증과 교차 조회를 결합하면 단건·정기 결제와 타임아웃 대사를 안전하게 수렴시킬 수 있습니다.

> 아래 코드와 수치는 OpenJDK 21.0.12.1 LTS, Kotlin 1.9.25, Spring Boot 3.2.12, ShedLock 5.16.0, H2(`MODE=PostgreSQL`), OkHttp `MockWebServer` 4.12.0 로컬 통합 테스트 결과입니다. 실제 토스페이먼츠 네트워크 지연과 PostgreSQL 실부하 락 경합은 포함하지 않으며, 테스트로 확인한 범위만 서술합니다.
{: .prompt-info }

AI 서비스 결제 구현은 해피 패스보다 예외 경로에서 깨집니다. 승인 타임아웃 시 PG 승인 여부를 알 수 없고, 다중 인스턴스 스케줄러가 같은 회차를 이중 청구하며, 웹훅은 재전송과 순서 역전이 일어납니다. 이 글은 토스페이먼츠 v1 REST API를 기준으로 단건 승인, 빌링키 정기 구독, 플랜 업그레이드 계산, 웹훅·대사 구현을 검증된 코드 중심으로 정리합니다.

---

## 1. TossPaymentsClient: RestClient 타임아웃·인증·오류 분류

PG 클라이언트는 세 가지를 먼저 고정해야 합니다. 연결·읽기 타임아웃을 명시해 스레드 고갈을 막고, 시크릿 키 뒤에 콜론(`:`)을 붙인 `Basic` 인증 헤더와 `Idempotency-Key`(최대 300자, 15일 유효)를 기본 적용하며, 확정 거절과 응답 불명을 예외 타입으로 분리합니다.

4xx 응답 중 `408`, `409`, `429`와 `ALREADY_PROCESSED_PAYMENT`는 PG가 거래를 거절했다고 단정할 수 없어 `definitive = false`로 둡니다. 소켓 타임아웃이나 연결 끊김, 빈 응답은 모두 `TossAmbiguousException`으로 통일해 상위 서비스가 `UNKNOWN`으로 넘기게 합니다. `RestClient` 타임아웃 계층과 커넥션 풀 설정은 [Spring RestClient 타임아웃과 커넥션 풀 설정](/posts/restclient-timeout-connection-pool/)에서 따로 다루었습니다. 프로덕션 트래픽에서는 아래 `SimpleClientHttpRequestFactory` 대신 Apache HttpClient 5나 Jetty Client 풀 팩토리로 교체해 사용합니다.

```kotlin
// config/BillingConfig.kt (발췌)
@ConfigurationProperties("toss")
data class TossProperties(
    val baseUrl: String,
    val secretKey: String,
    val webhookSecret: String,
    val connectTimeout: Duration = Duration.ofSeconds(2),
    val readTimeout: Duration = Duration.ofSeconds(30),
)
```

```kotlin
// payment/TossPaymentsClient.kt (발췌)
class TossApiException(val status: Int, val code: String, message: String) :
    RuntimeException("Toss $status $code: $message") {
    /** true면 PG가 거래를 확실히 거절한 상태. false면 대사가 필요하다. */
    val definitive: Boolean
        get() = status in 400..499 &&
            status !in setOf(408, 409, 429) &&
            code != "ALREADY_PROCESSED_PAYMENT"
}

class TossAmbiguousException(cause: Throwable) :
    RuntimeException("PG 응답 불명: ${cause.message}", cause)

@Component
class TossPaymentsClient(
    builder: RestClient.Builder,
    props: TossProperties,
    private val objectMapper: ObjectMapper,
) {
    private val client: RestClient = builder
        .baseUrl(props.baseUrl)
        .requestFactory(
            SimpleClientHttpRequestFactory().apply {
                setConnectTimeout(props.connectTimeout)
                setReadTimeout(props.readTimeout)
            },
        )
        .defaultHeader(
            HttpHeaders.AUTHORIZATION,
            "Basic " + Base64.getEncoder().encodeToString("${props.secretKey}:".toByteArray()),
        )
        .defaultStatusHandler(HttpStatusCode::isError) { _, response ->
            val body = runCatching { objectMapper.readValue(response.body, TossErrorBody::class.java) }
                .getOrDefault(TossErrorBody())
            throw TossApiException(response.statusCode.value(), body.code, body.message)
        }
        .build()

    fun confirm(paymentKey: String, orderId: String, amount: Long, idempotencyKey: String): TossPayment =
        post(
            "/v1/payments/confirm", emptyList(), idempotencyKey,
            mapOf("paymentKey" to paymentKey, "orderId" to orderId, "amount" to amount),
            TossPayment::class.java,
        )

    fun getByOrderId(orderId: String): TossPayment = get("/v1/payments/orders/{orderId}", orderId)

    fun getByPaymentKey(paymentKey: String): TossPayment = get("/v1/payments/{paymentKey}", paymentKey)

    fun chargeBilling(
        billingKey: String, customerKey: String, orderId: String,
        orderName: String, amount: Long, idempotencyKey: String,
    ): TossPayment = post(
        "/v1/billing/{billingKey}", listOf(billingKey), idempotencyKey,
        mapOf("customerKey" to customerKey, "orderId" to orderId, "orderName" to orderName, "amount" to amount),
        TossPayment::class.java,
    )

    private fun <T : Any> post(
        uri: String, vars: List<Any>, idempotencyKey: String, body: Any, type: Class<T>,
    ): T = translating {
        client.post().uri(uri, *vars.toTypedArray())
            .contentType(MediaType.APPLICATION_JSON)
            .header("Idempotency-Key", idempotencyKey)
            .body(body)
            .retrieve()
            .body(type)
    }

    private fun <T : Any> translating(call: () -> T?): T = try {
        call() ?: throw TossAmbiguousException(IllegalStateException("빈 응답"))
    } catch (e: RestClientException) {
        throw TossAmbiguousException(e)
    }
}
```

---

## 2. 단건 결제 승인 3단계 커밋과 UNKNOWN 대사 복구

`@Transactional` 안에서 `toss.confirm()`을 호출하면 PG 응답 대기 시간만큼 HikariCP 커넥션이 묶여 일반 API까지 타임아웃이 전파되고, 읽기 타임아웃 시 롤백되어 승인 시도 이력까지 사라집니다. HikariCP 풀 `4`, `connection-timeout=400ms`, PG 지연 `500ms`, 동시 요청 `8`건 테스트에서 차이가 드러났습니다.

| 비교 항목 (`pool=4, connTimeout=400ms, pgDelay=500ms, 8건`) | `@Transactional` 내부 | `TransactionTemplate` 분리 |
| :--- | :---: | :---: |
| 승인 성공 / 풀 고갈(`CannotCreateTransactionException`) | 4건 / 4건 | 8건 / 0건 |
| PG 대기 중 활성 DB 커넥션(`activeDuringPg`) | 4개 | 0개 |
| 전체 소요 시간(`elapsedMs`) | 688 ms | 563 ms |

따라서 승인 파이프라인을 3단계로 나눕니다. 1단계에서 금액 검증과 `READY -> CONFIRMING` 조건부 업데이트(CAS)만 커밋해 커넥션을 즉시 반환하고, 2단계에서 트랜잭션 밖으로 PG를 호출한 뒤, 3단계에서 결과(`DONE`/`FAILED`/`UNKNOWN`)를 커밋합니다.

```mermaid
flowchart TD
    A["1. 금액 검증 + CAS 선점<br/>(READY -> CONFIRMING)"] --> B["2. 트랜잭션 밖 PG 호출<br/>(POST /v1/payments/confirm)"]
    B -->|"DONE 응답"| C["3a. DONE 확정 + 후처리<br/>(CAS 승자 1건만 실행)"]
    B -->|"확정 4xx 거절"| D["3b. FAILED 전이"]
    B -->|"타임아웃 / 5xx / 불명"| E["3c. UNKNOWN 기록<br/>(재시도 또는 조회 대사)"]
```

```kotlin
// payment/PaymentConfirmService.kt (발췌)
@Service
class PaymentConfirmService(
    private val orders: PaymentOrderRepository,
    private val toss: TossPaymentsClient,
    private val completion: PaymentCompletionService,
    private val executor: PaymentExecutor,
    private val tx: TransactionTemplate,
    private val clock: Clock,
) {
    fun confirmWithSeparatedTransactions(
        orderId: String, paymentKey: String, amount: Long,
    ): ConfirmOutcome {
        val order = tx.inTx { acquire(orderId, paymentKey, amount) } ?: return current(orderId)
        val status = executor.execute(orderId, isRetry = false) {
            toss.confirm(paymentKey, orderId, amount, order.idempotencyKey)
        }
        return ConfirmOutcome(status, true)
    }

    fun retryUnknown(orderId: String): ConfirmOutcome {
        val order = tx.inTx {
            val won = orders.transition(
                orderId, listOf(PaymentOrderStatus.UNKNOWN),
                PaymentOrderStatus.CONFIRMING, null, clock.now(),
            ) == 1
            if (won) orders.findByOrderId(orderId) else null
        } ?: return current(orderId)
        val paymentKey = checkNotNull(order.paymentKey) { "paymentKey 없는 주문: $orderId" }
        val status = executor.execute(orderId, isRetry = true) {
            toss.confirm(paymentKey, orderId, order.amount, order.idempotencyKey)
        }
        return ConfirmOutcome(status, true)
    }

    private fun acquire(orderId: String, paymentKey: String, amount: Long): PaymentOrder? {
        val order = orders.findByOrderId(orderId) ?: throw NoSuchElementException("주문 없음: $orderId")
        if (order.amount != amount) throw AmountMismatchException(orderId)
        return order.takeIf { orders.acquireForConfirm(orderId, paymentKey, amount, clock.now()) == 1 }
    }
}
```

금액을 `10000 -> 100`으로 위변조한 테스트에서 PG 호출 `0`회·로컬 `READY`가 유지되었고, 동일 `orderId` 10스레드 동시 요청에서도 `confirmingAcquired=1`, `rejected=9`, PG 호출 `1`회, 최종 `DONE`·크레딧 `1,000`으로 수렴했습니다.

```kotlin
// payment/PaymentConfirmService.kt & PaymentCompletionService.kt (발췌)
@Service
class PaymentExecutor(private val completion: PaymentCompletionService) {
    fun execute(orderId: String, isRetry: Boolean, pgCall: () -> TossPayment): PaymentOrderStatus {
        val payment = try {
            pgCall()
        } catch (e: TossApiException) {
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
}

@Service
class PaymentCompletionService(
    private val orders: PaymentOrderRepository,
    private val handlers: List<PaymentOrderHandler>,
    private val tx: TransactionTemplate,
    private val clock: Clock,
) {
    fun complete(orderId: String, payment: TossPayment): Boolean = tx.inTx {
        val order = require(orderId)
        check(payment.orderId == orderId && payment.totalAmount == order.amount) {
            "PG 결제 정보 불일치: order=$orderId/${order.amount}, pg=${payment.orderId}/${payment.totalAmount}"
        }
        val won = orders.markDone(
            orderId, payment.paymentKey, payment.lastTransactionKey,
            PaymentOrderStatus.sourcesOf(PaymentOrderStatus.DONE), clock.now(),
        ) == 1
        if (won) require(orderId).let { done -> handlerOf(done).onCompleted(done) }
        won
    }
}
```

재시도(`isRetry = true`)에서 받은 4xx는 최초 요청의 실패 증거가 아니므로 `UNKNOWN`으로 두고 대사에 맡깁니다. `PaymentReconciliationService`는 `GET /v1/payments/orders/{orderId}`로 `UNKNOWN` 주문과 2분 이상 고착된 `CONFIRMING` 주문을 복구합니다.

```kotlin
// payment/PaymentReconciliationService.kt (발췌)
fun reconcile(orderId: String): PaymentOrderStatus {
    if (completion.status(orderId) != PaymentOrderStatus.UNKNOWN) return completion.status(orderId)
    val payment = try {
        toss.getByOrderId(orderId)
    } catch (e: TossApiException) {
        return PaymentOrderStatus.UNKNOWN
    } catch (e: TossAmbiguousException) {
        return PaymentOrderStatus.UNKNOWN
    }
    when (payment.status.orderStatus) {
        PaymentOrderStatus.DONE -> completion.complete(orderId, payment)
        PaymentOrderStatus.FAILED -> completion.fail(orderId, "PG_${payment.status}")
        PaymentOrderStatus.CANCELED -> completion.transition(orderId, PaymentOrderStatus.CANCELED, "PG_CANCELED")
        else -> log.warn("대사 보류 order={} pgStatus={}", orderId, payment.status)
    }
    return completion.status(orderId)
}
```

ReadTimeout(`1s` 제한, `1.5s` 지연) 테스트에서 동일 멱등키 재시도는 `httpCalls=2`, `idempotencyKeys=1`, `pgApprovals=1`, `local=DONE`, `credits=1000`을 기록했습니다. 조회 대사 역시 PG=`DONE`일 때 중복 실행해도 `pgApprovals=1`, `credits=1000`을 유지했고, PG=`ABORTED`일 때 `local=FAILED`, `credits=0`으로 수렴했습니다.

---

## 3. 빌링키 정기 구독 배치와 ShedLock 이중 방어

토스페이먼츠 자동결제는 `billingKey` 발급(`POST /v1/billing/authorizations/issue`)과 승인(`POST /v1/billing/{billingKey}`)만 제공하므로 가맹점 스케줄러가 만기 구독을 청구해야 합니다. 다중 인스턴스 환경에서 ShedLock은 경합을 줄이는 바깥쪽 보호막일 뿐이며, 락 만료·GC 정지 상황의 실제 정합성은 결정적 `orderId`(`sub-{id}-c{cycle}-a{attempt}`, `UNIQUE`) + 주문 CAS + `Idempotency-Key`(`billing-{orderId}`)가 보장합니다. ShedLock DB 시간 락 설정은 [ShedLock으로 분산 스케줄러 중복 실행 막기](/posts/lightweight-distributed-job-runner-shedlock/)에 정리했습니다.

```kotlin
// config/BillingConfig.kt & subscription/SubscriptionBillingService.kt (발췌)
@Bean
fun lockProvider(jdbcTemplate: JdbcTemplate): LockProvider = JdbcTemplateLockProvider(
    JdbcTemplateLockProvider.Configuration.builder()
        .withJdbcTemplate(jdbcTemplate)
        .usingDbTime()
        .build(),
)
```

```kotlin
// subscription/SubscriptionBillingService.kt (발췌)
fun runDueChargesWithLock(lockAtLeastFor: Duration = Duration.ofSeconds(5)): Boolean {
    val config = LockConfiguration(
        clock.instant(), "subscription-billing", Duration.ofMinutes(10), lockAtLeastFor,
    )
    return locking.executeWithLock(
        LockingTaskExecutor.TaskWithResult<Int> { runDueCharges() }, config,
    ).wasExecuted()
}

fun chargeNextCycle(sub: Subscription): PaymentOrderStatus {
    val cycle = sub.currentCycle + 1
    return charge(
        sub, "sub-${sub.id}-c$cycle-a${sub.attempt}", PaymentOrderType.SUBSCRIPTION_CYCLE,
        cycle, sub.plan, sub.plan.price, sub.plan.monthlyCredits,
    )
}

private fun charge(
    sub: Subscription, orderId: String, type: PaymentOrderType,
    cycle: Int, plan: Plan, amount: Long, credits: Long,
): PaymentOrderStatus {
    val order = createOrLoad(
        PaymentOrder(
            orderId = orderId, userId = sub.userId, type = type, amount = amount, credits = credits,
            idempotencyKey = "billing-$orderId", createdAt = clock.now(),
            subscriptionId = sub.id, cycleNo = cycle, planCode = plan.name,
        ),
    )
    val before = order.status
    if (before != PaymentOrderStatus.READY && before != PaymentOrderStatus.UNKNOWN) return before
    val acquired = tx.inTx {
        orders.transition(orderId, listOf(before), PaymentOrderStatus.CONFIRMING, null, clock.now()) == 1
    }
    if (!acquired) return orders.findByOrderId(orderId)!!.status
    return executor.execute(orderId, isRetry = before == PaymentOrderStatus.UNKNOWN) {
        toss.chargeBilling(
            sub.billingKey, sub.customerKey, orderId, "AI ${plan.name} 구독",
            order.amount, order.idempotencyKey,
        )
    }
}
```

타임아웃(`UNKNOWN`)은 `attempt`를 유지해 같은 멱등키로 재시도하고, 카드 거절(`FAILED`)은 `SubscriptionOrderHandler.onFailed`가 상태를 `PAST_DUE`로 바꾸고 `attempt`를 올려 `+1일` 뒤 새 `orderId`로 재청구합니다.

- **ShedLock 동시 2실행자**: `acquired=1`, `skipped=1`, `pgApprovals=1`
- **락 없이 4워커 × 만기 구독 5건**: `pgApprovals=5`, `duplicates=0` (`sampleOrderId=sub-3-c2-a0`)
- **카드 거절 후 재청구**: `PAST_DUE` 전환 후 `orderId=sub-8-c2-a1` 승인, `status=ACTIVE`, `cycle=2`, 크레딧 `1,300`(이월 상한 `cap=300`)

---

## 4. 플랜 업그레이드 청구 계산: 즉시 리셋 vs 일할 계산

30일 주기 절반인 15일째(`2026-01-01`~`2026-01-31` 중 `2026-01-16T00:00:00Z`)에 `BASIC(10,000원, 1,000 크레딧) -> PRO(30,000원, 3,000 크레딧)`로 업그레이드할 때 **즉시 리셋**과 **일할 계산**은 청구액과 다음 결제일이 다릅니다.

```kotlin
// subscription/PlanChangeCalculator.kt (발췌)
object PlanChangeCalculator {
    val CYCLE: Duration = Duration.ofDays(30)

    /** 즉시 리셋: 새 30일 주기 시작, 신규 요금에서 기존 요금의 미사용 일할분을 공제한다. */
    fun immediateReset(
        old: Plan, new: Plan, periodStart: Instant, periodEnd: Instant, now: Instant,
    ): PlanChangeQuote {
        val unused = prorate(old.price, periodStart, periodEnd, now)
        return PlanChangeQuote(
            PlanChangeMode.IMMEDIATE_RESET, unused, new.price - unused, new.monthlyCredits, now.plus(CYCLE),
        )
    }

    /** 일할 계산: 결제일은 유지하고, 남은 기간 요금·크레딧 차액만 반영한다. */
    fun proration(
        old: Plan, new: Plan, periodStart: Instant, periodEnd: Instant, now: Instant,
    ): PlanChangeQuote = PlanChangeQuote(
        PlanChangeMode.PRORATION,
        prorate(old.price, periodStart, periodEnd, now),
        prorate(new.price - old.price, periodStart, periodEnd, now),
        prorate(new.monthlyCredits - old.monthlyCredits, periodStart, periodEnd, now),
        periodEnd,
    )

    private fun prorate(amount: Long, start: Instant, end: Instant, now: Instant): Long {
        require(now in start..end) { "주기 밖의 시점입니다" }
        val total = Duration.between(start, end).toSeconds()
        val left = Duration.between(now, end).toSeconds()
        return Math.floorDiv(Math.multiplyExact(amount, left), total)
    }
}
```

이 코드는 즉시 리셋에서 기존 미사용 일할분 `5,000원`을 공제해 `25,000원`을 청구합니다(미사용분 비공제 정책이면 전액 `30,000원` 청구). 반면 일할 계산은 남은 15일 차액 `10,000원`과 크레딧 `1,000`만 반영합니다. 재시도 시 금액 변동으로 멱등키가 충돌하지 않도록 PG에는 항상 주문 생성 시 저장한 `order.amount`를 그대로 넘깁니다.

| 비교 기준 | 즉시 리셋 (공제 / 전액 정책) | 일할 계산 (Proration) |
| :--- | :--- | :--- |
| **15/30일 청구액** | `25,000원` (비공제 시 `30,000원`) | `10,000원` |
| **크레딧 반영** | 기존 구독 로트 만료 후 `3,000` 지급 | 기존 잔량 유지 + 차액 `1,000` 지급 |
| **다음 결제일** | `2026-02-15T00:00:00Z` (+30일 이동) | `2026-01-31T00:00:00Z` (유지) |
| **선택 기준** | 개인 크레딧 소진형 서비스(공제 시 선소진 할인 주의) | 결제일 고정이 필요한 B2B 팀 요금제(소액 경계값 주의) |

---

## 5. 웹훅 서명 검증, 멱등성, 교차 조회 구현

토스페이먼츠 `PAYMENT_STATUS_CHANGED` 웹훅은 최소 1회 전달이며 비-2xx 응답 시 최대 7회(1분 → 4분 → 16분 → 64분 → 256분 → 1024분 → 4096분) 재전송됩니다. 안전하게 처리하려면 네 가지를 지켜야 합니다.

1. **원문 검증**: DTO 역직렬화·재직렬화 없이 원문으로 `{rawBody}:{transmissionTime}` HMAC-SHA256을 검증합니다. 테스트 코드는 `@RequestBody rawBody: String`을 받아 바이트로 변환해 검증하며, 인코딩 변환 여지를 완전히 없애려면 `@RequestBody rawBody: ByteArray`로 원문 바이트를 직접 받아 검증한 뒤 `objectMapper.readTree(rawBody)`로 파싱합니다.
2. **5분 리플레이 윈도우 & 다중 서명**: `tosspayments-webhook-transmission-time`이 5분 초과 시 거부하고, `v1:` 뒤 쉼표로 구분된 다중 서명을 `MessageDigest.isEqual`로 상수 시간 비교합니다.
3. **복합 멱등키**: 재전송마다 바뀌는 `tosspayments-webhook-transmission-id` 대신 `webhook_events`의 복합 PK `(payment_key, last_transaction_key)`를 먼저 `INSERT`해 동시 전송을 직렬화합니다.
4. **교차 조회와 순서 역전 방어**: 웹훅 본문은 신호로만 쓰고 `GET /v1/payments/{paymentKey}` 조회 결과와 `PaymentOrderStatus.priority`로 구 상태 역전을 차단합니다. PG 조회가 이벤트보다 뒤처지면 `WebhookRetryLaterException`(HTTP `503`)을 반환해 다음 재전송을 받습니다.

```kotlin
// webhook/TossWebhookService.kt (발췌)
@Component
class TossWebhookVerifier(private val props: TossProperties, private val clock: Clock) {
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
}
```

```kotlin
// webhook/TossWebhookService.kt (발췌)
fun handle(
    rawBody: String, signature: String?, transmissionTime: String?, transmissionId: String?,
): WebhookOutcome {
    verifier.verify(rawBody, signature, transmissionTime)
    val data = objectMapper.readTree(rawBody).path("data")
    val paymentKey = data.text("paymentKey") ?: return WebhookOutcome.IGNORED_UNKNOWN_ORDER
    val eventStatus = data.text("status")
    val transactionKey = data.text("lastTransactionKey") ?: "status:$eventStatus"
    if (alreadyProcessed(paymentKey, transactionKey)) return WebhookOutcome.DUPLICATE

    val payment = toss.getByPaymentKey(paymentKey)
    val target = payment.status.orderStatus
    val claimed = TossPaymentStatus.entries.find { it.name == eventStatus }?.orderStatus
    if (claimed != null && (target == null || target.priority < claimed.priority)) {
        throw WebhookRetryLaterException("PG 조회가 이벤트보다 뒤처짐: event=$claimed, pg=${payment.status}")
    }
    if (target == null) return WebhookOutcome.IGNORED_NOT_FINAL

    return try {
        tx.inTx {
            jdbc.sql(
                """INSERT INTO webhook_events (payment_key, last_transaction_key, transmission_id, outcome, received_at)
                   VALUES (?, ?, ?, 'PROCESSING', ?)""",
            ).params(paymentKey, transactionKey, transmissionId, clock.now().toDb()).update()
            val outcome = apply(payment, target)
            jdbc.sql("UPDATE webhook_events SET outcome = ? WHERE payment_key = ? AND last_transaction_key = ?")
                .params(outcome.name, paymentKey, transactionKey).update()
            outcome
        }
    } catch (_: DuplicateKeyException) {
        WebhookOutcome.DUPLICATE
    }
}
```

MockMvc + MockWebServer 테스트에서 위조 서명과 6분 경과 리플레이는 모두 `401`(`local=UNKNOWN`)로 거부되었고, 서로 다른 `transmission-id` 3회 전송은 `[APPLIED, DUPLICATE, DUPLICATE]`(`grants=1`, `credits=1000`), `DONE` 이후 구 상태(이벤트·조회 모두)는 `IGNORED_STALE`, 동시 6건 전송은 `applied=1`, `duplicate=5`, `grants=1`로 수렴했습니다.

---

## 6. 언제 자체 스케줄러와 직접 PG 연동을 쓰지 말아야 하는가

초기 글로벌 AI 서비스나 백엔드 인력이 1~2명인 팀이라면 직접 빌링키 스케줄러와 PG 연동을 구축하기 전에 Stripe Billing, Paddle, Lemon Squeezy 같은 관리형 구독·MoR 플랫폼을 먼저 검토하는 편이 유리합니다. 직접 연동은 실패 재시도(Dunning), 카드 만료 안내, 부가세·세금계산서, 차지백 대응까지 모두 운영 부담으로 돌아오기 때문입니다. 국내 결제 수단 비중이 크거나 크레딧 원장·이월·환불을 자체 DB 트랜잭션과 강하게 결합해야 할 때 비로소 직접 구현이 비용을 상쇄합니다.

또한 본문의 검증은 H2(`MODE=PostgreSQL`)와 `MockWebServer` 환경 기준이므로, 실제 배포 전 PostgreSQL 16 실부하에서의 커넥션 풀·`lock_timeout` 튜닝과 토스페이먼츠 샌드박스 실호출 검증이 필요합니다.

> **운영 배포 전 필수 경고**
> - **이벤트별 웹훅 서명 헤더 확인 및 교차 조회 병행**: 토스페이먼츠 이벤트 유형에 따라 서명 헤더 제공 범위가 다를 수 있으므로 샌드박스/프로덕션에서 실제 헤더를 확인하고 `GET /v1/payments/{paymentKey}` 교차 조회를 반드시 함께 유지합니다.
> - **빌링키 컬럼 암호화 필수**: `subscriptions.billing_key`는 추가 인증 없이 결제를 일으키는 비밀 값이므로 운영 DB에서는 KMS 기반 AES-GCM 등으로 암호화해 저장합니다.
> - **PG 콘솔 외부 취소 수동 검토**: 외부 콘솔에서 취소된 결제는 `APPLIED_NEEDS_REVIEW`로 감지됩니다. 사용자가 이미 크레딧을 사용했을 수 있으므로 자동 회수 대신 알림과 수동 검토 플로우로 처리합니다.
{: .prompt-warning }

---

## 7. 정리 및 운영 체크리스트

결제 구현의 핵심은 예외 경로를 멱등하게 수렴시키는 것입니다. 배포 전 아래 다섯 항목을 점검합니다.

- [ ] `POST /v1/payments/confirm`과 `POST /v1/billing/{billingKey}`가 `@Transactional` 밖에서 실행되며, 직전에 금액 검증과 `READY -> CONFIRMING` CAS 선점이 커밋되는가
- [ ] 모든 상태 변경 PG 요청에 주문 기준 고정 `Idempotency-Key`를 보내고, `UNKNOWN`과 2분 이상 고착된 `CONFIRMING` 주문을 대사 배치가 복구하는가
- [ ] 정기 구독 배치가 ShedLock(`usingDbTime()`)과 결정적 `orderId`(`sub-{id}-c{cycle}-a{attempt}`) `UNIQUE` 제약을 함께 사용하는가
- [ ] 웹훅이 원문 기반 HMAC-SHA256과 5분 리플레이 윈도우, `(payment_key, last_transaction_key)` 멱등 테이블, `GET /v1/payments/{paymentKey}` 교차 조회를 모두 적용했는가
- [ ] `billing_key` 암호화와 외부 PG 콘솔 취소(`APPLIED_NEEDS_REVIEW`) 수동 검토 절차가 운영 런북에 반영되어 있는가

### 참고 자료

{% linkpreview "https://docs.tosspayments.com/guides/v2/billing/integration" %}

{% linkpreview "https://docs.tosspayments.com/guides/v2/webhook" %}

{% linkpreview "https://github.com/lukas-krecan/ShedLock" %}
