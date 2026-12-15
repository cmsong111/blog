---
title: "JSR-310 java.time 불변 날짜·시간 설계와 Clock 기반 테스트 전략"
description: "JSR-310 java.time의 불변 설계, Instant·OffsetDateTime·ZonedDateTime 선택 기준, DST 함정, PostgreSQL TIMESTAMPTZ·Jackson 정합성, Clock 주입 테스트를 정리합니다."
date: 2026-11-08 09:00:00 +0900
tags: [java, jsr, testing, jpa, postgresql]
alt_url: /en/posts/jsr-310-java-time-api-and-clock-testing/
mermaid: true
---

> 날짜·시간 버그는 로컬 환경에서는 드러나지 않다가 타임존이 다른 운영 서버, 서머타임 전환일, 자정 경계 배치에서 한꺼번에 터집니다. JSR-310(`java.time`)의 불변 설계와 타입 선택 기준, DST·DB·Jackson 경계 함정, `java.time.Clock` 기반 테스트 전략을 정리합니다.

> 본 문서는 **Java 21, Spring Boot 3.x, Hibernate 6, PostgreSQL 16, JUnit 5** 환경을 기준으로 작성되었습니다.
{: .prompt-info }

## 1. 기존 Date·Calendar의 구조적 한계와 JSR-310 불변 설계

Java 8 이전의 `java.util.Date`, `Calendar`, `SimpleDateFormat`은 실무 장애의 단골 원인이었습니다. 첫째는 **가변성(Mutability)**입니다. `Date`는 `setTime(long)`으로 내부 상태를 바꿀 수 있어, 엔티티나 DTO에서 그대로 반환하면 호출부가 원본 시각을 변조할 수 있었습니다. 매번 `new Date(createdAt.getTime())`으로 방어적 복사를 해야 했습니다.

둘째는 **설계의 모호함**입니다. `Date`는 달력 날짜가 아니라 타임존 없는 UTC Epoch 밀리초 래퍼인데, `toString()`은 JVM 기본 타임존으로 출력해 혼동을 줍니다. `java.sql.Date`는 `java.util.Date`를 상속하고 시·분·초 메서드를 예외로 막아 리스코프 치환 원칙을 깼으며, `Calendar`는 월이 `0`부터 시작해 `new GregorianCalendar(2026, 11, 8)`이 12월 8일이 됩니다.

셋째는 **스레드 비안전성**입니다. `SimpleDateFormat`을 `static final`로 공유하면 내부의 가변 `Calendar`를 여러 스레드가 동시에 덮어써 `NumberFormatException`이 나거나 엉뚱한 날짜가 조용히 파싱됩니다.

이를 해결하기 위해 Stephen Colebourne이 주도해 Java 8에 표준화한 스펙이 **JSR-310(`java.time`)**입니다. 모든 핵심 타입을 `final` 필드로 구성된 **불변 값 객체**로 설계해 [Java Memory Model(JSR-133)](/posts/jsr-133-java-memory-model-happens-before/)의 안전 발행을 보장받습니다. 연산 메서드는 항상 새 인스턴스를 반환하며, `DateTimeFormatter`도 완전한 스레드 안전 객체라 `static final` 상수로 재사용할 수 있습니다.

## 2. Instant, OffsetDateTime, ZonedDateTime, LocalDateTime 선택 기준

JSR-310은 **기계 시간**, **사람의 달력 시간**, **시간 간격**을 타입으로 분리합니다. 내부 필드를 보면 차이가 분명합니다. `Instant`는 UTC Epoch 기준 `long seconds`와 `int nanos`만 보관합니다. `LocalDateTime`은 `LocalDate`와 `LocalTime`의 조합일 뿐 타임존 정보가 전혀 없습니다. `OffsetDateTime`은 여기에 고정 시차(`ZoneOffset`, 예: `+09:00`)를 더하고, `ZonedDateTime`은 지역 식별자(`ZoneId`, 예: `Asia/Seoul`)와 IANA `ZoneRules`까지 포함합니다.

