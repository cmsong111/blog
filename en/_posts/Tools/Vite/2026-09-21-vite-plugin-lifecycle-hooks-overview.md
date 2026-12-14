---
title: "Vite 8 plugin lifecycle hooks and Rolldown hook filters"
description: "Source-level guide to Vite 8.4 and Rolldown 1.4 plugin hooks, EnvironmentPluginContainer execution, enforce/order sorting, and Rust-side hook filters."
date: 2026-09-21 12:00:00 +0900
tags: [vite, vite-plugin, rollup, build-tools]
alt_url: /posts/vite-plugin-lifecycle-hooks-overview/
mermaid: true
---

> A single Vite plugin runs across two very different execution paths: on-demand browser requests in development and full-graph bundling in Rolldown during production builds. This note traces `vitejs/vite` `v8.4.3` (`rolldown@~1.4.0`) source code to map Vite-specific hooks, universal bundler hooks, ordering rules, and Rust-side declarative hook filters.

> Source references in this post come from `packages/vite/src/node/plugin.ts`, `server/pluginContainer.ts`, `plugins/index.ts`, and `plugins/pluginFilter.ts` in `vitejs/vite` `v8.4.3` with `rolldown@~1.4.0`.
{: .prompt-info }

## 1. One plugin interface across dev and Rolldown builds

When a build tool uses separate engines for development and production, plugin authors usually end up maintaining two adapters. Earlier Vite releases paired native ESM and esbuild pre-bundling in dev with Rollup for production builds. Vite 8 replaces Rollup with Rolldown, a Rust bundler, yet custom plugins still use one shared interface across both commands.

Open `packages/vite/src/node/plugin.ts` and you'll see why: `export interface Plugin<A = any> extends RolldownPlugin<A>`. Vite extends Rolldown's plugin contract directly and augments the `rolldown` module declaration so `MinimalPluginContext` carries `environment: Environment` and `PluginContextMeta` carries `viteVersion: string`. Inside `server/pluginContainer.ts`, `basePluginContextMeta` populates `this.meta` with `viteVersion`, `rollupVersion`, and `rolldownVersion` together.

Sharing an interface doesn't mean the two paths execute the same lifecycle. As the top comment in `plugin.ts` explains, the dev server (`serve`) emulates `rollup.rollup()` on demand—running resolution, loading, and transforms per request—and never calls `bundle.generate()`. Output hooks don't fire in dev at all. Production builds (`build`) hand control to Rolldown, which traverses the reachable module graph from every entry point and runs chunk rendering and bundle output hooks to completion.

Vite's Environment API adds another boundary: **app plugins** versus **environment plugins**. Global hooks (`config`, `configEnvironment`, `configureServer`, `configResolved`) belong to the app level. If an `applyToEnvironment` callback returns a plugin that defines any of those four hooks, `resolveEnvironmentPlugins` checks them against `ignoredEnvironmentPluginHooks`, logs a `warnOnce` message, and drops them. Knowing where app hooks end and per-environment hooks begin prevents plugins that work fine in local dev from breaking silently under SSR or multi-environment builds. In the sections below, I walk through each hook category against the actual Vite 8.4 source files so you can predict exact execution order and avoid dev-versus-build surprises.

## 2. Vite-specific hooks for config, server, and HMR

Vite-specific hooks cover everything a bundler alone doesn't own: config merging, Connect middlewares, `index.html` processing, and Hot Module Replacement (HMR). Grouping them by startup, server, and request phases makes their call sequence easier to follow.

```mermaid
flowchart TD
    A["config · configEnvironment<br/>Merge root and env config"] --> B["configResolved<br/>Freeze final ResolvedConfig"]
    B --> C["configureServer<br/>Register middleware and WS"]
    B --> D["options · buildStart<br/>Init env plugin containers"]
    C --> E["On request: transformIndexHtml<br/>resolveId · load · transform"]
    D --> E
```

Configuration starts with `config(config, env)`. Its `this` context is `ConfigPluginContext`, which omits `environment` and `meta.watchMode` because environments don't exist yet. You can mutate `UserConfig` in place or return a partial `Omit<UserConfig, 'plugins'>` object for Vite to deep-merge. One common trap: Vite resolves the user plugin list before running `config`, so returning new plugins from inside `config` has no effect.

