---
title: "Blocking·Non-Blocking I/O와 리눅스 epoll, Tomcat·Netty 아키텍처"
description: "Sync·Async와 Blocking·Non-Blocking 4가지 I/O 모델, 리눅스 epoll의 내부 자료구조, Tomcat NIO와 Netty EventLoop, Java 21~25 Virtual Threads 시대의 선택 기준과 진단 명령을 정리합니다."
date: 2024-12-02 12:00:00 +0900
tags: [java, linux, networking, concurrency, reactive]
alt_url: /en/posts/blocking-non-blocking-io-epoll-tomcat-vs-netty/
mermaid: true
---

> Spring MVC와 WebFlux를 흔히 "Tomcat은 Blocking, Netty는 Non-Blocking"으로 요약하지만, Tomcat 역시 리눅스 `epoll` 멀티플렉싱을 씁니다. 커널 I/O 모델 4가지, `epoll` 구조, Tomcat·Netty, Java 21~25 Virtual Threads 선택 기준과 진단 명령을 정리합니다.

> Linux Kernel 6.x (`epoll`), Java 21~25 (JEP 444·491), Spring Boot 3.x (Tomcat 10.1 / Reactor Netty) 기준입니다.
{: .prompt-info }

트래픽이 몰릴 때 Tomcat 워커가 묶이거나 Netty 헬스 체크가 멈추는 장애는 커널 소켓 이벤트와 JVM 스레드 경계를 이해해야 원인을 짚을 수 있습니다. 파일 디스크립터와 `ulimit` 기초는 [리눅스 파일 디스크립터(FD)와 ulimit 조정](/posts/linux-file-descriptors-pipes-and-ulimit-tuning/)에서, `ss`와 네트워크 스택 진단은 [리눅스 네트워크 스택 기초와 ss·ip 진단](/posts/linux-network-stack-sockets-dns-ss-ip/)에서 먼저 다뤘습니다.

## 1. Blocking·Non-Blocking과 Sync·Async의 4가지 I/O 모델

**Blocking/Non-Blocking**은 시스템 콜 시 제어권을 즉시 돌려받는지 여부이고, **Sync/Async**는 완료 확인과 데이터 복사를 누가 주도하는지 구분합니다.

소켓 `read()`는 **(1) 커널 수신 버퍼에 패킷이 도착할 때까지 대기**와 **(2) 커널 버퍼에서 유저 버퍼로 복사** 두 단계로 나뉩니다. Blocking I/O는 두 단계 모두 스레드를 재우지만, Non-Blocking(`O_NONBLOCK`)은 1단계에서 데이터가 없으면 즉시 `EAGAIN`/`EWOULDBLOCK`을 반환합니다.

| I/O 모델 | 제어권 반환 | 완료·복사 주체 | 대표 API |
| :--- | :--- | :--- | :--- |
| **Sync + Blocking** | 1·2단계 완료 후 | 호출 스레드 대기·수령 | `InputStream.read()`, JDBC |
| **Sync + Non-Blocking** | 즉시 (`EAGAIN`) | 준비 확인 후 `read()` 복사 | `O_NONBLOCK` + `epoll`, Java NIO, Netty |
| **Async + Blocking** | 비동기 후 대기 | 피호출자 통지, 호출자 대기 | `CompletableFuture.get()`, `Mono.block()` |
| **Async + Non-Blocking** | 즉시 반환 | 커널이 복사까지 완료 후 통지 | Linux `io_uring`, Windows IOCP |

`epoll`, Java NIO, Netty는 POSIX 분류상 **Sync + Non-Blocking(I/O 멀티플렉싱)**입니다. `epoll_wait()`는 읽기 가능 상태만 알리고, 2단계 버퍼 복사는 이벤트 루프가 직접 `read()`로 수행합니다. 복사까지 커널이 끝내는 진정한 Async + Non-Blocking은 `io_uring`·IOCP이며, Netty의 비동기성은 `ChannelFuture`·콜백 API 모델에서 나옵니다.

