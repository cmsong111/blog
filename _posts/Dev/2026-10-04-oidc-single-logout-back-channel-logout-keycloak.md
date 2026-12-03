---
title: "OIDC Single Logout 동작 구조와 Keycloak 26 Back-Channel 검증"
description: "Keycloak 26.8.2 환경에서 RP-Initiated·Front-Channel·Back-Channel Logout의 차이와 로그아웃 직후 무상태 JWT가 남는 원인을 실측으로 정리합니다."
date: 2026-10-04 09:00:00 +0900
tags: [oidc, sso, oauth2, jwt, security]
alt_url: /en/posts/oidc-single-logout-back-channel-logout-keycloak/
mermaid: true
---

> 앱 A에서 OIDC 로그아웃을 실행해도 앱 B의 로그인 세션은 그대로 유지되고, Back-Channel Logout으로 세션을 끊어도 이미 발급된 무상태 JWT Access Token은 만료 시각까지 유효합니다. Keycloak 26.8.2와 두 개의 OIDC 클라이언트로 RP-Initiated Logout 한계, Back-Channel `logout_token` 동기 전파, 그리고 Token Introspection 차이를 직접 검증했습니다.

> 본 글의 프로토콜 실측은 Docker로 구동한 Keycloak `26.8.2` 컨테이너와 경량 Python OIDC RP 2개(`app-a`, `app-b`) 간 실제 HTTP 호출로 수행했습니다. 뒷부분의 Spring Security `6.4.5` 설정은 공식 API 기준 참고 코드로 구분해 다룹니다.
{: .prompt-info }

## RP-Initiated Logout만으로는 다른 앱 세션이 남는 이유

[크로스 도메인 SSO 동작 원리](/posts/cross-domain-sso-oidc-saml-forward-auth/)에서 살펴본 것처럼, OIDC 기반 SSO 환경에서 사용자의 로그인 상태는 한 곳이 아니라 **세 계층에 나뉘어 저장**됩니다.

1. **Keycloak IdP 세션**: 브라우저가 Keycloak 도메인에 보관하는 SSO 세션 쿠키(`KEYCLOAK_SESSION` 등)
2. **각 앱(RP)의 로컬 세션**: `app-a`, `app-b`가 각각 발급해 유지하는 서버 세션 쿠키
3. **무상태 Access Token(JWT)**: API 호출 시 `Authorization: Bearer` 헤더로 전달하는 서명된 토큰

일반적으로 앱에 OIDC 로그아웃을 붙일 때 가장 먼저 적용하는 방식은 **RP-Initiated Logout**입니다. 사용자가 `app-a`에서 로그아웃을 누르면 `app-a`가 자기 로컬 세션을 지운 뒤, 브라우저를 Keycloak의 `end_session_endpoint`(`/protocol/openid-connect/logout`)로 리다이렉트합니다. Keycloak은 자신의 IdP 세션을 종료하고 사용자를 `post_logout_redirect_uri`로 돌려보냅니다.

문제는 이 흐름에 **`app-b`가 전혀 개입하지 않는다**는 점입니다. `app-b`는 이미 발급한 자체 세션 쿠키(`app_b_session`)만 보고 사용자를 인증하므로, Keycloak 세션이 끊겼다는 사실을 알 수 없습니다.

실제로 Keycloak `26.8.2`에 `app-a`(`:18481`)와 `app-b`(`:18482`)를 등록하고 `backchannel.logout.url`을 비워 둔 채 테스트해 보았습니다. 사용자 `alice`가 `app-a`에 로그인한 뒤 `app-b`에 비밀번호 없이 SSO로 진입해 같은 OIDC 세션 ID(`sid`)를 공유한 상태에서, `app-a`에서 RP-Initiated Logout을 실행한 결과입니다.

```text
[Phase 1] App A login OK: user=alice oidc_sid=<MASKED_SID_1>
[Phase 1] App B SSO login OK (no password): user=alice oidc_sid=<MASKED_SID_1>
[Phase 1] Before logout: App A /protected=200, App B /protected=200
[Phase 1] App A RP-Initiated Logout completed -> http://localhost:18481/logged-out (200)
[Phase 1] After App A logout:
  - App A /protected: 401
  - App B /protected: 200 (LOCAL SESSION STILL ALIVE!)
  - Keycloak IdP SSO alive: False (login form required: True)
```

