---
title: "JSR-370 Jakarta REST 내부 파이프라인과 Spring MVC 아키텍처 비교"
description: "JSR-370을 계승한 Jakarta REST 3.1·4.0의 Provider 파이프라인, SeBootstrap, 구현체 차이를 Spring MVC의 DispatcherServlet·ProblemDetail·RestClient와 비교합니다."
date: 2026-11-19 09:00:00 +0900
tags: [java, jsr, jakarta-ee, spring-mvc, rest-api]
alt_url: /en/posts/jsr-370-jakarta-rest-jax-rs-vs-spring-mvc/
mermaid: true
---

> Spring MVC에 익숙한 개발자가 Quarkus나 Jakarta EE의 `@Path`·`@Provider` 코드를 접하면 비슷한 어노테이션 뒤에 숨은 생명주기와 파이프라인 차이에서 시행착오를 겪기 쉽습니다. JSR-370을 계승한 Jakarta REST 3.1·4.0의 요청 처리 구조, `SeBootstrap`, 구현체 특성을 Spring MVC의 `DispatcherServlet`·`ProblemDetail`·`RestClient`와 비교합니다.

> 본 문서는 Java 21, Jakarta RESTful Web Services 3.1(Jakarta EE 10 / Quarkus REST)·4.0(Jakarta EE 11), Spring Boot 3.4(Spring Framework 6.2 / Spring MVC)를 기준으로 작성되었습니다.
{: .prompt-info }

## 1. JSR-370에서 Jakarta REST 3.1·4.0까지의 진화와 요청 파이프라인

초기 자바 웹에서는 `HttpServlet` 안에서 경로와 본문을 직접 파싱하거나 XML 중심의 JAX-WS(SOAP)를 써야 했습니다. 어노테이션으로 HTTP 리소스를 선언적으로 매핑하기 위해 **JAX-RS**가 JSR-311(1.0)과 JSR-339(2.0)를 거쳐 **JSR-370(2.1)**으로 표준화되었고, JSR-370에서 리액티브 클라이언트·SSE·JSON-B 통합이 갖춰졌습니다.

Jakarta EE 이관 이후 패키지가 `jakarta.ws.rs`로 바뀌며 **Jakarta RESTful Web Services**로 이어졌습니다. **3.1(Jakarta EE 10)**은 서블릿 컨테이너 없이 Java SE에서 서버를 띄우는 `SeBootstrap`과 멀티파트 표준 `EntityPart`를 추가했습니다. **4.0(Jakarta EE 11)**은 Java 17 베이스라인과 함께 오래된 `@ManagedBean`·`SecurityManager`·필수 JAXB 의존을 걷어내고 CDI 정렬과 `UriInfo.getMatchedResourceTemplate()`을 보강했습니다.

Jakarta REST는 계약만 정의하고 실행은 Jersey·RESTEasy·Quarkus REST에 위임합니다. 요청이 들어오면 `@PreMatching` `ContainerRequestFilter`가 경로·메서드를 조정한 뒤 URI·메서드·미디어 타입 매칭을 수행합니다. 이어서 일반 `ContainerRequestFilter`가 인증을 검사하고 `MessageBodyReader`가 본문을 역직렬화합니다. 리소스 메서드 반환값은 `MessageBodyWriter`가 직렬화하고, 예외는 `ExceptionMapper`가 `Response`로 변환해 `ContainerResponseFilter`를 거쳐 나갑니다. 서블릿 계층과의 앞단 순서는 [JSR-340 Jakarta Servlet Filter와 Spring Interceptor 비교](/posts/jsr-340-jakarta-servlet-filter-vs-interceptor/)에서 확인할 수 있습니다.

```mermaid
flowchart TD
    Req["HTTP Request"] --> PreFilter["ContainerRequestFilter (@PreMatching / Post-Matching)"]
    PreFilter --> Match["URI · Method · MediaType 매칭"]
    Match --> Reader["MessageBodyReader (역직렬화)"]
    Reader --> Resource["Resource Method (@Path / @GET)"]
    Resource -->|"정상 반환"| Writer["MessageBodyWriter (직렬화)"]
    Resource -->|"예외 발생"| ExMapper["ExceptionMapper"]
    ExMapper --> Writer
    Writer --> ResFilter["ContainerResponseFilter → HTTP Response"]
```

