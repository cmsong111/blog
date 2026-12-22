---
title: "Spring AI ChatClient와 마크다운 프롬프트 외부화로 구현한 말투 분석 및 변환"
description: "Spring AI ChatClient와 Google GenAI(Gemini)를 연동해 벤더 종속 없는 말투 분석·변환 기능을 설계하고, TransactionTemplate으로 LLM 호출을 DB 트랜잭션 밖으로 분리한 구조를 정리합니다."
date: 2024-08-10 12:00:00 +0900
tags: [spring-boot, spring-ai, gemini, kotlin, prompt-engineering]
alt_url: /en/posts/wanted-be-challenge-spring-ai-writing-tone/
mermaid: true
image:
  path: /assets/images/2024-08-01/wanted-challenge-banner.jpg
  alt: "Spring AI ChatClient 기반 사용자 말투 분석 및 변환"
---

> Spring AI `ChatClient`와 외부 마크다운 프롬프트로 사용자의 말투를 분석·변환하는 기능을 구현하고, `TransactionTemplate`으로 LLM 호출을 DB 트랜잭션 밖으로 분리한 구조를 정리합니다.

> Spring Boot 3.5.16, Kotlin 1.9.25, Java 21, Spring AI 1.1.8(`spring-ai-starter-model-google-genai`) 기준입니다.
{: .prompt-info }

## 도입 배경과 Spring AI 연동 설정

사용자의 최근 게시글과 댓글을 분석해 말투 프로필을 저장하고, 새 초안을 해당 말투로 변환해 주는 기능을 설계했습니다. 구현을 시작하기 전에 세 가지 구조적 원칙을 먼저 고정했습니다.

1. **벤더 비종속성**: Gemini 대신 OpenAI나 Anthropic, 로컬 Ollama로 프로바이더를 교체하더라도 도메인·서비스 코드를 건드리지 않을 것
2. **프롬프트와 로직의 분리**: 긴 한국어 시스템 프롬프트를 Kotlin 멀티라인 문자열에 섞지 않고 외부 마크다운 파일로 관리할 것
3. **DB 커넥션 격리**: 응답에 수 초 이상 걸리는 외부 LLM API 호출 동안 HikariCP 커넥션을 점유하지 않을 것

먼저 `build.gradle.kts`에 Spring AI BOM과 Google GenAI 스타터를 추가합니다. BOM으로 버전을 일괄 관리하면 Spring AI 모듈 간 버전 불일치를 예방할 수 있습니다.

```kotlin
// build.gradle.kts
extra["springAiVersion"] = "1.1.8"

dependencies {
    implementation("org.springframework.ai:spring-ai-starter-model-google-genai")
}

dependencyManagement {
    imports {
        mavenBom("org.springframework.ai:spring-ai-bom:${property("springAiVersion")}")
    }
}
```

`application.yml`에서는 `spring.config.import: optional:file:.env[.properties]`로 프로젝트 루트의 `.env`를 자동 로드합니다. `optional:` 접두사 덕분에 `.env` 파일이 없는 CI나 Docker 컨테이너 환경에서는 오류 없이 OS 환경 변수로 자연스럽게 폴백됩니다. 기본 모델은 `gemini-3.8-flash`로 지정하고, API 키 기본값(`dummy-api-key`)을 두어 실제 키 없이도 통합 테스트의 Spring 컨텍스트가 정상 기동되도록 했습니다. 물론 실제 모델 호출을 실행할 때는 유효한 `GEMINI_API_KEY`와 해당 계정에서 접근 가능한 `GEMINI_MODEL`을 반드시 주입해야 합니다.

```yaml
# src/main/resources/application.yml
spring:
  config:
    import: optional:file:.env[.properties]
  jpa:
    open-in-view: false
  ai:
    google:
      genai:
        api-key: ${GEMINI_API_KEY:dummy-api-key}
        chat:
          options:
            model: ${GEMINI_MODEL:gemini-3.8-flash}
            temperature: 0.7
```

## 벤더 종속을 제거한 ChatClient 설계와 프롬프트 외부화

인프라 계층에서 `GoogleGenAiChatModel`이나 `GoogleGenAiChatOptions` 같은 벤더 전용 클래스를 직접 참조하면 모델 공급자를 바꿀 때 코드 수정이 불가피합니다. 이를 피하기 위해 도메인 계층에는 순수 포트(`WritingToneAnalyzer`, `WritingToneGenerator`)와 `WritingToneDraft`만 두고, 인프라 계층에서도 공통 `ChatClient.Builder`와 `ChatOptions`만 사용했습니다.

