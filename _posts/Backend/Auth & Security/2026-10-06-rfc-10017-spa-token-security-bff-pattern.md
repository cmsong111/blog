---
title: "RFC 10017 기준 SPA 토큰 보안과 BFF 패턴 트레이드오프"
description: "IETF RFC 10017(BCP 212)을 기준으로 SPA 브라우저 토큰 저장소의 XSS 한계와 BFF·Token-Mediating Backend 선택 기준을 정리하고 Keycloak 26.8.2로 검증합니다."
date: 2026-10-06 09:00:00 +0900
tags: [oauth2, oidc, security, architecture, frontend]
alt_url: /en/posts/rfc-10017-spa-token-security-bff-pattern/
mermaid: true
---

> 브라우저 JavaScript가 접근할 수 있는 저장소는 XSS 앞에서 Access Token과 Refresh Token 탈취를 근본적으로 막지 못합니다. 이 글에서는 2026년 8월 발행된 IETF **RFC 10017(BCP 212)**을 기준으로 세 가지 SPA 인증 아키텍처의 트레이드오프를 비교하고, Keycloak 26.8.2와 최소 BFF 구성으로 5개 보안 시나리오를 검증한 결과를 정리합니다.

> 본 문서는 **IETF RFC 10017 / BCP 212 (2026년 8월)** 원문과 **Keycloak `26.8.2`**, Python `3.14` 로컬 검증 환경을 기준으로 작성되었습니다.
{: .prompt-info }

## 브라우저 토큰 저장소가 XSS 앞에서 무력한 이유

SPA(Single Page Application)에 OAuth 2.0과 OIDC를 연동할 때 가장 먼저 고민하는 지점은 토큰 저장 위치입니다. 실무에서는 `localStorage`가 위험하니 `sessionStorage`나 메모리 클로저, Web Worker로 옮기면 안전할 것이라 기대하는 경우가 많습니다.

하지만 IETF **RFC 10017(OAuth 2.0 for Browser-Based Applications)** Section 8은 브라우저 내부 저장소를 어떻게 바꾸더라도 동일 출처(Same-Origin)에서 실행되는 악성 JavaScript(XSS 또는 오염된 서드파티 패키지)를 막을 수 없다고 명시합니다.

| 저장 위치 | 새로고침 유지 | XSS 발생 시 위험 범위 | 실무 한계 |
| :--- | :---: | :--- | :--- |
| `localStorage` | 유지 | `window.localStorage`로 토큰 직접 탈취·외부 유출 | 모든 탭과 스크립트가 공유하며 만료 관리 불가 |
| `sessionStorage` | 탭 내 유지 | 동일 탭에서 실행된 스크립트가 즉시 조회·유출 | 탭 간 세션 공유 불가, XSS 방어 효과 없음 |
| JS 메모리 (클로저) | 초기화 | `fetch`/`XMLHttpRequest` 후킹으로 헤더 가로채기 또는 대리 호출 | 새로고침마다 재인증 필요, 대리 요청 차단 불가 |
| Web Worker | 초기화 | 공격 스크립트가 `postMessage`로 API 대리 호출 요청 가능 | 토큰 문자열 은닉은 가능하나 권한 악용 차단 불가 |
| Service Worker | 유지 | 악성 스크립트가 정상 출처 요청을 보내면 SW가 자동으로 Bearer 첨부 | 요청 인터셉트 구조 자체가 대리 호출에 악용됨 |

여기에 브라우저 자체가 **Public Client**라는 구조적 제약이 겹칩니다. 클라이언트 시크릿을 안전하게 보관할 수 없으므로, [OAuth 2.1과 RFC 9700 기준 PKCE(S256) 필수화 글](/posts/oauth2-1-rfc9700-pkce-s256-implicit-ropc/)에서 정리했듯 Authorization Code + PKCE(`S256`)를 적용하고 [Refresh Token Rotation(RTR)](/posts/jwt-refresh-token-rotation-race-condition/)으로 탈취를 사후 감지하는 보완책이 필요합니다. 그러나 이 장치들도 브라우저에서 실행 중인 스크립트가 유효한 토큰을 가로채거나 API를 대신 호출하는 문제 자체를 없애지는 못합니다.

## RFC 10017의 세 가지 SPA 아키텍처 패턴과 선택 기준

RFC 10017 Section 6은 브라우저 기반 애플리케이션의 OAuth 2.0 아키텍처를 보안 수준이 높은 순서대로 세 가지 패턴으로 분류합니다. 핵심 기준은 **토큰을 브라우저 밖으로 얼마나 격리하는가**입니다.

