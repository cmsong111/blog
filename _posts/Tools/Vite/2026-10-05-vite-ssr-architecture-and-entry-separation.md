---
title: "Vite SSR 아키텍처와 클라이언트·서버 엔트리 분리 및 듀얼 번들링"
description: "Vite 8(v8.4.3) 소스를 근거로 클라이언트·서버 엔트리 분리, 듀얼 번들링과 createBuilder, ModuleRunner 전환, 스트리밍 SSR과 XSS 방어, 운영 함정을 분석합니다."
date: 2026-10-05 12:00:00 +0900
tags: [vite, ssr, frontend, architecture]
alt_url: /en/posts/vite-ssr-architecture-and-entry-separation/
mermaid: true
---

> Vite는 메타 프레임워크 없이도 클라이언트 하이드레이션과 서버 HTML 렌더링을 분리할 수 있는 저수준 SSR 빌드·런타임 프리미티브를 제공합니다. 이 글에서는 `vitejs/vite` `v8.4.3` 소스를 근거로 엔트리 분리, 듀얼 번들링과 `createBuilder`, `ModuleRunner` 전환, 스트리밍 SSR·XSS 방어, 운영 함정을 정리합니다.

> 본 글의 내부 경로와 동작은 `vitejs/vite` `v8.4.3` 소스 코드를 확인해 작성했습니다.
{: .prompt-info }

## 1. 배경: 메타 프레임워크 아래의 Vite 저수준 SSR과 선택 기준

SSR을 도입할 때 대다수 팀은 Next.js, Nuxt, Astro 같은 메타 프레임워크를 먼저 검토합니다. 파일 라우팅, 데이터 로더, 배포 어댑터가 통합되어 초기 생산성이 높기 때문입니다. 하지만 기존 Node.js 백엔드나 Express·Fastify BFF 프로세스 안에 SSR 렌더러를 직접 내장해야 하는 환경에서는 상황이 달라집니다. 사내 인증 미들웨어, 세션 쿠키 서명, 트레이싱 헤더, 커스텀 리버스 프록시 규칙이 이미 서버에 결합되어 있다면 별도 프레임워크 런타임을 앞단에 세울수록 네트워크 홉과 배포 단위가 늘어납니다.

Vite는 프레임워크에 중립적인 저수준 SSR 엔진을 제공합니다. 개발 시에는 미들웨어 모드로 기존 서버에 붙어 온디맨드 변환과 HMR을 수행하고, 프로덕션 빌드에서는 브라우저 에셋과 서버 번들을 별도 디렉토리로 출력합니다. 이 계층의 프레임워크 활용 사례는 [Astro의 Vite Environment API 활용기](/posts/astro-vite-environment-api-and-virtual-modules/)에서도 확인할 수 있습니다.

| 판단 기준 | 순수 SPA (CSR) | 커스텀 Vite SSR | 메타 프레임워크 (Next.js·Nuxt·Astro) |
| :--- | :--- | :--- | :--- |
| 초기 HTML·SEO | 빈 HTML, JS 후 렌더 | 완성 HTML 즉시 응답 | SSR·스트리밍·캐싱 내장 |
| 서버 제어권 | 정적 호스팅 | Express·Fastify 완전 제어 | 어댑터 규약 내 제어 |
| 라우팅·로더 | 클라이언트 단독 | 직접 설계·유지 | 파일 라우팅·로더 내장 |
| 운영 유지비 | 가장 낮음 | 중간~높음 (직접 관리) | 업그레이드 비용 중심 |

반대로 **커스텀 Vite SSR을 쓰지 말아야 하는 경우**도 분명합니다. 검색 노출이 필요 없는 사내 어드민이나 로그인 뒤 대시보드는 SSR의 이점이 적은 반면 Node.js CPU 부하와 메모리 누수 위험만 늘어납니다. 전담 플랫폼 인력 없이 라우팅, CSS 프리로드, 에러 바운더리까지 직접 구현해야 한다면 검증된 메타 프레임워크를 선택하는 편이 안전합니다.

