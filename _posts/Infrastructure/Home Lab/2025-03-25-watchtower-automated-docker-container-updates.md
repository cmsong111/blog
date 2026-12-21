---
title: "Watchtower를 활용한 도커 컨테이너 이미지 무중단 자동 갱신"
description: "홈서버에서 구동 중인 수많은 도커 컨테이너 이미지를 매번 수동으로 업데이트하지 않고, Watchtower를 통해 백그라운드에서 주기적으로 최신 이미지를 감지·갱신하며 메신저 알림까지 자동화하는 실무 구성법을 소개합니다."
date: 2025-03-25 10:00:00 +0900
tags: [docker, homelab, automation]
alt_url: /en/posts/watchtower-automated-docker-container-updates/
mermaid: true
---

> 홈서버에 서비스가 늘어날수록 보안 패치와 기능 업데이트가 적용된 최신 도커 이미지를 지속해서 유지 관리하는 것은 번거로운 일입니다. 그렇다고 무작정 모든 컨테이너를 일괄 업데이트하면 DB 스키마 충돌이나 서비스 장애를 겪게 됩니다. Watchtower를 활용해 라벨(Label) 기반 선별적 업데이트 전략을 수립하고, 크론(Cron) 스케줄링과 디스코드/텔레그램 알림을 연동해 안전하고 자율적인 홈서버 유지보수 파이프라인을 구축한 과정을 공유합니다.

> **안내 (`containrrr/watchtower` 유지보수 중단):** 공식 `containrrr/watchtower` 저장소는 2025년 12월 17일부로 아카이브되어 유지보수가 중단되었으며, Docker Engine 29 이상 환경에서는 구버전 Docker API 호환성 문제가 발생할 수 있습니다. 기존 설정과 라벨을 그대로 유지하려면 커뮤니티 드롭인 포크(`nickfedor/watchtower`)로 이미지를 교체해 사용하시고, 신규 도입을 고려 중이라면 WUD, Diun, Freshdock 등의 대안 도구를 검토하시는 것을 권장합니다.
{: .prompt-warning }

---

## 1. 홈서버 수동 업데이트의 딜레마와 도구 비교

홈서버 환경을 구축하고 나면 [Nginx Proxy Manager와 Cloudflare DDNS](/posts/cloudflare-ddns-nginx-proxy-manager-wildcard-ssl/), [Portainer](/posts/portainer-business-docker-container-git-stacks/), AdGuard Home, 각종 미디어 서버 등 10~20개가 넘는 컨테이너가 24시간 내내 상시 가동됩니다.

하지만 운영 기간이 길어질수록 다음과 같은 딜레마에 부딪히게 됩니다.

1. **보안 취약점 방치**: OpenSSL, cURL, 런타임 라이브러리의 중요 보안 취약점(CVE)이 패치된 새 이미지가 레지스트리에 릴리즈되어도, 일일이 확인하고 `docker pull`을 수행하기 귀찮아 수개월 동안 구버전 컨테이너가 방치됩니다.
2. **무차별적 자동 업데이트의 위험성 (Breaking Change)**: 모든 컨테이너를 무턱대고 최신(`latest`) 버전으로 자동 업데이트하면, PostgreSQL이나 MariaDB 같은 데이터베이스 컨테이너의 메이저 버전이 올라가며 데이터 디렉토리 포맷이 깨지거나, 설정 파일 문법이 변경되어 서비스 전체가 다운되는 사고가 발생합니다.
3. **디스크 용량 잠식 (Dangling Images)**: 수동으로 이미지를 갱신하다 보면 이전 버전의 오래된 `<none>` 태그 이미지들이 호스트 디스크에 누적되어, 용량이 제한적인 홈서버 SSD를 가득 채우게 됩니다.

컨테이너 이미지 업데이트 전략을 정할 때는 **자동 교체**, **Git PR 기반 검토**, **알림 전용 감시**, **수동 갱신** 네 가지 방식을 비교해 서비스 성격에 맞게 조합하는 것이 안전합니다.