## 2. 리소스 매핑과 직렬화·파라미터 변환 SPI 비교

`@Path`·`@GET`과 `@RestController`·`@GetMapping`은 겉모습이 닮았지만 내부 SPI와 생명주기 모델이 다릅니다. Spring MVC는 중앙 `DispatcherServlet`이 `HandlerMapping`으로 핸들러를 찾고 `RequestMappingHandlerAdapter`가 `HandlerMethodArgumentResolver`와 `HttpMessageConverter`를 조율합니다. Jakarta REST는 `@Provider` 컴포넌트를 미디어 타입과 제네릭 타입 거리 규칙으로 조합합니다.

| 비교 항목 | Jakarta REST 3.1 / 4.0 | Spring MVC 6.2 |
| :--- | :--- | :--- |
| **표준 / 구현체** | Jakarta EE 표준 (Jersey, RESTEasy, Quarkus REST) | Spring 독자 (`DispatcherServlet`) |
| **리소스 / 메서드** | `@Path`, `@GET`, `@POST` | `@RestController`, `@GetMapping` |
| **미디어 타입** | `@Produces`, `@Consumes` | `produces`, `consumes` |
| **응답 래퍼** | `jakarta.ws.rs.core.Response` | `ResponseEntity<T>` |
| **직렬화 SPI** | `MessageBodyReader` / `Writer` | `HttpMessageConverter` |
| **파라미터 변환** | `ParamConverter` / `ParamConverterProvider` | `Converter<String, T>` / `HandlerMethodArgumentResolver` |
| **필터 / 예외** | `ContainerRequestFilter` / `ExceptionMapper` | `HandlerInterceptor` / `@RestControllerAdvice` |
| **기본 생명주기** | **Per-Request** (CDI/Quarkus는 재정의) | **Singleton** |

주문 API를 Jakarta REST로 작성하면 요청 본문은 별도 어노테이션 없이 `MessageBodyReader`가 역직렬화합니다.

```java
// src/main/java/com/example/jaxrs/OrderResource.java
package com.example.jaxrs;

import jakarta.ws.rs.Consumes;
import jakarta.ws.rs.GET;
import jakarta.ws.rs.POST;
import jakarta.ws.rs.Path;
import jakarta.ws.rs.PathParam;
import jakarta.ws.rs.Produces;
import jakarta.ws.rs.core.MediaType;
import jakarta.ws.rs.core.Response;
import java.net.URI;

@Path("/api/orders")
@Produces(MediaType.APPLICATION_JSON)
@Consumes(MediaType.APPLICATION_JSON)
public class OrderResource {

    public record OrderId(String value) {}
    public record OrderRequest(String itemId, int quantity) {}
    public record OrderResponse(String orderId, String itemId, int quantity) {}

    @GET
    @Path("/{orderId}")
    public Response getOrder(@PathParam("orderId") OrderId orderId) {
        if ("unknown".equals(orderId.value())) {
            throw new OrderNotFoundException(orderId.value());
        }
        return Response.ok(new OrderResponse(orderId.value(), "ITEM-1", 2)).build();
    }

    @POST
    public Response createOrder(OrderRequest request) {
        String newId = "ORD-2026";
        return Response.created(URI.create("/api/orders/" + newId))
                .entity(new OrderResponse(newId, request.itemId(), request.quantity()))
                .build();
    }
}
```

`@PathParam("orderId")`를 값 객체 `OrderId`로 받으려면 `ParamConverterProvider`를 `@Provider`로 등록합니다. 변환 중 `IllegalArgumentException`을 던지면 경로 파라미터는 404, 쿼리·헤더는 400 응답으로 이어집니다.

