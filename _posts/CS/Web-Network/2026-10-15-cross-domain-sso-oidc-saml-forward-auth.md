---
title: "크로스 도메인 SSO 동작 원리와 OIDC·SAML 2.0·Forward Auth 선택 기준"
description: "브라우저 쿠키 격리 환경에서 크로스 도메인 SSO가 IdP 1st-party 세션과 리다이렉트로 동작하는 원리를 Keycloak 26.8.2 실측으로 확인하고, OIDC·SAML 2.0·Forward Auth 선택 기준을 정리합니다."
date: 2026-10-15 09:00:00 +0900
tags: [sso, oidc, security, networking, architecture]
alt_url: /en/posts/cross-domain-sso-oidc-saml-forward-auth/
mermaid: true
---

> 브라우저는 다른 도메인 간 쿠키를 공유하지 않습니다. 크로스 도메인 SSO는 앱끼리 쿠키를 나누는 대신, 중앙 IdP 도메인의 1st-party 세션 쿠키와 브라우저의 Top-level 리다이렉트, 그리고 서명된 토큰 또는 어설션 교환으로 동작합니다.

> 이 글의 HTTP 시퀀스와 쿠키 관찰 결과는 로컬 Docker 환경의 `quay.io/keycloak/keycloak:26.8.2`(`start-dev --import-realm`, 자체 서명 TLS)와 Python `requests.Session`으로 재현한 기준입니다.
{: .prompt-info }

## 브라우저 쿠키 격리와 크로스 도메인 SSO의 전제

사내 도구와 여러 웹 서비스를 운영하다 보면 `app1.example.test`에서 로그인한 사용자가 `app2.example.test`로 이동할 때 비밀번호를 다시 입력하지 않게 만들고 싶어집니다. 이때 가장 먼저 떠오르는 오해는 "앱 A가 발급한 세션 쿠키를 앱 B도 읽으면 되지 않을까?"입니다.

브라우저의 Same-Origin Policy(SOP)와 쿠키 도메인 스코프 규칙 때문에 서로 다른 도메인은 상대방의 쿠키를 읽거나 전송할 수 없습니다. 브라우저가 오리진 경계를 어떻게 통제하는지는 [HTTP 멱등성과 CORS Preflight 동작 원리](/posts/http-idempotency-and-cors-preflight-mechanics/)에서 다룬 교차 출처 제한과 같은 맥락에 있습니다.

같은 상위 도메인 아래 서브도메인만 묶는다면 `Domain=.example.com`처럼 상위 도메인 쿠키를 발급해 공유할 수는 있습니다. 하지만 이 방식은 두 가지 한계가 분명합니다.

- **완전히 다른 도메인에는 적용 불가**: `service-a.com`과 `service-b.io`처럼 최상위 등록 도메인(eTLD+1)이 다르면 브라우저 정책상 쿠키를 공유할 수 없습니다.
- **보안 반경(Blast Radius) 확대**: 상위 도메인 쿠키를 쓰면 해당 도메인 아래의 모든 서브도메인이 동일한 세션 쿠키를 전송받습니다. 정적 마케팅 페이지나 오래된 서브도메인 하나만 XSS에 노출되어도 전체 서비스의 세션이 함께 위험해집니다.

따라서 실무의 크로스 도메인 SSO는 앱 도메인 간 쿠키 공유를 포기하고, **인증 상태의 단일 진실 공급원(Single Source of Truth)을 중앙 IdP(Identity Provider) 도메인 하나에 집중**시키는 구조로 문제를 풉니다.

## IdP 1st-party 세션과 리다이렉트 흐름

크로스 도메인 SSO의 핵심은 브라우저가 **Top-level 리다이렉트**로 IdP 도메인에 직접 방문한다는 점입니다. 브라우저는 주소창의 오리진이 IdP(`auth.example.test`)로 바뀔 때, IdP 도메인에 저장된 **1st-party 세션 쿠키**를 자동으로 요청에 실어 보냅니다.

```mermaid
sequenceDiagram
    participant B as Browser
    participant A1 as App 1
    participant A2 as App 2
    participant IdP as IdP (Keycloak)

    B->>A1: 1. 보호 리소스 요청
    A1-->>B: 2. 302 IdP /auth
    B->>IdP: 3. 로그인 폼 제출
    IdP-->>B: 4. IdP 쿠키 + 302 code
    B->>A1: 5. /callback?code
    A1->>IdP: 6. 토큰 교환·로컬 세션

    B->>A2: 7. 다른 도메인 앱 진입
    A2-->>B: 8. 302 IdP /auth
    B->>IdP: 9. /auth (IdP 쿠키 첨부)
    IdP-->>B: 10. 302 새 code (무입력)
    B->>A2: 11. /callback?code
    A2->>IdP: 12. 토큰 교환·로컬 세션
```

