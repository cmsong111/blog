---
title: "Vite DevServer Connect 미들웨어를 활용한 무서버 Mock API 플러그인 구현"
description: "Vite 개발 서버 내부의 Connect 미들웨어 스택과 configureServer 훅을 활용하여, 외부 Mock 서버 없이 단일 포트에서 지연 시간과 에러 코드를 시뮬레이션하는 경량 Mock API 플러그인을 제작합니다."
date: 2026-09-25 12:00:00 +0900
tags: [vite, vite-plugin, dev-server, mock-data]
alt_url: /en/posts/vite-plugin-connect-middleware-mocking/
mermaid: true
---

> 백엔드 API 명세는 확정되었지만 실제 서버 구현이 아직 끝나지 않은 단계에서, 별도의 Mock 프로세스를 띄우거나 브라우저 서비스 워커를 관리하면 로컬 개발 환경이 빠르게 복잡해집니다. 이 글에서는 Vite 개발 서버의 `configureServer` 훅과 Connect 미들웨어 스택을 활용해 단일 포트 안에서 CORS 없이 지연 시간과 상태 코드를 제어하는 경량 Mock API 플러그인을 구현하고, 다른 모킹 방식과의 트레이드오프를 비교합니다.

---

## 1. 프론트엔드 모킹 방식 비교와 선택 기준

프론트엔드와 백엔드가 병렬로 개발할 때 주로 선택하는 모킹 전략은 크게 세 가지입니다. 팀 규모와 테스트 범위에 따라 장단점이 뚜렷하게 갈립니다.

| 비교 항목 | `configureServer` Connect 미들웨어 | MSW (Mock Service Worker) | 독립 서버 (`json-server` · Express) |
| :--- | :--- | :--- | :--- |
| **요청 가로채기 위치** | Vite 개발 서버(Node.js) 내부 | 브라우저 Service Worker 또는 Node 테스트 러너 | 별도 포트의 독립 HTTP 프로세스 |
| **실행 및 CORS** | `npm run dev` 단일 프로세스, 동일 출처(CORS 없음) | 동일 출처, `public/mockServiceWorker.js` 등록 필요 | 별도 터미널·포트 필요, Vite 프록시 또는 CORS 설정 필요 |
| **프로덕션 격리** | `apply: 'serve'`로 빌드 번들에서 완전 제외 | 조건부 초기화 누락 시 번들 포함 주의 | 배포 파이프라인과 완전 분리 |
| **적합한 상황** | 로컬 UI 개발용 경량·동일 출처 픽스처 | 브라우저 단위 테스트·Storybook·프리뷰 환경 공유 | 모바일 앱·외부 클라이언트와 Mock 서버 공유 |

Vite Connect 미들웨어는 프론트엔드 개발 서버(`http://localhost:5173`)와 같은 호스트·포트를 쓰기 때문에 CORS나 별도 프록시 설정 없이 상대 경로(`/api/...`)를 그대로 호출할 수 있습니다. 백엔드 서버가 준비된 뒤에는 플러그인만 끄고 [Vite 개발 서버 프록시와 CORS·쿠키 설정](/posts/vite-server-proxy-cors-cookie-handling/)으로 전환하면 클라이언트 코드를 거의 건드리지 않아도 됩니다.

### 언제 `configureServer` 미들웨어를 쓰지 말아야 하는가

- **E2E 테스트나 배포된 프리뷰(`vite preview`)에서도 모킹이 필요한 경우**: `configureServer`는 `vite dev`에서만 실행됩니다. 빌드 결과물이나 Storybook·정적 프리뷰 환경에서 네트워크를 가로채야 한다면 MSW가 훨씬 적합합니다.
- **iOS·Android 앱이나 다른 서비스와 같은 Mock 서버를 공유해야 하는 경우**: 프론트엔드 개발 서버에 종속된 미들웨어보다 독립 Express·Prism(OpenAPI) 서버로 분리하는 편이 협업에 유리합니다.
- **실제 인증·쿠키·CORS 검증이 필요한 통합 단계**: 로컬 미들웨어는 계약된 JSON 형태만 흉내 낼 뿐, 실제 백엔드의 `SameSite` 쿠키나 CORS 프리플라이트 오류를 재현해 주지 못합니다.

