---
title: "JSR-166 java.util.concurrent 내부 구조와 Flow API 백프레셔"
description: "JSR-166의 CAS와 AQS, ConcurrentHashMap 락 구조, ThreadPoolExecutor 분기, ForkJoinPool과 Virtual Threads 연결, CompletableFuture, Flow API 백프레셔를 정리합니다."
date: 2026-11-10 09:00:00 +0900
tags: [java, jsr, concurrency, async, reactive]
alt_url: /en/posts/jsr-166-java-util-concurrent-and-flow/
mermaid: true
---

> Java 동시성 코드는 `Thread`를 직접 다루는 대신 `java.util.concurrent`의 락, 컬렉션, 실행기, 비동기 파이프라인 위에 올라갑니다. 이 글은 JSR-166의 핵심 내부 구조인 CAS·AQS·`ConcurrentHashMap`·`ThreadPoolExecutor`·`ForkJoinPool`부터 `CompletableFuture`와 JEP 266 `Flow` API 백프레셔까지 실무 판단 기준으로 정리합니다.

> 본문의 API 동작과 예제는 **Java 21 LTS** 기준으로 설명하며, 각 기능이 처음 도입된 Java 버전과 JSR·JEP 번호를 함께 표기합니다.
{: .prompt-info }

---

## 1. JSR-166의 설계 철학과 Java 5부터 Java 21까지의 진화

Java 5 이전의 동시성 프로그래밍은 `Thread` 인스턴스를 직접 생성하고, 공유 상태를 `synchronized` 모니터 락과 `Object.wait()`·`notifyAll()`로 조율하는 저수준 모델에 묶여 있었습니다. 이 방식은 두 가지 구조적 한계를 안고 있었습니다. 첫째, 작업의 내용과 실행 전략이 강하게 결합되어 요청마다 스레드를 새로 만들거나 직접 스레드 풀을 구현해야 했습니다. 둘째, `synchronized`는 락 획득 대기 중 인터럽트나 타임아웃을 걸 수 없고, 공정성(Fairness)이나 읽기·쓰기 분리를 제어할 수 없어 경합이 심한 서버 환경에서 처리량이 급격히 떨어졌습니다.

[JSR-133(Java Memory Model)](/posts/jsr-133-java-memory-model-happens-before/)이 멀티스레드 환경의 가시성과 `happens-before` 실행 순서를 정의한 저수준 규칙이라면, Doug Lea가 주도한 **JSR-166(`java.util.concurrent`)**은 그 메모리 모델 위에서 안전하고 확장 가능한 동시성 컴포넌트를 제공하는 표준 라이브러리입니다. JSR-166이 세운 핵심 설계 원칙은 세 가지입니다. 작업의 정의(`Runnable`, `Callable`)와 실행(`Executor`, `ExecutorService`)을 분리하고, OS 뮤텍스 진입을 최소화하는 비차단(Lock-Free) CAS 연산과 세분화된 락을 활용하며, 스레드 간 협업 패턴을 검증된 빌딩 블록으로 캡슐화하는 것입니다.

Java 5에서 처음 도입된 JSR-166은 한 번에 끝나지 않았습니다. Java 7의 JSR-166y, Java 8의 JSR-166e, Java 9의 JEP 266을 거쳐 Java 21의 Virtual Threads(JEP 444)에 이르기까지, 기존 추상화 계약을 깨뜨리지 않으면서 동시성 모델을 단계적으로 확장해 왔습니다.

```mermaid
flowchart TD
    J5["Java 5 (JSR-166)<br/>ExecutorService, AQS, CHM"] --> J7["Java 7 (JSR-166y)<br/>ForkJoinPool Work-Stealing"]
    J7 --> J8["Java 8 (JSR-166e)<br/>CompletableFuture, StampedLock"]
    J8 --> J9["Java 9 (JEP 266)<br/>Flow API (Reactive Streams)"]
    J9 --> J21["Java 21 (JEP 444)<br/>Virtual Threads Executor"]
```

각 세대가 해결하려던 실무 병목과 대표 API는 아래 표로 정리할 수 있습니다.

| 버전 | 스펙 / JEP | 핵심 API | 해결한 실무 문제 |
| :--- | :--- | :--- | :--- |
| **Java 5** | JSR-166 | `ExecutorService`, `ReentrantLock`, `ConcurrentHashMap`, `Atomic*` | 스레드 생성 비용 통제, Lock-Free 원자 연산, 세분화된 락 기반 동시성 자료구조 |
| **Java 7** | JSR-166y | `ForkJoinPool`, `RecursiveTask`, `Phaser` | CPU 집약적 분할 정복 작업의 부하 불균형을 Work-Stealing으로 완화 |
| **Java 8** | JSR-166e | `CompletableFuture`, `StampedLock`, `LongAdder` | 블로킹 `Future.get()` 한계 해소, 낙관적 읽기 락, 고경합 카운터 분산 |
| **Java 9** | JEP 266 | `java.util.concurrent.Flow`, `SubmissionPublisher` | 비동기 스트림의 생산자·소비자 속도 차이를 표준 배압 프로토콜로 제어 |
| **Java 21** | JEP 444 | `Executors.newVirtualThreadPerTaskExecutor()` | 기존 `ExecutorService` 인터페이스를 유지한 채 I/O 대기 동시성을 대폭 확장 |

