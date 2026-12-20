---
title: "리눅스 사용자 공간과 커널 공간의 경계, 시스템 콜, 부팅 흐름"
description: "리눅스 커널과 사용자 공간의 권한 분리, glibc와 시스템 콜 호출 경로, UEFI에서 systemd PID 1까지의 부팅 절차, strace·systemd-analyze 진단 방법을 정리합니다."
date: 2024-01-03 12:00:00 +0900
tags: [linux, architecture, backend, troubleshooting]
alt_url: /en/posts/linux-architecture-syscall-and-boot-flow/
mermaid: true
---

> 애플리케이션이 파일을 읽거나 소켓을 열 때 실제로는 표준 라이브러리와 시스템 콜을 거쳐 커널에 작업을 위임합니다. 리눅스의 사용자 공간·커널 공간 경계, 전원이 켜져 PID 1 서비스가 뜨기까지의 부팅 절차, 그리고 `strace`와 `systemd-analyze`로 이 경계를 확인하는 방법을 정리합니다.

> 본 문서는 Linux Kernel 6.x (`x86-64`, `systemd` 기반 Debian 12 / Ubuntu 24.04 LTS)와 GNU C Library(`glibc`) 공식 동작을 기준으로 정리했습니다.
{: .prompt-info }

## 1. 애플리케이션이 하드웨어에 직접 접근하지 못하는 이유

백엔드 서버를 운영하다 보면 CPU 사용률이 치솟는데 비즈니스 로직보다 `sys`(시스템 CPU) 비중이 유독 높거나, 코드에는 문제가 없어 보이는데 파일 열기·소켓 연결 단계에서 `EACCES`, `ENOENT`, `EMFILE` 같은 오류가 터지는 상황을 만납니다. Docker 컨테이너나 JVM 위에서 개발할 때는 운영체제가 투명한 바닥처럼 느껴지지만, 결국 모든 애플리케이션은 리눅스 커널 위에서 실행되는 사용자 프로세스입니다.

리눅스가 하드웨어 자원을 안전하게 나누어 쓰는 출발점은 **권한 분리(Privilege Separation)**입니다. CPU는 명령어를 실행할 때 현재 코드가 가진 특권 수준을 하드웨어 레벨에서 검사합니다. x86-64 아키텍처에서는 이 권한을 보호 링(Protection Ring)으로 구분하며, 리눅스는 이 중 두 단계만 사용합니다.

- **사용자 공간(User Space, Ring 3)**: 일반 애플리케이션(JVM, Node.js, NGINX, `bash` 등)과 공유 라이브러리가 실행되는 영역입니다. CPU의 특권 명령어(페이지 테이블 변경, 인터럽트 제어, I/O 포트 직접 접근 등)를 실행하려 하면 하드웨어 예외(General Protection Fault)가 발생해 프로세스가 차단됩니다.
- **커널 공간(Kernel Space, Ring 0)**: 리눅스 커널과 디바이스 드라이버가 실행되는 영역입니다. 물리 메모리 매핑, CPU 스케줄링, 디스크·네트워크 장치 제어, 프로세스 격리 같은 핵심 권한을 독점합니다.

이 경계가 없다면 단 하나의 웹 애플리케이션 버그나 메모리 참조 오류로 다른 프로세스의 메모리를 덮어쓰거나 디스크 파티션 테이블을 망가뜨릴 수 있습니다. 반대로 경계가 있기 때문에 애플리케이션은 자신이 점유한 가상 주소 공간 안에서만 자유롭게 동작하고, 하드웨어나 다른 프로세스와 맞닿는 작업은 반드시 커널이라는 단일 관문을 통과해야 합니다.

