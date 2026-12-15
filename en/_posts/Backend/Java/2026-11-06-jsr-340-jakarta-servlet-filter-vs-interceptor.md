---
title: "Jakarta Servlet filters vs Spring MVC interceptor boundaries"
description: "Trace requests across Jakarta Servlet 6.x FilterChain, DispatcherType, DelegatingFilterProxy, HandlerInterceptor, and ControllerAdvice boundaries."
date: 2026-11-06 09:00:00 +0900
tags: [java, jsr, jakarta-ee, spring-mvc]
alt_url: /posts/jsr-340-jakarta-servlet-filter-vs-interceptor/
mermaid: true
---

> Request trace IDs and HTTP body wrappers belong at the edge of the servlet filter chain, while controller annotation checks and unified JSON error mapping belong inside Spring MVC. This guide traces an HTTP request through Jakarta Servlet 6.0/6.1 (`FilterChain`, `DispatcherType`, `AsyncContext`), Spring's `DelegatingFilterProxy`, `DispatcherServlet`, `HandlerInterceptor`, and `@RestControllerAdvice`, then lays out clear criteria for choosing between a filter, an interceptor, and Spring AOP.

> All examples and API references target **Spring Boot 3.x (Spring Framework 6.x, Jakarta Servlet 6.0/6.1, Java 21)**.
{: .prompt-info }

## 1. Jakarta Servlet contract and the container boundary

When you run a Spring Boot web service, you can swap the embedded server from Tomcat to Jetty or Undertow without changing a single controller or service class. That portability exists because the Java ecosystem pins the boundary between the HTTP server and application code to the **Servlet specification**. The **servlet container** owns low-level transport work: accepting TCP sockets, parsing HTTP headers, managing keep-alive connections and worker thread pools, tracking sessions, and instantiating request and response objects. Application code talks only to standard contracts such as `jakarta.servlet.Servlet`, `HttpServletRequest`, `HttpServletResponse`, and `ServletContext`.

The Servlet specification has tracked web protocol changes from JSRs under the JCP to Jakarta EE:

- **JSR-340 (Servlet 3.1)**: Added non-blocking I/O through `ReadListener` and `WriteListener`, along with HTTP protocol upgrades (`HttpUpgradeHandler`) that power WebSocket handshakes and streaming workloads.
- **JSR-369 (Servlet 4.0)**: Introduced HTTP/2 multiplexing, stream prioritization, `PushBuilder` server push, and `HttpServletMapping` so applications can inspect how a request matched a servlet.
- **Jakarta Servlet 6.0 / 6.1**: Completed the namespace move from `javax.servlet` to `jakarta.servlet`, tightened URI normalization and cookie attribute handling (`Cookie.setAttribute`) to align with RFC 9110 and RFC 9112, and removed long-deprecated APIs. Spring Boot 3.x targets Jakarta Servlet 6.0 and newer by default.

Spring MVC does not bypass this contract. Its entry point, `DispatcherServlet`, extends `jakarta.servlet.http.HttpServlet` like any other standard servlet. At startup, the container reads `ServletContainerInitializer` and `ServletContext` registrations to wire `DispatcherServlet` and every registered `Filter`. At runtime, the container invokes `service(HttpServletRequest, HttpServletResponse)` on the matched servlet. Because Spring Boot auto-configures the container behind that interface, switching from Tomcat to Jetty in Gradle only requires excluding the Tomcat starter and adding the Jetty starter:

```groovy
// build.gradle - Swap embedded Tomcat for Jetty
dependencies {
    implementation('org.springframework.boot:spring-boot-starter-web') {
        exclude group: 'org.springframework.boot', module: 'spring-boot-starter-tomcat'
    }
    implementation 'org.springframework.boot:spring-boot-starter-jetty'
}
```

Shared Java interfaces do not make container behavior identical in production. Thread-pool and queue properties live under different namespaces (`server.tomcat.threads.max` vs `server.jetty.threads.max`), and containers differ on strictness for unencoded characters in query strings or default HTTP/2 tuning. After swapping starters, inspect the resolved runtime classpath to confirm only one embedded server starter is present and that its version implements Jakarta Servlet 6.0 or higher.

## 2. FilterChain, DispatcherType, and AsyncContext execution

