---
title: "Vite 8 플러그인 생명주기 훅 구조와 Rolldown 필터 분석"
description: "Vite 8.4와 Rolldown 1.4 소스를 기준으로 Vite 전용 훅, EnvironmentPluginContainer의 공용 훅 실행 방식, enforce·order 정렬 규칙, Rust 측 훅 필터를 분석합니다."
date: 2026-09-21 12:00:00 +0900
tags: [vite, vite-plugin, rollup, build-tools]
alt_url: /en/posts/vite-plugin-lifecycle-hooks-overview/
mermaid: true
---

> Vite 플러그인은 개발 서버의 온디맨드 요청과 프로덕션 Rolldown 번들링을 단일 인터페이스로 처리합니다. `vitejs/vite` `v8.4.3`(`rolldown@~1.4.0`) 소스를 기준으로 Vite 전용 훅, 공용 훅, 정렬 규칙, Rust 측 훅 필터를 정리합니다.

> 본 문서는 `vitejs/vite` `v8.4.3`과 `rolldown@~1.4.0`의 `plugin.ts`, `pluginContainer.ts`, `plugins/index.ts`, `pluginFilter.ts` 소스를 기준으로 작성했습니다.
{: .prompt-info }

## 1. 두 실행 경로를 하나의 인터페이스로 묶는 구조

개발 서버와 프로덕션 빌드가 서로 다른 플러그인 API를 강제하면 변환 로직을 이중 관리해야 합니다. Vite 8은 프로덕션 번들러를 Rollup에서 Rust 기반 Rolldown으로 바꾸면서도 단일 플러그인 인터페이스를 유지했습니다.

`packages/vite/src/node/plugin.ts`의 `Plugin`은 `RolldownPlugin`을 직접 확장합니다. Vite는 `MinimalPluginContext`에 `environment`를, `PluginContextMeta`에 `viteVersion`을 보강하고, `pluginContainer.ts`의 `basePluginContextMeta`가 `viteVersion`, `rollupVersion`, `rolldownVersion`을 함께 노출합니다.

다만 실행 수명은 다릅니다. 개발 서버(`serve`)는 모듈 해석·로드·변환만 요청 시점에 실행하고 출력 생성(`bundle.generate()`)은 호출하지 않으며, 빌드(`build`)에서는 Rolldown이 전체 모듈 그래프를 순회해 출력 훅까지 끝까지 실행합니다. 또한 Environment API에서는 `applyToEnvironment`가 반환한 환경 플러그인에 `config`, `configEnvironment`, `configureServer`, `configResolved`를 선언하면 `resolveEnvironmentPlugins`가 경고 후 무시합니다.

## 2. 설정·서버·HMR을 담당하는 Vite 전용 훅

Vite 전용 훅은 번들러가 다루지 않는 설정 병합, 서버 미들웨어, `index.html`, HMR을 제어합니다.

```mermaid
flowchart TD
    A["config · configEnvironment<br/>루트·환경별 설정 병합"] --> B["configResolved<br/>최종 설정 객체 확정"]
    B --> C["configureServer<br/>미들웨어·웹소켓 등록"]
    B --> D["options · buildStart<br/>환경별 컨테이너 초기화"]
    C --> E["요청 시 transformIndexHtml<br/>resolveId · load · transform"]
    D --> E
```

- **`config(config, env)`**: `ConfigPluginContext`를 받으며 `this.environment`와 `meta.watchMode`가 없습니다. `UserConfig`를 수정하거나 `Omit<UserConfig, 'plugins'>`를 반환해 병합하며, 새 플러그인 주입은 반영되지 않습니다.
- **`configEnvironment(name, config, env)`**: 루트 기본값이 반영된 `EnvironmentOptions`로 환경별 설정을 개별 조정합니다.
- **`configResolved(resolvedConfig)`**: 최종 `ResolvedConfig`를 받아 클로저에 보관합니다.
- **`configureServer` · `configurePreviewServer` · `closeServer`**: 미들웨어 훅은 **직렬** 실행되며 반환 함수는 내부 미들웨어 이후 후처리로 예약됩니다. `closeServer(reason)`은 `'restart'`/`'close'`와 함께 **병렬** 실행됩니다.
- **`transformIndexHtml(html, ctx)`**: 기본은 내장 변환 **이후** 실행이며, 사전 개입은 `{ order: 'pre', handler }`를 씁니다([index.html 동적 변환](/posts/vite-plugin-transform-index-html/)).
- **`handleHotUpdate` vs `hotUpdate`**: `handleHotUpdate`는 앱 수준(`server.ws.send()`), `hotUpdate`는 `DevEnvironment` 단위로 `EnvironmentModuleNode`를 필터링하거나 `this.environment.hot.send()`를 호출합니다([HMR 내부 동작](/posts/vite-hmr-internals-and-custom-api/)).

