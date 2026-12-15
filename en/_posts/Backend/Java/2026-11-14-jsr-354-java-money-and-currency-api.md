---
title: "JSR-354 Java Money API and Moneta in payment systems"
description: "Fix currency mixing, BigDecimal equals pitfalls, and scattered rounding with JSR-354 and Moneta, including exchange rates, JPA, Jackson, and trade-offs."
date: 2026-11-14 09:00:00 +0900
tags: [java, jsr, architecture, jpa, json]
alt_url: /posts/jsr-354-java-money-and-currency-api/
mermaid: true
---

> Payment and settlement code breaks quickly when you rely on `double` or bare `BigDecimal` values without binding a currency and rounding policy to each amount. This post walks through **JSR-354 (Money and Currency API)** and its reference implementation **Moneta**, covering SPI internals, `Money` vs. `FastMoney`, Banker's Rounding, exchange rate isolation, JPA/Jackson integration, and when to stick with a lightweight value object instead.

> All examples target **Java 21, JSR-354 (`javax.money:money-api:1.1`), and Moneta (`org.javamoney:moneta:1.4.4`)**.
{: .prompt-info }

In billing and settlement backends, a one-unit rounding drift or an accidental cross-currency sum turns straight into accounting mismatches and financial loss. Java standardizes monetary representation through **JSR-354**, giving you immutable types that bind an amount, its currency, and its rounding rules together.

---

## Why double and bare BigDecimal fail in payment code

Most backend engineers learn early not to store money in `double` or `float`. IEEE 754 binary floating-point (`binary64`) cannot represent base-10 fractions like `0.1` or `0.2` exactly. In Java, `0.1 + 0.2` evaluates to `0.30000000000000004`, and chaining tax or fee multipliers compounds those tiny binary errors into real discrepancies. That pushes almost every Java team toward `java.math.BigDecimal`.

Still, passing raw `BigDecimal` values across domain models and service methods leaves three structural bugs open. First, **`BigDecimal` carries no currency unit**. It's just a decimal number. If an order total or settlement batch runs `krwAmount.add(usdAmount)` on `10,000` KRW and `10.00` USD, neither the compiler nor the runtime complains—it quietly returns `10010.00`, a meaningless number. The moment your service supports multiple currencies, every method signature ends up carrying a paired `String currencyCode`, and every caller has to remember to validate currency equality by hand.

Second, **`BigDecimal.equals()` includes scale in its comparison**. Because `BigDecimal` checks both the unscaled value and the scale, `new BigDecimal("10.0").equals(new BigDecimal("10.00"))` returns `false`, while `compareTo()` returns `0`. That mismatch doesn't just trip up unit test assertions. Put a `BigDecimal` into a `HashSet`, use it as a `HashMap` key, or compare it inside a cache key or dirty-checking routine, and `10.0` and `10.00` behave like two distinct amounts, causing duplicate entries or unexpected cache misses.

Third, **rounding rules and currency precision drift across services**. KRW and JPY have zero fractional digits, USD and EUR have two, and KWD (Kuwaiti dinar) has three. With bare `BigDecimal`, one service hardcodes `setScale(2, RoundingMode.HALF_UP)` while a settlement job elsewhere uses `RoundingMode.DOWN`. Worse, calling `BigDecimal.divide()` without an explicit `RoundingMode` throws `ArithmeticException: Non-terminating decimal expansion` at runtime whenever a split produces a repeating decimal like `1 / 3`.

| Concern | `double` / `float` | Bare `BigDecimal` | `JSR-354 (MonetaryAmount)` |
| :--- | :--- | :--- | :--- |
| Base-10 precision | Binary floating-point error | Exact decimal math | Exact decimal math |
| Currency binding | None | Separate field or parameter | **Bound to `CurrencyUnit`** |
| Mixed-currency guard | None | None (KRW + USD silently adds) | **Throws `MonetaryException` at runtime** |
| Equality semantics | Approximate only | `equals()` scale mismatch trap | `isEqualTo()` checks value and currency |
| Rounding and fee rules | Manual | Scattered `setScale` calls | Encapsulated in `MonetaryRounding` / `MonetaryOperator` |

