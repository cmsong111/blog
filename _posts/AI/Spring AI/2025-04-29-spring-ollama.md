---
title: "Spring Boot와 Spring AI로 로컬 Ollama 모델 연동하기"
description: "Spring Boot와 Spring AI로 로컬 Ollama 모델(Llama 3.2)을 연동해 텍스트 생성, 비전 이미지 분석, JSON Schema 구조화 응답을 구현하고 Spring AI 2.0.x ChatClient 전환 기준까지 정리합니다."
date: 2025-04-29 12:00:00 +0000
tags: [spring-boot, spring-ai, ollama, llm, kotlin]
alt_url: /en/posts/spring-ollama/
image:
  path: /assets/images/2025-04-29/spring-ai-integration-diagram-3.svg
---

> 로컬 Ollama와 Spring AI를 연동하면 토큰 과금이나 외부 데이터 전송 없이 Spring Boot에서 채팅, 이미지 분석, JSON Schema 구조화 응답을 빠르게 검증할 수 있습니다. 이 글에서는 Kotlin 기준으로 텍스트 생성, 멀티모달 비전, `BeanOutputConverter` 구조화 응답 예제와 Spring AI 2.0.x 전환 시 바뀐 핵심 API를 정리합니다.

> 본 문서의 실행 예제는 **Spring AI `1.0.0-M7`** 버전을 기준으로 작성되었습니다. Spring AI 1.0 GA 및 **2.0.1** 기준의 `ChatClient` Fluent API와 최신 구성은 글 하단의 전환 가이드 및 [Spring AI 시리즈](/categories/spring-ai/)를 함께 참고하세요.
{: .prompt-info }

## 로컬 Ollama와 Spring AI를 함께 쓰는 이유

Spring Boot 백엔드에서 AI 기능을 개발할 때 모든 통합 테스트와 로컬 실험을 유료 호스팅 API로 보내면 비용과 보안 부담이 커집니다. Ollama는 Llama 3.2 같은 오픈 웨이트 모델을 로컬 머신이나 홈랩 GPU에서 직접 실행하고 `http://localhost:11434` HTTP API로 노출하므로, 오프라인 프로토타이핑과 사내 비공개 데이터 실험에 적합합니다.

| 항목 | 로컬 Ollama | 호스팅 LLM API (Gemini / OpenAI) |
| :--- | :--- | :--- |
| **비용** | 로컬 하드웨어 외 추가 토큰 과금 없음 | 입력·출력 토큰당 과금 |
| **데이터 프라이버시** | 프롬프트가 로컬 머신 외부로 나가지 않음 | 외부 공급자 서버로 전송 |
| **지연 시간·동시성** | 로컬 GPU/VRAM 성능에 종속 | 높은 동시 처리와 관리형 스케일링 |
| **모델 품질** | 3B~11B 경량 로컬 작업에 적합 | 복잡한 추론과 긴 컨텍스트에 유리 |

전용 GPU 인프라와 요청 큐잉 없이 단일 로컬 Ollama 인스턴스에 높은 동시 트래픽이나 복잡한 다단계 추론을 맡기는 구성은 피하는 편이 안전합니다.

## 프로젝트 설정

애플리케이션을 실행하기 전에 로컬 Ollama에 사용할 모델을 먼저 받아 둡니다.

```bash
ollama pull llama3.2
ollama pull llama3.2-vision
```

Spring AI와 Ollama 모델을 사용하려면 다음과 같이 프로젝트를 설정합니다. 기본 엔드포인트는 `http://localhost:11434`이며 다른 호스트에서 Ollama를 띄운다면 `spring.ai.ollama.base-url`로 변경합니다.

### Gradle 의존성 추가

먼저, build.gradle.kts에 다음 의존성을 추가하여 Ollama 모델을 사용할 수 있도록 구성합니다.

```kotlin
extra["springAiVersion"] = "1.0.0-M7"

dependencies {
    implementation("org.springframework.ai:spring-ai-starter-model-ollama")
}

dependencyManagement {
    imports {
        mavenBom("org.springframework.ai:spring-ai-bom:${property("springAiVersion")}")
    }
}
```

## 간단한 Ollama 모델 사용 예제

Ollama 모델을 사용하여 AI 응답을 처리하는 간단한 REST 컨트롤러를 작성합니다.

### REST 컨트롤러 구현

아래는 Ollama 모델을 활용한 `AiController`의 예제입니다.

```kotlin
@RestController
class AiController(
    private val ollamaChatModel: OllamaChatModel
) {
    @PostMapping("/ollama")
    fun ollama(
        @RequestBody messageForm: MessageForm,
    ): ChatResponse {
        return ollamaChatModel.call(
            Prompt(
                listOf(
                    AssistantMessage(messageForm.assistantMessage),
                    UserMessage(
                        messageForm.userMessage,
                        emptyList()
                    )
                ),
                OllamaOptions.builder()
                    .model(OllamaModel.LLAMA3_2)
                    .build()
            ),
        )
    }

    data class MessageForm(
        val assistantMessage: String,
        val userMessage: String,
    )
}
```

