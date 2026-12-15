---
title: "Jakarta JSON-P and JSON-B architecture compared with Jackson"
description: "Compare Jakarta JSON-P streaming and RFC patches, JSON-B binding, and Jackson 2 to 3 migration, polymorphic security, and large-payload trade-offs."
date: 2026-11-18 09:00:00 +0900
tags: [java, jsr, jakarta-ee, json, parsing]
alt_url: /posts/jsr-367-json-b-jsr-374-json-p-vs-jackson/
mermaid: true
---

> Jakarta splits JSON work across two specifications: JSR-374 (JSON-P) for low-level processing and JSR-367 (JSON-B) for object binding. I walk through their two-tier SPI design and compare them with Jackson 2 and Jackson 3 on streaming memory, polymorphic security, and Kotlin or Record support.

> These notes target **Java 21**, **Jakarta JSON-B 3.0** (Eclipse Yasson 3.0.4), **Jakarta JSON-P 2.1** (Eclipse Parsson 1.1.7), **Jackson 2.18**, and **Jackson 3.0** (immutable builder and package relocation design).
{: .prompt-info }

## 1. Why Jakarta splits JSON-P and JSON-B across a two-tier SPI

When most Java backend engineers think of JSON serialization, Jackson's `ObjectMapper` comes to mind first. Inside Jakarta EE (formerly Java EE), however, the official standard doesn't ship as a single monolithic mapper. Instead, it divides the problem into two specifications: **JSR-374 (Jakarta JSON Processing, JSON-P)** for low-level parsing and document manipulation, and **JSR-367 (Jakarta JSON Binding, JSON-B)** for declarative POJO and `record` mapping.

This split mirrors how Java historically separated XML into JAXP (DOM, SAX, and StAX parsing) and JAXB (object binding). In production systems, JSON workloads usually fall into two distinct shapes. On one side, you inspect dynamic payloads without fixed DTOs, apply partial patches, or scan a multi-hundred-megabyte stream to extract a handful of keys. On the other side, you bind well-defined REST request and response types straight to Java classes or records. Forcing both concerns into one specification would pull reflection-heavy binding metadata into streaming-only services and lock every binding provider to a single parser implementation.

At runtime, Jakarta connects the two layers through a **two-tier Service Provider Interface (SPI)**. When your code calls `JsonbBuilder.create()`, the JSON-B API uses `ServiceLoader` to locate a `jakarta.json.bind.spi.JsonbProvider` on the classpath—typically the reference implementation, **Eclipse Yasson**. Yasson inspects your classes, reads annotations and adapters, and caches the resulting metadata. It doesn't read or write raw UTF-8 JSON bytes on its own. Instead, it delegates token-level I/O down to the JSON-P API, which runs a second `ServiceLoader` lookup for `jakarta.json.spi.JsonProvider` and loads a parser implementation such as **Eclipse Parsson**.

Conceptually, this resembles Jackson's separation between `jackson-core` (streaming tokens) and `jackson-databind` (object mapping). The difference sits at the boundary. Jackson's two modules come from the same codebase and share tight internal optimizations, whereas Jakarta places a formal SPI boundary between the API and each vendor implementation. In a managed Jakarta EE server or Quarkus application where the runtime wires those providers for you, your application code only imports `jakarta.json.*` packages and stays decoupled from vendor internals.

```mermaid
flowchart TD
    App["Application Code"] -->|"POJO / Record binding"| JSONB["JSR-367: JSON-B API"]
    App -->|"Tree / Streaming / RFC patch"| JSONP["JSR-374: JSON-P API"]
    JSONB -->|"SPI (JsonbProvider)"| Yasson["Eclipse Yasson (RI)"]
    Yasson -->|"Delegate token I/O"| JSONP
    JSONP -->|"SPI (JsonProvider)"| Parsson["Eclipse Parsson (RI)"]
    Parsson -->|"UTF-8 byte & token stream"| IO["JSON Stream / Reader"]
```

## 2. JSR-374 JSON-P object model, streaming API, and RFC patches

JSR-374 (JSON-P 1.1 and Jakarta JSON-P 2.1) pairs two opposite memory models with built-in support for three IETF JSON manipulation standards.

