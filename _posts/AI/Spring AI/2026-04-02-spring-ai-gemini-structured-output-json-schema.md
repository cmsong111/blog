---
title: "Spring AI BeanOutputConverter와 Gemini Provider-Native JSON Schema를 활용한 구조화된 출력"
description: "Spring AI 2.0.1 BeanOutputConverter와 Gemini Native JSON Schema를 결합해 중첩 DTO와 Enum을 재시도 없이 Kotlin 객체로 안전하게 역직렬화하는 방법을 정리합니다."
date: 2026-04-02 12:00:00 +0900
tags: [spring-ai, gemini, structured-output, json-schema]
alt_url: /en/posts/spring-ai-gemini-structured-output-json-schema/
mermaid: true
image:
  path: /assets/images/2026-04-02/spring-ai-structured-output-test-pass.png
  alt: Gemini 구조화된 출력(Structured Output) 통합 테스트 통과 콘솔
---

> LLM 응답을 백엔드 비즈니스 로직에 결합할 때 가장 빈번하게 발생하는 장애는 비정형 텍스트, 마크다운 JSON 코드 블록 침범, 혹은 잘못된 Enum 키 생성으로 인한 역직렬화 실패입니다. 본 글에서는 Spring AI 2.0.1의 `BeanOutputConverter`와 Google Gemini의 제공자 네이티브 JSON Schema(Constrained Decoding)를 결합하여 복잡한 중첩 객체와 Enum DTO를 문법 오류 없이 파싱하는 방법과 `$ref`/`$defs` 누락 버그 해결 과정을 정리합니다.

> 본 문서는 Spring Boot 4.1.1, Spring AI 2.0.1, Kotlin 2.3.21, Jackson 3(`tools.jackson`), `gemini-3.5-flash-lite` 환경을 기준으로 작성되었습니다.
{: .prompt-info }

---

## 프롬프트 지시의 한계와 네이티브 JSON Schema

프롬프트에 "반드시 순수 JSON으로만 출력해 달라"고 아무리 강조해도, 모델은 확률적으로 마크다운 코드 펜스를 붙이거나 서두 설명을 덧붙입니다. 더 까다로운 문제는 Enum 값 변형입니다. 예를 들어 Kotlin DTO에 `INTERMEDIATE`로 선언한 값을 모델이 `"중급"`이나 `"Intermediate"`로 반환하면, JSON 문법 자체는 유효하더라도 Jackson 역직렬화 단계에서 즉시 예외가 발생합니다. 실무에서는 이를 방어하려고 정규식으로 펜스를 벗기거나 실패 시 재호출(Retry) 루프를 붙이지만, 재시도는 그대로 응답 지연과 토큰 비용 증가로 이어집니다.

Google Gemini API는 `response_mime_type: application/json`과 `response_schema` 옵션을 함께 지원합니다. 이 옵션을 전달하면 모델이 다음 토큰을 샘플링하기 직전에 다음 토큰 확률 분포(Next-Token Logits)에서 지정된 JSON Schema 문법 규칙에 어긋나는 토큰의 확률을 원천적으로 마스킹합니다(Constrained Decoding). 따라서 모델은 스키마에 정의된 키 이름, 타입, Enum 후보 집합을 벗어나는 토큰을 생성할 수 없습니다.

```mermaid
flowchart TD
    DTO["Kotlin DTO 및 Enum 정의"] --> Extract["BeanOutputConverter JSON Schema 추출"]
    Extract --> Inline["JsonSchemaInliner로 $defs·$ref 인라인 전개"]
    Inline --> Opts["GoogleGenAiChatOptions (responseMimeType + responseSchema)"]
    Opts --> Gemini["Gemini Constrained Decoding"]
    Gemini --> Parse["Jackson 역직렬화 (문법 오류 재시도 제거)"]
```

### 프롬프트 기반 `.entity()` vs 네이티브 `responseSchema` 비교

Spring AI에서는 프롬프트에 출력 형식 지침을 주입하는 기본 `.entity()` 방식과, Gemini API 옵션으로 스키마를 직접 전달하는 네이티브 방식을 모두 사용할 수 있습니다. 두 방식의 차이를 기준별로 정리하면 다음과 같습니다.

