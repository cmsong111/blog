---
title: "Enforcing five-hour, weekly, and per-model AI usage limits"
description: "Enforce five-hour, weekly, and per-model AI limits under concurrent requests with one account lock, and tell blocked users when every limit clears."
date: 2026-07-20 12:00:00 +0900
tags: [spring-boot, kotlin, concurrency, postgresql, llm]
alt_url: /posts/ai-usage-limits-five-hour-weekly-model/
mermaid: true
---

> With five-hour, weekly, and per-model limits in place, one request has to pass all of them. I put the limit check and the usage hold inside the same account lock. With 100 credits left, only one of two concurrent 60-credit requests got through. Without the lock, both did.

> I ran the code on Java 21, Kotlin 2.3.21, and Spring Boot 4.1.4, and the output shown here was the same on H2 and PostgreSQL 17. The tests move a fake clock to simulate hours or days passing. The limit tests only hold and settle credits; they don't call an AI model. All limits and credit amounts are examples. The code shows the core parts, with imports and some comments left out.
{: .prompt-info }

## 1. Where users get confused, and the rules that follow

When an AI service has several usage limits, questions like these come up easily:

| What the user wonders | Rule the code needs |
| :--- | :--- |
| It resets every five hours, so why is the time different each day? | The first request opens the five-hour window |
| My five-hour limit is full again, so why am I still blocked? | A request needs room in every limit |
| One model is blocked. Can I use another? | A model limit applies only to that model's requests |
| It's a five-hour limit, so why am I told to come back in days? | Report the blocked limit that clears last |

Real services follow a similar structure.

- **Claude:** The five-hour limit starts with your first message and resets five hours later. Weekly limits reset at a fixed day and time assigned to your account, regardless of when you start using it. Some plans also have a separate weekly limit for the Fable model. Verified Ultra accounts have no five-hour limit.
- **ChatGPT and Codex:** Plus and Business Standard have five-hour and weekly limits, while Pro has only a weekly limit. A five-hour reset doesn't refill the weekly allowance. If a notice names a specific model or feature limit, you check the reset time in that notice.

{% linkpreview "https://support.claude.com/en/articles/11647753-how-do-usage-and-length-limits-work" %}

{% linkpreview "https://help.openai.com/en/articles/20001625-understanding-chatgpt-and-codex-shared-usage-limits" %}

Both pages describe only the rules users see. The implementation here is my own example based on those rules, not a copy of either service's internals.

The example measures limits in credits. Models have different prices, so counting requests would treat an expensive model and a cheap one the same. Credits already include that difference. I explain the policies behind the limits in [Defining usage limits and credit rules](/en/posts/ai-billing-usage-limits-credits-requirements/). Each plan has these limits:

| Plan | Monthly credits | Five-hour limit | Weekly limit | Per-model weekly limit |
| :--- | ---: | ---: | ---: | :--- |
| FREE | 100 | 30 | 50 | None |
| BASIC | 1,000 | 100 | 300 | None |
| PRO | 3,000 | None | 1,000 | PREMIUM 400 |

These values live in the `plan_versions` and `plan_version_models` tables, not in code. A `NULL` in `five_hour_limit` means the plan has no five-hour limit.

This isn't the same job as [spacing out calls](/en/posts/open-api-distributed-rate-limiter-backoff/) to an external API that allows one request per second. Call spacing controls how many requests happen in a short moment. A usage limit adds up cost over days, so I count it from the database that already holds the usage records.

## 2. A window opened by a request and a window fixed in time

The two windows find their starting point differently. The five-hour window needs a stored timestamp. The weekly window can be computed from the current time and the user ID.

```kotlin
// usage/UsageWindow.kt (from UsageWindows)
val FIVE_HOURS: Duration = Duration.ofHours(5)
private val WEEK: Duration = Duration.ofDays(7)

/** The window opened by the first request. Null if it ended or never opened; the next request opens a new one. */
fun fiveHour(startedAt: Instant?, now: Instant): TimeWindow? =
    startedAt?.let { TimeWindow(it, it.plus(FIVE_HOURS)) }?.takeIf { now < it.end }

/** Changes at a fixed time per account, regardless of signup or first request. */
fun weekly(userId: String, now: Instant): TimeWindow {
    val offset = Math.floorMod(userId.hashCode(), 7 * 24) * 3600L
    val week = WEEK.toSeconds()
    val start = Math.floorDiv(now.epochSecond - offset, week) * week + offset
    return Instant.ofEpochSecond(start).let { TimeWindow(it, it.plus(WEEK)) }
}
```

