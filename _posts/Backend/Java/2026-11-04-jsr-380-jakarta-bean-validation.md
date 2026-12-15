---
title: "Jakarta Bean Validation(JSR-380) 내부 동작과 Spring 검증 설계"
description: "Jakarta Validation 3.1과 Hibernate Validator 캐싱, Spring 6.1+ 예외 분기, Cross-field 제약, EL 인젝션 보안, Kotlin @field: 함정을 정리합니다."
date: 2026-11-04 09:00:00 +0900
tags: [java, jsr, jakarta-ee, spring]
alt_url: /en/posts/jsr-380-jakarta-bean-validation/
mermaid: true
---

> Spring Boot의 `@NotBlank`, `@Email`, `@Valid`는 프레임워크 전용 기능이 아니라 자바 표준 Jakarta Bean Validation 스펙입니다. Jakarta Validation 3.1과 Hibernate Validator 캐싱, Spring 6.1+ 예외 분기, Cross-field 제약과 EL 인젝션 보안, Kotlin `@field:` 함정을 정리합니다.

> 본 문서는 **Spring Boot 3.4(Spring Framework 6.2) / Jakarta Validation 3.0·3.1 / Hibernate Validator 8.x** 환경을 기준으로 작성되었습니다.
{: .prompt-info }

## 1. Bean Validation 표준의 진화와 Jakarta Validation 3.1 구조

컨트롤러와 서비스 앞단에 `if (name == null || name.isBlank())` 같은 조건문을 반복하면 핵심 로직이 흐려지고, 계층마다 검증 기준이 어긋나기 쉽습니다. Bean Validation은 데이터 모델에 제약을 선언적으로 붙여 중복을 줄입니다. JCP에서 Jakarta EE로의 전환 배경은 [JCP, JSR, JEP, Jakarta EE 표준 체계 정리](/posts/jcp-jsr-jep-jakarta-ee-overview/)에 정리되어 있습니다.

| 스펙 / 버전 | 패키지 | 자바 | 핵심 변화 |
| :--- | :--- | :--- | :--- |
| **JSR-303** (1.0) | `javax.validation` | 5+ | 프로퍼티·클래스 제약 어노테이션 표준화 |
| **JSR-349** (1.1) | `javax.validation` | 6+ | 메서드 파라미터·반환값·생성자 검증, CDI 통합 |
| **JSR-380** (2.0) | `javax.validation` | 8+ | `java.time`, `Optional`, 컨테이너 요소 제약(`List<@NotBlank String>`) |
| **Jakarta Validation 3.0** | `jakarta.validation` | 8+ | `jakarta` 네임스페이스 전환 (Spring Boot 3.x 기본) |
| **Jakarta Validation 3.1** | `jakarta.validation` | 17+ | Jakarta EE 11 대응, `record` 친화성 및 deprecated 정리 |

`jakarta.validation`은 **인터페이스와 어노테이션만 정의하는 명세(API)**입니다. 실제 검증은 `ServiceLoader` SPI로 탐색되는 구현체가 맡으며, Spring Boot에서 `spring-boot-starter-validation`을 추가하면 참조 구현체 **Hibernate Validator**와 EL 엔진이 함께 들어옵니다. Spring Boot 2.3부터 웹 스타터에 기본 포함되지 않으므로 명시적으로 선언해야 합니다.

```mermaid
flowchart TD
    App["애플리케이션 DTO·서비스<br/>(@NotBlank, @Valid)"] -->|"표준 API 의존"| Spec["Jakarta Validation API<br/>(jakarta.validation-api)"]
    Spec -.->|"SPI / ServiceLoader 탐색"| Impl["Hibernate Validator<br/>(참조 구현체 엔진)"]
    Boot["Spring Boot AutoConfiguration<br/>(LocalValidatorFactoryBean)"] -->|"싱글톤 Validator 빈 등록"| Impl
```

DTO가 `jakarta.validation`에만 의존하면 구현체 업그레이드에도 모델 코드가 안전합니다. `org.hibernate.validator.constraints`의 `@Length`·`@Range` 대신 표준 `@Size`·`@Min`·`@Max`를 우선 사용합니다.

```kotlin
// build.gradle.kts
dependencies {
    implementation("org.springframework.boot:spring-boot-starter-web")
    // jakarta.validation-api + hibernate-validator + EL 엔진 포함
    implementation("org.springframework.boot:spring-boot-starter-validation")
}
```

---

## 2. Hibernate Validator 내부 엔진과 메타데이터·검증기 캐싱

