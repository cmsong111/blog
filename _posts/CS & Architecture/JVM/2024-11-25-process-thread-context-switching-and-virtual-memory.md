---
title: "JVM 프로세스와 OS 스레드의 메모리 격리 및 컨텍스트 스위칭 비용"
description: "리눅스 task_struct, 다단계 페이지 테이블과 TLB·PCID, CPU 캐시 오염, cgroup 스로틀링, 스레드 풀과 Virtual Threads, 커널 진단 명령을 정리합니다."
date: 2024-11-25 12:00:00 +0900
tags: [java, linux, concurrency, performance, backend]
alt_url: /en/posts/process-thread-context-switching-and-virtual-memory/
mermaid: true
---

> 리눅스 위에서 동작하는 JVM 프로세스와 OS 스레드의 메모리 구조, 컨텍스트 스위칭과 캐시·TLB 비용, cgroup 제약, 그리고 `pidstat`·`perf`·`/proc` 진단 방법을 정리합니다.

> 본 문서는 Linux Kernel 6.x (cgroup v2) 및 Java 21 (HotSpot JVM) 공식 동작을 기준으로 정리했습니다.
{: .prompt-info }

## 1. JVM 장애를 커널 레이어까지 함께 봐야 하는 이유

Spring Boot 서버를 운영하다 보면 애플리케이션 로그와 JVM 메트릭만으로는 원인이 잡히지 않는 장애를 마주칩니다. 대표적으로 두 가지 패턴이 있습니다. 첫째는 CPU 사용률이 90% 이상인데 초당 처리량(RPS)은 정체되고 지연 시간만 늘어나는 현상입니다. 둘째는 힙 그래프에 여유가 있는데 `OutOfMemoryError`나 힙 덤프 없이 컨테이너가 `Exit Code 137`로 갑자기 종료되는 상황입니다.

HotSpot JVM은 리눅스 커널 위에서 도는 하나의 사용자 공간(User Space) 프로세스이므로 `-Xmx`, GC 로그, 스레드 덤프만 봐서는 원인의 절반밖에 보이지 않습니다. 애플리케이션이 생성하는 플랫폼 스레드, 힙·네이티브 메모리 할당, 소켓 I/O, 컨테이너 자원 제한은 모두 리눅스 스케줄러, 가상 메모리 서브시스템(MMU·페이지 테이블), cgroup 제어기를 거쳐 실행됩니다.

예를 들어 트래픽 급증에 대비해 스레드 풀을 수천 개로 늘리면 힙 밖의 네이티브 스택(`-Xss`)이 기가바이트 단위로 커질 뿐 아니라, 커널 스케줄러가 스레드를 번갈아 올리는 과정에서 L1/L2 CPU 캐시가 계속 비워집니다. 겉으로는 CPU가 바쁘게 일하는 듯 보이지만 실제로는 비즈니스 로직 대신 스케줄링과 메모리 재적재에 사이클을 낭비하는 상태가 됩니다. 반대로 컨테이너에 좁은 CPU quota를 걸어 두면 평균 CPU가 40%대여도 주기적 스로틀링 때문에 p99 지연이 수백 밀리초씩 튑니다.

이 글에서는 `task_struct`와 주소 공간 공유, 컨텍스트 스위칭의 캐시·TLB·PCID 비용, 다단계 페이지 테이블과 OOM Killer, cgroup v2 스로틀링과 스레드 풀·Virtual Threads 선택 기준, 그리고 커널 진단 명령까지 한 번에 정리합니다. 리눅스 기초 개념부터 먼저 정리하고 싶다면 [프로세스 생명주기와 상태 코드](/posts/linux-process-lifecycle-states-zombie-orphan/), [페이지 캐시·스왑·OOM 기초](/posts/linux-page-cache-swap-oom-and-load-average/), [컨테이너의 namespaces·cgroups v2·OverlayFS](/posts/linux-namespaces-cgroups-v2-overlayfs-containers/)를 함께 참고할 수 있습니다.

## 2. Linux task_struct와 JVM 프로세스·OS 스레드 메모리 구조

리눅스 커널은 실행 단위를 모두 `task_struct`로 표현합니다. JVM을 기동하면 커널은 `task_struct`와 독립 가상 주소 공간을 나타내는 `mm_struct`를 생성합니다. 이 공간에 Code, Data, 네이티브 힙, JVM 힙, Metaspace, 공유 라이브러리, 스레드 스택이 배치됩니다.

