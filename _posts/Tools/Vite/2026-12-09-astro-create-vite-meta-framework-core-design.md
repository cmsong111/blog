---
title: "Astro createVite 소스로 보는 Vite 기반 메타 프레임워크 코어 설계"
description: "withastro/astro의 create-vite.ts 소스를 분석해 configFile 차단, 내부 플러그인 스택 조립, vitefu 의존성 크롤링, 단일 파일 컴파일러 분리 등 사내 웹 프레임워크 코어 설계 원칙을 정리합니다."
date: 2026-12-09 12:00:00 +0900
tags: [vite, vite-plugin, architecture, build-tools, frontend]
alt_url: /en/posts/astro-create-vite-meta-framework-core-design/
mermaid: true
---

> 사내 웹 개발 프레임워크를 Vite 위에 올릴 때 가장 먼저 무너지는 지점은 서비스 저장소마다 복제되는 `vite.config.ts`와 플러그인 순서 충돌입니다. `withastro/astro`의 `create-vite.ts` 실제 소스를 바탕으로, 프레임워크 코어가 Vite의 설정 주도권과 컴파일러 경계를 어떻게 통제하는지 정리합니다.

> 본 문서는 2026년 12월 기준 `withastro/astro` 저장소(`astro@7.5.1`, `vite@^8.4.2`, `@astrojs/compiler-rs@^0.6.0`)의 소스를 바탕으로 작성했습니다.
{: .prompt-info }

## 1. 사내 Vite 래퍼가 흔히 실패하는 이유

사내 프론트엔드 플랫폼 팀이 공통 프레임워크를 만들 때 처음에는 대부분 "공통 `vite.config.ts` 프리셋 패키지" 형태로 시작합니다. 하지만 서비스 팀이 늘어나면 곧바로 한계가 드러납니다.

- 서비스 저장소가 각자 `vite.config.ts`에 커스텀 플러그인을 추가하면서 프레임워크가 기대한 플러그인 실행 순서가 깨집니다.
- `node_modules` 내부의 사내 UI 패키지나 메타 패키지가 SSR 번들에서 누락되거나 CommonJS/ESM 충돌을 일으킵니다.
- 개발 서버용 미들웨어와 파일 워처가 프로덕션 빌드 경로에도 섞여 들어가 CI 빌드 시간이 늘어납니다.

Astro는 Vite를 "사용자가 직접 설정하는 번들러"로 두지 않고, **코어 오케스트레이터(`createVite`)가 수명 주기를 소유하는 저수준 엔진**으로 다룹니다.

## 2. 단일 파일 컴파일러와 Vite의 책임 분리

Astro 코어 아키텍처의 가장 큰 장점은 **단일 파일 변환(컴파일러)과 모듈 그래프 오케스트레이션(Vite)의 경계를 칼같이 분리**한 점입니다.

- **단일 파일 컴파일러(`@astrojs/compiler-rs`)**: `.astro` 파일 하나만 받아 프론트매터(`---`) 분리, CSS 스코핑, 템플릿의 서버 `render()` 함수 변환만 수행합니다. 다른 파일의 import나 번들링은 전혀 알지 못합니다.
- **Vite 오케스트레이터**: 모듈 그래프 해석, HMR, React·Vue 등 타 프레임워크 플러그인 통합, 코드 스플리팅, 에셋 최적화를 전담합니다.

이 경계가 명확했기 때문에 Astro 7에서는 상위 사용자 API를 유지한 채 컴파일러를 Go 구현에서 Rust(`@astrojs/compiler-rs`)로, 번들러를 Rollup에서 Rolldown(Vite 8)으로 교체할 수 있었습니다. 사내 프레임워크에서도 전용 변환 로직이 필요하다면 번들러 내부에 섞지 말고 단일 파일 단위 변환기(또는 독립 Vite 플러그인)로 격리해 두어야 추후 엔진 교체 비용을 줄일 수 있습니다.

```mermaid
flowchart TD
    A["프레임워크 설정 파일"] --> B["createVite() 중앙 조립"]
    B --> C["단일 파일 컴파일러 (@astrojs/compiler-rs)"]
    B --> D["내부 Vite 플러그인 스택"]
    C --> E["Vite 8 / Rolldown 모듈 그래프"]
    D --> E
    E --> F["dev 서버 또는 프로덕션 빌드 출력"]
```

## 3. createVite 소스로 보는 설정 주도권 통제

`packages/astro/src/core/create-vite.ts`는 Astro의 모든 `dev`와 `build` 명령이 공통으로 거치는 진입점입니다. 핵심 구성을 발췌해 보면 프레임워크 코어가 Vite를 어떻게 잠그고 제어하는지 바로 읽힙니다.

```ts
// withastro/astro: packages/astro/src/core/create-vite.ts (핵심 발췌)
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
    serializedManifestPlugin({ settings, command, sync }),
    vitePluginStaticPaths(),
    await astroPluginRoutes({ routesList, settings, logger, fsMod: fs, command }),
    astroVirtualManifestPlugin({ settings }),
    vitePluginEnvironment({ settings, astroPkgsConfig, command }),
    // ... 컴파일러, 에셋, 콘텐츠, 미들웨어 플러그인 순차 등록 ...
    command === 'dev' && vitePluginAstroServer({ settings, logger }),
    command === 'dev' && vitePluginAstroServerClient(),
  ],
  server: {
    watch: {
      // 프로덕션 빌드 중 불필요한 파일 감시 차단
      ignored: command === 'build' ? ['**'] : undefined,
    },
  },
};
```

사내 프레임워크 코어 설계 시 그대로 참고할 수 있는 포인트가 네 가지입니다.