어노테이션 검증이 요청마다 리플렉션과 검증기 생성을 반복한다고 오해하기 쉽지만, Hibernate Validator는 부트스트랩 비용을 초기 1회로 몰아넣고 런타임에 두 캐시로 오버헤드를 줄입니다.

진입점은 `ValidatorFactory`입니다. Spring Boot는 `LocalValidatorFactoryBean`을 싱글톤으로 등록해 스레드 안전한 `Validator`를 공유합니다. 요청 경로에서 `Validation.buildDefaultValidatorFactory()`를 매번 호출하면 SPI 탐색과 `validation.xml` 파싱이 반복되므로 절대 피해야 합니다.

`ValidatorFactory` 내부에서는 두 캐시가 동작합니다.

1. **`BeanMetaDataManager`**: DTO를 처음 검증할 때 리플렉션으로 필드·게터·`@Valid` 연쇄·그룹 시퀀스를 분석해 불변 `BeanMetaData`로 캐싱합니다. 이후 요청은 리플렉션 없이 캐시 트리를 순회합니다.
2. **`ConstraintValidatorManager`**: 제약 어노테이션과 대상 타입 조합을 키로 `ConstraintValidator`를 `initialize()`한 뒤 `ConcurrentHashMap`에 캐싱해 재사용합니다.

따라서 **캐시된 `ConstraintValidator`는 여러 요청 스레드가 동시에 `isValid()`를 호출하는 싱글톤처럼 동작합니다.** `initialize()`에서 불변 필드를 읽는 것은 안전하지만 `isValid()`에서 인스턴스 필드를 변경하면 레이스 컨디션이 발생합니다.

대량 배치처럼 첫 오류만으로 입력을 즉시 폐기하는 경로에서는 `hibernate.validator.fail_fast=true`를 고려할 수 있습니다. 일반 REST API는 모든 오류를 한 번에 반환하는 기본값(`false`)을 유지하는 편이 폼 UX에 유리합니다.

---

## 3. @Valid와 @Validated의 실행 경로와 Spring 6.1+ 예외 분기

표준 `@Valid`와 Spring `@Validated`의 실행 경로를 혼동하면 예외 처리가 누락됩니다. 특히 **Spring Framework 6.1(Spring Boot 3.2)부터 컨트롤러 파라미터에 내장 `HandlerMethodValidator`가 도입**되어 기존과 다른 예외가 발생합니다. 요청 앞단 흐름은 [JSR-340 Servlet Filter와 Spring Interceptor 구조](/posts/jsr-340-jakarta-servlet-filter-vs-interceptor/)를 참고합니다.

```mermaid
flowchart TD
    Req["HTTP 요청 수신"] --> DS["DispatcherServlet"]
    DS -->|"@RequestBody + @Valid/@Validated"| Body["RequestResponseBodyMethodProcessor"]
    Body -->|"실패 (HTTP 400)"| Ex1["MethodArgumentNotValidException"]
    DS -->|"Spring 6.1+ 컨트롤러 파라미터 제약"| HMV["HandlerMethodValidator (내장)"]
    HMV -->|"실패 (HTTP 400)"| Ex2["HandlerMethodValidationException"]
    Svc["@Validated 서비스 빈 호출"] --> AOP["MethodValidationInterceptor (AOP)"]
    AOP -->|"실패 (미처리 시 HTTP 500)"| Ex3["ConstraintViolationException"]
```

세 경로의 차이는 다음과 같습니다.

| 비교 항목 | `@Valid` (`@RequestBody`) | Spring 6.1+ 내장 MVC 검증 | `@Validated` (AOP 프록시) |
| :--- | :--- | :--- | :--- |
| **실행 주체** | `RequestResponseBodyMethodProcessor` | `HandlerMethodValidator` | `MethodValidationPostProcessor` + `Interceptor` |
| **적용 대상** | `@RequestBody`, `@ModelAttribute` | `@RequestParam`, `@PathVariable`, `List<@Valid ...>` | `@Service` 빈 메서드 또는 `@Validated` 클래스 |
| **중첩 연쇄** | **지원** (`@Valid` 필드) | **지원** (파라미터 내부 `@Valid`) | 파라미터 `@Valid` 병행 시 지원 |
| **그룹 지정** | 미지원 (`Default`만 실행) | `@Validated(Group.class)` 결합 가능 | **지원** |
| **Self-invocation** | 영향 없음 | 영향 없음 | **프록시 우회로 검증 생략** |
| **발생 예외** | `MethodArgumentNotValidException` | `HandlerMethodValidationException` | `ConstraintViolationException` |