```mermaid
flowchart TD
    Start["날짜/시간 타입 선택"] --> Q1{"단일 시점인가,<br/>시간 간격인가?"}
    Q1 -->|"시간 간격"| QGap{"초/나노초 물리 시간 vs<br/>연/월/일 달력 간격"}
    QGap -->|"물리 시간"| Dur["Duration<br/>(타임아웃, TTL)"]
    QGap -->|"달력 간격"| Per["Period<br/>(구독 주기, 나이)"]

    Q1 -->|"단일 시점"| Q2{"타임존 무관한<br/>절대 타임스탬프?"}
    Q2 -->|"예"| Inst["Instant<br/>(UTC Epoch 초/나노초)"]
    Q2 -->|"아니오"| Q3{"지역 DST 규칙까지<br/>계산해야 하는가?"}
    Q3 -->|"예"| ZDT["ZonedDateTime<br/>(Local + Offset + ZoneId)"]
    Q3 -->|"아니오"| Q4{"명시적 오프셋 전달이<br/>필요한가?"}
    Q4 -->|"예 (API/DB)"| ODT["OffsetDateTime<br/>(Local + ZoneOffset)"]
    Q4 -->|"아니오 (생일/로컬)"| LDT["LocalDate / LocalDateTime"]
```

실무 핵심 6개 타입의 선택 기준과 피해야 할 패턴은 다음과 같습니다.

| 타입 | 내부 상태 | 적합한 실무 용도 | 피해야 할 안티패턴 |
| :--- | :--- | :--- | :--- |
| **`Instant`** | UTC `seconds` + `nanos` | 감사 로그(`createdAt`), 이벤트 시각, 분산 타임스탬프 비교 | 변환 없이 UI 노출, 월·년 단위 달력 연산 시도 |
| **`LocalDate`** | `year`, `month`, `day` | 생년월일, 결제 기준일, 정산 일자 | 시각·타임존이 필요한 마감 경계 표현 |
| **`LocalDateTime`** | `LocalDate` + `LocalTime` | `ZoneId`와 분리 저장하는 미래 예약, 단일 리전 표시 | 글로벌 감사 시각 저장, 서버 간 타임스탬프 교환 |
| **`OffsetDateTime`** | `LocalDateTime` + `ZoneOffset` | REST API ISO-8601 페이로드, PostgreSQL `TIMESTAMPTZ` | DST 지역의 미래 반복 일정 계산 |
| **`ZonedDateTime`** | `LocalDateTime` + `Offset` + `ZoneId` | 서머타임이 있는 글로벌 예약·알람·스케줄 | 단순 로그 저장(DB·JSON 경계에서 `ZoneId` 유실) |
| **`Duration` / `Period`** | `seconds`/`nanos` vs `years`/`months`/`days` | 타임아웃·TTL(`Duration`), 구독 주기(`Period`) | DST 전환일 날짜 가감에 `Duration.ofDays(1)` 사용 |

**언제 쓰지 말아야 하는가**를 먼저 정해 두면 버그가 크게 줄어듭니다. `LocalDateTime`은 타임존이 없으므로 JVM 타임존이 다른 서버 간에 같은 문자열이 서로 다른 절대 시점을 가리킵니다. 감사 로그나 결제 완료 시각에는 `Instant`나 `OffsetDateTime`을 써야 합니다. 반대로 `OffsetDateTime`은 고정 시차(`-05:00`)만 알 뿐 `America/New_York`(DST 적용)과 `America/Bogota`(미적용)를 구분하지 못하므로 미래 일정 연산에 적합하지 않습니다.

## 3. Duration과 Period의 차이와 시간 연산 경계

`Duration`과 `Period`는 모두 `TemporalAmount`를 구현하지만 기준이 다릅니다. `Duration`은 물리적 경과 시간(초·나노초)으로, `Duration.ofDays(1)`은 항상 **정확히 86,400초(24시간)**입니다. `Period`는 달력 단위로, `Period.ofDays(1)`은 서머타임으로 하루가 23시간이든 25시간이든 **"내일 같은 벽시계 시각"**을 의미합니다.

미국 동부(`America/New_York`)에서 서머타임이 시작되어 하루가 23시간이 되는 2026년 3월 8일을 걸쳐 연산해 보면 차이가 바로 드러납니다.

