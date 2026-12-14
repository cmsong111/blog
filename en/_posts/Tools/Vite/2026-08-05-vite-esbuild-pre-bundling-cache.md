---
title: "Vite dependency pre-bundling internals and Rolldown cache"
description: "Trace how Vite scans, pre-bundles, and caches npm dependencies, how Vite 8 replaces esbuild with Rolldown, and how _metadata.json controls invalidation."
date: 2026-08-05 12:00:00 +0900
tags: [vite, build-tools, performance, caching]
alt_url: /posts/vite-esbuild-pre-bundling-cache/
mermaid: true
---

> A native ESM dev server transforms application files on demand, yet packages in `node_modules` still ship CommonJS formats and hundreds of tiny modules that stall browser loading. Based on `vitejs/vite` `v8.4.3` (`rolldown@~1.4.0`), this post traces the dependency pre-bundling pipeline, the shift from Vite 5–7's esbuild to Vite 8's Rolldown, `_metadata.json` hash invalidation, and practical `optimizeDeps` rules.

> This analysis targets **Vite 8 (`v8.4.3`, `rolldown@~1.4.0`)**. Vite 5–7 relied on Go-based `esbuild` for dependency scanning and pre-bundling, while Vite 8 drops `esbuild` from required `dependencies` and runs Rust-based **Rolldown** (`rolldownDepPlugin.ts`, `scan.ts`) for both dev pre-bundling and production builds. The terminal and directory screenshots below were captured on a Vite 7 (esbuild) run, and the text calls out where Vite 8 configuration and internals differ.
{: .prompt-info }

## 1. Why native ESM dev servers still pre-bundle dependencies

As covered in [the native ESM dev server architecture walkthrough](/en/posts/vite-native-esm-architecture/), Vite avoids bundling your application source during development. When the browser opens `index.html` and requests an ES module, the dev server transforms only the files on that active import path. That model keeps startup latency flat even in large repositories, because untouched routes never get compiled. Third-party libraries under `node_modules`, however, break that simple model in two distinct ways.

The first blocker is **CommonJS (CJS) and UMD incompatibility**. Many widely used npm packages—including `react`, `react-dom`, and legacy utility libraries—still publish CommonJS or UMD builds. Browsers execute `<script type="module">` under strict native ESM rules: they parse `import` and `export`, and they have no built-in `require()`, `module.exports`, or `exports` globals. Serving a CJS file directly to the browser fails immediately at evaluation time with a `ReferenceError`, or breaks named imports such as `import { useState } from 'react'`. Before a browser can import those packages, Vite has to analyze their CJS exports statically, wrap them in ESM syntax, and fold nested `require()` calls into a coherent ESM graph.

The second blocker is the **network request waterfall**. Even a pure ESM library can choke the browser if it splits every helper function into its own file for tree-shaking. `lodash-es` is the classic example: a single statement like `import { debounce } from 'lodash-es'` pulls in an entry file that fans out across more than 600 internal modules. Over localhost, browsers still enforce per-origin connection concurrency limits and pay module-graph parsing overhead for every response. The result is a multi-second stall on initial page load and a Network panel flooded with hundreds of tiny requests.

```mermaid
flowchart TD
    B["Browser (Native ESM)"] -->|"1. import lodash-es"| S["Vite Dev Server"]
    S -->|"2. Return lodash.js"| B
    B -->|"3. 600+ chained requests"| W["Network Waterfall"]
    W -->|"With pre-bundling"| P["Single lodash-es.js chunk"]
    P -->|"1 request + immutable cache"| B
```

Dependency pre-bundling is Vite's hybrid answer to both problems. Your own source code stays unbundled and transforms on demand, while stable third-party dependencies get pre-bundled ahead of time into a single ESM file (or a small set of shared chunks). That removes CJS syntax errors, collapses hundreds of module requests into one HTTP round trip, and gives the browser a versioned URL it can cache aggressively across reloads.

## 2. The dependency optimization pipeline from scan to commit

