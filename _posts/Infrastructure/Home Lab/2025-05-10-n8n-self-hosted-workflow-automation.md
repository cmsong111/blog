---
title: "n8n을 활용한 셀프호스팅 워크플로우 이벤트 자동화 구축"
description: "Zapier의 오픈소스 대안인 n8n을 Docker Compose와 PostgreSQL 기반으로 홈서버에 셀프호스팅하고, NPM 리버스 프록시와 웹소켓 연동 및 이벤트 기반 알림 자동화 파이프라인을 구축하는 실무 가이드를 정리합니다."
date: 2025-05-10 10:00:00 +0900
tags: [docker, homelab, automation, rest-api]
alt_url: /en/posts/n8n-self-hosted-workflow-automation/
mermaid: true
---

> Zapier나 Make 같은 클라우드 SaaS의 유료 플랜 비용과 데이터 프라이버시 한계를 극복하기 위해, 오픈소스 워크플로우 자동화 도구인 n8n을 Docker Compose와 PostgreSQL 기반으로 직접 호스팅하고 웹훅 수신부터 알림 발송까지 안정적인 이벤트 파이프라인을 구축하는 과정을 다룹니다.

---

## 1. 워크플로우 자동화 도구의 셀프호스팅 필요성

사이드 프로젝트나 홈랩을 운영하다 보면 수많은 반복 작업과 이벤트 알림을 자동화해야 하는 순간이 찾아옵니다.

- 서버 헬스체크 실패나 컨테이너 다운 이벤트 발생 시 텔레그램이나 슬랙으로 긴급 알림 전송
- 깃허브 웹훅(Webhook)을 수신하여 릴리즈 노트 파싱 후 노션 데이터베이스에 자동 기록
- 주기적인 백업 완료 로그를 집계하여 일일 리포트 생성 및 이메일 발송

이러한 파이프라인을 구축할 때 흔히 Zapier나 Make를 먼저 떠올리게 됩니다. 하지만 클라우드 SaaS 서비스는 다음과 같은 명확한 한계를 지닙니다.

1. **무료 플랜의 실행 횟수(Task Run) 제한**: 1분에 한 번씩 헬스체크를 수행하거나 대량 웹훅을 처리하면 월간 한도가 순식간에 소진됩니다.
2. **데이터 외부 유출 및 보안 우려**: 사내 내부 API 토큰, 서버 접속 키, 민감한 페이로드가 제3자 클라우드 서버를 경유해야 합니다.
3. **복잡한 로직 및 커스텀 코드 실행의 제약**: JavaScript(Node.js)나 Python 스크립트를 자유롭게 실행하고 외부 라이브러리를 바인딩하는 데 제약이 큽니다.

**n8n(nodemation)**은 페어코드 라이선스(Fair-code) 기반의 워크플로우 자동화 도구입니다. 400여 개 이상의 노드 연동을 기본 지원하며, 자체 호스팅 환경에서는 실행 횟수나 워크플로우 개수에 제약 없이 파이프라인을 구동할 수 있습니다.

### 1.1. n8n 셀프호스팅 vs GitHub Actions vs Zapier/Make 비교

자동화 도구를 고를 때는 이벤트 트리거 방식, 비밀값 보관 위치, 유지보수 부담을 함께 비교해야 합니다.

| 비교 항목 | n8n 셀프호스팅 (Docker + PostgreSQL) | GitHub Actions (Cron / Webhook) | 클라우드 SaaS (Zapier / Make) |
| :--- | :--- | :--- | :--- |
| **실행 횟수 제한** | 무제한 (호스트 CPU/RAM 한도 내) | 무료 티어 월간 분(Minutes) 제한 | 태스크·오퍼레이션 단위 과금 |
| **데이터·토큰 보관** | 로컬 홈랩·사설 네트워크 내부 유지 | GitHub 클라우드 러너(또는 셀프호스티드 러너) | 제3자 SaaS 클라우드 경유 |
| **실시간 웹훅·비주얼 편집** | 상시 대기 웹훅 + 노드 캔버스 UI | `repository_dispatch` 등 제한적, YAML 코드 중심 | 웹훅 + 노코드 UI |
| **커스텀 코드·내부망 접근** | JS/Python Code 노드, 내부 Docker 서비스 직접 호출 | 코드 자유도 높음, 내부망 접근은 별도 터널 필요 | 제한적이거나 상위 유료 플랜 필요 |
| **운영 부담** | 이미지 업데이트, DB 백업, 리버스 프록시 관리 | 러너 관리 불필요 (YAML 유지보수만) | 없음 |

