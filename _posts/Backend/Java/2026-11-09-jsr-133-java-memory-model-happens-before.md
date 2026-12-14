---
title: "JSR-133 Java Memory Model과 happens-before 메모리 보장 원리"
description: "CPU 캐시와 JIT 재배치로 생기는 동시성 버그를 JSR-133 happens-before 7대 규칙, volatile 메모리 배리어, final Freeze Action, VarHandle, jcstress 관점으로 정리합니다."
date: 2026-11-09 09:00:00 +0900
tags: [java, jsr, concurrency, performance]
alt_url: /en/posts/jsr-133-java-memory-model-happens-before/
mermaid: true
---

> 멀티스레드 코드가 로컬 테스트를 통과하고도 멀티코어 서버에서 멈추거나 반쯤 초기화된 객체를 읽는 원인은 가시성과 재배치에 있습니다. JSR-133 Java Memory Model(JMM)의 `happens-before` 7대 규칙, `volatile` 메모리 배리어 4종, `final` Freeze Action, `VarHandle`, `jcstress` 검증 관점을 정리합니다.

> **Java 21(JLS Chapter 17, JEP 193 `VarHandle`)** 기준이며, JSR-133 명세와 Doug Lea의 JSR-133 Cookbook을 근거로 합니다.
{: .prompt-info }

## 1. 멀티스레드 가시성·원자성·재배치가 만들어내는 버그

단일 스레드 프로그램은 실행 결과가 코드 순서와 같다는 as-if-serial 시맨틱을 유지합니다. 하지만 멀티스레드에서 공유 변수를 동기화 없이 접근하면 CPU와 JIT 컴파일러의 최적화가 **가시성(Visibility)**, **원자성(Atomicity)**, **명령어 재배치(Instruction Reordering)** 버그로 드러납니다.

아래 예제는 메인 스레드가 1초 뒤 `stopRequested`를 `true`로 바꿔 워커 스레드를 멈추려 하지만, HotSpot C2 JIT 컴파일러가 최적화하면 워커가 끝나지 않을 수 있습니다.

```java
// src/main/java/com/example/jmm/VisibilityBugExample.java
package com.example.jmm;

public class VisibilityBugExample {

    private static boolean stopRequested = false;

    public static void main(String[] args) throws InterruptedException {
        Thread worker = new Thread(() -> {
            long count = 0;
            while (!stopRequested) {
                count++;
            }
            System.out.println("작업 종료: " + count);
        });

        worker.start();
        Thread.sleep(1000);
        stopRequested = true; // 동기화 경계가 없어 worker가 변경을 보지 못할 수 있음
        System.out.println("중단 요청 완료");
    }
}
```

이 현상은 두 계층의 최적화가 겹쳐 발생합니다. 첫째는 **하드웨어 메모리 계층**입니다. 멀티코어 CPU는 코어별 L1/L2 캐시 앞뒤에 **Store Buffer**와 **Invalidate Queue**를 둡니다. 코어 1이 `stopRequested = true`를 실행해도 값이 Store Buffer에 머물 수 있고, 코어 2도 캐시 무효화를 즉시 반영하지 않으면 예전 `false`를 계속 읽습니다.

둘째는 **JIT 컴파일러의 루프 호이스팅(Loop Hoisting)**입니다. `while (!stopRequested)` 안에 `stopRequested` 변경이나 동기화 경계가 없으므로 C2 컴파일러는 루프를 `if (!stopRequested) { while (true) { count++; } }`로 끌어올릴 수 있습니다. 이후에는 메인 메모리가 바뀌어도 워커는 레지스터만 확인합니다.

**원자성**과 **재배치**도 같은 맥락에서 얽힙니다. 32비트 JVM에서는 비-`volatile` `long`/`double` 쓰기가 32비트씩 갈라지는 Word Tearing이 발생할 수 있고(JLS §17.7), 64비트 JVM에서도 `count++`는 읽기-수정-쓰기 3단계라 원자적이지 않습니다. 또한 독립된 쓰기 `a = 1; b = 2;`가 재배치되어 다른 스레드가 `b == 2`와 `a == 0`을 동시에 볼 수 있습니다. JSR-133은 이런 비직관적 동작을 플랫폼 독립적인 계약으로 통제합니다.

## 2. JSR-133 happens-before 7대 규칙과 전이성

Java 1.0 메모리 모델은 `volatile`과 일반 변수의 재배치를 막지 못했고 `final` 초기화 보장도 불완전했습니다. Java 5에서 이를 개정한 스펙이 **JSR-133**이며 현재 JLS Chapter 17의 기반입니다. JSR-133은 CPU 캐시 프로토콜 대신 **`happens-before`** 부분 순서로 가시성을 추론하게 합니다.