The **Object Model** loads an entire document into an in-memory tree of `JsonObject`, `JsonArray`, and `JsonValue` instances. Every node built this way is **strictly immutable**. You can't mutate a field in place; you pass the existing object into `Json.createObjectBuilder(existing)` to produce a new copy. Immutability makes cached configuration snapshots safe to share across threads without defensive copying, though holding the whole tree typically consumes three to five times the raw UTF-8 byte size on the heap.

The **Streaming API** flips that trade-off. `JsonParser` (pull parsing) and `JsonGenerator` (push writing) process one token event at a time—`START_OBJECT`, `KEY_NAME`, `VALUE_STRING`, `VALUE_NUMBER`, `END_OBJECT`—without building an in-memory tree. If you need to filter or aggregate fields across a 500 MB JSON array, the parser keeps heap usage nearly flat from start to finish.

Where JSON-P stands out against Jackson's `JsonNode` is its native implementation of **three IETF RFC specifications** without extra third-party dependencies:

- **RFC 6901 JSON Pointer**: Targets a nested value with a slash-delimited path such as `/items/0/price`, supporting both lookups and targeted immutable updates.
- **RFC 6902 JSON Patch**: Expresses document mutations as an ordered list of `add`, `remove`, `replace`, `move`, `copy`, and `test` operations. Placing a `test` operation ahead of `replace` gives you payload-level optimistic concurrency checks—if the current field value doesn't match, the patch aborts. `Json.createDiff(source, target)` also computes the minimal patch between two `JsonObject` trees.
- **RFC 7396 JSON Merge Patch**: Applies a partial JSON document onto a target object. It's concise to read, but it treats any key mapped to `null` as **"delete this key."** That rule makes Merge Patch a poor fit whenever an API must distinguish between omitting a field and explicitly storing `null`.

Pair the APIs with Yasson and Parsson in Gradle to run JSON-P and JSON-B standalone without an application server:

```kotlin
// build.gradle.kts
dependencies {
    implementation("jakarta.json.bind:jakarta.json.bind-api:3.0.1")
    runtimeOnly("org.eclipse:yasson:3.0.4")
    implementation("jakarta.json:jakarta.json-api:2.1.3")
    runtimeOnly("org.eclipse.parsson:parsson:1.1.7")
}
```

The following standalone example runs RFC 6901 Pointer, RFC 6902 Patch, RFC 7396 Merge Patch, and pull-based streaming in one pass:

```java
// src/main/java/com/example/json/JsonpRfcAndStreamingExample.java
package com.example.json;

import jakarta.json.Json;
import jakarta.json.JsonMergePatch;
import jakarta.json.JsonObject;
import jakarta.json.JsonPatch;
import jakarta.json.JsonPointer;
import jakarta.json.stream.JsonParser;
import java.io.StringReader;

public class JsonpRfcAndStreamingExample {

    public static void main(String[] args) {
        JsonObject original = Json.createObjectBuilder()
                .add("orderId", "ORD-2026-001")
                .add("status", "PENDING")
                .add("amount", 45000)
                .add("coupon", "WELCOME10")
                .build();

        // 1. RFC 6901 JSON Pointer lookup
        JsonPointer amountPointer = Json.createPointer("/amount");
        System.out.println("Pointer /amount = " + amountPointer.getValue(original));

        // 2. RFC 6902 JSON Patch: verify state with test() before mutating
        JsonPatch patch = Json.createPatchBuilder()
                .test("/status", "PENDING")
                .replace("/status", "PAID")
                .replace("/amount", 42000)
                .build();
        JsonObject patched = patch.apply(original);

        // 3. RFC 7396 JSON Merge Patch: null deletes the target key
        JsonObject mergeDiff = Json.createObjectBuilder()
                .addNull("coupon")
                .add("memo", "fast-delivery")
                .build();
        JsonMergePatch mergePatch = Json.createMergePatch(mergeDiff);
        JsonObject merged = mergePatch.apply(patched).asJsonObject();

        // 4. Streaming API: extract a single key without rebuilding the tree
        try (JsonParser parser = Json.createParser(new StringReader(merged.toString()))) {
            while (parser.hasNext()) {
                JsonParser.Event event = parser.next();
                if (event == JsonParser.Event.KEY_NAME && "status".equals(parser.getString())) {
                    parser.next();
                    System.out.println("Streamed status = " + parser.getString());
                }
            }
        }
    }
}
```

