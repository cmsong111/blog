---
title: "pnpm Workspaces 모노레포에서 Vite 경계와 HMR 동작 원리"
description: "pnpm-workspace.yaml 환경에서 Vite 8의 searchForWorkspaceRoot, server.fs.allow, resolve.dedupe, optimizeDeps, cacheDir 격리 동작을 소스 기준으로 정리합니다."
date: 2026-10-07 12:00:00 +0900
tags: [vite, monorepo, build-tools, dev-server]
alt_url: /en/posts/vite-pnpm-workspaces-monorepo-setup/
mermaid: true
---

> 사용자 웹과 어드민 콘솔이 공통 UI 패키지를 공유하는 pnpm Workspaces 모노레포에서는 심볼릭 링크 격리와 Vite 개발 서버의 경계·모듈 해석·사전 번들링 규칙이 맞물려 `403 Restricted`, `Invalid hook call`, HMR 미반영, `504 Outdated Optimize Dep` 오류가 발생합니다. `vitejs/vite` `v8.4.3` 소스를 기준으로 `searchForWorkspaceRoot()`, `server.fs.allow`, `resolve.dedupe`, `optimizeDeps.exclude`, `cacheDir` 격리 동작을 정리합니다.

> 본 문서는 `vitejs/vite` `v8.4.3`(Rolldown 기반 사전 번들링·Environment API 적용) 소스와 `pnpm-workspace.yaml` 환경을 기준으로 작성되었습니다.
{: .prompt-info }

---

## 1. pnpm Workspaces와 Vite가 충돌하는 지점과 모노레포 구조

단일 저장소에서는 모든 소스가 Vite `root` 안에 있고 `node_modules`가 바로 옆에 놓입니다. 반면 여러 앱(`apps/client-web`, `apps/admin-web`)과 공유 패키지(`packages/shared-ui`, `packages/shared-utils`)를 함께 운영하는 pnpm Workspaces 모노레포에서는 이 전제가 깨집니다.

pnpm은 콘텐츠 주소 지정 저장소에서 패키지를 하드 링크해 `node_modules/.pnpm` 가상 스토어에 두고, 각 패키지의 `node_modules`에는 선언된 의존성만 심볼릭 링크로 노출합니다. 유령 의존성을 차단하고 디스크를 아끼지만, Vite 개발 서버는 앱 루트 바깥의 형제 디렉터리(`packages/shared-ui`)와 루트 가상 스토어를 넘나들며 모듈을 해석·서빙해야 합니다.

이 경계에서 반복되는 문제는 네 가지입니다. 앱 루트 바깥 파일 요청의 `403 Restricted` 차단, 공유 패키지와 앱의 `react` 중복 해석으로 인한 `Invalid hook call`, `packages/shared-ui` 수정 시 HMR 미반영 또는 내부 CJS 의존성 누락, 그리고 다중 프로세스의 캐시 충돌로 인한 `504 Outdated Optimize Dep` 루프입니다.

```mermaid
flowchart TD
    Root["pnpm-workspace.yaml (워크스페이스 루트)"]
    UI["packages/shared-ui (공통 UI)"]
    Utils["packages/shared-utils (공통 유틸)"]
    Client["apps/client-web (Vite 앱)"]
    Admin["apps/admin-web (Vite 앱)"]
    Root --> UI
    Root --> Utils
    UI -.->|"workspace:*"| Client
    UI -.->|"workspace:*"| Admin
    Utils -.->|"workspace:*"| Client
    Utils -.->|"workspace:*"| Admin
```

아래의 표준 모노레포 디렉터리와 루트 설정을 기준으로 Vite 내부 코드가 각 경계를 어떻게 처리하는지 차례대로 살펴보겠습니다.

```text
my-monorepo/
├── pnpm-workspace.yaml
├── package.json
├── tsconfig.base.json
├── packages/
│   └── shared-ui/
│       ├── package.json
│       ├── tsconfig.json
│       ├── vite.config.ts
│       └── src/
│           ├── index.ts
│           └── components/
└── apps/
    ├── client-web/
    │   ├── package.json
    │   ├── tsconfig.json
    │   ├── vite.config.ts
    │   └── src/
    └── admin-web/
        ├── package.json
        ├── tsconfig.json
        ├── vite.config.ts
        └── src/
```

