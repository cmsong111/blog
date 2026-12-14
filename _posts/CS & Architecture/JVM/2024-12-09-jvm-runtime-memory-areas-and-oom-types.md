---
title: "JVM 런타임 메모리 구조와 OOM 유형별 원인 및 컨테이너 힙 산정"
description: "HotSpot JVM의 Heap·Non-Heap 메모리 구조와 컨테이너 OOMKilled(137) 원인, Java 25 Compact Object Headers(JEP 519), 5대 OOM 유형 진단과 NMT 기반 힙 산정 기준을 정리합니다."
date: 2024-12-09 12:00:00 +0900
tags: [java, performance, troubleshooting, docker]
alt_url: /en/posts/jvm-runtime-memory-areas-and-oom-types/
mermaid: true
chart: true
---

> Docker 컨테이너에 메모리 1GB를 할당하고 힙을 800MB로 설정했는데도 자바 예외 없이 `OOMKilled(137)`가 나는 원인은 힙 바깥의 네이티브 메모리에 있습니다. HotSpot JVM 메모리 구조, Java 25 Compact Object Headers(JEP 519), 5대 `OutOfMemoryError` 진단과 NMT 실측, 컨테이너 힙 산정 기준을 정리합니다.

> **Java 21 LTS · Java 25 LTS (Eclipse Temurin / OpenJDK HotSpot)**, **Linux cgroup v2 / Docker** 기준입니다. Java 25 정식 기능인 Compact Object Headers(JEP 519) 적용 기준을 반영했습니다.
{: .prompt-info }

## 1. HotSpot JVM 런타임 메모리 구조와 영역별 역할

JVM 메모리 분석의 출발점은 GC가 관리하는 **Heap**과 OS 네이티브 메모리에 잡히는 **Non-Heap/Native 영역**을 분리해 보는 것입니다. 힙 사용률만 50%대인데 컨테이너가 재시작된다면 힙 바깥의 네이티브 영역을 예산에서 빠뜨린 경우입니다.

**Heap**에는 모든 객체와 배열이 저장됩니다. 세대별 GC(G1GC, Parallel GC, Generational ZGC)는 **Young**과 **Old Generation**으로 힙을 나눕니다. 신규 객체는 스레드별 **TLAB**으로 락 경합 없이 Eden에 할당되고, Minor GC를 견딘 객체는 Survivor(S0/S1)를 거쳐 Old로 승격됩니다. 32GB 미만 힙에서는 **Compressed OOPs**가 기본 활성화되어 객체 참조를 4바이트로 압축합니다.

힙 바깥의 **Non-Heap 및 Native 영역**도 모두 프로세스 물리 메모리(RSS)를 직접 점유합니다.

- **Metaspace**: PermGen을 대체한 네이티브 영역으로 클래스 메타데이터와 바이트코드를 담습니다. `MaxMetaspaceSize` 미지정 시 OS 메모리가 허용하는 한 계속 확장됩니다.
- **Thread Stack**: 플랫폼 스레드마다 OS 스레드와 호출 스택을 예약합니다. Linux x86_64 기본 `-Xss`는 1MB이며 스레드가 수백 개로 늘면 커밋 스택이 빠르게 쌓입니다.
- **Code Cache**: JIT(C1/C2) 기계어 코드를 캐싱합니다. Java 9 이후 `non-nmethods`, `profiled`, `non-profiled` 3구간으로 나뉘며 기본 상한은 240MB입니다.
- **Direct ByteBuffer**: NIO·Netty 오프힙 버퍼가 `Unsafe.allocateMemory()`로 OS 메모리를 직접 확보해 소켓 복사를 줄입니다.
- **GC 내부 구조**: G1GC Card Table, Remembered Set(RSet), 마킹 비트맵, 심볼 테이블이 힙 크기의 10~20% 수준까지 추가됩니다.

