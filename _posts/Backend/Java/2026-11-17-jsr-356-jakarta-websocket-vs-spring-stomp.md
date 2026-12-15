---
title: "JSR-356 Jakarta WebSocket과 Spring STOMP 아키텍처 비교"
description: "RFC 6455 HTTP Upgrade부터 JSR-356 @ServerEndpoint, Session 동시 쓰기 함정, Spring STOMP 브로커 릴레이와 JWT 인증까지 실무 기준으로 비교합니다."
date: 2026-11-17 09:00:00 +0900
tags: [java, jsr, jakarta-ee, websocket, spring]
alt_url: /en/posts/jsr-356-jakarta-websocket-vs-spring-stomp/
mermaid: true
---

> 순수 WebSocket은 텍스트·바이너리 프레임을 나르는 전송 계층이며, 구독과 라우팅은 상위 메시징 프로토콜의 몫입니다. JSR-356(Jakarta WebSocket)의 HTTP Upgrade·동시 쓰기·하트비트 설계와 Spring STOMP의 브로커 릴레이·JWT 인증 구조를 실무 기준으로 비교합니다.

> 본 문서는 Java 21, Jakarta WebSocket 2.1(Jakarta EE 10), Spring Boot 3.4 환경을 기준으로 작성되었습니다.
{: .prompt-info }

## 1. JSR-356 등장 배경과 RFC 6455 HTTP Upgrade 내부 동작

채팅·실시간 호가창처럼 서버가 먼저 데이터를 보내는 서비스는 요청-응답 기반 HTTP와 맞지 않습니다. Polling은 변경이 없어도 매번 HTTP 헤더 파싱 비용이 들고, Long Polling도 이벤트마다 재연결이 필요해 동시 접속이 늘면 서블릿 스레드 소모가 급증합니다.

IETF는 단일 TCP 소켓에서 전이중 프레임을 교환하는 **RFC 6455 WebSocket**을 표준화했습니다. 이후 Tomcat·Jetty·Undertow의 상이한 API를 통합하기 위해 **JSR-356**이 제정되었고, 현재 `jakarta.websocket` 패키지의 **Jakarta WebSocket**으로 이어집니다.

연결은 80·443 포트와 방화벽을 통과하도록 HTTP/1.1 `GET`으로 시작합니다. 클라이언트가 `Upgrade: websocket`, `Connection: Upgrade`, `Sec-WebSocket-Version: 13`, 16바이트 난수의 Base64 값인 `Sec-WebSocket-Key`를 보내면, 서버는 여기에 고정 GUID(`258EAFA5-E914-47DA-95CA-C5AB0DC85B11`)를 붙여 SHA-1·Base64로 계산한 `Sec-WebSocket-Accept`와 `101 Switching Protocols`를 응답합니다. 이는 일반 HTTP 서버의 오수락을 막는 프로토콜 확인 절차입니다.

```mermaid
sequenceDiagram
    participant Client as "Client (Browser/App)"
    participant Container as "Servlet Container (Tomcat)"
    participant Endpoint as "@ServerEndpoint Instance"

    Client->>Container: "GET /ws/chat/room-1 (Upgrade: websocket)"
    Container->>Container: "Sec-WebSocket-Key + GUID SHA-1 검증"
    Container-->>Client: "HTTP/1.1 101 Switching Protocols"
    Container->>Endpoint: "@OnOpen(Session)"
    Client->>Endpoint: "WebSocket Text Frame (메시지 전송)"
    Endpoint-->>Client: "WebSocket Text Frame (브로드캐스트)"
    Client->>Endpoint: "Close Frame (연결 종료)"
    Container->>Endpoint: "@OnClose(Session, CloseReason)"
```

Tomcat은 기동 시 `ServletContainerInitializer`(`WsSci`)로 `@ServerEndpoint`를 스캔해 `WsServerContainer`에 등록하고 `WsFilter`를 앞단에 둡니다. 업그레이드 요청이 오면 `WsFilter`가 [서블릿 필터 체인](/posts/jsr-340-jakarta-servlet-filter-vs-interceptor/)에서 `HttpServletRequest.upgrade(WsHttpUpgradeHandler.class)`를 호출해 소켓 제어권을 WebSocket 처리기로 넘깁니다.

## 2. Jakarta WebSocket @ServerEndpoint 구현과 생명주기 주의점

