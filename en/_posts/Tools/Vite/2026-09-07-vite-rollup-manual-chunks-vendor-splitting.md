---
title: "Splitting Vite vendor chunks with manualChunks and Rolldown"
description: "Compare Rollup manualChunks and Vite 8 Rolldown codeSplitting to improve cache reuse, avoid circular chunk errors, and prevent over-fragmentation."
date: 2026-09-07 12:00:00 +0900
tags: [vite, rollup, code-splitting, caching, performance]
alt_url: /posts/vite-rollup-manual-chunks-vendor-splitting/
mermaid: true
---

> When application code and third-party dependencies ship in one entry bundle, a one-line UI edit invalidates hundreds of kilobytes of cached vendor code. This guide inspects `vitejs/vite` `v8.4.3` (`rolldown@~1.4.0`) to explain how Vite triggers chunk warnings, how Rollup `manualChunks` compares to Vite 8 `output.codeSplitting`, and how to avoid circular chunk errors and over-fragmentation.

> Source references in this post come from `vitejs/vite` `v8.4.3` (`rolldown@~1.4.0`). The examples cover both Vite 7 (Rollup) compatible setups and Vite 8 (Rolldown) native configuration.
{: .prompt-info }

## 1. What triggers the 500 kB chunk warning and why it hurts caching

Once a Vite application grows past a few screens without explicit code splitting, production builds print a warning that most teams see early on. Many developers silence it by bumping `chunkSizeWarningLimit`, but the message is an early signal that the client bundle is carrying too much transfer and parse cost in a single file.

```text
(!) Some chunks are larger than 500 kB after minification. Consider:
- Using dynamic import() to code-split the application
- Use build.rollupOptions.output.manualChunks to improve chunking
```

![Build warning showing a single Vite entry chunk larger than 1.4 MB](/assets/images/2026-09-07/vite-build-vendor-splitting-large-warning.png)
_Figure 1. Sample production build output where application code and vendor packages land in a single entry chunk over 1.4 MB._

Vite's source code shows the exact conditions behind that warning. In `packages/vite/src/node/build.ts`, the default `chunkSizeWarningLimit` is `500` (measured in kB after minification). In `packages/vite/src/node/plugins/reporter.ts`, Vite passes `chunkLimit` and `warnLargeChunks` to `nativeReporterPlugin`, and sets `warnLargeChunks` only when `env.config.build.minify && !env.config.build.lib && env.config.consumer === 'client'`. Library builds, SSR server bundles, and unminified debug builds skip the check. The warning fires strictly when a minified browser chunk crosses 500 kB.

A single oversized entry bundle creates two distinct production costs. First, it delays the initial render path. Even if a visitor only opens a login form or landing screen, the browser still downloads, parses, and compiles chart engines, rich-text editors, and admin widgets bundled into that entry file. Both network transfer time and main-thread JavaScript evaluation stretch out, hurting FCP and LCP together.

Second, it breaks long-term browser caching. By default, Vite emits hashed filenames under `assets/[name]-[hash].js`. When your CDN or web server sends `Cache-Control: public, max-age=31536000, immutable` for those files, returning visitors load unchanged scripts straight from disk cache without a network revalidation round trip. If React and your UI component library sit inside the same file as daily application commits, changing a single button label changes the entry hash and forces every returning user to download more than a megabyte of unchanged vendor code again.

There is also a subtler caching issue called cascading hash invalidation. Even after you split vendor chunks, an entry or parent chunk that embeds a child chunk's hashed filename in its static `import` specifier changes its own content hash whenever that child chunk rebuilds. That is why Vite 8 (`v8.4.3`) exposes an experimental `chunkImportMap?: boolean` option (default `false`) in `packages/vite/src/node/build.ts`, offloading chunk-to-filename resolution to a browser Import Map so leaf hash changes stop rippling upward. Good chunk splitting is not about making a CLI warning disappear; it is about aligning bundle boundaries with how often code actually changes.