```java
// src/main/java/com/example/jaxrs/OrderIdParamConverterProvider.java
package com.example.jaxrs;

import jakarta.ws.rs.ext.ParamConverter;
import jakarta.ws.rs.ext.ParamConverterProvider;
import jakarta.ws.rs.ext.Provider;
import java.lang.annotation.Annotation;
import java.lang.reflect.Type;

@Provider
public class OrderIdParamConverterProvider implements ParamConverterProvider {

    @Override
    @SuppressWarnings("unchecked")
    public <T> ParamConverter<T> getConverter(
            Class<T> rawType, Type genericType, Annotation[] annotations) {
        if (!OrderResource.OrderId.class.equals(rawType)) {
            return null;
        }
        return (ParamConverter<T>) new ParamConverter<OrderResource.OrderId>() {
            @Override
            public OrderResource.OrderId fromString(String value) {
                if (value == null || value.isBlank()) {
                    throw new IllegalArgumentException("orderId must not be blank");
                }
                return new OrderResource.OrderId(value);
            }

            @Override
            public String toString(OrderResource.OrderId value) {
                return value == null ? null : value.value();
            }
        };
    }
}
```

Spring MVC는 요청 본문에 `@RequestBody`를 붙여 `HttpMessageConverter`를 타고, 값 객체 변환은 `Converter<String, OrderId>`나 복합 요청 컨텍스트를 다루는 `HandlerMethodArgumentResolver`로 처리합니다.

```java
// src/main/java/com/example/mvc/OrderController.java
package com.example.mvc;

import java.net.URI;
import org.springframework.core.convert.converter.Converter;
import org.springframework.http.ResponseEntity;
import org.springframework.stereotype.Component;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

@RestController
@RequestMapping("/api/orders")
public class OrderController {

    public record OrderId(String value) {}
    public record OrderRequest(String itemId, int quantity) {}
    public record OrderResponse(String orderId, String itemId, int quantity) {}

    @GetMapping("/{orderId}")
    public ResponseEntity<OrderResponse> getOrder(@PathVariable OrderId orderId) {
        if ("unknown".equals(orderId.value())) {
            throw new OrderNotFoundException(orderId.value());
        }
        return ResponseEntity.ok(new OrderResponse(orderId.value(), "ITEM-1", 2));
    }

    @PostMapping
    public ResponseEntity<OrderResponse> createOrder(@RequestBody OrderRequest request) {
        String newId = "ORD-2026";
        return ResponseEntity.created(URI.create("/api/orders/" + newId))
                .body(new OrderResponse(newId, request.itemId(), request.quantity()));
    }
}

@Component
class StringToOrderIdConverter implements Converter<String, OrderController.OrderId> {
    @Override
    public OrderController.OrderId convert(String source) {
        return new OrderController.OrderId(source);
    }
}
```

직렬화 역시 Jakarta REST는 읽기(`MessageBodyReader`)·쓰기(`MessageBodyWriter`)와 스트림 훅(`ReaderInterceptor`·`WriterInterceptor`)을 분리하는 반면, Spring MVC는 `HttpMessageConverter` 하나로 통합하고 `RequestBodyAdvice`·`ResponseBodyAdvice`로 전후 훅을 제공합니다.

## 3. 필터 체인과 예외 처리 모델: ExceptionMapper vs RFC 9457 ProblemDetail

Jakarta REST는 `ContainerRequestFilter`와 `ContainerResponseFilter`를 스펙에 내장합니다. `@PreMatching`을 붙이면 URI 매칭 전에 경로·메서드를 변경할 수 있고, 생략하면 리소스 매칭 직후에 실행됩니다. 특정 엔드포인트만 대상화할 때는 `@NameBinding` 메타 어노테이션을 사용하며, 순서는 `@Priority(Priorities.AUTHENTICATION)`처럼 정수값으로 지정합니다(요청은 오름차순, 응답은 내림차순).

Spring MVC는 서블릿 계층의 `OncePerRequestFilter`(Spring Security 체인 포함)와 `DispatcherServlet` 내부의 `HandlerInterceptor`로 역할을 나눕니다. `HandlerInterceptor`는 `WebMvcConfigurer.addInterceptors()`에서 경로 패턴과 순서를 중앙에서 관리하며 `HandlerMethod` 메타데이터에 바로 접근할 수 있습니다.

전역 예외 처리에서 Jakarta REST는 예외 상속 계층에서 가장 가까운 `ExceptionMapper<T>`를 선택합니다.

