---
title: "Vite build.lib 내부 동작과 React 컴포넌트 패키지 배포 설계"
description: "Vite 8(Rolldown) build.lib 소스를 기준으로 다중 엔트리·ESM/CJS 출력, external 외부화, .d.ts 전략, CSS 분리, package.json exports와 배포 검증을 정리합니다."
date: 2026-10-02 12:00:00 +0900
tags: [vite, typescript, build-tools, css]
alt_url: /en/posts/vite-library-mode-package-publishing/
mermaid: true
---

> 앱 빌드는 `index.html`을 진입점으로 의존성을 묶고 해시 청크를 만듭니다. 반면 npm 컴포넌트 패키지는 엔트리 시그니처 보존, `peerDependencies` 외부화, 조건부 `exports`, `.d.ts`와 CSS 추출 규칙이 필요합니다. 이 글은 `vitejs/vite` `v8.4.3`(`rolldown@~1.4.0`) 소스를 기준으로 `build.lib` 내부 동작과 배포 설계를 정리합니다.

> 내부 동작은 `vitejs/vite` `v8.4.3`(`rolldown@~1.4.0`)의 `packages/vite/src/node/build.ts`와 `packages/vite/src/node/plugins/css.ts` 기준입니다. Vite 8에서는 `build.rollupOptions`가 `build.rolldownOptions`로 전환되었고 기존 설정은 `setupRollupOptionCompat`으로 호환 매핑됩니다.
{: .prompt-info }

## 1. 앱 번들링과 라이브러리 번들링이 갈라지는 지점

일반 웹 앱 빌드는 브라우저가 바로 실행할 산출물을 목표로 합니다. `index.html`에서 출발해 JS·CSS·에셋을 `assets/[name]-[hash].js` 청크로 쪼개고, `node_modules`의 `react`와 유틸리티를 모두 인라인합니다. 브라우저가 HTML로 해시 경로를 받으므로 엔트리 `export`를 보존할 필요가 없고, CSS도 비동기 청크 단위로 나누는 편이 초기 로딩에 유리합니다.

반면 디자인 시스템이나 공통 패키지를 npm에 배포하면 소비자가 **다른 앱의 번들러와 TypeScript 컴파일러**로 바뀝니다. `import { Button } from '@namju/design-system'`이 안전하게 동작하려면 네 가지 계약이 맞아야 합니다.

1. `index.html` 대신 `src/index.ts` 같은 모듈을 진입점으로 삼고, 공개 `export`를 제거하지 않아야 합니다.
2. ESM(`import`)과 CJS(`require`) 소비자를 함께 지원한다면 `package.json` `"type"`과 맞는 확장자를 출력해야 합니다.
3. `react`·`react-dom`은 외부 참조로 남겨야 합니다. 번들에 React가 섞이면 소비자 앱과 인스턴스가 분리되어 `Invalid hook call` 에러나 Context 깨짐이 발생합니다.
4. JS 산출물과 맞물리는 `.d.ts` 선언 파일과 고정 경로의 CSS가 함께 배포되어야 합니다.

```mermaid
flowchart TD
    Entry["엔트리 해석 (build.lib.entry)"] --> Pres["시그니처 보존 (preserveEntrySignatures: strict)"]
    Pres --> Ext["외부화 필터 (rolldownOptions.external)"]
    Ext --> Out["포맷별 출력 (ES / CJS / UMD + CSS)"]
    Out --> Dts["타입 선언 및 exports (.d.ts + package.json)"]
```

Vite 8에서 `build.lib`를 켜면 네 가지 기본값이 바뀝니다. `cssCodeSplit`이 `false`로 전환되어 스타일이 단일 파일로 합쳐지고, `preserveEntrySignatures`가 `'strict'`로 고정됩니다. ES 출력은 Oxc 미니파이어의 `codegen`을 꺼 `/*#__PURE__*/` 주석을 유지하며, 에셋도 해시 없는 `[name].[ext]`로 출력됩니다.

## 2. Vite 8 build.lib 소스로 보는 엔트리·포맷·파일명 결정

`build.lib`를 선언하면 Vite 8은 `packages/vite/src/node/build.ts`의 `resolveRolldownOptions`와 `resolveBuildOutputs`에서 Rolldown 입력과 출력 배열을 조립합니다.

엔트리 해석(`build.ts` L611–627)은 문자열·배열·객체(`Record<string, string>`)를 모두 받습니다. `build.lib.entry`가 없으면 최상위 `input`을 폴백으로 쓰고, 둘 다 비어 있으면 에러를 던집니다. 이어 `resolveBuildOutputs`(L1060–1114)는 엔트리 수로 기본 포맷을 분기합니다.

