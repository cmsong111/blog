---
title: "리눅스 사용자·그룹·파일 권한과 umask, SUID, sudo 설계"
description: "커널의 UID/GID 권한 판별 원리, 파일과 디렉터리의 rwx 차이, umask 기본 권한 계산, SUID·SGID·Sticky Bit 특수 권한, chmod 777을 피하는 최소 권한 sudo 설계를 정리합니다."
date: 2024-01-24 12:00:00 +0900
tags: [linux, security, configuration, backend]
alt_url: /en/posts/linux-users-groups-permissions-umask-sudo/
mermaid: true
---

> 파일에 읽기 권한(`r`)이 분명히 있는데 `Permission denied`가 떨어지거나, 컨테이너 볼륨을 마운트했을 때 호스트와 소유자가 어긋나 쓰기가 막히는 문제는 커널의 `UID`/`GID` 판별 규칙과 디렉터리 실행 권한(`x`)을 이해하면 깔끔하게 풀립니다. 기본 권한, `umask`, 특수 권한 3종, 그리고 `chmod 777` 없이 안전하게 권한을 위임하는 `sudo` 설계를 정리합니다.

> 본 문서는 Linux Kernel 6.x (Debian 12 / Ubuntu 24.04 LTS, POSIX 권한 모델 및 `sudo`) 환경을 기준으로 정리했습니다.
{: .prompt-info }

## 1. 커널은 사용자 이름이 아니라 `UID`/`GID` 숫자를 본다

리눅스에서 파일 소유자가 `spark:spark`나 `www-data:www-data`처럼 보이지만, 실제 커널의 `inode` 안에는 문자열 이름이 저장되지 않습니다. 커널은 오직 **정수 `UID`(User ID)와 `GID`(Group ID)**만으로 접근을 허용하거나 거부합니다. `ls -l`이나 `id` 명령이 `/etc/passwd`와 `/etc/group`을 조회해 숫자를 사람 읽기 좋은 이름으로 번역해 줄 뿐입니다.

- **`/etc/passwd`**: 사용자 이름, `UID`, 기본 `GID`, 홈 디렉터리, 로그인 셸을 저장합니다. 모든 사용자가 읽을 수 있습니다(`644`).
- **`/etc/shadow`**: 해시된 비밀번호와 만료 정책을 분리 저장합니다. `root`(또는 `shadow` 그룹)만 읽을 수 있습니다(`640`/`600`).
- **`/etc/group`**: 그룹 이름, `GID`, 보조 그룹 멤버 목록을 관리합니다.

이 구조는 Docker 바인드 마운트에서 권한 충돌이 생기는 핵심 원인이기도 합니다. 컨테이너 내부의 `appuser`가 `UID 1000`이고 호스트의 내 계정도 `UID 1000`이라면 이름이 달라도 커널 입장에서는 **완전히 같은 사용자**입니다. 반대로 호스트는 `UID 1000`인데 컨테이너 앱이 `UID 1001`로 돌면 파일이 `644`일 때 쓰기가 즉시 거부됩니다. 컨테이너 측 권한 해결은 [Docker 볼륨과 바인드 마운트 권한 충돌 해결](/posts/docker-volume-bind-mount-permission/)과 [Docker Non-Root 사용자 설정과 Trivy 보안 스캔](/posts/docker-security-non-root-trivy/)에서 구체적으로 다뤘습니다.

커널은 프로세스가 파일에 접근할 때 다음 우선순위로 권한 비트를 검사합니다.

```mermaid
flowchart TD
    A["프로세스 접근 요청 (eUID / eGID)"] -->|"eUID == 0 (root)"| B["즉시 허용 (Capabilities 검사)"]
    A -->|"eUID == 파일 소유자 UID"| C["User 비트 (rwx)만 적용"]
    A -->|"그룹 일치"| D["Group 비트 (rwx)만 적용"]
    A -->|"그 외"| E["Other 비트 (rwx) 적용"]
```

여기서 한 가지 놓치기 쉬운 규칙이 있습니다. **소유자(`User`) 조건에 일치하면 `User` 비트만 보고 판별을 끝냅니다.** 예를 들어 파일 권한이 `044`(소유자 `---`, 그룹 `r--`, 기타 `r--`)일 때 파일 소유자 본인은 `Other`에 읽기 권한이 있어도 파일을 읽지 못합니다.

## 2. 파일과 디렉터리에서 `rwx`가 뜻하는 바는 다르다

