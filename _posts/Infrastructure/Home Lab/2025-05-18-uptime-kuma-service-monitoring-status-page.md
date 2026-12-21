---
title: "Uptime Kuma를 활용한 홈서버 가동시간 모니터링 및 상태 페이지 구축"
description: "Prometheus나 Grafana보다 가볍고 직관적인 오픈소스 모니터링 도구 Uptime Kuma를 Docker Compose로 배포하고, 도커 소켓 및 HTTP 헬스체크 등록, 텔레그램 즉시 알림, 커스텀 공개 상태 페이지를 구축하는 방법을 다룹니다."
date: 2025-05-18 10:00:00 +0900
tags: [docker, homelab, monitoring, healthcheck]
alt_url: /en/posts/uptime-kuma-service-monitoring-status-page/
mermaid: true
---

> 프로메테우스와 그라파나의 무거운 리소스 부담 없이, 홈서버에 구동 중인 웹 서비스와 도커 컨테이너의 가동 상태를 24시간 실시간 감시하고 장애 발생 시 텔레그램으로 즉각 통보하는 초경량 모니터링 도구 Uptime Kuma 구축 전략을 정리합니다.

> **안내:** 본 문서는 Uptime Kuma v1(`1.23.16`)을 기준으로 작성되었습니다. 최신 Uptime Kuma v2 기반 홈랩 구축 가이드는 [Uptime Kuma v2와 도커 소켓 격리를 활용한 홈랩 통합 서비스 모니터링 구축](/posts/uptime-kuma-v2-homelab-service-monitoring/) 글을 참고해 주세요.
{: .prompt-info }

---

## 1. 홈서버에 초경량 모니터링 시스템이 필요한 이유

홈랩이나 개인 서버를 운영하다 보면 배포해 둔 블로그, 개인 클라우드(Nextcloud), API 서버 등이 알 수 없는 이유로 다운되는 상황을 겪게 됩니다.

- 배포 스크립트 오작동이나 OOM(Out of Memory)으로 백엔드 프로세스가 예기치 않게 종료된 경우
- Let's Encrypt SSL 인증서 갱신이 실패하여 외부 접속이 차단된 경우
- 데이터베이스 컨테이너 헬스체크는 통과했으나 웹 서버 포트 바인딩이 유실된 경우

이러한 문제를 사전에 인지하기 위해 흔히 프로메테우스(Prometheus) + 그라파나(Grafana) 조합을 검토하곤 합니다. 하지만 홈랩 환경에서는 다음과 같은 진입 장벽이 존재합니다.

1. **과도한 메모리 및 CPU 리소스 점유**: 메트릭 수집 데몬(Exporter)과 시계열 DB(TSDB)가 상시 구동되면서 수백 MB~수 GB의 메모리를 소모합니다.
2. **높은 설정 복잡도**: 단순한 서비스 다운 알림을 받는 데도 수십 줄의 PromQL 쿼리와 Alertmanager YAML 명세 작성이 요구됩니다.

**Uptime Kuma**는 Node.js와 SQLite/Vue.js 기반의 초경량 자체 호스팅 모니터링 도구입니다. 단일 컨테이너(메모리 100MB 내외)로 구동되며, 직관적인 대시보드에서 마우스 클릭 몇 번으로 HTTP(s), TCP, DNS, 도커 컨테이너 상태를 등록하고 즉시 알림 채널을 연동할 수 있습니다.

### 1.1. Uptime Kuma vs Prometheus Blackbox Exporter 비교

외부 HTTP·TCP 엔드포인트 생존 여부(Synthetic Probing)를 감시할 때는 Uptime Kuma와 Prometheus 기반 Blackbox Exporter를 주로 비교하게 됩니다.

