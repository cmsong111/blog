---
title: "Spring AI 2.1 Session API와 Stateless MCP 마이그레이션 가이드"
description: "Spring AI 2.0.1에서 2.1.1(Spring Boot 4.2.1)로 업그레이드할 때 ChatMemory의 Session API 전환, Stateless MCP(2026-07-28) 적용, CVE 16건과 실무 주의점을 정리합니다."
date: 2026-12-20 12:00:00 +0900
tags: [spring-ai, spring-boot, mcp, llm]
alt_url: /en/posts/spring-ai-2-1-session-api-stateless-mcp-migration/
mermaid: true
---

> Spring AI `2.1.0 GA`(2026년 11월)와 첫 유지보수 릴리스 `2.1.1`(2026년 12월 18일)은 단순한 기능 추가가 아니라 **에이전트 하네스(Agent Harness)** 중심의 구조 전환입니다. 기존 `ChatMemory`가 폐기 예고되고 **Session API(컴팩션·리콜)**가 들어왔으며, MCP는 세션 없는 **Stateless `2026-07-28`("Modern") 스펙**으로 재설계되었습니다. 기존 `2.0.1` 기반 코드에서 `2.1.1`로 안전하게 넘어가는 핵심 변경점과 실무 함정을 정리합니다.

> 본 문서는 **Spring AI 2.1.1** (`Spring Boot 4.2.1`, `MCP Java SDK 2.2.1`, `Google GenAI Java SDK 2.7.0`) 공식 릴리스 노트와 Spring AI 2.1 Reference Documentation 기준으로 작성했습니다. 코드 스니펫은 공식 API 시그니처를 반영한 구성 예시로 별도 런타임 실행 검증은 수행하지 않았으며, 실제 프로젝트 적용 시 Spring Boot 4.2.1 업그레이드 노트와 함께 통합 테스트를 수행해야 합니다.
{: .prompt-info }

## 1. 왜 지금 Spring AI `2.1.1`로 올라가야 하는가

기존 시리즈에서 다룬 [MessageChatMemoryAdvisor와 Redis 멀티턴 세션 관리](/posts/spring-ai-chat-memory-redis-gemini/)와 [MCP Client](/posts/spring-ai-mcp-client-architecture/)·[MCP Server 구축](/posts/spring-ai-mcp-server-stdio-webmvc/)은 모두 `Spring AI 2.0.1` + `Spring Boot 4.1.1` 기준이었습니다. `2.1.0 GA`와 `2.1.1`에서는 버전 의존성과 보안 패치 규모가 크기 때문에 업그레이드 시점을 명확히 잡는 편이 좋습니다.

| 영역 | `2.0.1` (기존 시리즈 기준) | `2.1.1` (2026년 12월 최신) | 실무 영향 |
| :--- | :--- | :--- | :--- |
| **기반 프레임워크** | Spring Boot `4.1.1` | Spring Boot `4.2.1` | Boot 4.2와 동반 업그레이드 필요 |
| **대화 메모리** | `ChatMemory` + `MessageChatMemoryAdvisor` | **`Session API`** (`ChatMemory` Deprecated, 3.0 제거) | 턴 경계 컴팩션 + 과거 턴 키워드 리콜 지원 |
| **MCP 프로토콜** | Legacy(`2025-06-18`/`11-25`, 세션 기반) | **Modern(`2026-07-28`, Stateless)** 병행 지원 | `Mcp-Session-Id` 제거, 2.1.1에서 Modern STDIO 추가 |
| **주요 SDK** | MCP SDK 2.1.x / GenAI SDK 1.x | **MCP SDK `2.2.1`** / **GenAI SDK `2.7.0`** | GenAI 수동 `Client` 기본값 `v1` 변경 주의 |
| **보안 패치** | 미패치 CVE 다수 | **`2.1.0` 13건 + `2.1.1` 3건 = 총 16건 CVE 패치** | Redis 메모리·MCP 서버 관련 취약점 포함 |

특히 기존에 Redis ChatMemory, PDF 리더, WebMVC MCP 서버를 운영 중이라면 다음 CVE 4건은 바로 확인해야 합니다.

