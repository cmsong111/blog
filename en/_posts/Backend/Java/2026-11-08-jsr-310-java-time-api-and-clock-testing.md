---
title: "Designing with JSR-310 java.time and testing with Clock"
description: "Choose between Instant, OffsetDateTime, ZonedDateTime, and LocalDateTime, handle DST and PostgreSQL TIMESTAMPTZ, and inject Clock for deterministic tests."
date: 2026-11-08 09:00:00 +0900
tags: [java, jsr, testing, jpa, postgresql]
alt_url: /posts/jsr-310-java-time-api-and-clock-testing/
mermaid: true
---

> Date and time bugs rarely fail on a local laptop. They surface on servers running in a different time zone, on daylight saving transitions, or right at midnight when a batch job rolls over. This post covers JSR-310 (`java.time`) type selection, DST gaps and overlaps, PostgreSQL `TIMESTAMPTZ` and Jackson alignment, and deterministic unit tests built around `java.time.Clock`.

> All code examples target **Java 21, Spring Boot 3.x, Hibernate 6, PostgreSQL 16, and JUnit 5**.
{: .prompt-info }

## 1. Why JSR-310 replaced Date, Calendar, and SimpleDateFormat

Before Java 8, the standard `java.util.Date`, `Calendar`, and `SimpleDateFormat` APIs caused a steady stream of production bugs that were hard to reproduce locally. The biggest flaw was **mutability**. `Date` stores a mutable `fastTime` field exposed through `setTime(long)`. If an entity or DTO returned a `Date` reference directly, any caller could mutate the timestamp behind the object's back. Defending against that meant copying every field on the way in and on the way out with `new Date(this.createdAt.getTime())`.

The older API also blurred what a value actually meant. Despite its name, `java.util.Date` isn't a calendar date at all—it wraps UTC epoch milliseconds with no time zone attached. Yet calling `toString()` renders the value using the JVM's default time zone, tricking developers into thinking the object carries a zone. On top of that, `java.sql.Date` subclasses `java.util.Date` and throws `UnsupportedOperationException` on time-of-day getters, breaking Liskov substitution. `Calendar` added its own traps, starting with zero-based month numbering where `new GregorianCalendar(2026, 11, 8)` points to December 8 rather than November 8.

Concurrency exposed the sharpest edge of all in `SimpleDateFormat`. Teams routinely hoisted it into a `static final` constant to avoid repeated allocations, unaware that `SimpleDateFormat` mutates an internal `Calendar` field during every `parse()` and `format()` call. Under concurrent load, threads overwrite each other's intermediate fields, throwing `NumberFormatException` or—far worse—silently parsing a completely wrong date and writing corrupted rows to the database.

JSR-310 (`java.time`), led by Joda-Time creator Stephen Colebourne and shipped in Java 8, fixed these flaws at the type level. Every core date and time class in `java.time` is an **immutable value-based object** with `final` fields. Because every field is `final`, instances benefit from safe publication under the [Java Memory Model (JSR-133)](/en/posts/jsr-133-java-memory-model-happens-before/) and can be shared freely across threads without locks or defensive copies. Operations like `plusDays(1)` and `withHour(0)` never mutate the receiver; they return a new instance. `DateTimeFormatter` is also completely immutable and thread-safe, so declaring it as a `static final` constant across an application is both safe and idiomatic.

## 2. Choosing between Instant, OffsetDateTime, ZonedDateTime, and LocalDateTime

JSR-310 goes beyond immutability. It separates **machine time**, **human calendar time**, and **time amounts** into distinct types so the compiler enforces what a timestamp carries and what it omits.

Looking one layer deeper at each class's internal state makes the trade-offs obvious. `Instant` holds only `long seconds` and `int nanos` measured from the UTC epoch `1970-01-01T00:00:00Z`. `LocalDateTime` pairs a `LocalDate` (year, month, day) with a `LocalTime` (hour, minute, second, nanosecond) and stores zero offset or zone information. `OffsetDateTime` attaches a fixed `ZoneOffset` (such as `+09:00`) to a `LocalDateTime`. `ZonedDateTime` goes one step further by combining `LocalDateTime`, `ZoneOffset`, and a geographical `ZoneId` (such as `Asia/Seoul` or `America/New_York`) backed by IANA `ZoneRules`.