## 2. Balancing browser cache lifetimes against chunk fragmentation

The right boundary for vendor splitting is change frequency and route scope, not raw file size alone. Core framework packages that every route needs and that upgrade once a quarter have a very different cache lifetime than a charting engine used on one analytics tab or business logic deployed three times a day.

```mermaid
flowchart TD
    A["Single bundle index-D8x2aQ.js (1.4 MB)"] -->|"One-line app edit"| B["Full 1.4 MB cache invalidated"]
    C["Split by change frequency"] --> D["vendor-react (138 kB) stays cached"]
    C --> E["vendor-ui (242 kB) stays cached"]
    C --> F["Only index-[hash].js (145 kB) re-downloads"]
```

When you separate modules along those boundaries, routine feature releases only invalidate the application entry and whichever lazy route chunks actually changed. Stable vendor files keep their hashes and stay warm in the browser's disk cache across deployments.

That does not mean smaller chunks are always faster. HTTP/2 and HTTP/3 multiplexing allow the browser to fetch multiple assets in parallel over one connection, so developers sometimes assume splitting every package into its own file is free. In practice, over-fragmentation introduces measurable overhead in three places.

First, compression ratios degrade. Both Gzip and Brotli build back-reference dictionaries from repeated tokens inside a single stream. Splitting one 250 kB chunk into twenty 12 kB files forces twenty separate compression headers and smaller dictionaries, which often increases total transferred bytes. Second, module graph linking gets heavier. The browser has to process HTTP headers, parse each ES module record, and resolve cross-chunk imports. If deep dependency chains lack `<link rel="modulepreload">` hints, the browser discovers nested imports late and stalls on extra network round trips. Third, managing dozens of tiny vendor chunks makes dependency cycles much easier to trigger by accident.

Because of those costs, you should skip manual vendor splitting in two common cases:

- Small apps or marketing sites whose total minified client JS stays under 200–300 kB: a single entry plus route-level dynamic `import()` usually beats custom vendor rules on both request count and compressed size.
- Per-package chunking (emitting one file for every folder under `node_modules`): generating dozens or hundreds of tiny scripts adds header overhead, hurts Brotli efficiency, and slows down initial module evaluation even over HTTP/2.

In most medium-to-large SPAs, keeping 2 to 4 stable vendor groups for the critical path and targeting at least 30–50 kB (uncompressed) per manual chunk gives the best balance between repeat-visit cache reuse and clean network waterfalls.

## 3. Rollup manualChunks object map versus callback behavior

In Vite 7 and earlier Rollup-based builds, `build.rollupOptions.output.manualChunks` accepted either a static object map or a callback function. Both assign modules to named chunks, yet they resolve dependencies differently and behave very differently when you upgrade to Vite 8.