`app-a`의 `/protected`는 즉시 `401`로 차단됐고 Keycloak에 재로그인을 시도하면 비밀번호 입력 폼(`kc-form-login`)이 다시 뜹니다. 그러나 `app-b`의 기존 쿠키로 `/protected`를 호출하면 여전히 **`200 OK`**가 반환됩니다. [그누보드5 Keycloak OIDC 연동](/posts/gnuboard5-oidc-sso-login-keycloak/)처럼 단일 앱만 RP-Initiated Logout을 구현해 두었을 때 다른 연동 서비스의 로그인이 풀리지 않는 원인이 바로 여기에 있습니다.

## OIDC 로그아웃 3가지 표준 비교와 선택 기준

OpenID Foundation은 이 문제를 해결하기 위해 RP-Initiated Logout 외에 **Front-Channel Logout**과 **Back-Channel Logout** 두 가지 전파 명세를 별도로 정의합니다.

| 구분 | RP-Initiated Logout 1.0 | Front-Channel Logout 1.0 | Back-Channel Logout 1.0 |
| :--- | :--- | :--- | :--- |
| **전파 경로** | 브라우저 → IdP 리다이렉트 | IdP 응답 HTML 내 숨겨진 `<iframe>` → 각 RP | IdP → 각 RP 서버 간 직접 HTTP `POST` |
| **종료 대상** | 요청한 RP + IdP SSO 세션 | 브라우저 쿠키가 전달된 RP 세션 | `logout_token`의 `sid`/`sub`와 일치하는 RP 세션 |
| **네트워크 요건** | 브라우저만 IdP/RP 접근 가능 | 브라우저만 IdP/RP 접근 가능 | **IdP 서버가 각 RP 엔드포인트로 직접 접속 가능해야 함** |
| **서드파티 쿠키 영향** | 없음 | **치명적** (`SameSite`, Safari ITP, 서드파티 쿠키 차단 시 실패) | 없음 (브라우저 비경유) |
| **RP 구현 부담** | 낮음 (로그아웃 URL 리다이렉트) | 낮음 (쿠키 만료 엔드포인트) | 중간 (`logout_token` 검증 + `sid` ↔ 로컬 세션 매핑 저장소) |

Keycloak `26.8.2`의 Discovery 응답(`.well-known/openid-configuration`)을 확인해 보면 `frontchannel_logout_supported`와 `backchannel_logout_supported`를 모두 `true`로 노출합니다.

```json
{
  "issuer": "http://localhost:18480/realms/demo-realm",
  "end_session_endpoint": "http://localhost:18480/realms/demo-realm/protocol/openid-connect/logout",
  "backchannel_logout_supported": true,
  "backchannel_logout_session_supported": true,
  "frontchannel_logout_supported": true,
  "introspection_endpoint": "http://localhost:18480/realms/demo-realm/protocol/openid-connect/token/introspect"
}
```

Front-Channel Logout은 IdP가 로그아웃 페이지 안에 각 RP의 로그아웃 URL을 숨겨진 `<iframe>`으로 끼워 넣어 브라우저 쿠키를 지우는 구조입니다. OIDC Front-Channel Logout 1.0 명세와 현재 주요 브라우저의 쿠키 정책 기준으로 보면, 서로 다른 도메인(cross-site)의 `<iframe>` 요청에서는 `SameSite=Lax` 기본값과 서드파티 쿠키 차단 정책 때문에 RP 세션 쿠키가 아예 전송되지 않아 로그아웃이 조용히 실패할 수 있습니다. 본 실험에서는 브라우저별 쿠키 차단 실측 대신 표준 명세 근거로 이 제약을 정리했습니다.

그렇다고 **Back-Channel Logout을 모든 환경에 무조건 도입할 수 있는 것은 아닙니다.** 다음 상황에서는 Back-Channel Logout이 맞지 않거나 추가 설계가 필요합니다.

- **IdP가 RP로 직접 아웃바운드 요청을 보낼 수 없는 경우**: 클라우드 IdP를 쓰면서 사내 폐쇄망 앱에 연결하거나, 로컬 개발/방화벽 환경에서 RP가 외부에서 접근 불가능한 주소에 있으면 `POST` 호출 자체가 도달하지 않습니다.
- **서버 세션이 없는 순수 SPA(Public Client)**: 브라우저에만 토큰을 두는 SPA는 IdP로부터 `POST`를 받을 백엔드 세션 저장소가 없습니다.
- **무상태(Stateless) API 전용 리소스 서버**: 세션을 유지하지 않고 JWT 서명만 검증하는 API 서버에는 `sid`로 지울 로컬 세션 자체가 없습니다.

