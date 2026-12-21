---
title: "Authelia와 Nginx Proxy Manager를 활용한 홈랩 통합 SSO 및 Forward Auth 구축"
description: "Nginx Proxy Manager의 auth_request 스니펫과 Authelia를 연동하여 관리자 대시보드 접근을 1차 차단하는 Forward Auth를 구성하고, LLDAP과 OIDC Provider를 결합한 무중단 싱글 사인온(SSO) 보안 아키텍처를 완성합니다."
date: 2026-10-20 10:00:00 +0900
tags: [docker-compose, homelab, nginx, sso, oidc]
alt_url: /en/posts/authelia-nginx-proxy-manager-sso-forward-auth/
mermaid: true
---

> 관리자 대시보드나 내부 웹 서비스가 외부에 무방비로 노출되는 위험을 방어하기 위해, Nginx Proxy Manager와 Authelia를 결합하여 웹 요청 직전 관문을 가로막는 Forward Auth 및 OIDC 기반 중앙 통합 로그인(SSO) 시스템을 구축합니다.

> 이 글은 Authelia v4.38+, Nginx Proxy Manager, LLDAP, PostgreSQL, Redis 기반 Docker Compose 환경을 기준으로 작성되었습니다.
{: .prompt-info }

---

## 1. 셀프 호스팅 웹 서비스의 보안 딜레마와 인증 방식 비교

홈랩에 컨테이너 서비스가 늘어나면 가장 먼저 취약해지는 지점이 인증입니다. Portainer나 Uptime Kuma 같은 관리자 대시보드는 서비스마다 로그인 폼과 세션 만료 정책이 제각각이고, 무차별 대입(Brute-force) 방어 기능이 아예 없거나 약한 경우가 많습니다. 만약 특정 웹 앱의 인증 핸들러에 취약점(CVE)이 발견되면, 역방향 프록시가 패킷을 그대로 통과시키는 구조에서는 공격자가 애플리케이션 내부까지 바로 도달할 수 있습니다.

**Forward Auth**는 이 방어선을 역방향 프록시 계층으로 끌어올립니다. 요청이 백엔드 컨테이너에 닿기 전에 Nginx가 먼저 중앙 인증 서버에 세션 유효성을 물어보고, 승인을 받은 요청만 업스트림으로 넘기는 구조입니다.

**Authelia**는 단일 경량 바이너리로 홈랩 인증 스택의 두 축을 모두 처리합니다.

1. **Forward Auth (`auth_request`)**: 자체 OIDC를 지원하지 않거나 이중 방어선이 필요한 관리자 대시보드 앞단에서 미인증 HTTP 요청을 Nginx 단계에서 차단합니다.
2. **OIDC(OpenID Connect) Provider**: [Gitea](/posts/gitea-rootless-docker-actions-runner-cicd/)나 [Outline Wiki](/posts/outline-wiki-self-hosted-oidc-sso-setup/)처럼 표준 OAuth2/OIDC를 지원하는 앱에 토큰을 발급해 중앙 디렉터리 기반 단일 로그인을 제공합니다.

| 인증 방식 | 적합한 서비스 | 장점 | 한계 및 운영 트레이드오프 |
| :--- | :--- | :--- | :--- |
| **Forward Auth** | OIDC 미지원 대시보드, 내부 관리자 패널 | 앱 수정 없이 프록시 앞단에서 즉시 보호 가능 | 호스트별 Nginx 스니펫 필요, 비브라우저 API·웹훅 클라이언트와 충돌 가능 |
| **OIDC Provider** | Gitea, Outline, Portainer BE 등 최신 웹 앱 | 앱 내부 역할·그룹 매핑과 네이티브 세션 연동 | 클라이언트별 해시 시크릿과 Redirect URI를 개별 등록해야 함 |
| **앱별 자체 인증** | 외부 공개형 단일 서비스, 독립 API 서버 | 프록시 장애와 무관하게 독립 동작 | 계정·비밀번호 파편화, 일괄 2FA 및 브루트포스 방어 불가 |

