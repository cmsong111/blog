---
title: "AI 크레딧 복식부기 원장, 즉시·뱅크드 리셋과 Template-Callback 실시간 정산 구현"
description: "KRW·CREDIT 단위별 복식부기 원장, FOR UPDATE 기반 FEFO 로트 차감, 즉시·뱅크드 리셋, 부분 환불 4줄 역분개, CreditMeteringTemplate 실시간 정산 구현을 검증 코드와 함께 정리합니다."
date: 2023-12-07 12:00:00 +0900
tags: [database, jpa, kotlin, concurrency, architecture]
alt_url: /en/posts/ai-credit-ledger-fefo-reset-metering-template-implementation/
mermaid: true
---

> 단순 잔액 컬럼 증감(`credit = credit - cost`)으로는 프로모션·구독·충전 크레딧이 섞인 AI 서비스의 만료, 부분 환불, 스트리밍 과금을 추적하기 어렵습니다. 이 글에서는 단위별 불변 복식부기 원장, 계정 행 잠금 기반 FEFO 차감, 즉시·뱅크드 리셋, 그리고 `CreditMeteringTemplate` 기반 실시간 `HOLD -> SETTLE / RELEASE` 구현과 검증 결과를 정리합니다.

> 코드와 수치는 OpenJDK 21, Kotlin 1.9.25, Spring Boot 3.2.12, H2(`MODE=PostgreSQL`), OkHttp `MockWebServer` 4.12.0 환경에서 JUnit 5 통합 테스트 28건(`BUILD SUCCESSFUL`)으로 확인한 결과입니다.
{: .prompt-info }

## 1. 단위별 불변 복식부기 원장 구현

AI 서비스에서 10,000원 결제로 1,000 크레딧을 충전하면 현금(`KRW`) 유입과 크레딧(`CREDIT`) 부채 발행이 동시에 발생합니다. 여기에 만료일이 다른 프로모션·구독·충전 크레딧과 부분 환불이 겹치면, `users.credit_balance` 컬럼 하나를 덮어쓰는 구조로는 잔액의 출처를 사후 검증할 수 없습니다.

이를 해결하기 위해 `KRW`와 `CREDIT`을 단위별로 분리한 append-only 복식부기 원장을 구현했습니다. 하나의 전표(`ledger_entries`)에 여러 분개 줄(`ledger_lines`)이 들어가며, **같은 단위(`KRW`, `CREDIT`)마다 차변 합계와 대변 합계가 일치(`SUM(debit) == SUM(credit)`)**해야 합니다. 계정과목은 6개로 최소화했습니다.

- `KRW`: `PG_CASH`(PG 정산 예정 현금), `DEFERRED_REVENUE`(미사용 선수금)
- `CREDIT`: `USER_CREDIT`(사용자 크레딧 부채, 대변 잔액 = 로트 `remaining + reserved` 합계), `CREDIT_ISSUED`, `CREDIT_CONSUMED`, `CREDIT_EXPIRED`

`LedgerPoster`는 원장에 쓰는 유일한 진입점입니다. 호출자가 이미 트랜잭션을 열어 두어야 하는 `Propagation.MANDATORY` 계약을 프록시 우회 없이 강제하기 위해 `TransactionSynchronizationManager.isActualTransactionActive()`를 메서드 내부에서 직접 검사합니다.

