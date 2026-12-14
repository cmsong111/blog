---
title: "Building UI-agnostic renderer contracts from @astrojs/react"
description: "How withastro/astro's @astrojs/react splits Vite compilation from SSR renderers, re-exports modules for pnpm, and guards against JSX conflicts."
date: 2026-12-12 12:00:00 +0900
tags: [vite, vite-plugin, ssr, architecture, frontend]
alt_url: /posts/astro-react-integration-ui-agnostic-renderer/
mermaid: true
---

> When an internal web framework imports `react-dom/server` inside its core, every React major upgrade turns into an organization-wide migration bottleneck. Inspecting `withastro/astro`'s `@astrojs/react` package shows how to keep framework core code unaware of UI libraries through clean renderer contracts and package boundaries.

> This post references `withastro/astro` (`astro@7.5.1`, `@astrojs/react@7.1.10`) inspected in December 2026.
{: .prompt-info }

## 1. The structural cost of coupling framework core to one UI library

Early internal web frameworks and BFF layers almost always start with the same shortcut: "Everyone in the company uses React, so let's import `react` and `react-dom/server` directly in core." For the first few months, that choice feels practical. Configuration stays short, types are simple, and the first two apps ship quickly. Once five or ten product teams share that platform and the first major React release lands, that shortcut becomes an organizational bottleneck.

The first failure mode is forced version lockstep. Product teams rarely upgrade from React 18 to React 19 on the same schedule. High-risk billing or checkout apps stay pinned to an older release while new teams want React Compiler and fresh server rendering primitives right away. If core depends directly on React, the platform team faces two painful options: stuff version-specific branches into core rendering code, or fork the framework into two parallel major lines and double maintenance work.

The second failure mode is multi-framework coexistence. Acquisitions bring in legacy Vue admin portals, and performance-sensitive marketing pages often push for Preact, Svelte, or Solid to trim client JavaScript. When core assumes React component signatures and calls `renderToReadableStream` directly, adding a second UI library forces changes across routing, streaming, hydration loaders, and bundler setup.

The third failure mode is tangling build-time transforms with runtime rendering. Turning JSX into JavaScript and wiring Fast Refresh in development are bundler responsibilities. Turning a component tree into an HTML stream on the server and attaching browser event listeners are runtime renderer responsibilities. Mixing both into a single package means a compiler switch—such as moving from Babel to OXC and Rolldown—puts your entire SSR runtime at risk.

Astro blocks all three failure modes by keeping `astro` core ignorant of React, Vue, Svelte, and Solid. Core defines only a generic renderer contract (`AstroRenderer`) for identifying components, rendering HTML on the server, and hydrating them in the browser. All React support lives outside core in **`@astrojs/react`** and its lower-level runtime package **`@astrojs/react-renderer`**. Reading that source code gives you a concrete blueprint for designing multi-UI seams in an internal platform.

## 2. Splitting Vite compilation from the renderer in @astrojs/react

Opening `packages/integrations/react/src/index.ts` shows that `@astrojs/react` isn't a monolithic framework plugin. It's a thin adapter that wires two independent layers into Astro's lifecycle hooks.

```ts
// withastro/astro: packages/integrations/react/src/index.ts (excerpt)
import { reexportRenderer } from '@astrojs/internal-helpers/renderer';
import viteReact, { type Options as ViteReactPluginOptions } from '@vitejs/plugin-react';
import type { AstroIntegration, AstroRenderer } from 'astro';
import react, { getReactMajorVersion } from '@astrojs/react-renderer';

const fromRendererPackage = (renderer: AstroRenderer) =>
  reexportRenderer(renderer, '@astrojs/react-renderer', '@astrojs/react');

export default function (options: ReactIntegrationOptions = {}): AstroIntegration {
  if ('babel' in options) {
    throw new Error(
      'The @astrojs/react babel option has been removed. Configure @rolldown/plugin-babel in vite.plugins for custom Babel transforms.',
    );
  }
  const { include, exclude, compiler, experimentalReactChildren, experimentalDisableStreaming } =
    options;
  const reactRenderer = fromRendererPackage(
    react({
      include,
      exclude,
      experimentalReactChildren,
      experimentalDisableStreaming,
    }),
  );

  return {
    name: '@astrojs/react',
    hooks: {
      'astro:config:setup': ({ command, addRenderer, updateConfig, injectScript }) => {
        // 1. Register SSR and client hydration entrypoints
        addRenderer(reactRenderer);
        // 2. Delegate JSX transforms and Fast Refresh to @vitejs/plugin-react
        updateConfig({
          vite: {
            plugins: [
              viteReact({
                include,
                exclude: withDefaultExclude(exclude),
                compiler: compiler && {
                  target: `${getReactMajorVersion()}` as '17' | '18' | '19',
                  ...(typeof compiler === 'object' ? compiler : {}),
                },
              }),
            ],
          },
        });
        // 3. Inject dev Fast Refresh preamble before any island hydrates
        if (command === 'dev') {
          injectScript('before-hydration', viteReact.preambleCode.replace(`__BASE__`, '/'));
        }
      },
    },
  };
}
```

