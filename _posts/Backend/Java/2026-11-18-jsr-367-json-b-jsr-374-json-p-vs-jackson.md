---
title: "JSR-374 JSON-P와 JSR-367 JSON-B 표준 구조 및 Jackson 비교"
description: "JSR-374 JSON-P의 스트리밍·RFC 패치와 JSR-367 JSON-B의 SPI 구조를 분석하고, Jackson 3 전환과 다형성 보안·대용량 처리 선택 기준을 비교합니다."
date: 2026-11-18 09:00:00 +0900
tags: [java, jsr, jakarta-ee, json, parsing]
alt_url: /en/posts/jsr-367-json-b-jsr-374-json-p-vs-jackson/
mermaid: true
---

> 자바 공식 JSON 표준인 JSR-374(JSON-P)와 JSR-367(JSON-B)의 2단 SPI 계층을 분석하고, Jackson 2→3 전환·다형성 보안·대용량 처리 기준까지 비교합니다.

> 본 문서는 **Java 21**, **Jakarta JSON-B 3.0**(Eclipse Yasson 3.0.4), **Jakarta JSON-P 2.1**(Eclipse Parsson 1.1.7), **Jackson 2.18** 및 **Jackson 3.0** 스펙을 기준으로 작성되었습니다.
{: .prompt-info }

## 1. 자바 JSON 표준이 JSON-P와 JSON-B로 이원화된 배경과 2단 SPI 구조

자바 백엔드에서 JSON 처리를 논할 때 대부분 Jackson의 `ObjectMapper`를 먼저 떠올립니다. 반면 Jakarta EE(구 Java EE) 공식 표준은 역할을 두 계층으로 분리했습니다. 저수준 파싱과 문서 조작을 맡는 **JSR-374(Jakarta JSON Processing, JSON-P)**와 객체 바인딩을 맡는 **JSR-367(Jakarta JSON Binding, JSON-B)**입니다.

이 이원화는 과거 XML 표준인 JAXP(파싱)와 JAXB(객체 바인딩)의 설계를 계승한 결과입니다. 실무 JSON 작업은 고정 DTO 없이 동적 문서를 탐색하거나 대용량 스트림을 스캔하는 저수준 영역과, REST DTO·`record`를 JSON과 매핑하는 선언적 바인딩 영역으로 나뉩니다. 두 스펙을 분리해야 스트리밍 전용 서비스가 리플렉션 바인딩 메타데이터를 끌어안지 않고, 바인딩 엔진과 파서 구현체도 독립적으로 교체할 수 있습니다.

런타임에서는 **2단 SPI(Service Provider Interface)**로 연결됩니다. `JsonbBuilder.create()`를 호출하면 `ServiceLoader`가 `jakarta.json.bind.spi.JsonbProvider` 구현체(**Eclipse Yasson**)를 로드합니다. Yasson은 클래스의 필드·어노테이션·어댑터 메타데이터를 분석해 캐싱하되, 실제 UTF-8 토큰 입출력은 하위 JSON-P API에 위임합니다. JSON-P는 다시 `jakarta.json.spi.JsonProvider` SPI로 **Eclipse Parsson**을 찾아 스트림을 처리합니다. Jackson의 `jackson-core`와 `jackson-databind` 분리와 닮았지만, Jakarta는 API와 구현체 사이에 공식 SPI 경계를 두어 컨테이너 환경의 이식성을 우선합니다.

```mermaid
flowchart TD
    App["Application Code"] -->|"POJO / Record 바인딩"| JSONB["JSR-367: JSON-B API"]
    App -->|"트리 / 스트리밍 / RFC 패치"| JSONP["JSR-374: JSON-P API"]
    JSONB -->|"SPI (JsonbProvider)"| Yasson["Eclipse Yasson (RI)"]
    Yasson -->|"토큰 입출력 위임"| JSONP
    JSONP -->|"SPI (JsonProvider)"| Parsson["Eclipse Parsson (RI)"]
    Parsson -->|"UTF-8 바이트·토큰 스트림"| IO["JSON Stream / Reader"]
```

## 2. JSR-374 JSON-P 불변 객체 모델, 스트리밍 API, RFC 표준 패치

JSR-374(Jakarta JSON-P 2.1)는 두 가지 메모리 모델과 세 가지 IETF RFC 문서 조작 표준을 API에 내장합니다.

