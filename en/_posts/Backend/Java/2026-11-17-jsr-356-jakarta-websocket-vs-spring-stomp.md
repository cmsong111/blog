---
title: "Comparing JSR-356 Jakarta WebSocket and Spring STOMP"
description: "Compare JSR-356 Jakarta WebSocket and Spring STOMP across HTTP Upgrade, concurrent session writes, broker relay scaling, and CONNECT JWT auth."
date: 2026-11-17 09:00:00 +0900
tags: [java, jsr, jakarta-ee, websocket, spring]
alt_url: /posts/jsr-356-jakarta-websocket-vs-spring-stomp/
mermaid: true
---

> A raw WebSocket connection moves text and binary frames over a single TCP socket, while subscriptions and destination routing belong to a messaging protocol layered on top. This post walks through the JSR-356 (Jakarta WebSocket) HTTP Upgrade path, concurrent session writes, and Ping/Pong heartbeats, then compares them with Spring WebSocket + STOMP broker relays and JWT authentication.

> The examples use **Java 21, Jakarta WebSocket 2.1 (Jakarta EE 10), and Spring Boot 3.4**.
{: .prompt-info }

## 1. Why JSR-356 exists and how the RFC 6455 HTTP upgrade works

Chat apps, live order books, and collaborative editors need the server to push updates without waiting for a client poll. Short polling wastes bandwidth and CPU because every interval parses HTTP headers even when nothing changed. Long polling trims empty responses, but the client still re-establishes a request after every event, piling up servlet thread pressure and connection churn as concurrency climbs.

To fix that, the IETF standardized **RFC 6455 (The WebSocket Protocol)** for full-duplex frame exchange over a single TCP socket. Right after RFC 6455 landed, Tomcat, Jetty, and Undertow each shipped their own proprietary WebSocket APIs, which broke portability across servlet containers. The Java community responded with **JSR-356 (Java API for WebSocket)**, now maintained under the `jakarta.websocket` package as **Jakarta WebSocket**.

Every WebSocket connection begins as a plain HTTP/1.1 `GET` request so traffic can pass through standard ports 80 and 443 along with existing firewalls and proxies. The client sends `Upgrade: websocket`, `Connection: Upgrade`, `Sec-WebSocket-Version: 13`, and a `Sec-WebSocket-Key` header containing 16 random bytes encoded in Base64. The server concatenates that key with the fixed RFC 6455 GUID string (`258EAFA5-E914-47DA-95CA-C5AB0DC85B11`), computes its SHA-1 digest, Base64-encodes the result into `Sec-WebSocket-Accept`, and replies with `HTTP/1.1 101 Switching Protocols`. This hash isn't a security handshake; it simply proves that the server speaks WebSocket and prevents a regular HTTP server or caching proxy from accepting an upgrade request by accident.

```mermaid
sequenceDiagram
    participant Client as "Client (Browser/App)"
    participant Container as "Servlet Container (Tomcat)"
    participant Endpoint as "@ServerEndpoint Instance"

    Client->>Container: "GET /ws/chat/room-1 (Upgrade: websocket)"
    Container->>Container: "Validate Sec-WebSocket-Key + GUID SHA-1"
    Container-->>Client: "HTTP/1.1 101 Switching Protocols"
    Container->>Endpoint: "@OnOpen(Session)"
    Client->>Endpoint: "WebSocket Text Frame (Send message)"
    Endpoint-->>Client: "WebSocket Text Frame (Broadcast)"
    Client->>Endpoint: "Close Frame (Disconnect)"
    Container->>Endpoint: "@OnClose(Session, CloseReason)"
```

