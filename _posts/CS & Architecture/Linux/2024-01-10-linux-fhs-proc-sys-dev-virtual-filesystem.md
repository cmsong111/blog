---
title: "리눅스 FHS 디렉터리 구조와 가상 파일시스템(/proc, /sys, /dev)"
description: "FHS 3.0 표준 디렉터리 역할과 usr-merge, 디스크를 점유하지 않는 /proc·/sys·/dev·tmpfs 가상 파일시스템의 차이, 실무 장애 진단용 /proc 조회와 sysctl 영속화 방법을 정리합니다."
date: 2024-01-10 12:00:00 +0900
tags: [linux, architecture, storage, troubleshooting]
alt_url: /en/posts/linux-fhs-proc-sys-dev-virtual-filesystem/
mermaid: true
---

> 리눅스에서 `/proc/cpuinfo`의 파일 크기는 `0`바이트인데 `cat`으로 열면 CPU 정보가 쏟아져 나옵니다. FHS 3.0 기준 디렉터리 역할과 `usr-merge` 변화, 디스크 블록이 아닌 커널 메모리를 비추는 가상 파일시스템(`/proc`, `/sys`, `/dev`, `tmpfs`)의 구조, 그리고 장애 진단 시 자주 여는 `/proc` 경로와 `sysctl` 영속화 기준을 정리합니다.

> 본 문서는 Linux Kernel 6.x (Debian 12 Bookworm / Ubuntu 24.04 LTS)와 Filesystem Hierarchy Standard(FHS) 3.0을 기준으로 정리했습니다.
{: .prompt-info }

## 1. FHS 3.0 디렉터리 계층과 최신 배포판의 `usr-merge`

리눅스 서버에 처음 접속해 `ls /`를 쳐 보면 수십 개의 최상위 디렉터리가 한꺼번에 나타납니다. 배포판마다 설정 파일이나 로그 위치가 제각각이면 운영 자동화와 패키지 관리가 불가능해지므로, 리눅스 진영은 **FHS(Filesystem Hierarchy Standard) 3.0**으로 디렉터리별 책임을 표준화해 두었습니다.

실무에서 설정·로그·바이너리·임시 파일을 찾을 때 가장 자주 오가는 경로는 아래 여덟 곳으로 압축됩니다.

| 경로 | 핵심 역할 | 실무에서 자주 확인하는 항목 |
| :--- | :--- | :--- |
| `/etc` | 호스트 전역 정적 설정 파일 | `/etc/hosts`, `/etc/resolv.conf`, `/etc/systemd/system/`, `/etc/sysctl.d/` |
| `/var` | 실행 중 크기가 계속 변하는 가변 데이터 | `/var/log/`(로그), `/var/lib/docker/`(컨테이너 데이터), `/var/cache/` |
| `/usr` | 읽기 전용에 가까운 시스템 바이너리·라이브러리 | `/usr/bin/`, `/usr/sbin/`, `/usr/lib/`, `/usr/share/` |
| `/opt` | 패키지 관리자 외부에서 설치한 서드파티 앱 | 벤더 배포판 JDK, 모니터링 에이전트, 상용 바이너리 |
| `/run` | 부팅 이후 생성되는 런타임 상태 파일(`tmpfs`) | PID 파일, Unix 도메인 소켓(`/run/docker.sock`, `/run/systemd/`) |
| `/tmp` | 모든 사용자가 쓰는 임시 파일(재부팅·주기 정리) | 애플리케이션 임시 파일, 빌드 캐시 |
| `/home`, `/root` | 일반 사용자와 `root` 계정의 홈 디렉터리 | 사용자별 셸 설정, SSH 키(`.ssh/`) |
| `/boot` | 부트로더와 커널 이미지 | `vmlinuz-*`, `initrd.img-*`, `/boot/grub/` |