```java
// src/main/java/com/example/jaxrs/OrderExceptionMappers.java
package com.example.jaxrs;

import jakarta.annotation.Priority;
import jakarta.ws.rs.Priorities;
import jakarta.ws.rs.WebApplicationException;
import jakarta.ws.rs.container.ContainerRequestContext;
import jakarta.ws.rs.container.ContainerRequestFilter;
import jakarta.ws.rs.core.Response;
import jakarta.ws.rs.ext.ExceptionMapper;
import jakarta.ws.rs.ext.Provider;
import java.util.Map;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

@Provider
@Priority(Priorities.USER)
public class RequestAuditFilter implements ContainerRequestFilter {

    private static final Logger log = LoggerFactory.getLogger(RequestAuditFilter.class);

    @Override
    public void filter(ContainerRequestContext ctx) {
        log.info("JAX-RS {} /{}", ctx.getMethod(), ctx.getUriInfo().getPath());
    }
}

@Provider
public class OrderNotFoundMapper implements ExceptionMapper<OrderNotFoundException> {

    @Override
    public Response toResponse(OrderNotFoundException ex) {
        return Response.status(Response.Status.NOT_FOUND)
                .type("application/problem+json")
                .entity(Map.of(
                        "title", "Order Not Found",
                        "status", 404,
                        "detail", "Order does not exist: " + ex.getOrderId()))
                .build();
    }
}

@Provider
public class FallbackExceptionMapper implements ExceptionMapper<Throwable> {

    @Override
    public Response toResponse(Throwable ex) {
        // WebApplicationException(404, 405, 406, 415)은 원래 응답을 보존합니다.
        if (ex instanceof WebApplicationException webEx) {
            return webEx.getResponse();
        }
        return Response.status(Response.Status.INTERNAL_SERVER_ERROR)
                .type("application/problem+json")
                .entity(Map.of("title", "Internal Server Error", "status", 500))
                .build();
    }
}
```

Spring Framework 6부터는 **RFC 9457 `ProblemDetail`**이 내장되었습니다. `spring.mvc.problemdetails.enabled: true`와 `ResponseEntityExceptionHandler` 확장을 조합하면 프레임워크 4xx 오류와 도메인 예외가 모두 동일한 `application/problem+json` 형식으로 반환됩니다.

```java
// src/main/java/com/example/mvc/GlobalProblemHandler.java
package com.example.mvc;

import java.net.URI;
import org.springframework.http.HttpStatus;
import org.springframework.http.ProblemDetail;
import org.springframework.web.bind.annotation.ExceptionHandler;
import org.springframework.web.bind.annotation.RestControllerAdvice;
import org.springframework.web.servlet.mvc.method.annotation.ResponseEntityExceptionHandler;

@RestControllerAdvice
public class GlobalProblemHandler extends ResponseEntityExceptionHandler {

    @ExceptionHandler(OrderNotFoundException.class)
    public ProblemDetail handleOrderNotFound(OrderNotFoundException ex) {
        ProblemDetail problem = ProblemDetail.forStatusAndDetail(
                HttpStatus.NOT_FOUND,
                "Order does not exist: " + ex.getOrderId());
        problem.setType(URI.create("https://api.example.com/errors/order-not-found"));
        problem.setTitle("Order Not Found");
        problem.setProperty("orderId", ex.getOrderId());
        return problem;
    }
}
```

## 4. Java SE Bootstrap API(SeBootstrap)와 구현체별 런타임 구조

과거 JAX-RS를 `main()`에서 직접 띄우려면 Jersey의 `GrizzlyHttpServerFactory`나 RESTEasy의 `UndertowJaxrsServer` 같은 구현체 전용 API가 필요했습니다. **Jakarta REST 3.1**에서 도입되고 **4.0**에서 다듬어진 **`SeBootstrap`**은 이를 표준화해 `Application`과 `SeBootstrap.Configuration`만으로 내장 서버를 기동합니다.