Looking one layer deeper inside the servlet container clarifies how the socket leaves the HTTP pipeline. During startup, Tomcat runs `WsSci`, a `ServletContainerInitializer` implementation that scans the classpath for `@ServerEndpoint` classes, registers them in `WsServerContainer`, and installs `WsFilter` ahead of application requests. When an upgrade request matches a registered path, `WsFilter` intercepts it inside the [Servlet filter chain](/en/posts/jsr-340-jakarta-servlet-filter-vs-interceptor/) instead of forwarding it to `DispatcherServlet`. It calls the Servlet 3.1 method `HttpServletRequest.upgrade(WsHttpUpgradeHandler.class)`, handing socket I/O directly to `WsHttpUpgradeHandler` and the WebSocket frame decoder. From that point on, normal HTTP request-response lifecycles no longer apply to the connection.

## 2. Building a Jakarta WebSocket endpoint and its lifecycle rules

Jakarta WebSocket supports both an annotation-driven model (`@ServerEndpoint`) and a programmatic model (extending `Endpoint`). Most teams pick annotations because the lifecycle callbacks stay easy to read. In Spring Boot with an embedded container (Tomcat, Jetty, or Undertow), add `spring-boot-starter-websocket` and register a `ServerEndpointExporter` bean so Spring registers your `@ServerEndpoint` classes with the container's `ServerContainer`. If you deploy a WAR to a standalone container instead, skip `ServerEndpointExporter` (for example, via a profile or conditional bean) because the external container scans `@ServerEndpoint` on its own and duplicate registration will fail startup.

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

The first surprise in this code is **endpoint instantiation**. By specification, the Jakarta WebSocket container creates a **new `@ServerEndpoint` instance for every client connection**. Putting `@Component` on the class only lets `ServerEndpointExporter` discover it during boot. When a client connects, Tomcat invokes the no-arg constructor and ignores Spring's singleton bean. If you add constructor injection for a Spring service, instantiation either fails for lack of a default constructor or leaves injected fields `null`. That's why `ROOMS` is `static` here—every per-connection instance needs to share the same room registry.

If you truly need Spring dependency injection inside a standard `@ServerEndpoint`, subclass `ServerEndpointConfig.Configurator`, override `getEndpointInstance(Class<T>)`, and resolve the instance from Spring's `ApplicationContext`. Also notice `ROOMS.remove(roomId, sessions)` in `@OnClose`: a plain `ROOMS.remove(roomId)` could delete a fresh `Set` created concurrently by another thread joining the same room. Because managing container lifecycle and DI wiring by hand gets tedious quickly, most Spring applications drop `@ServerEndpoint` in favor of Spring's `TextWebSocketHandler` or STOMP unless strict Jakarta EE portability is a hard requirement.

## 3. Session concurrent write failures and Ping/Pong heartbeats

Raw Jakarta WebSocket code often passes local tests and then blows up under concurrent load with a **`Session` concurrent write failure**. A Jakarta `Session` exposes two send APIs: `getBasicRemote()` blocks the calling thread until the frame flushes to the socket buffer, while `getAsyncRemote()` returns a `Future<Void>` or invokes a `SendHandler` callback when writing finishes.

Many engineers assume `getAsyncRemote()` is thread-safe for concurrent sends. It isn't. Both the Jakarta WebSocket specification and Tomcat's `WsRemoteEndpointImplBase` forbid starting a second frame write on the same `Session` before the previous write completes—regardless of whether you use the basic or async remote. When a chat broadcast and a background notification scheduler write to the same `Session` at once, the container throws:

```text
java.lang.IllegalStateException: The remote endpoint was in state [TEXT_FULL_WRITING] which is an invalid state for called method
```

In plain JSR-356, fixing this means building a per-session outbound queue (`ConcurrentLinkedQueue` or `BlockingQueue`) and chaining `SendHandler` callbacks so only one write runs at a time per connection. Wrapping `getBasicRemote()` in `synchronized (session)` avoids the exception, but one slow client on a poor mobile network will block the broadcast thread for everyone else in the room (head-of-line blocking).