Java 21의 Virtual Threads가 기존 스프링과 JDBC 생태계에 큰 API 변경 없이 안착할 수 있었던 배경도 결국 Java 5의 `ExecutorService` 추상화에 있습니다. 호출자는 작업을 제출할 뿐, 그 작업이 고정 크기 OS 플랫폼 스레드에서 실행될지 경량 가상 스레드에서 실행될지는 실행기 구현에 위임되기 때문입니다. 다만 추상화가 같다고 해서 내부 비용과 실패 양상까지 같아지지는 않습니다. 아래 절부터 각 계층의 내부 메커니즘과 실무에서 부딪히는 함정을 하나씩 살펴봅니다.

---

## 2. CAS와 AQS(AbstractQueuedSynchronizer)의 CLH 대기 큐 구조

`java.util.concurrent`의 성능 기반은 **CAS(Compare-And-Swap)** 연산입니다. `AtomicInteger`나 `AtomicReference`는 락을 걸지 않고 현재 메모리 값이 기대값(expected)과 일치할 때만 새 값(update)으로 원자적 교체를 시도합니다. JVM은 Java 9 이후 `VarHandle`(이전에는 `sun.misc.Unsafe`)을 통해 이 호출을 CPU의 단일 원자 명령(x86의 `LOCK CMPXCHG`, ARM의 `LDXR`/`STXR` 또는 LSE `CASAL`)으로 컴파일합니다. 커널 모드로 전환해 스레드를 재우고 깨우는 컨텍스트 스위칭 비용 없이 경합이 낮은 구간을 통과할 수 있는 이유입니다.

CAS에는 두 가지 알려진 제약이 있습니다. 첫째, 값이 `A → B → A`로 바뀐 뒤에도 기대값 `A`와 일치해 변경을 감지하지 못하는 **ABA 문제**가 생길 수 있으며, 버전 번호를 함께 비교하는 `AtomicStampedReference`로 이를 방어합니다. 둘째, 스레드 수십 개가 하나의 `AtomicLong`을 동시에 갱신하면 CAS 실패와 재시도 루프(Spin)가 폭증해 CPU 캐시 일관성 트래픽이 급격히 늘어납니다. Java 8에서 추가된 `LongAdder`는 내부에 `base`와 스레드별 해시로 분산되는 `Cell[]` 배열을 두어 갱신 경합을 분산하고, `sum()` 호출 시점에 합산하는 방식으로 이 병목을 해결합니다.

CAS만으로 해결하기 어려운 배타적 락이나 대기 조건은 **`AbstractQueuedSynchronizer`(이하 AQS)**가 맡습니다. `ReentrantLock`, `Semaphore`, `CountDownLatch`, `ReentrantReadWriteLock`은 모두 내부에 AQS를 상속한 `Sync` 정적 클래스를 두고, 동기화 상태 표현만 각자의 의미로 정의합니다.

- `ReentrantLock`: `state == 0`이면 미잠금, `1` 이상이면 재진입 횟수
- `Semaphore`: `state`가 현재 남아 있는 허가(Permit) 수
- `CountDownLatch`: `state`가 `0`에 도달할 때까지 대기 스레드를 차단
- `ReentrantReadWriteLock`: 32비트 `state`를 상위 16비트(공유 읽기 락 수)와 하위 16비트(배타적 쓰기 락 재진입 수)로 분할

AQS의 핵심은 `volatile int state` 필드와 **CLH(Craig, Landin, and Hagersten) 락을 변형한 양방향 FIFO 대기 큐**입니다. 스레드가 `acquire()`를 호출해 `tryAcquire()`(내부적으로 CAS 시도)에 실패하면, AQS는 해당 스레드를 감싼 `Node`를 생성해 CAS로 대기 큐의 꼬리(`tail`)에 연결합니다. 큐에 들어간 스레드는 무작정 CPU를 태우며 스핀하지 않고 `LockSupport.park()`를 호출해 대기 상태(`WAITING`)로 들어갑니다. 앞선 스레드가 `release()`를 호출해 `state`를 해제하면, 대기 큐의 다음 유효 노드를 찾아 `LockSupport.unpark()`로 깨웁니다.

```java
// src/main/java/com/example/concurrency/AqsFairnessDemo.java
package com.example.concurrency;

import java.util.concurrent.TimeUnit;
import java.util.concurrent.locks.ReentrantLock;

public class AqsFairnessDemo {

    // 기본값(false)은 비공정(Nonfair) 모드: 새 스레드가 대기 큐 앞을 가로챌(Barging) 수 있어 처리량이 높습니다.
    // true는 공정(Fair) 모드: hasQueuedPredecessors()로 앞선 대기자가 있으면 큐 뒤에 줄을 섭니다.
    private final ReentrantLock lock = new ReentrantLock(false);

    public boolean tryUpdateWithTimeout(Runnable criticalSection, long timeoutMs)
            throws InterruptedException {
        // synchronized와 달리 대기 중 인터럽트와 타임아웃을 명시적으로 제어할 수 있습니다.
        if (!lock.tryLock(timeoutMs, TimeUnit.MILLISECONDS)) {
            return false;
        }
        try {
            criticalSection.run();
            return true;
        } finally {
            // 예외 발생 여부와 무관하게 반드시 finally 블록에서 해제해야 합니다.
            lock.unlock();
        }
    }
}
```

