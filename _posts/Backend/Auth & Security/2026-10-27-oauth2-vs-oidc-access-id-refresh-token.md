---
title: "OAuth 2.0과 OIDC의 경계와 Access·ID·Refresh Token 역할 구분"
description: "OAuth 2.0 인가와 OIDC 인증의 경계를 정리하고, Keycloak 26.8.2에서 발급한 Access·ID·Refresh Token 실측 구조와 JWKS 서명·클레임 검증 기준을 설명합니다."
date: 2026-10-27 09:00:00 +0900
tags: [oauth2, oidc, jwt, security]
alt_url: /en/posts/oauth2-vs-oidc-access-id-refresh-token/
mermaid: true
---

> OAuth 2.0 Access Token은 리소스 서버에 API 권한을 위임하는 인가 증명이며, 애플리케이션이 사용자 로그인을 판별하는 인증 수단이 아닙니다. Keycloak 26.8.2에서 한 번의 로그인으로 발급된 Access·ID·Refresh Token 3종을 디코딩하고 JWKS 검증 성공·거부 사례를 비교해 각 토큰의 경계를 정리합니다.

> 이 글의 실측 데이터와 검증 결과는 로컬 격리 Docker 환경의 Keycloak `26.8.2`(`start-dev`, 자체 서명 HTTPS)와 Python `3.14.7`·`PyJWT 2.15.1` 기준으로 확인했습니다. 표준 근거는 RFC 6749와 OpenID Connect Core 1.0입니다.
{: .prompt-info }

## OAuth 2.0은 인가이고 OIDC는 인증입니다

소셜 로그인이나 중앙 IdP(Identity Provider)를 연동할 때 가장 자주 섞이는 개념이 OAuth 2.0과 OpenID Connect(OIDC)입니다. 두 프로토콜은 Authorization Code 흐름을 공유하지만 해결하려는 질문이 다릅니다.

- **OAuth 2.0(RFC 6749)**: "이 클라이언트가 사용자를 대신해 저 API의 특정 리소스에 접근해도 되는가?"를 다루는 **인가(Authorization)** 프레임워크입니다. 발급되는 핵심 산출물은 `access_token`입니다.
- **OIDC(OpenID Connect Core 1.0)**: OAuth 2.0 위에 **인증(Authentication)** 계층을 얹은 표준입니다. 요청 `scope`에 `openid`를 포함하면 IdP가 "지금 로그인한 사용자가 누구이며, 언제 어떤 클라이언트를 위해 인증되었는가?"를 서명된 JWT인 `id_token`으로 돌려줍니다.

실무에서 Access Token만으로 로그인 세션을 만드는 구현이 위험한 이유는 세 가지입니다. 첫째, RFC 6749는 Access Token의 형식을 JWT로 강제하지 않습니다. IdP가 불투명(Opaque) 문자열로 전환하면 클라이언트가 토큰 내부를 파싱하는 코드는 즉시 깨집니다. 둘째, Access Token의 대상(`aud`)은 클라이언트 자신이 아니라 리소스 서버(API)입니다. 다른 클라이언트에 발급된 Access Token을 공격자가 넘겨주더라도 `aud`와 `nonce`가 맞지 않아 정상 로그인과 구분할 수 없습니다. 셋째, Access Token에는 현재 로그인 요청과 1:1로 묶이는 `nonce`나 실제 인증 시점(`auth_time`) 보장이 필수로 들어가지 않습니다.

## Access·ID·Refresh Token 역할과 소비 주체

OIDC Authorization Code 흐름이 끝나면 토큰 엔드포인트는 보통 세 종류의 토큰을 함께 반환합니다. 같은 JSON 응답에 실려 오더라도 각 토큰을 **읽고 검증해야 하는 주체**는 완전히 분리되어 있습니다.

```mermaid
flowchart TD
    IDP["IdP (Keycloak 26.8.2)"] -->|"id_token (RS256)"| RP["클라이언트 앱 (RP)"]
    IDP -->|"access_token (RS256)"| API["리소스 서버 (API)"]
    IDP -->|"refresh_token (HS512)"| TOKEN["IdP /token 엔드포인트"]
    RP -->|"JWKS로 iss·aud·nonce 검증"| SESSION["로컬 세션 생성"]
    API -->|"JWKS로 aud·scope·roles 검증"| RES["보호된 리소스 응답"]
```

세 토큰의 역할과 검증 주체, 그리고 쓰면 안 되는 상황을 표로 정리하면 다음과 같습니다.