```mermaid
flowchart TD
    RSS["컨테이너 전체 RSS (cgroup v2 memory.max)"] --> HEAP["Heap (Young Eden/S0/S1 + Old)"]
    RSS --> META["Metaspace (클래스 메타데이터)"]
    RSS --> STACK["Thread Stack (스레드 수 x 커밋 스택)"]
    RSS --> DIRECT["Code Cache 및 Direct ByteBuffer"]
    RSS --> NATIVE["GC 내부 구조(RSet/Card Table) 및 네이티브"]
```

OS 입장에서 JVM도 페이지 테이블로 물리 프레임을 쓰는 Linux 프로세스입니다. 페이지 폴트 동작은 [프로세스·스레드 컨텍스트 스위칭과 가상 메모리 원리](/posts/process-thread-context-switching-and-virtual-memory/)와 이어집니다.

## 2. 1GB 컨테이너에서 힙 800MB 설정이 OOMKilled(137)로 이어지는 원리

1GB 컨테이너(`--memory=1g`, `limits.memory: 1Gi`)에 `-Xmx800m`을 주면 트래픽 유입 후 자바 예외 없이 **Exit Code 137 (`OOMKilled`)**로 종료되는 장애가 자주 발생합니다.

원인은 **JVM과 Linux 커널이 보는 한계가 다르기 때문**입니다. JVM은 힙이 `-Xmx`를 넘거나 Metaspace가 상한을 넘을 때만 `OutOfMemoryError`를 던집니다. 반면 Linux OOM Killer는 cgroup v2 `memory.max` 기준으로 프로세스 그룹의 **전체 RSS**를 감시합니다.

- `Total RSS ≈ Heap + Metaspace + (스레드별 커밋 스택 × 스레드 수) + Code Cache + Direct ByteBuffer + GC·네이티브`

Spring Boot 서버가 힙 800MB를 채운 상태에서 Metaspace 120MB, Code Cache 80MB, G1GC 80MB, Direct Buffer 64MB, 150개 스레드 커밋 스택 60MB(평균 400KB)가 더해지면 전체 RSS는 **1,204MB**가 됩니다. 1,024MB를 넘는 순간 커널이 `SIGKILL(9)`로 프로세스를 즉사시키며(`128 + 9 = 137`), Shutdown Hook이나 힙 덤프도 남지 않습니다.

```json
{
  "type": "doughnut",
  "data": {
    "labels": [
      "Heap (800MB)",
      "Metaspace (120MB)",
      "Code Cache (80MB)",
      "G1GC 오버헤드 (80MB)",
      "Direct Buffer (64MB)",
      "Thread Stack (60MB)"
    ],
    "datasets": [
      {
        "label": "메모리 점유 (MB)",
        "data": [800, 120, 80, 80, 64, 60]
      }
    ]
  },
  "options": {
    "plugins": {
      "title": {
        "display": true,
        "text": "1GB 컨테이너에서 -Xmx800m 설정 시 전체 RSS 1,204MB 초과 구성"
      }
    }
  }
}
```
{: .chart-js }

**Reserved**, **Committed**, **RSS**의 차이도 중요합니다. `mmap` 직후는 가상 예약(`Reserved`), 사용 선언 시 `Committed`, 실제 4KB 페이지에 접근해 페이지 폴트가 일어나야 물리 RAM(`RSS`)에 잡힙니다. 평시 60MB이던 스택 RSS가 깊은 호출 스택이 몰리는 피크 구간에 갑자기 치솟는 이유입니다.

## 3. Java 25 LTS Compact Object Headers(JEP 519)와 힙 풋프린트 절감

Non-Heap 통제와 함께 **힙 내부 객체 헤더**도 줄일 수 있습니다. Java 24 실험 기능(JEP 450)이었던 **Compact Object Headers가 Java 25 LTS에서 정식 기능(JEP 519)**으로 승격되어 코드 수정 없이 힙 풋프린트를 줄여 줍니다.

