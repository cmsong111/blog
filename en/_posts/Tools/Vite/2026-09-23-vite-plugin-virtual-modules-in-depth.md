---
title: "Vite virtual module internals and environment-aware plugins"
description: "How Vite 8.4.3 handles /@id/__x00__ virtual IDs, Rolldown hook filters, per-environment isolation, moduleGraph invalidation, and generated .d.ts types."
date: 2026-09-23 12:00:00 +0900
tags: [vite, vite-plugin, build-tools, typescript, dev-server]
alt_url: /posts/vite-plugin-virtual-modules-in-depth/
mermaid: true
---

> Writing temporary JSON or TypeScript files to disk before a build pollutes the working tree, breaks read-only containers, and triggers unwanted file-watcher loops. Tracing `vitejs/vite` `v8.4.3` source code shows how `\0` virtual IDs become `/@id/__x00__` browser URLs, how Rolldown hook filters cut bridge overhead, and how to isolate environments, invalidate HMR graphs, and emit `.d.ts` files cleanly.

> This post references the actual `vitejs/vite` `v8.4.3` (`rolldown: ~1.4.0`) source under `packages/vite/src/`.
{: .prompt-info }

---

## 1. Why generated files break down and when virtual modules fit

Web apps often need build-time metadata at runtime: the current Git commit SHA, branch name, build timestamp, or a set of feature flags sent to an error tracker like Sentry. The classic workaround runs a shell script right before the bundler starts and writes a temporary file into `src/`.

```bash
# Common script that writes temporary metadata onto disk before bundling
git rev-parse --short HEAD > src/generated-build-info.json
```

That script feels harmless on a single laptop, yet it creates recurring friction across CI pipelines and local dev servers. First, if `.gitignore` drifts or a refactor moves the generated path, machine-specific build artifacts leak straight into Git commits. Second, containerized builds often mount the source directory read-only, so any pre-build step that writes inside `src/` fails with a permission error. Third, running a metadata generator alongside `vite dev` causes the file watcher (chokidar) to treat the write as a real source edit, triggering extra HMR passes or an infinite rebuild loop when the generator hooks back into the build.

Vite inherits Rollup's **virtual module** pattern so plugins can synthesize ES modules in memory on demand without touching disk. Still, virtual modules aren't the right hammer for every build-time value. Comparing the three main approaches clarifies where virtual modules earn their complexity.

| Criterion | Generated file on disk | `define` static replacement | Virtual module (`virtual:`) |
| :--- | :--- | :--- | :--- |
| Filesystem writes | Required (`.gitignore` upkeep) | None | None (synthesized in memory) |
| Structured objects & tree shaking | Standard ESM behavior | Best for flat literals; AST replacement limits | Per-export `export const` supports DCE |
| Dynamic or per-environment output | Pre-build scripts grow complex | Not possible (global constants only) | On-demand branching in `resolveId` / `load` |
| Dev-server HMR updates | Indirect via file overwrite | Requires server restart on config change | Exact control via `moduleGraph.invalidateModule()` |
| TypeScript support | File itself provides types | Global `vite-env.d.ts` declarations | `declare module` or generated `.d.ts` |

Know **when not to use a virtual module**. If you only inject one or two scalar constants such as `__APP_VERSION__`, `vite.config.ts`'s `define` option or `import.meta.env.VITE_*` variables stay much simpler and carry zero plugin maintenance overhead. Likewise, if a static JSON file already lives under version control and never varies per build or runtime target, a regular file import keeps IDE go-to-definition and refactoring tools working out of the box. Reach for a virtual module when **the module contents depend on the build or runtime environment, or when you need to expose a generated registry, route table, or metadata snapshot directly to the ES module graph without writing source files**.

---

## 2. How Vite encodes `\0` IDs into `/@id/__x00__` URLs

Every Vite virtual module plugin follows a two-ID convention: application code imports a readable public specifier like `virtual:build-meta`, while the plugin resolves it to an internal ID prefixed with an ASCII null byte (`\0virtual:build-meta`). Reading `packages/vite/src/` in Vite `v8.4.3` shows exactly how each layer handles those two forms.

