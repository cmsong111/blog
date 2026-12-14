---
title: "Vite 가상 모듈 내부 구조와 Environment API 기반 플러그인 설계"
description: "Vite 8.4.3 소스의 /@id/__x00__ 변환, Rolldown 훅 filter, this.environment 격리, moduleGraph 무효화와 타입 안전 가상 모듈 플러그인 설계를 정리합니다."
date: 2026-09-23 12:00:00 +0900
tags: [vite, vite-plugin, build-tools, typescript, dev-server]
alt_url: /en/posts/vite-plugin-virtual-modules-in-depth/
mermaid: true
---

> 빌드 시점의 Git 커밋 해시나 환경별 설정을 디스크 임시 파일로 주입하면 저장소 오염과 불필요한 파일 감시 루프가 생깁니다. `vitejs/vite` `v8.4.3` 소스를 기준으로 `\0` 가상 모듈의 `/@id/__x00__` 변환, Vite 8 Rolldown 훅 `filter`, `this.environment` 격리, `moduleGraph.invalidateModule()`과 `.d.ts` 자동 생성 패턴을 정리합니다.

> 본 문서는 `vitejs/vite` `v8.4.3`(`rolldown: ~1.4.0`) 저장소의 `packages/vite/src/` 소스를 직접 확인해 작성했습니다.
{: .prompt-info }

---

## 1. 임시 파일 생성의 한계와 가상 모듈 선택 기준

배포 시점의 Git 커밋 SHA, 브랜치, 빌드 시각, 기능 플래그를 런타임 UI나 Sentry 같은 에러 추적 도구에 전달하는 요구는 흔합니다. 기존에는 번들러 실행 직전 디스크에 임시 JSON이나 TS 파일을 쓰는 방식이 자주 쓰였습니다.

```bash
# 빌드 직전 디스크에 임시 메타데이터 파일을 쓰는 방식
git rev-parse --short HEAD > src/generated-build-info.json
```

이 방식은 팀 CI/CD와 개발 서버에서 세 가지 문제를 만듭니다. `.gitignore` 규칙이 어긋나면 머신별 산출물이 커밋에 섞이고, 읽기 전용 볼륨을 마운트한 Docker 빌드에서는 소스 디렉터리 쓰기가 실패합니다. 개발 서버 실행 중 파일 생성 스크립트가 돌면 파일 감시자(chokidar)가 이를 소스 수정으로 인식해 불필요한 HMR이나 무한 재빌드를 유발하기도 합니다.

Vite는 Rollup의 **가상 모듈(Virtual Module)** 패턴으로 디스크에 파일을 남기지 않고 ES 모듈을 인메모리로 합성합니다. 다만 모든 주입에 가상 모듈이 최선은 아닙니다.

| 기준 | 디스크 임시 파일 | `define` 정적 치환 | 가상 모듈 (`virtual:`) |
| :--- | :--- | :--- | :--- |
| 파일시스템 쓰기 | 필요 (`.gitignore` 관리) | 불필요 | 불필요 (인메모리 합성) |
| 트리 쉐이킹 | 일반 모듈과 동일 | 단순 상수 치환 위주 | 개별 `export const` DCE 가능 |
| 동적·환경별 분기 | 사전 스크립트 복잡도 증가 | 불가 (전역 상수 고정) | `resolveId`/`load` 온디맨드 분기 |
| 개발 중 HMR 갱신 | 파일 덮어쓰기로 간접 트리거 | 서버 재시작 필요 | `moduleGraph.invalidateModule()` 제어 |
| TypeScript 타입 | 파일 자체가 타입 소스 | `vite-env.d.ts` 전역 선언 | `declare module` 또는 `.d.ts` 자동 생성 |

**가상 모듈을 쓰지 말아야 하는 경우**도 분명합니다. `__APP_VERSION__` 같은 스칼라 상수 1~2개라면 `define`이나 `import.meta.env.VITE_*`가 훨씬 단순합니다. 이미 버전 관리되는 정적 JSON 파일이라면 일반 import가 IDE 점프와 리팩터링에 유리합니다. 빌드·실행 환경에 따라 내용이 바뀌거나 파일시스템에 없는 레지스트리·메타데이터를 ES 모듈 그래프에 직접 편입할 때 가상 모듈을 선택합니다.