반면 HotSpot의 일반 플랫폼 스레드(`java.lang.Thread`)는 리눅스 NPTL(`pthread`)을 통해 커널 스레드(LWP)와 **1:1로 매핑**됩니다. 생성 시 `clone()` 시스템 콜에 `CLONE_VM`, `CLONE_FILES`, `CLONE_SIGHAND`, `CLONE_THREAD` 플래그를 넘겨 부모 프로세스의 `mm_struct`(주소 공간·페이지 테이블), 열린 파일 디스크립터, 스레드 그룹(TGID)을 공유합니다.

따라서 같은 JVM 내 스레드는 **Code·Data·JVM Heap·Metaspace·열린 FD**를 복사 없이 공유하고, 각자의 **호출 스택(`-Xss` + Guard Page), CPU 레지스터(PC·SP 포함), TLS**만 독립 보유합니다. JVM 내부 메모리 영역과 Java OOM 유형은 [JVM 런타임 메모리 구조와 OOM 유형별 원인 분석](/posts/jvm-runtime-memory-areas-and-oom-types/)에서 별도로 다뤘습니다.

| 구분 | OS 프로세스 (JVM) | OS 스레드 (Java 플랫폼 스레드) |
| :--- | :--- | :--- |
| **커널 표현** | 독립 `task_struct` + 독립 `mm_struct` | 독립 `task_struct` + 부모 `mm_struct` 공유 |
| **역할** | 메모리·FD·시그널 격리 단위 | CPU 실행·스케줄링 단위 |
| **공유 영역** | 없음 (IPC 필요) | Code, Data, JVM Heap, Metaspace, 열린 FD |
| **독립 영역** | 전체 주소 공간과 레지스터 | 스택(`-Xss` + Guard Page), 레지스터, PC, TLS |
| **전환 비용** | 페이지 테이블 교체로 높음 | 주소 공간 공유로 상대적 낮음 |

힙과 커넥션 풀을 IPC 없이 공유하는 점은 멀티 스레드의 강점이지만, 공유 상태의 락 경합과 스레드 수에 비례하는 `task_struct`·네이티브 스택 비용이 트레이드오프로 따릅니다.

## 3. 컨텍스트 스위칭의 직접·간접 비용과 CPU 캐시·TLB 동작

실행 가능한 스레드(`TASK_RUNNING`)가 사용 가능한 코어 수를 넘으면 리눅스 스케줄러(Kernel 6.6+ EEVDF, 이전 CFS)가 CPU를 나눠 배정하며 **컨텍스트 스위칭**이 발생합니다.

- **자발적 스위칭(Voluntary, `cswch/s`)**: I/O 대기, 락 획득 대기, `Thread.sleep()` 등으로 스레드가 스스로 CPU를 반납하는 경우입니다. I/O 중심 웹 서버에서는 자연스럽게 높습니다.
- **비자발적 스위칭(Nonvoluntary, `nvcswch/s`)**: 타임 슬라이스 만료나 우선순위 선점으로 강제 교체되는 경우입니다. `nvcswch/s` 급증은 코어 대비 실행 가능 스레드가 과도하다는 신호입니다.

```mermaid
flowchart TD
    A["Thread A 실행 (유저 모드)"] -->|"타임 슬라이스 만료 / I/O 대기"| B["커널 모드 전환 및 레지스터 저장"]
    B --> C["스케줄러 다음 task_struct 선택"]
    C --> D["Thread B 레지스터·스택 복원"]
    D -->|"L1/L2 캐시 미스·파이프라인 플러시"| E["Thread B 실행 (워킹셋 재적재)"]
```

**직접 비용**은 유저↔커널 모드 전환 후 레지스터와 스택 포인터를 `task_struct`에 저장·복원하는 시간으로 최신 CPU에서 수 마이크로초(µs) 수준입니다. 실제 병목은 전환 직후 발생하는 **간접 비용**입니다.

첫째, **L1/L2 CPU 캐시 오염(Cache Pollution)**입니다. 새 스레드가 코어에 올라오면 기존 스레드의 핫 캐시 라인(L1 약 1ns, L2 약 3~5ns)이 밀려납니다. 원래 스레드가 다시 실행될 때 Cold Miss가 나며 메인 RAM(수십~100ns)에서 데이터를 재적재해야 하고, 분기 예측기와 파이프라인도 흔들립니다.

