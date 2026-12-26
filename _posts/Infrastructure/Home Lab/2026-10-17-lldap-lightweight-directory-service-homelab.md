---
title: "LLDAP을 활용한 홈랩 경량 중앙 디렉터리 서비스 구축"
description: "OpenLDAP의 복잡한 스키마와 관리 오버헤드를 극복하기 위해 Rust 기반 초경량 디렉터리 도구 LLDAP을 Docker Compose로 배포하고, PostgreSQL 연동 및 내부 격리 네트워크를 적용한 중앙 사용자·그룹 관리 체계를 구축합니다."
date: 2026-10-17 10:00:00 +0900
tags: [docker-compose, homelab, sso, postgresql]
alt_url: /en/posts/lldap-lightweight-directory-service-homelab/
mermaid: true
---

> 홈서버에 서비스가 늘어남에 따라 발생하는 계정 파편화 문제를 해결하기 위해, Rust 기반 경량 디렉터리 서비스 LLDAP을 Docker Compose와 PostgreSQL로 배포하고 내부 격리 네트워크 기반의 중앙 사용자·그룹 관리 체계를 구성합니다.

> 이 글은 LLDAP(`lldap/lldap:stable`), Docker Compose v2, PostgreSQL 17 환경을 기준으로 작성되었습니다.
{: .prompt-info }

---

## 1. 홈서버에 경량 디렉터리 서비스가 필요한 이유

홈랩에서 포테이너(Portainer), [Gitea](/posts/gitea-rootless-docker-actions-runner-cicd/), [Outline Wiki](/posts/outline-wiki-self-hosted-oidc-sso-setup/), 모니터링 대시보드처럼 웹 서비스가 서너 개를 넘어가면 앱마다 로컬 계정을 따로 관리하는 방식이 금세 한계에 부딪힙니다.

- 특정 구성원의 비밀번호를 바꿀 때마다 모든 서비스에 일일이 로그인해 수정해야 합니다.
- 서비스마다 사용자 이름(`username`) 정책이 달라 계정이 파편화됩니다.
- 가족이나 외부 협업자 계정을 회수할 때 일부 서비스에서 삭제가 누락되어 보안 구멍이 남기 쉽습니다.

이 문제를 푸는 표준 프로토콜이 **LDAP(Lightweight Directory Access Protocol)**입니다. 사용자와 그룹의 단일 진실 공급원(Single Source of Truth)을 한 곳에 두고, 하위 앱이나 SSO 포털이 LDAP으로 인증과 소속 그룹을 조회하는 구조입니다. 다만 전통적인 OpenLDAP이나 FreeIPA, 혹은 전체 IdP인 Keycloak을 소규모 홈랩에 바로 올리면 관리 부담이 큽니다.

| 비교 항목 | OpenLDAP / FreeIPA | Keycloak | LLDAP |
| :--- | :--- | :--- | :--- |
| **주 역할** | 엔터프라이즈 디렉터리 (POSIX·Kerberos) | 풀스택 IdP (OIDC·SAML·디렉터리) | 웹 앱 인증용 경량 LDAP 디렉터리 |
| **관리 UI** | 별도 구축 필요 (phpLDAPadmin 등) | 내장 웹 콘솔 (설정이 방대함) | 직관적인 내장 웹 UI 기본 제공 |
| **스키마·설정 난이도** | LDIF와 객체 클래스 수동 관리 필요 | Realm·Client·Flow 구성 복잡 | 웹 인증 중심 스키마가 즉시 준비됨 |
| **리소스 특성** | 중형~대형 (FreeIPA는 전용 VM 권장) | JVM 기반 메모리 점유가 큼 | Rust 바이너리로 매우 적은 메모리 사용 |
| **권장 환경** | 사내 Linux 호스트 통합 인증 | 다수 조직·SAML·복잡한 인증 플로우 | 개인·소규모 팀 홈랩 + Authelia 조합 |

**LLDAP(Light LDAP)**은 웹 서비스 인증에 필요한 LDAP v3 핵심 기능만 Rust로 깔끔하게 구현한 오픈소스입니다. 복잡한 LDIF 파일이나 `inetOrgPerson`, `posixAccount` 같은 객체 클래스를 직접 다룰 필요 없이, 내장 웹 UI에서 사용자와 그룹을 만들고 바로 SSO 백엔드로 연결할 수 있습니다.

