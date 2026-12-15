---
title: "Comparing JSR-330 Jakarta Inject with Spring @Autowired"
description: "Compare JSR-330 Jakarta Inject with Spring @Autowired across BeanPostProcessor internals, optional injection, scope proxies, and shared modules."
date: 2026-11-02 09:00:00 +0900
tags: [java, jsr, jakarta-ee, spring]
alt_url: /posts/jsr-330-jakarta-inject-vs-spring-autowired/
mermaid: true
---

> Spring applications usually wire dependencies with `@Autowired` or an annotation-free single constructor, while Java's standard DI specification—JSR-330 (`jakarta.inject`)—defines a container-neutral alternative. This post walks through `AutowiredAnnotationBeanPostProcessor` execution order in Spring Framework 6.x, the absence of `required=false`, scope and proxy differences, and the real trade-offs of sharing modules across Spring, Quarkus, and Micronaut.

> All examples and internal class references target `jakarta.inject:jakarta.inject-api:2.0.1` and Spring Framework 6.x (Spring Boot 3.4).
{: .prompt-info }

---

## 1. What JSR-330 standardizes and where the spec stops

JSR-330 started in 2009 under Bob Lee (creator of Google Guice) and Rod Johnson (creator of Spring Framework) as a minimal standard for dependency injection annotations in Java. After Java EE moved to the Eclipse Foundation, the specification continued as **Jakarta Dependency Injection 2.0**, shifting its package namespace from `javax.inject` to `jakarta.inject`. If you want the broader history of how JSR specs and Jakarta EE namespaces evolved, see [JCP, JSR, JEP, and the Jakarta EE standardization model](/en/posts/jcp-jsr-jep-jakarta-ee-overview/).

The most important thing to grasp about JSR-330 is how narrow its scope is by design. The specification standardizes only three declarations on a class: where to inject dependencies (`@Inject`), how to disambiguate candidates of the same type (`@Qualifier`, `@Named`), and how to mark instance lifetime (`@Scope`, `@Singleton`) or deferred lookup (`Provider<T>`). Everything else stays outside the spec. JSR-330 doesn't specify how a container discovers beans on the classpath, how it resolves circular dependencies, when it invokes lifecycle callbacks like `@PostConstruct`, or how it builds AOP proxies. Lifecycle callbacks live in a separate standard covered in [JSR-250 Jakarta Annotations and bean lifecycle callbacks](/en/posts/jsr-250-jakarta-annotations-lifecycle/).

Teams hit surprises when they treat `@Inject` as a one-to-one drop-in for `@Autowired`. Inside a single Spring Boot service, both annotations flow through the same post-processor, so the surface behavior looks almost identical. The cracks show up as soon as you move a shared module into Quarkus (CDI/ArC) or Micronaut, introduce optional dependencies, mix singleton and prototype scopes, or package beans inside an external JAR. A class that behaves as a shared singleton in Spring can silently turn into a per-injection dependent instance in CDI, and an external library JAR that Spring picks up via `@ComponentScan` can go completely unnoticed by Quarkus or Micronaut. Making a sound choice between JSR-330 and Spring's native annotations requires comparing how each container interprets bean definitions, scopes, and proxies under the hood.

```mermaid
flowchart TD
    APP["Shared domain / SDK module<br/>(@Inject, @Named, @Singleton, Provider)"] -->|"Compile-time standard API"| API["jakarta.inject-api 2.0.1<br/>(Declaration contract only)"]
    API -.->|"Runtime reflection / AOT"| SPRING["Spring Framework 6.x<br/>(AutowiredAnnotationBeanPostProcessor)"]
    API -.->|"Build-time ArC / Jandex"| QUARKUS["Quarkus (Jakarta CDI)"]
    API -.->|"Compile-time APT"| MICRONAUT["Micronaut DI"]
    API -.->|"Module bindings / codegen"| GUICE["Guice / Dagger"]
```

---

## 2. The six Jakarta Inject types and their Spring counterparts

The entire `jakarta.inject` package contains just six types: five annotations and one interface. The JAR weighs only a few kilobytes, which makes it cheap to pull into a shared domain library or internal SDK without dragging in a framework runtime.

