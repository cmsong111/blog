---
title: "컨테이너를 구성하는 리눅스 커널 namespaces, cgroups v2, OverlayFS"
description: "Docker 컨테이너가 별도 게스트 OS 없이 호스트 커널 위에서 격리되는 원리인 namespaces 7종, cgroups v2 단일 계층과 cpu.max·memory.max, OverlayFS Copy-on-Write 구조를 정리합니다."
date: 2024-03-29 12:00:00 +0900
tags: [linux, docker, architecture, backend]
alt_url: /en/posts/linux-namespaces-cgroups-v2-overlayfs-containers/
mermaid: true
---

> Docker 컨테이너는 흔히 "가벼운 가상 머신"으로 비유되지만, 커널 관점에서 컨테이너는 하이퍼바이저도 게스트 OS도 없는 **평범한 리눅스 프로세스 하나**입니다. 그 프로세스를 독립된 서버처럼 보이게 만드는 세 가지 리눅스 커널 기능(`namespaces`, `cgroups v2`, `OverlayFS`)의 역할과 실무 연결 지점을 정리합니다.

> 본 문서는 Linux Kernel 6.x (`namespaces`, `cgroups v2` 단일 통합 계층, `OverlayFS`) 환경을 기준으로 정리했습니다.
{: .prompt-info }

## 1. 컨테이너는 VM이 아니라 격리된 리눅스 프로세스다

가상 머신(VM)은 하이퍼바이저 위에 별도의 리눅스 커널을 부팅해 메모리를 고정 분할합니다. 반면 리눅스 컨테이너는 **호스트의 리눅스 커널을 그대로 공유**하면서 일반 프로세스에 세 가지 커널 메커니즘을 덧씌운 구조입니다.

```mermaid
flowchart TD
    A["컨테이너 프로세스 (예: java / nginx)"] --> B["namespaces (시야 격리: PID · Net · Mount)"]
    A --> C["cgroups v2 (자원 제한: CPU · RAM · I/O)"]
    A --> D["OverlayFS (계층 이미지 · Copy-on-Write)"]
    B --> E["공유 호스트 리눅스 커널 (Kernel 6.x)"]
    C --> E
    D --> E
```

- **`namespaces`**: "이 프로세스에게 **무엇이 보이게 할 것인가**"를 분리합니다.
- **`cgroups v2`**: "이 프로세스가 **자원을 얼마나 쓰게 할 것인가**"를 제한하고 집계합니다.
- **`OverlayFS`**: "읽기 전용 이미지를 공유하면서 **쓰기 변경분만 어떻게 격리할 것인가**"를 해결합니다.

이 구조 때문에 컨테이너는 부팅 시간이 밀리초 단위이고 메모리 오버헤드가 거의 없지만, 호스트 커널을 공유하므로 커널 패닉이나 커널 취약점의 영향권 또한 호스트와 맞닿아 있습니다.

## 2. `namespaces`: 프로세스의 시야를 나누는 7가지 격리 축

`clone()` 또는 `unshare()` 시스템 콜에 네임스페이스 플래그를 넘기면, 커널은 해당 프로세스가 전역 자원의 독립된 사본만 보도록 시야를 자릅니다.

| 네임스페이스 | 격리 대상 | 컨테이너 안에서 체감되는 효과 |
| :--- | :--- | :--- |
| **`pid`** | 프로세스 ID 트리 | 컨테이너 내부 앱이 스스로를 `PID 1`로 인식, 호스트 프로세스 불가시 |
| **`net`** | 네트워크 인터페이스·포트·라우팅·방화벽 | 컨테이너마다 독립된 `lo`, `eth0`(`veth`), `8080` 포트 바인딩 가능 |
| **`mnt`** | 파일시스템 마운트 포인트 | 호스트 `/`와 분리된 컨테이너 전용 루트 파일시스템(`pivot_root`) |
| **`uts`** | 호스트명(`hostname`)과 도메인명 | 컨테이너마다 고유한 `hostname` 부여 |
| **`ipc`** | 공유 메모리(`/dev/shm`), 세마포어, 메시지 큐 | 컨테이너 간 POSIX IPC 충돌 차단 |
| **`user`** | `UID`/`GID` 매핑 테이블 | 컨테이너 안에서는 `root(0)`지만 호스트에서는 비특권 `UID 100000+`로 매핑 |
| **`cgroup`** | `/sys/fs/cgroup` 루트 뷰 | 컨테이너가 자신의 cgroup 하위 트리만 최상위로 인식 |