Money isn't a raw number; it's a composite value made of a quantity, a currency, and an arithmetic context. JSR-354 models all three under a standard contract so your domain code doesn't leak numeric implementation details.

---

## JSR-354 architecture and Moneta SPI internals

**JSR-354** shares the immutable value-object style and functional transformation hooks (`with`, `query`) of [JSR-310 (`java.time`)](/en/posts/jsr-310-java-time-api-and-clock-testing/). Unlike `java.time`, JSR-354 never entered the JDK standard library. To use it, you add both the API artifact (`javax.money:money-api`) and a reference implementation—typically **Moneta (`org.javamoney:moneta`)**—to your build.

One layer down, JSR-354 decouples the API from its implementation using Java's **`ServiceLoader` SPI**. When application code calls `Monetary.getCurrency("KRW")` or `Monetary.getDefaultRounding()`, the static `javax.money.Monetary` facade delegates to `javax.money.spi.Bootstrap`. `Bootstrap` scans `META-INF/services/javax.money.spi.*` on the classpath to discover providers such as `CurrencyProviderSpi`, `MonetaryAmountsSingletonQuerySpi`, `RoundingProviderSpi`, and `ExchangeRateProvider`. Moneta ships these service descriptors inside its JAR, so its implementations wire themselves up automatically without manual configuration.

```mermaid
flowchart TD
    APP["Payment and settlement domain"] --> FACADE["Monetary facade<br/>javax.money API"]
    FACADE --> SPI["Bootstrap<br/>ServiceLoader SPI"]
    SPI -->|"META-INF/services"| MONETA["Moneta RI<br/>org.javamoney"]
    MONETA --> AMOUNT["Money and FastMoney<br/>MonetaryAmount impls"]
    MONETA --> PROVIDER["Currency, Rounding<br/>ExchangeRate providers"]
```

The API splits responsibilities cleanly across a small set of core interfaces. Keep your service signatures and module boundaries typed against `MonetaryAmount` and `CurrencyUnit` instead of concrete Moneta classes so implementation swaps stay local.

| Core interface | Role | Moneta implementation |
| :--- | :--- | :--- |
| `CurrencyUnit` | ISO-4217 currency code, numeric code, default fraction digits | `JDKCurrencyAdapter`, `CurrencyUnitBuilder` |
| `MonetaryAmount` | Immutable value pairing a number with a currency | `Money` (`BigDecimal`), `FastMoney` (`long`), `RoundedMoney` |
| `MonetaryContext` | Precision, max scale, and `MathContext` metadata | `MonetaryContextBuilder` |
| `MonetaryRounding` | Currency-aware or custom rounding strategy | `DefaultRounding`, `DefaultCashRounding` |
| `MonetaryOperator` | Functional transform (`MonetaryAmount -> MonetaryAmount`) | Custom lambdas for fees, taxes, discounts |
| `MonetaryQuery<R>` | Value extractor (`MonetaryAmount -> R`) | Minor-unit conversion or currency checks |

Because discovery runs over `ServiceLoader`, you can register a custom `CurrencyProviderSpi` or `ExchangeRateProvider` with a higher priority to override Moneta's defaults. Watch out for one packaging trap, though: if your build creates a fat JAR (shadow JAR) without merging `META-INF/services/` files, service descriptors overwrite each other and the application fails at runtime with `MonetaryException: No MonetaryAmountsSingletonSpi loaded`. Always configure service file merging in your shadow or assembly plugin.

---

## Choosing between Money and FastMoney internals

Moneta provides two main `MonetaryAmount` implementations: `Money` and `FastMoney` (there is also `RoundedMoney`, which rounds after every operation, though most teams prefer explicit rounding with `Money`). Both satisfy the same interface, but their internal storage and failure modes differ sharply.

