---
title: "JCP·JSR·JEP와 Jakarta EE 표준 체계 및 네임스페이스 전환"
description: "JCP·JSR·JEP와 RI·TCK로 이어지는 자바 표준 거버넌스, javax에서 jakarta로의 네임스페이스 전환, 그리고 Jakarta EE 10/11과 Spring Boot 3/4의 대응 관계를 정리합니다."
date: 2026-11-01 09:00:00 +0900
tags: [java, jsr, jakarta-ee, spring-boot]
alt_url: /en/posts/jcp-jsr-jep-jakarta-ee-overview/
mermaid: true
---

> Spring Boot 코드의 `@Entity`, `@NotBlank`, `@PostConstruct`, `HttpServletRequest`는 스프링이 아닌 자바 표준 스펙입니다. 이 글에서는 JCP·JSR·JEP·RI·TCK의 구조, `javax.*`→`jakarta.*` 전환 배경, Jakarta EE 10·11과 Spring Boot 3·4의 대응, 표준 문서 읽기와 충돌 진단법을 정리합니다.

> Java 21 LTS와 Spring Boot 3.4 ~ 4.x(Jakarta EE 10/11) 기준입니다.
{: .prompt-info }

## 1. 표준 API와 프레임워크 경계를 구분해야 하는 이유

Spring Boot 코드에는 `org.springframework.*`와 `jakarta.*`(과거 `javax.*`)가 늘 나란히 등장합니다. 컨트롤러는 `jakarta.validation.Valid`로 입력을 검증하고, 서비스는 Spring `@Transactional`로 트랜잭션을 열며, 엔티티는 `jakarta.persistence.Entity`로 테이블을 매핑합니다. 자동 구성이 이들을 묶어 주다 보니 두 패키지를 구분하지 않고 "스프링 기능"으로 통칭하기 쉽습니다.

이 경계를 흐리면 실무에서 세 가지 문제가 반복됩니다. 첫째, **트러블슈팅 출발점이 어긋납니다**. DTO 검증이 누락됐을 때 Bean Validation 프로바이더 문제인지, Spring MVC의 `RequestResponseBodyMethodProcessor` 문제인지, 그룹 검증을 위해 Spring `@Validated`가 필요한지 가리려면 [Jakarta Validation 구조](/posts/jsr-380-jakarta-bean-validation/)와 스프링 어댑터를 나눠 봐야 합니다. 빈 초기화 순서가 어긋날 때도 [JSR-250 생명주기](/posts/jsr-250-jakarta-annotations-lifecycle/)와 `CommonAnnotationBeanPostProcessor`를 함께 봐야 원인이 보입니다.

둘째, **업그레이드와 컨테이너 교체 시 런타임 사고가 납니다**. Spring Boot 2→3 업그레이드에서 `NoClassDefFoundError`와 어노테이션 미인식이 빈번했던 이유는 단순 이름이 같아도 JVM에서 `javax.*`와 `jakarta.*`가 다른 바이너리 타입이기 때문입니다. 셋째, `jakarta.transaction.Transactional`과 Spring `@Transactional`처럼 **이름이 같은 어노테이션의 동작이 다릅니다**. 백엔드 코드는 항상 **표준 API(계약) → 호환 구현체(실행) → 프레임워크 어댑터(통합)** 세 층위로 나눠 읽어야 합니다.

## 2. JCP·JSR·JEP와 Jakarta EE 거버넌스 구조

자바 표준은 성격이 다른 세 갈래 프로세스로 진화합니다. 플랫폼 통합 릴리즈는 **JCP**, OpenJDK 언어·JVM·코어 라이브러리는 **JEP**, 엔터프라이즈 백엔드 API는 Eclipse Foundation의 **EFSP(Jakarta EE)**가 맡습니다.

