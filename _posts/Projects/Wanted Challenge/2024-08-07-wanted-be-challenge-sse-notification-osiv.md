---
title: "Spring MVC SseEmitter 기반 실시간 알림 구현과 OSIV 커넥션 관리"
description: "Spring MVC SseEmitter로 단방향 실시간 알림을 구현하고, 다중 탭 생명주기 관리와 OSIV 비활성화, Java 21 Virtual Threads로 장기 연결 리소스를 제어하는 방법을 정리합니다."
date: 2024-08-07 12:00:00 +0900
tags: [spring-boot, kotlin, sse, jpa, concurrency]
alt_url: /en/posts/wanted-be-challenge-sse-notification-osiv/
mermaid: true
image:
  path: /assets/images/2024-08-01/wanted-challenge-banner.jpg
  alt: "SseEmitter 기반 실시간 알림과 OSIV 커넥션 관리"
---

> Spring MVC의 `SseEmitter`로 단방향 실시간 알림을 구현하면서 적용한 다중 탭 동시성 제어, DTO 직렬화, 장기 연결의 OSIV 커넥션 관리 전략을 정리합니다.

> 본 글은 Spring Boot 3.5 / Kotlin 1.9 / Java 21 환경을 기준으로 작성되었습니다.
{: .prompt-info }

## 실시간 알림에 WebSocket 대신 SSE를 선택한 이유

서버에서 클라이언트로 이벤트를 전달하는 방식은 Polling, WebSocket, SSE(Server-Sent Events)로 나뉩니다.

| 구분 | Polling | WebSocket | SSE (`SseEmitter`) |
| :--- | :--- | :--- | :--- |
| 방향 | 요청 기반 단방향 | 양방향 전이중 | 서버 → 클라이언트 단방향 |
| 프로토콜 | HTTP | 별도 (`ws://`) | 표준 HTTP (`text/event-stream`) |
| 재연결 | 직접 구현 | 직접 구현 | 브라우저 `EventSource` 지원 |
| 구현 비용 | 낮음 (요청 누적) | 높음 (세션 관리) | 낮음 (Spring MVC 내장) |

댓글이나 공지 알림은 서버에서 클라이언트로만 보내는 단방향 푸시입니다. Polling은 변경 사항이 없을 때도 주기적인 요청이 쌓여 DB와 네트워크 부하를 키우고, WebSocket은 별도 프로토콜 업그레이드와 양방향 세션·하트비트 관리가 필요해 단순 알림 요구사항에 비해 운영 비용이 큽니다. SSE는 기존 HTTP/1.1 및 HTTP/2 인프라와 Spring MVC의 `SseEmitter`를 그대로 활용할 수 있고, 브라우저 `EventSource`의 자동 재연결 기능도 기본으로 얻을 수 있습니다.

반면 도입하지 말아야 할 경계도 분명합니다. 브라우저 표준 `EventSource`는 커스텀 `Authorization` 헤더를 붙일 수 없어 JWT 기반 인증을 쓰려면 `event-source-polyfill`이나 `fetch` 스트림 래퍼, 또는 `HttpOnly` 쿠키 인증 설계가 필요합니다. 또한 실시간 채팅이나 협업 편집처럼 클라이언트에서 서버로 빈번하게 메시지를 보내야 하는 양방향 시나리오라면 SSE 대신 WebSocket을 선택하는 편이 맞습니다.

## SseEmitter 생명주기와 다중 탭 연결 관리

한 사용자가 여러 브라우저 탭이나 기기에서 동시에 구독할 수 있으므로, `ConcurrentHashMap<String, CopyOnWriteArrayList<SseEmitter>>`로 이메일별 다중 연결을 관리했습니다.

```mermaid
flowchart TD
    A["구독 요청 (GET /subscribe)"] --> B["SseEmitter 생성 및 컬렉션 등록"]
    B --> C["connected 더미 이벤트·최근 10건 전송"]
    C --> D["알림 발생 시 Emitter 순회 전송"]
    D --> E["완료·타임아웃·IOException 시 즉시 제거"]
```

