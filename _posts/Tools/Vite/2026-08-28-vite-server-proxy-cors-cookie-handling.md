---
title: "Vite server.proxy 설정을 활용한 로컬 CORS 해결 및 인증 쿠키 포워딩"
description: "Vite 개발 서버의 server.proxy로 로컬 CORS와 SameSite 인증 쿠키 누락을 해결하고, 대안(CORS 허용·Nginx 프록시) 비교와 proxyRes 훅의 Set-Cookie 재작성 기법을 정리합니다."
date: 2026-08-28 12:00:00 +0900
tags: [vite, dev-server, networking, security]
alt_url: /en/posts/vite-server-proxy-cors-cookie-handling/
mermaid: true
---

> 로컬 개발 환경에서 Vite(`localhost:5173`)와 백엔드 API(`localhost:8080`)를 함께 띄우면 같은 `localhost`라도 포트가 달라 동일 출처 정책(SOP)과 쿠키 저장 규칙에 부딪힙니다. 이 글에서는 Vite `server.proxy`의 동작 원리와 대안 비교, `changeOrigin`·`rewrite`·`ws` 옵션, 그리고 `configure` 훅으로 `Set-Cookie` 헤더를 로컬 환경에 맞게 정제하는 방법을 정리합니다.

---

## 1. 배경: 로컬 개발 환경의 CORS와 인증 쿠키 분리 이해

프론트엔드와 백엔드를 별도 프로세스로 실행하는 로컬 개발 환경에서는 보통 다음 구성을 사용합니다.

- **프론트엔드 (Vite Dev Server)**: `http://localhost:5173`
- **백엔드 API 서버 (Spring Boot / Express)**: `http://localhost:8080`

브라우저는 보안을 위해 **동일 출처 정책(Same-Origin Policy, SOP)**을 적용합니다. 출처(Origin)는 프로토콜, 호스트, 포트의 조합이므로 `http://localhost:5173`과 `http://localhost:8080`은 호스트명이 같아도 서로 다른 출처로 취급됩니다.

여기서 실무자가 자주 혼동하는 지점은 **CORS 검사와 쿠키 저장·전송 규칙이 별개**라는 점입니다.

1. **CORS 제약**: 백엔드에 `Access-Control-Allow-Origin` 및 `Access-Control-Allow-Credentials` 헤더가 없거나 `OPTIONS` 프리플라이트(Preflight)가 거부되면 브라우저가 응답을 차단합니다.
2. **인증 쿠키(`Set-Cookie`) 제약**: 쿠키는 포트 속성이 없기 때문에 `localhost`의 두 포트는 같은 사이트(Same-Site)로 취급되기도 하지만, 백엔드가 `Domain=.backend.internal`처럼 배포 전용 도메인을 지정하거나 HTTP 로컬 환경에서 `Secure` 플래그를 붙이면 브라우저는 CORS를 허용해 두었더라도 쿠키를 저장하거나 전송하지 않습니다.

로컬 개발 편의를 위해 백엔드 코드에 임시 CORS 예외를 추가하는 대신, **Vite 개발 서버를 리버스 프록시로 두어 브라우저가 단일 출처(`localhost:5173`)와만 통신하도록 맞추는 방식**이 프로덕션 게이트웨이 구조와도 잘 맞습니다.

---

## 2. Vite `server.proxy` 동작 원리와 대안 비교

Vite 개발 서버는 내부적으로 `connect` 미들웨어와 `http-proxy` 라이브러리를 조합해 지정된 경로 패턴을 백엔드로 중계합니다.

```mermaid
sequenceDiagram
    autonumber
    actor Browser as 브라우저 (5173)
    participant Vite as Vite Dev Server (5173)
    participant Backend as 백엔드 API (8080)
    Note over Browser,Vite: 브라우저는 단일 출처(localhost:5173)로 인식
    Browser->>Vite: GET /api/v1/users/me (Cookie)
    Note over Vite: 경로 매칭·rewrite·changeOrigin
    Vite->>Backend: GET /v1/users/me (Host: 8080)
    Backend-->>Vite: 200 OK (Set-Cookie)
    Note over Vite: proxyRes 훅으로 Set-Cookie 정제
    Vite-->>Browser: 200 OK (Set-Cookie: Path=/; SameSite=Lax)
```

