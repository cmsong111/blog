---
title: "Jakarta Bean Validation internals and Spring validation paths"
description: "Explore Jakarta Validation 3.1, Hibernate Validator caching, Spring 6.1+ exceptions, cross-field constraints, EL security, and Kotlin @field: targets."
date: 2026-11-04 09:00:00 +0900
tags: [java, jsr, jakarta-ee, spring]
alt_url: /posts/jsr-380-jakarta-bean-validation/
mermaid: true
---

> Annotations like `@NotBlank`, `@Email`, and `@Valid` in Spring Boot come from the Jakarta Bean Validation specification, not from Spring itself. This post covers how Jakarta Validation 3.0 and 3.1 work under Hibernate Validator, how Spring 6.1+ changes controller validation exceptions, and how to handle cross-field rules, EL injection security, and Kotlin's `@field:` target pitfall.

> The examples target **Spring Boot 3.4 (Spring Framework 6.2), Jakarta Validation 3.0 / 3.1, and Hibernate Validator 8.x**.
{: .prompt-info }

## 1. From JSR-303 to Jakarta Validation 3.1 and provider architecture

Repeating `if (request.getName() == null || request.getName().isBlank())` at the top of every controller and service method buries business rules under defensive boilerplate. Worse, once validation logic spreads across controllers, services, and batch jobs, the same field quickly drifts into inconsistent rules across endpoints. Java's Bean Validation specification solves this by attaching declarative constraints directly to the data model so any entry point can enforce the same contract.

Tracing the specification across releases shows how it absorbed new Java language features and runtime shifts over time. For the broader history of how JCP specifications transitioned into Eclipse Jakarta EE, see [my overview of JCP, JSR, JEP, and Jakarta EE](/en/posts/jcp-jsr-jep-jakarta-ee-overview/).

| Specification / Version | Package | Java Baseline | Key Additions |
| :--- | :--- | :--- | :--- |
| **JSR-303** (Bean Validation 1.0) | `javax.validation` | Java 5+ | Standard property- and class-level constraint annotations |
| **JSR-349** (Bean Validation 1.1) | `javax.validation` | Java 6+ | Method parameter, return value, and constructor validation plus CDI integration |
| **JSR-380** (Bean Validation 2.0) | `javax.validation` | Java 8+ | `java.time` (`@Past`, `@Future`), `Optional`, and container element constraints (`List<@NotBlank String>`) |
| **Jakarta Validation 3.0** | `jakarta.validation` | Java 8+ | Namespace move to `jakarta.validation` under Eclipse Foundation (Spring Boot 3.x default) |
| **Jakarta Validation 3.1** | `jakarta.validation` | Java 17+ | Jakarta EE 11 alignment, `record` component polish, and removal of deprecated APIs |

The first architectural detail to keep straight is that `jakarta.validation` is strictly an API module containing interfaces and annotations. A separate provider discovers and evaluates constraints at runtime via Java's `ServiceLoader` SPI. In Spring Boot, adding `spring-boot-starter-validation` pulls in **Hibernate Validator**—the reference implementation—along with a Jakarta Expression Language implementation for message interpolation. Since Spring Boot 2.3, `spring-boot-starter-web` no longer includes the validation starter transitively, so you must declare it explicitly in your build file.

```mermaid
flowchart TD
    App["Application DTOs and services<br/>(@NotBlank, @Valid)"] -->|"Depends on standard API"| Spec["Jakarta Validation API<br/>(jakarta.validation-api)"]
    Spec -.->|"Discovered via ServiceLoader SPI"| Impl["Hibernate Validator<br/>(Reference implementation)"]
    Boot["Spring Boot AutoConfiguration<br/>(LocalValidatorFactoryBean)"] -->|"Registers singleton Validator bean"| Impl
```

Because your domain DTOs and controllers depend only on `jakarta.validation`, upgrading the provider doesn't force edits across request models. Mixing in provider-specific annotations from `org.hibernate.validator.constraints`—such as `@Length` or `@Range`—couples your models to Hibernate Validator. Stick to standard annotations like `@Size`, `@Min`, and `@Max` whenever they express the same rule.

