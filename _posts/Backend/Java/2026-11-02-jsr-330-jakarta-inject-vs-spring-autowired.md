---
title: "JSR-330 jakarta.inject와 Spring @Autowired 동작 비교"
description: "JSR-330(jakarta.inject)과 Spring @Autowired의 내부 처리 순서, required 부재, 스코프·프록시 차이, 멀티 프레임워크 공통 모듈 선택 기준을 정리합니다."
date: 2026-11-02 09:00:00 +0900
tags: [java, jsr, jakarta-ee, spring]
alt_url: /en/posts/jsr-330-jakarta-inject-vs-spring-autowired/
mermaid: true
---

> Spring에서는 `@Autowired`나 단일 생성자 생략 패턴으로 의존성을 주입하지만, 자바 표준 DI 스펙인 JSR-330(`jakarta.inject`)도 지원합니다. 이 글에서는 Spring Framework 6.x의 `AutowiredAnnotationBeanPostProcessor` 처리 순서, `required=false` 부재, 스코프·프록시 차이, 멀티 프레임워크 공통 모듈의 선택 기준과 함정을 정리합니다.

> 본 글은 `jakarta.inject:jakarta.inject-api:2.0.1`과 Spring Framework 6.x(Spring Boot 3.4) 기준입니다.
{: .prompt-info }

---

## 1. JSR-330 표준이 해결하려는 문제와 설계 경계

JSR-330은 2009년 Google Guice의 Bob Lee와 Spring의 Rod Johnson이 공동 주도해 제정한 자바 의존성 주입 표준 스펙입니다. Java EE가 Eclipse Foundation으로 이관되면서 **Jakarta Dependency Injection 2.0**으로 계승되었고, 패키지도 `javax.inject`에서 `jakarta.inject`로 바뀌었습니다. 패키지 전환과 JSR 체계 전반은 [JCP, JSR, JEP와 Jakarta EE 표준화 체계](/posts/jcp-jsr-jep-jakarta-ee-overview/)에서 다루었습니다.

JSR-330은 의도적으로 좁은 경계를 갖습니다. 주입 지점(`@Inject`), 후보 구분(`@Qualifier`, `@Named`), 수명 표기(`@Scope`, `@Singleton`), 지연 조회(`Provider<T>`)만 표준화하며, 빈 스캔·순환 참조·AOP 프록시·`@PostConstruct` 같은 생명주기 콜백은 각 컨테이너(Spring, Quarkus ArC/CDI, Micronaut, Guice, Dagger)에 맡깁니다. 생명주기 콜백은 [JSR-250(Jakarta Annotations)](/posts/jsr-250-jakarta-annotations-lifecycle/) 영역입니다.

`@Inject`를 `@Autowired`의 단순 동의어로 쓰다 장애를 만나는 이유가 이 경계 때문입니다. 단일 Spring 앱에서는 같은 파이프라인을 타므로 거의 같게 동작하지만, 공통 모듈을 Quarkus나 Micronaut으로 옮기거나 선택적 의존성·프로토타입 스코프·외부 JAR 스캔이 섞이면 컨테이너별 정책 차이가 그대로 드러납니다. 따라서 도입 전에 컨테이너별 빈 정의와 스코프 해석 차이를 함께 비교해야 합니다.

```mermaid
flowchart TD
    APP["공통 도메인 / SDK 모듈<br/>(@Inject, @Named, @Singleton, Provider)"] -->|"컴파일 타임 표준 API 의존"| API["jakarta.inject-api 2.0.1<br/>(선언 규약만 정의)"]
    API -.->|"런타임 리플렉션 / AOT"| SPRING["Spring Framework 6.x<br/>(AutowiredAnnotationBeanPostProcessor)"]
    API -.->|"빌드 타임 ArC / Jandex"| QUARKUS["Quarkus (Jakarta CDI)"]
    API -.->|"컴파일 타임 APT"| MICRONAUT["Micronaut DI"]
    API -.->|"모듈 바인딩 / 코드 생성"| GUICE["Guice / Dagger"]
```

---

## 2. jakarta.inject 6개 구성 요소와 Spring 대응 구조

`jakarta.inject`는 어노테이션 5개와 인터페이스 1개, 총 6개 타입이 전부이며 JAR 크기도 몇 KB 수준입니다.