---

## 2. `\0` 널 바이트 규약과 `/@id/__x00__` URL 변환 흐름

가상 모듈은 앱 코드에서 `virtual:build-meta`로 import하고, 플러그인 내부에서는 ASCII 널 바이트(`\0`)를 붙인 `\0virtual:build-meta`로 처리합니다. `packages/vite/src/` 소스를 따라가면 각 계층의 역할이 명확히 보입니다.

```mermaid
flowchart TD
    A["앱 코드: import 'virtual:build-meta'"] --> B["resolveId 훅: '\\0virtual:build-meta' 반환"]
    B --> C["moduleUrl: '\\0...' 원본 ID 유지 (Graph/HMR)"]
    C --> D["wrapId(): '/@id/__x00__virtual:build-meta' 변환"]
    D --> E["브라우저 요청 후 unwrapId() 복원 → load 훅 실행"]
```

먼저 `packages/vite/src/node/plugins/resolve.ts`의 기본 리졸버는 `resolveId` 필터에서 가상 모듈 접두사를 명시적으로 제외합니다.

```typescript
// packages/vite/src/node/plugins/resolve.ts (vitejs/vite v8.4.3 발췌)
resolveId: {
  filter: {
    id: {
      exclude: [
        /^\0/,
        /^virtual:/,
        // When injected directly in html/client code
        /^\/virtual:/,
        /^__vite-/,
      ],
    },
  },
  async handler(id, importer, resolveOpts) {
    // ...
  },
}
```

이 필터 덕분에 `virtual:`과 `\0` ID는 디스크 탐색(`fs.existsSync`, `node_modules`)에서 바로 빠집니다. 이어 `packages/vite/src/node/server/pluginContainer.ts`의 `EnvironmentPluginContainer.resolveId()`도 `\0`으로 시작하는 ID는 경로 정규화를 건너뜁니다.

```typescript
// packages/vite/src/node/server/pluginContainer.ts (vitejs/vite v8.4.3 발췌)
if (id) {
  partial.id = isExternalUrl(id) || id[0] === '\0' ? id : normalizePath(id)
  return partial as PartialResolvedId
}
```

일반 경로는 `normalizePath(id)`를 거치지만 `id[0] === '\0'`은 원문 그대로 보존되어 다른 플러그인이 디스크 파일로 오인하지 않습니다.

반면 브라우저는 URL에 `\0`이나 `virtual:` bare specifier를 그대로 쓸 수 없습니다. Vite는 `shared/constants.ts`, `shared/utils.ts`, `node/server/moduleUrl.ts`에서 왕복 변환을 수행합니다.

```typescript
// packages/vite/src/shared/constants.ts & shared/utils.ts (vitejs/vite v8.4.3 발췌)
export const VALID_ID_PREFIX = `/@id/`
export const NULL_BYTE_PLACEHOLDER = `__x00__`

export function wrapId(id: string): string {
  return id.startsWith(VALID_ID_PREFIX)
    ? id
    : VALID_ID_PREFIX + id.replace('\0', NULL_BYTE_PLACEHOLDER)
}

export function unwrapId(id: string): string {
  return id.startsWith(VALID_ID_PREFIX)
    ? id.slice(VALID_ID_PREFIX.length).replace(NULL_BYTE_PLACEHOLDER, '\0')
    : id
}

export function moduleUrlToBrowserUrl(moduleUrl: string, base: string): string {
  const browserUrl =
    moduleUrl[0] !== '.' && moduleUrl[0] !== '/' ? wrapId(moduleUrl) : moduleUrl
  return base ? joinUrlSegments(base, browserUrl) : browserUrl
}
```