```kotlin
// ledger/Ledger.kt
enum class LedgerUnit { KRW, CREDIT }

enum class LedgerAccount(val unit: LedgerUnit) {
    PG_CASH(LedgerUnit.KRW),
    DEFERRED_REVENUE(LedgerUnit.KRW),
    USER_CREDIT(LedgerUnit.CREDIT),
    CREDIT_ISSUED(LedgerUnit.CREDIT),
    CREDIT_CONSUMED(LedgerUnit.CREDIT),
    CREDIT_EXPIRED(LedgerUnit.CREDIT),
}

@Component
class LedgerPoster(private val jdbc: JdbcClient, private val clock: Clock) {
    fun post(idempotencyKey: String, type: String, lines: List<LedgerLine>): Long {
        if (lines.size < 2) throw UnbalancedLedgerException("전표는 2줄 이상이어야 합니다")
        if (lines.any { it.debit < 0 || it.credit < 0 || (it.debit > 0) == (it.credit > 0) }) {
            throw UnbalancedLedgerException("각 줄은 차변/대변 중 하나만 양수여야 합니다")
        }
        lines.groupBy { it.account.unit }.forEach { (unit, group) ->
            val debit = group.sumOf { it.debit }
            val credit = group.sumOf { it.credit }
            if (debit != credit) throw UnbalancedLedgerException("$unit 불균형 전표: debit=$debit, credit=$credit")
        }
        check(TransactionSynchronizationManager.isActualTransactionActive()) { "원장 기록에는 트랜잭션이 필요합니다" }

        val key = GeneratedKeyHolder()
        jdbc.sql("INSERT INTO ledger_entries (idempotency_key, type, created_at) VALUES (?, ?, ?)")
            .params(idempotencyKey, type, clock.now().toDb())
            .update(key, "id")
        val entryId = key.key!!.toLong()
        lines.forEach {
            jdbc.sql(
                """INSERT INTO ledger_lines (entry_id, account, unit, user_id, lot_id, debit_amount, credit_amount)
                   VALUES (:entry, :account, :unit, :user, :lot, :debit, :credit)""",
            )
                .param("entry", entryId).param("account", it.account.name).param("unit", it.account.unit.name)
                .param("user", it.userId).param("lot", it.lotId)
                .param("debit", it.debit).param("credit", it.credit)
                .update()
        }
        return entryId
    }
}

class ImmutableLedgerTrigger : Trigger {
    override fun fire(conn: Connection, oldRow: Array<out Any?>?, newRow: Array<out Any?>?) {
        throw SQLException("원장은 append-only 입니다. 정정은 역분개로 처리하세요.")
    }
}
```

스키마(`schema.sql`)에서도 `ledger_lines`의 차·대변 배타적 양수 `CHECK` 제약과 `BEFORE UPDATE, DELETE` 트리거로 기존 행 수정·삭제를 DB 레벨에서 차단합니다. 정정은 항상 역분개 전표 추가로만 처리합니다.

통합 테스트에서 100/99 불균형 전표 거부, 복합 거래(충전 1,000·소비 250·만료 300·환불 200) 후 차대 균형과 원장-로트 일치, 그리고 `UPDATE`/`DELETE`의 `DataAccessException` 차단을 모두 확인했습니다.

```text
[EXP-C6] 불균형 전표(100/99) 거부: CREDIT 불균형 전표: debit=100, credit=99
[EXP-C6] 충전1000·소비250·만료300·환불200 후: SUM(debit)=303049 SUM(credit)=303049 unbalancedEntries=0 ledger=550 lots=550
```

## 2. 계정 행 잠금과 FEFO 크레딧 로트 차감

매 요청마다 `ledger_lines` 전체를 집계하기는 어려우므로, 원천별 잔액을 담는 `credit_lots` 테이블을 원장과 같은 트랜잭션에서 갱신합니다. 이때 `credit_lots` 행을 직접 잠그면 요청마다 잠금 순서가 어긋나거나 신규 로트 삽입과 겹쳐 데드락이 생길 수 있습니다. [트랜잭션 격리 수준과 MVCC](/posts/transaction-isolation-level-mvcc/)와 [InnoDB 로우 락·갭 락 데드락 진단](/posts/row-lock-gap-lock-deadlock-diagnosis/)에서 다루었듯, 다중 행 변경은 단일 진입 잠금으로 순서를 고정해야 안전합니다.

그래서 사용자당 1행인 `credit_accounts`를 부모 잠금 키로 두고, **모든 크레딧 변경이 `credit_accounts FOR UPDATE`를 먼저 획득**하도록 직렬화했습니다. 만료 판단에 쓰는 `clock.now()`도 반드시 잠금 획득 직후에 읽습니다. 대기 전에 시각을 읽어 두면 그사이 `HARD_RESET`이 닫은 로트를 유효하다고 오판할 수 있기 때문입니다.