```java
// src/main/java/com/example/jaxrs/OrderSeServer.java
package com.example.jaxrs;

import jakarta.ws.rs.SeBootstrap;
import jakarta.ws.rs.core.Application;
import java.util.Set;
import java.util.concurrent.CountDownLatch;

public class OrderSeServer {

    public static class OrderApplication extends Application {
        @Override
        public Set<Class<?>> getClasses() {
            return Set.of(
                    OrderResource.class,
                    OrderIdParamConverterProvider.class,
                    OrderNotFoundMapper.class,
                    FallbackExceptionMapper.class);
        }
    }

    public static void main(String[] args) throws InterruptedException {
        SeBootstrap.Configuration config = SeBootstrap.Configuration.builder()
                .protocol("HTTP")
                .host("0.0.0.0")
                .port(8080)
                .build();

        SeBootstrap.Instance instance = SeBootstrap.start(new OrderApplication(), config)
                .toCompletableFuture()
                .join();

        CountDownLatch latch = new CountDownLatch(1);
        Runtime.getRuntime().addShutdownHook(new Thread(() -> {
            instance.stop().toCompletableFuture().join();
            latch.countDown();
        }));
        latch.await();
    }
}
```

프로덕션 특성은 구현체 선택에 따라 크게 달라집니다.

- **Eclipse Jersey**: GlassFish·Dropwizard의 레퍼런스 구현체로 HK2 DI와 Grizzly·Jetty·Netty 커넥터를 지원합니다. 전통적 JVM 서버에서 안정적이지만 리플렉션 비중이 있어 네이티브 이미지에는 무겁습니다.
- **RESTEasy**: WildFly·JBoss의 클래식 구현체로 Jakarta EE 전체 프로필(CDI, Bean Validation, JTA)과의 정합성이 높습니다.
- **Quarkus REST (구 RESTEasy Reactive)**: 빌드 타임에 `@Path`와 `@Provider`를 바이트코드로 분석해 Vert.x 논블로킹 이벤트 루프에 직접 연결합니다. `Uni`·`Multi` 반환은 이벤트 루프에서, 동기 DTO 반환은 워커 스레드에서 실행하며 GraalVM Native Image에서 수십 ms 콜드 스타트와 낮은 메모리를 달성합니다.

## 5. HTTP 클라이언트 추상화 비교: JAX-RS Client vs Spring RestClient

Jakarta REST는 표준 아웃바운드 클라이언트(`jakarta.ws.rs.client.Client`)를 포함합니다. `Client`는 커넥션 풀과 프로바이더를 보유한 무거운 객체이므로 애플리케이션 단위로 재사용하고 종료 시 `close()`를 호출해야 하며, 응답 `Response`도 `try-with-resources`로 닫아야 커넥션이 반환됩니다.

```java
// src/main/java/com/example/jaxrs/OrderJaxRsClient.java
package com.example.jaxrs;

import jakarta.ws.rs.client.Client;
import jakarta.ws.rs.client.ClientBuilder;
import jakarta.ws.rs.core.MediaType;
import jakarta.ws.rs.core.Response;
import java.util.concurrent.TimeUnit;

public class OrderJaxRsClient implements AutoCloseable {

    private final Client client;
    private final String baseUrl;

    public OrderJaxRsClient(String baseUrl) {
        this.baseUrl = baseUrl;
        this.client = ClientBuilder.newBuilder()
                .connectTimeout(2, TimeUnit.SECONDS)
                .readTimeout(5, TimeUnit.SECONDS)
                .build();
    }

    public OrderResource.OrderResponse fetchOrder(String orderId) {
        try (Response response = client.target(baseUrl)
                .path("/api/orders/{orderId}")
                .resolveTemplate("orderId", orderId)
                .request(MediaType.APPLICATION_JSON)
                .get()) {
            if (response.getStatus() == Response.Status.NOT_FOUND.getStatusCode()) {
                throw new OrderNotFoundException(orderId);
            }
            if (response.getStatus() >= 400) {
                throw new IllegalStateException("Upstream error: " + response.getStatus());
            }
            return response.readEntity(OrderResource.OrderResponse.class);
        }
    }

    @Override
    public void close() {
        client.close();
    }
}
```

Spring Framework 6.1+는 `RestTemplate`의 후속으로 플루언트 동기 클라이언트 **`RestClient`**를 제공합니다. `HttpMessageConverter`를 재사용하고 JDK `HttpClient`·Apache HttpComponents 5·Jetty 중 전송 계층을 고를 수 있으며, `@HttpExchange`로 선언적 프록시도 지원합니다. 커넥션 풀 튜닝은 [Spring RestClient 타임아웃과 커넥션 풀 설정](/posts/restclient-timeout-connection-pool/)에서 자세히 다뤘습니다.