| Type | Kind | Role in JSR-330 | Spring counterpart |
| :--- | :---: | :--- | :--- |
| `@Inject` | Annotation | Marks a constructor, method, or field as an injection point | `@Autowired` |
| `@Named` | Annotation | String-based qualifier and bean name marker | `@Qualifier("...")` / `@Component("...")` |
| `@Qualifier` | Annotation | Meta-annotation for defining type-safe custom qualifiers | `org.springframework.beans.factory.annotation.Qualifier` |
| `@Scope` | Annotation | Meta-annotation for defining custom scope annotations | `@Scope` |
| `@Singleton` | Annotation | Requests one shared instance per container/injector | Default `singleton` scope |
| `Provider<T>` | Interface | Looks up or creates an instance when `get()` is called | `ObjectProvider<T>` / `ObjectFactory<T>` |

The pairing of `@Named` and custom `@Qualifier` annotations deserves special attention. `@Named` is a built-in `@Qualifier` that takes a string value. In Spring, `ClassPathScanningCandidateComponentProvider.registerDefaultFilters()` checks whether `jakarta.inject.Named` is on the classpath and registers it as a stereotype include filter alongside `@Component`. Putting `@Named("cardPaymentGateway")` on a class registers a Spring bean with that name; putting it on a constructor parameter narrows the candidate list just like `@Qualifier("cardPaymentGateway")`.

String qualifiers come with a classic refactoring hazard: a typo won't fail compilation, and you only see `NoSuchBeanDefinitionException` at startup. When an interface has distinct implementations—such as payment gateways or notification channels—defining a dedicated meta-annotated `@Qualifier` gives you compile-time safety and clean IDE navigation.

Because `spring-boot-starter` doesn't bundle `jakarta.inject-api` by default, add the dependency explicitly in Gradle before using the annotations:

```kotlin
// build.gradle.kts
dependencies {
    implementation("org.springframework.boot:spring-boot-starter")
    // Jakarta Dependency Injection 2.0 API (required for Spring Framework 6.x)
    implementation("jakarta.inject:jakarta.inject-api:2.0.1")
}
```

The following example combines a custom `@CardPayment` qualifier, `@Named` and `@Singleton` bean declarations, and a `Provider<RequestTraceContext>` for on-demand lookup.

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
        // Resolves an instance according to the target bean's scope on each call
        RequestTraceContext trace = traceContextProvider.get();
        return "[" + trace.getTraceId() + "] " + paymentGateway.pay(amount);
    }
}
```

Notice that both `CardPaymentGateway` and `OrderService` carry `@Singleton` explicitly. Spring alone would register them as singletons from `@Named` by itself, but declaring `@Singleton` prevents scope drift if another container ever loads the same classes.

---

## 3. Inside AutowiredAnnotationBeanPostProcessor execution order

Spring doesn't spin up a separate DI engine for JSR-330. `AutowiredAnnotationBeanPostProcessor` handles both Spring and Jakarta injection annotations in a single pipeline. In its constructor, it populates an internal `autowiredAnnotationTypes` set with `Autowired.class` and `Value.class`, then calls `ClassUtils.forName("jakarta.inject.Inject", ...)` to check the classpath. If the Jakarta API is present, Spring adds `jakarta.inject.Inject` to that exact same set.

Spring Framework 6.0 removed the legacy `javax.inject.Inject` lookup when it moved to the Jakarta EE 9+ baseline. That catches teams upgrading multi-module repositories off guard: if a transitive dependency still brings in `javax.inject:javax.inject:1` and someone imports `javax.inject.Inject` by mistake, the code compiles fine, yet Spring 6.x silently ignores the annotation. Fields stay `null`, or bean instantiation fails because Spring falls back to a missing default constructor.

When `AbstractAutowireCapableBeanFactory` creates a bean, `AutowiredAnnotationBeanPostProcessor` and `DefaultListableBeanFactory` collaborate in a fixed sequence:

```mermaid
flowchart TD
    SCAN["ClassPathBeanDefinitionScanner<br/>(Detects @Component / @Named)"] --> CTOR["determineCandidateConstructors()<br/>(Selects @Autowired / @Inject ctor)"]
    CTOR --> MERGE["postProcessMergedBeanDefinition()<br/>(Caches field/method InjectionMetadata)"]
    MERGE --> PROPS["postProcessProperties()<br/>(Runs InjectionMetadata.inject())"]
    PROPS --> RESOLVE["DefaultListableBeanFactory<br/>doResolveDependency()"]
    RESOLVE --> QUAL["QualifierAnnotationAutowireCandidateResolver<br/>(Matches @Qualifier / @Named / @Primary)"]