### The five-hour window

`credit_accounts.five_hour_started_at` stores when the window opened. If the first request arrives at 10:00, the window ends at 15:00. The next window doesn't open by itself at 15:00. If the user comes back at 17:00, that request opens a new window that ends at 22:00. That's why the reset time seems to move from day to day.

In the test, the reset time was `null` right after the five hours passed. A request sent two hours later opened a window lasting five hours from that moment. You don't need a reset job. `fiveHour` returns `null` for a finished window, so its usage counts as zero.

### The weekly window

The weekly window hashes the user ID to one of 168 hourly offsets. It changes at the same point every week, whatever the signup date or first request. Spreading accounts across the week also reduces the rush of requests at any single reset. If someone signs up midweek, their first week is shorter than seven days.

There's nothing to store, but changing the formula or the user ID also moves the reset time. If you need to shift the time for individual accounts, store it in a column. The window is always 168 hours long, so the local reset time can move by an hour in places with daylight saving time.

Both windows include their start and exclude their end. A hold created exactly on the boundary belongs only to the new window.

> Counting in fixed intervals allows bursts around the boundary. A user can spend 100 just before a five-hour window ends and another 100 right after. The weekly limit caps that total. If you need "never more than 100 in any five hours," use a sliding window instead, but it's harder to give users a single reset time.
{: .prompt-info }

## 3. Counting holds that are still in progress

You don't know what an AI stream costs until it ends. If you count only finished requests, a request sent while another is generating can't see it. So the code holds the maximum usage before the call and counts that hold against the limits. I cover the hold, settle, and release steps in [the post on metering AI streams](/en/posts/ai-credit-metering-hold-settle-reset-concurrency/).

There's no running total. The query adds up rows in `credit_holds`.

```kotlin
// metering/AiCreditMeteringService.kt
/** Usage of requests that started in the period. Counts the held amount while in progress and the settled amount afterward. */
fun usedBetween(userId: String, funding: CreditFunding, from: Instant, until: Instant, model: AiModel? = null): Long =
    jdbc.sql(
        """SELECT COALESCE(SUM(CASE WHEN status = 'HOLDING' THEN held_amount ELSE COALESCE(settled_amount, 0) END), 0)
           FROM credit_holds WHERE user_id = :user AND funding = :funding AND created_at >= :from AND created_at < :until""" +
            if (model == null) "" else " AND price_id IN (SELECT id FROM model_prices WHERE model = :model)",
    ).params(
        mapOf("user" to userId, "funding" to funding.name, "from" to from.toDb(), "until" to until.toDb(), "model" to model?.name),
    ).query(Long::class.java).single()
```

`funding` records which credits the hold came from. Credits included in the subscription are `INCLUDED`, and separately purchased credits are `EXTRA`. The time windows count only `INCLUDED`.

The state of a hold decides how much the window counts:

| State | Amount counted | Five-hour credits left in the tests |
| :--- | :--- | :--- |
| `HOLDING` | The full hold | Hold 60 of 100 → 40 |
| `SETTLED` | Actual usage | Hold 100, settle 60 → 40 |
| `RELEASED` | 0 | Release a hold of 60 → 100 |
| `EXPIRED` | 0 | Same formula as a release; I didn't check the window separately |

Because the total comes from the rows, settlement has no window counter to correct. Once the hold changes state, the next query sees the difference back in the limit. Three rules come with this:

- **Which window it counts toward:** Usage belongs to the window in which the hold was created (`created_at`), not settled. If a response starts at 14:59 and ends after 15:00, it adds nothing to the new window.
- **A first request that gets released:** If the first request fails and its hold is released, usage goes back to zero but the five-hour window stays open. The current code doesn't roll back the start time.
- **Usage beyond the hold:** Settlement charges no more than the hold, so the windows don't count the excess either. The limits only mean something if you pass the same output cap to the AI call.

## 4. Checking the limits and holding credits under one lock

Suppose 100 credits remain in the five-hour window and two 60-credit requests arrive together. If both read "100 left" and then place a hold, usage reaches 120. No other request can be allowed between the check and the hold.

```mermaid
sequenceDiagram
    participant A as Request A (60)
    participant DB as Account row
    participant B as Request B (60)
    A->>DB: FOR UPDATE
    B->>DB: FOR UPDATE (waits)
    A->>DB: 100 left, hold
    A->>DB: COMMIT
    DB-->>B: Lock acquired
    B->>DB: Sees 40 left
    Note over B: Rejected
```

