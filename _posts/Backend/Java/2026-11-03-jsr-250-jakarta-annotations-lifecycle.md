---
title: "JSR-250 Jakarta Annotations와 Spring 빈 생명주기 내부 동작"
description: "JSR-250(@PostConstruct, @PreDestroy, @Resource, @Priority, @RolesAllowed)의 Spring 내부 처리 구조와 AOP 프록시 시점, 프로토타입 소멸 함정, Graceful Shutdown 연동을 정리합니다."
date: 2026-11-03 09:00:00 +0900
tags: [java, jsr, jakarta-ee, spring, spring-boot]
alt_url: /en/posts/jsr-250-jakarta-annotations-lifecycle/
mermaid: true
---

> Spring 애플리케이션에서 빈 초기화나 리소스 정리에 자주 쓰는 `@PostConstruct`와 `@PreDestroy`는 Spring 전용 기능이 아니라 JSR-250(Jakarta Annotations) 표준 스펙입니다. 이 글에서는 `CommonAnnotationBeanPostProcessor`가 JSR-250 어노테이션을 빈 생명주기 파이프라인에 연결하는 내부 동작과 `@PostConstruct` 안의 AOP 프록시 누락 원인, 프로토타입 빈 소멸 함정, Graceful Shutdown 연동까지 정리합니다.

> 본 글은 **Spring Boot 3.4(Spring Framework 6.2 / Spring Security 6.4 / Jakarta Annotations 2.1)** 환경을 기준으로 작성되었습니다. `jakarta.annotation-api`는 `spring-boot-starter`에 기본 포함되므로 별도 의존성 없이 바로 사용할 수 있습니다.
{: .prompt-info }

---

## 1. JSR-250(Jakarta Annotations)의 탄생 배경과 패키지 구조

자바 생태계가 확장되던 시기에 Servlet, JPA, EJB, JAX-WS 같은 개별 기술 스펙은 초기화 콜백이나 리소스 참조, 보안 역할 선언을 각자 독자적인 어노테이션과 XML 요소로 정의하고 있었습니다. 같은 목적의 선언을 프레임워크마다 다른 이름으로 중복 작성해야 하는 문제를 해결하기 위해 **JSR-250(Common Annotations for the Java Platform)**이 제정되었습니다. 여러 자바 플랫폼 스펙이 공통으로 재사용할 수 있는 표준 어노테이션 세트를 한 패키지로 통합한 것입니다.

이 스펙은 Java EE에서 Jakarta EE로 이관되면서 **Jakarta Annotations**로 명칭이 바뀌었고, Java 9~11 시기의 패키지 격변을 거쳤습니다. 과거 JDK 6~8에서는 `javax.annotation.*` 일부가 표준 JDK에 내장되어 있었지만, Java 9의 모듈 시스템(JPMS)에서 `java.xml.ws.annotation` 모듈이 폐기 예정(deprecated)으로 표시되었고 Java 11에서 JDK에서 완전히 제거되었습니다. 이후 Jakarta EE 9부터 네임스페이스가 `javax.annotation`에서 `jakarta.annotation`으로 전환되었으며, Spring Framework 6과 Spring Boot 3부터는 `jakarta.annotation.*` 패키지를 기본 표준으로 지원합니다. 레거시 프로젝트에서 Spring Boot 2에서 3으로 업그레이드할 때 `@PostConstruct`가 갑자기 호출되지 않는 사고가 종종 발생하는데, 이는 컴파일 클래스패스에 구버전 `javax.annotation-api`가 남아 있어 `javax.annotation.PostConstruct`를 잘못 import했기 때문입니다.

Spring 개발자가 실무에서 마주하는 JSR-250 핵심 어노테이션은 크게 생명주기, 의존성 주입, 우선순위, 보안의 네 영역으로 나뉩니다.

| 영역 | 어노테이션 | 패키지 | Spring 내부 처리 주체 |
| :--- | :--- | :--- | :--- |
| **생명주기** | `@PostConstruct`, `@PreDestroy` | `jakarta.annotation` | `CommonAnnotationBeanPostProcessor` (상위 `InitDestroyAnnotationBeanPostProcessor`) |
| **리소스 주입** | `@Resource`, `@Resources` | `jakarta.annotation` | `CommonAnnotationBeanPostProcessor` |
| **우선순위** | `@Priority` | `jakarta.annotation` | `AnnotationAwareOrderComparator`, `DefaultListableBeanFactory` |
| **메서드 보안** | `@RolesAllowed`, `@PermitAll`, `@DenyAll` | `jakarta.annotation.security` | `Jsr250AuthorizationManager` (`@EnableMethodSecurity(jsr250Enabled = true)`) |

JSR-250의 실무적 가치는 특정 프레임워크 API(`InitializingBean`, `DisposableBean` 등)에 도메인이나 인프라 클래스를 결합하지 않고도 표준 방식으로 생명주기와 메타데이터를 선언할 수 있다는 점에 있습니다. 다만 Spring 컨테이너가 이 표준 어노테이션을 어떤 `BeanPostProcessor` 시점에 가로채어 실행하는지 정확히 모른 채 사용하면, 트랜잭션 누락이나 종료 시점 리소스 누수 같은 미묘한 장애를 만나기 쉽습니다.

