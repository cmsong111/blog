---
title: 서비스별 JWT Payload 구조 비교와 토큰 설계 기준
description: "RFC 7519의 등록·공개·비공개 클레임 기준을 살펴보고, ChatGPT·Velog·OKKY의 실제 JWT Payload와 서명 방식을 비교해 실무 토큰 설계 기준을 정리합니다."
date: 2025-05-08 12:00:00 +0900
tags: [jwt, security, oauth2]
alt_url: /en/posts/jwt-payload-compare/
image:
  path: /assets/images/2025-05-07/jwt-thumbnail.png
---

> ChatGPT, Velog, OKKY에서 실제로 발급되는 JWT를 디코딩해 Payload 구조를 비교하고, 동아리 프로젝트의 토큰 설계에 반영할 기준을 정리합니다.

## JWT Payload 분류

JWT의 Payload에 담기는 값을 클레임(Claim)이라고 부르며, RFC 7519는 클레임을 세 가지로 분류합니다.

### 등록된 클레임(Registered Claims)
> 등록 Claim은 RFC 7519에 이름과 의미가 정의된 표준 Claim입니다. 모두 선택 사항이지만, 상호 운용성을 위해 용도에 맞게 사용하는 것이 권장됩니다.

| Claim Name | 설명           | 예시                                 |
| ---------- | -------------- | ------------------------------------ |
| iss        | JWT 발급자     | https://velog.io                     |
| sub        | JWT 주제       | access_token                         |
| aud        | JWT 사용처     | https://velog.io                     |
| exp        | 만료 시간      | 1747210103 (Unix Timestamp)          |
| nbf        | 사용 가능 시간 | 1747210103  (Unix Timestamp)         |
| iat        | 발급 시간      | 1747123703 (Unix Timestamp)          |
| jti        | JWT ID         | 123e4567-e89b-12d3-a456-426614174000 |

### 공개 클레임(Public Claims)

> 공개 Claim은 여러 서비스가 함께 사용할 수 있도록 공개적으로 정의하는 Claim입니다. <br>
> 다른 서비스와 이름이 충돌하지 않도록 IANA에 등록하거나 URI 형태의 Claim Name을 사용합니다.

| Claim Name                    | 설명          | 예시                                                 |
| ----------------------------- | ------------- | ---------------------------------------------------- |
| "https://example.com/profile" | 사용자 프로필 | { "email": "test@test.com", "email_verified": true } |
| "https://example.com/auth"    | 사용자 인증   | { "user_id": "user-HN29fn12dcj2skw9" }               |

### 비공개 클레임(Private Claims)

> 비공개 Claim은 토큰을 주고받는 당사자끼리만 합의해 사용하는 Claim입니다. 이름 충돌 가능성을 감수하는 대신 짧고 간단하게 정의할 수 있습니다.

| Claim Name | 설명        | 예시   |
| ---------- | ----------- | ------ |
| "user_id"  | 사용자 ID   | 100000 |
| "roles"    | 사용자 권한 | "101"  |

> 고유값처럼 보이는 값과 개인정보는 수정하거나 가려 두었습니다.
{: .prompt-info }

## ChatGPT

ChatGPT의 Access Token은 여러 리소스 서버와 외부 클라이언트가 얽힌 OAuth 2.0 / OIDC 환경을 전제로 설계된 형태를 보여 줍니다. 헤더에 비대칭 서명 알고리즘(`RS256`)과 키 식별자(`kid`)를 함께 두어, 검증 서버가 비밀키를 공유받지 않고도 발급자가 공개한 공개키 목록(JWKS)에서 해당 키를 찾아 서명을 검증할 수 있습니다.

### Access Token

```json
{
  "alg": "RS256",
  "kid": "19344e65-bbc9-44d1-a9d0-f957b079bd0e",
  "typ": "JWT"
}
```

```json
{
  "aud": [
    "https://api.openai.com/v1"
  ],
  "client_id": "app_X8zY6vW2fj128rhSH2E7nK1jL5gH",
  "exp": 1748022144,
  "https://api.openai.com/auth": {
    "user_id": "user-HN29fn12dcj2skw9"
  },
  "https://api.openai.com/profile": {
    "email": "user@example.com",
    "email_verified": true
  },
  "iat": 1747158143,
  "iss": "https://auth.openai.com",
  "jti": "d6241dcd-259a-4158-ac5b-2c3c12968b62",
  "nbf": 1747158143,
  "pwd_auth_time": 1743693952591,
  "scp": [
    "openid",
    "email",
    "profile",
    "offline_access",
    "model.request",
    "model.read",
    "organization.read",
    "organization.write"
  ],
  "session_id": "authsess_AhQ5wmSEPI5pfGgudYbG13c4",
  "sub": "google-oauth2|981249867123987"
}
```