- **단일 엔트리**: `formats` 생략 시 기본값은 `['es', 'umd']`입니다.
- **다중 엔트리**: 엔트리가 2개 이상이면 기본값이 `['es', 'cjs']`로 바뀝니다.
- **UMD/IIFE 가드레일**: 다중 엔트리에서 `'umd'`/`'iife'`를 쓰거나, 단일 엔트리에서 `build.lib.name`을 빼면 빌드가 중단됩니다.
- **출력 배열 우선순위**: `build.rolldownOptions.output`이 배열이면 `build.lib.formats` 무시 경고가 출력되며 각 `umd`/`iife` 항목에 `output.name`이 필요합니다.

확장자(`resolveOutputJsExtension`, L1016–1025)는 가장 가까운 `package.json`의 `"type"`으로 결정됩니다.

| `package.json` `"type"` | `format: 'es'` | `format: 'cjs'` | `format: 'umd'` |
| :--- | :--- | :--- | :--- |
| `"module"` | `.js` | `.cjs` | `${name}.umd.cjs` |
| 미지정 또는 `"commonjs"` | `.mjs` | `.js` | `${name}.umd.js` |

`resolveLibFilename`(L1027–1058)은 `fileName`이 함수면 반환값을, 문자열이면 베이스 이름으로 씁니다. 생략하면 단일 문자열 엔트리는 스코프를 뗀 `package.json` `name`, 다중 엔트리는 객체 키 `entryName`을 씁니다. L661–665는 `preserveEntrySignatures`를 라이브러리 모드에서 `'strict'`로 고정하고, L745–758·L809–821은 기본 미니파이어 `'oxc'`의 ES 출력에 `{ compress: true, mangle: true, codegen: false }`와 `comments.annotation: true`를 적용해 `/*#__PURE__*/` 힌트를 보존합니다.

다중 엔트리 디자인 시스템이라면 `entry`를 객체로 선언하고 `formats`를 `['es', 'cjs']`로 고정합니다.

```typescript
// vite.config.ts (Vite 8 + Rolldown 기준)
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import dts from 'vite-plugin-dts';
import { resolve } from 'node:path';
import pkg from './package.json' with { type: 'json' };

const externalPackages = [
  ...Object.keys(pkg.peerDependencies ?? {}),
  ...Object.keys(pkg.dependencies ?? {}),
];

// 'react' 지정 시 'react/jsx-runtime', 'react-dom/client' 서브패스까지 외부화
const externalMatchers = externalPackages.map(
  (name) => new RegExp(`^${name.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}(/.*)?$`),
);

export default defineConfig({
  plugins: [
    react(),
    dts({
      tsconfigPath: './tsconfig.build.json',
      outDir: 'dist',
      rollupTypes: false,
    }),
  ],
  build: {
    lib: {
      entry: {
        index: resolve(__dirname, 'src/index.ts'),
        button: resolve(__dirname, 'src/components/Button.tsx'),
        modal: resolve(__dirname, 'src/components/Modal.tsx'),
      },
      formats: ['es', 'cjs'],
      fileName: (format, entryName) =>
        `${entryName}.${format === 'es' ? 'js' : 'cjs'}`,
      cssFileName: 'style',
    },
    rolldownOptions: {
      external: externalMatchers,
    },
    sourcemap: true,
    emptyOutDir: true,
  },
});
```

CDN `<script>` 로딩처럼 UMD가 꼭 필요할 때만 단일 엔트리 + `name` + `output.globals`를 추가하고, 번들러·Node.js 대상이라면 `['es', 'cjs']`나 ESM 전용 `['es']`로 좁히는 편이 유지 비용이 적습니다.

## 3. build.rolldownOptions.external로 peerDependencies 번들 유입 차단

라이브러리 번들에서 가장 잦은 사고는 `peerDependencies`로 선언한 React가 `dist/`에 섞여 들어가는 문제입니다. `package.json`에 `"peerDependencies"`를 적어도 Vite나 Rolldown은 자동 외부화를 하지 않으므로 `build.rolldownOptions.external`에 명시해야 합니다.

