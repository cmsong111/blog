---
title: "결제·정산 도메인을 위한 JSR-354 화폐 API와 Moneta 실무 적용"
description: "double 부동소수점 오차와 BigDecimal 단독 사용의 통화 혼용·equals 함정을 짚고, JSR-354(Java Money)와 Moneta의 반올림·환율·JPA·Jackson 통합 기준을 정리합니다."
date: 2026-11-14 09:00:00 +0900
tags: [java, jsr, architecture, jpa, json]
alt_url: /en/posts/jsr-354-java-money-and-currency-api/
mermaid: true
---

> 결제·정산 도메인에서 `double`이나 `BigDecimal`만 단독으로 쓸 때 생기는 통화 혼용, 스케일 비교 오류, 반올림 파편화를 짚습니다. **JSR-354(Money and Currency API)**와 참조 구현체 **Moneta**의 SPI 구조, `Money`와 `FastMoney` 선택, 환율 격리, JPA·Jackson 통합 기준까지 정리합니다.

> 본 문서는 **Java 21 / JSR-354(`javax.money:money-api:1.1`) / Moneta(`org.javamoney:moneta:1.4.4`)** 기준입니다.
{: .prompt-info }

금융·커머스 백엔드에서 1원 단위 오차나 이종 통화 합산은 회계 불일치로 직결됩니다. 자바 생태계는 금액·통화·반올림 정책을 타입 수준에서 결합하기 위해 **JSR-354** 표준을 제공합니다.

---

## double 오차와 BigDecimal 단독 사용의 구조적 한계

`double`·`float`는 IEEE 754 이진 부동소수점(`binary64`) 한계로 `0.1 + 0.2 == 0.30000000000000004` 오차가 생겨 결제 금액에 쓸 수 없습니다. 실무에서는 `java.math.BigDecimal`을 선택하지만, 단독 사용 시 세 가지 구조적 문제가 남습니다.

첫째는 **통화 단위 누락으로 인한 오합산**입니다. `BigDecimal`은 순수 숫자이므로 원화 `10,000`과 달러 `10.00`을 `krw.add(usd)`로 더해도 예외 없이 `10010.00`을 반환합니다. 다중 통화를 지원하면 모든 메서드에 `String currencyCode`를 동반하고 통화 일치를 수동 검증해야 합니다.

둘째는 **`BigDecimal.equals()`의 스케일 함정**입니다. `equals()`는 수치와 소수 자릿수(scale)를 함께 비교해 `new BigDecimal("10.0").equals(new BigDecimal("10.00"))`이 `false`인 반면 `compareTo()`는 `0`을 반환합니다. `HashSet`·`HashMap` 키나 캐시·엔티티 비교에 쓰면 같은 금액이 다르게 취급되어 중복 적재나 캐시 미스가 발생합니다.

셋째는 **반올림 정책 파편화**입니다. KRW·JPY는 소수 0자리, USD·EUR은 2자리, KWD는 3자리인데 `setScale(2, RoundingMode.HALF_UP)`이 서비스 곳곳에 흩어집니다. `BigDecimal.divide()`에 반올림 모드를 생략하면 무한소수에서 `ArithmeticException`도 터집니다.

| 비교 항목 | `double` / `float` | `BigDecimal` 단독 | `JSR-354 (MonetaryAmount)` |
| :--- | :--- | :--- | :--- |
| 10진 정밀도 | 이진 부동소수점 오차 | 정확한 10진 연산 | 정확한 10진 연산 |
| 통화 결합 | 없음 | 별도 필드 관리 | **`CurrencyUnit` 필수 결합** |
| 이종 통화 방어 | 불가 | 불가 (KRW+USD 합산) | **런타임 `MonetaryException`** |
| 동등성 비교 | 근사 오차 | `equals()` 스케일 함정 | `isEqualTo()` 표준화 |
| 반올림·수수료 | 직접 구현 | `setScale` 파편화 | `MonetaryRounding` / `Operator` |

---

## JSR-354 아키텍처와 SPI 기반 Moneta 동작 원리

