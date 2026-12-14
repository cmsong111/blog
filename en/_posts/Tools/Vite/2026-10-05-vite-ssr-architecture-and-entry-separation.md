---
title: "Separating client and server entries in Vite SSR builds"
description: "Analyze Vite 8.4.3 SSR internals: entry separation, dual and multi-environment builds, ModuleRunner, streaming SSR, state escaping, and pitfalls."
date: 2026-10-05 12:00:00 +0900
tags: [vite, ssr, frontend, architecture]
alt_url: /posts/vite-ssr-architecture-and-entry-separation/
mermaid: true
---

> Vite exposes low-level SSR build and runtime primitives that let you split browser hydration from server HTML rendering without adopting a full meta-framework. Grounded in `vitejs/vite` `v8.4.3` source code, this post walks through entry separation, dual and `createBuilder` multi-environment builds, the move from `ssrLoadModule` to `RunnableDevEnvironment` and `ModuleRunner`, streaming SSR, XSS-safe state serialization, and production pitfalls.

> All internal file paths, option defaults, and runtime behaviors below were verified directly against `vitejs/vite` `v8.4.3` (`main`).
{: .prompt-info }

## 1. When to build on Vite's low-level SSR primitives

Most teams start an SSR project with Next.js, Nuxt, Astro, or React Router. Those frameworks bundle file-system routing, data loaders, asset preloading, and deployment adapters out of the box, which cuts setup time on greenfield apps. Still, a high-level framework can fight your existing backend architecture in real production environments.

The clearest case is embedding an SSR renderer directly inside an existing Node.js BFF or Express/Fastify service. If your service already enforces custom session signing, internal auth middleware, distributed tracing headers, or strict reverse-proxy routing rules, placing a separate meta-framework server in front of it adds network hops, splits deployment units, and duplicates request validation. Low-level Vite SSR also fits teams that want plain React or Vue component trees without locking routing or server mutations to a single framework's conventions.