```mermaid
flowchart TD
    A["App code: import 'virtual:build-meta'"] --> B["resolveId hook: returns '\\0virtual:build-meta'"]
    B --> C["moduleUrl: keeps raw '\\0...' for Graph/HMR"]
    C --> D["wrapId(): encodes '/@id/__x00__virtual:build-meta'"]
    D --> E["Browser request → unwrapId() → load hook runs"]
```

Start with `packages/vite/src/node/plugins/resolve.ts`. Vite's built-in filesystem resolver explicitly excludes virtual module prefixes in its own `resolveId` hook filter:

```typescript
// packages/vite/src/node/plugins/resolve.ts (excerpt from vitejs/vite v8.4.3)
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

Because of that exclusion list, Vite skips `fs.existsSync` checks and `node_modules` lookups whenever an ID starts with `virtual:` or `\0`. Next, in `packages/vite/src/node/server/pluginContainer.ts`, `EnvironmentPluginContainer.resolveId()` normalizes resolved IDs from plugins—except when the ID begins with `\0`:

```typescript
// packages/vite/src/node/server/pluginContainer.ts (excerpt from vitejs/vite v8.4.3)
if (id) {
  partial.id = isExternalUrl(id) || id[0] === '\0' ? id : normalizePath(id)
  return partial as PartialResolvedId
}
```

Regular file paths pass through `normalizePath(id)` to smooth out OS slash differences, whereas `id[0] === '\0'` keeps the string untouched. Other plugins in the pipeline can inspect that leading `\0` and immediately skip disk-oriented logic.

Browsers, however, can't request a bare specifier like `virtual:build-meta` or a URL containing a literal null byte. Vite bridges this gap across three files: `packages/vite/src/shared/constants.ts`, `packages/vite/src/shared/utils.ts`, and `packages/vite/src/node/server/moduleUrl.ts`.

```typescript
// packages/vite/src/shared/constants.ts & shared/utils.ts (excerpt from vitejs/vite v8.4.3)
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

Here is the round-trip step by step:
1. `resolvedIdToModuleUrl()` in `moduleUrl.ts` turns in-root files into `/src/...` and out-of-root files into `/@fs/...`, yet it returns virtual IDs **unwrapped (`\0virtual:build-meta`)**. That way `EnvironmentModuleGraph` and HMR always key on the same `\0` identity.
2. During import analysis, `moduleUrlToBrowserUrl()` checks whether `moduleUrl` starts with `.` or `/`. Since `\0` is neither, it calls `wrapId()`, rewriting `\0virtual:build-meta` into `/@id/__x00__virtual:build-meta` before prepending `base`.
3. When the browser fetches `/@id/__x00__virtual:build-meta`, the dev server calls `browserUrlToModuleUrl()`, which runs `stripBase()` followed by `unwrapId()`.
4. The restored `\0virtual:build-meta` enters `EnvironmentPluginContainer.load()`, which invokes your plugin's `load` hook.

That round-trip explains why browser DevTools shows `/@id/__x00__virtual:build-meta` in the Network panel during development. During `vite build`, no HTTP request happens; Rolldown passes `\0virtual:build-meta` straight from `resolveId` to `load` and bundles the returned ESM into output chunks.

---

## 3. Vite 8 Rolldown hook filters for `resolveId` and `load`

Vite 8 (`v8.4.3`) bundles production builds with Rust-based Rolldown (`~1.4.0`). That architectural shift makes **object hook filters (`filter`)** a first-class performance requirement for custom plugins.

Older Rollup-style plugins registered plain functions for `resolveId(id)` and `load(id)` and put an early guard like `if (id !== virtualModuleId) return null` on line one. When Rollup ran entirely in JavaScript, that extra function call barely showed up in profiles. With Rolldown walking the module graph in Rust, a filterless JavaScript hook forces Rolldown to cross the Rust-to-JS boundary on **every single module ID in the project**. A single tiny virtual module plugin without a `filter` can trigger thousands of unnecessary bridge calls on a large codebase.

