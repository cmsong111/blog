---
title: "Java 21~25 Virtual Threads 내부 스케줄링과 Pinning 대응"
description: "Java 21 Virtual Threads의 ForkJoinPool Carrier·Continuation 스케줄링 원리, JDK 24·25 LTS JEP 491 이후의 Pinning 변화, ScopedValue와 JFR 진단 기준을 정리합니다."
date: 2024-12-30 12:00:00 +0900
tags: [java, concurrency, spring-boot, performance]
alt_url: /en/posts/java-21-virtual-threads-carrier-pinning-guide/
mermaid: true
---

> Java 21의 Virtual Threads(JEP 444)는 동기식 블로킹 코드를 유지하면서도 수만 건의 동시 I/O를 처리하는 JVM 경량 스레드 모델입니다. Carrier Thread·Continuation 스케줄링 원리, JDK 24·25 LTS(JEP 491)로 해소된 `synchronized` Pinning과 남는 제약, JFR·`jcmd` 진단과 운영 체크리스트를 정리합니다.

> **Java 21 LTS (JEP 444)**와 **Spring Boot 3.2+**를 기본으로 하며, **JDK 24 / JDK 25 LTS**의 **JEP 491(Synchronize Virtual Threads without Pinning)**과 **JEP 506(Scoped Values 정식 채택)** 변경 사항을 반영해 최신화했습니다.
{: .prompt-info }

## 1. Platform Thread의 I/O 병목과 Virtual Threads 도입 배경

Spring MVC(Tomcat)의 Thread-per-Request 모델은 요청 하나에 OS 커널 스레드와 1:1 매핑되는 **Platform Thread**를 배정합니다. 로직이 직관적이고 예외 스택 트레이스가 완전하지만, 기본 설정(`-Xss`) 기준 스레드당 약 1MB 네이티브 스택과 OS 컨텍스트 스위칭 비용 때문에 보통 `server.tomcat.threads.max`를 200개 내외로 제한합니다.

문제는 백엔드 요청 시간의 대부분이 CPU 연산이 아니라 DB 쿼리나 외부 API 응답을 기다리는 **블로킹 I/O 대기**라는 점입니다. 외부 API가 300ms만 지연되어도 200개 스레드가 모두 소켓 대기에 묶이고, CPU는 한가한데 신규 요청은 큐에서 타임아웃됩니다. 리틀의 법칙(`처리량 = 동시성 / 평균 지연시간`)상 처리량을 높이려면 동시성 상한을 넓혀야 하지만, OS 스레드는 메모리와 커널 한계로 무한정 늘릴 수 없습니다.

Spring WebFlux 같은 리액티브 모델이 대안이지만, 비동기 체이닝(`Mono`/`Flux`) 재작성 부담과 단절된 스택 트레이스, JDBC/JPA 호환성 제약이 큽니다. 커널 수준의 `epoll` 기반 I/O 차이는 [블로킹·논블로킹 I/O와 epoll 기반 Tomcat vs Netty 구조](/posts/blocking-non-blocking-io-epoll-tomcat-vs-netty/)에서 따로 정리했습니다. **Virtual Threads**는 JVM이 관리하는 **M:N 유저 모드 경량 스레드**로, 기존 동기식 블로킹 코드를 그대로 두면서도 I/O 대기 중 OS 스레드를 즉시 양보해 고동시성을 확보합니다.

## 2. Carrier Thread와 Continuation 기반 내부 스케줄링 원리

Virtual Thread는 OS가 아니라 JVM 내부 **FIFO 모드 `ForkJoinPool`**이 스케줄링합니다. 실제 CPU 코어에서 코드를 실행하는 기반 Platform Thread를 **Carrier Thread**라 하며, 기본 워커 수(`jdk.virtualThreadScheduler.parallelism`)는 가용 CPU 코어 수와 같습니다. 각 Virtual Thread는 고정 1MB 스택 대신 JVM 힙의 **`Continuation`과 `StackChunk` 객체**로 호출 스택을 관리합니다. 초기 크기가 수백 바이트~수 KB이고 호출 깊이에 따라 동적으로 조절되어 수만 개를 띄워도 메모리 부담이 적습니다.

