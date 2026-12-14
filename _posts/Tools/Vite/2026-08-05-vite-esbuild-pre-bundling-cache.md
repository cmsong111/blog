---
title: "Vite 의존성 사전 번들링 내부 구조와 Rolldown 캐시 제어"
description: "Vite가 CommonJS 호환성과 요청 폭포를 해결하는 의존성 사전 번들링 구조, Vite 8 Rolldown 전환, _metadata.json 해시 캐시 무효화와 운영 설정을 소스 코드 기준으로 분석합니다."
date: 2026-08-05 12:00:00 +0900
tags: [vite, build-tools, performance, caching]
alt_url: /en/posts/vite-esbuild-pre-bundling-cache/
mermaid: true
---

> Native ESM 개발 서버는 소스를 요청 시점에 변환하지만, `node_modules`의 CommonJS 패키지와 수백 개 파일로 쪼개진 의존성은 그대로 서빙할 수 없습니다. `vitejs/vite` `v8.4.3`(`rolldown@~1.4.0`) 소스 기준으로 사전 번들링 파이프라인, Vite 8 Rolldown 전환, `_metadata.json` 캐시 무효화와 `optimizeDeps` 설정을 정리합니다.

> **Vite 8(`v8.4.3`, `rolldown@~1.4.0`)** 기준입니다. Vite 5~7은 `esbuild`로 사전 번들링했지만, Vite 8은 `esbuild`를 필수 의존성에서 제거하고 Rust 기반 **Rolldown**(`rolldownDepPlugin.ts`, `scan.ts`)으로 개발·프로덕션 엔진을 통합했습니다. 본문 캡처는 Vite 7(esbuild) 실행 화면입니다.
{: .prompt-info }

## 1. Native ESM 개발 서버에서 의존성 사전 번들링이 필요한 이유

[Native ESM 개발 서버 아키텍처](/posts/vite-native-esm-architecture/)처럼 Vite는 개발 중 애플리케이션 소스를 미리 번들링하지 않고 요청된 모듈만 변환합니다. 하지만 `node_modules` 패키지를 그대로 서빙하면 두 가지 병목이 생깁니다.

첫째는 **CommonJS(CJS)·UMD 호환성**입니다. `react`, `react-dom` 등 많은 npm 패키지는 여전히 CJS/UMD로 배포됩니다. 브라우저는 `require()`와 `module.exports`를 실행할 수 없으므로 CJS를 정적 분석해 ESM으로 감싸고 중첩 `require`까지 하나의 ESM 그래프로 정리해야 합니다.

둘째는 **네트워크 요청 폭포(Network Waterfall)**입니다. 순수 ESM이라도 함수마다 파일을 나눈 `lodash-es`는 `import { debounce } from 'lodash-es'` 한 줄로 600개 이상의 연쇄 HTTP 요청을 일으켜 초기 로딩을 지연시킵니다.

```mermaid
flowchart TD
    B["브라우저 (Native ESM)"] -->|"1. import lodash-es"| S["Vite Dev Server"]
    S -->|"2. lodash.js 반환"| B
    B -->|"3. 내부 모듈 600+ 요청"| W["네트워크 요청 폭포"]
    W -->|"사전 번들링 적용"| P["lodash-es.js 단일 청크"]
    P -->|"1회 요청 + immutable 캐시"| B
```

의존성 사전 번들링은 애플리케이션 소스는 온디맨드 ESM으로 유지하면서 `node_modules`만 단일(또는 소수의 공유) ESM 청크로 합치는 하이브리드 계층입니다. CJS 오류와 요청 폭포를 동시에 해소하고 안정적인 브라우저 캐시 키를 만듭니다.

## 2. 정적 스캔부터 번들 커밋까지 의존성 최적화 파이프라인

`packages/vite/src/node/optimizer/`의 `scan.ts`, `index.ts`, `optimizer.ts`는 **진입점 결정 → 정적 스캔 → 임시 폴더 번들링 → 원자적 커밋 → 런타임 추가 발견** 순서로 동작합니다.

