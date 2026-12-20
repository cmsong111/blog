---
title: "systemd 서비스 유닛 설계와 journald 로그 운영 가이드"
description: "nohup 대신 systemd 서비스 유닛을 써야 하는 이유, After와 Wants 의존성 구분, 백엔드 앱용 .service 템플릿과 검증 절차, journalctl 조회 및 journald 디스크 용량 제어를 정리합니다."
date: 2024-02-19 12:00:00 +0900
tags: [linux, configuration, logging, backend]
alt_url: /en/posts/linux-systemd-unit-lifecycle-journald-logging/
mermaid: true
---

> 리눅스 서버에 백엔드 앱을 올릴 때 `nohup java -jar app.jar &`로 띄워 두면 서버가 재부팅되거나 앱이 OOM으로 죽었을 때 자동으로 살아나지 않고 로그 파일이 디스크를 끝없이 채웁니다. `systemd` 서비스 유닛의 핵심 지시어(`After=` vs `Wants=`, `Restart=`, `TimeoutStopSec=`, `LimitNOFILE=`), 반영·검증 절차, 그리고 `journald` 로그 운영 기준을 정리합니다.

> 본 문서는 Linux Kernel 6.x 및 `systemd` v252+ (Debian 12 Bookworm / Ubuntu 24.04 LTS) 환경을 기준으로 정리했습니다.
{: .prompt-info }

## 1. 운영 서버에서 `nohup` 대신 `systemd`를 써야 하는 이유

개발 테스트에서는 터미널에 `nohup ... &`를 붙여 백그라운드로 실행해도 당장 동작합니다. 하지만 운영 VM이나 홈랩 서버에서 이 방식을 쓰면 네 가지 문제가 즉시 드러납니다.

- **자동 복구 부재**: 프로세스가 비정상 종료되어도 다시 띄워 줄 감시자가 없습니다.
- **재부팅 후 수동 기동**: 커널 보안 패치나 전원 작업으로 서버가 재시작되면 모든 서비스를 사람이 접속해 다시 실행해야 합니다.
- **자원·권한 경계 미흡**: 어떤 계정과 FD 한도(`ulimit -n`), 환경 변수로 실행됐는지 셸 세션 상태에 따라 달라져 재현성이 무너집니다.
- **로그 무한 팽창**: `nohup.out`은 로테이션이 걸리지 않아 디스크 100% 장애의 단골 원인이 됩니다.

`systemd`는 모든 서비스를 전용 `cgroup` 슬라이스 안에 격리해 실행하므로 프로세스 트리 전체를 깔끔하게 추적·종료할 수 있고, 재시작 정책과 자원 한도, 표준 출력 로그(`journald`)까지 한 파일 안에서 선언적으로 관리합니다.

## 2. `.service` 유닛 해부: `[Unit]`, `[Service]`, `[Install]`과 의존성 규칙

직접 작성한 서비스 유닛 파일은 패키지 관리자가 덮어쓰는 `/usr/lib/systemd/system/`이 아니라 **`/etc/systemd/system/<name>.service`**에 두는 것이 표준입니다. 유닛 파일은 세 섹션으로 나뉘며, 그중 가장 많이 실수하는 지점이 `[Unit]`의 **순서(`After=`)와 의존성(`Wants=`/`Requires=`) 구분**입니다.

```mermaid
flowchart TD
    A["[Unit] 순서 · 의존성 선언"] -->|"After=network-online.target"| B["[Service] 프로세스 실행 · 재시작"]
    B -->|"ExecStart 실행 · cgroup 격리"| C["정상 실행 (active running)"]
    C -->|"비정상 종료 (Restart=on-failure)"| B
    C -->|"systemctl stop (SIGTERM → TimeoutStopSec)"| D["정상 종료 또는 SIGKILL"]
    E["[Install] WantedBy=multi-user.target"] -.->|"enable 시 심볼릭 링크 생성"| A
```