| 구분 | 운영 주체 | 핵심 역할 | 대표 예시 |
| :--- | :--- | :--- | :--- |
| **JCP** | Oracle / EC | 플랫폼 JSR과 독립 자바 표준 심의·의결 | JCP Executive Committee |
| **JSR** | JCP Expert Group | 플랫폼 버전 또는 공식 API 계약 정의 | JSR-396(Java 21), JSR-330, JSR-380 |
| **JEP** | OpenJDK | 언어 문법·JVM·GC·코어 라이브러리 개선 추적 | JEP 395(Records), JEP 444(Virtual Threads) |
| **Jakarta EE** | Eclipse (EFSP) | 이관된 엔터프라이즈 백엔드 표준 제정·관리 | Servlet 6.1, Persistence 3.2 |
| **RI / 구현체** | 벤더·커뮤니티 | 표준 API를 실제로 구현하는 런타임 엔진 | Hibernate Validator, Hibernate ORM, Tomcat |
| **TCK** | JCP / Eclipse | 구현체의 스펙 규약 준수 검증 테스트 | Jakarta EE Platform TCK, JCK |

가장 자주 헷갈리는 쌍은 **JSR과 JEP**입니다. Java 9 이후 6개월 릴리즈 주기가 정착되면서 개별 기능은 **OpenJDK JEP**(`Draft → Candidate → Targeted → Integrated → Closed`)로 설계되고, 필요시 **Incubator**나 **Preview**(`--enable-preview`)를 거쳐 해당 버전의 **플랫폼 통합 JSR**(예: Java SE 21의 JSR-396)에 묶여 승인됩니다. 반면 Servlet·JPA·Validation·DI·Annotations는 과거 JSR(340·338·380·330·250)로 출발해 현재는 EFSP 아래 Jakarta EE 버전으로 진화합니다.

## 3. 스펙·RI·TCK 3요소와 런타임 바인딩 원리

자바 표준의 핵심은 **명세(API), 구현(Implementation), 호환성 검증(TCK)의 분리**입니다. 애플리케이션은 표준 API JAR에만 의존하고, 런타임 실행은 TCK를 통과한 구현체에 맡깁니다.

JCP 시절에는 모든 JSR이 단일 **RI(Reference Implementation)**를 지정했지만(JSR-380의 Hibernate Validator, JPA의 EclipseLink), Eclipse EFSP는 특권적 RI를 없애고 **호환 구현체(Compatible Implementation)** 체계로 바꿨습니다. 스펙 릴리즈 시 최소 1개의 오픈소스 구현체가 공개 TCK를 100% 통과해야 하며, 이후 같은 TCK를 통과해 결과를 공개한 모든 벤더 구현체가 동등한 지위를 갖습니다.

컴파일 타임에 인터페이스만 있는 `jakarta.*` API는 런타임에 **JDK SPI(`ServiceLoader`)와 스프링 어댑터**로 구현체에 바인딩됩니다.

```mermaid
flowchart TD
    APP["애플리케이션 코드<br/>(jakarta.* API 의존)"] -->|"컴파일 타임 계약"| SPEC["표준 스펙 API JAR<br/>(인터페이스·어노테이션)"]
    SPEC -->|"SPI 탐색 / 부트스트랩"| BRIDGE["ServiceLoader 또는<br/>Spring 어댑터 빈"]
    BRIDGE -->|"런타임 위임"| IMPL["호환 구현체<br/>(Hibernate, Tomcat, Jetty)"]
    TCK["공식 TCK 테스트 스위트"] -.->|"규약 준수 인증"| IMPL
    SPEC -.->|"호환성 기준 정의"| TCK
```

`Validation.buildDefaultValidatorFactory()`는 `META-INF/services/jakarta.validation.spi.ValidationProvider`를 읽어 `HibernateValidator`를 로드하고, JPA도 `PersistenceProvider` SPI로 Hibernate ORM을 찾습니다. Spring Boot는 `LocalValidatorFactoryBean`, `LocalContainerEntityManagerFactoryBean`, `CommonAnnotationBeanPostProcessor` 등으로 이 연결을 자동 구성합니다.

| 선택 기준 | 표준 API (`jakarta.*`) | 프레임워크·구현체 확장 (`Spring`, `Hibernate`) |
| :--- | :--- | :--- |
| **장점** | 컨테이너·구현체 교체 시 이식성 | `readOnly`, 배치 페칭, 그룹 검증 등 실무 최적화 |
| **적합 영역** | `@Entity`, `@NotBlank`, `Filter`, `@PostConstruct` | Spring `@Transactional`, `@Validated`, `@BatchSize` |
| **트레이드오프** | 고급 기능 부재, 비규범 영역의 벤더 차이 | 메이저 업그레이드 시 결합도 관리 필요 |