**언제 Forward Auth를 쓰지 말아야 하는가**: 외부 웹훅(Webhook) 수신 엔드포인트, 모바일 앱 동기화 API, `git push`/`pull` 같은 Git over HTTPS 경로 앞단에는 Forward Auth를 무작정 걸면 안 됩니다. 이런 비브라우저 클라이언트는 HTML 로그인 페이지로 보내는 `302` 리다이렉트를 처리하지 못해 조용히 실패하거나 `401` 오류를 냅니다. 해당 경로는 Authelia ACL에서 명시적으로 `bypass` 규칙을 두거나, Forward Auth 대신 OIDC·토큰 기반 인증을 적용해야 합니다.

---

## 2. Forward Auth 트래픽 흐름 및 내부 동작 원리

사용자가 보호된 도메인(`health.namju.kim`)에 접속할 때 Nginx Proxy Manager와 Authelia 사이에서 일어나는 검증 파이프라인은 다음과 같습니다.

```mermaid
sequenceDiagram
    autonumber
    actor User as 사용자 브라우저
    participant NPM as Nginx Proxy Manager
    participant Auth as Authelia
    participant App as 백엔드 (Uptime Kuma)

    User->>NPM: GET https://health.namju.kim
    NPM->>Auth: auth_request (세션 쿠키 검증)
    alt 미인증 (401)
        Auth-->>NPM: 401 + Location (auth.namju.kim)
        NPM-->>User: 302 로그인 페이지 리다이렉트
        User->>Auth: 아이디/비밀번호 인증 (LLDAP)
        Auth-->>User: 세션 쿠키 발급 후 원본 URL 복귀
    else 인증 통과 (200)
        Auth-->>NPM: 200 OK + Remote-User, Groups
        NPM->>App: 원본 요청 프록시 전달
        App-->>User: 대시보드 렌더링
    end
```

내부 동작을 한 단계 더 살펴보면, Nginx의 `ngx_http_auth_request_module`은 클라이언트의 원본 요청을 업스트림으로 보내기 전에 `/internal/authelia/authz`로 내부 서브요청(subrequest)을 먼저 발생시킵니다. 이때 요청 본문(body)은 보내지 않고 원본 메서드(`X-Original-Method`), 전체 URL(`X-Original-URL`), 브라우저의 세션 쿠키만 전달합니다.

미인증 상태라면 Authelia가 HTTP `401`과 함께 원래 가려던 URL(`?rd=...`)이 담긴 `Location` 헤더를 돌려줍니다. Nginx는 `error_page 401 =302 $redirection_url;` 지시어로 이 `401`을 `302` 브라우저 리다이렉트로 변환합니다. 사용자가 [LLDAP](/posts/lldap-lightweight-directory-service-homelab/) 계정으로 로그인을 마치면, Authelia는 활성 세션을 Redis에 기록하고 상위 도메인(`.namju.kim`) 범위의 세션 쿠키를 발급한 뒤 원래 주소로 돌려보냅니다.

---

## 3. Authelia 서비스 및 설정 정의

`identity/docker-compose.yaml`에서 Authelia 컨테이너는 LLDAP 헬스체크가 `healthy`를 통과한 뒤에 기동되도록 `depends_on`을 지정합니다. 또한 `X_AUTHELIA_CONFIG_FILTERS: template` 환경 변수를 켜 두면 `configuration.yml` 안에서 OIDC RSA 개인키 같은 외부 시크릿 파일을 템플릿 함수로 안전하게 읽어 들일 수 있습니다.