```java
// src/test/java/com/example/time/DurationVsPeriodExample.java
import java.time.Duration;
import java.time.LocalDate;
import java.time.Period;
import java.time.ZoneId;
import java.time.ZonedDateTime;
import java.time.temporal.ChronoUnit;

ZoneId newYork = ZoneId.of("America/New_York");
// 2026-03-07 09:00 EST (-05:00), 다음 날 새벽 2시에 서머타임 시작
ZonedDateTime beforeDst = ZonedDateTime.of(2026, 3, 7, 9, 0, 0, 0, newYork);

ZonedDateTime plusDuration = beforeDst.plus(Duration.ofDays(1));
// 2026-03-08T10:00-04:00[America/New_York] -> 물리 24시간 경과로 10:00

ZonedDateTime plusPeriod = beforeDst.plus(Period.ofDays(1));
// 2026-03-08T09:00-04:00[America/New_York] -> 달력상 다음 날 09:00 유지 (물리 23시간)

// Period.between() 함정: getDays()는 총 일수가 아니라 '월 단위 나머지 일수' 반환
LocalDate start = LocalDate.of(2026, 1, 1);
LocalDate end = LocalDate.of(2026, 3, 1);
Period periodBetween = Period.between(start, end); // P2M -> getDays() == 0
long totalDays = ChronoUnit.DAYS.between(start, end); // 59
```

`Period.between(start, end).getDays()`는 두 날짜의 총 일수(`59`)가 아니라 `P2M`의 나머지 일수인 `0`을 반환합니다. 총 경과 일수는 반드시 `ChronoUnit.DAYS.between()`으로 계산해야 합니다. 또한 `LocalDate.of(2026, 1, 31).plusMonths(1)`은 `2026-02-28`로 보정되며, 여기서 다시 `plusMonths(1)`을 연쇄 호출하면 `2026-03-28`이 됩니다. 말일 기준 정기 결제는 기준일에서 `plusMonths(cycleCount)`를 계산하거나 `TemporalAdjusters.lastDayOfMonth()`를 명시해야 합니다.

## 4. 서머타임(DST) Gap·Overlap 함정과 ZoneRules 처리

한국(`Asia/Seoul`)은 서머타임을 시행하지 않지만, 북미·유럽 사용자를 지원하는 순간 `ZoneRules`와 IANA `tzdata`가 만드는 **Gap**과 **Overlap**을 처리해야 합니다.

봄철 **Gap(Spring Forward)**에서는 시계가 1시간 건너뜁니다. 2026년 3월 8일 `America/New_York`에서 `02:30`은 존재하지 않으며, `ZonedDateTime.of()`는 예외 없이 Gap 길이만큼 밀어 `03:30-04:00`을 반환합니다. 가을철 **Overlap(Fall Back)**에서는 같은 시각이 두 번 나타납니다. 2026년 11월 1일 `01:30`은 `-04:00`(EDT)과 `-05:00`(EST)으로 두 번 지나가며, 기본값은 앞선 오프셋(`-04:00`)입니다. 두 번째 시각은 `withLaterOffsetAtOverlap()`으로 지정하고, 잘못된 오프셋 입력을 거부해야 할 때는 `ZonedDateTime.ofStrict()`를 사용합니다.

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

// 1. Gap (Spring Forward): 2026-03-08 02:30 미존재 -> 03:30-04:00으로 이동
LocalDateTime gapLocal = LocalDateTime.of(2026, 3, 8, 2, 30);
ZoneOffsetTransition gapTransition = rules.getTransition(gapLocal);
boolean isGap = gapTransition != null && gapTransition.isGap(); // true
ZonedDateTime resolvedGap = ZonedDateTime.of(gapLocal, newYork);

// 2. Overlap (Fall Back): 2026-11-01 01:30은 -04:00과 -05:00 두 번 존재
LocalDateTime overlapLocal = LocalDateTime.of(2026, 11, 1, 1, 30);
ZonedDateTime earlier = ZonedDateTime.of(overlapLocal, newYork)
        .withEarlierOffsetAtOverlap(); // 01:30-04:00
ZonedDateTime later = earlier.withLaterOffsetAtOverlap(); // 01:30-05:00