기존 64비트 HotSpot 객체 헤더는 8바이트 **Mark Word**와 **Klass Pointer**로 구성되어 기본 압축 시 **12바이트**, 비압축 시 **16바이트**를 차지합니다. Java 25에서 `-XX:+UseCompactObjectHeaders`를 켜면 Mark Word와 22비트 클래스 포인터, GC 나이·락 비트를 **단일 8바이트 헤더**로 통합합니다. 정식 옵션이므로 `-XX:+UnlockExperimentalVMOptions`는 필요 없지만 기본 비활성이므로 명시적 옵트인이 필요합니다.

| 객체 헤더 모드 | 기준 버전 및 옵션 | 헤더 크기 | 8B 필드 객체 | 4B 필드 객체 | 비고 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| 기본 64비트 (비압축) | `-XX:-UseCompressedClassPointers` | 16B | 24B | 24B | 32GB 초과 힙 등 |
| 표준 압축 헤더 (기본) | Java 8~25 기본 (`+UseCompressedClassPointers`) | 12B | 24B (4B 패딩) | 16B (0B 패딩) | 8B 정렬 기준 |
| Compact Object Headers | **Java 25 LTS** `-XX:+UseCompactObjectHeaders` | **8B** | **16B (33% 절감)** | 16B (4B 패딩) | JEP 519 정식 (옵트인) |

실제 절감 폭은 **8바이트 객체 정렬(`ObjectAlignmentInBytes=8`)**에 좌우됩니다. 8B 필드 객체는 `12+8+4=24B`에서 `8+8=16B`로 33% 줄지만, 4B 필드 객체는 `12+4=16B`와 `8+4+4=16B`로 동일합니다. 소형 DTO, `HashMap$Node`, `String`이 많은 백엔드일수록 효과가 큽니다.

OpenJDK JEP 519 벤치마크에서는 **힙 10~22% 절감**과 캐시 효율·GC 감소에 따른 **CPU 5~8% 개선**이 보고되었습니다. 다만 22비트 클래스 포인터 상한이 있으므로 극단적 동적 클래스 생성 환경은 사전 검증이 필요하며, 헤더 오프셋을 읽는 구버전 APM·프로파일러는 Java 25 대응 버전으로 올려야 합니다.

## 4. 5대 OutOfMemoryError 유형별 원인, 재현 조건 및 대응

커널 OOMKill과 달리 JVM 내부 영역 상한을 넘으면 상세 메시지와 함께 `OutOfMemoryError`가 발생합니다.

| OOM 메시지 | 발생 영역 | 주요 원인 | 1차 진단 및 대응 |
| :--- | :--- | :--- | :--- |
| `Java heap space` | Heap | 컬렉션·캐시 누수, 대량 JPA 조회, 힙 부족 | 힙 덤프 Dominator Tree 분석, 페이징, `-Xmx` 재산정 |
| `Metaspace` | Native (Metaspace) | 동적 프록시 과다 생성, 클래스로더 누수 | `jcmd VM.classloaders` 점검, `MaxMetaspaceSize` 명시 |
| `Direct buffer memory` | Direct ByteBuffer | Netty `ByteBuf` 미해제, NIO 상한 부족 | `release()` 점검, `MaxDirectMemorySize` 조정 |
| `unable to create native thread` | OS 스레드 / Native | 무제한 스레드 풀, `nproc`·`pids.max`·메모리 한계 | 스레드 풀 상한 고정, `-Xss` 축소, Virtual Thread 검토 |
| `GC overhead limit exceeded` | Heap / GC | 실행 시간 98%+ GC 소모, 회수율 2% 미만 | 힙 고갈·누수 신호, 힙 덤프로 생존 객체 원인 제거 |