## Keycloak 26 Back-Channel Logout 설정과 동기 전파 검증

서버 세션을 유지하는 웹 앱 간에 확실하게 로그아웃을 전파하려면 Back-Channel Logout을 사용합니다. 흐름은 아래와 같습니다.

```mermaid
sequenceDiagram
    participant B as 브라우저
    participant A as App A
    participant KC as Keycloak 26
    participant RP as App B

    B->>A: 로그아웃 요청
    A->>A: 로컬 세션 삭제
    A->>B: IdP 로그아웃 리다이렉트
    B->>KC: end_session 요청
    KC->>RP: POST logout_token
    RP->>RP: 서명 검증·sid 삭제
    RP-->>KC: 200 OK
    KC-->>B: post_logout 리다이렉트
```

### 1. Keycloak 클라이언트 설정

`app-b` 클라이언트에 `backchannel.logout.url`과 `backchannel.logout.session.required`를 설정합니다. 뒤에서 다룰 Token Introspection 실험을 위해 `oidc-audience-mapper`도 함께 포함했습니다. Docker 컨테이너 내부의 Keycloak에서 호스트의 `app-b`(`:18482`)를 호출해야 하므로 `--add-host=host.docker.internal:host-gateway` 옵션과 함께 `host.docker.internal` 주소를 사용했습니다.

```json
{
  "clientId": "app-b",
  "protocol": "openid-connect",
  "publicClient": false,
  "standardFlowEnabled": true,
  "redirectUris": ["http://localhost:18482/*"],
  "attributes": {
    "post.logout.redirect.uris": "http://localhost:18482/*",
    "pkce.code.challenge.method": "S256",
    "backchannel.logout.url": "http://host.docker.internal:18482/backchannel-logout",
    "backchannel.logout.session.required": "true",
    "backchannel.logout.revoke.offline.tokens": "false"
  },
  "protocolMappers": [
    {
      "name": "app-b-audience",
      "protocol": "openid-connect",
      "protocolMapper": "oidc-audience-mapper",
      "config": {
        "included.client.audience": "app-b",
        "id.token.claim": "false",
        "access.token.claim": "true",
        "introspection.token.claim": "true"
      }
    }
  ]
}
```

> Keycloak 26에서 `--import-realm`으로 Realm JSON을 마운트할 때 `/opt/keycloak/data/import/` 안의 파일명은 `<realm-name>-realm.json`(예: `demo-realm-realm.json`) 규칙을 지켜야 합니다. `demo-realm.json`처럼 접미사가 다르면 `File name / realm name mismatch` 오류로 기동이 실패합니다.
{: .prompt-warning }

### 2. `logout_token` 구조와 RP 검증 로직

Keycloak은 `application/x-www-form-urlencoded` 본문에 `logout_token=<JWT>`를 담아 `app-b`로 `POST` 요청을 보냅니다. 실험에서 실제로 수신해 디코딩한 `logout_token`은 다음과 같습니다.

```json
{
  "alg": "RS256",
  "typ": "logout+jwt",
  "kid": "<MASKED_KID>"
}
```

```json
{
  "exp": 1796316859,
  "iat": 1796316739,
  "jti": "<MASKED_JTI>",
  "iss": "http://localhost:18480/realms/demo-realm",
  "aud": "app-b",
  "sub": "<MASKED_SUB>",
  "typ": "Logout",
  "sid": "<MASKED_SID_2>",
  "events": {
    "http://schemas.openid.net/event/backchannel-logout": {}
  }
}
```

OIDC Back-Channel Logout 1.0 Section 2.4는 `logout_token`이 일반 ID Token과 혼동되지 않도록 몇 가지 필수 검증 규칙을 요구합니다. 특히 **`nonce` 클레임이 반드시 없어야 한다**는 조건이 중요합니다. 공격자가 가로챈 ID Token을 `logout_token`으로 재사용하거나 반대로 악용하는 혼동 공격을 막기 위해서입니다. 또한 `exp - iat`는 120초로 짧고, 헤더 `typ`은 RFC 8417 기반 `logout+jwt`, `events`에는 `http://schemas.openid.net/event/backchannel-logout` 키가 빈 객체로 들어옵니다.