Spring Boot 3.2+에서 클래스 `@Validated` 없이 `@RequestParam @Min(1) int page`를 선언하면 `HandlerMethodValidator`가 프록시 없이 검증하고 `HandlerMethodValidationException`을 던집니다. 클래스에 `@Validated`를 두면 `MethodValidationPostProcessor` AOP 프록시가 개입해 `ConstraintViolationException`이 발생합니다.

> 주의: `@RestControllerAdvice`에 `HandlerMethodValidationException`을 빠뜨리면 공통 400 응답 스키마와 어긋날 수 있으므로 세 예외를 모두 매핑해야 합니다.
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
        return buildProblem("요청 본문 검증에 실패했습니다.", errors);
    }

    @ExceptionHandler(HandlerMethodValidationException.class)
    public ProblemDetail handleMethodValidation(HandlerMethodValidationException ex) {
        List<String> errors = ex.getParameterValidationResults().stream()
            .flatMap(result -> result.getResolvableErrors().stream()
                .map(err -> result.getMethodParameter().getParameterName() + ": " + err.getDefaultMessage()))
            .toList();
        return buildProblem("요청 파라미터 검증에 실패했습니다.", errors);
    }

    @ExceptionHandler(ConstraintViolationException.class)
    public ProblemDetail handleConstraintViolation(ConstraintViolationException ex) {
        List<String> errors = ex.getConstraintViolations().stream()
            .map(v -> v.getPropertyPath() + ": " + v.getMessage())
            .toList();
        return buildProblem("제약 조건 검증에 실패했습니다.", errors);
    }

    private ProblemDetail buildProblem(String detail, List<String> errors) {
        ProblemDetail problem = ProblemDetail.forStatusAndDetail(HttpStatus.BAD_REQUEST, detail);
        problem.setProperty("errors", errors);
        return problem;
    }
}
```

---

## 4. 컨테이너 요소 제약과 ValueExtractor 동작 원리

JSR-380부터 Java 8 `ElementType.TYPE_USE`를 활용해 `List<@NotBlank @Email String>`, `Map<@NotBlank String, @Positive Integer>`, `Optional<@Size(max = 200) String>`처럼 제네릭 타입 인자에 제약을 직접 붙일 수 있습니다.

내부 핵심은 **`ValueExtractor` SPI**입니다. Hibernate Validator는 컨테이너에 매핑된 `ValueExtractor`로 요소를 꺼내 검증하고 인덱스나 키를 `PropertyPath`에 기록합니다. `Iterable`, `List`, `Map`, `Optional` 계열은 기본 제공되며, 커스텀 래퍼(`Result<T>`)도 `ValueExtractor`를 등록하면 자동 언래핑됩니다. 컨테이너 자체 제약(`@NotEmpty`)과 요소 제약(`@NotBlank`, `@Valid`)은 역할이 다릅니다.

```java
// src/main/java/com/example/reservation/dto/BulkReservationRequest.java
package com.example.reservation.dto;

import jakarta.validation.Valid;
import jakarta.validation.constraints.*;
import java.util.List;
import java.util.Map;
import java.util.Optional;

public record BulkReservationRequest(
    @NotEmpty(message = "최소 1명 이상의 참석자 이메일이 필요합니다.")
    @Size(max = 20, message = "참석자는 최대 20명까지 등록할 수 있습니다.")
    List<@NotBlank @Email String> attendeeEmails,

    @NotNull
    Map<@NotBlank String, @Valid EquipmentOption> equipmentByCode,

    Optional<@Size(max = 300) String> note
) {
    public record EquipmentOption(
        @Positive(message = "수량은 1 이상이어야 합니다.")
        int quantity
    ) {}
}
```

두 번째 이메일이나 `"projector"` 수량이 잘못되면 `attendeeEmails[1]`, `equipmentByCode[projector].quantity` 경로가 생성되어 UI 필드에 바로 매핑할 수 있습니다. `Map`의 모호함을 피하려면 `List<@Valid Item>`, `Map<String, @Valid EquipmentOption>`처럼 타입 인자 표기로 통일합니다. 최상위 `@RequestBody List<@Valid Item>`은 Spring 6.1+ `HandlerMethodValidator`가 검증합니다.

---

## 5. Validation Groups와 @GroupSequence 설계 기준

하나의 DTO에서 생성·수정 제약을 분기할 때 **Validation Groups**와 `@Validated(Group.class)`를 쓸 수 있습니다. 이때 가장 흔한 함정은 **`Default` 그룹 누락**입니다. `groups`를 생략한 제약은 모두 `jakarta.validation.groups.Default`에 속하므로, `@Validated(Create.class)`만 지정하면 일반 `@NotBlank` 제약이 조용히 건너뛰어집니다. 마커 인터페이스가 `Default`를 상속하거나 `Default.class`를 함께 넘겨야 합니다.

**`@GroupSequence`**는 그룹 실행 순서를 고정하고 단락 평가(Short-circuit)를 적용합니다. `BasicChecks`가 실패하면 뒤따르는 Cross-field `ExtendedChecks`를 건너뛰어 중복 오류를 줄입니다.

```java
// src/main/java/com/example/reservation/dto/ReservationGroups.java
package com.example.reservation.dto;

