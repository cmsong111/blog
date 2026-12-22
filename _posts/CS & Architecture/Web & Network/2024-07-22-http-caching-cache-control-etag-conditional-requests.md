---
title: "ETag로 304를 받는 조건과 CDN 캐시의 만료 시점"
description: "Cache-Control의 max-age·s-maxage·no-cache·no-store 의미 차이와 ETag 기반 304 조건부 요청, CDN 캐시 계층과 Spring 백엔드 적용 시 주의사항을 정리합니다."
date: 2024-07-22 12:00:00 +0900
tags: [networking, caching, cdn, performance, rest-api]
alt_url: /en/posts/http-caching-cache-control-etag-conditional-requests/
mermaid: true
---

> HTTP 캐싱은 브라우저와 CDN에 응답을 재사용해 지연 시간과 오리진 부하를 줄이는 표준 메커니즘입니다. RFC 9111 기준 `Cache-Control` 디렉티브, `ETag` 조건부 요청, Spring Boot 적용 시 트레이드오프와 운영 함정을 정리합니다.

> 기준 환경: **RFC 9111 (HTTP Caching)**, **Spring Boot 3.x / Kotlin 1.9 / Java 21**
{: .prompt-info }

## 브라우저 캐시와 CDN 공유 캐시의 2단 계층

HTTP 캐시는 저장 범위 기준으로 **사설 캐시(Private Cache)**와 **공유 캐시(Shared Cache)** 두 계층으로 동작합니다. 사설 캐시는 사용자 브라우저에 위치해 개인 응답을 단독 보관하며, 공유 캐시는 CDN 엣지나 리버스 프록시에 위치해 다수 사용자가 동일 리소스의 캐시 사본을 함께 사용합니다.

브라우저 캐시가 적중하면 네트워크 요청 자체가 생략되고, 만료되더라도 CDN이 응답하면 오리진 서버와 DB까지 트래픽이 도달하지 않습니다. 다만 캐시에는 **신선도(Freshness)와 성능 간 트레이드오프**가 따릅니다. TTL이 길면 오리진 부하는 줄지만 갱신 반영이 늦어지고, 짧으면 적중률이 떨어집니다. 따라서 리소스의 변경 주기와 개인화 여부에 따라 계층별 정책을 분리해야 합니다.

## Cache-Control 핵심 디렉티브 비교

`Cache-Control`은 시계 오차에 취약한 구 `Expires` 헤더를 대체하며, 상대 시간·저장 범위·재검증 규칙을 조합해 표현합니다.

| 디렉티브 | 대상 | 핵심 동작 | 주요 사용처 |
| :--- | :--- | :--- | :--- |
| `max-age=N` | 전체 | `N`초간 신선한 사본 재사용 | 정적 자산, 단기 조회 API |
| `s-maxage=N` | 공유 캐시 | CDN에서 `max-age` 덮어쓰기 | CDN 장기·브라우저 단기 캐싱 |
| `no-cache` | 전체 | **저장은 가능하나 재사용 전 검증 필요** | `index.html`, 동적 API |
| `no-store` | 전체 | **HTTP 캐시에 저장 금지** | 결제·토큰·개인 민감 응답 |
| `public` | 공유 캐시 | 공유 캐시 저장 명시 허용 | 공용 카탈로그·정적 파일 |
| `private` | 사설 캐시 | 공유 캐시에 저장 금지 | 마이페이지·개인화 API |
| `immutable` | 전체 | 신선한 동안 불필요한 재검증 생략 | 해시 포함 JS/CSS 번들 |
| `stale-while-revalidate=N` | 전체 | 만료 후 `N`초간 구버전 반환+비동기 갱신 | 지연 허용 피드·목록 |

`no-cache`는 사본을 저장할 수 있지만 재사용 전에 검증해야 한다는 뜻입니다. `ETag`나 `Last-Modified`가 없으면 조건부 요청에 쓸 검증자가 없으므로 원본 응답을 다시 받을 수 있습니다. `no-store`는 HTTP 캐시에 저장을 금지합니다.

