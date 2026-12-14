---
title: "Vite 벤더 청크 분리 전략과 manualChunks 및 Vite 8 codeSplitting"
description: "Vite 프로덕션 빌드에서 Rollup manualChunks와 Vite 8 Rolldown codeSplitting으로 벤더 청크를 분리하고 순환 참조와 캐시 무효화를 제어하는 전략을 소스 근거와 함께 정리합니다."
date: 2026-09-07 12:00:00 +0900
tags: [vite, rollup, code-splitting, caching, performance]
alt_url: /en/posts/vite-rollup-manual-chunks-vendor-splitting/
mermaid: true
---

> 비즈니스 로직과 외부 라이브러리가 단일 진입 번들에 묶이면 문구 한 줄만 고쳐도 수백 킬로바이트의 벤더 캐시가 함께 무효화됩니다. 이 글에서는 `vitejs/vite` `v8.4.3`(`rolldown@~1.4.0`) 소스를 기준으로 청크 크기 경고 조건, Rollup `manualChunks`와 Vite 8 `output.codeSplitting`의 차이, 순환 참조와 청크 파편화를 피하는 실무 기준을 정리합니다.

> 소스 분석은 `vitejs/vite` `v8.4.3`(`rolldown@~1.4.0`) 기준이며, Vite 7(Rollup) 호환 설정과 Vite 8(Rolldown) 네이티브 설정을 함께 다룹니다.
{: .prompt-info }

## 1. 단일 번들 경고의 내부 기준과 캐시 무효화 비용

코드 분할 설정 없이 Vite 프로젝트를 키우면 프로덕션 빌드에서 다음과 같은 경고 문구를 자주 보게 됩니다. 많은 팀이 `chunkSizeWarningLimit` 숫자만 올려 경고를 숨기지만, 이 메시지는 클라이언트 번들의 전송·파싱 비용이 임계점을 넘었다는 신호입니다.

```text
(!) Some chunks are larger than 500 kB after minification. Consider:
- Using dynamic import() to code-split the application
- Use build.rollupOptions.output.manualChunks to improve chunking
```

![단일 대형 번들 빌드 경고 화면](/assets/images/2026-09-07/vite-build-vendor-splitting-large-warning.png)
_그림 1. 단일 index.js 진입 청크에 애플리케이션 코드와 벤더 라이브러리가 함께 묶여 1.4MB를 초과한 샘플 빌드 경고 화면_

`vitejs/vite` 소스를 보면 경고 조건이 명확합니다. `packages/vite/src/node/build.ts`는 `chunkSizeWarningLimit` 기본값을 `500`(kB)으로 두고, `packages/vite/src/node/plugins/reporter.ts`는 `nativeReporterPlugin`에 `warnLargeChunks`를 전달합니다. 이 플래그는 `minify && !lib && consumer === 'client'`일 때만 활성화되므로 라이브러리·SSR·비압축 빌드에서는 울리지 않고 압축 완료 클라이언트 청크가 500kB를 넘을 때만 작동합니다.

단일 대형 번들은 두 가지 비용을 만듭니다. 첫째, 첫 화면에 불필요한 차트 엔진이나 에디터까지 초기 스크립트에 함께 내려와 전송·파싱 시간이 늘어나고 FCP·LCP가 떨어집니다. 둘째, 브라우저 장기 캐시가 깨집니다. Vite는 `assets/[name]-[hash].js` 해시 파일명을 생성하며 `Cache-Control: public, max-age=31536000, immutable` 헤더와 결합해 디스크 캐시에서 즉시 읽습니다. 하지만 React 코어와 매일 배포되는 비즈니스 코드가 한 파일에 묶이면 작은 수정에도 전체 해시가 바뀌어 재방문 사용자가 1MB 이상을 다시 내려받아야 합니다. 하위 청크 해시 변경이 상위 청크까지 번지는 연쇄 해시 무효화도 문제이며, Vite 8(`v8.4.3`) `build.ts`의 실험 옵션 `chunkImportMap?: boolean`이 이를 줄이기 위해 도입되었습니다.

## 2. 브라우저 캐시 수명 주기와 청크 파편화의 경계