Before a request reaches `DispatcherServlet`, the container routes it through a **`FilterChain`**. Every `jakarta.servlet.Filter` implements `doFilter(ServletRequest, ServletResponse, FilterChain)` as a nested call stack rather than a flat event listener. Calling `chain.doFilter(request, response)` hands control to the next filter, and finally to the target servlet's `service()` method. Once the servlet returns, execution unwinds back up the stack so each filter can run post-processing logic after `chain.doFilter()`.

That call-stack model gives filters two capabilities that later MVC layers cannot replicate. First, a filter can short-circuit a request—for example, rejecting an invalid token or blocked IP—by writing directly to `HttpServletResponse` and returning without calling `chain.doFilter()`. Second, a filter can wrap the incoming `HttpServletRequest` or `HttpServletResponse` in an `HttpServletRequestWrapper` or `HttpServletResponseWrapper`, passing the replacement object to every downstream filter and to `DispatcherServlet`.

One detail that trips up production services is **`DispatcherType`**. A single client HTTP request can trigger multiple internal container dispatches before a response goes back over the socket. Jakarta Servlet defines five dispatch types:

| `DispatcherType` | Trigger | Default filter mapping | Common Spring Boot scenario |
| :--- | :--- | :--- | :--- |
| `REQUEST` | Initial client HTTP request | Included by default | Standard REST API calls, static asset requests |
| `FORWARD` | Internal delegation via `RequestDispatcher.forward()` | Opt-in | Server-side view forwarding, internal route rewrites |
| `INCLUDE` | Embedded fragment via `RequestDispatcher.include()` | Opt-in | Server-side template fragment composition |
| `ERROR` | Container error dispatch after an unhandled failure | Opt-in | Spring Boot `/error` handling (`BasicErrorController`) |
| `ASYNC` | Re-entry triggered by `AsyncContext.dispatch()` | Opt-in | Completing `DeferredResult`, `Callable`, or `SseEmitter` |

`ERROR` and `ASYNC` dispatches cause most filter surprises. When an uncaught exception escapes a filter or controller into Tomcat, the container marks the response as HTTP 500 and initiates a second dispatch to `/error` with `DispatcherType.ERROR`. If a filter registers for `ERROR` dispatches without guarding against re-execution, that filter runs twice for one client request.

The **`AsyncContext`** model works on the same container dispatch mechanism. Under classic blocking servlets, one container worker thread stays tied to a request until the response finishes. If an endpoint waits two seconds on an upstream API, Tomcat's default 200 worker threads saturate quickly under concurrency. With Servlet 3.1+ async support, code calls `request.startAsync()` to obtain an `AsyncContext`, hands off the slow I/O to a separate executor, and immediately returns the container worker thread to the pool.

When the background task finishes and calls `asyncContext.dispatch()`, the container borrows a fresh worker thread from the pool and re-enters the filter chain and `DispatcherServlet` under **`DispatcherType.ASYNC`** to write the final response. Spring MVC's `Callable<T>`, `DeferredResult<T>`, `ResponseBodyEmitter`, and `SseEmitter` all rely on `AsyncContext` under the hood. Because the `ASYNC` dispatch typically runs on a different worker thread from the initial `REQUEST` dispatch, any `ThreadLocal` state populated only on the first thread—such as SLF4J MDC or a custom tenant holder—will be missing unless you propagate it explicitly.

## 3. Request flow from DelegatingFilterProxy to HandlerInterceptor

The servlet container and the Spring `ApplicationContext` have separate lifecycles. A plain `jakarta.servlet.Filter` registered directly in the container cannot automatically use Spring dependency injection, profiles, or security beans. Spring bridges the two containers with **`DelegatingFilterProxy`**.

`DelegatingFilterProxy` implements `jakarta.servlet.Filter` for the servlet container, but holds no business logic of its own. On each request, it looks up a named bean in the `WebApplicationContext` and delegates `doFilter()` to it. Spring Security uses this exact bridge: it registers a **`FilterChainProxy`** bean named `springSecurityFilterChain`, and `DelegatingFilterProxy` forwards container traffic into it. `FilterChainProxy` then matches the request against configured `SecurityFilterChain` instances to run authentication, authorization, CSRF, and session filters in a controlled order. For a deeper look at splitting stateless JWT and session rules across chains, see [configuring multiple Spring Security filter chains](/en/posts/spring-security-multi-filter-chain-jwt-session/).

