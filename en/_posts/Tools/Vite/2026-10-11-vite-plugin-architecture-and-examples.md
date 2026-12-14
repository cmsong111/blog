---
title: "Vite 8 Rolldown plugin architecture and practical examples"
description: "Trace Vite 8 (v8.4.3) plugin sorting, applyToEnvironment, and Rolldown hook filters in source, then build three practical custom plugins."
date: 2026-10-11 22:00:00 +0900
tags: [vite, vite-plugin, rollup, frontend, build-tools]
alt_url: /posts/vite-plugin-architecture-and-examples/
mermaid: true
---

> Vite 8 replaces the split esbuild-plus-Rollup pipeline with a single Rust bundler, Rolldown. Writing a reliable custom plugin now depends less on memorizing hook names and more on controlling execution order, environment scoping (`applyToEnvironment`), and declarative hook filters (`filter`). In this post, I trace those internals directly in `vitejs/vite` (`v8.4.3`, `rolldown@~1.4.0`) and walk through three production-ready plugins: a virtual module, local dev mock middleware, and environment-gated HTML tag injection.

> The internal code paths in this post come from `packages/vite/src/node/` in `vitejs/vite` `v8.4.3` (`rolldown@~1.4.0`). The three plugin examples are written to run on both Vite 7 and Vite 8, with explicit notes on where to add Vite 8 declarative filters.
{: .prompt-info }

## 1. When a custom Vite plugin is the right seam

As a frontend codebase grows, plain options in `vite.config.ts` stop covering every build and dev workflow. Three recurring problems usually push me toward a custom Vite plugin. First, you want to expose runtime metadata such as the current Git commit hash and build timestamp without generating tracked or untracked files on disk. Second, you want to mock a few backend endpoints during local development without running a separate Node server or fighting CORS headers. Third, you want to inject build metadata or analytics scripts into `index.html` based on the resolved command and mode.

Even when those problems show up, a custom Vite plugin isn't always the cleanest tool. Plugins belong at the exact seams where Vite owns the pipeline: module resolution (`resolveId`), source loading and transformation (`load`, `transform`), dev server middleware (`configureServer`), and HTML entry processing (`transformIndexHtml`). If a task doesn't touch the module graph, the dev server, or emitted HTML, an ordinary config option or a standalone npm script is cheaper to test and easier for the next engineer to read.

| Requirement | Recommended approach | Why use or skip a custom plugin |
| :--- | :--- | :--- |
| Static constants and env values | `define` or `import.meta.env` | Built-in config handles replacement with zero per-module hook overhead |
| Runtime build metadata without disk artifacts | Custom plugin (`resolveId` + `load`) | Serves Git and build info as an in-memory virtual module so the repo stays clean |
| Lightweight local mock API | Custom plugin (`apply: 'serve'` + `configureServer`) | Responds on the same origin as the Vite dev server without extra ports or proxies |
| Environment-gated `index.html` tags | Custom plugin (`configResolved` + `transformIndexHtml`) | Reads resolved `command` and `mode` and appends structured `HtmlTagDescriptor` entries |
| Post-build file copies, CI alerts, batch asset jobs | Standalone CLI script in `package.json` | Keeps non-module tasks outside the bundler graph so they stay easy to run and debug |

There are also clear cases where you shouldn't write a custom plugin at all. Don't rebuild an established official or community plugin from scratch just to avoid one dependency. Don't turn `configureServer` middleware into a stateful fake backend for end-to-end authentication or contract tests; use Playwright network interception or a dedicated mock server when test fidelity matters. And don't put slow synchronous network calls inside per-module hooks, because blocking module resolution stalls both cold dev server startup and HMR updates.

---

## 2. From dual-bundler Vite 7 to unified Rolldown in Vite 8

Before inspecting Vite's plugin internals, it helps to see what changed under the hood between Vite 7 and Vite 8. Through Vite 5, 6, and 7, Vite ran a dual-bundler architecture: Go-based `esbuild` handled dependency pre-bundling and TypeScript transpilation during development, while JavaScript-based `Rollup` produced the production bundle. That split gave Vite fast dev startup, but it forced dev and production through different parsers, transformers, and module resolvers.