### 1.2. 언제 n8n을 쓰지 말아야 하는가

초당 수천 건을 처리해야 하는 초저지연 이벤트 스트리밍이나, Git 코드 리뷰와 단위 테스트(CI)로 엄격하게 검증해야 하는 핵심 비즈니스 로직이라면 n8n 대신 전용 백엔드 워커나 메시지 브로커로 구현하는 편이 맞습니다. 반대로 Git 저장소 빌드·배포 자동화처럼 CI/CD와 밀결합된 작업은 GitHub Actions에 맡기고, n8n은 웹훅 수신·알림 라우팅·외부 SaaS 연동 같은 운영 글루(Glue) 파이프라인에 집중시키는 것이 유지보수에 유리합니다.

---

## 2. 전체 아키텍처 및 네트워크 통신 구조

n8n의 기본 설정은 단일 SQLite 파일을 데이터베이스로 사용합니다. 하지만 수많은 이벤트가 비동기로 유입되는 워크플로우 엔진 특성상 SQLite는 동시 트랜잭션 쓰기 락(Lock) 이슈와 영속성 불안정성을 야기할 수 있습니다. 따라서 안정적인 프로덕션급 홈랩 구성을 위해 **PostgreSQL 16**을 전용 데이터베이스로 연동합니다.

또한 n8n 웹 UI의 실시간 노드 실행 상태 스트리밍 및 로그 갱신을 위해 **웹소켓(WebSocket)**을 지원하는 Nginx Proxy Manager(NPM)를 리버스 프록시 앞단에 배치합니다.

```mermaid
flowchart TD
    subgraph External["외부 클라이언트 및 서비스"]
        User["사용자 브라우저 (n8n UI)"]
        GitHub["GitHub / 외부 웹훅"]
        Telegram["Telegram / Slack Bot API"]
    end
    subgraph ReverseProxy["리버스 프록시 레이어"]
        NPM["Nginx Proxy Manager\n(SSL 암호화 / 웹소켓 프록시)"]
    end
    subgraph DockerNet["Docker Bridge Network (homelab-network)"]
        N8N["n8n Automation Engine<br/>(Port: 5678)"]
        PG["PostgreSQL 16 DB<br/>(Port: 5432 격리)"]
        VolN8N[("n8n_data<br/>(워크플로우 설정/암호화 키)")]
        VolPG[("postgres_data<br/>(실행 히스토리/메타데이터)")]
        N8N --> VolN8N
        PG --> VolPG
        N8N -->|"JDBC 연결 & 상태 기록"| PG
    end
    User -->|"HTTPS :443 + WSS"| NPM
    GitHub -->|"POST /webhook/*"| NPM
    NPM -->|"http://n8n:5678"| N8N
    N8N -->|"API 호출 & 알림 발송"| Telegram
```

---

## 3. 디렉토리 구조 및 Docker Compose 명세서

n8n 설정 파일과 PostgreSQL 데이터가 안전하게 마운트될 수 있도록 호스트 디렉토리를 구조화합니다.

```text
n8n/
├── docker-compose.yml
├── .env
└── data/
    ├── n8n/
    └── postgres/
```

### 3.1 환경 변수 정의 (`.env`)

민감한 데이터베이스 비밀번호와 웹훅 도메인 주소는 별도의 `.env` 파일로 분리합니다.

```env
# .env
# PostgreSQL 설정
POSTGRES_USER=n8n_admin
POSTGRES_PASSWORD=n8n_secure_db_password_xxxx
POSTGRES_DB=n8n

# n8n 서비스 도메인 및 웹훅 설정
DOMAIN_NAME=n8n.example.com
SUBDOMAIN=n8n
GENERIC_TIMEZONE=Asia/Seoul
N8N_ENFORCE_SETTINGS_FILE_PERMISSIONS=true
N8N_ENCRYPTION_KEY=your_generated_random_32char_key_xxxx
```

