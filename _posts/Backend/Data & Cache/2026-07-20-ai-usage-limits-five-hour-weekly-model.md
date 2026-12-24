---
title: "동시 요청에서도 지켜지는 5시간, 주간, 모델별 AI 사용 한도 구현"
description: "5시간 창과 주간 창의 계산 차이, 예약량까지 세는 이유, 계정 잠금으로 동시 요청을 막는 방법, 모델별 한도와 모두 풀리는 시각을 알려주는 응답을 Kotlin과 Spring Boot 예제로 정리합니다."
date: 2026-07-20 12:00:00 +0900
tags: [spring-boot, kotlin, concurrency, postgresql, llm]
alt_url: /en/posts/ai-usage-limits-five-hour-weekly-model/
mermaid: true
---

> 5시간, 주간, 모델별 한도를 함께 두면 요청 하나가 여러 한도를 모두 통과해야 합니다. 한도 확인과 사용량 예약을 같은 계정 잠금 안에서 처리하자, 100이 남은 상태에서 동시에 온 60짜리 요청 두 개 중 하나만 통과했습니다. 잠금을 빼면 둘 다 통과했습니다.

> Java 21, Kotlin 2.3.21, Spring Boot 4.1.4에서 실행했고, 본문의 출력은 H2와 PostgreSQL 17에서 같았습니다. 몇 시간이나 며칠이 지난 상황은 테스트용 시계를 옮겨 만들었습니다. 한도 테스트는 AI를 호출하지 않고 예약과 정산만 실행하며, 한도와 크레딧 숫자는 모두 예시 값입니다. 코드는 핵심만 발췌했고 import와 일부 주석은 생략했습니다.
{: .prompt-info }

## 1. 사용자가 헷갈리는 한도와 필요한 규칙

사용 한도가 여러 개인 AI 서비스에서는 이런 의문이 생기기 쉽습니다.

| 사용자의 의문 | 구현에 필요한 규칙 |
| :--- | :--- |
| 5시간마다 초기화된다는데 왜 매일 시각이 다른가 | 5시간 창은 첫 요청에 열린다 |
| 5시간 한도가 다시 찼는데 왜 아직 막혀 있는가 | 모든 한도에 여유가 있어야 통과한다 |
| 한 모델이 막혔는데 다른 모델은 쓸 수 있는가 | 모델별 한도는 해당 모델의 요청에만 적용한다 |
| 5시간 한도인데 왜 며칠 뒤에 오라고 하는가 | 막힌 한도 중 가장 늦게 풀리는 시각을 알려준다 |

실제 서비스의 규칙도 이 구조와 비슷합니다.

- **Claude:** 5시간 한도는 첫 메시지를 보낼 때 시작하고 5시간 뒤 초기화됩니다. 주간 한도는 계정마다 정해진 요일과 시각에 초기화되며, 언제 쓰기 시작했는지와 관계없습니다. 일부 요금제에는 Fable 모델의 주간 한도가 따로 있습니다. 인증된 Ultra 계정에는 5시간 한도가 없습니다.
- **ChatGPT와 Codex:** Plus와 Business Standard에는 5시간 한도와 주간 한도가 있고, Pro에는 주간 한도만 있습니다. 5시간 한도가 초기화돼도 주간 한도는 채워지지 않습니다. 특정 모델이나 기능의 한도에 걸리면 안내에 표시된 초기화 시각을 확인하라고 합니다.

{% linkpreview "https://support.claude.com/en/articles/11647753-how-do-usage-and-length-limits-work" %}

{% linkpreview "https://help.openai.com/en/articles/20001625-understanding-chatgpt-and-codex-shared-usage-limits" %}

두 문서는 사용자에게 보이는 규칙만 설명합니다. 이 글의 구현은 그 규칙을 참고해 만든 예제이며, 두 서비스의 내부 구조를 옮긴 것이 아닙니다.

예제는 크레딧을 한도의 단위로 씁니다. 모델마다 단가가 다르므로 요청 횟수로 세면 비싼 모델과 싼 모델이 똑같이 한 번이 됩니다. 크레딧으로 세면 비용 차이가 이미 반영됩니다. 요금제별 한도는 다음과 같으며, 이렇게 정한 이유는 [사용 한도와 크레딧 요구사항](/posts/ai-billing-usage-limits-credits-requirements/)에 적었습니다.

