---
title: "Comparing Jakarta REST internals with Spring MVC pipelines"
description: "Compare Jakarta REST 3.1/4.0 providers, SeBootstrap, and runtimes against Spring MVC DispatcherServlet, RFC 9457 ProblemDetail, and RestClient."
date: 2026-11-19 09:00:00 +0900
tags: [java, jsr, jakarta-ee, spring-mvc, rest-api]
alt_url: /posts/jsr-370-jakarta-rest-jax-rs-vs-spring-mvc/
mermaid: true
---

> Engineers who work in Spring MVC every day often hit unexpected behavior when reading Quarkus or Jakarta EE services built with `@Path`, `@Provider`, and `Response`. I break down how Jakarta REST 3.1 and 4.0 execute requests, bootstrap in Java SE, and behave across runtimes compared with Spring MVC's `DispatcherServlet`, `ProblemDetail`, and `RestClient`.

> This post targets **Java 21, Jakarta RESTful Web Services 3.1 (Jakarta EE 10 / Quarkus REST) and 4.0 (Jakarta EE 11), and Spring Boot 3.4 (Spring Framework 6.2 / Spring MVC)**.
{: .prompt-info }

## 1. Evolution from JSR-370 to Jakarta REST 4.0 and request flow

Early Java web services forced teams to slice URI paths and parse request streams inside `HttpServlet.doGet` and `doPost`. The enterprise alternative, JAX-WS (SOAP), centered on XML schemas and WSDL contracts that felt heavy for JSON-over-HTTP APIs. To map HTTP resources declaratively with annotations, the Java Community Process standardized **JAX-RS** across JSR-311 (1.0), JSR-339 (2.0), and **JSR-370 (JAX-RS 2.1)**. JSR-370 rounded out the specification with a reactive client API, Server-Sent Events (SSE), and JSON-B integration.

When Java EE moved to the Eclipse Foundation as Jakarta EE, the specification became **Jakarta RESTful Web Services** and shifted its namespace from `javax.ws.rs` to `jakarta.ws.rs`. **Jakarta REST 3.1 (Jakarta EE 10)** added two practical features that closed long-standing gaps: the standard `SeBootstrap` API for starting a server in plain Java SE without a Servlet container, and `EntityPart` for portable multipart uploads. **Jakarta REST 4.0 (Jakarta EE 11)** raised the baseline to Java 17, dropped legacy mandates around `@ManagedBean`, `SecurityManager`, and required JAXB support, aligned resource management more tightly with CDI, and added utilities such as `UriInfo.getMatchedResourceTemplate()`.

Jakarta REST defines contracts and leaves execution to runtimes such as Eclipse Jersey, RESTEasy, and Quarkus REST. When an HTTP request enters the runtime, `@PreMatching` `ContainerRequestFilter` instances run first so they can rewrite paths or override the HTTP verb. Next, the router matches the URI template, HTTP method, `Content-Type`, and `Accept` headers against registered resource methods. Post-matching `ContainerRequestFilter` instances then enforce authentication and authorization checks. Before invoking the Java method, `ReaderInterceptor` and `MessageBodyReader` deserialize the payload into method arguments. Once the resource method returns, `WriterInterceptor` and `MessageBodyWriter` serialize the entity; if the method throws an exception, the runtime locates an `ExceptionMapper` to turn it into a `Response`. Finally, `ContainerResponseFilter` runs on the way out. If you want to see how the Servlet layer interacts with framework interceptors ahead of this pipeline, check [how Jakarta Servlet filters compare with Spring interceptors](/en/posts/jsr-340-jakarta-servlet-filter-vs-interceptor/).

```mermaid
flowchart TD
    Req["HTTP Request"] --> PreFilter["ContainerRequestFilter (@PreMatching / Post-Matching)"]
    PreFilter --> Match["URI / Method / MediaType Matching"]
    Match --> Reader["MessageBodyReader (Deserialize)"]
    Reader --> Resource["Resource Method (@Path / @GET)"]
    Resource -->|"Normal return"| Writer["MessageBodyWriter (Serialize)"]
    Resource -->|"Thrown exception"| ExMapper["ExceptionMapper"]
    ExMapper --> Writer
    Writer --> ResFilter["ContainerResponseFilter -> HTTP Response"]
```