> `N8N_ENCRYPTION_KEY`는 노드에 저장되는 인증 정보(API Key, OAuth Token)를 암호화하는 핵심 키입니다. 설정 후 변경하면 기존 저장된 자격 증명을 복호화할 수 없으므로 안전한 곳에 별도로 백업해 두어야 합니다.
{: .prompt-info }

### 3.2 Docker Compose 파일 작성 (`docker-compose.yml`)

PostgreSQL 컨테이너가 정상적으로 헬스체크를 통과한 후 n8n 엔진이 기동되도록 `condition: service_healthy` 조건을 적용합니다.

```yaml
# docker-compose.yml
services:
  postgres:
    image: postgres:16-alpine
    container_name: n8n-postgres
    restart: unless-stopped
    environment:
      POSTGRES_USER: ${POSTGRES_USER}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
      POSTGRES_DB: ${POSTGRES_DB}
    volumes:
      - ./data/postgres:/var/lib/postgresql/data
    networks:
      - homelab-network
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -h localhost -U ${POSTGRES_USER} -d ${POSTGRES_DB}"]
      interval: 5s
      timeout: 5s
      retries: 10

  n8n:
    image: docker.n8n.io/n8nio/n8n:latest
    container_name: n8n-app
    restart: unless-stopped
    ports:
      - "5678:5678"
    environment:
      - DB_TYPE=postgresdb
      - DB_POSTGRESDB_HOST=postgres
      - DB_POSTGRESDB_PORT=5432
      - DB_POSTGRESDB_DATABASE=${POSTGRES_DB}
      - DB_POSTGRESDB_USER=${POSTGRES_USER}
      - DB_POSTGRESDB_PASSWORD=${POSTGRES_PASSWORD}
      - N8N_HOST=${DOMAIN_NAME}
      - N8N_PORT=5678
      - N8N_PROTOCOL=https
      - NODE_ENV=production
      - WEBHOOK_URL=https://${DOMAIN_NAME}/
      - GENERIC_TIMEZONE=${GENERIC_TIMEZONE}
      - N8N_ENFORCE_SETTINGS_FILE_PERMISSIONS=${N8N_ENFORCE_SETTINGS_FILE_PERMISSIONS}
      - N8N_ENCRYPTION_KEY=${N8N_ENCRYPTION_KEY}
      - EXECUTIONS_DATA_PRUNE=true
      - EXECUTIONS_DATA_MAX_AGE=168 # 7일 지난 실행 로그 자동 삭제
    volumes:
      - ./data/n8n:/home/node/.n8n
    depends_on:
      postgres:
        condition: service_healthy
    networks:
      - homelab-network

networks:
  homelab-network:
    name: homelab-network
    driver: bridge
```

---

## 4. 리버스 프록시 연동 및 웹소켓(WebSocket) 활성화

n8n은 에디터 캔버스에서 노드를 테스트 실행할 때 실시간 진행 상황을 웹소켓(Push 연결)으로 브라우저에 전달합니다. 따라서 Nginx Proxy Manager(NPM)를 사용할 때 일반 HTTP 프록시 설정 외에 **Websockets Support**를 반드시 켜주어야 합니다.

### NPM 프록시 호스트 설정

1. **Domain Names**: `n8n.example.com`
2. **Forward Hostname / IP**: `n8n-app` (동일 Docker 네트워크인 경우) 또는 호스트 IP
3. **Forward Port**: `5678`
4. **Cache Assets**: OFF
5. **Block Common Exploits**: ON
6. **Websockets Support**: **ON (반드시 활성화)**

```nginx
# Websockets Support 활성화 시 자동 주입되는 내부 Nginx 지시문 예시
proxy_http_version 1.1;
proxy_set_header Upgrade $http_upgrade;
proxy_set_header Connection "upgrade";
proxy_set_header Host $host;
```