`public, max-age=10, s-maxage=300`이면 공유 캐시가 판단하는 신선도 수명은 300초입니다. 브라우저가 10초 후 다시 요청해도 CDN 사본이 신선하면 원본 변경을 바로 보지 못할 수 있습니다. 브라우저는 CDN이 보낸 `Age`도 사본의 나이에 반영합니다. 즉시 반영이 필요한 배포에서 [Caffeine과 Redis의 캐시 무효화](/posts/caffeine-redis-two-tier-cache-pubsub-invalidation/)처럼 캐시 계층마다 무효화가 전달되는 시점을 구분해 봅니다.

## ETag와 조건부 요청의 304 동작 원리

GET·HEAD에서 현재 표현이 `If-None-Match`의 태그와 일치하면 응답은 본문 없는 `304 Not Modified`가 됩니다. `If-Modified-Since`를 함께 보냈다면 `If-None-Match`를 우선 평가합니다. 아래 그림은 브라우저 사본과 CDN 사본이 모두 만료되어 CDN이 오리진까지 재검증하는 흐름입니다.

```mermaid
sequenceDiagram
    participant C as 브라우저
    participant CDN as CDN 캐시
    participant O as 오리진

    Note over C,CDN: 캐시 만료 후 ETag 재검증
    C->>CDN: GET + If-None-Match W/"v1"
    CDN->>O: GET + If-None-Match W/"v1"
    O-->>CDN: 304 Not Modified
    CDN-->>C: 304 Not Modified (본문 0B)
```

- **Strong ETag (`"v42-9f86d08"`)**: 표현 바이트가 달라지면 값도 바뀌어야 합니다. 압축된 표현과 압축하지 않은 표현에는 서로 다른 강한 태그를 사용합니다. ETag를 넣는 `If-Range`와 쓰기 요청의 `If-Match`에는 강한 태그가 필요합니다.
- **Weak ETag (`W/"v42"`)**: 압축 차이 등으로 바이트는 달라도 의미론적으로 동등함을 뜻하며, `If-None-Match` 캐시 재검증에 충분히 활용할 수 있습니다.

## Spring Boot 적용과 ShallowEtagHeaderFilter 내부 동작

이 예제는 상품 버전과 응답 본문을 한 번의 조회로 가져옵니다. 버전을 따로 조회한 뒤 상품을 다시 읽으면 그 사이에 발생한 변경 때문에 태그와 본문의 버전이 어긋날 수 있습니다. `checkNotModified()`로 조건이 일치하면 본문 직렬화를 생략합니다.

```kotlin
// src/main/kotlin/com/example/catalog/ProductController.kt
package com.example.catalog

import java.util.concurrent.TimeUnit
import org.springframework.http.CacheControl
import org.springframework.http.ResponseEntity
import org.springframework.web.bind.annotation.GetMapping
import org.springframework.web.bind.annotation.PathVariable
import org.springframework.web.bind.annotation.RequestMapping
import org.springframework.web.bind.annotation.RestController
import org.springframework.web.context.request.WebRequest

@RestController
@RequestMapping("/api/products")
class ProductController(
    private val productQueryService: ProductQueryService,
) {
    @GetMapping("/{id}")
    fun getProduct(@PathVariable id: Long, webRequest: WebRequest): ResponseEntity<ProductResponse> {
        val product = productQueryService.findDetail(id)
        val etag = "W/\"product-$id-v${product.version}\""
        val cacheControl = CacheControl.maxAge(10, TimeUnit.SECONDS)
            .cachePublic()
            .sMaxAge(60, TimeUnit.SECONDS)

        if (webRequest.checkNotModified(etag)) {
            return ResponseEntity.status(304)
                .cacheControl(cacheControl)
                .build()
        }

        return ResponseEntity.ok()
            .cacheControl(cacheControl)
            .eTag(etag)
            .body(product)
    }
}
```