실행은 **마운트(mount)**와 **언마운트(unmount)**로 이어집니다. 스케줄러가 Virtual Thread를 유휴 Carrier에 올리면(`mount`) `StackChunk`가 복원되어 실행됩니다. 소켓 I/O, `Thread.sleep()`, `LockSupport.park()`, `BlockingQueue.take()` 같은 JDK 블로킹 호출을 만나면 `VirtualThread.park()`가 동작합니다. JVM은 스택 프레임을 힙 `StackChunk`에 동결해 Carrier에서 분리(`unmount`)하고, 소켓 감시는 내부 `Poller`(Linux `epoll`, macOS `kqueue`)에 넘깁니다.

```mermaid
flowchart TD
    A["Virtual Thread 실행 (Carrier mount)"] --> B["JDK 블로킹 I/O 호출 (VirtualThread.park)"]
    B --> C["StackChunk를 힙에 저장 후 unmount"]
    C --> D["Carrier는 큐의 다른 VT 즉시 mount"]
    C -->|"I/O 준비 완료 (Poller 통지)"| E["ForkJoinPool 재등록 후 유휴 Carrier에 mount"]
```

비워진 Carrier는 즉시 큐의 다음 Virtual Thread를 `mount`하고, 응답이 도착하면 `Poller`가 대기 스레드를 깨워(`unpark`) 재등록합니다. Carrier가 막힐 때는 `jdk.virtualThreadScheduler.maxPoolSize`(기본 256)까지 임시 보상 OS 스레드가 늘어나지만, 근본적으로는 정상 `unmount`를 유지해야 합니다.

## 3. Platform Thread, Virtual Thread, WebFlux 비교와 선택 기준

동시성 모델은 워크로드의 I/O 비중, 기존 라이브러리, 디버깅 요구사항을 기준으로 선택합니다.

| 비교 항목 | Platform Thread (MVC) | Virtual Thread (JDK 21+) | Reactive (WebFlux) |
| :--- | :--- | :--- | :--- |
| **스레드 매핑** | OS 1:1 매핑 | M:N (`ForkJoinPool` Carrier) | 소수 이벤트 루프 (논블로킹) |
| **스택·생성 비용** | 높음 (약 1MB 고정 스택) | 낮음 (수 KB 힙 `StackChunk`) | 요청당 스레드 할당 없음 |
| **블로킹 I/O 처리** | OS 스레드 점유로 병목 | 자동 `unmount`로 고동시성 | 블로킹 시 이벤트 루프 장애 |
| **디버깅·생태계** | 동기식, JDBC/JPA 호환 | 동기식, JDBC/JPA 그대로 호환 | 비동기 체이닝, R2DBC 필요 |
| **적합한 워크로드** | 저동시성 API, CPU 연산 | 외부 API·DB I/O 중심 MVC | 초고밀도 스트리밍·게이트웨이 |

Virtual Thread는 **단일 요청의 지연시간을 줄이지 않습니다.** 50ms 걸리는 쿼리는 여전히 50ms입니다. 스레드 풀 고갈로 인한 큐 대기를 뒤로 미뤄 **전체 처리량 상한**을 높이는 도구입니다. Kotlin 환경이라면 [Kotlin Coroutines vs Java 21 Virtual Threads 비교](/posts/kotlin-coroutines-vs-virtual-threads/)도 함께 참고할 수 있습니다.

**언제 쓰지 말아야 하는가**도 분명합니다. BCrypt 해싱·암호화·영상 인코딩 같은 **CPU 바운드 작업**은 코어 수 이상 병렬화되지 않아 스케줄링 오버헤드만 늘어납니다. 수십만 유휴 커넥션에 세밀한 배압(Backpressure)이 필요한 게이트웨이에서는 여전히 Netty/WebFlux가 유리합니다.

## 4. Java 21의 synchronized Pinning 원인과 ReentrantLock 대응