둘째, **TLB(Translation Lookaside Buffer) 무효화**입니다. 서로 다른 프로세스 전환 시 페이지 테이블 기준 레지스터(`CR3`)가 바뀌며 TLB가 영향을 받습니다. 최신 x86-64의 **PCID**와 ARM64의 **ASID**는 TLB 엔트리에 주소 공간 태그를 붙여 전체 플러시를 줄이지만 태그 수는 제한적이며 KPTI 비용도 남습니다. 같은 JVM 내 스레드 전환은 `mm_struct`를 공유해 `CR3` 교체를 피하지만, L1/L2 캐시 오염과 코어 이동(`cpu-migrations`) 비용은 그대로 치릅니다.

## 4. 다단계 페이지 테이블, 요구 페이징, 그리고 OOM Killer

리눅스는 프로세스마다 가상 주소 공간을 부여하고, 하드웨어 **MMU**가 가상 주소를 물리 프레임으로 변환합니다. 64비트 x86-64는 4KB 페이지를 효율적으로 관리하기 위해 **4단계 페이지 테이블(PGD → P4D/PUD → PMD → PTE)**을 사용하며, 미사용 구간의 하위 테이블은 할당하지 않습니다.

```mermaid
flowchart TD
    A["CPU가 가상 주소 접근"] --> B["MMU가 TLB 캐시 조회"]
    B -->|"TLB Hit"| C["물리 RAM 프레임 즉시 접근"]
    B -->|"TLB Miss"| D["다단계 페이지 테이블 탐색"]
    D -->|"매핑 없음 (Page Fault)"| E["커널 프레임 할당 또는 스왑 읽기"]
```

TLB 미스 시 MMU가 다단계 테이블을 탐색하고, 물리 프레임 매핑이 없으면 **페이지 폴트**가 발생합니다. 리눅스는 실제 접근(First Touch) 시점에 물리 메모리를 붙이는 **요구 페이징(Demand Paging)**으로 동작하므로, `-Xmx4g`로 기동해도 즉시 RAM 4GB를 쓰지 않습니다. 따라서 가상 예약 크기 **`VSZ`**보다 실제 물리 점유량인 **`RSS`**를 봐야 합니다.

- **Minor Page Fault**: 여유 RAM 프레임이나 페이지 캐시만 연결하며 디스크 I/O가 없어 마이크로초 단위로 끝납니다. 기동 직후 힙 워밍업 구간에서 발생하며 `-XX:+AlwaysPreTouch`로 사전 매핑할 수 있습니다.
- **Major Page Fault**: 디스크 스왑이나 파일에서 페이지를 읽어 와야 하므로 수 밀리초 이상 멈춥니다.

리눅스는 메모리 오버커밋을 허용합니다. JVM 힙(`-Xmx`)에 Metaspace, CodeCache, Direct Buffer, 스레드 스택(`-Xss`), GC·JNI 네이티브 영역을 합친 전체 `RSS`가 호스트나 컨테이너 cgroup 한도(`memory.max`)를 넘으면 **OOM Killer**가 작동합니다. 커널은 메모리 비중과 `oom_score_adj`로 **`oom_score`**를 계산해 최고점 프로세스에 **`SIGKILL(9)`**을 보냅니다. JVM은 힙 덤프나 `OutOfMemoryError` 없이 즉시 종료되며 **`Exit Code 137`**(`128 + 9`)이 남습니다.

## 5. 컨테이너 cgroup CPU 스로틀링과 JVM 스레드 풀·Virtual Threads 선택

컨테이너 환경에서는 호스트 코어 수보다 **cgroup v2 CPU quota**(`/sys/fs/cgroup/cpu.max`)가 지연 시간에 직결됩니다. Kubernetes `limits.cpu: "2"`는 보통 `200000 100000`(100ms 주기당 200ms CPU 시간)으로 설정됩니다. 16코어 호스트에서 JVM 워커·GC·JIT 스레드 10개가 동시에 깨어나 20ms 동안 실행되면 200ms quota를 20ms 만에 소진하고, 커널은 **남은 80ms 동안 컨테이너의 모든 스레드를 정지(Throttle)**시킵니다. 평균 CPU가 40~50%인데 p99 지연이 100ms 단위로 튄다면 이 스로틀링이 원인입니다.

Java 11 이후 HotSpot은 `-XX:+UseContainerSupport`로 cgroup 한도를 읽어 `availableProcessors()`와 GC·`ForkJoinPool` 크기를 정합니다. 소수점 CPU 제한이나 버스트 워크로드에서 예측 가능성이 필요하면 `-XX:ActiveProcessorCount`로 명시하는 편이 안전합니다.