**언제 LLDAP을 쓰지 말아야 하는가**: LLDAP은 의도적으로 웹 애플리케이션 인증과 그룹 조회에 범위를 제한했습니다. Linux 서버 SSH 로그인에 필요한 `PAM`/`NSS` 연동(`uidNumber`, `gidNumber` 등 POSIX 속성), Kerberos 티켓 발급, Windows Active Directory 그룹 정책(GPO)이 필요하다면 LLDAP 대신 FreeIPA나 Samba AD를 선택해야 합니다. 또한 별도의 SSO 프록시 없이 단일 컨테이너에서 OIDC와 SAML까지 모두 해결하고 싶다면 Keycloak이나 Authentik 쪽이 구성 요소 수를 줄이는 데 유리합니다.

---

## 2. LLDAP 아키텍처 및 내부 네트워크 격리 설계

LLDAP 컨테이너는 두 개의 포트를 엽니다. 관리자가 브라우저로 접속하는 웹 UI 포트(`17170`)와 인증 클라이언트가 조회하는 LDAP 포트(`3890`)입니다. 여기서 중요한 원칙은 **LDAP 포트(`3890`)를 호스트나 외부 인터넷에 절대 노출하지 않는 것**입니다.

```mermaid
flowchart TD
    Admin["관리자 브라우저"] -->|"HTTPS (id.namju.kim)"| NPM["Nginx Proxy Manager"]
    NPM -->|"proxy_network (17170)"| LLDAP["LLDAP 컨테이너"]
    Authelia["Authelia SSO"] -->|"identity_backend (3890)"| LLDAP
    LLDAP -->|"database_network (5432)"| PG["PostgreSQL (lldap DB)"]
```

내부 동작을 한 단계 더 들여다보면, Authelia가 사용자의 아이디와 비밀번호를 검증할 때 먼저 바인드 계정으로 LLDAP(`3890`)에 LDAP Bind를 수행합니다. 이어서 `ou=people` 아래에서 사용자의 DN을 검색하고, 해당 DN과 입력된 비밀번호로 다시 Bind를 시도해 자격 증명을 확인한 뒤 `memberOf` 속성으로 소속 그룹을 읽어 갑니다. LLDAP은 이 LDAP v3 쿼리를 내부적으로 PostgreSQL 조회로 변환해 처리하므로 별도의 Berkeleydb/LMDB 인덱스 튜닝 없이도 안정적인 영속성을 얻습니다.

세 개의 Docker 브릿지 네트워크로 트래픽 경계를 나눕니다.

- **`proxy_network`**: Nginx Proxy Manager가 LLDAP 웹 관리 UI(`https://id.namju.kim`, 포트 `17170`)로 역방향 프록시할 때만 사용합니다.
- **`identity_backend` (`internal: true`)**: 외부 게이트웨이가 차단된 순수 내부 브릿지 네트워크입니다. Authelia와 LLDAP 사이의 평문 LDAP 쿼리가 Docker 호스트 밖으로 빠져나가지 않게 합니다. 다만 LLDAP은 `proxy_network`와 `database_network`에도 연결되므로, 같은 네트워크의 다른 컨테이너까지 `3890` 접근을 막아 주지는 않습니다. 접근 범위를 더 줄이는 방법은 [홈랩 네트워크 설계](/posts/homelab-docker-compose-stacks-network-design/)에서 다룹니다.
- **`database_network`**: 공유 데이터베이스 스택에 미리 프로비저닝해 둔 `lldap` 전용 PostgreSQL 데이터베이스에 연결합니다.

---

## 3. LLDAP Docker Compose 환경 구성과 시크릿 관리

LLDAP은 기본 설정으로 내장 SQLite 파일을 사용할 수도 있지만, 홈랩에서 이미 중앙 PostgreSQL 인스턴스를 운영하고 있다면 `LLDAP_DATABASE_URL`을 지정해 PostgreSQL 백엔드로 통합하는 편이 백업과 복구 관리가 일관됩니다. `identity/docker-compose.yaml`에 정의한 LLDAP 서비스 명세는 다음과 같습니다.

