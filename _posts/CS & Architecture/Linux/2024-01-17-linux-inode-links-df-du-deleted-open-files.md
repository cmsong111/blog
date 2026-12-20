---
title: "리눅스 inode와 링크 구조 및 df와 du 용량 불일치 진단"
description: "디렉터리 엔트리·inode·데이터 블록 분리 구조, 하드 링크와 심볼릭 링크의 차이, rm 후에도 df -h 용량이 줄지 않는 삭제된 열린 파일 진단과 df -i inode 고갈 대응을 정리합니다."
date: 2024-01-17 12:00:00 +0900
tags: [linux, storage, troubleshooting, backend]
alt_url: /en/posts/linux-inode-links-df-du-deleted-open-files/
mermaid: true
---

> 용량이 꽉 찬 서버에서 수십 GB짜리 로그 파일을 `rm`으로 지웠는데 `df -h` 사용률이 전혀 줄어들지 않는 장애는 리눅스 파일시스템의 `inode` 참조 구조를 알면 바로 원인을 찾을 수 있습니다. `dentry → inode → data block` 구조, 하드 링크와 심볼릭 링크의 차이, `df`와 `du`가 어긋나는 이유와 안전한 공간 회수 방법을 정리합니다.

> 본 문서는 Linux Kernel 6.x (`ext4`/`xfs`, GNU Coreutils) 환경을 기준으로 정리했습니다.
{: .prompt-info }

## 1. 파일 이름과 데이터가 분리된 `dentry → inode → data block` 구조

윈도우나 일반 파일 탐색기에 익숙하면 "파일 이름 안에 권한과 내용이 함께 들어 있다"고 생각하기 쉽습니다. 하지만 리눅스 파일시스템은 **파일 이름(Directory Entry, `dentry`)**, **메타데이터(`inode`)**, **실제 내용(Data Block)**을 세 층으로 완전히 분리해 저장합니다.

- **디렉터리 엔트리(`dentry`)**: "파일 이름 문자열 → `inode` 번호" 매핑 표입니다. 디렉터리 자체가 이 매핑 목록을 담고 있는 특수한 파일입니다.
- **`inode`(Index Node)**: 파일의 고유 번호와 함께 파일 유형, 권한(`rwx`), 소유자(`UID`/`GID`), 크기, 타임스탬프(`atime`/`mtime`/`ctime`), 링크 카운트, 그리고 실제 데이터 블록의 위치 포인터를 보관합니다. **파일 이름은 `inode` 안에 들어 있지 않습니다.**
- **데이터 블록(Data Block)**: 파일의 실제 바이트 내용이 기록되는 디스크 공간입니다.

```mermaid
flowchart TD
    A["디렉터리 엔트리 (app.log → 1179789)"] -->|"inode 번호 참조"| C["inode #1179789 (권한 · 크기 · 링크 수 2)"]
    B["디렉터리 엔트리 (app-hard.log → 1179789)"] -->|"같은 inode 참조"| C
    C -->|"블록 포인터"| D["디스크 데이터 블록 (실제 파일 내용)"]
    E["심볼릭 링크 (app-soft.log → #1179790)"] -->|"경로 문자열 저장"| A
```

이 분리 구조 덕분에 파일 이름을 바꾸는 `mv` 명령이 같은 파일시스템 안에서 기가바이트급 파일을 순식간에 옮길 수 있습니다. 데이터 블록을 복사하는 대신 디렉터리 엔트리의 이름 항목만 수정하기 때문입니다. 반대로 서로 다른 파티션(파일시스템)으로 `mv`할 때는 `inode` 번호 체계가 다르므로 실제 복사와 삭제가 일어나 시간이 걸립니다.

## 2. 하드 링크와 심볼릭 링크의 동작 차이

이름과 `inode`가 분리되어 있기 때문에 리눅스는 두 가지 링크 방식을 제공합니다. Debian 12(Linux 6.12) 환경에서 원본 파일(`app.log`)에 하드 링크(`ln`)와 심볼릭 링크(`ln -s`)를 만든 뒤 원본을 삭제하면 차이가 선명하게 드러납니다.

```bash
ls -li
```

```text
1179789 -rw-r--r-- 2 spark spark 18 Dec 20 04:43 app-hard.log
1179790 lrwxrwxrwx 1 spark spark 17 Dec 20 04:43 app-soft.log -> /tmp/demo/app.log
1179789 -rw-r--r-- 2 spark spark 18 Dec 20 04:43 app.log
```