```mermaid
flowchart TD
    B["브라우저 SPA"] -->|"HttpOnly 쿠키"| BFF["BFF 서버<br/>(기밀 클라이언트)"]
    BFF -->|"Code + PKCE"| IDP["Keycloak 26.8.2<br/>(인가 서버)"]
    BFF -->|"Bearer 토큰 주입"| API["Resource API<br/>(JWKS·aud 검증)"]
    BFF -.->|"세션·토큰 저장"| STORE["서버 세션 저장소<br/>(운영: Redis)"]
```

1. **Backend for Frontend (BFF, Section 6.1)**: 서버 측 BFF가 **Confidential Client**로 동작해 Authorization Code + PKCE로 토큰을 발급받고 서버 세션 저장소에만 보관합니다. 브라우저는 `HttpOnly` 세션 쿠키로만 BFF와 통신하고, API 요청은 BFF가 프록시하면서 `Authorization: Bearer` 헤더를 주입합니다.
2. **Token-Mediating Backend (Section 6.2)**: 백엔드가 Confidential Client로서 토큰 교환과 **Refresh Token** 보관을 맡되, 짧은 수명의 **Access Token**만 브라우저에 내려주어 SPA가 Resource Server를 직접 호출하는 절충안입니다.
3. **Browser-Based OAuth 2.0 Client (Section 6.3)**: 별도 백엔드 없이 브라우저가 Public Client로 인가 흐름과 토큰 보관을 모두 처리합니다.

| 비교 항목 | Backend for Frontend (BFF) | Token-Mediating Backend | Browser-Based OAuth 2.0 Client |
| :--- | :--- | :--- | :--- |
| OAuth 클라이언트 유형 | Confidential Client | Confidential Client | Public Client |
| 브라우저 노출 자산 | 불투명 세션 쿠키(`HttpOnly`) | 짧은 수명 Access Token | Access Token (+ Refresh Token) |
| XSS 시 토큰 유출 | **토큰 문자열 유출 불가** (대리 호출만 가능) | Access Token 유출 가능 (Refresh Token 격리) | Access/Refresh Token 모두 노출 |
| CSRF 방어 필요 | **필수** (쿠키 기반 인증) | 로그인·토큰 재발급 엔드포인트에 필요 | Bearer 헤더 사용 시 낮음 |
| 인프라·지연 비용 | API 트래픽 프록시 홉 + 공유 세션 저장소 필요 | 토큰 발급 경로만 백엔드 경유 (API 직접 호출) | 정적 호스팅만으로 운영 가능 |
| 적합한 상황 | 금융·사내 관리 콘솔·민감 데이터 SPA | 대용량 API 직접 호출이 필요한 고트래픽 SPA | 정적 호스팅 전용 공개 앱·낮은 보안 등급 |

### BFF를 도입하지 말아야 할 경우

RFC 10017에서 BFF가 가장 높은 보안 수준을 제공한다고 해서 모든 SPA에 무조건 BFF를 붙여야 하는 것은 아닙니다. 다음 조건에 해당한다면 Token-Mediating Backend나 Browser-Based OAuth 2.0 Client가 더 현실적인 선택입니다.

- **순수 정적 호스팅 환경**: GitHub Pages, S3 + CloudFront처럼 서버 런타임 없이 CDN만으로 배포하는 구조에 BFF를 넣으면 서버·세션 저장소·가용성 관리 비용이 새로 생깁니다.
- **대용량 스트리밍·멀티 API 직접 호출**: 브라우저가 여러 도메인의 API나 파일 업로드 엔드포인트를 직접 호출해야 한다면 모든 트래픽을 BFF로 프록시할 때 대역폭과 지연 시간 부담이 커집니다. 이때는 Refresh Token만 백엔드에 두는 Token-Mediating Backend가 균형점이 됩니다.
- **운영 인력과 위험도 불균형**: 다루는 데이터의 민감도가 낮고 백엔드 세션 인프라(Redis 등)를 상시 운영할 여력이 없다면, 짧은 Access Token 수명과 엄격한 CSP를 적용한 Public Client + PKCE 구성이 유지보수 측면에서 낫습니다.

## BFF의 쿠키 보안과 CSRF 방어 요건

