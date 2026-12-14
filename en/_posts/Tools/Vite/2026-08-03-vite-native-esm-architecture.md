---
title: "How Vite serves native ES modules and evolves toward Rolldown"
description: "Trace Vite 8.4.3's on-demand transform middleware, EnvironmentModuleGraph caching, 304 ETag short-circuits, waterfall limits, and Rolldown bundled dev mode."
date: 2026-08-03 12:00:00 +0900
tags: [vite, frontend, dev-server, build-tools]
alt_url: /posts/vite-native-esm-architecture/
mermaid: true
---

> In a 1,480-file project measured here, the Webpack 5 development server took 14.24 seconds to accept requests, while Vite 6 became ready in 184 milliseconds. This post traces `vitejs/vite` v8.4.3 (`rolldown@~1.4.0`) source code across the Connect transform middleware, `EnvironmentModuleGraph` invalidation, split HTTP caching, network waterfall limits, and Rolldown-based bundled dev mode.

> The startup benchmark image comes from a Webpack 5 vs. Vite 6 comparison run. All internal middleware, module graph, Oxc transform, and Rolldown references below are grounded in `vitejs/vite` `v8.4.3` (`rolldown@~1.4.0`).
{: .prompt-info }

## 1. Why upfront bundling delays startup and how Vite flips the model

As a frontend codebase grows, the short loop between starting the dev server, saving a file, and checking the browser shapes daily velocity. A traditional Webpack development setup (`webpack-dev-server`) uses the same bundle-first model as a production build. It starts at an entry file such as `src/index.tsx`, follows every `import` and `require` edge across application source and `node_modules`, and builds a complete module dependency graph in memory. It then transpiles TypeScript and JSX through Babel or `ts-loader`, packs chunks such as `bundle.js` and `vendor.js`, and writes them to an in-memory file system before logging `Server Ready`.

Because the server must resolve, compile, and emit the full graph before answering its first HTTP request, cold startup scales roughly linearly ($O(N)$) with total module count. Even when you only plan to check the login screen, Webpack still compiles admin dashboards, billing settings, and heavy chart libraries you never visit. Faster loaders like `swc-loader` or filesystem caching reduce per-file compilation cost, but they don't remove the need to rebuild the whole graph whenever a branch switch or dependency update invalidates the cache.

![Measured development server startup times for Webpack 5 and Vite 6](/assets/images/2026-08-03/webpack-vs-vite-dev-server-startup-benchmark.png)
_Figure 1. Cold start for the 1,480-file benchmark project. Webpack 5 reached readiness in 14.24 seconds, while Vite 6 became ready in 184 milliseconds._

The key difference between 14.24 seconds and 184 milliseconds is *when* each server does its work. Webpack's 14.24 seconds includes graph traversal, transpilation, and in-memory chunk emission. Vite's 184 milliseconds covers initializing its Connect HTTP server, loading plugins, and opening port `5173`. Vite delegates module loading to the browser's native ECMAScript Modules (ESM) engine and moves the cost of transforming the first route onto the initial browser request path. When benchmarking dev servers, measure server readiness, first-route render completion, and HMR edit latency separately so deferred work stays visible.

```mermaid
flowchart TD
    A["Start dev server"] --> B{"Architecture model"}
    B -->|"Webpack (Bundle-first)"| C["Walk full graph and emit in-memory bundles"]
    C --> D["Server Ready (scales with total modules)"]
    B -->|"Vite (Native ESM)"| E["Init middleware and plugins, open port immediately"]
    E --> F["Transform only requested modules on demand"]
```

## 2. The Connect middleware chain and on-demand transform entry

Vite treats `index.html` at the project root as the application entry point rather than an emitted build artifact. When `index.html` declares `<script type="module" src="/src/main.tsx">`, the browser acts as the module loader, fetches `/src/main.tsx`, parses its `import` declarations, and requests downstream modules as it discovers them.