```yaml
# identity/docker-compose.yaml (LLDAP 발췌)
name: identity

services:
  lldap:
    image: lldap/lldap:stable
    container_name: lldap
    restart: unless-stopped
    environment:
      TZ: Asia/Seoul

      # LDAP 기본 식별자(Base DN) 및 관리자 계정
      LLDAP_LDAP_BASE_DN: "dc=namju,dc=kim"
      LLDAP_LDAP_USER_DN: "admin"
      LLDAP_LDAP_USER_EMAIL: "${LLDAP_ADMIN_EMAIL}"
      LLDAP_LDAP_USER_PASS: "${LLDAP_ADMIN_PASSWORD:?required}"

      # 보안 서명 및 암호화 시드 (openssl rand -hex 32)
      LLDAP_JWT_SECRET: "${LLDAP_JWT_SECRET:?required}"
      LLDAP_KEY_SEED: "${LLDAP_KEY_SEED:?required}"

      # 공개 웹 UI URL
      LLDAP_HTTP_URL: "https://id.namju.kim"

      # PostgreSQL 데이터베이스 연결 문자열
      LLDAP_DATABASE_URL: "postgres://lldap_user:${LLDAP_DB_PASSWORD}@postgres:5432/lldap"

    volumes:
      - lldap_data:/data

    networks:
      - proxy_network
      - identity_backend
      - database_network

    healthcheck:
      test:
        - CMD
        - /app/lldap
        - healthcheck
      interval: 30s
      timeout: 10s
      retries: 3
      start_period: 30s

volumes:
  lldap_data:

networks:
  proxy_network:
    external: true
  identity_backend:
    driver: bridge
    internal: true
  database_network:
    external: true
```

Compose 파일에 `ports:` 섹션이 없는 점에 주목할 필요가 있습니다. 웹 UI는 `proxy_network`를 통해 Nginx Proxy Manager가 접근하고, Authelia는 `identity_backend`로 LDAP에 접근하므로 호스트 방화벽에 포트를 열 필요가 없습니다. 또한 `/app/lldap healthcheck` 명령을 헬스체크로 지정해 두면, 같은 스택의 Authelia가 `depends_on: condition: service_healthy` 조건으로 LLDAP 준비 완료 시점을 안전하게 기다릴 수 있습니다.

### 보안 시드 생성

`LLDAP_JWT_SECRET`은 웹 UI 로그인 토큰 서명에 쓰이고, `LLDAP_KEY_SEED`는 데이터베이스에 저장되는 민감 정보와 인증 키를 파생하는 시드 역할을 합니다. OpenSSL로 서로 다른 32바이트 무작위 값을 생성해 `.env` 파일에 저장합니다.

```bash
openssl rand -hex 32 # LLDAP_JWT_SECRET
openssl rand -hex 32 # LLDAP_KEY_SEED
```

> `LLDAP_KEY_SEED`는 반드시 안전한 비밀번호 관리자에 백업해 두고 임의로 교체하지 마십시오. 이 시드에서 파생된 키로 데이터베이스의 비밀 데이터를 암호화하므로, 시드를 변경하거나 분실하면 기존 사용자 자격 증명과 비밀 필드를 복호화할 수 없게 됩니다.
{: .prompt-warning }

---

## 4. 사용자 및 권한 그룹(RBAC) 모델링

컨테이너를 띄우고 Nginx Proxy Manager에서 `https://id.namju.kim`을 `lldap:17170`으로 연결한 뒤, 초기 관리자 계정(`admin`)으로 로그인합니다. 홈랩 전체 서비스가 공통으로 참조할 최소 단위의 역할 기반 그룹(RBAC)을 먼저 정의해 두면 이후 Authelia ACL이나 Gitea·Outline 권한 매핑이 깔끔해집니다.

### 표준 그룹 구성

| 그룹명 (`cn`) | 용도 및 권한 범위 | 할당 서비스 예시 |
| :--- | :--- | :--- |
| `admin` | 시스템 인프라 전권 및 모니터링 접근 | Portainer, Uptime Kuma, Nginx Proxy Manager |
| `developer` | 소스 코드 저장소 및 CI 파이프라인 접근 | Gitea, Gitea Actions Runner |
| `guest` | 읽기 및 공유 지식 베이스 접근 | Outline Wiki |

```mermaid
flowchart TD
    U_Namju["uid=namju"] --> G_Admin["cn=admin"]
    U_Namju --> G_Dev["cn=developer"]
    U_Namju --> G_Guest["cn=guest"]
    U_Guest["uid=family_guest"] --> G_Guest
```

웹 UI에서의 초기 설정 순서는 간단합니다.

1. **Groups 탭**: `admin`, `developer`, `guest` 세 그룹을 생성합니다.
2. **Users 탭**: 메인 사용자(`namju`)를 등록하고 이메일·표시 이름·비밀번호를 지정한 뒤, 세 그룹에 모두 포함합니다.
3. **최소 권한 계정 분리**: 가족이나 외부 협업자 계정은 `guest` 그룹만 부여해 Portainer나 모니터링 대시보드에 접근할 수 없도록 격리합니다.

