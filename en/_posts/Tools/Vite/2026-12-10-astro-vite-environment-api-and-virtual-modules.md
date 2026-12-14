---
title: "Splitting four Vite environments and virtual modules in Astro"
description: "How withastro/astro splits client, ssr, astro, and prerender via Vite's Environment API and guards server-only virtual modules with Rolldown hook filters."
date: 2026-12-10 12:00:00 +0900
tags: [vite, vite-plugin, ssr, architecture, dev-server]
alt_url: /posts/astro-vite-environment-api-and-virtual-modules/
mermaid: true
---

> Once an internal web framework targets Node servers, static CDNs, and edge workers at the same time, "works in `dev`, breaks in production" bugs become routine. I examine how `withastro/astro` splits four Vite environments and enforces strict client/server boundaries on virtual modules.

> This post references `withastro/astro` (`astro@7.5.1`, `vite@^8.4.2`) inspected in December 2026.
{: .prompt-info }

## 1. Where a binary client/server split breaks down

Earlier Vite meta-frameworks relied on `ssrLoadModule`, which assumed a local Node.js runtime during development. That works for plain Node servers, but fails in two predictable ways when deployment targets diversify:

1. **Runtime drift**: Simulating an edge worker (such as Cloudflare `workerd`) inside Node.js hides missing Node APIs and binding mismatches until deployment.
2. **Virtual module leaks**: Importing a server-only virtual module (such as a route manifest or secret config) inside client code pulls server internals into browser bundles or breaks builds with cryptic errors.

Astro 6 adopted **Vite's Environment API**, and Astro 7 paired it with **Vite 8 (Rolldown) hook filters** to address both problems at the core layer.

## 2. Astro's four Vite environments: client, ssr, astro, and prerender

In `packages/astro/src/core/constants.ts`, Astro defines four distinct named environments rather than a client/server toggle:

```ts
// withastro/astro: packages/astro/src/core/constants.ts
export const ASTRO_VITE_ENVIRONMENT_NAMES = {
  // Classic server runtime environment (Node, Cloudflare workerd, etc.)
  ssr: 'ssr',
  // Browser bundle environment
  client: 'client',
  // Dev-only runnable fallback when `ssr` isn't locally runnable (e.g., an edge worker)
  // and core internals need `runner.import`
  astro: 'astro',
  // Build-time environment dedicated to rendering static pages
  prerender: 'prerender',
} as const;
```

Splitting `astro` and `prerender` away from `ssr` solves two distinct operational problems:

- **`astro` (dev-only)**: When the target `ssr` environment is non-runnable locally (for example, an isolated edge runtime), Astro still needs a runnable dev environment for internal module imports. Keeping it dev-only prevents production contamination.
- **`prerender` (build-only)**: In hybrid apps, on-demand routes target the `ssr` adapter while static routes render inside an isolated `prerender` environment during `astro build`.

```mermaid
flowchart TD
    A["Vite Dev / Build Server"] --> B["client (Browser Chunks)"]
    A --> C["ssr (Production Runtime)"]
    A --> D["astro (Dev-Only Runnable Fallback)"]
    A --> E["prerender (Build Static HTML)"]
```

## 3. Centralizing dependency rules in configEnvironment

With four environments active, `resolve.noExternal`, `external`, `dedupe`, and `optimizeDeps` must stay consistent across module graphs. Astro centralizes those rules in `packages/astro/src/vite-plugin-environment/index.ts` via Vite's `configEnvironment` hook:

```ts
// withastro/astro: packages/astro/src/vite-plugin-environment/index.ts (excerpt)
export function vitePluginEnvironment({
  command,
  settings,
  astroPkgsConfig,
}: Payload): vite.Plugin {
  return {
    name: 'astro:environment',
    configEnvironment(environmentName, _options): EnvironmentOptions {
      const finalEnvironmentOptions: EnvironmentOptions = {
        optimizeDeps: { include: [], exclude: [] },
        resolve: {
          // Ensure third-party packages resolve the same core instance as the root app
          dedupe: ['astro'],
        },
      };

      if (
        environmentName === ASTRO_VITE_ENVIRONMENT_NAMES.ssr ||
        environmentName === ASTRO_VITE_ENVIRONMENT_NAMES.astro ||
        environmentName === ASTRO_VITE_ENVIRONMENT_NAMES.prerender ||
        environmentName === ASTRO_VITE_ENVIRONMENT_NAMES.client
      ) {
        if (_options.resolve?.noExternal !== true) {
          finalEnvironmentOptions.resolve!.noExternal = [
            ...ALWAYS_NOEXTERNAL,
            ...astroPkgsConfig.ssr.noExternal,
          ];
          finalEnvironmentOptions.resolve!.external = [
            ...(command === 'dev' ? ONLY_DEV_EXTERNAL : []),
            ...astroPkgsConfig.ssr.external,
          ];
        }
      }
      return finalEnvironmentOptions;
    },
  };
}
```