```mermaid
flowchart TD
    E["1. computeEntries (진입점 결정)"] --> S["2. rolldownScanPlugin (의존성 스캔)"]
    S --> B["3. prepareRolldownOptimizerRun (임시 번들)"]
    B --> M["4. _metadata.json + rename 커밋"]
    M --> C["5. onCrawlEnd / registerMissingImport"]
    C -->|"새 의존성 발견 시"| B
```

서버 시작 시 `createDepsOptimizer()`(`optimizer.ts`)의 `init()`이 `loadCachedDepOptimizationMetadata()`로 기존 캐시를 검사합니다. 캐시가 없으면 `scanImports()`(`scan.ts`)가 `computeEntries()`(`optimizeDeps.entries` → `config.input`/`build.rolldownOptions.input` → `**/*.html`)로 진입점을 찾습니다.

`prepareRolldownScanner()`는 `rolldownScanPlugin()`으로 Rolldown `scan()`을 실행합니다. `.html`·`.vue`·`.svelte`·`.astro`·`.imba`(`htmlTypesRE`)의 `<script>`를 가상 모듈로 추출하고, TS/JSX `import.meta.glob`는 Oxc `transformSync`로 변환해 크롤링합니다. 외부 패키지는 경로만 `deps`에 기록해 외부화하며, `orderedDependencies()`로 정렬해 `browserHash`를 고정합니다.

수집 목록과 `optimizeDeps.include`는 `runOptimizeDeps()`(`index.ts`)에서 임시 폴더(`processingCacheDir`, `{"type": "module"}` `package.json`)에 번들링됩니다. `prepareRolldownOptimizerRun()`이 `flattenId()`로 경로를 평탄화(`react-dom_client.js`)해 ESM 청크(`sourcemap: 'hidden'`)를 쓰고, 진입점마다 `fileHash = getHash(metadata.hash + file + JSON.stringify(chunk.imports))`를 기록합니다. `commit()`은 `_metadata.json`을 쓴 뒤 기존 `deps`를 임시 경로로 rename하고 새 폴더를 `deps`로 rename한 다음 이전 폴더를 `fsp.rm()`으로 삭제해 캐시 손상을 막습니다.

스캐너가 놓친 동적 import는 `holdUntilCrawlEnd`(기본 `true`)로 처리합니다. `waitForRequestsIdle().then(onCrawlEnd)`까지 커밋을 보류했다가 `registerMissingImport()`로 추가된 패키지가 있으면 첫 결과를 취소하고 한 번에 재번들링합니다. 워밍업 뒤 런타임 발견은 `debounceMs = 100`(100ms) 동안 모아 `rerun()`합니다.

## 3. Vite 5~7 esbuild에서 Vite 8 Rolldown 단일 엔진으로의 전환

Vite 5~7은 개발 사전 번들링에 `esbuild`, 프로덕션 빌드에 `Rollup`을 쓰는 이중 번들러 구조였습니다. 두 도구의 AST 파서와 CJS Interop 규칙이 달라 개발에서는 동작하던 패키지가 빌드 후 `default` export 오류를 내는 문제가 발생했습니다.

**Vite 8(`v8.4.3`)**은 Rust 기반 **Rolldown**(Oxc 코어)으로 두 파이프라인을 통합했습니다. `packages/vite/package.json`에서 `esbuild`가 `dependencies`에서 제거되고 선택적 `peerDependencies`로만 남았습니다.

```json
// packages/vite/package.json (vitejs/vite v8.4.3 발췌)
{
  "name": "vite",
  "version": "8.4.3",
  "dependencies": {
    "lightningcss": "^1.33.0",
    "picomatch": "^4.0.7",
    "postcss": "^8.5.35",
    "rolldown": "~1.4.0",
    "tinyglobby": "^0.2.17"
  },
  "peerDependencies": {
    "esbuild": "^0.27.0 || ^0.28.0"
  },
  "peerDependenciesMeta": {
    "esbuild": { "optional": true }
  }
}
```

사전 번들링 내부는 `rolldownDepPlugin.ts`가 세 역할로 분담합니다.