Only after a request clears every servlet filter and security filter does it enter `DispatcherServlet`. The vertical flow below marks the boundary between the servlet container and Spring MVC:

```mermaid
flowchart TD
    Client["Client<br/>(HTTP request)"] --> Proxy["DelegatingFilterProxy<br/>/ FilterChainProxy"]
    Proxy -->|"chain.doFilter()"| DS["DispatcherServlet<br/>(Spring MVC)"]
    DS -->|"preHandle()"| Inter["HandlerInterceptor<br/>(Handler mapped)"]
    Inter -->|"Invoke adapter"| Ctrl["Controller<br/>(@RestController)"]
    Ctrl -->|"On exception"| Advice["ControllerAdvice<br/>(HandlerExceptionResolver)"]
```

Inside `DispatcherServlet.doDispatch()`, Spring executes five distinct stages:

1. **Resolve `HandlerMapping`**: Spring matches the URL, HTTP method, and headers to build a `HandlerExecutionChain` containing the target handler and its matching interceptors. For annotated controllers, the handler is a `HandlerMethod`.
2. **Run `HandlerInterceptor.preHandle()`**: Interceptors execute in registration order. If any interceptor returns `false`, Spring skips the controller and calls `afterCompletion()` in reverse order only for the interceptors whose `preHandle()` returned `true`.
3. **Invoke `HandlerAdapter` and the controller**: `RequestMappingHandlerAdapter` resolves method arguments via `HandlerMethodArgumentResolver` (including JSON deserialization for `@RequestBody`), calls the controller method, and serializes the return value through `HttpMessageConverter`.
4. **Run `HandlerInterceptor.postHandle()`**: Runs in reverse order only if the controller returns without throwing. For `@RestController` endpoints, `HttpMessageConverter` often writes and commits the response stream before `postHandle()` runs, so mutating response headers or body there can silently do nothing.
5. **Render and run `afterCompletion()`**: After view rendering or exception resolution completes, Spring calls `afterCompletion(request, response, handler, ex)` in reverse order for every interceptor that passed `preHandle()`.

If a controller returns an async type like `DeferredResult` or `SseEmitter`, the container thread exits early without invoking `postHandle()` or `afterCompletion()`. Implement `AsyncHandlerInterceptor` instead if you need a hook when concurrent handling begins: Spring calls **`afterConcurrentHandlingStarted()`** as the initial thread unwinds, then calls `postHandle()` and `afterCompletion()` when the `ASYNC` dispatch finishes.

## 4. Exception propagation across filters and ControllerAdvice

A frequent production bug occurs when a service defines a global `@RestControllerAdvice` for consistent JSON error payloads, yet certain failures still return Tomcat's default HTML error page or Spring Boot's generic `/error` JSON. The root cause is the exception boundary around `DispatcherServlet`.

`DispatcherServlet.doDispatch()` wraps `preHandle()`, controller invocation, and `postHandle()` in a single `try-catch` block. When an exception escapes any of those steps, `processDispatchResult()` passes it to the configured **`HandlerExceptionResolver`** chain. By default, `ExceptionHandlerExceptionResolver` locates matching `@ExceptionHandler` methods in `@RestControllerAdvice` classes, followed by `ResponseStatusExceptionResolver` and `DefaultHandlerExceptionResolver` for standard HTTP status mapping.

Servlet filters sit completely outside that `try-catch` block. An exception thrown inside `Filter.doFilter()` never reaches `DispatcherServlet`; it bubbles straight back to the servlet container. The container logs an unhandled failure, sets status 500, and triggers an internal `DispatcherType.ERROR` dispatch to `/error`. That is why throwing a custom `InvalidTokenException` from a servlet filter never invokes your `@RestControllerAdvice` 401 handler.

Inside `HandlerInterceptor`, exception behavior also varies by callback method:

- **Exception in `preHandle()`**: Caught by `DispatcherServlet` and routed through `@RestControllerAdvice`. Earlier interceptors that already returned `true` still run `afterCompletion()` in reverse order.
- **Exception in the controller**: **`postHandle()` is skipped completely.** If `@RestControllerAdvice` resolves the exception into a response, `afterCompletion()` receives `ex == null`. It only receives the raw exception when no resolver handles it.
- **Exception in `afterCompletion()`**: Happens after exception resolution and rendering are already done, so it bypasses `@RestControllerAdvice` and propagates to the servlet container. Keep `afterCompletion()` strictly to cleanup and defensive logging.