흐름을 두 단계로 나누어 보면 원리가 명확해집니다.

1. **첫 번째 앱(`App 1`) 로그인**: 사용자가 인증되지 않은 상태로 `App 1`에 접근하면 `App 1`은 브라우저를 IdP의 인가 엔드포인트(`/auth`)로 리다이렉트합니다. 사용자가 IdP 화면에서 자격 증명을 제출하면 IdP는 **IdP 도메인 전용 세션 쿠키**를 브라우저에 저장하고, 일회용 인가 코드(`code`)를 붙여 `App 1`의 콜백 URL로 돌려보냅니다. `App 1`은 이 `code`를 백채널에서 IdP와 교환해 토큰을 검증하고, 자기 도메인만의 로컬 세션을 생성합니다.
2. **두 번째 앱(`App 2`) 자동 로그인**: 사용자가 완전히 다른 도메인의 `App 2`에 접근하면 `App 2` 역시 로컬 세션이 없으므로 브라우저를 같은 IdP의 `/auth`로 리다이렉트합니다. 이때 브라우저는 IdP 도메인으로 Top-level 이동을 수행하므로, 1단계에서 저장한 IdP의 1st-party 세션 쿠키를 자동으로 첨부합니다. IdP는 이미 유효한 세션을 확인했으므로 로그인 화면을 건너뛰고 즉시 `App 2`용 새 `code`를 발급합니다.

결국 `App 1`과 `App 2`는 서로의 쿠키를 전혀 보지 못합니다. 각 앱은 여전히 자기 도메인의 세션만 관리하고, **IdP 도메인의 1st-party 세션 쿠키**가 여러 앱 사이의 로그인 상태를 이어 주는 다리 역할을 합니다.

## Keycloak 26.8.2 로컬 환경에서 확인한 SSO 시퀀스

이 원리가 실제 IdP에서 어떤 HTTP 응답과 `Set-Cookie` 헤더로 나타나는지 확인하기 위해, 로컬 Docker 환경에서 Keycloak `26.8.2` 컨테이너를 띄워 재현했습니다.

- **실행 환경**: `quay.io/keycloak/keycloak:26.8.2` (`start-dev --import-realm`, 자체 서명 TLS `https://127.0.0.1:18443`), `demo-realm`
- **클라이언트 구성**: 서로 다른 콜백 도메인을 가진 `app1-client`(`http://app1.example.test/callback`)와 `app2-client`(`http://app2.example.test/callback`), PKCE `S256` 적용
- **검증 클라이언트**: Python `requests.Session`(브라우저 CookieJar와 Top-level 리다이렉트 시뮬레이션, `REQUESTS_CA_BUNDLE`로 로컬 CA 신뢰)

실제 로그인부터 두 번째 앱의 무입력 SSO, 그리고 쿠키가 없는 대조군까지 요청한 결과는 다음과 같습니다(쿠키 값은 민감정보 마스킹 처리).

```json
{
  "step2_app1_login_post": {
    "status": 302,
    "location_origin_path": "http://app1.example.test/callback",
    "location_query_keys": ["code", "iss", "session_state", "state"],
    "code_issued": true,
    "set_cookies": [
      "KC_RESTART=; Version=1; Path=/realms/demo-realm/; Max-Age=0",
      "KEYCLOAK_IDENTITY=eyJhbGci...<masked:580chars>; Version=1; Path=/realms/demo-realm/; Secure; HttpOnly; SameSite=None",
      "KEYCLOAK_SESSION=5TsKbKId...<masked:64chars>; Version=1; Path=/realms/demo-realm/; Max-Age=36000; Secure; SameSite=None"
    ]
  },
  "cookie_jar_after_app1_login": [
    { "domain": "127.0.0.1", "path": "/realms/demo-realm/", "name": "AUTH_SESSION_ID", "secure": true, "httponly": true, "samesite": "None" },
    { "domain": "127.0.0.1", "path": "/realms/demo-realm/", "name": "KEYCLOAK_IDENTITY", "secure": true, "httponly": true, "samesite": "None" },
    { "domain": "127.0.0.1", "path": "/realms/demo-realm/", "name": "KEYCLOAK_SESSION", "secure": true, "httponly": false, "samesite": "None" }
  ],
  "step3_app2_silent_sso": {
    "status": 302,
    "password_prompted": false,
    "location_origin_path": "http://app2.example.test/callback",
    "location_query_keys": ["code", "iss", "session_state", "state"],
    "code_issued": true,
    "same_session_state": true
  },
  "step4_app2_without_idp_cookie": {
    "status": 200,
    "login_form_found": true
  }
}
```

