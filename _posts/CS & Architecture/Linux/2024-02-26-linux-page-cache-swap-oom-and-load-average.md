---
title: "리눅스 페이지 캐시·스왑·OOM 기초와 Load Average 해석"
description: "free -h에서 free 대신 available을 읽어야 하는 이유, 페이지 캐시와 Dirty Page writeback, vm.swappiness와 OOM Killer 동작, 그리고 R·D 상태를 모두 포함하는 리눅스 Load Average 해석을 정리합니다."
date: 2024-02-26 12:00:00 +0900
tags: [linux, performance, monitoring, troubleshooting]
alt_url: /en/posts/linux-page-cache-swap-oom-and-load-average/
mermaid: true
---

> 리눅스 서버에서 `free -h`를 쳤을 때 `free` 메모리가 100MB밖에 안 남아 당황하거나, CPU 사용률이 20%인데 `Load Average`가 12를 넘겨 원인을 헤매는 일은 운영 현장에서 매우 흔합니다. 리눅스의 페이지 캐시와 `available` 메모리 계산, 스왑과 OOM Killer 기초, 그리고 리눅스 특유의 `Load Average` 정의를 정리합니다.

> 본 문서는 Linux Kernel 6.x (`procps-ng` `free`, `/proc/meminfo`, `/proc/loadavg`) 환경을 기준으로 정리했습니다.
{: .prompt-info }

## 1. "빈 메모리는 낭비되는 메모리": 페이지 캐시와 Dirty Page

리눅스 커널은 애플리케이션이 쓰지 않고 남아 있는 RAM을 놀리지 않습니다. 디스크에서 한 번 읽은 파일 블록을 메모리에 보관해 두는 **페이지 캐시(Page Cache)**로 적극 활용합니다. 같은 정적 파일, JAR 클래스, DB 데이터 블록을 다시 읽을 때 밀리초 단위의 디스크 I/O 대신 나노초 단위의 RAM에서 즉시 반환하기 위해서입니다.

```mermaid
flowchart TD
    A["애플리케이션 read / write"] -->|"읽기 요청 (Hit)"| B["커널 페이지 캐시 (RAM)"]
    B -->|"읽기 미스 (Miss)"| C["디스크 (SSD / NVMe)"]
    C -->|"페이지 적재"| B
    A -->|"쓰기 요청"| D["Dirty Page (미기록 수정 페이지)"]
    D -->|"백그라운드 writeback / fsync"| C
```

쓰기(`write`) 역시 기본적으로 디스크에 즉시 동기 기록하지 않고, 메모리 페이지에 먼저 수정 표시를 남긴 **Dirty Page** 상태로 두었다가 커널 스레드(`flush`/`writeback`)가 비동기로 디스크에 내려씁니다. 데이터베이스처럼 유실이 절대 허용되지 않는 워크로드만 `fsync()`나 `O_DIRECT`로 디스크 반영을 강제합니다.

## 2. `free -h` 오해 풀기: `free`가 아니라 `available`을 봐야 하는 이유

페이지 캐시는 애플리케이션이 새 메모리를 요청할 때 커널이 즉시 비워(Reclaim) 넘겨줄 수 있는 **회수 가능한 메모리**입니다. 따라서 `free -h`에서 `free` 열이 거의 `0`에 가까워도 `buff/cache`가 크다면 서버는 메모리가 부족한 것이 아니라 디스크 캐시가 잘 작동하고 있는 건강한 상태입니다.

실제 Debian 12(Linux 6.12) 환경에서 `free -h`와 `/proc/meminfo`를 함께 조회하면 항목 간의 대응이 명확히 보입니다.

```bash
free -h
grep -E '^(MemTotal|MemFree|MemAvailable|Buffers|Cached|Dirty|Writeback):' /proc/meminfo
```

```text
               total        used        free      shared  buff/cache   available
Mem:           7.8Gi       799Mi       7.1Gi        11Mi        80Mi       7.0Gi
Swap:             0B          0B          0B

MemTotal:        8138460 kB
MemFree:         7423404 kB
MemAvailable:    7319872 kB
Buffers:            3492 kB
Cached:            69012 kB
Dirty:                20 kB
Writeback:             0 kB
```