Jakarta WebSocket은 `@ServerEndpoint` 어노테이션과 `Endpoint` 상속 모델을 제공합니다. Spring Boot 내장 컨테이너에서는 `spring-boot-starter-websocket`과 `ServerEndpointExporter` 빈을 등록하며, 외부 WAR 컨테이너 배포 시에는 중복 등록을 막기 위해 이 빈을 제외합니다.

```kotlin
// build.gradle.kts
dependencies {
    implementation("org.springframework.boot:spring-boot-starter-websocket")
}
```

```java
// src/main/java/com/example/ws/ChatServerEndpoint.java
package com.example.ws;

import jakarta.websocket.CloseReason;
import jakarta.websocket.OnClose;
import jakarta.websocket.OnError;
import jakarta.websocket.OnMessage;
import jakarta.websocket.OnOpen;
import jakarta.websocket.Session;
import jakarta.websocket.server.PathParam;
import jakarta.websocket.server.ServerEndpoint;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.stereotype.Component;

@Component
@ServerEndpoint("/ws/chat/{roomId}")
public class ChatServerEndpoint {

    private static final Logger log = LoggerFactory.getLogger(ChatServerEndpoint.class);
    private static final ConcurrentHashMap<String, Set<Session>> ROOMS = new ConcurrentHashMap<>();

    @OnOpen
    public void onOpen(Session session, @PathParam("roomId") String roomId) {
        session.setMaxIdleTimeout(60_000L);
        ROOMS.computeIfAbsent(roomId, key -> ConcurrentHashMap.newKeySet()).add(session);
        log.info("Connected: roomId={}, sessionId={}", roomId, session.getId());
    }

    @OnMessage
    public void onMessage(String message, Session sender, @PathParam("roomId") String roomId) {
        Set<Session> sessions = ROOMS.getOrDefault(roomId, Set.of());
        for (Session target : sessions) {
            if (target.isOpen()) {
                target.getAsyncRemote().sendText(message);
            }
        }
    }

    @OnClose
    public void onClose(Session session, @PathParam("roomId") String roomId, CloseReason reason) {
        Set<Session> sessions = ROOMS.get(roomId);
        if (sessions != null) {
            sessions.remove(session);
            if (sessions.isEmpty()) {
                ROOMS.remove(roomId, sessions);
            }
        }
        log.info("Closed: roomId={}, sessionId={}, code={}", roomId, session.getId(), reason.getCloseCode());
    }

    @OnError
    public void onError(Session session, Throwable throwable) {
        log.error("WebSocket error: sessionId={}", session != null ? session.getId() : "unknown", throwable);
    }
}
```

```java
// src/main/java/com/example/ws/StandardWebSocketConfig.java
package com.example.ws;

import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.web.socket.server.standard.ServerEndpointExporter;

@Configuration
public class StandardWebSocketConfig {

    @Bean
    public ServerEndpointExporter serverEndpointExporter() {
        return new ServerEndpointExporter();
    }
}
```

핵심은 **인스턴스 생명주기**입니다. 컨테이너는 **연결마다 `@ServerEndpoint` 인스턴스를 새로 생성**합니다. `@Component`는 스캔 표식일 뿐 런타임에는 Tomcat이 기본 생성자로 새 객체를 만들므로 생성자 DI가 동작하지 않고 `ROOMS`도 `static`으로 둡니다.

Spring DI가 필요하면 `ServerEndpointConfig.Configurator.getEndpointInstance()`를 오버라이드해야 하며, `@OnClose`에서는 경합을 막기 위해 `ROOMS.remove(roomId, sessions)`를 씁니다. 표준 이식성이 필수가 아니라면 Spring `TextWebSocketHandler`나 STOMP가 관리하기 수월합니다.

## 3. Session 동시 쓰기 함정과 Ping/Pong 하트비트 설계

표준 WebSocket에서 가장 잦은 운영 장애는 **`Session` 동시 쓰기 예외**입니다. `getBasicRemote()`는 블로킹 전송, `getAsyncRemote()`는 `Future`/`SendHandler` 비동기 전송이지만, 두 방식 모두 **단일 `Session`에서 이전 쓰기가 끝나기 전 새 프레임을 쓰면** 즉시 예외가 발생합니다.

```text
java.lang.IllegalStateException: The remote endpoint was in state [TEXT_FULL_WRITING] which is an invalid state for called method
```

