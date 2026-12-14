---
title: "Designing a Vite framework core from Astro's createVite"
description: "An analysis of withastro/astro's create-vite.ts covering configFile isolation, internal plugin stacks, vitefu package crawling, and compiler-bundler boundaries."
date: 2026-12-09 12:00:00 +0900
tags: [vite, vite-plugin, architecture, build-tools, frontend]
alt_url: /posts/astro-create-vite-meta-framework-core-design/
mermaid: true
---

> When teams build an internal web framework on top of Vite, the first thing to break is config ownership: duplicated `vite.config.ts` files drift, plugin ordering breaks, and dev middleware leaks into builds. Looking at `withastro/astro`'s `create-vite.ts`, I break down how Astro takes control of Vite's lifecycle while keeping its compiler decoupled from the bundler.

> This post references `withastro/astro` (`astro@7.5.1`, `vite@^8.4.2`, `@astrojs/compiler-rs@^0.6.0`) inspected in December 2026.
{: .prompt-info }

## 1. Why shared Vite config presets break down at scale

Internal platform teams often start by publishing a shared `vite.config.ts` helper. That works for two or three repositories, then cracks under real usage:

- Product teams append custom Vite plugins that run before or after core transforms, breaking routing or SSR output.
- Internal UI packages installed in `node_modules` fail during SSR because Vite treats third-party packages as external by default.
- Dev-only middleware and file watchers stay active during production builds, slowing down CI pipelines.

Astro avoids these traps by treating Vite not as a user-configured bundler, but as a **low-level engine owned by a central `createVite()` orchestrator**.

## 2. Keeping the single-file compiler separate from Vite

Astro draws a hard line between **single-file compilation** and **module-graph orchestration**:

- **Single-file compiler (`@astrojs/compiler-rs`)**: Takes one `.astro` file, splits frontmatter (`---`), scopes CSS, and emits a JavaScript module exporting a server `render()` function. It knows nothing about module graphs or other files.
- **Vite orchestrator**: Owns module resolution, HMR, framework integrations (React, Vue, Svelte), code splitting, and asset pipelines.

Because that seam stayed intact, Astro 7 replaced its Go compiler with Rust (`@astrojs/compiler-rs`) and migrated from Rollup to Rolldown (Vite 8) without breaking user-facing APIs. If your internal framework needs custom transforms, keep them isolated per file instead of tangling them into bundler internals.

```mermaid
flowchart TD
    A["Framework Config File"] --> B["createVite() Central Orchestrator"]
    B --> C["Single-File Compiler (@astrojs/compiler-rs)"]
    B --> D["Internal Vite Plugin Stack"]
    C --> E["Vite 8 / Rolldown Module Graph"]
    D --> E
    E --> F["Dev Server or Production Build Output"]
```

## 3. Owning Vite's lifecycle inside createVite

`packages/astro/src/core/create-vite.ts` is the single entry point shared by `astro dev` and `astro build`. A short excerpt shows how Astro locks down Vite's defaults:

```ts
// withastro/astro: packages/astro/src/core/create-vite.ts (excerpt)
const commonConfig: vite.InlineConfig = {
  // Ignore stray vite.config.js files so they cannot collide with inline framework config
  configFile: false,
  mode,
  cacheDir: fileURLToPath(new URL('./node_modules/.vite/', settings.config.root)),
  clearScreen: false,
  customLogger: createViteLogger(logger, settings.config.vite.logLevel),
  appType: 'custom',
  plugins: [
    // Raise Node's default listener limit (10) before 12+ internal plugins attach watchers
    {
      name: 'astro:watcher-max-listeners',
      configureServer(server) {
        const current = server.watcher.getMaxListeners();
        if (current !== 0 && current < 50) {
          server.watcher.setMaxListeners(50);
        }
      },
    },
    serializedManifestPlugin({ settings, command, sync }),
    vitePluginStaticPaths(),
    await astroPluginRoutes({ routesList, settings, logger, fsMod: fs, command }),
    astroVirtualManifestPlugin({ settings }),
    vitePluginEnvironment({ settings, astroPkgsConfig, command }),
    // ... compiler, assets, content, and middleware plugins ...
    command === 'dev' && vitePluginAstroServer({ settings, logger }),
    command === 'dev' && vitePluginAstroServerClient(),
  ],
  server: {
    watch: {
      // Disable file watching during production builds
      ignored: command === 'build' ? ['**'] : undefined,
    },
  },
};
```

