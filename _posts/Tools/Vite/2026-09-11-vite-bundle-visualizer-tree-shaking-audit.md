---
title: "rollup-plugin-visualizer를 활용한 Vite 번들 분석과 트리 쉐이킹 점검"
description: "Vite 8(Rolldown) 빌드 리포터와 rollup-plugin-visualizer 연동 구조를 소스 기준으로 살펴보고, CommonJS·sideEffects·배럴 파일로 깨진 트리 쉐이킹 교정과 CI 번들 예산 게이트 구축 방법을 정리합니다."
date: 2026-09-11 12:00:00 +0900
tags: [vite, rollup, performance, build-tools]
alt_url: /en/posts/vite-bundle-visualizer-tree-shaking-audit/
mermaid: true
---

> 청크 총합 크기만 봐서는 어떤 패키지가 데드 코드를 끌고 들어왔는지 알 수 없습니다. Vite 8(`v8.4.3`, `rolldown@~1.4.0`) 빌드 리포터와 `rollup-plugin-visualizer` 연동 구조를 소스 기준으로 살펴보고, CommonJS·`sideEffects`·배럴 파일로 깨진 트리 쉐이킹을 교정해 CI 번들 예산 게이트까지 연결합니다.

> 내부 동작은 `vitejs/vite` v8.4.3(`packages/vite/src/node/build.ts`, `packages/vite/src/node/plugins/reporter.ts`)과 `rolldown@~1.4.0` 소스를 기준으로 확인했습니다.
{: .prompt-info }

---

## 1. 번들 크기 3대 지표와 Vite 8 네이티브 빌드 리포터의 동작

번들 최적화를 시작할 때는 먼저 줄이려는 크기 지표를 구분해야 합니다. 같은 JS 번들도 측정 지점에 따라 세 수치가 다릅니다.

- **Stat Size**: 트리 쉐이킹·미니파이 전, 번들러가 읽은 원본 모듈 크기 합계입니다.
- **Parsed Size**: Rolldown이 미사용 코드를 제거하고 Oxc/Terser로 축소한 출력 JS 크기입니다. 압축 해제 뒤 V8 파싱·컴파일·메모리 비용과 직결됩니다.
- **Gzip / Brotli Size**: HTTP 압축 후 네트워크로 전송되는 실제 페이로드 크기입니다.

Gzip이 25kB여도 Parsed Size가 250kB를 넘으면 모바일 기기에서는 다운로드보다 JS 파싱·실행이 초기 상호작용을 더 지연시킵니다. 따라서 두 지표를 함께 비교해야 합니다.

Vite 8은 프로덕션 빌드 끝에 기본 요약을 출력합니다. `packages/vite/src/node/plugins/reporter.ts`의 `buildReporterPlugin(config)`는 `perEnvironmentPlugin('native:reporter', ...)`로 등록되어 `rolldown/experimental`의 `viteReporterPlugin` 네이티브 리포터에 출력을 위임합니다.

```typescript
// packages/vite/src/node/plugins/reporter.ts (Vite v8.4.3 발췌)
export function buildReporterPlugin(config: ResolvedConfig): Plugin {
  return perEnvironmentPlugin('native:reporter', (env) => {
    const tty = process.stdout.isTTY && !process.env.CI
    const shouldLogInfo = LogLevels[config.logLevel || 'info'] >= LogLevels.info
    const assetsDir = path.join(env.config.build.assetsDir, '/')
    return nativeReporterPlugin({
      root: env.config.root,
      isTty: !!tty,
      isLib: !!env.config.build.lib,
      assetsDir,
      chunkLimit: env.config.build.chunkSizeWarningLimit,
      logInfo: shouldLogInfo ? (msg) => env.logger.info(msg) : undefined,
      reportCompressedSize: env.config.build.reportCompressedSize,
      warnLargeChunks:
        env.config.build.minify &&
        !env.config.build.lib &&
        env.config.consumer === 'client',
    })
  })
}
```