```mermaid
flowchart TD
    Start["Pick a java.time type"] --> Q1{"Single point or<br/>time amount?"}
    Q1 -->|"Amount"| QGap{"Exact seconds/nanos<br/>or calendar units?"}
    QGap -->|"Physical time"| Dur["Duration<br/>(timeouts, TTL)"]
    QGap -->|"Calendar units"| Per["Period<br/>(billing cycles, age)"]

    Q1 -->|"Point"| Q2{"Zone-independent<br/>absolute timestamp?"}
    Q2 -->|"Yes"| Inst["Instant<br/>(UTC epoch seconds/nanos)"]
    Q2 -->|"No"| Q3{"Need regional DST<br/>transition rules?"}
    Q3 -->|"Yes"| ZDT["ZonedDateTime<br/>(Local + Offset + ZoneId)"]
    Q3 -->|"No"| Q4{"Need explicit UTC<br/>offset on the wire?"}
    Q4 -->|"Yes (API/DB)"| ODT["OffsetDateTime<br/>(Local + ZoneOffset)"]
    Q4 -->|"No (local date)"| LDT["LocalDate / LocalDateTime"]
```

The table below maps each type's internal state to where it fits—and where it causes trouble.

| Type | Internal state | Best fit in production | Anti-pattern to avoid |
| :--- | :--- | :--- | :--- |
| **`Instant`** | UTC epoch `seconds` + `nanos` | Audit logs (`createdAt`), domain events, cross-service timestamp ordering | Showing raw `Instant` to end users without zone projection, or doing month/year calendar math directly |
| **`LocalDate`** | `year`, `month`, `day` | Birthdays, billing dates, settlement dates, holiday calendars | Representing a cutoff deadline that depends on time of day and zone |
| **`LocalDateTime`** | `LocalDate` + `LocalTime` (no zone) | Future regional schedules stored alongside a `ZoneId` column, single-region UI display | Storing global audit timestamps or exchanging timestamps across services |
| **`OffsetDateTime`** | `LocalDateTime` + `ZoneOffset` (`+09:00`) | REST API ISO-8601 payloads, PostgreSQL `TIMESTAMPTZ` mapping | Computing recurring schedules across daylight saving boundaries |
| **`ZonedDateTime`** | `LocalDateTime` + `ZoneOffset` + `ZoneId` | Global meetings, alarms, and cron-like rules in regions with DST | Storing plain event logs (extra serialization complexity and zone loss in SQL) |
| **`Duration` / `Period`** | `seconds`/`nanos` vs. `years`/`months`/`days` | Timeouts and cache TTLs (`Duration`), subscription renewals (`Period`) | Using `Duration.ofDays(1)` for calendar day arithmetic across DST |

Knowing **when not to use a type** prevents more bugs than memorizing factory methods. Avoid `LocalDateTime` for audit fields like `createdAt` or `paidAt`. Because it carries no offset, the string `2026-11-08T10:00:00` maps to completely different real-world moments depending on whether the host JVM runs in `UTC` or `Asia/Seoul`. Use `Instant` or `OffsetDateTime` whenever you need an unambiguous anchor on the timeline.

Likewise, don't reach for `OffsetDateTime` when regional daylight saving rules matter. An offset like `-05:00` tells you the distance from UTC at one moment, not whether the user lives in `America/New_York` (which observes DST) or `America/Bogota` (which doesn't). Adding three months to an `OffsetDateTime` keeps `-05:00` unchanged, silently landing an hour off in New York. Conversely, don't use `ZonedDateTime` for plain event logs: SQL databases drop the `ZoneId` on insert, and ISO-8601 extensions like `[America/New_York]` aren't understood by many non-Java JSON parsers.

## 3. Duration vs. Period and calendar arithmetic boundaries

Teams also mix up `Duration` and `Period` because both implement `TemporalAmount` and both expose a `ofDays(long)` factory. Under the hood, they model two completely different concepts. `Duration` measures **physical elapsed time** in seconds and nanoseconds, so `Duration.ofDays(1)` is always **exactly 86,400 seconds (24 hours)**. `Period` measures **nominal calendar units** in years, months, and days, so `Period.ofDays(1)` means "the same wall-clock time tomorrow," whether that day spans 23, 24, or 25 physical hours.

That distinction becomes visible on a daylight saving spring-forward day. In `America/New_York` on March 8, 2026, clocks jump from `01:59:59 EST` straight to `03:00:00 EDT`, making the day 23 hours long. Adding `Duration.ofDays(1)` vs. `Period.ofDays(1)` to `09:00` the previous morning produces two different appointment times.

