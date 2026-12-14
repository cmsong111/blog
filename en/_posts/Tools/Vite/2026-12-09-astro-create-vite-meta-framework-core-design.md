---
title: "Designing a Vite framework core from Astro's createVite"
description: "An analysis of Astro's create-vite.ts covering configFile isolation, plugin ordering, vitefu crawling, dev CSS Modules HMR, and four-layer config merging."
date: 2026-12-09 12:00:00 +0900
tags: [vite, vite-plugin, architecture, build-tools, frontend]
alt_url: /posts/astro-create-vite-meta-framework-core-design/
mermaid: true
---

> When teams build an internal web framework on top of Vite, the first thing that breaks is config ownership: duplicated `vite.config.ts` files drift, plugin ordering breaks, and dev middleware leaks into production builds. Walking through `withastro/astro`'s `create-vite.ts`, I break down how a framework core locks down Vite's config lifecycle, package discovery, dev CSS Modules HMR, and layered config merging.

> This post references `withastro/astro` (`astro@7.5.1`, `packages/astro/src/core/create-vite.ts`, `vite@^8.4.2`, `@astrojs/compiler-rs@^0.6.0`) inspected directly in December 2026.
{: .prompt-info }

## 1. Why shared Vite config presets break down at scale

Most frontend platform teams start an internal framework the same way: they publish a shared `vite.config.ts` helper package and ask service repositories to call `defineConfig(withCompanyPreset(...))`. If you maintain two or three standard Single Page Applications (SPAs), that lightweight setup works fine.

The model cracks once you support five or more services that share Server-Side Rendering (SSR), file-based routing, internal design-system packages, and schema-checked environment variables. Because each service repository still owns its `vite.config.ts`, four recurring failures show up across teams:

- **Plugin ordering drift**: Product teams append custom Vite plugins before or after your preset array to unblock a local feature. Once `enforce: 'pre'` or `apply` conditions collide, virtual module resolution or file transforms silently break. You end up with routes that render locally in dev mode but disappear during production builds.
- **SSR externalization failures for internal packages**: Vite treats `node_modules` packages as external during SSR by default and hands them straight to Node's native module loader. When an internal UI kit or shared layout package ships uncompiled framework components or stylesheets, Node fails to load them at runtime. Asking every team to maintain a manual `ssr.noExternal` list turns every new UI package release into a cross-repo maintenance chore.
- **Dev-only overhead leaking into CI builds**: Development HTTP middleware, error overlays, and file-system watcher listeners sneak into the `build` path if they aren't gated cleanly. Production builds slow down and CI containers start hitting file-descriptor limits from watchers that never needed to run.
- **Tight coupling to bundler internals**: If your custom template or metadata transforms depend on Vite's full module graph or specific Rollup hooks, every major Vite upgrade forces coordinated rewrites across service configs.

Astro avoids all four traps by refusing to treat Vite as a user-configured CLI bundler. Instead, Astro treats Vite as a **low-level engine whose `vite.InlineConfig` and runtime lifecycle are assembled by a central `createVite()` orchestrator**. Product engineers interact with a higher-level contract (`astro.config.mjs`), while the framework core controls how Vite starts, resolves modules, and merges overrides.

## 2. Separating single-file compilation from Vite's module graph

Before reading `create-vite.ts` line by line, look at the architectural boundary sitting underneath it. Astro draws a hard line between **single-file compilation** and **module-graph orchestration**:

- **Single-file compiler (`@astrojs/compiler-rs`)**: Takes one `.astro` file, splits out frontmatter (`---`), extracts scoped CSS, and emits a JavaScript module exporting a server `render()` function. It knows nothing about import resolution, dependency graphs, chunk splitting, or HMR propagation.
- **Vite orchestrator (`createVite`)**: Consumes those compiled JavaScript and CSS modules, builds the module graph, wires in third-party framework plugins (React, Vue, Svelte), drives dev-server HMR, and handles production code splitting and asset hashing.

```mermaid
flowchart TD
    A["Framework Config (astro.config)"] --> B["createVite() Central Orchestrator"]
    B --> C["Single-File Compiler (@astrojs/compiler-rs)"]
    B --> D["Internal Vite Plugin Stack"]
    C --> E["Vite 8 / Rolldown Module Graph"]
    D --> E
    E --> F["Dev Server or Production Build Output"]
```

