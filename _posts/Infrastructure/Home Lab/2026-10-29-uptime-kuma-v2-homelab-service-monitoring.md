---
title: "Uptime Kuma v2와 도커 소켓 격리를 활용한 홈랩 통합 서비스 모니터링 구축"
description: "홈랩 v2 인프라 완성을 위해 Uptime Kuma v2를 배포하고, 읽기 전용 도커 소켓 마운트와 멀티 도커 네트워크 격리를 적용하여 PostgreSQL·Redis·Gitea·Outline 컨테이너의 실시간 가동 상태 감시 및 Authelia 1차 인가 체계를 구축합니다."
date: 2026-10-29 10:00:00 +0900
tags: [docker-compose, homelab, monitoring, healthcheck, sso]
alt_url: /en/posts/uptime-kuma-v2-homelab-service-monitoring/
mermaid: true
---

> 홈랩 v2에 배포된 데이터베이스, 중앙 인증, Git, 지식 관리 등 모든 서비스의 가동 상태를 실시간으로 감시하기 위해, Uptime Kuma v2를 멀티 도커 네트워크에 연결하고 Authelia Forward Auth로 대시보드를 보호하는 통합 모니터링 파이프라인을 구축합니다.

> 이 글은 Uptime Kuma v2(`louislam/uptime-kuma:2`), Docker Compose, Nginx Proxy Manager, Authelia Forward Auth 환경을 기준으로 작성되었습니다.
{: .prompt-info }

---

## 1. 홈랩 관제탑으로서의 Uptime Kuma v2와 대안 비교

멀티 스택으로 구성된 홈랩에서는 핵심 인프라 컨테이너 하나가 조용히 멈추는 순간 하위 서비스 전체가 연쇄 장애를 일으킵니다.

- PostgreSQL이나 Redis가 내려가면 Authelia, Gitea, Outline이 동시에 인증·데이터 오류를 냅니다.
- LLDAP이 응답하지 않으면 도메인 전체의 SSO 로그인이 막힙니다.
- Nginx Proxy Manager의 TLS 인증서 갱신이 실패하면 모든 서브도메인 접속이 끊깁니다.

이처럼 컨테이너 비정상 종료와 내부 포트 장애를 빠르게 잡아내려면 가벼우면서도 도커 컨테이너 상태를 직접 조회할 수 있는 도구가 필요합니다. **Uptime Kuma v2(`louislam/uptime-kuma:2`)**는 기존 [Uptime Kuma v1 가이드](/posts/uptime-kuma-service-monitoring-status-page/)에서 다룬 v1 대비 내부 엔진과 알림 파이프라인, 태그·상태 페이지 관리가 개선되었으며 경량 리소스로 상시 감시하기에 적합합니다.

| 비교 항목 | Uptime Kuma v2 | Prometheus + Grafana | Docker `HEALTHCHECK` 단독 |
| :--- | :--- | :--- | :--- |
| **핵심 강점** | HTTP·TCP·도커 컨테이너 프로브, 즉시 알림, 상태 페이지 | 시계열 메트릭, CPU/메모리 추이, PromQL 알림 | 로컬 컨테이너 상태 판정 및 재시작 트리거 |
| **리소스 부담** | 경량 (단일 컨테이너) | 중형 (Exporter·TSDB·대시보드 조합) | 추가 리소스 없음 |
| **적합한 용도** | 서비스 생존 여부(Up/Down) 감시 및 푸시 알림 | 장기 리소스 추세·지연시간 히스토그램 분석 | 외부 알림 없이 단일 컨테이너 자가 복구 |

**언제 Uptime Kuma만으로 부족한가**: Uptime Kuma는 서비스가 *죽었거나 느려졌다는 사실*을 빠르게 알려주지만, *왜* JVM 힙이 찼는지 또는 PostgreSQL 커넥션 풀이 고갈되었는지까지 추적해 주지는 못합니다. 장기 리소스 추세와 병목 원인 분석까지 필요하다면 [Prometheus와 Grafana 모니터링 스택](/posts/grafana-homelab-dashboard-alerting-setup/)을 함께 운영해야 합니다.

