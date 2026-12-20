---
title: "리눅스 파일 디스크립터(FD), 파이프·리다이렉션과 ulimit 조정"
description: "정수 파일 디스크립터와 커널 오픈 파일 테이블 구조, 셸 파이프와 2>&1 리다이렉션 순서, Too many open files 오류의 ulimit -n·fs.file-max·systemd LimitNOFILE 조정 방법을 정리합니다."
date: 2024-03-04 12:00:00 +0900
tags: [linux, architecture, troubleshooting, backend]
alt_url: /en/posts/linux-file-descriptors-pipes-and-ulimit-tuning/
mermaid: true
---

> 부하 테스트 중 디스크 파일은 거의 열지 않는 웹 서버에서 `Too many open files` 오류가 터지거나, `/etc/security/limits.conf`를 65536으로 늘렸는데도 `systemd` 서비스에 전혀 반영되지 않는 상황은 리눅스의 파일 디스크립터(FD) 추상화와 한도 계층을 이해하면 한 번에 정리됩니다. FD 테이블 구조, 리다이렉션 순서 함정, `ulimit`과 `systemd` `LimitNOFILE=` 적용 방법을 정리합니다.

> 본 문서는 Linux Kernel 6.x (Debian 12 / Ubuntu 24.04 LTS, `systemd` 및 Bash) 환경을 기준으로 정리했습니다.
{: .prompt-info }

## 1. 파일·파이프·소켓을 하나로 다루는 3단 FD 매핑 구조

리눅스는 일반 디스크 파일뿐 아니라 파이프, 터미널 장치, TCP/UDP 네트워크 소켓, `epoll` 인스턴스까지 모두 **정수 파일 디스크립터(File Descriptor, FD)**로 추상화합니다. 프로세스가 처음 시작되면 커널은 자동으로 세 개의 표준 FD를 할당합니다.

- **`0` (`stdin`)**: 표준 입력
- **`1` (`stdout`)**: 표준 출력
- **`2` (`stderr`)**: 표준 에러

이후 프로세스가 `open()`, `socket()`, `accept()`, `pipe()`를 호출할 때마다 현재 비어 있는 가장 작은 정수(`3`, `4`, `5`...)를 돌려받습니다. 웹 서버가 동시 접속자 5,000명의 TCP 연결을 유지하면, 디스크 파일을 하나도 안 열어도 소켓 FD만 5,000개가 소비됩니다. `Too many open files`(`EMFILE`) 오류가 네트워크 트래픽 급증 시점에 터지는 이유입니다.

커널 내부에서는 FD 번호가 곧바로 디스크 `inode`를 가리키지 않고 3단계 테이블을 거칩니다.

```mermaid
flowchart TD
    A["프로세스 FD 테이블 (0, 1, 2, 3...)"] -->|"프로세스별 독립"| B["커널 오픈 파일 테이블 (파일 오프셋 · 플래그)"]
    B -->|"시스템 전역 공유 가능"| C["VFS inode 테이블 (파일 메타데이터 · 블록 포인터)"]
```

중간에 **오픈 파일 테이블(Open File Description)**이 있기 때문에, 같은 파일을 두 프로세스가 각자 `open()`하면 서로 다른 읽기/쓰기 오프셋을 유지할 수 있고, 반대로 `fork()`나 `dup2()`로 복제된 FD는 같은 오프셋을 공유할 수 있습니다.

## 2. 셸 파이프(`|`)와 `> out.log 2>&1` 리다이렉션 순서

셸에서 로그를 파일로 모으거나 파이프로 넘길 때 가장 많이 틀리는 문법이 `> out.log 2>&1`과 `2>&1 > out.log`의 순서입니다. 셸은 리다이렉션을 **왼쪽에서 오른쪽으로 순서대로** `dup2()` 시스템 콜로 적용합니다.

실제 Debian 12 Bash에서 표준 출력(`OUT`)과 표준 에러(`ERR`)를 동시에 내보내 두 순서의 차이를 검증해 보면 결과가 완전히 갈립니다.