If you use Spring's raw `TextWebSocketHandler`, wrap each `WebSocketSession` in `ConcurrentWebSocketSessionDecorator` instead of writing your own queue. It serializes writes with a `LinkedBlockingQueue` and a `ReentrantLock`, and it enforces `sendTimeLimit` and `bufferSizeLimit` so a stalled consumer can't drain your JVM heap. When a session exceeds either limit, the decorator applies `OverflowStrategy.TERMINATE` (default, closing the slow session) or `OverflowStrategy.DROP` (discarding the oldest queued frames).

> A few stalled mobile clients can fill outbound buffers and trigger an `OutOfMemoryError` if sends are unbounded. Set conservative `sendTimeLimit` (for example, 5–10 seconds) and `bufferSizeLimit` (512 KB–1 MB) values on `ConcurrentWebSocketSessionDecorator` based on your message size.
{: .prompt-warning }

The second production concern is **idle connection drops and half-open sockets**. When a phone enters an elevator or a NAT gateway silently evicts a mapping, the server doesn't receive a TCP FIN packet and `@OnClose` never fires until a write fails. Meanwhile, reverse proxies like Nginx and AWS ALB close idle connections after 60 seconds by default.

RFC 6455 defines two control frames for liveness checks: **Ping (`0x9`)** and **Pong (`0xA`)**. When the server calls `session.getAsyncRemote().sendPing(ByteBuffer.wrap("hb".getBytes(StandardCharsets.UTF_8)))`, browsers reply automatically with a matching Pong frame—no client JavaScript required. On the server side, you can receive `PongMessage` in an `@OnMessage` callback and combine it with `session.setMaxIdleTimeout(...)` to reap dead sessions.

```java
// src/main/java/com/example/ws/HeartbeatEndpointSnippet.java
@OnMessage
public void onPong(PongMessage pongMessage, Session session) {
    // Browsers answer RFC 6455 Ping frames automatically with a Pong frame.
    session.getUserProperties().put("lastPongAt", System.currentTimeMillis());
}
```

At the reverse proxy layer, remember that Nginx talks HTTP/1.0 to upstreams by default and strips hop-by-hop headers like `Upgrade` and `Connection`. Without the directives below, the handshake fails with `400 Bad Request` or drops every 60 seconds.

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

Raising `proxy_read_timeout` alone isn't enough. Keep your Ping/Pong or STOMP heartbeat interval well below the shortest timeout in the path (for example, 20–30 seconds against a 60-second ALB or 3600-second Nginx timeout) so idle connections stay alive predictably and dead peers get cleaned up fast.

## 4. Spring WebSocket and STOMP messaging internals

Once an application grows beyond a single broadcast channel, raw WebSocket starts forcing you to invent your own sub-protocol. RFC 6455 has no concept of destinations, subscriptions, user-targeted queues, or application-level error frames. Teams end up maintaining custom JSON envelopes like `{ "type": "SUBSCRIBE", "channel": "room.1", "payload": ... }` alongside hand-rolled routing tables.

**STOMP (Simple Text Oriented Messaging Protocol)** solves this by layering HTTP-like command frames (`CONNECT`, `CONNECTED`, `SUBSCRIBE`, `UNSUBSCRIBE`, `SEND`, `MESSAGE`, `ERROR`, `DISCONNECT`) over WebSocket as a sub-protocol (`v12.stomp`). Each frame carries explicit headers (`destination`, `id`, `receipt`, `Authorization`) and a payload, freeing your application code from manual subscription bookkeeping.

When you add `@EnableWebSocketMessageBroker`, Spring wires `SubProtocolWebSocketHandler` and `StompSubProtocolHandler` to decode incoming WebSocket frames into Spring `Message<?>` objects and route them across three internal `MessageChannel` instances.