`Permission denied`가 났을 때 가장 흔한 오해는 대상 파일의 권한만 확인하고 상위 디렉터리의 `x`(실행) 권한을 놓치는 것입니다. 파일과 디렉터리에서 `r`, `w`, `x`의 의미는 완전히 다릅니다.

| 권한 비트 (8진수) | 일반 파일에서의 의미 | 디렉터리에서의 의미 |
| :--- | :--- | :--- |
| **`r` (4)** | 파일 내용 읽기 (`cat`, `head`) | 디렉터리 안 파일 이름 목록 조회 (`ls`) |
| **`w` (2)** | 파일 내용 수정·덮어쓰기 | 디렉터리 안 파일 **생성·삭제·이름 변경** (`touch`, `rm`, `mv`) |
| **`x` (1)** | 바이너리·스크립트 실행 | 디렉터리 **진입(`cd`) 및 내부 파일 `inode` 접근** |

두 가지 실무 포인트가 여기서 나옵니다.

1. **디렉터리에 `x`가 없으면 내부 파일에 접근할 수 없다**: 파일이 `644`여도 상위 디렉터리가 `644`(디렉터리 `x` 없음)라면 다른 사용자는 `cd`도 못 하고 경로를 직접 지정해 `cat`해도 `Permission denied`가 뜹니다.
2. **파일 삭제 권한은 파일 자체가 아니라 상위 디렉터리의 `w` 권한에 달려 있다**: 파일 자체가 `444`(읽기 전용)여도 상위 디렉터리에 쓰기(`w`)와 진입(`x`) 권한이 있으면 그 사용자는 파일을 `rm`으로 지울 수 있습니다. 파일 삭제가 `inode` 수정이 아니라 디렉터리 엔트리 수정이기 때문입니다.

## 3. 새 파일 권한이 정해지는 규칙: `umask`

새 파일이나 디렉터리를 만들 때 권한이 자동으로 `644`/`755` 또는 `664`/`775`로 잡히는 이유는 **`umask`(User File Creation Mode Mask)** 때문입니다. 리눅스 프로세스는 기본적으로 파일 생성 시 `0666`, 디렉터리 생성 시 `0777`을 커널에 요청하고, 커널은 여기서 `umask`에 켜진 비트를 꺼서(AND NOT) 최종 권한을 만듭니다. 파일은 보안상 생성 단계에서 애초에 `x` 비트가 빠져 있습니다.

실제 Debian 12 환경에서 `umask 0022`와 `umask 0002`를 비교해 보면 결과가 정확히 일치합니다.

```bash
umask 0022; touch f22; mkdir d22
umask 0002; touch f02; mkdir d02
ls -ld f22 d22 f02 d02
```

```text
drwxrwxr-x 2 spark spark 6 Dec 20 04:43 d02
drwxr-xr-x 2 spark spark 6 Dec 20 04:43 d22
-rw-rw-r-- 1 spark spark 0 Dec 20 04:43 f02
-rw-r--r-- 1 spark spark 0 Dec 20 04:43 f22
```

- **`umask 0022`** (전통적 기본값): 파일 `644`, 디렉터리 `755`. 같은 그룹이라도 타인의 쓰기를 막습니다.
- **`umask 0002`** (팀 협업·공유 디렉터리용): 파일 `664`, 디렉터리 `775`. 같은 그룹 멤버끼리 파일을 함께 수정할 때 유용합니다.
- **`umask 0077`** (민감한 키·백업 스크립트): 파일 `600`, 디렉터리 `700`. 소유자 외 모든 접근을 차단합니다.

## 4. 특수 권한 3종: `SUID`, `SGID`, `Sticky Bit`

일반 9비트(`rwxrwxrwx`) 앞에 붙는 3비트가 특수 권한입니다. Debian 12에서 `/usr/bin/passwd`와 `/tmp`를 조회하면 실제 사용 예를 바로 볼 수 있습니다.

```bash
ls -ld /usr/bin/passwd /tmp
```

```text
-rwsr-xr-x 1 root root 68248 Dec 14  2025 /usr/bin/passwd
drwxrwxrwt 1 root root   129 Dec 20 04:43 /tmp
```