## 2. select·poll의 한계와 리눅스 epoll 내부 동작 원리

연결당 OS 스레드 1개 방식은 동시 접속 1만 건(C10K)에서 스레드당 ~1MB 스택 메모리(10GB)와 [컨텍스트 스위칭·캐시 미스 비용](/posts/process-thread-context-switching-and-virtual-memory/)으로 무너집니다. 이를 해결하는 I/O 멀티플렉싱은 세 단계로 진화했습니다.

- **`select`**: 고정 비트맵(`FD_SETSIZE = 1024`)을 매번 커널로 복사하고 반환 후 `O(N)` 순회합니다.
- **`poll`**: 가변 배열(`pollfd[]`)로 1,024개 한계는 풀었지만 전체 복사·`O(N)` 스캔 병목은 같습니다.
- **`epoll`**: FD를 커널 자료구조에 한 번만 등록하고 활성 소켓 `K`개만 **`O(1)`**로 반환합니다.

```mermaid
flowchart TD
    A["수만 개 클라이언트 소켓 FD"] -->|"epoll_ctl 등록 (O(log N))"| B["커널 eventpoll 레드-블랙 트리"]
    B -->|"NIC 인터럽트 및 ep_poll_callback"| C["커널 Ready List (연결 리스트)"]
    C -->|"epoll_wait 활성 FD K개 반환"| D["Tomcat Poller / Netty EventLoop"]
    D -->|"read/write 시스템 콜"| E["유저 공간 버퍼 복사 및 핸들러"]
```

`epoll`은 `struct eventpoll`의 **RB-Tree**와 **Ready List**를 세 시스템 콜로 제어합니다. `epoll_create1()`이 두 구조를 만들고, `epoll_ctl()`이 FD를 RB-Tree에 `O(log N)`으로 관리하며 `ep_poll_callback`을 겁니다. 패킷이 도착하면 콜백이 FD를 Ready List에 넣고, `epoll_wait()`는 활성 `K`개만 반환합니다.

| 구분 | Level-Triggered (LT, 기본) | Edge-Triggered (ET, `EPOLLET`) |
| :--- | :--- | :--- |
| **알림** | 미읽은 바이트가 남으면 반복 통지 | "비어 있음 → 도착" 전이 시 1회 통지 |
| **특성** | 일부만 읽어도 재통지되어 안전 | `EAGAIN`까지 루프로 끝까지 읽어야 함 |
| **JVM** | Java NIO `EPollSelectorImpl` (Tomcat, `NioEventLoopGroup`) | Netty 네이티브 (`EpollEventLoopGroup`, Linux 전용) |

Java 표준 `Selector`는 OS 이식성을 위해 LT를 쓰며, Netty `netty-transport-native-epoll`은 JNI로 ET를 직접 호출해 중복 깨어남과 래퍼 할당을 줄입니다.

## 3. Tomcat NIO Connector의 Acceptor·Poller·Worker 구조

Spring Boot 3.x의 Tomcat 10.1은 **NIO 커넥터(`Http11NioProtocol` / `NioEndpoint`)**가 기본이며, 연결 수락과 소켓 감시에 `epoll`을 씁니다. Netty와의 차이는 `epoll_wait()` 이후 요청을 실행하는 스레드 구조에서 갈립니다.

```mermaid
flowchart TD
    A["클라이언트 TCP 연결 요청"] -->|"accept() & LimitLatch 확인"| B["Acceptor 스레드 (기본 1개)"]
    B -->|"PollerEvent 큐 등록"| C["Poller 스레드 (epoll Selector)"]
    C -->|"OP_READ 감지 후 위임"| D["Worker Thread Pool (기본 max 200)"]
    D -->|"Filter / Controller / JDBC"| E["HTTP 응답 및 Keep-Alive 재등록"]
```