```html
<!-- index.html -->
<!DOCTYPE html>
<html lang="en">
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

In `packages/vite/src/node/server/index.ts` (`v8.4.3`), Vite arranges its Connect middleware stack deliberately. When `config.experimental.bundledDev` is off, `cachedTransformMiddleware(server)` runs first, followed by proxy handling, the main `transformMiddleware(server)`, and finally `serveRawFsMiddleware` and `serveStaticMiddleware` for plain static assets.

Inside `packages/vite/src/node/server/middlewares/transform.ts`, `isTransformRequest` filters requests using both URL patterns and the browser's `sec-fetch-dest` Fetch Metadata header:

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

If you navigate directly to `/src/App.tsx` in the address bar, the browser sends `Sec-Fetch-Dest: document`. `cachedTransformMiddleware` appends `Vary: Sec-Fetch-Dest` and passes the request through so direct document responses never collide in the browser cache with `<script type="module">` responses. Module scripts, JS/TS files, `?import` asset queries, CSS, and HTML inline script proxies enter `transformMiddleware`.

Before calling `environment.transformRequest(url)`, `transformMiddleware` strips HMR timestamps (`?t=...`) via `removeTimestampQuery`, decodes the URI, and handles `.map` sourcemap requests. If an optimized dependency under `.vite/deps` is re-bundling while a stale page requests an old `.map` file, Vite returns an empty dummy sourcemap with `Cache-Control: no-cache` to prevent DevTools console warnings.

Next, it removes `?import`, unwraps `/@id/` prefixes (`unwrapId`) added by `importAnalysis`, and separates direct `<link rel="stylesheet">` CSS (`Accept: text/css`, which receives `?direct`) from JS-wrapped HMR CSS imports. In its `catch` block, `ERR_OUTDATED_OPTIMIZED_DEP` and `ERR_CLOSED_SERVER` are treated as expected fallout from dependency re-optimization and full reload—closed silently with HTTP `504` and no error log. `ERR_DENIED_ID` enforces `server.fs.strict` (`403`), while `ERR_LOAD_URL` falls through via `next()`.

## 3. Inside transformRequest and race-condition guards

When `transformMiddleware` calls `environment.transformRequest(url)` in `packages/vite/src/node/server/transformRequest.ts`, Vite has to coordinate parallel browser requests against background file saves. Without synchronization, a slow transform started before a save could finish afterward and write stale code into the cache.

Vite prevents this race condition by capturing `const timestamp = monotonicDateNow()` at the entry of `transformRequest` and deduplicating concurrent requests in `environment._pendingRequests`:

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

If two components request the same helper at once and `pending.timestamp > module.lastInvalidationTimestamp`, both callers share the active `Promise`. If the file was invalidated mid-flight, Vite calls `pending.abort()` to clear the stale entry and restarts `transformRequest` immediately.

```mermaid
flowchart TD
    A["Call transformRequest(url)"] --> B{"Check _pendingRequests"}
    B -->|"Valid in-flight request"| C["Reuse active Promise"]
    B -->|"New request"| D{"Check ModuleGraph cache / soft state"}
    D -->|"Hit or soft patch"| E["Return TransformResult"]
    D -->|"Miss"| F["resolveId -> load -> transform (Oxc) -> weak ETag"]
    F --> G["Cache only if timestamp > lastInvalidation"]
```

On a cache miss, `doTransform` and `loadAndTransform` run the plugin container through three stages:

1. **Resolve (`pluginContainer.resolveId`)**: After checking `getModuleByUrl`, Vite resolves the URL to a canonical file path or virtual ID and checks `getModuleById` so URL aliases reuse an existing node.
2. **Load (`pluginContainer.load` + FS fallback)**: After enforcing `isServerAccessDeniedForTransform` (`server.fs.strict` and `?raw`/`?url`/`?inline`/`.svg`/`.wasm` rules), Vite runs `pluginContainer.load(id)`. If no plugin returns code, it reads from disk with `fsp.readFile`, registers Chokidar watching via `ensureWatchedFile`, and extracts inline sourcemaps.
3. **Transform (`pluginContainer.transform`)**: Vite passes the code and inferred `moduleType` through plugins. In Vite 5–7, Go-based `esbuild` stripped TypeScript and JSX here. In Vite 8 (`v8.4.3`), `packages/vite/src/node/plugins/oxc.ts` switches this step to Rust-based **Oxc** via `transformSync` (`rolldown/utils`) and `viteTransformPlugin` (`rolldown/experimental`).

After transformation, Vite injects `sourcesContent`, applies `sourcemapIgnoreList`, converts absolute `sources` paths to relative paths, and computes a weak ETag (`getEtag(code, { weak: true })`) for client modules. Finally, it writes to the module graph only when `timestamp > mod.lastInvalidationTimestamp`, ensuring stale transforms never overwrite fresh cache state.

## 4. EnvironmentModuleGraph indexes and hard vs. soft invalidation

Vite 8's `packages/vite/src/node/server/moduleGraph.ts` maintains an independent `EnvironmentModuleGraph` per environment (`client`, `ssr`, etc.), backed by four $O(1)$ lookup maps:

| Internal map | Key → Value | Purpose |
| :--- | :--- | :--- |
| `urlToModuleMap` | `served url` → `Node` | Maps browser URLs (`/src/App.tsx`) directly to a node |
| `idToModuleMap` | `resolved id` → `Node` | Canonical lookup by resolved path + query across URL aliases |
| `etagToModuleMap` | `weak ETag` → `Node` | Enables $O(1)$ `304` lookup in `cachedTransformMiddleware` (client only) |
| `fileToModulesMap` | `file path` → `Set<Node>` | Tracks 1:N variants (`?raw`, `?direct`, `?url`, SFC blocks) per file |

Each `EnvironmentModuleNode` stores `importers`, `importedModules`, HMR boundaries (`acceptedHmrDeps`), `staticImportedUrls`, and `invalidationState`. When Chokidar triggers `onFileChange(file)`, `invalidateModule` separates **hard invalidation** from **soft invalidation**:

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

The edited file receives a **hard invalidation**: its ETag is removed from `etagToModuleMap`, `transformResult` is cleared, and the next request must re-read from disk and re-run Oxc and plugins. Upstream JS modules that statically import the changed file (`importer.staticImportedUrls?.has(mod.url)`) and don't accept it via `acceptedHmrDeps` receive a **soft invalidation**, preserving their previous `transformResult` in `mod.invalidationState`.

On the next request for a soft-invalidated importer, `handleModuleSoftInvalidation` skips disk reads and full re-transpilation. It scans the already-transformed JS with `es-module-lexer` (`parseWithEsModuleLexer`), rewrites only `?t=<lastHMRTimestamp>` query strings with `MagicString`, keeps the existing sourcemap (since line numbers don't shift), generates a fresh weak ETag, and calls `environment.warmupRequest(moduleUrl)` when `preTransformRequests` is enabled.

Once propagation hits an accepting HMR boundary, Vite sends a WebSocket update payload so the client fetches only `Header.tsx?t=1722654000123`:

```typescript
// Example Vite HMR WebSocket update payload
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