| 구분 | 사용자 공간 (User Space) | 커널 공간 (Kernel Space) |
| :--- | :--- | :--- |
| **x86-64 특권 레벨** | Ring 3 (비특권) | Ring 0 (최고 특권) |
| **실행 대상** | 애플리케이션, 셸, 표준 라이브러리(`glibc`/`musl`) | 리눅스 커널, 파일시스템, 네트워크 스택, 드라이버 |
| **메모리 접근 범위** | 자신의 가상 주소 공간으로 제한 | 전체 물리 메모리 및 커널 자료구조 접근 가능 |
| **오류 발생 시 영향** | 해당 프로세스만 종료(`SIGSEGV` 등) | 커널 패닉(Kernel Panic) 또는 시스템 전체 불안정 |
| **하드웨어 제어** | 직접 불가 (시스템 콜로 커널에 요청) | 디바이스 드라이버를 통해 직접 제어 |

## 2. 표준 라이브러리와 시스템 콜 호출 경로

사용자 공간의 프로세스가 파일을 열거나 네트워크 패킷을 보내려면 커널에 작업을 요청해야 합니다. 이 공식 인터페이스가 **시스템 콜(System Call, `syscall`)**입니다. 다만 개발자가 애플리케이션 코드에서 커널 시스템 콜 번호를 레지스터에 직접 채우고 어셈블리 명령을 호출하는 일은 거의 없습니다. 중간에 **`glibc`나 `musl` 같은 표준 C 라이브러리**가 완충 계층으로 자리 잡고 있기 때문입니다.

예를 들어 프로그램이 `open()`이나 `read()` 함수를 호출하면 내부에서는 다음 흐름을 탑니다.

```mermaid
flowchart TD
    A["애플리케이션 (JVM / NGINX / CLI)"] -->|"표준 함수 호출"| B["표준 라이브러리 (glibc / musl)"]
    B -->|"syscall 명령어 (Ring 3 → Ring 0)"| C["커널 시스템 콜 테이블"]
    C -->|"VFS · 네트워크 · 스케줄러 처리"| D["디바이스 드라이버 및 하드웨어"]
    D -->|"결과 및 errno 반환 (Ring 0 → Ring 3)"| A
```

1. **래퍼 함수 호출**: 애플리케이션(또는 JVM의 네이티브 메서드)이 `glibc`의 `openat()`, `read()`, `write()`, `clone()` 같은 래퍼 함수를 호출합니다.
2. **레지스터 세팅과 트랩 진입**: `glibc`는 시스템 콜 번호(`__NR_openat` 등)와 인자를 x86-64 ABI 규칙에 맞는 CPU 레지스터(`rax`, `rdi`, `rsi`, `rdx` 등)에 담고 `syscall` 명령어를 실행합니다. 이 순간 CPU는 사용자 모드(Ring 3)에서 커널 모드(Ring 0)로 전환됩니다.
3. **커널 검증과 실행**: 커널은 시스템 콜 테이블에서 해당 핸들러를 찾아 실행합니다. 이때 호출 프로세스의 권한(UID/GID), 파일 경로 유효성, 메모리 경계를 검증한 뒤 VFS나 네트워크 스택, 디바이스 드라이버를 통해 실제 작업을 수행합니다.
4. **결과와 `errno` 반환**: 작업이 끝나면 커널은 반환값을 레지스터에 담아 사용자 모드로 복귀합니다. 실패하면 커널은 음수 오류 코드를 돌려주고, `glibc` 래퍼가 이를 `-1` 반환값과 스레드별 전역 변수 `errno`(예: `ENOENT`, `EACCES`, `EAGAIN`)로 변환합니다.

실제로 Debian 12(Linux Kernel 6.12, `glibc 2.36`) 환경에서 존재하지 않는 파일에 `os.open()`을 호출하면 커널이 돌려준 `errno=2 (ENOENT): No such file or directory`가 그대로 애플리케이션 예외로 전파됩니다. `java.io.FileNotFoundException`이나 Node.js의 `ENOENT` 오류도 결국 이 시스템 콜 반환값이 언어 런타임 예외로 포장된 결과입니다.