If a service exposes HTTP `PATCH` endpoints accepting `application/json-patch+json` or `application/merge-patch+json`, pulling in JSON-P locally often beats adding unmaintained third-party patch wrappers on top of Jackson.

## 3. JSR-367 JSON-B declarative binding and Eclipse Yasson internals

For typed DTOs, JSR-367 (Jakarta JSON-B 3.0) provides the binding layer. You build a `Jsonb` instance via `JsonbBuilder.create(JsonbConfig)` and convert objects with `toJson()` and `fromJson()`.

JSON-B follows convention over configuration and keeps its annotation surface small. `@JsonbProperty` renames a JSON field, `@JsonbTransient` excludes a field from both directions, and `@JsonbDateFormat` customizes `java.time` formatting and locale. Starting with JSON-B 3.0, the specification natively binds Java `record` canonical constructors and adds allowlist-based polymorphism through `@JsonbTypeInfo` and `@JsonbSubtype`.

When declarative annotations aren't enough for a value object or legacy wire format, JSON-B exposes two extension points:

- **`JsonbAdapter<Original, Adapted>`**: Maps a domain type to and from a simpler type (`String`, `JsonObject`, or an intermediate DTO) that JSON-B already knows how to bind. Most custom formatting belongs here.
- **`JsonbSerializer<T>` and `JsonbDeserializer<T>`**: Hand you direct access to the underlying JSON-P `JsonGenerator` and `JsonParser` so you can read and emit tokens manually.

Looking inside **Eclipse Yasson** explains why `Jsonb` lifecycle management matters in production. When `JsonbBuilder.create()` runs, Yasson initializes a `JsonbContext` backed by a `MappingContext`. The first time Yasson encounters a Java type, it inspects fields, accessors, `@JsonbCreator` constructors, and registered adapters via reflection, builds a `ClassModel`, and caches it in a concurrent map inside `MappingContext`. Subsequent calls reuse that cached model and delegate token streaming to Parsson.

That model-caching architecture is also why runtimes such as Quarkus (`quarkus-rest-jsonb`) can shift JSON-B metadata discovery to build time. Generating serializers and reflection metadata ahead of time shrinks GraalVM Native Image footprints and trims startup overhead compared to runtime reflection scans.

```java
// src/main/java/com/example/json/JsonbAdapterExample.java
package com.example.json;

import jakarta.json.bind.Jsonb;
import jakarta.json.bind.JsonbBuilder;
import jakarta.json.bind.JsonbConfig;
import jakarta.json.bind.adapter.JsonbAdapter;
import jakarta.json.bind.annotation.JsonbDateFormat;
import jakarta.json.bind.annotation.JsonbProperty;
import jakarta.json.bind.annotation.JsonbTransient;
import jakarta.json.bind.annotation.JsonbTypeAdapter;
import java.time.LocalDateTime;

public class JsonbAdapterExample {

    public record Money(long amount, String currency) {}

    public static class MoneyAdapter implements JsonbAdapter<Money, String> {
        @Override
        public String adaptToJson(Money money) {
            return money.amount() + " " + money.currency();
        }

        @Override
        public Money adaptFromJson(String value) {
            String[] parts = value.split(" ");
            return new Money(Long.parseLong(parts[0]), parts[1]);
        }
    }

    public record OrderDto(
            @JsonbProperty("order_id") String orderId,
            @JsonbTypeAdapter(MoneyAdapter.class) Money total,
            @JsonbDateFormat("yyyy-MM-dd'T'HH:mm:ss") LocalDateTime createdAt,
            @JsonbTransient String internalMemo
    ) {}

    public static void main(String[] args) throws Exception {
        JsonbConfig config = new JsonbConfig().withFormatting(true);
        // In production, share a singleton Jsonb bean instead of creating one per request.
        try (Jsonb jsonb = JsonbBuilder.create(config)) {
            OrderDto order = new OrderDto(
                    "ORD-100",
                    new Money(32000, "KRW"),
                    LocalDateTime.of(2026, 11, 18, 9, 0, 0),
                    "internal-only"
            );
            String json = jsonb.toJson(order);
            OrderDto restored = jsonb.fromJson(json, OrderDto.class);
            System.out.println("Restored = " + restored.orderId() + ", " + restored.total());
        }
    }
}
```

