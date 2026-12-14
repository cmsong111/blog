---
title: "Astro createVite 소스로 보는 Vite 기반 메타 프레임워크 코어 설계"
description: "withastro/astro의 create-vite.ts 소스를 분석해 configFile 차단, 내부 플러그인 스택 조립, vitefu 패키지 크롤링, dev CSS Modules HMR, mergeConfig 병합 전략을 정리합니다."
date: 2026-12-09 12:00:00 +0900
tags: [vite, vite-plugin, architecture, build-tools, frontend]
alt_url: /en/posts/astro-create-vite-meta-framework-core-design/
mermaid: true
---

> 사내 웹 개발 프레임워크를 Vite 위에 올릴 때 가장 먼저 무너지는 지점은 서비스 저장소마다 복제되는 `vite.config.ts`와 플러그인 순서 충돌입니다. `withastro/astro`의 `create-vite.ts` 실제 소스를 바탕으로, 프레임워크 코어가 Vite의 설정 주도권, 의존성 탐색, 개발 환경 HMR, 설정 병합을 어떻게 통제하는지 정리합니다.

> 본 문서는 2026년 12월 기준 `withastro/astro` 저장소(`astro@7.5.1`, `packages/astro/src/core/create-vite.ts`, `vite@^8.4.2`, `@astrojs/compiler-rs@^0.6.0`)의 소스를 직접 확인해 작성했습니다.
{: .prompt-info }

## 1. 사내 Vite 래퍼가 서비스 확장에서 무너지는 지점

사내 프론트엔드 플랫폼 팀이 공통 프레임워크를 만들 때 첫 시도는 대부분 비슷합니다. 공통 `vite.config.ts` 프리셋 패키지를 배포하고 각 저장소에서 불러다 쓰는 방식입니다. 서비스가 2~3개뿐인 단순 SPA라면 이 구조로도 충분합니다.

하지만 서비스가 5개를 넘어가고 SSR, 파일 기반 라우팅, 사내 디자인 시스템 패키지, 환경 변수 스키마 검증이 붙기 시작하면 설정 소유권이 서비스 저장소에 남아 있다는 점이 발목을 잡습니다.

- **플러그인 순서 붕괴**: 서비스 팀이 커스텀 플러그인을 앞뒤로 덧붙이면서 `enforce`나 `apply` 조건이 꼬이고, 개발 서버에서는 정상인데 프로덕션 빌드에서만 라우트 매니페스트가 비는 장애가 납니다.
- **SSR `node_modules` 외부화 충돌**: Vite는 기본적으로 `node_modules` 패키지를 SSR 외부 의존성으로 취급합니다. 프레임워크 컴포넌트를 담은 사내 UI 패키지를 Node가 직접 해석하지 못해 오류가 나고, 매번 전사 저장소의 `ssr.noExternal`을 수동 갱신하게 됩니다.
- **개발 전용 기능의 빌드 누수**: 개발 서버 미들웨어, 에러 오버레이, 파일 워처가 `build` 경로에서 깔끔하게 격리되지 않으면 CI 빌드 시간이 늘어나고 파일 디스크립터 한도를 건드립니다.
- **번들러 강결합**: 전용 템플릿 변환이 특정 Vite·Rollup 훅에 깊게 묶여 있으면 메이저 업그레이드마다 모든 서비스 설정을 함께 고쳐야 합니다.

Astro는 Vite를 사용자가 직접 조작하는 CLI 번들러로 두지 않습니다. 대신 **`createVite()` 중앙 오케스트레이터가 `vite.InlineConfig`와 수명 주기를 소유하는 저수준 엔진**으로 다룹니다.

## 2. 단일 파일 컴파일러와 Vite 모듈 그래프의 책임 분리

`create-vite.ts`를 읽기 전에 먼저 짚어야 할 경계가 있습니다. Astro 코어는 **단일 파일 변환(컴파일러)과 모듈 그래프 오케스트레이션(Vite)을 엄격히 분리**합니다.