```kotlin
// build.gradle.kts
dependencies {
    implementation("org.springframework.boot:spring-boot-starter-web")
    // Brings in jakarta.validation-api, hibernate-validator, and EL engine
    implementation("org.springframework.boot:spring-boot-starter-validation")
}
```

---

## 2. Inside Hibernate Validator: ValidatorFactory and caching

Because validation looks like magic driven by annotations, developers sometimes assume Hibernate Validator reflects over classes and allocates new validator objects on every HTTP request. In practice, Hibernate Validator pushes bootstrap cost into startup and relies on two internal caching layers to keep per-request validation fast.

Everything starts with `ValidatorFactory`. Spring Boot's `ValidationAutoConfiguration` registers `LocalValidatorFactoryBean` as a singleton bean. That bean initializes Hibernate Validator's `ValidatorFactoryImpl` once and exposes a thread-safe `Validator` instance shared across the whole application. Never call `Validation.buildDefaultValidatorFactory()` inside a request handler or helper method. Every call triggers `ServiceLoader` discovery, parses `META-INF/validation.xml`, and rebuilds the expression factory, burning CPU and heap on every request.

Inside an initialized `ValidatorFactory`, two caches do the heavy lifting:

1. **`BeanMetaDataManager` (metadata cache)**: The first time Hibernate Validator sees a DTO class, it inspects fields, getters, constructors, supertypes, `@Valid` cascading points, and default group sequences via reflection. It compiles that graph into an immutable `BeanMetaData` object and caches it per class. Subsequent requests for the same type walk the cached metadata tree without repeating reflection scans.
2. **`ConstraintValidatorManager` (validator instance cache)**: Hibernate Validator caches initialized `ConstraintValidator` instances in a `ConcurrentHashMap`-backed store keyed by the constraint descriptor and target value type. It calls `initialize()` once per key and reuses the instance across validations.

That second cache carries a direct concurrency consequence: **a cached `ConstraintValidator` acts like a singleton called concurrently by multiple request threads.** Storing mutable per-request state on instance fields—such as a temporary list or counter updated inside `isValid()`—causes race conditions under load. Reading annotation attributes into effectively immutable fields during `initialize()` is safe; mutating instance fields during `isValid()` isn't.

If you run high-throughput batch ingestion or internal pipelines where you only need to reject invalid payloads immediately, Hibernate Validator supports `failFast` mode (`hibernate.validator.fail_fast=true`). By default (`false`), the engine evaluates every constraint on the object graph so API clients receive all field errors in one response. Enabling `failFast` aborts on the first violation. Keep the default for user-facing REST APIs so forms can highlight every invalid field at once, and reserve `failFast` for internal streams where the first failure discards the record anyway.

---

## 3. @Valid vs @Validated and Spring 6.1+ validation exceptions

One of the most frequent sources of unexpected 400 or 500 responses in Spring Boot is confusing Jakarta's `@Valid` with Spring's `@Validated`. **Spring Framework 6.1 (Spring Boot 3.2) added built-in MVC method validation through `HandlerMethodValidator`**, which introduced a third exception type that older guides don't cover.

A Spring web application now validates inputs through three distinct paths. To see how these MVC resolution steps sit behind Servlet filters and Spring interceptors, check [my breakdown of Jakarta Servlet filters and Spring interceptors](/en/posts/jsr-340-jakarta-servlet-filter-vs-interceptor/).

```mermaid
flowchart TD
    Req["Incoming HTTP request"] --> DS["DispatcherServlet"]
    DS -->|"@RequestBody + @Valid/@Validated"| Body["RequestResponseBodyMethodProcessor"]
    Body -->|"Fails (HTTP 400)"| Ex1["MethodArgumentNotValidException"]
    DS -->|"Spring 6.1+ controller param constraints"| HMV["HandlerMethodValidator (Built-in)"]
    HMV -->|"Fails (HTTP 400)"| Ex2["HandlerMethodValidationException"]
    Svc["@Validated service bean call"] --> AOP["MethodValidationInterceptor (AOP)"]
    AOP -->|"Fails (HTTP 500 if unhandled)"| Ex3["ConstraintViolationException"]
```