Vite stays framework-agnostic at this layer. During development, it attaches to your HTTP server in middleware mode and transforms server modules on demand. During production builds, it compiles browser assets and server execution code into isolated output directories. If you want to see how a meta-framework builds on top of these exact primitives, I covered that layer in [how Astro wires Vite's Environment API](/en/posts/astro-vite-environment-api-and-virtual-modules/).

| Decision factor | Plain SPA (CSR) | Custom Vite low-level SSR | Meta-framework (Next.js, Nuxt, Astro) |
| :--- | :--- | :--- | :--- |
| Initial HTML, SEO, and TTFB | Empty shell until JS executes | Complete HTML on first response | Server render, streaming, and caching included |
| HTTP server and middleware control | Static file host only | Full control over Express or Fastify | Bounded by framework adapter hooks |
| Routing and data loading | Client router only | You design and maintain both | File routing, loaders, and actions built in |
| Operational overhead | Lowest | Medium to high (manifests, streams, security) | Concentrated in framework upgrades |
| Best fit | Internal admin tools behind auth | Existing Node BFFs, custom auth or routing | Public products, content, and e-commerce |

Knowing **when not to build custom Vite SSR** saves more engineering time than knowing how to wire it up. If your app sits behind a login wall and doesn't need search indexing or instant first paint on slow devices, SSR adds Node.js CPU pressure and cross-request memory risks for very little user gain. Likewise, a small team without dedicated platform engineers shouldn't rebuild file routing, route-level CSS preloading, error boundaries, and incremental caching from scratch. Unless you have a concrete server integration or runtime constraint that a meta-framework blocks, pick an established framework instead.

```mermaid
flowchart TD
    App["Shared app component (src/App.tsx)"]
    App --> ClientBuild["Client build (dist/client)"]
    App --> ServerBuild["Server SSR build (dist/server)"]
    ClientBuild --> Express["Production Express server"]
    ServerBuild --> Express
    Express -->|"HTML + escaped state"| Browser["Browser hydrateRoot"]
```

## 2. Separating client and server entries across the hydration boundary

A Vite SSR application compiles the same UI tree for two completely different runtimes. The browser bundle attaches event listeners to HTML that already exists in the document, while the server bundle takes a single HTTP request context and outputs HTML markup or a byte stream. Separating `entry-client.tsx` and `entry-server.tsx` around a runtime-neutral `App.tsx` keeps browser globals out of Node.js and server dependencies out of browser bundles.

**Keeping the shared component portable (`src/App.tsx`)**

Code inside `src/App.tsx` executes both in Node.js during SSR and in the browser during hydration. Never read `window`, `document`, or `localStorage` directly in the render body; push browser-only side effects into `useEffect` or guard them with `import.meta.env.SSR`. Pass request-scoped data through props or a per-request context provider instead of module-level variables so concurrent requests can't collide.

```tsx
// src/App.tsx
import React, { useState } from 'react';
import './App.css';

export interface UserState {
  id: number;
  role: string;
}

interface AppProps {
  initialUser?: UserState;
}

export const App: React.FC<AppProps> = ({ initialUser }) => {
  const [user] = useState<UserState>(initialUser ?? { id: 0, role: 'guest' });
  const [count, setCount] = useState(0);

  return (
    <div className="ssr-container">
      <header className="gnb">
        <h1>Namju's Commit Log</h1>
      </header>
      <main className="container">
        <h2>Initial HTML rendered on the server</h2>
        <p>User ID: {user.id} ({user.role})</p>
        <button
          className="interactive-btn"
          onClick={() => setCount((prev) => prev + 1)}
        >
          Hydration counter: {count}
        </button>
      </main>
    </div>
  );
};
```

**Client entry (`src/entry-client.tsx`) and server entry (`src/entry-server.tsx`)**

On the browser side, `entry-client.tsx` reads the bootstrap payload embedded by the server and calls `ReactDOM.hydrateRoot()` instead of `createRoot()`. Calling `createRoot()` throws away the server-rendered DOM nodes and rebuilds them from scratch, causing visible flicker and layout shifts. `hydrateRoot()` walks the existing DOM, verifies that the markup matches, and binds React's event handlers in place.

```tsx
// src/entry-client.tsx
import React from 'react';
import ReactDOM from 'react-dom/client';
import { App, type UserState } from './App';

declare global {
  interface Window {
    __INITIAL_STATE__?: {
      user: UserState;
    };
  }
}

const initialState = window.__INITIAL_STATE__;
const container = document.getElementById('app');

if (container) {
  // Attach React to existing server-rendered DOM nodes
  ReactDOM.hydrateRoot(
    container,
    <React.StrictMode>
      <App initialUser={initialState?.user} />
    </React.StrictMode>
  );
}
```

On the server side, `entry-server.tsx` accepts a per-request `RenderContext` containing the URL and authenticated user data, then returns the rendered HTML alongside the exact state object that the client needs for hydration. Because this file never enters the browser bundle, you can safely wire server-only routers (`StaticRouter`), request loggers, or telemetry hooks here.

```tsx
// src/entry-server.tsx
import React from 'react';
import ReactDOMServer from 'react-dom/server';
import { App, type UserState } from './App';

export interface RenderContext {
  url: string;
  user: UserState;
}

export interface RenderResult {
  html: string;
  initialState: {
    user: UserState;
  };
}

export function render(context: RenderContext): RenderResult {
  const initialState = { user: context.user };
  const html = ReactDOMServer.renderToString(
    <React.StrictMode>
      <App initialUser={context.user} />
    </React.StrictMode>
  );

  return { html, initialState };
}
```

**HTML template slots (`index.html`)**

The root `index.html` plays two roles: it's the entry point for Vite's client build, and it's the shell template your Node.js server populates on every SSR request. In development, `vite.transformIndexHtml` injects the HMR client script. In production, the client build rewrites `/src/entry-client.tsx` into hashed `<script type="module">` and `<link rel="stylesheet">` tags automatically.

```html
<!-- index.html -->
<!DOCTYPE html>
<html lang="en">
  <head>
    <meta charset="UTF-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1.0" />
    <title>Vite SSR Production</title>
    <!--app-head-->
  </head>
  <body>
    <div id="app"><!--app-html--></div>
    <!--app-state-->
    <script type="module" src="/src/entry-client.tsx"></script>
  </body>
</html>
```

Keep `<div id="app"><!--app-html--></div>` free of extra whitespace or line breaks between the container tag and the placeholder comment. Stray text nodes inside the hydration root are a frequent cause of React mismatch warnings when you later switch to streaming or fragment roots.

## 3. Dual bundling and createBuilder multi-environment internals

Production SSR requires two distinct build outputs: `dist/client` for public static assets and the rewritten `index.html`, and `dist/server` for the Node.js entry module. Keeping them in separate directories ensures your static file server never accidentally serves `entry-server.js` over HTTP. The classic CLI workflow runs two sequential builds in `package.json`:

```json
// package.json
{
  "name": "vite-ssr-app",
  "version": "1.0.0",
  "type": "module",
  "scripts": {
    "dev": "node server.js",
    "build:client": "vite build --ssrManifest --outDir dist/client",
    "build:server": "vite build --ssr src/entry-server.tsx --outDir dist/server",
    "build:ssr": "pnpm build:client && pnpm build:server",
    "serve": "cross-env NODE_ENV=production node server.js"
  }
}
```

Running `pnpm run build:ssr` produces the hashed browser bundle and the standalone server entry in two clean passes:

```bash
# Build client assets and the Node SSR entry separately
pnpm run build:ssr
```

![Output for the Vite client and SSR builds](/assets/images/2026-10-05/vite-ssr-build-dual-bundles.png)
_Figure 1. Dual Vite SSR build output separating public static assets in `dist/client` from `dist/server/entry-server.js`._

**Inside `build.ts`: how `build()` delegates to `createBuilder()`**

Reading `packages/vite/src/node/build.ts` in `vitejs/vite` `v8.4.3` shows how Vite unified single-target and multi-environment builds under one orchestration layer:

1. **Legacy `build()` as a thin wrapper**: `build(inlineConfig)` now calls `createBuilder(inlineConfig, true)` with `useLegacyBuilder = true`. That path initializes exactly one environment—`'ssr'` when `config.build.ssr` is truthy, otherwise `'client'`—and runs `builder.build(environment)`.
2. **SSR entry guard in `resolveRolldownOptions`**: Vite 8 uses Rolldown as its production bundler. `resolveRolldownOptions` checks `const ssr = environment.config.consumer === 'server'`. If `ssr` is true and the resolved `input` still ends with `.html`, Vite throws `rolldownOptions.input should not be an html file when building for SSR. Please specify a dedicated SSR entry.` That check prevents misconfigured SSR builds from silently trying to bundle `index.html`.
3. **Multi-environment orchestration via `createBuilder()` and `buildApp()`**: When you configure `builder` or call `createBuilder()` programmatically, Vite registers every environment in `config.environments` (`client`, `ssr`, plus any custom Worker or Edge targets). Calling `builder.buildApp()` runs plugin `buildApp` hooks in `'pre'` and `'normal'` order, executes `config.builder.buildApp(builder)`, and finishes with `'post'` hooks. If no hook triggers a build (`every(env => !env.isBuilt)`), Vite falls back to building each registered environment sequentially.
4. **Per-environment config and plugin isolation**: By default, `createBuilder()` sets `sharedConfigBuild: false` and `sharedPlugins: false`. It resolves a fresh `ResolvedConfig` and a fresh plugin array for each build environment because many production build plugins store single-bundle state on the plugin instance. Only plugins that explicitly opt in with `sharedDuringBuild: true` (or when `builder.sharedPlugins: true`) share state across `client` and `ssr`. For the exact hook execution sequence, see [Vite plugin lifecycle hooks overview](/en/posts/vite-plugin-lifecycle-hooks-overview/).

**Preload manifests and `ssr.external` / `ssr.noExternal`**

Passing `--ssrManifest` (or `build.ssrManifest: true`) on the client build activates `ssrManifestPlugin()` in `build.ts`, emitting `dist/client/.vite/ssr-manifest.json`. That JSON file maps module IDs to their emitted JS chunks, CSS stylesheets, and fonts. When your app uses route-level dynamic `import()`, the root `index.html` won't contain CSS links for lazy routes, which causes a flash of unstyled content (FOUC). On the server, you can look up the module IDs rendered for the current route in `ssr-manifest.json` and inject `<link rel="stylesheet">` and `<link rel="modulepreload">` tags into `<!--app-head-->`.

Dependency bundling for SSR is governed by `SSROptions` in `packages/vite/src/node/ssr/index.ts`:

- **Default Node externalization (`ssr.external`)**: With the default `ssr.target: 'node'`, Vite leaves `node_modules` packages external so Node.js resolves them natively using `ssr.resolve.externalConditions` (default `['node', 'module-sync']`).
- **Forcing Vite transformation (`ssr.noExternal`)**: If a dependency imports `.css`, `.vue`, or `.svelte` files directly—or ships broken CJS/ESM entry points that Node rejects—add it to `ssr.noExternal` so Vite compiles it into the server bundle. For non-Node runtimes such as Cloudflare Workers (`ssr.target: 'webworker'`), setting `noExternal: true` bundles dependencies into the worker artifact.

```ts
// vite.config.ts (Vite 6-8 multi-environment build config)
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';

export default defineConfig({
  plugins: [react()],
  environments: {
    client: {
      build: {
        outDir: 'dist/client',
        ssrManifest: true,
      },
    },
    ssr: {
      build: {
        outDir: 'dist/server',
        rolldownOptions: {
          input: 'src/entry-server.tsx',
        },
      },
    },
  },
  builder: {
    async buildApp(builder) {
      await builder.build(builder.environments.client);
      await builder.build(builder.environments.ssr);
    },
  },
  ssr: {
    noExternal: ['some-ui-kit-with-css'],
  },
});
```

## 4. Dev server evolution from ssrLoadModule to ModuleRunner

In production, Node.js imports the compiled `dist/server/entry-server.js`. During development, your server has to execute `src/entry-server.tsx` directly—including TypeScript, JSX, and CSS imports—without running a full build on every file save. Through Vite 5, `vite.ssrLoadModule()` paired with `vite.ssrFixStacktrace()` was the standard pattern. Starting with Vite 6's Environment API and continuing in Vite 8 (`v8.4.3`), that legacy path has been superseded by `RunnableDevEnvironment` and `ModuleRunner`.

**What `ssrLoadModule` actually does in Vite `v8.4.3`**

In `packages/vite/src/node/server/index.ts`, `server.ssrLoadModule`, `server.ssrFixStacktrace`, and `server.ssrRewriteStacktrace` all call `warnFutureDeprecation(config, 'removeSsrLoadModule')`. The warning on `ssrFixStacktrace` states directly: *"ssrFixStacktrace doesn't need to be used for Environment Module Runners."*

Looking inside `packages/vite/src/node/ssr/ssrModuleLoader.ts` reveals why. `ssrLoadModule` no longer has its own custom module evaluator—it's a compatibility wrapper around `ModuleRunner`:

1. It retrieves `server.environments.ssr` and asserts `isRunnableDevEnvironment(environment)`. If the `ssr` environment isn't runnable in the current process, it throws immediately.
2. It lazily constructs `SSRCompatModuleRunner extends ModuleRunner` with `hmr: false`, `sourcemapInterceptor: false`, `createImportMeta: createNodeImportMeta`, and `new ESModulesEvaluator()`.
3. It overrides `directRequest()` to mirror evaluated module exports and errors onto legacy graph fields (`viteMod.ssrModule` and `viteMod.ssrError`).

In other words, calling `vite.ssrLoadModule()` in Vite 8 already runs `ModuleRunner` under the hood, but with server HMR and automatic source map interception deliberately switched off.

**Inside `RunnableDevEnvironment` and `createServerModuleRunner`**

The modern path lives in `packages/vite/src/node/server/environments/runnableEnvironment.ts` and `packages/vite/src/node/ssr/runtime/serverModuleRunner.ts`:

- **Lazy `runner` getter**: `createRunnableDevEnvironment` defaults `context.transport` to `createServerHotChannel()` and `context.hot` to `true`. Accessing `environment.runner` lazily invokes `createServerModuleRunner(this, this._runnerOptions)`.
- **In-process transport (`createServerModuleRunnerTransport`)**: Instead of opening a WebSocket like the browser client, the runner connects directly to `NormalizedServerHotChannel`'s `outsideEmitter` and `innerEmitter` in memory. Module fetches and HMR invalidations pass across the same Node process without socket serialization overhead.
- **Native source maps and server HMR**: `resolveSourceMapOptions` selects `'node'` automatically when `process.setSourceMapsEnabled` is available, falling back to a `prepareStackTrace` interceptor otherwise. Stack traces from SSR exceptions map back to original TypeScript lines without calling `vite.ssrFixStacktrace()`. `createServerModuleRunner` also enables server-side HMR via `createHMROptions` and wires `rolldownRuntime: environment.config.isBundled` for Vite 8's bundled dev mode.

| Capability | Legacy `vite.ssrLoadModule()` | Vite 6–8 `RunnableDevEnvironment.runner` |
| :--- | :--- | :--- |
| Internal class (`v8.4.3`) | `SSRCompatModuleRunner` (`hmr: false`, `sourcemapInterceptor: false`) | `createServerModuleRunner` (HMR and source maps enabled) |
| Stack trace mapping | Manual `vite.ssrFixStacktrace(e)` required | Automatic via `process.setSourceMapsEnabled` / `prepareStackTrace` |
| Server-side HMR | Disabled | Enabled over in-process `ServerHotChannel` |
| Non-Node runtime support | Coupled to the main Node process | Decoupled via custom `ModuleRunnerTransport` (Workers, subprocesses) |
| Lifecycle status | Marked for `removeSsrLoadModule` deprecation | Official recommended API |

```mermaid
flowchart TD
    Req["Dev request (GET /dashboard)"] --> Express["Express middleware server"]
    Express --> ViteMW["vite.middlewares (client modules)"]
    Express --> Transform["vite.transformIndexHtml(url, html)"]
    Express --> Runner["ssrEnv.runner.import('/src/entry-server.tsx')"]
    Runner -->|"In-process ServerHotChannel"| Env["RunnableDevEnvironment (ssr)"]
    Env --> Resp["Rendered HTML + mapped stack traces"]
```

Wiring `RunnableDevEnvironment` into an Express dev server takes only a few lines. Check `isRunnableDevEnvironment(vite.environments.ssr)` and import your server entry through `ssrEnv.runner.import()`:

```ts
// server-dev-snippet.ts (Express dev middleware integration)
import { createServer as createViteServer, isRunnableDevEnvironment } from 'vite';

const vite = await createViteServer({
  server: { middlewareMode: true },
  appType: 'custom',
});

app.use(vite.middlewares);

// Inside the SSR request handler
const ssrEnv = vite.environments.ssr;
if (!isRunnableDevEnvironment(ssrEnv)) {
  throw new Error("Vite 'ssr' environment is not runnable in this process.");
}

const rawTemplate = fs.readFileSync(path.resolve(__dirname, 'index.html'), 'utf-8');
const template = await vite.transformIndexHtml(url, rawTemplate);
const { render } = await ssrEnv.runner.import('/src/entry-server.tsx');
```

## 5. Streaming SSR and XSS-safe initial state serialization

`ReactDOMServer.renderToString()` works well for small, synchronous trees, but it creates two bottlenecks once pages fetch upstream data or render large lists. First, the server can't send a single byte of HTML until the entire component tree finishes rendering, which inflates Time to First Byte (TTFB). Second, `renderToString()` blocks Node's single-threaded event loop synchronously, driving up tail latency for every other concurrent user on that instance.

**Streaming HTML with `renderToPipeableStream`**

In React 18+, `renderToPipeableStream()` lets you flush the document head and page shell immediately while `<Suspense>` boundaries stream in as their data resolves. Split the built `index.html` at `<!--app-html-->` into `htmlStart` and `htmlEnd`, send `htmlStart` as soon as `onShellReady` fires, and close the response with `htmlEnd` once the stream finishes.

```tsx
// src/entry-server-stream.tsx
import React from 'react';
import { renderToPipeableStream, type RenderToPipeableStreamOptions } from 'react-dom/server';
import { App, type UserState } from './App';

export function renderStream(
  user: UserState,
  options: RenderToPipeableStreamOptions
) {
  return renderToPipeableStream(
    <React.StrictMode>
      <App initialUser={user} />
    </React.StrictMode>,
    options
  );
}
```

For interactive browsers, trigger streaming inside `onShellReady` to get the fastest first paint. For search engine crawlers that expect a complete static document (detected with `isbot(req.headers['user-agent'])`), wait for `onAllReady` instead. Always attach an `abort()` timeout so a stalled upstream query can't hold open a Node HTTP socket indefinitely.

```ts
// Express streaming handler excerpt
import { Transform } from 'node:stream';

const [htmlStart, htmlEnd] = template.split('<!--app-html-->');
let didError = false;

const { pipe, abort } = renderStream(user, {
  onShellError() {
    res.status(500).set({ 'Content-Type': 'text/html' }).send('<h1>Render Error</h1>');
  },
  onShellReady() {
    res.status(didError ? 500 : 200).set({ 'Content-Type': 'text/html; charset=utf-8' });
    const transformStream = new Transform({
      transform(chunk, encoding, callback) {
        res.write(chunk, encoding);
        callback();
      },
    });
    res.write(htmlStart);
    transformStream.on('finish', () => {
      res.end(htmlEnd.replace('<!--app-state-->', () => stateScript));
    });
    pipe(transformStream);
  },
  onError(error) {
    didError = true;
    console.error('SSR stream error:', error);
  },
});

setTimeout(() => abort(), 10_000);
```

**Preventing XSS in bootstrap state and the `String.replace` trap**

Embedding `<script>window.__INITIAL_STATE__=${JSON.stringify(initialState)}</script>` directly into HTML opens a script-breakout XSS vulnerability. `JSON.stringify()` produces valid JSON, not HTML-safe script content. If any user-controlled field contains `</script><script>alert(document.cookie)</script>`, the browser's HTML parser closes the `<script>` tag mid-string and executes the injected payload immediately.

Escape `<`, `>`, `&`, and JavaScript line separators (`\u2028`, `\u2029`) before placing JSON inside an inline script, or use a battle-tested serializer such as `devalue` or `serialize-javascript`:

```ts
// Safe bootstrap state serializer
const ESCAPE_MAP: Record<string, string> = {
  '<': '\\u003c',
  '>': '\\u003e',
  '&': '\\u0026',
  '\u2028': '\\u2028',
  '\u2029': '\\u2029',
};

export function serializeState(data: unknown): string {
  return JSON.stringify(data).replace(/[<>&\u2028\u2029]/g, (ch) => ESCAPE_MAP[ch]);
}
```

If you enforce a strict Content Security Policy that forbids `'unsafe-inline'` scripts, skip executable inline scripts entirely. Emit `<script id="__INITIAL_STATE__" type="application/json">` with the escaped payload, then parse `document.getElementById('__INITIAL_STATE__')!.textContent` inside `entry-client.tsx`.

> Never pass a raw string as the second argument to `template.replace('<!--app-html-->', appHtml)`. JavaScript interprets `$$`, `$&`, `` $` ``, and `$'` inside replacement strings as special patterns, so rendered content containing `$&` will corrupt the output by reinserting `<!--app-html-->` into the page. Always pass a function callback—`template.replace('<!--app-html-->', () => appHtml)`—so the replacement is inserted verbatim.
{: .prompt-warning }

## 6. Production Express SSR server and response verification

When combining development and production modes in a single `server.js`, keep file I/O and module imports out of the hot request path in production. Read `dist/client/index.html` and import `./dist/server/entry-server.js` once during server startup, then reuse both in memory. Also pass `{ extensions: [] }` to `sirv` so requests for `/` don't match `dist/client/index.html` as a static file and bypass your SSR handler.

```ts
// server.js (Unified dev RunnableDevEnvironment + production dual-bundle server)
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import express from 'express';
import compression from 'compression';
import sirv from 'sirv';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const isProduction = process.env.NODE_ENV === 'production';
const port = Number(process.env.PORT) || 5173;

const ESCAPE_MAP = {
  '<': '\\u003c',
  '>': '\\u003e',
  '&': '\\u0026',
  '\u2028': '\\u2028',
  '\u2029': '\\u2029',
};

function serializeState(data) {
  return JSON.stringify(data).replace(/[<>&\u2028\u2029]/g, (ch) => ESCAPE_MAP[ch]);
}

async function createServer() {
  const app = express();
  let vite;
  let prodTemplate = '';
  let prodRender = null;

  if (isProduction) {
    // Load the built HTML template and SSR entry once at startup
    prodTemplate = fs.readFileSync(
      path.resolve(__dirname, 'dist/client/index.html'),
      'utf-8'
    );
    const serverEntry = await import('./dist/server/entry-server.js');
    prodRender = serverEntry.render;

    app.use(compression());
    app.use(
      sirv(path.resolve(__dirname, 'dist/client'), {
        extensions: [],
        immutable: true,
        maxAge: 31536000,
      })
    );
  } else {
    // Attach Vite in middleware mode with RunnableDevEnvironment
    const { createServer: createViteServer } = await import('vite');
    vite = await createViteServer({
      server: { middlewareMode: true },
      appType: 'custom',
    });
    app.use(vite.middlewares);
  }

  // Catch-all SSR middleware (compatible with Express 4 and 5)
  app.use(async (req, res) => {
    const url = req.originalUrl;

    try {
      let template;
      let render;

      if (isProduction) {
        template = prodTemplate;
        render = prodRender;
      } else {
        const { isRunnableDevEnvironment } = await import('vite');
        const ssrEnv = vite.environments.ssr;
        if (!isRunnableDevEnvironment(ssrEnv)) {
          throw new Error("Vite 'ssr' environment is not runnable.");
        }
        const rawHtml = fs.readFileSync(path.resolve(__dirname, 'index.html'), 'utf-8');
        template = await vite.transformIndexHtml(url, rawHtml);
        const mod = await ssrEnv.runner.import('/src/entry-server.tsx');
        render = mod.render;
      }

      // Build fresh per-request state; never mutate shared module state
      const requestUser = { id: 1, role: 'admin' };
      const { html: appHtml, initialState } = render({ url, user: requestUser });

      const stateScript = `<script>window.__INITIAL_STATE__=${serializeState(initialState)}</script>`;
      const finalHtml = template
        .replace('<!--app-html-->', () => appHtml)
        .replace('<!--app-state-->', () => stateScript);

      res.status(200).set({ 'Content-Type': 'text/html; charset=utf-8' }).end(finalHtml);
    } catch (err) {
      console.error('SSR Render Error:', err);
      // Never leak internal stack traces to production clients
      res.status(500).end(isProduction ? 'Internal Server Error' : err.stack);
    }
  });

  app.listen(port, () => {
    console.log(`Server listening on http://localhost:${port}`);
  });
}