---

## 2. CommonAnnotationBeanPostProcessor와 빈 생명주기 실행 순서

Spring 컨테이너는 JSR-250 어노테이션을 직접 하드코딩해 처리하지 않고, `BeanPostProcessor` 확장 포인트인 `CommonAnnotationBeanPostProcessor`를 통해 파이프라인에 연결합니다. 클래스 계층을 한 단계 내려다보면 `CommonAnnotationBeanPostProcessor`는 `InitDestroyAnnotationBeanPostProcessor`를 상속하고 있으며, 이 상위 클래스가 `MergedBeanDefinitionPostProcessor`와 `DestructionAwareBeanPostProcessor` 인터페이스를 함께 구현합니다.

`CommonAnnotationBeanPostProcessor`의 생성자는 상위 클래스의 초기화·소멸 어노테이션 타입을 각각 `jakarta.annotation.PostConstruct`와 `jakarta.annotation.PreDestroy`로 등록합니다. 이후 빈이 생성될 때 내부 동작은 세 단계로 나뉘어 실행됩니다.

1. **메타데이터 수집(`postProcessMergedBeanDefinition`)**: 빈 인스턴스 생성 직후, 리플렉션으로 클래스 계층 전체를 스캔해 `@PostConstruct`와 `@PreDestroy` 메서드를 찾아 `LifecycleMetadata`로 캐싱합니다. 이때 찾은 메서드를 `RootBeanDefinition`의 외부 관리 초기화·소멸 메서드 목록에 등록해, 같은 메서드가 XML이나 `@Bean` 설정과 겹쳐 두 번 호출되는 일을 방지합니다.
2. **초기화 실행(`postProcessBeforeInitialization`)**: 의존성 주입(`populateBean`)과 `Aware` 인터페이스 콜백이 끝난 직후, `InitDestroyAnnotationBeanPostProcessor`가 수집해 둔 `@PostConstruct` 메서드를 호출합니다.
3. **소멸 실행(`postProcessBeforeDestruction`)**: 컨테이너가 종료되며 싱글톤 빈을 파기할 때 `DisposableBeanAdapter`가 등록된 `DestructionAwareBeanPostProcessor`들을 순회하며 `@PreDestroy` 메서드를 먼저 실행합니다.

Spring은 JSR-250 어노테이션 외에도 `InitializingBean`/`DisposableBean` 인터페이스와 `@Bean(initMethod, destroyMethod)` 설정을 함께 제공합니다. 한 빈에 세 방식이 모두 선언되어 있다면 Spring 컨테이너는 `AbstractAutowireCapableBeanFactory.initializeBean()`과 `DisposableBeanAdapter.destroy()` 내부 순서에 따라 아래 흐름대로 콜백을 호출합니다.

```mermaid
flowchart TD
    CREATE["1. 빈 생성 및 DI 완료<br/>(생성자, @Autowired, @Resource)"] --> BEFORE["2. postProcessBeforeInitialization<br/>(@PostConstruct 실행)"]
    BEFORE --> INIT["3. InitializingBean.afterPropertiesSet()<br/>및 @Bean(initMethod)"]
    INIT --> AFTER["4. postProcessAfterInitialization<br/>(AOP 프록시 생성)"]
    AFTER --> READY["5. SmartInitializingSingleton 및<br/>ApplicationReadyEvent"]
    READY -->|"컨텍스트 종료"| DESTROY["6. @PreDestroy -> DisposableBean<br/>-> @Bean(destroyMethod)"]
```

아래 코드는 하나의 빈에 세 가지 생명주기 콜백을 모두 선언해 실제 호출 순서를 확인하는 최소 예제입니다.

```java
// src/main/java/com/example/lifecycle/LifecycleDemoBean.java
package com.example.lifecycle;

import jakarta.annotation.PostConstruct;
import jakarta.annotation.PreDestroy;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.DisposableBean;
import org.springframework.beans.factory.InitializingBean;

public class LifecycleDemoBean implements InitializingBean, DisposableBean {

    private static final Logger log = LoggerFactory.getLogger(LifecycleDemoBean.class);

    public LifecycleDemoBean() {
        log.info("[1] 생성자 호출");
    }

    @PostConstruct
    public void postConstruct() {
        log.info("[2] @PostConstruct 실행 (postProcessBeforeInitialization)");
    }

    @Override
    public void afterPropertiesSet() {
        log.info("[3] InitializingBean.afterPropertiesSet() 실행");
    }

    public void customInit() {
        log.info("[4] @Bean(initMethod) 실행");
    }

    @PreDestroy
    public void preDestroy() {
        log.info("[5] @PreDestroy 실행 (postProcessBeforeDestruction)");
    }

    @Override
    public void destroy() {
        log.info("[6] DisposableBean.destroy() 실행");
    }

    public void customDestroy() {
        log.info("[7] @Bean(destroyMethod) 실행");
    }
}
```