- **`vite:dep-pre-bundle-assets`**: `.css`, `.wasm`, `.vue`, `.svelte`, `.astro`, `.jsx`, `.tsx`와 에셋(`externalTypes`)을 외부화하고, CJS의 `require('./style.css')`는 `vite:dep-pre-bundle:external-conversion`으로 ESM `import`로 변환합니다.
- **`vite:dep-pre-bundle`**: `esmPackageCache`·`cjsPackageCache`를 분리해 해석합니다. 외부화된 Node 내장 모듈은 개발 모드에서 `Object.create(new Proxy({}, ...))` 스텁으로 경고하고, `new URL('./worker.js', import.meta.url)`은 `.vite/deps` 상대 경로로 재작성합니다.
- **`rolldownCjsExternalPlugin`**: `platform === 'browser'`에서 `exclude` 패키지를 CJS `require()`로 호출할 때 `vite:cjs-external-facade`(`import * as m from ...; module.exports = { ...m }`)로 감쌉니다.

Interop 여부는 `extractExportsData()`(`es-module-lexer` + `transformWithOxc` 폴백)와 `needsInterop()`이 `!hasModuleSyntax` 또는 `isSingleDefaultExport`를 감지해 결정합니다.

| 항목 | Vite 5 ~ 7 (이중 번들러) | Vite 8 (`v8.4.3`, Rolldown) |
| :--- | :--- | :--- |
| **사전 번들링** | `esbuild` (`esbuildDepPlugin`) | `rolldown@~1.4.0` (`rolldownDepPlugin.ts`) |
| **스캐너** | `esbuild` 스캐너 | `rolldown` `scan()` + `rolldownScanPlugin` |
| **프로덕션 빌드** | `Rollup` | `rolldown` (단일 엔진) |
| **옵티마이저 옵션** | `esbuildOptions` | `rolldownOptions` |
| **JSX/TS 폴백** | `esbuild` 로더 | Oxc `transformWithOxc` / `transformSync` |
| **CJS Interop** | esbuild·Rollup 불일치 가능 | 개발·프로덕션 동일 규칙 |

## 4. 디스크 캐시 `_metadata.json` 구조와 해시 무효화 조건

사전 번들링 산출물은 기본 `node_modules/.vite/deps`(`cacheDir`로 변경)에 저장됩니다. 의존성이 꼬이면 이 폴더와 `_metadata.json`으로 번들 목록과 해시를 확인합니다.

![Vite .vite/deps 캐시 디렉토리 구조 및 메타데이터 확인](/assets/images/2026-08-05/vite-node-modules-deps-cache-inspection.png)
_그림 1. Vite 7(esbuild) 환경의 `node_modules/.vite/deps` 디렉토리 트리와 `_metadata.json` 캐시 해시._

`_metadata.json` 스키마는 Vite 8에서도 동일하며, 진입점 번들은 `optimized`, 공유·동적 청크는 `chunks`에 기록됩니다.

```json
// node_modules/.vite/deps/_metadata.json
{
  "hash": "7a9f24b8",
  "configHash": "1f8e3c4d",
  "lockfileHash": "9b12d34e",
  "browserHash": "8c5a21ef",
  "optimized": {
    "react": {
      "src": "../../react/index.js",
      "file": "react.js",
      "fileHash": "4a71c89e",
      "needsInterop": true
    },
    "react-dom/client": {
      "src": "../../react-dom/client.js",
      "file": "react-dom_client.js",
      "fileHash": "9b52f10c",
      "needsInterop": true
    },
    "lodash-es": {
      "src": "../../lodash-es/lodash.js",
      "file": "lodash-es.js",
      "fileHash": "3c84e12d",
      "needsInterop": false
    }
  },
  "chunks": {}
}
```

캐시 무효화는 `index.ts`의 네 해시 함수로 결정됩니다.