실제로 Docker 없이도 리눅스 기본 도구인 `unshare`만으로 호스트명과 PID 시야가 분리된 최소 격리 셸을 띄워 볼 수 있습니다(호스트 루트 권한 또는 사용자 네임스페이스 허용 환경 기준).

```bash
# 호스트와 분리된 UTS(호스트명)·PID·Mount 네임스페이스에서 새 셸 실행
sudo unshare --uts --pid --fork --mount-proc /bin/bash

# 격리된 셸 내부에서 확인하면 호스트와 다른 호스트명·PID 1을 볼 수 있음
hostname isolated-demo
ps -ef
```

## 3. `cgroups v2`: 자원 사용량을 제한하는 단일 통합 계층

네임스페이스로 시야를 가렸더라도, 한 컨테이너가 CPU 100%나 RAM 전체를 독점하면 같은 호스트의 다른 서비스가 모두 멈춥니다. 이를 통제하는 커널 서브시스템이 **`cgroups`(Control Groups)**입니다.

과거 `cgroups v1`은 CPU, 메모리, 블록 I/O가 서로 다른 디렉터리 트리로 쪼개져 있어 설정이 복잡하고 페이지 캐시 회수(Writeback)를 메모리 제한과 연동하기 어려웠습니다. 최신 Debian 12·Ubuntu 24.04·Kubernetes 표준인 **`cgroups v2`**는 `/sys/fs/cgroup/` 아래 **단일 통합 계층**으로 정리되었으며, 모든 제한과 통계를 평문 파일로 읽고 씁니다.

실제 Debian 12(Linux 6.12) 환경의 루트 `/sys/fs/cgroup/`과 자식 슬라이스(예: `/sys/fs/cgroup/<slice>/` 또는 컨테이너 내부 `/sys/fs/cgroup/`)를 조회하면 다음과 같은 제어·관측 파일들이 배치되어 있습니다.

```bash
# 1. 루트 cgroup v2 디렉터리 확인 (전역 컨트롤러 및 하위 트리 제어)
ls /sys/fs/cgroup

# 2. 현재 프로세스가 속한 자식 cgroup 경로 확인 후 메모리·CPU 제어 파일 조회
cat /proc/self/cgroup
```

```text
# 루트 /sys/fs/cgroup/ 주요 파일
cgroup.controllers   cgroup.procs         cgroup.subtree_control
cpu.pressure         cpu.stat             cpuset.cpus.effective

# 자식 cgroup(컨테이너·서비스 슬라이스)에 노출되는 자원 제한 파일
cpu.max              memory.current       memory.events        memory.max
```

| 파일 | 역할 | 운영에서 읽는 법 |
| :--- | :--- | :--- |
| **`cpu.max`** | CPU 할당량 (`quota period`, 예: `200000 100000`) | 100ms 주기당 200ms(2코어) 사용 허용 |
| **`cpu.stat`** | CPU 사용량과 스로틀링 누적(`nr_throttled`, `throttled_usec`) | 평균 CPU는 낮은데 p99 지연이 튈 때 스로틀링 확인 |
| **`memory.max`** | 컨테이너 메모리 하드 상한(바이트) | 초과 시 페이지 캐시 회수 후 커널 OOM Killer 작동 |
| **`memory.events`** | `low`, `high`, `max`, `oom`, `oom_kill` 발생 횟수 | `oom_kill > 0`이면 컨테이너 메모리 한도 초과 강제 종료 |
| **`pids.max`** | 생성 가능한 최대 프로세스/스레드 수 | 포크 폭탄이나 좀비 누적으로 인한 호스트 마비 방지 |

JVM이 컨테이너 `cgroups v2` 한도를 읽어 스레드 풀을 잡는 방식과 `cpu.max` 스로틀링 진단은 [JVM 프로세스와 OS 스레드의 메모리 격리 및 컨텍스트 스위칭 비용](/posts/process-thread-context-switching-and-virtual-memory/)에서, Docker 메모리 제한과 OOM 대응은 [Docker 컨테이너 CPU·메모리 자원 제한과 OOM 트러블슈팅](/posts/docker-container-resource-limits-oom/)에서 구체적으로 다뤘습니다.

## 4. `OverlayFS`: 계층 이미지와 Copy-on-Write 동작

같은 `openjdk:21` 기반 컨테이너를 20개 띄울 때 300MB짜리 이미지를 20번 복사하면 디스크와 기동 시간이 낭비됩니다. Docker의 기본 스토리지 드라이버(`overlay2`)는 커널의 **`OverlayFS`**를 사용해 읽기 전용 이미지 레이어를 공유하고 변경분만 따로 기록합니다.