순수 JSR-356은 세션별 전송 큐와 `SendHandler` 체인으로 쓰기를 직렬화해야 하며, `synchronized` 블로킹은 느린 클라이언트 하나가 전체 브로드캐스트를 막습니다. Spring `TextWebSocketHandler`라면 `ConcurrentWebSocketSessionDecorator`로 감싸 직렬화와 `sendTimeLimit`, `bufferSizeLimit`, `OverflowStrategy`(`TERMINATE`·`DROP`)를 함께 적용합니다.

> 느린 소비자가 아웃바운드 큐를 채우지 못하도록 `sendTimeLimit`(5~10초)과 `bufferSizeLimit`(512KB~1MB)을 보수적으로 제한합니다.
{: .prompt-warning }

두 번째는 **유휴 연결 유지와 반개방 소켓 감지**입니다. 네트워크 단절은 `@OnClose`를 즉시 호출하지 않으며, Nginx·ALB는 기본 60초 유휴 시 연결을 닫습니다. RFC 6455의 **Ping(`0x9`)**·**Pong(`0xA`)**을 활용해 서버가 `sendPing()`을 보내면 브라우저가 자동 응답하므로, `PongMessage`와 `setMaxIdleTimeout()`으로 좀비 세션을 정리합니다.

```java
// src/main/java/com/example/ws/HeartbeatEndpointSnippet.java
@OnMessage
public void onPong(PongMessage pongMessage, Session session) {
    // 브라우저가 Ping에 자동 응답한 Pong 프레임을 수신해 유휴 상태를 갱신합니다.
    session.getUserProperties().put("lastPongAt", System.currentTimeMillis());
}
```

Nginx는 기본 HTTP/1.0 업스트림이라 `Upgrade`·`Connection` 헤더를 빼먹으면 `400` 오류나 60초 단절이 생깁니다.

```nginx
location /ws-stomp {
    proxy_pass http://backend_upstream;
    proxy_http_version 1.1;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_set_header Host $host;
    proxy_read_timeout 3600s;
    proxy_send_timeout 3600s;
}
```

타임아웃 연장뿐 아니라 경로상 최단 타임아웃보다 짧은 주기(20~30초)로 Ping/Pong 또는 STOMP Heartbeat를 맞춰야 합니다.

## 4. Spring WebSocket과 STOMP 메시징 아키텍처

순수 WebSocket에는 라우팅·구독·에러 프레임 규약이 없어 기능이 커지면 자체 JSON 프로토콜을 만들게 됩니다. **STOMP**는 `CONNECT`, `SUBSCRIBE`, `SEND`, `MESSAGE` 텍스트 프레임을 서브프로토콜(`v12.stomp`)로 얹어 이를 표준화합니다. `@EnableWebSocketMessageBroker`는 `StompSubProtocolHandler`로 프레임을 변환해 세 `MessageChannel`로 분기합니다.

```mermaid
flowchart TD
    Client["WebSocket + STOMP Client"] -->|"SEND /app/chat or SUBSCRIBE"| Inbound["clientInboundChannel"]
    Inbound -->|"destination: /app/*"| Handler["SimpAnnotationMethodMessageHandler (@MessageMapping)"]
    Inbound -->|"destination: /topic/*, /queue/*"| Broker["SimpleBroker / StompBrokerRelay"]
    Handler -->|"SimpMessagingTemplate"| BrokerChannel["brokerChannel"]
    BrokerChannel --> Broker
    Broker -->|"MESSAGE 프레임"| Outbound["clientOutboundChannel"]
    Outbound -->|"Push"| Client
```

`/app/...`으로 들어온 `SEND`는 `clientInboundChannel`에서 `@MessageMapping`으로 라우팅되고, 결과는 `brokerChannel`을 거쳐 브로커가 `clientOutboundChannel`로 팬아웃합니다. `/topic`·`/queue` `SUBSCRIBE`는 컨트롤러 없이 바로 브로커에 등록됩니다.