```mermaid
flowchart TD
    A["크레딧 요청 진입"] --> B["credit_accounts FOR UPDATE"]
    B --> C["잠금 후 now 조회 및 FEFO 정렬"]
    C --> D{"가용 합계 >= 요청량"}
    D -->|"부족"| E["InsufficientCreditException"]
    D -->|"충분"| F["로트 차감 및 CONSUME 전표"]
```

`CreditLedgerService`는 `ORDER BY expires_at ASC NULLS LAST, id ASC` 정렬로 만료가 임박한 로트(`PROMO` -> `SUBSCRIPTION` -> 무기한 `TOPUP`)부터 차감(FEFO)합니다.

```kotlin
// ledger/CreditLedgerService.kt
fun <T> withAccountLock(userId: String, block: (now: Instant) -> T): T = tx.inTx {
    if (!lockAccount(userId)) {
        try {
            jdbc.sql("INSERT INTO credit_accounts (user_id) VALUES (?) ON CONFLICT DO NOTHING")
                .param(userId).update()
        } catch (_: DuplicateKeyException) {
            // 동시 생성 경합 패자: 승자가 만든 행을 아래에서 잠금
        }
        check(lockAccount(userId)) { "계정 잠금 실패: $userId" }
    }
    block(clock.now())
}

private fun lockAccount(userId: String): Boolean =
    jdbc.sql("SELECT user_id FROM credit_accounts WHERE user_id = ? FOR UPDATE")
        .param(userId).query(String::class.java).optional().isPresent

fun consume(userId: String, amount: Long, refKey: String): List<LotSlice> = withAccountLock(userId) { now ->
    val slices = selectFefo(userId, amount, now)
    slices.forEach { adjust(it.lot.id, remaining = -it.amount) }
    postConsumption(userId, slices.map { it.lot.id to it.amount }, "consume:$refKey")
    slices
}

private fun selectFefo(userId: String, amount: Long, now: Instant): List<LotSlice> {
    require(amount > 0) { "차감량은 양수여야 합니다" }
    val usable = lots(userId).filter { it.remaining > 0 && !it.isExpired(now) }
    val available = usable.sumOf { it.remaining }
    if (available < amount) throw InsufficientCreditException(userId, amount, available)
    var left = amount
    return buildList {
        for (lot in usable) {
            if (left == 0L) break
            val take = minOf(left, lot.remaining)
            add(LotSlice(lot, take))
            left -= take
        }
    }
}
```

만료가 늦은 로트(`TOPUP` 1,000 -> `SUBSCRIPTION` 500 -> `PROMO` 300) 순으로 삽입한 뒤 20개 스레드가 동시에 100씩 차감한 결과, 정확히 18건 성공·2건 잔액 부족, FEFO 소진 순서 일치, 음수·데드락 0건을 확인했습니다.

```text
[EXP-C7] 20스레드 x 100: success=18 insufficient=2 fefo={PROMO=3, SUBSCRIPTION=5, TOPUP=10} remaining=0
```

## 3. 즉시 리셋, 뱅크드 리셋과 부분 환불 4줄 역분개

구독 갱신 시 미사용 크레딧 처리는 전액 만료하는 **즉시 리셋(`HARD_RESET`)**과 상한(`cap`)까지 `BANKED` 로트로 이월하는 **뱅크드 리셋(`ROLLOVER_WITH_CAP`)**으로 나뉩니다. 두 정책 모두 `TOPUP`·`PROMO` 로트와 진행 중인 `reserved` 수량은 건드리지 않고, `CreditResetPolicy` 전략만 교체해 동일한 원장 스키마 위에서 동작합니다.