```java
// src/test/java/com/example/time/DurationVsPeriodExample.java
import java.time.Duration;
import java.time.LocalDate;
import java.time.Period;
import java.time.ZoneId;
import java.time.ZonedDateTime;
import java.time.temporal.ChronoUnit;

ZoneId newYork = ZoneId.of("America/New_York");
// 2026-03-07 09:00 EST (-05:00); DST starts at 02:00 the next morning
ZonedDateTime beforeDst = ZonedDateTime.of(2026, 3, 7, 9, 0, 0, 0, newYork);

ZonedDateTime plusDuration = beforeDst.plus(Duration.ofDays(1));
// 2026-03-08T10:00-04:00[America/New_York] -> 24 physical hours later lands at 10:00

ZonedDateTime plusPeriod = beforeDst.plus(Period.ofDays(1));
// 2026-03-08T09:00-04:00[America/New_York] -> same 09:00 wall-clock time (23 physical hours)

// Period.between() trap: getDays() returns only the remainder days, not total days
LocalDate start = LocalDate.of(2026, 1, 1);
LocalDate end = LocalDate.of(2026, 3, 1);
Period periodBetween = Period.between(start, end); // P2M -> getDays() == 0
long totalDays = ChronoUnit.DAYS.between(start, end); // 59
```

Look closely at the `Period.between()` call at the bottom—it's one of the most common `java.time` bugs in billing and reporting code. Calling `Period.between(Jan 1, Mar 1).getDays()` returns `0`, not `59`, because `Period` normalizes the span into `2 months, 0 days` (`P2M`). Whenever you need the total day count between two dates, call `ChronoUnit.DAYS.between(start, end)` instead.

Month-end clamping introduces a similar edge case. Calling `LocalDate.of(2026, 1, 31).plusMonths(1)` clamps to `2026-02-28` because February 31 doesn't exist. If you chain another `.plusMonths(1)` on that result, you get `2026-03-28`, not `2026-03-31`. For monthly billing cycles anchored to the end of the month, compute from the original anchor (`anchorDate.plusMonths(cycleIndex)`) or apply `TemporalAdjusters.lastDayOfMonth()` explicitly so the billing day doesn't drift backward every February.

## 4. Daylight saving time gaps, overlaps, and ZoneRules

If your service only runs for users in `Asia/Seoul`, you won't see offset changes because South Korea doesn't currently observe daylight saving time. The moment you support users in North America or Europe for bookings, notifications, or recurring jobs, you must handle two transition anomalies governed by `ZoneRules` and the IANA `tzdata` database: **gaps** and **overlaps**.

A **gap (spring forward)** happens when local clocks skip an hour. In `America/New_York` on March 8, 2026, `01:59:59-05:00` advances straight to `03:00:00-04:00`, so `02:30` never existed on the wall clock. Passing `2026-03-08T02:30` to `ZonedDateTime.of()` doesn't throw an exception; `java.time` silently pushes the time forward by the gap length (1 hour) to `03:30-04:00`.

An **overlap (fall back)** happens when local clocks repeat an hour. On November 1, 2026 in `America/New_York`, `01:30` occurs twice—first under EDT (`-04:00`) and an hour later under EST (`-05:00`). By default, `ZonedDateTime.of()` resolves an ambiguous local time to the earlier offset (`-04:00`). If your domain needs the second occurrence, call `withLaterOffsetAtOverlap()` explicitly. When validating external API input where an invalid offset-zone pair should fail fast, use `ZonedDateTime.ofStrict()`.

```java
// src/test/java/com/example/time/DstTransitionExample.java
import java.time.LocalDateTime;
import java.time.ZoneId;
import java.time.ZoneOffset;
import java.time.ZonedDateTime;
import java.time.zone.ZoneOffsetTransition;
import java.time.zone.ZoneRules;

ZoneId newYork = ZoneId.of("America/New_York");
ZoneRules rules = newYork.getRules();

// 1. Gap (Spring Forward): 2026-03-08 02:30 doesn't exist -> shifted to 03:30-04:00
LocalDateTime gapLocal = LocalDateTime.of(2026, 3, 8, 2, 30);
ZoneOffsetTransition gapTransition = rules.getTransition(gapLocal);
boolean isGap = gapTransition != null && gapTransition.isGap(); // true
ZonedDateTime resolvedGap = ZonedDateTime.of(gapLocal, newYork);
// 2026-03-08T03:30-04:00[America/New_York]

// 2. Overlap (Fall Back): 2026-11-01 01:30 occurs at both -04:00 and -05:00
LocalDateTime overlapLocal = LocalDateTime.of(2026, 11, 1, 1, 30);
ZonedDateTime earlier = ZonedDateTime.of(overlapLocal, newYork)
        .withEarlierOffsetAtOverlap(); // 2026-11-01T01:30-04:00[America/New_York]
ZonedDateTime later = earlier.withLaterOffsetAtOverlap();
// 2026-11-01T01:30-05:00[America/New_York] (exact 1 hour after earlier)

// 3. Reject mismatched offset/zone pairs with ofStrict()
ZonedDateTime strict = ZonedDateTime.ofStrict(
        overlapLocal, ZoneOffset.ofHours(-5), newYork
);
```