```yaml
# pnpm-workspace.yaml
packages:
  - 'packages/*'
  - 'apps/*'
```

```json
// package.json (root)
{
  "name": "my-vite-monorepo",
  "version": "1.0.0",
  "private": true,
  "scripts": {
    "build": "pnpm -r run build",
    "dev:client": "pnpm --filter client-web dev",
    "dev:admin": "pnpm --filter admin-web dev",
    "lint": "pnpm -r run lint"
  },
  "devDependencies": {
    "prettier": "^3.3.3",
    "typescript": "^5.6.3"
  }
}
```

---

## 2. searchForWorkspaceRoot()와 server.fs.allow 보안 경계

Vite 개발 서버는 임의의 로컬 파일 노출을 막기 위해 `server.fs.strict`를 기본 `true`로 두고 `server.fs.allow` 바깥 요청을 HTTP `403`으로 차단합니다. 그런데 `apps/client-web`에서 별도 설정 없이도 형제 폴더 `packages/shared-ui`가 서빙되는 이유는 `packages/vite/src/node/server/searchRoot.ts`의 `searchForWorkspaceRoot()` 때문입니다.

```ts
// packages/vite/src/node/server/searchRoot.ts (vitejs/vite v8.4.3 발췌)
const ROOT_FILES = [
  'pnpm-workspace.yaml',
  'lerna.json',
]

export function searchForWorkspaceRoot(
  current: string,
  root: string = searchForPackageRoot(current),
): string {
  if (hasRootFile(current)) return current
  if (hasWorkspacePackageJSON(current)) return current
  if (hasWorkspaceDenoJSON(current)) return current

  const dir = dirname(current)
  if (!dir || dir === current) return root

  return searchForWorkspaceRoot(dir, root)
}
```

Vite는 앱 루트에서 상위로 올라가며 `pnpm-workspace.yaml`·`lerna.json`, `package.json`의 `workspaces`, `deno.json(c)`의 `workspace` 필드를 순서대로 찾고, 못 찾으면 가장 가까운 `package.json` 위치(`searchForPackageRoot`)로 폴백합니다.

이어서 `packages/vite/src/node/server/index.ts`의 `resolveServerOptions()`가 `workspaceRoot`를 `server.fs.allow`에 반영할 때 두 가지 동작에 주의해야 합니다.

첫째, `allow: raw?.fs?.allow ?? [workspaceRoot]` 분기입니다. `server.fs.allow`를 생략하면 `[workspaceRoot]`가 자동 적용되지만 **값을 하나라도 명시하면 `[workspaceRoot]`가 대체됩니다.** 외부 폴더를 추가하려고 `allow: ['../shared-assets']`만 적으면 모노레포 루트가 빠져 `packages/shared-ui` 요청이 `403`으로 막힙니다.

둘째, pnpm 글로벌 가상 스토어(GVS) 자동 허용입니다. `resolveServerOptions()`는 `workspaceRoot/node_modules/.modules.yaml`의 `virtualStoreDir`이 워크스페이스 바깥이면 `allowDirs`에 자동 추가하고, `CLIENT_DIR`도 필요 시 함께 추가합니다.

추가 경로가 필요하면 `searchForWorkspaceRoot(process.cwd())`를 반드시 포함하고 `server.fs.strict: true`를 유지합니다.

```ts
// apps/client-web/vite.config.ts (안전한 server.fs.allow 확장)
import { defineConfig, searchForWorkspaceRoot } from 'vite'

export default defineConfig({
  server: {
    fs: {
      strict: true,
      allow: [
        searchForWorkspaceRoot(process.cwd()),
        '../../../external-design-tokens',
      ],
    },
  },
})
```

---

## 3. resolve.dedupe와 심볼릭 링크가 React 싱글톤을 지키는 방식

모노레포에서 `packages/shared-ui` 컴포넌트를 `apps/client-web`에 붙였을 때 가장 치명적인 런타임 오류는 `Invalid hook call`입니다. React 훅 디스패처와 Context는 모듈 인스턴스의 참조 동일성에 의존하므로, 그래프 안에 `react`가 두 번 로드되면 훅 호출과 Context 전달이 깨집니다.