| 구성 요소 | 유형 | JSR-330 역할 | Spring 대응 |
| :--- | :---: | :--- | :--- |
| `@Inject` | Annotation | 생성자·메서드·필드 주입 지점 | `@Autowired` |
| `@Named` | Annotation | 문자열 한정자 및 빈 이름 표기 | `@Qualifier` / `@Component` |
| `@Qualifier` | Annotation | 커스텀 한정자 메타 어노테이션 | Spring `@Qualifier` |
| `@Scope` | Annotation | 커스텀 스코프 메타 어노테이션 | `@Scope` |
| `@Singleton` | Annotation | 컨테이너당 단일 인스턴스 지정 | 기본 `singleton` |
| `Provider<T>` | Interface | `get()` 시점에 대상 조회·생성 | `ObjectProvider<T>` |

Spring의 `ClassPathScanningCandidateComponentProvider.registerDefaultFilters()`는 `jakarta.inject.Named`를 스캔 대상으로 등록합니다. 클래스에 `@Named("cardPaymentGateway")`를 붙이면 빈으로, 파라미터에 붙이면 한정자로 동작합니다. 문자열 오타는 기동 시점에만 드러나므로 구현체가 나뉘는 곳은 `@Qualifier` 커스텀 어노테이션이 안전합니다.

`spring-boot-starter`에는 `jakarta.inject-api`가 없으므로 Gradle에 추가합니다.

```kotlin
// build.gradle.kts
dependencies {
    implementation("org.springframework.boot:spring-boot-starter")
    implementation("jakarta.inject:jakarta.inject-api:2.0.1")
}
```

```java
// src/main/java/com/example/di/PaymentGateway.java
package com.example.di;

public interface PaymentGateway {
    String pay(long amount);
}
```

```java
// src/main/java/com/example/di/CardPayment.java
package com.example.di;

import jakarta.inject.Qualifier;
import java.lang.annotation.Documented;
import java.lang.annotation.Retention;
import java.lang.annotation.RetentionPolicy;

@Qualifier
@Documented
@Retention(RetentionPolicy.RUNTIME)
public @interface CardPayment {
}
```

```java
// src/main/java/com/example/di/CardPaymentGateway.java
package com.example.di;

import jakarta.inject.Named;
import jakarta.inject.Singleton;

@Named("cardPaymentGateway")
@CardPayment
@Singleton
public class CardPaymentGateway implements PaymentGateway {
    @Override
    public String pay(long amount) {
        return "CARD:" + amount;
    }
}
```

```java
// src/main/java/com/example/di/OrderService.java
package com.example.di;

import jakarta.inject.Inject;
import jakarta.inject.Named;
import jakarta.inject.Provider;
import jakarta.inject.Singleton;

@Named
@Singleton
public class OrderService {

    private final PaymentGateway paymentGateway;
    private final Provider<RequestTraceContext> traceContextProvider;

    @Inject
    public OrderService(
            @CardPayment PaymentGateway paymentGateway,
            Provider<RequestTraceContext> traceContextProvider
    ) {
        this.paymentGateway = paymentGateway;
        this.traceContextProvider = traceContextProvider;
    }

    public String processOrder(long amount) {
        RequestTraceContext trace = traceContextProvider.get();
        return "[" + trace.getTraceId() + "] " + paymentGateway.pay(amount);
    }
}
```

---

## 3. AutowiredAnnotationBeanPostProcessor 내부 처리 순서

Spring은 `AutowiredAnnotationBeanPostProcessor` 하나로 `@Autowired`, `@Value`, `@Inject`를 처리합니다. 생성자에서 `autowiredAnnotationTypes`에 `Autowired.class`·`Value.class`를 넣고, `ClassUtils.forName("jakarta.inject.Inject", ...)`에 성공하면 `@Inject`를 추가합니다. Spring 6.0부터 레거시 `javax.inject.Inject` 탐지가 제거되어, 전이 의존성의 `javax.inject.Inject`를 잘못 import하면 컴파일은 통과해도 주입이 무시됩니다.

```mermaid
flowchart TD
    SCAN["ClassPathBeanDefinitionScanner<br/>(@Component / @Named 탐지)"] --> CTOR["determineCandidateConstructors()<br/>(@Autowired / @Inject 생성자 선별)"]
    CTOR --> MERGE["postProcessMergedBeanDefinition()<br/>(InjectionMetadata 수집·캐싱)"]
    MERGE --> PROPS["postProcessProperties()<br/>(InjectionMetadata.inject() 실행)"]
    PROPS --> RESOLVE["DefaultListableBeanFactory<br/>doResolveDependency()"]
    RESOLVE --> QUAL["QualifierAnnotationAutowireCandidateResolver<br/>(@Qualifier / @Named / @Primary 매칭)"]
```

