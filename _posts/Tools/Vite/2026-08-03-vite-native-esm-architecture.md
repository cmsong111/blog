---
title: "Webpack 번들 서버의 한계와 Vite Native ESM 온디맨드 변환 아키텍처"
description: "Webpack 번들 기반 개발 서버의 기동 지연을 짚고, Vite 8(v8.4.3)의 Connect 미들웨어·EnvironmentModuleGraph·HTTP 캐시·Rolldown 진화까지 실제 소스로 분석합니다."
date: 2026-08-03 12:00:00 +0900
tags: [vite, frontend, dev-server, build-tools]
alt_url: /en/posts/vite-native-esm-architecture/
mermaid: true
---

> 1,480개 파일 프로젝트에서 Webpack 5는 14.24초, Vite 6는 184밀리초 만에 기동했습니다. `vitejs/vite` `v8.4.3`(`rolldown@~1.4.0`) 소스를 바탕으로 온디맨드 변환, `EnvironmentModuleGraph`, HTTP 캐시 이원화, 워터폴 한계와 Rolldown 진화를 분석합니다.

> 기동 벤치마크는 Webpack 5와 Vite 6 비교 기록이며, 내부 소스 분석은 `vitejs/vite` `v8.4.3`(`rolldown@~1.4.0`, Oxc 변환) 기준입니다.
{: .prompt-info }

## 1. 번들 우선 개발 서버의 구조적 병목과 Vite의 기동 전환

Webpack 기반 개발 서버(`webpack-dev-server`)는 프로덕션 빌드와 같은 선제적 전체 번들링(Bundle-first) 방식으로 구동됩니다. 진입점(`src/index.tsx`)에서 출발해 `import`·`require`로 이어진 모든 내부 모듈과 `node_modules` 의존성을 끝까지 순회해 메모리에 전체 모듈 그래프를 만든 뒤, Babel이나 `ts-loader`로 일괄 트랜스파일하고 청크(`bundle.js`, `vendor.js`)를 인메모리 파일 시스템에 기록해야 비로소 `Server Ready` 상태가 됩니다.

이 구조에서는 기동 작업량이 프로젝트 전체 모듈 수($N$)에 비례해 $O(N)$으로 증가합니다. 로그인 화면 하나만 확인할 때도 관리자 대시보드나 결제 모듈까지 전부 해석하고 묶어야 합니다. `swc-loader`나 디스크 캐시로 개별 변환 속도를 높여도, 브랜치 전환이나 의존성 갱신으로 캐시가 깨지면 전체 그래프를 다시 조립해야 하는 전제는 바뀌지 않습니다.

![Webpack과 Vite 개발 서버 기동 시간 벤치마크 비교](/assets/images/2026-08-03/webpack-vs-vite-dev-server-startup-benchmark.png)
_그림 1. 1,480개 파일 프로젝트 콜드 스타트 비교(Webpack 5: 14.24초, Vite 6: 184ms)._

두 수치의 핵심 차이는 작업 시점입니다. Webpack의 14.24초에는 전체 그래프 탐색과 인메모리 번들 조립 비용이 포함되지만, Vite의 184밀리초는 Connect 서버와 플러그인을 초기화하고 포트를 여는 시간입니다. Vite는 브라우저 Native ESM에 모듈 로딩을 위임하고, 첫 화면에 필요한 파일 변환만 첫 요청 시점으로 미룹니다. 따라서 개발 서버를 비교할 때는 `Server Ready` 단독 수치가 아니라 첫 라우트 렌더링 완료 시간과 HMR 반영 시간을 함께 측정해야 합니다.

```mermaid
flowchart TD
    A["개발 서버 시작"] --> B{"아키텍처 방식"}
    B -->|"Webpack (Bundle-first)"| C["전체 그래프 탐색·인메모리 번들링"]
    C --> D["Server Ready (모듈 수 비례 지연)"]
    B -->|"Vite (Native ESM)"| E["미들웨어·플러그인 초기화 후 즉시 개방"]
    E --> F["브라우저 요청 파일만 온디맨드 변환"]
```