실무에서 확인할 동작 조건은 네 가지입니다. `process.stdout.isTTY && !process.env.CI` 덕분에 CI 로그에서는 진행률 덮어쓰기가 자동으로 꺼집니다. `build.ts` 기본값(`_buildEnvironmentOptionsDefaults`)은 `chunkSizeWarningLimit: 500`(압축 전 500 kB)과 `reportCompressedSize: true`입니다. `warnLargeChunks`는 `minify`가 켜져 있고 `build.lib`가 아니며 `consumer === 'client'`일 때만 동작해 SSR·라이브러리·비압축 빌드에서는 경고가 뜨지 않습니다. 또한 `reportCompressedSize: false`로 끄면 Gzip 출력이 생략됩니다.

네이티브 리포터는 **청크 총합**만 보여주므로, 청크 내부의 개별 패키지 기여도를 보려면 `rollup-plugin-visualizer`를 연결해야 합니다.

---

## 2. Vite 8 빌드 파이프라인과 rollup-plugin-visualizer 연동 구조

Vite 8은 프로덕션 번들러를 Rollup에서 Rust 기반 Rolldown(`rolldown@~1.4.0`)으로 전환했습니다. `packages/vite/src/node/build.ts`에서 기존 `build.rollupOptions`는 `@deprecated Use rolldownOptions instead.`로 표시되며 `setupRollupOptionCompat(merged)`가 `build.rolldownOptions`로 브리징합니다. 클라이언트 기본 미니파이어도 `'oxc'`로 바뀌었습니다(`minify: consumer === 'server' || isBundledDev ? false : 'oxc'`).

`resolveBuildPlugins(config)`는 `pre` 단계의 `perEnvironmentPlugin('vite:rollup-options-plugins', ...)`로 `build.rolldownOptions.plugins`를 `asyncFlatten`해 주입합니다. 이후 `rolldown(rolldownOptions)`로 번들을 만들고 `bundle.write(output)` 또는 `bundle.generate(output)`을 실행하며, `post` 단계에서 `buildImportAnalysisPlugin`, 선택적 `terserPlugin`, `manifestPlugin`, `buildReporterPlugin`을 마무리합니다.

`rollup-plugin-visualizer`는 Rollup 호환 `generateBundle` 훅에서 각 `OutputChunk`의 `modules`(`renderedLength`, `originalLength`)를 집계합니다. Vite 8 `build.ts`가 `ChunkMetadata`에 `__modules: chunk.modules`를 유지하므로 `build.rolldownOptions.plugins`에 그대로 연결할 수 있습니다. 일반 빌드 지연을 막기 위해 `--mode analyze` 또는 `ANALYZE=true`일 때만 활성화합니다.

```bash
# 개발 의존성으로 rollup-plugin-visualizer 설치
pnpm add -D rollup-plugin-visualizer
```

```typescript
// vite.config.ts
import { defineConfig, type PluginOption } from 'vite';
import react from '@vitejs/plugin-react';
import { visualizer } from 'rollup-plugin-visualizer';

export default defineConfig(({ mode }) => {
  const isAnalyze = mode === 'analyze' || process.env.ANALYZE === 'true';

  const analyzePlugins: PluginOption[] = isAnalyze
    ? [
        visualizer({
          filename: './stats/bundle-report.html', // dist 바깥에 저장해 배포 혼입 차단
          open: false,
          gzipSize: true,
          brotliSize: true,
          template: 'treemap', // 'treemap' | 'sunburst' | 'network' | 'raw-data'
          title: 'Production Bundle Audit',
        }) as PluginOption,
      ]
    : [];

  return {
    plugins: [react()],
    build: {
      // build.ts는 rolldownOptions.output.sourcemap을 경고 후 무시하므로 build.sourcemap 사용
      sourcemap: isAnalyze,
      rolldownOptions: {
        plugins: analyzePlugins,
      },
    },
  };
});
```

```json
// package.json
{
  "scripts": {
    "dev": "vite",
    "build": "vite build",
    "build:analyze": "vite build --mode analyze",
    "preview": "vite preview"
  }
}
```

`filename`을 `dist/` 바깥(`./stats/bundle-report.html`)에 두면 분석 HTML이 배포 경로에 섞이지 않습니다. 또한 `buildOutputOptions`가 `rolldownOptions.output.sourcemap`을 무시하므로 소스맵은 최상위 `build.sourcemap`으로 지정합니다.