Java 21 LTS에서 가장 먼저 점검할 제약은 **Carrier Pinning**입니다. Java 21에서는 Virtual Thread가 **`synchronized` 블록(객체 모니터) 내부에서 블로킹 I/O를 호출**하면 JVM이 모니터 소유권을 Carrier와 분리하지 못해 `unmount`가 차단됩니다.

Carrier Pool은 코어 수만큼 작아 영향이 큽니다. 4코어 서버에서 2초 걸리는 결제 API 호출이 `synchronized` 안에 있으면 동시 요청 4건만으로 모든 Carrier가 묶여 다른 요청까지 지연됩니다. 보상 스레드가 늘어나도 OS 스레드가 급증해 이점이 사라집니다.

Java 21 LTS에서는 **I/O나 장시간 대기가 포함된 `synchronized`를 `ReentrantLock`으로 교체**합니다. AQS와 `LockSupport.park()` 기반이라 락 대기나 내부 I/O 중에도 정상 `unmount`됩니다. 나노초 단위의 단순 메모리 갱신까지 바꿀 필요는 없으며, I/O와 `Object.wait()` 경로에 집중하면 됩니다.

Spring Boot 3.2+에서는 설정 한 줄로 Tomcat과 `@Async`에 Virtual Threads를 켤 수 있습니다.

```yaml
# src/main/resources/application.yml
spring:
  threads:
    virtual:
      enabled: true
```

병렬 외부 호출은 고정 스레드 풀 대신 `Executors.newVirtualThreadPerTaskExecutor()`에 `ReentrantLock`과 `Semaphore`를 조합합니다.

```kotlin
// src/main/kotlin/com/example/demo/VirtualThreadClient.kt
package com.example.demo

import java.net.URI
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.time.Duration
import java.util.concurrent.Executors
import java.util.concurrent.Semaphore
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

class VirtualThreadClient {
    private val httpClient = HttpClient.newBuilder()
        .connectTimeout(Duration.ofSeconds(3))
        .build()

    private val cacheLock = ReentrantLock()
    private val tokenCache = mutableMapOf<String, String>()
    private val concurrencyLimit = Semaphore(50)

    fun fetchAll(urls: List<String>): List<String> {
        Executors.newVirtualThreadPerTaskExecutor().use { executor ->
            val futures = urls.map { url ->
                executor.submit<String> {
                    concurrencyLimit.acquire()
                    try {
                        callExternalApi(url)
                    } finally {
                        concurrencyLimit.release()
                    }
                }
            }
            return futures.map { it.get() }
        }
    }

    private fun callExternalApi(url: String): String {
        val token = cacheLock.withLock {
            // 락 내부 토큰 발급 I/O 중에도 ReentrantLock은 Carrier에서 정상 unmount됨
            tokenCache.getOrPut("api") { fetchAccessToken() }
        }
        val request = HttpRequest.newBuilder()
            .uri(URI.create(url))
            .header("Authorization", token)
            .GET()
            .build()
        return httpClient.send(request, HttpResponse.BodyHandlers.ofString()).body()
    }

    private fun fetchAccessToken(): String {
        val req = HttpRequest.newBuilder()
            .uri(URI.create("https://auth.example.com/oauth/token"))
            .POST(HttpRequest.BodyPublishers.noBody())
            .build()
        return httpClient.send(req, HttpResponse.BodyHandlers.ofString()).body()
    }
}
```

## 5. JDK 24·25 LTS(JEP 491)로 해소된 Pinning과 여전히 남는 제약

Java 21 도입 시 큰 걸림돌이던 구버전 JDBC 드라이버·로깅 어펜더의 `synchronized` 제약은 **JDK 24에 도입되고 JDK 25 LTS에 포함된 JEP 491(Synchronize Virtual Threads without Pinning)**로 JVM 차원에서 해소되었습니다.