처리 순서는 네 단계입니다.
1. `resolvedIdToModuleUrl()`(`moduleUrl.ts`)은 가상 ID를 언래핑된 `\0virtual:build-meta` 그대로 반환해 모듈 그래프와 HMR 식별자를 일관되게 유지합니다.
2. 브라우저 URL 생성 시 `moduleUrlToBrowserUrl()`이 `.`이나 `/`로 시작하지 않는 ID에 `wrapId()`를 적용해 `/@id/__x00__virtual:build-meta`로 바꿉니다.
3. 브라우저가 해당 URL을 요청하면 `browserUrlToModuleUrl()`이 `stripBase()`와 `unwrapId()`로 `\0virtual:build-meta`를 복원합니다.
4. 복원된 ID가 `EnvironmentPluginContainer.load()`로 넘어가 플러그인의 `load` 훅이 실행됩니다.

프로덕션 빌드에서는 이 HTTP 왕복 없이 Rolldown 내부 파이프라인이 `\0virtual:build-meta`를 곧바로 `load`로 전달합니다.

---

## 3. Vite 8 Rolldown 훅 `filter`와 가상 모듈 성능 최적화

Vite 8(`v8.4.3`)은 프로덕션 번들러로 Rust 기반 Rolldown(`~1.4.0`)을 사용합니다. 기존 Rollup 플러그인처럼 `resolveId(id)` 본문 안에서 `if (id !== virtualId) return null`로 분기하면, Rolldown이 모듈 그래프를 순회할 때 **모든 모듈 ID마다 Rust ↔ JavaScript 브리지 호출**이 발생합니다. 가상 모듈 하나 때문에 수천 번의 직렬화 비용이 생기는 구조입니다.

Vite 8 개발 서버(`EnvironmentPluginContainer`)도 같은 객체 훅 `filter`를 지원합니다. `pluginContainer.ts`는 핸들러를 호출하기 전에 캐시된 필터로 먼저 걸러냅니다.

```typescript
// packages/vite/src/node/server/pluginContainer.ts (vitejs/vite v8.4.3 발췌)
for (const plugin of this.getSortedPlugins('resolveId')) {
  // ...
  const filter = getCachedFilterForPlugin(plugin, 'resolveId')
  if (filter && !filter(rawId)) continue

  const handler = getPluginHookHandler(plugin, 'resolveId')
  const result = await this.handleHookPromise(
    handler.call(ctx, rawId, importer, normalizedOptions),
  )
  if (!result) continue
  // resolveId() is hookFirst - first non-null result is returned.
  break
}
```

`load` 훅도 `getCachedFilterForPlugin(plugin, 'load')`로 동일하게 필터링됩니다. 따라서 Vite 8 가상 모듈은 `{ filter, handler }` 형태로 선언하는 것이 기본입니다.

```typescript
const VIRTUAL_ID = 'virtual:build-meta'
const RESOLVED_ID = `\0${VIRTUAL_ID}`

resolveId: {
  filter: { id: /^virtual:build-meta$/ },
  handler(id) {
    if (id === VIRTUAL_ID) return RESOLVED_ID
  },
},
load: {
  filter: { id: /^\0virtual:build-meta$/ },
  handler(id) {
    if (id === RESOLVED_ID) {
      return `export const version = "1.0.0";`
    }
  },
}
```

필터 작성 시 두 가지를 지킵니다.
- **정규식 앵커 고정**: `/virtual:build-meta/`처럼 앵커가 없으면 `virtual:build-meta-extra`까지 통과합니다. 고정 ID는 `^...$`로 묶고, 쿼리형 모듈은 `/^virtual:icon(?:\?|$)/`처럼 경계를 명시합니다.
- **핸들러 내부 가드 유지**: 구형 Rollup 도구에서도 재사용할 플러그인이라면 `handler` 안의 `if (id === VIRTUAL_ID)` 체크를 남겨 논리적 안전망을 유지합니다.

또한 `resolveId`는 `hookFirst` 전략으로 첫 번째 비어 있지 않은 반환값에서 루프를 종료합니다. `enforce: 'pre'`로 순서를 다투기보다 `virtual:<scope>/<name>`처럼 스코프 네임스페이스로 충돌 자체를 피하는 편이 안전합니다.

---

## 4. `this.environment` 기반 클라이언트·서버 가상 모듈 격리