```mermaid
flowchart TD
    App["공통 앱 컴포넌트 (src/App.tsx)"]
    App --> ClientBuild["클라이언트 빌드 (dist/client)"]
    App --> ServerBuild["서버 SSR 빌드 (dist/server)"]
    ClientBuild --> Express["프로덕션 Express 서버"]
    ServerBuild --> Express
    Express -->|"HTML + 직렬화 상태"| Browser["브라우저 hydrateRoot"]
```

## 2. 클라이언트와 서버 엔트리 분리 설계와 하이드레이션 경계

Vite SSR의 핵심은 단일 UI 컴포넌트를 공유하되 브라우저용과 서버용 진입점을 물리적으로 분리하는 것입니다. 공통 컴포넌트(`src/App.tsx`)는 Node.js와 브라우저 양쪽에서 실행되므로 렌더 본문에서 `window`, `document`, `localStorage`에 직접 접근하면 안 됩니다. 브라우저 전용 로직은 `useEffect`나 `import.meta.env.SSR` 분기로 격리하고, 초기 데이터는 전역 변수가 아니라 props나 요청 단위 컨텍스트로 전달합니다.

```tsx
// src/App.tsx
import React, { useState } from 'react';
import './App.css';

export interface UserState {
  id: number;
  role: string;
}

interface AppProps {
  initialUser?: UserState;
}

export const App: React.FC<AppProps> = ({ initialUser }) => {
  const [user] = useState<UserState>(initialUser ?? { id: 0, role: 'guest' });
  const [count, setCount] = useState(0);

  return (
    <div className="ssr-container">
      <header className="gnb">
        <h1>남주의 개발로그</h1>
      </header>
      <main className="container">
        <h2>서버 사이드 렌더링 초기 HTML</h2>
        <p>User ID: {user.id} ({user.role})</p>
        <button
          className="interactive-btn"
          onClick={() => setCount((prev) => prev + 1)}
        >
          Hydration 카운터: {count}
        </button>
      </main>
    </div>
  );
};
```

클라이언트 엔트리(`src/entry-client.tsx`)는 초기 상태를 읽어 `createRoot` 대신 `hydrateRoot`를 호출합니다. `createRoot`는 서버 DOM을 폐기하고 새로 그려 깜빡임을 유발하지만, `hydrateRoot`는 기존 DOM에 이벤트만 연결합니다.

```tsx
// src/entry-client.tsx
import React from 'react';
import ReactDOM from 'react-dom/client';
import { App, type UserState } from './App';

declare global {
  interface Window {
    __INITIAL_STATE__?: { user: UserState };
  }
}

const initialState = window.__INITIAL_STATE__;
const container = document.getElementById('app');

if (container) {
  ReactDOM.hydrateRoot(
    container,
    <React.StrictMode>
      <App initialUser={initialState?.user} />
    </React.StrictMode>
  );
}
```

서버 엔트리(`src/entry-server.tsx`)는 요청별 `url`과 인증된 `user`를 받아 HTML 문자열과 초기 상태를 반환합니다. 이 파일은 브라우저 번들에 포함되지 않으므로 서버 라우터(`StaticRouter`)나 로거를 안전하게 배치할 수 있습니다.

```tsx
// src/entry-server.tsx
import React from 'react';
import ReactDOMServer from 'react-dom/server';
import { App, type UserState } from './App';

export interface RenderContext {
  url: string;
  user: UserState;
}

export interface RenderResult {
  html: string;
  initialState: { user: UserState };
}

export function render(context: RenderContext): RenderResult {
  const initialState = { user: context.user };
  const html = ReactDOMServer.renderToString(
    <React.StrictMode>
      <App initialUser={context.user} />
    </React.StrictMode>
  );
  return { html, initialState };
}
```

