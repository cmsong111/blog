---
title: "AI credit payment system requirements and domain boundaries"
description: "Define functional and non-functional requirements, invariants, policy trade-offs, and MVP scope for an AI credit payment system before writing schema or code."
date: 2023-11-16 12:00:00 +0900
tags: [architecture, spring-boot, kotlin, database, concurrency]
alt_url: /posts/ai-payment-system-requirements-analysis-domain-boundaries/
mermaid: true
---

> An AI service that combines monthly subscription credits, one-time top-ups, and real-time LLM token deductions won't fit a standard e-commerce checkout model. Before designing tables or writing code, I fix the system boundaries, functional and non-functional requirements, invariants, and policy trade-offs.

Most production billing failures start as missing requirements, not syntax bugs. If you design tables before deciding whether unused subscription credits expire or roll over, or how to recover held credits when an LLM stream drops, you'll end up rewriting the ledger and state machine mid-project.

This post defines the requirements for an AI credit payment system built on Toss Payments v1 REST API, Spring Boot 3.2, Kotlin, and PostgreSQL 16. I lay out actor boundaries, ten functional requirements (FR-01 to FR-10), six non-functional requirements (NFR-01 to NFR-06), policy trade-offs, and the initial MVP scope.

---

## 1. Why AI credit billing differs from standard e-commerce checkout

In standard e-commerce, the cart total is fixed before checkout. The user authenticates, the backend confirms the charge with the payment gateway (PG), and cancellations refund that order. In an AI service, cash converts into internal **credits** that drain incrementally across thousands of inference calls. Four structural differences force a dedicated model.

| Dimension | Standard e-commerce | AI credit billing |
| :--- | :--- | :--- |
| **Cost certainty** | 100% known before payment | Output tokens unknown until inference finishes |
| **Balance heterogeneity** | Independent per-order refunds | Subscription, top-up, and promo credits coexist with distinct expiry and refund rules |
| **Recurring control** | Mostly one-time purchases | No PG scheduler; the backend must drive billing cycles and retries |
| **Auditability** | Order status transitions | High-frequency burns, expirations, and holds make mutable balance columns unreconcilable |

Two constraints cause the hardest bugs: **unknown upfront cost** and **mixed credit sources**. Output tokens aren't known until streaming finishes, so post-checking a balance lets a user with 100 credits fire five concurrent calls and spend 500. Likewise, updating a single `users.credit_balance` column hides which payment funded which remaining credits, breaking both monthly resets and partial refunds.

---

## 2. Actors and system boundaries

Before listing features, I separate the five participants and draw explicit **trust boundaries**.

```mermaid
flowchart TD
    User["User (Web/App)"] -->|"Checkout & AI Inference"| App["AI App Backend"]
    App -->|"Confirm, Billing, Lookup, Cancel"| PG["Toss Payments PG"]
    PG -.->|"PAYMENT_STATUS_CHANGED"| App
    Scheduler["Distributed Scheduler"] -->|"Recurring, Reconcile, Sweep"| App
    App -->|"Streaming Inference & Tokens"| LLM["LLM Gateway"]
```

The backend never trusts the client-supplied `amount` in redirect parameters; it matches against the server-stored order amount. Incoming PG webhooks arrive over the public internet, so the backend verifies the HMAC signature and timestamp window, then cross-checks state via PG lookup API when needed.

| Participant | Core responsibilities | Out of scope |
| :--- | :--- | :--- |
| **User (Client)** | Payment auth, billing-key consent, AI requests | Setting charge amounts, computing balances |
| **AI App Backend** | Order state machine, PG API, double-entry ledger, FEFO lots, `HOLD/SETTLE/RELEASE` | Storing raw cards (PCI-DSS), running LLM inference |
| **Toss Payments PG** | Auth/confirm/cancel, billing-key charge, webhooks | Recurring billing schedules, internal credit ledgers |
| **Distributed Scheduler** | Recurring charges, reconciliation, orphan `HOLD` sweeps | Unprotected direct PG calls without locks or idempotency |
| **LLM Gateway** | Streaming completions, actual token usage | Payment confirmation, balance checks, refunds |

Every balance change must flow through the backend's ledger and lot service. Schedulers and webhook handlers act only as entry points.

---

## 3. Functional requirements (FR-01 to FR-10)

I break the system into ten functional requirements covering checkout, subscriptions, credit consumption, refunds, and failure recovery.