이 제약을 기준으로 실행 모델을 고르면 판단이 명확해집니다.

- **CPU 바운드 풀**: 연산 위주 작업은 유효 코어 수 `N` 또는 `N + 1`로 제한해야 `nvcswch/s`와 캐시 미스를 막습니다.
- **I/O 바운드 풀**: 대기가 긴 전통적 블로킹 서버는 `N × (1 + 대기/연산)`을 출발점으로 삼되 부하 테스트로 포화 지점을 검증합니다.
- **Java 21 Virtual Threads**: 사용자 공간 Continuation을 소수의 캐리어 스레드(`ForkJoinPool`)에 마운트·언마운트하므로 블로킹 I/O 시 커널 컨텍스트 스위칭과 1MB 스택 예약을 피합니다. 세부 동작과 피닝 대응은 [Java 21 Virtual Threads 내부 동작과 Carrier Pinning 대응 가이드](/posts/java-21-virtual-threads-carrier-pinning-guide/)에서 정리했습니다.

| 실행 모델 | 적합한 워크로드 | 권장 규모 | 주요 커널·메모리 비용 |
| :--- | :--- | :--- | :--- |
| **플랫폼 풀 (CPU 바운드)** | 암호화, 압축, 집중 연산 | 유효 코어 `N` ~ `N + 1` | 초과 시 `nvcswch/s`·캐시 미스 급증 |
| **플랫폼 풀 (I/O 바운드)** | 전통적 JDBC/HTTP 서버 | 부하 테스트 상한 (수십~수백) | 스레드당 `-Xss` 스택, OS 스케줄링 |
| **Virtual Threads (Java 21+)** | 고동시성 블로킹 I/O | 캐리어는 코어 기반, 요청당 생성 | 힙 청크 스택, 커널 전환 최소화 |

**쓰지 말아야 할 조건**도 분명합니다. CPU 집약 작업에 Virtual Threads를 쓰면 I/O 대기 없이 스케줄링 오버헤드만 늘어 플랫폼 풀(`N` ~ `N + 1`)보다 불리합니다. 또한 Java 21에서 `synchronized` 블록이나 JNI 내부의 긴 블로킹 I/O는 캐리어 **피닝(Pinning)**을 유발합니다. Virtual Threads를 도입하더라도 DB 커넥션 풀 등 다운스트림 보호를 위해 `Semaphore`로 동시성을 반드시 제한해야 합니다.

## 6. pidstat·vmstat·perf·/proc으로 커널 병목 진단하기

성능 저하나 예기치 않은 종료가 발생하면 JVM 옵션을 바꾸기 전에 리눅스 커널 지표부터 확인합니다.

```bash
# 1. 프로세스별 자발적(cswch/s)·비자발적(nvcswch/s) 컨텍스트 스위칭 측정
pidstat -w -p <JVM_PID> 1 5

# 2. 시스템 실행 큐(r), 컨텍스트 스위칭(cs), 스왑 인/아웃(si/so) 확인
vmstat 1 5

# 3. 하드웨어 카운터 기반 캐시 미스·TLB 미스·코어 이동 측정
perf stat -e context-switches,cpu-migrations,L1-dcache-load-misses,dTLB-load-misses \
  -p <JVM_PID> -- sleep 10

# 4. 가상/물리 메모리(VSZ/RSS), 스레드 수, 누적 컨텍스트 스위칭 조회
grep -E "VmSize|VmRSS|RssAnon|Threads|ctxt_switches" /proc/<JVM_PID>/status

# 5. cgroup v2 CPU 스로틀링 및 OOM Kill 누적 횟수 확인 (컨테이너 내부)
cat /sys/fs/cgroup/cpu.stat
cat /sys/fs/cgroup/memory.events

# 6. 커널 로그에서 OOM Killer 강제 종료 기록 확인 (호스트 권한)
dmesg -T | grep -i -E "killed process|out of memory"
```

