---
title: "Authelia OIDC와 연동하는 프라이빗 지식 베이스 Outline Wiki 자체 호스팅"
description: "노션 스타일의 고성능 오픈소스 위키 Outline을 Docker Compose로 배포하고, 별도의 AWS S3 없이 로컬 스토리지로 파일을 저장하며 Authelia OIDC와 Gmail SMTP를 결합한 완전한 프라이빗 지식 관리 시스템을 완성합니다."
date: 2026-10-26 10:00:00 +0900
tags: [docker-compose, homelab, sso, oidc, postgresql]
alt_url: /en/posts/outline-wiki-self-hosted-oidc-sso-setup/
mermaid: true
---

> 서버 구성 문서와 개인 런북을 외부 클라우드에 두는 부담을 줄이기 위해, 실시간 마크다운 에디터를 제공하는 오픈소스 위키 Outline을 Docker Compose로 배포하고 별도 오브젝트 스토리지 없이 로컬 볼륨과 Authelia OIDC SSO, Gmail SMTP로 연동하는 방법을 정리합니다.

> 이 글은 Outline(`outlinewiki/outline:latest`), PostgreSQL, Redis 8 Alpine, Authelia OIDC, Nginx Proxy Manager 기반 Docker Compose 환경을 기준으로 작성되었습니다.
{: .prompt-info }

---

## 1. 홈랩에 Outline 위키가 필요한 이유와 대안 비교

서버 IP 구성표, 네트워크 토폴로지, 트러블슈팅 런북을 노션(Notion) 같은 클라우드 SaaS에 보관하면 세 가지 불편이 반복됩니다.

- 외부 인터넷 회선에 장애가 생기면 정작 복구에 필요한 내부 인프라 문서에 접속할 수 없습니다.
- 내부 호스트명이나 사설 네트워크 구조가 담긴 운영 문서를 외부 서버에 저장하는 데 따른 보안 부담이 남습니다.
- 홈랩의 통합 로그인(SSO) 체계와 분리되어 별도 계정과 세션을 또 관리해야 합니다.

**Outline**은 React와 Node.js 기반으로 만들어진 오픈소스 위키로, 슬래시(`/`) 커맨드, 코드 블록 강조, 계층형 문서 트리, 실시간 동시 편집을 지원합니다. 한 가지 설계 특징을 미리 알아두어야 하는데, Outline은 **자체 로컬 회원가입과 비밀번호 로그인 기능이 없으며 반드시 외부 IdP(OIDC, Google, Slack 등)에 인증을 위임**합니다. 이미 [LLDAP](/posts/lldap-lightweight-directory-service-homelab/)와 [Authelia OIDC Provider](/posts/authelia-nginx-proxy-manager-sso-forward-auth/)를 운영 중이라면 기존 계정을 그대로 연결할 수 있습니다.

| 비교 항목 | Outline (로컬 스토리지) | Wiki.js | BookStack |
| :--- | :--- | :--- | :--- |
| **인증 방식** | 외부 OIDC/OAuth2 필수 | 자체 로그인 + OIDC/LDAP 지원 | 자체 로그인 + OIDC/LDAP 지원 |
| **필수 의존성** | PostgreSQL + Redis + IdP | PostgreSQL(또는 SQLite/MySQL) | MySQL/MariaDB |
| **편집기 경험** | 노션형 블록·슬래시 실시간 편집 | 마크다운/WYSIWYG 다중 에디터 | 책·챕터·페이지 구조의 정적 위키 |
| **첨부 파일 저장** | 로컬 볼륨(`FILE_STORAGE=local`) 또는 S3 | DB 또는 Git·로컬 스토리지 | 로컬 파일시스템 또는 S3 |
| **권장 환경** | 이미 SSO(Authelia 등)가 있는 홈랩 | Git 양방향 동기화가 필요한 문서 | IdP 없이 단독으로 빠르게 띄울 위키 |

