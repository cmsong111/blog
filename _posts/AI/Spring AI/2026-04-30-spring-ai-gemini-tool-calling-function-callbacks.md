---
title: "@Tool 어노테이션 기반 Function Calling과 외부 API 연동"
description: "Spring AI 2.0.1 @Tool 어노테이션으로 스프링 빈을 Gemini Function Calling에 연동하고, 커스텀 ToolExecutionExceptionProcessor로 예외 파싱 버그를 해결합니다."
date: 2026-04-30 12:00:00 +0900
tags: [spring-ai, gemini, tool-calling, json-schema, rest-api]
alt_url: /en/posts/spring-ai-gemini-tool-calling-function-callbacks/
mermaid: true
image:
  path: /assets/images/2026-04-30/tool-calling-test-pass.png
  alt: Spring AI Gemini Tool Calling 단위 및 통합 테스트 통과 콘솔
---

> LLM은 자체 학습 시점 이후의 최신 정보나 사내 데이터베이스(주문, 배송, 재고)에 직접 접근할 수 없습니다. Spring AI 2.0.1은 스프링 빈 메서드에 `@Tool` 어노테이션을 붙이는 것만으로 메서드 시그니처를 JSON Schema 도구 명세로 변환해 Gemini가 대화 도중 호출할 수 있게 연결합니다. 본 글에서는 주문 조회 도구와 호출 횟수 제한을 구성하고, Spring AI 2.0.1에서 도구 예외가 `Failed to parse JSON`으로 터지는 버그를 커스텀 `ToolExecutionExceptionProcessor`로 해결하는 과정을 정리합니다.

> 본 문서는 Spring Boot 4.1.1, Spring AI 2.0.1, Kotlin 2.3.21, `gemini-3.5-flash-lite` 환경을 기준으로 작성되었습니다.
{: .prompt-info }

---

## Tool Calling의 내부 동작 루프와 방식 선택 기준

`ChatClient`에 `@Tool` 빈을 넘기면 Spring AI의 `ToolCallingAdvisor`가 클라이언트, Gemini API, 스프링 빈 사이에서 다회전(Multi-turn) 루프를 자동으로 중계합니다(도구 호출 프로토콜의 내부 원리는 [LLM Tool Use와 Function Calling 메커니즘](/posts/llm-tool-use-and-function-calling-mechanisms/)에서 더 자세히 다뤘습니다).

클라이언트 입장에서는 `POST /api/tools/chat` 요청을 단 한 번 보내지만, 서버 내부에서는 다음 순서로 2회의 LLM 왕복 통신이 투명하게 일어납니다. 1차 호출에서 Gemini는 프롬프트와 JSON Schema 도구 명세를 보고 실시간 조회가 필요하다고 판단하면 자연어 답변 대신 `FunctionCall`을 반환합니다. `ToolCallingAdvisor`는 해당 메서드(`getOrderStatus("ORD-1002")`)를 리플렉션으로 실행해 반환 객체를 JSON으로 직렬화한 뒤 `FunctionResponse`로 2차 호출에 실어 보내고, Gemini가 최종 자연어 응답을 작성합니다.

```mermaid
flowchart TD
    Req["POST /api/tools/chat (ORD-1002 배송 상태)"] --> Turn1["1차 호출: 프롬프트 + @Tool JSON Schema"]
    Turn1 --> Call["Gemini FunctionCall (getOrderStatus)"]
    Call --> Exec["ToolCallingAdvisor가 OrderTools 빈 실행"]
    Exec --> Turn2["2차 호출: FunctionResponse JSON 전달"]
    Turn2 --> Final["Gemini 최종 자연어 답변 -> 200 OK"]
```

### `@Tool` 선언형 vs `FunctionCallback` 동적 등록 vs MCP 서버 비교

Spring AI에서 도구를 노출하는 방식은 크게 세 가지로 나뉘며, 도구의 생명주기와 공유 범위에 따라 선택 기준이 달라집니다.

| 등록 방식 | 정의 시점 | 적합한 상황 | 주의할 점 |
| :--- | :--- | :--- | :--- |
| `@Tool` 선언형 빈 | 컴파일·기동 시점 (정적) | 같은 JVM 내 DB 조회·사내 서비스 호출, 명확한 도메인 메서드 | 실행 시점에 도구 목록이나 스키마를 동적으로 생성하기 어려움 |
| `FunctionCallback` 동적 등록 | 런타임 (프로그래매틱) | 테넌트별 권한 분기, 외부 OpenAPI 스펙 기반 동적 도구 조립 | 선언형보다 보일러플레이트가 늘어나고 입력 스키마 관리 필요 |
| MCP 서버 (stdio / HTTP) | 별도 프로세스·원격 서비스 | 여러 팀·다중 에이전트가 공통 도구를 언어 무관하게 공유 | 단일 서비스 내 메서드 2~3개 노출에는 네트워크·운영 오버헤드 과다 |

