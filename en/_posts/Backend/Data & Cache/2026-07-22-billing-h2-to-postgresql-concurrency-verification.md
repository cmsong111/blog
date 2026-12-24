---
title: "Verifying billing concurrency when moving from H2 to PostgreSQL"
description: "How far can you trust tests that pass on H2? I ran the same billing tests on PostgreSQL 17, started three servers at once, and broke the code on purpose."
date: 2026-07-22 12:00:00 +0900
tags: [spring-boot, kotlin, postgresql, testing, concurrency]
alt_url: /posts/billing-h2-to-postgresql-concurrency-verification/
mermaid: true
redirect_from:
  - /posts/ai-payment-system-qa-concurrency-failure-verification/
---

> The billing tests that passed on H2 also passed on PostgreSQL. But when I started three servers against an empty PostgreSQL database, two failed to boot. A test that raced cancellation against renewal had also been checking only one of the two orders. This post separates what changing the database caught from what testing the tests caught.

> I compared H2 2.4.240 and PostgreSQL 17 on Java 21, Kotlin 2.3.21, Spring Boot 4.1.4, and Flyway 12.4. Every payment response came from a fake server built with MockWebServer; I didn't test against the real Toss Payments API. The concurrency results come from one PC. The code is excerpted, with imports and some comments omitted. Comments, messages, test names, and test output labels are translated from Korean.
{: .prompt-info }

## 1. What H2 tests can and can't answer

H2 starts in memory, so you can run tests without Docker. With `MODE=PostgreSQL`, it also accepts syntax such as `ON CONFLICT DO NOTHING`. This example started on H2 too.

That mode doesn't make H2 behave like PostgreSQL, though. H2's documentation says it covers only a small subset of the differences between databases. Even the position of `NULL` in a sort is a separate option, `DEFAULT_NULL_ORDERING`. The example leaves that option off and writes `NULLS LAST` in the query where order matters.

{% linkpreview "https://www.h2database.com/html/features.html" %}

When I ran the full test suite on both databases, neither had a failure. The output differed only in values that change from run to run: elapsed time, the order in which races finished, and success counts per task. The H2 tests weren't useless. As section 6 shows, they do catch broken business rules and missing locks.

They still missed things. Splitting up the questions shows why.

| Question | H2 | PostgreSQL | Why neither is enough |
| :--- | :---: | :---: | :--- |
| Are rules such as proration and earliest-expiry-first spending correct? | Yes | Yes | |
| Does the account lock stop concurrent requests? | Yes, in this example | Needed | Also check that the test fails without the lock |
| Is `TRUNCATE` blocked on the ledger? | No | Needed | |
| Can several servers start against an empty database? | No | Needed | Takes several processes, not an integration test |
| Did the test go through both orders? | Unknown | Unknown | The problem is the test, not the database |

You can't reproduce the fourth case with in-memory H2 at all. A `jdbc:h2:mem:` database is reachable only from within one JVM. Each server gets its own empty database, so their migrations never collide. The last question doesn't go away with any database. Most of this post is about the bottom three rows.

## 2. Running the same tests on two databases

A separate PostgreSQL test suite tends to drift away from the H2 one. So I kept the test classes as they were and added a Gradle task that changes only the profile.

```kotlin
// build.gradle.kts
testRuntimeOnly("org.testcontainers:testcontainers-postgresql") // inside the dependencies block

tasks.register<Test>("postgresTest") {
	description = "Runs the same tests as test on a PostgreSQL started by Docker."
	group = "verification"
	testClassesDirs = sourceSets.test.get().output.classesDirs
	classpath = sourceSets.test.get().runtimeClasspath
	systemProperty("spring.profiles.active", "postgres")
	systemProperty("expected.db", "PostgreSQL")
	// The container is removed when the test JVM exits, so don't start the cleanup container (Ryuk).
	environment("TESTCONTAINERS_RYUK_DISABLED", "true")
	outputs.upToDateWhen { false }
}
```

`./gradlew test` runs on H2, and `./gradlew postgresTest` runs on a PostgreSQL started by Docker. Files in the `config` folder of the test resources override the connection URL.

```properties
# src/test/resources/config/application.properties
test.db-name=billing
spring.datasource.url=jdbc:h2:mem:${test.db-name};MODE=PostgreSQL;DB_CLOSE_DELAY=-1
```