| 요금제 | 월 크레딧 | 5시간 한도 | 주간 한도 | 모델별 주간 한도 |
| :--- | ---: | ---: | ---: | :--- |
| FREE | 100 | 30 | 50 | 없음 |
| BASIC | 1,000 | 100 | 300 | 없음 |
| PRO | 3,000 | 없음 | 1,000 | PREMIUM 400 |

값은 코드가 아니라 `plan_versions`와 `plan_version_models` 테이블에 저장합니다. `five_hour_limit`이 `NULL`이면 5시간 한도를 적용하지 않습니다.

외부 API를 1초에 한 번만 부르게 하는 [호출 간격 제한](/posts/open-api-distributed-rate-limiter-backoff/)과는 목적이 다릅니다. 호출 간격 제한은 짧은 순간의 요청 수를 조절하고, 사용 한도는 며칠에 걸쳐 쌓인 비용을 셉니다. 그래서 여기서는 사용 기록이 있는 DB를 기준으로 삼았습니다.

## 2. 첫 요청에 열리는 창과 시각이 고정된 창

두 창은 시작점을 정하는 방법이 다릅니다. 5시간 창은 저장한 시각이 필요하고, 주간 창은 현재 시각과 사용자 ID만으로 계산할 수 있습니다.

```kotlin
// usage/UsageWindow.kt (UsageWindows 발췌)
val FIVE_HOURS: Duration = Duration.ofHours(5)
private val WEEK: Duration = Duration.ofDays(7)

/** 첫 요청이 연 창. 이미 끝났거나 아직 열린 적이 없으면 null 이며, 다음 요청이 새로 연다. */
fun fiveHour(startedAt: Instant?, now: Instant): TimeWindow? =
    startedAt?.let { TimeWindow(it, it.plus(FIVE_HOURS)) }?.takeIf { now < it.end }

/** 가입이나 첫 요청 시각과 관계없이 계정마다 고정된 시각에 바뀐다. */
fun weekly(userId: String, now: Instant): TimeWindow {
    val offset = Math.floorMod(userId.hashCode(), 7 * 24) * 3600L
    val week = WEEK.toSeconds()
    val start = Math.floorDiv(now.epochSecond - offset, week) * week + offset
    return Instant.ofEpochSecond(start).let { TimeWindow(it, it.plus(WEEK)) }
}
```

### 5시간 창

`credit_accounts.five_hour_started_at`에 창을 연 시각을 저장합니다. 10시에 첫 요청을 보내면 창은 15시에 끝납니다. 15시에 다음 창이 자동으로 열리지는 않습니다. 17시에 다시 요청하면 그때 새 창이 열리고 22시에 끝납니다. 초기화 시각이 날마다 달라 보이는 이유입니다.

테스트에서도 5시간이 지난 직후에는 초기화 시각이 `null`이었고, 2시간 뒤 보낸 요청이 그 시점부터 5시간짜리 창을 열었습니다. 초기화 배치는 필요 없습니다. 끝난 창은 `fiveHour`가 `null`을 돌려주므로 사용량이 0이 됩니다.

### 주간 창

주간 창은 사용자 ID의 해시로 0~167시간 중 하나를 골라 초기화 시각을 정합니다. 가입일이나 첫 요청과 관계없이 같은 요일과 시각에 바뀌며, 계정마다 시각이 흩어져 요청이 한꺼번에 몰리는 것을 줄입니다. 주 중간에 가입하면 첫 주는 7일보다 짧습니다.

저장할 값이 없어 간단하지만, 계산식이나 사용자 ID가 바뀌면 초기화 시각도 바뀝니다. 계정별로 시각을 옮겨 줘야 한다면 컬럼에 저장하는 편이 낫습니다. 창의 길이는 항상 168시간이므로, 서머타임을 쓰는 지역에서는 현지 시각이 한 시간 달라질 수도 있습니다.

두 창 모두 시작 시각은 포함하고 끝 시각은 포함하지 않습니다. 경계 시각에 만든 예약은 새 창에만 들어갑니다.

> 고정된 구간으로 세는 방식이라 경계 앞뒤로 사용이 몰릴 수 있습니다. 5시간 창이 끝나기 직전에 100을 쓰고 직후에 100을 더 쓰는 것은 허용됩니다. 이 합계는 주간 한도가 막습니다. "언제나 최근 5시간에 100까지"가 필요하면 구간이 계속 움직이는 슬라이딩 윈도를 써야 하는데, 초기화 시각을 하나로 안내하기는 더 어려워집니다.
{: .prompt-info }