Look closely at what `astro:config:setup` does—and what it refuses to do. It performs exactly three steps:

1. It registers the runtime renderer contract with `addRenderer(reactRenderer)`.
2. It delegates JSX compilation and HMR transforms to the official `@vitejs/plugin-react` plugin through `updateConfig({ vite: { plugins: [...] } })`.
3. In `dev` mode only, it injects the Fast Refresh preamble into the `before-hydration` script stage.

```mermaid
flowchart TD
    A["@astrojs/react (Integration Adapter)"] --> B["addRenderer() (@astrojs/react-renderer Contract)"]
    A --> C["updateConfig() (@vitejs/plugin-react Delegation)"]
    A --> D["injectScript('before-hydration') (Dev Preamble)"]
    B --> E["Astro Core Runtime (UI-Agnostic)"]
    C --> E
    D --> E
```

This split holds up well over time because compilation and rendering change on different schedules. When Vite shifts JSX transforms from esbuild to OXC/Rolldown or updates React Compiler hooks, `@astrojs/react-renderer`'s SSR and hydration code barely moves. Conversely, adding runtime flags like `experimentalDisableStreaming` or `experimentalReactChildren` never touches the Vite compiler plugin.

Internal platform teams often fall into the trap of writing one giant custom Vite plugin that handles JSX transforms, HMR, SSR entrypoints, and client hydration all at once. The moment you do that, your platform team owns every upstream sourcemap bug, React Compiler update, and Vite major upgrade by hand. Composing official Vite plugins inside a thin integration adapter while isolating SSR and hydration in a separate renderer package keeps maintenance costs predictable.

## 3. Package boundaries with reexportRenderer for pnpm and Container API

Digging one layer deeper reveals another deliberate indirection. `@astrojs/react` doesn't implement `server.ts` or `client.ts` itself. Both files are one-line re-exports pointing to `@astrojs/react-renderer`:

```ts
// withastro/astro: packages/integrations/react/src/server.ts
export { default } from '@astrojs/react-renderer/server.js';

// withastro/astro: packages/integrations/react/src/client.ts
export { default } from '@astrojs/react-renderer/client.js';
```

Why split `@astrojs/react` and `@astrojs/react-renderer` into two packages only to re-export the entrypoints? Two practical constraints drive this design.

First, **a pure data renderer is reusable outside the Astro CLI**. In `packages/renderers/react/src/index.ts`, the `react()` helper returns a plain `AstroRenderer` data object without touching Astro's integration hook lifecycle. That object declares version-appropriate server and client entrypoints, Vite `optimizeDeps` (`include` and `exclude` lists for both client and server), `dedupe: ['react', 'react-dom']` to prevent duplicate React instances, and `noExternal` entries for packages like `@mui/material` and `@babel/runtime` that break when externalized during SSR. Because it's plain data, lower-level tools like `@astrojs/vite-plugin-astro` and Astro's Container API can consume the renderer directly without loading build-time integration plumbing.

Second, **pnpm's strict non-hoisting node_modules breaks transitive module IDs**. A user's `package.json` lists `@astrojs/react`, not `@astrojs/react-renderer`. Under pnpm, transitive dependencies aren't hoisted to the project root. If `AstroRenderer` leaves `serverEntrypoint` pointing to `@astrojs/react-renderer/server.js`, Vite and Node fail to resolve that specifier from the user's workspace root.

Astro solves this with `reexportRenderer` from `@astrojs/internal-helpers/renderer`:

```ts
// withastro/astro: packages/internal-helpers/src/renderer.ts (excerpt)
export function reexportRenderer<T extends RendererModuleIds>(
  renderer: T,
  rendererPackage: string,
  integrationPackage: string,
): T {
  const toIntegration = (id: string) => {
    if (id.startsWith(`${rendererPackage}/`))
      return integrationPackage + id.slice(rendererPackage.length);
    // Preserve Vite optimizeDeps nested dependency syntax ('pkg > dep')
    if (id.startsWith(`${rendererPackage} > `)) return `${integrationPackage} > ${id}`;
    return id;
  };
  // Remaps clientEntrypoint, serverEntrypoint, optimizeDeps, and noExternal
  // ...
}
```