Changes that reach no accepting boundary still propagate further or fall back to a full reload. For `import.meta.hot` boundary patterns and custom HMR handlers, see the [Vite HMR internals and custom API guide](/en/posts/vite-hmr-internals-and-custom-api/).

## 5. Split HTTP caching and 304 ETag short-circuits

When the browser requests dozens or hundreds of ESM files, HTTP caching decides whether reloads stay fast. Vite splits caching strictly between **application source** and **pre-bundled dependencies**.

![Vite development logs with ESM module requests and conditional HTTP responses](/assets/images/2026-08-03/vite-browser-network-native-esm-requests.png)
_Figure 2. Individual ESM module requests and conditional HTTP 304 responses in the Vite development server log._

In `packages/vite/src/node/server/middlewares/transform.ts`, one branch selects the header policy:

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

**Application source** receives `Cache-Control: no-cache` plus a weak `ETag`. The browser caches the file locally and revalidates it with `If-None-Match` on reload. At the top of the middleware stack, `cachedTransformMiddleware` looks up `If-None-Match` in `etagToModuleMap` in $O(1)$ time and immediately answers `304 Not Modified` when `etag` and `url` match—skipping proxy, `transformMiddleware`, and `transformRequest`. It explicitly excludes CSS (`isCSSRequest(req.url!)`) because browsers can mix ETags between `<link>` direct CSS and JS `import './app.css'`; `transformMiddleware` runs the CSS 304 check only after `?direct` normalization.

**Pre-bundled `node_modules` dependencies** match `DEP_VERSION_RE` (`?v=<browserHash>`) or `.vite/deps` and receive `Cache-Control: max-age=31536000,immutable`. Reloads read them straight from browser cache with zero round-trips to Node.js, and any dependency update changes `?v=` to bust the cache cleanly. See the [dependency pre-bundling and cache guide](/en/posts/vite-esbuild-pre-bundling-cache/) for how Vite computes those hashes.

You can verify both cache paths locally with debug logs and `curl`:

```bash
# 1. Watch [304], [memory], and [memory-hmr] cache hits alongside transforms
DEBUG=vite:cache,vite:transform npx vite

# 2. Fetch a source module's ETag and confirm conditional 304 short-circuiting
curl -sI http://localhost:5173/src/main.tsx | grep -iE 'HTTP/|cache-control|etag'
curl -sI -H 'If-None-Match: W/"<etag-from-above>"' http://localhost:5173/src/main.tsx | head -n 5

# 3. Inspect immutable caching on a pre-bundled dependency under .vite/deps
curl -sI 'http://localhost:5173/node_modules/.vite/deps/react.js?v=<hash>' | grep -iE 'HTTP/|cache-control'
```

## 6. Unbundled dev server limits and Vite 8's Rolldown evolution

Unbundled native ESM has two real architectural limits worth understanding before standardizing on it across large repositories.

First is the **network request waterfall**. The browser can't discover downstream imports until it downloads and parses each parent module. Pre-bundling collapses multi-file npm packages, but it doesn't bundle your own application source. If a large monorepo or barrel-file-heavy codebase (`index.ts` re-exports) fans out into hundreds or thousands of static local modules on the first route, HTTP/1.1's 6-connection-per-origin limit and browser ESM module linking overhead can make cold loads and full reloads slower than a bundled dev server.

