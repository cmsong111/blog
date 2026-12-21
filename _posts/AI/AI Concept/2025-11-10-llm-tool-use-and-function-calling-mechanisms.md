---
title: "LLM Function Calling과 Tool Use의 내부 동작 원리"
description: "LLM이 외부 API나 연산 로직을 직접 실행하지 못함에도 도구를 호출할 수 있는 원리를 살펴보고, JSON Schema 주입부터 모델의 토큰 생성, 호스트의 Tool Result 피드백 루프까지의 전 과정을 분석합니다."
date: 2025-11-10 12:00:00 +0900
tags: [ai, llm, tool-calling, json-schema]
alt_url: /en/posts/llm-tool-use-and-function-calling-mechanisms/
mermaid: true
---

> LLM은 이전 토큰의 맥락을 바탕으로 다음 토큰의 확률을 계산하는 텍스트 생성기일 뿐, 데이터베이스를 조회하거나 HTTP 요청을 직접 실행하는 런타임이 아닙니다. 이 글에서는 JSON Schema 기반 도구 명세 주입, 모델의 구조화된 `tool_calls` 토큰 생성, 호스트의 함수 실행과 결과 재주입(Tool Result Injection)까지 이어지는 4단계 피드백 루프와 실무 선택 기준을 정리합니다.

---

## 1. LLM의 근본적 한계와 도구 사용의 필요성

최신 LLM은 방대한 지식을 학습했지만 추론 구조상 세 가지 근본적인 한계를 가집니다.

1. **지식 단절(Knowledge Cutoff)**: 모델 가중치에 고정된 지식은 학습 시점 이후의 실시간 주문 상태, 재고, 최신 문서를 반영하지 못합니다.
2. **결정론적 연산 불가(No Native Computation)**: LLM은 수학 계산이나 날짜 계산, 엄격한 비즈니스 규칙을 CPU로 실행하는 것이 아니라 확률적으로 다음 토큰을 예측합니다. 단계가 길어질수록 계산 오차가 누적됩니다.
3. **외부 상태 변경 불가(No Side-Effects)**: 모델 단독으로는 데이터베이스 레코드를 갱신하거나, 슬랙 알림을 발송하거나, 결제 취소 API를 호출할 수 없습니다.

초기에는 시스템 프롬프트에 출력 규약(예: `Action: search[query]`)을 명시하고 애플리케이션에서 정규식으로 파싱하는 방식을 사용했습니다. 그러나 모델이 자유 형식 텍스트를 출력하다 보니 따옴표 누락, 깨진 JSON, 의도치 않은 설명 문구 혼입 등으로 파서가 자주 실패했습니다.

이 문제를 모델과 API 규격 수준에서 해결하기 위해 도입된 메커니즘이 **Function Calling(Tool Use)**입니다. 모델은 도구 호출이 필요할 때 자연어 대신 구조화된 호출 페이로드를 생성하도록 학습되어 있습니다.

```text
[흔한 오해]
"LLM이 직접 데이터베이스에 접속해서 SQL을 실행한다." (X)

[실제 동작]
"LLM은 도구 명세를 읽고 '이 함수를 이런 인자로 실행해 달라'는 구조화된 JSON 토큰을 출력하며,
실제 네트워크 통신과 함수 실행, 권한 검증은 호스트 애플리케이션이 전담한다." (O)
```

---

## 2. Tool Calling 전체 라이프사이클

도구 사용은 단발성 API 호출이 아니라 **호스트 애플리케이션과 LLM 간의 4단계 피드백 루프**로 동작합니다.

```mermaid
flowchart TD
    A["1. Host: 질문 + JSON Schema 전송"] --> B{"2. LLM: 도구 호출 필요?"}
    B -->|"아니오"| F["최종 자연어 응답 반환"]
    B -->|"예"| C["3. LLM: tool_calls JSON 생성"]
    C --> D["4. Host: 인자 검증 및 함수 실행"]
    D --> E["5. Host: tool 결과 재주입"]
    E --> F
```

이 루프에서 실행 권한은 전적으로 호스트 애플리케이션에 있습니다. 모델은 오직 **어떤 도구를 부를지 결정하고 대화 문맥에서 인자를 추출하는 역할**만 맡습니다. 호스트가 도구를 실행하지 않고 거부하거나, 결과를 필터링해서 되돌려주는 것도 모두 호스트의 제어 범위입니다.

---

## 3. 도구 명세 주입과 Function Call 토큰 생성

### 1단계: JSON Schema 기반 도구 명세 주입

호스트는 사용자 메시지를 API로 보낼 때 호출 가능한 도구 목록을 **JSON Schema(Draft 7 또는 2020-12)** 형식으로 함께 첨부합니다. 모델은 다음 세 요소를 기준으로 호출 여부와 인자를 결정합니다.