JEP 491은 `ObjectMonitor`를 재설계해 모니터 소유권을 Carrier가 아닌 **Virtual Thread가 직접 보유·해제**하도록 바꿨습니다. JDK 24·25 LTS에서는 `synchronized` 진입 경합(`monitorenter`), 블록 내 블로킹 I/O, `Object.wait()` 모두 Carrier에서 정상 `unmount`됩니다. 동시에 JDK 21의 임시 진단 플래그였던 `-Djdk.tracePinnedThreads`는 JDK 24에서 제거되었습니다.

다만 JDK 24·25 LTS에서도 **모든 Pinning이 사라진 것은 아닙니다.** 힙 `StackChunk`로 옮길 수 없는 프레임이 스택에 있으면 여전히 고정됩니다. 첫째, **JNI·FFM 네이티브 프레임**으로 C/C++ 업콜(upcall) 중 블로킹하는 경우입니다. 둘째, **클래스 초기화(`<clinit>`) 중 블로킹**이나 다른 스레드의 초기화 대기 구간입니다.

| 구분 | Java 21 LTS (JEP 444) | JDK 24 / JDK 25 LTS (JEP 491) |
| :--- | :--- | :--- |
| **`synchronized` 내 블로킹 I/O** | **Pinning 발생** (`ReentrantLock` 전환) | **정상 `unmount`** |
| **`synchronized` 경합 · `Object.wait()`** | **Pinning 발생** | **정상 `unmount`** |
| **JNI / FFM 네이티브 프레임** | **Pinning 발생** | **여전히 Pinning 발생** |
| **클래스 초기화(`<clinit>`) 블로킹** | **Pinning 발생** | **여전히 Pinning 발생** |
| **진단 수단** | JFR + `-Djdk.tracePinnedThreads` | JFR `jdk.VirtualThreadPinned` (플래그 제거) |

Java 21 LTS는 사내 코드와 JDBC 드라이버(MySQL Connector/J 9.0+ 등)의 `synchronized` 점검이 필수이고, JDK 25 LTS에서는 네이티브 호출과 `<clinit>` 구간만 JFR로 감시하면 됩니다.

## 6. JFR과 jcmd로 Pinning과 수만 개 스레드 진단하기

Virtual Threads 환경에서는 `jstack`이나 `jcmd <pid> Thread.print`로 스레드 덤프를 떠도 **Virtual Thread가 출력되지 않습니다.** 수십만 개 스레드로 인한 출력 폭주와 STW 지연을 막기 위해 의도적으로 Platform Thread만 보여 주기 때문입니다.

Pinning 진단의 표준은 JDK 21·24·25 LTS 공통으로 동작하는 **JFR `jdk.VirtualThreadPinned` 이벤트**입니다. 기본 설정에서 20ms 이상 고정된 이벤트를 낮은 오버헤드로 기록합니다. Java 21의 `-Djdk.tracePinnedThreads=full`은 고동시성 데드락 위험이 있고 JDK 24에서 삭제되었으므로 JFR을 기본으로 씁니다.

```bash
# 1. 실행 중인 JVM에서 60초간 JFR 녹화
jcmd <pid> JFR.start name=vt-audit settings=profile duration=60s filename=/tmp/vt-audit.jfr

# 2. Pinning 이벤트만 필터링해 스택 트레이스 확인
jfr print --events jdk.VirtualThreadPinned /tmp/vt-audit.jfr

# 3. 수만 개 Virtual Thread를 Executor 계층별 JSON으로 덤프
jcmd <pid> Thread.dump_to_file -format=json /tmp/vt-threads.json
```

`jfr print`를 실행하면 피닝 지속 시간과 Carrier를 붙잡은 정확한 메서드 스택이 출력됩니다.

```text
jdk.VirtualThreadPinned {
  startTime = 14:22:10.412
  duration = 184 ms
  eventThread = "virtual-4821" (javaThreadId = 5104, virtual)
  stackTrace = [
    java.base/java.lang.VirtualThread.parkOnCarrierThread(boolean, long)
    java.base/java.lang.VirtualThread.park()
    ...
    com.example.legacy.LegacyPaymentClient.charge(LegacyPaymentClient.java:64)
  ]
}
```