BFF는 브라우저에서 토큰을 제거하는 대신 **세션 쿠키**로 인증 경계를 옮깁니다. 따라서 쿠키 설정이 허술하거나 CSRF 방어가 빠지면 BFF의 보안 이점이 크게 줄어듭니다.

RFC 10017 Section 6.1.3은 BFF 구현이 지켜야 할 요구사항을 명확히 규정합니다. 우선 BFF는 반드시 **Confidential Client**로 동작해야 하며(MUST), RFC 9700 Section 2.1.1 기준의 Authorization Code Grant를 사용해야 합니다(MUST). 쿠키와 CSRF에는 아래 기준이 적용됩니다.

| 항목 (RFC 10017) | 권장 수준 | 운영 HTTPS 설정 기준 | 방어 대상 |
| :--- | :---: | :--- | :--- |
| `Secure` (6.1.3.2) | **MUST** | HTTPS 연결에서만 쿠키 전송 | 평문 네트워크 쿠키 탈취 |
| `HttpOnly` (6.1.3.2) | **MUST** | `document.cookie` 접근 차단 | XSS를 통한 세션 쿠키 추출 |
| `SameSite` (6.1.3.2) | **SHOULD** | `Strict` 권장 (크로스 사이트 톱레벨 리다이렉트 호환 필요 시 `Lax`) | 크로스 사이트 요청 자동 쿠키 첨부 |
| `Path=/` · `Domain` 생략 | **SHOULD** | 발행 호스트로 범위 고정 (`Domain` 미지정) | 형제 서브도메인 간 쿠키 공유·주입 |
| `__Host-` / `__Host-Http-` 접두사 | **SHOULD** | `Secure`, `Path=/`, `Domain` 생략을 브라우저가 강제 검증 | 서브도메인 쿠키 덮어쓰기(Cookie Tossing) |
| CSRF 방어 (6.1.3.3) | **MUST** | 상태 변경 요청에 커스텀 헤더(`X-CSRF: 1`) 또는 Anti-CSRF 토큰 검증 + 엄격한 CORS | 동일 eTLD+1 서브도메인 및 크로스 사이트 위조 요청 |

여기서 자주 놓치는 지점이 `SameSite`의 한계입니다. `app.example.com`과 `legacy.example.com`은 서로 다른 출처(Origin)이지만 같은 사이트(Same-Site, 동일 eTLD+1)로 취급됩니다. 따라서 `SameSite=Strict`나 `Lax`만으로는 형제 서브도메인에서 넘어오는 위조 요청을 막지 못합니다. 상태 변경 요청(`POST`, `PUT`, `DELETE`)에 커스텀 헤더를 요구하면 브라우저가 CORS Preflight를 강제하게 되어 단순 폼 제출이나 교차 출처 위조 요청을 차단할 수 있습니다.

> 아래 로컬 재현 예제는 `http://localhost` 평문 HTTP 환경에서 실행하므로 `Secure` 속성과 `__Host-` 접두사를 생략하고 `SameSite=Lax`를 사용했습니다. 실제 운영 HTTPS 환경에서는 반드시 `__Host-bff_session=<id>; Secure; HttpOnly; SameSite=Strict; Path=/` 형태를 적용해야 합니다.
{: .prompt-warning }

## Keycloak 26.8.2와 최소 BFF로 5개 시나리오 검증

이론을 실제 HTTP 흐름으로 확인하기 위해 Docker 기반 **Keycloak `26.8.2`**(`localhost:18580`), Python 경량 BFF 서버(`localhost:18581`), Resource API(`localhost:18582`) 세 프로세스를 띄워 5개 시나리오를 검증했습니다. Keycloak 26 초기 기동과 Realm·Audience 매퍼 구조는 [Keycloak 26 Docker 실행 및 OIDC 토큰 설정 글](/posts/keycloak-26-docker-oidc-token-production-guide/)과 동일한 구성을 사용했습니다.

### 1) Keycloak Confidential Client와 Audience 매퍼

`demo-realm`에 등록한 `bff-client`는 `publicClient: false`로 설정하고 PKCE `S256`과 `demo-api` Audience 매퍼를 적용했습니다.

```json
{
  "clientId": "bff-client",
  "publicClient": false,
  "clientAuthenticatorType": "client-secret",
  "secret": "<BFF_CLIENT_SECRET>",
  "standardFlowEnabled": true,
  "implicitFlowEnabled": false,
  "directAccessGrantsEnabled": false,
  "redirectUris": ["http://localhost:18581/auth/callback"],
  "attributes": {
    "pkce.code.challenge.method": "S256"
  },
  "protocolMappers": [
    {
      "name": "demo-api-audience",
      "protocol": "openid-connect",
      "protocolMapper": "oidc-audience-mapper",
      "config": {
        "included.custom.audience": "demo-api",
        "id.token.claim": "false",
        "access.token.claim": "true"
      }
    }
  ]
}
```