- `name`: 호스트가 실행 대상을 라우팅할 고유 함수 식별자
- `description`: 언제, 어떤 조건에서 이 도구를 호출해야 하는지에 대한 설명
- `parameters`: 인자의 타입, 형식, 기본값, 필수 필드(`required`) 제약

다음은 주문 조회 및 실시간 배송 추적을 제공하는 도구 명세 예시입니다.

```json
{
  "type": "function",
  "function": {
    "name": "lookup_customer_order",
    "description": "고객의 주문 번호(orderId)를 조회하여 결제 상태, 주문 상품 목록, 배송 추적 번호를 반환합니다. 고객이 주문 상태나 배송 현황을 문의할 때 사용합니다.",
    "parameters": {
      "type": "object",
      "properties": {
        "orderId": {
          "type": "string",
          "description": "ORD-로 시작하는 10자리 주문 고유 식별자 (예: ORD-20251110-01)"
        },
        "includeTrackingDetails": {
          "type": "boolean",
          "description": "실시간 배송 기사 위치 및 택배사 이동 상세 정보를 포함할지 여부",
          "default": false
        }
      },
      "required": ["orderId"],
      "additionalProperties": false
    }
  }
}
```

> **`description`은 또 하나의 시스템 프롬프트입니다.**  
> 모델은 함수의 내부 구현 코드를 보지 못합니다. 호출 조건과 인자 포맷 예시를 구체적으로 적지 않으면 불필요한 도구 호출(False Positive)이나 잘못된 인자 추출이 늘어납니다. 또한 `additionalProperties: false`를 명시해 두면 스키마에 없는 임의 필드가 섞여 들어오는 것을 줄일 수 있습니다.
{: .prompt-info }

### 2단계: 모델의 판단과 구조화된 `tool_calls` 생성

사용자가 `"ORD-20251110-01 주문 배송 어디쯤 왔는지 확인해줘"`라고 요청하면, 모델은 질문의 의도와 도구 명세를 대조합니다. 질문에 포함된 `ORD-20251110-01`을 `orderId`로 매칭하고, 현재 위치를 묻고 있으므로 `includeTrackingDetails`를 `true`로 설정합니다.

이때 모델은 일반 텍스트를 담는 `content`를 `null`로 비우고 `tool_calls` 배열을 채워 응답하며, `finish_reason`은 `"stop"` 대신 `"tool_calls"`로 반환됩니다.

```json
{
  "id": "chatcmpl-A1B2C3D4E5",
  "object": "chat.completion",
  "created": 1762743600,
  "model": "gpt-4o",
  "choices": [
    {
      "index": 0,
      "message": {
        "role": "assistant",
        "content": null,
        "tool_calls": [
          {
            "id": "call_9x8w7v6u5t4s",
            "type": "function",
            "function": {
              "name": "lookup_customer_order",
              "arguments": "{\"orderId\":\"ORD-20251110-01\",\"includeTrackingDetails\":true}"
            }
          }
        ]
      },
      "finish_reason": "tool_calls"
    }
  ]
}
```

주의할 점은 `arguments`가 중첩 JSON 객체가 아니라 **문자열로 직렬화된 JSON(Stringified JSON)**이라는 사실입니다. 호스트는 이 문자열을 그대로 신뢰하지 말고 파싱 실패와 스키마 불일치에 대비해 역직렬화 예외 처리를 구현해야 합니다.

---

## 4. 호스트 런타임 실행과 결과 주입

### 3단계: 호스트 런타임의 가로채기와 함수 디스패치

호스트 애플리케이션은 응답의 `finish_reason`이 `"tool_calls"`인 것을 확인하면 사용자에게 즉시 응답을 보내지 않고 제어 흐름을 가로챕니다. 이어서 등록된 핸들러 테이블에서 `name`에 해당하는 함수를 찾고, `arguments`를 강타입 DTO로 역직렬화한 뒤 실제 비즈니스 로직을 실행합니다.

```kotlin
// src/main/kotlin/com/example/ai/tool/OrderToolDispatcher.kt
package com.example.ai.tool

import com.fasterxml.jackson.databind.ObjectMapper
import com.fasterxml.jackson.module.kotlin.readValue
import org.slf4j.LoggerFactory
import org.springframework.stereotype.Component

data class OrderLookupArgs(
    val orderId: String,
    val includeTrackingDetails: Boolean = false
)

data class OrderLookupResult(
    val orderId: String,
    val status: String,
    val items: List<String>,
    val courier: String?,
    val currentLocation: String?
)

@Component
class OrderToolDispatcher(
    private val objectMapper: ObjectMapper,
    private val orderService: OrderService
) {
    private val log = LoggerFactory.getLogger(javaClass)

    fun executeTool(toolName: String, argumentsJson: String): String {
        log.info("도구 실행 요청 수신: name={}, args={}", toolName, argumentsJson)

        return when (toolName) {
            "lookup_customer_order" -> {
                val args = objectMapper.readValue<OrderLookupArgs>(argumentsJson)
                val result = orderService.findOrderDetails(args.orderId, args.includeTrackingDetails)
                objectMapper.writeValueAsString(result)
            }
            else -> {
                log.error("알 수 없는 도구 호출: {}", toolName)
                throw IllegalArgumentException("지원하지 않는 도구입니다: $toolName")
            }
        }
    }
}
```

