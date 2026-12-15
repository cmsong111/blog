---
title: "JSR-250 Jakarta Annotations and Spring bean lifecycle internals"
description: "How Spring processes JSR-250 lifecycle, @Resource, @Priority, and security annotations, why AOP fails in @PostConstruct, and graceful shutdown ordering."
date: 2026-11-03 09:00:00 +0900
tags: [java, jsr, jakarta-ee, spring, spring-boot]
alt_url: /posts/jsr-250-jakarta-annotations-lifecycle/
mermaid: true
---

> `@PostConstruct` and `@PreDestroy` look like Spring annotations, but they belong to JSR-250 (Jakarta Annotations). This note traces how Spring's `CommonAnnotationBeanPostProcessor` wires JSR-250 annotations into the bean lifecycle, why `@Transactional` and AOP proxies don't run inside `@PostConstruct`, why prototype beans skip `@PreDestroy`, and how shutdown callbacks line up with graceful shutdown.

> All examples target **Spring Boot 3.4 (Spring Framework 6.2, Spring Security 6.4, Jakarta Annotations 2.1)**. `spring-boot-starter` pulls in `jakarta.annotation-api` transitively, so you don't need an extra dependency to use these annotations.
{: .prompt-info }

---

## 1. Why JSR-250 exists and what Jakarta Annotations covers

Early Java enterprise specs solved the same cross-cutting problems in different ways. Servlet, JPA, EJB, and JAX-WS each defined their own XML elements or annotations for initialization callbacks, resource lookups, and role checks. **JSR-250 (Common Annotations for the Java Platform)** pulled those overlapping concerns into one shared package so containers and frameworks could honor a single contract instead of inventing separate APIs.

The spec moved from Java EE to Jakarta EE under the name **Jakarta Annotations**, and its package history still trips up upgrades. JDK 6 through 8 shipped a subset of `javax.annotation.*` inside the standard runtime. Java 9 deprecated the `java.xml.ws.annotation` module under JPMS, and Java 11 removed it from the JDK altogether. Jakarta EE 9 then renamed the namespace from `javax.annotation` to `jakarta.annotation`. Spring Framework 6 and Spring Boot 3 recognize `jakarta.annotation.*` out of the box. When a service upgrades from Boot 2 to Boot 3 and `@PostConstruct` silently stops running, the cause is almost always a stale `javax.annotation-api` JAR still on the classpath and a leftover `import javax.annotation.PostConstruct` in the source file.

In a Spring application, JSR-250 covers four areas: bean lifecycle callbacks, name-based resource injection, priority ordering, and declarative method security.

| Area | Annotations | Package | Spring internal handler |
| :--- | :--- | :--- | :--- |
| **Lifecycle** | `@PostConstruct`, `@PreDestroy` | `jakarta.annotation` | `CommonAnnotationBeanPostProcessor` (extends `InitDestroyAnnotationBeanPostProcessor`) |
| **Resource lookup** | `@Resource`, `@Resources` | `jakarta.annotation` | `CommonAnnotationBeanPostProcessor` |
| **Priority ordering** | `@Priority` | `jakarta.annotation` | `AnnotationAwareOrderComparator`, `DefaultListableBeanFactory` |
| **Method security** | `@RolesAllowed`, `@PermitAll`, `@DenyAll` | `jakarta.annotation.security` | `Jsr250AuthorizationManager` (`@EnableMethodSecurity(jsr250Enabled = true)`) |

The main benefit of JSR-250 is portability without coupling your classes to Spring-specific interfaces like `InitializingBean` or `DisposableBean`. That convenience hides a trap, though. Spring doesn't execute these annotations in a vacuum—it hooks them into specific `BeanPostProcessor` phases. If you don't know which phase runs before AOP proxy creation or how shutdown hooks drain traffic before destroying singletons, you can easily ship broken transactions or leaked resources.

---

## 2. How CommonAnnotationBeanPostProcessor drives the bean lifecycle

Spring doesn't hardcode JSR-250 handling inside the core bean factory. Instead, it registers `CommonAnnotationBeanPostProcessor`, which extends `InitDestroyAnnotationBeanPostProcessor`. That parent class implements both `MergedBeanDefinitionPostProcessor` and `DestructionAwareBeanPostProcessor`, giving it hooks at metadata scan time, before initialization, and before destruction.

