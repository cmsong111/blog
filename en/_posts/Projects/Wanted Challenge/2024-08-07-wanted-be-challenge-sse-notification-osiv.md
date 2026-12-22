---
title: "Delivering Spring MVC SSE without long-lived DB sessions"
description: "Manage multiple SSE connections per user, serialize notification DTOs, and keep Spring MVC streaming separate from database transactions."
date: 2024-08-07 12:00:00 +0900
tags: [spring-boot, kotlin, sse, jpa, concurrency]
alt_url: /posts/wanted-be-challenge-sse-notification-osiv/
mermaid: true
image:
  path: /assets/images/2024-08-01/wanted-challenge-banner.jpg
  alt: "Wanted Backend Challenge banner for Spring MVC SSE notifications"
---

> I used Spring MVC's `SseEmitter` to deliver notifications across browser tabs. The subscription can stay open for an hour, so I separated its lifetime from the database lookup and gave every completion path a way to unregister the emitter.

> The examples use **Spring Boot 3.5, Kotlin 1.9, and Java 21**.
{: .prompt-info }

## Choosing a unidirectional transport

Server-to-client notification delivery usually comes down to three options: Polling, WebSocket, and Server-Sent Events (SSE). Each carries a different operational cost.

| Option | Direction | Protocol | Reconnect behavior | Implementation cost |
| :--- | :--- | :--- | :--- | :--- |
| Polling | Client requests updates | HTTP | Client repeats requests on a timer | Low, but idle traffic accumulates |
| WebSocket | Bidirectional full-duplex | Separate (`ws://` / `wss://`) | Application manages reconnects and heartbeats | High (session state and protocol upgrade) |
| SSE (`SseEmitter`) | Server pushes to client | Standard HTTP (`text/event-stream`) | Browser `EventSource` reconnects automatically | Low (built into Spring MVC) |

Comment alerts and system announcements are strictly server-to-browser pushes. Short polling wastes database reads and HTTP connections when nothing has changed, while WebSocket introduces connection upgrade handling and bidirectional session management that a one-way feed never uses. SSE fits straight into Spring MVC and existing HTTP/1.1 or HTTP/2 load balancers, and the browser's native `EventSource` API handles automatic reconnection out of the box.

SSE also has clear boundaries where it is the wrong fit. Native `EventSource` cannot attach a custom `Authorization` header, so a Bearer-JWT API needs either a `fetch`-based streaming client/polyfill or cookie-based authentication with proper `SameSite` and CSRF protection. And if a feature needs frequent client-to-server messaging—such as live chat or collaborative editing—WebSocket is the right transport instead.

## Registering and removing emitters

A single user often keeps multiple browser tabs or devices open at once. Storing only one emitter per email would drop older tabs whenever a new tab connects. To support multi-tab subscriptions cleanly, I indexed active streams in `ConcurrentHashMap<String, CopyOnWriteArrayList<SseEmitter>>` keyed by the authenticated user's email. When a notification arrives, `sendToUser()` broadcasts to every live emitter registered under that email.

```mermaid
flowchart TD
    A["Subscribe (GET /subscribe)"] --> B["Register SseEmitter"]
    B --> C["Send connected and 10 alerts"]
    C --> D["Push live notifications"]
    D --> E["Remove dead emitter"]
```

I chose `CopyOnWriteArrayList` specifically for safe removal during iteration. When `sendToUser()` loops over a user's open tabs and one closed tab throws `IOException`, `sendEvent()` immediately calls `removeEmitter()`. Because `CopyOnWriteArrayList` iterates over an immutable snapshot, removing a broken emitter mid-loop never throws `ConcurrentModificationException` and never interrupts delivery to the user's remaining healthy tabs. The trade-off is that every add or remove copies the backing array, so this structure fits workloads where subscriptions stay open for a while and notification broadcasts outnumber connection churn.