---

## 2. Vite Connect 미들웨어 실행 순서와 훅 구조

Vite의 개발 서버(`ViteDevServer`)는 Node.js의 경량 HTTP 미들웨어 엔진인 **Connect** 위에서 동작합니다. 등록된 미들웨어는 순서대로 실행되며, 응답을 끝내면(`res.end`) 체인이 종료되고 `next()`를 호출하면 다음 미들웨어로 넘어갑니다.

```mermaid
flowchart TD
    Req["브라우저 요청 (GET /api/v1/users/me)"] --> Mock["커스텀 Mock 미들웨어 (pre 등록)"]
    Mock -->|"경로·메서드 매칭"| Res["JSON 응답 반환 (res.end)"]
    Mock -->|"미매칭 시 next() 호출"| Vite["Vite 내부 미들웨어 (ESM 변환·정적·HTML)"]
    Vite --> App["모듈·정적 에셋 또는 SPA 응답"]
```

`configureServer(server)` 훅에서는 `server.middlewares`에 등록하는 위치에 따라 실행 우선순위가 결정됩니다.

- **Vite 내부 미들웨어 이전(pre)**: `configureServer` 본문에서 바로 `server.middlewares.use(...)`를 호출하면 ESM 변환이나 SPA HTML 폴백보다 먼저 요청을 가로챕니다. API 모킹은 이 시점에 등록해야 `/api/...` 요청이 `index.html`로 떨어지는 현상을 막을 수 있습니다.
- **Vite 내부 미들웨어 이후(post)**: `configureServer`에서 함수를 `return`하면 Vite 기본 미들웨어가 모두 등록된 뒤 실행되는 후순위 미들웨어를 붙일 수 있습니다.

---

## 3. `vite-plugin-dev-mock` 플러그인과 핸들러 구현

전송 처리(요청 본문 파싱, 지연 시간, 헤더 주입)는 플러그인에 두고, 엔드포인트별 시나리오는 별도 핸들러 파일로 분리하면 유지보수가 깔끔해집니다.

### 3.1 플러그인 구현