```mermaid
flowchart TD
    V7["Vite 5-7 dual bundlers"] --> DEV7["Dev: esbuild pre-bundling"]
    V7 --> PROD7["Build: Rollup (single-threaded JS)"]
    V8["Vite 8 unified engine"] --> CORE8["Rolldown + Oxc (Rust)"]
    CORE8 --> DEV8["Dev: Rolldown pre-bundling"]
    CORE8 --> PROD8["Build: Rolldown native bundling"]
```

In practice, that dual-bundler split created two persistent headaches. The first was dual-bundler divergence: syntax or CommonJS/ESM interop that worked fine under esbuild in development could break under Rollup during a production build. The second was build throughput in large monorepos: once a project reached thousands of modules, single-threaded JavaScript parsing and chunking in Rollup became a clear CPU bottleneck.

Vite 8 (`v8.4.3`) consolidates both paths on `rolldown@~1.4.0`. Rolldown is written in Rust and builds on Oxc for parsing, resolution, and transformation, while preserving Rollup's plugin interface. Because `resolveId`, `load`, and `transform` keep the same contract, most well-behaved Vite 7 plugins continue working in Vite 8 without a rewrite.

| Dimension | Rollup (Vite 5–7 default) | Rolldown (Vite 8 default) |
| :--- | :--- | :--- |
| Implementation and threading | JavaScript on single-threaded Node.js | Native Rust binary with multithreaded parallel execution |
| Parser and transform core | Acorn in build, esbuild in dev | Single Oxc parser, resolver, and transformer across dev and build |
| Bundler config key | `build.rollupOptions` | `build.rolldownOptions` (with compatibility mapping) |
| Built-in core plugins | JS `@rollup/plugin-alias` and JS JSON plugin | Switches to Rust `nativeAliasPlugin` and `nativeJsonPlugin` where supported |
| Hook filtering | Manual `if` guard inside JS handler on every call | Declarative `filter` object evaluated in Rust before calling JS |
| Unsupported / changed hooks | `shouldTransformCachedModule` active | `shouldTransformCachedModule` is currently a no-op (`@deprecated` marker) |

Switching to Rolldown doesn't automatically make every build an order of magnitude faster. Native Rust code shrinks parsing and chunk generation time, but a synchronous JavaScript plugin that inspects every file in `transform` still forces Rolldown to cross the Rust-to-Node.js boundary on every module. When JS plugin work dominates the build, native speedups disappear behind bridge overhead. That's why declarative hook filters and environment scoping matter so much in Vite 8.

---

## 3. How Vite sorts plugins and scopes them per environment

In `packages/vite/src/node/plugin.ts`, Vite defines its core type as `export interface Plugin<A = any> extends RolldownPlugin<A>`. Every Vite plugin inherits Rolldown's universal hooks and adds Vite-specific controls and lifecycle hooks: `enforce`, `apply`, `applyToEnvironment`, `config`, `configEnvironment`, `configResolved`, `configureServer`, `transformIndexHtml`, and `hotUpdate`. I covered the basic lifecycle stages in [my overview of Vite plugin lifecycle hooks](/en/posts/vite-plugin-lifecycle-hooks-overview/). Here, I want to look one layer deeper at how Vite 8 actually sorts user plugins and resolves them per environment.

When Vite resolves configuration in `packages/vite/src/node/config.ts`, it flattens `config.plugins`, drops falsy entries, filters by `apply`, and passes the remaining plugins to `sortUserPlugins()`. That helper partitions user plugins into three buckets based on `enforce`:

```typescript
// packages/vite/src/node/config.ts (excerpt)
export function sortUserPlugins(
  plugins: (Plugin | Plugin[])[] | undefined,
): [Plugin[], Plugin[], Plugin[]] {
  const prePlugins: Plugin[] = []
  const postPlugins: Plugin[] = []
  const normalPlugins: Plugin[] = []

  if (plugins) {
    plugins.flat().forEach((p) => {
      if (p.enforce === 'pre') prePlugins.push(p)
      else if (p.enforce === 'post') postPlugins.push(p)
      else normalPlugins.push(p)
    })
  }

  return [prePlugins, normalPlugins, postPlugins]
}
```

Next, `resolvePlugins()` in `packages/vite/src/node/plugins/index.ts` interleaves `[prePlugins, normalPlugins, postPlugins]` with Vite's internal plugins in a strict seven-tier pipeline:

1. **Pre-optimization and alias setup**: `optimizedDepsPlugin`, `watchPackageDataPlugin`, `preAliasPlugin`, and `aliasPlugin`.
2. **User `enforce: 'pre'` plugins**: `...prePlugins`, which run before Vite's own resolver, CSS processor, and Oxc transformer.
3. **Vite core pipeline**: `oxcResolvePlugin`, `htmlInlineProxyPlugin`, `cssPlugin`, `oxcRuntimePlugin`, `oxcPlugin`, `nativeJsonPlugin`, `wasmHelperPlugin`, `webWorkerPlugin`, and `assetPlugin`.
4. **User normal plugins**: `...normalPlugins`, the default slot when `enforce` is omitted.
5. **Define, CSS post, HTML build, and build-pre plugins**: `definePlugin`, `cssPostPlugin`, `buildHtmlPlugin`, `...buildPlugins.pre`, `dynamicImportVarsPlugin`, and `importGlobPlugin`.
6. **User `enforce: 'post'` plugins**: `...postPlugins`.
7. **Build post and dev-server tail**: `...buildPlugins.post`, followed by internal server-only plugins (`clientInjectionsPlugin`, `cssAnalysisPlugin`, `importAnalysisPlugin`).

Knowing this exact sequence explains behavior that often surprises plugin authors. A normal plugin receives TypeScript code after `oxcPlugin` has already stripped types, whereas an `enforce: 'pre'` plugin sees raw TypeScript before Vite touches it. Similarly, even an `enforce: 'post'` plugin finishes before `importAnalysisPlugin` rewrites imports for the dev server.

On top of plugin-level `enforce`, individual hooks can set `order: 'pre' | 'post'` using the object hook syntax. `getSortedPluginsByHook()` in `plugins/index.ts` tracks `pre`, `normal`, and `post` insertion indexes and splices plugins directly into one sorted array per hook name, avoiding three extra temporary arrays. `createPluginHookUtils()` caches those sorted arrays in a `Map`, while `getPluginHookHandler()` wraps each handler in `tagHandlerErrors()` (cached in a `WeakMap`) so thrown errors automatically carry `err.plugin` and `err.hook`.

For multi-runtime apps (`client`, `ssr`, or custom edge runtimes), `apply: 'serve' | 'build'` isn't granular enough. Vite's Environment API adds `applyToEnvironment(environment)` and the `perEnvironmentPlugin()` helper in `plugin.ts`. When `resolveEnvironmentPlugins()` builds the plugin list for a specific environment, it calls `applyToEnvironment`:

- Returning `false` excludes the plugin from that environment.
- Returning `true` keeps the plugin as-is.
- Returning a `Plugin` or `Plugin[]` swaps in environment-specific plugin instances.

Vite's own `aliasPlugin` in `plugins/index.ts` uses this exact pattern. When `environment.config.isBundled` is `true` and no alias entry defines a JS `customResolver`, `applyToEnvironment` swaps `@rollup/plugin-alias` for `nativeAliasPlugin` from `rolldown/experimental` so alias resolution stays in Rust. Likewise, `oxcRuntimePlugin` returns `!environment.config.isBundled` from `applyToEnvironment` because Rolldown handles `@oxc-project/runtime` natively during builds.

> `resolveEnvironmentPlugins()` checks any plugin returned by `applyToEnvironment` against `ignoredEnvironmentPluginHooks` (`config`, `configEnvironment`, `configureServer`, `configResolved`). If any of those four hooks are present, Vite logs a one-time warning and ignores them, because app-level hooks have already run before environments are constructed.
{: .prompt-warning }

---

## 4. EnvironmentPluginContainer and Vite 8 hook filters

During `vite build`, Rolldown drives the universal plugin hooks directly. During `vite` dev, however, Vite serves individual ES modules on demand without bundling. To keep the same plugin contract working in both modes, `packages/vite/src/node/server/pluginContainer.ts` implements `EnvironmentPluginContainer`, which simulates Rolldown's build-phase hooks per `DevEnvironment`.

```mermaid
flowchart TD
    REQ["Module request (id)"] --> RES["resolveId (hookFirst)<br/>Check filter.id, return first hit"]
    RES --> LOAD["load (hookFirst)<br/>Check filter.id, return source"]
    LOAD --> TR["transform (hookSequential)<br/>filter: moduleType -> id -> code"]
    TR --> MAP["Combine sourcemapChain<br/>Serve ESM response"]
```

