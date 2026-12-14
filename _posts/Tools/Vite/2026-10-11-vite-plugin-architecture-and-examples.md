---
title: "Vite 8 Rolldown 플러그인 아키텍처와 실무 커스텀 플러그인 구현"
description: "Vite 8(v8.4.3)과 Rolldown 소스 코드를 바탕으로 플러그인 정렬, applyToEnvironment, 훅 필터 최적화 원리를 분석하고 실무 커스텀 플러그인 3종을 구현합니다."
date: 2026-10-11 22:00:00 +0900
tags: [vite, vite-plugin, rollup, frontend, build-tools]
alt_url: /en/posts/vite-plugin-architecture-and-examples/
mermaid: true
---

> Vite 8이 번들러와 사전 번들링을 Rust 기반 Rolldown으로 통합하면서, 플러그인 설계의 핵심은 실행 순서, 환경 분기(`applyToEnvironment`), 선언형 훅 필터(`filter`)로 옮겨갔습니다. `vitejs/vite`(`v8.4.3`, `rolldown@~1.4.0`) 소스를 기준으로 내부 파이프라인을 정리하고 실무 플러그인 3종을 구현합니다.

> 내부 분석은 `vitejs/vite` `v8.4.3`(`rolldown@~1.4.0`) `packages/vite/src/node/` 소스 기준이며, 예제 3종은 Vite 7·8 양쪽에서 동작합니다.
{: .prompt-info }

## 1. 커스텀 Vite 플러그인이 필요한 시점과 선택 기준

프로젝트가 커지면 `vite.config.ts` 기본 옵션만으로 해결하기 어려운 요구사항이 생깁니다. 디스크 파일 없이 Git 커밋 해시와 빌드 시각을 런타임 모듈로 주입하거나, 별도 서버 없이 Vite 개발 서버에서 Mock JSON을 응답하거나, 빌드 모드에 따라 `index.html`에 메타 태그와 분석 스크립트를 조건부 삽입하려는 경우입니다.

모든 자동화를 플러그인으로 만들 필요는 없습니다. 커스텀 플러그인은 `resolveId`, `transform`, `configureServer`, `transformIndexHtml`처럼 **Vite 모듈 그래프나 서버 파이프라인에 직접 개입해야 하는 지점**에만 한정하는 편이 유지보수에 유리합니다.

| 요구사항 | 권장 방식 | 선택 이유 |
| :--- | :--- | :--- |
| 정적 상수·환경 변수 치환 | `define`, `import.meta.env` | 내장 설정으로 충분하며 훅 호출 비용이 없음 |
| 파일 생성 없는 빌드 메타데이터 | 플러그인 (`resolveId` + `load`) | 가상 모듈로 주입해 Git 워킹 트리를 유지 |
| 로컬 개발 전용 간이 Mock API | 플러그인 (`apply: 'serve'` + `configureServer`) | 별도 포트·CORS 설정 없이 같은 오리진에서 응답 |
| 환경별 `index.html` 태그 제어 | 플러그인 (`configResolved` + `transformIndexHtml`) | `command`·`mode` 기준으로 구조적 태그 주입 |
| 빌드 전후 복사·알림·에셋 배치 | 독립 CLI 스크립트 (`package.json`) | 모듈 그래프와 분리해 재사용·디버깅이 쉬움 |

커스텀 플러그인을 피해야 하는 경우도 명확합니다. 검증된 공식·커뮤니티 플러그인을 그대로 재구현하거나, 인증·상태 머신이 필요한 통합 테스트를 `configureServer`로 대체하려는 경우(Playwright 인터셉트 권장), 모듈 훅 안에서 외부 API를 동기 호출해 HMR을 블로킹하는 패턴은 피해야 합니다.

---

## 2. Vite 7에서 Vite 8 Rolldown 단일 엔진으로의 전환

기존 Vite 5~7은 개발 사전 번들링에 Go 기반 `esbuild`를, 프로덕션 빌드에 JS 기반 `Rollup`을 쓰는 이중 번들러 구조였습니다. 개발 기동은 빨랐지만 개발과 빌드가 서로 다른 파서·리졸버를 거치는 한계가 있었습니다.

```mermaid
flowchart TD
    V7["Vite 5~7 이중 번들러"] --> DEV7["개발: esbuild 사전 번들링"]
    V7 --> PROD7["빌드: Rollup (JS 싱글스레드)"]
    V8["Vite 8 단일 엔진"] --> CORE8["Rolldown + Oxc (Rust)"]
    CORE8 --> DEV8["개발: Rolldown 사전 번들링"]
    CORE8 --> PROD8["빌드: Rolldown 네이티브 번들링"]
```