When `CommonAnnotationBeanPostProcessor` is instantiated, its constructor registers `jakarta.annotation.PostConstruct` as the init annotation type and `jakarta.annotation.PreDestroy` as the destroy annotation type. From there, a singleton bean passes through three distinct phases handled by this processor:

1. **Metadata collection (`postProcessMergedBeanDefinition`)**: Right after Spring creates the raw bean instance, the processor scans the class hierarchy via reflection, caches `@PostConstruct` and `@PreDestroy` methods in `LifecycleMetadata`, and records them as externally managed init/destroy methods on the `RootBeanDefinition`. That registration prevents Spring from invoking the same method twice if it also appears in XML or `@Bean` metadata.
2. **Initialization (`postProcessBeforeInitialization`)**: After dependency injection (`populateBean`) and `Aware` callbacks finish, `InitDestroyAnnotationBeanPostProcessor` invokes the cached `@PostConstruct` methods.
3. **Destruction (`postProcessBeforeDestruction`)**: When the container closes and tears down singletons, `DisposableBeanAdapter` loops through registered `DestructionAwareBeanPostProcessor` instances and runs `@PreDestroy` before any other destroy callback.

Spring also supports its own `InitializingBean`/`DisposableBean` interfaces and `@Bean(initMethod, destroyMethod)` attributes. If a single bean declares all three mechanisms, `AbstractAutowireCapableBeanFactory.initializeBean()` and `DisposableBeanAdapter.destroy()` enforce a strict order.

```mermaid
flowchart TD
    CREATE["1. Instantiate bean and inject dependencies<br/>(constructor, @Autowired, @Resource)"] --> BEFORE["2. postProcessBeforeInitialization<br/>(run @PostConstruct)"]
    BEFORE --> INIT["3. InitializingBean.afterPropertiesSet()<br/>then @Bean(initMethod)"]
    INIT --> AFTER["4. postProcessAfterInitialization<br/>(create AOP proxy)"]
    AFTER --> READY["5. SmartInitializingSingleton and<br/>ApplicationReadyEvent"]
    READY -->|"Close context"| DESTROY["6. @PreDestroy -> DisposableBean<br/>-> @Bean(destroyMethod)"]
```