> **보안 경계(Security Boundary) 주의사항**  
> 모델이 생성한 `arguments`는 외부 사용자 입력과 동일한 비신뢰 데이터로 취급해야 합니다. 프롬프트 인젝션이나 환각으로 다른 고객의 `orderId`가 주입될 수 있으므로, 프롬프트 지침에만 의존하지 말고 호스트 서비스 내부에서 **입력값 유효성 검증(Validation)**과 **세션 기반 소유권·권한 검증(Authorization)**을 반드시 수행해야 합니다.
{: .prompt-warning }

### 4단계: 결과 주입(Tool Result Injection)과 최종 답변 합성

함수 실행이 끝나면 반환된 결과를 `role: "tool"` 메시지로 대화 히스토리에 추가해 모델에 다시 전송합니다. 이때 이전 `assistant` 메시지의 `tool_calls[i].id`와 `tool` 메시지의 `tool_call_id`는 반드시 **1:1로 일치**해야 합니다. ID가 누락되거나 짝이 맞지 않으면 대부분의 LLM API는 `400 Bad Request`를 반환합니다.

```json
{
  "model": "gpt-4o",
  "messages": [
    {
      "role": "user",
      "content": "ORD-20251110-01 주문 배송 어디쯤 왔는지 확인해줘"
    },
    {
      "role": "assistant",
      "content": null,
      "tool_calls": [
        {
          "id": "call_9x8w7v6u5t4s",
          "type": "function",
          "function": {
            "name": "lookup_customer_order",
            "arguments": "{\"orderId\":\"ORD-20251110-01\",\"includeTrackingDetails\":true}"
          }
        }
      ]
    },
    {
      "role": "tool",
      "tool_call_id": "call_9x8w7v6u5t4s",
      "content": "{\"orderId\":\"ORD-20251110-01\",\"status\":\"SHIPPING\",\"items\":[\"인체공학 키보드\"],\"courier\":\"CJ대한통운\",\"currentLocation\":\"옥천HUB 간선하차 진행중\"}"
    }
  ]
}
```

외부 시스템에서 조회한 사실(Ground Truth)을 컨텍스트로 전달받은 모델은 추측 없이 최종 자연어 답변을 합성합니다.

```text
[모델의 최종 응답]
"고객님의 주문(ORD-20251110-01, 인체공학 키보드)은 현재 CJ대한통운을 통해 배송 중입니다.
현재 옥천HUB에서 간선하차 작업이 진행 중이며, 정상적으로 배송이 진행되고 있습니다."
```

도구 실행 중 비즈니스 예외(예: 존재하지 않는 주문 번호)가 발생했을 때는 서버 전체를 500 에러로 중단하기보다, 에러 사유를 담은 짧은 구조화 텍스트를 해당 `tool_call_id`의 `content`로 돌려주는 편이 안정적입니다. 그래야 모델이 사용자에게 정확한 원인을 안내하거나 재입력을 요청할 수 있습니다.

---

## 5. 병렬 도구 호출과 방식별 선택 기준

### 병렬 도구 호출(Parallel Tool Calling)

사용자가 `"서울이랑 도쿄 내일 날씨 비교해줘"`처럼 서로 독립적인 조회를 한 문장으로 요청하면, 최신 모델은 한 턴의 응답에 여러 개의 호출 객체를 담아 반환합니다.

```json
"tool_calls": [
  {
    "id": "call_weather_seoul_01",
    "function": { "name": "get_weather", "arguments": "{\"city\":\"Seoul\"}" }
  },
  {
    "id": "call_weather_tokyo_02",
    "function": { "name": "get_weather", "arguments": "{\"city\":\"Tokyo\"}" }
  }
]
```

호스트는 이 요청들을 `CompletableFuture`나 Kotlin 코루틴(`async`/`awaitAll`)으로 동시 실행한 뒤, 각 `tool_call_id`에 대응하는 `tool` 메시지를 모두 추가해 두 번째 LLM 호출을 보냅니다. 이를 통해 순차 실행 대비 네트워크 왕복 횟수를 절반으로 줄일 수 있습니다.

### 도구 연동 방식 비교와 선택 기준

실무에서는 모든 외부 연동을 동일한 방식으로 구현할 필요가 없습니다. 요구 사항과 재사용 범위에 따라 아래 세 가지 방식 중 적합한 수준을 고릅니다.