- **`Java heap space`**: Full GC 후에도 할당 공간이 없을 때 발생합니다. 무제한 `static Map` 캐시나 JPA `findAll()` 대량 적재가 주원인이며, Eclipse MAT Dominator Tree로 Retained Heap 주범을 먼저 찾아야 합니다.
- **`Metaspace`**: CGLIB·ByteBuddy 프록시 반복 생성이나 스크립트 클래스로더 누수로 발생합니다. `jcmd <pid> VM.classloaders`로 클래스로더 수 증가 여부를 확인합니다.
- **`Direct buffer memory`**: WebFlux·Lettuce·gRPC에서 `ByteBuf.release()` 누락이나 `Cleaner` 회수 지연으로 터집니다. 스테이징에서 `-Dio.netty.leakDetection.level=paranoid`로 미해제 할당 스택을 추적합니다.
- **`unable to create native thread`**: `pthread_create()`가 네이티브 RAM 부족이나 `ulimit -u`·`pids.max`·`vm.max_map_count` 한계로 실패할 때 발생합니다. `newCachedThreadPool()`을 bounded 풀로 바꾸거나 Java 21+ Virtual Threads를 검토합니다.
- **`GC overhead limit exceeded`**: 힙 고갈·누수 보호 장치이므로 `-XX:-UseGCOverheadLimit`으로 끄면 곧 `Java heap space`가 터집니다. 수집기별 회수 특성은 [JVM 가비지 컬렉션 원리와 G1GC vs Generational ZGC 비교](/posts/jvm-garbage-collection-g1gc-vs-generational-zgc/)에서 다루었습니다.

스테이징 컨테이너에서 `Direct buffer memory`와 `Java heap space`, 그리고 덤프 생성 경로를 검증할 최소 예제는 다음과 같습니다.

```java
// OomReproducer.java (Java 21 / 25 검증용 최소 예제)
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.List;

public class OomReproducer {
    public static void main(String[] args) {
        String mode = args.length > 0 ? args[0] : "direct";

        if ("direct".equals(mode)) {
            // 실행: java -Xmx64m -XX:MaxDirectMemorySize=16m OomReproducer direct
            List<ByteBuffer> buffers = new ArrayList<>();
            while (true) {
                buffers.add(ByteBuffer.allocateDirect(1024 * 1024)); // 1MB씩 오프힙 점유
            }
        } else if ("heap".equals(mode)) {
            // 실행: java -Xmx64m -XX:+HeapDumpOnOutOfMemoryError -XX:HeapDumpPath=/tmp/heap.hprof OomReproducer heap
            List<byte[]> chunks = new ArrayList<>();
            while (true) {
                chunks.add(new byte[1024 * 1024]); // 1MB씩 힙 점유
            }
        }
    }
}
```

## 5. NMT(Native Memory Tracking)와 jcmd·jmap 실전 진단 워크플로우

힙 그래프는 평탄한데 컨테이너 RSS만 오른다면 **Native Memory Tracking(NMT)**으로 영역별 `committed` 증분을 실측합니다. NMT는 기동 시 `-XX:NativeMemoryTracking=summary`를 지정해야 활성화됩니다. `summary`는 오버헤드가 1~2%라 운영 상시 적용이 가능하지만, 호출 스택까지 추적하는 `detail`은 5~10% 부하가 따르므로 스테이징이나 카나리 1대에만 씁니다.

```bash
# 1. NMT(summary), OOM 자동 힙 덤프, 즉시 종료 옵션을 켜고 기동
java -XX:NativeMemoryTracking=summary \
  -XX:+HeapDumpOnOutOfMemoryError \
  -XX:HeapDumpPath=/var/log/jvm/heapdump.hprof \
  -XX:+ExitOnOutOfMemoryError \
  -jar app.jar

# 2. 전체 영역별 reserved / committed 조회 (MB 단위)
jcmd <pid> VM.native_memory summary scale=MB

# 3. 워밍업 후 기준점(baseline) 저장 및 15~30분 뒤 증분(diff) 비교
jcmd <pid> VM.native_memory baseline
jcmd <pid> VM.native_memory summary.diff scale=MB

# 4. 라이브 힙 덤프 추출 (STW 유발 — 트래픽 차단 후 실행)
jcmd <pid> GC.heap_dump /var/log/jvm/live-heap.hprof
jmap -dump:live,format=b,file=/var/log/jvm/live-heap.hprof <pid>
```