이중 구조에서는 로컬에서 통과한 문법이나 CJS/ESM 상호운용 코드가 프로덕션 Rollup 빌드에서만 실패하는 환경 불일치가 생겼고, 대규모 모노레포에서는 싱글스레드 JS 기반 Rollup이 빌드 병목이 되었습니다.

Vite 8(`v8.4.3`)은 `rolldown@~1.4.0`을 기본 번들러로 채택해 두 경로를 통합했습니다. Rust와 Oxc(파서·리졸버·트랜스포머) 기반으로 동작하면서 Rollup 플러그인 인터페이스를 호환하므로, `resolveId`·`load`·`transform` 기반 플러그인 대부분이 그대로 동작합니다.

| 비교 항목 | Rollup (Vite 5~7) | Rolldown (Vite 8) |
| :--- | :--- | :--- |
| 실행 모델 | JS 싱글스레드 (Node.js) | Rust 네이티브 멀티스레드 |
| 파서·트랜스파일 코어 | Acorn + 개발 시 esbuild | Oxc 단일 파서·리졸버·트랜스포머 |
| 번들러 설정 키 | `build.rollupOptions` | `build.rolldownOptions` |
| 내장 코어 플러그인 | JS alias·JSON 플러그인 | 번들 환경에서 `nativeAliasPlugin`, `nativeJsonPlugin` 사용 |
| 훅 필터링 | JS 핸들러 내부 `if` 분기 | `filter` 객체 선언 시 Rust 측 사전 필터링 |
| 미지원 훅 | `shouldTransformCachedModule` 동작 | 현재 no-op (`@deprecated` 표기) |

다만 Rolldown만으로 모든 빌드가 자동 가속되지는 않습니다. 커스텀 JS 플러그인이 모든 파일마다 `transform`을 실행하면 Rust–JS 브리지 왕복 비용이 병목이 되므로 선언형 `filter`와 환경 분기가 필수입니다.

---

## 3. 소스 코드로 보는 플러그인 정렬과 환경 분기 파이프라인

`packages/vite/src/node/plugin.ts`에서 Vite 플러그인은 `export interface Plugin<A = any> extends RolldownPlugin<A>`로 정의되며 `enforce`, `apply`, `applyToEnvironment`, `config`, `configEnvironment`, `configResolved`, `configureServer`, `transformIndexHtml`, `hotUpdate`가 확장됩니다. 기본 호출 시점은 [Vite 플러그인 생명주기 훅 정리](/posts/vite-plugin-lifecycle-hooks-overview/)를 참고하고, 여기서는 Vite 8 소스의 정렬·환경 분기 로직을 살펴봅니다.

`packages/vite/src/node/config.ts`의 `sortUserPlugins()`는 사용자 플러그인을 `enforce` 값에 따라 `[prePlugins, normalPlugins, postPlugins]`로 분류합니다.

```typescript
// packages/vite/src/node/config.ts (핵심 발췌)
export function sortUserPlugins(
  plugins: (Plugin | Plugin[])[] | undefined,
): [Plugin[], Plugin[], Plugin[]] {
  const prePlugins: Plugin[] = []
  const postPlugins: Plugin[] = []
  const normalPlugins: Plugin[] = []

  if (plugins) {
    plugins.flat().forEach((p) => {
      if (p.enforce === 'pre') prePlugins.push(p)
      else if (p.enforce === 'post') postPlugins.push(p)
      else normalPlugins.push(p)
    })
  }

  return [prePlugins, normalPlugins, postPlugins]
}
```

이어서 `packages/vite/src/node/plugins/index.ts`의 `resolvePlugins()`가 사용자 플러그인 3개 그룹을 Vite 내장 플러그인 사이에 끼워 7단계 파이프라인을 조립합니다.