| 비교 항목 | 프롬프트 기반 JSON 파싱 | 네이티브 Function Calling | MCP 도구 호출 |
| :--- | :--- | :--- | :--- |
| **파싱 안정성** | 낮음 (출력 포맷 이탈·정규식 오류 빈번) | 높음 (모델 학습 및 스키마 제약 기반) | 높음 (JSON-RPC 2.0 + 표준 스키마) |
| **구현 복잡도** | 매우 낮음 | 낮음 (단일 호스트 내부 핸들러) | 중간 (Client/Server 분리 및 전송 계층) |
| **다중 클라이언트 재사용** | 불가 | 낮음 (호스트별 어댑터 중복 작성) | 높음 (IDE·데스크톱·백엔드 공통 재사용) |
| **인증·보안 격리** | 호스트 내부 구현 | 호스트 내부 구현 | 서버 단위 격리 및 표준 인증 경계 |
| **권장 상황** | Function Calling 미지원 구형 모델·단순 프로토타입 | 단일 백엔드 서비스 내부의 도메인 API 호출 | 여러 AI 호스트가 공유하는 사내 도구·데이터 소스 |

### 언제 Function Calling을 쓰지 말아야 하는가

Function Calling은 최소 2회의 LLM 왕복 호출과 매 요청마다 도구 스키마 토큰 비용을 동반합니다. 다음 상황에서는 도입을 피하는 편이 낫습니다.

- **결정론적 UI 액션**: 버튼 클릭이나 폼 제출처럼 호출 대상과 파라미터가 이미 확정된 작업은 직접 REST/RPC API를 호출합니다. LLM 지연 시간과 잘못된 인자 추출 위험을 감수할 이유가 없습니다.
- **매 턴 항상 필요한 정적 참조 데이터**: 현재 로그인한 사용자 프로필이나 고정 정책처럼 매번 조회할 것이 확실한 데이터는 도구를 부르게 하지 말고 시스템·사용자 컨텍스트에 호스트가 미리 주입합니다.
- **도구 카탈로그가 과도하게 비대한 경우**: 수십 개의 도구 스키마를 한 요청에 모두 실어 보내면 입력 토큰 비용이 급증하고 모델의 도구 선택 정확도가 떨어집니다. 엔드포인트나 워크플로우 단위로 필요한 도구만 선별해 주입해야 합니다.
- **앞선 결과에 따라 다음 도구를 동적으로 분기해야 하는 복합 작업**: 1회성 Function Calling만으로는 실패 복구나 다단계 추론을 처리하기 어렵습니다. 이 경우 [ReAct 패턴 기반 자율 추론 루프](/posts/react-pattern-agentic-reasoning-loop/)로 확장하고, 여러 호스트에서 도구를 공유해야 한다면 [MCP 아키텍처](/posts/model-context-protocol-mcp-architecture/) 도입을 검토합니다.

> **운영 함정: 과도한 응답 페이로드 직렬화**  
> 도구 실행 결과로 데이터베이스 엔티티 전체나 수십 KB의 JSON 배열을 그대로 `tool` 메시지에 넣으면, 컨텍스트 윈도우가 빠르게 소모되고 모델이 핵심 필드를 놓치기 쉽습니다. 호스트 디스패처에서 답변 합성에 필요한 최소 필드만 프로젝션해 반환해야 합니다.
{: .prompt-warning }

---

## 6. 정리 및 운영 체크리스트

Function Calling은 LLM을 단순 텍스트 생성기에서 외부 시스템과 상호작용하는 인터페이스로 확장하는 기반 기술입니다. 실행 권한과 보안 검증을 호스트에 유지하면서 스키마와 결과 크기를 엄격히 통제하는 것이 운영 안정성의 핵심입니다.

프로덕션에 Function Calling을 적용하기 전 다음 항목을 점검해 보시기 바랍니다.

- [ ] 모든 도구 스키마에 명확한 호출 조건·포맷 예시(`description`)와 `additionalProperties: false`를 선언했는가?
- [ ] 호스트 디스패처에서 LLM이 생성한 `arguments`를 비신뢰 입력으로 취급해 유효성 검증과 사용자 권한 확인을 수행하는가?
- [ ] `tool_calls[i].id`와 `tool` 메시지의 `tool_call_id`를 예외 상황(실패 응답 포함)에서도 1:1로 빠짐없이 매칭하는가?
- [ ] 요청당 주입하는 도구 수를 워크플로우별로 최소화하고, 도구 반환 JSON에서 불필요한 필드를 제거했는가?

### 참고 자료

- OpenAI Function Calling 공식 가이드:
  {% linkpreview "https://platform.openai.com/docs/guides/function-calling" %}
- JSON Schema 공식 명세서:
  {% linkpreview "https://json-schema.org/specification" %}