- **단일 파일 컴파일러(`@astrojs/compiler-rs`)**: `.astro` 파일 하나만 받아 프론트매터(`---`) 분리, CSS 스코핑, 서버 `render()` 함수 변환까지만 수행합니다. 다른 파일의 `import`나 청크 분할, HMR은 전혀 알지 못합니다.
- **Vite 오케스트레이터(`createVite`)**: 컴파일된 JS·CSS 모듈을 받아 모듈 그래프를 구성하고, 타 프레임워크 플러그인 통합, HMR, 코드 스플리팅, 에셋 해싱을 전담합니다.

```mermaid
flowchart TD
    A["프레임워크 설정 (astro.config)"] --> B["createVite() 중앙 조립"]
    B --> C["단일 파일 컴파일러 (@astrojs/compiler-rs)"]
    B --> D["내부 Vite 플러그인 스택"]
    C --> E["Vite 8 / Rolldown 모듈 그래프"]
    D --> E
    E --> F["dev 서버 또는 프로덕션 빌드 출력"]
```

이 경계 덕분에 Astro 7은 사용자 API를 유지한 채 컴파일러를 Go에서 Rust로, 번들러를 Rollup에서 Rolldown(Vite 8)으로 교체할 수 있었습니다. 사내 프레임워크에서도 전용 DSL이나 메타데이터 변환기는 단일 파일 단위 순수 모듈로 떼어 내고, Vite 플러그인은 얇은 어댑터로만 두어야 엔진 교체와 단위 테스트 비용을 줄일 수 있습니다.

## 3. createVite의 commonConfig와 설정 주도권 통제

`packages/astro/src/core/create-vite.ts`는 `dev`, `build`, 동기화 과정이 공통으로 거치는 진입점입니다. 먼저 `createEnvLoader()`와 `validateEnvPrefixAgainstSchema()`로 `envPrefix`가 비밀 환경 변수 스키마와 충돌하지 않도록 검증하고, 여러 플러그인이 공유할 `ServerIslandsState`와 `cssContentCache`(`Map<string, string>`)를 호출 단위 클로저로 생성해 전역 상태 오염을 막습니다. 이어서 불변 기본값을 `commonConfig`에 선언합니다.

```ts
// withastro/astro: packages/astro/src/core/create-vite.ts (L169-L256 핵심 발췌)
const commonConfig: vite.InlineConfig = {
  // 프로젝트 루트의 vite.config.js가 인라인 설정과 임의로 병합되지 않도록 차단
  configFile: false,
  mode,
  cacheDir: fileURLToPath(new URL('./node_modules/.vite/', settings.config.root)),
  clearScreen: false,
  customLogger: createViteLogger(logger, settings.config.vite.logLevel),
  appType: 'custom',
  plugins: [
    // 내부 플러그인 12개 이상이 파일 워처 리스너를 붙이므로 Node 기본 한도(10) 상향
    {
      name: 'astro:watcher-max-listeners',
      configureServer(server) {
        const current = server.watcher.getMaxListeners();
        if (current !== 0 && current < 50) {
          server.watcher.setMaxListeners(50);
        }
      },
    },
    // ... 내부 플러그인 스택 조립 ...
  ],
  publicDir: fileURLToPath(settings.config.publicDir),
  root: fileURLToPath(settings.config.root),
  envPrefix: settings.config.vite?.envPrefix ?? 'PUBLIC_',
  define: {
    'import.meta.env.SITE': stringifyForDefine(settings.config.site),
    'import.meta.env.BASE_URL': stringifyForDefine(settings.config.base),
    'import.meta.env.ASSETS_PREFIX': stringifyForDefine(settings.config.build.assetsPrefix),
  },
  server: {
    hmr:
      process.env.NODE_ENV === 'test' || process.env.NODE_ENV === 'production'
        ? false
        : undefined,
    watch: {
      // 프로덕션 빌드 중 불필요한 파일 감시 차단
      ignored: command === 'build' ? ['**'] : undefined,
    },
  },
  environments: {
    [ASTRO_VITE_ENVIRONMENT_NAMES.astro]: {
      dev: {},
    },
  },
};
```

