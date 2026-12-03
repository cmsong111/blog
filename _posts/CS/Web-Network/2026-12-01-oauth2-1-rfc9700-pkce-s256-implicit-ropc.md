---
title: "RFC 9700과 OAuth 2.1의 PKCE S256 필수화와 Implicit·ROPC 폐기"
description: "RFC 9700과 OAuth 2.1 초안이 Implicit·ROPC를 폐기하고 PKCE S256을 필수화한 보안 근거와 Keycloak 26.8.2 검증 결과를 정리합니다."
date: 2026-12-01 09:00:00 +0900
tags: [oauth2, oidc, security, sso]
alt_url: /en/posts/oauth2-1-rfc9700-pkce-s256-implicit-ropc/
mermaid: true
---

> SPA나 모바일 앱에 OAuth 2.0을 연동할 때 구형 예제처럼 Implicit Flow나 ROPC를 선택하면 토큰 노출과 자격 증명 유출 경로가 열립니다. 확정 규격인 RFC 9700과 OAuth 2.1 초안이 PKCE `S256`과 정확한 `redirect_uri` 일치를 기본선으로 삼은 보안 근거를 정리하고, Keycloak 26.8.2에서 5가지 검증 케이스를 직접 확인한 결과를 공유합니다.

> 본 글의 표준 상태는 2026년 12월 기준입니다. **RFC 9700**, **RFC 7636**, **RFC 9207**은 확정된 IETF RFC이며, **OAuth 2.1**(`draft-ietf-oauth-v2-1-17`)은 아직 IETF Internet-Draft 단계입니다.
{: .prompt-info }

## RFC 9700과 OAuth 2.1 초안의 관계

OAuth 2.0(RFC 6749)이 2012년에 발표된 이후 브라우저 환경과 공격 기법이 크게 바뀌면서, IETF는 보안 권고를 여러 확장 RFC로 보완해 왔습니다. 실무에서 자주 언급되는 **RFC 9700**과 **OAuth 2.1**은 비슷한 보안 요구사항을 담고 있지만 문서의 법적·표준적 지위가 다릅니다.

| 문서 | 표준 지위 (2026-12 기준) | 핵심 역할 |
| :--- | :--- | :--- |
| **RFC 7636 (PKCE)** | 확정 RFC | Authorization Code 탈취를 막기 위한 `code_verifier` / `code_challenge` 확장 규격 |
| **RFC 9207 (Issuer ID)** | 확정 RFC | 인가 응답에 `iss` 파라미터를 포함해 Authorization Server Mix-Up 공격 방어 |
| **RFC 9700 (OAuth 2.0 Security BCP)** | **확정 RFC (BCP 240)** | 현행 OAuth 2.0 구현체가 즉시 따라야 하는 공식 보안 모범 사례 |
| **OAuth 2.1 (`draft-ietf-oauth-v2-1-17`)** | **IETF Internet-Draft** | RFC 6749·6750·7636·9700을 단일 문서로 통합 중인 차기 개정 초안 |

보안 아키텍처 문서나 내부 정책의 근거를 적을 때는 초안인 OAuth 2.1 단독보다 **확정 규격인 RFC 9700**을 기준으로 삼고, OAuth 2.1은 초안 개정 번호(`draft-ietf-oauth-v2-1-17`)와 함께 병기하는 편이 정확합니다. 두 문서가 공통으로 요구하는 핵심 변화는 네 가지로 요약됩니다.

1. **Implicit Grant(`response_type=token`) 제거**: 브라우저 URL 프래그먼트로 Access Token을 직접 반환하지 않습니다.
2. **ROPC(`grant_type=password`) 제거**: 클라이언트가 사용자 비밀번호를 직접 수집해 토큰 엔드포인트로 보내지 않습니다.
3. **모든 Authorization Code 클라이언트에 PKCE(`S256`) 적용**: Public Client뿐 아니라 Confidential Client까지 인가 코드 탈취·주입을 방어합니다.
4. **정확한 `redirect_uri` 일치 및 쿼리 토큰 금지**: 와일드카드·접두사 매칭을 막고 URL 쿼리에 Bearer 토큰을 싣지 않습니다.

## Implicit Flow와 ROPC가 폐기된 보안 근거