> `stats/bundle-report.html`과 `.js.map`에는 내부 경로와 원본 소스가 노출됩니다. `stats/`를 `.gitignore`에 넣고 CI 리포트는 비공개 아티팩트로만 보관해야 합니다.
{: .prompt-warning }

---

## 3. Rolldown 트리 쉐이킹 정적 분석 원리와 sideEffects·PURE 주석

함수 하나만 임포트했는데 패키지 전체가 남았다면, 번들러가 나머지 코드를 **제거해도 안전하다고 정적으로 증명하지 못한 것**입니다. Rolldown은 코드를 실행하지 않고 ESM 정적 `import`/`export` AST의 도달 가능성만 추적하며 네 가지 신호로 보존 여부를 결정합니다.

1. **엔트리 시그니처(`preserveEntrySignatures`)**: `build.ts`의 `resolveRolldownOptions`는 클라이언트 앱에 `false`, SSR에 `'allow-extension'`, `build.lib`에 `'strict'`를 적용합니다. 앱 빌드에서는 미사용 엔트리 export를 제거할 수 있지만 라이브러리 모드는 모두 보존합니다.
2. **모듈 부작용(`"sideEffects"`, `treeshake.moduleSideEffects`)**: 임포트만으로 전역 상태를 바꾸거나 CSS·폴리필을 등록하는 파일은 삭제할 수 없습니다. Rolldown은 기본적으로 부작용을 가정(`true`)하며 `package.json`에 `"sideEffects": false`나 예외 패턴이 있을 때만 미사용 모듈을 통째로 제거합니다.
3. **순수 호출 주석(`treeshake.annotations`, `/*#__PURE__*/`)**: 최상위 함수 호출 앞에 `/*#__PURE__*/`(또는 `/*@__PURE__*/`)를 붙이면 `annotations: true`(기본값)일 때 반환값이 미사용이면 호출 전체가 제거됩니다.
4. **프로퍼티 읽기 부작용(`treeshake.propertyReadSideEffects`)**: `obj.prop` 조회도 `getter`나 `Proxy`를 실행할 수 있어 기본값이 `true`입니다. `false`로 낮추면 미사용 조회까지 지우지만 `getter` 초기화 로직이 있다면 동작이 바뀝니다.

CSS를 포함하는 사내 UI 패키지는 `package.json`에 예외 패턴을 선언합니다.

```json
// packages/ui-components/package.json
{
  "name": "@my-org/ui-components",
  "version": "1.2.0",
  "type": "module",
  "sideEffects": [
    "*.css",
    "*.scss",
    "./dist/polyfills.js"
  ]
}
```

리포트에서 대형 모듈을 찾아 교정하는 흐름은 아래와 같습니다.

```mermaid
flowchart TD
    A["pnpm build:analyze 실행"] --> B["treemap으로 대형 모듈 식별"]
    B --> C{"트리 쉐이킹 차단 원인"}
    C -->|"CJS 패키지"| D["ESM 배포판 또는 경량 대안 전환"]
    C -->|"sideEffects 미선언"| E["package.json sideEffects·PURE 주석 보강"]
    C -->|"배럴·순환 참조"| F["exports 서브패스 직접 임포트 전환"]
    D --> G["재빌드 후 Parsed·Gzip 및 라우트 검증"]
    E --> G
    F --> G
```

---

## 4. CommonJS 의존성과 배럴 파일이 트리 쉐이킹을 무너뜨리는 구조

데드 코드가 대량으로 남는 원인은 대부분 CommonJS(CJS) 혼입과 잘못 설계된 배럴 파일(`index.ts`)입니다.

**CommonJS 모듈이 정적 분석을 막는 이유**는 동적 실행 모델 때문입니다. CJS(`require`/`module.exports`)는 런타임에 프로퍼티를 덮어쓰거나 조건부 로딩을 할 수 있습니다. Vite 8은 `commonjsOptions: { include: [/node_modules/], extensions: ['.js', '.cjs'] }`로 CJS를 래핑하지만, 래퍼를 거치면 미사용 프로퍼티를 안전하게 자르지 못합니다. `lodash`에서 Named Import를 써도 전체 패키지가 포함되는 이유입니다.

