---
title: "JWT 대안인 Opaque Token·PASETO·서버 세션·BFF 구조 비교와 선택 기준"
description: "JWT의 즉시 폐기·평문 노출·알고리즘 혼동 한계를 Opaque Token, PASETO v4, 서버 세션, BFF와 동일 조건 실험으로 비교하고 아키텍처별 선택 기준을 정리합니다."
date: 2026-12-16 00:30:00 +0900
tags: [jwt, security, oauth2, redis, architecture]
alt_url: /en/posts/alternatives-to-jwt-opaque-paseto-session-bff/
mermaid: true
---

> JWT의 즉시 폐기 불가, 평문 노출, 알고리즘 협상, 브라우저 탈취 한계는 하나의 대체 포맷으로 해결되지 않습니다. 토큰 표현(Opaque Token·PASETO v4), 상태 모델(서버 세션), 브라우저 경계(BFF)의 세 층위로 대안을 분리하고, 동일 클레임과 로그아웃 시나리오 실험 결과를 바탕으로 아키텍처별 선택 기준을 정리합니다.

> 본문의 로컬 검증 실험은 `Node.js v22.23.3`, `jose 6.3.1`, `jsonwebtoken 9.0.3`, `paseto-ts 2.0.8` 환경에서 수행했습니다. Spring Session + Redis 연동 예제는 `Spring Session 4.2.0` 공식 문서 기준 참고 구성입니다.
{: .prompt-info }

## 1. JWT가 실무에서 문제가 되는 네 가지 지점과 대안의 세 층위

백엔드 인증을 설계할 때 JWT(JSON Web Token, RFC 7519)는 거의 기본 선택지처럼 거론됩니다. 서명 검증만으로 서버가 세션 상태를 저장하지 않아도 되고, OAuth 2.0·OIDC 생태계 전반에서 폭넓게 지원되기 때문입니다. 하지만 실제 서비스 운영 단계로 넘어가면 JWT의 무상태(Stateless) 특성 자체가 보안 요구사항이나 운영 편의성과 충돌하는 지점이 반복해서 나타납니다.

실무에서 JWT 대안을 찾게 되는 이유는 크게 네 가지로 압축됩니다.

첫째, **즉시 폐기(Instant Revocation)가 구조적으로 불가능합니다.** 서명된 JWT는 만료 시각(`exp`)에 도달하기 전까지 검증 키만 맞으면 어떤 리소스 서버에서든 유효한 자격 증명으로 통과합니다. 사용자가 로그아웃하거나, 관리자가 계정을 정지하거나, 권한(`roles`)을 회수해도 이미 발급된 Access Token을 서버가 강제로 무효화할 방법이 없습니다. 결국 실무에서는 Redis 블랙리스트나 토큰 버전 저장소를 덧붙여 상태를 관리하게 되는데, 이 시점에 무상태 아키텍처의 가장 큰 장점이 사라집니다. 이 문제를 Redis로 우회하는 세부 전략은 이전 글인 [무상태 JWT의 즉시 무효화와 Redis 토큰 버전 관리](/posts/stateless-jwt-instant-revocation-redis/)에서 다루었습니다.

둘째, **헤더 기반 알고리즘 협상(`alg`) 구조가 공격 표면을 남깁니다.** JWT는 토큰 앞부분의 JOSE 헤더에 담긴 `alg` 필드를 보고 검증 알고리즘을 결정합니다. RFC 8725(JWT Best Current Practices)가 경고하듯, 검증기가 허용 알고리즘 화이트리스트를 강제하지 않거나 대칭키(`HS256`)와 비대칭 공개키(`RS256`)를 혼용하면 `alg: none` 우회나 키 혼동(Algorithm Confusion) 취약점으로 이어질 수 있습니다. 최근 버전의 주요 라이브러리는 기본 방어를 강화했지만, 검증 로직이 토큰 헤더를 먼저 신뢰해야 하는 설계 자체는 그대로 남아 있습니다.

셋째, **기본 JWS(서명된 JWT)의 페이로드는 암호화되지 않은 평문입니다.** `header.payload.signature` 가운데 `payload`는 Base64url 인코딩만 거친 JSON 문자열입니다. 서명 키가 없어도 누구나 디코딩해 이메일, 권한, 내부 식별자를 그대로 읽을 수 있습니다. JWE(JSON Web Encryption)를 적용하면 기밀성을 확보할 수 있지만, 스펙 복잡도와 헤더 오버헤드가 크게 늘어나 일반 API 인증에서는 잘 쓰이지 않습니다.