두 Grant Type은 편의를 위해 설계됐지만, 현재 브라우저 보안 모델과 다중 인증 환경에서는 구조적인 취약점을 피하기 어렵습니다.

### Implicit Flow: 프론트채널 토큰 노출과 토큰 주입

Implicit Flow는 백채널 토큰 교환을 생략하고 `https://app.example.test/callback#access_token=...` 형태로 Access Token을 리다이렉트 URL 프래그먼트에 실어 보냅니다. 과거 CORS 지원이 불완전하던 시절 SPA를 위해 도입됐지만 다음 문제가 남습니다.

- **URL을 통한 토큰 유출**: 브라우저 방문 기록, 프록시나 디버깅 확장 프로그램, 잘못 구성된 오픈 리다이렉터(Open Redirector)를 통해 프래그먼트 값이 그대로 노출될 수 있습니다.
- **토큰 주입(Access Token Injection) 방어 불가**: 인가 요청과 토큰 수신을 묶어 주는 암호학적 검증이 없어, 공격자가 다른 경로로 얻은 Access Token을 클라이언트의 콜백 URL에 끼워 넣어도 정상 응답과 구분하기 어렵습니다.
- **Refresh Token 발급 불가**: 프론트채널에서 장기 토큰을 안전하게 전달할 방법이 없어 세션 갱신 구조가 취약해집니다.

현재는 모든 주요 브라우저가 CORS를 지원하므로 SPA도 Authorization Code + PKCE(`S256`)로 토큰 엔드포인트를 호출하거나, 더 높은 격리가 필요하면 서버 측 세션만 브라우저에 두는 BFF(Backend for Frontend) 패턴으로 전환할 수 있습니다.

### ROPC: 자격 증명 위임 원칙 훼손과 MFA 단절

ROPC(Resource Owner Password Credentials)는 클라이언트 앱이 로그인 폼에서 아이디와 비밀번호를 직접 받아 `grant_type=password`로 토큰 엔드포인트에 전달하는 방식입니다.

- **비밀번호 노출 면적 확대**: OAuth의 본래 목적은 클라이언트에 비밀번호를 넘기지 않고 권한만 위임하는 것입니다. ROPC는 모든 클라이언트가 사용자 비밀번호를 메모리·로그·네트워크 계층에서 직접 다루게 만듭니다.
- **현대 인증 수단과 양립 불가**: TOTP·WebAuthn/Passkey 같은 MFA, 외부 IdP 연동(SSO), 비밀번호 없는 로그인, 위험 기반 추가 인증은 인가 서버의 브라우저 상호작용 화면이 필요합니다. ROPC는 단일 HTTP POST로 끝나므로 이런 흐름을 붙일 수 없습니다.

## PKCE S256 동작 원리와 plain 제거 이유

PKCE(Proof Key for Code Exchange, RFC 7636)는 원래 모바일 네이티브 앱의 커스텀 URI 스킴 가로채기(Authorization Code Interception)를 막기 위해 만들어졌습니다. RFC 9700과 OAuth 2.1은 이를 SPA와 서버 측 Confidential Client까지 확장해 **인가 요청을 시작한 클라이언트 인스턴스만 발급된 `code`를 토큰으로 교환할 수 있도록** 묶습니다.

```mermaid
sequenceDiagram
    participant Client as 클라이언트
    participant Browser as 브라우저
    participant IdP as 인가 서버(IdP)

    Client->>Client: 난수 verifier 생성
    Client->>Client: challenge = S256(verifier)
    Client->>Browser: /auth (challenge, S256)
    Browser->>IdP: 사용자 인증
    IdP->>IdP: code와 challenge 바인딩
    IdP-->>Browser: 302 code + iss
    Browser->>Client: 인가 코드 전달
    Client->>IdP: /token (code + verifier)
    IdP->>IdP: S256(verifier) 대조
    IdP-->>Client: 200 OK (토큰 3종)
```

동작의 핵심은 **프론트채널에는 해시(`code_challenge`)만, 백채널에는 원문(`code_verifier`)을 보내는 분리**입니다.