When you need to adjust settings for a specific runtime such as `client`, `ssr`, or a custom worker environment, use `configEnvironment(name, config, env)` instead of `config`. Vite invokes `configEnvironment` once per environment with a partially resolved `EnvironmentOptions` object that already inherits root-level defaults. Once every `config` and `configEnvironment` hook settles, `configResolved(resolvedConfig)` runs with `MinimalPluginContextWithoutEnvironment`. Store a closure reference to `resolvedConfig` here if later hooks need `root`, `base`, or `mode`.

During server startup, `configureServer(server)` and `configurePreviewServer(server)` run **in series**. Both execute before Vite mounts its internal middlewares. Returning a function from either hook registers a post-hook that runs after internal middlewares are in place—useful for fallback routes or SPA rewrites. On teardown, `closeServer(reason)` receives `'restart'` or `'close'` and runs **in parallel** across all plugins after the server shuts down, while `closePreviewServer()` runs without a `reason` argument because preview servers don't restart.

`transformIndexHtml(html, ctx)` runs on every HTML request during dev and during HTML entry processing in builds. You can return a modified HTML string or an array of tag descriptors to inject into `<head>` or `<body>`. By default, Vite runs your handler **after** its internal HTML transform. If you need to intercept raw HTML first, switch to the object form `{ order: 'pre', handler }`. For concrete tag-injection patterns, see [transforming index.html with a Vite plugin](/en/posts/vite-plugin-transform-index-html/).

HMR customization now spans two hooks: legacy `handleHotUpdate(ctx)` and the Environment API's `hotUpdate(options)`. `handleHotUpdate` runs at the app level (`MinimalPluginContextWithoutEnvironment`), operates on the mixed module graph's `ModuleNode`, and sends custom payloads over `server.ws.send()`. `hotUpdate` narrows `this.environment` to `DevEnvironment`, works on `EnvironmentModuleNode` arrays, and sends custom events through `this.environment.hot.send()`. Return a filtered array to narrow propagation, an empty array if you handled the update yourself, or `undefined` to let Vite proceed normally. I covered the propagation algorithm itself in [Vite HMR internals and custom API](/en/posts/vite-hmr-internals-and-custom-api/).

## 3. How EnvironmentPluginContainer runs universal bundler hooks

In production builds, Rolldown schedules universal hooks directly. In development, `packages/vite/src/node/server/pluginContainer.ts` creates an `EnvironmentPluginContainer` per environment via `createEnvironmentPluginContainer`. Right after construction, it calls `resolveRolldownOptions()`, reading `this.environment.config.build.rolldownOptions` as the starting input and running sorted `options` hooks sequentially with `this.minimalContext`.

Each universal hook then follows a distinct execution strategy inside the container:

- **`buildStart`**: Dispatched through `hookParallel`, which launches handlers concurrently with `Promise.all`. If a hook declares `sequential: true`, the container awaits all pending promises first, runs that handler alone, and then resumes parallel dispatch. When `autoStart` is `false`, the first `resolveId` call checks `!this._started` and triggers `buildStart` lazily. For backward compatibility, Vite invokes `buildStart` only for the `client` environment in dev unless `config.server.perEnvironmentStartEndDuringDev` or `plugin.perEnvironmentStartEndDuringDev` is set to `true`.
- **`resolveId`**: Uses a **first-wins (`hookFirst`)** loop. The container iterates over sorted plugins, checks `getCachedFilterForPlugin(plugin, 'resolveId')`, and breaks on the first non-null string or object result. Unless the returned ID is an external URL or a `\0`-prefixed [virtual module](/en/posts/vite-plugin-virtual-modules-in-depth/), Vite normalizes the path with `normalizePath`. When a plugin delegates via `this.resolve(id, importer, { skipSelf: true })`, the container tracks `{ id, importer, plugin }` in `skipCalls` so the plugin doesn't recurse infinitely into itself.
- **`load`**: Also first-wins. On the first non-null `LoadResult`, it merges any returned `meta` into `moduleInfo.meta` and stores files registered via `this.addWatchFile()` in a per-module `WeakMap` (`_addedImports`) so the upcoming `transform` step can read them.
- **`transform`**: Runs as a **sequential chain**. Every matching plugin receives the updated `code` and `moduleType` from the previous plugin. Each returned source map gets pushed onto `TransformPluginContext.sourcemapChain`, and `_getCombinedSourcemap()` folds the chain into a single map using `combineSourcemaps` (`@jridgewell/remapping`).
- **`buildEnd` and `closeBundle`**: When `container.close()` runs during server shutdown or restart, Vite first awaits `Promise.allSettled(this._processesing)` to drain all in-flight hook promises. It then runs `buildEnd` (client-only unless per-environment opt-in is enabled) and guarantees `closeBundle` executes even if `buildEnd` throws, rethrowing the `buildEnd` error afterward.