넷째, **브라우저 SPA 환경에서 토큰 보관 자체가 XSS 공격에 취약합니다.** 프론트엔드가 Access Token이나 Refresh Token을 `localStorage`나 `sessionStorage`에 보관하면, 단일 XSS 취약점이나 악성 서드파티 스크립트만으로 토큰이 그대로 탈취됩니다. Refresh Token Rotation(RTR)을 도입하더라도 다중 탭 동시 갱신 경합 같은 운영 복잡도가 따라옵니다. 관련 경합 문제는 [JWT Refresh Token Rotation 동시성 경합과 Redis Lua Script 해결](/posts/jwt-refresh-token-rotation-race-condition/)에서 정리한 바 있습니다.

여기서 흔히 저지르는 실수는 Opaque Token, PASETO, 서버 세션, BFF를 모두 같은 층위의 경쟁 기술로 나란히 놓고 "넷 중 하나만 고르자"고 접근하는 것입니다. 이 네 가지는 해결하는 계층이 서로 다릅니다.

| 구분 층위 | 대표 대안 | 해결하는 핵심 문제 | 그대로 남는 과제 |
| :--- | :--- | :--- | :--- |
| **토큰 포맷·검증** | **PASETO v4** (`v4.local` / `v4.public`) | `alg` 협상 제거, `v4.local` 기본 대칭 암호화 | 오프라인 무상태 검증 시 즉시 폐기 불가, OIDC/IdP 생태계 호환성 제한 |
| **토큰 포맷·검증** | **Opaque Token** (RFC 7662) | 페이로드 완전 비노출, 작은 토큰 크기, 즉시 폐기 | 매 요청마다 인증 서버(Introspection) 또는 저장소 조회 비용 발생 |
| **상태 보관 모델** | **서버 사이드 세션** (Spring Session + Redis) | 즉시 로그아웃·권한 회수, 브라우저 쿠키 기반 단순한 상태 관리 | 세션 저장소 고가용성 운영, 쿠키 사용 시 CSRF 방어 필수 |
| **브라우저 경계 아키텍처** | **BFF** (RFC 10017) | 브라우저 JS에서 OAuth2 토큰 완전 격리(XSS 탈취 차단) | 프록시 계층 운영, BFF↔다운스트림 API 구간 인증 방식은 별도 결정 필요 |

층위를 먼저 분리해 두면 판단이 훨씬 선명해집니다. 예를 들어 BFF를 도입한다고 해서 JWT나 Opaque Token을 영구히 안 쓰는 것이 아니라, **브라우저↔BFF 경계에는 `HttpOnly` 세션 쿠키를 두고 BFF↔내부 API 경계에는 짧은 수명의 서명 토큰이나 Opaque Token을 조합**하는 식의 설계가 자연스럽게 도출됩니다.

## 2. 네 가지 대안의 내부 구조와 동작 방식

각 대안이 인증 요청을 어떤 경로로 검증하는지, 내부 암호화 프리미티브와 저장소 의존성은 어떻게 다른지 하나씩 살펴보겠습니다.

```mermaid
flowchart TD
    Client["Client (Browser / Mobile / API)"]
    Client -->|"Cookie (HttpOnly)"| BFF["BFF / Session App"]
    Client -->|"Bearer Opaque"| GW["API Gateway / Resource API"]
    Client -->|"Bearer PASETO or JWT"| StatelessAPI["Stateless Resource API"]

    BFF -->|"Session lookup"| Store["Session Store (Redis)"]
    BFF -->|"Inject internal Bearer"| InternalAPI["Downstream API"]
    GW -->|"POST /oauth/introspect"| IdP["Auth Server / Token Store"]
    StatelessAPI -->|"Offline crypto verify (0 hops)"| Done["Protected Resource"]
```

### Opaque Token과 RFC 7662 Token Introspection

Opaque Token은 자체적으로 어떤 클레임도 담지 않는 고엔트로피 무작위 문자열입니다. 보통 CSPRNG(암호학적 의사난수 생성기)로 생성한 32바이트 난수를 Base64url 인코딩해 약 43자 길이의 식별자로 발급합니다. 토큰 자체에는 사용자 정보나 만료 시각이 들어 있지 않기 때문에 외부에 노출되더라도 페이로드를 해석할 수 없고, 토큰 길이가 권한 수에 따라 불어나지도 않습니다.