**JSR-354**는 [JSR-310(`java.time`)](/posts/jsr-310-java-time-api-and-clock-testing/)처럼 불변 값 객체와 함수형 변환(`with`, `query`) 철학을 따르지만 JDK 기본 모듈이 아닙니다. 표준 API(`javax.money:money-api`)와 참조 구현체 **Moneta(`org.javamoney:moneta`)**를 함께 추가해야 합니다.

내부는 자바 **SPI(`ServiceLoader`)**로 API와 구현체를 분리합니다. `Monetary.getCurrency("KRW")`를 호출하면 `Monetary` 파사드가 `Bootstrap`에 위임하고, `Bootstrap`이 `META-INF/services/javax.money.spi.*`를 스캔해 Moneta의 `CurrencyProviderSpi`·`RoundingProviderSpi`·`ExchangeRateProvider`를 자동 바인딩합니다.

```mermaid
flowchart TD
    APP["결제·정산 도메인"] --> FACADE["Monetary 파사드<br/>javax.money API"]
    FACADE --> SPI["Bootstrap<br/>ServiceLoader SPI"]
    SPI -->|"META-INF/services"| MONETA["Moneta RI<br/>org.javamoney"]
    MONETA --> AMOUNT["Money / FastMoney<br/>MonetaryAmount 구현"]
    MONETA --> PROVIDER["Currency / Rounding<br/>ExchangeRate Provider"]
```

모듈 경계에서는 구체 클래스 대신 표준 인터페이스에 의존해 결합도를 낮춥니다.

| 인터페이스 | 역할 | Moneta 구현체 |
| :--- | :--- | :--- |
| `CurrencyUnit` | ISO-4217 코드·기본 소수 자릿수 | `JDKCurrencyAdapter`, `CurrencyUnitBuilder` |
| `MonetaryAmount` | 금액·통화 결합 불변 값 객체 | `Money`(`BigDecimal`), `FastMoney`(`long`) |
| `MonetaryContext` | 정밀도·최대 스케일·`MathContext` | `MonetaryContextBuilder` |
| `MonetaryRounding` | 통화·커스텀 기반 반올림 정책 | `DefaultRounding`, `DefaultCashRounding` |
| `MonetaryOperator` | `MonetaryAmount -> MonetaryAmount` | 수수료·할인·부가세 람다 |

Fat JAR(Shadow JAR) 빌드 시 `META-INF/services/` 파일이 덮어쓰기되면 런타임에 `No MonetaryAmountsSingletonSpi loaded` 오류가 나므로 서비스 파일 병합 설정이 필수입니다.

---

## Money와 FastMoney 내부 구조 및 정밀도 선택 기준

Moneta의 대표 구현체인 `Money`와 `FastMoney`는 내부 자료구조와 정밀도 제약이 뚜렷하게 다릅니다.

`org.javamoney.moneta.Money`는 `BigDecimal`과 기본 256자리 정밀도(`MathContext(256, HALF_EVEN)`)를 사용해 환율·세율·수수료 중간 계산을 안전하게 처리합니다. 대신 연산마다 객체가 할당됩니다.

`org.javamoney.moneta.FastMoney`는 `long` 하나에 **고정 소수점 5자리(`10^5`)**로 저장합니다. 표현 범위는 약 **±92조(`±92,233,720,368,547.75807`)**이며 정수 연산으로 매우 빠르지만, **소수 5자리를 넘거나 범위를 초과하면 즉시 `ArithmeticException`이 발생**합니다.

| 비교 항목 | `Money` | `FastMoney` |
| :--- | :--- | :--- |
| 저장 타입 | `BigDecimal` + `MonetaryContext` | `long` (고정 소수 5자리) |
| 정밀도·범위 | 임의 정밀도 (기본 256자리) | 약 `±92조`, **5자리 초과 시 예외** |
| 연산 비용 | `BigDecimal` 할당 비용 존재 | 매우 낮음 (원시 정수) |
| 권장 용도 | 결제, 정산, 환율, 세금 | 프로파일링된 대량 시세·호가 집계 |

실무에서 가장 잦은 함정은 **`equals()` vs `isEqualTo()`**입니다. JSR-354 명세상 `equals()`는 구현체 클래스와 `MonetaryContext`까지 비교하므로, 같은 100달러라도 `Money`와 `FastMoney`는 `false`를 반환합니다.

