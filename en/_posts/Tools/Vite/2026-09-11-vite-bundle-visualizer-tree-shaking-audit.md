---
title: "Auditing Vite bundle size and Rolldown tree shaking"
description: "Inspect Vite 8 native build reporting, wire rollup-plugin-visualizer into rolldownOptions, fix broken tree shaking, and enforce CI bundle budgets."
date: 2026-09-11 12:00:00 +0900
tags: [vite, rollup, performance, build-tools]
alt_url: /posts/vite-bundle-visualizer-tree-shaking-audit/
mermaid: true
---

> Total chunk sizes tell you that a production bundle grew, not which dependency pulled dead code into the graph. This post traces how Vite 8 (`v8.4.3`, `rolldown@~1.4.0`) reports build sizes, wires `rollup-plugin-visualizer` through `rolldownOptions.plugins`, evaluates `sideEffects` and `/*#__PURE__*/` hints during static tree shaking, and pairs on-demand treemaps with automated CI bundle budgets.

> The Vite internals in this post reference `vitejs/vite` v8.4.3 (`packages/vite/src/node/build.ts` and `packages/vite/src/node/plugins/reporter.ts`) paired with `rolldown@~1.4.0`.
{: .prompt-info }

---

## 1. Bundle size metrics and Vite 8 native build reporting

Before you cut bytes from a frontend bundle, decide which size metric corresponds to the bottleneck you're actually trying to fix. The same JavaScript output yields three distinct numbers, and each measures a different cost in the delivery and execution pipeline.

- **Stat size** adds up the raw source bytes of input modules before bundling, tree shaking, or minification. It gives a rough sense of how much source a package carries into the module graph, though it overstates what reaches the browser.
- **Parsed size** measures the emitted JavaScript after Rolldown strips unused exports and minifies syntax. Once the browser decompresses the response, V8 or JavaScriptCore still has to parse, compile, and allocate memory for every byte of this output.
- **Gzip and Brotli size** estimate the compressed payload sent across the network. They determine download transfer time over constrained connections, not main-thread parse time.

A dependency with repetitive patterns can compress down to 25 kB over Gzip while leaving 250 kB of parsed JavaScript on the client. On mid-range mobile hardware, parsing and evaluating that uncompressed script often delays interaction more than the network transfer itself. That's why I compare both parsed and compressed sizes across equivalent builds instead of looking at Gzip alone.

Vite 8 prints a baseline summary at the end of every production build through `packages/vite/src/node/plugins/reporter.ts`. In that file, `buildReporterPlugin(config)` wraps `viteReporterPlugin` from `rolldown/experimental` inside `perEnvironmentPlugin('native:reporter', ...)` so each build environment reports its own assets.