```bash
# 올바른 순서: 1번을 파일로 바꾼 뒤, 2번이 현재의 1번(파일)을 가리키게 복사
(echo OUT; echo ERR >&2) > a.txt 2>&1

# 잘못된 순서: 2번을 기존 1번(파이프/터미널)으로 복사한 뒤, 1번만 파일로 변경
(echo OUT; echo ERR >&2) 2>&1 > b.txt | sed 's/^/PIPE:/'
```

```text
# a.txt 내용 (OUT과 ERR 모두 파일로 저장)
OUT
ERR

# 두 번째 명령의 파이프 출력과 b.txt 내용 (ERR은 파이프로 새고 OUT만 파일 저장)
PIPE:ERR
OUT
```

- `> a.txt 2>&1`: 먼저 FD `1`을 `a.txt`로 연결한 다음, FD `2`가 현재 FD `1`이 가리키는 `a.txt`를 가리키도록 복제하므로 둘 다 파일에 기록됩니다.
- `2>&1 > b.txt`: 먼저 FD `2`가 원래 FD `1`(파이프 또는 터미널)을 가리키게 복제한 뒤 FD `1`만 `b.txt`로 바꾸기 때문에 에러 로그가 파일에 남지 않습니다.

Bash 4 이상에서는 두 스트림을 함께 파일로 보내는 축약형 `&> a.txt`도 지원하지만, POSIX 호환 셸(`/bin/sh`) 스크립트에서는 `> a.txt 2>&1` 형태가 표준입니다.

## 3. `Too many open files`가 터지는 두 계층: `ulimit -n` vs `fs.file-max`

파일 디스크립터 한도는 **프로세스 단위**와 **시스템 전체 단위** 두 층으로 나뉩니다.

```bash
echo "soft=$(ulimit -Sn) hard=$(ulimit -Hn) file_max=$(cat /proc/sys/fs/file-max)"
```

```text
soft=1048576 hard=1048576 file_max=804561
```

위 컨테이너 출력처럼 프로세스별 `ulimit -n`(`1048576`)이 시스템 전체 `fs.file-max`(`804561`)보다 크게 표시되는 경우도 흔합니다. 컨테이너 런타임이나 `systemd`가 `RLIMIT_NOFILE`을 별도로 크게 부여했기 때문이며, 실제 열 수 있는 총 FD는 두 값 중 더 작은 상한의 제약을 받습니다.

| 구분 | 확인 방법 | 적용 범위 | 초과 시 `errno` |
| :--- | :--- | :--- | :--- |
| **프로세스 Soft Limit** | `ulimit -Sn` / `/proc/<PID>/limits` | 단일 프로세스 (런타임 중 Hard까지 상향 가능) | `EMFILE` (`Too many open files`) |
| **프로세스 Hard Limit** | `ulimit -Hn` / `/proc/<PID>/limits` | 단일 프로세스 상한 (`root`만 상향 가능) | `EMFILE` |
| **시스템 전체 한도** | `/proc/sys/fs/file-max` | 호스트 커널 전체 프로세스 합계 | `ENFILE` (`File table overflow`) |

실무에서 만나는 `Too many open files`의 95% 이상은 프로세스별 `Soft Limit`(`ulimit -Sn`)가 기본값 `1024`로 낮게 잡혀 있을 때 발생하는 `EMFILE`입니다. 특히 Tomcat이나 Netty처럼 수천 개 TCP 연결과 `epoll`을 유지하는 서버에서는 `1024`가 순식간에 바닥납니다. 소켓 FD와 `epoll`, `lsof` 진단 연계는 [Blocking·Non-Blocking I/O와 리눅스 epoll, Tomcat·Netty 아키텍처](/posts/blocking-non-blocking-io-epoll-tomcat-vs-netty/)에서 자세히 다뤘습니다.

## 4. `limits.conf`가 안 먹을 때: `systemd` `LimitNOFILE=` 적용