Everything from the model check to the hold runs inside `withAccountLock`.

```kotlin
// usage/AiUsageService.kt
fun reserve(request: UsageRequest): Reservation {
    val userId = request.userId
    lifecycle.catchUp(userId)
    return ledger.withAccountLock(userId) { now ->
        // ... omitted: load the plan terms, check model access, grant free credits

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

`limits` puts the five-hour, weekly, and model limits in one list along with the monthly credit balance. The `all` check means a shortage in any of them rules out the included credits. If the user has turned on extra usage, the request moves to purchased credits instead. I cover those conditions and the monthly cap in [the post on extra usage and auto top-up](/en/posts/ai-credit-extra-usage-cap-auto-topup/). Extra usage is off in the tests shown here.

`withAccountLock` locks the user's `credit_accounts` row with `SELECT ... FOR UPDATE` and releases it when the transaction ends. The transaction ends as soon as the hold is saved, so no lock stays open while the AI responds. The lock covers one user, so it doesn't block holds for anyone else.

Here's the result of two concurrent 60-credit holds for a BASIC user:

```text
five-hour limit 100, 2 concurrent x 60: success=1 rejected=1 remaining=40
```

I translated the output labels in this post from Korean. With `FOR UPDATE` removed, **both requests passed** in the same test, on H2 and PostgreSQL alike.

Credit balances behave differently. A balance sits in each lot's `remaining_amount` column, so `CHECK (remaining_amount >= 0)` stops overspending. Window usage is a sum over many rows. A `CHECK` that looks at one row can't express "this user's recent holds add up to 100 or less." BASIC includes 1,000 monthly credits, so holding 120 doesn't trip the balance constraint either. For the limits, the lock was the only defense.

### Why the sum has to come after the lock

The isolation level matters as much as the order. Under Read Committed, PostgreSQL's default, each statement gets a new snapshot. When a waiting request acquires the lock and then runs the `SUM`, it sees the hold the earlier request committed.

Repeatable Read fixes the snapshot at the transaction's first statement. Even after waiting for the lock, the sum may miss the earlier request's hold. I ran the same sequence in plain SQL on PostgreSQL 17. When each transaction only inserted a hold, both committed. When they also updated the account row or the same credit lot, as this example does, the second failed with a serialization error. If you raise the isolation level, retry that error and rerun the concurrency tests. I haven't run the example application under Repeatable Read.

{% linkpreview "https://www.postgresql.org/docs/17/transaction-iso.html" %}

Optimistic locking with a version column can also work, but every hold has to bump the account's version and conflicting requests have to retry. I compare the two approaches in [aggregate transactions and locking strategies](/en/posts/ddd-aggregate-transaction-locking-strategies/).

## 5. What happens when limits overlap

### The weekly limit outlasts a five-hour reset

If a BASIC user spends 100 three times and waits five hours after each, the weekly limit of 300 is gone. The five-hour window is empty again, yet even a one-credit request is rejected.

```text
five-hour reset after spending weekly 300: fiveHour=100 weekly=0 blockedBy=WEEKLY
```

If the screen shows only "100 left" for the five-hour limit, users may well think the service is broken. Show every limit that applies. When I deliberately removed the weekly check on H2, this test failed.

### Per-model limits

A model limit applies **on top of** the limits shared by all models. The filter `it.model == null || it.model == request.model` means the PREMIUM limit affects only PREMIUM requests. The query finds the model through the price ID stored on the hold, so usage still counts toward the same model after a new price version.

This is the result after a PRO user spends 400 on PREMIUM:

```text
after spending weekly 400 on PREMIUM: PREMIUM=rejected with MODEL_WEEKLY, STANDARD 500 passed, overall weekly remaining=100
```

PREMIUM was rejected with `MODEL_WEEKLY`, a 500-credit STANDARD request passed, and 100 credits remained in the overall weekly limit. The 400 spent on PREMIUM also counts toward that limit, so 1,000 minus 900 leaves 100. The plan isn't "400 for PREMIUM plus 1,000 for other models." It's "1,000 in total, of which PREMIUM can use up to 400." Your pricing page should make that clear.

The example doesn't switch a blocked request to another model automatically. Quality and price both change with the model, so I prefer to let the user choose.

## 6. Telling users why they're blocked and when every limit clears

If several limits block a request, the earliest reset time doesn't help. The user comes back five hours later and hits the weekly limit. So the code picks the blocked limit that **clears last**.

```kotlin
// usage/AiUsageService.kt (from rejection)
// ... omitted: collect choices such as upgrading or extra usage into options
limits.firstOrNull { credits > maxOf(it.limit, it.remaining) }?.let {
    return UsageRejectedException(RejectReason.REQUEST_TOO_LARGE, it.type, null, extra, options)
}
val blocking = limits.filter { credits > it.remaining }.maxBy { it.resetsAt ?: now }
return UsageRejectedException(RejectReason.LIMIT_REACHED, blocking.type, blocking.resetsAt, extra, options)
```

The first branch matters too. If the five-hour limit is 100 and a request needs 101, no amount of waiting will let it through. The code returns `REQUEST_TOO_LARGE` with no time, because the user has to lower the output cap, change plans, or turn on extra usage.

A test on the free plan checks overlapping limits. Spending 50 in each of two weeks exhausts both the weekly limit of 50 and the 100 monthly credits in the second week. The rejection pointed to `MONTHLY_CREDITS`, which clears later.

The API returns 429 when a limit is reached, and 403 when the plan doesn't include the model or the request is too large. The test checked these values when a BASIC user sent another request while holding 100:

| Field | Value | Use |
| :--- | :--- | :--- |
| HTTP status | `429` | Classify as a limit |
| `limit` | `FIVE_HOUR` | Show which limit was hit |
| `resetsAt` | When the five-hour window ends | Display in the user's time zone |
| `Retry-After` | Between 17,900 and 18,001 seconds | Tell clients when to retry |
| `extraUsage` | `DISABLED` | Why purchased credits weren't used |
| `options` | `UPGRADE`, `ENABLE_EXTRA_USAGE` | Choices to show on screen |

`Retry-After` rounds the remaining time down to whole seconds and adds one. Rounding down alone could make a client retry just before the window ends and get rejected again. The header is optional on a 429, but it helps clients that retry automatically.

{% linkpreview "https://www.rfc-editor.org/rfc/rfc6585.html" %}

The reported time has limits of its own:

- **Room can open up earlier.** If a request in progress uses less than its hold, credits come back before the reset. Suppose a request holds 60 but will use only 10. Another 60-credit request sent in the meantime is rejected and gets a time hours away. Telling the user that a request in progress is holding the credits would make the response more helpful.
- **Monthly credits depend on renewal.** If the card is declined or the subscription is canceled, the same credits won't arrive at that time. `resetsAt` is `null` for a limit with no known reset, such as an unpaid subscription past its renewal date. If another limit is blocked too, the current code reports only the one with a known time.
- **The model name is missing.** A `MODEL_WEEKLY` rejection doesn't include the model or alternatives. The usage API does list the model for each limit, so the screen has to combine the two.

## 7. The cost of summing, and when to use each limit

Instead of summing every time, you could keep a counter per window or count in Redis. I didn't measure performance. This table compares the work needed to stay consistent with settlement.

| Approach | Advantage | Extra work |
| :--- | :--- | :--- |
| Sum the hold rows | Settlements and releases show up at once, with records behind them | One sum per window limit on each request |
| Counter row per window | Fewer rows to read | Correct the original window's counter on every settle, release, and expiry |
| Redis counter | Can reject quickly without a database lock | Recover when it drifts from the holds in the database |

I chose the sum because it needs no corrections. An index on `(user_id, funding, created_at)` limits the read to one user's recent rows. The example also runs the same sums again when a response finishes, to check for the 80% notice. In an API product where one user sends a very large number of requests per week, the sums and the account lock could become a bottleneck. Measure with your real traffic before moving to counters. The usage API takes the same lock, so avoid polling it too often from the screen.

Not every service needs several limits. If monthly credits alone keep costs under control, skipping the windows is easier on users too. Add a five-hour limit when short bursts of cost are the problem, a weekly limit when people burn a month's credits in a few days, and a model limit when one model drives the cost.

Before you ship this, check the following:

- [ ] Do the limit check and the hold share one transaction and one account lock?
- [ ] Does usage include holds still in progress?
- [ ] Does your concurrency test actually fail when you remove the lock?
- [ ] Does a request on a window boundary belong to exactly one window?
- [ ] When several limits block a request, do you report when all of them clear?
- [ ] Do you separate requests that can never pass, no matter how long the user waits?
