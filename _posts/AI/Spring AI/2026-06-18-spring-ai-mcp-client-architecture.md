---
title: "Spring AI MCP Client를 활용한 Model Context Protocol 도구 연동"
description: "Spring AI 2.0.1 MCP Client로 Streamable HTTP·STDIO 외부 도구를 탐색하고, McpToolFilter 허용 목록으로 파괴적 도구를 차단하며 Gemini에 연동하는 구조를 구현합니다."
date: 2026-06-18 12:00:00 +0900
tags: [spring-ai, gemini, mcp]
alt_url: /en/posts/spring-ai-mcp-client-architecture/
mermaid: true
image:
  path: /assets/images/2026-06-18/mcp-client-test-pass.png
  alt: Spring AI MCP Client 단위 및 STDIO 통합 테스트 통과 콘솔
---

> 단일 애플리케이션 내부에 `@Tool` 빈을 직접 작성하는 방식은 도구의 개수가 늘어나거나 여러 팀이 각자의 도구(DB 조회 도구, 외부 결제 연동 도구, 인프라 배포 도구 등)를 독립적으로 배포할 때 모놀리식 의존성 결합을 발생시킵니다. **Model Context Protocol (MCP)**는 LLM 애플리케이션(호스트/클라이언트)과 외부 도구 제공자(MCP 서버) 간의 통신을 표준 JSON-RPC 기반으로 격리하는 개방형 프로토콜입니다. Spring AI 2.0.1은 **`spring-ai-starter-mcp-client`**를 통해 복잡한 핸드셰이크와 전송 계층을 자동 구성으로 추상화합니다. 본 글에서는 원격 마이크로서비스(Streamable HTTP)와 로컬 CLI(STDIO) 형태의 두 MCP 서버에 동시 연결하고, 보안 필터(`McpToolFilter`)를 적용하여 안전하게 Gemini와 연동하는 실무 기법을 다룹니다.

> **버전 안내 (`Spring AI 2.0.1` · Legacy MCP `2025-06-18` 기준)**: 이 글과 예제 저장소는 `Spring Boot 4.1.1` / `Spring AI 2.0.1` 기준입니다. 최신 `Spring AI 2.1.1`의 **Stateless MCP(`2026-07-28`, `protocol=MODERN`)** 클라이언트 전환과 `client-scope`·Modern STDIO 설정은 [Spring AI 2.1 Session API와 Stateless MCP 마이그레이션 가이드](/posts/spring-ai-2-1-session-api-stateless-mcp-migration/)를 참고하세요.
{: .prompt-info }

---

## MCP Client 아키텍처와 도구 라이프사이클

단일 Spring Boot 서비스 안에 모든 도메인 도구를 `@Tool` 빈으로 직접 넣으면, 주문·결제·게시판처럼 소유 팀과 배포 주기가 다른 기능들이 하나의 코드베이스에 강하게 묶입니다. MCP(Model Context Protocol)는 이 경계를 JSON-RPC 프로토콜로 분리해, 호스트 애플리케이션이 원격 서버의 내부 구현 언어(Java, Go, Python, Node.js)나 도메인 라이브러리를 몰라도 도구를 소비할 수 있게 합니다. (프로토콜 기본 구조는 [MCP 아키텍처 개요 글](/posts/model-context-protocol-mcp-architecture/) 참고)

애플리케이션이 기동하면 Spring AI의 자동 구성이 각 연결 설정마다 `McpSyncClient` 빈을 생성해 JSON-RPC `initialize` 핸드셰이크를 수행하고 서버 메타데이터(`serverInfo`)를 캐싱합니다. 이어서 `SyncMcpToolCallbackProvider`가 연결된 모든 세션에 `tools/list`를 호출해 도구 스키마를 수집하고, 등록된 `McpToolFilter`를 통과한 도구만 스프링 표준 `ToolCallback`으로 래핑해 `ChatClient`에 공급합니다.

```mermaid
flowchart TD
    S["MCP 서버 (Streamable HTTP / STDIO)"] -->|"initialize + tools/list"| C["McpSyncClient 세션"]
    C -->|"원본 도구 목록"| F["McpToolFilter (Fail-Closed 허용 목록)"]
    F -->|"승인 도구만 통과"| P["SyncMcpToolCallbackProvider"]
    P -->|"ToolCallback 스키마 주입"| G["ChatClient + Google Gemini"]
    G -->|"FunctionCall -> tools/call"| S
```

이 구조가 제공하는 핵심 이점은 두 가지입니다:

- **느슨한 결합과 독립 배포**: AI 게이트웨이는 도메인 엔티티나 DB 스키마를 공유하지 않고 JSON-RPC 계약만으로 외부 마이크로서비스의 도구를 호출합니다.
- **클라이언트 측 보안 경계**: 외부 MCP 서버가 업그레이드되면서 `deleteArticle`이나 `cancel_order` 같은 파괴적 도구를 새로 노출하더라도, `McpToolFilter`가 허용 목록에 없는 도구를 모델 입력 단계에서 차단합니다.

---