> Exceptions thrown in a servlet filter do not enter `@RestControllerAdvice` automatically. To return the same JSON error format from a filter, inject Spring's `HandlerExceptionResolver` bean and delegate explicitly.
{: .prompt-warning }

Spring Boot registers a composite resolver under the bean name `handlerExceptionResolver`. Injecting it with `@Qualifier("handlerExceptionResolver")` lets a filter forward exceptions into your existing `@RestControllerAdvice` handlers:

```java
// src/main/java/com/example/web/filter/FilterExceptionBridgeFilter.java
package com.example.web.filter;

import jakarta.servlet.FilterChain;
import jakarta.servlet.ServletException;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import java.io.IOException;
import org.springframework.beans.factory.annotation.Qualifier;
import org.springframework.core.Ordered;
import org.springframework.core.annotation.Order;
import org.springframework.stereotype.Component;
import org.springframework.web.filter.OncePerRequestFilter;
import org.springframework.web.servlet.HandlerExceptionResolver;

@Component
@Order(Ordered.HIGHEST_PRECEDENCE + 1)
public class FilterExceptionBridgeFilter extends OncePerRequestFilter {

    private final HandlerExceptionResolver resolver;

    public FilterExceptionBridgeFilter(
        @Qualifier("handlerExceptionResolver") HandlerExceptionResolver resolver
    ) {
        this.resolver = resolver;
    }

    @Override
    protected void doFilterInternal(
        HttpServletRequest request,
        HttpServletResponse response,
        FilterChain filterChain
    ) throws ServletException, IOException {
        try {
            filterChain.doFilter(request, response);
        } catch (Exception ex) {
            // Delegate filter-layer exceptions to @RestControllerAdvice
            resolver.resolveException(request, response, null, ex);
        }
    }
}
```

Watch the ordering relative to Spring Security. `FilterChainProxy` runs near order `-100` (`SecurityProperties.DEFAULT_FILTER_ORDER`), and its internal `ExceptionTranslationFilter` already delegates authentication and authorization failures to `AuthenticationEntryPoint` and `AccessDeniedHandler`. Placing a catch-all bridge filter ahead of Spring Security can accidentally swallow security exceptions if they escape before translation. Delegate security failures inside `AuthenticationEntryPoint` and `AccessDeniedHandler`, and scope a bridge filter only to your own custom filters.

## 5. OncePerRequestFilter, body caching, and MDC cleanup pitfalls

In Spring applications, extend **`OncePerRequestFilter`** instead of implementing `jakarta.servlet.Filter` directly. On entry, `OncePerRequestFilter` checks for a request attribute named `<filterName>.FILTERED` so internal `FORWARD` or `INCLUDE` dispatches do not run `doFilterInternal()` more than once for the same request.

Two default overrides in `OncePerRequestFilter` often catch teams off guard:

- **`shouldNotFilterAsyncDispatch()` returns `true`**: Skips the filter on `DispatcherType.ASYNC` re-entry.
- **`shouldNotFilterErrorDispatch()` returns `true`**: Skips the filter on `DispatcherType.ERROR` dispatches to `/error`.

Because `shouldNotFilterErrorDispatch()` defaults to `true`, a trace filter that puts `requestId` into SLF4J `MDC` and clears it in `finally` will leave `requestId` blank in logs emitted during `/error` rendering. If you want error responses to carry the same trace ID, override `shouldNotFilterErrorDispatch()` to return `false` and reuse the ID saved in a request attribute. For structured JSON logging and distributed trace correlation, see [structured logging and trace ID propagation in Spring Boot](/en/posts/spring-boot-structured-logging-trace-id/).

