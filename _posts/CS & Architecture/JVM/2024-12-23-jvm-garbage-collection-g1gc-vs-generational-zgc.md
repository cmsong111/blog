---
title: "JVM 가비지 컬렉션 동작 원리와 G1GC 및 Generational ZGC 비교"
description: "약한 세대 가설과 Safepoint·TTSP 원리부터 G1GC의 Region·RSet·SATB 배리어, JDK 21~25 Generational ZGC의 Colored Pointer·Load/Store Barrier와 운영 진단까지 정리합니다."
date: 2024-12-23 12:00:00 +0900
tags: [java, performance, backend, observability]
alt_url: /en/posts/jvm-garbage-collection-g1gc-vs-generational-zgc/
mermaid: true
---

> JVM 가비지 컬렉션(GC)의 Stop-The-World(STW)와 Safepoint 대기는 백엔드 API p99 스파이크의 대표 원인입니다. 약한 세대 가설과 TTSP 원리를 바탕으로 G1GC와 JDK 21~25 Generational ZGC의 내부 구조, 장애 대응, 진단 명령 및 선택 기준을 정리합니다.

> **Java 21 LTS ~ Java 25 LTS (OpenJDK HotSpot JVM)** 기준입니다. Generational ZGC는 **JDK 21(JEP 439)**에서 `-XX:+ZGenerational` 옵션으로 도입되었고, **JDK 23(JEP 474)**에서 기본 모드가 된 뒤 **JDK 24(JEP 490)**에서 Non-Generational ZGC가 완전히 제거되어 `-XX:+UseZGC`만으로 동작합니다.
{: .prompt-info }

## 1. 약한 세대 가설과 Reachability 및 Safepoint·TTSP 원리

HotSpot JVM 가비지 컬렉터는 **약한 세대 가설(Weak Generational Hypothesis)**에 기반합니다. 대다수 객체는 요청 처리가 끝나면 곧바로 수명을 다하고, Old 세대 객체가 Young 세대 객체를 참조하는 비율은 매우 낮습니다. 이 성질 덕분에 힙을 Young과 Old로 나누어 단명 객체가 몰린 Young만 짧고 자주 회수하는 방식이 전체 힙 스캔보다 훨씬 효율적입니다. 힙 세대가 Metaspace·네이티브 메모리와 어떻게 나뉘는지는 [JVM 런타임 메모리 구조와 OOM 유형 정리](/posts/jvm-runtime-memory-areas-and-oom-types/)에서 확인할 수 있습니다.

생존 객체 판별은 순환 참조에 취약한 참조 카운팅 대신 **도달 가능성 분석(Reachability Analysis)**을 씁니다. 스레드 스택의 지역 변수, `static` 필드, 활성 JNI 전역 참조, 모니터 락 보유 객체 등을 **GC Root**로 삼아 참조 그래프를 탐색하고, 도달 불가능한 객체를 회수 대상으로 분류합니다.

루트 스캔과 객체 이동을 안전하게 수행하려면 모든 애플리케이션 스레드를 멈추는 **Stop-The-World(STW)**가 필요합니다. HotSpot은 JIT 컴파일러가 참조 위치 지도(**OopMap**)를 기록한 **Safepoint**(메서드 호출·반환, 예외 핸들러, 루프 백엣지, JNI 복귀 지점)에 각 스레드가 도달할 때까지 대기합니다. 실무에서는 GC 자체보다 모든 스레드가 Safepoint에 모이는 시간인 **Time-To-Safepoint(TTSP)**가 지연 스파이크의 주원인인 경우가 많습니다. `int` 기반 긴 Counted Loop(기본적으로 Safepoint Poll 생략), `MappedByteBuffer` 메이저 페이지 폴트, JNI Critical Section에 스레드 하나라도 묶이면 나머지 전체 스레드가 대기합니다.

## 2. G1GC의 Region 구조, RSet, SATB Write Barrier와 Mixed GC

Java 9+ 기본 컬렉터인 **G1GC(Garbage-First)**는 힙을 1MB~32MB 고정 크기(2의 거듭제곱, 약 2,048개 목표)의 논리적 **Region**으로 분할해 Eden, Survivor, Old, Humongous 역할을 동적 배정합니다.

Young GC 때 Old 전체를 스캔하지 않기 위해 G1GC는 512바이트 단위 **Card Table**과 Region별 역방향 참조 목록인 **Remembered Set(RSet)**을 유지합니다. 객체 필드에 참조를 대입할 때 **Post-Write Barrier**가 교차 Region 참조(Old→Young) 카드를 Dirty로 표시하고, 백그라운드 Refinement 스레드가 이를 대상 Region의 RSet에 반영합니다. 덕분에 Young GC는 RSet만 스캔하면 되지만, 참조가 몰리는 핫스팟 Region은 RSet이 Sparse→Fine→Coarse로 거칠어지며 네이티브 메모리와 스캔 비용이 증가합니다.

