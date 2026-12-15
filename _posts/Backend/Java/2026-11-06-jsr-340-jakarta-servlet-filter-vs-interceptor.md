---
title: "Jakarta Servlet 필터와 Spring MVC 인터셉터의 실행 경계"
description: "Jakarta Servlet 6.x의 FilterChain, DispatcherType, AsyncContext와 Spring HandlerInterceptor, ControllerAdvice 예외 경계 및 실무 선택 기준을 정리합니다."
date: 2026-11-06 09:00:00 +0900
tags: [java, jsr, jakarta-ee, spring-mvc]
alt_url: /en/posts/jsr-340-jakarta-servlet-filter-vs-interceptor/
mermaid: true
---

> 요청 추적 ID와 본문 래핑은 서블릿 필터에, 컨트롤러 어노테이션 검사와 공통 JSON 에러 변환은 Spring MVC 내부에 두어야 예외와 중복 실행 문제가 꼬이지 않습니다. 이 글에서는 Jakarta Servlet 6.0/6.1(JSR-340)의 `FilterChain`·`DispatcherType`·`AsyncContext`와 `DelegatingFilterProxy`·`HandlerInterceptor`·`@RestControllerAdvice` 예외 경계 및 선택 기준을 정리합니다.

> 본 문서는 **Spring Boot 3.x(Spring Framework 6.x, Jakarta Servlet 6.0/6.1, Java 21)** 공식 명세와 프레임워크 동작 기준입니다.
{: .prompt-info }

## 1. Jakarta Servlet 표준과 서블릿 컨테이너 경계

Spring Boot에서 내장 서버를 Tomcat에서 Jetty나 Undertow로 바꿔도 컨트롤러 코드를 고치지 않아도 되는 이유는 웹 서버와 애플리케이션 경계가 **Servlet 표준 명세**로 고정되어 있기 때문입니다. 소켓 수락, HTTP 파싱, 커넥션·스레드 풀, 세션과 요청·응답 객체 생성은 **서블릿 컨테이너(`ServletContainer`)**가 맡고, 애플리케이션은 `Servlet`, `HttpServletRequest`, `HttpServletResponse`, `ServletContext` 인터페이스에만 의존합니다.

- **JSR-340 (Servlet 3.1)**: `ReadListener`·`WriteListener` 기반 Non-blocking I/O와 `HttpUpgradeHandler` 프로토콜 업그레이드를 도입했습니다.
- **JSR-369 (Servlet 4.0)**: HTTP/2 멀티플렉싱, 스트림 우선순위, `PushBuilder`와 `HttpServletMapping`을 추가했습니다.
- **Jakarta Servlet 6.0 / 6.1**: `jakarta.servlet` 전환을 마치고 RFC 9110/9112 기준으로 URI 정규화와 쿠키 속성(`Cookie.setAttribute`)을 정비했습니다.

Spring MVC의 `DispatcherServlet`도 `HttpServlet`을 상속한 서블릿입니다. 컨테이너는 기동 시 서블릿과 필터를 등록하고 요청마다 `service()`를 호출합니다.

```groovy
// build.gradle - 내장 서블릿 컨테이너를 Tomcat에서 Jetty로 교체
dependencies {
    implementation('org.springframework.boot:spring-boot-starter-web') {
        exclude group: 'org.springframework.boot', module: 'spring-boot-starter-tomcat'
    }
    implementation 'org.springframework.boot:spring-boot-starter-jetty'
}
```

단, `server.tomcat.threads.max`와 `server.jetty.threads.max`처럼 설정 키와 비표준 쿼리 허용 기준은 컨테이너마다 다릅니다. 교체 후에는 서버 스타터 중복과 Jakarta Servlet 6.0 지원 여부를 확인해야 합니다.

## 2. FilterChain과 DispatcherType·AsyncContext 비동기 실행 모델

요청이 `DispatcherServlet`에 도달하기 전후에는 **`FilterChain`**이 감쌉니다. `Filter.doFilter()`는 재귀 호출 스택으로 동작해 `chain.doFilter()` 전후로 전·후처리를 수행합니다. 필터는 `chain.doFilter()`를 생략해 요청을 즉시 차단하거나, `HttpServletRequestWrapper`·`HttpServletResponseWrapper`로 요청·응답 객체 자체를 교체할 수 있습니다.