```

Walking through each step clarifies where `@Inject` and `@Autowired` behave identically and where they diverge:

1. **Component scanning and bean naming**: `ClassPathScanningCandidateComponentProvider` registers classes annotated with `@Component` or `@Named` as bean definitions. `AnnotationBeanNameGenerator` reads the `value` attribute of `@Named("customName")` when present and falls back to the decapitalized simple class name otherwise.
2. **Constructor selection (`determineCandidateConstructors`)**: Right before instantiation, `AutowiredAnnotationBeanPostProcessor` inspects every constructor on the bean class. It looks for constructors marked with any annotation in `autowiredAnnotationTypes`, and if a class has only one constructor with no annotations, Spring 4.3+ treats it as an implicit injection target. If two or more constructors carry `@Inject`, Spring cannot choose between them and fails immediately with `BeanCreationException`.
3. **Metadata collection and caching (`postProcessMergedBeanDefinition`)**: After instantiation, the post-processor walks the class hierarchy via reflection, collects all `@Autowired`, `@Value`, and `@Inject` fields and methods into an `InjectionMetadata` object, and stores it in `injectionMetadataCache`. During this scan, `determineRequiredStatus()` reads the `required` flag from `@Autowired`. Because `@Inject` has no `required` attribute, Spring always records `required = true` at the annotation level.
4. **Property injection and wrapper resolution (`postProcessProperties` → `doResolveDependency`)**: For each injection element, `DefaultListableBeanFactory.doResolveDependency()` inspects the target `DependencyDescriptor`. If the target type is `Optional<T>`, Spring delegates to `createOptionalDependency()`. If it's `ObjectFactory<T>`, `ObjectProvider<T>`, or `jakarta.inject.Provider<T>`, Spring injects a lightweight lazy wrapper (an internal `Jsr330Provider` for Jakarta `Provider<T>`) instead of resolving the target bean eagerly.
5. **Candidate filtering and tie-breaking**: When multiple beans match the requested type, `QualifierAnnotationAutowireCandidateResolver` evaluates both Spring's `@Qualifier` and Jakarta's `@Qualifier` (including `@Named`). If multiple candidates still remain, Spring checks `@Primary`, then `jakarta.annotation.Priority`, and finally falls back to matching the parameter or field name against candidate bean names.

At runtime, there is zero performance gap between `@Inject` and `@Autowired` inside Spring. Every practical difference comes from the metadata each annotation can express and the Spring-specific helper types available alongside it.

---

## 4. Missing required=false and Provider vs ObjectProvider

The first friction point developers run into when switching from `@Autowired` to `@Inject` is expressing optional dependencies and safely querying lazy or multi-candidate beans. Here is how the two APIs line up side by side:

| Dimension | Spring `@Autowired` | JSR-330 `@Inject` |
| :--- | :--- | :--- |
| **Package** | `org.springframework.beans.factory.annotation` | `jakarta.inject` |
| **Extra dependency** | None (built into Spring Core) | Requires `jakarta.inject:jakarta.inject-api` |
| **Optional injection** | `@Autowired(required = false)`, `Optional<T>`, `@Nullable` | No `required` attribute (`Optional<T>` or `@Nullable`) |
| **Single-constructor omission** | Optional in Spring 4.3+ | Optional in Spring; usually required in other containers |
| **Lazy / multi lookup** | `ObjectProvider<T>` (`getIfAvailable`, `orderedStream`, etc.) | `Provider<T>` (single `get()` method) |
| **Property / SpEL injection** | Paired with `@Value("${...}")` in the same processor | No standard equivalent (depends on container config API) |
| **Candidate priority** | `@Primary`, `@Order` built in | Not in JSR-330 (`@Priority` is in Jakarta Annotations) |

Even though `@Inject` lacks `required = false`, Spring doesn't look solely at the annotation attribute when deciding whether a dependency is mandatory. `DependencyDescriptor.isRequired()` also checks whether the parameter or field is wrapped in `java.util.Optional<T>`, annotated with `@Nullable` (Spring's `@Nullable`, JSpecify `@Nullable`, or JSR-305 `@Nullable`), or declared as a Kotlin nullable type (`AuditLogger?`). That means you can still express per-parameter optionality cleanly on an `@Inject` constructor.

Where the gap gets much wider is deferred lookup. `jakarta.inject.Provider<T>` exposes a single method: `T get()`. Injecting `Provider<T>` succeeds even when no matching bean exists, because Spring only injects the wrapper. The failure happens later at runtime: calling `get()` throws `NoSuchBeanDefinitionException` when the bean is absent and `NoUniqueBeanDefinitionException` when multiple unqualified beans exist. You can't express "use the bean if present, otherwise skip" with `Provider<T>` unless you catch Spring exceptions—which defeats portability anyway.

Spring's `ObjectProvider<T>` extends both `ObjectFactory<T>` and `Iterable<T>` to cover those everyday cases cleanly. `getIfAvailable()` returns `null` when absent instead of throwing, `ifAvailable(Consumer<T>)` runs a callback only if the bean exists, `getIfUnique()` returns `null` on ambiguity, and `orderedStream()` streams all matching beans sorted by `@Order` or `Ordered`.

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

        // ObjectProvider handles an absent bean without throwing
        metricsObjectProvider.ifAvailable(client -> client.increment("notify.count"));

        // Jakarta Provider.get() throws NoSuchBeanDefinitionException if the bean is missing
        RequestTraceContext trace = traceProvider.get();
        if (fallbackMetrics != null) {
            fallbackMetrics.tag("traceId", trace.getTraceId());
        }
    }
}
```