> **Don't eagerly convert future regional appointments into a UTC `Instant` at creation time.** Governments change daylight saving laws, and both OS packages and JDK releases ship updated `tzdata` tables regularly. If a user books a "09:00 `America/New_York` meeting" a year ahead and you freeze it as a UTC `Instant` today, a policy change before the meeting date will shift the wall-clock time to 08:00 or 10:00. Store past facts (events, audit logs) as `Instant`, and store future regional schedules as `LocalDateTime` plus a `ZoneId` string, resolving to `ZonedDateTime` when scheduling or displaying.
{: .prompt-warning }

## 5. Aligning JDBC, JPA, PostgreSQL TIMESTAMPTZ, and Jackson ISO-8601

Even when domain code uses the right `java.time` types, most production timestamp bugs happen at the **boundaries**: between Java, JDBC/JPA, PostgreSQL, and Jackson JSON serialization. If any one of those layers assumes a different time zone, timestamps silently shift by nine hours or lose their client-supplied offset.

In PostgreSQL, the naming of `TIMESTAMP` (`WITHOUT TIME ZONE`) and `TIMESTAMPTZ` (`WITH TIME ZONE`) trips up many engineers. `TIMESTAMPTZ` does **not** store the original offset or `ZoneId`. PostgreSQL converts incoming values to an 8-byte UTC microsecond count (relative to `2000-01-01`) on write, and formats them in the current database session's `TimeZone` on read. The original `+09:00` or `Asia/Seoul` is discarded on insert.

Through JDBC 4.2 and Hibernate 6, you can map `Instant` and `OffsetDateTime` cleanly to `TIMESTAMPTZ`. To prevent host-dependent shifts when binding parameters, pin both the JVM (`-Duser.timezone=UTC`) and Hibernate (`spring.jpa.properties.hibernate.jdbc.time_zone: UTC`) to UTC. This interacts directly with the persistence boundaries covered in [my note on JPA (JSR-338) and JTA (JSR-907) transactions](/en/posts/jsr-338-jpa-and-jsr-907-jta-transactions/). Whenever a domain entity must preserve the original `ZoneId` alongside a future wall-clock time, store `LocalDateTime` and `ZoneId` in two explicit columns instead of expecting `TIMESTAMPTZ` to keep the zone.

On the HTTP boundary, check how Jackson's `jackson-datatype-jsr310` (`JavaTimeModule`) is configured. Spring Boot registers the module automatically and sets `WRITE_DATES_AS_TIMESTAMPS` to `false` so dates serialize as ISO-8601 strings rather than numeric arrays like `[2026, 11, 8, 23, 59, 59]`, but a hand-instantiated `ObjectMapper` still defaults to timestamps unless you disable it. A subtler trap is **`DeserializationFeature.ADJUST_DATES_TO_CONTEXT_TIME_ZONE`**, which defaults to `true`. When enabled, if a client sends `"2026-11-08T23:59:59+09:00"`, Jackson converts it to the context time zone (usually UTC) during deserialization, turning your `OffsetDateTime` or `ZonedDateTime` into `2026-11-08T14:59:59Z` and erasing the caller's offset. If your API needs to preserve the incoming offset, set this flag to `false`. For a broader comparison of Jackson against Jakarta JSON standards, see [my comparison of JSON-B, JSON-P, and Jackson](/en/posts/jsr-367-json-b-jsr-374-json-p-vs-jackson/).

```yaml
# src/main/resources/application.yml
spring:
  jpa:
    properties:
      hibernate:
        jdbc:
          time_zone: UTC
  jackson:
    serialization:
      write-dates-as-timestamps: false
    deserialization:
      # Preserve the client's original offset on OffsetDateTime/ZonedDateTime
      adjust-dates-to-context-time-zone: false
```