| 비교 항목 | Uptime Kuma v1 | Prometheus Blackbox Exporter (+ Grafana) |
| :--- | :--- | :--- |
| **컨테이너 및 메모리 부담** | 단일 컨테이너 (~100 MB 내외) | Prometheus + Blackbox Exporter + Grafana 등 다중 구성 |
| **모니터·알림 설정 방식** | 웹 UI 클릭으로 즉시 등록 및 테스트 | `prometheus.yml` 정적/동적 타깃 + PromQL 알림 규칙 |
| **Docker 컨테이너 직접 감시** | `/var/run/docker.sock` 연동 기본 내장 | 별도 cAdvisor·Node Exporter 조합 필요 |
| **공개 상태 페이지** | `/status/<slug>` 내장 제공 | 별도 상태 페이지 도구 구축 필요 |
| **지표 세밀도 및 IaC** | 업타임·응답 시간 중심 (SQLite 저장) | DNS·TLS·TTFB 단계별 히스토그램, Git 기반 코드 관리 유리 |

### 1.2. 언제 Uptime Kuma를 쓰지 말아야 하는가

애플리케이션의 p99 지연 시간 히스토그램, JVM 힙 메모리 추이, 데이터베이스 커넥션 풀 포화도처럼 고카디널리티 시계열 메트릭과 분산 추적이 필요한 경우에는 Uptime Kuma가 적합하지 않습니다. Uptime Kuma는 "이 엔드포인트와 컨테이너가 지금 살아 있는가"를 빠르게 확인하고 공개 상태 페이지로 공유하는 도구이지, 시스템 내부 병목 원인을 파고드는 APM이나 TSDB를 대체하지 않습니다. 자원 추이와 결합된 분석이 필요할 때는 [Prometheus와 Grafana 기반 모니터링 스택](/posts/grafana-homelab-dashboard-alerting-setup/)과 역할을 나누어 병행하는 편이 가장 실용적입니다.

---

## 2. 전체 아키텍처 및 헬스체크 수집 구조

Uptime Kuma는 정해진 주기(기본 60초)마다 타겟 서비스에 핑(Ping) 또는 HTTP 요청을 보내 응답 코드(200 OK)와 레이턴시를 측정합니다. 또한 호스트의 도커 소켓(`/var/run/docker.sock`)을 볼륨으로 마운트하면 개별 컨테이너의 라이프사이클 이벤트를 직접 감지할 수 있습니다.

```mermaid
flowchart TD
    subgraph Host["호스트 인프라 (Docker Host)"]
        DockerSock["Docker Daemon 소켓<br/>(/var/run/docker.sock)"]
        Services["실행 중인 서비스들<br/>(Web, DB, API Container)"]
    end
    subgraph Monitoring["모니터링 레이어 (Docker Compose)"]
        UK["Uptime Kuma Engine<br/>(Port: 3001)"]
        VolUK[("kuma_data<br/>(kuma.db SQLite 영속화)")]
        UK --> VolUK
    end
    subgraph Ingress["외부 접속 & 알림 파이프라인"]
        NPM["Nginx Proxy Manager<br/>(SSL 암호화 / status.example.com)"]
        Telegram["Telegram 봇 API<br/>(장애 발생 시 0초 즉각 푸시)"]
        Public["외부 방문자 / 팀원<br/>(공개 상태 페이지 열람)"]
    end
    UK -->|"읽기 전용 소켓 마운트"| DockerSock
    UK -->|"HTTP / TCP 헬스체크 핑"| Services
    DockerSock -.->|"컨테이너 상태 감지"| Services
    NPM -->|"http://uptime-kuma:3001"| UK
    Public -->|"HTTPS 상태 확인"| NPM
    UK -->|"장애 발생/복구 알림"| Telegram
```

---

## 3. 디렉토리 구조 및 Docker Compose 명세서

데이터가 저장될 호스트 경로를 생성하고 Compose 명세서를 작성합니다.

```text
uptime-kuma/
├── docker-compose.yml
└── data/
```

### Docker Compose 파일 작성 (`docker-compose.yml`)

도커 컨테이너 자체의 구동 상태(running, restarting, dead)를 직접 모니터링하기 위해 호스트의 도커 소켓을 **읽기 전용(`:ro`)**으로 마운트합니다.

```yaml
# docker-compose.yml
services:
  uptime-kuma:
    image: louislam/uptime-kuma:1.23.16
    container_name: uptime-kuma
    restart: always
    ports:
      - "3001:3001"
    volumes:
      - ./data:/app/data
      - /var/run/docker.sock:/var/run/docker.sock:ro # 도커 컨테이너 모니터링용 (읽기 전용)
    environment:
      - UPTIME_KUMA_PORT=3001
      - TZ=Asia/Seoul
    networks:
      - homelab-network
    security_opt:
      - no-new-privileges:true

networks:
  homelab-network:
    name: homelab-network
    driver: bridge
```