import jakarta.validation.GroupSequence;
import jakarta.validation.groups.Default;

public interface ReservationGroups {
    interface BasicChecks extends Default {}
    interface ExtendedChecks {}

    // BasicChecks가 실패하면 ExtendedChecks는 실행하지 않습니다.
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

실무에서는 Validation Groups를 쓰지 말아야 할 기준을 먼저 세우는 편이 중요합니다.

| 상황 | 권장 방식 | 이유 |
| :--- | :--- | :--- |
| `POST` 생성 vs `PUT`/`PATCH` 수정처럼 계약이 다름 | **DTO 분리** (`CreateRequest`, `UpdateRequest`) | 필드가 조금만 달라도 그룹 매트릭스가 복잡해지고 OpenAPI 스키마가 흐려짐 |
| 기본 Null·형식 검증 후 Cross-field 순서 제어 | **`@GroupSequence` 사용** | 동일 DTO 안에서 단계적 단락 평가가 가장 간결함 |
| 다단계 마법사(Step 1 → Step 2) 폼 검증 | **Validation Groups 사용** | 누적 상태 객체에 단계별 제약을 점진적으로 추가하기 적합함 |

계약이 다른 API를 하나의 DTO로 묶으면 OpenAPI 문서에 불필요한 `id`가 노출되고 유지보수가 어려워집니다. 계약이 다르면 DTO를 분리하고, 그룹은 `@GroupSequence` 순서 제어나 멀티스텝 폼에만 사용합니다.

---

## 6. 커스텀 Cross-field 제약과 MessageInterpolator EL 보안

`startTime`이 `endTime`보다 앞서야 하는 규칙처럼 두 필드를 함께 비교하는 **Cross-field 검증**은 클래스(`ElementType.TYPE`) 수준 `@Constraint`와 `ConstraintValidator`로 구현합니다.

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

    String message() default "종료 시각은 시작 시각보다 이후여야 합니다.";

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
            return true; // null 체크는 @NotNull에 위임합니다.
        }
        if (value.startTime().isBefore(value.endTime())) {
            return true;
        }

        // 전역 ObjectError 대신 endTime 필드 오류로 귀속시킵니다.
        context.disableDefaultConstraintViolation();
        HibernateConstraintValidatorContext hibernateContext =
            context.unwrap(HibernateConstraintValidatorContext.class);
        hibernateContext
            .addMessageParameter("start", value.startTime())
            .addMessageParameter("end", value.endTime())
            .buildConstraintViolationWithTemplate(
                "종료 시각({end})은 시작 시각({start})보다 이후여야 합니다."
            )
            .addPropertyNode("endTime")
            .addConstraintViolation();
        return false;
    }
}
```

`addPropertyNode("endTime")`로 클래스 전역 오류(`ObjectError`) 대신 `endTime` 필드 오류(`FieldError`)에 귀속시켜 공통 핸들러와 UI 처리를 통일했습니다.

여기서 반드시 주의할 보안 함정이 **`MessageInterpolator` EL 인젝션(CVE-2020-10693 계열)**입니다. 기본 `ResourceBundleMessageInterpolator`는 템플릿 안의 `${...}`를 Jakarta EL로 평가하므로, 사용자 입력을 템플릿에 직접 연결하면 공격 페이로드가 서버에서 실행될 수 있습니다.

```java
// 위험: 사용자 입력이 EL 표현식으로 평가될 수 있습니다.
context.buildConstraintViolationWithTemplate("유효하지 않은 코드입니다: " + userInput)
    .addConstraintViolation();