SSR, 엣지 런타임, prerender가 함께 동작하는 프로젝트에서는 `options?.ssr` 불리언만으로 가상 모듈 경계를 나누기 어렵습니다. 실제로 `pluginContainer.ts`에는 `removePluginHookSsrArgument` 미래 폐기 플래그가 이미 들어가 있습니다.

```typescript
// packages/vite/src/node/server/pluginContainer.ts (vitejs/vite v8.4.3 발췌)
if (
  isFutureDeprecationEnabled(
    topLevelConfig,
    'removePluginHookSsrArgument',
  )
) {
  Object.defineProperty(normalizedOptions, 'ssr', {
    get() {
      warnFutureDeprecation(
        topLevelConfig,
        'removePluginHookSsrArgument',
        `Used in plugin "${plugin.name}".`,
      )
      return ssrTemp
    },
    // ...
  })
}
```

Vite 8 Environment API에서는 모든 훅 컨텍스트에 `this.environment`가 주입됩니다. `this.environment.name`(`'client'`, `'ssr'`, `'edge'` 등)과 `this.environment.config.consumer`(`'client' | 'server'`)를 기준으로 두 가지 격리 패턴을 구현할 수 있습니다.

1. **소비 주체별 필드 분기**: 브라우저 번들에는 커밋 해시와 빌드 시각만 담고, `this.environment.config.consumer === 'server'`일 때만 Node 버전이나 환경 이름 같은 진단 필드를 추가합니다.
2. **서버 전용 모듈의 클라이언트 차단**: 서버 전용 가상 모듈을 클라이언트 코드가 import하면 `this.error()`로 빌드·개발 단계에서 즉시 중단합니다.

```typescript
load: {
  filter: { id: /^\0virtual:server-config$/ },
  handler() {
    if (this.environment.config.consumer === 'client') {
      this.error(
        `[vite-plugin-server-config] "virtual:server-config" cannot be imported in the "${this.environment.name}" client environment.`,
      )
    }
    return `export const internalEndpoint = ${JSON.stringify(process.env.INTERNAL_API_URL ?? '')};`
  },
}
```

`this.environment.name === 'ssr'`처럼 이름에 고정하기보다 `consumer === 'client'`를 확인하면 프레임워크가 `prerender`, `workerd` 같은 커스텀 서버 환경을 추가해도 경계가 일관되게 유지됩니다. 대형 프레임워크가 4개 실행 환경을 분리하고 가상 모듈 경계를 강제하는 실제 사례는 [Astro의 Vite Environment API 4개 환경 분리와 가상 모듈 설계](/posts/astro-vite-environment-api-and-virtual-modules/) 글에서 소스 단위로 볼 수 있습니다.

---

## 5. 실전 구현: 빌드 메타데이터 가상 모듈과 `.d.ts` 자동 생성

앞선 원리를 묶어 `virtual:build-meta` 플러그인을 구현합니다. `filter.id`로 훅 호출을 제한하고, `consumer === 'server'`일 때만 `runtime` 필드를 붙이며, `buildStart`에서 `features` 키를 바탕으로 `src/virtual-build-meta.d.ts`를 자동 생성합니다.

```typescript
// plugins/vite-plugin-build-meta.ts
import type { Plugin, ResolvedConfig } from 'vite'
import { execSync } from 'node:child_process'
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import path from 'node:path'

export interface BuildMetaOptions {
  features?: Record<string, boolean>
  dts?: string | false
}

const VIRTUAL_ID = 'virtual:build-meta'
const RESOLVED_ID = `\0${VIRTUAL_ID}`

function readGitInfo() {
  try {
    const commit = execSync('git rev-parse --short HEAD', { stdio: ['ignore', 'pipe', 'ignore'] })
      .toString()
      .trim()
    const branch = execSync('git rev-parse --abbrev-ref HEAD', { stdio: ['ignore', 'pipe', 'ignore'] })
      .toString()
      .trim()
    return { commit, branch }
  } catch {
    return { commit: 'unknown-commit', branch: 'unknown-branch' }
  }
}

function renderDts(featureKeys: string[]): string {
  const featureLines = featureKeys
    .map((key) => `    readonly ${JSON.stringify(key)}: boolean;`)
    .join('\n')

  return `/* eslint-disable */