createServer();
```

Start the production server and inspect the raw HTTP response with `curl` before opening a browser. That proves the server is returning populated markup and escaped state without executing any client JavaScript.

```bash
# Start the production SSR server
pnpm serve

# Inspect headers and raw HTML from another terminal
curl -i http://localhost:5173/
```

![Server-rendered markup and bootstrap state in the HTTP response](/assets/images/2026-10-05/vite-ssr-curl-html-response.png)
_Figure 2. `curl -i` output confirming server-rendered DOM inside `#app` alongside the serialized `__INITIAL_STATE__` payload._

Check three things beyond the `200 OK` status code. First, confirm `<div id="app">` contains real rendered elements (`<header>`, `<main>`, and the button) with no leftover `<!--app-html-->` comments. Second, inspect `__INITIAL_STATE__` to make sure no auth tokens or secrets leaked into the HTML and that `<` characters appear as `\u003c`. Third, open the URL in a browser, verify zero hydration mismatch warnings in DevTools, and click the counter button to confirm event bindings attached cleanly.

## 7. Production pitfalls and deployment checklist

Getting HTML back on `localhost` is only half the work. Under real multi-user traffic, custom SSR servers fail in ways that never happen in client-only SPAs.

> **Cross-request state pollution**: A Node.js SSR server handles hundreds of concurrent users inside one process and one module cache. If you instantiate a Redux or Zustand store, a TanStack Query `QueryClient`, a singleton Axios auth header, or a router instance at module scope, User A's session data can render directly into User B's HTML response. Always create fresh store and cache instances inside `render(context)` for every request.
{: .prompt-warning }