### 2) BFF 세션 격리·CSRF 검증과 Resource API JWKS 검증

BFF 서버(`bff_server.py`)는 `/auth/callback`에서 교환한 토큰을 서버 메모리 세션에만 저장하고, 브라우저에는 32바이트 랜덤 불투명 세션 ID만 쿠키로 내려줍니다. `POST /api/orders` 요청은 `X-CSRF: 1` 헤더가 있을 때만 서버 세션의 `access_token`을 `Authorization: Bearer`로 주입해 Resource API로 프록시합니다.

```python
# bff_server.py (핵심 핸들러 발췌, Python 3.14 + requests)
session_id = secrets.token_urlsafe(32)
SESSIONS[session_id] = {
    "access_token": tokens["access_token"],
    "refresh_token": tokens.get("refresh_token"),
    "id_token": tokens["id_token"],
    "sub": id_claims.get("sub"),
    "preferred_username": id_claims.get("preferred_username"),
}
# 운영 HTTPS: "__Host-bff_session=<sid>; Secure; HttpOnly; SameSite=Strict; Path=/"
cookie_header = f"bff_session={session_id}; HttpOnly; SameSite=Lax; Path=/"

# POST /api/orders: CSRF 커스텀 헤더 검증 후 Bearer 토큰 주입
if self.headers.get("X-CSRF") != "1":
    self._send_json(403, {"error": "csrf_header_required"})
    return
upstream = requests.post(
    f"{RESOURCE_API_URL}/orders",
    data=raw,
    headers={"Authorization": f"Bearer {sess['access_token']}", "Content-Type": "application/json"},
    timeout=10,
)
```

Resource API(`resource_api.py`)는 쿠키를 전혀 해석하지 않고 `Authorization: Bearer` 헤더만 받아 Keycloak JWKS 엔드포인트의 공개키로 `RS256` 서명과 `aud="demo-api"`, `iss` 클레임을 검증합니다.

```python
# resource_api.py (PyJWT + cryptography)
jwk_client = PyJWKClient(f"{KEYCLOAK_ISSUER}/protocol/openid-connect/certs")

def verify_bearer(auth_header: str) -> dict:
    token = auth_header[len("Bearer "):].strip()
    signing_key = jwk_client.get_signing_key_from_jwt(token)
    return jwt.decode(
        token,
        signing_key.key,
        algorithms=["RS256"],
        audience="demo-api",
        issuer=KEYCLOAK_ISSUER,
    )
```

### 3) 5개 시나리오 실측 결과

실제 Keycloak `26.8.2` 컨테이너(`start-dev --import-realm`)와 두 Python 서버를 띄운 뒤 검증 스크립트로 5개 시나리오를 순서대로 호출한 결과입니다(세션 ID 등 민감 값은 마스킹했습니다).

```text
=== [Scenario 1] BFF Login (Authorization Code + PKCE S256 + Confidential Client) ===
BFF /auth/callback status=200, body={"authenticated": true, "user": "alice"}
BFF /auth/callback Set-Cookie=bff_session=UbJk4_...<masked:43chars>; HttpOnly; SameSite=Lax; Path=/
PASS Scenario 1: HttpOnly=True, SameSite=Lax, no JWT/tokens in BFF cookie or response.

=== [Scenario 2] Browser -> BFF GET /api/orders (Cookie only, server injects Bearer) ===
BFF GET /api/orders status=200, body={"owner": "44cdd5f2-deae-472f-b6e3-590323fa1fea", "preferred_username": "alice", "aud": "demo-api", "orders": [...]}
PASS Scenario 2: Resource API verified RS256 JWKS + aud='demo-api'; browser received data without seeing any JWT.

=== [Scenario 3] Browser -> Resource API (18582) direct call (Cookie only, no Bearer) ===
Direct Resource API GET /orders status=401, body={"error": "missing_bearer_token"}

=== [Scenario 4] CSRF Defense on POST /api/orders ===
POST /api/orders (no X-CSRF header) status=403, body={"error": "csrf_header_required"}
POST /api/orders (with X-CSRF: 1)   status=200, body={"created": true, "order_id": "ORD-103", "owner": "44cdd5f2-deae-472f-b6e3-590323fa1fea", "preferred_username": "alice", "item": "Monitor"}

=== [Scenario 5] BFF Logout (POST /auth/logout) + Replay Old Cookie ===
POST /auth/logout status=200, Set-Cookie=bff_session=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0
Replay GET /api/orders with old bff_session cookie status=401, body={"error": "unauthenticated"}
```