| 특수 권한 (8진수) | 표기 위치 | 적용 대상 | 실제 동작과 대표 사례 |
| :--- | :--- | :--- | :--- |
| **`SUID` (`4000`)** | 소유자 `x` → `s` | 실행 파일 | 실행 중 유효 UID(`eUID`)를 파일 소유자로 임시 상승 (`/usr/bin/passwd`가 `/etc/shadow` 수정) |
| **`SGID` (`2000`)** | 그룹 `x` → `s` | 파일 / 디렉터리 | 디렉터리에 걸면 내부에 생성되는 새 파일이 **상위 디렉터리 그룹을 자동 상속** (팀 공유 폴더) |
| **`Sticky Bit` (`1000`)** | 기타 `x` → `t` | 디렉터리 | 디렉터리에 `w`가 있어도 **파일 소유자 본인(또는 `root`)만 삭제 가능** (`/tmp`) |

여러 개발자가 같은 배포 디렉터리(`/srv/app`)에 파일을 올릴 때 `chmod 777` 대신 **전용 그룹 생성 + `chmod 2775 /srv/app`(SGID) + `umask 0002`** 조합을 쓰면, 누가 파일을 만들어도 그룹 소유자가 자동 통일되고 외부 사용자 쓰기는 차단됩니다.

## 5. `chmod 777` 대신 쓰는 최소 권한 `sudo` 설계

권한 문제가 생길 때 `chmod -R 777`이나 모든 계정에 `ALL=(ALL) NOPASSWD: ALL`을 주는 방식은 당장은 편하지만 보안 경계를 완전히 허뭅니다. 서비스 운영에서는 `sudo` 규칙을 **특정 명령어와 인자 범위로 좁혀** `/etc/sudoers.d/` 아래에 분리 관리하는 것이 표준입니다.

```bash
# 1. /etc/sudoers 직접 수정 대신 drop-in 파일을 visudo로 안전하게 편집
sudo visudo -f /etc/sudoers.d/deploy-app
```

```text
# /etc/sudoers.d/deploy-app
# deploy 사용자가 myapp 서비스 제어 명령만 비밀번호 없이 실행하도록 제한
deploy ALL=(root) NOPASSWD: /usr/bin/systemctl restart myapp.service, /usr/bin/systemctl status myapp.service
```

```bash
# 2. 문법 오류 검증 (구문 오류가 있으면 모든 sudo가 잠길 수 있으므로 필수)
sudo visudo -c
```

`sudo`를 **쓰지 말아야 할 지점**도 분명합니다. 셸 이스케이프가 가능한 에디터(`vim`, `less`)나 스크립트 인터프리터(`python3`, `bash`) 전체에 `NOPASSWD`를 허용하면 사실상 `root` 셸을 열어준 것과 같습니다. 또한 CI/CD나 서비스 데몬이 매번 `sudo`로 `root` 권한을 빌려야 하는 구조라면, 애초에 파일 소유 그룹을 맞추거나 필요한 Linux Capability(`CAP_NET_BIND_SERVICE` 등)만 부여하는 방향이 훨씬 안전합니다.

## 6. 운영 함정과 점검 체크리스트

> **`/etc/sudoers`를 일반 `vim`이나 `nano`로 직접 편집하지 마세요.** 오타가 한 글자만 들어가도 `sudo` 자체가 파싱 오류로 거부되어, 별도 `root` 비밀번호나 콘솔 접근이 없는 클라우드 VM에서 관리자 권한을 영구 상실할 수 있습니다. 반드시 `visudo`를 쓰고, 변경 직후 현재 SSH 세션을 끊지 않은 상태에서 새 터미널로 `sudo -l`을 검증합니다.
{: .prompt-warning }

- [ ] **경로 전체 `x` 확인**: `Permission denied`가 났을 때 대상 파일뿐 아니라 `namei -l <파일경로>`로 최상위부터 모든 부모 디렉터리의 `x` 권한을 확인했는가?
- [ ] **공유 디렉터리 표준화**: 여러 계정·프로세스가 함께 쓰는 디렉터리에 `777` 대신 전용 그룹 + `SGID`(`2775`)를 적용했는가?
- [ ] **민감 파일 권한 제한**: SSH 개인 키(`.ssh/id_*`)는 `600`, `.env`·시크릿 설정 파일은 `600` 또는 `640`으로 `Other` 읽기를 차단했는가?
- [ ] **`sudo` 최소 권한 검증**: `/etc/sudoers.d/` 파일 권한이 `0440`이고 `visudo -c` 검사를 통과했으며, 불필요한 와일드카드(`*`)나 셸 이스케이프 명령을 허용하지 않았는가?

### 참고 자료

{% linkpreview "https://man7.org/linux/man-pages/man7/credentials.7.html" %}

{% linkpreview "https://man7.org/linux/man-pages/man2/umask.2.html" %}

{% linkpreview "https://www.sudo.ws/docs/man/sudoers.man/" %}