| 구분 | 프로바이더 전용 클래스 직접 사용 | `ChatClient.Builder` + 공통 `ChatOptions` |
| :--- | :--- | :--- |
| 프로바이더 교체 | 어댑터 코드 및 import 수정 필요 | 의존성 스타터와 `application.yml`만 교체 |
| 옵션 제어 범위 | 벤더 특화 파라미터 세부 제어 가능 | `temperature`, `topP`, `maxTokens` 등 공통 옵션 |

벤더 고유 기능(예: 특정 모델의 컨텍스트 캐싱 파라미터나 전용 안전 필터 옵션)이 반드시 필요한 상황이 아니라면 공통 추상화를 유지하는 편이 유지보수에 유리합니다. 다만 프로바이더를 바꾸면 동일한 프롬프트와 `temperature` 값에서도 응답 스타일과 JSON 준수율이 달라질 수 있으므로, 교체 시에는 프롬프트 회귀 검증을 함께 거쳐야 합니다. 도메인 모델 역시 웹 요청 DTO나 Spring AI 타입에 의존하지 않도록 순수 값 객체 `WritingToneDraft`로 분리했습니다.

```kotlin
// writing/tone/domain/WritingToneDraft.kt
data class WritingToneDraft(
    val title: String,
    val content: String,
)

// writing/tone/domain/WritingToneAnalyzer.kt
interface WritingToneAnalyzer {
    fun analyze(text: List<String>): String
}

// writing/tone/domain/WritingToneGenerator.kt
interface WritingToneGenerator {
    fun generate(
        draft: WritingToneDraft,
        toneDescription: String,
        tokenLimit: Int = 2000,
    ): WritingToneDraft
}
```

시스템 프롬프트는 `src/main/resources/prompts/writing-tone-analyze.md`와 `writing-tone-generate.md`로 외부화했습니다. 프롬프트를 마크다운 리소스로 빼면 Kotlin 코드 가독성을 해치지 않고, Git Diff에서 프롬프트 튜닝과 로직 수정이 깔끔하게 분리됩니다.

```kotlin
// writing/tone/infrastructure/SpringAiWritingToneAnalyzer.kt
@Component
class SpringAiWritingToneAnalyzer(
    chatClientBuilder: ChatClient.Builder,
    @Value("classpath:prompts/writing-tone-analyze.md")
    systemPromptResource: Resource,
) : WritingToneAnalyzer {
    private val chatClient: ChatClient = chatClientBuilder
        .defaultSystem(systemPromptResource)
        .defaultOptions(
            ChatOptions.builder()
                .temperature(0.7)
                .topP(0.9)
                .build(),
        )
        .build()

    override fun analyze(text: List<String>): String {
        return chatClient.prompt()
            .user(
                """
                다음은 한 사용자가 작성한 글입니다. 이 사용자의 말투와 글쓰기 스타일의 특징을 분석해주세요:

                ${text.joinToString(separator = "\n")}
                """.trimIndent(),
            )
            .call()
            .content()
            ?: throw IllegalStateException("Failed to analyze writing tone")
    }
}
```

## BeanOutputConverter 기반 구조화 JSON 출력

글 변환 API는 결과의 `title`과 본문을 명확히 분리해 반환해야 합니다. `ChatClient`의 `.entity(Class<T>)`를 호출하면 내부적으로 `BeanOutputConverter`가 동작해 Jackson 어노테이션으로 JSON Schema를 생성하고, 이를 프롬프트 포맷 지침에 자동 주입한 뒤 응답 JSON을 지정한 타입으로 역직렬화합니다.

```kotlin
// writing/tone/presentation/request/ArticleWritingForm.kt
@Schema(description = "글 스타일 변환 폼")
data class ArticleWritingForm(
    @field:NotBlank(message = "제목을 입력해주세요")
    @field:Size(max = 255, message = "제목은 255자 이하로 입력해주세요")
    @field:JsonProperty(required = true, value = "title")
    @field:JsonPropertyDescription("변환된 게시글 제목 (255자 이내)")
    val title: String,
    @field:NotBlank(message = "내용을 입력해주세요")
    @field:Size(max = 2000, message = "내용은 2000자 이하로 입력해주세요")
    @field:JsonProperty(required = true, value = "description")
    @field:JsonPropertyDescription("변환된 게시글 본문 내용 (2000자 이내)")
    val content: String,
)
```