```java
// src/main/java/com/example/lifecycle/LifecycleConfig.java
package com.example.lifecycle;

import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;

@Configuration
public class LifecycleConfig {

    @Bean(initMethod = "customInit", destroyMethod = "customDestroy")
    public LifecycleDemoBean lifecycleDemoBean() {
        return new LifecycleDemoBean();
    }
}
```

애플리케이션을 기동했다가 정상 종료하면 콘솔에 `[1]`부터 `[7]`까지 정확히 순서대로 출력됩니다. Jakarta Annotations 스펙과 Spring 구현이 요구하는 메서드 제약도 함께 확인해 두어야 합니다. `@PostConstruct`와 `@PreDestroy` 메서드는 **매개변수가 없어야 하며**(파라미터를 선언하면 Spring이 `IllegalStateException`을 던집니다), `static` 메서드는 허용되지 않습니다. 상속 계층에 여러 `@PostConstruct`가 선언된 경우 부모 클래스의 초기화 메서드가 자식보다 먼저 실행되고, `@PreDestroy`는 반대로 자식 클래스가 부모보다 먼저 정리됩니다.

실무에서 세 방식 중 무엇을 선택할지는 빈의 소유권으로 판단합니다. 직접 작성한 클래스라면 Spring 인터페이스 결합을 피할 수 있는 `@PostConstruct`와 `@PreDestroy`를 기본으로 씁니다. 반면 외부 라이브러리 클래스처럼 소스를 수정할 수 없을 때는 `@Bean(initMethod, destroyMethod)`를 사용합니다. `InitializingBean`과 `DisposableBean`은 프레임워크 내부 코드나 라이브러리 확장점이 아닌 일반 애플리케이션 코드에서는 굳이 구현할 이유가 적습니다. 또한 `@Bean`은 기본적으로 `destroyMethod = "(inferred)"`가 활성화되어 있어 빈 클래스에 인자 없는 `public void close()`나 `shutdown()` 메서드가 있으면 자동 호출됩니다. 만약 자동 호출을 막아야 하는 커넥션 래퍼나 공유 리소스라면 `@Bean(destroyMethod = "")`로 명시적으로 비활성화해야 합니다.

---

## 3. @PostConstruct 내부에서 @Transactional과 AOP 프록시가 동작하지 않는 이유

실무에서 `@PostConstruct`와 관련해 가장 자주 발생하는 장애는 초기화 메서드 안에서 데이터베이스에 초기 시드 데이터를 넣거나 캐시를 워밍업하려고 `@Transactional`, `@Cacheable`, `@Async`를 붙였는데 전혀 적용되지 않는 상황입니다. 트랜잭션이 열리지 않아 `LazyInitializationException`이 터지거나, 롤백이 되어야 할 작업이 부분 커밋되어 버립니다.

이 문제가 발생하는 근본 원인은 **AOP 프록시 생성 시점**과 **내부 호출(Self-Invocation)**이라는 두 가지 메커니즘이 맞물려 있기 때문입니다.

첫째, **프록시 생성 시점의 선후 관계**입니다. 앞서 살펴본 것처럼 `CommonAnnotationBeanPostProcessor`는 `postProcessBeforeInitialization()` 단계에서 `@PostConstruct`를 실행합니다. 반면 Spring AOP의 핵심인 `AbstractAutoProxyCreator`(`AnnotationAwareAspectJAutoProxyCreator`)는 그보다 뒤인 **`postProcessAfterInitialization()` 단계**에서 원본 타겟 객체를 JDK 동적 프록시나 CGLIB 프록시로 감쌉니다. 즉 `@PostConstruct`가 실행되는 순간에는 아직 해당 빈의 AOP 프록시 객체 자체가 생성되지 않았습니다. `InitDestroyAnnotationBeanPostProcessor`는 리플렉션으로 원본(Target) 인스턴스의 메서드를 직접 호출할 뿐이므로, `TransactionInterceptor` 같은 어드바이스 체인을 거칠 수 없습니다.

둘째, **설령 다른 시점이더라도 같은 클래스 내부 메서드를 `this`로 호출하면 프록시를 우회(Self-Invocation)**합니다. `@PostConstruct` 메서드에 `@Transactional`을 직접 붙이든, `@PostConstruct` 안에서 같은 빈의 `@Transactional` 메서드를 `this.loadInitialData()` 형태로 호출하든 결과는 동일하게 트랜잭션이 적용되지 않습니다.

초기화 시점에 트랜잭션이나 AOP 프록시가 반드시 필요하다면 시점을 뒤로 미루거나 명시적 트랜잭션 경계를 사용해야 합니다. 각 대안은 실행 시점과 장애 전파 방식이 다르므로 용도에 따라 구분해 선택해야 합니다.