```typescript
// packages/vite/src/node/plugins/reporter.ts (Vite v8.4.3 excerpt)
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

Four defaults in `reporter.ts` and `packages/vite/src/node/build.ts` matter when you read CI logs or chase missing warnings. First, `tty` checks `process.stdout.isTTY && !process.env.CI`, so CI runners automatically drop live progress redraws and emit clean line-oriented logs. Second, `_buildEnvironmentOptionsDefaults` sets `chunkSizeWarningLimit: 500` (500 kB of uncompressed emitted JS) and `reportCompressedSize: true`. Third, `warnLargeChunks` only triggers when `minify` is enabled, `build.lib` is falsy, and `consumer === 'client'`. That means SSR builds, library builds, and unminified debug builds stay silent even when a chunk crosses 500 kB. Fourth, turning off `reportCompressedSize` to speed up large builds removes the Gzip column altogether, leaving you without transfer-size visibility unless another step computes it.

More importantly, the native reporter stops at **chunk totals**. Knowing that `index-xxxx.js` weighs 420 kB doesn't tell you whether a single CommonJS package accounts for half of it or why an unused helper survived. To inspect module-level ownership inside each chunk, you need a bundle visualizer plugged into the output phase.

---

## 2. Wiring rollup-plugin-visualizer into Vite 8 builds

Vite 8 replaced Rollup with Rust-based Rolldown (`rolldown@~1.4.0`) for production bundling. In `packages/vite/src/node/build.ts`, `build.rollupOptions` is now marked `@deprecated Use rolldownOptions instead.` and bridged via `setupRollupOptionCompat(merged)` so older configs keep working while `build.rolldownOptions` serves as the canonical surface. Client builds also default to `'oxc'` for minification (`minify: consumer === 'server' || isBundledDev ? false : 'oxc'`).

`resolveBuildPlugins(config)` splits build plugins into `pre` and `post` stages. In the `pre` stage, `perEnvironmentPlugin('vite:rollup-options-plugins', ...)` flattens `environment.config.build.rolldownOptions.plugins` with `asyncFlatten` and injects them into the environment plugin list. Vite then invokes `rolldown(rolldownOptions)` and runs `bundle.write(output)` or `bundle.generate(output)`, finishing with `post` plugins such as `buildImportAnalysisPlugin`, optional `terserPlugin`, `manifestPlugin`, and `buildReporterPlugin`.

`rollup-plugin-visualizer` hooks into the Rollup-compatible `generateBundle` lifecycle hook and walks every `OutputChunk` in `OutputBundle`, reading `chunk.modules` (`renderedLength` and `originalLength`) to attribute bytes back to source modules. Vite 8 preserves JS-side access to `chunk.modules` (`ChunkMetadata` keeps `__modules: chunk.modules`), so `rollup-plugin-visualizer` works inside `build.rolldownOptions.plugins` without requiring a custom adapter.

Running a visualizer on every local or production build wastes time and risks leaking internal file paths. Instead, gate both the plugin and source maps behind a dedicated `--mode analyze` flag or `ANALYZE=true` environment variable.

```bash
# Install rollup-plugin-visualizer as a dev dependency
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
          filename: './stats/bundle-report.html', // Write outside dist/ to avoid publishing it
          open: false,
          gzipSize: true,
          brotliSize: true,
          template: 'treemap', // 'treemap' | 'sunburst' | 'network' | 'raw-data'
          title: 'Production bundle audit',
        }) as PluginOption,
      ]
    : [];

  return {
    plugins: [react()],
    build: {
      // build.ts warns and ignores rolldownOptions.output.sourcemap; set build.sourcemap here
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

Two details in this config prevent common mistakes. First, writing `filename` to `./stats/bundle-report.html` keeps analysis reports outside `dist/`, so a static deploy step can't accidentally publish them. Second, `buildOutputOptions` in `packages/vite/src/node/build.ts` explicitly warns against `rolldownOptions.output.sourcemap` and directs you to top-level `build.sourcemap`. Keeping source maps tied to `isAnalyze` gives the visualizer accurate module attribution while keeping production deploys clean.

> `stats/bundle-report.html` and `.js.map` files expose internal monorepo paths, private package names, and original source code. Add `stats/` to `.gitignore`, and store CI analysis reports only as private workflow artifacts rather than inside public deploy directories.
{: .prompt-warning }

---

## 3. How Rolldown static tree shaking evaluates sideEffects and PURE hints

When a treemap shows an entire library even though your code imports one helper, the bundler isn't broken—it simply couldn't **prove** that dropping the rest of the module was safe. Rolldown and Rollup don't execute your code to see what runs; they perform static reachability analysis over the ES Module (ESM) AST starting from each entry point.

Four signals control whether Rolldown keeps or drops a module or statement:

1. **Entry signature policy (`preserveEntrySignatures`)**: In `packages/vite/src/node/build.ts`, `resolveRolldownOptions` sets `preserveEntrySignatures: false` for standard client app builds, `'allow-extension'` for SSR, and `'strict'` for `build.lib`. Application entries don't expose exports to external consumers, so Rolldown can aggressively drop unused entry exports. Library builds keep every entry export intact because external callers might import any of them.
2. **Module-level side effects (`package.json` `"sideEffects"` and `treeshake.moduleSideEffects`)**: Importing a file can mutate global state, register a polyfill, or inject CSS even if you use zero exports from it. By default, Rolldown assumes modules might have side effects (`treeshake.moduleSideEffects: true`). When a package declares `"sideEffects": false`—or lists only effectful patterns such as CSS files—Rolldown can discard untouched modules completely.
3. **Pure call annotations (`treeshake.annotations` and `/*#__PURE__*/`)**: Top-level calls like `const ThemeContext = createContext(null)` look potentially effectful to a static analyzer because the bundler can't always prove what `createContext` mutates internally. Placing `/*#__PURE__*/` (or `/*@__PURE__*/`) immediately before the call tells Rolldown that the expression has no side effects when `treeshake.annotations` is `true` (the default). If `ThemeContext` is never referenced, the entire call disappears.
4. **Property read side effects (`treeshake.propertyReadSideEffects`)**: Reading `obj.prop` in JavaScript can invoke a getter or a `Proxy` trap. Rolldown defaults `propertyReadSideEffects` to `true`, so unused chained lookups may survive unless you explicitly relax it—which is only safe when you're certain no getters perform initialization.

If you maintain an internal component library or monorepo package that ships stylesheets alongside TypeScript modules, declare `sideEffects` with explicit file patterns rather than a blanket `false`:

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

The audit loop below summarizes how I map a treemap finding to the matching tree-shaking fix:

```mermaid
flowchart TD
    A["Run pnpm build:analyze"] --> B["Find oversized modules in treemap"]
    B --> C{"Why did dead code survive?"}
    C -->|"CommonJS package"| D["Switch to ESM build or smaller package"]
    C -->|"Missing sideEffects"| E["Add package.json sideEffects and PURE hints"]
    C -->|"Barrel or cycle"| F["Import via package exports subpath"]
    D --> G["Rebuild and verify parsed, gzip, and route load"]
    E --> G
    F --> G
```

---

## 4. Why CommonJS packages and barrel files break tree shaking

Most real-world tree-shaking regressions trace back to two structural causes: CommonJS dependencies wrapped for interop, and large barrel files (`index.ts`) that pull unintended side effects into the graph.

**CommonJS modules hide static export boundaries.** ESM resolves `import` and `export` bindings before execution, giving Rolldown a fixed graph. CommonJS (`require` and `module.exports`) can load modules conditionally or mutate `exports` properties at runtime. Vite 8 configures `commonjsOptions: { include: [/node_modules/], extensions: ['.js', '.cjs'] }` to make CJS packages consumable from ESM, but once code passes through a CommonJS interop wrapper, the bundler can't safely assume that unreferenced properties on `module.exports` are dead.

`lodash` is the textbook example. Even though a named import looks like static ESM syntax, pulling from the CommonJS `lodash` package brings the full utility library along for the ride:

```typescript
// Problem: named import from the CommonJS lodash distribution
import { cloneDeep } from 'lodash';

// Fix: import the same helper from the ESM distribution
import { cloneDeep } from 'lodash-es';
```

The same rule applies to older packages like `moment`, which dynamically requires locale files at runtime, compared to ESM-first alternatives like `date-fns` or `dayjs`. Before swapping a dependency in production, run your existing test suite against the replacement—subtle differences in edge cases like `Map`/`Set` cloning or timezone formatting matter more than saving a few kilobytes.

**Large barrel files (`index.ts`) break tree shaking and slow dev servers.** Re-exporting dozens of components from `src/components/index.ts` via `export * from './Button'` keeps import statements short. Contrary to a common myth, a clean barrel *can* tree-shake properly when every re-exported module is pure ESM, has no top-level side effects, and avoids circular imports.

In practice, large codebases rarely stay that clean, and barrels fail in three predictable ways:

1. **One effectful sibling contaminates the barrel**: If even one of 30 re-exported components runs an unannotated top-level factory call, registers a listener, or imports a stylesheet, Rolldown has to keep that module's side effects whenever anything imports from the barrel.
2. **Namespace imports and dynamic lookups**: A single `import * as Components from '@/components'` paired with `Components[name]` forces the bundler to retain every export in the barrel because the key is only known at runtime.
3. **Circular imports and dev-server fan-out**: Cycles like `A -> index.ts -> B -> index.ts` restrict dead-code elimination to preserve module evaluation order. Even if production tree shaking succeeds, `vite dev` still has to resolve and transform dozens of modules every time a file touches the barrel, slowing cold starts and HMR.

For heavy, rarely used components—rich text editors, charting wrappers, calendars, or large icon sets—skip the barrel and expose explicit subpaths via `package.json` `exports`. When a factory call creates a component or context at module top level, annotate it with `/*#__PURE__*/` so Rolldown can drop it when unused:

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
// Mark top-level factory calls pure so unused exports can be pruned
export const CalendarWidget = /*#__PURE__*/ createLazyWidget('calendar');
```

---

## 5. Reading audit output and verifying before-and-after builds

Once `build:analyze` is wired up, capture a baseline build before changing any imports. The two screenshots below come from an example React + TypeScript audit where a single `cloneDeep` call imported from `lodash` was switched to `lodash-es`.

![Bundle analysis output identifying a large lodash vendor contribution](/assets/images/2026-09-11/vite-visualizer-cli-summary-report.png)
_Figure 1. Baseline `pnpm build:analyze` output showing `vendor-lodash.js` at 254.10 kB parsed (24.15 kB gzip) from a single `lodash` import._

In the baseline report, `vendor-lodash.js` accounts for 254.10 kB of parsed JavaScript (24.15 kB gzipped). Replacing `lodash` with `lodash-es` in `package.json` and updating the import path produces the follow-up build below:

![Build comparison after switching lodash imports to lodash-es](/assets/images/2026-09-11/vite-tree-shaking-audit-build-diff.png)
_Figure 2. Rebuild output after switching the same import to `lodash-es`, reducing the chunk to 18.42 kB parsed (4.80 kB gzip)._

| Metric | CommonJS `lodash` | ESM `lodash-es` | Delta |
| :--- | :---: | :---: | :---: |
| **Parsed size (emitted JS)** | 254.10 kB | 18.42 kB | -235.68 kB (-92.7%) |
| **Gzip size (compressed)** | 24.15 kB | 4.80 kB | -19.35 kB (-80.1%) |

Those figures reflect a single-function example, not a universal guarantee. If your app imports 40 helpers from `lodash`—or if a transitive dependency still pulls CommonJS `lodash`—your reduction will be smaller.

Never stop after checking one chunk's size delta. Run three verification checks before closing the audit:

1. **Confirm deletion, not relocation**: Inspect the updated treemap to make sure the pruned modules actually vanished instead of shifting into another shared vendor chunk. If chunk boundaries themselves are mixing unrelated dependencies, review your splitting rules alongside [manualChunks vendor splitting in Vite](/en/posts/vite-rollup-manual-chunks-vendor-splitting/).
2. **Check actual route requests in `pnpm preview`**: Open DevTools Network on the target route and sum every JavaScript file downloaded on initial load. A smaller entry chunk means nothing if the same route now fetches a larger shared chunk.
3. **Exercise CSS and runtime side effects**: Whenever you edit `sideEffects` or `treeshake` options, click through the affected routes in the production preview build to confirm stylesheets, polyfills, and global registrations still execute.

---

## 6. Choosing analysis tools and enforcing CI bundle budgets

Different stages of development call for different visibility. You don't need an interactive treemap on every commit, and you can't rely on developers manually opening `stats/bundle-report.html` to catch gradual bundle creep.

| Tool / approach | Primary output | Best fit | Limits and caveats |
| :--- | :--- | :--- | :--- |
| **Vite 8 native reporter** (`buildReporterPlugin`) | Per-chunk parsed and Gzip table + 500 kB warning | Everyday local builds and quick smoke checks | Stops at chunk totals; no per-module breakdown |
| **`rollup-plugin-visualizer` (`treemap` / `sunburst`)** | Interactive HTML report | Root-cause audits for bloated chunks, CJS interop, and duplicate deps | Manual inspection only; must never be published publicly |
| **`rollup-plugin-visualizer` (`raw-data`)** | Module-level byte JSON (`stats.json`) | Automated commit-to-commit module diffing | Large JSON files need artifact retention limits |
| **CI bundle budget script (`size-limit` or custom Node check)** | Non-zero exit code on budget breach | Hard PR gates on initial JS Gzip budgets | Flags regressions but doesn't explain which module caused them |

**Know when not to over-tune tree shaking or visualizers.** First, keep `visualizer` and `sourcemap: true` out of default `vite build` runs; they slow down builds and create an accidental exposure path for source maps. Second, don't apply global `treeshake: { moduleSideEffects: false, propertyReadSideEffects: false }` as a shortcut when you haven't identified the bloated package. Stripping CSS imports or getter-based initialization silently produces production-only bugs that never show up in unit tests. Third, if an app's total JS is already under 20 kB gzipped, tearing apart readable barrels to shave a few hundred bytes costs more in maintenance than it saves users.

The cleanest production workflow splits **automated CI budget enforcement** from **on-demand visual inspection**. You don't even need an external SaaS to gate PRs—a 35-line Node script using built-in `node:zlib` can enforce both per-chunk and total Gzip budgets on `dist/assets/*.js`:

```javascript
// scripts/check-bundle-budget.mjs
import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';

const ASSETS_DIR = path.resolve('dist/assets');
const MAX_TOTAL_GZIP_KB = 180; // Adjust to your app's JS Gzip budget
const MAX_CHUNK_GZIP_KB = 80;  // Maximum Gzip size for a single JS chunk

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

Passing PRs stay fast because they skip HTML generation entirely. Only a PR that breaches the budget triggers `pnpm build:analyze` and attaches `stats/bundle-report.html` as a 7-day private artifact so the author can diagnose the spike right away. Once tree shaking removes code that should never have reached the bundle, pair it with [Gzip and Brotli asset precompression](/en/posts/vite-brotli-gzip-compression-plugin/) to shrink transfer bytes for the code that remains.

---

## 7. Production pitfalls and audit checklist

A green local build doesn't guarantee a healthy bundle in production. Watch out for four failure modes that regularly slip past quick reviews:

> **Four production pitfalls to check before shipping**
> 1. **Silent CSS deletion from `sideEffects: false`**: If a package imports `./Button.css` inside a component while declaring `"sideEffects": false` in `package.json`, Rolldown drops the stylesheet without warning. Always list `"*.css"` and `"*.scss"` in the `sideEffects` array.
> 2. **Duplicate versions through transitive dependencies**: Switching your own imports to `lodash-es` won't remove `lodash` if another library still depends on it. Run `pnpm why <package>` to verify no transitive CommonJS copy remains.
> 3. **Leaking source maps and `stats.html` to public hosting**: Leaving `ANALYZE=true` set in a deployment environment publishes `.js.map` files and internal module trees. Keep visualizer output outside `dist/` and verify `build.sourcemap` in your deploy workflow.
> 4. **False confidence from silent native warnings**: Because `reporter.ts` disables `warnLargeChunks` when `minify` is `false`, `build.lib` is set, or `consumer !== 'client'`, the absence of a 500 kB warning only applies to minified client app builds.
{: .prompt-warning }

Run through these five checks whenever you add a new npm dependency or refactor shared component exports:

- [ ] **Compare both parsed and Gzip sizes**: Verify that both uncompressed JS and compressed transfer bytes moved in the right direction against the same baseline build.
- [ ] **Check ESM and `sideEffects` metadata before adding a package**: Prefer packages shipping native ESM (`"module"` or `"exports"`) and accurate `sideEffects` declarations.
- [ ] **Confirm modules disappeared rather than moving chunks**: Cross-check the treemap with DevTools Network on the affected route in `pnpm preview`.
- [ ] **Keep heavy components out of shared barrels**: Route editors, charts, and calendars through supported subpath exports or dynamic `import()`.
- [ ] **Keep budgets automated and reports private**: Enforce Gzip thresholds in CI and store `stats/bundle-report.html` only in private workflow artifacts outside `dist/`.

### References

{% linkpreview "https://vite.dev/config/build-options.html" %}

{% linkpreview "https://rolldown.rs/reference/InputOptions.treeshake" %}

{% linkpreview "https://github.com/btd/rollup-plugin-visualizer" %}