`content` 필드의 JSON 키를 `description`으로 매핑하고 `@JsonPropertyDescription`에 길이 제약을 명시해 `prompts/writing-tone-generate.md` 지침과 일치시켰습니다. `SpringAiWritingToneGenerator`는 파싱 결과를 즉시 `WritingToneDraft`로 변환해 도메인 경계를 지킵니다.

```kotlin
// writing/tone/infrastructure/SpringAiWritingToneGenerator.kt
@Component
class SpringAiWritingToneGenerator(
    chatClientBuilder: ChatClient.Builder,
    @Value("classpath:prompts/writing-tone-generate.md")
    systemPromptResource: Resource,
) : WritingToneGenerator {
    private val chatClient: ChatClient = chatClientBuilder
        .defaultSystem(systemPromptResource)
        .build()

    override fun generate(
        draft: WritingToneDraft,
        toneDescription: String,
        tokenLimit: Int,
    ): WritingToneDraft {
        val result = chatClient.prompt()
            .user(
                """
                다음은 사용자가 작성한 글입니다. 이 글을 아래 말투 스타일로 변환해주세요:

                --- style description
                $toneDescription
                --- title
                ${draft.title}
                --- content
                ${draft.content}
                ---
                """.trimIndent(),
            )
            .options(
                ChatOptions.builder()
                    .temperature(0.9)
                    .topP(0.95)
                    .maxTokens(tokenLimit)
                    .build(),
            )
            .call()
            .entity(ArticleWritingForm::class.java)
            ?: throw IllegalStateException("Failed to parse generated writing tone response")

        return WritingToneDraft(title = result.title, content = result.content)
    }
}
```

## TransactionTemplate으로 LLM 호출을 DB 트랜잭션 밖으로 분리하기

`analyzeWritingTone()` 메서드 전체에 `@Transactional`을 걸면 DB 커넥션을 점유한 채 외부 LLM 응답을 수 초 이상 대기하게 됩니다. 동시 요청이 몰리면 HikariCP 커넥션 풀이 고갈되어 일반 API까지 장애가 전파됩니다.

이를 방지하기 위해 `TransactionTemplate`으로 DB 조회·저장 구간만 짧게 감싸고 LLM 호출을 트랜잭션 밖으로 분리했습니다.

```mermaid
flowchart TD
    A["POST /api/v1/writing-tones"] --> B["TX 1: 최근 글·댓글 조회"]
    B -->|"커넥션 반환"| C["Spring AI ChatClient 호출"]
    C -->|"분석 결과 수신"| D["TX 2: WritingTone 저장"]
    D --> E["WritingToneResponse 응답"]
```

```kotlin
// writing/tone/application/WritingToneCommandService.kt
@Service
class WritingToneCommandService(
    private val userRepository: UserRepository,
    private val articleRepository: ArticleRepository,
    private val commentRepository: CommentRepository,
    private val writingToneAnalyzer: WritingToneAnalyzer,
    private val writingToneGenerator: WritingToneGenerator,
    private val writingToneRepository: WritingToneRepository,
    private val transactionTemplate: TransactionTemplate,
) {
    fun analyzeWritingTone(email: String): WritingToneResponse {
        val (userId, texts) = checkNotNull(
            transactionTemplate.execute {
                val user = userRepository.findByEmail(email)
                    ?: throw NotFoundException(User::class.java, mapOf("email" to email))
                val recentPage = PageRequest.of(0, 10, Sort.by(Sort.Direction.DESC, "createdAt"))
                val articles = articleRepository.findByAuthorId(user.id, recentPage).content
                val comments = commentRepository.findByAuthorId(user.id, recentPage).content
                val collected = articles.map { it.title } +
                    articles.map { it.content } +
                    comments.map { it.content }
                if (collected.isEmpty()) {
                    throw BadRequestException("말투를 분석할 게시글 또는 댓글이 존재하지 않습니다.")
                }
                user.id to collected
            },
        )

        val analyzedText = writingToneAnalyzer.analyze(texts)

        return checkNotNull(
            transactionTemplate.execute {
                val saved = writingToneRepository.save(
                    WritingTone(userId = userId, description = analyzedText),
                )
                WritingToneResponse.from(saved)
            },
        )
    }

    fun generateWithWritingTone(
        email: String,
        articleWritingForm: ArticleWritingForm,
    ): ArticleWritingForm {
        val toneDescription = checkNotNull(
            transactionTemplate.execute {
                val user = userRepository.findByEmail(email)
                    ?: throw NotFoundException(User::class.java, mapOf("email" to email))
                writingToneRepository.findByUserId(
                    userId = user.id,
                    pageable = PageRequest.of(0, 1, Sort.by(Sort.Direction.DESC, "createdAt")),
                ).content.firstOrNull()?.description
                    ?: throw NotFoundException(WritingTone::class.java, mapOf("userId" to user.id))
            },
        )

        val generated = writingToneGenerator.generate(
            draft = WritingToneDraft(articleWritingForm.title, articleWritingForm.content),
            toneDescription = toneDescription,
            tokenLimit = 1000,
        )
        return ArticleWritingForm(title = generated.title, content = generated.content)
    }
}
```