```typescript
// 문제: CommonJS 배포판(lodash)에서 단일 함수 임포트
import { cloneDeep } from 'lodash';

// 해결: 순수 ESM 배포판(lodash-es)으로 전환
import { cloneDeep } from 'lodash-es';
```

동적 `require`로 로케일을 묶는 `moment` 대신 `date-fns`나 `dayjs`를 고르는 이유도 같습니다. 교체 전에는 `Map`/`Set` 복제나 타임존 동작을 단위 테스트로 먼저 확인합니다.

**배럴 파일(`index.ts`)이 트리 쉐이킹을 깨는 구조**도 주의해야 합니다. 모든 하위 모듈이 순수 ESM이고 부작용·순환 참조가 없다면 Rolldown은 배럴 파일도 쉐이킹할 수 있지만, 실무에서는 세 경로로 깨집니다.

1. **하위 모듈의 최상위 부작용**: 배럴에 묶인 컴포넌트 중 하나라도 `/*#__PURE__*/` 없는 최상위 팩토리 호출이나 CSS 임포트를 가지면 다른 컴포넌트만 써도 함께 살아남습니다.
2. **네임스페이스 임포트와 동적 키 조회**: `import * as UI` 뒤 `UI[type]`처럼 런타임 키로 조회하면 모든 export가 보존됩니다.
3. **순환 참조와 개발 서버 지연**: `A → index.ts → B → index.ts` 순환 경로는 쉐이킹을 막고 `vite dev`의 모듈 변환과 HMR도 느리게 만듭니다.

에디터·차트·캘린더처럼 무거운 모듈은 배럴에서 빼고 `package.json` `exports` 서브패스 직접 임포트를 사용합니다.

```json
// packages/ui-components/package.json
{
  "name": "@my-org/ui-components",
  "exports": {
    "./button": "./dist/button.js",
    "./heavy-calendar": "./dist/heavy-calendar.js"
  },
  "sideEffects": ["*.css"]
}
```

```typescript
// 미사용 시 제거되도록 최상위 팩토리 호출에 PURE 주석 명시
export const CalendarWidget = /*#__PURE__*/ createLazyWidget('calendar');
```

---

## 5. 번들 감사 실행 결과 해석과 전후 검증 절차

설정을 마쳤다면 `pnpm build:analyze`로 기준선을 확보합니다. 아래는 React + TypeScript 프로젝트에서 `lodash`의 `cloneDeep` 하나를 쓰다가 `lodash-es`로 전환한 예시 결과입니다.

![rollup-plugin-visualizer 실행 요약 CLI 화면](/assets/images/2026-09-11/vite-visualizer-cli-summary-report.png)
_그림 1. `pnpm build:analyze` 예시에서 `vendor-lodash.js`가 254.10 kB(gzip 24.15 kB)를 차지하는 상태_

![트리 쉐이킹 교정 전후 번들 사이즈 절감 비교 콘솔](/assets/images/2026-09-11/vite-tree-shaking-audit-build-diff.png)
_그림 2. `lodash-es` 전환 후 해당 청크가 18.42 kB(gzip 4.80 kB)로 줄어든 재빌드 결과_

| 비교 항목 | CommonJS `lodash` | ESM `lodash-es` | 변화량 |
| :--- | :---: | :---: | :---: |
| **Parsed Size (출력 JS)** | 254.10 kB | 18.42 kB | -235.68 kB (-92.7%) |
| **Gzip Size (전송 압축)** | 24.15 kB | 4.80 kB | -19.35 kB (-80.1%) |

이 수치는 단일 함수 예시 결과이며, 여러 함수를 쓰거나 다른 패키지가 CJS `lodash`를 간접 의존하면 절감 폭이 달라집니다.