| 초기화 방식 | 실행 시점 | AOP 프록시 적용 | 실패 시 기동 중단 여부 | 적합한 사용처 |
| :--- | :--- | :--- | :--- | :--- |
| **`@PostConstruct`** | 빈 초기화 중 (`BeforeInit`) | 불가 | 즉시 기동 실패 | 주입 값 검증, 로컬 자료구조 구성, 외부 소켓·클라이언트 초기화 |
| **`SmartInitializingSingleton`** | 모든 비지연 싱글톤 생성·프록시 완료 직후 | **가능** (프록시 빈 참조 시) | 즉시 기동 실패 | 전체 싱글톤 준비 후 트래픽 유입 전 필수 초기화 |
| **`ApplicationRunner` / `CommandLineRunner`** | 컨텍스트 리프레시 완료, `ApplicationReadyEvent` 직전 | **가능** | 즉시 기동 실패 | CLI 인자 기반 초기 작업, 시드 데이터 검증 |
| **`@EventListener(ApplicationReadyEvent.class)`** | 웹 서버 기동 및 앱 준비 완료 후 | **가능** | 기본 리스너 예외 시 전파 (단, 이미 포트 개방 후) | 비핵심 캐시 워밍업, 백그라운드 준비 작업 |
| **`TransactionTemplate` (in `@PostConstruct`)** | 빈 초기화 중 | 프로그래밍 방식 트랜잭션 직접 실행 | 즉시 기동 실패 | 다른 빈이 의존하는 데이터를 초기화 단계에서 반드시 커밋해야 할 때 |

> 주의: `@EventListener(ContextRefreshedEvent.class)`는 웹 계층이나 부모/자식 컨텍스트 구조(예: Actuator 관리 포트 분리)에 따라 두 번 이상 발행될 수 있습니다. 단일 실행이 필요한 부트스트랩 작업에는 `ApplicationReadyEvent`나 `ApplicationRunner`를 우선 검토하고, 트래픽을 받기 전에 반드시 실패를 감지해야 하는 필수 초기화라면 `ApplicationRunner`나 `TransactionTemplate`을 선택하는 편이 안전합니다.
{: .prompt-warning }

아래 코드는 트래픽 유입 후 캐시를 워밍업하는 `ApplicationReadyEvent` 방식과, 빈 초기화 시점에 반드시 트랜잭션을 커밋해야 할 때 쓰는 `TransactionTemplate` 방식을 나란히 보여줍니다.

```java
// src/main/java/com/example/lifecycle/CacheWarmupListener.java
package com.example.lifecycle;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.boot.context.event.ApplicationReadyEvent;
import org.springframework.context.event.EventListener;
import org.springframework.stereotype.Component;
import org.springframework.transaction.annotation.Transactional;

@Component
public class CacheWarmupListener {

    private static final Logger log = LoggerFactory.getLogger(CacheWarmupListener.class);

    // 모든 빈과 AOP 프록시 생성이 완료된 뒤 프록시를 통해 호출됨
    @EventListener(ApplicationReadyEvent.class)
    @Transactional(readOnly = true)
    public void warmupCache() {
        log.info("트랜잭션 프록시 경계 안에서 초기 캐시 적재 시작");
        // Repository 조회 및 로컬/분산 캐시 적재
    }
}
```

```java
// src/main/java/com/example/lifecycle/MandatorySeedInitializer.java
package com.example.lifecycle;

import jakarta.annotation.PostConstruct;
import org.springframework.stereotype.Component;
import org.springframework.transaction.support.TransactionTemplate;

@Component
public class MandatorySeedInitializer {

    private final TransactionTemplate transactionTemplate;

    public MandatorySeedInitializer(TransactionTemplate transactionTemplate) {
        this.transactionTemplate = transactionTemplate;
    }

    @PostConstruct
    public void ensureBasePolicy() {
        // AOP 프록시 대신 프로그래밍 방식으로 트랜잭션 경계를 직접 연다
        transactionTemplate.executeWithoutResult(status -> {
            // 다른 빈이 기동 중 참조해야 하는 필수 기준 데이터 적재
        });
    }
}
```

**언제 `@PostConstruct`를 쓰지 말아야 하는가**도 명확히 선을 그어 두어야 합니다. 첫째, 외부 HTTP 호출이나 대용량 DB 풀스캔처럼 수 초 이상 블로킹되는 작업은 `@PostConstruct`에 넣지 않습니다. 빈 생성 단계가 길어지면 Kubernetes나 Docker의 `startupProbe`·헬스체크 타임아웃에 걸려 컨테이너가 재시작 루프에 빠질 수 있습니다. 둘째, `@Transactional`, `@Retryable`, `@Cacheable` 등 프록시 기반 어드바이스에 의존하는 로직은 `@PostConstruct`에서 분리해야 합니다. 셋째, 순수 단위 테스트에서 `new MyService(...)`로 생성할 때 반드시 실행되어야 하는 불변식 검증은 생성자 자체에 두는 편이 낫습니다. `@PostConstruct`는 Spring 컨테이너 없이 `new`로 생성하면 호출되지 않기 때문입니다.

---

## 4. 프로토타입 빈 @PreDestroy 미호출과 Graceful Shutdown 연동

초기화만큼이나 운영 장애로 직결되는 영역이 소멸 콜백(`@PreDestroy`)입니다. 특히 프로토타입 스코프 빈과 컨테이너 기반 배포 환경의 Graceful Shutdown 조합에서 예상치 못한 리소스 누수나 강제 종료가 자주 발생합니다.