- **`CVE-2026-59348`**: `RedisChatMemoryRepository` 쿼리 메서드의 불완전한 이스케이프 취약점 (`2.1.0` / `2.0.3` 패치)
- **`CVE-2026-59490`**: MCP Server Streamable HTTP 스타터의 세션 유휴 타임아웃 및 최대 세션 수 제한 누락 (`2.1.1` / `2.0.4` 패치)
- **`CVE-2026-59491`**: `ParagraphPdfDocumentReader`의 악의적 PDF 입력에 대한 DoS 취약점 (`2.1.1` / `2.0.4` 패치)
- **`CVE-2026-59493`**: WebMVC MCP 전송 계층에서 크기 제한 없는 요청 본문으로 인한 원격 힙 고갈 취약점 (`2.1.1` / `2.0.4` 패치)

## 2. `ChatMemory`에서 `Session API`로: 컴팩션과 리콜

`2.0.x`의 `ChatMemory`는 `conversationId`별 평면 메시지 리스트(`List<Message>`)에 불과했습니다. 대화가 길어져 `MessageWindowChatMemory`가 오래된 메시지를 잘라낼 때 도구 호출(`ToolCall`)과 도구 결과(`ToolResult`) 쌍이 어긋날 위험이 있었고, 한 번 윈도우 밖으로 밀려난 맥락은 영구히 사라졌습니다.

Spring AI `2.1`은 기존 `ChatMemory`와 관련 어드바이저·저장소를 `3.0.0` 제거 대상으로 폐기 예고했습니다(단, `VectorStoreChatMemoryAdvisor`는 시맨틱 리콜 대체재가 아직 없어 당분간 유지됩니다). 그 자리를 대체하는 **Session API**는 대화를 **Append-Only `SessionEvent` 로그**로 기록하고, 프롬프트 조립 시점에 활성 뷰(Active View)만 투영(Projection)합니다.

```mermaid
flowchart TD
    A["사용자 요청 + sessionId"] --> B["SessionAdvisors (로그에서 활성 뷰 투영)"]
    B --> C{"TurnCountTrigger 초과?"}
    C -->|"초과"| D["WindowCompactionStrategy (턴 경계 절단 + 요약 append)"]
    C -->|"유지"| E["ChatModel 호출 (MessagePart 순서 보존)"]
    D --> E
    E -->|"과거 맥락 필요 시"| F["SessionRecallTools (전체 로그 키워드 검색)"]
```

### 핵심 구성 코드 (`spring-ai-starter-model-session-jdbc`)

`ChatMemory`와 달리 **기본 세션 ID가 존재하지 않으므로**(서로 다른 사용자 대화가 조용히 합쳐지는 사고 방지), 매 요청마다 `sessionId`를 명시해야 합니다.

```java
@Bean
ChatClient chatClient(ChatModel chatModel, SessionService sessionService) {
    return ChatClient.builder(chatModel)
        .defaultAdvisors(SessionAdvisors.builder(sessionService)
            .compaction(
                new TurnCountTrigger(20),
                WindowCompactionStrategy.builder().lastTurns(10).build()
            )
            .build())
        .defaultTools(SessionRecallTools.builder(sessionService).build())
        .build();
}

String answer = chatClient.prompt()
    .user("지난주 인보이스 승인 기준을 뭐라고 합의했지?")
    .advisors(SessionAdvisors.session(sessionId))
    .toolContext(Map.of(SessionRecallTools.SESSION_ID_CONTEXT_KEY, sessionId))
    .call()
    .content();
```

이 구조가 실무에서 강한 이유는 두 가지입니다.

1. **턴 경계 보장(Turn-Aware Compaction)**: `WindowCompactionStrategy`는 절단 지점을 항상 다음 턴 시작점으로 맞춥니다. 따라서 사용자 메시지 없이 어시스턴트 응답이나 도구 결과만 남는 불완전한 히스토리가 절대 만들어지지 않으며, 기존 로그는 덮어쓰지 않고 `CompactionBoundary` 이벤트와 요약만 뒤에 추가(append)합니다.
2. **과거 이력 리콜(`SessionRecallTools`)**: 컴팩션으로 활성 프롬프트에서 빠진 오래된 턴도 로그에 그대로 남아 있습니다. 모델이 과거 결정 사항을 다시 확인해야 할 때 내장 `conversation_search` 도구로 해당 세션의 전체 로그를 키워드 검색해 되찾아 옵니다.