대신 리소스 서버가 이 토큰의 유효성과 사용자 클레임을 확인하려면 인증 서버의 **Token Introspection 엔드포인트(RFC 7662)**로 `POST /oauth/introspect` 요청을 보내야 합니다. 인증 서버는 내부 저장소에서 토큰을 조회한 뒤 유효하면 `{"active": true, "sub": "...", "scope": "..."}`를, 폐기되었거나 만료되었으면 `{"active": false}`를 반환합니다. 저장소에서 토큰을 삭제하는 즉시 다음 API 요청부터 차단되므로 즉시 폐기가 자연스럽게 보장됩니다.

### PASETO v4 (`v4.local`과 `v4.public`)

PASETO(Platform-Agnostic Security Tokens)는 JWT의 암호화 설계 결함을 바로잡기 위해 만들어진 무상태 토큰 규격입니다. 가장 큰 차이는 **알고리즘 협상(`alg`)을 프로토콜에서 완전히 제거**했다는 점입니다. 토큰은 항상 `버전.목적.페이로드[.푸터]` 형식을 따르며, 현재 표준인 v4는 목적에 따라 암호화 알고리즘을 단 하나로 고정합니다.

- **`v4.local` (대칭 인증 암호화)**: **XChaCha20** 스트림 암호와 **keyed BLAKE2b-MAC**을 조합해 페이로드를 암호화하고 무결성을 검증합니다. 흔히 ChaCha20-Poly1305로 오해하는 경우가 있지만, PASETO v4 공식 스펙(`Version4.md`)은 24바이트 논스(nonce) 기반 XChaCha20과 keyed BLAKE2b-MAC을 명시합니다. 대칭키 없이는 페이로드의 단 한 글자도 읽을 수 없습니다.
- **`v4.public` (비대칭 전자서명)**: **Ed25519** 서명 알고리즘 하나만 사용합니다. 페이로드는 Base64url 평문으로 인코딩되므로 기밀성은 없지만, 공개키를 배포해 여러 서비스가 오프라인으로 서명을 검증할 수 있습니다.

또한 PASETO v4는 토큰 문자열에 포함되지 않으면서 인증 태그 계산에는 반드시 반영되는 **Implicit Assertion** 기능을 지원합니다. 테넌트 ID나 서비스 식별자 같은 문맥 문자열을 `assertion`으로 바인딩해 두면, 정상 발급된 토큰이라도 다른 테넌트나 다른 용도의 엔드포인트로 재사용할 때 검증 단계에서 즉시 거부됩니다. 다만 PASETO 역시 오프라인 무상태 검증이 기본이므로, 서버 측 로그아웃 직후 토큰을 즉시 폐기하려면 JWT와 마찬가지로 별도 상태 저장소가 필요합니다.

### 서버 사이드 세션과 Spring Session + Redis

웹 애플리케이션에서 가장 오래되고 검증된 대안은 서버 사이드 세션입니다. 브라우저는 난수 세션 ID가 담긴 `HttpOnly; Secure; SameSite=Lax` 쿠키만 전송하고, 실제 인증 정보(`SecurityContext`, 사용자 권한)는 서버 측 중앙 저장소(Redis 등)에 보관합니다. 수평 확장 환경에서 세션 불일치 문제를 없애기 위해 Spring Boot 실무에서는 `spring-session-data-redis`를 결합합니다.

Spring Session 4.2.0 공식 레퍼런스 기준으로 `RedisIndexedSessionRepository`를 활성화하면 세션 데이터가 Redis 해시(`spring:session:sessions:<sessionId>`, 기본 네임스페이스 기준)에 저장되고, 사용자명 기준 인덱스도 함께 유지됩니다. 로그아웃이나 관리자 강제 탈퇴 시 해당 키를 삭제(`DEL`)하는 즉시 모든 인스턴스에서 다음 요청이 `401 Unauthorized`로 차단됩니다.

아래 구성은 로컬 Redis 미실행 환경에서 직접 벤치마크한 코드가 아니라, **Spring Session 4.2.0 공식 문서 기준의 참고 설정**입니다.

```yaml
# src/main/resources/application.yml (Spring Session 4.2.0 공식 문서 기준 참고 구성)
spring:
  session:
    redis:
      namespace: app:session
      flush-mode: on_save
  data:
    redis:
      host: ${REDIS_HOST:localhost}
      port: 6379
server:
  servlet:
    session:
      timeout: 30m
      cookie:
        name: APP_SID
        http-only: true
        secure: true
        same-site: lax
```