> 실제 서비스에서는 역할 지시문(페르소나)에 `AssistantMessage` 대신 `SystemMessage`를 사용해야 모델이 이전 대화 발화가 아닌 시스템 지침으로 인식합니다.
{: .prompt-tip }

### 테스트 요청 및 응답

아래는 API 호출 예시입니다.

사용자는 curl 명령어를 통해 Ollama 모델과 상호작용할 수 있습니다.

#### 요청 예제

```bash
curl -X POST http://localhost:8080/ollama \
-H "Content-Type: application/json" \
-d '{
  "assistantMessage": "You are a helpful assistant with expertise in geography?",
  "userMessage": "Can you tell me what the capital of France is?"
}'
```

#### 응답 예제

AI의 응답은 다음과 같이 JSON 형태로 반환됩니다.

```json
{
    "result": {
        "output": {
            "messageType": "ASSISTANT",
            "metadata": {
                "messageType": "ASSISTANT"
            },
            "toolCalls": [],
            "media": [],
            "text": "The capital of France is Paris."
        },
        "metadata": {
            "finishReason": "stop",
            "contentFilters": [],
            "empty": true
        }
    },
    "metadata": {
        "id": "",
        "model": "llama3.2",
        "rateLimit": {
            "requestsLimit": 0,
            "requestsRemaining": 0,
            "requestsReset": "PT0S",
            "tokensRemaining": 0,
            "tokensLimit": 0,
            "tokensReset": "PT0S"
        },
        "usage": {
            "promptTokens": 51,
            "completionTokens": 8,
            "totalTokens": 59
        },
        "promptMetadata": [],
        "empty": false
    },
    "results": [
        {
            "output": {
                "messageType": "ASSISTANT",
                "metadata": {
                    "messageType": "ASSISTANT"
                },
                "toolCalls": [],
                "media": [],
                "text": "The capital of France is Paris."
            },
            "metadata": {
                "finishReason": "stop",
                "contentFilters": [],
                "empty": true
            }
        }
    ]
}
```

## Multi-Model 지원 (이미지 삽입)

Ollama Vision 모델을 활용하여 이미지를 입력으로 받아 응답을 생성할 수도 있습니다.

예를 들어, 특정 이미지를 기반으로 설명을 요청할 수 있습니다.

![Ollama 비전 모델 이미지 분석 테스트용 풍경 예시 사진](/assets/images/2025-04-29/ollama-vision-sample.jpg)
_그림 1. Ollama `llama3.2-vision` 모델 이미지 분석 테스트에 사용한 풍경 예시 사진._

### 코드 예제

```kotlin
@Service
class AiService2(
    private val ollamaChatModel: OllamaChatModel,
) {
    fun generate(
        assistantMessage: String,
        userMessage: String,
        medias: List<Media>,
    ): String {
        val response: ChatResponse = ollamaChatModel.call(
            Prompt(
                listOf(
                    AssistantMessage(assistantMessage),
                    UserMessage(
                        userMessage,
                        medias
                    )
                ),
                OllamaOptions.builder()
                    .model(OllamaModel.LLAMA3_2_VISION_11b)
                    .build()

            ),
        )

        return response.result.output.text!!
    }


    init {
        val response = generate(
            assistantMessage = "you are a helpful assistant",
            userMessage = "Explain the following image",
            medias = listOf(
                Media(
                    MimeType.valueOf("image/jpg"),
                    ClassPathResource("11-1600x900.jpg"),
                ),
            )
        )
        println("response: $response")
    }
}

```
### 생성 결과 

> The image depicts a serene and picturesque landscape, likely situated in a rural or wilderness area. The dominant feature of the scene is a winding stream that flows through the center of the image, its gentle curves creating a sense of movement and life. The stream's banks are lined with lush greenery, including trees and bushes, which add depth and texture to the image.
> 
> In the foreground, a field of tall grasses and wildflowers stretches out towards the viewer, punctuated by a few scattered pink flowers that add a pop of color to the otherwise muted palette. A small tree stands sentinel on the left side of the stream, its branches stretching up towards the sky like nature's own cathedral.
> 
> Beyond the stream, the landscape opens up into a vast expanse of rolling hills and mountains, their peaks shrouded in mist or cloud cover. The overall effect is one of tranquility and peace, as if the very essence of the natural world has been distilled into this single, breathtaking image.

<details>
<summary>번역문</summary>
<div markdown="1">

> 이미지는 시골이나 야생 지역에 위치한 것으로 보이는 고요하고 그림 같은 풍경을 묘사하고 있습니다. 이 장면의 주요 특징은 이미지의 중앙을 흐르는 구불구불한 개울이며, 완만한 곡선이 움직임과 생동감을 자아냅니다. 개울의 둑에는 나무와 덤불을 포함한 무성한 녹지가 줄지어 있어 이미지에 깊이와 질감을 더합니다.
>
> 전경에는 키가 큰 풀과 야생화가 펼쳐진 들판이 관람객을 향해 펼쳐져 있으며, 분홍색 꽃 몇 송이가 흩어져 있어 어두운 팔레트에 색을 더합니다. 개울 왼쪽에는 작은 나무가 보초를 서고 있으며, 가지가 마치 자연의 성당처럼 하늘을 향해 뻗어 있습니다.
>
> 개울 너머로 펼쳐진 풍경은 안개나 구름으로 뒤덮인 구불구불한 언덕과 산으로 펼쳐집니다. 전체적인 효과는 마치 자연 세계의 본질이 이 하나의 숨막히는 이미지로 증류된 것처럼 평온함과 평화로움을 선사합니다.