Because `EnvironmentPluginContainer` only emulates Rolldown's input phase, several context APIs behave differently between dev and build:

| Capability | Dev server (`EnvironmentPluginContainer`) | Production build (`Rolldown`) | Recommended handling |
| :--- | :--- | :--- | :--- |
| Output hooks (`renderChunk`, `generateBundle`) | Never called | Called for all chunks and assets | Gate output plugins with `apply: 'build'` |
| `this.emitFile` / `setAssetSource` / `getFileName` | Unsupported (warns and returns `''`) | Fully supported | Branch to middleware or virtual modules in dev |
| `this.getModuleInfo(id)` | `Proxy` exposing only `{ id, meta }`; throws on other keys | Full `ModuleInfo` metadata | Read only `id` and `meta` on the dev path |
| `transform` `options.magicString` / `options.ast` | `undefined` (build-only `@experimental`) | Lazily created instances | Fall back to `this.parse()` (`rolldownParseAst`) |
| `options.ssr` argument | Kept for compat (`removePluginHookSsrArgument` deprecation) | Kept for compat | Check `this.environment.config.consumer === 'server'` |

Calling `this.emitFile()` during `serve` prints `context method emitFile() is not supported in serve mode` and returns an empty string. Reading an unsupported property such as `importedIds` off `this.getModuleInfo(id)` immediately throws `[vite] The "importedIds" property of ModuleInfo is not supported.` because the container wraps the object in a strict `Proxy`. Guard dev-only branches with `this.environment.mode === 'dev'` whenever a plugin spans both commands.

## 4. Plugin ordering tiers and activation controls

Most hook-ordering surprises come from mixing up a plugin's tier in Vite's internal array with per-hook sorting. In `packages/vite/src/node/plugins/index.ts`, `resolvePlugins` assembles the final pipeline in seven fixed tiers:

1. **Pre-alias and alias tier**: `optimizedDepsPlugin`, `watchPackageDataPlugin`, `preAliasPlugin`, and `aliasPlugin`. Inside `aliasPlugin`, `applyToEnvironment` automatically swaps the JS alias plugin for Rolldown's Rust `nativeAliasPlugin` (`rolldown/experimental`) whenever an environment is bundled and uses no `customResolver`.
2. **User `enforce: 'pre'` tier**: `...prePlugins` run before Vite's core resolvers and compilers.
3. **Vite core tier**: `modulePreloadPolyfillPlugin`, `bundledDevClientImportsPlugin`, `oxcResolvePlugin`, `htmlInlineProxyPlugin`, `cssPlugin`, `oxcPlugin`, `nativeJsonPlugin`, `wasmHelperPlugin`, `webWorkerPlugin`, and `assetPlugin`. In Vite 8, TypeScript/JSX transpilation and JSON loading run through Oxc and Rolldown native plugins.
4. **Normal user tier**: `...normalPlugins` without an `enforce` property run right after core plugins.
5. **Vite build and post-core tier**: `definePlugin`, `cssPostPlugin`, `buildHtmlPlugin`, `workerImportMetaUrlPlugin`, `assetImportMetaUrlPlugin`, `...buildPlugins.pre`, `dynamicImportVarsPlugin`, and `importGlobPlugin`.
6. **User `enforce: 'post'` tier**: `...postPlugins` run after Vite's built-in transforms and build prep.
7. **Post-build and server-only finalizers**: `...buildPlugins.post`, followed by `clientInjectionsPlugin`, `cssAnalysisPlugin`, and `importAnalysisPlugin` at the very end of the dev pipeline.