## 2. Resource routing, serialization, and parameter binding SPIs

On the surface, `@Path` and `@GET` look like direct synonyms for `@RestController` and `@GetMapping`. Under the hood, the two models wire their extension points differently. Spring MVC routes every request through a central front controller, `DispatcherServlet`. It asks `HandlerMapping` for a handler chain and delegates invocation to `RequestMappingHandlerAdapter`, which loops through registered `HandlerMethodArgumentResolver` and `HttpMessageConverter` beans. Jakarta REST instead assembles independent `@Provider` components and picks the best match using media-type specificity and generic-type distance rules.

| Area | Jakarta REST 3.1 / 4.0 (JAX-RS) | Spring MVC 6.2 (Spring Boot 3.4) |
| :--- | :--- | :--- |
| **Standardization** | Official Jakarta EE specification (successor to JSR-370) | Spring framework web model |
| **Primary runtimes** | Eclipse Jersey, RESTEasy, Quarkus REST | `DispatcherServlet` (`spring-webmvc`) |
| **Resource declaration** | `@Path("/api/orders")` | `@RestController` + `@RequestMapping` |
| **HTTP verbs** | `@GET`, `@POST`, `@PUT`, `@DELETE` | `@GetMapping`, `@PostMapping`, and siblings |
| **Media types** | `@Produces`, `@Consumes` | `produces`, `consumes` attributes |
| **Response wrapper** | `jakarta.ws.rs.core.Response` | `ResponseEntity<T>` |
| **Serialization SPI** | `MessageBodyReader<T>` / `MessageBodyWriter<T>` | `HttpMessageConverter<T>` |
| **Parameter conversion** | `ParamConverter<T>` / `ParamConverterProvider` | `Converter<String, T>` / `HandlerMethodArgumentResolver` |
| **Filters / interceptors** | `ContainerRequestFilter` / `ContainerResponseFilter` | Servlet `Filter` + `HandlerInterceptor` |
| **Global error mapping** | `@Provider` + `ExceptionMapper<T>` | `@RestControllerAdvice` + `ProblemDetail` (RFC 9457) |
| **Default lifetime** | **Per-Request** (spec default; CDI/Quarkus override it) | **Singleton** (one bean per application context) |

Here is a minimal order endpoint written in Jakarta REST. Class-level `@Produces` and `@Consumes` declare the media-type contract, and the unannotated `OrderRequest` parameter signals that the runtime should deserialize the request body through a matching `MessageBodyReader`.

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

Notice that `@PathParam("orderId")` binds directly to an `OrderId` value object rather than a raw `String`. Jakarta REST supports custom string-to-type binding for path, query, header, and cookie parameters through a `@Provider` implementing `ParamConverterProvider`. If `fromString` throws an `IllegalArgumentException`, the runtime translates it into a client-error status (`404` for path parameters, `400` for query or header parameters).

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

In Spring MVC, the same endpoint requires `@RequestBody` on the payload parameter so `RequestResponseBodyMethodProcessor` delegates to an `HttpMessageConverter`. Simple value-object binding works with a `Converter<String, OrderId>` bean, while anything that inspects headers, authentication principals, or multiple request attributes fits a custom `HandlerMethodArgumentResolver`.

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

Serialization splits cleanly along the same design lines. Jakarta REST separates deserialization (`MessageBodyReader`) from serialization (`MessageBodyWriter`), and wraps stream-level concerns like GZIP compression or payload signatures in `ReaderInterceptor` and `WriterInterceptor`. Spring MVC groups both directions inside `HttpMessageConverter` and exposes pre/post hooks through `RequestBodyAdvice` and `ResponseBodyAdvice`. Both SPIs handle custom binary or streaming formats well, but Spring Boot's auto-configured `MappingJackson2HttpMessageConverter` removes the setup friction you sometimes hit when wiring JSON-B or Jackson providers manually in standalone Jakarta REST runtimes.

## 3. Filter ordering and error mapping with ExceptionMapper and ProblemDetail