1. **사전 최적화·별칭**: `optimizedDepsPlugin`, `watchPackageDataPlugin`, `preAliasPlugin`, `aliasPlugin`
2. **사용자 `pre`**: `...prePlugins` (Oxc 변환·CSS 처리보다 선행)
3. **Vite 코어**: `oxcResolvePlugin`, `htmlInlineProxyPlugin`, `cssPlugin`, `oxcRuntimePlugin`, `oxcPlugin`, `nativeJsonPlugin`, `wasmHelperPlugin`, `webWorkerPlugin`, `assetPlugin`
4. **사용자 일반**: `...normalPlugins` (`enforce` 미지정 기본 슬롯)
5. **치환·빌드 사전**: `definePlugin`, `cssPostPlugin`, `buildHtmlPlugin`, `...buildPlugins.pre`, `dynamicImportVarsPlugin`, `importGlobPlugin`
6. **사용자 `post`**: `...postPlugins`
7. **빌드 후처리·서버 말단**: `...buildPlugins.post`, `clientInjectionsPlugin`, `cssAnalysisPlugin`, `importAnalysisPlugin`

훅 단위 `order: 'pre' | 'post'`는 `plugins/index.ts`의 `getSortedPluginsByHook()`이 단일 배열에 직접 `splice`해 정렬하고 `Map`에 캐싱합니다. `getPluginHookHandler()`는 핸들러를 `tagHandlerErrors()`로 감싸 `WeakMap`에 캐싱해 예외 시 `err.plugin`·`err.hook`을 자동 태깅합니다.

멀티 런타임(`client`, `ssr`, Edge) 분기는 `plugin.ts`의 `applyToEnvironment`와 `resolveEnvironmentPlugins()`가 담당합니다. `false`면 제외, `true`면 유지, `Plugin` 배열을 반환하면 환경 전용 인스턴스로 교체합니다. 실제로 `plugins/index.ts`의 `aliasPlugin`은 번들 환경(`environment.config.isBundled`)이면서 `customResolver`가 없을 때 `rolldown/experimental`의 `nativeAliasPlugin`으로 교체하고, `oxcRuntimePlugin`은 `!environment.config.isBundled`일 때만 적용해 프로덕션 중복을 피합니다.

> `resolveEnvironmentPlugins()`는 `applyToEnvironment`가 반환한 플러그인의 `config`·`configEnvironment`·`configureServer`·`configResolved`를 경고 후 무시합니다. 앱 전역 훅은 환경 생성 전에 이미 실행되기 때문입니다.
{: .prompt-warning }

---

## 4. EnvironmentPluginContainer와 Vite 8 훅 필터 최적화

개발 서버(`vite`)는 번들링 없이 브라우저 ESM 요청마다 모듈을 변환합니다. 이때 Rolldown의 빌드 훅 규약을 개발 서버에서 재현하는 계층이 `packages/vite/src/node/server/pluginContainer.ts`의 `EnvironmentPluginContainer`입니다.

```mermaid
flowchart TD
    REQ["모듈 요청 (id)"] --> RES["resolveId (hookFirst)<br/>filter.id 검사 후 첫 결과 반환"]
    RES --> LOAD["load (hookFirst)<br/>filter.id 검사 후 소스 반환"]
    LOAD --> TR["transform (hookSequential)<br/>filter: moduleType -> id -> code"]
    TR --> MAP["sourcemapChain 결합<br/>최종 ESM 코드 응답"]
```

`EnvironmentPluginContainer`의 핵심 실행 규약은 세 가지입니다.

- **`resolveId` (`hookFirst`)**: 첫 non-null 결과에서 `break`하며, 외부 URL이나 `\0` 접두사 모듈은 `normalizePath(id)`를 건너뜁니다.
- **`load` (`hookFirst`)와 `transform` (`hookSequential`)**: `load`는 첫 응답에서 종료하고, `transform`은 매칭 플러그인을 순회하며 `code`·`moduleType`과 `ctx.sourcemapChain`을 누적합니다.
- **개발 컨텍스트 경계**: `getModuleInfo(id)`는 `Proxy`로 미지원 속성 접근 시 예외를 던지며, `this.meta`(`viteVersion`·`rollupVersion`·`rolldownVersion`)와 `this.environment`를 제공합니다.

Vite 8의 핵심 성능 개선은 **선언형 훅 `filter`**입니다. 핸들러 내부의 `if` 분기는 프로덕션 빌드마다 Rust–JS 경계를 호출하지만, `plugin.ts`의 객체 훅 `filter`를 선언하면 Rust 측에서 사전 필터링됩니다.