## 2. Connect 미들웨어 체인과 온디맨드 변환 진입점

Vite는 루트의 `index.html`을 정식 진입점으로 다룹니다. `<script type="module" src="/src/main.tsx">`를 선언하면 브라우저가 모듈 로더 역할을 맡아 `/src/main.tsx`와 하위 `import`를 연쇄 요청합니다.

```html
<!-- index.html -->
<!DOCTYPE html>
<html lang="ko">
  <head>
    <meta charset="UTF-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1.0" />
    <title>Vite App</title>
  </head>
  <body>
    <div id="root"></div>
    <script type="module" src="/src/main.tsx"></script>
  </body>
</html>
```

`packages/vite/src/node/server/index.ts`(`v8.4.3`)를 보면 Connect 미들웨어 순서가 의도적으로 배치되어 있습니다. `config.experimental.bundledDev`가 꺼진 기본 모드에서는 최상단에 `cachedTransformMiddleware`가 등록되고, 프록시 뒤에 `transformMiddleware`, 그다음 정적 파일용 `serveRawFsMiddleware`·`serveStaticMiddleware`가 이어집니다.

`packages/vite/src/node/server/middlewares/transform.ts`의 `isTransformRequest`는 확장자와 브라우저의 `sec-fetch-dest` 헤더를 함께 확인해 변환 대상을 가려냅니다.

```typescript
// packages/vite/src/node/server/middlewares/transform.ts (v8.4.3)
const documentFetchDests = new Set(['document', 'iframe', 'frame', 'fencedframe'])

export function isTransformRequest(url: string, fetchDest?: string): boolean {
  return (
    !(fetchDest !== undefined && documentFetchDests.has(fetchDest)) &&
    (fetchDest === 'script' ||
      isJSRequest(url) ||
      isImportRequest(url) ||
      isCSSRequest(url) ||
      isHTMLProxy(url))
  )
}
```

주소창에 `/src/App.tsx`를 직접 입력한 요청(`Sec-Fetch-Dest: document`)은 `Vary: Sec-Fetch-Dest`를 추가해 통과시켜 일반 문서와 ESM 모듈 캐시가 섞이지 않게 막습니다. 이후 `transformMiddleware`는 `?t=...` 타임스탬프를 제거(`removeTimestampQuery`)하고 `.map` 소스맵 요청을 분기합니다. 재최적화 도중 들어온 낡은 `.map` 요청에는 빈 더미 소스맵을 `no-cache`로 내려 콘솔 경고를 막습니다.

이어 `?import`와 `/@id/` 접두사(`unwrapId`)를 벗기고, `Accept: text/css`가 포함된 직접 CSS 요청에 `?direct`를 주입해 JS 래핑 CSS와 분리한 뒤 `environment.transformRequest(url)`을 호출합니다. 의존성 재최적화 직후의 `ERR_OUTDATED_OPTIMIZED_DEP`·`ERR_CLOSED_SERVER`는 에러 로그 없이 `504`로 닫고, `ERR_DENIED_ID`는 `403`, `ERR_LOAD_URL`은 다음 미들웨어로 넘깁니다.

## 3. transformRequest 파이프라인과 동시 요청·무효화 경쟁 제어

`packages/vite/src/node/server/transformRequest.ts`의 `transformRequest`는 병렬 요청과 파일 저장 간의 경쟁 상태를 제어합니다. 시작 시 `monotonicDateNow()`를 기록하고 `_pendingRequests`로 동일 URL의 진행 중 요청을 중복 제거합니다.