| 의심 증상 | 확인 명령 | 주목할 지표 | 해석 및 다음 조치 |
| :--- | :--- | :--- | :--- |
| CPU 높은데 처리량 정체 | `pidstat -w`, `vmstat` | `nvcswch/s` 급증, `r` > 코어 수 | 실행 스레드 과다. 스레드 풀 축소 |
| 멀티 스레드 확장성 저하 | `perf stat` | `L1-dcache-load-misses`, `dTLB-load-misses`, `cpu-migrations` | 캐시 오염·코어 이동 과다. 스레드·락 점검 |
| 평균 CPU 낮은데 p99 급등 | `/sys/fs/cgroup/cpu.stat` | `nr_throttled`, `throttled_usec` 증가 | cgroup quota 소진. `limits.cpu` 상향·제거 |
| `-Xmx` 여유인데 `Exit 137` | `/proc/<PID>/status`, `memory.events`, `dmesg` | `VmRSS` >> `-Xmx`, `oom_kill` > 0 | 네이티브 메모리 폭증. `jcmd VM.native_memory` |
| GC STW가 수 초씩 멈춤 | `vmstat` | `si`, `so` > 0 | 스왑으로 Major Page Fault 연쇄. 스왑 차단 |

`cswch/s`는 I/O 서버에서 원래 높게 나오므로 **`nvcswch/s` 급증과 `vmstat` 실행 큐 `r`이 유효 코어 수의 2배를 넘는지**를 핵심 신호로 봅니다. `VmRSS`가 `-Xmx`를 크게 웃돌면 힙 덤프 대신 `jcmd <JVM_PID> VM.native_memory summary`로 스택·Metaspace·Direct Buffer를 분해합니다.

## 7. 운영 환경 함정과 실무 점검 체크리스트

> 스레드 풀을 수천 개로 열거나, 스왑(Swap)과 과도하게 좁은 CPU `limits`를 방치하면 CPU 스레싱, 초 단위 GC STW, 주기적 p99 급등으로 이어집니다.
{: .prompt-warning }

**첫째, 스레드 풀 과다 설정과 `-Xss` 스택 폭증입니다.** 64비트 리눅스 기본 `-Xss`는 1MB이므로 스레드 2,000개만 활성화되어도 스택만으로 최대 2GB의 `RSS`를 쓰고 `nvcswch/s`와 캐시 미스가 급증하는 **스레싱**이 나타납니다. 모든 플랫폼 풀에 상한을 두고, 깊은 재귀가 없다면 부하 테스트 후 `-Xss512k` 조정을 검토합니다.

**둘째, 스왑 활성화와 THP(Transparent Huge Pages) 파편화입니다.** 유휴 힙 페이지가 스왑으로 내려간 상태에서 GC 마킹이 전체 힙을 훑으면 **Major Page Fault**가 연쇄 발생해 30ms짜리 STW가 수 초로 늘어납니다. 또한 `transparent_hugepage=always` 설정은 2MB 연속 메모리 확보를 위한 동기 압축(defrag) 지연을 유발할 수 있습니다. 운영 노드는 스왑을 끄고(`swapoff -a`), `-Xmx`를 컨테이너 메모리 한도의 **70~75% 이내**로 유지합니다.

**셋째, 보수적인 Kubernetes CPU `limits` 설정입니다.** JVM은 기동·JIT 컴파일·GC 시점에 짧은 멀티코어 버스트가 발생합니다. `500m`~`1000m`처럼 좁은 `limits.cpu`를 걸면 `nr_throttled`가 매 주기 쌓이며 꼬리 지연이 무너집니다. CPU `limits`가 필수인 환경이라면 `cpu.stat` 스로틀 비율을 알람 지표로 관리합니다.

- [ ] JVM 힙뿐 아니라 프로세스 전체 `VmRSS`(컨테이너 Working Set)를 모니터링하고 있는가?
- [ ] 부하 테스트 중 `pidstat -w`와 `vmstat`으로 `nvcswch/s` 급증과 실행 큐(`r`) 포화를 확인했는가?
- [ ] 플랫폼 스레드 풀에 상한을 두고, Virtual Threads 사용 시 다운스트림 제한과 피닝을 점검했는가?
- [ ] JVM 호스트·컨테이너에서 스왑이 비활성화되어 있고 `-Xmx`가 메모리 한도의 70~75% 이내인가?
- [ ] `/sys/fs/cgroup/cpu.stat`의 `nr_throttled`·`throttled_usec` 추이를 관측하고 있는가?

### 참고 자료

{% linkpreview "https://docs.kernel.org/scheduler/sched-design-CFS.html" %}
{% linkpreview "https://docs.kernel.org/admin-guide/cgroup-v2.html" %}
{% linkpreview "https://openjdk.org/jeps/444" %}