| 비교 항목 | 프롬프트 기반 `ChatClient.entity()` | 네이티브 `responseSchema` + `BeanOutputConverter` |
| :--- | :--- | :--- |
| 스키마 강제 방식 | 연성 강제 (프롬프트에 JSON 형식 지침 추가) | 경성 강제 (디코딩 단계에서 허용 토큰만 샘플링) |
| 마크다운 펜스 혼입 위험 | 간헐적 발생 (별도 스트리핑 필요) | 없음 (`application/json` 출력 강제) |
| Enum 값 엄격성 | 대소문자 변형·번역 문자열 반환 가능 | 선언된 Enum 상수 집합으로 고정 |
| 프롬프트 토큰 오버헤드 | 스키마 전문이 시스템/유저 프롬프트에 포함 | 구조화된 API 옵션 필드로 분리 전달 |
| Spring AI 2.0.1 중첩 `$ref` 처리 | 프롬프트 텍스트로 전달되어 모델이 해석 | `$defs`/`$ref` 미인라인 시 제약 누락 |

**언제 네이티브 `responseSchema`를 쓰지 말아야 하는가**: 모든 DTO에 네이티브 스키마가 만능은 아닙니다. 자기 자신을 참조하는 트리 노드 같은 재귀형(Recursive) DTO나, 깊은 `oneOf` 분기를 사용하는 복잡한 다형성 계층(`@JsonSubTypes`)은 Gemini의 스키마 서브셋에서 제한되거나 오류를 유발합니다. 또한 스키마 크기가 지나치게 크고 중첩이 깊으면 첫 토큰 생성 지연(TTFT)이 늘어나거나 복잡도 한도에 걸릴 수 있으므로, 이 경우에는 DTO를 평탄화(Flatten)하거나 프롬프트 기반 JSON 출력과 애플리케이션 검증을 조합하는 편이 낫습니다.

---

## 프로젝트 설정 및 중첩 DTO 설계

본 실습 코드는 [spring-ai-examples (structured-output)](https://github.com/cmsong111/spring-ai-examples/tree/master/structured-output) 모듈을 기반으로 합니다.

### `build.gradle.kts`

Spring Boot 4.1.1과 `spring-ai-starter-model-google-genai` 스타터, 그리고 Kotlin 데이터 클래스 역직렬화를 위한 `jackson-module-kotlin`을 추가합니다.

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
    implementation("com.fasterxml.jackson.module:jackson-module-kotlin")

    testImplementation("org.springframework.boot:spring-boot-starter-test")
    testImplementation("org.jetbrains.kotlin:kotlin-test-junit5")
}
```

### 복합 중첩 DTO 및 공용 Enum 설계

실무 응답 페이로드를 모사하기 위해 최상위 큐레이션 DTO(`ReadingCuration`) 안에 도서 목록 리스트(`List<CuratedBook>`), 난이도 Enum(`Level`), 카테고리 Enum(`Category`), 핵심 요약 리스트(`List<String>`)를 배치했습니다. 여기서 주목할 지점은 `Level` Enum이 `ReadingCuration.targetLevel`과 `CuratedBook.level` 두 곳에서 재사용된다는 점입니다.

```kotlin
package io.github.cmsong111.structured_output.dto

data class ReadingCuration(
    val theme: String,
    val targetLevel: Level,
    val books: List<CuratedBook>,
    val curatorComment: String
)

data class CuratedBook(
    val title: String,
    val author: String,
    val publishedYear: Int,
    val level: Level,
    val category: Category,
    val keyTakeaways: List<String>
)

enum class Level {
    BEGINNER, INTERMEDIATE, ADVANCED
}

enum class Category {
    PROGRAMMING, ARCHITECTURE, CULTURE, ESSAY
}
```

JSON Schema 생성기는 동일한 타입(`Level`)이 스키마 트리에서 두 번 이상 등장하면 중복 정의를 줄이기 위해 루트에 `$defs` 섹션을 만들고 각 필드에는 `"$ref": "#/$defs/Level"` 포인터를 삽입합니다. 바로 이 구조가 다음 절에서 다룰 Spring AI 2.0.1의 호환성 이슈를 유발합니다.

---

## 핵심 트러블슈팅: GeminiBeanOutputConverter와 `$ref` 인라이닝

Spring AI 2.0.1의 기본 `BeanOutputConverter(ReadingCuration::class.java).jsonSchema`를 `GoogleGenAiChatOptions`의 `responseSchema`에 그대로 넘기면 겉보기에는 요청이 성공하는 것처럼 보이지만 중요한 제약이 조용히 빠집니다.

> `BeanOutputConverter`는 동일한 타입(예: `Level` enum이 상위와 하위 DTO에서 중복 사용됨)이 여러 번 나타나면 JSON Schema의 `$defs`와 `$ref`(`#/$defs/Level`)로 참조를 생성합니다.  
> 하지만 Spring AI 2.0.1의 `GoogleGenAiChatModel`은 JSON 문자열을 Gemini SDK의 `Schema` 객체로 변환하는 과정에서 `$defs`/`$ref`를 해석하지 않고 누락시켜 버립니다. 결과적으로 해당 필드의 Enum 제약이 사라져 모델이 임의 문자열을 반환할 수 있습니다.
{: .prompt-warning }