| 항목 | 의미 | 모니터링 해석 기준 |
| :--- | :--- | :--- |
| **`free`** | 커널·앱·캐시 어디에도 할당되지 않은 순수 유휴 RAM | 시간이 지나면 낮아지는 것이 정상 (단독 알람 지표로 부적합) |
| **`buff/cache`** | 블록 메타데이터(`Buffers`) + 파일 페이지 캐시(`Cached`) + 회수 가능 Slab | 필요 시 커널이 회수해 앱에 넘겨줌 |
| **`available`** | 스왑 없이 새 애플리케이션에 즉시 내어줄 수 있는 추정 여유 RAM | **실제 메모리 여유 판단의 핵심 지표** (`MemAvailable`) |
| **`Dirty` / `Writeback`** | 디스크 반영 대기 중 / 현재 반영 중인 수정 페이지 크기 | 급증 후 안 줄면 디스크 쓰기 병목 신호 |

따라서 Prometheus나 모니터링 알람을 걸 때 `MemFree` 기준을 쓰면 오탐이 쏟아지고, 반드시 **`MemAvailable / MemTotal`** 비율을 기준으로 삼아야 합니다.

## 3. 스왑(`Swap`), `vm.swappiness`, 그리고 OOM Killer

애플리케이션이 쓰는 익명 메모리(힙·스택 등 파일에 연결되지 않은 메모리)가 늘어나 `available`이 바닥나면 커널은 두 가지 회수 경로를 저울질합니다.

1. **페이지 캐시 회수**: 디스크에서 다시 읽을 수 있는 파일 캐시를 비웁니다.
2. **스왑 아웃(Swap Out)**: 당장 안 쓰는 익명 메모리 페이지를 디스크 스왑 영역으로 내보냅니다.

이 둘 사이의 선호도를 조절하는 커널 파라미터가 `/proc/sys/vm/swappiness`(범위 `0`~`200`, 기본값 `60`)입니다. 값이 높을수록 스왑을 적극 활용하고, 낮을수록 페이지 캐시 회수를 우선합니다. 흔한 오해는 `vm.swappiness=0`이면 스왑을 절대 안 쓴다고 생각하는 것인데, Linux 커널 공식 문서 기준 `0`은 "메모리 부족이 임박해 OOM을 피해야 하는 극한 상황이 아니면 익명 페이지를 스왑하지 않는다"는 뜻이지 스왑 완전 비활성화가 아닙니다. 스왑을 완전히 끄려면 `swapoff -a`와 `/etc/fstab` 제거가 필요합니다.

스왑까지 모두 소진되거나 컨테이너 cgroup 메모리 한도(`memory.max`)를 넘기면 커널의 **OOM Killer**가 깨어나 `oom_score`가 가장 높은 프로세스에 `SIGKILL(9)`을 보냅니다. JVM 힙과 네이티브 메모리의 OOM Killer 상세 동작 및 `Exit Code 137` 진단은 [JVM 프로세스와 OS 스레드의 메모리 격리 및 컨텍스트 스위칭 비용](/posts/process-thread-context-switching-and-virtual-memory/)과 [Docker 컨테이너 CPU·메모리 자원 제한과 OOM 트러블슈팅](/posts/docker-container-resource-limits-oom/)에서 이어서 다뤘습니다.

## 4. `Load Average`가 CPU 사용률과 다른 이유

`uptime`이나 `/proc/loadavg`에 나오는 세 숫자(`0.00 0.03 0.04`)는 각각 최근 **1분·5분·15분 동안의 평균 시스템 부하**입니다.

```bash
uptime
cat /proc/loadavg
```

```text
0.00 0.03 0.04 1/180 523
```

여기서 리눅스만의 결정적 특징이 하나 있습니다. 다른 일부 유닉스 시스템은 CPU 실행 대기열(`R`)만 부하로 집계하지만, **리눅스는 실행 중·실행 대기(`R`) 프로세스 수에 더해 비중단 대기(`D`, 주로 디스크·NFS I/O 대기) 프로세스 수까지 함께 합산**합니다.