실무에서 `ReentrantLock`의 기본값이 **비공정(Nonfair) 모드**인 이유는 처리량 때문입니다. 공정 모드에서는 락이 풀릴 때 대기 큐의 선두 스레드가 `unpark()`로 깨어나 CPU 스케줄링을 받을 때까지 락이 비어 있는 공백이 생깁니다. 반면 비공정 모드에서는 마침 실행 중인 스레드가 즉시 CAS로 락을 획득(Barging)해 임계 구역을 처리하고 빠져나갈 수 있어 전체 처리량이 높습니다. 대기 지연 편차(Tail Latency)를 엄격히 통제해야 하거나 스레드 기아(Starvation)가 실제로 관측되는 특수한 구간이 아니라면 비공정 모드를 유지하는 편이 유리합니다.

---

## 3. ConcurrentHashMap의 Node, CAS, Bin Lock 내부 동작

초기 `Hashtable`이나 `Collections.synchronizedMap()`은 모든 읽기·쓰기 메서드에 맵 전체를 잠그는 단일 모니터 락을 걸어 멀티코어 환경에서 심각한 병목을 만들었습니다. Java 5의 `ConcurrentHashMap`은 내부 테이블을 기본 16개의 `Segment`(`ReentrantLock` 상속)로 나누어 동시 쓰기 경합을 줄였지만, 세그먼트 수 이상의 쓰기 병렬성을 확보하기 어렵고 메모리 오버헤드가 컸습니다.

**Java 8부터 `ConcurrentHashMap`은 `Segment` 구조를 완전히 폐기하고 `Node<K, V>[] table` 배열 기반의 CAS + 버킷 단위 락(Bin Lock) 구조로 재설계**되었습니다. 핵심 동작은 세 가지 경로로 나뉩니다.

1. **읽기(`get`)는 락을 잡지 않습니다.** `Node`의 `val`과 `next` 필드가 `volatile`로 선언되어 있어 JMM의 가시성 보장을 받으며, 해시 버킷을 순회하는 동안 락을 획득하지 않습니다.
2. **비어 있는 버킷에 첫 노드를 삽입할 때는 락 없이 CAS(`compareAndSet`)만 사용합니다.** `tabAt(tab, i) == null`이면 `casTabAt`으로 새 `Node`를 원자적으로 배치하고 끝냅니다.
3. **이미 노드가 존재하는 버킷에서 해시 충돌이 발생하면 해당 버킷의 첫 번째 노드(`f`)만 `synchronized (f)`로 잠급니다.** 전체 맵이나 세그먼트가 아니라 충돌이 일어난 단일 버킷만 잠그므로, 테이블 크기가 커질수록 동시 쓰기 병렬성이 자연스럽게 늘어납니다.

해시 충돌이 한 버킷에 집중될 때도 방어 장치가 동작합니다. 버킷의 연결 리스트 길이가 `TREEIFY_THRESHOLD`(기본값 `8`) 이상에 도달하고, 전체 테이블 용량이 `MIN_TREEIFY_CAPACITY`(`64`) 이상이면 해당 버킷을 `TreeBin`(레드-블랙 트리)으로 변환해 최악의 조회 시간 복잡도를 $O(n)$에서 $O(\log n)$으로 낮춥니다(테이블이 64 미만이면 트리화 대신 리사이징을 먼저 수행합니다).

테이블 확장(Resizing) 과정도 단일 스레드가 독점하지 않습니다. 리사이징이 시작되면 이미 새 테이블로 이동이 끝난 버킷 자리에 특수 마커인 `ForwardingNode`를 배치합니다. 다른 스레드가 쓰기 작업 도중 `ForwardingNode`를 만나면 기다리지 않고 `helpTransfer()`를 호출해 남은 버킷의 이전을 함께 분담합니다. 또한 전체 요소 개수를 관리하는 `size()`/`mappingCount()`는 단일 카운터 대신 `baseCount`와 `CounterCell[]` 배열에 분산 기록하므로, `size()` 반환값은 스냅샷 시점의 근사치이며 엄격한 글로벌 잠금 없이 빠르게 계산됩니다.

실무에서 가장 흔한 버그는 `ConcurrentHashMap`이 **단일 메서드 호출의 스레드 안전성만 보장한다**는 사실을 놓치는 데서 나옵니다. `containsKey()` 후 `put()`, 또는 `get()` 후 값을 더해 `put()`하는 복합 연산은 중간에 다른 스레드가 끼어들 수 있으므로 반드시 `compute()`, `computeIfAbsent()`, `merge()` 같은 원자적 메서드를 사용해야 합니다.

```java
// src/main/java/com/example/concurrency/ConcurrentMapPatterns.java
package com.example.concurrency;

import java.util.concurrent.ConcurrentHashMap;

public class ConcurrentMapPatterns {

    private final ConcurrentHashMap<String, Long> hitCounts = new ConcurrentHashMap<>();

    // 잘못된 패턴: get()과 put() 사이에 경쟁 조건(Race Condition)이 발생해 카운트가 유실됩니다.
    public void incrementUnsafe(String key) {
        Long current = hitCounts.get(key);
        hitCounts.put(key, current == null ? 1L : current + 1L);
    }

    // 올바른 패턴: merge()는 버킷 락 내부에서 조회와 갱신을 원자적으로 수행합니다.
    public void incrementSafe(String key) {
        hitCounts.merge(key, 1L, Long::sum);
    }
}
```