루트 `index.html`은 클라이언트 빌드 진입점이자 SSR 템플릿입니다. 프로덕션 클라이언트 빌드 시 `/src/entry-client.tsx`는 해시된 번들 JS·CSS 태그로 자동 치환됩니다. `<div id="app"><!--app-html--></div>` 사이에 불필요한 공백이나 줄바꿈을 두지 않아야 하이드레이션 불일치를 줄일 수 있습니다.

```html
<!-- index.html -->
<!DOCTYPE html>
<html lang="ko">
  <head>
    <meta charset="UTF-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1.0" />
    <title>Vite SSR Production</title>
    <!--app-head-->
  </head>
  <body>
    <div id="app"><!--app-html--></div>
    <!--app-state-->
    <script type="module" src="/src/entry-client.tsx"></script>
  </body>
</html>
```

## 3. 듀얼 번들링과 createBuilder 멀티 환경 빌드 내부 구조

프로덕션 산출물은 브라우저가 내려받을 `dist/client`와 Node.js가 직접 `import()`할 `dist/server`로 분리해야 합니다. 두 디렉토리를 섞으면 정적 파일 서버가 `entry-server.js`를 외부에 노출할 수 있습니다.

```json
// package.json
{
  "name": "vite-ssr-app",
  "version": "1.0.0",
  "type": "module",
  "scripts": {
    "dev": "node server.js",
    "build:client": "vite build --ssrManifest --outDir dist/client",
    "build:server": "vite build --ssr src/entry-server.tsx --outDir dist/server",
    "build:ssr": "pnpm build:client && pnpm build:server",
    "serve": "cross-env NODE_ENV=production node server.js"
  }
}
```

```bash
# 클라이언트 및 서버 듀얼 번들 빌드 실행
pnpm run build:ssr
```

![Vite SSR 클라이언트 및 서버 듀얼 번들 빌드 로그](/assets/images/2026-10-05/vite-ssr-build-dual-bundles.png)
_그림 1. Vite SSR 듀얼 번들 빌드 결과(`dist/client` 정적 에셋과 `dist/server/entry-server.js` 분리 출력)_

`vitejs/vite` `v8.4.3`의 `packages/vite/src/node/build.ts`를 보면 단일 `build()` API조차 내부적으로 멀티 환경 빌더 `createBuilder()` 위에서 동작합니다.

1. **`build()` 레거시 경로**: `createBuilder(inlineConfig, true)`를 호출해 `config.build.ssr`에 따라 `'ssr'` 또는 `'client'` 하나만 초기화하고 `builder.build()`를 실행합니다.
2. **SSR 입력 검증 (`resolveRolldownOptions`)**: Vite 8은 Rolldown을 번들러로 사용합니다. `environment.config.consumer === 'server'`일 때 입력이 `.html`이면 즉시 예외를 던져 잘못된 서버 빌드를 차단합니다.
3. **멀티 환경 빌드 (`createBuilder` · `buildApp`)**: `builder.buildApp()`은 `pre`·`normal` 훅, `config.builder.buildApp(builder)`, `post` 훅 순으로 실행하며, 빌드가 호출되지 않으면 등록된 모든 환경을 순차 빌드합니다.
4. **환경별 격리**: 기본값 `sharedConfigBuild: false`, `sharedPlugins: false`로 `client`·`ssr`마다 설정과 플러그인 인스턴스를 새로 해석합니다. 상태를 공유할 플러그인만 `sharedDuringBuild: true`를 선언합니다([Vite 플러그인 라이프사이클 훅 정리](/posts/vite-plugin-lifecycle-hooks-overview/)).

`--ssrManifest`를 켜면 `ssrManifestPlugin()`이 `dist/client/.vite/ssr-manifest.json`을 생성합니다. 동적 `import()` 라우트의 CSS·JS를 `<!--app-head-->`에 `<link rel="stylesheet">`·`<link rel="modulepreload">`로 주입하면 FOUC를 막을 수 있습니다. 또한 `packages/vite/src/node/ssr/index.ts`에서 `ssr.target: 'node'`(기본값)는 `node_modules`를 외부화(`externalConditions: ['node', 'module-sync']`)합니다. 내부에서 `.css`·`.vue`를 직접 import하거나 ESM/CJS 엔트리가 깨진 패키지만 `ssr.noExternal`에 등록해 Vite가 직접 변환하도록 강제합니다.