> 동작 A가 동작 B보다 `happens-before`(`hb(A, B)`)라면, A의 모든 쓰기 결과는 B에 반드시 가시적입니다. 공유 변수 접근(쓰기 포함) 사이에 `happens-before` 경로가 없으면 데이터 레이스입니다.
{: .prompt-info }

JLS §17.4.5의 `happens-before` 7대 규칙은 다음과 같습니다.

1. **프로그램 순서**: 단일 스레드에서 앞선 동작은 뒤 동작보다 `happens-before`입니다(단일 스레드 결과에 영향 없는 재배치는 허용).
2. **모니터 락**: 모니터 `unlock`은 이후 같은 모니터의 모든 `lock`보다 `happens-before`입니다.
3. **`volatile` 변수**: `volatile` 쓰기는 이후 동기화 순서상 같은 `volatile` 읽기보다 `happens-before`입니다.
4. **스레드 시작**: `thread.start()`는 새 스레드 내부의 모든 동작보다 `happens-before`입니다.
5. **스레드 종료**: 스레드 내부 동작은 다른 스레드의 `thread.join()` 반환(`isAlive() == false` 포함)보다 `happens-before`입니다.
6. **스레드 인터럽트**: `thread.interrupt()`는 대상 스레드의 `InterruptedException` 또는 `isInterrupted()` 감지보다 `happens-before`입니다.
7. **객체 종료자**: 생성자 정상 종료는 `finalize()` 시작보다 `happens-before`입니다(`finalize()`는 Java 9에서 Deprecated 되었으나 JLS에 남아 있습니다).

이 규칙을 연결하는 핵심은 **전이성(Transitivity)**입니다. `hb(A, B)`와 `hb(B, C)`가 성립하면 `hb(A, C)`도 성립하므로, 일반 필드에 값을 채운 뒤 단일 `volatile` 플래그를 쓰는 패턴(Piggybacking)으로 이전 쓰기 전체의 가시성을 보장합니다.

```mermaid
flowchart TD
    A["Thread 1: data = 42<br/>(일반 쓰기)"] -->|"1. 프로그램 순서"| B["Thread 1: ready = true<br/>(volatile 쓰기)"]
    B -->|"2. volatile 규칙"| C["Thread 2: ready == true<br/>(volatile 읽기)"]
    C -->|"3. 프로그램 순서"| D["Thread 2: data 읽기<br/>(반드시 42)"]
```

`data`는 일반 필드이지만 `hb(A, B) → hb(B, C) → hb(C, D)` 체인 덕분에 Thread 2는 반드시 `42`를 읽습니다. `ReentrantLock`, `CountDownLatch`, `BlockingQueue` 등 `java.util.concurrent` 도구도 이 규칙을 확장해 스레드 간 핸드오프를 보장합니다. 상위 동시성 구조는 [JSR-166 java.util.concurrent와 Flow 구조 정리](/posts/jsr-166-java-util-concurrent-and-flow/)에서 자세히 다루었습니다.

## 3. volatile 메모리 배리어 4종과 아키텍처별 비용

`happens-before`를 실제 CPU에서 지키기 위해 JIT 컴파일러는 명령어 사이에 **메모리 배리어(Memory Barrier)**를 삽입합니다. 배리어는 컴파일러 재배치를 막고 CPU에 Store Buffer 플러시나 캐시 무효화 반영을 지시합니다. Doug Lea의 JSR-133 Cookbook은 배리어를 4종으로 분류합니다.

| 배리어 | 명령어 순서 예시 | 보장 내용 |
| :--- | :--- | :--- |
| **`LoadLoad`** | `Load1; LoadLoad; Load2` | `Load1` 완료 후 `Load2` 및 후속 읽기 실행 |
| **`StoreStore`** | `Store1; StoreStore; Store2` | `Store1` 가시화 완료 후 `Store2` 반영 |
| **`LoadStore`** | `Load1; LoadStore; Store2` | `Load1` 완료 후 `Store2` 반영 |
| **`StoreLoad`** | `Store1; StoreLoad; Load2` | `Store1`이 모든 코어에 가시화된 뒤 `Load2` 실행 (Full Fence) |

JSR-133 보수적 전략에서 JVM은 `volatile` 접근 전후에 아래와 같이 배리어를 배치합니다.

```mermaid
flowchart TD
    S1["이전 일반 쓰기 / 읽기"] --> B1["StoreStore 배리어"]
    B1 --> VW["volatile 쓰기"]
    VW --> B2["StoreLoad 배리어"]
    B2 --> VR["후속 volatile 읽기"]
    VR --> B3["LoadLoad + LoadStore 배리어"]
```