```kotlin
// SessionSecurityConfig.kt (Spring Session 4.2.0 공식 API 기준 참고 구성)
@Configuration
@EnableRedisIndexedHttpSession(maxInactiveIntervalInSeconds = 1800)
class SessionSecurityConfig {

    @Bean
    fun securityFilterChain(http: HttpSecurity): SecurityFilterChain =
        http
            .sessionManagement { it.sessionCreationPolicy(SessionCreationPolicy.IF_REQUIRED) }
            .csrf { csrf ->
                csrf.csrfTokenRepository(CookieCsrfTokenRepository.withHttpOnlyFalse())
            }
            .build()
}
```

이 구성에서 `RedisIndexedSessionRepository.findByPrincipalName(username)`을 호출하면 특정 사용자의 모든 활성 세션을 찾아 일괄 만료시킬 수 있습니다. JWT에 Redis 블랙리스트와 토큰 버전을 직접 구현해 관리하는 대신 프레임워크가 검증된 세션 수명주기를 그대로 처리해 주는 셈입니다.

### BFF (Backend for Frontend, RFC 10017)

IETF가 2026년 8월 발행한 **RFC 10017 (BCP 212, OAuth 2.0 for Browser-Based Applications)**은 SPA가 브라우저에 Access Token이나 Refresh Token을 직접 보관하는 대신, 브라우저와 같은 출처(Same-Origin)에 둔 BFF 서버가 토큰을 대신 관리하도록 권고합니다.

동작 방식은 명확합니다. 브라우저와 BFF 사이에는 `HttpOnly; Secure; SameSite=Lax` 세션 쿠키만 오갑니다. 브라우저가 `/bff/api/me`를 호출하면 BFF는 세션 저장소에서 해당 사용자의 OAuth 2.0 Access Token을 꺼내 `Authorization: Bearer <token>` 헤더에 주입한 뒤 다운스트림 API로 프록시합니다. 브라우저 JavaScript는 토큰 문자열을 단 한 번도 볼 수 없고, BFF 세션을 폐기하면 브라우저 접근이 즉시 끊깁니다. 대신 쿠키 기반 통신이므로 BFF는 상태 변경 요청(`POST`/`PUT`/`DELETE`)에 대한 CSRF 토큰 검증을 반드시 책임져야 합니다. BFF 패턴의 세부 위협 모델과 구현은 [RFC 10017 기준 SPA 토큰 보안과 BFF 패턴](/posts/rfc-10017-spa-token-security-bff-pattern/)에서 더 깊게 다루었습니다.

## 3. 동일 클레임과 로그아웃 시나리오로 직접 비교하기

이론적인 비교만으로는 토큰 크기, 평문 노출, 변조 거부, 로그아웃 직후 동작의 차이가 한눈에 들어오지 않습니다. 로컬 환경(`Node.js v22.23.3`, `jose 6.3.1`, `jsonwebtoken 9.0.3`, `paseto-ts 2.0.8`)에서 동일한 사용자 클레임과 동일한 `로그인 → 보호 API 호출 → 로그아웃 → 재호출` 시나리오를 실행해 네 가지 지표를 직접 확인했습니다.

![로컬 Node.js 환경에서 실행한 JWT·PASETO v4·Opaque Token·세션·BFF 4단계 비교 실험 요약 출력](/assets/images/2026-12-16/jwt-alternatives-experiment-summary.png)
_그림 1. `Node.js v22.23.3`, `jose 6.3.1`, `paseto-ts 2.0.8` 로컬 환경에서 수행한 토큰 크기·변조 거부·로그아웃 후 응답·BFF 쿠키/CSRF 검증 요약 출력_

### 실험 1: 동일 클레임 기준 토큰 크기와 페이로드 가시성

먼저 동일한 논리 클레임(`sub: "user-1042"`, `email: "dev@example.com"`, `roles: ["ROLE_USER", "ROLE_BILLING"]`, 15분 만료)으로 5종 토큰을 생성하고, 키 없이 Base64url 디코딩만으로 이메일과 권한이 복원되는지 확인했습니다.

```javascript
// c1-format-size.mjs (핵심 발췌 — jose 6.3.1, paseto-ts 2.0.8)
// nowSec/expSec: 15분 만료 epoch 초, pasetoClaims: 동일 클레임에 RFC 3339 ISO 문자열 iat/exp 적용
const hsSecret = crypto.randomBytes(32);
const jwtHs256 = await new SignJWT({ sub: 'user-1042', email: 'dev@example.com', roles: ['ROLE_USER', 'ROLE_BILLING'] })
  .setProtectedHeader({ alg: 'HS256', typ: 'JWT' })
  .setIssuedAt(nowSec)
  .setExpirationTime(expSec)
  .sign(hsSecret);

const localKey = generateKeys('local');
const pasetoLocal = encrypt(localKey, pasetoClaims, { addIat: false, addExp: false });

const { secretKey: pasetoPriv } = generateKeys('public');
const pasetoPublic = sign(pasetoPriv, pasetoClaims, { addIat: false, addExp: false });

const opaqueToken = crypto.randomBytes(32).toString('base64url');
```