## 4. Jackson architecture and the shift from Jackson 2 to Jackson 3

Jackson became the de facto JSON library across the JVM for two practical reasons: timing and modularity. JSON-B didn't arrive until Java EE 8 in 2017, nearly a decade after Jackson had already become the default HTTP message converter in Spring MVC. On top of that head start, Jackson's three-module core (`jackson-core`, `jackson-annotations`, `jackson-databind`) supports pluggable data-format modules (YAML, CBOR, Smile, XML, Protobuf) and language modules (`jackson-module-kotlin`, `jackson-datatype-jsr310`) under one API.

Still, Jackson 2.x carried years of backward-compatibility baggage. First, `ObjectMapper` is **mutable**: callers can invoke `configure()` or `registerModule()` after initialization, which risks race conditions or silent format drift when a mapper is shared across threads. Second, a bare `new ObjectMapper()` lacks `java.time` support until you register `JavaTimeModule`, and its `WRITE_DATES_AS_TIMESTAMPS` flag defaults to `true`, turning a `LocalDateTime` into a numeric array like `[2026,11,18,9,0]`—a recurring surprise whenever you serialize the `java.time` types covered in [my note on JSR-310 java.time API and Clock testing](/en/posts/jsr-310-java-time-api-and-clock-testing/). Third, `JsonProcessingException` is a checked `IOException` subclass, forcing `try-catch` wrappers inside Java streams and lambdas.

**Jackson 3.0** cleans up those long-standing pain points, and Spring Framework 7 / Spring Boot 4 adopt Jackson 3 as their default JSON foundation. The centerpiece is an **immutable `JsonMapper.builder()` architecture** paired with a clean **package relocation to `tools.jackson.*`**.

| Aspect | Jackson 2.x (2.18 baseline) | Jackson 3.0 |
| :--- | :--- | :--- |
| **Core packages** | `com.fasterxml.jackson.core.*`, `databind.*` | `tools.jackson.core.*`, `databind.*` (`annotations` stays `com.fasterxml.jackson.annotation.*`) |
| **Mapper mutability** | Mutable after construction via `new ObjectMapper()` | **Immutable** via `JsonMapper.builder()...build()` |
| **Java baseline** | Java 8 | Java 17 |
| **`java.time` (JSR-310)** | Requires `jackson-datatype-jsr310` module | Built directly into `jackson-databind` |
| **Default date format** | Numeric timestamps/arrays (`WRITE_DATES_AS_TIMESTAMPS=true`) | ISO-8601 strings by default (`false`) |
| **Exception hierarchy** | Checked `JsonProcessingException` | Unchecked `JacksonException` (`RuntimeException`) |
| **Property ordering** | Mixed declaration / reflection order | Alphabetical sorting enabled by default (`SORT_PROPERTIES_ALPHABETICALLY`) |

Keeping `jackson-annotations` under `com.fasterxml.jackson.annotation.*` is a deliberate migration aid. Existing DTOs annotated with `@JsonProperty`, `@JsonIgnore`, and `@JsonFormat` keep working unchanged, and Jackson 2 and Jackson 3 can coexist on the same classpath while large codebases migrate incrementally.

When you need low-memory scanning rather than full object binding, Jackson's streaming layer (`JsonFactory` and `JsonParser`) gives you the same constant-memory control as JSON-P:

```java
// src/main/java/com/example/json/JacksonCoreAndMapperExample.java
package com.example.json;

import com.fasterxml.jackson.core.JsonFactory;
import com.fasterxml.jackson.core.JsonParser;
import com.fasterxml.jackson.core.JsonToken;
import com.fasterxml.jackson.databind.SerializationFeature;
import com.fasterxml.jackson.databind.json.JsonMapper;
import com.fasterxml.jackson.datatype.jsr310.JavaTimeModule;
import java.io.IOException;

public class JacksonCoreAndMapperExample {

    public static void main(String[] args) throws IOException {
        // Even on Jackson 2.18, prefer JsonMapper.builder() for clean immutable-style setup.
        // On Jackson 3.0, this moves to tools.jackson.databind.json.JsonMapper with
        // java.time and ISO-8601 enabled out of the box.
        JsonMapper mapper = JsonMapper.builder()
                .addModule(new JavaTimeModule())
                .disable(SerializationFeature.WRITE_DATES_AS_TIMESTAMPS)
                .build();

        String largePayload = """
                [{"id":"ORD-1","amount":15000},{"id":"ORD-2","amount":32000}]
                """;

        // Stream an array to sum amounts without loading every element into a List<OrderDto>
        JsonFactory factory = mapper.getFactory();
        long totalAmount = 0L;
        try (JsonParser parser = factory.createParser(largePayload)) {
            if (parser.nextToken() == JsonToken.START_ARRAY) {
                while (parser.nextToken() != JsonToken.END_ARRAY) {
                    while (parser.nextToken() != JsonToken.END_OBJECT) {
                        String fieldName = parser.currentName();
                        if ("amount".equals(fieldName)) {
                            parser.nextToken();
                            totalAmount += parser.getLongValue();
                        }
                    }
                }
            }
        }
        System.out.println("Streamed total = " + totalAmount);
    }
}
```

## 5. Polymorphic deserialization security and Kotlin or Record support

Two practical concerns decide most production migrations between Jakarta JSON-B and Jackson: **polymorphic deserialization security** and **ergonomics for Kotlin `data class` and Java `record` types**.

**Defending against `DefaultTyping` RCE**: When an API deserializes an interface or abstract base class (`PaymentMethod`, `DomainEvent`), the mapper needs type metadata to instantiate the right concrete class. In Jackson 2, enabling global `enableDefaultTyping()` (now deprecated) or calling `activateDefaultTyping()` with `LaissezFaireSubTypeValidator` allows incoming JSON to embed arbitrary class names. If an attacker supplies a gadget class present on your classpath, Jackson invokes its constructor or setters during deserialization, opening a Remote Code Execution (RCE) path—the exact root cause behind the CVE-2017-7525 vulnerability family.

Safe polymorphic deserialization follows two rules. First, avoid global default typing on untrusted input and declare an **explicit allowlist** with `@JsonTypeInfo`, `@JsonSubTypes`, and a Java or Kotlin `sealed interface`. Second, if an internal Redis cache serializer genuinely needs `activateDefaultTyping()` for generic wrappers, lock it down with `BasicPolymorphicTypeValidator` so only specific base and subtype package prefixes are accepted.

```java
// src/main/java/com/example/json/SafePolymorphismExample.java
package com.example.json;

import com.fasterxml.jackson.annotation.JsonSubTypes;
import com.fasterxml.jackson.annotation.JsonTypeInfo;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.json.JsonMapper;
import com.fasterxml.jackson.databind.jsontype.BasicPolymorphicTypeValidator;
import com.fasterxml.jackson.databind.jsontype.PolymorphicTypeValidator;

public class SafePolymorphismExample {

    // 1. Recommended: sealed interface + explicit subtype allowlist
    @JsonTypeInfo(use = JsonTypeInfo.Id.NAME, property = "type")
    @JsonSubTypes({
            @JsonSubTypes.Type(value = CardPayment.class, name = "CARD"),
            @JsonSubTypes.Type(value = BankTransfer.class, name = "BANK")
    })
    public sealed interface PaymentMethod permits CardPayment, BankTransfer {}

    public record CardPayment(String maskedNumber) implements PaymentMethod {}
    public record BankTransfer(String bankCode) implements PaymentMethod {}

    // 2. For internal caches that require DefaultTyping, restrict packages strictly
    public static ObjectMapper createRestrictedCacheMapper() {
        PolymorphicTypeValidator ptv = BasicPolymorphicTypeValidator.builder()
                .allowIfBaseType("com.example.cache.")
                .allowIfSubType("com.example.domain.")
                .allowIfSubType("java.util.")
                .build();

        return JsonMapper.builder()
                .activateDefaultTyping(ptv, ObjectMapper.DefaultTyping.NON_FINAL)
                .build();
    }
}
```

