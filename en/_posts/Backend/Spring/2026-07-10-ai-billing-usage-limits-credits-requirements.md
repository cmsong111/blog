---
title: "Defining usage limits and credit rules for an AI subscription"
description: "Compare usage limits and credits in real AI plans, settle policies such as rollover, refunds, and annual billing, and write acceptance criteria you can test."
date: 2026-07-10 12:00:00 +0900
tags: [architecture, spring-boot, kotlin, llm, testing]
alt_url: /posts/ai-billing-usage-limits-credits-requirements/
mermaid: true
redirect_from:
  - /posts/ai-payment-system-requirements-analysis-domain-boundaries/
---

> A usage limit controls how much someone can use in a short period. Credits control how much usage they've paid for. This post compares the rules of real AI plans to show why you need both, then turns sentences like "block users over the limit" into requirements you can test.

> I last checked the descriptions of other companies' plans against their official help pages in December 2026. These policies change often, so check the source before you rely on one. The plan names, prices, credits, and limits in my example are all values I made up. I built the example with Java 21, Kotlin 2.3.21, and Spring Boot 4.1.4, and tested it against fake payment and AI responses.
{: .prompt-info }

## 1. How real AI plans limit usage

If you sell an AI feature as a monthly subscription, you first have to decide how much a subscriber can use. Every request has a model cost, so it's hard to charge a flat fee and leave every feature unlimited. Real services take two main approaches.

| Service | How included usage is counted | Reset | After it runs out |
| :--- | :--- | :--- | :--- |
| Claude paid individual plans | Five-hour and weekly limits (weekly only on verified Ultra accounts) | Five hours after your first message; weekly at a fixed time assigned to your account | Continues on purchased credits if you've enabled them |
| ChatGPT and Codex | Five-hour and weekly limits on Plus; weekly only on Pro | A five-hour reset doesn't refill the weekly allowance | Eligible requests can use purchased credits |
| GitHub Copilot paid individual plans | Monthly AI credits | 00:00 UTC on the first of each month; unused credits are forfeited | Continues if you set a budget; the extra is billed afterward |
| Google Flow | Daily credits, plus monthly credits for subscribers | Daily credits refresh from your first generation, monthly credits at the start of the billing cycle; neither rolls over | Some subscribers can buy AI credits |

Claude and ChatGPT are built around **time-window limits**. They count usage over a set period, such as five hours or a week. Copilot and Google Flow subscriptions are built around **monthly credits**. You get a balance for the month, and each request draws it down.

Not everything counts. Instant text chats in ChatGPT and code completions on paid Copilot plans don't use this allowance. The limits shared by ChatGPT and Codex are still rolling out to Plus.

{% linkpreview "https://support.claude.com/en/articles/11647753-how-do-usage-and-length-limits-work" %}

{% linkpreview "https://help.openai.com/en/articles/20001625-understanding-chatgpt-and-codex-shared-usage-limits" %}

{% linkpreview "https://docs.github.com/en/copilot/concepts/billing-and-usage/individuals/billing" %}