**불변 객체 모델(Object Model)**은 문서를 `JsonObject`·`JsonArray` 트리로 적재합니다. 완전 불변이라 멀티스레드에서 방어적 복사 없이 공유할 수 있지만, 원본 UTF-8 크기 대비 3~5배 힙을 점유합니다. **스트리밍 API**는 `JsonParser`(Pull)와 `JsonGenerator`(Push)로 토큰 이벤트를 순차 처리해 수백 MB 파일에서도 힙 사용량이 일정합니다.

JSON-P는 별도 서드파티 없이 세 가지 IETF RFC를 기본 제공합니다.

- **RFC 6901 JSON Pointer**: `/items/0/price` 경로로 중첩 값을 조회하거나 불변 트리의 일부만 교체합니다.
- **RFC 6902 JSON Patch**: `add`·`remove`·`replace`·`move`·`copy`·`test` 연산 배열을 적용합니다. `test`로 낙관적 동시성을 검증하고 `Json.createDiff()`로 차이를 계산합니다.
- **RFC 7396 JSON Merge Patch**: 변경 필드만 병합합니다. 간결하지만 `null`을 **키 삭제**로 해석하므로 명시적 `null` 저장이 필요한 API에는 부적합합니다.

```kotlin
// build.gradle.kts
dependencies {
    implementation("jakarta.json.bind:jakarta.json.bind-api:3.0.1")
    runtimeOnly("org.eclipse:yasson:3.0.4")
    implementation("jakarta.json:jakarta.json-api:2.1.3")
    runtimeOnly("org.eclipse.parsson:parsson:1.1.7")
}
```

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

        // 1. RFC 6901 JSON Pointer 조회
        JsonPointer amountPointer = Json.createPointer("/amount");
        System.out.println("Pointer /amount = " + amountPointer.getValue(original));

        // 2. RFC 6902 JSON Patch: 상태 검증(test) 후 변경(replace)
        JsonPatch patch = Json.createPatchBuilder()
                .test("/status", "PENDING")
                .replace("/status", "PAID")
                .replace("/amount", 42000)
                .build();
        JsonObject patched = patch.apply(original);

        // 3. RFC 7396 JSON Merge Patch: null 값은 해당 키 삭제로 동작
        JsonObject mergeDiff = Json.createObjectBuilder()
                .addNull("coupon")
                .add("memo", "fast-delivery")
                .build();
        JsonMergePatch mergePatch = Json.createMergePatch(mergeDiff);
        JsonObject merged = mergePatch.apply(patched).asJsonObject();

        // 4. Streaming API: 전체 트리를 재구성하지 않고 특정 키만 추출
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

HTTP `PATCH`에서 `application/json-patch+json`이나 `merge-patch+json`을 규격대로 처리할 때 JSON-P 국소 도입이 유용합니다.

## 3. JSR-367 JSON-B 선언적 바인딩과 Eclipse Yasson 내부 동작

정형 DTO 바인딩은 JSR-367(Jakarta JSON-B 3.0)이 담당합니다. `JsonbBuilder.create(JsonbConfig)`로 `Jsonb` 인스턴스를 생성하고 `toJson()`·`fromJson()`을 호출합니다.

JSON-B는 관례 기반 바인딩에 핵심 어노테이션을 더합니다. `@JsonbProperty`는 키 이름 매핑, `@JsonbTransient`는 필드 제외, `@JsonbDateFormat`은 `java.time` 포맷을 담당하며, 3.0부터 Java `record`와 `@JsonbTypeInfo`·`@JsonbSubtype` 다형성을 지원합니다. 커스텀 변환은 단순 타입으로 바꾸는 **`JsonbAdapter<Original, Adapted>`**를 우선 쓰고, 토큰 단위 제어가 필요할 때만 `JsonbSerializer`/`JsonbDeserializer`를 구현합니다.

참조 구현체 **Eclipse Yasson**은 `JsonbBuilder.create()` 시 `JsonbContext`와 `MappingContext`를 초기화합니다. 처음 만나는 클래스는 리플렉션으로 `ClassModel`을 생성해 동시성 맵에 캐싱하고, 실제 토큰 I/O는 Parsson의 `JsonGenerator`/`JsonParser`에 위임합니다. Quarkus(`quarkus-rest-jsonb`)는 이 메타데이터 생성을 빌드 타임으로 앞당겨 GraalVM Native Image의 기동 시간과 힙을 줄입니다.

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
        // 운영 코드에서는 싱글톤 빈으로 공유하고 종료 시 close()를 호출합니다.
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