- **`Acceptor`**: `LimitLatch`로 `max-connections`를 확인한 뒤 소켓을 수락해 Non-Blocking으로 전환하고 `Poller`에 넘깁니다.
- **`Poller`**: `epoll` 기반 `Selector`로 유휴 Keep-Alive 소켓을 `OP_READ`로 감시하며 워커 스레드를 점유하지 않습니다.
- **`Worker Thread Pool` (`http-nio-8080-exec-*`)**: 요청이 도착하면 `SocketProcessor`를 받아 **Thread-per-Request**로 파싱, 필터, `@Controller`, JDBC 대기, 응답을 동기 실행합니다.

```yaml
# src/main/resources/application.yml
server:
  tomcat:
    threads:
      max: 200            # 동시 요청 실행 Worker 스레드 상한 (기본 200)
      min-spare: 10       # 최소 유휴 Worker 스레드
    max-connections: 8192 # Poller(epoll)가 유지할 최대 TCP 연결 수
    accept-count: 100     # max-connections 초과 시 OS Accept Queue 한도
```

`threads.max: 200`은 동시 접속자 한도가 아닙니다. 유휴 Keep-Alive 클라이언트 5,000명은 `max-connections: 8192` 안에서 `Poller`가 감시하고, `threads.max`는 **같은 시점에 실제 요청을 실행하거나 DB·외부 API를 블로킹 대기 중인 요청 수의 상한**입니다.

## 4. Netty EventLoopGroup과 ByteBuf Zero-Copy 아키텍처

Reactor Netty는 **Reactor 패턴**에 따라 소수 `EventLoop`가 `epoll` 감지부터 디코딩, 라우팅, 논블로킹 다운스트림 호출, 응답 인코딩까지 한 스레드에서 처리합니다.

- **`Boss EventLoopGroup`**: 스레드 1개로 `OP_ACCEPT`만 수락해 새 `SocketChannel`을 워커 `EventLoop`에 영구 배정합니다.
- **`Worker EventLoopGroup`**: 코어 수 기반 고정 스레드(`max(4, cores)`)가 각자 `Selector`/`epoll`과 MPSC 큐를 가집니다. 한 `Channel`은 종료까지 같은 스레드에서만 실행되어 락 경합과 전환이 없습니다.

| 구분 | `NioEventLoopGroup` | `EpollEventLoopGroup` (Linux JNI) |
| :--- | :--- | :--- |
| **기반** | Java `Selector` (LT) | 커널 `epoll` 직접 호출 (ET 지원) |
| **이식성** | 전 OS 공통 | Linux 전용 (`netty-transport-native-epoll`) |
| **특징** | `SelectionKey` 래퍼 할당 | 할당 최소화, `SO_REUSEPORT`·`TCP_FASTOPEN` 지원 |

메모리 계층의 핵심은 **`ByteBuf`**입니다. JVM Heap `byte[]`를 소켓에 쓰면 네이티브 버퍼로 추가 복사가 필요하지만, Netty는 **Off-Heap Direct Buffer**를 `PooledByteBufAllocator`로 슬랩 풀링해 복사와 GC 압력을 줄입니다. 헤더·바디 결합은 `CompositeByteBuf`로 논리적 Zero-Copy를, 파일 전송은 `DefaultFileRegion`(`sendfile(2)`)으로 커널 Zero-Copy를 수행합니다.

```java
// Netty 전송 계층 자동 선택 패턴 (Reactor Netty 내부 구조)
EventLoopGroup bossGroup = Epoll.isAvailable()
    ? new EpollEventLoopGroup(1) : new NioEventLoopGroup(1);
EventLoopGroup workerGroup = Epoll.isAvailable()
    ? new EpollEventLoopGroup() : new NioEventLoopGroup();
```

> Direct Buffer는 JVM Heap 바깥에 할당되므로 커스텀 핸들러에서 `ReferenceCountUtil.release()`를 누락하면 `OutOfDirectMemoryError`가 발생합니다. 운영에서는 `-XX:MaxDirectMemorySize`를 명시하고 테스트에서 `-Dio.netty.leakDetection.level=PARANOID`로 누수를 점검해야 합니다.
{: .prompt-warning }