### v1에서 v2로 마이그레이션할 때 주의사항

기존 Uptime Kuma v1(`louislam/uptime-kuma:1`)을 운영 중이었다면 이미지 태그를 `:2`로 올리기 전에 반드시 **`uptime_kuma_data`(`/app/data`) 볼륨 전체를 백업**해야 합니다. v2는 첫 기동 시 내부 SQLite 데이터베이스 스키마 마이그레이션을 자동으로 수행하며, 한 번 변환된 스키마는 v1 이미지로 되돌릴 수 없습니다. 또한 v2에서는 대규모 모니터 이력을 다루기 위한 외부 MariaDB 백엔드 옵션이 추가되었지만, 모니터 수가 수십 개 수준인 개인 홈랩에서는 기본 SQLite로도 충분하며 운영 의존성을 줄일 수 있습니다.

---

## 2. 멀티 네트워크 토폴로지 및 도커 소켓 설계

모니터링 도구는 외부 인터넷이나 호스트 포트를 열지 않고도 내부 DB 포트, CI 서비스, 웹 엔드포인트에 모두 닿아야 합니다. 따라서 Uptime Kuma 컨테이너를 세 개의 격리된 도커 네트워크에 동시에 연결하는 **멀티 네트워크 바인딩** 구조를 사용합니다.

```mermaid
flowchart TD
    Admin["관리자 브라우저"] -->|"health.namju.kim"| NPM["Nginx Proxy Manager"]
    NPM -->|"Forward Auth (group:admin)"| Auth["Authelia SSO"]
    NPM -->|"proxy_network (3001)"| UK["Uptime Kuma v2"]
    UK -->|"컨테이너 상태 조회"| Sock["/var/run/docker.sock (:ro)"]
    UK -->|"TCP 5432 / 6379"| NetDB["database_network (PG, Redis)"]
    UK -->|"내부 서비스 감시"| NetMon["monitoring_network (Gitea, Runner)"]
```

- **`proxy_network`**: Nginx Proxy Manager를 통해 대시보드(`health.namju.kim`)를 서빙하고 프록시 계층의 웹 앱 엔드포인트에 접근합니다.
- **`database_network`**: 호스트에 포트를 열지 않은 `postgres:5432`, `redis:6379`에 도커 내부 DNS로 직접 TCP 헬스체크를 수행합니다.
- **`monitoring_network`**: Gitea와 CI/CD 러너 같은 내부 개발 스택 상태를 수집합니다.

도커 컨테이너의 실행 상태(`running`, `restarting`, `exited`)를 직접 감시하기 위해 호스트의 `/var/run/docker.sock`을 `:ro` 옵션으로 마운트합니다. 다만 리눅스 유닉스 도메인 소켓 특성상 `:ro` 마운트만으로는 API 쓰기 요청을 완전히 막지 못하므로, 이 보안 경계는 마지막 운영 함정 절에서 별도로 짚습니다.

---

## 3. Uptime Kuma v2 Docker Compose 정의

`monitoring/docker-compose.yaml` 전체 명세입니다. 호스트 `ports:` 매핑을 생략해 대시보드 포트(`3001`)가 오직 `proxy_network`의 Nginx Proxy Manager를 통해서만 노출되도록 제한합니다.

```yaml
# monitoring/docker-compose.yaml
name: monitoring

services:
  uptime-kuma:
    image: louislam/uptime-kuma:2
    container_name: uptime-kuma
    restart: unless-stopped
    environment:
      TZ: Asia/Seoul
    volumes:
      - uptime_kuma_data:/app/data
      # 호스트 도커 소켓을 읽기 전용으로 마운트하여 컨테이너 상태 감시
      - /var/run/docker.sock:/var/run/docker.sock:ro
    networks:
      - proxy_network
      - monitoring_network
      - database_network

volumes:
  uptime_kuma_data:

networks:
  proxy_network:
    external: true
  monitoring_network:
    external: true
  database_network:
    external: true
```