Jakarta JSON-B 3.0's `@JsonbTypeInfo` and `@JsonbSubtype` intentionally omit global arbitrary-class typing and only allow explicit subtype mappings. That keeps the attack surface smaller out of the box, though JSON-B lacks Jackson's `MixIn` annotations and `@JsonView` projections for adapting third-party classes you don't own.

**Kotlin `data class` vs. Java `record` support**: Both JSON-B 3.0 and Jackson (2.12+ and 3.0) bind Java `record` canonical constructors cleanly without extra annotations. The gap opens sharply with **Kotlin `data class`** types. JSON-B relies on a public no-argument constructor and getter/setter conventions by default. Hand it a Kotlin `data class` or an immutable Java class without a default constructor, and deserialization fails immediately:

```text
jakarta.json.bind.JsonbException: Can't create instance of a class: class com.example.Order, No default constructor found.
```

Fixing that in JSON-B forces you to annotate the primary constructor with `@JsonbCreator` and repeat `@JsonbProperty` on every parameter—or enable Kotlin's `no-arg` compiler plugin. Jackson solves this cleanly through **`jackson-module-kotlin`**, which inspects Kotlin metadata (`kotlin-reflect`) to bind primary constructors, enforce non-null constraints, and respect default parameter values when optional fields are absent from the JSON payload. For Kotlin backend teams, that difference alone usually rules out JSON-B.

## 6. Large-payload memory trade-offs and selection matrix

In high-throughput services, JSON bottlenecks rarely show up first as raw CPU time; they surface as **heap allocation spikes and GC pauses**. Consider a batch job or webhook consumer ingesting a 100 MB JSON array:

- **Object Model (`JsonObject` / Jackson `JsonNode`)**: Materializes every object and array as heap nodes backed by maps and lists. Heap usage routinely reaches three to five times the UTF-8 payload size, so a few concurrent requests can push objects into Old Generation and trigger `OutOfMemoryError`.
- **Databind (`Jsonb` / Jackson `ObjectMapper`)**: Skips the intermediate tree and binds tokens straight into domain objects, trimming overhead compared to DOM trees. Still, deserializing a giant top-level `List<OrderDto>` keeps every DTO alive on the heap at once.
- **Streaming API (JSON-P `JsonParser` / Jackson `JsonParser`)**: Holds only a small read buffer (typically a few kilobytes) and emits tokens one at a time, keeping heap usage nearly constant whether the input is 10 MB or 2 GB. In practice, a **hybrid streaming pattern** works best: iterate the outer JSON array with Jackson's `JsonParser` and call `mapper.readValue(parser, OrderDto.class)` one element at a time, letting each DTO become eligible for GC immediately after processing.

Use the matrix below to match the JSON layer to payload size, language, and runtime:

| Option | Memory model | Payload sweet spot | Schema flexibility | Kotlin & Record support | Best-fit ecosystem & use case |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **JSON-P Object Model** | Full immutable tree | Small–medium (up to a few MB) | High (dynamic lookup) | N/A (tree API) | RFC 6901/6902/7396 patches, dynamic config merging |
| **JSON-P Streaming** | Constant memory (pull) | Large (tens of MB to GB) | High (token level) | N/A | Jakarta-only runtimes filtering large streams |
| **JSON-B (Yasson)** | Object binding (2-tier SPI) | Small–medium DTOs | Low (fixed schema) | Record in 3.0 / manual Kotlin | Jakarta EE, MicroProfile, Quarkus Native Image |
| **Jackson Databind** | Object binding (direct tokens) | Small–medium DTOs | Medium (mix with `JsonNode`) | Record + `jackson-module-kotlin` | Spring Boot 3/4, Kotlin services, multi-format (YAML/CBOR) |
| **Jackson Streaming** | Constant memory (pull/push) | Large (tens of MB to GB) | High (hybrid element bind) | Combines with element binding | Large batch export/import, high-volume log pipelines |