```kotlin
// notification/application/NotificationSseService.kt
package org.project.portfolio.notification.application

import com.fasterxml.jackson.databind.ObjectMapper
import io.github.oshai.kotlinlogging.KotlinLogging
import org.project.portfolio.notification.presentation.response.NotificationResponse
import org.springframework.data.domain.PageRequest
import org.springframework.stereotype.Service
import org.springframework.web.servlet.mvc.method.annotation.SseEmitter
import java.io.IOException
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList

@Service
class NotificationSseService(
    private val notificationQueryService: NotificationQueryService,
    private val objectMapper: ObjectMapper,
) {
    /** Active SSE clients, grouped by email */
    private val emitters = ConcurrentHashMap<String, CopyOnWriteArrayList<SseEmitter>>()

    /** Subscribe to notifications */
    fun subscribe(email: String): SseEmitter {
        val emitter = SseEmitter(SSE_TIMEOUT_MS)
        val userEmitters = emitters.computeIfAbsent(email) { CopyOnWriteArrayList() }
        userEmitters.add(emitter)

        val cleanup = { removeEmitter(email, emitter) }
        emitter.onCompletion(cleanup)
        emitter.onTimeout(cleanup)
        emitter.onError { cleanup() }

        sendEvent(email, emitter, "system", "connected")

        // Send the ten latest notifications
        notificationQueryService.getNotifications(email, PageRequest.of(0, 10)).forEach {
            sendEvent(email, emitter, "notification", objectMapper.writeValueAsString(it))
        }

        return emitter
    }

    /** Send a live alert to a recipient */
    fun sendToUser(
        email: String,
        notification: NotificationResponse,
    ) {
        val userEmitters = emitters[email] ?: return
        val payload = objectMapper.writeValueAsString(notification)
        userEmitters.forEach { emitter ->
            sendEvent(email, emitter, "notification", payload)
        }
    }

    private fun sendEvent(
        email: String,
        emitter: SseEmitter,
        eventName: String,
        data: Any,
    ) {
        try {
            emitter.send(SseEmitter.event().name(eventName).data(data))
        } catch (e: IOException) {
            logger.debug(e) { "Removing failed SSE connection: email=$email" }
            removeEmitter(email, emitter)
        }
    }

    private fun removeEmitter(
        email: String,
        emitter: SseEmitter,
    ) {
        emitters.computeIfPresent(email) { _, list ->
            list.remove(emitter)
            if (list.isEmpty()) null else list
        }
    }

    companion object {
        private const val SSE_TIMEOUT_MS = 60L * 60L * 1000L // One hour
        private val logger = KotlinLogging.logger {}
    }
}
```

Every lifecycle exit—`onCompletion`, `onTimeout`, `onError`, and `IOException` during `send()`—routes through the same `removeEmitter()` method. Inside `removeEmitter()`, `computeIfPresent` removes the closed emitter and returns `null` when the list becomes empty, which deletes the email key from the map and prevents slow memory leaks from inactive users.

Right after registration, `subscribe()` sends a `"connected"` dummy event. If a client opens an SSE stream and the server sends zero bytes before the timeout expires, Spring MVC can surface a `503 Service Unavailable` error on timeout; emitting an initial event establishes the stream immediately. The method then replays the ten most recent notifications so a freshly opened tab or reconnected browser catches up. Because reconnects can replay recent items, the frontend should deduplicate rows using the notification `id`.

```kotlin
// notification/presentation/NotificationController.kt
@GetMapping(path = ["/subscribe"], produces = [MediaType.TEXT_EVENT_STREAM_VALUE])
@PreAuthorize("isAuthenticated()")
fun notificationSubscribe(
    @AuthenticationPrincipal jwt: Jwt,
): SseEmitter {
    return notificationSseService.subscribe(jwt.subject)
}
```

Declaring `produces = [MediaType.TEXT_EVENT_STREAM_VALUE]` sets `Content-Type: text/event-stream` so browsers and intermediate proxies recognize the response as a live stream instead of buffering it as a standard JSON body.

## Sending DTOs across the stream

The `Notification` JPA entity holds a `@ManyToOne` association to `User`. Serializing that entity directly with Jackson's `ObjectMapper` creates two serious bugs. First, Jackson walks the `User` graph and leaks sensitive columns—such as the password hash, phone number, and role list—straight into the SSE stream. Second, once OSIV is turned off and the persistence context closes, accessing any lazy association during serialization throws `LazyInitializationException`.

```kotlin
// notification/domain/Notification.kt
@Entity
@SoftDelete(columnName = "is_deleted")
class Notification(
    @Id @GeneratedValue(strategy = GenerationType.IDENTITY)
    val id: Long = 0,
    val title: String,
    val content: String,
    @ManyToOne
    val receiver: User,
    val sender: String,
) : BaseTimeEntity()
```

I map query and command results to `NotificationResponse` in their transactional scopes. The emitter receives response data. That data contains the fields chosen for the API contract and does not require Hibernate to initialize an entity during serialization.

```kotlin
// notification/presentation/response/NotificationResponse.kt
data class NotificationResponse(
    val id: Long,
    val title: String,
    val content: String,
    val receiverId: Long,
    val sender: String,
    val createdAt: Instant,
) {
    companion object {
        fun from(notification: Notification): NotificationResponse {
            return NotificationResponse(
                id = notification.id,
                title = notification.title,
                content = notification.content,
                receiverId = notification.receiver.id,
                sender = notification.sender,
                createdAt = notification.createdAt,
            )
        }
    }
}
```