```java
// src/main/java/com/example/ws/StompWebSocketConfig.java
package com.example.ws;

import org.springframework.context.annotation.Configuration;
import org.springframework.messaging.simp.config.MessageBrokerRegistry;
import org.springframework.scheduling.concurrent.ThreadPoolTaskScheduler;
import org.springframework.web.socket.config.annotation.EnableWebSocketMessageBroker;
import org.springframework.web.socket.config.annotation.StompEndpointRegistry;
import org.springframework.web.socket.config.annotation.WebSocketMessageBrokerConfigurer;

@Configuration
@EnableWebSocketMessageBroker
public class StompWebSocketConfig implements WebSocketMessageBrokerConfigurer {

    @Override
    public void registerStompEndpoints(StompEndpointRegistry registry) {
        registry.addEndpoint("/ws-stomp")
                .setAllowedOriginPatterns("https://app.example.com");
    }

    @Override
    public void configureMessageBroker(MessageBrokerRegistry registry) {
        ThreadPoolTaskScheduler heartbeatScheduler = new ThreadPoolTaskScheduler();
        heartbeatScheduler.setPoolSize(1);
        heartbeatScheduler.setThreadNamePrefix("stomp-heartbeat-");
        heartbeatScheduler.initialize();

        registry.setApplicationDestinationPrefixes("/app");
        registry.setUserDestinationPrefix("/user");
        registry.enableSimpleBroker("/topic", "/queue")
                .setHeartbeatValue(new long[] {10_000L, 10_000L})
                .setTaskScheduler(heartbeatScheduler);
    }
}
```

```java
// src/main/java/com/example/ws/ChatStompController.java
package com.example.ws;

import java.security.Principal;
import org.springframework.messaging.handler.annotation.DestinationVariable;
import org.springframework.messaging.handler.annotation.MessageMapping;
import org.springframework.messaging.handler.annotation.SendTo;
import org.springframework.messaging.simp.SimpMessagingTemplate;
import org.springframework.stereotype.Controller;

@Controller
public class ChatStompController {

    public record ChatMessage(String sender, String content) {}

    private final SimpMessagingTemplate messagingTemplate;

    public ChatStompController(SimpMessagingTemplate messagingTemplate) {
        this.messagingTemplate = messagingTemplate;
    }

    @MessageMapping("/chat/{roomId}")
    @SendTo("/topic/chat.{roomId}")
    public ChatMessage broadcast(@DestinationVariable String roomId, ChatMessage message) {
        return message;
    }

    @MessageMapping("/dm/{targetUser}")
    public void sendDirectMessage(
            @DestinationVariable String targetUser,
            ChatMessage message,
            Principal principal
    ) {
        ChatMessage payload = new ChatMessage(principal.getName(), message.content());
        messagingTemplate.convertAndSendToUser(targetUser, "/queue/messages", payload);
    }
}
```

`/topic`은 1:N 브로드캐스트, `/queue`는 1:1 메시지에 씁니다. `setUserDestinationPrefix("/user")`와 `convertAndSendToUser()`를 쓰면 `UserDestinationMessageHandler`가 구독을 세션 고유 경로로 치환해 다중 기기 세션에 모두 전달합니다. `SimpleBroker` 하트비트 설정 시 `TaskScheduler`가 빠지면 `IllegalArgumentException`이 발생합니다.

## 5. SimpleBroker 한계와 RabbitMQ·Redis 기반 스케일아웃

`enableSimpleBroker()`는 `DefaultSubscriptionRegistry`가 구독을 **단일 JVM 힙에만 저장**해 2대 이상에서 서버 간 메시지 단절이 생깁니다. Sticky Session도 노드 간 팬아웃을 해결하지 못합니다.

첫 번째 해법은 **`StompBrokerRelay`와 외부 STOMP 브로커(RabbitMQ·ActiveMQ Artemis) 연동**입니다. `StompBrokerRelayMessageHandler`가 Reactor Netty로 브로커 포트(`61613`)에 직접 연결하고 Spring은 무상태 중계기만 맡습니다.

```java
// src/main/java/com/example/ws/StompBrokerRelayConfig.java
@Override
public void configureMessageBroker(MessageBrokerRegistry registry) {
    registry.setApplicationDestinationPrefixes("/app");
    registry.setUserDestinationPrefix("/user");
    registry.enableStompBrokerRelay("/topic", "/queue")
            .setRelayHost("rabbitmq.internal")
            .setRelayPort(61613)
            .setClientLogin("stomp-client")
            .setClientPasscode("client-secret")
            .setSystemLogin("stomp-system")
            .setSystemPasscode("system-secret")
            .setSystemHeartbeatSendInterval(10_000L)
            .setSystemHeartbeatReceiveInterval(10_000L);
}
```