> `/var/run/docker.sock`은 호스트의 도커 데몬을 제어할 수 있는 루트 권한 통로입니다. 보안 사고를 방지하기 위해 반드시 읽기 전용 플래그(`:ro`)를 붙이고, 컨테이너에 `no-new-privileges:true` 보안 옵션을 명시해야 합니다.
{: .prompt-danger }

컨테이너를 백그라운드로 실행합니다:

```bash
docker compose up -d
```

---

## 4. 리버스 프록시(NPM) 연동 및 웹소켓 설정

Uptime Kuma 대시보드는 실시간 하트비트(Heartbeat) 차트와 레이턴시 그래프를 WebSocket을 통해 브라우저로 스트리밍합니다. Nginx Proxy Manager 설정 시 **Websockets Support**가 필수적입니다.

### NPM 프록시 호스트 설정 가이드

1. **Domain Names**: `status.example.com`
2. **Forward Scheme / IP / Port**: `http` / `uptime-kuma` (또는 로컬 IP) / `3001`
3. **Websockets Support**: **ON (반드시 활성화)**
4. **SSL 설정**: Let's Encrypt 인증서 발급, `Force SSL` 및 `HTTP/2 Support` 활성화

만약 웹소켓 설정이 비활성화되어 있다면, 대시보드 상단에 `Cannot connect to the socket server` 경고 배너가 지속적으로 출력되거나 실시간 핑 갱신이 멈추게 됩니다.

---

## 5. 핵심 모니터링 타겟 등록 및 실무 활용

초기 접속(`https://status.example.com`) 시 관리자 계정을 생성한 뒤, 대시보드 좌측 상단의 **Add New Monitor** 버튼을 눌러 모니터를 등록합니다.

### 5.1 HTTP(s) 웹 서비스 및 SSL 만료일 감지

웹 사이트나 API 엔드포인트를 감시할 때 가장 기본이 되는 방식입니다.

- **Monitor Type**: `HTTP(s)`
- **URL**: `https://api.example.com/health`
- **Heartbeat Interval**: `60`초
- **Retries**: `2`회 (일시적인 네트워크 지연으로 인한 오탐 방지)
- **Certificate Expiry Notification**: `ON`
  - 인증서 만료 14일, 7일 전에 사전 경고 알림을 발송하도록 설정하여 만료 사고를 예방합니다.

### 5.2 도커 컨테이너 직접 감시 (Docker Container)

포트가 외부에 노출되지 않은 백그라운드 워커 컨테이너(예: Celery, n8n 워커)의 프로세스 생존 여부를 감시합니다.

- **Monitor Type**: `Docker Container`
- **Docker Daemon**: `Local (/var/run/docker.sock)`
- **Container Name / ID**: `n8n-app` 또는 `n8n-postgres`

컨테이너가 비정상 종료되어 종료 코드(Exit Code 1 등)로 떨어지거나 재시작 루프에 빠지면 즉시 감지됩니다.

### 5.3. 텔레그램 즉시 장애 알림 연동

장애가 발생했을 때 1초 이내에 모바일 푸시 알림을 받을 수 있도록 텔레그램 봇을 연동합니다.

1. 텔레그램 `@BotFather`를 통해 새 봇을 생성하고 `API Token`을 발급받습니다.
2. 알림을 수신할 채널 또는 사용자 ID(`Chat ID`)를 확인합니다.
3. Uptime Kuma 설정 메뉴의 **Settings > Notification > Setup Notification**으로 이동합니다.
4. **Notification Type**: `Telegram` 선택 후 파라미터를 입력합니다:
   - **Bot Token**: `123456789:AAHxxxxxxxxx_xxxxxxxxx` (마스킹 처리)
   - **Chat ID**: `987654321`

```text
[장애 감지 알림 메시지 예시]
🔴 [Service Down] api-gateway
URL: https://api.example.com/health
Error: 502 Bad Gateway
Time: 2026-11-01 10:45:12 (KST)
```