이 출력에서 주목할 지점은 세 가지입니다.

1. **쿠키의 귀속 오리진**: `app1-client` 로그인 직후 CookieJar를 확인하면 `KEYCLOAK_IDENTITY`(`HttpOnly`, 실제 SSO 신원 세션 증명)와 `KEYCLOAK_SESSION`(`Max-Age=36000`, 비-HttpOnly, OIDC Session Management 상태 확인용)이 모두 IdP 오리진(`127.0.0.1`, `Path=/realms/demo-realm/`)에만 저장되었습니다. `app1.example.test`나 `app2.example.test` 도메인의 쿠키는 하나도 생성되지 않았습니다.
2. **비밀번호 없는 `app2` 코드 발급과 동일 `session_state`**: 같은 CookieJar로 `app2-client`의 `/auth` 엔드포인트를 호출하자 로그인 폼(`200 OK`) 대신 즉시 `302 Found`로 `http://app2.example.test/callback`에 새 `code`가 발급되었습니다. 이때 반환된 `session_state` 값이 `app1-client` 로그인 때와 일치해 동일한 IdP 세션을 공유하고 있음을 확인했습니다.
3. **빈 CookieJar 대조군**: IdP 쿠키가 없는 새 세션으로 `app2-client`의 `/auth`를 호출하면 즉시 `200 OK`와 함께 로그인 폼이 반환됩니다.

> **실험 조건과 한계**: Keycloak 26.8.2는 세션 쿠키에 `Secure; SameSite=None`을 기본 부여합니다. 최신 브라우저는 `http://localhost`와 `http://127.0.0.1`을 Secure Context로 취급하지만, RFC 6265를 엄격히 따르는 HTTP 클라이언트(`requests` 등)는 평문 `http://`로 `Secure` 쿠키를 전송하지 않으므로 로컬 TLS 인증서를 적용해 실제 HTTPS 환경과 같은 조건으로 검증했습니다. 또한 이 실험은 단일 컨테이너와 HTTP 클라이언트 시뮬레이션 기준이며, 실제 브라우저의 서드파티 쿠키 차단 환경에서 동작하는 백그라운드 iframe 세션 감지는 별도 검증 범위입니다.
{: .prompt-info }

## OIDC, SAML 2.0, Forward Auth 구조 비교

크로스 도메인 SSO에서 IdP 세션이 확인된 뒤, **인증 결과를 애플리케이션에 전달하고 검증하는 방식**은 크게 **OIDC**, **SAML 2.0**, **Reverse Proxy Forward Auth** 세 갈래로 나뉩니다.

```mermaid
flowchart TD
    Req["클라이언트 요청"] --> Branch{"인증 전달 경계"}
    Branch -->|"서명 JWT"| OIDC["OIDC (JWKS 직접 검증)"]
    Branch -->|"서명 XML"| SAML["SAML 2.0 (XML 서명 검증)"]
    Branch -->|"프록시 위임"| FA["Forward Auth (프록시 헤더 주입)"]
```

가장 큰 구조적 차이는 **신뢰 경계(Trust Boundary)**입니다.

