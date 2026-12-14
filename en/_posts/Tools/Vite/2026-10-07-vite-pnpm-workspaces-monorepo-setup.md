---
title: "Configuring Vite workspaces and HMR in pnpm monorepos"
description: "Trace how Vite 8 handles pnpm workspaces across searchForWorkspaceRoot, server.fs.allow, resolve.dedupe, optimizeDeps, and cacheDir isolation."
date: 2026-10-07 12:00:00 +0900
tags: [vite, monorepo, build-tools, dev-server]
alt_url: /posts/vite-pnpm-workspaces-monorepo-setup/
mermaid: true
---

> Sharing a UI package between a client app and an admin console in a pnpm workspace often triggers `403 Restricted` errors, `Invalid hook call` crashes, missing HMR updates, or `504 Outdated Optimize Dep` loops. This post traces how `vitejs/vite` `v8.4.3` implements `searchForWorkspaceRoot()`, `server.fs.allow`, `resolve.dedupe`, `optimizeDeps.exclude`, and `cacheDir` isolation so you can configure monorepo boundaries from source behavior rather than guesswork.

> Source references in this post come from `vitejs/vite` `v8.4.3` (which runs dependency pre-bundling on Rolldown and uses the Environment API) paired with pnpm workspaces (`pnpm-workspace.yaml`).
{: .prompt-info }

---

## 1. Where pnpm workspaces and Vite boundaries collide

In a single-app repository, every source file sits under the Vite `root`, and `node_modules` sits directly beside `package.json`. Vite's dev server assumes that simple layout when it enforces filesystem restrictions, scans dependencies for pre-bundling, and stores its cache in `node_modules/.vite`. Moving to a pnpm monorepo with multiple applications (`apps/client-web`, `apps/admin-web`) and shared libraries (`packages/shared-ui`, `packages/shared-utils`) breaks all three assumptions at once.

The friction comes from how pnpm isolates dependencies. pnpm stores packages once in a content-addressable store, hard-links them into a virtual store under `node_modules/.pnpm`, and exposes only declared dependencies inside each package's local `node_modules` via symlinks. That strict layout eliminates phantom dependencies and cuts disk usage, but it forces Vite to resolve and serve files outside the app's own root directory (`apps/client-web`), crossing into sibling workspace folders (`packages/shared-ui`) and the root virtual store (`../../node_modules/.pnpm`).

When teams drop Vite into a pnpm workspace for the first time, four failure modes show up repeatedly. First, the dev server responds with `403 Restricted` when an app imports a file from a sibling package or a shared asset directory outside its root. Second, the shared UI package and the consuming app resolve two separate copies of `react`, triggering `Invalid hook call` errors or silently returning default values from React Context. Third, editing a component in `packages/shared-ui` either fails to trigger Hot Module Replacement (HMR) in `apps/client-web` or skips pre-bundling a CommonJS dependency hidden inside the shared package. Fourth, running two Vite servers or companion tools against the same cache directory overwrites `_metadata.json` and sends the browser into a `504 Outdated Optimize Dep` reload loop.

```mermaid
flowchart TD
    Root["pnpm-workspace.yaml (Workspace root)"]
    UI["packages/shared-ui (Shared UI)"]
    Utils["packages/shared-utils (Shared utilities)"]
    Client["apps/client-web (Vite app)"]
    Admin["apps/admin-web (Vite app)"]
    Root --> UI
    Root --> Utils
    UI -.->|"workspace:*"| Client
    UI -.->|"workspace:*"| Admin
    Utils -.->|"workspace:*"| Client
    Utils -.->|"workspace:*"| Admin
```

Memorizing snippets fixes one symptom until the next package rename breaks it again. To build a reliable setup, I start with a standard workspace layout and trace each of Vite's internal branches against it.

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

The root `pnpm-workspace.yaml` declares which directories belong to the workspace, and the root `package.json` holds shared tooling and recursive scripts.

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