Three execution details in `EnvironmentPluginContainer` directly affect how you write and debug plugins:

- **`resolveId` is `hookFirst` and preserves `\0`**: The container loops through `getSortedPlugins('resolveId')` and breaks on the first non-null result. Before returning, it normalizes filesystem paths with `normalizePath(id)`, but explicitly skips normalization when `isExternalUrl(id) || id[0] === '\0'`. That check is what keeps virtual module IDs intact across Windows and POSIX platforms.
- **`load` is `hookFirst`, while `transform` is `hookSequential`**: `load` returns as soon as one plugin supplies source code. `transform` runs every matching plugin in order, threading updated `code` and `moduleType` forward and pushing each returned source map onto `ctx.sourcemapChain` for final combination.
- **Dev context boundaries**: `getModuleInfo(id)` wraps `{ id, meta }` in a `Proxy` that throws `[vite] The "${key}" property of ModuleInfo is not supported.` whenever a plugin reads a bundler-only property during dev. On the other hand, `this.meta` exposes `viteVersion`, `rollupVersion`, and `rolldownVersion` via `basePluginContextMeta`, and `this.environment` gives every non-global hook access to the active environment instance.

The biggest performance improvement for custom plugins in Vite 8 is the **declarative hook `filter`**. In older Rollup-style plugins, you wrote a plain function and checked `if (!id.endsWith('.feature.ts')) return null` on the first line. That guard is cheap in pure JS, but in a Vite 8 Rolldown build it forces Rust to cross into Node.js for every single module in the graph just to receive `null`.

In `packages/vite/src/node/plugin.ts`, `resolveId`, `load`, and `transform` accept an object hook with a `filter` field (`id` on `resolveId`/`load`, and `id`, `code`, and `moduleType` on `transform`):

```typescript
// Declarative Vite 8 Rolldown hook filter example
import type { Plugin } from 'vite';

export function filteredTransformPlugin(): Plugin {
  return {
    name: 'vite-plugin-filtered-transform',
    transform: {
      // Evaluated in Rust by Rolldown during builds, and by
      // EnvironmentPluginContainer before invoking the handler in dev.
      filter: {
        id: {
          include: [/\.feature\.ts$/],
          exclude: [/node_modules/],
        },
        code: '__FEATURE_FLAG__',
      },
      handler(code, id) {
        return code.replaceAll('__FEATURE_FLAG__', JSON.stringify(id));
      },
    },
  };
}
```

The same filter works consistently in dev mode too. `getCachedFilterForPlugin()` in `plugins/index.ts` compiles each plugin's filter once and stores it in a `WeakMap`. Inside `EnvironmentPluginContainer`, `resolveId`, `load`, and `transform` run `if (filter && !filter(...)) continue` before invoking the JS handler. Looking at `createFilterForTransform()` in `packages/vite/src/node/plugins/pluginFilter.ts`, Vite evaluates conditions from cheapest to most expensive: **`moduleType` → `id` → `code`**. If a module fails the `moduleType` or `id` check, Vite never scans the file contents for `code`. For `RegExp` filters, `pluginFilter.ts` also resets `pattern.lastIndex = 0` after each match so stateful `g` or `y` flags don't cause intermittent misses.

---

## 5. Examples 1 and 2: virtual module and dev mock middleware

With the sorting, environment, and filter mechanics clear, let's build the first two practical plugins. Both run cleanly in Vite 7 and Vite 8, and I'll note where to add Vite 8 declarative filters if you only target Vite 8+.

### Example 1: Virtual module plugin (`vite-plugin-build-info`)

When you want client code to log the current Git commit hash, build timestamp, and Node version without generating a JSON file in `src/`, a virtual module is the cleanest pattern. I covered advanced virtual module HMR invalidation separately in [my deep dive on Vite virtual modules](/en/posts/vite-plugin-virtual-modules-in-depth/); here I focus on the core resolution contract and Vite 8 optimization points.