// 3. 잘못된 오프셋 조합 차단 시 ofStrict() 사용
ZonedDateTime strict = ZonedDateTime.ofStrict(
        overlapLocal, ZoneOffset.ofHours(-5), newYork
);
```

> **미래 예약 시각은 생성 시점에 `Instant`로 변환해 저장하지 마세요.** 각국 정부가 DST 정책을 바꾸면 `tzdata` 갱신 후 고정해 둔 UTC `Instant`가 의도한 현지 시각에서 1시간 어긋납니다. 과거 사실은 `Instant`로, 미래 지역 일정은 `LocalDateTime` + `ZoneId` 문자열로 저장한 뒤 실행 시점에 `ZonedDateTime`으로 해석해야 합니다.
{: .prompt-warning }

## 5. JDBC·JPA·PostgreSQL TIMESTAMPTZ와 Jackson ISO-8601 정합성

실제 장애는 **Java, JDBC/JPA, PostgreSQL, Jackson 경계**에서 가장 자주 발생합니다. PostgreSQL의 `TIMESTAMPTZ`(`WITH TIME ZONE`)는 이름과 달리 오프셋이나 `ZoneId`를 저장하지 않습니다. 입력값을 8바이트 UTC 마이크로초(2000-01-01 기준)로 정규화해 저장하고, 조회 시 세션 `TimeZone`으로 변환해 돌려줍니다.

JDBC 4.2와 Hibernate 6에서는 `Instant`와 `OffsetDateTime`을 `TIMESTAMPTZ`에 매핑할 수 있습니다. 서버 환경에 따른 시각 밀림을 막으려면 JVM 옵션(`-Duser.timezone=UTC`)과 `hibernate.jdbc.time_zone: UTC`를 함께 고정합니다. 이러한 영속성 경계는 [JPA(JSR-338)와 JTA(JSR-907) 트랜잭션 설계 글](/posts/jsr-338-jpa-and-jsr-907-jta-transactions/)에서 다룬 세션·트랜잭션 흐름과 맞물려 동작하며, `ZonedDateTime`의 지역 정보는 별도 `VARCHAR` 컬럼으로 분리해 보관해야 합니다.

JSON 경계에서는 Jackson의 `JavaTimeModule` 설정을 점검합니다. Spring Boot는 `WRITE_DATES_AS_TIMESTAMPS`를 기본 `false`로 두어 ISO-8601 문자열을 출력하지만, 직접 만든 `ObjectMapper`는 숫자 배열로 직렬화합니다. 특히 **`DeserializationFeature.ADJUST_DATES_TO_CONTEXT_TIME_ZONE`**은 기본값이 `true`여서, 클라이언트가 `"2026-11-08T23:59:59+09:00"`을 보내도 역직렬화 시 UTC(`Z`)로 강제 변환해 원본 오프셋을 지워 버립니다. 원본 오프셋을 보존해야 한다면 이 옵션을 `false`로 꺼야 합니다. Jackson과 표준 JSON API의 비교는 [JSON-B·JSON-P와 Jackson 비교 글](/posts/jsr-367-json-b-jsr-374-json-p-vs-jackson/)을 참고할 수 있습니다.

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
      # 클라이언트가 보낸 OffsetDateTime/ZonedDateTime의 원본 오프셋 보존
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

    // 과거 사실: PostgreSQL TIMESTAMPTZ에 UTC 절대 시점으로 저장
    @Column(nullable = false, updatable = false)
    private Instant createdAt;

    // 미래 예약: tzdata 변경에 대비해 로컬 시각 + ZoneId 문자열 분리 저장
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

과거 사실(`createdAt`)과 미래 지역 일정(`scheduledLocalAt` + `timeZoneId`)을 저장 계층에서부터 분리해 두면 서버 타임존 변경이나 `tzdata` 업데이트에도 정합성이 유지됩니다.

## 6. Clock 의존성 주입과 결정론적 단위 테스트 설계

도메인 서비스 안에서 `Instant.now()`나 `LocalDateTime.now()`를 직접 호출하면 코드가 OS 시계와 JVM 타임존에 암묵적으로 결합됩니다. 만료 1초 전·후 경계값이나 자정 정산 전환을 결정론적으로 검증할 수 없어 `Thread.sleep()` 같은 불안정한 테스트에 의존하게 됩니다.

JSR-310은 시간 공급자를 추상화한 **`java.time.Clock`**을 표준으로 제공합니다(Java 17부터는 `ZoneId` 없는 `InstantSource` 인터페이스도 지원). 프로덕션에서는 시스템 시계를 주입하고, 단위 테스트에서는 `Clock.fixed()`와 `Clock.offset()`을 주입해 시간 의존 로직을 순수 함수처럼 검증합니다.

```mermaid
flowchart TD
    Service["CouponService<br/>(Instant.now(clock))"] --> Clock["java.time.Clock<br/>(추상 시간 공급자)"]
    Clock -->|"프로덕션 빈"| SysClock["Clock.systemUTC()<br/>또는 Clock.system(ZoneId)"]
    Clock -->|"경계값 단위 테스트"| FixedClock["Clock.fixed(instant, zone)"]
    Clock -->|"시간 경과 시뮬레이션"| OffsetClock["Clock.offset(base, duration)"]