Per-hook **`order`** adds a second sorting layer on top of `enforce`. `getSortedPluginsByHook` re-sorts the plugin list independently for each hook name using three insertion cursors (`pre`, `normal`, `post`). Any object hook with `order: 'pre'` moves ahead of all unordered hooks—even ahead of plugins marked `enforce: 'pre'`. On top of that, `getPluginHookHandler` wraps every handler in a `WeakMap`-cached `tagHandlerErrors` wrapper so thrown errors automatically receive `err.plugin` and `err.hook`.

| Control | Scope | Evaluated at | Best fit |
| :--- | :--- | :--- | :--- |
| `enforce: 'pre' \| 'post'` | Entire plugin | `resolvePlugins` array assembly | Pre-core compilers (`pre`), post-build analyzers (`post`) |
| `hook: { order: 'pre' \| 'post', handler }` | Single hook | `getSortedPluginsByHook` | Early `transformIndexHtml`, overriding one hook's slot |
| `apply: 'serve' \| 'build' \| fn` | Entire plugin | Config resolution | Dev-only mock server (`serve`), bundle compression (`build`) |
| `applyToEnvironment(env)` | Per environment | `resolveEnvironmentPlugins` | Swapping implementations for client, SSR, or workers |

When should you **avoid** `enforce: 'pre'` or `order: 'pre'`? Most custom transforms are simpler and safer when they run after `oxcPlugin` has stripped TypeScript types and JSX down to standard JavaScript. Reaching for `enforce: 'pre'` forces your plugin to parse raw TypeScript syntax itself and puts your `resolveId` ahead of `oxcResolvePlugin`, where it can interfere with standard extension resolution and path aliases. Unless you're building a framework compiler or linter that needs raw source files, omit `enforce` and stay in the normal tier.

## 5. Rust-side hook filters and FFI overhead in Vite 8

Switching Vite 8's production bundler from Rollup to Rolldown (`~1.4.0`) changes where plugin bottlenecks appear. Rolldown walks the module graph and parses code with Oxc across Rust worker threads. Whenever a JavaScript plugin registers a `resolveId`, `load`, or `transform` hook, Rolldown must cross the N-API (FFI) boundary—serializing strings and options from Rust into Node.js—every time it invokes that hook.

In Rollup-era plugins, checking the file extension on the first line of the handler was standard practice:

```typescript
// Legacy pattern: crosses the Rust -> JS FFI boundary for every module first
transform(code, id) {
  if (!id.endsWith('.md')) return null;
  return compileMarkdown(code);
}
```

In a codebase with thousands of modules and only ten Markdown files, that early `return null` still pays thousands of Rust-to-JS calls. Vite 8 and Rolldown solve this with a declarative **`filter` property** on `ObjectHook`. In `packages/vite/src/node/plugin.ts`, each hook defines its supported filter shape:

- **`resolveId`**: `filter: { id?: StringFilter<RegExp> }` — accepts `RegExp` patterns (single, array, or `{ include, exclude }`), not string globs.
- **`load`**: `filter: { id?: StringFilter }` — accepts `string` globs, `RegExp`, arrays, or `{ include, exclude }`.
- **`transform`**: `filter: { id?: StringFilter, code?: StringFilter, moduleType?: ModuleTypeFilter }` — filters by path, source substring/regex, and Rolldown module type (`'js'`, `'ts'`, `'jsx'`, `'tsx'`, `'css'`, and more).

During production builds, Rolldown evaluates these filters **on the Rust side** and skips non-matching modules without ever calling into JavaScript. During dev, `getCachedFilterForPlugin` in `plugins/index.ts` compiles the exact same `filter` object once into a `WeakMap` and runs it inside `EnvironmentPluginContainer` before invoking the handler.

Looking into `packages/vite/src/node/plugins/pluginFilter.ts` shows how Vite keeps dev-mode filtering cheap too. `createFilterForTransform` short-circuits in cheapest-first order: **`moduleType` → `id` (`picomatch` or `RegExp`) → `code` (`String.includes` or `RegExp`)**. Inside `createFilter`, `exclude` always runs before `include`, and every regex evaluation resets `pattern.lastIndex = 0` so stateful `g`-flagged regular expressions don't skip alternating matches.