The Google Flow rules come from its [credits help page](https://support.google.com/flow/answer/16526234?hl=en).

Look at the last column. Claude and ChatGPT use time windows, yet they have credits too. If a blocked user wants to pay and keep going, something has to record how much they bought and how much is left. So the useful question isn't whether to pick limits or credits. It's **what job to give each one**.

Public help pages only tell you the rules users see. They don't explain the internal design or why each company chose its policy. The reasons in this post are my own, for my own example.

## 2. Why limits and credits belong together

Start with a plan that has only monthly credits. If 10,000 KRW buys 1,000 credits a month, the monthly cost has a ceiling. But a user can spend all 1,000 on the first day. When many subscribers do that at the same time, your servers and your model provider's throughput become the first problem. The user also has nothing left for the next 29 days.

Now take a plan with only time windows. That's enough to bound the cost of included usage, but windows are a poor fit for extra usage that someone bought. A purchase has a price, a remaining amount, and an expiry date, and you may have to refund it. A number that refills every five hours can't tell you how much of a 10,000 KRW payment to give back.

| Question | What answers it |
| :--- | :--- |
| How much can someone use in a short burst? | Time-window limits |
| How much usage does the monthly fee include? | Monthly credits |
| How much did they pay for beyond that, and how much is left? | Purchased credits |

The example uses all three.

| Plan | Monthly price | Monthly credits | Five-hour limit | Weekly limit |
| :--- | ---: | ---: | ---: | ---: |
| FREE | 0 KRW | 100 | 30 | 50 |
| BASIC | 10,000 KRW | 1,000 | 100 | 300 |
| PRO | 30,000 KRW | 3,000 | None | 1,000 |

Plans also differ in models. FREE includes LITE, BASIC adds STANDARD, and PRO adds PREMIUM, which can use at most 400 of the 1,000 weekly credits.

Choose the numbers so that each limit has its own job. Filling BASIC's weekly limit of 300 for four weeks comes to 1,200, which is more than its 1,000 monthly credits. Someone who uses a lot every week hits the monthly credits first. Someone who packs it into a few days hits the five-hour or weekly limit first. Now suppose the weekly limit were 150. Even if a 30-day period touched six weekly windows, the most it can, usage would stop at 900. You'd be advertising 1,000 credits a month that nobody could finish.

All the limits are measured in credits, not requests. Models have different prices, and counting requests would treat an expensive model and a cheap one the same. Credits already include that difference.

> You don't always need both. If monthly credits alone keep cost and throughput under control, and you don't sell extra usage, leave the windows out. Every limit you add is one more reason for being blocked that you have to explain.
{: .prompt-tip }

## 3. Deciding which credits a request uses

Combining limits and credits creates places where the rules meet. Before listing features, I drew the path of a single request.

```mermaid
flowchart TD
    A{"Is the model<br/>in the plan?"} -->|"Yes"| B{"Room in every limit<br/>and monthly credits?"}
    B -->|"Yes"| C["Hold included<br/>credits"]
    B -->|"No"| D{"Extra usage on and<br/>under monthly cap?"}
    D -->|"Yes"| E["Hold purchased<br/>credits"]
    A -->|"No"| F["Reject with reason<br/>and options"]
    D -->|"No"| F
```

After the hold, the app calls the AI model and then charges only what the response actually used. It also rejects the request if the purchased balance is too low. Drawing this helped me settle the vocabulary:

- **Included credits** come with the subscription. Time-window limits apply to them.
- **Purchased credits** are bought separately. Time-window limits don't apply to them.
- **Extra usage** means continuing on purchased credits when included credits aren't available.
- **Carry-over** means moving unused included credits into the next period.

Separate terms like these before you write requirements. Even "credits reset" can mean that a five-hour window emptied or that a new month of credits was granted, and those are different pieces of code.

The diagram raised one question right away. What if 40 included credits remain and a request could cost up to 60? You could split it into 40 and 20. The example holds all 60 from purchased credits instead. With one funding source per request, usage history is easier to explain. The trade-off is that extra usage can start while a few included credits remain, so the UI has to say so.

## 4. Policies that could go either way

Some questions don't have a single answer, even after you study real services. If you leave them as "decide later," whoever writes the code ends up deciding. I recorded a reason along with each value.

| Question | Decision in the example | Reason |
| :--- | :--- | :--- |
| Does a blocked request move to purchased credits automatically? | Only if the user turned it on, and within a monthly cap | The server shouldn't choose to spend the user's money |
| Do purchased credits count toward the five-hour and weekly limits? | No | People buy them to continue past those limits |
| Do unused monthly credits carry over? | No | The maximum monthly cost stays predictable, and neither monthly-credit service I checked carries them over |
| When do purchased credits expire? | 12 months after purchase, even if the subscription ends | They were bought separately from the subscription |
| Are credit purchases refundable? | Yes, for the unused part | The remaining amount of each purchase is known, so the refund can be calculated |
| Are subscription payments refundable? | In full, within 7 days, if none of the credits were used. Payments in a period with a plan change are excluded | The first version avoids pricing a partly used subscription |
| Does an annual plan grant all its credits at once? | No, monthly | A year of cost can't land in one month |
| Does a price increase affect existing subscribers? | Only when they switch to a different plan or subscribe again | Nobody's bill goes up without their agreement |

### Extra usage starts turned off

A user who hits a limit may be happy to wait, or may want to pay and continue. The server can't tell which. Claude has users enable usage credits in settings and offers a monthly spending limit. OpenAI's help page, on the other hand, says Codex can automatically use credits you already have once you reach a limit. The feature is similar, but the default behavior differs by service.

{% linkpreview "https://support.claude.com/en/articles/12429409-manage-usage-credits-for-paid-claude-plans" %}

{% linkpreview "https://help.openai.com/en/articles/12642688-chatgpt-rate-card-for-plus-pro-and-business" %}

I made "off" the default. Turning it on also requires a monthly cap. Without one, the cap is 0 KRW and nothing can be spent.

### No carry-over, but easy to change

Carry-over feels fairer to users, but several months of saved credits can then be spent at once. By default, the example expires unused included credits when a new period starts. I also implemented carry-over up to a cap, because user feedback could easily change this policy. One condition stays the same either way: **a reset never touches purchased credits**.

### Refunds and ended subscriptions differ from other services

The Claude and OpenAI help pages say purchased credits are generally non-refundable, with exceptions such as when the law requires a refund. The example refunds the unused part. Claude also keeps your balance after you cancel, but you need an active paid plan to use it. In the example, a user whose subscription ended can still spend purchased credits on the free plan's model if extra usage is on. I didn't want people to have to subscribe again to use credits they'd already paid for.

> The 7-day refund window, the 12-month expiry, and the lack of a refund when an annual plan is canceled early are only policies for this example. Another service using a policy doesn't mean yours can. Get a legal review for each country where you launch.
{: .prompt-warning }

## 5. Deciding what to build first

If every requirement is top priority, you have no order at all. Instead of asking how important each one felt, I asked **what happens if it's missing** and sorted them into three phases.

| Phase | Test | Examples |
| :--- | :--- | :--- |
| 1 | Without it, you charge incorrectly or can't contain cost | Payment confirmation, renewal, time-window limits, hold and settle, the ledger, rejection reasons |
| 2 | You need it once real operations begin | Refunds, card changes, annual billing, plan versions, auto top-up, usage history |
| 3 | You need it to expand | Team seats, coupons, features that don't use credits, a one-time limit reset the user can trigger |

I implemented phases 1 and 2 and left phase 3 out.

Rejection reasons may look out of place in phase 1. But when a plan has several limits and the screen only says "unavailable," users can't tell a limit from an outage. I treated the blocked limit, the time it clears, and the available options as part of the limit feature itself.

Watch for one trap when you split phases: **sometimes you can postpone a feature but not its data**. Partial refunds are in phase 2, but from the very first purchase you have to record how many credits remain from each payment. If you store a user's balance as a single number, you can't work out a refund later. Plan versions are similar. If a subscription stores only a plan name, it's hard to recover the original terms after a price change. For each postponed requirement, ask whether there's information you can't reconstruct unless you save it now.

## 6. Writing acceptance criteria you can turn into tests

Acceptance criteria decide whether a requirement is done. I write down the starting state, the action, and the expected result, with numbers. Here's how some vague requirements changed:

| First version | Starting state and action | Expected result |
| :--- | :--- | :--- |
| Reset every five hours | The first request arrives at 10:00 | The limit resets at 15:00. The next window opens with the first request after that, not at 15:00 |
| Block users over the limit | 100 credits remain in the five-hour limit and two 60-credit requests arrive together | Only one passes on included credits |
| Support several limits | The five-hour limit has reset, but the weekly limit is used up | Included credits can't be used |
| Support extra usage | The user hits a limit with extra usage off and purchased credits left | The request is rejected without touching purchased credits |
| Support annual billing | The user stays on an annual plan for one year | One payment, twelve credit grants |
| Refund subscriptions | The payment is under 7 days old, but 1 credit was used | The refund is rejected without calling the payment provider |

Four questions helped me write better criteria:

1. **What if it happens concurrently?** Drop "together" from the second row, and code without a lock passes too.
2. **Which side of the boundary?** "Within 7 days" has to give different results at exactly 7 days and one second later.
3. **What must not happen?** Check that the app didn't call the payment provider or the AI model, not only that it rejected the request.
4. **What if the result is unknown?** A missing payment response is neither success nor failure. If the requirements don't name that state, the code will probably treat it as a failure.

The extra usage criteria became this test:

```kotlin
// UsageLimitTest.kt (first part of one test; test name and imports omitted)
val user = newUser().also { subscribe(it, Plan.BASIC); topup(it, 2_000) }
spend(user, 100)
val disabled = rejected(user, 10)
assertEquals(ExtraUsageStatus.DISABLED, disabled.extraUsage)
assertTrue(NextOption.ENABLE_EXTRA_USAGE in disabled.options)
assertEquals(2_000, usage.view(user).extraUsage.availableCredits)

accounts.setExtraUsage(user, true, 10_000)
assertEquals(CreditFunding.EXTRA, spend(user, 500).funding) // 5,000 KRW spent, 5,000 KRW left
assertEquals(5_000, usage.view(user).extraUsage.spentThisMonthKrw)
assertEquals(ExtraUsageStatus.CAP_REACHED, rejected(user, 501).extraUsage)
val results = raceN(2) { usage.reserve(request(user, 300)) } // Both passing would exceed the cap
assertEquals(1, results.count { it.isSuccess })
```

These are test helpers. `topup` grants purchased credits, and `spend` runs a hold and its settlement together. `rejected` checks that a request is refused and returns the details, and `raceN` runs the same action concurrently. The first 100 credits fill BASIC's five-hour limit, so every later request needs extra usage. One credit is worth 10 KRW, so 501 credits go 10 KRW past the remaining 5,000 KRW. The test passed on both H2 and PostgreSQL 17.

### Write criteria for combinations of features

Features can each meet their own criteria and still fail together. In the example, that happened with refunds and auto top-up. A refund lowers the purchased balance. Auto top-up charges the card when that balance drops below a threshold. Each did what its requirement said, but before the fix, refunding an auto top-up immediately charged the same card again. I reproduced this against a fake payment server.

So I added a separate criterion: "Don't charge automatically when a refund or an operator's adjustment lowers the balance." To find conditions like this, pick a value that several features share, such as the balance. Then pair each feature that changes it with each feature that reads it.

## 7. Where each requirement is built, and what to check first

I split the implementation and tests by topic. You can start with whichever part you need.

| Requirement | Post |
| :--- | :--- |
| Define states and lock order for orders, subscriptions, and holds | [ERD, states, and lock order](/en/posts/ai-billing-erd-state-transitions-lock-order/) |
| Never double-charge or lose a payment when a confirmation response is missed | [Payment confirmation outside the transaction](/en/posts/ai-payment-toss-confirm-pipeline-connection-isolation/) |
| Apply a webhook once, even if it's duplicated or late | [Duplicate, late, and external-cancel webhooks](/en/posts/toss-payments-webhook-duplicate-order-external-cancel/) |
| Retry failed renewals and never charge after cancellation | [Renewal, retries, and cancellation](/en/posts/billing-key-subscription-renewal-retry-cancel/) |
| Keep existing terms and support annual billing | [Plan versions and annual billing](/en/posts/subscription-plan-versioning-upgrade-annual-billing/) |
| Spend the earliest-expiring credits first and record every change | [Double-entry ledger and FEFO](/en/posts/ai-credit-double-entry-ledger-fefo/) |
| Refund only the unused part, and only once | [Partial credit and subscription refunds](/en/posts/credit-partial-refund-subscription-refund-idempotency/) |
| Hold the maximum and charge actual usage | [Hold, settle, and release](/en/posts/ai-credit-metering-hold-settle-reset-concurrency/) |
| Enforce five-hour, weekly, and model limits together | [AI usage limits](/en/posts/ai-usage-limits-five-hour-weekly-model/) |
| Never spend or auto-charge past the amount the user set | [Extra usage cap and auto top-up](/en/posts/ai-credit-extra-usage-cap-auto-topup/) |
| Meet the same criteria on the production database | [Moving from H2 to PostgreSQL](/en/posts/billing-h2-to-postgresql-concurrency-verification/) |

These requirements don't settle everything. I didn't derive the example's prices and limits from real model costs or user data. Borrow the structure and rules if they help, but set the numbers from your own costs and usage. Taxes and multiple currencies are also out of scope.

Before you start building, check these:

- [ ] Can you say in one sentence what the time windows, monthly credits, and purchased credits each limit?
- [ ] When you convert each limit to a full month, can a user actually spend the monthly amount you advertise?
- [ ] Are features that cost the user money off by default, with a cap?
- [ ] Does every policy have a reason next to its value, and has a legal review covered refunds and expiry?
- [ ] Do the criteria cover concurrent requests, boundary times, things that must not happen, and unknown results?
- [ ] Does the first version save the data that postponed features will need?