- **OIDC(OpenID Connect 1.0)**는 OAuth 2.0 위에 인증 계층을 얹은 표준입니다. 앱은 IdP가 발급한 JWT 형태의 `id_token`을 IdP의 공개키 목록(`jwks_uri`)으로 직접 암호학적 검증을 수행합니다. [그누보드5 OIDC SSO 플러그인 구현기](/posts/gnuboard5-oidc-sso-login-keycloak/)처럼 앱 내부에 OIDC 클라이언트를 붙이면 인증과 함께 API 인가 토큰까지 일관되게 다룰 수 있습니다. `id_token`과 `access_token`의 세부 역할과 검증 기준은 [OAuth 2.0과 OIDC의 경계와 토큰 역할](/posts/oauth2-vs-oidc-access-id-refresh-token/)에서 이어서 정리합니다.
- **SAML 2.0**은 OASIS에서 제정한 XML 기반 연합 인증 표준입니다. IdP가 서명(필요 시 암호화)한 XML 어설션을 브라우저의 HTTP-POST 바인딩 등으로 서비스 제공자(SP)에 전달합니다. 엔터프라이즈 B2B SaaS, 사내 AD FS·Microsoft Entra ID·Okta 연동에서 여전히 광범위하게 요구되지만, XML 정규화(Canonicalization)와 서명 검증이 복잡하고 모바일 앱이나 마이크로서비스 API 위임에는 적합하지 않습니다.
- **Forward Auth**는 Nginx의 `ngx_http_auth_request_module`, Traefik ForwardAuth, Envoy `ext_authz`처럼 리버스 프록시가 모든 요청을 가로채 인증 서비스에 하위 요청(Subrequest)으로 검증을 위임하는 패턴입니다. 인증을 통과하면 프록시가 `Remote-User`, `Remote-Groups`, `Remote-Email` 같은 HTTP 헤더를 주입해 업스트림 앱으로 넘깁니다. [Authelia와 Nginx Proxy Manager 기반 Forward Auth SSO 구축기](/posts/authelia-nginx-proxy-manager-sso-forward-auth/)처럼 자체 로그인 기능이 없거나 OIDC를 지원하지 않는 도구를 빠르게 보호할 때 강점이 큽니다.

| 비교 항목 | OIDC (OpenID Connect 1.0) | SAML 2.0 | Reverse Proxy Forward Auth |
| :--- | :--- | :--- | :--- |
| **인증 증명 형식** | JSON / JWT (`id_token`, `access_token`) | XML Assertion (서명·암호화) | 프록시가 주입하는 HTTP 헤더 (`Remote-User` 등) |
| **검증 주체** | 애플리케이션이 JWKS 공개키로 직접 검증 | 애플리케이션(SP)이 IdP X.509 인증서로 검증 | 리버스 프록시가 매 요청 인증 서버에 위임 |
| **앱 코드·설정 수정** | 필요 (OIDC 클라이언트 라이브러리/설정) | 필요 (SAML SP 라이브러리/메타데이터 교환) | 불필요 (또는 헤더 기반 로그인 설정만 추가) |
| **API 인가(Scope) 연동** | OAuth 2.0 Access Token으로 자연스럽게 확장 | 별도 API 인가 표준 없음 | 브라우저 세션 중심, 세밀한 API Scope 제어에 부적합 |
| **SPA·모바일 앱 적합성** | 높음 (PKCE + BFF 패턴 표준화) | 낮음 (브라우저 XML POST 바인딩 중심) | 낮음 (프록시 경유 브라우저 트래픽 전제) |
| **대표 적용 대상** | 신규 웹/모바일 서비스, 사내 API·마이크로서비스 | B2B 엔터프라이즈 SaaS, 레거시 사내 포털 | 자체 인증 없는 내부 관리 도구, 홈랩·셀프호스팅 앱 |

## 상황별 선택 기준과 쓰지 말아야 할 경우

세 방식 중 어느 하나가 절대적으로 우월하지는 않습니다. 신규 웹 서비스나 모바일·API 백엔드를 직접 개발한다면 **OIDC**를 기본값으로 두는 편이 구현 복잡도와 확장성 모두에서 유리합니다. 반면 B2B 고객사가 사내 Okta·Entra ID와 SAML 연동을 계약 조건으로 요구한다면 **SAML 2.0**을 지원해야 합니다. 코드 수정이 불가능한 내부 모니터링 대시보드나 구형 웹 도구 앞단에 빠르게 인증 벽을 세워야 한다면 **Forward Auth**가 가장 현실적인 선택입니다.

반대로, 각 방식을 **쓰지 말아야 하는 상황**을 먼저 걸러내면 설계 실수를 크게 줄일 수 있습니다.