## 3. EnvironmentPluginContainer가 실행하는 Rollup·Rolldown 공용 훅

개발 서버에서는 `server/pluginContainer.ts`의 `EnvironmentPluginContainer`가 공용 훅을 실행합니다. 생성 직후 `resolveRolldownOptions()`가 `build.rolldownOptions` 기반으로 `options` 훅을 순차 실행합니다.

- **`buildStart`**: `hookParallel` 병렬 실행(`sequential: true`는 앞선 Promise 완료 후 단독 실행). 개발 모드는 기본 `client`만 1회 호출하며 전 환경 실행은 `perEnvironmentStartEndDuringDev: true`가 필요합니다.
- **`resolveId`**: 최초 반환 우선(`hookFirst`). 외부 URL이나 `\0` [가상 모듈](/posts/vite-plugin-virtual-modules-in-depth/)이 아니면 `normalizePath`를 적용하고 `skipSelf: true`는 `skipCalls`로 자기 재귀를 막습니다.
- **`load`**: 최초 반환 우선. `meta`를 `moduleInfo.meta`에 병합하고 `addWatchFile()` 목록(`_addedImports`)을 `transform`으로 넘깁니다.
- **`transform`**: 순차 체인으로 `code`·`moduleType`을 전달하고 `sourcemapChain`을 `combineSourcemaps`로 병합합니다.
- **`buildEnd` · `closeBundle`**: `container.close()`가 `Promise.allSettled(this._processesing)`으로 진행 중인 훅을 비운 뒤 정리합니다.

| 항목 | 개발 (`EnvironmentPluginContainer`) | 빌드 (`Rolldown`) | 대응 |
| :--- | :--- | :--- | :--- |
| 출력 훅 (`renderChunk`, `generateBundle`) | 미호출 | 호출 | `apply: 'build'` |
| `emitFile` · `setAssetSource` · `getFileName` | 경고 후 `''` | 지원 | dev 분기 |
| `getModuleInfo(id)` | `{ id, meta }` `Proxy` | 전체 | 타 속성 금지 |
| `magicString` · `ast` (`transform`) | `undefined` | 제공 | `this.parse()` |
| `options.ssr` | 폐기 경고 | 유지 | `environment.config.consumer` |

## 4. 플러그인 정렬 순서와 실행 환경 분기 규칙

`plugins/index.ts`의 `resolvePlugins`는 최종 플러그인 배열을 7개 계층으로 조립합니다.

1. **Alias**: `optimizedDepsPlugin`, `preAliasPlugin`, `aliasPlugin` (번들링·커스텀 리졸버 없음이면 Rust `nativeAliasPlugin`)
2. **`enforce: 'pre'`**: `...prePlugins`
3. **Vite 코어**: `oxcResolvePlugin`, `cssPlugin`, `oxcPlugin`, `nativeJsonPlugin`, `assetPlugin`
4. **일반**: `...normalPlugins`
5. **빌드·후속 코어**: `definePlugin`, `cssPostPlugin`, `buildHtmlPlugin`, `...buildPlugins.pre`, `importGlobPlugin`
6. **`enforce: 'post'`**: `...postPlugins`
7. **후처리·서버 마무리**: `...buildPlugins.post`, `clientInjectionsPlugin`, `cssAnalysisPlugin`, `importAnalysisPlugin`

`getSortedPluginsByHook`가 훅별로 `pre`·`normal`·`post` 커서를 써서 `order`를 재정렬하므로 개별 `hook.order: 'pre'`가 `enforce`보다 우선합니다. 모든 핸들러는 `tagHandlerErrors`로 감싸져 `err.plugin`·`err.hook`이 자동 기록됩니다.

| 수단 | 범위 | 시점 | 용도 |
| :--- | :--- | :--- | :--- |
| `enforce: 'pre' \| 'post'` | 플러그인 | `resolvePlugins` | 전처리기(`pre`), 분석기(`post`) |
| `hook.order: 'pre' \| 'post'` | 단일 훅 | `getSortedPluginsByHook` | 단일 훅 이동 |
| `apply: 'serve' \| 'build' \| fn` | 플러그인 | 설정 해석 | 목(`serve`), 압축(`build`) |
| `applyToEnvironment(env)` | 환경별 | `resolveEnvironmentPlugins` | 환경별 구현 분기 |