Here is how those three execution paths compare when deciding where to place annotations and how to map errors:

| Aspect | `@Valid` on `@RequestBody` | Spring 6.1+ built-in MVC validation | `@Validated` AOP proxy validation |
| :--- | :--- | :--- | :--- |
| **Execution engine** | `RequestResponseBodyMethodProcessor` + `DataBinder` | `HandlerMethodValidator` (no proxy needed) | `MethodValidationPostProcessor` + `MethodValidationInterceptor` |
| **Target location** | `@RequestBody`, `@ModelAttribute` objects and nested fields | Controller `@RequestParam`, `@PathVariable`, `@RequestHeader`, `List<@Valid ...>` | `@Service`, `@Component`, or controllers explicitly annotated at class level |
| **Nested cascading** | **Supported** via `@Valid` on nested fields | **Supported** via `@Valid` on parameter elements | Supported when combined with `@Valid` on parameters |
| **Validation groups** | Not supported (`Default` group only) | Works with `@Validated(Group.class)` | **Supported** via `@Validated(Create.class)` |
| **Self-invocation bypass** | No | No | **Yes** (internal calls bypass the AOP proxy) |
| **Default exception** | `MethodArgumentNotValidException` | `HandlerMethodValidationException` | `ConstraintViolationException` |

The practical shift in Spring Boot 3.2+ happens when you put constraints directly on controller parameters—like `@RequestParam @Min(1) int page`—without adding `@Validated` to the controller class. In older Spring Boot versions, that constraint did nothing unless you added class-level `@Validated`, which wrapped the controller in an AOP proxy and threw `ConstraintViolationException`. In Spring 6.1+, `HandlerMethodValidator` checks those parameters directly inside MVC and throws `HandlerMethodValidationException`. If you still leave class-level `@Validated` on the controller, `MethodValidationPostProcessor` wraps it in an AOP proxy and routes failures back to `ConstraintViolationException`.

> Warning: After upgrading to Spring Boot 3.2+, if your `@RestControllerAdvice` only handles `MethodArgumentNotValidException` and `ConstraintViolationException`, built-in controller validation failures throwing `HandlerMethodValidationException` fall through to Spring's default 400 handler and break your team's error response schema. Handle all three exceptions explicitly and verify each path in tests.
{: .prompt-warning }

```java
// src/main/java/com/example/reservation/error/GlobalValidationExceptionHandler.java
package com.example.reservation.error;

import jakarta.validation.ConstraintViolationException;
import org.springframework.http.HttpStatus;
import org.springframework.http.ProblemDetail;
import org.springframework.web.bind.MethodArgumentNotValidException;
import org.springframework.web.bind.annotation.ExceptionHandler;
import org.springframework.web.bind.annotation.RestControllerAdvice;
import org.springframework.web.method.annotation.HandlerMethodValidationException;

import java.util.List;

@RestControllerAdvice
public class GlobalValidationExceptionHandler {

    @ExceptionHandler(MethodArgumentNotValidException.class)
    public ProblemDetail handleBodyValidation(MethodArgumentNotValidException ex) {
        List<String> errors = ex.getBindingResult().getFieldErrors().stream()
            .map(err -> err.getField() + ": " + err.getDefaultMessage())
            .toList();
        return buildProblem("Request body validation failed.", errors);
    }

    @ExceptionHandler(HandlerMethodValidationException.class)
    public ProblemDetail handleMethodValidation(HandlerMethodValidationException ex) {
        List<String> errors = ex.getParameterValidationResults().stream()
            .flatMap(result -> result.getResolvableErrors().stream()
                .map(err -> result.getMethodParameter().getParameterName() + ": " + err.getDefaultMessage()))
            .toList();
        return buildProblem("Request parameter validation failed.", errors);
    }

    @ExceptionHandler(ConstraintViolationException.class)
    public ProblemDetail handleConstraintViolation(ConstraintViolationException ex) {
        List<String> errors = ex.getConstraintViolations().stream()
            .map(v -> v.getPropertyPath() + ": " + v.getMessage())
            .toList();
        return buildProblem("Constraint validation failed.", errors);
    }

    private ProblemDetail buildProblem(String detail, List<String> errors) {
        ProblemDetail problem = ProblemDetail.forStatusAndDetail(HttpStatus.BAD_REQUEST, detail);
        problem.setProperty("errors", errors);
        return problem;
    }
}
```