```ts
// vite.config.ts (Vite 6~8 멀티 환경 빌드 예시)
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';

export default defineConfig({
  plugins: [react()],
  environments: {
    client: { build: { outDir: 'dist/client', ssrManifest: true } },
    ssr: { build: { outDir: 'dist/server', rolldownOptions: { input: 'src/entry-server.tsx' } } },
  },
  builder: {
    async buildApp(builder) {
      await builder.build(builder.environments.client);
      await builder.build(builder.environments.ssr);
    },
  },
  ssr: { noExternal: ['some-ui-kit-with-css'] },
});
```

## 4. 개발 서버의 진화: ssrLoadModule에서 RunnableDevEnvironment와 ModuleRunner로

개발 중에는 TypeScript·JSX가 포함된 `src/entry-server.tsx`를 매 저장마다 빌드 없이 실행해야 합니다. Vite 5까지는 `vite.ssrLoadModule()`과 `vite.ssrFixStacktrace()` 조합이 표준이었지만, Vite 6의 Environment API 도입 이후 Vite 8(`v8.4.3`)에서는 내부 구조가 완전히 바뀌었습니다.

`packages/vite/src/node/server/index.ts`에서 `server.ssrLoadModule`, `ssrFixStacktrace`, `ssrRewriteStacktrace`는 모두 `warnFutureDeprecation(config, 'removeSsrLoadModule')` 경고를 냅니다. `packages/vite/src/node/ssr/ssrModuleLoader.ts`를 보면 `ssrLoadModule`조차 `ModuleRunner`를 상속한 `SSRCompatModuleRunner` 래퍼입니다. `isRunnableDevEnvironment(server.environments.ssr)` 확인 후 `hmr: false`, `sourcemapInterceptor: false`, `ESModulesEvaluator`로 실행하며 호환 필드(`viteMod.ssrModule`, `viteMod.ssrError`)만 채웁니다.

반면 `packages/vite/src/node/server/environments/runnableEnvironment.ts`와 `packages/vite/src/node/ssr/runtime/serverModuleRunner.ts`의 표준 경로는 다음 세 가지를 기본 제공합니다.

- **`RunnableDevEnvironment.runner`**: `createRunnableDevEnvironment`가 `createServerHotChannel()`을 연결하고 `environment.runner` 접근 시 `createServerModuleRunner`를 지연 생성합니다.
- **인프로세스 전송 (`createServerModuleRunnerTransport`)**: WebSocket 대신 `NormalizedServerHotChannel`의 `outsideEmitter`·`innerEmitter`를 메모리 내에서 직접 연결합니다.
- **자동 소스맵과 서버 HMR**: `resolveSourceMapOptions`가 `process.setSourceMapsEnabled`를 감지해 `'node'` 모드(미지원 시 `prepareStackTrace`)를 자동 활성화합니다. `ssrFixStacktrace` 호출이 필요 없고 `createHMROptions`와 `rolldownRuntime: environment.config.isBundled`도 함께 연결됩니다.

| 비교 항목 | 레거시 `vite.ssrLoadModule()` | `RunnableDevEnvironment.runner` |
| :--- | :--- | :--- |
| 내부 구현 (`v8.4.3`) | `SSRCompatModuleRunner` (`hmr: false`) | `createServerModuleRunner` (HMR·소스맵 활성) |
| 스택트레이스 | `ssrFixStacktrace(e)` 수동 호출 | `setSourceMapsEnabled` / `prepareStackTrace` 자동 |
| 서버 HMR | 미지원 | 인프로세스 `ServerHotChannel` 지원 |
| 런타임 확장 | 단일 Node 프로세스 고정 | 전송 계층 교체로 Worker·별도 프로세스 확장 |
| 지원 상태 | `removeSsrLoadModule` 폐기 예정 | 공식 권장 경로 |

