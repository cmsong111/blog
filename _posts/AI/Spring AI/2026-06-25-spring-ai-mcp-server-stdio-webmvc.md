---
title: "Spring Boot 애플리케이션의 MCP Server(STDIO / Streamable HTTP) 구축"
description: "Spring AI 2.0.1로 Spring Boot 앱을 MCP 서버(STDIO·Streamable HTTP)로 구축해 @McpTool·@McpResource 비즈니스 기능을 외부 에이전트에 노출합니다."
date: 2026-06-25 12:00:00 +0900
tags: [spring-ai, spring-boot, mcp]
alt_url: /en/posts/spring-ai-mcp-server-stdio-webmvc/
mermaid: true
image:
  path: /assets/images/2026-06-25/mcp-servers-build-and-test-pass.png
  alt: Spring Boot MCP Server STDIO 및 WebMVC 빌드/테스트 통과 콘솔
---

> 앞선 포스트에서 스프링 부트가 외부 MCP 서버의 도구를 소비하는 **MCP Client**를 다루었다면, 이번에는 반대로 **"우리가 보유한 스프링 부트 사내 시스템(주문 도메인, 게시판, ERP DB 등)을 AI 에이전트가 호출할 수 있는 MCP Server로 노출하는 방법"**을 살펴봅니다. Spring AI 2.0.1은 로컬 개발 환경용 프로세스 파이프 방식인 **STDIO 전송**(`spring-ai-starter-mcp-server`)과 엔터프라이즈 마이크로서비스 배포용 표준 프로토콜인 **WebMVC Streamable HTTP 전송**(`spring-ai-starter-mcp-server-webmvc`)을 공식 지원합니다. 본 글에서는 두 방식의 서버 구축과 **`@McpTool`**, **`@McpResource`** 어노테이션 기반 엔드포인트 설계법을 구현해 봅니다.

> **버전 안내 (`Spring AI 2.0.1` · Legacy MCP `2025-06-18` 기준)**: 이 글의 `@McpTool`·`@McpResource` 빈 작성법은 `2.1.1`에서도 그대로 유지되지만, 예제 저장소와 `Mcp-Session-Id` 핸드셰이크는 `Spring AI 2.0.1` 기준입니다. 최신 `Spring AI 2.1.1` 전환은 [Spring AI 2.1 Session API와 Stateless MCP 마이그레이션 가이드](/posts/spring-ai-2-1-session-api-stateless-mcp-migration/)를, **Stateless MCP(`2026-07-28`)** 필수 규격은 [MCP 2026-07-28 스펙 필수 요구사항 체크리스트](/posts/mcp-spec-mandatory-requirements-checklist/)를 참고하세요.
{: .prompt-info }

---

## 두 가지 MCP 서버 아키텍처 비교

앞서 [Spring AI MCP Client 구축 글](/posts/spring-ai-mcp-client-architecture/)에서 Spring Boot가 외부 도구를 소비하는 측을 다루었다면, 이번에는 반대로 사내 시스템을 MCP 서버로 노출할 때 어떤 전송 계층을 선택할지부터 정리합니다.

```mermaid
flowchart TD
    subgraph StdioArch["STDIO 서버 (mcp-server-stdio)"]
        Client1["Claude Desktop / CLI 에이전트"]
        SubProcess["자식 프로세스 (java -jar app.jar)"]
        Client1 -->|"stdin / stdout 파이프"| SubProcess
    end
    subgraph HttpArch["Streamable HTTP 서버 (mcp-server-webmvc)"]
        Client2["Cursor / 사내 AI 포털 / MCP Client"]
        TomcatServer["Spring Boot 4.1 내장 Tomcat (8092)"]
        Client2 -->|"HTTP POST/GET /mcp (Mcp-Session-Id)"| TomcatServer
    end
```