Keeping that seam clean paid off directly in Astro 7. The maintainers swapped the Go compiler for a Rust implementation (`@astrojs/compiler-rs`) and migrated the bundler from Rollup to Rolldown (Vite 8) while leaving user-facing `.astro` files and config contracts intact.

That same boundary applies to an internal framework. If your platform needs a custom DSL, route metadata extraction, or design-token preprocessing, keep it as a pure single-file transformer that accepts source text and returns standard ESM plus metadata. Let your Vite plugin act as a thin adapter around that transformer. You can unit-test the compiler in isolation, and future bundler upgrades won't force you to rewrite your domain logic.

## 3. Locking down Vite defaults inside commonConfig

`packages/astro/src/core/create-vite.ts` is the single entry point shared by `astro dev`, `astro build`, and sync flows whenever Astro needs a Vite configuration. `createVite(commandConfig, options)` accepts a command-specific `vite.InlineConfig` alongside `CreateViteOptions` (`settings`, `logger`, `mode`, `command: 'dev' | 'build'`, `fs`, `routesList`, `sync`) and returns the merged `Promise<vite.InlineConfig>`.

Before building `commonConfig`, `createVite()` completes three setup steps:

1. It creates an environment loader via `createEnvLoader({ mode, config: settings.config })` and runs `validateEnvPrefixAgainstSchema(settings.config)` so a misconfigured `envPrefix` can't accidentally expose secret schema variables to client bundles.
2. It allocates shared per-invocation state—`new ServerIslandsState()` and `const cssContentCache = new Map<string, string>()`—as local variables rather than module-level singletons, then injects them into the plugins that need them. That prevents state leaks across tests or multiple dev server instances.
3. It declares the non-negotiable baseline inside `commonConfig`.

```ts
// withastro/astro: packages/astro/src/core/create-vite.ts (L169-L256 excerpt)
const commonConfig: vite.InlineConfig = {
  // Ignore stray vite.config.js files so they cannot merge with inline framework config
  configFile: false,
  mode,
  cacheDir: fileURLToPath(new URL('./node_modules/.vite/', settings.config.root)),
  clearScreen: false,
  customLogger: createViteLogger(logger, settings.config.vite.logLevel),
  appType: 'custom',
  plugins: [
    // Raise Node's default listener limit (10) before 12+ built-in plugins attach watchers
    {
      name: 'astro:watcher-max-listeners',
      configureServer(server) {
        const current = server.watcher.getMaxListeners();
        if (current !== 0 && current < 50) {
          server.watcher.setMaxListeners(50);
        }
      },
    },
    // ... internal plugin stack ...
  ],
  publicDir: fileURLToPath(settings.config.publicDir),
  root: fileURLToPath(settings.config.root),
  envPrefix: settings.config.vite?.envPrefix ?? 'PUBLIC_',
  define: {
    'import.meta.env.SITE': stringifyForDefine(settings.config.site),
    'import.meta.env.BASE_URL': stringifyForDefine(settings.config.base),
    'import.meta.env.ASSETS_PREFIX': stringifyForDefine(settings.config.build.assetsPrefix),
  },
  server: {
    hmr:
      process.env.NODE_ENV === 'test' || process.env.NODE_ENV === 'production'
        ? false
        : undefined,
    watch: {
      // Disable file watching during production builds
      ignored: command === 'build' ? ['**'] : undefined,
    },
  },
  environments: {
    [ASTRO_VITE_ENVIRONMENT_NAMES.astro]: {
      dev: {},
    },
  },
};
```

Five implementation choices in this single object transfer straight into an internal framework:

- **Own config loading and HTTP routing (`configFile: false`, `appType: 'custom'`)**: Without `configFile: false`, Vite automatically discovers any `vite.config.js` or `vite.config.ts` in the project root and merges it unpredictably with your inline config. Turning it off forces all user Vite overrides through your framework's config file. Setting `appType: 'custom'` disables Vite's default SPA HTML serving and 404 fallback so your framework's HTTP middleware owns every request.
- **Anchor `cacheDir` and unify logging**: Resolving `cacheDir` from `settings.config.root` (`./node_modules/.vite/`) rather than `process.cwd()` prevents cache collisions in monorepos. Pairing `clearScreen: false` with `createViteLogger()` stops Vite from wiping terminal output and routes Vite messages through your framework's log format and level filters.
- **Raise watcher listener limits up front (`astro:watcher-max-listeners`)**: Once you split framework internals into focused Vite plugins, each plugin registers its own `server.watcher` listener in `configureServer`. Astro attaches more than 12 listeners across its built-in plugins, blowing past Node's default `EventEmitter` cap of 10. Putting a tiny guard plugin first checks `current !== 0 && current < 50` and raises the limit to `50` before any other plugin runs, eliminating noisy `MaxListenersExceededWarning` logs.
- **Isolate test and build environments**: `server.hmr` switches off when `NODE_ENV` is `'test'` or `'production'` so test runners don't open stray WebSocket servers, and `server.watch.ignored` becomes `['**']` during `build` to drop file-watching overhead. For `define`, the `stringifyForDefine()` helper serializes strings and objects via `JSON.stringify` while emitting the literal `'undefined'` for unset values so Vite's replacement pass never produces broken syntax.
- **Wire Vite's Environment API and asset prefixes**: Declaring `environments[ASTRO_VITE_ENVIRONMENT_NAMES.astro]: { dev: {} }` initializes a `RunnableDevEnvironment` for server-side execution. When `settings.config.build.assetsPrefix` is configured, `createVite()` also attaches `commonConfig.experimental.renderBuiltUrl` so Vite-emitted assets receive the same CDN prefix as framework-managed assets.

Compared to wiring dual client and server entries manually as in [Vite SSR architecture and client/server entry separation](/en/posts/vite-ssr-architecture-and-entry-separation/), centralizing these defaults inside `createVite()` keeps low-level bundler plumbing out of every service repository.

## 4. Ordering the internal plugin stack and resolve aliases

Reading `commonConfig.plugins` from top to bottom shows how Astro orders roughly 40 internal plugins. The list isn't arbitrary; earlier stages register virtual modules, route tables, and environment metadata that downstream plugins consume.

| Stage | Representative plugins (in `create-vite.ts` order) | Responsibility and ordering rationale |
| :--- | :--- | :--- |
| **1. Server guard** | `astro:watcher-max-listeners` | Raises `server.watcher` listener limit before any downstream `configureServer` hook attaches listeners |
| **2. Manifest, routes, and environment** | `serializedManifestPlugin`, `vitePluginStaticPaths`, `astroPluginRoutes`, `astroVirtualManifestPlugin`, `vitePluginEnvironment`, `pluginPage`, `pluginPages` | Establishes the route table, serialized manifest, and Vite environment config fed by `astroPkgsConfig` |
| **3. Aliases, fallback, and compiler** | `configAliasVitePlugin`, `astroLoadFallbackPlugin`, `...astro(toAstroOptions, toAstroCli)`, `astroScriptsPlugin` | Resolves path aliases and load fallbacks before invoking the `.astro` compiler and script extractor |
| **4. App runtime and dev-only server** | `vitePluginApp`, `vitePluginFetchable`, `command === 'dev' && vitePluginAstroServer`, `command === 'dev' && vitePluginAstroServerClient`, `astroDevCssPlugin` | Wires the app entry, then attaches dev HTTP middleware and error overlays only when `command === 'dev'` |
| **5. Env, content, and document formats** | `importMetaEnv`, `astroEnv`, `vitePluginAdapterConfig`, `markdownVitePlugin`, `htmlVitePlugin`, four `astroContent*` plugins | Exposes env virtual modules, transforms Markdown/HTML, and propagates content collection assets |
| **6. Middleware, assets, and runtime features** | `vitePluginMiddleware`, `astroAssetsPlugin`, `astroPrefetch`, `astroTransitions`, `astroDevToolbar`, `astroInternationalization`, `vitePluginActions`, `vitePluginServerIslands`, `vitePluginSession*`, `vitePluginCacheProvider`, `vitePluginLogger`, `astroContainer`, `vitePluginChromedevtools`, `command === 'dev' && vitePluginDevStatus` | Connects middleware, image pipelines, server islands, session/cache providers, and dev tooling |

Notice how Astro gates dev-only plugins cleanly. `vitePluginAstroServer`, `vitePluginAstroServerClient`, and `vitePluginDevStatus` are guarded with `command === 'dev' && ...`. Because Vite ignores falsy entries in the `plugins` array, short-circuiting keeps dev servers, overlays, and status endpoints completely out of production builds. As the source comment notes, running the dev server plugin during builds slows compilation down significantly because file watchers keep firing.