복구되었을 때는 초록색 배너와 함께 서비스가 다시 온라인으로 돌아왔다는 회복 메시지가 자동으로 전송됩니다. 장애 이력을 Notion에 아카이빙하거나 후속 자동 복구 흐름을 연결하고 싶다면 Webhook 알림을 [셀프호스팅 n8n 워크플로우](/posts/n8n-self-hosted-workflow-automation/)로 전달해 확장할 수 있습니다.

---

## 6. 커스텀 공개 상태 페이지(Status Page) 구축

Uptime Kuma의 가장 실용적인 기능 중 하나는 사내 동료나 외부 사용자에게 보여줄 수 있는 **공개 상태 페이지(Status Page)**를 몇 번의 클릭만으로 생성할 수 있다는 점입니다.

```mermaid
flowchart TD
    Admin["관리자 콘솔<br/>(비공개 관리자 영역)"] -->|"모니터 그룹핑"| Page["Status Page 생성<br/>(/status/homelab)"]
    Page --> GroupA["Core Infrastructure<br/>(DNS, Proxy, Docker Engine)"]
    Page --> GroupB["Web Applications<br/>(Blog, API, Nextcloud)"]
    Page --> GroupC["Automation Services<br/>(n8n, Stirling-PDF)"]
```

### 상태 페이지 구성 단계

1. 대시보드 상단 메뉴에서 **Status Pages**를 클릭하고 **New Status Page**를 생성합니다.
2. **Title**: `Namju's Homelab Status`
3. **URL Slug**: `/status/homelab`
4. **Description**: `실시간 홈서버 인프라 및 서비스 가동률 대시보드`
5. **Group Services**:
   - `Core Infras`: NPM, PostgreSQL, Redis
   - `Applications`: Blog, Uptime Kuma, n8n
6. **Custom CSS / Footer**: 회사 로고나 개인 블로그 링크(`https://namju.kim`)를 푸터에 등록합니다.

완성된 상태 페이지는 로그인 세션 없이도 누구나 열람할 수 있으며, 90일간의 서비스 업타임 퍼센트(예: 99.98%)와 일자별 가동 기록을 바 차트로 투명하게 공개할 수 있습니다.

---

## 7. 운영 함정 및 마무리 체크리스트

Uptime Kuma는 설정이 단순한 만큼 운영 중 놓치기 쉬운 함정 몇 가지를 미리 짚어 두어야 합니다.

> **운영 함정 주의:** Uptime Kuma가 감시 대상 서비스와 동일한 물리 홈서버에서 돌아가면, 정전·공유기 장애·호스트 커널 패닉이 발생했을 때 모니터링 컨테이너도 함께 내려가 알림 자체가 발송되지 않습니다. 외부 접속이 중요한 서비스라면 저가형 외부 VPS나 클라우드 무료 티어에서 별도 외부 핑 체크를 병행해야 합니다. 또한 **Settings > Monitor History**에서 SQLite 보관 기간(예: 90~180일)을 제한하지 않으면 `kuma.db` 파일이 계속 커져 디스크 I/O와 백업 시간이 늘어납니다.
{: .prompt-warning }

운영 투입 전 아래 4가지 항목을 최종 점검합니다.

- [ ] **도커 소켓 최소 권한 적용**: `/var/run/docker.sock`을 `:ro`로 마운트하고 `no-new-privileges:true` 옵션을 적용했는가? (외부 노출 시 v2 + Socket Proxy 전환 검토)
- [ ] **NPM WebSocket 지원 확인**: 리버스 프록시에서 `Websockets Support`가 켜져 있고 대시보드에 소켓 연결 경고가 없는가?
- [ ] **오탐 방지 및 SSL 만료 알림**: HTTP 모니터에 `Retries: 2` 이상을 지정하고 HTTPS 엔드포인트의 인증서 만료 사전 알림을 켰는가?
- [ ] **알림 발송 테스트 및 이력 보관 제한**: 텔레그램 테스트 알림 수신을 확인하고, `kuma.db` 히스토리 보관 주기를 설정했는가?

### 참고 자료

{% linkpreview "https://github.com/louislam/uptime-kuma" %}

{% linkpreview "https://github.com/prometheus/blackbox_exporter" %}