```java
// src/main/java/com/example/web/filter/RequestTraceFilter.java
package com.example.web.filter;

import jakarta.servlet.FilterChain;
import jakarta.servlet.ServletException;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import java.io.IOException;
import java.util.UUID;
import org.slf4j.MDC;
import org.springframework.core.Ordered;
import org.springframework.core.annotation.Order;
import org.springframework.stereotype.Component;
import org.springframework.web.filter.OncePerRequestFilter;

@Component
@Order(Ordered.HIGHEST_PRECEDENCE)
public class RequestTraceFilter extends OncePerRequestFilter {

    private static final String TRACE_HEADER = "X-Request-Id";
    private static final String MDC_KEY = "requestId";
    private static final String ATTR_KEY = RequestTraceFilter.class.getName() + ".TRACE_ID";

    @Override
    protected boolean shouldNotFilterErrorDispatch() {
        // Keep the same requestId in /error dispatch logs
        return false;
    }

    @Override
    protected void doFilterInternal(
        HttpServletRequest request,
        HttpServletResponse response,
        FilterChain filterChain
    ) throws ServletException, IOException {
        String requestId = resolveRequestId(request);
        request.setAttribute(ATTR_KEY, requestId);

        MDC.put(MDC_KEY, requestId);
        response.setHeader(TRACE_HEADER, requestId);
        try {
            filterChain.doFilter(request, response);
        } finally {
            // Clear MDC before the pooled servlet thread serves another request
            MDC.remove(MDC_KEY);
        }
    }

    private String resolveRequestId(HttpServletRequest request) {
        Object existing = request.getAttribute(ATTR_KEY);
        if (existing instanceof String id && !id.isBlank()) {
            return id;
        }
        String header = request.getHeader(TRACE_HEADER);
        return (header == null || header.isBlank()) ? UUID.randomUUID().toString() : header;
    }
}
```

Logging HTTP request and response bodies in a filter creates an equally common set of failures. `HttpServletRequest.getInputStream()` is a single-pass stream backed by the socket. Reading it directly inside a filter drains the stream, causing Jackson inside `DispatcherServlet` to fail with `HttpMessageNotReadableException: Required request body is missing`.

Spring provides `ContentCachingRequestWrapper` and `ContentCachingResponseWrapper` to cache payloads, but three traps break services that adopt them casually:

1. **Empty byte array before `chain.doFilter()`**: `ContentCachingRequestWrapper` does not pre-read the stream on construction. It only copies bytes into its buffer as downstream code (such as `@RequestBody`) reads `getInputStream()` or `getReader()`. Calling `getContentAsByteArray()` before `chain.doFilter()` always returns `byte[0]`. Read the cached payload after `chain.doFilter()`, and note that requests rejected before reaching the controller will still have an empty cache.
2. **Zero-byte responses when `copyBodyToResponse()` is omitted**: `ContentCachingResponseWrapper` buffers everything the controller writes in memory instead of flushing it to the client. If you forget `wrappedRes.copyBodyToResponse()` in `finally`, clients get `200 OK` with an empty 0-byte body.
3. **Heap spikes and broken streaming**: Wrapping multipart file uploads (`multipart/form-data`) or Server-Sent Events (`text/event-stream`) either blows up heap memory or blocks streaming responses in the buffer. Always pass a byte cap to `ContentCachingRequestWrapper(request, MAX_CACHE_BYTES)` and skip multipart and SSE traffic in `shouldNotFilter()`.

```java
// src/main/java/com/example/web/filter/HttpBodyLoggingFilter.java
package com.example.web.filter;

import jakarta.servlet.FilterChain;
import jakarta.servlet.ServletException;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.http.MediaType;
import org.springframework.web.filter.OncePerRequestFilter;
import org.springframework.web.util.ContentCachingRequestWrapper;
import org.springframework.web.util.ContentCachingResponseWrapper;

public class HttpBodyLoggingFilter extends OncePerRequestFilter {

    private static final Logger log = LoggerFactory.getLogger(HttpBodyLoggingFilter.class);
    private static final int MAX_CACHE_BYTES = 64 * 1024;

    @Override
    protected boolean shouldNotFilter(HttpServletRequest request) {
        String contentType = request.getContentType();
        String accept = request.getHeader("Accept");
        // Exclude multipart uploads and SSE streams from body buffering
        return (contentType != null && contentType.startsWith(MediaType.MULTIPART_VALUE))
            || (accept != null && accept.contains(MediaType.TEXT_EVENT_STREAM_VALUE));
    }

    @Override
    protected void doFilterInternal(
        HttpServletRequest request,
        HttpServletResponse response,
        FilterChain filterChain
    ) throws ServletException, IOException {
        ContentCachingRequestWrapper wrappedReq =
            new ContentCachingRequestWrapper(request, MAX_CACHE_BYTES);
        ContentCachingResponseWrapper wrappedRes =
            new ContentCachingResponseWrapper(response);

        try {
            filterChain.doFilter(wrappedReq, wrappedRes);
        } finally {
            String reqBody = new String(wrappedReq.getContentAsByteArray(), StandardCharsets.UTF_8);
            String resBody = new String(wrappedRes.getContentAsByteArray(), StandardCharsets.UTF_8);
            log.debug("HTTP {} {} -> status={}, reqBody={}, resBody={}",
                request.getMethod(), request.getRequestURI(), wrappedRes.getStatus(), reqBody, resBody);

            // Omitting this line sends a 0-byte empty body to the client
            wrappedRes.copyBodyToResponse();
        }
    }
}
```

