---
title: "Spring AI STDIO MCP 서버 구축 예제와 @Tool 등록 방법"
description: "Spring AI로 STDIO 방식의 MCP(Model Context Protocol) 서버를 Kotlin으로 구현하고 @Tool·ToolCallbackProvider 등록, JSON-RPC 설정, Spring AI 2.0.x @McpTool 전환 포인트를 정리합니다."
date: 2025-11-03 12:00:00 +0900
tags: [spring-boot, spring-ai, mcp, ai]
alt_url: /en/posts/spring-ai-mcp/
---

> Spring AI 2.0.1 기준의 `@McpTool`·`@McpResource` 어노테이션과 STDIO / Streamable HTTP 전송을 모두 다루는 최신 정리는 [Spring Boot 애플리케이션의 MCP Server(STDIO / Streamable HTTP) 구축](/posts/spring-ai-mcp-server-stdio-webmvc/) 글을 참고하세요.
{: .prompt-info }

> Spring AI의 MCP(Model Context Protocol) 서버를 STDIO 방식으로 구성해 게시글 CRUD를 LLM이 호출할 수 있는 도구(Tool)로 노출하는 예제입니다. Kotlin 기반 `@Tool` 등록, STDIO JSON-RPC 설정, JAR 빌드 및 클라이언트 검증 과정과 Spring AI 2.0.x 전환 시 주의사항을 정리합니다.

## STDIO MCP 서버를 선택하는 기준

Claude Desktop이나 로컬 IDE 에이전트에서 사내·로컬 데이터를 조회하거나 수정할 때, 별도 REST 래퍼 대신 MCP 서버로 기존 Spring 서비스 메서드를 노출할 수 있습니다. STDIO 전송은 MCP 호스트가 Spring Boot 실행 JAR를 자식 프로세스로 띄워 `stdin`/`stdout`으로 JSON-RPC 2.0 메시지를 주고받으므로 포트 충돌이나 TLS 설정 부담이 없습니다.

| 전송 방식 | 적합한 환경 | 프로세스 모델 | 주요 트레이드오프 |
| :--- | :--- | :--- | :--- |
| **STDIO** | 로컬 CLI·IDE 에이전트, 개인 개발 도구 | 호스트가 클라이언트마다 JAR 프로세스 실행 | `stdout`에 일반 로그가 섞이면 JSON-RPC 파싱 실패 |
| **Streamable HTTP** | 팀 공용 서비스, 멀티 테넌트 API | 상시 실행 웹 서버(`POST/GET /mcp`) | 인증·CORS·네트워크 배포 구성 필요 |

여러 사용자가 하나의 서버 인스턴스를 공유하거나 원격 Kubernetes 클러스터에 배포해야 한다면 STDIO 대신 Streamable HTTP 방식을 선택해야 합니다.

## 준비 사항
- JDK, Gradle 설정이 된 Spring Boot 프로젝트
- Spring AI의 MCP 서버 의존성 (`ToolCallbackProvider`, `MethodToolCallbackProvider`, `@Tool`)
- STDIO 방식으로 MCP 서버를 실행할 수 있는 로컬 MCP 호스트(Claude Desktop, IDE 에이전트 등)

## 핵심 아이디어
Spring Bean으로 ToolCallbackProvider를 등록하고, @Tool 어노테이션으로 툴 메서드를 정의하면 MCP를 통해 LLM이 해당 툴을 호출할 수 있습니다. 이 예제는 게시글(Article) CRUD를 툴로 노출합니다.

## 설정 및 주요 코드

### MCP용 ToolCallbackProvider 등록 (Kotlin)
```kotlin
@Configuration
class MCPConfig(
  private val articleService: ArticleService
) {
  @Bean
  fun myTools(): ToolCallbackProvider {
    return MethodToolCallbackProvider.builder().toolObjects(articleService).build()
  }
}
```

### ArticleService: @Tool로 노출되는 메서드들
```kotlin
import org.springframework.ai.tool.annotation.Tool
import org.springframework.stereotype.Component

@Component
class ArticleService(
  private val articleRepository: ArticleRepository
) {

  @Tool(description = "새로운 아티클(게시글)을 생성합니다.")
  fun createArticle(articleCreateForm: ArticleCreateForm): Article {
    return articleRepository.save(
      Article.create(
        title = articleCreateForm.title,
        content = articleCreateForm.content,
        author = articleCreateForm.author,
      )
    )
  }

  @Tool(description = "아이디로 아티클을 조회합니다. 존재하지 않으면 null을 반환합니다.")
  fun getArticle(id: Long): Article? {
    return articleRepository.findById(id).orElse(null)
  }

  @Tool(description = "모든 아티클을 목록으로 반환합니다.")
  fun listArticles(): List<Article> {
    return articleRepository.findAll()
  }

  @Tool(description = "아티클을 수정합니다. id로 기존 아티클을 찾아 title/content를 갱신합니다.")
  fun updateArticle(form: ArticleUpdateForm): Article {
    val article = articleRepository.findById(form.id)
      .orElseThrow { IllegalArgumentException("Article with id=${form.id} not found") }

    article.update(
      title = form.title,
      content = form.content,
    )

    return articleRepository.save(article)
  }

  @Tool(description = "아티클을 삭제합니다. 성공하면 true를 반환합니다.")
  fun deleteArticle(id: Long): Boolean {
    if (!articleRepository.existsById(id)) return false
    articleRepository.deleteById(id)
    return true
  }
}
```

### 요청 바디 모델 예시 (Kotlin / Jackson)