`org.javamoney.moneta.Money` wraps a `BigDecimal` with a default `MonetaryContext` precision of 256 digits (`MathContext(256, RoundingMode.HALF_EVEN)`). Intermediate multiplications for exchange rates, tax splits, and percentage fees run with wide precision and no silent truncation. The cost is heap allocation: every arithmetic call creates new `BigDecimal` and `Money` objects, which adds GC pressure in ultra-high-throughput loops.

`org.javamoney.moneta.FastMoney` stores the amount in a single signed `long` with a **fixed scale of five fractional digits (`10^5`)**. For example, `10.25 USD` is stored internally as `1_025_000L`. Dividing `Long.MAX_VALUE` (`~9.22 × 10^18`) by `10^5` caps the representable range at roughly **±92 trillion (`±92,233,720,368,547.75807`)**. Arithmetic runs as primitive integer math with minimal allocation, but **any input or intermediate result exceeding five fractional digits or the `long` range immediately throws `ArithmeticException`**.

| Aspect | `org.javamoney.moneta.Money` | `org.javamoney.moneta.FastMoney` |
| :--- | :--- | :--- |
| Internal backing | `BigDecimal` + `MonetaryContext` | `long` (fixed 5 decimal places) |
| Range and precision | Arbitrary precision (default 256 digits) | ~`±92 trillion`, **throws above 5 decimals** |
| Allocation overhead | Allocates `BigDecimal` per operation | Very low (primitive integer ops) |
| Best fit | Payments, settlements, FX, taxes | Profiled hot paths like market tick aggregation |

Mixing `Money` and `FastMoney` exposes the most common JSR-354 bug in production: **`equals()` vs. `isEqualTo()`**. Under the JSR-354 specification, `equals()` requires the same currency, the same numeric value, the same concrete class, and a matching `MonetaryContext`. As a result, `Money.of(100, "USD").equals(FastMoney.of(100, "USD"))` returns `false` even though both represent 100 US dollars. Even two `Money` instances with different `MonetaryContext` precision settings can fail `equals()`.

```java
// src/test/java/com/example/money/MoneyComparisonExample.java
MonetaryAmount money = Money.of(new BigDecimal("100.00"), "USD");
MonetaryAmount fastMoney = FastMoney.of(100, "USD");

// Returns false because the concrete implementation classes differ
boolean strictEquals = money.equals(fastMoney);     // false

// Returns true because currency and numeric value match
boolean valueEquals = money.isEqualTo(fastMoney);   // true

// Throws ArithmeticException: FastMoney rejects a 6th fractional digit
// FastMoney.of(new BigDecimal("0.000001"), "USD");
```

Whenever your business logic asks whether two amounts have the same value and currency, call `isEqualTo()`, not `equals()`. Default to `Money` across payment, tax, and exchange-rate flows where intermediate scales easily cross five digits. Reserve `FastMoney` for hot aggregation loops where profiling proves `BigDecimal` allocation is a real bottleneck and input bounds are strictly controlled.

---

## CurrencyUnit, MonetaryRounding, and Banker's Rounding

You look up standard ISO-4217 currencies via `Monetary.getCurrency("KRW")` or `Monetary.getCurrency("USD")`. Calling `CurrencyUnit.getDefaultFractionDigits()` returns the currency's standard minor-unit scale: `0` for KRW and JPY, `2` for USD and EUR, `3` for KWD, and `-1` for non-decimal units like gold (`XAU`). If your domain needs non-ISO units such as loyalty points or internal credits, Moneta's `CurrencyUnitBuilder.of("POINT", "default").setDefaultFractionDigits(0).build()` lets you define a custom `CurrencyUnit`.

Rounding policies live behind `MonetaryRounding`. Calling `Monetary.getDefaultRounding()` inspects the amount's `CurrencyUnit.getDefaultFractionDigits()` and rounds to that scale. Moneta's default rounding mode is **`RoundingMode.HALF_EVEN`**, known as **Banker's Rounding**.

Financial systems prefer `HALF_EVEN` over schoolbook `HALF_UP` to eliminate directional bias. `HALF_UP` always rounds a `.5` midpoint away from zero. On a single transaction that barely matters, but across millions of daily fee or interest calculations, rounding every midpoint upward systematically inflates totals. `HALF_EVEN` rounds midpoints to the nearest even digit (`2.5 -> 2`, `3.5 -> 4`). Over large settlement volumes, upward and downward adjustments cancel each other out statistically.