먼저 **프로토타입(`@Scope("prototype")`) 빈의 `@PreDestroy` 미호출 함정**입니다. Spring 컨테이너는 프로토타입 빈을 요청받을 때마다 새 인스턴스를 만들고, 의존성 주입과 `@PostConstruct` 초기화까지는 정상적으로 수행합니다. 그러나 초기화된 인스턴스를 호출자에게 반환하는 순간 컨테이너는 해당 인스턴스에 대한 참조를 더 이상 추적하지 않습니다. 내부적으로 `AbstractBeanFactory.registerDisposableBeanIfNecessary()`는 싱글톤이거나 자체 소멸 콜백을 지원하는 스코프(예: `request`, `session`)만 소멸 목록에 등록하고, 프로토타입 빈은 건너뜁니다. 만약 컨테이너가 수만 번 생성된 프로토타입 빈을 모두 붙들고 있으면 그 자체가 심각한 메모리 누수가 되기 때문입니다.

따라서 파일 핸들, 네트워크 소켓, 전용 스레드 풀을 보유한 프로토타입 빈에 `@PreDestroy`만 붙여 두면 애플리케이션이 종료될 때까지 리소스가 영원히 해제되지 않습니다. 이런 경우에는 두 가지 중 하나를 명시적으로 설계해야 합니다. 첫째, 프로토타입 빈이 `AutoCloseable`을 구현하고 호출자가 `try-with-resources`로 수명을 직접 닫는 방식입니다. 둘째, 꼭 Spring 소멸 파이프라인을 태워야 한다면 `ConfigurableListableBeanFactory.destroyBean(bean)`을 명시적으로 호출하거나 `BeanPostProcessor`에서 생성된 인스턴스를 별도 레지스트리로 관리해 종료 시 정리합니다.

```java
// src/main/java/com/example/lifecycle/TempExportSession.java
package com.example.lifecycle;

import jakarta.annotation.PostConstruct;
import jakarta.annotation.PreDestroy;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.context.annotation.Scope;
import org.springframework.stereotype.Component;

@Component
@Scope("prototype")
public class TempExportSession implements AutoCloseable {

    private static final Logger log = LoggerFactory.getLogger(TempExportSession.class);

    @PostConstruct
    public void open() {
        log.info("프로토타입 세션 초기화 완료 (호출됨)");
    }

    // 주의: Spring 컨테이너 종료 시 프로토타입 빈의 @PreDestroy는 호출되지 않음
    @PreDestroy
    public void ignoredPreDestroy() {
        log.warn("이 메서드는 컨테이너에 의해 자동 호출되지 않습니다");
    }

    @Override
    public void close() {
        log.info("호출자가 try-with-resources로 리소스 명시적 해제");
    }
}
```

다음으로 **싱글톤 빈의 `@PreDestroy`와 Spring Boot Graceful Shutdown의 실행 순서**를 살펴보겠습니다. Spring Boot 2.3부터 도입된 Graceful Shutdown(`server.shutdown=graceful`)은 `SIGTERM` 시그널을 받았을 때 진행 중인 HTTP 요청을 끊지 않고 마무리한 뒤 컨텍스트를 닫는 기능입니다. 이때 `@PreDestroy`가 너무 일찍 실행되어 DB 커넥션 풀이나 Redis 클라이언트를 먼저 닫아 버리면, 아직 처리 중인 요청이 `Pool has been closed` 예외를 뿜으며 실패하게 됩니다.

다행히 Spring은 이 순서를 `Lifecycle` 단계와 `destroySingletons()` 단계로 분리해 안전하게 조율합니다.

```mermaid
flowchart TD
    SIG["1. SIGTERM 수신<br/>(JVM Shutdown Hook 작동)"] --> STOP_WEB["2. WebServerGracefulShutdownLifecycle<br/>신규 요청 차단 및 진행 중 요청 드레인"]
    STOP_WEB --> SMART["3. SmartLifecycle.stop()<br/>(메시지 리스너·스케줄러 중단)"]
    SMART --> PRE["4. @PreDestroy 실행<br/>(DestructionAwareBeanPostProcessor)"]
    PRE --> DISP["5. DisposableBean.destroy() 및<br/>@Bean(destroyMethod)"]
    DISP --> EXIT["6. 커넥션 풀 종료 후 JVM 정상 종료"]
```

`application.yml`에서 Graceful Shutdown과 페이즈 타임아웃을 설정하면 다음과 같이 동작합니다.

```yaml
# src/main/resources/application.yml
server:
  shutdown: graceful

spring:
  lifecycle:
    timeout-per-shutdown-phase: 30s
```

`SIGTERM`이 도착하면 `AbstractApplicationContext`에 등록된 JVM Shutdown Hook이 `doClose()`를 호출합니다. 먼저 `DefaultLifecycleProcessor.stopBeans()`가 동작해 `WebServerGracefulShutdownLifecycle`이 신규 요청을 거절하고 진행 중이던 요청이 끝날 때까지 최대 `timeout-per-shutdown-phase`(기본 30초) 동안 대기합니다. 웹 서버 드레인과 다른 `SmartLifecycle` 빈들의 중지가 끝난 뒤에야 `DefaultSingletonBeanRegistry.destroySingletons()`가 실행되며, 바로 이 시점에 `@PreDestroy` -> `DisposableBean.destroy()` -> `@Bean(destroyMethod)` 순서로 빈이 정리됩니다.