`uptime_kuma_data` 볼륨에는 모니터 설정, 알림 채널 정보, SQLite 이력 DB가 모두 저장됩니다. 컨테이너를 재생성하거나 업그레이드하더라도 볼륨이 유지되면 기존 감시 항목과 기록이 그대로 이어집니다.

---

## 4. Authelia Forward Auth를 통한 대시보드 인가 보호

모니터링 대시보드에는 내부 컨테이너 이름, 사설 호스트명, 포트 번호, 서비스 토폴로지가 고스란히 드러납니다. Uptime Kuma 자체 로그인 화면이 있더라도 외부 노출 면적을 줄이기 위해 [Authelia Forward Auth](/posts/authelia-nginx-proxy-manager-sso-forward-auth/)를 앞단에 배치해 `group:admin` 사용자만 접근하도록 1차 차단합니다.

`identity/authelia/configuration.yml`의 ACL 규칙은 다음과 같습니다.

```yaml
# identity/authelia/configuration.yml (발췌)
access_control:
  default_policy: deny
  rules:
    - domain: health.namju.kim
      subject:
        - "group:admin"
      policy: one_factor
```

이어서 Nginx Proxy Manager에서 `health.namju.kim` 프록시 호스트를 `uptime-kuma:3001`로 연결하고, **Websockets Support** 옵션을 반드시 켭니다(Uptime Kuma UI는 Socket.IO 기반 실시간 통신을 사용합니다). 마지막으로 **Advanced** 탭에 Authelia 스니펫을 추가합니다.

```nginx
include /snippets/authelia-location.conf;
include /snippets/authelia-authrequest.conf;
```

이제 미인증 사용자가 `health.namju.kim`에 접속하면 패킷이 Uptime Kuma에 도달하기 전에 Nginx 단계에서 Authelia 로그인 포털로 리다이렉트됩니다.

---

## 5. 실무 모니터링 모니터 등록 및 알림 구성

컨테이너 생존 여부만 확인하면 프로세스는 살아 있는데 웹 응답이 502를 뱉거나 TLS 인증서가 만료된 상황을 놓칠 수 있습니다. 아래처럼 **컨테이너 계층 + HTTP/TLS 계층 + 내부 TCP 포트 계층**을 함께 등록해 사각지대를 없앱니다.

| 모니터 유형 | 대상 서비스 | 검사 방식 | 감지 대상 |
| :--- | :--- | :--- | :--- |
| **Docker Container** | `postgres`, `redis`, `lldap`, `authelia`, `gitea`, `outline` | 도커 소켓 직접 조회 | 컨테이너 크래시, OOM Kill, 재시작 루프 |
| **HTTP(s)** | `https://auth.namju.kim/api/health` | HTTP `200 OK` | Authelia API 응답 및 TLS 인증서 유효성 |
| **HTTP(s)** | `https://git.namju.kim/api/v1/version` | HTTP `200 OK` | Gitea 웹 서버 응답성 |
| **HTTP(s)** | `https://outline.namju.kim` | HTTP `200 OK` | Outline 위키 웹 가용성 |
| **TCP Port** | `postgres:5432`, `redis:6379` | TCP 소켓 핸드셰이크 | 내부 DB·캐시 포트 도달 가능 여부 |
| **TCP Port** | `git.namju.kim:2222` | TCP 소켓 핸드셰이크 | Git SSH 포트 외부 바인딩 상태 |

### 텔레그램 / 디스코드 즉시 알림 설정

**Settings → Notifications** 메뉴에서 텔레그램 봇 토큰·채팅 ID(또는 디스코드 웹훅 URL)를 등록하고 **Default enabled on all new monitors** 옵션을 체크합니다. 이렇게 설정해 두면 앞으로 새 모니터를 추가할 때마다 알림 채널 연결을 깜빡하는 실수를 막고, 장애 발생 시 즉시 모바일 푸시 알림을 받을 수 있습니다.