// Generated by vite-plugin-build-meta. Do not edit manually.
declare module 'virtual:build-meta' {
  export interface BuildFeatures {
${featureLines}
  }

  export interface BuildMeta {
    readonly gitCommit: string;
    readonly gitBranch: string;
    readonly buildTimestamp: string;
    readonly environment: string;
    readonly features: BuildFeatures;
    readonly runtime?: {
      readonly nodeVersion: string;
      readonly environmentName: string;
    };
  }

  export const gitCommit: string;
  export const gitBranch: string;
  export const buildTimestamp: string;
  export const features: BuildFeatures;

  const buildMeta: BuildMeta;
  export default buildMeta;
}
`
}

export function buildMetaPlugin(options: BuildMetaOptions = {}): Plugin {
  const features = options.features ?? {
    analytics: true,
    debugPanel: false,
    mockApi: false,
  }
  const dtsPath = options.dts === undefined ? 'src/virtual-build-meta.d.ts' : options.dts
  let root = process.cwd()

  return {
    name: 'vite-plugin-build-meta',

    configResolved(config: ResolvedConfig) {
      root = config.root
    },

    buildStart() {
      if (!dtsPath) return
      const target = path.resolve(root, dtsPath)
      const nextContent = renderDts(Object.keys(features))
      // 내용이 같으면 쓰기를 생략해 mtime 갱신과 tsserver 재인덱싱을 방지
      try {
        if (readFileSync(target, 'utf-8') === nextContent) return
      } catch {
        // 파일이 아직 없는 경우 생성
      }
      mkdirSync(path.dirname(target), { recursive: true })
      writeFileSync(target, nextContent, 'utf-8')
    },

    resolveId: {
      filter: { id: /^virtual:build-meta$/ },
      handler(id) {
        if (id === VIRTUAL_ID) return RESOLVED_ID
        return null
      },
    },

    load: {
      filter: { id: /^\0virtual:build-meta$/ },
      handler(id) {
        if (id !== RESOLVED_ID) return null

        const { commit, branch } = readGitInfo()
        const buildTimestamp = new Date().toISOString()
        const isServer = this.environment?.config.consumer === 'server'

        const metadata = {
          gitCommit: commit,
          gitBranch: branch,
          buildTimestamp,
          environment: process.env.NODE_ENV || 'production',
          features,
          ...(isServer
            ? {
                runtime: {
                  nodeVersion: process.version,
                  environmentName: this.environment.name,
                },
              }
            : {}),
        }

        // 트리 쉐이킹용 named export와 전체 default export를 함께 생성
        return [
          `export const gitCommit = ${JSON.stringify(metadata.gitCommit)};`,
          `export const gitBranch = ${JSON.stringify(metadata.gitBranch)};`,
          `export const buildTimestamp = ${JSON.stringify(metadata.buildTimestamp)};`,
          `export const features = ${JSON.stringify(metadata.features)};`,
          `const buildMeta = ${JSON.stringify(metadata)};`,
          `export default buildMeta;`,
        ].join('\n')
      },
    },
  }
}
```

`buildStart`에서 `readFileSync`로 기존 내용과 비교한 뒤 달라진 경우에만 `writeFileSync`를 호출하는 점이 핵심입니다. 매번 덮어쓰면 `mtime`이 바뀌어 TypeScript 언어 서버와 파일 감시자가 불필요하게 반응합니다. 생성된 `src/virtual-build-meta.d.ts`는 `tsconfig.json`의 `include`에 포함되어야 합니다.

`vite.config.ts`에 플러그인을 등록하면 앱 코드에서 일반 ES 모듈처럼 import할 수 있습니다.

```typescript
// vite.config.ts
import { defineConfig } from 'vite'
import { buildMetaPlugin } from './plugins/vite-plugin-build-meta'

export default defineConfig({
  plugins: [
    buildMetaPlugin({
      features: {
        analytics: true,
        debugPanel: false,
        mockApi: false,
      },
    }),
  ],
})
```