```mermaid
flowchart TD
    Client["WebSocket + STOMP Client"] -->|"SEND /app/chat or SUBSCRIBE"| Inbound["clientInboundChannel"]
    Inbound -->|"destination: /app/*"| Handler["SimpAnnotationMethodMessageHandler (@MessageMapping)"]
    Inbound -->|"destination: /topic/*, /queue/*"| Broker["SimpleBroker / StompBrokerRelay"]
    Handler -->|"SimpMessagingTemplate"| BrokerChannel["brokerChannel"]
    BrokerChannel --> Broker
    Broker -->|"MESSAGE frame"| Outbound["clientOutboundChannel"]
    Outbound -->|"Push"| Client
```

A client `SEND` frame targeting `/app/chat/room-1` enters `clientInboundChannel`, routes to `SimpAnnotationMethodMessageHandler`, and invokes your `@MessageMapping("/chat/{roomId}")` method. Whatever that method returns—or publishes via `SimpMessagingTemplate`—travels over `brokerChannel` to the message broker, which fans out `MESSAGE` frames to every subscribed session through `clientOutboundChannel`. A `SUBSCRIBE` frame for `/topic/...` or `/queue/...` bypasses controllers altogether and registers directly with the broker from `clientInboundChannel`.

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

Understanding the `/topic`, `/queue`, and `/user` conventions keeps routing predictable. Spring doesn't enforce different mechanics between `/topic` and `/queue`, but by convention `/topic` handles one-to-many broadcasts and `/queue` handles point-to-point messages. When you configure `setUserDestinationPrefix("/user")` and call `convertAndSendToUser()`, `UserDestinationMessageHandler` rewrites a client's `/user/queue/messages` subscription into a session-scoped destination like `/queue/messages-user<sessionId>`. If one user has both a phone and a browser tab open, Spring delivers the direct message to every active session for that principal. One gotcha to watch: enabling `setHeartbeatValue()` on `SimpleBroker` requires a `TaskScheduler`; omit it and Spring throws an `IllegalArgumentException` at startup.

## 5. Scaling past SimpleBroker with RabbitMQ and Redis

`enableSimpleBroker()` gets you running fast with zero external infrastructure, which is great for local development and single-node tools. Under the hood, however, `SimpleBrokerMessageHandler` stores all subscriptions in a local JVM-memory `DefaultSubscriptionRegistry`. As soon as you run two or more replicas for rolling deployments or traffic scaling, a message published on instance A only reaches subscribers connected to instance A; users connected to instance B never see it. Enabling sticky sessions on your load balancer doesn't solve this—it keeps a single user pinned to one node, not cross-node fan-out between different users.

In production, teams generally pick one of two horizontal scaling architectures. The first is Spring's native **`StompBrokerRelay` backed by an external STOMP broker such as RabbitMQ (with the STOMP plugin) or ActiveMQ Artemis**. Calling `enableStompBrokerRelay()` replaces the in-memory broker with `StompBrokerRelayMessageHandler`, which opens TCP connections via Reactor Netty to the broker's STOMP port (`61613` by default on RabbitMQ). Your Spring instances act as stateless relays while the external broker owns the subscription registry and cross-instance fan-out.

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

Two details trip people up when switching to RabbitMQ's STOMP plugin. First, `clientLogin` authenticates per-session client relays, whereas `systemLogin` authenticates the shared system connection used by `SimpMessagingTemplate` when server code pushes messages on its own. Second, RabbitMQ treats `.` rather than `/` as its topic routing-key delimiter, so nested slashes like `/topic/chat/room-1` can get rejected by the broker. That's why the controller example above uses `@SendTo("/topic/chat.{roomId}")` with dot notation.

The second option is a **Redis Pub/Sub backplane**, which appeals to teams already running Redis in production. Because Redis doesn't speak STOMP natively, you can't point `enableStompBrokerRelay()` at it. Instead, each Spring node keeps its local `SimpleBroker`, `@MessageMapping` handlers publish events to a Redis Pub/Sub channel (`redisTemplate.convertAndSend()`), and a `MessageListener` on every replica receives those events and forwards them to its local `SimpMessagingTemplate`.