```typescript
// vite.config.ts (Vite 7 / Rollup object form — removed in Vite 8)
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

The object form maps chunk names to arrays of module IDs. It looks concise, but Rollup also pulls static transitive dependencies of those listed modules into the same chunk unless another rule claims them. When two unrelated libraries share an internal helper package, an object map can quietly pull shared code into an unexpected group or create cross-chunk cycles. More importantly, Vite 8's Rolldown bundler drops object-form `manualChunks` entirely, so keeping it becomes a hard blocker during migration.

The callback form, `manualChunks(id, { getModuleInfo })`, inspects each resolved module ID and either returns a chunk name or returns `undefined` to let the bundler's default chunking algorithm place the module.

| Dimension | Object map (`Record<string, string[]>`) | Callback (`(id, meta) => string \| void`) | Vite 8 `codeSplitting.groups` |
| :--- | :--- | :--- | :--- |
| **Package family matching** | Must list every package name manually | Matches scopes and families with regexes | Declarative `test` regex/fn with `priority` |
| **Transitive dependencies** | Implicitly pulls child dependencies in | Explicit inclusion or fallback via `id` | Size bounds (`minSize`, `maxSize`) + priority |
| **pnpm / monorepo paths** | Fragile with nested virtual stores | Needs `.pnpm/` and OS slash normalization | Consistent `[/\\]` regex matching |
| **Vite 8 (Rolldown) status** | **Removed (unsupported)** | Backward-compatible (JS callback FFI cost) | **Recommended native API** |

When writing callback rules or regexes, two path edge cases trip up teams repeatedly. The first is path separators. macOS and Linux emit forward slashes (`/`), while Windows local environments or CI runners emit backslashes (`\`). Matching `id.includes('/react/')` silently misses modules on Windows unless you normalize `\` to `/` first or match `[/\\]`. The second is pnpm's symlinked store layout. Under pnpm, resolved paths look like `node_modules/.pnpm/react-dom@19.x.x_react@19.x.x/node_modules/react-dom/...`. If your check uses a loose substring like `id.includes('react')`, unrelated packages such as `react-icons` or `react-hook-form` end up inside `vendor-react` and bloat the core chunk.

## 4. Avoiding circular chunk ReferenceErrors and broken lazy routes

A classic failure right after introducing custom vendor chunks is a blank white screen in `vite preview` accompanied by a build warning and a runtime initialization error:

```text
(!) Circular dependency:
vendor-react -> vendor-ui -> vendor-react
```

```text
Uncaught ReferenceError: Cannot access 'X' before initialization
```

This bug almost never appears in `vite dev` because the dev server evaluates each ES module individually on demand. In a production build, manual chunk grouping collapses many modules into a few chunk files and rewrites the inter-chunk evaluation order. If a module in `vendor-react` imports a helper that landed in `vendor-ui`, while `vendor-ui` imports React symbols from `vendor-react`, the two chunks form a cycle. ES module live bindings allow circular imports syntactically, but if top-level code in one chunk reads a `const` or `class` export from the other chunk before that declaration finishes executing, the JavaScript engine hits the Temporal Dead Zone (TDZ) and throws a `ReferenceError`.

Three rules prevent almost all of these runtime failures:

1. **Keep tightly coupled package families in one chunk.** Packages such as `react`, `react-dom`, and `scheduler` share internal state and initialization assumptions; splitting them across different chunks invites TDZ failures. Apply the same rule to pairs like `@tanstack/react-query` with `@tanstack/query-core`, or `echarts` with `zrender`.
2. **Avoid catch-all `return 'vendor'` fallbacks.** Dumping every remaining `node_modules` module into one generic `vendor-libs` chunk is the most common source of circular chunk dependencies. Group only the few stable families you actually want pinned, and return `undefined` for everything else so Rollup or Rolldown can place shared modules cleanly based on the real dependency graph.
3. **Never pull route-only libraries into global vendor chunks.** If a heavy editor or charting package is imported only inside a lazy admin route, matching it in a broad vendor rule can attach that chunk to the static dependency graph and erase the lazy-loading benefit. Coordinate vendor grouping with route boundaries as covered in [Vite dynamic import route splitting](/en/posts/vite-dynamic-import-route-splitting/) so heavy widgets stay off the initial page load.

> Adding a catch-all `return 'vendor'` branch at the end of `manualChunks` frequently merges lazy-route libraries into a shared chunk or creates cycles with framework chunks, triggering runtime TDZ errors that never show up in `vite dev`.
{: .prompt-warning }

## 5. Production manualChunks setup and verifying build output

Putting those rules together gives a Vite 7 compatible callback configuration that handles Windows and POSIX separators, matches pnpm's nested `node_modules` boundaries safely, and leaves ungrouped dependencies to the bundler's default strategy.

```typescript
// vite.config.ts (Vite 7 / Rollup compatible callback setup)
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
          // Normalize Windows backslashes before matching
          const normalizedId = id.replace(/\\/g, '/');
          if (!normalizedId.includes('/node_modules/')) {
            return;
          }

          if (REACT_CORE_RE.test(normalizedId)) {
            return 'vendor-react';
          }
          if (CHARTS_RE.test(normalizedId)) {
            return 'vendor-charts';
          }
          if (UI_RE.test(normalizedId)) {
            return 'vendor-ui';
          }
          if (UTILS_RE.test(normalizedId)) {
            return 'vendor-utils';
          }

          // Delegate remaining dependencies to the bundler's default strategy
          return;
        },
      },
    },
  },
});
```

Notice how `/\/node_modules\/<pkg>\//` works consistently across npm, Yarn, and pnpm. Even inside pnpm's `.pnpm` directory, the resolved path ends with `/node_modules/<pkg>/...`, so anchoring on `/node_modules/` plus the trailing slash prevents accidental partial matches.