```java
// src/main/java/com/example/mvc/OrderSpringRestClient.java
package com.example.mvc;

import java.net.http.HttpClient;
import java.time.Duration;
import org.springframework.http.HttpStatus;
import org.springframework.http.HttpStatusCode;
import org.springframework.http.MediaType;
import org.springframework.http.client.JdkClientHttpRequestFactory;
import org.springframework.web.client.RestClient;

public class OrderSpringRestClient {

    private final RestClient restClient;

    public OrderSpringRestClient(String baseUrl) {
        HttpClient jdkClient = HttpClient.newBuilder()
                .connectTimeout(Duration.ofSeconds(2))
                .build();
        JdkClientHttpRequestFactory factory = new JdkClientHttpRequestFactory(jdkClient);
        factory.setReadTimeout(Duration.ofSeconds(5));

        this.restClient = RestClient.builder()
                .baseUrl(baseUrl)
                .requestFactory(factory)
                .build();
    }

    public OrderController.OrderResponse fetchOrder(String orderId) {
        return restClient.get()
                .uri("/api/orders/{orderId}", orderId)
                .accept(MediaType.APPLICATION_JSON)
                .retrieve()
                .onStatus(status -> status.value() == HttpStatus.NOT_FOUND.value(),
                        (req, res) -> { throw new OrderNotFoundException(orderId); })
                .onStatus(HttpStatusCode::isError,
                        (req, res) -> { throw new IllegalStateException("Upstream error: " + res.getStatusCode()); })
                .body(OrderController.OrderResponse.class);
    }
}
```

## 6. 생태계 선택 기준표와 도입을 피해야 하는 상황

어노테이션 문법보다 **생태계 통합, 배포 모델, 팀 역량**이 선택을 결정합니다.

| 평가 기준 | Jakarta REST (Quarkus / Jakarta EE) | Spring MVC (Spring Boot 3.4+) |
| :--- | :--- | :--- |
| **핵심 강점** | 빌드 타임 최적화(Quarkus), 빠른 기동, 벤더 중립 표준 | Security·Data·Batch·Actuator·AI 단일 생태계 |
| **콜드 스타트·메모리** | Quarkus + Native Image에서 수십 ms 기동, 낮은 RSS | JVM 기준 상대적으로 무거움 (AOT/CDS로 완화) |
| **동시성 모델** | Vert.x 이벤트 루프 + `@Blocking` / Virtual Threads | Tomcat·Jetty 스레드 풀 + Virtual Threads |
| **오류 응답 표준** | `ExceptionMapper` 직접 구성 또는 확장 사용 | RFC 9457 `ProblemDetail` 기본 내장 |
| **테스트 경험** | `@QuarkusTest`, REST Assured, Dev Services | `@WebMvcTest`, `MockMvc`, Testcontainers |

**언제 쓰지 말아야 하는가**도 분명히 해야 합니다. 신규 Spring Boot 프로젝트에 표준 어노테이션을 쓰고 싶다는 이유만으로 `spring-boot-starter-jersey`를 얹는 구성은 피합니다. `@WebMvcTest`, `ProblemDetail` 자동 매핑, `HandlerInterceptor` 이점이 사라지고 서블릿·Security·Jersey 필터가 겹쳐 디버깅만 복잡해집니다. 이 스타터는 기존 Jersey 레거시 모듈을 점진 이관할 때만 사용합니다.

마찬가지로 Spring Security·Data JPA·Batch에 깊이 결합된 팀이 "벤더 종속 제거"만 보고 Quarkus REST로 옮기는 결정도 신중해야 합니다. 실무에서는 곧 `@RestPath`, Panache, Mutiny 같은 전용 확장을 쓰게 되어 런타임 교체성은 이론에 그치는 경우가 많습니다. 반대로 서버리스·Scale-to-Zero 컨테이너처럼 콜드 스타트와 메모리 밀도가 직접 비용으로 이어지는 환경이라면 Quarkus REST가 확실한 강점을 냅니다.

## 7. 프로덕션 운영 함정과 검증 체크리스트

두 스택을 오갈 때 장애로 이어지는 원인은 주로 **기본값 차이**입니다.