| ID | Capability | Detailed requirement | Key inputs and rules |
| :---: | :--- | :--- | :--- |
| **FR-01** | One-time top-up | Verify server-stored amount, confirm PG charge, and issue a top-up credit lot | Exact `orderId`/`amount` match; `READY->CONFIRMING->DONE` |
| **FR-02** | Billing-key subscription | Issue `billingKey` from `authKey`, charge automatically each cycle, grant subscription credits | Matching `customerKey`; deterministic per-cycle `orderId` |
| **FR-03** | Plan upgrade | Upgrade active plans via Immediate Reset or Proration billing | Active plan, old/new prices, remaining cycle ratio |
| **FR-04** | Renewal credit reset | Expire unused subscription credits (`HARD_RESET`) or carry over up to a cap (`ROLLOVER_WITH_CAP`) | Subscription lots only (keep top-ups); `CREDIT_EXPIRED` (`EXPIRE` entry) |
| **FR-05** | FEFO consumption | Deduct soonest-expiring lots first; consume non-expiring paid top-ups last | `expires_at ASC NULLS LAST, id ASC` |
| **FR-06** | Full and partial refunds | Allow cancel only up to the unused remaining balance of that payment's lot, then post reversing entry | `cancelAmount <= refundable unused value` |
| **FR-07** | Real-time `HOLD/SETTLE/RELEASE` | Reserve estimated max (`HOLD`), settle actual tokens (`SETTLE`, returning unused diff), or `RELEASE` on error | Unique `requestId`; track excess as `overage` |
| **FR-08** | Orphaned `HOLD` sweep | Detect and release expired `HOLD` records left behind by crashes or dropped streams | `status = HOLDING` AND `expires_at < now()` |
| **FR-09** | Webhook sync | Verify signature, replay window, dedup, and ordering on `PAYMENT_STATUS_CHANGED` | HMAC SHA-256, 5-min window, `(paymentKey, lastTransactionKey)` |
| **FR-10** | Payment reconciliation | Query `GET /v1/payments/orders/{orderId}` for stuck `CONFIRMING`/`UNKNOWN` orders to converge state | Orders stuck past threshold; converge to `DONE`/`FAILED` |

Notice how **FR-04, FR-05, and FR-06** interlock. Renewal resets (FR-04) must touch only subscription lots, while partial refunds (FR-06) must cap cancellation at unused remaining credits—if a user bought 1,000 credits for 10,000 KRW and used 400, the max refund is 6,000 KRW. Tracking every credit as a lot tied to source, expiry, and order ID is mandatory.

---

## 4. Non-functional requirements (NFR-01 to NFR-06) and system invariants

Features don't matter if concurrent requests or timeouts corrupt balances. These six NFRs define verifiable invariants for architecture review and testing.

| ID | Attribute | Requirement | Verifiable invariant / target |
| :---: | :--- | :--- | :--- |
| **NFR-01** | Zero duplicate charges | Double-clicks, timeout retries, and multi-instance batches never double-charge an order or cycle | PG approvals per `orderId` or cycle `<= 1` |
| **NFR-02** | DB pool isolation | Never hold DB transactions or connections during PG HTTP calls or LLM streaming | `0` active DB connections during external I/O; ms-scale DB tx |
| **NFR-03** | Double-entry balance | Record immutable journal entries enforcing debit/credit balance per unit (`KRW`, `CREDIT`) | `SUM(debit) == SUM(credit)` per unit; ledger == active lot sum |
| **NFR-04** | Zero negative balance | Concurrent inference and refunds never drive any lot or balance below zero | `remaining >= 0`, `reserved >= 0`, `available >= 0` |
| **NFR-05** | Reset contention safety | Renewal resets running alongside `HOLD/SETTLE/RELEASE` cause zero discrepancies or deadlocks | Zero invariant violations and zero deadlocks under contention |
| **NFR-06** | Idempotency & auditability | All external events are idempotent; balances reconstruct purely from ledger history | No `UPDATE`/`DELETE` on ledger rows (reversing entries only) |

Calling PG confirm inside `@Transactional` turns a 500 ms gateway slowdown into HikariCP exhaustion that breaks unrelated endpoints. I broke down that failure mode in [HikariCP connection pool sizing and wait-time analysis](/en/posts/hikaricp-connection-pool-sizing/), so NFR-02 enforces splitting DB transactions from network I/O. Similarly, as covered in [transaction isolation levels and MVCC mechanics](/en/posts/transaction-isolation-level-mvcc/), naive read-then-update under `READ COMMITTED` allows overspending; NFR-04 and NFR-05 require consistent row-lock ordering.

---

## 5. Core policy trade-offs and MVP scope boundaries

Two product policy choices shape the billing model: renewal credit handling and mid-cycle upgrades.

### Unused subscription credits at renewal

| Criterion | Hard reset (`HARD_RESET`) | Rollover with cap (`ROLLOVER_WITH_CAP`) | Unlimited rollover (`UNLIMITED_ROLLOVER`) |
| :--- | :--- | :--- | :--- |
| **Behavior** | Expire all unused subscription credits, then grant new | Expire only above `cap`, carry over rest, then grant new | Accumulate indefinitely |
| **Cost predictability** | High (monthly LLM cost capped) | Medium (bounded by `monthly + cap`) | Low (dormant users trigger cost spikes) |
| **User satisfaction** | Low (month-end expiry friction) | High (bounds liability while feeling fair) | Very high |
| **Deferred liability** | Clears monthly via `CREDIT_EXPIRED` (`EXPIRE` entry, breakage) | Bounded within cap | Grows unbounded |
| **When not to use it** | Spiky B2C creative tools | Throwaway prototypes | Paid API-backed AI services with per-token cost |