이 문제를 해결하기 위해 `BeanOutputConverter`를 상속한 `GeminiBeanOutputConverter`와, 모든 `#/$defs/...` 참조를 실제 정의 본문으로 치환한 뒤 루트의 `$defs` 블록을 제거하는 `JsonSchemaInliner`를 구현했습니다.

```kotlin
package io.github.cmsong111.structured_output.converter

import org.springframework.ai.converter.BeanOutputConverter
import tools.jackson.databind.JsonNode
import tools.jackson.databind.json.JsonMapper
import tools.jackson.databind.node.ArrayNode
import tools.jackson.databind.node.ObjectNode

class GeminiBeanOutputConverter<T : Any>(clazz: Class<T>) : BeanOutputConverter<T>(clazz) {

    private val inlinedSchema: String = JsonSchemaInliner.inline(super.getJsonSchema())

    override fun getJsonSchema(): String = inlinedSchema
}

object JsonSchemaInliner {
    private const val DEFS = "\$defs"
    private const val REF = "\$ref"
    private const val REF_PREFIX = "#/\$defs/"
    private val jsonMapper = JsonMapper.builder().build()

    fun inline(jsonSchema: String): String {
        val root = jsonMapper.readTree(jsonSchema) as ObjectNode
        val defs = root.get(DEFS) as? ObjectNode ?: return jsonSchema

        val inlined = resolve(root, defs, depth = 0) as ObjectNode
        inlined.remove(DEFS)
        return jsonMapper.writerWithDefaultPrettyPrinter().writeValueAsString(inlined)
    }

    private fun resolve(node: JsonNode, defs: ObjectNode, depth: Int): JsonNode {
        check(depth < 32) { "재귀적인 \$ref는 인라인할 수 없습니다." }
        return when (node) {
            is ObjectNode -> {
                val ref = node.get(REF)?.asString()
                val result: ObjectNode = if (ref != null && ref.startsWith(REF_PREFIX)) {
                    val target = defs.get(ref.removePrefix(REF_PREFIX))
                        ?: error("정의를 찾을 수 없습니다: $ref")
                    resolve(target, defs, depth + 1).deepCopy() as ObjectNode
                } else {
                    jsonMapper.createObjectNode()
                }
                node.properties()
                    .filter { (key, _) -> key != REF }
                    .forEach { (key, value) -> result.set(key, resolve(value, defs, depth + 1)) }
                result
            }
            is ArrayNode -> jsonMapper.createArrayNode().apply {
                node.forEach { add(resolve(it, defs, depth + 1)) }
            }
            else -> node
        }
    }
}
```

`JsonSchemaInliner` 구현에서 신경 써야 할 세부 포인트는 세 가지입니다.

1. **`deepCopy()`로 참조 노드 격리**: 같은 `$defs` 항목이 여러 필드에 인라인될 때 형제 속성(예: 필드별 `description`)을 덮어쓰면서 원본 정의 노드가 오염되지 않도록 복사본을 만들어 병합합니다.
2. **최대 깊이 가드(`depth < 32`)**: 실수로 자기 참조(재귀) DTO를 넘겼을 때 `StackOverflowError`로 스레드가 죽는 대신 명확한 예외 메시지로 초기화 시점에 실패하도록 막습니다.
3. **형제 속성 보존**: JSON Schema Draft 2020-12에서는 `$ref`와 같은 객체에 `description` 같은 보조 키워드가 함께 올 수 있으므로, `$ref` 키만 제외하고 나머지 속성을 해석된 대상 노드에 이어서 복사합니다.