이력 조회 전용 `WritingToneQueryService`는 `@Transactional(readOnly = true)`로 분리했고, `WritingToneController`는 `/api/v1/writing-tones` 아래 분석(`POST`), 이력 조회(`GET`), 변환(`POST /generate`) 엔드포인트를 제공합니다.

## 실무 적용 시 주의사항과 정리

LLM 연동 기능을 운영 환경에 올릴 때는 일반 CRUD API와 다른 실패 지점을 미리 방어해야 합니다.

- **`maxTokens`로 인한 JSON 잘림**: `tokenLimit = 1000`처럼 출력 토큰 상한을 좁게 잡으면 모델이 닫는 중괄호(`}`)를 출력하기 전에 응답이 잘려 `BeanOutputConverter` 역직렬화가 실패합니다. 프롬프트의 글자 수 지침과 `maxTokens` 사이에 충분한 여유를 두고, 파싱 실패 시 재시도나 폴백 에러 응답을 정의해야 합니다.
- **OSIV 비활성화(`open-in-view: false`)와 DTO 평탄화**: 트랜잭션 밖으로 JPA 엔티티를 그대로 넘겨 지연 로딩 필드에 접근하면 `LazyInitializationException`이 발생합니다. 첫 번째 `TransactionTemplate` 블록 안에서 필요한 `user.id`와 순수 문자열 리스트만 추출해 반환해야 안전합니다.
- **입력 컨텍스트 상한 제어**: `PageRequest.of(0, 10, ...)`으로 최근 게시글·댓글 개수를 제한해 토큰 비용과 지연 시간 폭증을 방지했습니다. 게시글 본문이 매우 긴 서비스라면 행 수 제한과 함께 총 글자 수 트리밍도 병행하는 편이 안전합니다.

> 주의: `@JsonPropertyDescription`에 기재한 길이 제한(제목 255자, 본문 2,000자)은 모델에 전달하는 힌트일 뿐 강제 제약이 아닙니다. `BeanOutputConverter` 역직렬화가 성공하더라도 빈 문자열이나 길이 초과 응답이 돌아올 수 있으므로, 애플리케이션 경계에서 별도 검증을 반드시 수행해야 합니다.
{: .prompt-warning }

> 외부 LLM 호출을 트랜잭션 밖으로 격리하고 도메인 포트로 벤더 의존성을 차단해 두면, 모델 교체와 트래픽 증가 모두에 유연하게 대응할 수 있습니다.
{: .prompt-tip }

배포 전 점검할 체크리스트는 다음과 같습니다.

- [ ] `maxTokens` 상한이 프롬프트가 요구하는 최대 JSON 응답 길이를 충분히 수용하는지, 잘린 JSON에서 예외 처리가 동작하는지 확인
- [ ] 의도적으로 지연을 준 모델 스텁(Stub)을 연결해 LLM 호출 중 활성 DB 트랜잭션·HikariCP 커넥션이 점유되지 않는지 확인
- [ ] `BeanOutputConverter` 파싱 이후 빈 필드나 길이 초과 응답을 애플리케이션 검증 로직이 걸러내는지 확인
- [ ] CI·로컬 테스트에서는 모델 어댑터를 모킹하고, 프로바이더·모델 변경 시에만 실제 API 통합 검증을 별도 실행

{% linkpreview "https://docs.spring.io/spring-ai/reference/api/chatclient.html" %}
{% linkpreview "https://docs.spring.io/spring-ai/reference/api/structured-output-converter.html" %}