## 3. 진행 중인 예약까지 사용량에 포함

AI 스트리밍은 끝나야 비용을 알 수 있습니다. 끝난 요청만 세면, 응답을 생성하는 동안 보낸 다른 요청에는 앞선 요청이 보이지 않습니다. 그래서 호출 전에 최대 사용량을 예약하고 그 예약량을 한도에 포함합니다. 예약, 정산, 해제의 구현은 [스트리밍 사용량 예약과 정산](/posts/ai-credit-metering-hold-settle-reset-concurrency/)에서 다뤘습니다.

사용량을 따로 누적하지 않고 `credit_holds`에서 합산합니다.

```kotlin
// metering/AiCreditMeteringService.kt
/** 기간 안에 시작한 요청의 사용량. 진행 중인 요청은 예약량으로, 끝난 요청은 정산량으로 센다. */
fun usedBetween(userId: String, funding: CreditFunding, from: Instant, until: Instant, model: AiModel? = null): Long =
    jdbc.sql(
        """SELECT COALESCE(SUM(CASE WHEN status = 'HOLDING' THEN held_amount ELSE COALESCE(settled_amount, 0) END), 0)
           FROM credit_holds WHERE user_id = :user AND funding = :funding AND created_at >= :from AND created_at < :until""" +
            if (model == null) "" else " AND price_id IN (SELECT id FROM model_prices WHERE model = :model)",
    ).params(
        mapOf("user" to userId, "funding" to funding.name, "from" to from.toDb(), "until" to until.toDb(), "model" to model?.name),
    ).query(Long::class.java).single()
```

`funding`은 어떤 크레딧에서 예약했는지를 나타냅니다. 구독에 포함된 크레딧은 `INCLUDED`, 따로 구매한 충전 크레딧은 `EXTRA`입니다. 시간 창에는 `INCLUDED`만 셉니다.

예약 상태에 따라 창의 사용량은 이렇게 바뀝니다.

| 상태 | 창에 세는 양 | 테스트에서 확인한 5시간 잔여량 |
| :--- | :--- | :--- |
| `HOLDING` | 예약량 전체 | 100 중 60 예약 → 40 |
| `SETTLED` | 실제 사용량 | 100을 예약하고 60으로 정산 → 40 |
| `RELEASED` | 0 | 60 예약을 해제 → 100 |
| `EXPIRED` | 0 | 해제와 같은 계산식. 창 잔여량은 따로 확인하지 않음 |

합산 방식이라 정산할 때 창의 카운터를 고칠 필요가 없습니다. 예약 행의 상태만 바뀌면 다음 조회부터 차액이 한도로 돌아옵니다. 대신 알아 둘 규칙이 세 가지 있습니다.

- **귀속 시점:** 정산한 시각이 아니라 예약을 만든 시각(`created_at`)의 창에 셉니다. 14시 59분에 시작한 응답이 15시 넘어 끝나도 새 창의 사용량은 늘지 않습니다.
- **해제된 첫 요청:** 첫 요청이 실패해 해제되면 사용량은 0이 되지만 열린 5시간 창은 닫히지 않습니다. 현재 코드에는 창의 시작 시각을 되돌리는 처리가 없습니다.
- **예약 초과분:** 정산은 예약량까지만 차감하므로, 예약을 넘긴 사용량은 창에도 세지 않습니다. 출력 상한을 AI 호출에 똑같이 전달해야 한도가 의미를 갖습니다.

## 4. 한도 확인과 예약을 한 잠금으로 묶기

5시간 한도가 100 남았을 때 60짜리 요청 두 개가 동시에 왔다고 해 보겠습니다. 둘 다 "100 남음"을 읽은 뒤 예약하면 사용량은 120이 됩니다. 확인과 예약 사이에 다른 요청이 끼어들지 못해야 합니다.

```mermaid
sequenceDiagram
    participant A as 요청 A (60)
    participant DB as 계정 행
    participant B as 요청 B (60)
    A->>DB: FOR UPDATE
    B->>DB: FOR UPDATE (대기)
    A->>DB: 잔여 100, 예약
    A->>DB: COMMIT
    DB-->>B: 잠금 획득
    B->>DB: 잔여 40 확인
    Note over B: 거절
```

모델 권한 확인부터 예약까지 전부 `withAccountLock` 안에서 실행합니다.