감사 후에는 세 가지를 확인합니다. 첫째, 모듈이 **삭제됐는지 다른 공통 청크로 이동했는지** `treemap`에서 대조합니다. 청크 경계가 뒤섞였다면 [Vite manualChunks 벤더 분리 전략](/posts/vite-rollup-manual-chunks-vendor-splitting/)을 함께 점검합니다. 둘째, `pnpm preview`의 Network 탭에서 대상 라우트의 전체 JS 전송 합계를 확인합니다. 셋째, `sideEffects` 수정 후 CSS 누락이나 폴리필 미실행이 없는지 주요 화면을 점검합니다.

---

## 6. 분석 도구 선택 기준과 CI 번들 예산 게이트 자동화

상황에 맞는 도구를 구분해 써야 과도한 빌드 비용 없이 번들 비대화를 막을 수 있습니다.

| 도구 / 방식 | 주요 산출물 | 적합한 상황 | 한계 및 주의점 |
| :--- | :--- | :--- | :--- |
| **Vite 8 네이티브 리포터** (`buildReporterPlugin`) | 청크별 출력·Gzip 크기 및 500kB 경고 | 일상 로컬 빌드, 빠른 총량 점검 | 청크 내부 모듈별 기여도 추적 불가 |
| **`rollup-plugin-visualizer` (`treemap`)** | 인터랙티브 HTML 그래프 | 대형 청크 원인, CJS·중복 의존성 감사 | 자동 실패 판정 불가, 외부 공개 금지 |
| **`rollup-plugin-visualizer` (`raw-data`)** | 모듈별 바이트 JSON (`stats.json`) | 커밋 간 모듈 단위 증감 diff | 파일 크기가 커 보관 정책 필요 |
| **CI 번들 예산 스크립트 (`size-limit` / Node)** | 상한 초과 시 Exit Code 1 | PR 단계 JS Gzip 상한 강제 | 상세 원인은 시각화 도구와 병행 필요 |

**언제 과도한 튜닝을 피해야 하는가**도 분명합니다. 일반 `vite build`에 `visualizer`와 `sourcemap: true`를 기본 포함하면 빌드 지연과 소스맵 유출 위험이 커집니다. 원인 확인 없이 전역 `treeshake: { moduleSideEffects: false, propertyReadSideEffects: false }`를 켜면 CSS나 `getter`가 경고 없이 증발합니다. 총 Gzip이 20kB 미만인 소규모 앱에서 수백 바이트를 줄이려 배럴 구조를 해체하는 것도 실익이 낮습니다.

실무에서는 **CI에서 자동 예산 게이트를 돌리고, 실패한 PR에서만 시각화 리포트를 비공개 아티팩트로 생성**합니다. 아래는 Node.js 내장 `node:zlib`만으로 `dist/assets/*.js`의 Gzip 총합과 단일 청크 상한을 검사하는 스크립트입니다.

```javascript
// scripts/check-bundle-budget.mjs
import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';

const ASSETS_DIR = path.resolve('dist/assets');
const MAX_TOTAL_GZIP_KB = 180; // 프로젝트 JS Gzip 총합 상한
const MAX_CHUNK_GZIP_KB = 80;  // 단일 JS 청크 Gzip 상한

const jsFiles = fs
  .readdirSync(ASSETS_DIR)
  .filter((file) => file.endsWith('.js'));

let totalGzipBytes = 0;
let failed = false;

for (const file of jsFiles) {
  const buf = fs.readFileSync(path.join(ASSETS_DIR, file));
  const gzipBytes = zlib.gzipSync(buf, { level: 9 }).length;
  const gzipKb = +(gzipBytes / 1024).toFixed(2);
  totalGzipBytes += gzipBytes;

  console.log(`${file.padEnd(40)} raw=${(buf.length / 1024).toFixed(2)} kB  gzip=${gzipKb} kB`);

  if (gzipKb > MAX_CHUNK_GZIP_KB) {
    console.error(`FAIL: ${file} exceeds chunk budget (${gzipKb} kB > ${MAX_CHUNK_GZIP_KB} kB)`);
    failed = true;
  }
}

const totalGzipKb = +(totalGzipBytes / 1024).toFixed(2);
console.log(`Total JS gzip: ${totalGzipKb} kB (budget: ${MAX_TOTAL_GZIP_KB} kB)`);

if (totalGzipKb > MAX_TOTAL_GZIP_KB) {
  console.error(`FAIL: total JS gzip exceeds budget (${totalGzipKb} kB > ${MAX_TOTAL_GZIP_KB} kB)`);
  failed = true;
}

if (failed) process.exit(1);
```