Of course, tax laws or payment gateway contracts often mandate `HALF_UP` or truncation (`RoundingMode.DOWN`) instead of `HALF_EVEN`. In those cases, build an explicit `MonetaryRounding` with `RoundingQueryBuilder` or wrap the rule inside a `MonetaryOperator`. The snippet below sets up Gradle with Moneta and shows currency mismatch protection, default `HALF_EVEN` rounding, explicit `HALF_UP` contract fees, and unit truncation.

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

    // Applies Moneta's default rounding (currency scale + HALF_EVEN)
    public static final MonetaryOperator PG_FEE_OPERATOR = amount -> {
        MonetaryRounding defaultRounding = Monetary.getDefaultRounding();
        return amount.multiply(PG_FEE_RATE).with(defaultRounding);
    };

    // Pins HALF_UP explicitly when a gateway contract requires it
    public static final MonetaryOperator CONTRACT_FEE_HALF_UP = amount -> {
        MonetaryRounding halfUp = Monetary.getRounding(
                RoundingQueryBuilder.of()
                        .setCurrency(amount.getCurrency())
                        .set(RoundingMode.HALF_UP)
                        .build()
        );
        return amount.multiply(PG_FEE_RATE).with(halfUp);
    };

    // Truncates sub-unit digits using the currency's default scale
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
    void addingDifferentCurrenciesThrowsMonetaryException() {
        MonetaryAmount krw = Money.of(10_000, "KRW");
        MonetaryAmount usd = Money.of(new BigDecimal("10.00"), "USD");

        assertThrows(MonetaryException.class, () -> krw.add(usd));
    }

    @Test
    void calculatesFeesAtEachCurrencyScale() {
        // KRW (0 decimals): 10,000 * 3.3% = 330 -> net 9,670 KRW
        MonetaryAmount krwNet = calculator.calculateNetSettlement(Money.of(10_000, "KRW"));
        assertTrue(krwNet.isEqualTo(Money.of(9_670, "KRW")));

        // USD (2 decimals): 100.00 * 3.3% = 3.30 -> net 96.70 USD
        MonetaryAmount usdNet = calculator.calculateNetSettlement(Money.of(new BigDecimal("100.00"), "USD"));
        assertTrue(usdNet.isEqualTo(Money.of(new BigDecimal("96.70"), "USD")));
    }

    @Test
    void defaultRoundingAppliesBankersRoundingAtMidpoint() {
        // 2.5 rounds to even (2) under HALF_EVEN
        MonetaryAmount rounded = Money.of(new BigDecimal("2.5"), "KRW")
                .with(Monetary.getDefaultRounding());
        assertTrue(rounded.isEqualTo(Money.of(2, "KRW")));
    }
}
```

Packaging fees, taxes, and discounts as `MonetaryOperator` functions keeps policy changes localized. Calling `amount.with(PG_FEE_OPERATOR)` reads cleanly, works across 0-digit and 2-digit currencies without conditional branches, and stays easy to cover with boundary tests.

---

## Isolating ExchangeRateProvider for deterministic conversions

Cross-border commerce and multi-currency ledgers need reliable currency conversion. JSR-354 models FX lookup under `javax.money.convert` using `MonetaryConversions`, `ExchangeRateProvider`, `ExchangeRate`, and `CurrencyConversion`. Because `CurrencyConversion` implements `MonetaryOperator`, you can apply it directly with `usdAmount.with(conversion)`.

Don't call Moneta's default `MonetaryConversions.getConversion("KRW")` directly in a production payment service. Out of the box, Moneta wires remote `ExchangeRateProvider` chains that fetch XML feeds from the European Central Bank (ECB) and the IMF over the network. Inside a locked-down VPC or private subnet, that network call hangs or fails at startup. Even when outbound traffic is allowed, public reference rates won't match your contracted bank or gateway spread, and live rate changes break deterministic tests and settlement auditability.

Instead, keep the JSR-354 conversion contract and back it with an internal `ExchangeRateProvider` that reads from your database, Redis cache, or an immutable rate snapshot tied to the transaction.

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

    private final Map<String, BigDecimal> rates; // e.g., "USD->KRW" -> 1385.50

    public FixedSnapshotExchangeRateProvider(Map<String, BigDecimal> rates) {
        super(ProviderContextBuilder.of("INTERNAL_SNAPSHOT", RateType.DEFERRED).build());
        this.rates = Map.copyOf(rates);
    }

    @Override
    public ExchangeRate getExchangeRate(ConversionQuery conversionQuery) {
        CurrencyUnit base = conversionQuery.getBaseCurrency();
        CurrencyUnit term = conversionQuery.getCurrency();
        if (base.equals(term)) {
            return new ExchangeRateBuilder(ConversionContextBuilder.create(getContext(), RateType.DEFERRED).build())
                    .setBase(base)
                    .setTerm(term)
                    .setFactor(DefaultNumberValue.ONE)
                    .build();
        }
        String key = base.getCurrencyCode() + "->" + term.getCurrencyCode();
        BigDecimal factor = rates.get(key);
        if (factor == null) {
            return null;
        }
        return new ExchangeRateBuilder(ConversionContextBuilder.create(getContext(), RateType.DEFERRED).build())
                .setBase(base)
                .setTerm(term)
                .setFactor(DefaultNumberValue.of(factor))
                .build();
    }
}
```