브라우저 입장에서는 모든 요청이 `localhost:5173`으로 향하므로 CORS 프리플라이트가 발생하지 않습니다. 다만 로컬 통합 방식에는 여러 선택지가 있으므로 프로젝트 구조에 따라 적합한 방식을 골라야 합니다.

| 비교 항목 | Vite `server.proxy` | 백엔드 CORS 직접 허용 | 로컬 Nginx 리버스 프록시 |
| :--- | :--- | :--- | :--- |
| **적용 범위** | 로컬 개발 서버(`vite dev`) 전용 | 개발·스테이징·운영 백엔드 공통 | 로컬·운영 인프라 구조 동일화 |
| **초기 설정 비용** | 매우 낮음 (`vite.config.ts`만 수정) | 낮음 (백엔드 필터/미들웨어 수정) | 중간 (Docker/Nginx 설정 필요) |
| **브라우저 CORS 발생** | 없음 (단일 출처 유지) | 발생 (`OPTIONS` 프리플라이트 포함) | 없음 (단일 출처 유지) |
| **쿠키·세션 테스트** | `proxyRes` 훅으로 로컬 조정 가능 | 크로스 오리진 쿠키 정책에 민감 | 프로덕션 쿠키·TLS 정책 그대로 재현 |
| **권장 상황** | 일반적인 단일 SPA + API 로컬 개발 | 공개 API 또는 프론트/백 도메인 분리 서비스 | 마이크로서비스 다중 라우팅·운영 TLS 정밀 검증 |

### 언제 `server.proxy`를 쓰지 말아야 하는가

- **프로덕션에서도 프론트엔드와 API 도메인이 완전히 분리된 구조**: 실제 운영 환경이 `app.example.com`에서 `api.example.com`을 직접 호출하는 크로스 오리진 아키텍처라면, 로컬에서 `server.proxy`로 CORS를 숨겨 버릴 경우 백엔드의 실제 `Access-Control-*` 헤더 누락이나 `SameSite=None` 쿠키 문제를 배포 전까지 놓치게 됩니다.
- **실제 TLS·쿠키 보안 속성을 그대로 검증해야 하는 경우**: `proxyRes` 훅으로 `Secure` 플래그를 지우고 HTTP로 테스트하는 방식은 임시 우회책일 뿐입니다. `__Host-` 쿠키 접두사나 `SameSite=None; Secure` 정책을 검증할 때는 프록시로 속성을 깎지 말고 [mkcert 기반 로컬 HTTPS 환경](/posts/vite-local-https-mkcert-setup/)을 구성하는 편이 정확합니다.

---

## 3. `server.proxy` 핵심 설정 옵션 분석

`vite.config.ts`의 `server.proxy`에 경로 접두사별 전달 규칙을 선언합니다.

```typescript
// vite.config.ts
import { defineConfig } from 'vite';

export default defineConfig({
  server: {
    port: 5173,
    proxy: {
      // '/api'로 시작하는 모든 요청을 프록시 처리
      '/api': {
        target: 'http://localhost:8080',
        changeOrigin: true,
        rewrite: (path) => path.replace(/^\/api/, ''),
        secure: false,
        ws: true
      }
    }
  }
});
```

각 옵션이 실제로 바꾸는 동작은 다음과 같습니다.