> 주의: Docker나 Kubernetes 환경에서 컨테이너의 `ENTRYPOINT`를 Shell Form(`sh -c "java -jar app.jar"`)으로 작성하면 PID 1인 셸이 `SIGTERM`을 JVM으로 전달하지 않아, 유예 시간 후 `SIGKILL`로 강제 종료되며 **`@PreDestroy`가 단 한 번도 실행되지 않습니다.** 컨테이너 환경에서 `SIGTERM` 전달과 PID 1 처리 방식은 [Docker 컨테이너 PID 1 프로세스와 Graceful Shutdown 설정](/posts/docker-pid1-graceful-shutdown-tini/) 글에서 자세히 다루고 있습니다.
{: .prompt-warning }

또한 `@PreDestroy` 메서드 안에서 예외가 발생하면 Spring은 경고 로그를 남기고 나머지 빈들의 소멸 콜백을 계속 진행하지만, 블로킹 작업이 오래 걸려 Kubernetes의 `terminationGracePeriodSeconds`를 초과하면 프로세스가 강제 종료됩니다. 따라서 `@PreDestroy`에는 외부 API 재시도 같은 무거운 작업 대신 큐 플러시, 스레드 풀 `shutdown()` + 짧은 `awaitTermination()`, 로컬 핸들 반납처럼 빠르고 결정적인 정리 로직만 두어야 합니다.

---

## 5. @Resource와 @Autowired의 주입 전략 및 선택 기준

JSR-250의 `@Resource`는 본래 Jakarta EE 환경에서 JNDI(Java Naming and Directory Interface) 리소스를 이름으로 조회하기 위해 설계된 어노테이션입니다. Spring의 `CommonAnnotationBeanPostProcessor`는 `postProcessProperties()` 단계에서 `@Resource`를 감지하고, 별도 JNDI 설정이 없으면 Spring `BeanFactory`에서 빈을 찾아 주입하는 방식으로 통합했습니다.

문제는 `@Resource`와 Spring의 `@Autowired`(및 JSR-330 `@Inject`)가 **빈을 탐색하는 우선순위와 지원 위치가 구조적으로 다르다**는 점입니다.

- **`@Resource` (이름 우선 -> 타입 폴백)**:
  1. `@Resource(name = "smsSender")`처럼 `name` 속성이 명시되면 **오직 해당 이름의 빈만** 조회합니다. 이름이 일치하는 빈이 없으면 타입 폴백 없이 바로 `NoSuchBeanDefinitionException`이 발생합니다.
  2. `name` 속성을 생략하면 필드명이나 세터 메서드명에서 추론한 이름(`emailSender`)으로 먼저 빈을 찾습니다.
  3. 추론한 이름의 빈이 없을 때만 타입(Type) 기준으로 폴백 조회를 수행합니다.
- **`@Autowired` (타입 우선 -> 한정자/이름 좁히기)**:
  1. 먼저 타입이 호환되는 모든 후보 빈을 조회합니다.
  2. 후보가 2개 이상이면 `@Primary`, `@Priority`, `@Qualifier`, 그리고 마지막으로 파라미터·필드 이름 순으로 대상을 좁힙니다.

`@Autowired`와 JSR-330 `@Inject`의 세부 비교는 [JSR-330 Jakarta Inject와 Spring @Autowired 동작 비교](/posts/jsr-330-jakarta-inject-vs-spring-autowired/)에서 정리했으므로, 여기서는 `@Resource`와 `@Autowired`의 결정적 차이를 표로 비교합니다.

| 비교 항목 | `@Resource` (JSR-250) | `@Autowired` (Spring) |
| :--- | :--- | :--- |
| **패키지** | `jakarta.annotation.Resource` | `org.springframework.beans.factory.annotation.Autowired` |
| **탐색 우선순위** | **이름(Name) 우선** -> (name 생략 시) 타입 폴백 | **타입(Type) 우선** -> `@Primary` / `@Qualifier` / 이름 |
| **적용 가능 위치** | 필드, 단일 파라미터 세터 (**생성자 주입 불가**) | 생성자, 필드, 세터, 다중 파라미터 메서드 |
| **처리 프로세서** | `CommonAnnotationBeanPostProcessor` | `AutowiredAnnotationBeanPostProcessor` |
| **선택적 주입** | 미지원 (빈 누락 시 예외 발생) | `required = false`, `Optional<T>`, `@Nullable` 지원 |
| **컬렉션·제네릭 주입** | 이름 기반 단일 빈 중심 | `List<T>`, `Map<String, T>` 다중 빈 주입에 최적화 |

아래 예제는 동일 인터페이스(`NotificationSender`)의 두 구현체(`emailSender`, `smsSender`)를 각각 `@Resource`와 생성자 주입 + `@Qualifier`로 주입하는 코드입니다.

```java
// src/main/java/com/example/resource/NotificationSender.java
package com.example.resource;

public interface NotificationSender {
    void send(String target, String message);
}
```

