---
title: "POST 재시도와 CORS 프리플라이트에서 확인할 것"
description: "HTTP 메서드의 안전성과 멱등성 구분을 통한 안전한 재시도 설계, 브라우저 동일 출처 정책(SOP)과 CORS 프리플라이트(OPTIONS) 동작 및 인증 쿠키 주의사항을 정리합니다."
date: 2024-07-29 12:00:00 +0900
tags: [networking, rest-api, security, frontend]
alt_url: /en/posts/http-idempotency-and-cors-preflight-mechanics/
mermaid: true
---

> 안전한 API 재시도 전략을 세우려면 HTTP 메서드의 안전성과 멱등성을 구분해야 하며, 웹 클라이언트 연동 시 브라우저 SOP와 CORS 프리플라이트를 정확히 이해해야 합니다. RFC 9110과 Fetch Standard 기준 동작 원리와 Spring Security 6 적용 시 주의사항을 정리합니다.

> 기준 환경: **RFC 9110 (HTTP Semantics)**, **Fetch Standard (CORS)**, **Spring Boot 3.x / Spring Security 6 / Kotlin 1.9**
{: .prompt-info }

## 안전성(Safe)과 멱등성(Idempotent)의 정확한 구분

RFC 9110에서 안전한 메서드는 클라이언트가 리소스 변경을 요청하지 않는 메서드입니다. 멱등성은 같은 요청을 반복해도 의도한 서버 효과가 한 번 보냈을 때와 같다는 뜻입니다. 요청 로그처럼 부수적으로 발생하는 처리는 매 호출마다 달라질 수 있습니다.

주의할 점은 멱등성이 **"응답 상태 코드나 바디가 매번 같음"을 뜻하지 않는다**는 것입니다. `DELETE /api/orders/10`을 처음 호출하면 `204 No Content`, 재호출하면 `404 Not Found`가 반환되어도 주문 10번이 삭제된 최종 상태는 동일하므로 멱등합니다.

| 메서드 | 안전성(Safe) | 멱등성(Idempotent) | 실무 설계 비고 |
| :--- | :---: | :---: | :--- |
| `GET` | O | O | 조회 전용, 상태 변경 로직 금지 |
| `HEAD` | O | O | 바디 없이 메타데이터 헤더만 조회 |
| `PUT` | X | O | 리소스 전체를 지정한 상태로 덮어쓰기 |
| `DELETE` | X | O | 리소스 제거(재호출 시 404여도 상태 동일) |
| `POST` | X | X | 생성·결제 등 반복 호출 시 중복 발생 |
| `PATCH` | X | X | 부분 수정, 증감 연산(`+1000`) 가능해 스펙상 비멱등 |

## 타임아웃 재시도와 Idempotency-Key 패턴

클라이언트에서 읽기 타임아웃(`ReadTimeout`)이 발생하면 서버가 이미 트랜잭션을 커밋했는지 알 수 없습니다. `GET`·`PUT`·`DELETE`는 멱등하므로 지수 백오프로 안전하게 재시도할 수 있지만, `POST` 결제·주문 요청을 무작정 재시도하면 중복 결제가 발생합니다.

재시도를 지원하는 API라면 하나의 작업에 동일한 `Idempotency-Key`를 사용합니다. 아래는 결제 API가 이 헤더를 지원한다고 가정한 요청 예시입니다. IETF 초안은 따옴표로 감싼 Structured Field 문자열을 제안하며, 실제 호출에서는 해당 API가 문서화한 형식을 따릅니다.

```bash
curl -i -X POST https://api.example.com/api/payments \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer <ACCESS_TOKEN>" \
  -H 'Idempotency-Key: "9b1deb4d-3b7d-4bad-9bdd-2b0d7b3dcb6d"' \
  -d '{"orderId": "ORD-20240729-01", "amount": 25000}'
```

서버는 키의 범위와 요청 내용을 함께 확인하고, 같은 작업이 동시에 두 번 실행되지 않도록 처리합니다. IETF 초안은 앞선 요청을 처리 중이면 `409 Conflict`, 같은 키에 다른 요청 본문을 보내면 `422 Unprocessable Content`를 제안합니다. 작업이 이미 완료됐으면 저장한 결과를 돌려줄 수 있습니다. 키 보관 기간과 만료 후에 도착한 재시도의 처리 방식은 API 계약에 명시합니다.

## 동일 출처 정책(SOP)과 CORS 프리플라이트 동작 원리