```kotlin
// ledger/CreditLedgerService.kt
sealed interface CreditResetPolicy {
    data object HardReset : CreditResetPolicy
    data class RolloverWithCap(val cap: Long) : CreditResetPolicy {
        init { require(cap >= 0) }
    }
}

fun reset(
    userId: String,
    policy: CreditResetPolicy,
    monthlyGrant: Long,
    newExpiresAt: Instant,
    refKey: String,
    source: PaymentSource? = null,
): ResetResult = withAccountLock(userId) { now ->
    if (poster.exists("grant:$refKey")) return@withAccountLock ResetResult(0, 0, 0)
    val cycleLots = lots(userId).filter { it.type == CreditLotType.SUBSCRIPTION || it.type == CreditLotType.BANKED }
    var carryLeft = when (policy) {
        CreditResetPolicy.HardReset -> 0L
        is CreditResetPolicy.RolloverWithCap ->
            minOf(policy.cap, cycleLots.filterNot { it.isExpired(now) }.sumOf { it.remaining })
    }
    val carried = carryLeft
    val bankedLotId = if (carried > 0) insertLot(userId, CreditLotType.BANKED, carried, newExpiresAt, null) else null
    var expired = 0L
    cycleLots.forEach { lot ->
        val carry = if (lot.isExpired(now)) 0 else minOf(carryLeft, lot.remaining)
        if (carry > 0) {
            carryLeft -= carry
            adjust(lot.id, remaining = -carry)
            poster.post(
                "rollover:$refKey:${lot.id}", "ROLLOVER",
                listOf(
                    LedgerLine(LedgerAccount.USER_CREDIT, userId, debit = carry, lotId = lot.id),
                    LedgerLine(LedgerAccount.USER_CREDIT, userId, credit = carry, lotId = bankedLotId),
                ),
            )
        }
        val rest = lot.copy(remaining = lot.remaining - carry)
        if (rest.remaining > 0) {
            expireRemaining(rest)
            expired += rest.remaining
        }
        if (policy == CreditResetPolicy.HardReset && !lot.isExpired(now)) close(lot.id, now)
    }
    doGrant(userId, CreditLotType.SUBSCRIPTION, monthlyGrant, newExpiresAt, refKey, source)
    ResetResult(expired, carried, monthlyGrant)
}
```

구독 잔여 600, `TOPUP` 500, 월 부여 1,000, `cap = 300` 조건에서 두 정책을 비교한 결과입니다. 같은 `refKey` 재호출은 멱등하게 무시됩니다.

```text
[EXP-C8] HARD_RESET: expired=600 carried=0 planCredits=1000 topup=500
[EXP-C8] ROLLOVER_WITH_CAP(300): expired=300 carried=300 planCredits=1300 topup=500
```

부분 환불은 외부 PG 취소 API(`POST /v1/payments/{paymentKey}/cancel`) 호출이 끼어들므로 3단계로 분리합니다.

1. `prepare`: `withAccountLock` 안에서 누적 올림(`Math.ceilDiv`)으로 회수 크레딧을 계산하고, 해당 로트의 `remaining`을 `reserved`로 선점 커밋합니다.
2. `execute`: DB 트랜잭션 밖에서 `Idempotency-Key`와 함께 PG 취소 API를 호출합니다.
3. `finish`: PG가 확정 거절하면 `returnReserved`로 선점을 복구(`FAILED`), 타임아웃 등 불명확 실패는 선점을 유지한 채 `UNKNOWN`으로 남겨 재시도합니다. 승인되면 `reverseReserved`가 최초 유상 지급 전표의 반대 방향인 **4줄 역분개**를 기록합니다.