> **주의**: `computeIfAbsent()`나 `compute()`의 람다 내부에서 **외부 HTTP 호출이나 DB 조회 같은 긴 블로킹 I/O를 수행하거나, 같은 `ConcurrentHashMap`의 다른 키를 재귀적으로 갱신**하면 안 됩니다. 해당 버킷의 `synchronized (f)` 락을 잡은 채 스레드가 멈추어 같은 버킷에 해시된 무관한 키들의 쓰기까지 모두 차단되며, 재귀 갱신 시에는 `IllegalStateException: Recursive update` 또는 서로 다른 버킷 락 간 데드락이 발생할 수 있습니다.
{: .prompt-warning }

---

## 4. ThreadPoolExecutor의 코어·큐·최대 스레드 분기와 실무 함정

`ThreadPoolExecutor`를 처음 설정할 때 많은 개발자가 `corePoolSize`만큼 스레드가 차면 바로 `maximumPoolSize`까지 스레드를 늘리고, 그다음에 대기 큐(`workQueue`)에 작업을 쌓을 것이라고 오해합니다. 실제 `ThreadPoolExecutor.execute()`의 분기 순서는 정반대입니다. **코어 스레드가 모두 바쁘면 먼저 큐에 작업을 넣고, 큐가 가득 찼을 때만 최대 스레드까지 새 워커를 생성합니다.**

```mermaid
flowchart TD
    S["execute(task) 호출"] --> C1{"workerCount < corePoolSize?"}
    C1 -->|"Yes"| W1["코어 스레드 생성 및 실행"]
    C1 -->|"No"| C2{"workQueue.offer(task) 성공?"}
    C2 -->|"Yes"| Q1["큐 대기 후 유휴 스레드가 처리"]
    C2 -->|"No (큐 포화)"| C3{"workerCount < maximumPoolSize?"}
    C3 -->|"Yes"| W2["비코어 스레드 생성 및 실행"]
    C3 -->|"No"| R1["RejectedExecutionHandler 실행"]
```

이 분기 구조를 이해하면 `Executors` 팩토리 메서드가 프로덕션에서 왜 위험한지 바로 드러납니다.

- **`Executors.newFixedThreadPool(n)`**: 내부 큐로 용량이 `Integer.MAX_VALUE`인 무제한 `LinkedBlockingQueue`를 사용합니다. `offer()`가 사실상 절대 실패하지 않으므로 `maximumPoolSize`는 의미가 없으며, 다운스트림이 느려져 작업이 쌓이면 힙 메모리가 고갈되어 `OutOfMemoryError`로 이어집니다.
- **`Executors.newCachedThreadPool()`**: 용량이 0인 `SynchronousQueue`와 `maximumPoolSize = Integer.MAX_VALUE`를 조합합니다. 요청이 몰리면 대기 없이 OS 스레드를 무제한 생성해 스레드 스택 메모리와 컨텍스트 스위칭 폭증으로 서버 전체가 마비됩니다.

실무에서 플랫폼 스레드 풀을 직접 구성할 때는 `ThreadPoolExecutor` 생성자를 명시적으로 호출해 **유계 큐(`ArrayBlockingQueue` 또는 용량을 지정한 `LinkedBlockingQueue`)**, **식별 가능한 스레드 이름(`ThreadFactory`)**, 그리고 **부하 특성에 맞는 거부 정책(`RejectedExecutionHandler`)**을 함께 결정해야 합니다.

| 거부 정책 | 동작 방식 | 적합한 상황 | 주의할 점 |
| :--- | :--- | :--- | :--- |
| `AbortPolicy` (기본값) | `RejectedExecutionException` 즉시 발생 | 빠른 실패(Fail-Fast)와 호출 측 429/503 응답이 필요한 API | 예외를 처리하지 않으면 요청 스레드에서 미처리 오류로 전파 |
| `CallerRunsPolicy` | 작업을 제출한 호출자 스레드가 직접 실행 | 배치·내부 비동기 파이프라인에서 자연스러운 배압 형성 | 톰캣 요청 스레드가 무거운 작업을 직접 실행하면 전체 응답 지연 전파 |
| `DiscardPolicy` | 예외 없이 신규 작업을 조용히 폐기 | 최신 상태만 중요하고 일부 유실이 허용되는 메트릭·로그 수집 | 작업 유실이 로그에 남지 않아 원인 추적이 어려움 |
| `DiscardOldestPolicy` | 큐의 가장 오래된 작업을 버리고 신규 작업 재시도 | 실시간 시세·센서 데이터처럼 최신 이벤트가 우선인 경우 | `PriorityBlockingQueue`와 함께 쓰면 최고 우선순위 작업이 버려질 수 있음 |

아래는 유계 큐, 커스텀 스레드 이름, `AbortPolicy`를 조합해 모니터링 가능한 스레드 풀을 구성하는 최소 예제입니다.