```

Spring에서는 `@Configuration`에 `Clock` 빈을 등록하고 생성자 주입으로 전달합니다. 이때 Spring Data JPA Auditing(`@CreatedDate`, `@LastModifiedDate`)은 애플리케이션 `Clock` 빈을 자동 참조하지 않으므로, 통합 테스트에서 감사 시각까지 제어하려면 `Clock`을 감싼 `DateTimeProvider` 빈을 `@EnableJpaAuditing`에 연결해야 합니다.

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

서비스 코드는 `Instant.now(clock)`을 호출하고, 경계 포함 여부(`!now.isAfter(expiredAt)`)를 명확히 드러냅니다.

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

JUnit 5 단위 테스트에서는 Spring 컨텍스트 없이 `Clock.fixed()`와 `Clock.offset()`으로 나노초 단위 경계까지 즉시 검증할 수 있습니다.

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
    @DisplayName("만료 시각과 정확히 일치하는 시점에는 쿠폰을 사용할 수 있다")
    void usableAtExactExpirationInstant() {
        Instant expiredAt = Instant.parse("2026-11-08T14:59:59Z");
        Clock fixedClock = Clock.fixed(expiredAt, ZoneOffset.UTC);
        CouponService couponService = new CouponService(fixedClock);

        assertThat(couponService.isUsable(expiredAt)).isTrue();
    }

    @Test
    @DisplayName("만료 시각에서 1초가 지나면 쿠폰을 사용할 수 없다")
    void expiredOneSecondAfterExpirationInstant() {
        Instant expiredAt = Instant.parse("2026-11-08T14:59:59Z");
        Clock baseClock = Clock.fixed(expiredAt, ZoneOffset.UTC);
        Clock afterOneSecond = Clock.offset(baseClock, Duration.ofSeconds(1));
        CouponService couponService = new CouponService(afterOneSecond);

        assertThat(couponService.isUsable(expiredAt)).isFalse();
    }

    @Test
    @DisplayName("발급 후 유효기간 24시간이 지나면 만료 상태로 전환된다")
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

한 테스트 안에서 인스턴스를 유지하며 시간을 전진시켜야 한다면 `src/test`에 `advance(Duration)`을 제공하는 테스트 전용 `MutableClock`을 둘 수 있습니다. 다만 병렬 테스트 간섭을 막기 위해 테스트마다 새 인스턴스를 만들고, `@SpringBootTest`에서는 `@TestConfiguration`으로 테스트 `Clock` 빈을 분리합니다.

## 7. 실무 적용 체크리스트와 정리

JSR-310(`java.time`)은 불변 값 객체, 타입으로 표현하는 타임존 의도, DB·JSON 경계의 일관성, 그리고 `Clock` 기반 테스트 가능성을 하나로 묶은 표준입니다. 프로덕션에 적용하기 전에 아래 5가지를 점검해 두면 시간 관련 장애의 대부분을 예방할 수 있습니다.

1. **JVM·Hibernate 타임존 UTC 통일**: `-Duser.timezone=UTC`와 `hibernate.jdbc.time_zone: UTC`를 맞춰 환경 차이에 따른 시각 밀림을 차단합니다.
2. **과거 사실과 미래 일정 분리**: 감사 로그·결제 시각은 `Instant` + `TIMESTAMPTZ`로, 미래 지역 예약은 `LocalDateTime` + `ZoneId` 문자열로 저장합니다.
3. **Jackson 직렬화·역직렬화 옵션 확인**: `write-dates-as-timestamps: false`를 유지하고, 원본 오프셋 보존이 필요하면 `adjust-dates-to-context-time-zone: false`를 설정합니다.
4. **Duration·Period·ChronoUnit 구분**: 타임아웃은 `Duration`, 달력 간격은 `Period`, 총 경과 일수는 `ChronoUnit.DAYS.between()`을 쓰고 DST 전환일을 테스트합니다.
5. **현재 시각 조회를 `Clock` 뒤로 격리**: 서비스의 `now()` 직접 호출을 제거하고 `Clock` 빈을 주입하며, 필요 시 JPA Auditing의 `DateTimeProvider`까지 연결합니다.

### 참고 자료

{% linkpreview "https://docs.oracle.com/en/java/javase/21/docs/api/java.base/java/time/package-summary.html" %}
{% linkpreview "https://jcp.org/en/jsr/detail?id=310" %}
{% linkpreview "https://www.postgresql.org/docs/16/datatype-datetime.html" %}
{% linkpreview "https://docs.spring.io/spring-data/jpa/reference/auditing.html" %}