</div>
</details>


## 구조화된 응답 처리

Spring AI는 JSON 스키마를 기반으로 구조화된 응답을 받을 수 있도록 지원합니다.

이를 위해 `BeanOutputConverter`와 함께 `@JsonProperty` 애노테이션을 활용하여 응답 객체를 정의합니다.

```kotlin
@Service
class AiService(
    private val ollamaChatModel: OllamaChatModel,
) {
    fun generate(
        assistantMessage: String,
        userMessage: String,
        medias: List<Media> = emptyList(),
        outputConverter: BeanOutputConverter<Person> = BeanOutputConverter(Person::class.java),
    ): Person {
        val response: ChatResponse = ollamaChatModel.call(
            Prompt(
                listOf(
                    AssistantMessage(assistantMessage),
                    UserMessage(
                        userMessage,
                        medias
                    )
                ),
                OllamaOptions.builder()
                    .model(OllamaModel.LLAMA3_2)
                    .format(outputConverter.jsonSchemaMap)
                    .build()

            ),
        )

        return outputConverter.convert(response.result.output.text)
            ?: throw IllegalArgumentException("Failed to convert response to Person")
    }

    data class Person(
        @field:JsonProperty(required = true, value = "name")
        val name: String,
        @field:JsonProperty(required = true, value = "age")
        val age: Int,
        @field:JsonProperty(required = true, value = "height")
        val height: Double,
        @field:JsonProperty(required = true, value = "weight")
        val weight: Double,
        @field:JsonProperty(required = true, value = "hobbies")
        val hobbies: List<String>,
        @field:JsonProperty(required = true, value = "address")
        val address: String,
        @field:JsonProperty(required = true, value = "phone")
        val phone: String,
        @field:JsonProperty(required = true, value = "email")
        val email: String,
    )

    init {
        val response = generate(
            assistantMessage = "you are a helpful assistant",
            userMessage = "Can you create Dummy data for me?",
        )
        println("response: $response")
    }
}


```

```bash
response: Person(name=John Doe, age=30, height=72.0, weight=190.5, hobbies=[Reading, Hiking], address=123 Main St, phone=+1-555-1234, email=john.doe@example.com)
```

## Spring AI 2.0.x 전환 가이드 및 실무 주의사항

위 예제는 `1.0.0-M7` 기준 동작을 그대로 보존한 코드입니다. 최신 **Spring AI 2.0.1 (Spring Boot 4.x)** 환경에서 새로 프로젝트를 구성하거나 프로덕션에 적용할 때는 다음 네 가지를 반영해야 합니다.

1. **`ChatClient` Fluent API 전환**: `OllamaChatModel.call(Prompt(...))`을 직접 조립하는 대신 `ChatClient.Builder`로 주입받아 `.prompt().system(...).user(...).call().entity(Person::class.java)` 체이닝으로 간결하게 호출합니다.
2. **BOM 버전과 `OllamaOptions`**: `spring-ai-bom`을 `2.0.1` 등 최신 안정 버전으로 올리고, 모델 이름은 `OllamaModel` 열거형 대신 문자열(`"llama3.2"` 등)이나 `application.yml`의 `spring.ai.ollama.chat.options.model`로 외부화하면 신규 모델 교체 시 코드 수정이 필요 없습니다.
3. **`init` 블록 호출 금지**: `@Service`의 `init` 블록에서 동기 모델 호출을 실행하면 Ollama가 모델을 메모리에 올리는 동안 Spring 애플리케이션 기동 자체가 블로킹됩니다. 컨트롤러, `ApplicationRunner`, 또는 테스트 코드에서 호출합니다.
4. **콜드 스타트와 HTTP 타임아웃**: `llama3.2-vision` 같은 11B 이상 모델은 첫 요청 시 VRAM 적재로 응답이 지연될 수 있으므로 클라이언트 읽기 타임아웃을 여유 있게 설정합니다.

Spring AI 2.0.1 기준의 `ChatClient`, 구조화 출력, 멀티모달 활용법은 아래 후속 글에서 이어서 확인할 수 있습니다.

- [Spring AI Google GenAI ChatClient Fluent API 기본 구성과 동기 호출](/posts/spring-ai-google-genai-chat-client/)
- [Spring AI Gemini 구조화된 응답(JSON Schema) 실전 적용](/posts/spring-ai-gemini-structured-output-json-schema/)
- [Spring AI Gemini 멀티모달 비전·오디오 파이프라인](/posts/spring-ai-gemini-multimodal-vision-audio/)

{% linkpreview "https://docs.spring.io/spring-ai/reference/api/chat/ollama-chat.html" %}