```yaml
# identity/docker-compose.yaml (Authelia 발췌)
  authelia:
    image: authelia/authelia:latest
    container_name: authelia
    restart: unless-stopped
    depends_on:
      lldap:
        condition: service_healthy
    environment:
      TZ: Asia/Seoul
      X_AUTHELIA_CONFIG_FILTERS: template
      AUTHELIA_AUTHENTICATION_BACKEND_LDAP_PASSWORD: "${LLDAP_ADMIN_PASSWORD:?required}"
      AUTHELIA_IDENTITY_VALIDATION_RESET_PASSWORD_JWT_SECRET: "${AUTHELIA_JWT_SECRET:?required}"
      AUTHELIA_SESSION_SECRET: "${AUTHELIA_SESSION_SECRET:?required}"
      AUTHELIA_STORAGE_ENCRYPTION_KEY: "${AUTHELIA_STORAGE_ENCRYPTION_KEY:?required}"
      AUTHELIA_STORAGE_POSTGRES_PASSWORD: ${AUTHELIA_DB_PASSWORD:?required}
    volumes:
      - ./authelia:/config
    networks:
      - proxy_network
      - identity_backend
      - database_network
```

### Authelia 핵심 구성 (`authelia/configuration.yml`)

설정 파일은 크게 네 영역으로 나뉩니다. 사용자·그룹 조회를 맡는 LLDAP 백엔드, 도메인별 접근 제어(ACL), 활성 세션을 빠르게 검증하는 Redis, 그리고 TOTP 시크릿·감사 로그·영속 데이터를 보관하는 PostgreSQL입니다. `access_control.default_policy: deny`를 기본값으로 두어 명시적으로 허용 규칙을 선언하지 않은 서브도메인은 모두 차단되도록 설계합니다.

```yaml
# identity/authelia/configuration.yml
server:
  address: "tcp://:9091"

log:
  level: info

totp:
  issuer: "namju.kim"

authentication_backend:
  password_reset:
    disable: true
  password_change:
    disable: true
  ldap:
    implementation: custom
    address: "ldap://lldap:3890"
    base_dn: "dc=namju,dc=kim"
    additional_users_dn: "ou=people"
    users_filter: "(&(|({username_attribute}={input})({mail_attribute}={input}))(objectClass=person))"
    username_attribute: "uid"
    mail_attribute: "mail"
    display_name_attribute: "displayName"
    additional_groups_dn: "ou=groups"
    groups_filter: "(member={dn})"
    group_name_attribute: "cn"
    user: "uid=admin,ou=people,dc=namju,dc=kim"

access_control:
  default_policy: deny
  rules:
    - domain: health.namju.kim
      subject:
        - "group:admin"
      policy: one_factor

    - domain: traffic.namju.kim
      subject:
        - "group:admin"
      policy: one_factor

    - domain: git.namju.kim
      subject:
        - "group:developer"
      policy: one_factor

    - domain: outline.namju.kim
      subject:
        - "group:guest"
        - "group:admin"
        - "group:developer"
      policy: one_factor

session:
  cookies:
    - domain: "namju.kim"
      authelia_url: "https://auth.namju.kim"
      inactivity: "5 minutes"
      expiration: "1 hour"
      remember_me: "1 month"
  redis:
    host: redis
    port: 6379
    database_index: 0

storage:
  postgres:
    address: tcp://postgres:5432
    database: authelia
    username: authelia_user
    password: ${AUTHELIA_DB_PASSWORD:?required}

identity_providers:
  oidc:
    hmac_secret: "54c5a054c396ad124500b89b1e7d603b39ecbc35c37b26b9ce56d3bd921be7296423442308e23463289beb4ad3c169543e3b3b5c76e148692639e39cd0a3c5ca"
    jwks:
      - key: '{% raw %}{{ secret "/config/secrets/oidc/private.pem" | mindent 10 "|" | msquote }}{% endraw %}'
    clients:
      - client_id: portainer
        client_name: Portainer BE
        client_secret: "$pbkdf2-sha512$310000$gI2d1fup36kXKjCy.OvgqQ$1nvV5YblpBtrIOfBhvtEKvbnVKchCsxtZ64upAKVI/21jQr2crhPJOp/n/e49blfHkSjLRvF4ONuLywII9lt7w"
        public: false
        authorization_policy: one_factor
        redirect_uris:
          - https://portainer.namju.kim
        scopes:
          - openid
          - profile
          - groups
          - email
        response_types:
          - code
        grant_types:
          - authorization_code
        token_endpoint_auth_method: client_secret_post
```