`app.log`와 `app-hard.log`는 첫 번째 열의 `inode` 번호(`1179789`)가 동일하고 링크 카운트가 `2`로 올라갔습니다. 반면 `app-soft.log`는 별도의 `inode`(`1179790`)를 가지며 원본 경로 문자열만 가리킵니다. 이 상태에서 `rm app.log`를 실행하면 `app-hard.log`는 링크 카운트가 `1`로 줄어들 뿐 내용(`hello linux inode`)이 그대로 읽히지만, `app-soft.log`는 대상 경로가 사라져 `No such file or directory`(Dangling Link) 오류를 반환합니다.

| 비교 항목 | 하드 링크 (`ln`) | 심볼릭 링크 (`ln -s`) |
| :--- | :--- | :--- |
| **`inode` 번호** | 원본과 동일한 `inode` 공유 | 별도의 새 `inode` 생성 |
| **원본 `rm` 후 동작** | 링크 카운트가 1 이상이면 데이터 유지 | 깨진 링크(Dangling Link)로 접근 실패 |
| **다른 파일시스템 간 생성** | 불가 (`EXDEV` 오류) | 가능 (경로 문자열만 저장) |
| **디렉터리 링크** | 일반 사용자 금지 (순환 참조 방지) | 가능 (배포판 `usr-merge`, 무중단 배포에 활용) |

실무에서는 배포 디렉터리 전환(`/srv/current -> /srv/releases/20240117`)처럼 경로 유연성이 필요한 곳에 심볼릭 링크를 쓰고, 백업 도구(`rsync --link-dest`)처럼 공간 중복 없이 스냅샷을 유지할 때 하드 링크를 활용합니다.

## 3. `rm` 후에도 `df -h` 용량이 줄지 않는 이유

장애 상황에서 가장 자주 당황하는 현상이 `df -h`와 `du -sh`의 불일치입니다. 원인은 두 명령이 용량을 계산하는 대상이 다르기 때문입니다.

- **`du`(Disk Usage)**: 디렉터리 트리를 따라가며 현재 경로에 연결된 파일들의 크기를 합산합니다.
- **`df`(Disk Free)**: 파일시스템 슈퍼블록에서 커널이 실제로 점유 중이라고 판단하는 전체 블록 수를 읽습니다.

리눅스 커널은 파일의 데이터 블록을 해제할 때 **두 가지 카운트가 모두 `0`인지** 확인합니다.

1. **디스크 링크 카운트(`i_nlink`)**: 디렉터리 엔트리에서 해당 `inode`를 가리키는 이름 수
2. **메모리 오픈 카운트(`i_count`)**: 현재 실행 중인 프로세스들이 해당 파일을 파일 디스크립터(FD)로 열고 있는 수

`rm` 명령(`unlink` 시스템 콜)은 링크 카운트만 `1` 줄입니다. 만약 JVM이나 NGINX 같은 프로세스가 로그 파일을 계속 연 채 쓰고 있다면 디렉터리에서 이름은 사라져 `du` 집계에서는 빠지지만, 오픈 카운트가 `0`이 아니므로 커널은 데이터 블록을 해제하지 않아 `df -h` 사용률은 그대로 남습니다.

실제로 프로세스가 10MB짜리 `big.log`를 연 상태에서 `unlink`한 뒤 확인해 보면, 해당 디렉터리의 `du -sh`는 `4.0K`만 보고하지만 `/proc/<PID>/fd/`에는 파일이 그대로 살아 있습니다.

```text
/proc/<PID>/fd/3 -> /tmp/demo/big.log (deleted)
```

## 4. `lsof +L1`로 숨은 파일 찾기와 안전한 공간 회수

삭제되었지만 프로세스가 붙잡고 있는 파일을 찾는 가장 빠른 명령은 `lsof +L1`(링크 카운트가 1 미만인 열린 파일 조회)입니다. `lsof`가 없는 최소 컨테이너라면 `/proc/*/fd`에서 직접 찾을 수 있습니다.

```bash
# 1. 삭제되었지만 프로세스가 점유 중인 파일 목록과 크기(바이트) 확인
sudo lsof +L1 | grep deleted

# 2. lsof가 없는 환경에서 /proc 직접 탐색
sudo ls -l /proc/[0-9]*/fd 2>/dev/null | grep '(deleted)'

# 3. 안전하게 프로세스를 재시작해 FD 닫기 (권장)
sudo systemctl reload nginx
# 또는 앱 재시작 후 df -h 재확인
```