한 가지 주의할 변화가 **`usr-merge`**입니다. 예전 리눅스 교재에서는 `/bin`(부팅 필수 명령)과 `/usr/bin`(일반 명령)을 엄격히 구분했지만, 현대 Debian 12·Ubuntu 24.04·RHEL 9 계열에서는 초기 부팅 시 `initramfs`가 `/usr`까지 함께 마운트하므로 둘을 분리할 실익이 사라졌습니다. 실제로 Debian 12 환경에서 최상위 디렉터리를 확인하면 모두 `/usr/*`로의 심볼릭 링크로 통합되어 있습니다.

```bash
ls -ld /bin /sbin /lib /lib64
```

```text
lrwxrwxrwx 1 root root 7 Nov 23 00:00 /bin -> usr/bin
lrwxrwxrwx 1 root root 7 Nov 23 00:00 /lib -> usr/lib
lrwxrwxrwx 1 root root 9 Nov 23 00:00 /lib64 -> usr/lib64
lrwxrwxrwx 1 root root 8 Nov 23 00:00 /sbin -> usr/sbin
```

따라서 스크립트나 `systemd` 유닛에서 `/bin/bash`와 `/usr/bin/bash`는 사실상 같은 바이너리를 가리키며, 디스크 파티션을 나눌 때도 `/usr`를 별도 디스크로 떼어내는 구형 구성은 더 이상 권장하지 않습니다.

## 2. 디스크에 없는데 파일로 보이는 가상 파일시스템

리눅스의 설계 철학 중 하나는 **VFS(Virtual File System)**를 통해 디스크 파일뿐 아니라 커널 내부 상태와 하드웨어 장치까지 동일한 파일 인터페이스(`open`, `read`, `write`)로 다루는 것입니다. 덕분에 별도 전용 CLI를 외우지 않아도 `cat`, `grep`, `ls`만으로 커널 상태를 읽거나 설정을 바꿀 수 있습니다.

```mermaid
flowchart TD
    A["사용자 명령 (cat / grep / ls)"] -->|"open / read 시스템 콜"| B["커널 VFS (Virtual File System)"]
    B -->|"디스크 파일 (/, /var)"| C["블록 파일시스템 (ext4 / xfs)"]
    B -->|"커널 상태 (/proc, /sys)"| D["가상 파일시스템 (procfs / sysfs)"]
    B -->|"장치·메모리 (/dev, /run)"| E["장치 및 메모리 FS (devtmpfs / tmpfs)"]
```

실제로 Debian 12(Linux Kernel 6.12) 환경에서 `findmnt`로 가상 파일시스템 마운트 상태를 조회해 보면, `SOURCE`에 `/dev/nvme0n1p1` 같은 블록 장치가 전혀 나타나지 않습니다.

```bash
findmnt -t proc,sysfs,devtmpfs,tmpfs -o TARGET,SOURCE,FSTYPE,OPTIONS
```

```text
TARGET     SOURCE  FSTYPE OPTIONS
/proc      proc    proc   rw,relatime
/dev       tmpfs   tmpfs  rw,nosuid,size=65536k,mode=755
└─/dev/shm shm     tmpfs  rw,nosuid,nodev,noexec,relatime,size=2097152k
/sys       sysfs   sysfs  rw,nosuid,nodev,noexec,relatime
```

> 베어메탈·VM 환경에서는 `/dev`가 커널이 직접 장치 노드를 생성하는 `devtmpfs`로 마운트되며, 컨테이너 런타임 내부에서는 격리를 위해 위 출력처럼 크기 제한이 걸린 `tmpfs`로 마운트됩니다.
{: .prompt-info }

또한 `ls -l /proc/cpuinfo /proc/meminfo`를 실행하면 파일 크기가 **`0`바이트**로 표시됩니다. 파일 내용이 디스크에 미리 저장되어 있는 것이 아니라, 사용자 프로세스가 `read()`를 호출하는 순간 커널이 메모리 속 자료구조를 텍스트로 직렬화해 돌려주기 때문입니다.