다섯 가지 확인 결과는 분명합니다. 로그인 직후 브라우저 응답과 `Set-Cookie` 헤더 어디에도 JWT(`eyJ...`)나 토큰 문자열이 남지 않았고, 쿠키만으로 Resource API를 직접 호출하면 `401`로 거부됐습니다. 상태 변경 요청은 커스텀 헤더가 없으면 `403`으로 차단됐으며, 로그아웃 시 서버 세션을 삭제하고 `Max-Age=0`을 내려주면 이전 쿠키를 재전송해도 즉시 `401`로 막혔습니다.

> 이 검증은 단일 프로세스 메모리 `dict` 세션과 `requests.Session` 클라이언트로 수행했습니다. Keycloak 26.8.2는 로그인 플로우 쿠키에 `Secure; SameSite=None`을 설정하는데, 최신 브라우저는 `http://localhost`를 보안 컨텍스트로 취급하지만 Python `requests`는 평문 HTTP에서 `Secure` 쿠키를 자동 전송하지 않으므로 테스트 스크립트에서 `localhost` 도메인 쿠키의 `secure` 플래그만 해제해 브라우저 동작을 모사했습니다.
{: .prompt-info }

## 운영 전환 시 주의사항과 체크리스트

로컬 최소 데모에서 운영 환경으로 넘어갈 때는 세 가지 운영 함정을 반드시 함께 설계해야 합니다.

1. **BFF는 XSS 자체를 없애지 못합니다**: BFF는 토큰 문자열 탈취와 브라우저 종료 후 장기 악용을 막아 주지만, XSS가 실행 중인 탭에서 악성 스크립트가 BFF 엔드포인트(`/api/orders` 등)를 대신 호출하는 것까지 차단하지는 못합니다. Content-Security-Policy(CSP), 출력 이스케이프, 의존성 공급망 점검이 여전히 필수입니다.
2. **멀티 인스턴스 세션과 토큰 갱신 동시성**: BFF 인스턴스가 2대 이상으로 늘어나면 로컬 메모리 대신 Redis 같은 공유 세션 저장소가 필요합니다. 또한 Access Token 만료 직전에 여러 탭이 동시에 BFF를 호출하면 서버 측 Refresh Token 갱신 경합이 발생하므로, 세션 단위 분산 락이나 single-flight 패턴으로 갱신 요청을 하나로 묶어야 합니다.
3. **BFF 로그아웃과 IdP 세션 종료 분리**: `POST /auth/logout`으로 BFF 세션만 지우면 Keycloak의 SSO 세션(`KEYCLOAK_SESSION`)은 브라우저에 남아 다음 로그인 시 비밀번호 없이 다시 들어올 수 있습니다. 완전한 로그아웃이 필요하면 OIDC RP-Initiated Logout 또는 Back-Channel Logout을 함께 연결해야 합니다.

실무에 BFF를 적용하기 전 아래 항목을 점검하면 대부분의 초기 실수를 줄일 수 있습니다.

- [ ] BFF가 Confidential Client(`client_secret` 또는 `private_key_jwt`) + PKCE `S256`으로 IdP와 통신하는가?
- [ ] 운영 세션 쿠키에 `Secure`, `HttpOnly`, `SameSite=Strict`(또는 `Lax`), `Path=/`, `Domain` 생략, `__Host-` 접두사가 모두 적용됐는가?
- [ ] 상태 변경 API에 커스텀 헤더 또는 Anti-CSRF 토큰 검증과 명시적 CORS 출처 제한이 걸려 있는가?
- [ ] 멀티 인스턴스 환경에서 공유 세션 저장소(Redis)와 서버 측 Refresh Token 동시 갱신 제어가 준비됐는가?
- [ ] 정적 호스팅·저위험 앱처럼 BFF의 운영 비용이 이점보다 큰 경우가 아닌지 먼저 검토했는가?

## 참고 자료

{% linkpreview "https://www.rfc-editor.org/rfc/rfc10017.html" %}

{% linkpreview "https://www.rfc-editor.org/rfc/rfc9700.html" %}