---

## 4. Container element constraints and ValueExtractor

In Bean Validation 1.x, checking whether individual strings inside a `List<String>` were blank required a custom validator or manual stream loops in the service layer. JSR-380 (Bean Validation 2.0) adopted Java 8's `ElementType.TYPE_USE` annotations so you can place constraints directly on generic type arguments.

Expressions like `List<@NotBlank @Email String>`, `Map<@NotBlank String, @Positive Integer>`, and `Optional<@Size(max = 200) String>` work out of the box. Under the hood, Hibernate Validator drives this behavior through the **`ValueExtractor` SPI**.

When the engine encounters a container type, it looks up a matching `ValueExtractor`, unwraps each element or entry, runs the declared constraints against the extracted values, and records the container index or map key in the violation's `PropertyPath`. Hibernate Validator ships with built-in extractors for `Iterable`, `List`, `Map` (separate extractors for keys and values), `Optional`, `OptionalInt`, `OptionalLong`, and `OptionalDouble`. If your codebase uses a custom wrapper type like `Result<T>`, you can implement `ValueExtractor<Result<@ExtractedValue ?>>` and register it so Bean Validation unwraps it automatically.

Keep container-level constraints distinct from element-level constraints. Putting `@NotEmpty` on a `List` checks whether the list itself is null or empty; placing `@NotBlank` or `@Valid` inside the type argument checks each individual item.

```java
// src/main/java/com/example/reservation/dto/BulkReservationRequest.java
package com.example.reservation.dto;

import jakarta.validation.Valid;
import jakarta.validation.constraints.*;
import java.util.List;
import java.util.Map;
import java.util.Optional;

public record BulkReservationRequest(
    @NotEmpty(message = "Provide at least one attendee email.")
    @Size(max = 20, message = "A reservation supports at most 20 attendees.")
    List<@NotBlank @Email String> attendeeEmails,

    @NotNull
    Map<@NotBlank String, @Valid EquipmentOption> equipmentByCode,

    Optional<@Size(max = 300) String> note
) {
    public record EquipmentOption(
        @Positive(message = "Quantity must be at least 1.")
        int quantity
    ) {}
}
```

If the second attendee email is malformed or the `"projector"` entry has a quantity of `0`, Hibernate Validator reports exact paths like `attendeeEmails[1]` and `equipmentByCode[projector].quantity`. Frontend forms can bind those paths straight to the exact input field in a dynamic list without custom error parsing.

One subtle point is `@Valid List<Item>` versus `List<@Valid Item>`. Bean Validation 2.0+ cascades both forms for lists, but for maps it's ambiguous whether `@Valid` applies to keys or values. Writing `List<@Valid Item>` and `Map<String, @Valid EquipmentOption>` keeps cascading explicit across every container type. Also remember that when a controller accepts a top-level `@RequestBody List<@Valid Item>` directly, Spring 6.1+ validates it through `HandlerMethodValidator`—so make sure your `HandlerMethodValidationException` handler is wired up.

---

## 5. Validation groups, @GroupSequence, and when to split DTOs

Sometimes teams reuse one DTO across `POST` creation and `PUT` updates—requiring `reservationId` to be null on create and non-null on update. Jakarta Validation supports this via marker interfaces called **Validation Groups**, which Spring activates through `@Validated(Group.class)`.