스레드 덤프는 반드시 `jcmd <pid> Thread.dump_to_file`을 사용합니다. `-format=json`으로 저장하면 `ExecutorService`와 `StructuredTaskScope` 계층별로 그룹화되어 `jq`로 스레드 누수나 대기열 지점을 빠르게 찾을 수 있습니다.

## 7. ThreadLocal 폭발, 커넥션 풀 병목과 프로덕션 적용 체크리스트

> 주의: `spring.threads.virtual.enabled=true`만 켜고 기존 스레드 풀·`ThreadLocal` 캐싱·커넥션 풀 설정을 그대로 두면 힙 OOM이나 DB 장애로 이어집니다.
{: .prompt-warning }

Pinning 외에 프로덕션에서 자주 겪는 함정은 세 가지입니다.

첫째, **Virtual Thread는 풀링하지 않습니다.** 생성 비용이 마이크로초와 수 KB 수준이므로 작업당 새로 만들고 버립니다. 기존 고정 스레드 풀이 다운스트림 API 동시성 제한 역할을 겸했다면 **`Semaphore`**나 Resilience4j `Bulkhead`로 분리해야 합니다.

둘째, **`ThreadLocal` 객체 캐싱은 힙 폭발(OOM)의 원인**입니다. 64KB 버퍼를 캐싱하면 Platform Thread 200개에서는 12.8MB지만 Virtual Thread 50,000개에서는 3.2GB로 불어납니다. 무거운 캐시는 제거하고 불변 컨텍스트 전파는 **JDK 25 LTS(JEP 506)**에서 정식 확정된 `ScopedValue`로 전환합니다. 스코프 종료 시 자동 해제되어 누수 위험이 없습니다.

```java
// JDK 25 LTS (JEP 506 정식 API) 기준 ScopedValue 불변 컨텍스트 전파
private static final ScopedValue<String> REQUEST_ID = ScopedValue.newInstance();

void handleRequest(String reqId) {
    ScopedValue.where(REQUEST_ID, reqId).run(() -> {
        log.info("processing request={}", REQUEST_ID.get());
        processOrder();
    }); // 스코프 종료 시 자동 해제
}
```

셋째, **DB 커넥션 풀(HikariCP) 병목은 Virtual Threads로 해결되지 않습니다.** Virtual Thread 5,000개가 `maximumPoolSize=10` 풀에 몰리면 4,990개가 대기열에서 `connectionTimeout`을 냅니다. 외부 API 호출은 트랜잭션 밖으로 분리하고, DB 진입 앞단에 `Semaphore`나 Rate Limiter로 배압을 두어야 합니다.

프로덕션 활성화 전 아래 다섯 가지를 점검합니다.

- [ ] 스테이징 부하 테스트에서 JFR(`jdk.VirtualThreadPinned`)을 녹화해 핫 패스와 JDBC 드라이버의 장시간 Pinning이 없는지 확인합니다.
- [ ] Java 21 LTS는 I/O 구간의 `synchronized`를 `ReentrantLock`으로 교체하고, JDK 25 LTS는 JNI/FFM·`<clinit>` Pinning을 점검합니다.
- [ ] `ThreadLocal`의 버퍼·파서 캐싱을 제거하고 불변 요청 컨텍스트는 `ScopedValue`(JDK 25+) 전환을 검토합니다.
- [ ] 스레드 풀 기반 동시성 제한을 `Semaphore`로 분리하고, HikariCP 풀 크기와 트랜잭션 범위를 점검합니다.
- [ ] 장애 대응 스크립트의 스레드 덤프 명령을 `jstack`에서 `jcmd <pid> Thread.dump_to_file -format=json`으로 교체합니다.

### 참고 자료

{% linkpreview "https://openjdk.org/jeps/444" %}

{% linkpreview "https://openjdk.org/jeps/491" %}

{% linkpreview "https://openjdk.org/jeps/506" %}

{% linkpreview "https://docs.spring.io/spring-boot/reference/features/spring-application.html" %}