Cross-cutting logic such as token verification, trace ID injection, and audit logging exposes another structural difference. Jakarta REST defines `ContainerRequestFilter` and `ContainerResponseFilter` inside the specification itself. Adding `@PreMatching` runs a request filter before URI matching so it can alter the target path or HTTP verb; omitting it runs the filter only after the router picks a resource method. To scope a filter to specific endpoints, you declare a `@NameBinding` meta-annotation and place it on both the filter and the resource method. Ordering relies on `jakarta.annotation.Priority` integer constants (`Priorities.AUTHENTICATION = 1000`, `Priorities.AUTHORIZATION = 2000`, `Priorities.HEADER_DECORATOR = 3000`): request filters execute in ascending order, and response filters unwind in descending order.

Spring MVC splits filtering across two layers. `OncePerRequestFilter` runs at the Servlet container level before `DispatcherServlet`, where Spring Security also installs its filter chain. `HandlerInterceptor` runs inside `DispatcherServlet` after handler resolution, giving you direct access to `HandlerMethod` metadata and centralized URL pattern registration via `WebMvcConfigurer.addInterceptors()`.

Error mapping shows an even clearer practical contrast. Jakarta REST resolves `ExceptionMapper<E extends Throwable>` providers by walking up the exception inheritance tree and picking the nearest superclass match.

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
        // Preserve framework statuses such as 404, 405, 406, and 415.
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

Spring Framework 6 builds **RFC 9457 (formerly RFC 7807) `ProblemDetail`** directly into the MVC layer. Setting `spring.mvc.problemdetails.enabled=true` and extending `ResponseEntityExceptionHandler` in a `@RestControllerAdvice` makes framework failures (400 binding errors, 405 method not allowed, 415 unsupported media type) and your own domain exceptions return the same `application/problem+json` contract.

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

You can emit `application/problem+json` in Jakarta REST by assembling response maps yourself or adding an extension such as `quarkus-resteasy-problem`, yet the specification doesn't ship a built-in RFC 9457 type. Across a multi-service platform, Spring MVC cuts down the boilerplate needed to keep error schemas consistent.

## 4. Java SE Bootstrap API and runtime implementations

For years, booting a JAX-RS service from a plain `main()` method without packaging a WAR meant tying your startup code to a vendor class like Jersey's `GrizzlyHttpServerFactory` or RESTEasy's `UndertowJaxrsServer`. **Jakarta REST 3.1** closed that gap with **`SeBootstrap`**, and **4.0** refined it further. You pass an `Application` subclass and a `SeBootstrap.Configuration` to `SeBootstrap.start()`, and whichever implementation sits on the classpath starts an embedded HTTP server and returns a `CompletionStage<SeBootstrap.Instance>`.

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

While `SeBootstrap` standardizes standalone startup, production behavior still depends heavily on which implementation runs underneath.

- **Eclipse Jersey**: The long-standing reference implementation used in GlassFish and Dropwizard. It wires components through HK2 (or a CDI bridge) and supports Grizzly, Jetty, Netty, and JDK HTTP Server connectors. It's battle-tested on classic JVM deployments, though its runtime reflection footprint makes it heavier for native-image targets.
- **RESTEasy**: The classic WildFly and JBoss implementation built around full Jakarta EE profiles (CDI, Bean Validation, JTA, and Servlet containers). It fits teams maintaining existing EE servers that prioritize strict specification compliance.
- **Quarkus REST (formerly RESTEasy Reactive)**: A ground-up rewrite that analyzes `@Path` routes and `@Provider` classes at **build time** and generates bytecode wired directly to Vert.x's non-blocking event loop. Endpoints returning `Uni<T>` or `Multi<T>` run on the event loop, while synchronous methods automatically dispatch to worker threads unless annotated otherwise. By stripping runtime reflection, Quarkus REST pairs cleanly with GraalVM Native Image for sub-100 ms cold starts and low RSS memory.

## 5. Comparing HTTP clients: JAX-RS Client vs Spring RestClient