1. **스캔·이름**: `ClassPathScanningCandidateComponentProvider`가 `@Component`·`@Named`를 등록하고, `AnnotationBeanNameGenerator`가 `@Named`의 `value`로 이름을 정합니다.
2. **생성자 선별 (`determineCandidateConstructors`)**: `@Autowired`·`@Inject` 생성자를 찾고 단일 생성자는 Spring 4.3+ 규칙으로 자동 선택합니다. `@Inject` 생성자가 둘 이상이면 `BeanCreationException`이 발생합니다.
3. **메타데이터 캐싱 (`postProcessMergedBeanDefinition`)**: 필드·메서드 정보를 `InjectionMetadata`로 캐싱합니다. `determineRequiredStatus()`는 `@Autowired`의 `required`를 읽지만 `@Inject`는 항상 `required = true`로 기록합니다.
4. **주입·래퍼 (`postProcessProperties` → `doResolveDependency`)**: `Optional<T>`는 `createOptionalDependency()`로, `ObjectProvider<T>`·`Provider<T>`는 지연 래퍼(`Jsr330Provider` 등)로 감싸 주입합니다.
5. **후보 필터링**: `QualifierAnnotationAutowireCandidateResolver`가 Spring/Jakarta `@Qualifier`·`@Named`를 검사한 뒤 `@Primary` → `jakarta.annotation.Priority` → 이름 순으로 좁힙니다.

런타임 성능과 매칭 알고리즘은 같고, 차이는 메타데이터 범위와 Spring 확장 타입 활용 여부입니다.

---

## 4. required=false 부재와 Provider vs ObjectProvider 차이

`@Autowired`에서 `@Inject`로 전환할 때 가장 먼저 마주치는 차이는 선택적 의존성과 지연 조회 API입니다.

| 비교 항목 | `@Autowired` | `@Inject` |
| :--- | :--- | :--- |
| **패키지** | `org.springframework.beans...` | `jakarta.inject` |
| **의존성** | Spring Core 내장 | `jakarta.inject-api` 필요 |
| **선택 주입** | `required=false`, `Optional`, `@Nullable` | `Optional`, `@Nullable` |
| **단일 생성자** | Spring 4.3+ 생략 가능 | 타 컨테이너는 명시 필요 |
| **지연 조회** | `ObjectProvider<T>` | `Provider<T>` (`get()` 단독) |
| **값·우선순위** | `@Value`, `@Primary`, `@Order` | 표준 대안 없음 |

`@Inject`에는 `required = false`가 없지만 Spring의 `DependencyDescriptor.isRequired()`는 `Optional<T>`, `@Nullable`(Spring/JSpecify/JSR-305), Kotlin nullable(`AuditLogger?`)을 함께 확인해 파라미터별 선택 주입을 지원합니다.

반면 `Provider<T>`는 `get()` 하나뿐이라 빈이 없으면 `NoSuchBeanDefinitionException`, 후보가 여럿이면 `NoUniqueBeanDefinitionException`이 발생합니다. Spring의 `ObjectProvider<T>`는 `getIfAvailable()`, `ifAvailable()`, `getIfUnique()`, `orderedStream()`으로 빈 부재와 정렬을 예외 없이 처리합니다.

```java
// src/main/java/com/example/di/NotificationService.java
package com.example.di;

import jakarta.inject.Inject;
import jakarta.inject.Provider;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.lang.Nullable;
import org.springframework.stereotype.Service;

import java.util.Optional;

@Service
public class NotificationService {

    private final Optional<AuditLogger> auditLogger;
    private final MetricsClient fallbackMetrics;
    private final ObjectProvider<MetricsClient> metricsObjectProvider;
    private final Provider<RequestTraceContext> traceProvider;

    @Inject
    public NotificationService(
            Optional<AuditLogger> auditLogger,
            @Nullable MetricsClient fallbackMetrics,
            ObjectProvider<MetricsClient> metricsObjectProvider,
            Provider<RequestTraceContext> traceProvider
    ) {
        this.auditLogger = auditLogger;
        this.fallbackMetrics = fallbackMetrics;
        this.metricsObjectProvider = metricsObjectProvider;
        this.traceProvider = traceProvider;
    }

    public void notifyEvent(String message) {
        auditLogger.ifPresent(logger -> logger.record(message));
        metricsObjectProvider.ifAvailable(client -> client.increment("notify.count"));

        // 대상 빈이 없으면 NoSuchBeanDefinitionException 발생
        RequestTraceContext trace = traceProvider.get();
        if (fallbackMetrics != null) {
            fallbackMetrics.tag("traceId", trace.getTraceId());
        }
    }
}
```