Payload에는 발급자(`iss`), 사용처(`aud`), 유효 시작·만료 시각(`nbf`, `exp`), 고유 식별자(`jti`) 같은 등록 클레임이 고르게 들어 있습니다. 권한은 단순 역할 문자열 대신 `scp` 배열로 세분화되어 있고, 사용자 프로필과 내부 식별자는 `https://api.openai.com/...` URI 네임스페이스 아래 묶어 다른 서비스의 클레임 이름과 충돌하지 않도록 분리했습니다. 다만 `kid` 헤더 자체는 검증자가 신뢰하는 공개키 집합에서 키를 고르는 힌트일 뿐이므로, 실제 검증 단계에서는 허용된 알고리즘(`alg`), `iss`, `aud`, 만료 시간을 고정 정책으로 반드시 확인해야 합니다.

## Velog

Velog는 단일 서비스 내부에서 토큰을 발급하고 검증하는 구조에 맞춰 훨씬 간결한 `HS256` 대칭키 토큰을 사용합니다. Access Token과 Refresh Token 모두 같은 서명 알고리즘을 쓰되, `sub` 클레임에 `"access_token"`과 `"refresh_token"`을 넣어 토큰 용도를 명시적으로 구분한 점이 특징입니다.

### Access Token

```json
{
  "alg": "HS256",
  "typ": "JWT"
}
```

```json
{
  "user_id": "3cc6dd1b-def8-4323-8e05-217fb6f79fb4",
  "iat": 1747123703,
  "exp": 1747210103,
  "iss": "velog.io",
  "sub": "access_token"
}
```

### Refresh Token

```json
{
  "alg": "HS256",
  "typ": "JWT"
}
```

```json
{
  "user_id": "aff46ade-e5e5-4f22-8794-c3948974726d",
  "token_id": "c798e49a-8236-4157-a5b3-5bcb2ea4228c",
  "iat": 1746635394,
  "exp": 1749227394,
  "iss": "velog.io",
  "sub": "refresh_token"
}
```

Access Token에 권한이나 프로필 정보를 싣지 않고 UUID 형태의 `user_id`만 담았기 때문에 헤더 크기가 작고 내부 사용자 수가 외부로 드러나지 않습니다. Refresh Token에는 별도의 `token_id`를 추가해 두었는데, 서버가 이 식별자를 DB나 Redis에 저장해 두면 특정 기기의 Refresh Token만 골라 폐기하거나 재사용 여부를 추적하는 기준 키로 활용할 수 있습니다.

## OKKY

OKKY는 `HS512` 대칭키 서명을 사용하며, Access Token에 `userId`, `avatarId`, `personId`, `roles`처럼 요청 처리에 자주 참조되는 값을 함께 실어 두었습니다. 발급자(`iss`)나 토큰 종류를 구분하는 `sub` 클레임은 생략되어 있습니다.

### Access Token

```json
{
  "alg": "HS512"
}
```

```json
{
  "userId": 100000,
  "avatarId": 196433,
  "personId": 210147,
  "roles": "101",
  "iat": 1747206444,
  "exp": 1747210044
}
```


### Refresh Token

```json
{
  "alg": "HS512"
}
```

```json
{
  "tokenId": "23d5351d-6d49-4f90-8514-cc3bd6455bd5",
  "userId": 100000,
  "iat": 1747206444,
  "exp": 1749798444
}
```

Access Token에 부가 식별자와 권한 코드를 넣어 두면 매 요청마다 사용자 테이블을 조회하지 않아도 되는 이점이 있습니다. 반대로 Refresh Token은 `tokenId`와 `userId`만 남겨 크기를 줄였습니다. 다만 Access Token에 `roles` 같은 가변 상태를 넣으면 권한이 변경된 뒤에도 `exp` 만료 전까지 옛 권한이 유지되므로, Access Token 수명을 짧게 잡아야 안전합니다.


## 서비스별 비교

| 항목 | ChatGPT | Velog | OKKY |
| :--- | :--- | :--- | :--- |
| 서명 알고리즘 | RS256 (비대칭키) | HS256 (대칭키) | HS512 (대칭키) |
| 키 식별자(`kid`) | 있음 | 없음 | 없음 |
| 사용자 식별 | `sub` + 공개 클레임 | `user_id` (UUID) | `userId` (숫자) |
| 권한 정보 | `scp` 배열 | 없음 | `roles` |
| 토큰 종류 구분 | 별도 발급 체계 | `sub`로 구분 | Refresh에 `tokenId` |
| 발급자(`iss`) | 있음 | 있음 | 없음 |