- **`target`**: 프록시된 요청을 전달할 백엔드 서버의 기본 URL입니다.
- **`changeOrigin: true`**: 백엔드로 나가는 요청의 `Host` 헤더를 `target` 호스트(`localhost:8080`)로 바꿉니다. Spring Boot나 Nginx 가상 호스트처럼 `Host` 헤더를 기준으로 라우팅하거나 보안 검증을 수행하는 백엔드에서는 이 옵션이 빠지면 400/404 오류가 날 수 있습니다.
- **`rewrite`**: 클라이언트가 요청한 경로에서 접두사를 제거하거나 치환합니다. 위 설정에서는 `/api/v1/users`가 백엔드에 `/v1/users`로 전달됩니다.
- **`secure: false`**: 타깃 백엔드가 자체 서명(Self-signed) HTTPS 인증서를 쓰는 개발 서버일 때 인증서 검증 오류를 우회합니다.
- **`ws: true`**: WebSocket 업그레이드 요청까지 함께 프록시합니다. SockJS, STOMP, 네이티브 WebSocket을 쓰는 서비스라면 반드시 활성화해야 합니다.

> **운영 함정 주의**: `server.proxy`는 **Vite 개발 서버(`vite` / `vite dev`)에서만 동작하는 개발 전용 기능**입니다. `vite build`로 생성한 정적 HTML/JS 번들에는 프록시 서버가 포함되지 않으므로, 프로덕션 배포 시 Nginx, Ingress, CloudFront, API Gateway 등에 동일한 `/api` 경로 라우팅과 WebSocket 업그레이드 설정을 반드시 별도로 구성해야 합니다.
{: .prompt-warning }

---

## 4. 인증 쿠키(`Set-Cookie`) 포워딩 및 도메인 리라이트

로그인 API 응답에 포함된 `Set-Cookie` 헤더에 배포용 도메인(`Domain=.backend.internal`)이나 `Secure` 속성이 붙어 있으면, 일반 HTTP 로컬 개발 서버(`http://localhost:5173`)의 브라우저는 해당 쿠키를 저장하지 못합니다.

Vite의 `configure` 옵션을 사용하면 내부 `http-proxy` 인스턴스의 `proxyReq`, `proxyRes`, `error` 이벤트를 직접 후킹해 응답 쿠키 속성을 로컬 개발 환경에 맞게 정제할 수 있습니다.

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import type { HttpProxy } from 'vite';