Notice how thorough that remapping is. It rewrites `serverEntrypoint` and `clientEntrypoint` from `@astrojs/react-renderer/...` to `@astrojs/react/...`, prefixes nested `optimizeDeps.include` chains (`@astrojs/react > @astrojs/react-renderer > ...`), keeps both package names inside `optimizeDeps.exclude`, and adds `@astrojs/react` to `noExternal` whenever `@astrojs/react-renderer` appears there. If you maintain an internal meta-framework inside a [pnpm workspaces monorepo](/en/posts/vite-pnpm-workspaces-monorepo-setup/) where a wrapper package exposes internal renderer packages, you'll hit this exact resolution bug unless you remap module IDs the same way.

The same boundary thinking applies to `packages/integrations/react/src/container-renderer.ts`:

```ts
// withastro/astro: packages/integrations/react/src/container-renderer.ts
import { reexportRenderer } from '@astrojs/internal-helpers/renderer';
import type { AstroRenderer } from 'astro';
import {
  getContainerRenderer as getRendererPackageContainerRenderer,
  getRenderer as getRendererPackageRenderer,
} from '@astrojs/react-renderer/container-renderer';

const fromRendererPackage = (renderer: AstroRenderer) =>
  reexportRenderer(renderer, '@astrojs/react-renderer', '@astrojs/react');

export function getRenderer(...args: Parameters<typeof getRendererPackageRenderer>): AstroRenderer {
  return fromRendererPackage(getRendererPackageRenderer(...args));
}

export function getContainerRenderer(): AstroRenderer {
  return fromRendererPackage(getRendererPackageContainerRenderer());
}
```

In `index.ts`, importing `getContainerRenderer` from the root `@astrojs/react` package now logs a deprecation warning and directs callers to `@astrojs/react/container-renderer`. Splitting that subpath in `package.json`'s `exports` map keeps runtime-only Container API hosts and unit test runners from pulling in build-time dependencies like `@vitejs/plugin-react`.

## 4. Targeting React 17, 18, and 19, removing babel, and guarding Vite 8 OXC

Moving React out of core doesn't make ecosystem churn disappear—it concentrates that churn in the adapter where it belongs. Three defensive details in `packages/integrations/react/src/index.ts` show how `@astrojs/react` absorbs real-world version and toolchain shifts.

First, **automatic React major version detection keeps compiler output aligned with the installed runtime**. `@astrojs/react`'s `peerDependencies` span React 17, 18, and 19. React 17 needs legacy `server-v17.js` and `client-v17.js` entrypoints rather than `react-dom/client`'s `createRoot`, and React Compiler emits different helper calls depending on the React major version. Instead of asking every developer to repeat their React version in config, `@astrojs/react` reads `getReactMajorVersion()` from `@astrojs/react-renderer` and passes `'17' | '18' | '19'` into `compiler.target`. If a user supplies an object like `compiler: { target: '18' }`, object spread lets them override the default cleanly.

Second, **removed options fail fast with a concrete migration path**. Earlier versions of `@astrojs/react` accepted a `babel` option for custom Babel plugins. With Vite 8 and `@vitejs/plugin-react` v6 shifting default JSX transforms to OXC, that option is gone. Silently ignoring unknown keys would leave teams debugging why their Babel plugins stopped running. Instead, `index.ts` checks `if ('babel' in options)` immediately and throws an error telling the caller to configure `@rolldown/plugin-babel` in `vite.plugins`. Fast, actionable errors on breaking changes save platform teams hours of support threads.

Third, **`withDefaultExclude` protects `.astro` virtual modules from Vite 8's OXC JSX refresh filter**:

```ts
// withastro/astro: packages/integrations/react/src/index.ts (excerpt)
/**
 * Adds the default exclusions to `exclude`. In Vite 8, @vitejs/plugin-react sets
 * jsxRefreshInclude/jsxRefreshExclude, which controls vite:oxc's JSX refresh filter. Without
 * excluding .astro, the filter matches .astro virtual module scripts (e.g.
 * Foo.astro?astro&type=script&index=0&lang.ts) and forces lang to 'js', causing OXC to fail
 * parsing TypeScript syntax like `import type`.
 */
function withDefaultExclude(
  exclude: ViteReactPluginOptions['exclude'],
): ViteReactPluginOptions['exclude'] {
  const defaultExclude = [/\.astro$/, /\/node_modules\//];
  if (!exclude) return defaultExclude;
  return Array.isArray(exclude) ? [...exclude, ...defaultExclude] : [exclude, ...defaultExclude];
}
```