Vite 8's dev server (`EnvironmentPluginContainer`) applies the exact same filter contract. Look at the loop inside `packages/vite/src/node/server/pluginContainer.ts`:

```typescript
// packages/vite/src/node/server/pluginContainer.ts (excerpt from vitejs/vite v8.4.3)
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

The `load` loop mirrors this pattern with `getCachedFilterForPlugin(plugin, 'load')`: if the filter returns `false`, Vite never invokes `handler`. Writing your Vite 8 virtual module hooks in `{ filter, handler }` form lets both Rolldown and the dev server skip unrelated modules before entering JavaScript:

```typescript
const VIRTUAL_ID = 'virtual:build-meta'
const RESOLVED_ID = `\0${VIRTUAL_ID}`

// Filtered before entering JS in both Rolldown (Rust) and Vite Dev Server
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

Keep two details in mind when authoring hook filters:
- **Anchor your regular expressions**: An unanchored pattern like `/virtual:build-meta/` matches `virtual:build-meta-extra` from another plugin. Anchor fixed virtual IDs with `^...$`, and bound parameterized modules explicitly with patterns like `/^virtual:icon(?:\?|$)/`.
- **Keep the guard inside `handler`**: If the plugin may also run on older Vite/Rollup versions that ignore `filter`, keeping `if (id === VIRTUAL_ID)` inside `handler` preserves correctness. Treat `filter` as the fast-path gate and the handler check as your logic invariant.

Also note the comment in `pluginContainer.ts`: `resolveId` uses `hookFirst` semantics. The first plugin returning a non-nullish value stops the loop immediately. Rather than fighting over `enforce: 'pre'`, give your team or package a scoped public namespace such as `virtual:my-org/build-meta` so collisions never happen in the first place.

---

## 4. Isolating client and server virtual modules with `this.environment`

Once a Vite project targets multiple runtimes—browser client, Node.js SSR, Cloudflare Workers, or static prerendering—the old `options?.ssr` boolean no longer describes where a module will run. In `packages/vite/src/node/server/pluginContainer.ts`, Vite `v8.4.3` already guards `options.ssr` behind the `removePluginHookSsrArgument` future deprecation flag:

```typescript
// packages/vite/src/node/server/pluginContainer.ts (excerpt from vitejs/vite v8.4.3)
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

Under Vite 8's Environment API, every plugin hook receives `this.environment`. Reading `this.environment.name` (`'client'`, `'ssr'`, or custom framework names like `'edge'` or `'prerender'`) and `this.environment.config.consumer` (`'client' | 'server'`) gives you clean, explicit environment isolation.

Two isolation patterns show up repeatedly in real applications:

1. **Shaping output by consumer**: Importing `virtual:build-meta` in a browser bundle returns only public fields (commit SHA, branch, build timestamp, public feature flags). Importing the same ID in a `server` consumer (`this.environment.config.consumer === 'server'`) adds runtime diagnostics like `process.version` and `this.environment.name`.
2. **Blocking server-only virtual modules in client builds**: If client code accidentally imports `virtual:server-config`, the plugin throws an explicit error via `this.error()` during dev or build instead of leaking server settings into browser bundles.

```typescript
// Guarding a server-only virtual module inside load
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

Prefer checking `this.environment.config.consumer === 'client'` over hardcoding `this.environment.name === 'ssr'`. Meta-frameworks often define multiple server-side environments (`ssr`, `prerender`, `workerd`), and checking `consumer` enforces the public/private boundary uniformly across all of them. For a real-world example of a meta-framework separating four Vite environments and enforcing server-only virtual module guards, see [Splitting four Vite environments and virtual modules in Astro](/en/posts/astro-vite-environment-api-and-virtual-modules/).

---

## 5. Building a typed `virtual:build-meta` plugin with generated `.d.ts`