1. **`lockfileHash` (`getLockfileHash`)**: `.pnpm/lock.yaml`, `.package-lock.json`, `.yarn-state.yml`, `bun.lock`(폴백 `yarn.lock`)을 해싱하며, npm·bun·Yarn PnP는 `patches/` 안의 `.patch` 이름과 `mtimeMs`까지 포함합니다.
2. **`configHash` (`getConfigHash`)**: `NODE_ENV`/`mode`, `root`, `tsconfig`, `resolve`, `assetsInclude`, `plugins` 이름, `optimizeDeps.include`/`exclude`, `rolldownOptions`, `optimizeDepsPluginNames`를 직렬화합니다.
3. **`hash` (`getDepHash`)**: `getHash(lockfileHash + configHash)`로 시작 시 캐시 무효화를 결정합니다.
4. **`browserHash` (`getOptimizedBrowserHash`)**: `getHash(hash + JSON.stringify(deps) + timestamp)`로 런타임 의존성 추가 시 브라우저 URL만 갱신합니다.

`npm link`/`pnpm link` 패키지나 `node_modules` 직접 수정은 두 해시를 바꾸지 않으므로 `--force --debug deps`로 캐시를 강제 갱신합니다.

```bash
# 기존 .vite/deps 캐시를 삭제하고 스캔·최적화 디버그 로그 출력
pnpm vite --force --debug deps
```

![Vite --force 플래그를 통한 사전 번들링 강제 실행 콘솔 로그](/assets/images/2026-08-05/vite-esbuild-pre-bundling-terminal-log.png)
_그림 2. Vite 7(esbuild) 환경에서 `--force --debug deps` 실행 시 4개 패키지를 17.82ms 만에 재번들링한 출력._

## 5. 브라우저 불변 HTTP 캐시와 런타임 재최적화 연동

Vite는 수정이 잦은 프로젝트 소스(`/src/App.tsx`)는 `Cache-Control: no-cache`와 `ETag`(`304`)로 검증하지만, `.vite/deps/` 파일은 `getOptimizedDepId()`로 `?v=<browserHash>`를 붙이고 불변 헤더로 응답합니다.

```http
HTTP/1.1 200 OK
Content-Type: application/javascript
Cache-Control: max-age=31536000, immutable
ETag: W/"8c5a21ef"
```

`immutable` 덕분에 브라우저는 새로고침 시 `If-None-Match` 검증 없이 캐시에서 즉시 로드합니다. 런타임에 미등록 패키지를 만나면 `optimizer.ts`가 다음 순서로 처리합니다.

1. `registerMissingImport()`가 패키지를 `metadata.discovered`에 넣고 `processing` Promise로 요청을 대기시킵니다.
2. `debouncedProcessing()`이 100ms(`debounceMs`) 동안 추가 발견을 모아 `runOptimizer()`를 실행합니다.
3. **`needsReload`**는 `needsInteropMismatch`, `metadata.hash` 변경, 기존 의존성 `fileHash` 변경 시에만 참이 됩니다.
4. 기존 `fileHash`가 그대로면 `browserHash`를 유지해 **전체 새로고침 없이** 새 모듈만 내려줍니다. 공유 청크가 바뀌면 `moduleGraph.invalidateAll()`과 `{ type: 'full-reload', path: '*' }`로 전체를 갱신합니다.

구버전 코드가 보일 때는 Network 탭의 `?v=`와 `_metadata.json`의 `browserHash`를 대조합니다. 다르면 브라우저 캐시, 같으면 디스크 캐시 문제이며, DevTools `Disable cache`는 `immutable`을 무력화하므로 속도 측정 시 꺼 둡니다.

## 6. `optimizeDeps` 설정 전략과 사전 번들링을 피해야 할 상황

동적 import, 중첩 CJS, 모노레포 패키지가 섞이면 `vite.config.ts`에서 `optimizeDeps`를 명시적으로 제어해야 합니다. Vite 8에서는 `esbuildOptions`가 `@deprecated`이고 `rolldownOptions`가 표준입니다.

```typescript
// vite.config.ts (Vite 8 기준)
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';

export default defineConfig({
  plugins: [react()],
  optimizeDeps: {
    // 1. 스캐너가 놓치는 동적 import나 중첩 CJS 패키지 명시
    include: [
      'lodash-es',
      'dayjs/plugin/utc',
      'dayjs/plugin/timezone',
      'my-esm-wrapper > legacy-cjs-dep',
    ],
    // 2. 모노레포 내부 ESM 패키지나 Vite 플러그인 변환이 필요한 패키지 제외
    exclude: ['@my-org/shared-ui'],
    // 3. Vite 8 Rolldown 옵티마이저 옵션 (기존 esbuildOptions 대체)
    rolldownOptions: {
      transform: {
        target: 'es2022',
        define: { global: 'globalThis' },
      },
    },
    holdUntilCrawlEnd: true,
  },
});
```