Watch out for duplicate filter registration as well. Annotating a filter with `@Component` and also exposing it through a `FilterRegistrationBean` registers the same filter twice in the servlet container. When you need URL pattern scoping or explicit order via `FilterRegistrationBean`, drop `@Component` from the filter class. Finally, if a controller hands work to an `@Async` executor, MDC will not cross thread boundaries on its own; configure a `TaskDecorator` that copies `MDC.getCopyOfContextMap()` onto the worker thread and calls `MDC.clear()` in `finally`.

## 6. Choosing between Filter, HandlerInterceptor, and Spring AOP

Cross-cutting logic in a Spring Boot backend usually lands in one of three layers: a Jakarta Servlet `Filter`, a Spring `HandlerInterceptor`, or a Spring AOP `@Aspect`. Each layer sees a different slice of the request and application context.

| Criterion | `jakarta.servlet.Filter` | Spring `HandlerInterceptor` | Spring AOP (`@Aspect`) |
| :--- | :--- | :--- | :--- |
| **Execution layer** | Servlet container (outside `DispatcherServlet`) | Spring MVC (inside `DispatcherServlet`) | Spring bean proxy (Controller, Service, Repository) |
| **Request/response wrapping** | Can replace with `RequestWrapper`/`ResponseWrapper` | Reads existing objects only | Decoupled from HTTP objects |
| **Handler metadata** | Unavailable (before handler mapping) | Accesses `HandlerMethod` and its annotations | Accesses `ProceedingJoinPoint`, arguments, and return value |
| **`@RestControllerAdvice`** | Bypassed unless delegated to `HandlerExceptionResolver` | Applies to `preHandle` and controller exceptions | Applies on web paths; independent in batch/messaging |
| **Non-web reuse (batch, MQ)** | No (HTTP only) | No (Spring MVC only) | Yes (transactions, locks, domain auditing, retries) |
| **Typical use cases** | Encoding, CORS, Spring Security, MDC trace ID, body caching | Custom MVC annotation checks, handler audit, tenant binding | `@Transactional`, distributed locks, method timing, domain auth |

When a check depends on a controller annotation and needs `@RestControllerAdvice` to format the error response, `HandlerInterceptor` fits cleanly. The example below checks an `@AdminOnly` annotation after Spring resolves the `HandlerMethod`:

```java
// src/main/java/com/example/web/interceptor/AdminOnly.java
package com.example.web.interceptor;

import java.lang.annotation.*;

@Target({ElementType.METHOD, ElementType.TYPE})
@Retention(RetentionPolicy.RUNTIME)
public @interface AdminOnly {}
```

```java
// src/main/java/com/example/web/interceptor/AdminAccessInterceptor.java
package com.example.web.interceptor;

import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import org.springframework.stereotype.Component;
import org.springframework.web.method.HandlerMethod;
import org.springframework.web.servlet.HandlerInterceptor;

@Component
public class AdminAccessInterceptor implements HandlerInterceptor {

    @Override
    public boolean preHandle(
        HttpServletRequest request,
        HttpServletResponse response,
        Object handler
    ) {
        // Static resource handlers are not HandlerMethod instances
        if (!(handler instanceof HandlerMethod handlerMethod)) {
            return true;
        }

        boolean requiresAdmin = handlerMethod.hasMethodAnnotation(AdminOnly.class)
            || handlerMethod.getBeanType().isAnnotationPresent(AdminOnly.class);

        if (requiresAdmin && !"ADMIN".equals(request.getHeader("X-User-Role"))) {
            // Inside DispatcherServlet, so @RestControllerAdvice converts this to JSON
            throw new IllegalStateException("Administrator access is required.");
        }
        return true;
    }
}
```