**When not to use each option**: Don't swap out Jackson for JSON-B in a Spring Boot or Kotlin project just because JSON-B is a Jakarta specification. You'd give up Spring MVC's auto-configured message converters (covered in [my comparison of Jakarta REST (JAX-RS) and Spring MVC](/en/posts/jsr-370-jakarta-rest-jax-rs-vs-spring-mvc/)), `@JsonView`, `MixIn`, and `jackson-module-kotlin` for no practical gain. Don't load multi-ten-megabyte payloads into `JsonObject`, `JsonNode`, or a full `List<T>`—what passes in a single-threaded unit test will OOM under production concurrency; switch to streaming or newline-delimited JSON (NDJSON). And never enable Jackson's global `DefaultTyping` on untrusted client input, regardless of how convenient generic deserialization looks.

## 7. Production pitfalls and pre-deployment checklist

Even after picking the right library, four operational traps account for most JSON bugs I see in production services.

**1. Creating `Jsonb` or `ObjectMapper` per request**: `Jsonb` implements `AutoCloseable` and maintains internal `MappingContext` metadata caches and buffer pools. Calling `JsonbBuilder.create()` inside a controller method and forgetting to close it wastes CPU re-analyzing reflection metadata and leaks resources. Both `Jsonb` and a configured Jackson `ObjectMapper` / `JsonMapper` are **thread-safe**; register them as application-scoped singletons and close `Jsonb` on shutdown.

**2. Date format drift between auto-configured and manually constructed mappers**: JSON-B serializes `java.time` types as ISO-8601 strings by default. In Jackson 2.x, Spring Boot's auto-configured bean disables timestamp arrays for you, but any test or utility helper that calls `new ObjectMapper()` directly will either fail with `InvalidDefinitionException` (missing `JavaTimeModule`) or silently emit `[2026,11,18,9,0]` arrays.

> On Jackson 2.x, centralize manual mapper creation behind a factory using `JsonMapper.builder().addModule(new JavaTimeModule()).disable(SerializationFeature.WRITE_DATES_AS_TIMESTAMPS).build()`. Upgrading to Jackson 3.0 makes `java.time` and ISO-8601 strings the default behavior.
{: .prompt-warning }

**3. `null` ambiguity with RFC 7396 Merge Patch in partial updates**: If a `PATCH` endpoint must tell the difference between "leave this field alone" (key omitted) and "clear this field to `null`", JSON Merge Patch deletes keys on `null` and standard DTO binding collapses both states to Java `null`. Use RFC 6902 JSON Patch for explicit mutations, or wrap patchable DTO fields in a three-state holder (`Optional` or a custom `JsonNullable` wrapper).

**4. Unknown properties during rolling deployments**: When a producer deploys a new response field before consumers upgrade, Jackson 2's raw default (`FAIL_ON_UNKNOWN_PROPERTIES = true`) breaks deserialization on the first unknown key (Spring Boot's auto-configuration and Jackson 3 default this to `false` for safer evolution). JSON-B ignores unknown properties by default. Document your strictness policy explicitly for internal vs. public APIs and verify both directions with contract fixtures.

Run through these five checks before shipping JSON changes to production:

- Are `Jsonb` and `ObjectMapper` / `JsonMapper` shared as thread-safe singletons rather than constructed per request?
- Do payloads above a few tens of megabytes use `JsonParser` streaming or hybrid element-by-element binding instead of loading full trees or lists?
- Have you banned global `DefaultTyping` on untrusted payloads in favor of `sealed` hierarchies with explicit allowlists (or a strict `PolymorphicTypeValidator`)?
- Do `LocalDateTime`, `Instant`, and `BigDecimal` formats match across Spring Boot beans, standalone utilities, and unit tests?
- Does your choice between Jakarta JSON-B/JSON-P and Jackson align with your runtime (Spring Boot + Kotlin vs. Jakarta EE / Quarkus) and your Jackson 3 upgrade path?

### References

{% linkpreview "https://jakarta.ee/specifications/jsonb/3.0/" %}

{% linkpreview "https://jakarta.ee/specifications/jsonp/2.1/" %}

{% linkpreview "https://github.com/FasterXML/jackson-databind" %}

{% linkpreview "https://datatracker.ietf.org/doc/html/rfc6902" %}