**언제 도구 호출을 쓰지 말아야 하는가**: 환불 처리, 계정 삭제, 대량 데이터 변경 같은 파괴적 쓰기 작업을 사람 승인(Human-in-the-loop)이나 엄격한 권한 검증 없이 도구 루프에 바로 열면 프롬프트 인젝션 한 번으로 치명적인 사고가 납니다. 또한 어떤 쿼리를 실행할지 이미 결정된 정형 워크플로(예: 주문번호 입력 폼 조회)에 도구 호출을 붙이면, 일반 REST API 1회로 끝날 일을 LLM 왕복 2회로 늘려 지연과 비용만 키우게 됩니다.

---

## 프로젝트 설정 및 무한 루프 방어

본 실습 코드는 [spring-ai-examples (tool-calling)](https://github.com/cmsong111/spring-ai-examples/tree/master/tool-calling) 모듈을 기반으로 합니다.

### `build.gradle.kts`

```kotlin
plugins {
    kotlin("jvm") version "2.3.21"
    kotlin("plugin.spring") version "2.3.21"
    id("org.springframework.boot") version "4.1.1"
    id("io.spring.dependency-management") version "1.1.7"
}

dependencies {
    implementation("org.springframework.boot:spring-boot-starter-web")
    implementation("org.springframework.ai:spring-ai-starter-model-google-genai")
    implementation("tools.jackson.module:jackson-module-kotlin")

    testImplementation("org.springframework.boot:spring-boot-starter-test")
    testImplementation("org.jetbrains.kotlin:kotlin-test-junit5")
}
```

### `application.yaml` 설정

도구 호출이 실패하거나 모델이 인자를 잘못 생성했을 때 같은 도구를 무한히 재호출하지 않도록 단일 요청당 호출 횟수 상한과 오류 반환 정책을 반드시 설정합니다.

```yaml
server:
  port: 8088

spring:
  application:
    name: tool-calling
  ai:
    google:
      genai:
        api-key: ${SPRING_AI_GOOGLE_GENAI_API_KEY:demo-key}
        chat:
          model: gemini-3.5-flash-lite
    tools:
      # 도구 내부 예외 발생 시 프레임워크 에러로 터뜨리지 않고 모델에게 결과를 돌려줌
      throw-exception-on-error: false
      limits:
        # 단일 요청 내 동일 도구 최대 5회, 전체 도구 최대 10회로 제한
        max-calls-per-tool-default: 5
        max-total-tool-calls: 10
        on-limit-exceeded: return-error-response

logging:
  level:
    # 도구 호출 Advisor의 인자 및 결과 디버그 로그 활성화
    org.springframework.ai.model.tool: DEBUG
```

---

## `@Tool`과 `@ToolParam`을 활용한 비즈니스 도구 작성

`@Tool`과 `@ToolParam`의 `description`은 단순 주석이 아니라 모델이 **언제 이 메서드를 호출할지**와 **어떤 형식의 인자를 넘길지** 판단하는 프롬프트 계약입니다. 설명이 모호하거나 형식 예시가 빠지면 모델이 잘못된 인자를 넘기거나 도구 호출 자체를 건너뛰기 쉽습니다.

### `tools/OrderTools.kt`

```kotlin
package io.github.cmsong111.tool_calling.tools

import io.github.cmsong111.tool_calling.dto.DeliveryStatus
import io.github.cmsong111.tool_calling.dto.OrderStatus
import org.slf4j.LoggerFactory
import org.springframework.ai.tool.annotation.Tool
import org.springframework.ai.tool.annotation.ToolParam
import org.springframework.stereotype.Component
import java.time.LocalDate

@Component
class OrderTools {

    private val log = LoggerFactory.getLogger(javaClass)

    private val orders: Map<String, OrderStatus> = listOf(
        OrderStatus("ORD-1001", "김남주", "기계식 키보드", DeliveryStatus.DELIVERED, "CJ대한통운", "6894-1234-0001", LocalDate.of(2026, 10, 8)),
        OrderStatus("ORD-1002", "김남주", "27인치 모니터", DeliveryStatus.SHIPPED, "한진택배", "4021-5678-0002", LocalDate.of(2026, 10, 13)),
        OrderStatus("ORD-1003", "이영희", "무선 마우스", DeliveryStatus.PREPARING, null, null, LocalDate.of(2026, 10, 15)),
        OrderStatus("ORD-1004", "박철수", "USB-C 허브", DeliveryStatus.CANCELLED, null, null, null),
    ).associateBy { it.orderId }

    @Tool(description = "주문번호로 주문의 상품명, 배송 상태, 택배사, 운송장 번호, 도착 예정일을 조회합니다. 주문번호 형식은 'ORD-' 뒤에 숫자 4자리입니다.")
    fun getOrderStatus(
        @ToolParam(description = "조회할 주문번호 (예: ORD-1002)") orderId: String
    ): OrderStatus {
        log.info("[Tool] getOrderStatus(orderId={})", orderId)

        val normalized = orderId.trim().uppercase()
        require(ORDER_ID_PATTERN.matches(normalized)) {
            "주문번호 형식이 올바르지 않습니다: '$orderId'. 'ORD-' 뒤에 숫자 4자리 형식이어야 합니다 (예: ORD-1002)."
        }

        return orders[normalized] ?: throw OrderNotFoundException(normalized)
    }

    @Tool(description = "고객 이름으로 해당 고객의 전체 주문 목록을 조회합니다.")
    fun findOrdersByCustomer(
        @ToolParam(description = "고객 이름 (예: 김남주)") customerName: String
    ): List<OrderStatus> {
        log.info("[Tool] findOrdersByCustomer(customerName={})", customerName)
        require(customerName.isNotBlank()) { "고객 이름은 비어 있을 수 없습니다." }

        return orders.values.filter { it.customerName == customerName.trim() }
    }

    companion object {
        private val ORDER_ID_PATTERN = Regex("^ORD-\\d{4}$")
    }
}
```

`getOrderStatus` 내부에서 모델이 넘긴 문자열을 곧바로 신뢰하지 않고 공백 제거, 대문자 정규화, 정규식(`^ORD-\d{4}$`) 검증을 먼저 수행했습니다. LLM이 생성한 인자도 외부 사용자 입력과 동일하게 취급해 서버 측에서 형식과 접근 권한을 강제해야 합니다.

---

## Spring AI 2.0.1 함정: 도구 예외 문자열과 JSON 파싱 실패

통합 테스트에서 존재하지 않는 주문번호(`ORD-9999`)를 질의해 보면 `throw-exception-on-error: false`를 켜 두었음에도 전체 요청이 `500` 에러로 실패합니다.

> **Spring AI 2.0.1 `GoogleGenAiChatModel` 도구 예외 파싱 버그**:  
> `OrderTools`에서 `OrderNotFoundException`이 발생하면 Spring AI 기본 `DefaultToolExecutionExceptionProcessor`는 예외 메시지를 일반 텍스트 문자열(`"ORD-9999를 찾을 수 없습니다."`)로 돌려줍니다.  
> 하지만 Google GenAI SDK는 `FunctionResponse` 페이로드로 반드시 **JSON 객체(`Map`)**를 요구합니다. Spring AI 2.0.1의 `GoogleGenAiChatModel`은 도구 결과 문자열에 무조건 `JsonParser.fromJson`을 호출하므로, 일반 문자열이 들어오면 `org.springframework.ai.retry.NonTransientAiException: Failed to parse JSON`을 던지며 요청 전체가 중단됩니다.
{: .prompt-warning }

해결책은 간단합니다. 도구 실행 예외를 항상 유효한 JSON 객체(`{"error": "..."}`)로 감싸 반환하는 커스텀 `ToolExecutionExceptionProcessor` 빈을 등록하면 됩니다.

### `ToolCallingApplication.kt` 설정 빈

```kotlin
@SpringBootApplication
class ToolCallingApplication {

    @Bean
    fun chatClient(builder: ChatClient.Builder): ChatClient {
        return builder
            .defaultSystem(
                """
                당신은 온라인 쇼핑몰의 고객 지원 AI 어시스턴트입니다.
                주문, 배송, 날씨 등 실시간 정보가 필요한 질문은 반드시 제공된 도구를 호출해 확인한 뒤 답변하세요.
                도구가 오류를 반환하면 그 내용을 사용자에게 정중하게 설명하고, 추측으로 정보를 만들어내지 마세요.
                """.trimIndent()
            )
            .build()
    }

    /**
     * GoogleGenAiChatModel의 Failed to parse JSON 에러 방지를 위한 커스텀 예외 처리기 빈
     */
    @Bean
    fun toolExecutionExceptionProcessor(): ToolExecutionExceptionProcessor {
        return ToolExecutionExceptionProcessor { exception ->
            JsonParser.toJson(mapOf("error" to exception.message))
        }
    }
}
```

![예외 처리 JSON 래핑 트러블슈팅 비교 로그](/assets/images/2026-04-30/tool-calling-exception-json-handling.png)
_그림 1. 기본 `DefaultToolExecutionExceptionProcessor` 파싱 실패 에러와 커스텀 JSON 처리기 적용 후 정상 복구 로그._

커스텀 빈을 등록하면 Gemini는 `{"error": "주문번호 ORD-9999를 찾을 수 없습니다."}` JSON 응답을 정상적으로 해석해, 사용자에게 주문번호를 다시 확인해 달라는 정중한 안내 문장을 생성합니다.

---

## `ChatClient` 도구 바인딩과 로컬 동작 검증

서비스 계층에서는 `ChatClient` 호출 시 해당 엔드포인트에 필요한 도구 빈만 `.tools(orderTools, weatherTools)`로 바인딩합니다. 도구를 붙이지 않은 `chatWithoutTools` 메서드를 함께 두면 도구 유무에 따른 응답 차이를 바로 비교할 수 있습니다.

### `service/ToolCallingService.kt`

```kotlin
@Service
class ToolCallingService(
    private val chatClient: ChatClient,
    private val orderTools: OrderTools,
    private val weatherTools: WeatherTools
) {

    fun chat(message: String): String {
        return chatClient.prompt()
            .user(message)
            .tools(orderTools, weatherTools)
            .call()
            .content() ?: ""
    }

    fun chatWithoutTools(message: String): String {
        return chatClient.prompt()
            .user(message)
            .call()
            .content() ?: ""
    }
}
```

### 단위·통합 테스트 및 cURL 호출 확인

도구 시그니처의 JSON Schema 변환, 커스텀 예외 처리기, 실제 Gemini 도구 호출 흐름을 Gradle 테스트로 검증합니다.

```bash
./gradlew :tool-calling:test
```

![Tool Calling 테스트 통과 화면](/assets/images/2026-04-30/tool-calling-test-pass.png)
_그림 2. 도구 스키마 생성, 커스텀 예외 처리기, 멀티 툴 조합 통합 테스트 통과 콘솔._

실행 중인 서버에 `curl`로 주문 상태를 질의하면 Gemini가 `OrderTools.getOrderStatus("ORD-1002")`를 호출한 뒤 실시간 배송 정보를 반환합니다.

```bash
curl -s -X POST http://localhost:8088/api/tools/chat \
  -H "Content-Type: application/json" \
  -d '{"message": "주문번호 ORD-1002 배송 상태 알려줘"}' | jq .
```

![도구 호출 curl 응답 및 백엔드 로그](/assets/images/2026-04-30/tool-calling-order-status-curl.png)
_그림 3. Gemini가 `ORD-1002` 인자로 `OrderTools`를 호출하고 생성한 실시간 배송 상태 응답._

```json
{
  "answer": "주문하신 27인치 모니터(ORD-1002)는 현재 한진택배로 배송 중이며, 운송장 번호는 4021-5678-0002입니다. 도착 예정일은 2026년 10월 13일입니다."
}
```

---

## 운영 함정과 마무리 체크리스트

- **전역 도구 등록 지양**: `ChatClient`에 붙이는 모든 `@Tool` 정의는 매 턴 JSON Schema로 직렬화되어 입력 토큰에 포함됩니다. 모든 빈을 전역으로 등록하지 말고 엔드포인트별 필요한 도구만 최소한으로 전달해야 토큰 비용과 오호출 확률이 줄어듭니다.
- **내부 DB 조회가 아니라 최신 웹 사실 확인이 필요하다면**: 사내 API 호출용 `@Tool` 대신 Gemini 내장 웹 검색을 활용하는 편이 적합합니다. 관련 구현은 [Spring AI Google Search Grounding 연동](/posts/spring-ai-gemini-search-grounding/)에서 확인할 수 있습니다.

### 배포 전 점검 체크리스트

- [ ] Spring AI 2.0.1 + Google GenAI 조합에서 도구 예외를 JSON 객체(`{"error": "..."}`)로 감싸는 커스텀 `ToolExecutionExceptionProcessor` 빈을 등록했는가?
- [ ] `application.yaml`에 `max-calls-per-tool-default`와 `max-total-tool-calls` 상한을 지정해 무한 루프를 차단했는가?
- [ ] `@Tool` 메서드 내부에서 모델이 넘긴 인자를 외부 입력으로 간주해 형식 검증·권한 체크를 수행하는가?
- [ ] 모든 도구를 전역 등록하지 않고 요청 문맥에 필요한 `@Tool` 빈만 선택적으로 바인딩했는가?

### 참고 자료

{% linkpreview "https://docs.spring.io/spring-ai/reference/api/tools.html" %}
{% linkpreview "https://ai.google.dev/gemini-api/docs/function-calling" %}

> 본 포스트의 전체 실습 코드는 [GitHub 저장소 (cmsong111/spring-ai-examples/tool-calling)](https://github.com/cmsong111/spring-ai-examples/tree/master/tool-calling)에서 확인하실 수 있습니다.