```java
// src/main/java/com/example/time/domain/ScheduledEvent.java
package com.example.time.domain;

import jakarta.persistence.Column;
import jakarta.persistence.Entity;
import jakarta.persistence.Id;
import java.time.Instant;
import java.time.LocalDateTime;
import java.time.ZoneId;
import java.time.ZonedDateTime;

@Entity
public class ScheduledEvent {

    @Id
    private Long id;

    // Past fact (creation time): persisted to PostgreSQL TIMESTAMPTZ as UTC instant
    @Column(nullable = false, updatable = false)
    private Instant createdAt;

    // Future schedule: wall-clock time + IANA ZoneId stored separately for tzdata safety
    @Column(nullable = false)
    private LocalDateTime scheduledLocalAt;

    @Column(nullable = false, length = 64)
    private String timeZoneId;

    protected ScheduledEvent() {}

    public ZonedDateTime scheduledZonedDateTime() {
        return ZonedDateTime.of(scheduledLocalAt, ZoneId.of(timeZoneId));
    }
}
```

Separating past facts (`Instant` → `TIMESTAMPTZ`) from future regional schedules (`LocalDateTime` + `timeZoneId`) keeps your stored data accurate across container zone changes and future `tzdata` updates.

## 6. Dependency-injecting Clock for deterministic unit tests

Even with clean types and aligned database settings, calling `Instant.now()` or `LocalDateTime.now()` directly inside a service couples your business logic to the host's system clock and default zone. Testing exact expiration boundaries, midnight cutoffs, or retry windows becomes flaky, and teams end up sprinkling `Thread.sleep()` calls into tests that slow down CI and still fail intermittently.

JSR-310 solves this cleanly with **`java.time.Clock`**, an abstract time source that you inject like any other dependency. Java 17 also introduced the lighter `java.time.InstantSource` interface for code that only needs UTC `Instant` values without a `ZoneId` (and `Clock` implements `InstantSource`). Production wires a system clock; unit tests pass `Clock.fixed()` or `Clock.offset()` and verify time-sensitive branches deterministically in milliseconds.

```mermaid
flowchart TD
    Service["CouponService<br/>(Instant.now(clock))"] --> Clock["java.time.Clock<br/>(injected time source)"]
    Clock -->|"Production bean"| SysClock["Clock.systemUTC()<br/>or Clock.system(ZoneId)"]
    Clock -->|"Boundary unit test"| FixedClock["Clock.fixed(instant, zone)"]
    Clock -->|"Elapsed time test"| OffsetClock["Clock.offset(base, duration)"]
```

In Spring Boot, register a single `Clock` bean in a `@Configuration` class and inject it through constructors wherever current time is needed. One detail that frequently catches teams off guard is Spring Data JPA Auditing: `@CreatedDate` and `@LastModifiedDate` don't automatically read your `Clock` bean—they default to `CurrentDateTimeProvider`. If integration tests need deterministic auditing timestamps too, expose a `DateTimeProvider` bean backed by `Clock` and wire it via `@EnableJpaAuditing(dateTimeProviderRef = "auditingDateTimeProvider")`.

```java
// src/main/java/com/example/time/config/TimeConfig.java
package com.example.time.config;

import java.time.Clock;
import java.time.Instant;
import java.util.Optional;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.data.auditing.DateTimeProvider;
import org.springframework.data.jpa.repository.config.EnableJpaAuditing;

@Configuration
@EnableJpaAuditing(dateTimeProviderRef = "auditingDateTimeProvider")
public class TimeConfig {

    @Bean
    public Clock clock() {
        return Clock.systemUTC();
    }

    @Bean
    public DateTimeProvider auditingDateTimeProvider(Clock clock) {
        return () -> Optional.of(Instant.now(clock));
    }
}
```

Inside `CouponService`, every time lookup passes the injected `Clock` to `Instant.now(clock)`. Writing `!now.isAfter(expiredAt)` also makes the boundary rule—inclusive of the exact expiration instant—explicit to readers.

```java
// src/main/java/com/example/time/service/CouponService.java
package com.example.time.service;

import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import org.springframework.stereotype.Service;

@Service
public class CouponService {

    private final Clock clock;

    public CouponService(Clock clock) {
        this.clock = clock;
    }

    public Instant issueExpiration(Duration validity) {
        return Instant.now(clock).plus(validity);
    }

    public boolean isUsable(Instant expiredAt) {
        Instant now = Instant.now(clock);
        return !now.isAfter(expiredAt);
    }
}
```

With constructor injection, JUnit 5 tests don't need a Spring context at all. You can pin the exact boundary with `Clock.fixed()` and advance relative time with `Clock.offset()` down to the nanosecond.