`summary.diff` 출력에서는 `committed` 옆의 `+` 증분을 추적합니다.

```text
Native Memory Tracking:

Total: reserved=2412MB +14MB, committed=1186MB +92MB

-                 Java Heap (reserved=1280MB, committed=1280MB)
-                     Class (reserved=264MB +2MB, committed=118MB +14MB)
-                    Thread (reserved=156MB +12MB, committed=68MB +11MB)
-                      Code (reserved=248MB, committed=84MB +3MB)
-                        GC (reserved=142MB, committed=96MB +2MB)
-                     Other (reserved=192MB +62MB, committed=192MB +62MB)
```

`Class` 증가는 클래스로더·프록시 누수, `Thread`는 풀 미종료, `Other`·`Internal`은 Direct Buffer 누수를 뜻합니다. 다만 **NMT는 HotSpot 내부 할당기(`os::malloc`, `mmap`)만 집계**합니다. 실제 RSS가 1.8GB인데 NMT `Total committed`가 1.1GB라면 차액 700MB는 RocksDB·Snappy 같은 JNI 누수, `Deflater`/`Inflater` `end()` 미호출, `glibc` 아레나 단편화일 가능성이 높으므로 `pmap -x <pid>`로 64MB 익명 블록을 확인합니다. `jcmd GC.heap_dump`와 `jmap -dump:live`는 **긴 STW를 유발**하므로 파드를 격리하고 `-Xmx` 이상 디스크 여유를 확인한 뒤 실행합니다.

## 6. 컨테이너 환경 힙 산정 기준과 JVM 옵션 선택표

Java 11 이후 `-XX:+UseContainerSupport`가 기본 활성화되어 cgroup v2 `memory.max`를 자동 인식합니다. 실무에서는 **Non-Heap 고정분(Spring Boot 350~512MB)을 먼저 뺀 뒤 나머지를 힙에 배정하는 역산 방식**이 안전합니다.

| 컨테이너 한계 | Non-Heap 여유분 | 권장 힙 | 권장 설정 방식 | 비고 |
| :--- | :--- | :--- | :--- | :--- |
| **512MB** | ~256MB | 192~256MB | 고정 `-Xms224m -Xmx224m` | 최소 Spring Boot / 경량 워커 |
| **1GB** | 400~512MB | 512MB | 고정 `-Xms512m -Xmx512m` (또는 `50.0%`) | `MaxRAMPercentage=70` 금지 구간 |
| **2GB** | 650~750MB | ~1.3GB | `Initial/MaxRAMPercentage=65.0` | 표준 Spring Boot API 기준선 |
| **4GB** | 1.0~1.2GB | ~2.8GB | `Initial/MaxRAMPercentage=70.0` | Non-Heap 비중 감소로 비율 유리 |
| **8GB 이상** | 1.6~2.0GB | 6.0GB+ | `Initial/MaxRAMPercentage=75.0` | G1GC RSet·Direct Buffer 별도 실측 |

**`-XX:MaxRAMPercentage`를 쓰지 말아야 하는 상황**도 분명합니다. **1GB 이하 컨테이너**에 `70.0%`를 주면 남은 308MB로 Non-Heap을 버티지 못합니다. **Netty·gRPC·Kafka Streams(RocksDB)**처럼 오프힙 비중이 큰 서비스는 네이티브 예산을 40~50% 먼저 떼고 힙을 낮춰야 합니다. 같은 컨테이너에 사이드카가 공존할 때도 `-Xmx` 절대값을 명시합니다.

아래는 **Eclipse Temurin Java 25 LTS / 2GB 컨테이너** 권장 Dockerfile 기준선입니다.