Unlimited rollover is risky when every token carries real API cost. Because `HARD_RESET` and `ROLLOVER_WITH_CAP` share the exact same ledger and lot tables—differing only by a cap parameter (`0` vs `N`)—keeping the schema policy-agnostic lets product switch strategies without migrations.

### Mid-cycle plan upgrade billing

Example: upgrading from `BASIC` (10,000 KRW / 1,000 credits) to `PRO` (30,000 KRW / 3,000 credits) on day 15 of a 30-day cycle.

| Criterion | Immediate reset billing | Proration billing |
| :--- | :--- | :--- |
| **Charge (15/30 days)** | `30,000 - 5,000` = **25,000 KRW** (or 30,000 KRW if non-credited) | `(30,000 - 10,000) * 15/30` = **10,000 KRW** |
| **Credits & billing date** | Full 3,000 `PRO` credits immediately; next date resets +1 month | Prorated +1,000 credits; keeps original anchor date |
| **Complexity** | Low | High (28–31 day months, rounding, post-upgrade refunds) |
| **When not to use it** | B2B contracts requiring fixed monthly billing dates | Small teams shipping an initial MVP |

For v1, defaulting to **Immediate Reset** behind a calculator interface keeps billing cycles clean while leaving room for proration later.

### Initial MVP scope vs. exclusions

- **In scope**: Single currency (`KRW`), Toss Payments v1 REST API (confirm, billing, lookup, cancel, webhook), double-entry ledger (`KRW`/`CREDIT`), FEFO lots, policy-switched renewal reset, `HOLD/SETTLE/RELEASE` metering, and ShedLock batches.
- **Out of scope**: Tax invoices and VAT split accounting, multi-currency FX settlement, payment widget UI customization, and Kafka streaming pipelines.

Adding multi-currency or Kafka in v1 dilutes focus on the two invariants that actually protect money: zero duplicate charges and zero negative balances. Prove correctness in PostgreSQL first, then extract async pipelines when load requires it.

---

## 6. Production pitfalls to catch during analysis and acceptance criteria

Three operational traps from Toss Payments' specs and LLM workloads must be addressed before writing code.

> **Pitfall 1: Toss Payments does not provide a recurring billing scheduler.**
> A `billingKey` won't charge customers automatically. Your backend must call `POST /v1/billing/{billingKey}` on schedule, using a distributed lock (ShedLock) plus deterministic per-cycle `orderId` and `Idempotency-Key` to prevent multi-instance double charges.
{: .prompt-warning }

> **Pitfall 2: Webhooks are at-least-once, and `transmission-id` isn't an idempotency key.**
> Without `HTTP 2xx`, Toss Payments retries up to 7 times (1m, 4m, 16m, 64m, 256m, 1024m, 4096m) with a fresh `tosspayments-webhook-transmission-id` each time. Out-of-order delivery also happens. Deduplicate on `(paymentKey, lastTransactionKey)`, enforce state guards, and cross-check via `GET /v1/payments/{paymentKey}`.
{: .prompt-warning }

> **Pitfall 3: LLM output tokens are unknown upfront, and streams drop mid-flight.**
> If a client disconnects or the gateway times out before `SETTLE`, held credits stay locked forever. Pair every `HOLD` with an expiration timestamp and orphan sweeper (FR-08), and define overage and mid-stream settlement rules upfront.
{: .prompt-warning }

### Acceptance criteria before architecture design

- [ ] **Duplicate charge guard**: Are `Idempotency-Key` rules and atomic state transitions defined so single-charge retries and multi-instance batches produce at most one PG approval per order or cycle?
- [ ] **Connection isolation**: Do all payment and metering flows keep PG HTTP calls and LLM streaming outside DB transactions?
- [ ] **Ledger and lot invariants**: Are per-unit `SUM(debit) == SUM(credit)` (`KRW`, `CREDIT`) and `remaining_amount >= 0` agreed as automated test gates?
- [ ] **Policy parameters**: Are default renewal reset (`HARD_RESET` vs `ROLLOVER_WITH_CAP`), upgrade billing mode, and partial-refund unused-lot caps documented?
- [ ] **Failure recovery**: Are webhook signature/replay/dedup checks, unresolved payment reconciliation intervals, and orphan `HOLD` sweep intervals all specified?

### References

The official Toss Payments guides below are published in Korean and document the v1 REST API flows referenced in this analysis.

{% linkpreview "https://docs.tosspayments.com/guides/v2/get-started/payment-flow" %}
{% linkpreview "https://docs.tosspayments.com/guides/v2/billing" %}
{% linkpreview "https://docs.tosspayments.com/guides/v2/webhook" %}