`CopyOnWriteArrayList`를 쓴 이유는 순회 중 삭제 안전성 때문입니다. 알림을 순회 전송하다 끊어진 연결에서 `IOException`이 발생해 `removeEmitter()`를 호출해도 스냅샷 기반 순회 덕분에 `ConcurrentModificationException`이 발생하지 않습니다. 물론 연결 추가·제거마다 내부 배열을 복사하는 비용이 있으므로, 구독 변경이 극도로 잦은 환경보다는 **구독 유지 시간은 길고 알림 발송 순회가 더 잦은 패턴**에 적합합니다.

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
    /** 현재 연결된 모든 SSE 클라이언트 (이메일별 다중 연결 지원) */
    private val emitters = ConcurrentHashMap<String, CopyOnWriteArrayList<SseEmitter>>()

    /** 알림 구독 */
    fun subscribe(email: String): SseEmitter {
        val emitter = SseEmitter(SSE_TIMEOUT_MS)
        val userEmitters = emitters.computeIfAbsent(email) { CopyOnWriteArrayList() }
        userEmitters.add(emitter)

        val cleanup = { removeEmitter(email, emitter) }
        emitter.onCompletion(cleanup)
        emitter.onTimeout(cleanup)
        emitter.onError { cleanup() }

        sendEvent(email, emitter, "system", "connected")

        // 최근 10개의 알림을 초기 전송
        notificationQueryService.getNotifications(email, PageRequest.of(0, 10)).forEach {
            sendEvent(email, emitter, "notification", objectMapper.writeValueAsString(it))
        }

        return emitter
    }

    /** 특정 사용자에게 실시간 SSE 알림 전송 */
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
            logger.debug(e) { "SSE 전송 실패로 연결 제거: email=$email" }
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
        private const val SSE_TIMEOUT_MS = 60L * 60L * 1000L // 1시간
        private val logger = KotlinLogging.logger {}
    }
}
```

`onCompletion`, `onTimeout`, `onError`와 `IOException` 예외 경로를 모두 `removeEmitter()`로 통합하고, `computeIfPresent`로 리스트가 비면 키까지 제거해 메모리 누수를 막았습니다. 구독 직후 `"connected"` 더미 이벤트를 보내는 이유는 첫 데이터 없이 타임아웃될 때 발생하는 `503 Service Unavailable`을 예방하기 위함입니다. 컨트롤러에서는 `produces = [MediaType.TEXT_EVENT_STREAM_VALUE]`를 지정합니다.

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

## 엔티티 직접 직렬화 방지와 NotificationResponse 설계

`Notification` 엔티티는 `@ManyToOne`으로 `User`를 참조합니다.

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

엔티티를 그대로 `ObjectMapper`로 직렬화하면 `User`의 해시된 `password`, `phone`, `roles` 같은 민감 정보가 SSE 페이로드로 유출됩니다. 또한 트랜잭션 외부에서 지연 로딩 필드에 접근해 `LazyInitializationException`이 터질 위험도 있습니다.

따라서 조회(`NotificationQueryService`)와 발송(`NotificationCommandService`) 모두 `@Transactional` 경계 안에서 `NotificationResponse` DTO로 평탄화한 뒤 전송 계층으로 넘깁니다.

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

## 장기 SSE 연결에서 OSIV 비활성화와 Virtual Threads 설정

Spring Boot의 `spring.jpa.open-in-view`(OSIV) 기본값은 `true`입니다. 이 상태에서는 `OpenEntityManagerInViewInterceptor`가 HTTP 응답이 끝날 때까지 영속성 컨텍스트와 DB 커넥션을 반환하지 않습니다. 1시간짜리 SSE 연결이 초기 알림 10건을 조회한 뒤 커넥션을 붙잡고 있으면, 동시 구독자 수가 HikariCP 기본 풀 크기(10)에 도달하는 순간 전체 API가 `SQLTransientConnectionException`으로 마비됩니다.

> SSE처럼 응답 스트림을 장시간 유지하는 엔드포인트가 있다면 `spring.jpa.open-in-view: false` 설정은 필수입니다.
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

- **OSIV 비활성화 (`open-in-view: false`)**: `getNotifications()` 트랜잭션 종료 즉시 커넥션을 풀에 반환해, 이후 1시간 동안 SSE가 유지되어도 DB 커넥션을 점유하지 않습니다.
- **Java 21 Virtual Threads (`virtual.enabled: true`)**: 초기 조회나 대량 알림 전송 I/O 구간에서 가상 스레드가 경량 스케줄링되어 플랫폼 스레드 고갈을 방지합니다.
- **Graceful Shutdown (`shutdown: graceful`, `30s`)**: 배포 시 `SIGTERM`을 받으면 신규 요청을 차단하고 진행 중인 요청을 마무리합니다. 1시간짜리 SSE 연결은 유예 시간 후 정리되며, 클라이언트는 `EventSource` 재연결로 새 인스턴스에 재구독합니다.

## 운영 환경 고려사항과 다중 인스턴스 확장

리버스 프록시 앞단 설정을 놓치면 로컬에서는 잘 되던 SSE가 운영에서 뭉쳐서 도착하거나 중간에 끊깁니다. Nginx는 기본적으로 업스트림 응답을 버퍼링하므로, SSE 라우트에 `proxy_buffering off;`를 지정하거나 애플리케이션 응답에 `X-Accel-Buffering: no` 헤더를 내려주어야 이벤트가 즉시 플러시됩니다. 또한 `proxy_read_timeout` 기본값(60초)보다 알림 간격이 길면 프록시가 유휴 연결을 끊어버리므로, 타임아웃을 늘리거나 주기적인 heartbeat 이벤트를 전송해야 합니다.

현재 `emitters` 맵은 단일 JVM 메모리에만 존재한다는 명확한 트레이드오프가 있습니다.

| 구성 | 장점 | 한계 |
| :--- | :--- | :--- |
| 단일 JVM `ConcurrentHashMap` | 외부 브로커 없이 즉시 구현 가능 | 수평 확장 시 다른 인스턴스에 붙은 사용자 알림 유실 |
| Redis Pub/Sub + 로컬 `emitters` | 다중 인스턴스 간 실시간 팬아웃 지원 | Pub/Sub 자체는 영속성이 없어 오프라인·재연결 구간 별도 조회 필요 |

서버를 2대 이상으로 수평 확장해야 한다면 **Redis Pub/Sub**으로 `NotificationResponse`를 브로드캐스트하고, 각 인스턴스가 자신의 로컬 `emitters`에 해당 사용자가 있을 때만 푸시하는 구조로 확장해야 합니다. 이때도 Redis Pub/Sub은 메시지를 영속 저장하지 않으므로, DB 저장과 재연결 시 최근 알림 조회(또는 `Last-Event-ID` 기반 보정)를 함께 유지해야 누락을 막을 수 있습니다.

실무 적용 전 점검할 체크리스트는 다음과 같습니다.

- [ ] 동일 계정으로 브라우저 탭 2개를 열어 한 탭을 닫았을 때 남은 탭으로 알림이 계속 수신되는지 확인
- [ ] 타임아웃과 강제 연결 끊김(`IOException`) 이후 `emitters` 맵에 종료된 인스턴스가 남지 않는지 확인
- [ ] `spring.jpa.open-in-view: false` 적용 후 장시간 SSE 연결 상태에서 HikariCP 활성 커넥션 수가 증가하지 않는지 확인
- [ ] 리버스 프록시 환경에서 버퍼링 해제(`proxy_buffering off`)와 유휴 타임아웃·재연결 동작 검증

{% linkpreview "https://docs.spring.io/spring-framework/reference/web/webmvc/mvc-ann-async.html" %}