Four implementation patterns here transfer straight into an internal framework:

1. **Lock config and app type**: `configFile: false` and `appType: 'custom'` ensure your framework owns plugin ordering and HTTP middleware. User Vite overrides merge only through your framework's config file.
2. **Standardize logging and cache directories**: `clearScreen: false` and `customLogger` unify terminal output, while anchoring `cacheDir` to the project root avoids collisions in monorepos.
3. **Raise watcher listener limits up front**: Splitting core features into 12+ Vite plugins quickly exceeds Node's default limit of 10 listeners. Raising `server.watcher.setMaxListeners(50)` in the first plugin prevents `MaxListenersExceededWarning`.
4. **Gate dev-only plugins out of builds**: Wrapping dev servers and overlays in `command === 'dev'` and setting `watch.ignored: ['**']` keeps production builds clean and fast.

Compared to wiring dual entries by hand as in [Vite SSR architecture and client/server entry separation](/en/posts/vite-ssr-architecture-and-entry-separation/), centralizing Vite assembly in `createVite()` hides low-level plumbing from product teams.

## 4. Discovering internal ecosystem packages with vitefu

Once your company ships shared UI kits or layout packages via `node_modules`, Vite's default SSR externalization often breaks them because uncompiled framework components require Vite transforms.

Astro solves this in `create-vite.ts` using `vitefu`'s `crawlFrameworkPkgs()` paired with an in-process cache:

```ts
// withastro/astro: packages/astro/src/core/create-vite.ts (simplified)
const _crawlCache = new Map<string, CrawlFrameworkPkgsResult>();

let astroPkgsConfig = _crawlCache.get(crawlCacheKey);
if (!astroPkgsConfig) {
  astroPkgsConfig = await crawlFrameworkPkgs({
    root,
    isBuild,
    viteUserConfig: settings.config.vite,
    isFrameworkPkgByJson(pkgJson) {
      if (pkgJson?.astro?.external === true) return false;
      return (
        pkgJson.peerDependencies?.astro ||
        pkgJson.dependencies?.astro ||
        pkgJson.keywords?.includes('astro') ||
        /^(?:@[^/]+\/)?astro-/.test(pkgJson.name)
      );
    },
  });
  _crawlCache.set(crawlCacheKey, astroPkgsConfig);
}
```

- Any package declaring the framework in `peerDependencies`/`dependencies`, carrying a framework keyword, or matching the naming prefix is automatically added to `ssr.noExternal` and `optimizeDeps.exclude`.
- Packages that must stay external (such as Node SSR adapters with strict polyfill order) opt out explicitly via `pkgJson.astro.external === true`.
- Because crawling `node_modules` is expensive, Astro caches the result per `(root, isBuild)` key and returns a cloned copy (`cloneCrawlResult()`) so downstream plugins cannot mutate cached arrays.

## 5. When to adopt this pattern and when to skip it

You don't need a full `createVite()` orchestrator for every frontend setup. Match the abstraction level to your organization's size.

| Approach | Best fit | Trade-offs |
| :--- | :--- | :--- |
| **Shared `vite.config.ts` preset** | 1–3 repositories running standard SPAs | Hard to enforce plugin order or SSR package rules |
| **Central `createVite()` wrapper (Astro pattern)** | 5+ services sharing routing, SSR, and internal UI packages | Platform team owns Vite major upgrades and debugging |

> Warning: Even when you set `configFile: false`, always expose a controlled `vite` escape hatch inside your framework config so service teams can add custom plugins or aliases when blocked. Closed wrappers without escape hatches push teams to fork or bypass the framework.
{: .prompt-warning }

Before shipping a Vite-based internal framework core, verify these four points:

- [ ] Does a central `createVite()` wrapper set `configFile: false` and `appType: 'custom'` to control plugin ordering?
- [ ] Are dev-only middleware plugins and file watchers excluded from production builds?
- [ ] Does your core automatically classify internal UI packages into `ssr.noExternal` with an explicit `external` opt-out?
- [ ] Are custom file transforms isolated from the bundler so you can upgrade Vite or swap compilers later?

### References

{% linkpreview "https://github.com/withastro/astro/blob/main/packages/astro/src/core/create-vite.ts" %}

{% linkpreview "https://vite.dev/guide/api-javascript.html" %}
