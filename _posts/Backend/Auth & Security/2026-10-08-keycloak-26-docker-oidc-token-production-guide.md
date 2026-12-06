---
title: "Keycloak 26 Docker 실행부터 OIDC 토큰 검증과 운영 전환 설정"
description: "Keycloak 26.8.2를 Docker로 실행해 임시 관리자 초기화, Realm JSON 임포트, PKCE와 Client Credentials 토큰 검증, Audience 매퍼, 프로덕션 리버스 프록시 전환 설정을 정리합니다."
date: 2026-10-08 09:00:00 +0900
tags: [oidc, oauth2, jwt, docker, sso]
alt_url: /en/posts/keycloak-26-docker-oidc-token-production-guide/
mermaid: true
---

> 로컬에서 `start-dev`로 띄운 Keycloak 26을 실제 OIDC 클라이언트에 연동하고 프로덕션으로 옮기면, 임시 관리자 초기화, `aud` 클레임 누락, `--import-realm` 재기동 스킵, 리버스 프록시 Hostname 불일치에서 자주 막힙니다. `quay.io/keycloak/keycloak:26.8.2`와 PostgreSQL 16 Docker 환경에서 직접 검증한 설정과 응답 결과를 기준으로 정리합니다.

> 본 글의 모든 실행 로그와 토큰 응답은 `quay.io/keycloak/keycloak:26.8.2`와 `postgres:16-alpine` 로컬 Docker 컨테이너에 실제 OIDC·Admin REST API 요청을 보내 확인했습니다. 게시 예제는 재현 편의를 위해 표준 `8080` 포트와 `example.test` 도메인으로 표기합니다.
{: .prompt-info }

## Keycloak 도입 기준과 로컬 실행

Keycloak은 여러 웹 애플리케이션과 API 서버가 하나의 인증 서버(IdP)를 공유해야 할 때 적합합니다. OIDC·OAuth 2.0·SAML 2.0, PKCE, 서비스 계정(M2M), 역할 기반 권한 매핑, 소셜 로그인 브로커링을 한 곳에서 관리할 수 있습니다.

반면 모든 프로젝트에 Keycloak을 올릴 필요는 없습니다. 단일 백엔드 서비스만 있고 외부 SSO 연동 계획이 없다면 프레임워크 내장 세션 로그인이나 관리형 인증 서비스가 유지보수 부담이 적습니다. 홈랩에서 소규모 셀프호스팅 앱 몇 개만 보호하는 용도라면 메모리 점유가 작은 경량 IdP가 더 나은 선택일 수 있습니다. 실제 홈랩 경량 SSO 구성은 [Outline Wiki와 Authelia OIDC 연동 글](/posts/outline-wiki-self-hosted-oidc-sso-setup/)에서 별도로 다루었습니다.

### `KC_BOOTSTRAP_ADMIN_*`와 `start-dev` vs `start`

Keycloak 26에서 처음 마주치는 변화는 초기 관리자 환경 변수입니다. 구버전 튜토리얼에서 자주 보이는 `KEYCLOAK_ADMIN`과 `KEYCLOAK_ADMIN_PASSWORD`는 deprecated되었습니다. `26.8.2`에서 구 변수를 넘겨 기동하면 아직 동작은 하지만 아래 deprecation 경고가 출력됩니다.

```text
WARN  [org.keycloak.services] (main) KC-SERVICES0110: Environment variable 'KEYCLOAK_ADMIN' is deprecated, use 'KC_BOOTSTRAP_ADMIN_USERNAME' instead
WARN  [org.keycloak.services] (main) KC-SERVICES0110: Environment variable 'KEYCLOAK_ADMIN_PASSWORD' is deprecated, use 'KC_BOOTSTRAP_ADMIN_PASSWORD' instead
INFO  [org.keycloak.services] (main) KC-SERVICES0077: Created temporary admin user with username legacyadmin
```

현재 공식 방식은 `KC_BOOTSTRAP_ADMIN_USERNAME`과 `KC_BOOTSTRAP_ADMIN_PASSWORD`입니다.

