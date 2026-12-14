---
title: "Vite 동적 임포트 __vitePreload 원리와 라우트 코드 분할 전략"
description: "Vite 8의 importAnalysisBuild.ts와 dynamicImportVars.ts 소스를 바탕으로 __vitePreload 병렬 프리로드, vite:preloadError 복구, 라우트 분할과 프리페칭 전략을 분석합니다."
date: 2026-09-09 12:00:00 +0900
tags: [vite, code-splitting, frontend, performance]
alt_url: /en/posts/vite-dynamic-import-route-splitting/
mermaid: true
---

> SPA의 모든 라우트를 정적 `import`로 묶으면 첫 화면에 필요 없는 결제·관리자 코드까지 초기 번들에 실립니다. 이 글에서는 Vite 8(`v8.4.3`)의 `importAnalysisBuild.ts`와 `dynamicImportVars.ts` 소스를 추적해 `__vitePreload` 병렬 프리로드 원리, `vite:preloadError` 404 복구, 라우트 분할과 프리페칭 기준을 정리합니다.

> 소스 분석은 `vitejs/vite` `v8.4.3`(`packages/vite/src/node/plugins/importAnalysisBuild.ts`, `dynamicImportVars.ts`)을 기준으로 합니다.
{: .prompt-info }

---

## 1. 정적 라우트 임포트의 병목과 동적 분할이 필요한 시점

SPA 프로젝트가 커질 때 초기 로딩을 가장 먼저 늦추는 원인은 최상위 라우터의 정적 `import`입니다. 화면이 서너 개일 때는 괜찮지만, 결제 SDK나 차트·에디터가 붙으면 초기 번들이 급격히 불어납니다.

```typescript
// src/router/index.tsx (정적 임포트 - 초기 번들 비대화 원인)
import { createBrowserRouter } from 'react-router-dom';
import HomeView from '../pages/HomeView';
import ProductDetail from '../pages/ProductDetail';
import CheckoutView from '../pages/CheckoutView';
import UserProfile from '../pages/UserProfile';

export const router = createBrowserRouter([
  { path: '/', element: <HomeView /> },
  { path: '/products/:id', element: <ProductDetail /> },
  { path: '/checkout', element: <CheckoutView /> },
  { path: '/profile', element: <UserProfile /> },
]);
```

이 구조에서는 방문자가 홈(`/`)만 보고 떠나도 `CheckoutView`의 결제 위젯, `ProductDetail`의 이미지 뷰어, `UserProfile`의 크롭 라이브러리가 진입 의존성 그래프에 묶입니다. 브라우저는 정적 임포트를 전부 다운로드하고 파싱·컴파일·평가까지 끝내야 첫 화면을 그립니다. 사용자가 결제 화면에 끝내 들어가지 않더라도 메모리와 CPU 비용은 그대로 치르게 됩니다. 저사양 모바일에서는 전송 시간보다 메인 스레드 파싱·평가 비용이 TTI와 INP를 더 크게 늦춥니다.

반대로 모든 컴포넌트를 `import()`로 쪼개면 **런타임 네트워크 왕복**과 **네트워크 워터폴**이라는 새 비용이 생깁니다. 진입 스크립트 실행 뒤에 라우트 청크를 받고, 그 파싱 뒤에야 공통 청크와 CSS를 다시 요청하는 순차 지연이 발생합니다. 배포 직후 해시가 바뀌어 열린 탭에서 `404`가 터지는 문제도 따릅니다. 따라서 `React.lazy()` 문법만 쓰기보다 Vite 8 플러그인 소스가 빌드 타임에 동적 `import()`를 어떻게 감싸고 실패를 복구하는지 내부 원리부터 확인해야 합니다.

---

## 2. `__vitePreload`가 CSS와 하위 청크를 병렬로 당기는 내부 원리

Vite가 프로덕션 빌드에서 동적 임포트 워터폴을 없애는 핵심은 `packages/vite/src/node/plugins/importAnalysisBuild.ts`의 `buildImportAnalysisPlugin`입니다. Vite 8은 Rolldown 네이티브 플러그인(`nativeBuildImportAnalysisPlugin`), `vite:build-import-analysis`, `chunkImportMap` 해시 전파용 `vite:build-import-analysis-chunk-hash` 세 플러그인을 함께 등록합니다.