| 토큰 형식 | 암호화·서명 프리미티브 | 토큰 길이 (Bytes) | 키 없이 Base64url 평문 복원 |
| :--- | :--- | ---: | :--- |
| **Opaque Token (32B CSPRNG)** | 무작위 32바이트 난수 | **43 B** | **불가** (완전 비노출) |
| **JWT (HS256)** | HMAC-SHA256 | **236 B** | **노출** (`dev@example.com`, `ROLE_BILLING` 복원) |
| **JWT (EdDSA)** | Ed25519 | **279 B** | **노출** (`dev@example.com`, `ROLE_BILLING` 복원) |
| **PASETO `v4.local`** | XChaCha20 + keyed BLAKE2b-MAC | **292 B** | **불가** (암호문) |
| **PASETO `v4.public`** | Ed25519 | **293 B** | **노출** (`dev@example.com`, `ROLE_BILLING` 복원) |

```mermaid
xychart-beta
    title "동일 클레임 기준 토큰 길이 비교 (Bytes)"
    x-axis ["Opaque", "JWT HS256", "JWT EdDSA", "v4.local", "v4.public"]
    y-axis "Size (Bytes)" 0 --> 320
    bar [43, 236, 279, 292, 293]
```

실험 중 스펙 차이로 인한 흥미로운 수치도 확인했습니다. JWT(RFC 7519)는 `iat`와 `exp`에 정수 epoch(`NumericDate`)를 사용해 JSON 원문이 **116바이트**였지만, PASETO v4(`paseto-ts@2.0.8`)는 등록 클레임 규칙에 따라 RFC 3339 ISO 문자열(`2026-12-15T...Z`)을 강제해 JSON 원문이 **148바이트(+32바이트)**로 커졌습니다. 같은 Ed25519 서명을 쓰는 `JWT (EdDSA)`(279B)보다 `PASETO v4.public`(293B)이 14바이트 더 길어진 배경입니다. 반면 Opaque Token은 클레임이 10개로 늘어나도 항상 43바이트에 고정됩니다.

### 실험 2: 알고리즘 혼동과 변조 거부 비교

두 번째로 `alg: none`으로 권한을 `ROLE_ADMIN`으로 위조한 JWT와, 접두사·본문 1바이트·Implicit Assertion을 변조한 PASETO v4 토큰의 검증 결과를 대조했습니다.

```javascript
// c2-tamper-alg-confusion.mjs (핵심 발췌 — jsonwebtoken 9.0.3, jose 6.3.1, paseto-ts 2.0.8)
const forgedJwt =
  `${b64u({ alg: 'none', typ: 'JWT' })}.${b64u({ sub: 'user-1042', roles: ['ROLE_ADMIN'] })}.`;

// 취약 설정: 비밀키 누락(undefined) + 'none' 허용이 겹친 경우
jwt.verify(forgedJwt, undefined, { algorithms: ['HS256', 'none'] }); // -> accepted: true (ROLE_ADMIN)

// 안전 설정: algorithms 화이트리스트 고정
jwt.verify(forgedJwt, secretStr, { algorithms: ['HS256'] });          // -> JsonWebTokenError: jwt signature is required
await jwtVerify(forgedJwt, secretBytes, { algorithms: ['HS256'] });   // -> ERR_JOSE_ALG_NOT_ALLOWED

// PASETO v4: 접두사 변경(v4.local. -> v4.public.), 본문 1바이트 변조, assertion 불일치
decrypt(localKey, prefixTampered, { assertion: 'tenant:acme:web' });  // -> PasetoTokenInvalid
decrypt(localKey, tamperedLocalBody, { assertion: 'tenant:acme:web' }); // -> PasetoDecryptionFailed
decrypt(localKey, validLocal, { assertion: 'tenant:other:web' });     // -> PasetoDecryptionFailed
```