| 지시어 | 분류 | 실제 동작 | 주의사항 |
| :--- | :--- | :--- | :--- |
| **`After=` / `Before=`** | 시작 **순서** | 지정 유닛이 시작된 뒤 실행 | 단독으로 쓰면 대상 유닛을 자동으로 함께 시작하지 않음 |
| **`Wants=`** | 약한 **의존성** | 지정 유닛을 함께 시작(실패해도 본인 실행) | 대부분의 앱 서비스에 권장 |
| **`Requires=`** | 강한 **의존성** | 지정 유닛이 실패하면 본인도 시작 중단 | DB가 같은 호스트에 꼭 살아 있어야 할 때만 제한적 사용 |
| **`Restart=on-failure`** | 재시작 정책 | `exit 0` 외 비정상 종료·시그널 종료 시 재시작 | 웹 서버·워커 프로세스 표준 |
| **`Restart=always`** | 재시작 정책 | 정상 종료(`exit 0`)까지 포함해 무조건 재시작 | 수동 `systemctl stop`을 제외한 상시 데몬용 |

`After=network-online.target`만 적고 `Wants=network-online.target`을 빼먹으면, 네트워크 초기화 타깃이 활성화되지 않은 채 서비스가 먼저 떠서 외부 API·DB 연결 실패로 부팅 직후 크래시하는 일이 자주 발생합니다. 순서와 의존성은 항상 쌍으로 확인해야 합니다.

## 3. 백엔드 앱 실전 `.service` 유닛 템플릿

Spring Boot(또는 Go/Node.js) 백엔드 애플리케이션을 전용 비특권 계정으로 안전하게 운영할 때 출발점으로 쓸 수 있는 유닛 파일 예시입니다.

```ini
# /etc/systemd/system/order-api.service
[Unit]
Description=Order API Service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=appuser
Group=appuser
WorkingDirectory=/srv/order-api
EnvironmentFile=-/etc/order-api/env

ExecStart=/usr/bin/java -Xms512m -Xmx512m -jar /srv/order-api/app.jar

# 비정상 종료 시 5초 뒤 재시작 (무한 크래시 루프 방지는 StartLimit*로 제어)
Restart=on-failure
RestartSec=5s

# Graceful Shutdown: SIGTERM 전송 후 35초 대기, 미종료 시 SIGKILL
KillSignal=SIGTERM
TimeoutStopSec=35s

# 파일 디스크립터 한도 (limits.conf 대신 유닛에 직접 선언)
LimitNOFILE=65536

# 최소 권한 보안 강화
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=/var/log/order-api /tmp

[Install]
WantedBy=multi-user.target
```

몇 가지 실무 포인트가 담겨 있습니다.

- **`EnvironmentFile=-/etc/order-api/env`**: 앞에 `-`를 붙이면 파일이 아직 없을 때도 유닛 자체가 즉시 실패하지 않도록 허용합니다(필수 시크릿 파일이라면 `-`를 빼서 누락을 바로 잡는 편이 안전합니다).
- **`TimeoutStopSec=35s`**: `systemd` 기본값은 `90s`입니다. 애플리케이션 내부 Graceful Shutdown 유예 시간이 `30s`라면 `35s`처럼 약간 넉넉하게 맞춰 줍니다. `SIGTERM` 전달과 종료 코드 `143`/`137` 규칙은 [리눅스 시그널(SIGTERM·SIGKILL)과 PID 1 Graceful Shutdown](/posts/linux-signals-sigterm-sigkill-pid1-shutdown/)에서 자세히 다뤘습니다.
- **`LimitNOFILE=65536`**: `systemd` 서비스는 PAM 로그인 셸을 거치지 않으므로 `/etc/security/limits.conf`가 적용되지 않습니다. 반드시 유닛 내부에 `LimitNOFILE=`을 선언해야 하며, FD 한도 계층과 확인 방법은 [리눅스 파일 디스크립터(FD), 파이프·리다이렉션과 ulimit 조정](/posts/linux-file-descriptors-pipes-and-ulimit-tuning/)에서 정리했습니다.

## 4. 유닛 검증·반영 워크플로우와 `Type` 선택 기준

유닛 파일을 새로 만들거나 수정했다면 바로 `start`하기 전에 문법 검증과 데몬 리로드를 거쳐야 합니다.

```bash
# 1. 유닛 파일 문법·경로·권한 오류 사전 검사
sudo systemd-analyze verify /etc/systemd/system/order-api.service

# 2. 변경된 유닛 파일을 systemd에 반영 (필수)
sudo systemctl daemon-reload

# 3. 부팅 자동 시작 등록과 동시에 즉시 실행
sudo systemctl enable --now order-api.service

# 4. 상태·PID·최근 로그 확인
sudo systemctl status order-api.service
```