모드 전환(User ↔ Kernel)에는 레지스터 저장·복원과 보안 완화(KPTI 등) 비용이 따릅니다. 그래서 `glibc`의 버퍼링 I/O(`stdio`)나 애플리케이션 레벨 버퍼는 작은 바이트를 매번 `write()`로 넘기지 않고 사용자 공간 버퍼에 모았다가 한 번의 시스템 콜로 내보내도록 설계되어 있습니다. 반대로 시간 조회(`clock_gettime`, `gettimeofday`)처럼 호출 빈도가 극도로 높은 일부 기능은 리눅스가 **vDSO(virtual Dynamic Shared Object)**라는 커널 제공 공유 메모리를 프로세스 주소 공간에 매핑해, 모드 전환 없이 사용자 공간에서 곧바로 읽을 수 있게 최적화합니다.

## 3. 전원 인가부터 PID 1 서비스 기동까지의 부팅 흐름

커널과 사용자 공간의 경계는 시스템이 부팅되는 과정에서도 그대로 드러납니다. 리눅스 서버에 전원이 들어와 첫 번째 사용자 서비스(SSH, Docker, Spring Boot 등)가 요청을 받을 수 있을 때까지는 크게 네 단계를 거칩니다.

```mermaid
flowchart TD
    A["펌웨어 (UEFI / BIOS)"] -->|"부트로더 로드"| B["부트로더 (GRUB2)"]
    B -->|"커널 이미지 + initramfs 적재"| C["리눅스 커널 초기화"]
    C -->|"루트 파일시스템 마운트 후 인계"| D["초기화 프로세스 (systemd, PID 1)"]
    D -->|"타깃 및 유닛 병렬 기동"| E["사용자 서비스 (sshd / dockerd / 앱)"]
```

- **1단계 — 펌웨어 (`UEFI` / `BIOS`)**: 메인보드 하드웨어를 초기화(POST)하고, UEFI 환경에서는 EFI 시스템 파티션(ESP, 보통 `/boot/efi`)에서 부트로더 바이너리를 찾아 실행합니다. 펌웨어 POST, MBR vs GPT 파티션 구조, Secure Boot, `ExitBootServices()`까지의 하드웨어·펌웨어 부팅 단계는 [BIOS·UEFI와 MBR·GPT로 이해하는 컴퓨터 부팅 과정](/posts/computer-boot-process-bios-uefi-mbr-gpt/)에서 별도로 정리했습니다.
- **2단계 — 부트로더 (`GRUB2`)**: `/boot`에 있는 압축된 리눅스 커널 이미지(`vmlinuz-*`)와 초기 램 디스크 이미지(`initramfs` / `initrd.img-*`)를 메모리에 올리고, 커널 커맨드라인 인자(`root=UUID=...`, `ro` 등)와 함께 제어권을 커널에 넘깁니다.
- **3단계 — 커널 초기화와 `initramfs`**: 커널이 메모리에 풀려 실행되면 CPU·메모리 관리·스케줄러·핵심 서브시스템을 초기화합니다. 여기서 중요한 역할을 하는 것이 **`initramfs`**입니다. 실제 루트 디스크(`/`)가 LVM, RAID, LUKS 암호화, NVMe, 혹은 네트워크 스토리지 위에 있으면 커널 단독으로 바로 마운트하지 못할 수 있습니다. `initramfs`는 메모리에 펼쳐지는 임시 루트 파일시스템으로, 필요한 스토리지 드라이버 모듈을 적재해 실제 `/`를 마운트한 뒤 `switch_root`로 제어권을 넘깁니다.
- **4단계 — `PID 1` (`systemd`)과 사용자 공간 기동**: 실제 루트 파일시스템이 마운트되면 커널은 사용자 공간의 첫 번째 프로세스인 `/sbin/init`(현대 리눅스 배포판 대부분은 `systemd`로의 심볼릭 링크)을 **PID 1**로 실행합니다. 이후 `systemd`가 의존성 그래프에 따라 파일시스템 마운트, 네트워크 설정, `sshd`, `dockerd` 같은 데몬을 병렬로 띄웁니다.