자동 JSX 변환(`jsx: "react-jsx"`)에서는 `external: ['react', 'react-dom']`만 넣어도 허점이 생깁니다. 문자열 `external`은 정확히 일치하는 ID만 거르므로 `react/jsx-runtime`·`react-dom/client` 같은 서브패스가 번들에 유입됩니다. `^${pkg}(/.*)?$` 정규식을 `package.json`에서 생성해 넘기면 루트와 서브패스 누수를 함께 차단합니다. 반대로 미해석 임포트가 남으면 `build.ts`의 `onRollupLog`(L1140–1152)가 `UNRESOLVED_IMPORT`를 에러로 승격하고 `build.rolldownOptions.external` 추가를 안내합니다.

공개 API는 진입점에서 컴포넌트와 타입만 명시적으로 재수출해 소비자가 내부 폴더에 의존하지 않게 유지합니다.

```typescript
// src/components/Button.tsx
import type { ButtonHTMLAttributes, FC } from 'react';
import './Button.css';

export interface ButtonProps extends ButtonHTMLAttributes<HTMLButtonElement> {
  variant?: 'primary' | 'secondary' | 'danger';
  size?: 'sm' | 'md' | 'lg';
}

export const Button: FC<ButtonProps> = ({
  variant = 'primary',
  size = 'md',
  children,
  className = '',
  ...props
}) => {
  return (
    <button
      className={`nds-button nds-button--${variant} nds-button--${size} ${className}`.trim()}
      {...props}
    >
      {children}
    </button>
  );
};
```

```typescript
// src/index.ts
export { Button } from './components/Button';
export type { ButtonProps } from './components/Button';

export { Modal } from './components/Modal';
export type { ModalProps } from './components/Modal';

export { useModal } from './hooks/useModal';
```

`pnpm build` 실행 시 Rolldown이 포맷별 JS와 CSS를 출력하고 이어 `.d.ts` 선언 파일이 `dist/`에 배치됩니다.

![Vite 라이브러리 모드 빌드 산출물 및 d.ts 번들링 결과](/assets/images/2026-10-02/vite-library-mode-build-output.png)
_그림 1. 단일 엔트리 기준 Vite build.lib와 vite-plugin-dts 실행 시 출력되는 ESM/UMD 번들, CSS, 타입 선언 파일 목록(기존 예제 빌드 캡처)_

빌드 직후 `dist/index.js` 상단에 `import { jsx } from "react/jsx-runtime"` 같은 외부 참조가 남아 있는지와 파일 크기가 수 KB 수준인지 확인합니다. 버튼 하나가 수십 KB를 넘는다면 `react`나 `jsx-runtime`이 인라인되었을 가능성이 높습니다.

## 4. .d.ts 타입 선언 생성 전략과 도구 선택 기준

Vite와 Rolldown(Oxc)은 타입 문법만 제거하므로 `.d.ts` 생성 전략을 별도로 선택해야 합니다.

| 전략 | 동작 방식 | 장점 | 한계·주의점 | 권장 상황 |
| :--- | :--- | :--- | :--- | :--- |
| **`tsc --emitDeclarationOnly`** | Vite 빌드 후 공식 `tsc`로 `.d.ts` 방출 | TS 최신 스펙·프로젝트 레퍼런스 100% 일치 | 2단계 빌드(`vite build && tsc`), 단일 `.d.ts` 병합 미지원 | 모노레포 내부 패키지, 타입 정확도 최우선 |
| **`vite-plugin-dts`** | `closeBundle` 훅에서 TS Compiler API 실행 | `vite build` 1회 완료, `rollupTypes: true` 지원 | Vite 메이저 호환 지연, `rollupTypes: true` 시 제네릭 깨짐 빈번 | 단일 엔트리 공개 패키지 |
| **`tsdown` (Rolldown + `isolatedDeclarations`)** | Vite 없이 Rolldown·Oxc 고속 `.d.ts` 방출 | 매우 빠른 속도, `.d.ts`/`.d.cts` 자동 처리 | CSS·SVG·SFC 등 Vite 에셋 파이프라인 부재 | 순수 TS 유틸리티, SDK, Node CLI |

`tsc --emitDeclarationOnly` 방식은 테스트와 스토리북을 제외한 `tsconfig.build.json`을 분리합니다.

```json
// tsconfig.build.json
{
  "extends": "./tsconfig.json",
  "compilerOptions": {
    "noEmit": false,
    "declaration": true,
    "emitDeclarationOnly": true,
    "declarationMap": true,
    "outDir": "./dist",
    "rootDir": "./src"
  },
  "include": ["src"],
  "exclude": ["src/**/*.test.ts", "src/**/*.test.tsx", "src/**/*.stories.tsx"]
}
```