That six-line helper captures a subtle hazard of composing third-party Vite plugins inside a meta-framework. When your framework splits custom file formats (`.astro`, `.mdx`, or an internal DSL) into virtual module queries like `Foo.astro?astro&type=script&index=0&lang.ts`, an upstream UI plugin's default filter can intercept them, force the language to `'js'`, and break TypeScript syntax like `import type`. Appending default exclusions—even when the user provides a custom `exclude` option—prevents users from accidentally breaking framework-owned virtual modules.

## 5. Dev-mode Fast Refresh and the before-hydration script stage

Development-mode HMR and React Fast Refresh often break cleaner architectures than production builds do. In a standard SPA, there's a single `index.html`, and `@vitejs/plugin-react`'s `transformIndexHtml` hook injects the Fast Refresh preamble into `<head>` automatically.

Multi-page and islands architectures work differently. There is no single static `index.html`. Each request renders a `.astro` component tree on the server, and isolated React islands (`client:load`, `client:visible`, `client:idle`) hydrate independently in the browser (covered in [Astro's islands and partial hydration architecture](/en/posts/astro-islands-and-server-islands-opt-in-rendering/)). If any React island module evaluates before the Fast Refresh runtime preamble sets up `window.$RefreshReg$` and `window.$RefreshSig$`, the browser immediately throws `"@vitejs/plugin-react can't detect preamble. Something is wrong."` and aborts mounting.

Hardcoding `if (hasReact) injectReactRefreshPreamble()` inside core HTML rendering would violate the entire point of a UI-agnostic core. Instead, Astro exposes a generic, ordered script slot:

```ts
// withastro/astro: packages/integrations/react/src/index.ts (dev hook excerpt)
if (command === 'dev') {
  injectScript('before-hydration', viteReact.preambleCode.replace(`__BASE__`, '/'));
}
```

Astro's `injectScript(stage, content)` API defines four stages: `head-inline`, `before-hydration`, `page`, and `page-ssr`. The `before-hydration` stage guarantees that whenever a page contains at least one hydrated island, the injected snippet runs before any island hydration script executes. Core never inspects what's inside that string—it could be React Fast Refresh, a Solid dev helper, or an internal telemetry bootstrapper.

Guarding the call behind `if (command === 'dev')` ensures zero bytes of Fast Refresh code ever reach production builds. Pulling `viteReact.preambleCode` straight from `@vitejs/plugin-react` also avoids duplicating internal refresh globals inside your integration package. If your internal framework needs dev-only runtime hooks, expose an ordered script stage in core rather than adding framework-specific conditionals.

## 6. Early JSX conflict warnings and the Node ESM jsx-runtime wrapper

Two smaller guards in `@astrojs/react` catch migration and packaging issues that otherwise surface as cryptic runtime failures.

The first runs inside `astro:config:done` and warns when multiple JSX renderers overlap without file filters:

```ts
// withastro/astro: packages/integrations/react/src/index.ts (excerpt)
'astro:config:done': ({ logger, config }) => {
  const knownJsxRenderers = ['@astrojs/react', '@astrojs/preact', '@astrojs/solid-js'];
  const enabledKnownJsxRenderers = config.integrations.filter((renderer) =>
    knownJsxRenderers.includes(renderer.name),
  );

  if (enabledKnownJsxRenderers.length > 1 && !include && !exclude) {
    logger.warn(
      'More than one JSX renderer is enabled. This will lead to unexpected behavior unless you set the `include` or `exclude` option. See https://docs.astro.build/en/guides/integrations-guide/react/#combining-multiple-jsx-frameworks for more information.',
    );
  }
},
```

Vue (`.vue`) and Svelte (`.svelte`) own distinct file extensions, so they coexist with React (`.tsx`) without ambiguity. React, Preact, and SolidJS all claim `.jsx` and `.tsx`. If a team enables both React and Preact in one repository during an incremental migration and forgets `include` or `exclude`, two Vite JSX plugins compete over the same files or inject mismatched `jsx-runtime` imports. Checking `config.integrations` right after config resolution—using the lifecycle seams described in [Astro's integrations and adapter extension points](/en/posts/astro-integrations-and-adapter-api-extension-seams/)—turns a multi-hour hydration mystery into an immediate startup warning with a direct fix.

The second guard is the five-line Node ESM shim in `packages/integrations/react/src/jsx-runtime.ts`:

```ts
// withastro/astro: packages/integrations/react/src/jsx-runtime.ts
// This module is a simple wrapper around react/jsx-runtime so that
// it can run in Node ESM. 'react' doesn't declare this module as an export map
// So we have to use the .js. The .js is not added via the babel automatic JSX transform
// hence this module as a workaround.
import jsxr from 'react/jsx-runtime';

const { jsx, jsxs, Fragment } = jsxr;

export { jsx, jsxs, Fragment };
```

Automatic JSX transforms emit extensionless imports like `import { jsx } from 'react/jsx-runtime'`. Under strict Node ESM resolution, older React versions that omit `./jsx-runtime` from `package.json`'s `exports` map fail to resolve extensionless subpaths or break static named-export analysis from CommonJS modules. `@astrojs/react` exposes `"./jsx-runtime": "./dist/jsx-runtime.js"` in its own `exports` map, default-imports `react/jsx-runtime`, destructures `jsx`, `jsxs`, and `Fragment`, and re-exports them as proper ESM named exports. Five lines of wrapper code shield every downstream app from Node ESM and React packaging quirks.

## 7. Contract design trade-offs and bundle pitfalls in multi-UI platforms

Before adopting a UI-agnostic renderer contract in an internal platform, decide clearly when the abstraction pays for itself—and when it doesn't.

| Dimension | Hardcoded UI library in core | UI-agnostic renderer contract (Astro pattern) |
| :--- | :--- | :--- |
| **UI major upgrades** | Core and all product repos must upgrade together | Teams upgrade renderer packages repo by repo |
| **Multi-framework migrations** | Requires separate apps, subdomains, or iframes | Legacy and new UIs coexist via `include`/`exclude` |
| **Compiler or bundler swaps** | Forces edits inside core transform logic | Isolated to Vite plugin delegation and adapter options |
| **Platform complexity** | Low (single render path) | Medium (renderer contract, `reexportRenderer`, conflict checks) |
| **Client payload risk** | Single framework runtime shipped | Hydrating two UI frameworks on one route ships both runtimes |

Knowing **when not to use this pattern** matters just as much as knowing how to build it. If you run a small team, maintain a single product, and have no realistic need to support multiple React major versions or a second UI framework over the next two years, building a custom `AstroRenderer` contract and `reexportRenderer` layer is over-engineering. Stick with a proven single-UI stack such as Next.js, React Router, or a focused Vite + React SSR setup—you'll get shorter stack traces and faster onboarding.

Even when a multi-UI renderer contract fits your organization, watch out for the **mixed-runtime bundle trap**. Supporting React, Vue, and Svelte inside the same repository does **not** mean you should hydrate multiple UI frameworks on the same route.

> Warning: Hydrating a Vue header island and a React filter island on the same HTML page forces the browser to download, parse, and execute both `vue` and `react` + `react-dom`. That immediately erases the payload and TTI gains of partial hydration. Set a clear platform policy of **one hydrated UI framework per route**, and treat mixed routes as temporary migration bridges only.
{: .prompt-warning }

State sharing across islands is the other common production surprise. Separate React islands mount with independent roots (`createRoot`), so React Context doesn't cross island boundaries—and it certainly doesn't cross into Vue or Svelte islands. Standardize on UI-agnostic communication channels such as browser `CustomEvent`s, URL query parameters, or a tiny framework-independent store (like Nano Stores) from day one.

Use this five-point checklist before finalizing your internal renderer contract:

- [ ] Does your framework core keep `react`, `vue`, and `svelte` out of `dependencies` and communicate only through an `addRenderer({ name, serverEntrypoint, clientEntrypoint })` contract?
- [ ] Are JSX/SFC transforms and HMR delegated to official Vite plugins while the renderer package focuses solely on SSR and client hydration?
- [ ] Do you remap internal renderer module IDs (`serverEntrypoint`, `clientEntrypoint`, `optimizeDeps`, `noExternal`) and expose subpath `exports` so non-hoisting package managers like pnpm and Container API hosts resolve cleanly?
- [ ] Have you exposed a `before-hydration` script stage for dev-only preambles and appended default `exclude` patterns to protect framework virtual modules from third-party Vite plugins?
- [ ] Does your config-done hook warn when multiple JSX renderers lack `include`/`exclude` filters, and does CI flag routes that hydrate more than one UI framework?

### References

{% linkpreview "https://github.com/withastro/astro/blob/main/packages/integrations/react/src/index.ts" %}

{% linkpreview "https://github.com/withastro/astro/blob/main/packages/integrations/react/src/container-renderer.ts" %}

{% linkpreview "https://github.com/withastro/astro/blob/main/packages/integrations/react/src/jsx-runtime.ts" %}

{% linkpreview "https://docs.astro.build/en/guides/integrations-guide/react/" %}