컨테이너 환경에서는 이 부팅 과정이 극적으로 짧아집니다. 컨테이너는 호스트 커널을 그대로 공유하므로 1~3단계가 생략되고, 격리된 PID 네임스페이스 안에서 `ENTRYPOINT`로 지정한 프로세스가 곧바로 PID 1이 됩니다. 이 구조 때문에 컨테이너에서 PID 1이 시그널을 어떻게 처리하는지가 운영 안정성에 직결됩니다. 컨테이너 PID 1과 종료 시그널 처리는 [Docker 컨테이너 PID 1 프로세스와 Graceful Shutdown 설정](/posts/docker-pid1-graceful-shutdown-tini/)에서 별도로 다뤘습니다.

## 4. `strace`와 `systemd-analyze`로 경계와 부팅 확인하기

이론으로만 보던 사용자/커널 경계와 부팅 단계는 두 가지 기본 도구로 현장에서 바로 검증할 수 있습니다.

### `strace`로 시스템 콜과 실패 원인 추적하기

`strace`는 커널의 `ptrace()` 인터페이스를 이용해 대상 프로세스가 호출하는 모든 시스템 콜, 인자, 반환값, `errno`를 실시간으로 출력합니다. 설정 파일을 못 찾거나 권한이 거부되는데 애플리케이션 로그가 빈약할 때 가장 먼저 꺼내 드는 도구입니다.

```bash
# 1. 커널 버전과 libc 버전 확인
uname -srm
ldd --version | head -n 2

# 2. 명령 실행 중 호출된 시스템 콜 종류별 횟수·시간 요약
strace -c ls /tmp

# 3. 파일 관련 시스템 콜만 필터링해 ENOENT 등 실패 원인 확인
strace -e trace=file cat /nonexistent-path-for-test
```

`strace -e trace=file`을 실행하면 다음과 같은 형태로 커널이 거부한 정확한 지점을 볼 수 있습니다.

```text
openat(AT_FDCWD, "/nonexistent-path-for-test", O_RDONLY) = -1 ENOENT (No such file or directory)
```

반환값이 `-1`이고 바로 뒤에 `ENOENT`가 찍혔다면 애플리케이션 버그가 아니라 해당 경로 자체를 커널 VFS가 찾지 못한 것입니다. 권한 문제라면 `EACCES`, 열린 파일 수 한도 초과라면 `EMFILE`이 같은 위치에 찍힙니다.

### `systemd-analyze`로 부팅 병목 확인하기

서버 재부팅이 유독 느릴 때는 `systemd-analyze`로 커널 초기화 시간과 사용자 공간(`systemd` 유닛 기동) 시간을 분리해 측정합니다.

```bash
# 1. 커널 vs 사용자 공간 부팅 총 소요 시간 요약
systemd-analyze

# 2. 부팅 중 가장 오래 걸린 서비스 유닛 상위 10개 조회
systemd-analyze blame | head -n 10

# 3. 의존성 사슬에서 부팅을 가장 오래 지연시킨 임계 경로 확인
systemd-analyze critical-chain
```

> 참고: 컨테이너나 최소 샌드박스 환경처럼 PID 1이 `systemd`가 아닌 환경에서는 `systemd-analyze`가 D-Bus에 연결하지 못해 실행되지 않습니다. 실제 VM·베어메탈 서버(Debian/Ubuntu/RHEL 등 `systemd` 부팅 환경)에서 실행해야 정상 수치를 얻을 수 있습니다.
{: .prompt-info }

## 5. `strace`와 커널 추적 도구의 선택 기준과 한계

`strace`는 직관적이지만 **언제 쓰지 말아야 하는지**를 명확히 알고 써야 합니다. `strace`는 대상 프로세스가 시스템 콜에 진입할 때와 빠져나올 때마다 `ptrace`로 프로세스를 일시 정지(stop)시키고 상태를 읽어 옵니다. 즉 시스템 콜 1회당 두 번의 추가 컨텍스트 스위칭이 발생합니다.