여기서 한 가지 사실을 정확히 짚고 넘어가야 합니다. 현행 `jsonwebtoken@9.0.3`은 단순히 `algorithms` 옵션을 생략하거나 유효한 비밀키를 전달한 상태에서는 기본적으로 `alg: none`을 차단합니다. 위조 토큰이 통과한 조건은 **환경 변수 누락 등으로 비밀키가 `undefined`가 되고, 검증 옵션에 `'none'` 허용이 겹친 설정 오류**였습니다. 즉 최신 JWT 라이브러리를 올바르게 쓰면 기본 방어가 동작하지만, 헤더의 `alg`를 읽어 검증 분기를 타는 구조 자체가 구버전·설정 실수·커스텀 검증기에서 사고 여지를 남깁니다. 반면 PASETO v4는 접두사 변경, 본문 1바이트 변조, `implicit assertion` 불일치 6개 케이스 모두에서 키와 함수 시그니처 수준으로 즉시 예외(`PasetoTokenInvalid`, `PasetoDecryptionFailed`, `PasetoSignatureInvalid`)를 던졌습니다.

### 실험 3: 로그아웃 직후 API 응답과 저장소 조회 홉 실측

세 번째로 로컬 HTTP 서버 2대(API 서버 + 스토어/인트로스펙션 서버)를 띄워 4가지 방식 모두 `로그인(200) → 보호 API(200) → 로그아웃(200) → 동일 자격 증명으로 보호 API 재호출` 시퀀스를 실행했습니다.

| 인증 방식 | 로그아웃 전 API | 로그아웃 직후 동일 자격 증명 재호출 | 보호 API 1회당 저장소/인증서버 조회 |
| :--- | :---: | :---: | :---: |
| **JWT (HS256, 무상태)** | `200 OK` | **`200 OK` (차단 실패)** | **0회** |
| **PASETO `v4.local` (무상태)** | `200 OK` | **`200 OK` (차단 실패)** | **0회** |
| **Opaque Token + `/oauth/introspect`** | `200 OK` | **`401 Unauthorized` (`{"active":false}`)** | **1회** |
| **서버 세션 쿠키 + 스토어** | `200 OK` | **`401 Unauthorized`** | **1회** |

결과는 직관적입니다. **포맷을 JWT에서 PASETO `v4.local`로 바꿔도 무상태 오프라인 검증을 유지하는 한 로그아웃 직후 `200 OK`로 통과하는 문제는 똑같이 남습니다.** 반면 Opaque Token과 서버 세션은 저장소에서 삭제하는 즉시 다음 요청부터 `401 Unauthorized`로 차단되었고, 그 대가로 보호 API 1회당 저장소 또는 Introspection 엔드포인트 조회가 정확히 1회 발생했습니다.

> 본 실험의 상태 저장소는 로컬 환경에 Docker/Redis가 설치되어 있지 않아 별도 로컬 HTTP 프로세스(`node:http` 인메모리 `Map`)로 네트워크 홉 횟수와 삭제 직후 `401` 동작을 검증했습니다. 프로덕션 Redis의 실제 네트워크 RTT나 클러스터 장애 시 지연은 이 실험에서 측정하지 않았습니다.
{: .prompt-warning }

### 실험 4: BFF 쿠키 경계, 내부 Bearer 주입, CSRF 차단 확인

마지막으로 로컬 BFF 프록시 서버와 다운스트림 API 서버를 분리해 띄우고 네 가지 동작을 확인했습니다.

1. **로그인 응답 격리**: `POST /bff/login` 응답에 `Set-Cookie: bff_sid=<REDACTED>; HttpOnly; SameSite=Lax; Path=/` 헤더가 설정되었고, 응답 JSON에는 `access_token`이 전혀 포함되지 않았습니다(로컬 HTTP `127.0.0.1` 환경이라 `Secure` 속성은 생략했으며 프로덕션 HTTPS에서는 `Secure`를 반드시 추가해야 합니다).
2. **내부 Bearer 주입**: 브라우저 역할 클라이언트가 쿠키만으로 `GET /bff/api/me`를 호출하자 BFF가 서버 메모리의 Access Token을 꺼내 `Authorization: Bearer eyJ...` 헤더로 주입했고, 다운스트림 API가 `200 OK`를 반환했습니다.
3. **CSRF 방어**: 상태 변경 요청인 `POST /bff/api/orders`는 `X-CSRF-Token` 헤더가 없거나(`403`) 세션 값과 불일치(`403`)하면 차단하고, 일치할 때만 `200 OK`로 다운스트림에 전달했습니다.
4. **즉시 폐기**: `POST /bff/logout` 호출 직후 동일한 쿠키로 `GET /bff/api/me`를 재요청하자 즉시 `401 Unauthorized`로 차단되었습니다.

## 4. 아키텍처별 선택 기준과 하이브리드 패턴

실무에서 어떤 인증 방식을 고를지는 네 가지 축으로 좁혀집니다. **클라이언트 유형(브라우저 SPA / 네이티브 모바일 / M2M)**, **즉시 폐기 강도**, **서비스 토폴로지(모놀리스 / 단일 팀 MSA / 멀티 벤더 OAuth2)**, 그리고 **표준·생태계 호환성**입니다.