RabbitMQ에서 `clientLogin`은 클라이언트 세션 중계용, `systemLogin`은 `SimpMessagingTemplate` 공용 연결 계정입니다. 라우팅 키 구분자가 `/`가 아닌 `.`이므로 `/topic/chat.{roomId}`처럼 점 표기법을 써야 합니다.

둘째는 **Redis Pub/Sub 백플레인**입니다. Redis는 STOMP를 지원하지 않아 릴레이에 직접 붙일 수 없지만, 컨트롤러가 Redis에 발행하면 모든 인스턴스의 `MessageListener`가 로컬 `SimpMessagingTemplate`으로 중계해 확장할 수 있습니다.

| 항목 | `SimpleBroker` | `StompBrokerRelay` (RabbitMQ) | `Redis Pub/Sub` 백플레인 |
| :--- | :--- | :--- | :--- |
| **수평 확장** | 불가 (단일 JVM) | 네이티브 (중앙 팬아웃) | 가능 (앱 레벨 중계) |
| **구독 저장** | 로컬 JVM 힙 | 외부 브로커 | 로컬 JVM 힙 |
| **전달 보장** | 메모리 최선형 | 영속 큐·DLQ·ACK | Fire-and-forget |
| **운영 부담** | 매우 낮음 | 중간 (STOMP·TCP 관리) | 낮음 (기존 Redis 활용) |
| **적합 사례** | 개발·단일 노드 | 대규모 채팅·높은 신뢰성 | 기존 Redis 알림 확장 |

Redis Pub/Sub은 구독자가 없는 노드도 메시지를 역직렬화하고 재시작 중 유실이 생깁니다. 전달 보장이 중요하면 RabbitMQ를, DB 재동기화로 유실을 보완할 수 있으면 Redis Pub/Sub(또는 Redis Streams)을 택합니다.

## 6. ChannelInterceptor 기반 STOMP CONNECT JWT 인증과 인가

브라우저 `new WebSocket()`은 핸드셰이크에 커스텀 `Authorization` 헤더를 넣지 못하며, 쿼리 스트링(`?token=...`)은 프록시 로그와 브라우저 기록에 평문 노출됩니다. 무상태 JWT 환경에서는 업그레이드 직후 **STOMP `CONNECT` 네이티브 헤더를 `clientInboundChannel`의 `ChannelInterceptor`에서 검증**하고, [Spring Security 다중 필터 체인](/posts/spring-security-multi-filter-chain-jwt-session/)과 같은 검증기로 `Principal`을 바인딩합니다.

```java
// src/main/java/com/example/ws/StompJwtChannelInterceptor.java
package com.example.ws;

import org.springframework.messaging.Message;
import org.springframework.messaging.MessageChannel;
import org.springframework.messaging.simp.stomp.StompCommand;
import org.springframework.messaging.simp.stomp.StompHeaderAccessor;
import org.springframework.messaging.support.ChannelInterceptor;
import org.springframework.messaging.support.MessageHeaderAccessor;
import org.springframework.security.access.AccessDeniedException;
import org.springframework.security.core.Authentication;
import org.springframework.stereotype.Component;

@Component
public class StompJwtChannelInterceptor implements ChannelInterceptor {

    private final JwtTokenAuthenticator jwtTokenAuthenticator;
    private final ChatRoomAccessChecker roomAccessChecker;

    public StompJwtChannelInterceptor(
            JwtTokenAuthenticator jwtTokenAuthenticator,
            ChatRoomAccessChecker roomAccessChecker
    ) {
        this.jwtTokenAuthenticator = jwtTokenAuthenticator;
        this.roomAccessChecker = roomAccessChecker;
    }

    @Override
    public Message<?> preSend(Message<?> message, MessageChannel channel) {
        StompHeaderAccessor accessor =
                MessageHeaderAccessor.getAccessor(message, StompHeaderAccessor.class);
        if (accessor == null) {
            return message;
        }

        if (StompCommand.CONNECT.equals(accessor.getCommand())) {
            String authHeader = accessor.getFirstNativeHeader("Authorization");
            if (authHeader == null || !authHeader.startsWith("Bearer ")) {
                throw new AccessDeniedException("Missing Bearer token in STOMP CONNECT frame");
            }
            String token = authHeader.substring(7);
            Authentication authentication = jwtTokenAuthenticator.authenticate(token);
            accessor.setUser(authentication);
        } else if (StompCommand.SUBSCRIBE.equals(accessor.getCommand())) {
            String destination = accessor.getDestination();
            if (accessor.getUser() == null || !roomAccessChecker.canSubscribe(accessor.getUser(), destination)) {
                throw new AccessDeniedException("Forbidden subscription destination: " + destination);
            }
        }
        return message;
    }
}
```