![JSON Schema Inliner 변환 비교 로그](/assets/images/2026-04-02/gemini-json-schema-inliner-debug.png)
_그림 1. `JsonSchemaInliner` 동작 결과: Gemini SDK가 해석하지 못하는 `$ref`/`$defs`를 인라인 정의로 완전히 전개한 디버그 로그._

---

## `StructuredOutputService` 구현과 옵션 분리

서비스 계층에서는 Spring AI의 기본 `ChatClient` Fluent API(`.entity()`) 방식과, `GeminiBeanOutputConverter`로 전개한 스키마를 `GoogleGenAiChatOptions`에 직접 주입하는 네이티브 방식을 함께 구현해 차이를 비교할 수 있도록 구성했습니다.

```kotlin
package io.github.cmsong111.structured_output.service

import io.github.cmsong111.structured_output.converter.GeminiBeanOutputConverter
import io.github.cmsong111.structured_output.dto.ReadingCuration
import org.springframework.ai.chat.client.ChatClient
import org.springframework.ai.google.genai.GoogleGenAiChatOptions
import org.springframework.stereotype.Service

@Service
class StructuredOutputService(
    private val chatClient: ChatClient
) {
    private val curationConverter = GeminiBeanOutputConverter(ReadingCuration::class.java)

    /**
     * 1. ChatClient Fluent .entity() 방식
     */
    fun curateWithPrompt(topic: String): ReadingCuration? {
        return chatClient.prompt()
            .system("당신은 시니어 개발자 전문 북 큐레이터입니다.")
            .user("주제에 맞는 책 3권을 추천해주세요: '$topic'")
            .call()
            .entity(ReadingCuration::class.java)
    }

    /**
     * 2. Gemini Provider-Native responseSchema 옵션 방식
     */
    fun curateWithNativeSchema(topic: String): ReadingCuration? {
        val nativeOptions = GoogleGenAiChatOptions.builder()
            .responseMimeType("application/json")
            .responseSchema(curationConverter.jsonSchema)
            .build()

        val rawJson = chatClient.prompt()
            .options(nativeOptions)
            .system("당신은 시니어 개발자 전문 북 큐레이터입니다.")
            .user("주제에 맞는 책 3권을 추천해주세요: '$topic'")
            .call()
            .content() ?: return null

        return curationConverter.convert(rawJson)
    }
}
```

여기서 `curationConverter`를 메서드 내부에서 매번 생성하지 않고 서비스 필드로 한 번만 초기화했습니다. 덕분에 리플렉션 기반 스키마 생성과 `JsonSchemaInliner.inline(...)` 트리 순회가 애플리케이션 기동 시 1회만 실행되고, 요청 시점에는 이미 전개된 문자열을 그대로 옵션에 재사용합니다. 또한 `curateWithNativeSchema`는 `.entity()` 대신 `.content()`로 순수 JSON 문자열을 받은 뒤 `curationConverter.convert(rawJson)`으로 역직렬화하므로, 프롬프트 본문에 불필요한 스키마 지시문을 중복으로 넣지 않습니다.

---

## 통합 테스트 및 REST API 동작 검증

실제 `gemini-3.5-flash-lite` 모델을 호출하는 통합 테스트(`StructuredOutputIntegrationTests`)로 중첩 리스트와 Enum 바인딩이 정상 동작하는지 확인했습니다.

```kotlin
@SpringBootTest
class StructuredOutputIntegrationTests {

    @Autowired
    private lateinit var structuredOutputService: StructuredOutputService

    @Test
    fun `프롬프트 기반 큐레이션 DTO 파싱`() {
        val topic = "객체지향 설계와 리팩터링"
        val curation = structuredOutputService.curateWithPrompt(topic)

        println("=== [StructuredOutput] Prompt-based ===")
        println(curation)

        assertThat(curation).isNotNull
        assertThat(curation?.books).hasSize(3)
        assertThat(curation?.targetLevel).isNotNull()
    }
}
```

### 테스트 실행 콘솔

![StructuredOutput 실시간 통합 테스트 성공 콘솔](/assets/images/2026-04-02/spring-ai-structured-output-test-pass.png)
_그림 2. JUnit 5 통합 테스트 통과 콘솔: 중첩 리스트 및 Enum 제약이 정확히 바인딩된 `ReadingCuration` DTO._