```bash
docker run -d --name keycloak-dev \
  -p 8080:8080 \
  -e KC_BOOTSTRAP_ADMIN_USERNAME=admin \
  -e KC_BOOTSTRAP_ADMIN_PASSWORD=change-me-local \
  quay.io/keycloak/keycloak:26.8.2 \
  start-dev
```

이 변수로 생성된 계정은 로그에 `KC-SERVICES0077: Created temporary admin user with username admin`으로 기록되며, Admin REST API(`/admin/realms/master/users?username=admin&exact=true`)로 조회해 보면 임시 관리자 속성이 붙어 있습니다.

```json
{
  "username": "admin",
  "enabled": true,
  "attributes": {
    "is_temporary_admin": ["true"]
  }
}
```

이 부트스트랩 변수는 `master` Realm이 비어 있는 **최초 초기화 시점에만** 적용됩니다. PostgreSQL 볼륨이 유지된 상태에서 `KC_BOOTSTRAP_ADMIN_USERNAME=admin2`로 컨테이너를 재기동해 테스트해 보면, `admin2` 로그인은 `HTTP 400 invalid_grant`로 거부되고 기존 `admin` 계정만 유지됩니다. 운영 환경에서는 최초 로그인 후 `master` Realm에 영구 관리자 계정을 새로 만들고 임시 관리자 계정을 삭제해야 합니다.

로컬 개발용 `start-dev`와 운영용 `start`의 차이도 명확히 구분해야 합니다.

| 항목 | `start-dev` (개발용) | `start` (운영용) |
| :--- | :--- | :--- |
| 기본 데이터베이스 | 내장 H2 (`jdbc-h2`, 컨테이너 삭제 시 유실) | 외부 RDBMS 필수 (PostgreSQL 등 명시 권장) |
| HTTP / TLS 기본값 | HTTP 8080 허용 (`Profile dev activated`) | HTTPS 필수, 키 미설정 시 기동 거부 |
| Hostname 검사 | 완화 (`hostname-strict=false`) | 엄격 (`KC_HOSTNAME` 명시 필요) |
| 운영 사용 여부 | 불가 (`DO NOT use this configuration in production`) | 프로덕션 표준 명령 |

실제로 TLS 인증서나 `KC_HTTP_ENABLED=true` 없이 `quay.io/keycloak/keycloak:26.8.2 start`만 단독 실행하면 종료 코드 `2`와 함께 즉시 중단됩니다.

```text
WARNING: Usage of the default value for the db option in the production profile is deprecated. Please explicitly set the db instead.
Key material not provided to setup HTTPS. Please configure your keys/certificates, or if HTTPS access is not needed see the `http-enabled` option. If you meant to start the server in development mode, see the `start-dev` command.
```

## Realm·Client·Role 계층 구조와 JSON 임포트

Keycloak의 기본 `master` Realm은 서버 관리 전용 공간입니다. 애플리케이션 사용자와 클라이언트를 `master`에 섞어 두면 관리 콘솔 권한과 서비스 권한 경계가 무너집니다. 서비스용 Realm(예: `demo-realm`)을 별도로 분리하면 OIDC Discovery 문서(`/.well-known/openid-configuration`)부터 완전히 격리됩니다.

```mermaid
flowchart TD
    R["Realm (demo-realm)"] --> C["Client (demo-spa / demo-worker)"]
    R --> U["User / Service Account"]
    R --> RR["Realm Role (app-user)"]
    C --> CR["Client Role (order:read)"]
    C --> CS["Client Scope (Audience 매퍼)"]
    CS --> T["JWT Access / ID Token"]
```

실제로 `GET /realms/demo-realm/.well-known/openid-configuration`과 `master` Realm의 Discovery 응답을 비교하면 6개 핵심 엔드포인트(`issuer`, `authorization_endpoint`, `token_endpoint`, `jwks_uri`, `userinfo_endpoint`, `end_session_endpoint`)가 모두 `/realms/<realm>/...` 경로로 분리되어 노출됩니다.