```java
// src/test/java/com/example/time/service/CouponServiceTest.java
package com.example.time.service;

import static org.assertj.core.api.Assertions.assertThat;

import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.time.ZoneOffset;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;

class CouponServiceTest {

    @Test
    @DisplayName("A coupon remains valid at its exact expiration instant")
    void usableAtExactExpirationInstant() {
        Instant expiredAt = Instant.parse("2026-11-08T14:59:59Z");
        Clock fixedClock = Clock.fixed(expiredAt, ZoneOffset.UTC);
        CouponService couponService = new CouponService(fixedClock);

        assertThat(couponService.isUsable(expiredAt)).isTrue();
    }

    @Test
    @DisplayName("A coupon becomes invalid one second after expiration")
    void expiredOneSecondAfterExpirationInstant() {
        Instant expiredAt = Instant.parse("2026-11-08T14:59:59Z");
        Clock baseClock = Clock.fixed(expiredAt, ZoneOffset.UTC);
        Clock afterOneSecond = Clock.offset(baseClock, Duration.ofSeconds(1));
        CouponService couponService = new CouponService(afterOneSecond);

        assertThat(couponService.isUsable(expiredAt)).isFalse();
    }

    @Test
    @DisplayName("A coupon expires right after its 24-hour validity window")
    void expiresAfterValidityDuration() {
        Clock issuedClock = Clock.fixed(Instant.parse("2026-11-08T00:00:00Z"), ZoneOffset.UTC);
        Instant expiredAt = new CouponService(issuedClock).issueExpiration(Duration.ofHours(24));

        Clock justBeforeExpiry = Clock.offset(issuedClock, Duration.ofHours(24).minusNanos(1));
        Clock justAfterExpiry = Clock.offset(issuedClock, Duration.ofHours(24).plusNanos(1));

        assertThat(new CouponService(justBeforeExpiry).isUsable(expiredAt)).isTrue();
        assertThat(new CouponService(justAfterExpiry).isUsable(expiredAt)).isFalse();
    }
}
```

When a single multi-step test needs to advance time inside one service instance—say, issuing a token, retrying five minutes later, and checking expiry—you can add a small test-only `MutableClock` subclass in `src/test` with an `advance(Duration)` method. Avoid sharing a mutable clock across parallel tests; instantiate a fresh clock per test method, and in `@SpringBootTest` suites override the bean cleanly via `@TestConfiguration` so test state stays isolated.

## 7. Production pitfalls and checklist

JSR-310 (`java.time`) works best when you treat it as a domain modeling tool rather than a drop-in replacement for `Date`. Immutability removes concurrency hazards, distinct types encode whether a value needs a time zone, aligned JDBC and Jackson settings protect system boundaries, and an injected `Clock` turns time-dependent logic into fast, deterministic tests.

Before shipping time-sensitive backend features, run through these five checks:

1. **Pin JVM and Hibernate time zones to UTC**: Pass `-Duser.timezone=UTC` and set `hibernate.jdbc.time_zone: UTC` so identical code behaves the same across developer laptops and production containers.
2. **Separate past timestamps from future regional schedules**: Store past events as `Instant` in PostgreSQL `TIMESTAMPTZ`, and store future regional schedules as `LocalDateTime` plus a `ZoneId` string so `tzdata` updates don't silently move appointments.
3. **Audit Jackson serialization and deserialization flags**: Keep `write-dates-as-timestamps: false` for ISO-8601 output, and disable `adjust-dates-to-context-time-zone` whenever an API must retain the caller's original offset.
4. **Match `Duration` and `Period` to the right math**: Use `Duration` for timeouts and TTLs, `Period` for calendar intervals, and `ChronoUnit.DAYS.between()` for total day counts—and test across a DST transition date if your service handles non-UTC zones.
5. **Move every `now()` call behind `Clock`**: Inject `Clock` (or `InstantSource`) into services instead of calling `now()` directly, and connect a `Clock`-backed `DateTimeProvider` if tests rely on JPA Auditing timestamps.

### References

{% linkpreview "https://docs.oracle.com/en/java/javase/21/docs/api/java.base/java/time/package-summary.html" %}
{% linkpreview "https://jcp.org/en/jsr/detail?id=310" %}
{% linkpreview "https://www.postgresql.org/docs/16/datatype-datetime.html" %}
{% linkpreview "https://docs.spring.io/spring-data/jpa/reference/auditing.html" %}