`declarationMap: true`는 모노레포에서 원본 `.tsx` 이동에 유용하지만, 공개 npm 배포에서 `src/`를 제외한다면 끄는 편이 깔끔합니다. **언제 Vite `build.lib`를 쓰지 말아야 하는가**도 구분해야 합니다. JSX·CSS Modules·SVG 변환이 필요한 UI 라이브러리에는 Vite가 적합하지만, 에셋 없는 순수 TS 유틸리티·SDK·Node CLI는 `tsc`나 `tsdown`이 단순하고 `.d.ts`/`.d.cts` 이중 선언 처리도 깔끔합니다. 다중 엔트리에서 `vite-plugin-dts`의 `rollupTypes: true`는 타입 재수출이 깨지기 쉬우므로 `rollupTypes: false`나 `tsc`를 권장합니다.

## 5. CSS 추출 규칙과 스타일 배포 전략

`build.ts` L458의 `cssCodeSplit: !raw.lib` 기본값 때문에 라이브러리 모드에서는 모든 컴포넌트 CSS가 단일 파일로 합쳐집니다. 파일명은 `packages/vite/src/node/plugins/css.ts`의 `resolveLibCssFilename`(L3841–3861)이 다음 순서로 결정합니다.

1. `build.lib.cssFileName`이 문자열이면 `${cssFileName}.css`
2. 아니면 `build.lib.fileName`이 문자열일 때 `${fileName}.css` (함수면 건너뜀)
3. 둘 다 아니면 `package.json`의 스코프 제외 `name`으로 `${pkgName}.css`

Vite 5와 달리 Vite 6~8은 기본 CSS 이름이 패키지명을 따릅니다. `cssFileName: 'style'`을 명시해 두면 패키지명이 바뀌어도 항상 `dist/style.css`로 고정됩니다.

| CSS 배포 전략 | 설정 | 장점 | 단점 및 운영 함정 |
| :--- | :--- | :--- | :--- |
| **단일 스타일시트 추출 (권장)** | 기본값(`cssCodeSplit: false`) + `cssFileName: 'style'` | 진입점 1회 임포트, SSR·CSP 호환 | 컴포넌트 1개만 써도 전체 CSS 로드 |
| **엔트리별 CSS 분할** | `build.cssCodeSplit: true` | 서브패스별 필요한 CSS만 선택 로드 | 소비자가 엔트리마다 CSS 별도 임포트 필요 |
| **JS 런타임 `<style>` 주입** | `vite-plugin-css-injected-by-js` | 별도 CSS `import` 생략 가능 | SSR 초기 렌더 FOUC, CSP(`style-src 'self'`) 차단 |

공통 UI 라이브러리는 단일 CSS 추출을 기본으로 두고 소비자가 진입점에서 한 번 임포트하게 안내합니다.

```typescript
// 소비자 프로젝트 진입점 (src/main.tsx)
import '@namju/design-system/style.css';
import { Button } from '@namju/design-system';
```

CSS 규모가 커져 엔트리별 분할이 필요하면 `build.cssCodeSplit: true`를 켜고 `exports`에 `"./button.css"`를 추가합니다. 참고로 `cssCodeSplit: false`에서는 `rolldownOptions.input`에 `.css` 파일을 직접 넣을 수 없습니다(`build.ts` L639–651 에러 발생).

## 6. package.json exports 맵과 트리 쉐이킹 설계

`dist/`가 정상 생성되어도 `package.json` 메타데이터가 어긋나면 소비자 환경에서 해석 실패·타입 누락·스타일 유실이 발생합니다.

```json
// package.json
{
  "name": "@namju/design-system",
  "version": "1.0.0",
  "description": "공통 React 디자인 시스템 컴포넌트 라이브러리",
  "type": "module",
  "main": "./dist/index.cjs",
  "module": "./dist/index.js",
  "types": "./dist/index.d.ts",
  "exports": {
    ".": {
      "import": {
        "types": "./dist/index.d.ts",
        "default": "./dist/index.js"
      },
      "require": {
        "types": "./dist/index.d.cts",
        "default": "./dist/index.cjs"
      }
    },
    "./button": {
      "import": {
        "types": "./dist/components/Button.d.ts",
        "default": "./dist/button.js"
      },
      "require": {
        "types": "./dist/components/Button.d.cts",
        "default": "./dist/button.cjs"
      }
    },
    "./style.css": "./dist/style.css"
  },
  "files": [
    "dist",
    "README.md",
    "LICENSE"
  ],
  "sideEffects": [
    "**/*.css"
  ],
  "peerDependencies": {
    "react": "^18.0.0 || ^19.0.0",
    "react-dom": "^18.0.0 || ^19.0.0"
  },
  "scripts": {
    "build": "vite build",
    "prepublishOnly": "pnpm build && npx publint"
  }
}
```