| 구분 | STDIO (`mcp-server-stdio`) | Streamable HTTP (`mcp-server-webmvc`) |
| :--- | :--- | :--- |
| **통신 방식** | 프로세스 표준 입출력 (`stdin`/`stdout`) | 단일 HTTP 엔드포인트 (`POST`/`GET /mcp`) |
| **적합한 환경** | 로컬 개발 도구 (Claude Desktop, 로컬 CLI) | 운영 마이크로서비스, 사내 공유 AI 서버 |
| **스타터** | `spring-ai-starter-mcp-server` | `spring-ai-starter-mcp-server-webmvc` |
| **세션 관리** | 자식 프로세스 라이프사이클에 종속 | `Mcp-Session-Id` 헤더 기반 멀티 세션 |
| **인증 및 네트워크** | 로컬 OS 사용자 권한 상속 | Spring Security, TLS, API 게이트웨이 적용 가능 |

**언제 MCP 서버를 쓰지 말아야 하는가**: 단일 프런트엔드나 입력 형식이 고정된 사내 배치 파이프라인만 호출하는 백엔드라면 일반 REST API가 테스트·캐싱·버전 관리 면에서 훨씬 단순합니다. MCP 서버는 Cursor, Claude Desktop, Claude Code, 사내 에이전트 허브 등 **여러 AI 클라이언트가 도메인 기능을 표준 프로토콜([MCP 프리미티브](/posts/mcp-primitives-tools-resources-prompts/))로 동적 탐색·호출**해야 할 때 가치가 있습니다.

---

## WebMVC Streamable HTTP MCP Server 구축

운영 환경에서 다수의 AI 클라이언트가 공유할 수 있는 마이크로서비스형 서버를 구축합니다.

### build.gradle.kts

```kotlin
plugins {
    kotlin("jvm") version "2.3.21"
    kotlin("plugin.spring") version "2.3.21"
    id("org.springframework.boot") version "4.1.1"
    id("io.spring.dependency-management") version "1.1.7"
}

dependencies {
    implementation("org.springframework.boot:spring-boot-starter-web")
    implementation("org.springframework.ai:spring-ai-starter-mcp-server-webmvc")
    implementation("tools.jackson.module:jackson-module-kotlin")

    testImplementation("org.springframework.boot:spring-boot-starter-test")
    testImplementation("org.jetbrains.kotlin:kotlin-test-junit5")
}
```

### application.yaml

최신 MCP 표준인 `streamable` 프로토콜을 활성화하고 엔드포인트를 `/mcp`로 지정합니다:

```yaml
server:
  port: 8092

spring:
  application:
    name: mcp-server-webmvc
  ai:
    mcp:
      server:
        name: order-server
        version: 0.1.0
        type: sync
        protocol: streamable     # streamable(기본값) | sse | stateless
        streamable-http:
          mcp-endpoint: /mcp
```

내부적으로 `spring-ai-starter-mcp-server-webmvc`는 `/mcp` 경로에 `RouterFunction`을 자동 등록합니다. 클라이언트가 `POST /mcp`로 `"method": "initialize"`를 보내면 서버가 세션을 생성해 `Mcp-Session-Id` 응답 헤더로 UUID를 발급하고 `tools`·`resources`·`prompts` 역량을 협상합니다. 이후의 `tools/list`, `tools/call`, `resources/read` 요청은 이 헤더를 실어 보내 세션별 상태를 유지합니다.

### @McpTool과 @McpResource 어노테이션 정의

스프링 빈에 `@McpTool`과 `@McpResource`를 선언하면 Spring AI 어노테이션 스캐너가 부팅 시 자동으로 MCP 기능으로 등록합니다:

```kotlin
package io.github.cmsong111.mcp_server_webmvc.tools

import io.github.cmsong111.mcp_server_webmvc.domain.Order
import io.github.cmsong111.mcp_server_webmvc.repository.OrderRepository
import org.springframework.ai.mcp.annotation.McpResource
import org.springframework.ai.mcp.annotation.McpTool
import org.springframework.ai.mcp.annotation.McpToolParam
import org.springframework.stereotype.Component

@Component
class OrderTools(
    private val orderRepository: OrderRepository
) {

    // 1. 단건 주문 조회 도구 (readOnlyHint 메타데이터 명시)
    @McpTool(
        name = "get_order_status",
        description = "주문번호로 주문 상세와 현재 배송 상태를 조회합니다.",
        annotations = McpTool.McpAnnotations(readOnlyHint = true)
    )
    fun getOrderStatus(
        @McpToolParam(description = "조회할 주문번호 (예: ORD-1002)", required = true) orderId: String
    ): Order {
        return orderRepository.findById(orderId)
            ?: throw IllegalArgumentException("주문번호 '$orderId'에 해당하는 주문이 없습니다.")
    }

    // 2. 주문 취소 도구 (destructiveHint 메타데이터 명시)
    @McpTool(
        name = "cancel_order",
        description = "주문을 취소합니다. 이미 배송된 주문은 취소할 수 없습니다.",
        annotations = McpTool.McpAnnotations(destructiveHint = true)
    )
    fun cancelOrder(
        @McpToolParam(description = "취소할 주문번호", required = true) orderId: String,
        @McpToolParam(description = "취소 사유", required = true) reason: String
    ): Order {
        return orderRepository.cancel(orderId, reason)
    }

    // 3. URI 템플릿 기반 리소스 노출
    @McpResource(
        uri = "order://{orderId}",
        name = "order-detail-resource",
        description = "주문 번호에 대응하는 주문 텍스트 리소스"
    )
    fun orderResource(orderId: String): String {
        val order = orderRepository.findById(orderId) ?: return "주문 없음"
        return "주문번호: ${order.orderId}, 상품: ${order.item}, 상태: ${order.status}"
    }
}
```

> **안전성 힌트 (`readOnlyHint` & `destructiveHint`)**: Claude Desktop이나 Cursor 같은 AI 클라이언트는 `destructiveHint = true`로 마킹된 도구(`cancel_order`)를 호출하기 전에 사용자 승인([HITL](/posts/human-in-the-loop-hitl-and-agent-safety/))을 요청합니다. 다만 이 힌트는 클라이언트 UI에 대한 권고 사항일 뿐이므로, 실제 운영 환경에서는 서버 측 인증·인가를 반드시 별도로 강제해야 합니다.
{: .prompt-tip }

---

## STDIO MCP Server 구축 및 패키징

Claude Desktop 등 로컬 도구에서 직접 실행할 수 있는 STDIO 서버는 `spring-ai-starter-mcp-server`를 사용합니다:

### config 및 서비스 구현

```kotlin
@Component
class ArticleService(
    private val articleRepository: ArticleRepository
) {

    @Tool(description = "새로운 아티클(게시글)을 생성합니다.")
    fun createArticle(form: ArticleCreateForm): Article {
        return articleRepository.save(Article.create(form.title, form.content, form.author))
    }

    @Tool(description = "모든 아티클을 목록으로 반환합니다.")
    fun listArticles(): List<Article> = articleRepository.findAll()

    @Tool(description = "아티클을 삭제합니다.")
    fun deleteArticle(id: Long): Boolean = articleRepository.deleteById(id)
}
```

### jar 빌드 및 Claude Desktop 연동

STDIO 서버는 표준 입출력을 오염시키지 않도록 로깅을 `stderr`나 파일로 격리해야 합니다. `./gradlew :mcp-server-stdio:bootJar`로 빌드한 후 `claude_desktop_config.json`에 등록합니다:

```json
{
  "mcpServers": {
    "article-server": {
      "command": "/usr/bin/java",
      "args": [
        "-jar",
        "/path/to/spring-ai-examples/mcp-server-stdio/build/libs/mcp-server-stdio-0.1.0.jar"
      ]
    }
  }
}
```

---

## 실행 및 검증

### 단위 테스트 및 통합 테스트 수행

두 서버 모듈의 전체 단위 및 프로토콜 검증 테스트를 실행합니다:

```bash
./gradlew :mcp-server-stdio:test :mcp-server-webmvc:test
```

![MCP Server 전체 테스트 통과 콘솔](/assets/images/2026-06-25/mcp-servers-build-and-test-pass.png)
_그림 1. mcp-server-stdio 및 mcp-server-webmvc 프로토콜 테스트 통과 화면_

### curl로 Streamable HTTP JSON-RPC 핸드셰이크 호출

MCP 클라이언트 없이 순수 `curl` 명령어로 프로토콜 핸드셰이크와 세션 발급을 확인합니다:

```bash
curl -i -X POST http://localhost:8092/mcp \
  -H "Content-Type: application/json" \
  -H "Accept: application/json, text/event-stream" \
  -d '{
    "jsonrpc": "2.0",
    "id": 1,
    "method": "initialize",
    "params": {
      "protocolVersion": "2025-06-18",
      "clientInfo": {"name": "curl-agent", "version": "1.0"}
    }
  }'
```

![JSON-RPC initialize 핸드셰이크 및 세션 ID 발급 콘솔](/assets/images/2026-06-25/mcp-streamable-http-handshake-curl.png)
_그림 2. HTTP 200 OK와 함께 Mcp-Session-Id 세션 헤더가 발급된 초기화 응답_

### 발급된 세션으로 tools/call 원격 실행

```bash
curl -s -X POST http://localhost:8092/mcp \
  -H "Content-Type: application/json" \
  -H "Mcp-Session-Id: 9f72b380-41da-4589-9a21-99521ef32091" \
  -d '{
    "jsonrpc": "2.0",
    "id": 2,
    "method": "tools/call",
    "params": {
      "name": "get_order_status",
      "arguments": {"orderId": "ORD-1002"}
    }
  }' | jq .
```

![도구 실행 JSON-RPC 응답 콘솔](/assets/images/2026-06-25/mcp-server-tools-call-curl.png)
_그림 3. Spring Boot가 실행한 OrderTools의 결과 JSON이 MCP text 콘텐츠로 반환된 응답_

---

## 외부 AI 클라이언트 연동 가이드

- **Cursor (`~/.cursor/mcp.json`)**:
  ```json
  {
    "mcpServers": {
      "order-server": { "url": "http://localhost:8092/mcp" }
    }
  }
  ```
- **Claude Code**:
  ```bash
  claude mcp add --transport http order-server http://localhost:8092/mcp
  ```

---

## 운영 함정과 프로덕션 체크리스트

> **운영 함정: 로드밸런서 뒤의 상태 저장(Stateful) 세션과 STDIO 출력 오염**  
> `protocol: streamable`은 기본적으로 활성 `Mcp-Session-Id` 상태를 JVM 인메모리에 저장합니다. 다중 인스턴스(Pod)로 수평 확장한 뒤 로드밸런서에 `Mcp-Session-Id` 기반 Sticky Session을 설정하지 않으면, `initialize`를 처리한 인스턴스와 다른 인스턴스로 `tools/call`이 라우팅되어 알 수 없는 세션 오류가 발생합니다. 서버 주도 알림(Server-initiated notification)이 필요 없다면 `protocol: stateless` 전환을 검토하세요. 또한 STDIO 서버에서는 `spring.main.banner-mode=off`와 `stderr`/파일 로깅 격리를 빠뜨리면 Spring 배너나 `INFO` 로그 한 줄만으로 JSON-RPC 스트림이 즉시 깨집니다.
{: .prompt-warning }

프로덕션에 Spring Boot MCP 서버를 배포하기 전에 아래 항목을 점검합니다:

- [ ] **STDOUT 완전 격리 (STDIO)**: 스프링 배너를 비활성화하고 Logback 출력을 `stderr` 또는 파일로 고정해 `stdout`에 JSON-RPC 프레임 외 어떤 텍스트도 섞이지 않게 했는가?
- [ ] **안전성 힌트 + 서버 측 인가**: 쓰기·삭제 도구에 `destructiveHint = true`를 표기하고, HTTP 엔드포인트에는 Spring Security 기반 인증·RBAC을 강제했는가?
- [ ] **구체적인 파라미터 설명**: 모든 `@McpToolParam`에 실제 입력 형식 예시(예: `ORD-1002`)를 적어 모델의 인자 추측 오류를 줄였는가?
- [ ] **다중 인스턴스 세션 토폴로지**: 수평 확장 환경에서 `Mcp-Session-Id` Sticky Routing을 구성하거나 `stateless` 모드를 적용했는가?

### 참고 자료

{% linkpreview "https://docs.spring.io/spring-ai/reference/api/mcp/mcp-server-boot-starter-docs.html" %}

{% linkpreview "https://modelcontextprotocol.io/specification/2025-03-26/basic/transports" %}