| 경로 | 파일시스템 타입 | 저장 위치 | 주된 용도 |
| :--- | :--- | :--- | :--- |
| `/proc` | `proc` (`procfs`) | 커널 메모리(동적 생성) | 실행 중 프로세스 정보(`/proc/<PID>/`), 시스템 CPU·메모리, `sysctl` 파라미터 |
| `/sys` | `sysfs` | 커널 메모리(동적 생성) | 하드웨어 장치 트리, 드라이버 속성, `cgroup v2` 인터페이스(`/sys/fs/cgroup`) |
| `/dev` | `devtmpfs` (컨테이너는 `tmpfs`) | 커널 장치 노드 | 디스크(`/dev/sda`), 터미널(`/dev/pts/*`), 특수 장치(`/dev/null`, `/dev/urandom`) |
| `/run`, `/dev/shm` | `tmpfs` | RAM (+ 필요 시 스왑) | 재부팅 시 사라지는 빠른 런타임 파일, 공유 메모리(POSIX IPC) |

## 3. 장애 진단 시 가장 먼저 열어보는 `/proc` 핵심 경로

애플리케이션 모니터링 대시보드가 먹통이거나 컨테이너 내부에 최소한의 유틸리티만 설치돼 있어 `htop`, `free`, `lsof`조차 없을 때, `/proc`을 직접 읽는 능력은 강력한 진단 수단이 됩니다. 사실 `ps`, `top`, `free`, `uptime`, `lsof` 같은 도구 자체가 내부적으로 `/proc` 파일을 읽어 보기 좋게 가공해 출력하는 래퍼입니다.

시스템 전체 상태를 보는 경로와 특정 프로세스(`<PID>`)를 파고드는 경로로 나누어 익혀 두면 실무에서 바로 써먹을 수 있습니다.

- **시스템 전역 지표**:
  - `/proc/meminfo`: `free -h`의 원본 데이터로 `MemTotal`, `MemAvailable`, `Buffers`, `Cached`, `Dirty`를 정확히 보여줍니다.
  - `/proc/loadavg`: 1분·5분·15분 Load Average와 현재 실행 중/전체 태스크 수입니다.
  - `/proc/cpuinfo`, `/proc/uptime`: 코어별 플래그·모델 정보와 부팅 후 경과 시간(초)입니다.
- **프로세스별 지표 (`/proc/<PID>/`)**:
  - `/proc/<PID>/status`: 프로세스 상태(`State`), 스레드 수(`Threads`), 가상/물리 메모리(`VmSize`, `VmRSS`), 자발적·비자발적 컨텍스트 스위칭 횟수가 들어 있습니다.
  - `/proc/<PID>/limits`: 프로세스에 실제로 적용된 자원 한도(`Max open files`, `Max processes`)를 보여줍니다. `ulimit` 설정이 프로세스에 반영됐는지 검증할 때 가장 확실한 출처입니다.
  - `/proc/<PID>/fd/`: 현재 프로세스가 열고 있는 모든 파일 디스크립터(`0`, `1`, `2`, 소켓, 파이프, 파일)가 심볼릭 링크로 나열됩니다.
  - `/proc/<PID>/cmdline`, `/proc/<PID>/environ`: 프로세스 기동 인자와 실제 주입된 환경 변수를 확인합니다(널 문자 `\0` 구분이므로 `tr '\0' '\n'`으로 줄바꿈해 읽습니다).

실제 리눅스 환경에서 현재 실행 중인 프로세스(`/proc/self`)를 조회하면 다음과 같은 정보를 추가 도구 없이 바로 확인할 수 있습니다.

```bash
# 1. 프로세스 이름·상태·메모리·스레드 수 확인
grep -E "^(Name|Pid|PPid|State|VmSize|VmRSS|Threads):" /proc/self/status

# 2. 프로세스에 실제 적용된 FD·프로세스 상한 확인
grep -E "^(Limit|Max open files|Max processes)" /proc/self/limits

# 3. 프로세스가 현재 열고 있는 파일 디스크립터 목록 확인
ls -l /proc/self/fd
```