원본 TypeScript·JSX 파싱 목적이 아니면 `enforce: 'pre'`를 피해야 합니다. `oxcPlugin`·`oxcResolvePlugin` 앞에 끼어들면 타입 처리와 Alias 해석 충돌 위험이 커집니다.

## 5. Vite 8 Rolldown의 Rust 측 훅 필터와 FFI 비용 절감

Vite 8에서 Rolldown(`~1.4.0`)은 모듈 그래프와 Oxc 파싱을 Rust 멀티스레드에서 수행합니다. JS 플러그인의 `resolveId`, `load`, `transform`이 호출될 때마다 Rust와 Node.js 간 N-API(FFI) 직렬화 비용이 발생합니다.

```typescript
// 기존 패턴: 모든 모듈이 Rust -> JS FFI를 통과한 뒤 JS에서 탈출
transform(code, id) {
  if (!id.endsWith('.md')) return null;
  return compileMarkdown(code);
}
```

수천 개 모듈 중 `.md`가 소수여도 매 모듈마다 FFI 경계를 넘게 됩니다. Vite 8은 `ObjectHook`의 선언형 **`filter`**로 이를 차단합니다(`plugin.ts`).

- **`resolveId`**: `filter: { id?: StringFilter<RegExp> }` (`RegExp`만 허용)
- **`load`**: `filter: { id?: StringFilter }` (glob·`RegExp`·`include`/`exclude`)
- **`transform`**: `filter: { id?: StringFilter, code?: StringFilter, moduleType?: ModuleTypeFilter }`

빌드에서는 Rolldown이 Rust에서 먼저 걸러 JS 호출을 건너뛰고, 개발 서버에서는 `getCachedFilterForPlugin`이 같은 `filter`를 캐싱해 컨테이너 루프 직전에 평가합니다. `pluginFilter.ts`의 `createFilterForTransform`은 **`moduleType` → `id` → `code`** 순으로 단락 평가하며 `exclude`를 `include`보다 먼저 검사하고 `pattern.lastIndex = 0`을 초기화합니다.

```typescript
// plugins/vite-plugin-markdown-filter.ts
import type { Plugin } from 'vite';

export function markdownFilterPlugin(): Plugin {
  return {
    name: 'vite-plugin-markdown-filter',
    transform: {
      filter: {
        id: { include: /\.md$/, exclude: /node_modules/ },
        code: { include: '---' }, // 프론트매터가 있는 파일만 JS 진입
      },
      handler(code) {
        return {
          code: `export const rawMarkdown = ${JSON.stringify(code)};\n`,
          map: null,
        };
      },
    },
  };
}
```

`importer`나 동적 상태 조건은 `filter`로 표현할 수 없으므로 **1차로 `filter`가 무관한 모듈을 Rust에서 걸러내고 2차로 세부 분기만 `handler`에 남깁니다**.

## 6. 생명주기 훅 추적 플러그인 구현과 실행 결과 비교

`configEnvironment`, `hotUpdate`, `this.environment.name`, `filter`를 반영한 추적 플러그인으로 개발 서버와 빌드의 차이를 확인할 수 있습니다. 각 모듈 훅은 `null`을 반환해 호출 시점만 기록합니다.

```typescript
// plugins/vite-plugin-lifecycle-tracer.ts
import type { Plugin, ResolvedConfig, ViteDevServer } from 'vite';

export function lifecycleTracerPlugin(targetPattern = /\/src\/main\.ts$/): Plugin {
  let resolvedConfig: ResolvedConfig;
  const startTime = Date.now();
  const log = (hook: string, detail: string) => {
    const elapsed = String(Date.now() - startTime).padStart(4, ' ');
    console.log(`[+${elapsed}ms] [${hook}] ${detail}`);
  };

  return {
    name: 'vite-plugin-lifecycle-tracer',
    enforce: 'pre',
    config(_config, env) {
      log('config', `command=${env.command}, mode=${env.mode}`);
      return { define: { __LIFECYCLE_DEBUG__: true } };
    },
    configEnvironment(name, envConfig) {
      log('configEnvironment', `env=${name}, consumer=${envConfig.consumer ?? 'default'}`);
    },
    configResolved(config) {
      resolvedConfig = config;
      log('configResolved', `envs=${Object.keys(config.environments).join(',')}`);
    },
    configureServer(server: ViteDevServer) {
      log('configureServer', 'HTTP DevServer middleware attached');
      server.httpServer?.once('listening', () => {
        log('server:ready', `base=${resolvedConfig.base}`);
      });
    },
    hotUpdate(ctx) {
      log('hotUpdate', `env=${this.environment.name}, file=${ctx.file}, modules=${ctx.modules.length}`);
      return ctx.modules;
    },
    options(rolldownOptions) {
      log('options', `env=${this.environment.name}`);
      return rolldownOptions;
    },
    buildStart() {
      log('buildStart', `env=${this.environment.name}, vite=${this.meta.viteVersion}, rolldown=${this.meta.rolldownVersion}`);
    },
    resolveId: {
      filter: { id: /^\/src\/main|^index\.html$/ },
      handler(source, importer) {
        log('resolveId', `env=${this.environment.name}, ${source} <- ${importer ?? 'entry'}`);
        return null;
      },
    },
    load: {
      filter: { id: targetPattern },
      handler(id) {
        log('load', `env=${this.environment.name}, ${id}`);
        return null;
      },
    },
    transform: {
      filter: { id: targetPattern },
      handler(code, id) {
        log('transform', `env=${this.environment.name}, ${id} (${code.length} bytes)`);
        return null;
      },
    },
    transformIndexHtml(html) {
      log('transformIndexHtml', 'index.html transform executed');
      return html;
    },
    buildEnd() {
      log('buildEnd', `env=${this.environment.name}`);
    },
    closeBundle() {
      log('closeBundle', `env=${this.environment.name}`);
    },
  };
}
```