출력된 결과 DTO는 다음과 같이 한 번의 호출로 오타나 마크다운 펜스 없이 깔끔하게 역직렬화됩니다.

```text
ReadingCuration(
  theme=객체지향 설계와 리팩터링, 
  targetLevel=INTERMEDIATE, 
  books=[
    CuratedBook(title=객체지향의 사실과 오해, author=조영호, publishedYear=2015, level=BEGINNER, category=PROGRAMMING),
    CuratedBook(title=리팩터링 2판, author=마틴 파울러, publishedYear=2018, level=INTERMEDIATE, category=PROGRAMMING),
    CuratedBook(title=클린 아키텍처, author=로버트 C. 마틴, publishedYear=2017, level=ADVANCED, category=ARCHITECTURE)
  ], 
  curatorComment=객체지향의 기본 원칙을 익힌 뒤 리팩터링을 거쳐 아키텍처를 구축하는 단계별 로드맵입니다.
)
```

### cURL API 호출 응답

애플리케이션을 기동한 뒤 `GET /api/curation?topic=객체지향`을 호출하면 클라이언트에서도 선언된 Kotlin DTO 계약과 일치하는 JSON 페이로드를 그대로 수신합니다.

![cURL 구조화된 DTO JSON 응답 콘솔](/assets/images/2026-04-02/curation-dto-curl-response.png)
_그림 3. REST 엔드포인트 호출 결과: 약속된 스키마 규격을 만족하는 JSON 페이로드._

---

## 운영 함정과 마무리 체크리스트

Constrained Decoding을 켜 두더라도 프로덕션 운영에서는 몇 가지 함정을 함께 대비해야 합니다.

> **스키마는 문법만 보장하며 사실 여부(Truth)는 보장하지 않습니다**: `response_schema`는 `publishedYear`가 정수이고 `category`가 유효한 Enum 값임을 보장하지만, 모델이 존재하지 않는 출판 연도나 책 제목을 지어내는 환각까지 막아주지는 못합니다. 정확도가 중요한 도메인이라면 역직렬화 직후 별도의 도메인 검증이나 외부 원천 대조 계층을 두어야 합니다.
{: .prompt-warning }

- **지나치게 넓거나 깊은 스키마 지양**: 필드 수가 많고 중첩이 깊은 JSON Schema는 Gemini API의 스키마 복잡도 한도(`400 INVALID_ARGUMENT`)에 걸리거나 첫 토큰 지연을 키웁니다. API 호출자가 실제로 소비하는 필드만 DTO에 남기는 편이 안전합니다.
- **Nullable 필드 의도 명시**: 선택적 필드에 `@JsonPropertyDescription`으로 "값이 없으면 null 반환" 같은 힌트를 적어두지 않으면 모델이 `"N/A"`나 `"알 수 없음"` 같은 임의 문자열을 채워 넣기 쉽습니다. 이 패턴은 [Gemini 비전 및 오디오 멀티모달 영수증·회의록 파싱](/posts/spring-ai-gemini-multimodal-vision-audio/)에서도 동일하게 유용합니다.
- **컨버터 인스턴스 재사용**: `GeminiBeanOutputConverter`는 DTO 타입별로 싱글턴이나 서비스 필드로 한 번만 생성해 요청당 스키마 생성·인라인 비용을 없앱니다.

### 배포 전 점검 체크리스트

- [ ] `GoogleGenAiChatOptions`에 `responseMimeType("application/json")`과 `responseSchema(...)`를 함께 지정했는가?
- [ ] Enum이나 하위 객체가 재사용되는 DTO에 `$ref`/`$defs` 인라인 처리를 적용했는가?
- [ ] 자기 참조(재귀) DTO 유입에 대비해 인라이너에 최대 깊이 제한(`depth < 32`)을 두었는가?
- [ ] 컨버터 인스턴스를 요청마다 새로 만들지 않고 서비스 필드로 캐싱했는가?

### 참고 자료

{% linkpreview "https://docs.spring.io/spring-ai/reference/api/structured-output-converter.html" %}
{% linkpreview "https://ai.google.dev/gemini-api/docs/structured-output" %}

> 본 포스트의 전체 실습 코드는 [GitHub 저장소 (cmsong111/spring-ai-examples/structured-output)](https://github.com/cmsong111/spring-ai-examples/tree/master/structured-output)에서 확인하실 수 있습니다.