You can verify the exact order locally by putting all three mechanisms on one bean, starting the Boot application, and triggering a graceful shutdown.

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
        log.info("[1] Constructor called");
    }

    @PostConstruct
    public void postConstruct() {
        log.info("[2] @PostConstruct (postProcessBeforeInitialization)");
    }

    @Override
    public void afterPropertiesSet() {
        log.info("[3] InitializingBean.afterPropertiesSet()");
    }

    public void customInit() {
        log.info("[4] @Bean(initMethod)");
    }

    @PreDestroy
    public void preDestroy() {
        log.info("[5] @PreDestroy (postProcessBeforeDestruction)");
    }

    @Override
    public void destroy() {
        log.info("[6] DisposableBean.destroy()");
    }

    public void customDestroy() {
        log.info("[7] @Bean(destroyMethod)");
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

When you start and stop the context cleanly, the logs print `[1]` through `[7]` in exact sequence. Keep the method signature rules in mind as well: `@PostConstruct` and `@PreDestroy` methods must take **zero parameters** (Spring throws `IllegalStateException` if any parameter is declared) and must not be `static`. In an inheritance hierarchy, superclass `@PostConstruct` methods run before subclass ones, while `@PreDestroy` runs in reverse order—subclass first, then superclass.

Choosing among the three mechanisms comes down to ownership. For classes I own, I default to `@PostConstruct` and `@PreDestroy` to keep Spring interfaces out of application code. For third-party library classes whose source I can't edit, I configure `@Bean(initMethod, destroyMethod)`. I rarely implement `InitializingBean` or `DisposableBean` outside framework extensions. Also remember that `@Bean` defaults to `destroyMethod = "(inferred)"`, which automatically invokes a public zero-arg `close()` or `shutdown()` method on the returned object. If you expose a shared wrapper that shouldn't be closed by the container, disable inference explicitly with `@Bean(destroyMethod = "")`.

---

## 3. Why @Transactional and AOP proxies do not run inside @PostConstruct

One of the most common Spring startup bugs looks innocent: you add `@Transactional`, `@Cacheable`, or `@Async` to a `@PostConstruct` method—or call another `@Transactional` method on the same class from `@PostConstruct`—to seed reference data or warm up a cache. The application starts without throwing a configuration error, yet no transaction opens. Lazy JPA associations fail with `LazyInitializationException`, or partial writes commit without rolling back on failure.

Two separate Spring mechanisms combine to break AOP here:

First, **the proxy doesn't exist yet**. As shown in the lifecycle diagram above, `CommonAnnotationBeanPostProcessor` invokes `@PostConstruct` during `postProcessBeforeInitialization()`. Spring's AOP auto-proxy creator (`AbstractAutoProxyCreator`, typically `AnnotationAwareAspectJAutoProxyCreator`) wraps the raw target instance in a JDK dynamic proxy or CGLIB subclass later, during `postProcessAfterInitialization()`. Because the proxy hasn't been created yet, `InitDestroyAnnotationBeanPostProcessor` calls the raw target object directly via reflection. `TransactionInterceptor` never enters the call stack.

Second, **self-invocation bypasses proxies anyway**. Even after a proxy exists, calling `this.loadInitialData()` from another method on the same bean invokes the target reference directly instead of going through the proxy wrapper. Putting `@Transactional` on a helper method inside the same class and calling it from `@PostConstruct` fails for both reasons at once.

If startup logic genuinely requires a transaction or another AOP interceptor, move it to a later hook or open the transaction programmatically. Each alternative differs in when it runs and whether a failure aborts application startup.

| Initialization hook | Execution phase | AOP proxy active | Aborts startup on failure | Best fit |
| :--- | :--- | :--- | :--- | :--- |
| **`@PostConstruct`** | During bean init (`BeforeInit`) | No | Yes | Validating injected config, building in-memory structures, opening local clients |
| **`SmartInitializingSingleton`** | Right after all non-lazy singletons and proxies are ready | **Yes** (when calling via injected proxy) | Yes | Mandatory work that must finish after all beans exist, before traffic arrives |
| **`ApplicationRunner` / `CommandLineRunner`** | After context refresh, before `ApplicationReadyEvent` | **Yes** | Yes | CLI-arg-driven bootstrap, mandatory seed verification |
| **`@EventListener(ApplicationReadyEvent.class)`** | After embedded web server starts and app is ready | **Yes** | Propagates from sync listener (port is already open) | Non-blocking cache warmup, background registration |
| **`TransactionTemplate` in `@PostConstruct`** | During bean init | Programmatic transaction boundary | Yes | Reference data that other beans need committed before context refresh ends |

> Watch out for `@EventListener(ContextRefreshedEvent.class)`: in setups with a parent/child context hierarchy (such as a separate Actuator management port), Spring can fire `ContextRefreshedEvent` more than once. For one-shot startup work, prefer `ApplicationReadyEvent` or `ApplicationRunner`. If a failure must stop the container from accepting traffic, use `ApplicationRunner` or `TransactionTemplate` instead of `ApplicationReadyEvent`.
{: .prompt-warning }

The two classes below show both patterns: `ApplicationReadyEvent` for post-startup cache warmup through a real transactional proxy, and `TransactionTemplate` when a bean must commit mandatory data during initialization itself.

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

    // Invoked through the transactional proxy after all beans are initialized
    @EventListener(ApplicationReadyEvent.class)
    @Transactional(readOnly = true)
    public void warmupCache() {
        log.info("Warming up cache inside a transactional proxy boundary");
        // Query repositories and populate local or distributed caches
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
        // Opens a programmatic transaction without relying on AOP proxying
        transactionTemplate.executeWithoutResult(status -> {
            // Insert or verify baseline rows needed by downstream beans
        });
    }
}
```

It helps to be explicit about **when not to use `@PostConstruct`**. Don't put slow network calls or full table scans inside `@PostConstruct`; stalling bean creation extends context startup and can trigger Kubernetes `startupProbe` or Docker healthcheck timeouts, putting the container in a restart loop. Don't rely on `@Transactional`, `@Retryable`, or `@Cacheable` inside it. And don't hide core invariant checks there if your unit tests construct the class directly with `new MyService(...)`, because `@PostConstruct` never runs outside the Spring container—put invariant checks in the constructor instead.

---

## 4. Prototype bean cleanup traps and Graceful Shutdown ordering

Destruction callbacks cause just as many production surprises as initialization callbacks, especially with prototype-scoped beans and containerized graceful shutdowns.

Start with the **prototype bean `@PreDestroy` trap**. When you request a `@Scope("prototype")` bean, Spring creates a fresh instance, injects its dependencies, and runs `@PostConstruct` just like a singleton. Once Spring hands that instance back to the caller, however, the container drops its reference. Internally, `AbstractBeanFactory.registerDisposableBeanIfNecessary()` only registers destruction adapters for singletons and scopes that track destruction callbacks (such as `request` or `session`). It skips prototype beans deliberately—if the container held references to every prototype ever created, long-running apps would leak memory immediately.

Because of that design, putting `@PreDestroy` on a prototype bean that holds a file descriptor, socket, or dedicated executor means the cleanup method will never run automatically. You need an explicit cleanup contract. The cleanest approach is to implement `AutoCloseable` and let the caller close it with `try-with-resources`. If you must trigger Spring's destruction callbacks instead, call `ConfigurableListableBeanFactory.destroyBean(bean)` explicitly or track the instances in a custom `BeanPostProcessor`.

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
        log.info("Prototype session initialized (runs as expected)");
    }

    // Warning: Spring never invokes @PreDestroy for prototype-scoped beans
    @PreDestroy
    public void ignoredPreDestroy() {
        log.warn("This method will not run when the container closes");
    }

    @Override
    public void close() {
        log.info("Caller explicitly released resources via try-with-resources");
    }
}
```