- **Forward Auth를 쓰지 말아야 할 때**: 업스트림 애플리케이션이 리버스 프록시를 거치지 않고 내부 네트워크나 노출된 포트로 직접 접근될 여지가 있다면 사용하면 안 됩니다. Forward Auth는 암호화된 서명 토큰 대신 평문 HTTP 헤더를 신뢰하므로, 프록시를 우회할 수 있는 공격자가 `Remote-User: admin` 헤더를 위조하면 인증이 그대로 뚫립니다. 또한 요청마다 프록시에서 인증 서버로 검증 호출이 발생하므로(캐싱 미적용 시) 초당 요청량이 큰 고성능 API 게이트웨이나, 사용자 권한을 다운스트림 마이크로서비스로 위임해야 하는 구조에도 맞지 않습니다.
- **SAML 2.0을 쓰지 말아야 할 때**: B2B 고객사나 레거시 엔터프라이즈 IdP의 강제 요구사항이 없는 신규 프로젝트에서는 굳이 SAML을 선택할 이유가 없습니다. XML 파싱과 정규화 구현 실수는 XML Signature Wrapping 같은 치명적인 취약점으로 이어지기 쉽고, 서명 인증서 만료·교체 운영 부담도 JWKS 자동 갱신을 지원하는 OIDC보다 큽니다.
- **OIDC를 쓰지 말아야 할 때**: 소스 코드를 수정할 수 없고 OIDC 연동 플러그인도 없는 사내 레거시 앱에 억지로 커스텀 프록시 OIDC 어댑터를 개발하기보다 Forward Auth로 앞단을 보호하는 편이 안전합니다. 반대로 기업 고객의 표준 요구가 SAML 2.0으로 고정되어 있다면 OIDC만 고집할 수 없습니다.

## 운영 함정과 적용 전 체크리스트

> **주의 — 프로덕션에서 자주 발생하는 크로스 도메인 SSO 함정**
> 1. **Forward Auth 프록시 우회 및 헤더 미초기화**: 리버스 프록시가 외부 요청에 미리 실려 온 `Remote-User` 헤더를 덮어쓰거나 제거하지 않으면 권한 상승으로 이어집니다. 업스트림 컨테이너 포트는 반드시 호스트 외부에 바인딩하지 않고 내부 네트워크로 격리해야 합니다.
> 2. **서드파티 쿠키 차단과 Top-level 리다이렉트 구분**: 크로스 도메인 SSO 로그인 자체는 Top-level 리다이렉트(1st-party 컨텍스트)로 동작하므로 서드파티 쿠키 차단의 영향을 직접 받지 않습니다. 그러나 숨겨진 `<iframe>`을 이용해 백그라운드에서 세션을 확인하는 Silent Check나 OIDC Front-Channel Logout은 최신 브라우저의 서드파티 쿠키 차단 정책에 막힐 수 있습니다.
> 3. **로그인은 통합됐지만 로그아웃은 분리되는 현상**: `App 1`에서 로컬 세션만 지우면 IdP의 `KEYCLOAK_IDENTITY` 세션은 그대로 살아 있어 `App 2`나 재접속 시 자동으로 다시 로그인됩니다. 멀티 앱 환경에서는 RP-Initiated Logout과 Back-Channel Logout까지 함께 설계해야 합니다.
{: .prompt-warning }

실무에 크로스 도메인 SSO를 도입하기 전에 아래 항목을 먼저 점검해 두면 시행착오를 줄일 수 있습니다.

- [ ] **도메인 및 HTTPS 전제 확인**: IdP와 모든 클라이언트 앱이 HTTPS로 서비스되고 있으며, IdP 세션 쿠키(`Secure`, `HttpOnly`, `SameSite`)가 프로덕션 도메인에서 정상 전송되는가?
- [ ] **신뢰 경계에 맞는 방식 선택**: 앱이 직접 서명 토큰을 검증해야 하는가(OIDC/SAML), 아니면 프록시 격리 환경에서 헤더 주입으로 충분한가(Forward Auth)?
- [ ] **프록시 우회 차단 (Forward Auth 적용 시)**: 업스트림 서비스가 리버스 프록시 외 경로로 직접 접근되지 않도록 방화벽·네트워크 정책이 적용됐는가?
- [ ] **로그아웃 범위 합의**: 앱 단독 로그아웃만 필요한지, IdP와 연결된 모든 앱을 동시에 끊는 Single Logout(SLO)까지 필요한지 사전에 정의했는가?

### 참고 자료

{% linkpreview "https://openid.net/specs/openid-connect-core-1_0.html" %}

{% linkpreview "https://nginx.org/en/docs/http/ngx_http_auth_request_module.html" %}

{% linkpreview "https://www.keycloak.org/docs/latest/securing_apps/" %}