- **`lowerdir`**: 읽기 전용(Read-Only) 이미지 레이어들입니다. 여러 컨테이너가 디스크 공간을 공유합니다.
- **`upperdir`**: 컨테이너별 읽기·쓰기(Read-Write) 계층입니다. 새 파일 생성이나 기존 파일 수정 내용이 여기에 기록됩니다.
- **`workdir`**: 커널이 원자적(Atomic) 파일 작업을 수행할 때 쓰는 내부 작업 공간입니다.
- **`merged`**: `lowerdir` 위에 `upperdir`를 겹쳐 컨테이너 프로세스에 보여주는 최종 통합 뷰(`/`)입니다.

컨테이너가 `lowerdir`에 있는 기존 설정 파일을 수정하려 하면, 커널은 원본을 건드리지 않고 해당 파일을 `upperdir`로 통째로 복사한 뒤 수정하는 **Copy-on-Write(CoW, Copy-up)** 방식으로 동작합니다. 파일을 삭제할 때도 `lowerdir`를 지우는 대신 `upperdir`에 해당 이름을 가리는 특수 마커(Whiteout 파일)를 남겨 숨깁니다.

## 5. 컨테이너와 VM의 선택 기준과 한계

| 비교 항목 | 리눅스 컨테이너 (`namespaces` + `cgroups`) | 가상 머신 (VM / 하이퍼바이저) |
| :--- | :--- | :--- |
| **커널 공유** | 호스트 커널 공유 | 게스트마다 독립 커널 보유 |
| **기동 속도 · 밀도** | 수백 ms, 고밀도 배치 유리 | 수십 초, 고정 메모리 오버헤드 큼 |
| **보안 격리 강도** | 커널 취약점·권한 상승(`--privileged`) 시 호스트 노출 위험 | 하드웨어 가상화 경계로 강한 멀티테넌시 격리 |
| **적합한 경우** | 마이크로서비스, CI/CD, 동일 조직 내 표준 배포 | 신뢰할 수 없는 외부 코드 실행, 서로 다른 OS 커널 필요 시 |

따라서 멀티테넌트 SaaS에서 임의의 사용자 코드를 직접 실행해야 하는 환경이라면 표준 리눅스 컨테이너만으로 격리를 끝내지 않고, 경량 VM(`Firecracker`, `Kata Containers`)이나 사용자 공간 커널(`gVisor`) 같은 추가 격리 계층을 검토해야 합니다.

## 6. 운영 함정과 점검 체크리스트

> **데이터베이스나 대용량 로그 쓰기를 `OverlayFS`의 `upperdir`(컨테이너 쓰기 레이어)에 직접 쌓지 마세요.** 수 GB짜리 파일을 처음 수정할 때 Copy-up 비용이 발생하고, 컨테이너가 쌓아 둔 쓰기 레이어와 Whiteout이 `/var/lib/docker/overlay2`를 빠르게 잠식합니다. 쓰기가 잦은 데이터는 반드시 `OverlayFS`를 우회하는 Docker Volume이나 바인드 마운트로 분리해야 합니다.
{: .prompt-warning }

- [ ] **컨테이너 격리 전제 확인**: `--privileged`나 불필요한 호스트 네임스페이스 공유(`--net=host`, `--pid=host`)가 습관적으로 켜져 있지 않은가?
- [ ] **`cgroups v2` 지표 관측**: 컨테이너의 `memory.events`(`oom_kill`)와 `cpu.stat`(`nr_throttled`)을 모니터링하고 있는가?
- [ ] **스토리지 계층 분리**: DB 데이터·업로드 파일·애플리케이션 로그가 `OverlayFS` 쓰기 레이어가 아니라 볼륨이나 표준 출력(로그 드라이버)으로 분리되어 있는가?
- [ ] **커널 기초와의 연결**: 컨테이너에서 PID 1 시그널 무시, `UID` 권한 충돌, `Too many open files`, `overlay2` 용량 폭증이 생겼을 때 Docker 명령 너머의 리눅스 커널 원인으로 원인을 좁히고 있는가?

### 참고 자료

{% linkpreview "https://man7.org/linux/man-pages/man7/namespaces.7.html" %}

{% linkpreview "https://docs.kernel.org/admin-guide/cgroup-v2.html" %}

{% linkpreview "https://docs.kernel.org/filesystems/overlayfs.html" %}