서비스를 당장 재시작하기 어려운 긴급 상황에서는 해당 프로세스의 FD를 `0`바이트로 잘라내(truncate) 공간을 먼저 회수할 수도 있습니다.

```bash
# 프로세스 중단 없이 열린 FD의 내용만 0바이트로 비우기
: > /proc/<PID>/fd/<FD번호>
```

> **주의**: `truncate` 우회 방식은 프로세스가 `O_APPEND` 모드로 로그를 열고 있지 않을 때 파일 오프셋이 어긋나 스파스 파일(Sparse File)이 생기거나 로그 로테이션 도구와 충돌할 수 있습니다. 긴급 공간 확보용으로만 쓰고, 근본적으로는 `logrotate`의 `copytruncate` 또는 `postrotate`(시그널 재오픈) 설정을 적용해야 합니다.
{: .prompt-warning }

## 5. 두 번째 함정: 용량이 남았는데 뜨는 `No space left on device` (`df -i`)

디스크 블록(`df -h`)이 40% 이상 남아 있는데도 새 파일이나 컨테이너를 만들 때 `No space left on device` 오류가 떨어지는 경우가 있습니다. 원인은 대부분 **`inode` 고갈**입니다.

`ext4` 같은 전통 파일시스템은 포맷 시점에 만들 수 있는 전체 `inode` 개수를 고정 할당합니다. 수 바이트짜리 임시 세션 파일, 메일 큐, 작은 캐시 파일이 수백만 개 쌓이면 블록 용량은 넉넉해도 `inode` 테이블이 100% 차서 더 이상 파일을 생성할 수 없습니다.

```bash
# 1. 파일시스템별 inode 사용률(IUse%) 확인
df -i

# 2. 특정 경로 하위에서 파일 개수가 가장 많은 디렉터리 상위 10개 찾기
sudo find /var -xdev -printf '%h\n' | sort | uniq -c | sort -rn | head -n 10
```

Docker 환경에서 컨테이너 이미지 레이어와 JSON 로그가 쌓여 블록·`inode`를 함께 잠식하는 패턴과 정리 절차는 [Docker 디스크 용량 폭증 원인(overlay2·로그 로테이션)과 안전한 정리](/posts/docker-disk-bloat-overlay2-log-rotation-cleanup/)에서 자세히 다뤘습니다.

## 6. 용량 진단 선택 기준과 운영 체크리스트

| 증상 | 첫 번째 확인 명령 | 핵심 원인 | 권장 조치 |
| :--- | :--- | :--- | :--- |
| `df -h` 100%, `du -sh`는 절반 이하 | `lsof +L1` | 삭제된 열린 파일(오픈 FD 점유) | 점유 프로세스 reload/재시작 또는 긴급 `: > /proc/<PID>/fd/<FD>` |
| `df -h` 여유, 쓰기 시 `No space left` | `df -i` | 소형 파일 폭증으로 `inode` 100% | 파일 수 상위 디렉터리 탐색 후 정리, 캐시 TTL 적용 |
| `df -h`와 `du -sh` 모두 100% | `du -xh --max-depth=1 /var` | 실제 대용량 로그·DB·컨테이너 데이터 | `logrotate`·`journald` 한도 설정 및 볼륨 확장 |

- [ ] **삭제 대신 비우기 습관**: 실행 중인 프로세스가 쓰는 로그를 수동 정리할 때 `rm` 대신 `truncate -s 0 <파일>` 또는 `logrotate`를 사용하는가?
- [ ] **`df -h`와 `df -i` 함께 모니터링**: 디스크 알람에 블록 사용률뿐 아니라 `inode` 사용률(예: 85% 이상)도 포함했는가?
- [ ] **심볼릭 링크 대상 검증**: 배포 스크립트나 마운트 경로에서 심볼릭 링크를 쓸 때 원본 삭제·이동으로 깨지지 않는지 확인하는가?
- [ ] **컨테이너/로그 로테이션 설정**: 애플리케이션 로그와 Docker `json-file` 로그에 `max-size`·`max-file` 상한이 걸려 있는가?

### 참고 자료

{% linkpreview "https://man7.org/linux/man-pages/man7/inode.7.html" %}

{% linkpreview "https://man7.org/linux/man-pages/man2/unlink.2.html" %}

{% linkpreview "https://man7.org/linux/man-pages/man1/df.1.html" %}