### 기존 `RedisChatMemoryRepository` 사용자의 전환 전략

`2.1.1` 코어가 기본 제공하는 영속 저장소는 **`JdbcSessionRepository`**(PostgreSQL, MySQL, MariaDB, SQL Server, H2 지원, 멱등·버전 검증 append 제공 및 `2.1.1`에서 `JdbcSessionRepositoryBuilderCustomizer` 추가)입니다. Redis·MongoDB·Cassandra·Neo4j용 세션 저장소는 커뮤니티 프로젝트인 **Spring AI Session Extensions**에서 3.0.0 제거 전까지 순차 제공될 예정입니다. 따라서 현재 Redis 기반 `ChatMemory`를 쓰고 있다면, 즉시 PostgreSQL/MySQL `JdbcSessionRepository`로 옮기거나 `2.1.1`(보안 패치 적용) 위에서 기존 Redis 저장소를 유지하면서 단계적으로 전환하는 전략이 현실적입니다.

## 3. Legacy MCP에서 `2026-07-28` Stateless MCP(`MODERN`)로

기존 `2025-06-18`/`2025-11-25` MCP(Legacy)는 `initialize` 핸드셰이크를 맺고 서버 메모리에 `Mcp-Session-Id` 세션을 유지해야 했습니다. 오토스케일링이나 롤링 배포 중인 쿠버네티스 환경에서는 파드가 내려갈 때마다 세션이 끊겨 재초기화가 필요했습니다.

Spring AI `2.1`은 MCP Java SDK `2.2.1` 위에서 **`2026-07-28`("Modern") 무상태 스펙**을 정식 지원합니다.

| 구분 | Legacy MCP (`2025-11-25` 이하) | Modern MCP (`2026-07-28`) |
| :--- | :--- | :--- |
| **세션 · 핸드셰이크** | `initialize` 핸드셰이크 + `Mcp-Session-Id` 유지 | **없음 (완전 Stateless)** — 매 요청 `_meta`에 버전·기능 포함 |
| **HTTP 전송** | `POST/GET /mcp` (세션 바인딩) | **POST 전용** (`JSON` 또는 진행률 스트림용 단기 `text/event-stream`) |
| **서버 기능 탐색** | 초기화 응답 + 목록 조회 | `server/discover` 기반 독립 탐색 |
| **서버 주도 입력(Elicitation)** | 세션 내 인콜(in-call) 요청 | **`InputRequiredResult` + 봉인된 `requestState` 재시도(MRTR)** |
| **호환성** | Legacy 클라이언트 ↔ Legacy 서버 | Modern 클라이언트 ↔ Modern 서버 (**세대 간 교차 통신 불가**) |

### 서버 전환: `@McpTool` 코드 변경 없이 프로토콜만 전환

기존에 작성해 둔 `@McpTool`, `@McpResource`, `@McpPrompt` 빈은 수정하지 않고 `protocol: MODERN`만 지정하면 됩니다. 단, 로드밸런서 뒤에 여러 인스턴스를 띄우고 `InputRequiredResult`(MRTR)를 쓴다면 모든 인스턴스가 동일한 32바이트 이상 비밀 키를 공유해야 합니다.

```yaml
spring:
  ai:
    mcp:
      server:
        name: order-server
        version: 0.2.0
        type: sync               # sync (McpSyncNotifier) | async (McpAsyncNotifier 진행률 지원)
        protocol: MODERN         # STREAMABLE | SSE | STATELESS | MODERN
        modern:
          request-state-secret: ${MCP_REQUEST_STATE_SECRET} # 32바이트 이상, 멀티 인스턴스 공유 필수
```

### 클라이언트 전환: Legacy·Modern 공존과 2.1.1 Modern STDIO