Extending `AbstractRateProvider` lets you call `provider.getCurrencyConversion("KRW")` and chain `usdAmount.with(conversion).with(Monetary.getDefaultRounding())`. Notice that trailing rounding step: `CurrencyConversion` multiplies by the exact rate factor and does not automatically round to the target currency's fraction digits. Always apply an explicit `MonetaryRounding` after conversion, and store the original amount, applied rate, and rate snapshot timestamp in your ledger so refunds and audits reproduce the exact original figure.

---

## Persisting with JPA and serializing with Jackson

Strong monetary types inside Java lose half their value if your database schema or JSON API drops currency metadata or breaks SQL aggregation.

In **JPA**, avoid using an `AttributeConverter<MonetaryAmount, String>` that packs both parts into a single string column like `"KRW 10000"`. Once amounts live inside a `VARCHAR`, you lose `SUM(amount)`, range indexes (`WHERE amount >= 10000`), and numeric sorting at the database layer. Always split money into two columns—a `DECIMAL` for the amount and a `VARCHAR(3)` for the ISO currency code—and map them with an `@Embeddable` value object (or Hibernate 6's `CompositeUserType`).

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

    // scale=4 accommodates 3-decimal currencies (KWD) and intermediate precision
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

Two columns let you run `SELECT currency, SUM(amount) FROM payments GROUP BY currency` safely in SQL. If an entity holds multiple monetary fields—such as `paidAmount` and `feeAmount`—use `@AttributeOverrides` to map distinct column pairs. Keep one SQL rule strict: never run `SUM(amount)` without `WHERE currency = :currency` or `GROUP BY currency`, or the database will reintroduce the exact cross-currency sum bug you prevented in Java.

At the HTTP boundary, **Jackson** doesn't know how to serialize `MonetaryAmount` out of the box (for a broader look at Java JSON libraries, see [my comparison of JSON-B, JSON-P, and Jackson](/en/posts/jsr-367-json-b-jsr-374-json-p-vs-jackson/)). Serializing a Moneta `Money` instance with a default `ObjectMapper` leaks internal fields like `context`, `factory`, and `numberStripped`, and deserialization fails outright.

Register **`org.zalando:jackson-datatype-money`** or write a small custom `JsonSerializer` and `JsonDeserializer` to pin the wire contract to `{"amount": "10000", "currency": "KRW"}` (or numeric JSON when appropriate).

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
        // Quote decimal amounts as strings to avoid IEEE 754 precision loss in JS clients
        return new MoneyModule().withQuotedDecimalNumbers();
    }
}
```

Quoting amounts as JSON strings with `withQuotedDecimalNumbers()` protects browser clients whose JavaScript `Number` type only represents integers safely up to `2^53 - 1`. For internal service-to-service APIs with an established numeric JSON schema, `new MoneyModule()` works fine as long as the contract documents the expected decimal scale.

---

## Lightweight value objects vs. JSR-354 and production checklist

JSR-354 is a solid standard, yet it isn't the right default for every backend. Knowing **when not to use JSR-354** saves your team unnecessary dependencies and ceremony.

If your service handles a **single currency with no realistic multi-currency roadmap**—for instance, a domestic Korean store dealing exclusively in KRW—JSR-354 plus Moneta is over-engineering. You pull in `money-api`, Moneta, a Jackson datatype module, and JPA `@Embeddable` glue, and every developer on the team has to remember `MonetaryContext` rules and `isEqualTo()` vs. `equals()`. For a zero-decimal single currency, a plain Java record like `record Won(long amount)` with `plus`, `minus`, and negative-value validation gives you zero dependencies and faster execution. Even for a single decimal currency like USD, a lightweight `record MoneyVo(BigDecimal amount, Currency currency)` that enforces currency equality and normalizes comparison via `compareTo()` often covers 100% of your needs with a fraction of the boilerplate.

| Decision factor | `record Won(long)` (single integer currency) | Lightweight VO (`BigDecimal` + `Currency`) | `JSR-354` + `Moneta` |
| :--- | :--- | :--- | :--- |
| Currency scope | Single zero-decimal currency (KRW, JPY) | Single or small fixed set with decimals | **Multi-currency (0, 2, 3 decimals mixed)** |
| FX and fee policies | Simple integer math | Custom code per rule | **Standard `MonetaryOperator` & `ExchangeRateProvider`** |
| Extra dependencies | None (JDK only) | None (JDK only) | `money-api`, `moneta`, Jackson money module |
| JPA / Jackson glue | Minimal | Low | `@Embeddable` + custom module setup |
| Recommended fit | Domestic checkout, coupons, points | Fixed-currency pricing without FX | **Global checkout, multi-currency settlement, fintech** |

When your domain genuinely needs JSR-354, verify these three production traps before shipping.

> **Three production pitfalls to guard against**
> 1. **Use `isEqualTo()`, never `equals()`, for business equality.** `Money` and `FastMoney`—or two `Money` instances with different `MonetaryContext` settings—return `false` from `equals()` even when their currency and value match.
> 2. **Replace Moneta's default `MonetaryConversions` provider.** The built-in ECB/IMF providers make outbound network calls and drift over time. Inject a snapshot- or DB-backed `ExchangeRateProvider` in production and tests.
> 3. **Keep `FastMoney` out of general FX and tax paths.** Exceeding five fractional digits throws `ArithmeticException` immediately; default to `Money` unless profiling proves `BigDecimal` allocation is a bottleneck.
{: .prompt-warning }

**Pre-deployment checklist**
- Confirm the service actually requires multi-currency scales, FX conversion, or standardized rounding policies; otherwise start with a lightweight VO.
- Expose `MonetaryAmount` (not concrete `Money`) at module boundaries and use `isEqualTo()` in domain checks and tests.
- Centralize fee, tax, and payout rounding (`HALF_EVEN`, `HALF_UP`, `DOWN`) inside `MonetaryOperator` definitions and test 0-, 2-, and 3-decimal currencies plus `.5` midpoints.
- Store amounts in separate `DECIMAL` and `VARCHAR(3)` columns via `@Embeddable`, and enforce `WHERE currency = ?` or `GROUP BY currency` on every SQL aggregate.
- Pin the JSON schema with `jackson-datatype-money` or a custom serializer so Moneta internals never leak and JS clients don't lose precision.

### References

{% linkpreview "https://jcp.org/en/jsr/detail?id=354" %}

{% linkpreview "https://github.com/JavaMoney/jsr354-ri" %}

{% linkpreview "https://github.com/zalando/jackson-datatype-money" %}