> 만약 `WEBHOOK_URL` 환경 변수를 지정하지 않거나 리버스 프록시의 HTTPS 도메인과 일치시키지 않으면, Webhook 노드가 내부 Docker IP(`http://localhost:5678`)로 엔드포인트를 노출하여 GitHub이나 슬랙 등 외부 서비스에서 호출 시 `Connection Refused` 에러가 발생합니다.
{: .prompt-warning }

---

## 5. 실무 워크플로우 구축: 서버 헬스체크 및 텔레그램 알림

컨테이너 기동 후 브라우저에서 `https://n8n.example.com`에 접속하여 초기 관리자 계정을 생성합니다. 이후 홈서버 모니터링 시스템에서 실패 이벤트를 전송받아 처리하는 실무 자동화 파이프라인을 구성합니다.

```mermaid
flowchart TD
    Hook["Webhook 노드<br/>(POST /webhook/server-alert)"] --> Check{"IF 노드<br/>(status == 'DOWN')"}
    Check -->|"True (장애 발생)"| Tele["Telegram 노드<br/>(당직자 긴급 알림 전송)"]
    Check -->|"False (정상 복구)"| Notion["Notion 노드<br/>(점검 로그 DB 기록)"]
    Tele --> Notion
```

### 단계별 노드 구성 가이드

1. **Webhook 노드**:
   - HTTP Method: `POST`
   - Path: `server-alert`
   - Response Mode: `On Received` (200 OK 즉시 반환)
   - 전송받을 JSON 페이로드 예시:
     ```json
     {
       "service": "api-gateway",
       "status": "DOWN",
       "timestamp": "2026-10-30T10:15:00Z",
       "error_message": "Connection timed out (504)"
     }
     ```

2. **IF 노드 (조건 분기)**:
   - 조건 식: `{% raw %}{{ $json.body.status }}{% endraw %}` Equal to `DOWN`
   - 장애 상태일 때만 True 경로로 흘려보내 불필요한 알림 피로도를 방지합니다.

3. **Telegram 노드 (즉시 경보)**:
   - Operation: `Send Text Message`
   - Chat ID: `${TELEGRAM_CHAT_ID}`
   - 메시지 본문 마크다운 포맷팅:
     {% raw %}
     ```text
     🚨 [홈서버 장애 감지]
     - 서비스: {{ $json.body.service }}
     - 상태: {{ $json.body.status }}
     - 시각: {{ $json.body.timestamp }}
     - 오류 내용: {{ $json.body.error_message }}
     ```
     {% endraw %}

4. **Notion 노드 (이력 아카이빙)**:
   - 장애 발생 여부와 상관없이 노션 '인프라 점검 일지' 데이터베이스에 새 페이지를 생성하여 발생 이력을 누적합니다.

---

## 6. AI 기반 워크플로우 구축과 MCP(Model Context Protocol) 연동

과거의 워크플로우 자동화는 사람이 웹 캔버스 위에서 수십 개의 노드를 마우스로 일일이 끌어다 놓고 복잡한 JSON 경로(`$json.body...`)를 손수 매핑해야 했습니다. 최근 n8n은 **MCP(Model Context Protocol)** 지원과 AI 에이전트 기능을 결합해 반복적인 노드 배선 부담을 크게 줄였습니다.

### 6.1. 자연어 생성과 MCP 연동 흐름
1. **자연어 기반 워크플로우 초안 작성**:
   - 트리거, 파싱 규칙, 목적지("GitHub Webhook을 받아 릴리즈 본문을 마크다운으로 정리한 뒤 Notion DB에 적재하고 Telegram으로 알림")를 자연어로 설명해 초기 노드와 IF 분기 구조를 빠르게 구성할 수 있습니다.
2. **MCP(Model Context Protocol) 서버·클라이언트 연동**:
   - **AI 코딩 에이전트 → n8n 호출**: Claude Desktop이나 IDE 에이전트에 n8n MCP 서버를 연결하면, n8n에 등록된 GitHub·Slack·DB·Notion 자동화를 에이전트가 호출 가능한 도구(Tool)로 인식합니다.
   - **n8n 내부의 MCP Tool 노드**: n8n의 AI Agent 노드 안에 외부 MCP 서버(로컬 파일 탐색, 브라우저 자동화, DB 조회 등)를 연결해 다단계 자율 작업 파이프라인을 구성할 수 있습니다.