| 서비스 시나리오 | 권장 방식 | 선택 이유 | 주의할 운영 비용 |
| :--- | :--- | :--- | :--- |
| **단일 모놀리스 또는 팀 내부 웹 앱** | **서버 세션 (Spring Session + Redis)** | 즉시 로그아웃·권한 회수가 기본이고, 토큰 갱신·블랙리스트 복잡도가 없음 | Redis 고가용성 구성, CSRF 방어 |
| **브라우저 SPA + 다수 백엔드 API** | **BFF + 내부 단수명 JWT(또는 PASETO)** | 브라우저에서 토큰을 완전히 제거(RFC 10017)하면서 내부 API는 무상태 검증 유지 | BFF 프록시 운영, BFF 세션 스토어 및 CSRF 관리 |
| **네이티브 모바일 + 자체 MSA** | **Opaque Token(외부) + Phantom Token(내부)** 또는 **짧은 JWT + RTR** | 외부 노출 토큰의 즉시 폐기·비노출과 내부 서비스 간 무상태 확장을 동시에 확보 | API Gateway의 Introspection 캐시 TTL과 폐기 지연 균형 |
| **내부 서비스 간(M2M) 비표준 신뢰 경계** | **PASETO `v4.local` / `v4.public`** | `alg` 혼동 원천 차단, `v4.local` 기본 암호화, `assertion`으로 문맥 바인딩 | 외부 OIDC IdP·표준 게이트웨이 플러그인 호환성 부족 |
| **멀티 벤더 OAuth 2.0 / OIDC 연동 (Keycloak 등)** | **JWT(RFC 7519/8725) 또는 Opaque + Introspection** | JWKS 자동 키 로테이션, 표준 라이브러리·API Gateway 즉시 연동 | OIDC 로그아웃 후 잔존 토큰은 Back-Channel Logout·단수명 조합 필요 |

### 현업에서 자주 쓰는 두 가지 하이브리드 패턴

규모가 커지면 단일 방식 하나로 모든 구간을 덮으려다 오히려 복잡도가 폭발합니다. 이럴 때는 **외부 경계와 내부 경계의 토큰 역할을 분리**하는 하이브리드 패턴이 훨씬 실용적입니다.

첫 번째는 **Phantom Token 패턴**입니다. 외부 클라이언트(모바일 앱, 서드파티 API 소비자)에는 43바이트짜리 **Opaque Token**만 발급합니다. 요청이 API Gateway에 도착하면 게이트웨이가 인증 서버의 `/oauth/introspect`로 토큰을 검증하고, 유효한 경우에만 내부용 짧은 수명의 서명 토큰(JWT 또는 PASETO)으로 교환해 다운스트림 마이크로서비스에 전달합니다. 외부는 페이로드 비노출과 즉시 폐기 이점을 얻고, 내부 서비스 수십 개는 인증 서버를 매번 호출하지 않고 오프라인 서명 검증만 수행할 수 있습니다.

두 번째는 **BFF + 내부 토큰 조합**입니다. 웹 SPA 환경에서는 브라우저↔BFF 구간을 `HttpOnly; Secure; SameSite=Lax` 세션 쿠키로 고정하고, BFF↔내부 API 구간에서는 짧은 만료 시간(예: 5분)의 JWT나 Opaque Token을 사용합니다. 다중 서비스 환경에서 IdP 로그아웃을 각 BFF와 세션 스토어에 전파해야 한다면 [Keycloak 기반 OIDC Single Logout과 Back-Channel Logout](/posts/oidc-single-logout-back-channel-logout-keycloak/) 패턴을 함께 검토해야 합니다.

## 5. 각 대안을 쓰지 말아야 할 경우

어떤 대안이든 맞지 않는 아키텍처에 억지로 넣으면 기존 JWT보다 더 큰 운영 부채를 만듭니다. 도입을 피해야 할 네 가지 안티패턴을 명확히 구분해 두는 편이 안전합니다.

**단일 모놀리스 웹 서비스에 JWT + Redis 블랙리스트를 덧붙이지 마십시오.** "나중에 MSA로 갈 수도 있으니까"라는 이유로 모놀리스에 JWT를 도입한 뒤, 로그아웃과 권한 회수를 위해 Redis 블랙리스트·토큰 버전·RTR 경합 제어까지 구현하는 사례가 많습니다. 이미 매 요청마다 Redis를 조회하고 있다면 무상태의 이점은 사라졌고, 토큰 갱신 복잡도만 떠안은 상태입니다. 이런 환경에서는 Spring Session + Redis가 훨씬 단순하고 안전합니다.