```java
// src/main/java/com/example/concurrency/BoundedExecutorFactory.java
package com.example.concurrency;

import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.ThreadFactory;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

public final class BoundedExecutorFactory {

    private BoundedExecutorFactory() {}

    public static ThreadPoolExecutor createIoPool(int core, int max, int queueCapacity) {
        AtomicInteger seq = new AtomicInteger(1);
        ThreadFactory namedFactory = r -> {
            Thread t = new Thread(r, "order-io-" + seq.getAndIncrement());
            t.setDaemon(false);
            return t;
        };

        ThreadPoolExecutor executor = new ThreadPoolExecutor(
                core,
                max,
                60L,
                TimeUnit.SECONDS,
                new ArrayBlockingQueue<>(queueCapacity),
                namedFactory,
                new ThreadPoolExecutor.AbortPolicy()
        );
        // 유휴 시간 경과 시 코어 스레드도 회수해야 한다면 아래 옵션을 켭니다.
        executor.allowCoreThreadTimeOut(false);
        return executor;
    }
}
```

스레드 풀에 이름을 붙여 두는 습관은 장애 대응에서 결정적입니다. `jstack`이나 `jcmd <pid> Thread.print`로 스레드 덤프를 떴을 때 `pool-3-thread-17` 대신 `order-io-17`로 보이면 어느 도메인 풀이 포화되었는지 몇 초 안에 식별할 수 있습니다. 또한 스레드 풀을 종료할 때는 `shutdown()`으로 신규 제출을 막고 `awaitTermination()`으로 진행 중인 작업을 기다린 뒤, 제한 시간을 넘기면 `shutdownNow()`로 인터럽트를 보내는 2단계 종료를 적용해야 작업 유실을 줄일 수 있습니다.

---

## 5. ForkJoinPool의 Work-Stealing과 Virtual Threads 캐리어 연결

`ThreadPoolExecutor`는 모든 워커 스레드가 하나의 공유 `BlockingQueue`를 두고 경합합니다. 작업 크기가 작고 수만 개로 쪼개지는 병렬 계산에서는 이 단일 큐의 락 경합 자체가 병목이 됩니다. Java 7(JSR-166y)에서 도입된 **`ForkJoinPool`**은 모든 워커 스레드에게 각자의 양방향 큐(`WorkQueue`, Deque)를 할당하는 **Work-Stealing(작업 훔치기)** 알고리즘으로 이 문제를 해결합니다.

워커 스레드가 큰 작업을 분할(`fork()`)하면 자기 자신의 Deque **머리(Top) 쪽에 LIFO(후입선출)**로 push하고, 실행할 때도 자신의 머리에서 LIFO로 pop합니다. 가장 최근에 쪼갠 작은 하위 작업을 바로 처리하므로 CPU L1/L2 캐시 지역성(Locality)이 높아집니다. 반대로 자기 Deque가 비어 유휴 상태가 된 다른 워커 스레드는 바쁜 워커의 Deque **꼬리(Base) 쪽에서 FIFO(선입선출)**로 작업을 훔쳐 옵니다. 양쪽 끝을 분리해 접근하므로 소유자 스레드와 훔치는 스레드 사이의 경합이 최소화되고, 꼬리 쪽에는 아직 쪼개지지 않은 큰 작업이 남아 있어 한 번 훔쳐 오면 여러 하위 작업을 연쇄적으로 처리할 수 있습니다.

`ForkJoinPool.commonPool()`은 JVM 전역에 하나 존재하는 공용 풀로, 병렬 스트림(`parallelStream()`)과 Executor를 생략한 `CompletableFuture` 비동기 메서드의 기본 실행기입니다. 기본 병렬도(`parallelism`)는 `Runtime.getRuntime().availableProcessors() - 1`(최소 1)로 설정됩니다. `commonPool()`은 CPU 바운드 작업을 전제로 설계되었기 때문에, 여기에 블로킹 I/O가 들어오면 워커 스레드가 묶이면서 JVM 전체의 병렬 스트림과 비동기 작업이 함께 멈추는 기아 현상이 발생합니다. 부득이하게 `ForkJoinPool` 내부에서 블로킹 대기를 해야 한다면 `ForkJoinPool.ManagedBlocker`를 구현해 풀이 보상 스레드(Compensation Thread)를 임시 생성할 수 있도록 알려야 합니다.

이 `ForkJoinPool` 구조는 **Java 21의 Virtual Threads(JEP 444)**에서 예상치 못한 방식으로 다시 핵심 엔진이 되었습니다. Virtual Thread는 OS 스레드와 1:1로 매핑되지 않고, JVM 내부의 **전용 FIFO 모드 `ForkJoinPool`**(공용 `commonPool()`과는 완전히 별도 인스턴스)에 속한 플랫폼 스레드인 **캐리어 스레드(Carrier Thread)** 위에서 마운트되어 실행됩니다. 캐리어 풀의 기본 병렬도는 `Runtime.getRuntime().availableProcessors()`이며, 시스템 프로퍼티 `jdk.virtualThreadScheduler.parallelism`으로 조정할 수 있습니다.