**표준 API만 고집하지 말아야 하는 경우**도 분명합니다. Spring Boot 서비스를 풀 프로파일 Jakarta EE 서버로 옮길 일은 드뭅니다. 이론적 이식성 때문에 Spring `@Transactional(readOnly = true)`이나 Hibernate 페치 최적화를 포기하고 억지 추상화를 쌓으면 유지보수 비용만 커집니다. 도메인 모델과 경계 계약에는 표준을, 트랜잭션·쿼리 최적화에는 프레임워크 확장을 선택하는 편이 현실적입니다.

## 4. Eclipse Foundation 이관과 javax에서 jakarta로의 전환

Spring Boot 3.0의 `javax.*`→`jakarta.*` 전환은 패키지 정리가 아니라 **거버넌스 이관과 상표권 제약** 때문입니다.

2017년 Oracle은 Java EE를 **Eclipse Foundation**으로 이관했지만 `"Java"` 상표권과 `javax.*` 네임스페이스 권리는 유지했습니다. Eclipse는 **Jakarta EE 8(2019년)**에서 기존 `javax.*`를 동결 유지할 수만 있었고 새 API를 추가할 수 없었습니다. 결국 **Jakarta EE 9(2020년)**에서 모든 엔터프라이즈 패키지를 `jakarta.*`로 일괄 변경하는 빅뱅 전환을 단행했고, **Jakarta EE 9.1(2021년)**이 Java 11 지원을 추가하며 전환 기반을 마무리했습니다.

```mermaid
flowchart TD
    JEE8["Java EE 8<br/>(Oracle, javax.*)"] -->|"2017년 Eclipse 이관"| JKE8["Jakarta EE 8<br/>(javax.* 동결 유지)"]
    JKE8 -->|"Spring Framework 5"| SB2["Spring Boot 2.7<br/>(Java 8~17)"]
    JKE8 -->|"2020년 빅뱅 전환"| JKE9["Jakarta EE 9 / 9.1<br/>(jakarta.* 전환 완료)"]
    JKE9 -->|"신규 기능·Java 11+"| JKE10["Jakarta EE 10<br/>(Spring Boot 3.x)"]
    JKE10 -->|"Java 17+·스펙 현대화"| JKE11["Jakarta EE 11<br/>(Spring Boot 4.x)"]
```

코드에서 바뀌는 패키지와 **절대 바꾸지 말아야 할 Java SE 패키지**를 구분해야 합니다.

```java
// src/main/java/com/example/standard/MemberEntity.java
package com.example.standard;

// Java SE 표준 — JDK 내장 모듈이므로 jakarta.*로 바뀌지 않습니다.
import javax.sql.DataSource;

// 과거 Java EE 8 / Jakarta EE 8 (Spring Boot 2.x)
// import javax.annotation.PostConstruct;
// import javax.persistence.Entity;
// import javax.persistence.Id;
// import javax.validation.constraints.NotBlank;

// 현재 Jakarta EE 10 / 11 (Spring Boot 3.x / 4.x)
import jakarta.annotation.PostConstruct;
import jakarta.persistence.Entity;
import jakarta.persistence.Id;
import jakarta.validation.constraints.NotBlank;

@Entity
public class MemberEntity {

    @Id
    private Long id;

    @NotBlank
    private String email;

    @PostConstruct
    public void init() {
        // 초기화 콜백
    }
}
```

> 주의: `javax.sql.DataSource`, `javax.crypto.*`, `javax.net.ssl.*`, `javax.xml.*`, `javax.naming.*`는 **JDK(Java SE) 내장 패키지**이므로 `jakarta.*`로 바뀌지 않았습니다. 단순 문자열 치환(`javax.` → `jakarta.`)을 돌리면 JDBC·TLS·암호화 코드가 즉시 깨집니다.
{: .prompt-warning }

## 5. Jakarta EE 10·11과 Spring Boot 3·4의 대응 관계

네임스페이스 전환 이후 실질적인 기능 확장은 **Jakarta EE 10(2022년)**과 **Jakarta EE 11(2024~2025년)**에서 이뤄졌습니다. Spring은 메이저 버전마다 Jakarta EE 기준선(baseline)을 함께 올립니다.