Comparing only the server side misses how each stack models outbound HTTP calls. Jakarta REST ships a standard client API (`jakarta.ws.rs.client.Client`) inside the same specification. You configure timeouts on `ClientBuilder.newBuilder()`, build a `WebTarget`, and invoke `.request().get()`. One operational rule matters above all else here: **`Client` owns connection pools and provider registries, so it's expensive to construct**. Creating a new `Client` per request quickly exhausts sockets and heap memory. Reuse a single `Client` across the application, close it on shutdown, and always wrap `Response` in `try-with-resources` so connections return to the pool.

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

In Spring, `RestTemplate` is in maintenance mode and Spring Framework 6.1 introduced **`RestClient`** as the default fluent synchronous HTTP client. `RestClient` reuses Spring MVC's `HttpMessageConverter` chain and plugs into any `ClientHttpRequestFactory`—including the JDK `HttpClient`, Apache HttpComponents 5, or Jetty. When you want declarative interfaces similar to MicroProfile Rest Client, Spring lets you layer `@HttpExchange` proxies directly on top of `RestClient`.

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

Compared side by side, JAX-RS `Client` gives you a portable client API that shares annotations with MicroProfile Rest Client, but makes it easy to leak connections if someone forgets to close a `Response`. Spring's `RestClient` keeps status handling (`onStatus`), deserialization, and `@RestClientTest` slice testing concise without manual response closing.

## 6. Ecosystem decision matrix and when to avoid each stack

Annotation syntax rarely decides a real architecture review. What actually changes delivery speed and cloud cost is the surrounding ecosystem, deployment model, and team familiarity.

| Decision factor | Jakarta REST (Quarkus REST / Jakarta EE) | Spring MVC (Spring Boot 3.4+) |
| :--- | :--- | :--- |
| **Core strength** | Build-time wiring (Quarkus), fast cold start, vendor-neutral spec | Unified stack: Spring Security, Data, Batch, Actuator, and Spring AI |
| **Cold start & memory** | Tens of milliseconds and low RSS with Quarkus + Native Image | Slower JVM startup and higher base RSS (improved with AOT/CDS) |
| **Concurrency model** | Vert.x event loop + `@Blocking` or Java 21 virtual threads | Servlet thread pools + Java 21 virtual threads (`spring.threads.virtual.enabled`) |
| **Error contract** | Custom `ExceptionMapper` or third-party problem extensions | Built-in RFC 9457 `ProblemDetail` across MVC and domain errors |
| **Testing workflow** | `@QuarkusTest`, REST Assured, automatic Dev Services containers | `@WebMvcTest` slices, `MockMvc`, Testcontainers `@ServiceConnection` |
| **Hiring & references** | Growing in cloud-native teams, smaller general hiring pool | Largest Java backend talent pool and troubleshooting ecosystem |

Knowing **when not to use each option** saves more time than memorizing annotations. First, don't add `spring-boot-starter-jersey` to a greenfield Spring Boot service just because you prefer `@Path` annotations. Stacking Jersey on top of Spring Boot strips away `@WebMvcTest` slices, automatic `ProblemDetail` handling, `HandlerInterceptor`, and smooth OpenAPI integration, while forcing you to debug overlapping Servlet, Spring Security, and Jersey filter chains. Treat `spring-boot-starter-jersey` strictly as a temporary bridge when migrating legacy Jersey modules.

Second, don't rewrite a service that relies heavily on Spring Security, Spring Data JPA, and Spring Batch into Quarkus REST purely for "vendor-neutral JSR annotations." Production Quarkus services quickly adopt `@RestPath`, Hibernate ORM with Panache, and Mutiny (`Uni`/`Multi`), so runtime portability stays mostly theoretical while you absorb the full migration cost. Conversely, if you're building scale-to-zero containers, serverless functions, or memory-constrained edge gateways where cold start and RSS directly drive infrastructure spend, Quarkus REST's build-time architecture pays off right away.

## 7. Production pitfalls and verification checklist

Most production surprises when moving between Jakarta REST and Spring MVC come from **differing defaults** rather than missing features.

The first pitfall is **resource lifetime mismatch**. Spring `@RestController` beans are singletons by default. The pure Jakarta REST specification, however, creates a **new resource instance per request**. Quarkus REST overrides that default through CDI and treats resources as `@Singleton` unless you declare another scope. Storing a mutable counter or cache in an instance field resets on every call in plain Jersey, yet triggers race conditions in Quarkus and Spring. Keep resource classes stateless and declare `@ApplicationScoped` or `@RequestScoped` explicitly in CDI runtimes.