```text
Name:   grep
State:  R (running)
Pid:    454
PPid:   448
VmSize:     3848 kB
VmRSS:       164 kB
Threads:        1

Limit                     Soft Limit           Hard Limit           Units
Max processes             unlimited            unlimited            processes
Max open files            1048576              1048576              files

lr-x------ 1 spark spark 64 Dec 20 04:42 0 -> pipe:[18523]
l-wx------ 1 spark spark 64 Dec 20 04:42 1 -> pipe:[23510]
l-wx------ 1 spark spark 64 Dec 20 04:42 2 -> pipe:[23510]
lr-x------ 1 spark spark 64 Dec 20 04:42 3 -> /proc/456/fd
```

이 구조 덕분에 컨테이너 안에서 JVM 메모리 누수나 소켓 고갈을 추적할 때도 별도 툴을 설치하지 않고 `/proc/<JVM_PID>/status`와 `/proc/<JVM_PID>/fd`를 바로 읽을 수 있습니다. JVM 프로세스의 `VmRSS` 분석은 [JVM 프로세스와 OS 스레드의 메모리 격리 및 컨텍스트 스위칭 비용](/posts/process-thread-context-switching-and-virtual-memory/)에서, `eventpoll` FD 진단은 [Blocking·Non-Blocking I/O와 리눅스 epoll, Tomcat·Netty 아키텍처](/posts/blocking-non-blocking-io-epoll-tomcat-vs-netty/)에서 이어서 다뤘습니다.

## 4. `/sys`와 `sysctl`(`proc/sys`)로 커널·장치 파라미터 다루기

`/proc`이 원래 프로세스 정보에서 출발해 시스템 정보까지 확장되면서 구조가 다소 혼재된 반면, **`/sys`(`sysfs`)**는 커널 2.6부터 하드웨어 장치·드라이버·커널 서브시스템 속성을 일관된 계층 구조로 노출하기 위해 도입되었습니다. 컨테이너 운영에서 자주 마주치는 `/sys/fs/cgroup/`(`cpu.max`, `memory.max`, `memory.events`)과 디스크 스케줄러 설정(`/sys/block/sda/queue/scheduler`)이 대표적입니다.

한편 네트워크 백로그나 메모리 정책 같은 런타임 커널 파라미터는 `/proc/sys/` 아래에 파일 형태로 놓여 있으며, 이를 다루는 표준 명령어가 `sysctl`입니다. 경로의 슬래시(`/`)를 점(`.`)으로 바꾸면 그대로 `sysctl` 키가 됩니다.

```bash
# 1. 파일 직접 읽기 vs sysctl 명령 조회 (동일한 커널 파라미터)
cat /proc/sys/net/core/somaxconn
sysctl net.core.somaxconn

# 2. 런타임 즉시 변경 (재부팅 시 초기화됨)
sudo sysctl -w net.core.somaxconn=8192

# 3. 재부팅 후에도 유지되도록 영속 설정 파일에 기록 후 반영
# /etc/sysctl.d/99-app-network.conf
# net.core.somaxconn = 8192
sudo sysctl --system
```

Debian 12(Linux 6.12) 기본 환경에서 `/proc/sys/net/core/somaxconn`은 `4096`으로 설정되어 있습니다. 트래픽이 몰리는 웹 서버에서 Tomcat의 `accept-count`나 NGINX `backlog`를 아무리 높여도 이 커널 값이 낮으면 소켓 Accept Queue가 잘려 나갑니다.

## 5. 설정 변경과 임시 파일 저장의 선택 기준과 한계

가상 파일시스템은 편리하지만, **메모리 기반이라는 특성과 영속성 한계**를 무시하면 재부팅 직후 장애나 메모리 고갈을 겪게 됩니다.