`packages/vite/src/node/plugins/resolve.ts`의 `tryNodeResolve()`를 보면 원인이 명확합니다.

```ts
// packages/vite/src/node/plugins/resolve.ts (vitejs/vite v8.4.3 발췌)
const deepMatch = deepImportRE.exec(id)
const pkgId = deepMatch ? deepMatch[1] || deepMatch[2] : cleanUrl(id)

let basedir: string
if (dedupe.includes(pkgId)) {
  basedir = root
} else if (
  importer &&
  path.isAbsolute(importer) &&
  (importer.endsWith('*') || fs.existsSync(cleanUrl(importer)))
) {
  basedir = path.dirname(importer)
} else {
  basedir = root
}

const pkg =
  selfPkg ||
  resolvePackageData(pkgId, basedir, preserveSymlinks, packageCache)
```

`resolve.dedupe`가 비어 있으면 `packages/shared-ui/src/components/Button.tsx`가 `'react'`를 import할 때 `basedir`이 공유 패키지 디렉터리가 되어 앱과 다른 `react` 인스턴스가 로드될 수 있습니다.

반면 `resolve.dedupe: ['react', 'react-dom']`을 지정하면 `dedupe.includes(pkgId)`가 참이 되어 **`basedir`을 무조건 앱 `root`로 고정**합니다. `deepImportRE`가 서브경로를 먼저 떼어내므로 `'react/jsx-runtime'`과 `'react-dom/client'`도 함께 단일화됩니다.

여기에 `resolve.preserveSymlinks`(기본 `false`, `config.ts`)가 맞물려 `getRealPath()`가 심볼릭 링크를 실제 경로(`packages/shared-ui/src/index.ts`)로 풀어냅니다.

| 설정 조합 | 실제 해석 경로 | React 중복 위험 | HMR·감시 영향 | 권장 |
| :--- | :--- | :--- | :--- | :--- |
| `preserveSymlinks: false` + `dedupe` | `packages/shared-ui/src/...` | 앱 루트로 단일화 | 즉시 HMR 동작 | **권장** |
| `preserveSymlinks: false` (`dedupe` 없음) | `packages/shared-ui/src/...` | 공유 패키지 `react` 중복 위험 | 훅·Context 깨짐 위험 | 비권장 |
| `preserveSymlinks: true` | `apps/.../node_modules/@namju/shared-ui/...` | 앱 기준 탐색 | 사전 번들링·감시 제외 | 금지 |

공유 패키지는 `react`·`react-dom`을 `peerDependencies`로만 선언하고, 소비 앱은 `resolve.dedupe`에 React와 Context 싱글톤 라이브러리(`react-router`, `@tanstack/react-query` 등)를 함께 등록합니다.

---

## 4. optimizeDeps.exclude와 내부 패키지 실시간 HMR 전략

공유 패키지 수정이 재빌드 없이 브라우저에 즉시 반영되려면 `packages/vite/src/node/optimizer/scan.ts`와 `optimizer/index.ts`가 링크된 패키지를 어떻게 분류하는지 알아야 합니다. 사전 번들링과 캐시 해시 전반은 [Vite 의존성 사전 번들링과 캐시 무효화 동작 원리](/posts/vite-esbuild-pre-bundling-cache/)에서 이어집니다.

Vite 8(`v8.4.3`)은 Rolldown(`optimizeDeps.rolldownOptions`)으로 의존성을 사전 번들링합니다. 서버 기동 시 `scan.ts`가 bare import를 만나면 다음 분기를 탑니다.

```ts
// packages/vite/src/node/optimizer/scan.ts (vitejs/vite v8.4.3 발췌)
if (moduleListContains(exclude, id)) {
  return externalUnlessEntry({ path: id })
}
// ...
const resolved = await resolve(id, importer)
if (resolved) {
  if (isInNodeModules(resolved) || include?.includes(id)) {
    if (isOptimizable(resolved, optimizeDepsOptions)) {
      depImports[id] = resolved
    }
    return externalUnlessEntry({ path: id })
  } else if (isScannable(resolved, optimizeDepsOptions.extensions)) {
    // linked package, keep crawling
    return path.resolve(resolved)
  }
}
```