| 구분 | Boot 2.7 (SF 5.3) | Boot 3.4/3.5 (SF 6.2) | Boot 4.0 (SF 7.0) |
| :--- | :--- | :--- | :--- |
| **JDK** | Java 8 ~ 17 | Java 17+ (21 권장) | Java 17+ (21/25 권장) |
| **Jakarta EE** | Java EE 8 / EE 8 | Jakarta EE 10 | Jakarta EE 11 |
| **Servlet** | 4.0 (`javax`) | 6.0 (Tomcat 10.1 / Jetty 12) | 6.1 (Tomcat 11 / Jetty 12.1) |
| **Persistence** | JPA 2.2 (Hibernate 5.6) | JPA 3.1 (Hibernate 6.6) | JPA 3.2 (Hibernate 7.x) |
| **Validation** | BV 2.0 (HV 6.2) | 3.0 (HV 8.0) | 3.1 (HV 9.x) |
| **Annotations / Inject** | 1.3 / 1.0 (`javax`) | 2.1 / 2.0 | 3.0 / 2.0 |

Jakarta EE 10에서 11로 올라가는 Spring Boot 4.0(Spring Framework 7.0)의 핵심 변화는 세 가지입니다. 첫째, **JPA 3.2와 Hibernate ORM 7.x**에서 `PersistenceConfiguration` 코드 설정, `Instant`/`Year` 매핑 보강, `EntityManager`의 `AutoCloseable` 지원이 추가됐습니다. 둘째, **Servlet 6.1(Tomcat 11 / Jetty 12.1)**이 오래된 폐기 API를 제거하고 `ByteBuffer` I/O와 보안 헤더 규약을 다듬었습니다. 셋째, `SecurityManager` 전제 제거와 레코드·가상 스레드 정비에 맞춰 Spring 7이 잔여 `javax.*` 호환 어댑터를 정리했습니다.

주의할 점은 **Spring Boot가 Jakarta EE 풀 프로파일 서버가 아니라는 사실**입니다. WildFly·Open Liberty처럼 EJB·Jakarta Faces·전체 CDI를 구현하는 대신, Spring은 Servlet·Persistence·Validation·Inject·Annotations·Transaction·WebSocket·Batch만 선별 채택해 자체 IoC와 AOP에 통합합니다.

## 6. 실무에서 JSR·JEP·Jakarta EE 문서 읽기와 의존성 진단

프레임워크 동작이 의아할 때 요약 글만 보면 버전이 어긋나거나 구현체 특화 동작을 표준으로 오해하기 쉽습니다. 실무에서는 네 단계로 공식 문서를 확인합니다.

- **1단계(소유 주체 특정)**: `java.*`·`javax.sql.*`는 OpenJDK JEP와 JDK Javadoc을, `jakarta.*`는 `jakarta.ee/specifications/`에서 Boot BOM의 스펙 버전을, `org.springframework.*`는 Spring 레퍼런스를 엽니다.
- **2단계(규범적 문장 구분)**: `MUST`, `MUST NOT`, `SHOULD`, `MAY`만 TCK가 강제합니다. *"implementation-defined"*로 적힌 영역이 Tomcat·Jetty나 Hibernate·EclipseLink의 동작이 갈리는 지점입니다.
- **3단계(Spring 어댑터 대조)**: 스펙과 동작이 다르면 `CommonAnnotationBeanPostProcessor`(JSR-250), `RequestResponseBodyMethodProcessor`·`MethodValidationPostProcessor`(Validation) 같은 스프링 브리지 클래스를 확인합니다.
- **4단계(JEP 상태 확인)**: `Incubator`·`Preview`는 다음 메이저 JDK에서 바뀔 수 있으므로 도입 전 `Closed / Delivered` 여부를 점검합니다.

의존성 충돌 진단은 소스 검색보다 **Gradle `runtimeClasspath` 확인**이 먼저입니다.

```bash
# 1. 런타임 클래스패스에 구 javax.* 엔터프라이즈 아티팩트가 남았는지 확인
./gradlew dependencies --configuration runtimeClasspath | grep -E "javax\.(persistence|validation|servlet|annotation|transaction|inject)"

# 2. 특정 구버전 javax 의존성을 끌어온 전이 경로 추적
./gradlew dependencyInsight --configuration runtimeClasspath --dependency javax.validation:validation-api
```

대규모 프로젝트의 소스 변환은 정규식 대신 Java SE 패키지를 자동 보존하는 **OpenRewrite**를 사용합니다.