사내 프레임워크 코어에 바로 옮겨 쓸 수 있는 핵심 결정은 다섯 가지입니다.

- **`configFile: false`와 `appType: 'custom'`**: 루트의 `vite.config.js` 자동 병합을 차단하고, Vite 기본 SPA 서빙을 꺼서 프레임워크 미들웨어가 요청을 직접 제어합니다.
- **캐시와 로거 표준화**: `cacheDir`을 `settings.config.root` 기준으로 고정해 모노레포 충돌을 막고, `clearScreen: false`와 `createViteLogger()`로 로그를 프레임워크 체계에 통합합니다.
- **워처 한도 선제 조정(`astro:watcher-max-listeners`)**: 내장 플러그인 12개 이상이 `configureServer`에서 리스너를 등록하므로, 첫 플러그인에서 현재 한도가 `0`이 아니고 `50` 미만일 때 `setMaxListeners(50)`으로 올려 `MaxListenersExceededWarning`을 차단합니다.
- **실행 환경 격리와 `define` 직렬화**: `test`/`production`에서는 `server.hmr`을 끄고, `build` 시 `watch.ignored: ['**']`로 감시 비용을 없앱니다. `stringifyForDefine()`으로 문자열·객체 외 값을 `'undefined'` 리터럴로 치환해 치환 오류를 막습니다.
- **Environment API와 CDN 접두사**: `environments`에 `RunnableDevEnvironment`를 등록하고, `build.assetsPrefix`가 있으면 `experimental.renderBuiltUrl`로 Vite 에셋 URL에도 동일한 CDN 접두사를 붙입니다.

기존 [Vite SSR 아키텍처와 client·server 엔트리 분리](/posts/vite-ssr-architecture-and-entry-separation/)에서 수동으로 엮었던 설정을 플랫폼 코어로 올리면 바로 이런 구조가 됩니다.

## 4. 내부 플러그인 조립 순서와 resolve.alias 설계

`commonConfig.plugins`에 등록된 약 40개의 내장 플러그인은 앞 단계가 만든 가상 모듈과 라우트 정보를 뒷 단계가 소비하는 의존 순서로 배치되어 있습니다.

| 단계 | 대표 내장 플러그인 | 핵심 책임과 순서 이유 |
| :--- | :--- | :--- |
| **1. 서버 가드** | `astro:watcher-max-listeners` | 다른 `configureServer` 훅보다 먼저 워처 리스너 상한 확보 |
| **2. 매니페스트·환경** | `serializedManifestPlugin`, `astroPluginRoutes`, `vitePluginEnvironment`, `pluginPages` | 라우트 목록, 매니페스트, `astroPkgsConfig` 기반 환경 구성 수립 |
| **3. 별칭·컴파일러** | `configAliasVitePlugin`, `astroLoadFallbackPlugin`, `...astro(...)`, `astroScriptsPlugin` | 경로 해석과 폴백 이후 `.astro` 컴파일러와 스크립트 추출 실행 |
| **4. 런타임·Dev 격리** | `vitePluginApp`, `command === 'dev' && vitePluginAstroServer`, `vitePluginAstroServerClient` | 앱 진입점 연결 후 `dev` 명령일 때만 요청 미들웨어·오버레이 등록 |
| **5. 환경·콘텐츠** | `importMetaEnv`, `astroEnv`, `markdownVitePlugin`, `astroContent*` | 환경 변수 가상 모듈, Markdown/HTML 변환, 콘텐츠 에셋 전파 |
| **6. 확장 기능** | `vitePluginMiddleware`, `astroAssetsPlugin`, `vitePluginActions`, `vitePluginServerIslands`, `vitePluginSession*`, `command === 'dev' && vitePluginDevStatus` | 미들웨어, 이미지, 서버 아일랜드, 세션·캐시, 개발자 도구 연결 |

`vitePluginAstroServer`, `vitePluginAstroServerClient`, `vitePluginDevStatus`는 `command === 'dev' && ...` 조건으로 감싸 빌드 경로에서 제거합니다. Vite는 플러그인 배열의 falsy 항목을 무시하므로 조건부 단락 평가만으로 dev/build 스택을 깔끔하게 분리할 수 있습니다.