1. 클라이언트가 매 인증 요청마다 43~128자 길이의 고엔트로피 난수 문자열 `code_verifier`를 생성합니다.
2. `code_verifier`에 SHA-256 해시를 적용하고 패딩(`=`) 없는 Base64URL로 인코딩해 `code_challenge`를 만듭니다.
3. 브라우저 리다이렉트(`/auth`)에는 `code_challenge`와 `code_challenge_method=S256`만 보냅니다. 인가 서버는 발급한 `code`와 `code_challenge`를 묶어 저장합니다.
4. 콜백으로 `code`를 받은 클라이언트는 `/token` 요청 시 원래의 `code_verifier`를 함께 제출합니다. 인가 서버는 받은 `code_verifier`를 다시 SHA-256으로 해싱해 저장된 `code_challenge`와 비교합니다.

공격자가 브라우저 리다이렉트 경로에서 `code`와 `code_challenge`를 모두 훔치더라도 SHA-256의 일방향성 때문에 `code_verifier`를 역산할 수 없으므로 토큰 교환이 실패합니다.

### 왜 `plain` 방식은 제거됐는가

RFC 7636 초기에는 SHA-256 연산이 어려운 환경을 대비해 `code_challenge = code_verifier` 그대로 보내는 `plain` 방식을 예외적으로 허용했습니다. 하지만 공격자가 인가 요청 URL 자체를 관찰할 수 있는 환경(악성 프록시, 로컬 로그, 브라우저 확장)에서는 `plain` 값이 곧바로 `code_verifier`로 노출되어 보호 효과가 사라집니다. 이 때문에 RFC 9700은 `S256` 사용을 강력히 요구하고, OAuth 2.1 초안은 `plain` 옵션을 아예 제거했습니다.

## Grant Type 선택 기준과 PKCE의 적용 한계

실무에서 인증·인가 흐름을 고를 때는 클라이언트 유형과 사용자 개입 여부에 따라 아래 표를 기준으로 결정합니다.

| 시나리오 | 권장 Grant Type | PKCE (`S256`) | 비고 |
| :--- | :--- | :---: | :--- |
| **웹 앱 (서버 측 Confidential Client)** | Authorization Code | 필수 권장 | `client_secret`/`private_key_jwt`와 병행해 코드 주입 방지 |
| **SPA / 모바일·데스크톱 앱 (Public Client)** | Authorization Code | **필수** | SPA는 고보안 환경에서 BFF 패턴 검토 |
| **서버 간 통신 (M2M / 배치 / 마이크로서비스)** | Client Credentials | 해당 없음 | 사용자 개입·인가 코드가 없는 백채널 직접 발급 |
| **입력 제한 기기 (스마트 TV / CLI)** | Device Authorization (RFC 8628) | 해당 없음 | 별도 기기 브라우저에서 사용자 인증 완료 |
| **레거시 Implicit / ROPC** | **사용 금지** | — | RFC 9700·OAuth 2.1에서 폐기, Authorization Code + PKCE로 이전 |

### PKCE를 쓰더라도 해결되지 않는 영역

PKCE는 인가 코드 교환 구간의 탈취와 주입을 막는 장치이지, OAuth 보안 전체를 대신하지 않습니다. 다음 세 가지 한계는 별도 대책이 필요합니다.

- **클라이언트 인증을 대체하지 못함**: PKCE는 "인가 요청을 보낸 주체와 토큰 요청을 보낸 주체가 같다"는 사실만 증명합니다. Confidential Client가 자신의 신원을 증명하려면 `client_secret`, `private_key_jwt`, 또는 mTLS 같은 클라이언트 인증 수단을 함께 써야 합니다.
- **발급 이후 브라우저 내 토큰 탈취(XSS)는 막지 못함**: PKCE로 안전하게 Access Token을 발급받더라도 브라우저의 `localStorage`나 메모리에서 XSS로 토큰이 탈취되면 공격자가 그대로 API를 호출할 수 있습니다. Public Client의 Refresh Token은 RFC 9700 기준에 따라 Sender-Constrained Token(DPoP/mTLS)이나 재사용 감지가 붙은 Rotation(RTR)이 필요합니다.
- **토큰 역할 검증은 별도 책임**: Authorization Code + PKCE로 토큰을 정상 발급받은 뒤에도, 클라이언트는 ID Token의 서명과 `iss`·`aud`·`nonce` 클레임을 직접 검증해야 합니다. Access Token과 ID Token의 역할 경계는 [OAuth 2.0과 OIDC의 토큰 역할 구분 글](/posts/oauth2-vs-oidc-access-id-refresh-token/)에서 다뤘습니다.