```typescript
// packages/vite/src/node/server/transformRequest.ts (v8.4.3)
const pending = environment._pendingRequests.get(url)
if (pending) {
  return environment.moduleGraph.getModuleByUrl(url).then((module) => {
    if (!module || pending.timestamp > module.lastInvalidationTimestamp) {
      return pending.request
    } else {
      pending.abort()
      return transformRequest(environment, url, options)
    }
  })
}
```

같은 모듈을 여러 컴포넌트가 동시에 요청해도 `pending.timestamp > module.lastInvalidationTimestamp`라면 진행 중인 `Promise`를 공유합니다. 반대로 변환 도중 무효화되었다면 `pending.abort()`로 대기 항목을 비우고 새 변환을 재시작합니다.

```mermaid
flowchart TD
    A["transformRequest(url)"] --> B{"_pendingRequests 확인"}
    B -->|"유효한 진행 요청"| C["기존 Promise 공유"]
    B -->|"신규 요청"| D{"ModuleGraph 캐시·Soft 상태"}
    D -->|"히트 / Soft 패치"| E["TransformResult 반환"]
    D -->|"미스"| F["resolveId -> load -> transform(Oxc) -> ETag"]
    F --> G["timestamp 검증 후 캐시 저장"]
```

실제 변환을 수행하는 `doTransform`과 `loadAndTransform`은 세 단계로 흐릅니다.

1. **Resolve (`resolveId`)**: `getModuleByUrl` 미스 시 URL을 파일 경로·가상 ID로 해석하고 `getModuleById`로 별칭 노드를 확인합니다.
2. **Load (`load` + FS 폴백)**: `isServerAccessDeniedForTransform`으로 `server.fs.strict`와 `?raw`/`?url`/`?inline`/`.svg`/`.wasm` 권한을 검사한 뒤 플러그인 `load`를 호출하고, 없으면 `fsp.readFile`·`ensureWatchedFile`·인라인 소스맵 추출을 수행합니다.
3. **Transform (`transform`)**: Vite 5~7의 `esbuild` 대신, Vite 8(`v8.4.3`)의 `plugins/oxc.ts`가 `rolldown/utils`의 `transformSync`와 `rolldown/experimental`의 `viteTransformPlugin`으로 Rust 기반 **Oxc** 변환을 실행합니다.

변환 후 소스맵(`sourcesContent`, `sourcemapIgnoreList`, 상대 경로)을 정리하고 약한 ETag(`getEtag(code, { weak: true })`)를 계산합니다. 마지막에 `timestamp > mod.lastInvalidationTimestamp`를 통과한 경우만 캐시에 저장해 오래된 결과가 최신 캐시를 덮어쓰지 못하게 막습니다.

## 4. EnvironmentModuleGraph 구조와 Hard·Soft 무효화 메커니즘

Vite 8의 `packages/vite/src/node/server/moduleGraph.ts`는 환경별(`client`, `ssr` 등)로 독립된 `EnvironmentModuleGraph`를 유지하며, 조회 패턴에 맞춰 4개의 핵심 `Map`을 관리합니다.

| 내부 맵 | 키 → 값 | 역할 |
| :--- | :--- | :--- |
| `urlToModuleMap` | `url` → `Node` | 브라우저 요청 경로(`/src/App.tsx`) $O(1)$ 조회 |
| `idToModuleMap` | `id` → `Node` | 절대 경로+쿼리 기준 정식 노드(별칭 통합) |
| `etagToModuleMap` | `etag` → `Node` | `cachedTransformMiddleware` 304 단락 조회(클라이언트 전용) |
| `fileToModulesMap` | `file` → `Set<Node>` | `?raw`·`?direct`·`?url`·SFC 블록 1:N 매핑 |

각 `EnvironmentModuleNode`는 `importers`, `importedModules`, `acceptedHmrDeps`, `staticImportedUrls`, `invalidationState`를 보관합니다. 파일 변경 시 `invalidateModule`은 **Hard**와 **Soft** 무효화를 구분합니다.