이어서 `resolve` 섹션에서는 `tsconfigPaths: true`로 Vite 네이티브 경로 해석을 켜고 공용 별칭을 고정합니다.

```ts
// withastro/astro: packages/astro/src/core/create-vite.ts (L257-L286)
resolve: {
  tsconfigPaths: true,
  alias: [
    {
      // Node crypto에 의존하는 기본 진입점을 브라우저 구현으로 치환 (Deno 호환)
      find: 'randombytes',
      replacement: 'randombytes/browser',
    },
    {
      // 'astro' 루트 임포트만 공개 타입 모듈로 매핑
      find: /^astro$/,
      replacement: fileURLToPath(new URL('../types/public/index.js', import.meta.url)),
    },
    { find: 'astro:middleware', replacement: 'astro/virtual-modules/middleware.js' },
    // TODO: remove in Astro 8
    { find: 'astro:schema', replacement: 'astro/zod' },
    { find: 'astro:components', replacement: 'astro/components' },
  ],
},
```

정규식 `/^astro$/`로 루트 임포트만 정밀 매핑하고 `astro:middleware`, `astro:components`처럼 논리 네임스페이스를 제공하는 방식은 사내 프레임워크에서도 유용합니다. 내부 디렉터리를 리팩터링하거나 `astro:schema`처럼 구별칭을 단계적으로 폐기할 때, 그리고 `randombytes`처럼 런타임 호환성 우회를 넣을 때 서비스 코드를 건드리지 않고 코어 한 곳에서 제어할 수 있습니다.

## 5. vitefu 기반 사내 패키지 자동 탐색과 방어적 캐싱

사내 디자인 시스템이나 공통 레이아웃이 `node_modules` 패키지로 배포되면, 일반 유틸리티는 SSR 외부로 남기고 프레임워크 컴포넌트 패키지만 `ssr.noExternal`과 `optimizeDeps.exclude`에 넣어야 합니다. Astro는 `vitefu`의 `crawlFrameworkPkgs()`와 프로세스 캐시로 이를 자동화합니다.

```ts
// withastro/astro: packages/astro/src/core/create-vite.ts (L83-L152 핵심 발췌)
const _crawlCache = new Map<string, CrawlFrameworkPkgsResult>();

function cloneCrawlResult(result: CrawlFrameworkPkgsResult): CrawlFrameworkPkgsResult {
  return {
    optimizeDeps: {
      include: [...result.optimizeDeps.include],
      exclude: [...result.optimizeDeps.exclude],
    },
    ssr: {
      noExternal: [...result.ssr.noExternal],
      external: [...result.ssr.external],
    },
  };
}

export function clearCrawlCache(): void {
  _crawlCache.clear();
}

const crawlCacheKey = `${root}:${isBuild}`;
let astroPkgsConfig = _crawlCache.get(crawlCacheKey);
if (!astroPkgsConfig) {
  astroPkgsConfig = await crawlFrameworkPkgs({
    root,
    isBuild,
    viteUserConfig: settings.config.vite,
    isFrameworkPkgByJson(pkgJson) {
      if (pkgJson?.astro?.external === true) return false;
      return (
        pkgJson.peerDependencies?.astro ||
        pkgJson.dependencies?.astro ||
        pkgJson.keywords?.includes('astro') ||
        pkgJson.keywords?.includes('astro-component') ||
        /^(?:@[^/]+\/)?astro-/.test(pkgJson.name)
      );
    },
    isFrameworkPkgByName(pkgName) {
      return isCommonNotAstro(pkgName) ? false : undefined;
    },
  });
  _crawlCache.set(crawlCacheKey, astroPkgsConfig);
}
astroPkgsConfig = cloneCrawlResult(astroPkgsConfig);
```

대규모 모노레포에서 바로 참고할 네 가지 포인트가 있습니다.