From server boot to a usable cache on disk, Vite runs a five-stage pipeline: **entry discovery, static scanning, Rolldown bundling, atomic cache commit, and runtime re-optimization**. Three files under `packages/vite/src/node/optimizer/` coordinate this lifecycle: `scan.ts`, `index.ts`, and `optimizer.ts`.

```mermaid
flowchart TD
    E["1. computeEntries (Resolve entries)"] --> S["2. rolldownScanPlugin (Scan imports)"]
    S --> B["3. prepareRolldownOptimizerRun (Temp bundle)"]
    B --> M["4. Write _metadata.json + rename commit"]
    M --> C["5. onCrawlEnd / registerMissingImport"]
    C -->|"New dep found"| B
```

When the dev server starts, `createDepsOptimizer()` in `optimizer.ts` runs `init()` and calls `loadCachedDepOptimizationMetadata()` to check whether the existing cache matches the current lockfile and config. If no valid cache exists, `discoverProjectDependencies()` kicks off `scanImports()` (`scan.ts`) in the background. Entry points are computed by `computeEntries()` in strict fallback order:

1. Explicit glob patterns in `optimizeDeps.entries` (resolved via `tinyglobby`)
2. `environment.config.input` or `build.rolldownOptions.input`
3. A default `**/*.html` scan from the project root when neither of the above is set

Once entries are resolved, `prepareRolldownScanner()` attaches `rolldownScanPlugin()` and invokes Rolldown's `scan()`. The scanner reads `.html`, `.vue`, `.svelte`, `.astro`, and `.imba` files (`htmlTypesRE`), extracts `<script>` blocks into virtual modules, and runs Oxc's `transformSync` on TypeScript or JSX code before expanding `import.meta.glob` calls. Whenever the scanner hits a bare specifier inside `node_modules`, it records the resolved entry path in `deps` and marks it external instead of bundling its internals during the scan. At the end of the scan, `orderedDependencies()` sorts keys alphabetically so identical dependency sets always yield the same `browserHash`.

Next, Vite merges the scanned dependencies with any explicit entries in `optimizeDeps.include` and calls `runOptimizeDeps()` in `index.ts`. A notable reliability detail here is **temporary directory staging with an atomic commit**. Rather than deleting `node_modules/.vite/deps` in place, Vite creates a unique sibling directory (`processingCacheDir`), writes a `package.json` containing `{"type": "module"}` so Node treats every generated file as ESM, and runs `prepareRolldownOptimizerRun()`.

Inside that run, Vite flattens nested package IDs with `flattenId()` (turning `react-dom/client` into `react-dom_client.js`) and writes ESM chunks with `sourcemap: 'hidden'` and `entryFileNames: '[name].js'`. For every entry chunk, Vite computes `fileHash = getHash(metadata.hash + file + JSON.stringify(chunk.imports))`. During `commit()`, Vite writes `_metadata.json` inside the temporary directory, renames the old `deps` directory to a temp path, renames `processingCacheDir` into `deps`, and deletes the old temp directory asynchronously with `fsp.rm()`. This **rename-rename-delete** sequence prevents half-written caches if a build errors out or the process exits mid-run.

Static scanning can still miss dependencies introduced by dynamic imports or framework plugins. To avoid unnecessary full-page reloads on cold start, `optimizer.ts` enables `holdUntilCrawlEnd: true` by default. While the browser loads the initial page, Vite waits for static import crawling to settle (`environment.waitForRequestsIdle().then(onCrawlEnd)`) before releasing the post-scan bundle. If crawling uncovers a package the scanner missed, `registerMissingImport()` adds it to `metadata.discovered`; `onCrawlEnd()` then cancels the stale scan result and triggers a single combined re-bundle. After warm-up, any newly discovered runtime dependency is batched over a 100 ms debounce window (`debounceMs = 100`) before triggering `rerun()`.

## 3. Moving from esbuild in Vite 5–7 to Rolldown in Vite 8

In Vite 5 through 7, Go-based `esbuild` made dependency pre-bundling fast, but it left Vite with a **dual-bundler architecture**. Development relied on `esbuild` for dependency pre-bundling and TypeScript/JSX transforms, whereas production builds ran JavaScript-based `Rollup` plus `@rollup/plugin-commonjs`. Because the two bundlers used different AST parsers, CJS interop wrappers, and `exports` resolution edge cases, teams routinely ran into libraries that worked in `vite dev` and broke only after `vite build`. Maintaining separate escape hatches in `optimizeDeps.esbuildOptions` and `build.rollupOptions` added further drift.