```dockerfile
# Dockerfile (Eclipse Temurin Java 25 LTS / 2GB 컨테이너 권장 기준선)
FROM eclipse-temurin:25-jre-noble
WORKDIR /app
COPY build/libs/app.jar app.jar

ENV MALLOC_ARENA_MAX=2
ENV JAVA_OPTS="\
  -XX:InitialRAMPercentage=65.0 \
  -XX:MaxRAMPercentage=65.0 \
  -XX:+UseCompactObjectHeaders \
  -XX:MaxMetaspaceSize=256m \
  -XX:MaxDirectMemorySize=128m \
  -XX:ReservedCodeCacheSize=128m \
  -XX:NativeMemoryTracking=summary \
  -XX:+HeapDumpOnOutOfMemoryError \
  -XX:HeapDumpPath=/var/log/jvm/heapdump.hprof \
  -XX:+ExitOnOutOfMemoryError"

ENTRYPOINT ["sh", "-c", "exec java $JAVA_OPTS -jar /app/app.jar"]
```

`exec java`로 JVM이 PID 1로 `SIGTERM`을 직접 받게 하고, Non-Heap 상한으로 커널 OOMKill 대신 JVM 예외와 덤프를 남기도록 구성했습니다.

## 7. 운영 환경 메모리 함정과 점검 체크리스트

> 주의: 초기 힙 미고정이나 `MaxDirectMemorySize`·`ExitOnOutOfMemoryError` 누락은 피크 시점 `OOMKilled` 반복이나 좀비 파드 장애로 이어집니다.
{: .prompt-warning }

운영에서 자주 부딪히는 네 가지 함정입니다.

첫째, **초기 힙(`-Xms`·`InitialRAMPercentage`) 미고정**입니다. 초기 힙이 낮으면 트래픽 급증 시 리사이징과 페이지 폴트가 겹쳐 p99 지연이 튀고, 예산 초과가 피크 구간에 뒤늦게 터집니다. 단일 목적 컨테이너는 초기·최대 힙을 동일하게 고정합니다.

둘째, **`-XX:MaxDirectMemorySize` 미지정**입니다. 생략 시 기본값이 **`-Xmx`와 동일**하므로 2GB 컨테이너에서 힙 1.3GB + Direct 1.3GB까지 허용됩니다. Netty·NIO 서비스는 반드시 `128m`~`256m` 상한을 명시합니다.

셋째, **`glibc` malloc 아레나 단편화**입니다. 멀티스레드 환경에서 64MB 아레나가 늘어나면 NMT에 안 잡히는 RSS가 팽창합니다. `ENV MALLOC_ARENA_MAX=2`나 `jemalloc`으로 억제할 수 있습니다.

넷째, **임시 루트 덤프와 좀비 프로세스**입니다. 덤프 경로를 영구 볼륨(PVC)에 마운트하지 않으면 재시작 시 `.hprof`가 사라집니다. `-XX:+ExitOnOutOfMemoryError`를 함께 넣어야 일부 스레드 OOM 후 헬스체크만 통과하는 좀비 상태를 막습니다.

배포 전 점검 항목입니다.

- [ ] Non-Heap 고정분(350~512MB)을 먼저 뺀 뒤 `-Xmx` 또는 `MaxRAMPercentage`를 역산했는가?
- [ ] 단일 목적 컨테이너에서 초기·최대 힙을 동일하게 고정했는가?
- [ ] `MaxMetaspaceSize`, `MaxDirectMemorySize`, `ReservedCodeCacheSize` 상한을 명시했는가?
- [ ] `NativeMemoryTracking=summary`와 `summary.diff`로 실제 RSS 차이를 확인했는가?
- [ ] 영구 볼륨 덤프, `ExitOnOutOfMemoryError`, Java 25 `UseCompactObjectHeaders`를 검증했는가?

### 참고 자료

{% linkpreview "https://openjdk.org/jeps/519" %}

{% linkpreview "https://docs.oracle.com/en/java/javase/25/vm/native-memory-tracking.html" %}

{% linkpreview "https://docs.oracle.com/en/java/javase/25/docs/specs/man/java.html" %}