```kotlin
// build.gradle.kts
plugins {
    java
    id("org.springframework.boot") version "3.4.0"
    id("io.spring.dependency-management") version "1.1.6"
    // AST 기반 javax -> jakarta 자동 마이그레이션
    id("org.openrewrite.rewrite") version "6.26.0"
}

java {
    toolchain {
        languageVersion = JavaLanguageVersion.of(21)
    }
}

dependencies {
    implementation("org.springframework.boot:spring-boot-starter-web")
    implementation("org.springframework.boot:spring-boot-starter-data-jpa")
    implementation("org.springframework.boot:spring-boot-starter-validation")
    // Jakarta EE 10 마이그레이션 레시피 (Java SE javax.* 자동 제외)
    rewrite("org.openrewrite.recipe:rewrite-migrate-java:2.28.0")
}

rewrite {
    activeRecipe("org.openrewrite.java.migrate.jakarta.JavaxMigrationToJakarta")
}
```

소스 변환 뒤에도 `runtimeClasspath`를 다시 확인해야 합니다. 서드파티 JAR 하나가 바이트코드에서 `javax.servlet.Filter`를 참조하면 런타임에 `ClassNotFoundException`이 발생합니다.

## 7. 운영 함정과 실무 적용 체크리스트

가장 위험한 표준 관련 버그는 컴파일 에러가 아니라 **조용한 런타임 무시**입니다.

> 주의: 전이 의존성으로 구버전 `javax.validation`·`javax.annotation` JAR가 남은 상태에서 IDE가 `javax.validation.constraints.NotBlank`나 `javax.annotation.PostConstruct`를 자동 import하면, **빌드와 기동은 통과하지만 Hibernate Validator 8+와 Spring 6/7이 해당 어노테이션을 런타임에 완전히 무시합니다.** CI에서 Checkstyle·ArchUnit으로 엔터프라이즈 `javax.*` import를 차단해야 합니다.
{: .prompt-warning }

`jakarta.transaction.Transactional`을 실수로 import해 Spring의 `readOnly = true`·`rollbackFor`를 잃는 실수, 그리고 `jakarta.servlet.*`만 믿고 컨테이너를 교체했다가 멀티파트 경로·커넥터 스레드 풀·Graceful Shutdown 설정이 어긋나는 문제도 잦습니다.

Spring Boot 3.x/4.x 서비스 유지보수·업그레이드 전 아래 다섯 가지를 점검합니다.

- **의존성 그래프 점검**: `runtimeClasspath`에서 `javax.persistence`, `javax.validation`, `javax.servlet`, `javax.annotation`, `javax.transaction` 제거를 확인합니다.
- **CI 가드레일**: Checkstyle·ArchUnit으로 엔터프라이즈 `javax.*`를 막고 Java SE(`javax.sql.*`, `javax.crypto.*`, `javax.net.ssl.*`, `javax.xml.*`)만 허용합니다.
- **표준 vs 확장 합의**: `@Transactional`·`@Validated`(Spring)와 `@Entity`·`@NotBlank`·`@PostConstruct`(Jakarta)의 경계를 코드 리뷰 기준으로 통일합니다.
- **스펙 변경점 대조**: Boot 3→4 업그레이드 전 Servlet 6.0→6.1, JPA 3.1→3.2, Validation 3.0→3.1의 폐기 API를 확인합니다.
- **개별 스펙 심화**: [JSR-330 DI](/posts/jsr-330-jakarta-inject-vs-spring-autowired/), [JPA·JTA](/posts/jsr-338-jpa-and-jsr-907-jta-transactions/), [Servlet 필터](/posts/jsr-340-jakarta-servlet-filter-vs-interceptor/), [JMM](/posts/jsr-133-java-memory-model-happens-before/), [동시성](/posts/jsr-166-java-util-concurrent-and-flow/), [JSpecify](/posts/jsr-305-to-jspecify-java-nullability/) 글에서 코드와 함께 이어집니다.

### 참고 자료

{% linkpreview "https://jcp.org/en/procedures/overview" %}

{% linkpreview "https://openjdk.org/jeps/1" %}

{% linkpreview "https://jakarta.ee/specifications/" %}

{% linkpreview "https://spring.io/projects/spring-boot" %}