## Keycloak 26.8.2에서 PKCE S256과 redirect_uri 검증 실측

표준 규격이 실제 IdP에서 어떻게 거부 응답을 내는지 확인하기 위해 로컬 Docker 환경에 `quay.io/keycloak/keycloak:26.8.2`를 로컬 자체 서명 HTTPS(`https://127.0.0.1:18443`)로 기동해 검증했습니다. `--import-realm`으로 주입한 `demo-realm-realm.json`의 `app1-client` 설정 발췌는 다음과 같습니다.

```json
{
  "clientId": "app1-client",
  "publicClient": true,
  "protocol": "openid-connect",
  "standardFlowEnabled": true,
  "implicitFlowEnabled": false,
  "directAccessGrantsEnabled": false,
  "redirectUris": ["http://app1.example.test/callback"],
  "attributes": { "pkce.code.challenge.method": "S256" }
}
```

> Keycloak 26.8.2의 `--import-realm`은 파일명이 `<realm>-realm.json`(예: `demo-realm-realm.json`) 형식과 일치해야 합니다. 또한 Realm 기본값만으로는 PKCE가 강제되지 않으므로 위처럼 클라이언트의 `pkce.code.challenge.method`를 `S256`으로 지정하거나 Realm Client Policy로 일괄 강제해야 합니다.
{: .prompt-info }

### 5가지 검증 케이스 실측 결과

`app1-client`를 대상으로 누락·`plain`·`redirect_uri` 불일치·오입력 `code_verifier`·정상 요청 5가지를 실제 HTTPS 요청으로 실행한 결과는 다음과 같습니다.

| 케이스 | 요청 조건 | HTTP 상태 | 실제 응답 / 오류 설명 |
| :--- | :--- | :---: | :--- |
| **1. `code_challenge` 누락** | `/auth`에 PKCE 파라미터 생략 | `302 Found` | `error=invalid_request`<br>`Missing parameter: code_challenge_method` |
| **2. `plain` 방식 전달** | `/auth`에 `code_challenge_method=plain` | `302 Found` | `error=invalid_request`<br>`Invalid parameter: code challenge method is not matching the configured one` |
| **3. 미등록 `redirect_uri`** | `/auth`에 `/callback/extra` 전달 | `400 Bad Request` | 리다이렉트 없이 즉시 차단 (`Location` 없음)<br>`Invalid parameter: redirect_uri` |
| **4. 잘못된 `code_verifier`** | 정상 `S256` 코드에 다른 verifier로 `/token` 호출 | `400 Bad Request` | `{"error": "invalid_grant", "error_description": "PKCE verification failed: Code mismatch"}` |
| **5. 정상 `code_verifier`** | `S256` 해시와 일치하는 verifier로 `/token` 호출 | `200 OK` | `token_type: "Bearer"`, `expires_in: 300`, `access_token`·`id_token`·`refresh_token` 발급 |

실제 `curl`로 케이스 1과 2를 재현하면 다음과 같은 응답 헤더가 돌아옵니다.

```bash
# 1) code_challenge 누락 요청 (로컬 자체 서명 TLS 인증서 경로로 치환)
curl -sS -D - -o /dev/null --cacert /path/to/local-ca-cert.pem \
  "https://127.0.0.1:18443/realms/demo-realm/protocol/openid-connect/auth?client_id=app1-client&response_type=code&scope=openid&redirect_uri=http%3A%2F%2Fapp1.example.test%2Fcallback&state=s1" \
  | grep -iE "^(HTTP/|location:)"

# 실제 출력:
# HTTP/2 302
# location: http://app1.example.test/callback?error=invalid_request&error_description=Missing+parameter%3A+code_challenge_method&state=s1&iss=https%3A%2F%2F127.0.0.1%3A18443%2Frealms%2Fdemo-realm

# 2) code_challenge_method=plain 요청
curl -sS -D - -o /dev/null --cacert /path/to/local-ca-cert.pem \
  "https://127.0.0.1:18443/realms/demo-realm/protocol/openid-connect/auth?client_id=app1-client&response_type=code&scope=openid&redirect_uri=http%3A%2F%2Fapp1.example.test%2Fcallback&state=s2&code_challenge=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa&code_challenge_method=plain" \
  | grep -iE "^(HTTP/|location:)"

# 실제 출력:
# HTTP/2 302
# location: http://app1.example.test/callback?error=invalid_request&error_description=Invalid+parameter%3A+code+challenge+method+is+not+matching+the+configured+one&state=s2&iss=https%3A%2F%2F127.0.0.1%3A18443%2Frealms%2Fdemo-realm
```