## 4. Jackson 아키텍처와 Jackson 2에서 Jackson 3 불변 빌더로의 전환

Jackson이 사실상 표준이 된 이유는 타이밍과 모듈 생태계입니다. JSON-B(2017년) 등장 전 이미 Spring MVC 기본 엔진으로 자리 잡았고, `jackson-core`·`annotations`·`databind` 위에 YAML·CBOR·XML·Protobuf 및 Kotlin 모듈을 확장했습니다.

다만 Jackson 2.x `ObjectMapper`는 생성 후에도 `configure()`·`registerModule()`로 변경되는 **가변 객체**라 스레드 안전성 위험이 있습니다. 또한 순수 `new ObjectMapper()`는 `JavaTimeModule`이 빠져 있고 `WRITE_DATES_AS_TIMESTAMPS=true`여서 `LocalDateTime`이 `[2026,11,18,9,0]` 배열로 출력됩니다([JSR-310 java.time API와 테스트 시간 제어](/posts/jsr-310-java-time-api-and-clock-testing/) 참고). 체크 예외 `JsonProcessingException`도 람다에서 번거롭습니다.

**Jackson 3.0**(Spring Boot 4 기본 채택)은 이를 **불변 빌더(`JsonMapper.builder()`)**와 **`tools.jackson.*` 패키지 전환**으로 해결했습니다.

| 비교 항목 | Jackson 2.x (2.18 기준) | Jackson 3.0 |
| :--- | :--- | :--- |
| **핵심 패키지** | `com.fasterxml.jackson.core.*`, `databind.*` | `tools.jackson.*` (`annotation`은 `com.fasterxml.jackson.annotation.*` 유지) |
| **Mapper 가변성** | `new ObjectMapper()` 후 런타임 변경 가능 | `JsonMapper.builder()...build()` 기반 **완전 불변** |
| **최소 Java 버전** | Java 8 | Java 17 |
| **`java.time` 지원** | `jackson-datatype-jsr310` 별도 등록 | `jackson-databind` 기본 내장 |
| **날짜 기본 출력** | 타임스탬프 숫자/배열(`true`) | ISO-8601 문자열 기본(`false`) |
| **예외 모델** | 체크 예외 (`JsonProcessingException`) | 언체크 예외 (`JacksonException`) |

`jackson-annotations` 패키지를 유지한 덕분에 기존 DTO 어노테이션을 바꾸지 않고도 Jackson 2와 3을 클래스패스에 공존시키며 점진적으로 전환할 수 있습니다. 대용량 페이로드에서는 Jackson 역시 `JsonFactory`와 `JsonParser`로 저메모리 스트리밍을 지원합니다.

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
        // Jackson 2.18에서도 JsonMapper.builder() 패턴을 권장합니다.
        // Jackson 3.0에서는 tools.jackson.databind.json.JsonMapper로 이동하고
        // java.time과 ISO-8601 출력이 기본값이 됩니다.
        JsonMapper mapper = JsonMapper.builder()
                .addModule(new JavaTimeModule())
                .disable(SerializationFeature.WRITE_DATES_AS_TIMESTAMPS)
                .build();

        String largePayload = """
                [{"id":"ORD-1","amount":15000},{"id":"ORD-2","amount":32000}]
                """;

        // 대용량 배열을 DTO 리스트로 전부 적재하지 않고 스트리밍으로 합계만 계산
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

## 5. 다형성 역직렬화 보안과 Kotlin·Java Record 지원 격차

실무에서 JSON 라이브러리 교체나 보안 감사 시 가장 큰 분기점은 **다형성 역직렬화 보안**과 **Kotlin `data class`·Java `record` 지원**입니다.

**다형성 역직렬화와 `DefaultTyping` RCE 방어**: 추상 타입 역직렬화 시 Jackson 2의 `enableDefaultTyping()`(Deprecated)이나 검증 없는 `LaissezFaireSubTypeValidator`를 쓰면 외부 JSON에 임의의 클래스명을 주입할 수 있습니다. 공격자가 클래스패스의 가젯 클래스를 지정하면 역직렬화 중 RCE(CVE-2017-7525 계열)가 발생합니다.