- **`volatile` 쓰기 앞 `StoreStore`**: 이전 일반 쓰기(`data = 42`)가 `volatile` 쓰기 뒤로 밀리지 않게 막습니다.
- **`volatile` 쓰기 뒤 `StoreLoad`**: `volatile` 쓰기가 Store Buffer에 남은 채 후속 `volatile` 읽기가 먼저 실행되는 재배치를 막습니다(가장 고비용).
- **`volatile` 읽기 뒤 `LoadLoad` + `LoadStore`**: `volatile` 읽기 이후의 일반 접근이 앞으로 끌어올려지지 않게 막습니다.

런타임 비용은 CPU 아키텍처마다 다릅니다. **x86-64(TSO)**는 `LoadLoad`·`LoadStore`·`StoreStore`를 하드웨어가 보장하므로 `StoreLoad`에만 `lock addl $0x0, (%rsp)`를 생성합니다. 반면 약한 메모리 모델인 **ARM64(Apple Silicon, Graviton)**는 `stlr`/`ldar` 또는 `dmb ish` 명령어가 직접 붙습니다. x86 개발 장비에서 숨어 있던 데이터 레이스가 ARM64 운영 서버에서 터지는 이유입니다.

## 4. volatile, synchronized, Atomic 선택 기준과 한계

공유 상태의 갱신 패턴에 따라 `volatile`, `Atomic*`, `LongAdder`, 락을 구분해 써야 합니다.

| 구분 | 가시성 | 재배치 방지 | 복합 연산 원자성 | 블로킹 | 적합한 사례 |
| :--- | :---: | :---: | :---: | :---: | :--- |
| **`volatile`** | O | O | **X** | 논블로킹 | 종료 플래그, 단일 쓰기·다중 읽기 불변 설정 교체 |
| **`AtomicInteger` 등** | O | O | **O** (단일 CAS) | 논블로킹 | 요청 카운터, `compareAndSet` 상태 전이 |
| **`LongAdder`** | O | O | **O** (셀 분산) | 논블로킹 | 고경합 메트릭·통계 카운터 |
| **`synchronized` / `ReentrantLock`** | O | O | **O** (다중 불변식) | 블로킹 | 여러 필드를 함께 갱신하는 임계 영역 |

`volatile int count = 0;`에 `count++`를 실행하면 여전히 값이 유실됩니다. 바이트코드 수준에서 읽기(`getfield`) → 증가(`iadd`) → 쓰기(`putfield`)가 분리되어 있어 두 스레드가 같은 값을 읽고 덮어쓰기 때문입니다.

각 도구를 **쓰지 말아야 할 상황**은 다음과 같습니다.
- **`volatile` 금지**: 이전 값에 의존하는 갱신(`count++`, `flag = !flag`)이나 다중 필드 불변식(`min <= max`)은 `volatile`만으로 중간 상태 노출을 막을 수 없습니다.
- **`Atomic*` CAS 남용 금지**: 고경합 카운터에 `AtomicLong`을 쓰면 CAS 재시도가 폭주하므로 `LongAdder`를 씁니다. 다중 객체 갱신은 억지 락-프리 루프보다 락이 안전합니다.
- **`synchronized` 주의**: 임계 영역 안에 네트워크 I/O를 넣으면 처리량이 급감합니다. Java 21 LTS 가상 스레드는 `synchronized` 내부 I/O에서 캐리어 피닝이 발생하므로(Java 24 JEP 491에서 해소) `ReentrantLock`을 씁니다. 자세한 내용은 [Java 21 가상 스레드와 캐리어 피닝 가이드](/posts/java-21-virtual-threads-carrier-pinning-guide/)를 참고합니다.

## 5. final 필드 Freeze Action과 Double-Checked Locking 안전 발행

JSR-133은 `volatile`과 락 외에도 실무에서 자주 쓰이는 두 가지 안전 발행(Safe Publication) 규칙을 제공합니다.

**`final` 필드의 Freeze Action과 `this` 유출 금지**

불변 객체가 동기화 없이 공유되는 근거는 JLS §17.5입니다. 생성자 정상 종료 시 JVM은 `final` 필드에 **Freeze Action**(`StoreStore` 배리어)을 수행해, 다른 스레드가 객체 참조를 읽을 때 초기화된 `final` 필드와 하위 그래프를 반드시 관측하게 합니다. 단, 생성자 중 리스너 등록이나 스레드 시작으로 `this`가 유출(Escape)되면 기본값(`null`, `0`)이 노출될 수 있으며, `final List<String>`의 생성 이후 변경도 보호되지 않습니다.