브라우저의 **동일 출처 정책(SOP)**은 **Scheme + Host + Port** 세 요소가 모두 일치할 때만 동일 출처로 인정하며, 다른 출처의 응답 읽기를 차단합니다. **CORS**는 서버가 응답 헤더로 교차 출처 접근을 명시적으로 허가하는 표준이며 두 경로로 동작합니다.

- **단순 요청(Simple Request)**: `GET`/`HEAD`/`POST` 메서드, 안전 헤더, `Content-Type`이 `application/x-www-form-urlencoded`·`multipart/form-data`·`text/plain` 중 하나일 때 사전 요청 없이 바로 본 요청을 전송합니다.
- **프리플라이트 요청(Preflight Request)**: `application/json`, `Authorization` 헤더, `PUT`/`DELETE` 메서드를 쓰는 대부분 REST API는 본 요청 전 브라우저가 `OPTIONS` 예비 요청으로 서버 허가를 먼저 확인합니다.

```mermaid
sequenceDiagram
    participant Browser as 브라우저
    participant Security as Spring Security
    participant API as API 컨트롤러

    Browser->>Security: OPTIONS /api/orders + Origin
    Note over Browser,Security: Access-Control-Request-Method: POST<br/>Access-Control-Request-Headers: authorization, content-type, idempotency-key
    Security-->>Browser: 200 OK + Access-Control-Allow-Origin
    Note over Browser,Security: Access-Control-Allow-Methods: POST allowed<br/>Access-Control-Allow-Headers: requested headers allowed

    Note over Browser,Security: 프리플라이트 통과 후 본 요청 전송
    Browser->>Security: POST /api/orders + Authorization
    Security->>API: 인증 통과 후 전달
    API-->>Security: 201 Created
    Security-->>Browser: 201 Created + Access-Control-Allow-Origin
```

그림은 인증과 주문 생성이 구현된 API에서 가능한 흐름입니다. 프리플라이트가 유발하는 추가 RTT는 서버가 `Access-Control-Max-Age` 헤더를 내려 브라우저에 캐시해 줄일 수 있습니다(브라우저 상한: Chromium 7,200초, Firefox 86,400초).

## Spring Security 6 필터 체인과 CORS 설정 구현

Spring MVC의 `@CrossOrigin`이나 `WebMvcConfigurer`만 설정했을 때 프리플라이트 `OPTIONS` 요청이 `401`/`403`으로 막히는 이유는 필터 실행 순서 때문입니다. 교차 출처 프리플라이트에는 `Authorization` 헤더와 세션 쿠키가 실리지 않습니다. 이 요청이 CORS 처리보다 먼저 인증을 요구하는 필터를 만나면 `401`이나 `403`을 받을 수 있습니다.

`http.cors {}`와 `CorsConfigurationSource`를 등록하면 `CorsFilter`가 인증 필터보다 **앞선 순서**에 배치되어 `DefaultCorsProcessor`가 프리플라이트를 먼저 검증·응답합니다.

```kotlin
// src/main/kotlin/com/example/security/SecurityConfig.kt
package com.example.security

import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Configuration
import org.springframework.security.config.annotation.web.builders.HttpSecurity
import org.springframework.security.config.annotation.web.configuration.EnableWebSecurity
import org.springframework.security.web.SecurityFilterChain
import org.springframework.web.cors.CorsConfiguration
import org.springframework.web.cors.UrlBasedCorsConfigurationSource

@Configuration(proxyBeanMethods = false)
@EnableWebSecurity
class SecurityConfig {

    @Bean
    fun securityFilterChain(
        http: HttpSecurity,
        corsConfigurationSource: UrlBasedCorsConfigurationSource,
    ): SecurityFilterChain {
        http
            .cors { it.configurationSource(corsConfigurationSource) }
            .csrf { it.disable() } // 순수 Bearer 토큰 기반 Stateless API 기준
            .authorizeHttpRequests { auth ->
                auth.requestMatchers("/api/public/**").permitAll()
                    .anyRequest().authenticated()
            }
        return http.build()
    }

    @Bean
    fun corsConfigurationSource(): UrlBasedCorsConfigurationSource {
        val config = CorsConfiguration().apply {
            allowedOrigins = listOf("https://app.example.com")
            allowedMethods = listOf("GET", "POST", "PUT", "DELETE", "OPTIONS")
            allowedHeaders = listOf("Authorization", "Content-Type", "Idempotency-Key")
            allowCredentials = false
            maxAge = 3600L
        }
        return UrlBasedCorsConfigurationSource().apply {
            registerCorsConfiguration("/api/**", config)
        }
    }
}
```