여기서 두 가지 보안 동작을 눈여겨볼 필요가 있습니다.

- **`redirect_uri` 불일치 시 절대 리다이렉트하지 않음(케이스 3)**: `code_challenge` 오류는 등록된 안전한 `redirect_uri`로 `302` 오류를 돌려주지만, `redirect_uri` 자체가 미등록 경로(`/callback/extra`)이면 IdP가 오픈 리다이렉터로 악용되지 않도록 `400 Bad Request`로 그 자리에서 중단합니다.
- **RFC 9207 `iss` 파라미터 자동 포함**: 케이스 1·2의 `location` 끝에 `iss=https%3A%2F%2F127.0.0.1%3A18443%2Frealms%2Fdemo-realm`이 자동으로 붙습니다. 여러 IdP를 연동하는 클라이언트가 응답의 `iss`를 요청 대상 발급자와 대조하면 Authorization Server Mix-Up 공격을 차단할 수 있으며, Keycloak 26.8.2는 이 동작을 기본으로 제공합니다.

실제 웹 애플리케이션에서 PHP 클라이언트가 PKCE `S256`과 `state`·`nonce`·JWKS 검증을 조합해 Keycloak 26.8.2와 연동하는 전체 구현 예시는 [그누보드5 Keycloak OIDC SSO 플러그인 구축기](/posts/gnuboard5-oidc-sso-login-keycloak/)에서 확인할 수 있습니다.

## 운영 함정과 적용 체크리스트

> **운영 주의**: IdP가 PKCE `S256`을 지원하더라도 클라이언트 설정에서 강제하지 않으면 공격자가 `code_challenge`를 뺀 요청으로 PKCE를 우회(Downgrade)할 수 있습니다. 또한 `redirectUris`에 `https://app.example.com/*` 같은 와일드카드를 남겨 두면 오픈 리다이렉터를 통한 인가 코드 유출 경로가 다시 열립니다.
{: .prompt-warning }

신규 서비스에 OAuth 2.0/OIDC를 붙이거나 기존 클라이언트를 점검할 때는 아래 5가지를 확인하는 편이 안전합니다.

- [ ] **구형 Grant 비활성화**: IdP 클라이언트 설정에서 Implicit Flow(`implicitFlowEnabled`)와 ROPC(`directAccessGrantsEnabled`)가 꺼져 있는지 확인합니다.
- [ ] **PKCE `S256` 서버 측 강제**: 클라이언트 코드에서만 보내지 말고, IdP 측에서 `S256` 누락과 `plain` 요청을 실제로 거부하는지 `curl`로 검증합니다.
- [ ] **정확한 `redirect_uri` 등록**: 경로 와일드카드(`*`)를 제거하고 프로덕션 콜백 URL을 정확히 일치하게 등록합니다.
- [ ] **`iss` 및 `state` 검증**: 다중 IdP를 지원하는 클라이언트는 RFC 9207 `iss` 파라미터와 `state`를 콜백에서 대조합니다.
- [ ] **Refresh Token 보호**: Public Client가 Refresh Token을 사용한다면 Rotation(재사용 감지 포함) 또는 DPoP/BFF 전환 여부를 함께 설계합니다.

### 참고 자료

{% linkpreview "https://datatracker.ietf.org/doc/html/rfc9700" %}

{% linkpreview "https://datatracker.ietf.org/doc/draft-ietf-oauth-v2-1/" %}

{% linkpreview "https://datatracker.ietf.org/doc/html/rfc7636" %}

{% linkpreview "https://datatracker.ietf.org/doc/html/rfc9207" %}