**Vite 8 (`v8.4.3`)** eliminates that split by moving dependency scanning, pre-bundling, and production bundling onto **Rolldown** (built in Rust on the Oxc parser and transformer). Checking `packages/vite/package.json` makes the architectural shift concrete:

```json
// packages/vite/package.json (excerpt from vitejs/vite v8.4.3)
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
    "esbuild": {
      "optional": true
    }
  }
}
```

`esbuild` is gone from `dependencies`, replaced by `"rolldown": "~1.4.0"`, and remains only as an optional `peerDependency` for compatibility. Inside `packages/vite/src/node/optimizer/`, the old esbuild plugins are replaced by `rolldownDepPlugin.ts` and `rolldownScanPlugin()`.

`rolldownDepPlugin.ts` implements three targeted behaviors during pre-bundling:

- **`vite:dep-pre-bundle-assets`**: Externalizes non-JS assets and SFC extensions (`externalTypes`, including `.css`, `.scss`, `.wasm`, `.vue`, `.svelte`, `.astro`, `.jsx`, and `.tsx`). When a CommonJS dependency calls `require('./style.css')`, marking it directly external would leave a broken `require()` in browser output. Instead, the plugin routes it through `vite:dep-pre-bundle:external-conversion` to emit an ESM `import` statement before externalizing the resolved path.
- **`vite:dep-pre-bundle`**: Maintains separate `esmPackageCache` and `cjsPackageCache` maps so ESM imports and CJS `require()` calls resolve with their own conditions. Node built-ins externalized for browser compatibility become `module.exports = {}` in production, and an `Object.create(new Proxy({}, ...))` stub in dev that logs a warning when client code reads a property. Its `transform` hook also rewrites static `new URL('./worker.js', import.meta.url)` calls so paths remain valid relative to `node_modules/.vite/deps`.
- **`rolldownCjsExternalPlugin`**: Active when `platform === 'browser'` and `optimizeDeps.exclude` is non-empty. If a pre-bundled CJS package calls `require()` on an excluded package, Rolldown cannot leave `require()` intact for the browser; this plugin inserts a `vite:cjs-external-facade` virtual module (`import * as m from ...; module.exports = { ...m };`) so the excluded dependency loads through native ESM.

Interop detection also runs on the updated toolchain. `extractExportsData()` in `index.ts` parses each dependency entry with `es-module-lexer` first, falling back to `transformWithOxc()` when JSX or TypeScript syntax appears in a package entry. `needsInterop()` then flags a dependency when its source has no ESM syntax (`!hasModuleSyntax`), or when a peer dependency's `require()` collapses an ESM entry's multiple exports into a single `default` export chunk (`isSingleDefaultExport`).

| Dimension | Vite 5–7 (Dual Bundler) | Vite 8 (`v8.4.3`, Unified Rolldown) |
| :--- | :--- | :--- |
| **Dev pre-bundling engine** | Go-based `esbuild` (`esbuildDepPlugin`) | Rust-based `rolldown@~1.4.0` (`rolldownDepPlugin.ts`) |
| **Dependency scanner** | `esbuild`-backed scanner | `rolldown` `scan()` + `rolldownScanPlugin` + Oxc |
| **Production bundler** | JS-based `Rollup` | Rust-based `rolldown` (same core as dev) |
| **Optimizer config escape hatch** | `optimizeDeps.esbuildOptions` | `optimizeDeps.rolldownOptions` (`esbuildOptions` deprecated) |
| **JSX/TS parse fallback** | `esbuild` loader | Oxc `transformWithOxc` / `transformSync` |
| **CJS interop parity** | esbuild vs Rollup mismatches possible | Shared Rolldown CJS handling across dev and build |

## 4. Disk cache layout in `_metadata.json` and hash invalidation