| 구분 | `id_token` | `access_token` | `refresh_token` |
| :--- | :--- | :--- | :--- |
| **핵심 목적** | 사용자 신원 인증 증명 (OIDC) | API 리소스 접근 인가 (OAuth 2.0) | 만료된 Access Token 재발급 |
| **소비·검증 주체** | 클라이언트 앱(RP) | 리소스 서버(API) | IdP 토큰 엔드포인트 전용 |
| **기대 `aud` 값** | 클라이언트 자신(`client_id`) | 대상 API ID(Keycloak 기본 `account`) | IdP Issuer URL |
| **Keycloak 기본 `alg`** | `RS256` (비대칭, JWKS 공개키) | `RS256` (비대칭, JWKS 공개키) | `HS512` (대칭키, IdP 내부키) |
| **핵심 클레임** | `iss`, `sub`, `aud`, `nonce`, `at_hash` | `aud`, `scope`, `realm_access`, `resource_access` | `iss`, `sub`, `aud`, `sid`, `scope` |
| **기본 수명(실측)** | `300s` (5분) | `300s` (5분) | `1800s` (30분) |
| **금지되는 오용** | API `Bearer` 토큰으로 전송 | 클라이언트 로그인 인증 근거로 파싱 | 브라우저 `localStorage` 노출·클라이언트 서명 검증 |

## Keycloak 26.8.2 동일 로그인에서 발급된 토큰 3종 실측

이론상의 구분이 실제 IdP 응답에서 어떻게 드러나는지 확인하기 위해 Keycloak `26.8.2`에 `demo-realm`과 Public Client `app1-client`(PKCE `S256` 강제)를 구성했습니다. 테스트 사용자 `alice`로 `scope=openid profile email`, `nonce=demo-nonce-20261203` 조건의 로그인을 1회 수행해 받은 세 토큰의 헤더와 페이로드를 비교했습니다.

| 관찰 항목 | `id_token` | `access_token` | `refresh_token` |
| :--- | :--- | :--- | :--- |
| **Header `alg`** | `RS256` | `RS256` | `HS512` |
| **Header `kid`** | `b44vG5nL...` (Realm RSA 키) | `b44vG5nL...` (동일 RSA 키) | `77499da8-...` (내부 HMAC 키) |
| **Payload `typ`** | `"ID"` | `"Bearer"` | `"Refresh"` |
| **Payload `aud`** | `"app1-client"` | `"account"` | `"https://127.0.0.1:18443/realms/demo-realm"` |
| **Payload `nonce` / `at_hash`** | 모두 포함 | 없음 | 없음 |
| **Payload `scope` / 권한** | 없음 | `scope`, `realm_access`, `resource_access` | `scope`만 포함 (권한 클레임 없음) |
| **수명 (`exp - iat`)** | `300s` | `300s` | `1800s` |

실제 디코딩 결과(서명 원문 마스킹)를 나란히 보면 각 토큰의 목적이 클레임 구성에 그대로 반영되어 있습니다. JWT의 등록·비공개 클레임 구조 자체는 [기존 JWT Payload 비교 글](/posts/jwt-payload-compare/)에서도 정리한 바 있으며, 여기서는 OIDC 발급 시점의 3종 차이에 집중합니다.

```json
{
  "id_token": {
    "header": { "alg": "RS256", "typ": "JWT", "kid": "b44vG5nLsjpADU1ewl_5Y6laaS-22x6ejCqfcee_4Os" },
    "payload": {
      "exp": 1796308157,
      "iat": 1796307857,
      "auth_time": 1796307857,
      "iss": "https://127.0.0.1:18443/realms/demo-realm",
      "aud": "app1-client",
      "sub": "d7f25ecb-41ec-44a7-bcad-d6d986cb566f",
      "typ": "ID",
      "azp": "app1-client",
      "nonce": "demo-nonce-20261203",
      "sid": "P1UHrcGWBnyoj-TOSMyqNKLL",
      "at_hash": "gTDJxHGxoPQYfEofG0he0g",
      "email_verified": true,
      "name": "Alice Kim",
      "preferred_username": "alice",
      "email": "alice@example.test"
    },
    "signature_preview": "KW5ysvVoXFF9...<masked:342chars>"
  },
  "access_token": {
    "header": { "alg": "RS256", "typ": "JWT", "kid": "b44vG5nLsjpADU1ewl_5Y6laaS-22x6ejCqfcee_4Os" },
    "payload": {
      "exp": 1796308157,
      "iat": 1796307857,
      "iss": "https://127.0.0.1:18443/realms/demo-realm",
      "aud": "account",
      "sub": "d7f25ecb-41ec-44a7-bcad-d6d986cb566f",
      "typ": "Bearer",
      "azp": "app1-client",
      "sid": "P1UHrcGWBnyoj-TOSMyqNKLL",
      "realm_access": {
        "roles": ["demo-user", "offline_access", "default-roles-demo-realm", "uma_authorization"]
      },
      "resource_access": {
        "account": { "roles": ["manage-account", "manage-account-links", "view-profile"] }
      },
      "scope": "openid email profile",
      "preferred_username": "alice",
      "email": "alice@example.test"
    },
    "signature_preview": "eR2TlvBFrOCy...<masked:342chars>"
  },
  "refresh_token": {
    "header": { "alg": "HS512", "typ": "JWT", "kid": "77499da8-e5fc-4478-8de6-9551ced55fb2" },
    "payload": {
      "exp": 1796309657,
      "iat": 1796307857,
      "iss": "https://127.0.0.1:18443/realms/demo-realm",
      "aud": "https://127.0.0.1:18443/realms/demo-realm",
      "sub": "d7f25ecb-41ec-44a7-bcad-d6d986cb566f",
      "typ": "Refresh",
      "azp": "app1-client",
      "sid": "P1UHrcGWBnyoj-TOSMyqNKLL",
      "scope": "openid web-origins email roles basic profile acr"
    },
    "signature_preview": "Cfv8er38rSdB...<masked:86chars>"
  }
}
```