하나의 스프링 부트 앱에서 기존 Legacy 서버와 신규 Modern 서버를 동시에 연결할 수 있으며, 통합 `ToolCallbackProvider`가 양쪽 도구를 함께 반환합니다. 특히 **`2.1.1`에서는 Streamable HTTP뿐 아니라 Modern STDIO 클라이언트 자동 구성**도 추가되었습니다.

```yaml
spring:
  ai:
    mcp:
      client:
        streamable-http:
          connections:
            legacy-billing:
              url: http://localhost:8081
            modern-tickets:
              url: http://localhost:8080
              protocol: MODERN
              client-scope: PER_REQUEST # 기본값: 요청마다 경량 클라이언트 생성 (STDIO/단일 계정은 SHARED 권장)
              listen: true              # 도구 목록 변경 실시간 구독
```

무상태 클라이언트는 세션 비용이 없어 기본 `client-scope`가 **`PER_REQUEST`**입니다. 반대로 로컬 프로세스를 띄우는 Modern STDIO 서버는 앱 단일 권한으로 동작하는 경우가 많아 `client-scope: SHARED` + `listen: true` 조합을 권장합니다.

## 4. 에이전트 하네스 핵심 신기능 한눈에 보기

`2.1.0`과 `2.1.1`에는 Session API·Modern MCP 외에도 실무 에이전트 안정성을 높이는 핵심 API가 함께 들어왔습니다.

- **순서 보존 `MessagePart` 모델**: 메시지가 `TextPart`, `ReasoningPart`, `ToolCallPart`, `ToolResultPart`, `MediaPart`, `UnknownPart` 리스트로 바뀌었습니다. Gemini의 thought signature나 Anthropic의 thinking 블록이 `OpaquePayload`로 보존되어 도구 호출 라운드트립에서도 추론 맥락이 깨지지 않습니다.
- **도구 호출 사람 승인(HITL)과 턴 한도**: `@Tool(description = "항공편 예약", requiresConfirmation = true)`를 붙이면 실행 직전에 루프가 멈추고, 애플리케이션이 사용자 승인(`ToolCallDecision`)을 받은 뒤 `ToolCallingManager.executeToolCalls(prompt, reply, decisions)`로 이어서 실행합니다. 또한 무한 루프 방지를 위해 기본 **도구당 40회 / 턴당 150회**(`spring.ai.tools.limits.*`) 제한이 적용됩니다.
- **가드레일 거부 표준화**: 가드레일이나 모델 안전 필터에 막힌 응답은 `GuardrailRefusal` / `FinishReasonCategory.FILTERED`로 통일되며, `ChatClient.entity(...)` 호출 시 **`ContentFilteredException`**(하위 `GuardrailRefusalException`)으로 한 번에 예외 처리할 수 있습니다. 동시에 `StructuredOutputValidationAdvisor`가 거부 응답을 재시도하거나 `SemanticCacheAdvisor`가 거부 응답을 캐싱하는 것도 자동으로 차단됩니다.
- **`DecisionModel`과 `GoogleGenAiDecisionModel` (`2.1.1` 신규)**: 자유 텍스트 파싱 대신 확률이 포함된 `Yes/No`·분류·점수 판단을 전용 API로 처리하며, `2.1.1`에서 `spring-ai-starter-model-google-genai-decision` 스타터가 추가되었습니다.

## 5. `2.0.1` → `2.1.1` 업그레이드 실무 함정 5가지

버전만 올렸다가 스테이징이나 운영에서 바로 부딪히기 쉬운 행동 변화 5가지를 미리 점검해야 합니다.