```typescript
// Vite 8 Rolldown 선언형 훅 필터 예시
import type { Plugin } from 'vite';

export function filteredTransformPlugin(): Plugin {
  return {
    name: 'vite-plugin-filtered-transform',
    transform: {
      // 빌드에서는 Rust(Rolldown)가, 개발에서는 EnvironmentPluginContainer가 사전 평가합니다.
      filter: {
        id: {
          include: [/\.feature\.ts$/],
          exclude: [/node_modules/],
        },
        code: '__FEATURE_FLAG__',
      },
      handler(code, id) {
        return code.replaceAll('__FEATURE_FLAG__', JSON.stringify(id));
      },
    },
  };
}
```

개발 서버에서도 `plugins/index.ts`의 `getCachedFilterForPlugin()`이 필터를 `WeakMap`에 캐싱해 핸들러 호출 전에 건너뜁니다. `plugins/pluginFilter.ts`의 `createFilterForTransform()`은 **`moduleType` → `id` → `code`** 순으로 단락 평가하고, `RegExp` 매칭 후 `pattern.lastIndex = 0`으로 초기화해 `g`/`y` 플래그 오염을 막습니다.

---

## 5. 실무 예제 1·2: 가상 모듈과 개발 서버 Mock 미들웨어

이제 Vite 7과 Vite 8에서 모두 동작하는 실무 커스텀 플러그인 2종을 먼저 구현합니다.

### 예제 1. 가상 모듈 플러그인 (`vite-plugin-build-info`)

디스크에 파일을 쓰지 않고 Git 커밋 해시와 빌드 시각을 런타임 모듈로 제공하는 패턴입니다. 가상 모듈의 HMR 무효화 심화는 [Vite 가상 모듈 심화 가이드](/posts/vite-plugin-virtual-modules-in-depth/)에서 별도로 다루었습니다.

```typescript
// plugins/buildInfoPlugin.ts
import type { Plugin } from 'vite';
import { execSync } from 'child_process';

export function buildInfoPlugin(): Plugin {
  const virtualModuleId = 'virtual:build-info';
  const resolvedVirtualModuleId = '\0' + virtualModuleId;

  let commitHash = 'unknown';
  try {
    commitHash = execSync('git rev-parse --short HEAD').toString().trim();
  } catch {
    commitHash = 'dev-workspace';
  }

  return {
    name: 'vite-plugin-build-info',

    // 1. 가상 모듈 ID 해석 (Vite 8 전용이라면 filter: { id: /^virtual:build-info$/ } 추가)
    resolveId(id: string) {
      if (id === virtualModuleId) {
        return resolvedVirtualModuleId;
      }
      return null;
    },

    // 2. 가상 모듈 소스 생성 (Vite 8 전용이라면 filter: { id: /^\0virtual:build-info$/ } 추가)
    load(id: string) {
      if (id === resolvedVirtualModuleId) {
        const buildData = {
          commitHash,
          buildTime: new Date().toISOString(),
          nodeVersion: process.version,
          bundler: 'rolldown-ready',
          environment: process.env.NODE_ENV || 'development'
        };

        return `export default ${JSON.stringify(buildData, null, 2)};`;
      }
      return null;
    }
  };
}
```

`execSync`를 초기화 시점에 1회만 실행해 재로드 비용을 없앴고, `\0` 접두사로 경로 정규화와 타 플러그인의 디스크 I/O를 우회했습니다. Vite 8 전용이라면 `resolveId`·`load`에 `filter`를 붙여 불필요한 JS 브리지 호출을 차단할 수 있습니다.

```typescript
// src/vite-env.d.ts
declare module 'virtual:build-info' {
  interface BuildInfo {
    commitHash: string;
    buildTime: string;
    nodeVersion: string;
    bundler: string;
    environment: string;
  }
  const buildInfo: BuildInfo;
  export default buildInfo;
}

// src/main.ts
import buildInfo from 'virtual:build-info';

console.log('App initialized with Build Info:', buildInfo);
```

프로덕션 빌드 결과 디스크 아티팩트 없이 메타데이터가 번들에 인라인됩니다. 클라이언트 번들은 공개 코드이므로 커밋 해시·시각 같은 진단 값만 넣고 비밀 키는 절대 포함하지 않습니다.

![virtual:build-info 가상 모듈 빌드 및 주입 검증](/assets/images/2026-10-11/vite-virtual-module-build-info-terminal.png)
_그림 1. `virtual:build-info` 가상 모듈 빌드 결과와 메타데이터 주입 확인 화면_

### 예제 2. 개발 서버 Mock API 미들웨어 플러그인 (`vite-plugin-mock-dev-server`)