핵심은 `isInNodeModules(resolved)`입니다. `preserveSymlinks: false`인 pnpm 워크스페이스에서 `@namju/shared-ui`는 `packages/shared-ui/src/index.ts`로 풀려 `isInNodeModules`가 `false`가 됩니다. 즉 **ESM/TS 소스로 연결된 워크스페이스 패키지는 `optimizeDeps.exclude` 없이도 사전 번들링되지 않고 내부까지 크롤링(`keep crawling`)됩니다.**

오히려 일반 심볼릭 링크 패키지를 `optimizeDeps.exclude`에 넣으면 첫 줄에서 크롤링이 멈춰 내부 서드파티 CJS 의존성이 초기 스캔에서 빠집니다. `optimizeDeps.exclude`는 `preserveSymlinks: true` 등으로 `isInNodeModules`가 `true`일 때만 쓰고, 필요 시 `optimizeDeps.include: ['@namju/shared-ui > legacy-cjs-lib']`로 하위 CJS 의존성을 보완합니다.

한편 `optimizer/index.ts`는 `lockfileFormats`에서 `node_modules/.pnpm/lock.yaml`을, `getConfigHash()`에서 `root`·`resolve`·`optimizeDeps`·`plugins`를 해싱합니다. CJS `dist`만 노출하면 `optimizeDeps.include`가 필요해 매번 재빌드해야 합니다.

| 진입점 전략 | `package.json` 설정 | HMR | 외부 배포 | 주의사항 |
| :--- | :--- | :--- | :--- | :--- |
| **소스 직결** | `exports["."].import: "./src/index.ts"` | 즉시 | 부적합 | 소비 앱이 TS/JSX 변환 |
| **조건부 `exports`** | `"source": "./src/index.ts"` + `"import": "./dist/index.js"` | 개발 즉시 | **적합** | `conditions`·`customConditions` 동기화 |
| **`dist` + watch** | `exports["."].import: "./dist/index.js"` + watch | 지연 | 적합 | CJS면 `optimizeDeps.include` 필요 |

```json
// packages/shared-ui/package.json
{
  "name": "@namju/shared-ui",
  "version": "1.0.0",
  "private": true,
  "type": "module",
  "main": "./dist/index.js",
  "types": "./dist/index.d.ts",
  "exports": {
    ".": {
      "source": "./src/index.ts",
      "types": "./dist/index.d.ts",
      "import": "./dist/index.js"
    }
  },
  "scripts": {
    "build": "vite build",
    "lint": "eslint src"
  },
  "peerDependencies": {
    "react": "^19.0.0",
    "react-dom": "^19.0.0"
  },
  "devDependencies": {
    "@types/react": "^19.0.0",
    "@types/react-dom": "^19.0.0",
    "@vitejs/plugin-react": "^5.0.0",
    "typescript": "^5.8.0",
    "vite": "^8.4.3"
  }
}
```

단, 패키지가 WASM 컴파일이나 전용 매크로 전처리처럼 특수 빌드 파이프라인에 강하게 의존한다면 소스 직결을 쓰지 말아야 합니다. 모든 소비 앱에 해당 플러그인을 중복 강제해 결합도가 높아지기 때문입니다.

---

## 5. cacheDir 자동 해석과 다중 앱 캐시 격리 전략

여러 앱 개발 서버를 동시에 띄우거나 Storybook·Vitest를 병행할 때 `504 Outdated Optimize Dep`가 반복된다면 `packages/vite/src/node/config.ts`의 `cacheDir` 결정 로직을 확인해야 합니다.

```ts
// packages/vite/src/node/config.ts (vitejs/vite v8.4.3 발췌)
const pkgDir = findNearestPackageData(resolvedRoot, packageCache)?.dir
let cacheDir: string
if (config.cacheDir) {
  cacheDir = path.resolve(resolvedRoot, config.cacheDir)
} else if (pkgDir) {
  cacheDir = path.join(pkgDir, `node_modules/.vite`)
} else {
  const nodeModulesDir = path.join(resolvedRoot, 'node_modules')
  cacheDir = fs.existsSync(nodeModulesDir)
    ? path.join(nodeModulesDir, `.vite`)
    : path.join(resolvedRoot, `.vite`)
}
cacheDir = normalizePath(cacheDir)
```