비교해 보면 몇 가지 설계 트레이드오프가 뚜렷하게 드러납니다.

- **대칭키(HMAC) vs 비대칭키(RSA/ECDSA)**: 단일 백엔드 서버가 토큰을 직접 발급하고 검증한다면 `HS256`이나 `HS512`가 구현과 운영 모두 단순합니다. 반면 API 게이트웨이와 여러 마이크로서비스가 토큰을 각자 검증해야 하는 구조에서는 대칭키를 공유하는 순간 모든 검증 서버가 토큰 위조 권한까지 갖게 됩니다. 이 경우에는 ChatGPT처럼 `RS256`과 `kid`를 조합해 발급 서버만 개인키를 보관하고, 검증 서버는 공개키로만 확인하는 편이 키 교체(rotation)와 권한 분리에 유리합니다.
- **클레임 최소화 vs DB 조회 절감**: Payload에 권한(`scp`, `roles`)이나 프로필 정보를 많이 담을수록 요청당 DB 조회는 줄어들지만, 모든 HTTP 요청 헤더 크기가 커지고 권한 회수·프로필 변경이 `exp` 전까지 반영되지 않는 지연 구간이 생깁니다. 반대로 Refresh Token은 재발급 시점에만 쓰이므로 Velog와 OKKY처럼 사용자 식별자와 토큰 ID만 남기는 편이 안전합니다.
- **식별자 노출**: OKKY는 순차적인 숫자 ID를 그대로 담고 있습니다. Payload는 Base64URL 인코딩일 뿐 암호화가 아니므로, 누구나 디코딩해 내부 ID 규모나 가입 순서를 짐작할 수 있습니다.

### 언제 무상태 JWT를 쓰지 말아야 하는가

JWT Payload를 아무리 깔끔하게 설계해도, **무상태(Stateless) JWT 자체가 항상 최선은 아닙니다**. 관리자가 문제 계정을 즉시 차단하거나, 비밀번호 변경 직후 모든 기기의 세션을 곧바로 끊어야 하는 서비스에서는 만료 시간(`exp`)이 남았더라도 토큰을 즉시 무효화할 수 있어야 합니다. 결국 Redis에 토큰 버전이나 블랙리스트를 두고 매 요청을 조회하게 된다면([Redis 기반 JWT 즉시 무효화 설계](/posts/stateless-jwt-instant-revocation-redis/) 참고), 순수 무상태의 장점이 크게 줄어듭니다. 단일 도메인 웹 애플리케이션이고 즉각적인 세션 제어가 핵심이라면 처음부터 서버 측 세션 쿠키를 쓰는 편이 구현 복잡도와 보안 위험 모두 낮습니다.

> JWT의 Payload는 서명으로 위·변조만 막을 뿐 내용은 누구나 읽을 수 있습니다. 이메일 같은 개인정보나 내부 시스템 정보는 꼭 필요한 경우가 아니면 담지 않아야 합니다.
{: .prompt-warning }

## 정리

ChatGPT의 토큰이 확장성을 가장 많이 고려한 구조라고 느꼈습니다. 비대칭키와 `kid`, 범위(`scp`) 기반 권한까지 갖추고 있어 외부 API 서버가 독립적으로 토큰을 검증할 수 있습니다.

그동안 동아리 프로젝트에서는 Refresh Token을 크게 신경 쓰지 않고 Access Token의 `exp`만 길게 설정했습니다. Velog처럼 Refresh Token에는 재발급에 필요한 최소 정보만 담고, 토큰 ID로 폐기할 수 있게 발급하는 편이 훨씬 안전하다는 것을 배웠습니다. 다음 토큰 설계 때는 아래 항목을 먼저 점검하려고 합니다.

- [ ] Access Token의 만료 시간을 짧게 두고 Refresh Token으로 재발급하는가?
- [ ] Refresh Token에 토큰 ID(`jti` 등)를 넣어 개별 폐기가 가능한가?
- [ ] Payload에 개인정보나 순차 ID 같은 내부 정보가 노출되지 않는가?
- [ ] 여러 서버가 검증해야 한다면 비대칭키와 `kid` 기반 키 교체를 고려했는가?

{% linkpreview "https://datatracker.ietf.org/doc/html/rfc7519" %}

{% linkpreview "https://datatracker.ietf.org/doc/html/rfc9700" %}