이 실측 결과에서 특히 짚어야 할 지점이 두 가지 있습니다.

1. **`id_token`과 `access_token`이 같은 RSA 서명키(`kid`)를 씁니다.** 두 토큰 모두 `b44vG5nL...` 키로 서명되어 있기 때문에, 클라이언트가 JWKS 서명 검증만 통과시키고 `aud` 검사를 생략하면 `access_token`을 `id_token`으로 잘못 수락할 수 있습니다.
2. **`refresh_token`은 대칭키(`HS512`)입니다.** 공개키 목록인 `jwks_uri`에는 이 키가 노출되지 않습니다. 클라이언트는 Refresh Token을 해석하거나 검증하려 하지 말고, 불투명한 자격 증명처럼 안전하게 보관했다가 토큰 갱신 시 IdP로만 보내야 합니다.

> Keycloak 26.8.2 기본 설정에서는 `access_token`의 `aud`가 `"account"`로 발급됩니다. 자체 백엔드 API를 리소스 서버로 붙일 때는 클라이언트 스코프에 Audience Mapper를 추가해 해당 API의 식별자가 `aud`에 포함되도록 구성해야 합니다.
{: .prompt-tip }

## JWKS 기반 ID Token 검증과 변조·오용 차단 실측

OpenID Connect Core 1.0 Section 3.1.3.7은 클라이언트가 `id_token`을 수락하기 전에 서명, `iss`, `aud`, `exp`, `nonce`를 반드시 검증하도록 규정합니다. 아래는 `PyJWT[crypto]`(`2.15.1`)로 `/.well-known/openid-configuration`에서 조회한 `jwks_uri` 공개키를 가져와 검증한 최소 코드입니다.

```python
# verify_id_token.py (PyJWT[crypto]==2.15.1, Python 3.14.7)
# 로컬 자체 서명 TLS 사용 시 실행 전 SSL_CERT_FILE=/path/to/local-ca-cert.pem 지정
import jwt
from jwt import PyJWKClient

# jwks_uri = "https://127.0.0.1:18443/realms/demo-realm/protocol/openid-connect/certs"
jwks_client = PyJWKClient(jwks_uri)
signing_key = jwks_client.get_signing_key_from_jwt(id_token)

claims = jwt.decode(
    id_token,
    signing_key.key,
    algorithms=["RS256"],       # alg 고정으로 none / HS256 혼동 방지
    audience="app1-client",     # aud == client_id 필수 검증
    issuer="https://127.0.0.1:18443/realms/demo-realm",
)
assert claims["nonce"] == expected_nonce
```

위 검증 로직에 네 가지 입력을 넣어 Keycloak 26.8.2에서 발급한 실제 토큰을 테스트한 결과는 다음과 같습니다.

| 테스트 입력 | 검증 결과 | 관찰된 예외·사유 |
| :--- | :---: | :--- |
| 정상 `id_token` (`kid` 일치) | **통과** | `RS256` 서명, `iss`, `aud="app1-client"`, `nonce` 모두 일치 |
| 페이로드 1바이트 변조한 `id_token` | **거부** | `InvalidSignatureError: Signature verification failed` |
| `access_token`을 `id_token` 자리에 전달 | **거부** | `InvalidAudienceError: Audience doesn't match` (`aud="account"`) |
| `expected_nonce` 불일치 | **거부** | `nonce` 비교 단계에서 리플레이·교차 요청 감지 |