```typescript
// plugins/vite-plugin-markdown-filter.ts
import type { Plugin } from 'vite';

export function markdownFilterPlugin(): Plugin {
  return {
    name: 'vite-plugin-markdown-filter',
    transform: {
      filter: {
        id: {
          include: /\.md$/,
          exclude: /node_modules/,
        },
        code: {
          include: '---', // Enter JS only when frontmatter delimiters exist
        },
      },
      handler(code, id) {
        // Only the small matching subset crosses the Rust -> JS FFI boundary
        const escaped = JSON.stringify(code);
        return {
          code: `export const rawMarkdown = ${escaped};\n`,
          map: null,
        };
      },
    },
  };
}
```

Declarative filters don't cover every dynamic condition. If your logic depends on the `importer` path, import attributes, or mutable plugin state, keep that fine-grained check inside `handler`. The practical pattern is two-stage filtering: let `filter` prune 95%+ of unrelated modules in Rust or the plugin container, then run narrow edge-case checks inside `handler`.

## 6. Building a lifecycle tracer and comparing dev vs build

To observe how configuration hooks, environment context, and declarative filters line up in practice, I updated the tracer plugin to log `configEnvironment`, `hotUpdate`, `this.environment.name`, and filtered module hooks. Every module hook returns `null` so the tracer observes execution without taking ownership of resolution, loading, or transforms.

```typescript
// plugins/vite-plugin-lifecycle-tracer.ts
import type { Plugin, ResolvedConfig, ViteDevServer } from 'vite';

interface TracerOptions {
  targetPattern?: RegExp;
}

export function lifecycleTracerPlugin(options: TracerOptions = {}): Plugin {
  const targetPattern = options.targetPattern ?? /\/src\/main\.ts$/;
  let resolvedConfig: ResolvedConfig;
  const startTime = Date.now();

  const log = (hookName: string, detail: string) => {
    const elapsed = String(Date.now() - startTime).padStart(4, ' ');
    console.log(`[+${elapsed}ms] [${hookName}] ${detail}`);
  };

  return {
    name: 'vite-plugin-lifecycle-tracer',
    enforce: 'pre',

    // 1. App-level configuration hooks
    config(_userConfig, env) {
      log('config', `command=${env.command}, mode=${env.mode}`);
      return {
        define: {
          __LIFECYCLE_DEBUG__: true,
        },
      };
    },

    configEnvironment(name, envConfig) {
      log(
        'configEnvironment',
        `env=${name}, consumer=${envConfig.consumer ?? 'default'}`,
      );
    },

    configResolved(config) {
      resolvedConfig = config;
      log(
        'configResolved',
        `root=${config.root}, envs=${Object.keys(config.environments).join(',')}`,
      );
    },

    // 2. Dev server and HMR hooks
    configureServer(server: ViteDevServer) {
      log('configureServer', 'HTTP DevServer middleware phase');
      server.httpServer?.once('listening', () => {
        log('server:ready', `listening on base=${resolvedConfig.base}`);
      });
    },

    hotUpdate(ctx) {
      log(
        'hotUpdate',
        `env=${this.environment.name}, file=${ctx.file}, modules=${ctx.modules.length}`,
      );
      return ctx.modules;
    },

    // 3. Universal Rollup / Rolldown hooks (per environment)
    options(rolldownOptions) {
      log(
        'options',
        `env=${this.environment.name}, input=${JSON.stringify(rolldownOptions.input ?? 'index.html')}`,
      );
      return rolldownOptions;
    },

    buildStart() {
      log(
        'buildStart',
        `env=${this.environment.name}, vite=${this.meta.viteVersion}, rolldown=${this.meta.rolldownVersion}`,
      );
    },

    resolveId: {
      filter: { id: /^\/src\/main|^index\.html$/ },
      handler(source, importer) {
        log('resolveId', `env=${this.environment.name}, ${source} <- ${importer ?? 'entry'}`);
        return null; // Observe only; delegate to the next resolver
      },
    },

    load: {
      filter: { id: targetPattern },
      handler(id) {
        log('load', `env=${this.environment.name}, ${id}`);
        return null;
      },
    },

    transform: {
      filter: { id: targetPattern },
      handler(code, id) {
        log('transform', `env=${this.environment.name}, ${id} (${code.length} bytes)`);
        return null;
      },
    },

    transformIndexHtml(html) {
      log('transformIndexHtml', 'index.html transform executed');
      return html;
    },

    buildEnd() {
      log('buildEnd', `env=${this.environment.name}, build phase ended`);
    },

    closeBundle() {
      log('closeBundle', `env=${this.environment.name}, resources released`);
    },
  };
}
```