메서드 주입에서도 `@Autowired(required = false)` setter는 빈이 없을 때 호출을 생략하지만, `@Inject` + `@Nullable` setter는 `null`을 넘겨 호출하므로 내부 null 처리가 빠지면 `NullPointerException`이 발생합니다.

---

## 5. 스코프 기본값과 프로토타입·프록시 동작 차이

JSR-330에서 가장 치명적인 버그는 **기본 스코프 불일치**와 **스코프 경계 프록시**입니다.

Spring 기본 `AnnotationScopeMetadataResolver`는 `@Named`를 `singleton`으로 등록하지만, Guice는 `@Singleton`이 없으면 매번 새 인스턴스를 만들고 Jakarta CDI(Quarkus ArC 포함)는 `@Dependent`로 동작합니다. Spring에서 JSR-330 기본 규칙을 따르려면 `@ComponentScan`에 `Jsr330ScopeMetadataResolver`를 지정하며, 이때 `@Named` 단독 빈은 `prototype`, `@Singleton` 빈만 `singleton`이 됩니다.

```java
// src/main/java/com/example/di/Jsr330Config.java
package com.example.di;

import org.springframework.context.annotation.ComponentScan;
import org.springframework.context.annotation.Configuration;
import org.springframework.context.annotation.Jsr330ScopeMetadataResolver;

@Configuration
@ComponentScan(
        basePackages = "com.example.shared",
        scopeResolver = Jsr330ScopeMetadataResolver.class
)
public class Jsr330Config {
}
```

`@Singleton` 없는 상태 보관 빈을 Spring에서 Quarkus로 옮기면 상태가 공유되지 않고, CDI `@Dependent` 객체를 Spring으로 옮기면 싱글톤으로 승격돼 동시성 오염이 발생합니다.

싱글톤이 프로토타입·요청 스코프를 참조하는 **스코프 불일치**에서는 직접 주입 시 최초 인스턴스가 고정되므로 세 가지 중 하나를 선택합니다.

1. **`Provider<T>`**: `get()`마다 새 인스턴스를 반환하며 CGLIB 프록시나 `final` 제약이 없습니다.
2. **`ObjectProvider<T>`**: 프록시 없이 지연 조회하며 `getObject(Object... args)`와 부재 분기를 지원합니다.
3. **스코프 프록시**: Spring은 `proxyMode = ScopedProxyMode.TARGET_CLASS`를 명시해야 CGLIB 프록시가 생성되지만, CDI·Quarkus의 `@RequestScoped` 등 Normal Scope는 자동 프록시를 생성합니다. 단, Spring 프로토타입 프록시는 메서드 호출마다 새 인스턴스를 만들므로 한 메서드 안에서 두 번 호출 시 서로 다른 객체에 접근합니다.

```java
// 한 작업 흐름 안에서 같은 프로토타입 인스턴스를 유지하려면 Provider<T>로 1회 조회
RequestTraceContext trace = traceProvider.get();
trace.start();
String id = trace.getTraceId();
```

요청 단위 상태는 `RequestScoped` 프록시가 편하지만, 순수 프로토타입을 한 흐름 안에서 일관되게 쓰려면 `Provider<T>`나 `ObjectProvider<T>`로 1회 조회하는 편이 안전합니다.

---

## 6. 멀티 프레임워크 공통 도메인 모듈에서의 선택 기준과 함정

`@Inject`와 `@Autowired` 선택은 취향이 아니라 모듈의 배포 경계와 대상 런타임으로 결정합니다.

| 모듈 유형 | 권장 DI 방식 | 이유 |
| :--- | :--- | :--- |
| **단독 Spring Boot** | Spring 네이티브 (생성자 생략 + `ObjectProvider`) | 추가 의존성 없음, 생태계 기능 활용 |
| **멀티 프레임워크 SDK** | `jakarta.inject-api` (`@Inject`, `@Singleton`) | Spring 컴파일 의존성 제거 |
| **순수 도메인 코어** | **DI 어노테이션 배제** (순수 생성자) | DI 스펙 비결합, 단순한 테스트 |
| **Guice / Dagger** | `jakarta.inject-api` (구버전 `javax.inject`) | 컨테이너가 JSR-330 직접 소비 |