Method injection hides one more subtle behavioral difference. When `@Autowired(required = false)` sits on a setter method and the parameter bean is missing, Spring skips invoking the setter altogether. With `@Inject` plus a `@Nullable` parameter, Spring still **calls** the setter and passes `null`. If the setter body runs `Objects.requireNonNull(...)` or dereferences the argument without a guard, it will throw a `NullPointerException` during startup.

---

## 5. Default scopes, prototypes, and proxy behavior differences

The nastiest production bugs around JSR-330 rarely come from `@Inject` itself. They come from **default scope mismatches** across containers and from how each container handles **scope boundaries** between singletons and shorter-lived beans.

Start with the default scope. Spring's default `AnnotationScopeMetadataResolver` registers every scanned `@Component` and `@Named` bean as a **`singleton`**. JSR-330, Google Guice, and Jakarta CDI take the opposite stance. In Guice, a class without `@Singleton` is unscoped, so the injector creates a fresh instance for every injection point. In Jakarta CDI (including Quarkus ArC), a bean with no explicit scope defaults to `@Dependent`, meaning each injection point receives its own dependent instance tied to the owner's lifecycle.

If you want Spring's component scanner to follow JSR-330's default-prototype rule, you can swap in `Jsr330ScopeMetadataResolver` on `@ComponentScan`. With that resolver active, `@Named` beans default to `prototype`, and only beans annotated with `@jakarta.inject.Singleton` become singletons (custom `@Scope` annotations can also be mapped via `registerScope()`).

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

Without explicit `@Singleton` annotations, moving code in either direction breaks silently. Take a stateful `@Named` service that works in Spring as a shared cache and drop it into Quarkus, and every caller suddenly gets its own isolated instance. Move a stateful `@Dependent` helper from CDI into Spring, and Spring promotes it to a singleton—corrupting state across concurrent requests.

The second area where containers diverge is **scope mismatch**: a singleton bean depending on a prototype or request-scoped bean. Injecting a prototype directly into a singleton constructor traps a single prototype instance inside the singleton for the entire lifetime of the process. You have three standard ways to avoid that trap:

1. **`Provider<T>` (portable JSR-330 lookup)**: Calling `traceProvider.get()` delegates to the container on each invocation and returns a fresh prototype instance. Because there is no proxy object, you avoid CGLIB bytecode generation, `final` class/method restrictions, and proxy identity surprises.
2. **`ObjectProvider<T>` (Spring-specific lookup)**: Gives you the same proxy-free lookup plus `getObject(Object... args)` for runtime constructor arguments and `getIfAvailable()` for optional beans.
3. **Scoped proxies**: In Spring, injecting a shorter-lived bean directly requires opting into a proxy via `@Scope(value = ConfigurableBeanFactory.SCOPE_PROTOTYPE, proxyMode = ScopedProxyMode.TARGET_CLASS)`. In Jakarta CDI and Quarkus, **Normal Scopes** such as `@RequestScoped` and `@ApplicationScoped` automatically generate client proxies without any extra `proxyMode` flag. Be careful with Spring's `proxyMode = TARGET_CLASS` on a prototype bean, though: every method call on the proxy triggers a brand-new prototype instantiation, so two calls inside the same method hit two different objects.

```java
// Scoped proxy vs Provider<T> for a prototype bean in Spring:
// 1) Direct injection with proxyMode = TARGET_CLASS:
//    traceContext.start(); traceContext.getTraceId(); -> creates two different instances!
// 2) Provider<RequestTraceContext> lookup:
RequestTraceContext trace = traceProvider.get(); // one fresh instance per operation
trace.start();
String id = trace.getTraceId();
```

For request-scoped state (`@RequestScoped` / `@RequestScope`), a client proxy is convenient because every call within the same HTTP request resolves to the same backing instance. For a true prototype bean where you need one consistent instance across several method calls in a single workflow, pulling it once into a local variable via `Provider<T>` or `ObjectProvider<T>` is much clearer and less error-prone.

---

## 6. Selection criteria and pitfalls in multi-framework shared modules

Choosing between `@Inject` and `@Autowired` isn't a style preference. It's a module-boundary decision driven by where the code runs. Use the matrix below as a baseline:

| Module / application type | Recommended DI approach | Rationale |
| :--- | :--- | :--- |
| **Standalone Spring Boot service** | Spring native (annotation-free single constructor + `ObjectProvider<T>`) | Zero extra dependencies; full access to `@Primary`, `@Conditional`, and `ObjectProvider` |
| **Shared SDK / module for Spring + Quarkus + Micronaut** | `jakarta.inject-api` (`@Inject`, `@Singleton`, `@Qualifier`, `Provider<T>`) | Removes `org.springframework.*` compile dependency while keeping standard wiring contracts |
| **Pure domain core (Hexagonal / Clean Architecture)** | **No DI annotations at all** (plain constructors wired in framework adapters) | Keeps domain logic free of every DI spec and makes unit tests trivial |
| **Guice batch jobs / Dagger modules** | `jakarta.inject-api` (check `javax.inject` on legacy Dagger setups) | Lightweight and compile-time containers consume JSR-330 annotations directly |

It's just as important to be clear about **when not to use JSR-330**. Adopting `@Inject` in a pure Spring Boot service "just in case we migrate off Spring later" rarely pays off. Real services are already coupled to `@Transactional`, Spring Data repositories, Spring MVC/WebFlux, `ApplicationEventPublisher`, and `@ConfigurationProperties`. Swapping `@Autowired` for `@Inject` won't make that service portable; it only strips away `ObjectProvider<T>` and `@Autowired(required = false)` while inviting inconsistent conventions where half the codebase uses `@Inject` and the other half uses `@Autowired`. If your domain core genuinely needs framework independence, skip `jakarta.inject` too—keep the domain classes as plain Java or Kotlin objects and wire them explicitly in each runtime's adapter layer (`@Bean`, Quarkus `@Produces`, or Micronaut `@Factory`).

When you do ship an internal SDK or shared module with `jakarta.inject-api` across Spring, Quarkus, and Micronaut, watch out for three real-world pitfalls:

1. **External JAR bean discovery works differently in every runtime**: Dropping a shared JAR onto the classpath doesn't automatically register its `@Named` or `@Singleton` classes. Spring Boot only scans under the main application package unless you add `@ComponentScan(basePackages = ...)` or register an `AutoConfiguration.imports` entry. Quarkus ArC skips external JARs entirely unless the JAR ships a `META-INF/beans.xml` or a Jandex index (`META-INF/jandex.idx`), or the consumer adds `quarkus.index-dependency.*` configuration. Micronaut generates bean metadata at compile time via annotation processing (APT), so a shared JAR compiled without Micronaut's `micronaut-inject-java` processor won't register its `@Singleton` classes in a Micronaut app unless you wrap them in a `@Factory`.
2. **Constructor annotation and proxy rules aren't uniform**: Spring 4.3+ injects a single constructor without any annotation. Guice and standard CDI require `@Inject` on non-default constructors. Standard CDI normal-scoped beans also historically required a no-arg constructor for client proxy subclassing (Quarkus ArC works around this at build time, while other CDI runtimes still enforce it), so always annotate constructors explicitly with `@Inject` in shared modules and verify scopes on each target container.
3. **No standard `@Primary`, `@Conditional`, or `@Value`**: JSR-330 has no portable equivalent for Spring's `@Primary`, `@ConditionalOnProperty`, `@Profile`, or `@Value`. If a shared module needs swappable default implementations or property-driven wiring, don't rely on classpath scanning of `@Named` classes. Separate the core interfaces from thin framework starter modules (`spring-boot-starter`, `quarkus-extension`, `micronaut-module`) that handle conditional registration natively.

> Warning: Annotating classes with `@Named` and `@Singleton` inside a shared JAR doesn't guarantee bean registration across containers. Spring needs `@ComponentScan` or Auto-Configuration, Quarkus needs `META-INF/beans.xml` or a Jandex index, and Micronaut needs compile-time APT metadata or a `@Factory`. Always back a multi-framework shared module with a minimal integration test per target runtime.
{: .prompt-warning }

---

## 7. Pre-adoption checklist and summary

Before introducing `jakarta.inject` into a repository—or auditing an existing codebase after a Spring Framework 6.x upgrade—run through these five checks:

- **Verify namespace consistency**: Search the codebase for leftover `javax.inject.*` imports. Spring Framework 6.x and Spring Boot 3.x ignore `javax.inject` completely, so standardize on `jakarta.inject:jakarta.inject-api:2.0.1` or newer.
- **Declare `@Singleton` explicitly in shared modules**: Never rely on `@Named` alone when a bean is meant to be shared. Explicit `@Singleton` prevents a Spring singleton from turning into a CDI `@Dependent` or Guice unscoped instance elsewhere.
- **Separate optionality from lazy lookup**: On `@Inject` constructors, use `Optional<T>` or `@Nullable` for optional dependencies instead of expecting `Provider<T>.get()` to return `null`. In Spring-only codebases, prefer `ObjectProvider<T>.ifAvailable()`.
- **Audit prototype injection sites**: Check that singleton beans don't capture a prototype directly in a field, and avoid `ScopedProxyMode.TARGET_CLASS` on prototype beans when a single method calls the bean multiple times expecting the same instance.
- **Keep one convention per module**: In standalone Spring Boot services, stick to annotation-free single constructors and `ObjectProvider<T>` rather than mixing `@Inject` and `@Autowired` across sibling classes.

JSR-330 (`jakarta.inject`) stays intentionally small—six types that define a portable contract for declaring injection points, qualifiers, scopes, and deferred lookup—and Spring supports it natively inside `AutowiredAnnotationBeanPostProcessor` and `DefaultListableBeanFactory`. The real engineering decisions sit in the gaps around that contract: missing `required=false`, the feature gap between `Provider<T>` and `ObjectProvider<T>`, default scope inversions, and container-specific JAR discovery rules. Use Spring's native DI ergonomics for Spring-only applications, and reserve `jakarta.inject`—or annotation-free plain constructors—for modules that genuinely cross framework boundaries.

### References

{% linkpreview "https://jakarta.ee/specifications/dependency-injection/2.0/" %}

{% linkpreview "https://docs.spring.io/spring-framework/reference/core/beans/standard-annotations.html" %}

{% linkpreview "https://quarkus.io/guides/cdi-reference" %}