### OIDC 클라이언트 시크릿 생성 팁

Authelia v4.38 이상에서는 `configuration.yml`에 평문 `client_secret`을 넣으면 기동 시 오류를 내며 거부합니다. 반드시 실행 중인 컨테이너 CLI로 무작위 시크릿과 PBKDF2-SHA512 다이제스트 해시를 함께 생성해, 해시값은 `configuration.yml`에 넣고 원문 시크릿만 클라이언트 앱(Portainer, Gitea, Outline 등)에 등록합니다.

```bash
docker exec authelia \
  authelia crypto hash generate pbkdf2 \
  --variant sha512 \
  --random \
  --random.length 64 \
  --random.charset rfc3986
```

---

## 4. Nginx Proxy Manager 스니펫 연동

프록시 호스트마다 30줄이 넘는 Nginx 지시어를 반복해서 붙여 넣으면 유지보수가 어려워집니다. Nginx Proxy Manager(NPM) 컨테이너에 로컬 스니펫 디렉터리를 볼륨으로 마운트(`- ./npm/snippets:/snippets`)하고, 역할별로 나눈 두 파일을 배치해 재사용합니다.

### 1) 내부 인증 검증 엔드포인트 (`authelia-location.conf`)

`internal;` 지시어를 선언해 외부 브라우저가 `/internal/authelia/authz` 경로로 직접 요청을 보내지 못하도록 막고, `proxy_pass_request_body off;`와 빈 `Content-Length`로 파일 업로드 같은 큰 POST 요청의 본문이 Authelia로 복제되는 오버헤드를 차단합니다.

```nginx
# /snippets/authelia-location.conf
set $upstream_authelia http://authelia:9091/api/authz/auth-request;

location /internal/authelia/authz {
    internal;
    proxy_pass $upstream_authelia;

    proxy_set_header X-Original-Method $request_method;
    proxy_set_header X-Original-URL $scheme://$host$request_uri;
    proxy_set_header X-Forwarded-For $remote_addr;
    proxy_set_header Content-Length "";
    proxy_set_header Connection "";

    proxy_pass_request_body off;
    proxy_next_upstream error timeout invalid_header http_500 http_502 http_503;
    proxy_redirect http:// $scheme://;
    proxy_http_version 1.1;
    proxy_cache_bypass $cookie_session;
    proxy_no_cache $cookie_session;
    proxy_buffers 4 32k;
    client_body_buffer_size 128k;

    send_timeout 5m;
    proxy_read_timeout 240;
    proxy_send_timeout 240;
    proxy_connect_timeout 240;
}
```

### 2) 서브리퀘스트 및 리다이렉트 처리 (`authelia-authrequest.conf`)

두 번째 스니펫은 실제 요청마다 `auth_request`를 실행하고, 인증에 성공했을 때 Authelia가 돌려준 `Remote-User`, `Remote-Groups`, `Remote-Email`, `Remote-Name` 헤더를 업스트림 백엔드로 전달합니다. 반대로 `401`이 돌아오면 `Location` 헤더를 읽어 `302` 리다이렉트로 전환합니다.

```nginx
# /snippets/authelia-authrequest.conf
auth_request /internal/authelia/authz;

auth_request_set $user $upstream_http_remote_user;
auth_request_set $groups $upstream_http_remote_groups;
auth_request_set $name $upstream_http_remote_name;
auth_request_set $email $upstream_http_remote_email;

proxy_set_header Remote-User $user;
proxy_set_header Remote-Groups $groups;
proxy_set_header Remote-Email $email;
proxy_set_header Remote-Name $name;

auth_request_set $redirection_url $upstream_http_location;
error_page 401 =302 $redirection_url;
```

---