| `Type=` 값 | 완료 판정 시점 | 적합한 워크로드 | 피해야 할 경우 |
| :--- | :--- | :--- | :--- |
| **`simple`** (기본) | `ExecStart` 프로세스 생성 직후 | 포그라운드로 실행되는 JVM, Go, Node.js, Python 앱 | 내부에서 스스로 `fork()`해 데몬화하는 레거시 프로그램 |
| **`notify`** | 앱이 `sd_notify("READY=1")` 호출 시 | 준비 완료 시점을 정확히 알려야 하는 핵심 데몬 | 앱 코드에 `sd_notify` 연동이 없는 경우(타임아웃 실패) |
| **`oneshot`** | 프로세스가 종료(`exit 0`)될 때 | 초기화 스크립트, 백업 작업 (`systemd.timer`와 조합) | 상시 떠 있어야 하는 웹 서버 |
| **`forking`** | 부모 프로세스가 종료되고 자식 데몬이 남을 때 | 전통적 `PIDFile=` 방식 레거시 데몬 | 현대 포그라운드 앱(불필요한 복잡성 유발) |

## 5. `journald` 로그 조회와 디스크 용량 제어

`systemd` 유닛의 표준 출력(`stdout`)과 표준 에러(`stderr`)는 별도 리다이렉션 없이도 자동으로 `systemd-journald`에 수집됩니다. `journalctl`은 유닛, 시간 범위, 심각도(Priority), 부팅 회차별 필터를 조합해 로그를 빠르게 좁힐 수 있습니다.

```bash
# 1. 특정 서비스의 실시간 로그 추적
journalctl -u order-api.service -f

# 2. 최근 1시간 동안 warning 이상(err, crit 등) 로그만 조회
journalctl -u order-api.service --since "1 hour ago" -p warning

# 3. 이전 부팅(-1) 시점의 커널·서비스 오류 확인 (재부팅 장애 분석)
journalctl -b -1 -p err

# 4. 현재 journald가 차지하는 디스크 용량 확인 및 500MB로 즉시 정리
journalctl --disk-usage
sudo journalctl --vacuum-size=500M
```

기본 설정만 믿고 방치하면 트래픽이 많은 서버에서 `/var/log/journal/`이 수 GB까지 불어날 수 있습니다. `/etc/systemd/journald.conf.d/limits.conf`에 상한을 명시해 두면 안전합니다.

```ini
# /etc/systemd/journald.conf.d/limits.conf
[Journal]
Storage=persistent
SystemMaxUse=1G
MaxRetentionSec=14day
```

설정 저장 후 `sudo systemctl restart systemd-journald`로 반영합니다.

## 6. 운영 함정과 점검 체크리스트

> **패키지가 설치한 `/usr/lib/systemd/system/*.service` 파일을 직접 수정하지 마세요.** `apt upgrade` 등 패키지 업데이트 시 변경 내용이 덮어씌워집니다. 기존 패키지 유닛을 커스터마이징할 때는 반드시 `sudo systemctl edit <unit>`으로 `/etc/systemd/system/<unit>.service.d/override.conf` drop-in 파일을 만들어 덮어써야 합니다.
{: .prompt-warning }

- [ ] **`daemon-reload` 습관화**: 유닛 파일 수정 후 `systemctl daemon-reload`를 실행하고 `systemctl cat <unit>`으로 최종 병합 설정을 확인했는가?
- [ ] **비특권 계정 실행**: `User=`/`Group=`을 생략해 `root`로 앱이 뜨고 있지는 않은가?
- [ ] **FD·타임아웃 정렬**: 유닛에 `LimitNOFILE=`과 앱 종료 시간에 맞춘 `TimeoutStopSec=`을 명시했는가?
- [ ] **`journald` 용량 상한**: `/etc/systemd/journald.conf.d/`에 `SystemMaxUse=`와 `MaxRetentionSec=`이 설정되어 있는가?

### 참고 자료

{% linkpreview "https://www.freedesktop.org/software/systemd/man/latest/systemd.unit.html" %}

{% linkpreview "https://www.freedesktop.org/software/systemd/man/latest/systemd.service.html" %}

{% linkpreview "https://www.freedesktop.org/software/systemd/man/latest/journalctl.html" %}