Virtual Thread가 네트워크 소켓 읽기나 `LockSupport.park()` 같은 블로킹 지점을 만나면, JVM은 해당 가상 스레드의 스택 프레임을 힙 메모리에 저장하고 캐리어 스레드에서 **언마운트(Unmount)**합니다. 캐리어 스레드는 즉시 `ForkJoinPool`의 큐에서 다른 실행 가능한 가상 스레드를 꺼내 마운트하므로, 적은 수의 OS 스레드로 수만 개의 동시 I/O 대기를 처리할 수 있습니다. 다만 Java 21 기준으로 `synchronized` 블록이나 JNI 네이티브 메서드 안에서 블로킹 I/O가 발생하면 가상 스레드가 캐리어 스레드에서 언마운트되지 못하고 고정되는 **캐리어 피닝(Carrier Pinning)**이 발생합니다(이 제약은 Java 24의 JEP 491에서 객체 모니터 언마운트가 지원되면서 해소되었습니다). 따라서 Java 21 환경에서 I/O 구간을 감싸는 락은 `synchronized` 대신 `ReentrantLock`을 사용하는 것이 안전하며, 피닝 진단과 대응은 [Java 21 Virtual Threads와 Carrier Pinning 가이드](/posts/java-21-virtual-threads-carrier-pinning-guide/)에서 자세히 확인할 수 있습니다.

---

## 6. CompletableFuture 비동기 파이프라인과 스레드 풀 지정 주의점

Java 5의 `Future`는 결과를 꺼내려면 `get()`으로 호출 스레드를 블로킹해야 했고, 여러 비동기 결과의 조합이나 예외 폴백을 선언적으로 표현할 방법이 없었습니다. Java 8(JSR-166e)의 **`CompletableFuture`**는 `Future`와 `CompletionStage`를 함께 구현해, 내부적으로 완료 시점에 후속 작업(Completion Stack)을 연쇄 트리거하는 논블로킹 파이프라인을 제공합니다.

실무에서 `CompletableFuture`를 쓸 때 가장 자주 헷갈리는 부분은 세 가지 조합 메서드의 차이와 **실행 스레드 결정 규칙**입니다.

- `thenApply(fn)`: 이전 단계의 결과 `T`를 받아 동기 변환 함수로 `U`를 반환합니다(`map`과 유사).
- `thenCompose(fn)`: 이전 결과 `T`를 받아 **새로운 `CompletableFuture<U>`를 반환**하는 비동기 호출을 평탄화(`flatMap`)합니다. `thenApply`에 비동기 호출을 넣으면 `CompletableFuture<CompletableFuture<U>>`로 중첩됩니다.
- `thenCombine(other, fn)`: 서로 독립적인 두 `CompletableFuture`가 모두 완료되었을 때 두 결과를 합쳐 새 값을 만듭니다.

스레드 지정 규칙은 특히 주의해야 합니다. `thenApply()`처럼 `Async` 접미사가 없는 메서드는 **이전 단계가 아직 진행 중이면 그 단계를 완료한 스레드에서 이어서 실행**되고, **이미 완료된 상태라면 호출자 스레드에서 즉시 실행**됩니다. 반면 `thenApplyAsync(fn)`처럼 `Async` 접미사가 붙고 `Executor`를 생략하면 `ForkJoinPool.commonPool()`에서 실행됩니다. 따라서 블로킹 I/O가 포함된 비동기 작업이라면 시작점(`supplyAsync`)뿐 아니라 I/O를 수행하는 후속 `*Async` 단계에도 **명시적인 전용 `Executor`**를 넘겨 `commonPool()` 오염을 막아야 합니다.

아래 예제는 주문 상세 화면을 구성할 때 상품 정보, 재고, 회원 등급을 병렬로 조회하고, 타임아웃과 부분 폴백을 조합하는 Java 21 코드입니다.

```java
// src/main/java/com/example/order/OrderAggregationService.java
package com.example.order;

import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;

public class OrderAggregationService implements AutoCloseable {

    // 블로킹 I/O는 ForkJoinPool.commonPool() 대신 전용 Executor로 격리합니다.
    // Java 21+ 환경에서는 Virtual Thread Executor로 I/O 대기를 경량화할 수 있습니다.
    private final ExecutorService ioExecutor = Executors.newVirtualThreadPerTaskExecutor();

    public OrderSummary loadOrderSummary(String userId, String productId) {
        CompletableFuture<ProductInfo> productFuture = CompletableFuture
                .supplyAsync(() -> fetchProduct(productId), ioExecutor)
                .orTimeout(2, TimeUnit.SECONDS);

        CompletableFuture<Integer> stockFuture = CompletableFuture
                .supplyAsync(() -> fetchStock(productId), ioExecutor)
                .orTimeout(2, TimeUnit.SECONDS)
                .exceptionally(ex -> 0); // 재고 조회 실패 시 정책상 기본값 폴백

        CompletableFuture<String> gradeFuture = CompletableFuture
                .supplyAsync(() -> fetchMemberGrade(userId), ioExecutor)
                .completeOnTimeout("STANDARD", 2, TimeUnit.SECONDS)
                .exceptionally(ex -> "STANDARD");

        return productFuture
                .thenCombine(stockFuture, PartialOrder::new)
                .thenCombine(gradeFuture, (partial, grade) ->
                        new OrderSummary(partial.product().name(), partial.stock(), grade))
                .join();
    }

    private ProductInfo fetchProduct(String productId) {
        return new ProductInfo(productId, "Mechanical Keyboard");
    }

    private int fetchStock(String productId) {
        return 42;
    }

    private String fetchMemberGrade(String userId) {
        return "VIP";
    }

    @Override
    public void close() {
        ioExecutor.close();
    }

    public record ProductInfo(String id, String name) {}
    private record PartialOrder(ProductInfo product, int stock) {}
    public record OrderSummary(String productName, int availableStock, String memberGrade) {}
}
```