```mermaid
flowchart TD
    Req["개발 요청 (GET /dashboard)"] --> Express["Express 미들웨어 서버"]
    Express --> ViteMW["vite.middlewares (클라이언트 모듈)"]
    Express --> Transform["vite.transformIndexHtml(url, html)"]
    Express --> Runner["ssrEnv.runner.import('/src/entry-server.tsx')"]
    Runner -->|"ServerHotChannel (인프로세스)"| Env["RunnableDevEnvironment (ssr)"]
    Env --> Resp["렌더링 HTML + 자동 소스맵 스택"]
```

```ts
// Express 개발 미들웨어 연동 핵심
import { createServer as createViteServer, isRunnableDevEnvironment } from 'vite';

const vite = await createViteServer({
  server: { middlewareMode: true },
  appType: 'custom',
});
app.use(vite.middlewares);

const ssrEnv = vite.environments.ssr;
if (!isRunnableDevEnvironment(ssrEnv)) {
  throw new Error("Vite 'ssr' environment is not runnable.");
}
const template = await vite.transformIndexHtml(url, rawTemplate);
const { render } = await ssrEnv.runner.import('/src/entry-server.tsx');
```

## 5. 스트리밍 SSR과 초기 상태 직렬화의 XSS 방어

`renderToString()`은 전체 트리가 끝날 때까지 첫 바이트를 보내지 못해 TTFB가 길어지고 동기 직렬화가 Node.js 이벤트 루프를 점유합니다. React 18+에서는 `renderToPipeableStream()`으로 `index.html`을 `<!--app-html-->` 기준으로 분할해 `onShellReady` 시점에 즉시 `htmlStart`를 플러시합니다. 크롤러(`isbot`)에는 `onAllReady`를 쓰고, 업스트림 지연을 대비해 `abort()` 타임아웃을 겁니다.

```ts
// Express 스트리밍 핸들러 핵심 발췌
import { Transform } from 'node:stream';
import { renderToPipeableStream } from 'react-dom/server';

const [htmlStart, htmlEnd] = template.split('<!--app-html-->');
let didError = false;

const { pipe, abort } = renderToPipeableStream(appElement, {
  onShellError() {
    res.status(500).set({ 'Content-Type': 'text/html' }).send('<h1>Render Error</h1>');
  },
  onShellReady() {
    res.status(didError ? 500 : 200).set({ 'Content-Type': 'text/html; charset=utf-8' });
    const stream = new Transform({
      transform(chunk, encoding, cb) {
        res.write(chunk, encoding);
        cb();
      },
    });
    res.write(htmlStart);
    stream.on('finish', () => {
      res.end(htmlEnd.replace('<!--app-state-->', () => stateScript));
    });
    pipe(stream);
  },
  onError(err) {
    didError = true;
    console.error('SSR stream error:', err);
  },
});

setTimeout(() => abort(), 10_000);
```

초기 상태를 `<script>window.__INITIAL_STATE__=${JSON.stringify(initialState)}</script>`로 그대로 삽입하면 `</script><script>alert(1)</script>` 같은 입력이 스크립트 태그를 탈출해 XSS가 발생합니다. 최소한 `<`, `>`, `&`, `\u2028`, `\u2029`를 유니코드로 이스케이프하거나 `devalue`·`serialize-javascript`를 사용합니다. `'unsafe-inline'`을 금지하는 CSP 환경이라면 `<script id="__INITIAL_STATE__" type="application/json">`에 데이터를 담고 클라이언트에서 `JSON.parse()`로 읽습니다.

```ts
// XSS 방어용 초기 상태 직렬화 유틸리티
const ESCAPE_MAP: Record<string, string> = {
  '<': '\\u003c',
  '>': '\\u003e',
  '&': '\\u0026',
  '\u2028': '\\u2028',
  '\u2029': '\\u2029',
};

export function serializeState(data: unknown): string {
  return JSON.stringify(data).replace(/[<>&\u2028\u2029]/g, (ch) => ESCAPE_MAP[ch]);
}
```