Pre-bundled output lives under `node_modules/.vite/deps` by default (configurable via `cacheDir`). Whenever a package appears stale or fails to pick up a local change, inspecting that directory and `_metadata.json` immediately shows what Vite bundled and which hash inputs kept the cache alive.

![Optimized Vite dependency files and metadata in node_modules/.vite/deps](/assets/images/2026-08-05/vite-node-modules-deps-cache-inspection.png)
_Figure 1. Output files and `_metadata.json` hashes inside `node_modules/.vite/deps`, captured on a Vite 7 (esbuild) run._

The metadata schema remains consistent in Vite 8. Entry bundles sit under `optimized`, while shared internal chunks and dynamic entries sit under `chunks`:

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

Four functions in `index.ts` control cache invalidation: `getLockfileHash()`, `getConfigHash()`, `getDepHash()`, and `getOptimizedBrowserHash()`.

1. **`lockfileHash` (`getLockfileHash`)**: Looks up the active package manager lockfile from the project root—checking `node_modules/.pnpm/lock.yaml`, `node_modules/.package-lock.json`, `node_modules/.yarn-state.yml`, `bun.lock`, `.rush/temp/shrinkwrap-deps.json`, and falling back to `yarn.lock`. For managers that do not embed patch hashes directly in the lockfile (such as npm, bun, and Yarn PnP), Vite also scans `patches/` (or `.yarn/patches/`) and appends each `.patch` file's name and `mtimeMs` so in-place patch edits invalidate the cache.
2. **`configHash` (`getConfigHash`)**: Serializes only the Vite config fields that can alter pre-bundled output: `NODE_ENV` or `config.mode` (unless `keepProcessEnv` is true), `root`, `tsconfig`, `resolve`, `assetsInclude`, plugin names, sorted and deduplicated `optimizeDeps.include`/`exclude`, `optimizeDeps.rolldownOptions` (excluding logging callbacks), and `optimizeDepsPluginNames`.
3. **`hash` (`getDepHash`)**: Combines the two via `getHash(lockfileHash + configHash)`. On startup, `loadCachedDepOptimizationMetadata()` compares both hashes against `_metadata.json`; if either differs, Vite deletes the old cache directory and re-runs optimization.
4. **`browserHash` (`getOptimizedBrowserHash`)**: Computes `getHash(hash + JSON.stringify(deps) + timestamp)`. Even when lockfile and config hashes stay identical, discovering a new dependency at runtime changes the `deps` map and produces a fresh `browserHash` for browser URLs.

That hash design explains a common local-development trap: editing a package linked via `npm link` or `pnpm link`, or patching a file directly inside `node_modules`, leaves both `lockfileHash` and `configHash` untouched. Vite skips re-bundling and keeps serving the old copy. Running Vite with `--force` clears the disk cache, and pairing it with `--debug deps` prints the exact scan, hash, and bundle timings.

```bash
# Clear .vite/deps and print dependency scan and optimization debug logs
pnpm vite --force --debug deps
```

![Vite terminal output after forcing dependency re-optimization](/assets/images/2026-08-05/vite-esbuild-pre-bundling-terminal-log.png)
_Figure 2. Forced re-optimization output (`--force --debug deps`) rebuilding four packages in 17.82 ms on a Vite 7 (esbuild) run._

With `--debug deps` enabled, Vite logs explicit messages such as `Re-optimizing dependencies because lockfile has changed`, `Hash is consistent. Skipping. Use --force to override.`, and `Dependencies bundled in ...ms`. Checking those lines removes all guesswork about whether a cache hit or invalidation happened.

## 5. Browser immutable HTTP caching and runtime re-optimization

The disk cache prevents Vite from re-bundling on restart, while **immutable HTTP caching** removes network latency in the browser. Vite splits HTTP cache headers into two distinct tiers.

Application source files (`/src/App.tsx`, CSS modules, and local utilities) are served with `Cache-Control: no-cache` and an `ETag`, so the browser validates them via conditional `304 Not Modified` checks on reload. Pre-bundled dependencies under `node_modules/.vite/deps/`, by contrast, receive a versioned query string (`?v=<browserHash>`) from `depsOptimizer.getOptimizedDepId()` and return long-lived immutable headers:

```http
HTTP/1.1 200 OK
Content-Type: application/javascript
Cache-Control: max-age=31536000, immutable
ETag: W/"8c5a21ef"
```

Because `immutable` tells the browser that a given URL will never mutate, reloads skip even `If-None-Match` validation requests. After the first page load, dozens of third-party bundles resolve straight from the browser cache in near-zero milliseconds.

When you navigate to a lazy-loaded route and hit a dependency the initial scanner missed, `optimizer.ts` coordinates runtime re-optimization without breaking in-flight requests:

1. Import analysis encounters an unoptimized bare specifier and calls `registerMissingImport(id, resolved)`.
2. Vite attaches a `processing` Promise to the new entry so the browser request waits cleanly while `debouncedProcessing()` collects any other newly discovered imports over `debounceMs` (100 ms) before calling `runOptimizer()`.
3. After Rolldown finishes the re-bundle, Vite evaluates **`needsReload`** instead of blindly refreshing the page. A reload is required only if:
   - `needsInteropMismatch` is non-empty (initial interop assumption diverged from the bundled output),
   - `metadata.hash` changed, or
   - Any previously optimized dependency's `fileHash` changed (for example, when adding a new entry reshuffled shared chunks).
4. If every existing dependency kept the same `fileHash`, Vite preserves the existing `browserHash`, commits the new entry, and resolves the waiting Promise. The browser loads the new module without losing component state.
5. If shared chunks shifted and `needsReload` is true, Vite calls `environment.moduleGraph.invalidateAll()` and pushes `{ type: 'full-reload', path: '*' }` over WebSocket so the browser reloads all modules under the new `?v=<browserHash>`.

When a package still looks outdated in the browser, compare the `?v=` query parameter in DevTools' Network panel against `browserHash` in `_metadata.json`. A mismatch points to browser or service-worker caching; matching hashes with old code point to a stale `.vite/deps` disk cache. Also remember that enabling `Disable cache` in DevTools bypasses `immutable` headers and forces every pre-bundled dependency to re-download on each reload, which skews perceived startup speed.

## 6. Configuring `optimizeDeps` and when not to pre-bundle

Automatic scanning covers most applications out of the box. Explicit `optimizeDeps` configuration becomes necessary once you introduce dynamic import patterns, nested CommonJS packages, or monorepo workspace packages. In Vite 8, `optimizeDeps.esbuildOptions` is marked `@deprecated` in favor of `optimizeDeps.rolldownOptions`.

```typescript
// vite.config.ts (Vite 8)
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';

export default defineConfig({
  plugins: [react()],
  optimizeDeps: {
    // 1. Pre-bundle dynamic imports or nested CJS dependencies missed by scanning
    include: [
      'lodash-es',
      'dayjs/plugin/utc',
      'dayjs/plugin/timezone',
      // Use '>' syntax to target a nested CJS dep inside an ESM wrapper
      'my-esm-wrapper > legacy-cjs-dep',
    ],

    // 2. Keep editable monorepo ESM packages or Vite-plugin-dependent packages out of cache
    exclude: [
      '@my-org/shared-ui',
    ],

    // 3. Vite 8 Rolldown optimizer options (replaces deprecated esbuildOptions)
    rolldownOptions: {
      transform: {
        target: 'es2022',
        define: {
          global: 'globalThis',
        },
      },
    },

    // 4. Keep default crawl-end hold to reduce cold-start full reloads
    holdUntilCrawlEnd: true,
  },
});
```

Use the matrix below to match specific symptoms to the right `optimizeDeps` knob:

| Symptom or Scenario | Recommended Option | Effect and Trade-off |
| :--- | :--- | :--- |
| Navigating to lazy routes triggers `optimized dependencies changed. reloading` | `include: ['pkg-name']` | Pre-bundles at startup and removes runtime reloads; slightly larger initial bundle set |
| An ESM wrapper fails at runtime due to an internal CJS dependency | `include: ['esm-pkg > cjs-dep']` | Resolves and converts the nested CJS module explicitly |
| Edits to a local workspace package don't trigger HMR | `exclude: ['@org/pkg']` | Skips pre-bundling so Vite serves it as live source; requires valid ESM output |
| Cold start logs repeated `Mixed ESM and CJS detected` warnings | `needsInterop: ['pkg-name']` | Forces interop on the first pass, avoiding a re-bundle and reload |
| Need custom target, `define`, or optimizer plugins in Vite 8 | `rolldownOptions` | Passes native options to Rolldown; migrate off deprecated `esbuildOptions` |
| Fixed dependency list where you want zero cold-start scan overhead | `noDiscovery: true` + full `include` | Skips scanning completely; any unlisted CJS dependency fails immediately at runtime |

Knowing **when not to pre-bundle** is just as important as knowing how to include packages. First, in [a pnpm workspaces monorepo setup](/en/posts/vite-pnpm-workspaces-monorepo-setup/), internal packages that you edit alongside the app shouldn't be locked inside `.vite/deps`. If a workspace package already emits pure ESM, add it to `exclude` so changes flow straight through Vite's HMR graph. Second, avoid pre-bundling libraries that rely on `import.meta.glob`, virtual modules (`virtual:*`), or custom Vite dev plugins, because optimizer runs use an isolated Rolldown pipeline rather than the full dev plugin container. Third, component libraries that ship uncompiled `.vue` or `.svelte` single-file components—or raw preprocessor stylesheets—should stay in `exclude` so Vite's main dev pipeline compiles them properly.

## 7. Production caveats and practical checklist

Dependency pre-bundling usually stays invisible until a repository grows or upgrades to Vite 8. Three operational pitfalls show up most often in practice.

> **Warning: Dual-instance singletons from `optimizeDeps.exclude`**
> Putting a singleton library such as `react` or a state-management store into `exclude` while another pre-bundled third-party package imports it can load two separate module instances in the browser. Likewise, enabling `optimizeDeps.ignoreOutdatedRequests: true` lets old and new chunk versions coexist in memory, creating subtle state bugs; leave it at its default `false`.
{: .prompt-warning }

A second pitfall is **chained cold-start reload loops**. If conditional imports across several components load asynchronously after the initial crawl finishes, Vite can trigger repeated 100 ms debounced re-bundles and full-page reloads. Whenever the terminal prints `tip: consider adding ... to optimizeDeps.include to avoid a full page reload during cold start`, pin those packages in `optimizeDeps.include` to eliminate the loop.

A third pitfall surfaces during **Vite 8 upgrades and dev-to-prod verification**. Moving from `esbuild` + `Rollup` to a unified `Rolldown` core closes the CJS interop gap, yet development serving and production builds still follow different lifecycles for tree-shaking, code splitting, and plugin hooks. Replace deprecated `optimizeDeps.esbuildOptions` with `optimizeDeps.rolldownOptions`, and run `vite build` followed by `vite preview` whenever you adjust `include`, `exclude`, or `needsInterop` for a tricky dependency.

Before closing out a dependency optimization change, walk through these five checks:

- [ ] **Verify cache invalidation causes**: Run `pnpm vite --debug deps` to confirm whether `lockfileHash` or `configHash` triggered a cache hit or rebuild.
- [ ] **Cross-check `?v=` hashes**: When debugging a stale package, compare the Network tab's `?v=<browserHash>` against `node_modules/.vite/deps/_metadata.json`.
- [ ] **Clear cold-start reload warnings**: Add any packages flagged by Vite's `optimizeDeps.include` tip or `Mixed ESM and CJS detected` warning to `vite.config.ts`.
- [ ] **Separate workspace ESM from nested CJS**: Keep frequently edited ESM workspace packages and uncompiled SFC libraries in `exclude`, and add only their nested CJS dependencies to `include`.
- [ ] **Migrate to `rolldownOptions` and smoke-test builds**: Remove deprecated `esbuildOptions` in Vite 8 and verify the final bundle with `vite build` and `vite preview`.

### References

{% linkpreview "https://vite.dev/guide/dep-pre-bundling.html" %}

{% linkpreview "https://vite.dev/config/dep-optimization-options.html" %}