1. **`configFile: false`와 `appType: 'custom'`**: 프로젝트 루트의 `vite.config.js`를 무시하고 프레임워크 전용 설정 파일의 `vite` 섹션만 안전하게 병합합니다. SPA 기본 HTML 서빙을 끄고 프레임워크 미들웨어가 요청을 직접 제어합니다.
2. **로그와 캐시 경로의 표준화**: `clearScreen: false`와 `customLogger`로 Vite 로그를 프레임워크 로거 체계에 통합하고, `cacheDir`을 프로젝트 루트 기준으로 고정해 모노레포 충돌을 막습니다.
3. **워처 리스너 한도 선제 조정**: 코어 기능을 플러그인으로 잘게 쪼개면 `configureServer`에서 파일 워처 리스너가 10개를 쉽게 넘깁니다. 첫 번째 플러그인에서 `setMaxListeners(50)`으로 올려 두면 Node의 `MaxListenersExceededWarning`을 원천 차단할 수 있습니다.
4. **`dev` 전용 플러그인과 워처 격리**: `command === 'dev'` 조건으로 개발 서버 미들웨어와 에러 오버레이를 빌드 파이프라인에서 제거하고, 빌드 시 `watch.ignored: ['**']`로 파일 감시 비용을 없앱니다.

기존 [Vite SSR 아키텍처와 client·server 엔트리 분리](/posts/vite-ssr-architecture-and-entry-separation/)에서 수동으로 엮었던 Vite 설정을 메타 프레임워크 수준으로 끌어올리면 바로 이런 중앙 조립 구조가 됩니다.

## 4. vitefu 기반 사내 패키지 자동 탐색과 캐싱

사내 프레임워크 생태계가 커지면 디자인 시스템, 공통 레이아웃, 내부 인증 UI 패키지가 `node_modules`로 배포됩니다. Vite는 기본적으로 `node_modules` 패키지를 SSR 외부 의존성으로 취급하므로, 프레임워크 전용 컴포넌트가 들어 있는 사내 패키지가 번들에 포함되지 않아 런타임 오류가 나기 쉽습니다.

Astro는 `create-vite.ts`에서 `vitefu`의 `crawlFrameworkPkgs()`를 호출해 이 문제를 자동화합니다.

```ts
// withastro/astro: packages/astro/src/core/create-vite.ts (요약)
const _crawlCache = new Map<string, CrawlFrameworkPkgsResult>();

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
        /^(?:@[^/]+\/)?astro-/.test(pkgJson.name)
      );
    },
  });
  _crawlCache.set(crawlCacheKey, astroPkgsConfig);
}
```

- `package.json`의 `peerDependencies`, `keywords`, 패키지 접두사 규칙으로 프레임워크 패키지를 자동 판별해 `ssr.noExternal`과 `optimizeDeps.exclude`에 반영합니다.
- 반면 Node 폴리필 순서 제어가 필요한 어댑터처럼 외부로 남겨야 할 패키지는 `pkgJson.astro.external === true` 같은 명시적 탈출구(opt-out)를 둡니다.
- `node_modules` 전체 순회 비용이 크므로 `(root, isBuild)` 키로 프로세스 내 캐시(`_crawlCache`)를 두고, 소비 측 변이를 막기 위해 `cloneCrawlResult()`로 복사본을 반환합니다.

## 5. 적용 기준과 피해야 할 과설계

모든 사내 프론트엔드 프로젝트에 `createVite()` 수준의 중앙 통제가 필요한 것은 아닙니다. 조직 규모와 요구사항에 따라 접근을 달리해야 합니다.

| 방식 | 적합한 상황 | 한계 및 주의점 |
| :--- | :--- | :--- |
| **공통 `vite.config.ts` 프리셋 공유** | 서비스가 1~3개뿐이고 표준 SPA 위주일 때 | 플러그인 순서·SSR 의존성 규칙을 강제하기 어려움 |
| **중앙 `createVite()` 래퍼 (Astro 패턴)** | 5개 이상 서비스가 공통 라우팅·SSR·사내 UI 패키지를 공유할 때 | 프레임워크 팀이 Vite 메이저 업그레이드를 책임져야 함 |

> 주의: 사내 프레임워크가 `configFile: false`로 설정을 잠그더라도, 서비스 팀이 긴급하게 Vite 플러그인이나 `resolve.alias`를 추가할 수 있는 **명시적 확장 창구(`vite` 옵션 병합)**를 반드시 열어 두어야 합니다. 탈출구가 없는 폐쇄형 래퍼는 서비스 팀이 프레임워크를 우회하거나 포크하는 원인이 됩니다.
{: .prompt-warning }

사내 Vite 프레임워크 코어를 설계할 때 아래 항목을 먼저 점검해 보시기 바랍니다.

- [ ] `configFile: false`와 `appType: 'custom'`으로 프레임워크가 플러그인 순서 주도권을 쥐고 있는가?
- [ ] `dev` 전용 미들웨어·오버레이 플러그인과 파일 워처가 `build` 경로에서 완전히 제외되어 있는가?
- [ ] `node_modules` 안의 사내 컴포넌트 패키지를 `ssr.noExternal`로 자동 분류하는 규칙과 `external` 탈출구가 있는가?
- [ ] 전용 변환 로직(컴파일러)과 모듈 그래프 오케스트레이션(Vite)을 분리해 번들러·컴파일러 교체 여지를 남겼는가?

### 참고 자료

{% linkpreview "https://github.com/withastro/astro/blob/main/packages/astro/src/core/create-vite.ts" %}

{% linkpreview "https://vite.dev/guide/api-javascript.html" %}