For singleton beans, the next question is **how `@PreDestroy` lines up with Spring Boot Graceful Shutdown**. When `server.shutdown=graceful` is enabled, receiving `SIGTERM` must stop new HTTP traffic and let in-flight requests finish before closing database connection pools or Redis clients. If `@PreDestroy` tore down pools while requests were still running, active requests would fail mid-flight with `Pool has been closed` errors.

Spring prevents that race by separating `Lifecycle` shutdown from singleton destruction.

```mermaid
flowchart TD
    SIG["1. Receive SIGTERM<br/>(JVM shutdown hook triggers)"] --> STOP_WEB["2. WebServerGracefulShutdownLifecycle<br/>rejects new requests and drains active ones"]
    STOP_WEB --> SMART["3. SmartLifecycle.stop()<br/>(stop listeners and schedulers)"]
    SMART --> PRE["4. Run @PreDestroy<br/>(DestructionAwareBeanPostProcessor)"]
    PRE --> DISP["5. Run DisposableBean.destroy()<br/>and @Bean(destroyMethod)"]
    DISP --> EXIT["6. Close connection pools and exit JVM"]
```

Configure graceful shutdown and the per-phase wait budget in `application.yml`:

```yaml
# src/main/resources/application.yml
server:
  shutdown: graceful

spring:
  lifecycle:
    timeout-per-shutdown-phase: 30s
```

When `SIGTERM` arrives, `AbstractApplicationContext`'s JVM shutdown hook invokes `doClose()`. `DefaultLifecycleProcessor.stopBeans()` runs first, letting `WebServerGracefulShutdownLifecycle` stop accepting new connections and wait up to `timeout-per-shutdown-phase` (30 seconds by default) for active requests to complete. Only after web draining and other `SmartLifecycle` beans stop does `DefaultSingletonBeanRegistry.destroySingletons()` execute `@PreDestroy`, `DisposableBean.destroy()`, and `@Bean(destroyMethod)`.

> In Docker or Kubernetes, writing your container `ENTRYPOINT` in shell form (`sh -c "java -jar app.jar"`) makes the shell PID 1. The shell often swallows `SIGTERM` instead of forwarding it to the JVM, so the orchestrator eventually kills the process with `SIGKILL` and **`@PreDestroy` never runs at all**. I covered PID 1 signal forwarding and `tini` setup in [Handling PID 1 and graceful shutdown in Spring Boot containers](/en/posts/docker-pid1-graceful-shutdown-tini/).
{: .prompt-warning }

Keep `@PreDestroy` work short and deterministic. If a `@PreDestroy` method throws an exception, Spring logs a warning and continues destroying the remaining beans, but if a cleanup call blocks past Kubernetes's `terminationGracePeriodSeconds`, the runtime sends `SIGKILL` anyway. Stick to flushing in-memory buffers, calling `shutdown()` plus a bounded `awaitTermination()` on custom executors, and closing local handles.

---