**언제 Outline이나 로컬 스토리지를 쓰지 말아야 하는가**: 홈랩에 아직 Authelia나 Authentik 같은 OIDC IdP와 Redis가 없다면, 위키 하나를 띄우기 위해 인증 서버와 캐시까지 함께 구축해야 하므로 초기 비용이 커집니다. 단독 위키가 목표라면 자체 로그인을 지원하는 BookStack이나 Wiki.js가 훨씬 가볍습니다. 또한 여러 대의 Outline 인스턴스를 로드밸런서 뒤에 수평 확장할 계획이라면 `FILE_STORAGE: local`은 컨테이너 간 첨부 파일을 공유할 수 없으므로 [MinIO](/posts/minio-s3-compatible-object-storage-homelab/) 같은 S3 호환 오브젝트 스토리지를 써야 합니다.

---

## 2. Outline Wiki 서비스 아키텍처와 동작 원리

단일 노드 홈랩에서는 S3 스토리지를 별도로 띄우는 대신 로컬 도커 볼륨(`outline_data`)을 마운트해 구성 요소를 최소화했습니다.

```mermaid
flowchart TD
    User["사용자 브라우저"] -->|"HTTPS (outline.namju.kim)"| NPM["Nginx Proxy Manager"]
    NPM -->|"proxy_network (3000)"| Outline["Outline Wiki (Node.js)"]
    Outline -->|"OIDC 토큰 교환"| Auth["Authelia SSO"]
    Outline -->|"문서·이력 저장"| PG["PostgreSQL (outline DB)"]
    Outline -->|"세션·실시간 Pub/Sub"| RD["Redis 8 (Alpine)"]
    Outline -.->|"초대·알림 (SMTP 465)"| Gmail["Gmail SMTP"]
```

내부 컴포넌트의 역할 분담을 살펴보면 왜 PostgreSQL과 Redis가 모두 필요한지 명확해집니다. PostgreSQL은 문서 본문, 컬렉션 트리, 리비전 이력, 사용자 권한을 영속 저장합니다. Redis는 로그인 세션 캐시뿐만 아니라 여러 브라우저 탭이나 사용자가 같은 문서를 동시에 열었을 때 WebSocket 기반 실시간 동기화 이벤트를 중계하는 Pub/Sub 채널과 백그라운드 작업 큐(검색 인덱싱, 이메일 발송)를 맡습니다. 첨부 이미지와 파일은 `/var/lib/outline/data` 볼륨에 직접 기록되며, 초대·멘션 알림만 Gmail SMTP(포트 `465`)로 외부 발송됩니다.

---

## 3. Outline Docker Compose 환경 정의

`services/knowledge/docker-compose.yaml` 전체 명세입니다. `OUTLINE_SECRET_KEY`와 `OUTLINE_UTILS_SECRET`은 `openssl rand -hex 32`로 각각 생성해 `.env` 파일에 저장합니다.