```typescript
// src/main.ts
import buildMeta, { gitCommit, buildTimestamp } from 'virtual:build-meta'

console.log('[runtime] Loading virtual module: virtual:build-meta')
console.log(`Current Commit: ${gitCommit} (Built at: ${buildTimestamp})`)
console.table(buildMeta)
```

![가상 모듈 virtual:build-meta 런타임 실행 결과](/assets/images/2026-09-23/vite-virtual-module-runtime-eval.png)
_그림 1. 가상 모듈 `virtual:build-meta`가 별도 메타데이터 요청 없이 클라이언트 런타임에서 평가된 결과._

![프로덕션 번들 내 가상 모듈 상수 인라인화 및 트리 쉐이킹 결과 검증](/assets/images/2026-09-23/vite-virtual-module-bundle-inspection.png)
_그림 2. 프로덕션 청크(`dist/assets/index-*.js`)에서 사용된 상수만 인라인화되고 미사용 export가 제거된 모습._

번들러는 가상 모듈도 일반 ESM과 똑같이 정적 분석합니다. `import { gitCommit } from 'virtual:build-meta'`처럼 필요한 상수만 가져오면 나머지 export는 DCE로 제거되지만, `default` 객체를 통째로 외부 함수에 넘기면 전체 객체가 번들에 남습니다.

---

## 6. 개발 서버 HMR 무효화와 `moduleGraph.invalidateModule()`

가상 모듈은 물리적 파일이 없으므로 개발 서버 실행 중 Git 브랜치가 바뀌거나 외부 설정 파일(`features.json`)이 수정돼도 자동으로 갱신되지 않습니다. `packages/vite/src/node/server/moduleGraph.ts`를 보면 파일 변경 시 `onFileChange(file)`이 `fileToModulesMap`에서 노드를 찾는데, 가상 모듈은 디스크 경로가 없어 이 맵에 등록되지 않기 때문입니다.

따라서 플러그인이 직접 `getModuleById()`로 `\0` ID를 조회하고 `invalidateModule()`을 호출해야 합니다.

```typescript
// packages/vite/src/node/server/moduleGraph.ts (vitejs/vite v8.4.3 발췌)
invalidateModule(
  mod: EnvironmentModuleNode,
  seen: Set<EnvironmentModuleNode> = new Set(),
  timestamp: number = monotonicDateNow(),
  isHmr: boolean = false,
  softInvalidate = false,
): void {
  if (softInvalidate) {
    mod.invalidationState ??= mod.transformResult ?? 'HARD_INVALIDATED'
  } else {
    mod.invalidationState = 'HARD_INVALIDATED'
  }

  // ...
  const etag = mod.transformResult?.etag
  if (etag) this.etagToModuleMap.delete(etag)

  mod.transformResult = null
  mod.ssrModule = null
  mod.ssrError = null

  mod.importers.forEach((importer) => {
    if (!importer.acceptedHmrDeps.has(mod)) {
      const shouldSoftInvalidateImporter =
        (importer.staticImportedUrls?.has(mod.url) || softInvalidate) &&
        importer.type === 'js'
      this.invalidateModule(importer, seen, timestamp, isHmr, shouldSoftInvalidateImporter)
    }
  })
}
```

`invalidateModule()`은 대상 모듈을 `'HARD_INVALIDATED'`로 표시하고 `etagToModuleMap`, `transformResult`, `ssrModule` 캐시를 모두 비웁니다. 동시에 정적으로 import하는 부모 JS 모듈에는 `softInvalidate`를 전파해 부모 전체를 재변환하지 않고 import 타임스탬프만 갱신합니다.

Vite 8에서는 환경마다 모듈 그래프가 분리되어 있으므로, 구형 `handleHotUpdate` 대신 환경 단위로 실행되는 `hotUpdate` 훅을 사용합니다.

```typescript
// plugins/vite-plugin-build-meta.ts (환경별 HMR 무효화 훅)
hotUpdate({ file, timestamp }) {
  const isWatchedSource =
    file.endsWith('/.git/HEAD') || file.endsWith('/features.json')
  if (!isWatchedSource) return

  const { moduleGraph, hot } = this.environment
  const mod = moduleGraph.getModuleById(RESOLVED_ID)
  if (!mod) return

  moduleGraph.invalidateModule(mod, new Set(), timestamp, true)

  if (this.environment.config.consumer === 'client') {
    hot.send({ type: 'full-reload', path: '*' })
  }
  return []
}
```