Second, Vite 5–7 suffered from **dev vs. production bundler drift**: `esbuild` handled dev transforms and pre-bundling while `Rollup` handled production builds, creating subtle mismatches in CommonJS interop and circular dependency ordering.

Vite 8 (`v8.4.3`) tackles both problems by unifying on **Rolldown (`rolldown@~1.4.0`)** and **Oxc**. Single-file TS/JSX transpilation moves to Oxc (`plugins/oxc.ts`), and both pre-bundling and production builds converge on Rolldown. To address massive ESM waterfalls directly, `packages/vite/src/node/server/index.ts` also wires in `config.experimental.bundledDev` (Full Bundle Mode):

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

When `experimental.bundledDev` is enabled, Vite replaces `cachedTransformMiddleware` and `transformMiddleware` with `triggerLazyBundlingMiddleware` and `memoryFilesMiddleware`, using Rolldown's fast Rust-native lazy incremental bundling to group requests in memory.

| Dimension | Webpack Dev Server | Vite Native ESM (Vite 8 default) | Vite 8 Bundled Dev (`experimental.bundledDev`) |
| :--- | :--- | :--- | :--- |
| **Startup model** | Full graph bundle before ready | Immediate port open; on-demand transforms | Rolldown lazy incremental bundling in memory |
| **Core engine** | Babel / `ts-loader` + Webpack | Vite 5–7: esbuild+Rollup / **Vite 8: Oxc+Rolldown** | **Unified Oxc + Rolldown** |
| **First-route network** | Few bundle chunks | One request per module (waterfall risk) | Grouped chunks cut request count sharply |
| **HMR update cost** | Scales with chunk rebuild scope | Hard/soft invalidation on minimal boundary | Rolldown incremental rebuilds |
| **Best fit** | Legacy Webpack plugin ecosystems | Small-to-large SPAs and SSR apps | Huge monorepos hit by ESM waterfalls (experimental) |

You should **avoid sticking blindly to default unbundled ESM** when a landing route statically pulls 500+ local modules through barrel files (split routes with dynamic `import()`, configure `server.warmup`, or benchmark `experimental.bundledDev`), or when a maintenance-mode app relies heavily on custom Webpack loaders where migration costs outweigh dev-server gains.

## 7. Production caveats and diagnostic checklist

Most slow-reload complaints and unexpected `403` or `504` responses trace back to four operational traps.

> **Warning: Leaving DevTools "Disable cache" enabled defeats Vite's caching layer**
> With `Disable cache` checked in Chrome DevTools, the browser ignores both `max-age=31536000,immutable` on `.vite/deps` and `If-None-Match` 304 revalidation on source files. Every reload forces full `200 OK` transfers across hundreds of modules. Keep `Disable cache` unchecked unless you are explicitly debugging cache headers.
{: .prompt-warning }

- **Barrel-file (`index.ts`) re-export explosions**: Browser native ESM doesn't tree-shake. Importing one button from a barrel running `export *` across 50 components fetches and transforms all 50 files. Import internal modules directly (`components/Button`).
- **Monorepo symlinks hitting `server.fs.strict` (`ERR_DENIED_ID`)**: Referencing workspace packages outside `root` returns `403 Restricted`. Add the monorepo workspace root to `server.fs.allow` instead of disabling `server.fs.strict`.
- **Misreading `504 Outdated Optimize Dep`**: Discovering a new npm package mid-session triggers re-optimization, returns `504` to stale requests from the old graph, and reloads the page. Pre-declare recurring packages in `optimizeDeps.include` to avoid cold-navigation reloads.
- **Incomplete startup benchmarks**: Always record cold and warm runs separately across server readiness, first-route render completion, and a single-component HMR edit.

Before tuning a slow dev server or upgrading to Vite 8, walk through this five-point checklist:

1. Confirm `Disable cache` is off in DevTools and reloads show `304` for unchanged source and disk/memory cache hits for `.vite/deps`.
2. Run with `DEBUG=vite:cache,vite:transform` to verify `[304]`/`[memory]` hits on unchanged files and `[memory-hmr]` soft invalidation on static importers during HMR.
3. Audit initial-route request counts in the Network panel; break up barrel files and add critical entries to `server.warmup.clientFiles`.
4. When upgrading from Vite 5–7 to Vite 8, verify custom `esbuild` options have been migrated to `oxc` and Rolldown config.
5. On large monorepos still bottlenecked by waterfalls, benchmark `experimental.bundledDev` on vs. off across first-route load and HMR latency.

### References

{% linkpreview "https://vite.dev/guide/why.html" %}

{% linkpreview "https://vite.dev/guide/performance.html" %}

{% linkpreview "https://rolldown.rs/" %}