export default defineConfig({
  server: {
    port: 5173,
    proxy: {
      '/api': {
        target: 'http://localhost:8080',
        changeOrigin: true,
        rewrite: (path) => path.replace(/^\/api/, ''),
        configure: (proxy: HttpProxy.Server) => {
          // 1. 요청 전송 시 디버깅 로그 기록
          proxy.on('proxyReq', (proxyReq, req) => {
            console.log(`[vite:proxy] ${req.method} ${req.url} -> ${proxyReq.path}`);
          });

          // 2. 백엔드 응답 가로채기 (Set-Cookie 재작성)
          proxy.on('proxyRes', (proxyRes, req, res) => {
            const setCookieHeaders = proxyRes.headers['set-cookie'];

            if (setCookieHeaders) {
              const rewrittenCookies = setCookieHeaders.map((cookieStr) => {
                return cookieStr
                  // 백엔드 특정 Domain 속성을 제거하여 localhost에 귀속되도록 조정
                  .replace(/Domain=[^;]+;?/gi, '')
                  // HTTP 로컬 개발 환경에서 거부되지 않도록 Secure 속성 제거
                  .replace(/Secure;?/gi, '')
                  // 크로스 사이트 컨텍스트 호환을 위해 SameSite를 Lax로 조정
                  .replace(/SameSite=Strict/gi, 'SameSite=Lax')
                  .trim();
              });

              // 수정된 쿠키 헤더를 응답 객체에 다시 할당
              proxyRes.headers['set-cookie'] = rewrittenCookies;
              console.log('[vite:proxy] Rewritten Set-Cookie for local dev:', rewrittenCookies);
            }
          });

          // 3. 프록시 연결 장애 에러 핸들링
          proxy.on('error', (err, req, res) => {
            console.error('[vite:proxy] Proxy error encountered:', err.message);
          });
        }
      }
    }
  }
});
```

`set-cookie` 헤더는 배열(`string[]`) 형태로 들어오므로 각 쿠키 문자열을 개별 순회해 처리해야 여러 쿠키가 동시에 내려오거나 `Expires` 날짜에 쉼표(`,`)가 포함되어도 깨지지 않습니다. 이때 `HttpOnly` 같은 핵심 보안 속성은 그대로 두고, `Path` 속성이 프론트엔드에서 호출하는 `/api` 경로와 충돌하지 않는지도 함께 확인해야 합니다.

---

## 5. 실행 결과 및 쿠키 리라이트 검증

프록시 설정이 의도대로 작동하는지 확인하려면 **(1) 일반 API 경로 전달**과 **(2) 로그인 응답의 `Set-Cookie` 변환 및 후속 요청 쿠키 전송**을 단계별로 나누어 점검합니다.

### 5.1 프록시 경유 API 요청 및 응답 검증

Vite 개발 서버(`localhost:5173`)로 `/api/v1/users/me`를 호출했을 때 접두사가 제거되어 백엔드(`localhost:8080`)로 전달되고 200 OK 응답이 돌아오는지 확인했습니다.

![Vite 개발 서버 프록시를 경유한 API 호출 및 응답 디버깅 검증](/assets/images/2026-08-28/vite-proxy-request-debug-terminal.png)
_그림 1. Vite 개발 서버(5173)로 요청한 `/api` 경로가 백엔드(8080)로 전달되어 200 OK 응답을 반환하는 터미널 로그._

일반 API 호출에서 최종 전달 경로와 상태 코드를 먼저 확인해 두면, 이후 인증이 실패했을 때 단순 라우팅 오류(404)와 쿠키 저장 실패(401)를 혼동하지 않고 빠르게 원인을 좁힐 수 있습니다.

### 5.2 `Set-Cookie` 헤더 리라이트 검증

로그인 요청 시 백엔드가 내려준 세션 쿠키가 `configure` 훅을 거쳐 로컬 브라우저가 수용할 수 있는 형태로 재작성되어 반환되는지 확인했습니다.

![프록시 configure 훅을 통한 세션 쿠키 도메인 리라이트 및 수신 검증](/assets/images/2026-08-28/vite-proxy-cookie-rewrite-terminal.png)
_그림 2. `proxyRes` 훅이 세션 쿠키의 속성을 로컬 개발 환경에 맞게 재작성해 응답하는 터미널 출력._

응답 헤더 확인이 끝나면 브라우저 개발자 도구의 Application -> Cookies 탭에 쿠키가 실제로 저장되었는지, 그리고 다음 인증 API 요청 헤더에 `Cookie:`가 실려 나가는지까지 확인해야 검증이 완료됩니다.

---

## 6. 정리 및 프로덕션 전환 체크리스트

Vite의 `server.proxy`는 로컬 개발 시 상대 경로(`/api`)를 유지하면서 CORS와 세션 쿠키 문제를 깔끔하게 우회해 줍니다. 핵심은 개발 환경의 프록시 규칙이 프로덕션 리버스 프록시(Nginx, API Gateway)와 어긋나지 않도록 관리하는 것입니다.

프로젝트에 적용하기 전에 아래 네 가지를 점검해 보시기 바랍니다.

- [ ] 프론트엔드 HTTP 클라이언트(Axios, Fetch)의 `baseURL`이 `http://localhost:8080` 같은 절대 주소가 아니라 `/api` 같은 상대 경로로 설정되어 있는가?
- [ ] `server.proxy`는 개발 전용임을 전제로, 운영 Nginx/API Gateway에도 동일한 경로 `rewrite`, `Host` 헤더, WebSocket 업그레이드 규칙이 반영되어 있는가?
- [ ] `Set-Cookie` 리라이트에서 `HttpOnly`를 유지하고 있으며, 쿠키 `Path` 속성이 브라우저가 호출하는 `/api` 경로를 포함하는가?
- [ ] `SameSite=None; Secure`나 `__Host-` 쿠키처럼 TLS가 필수인 시나리오는 `Secure`를 제거하는 대신 로컬 HTTPS 환경에서 별도로 검증하고 있는가?

{% linkpreview "https://vite.dev/config/server-options.html" %}

{% linkpreview "https://developer.mozilla.org/en-US/docs/Web/HTTP/Reference/Headers/Set-Cookie" %}