```typescript
// plugins/buildInfoPlugin.ts
import type { Plugin } from 'vite';
import { execSync } from 'child_process';

export function buildInfoPlugin(): Plugin {
  const virtualModuleId = 'virtual:build-info';
  const resolvedVirtualModuleId = '\0' + virtualModuleId;

  let commitHash = 'unknown';
  try {
    commitHash = execSync('git rev-parse --short HEAD').toString().trim();
  } catch {
    commitHash = 'dev-workspace';
  }

  return {
    name: 'vite-plugin-build-info',

    // 1. Resolve the public virtual ID (in Vite 8+, you can add filter: { id: /^virtual:build-info$/ }).
    resolveId(id: string) {
      if (id === virtualModuleId) {
        return resolvedVirtualModuleId;
      }
      return null;
    },

    // 2. Supply generated source (in Vite 8+, you can add filter: { id: /^\0virtual:build-info$/ }).
    load(id: string) {
      if (id === resolvedVirtualModuleId) {
        const buildData = {
          commitHash,
          buildTime: new Date().toISOString(),
          nodeVersion: process.version,
          bundler: 'rolldown-ready',
          environment: process.env.NODE_ENV || 'development'
        };

        return `export default ${JSON.stringify(buildData, null, 2)};`;
      }
      return null;
    }
  };
}
```

Two details make this plugin behave well in real repositories. First, `execSync('git rev-parse --short HEAD')` runs once when the factory executes, not inside `load()`, so repeated module reloads don't spawn child processes. Second, returning `'\0' + virtualModuleId` triggers the `id[0] === '\0'` branch in `EnvironmentPluginContainer.resolveId()` and tells Rollup/Rolldown and other plugins not to treat the ID as a file on disk. If your project targets Vite 8+, converting `resolveId` and `load` to `{ filter: { id: ... }, handler(id) { ... } }` prevents Rolldown from invoking either JS hook for the rest of your module graph.

Add a TypeScript ambient declaration so client code gets full type checking:

```typescript
// src/vite-env.d.ts
declare module 'virtual:build-info' {
  interface BuildInfo {
    commitHash: string;
    buildTime: string;
    nodeVersion: string;
    bundler: string;
    environment: string;
  }
  const buildInfo: BuildInfo;
  export default buildInfo;
}

// src/main.ts
import buildInfo from 'virtual:build-info';

console.log('App initialized with Build Info:', buildInfo);
```

Running a production build confirms that Vite inlines the generated `buildData` object into the emitted bundle without writing any intermediate file to disk. Keep in mind that anything returned by a client-side virtual module is public browser JavaScript—stick to non-sensitive diagnostic values like commit hashes and timestamps, never API tokens or internal credentials.

![Build output showing the virtual build-info module](/assets/images/2026-10-11/vite-virtual-module-build-info-terminal.png)
_Figure 1. Production build output verifying that `virtual:build-info` resolves and inlines metadata without a disk file._

### Example 2: Dev server mock API middleware (`vite-plugin-mock-dev-server`)

When frontend work moves ahead of backend deployment, spinning up a separate Express server adds port management and proxy config you don't really need. Vite's dev server runs a `connect` middleware stack, so attaching a handler inside `configureServer` lets you serve mock JSON on the exact same origin. As documented in `plugin.ts`, middleware registered directly inside `configureServer` runs **before** Vite's internal middlewares, whereas returning a post-hook function (`return () => { ... }`) registers middleware **after** them. Because mock API routes must intercept requests before Vite's SPA HTML fallback, direct registration is the right choice here.

```typescript
// plugins/mockDevServerPlugin.ts
import type { Plugin, ViteDevServer } from 'vite';
import type { IncomingMessage, ServerResponse } from 'http';

export function mockDevServerPlugin(): Plugin {
  return {
    name: 'vite-plugin-mock-dev-server',
    // Restrict this plugin to the development server only.
    apply: 'serve',

    // Vite-specific development server hook.
    configureServer(server: ViteDevServer) {
      server.middlewares.use((req: IncomingMessage, res: ServerResponse, next: () => void) => {
        // 1. Handle GET /api/mock/ping.
        if (req.method === 'GET' && req.url === '/api/mock/ping') {
          res.setHeader('Content-Type', 'application/json');
          res.statusCode = 200;
          res.end(
            JSON.stringify({
              status: 'success',
              message: 'pong',
              source: 'vite-plugin-mock-dev-server',
              serverTime: new Date().toISOString()
            })
          );
          return;
        }

        // 2. Handle POST /api/mock/users.
        if (req.method === 'POST' && req.url === '/api/mock/users') {
          let body = '';
          req.on('data', (chunk) => {
            body += chunk;
          });
          req.on('end', () => {
            try {
              const parsed = JSON.parse(body || '{}');
              res.setHeader('Content-Type', 'application/json');
              res.statusCode = 200;
              res.end(
                JSON.stringify({
                  code: 200,
                  data: {
                    id: 'usr_99812',
                    name: parsed.name || 'Anonymous',
                    role: parsed.role || 'Member',
                    createdAt: new Date().toISOString()
                  }
                })
              );
            } catch {
              res.statusCode = 400;
              res.end(JSON.stringify({ error: 'Invalid JSON payload' }));
            }
          });
          return;
        }

        // Delegate unmatched requests to the rest of the Vite middleware stack.
        next();
      });
    }
  };
}
```