**멀티 벤더 OAuth 2.0 / OIDC 환경에서 PASETO를 외부 표준 토큰으로 강제하지 마십시오.** Keycloak, Auth0, Okta, AWS Cognito 같은 범용 IdP와 API Gateway의 기본 플러그인은 대부분 JWT(JWKS)와 Opaque Token(RFC 7662)을 표준으로 지원합니다. 외부 파트너나 서드파티 SDK가 연동해야 하는 경계에 PASETO를 고집하면, 모든 클라이언트에 커스텀 검증기를 배포하고 키 로테이션 프로토콜까지 직접 만들어야 합니다. PASETO는 발급자와 검증자를 모두 우리 팀이 통제하는 내부 서비스 경계나 자체 인증 시스템에서 강점이 드러납니다.

**대규모 트래픽 API에 캐시 전략 없이 매 요청 Opaque Introspection을 직결하지 마십시오.** 실험 3에서 확인했듯 Opaque Token은 보호 API 1회당 인증 서버 조회 1회가 기본입니다. 초당 수천 건 이상의 트래픽이 몰리는 리소스 서버들이 모두 동기 HTTP로 IdP의 `/oauth/introspect`를 호출하면 인증 서버가 단일 병목이자 단일 장애점(SPOF)이 됩니다. Opaque Token을 고트래픽에 적용하려면 게이트웨이 계층의 짧은 TTL 캐시(예: 10~30초)나 Redis 직접 조회, 그리고 폐기 이벤트 푸시 전략을 함께 설계해야 합니다.

**네이티브 모바일 앱이나 M2M(Machine-to-Machine) API에 BFF 쿠키 패턴을 억지로 적용하지 마십시오.** BFF의 쿠키 경계는 브라우저의 `HttpOnly` 격리와 Same-Origin 정책을 활용하는 패턴입니다. 네이티브 모바일 앱은 OS 보안 저장소(Keychain, Android Keystore)에 토큰을 보관하고 PKCE(S256)를 적용하는 편이 자연스럽고, 서버 간 M2M 통신은 `client_credentials` 그랜트나 mTLS를 사용하는 것이 표준입니다.

## 6. 실무 도입 체크리스트와 참고 자료

JWT를 유지할지 대안으로 전환할지 결정하기 전에 다음 다섯 가지를 먼저 확인해 보시기 바랍니다.

- [ ] **즉시 폐기 요구 수준 정의**: 로그아웃·계정 정지·권한 변경이 "즉시(0초)" 반영되어야 하는가, 아니면 5분 이내의 짧은 만료 시간으로 허용 가능한가? 즉시 반영이 필수라면 무상태 JWT·PASETO 단독 구성은 제외합니다.
- [ ] **브라우저 노출 경계 확인**: 클라이언트가 브라우저 SPA라면 토큰이 JavaScript 런타임에 닿지 않도록 BFF(`HttpOnly; Secure; SameSite=Lax`) 도입을 우선 검토합니다.
- [ ] **페이로드 기밀성 필요 여부**: 토큰 내부에 외부로 노출되면 안 되는 내부 식별자나 민감 속성이 포함되는가? 그렇다면 JWS 대신 Opaque Token 또는 PASETO `v4.local`을 선택합니다.
- [ ] **외부 IdP·게이트웨이 호환성 검증**: Keycloak·Okta·API Gateway 등 기존 인프라가 JWKS(JWT)와 RFC 7662(Opaque) 외의 포맷을 지원하는지 먼저 확인합니다.
- [ ] **상태 저장소 장애 및 CSRF 방어 계획**: 서버 세션·BFF·Opaque Token을 선택했다면 Redis/IdP 장애 시 폴백 정책과, 쿠키 기반 상태 변경 엔드포인트의 CSRF 토큰 검증을 구현 체크리스트에 포함합니다.

### 참고 자료

{% linkpreview "https://www.rfc-editor.org/rfc/rfc7519" %}

{% linkpreview "https://www.rfc-editor.org/rfc/rfc8725" %}

{% linkpreview "https://www.rfc-editor.org/rfc/rfc7662" %}

{% linkpreview "https://www.rfc-editor.org/rfc/rfc10017" %}

{% linkpreview "https://github.com/paseto-standard/paseto-spec/blob/master/docs/01-Protocol-Versions/Version4.md" %}

{% linkpreview "https://docs.spring.io/spring-session/reference/http-session.html" %}