```java
// src/main/java/com/example/resource/AlertService.java
package com.example.resource;

import jakarta.annotation.Resource;
import org.springframework.beans.factory.annotation.Qualifier;
import org.springframework.stereotype.Service;

@Service
public class AlertService {

    // 1. @Resource: 이름("smsSender")을 우선 조회 (생성자 주입 불가, final 선언 불가)
    @Resource(name = "smsSender")
    private NotificationSender smsSender;

    // 2. 생성자 주입 + @Qualifier: final 불변성 보장과 순수 단위 테스트에 유리
    private final NotificationSender emailSender;

    public AlertService(@Qualifier("emailSender") NotificationSender emailSender) {
        this.emailSender = emailSender;
    }

    public void alertAll(String target, String message) {
        emailSender.send(target, message);
        smsSender.send(target, message);
    }
}
```

**언제 `@Resource`를 쓰지 말아야 하는가**에 대한 답은 명확합니다. `@Resource`는 JSR-250 스펙상 `ElementType.CONSTRUCTOR`를 타겟으로 지원하지 않아 **생성자 주입이 원천적으로 불가능**합니다. 필드 주입이나 세터 주입을 강제하므로 `final` 불변 필드를 만들 수 없고, 순환 참조를 기동 시점에 조기 탐지하기 어렵고, Spring 컨테이너 없이 `new AlertService(...)`로 순수 단위 테스트를 작성하기도 번거롭습니다. 또한 빈 이름에 강하게 결합되어 있어 리팩토링으로 빈 이름이나 필드명을 바꾸는 순간 런타임 주입 실패로 이어집니다. 따라서 신규 Spring/Kotlin 프로젝트에서는 **생성자 주입 + `@Qualifier`**(또는 커스텀 한정자 어노테이션)를 기본 표준으로 삼고, `@Resource`는 레거시 Java EE 코드 마이그레이션이나 JNDI 연동이 꼭 필요한 특수한 경우에만 제한적으로 유지하는 편이 합리적입니다.

---

## 6. @Priority와 JSR-250 보안 어노테이션의 Spring 통합

실무에서 JSR-250을 이야기할 때 `@PostConstruct`, `@PreDestroy`, `@Resource`만 떠올리기 쉽지만, Jakarta Annotations에는 Spring과 Spring Security가 직접 인식하는 두 가지 중요한 표준 어노테이션 군이 더 있습니다. 바로 **`@Priority`**와 **JSR-250 보안 어노테이션(`@RolesAllowed`, `@PermitAll`, `@DenyAll`)**입니다.

**`@Priority`와 Spring `@Order`의 차이**

`jakarta.annotation.Priority`는 정수 값(`int value()`)으로 우선순위를 선언하는 표준 어노테이션이며, 숫자가 낮을수록 높은 우선순위를 가집니다. Spring의 `AnnotationAwareOrderComparator`는 `Ordered` 인터페이스, Spring `@Order` 어노테이션과 함께 **`@Priority`도 자동으로 인식**해 `List<T>`나 `BeanPostProcessor`, `Filter` 등의 정렬 순서를 결정합니다.

그런데 `@Priority`에는 `@Order`에 없는 한 가지 중요한 동작 차이가 있습니다. 동일 타입의 후보 빈이 여러 개 등록되어 단일 빈을 주입해야 할 때, `@Order`는 리스트 정렬에만 관여할 뿐 단일 주입 모호성(`NoUniqueBeanDefinitionException`)을 해결하지 못합니다. 반면 **`@Priority`는 `DefaultListableBeanFactory.determineHighestPriorityCandidate()`에 의해 단일 주입 후보 선택기(tie-breaker)로도 동작**합니다.

```java
// src/main/java/com/example/priority/DiscountPolicy.java
package com.example.priority;

import jakarta.annotation.Priority;
import org.springframework.stereotype.Component;

public interface DiscountPolicy {
    int discount(int amount);
}

@Component
@Priority(1) // 숫자가 낮아 단일 주입 시 우선 선택됨
class VipDiscountPolicy implements DiscountPolicy {
    @Override
    public int discount(int amount) {
        return amount / 10;
    }
}

@Component
@Priority(2)
class StandardDiscountPolicy implements DiscountPolicy {
    @Override
    public int discount(int amount) {
        return amount / 20;
    }
}
```

단, `@Priority`는 메서드 레벨 선언을 지원하지 않으므로 `@Bean` 팩토리 메서드에는 붙일 수 없고 클래스 레벨에만 선언해야 합니다. 또한 `@Primary`가 붙은 빈이 존재하면 `@Primary`가 `@Priority`보다 먼저 선택되며, `@Priority` 값이 동일한 빈이 두 개 이상이면 여전히 `NoUniqueBeanDefinitionException`이 발생합니다. Spring 전용 프로젝트라면 단일 후보 지정은 의도가 명확한 `@Primary`, 컬렉션 정렬은 `@Order`로 역할을 분리하는 편이 읽기 쉽고, Jakarta EE 호환성이 필요한 공용 모듈에서만 `@Priority`를 선택하는 것이 좋습니다.

**`@RolesAllowed`, `@PermitAll`, `@DenyAll`과 Spring Security**