```kotlin
// usage/AiUsageService.kt
fun reserve(request: UsageRequest): Reservation {
    val userId = request.userId
    lifecycle.catchUp(userId)
    return ledger.withAccountLock(userId) { now ->
        // ... 생략: 구독 조건 조회, 모델 권한 확인, 무료 크레딧 지급

        val price = prices.current(request.model, now)
        val credits = maxOf(1, price.credits(TokenUsage(request.maxInputTokens, output = request.maxOutputTokens)))
        val limits = limits(userId, terms, sub, now).filter { it.model == null || it.model == request.model }
        val funding = if (limits.all { credits <= it.remaining }) CreditFunding.INCLUDED else {
            val blocked = checkExtraUsage(userId, credits, now)
            if (blocked != null) throw rejection(credits, terms.plan, limits, blocked, now)
            CreditFunding.EXTRA
        }
        if (funding == CreditFunding.INCLUDED && UsageWindows.fiveHour(accounts.find(userId).fiveHourStartedAt, now) == null) {
            accounts.startFiveHourWindow(userId, now)
        }
        Reservation(metering.hold(userId, request.requestId, credits, funding = funding, priceId = price.id, client = request.client), price)
    }
}
```

`limits`는 5시간, 주간, 모델별 한도와 월 크레딧 잔액을 한 목록으로 만듭니다. `all`로 검사하므로 하나라도 모자라면 기본 제공량을 쓸 수 없습니다. 이때 사용자가 추가 사용을 켜 두었다면 충전 크레딧으로 넘어갑니다. 그 조건과 월 상한은 [추가 사용 상한과 자동 충전](/posts/ai-credit-extra-usage-cap-auto-topup/)에서 다룹니다. 이 글의 테스트는 추가 사용을 꺼 둔 상태입니다.

`withAccountLock`은 사용자의 `credit_accounts` 행을 `SELECT ... FOR UPDATE`로 잠그고 트랜잭션이 끝날 때 풉니다. 예약을 저장하면 트랜잭션도 끝나므로 AI가 응답하는 동안에는 잠금이 없습니다. 잠금 단위가 사용자라서 다른 사용자의 예약을 막지도 않습니다.

BASIC 사용자에게 60짜리 예약 두 개를 동시에 실행한 결과입니다.

```text
5시간 한도 100, 동시 60 x 2: success=1 rejected=1 remaining=40
```

같은 테스트에서 `FOR UPDATE`를 빼면 H2와 PostgreSQL 모두 **두 건이 다 통과**했습니다.

이 결과는 크레딧 잔액과 다릅니다. 잔액은 로트의 `remaining_amount` 컬럼에 있으므로 `CHECK (remaining_amount >= 0)`가 초과 차감을 막아 줍니다. 반면 창 사용량은 여러 행의 합계입니다. 한 행만 보는 `CHECK`로는 "이 사용자의 최근 예약 합계가 100 이하"를 표현할 수 없습니다. BASIC의 월 크레딧은 1,000이라 120을 예약해도 잔액 제약에는 걸리지 않습니다. 이 구현의 한도에서는 잠금이 유일한 방어선입니다.

### 잠금 뒤에 합계를 읽어야 하는 이유

잠금을 얻는 순서만큼 격리 수준도 중요합니다. PostgreSQL의 기본값인 Read Committed에서는 문장마다 새 스냅샷을 봅니다. 기다리던 요청이 잠금을 얻은 뒤 `SUM`을 실행하면 앞 요청이 커밋한 예약이 보입니다.

Repeatable Read는 트랜잭션의 첫 문장 시점에 스냅샷을 고정합니다. 그래서 잠금을 기다린 뒤 합계를 읽어도 앞 요청의 예약이 보이지 않을 수 있습니다. 같은 순서의 SQL만 PostgreSQL 17에서 실행하자, 예약 행만 추가할 때는 두 요청이 모두 커밋됐습니다. 예제처럼 계정이나 같은 로트의 행도 수정하면 뒤 요청이 직렬화 오류로 실패했습니다. 격리 수준을 올리려면 이 오류의 재시도를 구현하고 동시성 테스트를 다시 돌려야 합니다. 예제 애플리케이션을 Repeatable Read로 실행해 보지는 않았습니다.

{% linkpreview "https://www.postgresql.org/docs/17/transaction-iso.html" %}

버전 컬럼을 이용한 낙관적 잠금도 가능하지만, 예약마다 계정의 버전을 올리고 충돌한 요청을 다시 시도해야 합니다. 두 방식의 차이는 [애그리거트 트랜잭션과 잠금 전략](/posts/ddd-aggregate-transaction-locking-strategies/)에 정리해 두었습니다.