동시 마킹 정확성은 **SATB(Snapshot-At-The-Beginning) Pre-Write Barrier**가 보장합니다. 마킹 도중 기존 참조가 덮어쓰이면 직전 참조를 스레드 로컬 SATB 버퍼에 기록해 마킹 시작 시점의 생존 스냅샷을 보존하므로, Remark STW에서 전체 힙을 재스캔하지 않고 버퍼만 짧게 정리합니다.

```mermaid
flowchart TD
    A["Young GC (Eden·Survivor 회수)"] --> B{"Old 점유율 >= IHOP?"}
    B -->|"미달"| A
    B -->|"도달"| C["Concurrent Mark (SATB 배리어)"]
    C --> D["Remark · Cleanup (가비지 비율 산출)"]
    D --> E["Mixed GC (Young + 고가비지 Old 회수)"]
```

수집은 세 단계로 맞물립니다. 평소 짧은 STW **Young GC**를 수행하다가 Old 점유율이 **Adaptive IHOP(초기값 45%)**에 도달하면 Young GC에 Initial Mark를 편승시켜 **Concurrent Mark**를 시작합니다. Remark·Cleanup 후 생존율이 `-XX:G1MixedGCLiveThresholdPercent`(기본 85%) 이하인 Old Region을 가비지 비율 순으로 선별해 Young과 함께 비우는 **Mixed GC**를 수행하며, 회수 가능 가비지가 `-XX:G1HeapWastePercent`(기본 5%) 이하가 되면 종료합니다.

`-XX:MaxGCPauseMillis`(기본 200ms)는 하드 리밋이 아닌 **소프트 목표치**입니다. 이 값을 10~20ms처럼 과도하게 낮추면 G1GC가 Young 영역을 극단적으로 줄여 Young GC가 빈발하고 조기 승격이 쌓이면서 결국 **Evacuation Failure(`To-space exhausted`)**와 장시간 Full GC로 이어집니다.

## 3. Generational ZGC의 Colored Pointer, Load·Store Barrier와 동시 재배치

G1GC는 객체 재배치(Evacuation)를 STW 안에서 수행하므로 힙과 Live Set이 커질수록 정지 시간이 늘어납니다. 기존 단일 세대 ZGC는 객체 이동까지 동시 처리해 서브 밀리초 STW를 달성했지만, 매번 전체 힙을 스캔해 고할당 서비스에서는 CPU와 메모리 부담이 컸습니다.

**Generational ZGC**는 ZGC에 Young/Old 세대를 결합해 단명 객체를 Young에서 가볍게 회수합니다. **JDK 21(JEP 439)**에서 `-XX:+UseZGC -XX:+ZGenerational`로 도입되었고, **JDK 23(JEP 474)**에서 기본 모드가 되었으며, **JDK 24(JEP 490)**에서 Non-Generational ZGC가 완전히 제거되었습니다. JDK 24 및 **JDK 25 LTS**에서는 `-XX:+UseZGC`만으로 Generational ZGC가 동작하며, `-XX:-ZGenerational`이 남아 있으면 JVM 기동이 실패합니다.

핵심 기제는 **Colored Pointer**, **Load Barrier**, **Store Barrier**, **Concurrent Relocation**입니다. ZGC는 64비트 참조 포인터 상위 비트에 마킹·재배치·세대 색상 정보를 인코딩합니다. 단일 세대 ZGC는 가상 메모리 멀티매핑 때문에 `top`/`ps`의 RSS가 3배 부풀려 보이는 문제가 있었지만, Generational ZGC는 배리어에서 비트 시프트·마스크로 색상을 제거해 멀티매핑 의존과 RSS 왜곡을 없앴습니다.

```mermaid
flowchart TD
    A["GC 페이즈 전환 (서브 ms STW)"] --> B["동시 마킹 · 재배치 ZPage 선정"]
    B --> C["애플리케이션 참조 읽기 (Load Barrier)"]
    C -->|"정상 색상 (Fast Path)"| D["객체 필드 즉시 접근"]
    C -->|"재배치 필요 (Slow Path)"| E["객체 복사 · Forwarding Table 갱신 · Self-Healing"]
```

참조를 읽을 때 **Load Barrier**가 색상을 검사해 정상 상태면 즉시 접근합니다(Fast Path). 재배치 대상 ZPage라면 Slow Path에서 Forwarding Table을 조회해 객체를 복사하거나 새 주소를 얻고, 힙의 옛 포인터를 새 주소와 정상 색상으로 원자적(CAS) 덮어쓰기(**Self-Healing**)합니다. 또한 단일 세대 ZGC와 달리 **Store Barrier**가 참조 쓰기 시 페이지 단위 Remembered Set(Old→Young)과 SATB 마킹 비트를 동시 갱신합니다. 스레드 스택 루트 스캔도 JEP 376 스레드 로컬 핸드셰이크로 동시 처리되므로, STW는 페이즈 전환(`Pause Mark Start`, `Pause Mark End`, `Pause Relocate Start`)에만 국한되어 힙 크기와 무관하게 1ms 미만으로 유지됩니다.