운영에서 가장 흔한 실수가 `/etc/security/limits.conf`에 `* soft nofile 65536`을 적어 두고 서비스가 반영됐다고 믿는 것입니다. `/etc/security/limits.conf`는 **PAM(`pam_limits.so`)을 거치는 대화형 로그인 세션(SSH 등)**에만 적용됩니다. 부팅 시 `systemd`가 직접 실행하는 데몬은 PAM 로그인 세션을 타지 않으므로 `limits.conf`를 무시합니다.

실행 환경에 따라 설정 위치가 다릅니다.

| 실행 주체 | 올바른 FD 한도 설정 위치 | 반영 확인 방법 |
| :--- | :--- | :--- |
| **SSH 로그인 셸·수동 실행** | `/etc/security/limits.conf` (또는 `limits.d/*.conf`) | 재로그인 후 `ulimit -Sn` |
| **`systemd` 관리 서비스** | 유닛 파일 `[Service]`의 `LimitNOFILE=65536` | `grep "Max open files" /proc/<PID>/limits` |
| **Docker 컨테이너** | `docker run --ulimit nofile=65536:65536` 또는 Compose `ulimits:` | 컨테이너 내부 `/proc/1/limits` |

최종 판단은 설정 파일이 아니라 언제나 **실행 중인 프로세스의 `/proc/<PID>/limits`**로 확인해야 정확합니다.

## 5. `ulimit -n`을 무작정 `unlimited`나 과도하게 높이면 안 되는 이유

FD 한도를 수백만으로 무조건 끌어올리는 것도 부작용이 있습니다. 일부 구형 C 프로그램이나 서브프로세스 실행 로직은 `exec` 직전에 열려 있는 FD를 정리하기 위해 `3`부터 `RLIMIT_NOFILE`까지 루프를 돌며 `close()`를 호출하는 패턴을 갖고 있습니다. 한도가 10억 단위(예: 일부 컨테이너 런타임 기본값 `1073741816`)로 잡혀 있으면 단순한 자식 프로세스 생성이나 `python`/`apt` 실행이 수 초씩 느려지거나 메모리 사용량이 튈 수 있습니다. 일반 웹·API 서버는 `65536`~`1048576` 범위에서 워크로드에 맞게 지정하는 편이 안전합니다.

## 6. 운영 함정과 점검 체크리스트

> **FD 누수(Leak)를 `ulimit` 상향으로 덮어두지 마세요.** HTTP 클라이언트 응답 스트림이나 파일 핸들을 닫지 않는 버그가 있으면 `LimitNOFILE`을 `65536`으로 올려도 장애 시점만 며칠 뒤로 미뤄질 뿐입니다. `/proc/<PID>/fd` 개수가 트래픽이 빠진 뒤에도 계속 우상향한다면 설정이 아니라 코드의 리소스 해제 누락을 먼저 잡아야 합니다.
{: .prompt-warning }

- [ ] **프로세스 실제 한도 검증**: 서비스 기동 후 `/proc/<PID>/limits`에서 `Max open files`가 의도한 값으로 올라왔는지 확인했는가?
- [ ] **FD 추이 모니터링**: 현재 열린 FD 수(`ls /proc/<PID>/fd | wc -l`)가 `Soft Limit`의 70~80%를 넘기 전에 알람이 울리도록 구성했는가?
- [ ] **리다이렉션 순서 확인**: 배치·크론 스크립트에서 에러 로그를 놓치지 않도록 `> app.log 2>&1` 순서를 지켰는가?
- [ ] **적정 상한 지정**: `1024` 기본값을 그대로 두지 않으면서도 구형 `close()` 루프 지연을 유발할 과도한 값을 피했는가?

### 참고 자료

{% linkpreview "https://man7.org/linux/man-pages/man2/open.2.html" %}

{% linkpreview "https://man7.org/linux/man-pages/man5/limits.conf.5.html" %}

{% linkpreview "https://www.freedesktop.org/software/systemd/man/latest/systemd.exec.html" %}