안전한 다형성 처리는 전역 `DefaultTyping`을 끄고 **`@JsonTypeInfo` + `@JsonSubTypes` 명시적 Allowlist**와 `sealed interface`를 조합하는 것입니다. 내부 Redis 캐시처럼 `activateDefaultTyping()`이 불가피하면 `BasicPolymorphicTypeValidator`로 허용 패키지를 좁게 제한합니다.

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

    // 1. 권장 방식: sealed interface + 명시적 서브타입 Allowlist
    @JsonTypeInfo(use = JsonTypeInfo.Id.NAME, property = "type")
    @JsonSubTypes({
            @JsonSubTypes.Type(value = CardPayment.class, name = "CARD"),
            @JsonSubTypes.Type(value = BankTransfer.class, name = "BANK")
    })
    public sealed interface PaymentMethod permits CardPayment, BankTransfer {}

    public record CardPayment(String maskedNumber) implements PaymentMethod {}
    public record BankTransfer(String bankCode) implements PaymentMethod {}

    // 2. 내부 캐시용 DefaultTyping이 불가피할 때는 허용 패키지를 엄격히 제한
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

JSON-B 3.0의 `@JsonbTypeInfo`·`@JsonbSubtype`은 전역 타이핑이 없어 안전하지만 `MixIn`이나 `@JsonView` 확장은 부족합니다.

**Kotlin `data class`와 Java `record`**: Java `record`는 JSON-B 3.0과 Jackson 2.12+/3.0 모두 지원합니다. 반면 **Kotlin `data class`**는 기본 생성자가 없으면 JSON-B에서 아래 예외가 발생합니다.

```text
jakarta.json.bind.JsonbException: Can't create instance of a class: class com.example.Order, No default constructor found.
```

JSON-B에서는 주 생성자에 `@JsonbCreator`, 모든 파라미터에 `@JsonbProperty`를 붙이거나 `no-arg` 컴파일러 플러그인이 필요합니다. 반면 Jackson은 공식 **`jackson-module-kotlin`**으로 주 생성자, non-null 제약, 기본 파라미터 값까지 자연스럽게 처리합니다.

## 6. 대용량 페이로드 메모리·성능과 생태계별 선택 기준표

대용량 JSON 처리의 병목은 CPU보다 **힙 메모리 할당과 GC 정지**에서 먼저 나타납니다. 100MB 배열을 처리할 때 각 모델의 동작은 뚜렷이 다릅니다.

- **Object Model (`JsonObject` / `JsonNode`)**: 문서 전체를 트리로 적재해 UTF-8 대비 3~5배 힙을 쓰며 동시 요청 시 OOM 위험이 큽니다.
- **Databind (`Jsonb` / `ObjectMapper`)**: 트리 노드를 건너뛰지만, 거대한 `List<OrderDto>`라면 결국 모든 DTO가 힙에 상주합니다.
- **Streaming API (JSON-P / Jackson `JsonParser`)**: 수 KB 버퍼로 토큰을 순차 소비해 힙이 일정합니다. 바깥 배열은 `JsonParser`로 순회하고 요소 하나씩만 `mapper.readValue(parser, OrderDto.class)`로 바인딩하는 **하이브리드 패턴**이 실용적입니다.

| 선택 대상 | 메모리 모델 | 권장 페이로드 | 스키마 유연성 | Kotlin·Record 지원 | 적합 생태계·시나리오 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **JSON-P Object Model** | 전체 트리 (불변) | 소~중형 (~수 MB) | 높음 (동적 탐색) | N/A | RFC 6901/6902/7396 패치, 동적 설정 병합 |
| **JSON-P Streaming** | 상수 메모리 (Pull) | 대용량 (수십 MB~GB) | 높음 (토큰 단위) | N/A | Jakarta 표준 전용 대용량 스트림 필터링 |
| **JSON-B (Yasson)** | 객체 바인딩 (2단 SPI) | 소~중형 DTO | 낮음 (고정 스키마) | Record 3.0 / Kotlin 수동 | Jakarta EE·MicroProfile, Quarkus Native Image |
| **Jackson Databind** | 객체 바인딩 | 소~중형 DTO | 중간 (`JsonNode` 혼용) | Record + `jackson-module-kotlin` | Spring Boot 3/4, Kotlin 백엔드, 다중 포맷 |
| **Jackson Streaming** | 상수 메모리 | 대용량 (수십 MB~GB) | 높음 (하이브리드) | 요소 단위 바인딩 결합 | 대용량 배치 Export/Import, 로그 파이프라인 |