Declaring `@Component` on a `HandlerInterceptor` does not activate it. Register it with explicit path patterns through `WebMvcConfigurer`:

```java
// src/main/java/com/example/web/config/WebMvcConfig.java
package com.example.web.config;

import com.example.web.interceptor.AdminAccessInterceptor;
import org.springframework.context.annotation.Configuration;
import org.springframework.web.servlet.config.annotation.InterceptorRegistry;
import org.springframework.web.servlet.config.annotation.WebMvcConfigurer;

@Configuration
public class WebMvcConfig implements WebMvcConfigurer {

    private final AdminAccessInterceptor adminAccessInterceptor;

    public WebMvcConfig(AdminAccessInterceptor adminAccessInterceptor) {
        this.adminAccessInterceptor = adminAccessInterceptor;
    }

    @Override
    public void addInterceptors(InterceptorRegistry registry) {
        registry.addInterceptor(adminAccessInterceptor)
            .addPathPatterns("/api/**")
            .excludePathPatterns("/api/health", "/api/public/**");
    }
}
```

Knowing **when not to use each layer** prevents most architectural drift:

- **Do not use a `Filter` for domain or DTO validation**: Filters run before Spring deserializes `@RequestBody` payloads. Manually parsing JSON inside a filter duplicates Jackson configuration, diverges on validation rules, and risks exhausting the input stream.
- **Do not rely on `HandlerInterceptor` for application-wide security**: Interceptors only cover routes dispatched through Spring MVC's handler mapping. Actuator endpoints, static resources, servlet-level forwards, and path-matching edge cases can sit outside that boundary. Keep global authentication and authorization in Spring Security's `FilterChainProxy` and method security (`@PreAuthorize`). Interceptors also cannot swap `HttpServletRequest` with a body-caching wrapper.
- **Do not use Spring AOP for HTTP transport concerns**: Manipulating HTTP headers, cookies, or status codes inside an `@Aspect` forces coupling to `RequestContextHolder`, which breaks unit tests and non-web callers. Reserve AOP for transport-agnostic service policies such as `@Transactional`, distributed locks, and domain-level audit trails.

## 7. Production checklist and summary

Understanding where the Jakarta Servlet container ends and Spring MVC begins eliminates duplicate filter runs, empty response bodies, leaked MDC values, and inconsistent error formats. Before shipping a new filter or interceptor, verify these five checks:

1. **Dispatch scope and deduplication**: Extend `OncePerRequestFilter` for custom filters, and explicitly decide whether `shouldNotFilterErrorDispatch()` or `shouldNotFilterAsyncDispatch()` must return `false` for `/error` or async completion logs.
2. **ThreadLocal cleanup and async handoff**: Wrap every `MDC` or custom `ThreadLocal` write in `try-finally` with `remove()`, and configure a `TaskDecorator` on `@Async` executors so context copies to worker threads and clears afterward.
3. **Body wrapper limits and flush guarantees**: Cap `ContentCachingRequestWrapper` size, read cached bytes only after `chain.doFilter()`, call `copyBodyToResponse()` in `finally` for `ContentCachingResponseWrapper`, and exclude multipart and SSE routes.
4. **Filter ordering and single registration**: Never combine `@Component` with `FilterRegistrationBean` for the same filter, and place edge filters (trace ID, CORS) deliberately relative to Spring Security's `FilterChainProxy` (default order `-100`).
5. **Exception boundaries and security ownership**: Test filter exceptions against `HandlerExceptionResolver` if they must match `@RestControllerAdvice` JSON, and keep global authentication and authorization in Spring Security rather than an MVC interceptor.

### References

{% linkpreview "https://jakarta.ee/specifications/servlet/6.0/jakarta-servlet-spec-6.0" %}

{% linkpreview "https://docs.spring.io/spring-framework/reference/web/webmvc/mvc-servlet.html" %}

{% linkpreview "https://docs.spring.io/spring-security/reference/servlet/architecture.html" %}