```kotlin
// ledger/CreditRefundService.kt & CreditLedgerService.kt (핵심 발췌)
private fun execute(refund: Refund, isRetry: Boolean = false): RefundResult {
    try {
        toss.cancel(refund.paymentKey, refund.reason, refund.cancelAmount, refund.idempotencyKey)
    } catch (e: TossApiException) {
        if (!e.definitive || isRetry) return markUnknown(refund, e.code)
        return finish(refund, RefundStatus.FAILED, e.code) { now ->
            ledger.returnReserved(refund.lotId, refund.credits, now)
        }
    } catch (e: TossAmbiguousException) {
        return markUnknown(refund, "PG_NO_RESPONSE")
    }
    return finish(refund, RefundStatus.DONE, null) {
        ledger.reverseReserved(refund.userId, refund.lotId, refund.credits, refund.cancelAmount, refund.id.toString())
        val fullyCanceled = completedRefundAmount(refund.orderId) == orders.findByOrderId(refund.orderId)!!.amount
        completion.transition(
            refund.orderId,
            if (fullyCanceled) PaymentOrderStatus.CANCELED else PaymentOrderStatus.PARTIAL_CANCELED,
        )
    }
}

fun reverseReserved(userId: String, lotId: Long, credits: Long, amountKrw: Long, refKey: String): Long {
    adjust(lotId, reserved = -credits)
    return poster.post(
        "refund:$refKey", "REFUND",
        listOf(
            LedgerLine(LedgerAccount.DEFERRED_REVENUE, userId, debit = amountKrw),
            LedgerLine(LedgerAccount.PG_CASH, userId, credit = amountKrw),
            LedgerLine(LedgerAccount.USER_CREDIT, userId, debit = credits, lotId = lotId),
            LedgerLine(LedgerAccount.CREDIT_ISSUED, userId, credit = credits),
        ),
    )
}
```

10,000원(1,000 크레딧) 충전 후 400 사용 상태에서 전액 취소 차단, 6,000원 부분 취소 4줄 역분개, PG 거절 시 선점 복구를 확인했습니다.

```text
[EXP-C9] 400 사용 후 전액 취소 거부: pgCancelCalls=0 lotRemaining=600
[EXP-C9] 6000원 부분 취소: status=DONE pgCancelCalls=1 lotRemaining=0 order=PARTIAL_CANCELED
[EXP-C9] 역분개 4줄: [[DEFERRED_REVENUE, KRW, 6000, 0], [PG_CASH, KRW, 0, 6000], [USER_CREDIT, CREDIT, 600, 0], [CREDIT_ISSUED, CREDIT, 0, 600]]
[EXP-C9] PG 취소 거절: status=FAILED code=NOT_CANCELABLE_PAYMENT remaining=1000 reserved=0 order=DONE
```

## 4. 실시간 AI 추론 Hold-Settle-Release와 리셋 경합 방어

LLM 추론은 실행 전에 정확한 토큰 비용을 알 수 없습니다. 후차감만 쓰면 동시 요청으로 잔액을 초과 사용하고, 추론 동안 DB 트랜잭션을 열면 커넥션 풀이 고갈됩니다. `AiCreditMeteringService`는 `HOLDING -> SETTLED | RELEASED | EXPIRED` 3단계로 이를 분리합니다.

- `hold`: `withAccountLock` 안에서 추정 상한(`maxCredits`)을 FEFO로 선점하고 `credit_hold_allocations`에 로트별 배분을 저장합니다. 동일 `requestId` 재호출은 `DuplicateHoldException`으로 거부합니다.
- `settle`: 실제 사용량만큼 `CONSUME` 전표를 쓰고 차액을 원래 로트로 돌려줍니다. 만약 `actualCredits > hold.held`이면 상한까지만 청구하고 초과분은 `overage_amount`에 기록해 추정 공식 오류를 추적합니다.
- `release` / `sweepExpiredHolds`: 오류 시 전액 반환하며, 프로세스 장애로 남은 고아 `HOLD`는 `expires_at <= now` 조건으로 배치 회수(`EXPIRED`)합니다.