예제는 CORS 설정을 보여줍니다. 프런트엔드가 Bearer 토큰을 `Authorization` 헤더에 직접 넣는 경우 해당 헤더 이름을 허용 목록에 넣습니다. 실제 본 요청을 인증하려면 OAuth 2.0 리소스 서버 등의 인증 설정과 API 컨트롤러가 필요합니다. 아래 명령은 서버의 프리플라이트 응답 헤더를 확인합니다.

```bash
curl -i -X OPTIONS http://localhost:8080/api/orders \
  -H "Origin: https://app.example.com" \
  -H "Access-Control-Request-Method: POST" \
  -H "Access-Control-Request-Headers: Authorization, Content-Type, Idempotency-Key"
```

**로컬 브라우저 확인**. Spring Boot 3.5.16과 Spring Security 6.5.11에서 같은 필터 구성을 Java로 옮겼습니다. Chromium 156에서 서로 다른 로컬 포트에 페이지와 테스트 API를 띄워 요청했습니다. `OPTIONS`는 공개 경로와 보호 경로에서 모두 200이었습니다. 뒤이은 `POST`는 공개 테스트 경로에서 201, Bearer 인증기를 연결하지 않은 보호 경로에서 403이었습니다. 본문의 Kotlin 설정은 모의 서블릿으로 허용 출처와 `Authorization` 헤더를 별도로 확인했습니다. 결제 `curl`은 헤더 형식 예시입니다.

## 실무에서 자주 겪는 CORS 보안 및 운영 함정

> **주의**: CORS는 **브라우저 보호 정책**이지 서버 방화벽이 아닙니다. `curl`, Postman, 서버 간 호출에는 적용되지 않으므로 인증·인가나 CSRF 방어를 CORS로 대체할 수 없습니다.
{: .prompt-warning }

1. **쿠키와 와일드카드 출처**. 브라우저 요청이 `credentials: "include"` 모드라면 응답에 명시적인 `Access-Control-Allow-Origin`과 `Access-Control-Allow-Credentials: true`가 필요합니다. 스크립트에서 `Authorization` 헤더를 추가하는 것만으로 이 모드가 활성화되지는 않습니다.
2. **쿠키 인증과 CSRF 방어 혼동**: `POST` 단순 요청은 프리플라이트 없이 서버에 도달할 수 있습니다. 쿠키 세션 인증이라면 `SameSite` 속성과 CSRF 토큰 검증을 반드시 병행해야 합니다.
3. **리버스 프록시와 백엔드의 중복 CORS 헤더**: Nginx와 Spring Boot 양쪽에서 모두 `Access-Control-Allow-Origin`을 추가하면 값이 중복되어 브라우저가 즉시 차단합니다. CORS 헤더 부여는 게이트웨이나 백엔드 중 **단일 계층**으로 일원화해야 합니다.

API 재시도와 CORS 설정을 운영 환경에 반영하기 전에 아래 항목을 점검합니다.

- [ ] 자동 재시도는 멱등 메서드(`GET`, `PUT`, `DELETE`) 또는 `Idempotency-Key`가 적용된 `POST` 엔드포인트로 제한합니다.
- [ ] 저장한 멱등 키에 요청 본문 일치 검증과 만료 TTL을 함께 설정합니다.
- [ ] 프리플라이트 `OPTIONS` 요청이 인증 필터에 막히지 않도록 `SecurityFilterChain`의 `http.cors {}`로 CORS를 연결합니다.
- [ ] CORS 응답 헤더는 게이트웨이와 백엔드 중 단일 계층에서만 내려 중복 헤더 차단을 방지합니다.

## 참고 자료

{% linkpreview "https://developer.mozilla.org/en-US/docs/Web/HTTP/Guides/CORS" %}

{% linkpreview "https://httpwg.org/specs/rfc9110.html" %}

- [WHATWG Fetch Standard - CORS](https://fetch.spec.whatwg.org/#http-cors-protocol)
- [Spring Security Reference - CORS](https://docs.spring.io/spring-security/reference/servlet/integrations/cors.html)
- [IETF Internet-Draft - The Idempotency-Key HTTP Header Field](https://datatracker.ietf.org/doc/draft-ietf-httpapi-idempotency-key-header/)