```java
// StompWebSocketConfig.java 내부에 추가
@Override
public void configureClientInboundChannel(ChannelRegistration registration) {
    registration.interceptors(stompJwtChannelInterceptor);
}
```

주의점은 세 가지입니다. 첫째, `StompHeaderAccessor.wrap(message)`는 복사본을 만들어 `setUser()`가 반영되지 않으므로 반드시 **`MessageHeaderAccessor.getAccessor(message, StompHeaderAccessor.class)`**를 씁니다. 둘째, `CONNECT` 인증만으로 타인 방 구독을 막지 못하므로 `SUBSCRIBE`·`SEND` 인가나 `AuthorizationManager<Message<?>>`를 함께 적용합니다. 셋째, 장기 연결 중 JWT 만료에 대비해 `SEND` 시 만료 시각을 재검증하거나 1회용 티켓·강제 세션 종료 정책을 둡니다.

## 7. SSE vs Raw WebSocket vs Spring STOMP 선택 기준과 운영 점검표

단방향 알림이나 LLM 스트리밍은 일반 HTTP 스트림인 **SSE**가 단순하고, 초저지연 바이너리 패킷은 **Raw WebSocket**이 적합합니다.

| 항목 | SSE (`SseEmitter`) | Raw WebSocket | Spring WebSocket + STOMP |
| :--- | :--- | :--- | :--- |
| **방향** | 단방향 (서버 → 클라이언트) | 양방향 전이중 | 양방향 전이중 |
| **페이로드** | UTF-8 텍스트 | 텍스트·바이너리 | 텍스트 STOMP 프레임 |
| **프록시·인증** | 일반 HTTP/1.1·2 | Upgrade 필수 | Upgrade + `CONNECT` JWT |
| **자동 재연결** | `EventSource` 기본 | 직접 구현 | 클라이언트 라이브러리 |
| **라우팅** | URL 단위 관리 | 자체 규약 구현 | `/app`·`/topic`·`/queue`·`/user` |
| **스케일아웃** | Redis Pub/Sub 등 | Redis Pub/Sub 등 | `StompBrokerRelay`·Redis |
| **적합 사례** | 알림·LLM 스트리밍 | 게임·바이너리 | 채팅·협업·대시보드 |

**언제 쓰지 말아야 하는가**도 명확합니다. 읽기 전용 이벤트에 쓰기는 REST `POST`로 충분하면 HTTP/2와 보안 필터를 그대로 쓰는 SSE가 유리합니다. 초당 수천 건의 바이너리 패킷을 다루면 STOMP 텍스트 파싱이 병목이 되므로 Raw WebSocket으로 내려가야 하며, 단일 노드 사내 도구에 RabbitMQ 릴레이를 붙이는 것은 과설계입니다.

프로덕션 배포 전에는 아래 다섯 가지를 실제 프록시·다중 노드 환경에서 검증합니다.

- **프록시 업그레이드·타임아웃**: Nginx·ALB 업그레이드 헤더 전달과 유휴 타임아웃보다 짧은 Ping/Pong·Heartbeat 주기를 확인합니다.
- **동시 쓰기·백프레셔**: 세션 큐 또는 `ConcurrentWebSocketSessionDecorator`의 `sendTimeLimit`·`bufferSizeLimit`으로 느린 소비자를 차단합니다.
- **다중 노드 팬아웃**: 2대 이상에서 교차 메시지 전달과 브로커 재시작 후 재구독을 점검합니다.
- **목적지 인가·토큰 만료**: 미인가 `SUBSCRIBE`·`SEND` 거절과 로그아웃·만료 시 세션 종료를 확인합니다.
- **연결·채널 메트릭**: 활성 세션 수, 채널 큐 대기량, 브로커 TCP 상태, `ulimit -n`을 모니터링합니다.

### 참고 자료

{% linkpreview "https://jakarta.ee/specifications/websocket/2.1/" %}

{% linkpreview "https://docs.spring.io/spring-framework/reference/web/websocket/stomp.html" %}

{% linkpreview "https://datatracker.ietf.org/doc/html/rfc6455" %}