> `template.replace('<!--app-html-->', appHtml)`처럼 치환 문자열을 직접 넘기면 `appHtml` 안의 `$$`, `$&`, `` $` ``, `$'`가 특수 패턴으로 해석되어 HTML이 깨집니다. 반드시 `template.replace('<!--app-html-->', () => appHtml)`처럼 함수 콜백으로 리터럴 치환해야 합니다.
{: .prompt-warning }

## 6. Express 프로덕션 SSR 서버 구현과 응답 무결성 검증

프로덕션 서버에서는 `dist/client/index.html` 읽기와 `./dist/server/entry-server.js` import를 부팅 시점으로 빼서 매 요청 I/O를 없앱니다. `sirv`에는 `{ extensions: [] }`를 지정해야 `/` 요청이 정적 `index.html`로 빠져 SSR을 우회하지 않습니다.

```ts
// server.js (개발 RunnableDevEnvironment + 프로덕션 듀얼 번들 통합 서버)
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import express from 'express';
import compression from 'compression';
import sirv from 'sirv';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const isProduction = process.env.NODE_ENV === 'production';
const port = Number(process.env.PORT) || 5173;

const ESCAPE_MAP = { '<': '\\u003c', '>': '\\u003e', '&': '\\u0026', '\u2028': '\\u2028', '\u2029': '\\u2029' };
const serializeState = (data) =>
  JSON.stringify(data).replace(/[<>&\u2028\u2029]/g, (ch) => ESCAPE_MAP[ch]);

async function createServer() {
  const app = express();
  let vite;
  let prodTemplate = '';
  let prodRender = null;

  if (isProduction) {
    prodTemplate = fs.readFileSync(path.resolve(__dirname, 'dist/client/index.html'), 'utf-8');
    prodRender = (await import('./dist/server/entry-server.js')).render;
    app.use(compression());
    app.use(sirv(path.resolve(__dirname, 'dist/client'), { extensions: [], immutable: true, maxAge: 31536000 }));
  } else {
    const { createServer: createViteServer } = await import('vite');
    vite = await createViteServer({ server: { middlewareMode: true }, appType: 'custom' });
    app.use(vite.middlewares);
  }

  app.use(async (req, res) => {
    const url = req.originalUrl;
    try {
      let template = prodTemplate;
      let render = prodRender;

      if (!isProduction) {
        const { isRunnableDevEnvironment } = await import('vite');
        const ssrEnv = vite.environments.ssr;
        if (!isRunnableDevEnvironment(ssrEnv)) throw new Error("Vite 'ssr' environment is not runnable.");
        const rawHtml = fs.readFileSync(path.resolve(__dirname, 'index.html'), 'utf-8');
        template = await vite.transformIndexHtml(url, rawHtml);
        render = (await ssrEnv.runner.import('/src/entry-server.tsx')).render;
      }

      const requestUser = { id: 1, role: 'admin' };
      const { html: appHtml, initialState } = render({ url, user: requestUser });
      const stateScript = `<script>window.__INITIAL_STATE__=${serializeState(initialState)}</script>`;
      const finalHtml = template
        .replace('<!--app-html-->', () => appHtml)
        .replace('<!--app-state-->', () => stateScript);

      res.status(200).set({ 'Content-Type': 'text/html; charset=utf-8' }).end(finalHtml);
    } catch (err) {
      console.error('SSR Render Error:', err);
      res.status(500).end(isProduction ? 'Internal Server Error' : err.stack);
    }
  });

  app.listen(port, () => console.log(`Server listening on http://localhost:${port}`));
}