`config.cacheDir`가 없으면 `resolvedRoot`에서 가장 가까운 `package.json` 위치(`pkgDir`) 아래 `node_modules/.vite`를 씁니다. 앱마다 `package.json`이 있으면 분리되지만 아래 세 경우 충돌합니다.

1. **루트 `package.json` 공유**: 다중 Vite 설정이 개별 `package.json` 없이 루트를 공유하면 `<root>/node_modules/.vite`의 `_metadata.json`을 동시에 덮어씁니다.
2. **동일 앱 다중 도구 병행**: Vite dev, Storybook, Vitest가 같은 `pkgDir`에서 다른 `getConfigHash()`로 캐시를 번갈아 무효화합니다.
3. **CI 중앙 캐싱**: 앱마다 캐시가 흩어져 단일 CI 캐시 키로 관리하기 어렵습니다.

앱 이름과 모드별로 `cacheDir`을 분리하면 충돌을 막고 루트 `node_modules/.vite` 한 경로로 캐시를 관리할 수 있습니다.

```ts
// apps/client-web/vite.config.ts (앱별 cacheDir 격리)
import path from 'node:path'
import { defineConfig } from 'vite'

export default defineConfig(({ mode }) => ({
  cacheDir: path.resolve(__dirname, `../../node_modules/.vite/client-web-${mode}`),
}))
```

---

## 6. 위상 정렬 재귀 빌드와 실시간 HMR 검증

앞선 네 가지 경계 설정을 통합한 `apps/client-web` 구성입니다. `package.json`에 `workspace:*`를 선언해 로컬 패키지가 npm 레지스트리로 잘못 해석되는 사고를 막습니다.

```json
// apps/client-web/package.json
{
  "name": "client-web",
  "version": "1.0.0",
  "private": true,
  "type": "module",
  "scripts": {
    "dev": "vite",
    "build": "vite build",
    "preview": "vite preview"
  },
  "dependencies": {
    "@namju/shared-ui": "workspace:*",
    "react": "^19.0.0",
    "react-dom": "^19.0.0"
  },
  "devDependencies": {
    "@types/react": "^19.0.0",
    "@types/react-dom": "^19.0.0",
    "@vitejs/plugin-react": "^5.0.0",
    "typescript": "^5.8.0",
    "vite": "^8.4.3"
  }
}
```

`vite.config.ts`에서는 `searchForWorkspaceRoot()`, `resolve.dedupe`, 개발 서버 전용 `'source'` 조건, `cacheDir` 격리를 조합합니다. 파일 수정 이후 모듈 그래프 전파 과정은 [Vite HMR 내부 동작 원리와 커스텀 API 활용](/posts/vite-hmr-internals-and-custom-api/)을 참고할 수 있습니다.

```ts
// apps/client-web/vite.config.ts
import path from 'node:path'
import { defineConfig, searchForWorkspaceRoot } from 'vite'
import react from '@vitejs/plugin-react'

export default defineConfig(({ command, mode }) => ({
  plugins: [react()],
  cacheDir: path.resolve(__dirname, `../../node_modules/.vite/client-web-${mode}`),
  resolve: {
    // 1. 공유 패키지 내부의 react/react-dom도 앱 루트 기준으로 단일화
    dedupe: ['react', 'react-dom'],
    // 2. 개발 서버에서만 shared-ui의 "source" 조건(./src/index.ts) 우선 해석
    conditions: command === 'serve' ? ['source', 'module', 'browser', 'development'] : undefined,
    alias: {
      '@': path.resolve(__dirname, './src'),
    },
  },
  server: {
    port: 5173,
    fs: {
      strict: true,
      allow: [searchForWorkspaceRoot(process.cwd())],
    },
  },
}))
```

먼저 루트에서 `pnpm -r run build`를 실행해 의존성 DAG 기반 위상 정렬 빌드를 검증합니다.

```bash
# 워크스페이스 의존성 순서대로 전체 패키지 재귀 빌드
pnpm -r run build
```

![pnpm Workspaces 모노레포 위상 정렬 재귀 빌드 로그](/assets/images/2026-10-07/pnpm-workspace-recursive-build.png)
_그림 1. `pnpm -r run build` 실행 시 `@namju/shared-ui`가 먼저 빌드된 뒤 `apps/admin-web`과 `apps/client-web`이 순서대로 빌드되는 로그_