```yaml
# services/knowledge/docker-compose.yaml
name: knowledge

services:
  outline:
    image: outlinewiki/outline:latest
    container_name: outline
    restart: unless-stopped
    environment:
      TZ: Asia/Seoul
      NODE_ENV: production
      PORT: "3000"

      # 외부 공개 URL 및 프록시 신뢰 설정
      URL: https://outline.namju.kim
      FORCE_HTTPS: "false"
      PROXY_HEADERS_TRUSTED: "true"

      # 애플리케이션 시크릿 키 (openssl rand -hex 32)
      SECRET_KEY: ${OUTLINE_SECRET_KEY:?required}
      UTILS_SECRET: ${OUTLINE_UTILS_SECRET:?required}

      # PostgreSQL 및 Redis 연동
      DATABASE_URL: "postgres://outline_user:${OUTLINE_DB_PASSWORD}@postgres:5432/outline"
      PGSSLMODE: disable
      REDIS_URL: redis://redis:6379

      # AWS S3 없이 로컬 디렉터리에 첨부 파일 저장 (25MB 제한)
      FILE_STORAGE: local
      FILE_STORAGE_LOCAL_ROOT_DIR: /var/lib/outline/data
      FILE_STORAGE_UPLOAD_MAX_SIZE: "26214400"

      # Authelia OIDC SSO 연동
      OIDC_CLIENT_ID: outline
      OIDC_CLIENT_SECRET: ${OUTLINE_OIDC_SECRET:?required}
      OIDC_AUTH_URI: https://auth.namju.kim/api/oidc/authorization
      OIDC_TOKEN_URI: https://auth.namju.kim/api/oidc/token
      OIDC_USERINFO_URI: https://auth.namju.kim/api/oidc/userinfo
      OIDC_USERNAME_CLAIM: preferred_username
      OIDC_DISPLAY_NAME: Authelia
      OIDC_SCOPES: "openid offline_access profile email"

      # 문서 알림 및 초대용 SMTP (Gmail 앱 비밀번호)
      EMAIL_ENABLED: "true"
      SMTP_HOST: smtp.gmail.com
      SMTP_PORT: 465
      SMTP_SECURE: true
      SMTP_USERNAME: ${OUTLINE_SMTP_USER:?required}
      SMTP_PASSWORD: ${OUTLINE_SMTP_PASSWORD:?required}
      SMTP_FROM_EMAIL: ${OUTLINE_SMTP_FROM_EMAIL:?required}
      SMTP_REPLY_EMAIL: ${OUTLINE_SMTP_FROM_EMAIL:?required}

    volumes:
      - outline_data:/var/lib/outline/data

    networks:
      - proxy_network
      - database_network

volumes:
  outline_data:

networks:
  proxy_network:
    external: true
  database_network:
    external: true
```

### 리버스 프록시 무한 리다이렉트 방지

Nginx Proxy Manager 뒤에서 Outline을 띄울 때 가장 자주 겪는 장애가 무한 리다이렉트 루프입니다. 아래 두 환경 변수가 그 원인을 막아 줍니다.

- **`PROXY_HEADERS_TRUSTED: "true"`**: Nginx가 붙여 주는 `X-Forwarded-Proto`와 `X-Forwarded-For` 헤더를 신뢰하도록 지정합니다. 이 값이 꺼져 있으면 Outline은 외부 HTTPS 요청을 평문 HTTP로 오인해 계속 리다이렉트를 발생시킵니다.
- **`FORCE_HTTPS: "false"`**: TLS 종단(SSL Termination)은 Nginx Proxy Manager에 전담시키고, 내부 Node.js 프로세스가 불필요하게 HTTPS 강제 리다이렉트를 시도하지 않도록 합니다.

또한 `FILE_STORAGE_UPLOAD_MAX_SIZE: "26214400"`은 단일 첨부 파일 상한을 25MB로 제한하며, Gmail SMTP(`SMTP_PORT: 465`, `SMTP_SECURE: true`)에는 Google 계정 2단계 인증을 켠 뒤 발급한 전용 **앱 비밀번호**를 사용해야 합니다.

---

## 4. Authelia OIDC 클라이언트 등록

`identity/authelia/configuration.yml`의 `identity_providers.oidc.clients` 섹션에 Outline 클라이언트를 추가한 뒤 Authelia를 재시작합니다.

```yaml
# identity/authelia/configuration.yml (Outline OIDC 발췌)
      - client_id: outline
        client_name: Outline
        client_secret: '$pbkdf2-sha512$310000$/xmjkLoxQOA.zHN4vXwdqg$OXtGoOfLtdVVDA8Y0EiZ.zaSffbl/f9U8KKg8g7yUbTrLV6MIcsVGirISKsM7bfe5MPcia8sCNcFsEbj5S8mxg'
        public: false
        authorization_policy: one_factor
        require_pkce: false
        redirect_uris:
          - https://outline.namju.kim/auth/oidc.callback
        scopes:
          - openid
          - offline_access
          - profile
          - email
        response_types:
          - code
        grant_types:
          - authorization_code
          - refresh_token
        token_endpoint_auth_method: client_secret_post
```

로그인 실패를 막으려면 두 항목을 정확히 맞춰야 합니다.