| 도구 / 방식 | 동작 방식 | GitOps 호환성 | Stateful DB 안전성 | 유지보수 상태 및 적합한 용도 |
| :--- | :--- | :--- | :--- | :--- |
| **Watchtower** (`nickfedor/watchtower`) | 데몬이 새 다이제스트 감지 시 즉시 풀 및 컨테이너 재생성 | 낮음 (Git 선언과 드리프트 발생) | Opt-in 라벨 제외 필수 | `containrrr` 아카이브 후 포크 유지. `:latest` 추적 Stateless 유틸리티 |
| **Renovate** | Git 저장소의 `compose.yaml` 이미지 태그·다이제스트를 PR로 갱신 | 매우 높음 (Git이 단일 진실 공급원) | 높음 (릴리즈 노트 확인 후 머지) | 활발히 유지. Portainer GitOps·버전 핀닝 중심 스택 |
| **Diun** | 새 이미지 릴리즈만 감지해 Discord/Slack 알림 발송 (교체 안 함) | 높음 (수동·Git 반영 결정) | 매우 높음 (자동 재시작 없음) | 활발히 유지. DB·인증 서버 등 변경 통제가 필요한 서비스 |
| **수동 업데이트** (`docker compose pull`) | 운영자가 유지보수 시간에 직접 백업 후 명령 실행 | 보통 | 가장 높음 (백업·검증 선행) | 메이저 업그레이드가 필요한 DB·볼트 서비스 |

이 글에서는 **Stateless 유틸리티만 Opt-in 라벨로 선별해 자동 갱신하고, Stateful 데이터베이스는 제외하며, 모든 교체 내역을 메신저로 통보받는** Watchtower 구성을 기준으로 정리합니다.

---

## 2. Watchtower 동작 원리와 컨테이너 교체 흐름

Watchtower는 도커 호스트 내부에서 작은 데몬 컨테이너로 동작하며, 지정된 스케줄에 따라 실행 중인 컨테이너들의 이미지 다이제스트(Digest SHA256)를 원격 레지스트리와 비교합니다.

```mermaid
flowchart TD
    Cron["Cron 스케줄러 (매일 04:00)"]
    WT["Watchtower 데몬 (Opt-in 필터)"]
    Sock["Docker Engine (/var/run/docker.sock)"]
    Reg["원격 레지스트리 (Docker Hub / GHCR)"]
    Hook["Discord / Telegram (Shoutrrr 알림)"]

    Cron -->|"1. 정기 점검 트리거"| WT
    WT -->|"2. enable=true 컨테이너 조회"| Sock
    WT -->|"3. 원격 SHA256 다이제스트 비교"| Reg
    Reg -.->|"4. 변경 시 새 이미지 풀"| WT
    WT -->|"5. SIGTERM 종료 후 재생성 및 정리"| Sock
    WT -->|"6. 업데이트 리포트 전송"| Hook
```

새로운 이미지가 발견되면 Watchtower는 다음과 같은 일련의 작업을 무중단에 가깝게 자율적으로 처리합니다:
1. 기존 컨테이너가 사용하던 동일한 런타임 인자(네트워크, 포트 매핑, 볼륨 바인딩, 환경 변수 등)를 그대로 복제하여 기억합니다.
2. 기존 컨테이너에 `SIGTERM` 시그널을 보내 애플리케이션을 안전하게 종료(Graceful Shutdown)합니다.
3. 최신 이미지로 컨테이너를 다시 시작하고, 기존에 남아있던 구버전 이미지를 호스트에서 완전히 삭제(Prune)하여 디스크를 청소합니다.
4. 어떤 컨테이너가 어떤 이미지로 업데이트되었는지 디스코드/텔레그램 채널로 리포트를 발송합니다.

---

## 3. Opt-in 모드 기반 `compose.yaml` 및 알림 구성