| 상황 / 증상 | 권장 옵션 | 효과 및 트레이드오프 |
| :--- | :--- | :--- |
| 동적 라우트 진입 시 full-reload 반복 | `include: ['pkg']` | 기동 시 미리 번들링해 런타임 리로드 제거 |
| ESM 래퍼 내부 CJS 의존성 오류 | `include: ['esm > cjs']` | 중첩 CJS를 명시적으로 ESM 변환 |
| 모노레포 로컬 패키지 HMR 미반영 | `exclude: ['@org/pkg']` | 사전 번들링 생략 후 소스로 HMR 적용 (ESM 필요) |
| `Mixed ESM and CJS` 경고 반복 | `needsInterop: ['pkg']` | 초기 스캔부터 Interop 강제 |
| Vite 8 옵티마이저 타깃·`define` | `rolldownOptions` | Rolldown 네이티브 옵션 전달 (`esbuildOptions` 대체) |
| 고정 의존성 목록 스캔 생략 | `noDiscovery: true` + `include` | 스캔 비용 제거, 누락된 CJS는 즉시 오류 |

**언제 사전 번들링을 쓰지 말아야 하는가**도 명확합니다. [pnpm 워크스페이스 모노레포 구성](/posts/vite-pnpm-workspaces-monorepo-setup/)에서 자주 수정하는 순수 ESM 내부 패키지, `import.meta.glob`·가상 모듈(`virtual:*`)·커스텀 Vite 플러그인에 의존하는 라이브러리, 미컴파일 `.vue`/`.svelte` SFC와 raw CSS 전처리기를 export하는 컴포넌트 패키지는 `exclude`로 빼서 메인 개발 파이프라인이 처리하게 두어야 합니다.

## 7. 운영 함정과 실무 점검 체크리스트

> **주의: `exclude`로 인한 이중 인스턴스(Dual Instance) 버그**
> `react`나 상태 관리 스토어를 `exclude`에 넣었는데 사전 번들링된 다른 패키지가 이를 다시 import하면 브라우저에 두 인스턴스가 공존합니다. `optimizeDeps.ignoreOutdatedRequests: true`도 구·신 청크 공존을 유발하므로 기본값(`false`)을 유지합니다.
{: .prompt-warning }

초기 크롤링 뒤 조건부 import가 시간차를 두고 로드되면 100ms 디바운스 간격으로 full-reload가 반복될 수 있으므로, 콘솔의 `optimizeDeps.include` 팁을 반영해 루프를 끊습니다. Vite 8은 Rolldown으로 번들러를 통일했지만 개발·프로덕션의 트리쉐이킹과 청크 생명주기는 다르므로, `rolldownOptions`나 의존성 설정 변경 후에는 `vite build`와 `vite preview`로 검증해야 합니다.

- [ ] **캐시 무효화 확인**: `pnpm vite --debug deps`로 `lockfileHash`·`configHash` 변경 여부를 확인했는가?
- [ ] **`?v=` 해시 대조**: Network 탭의 `?v=<browserHash>`와 `_metadata.json`을 비교했는가?
- [ ] **콜드 스타트 경고 정리**: `optimizeDeps.include` 팁과 `Mixed ESM and CJS` 경고를 반영했는가?
- [ ] **모노레포·SFC 분리**: 편집이 잦은 ESM·SFC 패키지는 `exclude`하고 내부 CJS만 `include`했는가?
- [ ] **Vite 8 옵션·빌드 검증**: `esbuildOptions`를 `rolldownOptions`로 교체하고 `vite build`를 확인했는가?

### 참고 자료

{% linkpreview "https://vite.dev/guide/dep-pre-bundling.html" %}

{% linkpreview "https://vite.dev/config/dep-optimization-options.html" %}