The most common trap with groups is the implicit **`Default` group (`jakarta.validation.groups.Default`)**. Every constraint without an explicit `groups` attribute belongs to `Default`. If you annotate a controller parameter with `@Validated(ReservationGroups.Create.class)`, Hibernate Validator runs only constraints assigned to `Create` and **silently skips every `@NotBlank` or `@Positive` constraint left in `Default`**. Either make your marker interface extend `Default` (`interface Create extends Default {}`) or pass `@Validated({Default.class, Create.class})` explicitly.

When constraints have a natural order, **`@GroupSequence`** lets you enforce step-by-step evaluation with short-circuiting. If any constraint in the first group (`BasicChecks`) fails, Hibernate Validator stops immediately and skips later groups (`ExtendedChecks`). That prevents noisy secondary errors when basic required fields are already missing.

```java
// src/main/java/com/example/reservation/dto/ReservationGroups.java
package com.example.reservation.dto;

import jakarta.validation.GroupSequence;
import jakarta.validation.groups.Default;

public interface ReservationGroups {
    interface BasicChecks extends Default {}
    interface ExtendedChecks {}

    // Stops immediately if any BasicChecks constraint fails.
    @GroupSequence({BasicChecks.class, ExtendedChecks.class})
    interface OrderedCreate {}
}
```

```java
// src/main/java/com/example/reservation/dto/ReservationCreateRequest.java
package com.example.reservation.dto;

import jakarta.validation.constraints.*;
import java.time.LocalDateTime;

@ValidTimeRange(groups = ReservationGroups.ExtendedChecks.class)
public record ReservationCreateRequest(
    @NotBlank(groups = ReservationGroups.BasicChecks.class)
    String roomCode,

    @NotNull(groups = ReservationGroups.BasicChecks.class)
    @Future(groups = ReservationGroups.BasicChecks.class)
    LocalDateTime startTime,

    @NotNull(groups = ReservationGroups.BasicChecks.class)
    @Future(groups = ReservationGroups.BasicChecks.class)
    LocalDateTime endTime
) {}
```

Knowing when **not** to use validation groups saves far more maintenance pain than memorizing group syntax:

| Scenario | Recommended Design | Why |
| :--- | :--- | :--- |
| Different API contracts (`POST` create vs `PUT`/`PATCH` update) | **Split into separate DTOs** (`CreateRequest`, `UpdateRequest`) | As soon as 2–3 fields diverge, group matrices make DTOs hard to read and pollute generated OpenAPI schemas |
| Enforcing cheap null/format checks before cross-field checks | **Use `@GroupSequence`** | Cleanly short-circuits dependent checks within a single payload |
| Multi-step wizard forms accumulating fields on one model | **Use Validation Groups** | Fits a single state object that activates more rules at each step |

Sharing one DTO across create and update endpoints usually backfires in REST APIs: OpenAPI documentation exposes an irrelevant `id` field on `POST`, and developers constantly forget to add a new group to every field. Split DTOs whenever API contracts differ, and reserve groups for `@GroupSequence` ordering or true multi-step forms.

---

## 6. Custom cross-field constraints and EL injection security

Single-field format checks (like matching `ROOM-000`) are easy, but real APIs often need **cross-field invariants**—such as verifying that `startTime` comes before `endTime`, or that a discount doesn't exceed the order subtotal. You express those rules with a class-level (`ElementType.TYPE`) `@Constraint` annotation and a matching `ConstraintValidator`.

```java
// src/main/java/com/example/reservation/validation/ValidTimeRange.java
package com.example.reservation.validation;

import jakarta.validation.Constraint;
import jakarta.validation.Payload;
import java.lang.annotation.*;

@Documented
@Constraint(validatedBy = ValidTimeRangeValidator.class)
@Target(ElementType.TYPE)
@Retention(RetentionPolicy.RUNTIME)
public @interface ValidTimeRange {

    String message() default "End time must be after start time.";

    Class<?>[] groups() default {};

    Class<? extends Payload>[] payload() default {};
}
```