| Dimension | `SimpleBroker` (in-memory) | `StompBrokerRelay` (RabbitMQ) | `Redis Pub/Sub` backplane |
| :--- | :--- | :--- | :--- |
| **Multi-instance scale-out** | No (single JVM only) | Native (central broker fan-out) | Yes (app-level Pub/Sub forwarding) |
| **Subscription state** | Local JVM heap | External broker (RabbitMQ / ActiveMQ) | Local JVM heap per replica |
| **Delivery guarantees** | Best-effort in memory | Durable queues, DLQ, ACK, flow control | Fire-and-forget (lost if offline) |
| **Operational overhead** | Minimal (no extra infra) | Moderate (STOMP plugin + TCP relay) | Low–moderate (reuses existing Redis) |
| **Best fit** | Local dev, single-node admin tools | High-scale chat, collaboration, strict delivery | Notifications with existing Redis cluster |

Redis Pub/Sub avoids standing up a dedicated message broker, but it carries two trade-offs. Every replica receives and deserializes every published message even if none of its connected clients subscribe to that room, and fire-and-forget delivery drops messages emitted while an instance restarts. Choose RabbitMQ `StompBrokerRelay` when you need broker-managed routing, durability, and cleaner fan-out; choose Redis Pub/Sub (or Redis Streams if you need replay) when you already operate Redis and can tolerate missed live pushes backed by a database sync on reconnect.

## 6. Authenticating STOMP CONNECT frames with ChannelInterceptor and JWT

For REST APIs, sending `Authorization: Bearer <token>` on every HTTP request works cleanly with a servlet security filter. The browser's native `new WebSocket("wss://...")` API doesn't allow custom HTTP headers during the upgrade handshake. Putting the JWT in the query string (`wss://api.example.com/ws-stomp?token=eyJ...`) works technically, but it leaks bearer tokens in plaintext across Nginx and ALB access logs, APM traces, and browser history.