---

## 6. 기동 및 통합 모니터링 검증

`monitoring_network`가 아직 없다면 먼저 생성한 뒤 Uptime Kuma v2를 기동하고, 세 개의 도커 네트워크가 모두 정상 바인딩되었는지 확인합니다.

```bash
# 1. 모니터링 네트워크 생성 (미생성 시)
docker network create monitoring_network

# 2. Uptime Kuma 기동
docker compose up -d

# 3. 도커 네트워크 연결 확인
docker inspect uptime-kuma --format='{% raw %}{{range $net, $conf := .NetworkSettings.Networks}}{{$net}} {{end}}{% endraw %}'
# 출력: proxy_network monitoring_network database_network
```

브라우저에서 `https://health.namju.kim`에 접속해 Authelia 로그인을 통과한 뒤, 등록한 컨테이너·HTTP·TCP 모니터가 모두 **UP** 상태로 표시되는지 확인합니다. 알림 파이프라인이 실제로 작동하는지 검증하려면 **Test** 버튼 테스트에 더해 비중요 테스트 컨테이너를 잠시 `docker stop`해 장애 알림과 복구 알림이 모두 도착하는지 확인하는 편이 확실합니다.

---

## 7. 운영 함정과 배포 전 체크리스트

모니터링 스택을 상시 운영할 때는 도커 소켓 권한의 실제 동작 방식과 공개 상태 페이지 노출 규칙을 정확히 이해하고 있어야 합니다.

> **`/var/run/docker.sock:ro` 마운트의 실제 한계와 v1→v2 백업**: 리눅스에서 유닉스 도메인 소켓을 `:ro`로 마운트하면 소켓 파일 자체를 삭제하거나 덮어쓰는 행위만 막을 뿐, 해당 소켓을 통해 Docker 데몬에 `POST`/`DELETE` 같은 쓰기 HTTP 요청을 보내는 것은 차단하지 못합니다. 단일 관리자 홈랩에서 Authelia 뒤에 두는 기본 구성으로는 실용적이지만, 진짜 읽기 전용 API 격리가 필요하다면 `tecnativa/docker-socket-proxy`를 앞단에 두고 `CONTAINERS=1` 권한만 허용해야 합니다. 또한 v1에서 v2로 업그레이드할 때는 스키마 변경을 되돌릴 수 없으므로 반드시 `uptime_kuma_data` 볼륨을 먼저 백업하십시오.
{: .prompt-warning }

> **Socket.IO와 공개 상태 페이지(Status Page)**: 향후 외부 방문자에게 공개 상태 페이지를 열 계획이라면, `health.namju.kim` 전체에 걸려 있는 Authelia Forward Auth가 비로그인 방문자를 차단합니다. 공개 상태 페이지가 필요할 때는 Authelia ACL에 `/status/*`, `/assets/*` 경로용 `bypass` 규칙을 추가하거나 별도 공개 도메인으로 분리해야 합니다.
{: .prompt-info }

운영을 마무리하기 전 아래 4가지 항목을 점검합니다.

- [ ] Nginx Proxy Manager의 `health.namju.kim` 호스트에서 **Websockets Support**가 활성화되어 실시간 상태 갱신이 끊기지 않는가
- [ ] `uptime_kuma_data` 볼륨(SQLite DB 및 모니터 이력)이 정기 백업 대상에 포함되어 있고, v1→v2 전환 전 백업을 확보했는가
- [ ] 알림 채널의 **Test** 버튼 및 테스트 컨테이너 중지/재기동으로 장애·복구 알림 수신을 확인했는가
- [ ] `docker inspect uptime-kuma` 출력에 `proxy_network`, `monitoring_network`, `database_network` 3개 네트워크가 모두 포함되어 있는가

{% linkpreview "https://github.com/louislam/uptime-kuma" %}