![Vite 개발 서버 환경에서 플러그인 생명주기 훅 실행 추적 로그](/assets/images/2026-09-21/vite-lifecycle-hooks-dev-server-trace.png)
_그림 1. 개발 서버 기동 후 브라우저 요청 시 모듈 훅이 온디맨드로 실행되는 로그._

개발 서버는 리스닝 전 `config` → `configEnvironment` → `configResolved` → `configureServer` → `options` → `buildStart`만 실행합니다. 브라우저가 `index.html`과 `/src/main.ts`를 요청할 때 `transformIndexHtml`과 `resolveId` → `load` → `transform`이 동작하며, 파일 저장 시 `hotUpdate`가 영향 모듈만 전송합니다.

![Vite 프로덕션 빌드 파이프라인에서 생명주기 훅 소요 시간 프로파일링 결과](/assets/images/2026-09-21/vite-lifecycle-hooks-build-trace.png)
_그림 2. 프로덕션 빌드 시 전체 모듈 그래프 순회와 출력 훅·`closeBundle` 트레이스._

빌드에서는 서버 훅이 생략되고 `buildStart` 직후 연결된 모든 모듈을 변환한 뒤 `renderChunk`, `generateBundle`, `buildEnd`, `closeBundle`로 `dist/` 출력이 끝납니다.

## 7. 운영 함정과 실무 적용 체크리스트

> **주의: 개발·빌드 수명과 컨텍스트 불일치**
> - **상태 오염**: 개발 서버·`sharedDuringBuild: true`에서 모듈 ID만으로 캐싱하면 클라이언트·SSR 결과가 섞입니다. `environment.name`을 키에 넣거나 `WeakMap<Environment, Cache>`으로 격리합니다.
> - **초기화 블로킹 I/O**: `config`, `configEnvironment`, `buildStart`의 무거운 I/O는 콜드 스타트를 지연시키므로 `load`·`transform`으로 미룹니다.
> - **빌드 전용 API**: `emitFile()`, `getModuleInfo()` 미지원 속성은 `serve`에서 경고·예외를 내므로 `environment.mode === 'dev'`로 분기합니다.
> - **폐기 예정 `options.ssr`**: `removePluginHookSsrArgument` 대상이므로 `environment.config.consumer === 'server'`를 씁니다.
> - **`filter` 누락**: `filter` 없는 `transform`은 Rust → JS FFI 호출을 누적시킵니다.
{: .prompt-warning }

1. 출력 훅·`emitFile()`은 `apply: 'build'`, 개발 미들웨어는 `apply: 'serve'`로 제한합니다.
2. `resolveId`·`load`·`transform`에 선언형 `filter`를 적용합니다.
3. 불필요한 `enforce: 'pre'`를 피하고 단일 훅 이동은 `hook.order`를 씁니다.
4. `options?.ssr`은 `environment.config.consumer`로, `handleHotUpdate`는 `hotUpdate`와 `environment.hot.send()`로 이전합니다.
5. 워처·타이머·소켓이 `closeServer('restart')`·`closeBundle`에서 해제되는지 확인합니다.

### 참고 자료

{% linkpreview "https://vite.dev/guide/api-plugin.html" %}

{% linkpreview "https://vite.dev/guide/api-environment-plugins.html" %}

{% linkpreview "https://vite.dev/guide/migration.html" %}