```kotlin
// notification/application/NotificationCommandService.kt
@Service
@Transactional
class NotificationCommandService(
    private val notificationRepository: NotificationRepository,
    private val userRepository: UserRepository,
    private val notificationSseService: NotificationSseService,
) {
    fun sendNotification(
        notificationRequestDto: NotificationRequestDto,
        sender: String,
    ) {
        val receiverId = notificationRequestDto.receiver
        if (receiverId == null) {
            userRepository.findAll().forEach { user ->
                val saved = saveNotification(notificationRequestDto, receiver = user, sender = sender)
                notificationSseService.sendToUser(user.email, NotificationResponse.from(saved))
            }
        } else {
            userRepository.findByIdOrNull(receiverId)?.let { user ->
                val saved = saveNotification(notificationRequestDto, receiver = user, sender = sender)
                notificationSseService.sendToUser(user.email, NotificationResponse.from(saved))
            }
        }
    }
}
```

The [domain notification listeners](/en/posts/wanted-be-challenge-async-event-mdc/) invoke the notification operation after the originating transaction commits. The storage of a notification and the delivery to an open connection are different events. If one SSE send fails, the stored notification can still appear when the client reconnects.

## Releasing database resources before the stream waits

Spring Boot enables `spring.jpa.open-in-view` (OSIV) by default. Under OSIV, `OpenEntityManagerInViewInterceptor` keeps the Hibernate `EntityManager` open until the HTTP response finishes. For a normal 30 ms JSON endpoint, that overhead is easy to overlook. For an SSE stream that stays open for an hour after reading ten initial notifications, holding onto a borrowed database connection is catastrophic: as soon as concurrent subscribers reach HikariCP's default pool size of 10, every unrelated API endpoint stalls and fails with `SQLTransientConnectionException`.

> Whenever a Spring Boot service exposes long-lived streaming endpoints such as SSE, setting `spring.jpa.open-in-view: false` is mandatory to prevent database connection pool exhaustion.
{: .prompt-warning }

```yaml
# src/main/resources/application.yml
spring:
  threads:
    virtual:
      enabled: true

  lifecycle:
    timeout-per-shutdown-phase: 30s

  jpa:
    open-in-view: false
    properties:
      hibernate:
        default_batch_fetch_size: 100

server:
  shutdown: graceful
```

Each setting plays a distinct role in keeping long-lived connections predictable:

- **Disable OSIV (`open-in-view: false`)**: The initial `getNotifications()` query acquires a connection, fetches ten DTOs, and returns the connection to HikariCP the moment its service transaction ends. The one-hour SSE stream holds zero database connections while idle.
- **Java 21 virtual threads (`virtual.enabled: true`)**: Virtual threads allow blocking I/O during initial lookups or broadcast loops to unmount cheaply without exhausting OS platform threads. They do not, however, create extra database connections or speed up a stalled client, so pool sizing and OSIV still matter.
- **Graceful shutdown (`shutdown: graceful`, `30s`)**: On `SIGTERM`, Spring Boot stops accepting new requests and waits up to 30 seconds for in-flight work. One-hour SSE streams that outlast the grace window close cleanly, and the browser's `EventSource` automatically reconnects to a healthy replica.

## Running behind a proxy and across instances

SSE setups that work locally often stall or disconnect once placed behind a reverse proxy. Nginx buffers upstream responses by default, which holds small SSE frames until the buffer fills. Disable buffering on the SSE route with `proxy_buffering off;` or return an `X-Accel-Buffering: no` header from the application. Nginx also enforces a default 60-second `proxy_read_timeout`; if alerts arrive less often than every minute, either raise the upstream read timeout or emit a lightweight heartbeat event on a fixed interval. Test reconnection through the actual load balancer because each network hop can impose its own idle timeout.

Keeping the `emitters` map in local JVM memory also introduces an architectural trade-off once the service scales horizontally:

| Topology | Benefit | Limitation |
| :--- | :--- | :--- |
| Single-JVM `ConcurrentHashMap` | Zero external broker setup for one replica | Alerts sent from Replica A miss users connected to Replica B |
| Redis Pub/Sub + local `emitters` | Broadcasts live events across every replica | Pub/Sub is non-persistent; database history is still required for disconnects |

When running two or more replicas, publish `NotificationResponse` payloads to a **Redis Pub/Sub** channel and let each replica forward the message only to matching users in its local `emitters` map. Because Redis Pub/Sub does not retain messages for offline clients, keep the database-backed notification history and reconnect replay intact so missed alerts still appear when the browser reconnects.

Before deploying SSE notifications to production, check these four items:

- [ ] Open two browser tabs for the same account, close one tab, and confirm the remaining tab still receives live alerts.
- [ ] Trigger both a stream timeout and an abrupt client disconnect (`IOException`), then verify that obsolete emitters and empty email keys are removed from the registry.
- [ ] Monitor HikariCP active connection metrics while multiple SSE streams stay open past their initial history query to confirm zero connection pinning.
- [ ] Verify proxy buffering (`proxy_buffering off`), idle read timeouts, and automatic browser reconnection when one replica restarts.

{% linkpreview "https://docs.spring.io/spring-framework/reference/web/webmvc/mvc-ann-async.html" %}