`id_token`의 `at_hash` 클레임도 눈여겨볼 만합니다. 함께 발급된 `access_token`의 SHA-256 해시 앞 절반을 Base64URL로 인코딩한 값으로, 토큰 응답이 변조되거나 다른 사용자의 Access Token으로 교체되지 않았는지 대조할 때 활용할 수 있습니다. 실제 웹 애플리케이션에서 `iss`+`sub` 조합으로 로컬 계정을 안전하게 연결하고 JWKS를 검증하는 구현은 [그누보드5 Keycloak OIDC SSO 플러그인 글](/posts/gnuboard5-oidc-sso-login-keycloak/)에 정리해 두었습니다.

## 실무에서 반복되는 토큰 오용 사례와 금지 기준

구조를 알고 있어도 마감에 쫓기면 다음과 같은 우회가 자주 등장합니다. 아래 네 가지는 보안 결함이나 운영 장애로 이어지므로 피해야 합니다.

1. **`id_token`을 API 호출용 `Authorization: Bearer` 헤더에 넣는 경우**: `id_token`의 `aud`는 클라이언트 ID이며 API 권한(`scope`, `roles`)이 없습니다. 리소스 서버가 `id_token`을 받기 시작하면 권한 범위 축소(Least Privilege)가 무너지고, 추후 토큰 갱신 시 IdP가 새 `id_token`을 생략하는 설정에서 인증이 끊길 수 있습니다.
2. **프론트엔드에서 `access_token`을 Base64 디코딩해 로그인 상태를 판단하는 경우**: 서명 검증 없는 디코딩은 클라이언트 조작에 무방비이며, IdP가 Access Token을 불투명 토큰으로 바꾸는 순간 UI 전체가 동작하지 않습니다.
3. **JWKS 서명만 검증하고 `aud`·`iss`·`alg` 고정을 빠뜨리는 경우**: 앞선 실측처럼 Keycloak은 `id_token`과 `access_token`에 같은 RSA `kid`를 씁니다. `audience` 검증을 생략하면 `access_token`이 로그인 검증을 통과하고, `algorithms`를 고정하지 않으면 헤더 변조 공격에 노출됩니다.
4. **수명이 긴 `refresh_token`을 브라우저 `localStorage`에 두는 경우**: 실측 기준 Refresh Token 수명(`1800s`)은 Access Token(`300s`)의 6배이며, 운영 환경에서는 수 시간~수 일로 더 길게 잡는 경우가 많습니다. XSS 한 번으로 장기간 새 Access Token을 발급받을 권한이 통째로 유출됩니다.

> 본 글의 실측은 Keycloak `26.8.2` 단일 컨테이너의 기본 클라이언트 스코프와 매퍼 설정 기준입니다. Realm에 커스텀 Protocol Mapper를 추가하거나 `access_token`을 불투명 토큰으로 설정한 IdP에서는 클레임 구성과 `aud` 값이 달라지므로, 운영 적용 전에 실제 발급 토큰과 `jwks_uri` 메타데이터를 먼저 확인해야 합니다.
{: .prompt-warning }

## 운영 적용 전 체크리스트 및 참고 자료

애플리케이션에 OAuth 2.0과 OIDC를 함께 연동할 때는 배포 전 다음 네 가지를 점검합니다.

- **토큰 용도 분리**: 클라이언트는 `id_token`으로만 로그인 신원을 확인하고, API 호출에는 `access_token`만 전송하는지 확인합니다.
- **ID Token 필수 클레임 검증**: `jwks_uri`의 `kid` 매칭과 `algorithms` 고정 외에 `iss`, `aud == client_id`, `exp`, `nonce`를 모두 검증하는지 확인합니다.
- **리소스 서버 `aud` 매핑**: API 서버가 `access_token`의 `aud`와 `scope`/역할 클레임을 검증하도록 IdP에 전용 Audience Mapper를 등록했는지 확인합니다.
- **사용자 식별 키 고정**: 이메일(`email`) 대신 불변 식별자인 `iss` + `sub` 조합을 로컬 사용자 매핑 키로 사용하는지 확인합니다.

{% linkpreview "https://datatracker.ietf.org/doc/html/rfc6749" %}
{% linkpreview "https://openid.net/specs/openid-connect-core-1_0.html" %}
{% linkpreview "https://www.keycloak.org/docs/latest/securing_apps/index.html" %}