## 프로젝트 설정과 Streamable HTTP · STDIO 전송 구성

본 실습 코드는 [spring-ai-examples (mcp-client)](https://github.com/cmsong111/spring-ai-examples/tree/master/mcp-client) 모듈을 기반으로 합니다.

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
    implementation("org.springframework.ai:spring-ai-starter-model-google-genai")
    implementation("org.springframework.ai:spring-ai-starter-mcp-client")
    implementation("tools.jackson.module:jackson-module-kotlin")

    testImplementation("org.springframework.boot:spring-boot-starter-test")
    testImplementation("org.jetbrains.kotlin:kotlin-test-junit5")
}
```

### 두 가지 전송 프로토콜 연결 설정 (`application-http.yaml` & `application-stdio.yaml`)

Spring AI는 프로파일과 프로퍼티만으로 원격 HTTP 마이크로서비스와 로컬 CLI 자식 프로세스를 동시에 연결할 수 있습니다. (두 서버의 구현 방식은 [Spring Boot MCP Server(STDIO & WebMVC) 구축 글](/posts/spring-ai-mcp-server-stdio-webmvc/) 참고)

`application-http.yaml`은 원격 `mcp-server-webmvc` 서비스의 Streamable HTTP 엔드포인트(`http://localhost:8092/mcp`)에 연결합니다:

```yaml
spring:
  ai:
    mcp:
      client:
        type: sync
        request-timeout: 30s
        streamable-http:
          connections:
            order-server:
              url: http://localhost:8092
              endpoint: /mcp
```

`application-stdio.yaml`은 `mcp-server-stdio` 실행형 JAR을 자식 프로세스로 직접 fork하여 표준 입출력(`stdin`/`stdout`) 파이프로 통신합니다:

```yaml
spring:
  ai:
    mcp:
      client:
        type: sync
        request-timeout: 30s
        stdio:
          connections:
            article-server:
              command: ${java.home}/bin/java
              args:
                - "-jar"
                - "../mcp-server-stdio/build/libs/mcp-server-stdio-0.1.0.jar"
```

### STDIO vs Streamable HTTP MCP Client 선택 기준

| 비교 항목 | Streamable HTTP | STDIO (자식 프로세스) |
| :--- | :--- | :--- |
| **배포 모델** | 독립 실행되는 원격 마이크로서비스 | 호스트 JVM이 직접 띄우는 로컬 자식 프로세스 |
| **적합한 환경** | 여러 Pod·팀이 공유하는 프로덕션 백엔드 도구 | 로컬 개발 환경, CLI 유틸리티, 데스크톱 에이전트 |
| **수평 확장성** | 로드밸런서 뒤에서 독립 오토스케일링 가능 | 호스트 프로세스 수명주기에 종속, 수평 확장 곤란 |
| **보안·운영 부담** | TLS, 인증 헤더, 타임아웃, 재시도 정책 필요 | 프로세스 고아화 방지, 표준 출력(`stdout`) 로그 오염 차단 필요 |

**언제 MCP Client를 쓰지 말아야 하는가**: 단일 Spring Boot 애플리케이션 내부에서 같은 팀이 관리하는 3~5개의 소규모 `@Tool` 빈만 호출한다면 MCP를 도입할 이유가 없습니다. 로컬 리포지토리 메서드를 JSON-RPC와 HTTP/STDIO 계층으로 감싸면 직렬화 비용, 네트워크 홉, 별도 배포 단위 관리 부담만 늘어납니다. MCP는 팀·언어·배포 경계를 넘는 도구를 여러 AI 호스트가 재사용할 때 가치가 있습니다.

---

## 보안 허용 목록: McpToolFilter로 파괴적 도구 차단하기

외부 MCP 서버가 `deleteArticle`이나 `cancel_order` 같은 쓰기·삭제 도구를 노출하고 있을 때, 모델이 사용자 프롬프트에 이끌려 이를 임의로 호출하지 못하도록 클라이언트 단에서 사전에 차단해야 합니다. `McpToolFilter`를 **기본 거부(Fail-Closed) 허용 목록**으로 등록하면, `initializeResult()?.serverInfo()?.name()`으로 식별된 서버와 명시적으로 매칭되는 도구만 `SyncMcpToolCallbackProvider`에 등록됩니다.

또한 `ChatClient` 빈을 구성할 때 `ObjectProvider<SyncMcpToolCallbackProvider>`를 주입하면, 로컬 단위 테스트에서 MCP 자동 구성을 비활성화(`spring.ai.mcp.client.enabled=false`)해도 빈 주입 오류 없이 애플리케이션 컨텍스트가 깔끔하게 기동합니다.

### config/McpClientConfig.kt