최하위 의존성 `packages/shared-ui`가 먼저 타입과 산출물을 생성한 뒤 두 앱이 오류 없이 빌드됩니다. 이어서 개발 서버를 띄우고 `packages/shared-ui/src/components/Button.tsx`와 `theme/tokens.ts`를 수정해 실시간 HMR을 확인합니다.

```bash
# 클라이언트 웹 개발 서버 기동
pnpm --filter client-web dev
```

![모노레포 심볼릭 링크 실시간 HMR 감지 로그](/assets/images/2026-10-07/pnpm-monorepo-symlink-hmr-test.png)
_그림 2. `packages/shared-ui` 수정 시 `apps/client-web` Vite 개발 서버가 변경을 감지하고 즉시 HMR을 전파하는 화면_

TypeScript 증분 타입 검사를 위해 `tsconfig.json`에 `composite: true`와 `references`를 두고, `"source"` 조건을 쓴다면 `customConditions`를 맞춥니다.

```json
// apps/client-web/tsconfig.json
{
  "extends": "../../tsconfig.base.json",
  "compilerOptions": {
    "composite": true,
    "customConditions": ["source"]
  },
  "references": [
    { "path": "../../packages/shared-ui" }
  ]
}
```

컨테이너 배포 시 정적 SPA는 `apps/client-web/dist`만 복사하고, 런타임 `node_modules`가 필요한 SSR 서버는 `pnpm --filter client-web deploy --prod /out/app`으로 심볼릭 링크 없는 독립 배포 디렉터리를 추출합니다.

---

## 7. 실무 운영 함정과 모노레포 점검 체크리스트

운영 환경이나 신규 온보딩 시점에 자주 터지는 함정과 도입 한계를 정리합니다.

> 주의: `server.fs.allow` 수정 시 `searchForWorkspaceRoot(process.cwd())`를 빠뜨리면 `[workspaceRoot]`가 덮어씌워집니다. 심볼릭 링크된 `workspace:*` 패키지를 `optimizeDeps.exclude`에 넣으면 `scan.ts`가 내부 크롤링을 중단해 숨겨진 CJS 의존성이 초기 번들링에서 빠집니다.
{: .prompt-warning }

첫째, `preserveSymlinks: false`인 pnpm 환경에서는 실제 경로가 `packages/shared-ui`이므로 `server.watch.ignored`에 부정 패턴을 넣을 필요가 없습니다. 둘째, **배포 주기와 메이저 스택(예: React 18·19)이 다른 팀을 억지로 한 모노레포에 묶지 말아야 합니다.** 피어 충돌과 회귀 비용이 공유 이점을 넘으면 독립 저장소가 낫습니다. 셋째, `resolve.conditions`를 직접 지정할 때 기본 클라이언트 조건(`'module'`, `'browser'`, `'development'`)을 빼먹지 말고 프로덕션 빌드를 별도 검증합니다.

새 Vite 앱 추가 시 아래 다섯 항목을 점검합니다.

- **경계**: `server.fs.allow`에 `searchForWorkspaceRoot(process.cwd())` 포함 및 `strict: true` 유지
- **싱글톤**: 공유 패키지는 `peerDependencies`, 소비 앱은 `resolve.dedupe` 등록
- **스캔·HMR**: ESM 소스(또는 `"source"` 조건부 `exports`) 연결 및 불필요한 `optimizeDeps.exclude` 제거
- **캐시 격리**: 루트 `package.json` 공유 앱이나 다중 도구 병행 앱에 개별 `cacheDir` 지정
- **클린 빌드**: 캐시·`dist` 없는 클린 체크아웃에서 `pnpm -r run build` 위상 순서 통과 확인

### 참고 자료

{% linkpreview "https://vite.dev/config/server-options.html#server-fs-allow" %}

{% linkpreview "https://vite.dev/config/shared-options.html#resolve-dedupe" %}

{% linkpreview "https://vite.dev/guide/dep-pre-bundling.html#monorepos-and-linked-dependencies" %}

{% linkpreview "https://pnpm.io/workspaces" %}