`app-b`에 구현한 검증·세션 삭제 핵심 코드(Python 3.14 / `PyJWT 2.15.1` 발췌)는 다음과 같습니다.

```python
# app-b: POST /backchannel-logout (application/x-www-form-urlencoded)
signing_key = jwks_client.get_signing_key_from_jwt(logout_token)
claims = jwt.decode(
    logout_token,
    signing_key.key,
    algorithms=["RS256"],
    issuer=ISSUER,
    audience=CLIENT_ID,
)

# OIDC Back-Channel Logout 1.0 Section 2.4 필수 검증
events_claim = claims.get("events")
has_bcl_event = (
    isinstance(events_claim, dict)
    and "http://schemas.openid.net/event/backchannel-logout" in events_claim
)
has_nonce = "nonce" in claims
target_sid = claims.get("sid")
target_sub = claims.get("sub")

if not has_bcl_event or has_nonce or (not target_sid and not target_sub):
    return 400, {"error": "invalid_logout_token_claims"}

# sid 일치 로컬 세션 즉시 삭제 후 200 OK + Cache-Control: no-store 응답
for local_sid, sess in list(local_sessions.items()):
    if (target_sid and sess.get("sid") == target_sid) or (
        not target_sid and target_sub and sess.get("sub") == target_sub
    ):
        del local_sessions[local_sid]
```

### 3. 동기 전파 타임라인 실측 결과

`app-b`에 Back-Channel Logout을 적용한 뒤 다시 `app-a`와 `app-b`에 SSO 로그인하고 `app-a`에서 로그아웃을 실행했습니다. 아래는 `app-b` 서버 로그의 밀리초 단위 타임라인입니다.

```text
01:52:19,228 [app-b] INFO Login complete: user=alice sub=<MASKED_SUB> oidc_sid=<MASKED_SID_2> local_session=<MASKED_LOCAL_SID>
01:52:19,230 [app-b] INFO GET /protected -> 200 OK (user=alice, oidc_sid=<MASKED_SID_2>)
01:52:19,232 [app-b] INFO GET /api/me (stateless JWT) -> 200 OK (sub=<MASKED_SUB>, exp=1796317039)
01:52:19,290 [app-b] INFO Back-Channel Logout VERIFIED & PROCESSED: jti=<MASKED_JTI> sid=<MASKED_SID_2> sub=<MASKED_SUB> removed_sessions=1
01:52:19,291 [app-b] INFO HTTP 127.0.0.1 - "POST /backchannel-logout HTTP/1.1" 200 -
01:52:19,306 [app-b] INFO GET /protected -> 401 Unauthorized (cookie=<MASKED_LOCAL_SID>)
01:52:19,309 [app-b] INFO GET /api/me (stateless JWT) -> 200 OK (sub=<MASKED_SUB>, exp=1796317039)
```

눈여겨볼 지점이 두 가지입니다. 첫째, `app-a`의 `GET /logged-out` 완료 시각이 `01:52:19,302`였습니다. 즉 Keycloak은 `app-b`에 `POST /backchannel-logout`(`01:52:19,290` → `200 OK` at `01:52:19,291`)을 **동기적으로 완료한 뒤에야** 브라우저를 `post_logout_redirect_uri`로 리다이렉트했습니다. 그 결과 `01:52:19,306`에 기존 `app-b` 쿠키로 보낸 `GET /protected`는 즉시 **`401 Unauthorized`**로 차단됐습니다.

둘째, 바로 3ms 뒤인 `01:52:19,309`의 로그를 보면 `GET /api/me (stateless JWT)`는 여전히 **`200 OK`**를 반환했습니다.

## 로그아웃 직후 무상태 JWT가 살아남는 구조와 Introspection 대조

Back-Channel Logout이 성공적으로 끝났는데도 `/api/me`가 `200 OK`를 돌려준 이유는 무상태 JWT의 구조 때문입니다. Resource Server 역할의 `/api/me`는 로컬에 캐싱된 JWKS 공개키로 `RS256` 서명과 `iss`, `aud=app-b`, `exp`만 검증합니다. 토큰이 발급될 때 지정된 `accessTokenLifespan`(실험 기준 300초)이 아직 지나지 않았으므로, Keycloak 내부에서 세션이 삭제됐더라도 JWT 자체는 수학적으로 여전히 유효합니다.