핵심 규칙은 네 가지입니다. 첫째, **`exports` 조건 순서와 이중 타입 분리**입니다. `"types"`는 항상 `"default"`·`"import"`·`"require"`보다 먼저 와야 하며, `"type": "module"`에서 ESM과 CJS를 함께 배포할 때는 `import`(`.d.ts`)와 `require`(`.d.cts`)에 타입을 각각 중첩해야 `Masquerading as ESM` 오류를 피합니다.

둘째, **`exports` 캡슐화**로 목록에 없는 내부 경로는 `ERR_PACKAGE_PATH_NOT_EXPORTED`로 차단되므로 `./style.css` 같은 공개 에셋을 명시합니다. 셋째, **`sideEffects: ["**/*.css"]`**로 CSS를 보호해야 소비자 번들러가 바인딩 없는 CSS 임포트를 삭제하지 않습니다. 실제 트리 쉐이킹 결과는 [Vite 번들 시각화 도구로 트리 쉐이킹 감사하기](/posts/vite-bundle-visualizer-tree-shaking-audit/) 절차로 확인할 수 있습니다. 넷째, **`files` 화이트리스트**로 `dist`·문서만 포함하고 구형 도구 호환용 `main`·`module`·`types`를 유지합니다.

## 7. npm pack과 자동 검증 도구로 배포 전 점검하기

`vite build` 통과만으로는 `exports` 오타나 `files` 누락을 잡지 못합니다. 배포 전 `npm pack --dry-run`과 정적 검증 도구를 함께 실행합니다.

```bash
# 1. 배포 타르볼 파일 목록·크기 사전 점검
npm pack --dry-run

# 2. package.json exports·타입 선언 정합성 자동 진단
npx publint
npx @arethetypeswrong/cli --pack .
```

![npm pack dry run 배포 타르볼 파일 무결성 검증](/assets/images/2026-10-02/npm-pack-dry-run-tarball-verify.png)
_그림 2. npm pack --dry-run으로 확인한 배포 대상 파일 목록과 패키지 용량(기존 예제 검증 캡처)_

`publint`는 `exports`·`main`·`types`와 `dist/`·`"type"` 정합성을 검사하고, `attw --pack .`는 `node10`·`node16 (CJS/ESM)`·`bundler` 모드에서 타입 해석을 점검합니다. 소비자 테스트 시 `npm link`는 `files` 누락을 가리고 중복 React 에러를 낼 수 있으므로, 모노레포는 [pnpm Workspaces와 Vite로 모노레포 구성하기](/posts/vite-pnpm-workspaces-monorepo-setup/)처럼 `workspace:*`를 쓰고 외부 배포 직전에는 `.tgz`를 깨끗한 앱에 설치해 검증합니다.

```bash
# 실제 배포 타르볼(.tgz) 생성 후 소비자 앱 설치 검증
npm pack
cd ../sandbox-consumer-app
pnpm add ../design-system/namju-design-system-1.0.0.tgz
pnpm exec tsc --noEmit && pnpm build
```

> **운영 함정 주의**: `prepublishOnly`에 `vite build`만 두고 `emptyOutDir: true`와 `publint`를 빠뜨리면 이전 브랜치의 `dist/` 잔여물이나 잘못된 `exports`가 그대로 npm에 배포됩니다. CI에서 클린 빌드와 정적 검증을 함께 실행해야 합니다.
{: .prompt-warning }

배포 전 다섯 가지를 점검합니다.

1. `dist/` JS 상단에 `react`·`react/jsx-runtime`이 인라인되지 않고 외부 참조로 남아 있는가?
2. `build.lib.cssFileName`으로 고정한 CSS 파일명이 `exports`와 `sideEffects: ["**/*.css"]`에 일치하는가?
3. `npx publint`와 `npx @arethetypeswrong/cli --pack .`에서 오류나 `Masquerading as ESM/CJS` 경고가 없는가?
4. `npm pack --dry-run` 목록에 `src/`·테스트·내부 설정 없이 `dist/`와 `.d.ts`만 담겼는가?
5. `.tgz`를 별도 소비자 앱에 설치했을 때 `tsc --noEmit`, 프로덕션 빌드, 스타일 렌더링이 통과하는가?

### 참고 자료

{% linkpreview "https://vite.dev/guide/build.html#library-mode" %}

{% linkpreview "https://nodejs.org/api/packages.html#conditional-exports" %}

{% linkpreview "https://publint.dev/" %}