Running `pnpm build` on a sample React dashboard with these boundaries produces the split output below.

![Vite build that emits separate React, UI, charts, utilities, and application chunks](/assets/images/2026-09-07/vite-build-manualchunks-optimized-chunks.png)
_Figure 2. Sample production build output after separating React core, UI components, charts, utilities, and the application entry._

| Output chunk | Minified size | Gzip size | Role and change frequency |
| :--- | :---: | :---: | :--- |
| `vendor-react-C8k2.js` | 138.42 kB | 44.18 kB | React core and router (changes rarely) |
| `vendor-ui-B5m1.js` | 242.11 kB | 68.40 kB | UI component library (changes occasionally) |
| `vendor-charts-F3x9.js` | 312.80 kB | 89.15 kB | Dashboard charts (changes with chart features) |
| `vendor-utils-A9q4.js` | 84.22 kB | 24.10 kB | Shared utilities and HTTP client (changes rarely) |
| `index-E7d1.js` | 145.29 kB | 39.75 kB | Application business logic (changes every release) |

The 1.4 MB monolithic entry is gone, and `index-E7d1.js` drops to 145.29 kB (39.75 kB gzipped). Still, a green build log alone does not prove your optimization worked. Verify three things before shipping.

First, sum the files actually fetched on the home route. If the landing page statically imports `vendor-react`, `vendor-ui`, and `vendor-utils`, a first-time visitor downloads all four files combined. Open `dist/index.html` and check that route-specific chunks like `vendor-charts` do not appear in top-level `<script>` or `<link rel="modulepreload">` tags unless the initial route truly renders them.

Second, test repeat-visit hash stability directly. Make a small edit to an application component, run `pnpm build` a second time, and compare filenames in `dist/assets/`. Only `index-[hash].js` (and any directly edited route chunk) should get a new hash; `vendor-react`, `vendor-ui`, and `vendor-utils` should keep the exact same hashes.

Third, inspect what actually landed inside each chunk. Unexpected locale packs or polyfills can silently inflate a vendor file. Walk through the emitted chunk treemap using the workflow in [auditing Vite bundles and tree shaking with a visualizer](/en/posts/vite-bundle-visualizer-tree-shaking-audit/) to confirm each chunk holds only what you intended.

## 6. How Vite 8 moves to rolldownOptions and output.codeSplitting

Vite 8 replaces Rollup with Rolldown (`rolldown@~1.4.0` in `vitejs/vite` `v8.4.3`), a Rust-based bundler. That switch changes not only build speed, but also how Vite wires up bundler configuration and chunk splitting under the hood.

In `packages/vite/src/node/build.ts` (lines 195–209), `BuildEnvironmentOptions` marks `rollupOptions` as `@deprecated` and promotes `rolldownOptions` as the primary option:

```typescript
// packages/vite/src/node/build.ts (excerpt from vitejs/vite v8.4.3)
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

The compatibility layer in `packages/vite/src/node/utils.ts` (lines 1543–1564) explains an easy-to-miss migration trap. During config resolution (`build.ts` lines 468 and 524), Vite calls `setupRollupOptionCompat`, which executes `buildConfig.rolldownOptions ??= buildConfig.rollupOptions` and then defines a getter/setter proxy on `rollupOptions` pointing to `rolldownOptions`. As the source comment notes, if both `rollupOptions` and `rolldownOptions` are defined at the same time—for instance, when your config uses `rolldownOptions` while a third-party plugin still injects `rollupOptions`—the `rollupOptions` value is ignored in favor of `rolldownOptions`. Vite's `hasBothRollupOptionsAndRolldownOptions` helper (`utils.ts` lines 1582–1597) checks specifically for this conflict. When upgrading to Vite 8, migrate every config block and internal plugin to `build.rolldownOptions` so nothing gets silently dropped.

Output chunking is also wired around Rolldown's native `codeSplitting` field in `packages/vite/src/node/build.ts` (lines 792–800). Vite automatically sets `codeSplitting: false` for `umd` or `iife` outputs and single-entry WebWorker SSR builds, while passing your `output.codeSplitting` configuration through for standard ES module browser builds.

Although Rolldown still accepts a callback-form `manualChunks(id)` for backward compatibility, calling a JavaScript function from Rust for every module crosses the JS–Rust FFI boundary repeatedly and gives back part of Rolldown's speed advantage on large graphs. Vite 8 recommends declarative `output.codeSplitting.groups`, where Rust evaluates regex tests, priorities, and size constraints directly.

```typescript
// vite.config.ts (Vite 8 / Rolldown native codeSplitting)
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

`codeSplitting.groups` follows a model similar to Webpack's `splitChunks.cacheGroups`. Higher `priority` values claim matching modules first, making overlapping rules deterministic, while `minSize` and `maxSize` prevent tiny fragments or oversized buckets without extra imperative code. One detail to watch during migration: if an `output` block sets both `codeSplitting` and `manualChunks`, Rolldown prints a warning and ignores `manualChunks`, so remove the legacy callback completely once you switch.

## 7. Production caveats and a rollout checklist

A clean local build is only half the work; production caching and rolling deployments can still break chunk loading if server headers and asset retention are out of sync.

First, pair hashed filenames with the right HTTP cache headers. Serve files under `dist/assets/*` with `Cache-Control: public, max-age=31536000, immutable` so browsers skip revalidation, and serve `index.html` with `Cache-Control: no-cache` so clients always fetch the latest entry manifest after a release. Caching `index.html` aggressively causes returning users to request old hashed chunks that no longer exist on the server.

Second, plan for in-flight tabs during deployments. A user who opened the app ten minutes before a release still holds the previous `index.html` in memory. When they click into a lazy route, the browser requests a chunk hash from the prior build. Retaining previous `assets/` files in your CDN or object storage for a grace window—and listening for Vite's `vite:preloadError` event to recover gracefully—prevents sudden navigation errors during rollouts.

Before merging a vendor-splitting change or migrating to Vite 8, run through this checklist:

- **Fix the root cause before raising limits**: Check that heavy routes already use dynamic `import()` and that no admin-only library is statically imported into the entry before touching `chunkSizeWarningLimit`.
- **Consolidate on `build.rolldownOptions` in Vite 8**: Remove object-form `manualChunks`, eliminate dual `rollupOptions` + `rolldownOptions` blocks, and avoid mixing `manualChunks` with `codeSplitting` in the same output.
- **Verify zero circular chunk crashes**: Inspect build logs for `Circular dependency` warnings, skip catch-all `vendor` fallbacks, and click through the built app under `vite preview` to catch TDZ `ReferenceError` bugs before deployment.
- **Check hash stability across two builds**: Edit one application component, rebuild, and confirm that stable vendor chunk hashes did not change.
- **Audit initial transfer and request count**: Inspect the browser DevTools Network tab on a cold load to verify total compressed bytes and make sure you did not introduce dozens of tiny chunks.

### References

{% linkpreview "https://vite.dev/config/build-options.html" %}

{% linkpreview "https://vite.dev/guide/migration.html" %}

{% linkpreview "https://rolldown.rs/in-depth/manual-code-splitting" %}

{% linkpreview "https://rollupjs.org/configuration-options/#output-manualchunks" %}