`getModuleById()`에는 공개 ID가 아니라 반드시 `\0`이 붙은 `RESOLVED_ID`를 넘겨야 합니다. 또한 `.git/HEAD`는 기본 감시 대상에서 제외될 수 있으므로 `configureServer`에서 `server.watcher.add(path.resolve(root, '.git/HEAD'))`를 등록해 두어야 `hotUpdate`가 반응합니다.

---

## 7. 운영 함정과 실무 적용 체크리스트

가상 모듈을 프로덕션에 적용할 때는 일반 파일 모듈에는 없는 운영 함정을 먼저 차단해야 합니다.

> 클라이언트 번들에 포함되는 가상 모듈의 값은 브라우저에 그대로 노출됩니다. `process.env` 전체, CI 시크릿, 내부 호스트명, 빌드 서버 절대 경로를 직렬화하지 말고 허용 목록(allowlist)으로 공개 필드만 선별해야 합니다. 서버 전용 정보는 `this.environment.config.consumer === 'server'` 가드로 격리합니다.
{: .prompt-warning }

보안 경계 외에 자주 부딪히는 함정은 세 가지입니다.

1. **쿼리형 가상 모듈의 입력 검증과 캐시 폭증**: `virtual:icon?name=check`처럼 쿼리 파라미터를 받는 가상 모듈은 `new URLSearchParams()`로 파싱하고 `/^[a-z0-9-]+$/` 같은 허용 패턴을 강제해야 합니다. 검증 없이 디스크 경로와 조합하면 경로 탐색 취약점이 생기고, 무제한 쿼리 조합은 `moduleGraph` 메모리를 계속 키웁니다.
2. **`.git` 없는 컨테이너·아카이브 빌드**: Docker 멀티스테이지 빌드나 소스 tarball 환경에서는 `git rev-parse`가 실패합니다. `GITHUB_SHA` 같은 CI 환경 변수를 우선 읽고 없을 때만 `git`을 호출하는 폴백 순서가 안전합니다.
3. **네임스페이스 충돌과 `enforce` 남용**: `virtual:config` 같은 범용 이름은 `resolveId`의 `hookFirst` 경쟁을 유발합니다. `virtual:<scope>/<name>` 형식을 쓰고 꼭 필요한 경우가 아니면 `enforce: 'pre'`를 피합니다.

실무 도입 전 아래 다섯 가지를 점검합니다.

- [ ] 공개 ID(`virtual:<scope>/<name>`)와 내부 ID(`\0virtual:<scope>/<name>`)를 분리하고 `resolveId`/`load` 모두 앵커가 있는 Vite 8 `filter.id`를 선언했는가?
- [ ] 클라이언트 환경(`consumer === 'client'`)에 시크릿·내부 경로가 섞이지 않도록 허용 목록과 `this.error()` 가드를 적용했는가?
- [ ] 트리 쉐이킹이 필요한 필드를 `export const`로 분리했고, 자동 생성된 `.d.ts`가 `tsconfig.json` `include`에 들어 있는가?
- [ ] 개발 서버에서 원본 데이터 변경 시 `hotUpdate`가 `this.environment.moduleGraph.getModuleById(RESOLVED_ID)`로 노드를 찾아 무효화하는가?
- [ ] `.git` 폴더가 없는 Docker/CI 환경에서도 폴백 값으로 프로덕션 빌드가 정상 완료되는가?

### 참고 자료

{% linkpreview "https://vite.dev/guide/api-plugin.html#virtual-modules-convention" %}

{% linkpreview "https://vite.dev/guide/api-environment-plugins.html" %}

{% linkpreview "https://github.com/vitejs/vite/blob/main/packages/vite/src/node/server/pluginContainer.ts" %}

{% linkpreview "https://github.com/vitejs/vite/blob/main/packages/vite/src/node/server/moduleUrl.ts" %}