## 5. Java 21~25 Virtual Threads 시대의 Tomcat vs Netty 선택 기준

**Java 21 Virtual Threads(JEP 444)**와 **Java 24·25 LTS에서 `synchronized` 피닝을 해소한 JEP 491** 이후 선택 기준이 달라졌습니다. `spring.threads.virtual.enabled=true`를 켜면 Tomcat 워커가 `VirtualThreadPerTaskExecutor`로 바뀌어, JDBC·`RestClient` 대기 시 가상 스레드가 언마운트되고 JVM `Poller`(`epoll`)가 소켓을 감시합니다. 명령형 코드와 스택 트레이스를 유지하면서 높은 I/O 동시성을 얻습니다. 세부 원리는 [Java 21 Virtual Threads와 Carrier Thread Pinning 가이드](/posts/java-21-virtual-threads-carrier-pinning-guide/)를 참고하세요.

| 비교 항목 | Tomcat (Platform) | Tomcat + Virtual Threads | Netty (WebFlux) |
| :--- | :--- | :--- | :--- |
| **모델** | 명령형 (OS 스레드) | 명령형 (가상 스레드) | 리액티브 (`Mono`/`Flux`) |
| **생태계** | JPA, JDBC, `RestClient` | JPA, JDBC (Java 24+ 피닝 해소) | R2DBC, `WebClient` 전 계층 논블로킹 |
| **메모리** | 스레드당 ~1MB | 수 KB 힙 스택 | 최소 스레드·Off-Heap Zero-Copy |
| **디버깅** | 직관적 스택·MDC | 직관적 스택 (`ScopedValue`) | 비동기 스택 추적·전파 부담 |
| **적합** | 일반 CRUD | 외부 API Fan-out, LLM 호출 | 게이트웨이, SSE/WS, 백프레셔 |

**도입 금지 기준**도 분명합니다. JPA/JDBC나 블로킹 SDK가 핵심이면 **WebFlux + Netty를 피해야 합니다**. 영상 인코딩·암호화 같은 CPU 집약 작업은 Virtual Threads나 WebFlux 모두 코어 한계를 넘지 못하며, 가상 스레드에서는 HikariCP 앞에 `Semaphore` 등 Bulkhead를 두어야 DB 과부하를 막습니다. 수십만 장수명 WebSocket/SSE, Reactive Streams 백프레셔, Zero-Copy 프록시에는 여전히 Netty가 유리합니다.

## 6. ss·lsof·jstack으로 확인하는 커널 소켓과 JVM 스레드 진단

장애나 부하 테스트 중에는 `ss`, `lsof`, `jstack` 세 명령으로 병목 계층을 즉시 분리할 수 있습니다.

```bash
# 1. 리스닝 소켓 Accept Queue(Recv-Q)와 백로그 상한(Send-Q) 확인
ss -lnt '( sport = :8080 )'

# 2. 8080 포트 TCP 상태(ESTABLISHED, TIME_WAIT 등) 분포 집계
ss -ant '( sport = :8080 )' | awk 'NR>1 {print $1}' | sort | uniq -c

# 3. JVM의 소켓/epoll FD 총량과 eventpoll 인스턴스 확인
lsof -p <JVM_PID> | grep -E 'IPv4|IPv6|eventpoll' | wc -l
ls -l /proc/<JVM_PID>/fd | grep anon_inode:eventpoll

# 4. Tomcat 워커 및 Netty EventLoop 스레드 스택 점검
jstack <JVM_PID> | grep -E "http-nio-8080-exec-|reactor-http-epoll-|nioEventLoopGroup" -A 12
```