```java
// src/main/java/com/example/reservation/validation/ValidTimeRangeValidator.java
package com.example.reservation.validation;

import com.example.reservation.dto.ReservationCreateRequest;
import jakarta.validation.ConstraintValidator;
import jakarta.validation.ConstraintValidatorContext;
import org.hibernate.validator.constraintvalidation.HibernateConstraintValidatorContext;

public class ValidTimeRangeValidator
    implements ConstraintValidator<ValidTimeRange, ReservationCreateRequest> {

    @Override
    public boolean isValid(ReservationCreateRequest value, ConstraintValidatorContext context) {
        if (value == null || value.startTime() == null || value.endTime() == null) {
            return true; // Delegate null checks to @NotNull to avoid duplicate errors.
        }
        if (value.startTime().isBefore(value.endTime())) {
            return true;
        }

        // Attach the violation to endTime instead of a global object error.
        context.disableDefaultConstraintViolation();
        HibernateConstraintValidatorContext hibernateContext =
            context.unwrap(HibernateConstraintValidatorContext.class);
        hibernateContext
            .addMessageParameter("start", value.startTime())
            .addMessageParameter("end", value.endTime())
            .buildConstraintViolationWithTemplate(
                "End time ({end}) must be after start time ({start})."
            )
            .addPropertyNode("endTime")
            .addConstraintViolation();
        return false;
    }
}
```

Two design details matter here. First, calling `addPropertyNode("endTime")` turns a class-level `ObjectError` into a `FieldError` bound to `endTime`, so `GlobalValidationExceptionHandler` collects it uniformly through `getFieldErrors()` and clients can highlight the exact field. Second, returning `true` when either timestamp is null keeps nullability delegated to `@NotNull`.

Now for a security pitfall that has caused real remote code execution vulnerabilities (the CVE-2020-10693 class): **Jakarta Expression Language (EL) injection in `MessageInterpolator`**. Hibernate Validator's default `ResourceBundleMessageInterpolator` evaluates `${...}` expressions inside message templates using Jakarta EL. If a custom validator concatenates untrusted user input directly into the template string:

```java
// Vulnerable: untrusted userInput is parsed as a Jakarta EL expression.
context.buildConstraintViolationWithTemplate("Invalid room code: " + userInput)
    .addConstraintViolation();
```

An attacker sending a `${...}` payload in `userInput` can trigger arbitrary expression evaluation on the server the moment validation fails and formats the message.

> Warning: Never concatenate untrusted user input into the template passed to `buildConstraintViolationWithTemplate()`. When you need dynamic values in an error message, bind them through `HibernateConstraintValidatorContext.addMessageParameter("key", value)` with `{key}` placeholders as shown above. Message parameters are substituted as plain text and aren't evaluated by the EL engine.
{: .prompt-warning }

If your application doesn't need EL expressions in validation messages at all, disable EL interpolation globally by configuring `ParameterMessageInterpolator`. It resolves `{key}` resource bundle placeholders safely while ignoring `${...}` EL syntax completely.

```java
// src/main/java/com/example/reservation/config/ValidationSecurityConfig.java
package com.example.reservation.config;

import org.hibernate.validator.messageinterpolation.ParameterMessageInterpolator;
import org.springframework.boot.autoconfigure.validation.ValidationConfigurationCustomizer;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;

@Configuration
public class ValidationSecurityConfig {

    @Bean
    public ValidationConfigurationCustomizer disableElInterpolation() {
        return configuration ->
            configuration.messageInterpolator(new ParameterMessageInterpolator());
    }
}
```

One more boundary check: Spring's `SpringConstraintValidatorFactory` supports constructor injection inside `ConstraintValidator`, which makes it tempting to inject a `Repository` and query the database during DTO validation. Avoid doing that. Database lookups inside constraint validators trigger hidden queries during request binding, run outside the service's transaction boundary (opening TOCTOU race conditions), and force database mocks into simple DTO unit tests. Keep Bean Validation focused on pure input syntax, ranges, and intra-object invariants; enforce uniqueness, ownership, and state-dependent rules in the service or domain layer.

---

## 7. Kotlin data class @field: pitfalls and production checklist