createServer();
```

빌드 후 프로덕션 서버를 띄우고 `curl -i`로 HTML 원문을 점검합니다.

```bash
# 프로덕션 서버 실행 및 완성형 HTML 응답 확인
pnpm serve
curl -i http://localhost:5173/
```

![curl을 통한 Vite SSR 완성형 HTML 응답 검증](/assets/images/2026-10-05/vite-ssr-curl-html-response.png)
_그림 2. 프로덕션 Node SSR 서버에 `curl` 요청을 보내 서버 렌더링된 DOM 마크업과 `__INITIAL_STATE__` 주입을 확인한 출력_

검증 시 `<div id="app">` 내부 마크업 완성 여부, `__INITIAL_STATE__`의 민감 정보 누락 및 `\u003c` 이스케이프, 브라우저 콘솔의 하이드레이션 경고 0건을 함께 확인합니다.

## 7. 운영 함정과 실무 적용 체크리스트

로컬에서 첫 HTML이 잘 내려오더라도 실제 멀티 유저 트래픽이 들어오면 SPA에서는 겪지 않던 장애가 발생합니다.

> **요청 간 상태 오염(Cross-Request State Pollution)**: Node.js SSR 서버는 단일 프로세스와 모듈 캐시에서 수백 명의 요청을 동시 처리합니다. 모듈 최상단 스코프에 Redux·Zustand 스토어, `QueryClient`, 싱글톤 Axios 인증 헤더를 두면 사용자 A의 데이터가 사용자 B의 HTML에 그대로 렌더링됩니다. 모든 상태 컨테이너는 반드시 `render(context)` 호출마다 새로 생성해야 합니다.
{: .prompt-warning }

1. **하이드레이션 불일치**: 서버(UTC)와 브라우저(KST)의 타임존 차이로 `toLocaleDateString()` 결과가 다르거나, 렌더 본문에서 `Date.now()`·`Math.random()`·`window.innerWidth`로 분기하면 React가 서버 DOM을 버리고 재렌더링합니다. 시간·로케일 값은 서버에서 고정 문자열로 넘기거나 `useEffect`에서 갱신합니다.
2. **CJS/ESM과 `ssr.noExternal` 누락**: 개발 모드에서 동작하던 패키지가 프로덕션 Node에서 `ERR_UNSUPPORTED_DIR_IMPORT`나 `Unknown file extension ".css"`로 깨지면 `ssr.noExternal`에 추가하고 CI에서 프로덕션 빌드 스모크 테스트를 돌립니다.
3. **스트리밍 중단과 메모리 누수**: 서버 렌더 중 등록한 `setInterval`·리스너는 Node 힙에 누적됩니다. 서버 경로에서 구독을 막고 스트리밍 시 `req.on('close', () => abort())`를 연결합니다.
4. **초기 상태 비대화**: API 응답 전체를 `__INITIAL_STATE__`에 덤프하면 TTFB와 파싱이 느려집니다. 하이드레이션에 필요한 최소 필드만 직렬화합니다.

### 실무 적용 전 점검 체크리스트

- [ ] `dist/client`와 `dist/server`가 물리적으로 분리되고 `sirv`에 `extensions: []`가 적용되어 있는가?
- [ ] 개발 서버에서 레거시 `ssrLoadModule` 대신 `isRunnableDevEnvironment(vite.environments.ssr)`와 `ssrEnv.runner.import()`를 사용하는가?
- [ ] 초기 상태 직렬화 시 `<`, `>`, `&`, `\u2028`, `\u2029` 이스케이프와 `replace(..., () => value)` 콜백 치환을 적용했는가?
- [ ] 서로 다른 사용자 컨텍스트로 동시 요청을 보냈을 때 상태 컨테이너와 응답 HTML이 완전히 격리되는지 테스트했는가?
- [ ] 프로덕션 에러 응답에서 스택트레이스를 숨기고 스트리밍 엔드포인트에 `abort()` 타임아웃을 설정했는가?

### 참고 자료

{% linkpreview "https://vite.dev/guide/ssr.html" %}

{% linkpreview "https://vite.dev/guide/api-environment.html" %}

{% linkpreview "https://vite.dev/guide/api-environment-runtimes.html" %}