Watchtower를 배포할 때 가장 중요한 엔지니어링 결정은 **Opt-in(명시적 선택) 방식**을 채택하는 것입니다. 기본 모드인 Opt-out(모든 컨테이너 대상, 특정 컨테이너만 제외)을 사용하면 실수로 새로 올린 DB 컨테이너까지 업데이트되어 장애를 유발할 수 있습니다.

### 3.1 환경 변수 분리 (`.env`)

알림을 수신할 웹훅 URL과 시간대를 정의합니다.

```ini
# .env (Watchtower 스택 디렉토리)
TZ=Asia/Seoul

# Discord 웹훅 URL (Shoutrrr 포맷)
# 형식: discord://token@webhookid
DISCORD_WEBHOOK_URL=discord://your-masked-token-xxxx@123456789012345678

# Telegram 알림을 사용할 경우:
# 형식: telegram://bot_token@telegram?channels=chat_id
# TELEGRAM_WEBHOOK_URL=telegram://123456789:ABCdef-masked-token@telegram?channels=-100123456789
```

> Watchtower는 다양한 메신저 알림을 위해 [Shoutrrr](https://containrrr.dev/shoutrrr/) 라이브러리를 내장하고 있습니다. Discord 웹훅 URL(`https://discord.com/api/webhooks/12345/token`)을 Shoutrrr 형식으로 변환할 때는 `discord://token@12345` 형태로 프로토콜과 인자 순서를 변경해야 합니다.
{: .prompt-tip }

### 3.2 완성형 `compose.yaml` 정의

```yaml
# compose.yaml (Watchtower 스택)
name: homelab-watchtower

services:
  watchtower:
    image: containrrr/watchtower:latest
    container_name: watchtower
    restart: unless-stopped
    volumes:
      - /etc/localtime:/etc/localtime:ro
      - /var/run/docker.sock:/var/run/docker.sock:rw # 컨테이너 제어 및 재생성을 위해 rw 필수
    environment:
      - TZ=${TZ}
      # 1. 스케줄링: 매일 새벽 4시 정각에 검사 (Cron 6필드 형식: 초 분 시 일 월 요일)
      - WATCHTOWER_SCHEDULE=0 0 4 * * *
      
      # 2. 안전 모드 (Opt-in): 특정 라벨이 붙은 컨테이너만 갱신
      - WATCHTOWER_LABEL_ENABLE=true
      
      # 3. 디스크 정리: 갱신 후 구버전 이미지 자동 삭제 (docker image prune 효과)
      - WATCHTOWER_CLEANUP=true
      
      # 4. 서비스 가용성: 중지된 컨테이너는 갱신 대상에서 제외
      - WATCHTOWER_INCLUDE_STOPPED=false
      
      # 5. 롤링 리스타트: 컨테이너들을 한꺼번에 재시작하지 않고 순차적으로 교체
      - WATCHTOWER_ROLLING_RESTART=true
      
      # 6. 알림 설정 (Shoutrrr)
      - WATCHTOWER_NOTIFICATIONS=shoutrrr
      - WATCHTOWER_NOTIFICATION_URL=${DISCORD_WEBHOOK_URL}
      - WATCHTOWER_NOTIFICATION_TEMPLATE={% raw %}{{- range . -}}📦 Container: {{.Name}} ({{.ImageName}})\n🔄 Status: {{.State}}\n{{- end -}}{% endraw %}
      
      # 7. 기타: Watchtower 자체 컨테이너도 갱신 대상에 포함할지 여부
      - WATCHTOWER_NO_STARTUP_MESSAGE=false
    labels:
      # Watchtower 자체도 최신 이미지로 자동 갱신되도록 라벨 부여
      - "com.centurylinklabs.watchtower.enable=true"
    networks:
      - npm-network

networks:
  npm-network:
    external: true
```

컨테이너를 실행합니다:

```bash
docker compose up -d
```

---

## 4. Stateless와 Stateful 컨테이너 분류 및 도입 금지 기준

`WATCHTOWER_LABEL_ENABLE=true` 옵션을 적용했으므로, 이제 아무 라벨도 붙지 않은 일반 컨테이너들은 Watchtower의 감시망에서 완전히 제외됩니다. 홈서버의 서비스들을 특성에 따라 **Stateless 서비스**와 **Stateful 서비스**로 먼저 분류한 뒤 라벨을 선별 적용해야 합니다.

| 서비스 분류 | 자동 업데이트 정책 | 대표 예시 |
| :--- | :--- | :--- |
| **Stateless 유틸리티** | Opt-in 허용 (`enable=true`) | Cloudflare DDNS, AdGuard Home, IT-Tools, Speedtest Tracker |
| **인그레스 / 프록시** | 새벽 시간대 Opt-in 허용 | Nginx Proxy Manager (설정·인증서 볼륨 분리 기준) |
| **데이터베이스** | 자동 업데이트 금지 (`enable=false`) | PostgreSQL, MariaDB, MySQL, Redis(영속화 사용 시) |
| **보안 핵심 볼트 / 인증** | 릴리즈 노트 검토 후 수동 갱신 | Vaultwarden, Authelia, LLDAP |

### 4.1 자동 업데이트를 적극 권장하는 서비스 (Stateless)

설정 파일이 볼륨으로 잘 분리되어 있고, 이미지 교체만으로 즉시 최신 보안 패치 혜택을 볼 수 있는 서비스들입니다. 대상 서비스의 `compose.yaml`에 아래 라벨을 추가합니다:

```yaml
labels:
  - "com.centurylinklabs.watchtower.enable=true"
```

- **Cloudflare DDNS (`favonia/cloudflare-ddns`)**: 공인 IP를 감지하는 바이너리 데몬으로 언제든 재시작되어도 무방합니다.
- **Nginx Proxy Manager (`jc21/nginx-proxy-manager`)**: 웹 콘솔과 Nginx 엔진으로, 데이터와 인증서가 볼륨에 영속화되어 있어 마이너/패치 버전 갱신이 안전합니다.
- **AdGuard Home / Pi-hole**: DNS 차단 목록 및 코어 엔진 최신화.
- **IT-Tools, Speedtest Tracker 등**: 데이터베이스 마이그레이션이 없는 순수 유틸리티 웹 서비스.

### 4.2 자동 업데이트를 절대 금지해야 하는 서비스 (Stateful)

다음 서비스들에는 **절대로 라벨을 추가하지 않거나**, 명시적으로 `false`를 선언해야 합니다:

```yaml
labels:
  - "com.centurylinklabs.watchtower.enable=false"
```

- **관계형 데이터베이스 (PostgreSQL, MySQL, MariaDB)**:
  - 예: PostgreSQL 16 ➔ 17로 자동 업데이트되면 데이터 디렉토리 바이너리 포맷 불일치로 컨테이너가 크래시 루프에 빠집니다 (`FATAL: database files are incompatible with server`).
  - 데이터베이스는 반드시 수동 백업(`pg_dump`)을 수행한 후 계획된 유지보수 시간에 업그레이드해야 합니다.
- **암호화 볼트 (Vaultwarden / Bitwarden)**:
  - 개인 비밀번호를 관리하는 핵심 서비스는 예기치 않은 버그로 인한 데이터 락다운을 방지하기 위해 릴리즈 노트를 직접 검토한 후 수동 업데이트하는 것이 안전합니다.

**언제 Watchtower를 쓰지 말아야 하는가**: 모든 이미지 태그나 SHA 다이제스트를 Git 저장소에 고정(Pinning)해 두고 Renovate나 Dependabot PR을 거쳐 배포하는 엄격한 GitOps 환경에서는 Watchtower를 쓰지 않는 편이 맞습니다. Watchtower가 호스트에서 이미지를 독자적으로 교체하면 Git에 선언된 버전과 실제 실행 중인 컨테이너가 어긋나는 드리프트(Drift)가 발생하기 때문입니다. Watchtower는 `:latest`나 `:2`처럼 부동 태그(Floating Tag)를 의도적으로 추적하는 경량 스택에만 한정해 사용하는 것이 안전합니다.

---

## 5. 1회성 수동 실행(`--run-once`) 및 알림 검증

Watchtower가 정상적으로 동작하는지 확인하기 위해 새벽 4시까지 기다릴 필요는 없습니다. `--run-once` 플래그를 주어 1회성 즉시 점검을 트리거할 수 있습니다.

### 5.1 1회성 수동 실행 및 알림 테스트

다음 명령어로 Watchtower 컨테이너에 1회 실행 시그널을 전달하거나 임시 컨테이너로 검증합니다:

```bash
docker exec -it watchtower /watchtower --run-once
```

Watchtower가 도커 소켓을 스캔하여 대상 컨테이너들의 이미지를 검사하고, 변경 사항이 있을 경우 아래와 같은 알림이 디스코드 채널에 실시간으로 전송됩니다:

```text
[Watchtower Update Report]
📦 Container: cloudflare-ddns (favonia/cloudflare-ddns:latest)
🔄 Status: Updated (pulled new digest: sha256:4a8f9c...)

📦 Container: nginx-proxy-manager (jc21/nginx-proxy-manager:latest)
🔄 Status: Updated (pulled new digest: sha256:7b2e1a...)
```

이로써 관리자는 아침에 일어나 디스코드 알림만 확인하면 어떤 컨테이너가 최신 패치되었는지 한눈에 파악할 수 있습니다.

---

## 6. 운영 함정, 점검 체크리스트 및 참고 자료

Nginx Proxy Manager(NPM)를 포함해 호스트 도커 소켓을 다루는 Watchtower를 운영할 때는 다음 두 가지 함정을 반드시 통제해야 합니다.

1. **약 5~10초간의 프록시 순단**:
   - NPM 컨테이너가 새 이미지로 교체되는 동안 외부 트래픽(443 포트)이 일시적으로 중단됩니다.
   - 따라서 스케줄을 트래픽이 거의 없는 **새벽 4시(`0 0 4 * * *`)**로 설정하고 `WATCHTOWER_ROLLING_RESTART=true`로 순차 교체를 강제하는 것이 중요합니다.
2. **도커 소켓 쓰기 권한(`:rw`)과 HTTP API 노출 위험**:
   - Watchtower는 컨테이너를 직접 `stop`, `rm`, `create`해야 하므로 `/var/run/docker.sock` 마운트 시 `:ro`가 아닌 **`:rw` 권한이 필수**입니다.

> `/var/run/docker.sock:rw` 권한을 가진 Watchtower에서 `WATCHTOWER_HTTP_API_UPDATE` 같은 HTTP API 엔드포인트를 외부에 노출하면 원격 컨테이너 조작 경로가 열릴 수 있습니다. Watchtower 컨테이너는 포트를 외부에 바인딩하지 말고 내부 네트워크에만 격리해 운영해야 합니다.
{: .prompt-warning }

### 6.1 적용 전 점검 체크리스트

- [ ] Docker Engine 29 이상 환경이라면 아카이브된 `containrrr/watchtower` 대신 `nickfedor/watchtower:latest` 또는 Diun·Renovate 대안을 선택했는가?
- [ ] `WATCHTOWER_LABEL_ENABLE=true`로 Opt-in 모드를 켜서 새로 추가되는 컨테이너가 실수로 자동 갱신되지 않도록 막았는가?
- [ ] 데이터베이스와 암호화 볼트 컨테이너는 메이저 버전을 고정하고 `com.centurylinklabs.watchtower.enable=true` 라벨을 제외했는가?
- [ ] `docker exec -it watchtower /watchtower --run-once` 실행 후 Discord 또는 Telegram으로 테스트 알림 수신을 확인했는가?

### 6.2 참고 자료

{% linkpreview "https://github.com/nicholas-fedor/watchtower" %}
{% linkpreview "https://crazymax.dev/diun/" %}
{% linkpreview "https://docs.renovatebot.com/" %}