The second pitfall is **a catch-all `ExceptionMapper<Throwable>` swallowing `WebApplicationException`**. Because JAX-RS throws `NotFoundException` (404), `NotAllowedException` (405), and `NotSupportedException` (415) as subclasses of `WebApplicationException`, a naive `ExceptionMapper<Throwable>` intercepts them and turns every 4xx response into a `500 Internal Server Error`. Always include the `if (ex instanceof WebApplicationException webEx) return webEx.getResponse();` guard shown in Section 3.

The third pitfall is **strict media-type negotiation and missing `MessageBodyWriter` providers**. Sending `Accept: text/plain` to a `@Produces(MediaType.APPLICATION_JSON)` endpoint returns `406 Not Acceptable`, and sending a mismatched `Content-Type` returns `415 Unsupported Media Type`. In minimal `SeBootstrap` or Jersey setups, forgetting the JSON-B or Jackson provider dependency still compiles cleanly but blows up at serialization time with a 500 error:

```text
org.glassfish.jersey.message.internal.MessageBodyProviderNotFoundException:
MessageBodyWriter not found for media type=application/json, type=class com.example.jaxrs.OrderResource$OrderResponse
```

The fourth pitfall is **blocking the Quarkus REST event loop or leaking JAX-RS `Client` sockets**. Calling blocking JDBC drivers or synchronous HTTP clients inside a non-blocking `Uni` method stalls Vert.x event-loop threads and collapses throughput; mark blocking paths with `@Blocking` or `@RunOnVirtualThread`. Likewise, instantiating `ClientBuilder.newClient()` inside a request handler or leaving `Response` unclosed leaks file descriptors under load.

Before deploying, verify serialization, exception mapping, and content negotiation against a running server rather than relying solely on unit tests:

```bash
# 1. Happy path (200 OK, application/json)
curl -i -H "Accept: application/json" http://localhost:8080/api/orders/ORD-100

# 2. Domain exception mapping (404 Not Found, application/problem+json)
curl -i -H "Accept: application/json" http://localhost:8080/api/orders/unknown

# 3. Unsupported Accept header (verify 406 Not Acceptable, not 500)
curl -i -H "Accept: text/plain" http://localhost:8080/api/orders/ORD-100

# 4. Unsupported Content-Type header (verify 415 Unsupported Media Type)
curl -i -X POST -H "Content-Type: text/plain" -d "invalid" http://localhost:8080/api/orders
```

> Always include missing-resource (404), invalid `Accept` (406), and invalid `Content-Type` (415) checks in integration tests. Those three cases catch broad `ExceptionMapper` bugs and missing JSON providers before traffic hits production.
{: .prompt-warning }

Run through these five checks before shipping a Jakarta REST or Spring MVC service:

1. Confirm resource classes and controllers hold no per-request mutable fields, and declare explicit CDI scopes (`@ApplicationScoped` or `@RequestScoped`) on Jakarta REST resources.
2. Verify any `ExceptionMapper<Throwable>` delegates `WebApplicationException` back to `webEx.getResponse()` so 4xx statuses aren't rewritten to 500.
3. In Spring MVC, enable `spring.mvc.problemdetails.enabled` and extend `ResponseEntityExceptionHandler` so framework and domain errors share one RFC 9457 schema.
4. Reuse a single configured JAX-RS `Client` or Spring `RestClient` with explicit connect/read timeouts, and close JAX-RS `Response` objects with `try-with-resources`.
5. On Quarkus REST, confirm blocking I/O endpoints run on worker or virtual threads (`@Blocking` / `@RunOnVirtualThread`) instead of the Vert.x event loop.

### References

{% linkpreview "https://jakarta.ee/specifications/restful-ws/3.1/" %}

{% linkpreview "https://jakarta.ee/specifications/restful-ws/4.0/" %}

{% linkpreview "https://quarkus.io/guides/rest" %}

{% linkpreview "https://docs.spring.io/spring-framework/reference/web/webmvc.html" %}