Kotlin `data class` 파라미터에 `val title: String = ""`처럼 기본값을 주지 않으면 MCP JSON 역직렬화 시 오류가 발생할 수 있습니다. MCP 도구 콜백이 사용하는 내부 `ObjectMapper`에 `jackson-module-kotlin`이 등록되지 않았을 때 Jackson이 기본 생성자(no-arg constructor)로 DTO 인스턴스를 만들려다 실패하기 때문입니다. 모든 프로퍼티에 기본값을 두면 Kotlin 바이트코드에 기본 생성자가 함께 생성되어 역직렬화 오류를 피할 수 있습니다.

```kotlin
import com.fasterxml.jackson.annotation.JsonIgnoreProperties
import com.fasterxml.jackson.annotation.JsonProperty
import com.fasterxml.jackson.annotation.JsonPropertyDescription

@JsonIgnoreProperties(ignoreUnknown = true)
data class ArticleCreateForm(

  @field:JsonProperty("title", required = true)
  @field:JsonPropertyDescription("새 아티클의 제목입니다. (예: 'Spring AI 사용법')")
  val title: String = "",

  @field:JsonProperty("content", required = true)
  @field:JsonPropertyDescription("아티클의 본문 내용입니다. Markdown 형식을 지원할 수 있습니다.")
  val content: String = "",

  @field:JsonProperty("author", required = true)
  @field:JsonPropertyDescription("아티클 작성자의 이름 또는 닉네임입니다. (예: 'Gemini')")
  val author: String = "",
)
```

## 빌드 및 MCP 서버(STDIO) 설정

### application.yml 설정

main에서 web-application-type을 none으로 설정하고, spring.ai.mcp.server 항목에 STDIO 설정을 추가합니다.
추가적으로, 스프링에서 로그가 출력되지 않도록 banner-mode를 off로 설정합니다. (클로드 실행시 불필요한 출력 방지)

```yaml
spring:
  application:
    name: article-server

  main:
    web-application-type: none
    banner-mode: off

  ai:
    mcp:
      server:
        name: article-server
        version: 0.0.1-SNAPSHOT
        stdio: true

```

> STDIO 모드에서는 `stdout`이 JSON-RPC 프로토콜 전용 통로로 쓰입니다. `banner-mode: off`와 함께 콘솔 로그 출력을 끄거나 `stderr`/파일로 돌리지 않으면 단 한 줄의 `println()`이나 로그만 출력되어도 MCP 연결이 즉시 끊깁니다.
{: .prompt-warning }

프로젝트 빌드:
```bash
./gradlew bootJar
```

MCP 서버 설정 파일 (JSON, 예: mcp-config.json)
```json
{
  "mcpServers": {
    "article-server": {
      "type": "stdio",
      "command": "java",
      "args": [
        "-jar",
        "./spring-mcp-example-0.0.1-SNAPSHOT.jar"
      ]
    }
  }
}
```

위 설정은 MCP 컨트롤러가 자식 프로세스로 해당 JAR를 STDIO로 실행하여 JSON 입출력을 통해 통신하도록 합니다.

## 동작 확인 (스크린샷)
사용 가능한 MCP 도구들 확인  
![MCP 연결 확인](/assets/images/2025-11-03/screenshot_0.png)
_그림 1. MCP 클라이언트에 등록된 `ArticleService`의 게시글 CRUD 도구 5종 목록._

게시글 생성 및 수정 요청  
![게시글 생성/수정](/assets/images/2025-11-03/screenshot_1.png)
_그림 2. 자연어 프롬프트로 `createArticle`과 `updateArticle` 도구를 호출한 실행 결과._

게시글 조회 및 삭제 요청  
![게시글 조회/삭제](/assets/images/2025-11-03/screenshot_2.png)
_그림 3. `getArticle`로 수정된 게시글을 조회하고 `deleteArticle`을 호출한 실행 결과._

게시글 삭제 확인  
![게시글 삭제 확인](/assets/images/2025-11-03/screenshot_3.png)
_그림 4. `deleteArticle` 실행 후 `listArticles`로 게시글 삭제를 확인한 결과._

## Spring AI 2.0.x 전환 포인트 및 실무 체크리스트

Spring AI 1.x 초기 예제에서 **Spring AI 2.0.1** 기반으로 확장할 때는 다음 변경점과 운영 항목을 함께 점검합니다.

- **전용 스타터와 `@McpTool` 어노테이션**: Spring AI 2.0.1에서는 `spring-ai-starter-mcp-server`(STDIO)와 `spring-ai-starter-mcp-server-webmvc`(Streamable HTTP) 스타터와 함께 `@McpTool`, `@McpResource` 기반 선언을 지원합니다.
- **절대 경로 JAR 지정**: `mcp-config.json`의 `./spring-mcp-example-0.0.1-SNAPSHOT.jar` 같은 상대 경로는 MCP 호스트의 작업 디렉터리에 따라 실행에 실패할 수 있으므로 절대 경로를 사용합니다.
- **파괴적 도구 보호**: `deleteArticle`처럼 데이터를 삭제하는 도구는 승인 직후 실행되므로 실무 DB 연동 시 소프트 삭제나 추가 확인 절차를 둡니다.

관련 후속 심화 글:
- [Spring Boot 애플리케이션의 MCP Server(STDIO / Streamable HTTP) 구축](/posts/spring-ai-mcp-server-stdio-webmvc/)
- [Spring AI MCP Client 아키텍처와 외부 도구 연동](/posts/spring-ai-mcp-client-architecture/)

## 참고 링크
실습에 사용한 공식 문서와 예제 저장소:
- 공식 문서: 
  {% linkpreview "https://docs.spring.io/spring-ai/reference/api/mcp/mcp-overview.html" %}
- GitHub 예제 코드: 
  {% linkpreview "https://github.com/cmsong111/spring-ai-mcp-example" %}