청크 분리 기준은 단순 파일 크기가 아니라 변경 빈도와 소비 범위입니다. 모든 화면에서 공통으로 쓰며 업그레이드 주기가 긴 프레임워크 코어, 디자인 시스템 UI 컴포넌트, 특정 분석 화면 전용 차트 라이브러리, 매일 바뀌는 비즈니스 로직은 캐시 수명이 서로 다릅니다.

```mermaid
flowchart TD
    A["단일 번들 index-D8x2aQ.js (1.4MB)"] -->|"로직 1줄 수정"| B["전체 1.4MB 캐시 무효화"]
    C["변경 주기별 벤더 분리"] --> D["vendor-react (138kB) 캐시 유지"]
    C --> E["vendor-ui (242kB) 캐시 유지"]
    C --> F["index-[hash].js (145kB)만 재다운로드"]
```

변경 주기별로 경계를 나누면 일상 배포에서 바뀌는 파일은 진입·수정 라우트 청크로 줄고 안정 벤더는 디스크 캐시에 유지됩니다. 다만 청크를 잘게 쪼갤수록 빨라지지는 않습니다. HTTP/2·HTTP/3 멀티플렉싱 환경에서도 과도한 파편화는 Gzip·Brotli 사전 압축 효율을 떨어뜨려 총 전송 바이트를 늘리고, ES 모듈 연결과 `<link rel="modulepreload">` 누락에 따른 워터폴 지연을 키웁니다.

다음 경우에는 수동 벤더 분리를 억지로 도입하지 않는 편이 낫습니다.

- 전체 압축 후 클라이언트 JS가 200~300kB 미만인 소규모 서비스: 단일 진입 청크와 라우트 동적 `import()`만으로 충분합니다.
- 패키지당 1개 청크 전략: 수십~수백 개의 소형 파일이 생겨 압축 손실과 초기 파싱 오버헤드가 급증합니다.

실무에서는 초기 경로용 안정 벤더를 2~4개 그룹으로 두고, 각 수동 청크가 압축 전 최소 30~50kB 이상이 되도록 묶는 편이 균형이 좋습니다.

## 3. Rollup manualChunks의 객체형과 함수형 동작 차이

Vite 7 이하의 Rollup 기반 빌드에서는 `build.rollupOptions.output.manualChunks`를 객체형과 함수형 두 방식으로 작성할 수 있었습니다.

```typescript
// vite.config.ts (Vite 7 / Rollup 객체형 — Vite 8에서는 미지원)
import { defineConfig } from 'vite';

export default defineConfig({
  build: {
    rollupOptions: {
      output: {
        manualChunks: {
          'vendor-react': ['react', 'react-dom', 'react-router-dom'],
          'vendor-utils': ['lodash-es', 'dayjs', 'axios'],
        },
      },
    },
  },
});
```

객체형은 청크 이름에 진입 모듈 ID 배열을 매핑합니다. 설정은 짧지만 지정한 모듈의 정적 간접 의존성까지 암묵적으로 끌어들이므로, 공통 내부 모듈이 엮일 때 의도치 않은 청크 병합이나 상호 참조가 생기기 쉽습니다. 게다가 Vite 8(Rolldown)에서는 객체형 `manualChunks`가 완전히 제거되었습니다.

함수형 `manualChunks(id, { getModuleInfo })`는 각 모듈의 절대 경로(`id`)를 받아 청크 이름을 반환하거나 `undefined`를 돌려 번들러 기본 알고리즘에 맡깁니다.