**Double-Checked Locking에서 `volatile`이 필수인 이유**

지연 초기화 싱글톤에서 매 호출마다 락을 피하려고 쓰는 DCL 패턴에서는 참조 필드에 `volatile`이 필수입니다.

```java
// src/main/java/com/example/jmm/LazySingleton.java
package com.example.jmm;

public final class LazySingleton {

    // volatile이 없으면 객체 할당과 생성자 실행이 재배치되어 부분 초기화 객체가 노출될 수 있음
    private static volatile LazySingleton instance;

    private final String configValue;
    private int retryLimit; // non-final 필드

    private LazySingleton() {
        this.configValue = "loaded-config";
        this.retryLimit = 3;
    }

    public static LazySingleton getInstance() {
        LazySingleton localRef = instance; // Fast Path에서 volatile 읽기를 1회로 제한
        if (localRef == null) {
            synchronized (LazySingleton.class) {
                localRef = instance;
                if (localRef == null) {
                    localRef = new LazySingleton();
                    instance = localRef; // StoreStore 배리어로 생성자 완료 후 발행 보장
                }
            }
        }
        return localRef;
    }

    public String getConfigValue() {
        return configValue;
    }

    public int getRetryLimit() {
        return retryLimit;
    }
}
```

`instance = new LazySingleton();`은 기계어 수준에서 **(1) 메모리 할당 → (2) 생성자 실행 → (3) `instance` 대입**으로 나뉩니다. `volatile`이 없으면 (2)와 (3)이 재배치되어 다른 스레드가 락 없이 **부분 초기화 객체**(`retryLimit == 0`)를 받을 수 있습니다. `volatile`의 `StoreStore`·`LoadLoad` 배리어가 이를 차단합니다. 지역 변수 `localRef`는 Fast Path에서 `volatile` 읽기를 1회로 줄여 ARM64의 중복 `ldar` 비용을 아낍니다.

> 인자 없는 지연 초기화 싱글톤이라면 DCL보다 **Initialization-on-demand Holder 패턴**(`private static class Holder { static final LazySingleton INSTANCE = new LazySingleton(); }`)이 간결합니다. 클래스 초기화(JLS §12.4.2)가 단일 초기화를 보장해 `volatile` 비용도 들지 않습니다.
{: .prompt-tip }

## 6. VarHandle Access Modes로 다루는 4단계 메모리 오더링

Java 9(JEP 193)에서 도입된 **`java.lang.invoke.VarHandle`**은 과거 `sun.misc.Unsafe`에 의존하던 세밀한 메모리 오더링을 4단계 표준 Access Modes로 제공합니다.

| Access Mode | 대표 메서드 | 보장 범위 | 활용 사례 |
| :--- | :--- | :--- | :--- |
| **Plain** | `get`, `set` | 일반 변수 접근과 동일 | 단일 스레드, 외부 락 보호 영역 |
| **Opaque** | `getOpaque`, `setOpaque` | 프로그램 순서·원자성·일관성 보장, **타 변수와 재배치 허용** | 독립 종료 플래그, 비동기 카운터 |
| **Acquire / Release** | `getAcquire`, `setRelease` | `setRelease` 이전 쓰기를 `getAcquire` 이후에 가시화(**`StoreLoad` 생략**) | SPSC 링 버퍼, 단방향 발행 |
| **Volatile** | `getVolatile`, `setVolatile` | Acquire/Release + 전역 전체 순서(`StoreLoad` 포함) | 상호 배제 프로토콜 |

핵심 차이는 **Acquire/Release**와 **Volatile**에 있습니다. `setRelease`는 `LoadStore`·`StoreStore`만 보장하고 비싼 `StoreLoad`를 생략합니다. 생산자가 페이로드를 채우고 `setRelease`로 알린 뒤 소비자가 `getAcquire`로 읽는 단방향 구조에서는 ARM64의 `stlr`/`ldar` 한 줄로 충분합니다.

```java
// src/main/java/com/example/jmm/VarHandlePublicationExample.java
package com.example.jmm;

import java.lang.invoke.MethodHandles;
import java.lang.invoke.VarHandle;

public class VarHandlePublicationExample {

    private static final VarHandle READY_HANDLE;

    static {
        try {
            READY_HANDLE = MethodHandles.lookup()
                .findVarHandle(VarHandlePublicationExample.class, "ready", boolean.class);
        } catch (ReflectiveOperationException e) {
            throw new ExceptionInInitializerError(e);
        }
    }

    private int payload;
    private boolean ready; // 일반 필드로 두고 호출 지점에서 모드를 선택

    public void publish(int value) {
        this.payload = value;
        READY_HANDLE.setRelease(this, true);
    }

    public int readIfReady() {
        if ((boolean) READY_HANDLE.getAcquire(this)) {
            return this.payload;
        }
        return -1;
    }
}
```