## 5. 여러 한도가 겹칠 때의 동작

### 5시간 한도가 풀려도 남는 주간 한도

BASIC 사용자가 100씩 세 번 쓰고 매번 5시간을 보내면 주간 한도 300을 다 씁니다. 5시간 창은 다시 비었지만 1크레딧짜리 요청도 거절됩니다.

```text
주간 300 소진 후 5시간 창 초기화: fiveHour=100 weekly=0 blockedBy=WEEKLY
```

화면에 5시간 한도만 "100 남음"으로 보여주면 사용자는 고장으로 받아들이기 쉽습니다. 적용되는 한도를 모두 보여줘야 합니다. H2에서 주간 한도 검사를 일부러 빼자 이 테스트가 실패했습니다.

### 모델별 한도

모델별 한도는 모든 모델에 적용되는 한도에 **추가로** 겁니다. `limits`에서 `it.model == null || it.model == request.model`로 거르므로, PREMIUM 한도는 PREMIUM 요청에만 영향을 줍니다. 사용량은 예약에 저장한 단가 ID로 모델을 찾아 합산합니다. 모델의 단가가 새 버전으로 바뀌어도 같은 모델로 셉니다.

PRO 사용자가 PREMIUM으로 400을 쓴 뒤의 결과입니다.

```text
PREMIUM 주간 400 소진: PREMIUM=MODEL_WEEKLY로 거절, STANDARD 500 통과, 전체 주간 잔여=100
```

PREMIUM으로 쓴 400도 전체 주간 한도에 들어가므로 1,000에서 900을 뺀 100이 남았습니다. "PREMIUM 400과 다른 모델 1,000"이 아니라 "합쳐서 1,000, 그중 PREMIUM은 400까지"입니다. 요금제 안내에도 이 차이를 분명히 적어야 합니다.

예제는 막힌 모델을 다른 모델로 자동으로 바꾸지 않습니다. 답변 품질과 단가가 달라지므로 사용자가 고르게 하는 편이 낫다고 보았습니다.

## 6. 막힌 이유와 모두 풀리는 시각을 담은 응답

여러 한도에 동시에 막혔다면 가장 먼저 풀리는 시각은 도움이 되지 않습니다. 5시간 뒤에 다시 와도 주간 한도에 막히기 때문입니다. 그래서 막힌 한도 중 **가장 늦게 풀리는 것**을 고릅니다.

```kotlin
// usage/AiUsageService.kt (rejection 발췌)
// ... 생략: 업그레이드, 추가 사용 등 선택지를 options 에 담는다
limits.firstOrNull { credits > maxOf(it.limit, it.remaining) }?.let {
    return UsageRejectedException(RejectReason.REQUEST_TOO_LARGE, it.type, null, extra, options)
}
val blocking = limits.filter { credits > it.remaining }.maxBy { it.resetsAt ?: now }
return UsageRejectedException(RejectReason.LIMIT_REACHED, blocking.type, blocking.resetsAt, extra, options)
```

앞의 분기도 필요합니다. 5시간 한도가 100인데 101이 필요한 요청은 아무리 기다려도 통과하지 못합니다. 이때는 시각을 주지 않고 `REQUEST_TOO_LARGE`로 구분합니다. 출력 상한을 줄이거나, 요금제를 바꾸거나, 추가 사용을 켜야 하는 문제이기 때문입니다.

무료 요금제 테스트에서 겹친 한도를 확인했습니다. 두 주에 걸쳐 50씩 쓰면 둘째 주에는 주간 한도 50과 월 크레딧 100이 함께 바닥납니다. 응답은 더 늦게 풀리는 `MONTHLY_CREDITS`를 가리켰습니다.

API는 한도 초과에 429를, 요금제에 없는 모델과 지나치게 큰 요청에는 403을 돌려줍니다. BASIC 사용자가 100을 예약한 상태에서 다시 요청했을 때 테스트가 확인한 값은 다음과 같습니다.