실무에서 자주 놓치는 요소가 **`DispatcherType`**입니다. HTTP 요청 한 건이 컨테이너 내부에서 여러 번 디스패치될 수 있습니다.

| `DispatcherType` | 발생 시점 | 기본 적용 | 실무 대표 상황 |
| :--- | :--- | :--- | :--- |
| `REQUEST` | 최초 HTTP 요청 진입 | 기본 포함 | 일반 API 호출, 정적 리소스 |
| `FORWARD` | `RequestDispatcher.forward()` 위임 | 별도 지정 | 뷰 포워딩, 내부 경로 재전달 |
| `INCLUDE` | `RequestDispatcher.include()` 포함 | 별도 지정 | 서버 사이드 템플릿 조각 조합 |
| `ERROR` | 미처리 예외 후 에러 경로 이동 | 별도 지정 | Spring Boot `/error` 진입 |
| `ASYNC` | `AsyncContext.dispatch()` 재진입 | 별도 지정 | `DeferredResult`, `SseEmitter` 완료 |

미처리 예외가 컨테이너로 전파되면 Tomcat은 500을 기록하고 `/error`로 `DispatcherType.ERROR` 디스패치를 다시 일으킵니다. 필터가 이를 구분하지 않으면 요청 한 건에 두 번 실행됩니다.

**`AsyncContext`**도 같은 구조입니다. `request.startAsync()`로 느린 I/O를 별도 실행자로 넘기면 컨테이너 워커 스레드(Tomcat 기본 200개)를 즉시 반환합니다. 완료 후 `asyncContext.dispatch()`가 호출되면 새 워커 스레드가 **`DispatcherType.ASYNC`**로 재진입합니다. `Callable`, `DeferredResult`, `SseEmitter`가 이 방식으로 동작하므로 초기 스레드의 `ThreadLocal`(MDC 등)은 `ASYNC` 스레드에 자동 유지되지 않습니다.

## 3. Spring 요청 파이프라인과 DelegatingFilterProxy·DispatcherServlet

서블릿 컨테이너와 Spring IoC 컨테이너는 생명주기가 다릅니다. Spring은 **`DelegatingFilterProxy`**로 요청을 `WebApplicationContext`의 Spring 빈에 위임합니다. Spring Security는 `springSecurityFilterChain` 이름으로 **`FilterChainProxy`**를 등록해 요청에 맞는 `SecurityFilterChain`을 실행합니다. 경로별 체인 분리는 [Spring Security 멀티 필터 체인 구성](/posts/spring-security-multi-filter-chain-jwt-session/)에서 다루었습니다.

모든 필터를 통과한 요청이 `DispatcherServlet`에 진입합니다.

```mermaid
flowchart TD
    Client["Client<br/>(HTTP 요청)"] --> Proxy["DelegatingFilterProxy<br/>/ FilterChainProxy"]
    Proxy -->|"chain.doFilter()"| DS["DispatcherServlet<br/>(Spring MVC)"]
    DS -->|"preHandle()"| Inter["HandlerInterceptor<br/>(핸들러 매핑 완료)"]
    Inter -->|"Adapter 호출"| Ctrl["Controller<br/>(@RestController)"]
    Ctrl -->|"예외 발생 시"| Advice["ControllerAdvice<br/>(HandlerExceptionResolver)"]
```

`DispatcherServlet.doDispatch()`는 다음 순서로 동작합니다.

1. **`HandlerMapping`**: 매칭된 핸들러(`HandlerMethod`)와 인터셉터를 `HandlerExecutionChain`으로 반환합니다.
2. **`preHandle()`**: 순서대로 실행되며 `false` 반환 시 컨트롤러를 건너뛰고 이전 `true` 인터셉터의 `afterCompletion()`만 역순 실행합니다.
3. **`HandlerAdapter`·컨트롤러**: `HandlerMethodArgumentResolver`로 인자를 바인딩하고 `HttpMessageConverter`로 응답을 직렬화합니다.
4. **`postHandle()`**: 컨트롤러 정상 종료 시 역순 호출됩니다. `@RestController`에서 응답이 이미 커밋되면 헤더·바디 수정이 반영되지 않습니다.
5. **`afterCompletion()`**: 렌더링과 예외 처리 완료 후 정리 콜백을 역순 호출합니다.