## 4. G1GC와 Generational ZGC 비교 및 워크로드별 선택 기준

두 컬렉터는 **최대 처리량·저비용(G1GC)**과 **서브 밀리초 저지연(Generational ZGC)** 사이의 트레이드오프입니다.

| 비교 항목 | G1GC (기본값) | Generational ZGC |
| :--- | :--- | :--- |
| **STW 정지** | 수십~200ms (`MaxGCPauseMillis` 목표) | 1ms 미만 (힙·Live Set 무관) |
| **재배치** | STW 내 동기 복사 | 애플리케이션과 동시 재배치 |
| **배리어 비용** | Post-Write + SATB (낮음) | Load + Store Barrier (높음) |
| **처리량** | 높음 | G1GC 대비 소폭 낮음 |
| **리소스 여유** | 낮음~보통 (RSet 메모리) | 높음 (20~30%+ 힙·여유 CPU) |
| **JDK 활성화** | 기본 (`-XX:+UseG1GC`) | JDK 21: `-XX:+UseZGC -XX:+ZGenerational`<br/>JDK 23: `-XX:+UseZGC` (기본)<br/>JDK 24~25: `-XX:+UseZGC` (단일 모드) |
| **장애 모드** | Humongous 단편화, Full GC | Allocation Stall (힙·CPU 부족) |
| **적합 용도** | 일반 API, 배치, 소형(≤2GB) | 엄격한 p99 API, 캐시, 대형 힙(4GB+) |

**언제 Generational ZGC를 쓰지 말아야 하는가**를 먼저 확인해야 합니다. 메모리 1~2GB·CPU 1~2 vCPU 소형 컨테이너에서는 ZGC 동시 스레드가 애플리케이션과 CPU를 경합하고, Kubernetes `limits.cpu`로 CFS 스로틀링이 걸리면 지연이 악화됩니다. 정산·ETL처럼 p99보다 완료 시간이 중요한 배치도 G1GC(또는 Parallel GC)가 유리합니다. 반면 힙 4GB 이상, CPU 여유 20~30% 이상, 150ms Mixed GC가 SLA 위반으로 이어지는 실시간 API·캐시에서는 Generational ZGC 효과가 큽니다.

## 5. G1GC Humongous 할당과 ZGC Allocation Stall 대응 전략

G1GC의 대표 함정은 **Humongous Object 할당**입니다. 단일 객체(대형 `byte[]`, 거대한 JSON 직렬화 버퍼 등)가 Region 크기의 50%를 넘으면 Eden을 건너뛰고 연속된 Old Region(Humongous Region)에 직접 할당됩니다. 이 할당이 잦아지면 내부 단편화와 연속 공간 부족으로 조기 Concurrent Mark나 수 초짜리 **Full GC**가 발생합니다. 대형 페이로드는 `InputStream`이나 Jackson `JsonParser`로 스트리밍 파싱해 할당 크기를 쪼개고, 불가피하다면 `-XX:G1HeapRegionSize`를 8MB~16MB로 키워 50% 임계치 아래로 내립니다.

Generational ZGC의 대표 장애는 **Allocation Stall**입니다. 피크 트래픽에서 초당 할당률(MB/s)이 ZGC 동시 회수 속도를 추월해 빈 ZPage가 바닥나면 할당 스레드가 강제로 블로킹됩니다. 이를 막으려면 Live Set 대비 **20~30% 이상 힙 헤드룸**을 확보하고, 평시 메모리 반환과 스파이크 버퍼를 동시에 얻고 싶다면 `-Xmx`보다 낮게 **`-XX:SoftMaxHeapSize`**를 지정합니다. 또한 CFS CPU 스로틀링을 피할 CPU 여유와 `-XX:ConcGCThreads` 설정을 점검합니다. Java 21 가상 스레드 환경에서 ZGC와 무관한 지연이 겹친다면 [Java 21 가상 스레드 동작 원리와 Carrier Pinning 대응](/posts/java-21-virtual-threads-carrier-pinning-guide/)의 스레드 진단과 교차 확인합니다.

## 6. Unified GC 로그와 jcmd·jstat으로 런타임 상태 진단하기

컬렉터 전환 전후에는 APM 평균 응답 시간 대신 **Unified GC Logging(`-Xlog`)**, `jcmd`, `jstat`으로 TTSP, 정지 분포, 스톨 여부를 직접 대조합니다.