따라서 `Load Average`는 반드시 **호스트의 유효 CPU 코어 수(`nproc`)**와 함께 해석해야 합니다. 4코어 서버에서 Load 4.0은 모든 코어가 딱 맞게 일하는 수준이지만, 1코어 서버에서 Load 4.0은 3배의 대기열이 밀려 있다는 뜻입니다.

| 패턴 | CPU 사용률 (`us`/`sy`) | I/O Wait (`wa`) | `Load Average` | 실제 원인 및 다음 확인 명령 |
| :--- | :--- | :--- | :--- | :--- |
| **패턴 A: CPU 포화** | 높음 (90%+) | 낮음 | 코어 수 초과 | 연산·스레드 과다 (`pidstat -u 1`, `vmstat 1`의 `r` 열) |
| **패턴 B: 디스크·NFS I/O 병목** | 낮음 (10~20%) | **높음** | **코어 수 크게 초과** | `D` 상태 프로세스 누적 (`iostat -xz 1`, `ps -eo stat,comm \| grep ^D`) |
| **패턴 C: 정상 고부하** | 높음 (70~80%) | 낮음 | 코어 수 이하 | 코어를 효율적으로 활용 중 (지연 시간 p99만 관찰) |

CPU 사용률이 낮은데 `Load Average`만 치솟는다면 CPU를 증설해도 해결되지 않습니다. 스토리지 지연, 스왑 스레싱, 혹은 응답 없는 NFS 마운트로 인해 `D` 상태 태스크가 쌓인 상황이기 때문입니다.

## 5. 스왑 설정의 선택 기준과 쓰지 말아야 할 조건

- **운영 웹·JVM·DB 서버**: 스왑이 켜져 있으면 GC 마킹이나 DB 버퍼 스캔 시 스왑에서 페이지를 다시 읽어 오는 Major Page Fault가 연쇄 발생해 응답 지연이 수 초씩 튑니다. Kubernetes 노드와 프로덕션 JVM 서버에서는 스왑을 비활성화하고 메모리 여유를 보수적으로 잡는 편이 예측 가능합니다.
- **소규모 개발 VM·빌드 머신**: RAM이 2~4GB로 넉넉하지 않은 환경에서 간헐적 빌드 피크로 즉시 OOM 크래시가 나는 것을 막으려면 소량의 스왑(또는 `zram`)을 두는 편이 실용적입니다.

## 6. 운영 함정과 점검 체크리스트

> **모니터링 대시보드에서 `free` 메모리가 5% 미만이라고 서버 증설이나 재부팅을 결정하지 마세요.** 페이지 캐시가 RAM의 70%를 차지하고 있을 뿐 실제 `MemAvailable`은 넉넉한 경우가 대부분입니다. 반대로 `echo 3 > /proc/sys/vm/drop_caches`를 운영 서버에 주기적으로 cron에 걸어 두는 습관은 디스크 I/O 폭증과 p99 지연 급등을 불러오므로 피해야 합니다.
{: .prompt-warning }

- [ ] **알람 기준 정정**: 메모리 알람이 `MemFree`가 아니라 `MemAvailable` 기준으로 설정되어 있는가?
- [ ] **부하 원인 분리**: `Load Average` 상승 시 `vmstat 1`의 `r`(실행 대기), `b`(`D` 상태 대기), `wa`(I/O 대기), `si`/`so`(스왑)를 함께 확인하는가?
- [ ] **스왑 정책 일관성**: 프로덕션 JVM·DB 노드에서 의도치 않은 스왑 스레싱이 발생하지 않도록 `swapon --show` 상태를 점검했는가?
- [ ] **OOM 이력 추적**: 프로세스가 원인 불명으로 재시작됐을 때 `dmesg -T | grep -i -E "killed process|out of memory"`로 커널 OOM Killer 로그를 확인했는가?

### 참고 자료

{% linkpreview "https://man7.org/linux/man-pages/man1/free.1.html" %}

{% linkpreview "https://docs.kernel.org/admin-guide/sysctl/vm.html" %}

{% linkpreview "https://man7.org/linux/man-pages/man5/proc.5.html" %}