```java
// src/test/java/com/example/money/MoneyComparisonExample.java
MonetaryAmount money = Money.of(new BigDecimal("100.00"), "USD");
MonetaryAmount fastMoney = FastMoney.of(100, "USD");

boolean strictEquals = money.equals(fastMoney);     // false (구현체 차이)
boolean valueEquals = money.isEqualTo(fastMoney);   // true (통화·수치 일치)

// 소수 6자리 입력 시 ArithmeticException 발생
// FastMoney.of(new BigDecimal("0.000001"), "USD");
```

도메인 비교에는 반드시 `isEqualTo()`를 쓰고, 일반 결제·정산에서는 `Money`를 기본 선택으로 두어야 합니다.

---

## CurrencyUnit과 MonetaryRounding, Banker's Rounding 적용

`Monetary.getCurrency("KRW")`로 조회한 `CurrencyUnit`은 `getDefaultFractionDigits()`로 통화별 소수 자릿수를 제공합니다(KRW·JPY `0`, USD·EUR `2`, KWD `3`, XAU `-1`). 포인트 같은 사내 단위는 `CurrencyUnitBuilder`로 정의할 수 있습니다.

`Monetary.getDefaultRounding()`은 통화 소수 자릿수에 맞춰 Moneta 기본 모드인 **`RoundingMode.HALF_EVEN`(Banker's Rounding)**을 적용합니다. 사사오입(`HALF_UP`)은 `.5` 경계를 항상 올려 대량 정산 시 양의 편향이 누적되지만, `HALF_EVEN`은 앞자리가 짝수가 되도록 반올림(`2.5 -> 2`, `3.5 -> 4`)해 통계적 오차를 상쇄합니다.

계약상 `HALF_UP`이나 원 단위 절사(`DOWN`)가 필요하면 `RoundingQueryBuilder`와 `MonetaryOperator`로 정책을 고정합니다.

```kotlin
// build.gradle.kts
plugins {
    java
}

dependencies {
    implementation("javax.money:money-api:1.1")
    implementation("org.javamoney:moneta:1.4.4")
    testImplementation("org.junit.jupiter:junit-jupiter:5.11.4")
}

tasks.test {
    useJUnitPlatform()
}
```

```java
// src/main/java/com/example/money/PaymentSettlementCalculator.java
package com.example.money;

import org.javamoney.moneta.Money;

import javax.money.CurrencyUnit;
import javax.money.Monetary;
import javax.money.MonetaryAmount;
import javax.money.MonetaryOperator;
import javax.money.MonetaryRounding;
import javax.money.RoundingQueryBuilder;
import java.math.BigDecimal;
import java.math.RoundingMode;

public class PaymentSettlementCalculator {

    private static final BigDecimal PG_FEE_RATE = new BigDecimal("0.033"); // 3.3%

    // 기본 반올림(통화 소수 자릿수 + HALF_EVEN)
    public static final MonetaryOperator PG_FEE_OPERATOR = amount -> {
        MonetaryRounding defaultRounding = Monetary.getDefaultRounding();
        return amount.multiply(PG_FEE_RATE).with(defaultRounding);
    };

    // 계약상 HALF_UP이 명시된 경우
    public static final MonetaryOperator CONTRACT_FEE_HALF_UP = amount -> {
        MonetaryRounding halfUp = Monetary.getRounding(
                RoundingQueryBuilder.of()
                        .setCurrency(amount.getCurrency())
                        .set(RoundingMode.HALF_UP)
                        .build()
        );
        return amount.multiply(PG_FEE_RATE).with(halfUp);
    };

    // 통화 기본 소수 자릿수 미만 절사(DOWN)
    public static final MonetaryOperator TRUNCATE_TO_UNIT = amount -> {
        CurrencyUnit currency = amount.getCurrency();
        int fractionDigits = Math.max(currency.getDefaultFractionDigits(), 0);
        BigDecimal scaled = amount.getNumber()
                .numberValueExact(BigDecimal.class)
                .setScale(fractionDigits, RoundingMode.DOWN);
        return Money.of(scaled, currency);
    };

    public MonetaryAmount calculateNetSettlement(MonetaryAmount grossAmount) {
        MonetaryAmount fee = grossAmount.with(PG_FEE_OPERATOR);
        return grossAmount.subtract(fee).with(TRUNCATE_TO_UNIT);
    }
}
```

```java
// src/test/java/com/example/money/PaymentSettlementCalculatorTest.java
package com.example.money;

import org.javamoney.moneta.Money;
import org.junit.jupiter.api.Test;

import javax.money.Monetary;
import javax.money.MonetaryAmount;
import javax.money.MonetaryException;
import java.math.BigDecimal;

import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

class PaymentSettlementCalculatorTest {

    private final PaymentSettlementCalculator calculator = new PaymentSettlementCalculator();

    @Test
    void 서로_다른_통화를_더하면_MonetaryException이_발생한다() {
        MonetaryAmount krw = Money.of(10_000, "KRW");
        MonetaryAmount usd = Money.of(new BigDecimal("10.00"), "USD");

        assertThrows(MonetaryException.class, () -> krw.add(usd));
    }

    @Test
    void 통화별_소수점에_맞춰_수수료와_정산금을_계산한다() {
        // KRW(0자리): 10,000 * 3.3% = 330 -> 정산금 9,670원
        MonetaryAmount krwNet = calculator.calculateNetSettlement(Money.of(10_000, "KRW"));
        assertTrue(krwNet.isEqualTo(Money.of(9_670, "KRW")));

        // USD(2자리): 100.00 * 3.3% = 3.30 -> 정산금 96.70달러
        MonetaryAmount usdNet = calculator.calculateNetSettlement(Money.of(new BigDecimal("100.00"), "USD"));
        assertTrue(usdNet.isEqualTo(Money.of(new BigDecimal("96.70"), "USD")));
    }

    @Test
    void 기본_반올림은_중간값에서_HALF_EVEN을_적용한다() {
        MonetaryAmount rounded = Money.of(new BigDecimal("2.5"), "KRW")
                .with(Monetary.getDefaultRounding());
        assertTrue(rounded.isEqualTo(Money.of(2, "KRW")));
    }
}
```

수수료·세금을 `MonetaryOperator`로 캡슐화하면 서비스 전반의 반올림 규칙을 한곳에서 통제하고 경계값 테스트로 검증할 수 있습니다.

---

## ExchangeRateProvider 환율 변환과 실무 격리 전략

JSR-354는 `javax.money.convert` 패키지의 `MonetaryConversions`, `ExchangeRateProvider`, `CurrencyConversion`으로 환율 변환을 추상화합니다. `CurrencyConversion` 역시 `MonetaryOperator`이므로 `usd.with(conversion)` 형태로 파이프라인에 연결됩니다.

단, **Moneta 기본 `MonetaryConversions.getConversion("KRW")`를 프로덕션에서 그대로 호출하면 위험합니다.** 기본 프로바이더는 유럽중앙은행(ECB)·IMF 원격 XML 피드에 네트워크 요청을 보내므로 폐쇄망에서는 타임아웃이 발생합니다. 설령 통신이 열려도 계약 은행·PG사 환율과 다르고 시점에 따라 값이 변해 정산 재현성이 깨집니다.

실무에서는 `AbstractRateProvider`를 확장해 DB·Redis·고정 스냅샷을 읽는 커스텀 `ExchangeRateProvider`로 격리합니다.

```java
// src/main/java/com/example/money/FixedSnapshotExchangeRateProvider.java
package com.example.money;

import org.javamoney.moneta.convert.ExchangeRateBuilder;
import org.javamoney.moneta.spi.AbstractRateProvider;
import org.javamoney.moneta.spi.DefaultNumberValue;

import javax.money.CurrencyUnit;
import javax.money.convert.ConversionContextBuilder;
import javax.money.convert.ConversionQuery;
import javax.money.convert.ExchangeRate;
import javax.money.convert.ProviderContextBuilder;
import javax.money.convert.RateType;
import java.math.BigDecimal;
import java.util.Map;

public class FixedSnapshotExchangeRateProvider extends AbstractRateProvider {

    private final Map<String, BigDecimal> rates; // 예: "USD->KRW" -> 1385.50

    public FixedSnapshotExchangeRateProvider(Map<String, BigDecimal> rates) {
        super(ProviderContextBuilder.of("INTERNAL_SNAPSHOT", RateType.DEFERRED).build());
        this.rates = Map.copyOf(rates);
    }

    @Override
    public ExchangeRate getExchangeRate(ConversionQuery query) {
        CurrencyUnit base = query.getBaseCurrency();
        CurrencyUnit term = query.getCurrency();
        if (base.equals(term)) {
            return new ExchangeRateBuilder(ConversionContextBuilder.create(getContext(), RateType.DEFERRED).build())
                    .setBase(base).setTerm(term).setFactor(DefaultNumberValue.ONE).build();
        }
        BigDecimal factor = rates.get(base.getCurrencyCode() + "->" + term.getCurrencyCode());
        if (factor == null) {
            return null;
        }
        return new ExchangeRateBuilder(ConversionContextBuilder.create(getContext(), RateType.DEFERRED).build())
                .setBase(base).setTerm(term).setFactor(DefaultNumberValue.of(factor)).build();
    }
}
```

`CurrencyConversion`은 환율 팩터를 곱한 원시 결과를 반환하므로 직후에 `.with(Monetary.getDefaultRounding())`을 붙여 대상 통화 자릿수에 맞춰야 합니다. 원장에는 환산 금액뿐 아니라 원화·외화 원본, 적용 환율, 스냅샷 ID를 함께 기록해야 환불·감사 시 재계산할 수 있습니다.

---

## JPA 매핑과 Jackson 직렬화 통합 패턴

**JPA 매핑**에서 `AttributeConverter<MonetaryAmount, String>`으로 `"KRW 10000"` 단일 문자열 컬럼에 저장하면 DB에서 `SUM()`이나 범위 조건(`WHERE amount >= 10000`)을 쓸 수 없습니다. 반드시 금액(`DECIMAL`)과 통화(`VARCHAR(3)`)를 두 컬럼으로 나누고 `@Embeddable`(또는 Hibernate `CompositeUserType`)로 묶어야 합니다.

```java
// src/main/java/com/example/money/MoneyEmbeddable.java
package com.example.money;

import jakarta.persistence.Column;
import jakarta.persistence.Embeddable;
import org.javamoney.moneta.Money;

import javax.money.MonetaryAmount;
import java.math.BigDecimal;

@Embeddable
public class MoneyEmbeddable {

    @Column(name = "amount", precision = 19, scale = 4, nullable = false)
    private BigDecimal amount;

    @Column(name = "currency", length = 3, nullable = false)
    private String currency;

    protected MoneyEmbeddable() {}

    public static MoneyEmbeddable from(MonetaryAmount money) {
        MoneyEmbeddable embeddable = new MoneyEmbeddable();
        embeddable.amount = money.getNumber().numberValueExact(BigDecimal.class);
        embeddable.currency = money.getCurrency().getCurrencyCode();
        return embeddable;
    }

    public MonetaryAmount toMonetaryAmount() {
        return Money.of(this.amount, this.currency);
    }
}
```

한 엔티티에 금액 필드가 여러 개면 `@AttributeOverrides`로 컬럼명을 구분합니다. SQL 집계 시에는 반드시 `WHERE currency = :currency` 또는 `GROUP BY currency`를 강제해야 DB 계층의 이종 통화 합산을 막을 수 있습니다.

**Jackson 직렬화**([자바 JSON 표준과 Jackson 비교](/posts/jsr-367-json-b-jsr-374-json-p-vs-jackson/))에서도 기본 `ObjectMapper`는 Moneta 내부 필드(`context`, `factory`)를 노출하고 역직렬화에 실패합니다. `org.zalando:jackson-datatype-money` 모듈이나 커스텀 직렬화기를 등록해 스키마를 `{"amount": "10000", "currency": "KRW"}`로 고정해야 합니다.

```java
// src/main/java/com/example/money/JacksonMoneyConfig.java
package com.example.money;

import com.fasterxml.jackson.databind.Module;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.zalando.jackson.datatype.money.MoneyModule;

@Configuration
public class JacksonMoneyConfig {

    @Bean
    public Module moneyModule() {
        // 금액을 문자열로 직렬화해 JS 클라이언트의 53비트 부동소수점 손실 방지
        return new MoneyModule().withQuotedDecimalNumbers();
    }
}
```

웹(JavaScript `Number`, 안전 정수 `2^53 - 1`)과 연동하는 정산 API라면 `withQuotedDecimalNumbers()`로 정밀도 손실을 막는 편이 안전합니다.

---

## 단일 통화 경량 VO와 JSR-354 선택 기준 및 운영 체크리스트

모든 프로젝트에 JSR-354가 필요한 것은 아닙니다. **언제 JSR-354를 쓰지 말아야 하는가**를 먼저 판단해야 불필요한 복잡도를 피할 수 있습니다.

국내 전용 커머스처럼 **KRW 단일 통화만 다루고 다중 통화 계획이 없는 서비스**라면 JSR-354 + Moneta는 과도합니다. 외부 의존성, JPA `@Embeddable` 변환, Jackson 모듈, `isEqualTo()` 학습 비용이 모두 따라옵니다. 소수점이 없는 단일 통화는 `record Won(long amount)`로, 소수점이 있는 단일·고정 통화는 `record MoneyVo(BigDecimal amount, Currency currency)`에 통화 일치 검증과 `compareTo()` 비교만 구현하는 편이 훨씬 간결합니다.

| 판단 기준 | `record Won(long)` | 경량 VO (`BigDecimal`+`Currency`) | `JSR-354` + `Moneta` |
| :--- | :--- | :--- | :--- |
| 통화 범위 | KRW·JPY 등 0자리 단일 | 소수점 있는 단일·소수 통화 | **다중 통화 (0·2·3자리 혼재)** |
| 환율·수수료 | 단순 정수 연산 | 직접 구현 | **`MonetaryOperator`·`ExchangeRateProvider`** |
| 외부 의존성 | 없음 (JDK) | 없음 (JDK) | `money-api` + `moneta` + Jackson 모듈 |
| 추천 상황 | 국내 결제·포인트·쿠폰 | 환전 없는 단순 가격 표시 | **해외 결제·다중 통화 정산·핀테크** |

> **프로덕션 주요 운영 함정 3가지**
> 1. `equals()` 대신 `isEqualTo()`를 사용해야 합니다. 구현체(`Money` vs `FastMoney`)나 `MonetaryContext`가 다르면 같은 금액도 `equals()`가 `false`를 반환합니다.
> 2. Moneta 기본 `MonetaryConversions`는 외부 ECB/IMF 네트워크 호출을 시도하므로 내부 스냅샷 `ExchangeRateProvider`로 교체해야 합니다.
> 3. `FastMoney`는 소수 5자리 초과 시 `ArithmeticException`을 던지므로 일반 결제·환율 경로에는 `Money`를 사용합니다.
{: .prompt-warning }

**실무 적용 전 체크리스트**
- 다중 통화·환전·복합 반올림 요구가 실제로 있는지 검토하고, 단일 통화라면 경량 VO를 우선 선택했는가?
- 모듈 경계에 `MonetaryAmount` 인터페이스를 사용하고 모든 비교 로직에 `isEqualTo()`를 적용했는가?
- 수수료·세금 반올림(`HALF_EVEN`·`HALF_UP`·`DOWN`)을 `MonetaryOperator`로 모으고 0·2·3자리 통화와 `.5` 경계값을 테스트했는가?
- JPA에서 금액(`DECIMAL`)·통화(`VARCHAR(3)`)를 분리하고 SQL 집계에 `GROUP BY currency`를 강제했는가?
- `jackson-datatype-money` 또는 커스텀 직렬화기로 JSON 계약을 고정해 내부 메타데이터 노출과 JS 정밀도 손실을 막았는가?

### 참고 자료

{% linkpreview "https://jcp.org/en/jsr/detail?id=354" %}

{% linkpreview "https://github.com/JavaMoney/jsr354-ri" %}

{% linkpreview "https://github.com/zalando/jackson-datatype-money" %}