```typescript
// packages/vite/src/node/server/moduleGraph.ts (v8.4.3)
if (softInvalidate) {
  mod.invalidationState ??= mod.transformResult ?? 'HARD_INVALIDATED'
} else {
  mod.invalidationState = 'HARD_INVALIDATED'
}
const etag = mod.transformResult?.etag
if (etag) this.etagToModuleMap.delete(etag)
mod.transformResult = null

mod.importers.forEach((importer) => {
  if (!importer.acceptedHmrDeps.has(mod)) {
    const shouldSoftInvalidateImporter =
      (importer.staticImportedUrls?.has(mod.url) || softInvalidate) &&
      importer.type === 'js'
    this.invalidateModule(importer, seen, timestamp, isHmr, shouldSoftInvalidateImporter)
  }
})
```

직접 수정된 파일은 Hard 무효화되어 기존 ETag가 삭제되고 다음 요청 시 디스크 읽기와 Oxc 변환을 다시 수행합니다. 반면 그 파일을 정적으로 `import`하는 상위 JS 모듈은 이전 `transformResult`를 `invalidationState`에 보존하는 **Soft 무효화**로 표시합니다. 다음 요청에서 `handleModuleSoftInvalidation`은 디스크 I/O와 플러그인 실행을 건너뛰고 `es-module-lexer`·`MagicString`으로 `?t=<lastHMRTimestamp>` 쿼리만 교체하며, `preTransformRequests`가 켜져 있으면 `warmupRequest`로 하위 모듈을 선변환합니다.

HMR 경계에 도달한 변경은 WebSocket으로 브라우저에 전달되어 해당 경로(`Header.tsx?t=1722654000123`)만 재요청됩니다.

```typescript
// Vite HMR WebSocket 업데이트 페이로드 예시
{
  type: 'update',
  updates: [
    {
      type: 'js-update',
      path: '/src/components/Header.tsx',
      acceptedPath: '/src/components/Header.tsx',
      timestamp: 1722654000123
    }
  ]
}
```

경계에 수락되지 않은 공용 모듈 수정은 전파 범위가 커지거나 전체 리로드로 이어집니다. `import.meta.hot` 경계 설계는 [Vite HMR 내부 동작과 커스텀 API 가이드](/posts/vite-hmr-internals-and-custom-api/)에서 확인할 수 있습니다.

## 5. HTTP 캐시 이원화 전략과 304 ETag 단락 처리

개별 ESM 파일을 수십~수백 건 요청하는 환경에서는 HTTP 캐시 정책이 새로고침 속도를 결정합니다. Vite는 **애플리케이션 소스**와 **사전 번들링 의존성**에 서로 다른 헤더를 발급합니다.

![Vite 개발 서버의 브라우저 Native ESM 요청 로그](/assets/images/2026-08-03/vite-browser-network-native-esm-requests.png)
_그림 2. Vite 개발 서버 로그의 개별 ESM 요청과 조건부 HTTP 304 응답._

`packages/vite/src/node/server/middlewares/transform.ts`의 응답 송신부에서 이 분기가 결정됩니다.

```typescript
// packages/vite/src/node/server/middlewares/transform.ts (v8.4.3)
const result = await environment.transformRequest(url)
if (result) {
  const isDep =
    DEP_VERSION_RE.test(url) || environment.depsOptimizer?.isOptimizedDepUrl(url)
  return send(req, res, result.code, isDirectCSSRequest(url) ? 'css' : 'js', {
    etag: result.etag,
    cacheControl: isDep ? 'max-age=31536000,immutable' : 'no-cache',
    headers: server.config.server.headers,
    map: result.map,
  })
}
```

**애플리케이션 소스**는 `Cache-Control: no-cache`와 약한 `ETag`를 받습니다. 새로고침 시 `If-None-Match`가 오면 `cachedTransformMiddleware`가 `etagToModuleMap`을 $O(1)$ 조회해 즉시 `304 Not Modified`로 응답을 끝냅니다. 단, CSS(`isCSSRequest`)는 `<link>`와 JS `import`의 ETag가 섞일 수 있어 통과시키고 `transformMiddleware`가 `?direct` 정규화 후 304를 검사합니다.