## 5. NPM 대시보드 적용 및 인증 흐름 검증

보호하려는 웹 호스트(예: `health.namju.kim`)의 NPM 프록시 호스트 설정 화면에서 **Advanced** 탭을 열고 아래 두 줄을 추가합니다.

```nginx
include /snippets/authelia-location.conf;
include /snippets/authelia-authrequest.conf;
```

```mermaid
flowchart TD
    Browser["브라우저 (미로그인)"] -->|"GET health.namju.kim"| NPM["Nginx Proxy Manager"]
    NPM -->|"서브요청 401 응답"| Redirect["302 auth.namju.kim 이동"]
    Redirect -->|"LLDAP 인증 성공"| Cookie["세션 쿠키 발급 (.namju.kim)"]
    Cookie -->|"원본 URL 재요청"| App["Uptime Kuma 대시보드"]
```

설정을 저장한 뒤 시크릿 모드 브라우저에서 `https://health.namju.kim`에 접속합니다. Uptime Kuma 화면 대신 **Authelia 로그인 포털(`https://auth.namju.kim`)로 즉시 리다이렉트**되면 Forward Auth가 정상 작동하는 것입니다. LLDAP의 `group:admin`에 속한 계정으로 로그인하면 `.namju.kim` 세션 쿠키가 발급되고 원래 요청했던 대시보드로 자연스럽게 복귀합니다. 이어서 `docker logs authelia`를 확인해 LDAP 바인드 오류나 Redis 연결 실패 로그가 없는지 함께 점검합니다.

---

## 6. 운영 함정과 배포 전 체크리스트

Forward Auth와 OIDC를 홈랩 전체에 확장하기 전에 운영 환경에서 자주 마주치는 두 가지 함정을 미리 막아 두어야 합니다.

> **Docker DNS 캐시 만료와 백엔드 직접 노출 차단**: `set $upstream_authelia http://authelia:9091/...` 설정은 NPM과 Authelia가 같은 `proxy_network`에 있을 때 컨테이너 이름으로 통신합니다. Authelia 컨테이너를 재생성해 내부 IP가 바뀌었을 때 Nginx가 이전 IP를 캐시하고 있으면 502 오류가 날 수 있으므로, 필요 시 location 블록에 `resolver 127.0.0.11 valid=30s;`를 추가해 Docker 내장 DNS를 주기적으로 재조회하게 합니다. 또한 백엔드 앱이 `Remote-User` 헤더를 신뢰하도록 구성했다면, 해당 백엔드 포트를 호스트 외부에 직접 열지 않아야 헤더 위조(Spoofing)를 막을 수 있습니다.
{: .prompt-warning }

> **쿠키 스코프와 HTTPS 강제**: Authelia는 평문 HTTP 환경에서 세션 쿠키 발급을 거부합니다. `auth.namju.kim`과 보호 대상 서브도메인 모두가 NPM에서 동일한 루트 도메인(`namju.kim`) 아래 HTTPS로 종단(TLS Termination)되고 있는지 확인해야 합니다.
{: .prompt-info }

전체 호스트에 적용하기 전 아래 4가지 항목을 점검합니다.

- [ ] `access_control.default_policy: deny`가 설정되어 있고, 보호할 모든 서브도메인에 그룹 기반 규칙이 명시되어 있는가
- [ ] OIDC `client_secret`이 평문이 아니라 `authelia crypto hash generate pbkdf2`로 생성한 해시값으로 등록되어 있는가
- [ ] `configuration.yml`에서 `{% raw %}{{ secret "..." }}{% endraw %}` 템플릿을 쓸 때 `X_AUTHELIA_CONFIG_FILTERS: template` 환경 변수가 활성화되어 있는가
- [ ] 웹훅·API·Git HTTPS처럼 브라우저 리다이렉트를 따라갈 수 없는 경로는 `bypass` 규칙이나 OIDC/토큰 인증으로 분리했는가

{% linkpreview "https://www.authelia.com/overview/prologue/introduction/" %}