## 2. How searchForWorkspaceRoot() and server.fs.allow set filesystem boundaries

Vite sets `server.fs.strict` to `true` by default so the dev server rejects HTTP requests for arbitrary files outside the project with a `403` status. That raises an obvious question: when you start Vite inside `apps/client-web`, why can it serve files from `packages/shared-ui` without any extra configuration?

The answer lives in `searchForWorkspaceRoot()` inside `packages/vite/src/node/server/searchRoot.ts`. Before finalizing the server options, Vite walks upward from the app's `root` looking for workspace marker files.

```ts
// packages/vite/src/node/server/searchRoot.ts (excerpt from vitejs/vite v8.4.3)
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

At each directory level, Vite checks three conditions in order: whether `pnpm-workspace.yaml` or `lerna.json` exists (`hasRootFile`), whether `package.json` defines a `workspaces` field (`hasWorkspacePackageJSON`), or whether `deno.json`/`deno.jsonc` defines a `workspace` field (`hasWorkspaceDenoJSON`). If the walk hits the filesystem root without finding a workspace marker, it falls back to `searchForPackageRoot(current)`, which returns the nearest directory containing a `package.json`.

Next, `resolveServerOptions()` in `packages/vite/src/node/server/index.ts` wires that `workspaceRoot` into `server.fs.allow`. Reading that function reveals two behaviors that catch teams off guard.

First, look at the assignment: `allow: raw?.fs?.allow ?? [workspaceRoot]`. When you omit `server.fs.allow`, Vite allows the entire workspace root automatically. The moment you specify `server.fs.allow` in `vite.config.ts`, **your array replaces `[workspaceRoot]` completely instead of extending it.** If you add `server: { fs: { allow: ['../shared-assets'] } }` to expose a folder outside the monorepo, Vite immediately drops the workspace root from the allowlist and starts returning `403 Restricted` for `packages/shared-ui` and root `node_modules`.

Second, Vite 8 includes dedicated support for pnpm's Global Virtual Store (GVS). `resolveServerOptions()` reads `<workspaceRoot>/node_modules/.modules.yaml`, parses `virtualStoreDir`, and automatically appends that path to `allowDirs` if it is absolute or starts with `..` (meaning the virtual store sits outside the workspace root). Vite also appends its own `CLIENT_DIR` whenever the `vite` package lives outside the allowed directories so `@vite/client` still loads.

Whenever you customize `server.fs.allow`, import `searchForWorkspaceRoot` directly from `'vite'` and include it alongside your extra paths.

```ts
// apps/client-web/vite.config.ts (extending server.fs.allow safely)
import { defineConfig, searchForWorkspaceRoot } from 'vite'

export default defineConfig({
  server: {
    fs: {
      strict: true,
      allow: [
        // Preserve the detected workspace root before adding external directories
        searchForWorkspaceRoot(process.cwd()),
        '../../../external-design-tokens',
      ],
    },
  },
})
```

Avoid fixing `403 Restricted` errors by setting `server.fs.strict: false`. If anyone starts the dev server with `--host` on a shared office network or VPN, disabling strict mode exposes files outside your workspace over HTTP.

---

## 3. How resolve.dedupe and symlinks prevent duplicate React instances

One of the hardest bugs to spot in a monorepo is a split React runtime. React's hook dispatcher and Context objects rely on module reference identity. If `apps/client-web` renders a component from `packages/shared-ui` and those two files import different copies of `react`, React throws `Invalid hook call` or disconnects the component from your app's Context providers.

pnpm's strict `node_modules` tree makes this mismatch surface quickly because Vite resolves bare imports relative to the importing file's directory (`basedir`). You can see the exact resolution rule in `tryNodeResolve()` inside `packages/vite/src/node/plugins/resolve.ts`:

```ts
// packages/vite/src/node/plugins/resolve.ts (excerpt from vitejs/vite v8.4.3)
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