```json
{
  "issuer": "http://localhost:8080/realms/demo-realm",
  "authorization_endpoint": "http://localhost:8080/realms/demo-realm/protocol/openid-connect/auth",
  "token_endpoint": "http://localhost:8080/realms/demo-realm/protocol/openid-connect/token",
  "jwks_uri": "http://localhost:8080/realms/demo-realm/protocol/openid-connect/certs",
  "userinfo_endpoint": "http://localhost:8080/realms/demo-realm/protocol/openid-connect/userinfo",
  "end_session_endpoint": "http://localhost:8080/realms/demo-realm/protocol/openid-connect/logout"
}
```

### `--import-realm` 자동 구성과 재기동 스킵 주의사항

로컬과 CI 환경에서 콘솔 클릭 대신 Realm 설정을 코드로 재현하려면 `/opt/keycloak/data/import/demo-realm-realm.json` 경로에 JSON을 마운트하고 `--import-realm` 옵션을 붙입니다.

```bash
docker run -d --name keycloak-import \
  -p 8080:8080 \
  -e KC_BOOTSTRAP_ADMIN_USERNAME=admin \
  -e KC_BOOTSTRAP_ADMIN_PASSWORD=change-me-local \
  -v "$(pwd)/demo-realm-realm.json:/opt/keycloak/data/import/demo-realm-realm.json:ro" \
  quay.io/keycloak/keycloak:26.8.2 \
  start-dev --import-realm
```

빈 PostgreSQL DB로 처음 기동하면 `IGNORE_EXISTING` 전략으로 `demo-realm`이 자동 생성됩니다. 그런데 JSON 파일의 `displayName`을 수정하고 같은 DB로 컨테이너를 재기동하면 변경 사항이 반영되지 않습니다.

```text
# 1차 기동 (빈 DB)
INFO  [org.keycloak.services] (main) KC-SERVICES0030: Full model import requested. Strategy: IGNORE_EXISTING
INFO  [org.keycloak.exportimport.util.ImportUtils] (main) Realm 'demo-realm' imported

# 2차 기동 (JSON 수정 후 동일 DB 재기동)
INFO  [org.keycloak.services] (main) KC-SERVICES0030: Full model import requested. Strategy: IGNORE_EXISTING
INFO  [org.keycloak.exportimport.util.ImportUtils] (main) Realm 'demo-realm' already exists. Import skipped
```

`--import-realm`은 최초 부트스트랩 용도이지 선언적 상태 동기화(diff 적용) 도구가 아닙니다. 영속 DB가 유지되는 환경에서 Realm 설정을 변경하려면 Admin REST API나 Terraform Keycloak Provider 같은 IaC 도구를 써야 합니다.