1. **이름 기반 빠른 배제(`isFrameworkPkgByName`)**: `COMMON_DEPENDENCIES_NOT_ASTRO`(`react`, `vue`, `vite`, `typescript` 등 20개)와 `COMMON_PREFIXES_NOT_ASTRO`(`@types/`, `eslint-`, `vite-plugin-` 등 17개, `@scope/` 제거 후 검사)에 해당하면 `false`를 반환해 `package.json` 디스크 읽기를 건너뜁니다.
2. **다중 판별 규칙과 `external: true` 탈출구**: `peerDependencies`·`dependencies`·`keywords`·`astro-` 접두사로 생태계 패키지를 포착하되, Node 폴리필 순서 제어가 필요한 SSR 어댑터 등은 `pkgJson.astro.external === true`로 외부화 상태를 유지할 수 있게 했습니다.
3. **프로세스 캐시와 명시적 초기화**: `${root}:${isBuild}` 키로 `_crawlCache`에 보관하고, 설정·락파일 변경으로 서버가 재시작될 때 `clearCrawlCache()`로 무효화합니다.
4. **방어적 복사(`cloneCrawlResult`)**: 캐시 원본을 그대로 넘기면 하위 플러그인이 `ssr.noExternal.push()`로 배열을 오염시킬 수 있으므로, 매번 네 배열을 복사해 반환합니다.

## 6. 개발 환경 CSS Modules HMR과 4단계 mergeConfig 병합 전략

`create-vite.ts` 후반부(L288~L374)에는 SSR/MPA 프레임워크에서 자주 터지는 두 가지 실무 해법이 담겨 있습니다. 먼저 개발 환경 CSS Modules 처리입니다.

```ts
// withastro/astro: packages/astro/src/core/create-vite.ts (L288-L305)
css: !isBuild
  ? {
      modules: {
        // 기본 content 해시는 CSS 수정 시 클래스명이 바뀌어 SSR HTML HMR이 깨집니다.
        // 파일 경로와 클래스명 기반 해시로 셀렉터를 고정합니다.
        generateScopedName(name, filename) {
          const hash = createHash('sha256')
            .update(filename + '\0' + name)
            .digest('base64url')
            .substring(0, 5);
          return `_${name}_${hash}`;
        },
      },
    }
  : undefined,
```

Vite 기본 `postcss-modules`는 CSS 내용을 해싱하므로 선언 한 줄만 바꿔도 클래스명이 달라집니다. 서버 렌더링 HTML의 DOM은 이전 클래스명을 들고 있어 전체 새로고침 없이는 HMR이 적용되지 않습니다. Astro는 `!isBuild`일 때 `filename + '\0' + name`의 SHA-256 앞 5글자로 셀렉터를 고정해 스타일 규칙만 즉시 교체되도록 만들었습니다. 동시에 `cssContentCache`를 `astroDevCssPlugin`과 `astroContentAssetPropagationPlugin`에 공유해 `?inline` 재처리 시 Lightning CSS가 다른 해시를 생성하는 충돌도 막습니다.

마지막으로 `vite.mergeConfig` 기반 4단계 설정 병합입니다.

```ts
// withastro/astro: packages/astro/src/core/create-vite.ts (L334-L374 요약)
let result = commonConfig;
if (command && settings.config.vite?.plugins) {
  let { plugins, ...rest } = settings.config.vite;
  const applyToFilter = command === 'build' ? 'serve' : 'build';
  const applyArgs = [
    { ...settings.config.vite, mode },
    { command: command === 'dev' ? 'serve' : command, mode },
  ];
  plugins = plugins.flat(Number.POSITIVE_INFINITY).filter((p) => {
    if (!p || p?.apply === applyToFilter) return false;
    if (typeof p.apply === 'function') return p.apply(applyArgs[0], applyArgs[1]);
    return true;
  });
  result = vite.mergeConfig(result, { ...rest, plugins });
} else {
  result = vite.mergeConfig(result, settings.config.vite || {});
}
result = vite.mergeConfig(result, commandConfig);
if (command === 'dev') {
  // 통합 플러그인이 CSS를 변환한 뒤 캐싱하도록 맨 마지막에 추가
  result = vite.mergeConfig(result, {
    plugins: [astroDevCssContentCachePlugin({ cssContentCache })],
  });
}
return result;
```