Two details stand out for internal framework teams. First, listing your core package (such as `@company/framework`) in `resolve.dedupe` prevents duplicate singleton contexts in monorepos. Second, isolating legacy CJS packages inside a dev-only `ONLY_DEV_EXTERNAL` list fixes dev transforms without changing production bundling.

## 4. Enforcing environment boundaries on virtual modules

As covered in [Vite plugin virtual modules in depth](/en/posts/vite-plugin-virtual-modules-in-depth/), virtual modules bridge filesystem conventions (routes, configs, env schemas) into runtime code without committing generated files.

In a multi-environment framework, you also need to stop client code from importing server-only virtual modules. `packages/astro/src/manifest/virtual-module.ts` shows how Astro enforces that guard:

```ts
// withastro/astro: packages/astro/src/manifest/virtual-module.ts (excerpt)
const VIRTUAL_SERVER_ID = 'astro:config/server';
const RESOLVED_VIRTUAL_SERVER_ID = '\0' + VIRTUAL_SERVER_ID;
const VIRTUAL_CLIENT_ID = 'astro:config/client';
const RESOLVED_VIRTUAL_CLIENT_ID = '\0' + VIRTUAL_CLIENT_ID;

export default function virtualModulePlugin({ settings }: { settings: AstroSettings }): Plugin {
  return {
    name: 'astro-manifest-plugin',
    resolveId: {
      filter: { id: new RegExp(`^(${VIRTUAL_SERVER_ID}|${VIRTUAL_CLIENT_ID})$`) },
      handler(id) {
        if (id === VIRTUAL_SERVER_ID) return RESOLVED_VIRTUAL_SERVER_ID;
        if (id === VIRTUAL_CLIENT_ID) return RESOLVED_VIRTUAL_CLIENT_ID;
      },
    },
    load: {
      filter: { id: new RegExp(`^(${RESOLVED_VIRTUAL_SERVER_ID}|${RESOLVED_VIRTUAL_CLIENT_ID})$`) },
      handler(id) {
        // Inline safe client fields directly instead of importing the server manifest
        if (id === RESOLVED_VIRTUAL_CLIENT_ID) {
          return { code: clientConfigCode };
        }
        if (id === RESOLVED_VIRTUAL_SERVER_ID) {
          // Fail immediately if client code imports a server-only virtual module
          if (this.environment.name === ASTRO_VITE_ENVIRONMENT_NAMES.client) {
            throw new AstroError({
              ...AstroErrorData.ServerOnlyModule,
              message: AstroErrorData.ServerOnlyModule.message(VIRTUAL_SERVER_ID),
            });
          }
          return { code: serverConfigCode };
        }
      },
    },
  };
}
```

Three patterns here are worth copying directly:

1. **Fail fast via `this.environment.name`**: Checking the active environment inside `load` catches accidental client imports of server modules during bundling rather than at runtime.
2. **Inline safe client values instead of importing server manifests**: If `astro:config/client` imported `virtual:astro:manifest`, it would drag server-only virtual modules (`virtual:astro:routes`, `virtual:astro:pages`) into the client graph. Pre-serializing only safe client fields avoids that leak.
3. **Use Vite 8 / Rolldown hook filters**: Passing `filter: { id: RegExp }` to `resolveId` and `load` lets Rolldown skip JS hook invocations on the Rust side for thousands of unrelated modules.

Pair every virtual module with an auto-generated `.d.ts` file (like `.astro/types.d.ts`) synced by your framework CLI so product teams get full TypeScript IntelliSense without manual declarations.

## 5. Multi-environment design checklist

| Concern | Single SSR environment | Vite Environment API |
| :--- | :--- | :--- |
| **Local edge/worker parity** | Relies on Node.js mocks and polyfills | Runs target runtime directly in dev |
| **Server-only module safety** | Caught late at runtime or bundle audit | Blocked immediately via `this.environment.name` |
| **Build-time static generation** | Mixed into SSR plugin branches | Isolated in a dedicated `prerender` environment |

> Warning: When running custom Vite module runners across multiple environments, invalidating Vite's `moduleGraph` on file edits is not enough—you also need to clear each runner's `evaluatedModules` cache, or dev servers will serve stale routes and configs.
{: .prompt-warning }

Check these four items before designing your framework's environment layer:

- [ ] Have you separated deployment targets (`client`, `ssr`, `prerender`) and any dev-only runnable fallback into named Vite environments?
- [ ] Does `configEnvironment` configure `resolve.dedupe` for your core framework packages?
- [ ] Do server-only virtual modules reject imports when `this.environment.name === 'client'`?
- [ ] Does your CLI generate matching `.d.ts` declarations for every virtual module?

### References

{% linkpreview "https://github.com/withastro/astro/blob/main/packages/astro/src/vite-plugin-environment/index.ts" %}

{% linkpreview "https://github.com/withastro/astro/blob/main/packages/astro/src/manifest/virtual-module.ts" %}

{% linkpreview "https://vite.dev/guide/api-environment.html" %}