```

> 주의: `buildConstraintViolationWithTemplate()` 문자열에 신뢰할 수 없는 사용자 입력을 절대 직접 연결하지 마십시오. 동적 값은 위 예제처럼 `addMessageParameter("key", value)`로 바인딩하면 EL 평가 없이 순수 문자열로 치환됩니다.
{: .prompt-warning }

EL 메시지 보간이 아예 필요 없다면 `ParameterMessageInterpolator`를 등록해 EL 평가를 전역 차단하는 편이 안전합니다.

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

`SpringConstraintValidatorFactory`가 검증기 빈 주입을 지원하더라도 `ConstraintValidator` 안의 DB 조회는 피해야 합니다. 바인딩 시점의 트랜잭션 외부 조회는 TOCTOU 동시성 문제와 숨은 N+1 쿼리를 만들고 테스트를 무겁게 합니다. 중복·권한 검증은 서비스 레이어에 둡니다.

---

## 7. Kotlin data class의 @field: 함정과 실무 적용 체크리스트

Kotlin + Spring Boot 환경에서 가장 자주 만나는 장애는 `data class`에 `@NotBlank`를 붙였는데 빈 문자열이 그대로 통과하는 현상입니다. 원인은 Kotlin 주 생성자 프로퍼티의 기본 어노테이션 적용 위치(Use-site target) 우선순위가 **`param` → `property` → `field`** 순서이기 때문입니다. `@NotBlank`, `@Size`, `@Positive` 등은 `@Target`에 `ElementType.PARAMETER`를 포함하므로 어노테이션이 백킹 필드가 아니라 생성자 파라미터(`param`)에 붙어 버립니다.

```kotlin
// 잘못된 예: @NotBlank가 생성자 파라미터(param)에만 붙어 필드 검증 시 무시됩니다.
data class BrokenRoomRequest(
    @NotBlank
    val roomCode: String,

    @Positive
    val capacity: Int
)
```

Jackson이 역직렬화로 객체를 만든 뒤 `Validator.validate()`가 호출되면 Hibernate Validator는 필드와 게터를 검사하므로, `param`에만 붙은 제약은 무시됩니다. Java `record`는 JLS 규칙상 컴포넌트 어노테이션이 필드·접근자·파라미터에 자동 전파되지만, Kotlin `data class`에서는 반드시 `@field:`(인터페이스 프로퍼티는 `@get:`)를 붙여야 합니다.

```kotlin
// src/main/kotlin/com/example/reservation/dto/RoomCreateRequest.kt
package com.example.reservation.dto

import jakarta.validation.Valid
import jakarta.validation.constraints.*

data class RoomCreateRequest(
    @field:NotBlank(message = "회의실 코드는 필수입니다.")
    @field:Pattern(regexp = "^ROOM-\\d{3}$", message = "ROOM-000 형식이어야 합니다.")
    val roomCode: String,

    @field:Positive(message = "수용 인원은 1 이상이어야 합니다.")
    val capacity: Int,

    @field:NotEmpty
    // TYPE_USE 제약은 타입 인자에 직접 붙으므로 @field:가 필요 없습니다.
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

Kotlin 2.2의 `-Xannotation-default-target=param-property`로 기본 전파를 바꿀 수 있지만, 멀티 모듈 환경에서는 `@field:`를 명시하고 `List<@NotBlank String>`에만 직접 붙이는 규칙이 안전합니다. Nullability 어노테이션 경계는 [JSR-305에서 JSpecify까지 Java Nullability 표준 정리](/posts/jsr-305-to-jspecify-java-nullability/)도 참고할 수 있습니다.

실무 적용 시 아래 다섯 가지를 `Validator` 단위 테스트·`@WebMvcTest`와 함께 점검합니다.

1. **`ValidatorFactory` 싱글톤 유지**: 요청 경로에서 `buildDefaultValidatorFactory()`를 호출하지 않고 Spring `Validator` 빈을 주입합니다.
2. **3대 예외 핸들러 완비**: `MethodArgumentNotValidException`, `HandlerMethodValidationException`, `ConstraintViolationException`을 공통 400 응답으로 매핑합니다.
3. **그룹 남용 방지와 `Default` 확인**: 계약이 다르면 DTO를 분리하고, 그룹 사용 시 `Default` 누락을 테스트합니다.
4. **EL 인젝션 차단**: `addMessageParameter()` 또는 `ParameterMessageInterpolator`로 EL 평가를 차단합니다.
5. **Kotlin `@field:` 실패 테스트**: Kotlin `data class`마다 실패 케이스 `Validator.validate()` 테스트를 CI에 둡니다.

### 참고 자료

{% linkpreview "https://jakarta.ee/specifications/bean-validation/3.1/" %}

{% linkpreview "https://docs.jboss.org/hibernate/stable/validator/reference/en-US/html_single/" %}

{% linkpreview "https://docs.spring.io/spring-framework/reference/core/validation/beanvalidation.html" %}