`ShallowEtagHeaderFilter`는 컨트롤러가 만든 응답 본문을 버퍼링한 뒤 해시로 태그를 계산합니다. 위 예제는 응답 직렬화를 피하지만 상품 조회는 여전히 실행합니다. 상품 버전을 더 가볍게 조회할 수 있다면 태그와 본문이 같은 스냅샷을 가리키도록 유지해야 합니다.

아래 명령은 로컬 예제를 실행한 뒤 첫 응답에서 받은 `ETag` 값을 사용합니다. `checkNotModified()`가 304에 ETag를 이미 쓰므로 304 분기에서 헤더를 다시 추가할 필요가 없습니다.

```bash
curl -i http://localhost:8080/api/products/42

# 첫 응답의 ETag 값으로 교체
curl -i -H 'If-None-Match: W/"product-42-v3"' http://localhost:8080/api/products/42
```

**로컬 HTTP 확인**. Spring Boot 3.5.16과 Spring Framework 6.2.19에서 같은 로직을 Java로 옮기고, 메모리의 테스트 상품으로 GET을 보냈습니다. 첫 응답은 200이었고 같은 태그를 보낸 다음 응답은 304였습니다. 304에서 `ETag`가 한 번만 전송되고 `Cache-Control`이 유지됐으며 응답 본문은 0바이트였습니다. 본문의 Kotlin 코드도 모의 서블릿 요청으로 200과 304 분기를 확인했습니다. CDN 흐름은 표준 동작을 설명한 도식입니다.

## 운영 환경에서 자주 발생하는 HTTP 캐싱 함정

> **주의**: 인증된 사용자의 개인화 응답에 `public`이나 `s-maxage`를 설정하면, CDN 공유 캐시가 A 사용자의 응답을 B 사용자에게 반환하는 심각한 개인정보 유출 사고로 이어집니다.
{: .prompt-warning }

1. **개인화 응답에 공유 캐시 오설정**: 세션 쿠키나 `Authorization` 기반 응답(`/api/me` 등)에는 반드시 `private, no-cache`를, 결제·토큰 등 민감 데이터에는 `no-store`를 명시해야 합니다.
2. **`Vary` 헤더 누락**: `Accept-Encoding`(gzip/br), `Accept-Language`, `Origin`에 따라 응답이 달라지는데 `Vary`가 빠지면 공유 캐시가 잘못된 압축 바디나 타 출처 CORS 헤더를 서빙합니다.
3. **해시 없는 정적 파일의 장기 `max-age`**: 이름이 고정된 `app.js`에 1년 캐시와 `immutable`을 걸면 배포 후에도 구버전이 실행됩니다. 장기 캐시는 콘텐츠 해시 파일명(`app.8f3a2c.js`)에만 쓰고, `index.html`은 `no-cache`로 분리해야 합니다.

프로덕션에 HTTP 캐시 헤더와 CDN 규칙을 반영하기 전에 아래 항목을 점검합니다.

- [ ] 개인화 응답에는 `private, no-cache`, 결제·토큰 등 민감 응답에는 `no-store`를 명시합니다.
- [ ] 응답이 압축·언어·`Origin`에 따라 달라지면 해당하는 `Vary` 헤더를 빠짐없이 추가합니다.
- [ ] 버전 기반 `ETag`와 `checkNotModified()`를 조합해 일치 시 응답 직렬화 비용을 줄입니다.
- [ ] `immutable`은 콘텐츠 해시가 붙은 정적 파일에만 적용하고 `index.html`은 `no-cache`로 분리합니다.

## 참고 자료

{% linkpreview "https://httpwg.org/specs/rfc9111.html" %}

{% linkpreview "https://developer.mozilla.org/en-US/docs/Web/HTTP/Guides/Caching" %}

- [Spring Framework - HTTP Caching](https://docs.spring.io/spring-framework/reference/web/webmvc/mvc-caching.html)
- [RFC 9110 - HTTP validators](https://www.rfc-editor.org/rfc/rfc9110.html#section-8.8)
- [RFC 8246 - Immutable responses](https://www.rfc-editor.org/rfc/rfc8246.html)