| 비교 항목 | 객체형 (`Record<string, string[]>`) | 함수형 (`(id, meta) => string \| void`) | Vite 8 `codeSplitting.groups` |
| :--- | :--- | :--- | :--- |
| **패키지 패밀리 묶기** | 패키지명을 수동으로 나열 | 경로 패턴·정규식으로 스코프 매칭 | `test` 정규식·함수와 `priority` 선언 |
| **간접 의존성 제어** | 하위 의존성이 암묵적으로 포함 | `id` 기준으로 명시적 포함·위임 | `minSize`·`maxSize`와 우선순위 제어 |
| **pnpm / OS 경로 대응** | 중첩 스토어 경로에 취약 | `.pnpm/`과 `\` 정규화 필요 | `[/\\]` 정규식으로 일관 매칭 |
| **Vite 8(Rolldown) 지원** | **제거됨(사용 불가)** | 하위 호환 지원(JS 콜백 FFI 비용) | **공식 권장 네이티브 방식** |

함수형 규칙에서 자주 놓치는 지점은 Windows의 `\` 경로 구분자와 pnpm의 `.pnpm/` 중첩 경로입니다. `id.includes('/react/')`처럼 단순 비교하면 Windows에서 매칭이 빠지고, `id.includes('react')`처럼 느슨하게 쓰면 `react-icons` 같은 무관한 패키지가 `vendor-react`에 섞여 청크가 비대해집니다.

## 4. 순환 참조 ReferenceError와 동적 임포트 충돌 방지

수동 청크 분할 직후 `vite preview`에서 화면이 멈추며 아래 경고와 런타임 에러가 동시에 발생하는 사례가 흔합니다.

```text
(!) Circular dependency:
vendor-react -> vendor-ui -> vendor-react
```

```text
Uncaught ReferenceError: Cannot access 'X' before initialization
```

`vite dev`에서는 모듈이 네이티브 ESM 단위로 개별 평가되어 통과하지만, 프로덕션 빌드에서 수동 청크가 평가 순서를 바꾸면 문제가 드러납니다. 두 청크가 서로를 참조할 때 초기화되지 않은 `const`·`class` 선언을 다른 청크의 최상위 코드가 먼저 읽으면 TDZ에 걸려 즉시 `ReferenceError`가 발생합니다.

이를 막으려면 세 가지 원칙을 지켜야 합니다.

1. **강결합 패키지 패밀리는 한 청크에 둡니다.** `react`·`react-dom`·`scheduler`, `@tanstack/react-query`·`@tanstack/query-core`, `echarts`·`zrender`처럼 내부 상태를 공유하는 쌍은 반드시 같은 청크로 묶습니다.
2. **포괄적인 `return 'vendor'` 폴백을 피합니다.** 나머지 `node_modules`를 모두 하나의 청크로 몰아넣으면 순환 참조가 가장 쉽게 생깁니다. 명시한 핵심 벤더 외에는 `undefined`를 반환해 번들러 기본 공유 청크 전략에 맡기는 편이 안전합니다.
3. **지연 로딩 라우트 전용 패키지를 전역 벤더로 묶지 않습니다.** 관리자 화면에서만 동적 `import()`로 불러오는 차트·에디터를 전역 벤더 규칙에 넣으면 초기 로딩 지연 이점이 사라집니다. 라우트 경계는 [Vite 동적 import 기반 라우트 코드 스플리팅](/posts/vite-dynamic-import-route-splitting/)과 맞춰 설계해야 초기 전송량이 줄어듭니다.

> `manualChunks` 끝에 포괄적인 `return 'vendor'` 폴백을 두면 지연 로딩 라이브러리가 전역 청크에 흡수되거나 핵심 벤더와 순환 참조를 만들어 런타임 TDZ 에러를 유발할 수 있습니다.
{: .prompt-warning }

## 5. 실무형 벤더 분리 설정과 빌드 산출물 검증

경로 구분자 정규화와 pnpm 대응, 명시적 기본 전략 위임을 반영한 Vite 7 호환 `manualChunks` 설정은 다음과 같습니다.

```typescript
// vite.config.ts (Vite 7 / Rollup 호환 함수형 설정)
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';

const REACT_CORE_RE = /\/node_modules\/(?:react|react-dom|scheduler|react-router|react-router-dom)\//;
const CHARTS_RE = /\/node_modules\/(?:echarts|zrender|d3(?:-[^/]+)?)\//;
const UI_RE = /\/node_modules\/(?:antd|@ant-design|@emotion)\//;
const UTILS_RE = /\/node_modules\/(?:lodash-es|dayjs|axios)\//;

