---
title: "Building UI-agnostic renderer contracts from @astrojs/react"
description: "How withastro/astro's @astrojs/react decouples JSX transforms from SSR renderers, injects Fast Refresh preambles, and warns on conflicting JSX renderers."
date: 2026-12-12 12:00:00 +0900
tags: [vite, vite-plugin, ssr, architecture, frontend]
alt_url: /posts/astro-react-integration-ui-agnostic-renderer/
mermaid: true
---

> When an internal web framework hardcodes `react-dom/server` inside its core, every React major upgrade turns into a company-wide migration bottleneck. Inspecting `withastro/astro`'s `@astrojs/react` package shows how to keep the framework core completely agnostic of UI libraries.

> This post references `withastro/astro` (`astro@7.5.1`, `@astrojs/react@7.1.10`) inspected in December 2026.
{: .prompt-info }

## 1. The cost of coupling a framework core to one UI library

Early internal frameworks often import React directly inside core rendering code because "everyone here uses React." Within a year or two, that shortcut hurts:

- Upgrading from React 18 to React 19 stalls because teams move at different speeds and core cannot isolate versions.
- Adopting Preact or Svelte for lightweight widgets—or integrating a legacy Vue app—forces structural rewrites in core.
- Mixing JSX compilation with SSR rendering tangles build-time plugins and runtime adapters.

Astro keeps its core unaware of React and ships all React support through an external integration package: **`@astrojs/react`**.

## 2. Splitting Vite compilation from the renderer contract

`packages/integrations/react/src/index.ts` is a thin adapter that wires two independent concerns during `astro:config:setup`:

```ts
// withastro/astro: packages/integrations/react/src/index.ts (excerpt)
export default function (options: ReactIntegrationOptions = {}): AstroIntegration {
  const { include, exclude, compiler, experimentalReactChildren, experimentalDisableStreaming } =
    options;
  const reactRenderer = fromRendererPackage(
    react({ include, exclude, experimentalReactChildren, experimentalDisableStreaming }),
  );

  return {
    name: '@astrojs/react',
    hooks: {
      'astro:config:setup': ({ command, addRenderer, updateConfig, injectScript }) => {
        // 1. Register server rendering and client hydration entrypoints
        addRenderer(reactRenderer);
        // 2. Delegate JSX transforms to @vitejs/plugin-react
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

Three design decisions here translate cleanly to an internal framework:

1. **Delegate transforms to ecosystem Vite plugins**: `@astrojs/react` does not re-implement JSX transforms. It passes `include`, `exclude`, and the detected React major version (`getReactMajorVersion()`) straight into `@vitejs/plugin-react`.
2. **Isolate the runtime renderer**: Server rendering (`server.ts`) and browser hydration (`client.ts`) live in `@astrojs/react-renderer` and are re-exported through `reexportRenderer()`.
3. **Provide a `before-hydration` script slot**: Dev tools like React Fast Refresh require a preamble to execute before any component hydrates. Exposing an explicit script stage keeps UI-specific dev hooks out of core HTML templates.

```mermaid
flowchart TD
    A["@astrojs/react Integration"] --> B["addRenderer() (SSR & Client Hydration Contract)"]
    A --> C["updateConfig() (@vitejs/plugin-react)"]
    A --> D["injectScript('before-hydration') (Dev Fast Refresh)"]
    B --> E["Astro Core Runtime (UI-Agnostic)"]
    C --> E
```

## 3. Early JSX conflict warnings and Node ESM shims

Two smaller guards in `@astrojs/react` prevent subtle production and migration bugs.

First, `astro:config:done` checks whether multiple JSX renderers are active without explicit `include`/`exclude` filters:

```ts
// withastro/astro: packages/integrations/react/src/index.ts (excerpt)
'astro:config:done': ({ logger, config }) => {
  const knownJsxRenderers = ['@astrojs/react', '@astrojs/preact', '@astrojs/solid-js'];
  const enabledKnownJsxRenderers = config.integrations.filter((renderer) =>
    knownJsxRenderers.includes(renderer.name),
  );

  if (enabledKnownJsxRenderers.length > 1 && !include && !exclude) {
    logger.warn(
      'More than one JSX renderer is enabled. This will lead to unexpected behavior unless you set the `include` or `exclude` option.',
    );
  }
},
```

When an internal team runs two JSX runtimes side by side during a migration, failing to scope files causes unpredictable transform collisions. Warning immediately after config resolution saves hours of debugging.

Second, `packages/integrations/react/src/jsx-runtime.ts` wraps `react/jsx-runtime` for strict Node ESM resolution:

```ts
// withastro/astro: packages/integrations/react/src/jsx-runtime.ts
import jsxr from 'react/jsx-runtime';

const { jsx, jsxs, Fragment } = jsxr;

export { jsx, jsxs, Fragment };
```

Because automatic JSX transforms emit extensionless imports that can fail under strict Node ESM rules, shipping a five-line shim inside the renderer package keeps user apps insulated from packaging quirks.

## 4. Trade-offs in multi-UI internal platforms

Supporting multiple UI renderers gives teams migration freedom, but it also introduces a bundle-size hazard if left unguarded.

| Dimension | Hardcoded UI library in core | UI-agnostic renderer contract (Astro pattern) |
| :--- | :--- | :--- |
| **Major upgrades** | Core and every product repo must upgrade in lockstep | Teams upgrade renderer packages incrementally per repo |
| **Incremental migrations** | Requires splitting legacy and new UIs into separate apps | Legacy and new frameworks coexist via `include`/`exclude` |
| **Client payload risk** | Single framework runtime shipped | Hydrating React and Vue islands on the same page ships both runtimes |

> Warning: Even when your framework supports multiple UI renderers, establish a clear guideline to hydrate only one UI framework per route whenever possible. Mixing React and Vue islands on the same page ships two runtimes and erases the payload gains of partial hydration.
{: .prompt-warning }

Use these four checks when designing your renderer contract:

- [ ] Does your core avoid direct `react`/`vue` dependencies and talk only through a renderer contract (`serverEntrypoint`, `clientEntrypoint`)?
- [ ] Are file transforms delegated to official Vite plugins while the renderer focuses strictly on SSR and hydration?
- [ ] Do you expose an explicit `before-hydration` script stage for dev tools such as Fast Refresh?
- [ ] Does your config-done hook warn when multiple JSX renderers lack `include`/`exclude` filters?

### References

{% linkpreview "https://github.com/withastro/astro/blob/main/packages/integrations/react/src/index.ts" %}

{% linkpreview "https://github.com/withastro/astro/blob/main/packages/integrations/react/src/jsx-runtime.ts" %}

{% linkpreview "https://docs.astro.build/en/guides/integrations-guide/react/" %}