**언제 쓰지 말아야 하는가**: Spring Boot나 Kotlin 환경에서 "공식 표준"이라는 이유만으로 Jackson을 JSON-B로 바꾸면 Spring MVC 자동 구성([JSR-370 Jakarta REST와 Spring MVC 비교](/posts/jsr-370-jakarta-rest-jax-rs-vs-spring-mvc/) 참고), `@JsonView`, `MixIn`, `jackson-module-kotlin`의 이점을 잃습니다. 수십 MB 이상 페이로드에 `JsonObject`·`JsonNode`나 전체 `List<T>` 바인딩을 쓰면 운영 환경에서 OOM이 나므로 스트리밍이나 NDJSON을 써야 합니다. 신뢰할 수 없는 입력에 전역 `DefaultTyping`을 켜는 구성도 금지입니다.

## 7. 실무 운영 함정과 적용 전 체크리스트

라이브러리를 선택한 뒤에도 운영 환경에서는 라이프사이클과 기본값 차이로 장애가 자주 발생합니다.

**1. `Jsonb`·`ObjectMapper` 매 요청 생성 금지**: `Jsonb`는 `AutoCloseable`이며 내부 `MappingContext` 캐시와 버퍼 풀을 유지합니다. 매 요청 생성하면 리플렉션 비용과 리소스 누수가 누적되므로 싱글톤 빈으로 공유하고 종료 시 `close()`를 호출합니다.

**2. 수동 `ObjectMapper`와 자동 구성 간 날짜 불일치**: JSON-B는 `java.time`을 ISO-8601로 기본 출력하지만, Jackson 2.x의 `new ObjectMapper()`는 `JavaTimeModule` 누락이나 `WRITE_DATES_AS_TIMESTAMPS=true`로 인해 숫자 배열이 출력됩니다.

> Jackson 2.x 수동 매퍼는 `JsonMapper.builder().addModule(new JavaTimeModule()).disable(SerializationFeature.WRITE_DATES_AS_TIMESTAMPS).build()` 팩토리로 고정합니다. Jackson 3.0에서는 기본값입니다.
{: .prompt-warning }

**3. RFC 7396 Merge Patch의 `null` 모호성**: `PATCH` API에서 "미전달(유지)"과 "명시적 `null` 초기화"를 구분해야 한다면 Merge Patch 대신 RFC 6902 JSON Patch나 3상태 래퍼(`Optional` 등)를 씁니다.

**4. 롤링 배포 중 알 수 없는 필드**: Jackson 2 원시 기본값은 `FAIL_ON_UNKNOWN_PROPERTIES = true`입니다(Spring Boot 자동 구성·Jackson 3·JSON-B는 `false`/무시). API별 엄격도 정책을 명시하고 양방향 계약 테스트를 둡니다.

프로덕션 적용 전 아래 5가지를 점검합니다.

- `Jsonb` 또는 `ObjectMapper`/`JsonMapper`가 싱글톤으로 재사용되고 있는가?
- 수십 MB 이상 대용량 경로에 `JsonParser` 스트리밍 또는 요소 단위 하이브리드 바인딩을 적용했는가?
- 다형성 역직렬화에서 전역 `DefaultTyping`을 배제하고 `sealed` 계층 + 명시적 Allowlist를 강제했는가?
- `LocalDateTime`·`Instant`·`BigDecimal` 직렬화 포맷이 애플리케이션 빈과 테스트 매퍼 간에 일치하는가?
- 런타임(Spring Boot + Kotlin vs Jakarta EE/Quarkus)과 Jackson 3 전환 계획에 맞춰 표준 API와 Jackson의 경계를 정했는가?

### 참고 자료

{% linkpreview "https://jakarta.ee/specifications/jsonb/3.0/" %}

{% linkpreview "https://jakarta.ee/specifications/jsonp/2.1/" %}

{% linkpreview "https://github.com/FasterXML/jackson-databind" %}

{% linkpreview "https://datatracker.ietf.org/doc/html/rfc6902" %}