```yaml
# .github/workflows/bundle-budget.yml
name: Bundle Budget Gate
on:
  pull_request:
    branches: [main]

jobs:
  audit:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: pnpm/action-setup@v4
      - uses: actions/setup-node@v4
        with:
          node-version: 22
          cache: pnpm
      - run: pnpm install --frozen-lockfile
      - run: pnpm build
      - name: Enforce gzip bundle budget
        run: node scripts/check-bundle-budget.mjs
      - name: Generate private visualizer report on failure
        if: failure()
        run: pnpm build:analyze
      - uses: actions/upload-artifact@v4
        if: failure()
        with:
          name: bundle-audit-report
          path: stats/bundle-report.html
          retention-days: 7
```

트리 쉐이킹으로 데드 코드를 걷어낸 뒤 남은 에셋의 전송 바이트를 더 줄이려면 [Vite Gzip·Brotli 사전 압축 파이프라인](/posts/vite-brotli-gzip-compression-plugin/)을 이어서 적용합니다.

---

## 7. 운영 함정과 실무 점검 체크리스트

로컬 빌드가 통과해도 프로덕션 배포 전에 네 가지 함정을 점검해야 합니다.

> **운영 환경에서 자주 발생하는 4가지 함정**
> 1. **`sideEffects: false`로 인한 CSS 증발**: 컴포넌트에서 `import './Button.css'`를 쓰는데 `"sideEffects": false`를 선언하면 스타일이 경고 없이 삭제됩니다. CSS/SCSS 패턴을 배열에 명시합니다.
> 2. **간접 의존성 중복 번들링**: 직접 `lodash-es`로 바꿔도 다른 패키지가 구형 `lodash`를 의존하면 두 버전이 남습니다. `pnpm why <package>`로 의존 트리를 확인합니다.
> 3. **소스맵·분석 HTML 노출**: 배포 환경에 `ANALYZE=true`가 남으면 `.js.map`과 `stats.html`이 퍼블리싱됩니다. 출력 경로를 `dist/` 밖으로 분리합니다.
> 4. **네이티브 경고 미출력 착시**: `reporter.ts` 구조상 `minify: false`, `build.lib`, SSR 빌드에서는 `warnLargeChunks`가 꺼집니다. 클라이언트 프로덕션 빌드 기준으로 예산을 검사합니다.
{: .prompt-warning }

새 패키지를 추가하거나 공용 컴포넌트를 리팩토링할 때 아래 다섯 항목을 점검합니다.

- [ ] **Parsed Size와 Gzip Size를 함께 비교했는가**: 동일 빌드 조건에서 출력 JS와 압축 전송 크기를 모두 확인합니다.
- [ ] **신규 의존성이 ESM(`"module"`/`"exports"`)과 `"sideEffects"`를 제공하는가**: CJS 전용 패키지라면 ESM 대안을 먼저 검토합니다.
- [ ] **제거된 모듈이 다른 청크로 이동하지 않았는가**: `treemap`과 `pnpm preview` Network 탭에서 라우트 총 JS 요청량을 대조합니다.
- [ ] **무거운 모듈을 공용 배럴(`index.ts`)에서 분리했는가**: 에디터·차트·캘린더는 서브패스 직접 임포트나 동적 `import()`를 사용합니다.
- [ ] **CI 예산 게이트와 비공개 아티팩트 격리가 동작하는가**: PR에서 Gzip 상한을 검증하고 `stats/` 리포트는 `dist/` 바깥에 둡니다.

### 참고 자료

{% linkpreview "https://vite.dev/config/build-options.html" %}

{% linkpreview "https://rolldown.rs/reference/InputOptions.treeshake" %}

{% linkpreview "https://github.com/btd/rollup-plugin-visualizer" %}