`ss -lnt`에서 `Recv-Q`가 `Send-Q`(`min(accept-count, net.core.somaxconn)`)에 닿으면 연결 수락이 밀려 패킷 드롭과 타임아웃이 시작됩니다. `lsof` FD 수가 `ulimit -n`에 근접하면 `Too many open files`가 발생합니다. `jstack`에서 `reactor-http-epoll-*`가 `Native.epollWait0`에 있으면 정상이지만 `Thread.sleep`·`HikariPool.getConnection`에 걸려 있으면 EventLoop 블로킹입니다. Tomcat `http-nio-8080-exec-*`가 `socketRead0`에 묶여 있다면 외부 지연으로 워커 풀이 고갈되어 [연결 재사용과 타임아웃 연쇄 장애](/posts/tcp-handshake-time-wait-connection-reuse/)로 번지는 중입니다.

## 7. 운영 함정: EventLoop 기아 현상, 스레드 고갈과 점검 체크리스트

> Netty(WebFlux) `EventLoop`에서 `Thread.sleep()`, 동기 JDBC/JPA, `RestTemplate`, `Mono.block()`을 호출하면 서버 전체가 응답 불능에 빠집니다.
{: .prompt-warning }

4코어 파드의 WebFlux는 4개 `EventLoop`가 수천 소켓을 순환합니다. 핸들러가 3초 걸리는 JDBC 쿼리를 `EventLoop`에서 직접 실행하면 단 4건의 동시 요청만으로 모든 `EventLoop`가 멈추고 `/actuator/health`까지 타임아웃되는 **EventLoop 기아 현상**이 터집니다. 불가피한 동기 호출은 `Schedulers.boundedElastic()`으로 격리하고 테스트에 **BlockHound**를 붙여 차단합니다.

```kotlin
// src/main/kotlin/com/example/profile/LegacyProfileService.kt
fun loadLegacyProfile(userId: Long): Mono<UserProfile> =
    Mono.fromCallable { legacyJdbcRepository.findById(userId) }
        .subscribeOn(Schedulers.boundedElastic())
```

```kotlin
// src/test/kotlin/com/example/BlockHoundSetupTest.kt
// testImplementation("io.projectreactor.tools:blockhound:1.0.10.RELEASE")
@BeforeAll
fun setupBlockHound() {
    BlockHound.install()
}
```

반면 Tomcat에서는 외부 API Read Timeout 누락으로 워커 200개가 묶이는 **스레드 풀 고갈**이 대표 장애입니다. Virtual Threads를 켜면 워커 고갈 대신 HikariCP나 다운스트림이 무제한 동시 요청에 압사하므로 타임아웃과 Bulkhead를 함께 설계해야 합니다.

- [ ] **드라이버 호환성**: WebFlux/Netty 채택 전 DB(R2DBC), Redis, HTTP, 사내 SDK의 논블로킹 지원 여부를 확인했는가?
- [ ] **EventLoop 보호**: 테스트에 `BlockHound`를 적용하고 불가피한 동기 호출은 `boundedElastic()`으로 격리했는가?
- [ ] **타임아웃·Bulkhead**: Tomcat의 모든 HTTP 클라이언트·JDBC 풀에 Connect/Read Timeout과 동시성 상한을 두었는가?
- [ ] **백로그·FD 한도**: 부하 테스트에서 `ss -lnt` `Recv-Q`와 `ulimit -n`이 `max-connections` 대비 여유 있는가?
- [ ] **Off-Heap 모니터링**: Netty에 `-XX:MaxDirectMemorySize`를 지정하고 Direct Buffer 추이를 추적하는가?

### 참고 자료

{% linkpreview "https://man7.org/linux/man-pages/man7/epoll.7.html" %}

{% linkpreview "https://tomcat.apache.org/tomcat-10.1-doc/config/http.html" %}

{% linkpreview "https://netty.io/wiki/native-transports.html" %}

{% linkpreview "https://openjdk.org/jeps/444" %}

{% linkpreview "https://openjdk.org/jeps/491" %}