**언제 JSR-330을 쓰지 말아야 하는가**도 분명합니다. Spring Boot 단독 서비스에서 향후 프레임워크 교체를 대비해 `@Inject`를 쓰는 것은 실익이 없습니다. 서비스는 이미 `@Transactional`, Spring Data, Spring MVC에 결합되어 있어 DI 어노테이션만 바꿔서는 이식할 수 없으며 `ObjectProvider<T>`와 컨벤션 일관성만 잃습니다. 프레임워크 독립성이 필요한 도메인 코어라면 어노테이션 없는 순수 클래스로 두고 각 런타임 어댑터(`@Bean`, `@Produces`, `@Factory`)에서 조립하는 편이 낫습니다.

공용 SDK에 `jakarta.inject-api`를 택했다면 세 가지 함정을 검증해야 합니다.

1. **외부 JAR 탐색**: Spring은 `@ComponentScan`·`AutoConfiguration.imports`가 필요하고, Quarkus ArC는 `META-INF/beans.xml`·Jandex 인덱스(`META-INF/jandex.idx`)나 `quarkus.index-dependency.*`가 없으면 빈을 무시합니다. Micronaut은 컴파일 타임 APT(`micronaut-inject-java`)로 메타데이터를 생성하므로 해당 프로세서 없이 빌드된 JAR의 `@Singleton`은 `@Factory` 래핑이 필요합니다.
2. **생성자·프록시**: Spring 4.3+는 단일 생성자 `@Inject`를 생략할 수 있지만 Guice·CDI는 명시해야 합니다. 표준 CDI Normal Scope는 프록시용 기본 생성자를 요구하는 경우도 있어(Quarkus ArC는 빌드 타임 완화) 각 런타임에서 검증해야 합니다.
3. **조건부 등록 부재**: JSR-330에는 `@Primary`, `@ConditionalOnProperty`, `@Profile`, `@Value`가 없어 구현체 교체가 필요하면 코어 인터페이스와 프레임워크별 스타터를 분리합니다.

> 주의: 공용 JAR에 `@Named`·`@Singleton`을 붙여도 Spring(`@ComponentScan`/Auto-Configuration), Quarkus(`beans.xml`/Jandex), Micronaut(APT/`@Factory`) 조건이 빠지면 기동 시 빈을 찾지 못합니다. 대상 런타임별 최소 통합 테스트로 빈 등록을 검증해야 합니다.
{: .prompt-warning }

---

## 7. 실무 적용 전 점검 체크리스트 및 정리

`jakarta.inject` 도입 또는 Spring Framework 6.x 마이그레이션 시 아래 다섯 가지를 먼저 확인합니다.

- **네임스페이스 통일**: Spring 6.x 이상에서 `javax.inject.*` import를 제거하고 `jakarta.inject:jakarta.inject-api:2.0.1` 이상으로 통일합니다.
- **공용 모듈 `@Singleton` 명시**: 공유 빈에는 `@Named`와 `@Singleton`을 함께 선언해 컨테이너별 기본 스코프 반전을 막습니다.
- **선택·지연 조회 분리**: `@Inject`의 선택 의존성은 `Optional<T>`·`@Nullable`로, Spring 전용 조회는 `ObjectProvider<T>.ifAvailable()`로 처리합니다.
- **프로토타입 주입 점검**: 싱글톤 필드에 프로토타입이 고정되지 않았는지, `TARGET_CLASS` 프록시로 한 메서드에서 인스턴스가 중복 생성되지 않는지 확인합니다.
- **컨벤션 단일화**: Spring 단독 앱은 단일 생성자 생략 + `ObjectProvider<T>`로 통일하고 `@Inject`와 `@Autowired`를 혼용하지 않습니다.

JSR-330(`jakarta.inject`)은 6개 타입으로 DI 계약을 정의하며 Spring은 `AutowiredAnnotationBeanPostProcessor`로 이를 지원합니다. `required=false` 부재, `Provider<T>`와 `ObjectProvider<T>` 격차, 기본 스코프 반전, 외부 JAR 탐색 차이를 기준으로 Spring 앱은 네이티브로, 공용 모듈과 도메인 코어는 `jakarta.inject` 또는 순수 생성자 조립으로 경계를 나누는 전략이 실용적입니다.

### 참고 자료

{% linkpreview "https://jakarta.ee/specifications/dependency-injection/2.0/" %}

{% linkpreview "https://docs.spring.io/spring-framework/reference/core/beans/standard-annotations.html" %}

{% linkpreview "https://quarkus.io/guides/cdi-reference" %}