```kotlin
@Configuration
@EnableConfigurationProperties(McpToolSecurityProperties::class)
class McpClientConfig {

    /**
     * 서버별 도구 허용 목록(Allowlist) 필터
     */
    @Bean
    fun mcpToolFilter(properties: McpToolSecurityProperties): McpToolFilter {
        return McpToolFilter { connectionInfo, tool ->
            val serverName = connectionInfo.initializeResult()?.serverInfo()?.name()
            // 허용 목록에 등록된 도구만 통과
            properties.allowedTools[serverName]?.contains(tool.name()) == true
        }
    }

    /**
     * 자동 구성된 MCP 도구 콜백들을 ChatClient 기본 도구로 주입
     */
    @Bean
    fun chatClient(
        builder: ChatClient.Builder,
        mcpToolCallbacks: ObjectProvider<SyncMcpToolCallbackProvider>
    ): ChatClient {
        mcpToolCallbacks.ifAvailable { builder.defaultToolCallbacks(it) }
        return builder
            .defaultSystem("당신은 쇼핑몰 및 사내 게시판 지원 AI입니다. 연동된 MCP 도구를 활용해 정확하게 답변하세요.")
            .build()
    }
}
```

### application.yaml 허용 목록 프로퍼티

```yaml
app:
  mcp:
    allowed-tools:
      article-server:
        - createArticle
        - getArticle
        - listArticles
        - updateArticle
        # deleteArticle 은 제외하여 차단
      order-server:
        - get_order_status
        - list_orders_by_customer
        # cancel_order 는 제외하여 차단
```

![전체 원본 도구 vs 필터링된 허용 도구 비교](/assets/images/2026-06-18/mcp-servers-tools-filtered-curl.png)
_그림 1. 서버가 노출한 원본 도구 목록(/api/mcp/servers) 중 파괴적 도구가 제외되어 Gemini에 전달되는 도구(/api/mcp/tools)_

---

## 실행 및 검증: STDIO 테스트와 원격 도구 호출

### 단위 테스트 및 STDIO 통합 테스트 수행

`mcp-server-stdio` jar를 직접 기동하여 STDIO 핸드셰이크와 보안 필터 동작을 검증합니다:

```bash
./gradlew :mcp-client:test
```

![MCP Client 테스트 통과 콘솔 화면](/assets/images/2026-06-18/mcp-client-test-pass.png)
_그림 2. STDIO 자식 프로세스 핸드셰이크, 도구 필터링, Gemini MCP E2E 테스트 통과 콘솔_

### API 호출 및 원격 도구 호출 확인

```bash
curl -s -X POST http://localhost:8091/api/mcp/chat \
  -H "Content-Type: application/json" \
  -d '{"message": "김남주 고객의 주문 중 배송 중인 건 상품명과 주문번호 알려줘"}' | jq .
```

![MCP Client 자연어 질의 및 네트워크 트레이스 로그](/assets/images/2026-06-18/mcp-client-gemini-chat-curl.png)
_그림 3. Gemini가 원격 order-server의 list_orders_by_customer 도구를 호출하여 생성한 응답_

```json
{
  "answer": "김남주 고객님의 주문 내역을 확인한 결과, '27인치 모니터'(주문번호: ORD-1002)가 현재 한진택배를 통해 배송 중입니다."
}
```

---

## 운영 함정과 프로덕션 체크리스트

> **운영 함정: Kubernetes 환경의 STDIO 자식 프로세스와 동기(`sync`) 타임아웃 고갈**  
> 수평 확장되는 Kubernetes Pod 안에서 STDIO MCP 서버를 띄우면 Pod당 별도 자식 JVM이 생성되어 메모리 사용량이 급증하고, 종료 시그널 처리가 어긋나면 좀비 프로세스가 남을 수 있습니다. 다중 인스턴스 프로덕션에서는 **Streamable HTTP**를 기본으로 채택하고, `type: sync` 클라이언트 사용 시 원격 도구 지연이 Tomcat 워커 스레드를 점유하지 않도록 업스트림 SLA에 맞춘 `request-timeout`을 반드시 지정해야 합니다. 또한 `McpToolFilter`는 모델에게 스키마를 숨길 뿐이므로, 원격 MCP 서버 자체의 인증·인가 검증을 대체할 수 없습니다.
{: .prompt-warning }

프로덕션에 MCP Client를 배포하기 전에 아래 항목을 점검합니다:

- [ ] `connectionInfo.initializeResult()?.serverInfo()?.name()` 기준의 기본 거부(Fail-Closed) `McpToolFilter`를 등록해 파괴적 도구(`delete*`, `cancel*`)를 차단했는가?
- [ ] `spring.ai.mcp.client.request-timeout`(예: `30s`)을 업스트림 서비스 SLA에 맞춰 명시해 느린 원격 도구가 서블릿 스레드를 고갈시키지 않게 했는가?
- [ ] `ChatClient` 구성 시 `ObjectProvider<SyncMcpToolCallbackProvider>`를 사용해 MCP가 꺼진 테스트 슬라이스에서도 정상 기동되는가?
- [ ] 클라이언트 측 필터링과 별개로 원격 MCP 서버 엔드포인트에 인증·권한 검증을 함께 적용했는가?

### 참고 자료

{% linkpreview "https://docs.spring.io/spring-ai/reference/api/mcp/mcp-client-boot-starter-docs.html" %}

{% linkpreview "https://modelcontextprotocol.io/specification/2025-03-26/basic/transports" %}