Follow that branch with a concrete import. Suppose `packages/shared-ui/src/components/Button.tsx` runs `import { useState } from 'react'`. When `resolve.dedupe` is empty, `basedir` becomes `packages/shared-ui/src/components`. If `packages/shared-ui` has its own copy of `react` in `devDependencies`—or resolves to a different peer-dependency hash inside `node_modules/.pnpm`—Vite loads that copy instead of the one in `apps/client-web/node_modules/react`.

Adding `resolve.dedupe: ['react', 'react-dom']` changes the first branch. Because `dedupe.includes(pkgId)` evaluates to `true`, Vite forces `basedir = root` (`apps/client-web`) regardless of which workspace package imported it. Notice also that `deepImportRE` strips subpaths first, so putting `'react'` in `dedupe` automatically covers deep imports like `'react/jsx-runtime'` and `'react-dom/client'`.

This interacts closely with `resolve.preserveSymlinks`, which defaults to `false` in `packages/vite/src/node/config.ts`. With `preserveSymlinks: false`, Vite calls `getRealPath()` on symlinks, so `apps/client-web/node_modules/@namju/shared-ui` resolves to its physical path `<workspaceRoot>/packages/shared-ui/src/index.ts`.

| Config combination | Resolved file path | Duplicate React risk | HMR & watcher behavior | Recommendation |
| :--- | :--- | :--- | :--- | :--- |
| `preserveSymlinks: false` (default) + `dedupe` | `packages/shared-ui/src/...` (outside `node_modules`) | Forced to a single copy from app `root` | Treated as workspace source; instant HMR | **Recommended default** |
| `preserveSymlinks: false` without `dedupe` | `packages/shared-ui/src/...` | High if shared package has its own `react` | HMR works, but hooks and Context can break | Avoid |
| `preserveSymlinks: true` | `apps/client-web/node_modules/@namju/shared-ui/...` | Resolves from app `node_modules` | Classified inside `node_modules`; pre-bundled and watch-ignored | Only for legacy edge cases |

The safest pattern pairs two rules: declare `react` and `react-dom` only under `peerDependencies` (and `devDependencies` if needed for local tests) in `packages/shared-ui/package.json`, and list them in `resolve.dedupe` inside every consuming app's `vite.config.ts`. Apply the same `dedupe` list to any library that stores module-level singletons or React Context instances, such as `react-router`, `@tanstack/react-query`, or Emotion.

---

## 4. Linked-package scanning, optimizeDeps.exclude, and live HMR

Getting instant HMR when you edit a shared workspace package depends on how Vite's dependency scanner (`packages/vite/src/node/optimizer/scan.ts`) and optimizer (`packages/vite/src/node/optimizer/index.ts`) classify linked packages. For a deeper look at how Vite's pre-bundling pipeline and cache hashes work overall, see [how Vite handles dependency pre-bundling and cache invalidation](/en/posts/vite-esbuild-pre-bundling-cache/).

In Vite 8 (`v8.4.3`), dependency pre-bundling runs on Rolldown (`optimizeDeps.rolldownOptions`). When the dev server starts, `scan.ts` crawls your entry points and evaluates every bare import through this branch:

```ts
// packages/vite/src/node/optimizer/scan.ts (excerpt from vitejs/vite v8.4.3)
if (moduleListContains(exclude, id)) {
  return externalUnlessEntry({ path: id })
}
// ...
const resolved = await resolve(id, importer)
if (resolved) {
  if (isInNodeModules(resolved) || include?.includes(id)) {
    // dependency or forced included, externalize and stop crawling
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

That branch explains a common misconception about `optimizeDeps.exclude`. Because `preserveSymlinks` defaults to `false`, a `workspace:*` package resolves to its physical path `packages/shared-ui/src/index.ts`, where `isInNodeModules(resolved)` is **`false`**. As long as the package exports native ESM or TypeScript source, **Vite already skips pre-bundling `@namju/shared-ui` and keeps crawling inside it (`// linked package, keep crawling`) to discover its third-party dependencies.**