In stateless JWT systems that don't rely on session cookies, the standard pattern is to allow the HTTP upgrade and **authenticate the STOMP `CONNECT` frame using a `ChannelInterceptor` on `clientInboundChannel`**. The STOMP client passes `Authorization: Bearer <token>` as a STOMP native header inside the `CONNECT` frame, and your interceptor validates it using the same JWT verifier you already run in your [Spring Security filter chain](/en/posts/spring-security-multi-filter-chain-jwt-session/) before binding the `Authentication` object to the STOMP session.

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
// Add inside StompWebSocketConfig.java
@Override
public void configureClientInboundChannel(ChannelRegistration registration) {
    registration.interceptors(stompJwtChannelInterceptor);
}
```

Three subtle mistakes show up repeatedly in real implementations. First, always fetch the accessor via **`MessageHeaderAccessor.getAccessor(message, StompHeaderAccessor.class)`** rather than `StompHeaderAccessor.wrap(message)`. Calling `wrap()` creates a mutable copy of the headers, so `accessor.setUser(authentication)` never mutates the original message and `Principal` arrives as `null` in your `@MessageMapping` controllers.

Second, **authenticating `CONNECT` doesn't authorize destinations**. Without destination checks, any logged-in user can send a `SUBSCRIBE` frame for `/topic/chat.private-room` or publish to another tenant's channel. Check membership on `StompCommand.SUBSCRIBE` (and `StompCommand.SEND` where needed), or pair your interceptor with `spring-security-messaging` and `AuthorizationManager<Message<?>>`.

Third, WebSocket connections outlive short-lived JWTs. If a token expires 15 minutes after `CONNECT`, the socket stays open unless you enforce expiration yourself. For sensitive apps, store the token's `exp` timestamp in session attributes and re-check it on `SEND`, or issue a one-time short-lived handshake ticket over REST and explicitly close active WebSocket sessions when a user logs out or loses permissions.

## 7. Choosing between SSE, raw WebSocket, and Spring STOMP

Needing real-time updates doesn't automatically mean you need WebSocket or STOMP. If data only flows from server to client—like notification feeds, build logs, or LLM token streaming—**Server-Sent Events (SSE)** over plain HTTP gives you simpler proxy behavior, standard auth headers, and built-in reconnection. On the other hand, if you're building a multiplayer game or audio stream where every byte and millisecond counts, STOMP's text headers add overhead you don't want, so raw WebSocket is the better fit.

| Criterion | SSE (`SseEmitter` / `text/event-stream`) | Raw WebSocket (JSR-356 / `TextWebSocketHandler`) | Spring WebSocket + STOMP |
| :--- | :--- | :--- | :--- |
| **Direction** | Unidirectional (server → client) | Full-duplex bidirectional | Full-duplex bidirectional |
| **Payload format** | UTF-8 text only | Text and binary frames | Text-based STOMP frames (header overhead) |
| **Proxy & auth fit** | Plain HTTP/1.1 & HTTP/2 (standard filters) | Requires HTTP Upgrade, no custom browser headers | Requires HTTP Upgrade, JWT via `CONNECT` header |
| **Auto-reconnect** | Built into `EventSource` (`Last-Event-ID`) | Custom client logic required | Supported by STOMP clients (`@stomp/stompjs`) |
| **Routing & pub/sub** | Handled per URL/query | Custom JSON sub-protocol required | Standard `/app`, `/topic`, `/queue`, `/user` |
| **Horizontal scaling** | App-level fan-out (e.g., Redis Pub/Sub) | App-level fan-out (e.g., Redis Pub/Sub) | `StompBrokerRelay` (RabbitMQ) or Redis backplane |
| **Best fit** | Alerts, progress streams, LLM responses | Games, binary streams, ultra-lean custom protocols | Chat, live collaboration, multi-topic dashboards |

**Know when not to use WebSocket or STOMP.** Don't reach for WebSocket when clients only read live updates and submit changes through normal REST `POST` endpoints—SSE avoids HTTP Upgrade configuration, multiplexes cleanly over HTTP/2, and reuses your HTTP security filters without a `ChannelInterceptor`. Don't add STOMP when you push thousands of tiny binary packets per second; text frame parsing and Spring channel thread hops become unnecessary overhead compared to raw WebSocket. And don't deploy a RabbitMQ broker relay for a single-instance internal dashboard with thirty users—`SimpleBroker` is plenty until you actually need multi-instance fan-out.

Before shipping a WebSocket or Spring STOMP service to production, verify five things against your real proxy and multi-replica setup:

- **Proxy upgrade and timeout alignment**: Confirm Nginx or ALB forwards HTTP/1.1 `Upgrade` and `Connection` headers, and leave an idle connection open past the proxy timeout to prove Ping/Pong or STOMP heartbeats keep it alive.
- **Write serialization and backpressure limits**: Serialize writes per session (or configure `ConcurrentWebSocketSessionDecorator` with explicit `sendTimeLimit` and `bufferSizeLimit`) and test against a deliberately throttled consumer.
- **Cross-replica fan-out**: Run at least two application instances, connect one client to each, and verify messages published on one node reach subscribers on the other—including resubscription after a broker restart.
- **Destination-level authorization and revocation**: Verify unauthorized `SUBSCRIBE` and `SEND` frames fail with access denied, and confirm how active sockets behave when a user logs out or a JWT expires.
- **Connection and channel metrics**: Track active WebSocket sessions, `clientInboundChannel` and `clientOutboundChannel` queue depth, broker relay connection health, and OS file descriptor limits (`ulimit -n`).

### References

{% linkpreview "https://jakarta.ee/specifications/websocket/2.1/" %}

{% linkpreview "https://docs.spring.io/spring-framework/reference/web/websocket/stomp.html" %}

{% linkpreview "https://datatracker.ietf.org/doc/html/rfc6455" %}