```mermaid
flowchart TD
    Prompt["개발자 자연어 프롬프트<br/>(배포 이벤트 -> Notion 적재 + 알림)"] --> Agent["AI 코딩 에이전트<br/>(Claude / Cursor / IDE)"]
    Agent -->|"MCP Tool 호출"| N8N_MCP["n8n MCP Server API"]
    N8N_MCP -->|"워크플로우 생성 및 트리거"| Flow["n8n 워크플로우 파이프라인"]
    Flow -->|"외부 연동 실행"| Services["GitHub / Notion / Telegram"]
```

물론 인증 정보, 에러 분기, API 레이트 리밋 검토는 여전히 사람이 확인해야 하지만, 반복적인 노드 연결 작업을 줄여 이벤트 계약과 장애 처리 설계에 집중할 수 있습니다.

---

## 7. 실행 이력 가지치기, 운영 함정 및 정리

수백 개의 워크플로우가 하루에도 수천 번씩 실행되면 PostgreSQL 데이터베이스의 용량이 급격히 증가합니다.

Docker Compose 환경 변수에서 다음 옵션을 설정해 두면 오래된 실행 이력이 매일 자정에 자동으로 정리됩니다:

```yaml
- EXECUTIONS_DATA_PRUNE=true
- EXECUTIONS_DATA_MAX_AGE=168 # 7일간의 히스토리만 유지
- EXECUTIONS_DATA_PRUNE_MAX_COUNT=10000
```

수동으로 컨테이너를 업데이트할 때는 데이터 볼륨이 보존되도록 아래 명령을 통해 새 이미지를 가져와 재기동합니다.

```bash
# 최신 n8n 이미지 다운로드 및 컨테이너 롤링 업데이트
docker compose pull
docker compose up -d --remove-orphans
```

> **운영 함정 주의:** 외부에 공개되는 `/webhook/*` 경로는 기본 상태에서 별도 인증 없이 `POST` 요청을 수락합니다. Nginx Proxy Manager로 도메인을 열어두었다면 Webhook 노드에 Header Auth나 HMAC 서명 검증을 반드시 추가해야 합니다. 또한 `:latest` 태그로 메이저 버전을 바로 올리면 DB 스키마 마이그레이션 이후 롤백이 어려울 수 있으므로, 업그레이드 전 `./data/postgres` 백업을 선행하는 습관이 필요합니다.
{: .prompt-warning }

운영 전환 전 아래 체크리스트를 최종 확인합니다.

- [ ] **암호화 키 외부 백업**: `N8N_ENCRYPTION_KEY`를 서버 외부의 비밀번호 관리자에 안전하게 백업했는가?
- [ ] **웹훅 도메인 및 WebSocket 일치**: `WEBHOOK_URL`이 NPM의 공개 HTTPS 도메인과 일치하고 `Websockets Support`가 활성화되어 있는가?
- [ ] **실행 이력 자동 정리 설정**: `EXECUTIONS_DATA_PRUNE=true`와 `EXECUTIONS_DATA_MAX_AGE=168`로 PostgreSQL 용량 폭증을 막았는가?
- [ ] **PostgreSQL 격리 및 웹훅 인증**: PostgreSQL `5432` 포트를 호스트에 미노출 상태로 유지하고, 외부 호출용 Webhook 노드에 Header Auth 또는 서명 검증을 적용했는가?

n8n 웹훅 파이프라인을 준비했다면, 장애를 감지해 이 웹훅을 자동으로 호출해 줄 경량 모니터링 도구로 [Uptime Kuma 서비스 모니터링 및 상태 페이지 구축](/posts/uptime-kuma-service-monitoring-status-page/)을 함께 연결해 볼 수 있습니다.

### 참고 자료

{% linkpreview "https://docs.n8n.io/hosting/installation/docker/" %}

{% linkpreview "https://docs.n8n.io/hosting/configuration/environment-variables/" %}