So when does `optimizeDeps.exclude` actually help—and when does it hurt? You need `optimizeDeps.exclude: ['@namju/shared-ui']` if `preserveSymlinks: true` or a copy-based linker puts the package inside `node_modules` (`isInNodeModules(resolved) === true`), because `optimizer/index.ts` forwards `exclude` directly to Rolldown's `external` list. Conversely, if you add a normal symlinked pnpm workspace package to `optimizeDeps.exclude`, `scan.ts` hits `moduleListContains(exclude, id)` on the first line and **stops crawling inside `@namju/shared-ui`**. If `@namju/shared-ui` imports a CommonJS-only third-party package that `apps/client-web` does not import directly, Vite misses it during startup scanning and discovers it only when the browser requests that route—triggering a full page reload mid-session. If you must keep the exclusion, add the nested dependency explicitly via `optimizeDeps.include: ['@namju/shared-ui > legacy-cjs-lib']`.

In `optimizer/index.ts`, Vite tracks dependency changes by hashing `node_modules/.pnpm/lock.yaml` (`lockfileFormats`) alongside `getConfigHash()`, which serializes `root`, `resolve`, `optimizeDeps.include`, `optimizeDeps.exclude`, and `plugins`. If your shared package exposes a compiled CommonJS `dist/` file, the browser cannot load it natively, so you must force it into `optimizeDeps.include` and rebuild + invalidate the cache on every edit—destroying live HMR.

Choose your shared package entry strategy based on whether the package stays internal or ships to external consumers:

| Entry strategy | `package.json` setup | HMR speed | External npm publish | Trade-offs |
| :--- | :--- | :--- | :--- | :--- |
| **Source-direct (Internal only)** | `exports["."].import: "./src/index.ts"` | Instant (zero rebuild) | Not suitable (`private: true` only) | Consuming app must transform TS/JSX |
| **Conditional `exports` (Custom condition)** | Add `"source": "./src/index.ts"` alongside `"import": "./dist/index.js"`, enable `'source'` in `resolve.conditions` | Instant in dev, `dist` in build | **Suitable** for both internal and published packages | Must add `"customConditions": ["source"]` in `tsconfig.json` |
| **Built `dist` + watch mode** | `exports["."].import: "./dist/index.js"` + parallel `vite build --watch` | Delayed by watch rebuild | Suitable | CJS output requires `optimizeDeps.include` |

For a private workspace UI library, pointing directly to `./src/index.ts` is the simplest path. If you want production builds (or external consumers) to use compiled `dist/` files while keeping live source HMR during development, use a custom `"source"` condition in `packages/shared-ui/package.json`:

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

When should you **not** use source-direct or `"source"` conditional exports? Skip this pattern if the shared package relies on specialized build-time code generation—such as WASM compilation, custom Babel macros, or non-standard CSS preprocessors—that consuming apps shouldn't know about. Otherwise, every app in the workspace has to duplicate the library's private Vite plugin pipeline just to import a button.

---

## 5. How Vite resolves cacheDir and isolates multi-app caches

Running `apps/client-web` and `apps/admin-web` side by side—or running Vite alongside Storybook and Vitest in the same workspace—can trigger `504 Outdated Optimize Dep` errors if two processes share the same pre-bundling cache directory. `packages/vite/src/node/config.ts` shows exactly how Vite picks `cacheDir`:

```ts
// packages/vite/src/node/config.ts (excerpt from vitejs/vite v8.4.3)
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

When `config.cacheDir` is omitted, Vite calls `findNearestPackageData(resolvedRoot, packageCache)` to walk up to the nearest `package.json` and places the cache at `<pkgDir>/node_modules/.vite`. In a standard pnpm workspace where `apps/client-web/package.json` and `apps/admin-web/package.json` each exist, both apps get isolated caches automatically (`apps/client-web/node_modules/.vite` vs. `apps/admin-web/node_modules/.vite`).

Cache collisions still happen in three common setups:

1. **Multiple Vite configs sharing one root `package.json`**: If you split `vite.client.config.ts` and `vite.admin.config.ts` without giving each app its own `package.json`, `findNearestPackageData` resolves both configs to the workspace root. Both dev servers race on `<root>/node_modules/.vite/deps_temp_*` and overwrite each other's `_metadata.json`, producing `504 Outdated Optimize Dep` loops.
2. **Multiple tools targeting the same app package**: Launching `vite dev`, Storybook, or a custom Vitest config inside `apps/client-web` runs different plugin lists and `resolve.conditions`. Because `getConfigHash()` hashes `plugins` and `resolve`, each tool invalidates and wipes the other tool's `deps` folder on startup.
3. **Centralized CI cache keys**: If your CI pipeline caches a single root directory instead of globbing every `apps/*/node_modules/.vite`, default scattered paths miss the cache.

Setting `cacheDir` explicitly per app and mode removes the race condition and gives CI one predictable root folder to cache or purge:

```ts
// apps/client-web/vite.config.ts (explicit cacheDir isolation)
import path from 'node:path'
import { defineConfig } from 'vite'

export default defineConfig(({ mode }) => ({
  // Isolate pre-bundled dependency caches by app name and Vite mode
  cacheDir: path.resolve(__dirname, `../../node_modules/.vite/client-web-${mode}`),
}))
```

With this layout, `client-web` and `admin-web` never touch each other's `deps/_metadata.json`, and resetting every Vite cache across the entire repository takes one command: `rm -rf node_modules/.vite`.

---

## 6. Verifying topological builds and linked-package HMR

Putting all four layers together gives a clean, predictable configuration for `apps/client-web`. Start by declaring `@namju/shared-ui` with the `workspace:*` protocol so pnpm refuses to fall back to the public npm registry if a package name is mistyped.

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

In `apps/client-web/vite.config.ts`, keep `server.fs.strict` enabled with `searchForWorkspaceRoot()`, lock React resolution to the app root with `resolve.dedupe`, enable the `'source'` condition during `serve` for live HMR, and isolate `cacheDir`. For the module-graph invalidation steps that happen once Vite detects a file edit, see [how Vite HMR propagates module updates internally](/en/posts/vite-hmr-internals-and-custom-api/).

```ts
// apps/client-web/vite.config.ts
import path from 'node:path'
import { defineConfig, searchForWorkspaceRoot } from 'vite'
import react from '@vitejs/plugin-react'

export default defineConfig(({ command, mode }) => ({
  plugins: [react()],
  cacheDir: path.resolve(__dirname, `../../node_modules/.vite/client-web-${mode}`),
  resolve: {
    // 1. Keep React and React DOM pinned to this app's root across workspace symlinks
    dedupe: ['react', 'react-dom'],
    // 2. Resolve shared-ui's "source" export (./src/index.ts) during dev for instant HMR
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

Verify the dependency graph first by running a recursive build from the workspace root. pnpm builds a directed acyclic graph (DAG) from `workspace:*` references and schedules upstream libraries before downstream apps.

```bash
# Build all workspace packages in topological dependency order
pnpm -r run build
```

![pnpm recursively builds the shared package and its consumers](/assets/images/2026-10-07/pnpm-workspace-recursive-build.png)
_Figure 1. Running `pnpm -r run build` builds `@namju/shared-ui` first, then builds `apps/admin-web` and `apps/client-web` in dependency order._

In the build output, `packages/shared-ui` completes first and emits its declarations before `apps/admin-web` and `apps/client-web` start, preventing missing-artifact failures during a clean CI build.

Next, start the `client-web` dev server and edit `packages/shared-ui/src/components/Button.tsx` and `theme/tokens.ts` to verify live HMR propagation across the workspace link.

```bash
# Start the client web development server
pnpm --filter client-web dev
```

![Development log for an edit to the linked shared UI package](/assets/images/2026-10-07/pnpm-monorepo-symlink-hmr-test.png)
_Figure 2. Editing files inside `packages/shared-ui` triggers an immediate HMR update in the `apps/client-web` Vite dev server._

Runtime resolution and TypeScript type-checking are separate pipelines. As a monorepo grows, running `tsc` over every file from scratch slows down feedback. Adding `composite: true` and `references` in each app's `tsconfig.json` enables incremental type-checking across package boundaries. If you use a `"source"` conditional export, add `"customConditions": ["source"]` so your IDE and `tsc` follow the same entry point as Vite.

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

When containerizing a single app for production, avoid copying the entire monorepo into the final Docker image. For a static SPA, copying `apps/client-web/dist` into an Nginx image is enough. For a Node.js SSR server that needs runtime `node_modules`, run `pnpm --filter client-web deploy --prod /out/app` to materialize a standalone directory containing only that app and its resolved workspace dependencies, with no broken symlinks pointing outside the container layer.

---

## 7. Production pitfalls and workspace checklist

Even when local development looks healthy, four subtle misconfigurations tend to surface right before release or when a new engineer clones the repo.

> Warning: Adding a custom path to `server.fs.allow` without `searchForWorkspaceRoot(process.cwd())` wipes out the default `[workspaceRoot]` allowlist. Likewise, blindly adding a symlinked `workspace:*` package to `optimizeDeps.exclude` stops `scan.ts` from crawling inside it, leaving transitive CommonJS dependencies unbundled until runtime.
{: .prompt-warning }

First, avoid cargo-culting `server.watch.ignored: ['!**/node_modules/@namju/shared-ui/**']` into standard pnpm configs. Because `preserveSymlinks` defaults to `false`, Vite already resolves `@namju/shared-ui` to `packages/shared-ui`, which sits outside `node_modules` and is watched by default. You only need that watch negation when `preserveSymlinks: true` is enabled or a custom linker copies files directly into `node_modules`.

Second, **a monorepo with source-direct imports isn't the right fit for every team.** If two applications run on incompatible major versions (for example, a legacy React 18 app next to a React 19 rewrite) or follow unrelated release schedules, forcing them into one shared workspace turns every UI change into a cross-team regression risk. When a library also needs to be consumed by external repositories, stick to conditional `exports` or an explicit versioned publish pipeline instead of relying on raw TypeScript source imports.

Third, when you override `resolve.conditions` with a plain array, omitting Vite's defaults (`'module'`, `'browser'`, `'development'`) can cause third-party packages to resolve their Node.js entries instead of browser builds. Always include Vite's `defaultClientConditions` (or scope the override to `command === 'serve'`) and test the production build explicitly.

Before adding a new Vite app to a pnpm monorepo or promoting a workspace setup to CI, run through these five checks:

- **Filesystem boundary**: If `server.fs.allow` is customized, confirm `searchForWorkspaceRoot(process.cwd())` is present and `server.fs.strict` stays `true`.
- **Singleton safety**: Confirm shared libraries declare `react` and `react-dom` only in `peerDependencies`, and every consuming app lists them in `resolve.dedupe`.
- **Scanner & HMR**: Confirm `workspace:*` packages expose ESM source (or a `"source"` conditional export) and check dev logs to ensure `optimizeDeps.exclude` isn't hiding transitive CommonJS dependencies.
- **Cache isolation**: Confirm apps sharing a root `package.json` or running companion tools (Storybook, Vitest) each define an explicit `cacheDir`.
- **Clean-checkout build**: Verify `pnpm -r run build` succeeds in CI from a fresh checkout with no leftover `dist/` artifacts or warm local caches.

### References

{% linkpreview "https://vite.dev/config/server-options.html#server-fs-allow" %}

{% linkpreview "https://vite.dev/config/shared-options.html#resolve-dedupe" %}

{% linkpreview "https://vite.dev/guide/dep-pre-bundling.html#monorepos-and-linked-dependencies" %}

{% linkpreview "https://pnpm.io/workspaces" %}