> **운영 함정**: Java 9에서 추가된 `orTimeout()`과 `completeOnTimeout()`은 `CompletableFuture`의 상태만 `TimeoutException`이나 기본값으로 완료시킬 뿐, **내부에서 실행 중인 HTTP 클라이언트나 JDBC 쿼리 스레드를 자동으로 취소(`interrupt`)하지 않습니다.** 하부 HTTP/DB 클라이언트의 소켓 타임아웃(Read Timeout)을 함께 설정하지 않으면, 호출자는 타임아웃 응답을 받았더라도 백그라운드 스레드와 커넥션은 계속 점유된 채 누수될 수 있습니다. 또한 `exceptionally()`는 실패 시에만 실행되지만 `handle((result, ex) -> ...)`은 성공·실패 모두에서 호출되므로, 재고 `0`이 실제 품절인지 타임아웃 폴백인지 도메인상 구분해야 한다면 별도 상태 타입으로 전달하는 편이 안전합니다.
{: .prompt-warning }

---

## 7. JEP 266 Flow API 백프레셔와 동시성 모델 선택 기준

`CompletableFuture`는 **단일 결과**의 비동기 조합에 최적화되어 있습니다. 반면 로그 스트림, 실시간 이벤트, 대용량 HTTP 응답 본문처럼 데이터가 연속적으로 흘러오는 상황에서는 생산자(Publisher)가 소비자(Subscriber)의 처리 속도보다 빠르게 항목을 밀어 넣을 때 버퍼가 무한정 커지다 OOM으로 이어질 수 있습니다. 이 문제를 해결하기 위해 제정된 **Reactive Streams** 명세가 Java 9(JEP 266)에서 `java.util.concurrent.Flow` 클래스 내부의 4가지 표준 인터페이스로 JDK에 편입되었습니다.

- `Flow.Publisher<T>`: 데이터를 발행하는 생산자 (`subscribe(Subscriber)`)
- `Flow.Subscriber<T>`: 데이터를 수신하는 소비자 (`onSubscribe`, `onNext`, `onError`, `onComplete`)
- `Flow.Subscription`: 생산자와 소비자 사이의 연결이자 **소비자가 처리 가능한 개수(`request(n)`)를 알리고 구독을 해지(`cancel()`)하는 백프레셔 제어 채널**
- `Flow.Processor<T, R>`: `Subscriber`와 `Publisher`를 동시에 구현하는 중간 변환 단계

핵심은 **Push-Pull 하이브리드 모델**입니다. 소비자가 `Subscription.request(n)`으로 수요(Demand)를 선언하면, 생산자는 누적 수요량을 초과하지 않는 범위에서만 `onNext()`로 데이터를 푸시합니다.

```mermaid
sequenceDiagram
    participant P as Flow.Publisher
    participant S as Flow.Subscription
    participant C as Flow.Subscriber

    C->>P: subscribe(subscriber)
    P->>C: onSubscribe(subscription)
    C->>S: request(2)
    S->>P: 수요량 2 전달
    P->>C: onNext(item1)
    P->>C: onNext(item2)
    C->>S: request(2)
    P->>C: onNext(item3)
    P->>C: onComplete()
```

JDK는 테스트나 경량 내부 이벤트 파이프라인에 바로 쓸 수 있는 구현체로 `SubmissionPublisher`를 제공합니다. `SubmissionPublisher`는 구독자마다 링 버퍼(기본 `Flow.defaultBufferSize() == 256`)를 유지합니다. `submit(item)`은 버퍼가 가득 차면 공간이 생길 때까지 **생산자 스레드를 블로킹**해 자연스럽게 속도를 늦추며, 블로킹을 원치 않고 드롭(Drop)이나 타임아웃 전략이 필요할 때는 `offer(item, timeout, unit, onDrop)` 메서드를 사용합니다.