## 5. @Resource vs @Autowired injection strategy and trade-offs

JSR-250's `@Resource` was originally built for Jakarta EE components that look up JNDI resources by name. In Spring, `CommonAnnotationBeanPostProcessor.postProcessProperties()` intercepts `@Resource` and resolves it against the Spring `BeanFactory` when no JNDI lookup is configured.

The difference between `@Resource` and Spring's `@Autowired` (or JSR-330's `@Inject`) isn't cosmetic—their **lookup order and supported injection targets** are opposite:

- **`@Resource` (name first, then type fallback)**:
  1. If you set `name` explicitly (`@Resource(name = "smsSender")`), Spring looks up **only that bean name**. If no bean matches that name, Spring throws `NoSuchBeanDefinitionException` without falling back to type.
  2. If you omit `name`, Spring infers a bean name from the field name or setter property name (`emailSender`) and checks for a bean with that name first.
  3. Only when that inferred name doesn't exist does Spring fall back to a type-based lookup.
- **`@Autowired` (type first, then qualifiers/name)**:
  1. Spring collects all beans whose type is assignable to the injection point.
  2. If more than one candidate matches, Spring narrows them using `@Primary`, `@Priority`, `@Qualifier`, and finally parameter or field name matching.

For a deeper comparison between `@Autowired` and JSR-330 `@Inject`, see [JSR-330 Jakarta Inject vs Spring @Autowired](/en/posts/jsr-330-jakarta-inject-vs-spring-autowired/). Here is how `@Resource` compares directly against `@Autowired`.

| Dimension | `@Resource` (JSR-250) | `@Autowired` (Spring) |
| :--- | :--- | :--- |
| **Package** | `jakarta.annotation.Resource` | `org.springframework.beans.factory.annotation.Autowired` |
| **Lookup priority** | **Name first** -> type fallback (only if `name` omitted) | **Type first** -> `@Primary` / `@Qualifier` / name |
| **Allowed targets** | Field, single-arg setter (**no constructor injection**) | Constructor, field, setter, multi-arg method |
| **Processor** | `CommonAnnotationBeanPostProcessor` | `AutowiredAnnotationBeanPostProcessor` |
| **Optional injection** | Not supported (missing bean throws exception) | `required = false`, `Optional<T>`, `@Nullable` |
| **Collection/generic wiring** | Geared toward single named beans | First-class `List<T>` and `Map<String, T>` wiring |

Suppose `NotificationSender` has two implementations registered as `emailSender` and `smsSender`. You can wire them side by side to see the structural trade-off.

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

    // 1. @Resource looks up the explicit "smsSender" bean name (cannot use constructor or final)
    @Resource(name = "smsSender")
    private NotificationSender smsSender;

    // 2. Constructor injection + @Qualifier keeps the field final and easy to unit-test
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

Knowing **when not to use `@Resource`** is straightforward. Because the JSR-250 spec doesn't include `ElementType.CONSTRUCTOR` on `@Resource`, you can't use it for constructor injection. That forces mutable fields or setters, prevents `final` dependencies, delays circular-dependency detection, and makes plain unit tests (`new AlertService(...)`) awkward without reflection. Name-first wiring also breaks silently when a refactor renames a bean or field. In modern Spring and Kotlin codebases, stick to **constructor injection with `@Qualifier`** (or custom qualifier annotations) and limit `@Resource` to legacy Java EE migrations or genuine JNDI lookups.

---

## 6. Using @Priority and JSR-250 security annotations in Spring

Most teams stop at `@PostConstruct`, `@PreDestroy`, and `@Resource` when talking about JSR-250, but Jakarta Annotations defines two other annotation groups that Spring and Spring Security integrate directly: **`@Priority`** and the **JSR-250 security annotations (`@RolesAllowed`, `@PermitAll`, `@DenyAll`)**.

**`@Priority` vs Spring's `@Order`**

`jakarta.annotation.Priority` takes an `int` value where a lower number means higher priority. Spring's `AnnotationAwareOrderComparator` reads `Ordered`, `@Order`, and **`@Priority`** interchangeably when sorting `List<T>` injections, `BeanPostProcessor` chains, or servlet filters.