```kotlin
// metering/AiCreditMeteringService.kt (핵심 발췌)
fun settle(holdId: Long, actualCredits: Long): CreditHold {
    require(actualCredits >= 0) { "사용량은 음수일 수 없습니다" }
    return transition(holdId, "settle", HoldStatus.SETTLED) { hold, allocations, now ->
        val charge = minOf(actualCredits, hold.held)
        val overage = actualCredits - charge
        if (overage > 0) log.warn("HOLD 상한 초과 사용 hold={} overage={}", holdId, overage)
        var left = charge
        val consumed = mutableListOf<Pair<Long, Long>>()
        allocations.forEach { (lotId, amount) ->
            val used = minOf(left, amount)
            left -= used
            if (used > 0) consumed += lotId to used
            if (amount > used) ledger.returnReserved(lotId, amount - used, now)
        }
        if (consumed.isNotEmpty()) ledger.consumeReserved(hold.userId, consumed, "hold:$holdId")
        jdbc.sql("UPDATE credit_holds SET settled_amount = ?, overage_amount = ? WHERE id = ?")
            .params(charge, overage, holdId).update()
    }
}

fun sweepExpiredHolds(): Int =
    jdbc.sql("SELECT id FROM credit_holds WHERE status = 'HOLDING' AND expires_at <= ? ORDER BY id")
        .param(clock.now().toDb()).query(Long::class.java).list().filterNotNull()
        .count { id ->
            runCatching { close(id, "sweep", HoldStatus.EXPIRED) }
                .onFailure { log.info("HOLD 회수 건너뜀 hold={}: {}", id, it.message) }.isSuccess
        }
```

핵심 경계 조건은 **`HOLD` 진행 중 `HARD_RESET`이 경합하는 상황**입니다. `reset()`이 구 로트의 `expires_at`을 `now`로 닫아(`close(lot.id, now)`) 두기 때문에, 이후 `settle`/`release`가 `returnReserved`로 미사용분을 되돌릴 때 이미 만료된 로트임을 감지하고 곧바로 `EXPIRE` 분개로 소각합니다. 덕분에 구 주기 크레딧이 새 주기로 되살아나지 않습니다.

```kotlin
// ledger/CreditLedgerService.kt
fun returnReserved(lotId: Long, amount: Long, now: Instant) {
    adjust(lotId, remaining = amount, reserved = -amount)
    val lot = lot(lotId)
    if (lot.isExpired(now)) expireRemaining(lot)
}
```

동시 `HOLD`, 차액 정산, 고아 회수, 그리고 `HARD_RESET` 70라운드 경합 테스트에서 위반 0건을 확인했습니다.

```text
[EXP-C10] 잔액 1000, 동시 HOLD 300 x 5: held=3 blocked=2 available=100 reserved=900
[EXP-C10] SETTLE 300->120: status=SETTLED returned=180 available=280
[EXP-C10] 고아 HOLD 500 Sweeper: swept=1 status=EXPIRED available=880
[EXP-C10] HARD_RESET 경합 정산 25R: violations=0 (reset 선행 13)
[EXP-C10] HARD_RESET 경합 해제 25R: violations=0 (reset 선행 13)
[EXP-C10] HARD_RESET 경합 신규 HOLD 20R: violations=0 (reset 선행 10)
```

## 5. CreditMeteringTemplate과 Spring AOP 방식 비교

과금 코드를 비즈니스 로직에서 분리할 때 흔히 `@MeteredCredit` 같은 Spring AOP 어노테이션을 먼저 떠올립니다. 이를 검증하기 위해 `MeteredCreditAspect`와 Kotlin 고차 함수 기반 `CreditMeteringTemplate`을 나란히 구현해 비교했습니다.

```kotlin
// metering/MeteredCreditAspect.kt (비교용)
@Aspect
@Component
class MeteredCreditAspect(private val metering: AiCreditMeteringService) {
    @Around("@annotation(metered)")
    fun meter(joinPoint: ProceedingJoinPoint, metered: MeteredCredit): Any? {
        val hold = metering.hold(joinPoint.args[0] as String, joinPoint.args[1] as String, metered.maxCredits)
        val usage = try {
            joinPoint.proceed() as CreditUsage
        } catch (e: Throwable) {
            metering.releaseSuppressing(hold.id, e)
            throw e
        }
        metering.settle(hold.id, usage.creditsUsed) // 메서드 리턴 직후 실행
        return usage
    }
}
```

Spring AOP는 AI 과금에서 세 가지 구조적 한계가 드러납니다.