```bash
# 1. JDK 21 LTS: Generational ZGC + GC/Safepoint 로그 로테이션
java -Xms4g -Xmx4g \
  -XX:+UseZGC -XX:+ZGenerational \
  -Xlog:gc*,safepoint:file=/var/log/app/gc.log:time,uptime,level,tags:filecount=5,filesize=20m \
  -jar app.jar

# 2. JDK 24 / JDK 25 LTS (-XX:+ZGenerational 없이 기본 Generational ZGC)
java -Xms4g -Xmx4g -XX:SoftMaxHeapSize=3g \
  -XX:+UseZGC \
  -Xlog:gc*,safepoint:file=/var/log/app/gc.log:time,uptime,level,tags:filecount=5,filesize=20m \
  -jar app.jar
```

실행 중인 JVM의 플래그와 힙 상태는 재기동 없이 다음 명령으로 조회합니다.

```bash
jcmd <pid> VM.flags       # 최종 적용된 GC·힙·Region 플래그 확인
jcmd <pid> GC.heap_info   # 세대별 힙 용량·사용량·Metaspace 요약
jstat -gcutil <pid> 1000  # 1초 단위 세대별 점유율 및 GC 누적 관측
```

로그에서는 세 가지를 확인합니다. 첫째, `safepoint` 로그의 `Reaching safepoint`(TTSP)와 `At safepoint`를 분리해 TTSP 병목을 가립니다. 둘째, G1GC에서 `G1 Humongous Allocation`, `To-space exhausted`, `Pause Full` 빈도를 점검합니다. 셋째, Generational ZGC에서 `Allocation Stall` **0건** 여부와 `gc,phases` 정지 시간을 확인합니다.

```text
# Unified Logging 진단 시 확인할 대표 패턴 예시
[124.512s][info][safepoint] Safepoint "G1CollectForAllocation", Time since last: 2150ms, Reaching safepoint: 0.42ms, At safepoint: 18.75ms, Total: 19.17ms
[128.904s][info][gc       ] GC(42) Minor Collection (Allocation Rate) 2048M(50%)->612M(15%) 14.210ms
[128.904s][info][gc,phases] GC(42) Y: Pause Mark Start 0.041ms
[128.918s][info][gc,phases] GC(42) Y: Pause Relocate Start 0.058ms
```

위 ZGC 로그에서 `14.210ms`는 동시 수집 전체 시간이며, 실제 STW는 `Pause Mark Start`(0.041ms)와 `Pause Relocate Start`(0.058ms)뿐입니다.

## 7. 운영 환경 GC 전환·튜닝 체크리스트와 정리

> 주의: `-XX:MaxGCPauseMillis`를 과도하게 낮추거나 CPU 제한이 빡빡한 소형 컨테이너에 Generational ZGC를 적용하면 Evacuation Failure나 Allocation Stall로 p99 지연이 악화됩니다. 반드시 스테이징 부하 테스트에서 Unified GC 로그를 검증한 뒤 반영합니다.
{: .prompt-warning }

운영 적용 전 아래 다섯 항목을 점검합니다.

- [ ] **기준선 계측**: `-Xlog:gc*,safepoint`로 p99 지연, `Reaching safepoint`(TTSP) 최대치, 할당률(MB/s)을 기록했는가?
- [ ] **힙 고정과 컨테이너 여유**: `-Xms`와 `-Xmx`를 동일하게 맞추고(ZGC는 `-XX:SoftMaxHeapSize` 병행) 네이티브 메모리(Metaspace·Direct Buffer·RSet) 여유를 남겼는가?
- [ ] **G1GC 이상 징후 점검**: `G1 Humongous Allocation`, `To-space exhausted`, `Pause Full` 발생 시 스트리밍 처리나 `-XX:G1HeapRegionSize` 조정을 검토했는가?
- [ ] **ZGC 인프라 조건 검증**: 힙 4GB+, Live Set 대비 20~30%+ 헤드룸, CFS 스로틀링 없는 CPU, 피크 부하 `Allocation Stall` 0건을 확인했는가?
- [ ] **JDK 24/25 플래그 정리**: 업그레이드 시 제거된 `-XX:-ZGenerational`과 폐기 대상 `-XX:+ZGenerational`을 스크립트에서 정리했는가?

GC 선택은 유행이 아니라 지연시간 예산과 인프라 여유에 맞춘 트레이드오프입니다. Unified 로그와 `jcmd`로 TTSP·Humongous·STW 원인을 분리한 뒤 워크로드에 맞는 컬렉터를 고릅니다.

### 참고 자료

{% linkpreview "https://openjdk.org/jeps/439" %}
{% linkpreview "https://openjdk.org/jeps/474" %}
{% linkpreview "https://openjdk.org/jeps/490" %}
{% linkpreview "https://docs.oracle.com/en/java/javase/21/gctuning/introduction-to-garbage-collection-tuning.html" %}