비동기 응답(`DeferredResult`, `SseEmitter`)에서는 최초 스레드에서 `postHandle()`·`afterCompletion()`이 불리지 않고 `AsyncHandlerInterceptor.afterConcurrentHandlingStarted()`가 먼저 실행됩니다.

## 4. 예외 전파 경계와 ControllerAdvice 동작 범위

`DispatcherServlet.doDispatch()`는 `preHandle()`, 컨트롤러, `postHandle()`을 하나의 `try-catch`로 감싸며, 이 안의 예외만 **`HandlerExceptionResolver`**(`@RestControllerAdvice` 포함)로 처리합니다. 반면 서블릿 `Filter`는 `DispatcherServlet` 바깥에 있으므로 필터 예외는 컨테이너로 올라가 500과 `DispatcherType.ERROR`(`/error`)를 유발합니다.

인터셉터에서도 `preHandle()` 예외는 `@RestControllerAdvice`가 처리하지만, 컨트롤러 예외 시 **`postHandle()`은 건너뛰고** `afterCompletion()`만 실행됩니다(예외가 해결되면 `ex`는 `null`). `afterCompletion()` 예외는 컨테이너로 전파되므로 정리 코드에서 예외가 새지 않게 막아야 합니다.

> 주의: 필터 예외를 `@RestControllerAdvice`와 같은 JSON으로 통일하려면 `HandlerExceptionResolver` 빈을 주입해 위임해야 합니다.
{: .prompt-warning }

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
            // DispatcherServlet 바깥의 예외를 @RestControllerAdvice 체인으로 위임
            resolver.resolveException(request, response, null, ex);
        }
    }
}
```

단, Spring Security `FilterChainProxy`(기본 순서 `-100`) 앞단에 브리지 필터를 두면 보안 예외가 `ExceptionTranslationFilter` 대신 일반 핸들러로 유입될 수 있으므로 보안 예외는 `AuthenticationEntryPoint`·`AccessDeniedHandler`에서 직접 위임합니다.

## 5. OncePerRequestFilter와 본문 재읽기·MDC 정리 함정

커스텀 필터는 **`OncePerRequestFilter`**를 상속해 `FORWARD`·`INCLUDE` 중복 실행을 막습니다. 단, **`shouldNotFilterAsyncDispatch()`**와 **`shouldNotFilterErrorDispatch()`** 기본값이 `true`이므로 `/error` 로그에도 `requestId`를 유지하려면 `shouldNotFilterErrorDispatch()`를 `false`로 오버라이드해야 합니다. 로깅 연계는 [Spring Boot 구조화 로깅과 Trace ID 전파](/posts/spring-boot-structured-logging-trace-id/)를 참고할 수 있습니다.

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
            // 스레드 풀 재사용 시 이전 요청의 MDC 오염 방지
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

본문 로깅에서 `getInputStream()`을 먼저 읽으면 Jackson이 `HttpMessageNotReadableException`을 던집니다. `ContentCachingRequestWrapper`·`ContentCachingResponseWrapper` 사용 시 세 가지 함정을 주의합니다.

1. **사전 읽기 불가**: `chain.doFilter()` 전에 `getContentAsByteArray()`를 부르면 항상 빈 배열(`byte[0]`)이 반환되므로 반드시 호출 이후에 읽습니다.
2. **0바이트 빈 응답**: `finally`에서 `copyBodyToResponse()`를 빠뜨리면 클라이언트가 빈 응답을 받습니다.
3. **OOM·스트리밍 차단**: 캐시 크기 상한(`MAX_CACHE_BYTES`)을 지정하고 `shouldNotFilter()`에서 멀티파트·SSE를 제외합니다.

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
            wrappedRes.copyBodyToResponse();
        }
    }
}
```

`@Component`와 `FilterRegistrationBean`을 함께 쓰면 필터가 이중 등록되므로 경로 제어가 필요하면 `FilterRegistrationBean`만 사용합니다. `@Async` 스레드로 MDC를 넘길 때는 `TaskDecorator`로 복사·정리합니다.

## 6. Filter·HandlerInterceptor·Spring AOP 선택 기준과 안티패턴