| 작업 목적 | 잘못된 방식 (피해야 할 패턴) | 권장 방식 | 이유 |
| :--- | :--- | :--- | :--- |
| **커널 파라미터 영구 변경** | `echo 8192 > /proc/sys/...` 또는 `sysctl -w`만 실행 | `/etc/sysctl.d/99-*.conf` 작성 + `sysctl --system` | `/proc/sys` 수정은 메모리에만 반영돼 재부팅 시 초기화됨 |
| **대용량 임시 파일 처리** | `/dev/shm` 또는 `/run`(`tmpfs`)에 수 GB 파일 적재 | 디스크 기반 `/var/tmp` 또는 전용 볼륨 사용 | `tmpfs`는 RAM을 직접 소비해 컨테이너 OOM이나 호스트 스왑 유발 |
| **서비스 영속 상태 저장** | `/tmp`나 `/run`에 DB 파일·업로드 데이터 저장 | `/var/lib/<service>/` 또는 마운트된 영속 볼륨 | `/run`은 부팅마다 초기화되고 `/tmp`는 주기적으로 정리됨 |
| **컨테이너 내부 커널 튜닝** | 컨테이너 안에서 `/proc/sys` 무조건 수정 시도 | 네임스페이스별 `sysctl` 허용 범위 확인 후 호스트/Pod 설정 | 비특권 컨테이너는 대부분 `/proc/sys`가 읽기 전용(`ro`)으로 마운트됨 |

특히 **`/dev/shm`(`tmpfs`) 크기 함정**은 컨테이너 환경에서 자주 터집니다. Docker는 기본적으로 `/dev/shm`을 64MB로 제한하는 반면, 위 Debian 12 샌드박스 출력처럼 환경에 따라 2GB까지 열려 있기도 합니다. Chromium 헤드리스 브라우저나 PostgreSQL 병렬 쿼리처럼 공유 메모리를 많이 쓰는 워크로드는 `/dev/shm`이 작으면 `Bus error`나 `No space left on device`로 죽고, 반대로 무작정 크게 잡으면 컨테이너 `memory.max` 한도를 잠식해 OOM Killer를 부릅니다.

## 6. 운영 함정과 점검 체크리스트

> **`/etc/sysctl.conf`를 직접 수정하는 것보다 `/etc/sysctl.d/99-custom.conf`에 분리해 두세요.** 패키지 업그레이드 시 기본 `/etc/sysctl.conf`와 충돌하는 일을 막고, 숫자 접두사(`99-`)로 적용 우선순위를 명확히 관리할 수 있습니다. 또한 컨테이너 내부에서 `sysctl -w`가 `Read-only file system`으로 실패한다면 권한 오류가 아니라 커널 네임스페이스 격리 정책 때문이므로 호스트나 오케스트레이터(`docker run --sysctl` 또는 Kubernetes `securityContext.sysctls`)에서 주입해야 합니다.
{: .prompt-warning }

운영 서버나 컨테이너에서 디렉터리와 가상 파일시스템을 점검할 때는 아래 항목을 확인합니다.

- [ ] **가상 파일시스템 구분**: `df -h`나 `findmnt` 출력에서 실제 디스크(`ext4`/`xfs`)와 메모리 기반 `tmpfs`(`/run`, `/dev/shm`)를 분리해 용량을 보고 있는가?
- [ ] **프로세스 실제 한도 검증**: 설정 파일(`/etc/security/limits.conf` 등)만 보지 않고 `/proc/<PID>/limits`에서 실제 프로세스에 적용된 `Max open files`를 확인했는가?
- [ ] **커널 파라미터 영속화**: 긴급 대응으로 `sysctl -w`를 적용했다면 `/etc/sysctl.d/`에도 반영해 재부팅 후 회귀를 막았는가?
- [ ] **영속 데이터 경로 분리**: 재부팅 시 사라져서는 안 되는 상태 파일과 로그가 `/tmp`·`/run`이 아닌 `/var/lib/`·`/var/log/`에 위치하는가?

### 참고 자료

{% linkpreview "https://refspecs.linuxfoundation.org/FHS_3.0/fhs/index.html" %}

{% linkpreview "https://man7.org/linux/man-pages/man5/proc.5.html" %}

{% linkpreview "https://docs.kernel.org/filesystems/sysfs.html" %}