`jakarta.annotation.security` 패키지의 `@RolesAllowed`, `@PermitAll`, `@DenyAll`은 메서드 단위 인가(Authorization)를 선언하는 JSR-250 표준 어노테이션입니다. Spring Security 6(Spring Boot 3) 환경에서는 `@EnableMethodSecurity(jsr250Enabled = true)`를 활성화하면 `Jsr250AuthorizationManager`가 이 세 어노테이션을 가로채어 인가를 수행합니다.

```java
// src/main/java/com/example/security/MethodSecurityConfig.java
package com.example.security;

import org.springframework.context.annotation.Configuration;
import org.springframework.security.config.annotation.method.configuration.EnableMethodSecurity;

@Configuration
@EnableMethodSecurity(jsr250Enabled = true)
public class MethodSecurityConfig {
}
```

```java
// src/main/java/com/example/security/AdminReportService.java
package com.example.security;

import jakarta.annotation.security.DenyAll;
import jakarta.annotation.security.PermitAll;
import jakarta.annotation.security.RolesAllowed;
import org.springframework.stereotype.Service;

@Service
public class AdminReportService {

    // Spring Security가 기본적으로 "ROLE_" 접두사를 붙여 "ROLE_ADMIN" 권한을 검사
    @RolesAllowed("ADMIN")
    public String exportAuditLog() {
        return "audit-report";
    }

    @PermitAll
    public String publicNotice() {
        return "service-status-ok";
    }

    @DenyAll
    public void deprecatedInternalOperation() {
        // 모든 호출을 거부 (AccessDeniedException 발생)
    }
}
```

`@RolesAllowed("ADMIN")`은 내부적으로 기본 접두사 `ROLE_`을 붙여 `Authentication`의 `GrantedAuthority` 중 `ROLE_ADMIN` 보유 여부를 검사합니다. 이미 `"ROLE_ADMIN"`처럼 접두사가 포함된 문자열을 넘기면 중복으로 붙이지 않고 그대로 검사합니다. 다만 이 JSR-250 보안 어노테이션은 **정적인 역할 문자열 비교만 가능**합니다. "요청자가 해당 주문의 소유자인지(`#order.ownerId == authentication.name`)" 같은 도메인 객체 기반 인가나, 메서드 반환값 검증(`@PostAuthorize`)이 필요하다면 SpEL을 지원하는 Spring Security의 `@PreAuthorize`를 사용해야 합니다.

---

## 7. 실무 적용 체크리스트와 정리

JSR-250(Jakarta Annotations)은 단순한 편의 어노테이션 모음이 아니라, `CommonAnnotationBeanPostProcessor`와 `InitDestroyAnnotationBeanPostProcessor`, `AnnotationAwareOrderComparator`, `Jsr250AuthorizationManager`를 통해 Spring 컨테이너 깊숙이 통합된 표준 확장 계약입니다. 내부 실행 시점과 프록시 경계, 스코프 제약을 이해하고 쓰면 프레임워크 결합도를 낮추면서도 초기화·종료 장애를 예방할 수 있습니다.

실무 코드에 JSR-250을 적용하거나 코드 리뷰할 때 아래 다섯 가지를 점검해 보시기 바랍니다.

1. **패키지 import 일관성 확인**: Spring Boot 3 이상에서 모든 생명주기·리소스·보안 어노테이션이 `javax.annotation.*`가 아닌 `jakarta.annotation.*`에서 import되었는지 확인합니다.
2. **`@PostConstruct`와 AOP 프록시 분리**: `@PostConstruct` 내부에 `@Transactional`, `@Cacheable`, `@Async`가 함께 선언되어 있거나 블로킹 네트워크 I/O가 들어 있다면, `ApplicationRunner`, `ApplicationReadyEvent`, 또는 `TransactionTemplate`으로 분리합니다.
3. **프로토타입 빈 소멸 경로 점검**: `@Scope("prototype")` 빈에 `@PreDestroy`를 선언해 두었다면 실제로 호출되지 않으므로 `AutoCloseable`이나 명시적 해제 경로로 교체합니다.
4. **컨테이너 Graceful Shutdown 검증**: `server.shutdown=graceful` 설정과 함께 Dockerfile이 `exec` 형식 엔트리포인트(또는 `tini`)로 `SIGTERM`을 JVM에 정상 전달해 `@PreDestroy` 로그가 찍히는지 종료 테스트로 확인합니다.
5. **주입 및 보안 어노테이션 선택 기준 통일**: 신규 의존성 주입은 `@Resource` 대신 생성자 주입 + `@Qualifier`를 기본으로 두고, 정적 역할 검사 이상의 인가 로직은 `@RolesAllowed` 대신 `@PreAuthorize`를 사용합니다.

### 참고 자료

{% linkpreview "https://jakarta.ee/specifications/annotations/2.1/" %}

{% linkpreview "https://docs.spring.io/spring-framework/reference/core/beans/annotation-config/postconstruct-and-predestroy-annotations.html" %}

{% linkpreview "https://docs.spring.io/spring-framework/reference/core/beans/annotation-config/resource.html" %}

{% linkpreview "https://docs.spring.io/spring-security/reference/servlet/authorization/method-security.html" %}