There is one major behavioral difference, though. When multiple beans implement the same interface and a consumer asks for a single bean (not a `List`), `@Order` does nothing to resolve the ambiguity—Spring still fails with `NoUniqueBeanDefinitionException`. **`@Priority`, on the other hand, acts as a single-candidate tie-breaker** through `DefaultListableBeanFactory.determineHighestPriorityCandidate()`.

```java
// src/main/java/com/example/priority/DiscountPolicy.java
package com.example.priority;

import jakarta.annotation.Priority;
import org.springframework.stereotype.Component;

public interface DiscountPolicy {
    int discount(int amount);
}

@Component
@Priority(1) // Lower value wins when a single DiscountPolicy bean is injected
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

`@Priority` has two constraints to watch for. First, its target is `ElementType.TYPE` (and `PARAMETER`), not `METHOD`, so you can't place it on a `@Bean` factory method. Second, `@Primary` always overrides `@Priority`, and two candidates sharing the same lowest `@Priority` number still throw `NoUniqueBeanDefinitionException`. In a Spring-only codebase, keeping `@Primary` for single-winner selection and `@Order` for list ordering makes intent clearer; reach for `@Priority` when sharing modules across Jakarta EE and Spring.

**`@RolesAllowed`, `@PermitAll`, and `@DenyAll` with Spring Security**

The `jakarta.annotation.security` package provides declarative role-based method authorization. In Spring Security 6 (Spring Boot 3), enable it by setting `jsr250Enabled = true` on `@EnableMethodSecurity`, which registers `Jsr250AuthorizationManager`.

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

    // Spring Security prepends "ROLE_" by default and checks for "ROLE_ADMIN"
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
        // Always throws AccessDeniedException
    }
}
```

By default, `Jsr250AuthorizationManager` prepends `ROLE_` to each role name in `@RolesAllowed` unless the string already starts with `ROLE_`, then checks the caller's `GrantedAuthority` collection. That makes simple role gates concise, but **don't use `@RolesAllowed` when authorization depends on runtime data**. JSR-250 security annotations only match static role strings. Whenever you need SpEL expressions—such as verifying that the caller owns the requested order (`#order.ownerId == authentication.name`) or inspecting return values with `@PostAuthorize`—use Spring Security's `@PreAuthorize` instead.

---

## 7. Production checklist and summary

JSR-250 (Jakarta Annotations) sits deeper inside Spring than a set of convenience markers. `CommonAnnotationBeanPostProcessor`, `InitDestroyAnnotationBeanPostProcessor`, `AnnotationAwareOrderComparator`, and `Jsr250AuthorizationManager` wire these standard annotations directly into bean creation, ordering, security, and shutdown. Understanding where they execute relative to AOP proxies, bean scopes, and container signals prevents silent startup and shutdown bugs.

Before shipping JSR-250 annotations to production or approving a PR, run through these five checks:

1. **Verify `jakarta.annotation.*` imports**: On Spring Boot 3+, confirm no legacy `javax.annotation.*` imports remain on the classpath or in source files so lifecycle callbacks aren't silently skipped.
2. **Keep AOP and slow I/O out of `@PostConstruct`**: Move `@Transactional`, `@Cacheable`, `@Async`, or multi-second network calls out of `@PostConstruct` into `ApplicationRunner`, `ApplicationReadyEvent`, or `TransactionTemplate`.
3. **Never rely on `@PreDestroy` for prototype beans**: Replace `@PreDestroy` on `@Scope("prototype")` beans with `AutoCloseable` (`try-with-resources`) or explicit `BeanFactory.destroyBean()` calls.
4. **Test container shutdown end to end**: Pair `server.shutdown=graceful` with an exec-form `ENTRYPOINT` (or `tini`) and verify in logs that `SIGTERM` drains HTTP traffic and actually triggers `@PreDestroy`.
5. **Apply clear boundaries for injection and security**: Default to constructor injection with `@Qualifier` over `@Resource`, and switch from `@RolesAllowed` to `@PreAuthorize` as soon as authorization needs SpEL or object-level checks.

### References

{% linkpreview "https://jakarta.ee/specifications/annotations/2.1/" %}

{% linkpreview "https://docs.spring.io/spring-framework/reference/core/beans/annotation-config/postconstruct-and-predestroy-annotations.html" %}

{% linkpreview "https://docs.spring.io/spring-framework/reference/core/beans/annotation-config/resource.html" %}

{% linkpreview "https://docs.spring.io/spring-security/reference/servlet/authorization/method-security.html" %}