1. **자기 호출(Self-Invocation) 누수**: 같은 클래스 내부에서 `this.innerGenerate()`를 부르면 프록시를 우회해 `HOLD`와 `SETTLE` 없이 통과합니다.
2. **스트리밍 수명 불일치**: `SseEmitter`나 `Iterator`처럼 핸들을 즉시 반환하고 토큰이 나중에 생성되는 API에서는 메서드 리턴 시점(`streamDone=false`)에 `settle`이 실행되어 40토큰을 쓰고도 0 크레딧으로 정산됩니다.
3. **트랜잭션 경계 검증 부재**: 인자 위치 캐스팅(`args[0] as String`)에 의존하며, 열린 DB 트랜잭션 안에서 AI를 호출하는 실수를 막지 못합니다.

`CreditMeteringTemplate`은 명시적 고차 함수 호출로 프록시 우회를 원천 차단하고, 동기용 `executeWithHold`와 스트리밍용 `wrapStream` 진입 시 `requireNoTransaction()`으로 DB 트랜잭션 내부 호출을 즉시 거부합니다.

```kotlin
// metering/CreditMeteringTemplate.kt
@Component
class CreditMeteringTemplate(private val metering: AiCreditMeteringService) {

    fun <T> executeWithHold(
        userId: String,
        requestId: String,
        maxCredits: Long,
        action: () -> T,
        actualCost: (T) -> Long,
    ): T {
        requireNoTransaction()
        val hold = metering.hold(userId, requestId, maxCredits)
        val (result, cost) = releasingOnError(hold.id) {
            val result = action()
            result to actualCost(result).also { require(it >= 0) { "사용량은 음수일 수 없습니다" } }
        }
        // 정산 실패 시 release 하지 않고 HOLD 로 남겨 추적
        metering.settle(hold.id, cost)
        return result
    }

    fun <T> wrapStream(
        userId: String,
        requestId: String,
        maxCredits: Long,
        streamFactory: () -> Iterator<T>,
        onToken: (T) -> Long,
        onComplete: (Long) -> Unit = {},
    ): MeteredStream<T> {
        requireNoTransaction()
        val hold = metering.hold(userId, requestId, maxCredits)
        val source = releasingOnError(hold.id, streamFactory)
        return MeteredStream(source, hold.id, metering, onToken, onComplete)
    }

    private fun requireNoTransaction() = check(!TransactionSynchronizationManager.isActualTransactionActive()) {
        "AI 호출 동안 DB 커넥션을 점유하지 않도록 트랜잭션 밖에서 호출해야 합니다"
    }
}
```

`MeteredStream`은 `Iterator<T>`와 `AutoCloseable`을 구현합니다. `next()`마다 `onToken`으로 사용량을 누적하고, 스트림 완주(`hasNext() == false`) 시 `settle`, 도중 오류 시 `releaseSuppressing`, 소비자 중도 `close()` 시 그때까지 생성된 토큰만큼 정산합니다.

```text
[EXP-C11] (1) AOP 외부 호출: creditsUsed=25 holds=1
[EXP-C11] (2) AOP Self-Invocation: actual=25 creditsUsed=0 holds=0 -> 누수
[EXP-C11] (3) AOP 비동기 반환: streamDone=false 시점에 hold=SETTLED, actualTokens=40 creditsUsed=0 -> 미반영
[EXP-C11] (4) Template 내부 호출: SETTLED(25) creditsUsed=25, 예외: RELEASED available=975
[EXP-C11] (5) wrapStream 완료: 도중=HOLDING 완료=SETTLED(40) onComplete=40 creditsUsed=40
[EXP-C11] (5) wrapStream 도중 오류: RELEASED tokensBeforeError=20 available=960
```

## 6. 아키텍처 트레이드오프와 생략 기준

이 구현은 **DB 비관적 락(`FOR UPDATE`) + 동기 원장**입니다. 초고트래픽 API 플랫폼이라면 Redis Lua 선점 + Transactional Outbox 비동기 원장과 비교해 선택해야 합니다.