```typescript
// plugins/vite-plugin-dev-mock.ts
import type { Plugin, ViteDevServer } from 'vite';
import type { IncomingMessage, ServerResponse } from 'node:http';

export interface MockHandler {
  url: string;
  method: 'GET' | 'POST' | 'PUT' | 'DELETE' | 'PATCH';
  status?: number;
  delay?: number;
  response: (req: IncomingMessage, body?: any) => any;
}

export interface DevMockOptions {
  prefix?: string;
  handlers: MockHandler[];
}

export function devMockPlugin(options: DevMockOptions): Plugin {
  const prefix = options.prefix || '/api';

  // HTTP Request Body 파서 유틸리티
  const parseRequestBody = (req: IncomingMessage): Promise<any> => {
    return new Promise((resolve) => {
      let bodyStr = '';
      req.on('data', (chunk) => {
        bodyStr += chunk;
      });
      req.on('end', () => {
        try {
          resolve(bodyStr ? JSON.parse(bodyStr) : {});
        } catch {
          resolve(bodyStr);
        }
      });
    });
  };

  return {
    name: 'vite-plugin-dev-mock',
    // 개발 서버 환경에서만 활성화 (프로덕션 번들링 시 자동 제외)
    apply: 'serve',

    configureServer(server: ViteDevServer) {
      console.log('\x1b[35m[vite-plugin-dev-mock]\x1b[0m Scanning mock endpoint handlers...');

      options.handlers.forEach((h) => {
        const methodTag = h.method === 'POST' ? '\x1b[33m[POST]\x1b[0m' : '\x1b[32m[GET]\x1b[0m ';
        console.log(`  \x1b[32m✔\x1b[0m ${methodTag}   ${h.url.padEnd(26)} (delay: ${h.delay || 0}ms, status: ${h.status || 200})`);
      });

      // Connect 미들웨어 최상단에 Mock 인터셉터 등록
      server.middlewares.use(async (req: IncomingMessage, res: ServerResponse, next: () => void) => {
        const reqUrl = req.url?.split('?')[0];
        const reqMethod = req.method?.toUpperCase();

        if (!reqUrl || !reqUrl.startsWith(prefix)) {
          return next(); // API 경로가 아니면 Vite 기본 파이프라인으로 위임
        }

        // 등록된 핸들러 매칭
        const matchedHandler = options.handlers.find(
          (h) => h.url === reqUrl && h.method === reqMethod
        );

        if (!matchedHandler) {
          return next();
        }

        // Body 파싱 및 지연 시간 시뮬레이션
        const parsedBody = reqMethod !== 'GET' ? await parseRequestBody(req) : undefined;
        const delayMs = matchedHandler.delay || 0;
        const statusCode = matchedHandler.status || 200;

        setTimeout(() => {
          const responseData = matchedHandler.response(req, parsedBody);

          res.writeHead(statusCode, {
            'Content-Type': 'application/json; charset=utf-8',
            'X-Powered-By': 'Vite-Dev-Mock-Plugin',
            'X-Mock-Latency': `${delayMs}ms`,
          });
          res.end(JSON.stringify(responseData, null, 2));
        }, delayMs);
      });

      console.log('\x1b[35m[vite-plugin-dev-mock]\x1b[0m Connect middleware stack initialized successfully.');
    },
  };
}
```

### 3.2 Mock 핸들러 정의

```typescript
// mock/handlers.ts
import type { MockHandler } from '../plugins/vite-plugin-dev-mock';

export const mockHandlers: MockHandler[] = [
  {
    url: '/api/v1/health',
    method: 'GET',
    delay: 0,
    status: 200,
    response: () => ({ status: 'UP', timestamp: new Date().toISOString() }),
  },
  {
    url: '/api/v1/users/me',
    method: 'GET',
    delay: 80,
    status: 200,
    response: () => ({
      id: 'usr_9921',
      name: '김남주',
      role: 'STAFF_ENGINEER',
      department: 'Platform Architecture',
    }),
  },
  {
    url: '/api/v1/auth/login',
    method: 'POST',
    delay: 150,
    status: 200,
    response: (_req, body) => {
      if (body?.email === 'engineer@namju.kim') {
        return {
          code: 'SUCCESS',
          message: '인증에 성공하였습니다.',
          data: {
            accessToken: 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.e30.mock_signature',
            user: {
              id: 'usr_9921',
              name: '김남주',
              role: 'STAFF_ENGINEER',
            },
          },
        };
      }
      return { code: 'UNAUTHORIZED', message: '이메일 또는 비밀번호가 일치하지 않습니다.' };
    },
  },
  {
    url: '/api/v1/products',
    method: 'GET',
    delay: 100,
    status: 200,
    response: () => [
      { id: 'prod_1', name: 'MacBook Pro 16', price: 3690000, stock: 12 },
      { id: 'prod_2', name: 'Studio Display', price: 2090000, stock: 5 },
    ],
  },
  {
    url: '/api/v1/orders',
    method: 'POST',
    delay: 200,
    status: 201,
    response: (_req, body) => ({
      orderId: 'ord_' + Date.now(),
      totalAmount: body?.amount || 0,
      status: 'PAID',
    }),
  },
];
```

### 3.3 `vite.config.ts` 등록

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import { devMockPlugin } from './plugins/vite-plugin-dev-mock';
import { mockHandlers } from './mock/handlers';

export default defineConfig({
  plugins: [
    devMockPlugin({
      prefix: '/api',
      handlers: mockHandlers,
    }),
  ],
});
```

---

## 4. 실행 및 동작 검증

개발 서버 기동 로그와 `curl` 응답을 차례로 확인해 Mock 라우트가 의도대로 가로채고, 비매칭 경로는 Vite 기본 파이프라인으로 통과하는지 검증합니다.

### 4.1 개발 서버 부팅 확인

`npm run dev`로 서버를 실행하면 등록된 Mock 엔드포인트와 설정된 지연 시간·상태 코드가 터미널에 출력됩니다.

![Vite 개발 서버 기동 시 Connect 미들웨어에 Mock 라우트 등록 화면](/assets/images/2026-09-25/vite-mock-middleware-server-boot.png)
_그림 1. Vite 개발 서버 부팅 시 Connect 미들웨어에 등록된 Mock API 라우트 출력 화면._

### 4.2 `curl`을 통한 Mock API 호출 검증

개발 서버 포트로 로그인 엔드포인트(`/api/v1/auth/login`)에 POST 요청을 보내 지연 시간과 커스텀 헤더를 확인합니다.

![curl을 통한 Vite Mock API 엔드포인트 호출 및 지연 응답 검증](/assets/images/2026-09-25/vite-mock-middleware-curl-test.png)
_그림 2. 개발 서버 포트로 보낸 `curl` 요청에 모킹 헤더와 지연 시간이 반영된 JSON 응답 확인._

- 설정한 지연 시간 뒤 약 154ms 만에 HTTP 200 OK와 모킹된 JSON 응답이 반환됩니다.
- 응답 헤더에 `X-Powered-By: Vite-Dev-Mock-Plugin`과 `X-Mock-Latency: 154ms`가 포함되어 모킹 응답임을 즉시 식별할 수 있습니다.
- 정상 케이스뿐 아니라 잘못된 이메일 입력, 지연 응답 중 중복 요청 방지, 401·500 상태 코드 분기까지 함께 점검해야 실제 UI 에러 처리가 검증됩니다.

---

## 5. 운영 격리와 확장 시 주의사항

개발용 미들웨어가 프로덕션이나 다른 라우트에 영향을 주지 않도록 경계를 명확히 지켜야 합니다.

> **운영 함정 주의**:
> 1. **`apply: 'serve'` 누락 및 클라이언트 직접 import 금지**: `configureServer` 자체는 빌드 시 실행되지 않지만, `apply: 'serve'`를 명시하고 `mock/handlers.ts`가 프론트엔드 소스(`src/`)에서 직접 import되지 않도록 분리해야 더미 토큰과 픽스처 데이터가 프로덕션 번들에 섞이지 않습니다.
> 2. **광범위한 `prefix`와 `next()` 누락**: `prefix`를 `/`로 두거나 비매칭 분기에서 `return next()`를 빠뜨리면 `/@vite/client`, HMR WebSocket, 정적 모듈 요청이 멈추거나 빈 응답을 반환합니다.
> 3. **스트림 예외 처리**: 비동기 `server.middlewares.use` 콜백 내부에서 `req` 에러나 핸들러 예외를 잡지 않으면 요청이 타임아웃될 때까지 응답이 닫히지 않을 수 있으므로, 실무 확장 시 `try/catch`로 `next(err)` 또는 500 JSON을 반환하도록 보강해야 합니다.
{: .prompt-warning }

실무에서는 두 가지 확장이 특히 유용합니다.

- **WebSocket 기반 에러 토글(`server.ws`)**: 브라우저 개발 패널에서 500 에러나 401 세션 만료 모드를 실시간 전환해 에러 바운더리와 재시도(Retry) 흐름을 즉시 검증할 수 있습니다.
- **핸들러 핫 리로드(`server.watcher`)**: `mock/*.ts` 파일 변경을 감시해 핸들러 배열을 원자적으로 교체하면, 개발 서버를 재시작하지 않고도 새 응답 시나리오를 반영할 수 있습니다.

---

## 6. 적용 체크리스트와 정리

Vite 개발 서버 내부에 Connect 미들웨어 플러그인을 두면 별도 프로세스나 CORS 설정 없이도 지연·오류 시나리오를 빠르게 재현할 수 있습니다. 팀에 적용하기 전 아래 네 가지를 확인합니다.

- [ ] 플러그인에 `apply: 'serve'`가 선언되어 있고, `npm run build` 산출물에 `mock/handlers.ts`의 더미 데이터나 토큰이 포함되지 않음을 확인했습니다.
- [ ] API 경로(`/api`) 외의 정적 파일·ESM 모듈·HMR 요청이 `return next()`로 정상 통과하는지 확인했습니다.
- [ ] 성공 응답뿐 아니라 지연(로딩 스피너), 잘못된 입력, 401/500 오류 분기를 모두 테스트했습니다.
- [ ] 실제 백엔드 연동 시점에는 Mock 플러그인을 끄고 실제 인증·쿠키·CORS 동작을 별도로 검증할 계획을 세웠습니다.

{% linkpreview "https://vite.dev/guide/api-plugin.html" %}