`configureServer`에 `connect` 미들웨어를 직접 등록하면 Vite 내장 미들웨어(SPA fallback 포함)보다 **먼저** 실행되어 같은 포트에서 Mock JSON을 즉시 응답할 수 있습니다(후처리가 필요하면 `return () => { ... }` 반환).

```typescript
// plugins/mockDevServerPlugin.ts
import type { Plugin, ViteDevServer } from 'vite';
import type { IncomingMessage, ServerResponse } from 'http';

export function mockDevServerPlugin(): Plugin {
  return {
    name: 'vite-plugin-mock-dev-server',
    // 개발 서버(serve) 모드에서만 동작하도록 제한
    apply: 'serve',

    // Vite 전용 개발 서버 제어 훅
    configureServer(server: ViteDevServer) {
      server.middlewares.use((req: IncomingMessage, res: ServerResponse, next: () => void) => {
        // 1. GET /api/mock/ping 핸들러
        if (req.method === 'GET' && req.url === '/api/mock/ping') {
          res.setHeader('Content-Type', 'application/json');
          res.statusCode = 200;
          res.end(
            JSON.stringify({
              status: 'success',
              message: 'pong',
              source: 'vite-plugin-mock-dev-server',
              serverTime: new Date().toISOString()
            })
          );
          return;
        }

        // 2. POST /api/mock/users 핸들러
        if (req.method === 'POST' && req.url === '/api/mock/users') {
          let body = '';
          req.on('data', (chunk) => {
            body += chunk;
          });
          req.on('end', () => {
            try {
              const parsed = JSON.parse(body || '{}');
              res.setHeader('Content-Type', 'application/json');
              res.statusCode = 200;
              res.end(
                JSON.stringify({
                  code: 200,
                  data: {
                    id: 'usr_99812',
                    name: parsed.name || 'Anonymous',
                    role: parsed.role || 'Member',
                    createdAt: new Date().toISOString()
                  }
                })
              );
            } catch {
              res.statusCode = 400;
              res.end(JSON.stringify({ error: 'Invalid JSON payload' }));
            }
          });
          return;
        }

        // 일치하는 mock 라우트가 없으면 다음 Vite 미들웨어로 위임
        next();
      });
    }
  };
}
```

`apply: 'serve'`로 프로덕션 빌드 유입을 막고, 매칭되지 않은 요청에는 반드시 `next()`를 호출해야 정적 에셋과 HMR 요청이 막히지 않습니다.

![Vite Connect 미들웨어 기반 Mock API 호출 결과](/assets/images/2026-10-11/vite-mock-dev-server-middleware-curl.png)
_그림 2. Vite 개발 서버 Connect 미들웨어로 등록한 Mock API의 `curl` 호출 검증 결과_

---

## 6. 실무 예제 3: 환경별 HTML 태그 주입과 플러그인 조합

세 번째 예제는 `configResolved`에서 `command`·`mode`를 읽어 `transformIndexHtml`로 메타 태그와 프로덕션 전용 Google Analytics 스크립트를 주입합니다. 함수형 `transformIndexHtml`은 Vite 내부 HTML 변환 **이후**에 실행되며, 사전 치환이 필요하면 `{ order: 'pre', handler }` 객체를 씁니다.

```typescript
// plugins/htmlEnvInjectPlugin.ts
import type { Plugin, HtmlTagDescriptor } from 'vite';

interface HtmlEnvInjectOptions {
  gaMeasurementId?: string;
  appVersion?: string;
}

export function htmlEnvInjectPlugin(options: HtmlEnvInjectOptions = {}): Plugin {
  let isProduction = false;

  return {
    name: 'vite-plugin-html-env-inject',

    // Vite 설정 확정 훅: 실행 환경 확인
    configResolved(config) {
      isProduction = config.command === 'build' && config.mode === 'production';
    },

    // Vite 전용 HTML 변환 훅
    transformIndexHtml(html: string) {
      const tags: HtmlTagDescriptor[] = [];

      // 1. 기본 빌드 메타 태그 주입
      tags.push(
        {
          tag: 'meta',
          attrs: { name: 'build-version', content: options.appVersion || 'v1.0.0' },
          injectTo: 'head'
        },
        {
          tag: 'meta',
          attrs: { name: 'build-environment', content: isProduction ? 'production' : 'development' },
          injectTo: 'head'
        }
      );

      // 2. 프로덕션 환경에서만 Google Analytics 스크립트 주입
      if (isProduction && options.gaMeasurementId) {
        tags.push(
          {
            tag: 'script',
            attrs: {
              async: true,
              src: `https://www.googletagmanager.com/gtag/js?id=${options.gaMeasurementId}`
            },
            injectTo: 'head'
          },
          {
            tag: 'script',
            children: `
              window.dataLayer = window.dataLayer || [];
              function gtag(){dataLayer.push(arguments);}
              gtag('js', new Date());
              gtag('config', '${options.gaMeasurementId}');
            `,
            injectTo: 'head'
          }
        );
      }

      return {
        html,
        tags
      };
    }
  };
}
```

세 플러그인을 `vite.config.ts`에 함께 등록하면 `vite build` 시 `mockDevServerPlugin()`은 자동 제외되고 나머지 두 플러그인만 동작합니다.

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import { buildInfoPlugin } from './plugins/buildInfoPlugin';
import { mockDevServerPlugin } from './plugins/mockDevServerPlugin';
import { htmlEnvInjectPlugin } from './plugins/htmlEnvInjectPlugin';

export default defineConfig({
  plugins: [
    buildInfoPlugin(),
    mockDevServerPlugin(),
    htmlEnvInjectPlugin({
      gaMeasurementId: 'G-XXXXXXX',
      appVersion: 'v1.4.2'
    })
  ]
});
```