In Kotlin + Spring Boot projects, the classic Bean Validation bug goes like this: you add `@NotBlank` to a `data class` property, send an empty string in JSON, and Spring happily accepts the request with zero errors. The culprit is Kotlin's default annotation use-site target order on primary constructor properties.

When you omit an explicit use-site target in a Kotlin primary constructor, the compiler picks the first applicable target in this order: **`param` → `property` → `field`**. Because Jakarta Validation annotations (`@NotBlank`, `@Size`, `@Email`, `@Positive`, `@Valid`) include `ElementType.PARAMETER` in their `@Target` declaration to support method-parameter validation, Kotlin attaches them to the constructor parameter (`param`)—not the backing field or getter.

```kotlin
// Broken: @NotBlank attaches to the constructor parameter (param), not the field.
data class BrokenRoomRequest(
    @NotBlank
    val roomCode: String,

    @Positive
    val capacity: Int
)
```

When Jackson deserializes JSON into `BrokenRoomRequest`, the object is already constructed by the time Spring's `DataBinder` calls `Validator.validate(target)`. Hibernate Validator inspects **fields and getters**, so annotations sitting only on the constructor parameter are completely ignored. Java `record` types don't hit this trap because the Java Language Specification automatically propagates record component annotations to the backing field, accessor method, and constructor parameter. In a Kotlin `data class`, you must add `@field:` (or `@get:` for interface and computed properties) explicitly.

```kotlin
// src/main/kotlin/com/example/reservation/dto/RoomCreateRequest.kt
package com.example.reservation.dto

import jakarta.validation.Valid
import jakarta.validation.constraints.*

data class RoomCreateRequest(
    @field:NotBlank(message = "Room code is required.")
    @field:Pattern(regexp = "^ROOM-\\d{3}$", message = "Use the ROOM-000 format.")
    val roomCode: String,

    @field:Positive(message = "Capacity must be at least 1.")
    val capacity: Int,

    @field:NotEmpty
    // TYPE_USE constraints attach directly to the type argument without @field:.
    val tags: List<@NotBlank String>,

    @field:Valid
    @field:NotNull
    val host: HostInfo
) {
    data class HostInfo(
        @field:NotBlank
        val name: String
    )
}
```

Kotlin 2.2 introduced the `-Xannotation-default-target=param-property` compiler flag to propagate annotations to both the constructor parameter and the property/backing field by default. Even with that option available, explicit `@field:` targets on DTO properties (and direct `TYPE_USE` annotations on `List<@NotBlank String>`) remain clear across multi-module builds where compiler flags may differ. For related nullability annotation boundaries between Java and Kotlin, see [my note on JSR-305 to JSpecify nullability](/en/posts/jsr-305-to-jspecify-java-nullability/).

Before shipping a new service or upgrading Spring Boot, run through these five checks alongside direct `Validator.validate()` unit tests and `@WebMvcTest` `MockMvc` tests:

1. **Keep `ValidatorFactory` as a singleton**: Inject Spring's `Validator` bean instead of calling `Validation.buildDefaultValidatorFactory()` inside request paths.
2. **Handle all three validation exceptions**: Map `MethodArgumentNotValidException`, `HandlerMethodValidationException` (Spring 6.1+), and `ConstraintViolationException` to one consistent 400 error schema in `@RestControllerAdvice`.
3. **Prefer separate DTOs over group matrices**: Split `Create` and `Update` payloads when contracts differ, and always test that `Default`-group constraints aren't silently skipped when you do use groups.
4. **Block EL injection**: Never concatenate user input into `buildConstraintViolationWithTemplate()`; use `addMessageParameter()` or register `ParameterMessageInterpolator` globally.
5. **Test Kotlin DTO failures in CI**: Write at least one failing `Validator.validate()` test per Kotlin `data class` DTO so a missing `@field:` target fails the build immediately.

### References

{% linkpreview "https://jakarta.ee/specifications/bean-validation/3.1/" %}

{% linkpreview "https://docs.jboss.org/hibernate/stable/validator/reference/en-US/html_single/" %}

{% linkpreview "https://docs.spring.io/spring-framework/reference/core/validation/beanvalidation.html" %}