| 비교 항목 | `jakarta.servlet.Filter` | Spring `HandlerInterceptor` | Spring AOP (`@Aspect`) |
| :--- | :--- | :--- | :--- |
| **실행 계층** | 서블릿 컨테이너 (`DispatcherServlet` 밖) | Spring MVC (`DispatcherServlet` 안) | Spring 빈 프록시 (Controller/Service) |
| **요청·응답 래핑** | Wrapper로 객체 교체 가능 | 전달받은 객체 조회 중심 | HTTP 객체와 분리 |
| **메타데이터** | 핸들러 매핑 전이라 불가 | `HandlerMethod`·어노테이션 조회 | 인자·반환값·어노테이션 접근 |
| **`@RestControllerAdvice`** | 미적용 (`HandlerExceptionResolver` 위임) | `preHandle`·컨트롤러 예외 적용 | 웹 경로 적용, 배치·MQ 독립 |
| **비웹 재사용** | 불가 (HTTP 전용) | 불가 (Spring MVC 전용) | 가능 (트랜잭션·락·감사) |
| **대표 용도** | CORS, Spring Security, MDC, 본문 캐싱 | 웹 어노테이션 검사, MVC 감사 | `@Transactional`, 분산 락, 계측 |

컨트롤러 `@AdminOnly` 검사 후 `@RestControllerAdvice`로 JSON 에러를 내려야 한다면 `HandlerInterceptor`가 적합합니다.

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
        if (!(handler instanceof HandlerMethod handlerMethod)) {
            return true;
        }

        boolean requiresAdmin = handlerMethod.hasMethodAnnotation(AdminOnly.class)
            || handlerMethod.getBeanType().isAnnotationPresent(AdminOnly.class);

        if (requiresAdmin && !"ADMIN".equals(request.getHeader("X-User-Role"))) {
            throw new IllegalStateException("관리자 권한이 필요합니다.");
        }
        return true;
    }
}
```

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

각 계층을 **쓰지 말아야 할 상황**은 다음과 같습니다.

- **Filter**: `@RequestBody` DTO 필드나 도메인 상태 검증을 넣으면 JSON 중복 파싱과 스트림 소진 버그가 생깁니다.
- **HandlerInterceptor**: 전역 인증·인가를 인터셉터에만 두면 Actuator·정적 리소스·서블릿 포워딩이 누락될 수 있습니다. 전역 보안은 Spring Security `FilterChainProxy`와 `@PreAuthorize`에 두고 본문 래핑은 필터에 맡깁니다.
- **Spring AOP**: HTTP 헤더·쿠키·상태 코드를 `RequestContextHolder`로 다루면 웹 의존성이 서비스 계층까지 퍼져 테스트가 어려워집니다.

## 7. 운영 점검 체크리스트 및 정리

서블릿 컨테이너와 Spring MVC 경계를 명확히 나누면 중복 실행, 빈 응답, MDC 오염, 예외 포맷 불일치를 배포 전에 막을 수 있습니다.

1. **디스패치 범위**: 커스텀 필터는 `OncePerRequestFilter`를 상속하고 `/error`·`ASYNC` 실행 여부를 명시적으로 결정합니다.
2. **ThreadLocal 정리**: `MDC`와 커스텀 `ThreadLocal`은 `try-finally`에서 `remove()`하고 `@Async`에는 `TaskDecorator`를 적용합니다.
3. **본문 캐싱 안전장치**: `ContentCachingRequestWrapper`는 최대 크기를 제한해 `doFilter()` 이후에만 읽고 `copyBodyToResponse()`와 멀티파트·SSE 제외를 확인합니다.
4. **단일 등록·순서**: `@Component`와 `FilterRegistrationBean` 중복을 피하고 Spring Security(`-100`) 기준 순서를 맞춥니다.
5. **예외·보안 분리**: 필터 예외는 필요 시 `HandlerExceptionResolver`로 위임하고 전역 보안은 Spring Security에 배치합니다.

### 참고 자료

{% linkpreview "https://jakarta.ee/specifications/servlet/6.0/jakarta-servlet-spec-6.0" %}

{% linkpreview "https://docs.spring.io/spring-framework/reference/web/webmvc/mvc-servlet.html" %}

{% linkpreview "https://docs.spring.io/spring-security/reference/servlet/architecture.html" %}