Now let's combine Vite 8 hook filters, `this.environment` isolation, tree-shakeable exports, and automatic `.d.ts` generation into one production-ready plugin.

The plugin below:
- Exposes Git metadata, build timestamp, and feature flags under `virtual:build-meta`.
- Declares anchored `filter.id` regexes on both `resolveId` and `load`.
- Adds `runtime` details only when `this.environment?.config.consumer === 'server'`.
- Writes `src/virtual-build-meta.d.ts` in `buildStart` from the configured `features` keys so TypeScript types never drift from plugin options.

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
      // Skip writing when unchanged to avoid churning mtime and watcher/tsserver events
      try {
        if (readFileSync(target, 'utf-8') === nextContent) return
      } catch {
        // File does not exist yet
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

        // Emit named exports for tree shaking alongside the full default export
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

Notice the `readFileSync` equality check before `writeFileSync` in `buildStart`. Without that guard, rewriting an identical `.d.ts` file on every startup bumps its `mtime`, forcing `tsserver` to re-index the project and potentially nudging local file watchers. Make sure `tsconfig.json` includes `src/virtual-build-meta.d.ts` so both `tsc --noEmit` and IDE autocomplete pick up the generated types.

Register the plugin in `vite.config.ts` and import `virtual:build-meta` like any standard package:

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

Evaluating the module at runtime and inspecting the built production chunk confirms how Vite and the bundler treat it:

![Runtime evaluation of the virtual build-meta module](/assets/images/2026-09-23/vite-virtual-module-runtime-eval.png)
_Figure 1. Client runtime evaluating `virtual:build-meta` directly from the module graph without an extra metadata fetch._

![Production output showing virtual module values inlined in a chunk](/assets/images/2026-09-23/vite-virtual-module-bundle-inspection.png)
_Figure 2. Inspecting the built `dist/assets/index-*.js` chunk where used constants are inlined and unused exports are dropped._

Rolldown and Rollup statically analyze virtual modules the same way they analyze files on disk. If a consumer writes `import { gitCommit } from 'virtual:build-meta'`, dead code elimination drops the unused named exports and default object, inlining only the referenced string literal into the bundle. Importing the default `buildMeta` object and passing it to a logging helper keeps the full object alive because property accesses can no longer be eliminated statically.

---

## 6. Invalidating virtual modules with `moduleGraph.invalidateModule()`

Long-lived dev servers expose a subtle bug with virtual modules: because no physical file backs `\0virtual:build-meta`, switching Git branches (`.git/HEAD`) or editing an external config file (`features.json`) won't automatically refresh the virtual module.

Looking at `packages/vite/src/node/server/moduleGraph.ts` explains why. When a file changes on disk, Vite calls `onFileChange(file)` and looks up affected nodes via `this.getModulesByFile(file)`. Virtual modules don't sit in `fileToModulesMap`, so file-change events never reach them. Your plugin must look up the node by its internal `\0` ID with `getModuleById()` and call `invalidateModule()` explicitly.

Inside `moduleGraph.ts`, `invalidateModule()` does more than clear a single cache entry:

```typescript
// packages/vite/src/node/server/moduleGraph.ts (excerpt from vitejs/vite v8.4.3)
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

A hard invalidation marks `mod.invalidationState = 'HARD_INVALIDATED'`, evicts any cached ETag from `etagToModuleMap`, and resets `transformResult`, `ssrModule`, and `ssrError`. For parent JS modules that statically import the virtual module, Vite propagates `softInvalidate` instead of a full re-transform, so the parent only updates its import URL timestamp query on the next request.

Because Vite 8 maintains a separate `EnvironmentModuleGraph` per environment, use the environment-scoped `hotUpdate` hook rather than the legacy `handleHotUpdate` hook:

```typescript
// plugins/vite-plugin-build-meta.ts (per-environment HMR invalidation)
hotUpdate({ file, timestamp }) {
  const isWatchedSource =
    file.endsWith('/.git/HEAD') || file.endsWith('/features.json')
  if (!isWatchedSource) return

  const { moduleGraph, hot } = this.environment
  const mod = moduleGraph.getModuleById(RESOLVED_ID)
  if (!mod) return

  moduleGraph.invalidateModule(mod, new Set(), timestamp, true)

  // Trigger a full reload for client consumers when the module doesn't self-accept HMR
  if (this.environment.config.consumer === 'client') {
    hot.send({ type: 'full-reload', path: '*' })
  }
  return []
}
```

Pass `RESOLVED_ID` (`'\0virtual:build-meta'`)—never the public `'virtual:build-meta'`—to `getModuleById()`. As we saw in `moduleUrl.ts`, `idToModuleMap` indexes virtual modules under their unwrapped `\0` ID. Also remember that Vite ignores `.git` by default; if you want branch switches to trigger `hotUpdate`, add `server.watcher.add(path.resolve(root, '.git/HEAD'))` inside `configureServer`.

---

## 7. Production pitfalls and practical checklist

Virtual modules remove disk clutter, yet they introduce operational edge cases that don't show up with ordinary files.

> Everything returned by a client-side virtual module ships publicly in browser JavaScript. Never serialize `process.env` wholesale, CI secrets, internal hostnames, or absolute build-server paths into a virtual module. Use an explicit allowlist for client fields and guard server-only values behind `this.environment.config.consumer === 'server'`.
{: .prompt-warning }

Three other edge cases come up often in production setups:

1. **Input validation and cache growth in parameterized virtual modules**: When building dynamic modules like `virtual:icon?name=check`, parse query parameters with `new URLSearchParams()` and enforce a strict allowlist regex (such as `/^[a-z0-9-]+$/`). Passing unvalidated query values into `fs.readFileSync(path.join(iconDir, name))` opens a path-traversal hole in dev servers, and unbounded query combinations can grow `moduleGraph` memory indefinitely.
2. **Builds without a `.git` directory**: Multi-stage Docker builds and source-tarball CI jobs frequently omit `.git`. Always wrap `git rev-parse` with safe fallbacks, or read CI environment variables (`GITHUB_SHA`, `VERCEL_GIT_COMMIT_SHA`) first and only shell out to `git` when those variables aren't set.
3. **Namespace collisions and `enforce: 'pre'` overuse**: Generic names like `virtual:config` collide easily under `resolveId`'s `hookFirst` dispatch. Scope public IDs to your package or org (`virtual:my-org/build-meta`) and avoid `enforce: 'pre'` unless you genuinely need to intercept another plugin's resolution.

Run through this five-point checklist before shipping a custom virtual module plugin:

- [ ] Public (`virtual:<scope>/<name>`) and internal (`\0virtual:<scope>/<name>`) IDs are separated, with anchored Vite 8 `filter.id` patterns on both `resolveId` and `load`.
- [ ] Client bundles (`this.environment.config.consumer === 'client'`) only receive allowlisted public fields, and server-only virtual modules throw via `this.error()` if imported from client code.
- [ ] Tree-shakeable fields are exposed as individual `export const` bindings, and the generated `.d.ts` file is included in `tsconfig.json` and passes `tsc --noEmit`.
- [ ] Dev-server data changes invalidate `this.environment.moduleGraph.getModuleById(RESOLVED_ID)` inside `hotUpdate` and notify client HMR appropriately.
- [ ] Production builds succeed cleanly both inside a Git checkout and inside a `.git`-free Docker or archive environment.

### References

{% linkpreview "https://vite.dev/guide/api-plugin.html#virtual-modules-convention" %}

{% linkpreview "https://vite.dev/guide/api-environment-plugins.html" %}

{% linkpreview "https://github.com/vitejs/vite/blob/main/packages/vite/src/node/server/pluginContainer.ts" %}

{% linkpreview "https://github.com/vitejs/vite/blob/main/packages/vite/src/node/server/moduleUrl.ts" %}