1. **생명주기 불일치**: Spring `@RestController`는 싱글톤이지만 순수 Jakarta REST는 **Per-Request**가 기본이고, Quarkus REST는 CDI 정책으로 `@Singleton`처럼 동작합니다. 가변 필드를 두면 Jersey에서는 매 요청 초기화되고 Quarkus·Spring에서는 동시성 경합이 납니다. 리소스는 항상 무상태로 작성하고 `@ApplicationScoped`·`@RequestScoped`를 명시합니다.
2. **`ExceptionMapper<Throwable>`의 4xx 덮어쓰기**: 런타임이 던지는 `NotFoundException`(404)이나 `NotAllowedException`(405)은 `WebApplicationException` 하위 타입입니다. `FallbackExceptionMapper`에 `if (ex instanceof WebApplicationException webEx) return webEx.getResponse();` 분기가 없으면 모든 4xx가 500으로 바뀝니다.
3. **미디어 타입 협상과 `MessageBodyWriter` 누락**: `@Produces` 불일치는 406, `@Consumes` 불일치는 415를 반환합니다. `SeBootstrap`이나 순수 Jersey에서 JSON-B·Jackson 프로바이더가 빠지면 직렬화 시점에 아래 500 예외가 터집니다.

```text
org.glassfish.jersey.message.internal.MessageBodyProviderNotFoundException:
MessageBodyWriter not found for media type=application/json, type=class com.example.jaxrs.OrderResource$OrderResponse
```

4. **이벤트 루프 블로킹과 `Client` 누수**: Quarkus REST의 논블로킹 `Uni` 메서드에서 블로킹 JDBC·HTTP를 호출하면 이벤트 루프가 막히므로 `@Blocking`이나 `@RunOnVirtualThread`를 지정해야 합니다. JAX-RS `Client`를 매 요청 생성하거나 `Response`를 닫지 않으면 소켓이 고갈됩니다.

배포 전에는 실제 기동된 서버에 아래 `curl` 시나리오로 직렬화, 예외 매퍼, 미디어 타입 협상을 검증합니다.

```bash
# 1. 정상 조회 (200 OK, application/json)
curl -i -H "Accept: application/json" http://localhost:8080/api/orders/ORD-100

# 2. 도메인 예외 매핑 (404 Not Found, application/problem+json)
curl -i -H "Accept: application/json" http://localhost:8080/api/orders/unknown

# 3. 잘못된 Accept 헤더 (406 Not Acceptable — 500 덮어쓰기 여부 확인)
curl -i -H "Accept: text/plain" http://localhost:8080/api/orders/ORD-100

# 4. 잘못된 Content-Type (415 Unsupported Media Type)
curl -i -X POST -H "Content-Type: text/plain" -d "invalid" http://localhost:8080/api/orders
```

> 통합 테스트에는 200/201뿐 아니라 404, 406(`Accept`), 415(`Content-Type`) 케이스를 반드시 포함해야 전역 예외 매퍼 오류와 프로바이더 누락을 배포 전에 차단할 수 있습니다.
{: .prompt-warning }

프로덕션 적용 전 점검할 다섯 가지입니다.

- 리소스·컨트롤러에 가변 인스턴스 필드가 없고 CDI/Quarkus 스코프가 명시되어 있는지 확인합니다.
- `ExceptionMapper<Throwable>`이 `WebApplicationException` 응답을 그대로 반환하는지 검증합니다.
- Spring MVC에서 `spring.mvc.problemdetails.enabled`와 `ResponseEntityExceptionHandler`로 오류 스키마를 통일했는지 확인합니다.
- JAX-RS `Client`·Spring `RestClient`를 싱글톤으로 재사용하고 connect/read 타임아웃과 `Response` 해제를 보장합니다.
- Quarkus REST의 블로킹 I/O 경로가 `@Blocking` 또는 가상 스레드에서 실행되는지 확인합니다.

### 참고 자료

{% linkpreview "https://jakarta.ee/specifications/restful-ws/3.1/" %}

{% linkpreview "https://jakarta.ee/specifications/restful-ws/4.0/" %}

{% linkpreview "https://quarkus.io/guides/rest" %}

{% linkpreview "https://docs.spring.io/spring-framework/reference/web/webmvc.html" %}