| 항목 | 값 | 쓰임 |
| :--- | :--- | :--- |
| HTTP 상태 | `429` | 한도 초과로 분류 |
| `limit` | `FIVE_HOUR` | 어떤 한도인지 표시 |
| `resetsAt` | 5시간 창이 끝나는 시각 | 사용자의 시간대로 바꿔 표시 |
| `Retry-After` | 17,900~18,001초 범위 | 클라이언트의 재시도 시점 |
| `extraUsage` | `DISABLED` | 충전 크레딧을 쓰지 못한 이유 |
| `options` | `UPGRADE`, `ENABLE_EXTRA_USAGE` | 화면에 보여줄 선택지 |

`Retry-After`는 남은 시간을 초 단위로 버림한 뒤 1을 더합니다. 버림만 하면 창이 끝나기 직전에 재시도해 한 번 더 거절될 수 있습니다. 429에 이 헤더를 넣는 것은 선택 사항이지만 자동 재시도하는 클라이언트에는 유용합니다.

{% linkpreview "https://www.rfc-editor.org/rfc/rfc6585.html" %}

이 시각에도 한계가 있습니다.

- **더 일찍 풀릴 수 있습니다.** 진행 중인 요청이 예약보다 적게 쓰고 끝나면 초기화 전에도 여유가 생깁니다. 60을 예약한 요청이 10만 쓸 예정이어도, 그동안 온 60짜리 요청은 거절되고 몇 시간 뒤의 시각을 받습니다. 진행 중인 예약 때문에 막혔는지도 알려주면 더 친절한 응답이 됩니다.
- **월 크레딧은 갱신이 전제입니다.** 카드가 거절되거나 구독을 해지했다면 그 시각에 같은 크레딧이 지급되지 않습니다. 갱신일이 지난 미납 상태처럼 풀릴 시각을 모르는 한도에는 `resetsAt`이 `null`입니다. 다른 한도와 함께 막히면 현재 코드는 시각을 아는 쪽만 안내합니다.
- **모델 이름이 빠져 있습니다.** `MODEL_WEEKLY`로 거절할 때 모델과 대안을 응답에 담지 않습니다. 사용량 조회 API의 한도 목록에는 모델이 들어 있어 화면에서는 그 값을 함께 써야 합니다.

## 7. 합산 방식의 비용과 적용 기준

매번 합산하는 대신 창마다 카운터를 두거나 Redis에서 셀 수도 있습니다. 성능은 측정하지 않았고, 정산과 맞추는 데 필요한 작업을 비교했습니다.

| 방식 | 장점 | 추가로 맡을 일 |
| :--- | :--- | :--- |
| 예약 행 합산 | 정산과 해제가 바로 반영되고 근거가 남음 | 요청마다 창 한도 수만큼 합계 조회 |
| 창별 카운터 행 | 읽을 행이 적음 | 정산, 해제, 회수마다 원래 창의 카운터 보정 |
| Redis 카운터 | DB 잠금 없이 빠르게 거절 가능 | DB 예약과 어긋날 때의 복구 |

예제는 카운터를 보정할 필요가 없는 합산을 골랐습니다. `(user_id, funding, created_at)` 인덱스로 한 사용자의 최근 기록만 읽습니다. 다만 80% 알림을 확인하느라 응답이 끝날 때도 같은 합계를 한 번 더 조회합니다. 한 사용자가 일주일에 수많은 요청을 보내는 API 상품이라면 합계 조회와 계정 잠금이 병목이 될 수 있으니, 실제 요청량으로 측정한 뒤 카운터를 검토해야 합니다. 사용량 조회 API도 같은 잠금을 잡으므로 화면에서 너무 자주 호출하지 않는 편이 좋습니다.

모든 서비스에 여러 한도가 필요하지는 않습니다. 월 크레딧만으로 비용을 감당할 수 있다면 창을 추가하지 않는 편이 사용자에게도 쉽습니다. 짧은 시간에 몰리는 비용이 문제일 때 5시간 한도를, 한 달 치를 며칠 만에 쓰는 것이 문제일 때 주간 한도를, 특정 모델의 비용만 클 때 모델별 한도를 더합니다.

적용하기 전에 다음을 확인합니다.

- [ ] 한도 확인과 예약이 같은 트랜잭션, 같은 계정 잠금 안에 있는가
- [ ] 진행 중인 예약도 사용량에 포함하는가
- [ ] 잠금을 뺐을 때 동시성 테스트가 실제로 실패하는가
- [ ] 창의 시작과 끝 시각에 도착한 요청이 한 창에만 속하는가
- [ ] 여러 한도에 막혔을 때 모두 풀리는 시각을 안내하는가
- [ ] 기다려도 통과할 수 없는 요청을 따로 구분하는가