**사전 번들링 의존성**(`?v=` 또는 `.vite/deps`)은 `Cache-Control: max-age=31536000,immutable`이 적용되어 재검증 없이 캐시에서 즉시 읽히며, 의존성이 바뀌면 `?v=` 해시가 갱신됩니다. 상세 규칙은 [Vite 의존성 사전 번들링과 캐시 전략](/posts/vite-esbuild-pre-bundling-cache/)에서 확인할 수 있습니다.

로컬 서버에서 두 캐시 경로가 정상 동작하는지 다음 명령으로 바로 검증할 수 있습니다.

```bash
# 1. [304], [memory], [memory-hmr] 캐시 적중과 변환 로그 확인
DEBUG=vite:cache,vite:transform npx vite

# 2. 소스 모듈 ETag 확보 및 If-None-Match 304 단락 응답 확인
curl -sI http://localhost:5173/src/main.tsx | grep -iE 'HTTP/|cache-control|etag'
curl -sI -H 'If-None-Match: W/"<확인한_ETag>"' http://localhost:5173/src/main.tsx | head -n 5

# 3. 사전 번들링 의존성의 immutable 캐시 헤더 확인
curl -sI 'http://localhost:5173/node_modules/.vite/deps/react.js?v=<hash>' | grep -iE 'HTTP/|cache-control'
```

## 6. 번들리스 개발 서버의 한계와 Vite 8 Rolldown·Bundled Dev 진화

Native ESM 온디맨드 방식에도 두 가지 구조적 한계가 있습니다. 첫째는 **네트워크 요청 워터폴**입니다. 브라우저는 부모 모듈을 파싱해야 하위 `import`를 알 수 있어 트리가 깊어질수록 직렬 왕복이 누적됩니다. `node_modules`는 사전 번들링으로 방어하지만, 배럴 파일(`index.ts`)이 많은 대형 모노레포에서는 로컬 모듈만 수백~수천 건 요청되어 HTTP/1.1 6연결 제한과 ESM 링킹 비용이 겹칩니다. 둘째는 Vite 5~7의 **번들러 이원화**로, 개발(`esbuild`)과 프로덕션(`Rollup`) 사이에서 CJS 상호운용성과 순환 참조 평가가 어긋나는 문제였습니다.

Vite 8(`v8.4.3`)은 **Rolldown(`rolldown@~1.4.0`)**과 **Oxc** 통합으로 두 과제를 함께 해결합니다. 개발 트랜스파일은 Oxc로, 사전 번들링과 프로덕션 빌드는 Rolldown으로 단일화되었고, `server/index.ts`의 `config.experimental.bundledDev`(Full Bundle Mode)가 워터폴 한계를 직접 겨냥합니다.

```typescript
// packages/vite/src/node/server/index.ts (v8.4.3)
if (config.experimental.bundledDev) {
  middlewares.use(triggerLazyBundlingMiddleware(server))
  middlewares.use(memoryFilesMiddleware(server))
} else {
  middlewares.use(transformMiddleware(server))
  middlewares.use(serveRawFsMiddleware(server))
  middlewares.use(serveStaticMiddleware(server))
}
```

`experimental.bundledDev`를 켜면 `triggerLazyBundlingMiddleware`와 `memoryFilesMiddleware`가 올라가 Rolldown 지연 증분 번들링으로 대량 ESM 요청을 묶어줍니다.