반면 같은 Access Token을 Keycloak의 `/protocol/openid-connect/token/introspect` 엔드포인트로 조회하면 결과가 완전히 달라집니다.

```text
[Phase 2] Before logout:
  /protected=200, /api/me(JWT)=200,
  introspect=(200) {'active': True, 'aud': 'app-b', 'sid': '<MASKED_SID_2>', 'exp': 1796317039, ...}

[Phase 2] Immediately after Back-Channel Logout:
  - Stateless JWT local JWKS (/api/me): 200 {'app': 'app-b', 'auth_mode': 'stateless_jwt_jwks', 'verified': True, 'sub': '<MASKED_SUB>', 'preferred_username': 'alice', 'sid': '<MASKED_SID_2>', 'exp': 1796317039}
  - Keycloak Token Introspection: HTTP 200 {'active': False}
```

Keycloak은 Introspection 요청을 받으면 토큰의 `sid`가 현재 살아 있는 세션인지 DB/캐시에서 확인한 뒤 즉시 `{"active": false}`를 반환합니다.

> **실무 함정: `aud` 클레임 누락 시 Introspection이 항상 `active: false`를 반환합니다**
>
> 실험 초기에는 `oidc-audience-mapper` 없이 `app-b` 자격 증명으로 자신이 발급받은(`azp: "app-b"`) Access Token을 Introspect했습니다. 그러자 로그아웃 **전**에도 `{"active": false}`가 돌아왔고, Keycloak 로그에 `INTROSPECT_TOKEN_ERROR ... reason="Client 'app-b' is not in the token audience"`가 남았습니다. Keycloak 기본 Access Token의 `aud`는 `"account"`이므로, Introspection을 호출하는 클라이언트가 자신의 토큰을 검증하려면 `oidc-audience-mapper`로 해당 클라이언트 ID를 `aud`에 명시적으로 추가해야 합니다.
{: .prompt-warning }

무상태 JWT의 잔존 시간을 줄이거나 즉시 차단해야 할 때는 서비스 성격에 따라 세 가지 전략을 조합합니다.

| 전략 | 즉시 차단 | IdP 부하 / 지연 | 적합한 상황 |
| :--- | :---: | :---: | :--- |
| **짧은 Access Token TTL (1~5분)** | 불가 (TTL만큼 잔존) | 낮음 | 일반 API, 약간의 만료 지연 허용 가능 |
| **Token Introspection (RFC 7662)** | 가능 | 높음 (매 요청 IdP 호출) | 결제·권한 변경 등 민감한 소수 API |
| **공유 상태 검증 (Redis 블랙리스트·Token Version)** | 가능 | 중간 (로컬 Redis 조회) | 고트래픽 API에서 즉시 무효화가 필요할 때 |

Redis 기반 Token Version이나 블랙리스트로 무상태 JWT를 즉시 무효화하는 구체적인 구현은 이전에 정리한 [무상태 JWT 즉시 무효화 전략](/posts/stateless-jwt-instant-revocation-redis/)에서 확인할 수 있습니다.

## Spring Security 6 적용 참고 구성과 운영 함정

실무 백엔드에서 Spring Boot를 사용한다면 직접 `logout_token` 파서를 작성할 필요 없이 Spring Security `6.2+`부터 내장된 OIDC Back-Channel Logout 기능을 활성화할 수 있습니다. 아래는 Spring Security `6.4.5`(Spring Boot `3.4.5`) 공식 API 기준 참고 구성입니다. 본 글의 실측은 앞선 Python RP 2개로 수행했으며, 이 Java 스니펫은 JVM 런타임 실행을 별도로 돌리지 않은 공식 API 참고 코드임을 미리 밝혀 둡니다.

```java
// SecurityConfig.java (Spring Security 6.4.5 공식 API 참고)
@Bean
SecurityFilterChain securityFilterChain(HttpSecurity http) throws Exception {
    http
        .authorizeHttpRequests(auth -> auth
            .requestMatchers("/logged-out").permitAll()
            .anyRequest().authenticated()
        )
        .oauth2Login(Customizer.withDefaults())
        .oidcLogout(logout -> logout
            .backChannel(Customizer.withDefaults())
        );
    return http.build();
}

@Bean
public HttpSessionEventPublisher sessionEventPublisher() {
    // HttpSession 생성·만료 이벤트를 Spring Security에 전달해 OIDC sid와 매핑 유지
    return new HttpSessionEventPublisher();
}
```