export default defineConfig({
  plugins: [react()],
  build: {
    target: 'es2020',
    chunkSizeWarningLimit: 600,
    rollupOptions: {
      output: {
        manualChunks(id) {
          const normalizedId = id.replace(/\\/g, '/');
          if (!normalizedId.includes('/node_modules/')) {
            return;
          }

          if (REACT_CORE_RE.test(normalizedId)) return 'vendor-react';
          if (CHARTS_RE.test(normalizedId)) return 'vendor-charts';
          if (UI_RE.test(normalizedId)) return 'vendor-ui';
          if (UTILS_RE.test(normalizedId)) return 'vendor-utils';

          return;
        },
      },
    },
  },
});
```

pnpm 가상 스토어 경로도 최종 패키지 앞에는 `/node_modules/<pkg>/`가 붙으므로 위 정규식은 npm·Yarn·pnpm 모두에서 동일하게 동작합니다. 샘플 React 프로젝트에서 벤더 분리를 적용해 빌드한 결과는 아래와 같습니다.

![manualChunks 적용 후 청크 분리 완료 화면](/assets/images/2026-09-07/vite-build-manualchunks-optimized-chunks.png)
_그림 2. 벤더 청크 분리 적용 후 vendor-react, vendor-ui, vendor-charts, vendor-utils, index 진입 청크로 분리된 샘플 빌드 결과_

| 산출물 청크 | 압축 전 크기 (Minified) | Gzip 전송 크기 | 주요 역할 및 변경 빈도 |
| :--- | :---: | :---: | :--- |
| `vendor-react-C8k2.js` | 138.42 kB | 44.18 kB | React 코어·라우터 (변경 매우 낮음) |
| `vendor-ui-B5m1.js` | 242.11 kB | 68.40 kB | UI 컴포넌트 프레임워크 (변경 낮음) |
| `vendor-charts-F3x9.js` | 312.80 kB | 89.15 kB | 대시보드 차트 라이브러리 (기능 추가 시 변경) |
| `vendor-utils-A9q4.js` | 84.22 kB | 24.10 kB | 유틸리티·HTTP 클라이언트 (변경 낮음) |
| `index-E7d1.js` | 145.29 kB | 39.75 kB | 애플리케이션 비즈니스 로직 (매 배포 변경) |

1.4MB 단일 진입 번들이 해소되고 `index-E7d1.js`는 145.29kB(gzip 39.75kB)로 줄었습니다. 배포 전에는 `dist/index.html`에서 홈 화면에 불필요한 `vendor-charts`가 `<script>`나 `<link rel="modulepreload">`로 선로딩되지 않는지 확인하고, 앱 코드를 소폭 수정해 두 번 빌드했을 때 벤더 청크 해시가 그대로 유지되는지 비교합니다. 각 청크 내부에 의도치 않은 로케일이나 폴리필이 섞였는지는 [Vite 번들 시각화와 Tree Shaking 점검](/posts/vite-bundle-visualizer-tree-shaking-audit/) 절차로 확인하는 편이 정확합니다.

## 6. Vite 8 소스로 보는 rolldownOptions와 codeSplitting 전환

Vite 8은 프로덕션 번들러를 Rollup에서 Rust 기반 Rolldown(`vitejs/vite` `v8.4.3` 기준 `rolldown@~1.4.0`)으로 전환했습니다. `packages/vite/src/node/build.ts`(L195–209)를 보면 `rollupOptions`가 `@deprecated`로 표시되고 `rolldownOptions`가 표준 필드가 되었습니다.

```typescript
// packages/vite/src/node/build.ts (vitejs/vite v8.4.3 발췌)
export interface BuildEnvironmentOptions {
  /**
   * Whether to use import maps feature to optimize chunk caching efficiency.
   * @default false
   * @experimental
   */
  chunkImportMap?: boolean
  /**
   * Alias to `rolldownOptions`
   * @deprecated Use `rolldownOptions` instead.
   */
  rollupOptions?: RolldownOptions
  /**
   * Will be merged with internal rolldown options.
   * https://rolldown.rs/reference/Interface.RolldownOptions
   */
  rolldownOptions?: RolldownOptions
}
```

하위 호환 구현은 `packages/vite/src/node/utils.ts`(L1543–1564)의 `setupRollupOptionCompat`에 있습니다. `build.ts`(L468, L524)가 이를 호출하면 `buildConfig.rolldownOptions ??= buildConfig.rollupOptions`로 값을 넘긴 뒤 `Object.defineProperty`로 `rollupOptions`를 `rolldownOptions` 프록시로 연결합니다. 둘이 동시에 선언되면 `rollupOptions`가 무시되며 `hasBothRollupOptionsAndRolldownOptions`(`utils.ts` L1582–1597)가 이를 감지하므로, Vite 8에서는 모든 설정을 `build.rolldownOptions`로 통일해야 합니다.

청크 분할은 `build.ts`(L792–800)에서 Rolldown 네이티브 `output.codeSplitting` 중심으로 조립됩니다. `umd`·`iife`나 단일 입력 WebWorker SSR에서는 자동으로 `codeSplitting: false`가 들어가고, 일반 ES 빌드에는 사용자 설정이 전달됩니다. 함수형 `manualChunks(id)`는 모듈마다 Rust–JS FFI 콜백을 왕복하므로, Vite 8에서는 Rust 측에서 정규식과 우선순위를 직접 평가하는 `output.codeSplitting.groups`를 권장합니다.

```typescript
// vite.config.ts (Vite 8 / Rolldown 네이티브 codeSplitting 설정)
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';