Register `lifecycleTracerPlugin()` in `vite.config.ts` and compare the console output of `npm run dev` against `npm run build`.

![Vite development server hook execution trace](/assets/images/2026-09-21/vite-lifecycle-hooks-dev-server-trace.png)
_Figure 1. Startup hooks complete before the dev server listens, and module hooks fire only when the browser requests `/src/main.ts`._

Under `npm run dev`, initialization runs through `config`, `configEnvironment`, `configResolved`, `configureServer`, `options`, and `buildStart` before any source module is touched. Opening `http://localhost:5173/` triggers `transformIndexHtml`, and the browser's subsequent request for `<script type="module" src="/src/main.ts">` drives `resolveId`, `load`, and `transform` strictly on demand. Saving a file invokes `hotUpdate` with only the affected modules rather than re-walking the graph.

![Vite production build hook timing trace](/assets/images/2026-09-21/vite-lifecycle-hooks-build-trace.png)
_Figure 2. Production build trace showing full module-graph traversal followed by output hooks and `closeBundle`._

Under `npm run build`, server hooks (`configureServer`, `hotUpdate`) never run. Right after `buildStart`, Rolldown resolves, loads, and transforms every module reachable from the entry points, runs output hooks such as `renderChunk` and `generateBundle` to emit `dist/`, and finishes with `buildEnd` and `closeBundle`.

## 7. Production pitfalls and practical checklist

Plugins tested only against `npm run dev` often break in CI builds or multi-environment SSR setups. These five failure modes show up directly in the Vite 8 source code:

> **Warning: Lifecycle and context mismatches between dev and build**
> - **Cross-environment state leaks**: When a single plugin instance serves both `client` and `ssr` environments in dev—or opts into `sharedDuringBuild: true` during `vite build --app`—keying a closure `Map` solely by module `id` mixes client and server outputs. Key caches by `${this.environment.name}:${id}` or isolate state in a `WeakMap<Environment, Cache>`.
> - **Blocking I/O during startup**: Running slow network calls or directory scans inside `config`, `configEnvironment`, or `buildStart` delays dev-server cold start for the whole app. Defer heavy work to filtered `load` or `transform` hooks.
> - **Build-only context methods in `serve`**: Calling `this.emitFile()`, `this.setAssetSource()`, `this.getFileName()`, or unsupported `getModuleInfo()` properties triggers warnings or runtime `Proxy` errors in `EnvironmentPluginContainer`. Branch on `this.environment.mode === 'dev'` whenever a hook runs in both modes.
> - **Relying on deprecated `options.ssr`**: `pluginContainer.ts` already wires a `removePluginHookSsrArgument` future deprecation warning onto `options.ssr`. Switch SSR checks to `this.environment.config.consumer === 'server'`.
> - **Missing `filter` on Vite 8 `transform` hooks**: Skipping declarative `filter` in a large monorepo forces Rolldown to cross the Rust-to-JS FFI boundary on every module, erasing much of Vite 8's build speedup.
{: .prompt-warning }

Before shipping a new plugin or upgrading a Vite 7 plugin to Vite 8, run through these five checks:

1. **Scope activation explicitly**: Add `apply: 'build'` to plugins that rely on output hooks or `this.emitFile()`, and `apply: 'serve'` to dev-only middleware plugins.
2. **Add declarative `filter` objects**: Convert `resolveId`, `load`, and `transform` to `{ filter: { id, code, moduleType }, handler }` so Rolldown filters non-matching modules in Rust.
3. **Keep ordering minimal**: Avoid `enforce: 'pre'` unless you must inspect raw pre-Oxc syntax. If only one hook needs to move earlier, use per-hook `order: 'pre'` instead of shifting the whole plugin.
4. **Target the Environment API**: Replace `options?.ssr` checks with `this.environment.config.consumer`, and migrate custom HMR handlers from `handleHotUpdate` to `hotUpdate` with `this.environment.hot.send()`.
5. **Verify cleanup on restart and close**: Release watchers, timers, and external sockets in both `closeServer` (handling `reason === 'restart'`) and `closeBundle`.

### References

{% linkpreview "https://vite.dev/guide/api-plugin.html" %}

{% linkpreview "https://vite.dev/guide/api-environment-plugins.html" %}

{% linkpreview "https://vite.dev/guide/migration.html" %}