빌드 산출물 `dist/index.html`에서 `<head>` 태그 주입을 확인합니다. 실무에서는 인라인 `<script>`의 CSP(`script-src`) 허용 여부와 `gaMeasurementId` 화이트리스트 검증을 함께 챙겨야 합니다.

![dist/index.html 동적 주입 메타 태그 및 GA 스크립트 검증](/assets/images/2026-10-11/vite-html-transform-injected-tags.png)
_그림 3. 프로덕션 빌드 후 `dist/index.html`에 메타 태그와 GA 스크립트가 자동 주입된 결과_

---

## 7. 운영 함정, Rolldown 마이그레이션 점검과 정리

Vite 8 Rolldown 환경으로 커스텀 플러그인을 이전할 때 소스 구조에서 비롯되는 대표 함정 네 가지를 먼저 점검해야 합니다.

> **Rolldown 전환 시 4가지 함정**
> 1. **선언형 `filter` 누락**: `filter` 없는 `transform`은 모든 모듈마다 Rust–JS 경계를 호출하므로 `filter: { id, code, moduleType }`를 선언합니다.
> 2. **`applyToEnvironment` 내부 앱 훅**: 반환 플러그인의 `config`·`configEnvironment`·`configureServer`·`configResolved`는 경고 후 무시됩니다.
> 3. **개발 `ModuleInfo` Proxy와 HMR**: `getModuleInfo()` 미지원 속성 접근 시 예외가 나며, 멀티 환경 HMR은 `handleHotUpdate` 대신 `hotUpdate`(`this.environment.hot.send`)를 씁니다.
> 4. **미지원 훅·옵션 키**: `shouldTransformCachedModule`은 no-op이며, 번들러 옵션은 `build.rolldownOptions` 기준으로 점검합니다.
{: .prompt-warning }

적용 전 점검할 5가지 체크리스트입니다.

- **범위 격리**: 개발 전용 `apply: 'serve'`와 멀티 환경 `applyToEnvironment`를 확인합니다.
- **가상 모듈 보안**: `\0` 접두사와 클라이언트 번들 내 비밀 값 미포함을 점검합니다.
- **훅 필터**: Vite 8 `filter` 선언 또는 핸들러 최상단 조기 `return null`을 유지합니다.
- **양쪽 검증**: `vite` 개발 요청과 `vite build` 산출물(`dist/`)을 모두 확인합니다.
- **실행 순서**: `oxcPlugin`·`cssPlugin`과의 상대 위치가 필요하면 `enforce`·`order`를 명시합니다.

Vite 플러그인은 `sortUserPlugins`, `resolvePlugins`, `resolveEnvironmentPlugins`, `EnvironmentPluginContainer`, Rolldown 네이티브 필터가 맞물린 확장 지점입니다. 이 경계에 맞춰 최소 범위로 개입하면 Vite 7과 Vite 8 모두에서 빠르고 안정적인 빌드를 유지할 수 있습니다.

### 참고 자료

{% linkpreview "https://vite.dev/guide/api-plugin.html" %}

{% linkpreview "https://vite.dev/blog/announcing-vite8" %}

{% linkpreview "https://rolldown.rs/apis/plugin-api/hook-filters" %}