```properties
# src/test/resources/config/application-postgres.properties
spring.datasource.url=jdbc:tc:postgresql:17-alpine:///${test.db-name}
spring.datasource.username=test
spring.datasource.password=test
```

With a URL that starts with `jdbc:tc:`, the Testcontainers JDBC driver starts a container and connects to it. The test code declares no container, so the same classes work for H2. Tests that move the clock change `test.db-name` to get a separate database. If your project uses only PostgreSQL, declaring the container in code with [`@ServiceConnection`](/en/posts/testcontainers-service-connection/) is easier to work with.

{% linkpreview "https://java.testcontainers.org/modules/databases/jdbc/" %}

> With Ryuk, the cleanup container, turned off, a PostgreSQL container can be left behind if the test JVM is killed. Leave it on unless your CI discards the whole environment after each run.
{: .prompt-warning }

Switching by profile has one trap. If the profile isn't passed through, `postgresTest` quietly runs on H2 and everything passes. So there's also a test for which database it's connected to. It reads the expected value from `expected.db`, which the Gradle task passes in, and not from the profile. If the profile decided it, a missing profile would change the expected value to H2 as well.

```kotlin
// DatabaseTest.kt
private val product by lazy { dataSource.connection.use { it.metaData.databaseProductName } }

@Test
fun `runs on the expected database`() {
    assertEquals(System.getProperty("expected.db") ?: "H2", product)
}
```

When I deleted the `spring.profiles.active` line in a copy of the project, `postgresTest` failed with `expected: <PostgreSQL> but was: <H2>`.

## 3. A different ledger trigger for each database

Both databases use the same SQL for the tables. Among the SQL files, only the trigger that blocks changes to the ledger differs. PostgreSQL calls a PL/pgSQL function, while H2 calls a class that implements a Java interface. The `connection-init-sql` that sets the 10-second lock timeout also needs different syntax, so each profile has its own.

```properties
# application.properties
spring.flyway.locations=classpath:db/migration,classpath:db/vendor/{vendor}
```

Spring Boot replaces `{vendor}` with `h2` or `postgresql`. Shared files go in `db/migration`, and each folder under `db/vendor` holds its trigger file with the same version number. Either way, the order is `V1`, `V1_1`, `V2`. I ran the simultaneous-start and existing-database experiments in this post when `V2` was the latest. A later `V3` adds two columns.

```sql
-- db/vendor/h2/V1_1__ledger_triggers.sql (one of two tables shown)
CREATE TRIGGER IF NOT EXISTS trg_ledger_lines_immutable BEFORE UPDATE, DELETE ON ledger_lines
    FOR EACH ROW CALL 'com.namju.billing.ledger.ImmutableLedgerTrigger';
```

```sql
-- db/vendor/postgresql/V1_1__ledger_triggers.sql (one of two tables shown)
CREATE OR REPLACE FUNCTION reject_ledger_change() RETURNS trigger LANGUAGE plpgsql AS
'BEGIN RAISE EXCEPTION ''The ledger is append-only. Post a reversing entry to correct it.''; END;';

CREATE OR REPLACE TRIGGER trg_ledger_lines_immutable BEFORE UPDATE OR DELETE OR TRUNCATE ON ledger_lines
    FOR EACH STATEMENT EXECUTE FUNCTION reject_ledger_change();
```

The names and error messages match, but the protection doesn't. The H2 trigger blocks `UPDATE` and `DELETE` row by row. The PostgreSQL one works per statement and also blocks `TRUNCATE`. A passing H2 test says nothing about the PostgreSQL function, because that SQL never runs on H2.

So one test runs only on PostgreSQL. It tries `UPDATE`, `DELETE`, and `TRUNCATE` on both ledger tables and checks that all six statements fail with the `append-only` message. On H2, `assumeTrue` skips it. The report shows it as skipped rather than passed, so you can see it wasn't checked. I explain what the trigger does for the ledger in [the post on the double-entry credit ledger](/en/posts/ai-credit-double-entry-ledger-fefo/).

The H2 trigger has a hidden cost. The class that implements `org.h2.api.Trigger` lives in production code, so H2 can't become a test-only dependency. I accepted that because local runs use H2 as well. If yours don't, there's less reason to keep this split.

## 4. Verifying the migrations

### Three servers starting against an empty database