- **`redirect_uris`**: 반드시 `https://outline.namju.kim/auth/oidc.callback`과 글자 하나까지 일치해야 합니다. 끝에 슬래시(`/`)가 붙거나 경로가 다르면 Authelia가 `invalid_redirect_uri` 오류로 인증을 거부합니다.
- **`scopes`와 `grant_types`**: 사용자 식별을 위한 `email`, `profile`과 더불어 장기 세션 갱신을 위한 `offline_access` 스코프 및 `refresh_token` 그랜트 타입을 함께 선언합니다. 인증이 완료되면 Outline은 `OIDC_TOKEN_URI`로 Authorization Code를 교환하고 `OIDC_USERINFO_URI`에서 `preferred_username` 클레임을 읽어 계정을 생성합니다.

---

## 5. 실행 및 OIDC SSO 로그인 검증

컨테이너를 기동한 뒤 `docker logs outline`으로 PostgreSQL 마이그레이션 완료와 Redis 연결 로그를 확인합니다.

```bash
docker compose up -d
```

기동이 끝나면 브라우저에서 `https://outline.namju.kim`에 접속합니다. 로그인 화면에 **"Authelia로 계속하기"** 버튼이 표시되면 OIDC 엔드포인트 설정이 정상 반영된 것입니다.

```mermaid
flowchart TD
    Step1["1. outline.namju.kim 접속"] --> Step2["2. Authelia로 계속하기 클릭"]
    Step2 --> Step3["3. auth.namju.kim 로그인 (LLDAP)"]
    Step3 --> Step4["4. 동의 후 Outline 워크스페이스 진입"]
```

버튼을 눌러 Authelia 포털(`auth.namju.kim`)에서 LLDAP 계정으로 로그인하고 동의 화면을 통과하면, Outline에 사용자가 자동 생성되면서 워크스페이스로 진입합니다. 첫 문서를 만들어 이미지를 붙여 넣어 보면 `/var/lib/outline/data` 볼륨에 파일이 즉시 저장되고 로컬 네트워크에서 지연 없이 렌더링되는 것을 확인할 수 있습니다.

---

## 6. 운영 함정과 배포 전 체크리스트

Outline은 기동 후 관리가 편하지만, 볼륨 권한과 리버스 프록시 WebSocket 설정을 놓치면 업로드나 실시간 편집에서 오류가 발생합니다.

> **로컬 볼륨 권한(`UID 1001`)과 DB·파일 동시 백업**: Outline 컨테이너는 비특권 계정(`nodejs`, UID `1001`)으로 실행됩니다. 위 Compose처럼 Named Volume(`outline_data`)을 쓰면 소유권이 자동 맞춰지지만, 호스트 바인드 마운트로 바꿀 경우 호스트 디렉터리에 `chown -R 1001:1001` 권한을 주지 않으면 이미지 업로드 시 `EACCES` 오류가 발생합니다. 또한 PostgreSQL `outline` DB에는 첨부 파일 메타데이터가, `outline_data` 볼륨에는 실제 바이너리가 나뉘어 저장되므로 반드시 두 대상을 같은 시점 기준으로 함께 백업해야 합니다.
{: .prompt-warning }

> **Nginx Proxy Manager WebSocket 활성화**: Outline은 실시간 편집과 문서 변경 알림에 WebSocket을 사용합니다. NPM에서 `outline.namju.kim` 프록시 호스트 설정의 **Websockets Support** 옵션을 반드시 켜 두어야 편집 세션이 끊기지 않습니다.
{: .prompt-info }

실제 문서를 옮기기 전 아래 4가지 항목을 점검합니다.

- [ ] Nginx Proxy Manager의 `outline.namju.kim` 호스트에서 **Websockets Support**가 활성화되어 있는가
- [ ] PostgreSQL `outline` 데이터베이스와 `outline_data` 로컬 볼륨이 함께 정기 백업되도록 구성했는가
- [ ] `OUTLINE_SMTP_PASSWORD`에 Google 기본 비밀번호가 아닌 2FA 기반 전용 앱 비밀번호를 적용했는가
- [ ] 로그아웃 후 재로그인 시 무한 리다이렉트나 `invalid_redirect_uri` 오류 없이 워크스페이스로 복귀하는가

{% linkpreview "https://docs.getoutline.com/s/hosting" %}