| 비교 항목 | Webpack Dev Server | Vite 기본 Native ESM (Vite 8) | Vite 8 Bundled Dev (`bundledDev`) |
| :--- | :--- | :--- | :--- |
| **초기 기동** | 전체 번들링 후 개방 | 즉시 개방·온디맨드 변환 | Rolldown 지연 증분 번들링 |
| **코어 엔진** | Babel/`ts-loader` + Webpack | **Oxc + Rolldown** (5~7: esbuild+Rollup) | **Oxc + Rolldown 단일 통합** |
| **첫 라우트** | 소수 청크 | 모듈별 개별 요청(워터폴 위험) | 청크 묶음으로 요청 축소 |
| **HMR 갱신** | 재번들링 범위 비례 지연 | Hard/Soft 무효화 최소 갱신 | Rolldown 증분 재번들링 |
| **적합 환경** | 레거시 Webpack 플러그인 결합 | 중소~중대형 SPA·SSR | 워터폴 심한 초대형 모노레포 |

초기 라우트가 배럴 파일로 로컬 모듈 500개 이상을 정적 임포트하면 동적 `import()`, `server.warmup`, 또는 `experimental.bundledDev` 실측 비교가 필요합니다. 커스텀 Webpack 로더에 강하게 묶인 유지보수 프로젝트라면 무리한 전환보다 Webpack 영구 캐시 최적화가 낫습니다.

## 7. 실무 운영 함정과 아키텍처 점검 체크리스트

로컬 개발 서버가 갑자기 느려지거나 `403`·`504` 응답이 보일 때는 대부분 아래 네 가지 운영 함정과 연결됩니다.

> **주의: DevTools의 "Disable cache" 옵션**
> `Disable cache`를 켜 두면 `.vite/deps`의 `max-age=31536000,immutable`과 소스 모듈의 `If-None-Match` 304 단락이 무력화됩니다. 매 새로고침마다 수백 개 모듈이 `200 OK`로 재전송되므로 캐시 디버깅 외에는 꺼 두어야 합니다.
{: .prompt-warning }

- **배럴 파일(`index.ts`) 재수출**: 브라우저 Native ESM은 트리 쉐이킹을 하지 않으므로 `export *`로 묶인 파일 전체가 요청·변환됩니다. 내부 모듈은 직접 경로로 가져옵니다.
- **모노레포 `server.fs.strict` (`ERR_DENIED_ID`)**: 루트 바깥 워크스페이스 패키지에서 `403`이 뜨면 `server.fs.allow`에 워크스페이스 루트만 명시적으로 추가합니다.
- **`504 Outdated Optimize Dep`**: 새 패키지 발견으로 재최적화와 전체 새로고침이 일어날 때 `transform.ts`가 반환하는 정상 복구 응답입니다. 잦다면 `optimizeDeps.include`에 미리 등록합니다.
- **벤치마크 기준 왜곡**: `Server Ready`만 보지 말고 콜드·웜 캐시별 첫 라우트 렌더링과 HMR 시간을 함께 측정합니다.

Vite 8 도입·점검 전 아래 다섯 항목을 확인합니다.

1. DevTools `Disable cache`를 끄고 새로고침 시 소스 `304`, `.vite/deps` 디스크·메모리 캐시 적중을 확인합니다.
2. `DEBUG=vite:cache,vite:transform`으로 `[304]`/`[memory]`와 HMR 시 `[memory-hmr]`(Soft 무효화)를 점검합니다.
3. 첫 라우트 요청이 수백 건을 넘으면 배럴 파일을 정리하고 `server.warmup.clientFiles`에 핵심 진입 파일을 지정합니다.
4. Vite 8 업그레이드 시 기존 `esbuild` 커스텀 옵션을 `oxc`·Rolldown 설정으로 이관했는지 확인합니다.
5. 대형 모노레포 워터폴이 남으면 `experimental.bundledDev` 전후로 첫 라우트 로드와 HMR 지연을 비교합니다.

### 참고 자료

{% linkpreview "https://vite.dev/guide/why.html" %}

{% linkpreview "https://vite.dev/guide/performance.html" %}

{% linkpreview "https://rolldown.rs/" %}