| 비교 항목 | DB `FOR UPDATE` + 동기 원장 | Redis Lua 선점 + Outbox 비동기 원장 |
| :--- | :--- | :--- |
| 정합성 모델 | 강한 일관성(원장·로트 단일 트랜잭션) | 최종 일관성(Redis-DB 대사 배치 필수) |
| 정산 지연 | DB 왕복 수 ms (계정당 직렬화) | Redis 왕복 1 ms 미만 |
| 단일 계정 TPS | 수십~수백 TPS | 수천 TPS 이상 |
| 운영 복잡도 | 낮음 (단일 DB 백업·복구) | 높음 (Redis 장애 복구·중복 반영 방어) |
| 적합한 규모 | 일반 AI SaaS (계정당 동시 추론 수 건) | 계정당 초당 수백 건 호출하는 API 게이트웨이 |

다음 조건이라면 복식부기 원장이나 Hold-Settle 자체를 생략하는 편이 낫습니다.

- **고정가 단건 API·환불 없음**: 호출당 비용이 고정이고 다중 로트 만료·부분 환불이 없다면 `UPDATE ... WHERE balance >= :cost`와 사용 이력 테이블만으로 충분합니다.
- **B2B 후불 월말 정산**: 실시간 잔액 차단이 필요 없다면 `HOLD` 없이 멱등한 `usage_events` 로그만 적재해 월말 집계합니다.
- **결제 전 무료 쿼터 단계**: 실제 현금 유입과 환불이 없다면 6개 계정 복식부기와 4줄 역분개는 과한 복잡도입니다.

## 7. 운영 전환 주의사항과 적용 체크리스트

로컬 테스트를 마치고 PostgreSQL 16 프로덕션으로 옮길 때는 세 가지를 반드시 점검해야 합니다.

> **운영 전환 주의사항**
> 1. **H2 트리거의 PostgreSQL 이식**: `ImmutableLedgerTrigger`는 H2 전용이므로 PostgreSQL 16에서는 `BEFORE UPDATE OR DELETE`에 `RAISE EXCEPTION`을 던지는 PL/pgSQL 트리거로 교체해야 합니다.
> 2. **`lock_timeout` 설정**: `credit_accounts FOR UPDATE` 대기가 길어지면 커넥션 풀이 잠식됩니다. `SET LOCAL lock_timeout = '2s'`처럼 짧은 대기 상한을 두고 빠른 실패(429/503)로 격리합니다.
> 3. **`HOLD_TTL > LLM ReadTimeout` 유지**: `DEFAULT_TTL`은 스트리밍 전체 타임아웃보다 여유 있게 길어야 합니다. TTL이 짧으면 진행 중인 스트림을 Sweeper가 `EXPIRED`로 회수해 뒤늦은 `settle()`이 실패합니다.
{: .prompt-warning }

운영 적용 전 최종 점검 항목입니다.

- [ ] `ledger_entries`·`ledger_lines`에 PostgreSQL `BEFORE UPDATE OR DELETE` 불변성 트리거와 단위별 차대 균형 검증이 적용되어 있는가?
- [ ] 모든 크레딧 변경이 `credit_accounts FOR UPDATE`를 먼저 획득하고, 잠금 이후 시각으로 만료를 판단하는가?
- [ ] `CreditMeteringTemplate`의 `requireNoTransaction()`이 열린 DB 트랜잭션 내부의 AI 호출을 차단하는가?
- [ ] `credit_holds.overage_amount > 0` 발생 시 알림을 보내 `maxCredits` 추정 공식을 보정할 수 있는가?
- [ ] `sweepExpiredHolds()`와 `credit_refunds(UNKNOWN)` 재시도 배치가 ShedLock 등 분산 락 아래에서 실행되며 `HOLD_TTL > LLM ReadTimeout`을 만족하는가?

### 참고 자료

{% linkpreview "https://www.postgresql.org/docs/16/explicit-locking.html" %}

{% linkpreview "https://docs.tosspayments.com/guides/v2/cancel-payment" %}

{% linkpreview "https://docs.spring.io/spring-framework/reference/data-access/transaction/programmatic.html" %}