At first there was no Flyway. Each server ran a script full of `CREATE TABLE IF NOT EXISTS` at startup. It skips tables that already exist, so it looks safe to run repeatedly. The H2 tests and a single server had no trouble with it.

Three server processes connecting to an empty PostgreSQL at the same time gave a different result.

| Setup | Runs | Result |
| :--- | ---: | :--- |
| `CREATE ... IF NOT EXISTS` script | 2 | One server started and two failed, each time |
| Flyway | 3 | All three started, each time |

The failed servers logged these errors:

```text
ERROR: duplicate key value violates unique constraint "pg_class_relname_nsp_index"
ERROR: duplicate key value violates unique constraint "pg_type_typname_nsp_index"
```

Those aren't constraints from the example. They're indexes on the system catalogs where PostgreSQL keeps table and type names. From the errors, my reading is that both sessions decided the table didn't exist and then tried to register the same name. `IF NOT EXISTS` skips a table that's already there, but it didn't prevent the race between checking and creating. It's the same shape as application code that checks for a row and then inserts it.

Flyway coordinates migrations across nodes with a database lock. While one server applies them, the others wait. When their turn comes, they check the history and skip versions that are already applied.

```mermaid
sequenceDiagram
    participant A as Server A
    participant DB as PostgreSQL
    participant B as Server B
    A->>DB: Take migration lock
    B->>DB: Request lock (waits)
    A->>DB: Apply V1
    A->>DB: Release lock
    DB-->>B: Lock acquired
    B->>DB: Check history
    Note over B: Skips V1
    Note over A,B: Same for each version
```

By default, Flyway takes the lock and rechecks the history for each version, so different servers may apply different versions.