Right below the plugins array, `create-vite.ts` configures `resolve.tsconfigPaths: true` (enabling Vite's native tsconfig path resolution) and declares five explicit `resolve.alias` entries:

```ts
// withastro/astro: packages/astro/src/core/create-vite.ts (L257-L286)
resolve: {
  // Enable Vite's native tsconfig path resolution
  tsconfigPaths: true,
  alias: [
    {
      // Swap out the Node crypto-dependent entry for Deno compatibility
      find: 'randombytes',
      replacement: 'randombytes/browser',
    },
    {
      // Map exact 'astro' root imports to public type definitions
      find: /^astro$/,
      replacement: fileURLToPath(new URL('../types/public/index.js', import.meta.url)),
    },
    {
      find: 'astro:middleware',
      replacement: 'astro/virtual-modules/middleware.js',
    },
    // TODO: remove in Astro 8
    {
      find: 'astro:schema',
      replacement: 'astro/zod',
    },
    {
      find: 'astro:components',
      replacement: 'astro/components',
    },
  ],
},
```

This alias table is worth copying into any internal framework core. Using an exact regex (`/^astro$/`) intercepts package-root imports without hijacking subpath imports like `astro/components`. Exposing logical namespaces (`company:auth`, `company:telemetry`) instead of deep package paths lets your platform team reorganize internal files—or deprecate legacy aliases like `astro:schema`—without touching product repositories. Centralizing runtime compatibility shims like `randombytes` → `randombytes/browser` also keeps Edge or Deno workarounds out of individual apps.

## 5. Discovering internal packages with vitefu and defensive caching

As an internal ecosystem grows, teams publish shared UI components, layout shells, and auth widgets as private npm packages under `node_modules`. That creates an SSR externalization boundary problem: generic utility packages (`lodash`, `dayjs`) should stay external so Node loads them directly, but packages containing uncompiled framework components or virtual module imports must pass through Vite's transform pipeline (`ssr.noExternal` and `optimizeDeps.exclude`).

Astro automates this classification at the top of `create-vite.ts` using `vitefu`'s `crawlFrameworkPkgs()` paired with an in-process cache:

```ts
// withastro/astro: packages/astro/src/core/create-vite.ts (L83-L152 excerpt)
const _crawlCache = new Map<string, CrawlFrameworkPkgsResult>();

function cloneCrawlResult(result: CrawlFrameworkPkgsResult): CrawlFrameworkPkgsResult {
  return {
    optimizeDeps: {
      include: [...result.optimizeDeps.include],
      exclude: [...result.optimizeDeps.exclude],
    },
    ssr: {
      noExternal: [...result.ssr.noExternal],
      external: [...result.ssr.external],
    },
  };
}

export function clearCrawlCache(): void {
  _crawlCache.clear();
}

const root = fileURLToPath(settings.config.root);
const isBuild = command === 'build';
const crawlCacheKey = `${root}:${isBuild}`;

let astroPkgsConfig = _crawlCache.get(crawlCacheKey);
if (!astroPkgsConfig) {
  astroPkgsConfig = await crawlFrameworkPkgs({
    root,
    isBuild,
    viteUserConfig: settings.config.vite,
    isFrameworkPkgByJson(pkgJson) {
      // Allow Node SSR adapters that control polyfill order to opt out explicitly
      if (pkgJson?.astro?.external === true) {
        return false;
      }
      return (
        pkgJson.peerDependencies?.astro ||
        pkgJson.dependencies?.astro ||
        pkgJson.keywords?.includes('astro') ||
        pkgJson.keywords?.includes('astro-component') ||
        /^(?:@[^/]+\/)?astro-/.test(pkgJson.name)
      );
    },
    isFrameworkPkgByName(pkgName) {
      const isNotAstroPkg = isCommonNotAstro(pkgName);
      if (isNotAstroPkg) {
        return false;
      } else {
        return undefined;
      }
    },
  });
  _crawlCache.set(crawlCacheKey, astroPkgsConfig);
}

// Return a cloned copy so downstream consumers cannot mutate cached arrays
astroPkgsConfig = cloneCrawlResult(astroPkgsConfig);
```

Four design details here matter in production monorepos:

1. **Fast name-based rejection (`isFrameworkPkgByName`) cuts disk I/O**: Walking `node_modules` and parsing every `package.json` is slow. Astro defines two static skip lists at the bottom of `create-vite.ts`: `COMMON_DEPENDENCIES_NOT_ASTRO` (20 common packages such as `react`, `vue`, `svelte`, `typescript`, `vite`, `esbuild`) and `COMMON_PREFIXES_NOT_ASTRO` (17 prefixes including `@types/`, `@fontsource/`, `@astrojs/renderer-`, `eslint-`, `vite-plugin-`, and `rollup-plugin-`). `isCommonNotAstro()` strips `@scope/` prefixes before checking unscoped prefix rules, immediately returning `false` to skip reading `package.json`. Only ambiguous packages return `undefined` and fall through to `isFrameworkPkgByJson`.
2. **Multi-signal heuristics with an explicit opt-out**: `isFrameworkPkgByJson` flags packages that declare `astro` in `peerDependencies` or `dependencies`, list `'astro'` or `'astro-component'` in `keywords`, or match `/^(?:@[^/]+\/)?astro-/`. Just as important, checking `pkgJson?.astro?.external === true` first gives packages like Node SSR adapters—which must control import order so polyfills run in time—a clean opt-out without hacking user configs.
3. **Process-level cache with explicit invalidation**: Keying `_crawlCache` by `${root}:${isBuild}` avoids re-crawling `node_modules` when `dev`, `build`, or `sync` run within the same Node process. Exporting `clearCrawlCache()` lets the dev server wipe stale entries whenever a lockfile or config change triggers a restart.
4. **Defensive cloning (`cloneCrawlResult`)**: Returning the cached object directly would allow a downstream plugin like `vitePluginEnvironment` to call `ssr.noExternal.push(...)` and mutate the cached arrays across restarts. Shallow-copying all four arrays (`optimizeDeps.include/exclude`, `ssr.noExternal/external`) on every lookup eliminates an entire class of subtle restart bugs.

## 6. Stabilizing dev CSS Modules HMR and merging configs in four layers

The final section of `create-vite.ts` (lines 288–374) handles two problems that rarely appear in basic Vite tutorials but hit every SSR/MPA framework in daily development: **CSS Modules HMR stability** and **layered config merging with plugin filtering**.

Start with CSS Modules in dev mode:

```ts
// withastro/astro: packages/astro/src/core/create-vite.ts (L288-L305)
css: !isBuild
  ? {
      modules: {
        // Vite's default postcss-modules hashes CSS *content*, so every edit
        // changes class names and breaks HMR for server-rendered HTML.
        // Hash filename + class name instead so selectors stay stable in dev.
        generateScopedName(name, filename) {
          const hash = createHash('sha256')
            .update(filename + '\0' + name)
            .digest('base64url')
            .substring(0, 5);
          return `_${name}_${hash}`;
        },
      },
    }
  : undefined,
```

In a client-rendered SPA, editing a CSS Module updates both the stylesheet and the JavaScript component that re-renders the DOM's `className`. In a server-rendered HTML page, Vite's default `postcss-modules` generator hashes the CSS **content**. Changing a single property (`color: red` to `color: blue`) generates a brand-new class hash. The stylesheet updates in the browser, but the server-rendered DOM still holds the old class name, forcing a full page reload to see the change.

Astro solves this in dev (`!isBuild`) by overriding `generateScopedName` to hash `filename + '\0' + name` with SHA-256 and taking the first five `base64url` characters (`_${name}_${hash}`). Because the selector depends only on file path and class name, style edits keep the exact same class name and Vite's CSS HMR swaps rules in place without reloading the page. Alongside that, Astro shares `cssContentCache` between `astroDevCssPlugin` and `astroContentAssetPropagationPlugin` so content propagation doesn't re-process CSS Modules with `?inline`—which would otherwise produce mismatched scoped-name hashes under Lightning CSS.

Next, look at how `createVite()` merges configurations across four layers:

```ts
// withastro/astro: packages/astro/src/core/create-vite.ts (L334-L374 simplified)
let result = commonConfig;

if (command && settings.config.vite?.plugins) {
  let { plugins, ...rest } = settings.config.vite;
  const applyToFilter = command === 'build' ? 'serve' : 'build';
  const applyArgs = [
    { ...settings.config.vite, mode },
    { command: command === 'dev' ? 'serve' : command, mode },
  ];
  plugins = plugins.flat(Number.POSITIVE_INFINITY).filter((p) => {
    if (!p || p?.apply === applyToFilter) {
      return false;
    }
    if (typeof p.apply === 'function') {
      return p.apply(applyArgs[0], applyArgs[1]);
    }
    return true;
  });
  result = vite.mergeConfig(result, { ...rest, plugins });
} else {
  result = vite.mergeConfig(result, settings.config.vite || {});
}

result = vite.mergeConfig(result, commandConfig);

if (command === 'dev') {
  // Append last so it sees CSS after integration plugins have transformed it
  result = vite.mergeConfig(result, {
    plugins: [astroDevCssContentCachePlugin({ cssContentCache })],
  });
}

return result;
```

The merge precedence flows in four clear steps:

1. **`commonConfig`**: Core invariants and the built-in plugin stack.
2. **User and integration `settings.config.vite`**: User Vite options from `astro.config` combined with Vite config contributed by integrations during `astro:config:setup`.
3. **`commandConfig`**: Command-specific overrides passed by the `dev` or `build` runner.
4. **Dev post-processing plugin (`astroDevCssContentCachePlugin`)**: Appended last when `command === 'dev'` so its `transform` hook caches CSS *after* third-party integration plugins (like Tailwind CSS or PostCSS) finish transforming it.

Pay close attention to the plugin filtering block right before the first `vite.mergeConfig`. As the source comment referencing PR #6238 explains, auxiliary commands like `astro sync` also run `astro:config:setup` hooks, and user plugin arrays can contain arbitrarily nested arrays. Before merging `settings.config.vite.plugins`, Astro flattens the array with `flat(Infinity)`, strips plugins whose `apply` string doesn't match the current command (`serve` vs `build`), and evaluates function-form `p.apply(config, env)` hooks using Vite's exact `{ command: command === 'dev' ? 'serve' : command, mode }` signature. Skipping this step in your own wrapper is a common cause of dev-only user plugins crashing `build` or `sync` commands.

## 7. When to adopt this pattern and core design checklist

A full `createVite()` orchestrator gives a platform team tight control, but it isn't the right default for every company. Match the abstraction layer to your team structure and shared requirements.

| Approach | Best fit | Operational burden and trade-offs |
| :--- | :--- | :--- |
| **Shared `vite.config.ts` preset** | 1–3 repositories running standard SPAs with no custom compiler | Hard to enforce plugin ordering or SSR `noExternal` rules |
| **Thin CLI wrapper + config merge** | 3–5 services standardizing logging, env loading, and build scripts | Limited control over file-based routing or custom runtime environments |
| **Central `createVite()` orchestrator (Astro pattern)** | 5+ services sharing SSR/MPA routing, internal UI kits, and custom transforms | Platform team owns Vite major upgrades and internal plugin debugging |

**When not to use this pattern**: Skip a central `createVite()` wrapper if you don't have dedicated platform engineers or if your services are standard React/Vue SPAs that work out of the box with vanilla Vite. The moment you hide `vite.config.ts` behind a custom orchestrator, product engineers can no longer copy-paste community Vite plugin guides verbatim, and every Vite upgrade, HMR regression, or plugin conflict lands on your team's queue. If you only need shared TypeScript, linting, and a few Rollup defaults, stop at a preset package.

> Warning: Even when you lock down `configFile: false`, always expose a controlled `vite` escape hatch merged via `vite.mergeConfig` inside your framework config. Closed wrappers that block custom `resolve.alias` entries or third-party Vite plugins push product teams to bypass or fork your framework the first time they hit a deadline.
{: .prompt-warning }

Before shipping or refactoring an internal Vite framework core, run through these five checks:

- [ ] Does your central `createVite()` wrapper set `configFile: false` and `appType: 'custom'` so the framework owns plugin ordering and HTTP middleware?
- [ ] Do you raise `server.watcher.setMaxListeners()` in the first plugin and gate dev-only servers, overlays, and watchers (`watch.ignored: ['**']`) out of `build`?
- [ ] Does your core auto-classify internal `node_modules` UI packages into `ssr.noExternal` with a fast-skip list, defensive cache cloning, and an explicit `external: true` opt-out?
- [ ] For SSR/MPA dev mode, have you stabilized CSS Modules `generateScopedName` by path and class name so style edits don't break HMR?
- [ ] When merging user and integration Vite plugins, do you flatten nested arrays and filter by `apply` (`serve`, `build`, and function predicates) before passing the result to `vite.mergeConfig`?

### References

{% linkpreview "https://github.com/withastro/astro/blob/main/packages/astro/src/core/create-vite.ts" %}

{% linkpreview "https://vite.dev/guide/api-javascript.html" %}