> 공식 문서([Importing and Exporting Realms](https://www.keycloak.org/server/importExport))에 따르면 `kc.sh export`는 활성 세션과 이벤트 로그를 내보내지 않습니다. 따라서 운영 환경의 데이터 보호는 `kc.sh export`가 아니라 PostgreSQL 자체 백업(`pg_dump`, 스냅샷)으로 수행해야 합니다.
{: .prompt-warning }

## OIDC 토큰 흐름: PKCE와 Client Credentials

애플리케이션 유형에 따라 Keycloak 클라이언트는 크게 **Public Client**와 **Confidential Client**로 나눕니다.

| 구분 | Public Client (`demo-spa`) | Confidential Client (`demo-worker`) |
| :--- | :--- | :--- |
| 대표 대상 | 브라우저 SPA, 모바일 네이티브 앱 | 백엔드 서버, 배치 워커, 내부 API |
| Client Secret 보관 | 불가 (`publicClient: true`) | 가능 (`publicClient: false`) |
| 권장 Grant Type | Authorization Code + PKCE (`S256`) | Authorization Code(+PKCE) 또는 `client_credentials` |
| ID Token 발급 여부 | `openid` 스코프 요청 시 발급 | `client_credentials`에서는 미발급 |

### Public Client: PKCE `S256` 검증과 JWKS·UserInfo 확인

`demo-spa` 클라이언트에 `pkce.code.challenge.method: "S256"`을 강제해 두면, `code_challenge`를 생략한 `/auth` 요청은 `302` 에러 리다이렉트(`error=invalid_request`, `Missing parameter: code_challenge_method`)로 차단됩니다. 로그인에 성공해 인가 코드를 받은 뒤에도 잘못된 `code_verifier`를 `/token`에 보내면 `400 invalid_grant`로 거부됩니다.

```text
HTTP/1.1 400 Bad Request
{"error": "invalid_grant", "error_description": "PKCE verification failed: Code mismatch"}
```

정상 `code_verifier`로 토큰을 교환하면 `access_token`과 `id_token`이 반환됩니다. 리소스 서버는 토큰 헤더의 `kid`와 일치하는 공개키를 `jwks_uri`에서 가져와 `RS256` 서명을 검증합니다. 검증을 통과한 Access Token으로 `userinfo_endpoint`를 호출하면 `200 OK`와 함께 사용자 클레임이 돌아옵니다.

```json
{
  "sub": "86da39f5-9006-47fd-b9e9-85e9c974cdf8",
  "email_verified": true,
  "name": "Alice Kim",
  "preferred_username": "alice",
  "given_name": "Alice",
  "family_name": "Kim",
  "email": "alice@example.test"
}
```

> 로컬 HTTP 환경에서 Python `requests` 같은 비브라우저 클라이언트로 로그인 폼을 자동 테스트할 때는 주의할 점이 있습니다. Keycloak 26은 `start-dev`에서도 로그인 세션 쿠키(`AUTH_SESSION_ID` 등)에 `Secure` 속성을 붙입니다. 최신 브라우저는 `http://localhost`를 보안 컨텍스트로 취급해 쿠키를 전송하지만, 일반 HTTP 클라이언트 라이브러리는 `Secure` 쿠키를 누락해 `Restart login cookie not found` 오류를 낼 수 있습니다. PKCE `S256` 스펙 자체의 동작 원리는 [OAuth 2.1과 PKCE S256 정리 글](/posts/oauth2-1-rfc9700-pkce-s256-implicit-ropc/)에서 자세히 다루었습니다.
{: .prompt-tip }

### Confidential Client: `client_credentials` 서버 간 토큰 발급

사용자 개입 없는 서버 간(M2M) 호출에는 `serviceAccountsEnabled: true`가 켜진 Confidential Client(`demo-worker`)를 사용합니다.

```bash
curl -s -X POST "http://localhost:8080/realms/demo-realm/protocol/openid-connect/token" \
  -H "Content-Type: application/x-www-form-urlencoded" \
  -d "grant_type=client_credentials" \
  -d "client_id=demo-worker" \
  -d "client_secret=demo-worker-secret"
```

시크릿이 맞으면 `id_token` 없이 `access_token`만 `200 OK`로 발급되며, 토큰의 `preferred_username`은 `service-account-demo-worker`, `azp`는 `demo-worker`로 채워집니다. 반대로 잘못된 시크릿을 보내면 즉시 `401`로 차단됩니다.

```json
{
  "error": "unauthorized_client",
  "error_description": "Invalid client or Invalid client credentials"
}
```

## Access Token 권한 구조와 Audience 매퍼 설정

Keycloak이 발급한 Access Token을 백엔드 API 서버에서 인가(Authorization)에 쓸 때 가장 먼저 확인해야 할 클레임은 `realm_access`, `resource_access`, 그리고 `aud`입니다.

Realm Role `app-user`와 `demo-api` 클라이언트의 Client Role `order:read`를 함께 가진 사용자 `alice`의 Access Token을 디코딩하면 권한이 두 위치로 나뉘어 들어갑니다.

```json
{
  "aud": "demo-api",
  "azp": "demo-spa",
  "preferred_username": "alice",
  "realm_access": {
    "roles": ["app-user"]
  },
  "resource_access": {
    "demo-api": {
      "roles": ["order:read"]
    }
  }
}
```

여기서 한 가지 중요한 내부 동작이 있습니다. Keycloak의 기본 `roles` Client Scope에는 **`audience resolve` 매퍼**가 포함되어 있습니다. 이 매퍼는 토큰의 `resource_access`에 등장한 클라이언트 ID를 자동으로 `aud` 클레임에 추가합니다. 그래서 `demo-api` Client Role을 가진 `alice`는 별도 설정 없이도 `aud: "demo-api"`를 받습니다.

문제는 **`demo-api` Client Role이 없는 사용자**에서 발생합니다. Realm Role(`app-user`)만 가진 사용자 `bob`이나 `client_credentials`로 토큰을 받은 `demo-worker`는 `resource_access`에 `demo-api`가 없으므로, 기본 상태에서 `aud`가 `"account"`만 담깁니다. 리소스 서버가 엄격하게 `aud == "demo-api"`를 검사하면 여기서 `401`이 납니다.

해결 방법은 `demo-api-audience`라는 Client Scope를 만들고, **Audience Protocol Mapper(`oidc-audience-mapper`)**에서 `included.client.audience`를 `demo-api`로 지정한 뒤 `demo-spa`·`demo-worker`의 Default Client Scope에 연결하는 것입니다.

```json
{
  "name": "demo-api-audience-mapper",
  "protocol": "openid-connect",
  "protocolMapper": "oidc-audience-mapper",
  "config": {
    "included.client.audience": "demo-api",
    "id.token.claim": "false",
    "access.token.claim": "true"
  }
}
```

이 매퍼를 연결한 뒤 `bob`과 `demo-worker`의 토큰을 다시 발급해 보면 `aud` 클레임이 아래처럼 바뀝니다.

| 대상 | Audience Mapper 적용 전 `aud` | Audience Mapper 적용 후 `aud` |
| :--- | :--- | :--- |
| `alice` (`demo-api` Client Role 보유) | `"demo-api"` (`audience resolve` 자동 추가) | `"demo-api"` |
| `bob` (Realm Role `app-user`만 보유) | `"account"` | `["demo-api", "account"]` |
| `demo-worker` (`client_credentials`) | `"account"` | `["demo-api", "account"]` |

이 토큰의 `realm_access`와 `resource_access`를 Spring Security `GrantedAuthority`로 변환하는 방법은 [Spring Security 6과 Keycloak 26 권한 매핑 글](/posts/spring-security-6-keycloak-26-oidc-role-mapping/)에서 이어서 확인할 수 있습니다.

## 프로덕션 전환 설정과 리버스 프록시 분기

운영 환경에서는 내장 H2와 `start-dev`를 버리고 PostgreSQL + `start` 명령으로 전환합니다. 앞단에 Nginx, Traefik, Caddy 같은 리버스 프록시가 TLS를 종료(TLS Termination)하는 구성이라면 Keycloak 26의 **Hostname v2**와 **`KC_PROXY_HEADERS`** 설정이 핵심입니다. 구버전의 `KC_PROXY=edge` 옵션은 제거되었으므로 `KC_PROXY_HEADERS=xforwarded`와 `KC_HTTP_ENABLED=true` 조합을 사용합니다.

```yaml
# compose.prod.yaml (핵심 설정 발췌)
services:
  keycloak:
    image: quay.io/keycloak/keycloak:26.8.2
    command: start
    environment:
      KC_DB: postgres
      KC_DB_URL: jdbc:postgresql://postgres:5432/keycloak
      KC_DB_USERNAME: keycloak
      KC_DB_PASSWORD: ${KC_DB_PASSWORD}
      KC_HOSTNAME: https://auth.example.test
      KC_HOSTNAME_BACKCHANNEL_DYNAMIC: "true"
      KC_PROXY_HEADERS: xforwarded
      KC_HTTP_ENABLED: "true"
```

Docker Compose처럼 브라우저와 백엔드 컨테이너의 접근 경로가 다를 때 특히 유용한 옵션이 `KC_HOSTNAME_BACKCHANNEL_DYNAMIC=true`입니다. 브라우저(외부 프록시)는 `https://auth.example.test`로 접근하지만, 같은 Docker 네트워크 안의 백엔드 컨테이너는 `http://keycloak:8080`으로 토큰 교환이나 JWKS 조회를 해야 할 때 `iss` 불일치 없이 경로를 나눌 수 있습니다.

실제 `Profile prod activated` 상태에서 두 경로로 Discovery 문서를 조회한 결과는 다음과 같습니다.

| Discovery 필드 | 외부 프록시 헤더 조회 (`X-Forwarded-*`) | 내부 Docker 네트워크 조회 (`http://keycloak:8080`) |
| :--- | :--- | :--- |
| `issuer` | `https://auth.example.test/realms/demo-realm` | `https://auth.example.test/realms/demo-realm` |
| `authorization_endpoint` | `https://auth.example.test/.../auth` | `https://auth.example.test/.../auth` |
| `end_session_endpoint` | `https://auth.example.test/.../logout` | `https://auth.example.test/.../logout` |
| `token_endpoint` | `https://auth.example.test/.../token` | `http://keycloak:8080/.../token` |
| `jwks_uri` | `https://auth.example.test/.../certs` | `http://keycloak:8080/.../certs` |
| `userinfo_endpoint` | `https://auth.example.test/.../userinfo` | `http://keycloak:8080/.../userinfo` |

프론트채널(`issuer`, 로그인·로그아웃 URL)은 외부 도메인을 유지하고, 백채널(`token`, `jwks_uri`, `userinfo`)만 요청 호스트 기준으로 동적 분기됩니다. 실제 PHP 앱 컨테이너 연동 사례는 [그누보드5 Keycloak OIDC SSO 연동 글](/posts/gnuboard5-oidc-sso-login-keycloak/)에서도 같은 원리로 적용했습니다.

> `KC_HOSTNAME_BACKCHANNEL_DYNAMIC=true`를 켤 때 `KC_HOSTNAME`에 `https://` 스킴을 빼고 `auth.example.test`만 적으면 `ERROR: hostname-backchannel-dynamic must be set to false if hostname is not provided as full URL` 오류와 함께 종료 코드 `1`로 기동이 중단됩니다. 반드시 전체 URL(`https://auth.example.test`)을 넣어야 합니다.
{: .prompt-warning }

## 정리

Keycloak 26을 로컬 테스트에서 프로덕션으로 넘기기 전에 아래 5가지를 점검해 두면 초반 장애 대부분을 피할 수 있습니다.

1. **초기 관리자 정리**: `KC_BOOTSTRAP_ADMIN_*`로 생성된 임시 관리자로 첫 로그인한 뒤 영구 관리자 계정을 만들고 임시 계정을 삭제합니다.
2. **Realm 분리와 백업 전략**: 애플리케이션은 `master`가 아닌 전용 Realm에 두고, 운영 백업은 `kc.sh export` 대신 PostgreSQL 백업으로 구성합니다.
3. **클라이언트 보안 기본값**: Public Client는 PKCE `S256`을 강제하고, 서버 간 통신은 `client_credentials` 전용 Confidential Client로 분리합니다.
4. **Audience 검증 일치**: Realm Role 기반 사용자나 M2M 서비스 계정이 API를 호출한다면 Audience Protocol Mapper로 대상 API Client ID를 `aud`에 명시합니다.
5. **Hostname v2와 프록시 헤더**: `start` 모드에서 PostgreSQL을 연결하고 `KC_HOSTNAME`(전체 URL), `KC_PROXY_HEADERS=xforwarded`, 필요 시 `KC_HOSTNAME_BACKCHANNEL_DYNAMIC=true`를 설정합니다.

### 참고 자료

{% linkpreview "https://www.keycloak.org/server/bootstrap-admin-recovery" %}

{% linkpreview "https://www.keycloak.org/server/configuration-production" %}

{% linkpreview "https://www.keycloak.org/server/hostname" %}

{% linkpreview "https://www.keycloak.org/server/importExport" %}