이 주입은 `getInsertPreload(environment)`(`consumer === 'client' && !config.isWorker && !config.build.lib`)를 만족하는 클라이언트 앱 빌드에서만 켜집니다. 변환 단계에서 Vite는 동적 `import('./CheckoutView')`를 아래처럼 감쌉니다.

```javascript
// 빌드 중 변환된 형태 (개념 예시)
__vitePreload(
  () => import('./CheckoutView-A9c1.js'),
  __VITE_PRELOAD__,
  // relative base('./' 또는 '')이거나 experimental.renderBuiltUrl 사용 시 3번째 인자 추가
  import.meta.url,
);
```

이후 `generateBundle`에서 Vite는 `es-module-lexer`로 동적 임포트를 다시 파싱하고, `collectPreloadDependencies`로 하위 JS 청크와 CSS를 DFS 수집합니다. 여기서 두 가지 핵심 처리가 들어갑니다.

1. **호출자 제외·CSS 순서 보존**: `visited = new Set([ownerFileName])`로 호출자 청크와 순환 참조를 건너뜁니다. 하위 `imports`를 먼저 방문한 뒤 현재 청크의 `css`를 마지막에 추가해 캐스케이드 우선순위를 지킵니다.
2. **중첩 임포트 스택 매칭**: `import('a').then(() => import('b'))`처럼 중첩되면 `b`의 `__VITE_PRELOAD__` 마커가 먼저 나옵니다. `matchImportsToPreloadMarkers`는 스택으로 가장 안쪽 미닫힘 임포트와 마커를 짝지어 CSS 누락을 막습니다.

수집한 의존성 URL은 청크 상단의 `__vite__mapDeps` 테이블로 중복 제거하고, 각 마커를 인덱스 배열(`__vite__mapDeps([0, 2])`)로 치환합니다.

```javascript
// generateBundle이 청크 최상단에 주입하는 의존성 매핑 테이블
const __vite__mapDeps = (i, m = __vite__mapDeps, d = (m.f || (m.f = [
  "assets/CheckoutView-A9c1.js",
  "assets/payment-sdk-C4e2.js",
  "assets/CheckoutView-D9a1.css"
]))) => i.map((i) => d[i]);
```

런타임에서 `__vitePreload(baseModule, deps, importerUrl)`가 실행되는 흐름은 다음과 같습니다.

```mermaid
flowchart TD
    Call["__vitePreload(baseModule, deps)"] --> Check["__VITE_IS_MODERN__ && deps.length > 0"]
    Check -->|"deps 순회"| Dedup["preloadOnce(seen, href) 중복 병합"]
    Dedup --> Branch{"CSS(.css) 여부"}
    Branch -->|"JS 청크"| LinkJS["<link rel='modulepreload'> 삽입 (비차단)"]
    Branch -->|"CSS 파일"| LinkCSS["<link rel='stylesheet'> 삽입 + load 대기"]
    LinkJS --> RunBase["allSettled 후 baseModule() 실행"]
    LinkCSS --> RunBase
    RunBase -->|"실패 시"| ErrEvent["dispatchEvent('vite:preloadError')"]
```

실제 `preload` 함수는 운영 엣지 케이스도 꼼꼼히 처리합니다.

- **`preloadOnce` 중복 병합**: `seen`에 진행 중 Promise를 저장해 중복 `<link>`를 막습니다. 성공 시 `undefined`, 실패 시 `delete seen[href]`로 재시도를 허용합니다.
- **SSR 스킵**: 기존 `<link>`를 역순 스캔해 SSR이 이미 넣은 스타일·프리로드는 건너뜁니다.
- **CSS 대기 vs JS 비차단**: JS는 `rel="modulepreload"`(미지원 시 `detectScriptRel()`이 `preload` + `as="script"` 폴백)만 붙여 병렬 로드합니다. CSS는 `load`/`error`를 기다린 뒤 `baseModule()`을 실행해 FOUC를 막습니다.
- **CSP `nonce`·`modulePreload: false`**: `<meta property="csp-nonce">` 값을 새 `<link>`에 복사합니다. `build.modulePreload: false`나 `resolveDependencies` 커스텀에서도 `.css`는 유지하며, 빈 JS가 제거된 순수 CSS 청크(`removedPureCssFilesCache`)는 `import()`를 `Promise.resolve({})`로 치환합니다.