병합 순서는 `commonConfig` → 사용자·통합 `settings.config.vite` → `commandConfig` → `dev` 전용 `astroDevCssContentCachePlugin` 순입니다. 특히 병합 전 `plugins.flat(Infinity)`로 중첩 배열을 풀고 `apply`(`serve`/`build`/함수)를 직접 평가해 걸러내는 이유는, `astro sync` 같은 보조 명령과 `dev`/`build` 사이에서 잘못된 플러그인이 중복 실행되는 문제를 막기 위함입니다. 또한 `astroDevCssContentCachePlugin`을 맨 끝에 붙여야 Tailwind나 PostCSS 통합이 변환을 끝낸 최종 CSS를 정확히 캐싱할 수 있습니다.

## 7. 도입 판단 기준과 사내 프레임워크 코어 점검 항목

`createVite()` 패턴은 강력하지만 조직 규모와 플랫폼 요구사항에 맞춰 추상화 수준을 골라야 합니다.

| 설계 방식 | 적합한 조건 | 운영 부담과 한계 |
| :--- | :--- | :--- |
| **공통 `vite.config.ts` 프리셋** | 서비스 1~3개, 표준 SPA 위주 | 플러그인 순서·SSR `noExternal` 강제 불가 |
| **얇은 CLI 래퍼 + 설정 병합** | 서비스 3~5개, 로깅·환경 변수 표준화 | 커스텀 라우팅·런타임 환경 확장에 한계 |
| **중앙 `createVite()` 오케스트레이터** | 서비스 5개 이상, SSR/MPA·사내 UI 키트·전용 변환기 운영 | Vite 메이저 업그레이드와 내부 디버깅을 플랫폼 팀이 전담 |

**언제 이 패턴을 쓰지 말아야 하는가**도 명확합니다. 전담 플랫폼 인력이 없거나 대부분 표준 SPA라면 중앙 래퍼를 직접 만들지 않는 편이 낫습니다. `vite.config.ts`를 감추는 순간 서비스 팀은 커뮤니티 가이드를 바로 적용하기 어려워지고 모든 번들러 이슈가 플랫폼 팀으로 몰립니다. 공통 TSConfig와 기본 빌드 옵션 통일이 목표라면 프리셋 패키지로 멈추는 것이 안전합니다.

> 주의: `configFile: false`로 설정을 잠그더라도 프레임워크 설정 안에 **통제된 `vite` 확장 창구(`vite.mergeConfig`)**를 반드시 열어 두어야 합니다. 탈출구가 없는 폐쇄형 래퍼는 서비스 팀이 프레임워크를 우회하거나 포크하는 원인이 됩니다.
{: .prompt-warning }

사내 Vite 프레임워크 코어를 설계할 때 아래 다섯 가지를 점검해 보시기 바랍니다.

- [ ] `configFile: false`와 `appType: 'custom'`으로 플러그인 순서와 HTTP 미들웨어 주도권을 확보했는가?
- [ ] 첫 플러그인에서 `server.watcher.setMaxListeners()`를 조정하고, `build` 시 `watch.ignored: ['**']`와 `command === 'dev'`로 개발 전용 플러그인을 격리했는가?
- [ ] `node_modules` 사내 패키지를 자동 분류하되 빠른 이름 배제, 방어적 캐시 복사, `external: true` 탈출구를 갖추었는가?
- [ ] SSR/MPA 개발 환경에서 CSS Modules 수정 시 클래스명이 바뀌지 않도록 경로 기반 `generateScopedName`을 적용했는가?
- [ ] 사용자·통합 플러그인 병합 전 중첩 배열 평탄화와 `apply` 필터링을 수행하는가?

### 참고 자료

{% linkpreview "https://github.com/withastro/astro/blob/main/packages/astro/src/core/create-vite.ts" %}

{% linkpreview "https://vite.dev/guide/api-javascript.html" %}