```java
// src/main/java/com/example/flow/BackpressureDemo.java
package com.example.flow;

import java.util.concurrent.CountDownLatch;
import java.util.concurrent.Flow;
import java.util.concurrent.SubmissionPublisher;

public class BackpressureDemo {

    public static void main(String[] args) throws InterruptedException {
        CountDownLatch done = new CountDownLatch(1);
        try (SubmissionPublisher<String> publisher = new SubmissionPublisher<>()) {
            publisher.subscribe(new BoundedSubscriber(2, done));

            for (int i = 1; i <= 5; i++) {
                publisher.submit("event-" + i);
            }
        }
        // close() 호출 후 비동기 소비자 완료까지 안전하게 대기합니다.
        done.await();
    }

    static class BoundedSubscriber implements Flow.Subscriber<String> {
        private final int batchSize;
        private final CountDownLatch done;
        private Flow.Subscription subscription;
        private int processedInBatch = 0;

        BoundedSubscriber(int batchSize, CountDownLatch done) {
            this.batchSize = batchSize;
            this.done = done;
        }

        @Override
        public void onSubscribe(Flow.Subscription subscription) {
            this.subscription = subscription;
            this.subscription.request(batchSize);
        }

        @Override
        public void onNext(String item) {
            System.out.println("수신 처리: " + item);
            processedInBatch++;
            if (processedInBatch == batchSize) {
                processedInBatch = 0;
                subscription.request(batchSize);
            }
        }

        @Override
        public void onError(Throwable throwable) {
            throwable.printStackTrace();
            done.countDown();
        }

        @Override
        public void onComplete() {
            System.out.println("스트림 수신 완료");
            done.countDown();
        }
    }
}
```

실제 프로덕션에서는 `Flow` 인터페이스를 직접 구현하기보다 **Project Reactor(Spring WebFlux)**, **RxJava**, **Mutiny** 같은 구현체를 사용합니다. Project Reactor 3.x는 `org.reactivestreams.*` 타입을 기반으로 하지만 `JdkFlowAdapter`로 `java.util.concurrent.Flow`와 1:1 변환을 지원하며, Java 11의 표준 `java.net.http.HttpClient`는 대용량 요청·응답 본문 스트리밍에 `Flow.Publisher<ByteBuffer>`와 `Flow.Subscriber<List<ByteBuffer>>`를 직접 채택했습니다.

실무에서 동시성 도구를 고를 때는 아래 기준표를 먼저 확인합니다.

| 모델 / API | 적합한 워크로드 | 백프레셔 / 자원 제어 | 대표 주의점 |
| :--- | :--- | :--- | :--- |
| **`ThreadPoolExecutor`** | CPU 바운드 작업, 동시 실행 수를 엄격히 제한해야 하는 외부 호출 | 유계 큐 + 최대 스레드 수 + 거부 정책 | `Executors.newFixedThreadPool` 무제한 큐로 인한 OOM |
| **Virtual Threads (`newVirtualThreadPerTaskExecutor`)** | JDBC·HTTP 등 블로킹 I/O 비중이 높은 대량 동시 요청 (Java 21+) | 동시성 상한이 없으므로 `Semaphore`로 다운스트림 보호 필요 | Java 21 `synchronized` 내부 블로킹 시 캐리어 피닝 |
| **`CompletableFuture`** | 유한한 개수의 독립 비동기 호출 병렬화 및 결과 조합 | 전용 `Executor` 격리 + `orTimeout()` + 하부 클라이언트 타임아웃 | `Executor` 생략 시 `commonPool()` 고갈 |
| **`Flow` / Reactive Streams** | 무한·대용량 이벤트 스트림, SSE/WebSocket, 생산·소비 속도 차가 큰 파이프라인 | `Subscription.request(n)` 기반 표준 백프레셔 | 학습·디버깅 비용, 블로킹 JDBC 혼용 시 이벤트 루프 정지 |

**언제 Reactive Streams(`Flow`/WebFlux)를 쓰지 말아야 하는가?** 대부분의 CRUD API처럼 요청당 단일 응답을 반환하고, 하부 데이터 저장소가 블로킹 JDBC 드라이버(JPA/Hibernate)라면 리액티브 스택을 도입해도 얻는 이점보다 스택 트레이스 가독성 저하와 블로킹 호출 혼입 위험이 훨씬 큽니다. Java 21 이상 환경이라면 블로킹 I/O 기반 서비스는 Virtual Threads와 `Semaphore` 기반 동시성 제한으로 단순한 명령형 코드를 유지하는 편이 유지보수성과 장애 대응 모두에서 유리합니다. 반대로 스트리밍 데이터 처리나 소비자 주도 백프레셔가 핵심 요구사항일 때 `Flow`와 리액티브 파이프라인이 제 역할을 합니다.

프로덕션에 동시성 코드를 올리기 전에는 다음 네 가지를 점검합니다.

- **실행기 격리**: 블로킹 I/O가 `ForkJoinPool.commonPool()`이나 웹 서버 이벤트 루프에 섞이지 않았는지 확인합니다.
- **유계 자원**: 스레드 풀의 큐 용량, 가상 스레드에서 다운스트림으로 향하는 동시 호출 수(`Semaphore`), 스트림 버퍼 크기에 모두 상한을 두었는지 확인합니다.
- **종단 간 타임아웃**: `CompletableFuture.orTimeout()`뿐 아니라 실제 HTTP/DB 클라이언트의 연결·읽기 타임아웃이 함께 설정되어 있는지 확인합니다.
- **원자성 경계**: `ConcurrentHashMap`의 복합 갱신이 `compute`/`merge`로 묶여 있는지, 그리고 그 람다 내부에 블로킹 I/O나 재귀 갱신이 없는지 확인합니다.

### 참고 자료

{% linkpreview "https://docs.oracle.com/en/java/javase/21/docs/api/java.base/java/util/concurrent/package-summary.html" %}

{% linkpreview "https://openjdk.org/jeps/266" %}

{% linkpreview "https://openjdk.org/jeps/444" %}