---

## 3. 변수 기반 동적 임포트와 `dynamicImportVars.ts`의 정적 분석 한계

페이지나 언어팩을 변수로 불러올 때 템플릿 리터럴 `import()`를 자주 씁니다.

```typescript
// 변수 경로를 사용한 동적 임포트
const loadPage = (pageName: string) => import(`./pages/${pageName}.tsx`);
```

Vite는 이를 `packages/vite/src/node/plugins/dynamicImportVars.ts`의 `dynamicImportVarsPlugin`으로 처리합니다. 번들 빌드에서는 Rolldown의 `nativeDynamicImportVarsPlugin`이, 비번들 환경에서는 `es-module-lexer`와 `dynamicImportToGlob`이 동작합니다. 백틱(`` ` ``)으로 시작하고 `/* @vite-ignore */`가 없는 동적 임포트를 만나면 `import.meta.glob(...)`과 가상 모듈 `\0vite/dynamic-import-helper.js` 호출로 변환합니다.

```javascript
// Vite가 변환한 결과 형태
import __variableDynamicImportRuntimeHelper from "\0vite/dynamic-import-helper.js";

const loadPage = (pageName) =>
  __variableDynamicImportRuntimeHelper(
    import.meta.glob("./pages/*.tsx"),
    `./pages/${pageName}.tsx`,
    3, // rawPattern.split('/').length
  );
```

런타임 헬퍼(`dynamicImportHelper`)를 보면 변수 임포트 실패 원인이 바로 보입니다.

```javascript
// packages/vite/src/node/plugins/dynamicImportVars.ts 내부 헬퍼 요약
const dynamicImportHelper = (glob, path, segs) => {
  const v = glob[path];
  if (v) return typeof v === 'function' ? v() : Promise.resolve(v);
  return new Promise((_, reject) => {
    (typeof queueMicrotask === 'function' ? queueMicrotask : setTimeout)(
      reject.bind(
        null,
        new Error(
          'Unknown variable dynamic import: ' +
            path +
            (path.split('/').length !== segs
              ? '. Note that variables only represent file names one level deep.'
              : ''),
        ),
      ),
    );
  });
};
```

이 구조 때문에 세 가지 제약이 따릅니다. 첫째, **변수는 1단계 깊이만 매칭**하므로 `'admin/Dashboard'`처럼 슬래시가 들어가면 `segs`가 어긋나 거부됩니다. 중첩 경로는 슬래시를 리터럴로 쓰거나 `import.meta.glob('./pages/**/*.tsx')`를 사용합니다. 둘째, 상대 경로(또는 별칭)와 명시적 확장자가 없으면 변환이 생략되거나 과도한 청크가 생성됩니다. 셋째, 외부 URL은 `/* @vite-ignore */`로 우회합니다. 고정 라우트는 명시적 팩토리 맵이 예측 가능하고 타입도 안전합니다.

---

## 4. 배포 직후 청크 404와 `vite:preloadError` 자동 복구 패턴

프로덕션에서 새 버전을 배포하면 청크 해시가 바뀝니다(`CheckoutView-A9c1.js` → `CheckoutView-B4f9.js`). 배포 전부터 열린 탭에서 결제 버튼을 누르면 삭제된 구 해시를 요청하게 됩니다. SPA 폴백(`try_files $uri /index.html`) 서버라면 `text/html`이 내려오며 `Failed to fetch dynamically imported module` 에러가 터지고, CSS 실패 시 `failedCssLinks` 기록과 함께 `Unable to preload CSS for ...`가 발생합니다.

Vite는 `importAnalysisBuild.ts`의 `handlePreloadError`에서 `vite:preloadError` 이벤트를 발행해 이 장애를 잡을 수 있게 합니다.

```javascript
// packages/vite/src/node/plugins/importAnalysisBuild.ts (handlePreloadError)
function handlePreloadError(err) {
  const e = new Event('vite:preloadError', { cancelable: true });
  e.payload = err;
  window.dispatchEvent(e);
  if (!e.defaultPrevented) {
    throw err;
  }
}
```

리스너가 `event.preventDefault()`를 호출하지 않으면 원래 에러가 그대로 `throw`됩니다. 실무에서는 최신 `index.html`을 받도록 새로고침하되, 오프라인이나 CDN 장애 시 무한 새로고침을 막는 **`sessionStorage` 쿨다운 가드**를 반드시 둡니다.

```typescript
// src/utils/preloadRecovery.ts
const RELOAD_GUARD_KEY = 'vite-preload-reload-at';
const RELOAD_COOLDOWN_MS = 10_000;

export function registerPreloadErrorRecovery(): void {
  window.addEventListener('vite:preloadError', (event) => {
    const now = Date.now();
    const lastReload = Number(sessionStorage.getItem(RELOAD_GUARD_KEY) ?? '0');

    // 10초 내 재시도라면 루프를 멈추고 ErrorBoundary에 위임
    if (now - lastReload < RELOAD_COOLDOWN_MS) {
      return;
    }

    event.preventDefault();
    sessionStorage.setItem(RELOAD_GUARD_KEY, String(now));
    window.location.reload();
  });
}
```

이 함수는 `main.tsx` 최상단에서 앱 마운트 전에 등록합니다. 10초 안에 같은 오류가 재발하면 `preventDefault()`를 건너뛰어 `ErrorBoundary`가 재시도 안내 UI를 보여주게 합니다.

---

## 5. 라우트 분할, 워터폴 트레이드오프와 사용자 의도 기반 프리페칭

React Router에서는 `React.lazy()`와 `Suspense`로 2차 라우트를 분리합니다. `Suspense`는 콘텐츠 영역 가까이에 두어 전환 중에도 상단 내비게이션이 유지되게 합니다.

```tsx
// src/router/index.tsx
import React, { Suspense, lazy } from 'react';
import { createBrowserRouter } from 'react-router-dom';
import HomeView from '../pages/HomeView'; // 첫 진입 화면은 정적 임포트 유지

export const loadProductDetail = () => import('../pages/ProductDetail');
export const loadCheckoutView = () => import('../pages/CheckoutView');
export const loadUserProfile = () => import('../pages/UserProfile');

const ProductDetail = lazy(loadProductDetail);
const CheckoutView = lazy(loadCheckoutView);
const UserProfile = lazy(loadUserProfile);

const RouteFallback: React.FC = () => (
  <div className="route-skeleton" role="status" aria-live="polite">
    화면을 불러오는 중입니다...
  </div>
);

export const router = createBrowserRouter([
  { path: '/', element: <HomeView /> },
  {
    path: '/products/:id',
    element: (
      <Suspense fallback={<RouteFallback />}>
        <ProductDetail />
      </Suspense>
    ),
  },
  {
    path: '/checkout',
    element: (
      <Suspense fallback={<RouteFallback />}>
        <CheckoutView />
      </Suspense>
    ),
  },
  {
    path: '/profile',
    element: (
      <Suspense fallback={<RouteFallback />}>
        <UserProfile />
      </Suspense>
    ),
  },
]);
```

팩토리 함수를 `export`해 두면 호버·포커스 시점(클릭 전 평균 100~300ms)에 같은 `__vitePreload` 호출을 먼저 실행해 전환 지연을 줄일 수 있습니다.

```typescript
// src/utils/prefetch.ts
type ComponentFactory = () => Promise<unknown>;

const prefetchedSet = new Set<ComponentFactory>();

function shouldSkipPrefetch(): boolean {
  const conn = (navigator as Navigator & {
    connection?: { saveData?: boolean; effectiveType?: string };
  }).connection;
  if (!conn) return false;
  return Boolean(conn.saveData || conn.effectiveType === '2g' || conn.effectiveType === 'slow-2g');
}

export function prefetchComponent(factory: ComponentFactory): void {
  if (prefetchedSet.has(factory) || shouldSkipPrefetch()) {
    return;
  }
  prefetchedSet.add(factory);
  factory().catch((err) => {
    console.warn('[Prefetch] 모듈 사전 로드 실패:', err);
    prefetchedSet.delete(factory);
  });
}
```

```tsx
// src/components/PrefetchLink.tsx
import React from 'react';
import { Link, LinkProps } from 'react-router-dom';
import { prefetchComponent } from '../utils/prefetch';

interface PrefetchLinkProps extends LinkProps {
  prefetchFactory?: () => Promise<unknown>;
}

export const PrefetchLink: React.FC<PrefetchLinkProps> = ({
  to,
  prefetchFactory,
  children,
  onMouseEnter,
  onFocus,
  ...rest
}) => {
  const trigger = () => {
    if (prefetchFactory) prefetchComponent(prefetchFactory);
  };

  return (
    <Link
      to={to}
      onMouseEnter={(e) => {
        trigger();
        onMouseEnter?.(e);
      }}
      onFocus={(e) => {
        trigger();
        onFocus?.(e);
      }}
      {...rest}
    >
      {children}
    </Link>
  );
};
```

화면 특성에 따라 아래 기준으로 전략을 고릅니다.

| 전략 | 초기 번들 영향 | 전환 지연 | 대역폭 낭비 | 적합한 대상 |
| :--- | :--- | :--- | :--- | :--- |
| **정적 `import`** | 증가 | 0ms | 높음 | 첫 진입 `HomeView`, 공통 레이아웃 |
| **라우트 `import()`** | 감소 | 1 RTT + 파싱 | 낮음 | 결제·관리자·설정 등 무거운 2차 라우트 |
| **Hover / Focus 프리페칭** | 감소 유지 | 낮음 | 낮음 | 상단 내비게이션, 주요 CTA 버튼 |
| **Viewport 프리페칭** | 감소 유지 | 매우 낮음 | 높음 | 다음 이동 확률이 압도적인 단일 핵심 링크 |
| **`resolveDependencies`** | 미세 조정 | 필터에 따름 | 제어 가능 | 특정 라우트의 불필요한 JS 프리로드 제거 |

**언제 분할·프리페칭을 피해야 하는가**도 분명합니다. 첫 화면(`HomeView`)을 CSR에서 지연 로드하면 `index.js` 뒤에 1-hop 워터폴이 생깁니다. gzip 5~10kB 미만의 작은 컴포넌트는 요청 오버헤드가 더 크고, 목록 카드 수십 개에 뷰포트 프리페칭을 걸면 스크롤만으로 대역폭을 낭비합니다. 공통 벤더 분리는 [Vite Rollup manualChunks 벤더 분리 전략](/posts/vite-rollup-manual-chunks-vendor-splitting/)과 함께 맞춰 중복 번들링을 막습니다.

---

## 6. 프로덕션 빌드 산출물과 `modulepreload` 헤더 검증

`pnpm build` 후 라우트별 청크 분리와 `__vite__mapDeps` 주입 상태를 확인합니다.

![라우트 단위 동적 임포트 빌드 콘솔 화면](/assets/images/2026-09-09/vite-dynamic-import-build-chunks.png)
_그림 1. 라우트별 동적 임포트 적용 후 독립 청크(`HomeView`, `ProductDetail`, `CheckoutView`, `UserProfile`)가 분리된 빌드 출력 예시_

| 라우트 청크 | 원본 크기 | Gzip 크기 | 초기 진입 필요 여부 |
| :--- | :--- | :--- | :--- |
| `HomeView-D1a8.js` | 34.12 kB | 10.45 kB | 예 (첫 화면) |
| `ProductDetail-E4b2.js` | 62.40 kB | 18.20 kB | 아니오 |
| `CheckoutView-A9c1.js` | 88.15 kB | 25.80 kB | 아니오 |
| `UserProfile-F2e7.js` | 41.20 kB | 12.10 kB | 아니오 |

터미널에서 `dist/index.html`과 엔트리 청크의 프리로드 테이블을 바로 검증할 수 있습니다.

```bash
# 1. dist/index.html의 modulepreload 태그 확인
grep -E '(modulepreload|type="module")' dist/index.html

# 2. 엔트리 청크의 __vite__mapDeps 의존성 테이블 확인
grep -oE '__vite__mapDeps=\([^)]+\).*?\]' dist/assets/index-*.js
```

![Vite modulepreload 태그 및 HTTP 캐시 헤더 터미널 점검](/assets/images/2026-09-09/vite-network-modulepreload-waterfall-terminal.png)
_그림 2. HTML의 modulepreload 태그와 프로덕션 서버의 해시 에셋 캐시 헤더 점검 예시_

`vite preview`는 로컬 확인용 서버이므로 `immutable` 헤더를 기본 제공하지 않습니다. 프로덕션 Nginx·CDN에서는 `/assets/*`에 `Cache-Control: public, max-age=31536000, immutable`을, `/index.html`에 `Cache-Control: no-cache`를 분리 적용합니다. 분할 뒤에도 대형 라이브러리가 진입 번들에 남는다면 [rollup-plugin-visualizer를 활용한 번들 크기와 트리 쉐이킹 감사](/posts/vite-bundle-visualizer-tree-shaking-audit/)로 누수 경로를 추적합니다.

---

## 7. 운영 함정과 실무 적용 체크리스트

> **주의: 프로덕션 운영의 4가지 함정**
> 1. **`index.html` 장기 캐싱**: `index.html`에 긴 `max-age`를 걸면 `vite:preloadError`로 새로고침해도 구버전 HTML을 다시 읽습니다.
> 2. **쿨다운 없는 리로드**: `sessionStorage` 가드 없이 `location.reload()`만 쓰면 오프라인·CDN 장애 시 무한 새로고침에 빠집니다.
> 3. **구버전 에셋 즉시 삭제**: 배포 시 `--delete`로 이전 `/assets/*`를 바로 지우면 활성 탭에서 404가 몰립니다. 최근 1~2개 릴리스 에셋을 잠시 보존합니다.
> 4. **Vite 8 `build.chunkImportMap` 호환성**: `importMetaResolve`는 `import.meta.resolve`를 쓰며 부분 import map에서는 `preloadHashPlugin`이 해시를 보정합니다. 타깃 브라우저 지원 범위를 확인합니다.
{: .prompt-warning }

실무 적용 전 아래 5가지를 점검합니다.

1. **첫 화면 평탄화**: `HomeView`가 불필요한 비동기 경계 뒤에 숨어 워터폴을 만들지 않는지 확인합니다.
2. **변수 임포트 경계**: 템플릿 리터럴 `import()`의 1단계 깊이 제약을 점검하고 고정 라우트는 명시적 팩토리 맵을 씁니다.
3. **`vite:preloadError` 가드**: `main.tsx`에 쿨다운 가드를 등록하고 연속 실패 시 `ErrorBoundary` 폴백을 검증합니다.
4. **프리페칭 예산**: `Set` 중복 제거와 `navigator.connection.saveData` 우회 조건을 적용합니다.
5. **캐시 헤더 분리**: `curl -I`로 `index.html`(`no-cache`)과 `/assets/*`(`immutable`) 헤더를 확인합니다.

### 참고 자료

{% linkpreview "https://vite.dev/guide/features.html#preload-directives-generation" %}
{% linkpreview "https://vite.dev/guide/build.html#load-error-handling" %}
{% linkpreview "https://github.com/vitejs/vite/blob/main/packages/vite/src/node/plugins/importAnalysisBuild.ts" %}
{% linkpreview "https://github.com/vitejs/vite/blob/main/packages/vite/src/node/plugins/dynamicImportVars.ts" %}