Always set `apply: 'serve'` on dev-only middleware plugins so `config.ts` filters them out during `vite build`. Also double-check that every handled branch exits with `return` and every unmatched request calls `next()`; forgetting `next()` stalls static assets and HMR sockets indefinitely. Calling the endpoints with `curl` against a running dev server verifies both valid JSON responses and the `400` malformed-payload branch without touching a backend process.

![Response from the Vite mock development endpoint](/assets/images/2026-10-11/vite-mock-dev-server-middleware-curl.png)
_Figure 2. Local `curl` verification of the `GET` and `POST` mock endpoints served by Vite's `connect` middleware._

---

## 6. Example 3: environment-gated HTML injection and wiring

The third plugin injects build metadata and an optional Google Analytics snippet into `index.html` based on the resolved Vite command and mode. It captures `isProduction` once in `configResolved(config)` and returns an array of `HtmlTagDescriptor` objects from `transformIndexHtml(html)`.

Checking `plugin.ts` for `transformIndexHtml` clarifies one subtle ordering rule: a plain function hook runs **after** Vite's internal HTML transform (after Vite injects bundled `<script>` and CSS links). If you need to rewrite raw HTML placeholders before Vite parses asset references, you must use the object form `{ order: 'pre', handler(html) { ... } }`. Since we're appending metadata and analytics tags into `<head>`, the default post-transform timing is what we want.

```typescript
// plugins/htmlEnvInjectPlugin.ts
import type { Plugin, HtmlTagDescriptor } from 'vite';

interface HtmlEnvInjectOptions {
  gaMeasurementId?: string;
  appVersion?: string;
}

export function htmlEnvInjectPlugin(options: HtmlEnvInjectOptions = {}): Plugin {
  let isProduction = false;

  return {
    name: 'vite-plugin-html-env-inject',

    // Read the final resolved command and mode once.
    configResolved(config) {
      isProduction = config.command === 'build' && config.mode === 'production';
    },

    // Vite-specific HTML entry transform hook.
    transformIndexHtml(html: string) {
      const tags: HtmlTagDescriptor[] = [];

      // 1. Always inject public build metadata into <head>.
      tags.push(
        {
          tag: 'meta',
          attrs: { name: 'build-version', content: options.appVersion || 'v1.0.0' },
          injectTo: 'head'
        },
        {
          tag: 'meta',
          attrs: { name: 'build-environment', content: isProduction ? 'production' : 'development' },
          injectTo: 'head'
        }
      );

      // 2. Inject analytics scripts only during a production build.
      if (isProduction && options.gaMeasurementId) {
        tags.push(
          {
            tag: 'script',
            attrs: {
              async: true,
              src: `https://www.googletagmanager.com/gtag/js?id=${options.gaMeasurementId}`
            },
            injectTo: 'head'
          },
          {
            tag: 'script',
            children: `
              window.dataLayer = window.dataLayer || [];
              function gtag(){dataLayer.push(arguments);}
              gtag('js', new Date());
              gtag('config', '${options.gaMeasurementId}');
            `,
            injectTo: 'head'
          }
        );
      }

      return {
        html,
        tags
      };
    }
  };
}
```

You can register all three plugins together in `vite.config.ts`. During `vite build`, `mockDevServerPlugin()` is dropped automatically because of `apply: 'serve'`, while `buildInfoPlugin()` and `htmlEnvInjectPlugin()` participate in the production output:

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import { buildInfoPlugin } from './plugins/buildInfoPlugin';
import { mockDevServerPlugin } from './plugins/mockDevServerPlugin';
import { htmlEnvInjectPlugin } from './plugins/htmlEnvInjectPlugin';

export default defineConfig({
  plugins: [
    buildInfoPlugin(),
    mockDevServerPlugin(),
    htmlEnvInjectPlugin({
      gaMeasurementId: 'G-XXXXXXX',
      appVersion: 'v1.4.2'
    })
  ]
});
```