1. **`toolContext`의 `sessionId`가 외부 MCP 서버로 유출될 수 있음**: `SessionRecallTools`는 어드바이저 파라미터가 아니라 `toolContext`의 `SESSION_ID_CONTEXT_KEY`에서 세션 ID를 읽습니다. 그런데 Spring AI는 `toolContext` 항목을 MCP 도구 호출 메타데이터로 자동 복사하므로, 직접 넣거나 `SessionTurnAdvisor` 자동 전파를 켜면 내부 세션 ID가 외부 MCP 서버로 전송됩니다. `ToolContextToMcpMetaConverter` 빈을 등록해 해당 키를 반드시 제거하세요.
2. **Modern MCP 서버의 기본 `Origin` 헤더 `403` 차단**: `DefaultServerTransportSecurityValidator`가 기본적으로 어떤 `Origin`도 허용하지 않으므로, 브라우저 기반 클라이언트에서 직접 호출하면 `403`이 반환됩니다. 허용 오리진을 지정한 `ServerHttpHeaderValidator` 빈을 명시하고, 요청 헤더·Principal이 필요하면 `McpTransportContextExtractor` 빈으로 추출해야 합니다.
3. **Google GenAI Java SDK `2.7.0`(2.x) 수동 `Client`의 `v1` 기본값**: Spring AI가 자동 구성하는 Gemini 클라이언트는 계속 `v1beta`를 쓰지만, 애플리케이션 코드에서 GenAI SDK `Client`를 직접 생성하면 2.x부터 기본값이 `v1`으로 바뀌어 Function Calling과 Preview 모델 요청이 실패합니다. 수동 생성 시 API 버전을 명시해야 합니다.
4. **보안 패치에 따른 기존 기능 행동 변화**: `SemanticCacheAdvisor`는 이제 `SemanticCacheScopeResolver` 빈이 없으면 자동 등록되지 않으며(`CVE-2026-59417` 교차 사용자 캐시 오염 방지 패치), `RedisVectorStore.searchByText`는 필터 값을 자동 이스케이프하므로 기존 수동 이스케이프 코드를 제거해야 합니다. `MarkdownDocumentReader(String)`도 `classpath:docs/*.md` 같은 와일드카드를 거부하므로 `ResourcePatternResolver`로 `List<Resource>`를 넘겨야 합니다.
5. **OpenAI 기본 모델 종료**: `gpt-5-mini`(2026-12-11 종료)와 `gpt-image-1-mini`(2026-12-01 종료)로 인해 `2.1.1` 기본 모델이 각각 `gpt-5.4-mini`, `gpt-image-2.6-flare`로 변경되었습니다. 모델명을 설정 파일에 명시하지 않은 환경은 응답 특성과 단가가 달라질 수 있습니다.

## 6. 마이그레이션 점검 체크리스트

> **Legacy MCP와 Modern(`2026-07-28`) MCP는 세대 간 직접 통신이 불가능합니다.** 운영 중인 MCP 서버를 `protocol: MODERN`으로 한 번에 전환하면 기존 Legacy 클라이언트들이 즉시 실패합니다. 클라이언트가 Legacy·Modern 연결을 동시에 지원하므로, 신규 Modern 엔드포인트를 병행 배포하거나 클라이언트 전환 시점을 맞춘 롤아웃 계획을 세워야 합니다.
{: .prompt-warning }

- [ ] **버전 동반 정렬**: `Spring Boot 4.2.1` + `Spring AI 2.1.1`로 함께 올리고 CVE 16건(특히 `CVE-2026-59348`, `59490`, `59493`) 반영 여부를 확인했는가?
- [ ] **Session ID 격리 및 누출 차단**: 모든 `ChatClient` 호출에 명시적 `sessionId`를 전달하고, 외부 MCP 서버 연동 시 `ToolContextToMcpMetaConverter`로 `SESSION_ID_CONTEXT_KEY`를 제외했는가?
- [ ] **멀티 인스턴스 MCP 비밀 키 설정**: `protocol: MODERN` 서버를 2대 이상 띄울 때 32바이트 이상 `spring.ai.mcp.server.modern.request-state-secret`을 공통 주입했는가?
- [ ] **GenAI SDK 2.x · 캐시 · 벡터 필터 점검**: 수동 GenAI `Client`의 API 버전, `SemanticCacheScopeResolver` 빈 등록, `RedisVectorStore` 수동 이스케이프 제거를 완료했는가?

### 참고 자료

{% linkpreview "https://spring.io/blog/2026/11/20/spring-ai-2-1-0-GA-available-now/" %}

{% linkpreview "https://spring.io/blog/2026/12/18/spring-ai-2-1-1-and-2-0-4-available-now" %}

{% linkpreview "https://docs.spring.io/spring-ai/reference/mcp/server/modern.html" %}