`VarHandle`은 반드시 `static final` 상수로 보관해야 C2가 상수 폴딩으로 네이티브 명령어에 인라이닝합니다. 일반 비즈니스 로직은 `volatile`과 `java.util.concurrent`를 우선하고, 약한 모드는 `StoreLoad` 병목이 확인된 저수준 자료구조에만 씁니다.

## 7. jcstress로 검증하는 JMM 위반과 실무 체크리스트

가시성·재배치 버그는 **일반 JUnit 테스트로 거의 재현되지 않습니다**. 로깅 한 줄의 `synchronized`가 암묵적 배리어로 버그를 가리고, 짧은 실행에서는 C2의 루프 호이스팅이나 재배치가 발동하지 않기 때문입니다.

OpenJDK의 **`jcstress`**는 액터 스레드를 다른 물리 코어에 고정하고 인터프리터·C1·C2 조합과 메모리 배치를 바꿔 수백만 번 실행해 결과를 `ACCEPTABLE`, `ACCEPTABLE_INTERESTING`, `FORBIDDEN`으로 분류합니다.

```java
// src/jcstress/java/com/example/jmm/ReorderingStressTest.java
package com.example.jmm;

import org.openjdk.jcstress.annotations.*;
import org.openjdk.jcstress.infra.results.II_Result;

@JCStressTest
@Outcome(id = "0, 1", expect = Expect.ACCEPTABLE, desc = "actor2 먼저 완료")
@Outcome(id = "1, 0", expect = Expect.ACCEPTABLE, desc = "actor1 먼저 완료")
@Outcome(id = "1, 1", expect = Expect.ACCEPTABLE, desc = "두 쓰기 상호 반영")
@Outcome(id = "0, 0", expect = Expect.ACCEPTABLE_INTERESTING, desc = "StoreLoad 재배치 관측")
@State
public class ReorderingStressTest {

    int x;
    int y;

    @Actor
    public void actor1(II_Result r) {
        x = 1;
        r.r1 = y;
    }

    @Actor
    public void actor2(II_Result r) {
        y = 1;
        r.r2 = x;
    }
}
```

`x`와 `y`가 일반 변수면 x86-64에서도 Store Buffer 때문에 `(0, 0)`이 실제로 관측됩니다. 두 필드에 `volatile`을 붙이면 `StoreLoad` 배리어가 삽입되어 `(0, 0)`이 사라지며, 발생 시 `FORBIDDEN` 결함으로 잡을 수 있습니다.

> 모든 서비스 코드에 `jcstress`를 붙일 필요는 없습니다. 커스텀 캐시, 락-프리 큐, `VarHandle` 상태 머신처럼 JMM 보장에 직접 의존하는 핵심 인프라 코드만 멀티코어 CI(가능하면 ARM64 포함)에서 검증하면 충분합니다.
{: .prompt-warning }

동시성 코드 작성·리뷰 시 아래 다섯 가지를 점검합니다.

1. **공유 변수의 `happens-before` 확인**: 쓰기가 포함된 공유 필드에 명확한 동기화 엣지가 있는지 점검합니다.
2. **복합 연산과 다중 불변식 분리**: `volatile`에 `++`나 조건부 갱신을 쓰지 않고, 연관 필드를 별도 `volatile`로 쪼개지 않습니다.
3. **생성자 내 `this` 유출 차단**: `final` Freeze Action에 의존하는 객체는 생성자에서 `this`를 외부로 넘기지 않습니다.
4. **블로킹 대기와 플래그 종료 병행**: I/O나 `BlockingQueue.take()`에 막힌 스레드는 `volatile` 플래그 외에 `interrupt()`나 채널 종료를 함께 둡니다.
5. **JLS §17.4.5 기준 판단**: x86 로컬 통과 여부가 아니라 스펙상 `happens-before` 성립 여부로 ARM64 이식성을 검증합니다.

### 참고 자료

{% linkpreview "https://docs.oracle.com/javase/specs/jls/se21/html/jls-17.html" %}

{% linkpreview "https://gee.cs.oswego.edu/dl/jmm/cookbook.html" %}

{% linkpreview "https://openjdk.org/jeps/193" %}

{% linkpreview "https://github.com/openjdk/jcstress" %}