초당 수만 건의 I/O 시스템 콜을 처리하는 프로덕션 데이터베이스나 고트래픽 JVM에 `strace -p <PID>`를 붙이면 응답 지연이 수 배에서 수십 배까지 급등하며 사실상 장애를 유발할 수 있습니다.

| 상황 | 권장 도구 | 오버헤드 | 적합한 용도 |
| :--- | :--- | :--- | :--- |
| **단발 CLI·테스트 환경 원인 추적** | `strace` | 높음 (`ptrace` 정지) | 설정 파일 경로 누락(`ENOENT`), 권한 오류(`EACCES`) 즉시 확인 |
| **프로덕션 CPU·시스템 콜 프로파일링** | `perf stat` / `perf trace` | 낮음 (커널 버퍼·카운터) | 운영 중인 JVM·웹 서버의 시스템 콜 빈도와 커널 병목 측정 |
| **프로덕션 세밀한 커널 이벤트 추적** | `bpftrace` / eBPF (`execsnoop` 등) | 매우 낮음 (커널 내 필터링) | 고트래픽 환경에서 특정 실패·지연 시스템 콜만 선별 수집 |
| **부팅·서비스 기동 지연 분석** | `systemd-analyze`, `journalctl -b` | 없음 (기록 조회) | 재부팅 지연 유닛 및 부팅 시점 오류 로그 확인 |

따라서 운영 환경의 바쁜 서비스에 `strace`를 직접 붙이는 것은 피하고, 재현 가능한 스테이징 환경이나 짧은 CLI 실행에만 사용합니다. 운영 중인 JVM 프로세스의 컨텍스트 스위칭과 커널 지표 관측은 [JVM 프로세스와 OS 스레드의 메모리 격리 및 컨텍스트 스위칭 비용](/posts/process-thread-context-switching-and-virtual-memory/)에서 다룬 `pidstat`과 `perf stat`으로 접근하는 편이 안전합니다.

## 6. 운영 함정과 점검 체크리스트

> **프로덕션 고트래픽 프로세스에 `strace -f -p <PID>`를 무심코 붙이지 마세요.** 멀티 스레드 서버의 모든 스레드에 `ptrace` 중단이 걸리면서 헬스 체크 타임아웃과 연쇄 장애로 이어질 수 있습니다. 또한 컨테이너 내부에서는 보안상 `CAP_SYS_PTRACE` 권한이 기본 차단되어 `strace`가 실패하는 경우가 많습니다.
{: .prompt-warning }

운영 환경에서 리눅스 경계와 부팅 문제를 점검할 때는 다음 항목을 기준으로 확인합니다.

- [ ] **사용자/커널 CPU 비중 분리**: CPU가 높을 때 `top`/`vmstat`에서 `us`(사용자 공간)가 높은지 `sy`(커널 공간)가 높은지 먼저 구분했는가?
- [ ] **시스템 콜 오류 코드 확인**: 애플리케이션 로그가 모호할 때 테스트 환경에서 `strace -e trace=file,network`로 정확한 `errno`(`ENOENT`, `EACCES`, `ECONNREFUSED`)를 확인했는가?
- [ ] **부팅 지연 분리**: 서버 기동이 느릴 때 `systemd-analyze`로 커널·`initramfs` 구간과 특정 `systemd` 서비스 지연 구간을 분리했는가?
- [ ] **컨테이너 PID 1 인지**: 컨테이너 환경에서는 호스트 커널을 공유하고 앱(또는 `tini`)이 직접 PID 1이 된다는 전제로 종료 시그널과 로그 경로를 설계했는가?

### 참고 자료

{% linkpreview "https://man7.org/linux/man-pages/man2/syscall.2.html" %}

{% linkpreview "https://docs.kernel.org/filesystems/ramfs-rootfs-initramfs.html" %}

{% linkpreview "https://www.freedesktop.org/software/systemd/man/latest/systemd-analyze.html" %}