export default defineConfig({
  plugins: [react()],
  build: {
    target: 'es2020',
    chunkSizeWarningLimit: 600,
    rolldownOptions: {
      output: {
        codeSplitting: {
          groups: [
            {
              name: 'vendor-react',
              test: /node_modules[/\\](?:react|react-dom|scheduler|react-router|react-router-dom)[/\\]/,
              priority: 30,
            },
            {
              name: 'vendor-charts',
              test: /node_modules[/\\](?:echarts|zrender|d3(?:-[^/\\]+)?)[/\\]/,
              priority: 25,
            },
            {
              name: 'vendor-ui',
              test: /node_modules[/\\](?:antd|@ant-design|@emotion)[/\\]/,
              priority: 20,
              minSize: 30_000,
            },
            {
              name: 'vendor-utils',
              test: /node_modules[/\\](?:lodash-es|dayjs|axios)[/\\]/,
              priority: 15,
            },
          ],
        },
      },
    },
  },
});
```

`priority`가 높은 그룹이 모듈을 먼저 가져가고 `minSize`·`maxSize`로 청크 크기 하한·상한을 선언적으로 제어할 수 있습니다. 같은 `output` 객체에 `codeSplitting`과 `manualChunks`를 함께 두면 Rolldown이 경고를 내고 `manualChunks`를 무시하므로 전환 시 기존 콜백은 삭제합니다.

## 7. 운영 환경 점검 항목과 적용 체크리스트

로컬 빌드만으로 운영 캐시 전략이 완성되지는 않습니다. `dist/assets/*`에는 `Cache-Control: public, max-age=31536000, immutable`을, `index.html`에는 `Cache-Control: no-cache`를 설정해야 새 배포 직후 구버전 해시 요청 404를 막을 수 있습니다. 또한 롤링 배포 중 구버전 탭에서 지연 라우트 청크를 요청할 때 나는 `ChunkLoadError`를 막으려면 이전 `assets/` 파일을 CDN에 일정 기간 유지하거나 `vite:preloadError` 이벤트로 복구 경로를 둡니다.

적용 및 Vite 8 마이그레이션 전 점검 목록은 다음과 같습니다.

- **경고 원인 선행 확인**: `chunkSizeWarningLimit`을 올리기 전에 라우트 동적 `import()` 누락과 초기 진입 청크의 비필수 의존성부터 정리합니다.
- **Vite 8 설정 단일화**: 객체형 `manualChunks`를 제거하고 `build.rolldownOptions`와 `output.codeSplitting.groups`로 통일해 이중 선언 충돌을 없앱니다.
- **순환 참조 및 TDZ 검증**: 빌드 로그의 `Circular dependency` 경고를 점검하고 `vite preview`에서 주요 라우트를 직접 탐색해 런타임 `ReferenceError`가 없는지 확인합니다.
- **해시 안정성 교차 확인**: 앱 코드만 수정해 두 번 연속 빌드한 뒤 벤더 청크 파일명의 해시가 변하지 않았는지 비교합니다.
- **초기 네트워크 균형 점검**: DevTools Network 탭에서 첫 진입 JS 요청 수와 총 압축 전송량을 확인해 과도한 파편화를 방지합니다.

### 참고 자료

{% linkpreview "https://vite.dev/config/build-options.html" %}

{% linkpreview "https://vite.dev/guide/migration.html" %}

{% linkpreview "https://rolldown.rs/in-depth/manual-code-splitting" %}

{% linkpreview "https://rollupjs.org/configuration-options/#output-manualchunks" %}