The wait is limited. By default Flyway [retries 50 times, one second apart](https://documentation.red-gate.com/fd/flyway-lock-retry-count-setting-277579009.html), so if one migration takes longer, the waiting servers can fail to start. Raise `spring.flyway.lock-retry-count` or run migrations as a separate step before deployment.

{% linkpreview "https://documentation.red-gate.com/fd/frequently-asked-questions-277579363.html" %}

Pointing the tests at PostgreSQL wouldn't have exposed this defect. Integration tests usually start one application context at a time. You have to start several processes, the way a deployment does. Once you adopt Flyway, don't keep `schema.sql` next to it. Spring Boot's documentation also advises against mixing the two.

{% linkpreview "https://docs.spring.io/spring-boot/4.1/how-to/data-initialization.html" %}

### Moving a database that already has data

A database created without Flyway has no history table. Flyway can't tell what's already been applied, so you have to tell it which version to treat as done.

```properties
# application.properties
spring.flyway.baseline-on-migrate=true
spring.flyway.baseline-version=1.1
```

If a schema isn't empty and has no history table, Flyway marks it as complete through 1.1 and applies migrations from `V2`. For an empty database, it skips the baseline and starts from `V1`. If the existing schema really matches 1.1, one configuration takes new and existing databases to the same final schema. Flyway only records the baseline; it doesn't compare the structure.

To check this, I processed one AI request with the previous server version (Spring Boot 3.2), then started three new servers (4.1) against that database at once. All three started. The one hold, four ledger lines, and balance of 99 were unchanged. The Flyway history read `1.1 Baseline → 2 phase2`.

`V2` replaces the plan name on each subscription with a plan version ID, so checking that the rows survived isn't enough. An automated test takes a database at version 1.1 and inserts a PRO subscription with a scheduled change to BASIC. It drops the history table and migrates. Then it checks that both plans point to the right versions and that the billing interval and cycle are correct. This test runs on both databases too.

> `baseline-on-migrate` removes the safety net that keeps Flyway from migrating the wrong database. Flyway's documentation warns about configuration mistakes for this reason. Once all your existing databases have moved, it's safer to turn it off.
{: .prompt-warning }

{% linkpreview "https://documentation.red-gate.com/flyway/reference/configuration/flyway-namespace/flyway-baseline-on-migrate-setting" %}

Some things remain unchecked. The database held almost no data, so I can't say how long this takes on large tables. `V2` also drops columns the old version reads, so it won't work for a deployment that runs old and new servers side by side. That calls for splitting the change with [the expand-contract pattern](/en/posts/flyway-expand-contract-zero-downtime-migration/).

## 5. Mixing different operations to look for deadlocks

Concurrency tests written per feature usually race only one or two operations. Deadlocks happen when transactions lock several rows in different orders. That can happen within a single operation, but mismatched orders are easier to miss across features. PostgreSQL's documentation makes the same point about prevention: acquire locks in a consistent order everywhere. The order I chose for this example is in [Designing the ERD, states, and lock order](/en/posts/ai-billing-erd-state-transitions-lock-order/).

{% linkpreview "https://www.postgresql.org/docs/17/explicit-locking.html" %}

So I wrote a test that runs 13 tasks at once for a single user. It mixes AI usage, top-ups, refunds, the renewal batch, plan changes and cancellations, auto top-up, card changes, and expiry cleanup. After each round, the clock moves forward one to seven days to trigger the next renewals and expirations. This repeats 40 times.

```kotlin
// MixedWorkloadTest.kt
repeat(40) {
    val results = race(*tasks.map { (_, task) -> { task(); Unit } }.toTypedArray())
    results.forEachIndexed { i, result ->
        val e = result.exceptionOrNull()
        if (e == null) done += tasks[i].first
        else assertTrue(
            e is UsageRejectedException || e is SubscriptionConflictException || e is SubscriptionNotFoundException ||
                e is RefundRejectedException || e is IllegalHoldStateException,
            "${tasks[i].first}: ${e.stackTraceToString()}",
        )
    }
    assertLedgerMatchesLots(user)
    advance(Duration.ofDays(Random.nextLong(1, 8)))
}
```

`race` gathers all the tasks at a `CyclicBarrier`, releases them together, and waits up to 60 seconds for each result. Two parts of the check matter most:

- **It lists the exceptions it allows.** Only rejections from business rules pass, such as reaching a limit or finding the subscription already canceled. Deadlocks and lock timeouts aren't on the list, so a task that throws one fails the test. If you ignore every exception, the test passes even when it deadlocks.
- **It counts the tasks that succeeded.** The ledger also balances when every request is rejected. You can only claim there was load if each task succeeded at least once. I exempted subscription refunds, because they're allowed only when no credits have been used.

This is the output on PostgreSQL 17:

```text
Successful tasks: {buy=40, refund=12, renew=80, subscription=37, auto-topup=40, refund-subscription=1, sweep=40, settle=36, use=71, card=28}
```

No task failed with a deadlock, and PostgreSQL's own deadlock count was 0. The ledger balance matched the total of the credit lots after every round. At the end, the number of paid orders in the database matched the approvals on the fake server, and no order was left with an unknown result. On H2, tasks failed only with allowed rejections, and the ledger and payment counts matched.

**This doesn't prove that deadlocks can't happen.** It means 40 rounds on one PC didn't hit one. The test also has a blind spot. The renewal batch's charges and the hold cleanup only log exceptions, so that one failure doesn't stop the rest. A deadlock inside them never reaches the check above. So on PostgreSQL the test also compares `pg_stat_database.deadlocks` before and after. I first made two transactions wait on each other's locks and confirmed that the counter went up by 1. H2 has no such statistic, so the check is skipped there. Lock timeouts don't show up in this counter, so check the log for those.

I didn't mix in lost responses from the payment provider. The random choices don't use a fixed seed either, so a failure couldn't be replayed in the same order.

## 6. Testing the tests by breaking the code

When a test passes, the code may be right, or the test may not be checking anything. To tell them apart, I put defects into a copy of the project and watched whether the related tests failed. One removed the weekly limit check, for example, and another renewed at the latest plan price. I added 12 defects in three batches and checked that the related test failed for each one. All 12 were caught. I ran these on H2, and repeated only the account lock defect, described next, on PostgreSQL.

### Without the lock, balances still don't go negative

The most instructive defect was deleting `FOR UPDATE` from the account row query. One defect made two tests fail in different ways, and the results were the same on both databases.

| Test | With the lock | Without the lock |
| :--- | :--- | :--- |
| 20 concurrent charges of 100 against 1,800 credits | 18 succeed, 2 short of credits | Only 8 succeed, 1,000 left over |
| 2 concurrent holds of 60 against a five-hour limit of 100 | 1 succeeds, 1 rejected | **Both succeed, exceeding the limit** |

The 8 is from this run and can vary. For the charges, `CHECK (remaining_amount >= 0)` prevented overspending. Instead, requests failed on the constraint even though credits remained. The limit is a sum over several hold rows, so a constraint like that couldn't stop it, and usage really did go over. The details are in the posts on [the ledger](/en/posts/ai-credit-double-entry-ledger-fefo/) and [usage limits](/en/posts/ai-usage-limits-five-hour-weekly-model/). The usage limits post also covers why this lock alone isn't enough if you raise the isolation level to Repeatable Read.

What matters here is the assertions. These are from the concurrent charge test:

```kotlin
// C06toC09LedgerTest.kt (some assertions from the concurrent charge test)
assertEquals(18, success)
assertEquals(2, insufficient)
// ... omitted: compare the order of charges against expiry
assertEquals(0, ledger.available(user))
assertLedgerMatchesLots(user)
```

If the test had stopped at "the balance isn't negative," it would have passed without the lock. It caught the defect because it checks exactly how many requests should succeed. Assert that the right things happened, as well as that nothing bad did.

### A race test that only checked one order

While preparing the defects, I also found a weakness in a test. It runs a cancellation and the renewal batch at the same time on a subscription that's due. All 15 rounds passed, but when I counted the outcomes, **the cancellation had finished first in all 15.** The test had never covered a renewal charge that started first.

Even if two tasks start together, the one with less to do can win almost every time. I delayed the cancellation by another 2 ms each round so that both orders would occur.

```kotlin
// SubscriptionLifecycleTest.kt
repeat(15) { round ->
    // ... omitted: create a subscription and move the clock one month ahead
    // Delay the cancellation a little more each round so that both orders occur.
    val (cancel, _) = race({ Thread.sleep(round * 2L); lifecycle.cancel(user).status.name }, { billing.runDueCharges().toString() })
    val charged = FakeTossServer.approvals.count { order -> order.startsWith("sub-${sub.id}-c2-") }
    val after = subscriptions.find(sub.id)
    outcomes += "${after.status}(charged=$charged)"
    // Cancel first: no charge. Charge first: runs through the renewed cycle, or the cancellation is rejected.
    if (after.status == SubscriptionStatus.CANCELED) assertEquals(0, charged)
    else {
        assertEquals(1, charged)
        assertEquals(2, after.currentCycle)
        assertEquals(cancel.isSuccess, after.cancelAtPeriodEnd)
    }
    assertLedgerMatchesLots(user)
}
```

After the change, the cancellation came first 5 times and the renewal 10 times on H2. On PostgreSQL it was 11 and 4. No canceled subscription was charged in either order. I also fixed the charge count, which had included subscriptions left over from other tests. The rules for each order are in [the post on renewal and cancellation](/en/posts/billing-key-subscription-renewal-retry-cancel/).

The test still has a weakness. A delay works differently on each machine, and the test only prints the split. If a faster CI server pushes everything to one side again, it still passes. It would be stronger to assert that both outcomes occurred at least once, or to start one side only after the other holds the lock.

I fixed another test where equal hold and settlement amounts hid a defect. With a defect that settles at the current price instead of the original one, the result was still 60, because settlement can't exceed the hold. Once I raised the hold to 100, the defect computed 120 and was capped at 100, which still differed from the correct 60. When code has a cap, choose inputs whose correct result is below it.

## 7. When to keep H2

I didn't remove the H2 tests from this project. They run without Docker, which makes them handy for frequent checks during development. But **passing on H2 isn't the bar for deployment.**

| Situation | Choice |
| :--- | :--- |
| Checking business rules quickly during development | H2 |
| Changing locks, constraints, triggers, or migrations | Run the same tests on PostgreSQL |
| Before a deployment | Full PostgreSQL tests, plus several servers starting at once |
| PostgreSQL-only features keep adding per-database files | Drop H2 and use only PostgreSQL |

If you can use Docker from day one and you've already chosen PostgreSQL, there's little reason to add H2. Supporting both limits you to the SQL they share, and you write every trigger twice.

I didn't generate production-scale load from several machines or migrate a large data set. These results don't tell you about production performance or how other databases behave.

Before you move off H2, check the following:

- [ ] Is there a test that confirms you're on PostgreSQL even if the profile setting goes missing?
- [ ] Have you started several servers at once against both an empty database and one with data?
- [ ] Does your concurrency test fail on every exception you didn't allow, and do you check errors that are only logged?
- [ ] Do you assert how many requests should succeed?
- [ ] Do the tests fail when you remove the lock?
- [ ] Did both orders actually occur in your race tests?