`oidcLogout().backChannel()`을 켜면 `OidcBackChannelLogoutFilter`가 기본 경로 `/logout/connect/back-channel/{registrationId}`에서 `logout_token`을 수신·검증합니다. `application.yml`의 클라이언트 등록 이름이 `keycloak`이라면 Keycloak `Backchannel logout URL`에 `http://<app-b-host>/logout/connect/back-channel/keycloak`을 등록합니다. Keycloak 권한 매핑과 OAuth2 Login·Resource Server 통합 구조는 [Spring Security 6와 Keycloak 26 OIDC 권한 매핑](/posts/spring-security-6-keycloak-26-oidc-role-mapping/)을 함께 참고하면 됩니다.

운영 환경에 적용할 때는 다음 세 가지 함정을 먼저 확인해야 합니다.

1. **멀티 인스턴스 세션 저장소**: Spring Security의 기본 `OidcSessionRegistry`는 단일 JVM 메모리를 사용하는 `InMemoryOidcSessionRegistry`입니다. 앱 인스턴스가 2대 이상이라면 Keycloak의 `POST /logout/connect/back-channel/...`가 로드밸런서를 거쳐 다른 노드로 갈 수 있으므로, Redis 등 공유 저장소 기반의 `OidcSessionRegistry`와 Spring Session을 함께 구성해야 합니다.
2. **동기 호출 타임아웃과 장애 전파**: Keycloak이 Back-Channel Logout을 동기적으로 처리하므로, 연결된 RP 중 하나가 응답 지연이나 타임아웃을 일으키면 전체 로그아웃 리다이렉트도 지연됩니다. RP의 Back-Channel 엔드포인트는 빠르게 `200 OK`를 반환하도록 설계하고, 외부 방화벽·프록시에서 해당 경로가 차단되지 않도록 허용해야 합니다.
3. **로컬 쿠키 `Secure` 정책 차이**: Keycloak `26.8.2`는 개발 모드(`start-dev`)에서도 로그인 쿠키에 `Secure; SameSite=None`을 부여합니다. 브라우저는 `http://localhost`를 Secure Context로 취급해 쿠키를 보내지만, `curl`이나 Python `requests` 같은 HTTP 클라이언트로 자동화 테스트를 작성할 때는 `http://`에서 `Secure` 쿠키를 전송하지 않아 세션이 끊기는 것처럼 보일 수 있습니다.

## 정리

OIDC Single Logout을 프로덕션에 적용하기 전에 아래 네 가지를 점검하면 "로그아웃했는데 다른 앱이 살아 있는" 문제를 구조적으로 막을 수 있습니다.

- [ ] **세션 계층 분리 확인**: RP-Initiated Logout만으로는 IdP와 호출 앱의 세션만 끊긴다는 전제를 두고, 형제 앱까지 함께 종료해야 한다면 Back-Channel Logout을 구성했는가?
- [ ] **IdP → RP 네트워크 경로 검증**: Keycloak 서버에서 각 RP의 `backchannel.logout.url`로 직접 `POST` 요청이 도달하는지, 응답이 `200 OK` + `Cache-Control: no-store`인지 확인했는가?
- [ ] **`logout_token` 필수 클레임 검증**: 서명·`iss`·`aud` 외에 `events` 키 존재 여부와 **`nonce` 클레임 부재**를 검증하고, 멀티 인스턴스 환경이라면 공유 `sid` 세션 저장소를 쓰는가?
- [ ] **무상태 JWT 후속 대책 결정**: Access Token 수명을 짧게 가져갈지, 민감 API에 Introspection(`oidc-audience-mapper` 포함)을 붙일지, Redis 기반 즉시 무효화를 둘지 보안 요구사항에 맞춰 정했는가?

{% linkpreview "https://openid.net/specs/openid-connect-backchannel-1_0.html" %}

{% linkpreview "https://www.keycloak.org/docs/latest/server_admin/" %}

{% linkpreview "https://docs.spring.io/spring-security/reference/servlet/oauth2/login/logout.html" %}