Inspecting `dist/index.html` after a production build shows both `<meta>` tags and the analytics scripts inserted cleanly inside `<head>`. Before rolling this pattern out in production, check two security details: verify that your site's Content Security Policy (`script-src`) permits the inline `<script>` (or attach a nonce/hash), and validate `gaMeasurementId` against a strict allowlist pattern so untrusted config values can't inject arbitrary JavaScript into the template string.

![Emitted HTML containing the injected metadata and analytics tags](/assets/images/2026-10-11/vite-html-transform-injected-tags.png)
_Figure 3. Emitted `dist/index.html` showing the build metadata and production-only analytics tags inside `<head>`._

---

## 7. Production caveats, Rolldown migration checks, and summary

Getting a custom Vite plugin to pass a quick local smoke test is easy; keeping it fast and bug-free across Vite 8 Rolldown builds and multi-environment setups takes a few deliberate checks. Four edge cases from Vite's source code show up most often during migration.

> **Four Rolldown and Vite 8 plugin pitfalls to watch for**
> 1. **Missing declarative `filter` objects**: A plain `transform(code, id)` function without `filter` forces Rolldown to cross the Rust-to-JS bridge for every module in the build. Whenever a plugin targets specific extensions, paths, or code markers, declare `filter: { id, code, moduleType }`.
> 2. **App-level hooks inside `applyToEnvironment`**: Returning a plugin with `config`, `configEnvironment`, `configureServer`, or `configResolved` from `applyToEnvironment` triggers a warning and silently skips those hooks. Keep global config hooks at the top-level plugin and return only per-environment module hooks.
> 3. **Dev `ModuleInfo` proxy errors and HMR hook changes**: Reading unsupported `ModuleInfo` fields in dev throws from `EnvironmentPluginContainer.getModuleInfo()`. For custom HMR across multiple environments, migrate from legacy `handleHotUpdate` (`server.ws.send`) to `hotUpdate` (`this.environment.hot.send`).
> 4. **Rolldown no-op hooks and option keys**: `shouldTransformCachedModule` is currently a no-op in Vite 8's Rolldown integration, and bundler-specific options should be audited against `build.rolldownOptions` rather than `build.rollupOptions`.
{: .prompt-warning }

Before shipping a new custom plugin or upgrading an existing Rollup plugin to Vite 8, run through this five-point checklist:

- **Scope the runtime**: Set `apply: 'serve'` or `apply: 'build'` where appropriate, and use `applyToEnvironment` in SSR or worker projects so plugins don't run in irrelevant environments.
- **Protect virtual modules**: Prefix resolved virtual IDs with `\0` and audit generated client modules so secrets never leak into the browser bundle.
- **Minimize bridge calls**: Attach Vite 8 declarative `filter` objects on `resolveId`, `load`, and `transform`—or, if you must support older Vite versions, keep the cheapest early `return null` check at the top of the handler.
- **Verify both pipelines**: Test `vite` dev requests and `vite build` output (`dist/`) side by side to confirm mock routes vanish in production and HTML tags match the active mode.
- **Make ordering explicit**: Use `enforce: 'pre' | 'post'` or hook-level `order` whenever your plugin depends on running before `oxcPlugin` or after `cssPlugin`, and verify the result against Vite's seven-tier pipeline.

A Vite plugin isn't just an isolated callback object—it sits inside a coordinated pipeline built from `sortUserPlugins`, `resolvePlugins`, `resolveEnvironmentPlugins`, `EnvironmentPluginContainer`, and Rolldown's native hook filters. Once you align your hooks with those boundaries, custom plugins stay small, predictable, and fast across both Vite 7 and Vite 8.

### References

{% linkpreview "https://vite.dev/guide/api-plugin.html" %}

{% linkpreview "https://vite.dev/blog/announcing-vite8" %}

{% linkpreview "https://rolldown.rs/apis/plugin-api/hook-filters" %}