1. **Hydration mismatches from nondeterministic renders**: Formatting dates with `toLocaleDateString()` on a UTC server and a KST browser—or branching on `Date.now()`, `Math.random()`, or `window.innerWidth` during render—forces React to discard the server DOM and re-render the whole subtree on the client. Compute locale-sensitive values on the server and pass them through initial state, or defer browser-only measurements to `useEffect`.
2. **CJS/ESM interop failures missing from `ssr.noExternal`**: Third-party UI packages often work in Vite dev mode because Vite transforms them, then crash in production Node.js with `ERR_UNSUPPORTED_DIR_IMPORT` or `Unknown file extension ".css"` because `node_modules` stays external by default. Add offending packages to `ssr.noExternal` and run a CI smoke test against the production build (`pnpm build:ssr && pnpm serve`), not just the dev server.
3. **Leaked timers, listeners, and unaborted streams**: Any `setInterval`, global event listener, or WebSocket subscription opened during an SSR render lives forever in the Node heap because there is no browser tab to close. Guard side effects so they never run on the server, and wire `req.on('close', () => abort())` when using `renderToPipeableStream()`.
4. **Oversized bootstrap payloads (double data serialization)**: Dumping entire API responses into `__INITIAL_STATE__` bloats the HTML document by hundreds of kilobytes, slowing both TTFB and HTML parsing. Serialize only the minimal fields that client hydration actually reads.

### Pre-deployment checklist

- [ ] `dist/client` and `dist/server` are written to separate directories, `sirv` serves only `dist/client`, and `extensions: []` prevents static `index.html` from bypassing SSR.
- [ ] Development middleware uses `isRunnableDevEnvironment(vite.environments.ssr)` and `ssrEnv.runner.import()` instead of the deprecated `vite.ssrLoadModule()` / `ssrFixStacktrace()` pair.
- [ ] Bootstrap state escapes `<`, `>`, `&`, `\u2028`, and `\u2029` (or uses `<script type="application/json">`), and template injection uses function callbacks (`replace(..., () => value)`).
- [ ] An integration test fires concurrent requests with two distinct user contexts and asserts that neither response contains the other user's state.
- [ ] Production error handlers hide stack traces from clients, and streaming endpoints enforce an explicit `abort()` timeout.

### References

{% linkpreview "https://vite.dev/guide/ssr.html" %}

{% linkpreview "https://vite.dev/guide/api-environment.html" %}

{% linkpreview "https://vite.dev/guide/api-environment-runtimes.html" %}