한 가지 더 권장하는 작업은 **SSO 전용 읽기 바인드 계정 생성**입니다. Authelia 같은 외부 클라이언트에 최고 권한을 가진 `admin` 계정의 비밀번호를 그대로 넘기면, 설정 파일이 유출되었을 때 디렉터리 전체의 사용자·그룹을 수정할 수 있는 위험이 생깁니다. LLDAP에 `authelia_bind` 같은 전용 계정을 하나 만들고 내장 그룹인 **`lldap_strict_readonly`**에만 소속시키면, 사용자 인증과 그룹 조회는 정상 동작하면서도 디렉터리 쓰기 권한은 완전히 차단할 수 있습니다.

---

## 5. 서비스 정상 동작 및 LDAP 쿼리 검증

컨테이너를 기동하고 내장 헬스체크가 `healthy`로 전환되는지 먼저 확인합니다.

```bash
# 컨테이너 실행
docker compose up -d lldap

# 헬스체크 상태 확인
docker inspect --format='{% raw %}{{json .State.Health.Status}}{% endraw %}' lldap
# 출력: "healthy"
```

컨테이너가 정상 기동되었다면, 실제 Authelia가 사용할 `identity_backend` 내부 네트워크에 임시 `ldapsearch` 컨테이너를 붙여 LDAP v3 쿼리가 의도대로 응답하는지 검증합니다.

```bash
docker run --rm --network identity_backend osixia/openldap:latest \
  ldapsearch -x -H ldap://lldap:3890 \
  -b "dc=namju,dc=kim" \
  -D "uid=admin,ou=people,dc=namju,dc=kim" \
  -w "your_admin_password" \
  "(uid=namju)"
```

위 명령에서 `-b`는 검색 시작점(Base DN), `-D`는 바인드할 계정의 전체 DN, 마지막 인자 `"(uid=namju)"`는 검색 필터입니다. 응답 결과에 사용자의 DN(`uid=namju,ou=people,dc=namju,dc=kim`)과 소속 그룹을 나타내는 `memberOf` 항목이 정상 출력되면 디렉터리 구성이 완료된 것입니다.

만약 `Can't contact LDAP server` 오류가 난다면 임시 컨테이너가 `--network identity_backend`로 붙었는지와 `docker ps`에서 `lldap` 컨테이너 이름이 일치하는지 확인합니다. 반대로 `Invalid credentials (49)`가 반환된다면 바인드 DN 경로(`ou=people` 포함 여부)나 `.env`의 초기 관리자 비밀번호가 일치하는지 점검해야 합니다.

---

## 6. 운영 함정과 배포 전 체크리스트

LLDAP은 구성 자체가 단순하지만, 실제 홈랩 운영에 들어가기 전에 두 가지 보안 경계를 분명히 해 두어야 합니다.

> **평문 LDAP 통신 경계와 읽기 전용 바인드 계정**: `ldap://lldap:3890` 평문 통신은 단일 호스트 내부의 `internal: true` 브릿지 네트워크(`identity_backend`) 안에서만 안전합니다. 다른 물리 서버나 LAN 장비가 LLDAP에 직접 질의해야 하는 구조라면 반드시 TLS 인증서를 연결해 LDAPS(`LLDAP_LDAPS_OPTIONS__ENABLED=true`)를 활성화해야 합니다. 또한 운영 환경에서는 `admin` 대신 `lldap_strict_readonly` 그룹 소속 바인드 계정을 Authelia에 연결하는 편이 안전합니다.
{: .prompt-warning }

운영에 투입하기 전 아래 4가지 항목을 점검합니다.

- [ ] `LLDAP_KEY_SEED`와 `LLDAP_JWT_SECRET`을 `openssl rand -hex 32`로 별도 생성하고 안전한 비밀번호 관리자에 백업했는가
- [ ] LDAP 포트(`3890`)를 호스트에 퍼블리시하지 않고, LLDAP과 같은 네트워크에 연결된 다른 컨테이너를 확인했는가
- [ ] PostgreSQL `lldap` 데이터베이스 연결과 `/app/lldap healthcheck`의 `healthy` 상태를 확인했는가
- [ ] RBAC 그룹(`admin`, `developer`, `guest`) 및 `lldap_strict_readonly` 바인드 계정을 구성하고 `ldapsearch`로 `memberOf` 응답을 검증했는가

중앙 계정 디렉터리가 준비되었다면, 다음 단계로 이 LLDAP을 백엔드에 연결해 모든 웹 서비스 앞단에 단일 로그인 관문을 세울 수 있습니다. 구체적인 SSO 및 Forward Auth 연동 방법은 [Authelia와 Nginx Proxy Manager 기반 SSO 구성](/posts/authelia-nginx-proxy-manager-sso-forward-auth/)을 참고하시기 바랍니다.

{% linkpreview "https://github.com/lldap/lldap" %}
