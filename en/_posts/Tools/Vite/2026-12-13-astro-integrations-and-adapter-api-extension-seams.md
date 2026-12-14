---
title: "Framework extension seams in Astro Integrations and Adapters"
description: "How withastro/astro's Integrations API, InjectedScriptStage, and Adapter feature maps enable package-based platform features and build-time fail-fast checks."
date: 2026-12-13 12:00:00 +0900
tags: [vite, architecture, ssr, dx, configuration]
alt_url: /posts/astro-integrations-and-adapter-api-extension-seams/
mermaid: true
---

> Once ten or more teams adopt an internal web framework, requests for SSO callbacks, `/health` endpoints, telemetry scripts, and infra-specific edge cases flood the core repo. Looking at `withastro/astro`'s Integrations API and Adapter API shows how to push those concerns into versioned packages while catching invalid setups at build time.

> This post references `withastro/astro` (`astro@7.5.1`, `packages/astro/src/types/public/integrations.ts`) and official Astro docs checked in December 2026.
{: .prompt-info }

## 1. Why template copy-paste breaks platform maintenance

Many internal frameworks start with a starter repository containing auth callback pages, health checks, and monitoring scripts. Six months later, twenty service repos have modified those copied files in twenty different ways, and rolling out a security fix requires manual PRs across every team.

Astro keeps its core small by routing cross-cutting features through two explicit seams: **lifecycle hooks (Integrations API)** and **deployment target contracts (Adapter API)**.

## 2. Declarative injection via Integrations API

In `packages/astro/src/types/public/integrations.ts`, integrations hook into well-defined phases (`astro:config:setup` → `astro:config:done` → `astro:build:*`) and call narrow injection primitives rather than mutating internals directly:

```ts
// withastro/astro: packages/astro/src/types/public/integrations.ts (excerpt)
export type InjectedScriptStage =
  | 'before-hydration' // Client-side before hydration (processed by Vite)
  | 'head-inline'      // Inline <script> in <head> (not processed by Vite)
  | 'page'             // Bundled into every page JS (processed by Vite)
  | 'page-ssr';        // Injected into page frontmatter (processed by Vite)

export interface InjectedType {
  filename: string;
  content: string;
}
```

Mapping these primitives to an internal platform gives teams a clean package boundary:

- **`injectRoute({ pattern, entrypoint })`**: `@company/platform-core` injects `/auth/callback` or `/health` without touching the service repo's `src/pages/` directory.
- **`injectScript(stage, content)`**: RUM telemetry attaches at `head-inline`, error tracking bundles at `page`, and dev preambles run at `before-hydration`.
- **`injectTypes({ filename, content })`** (called in `astro:config:done`): Once config is finalized, platform packages emit `.d.ts` declarations for their virtual modules automatically so product repos never maintain ambient type boilerplate.

```ts
// Internal platform integration modeled after Astro's Integrations API
export function companyPlatformIntegration(): AstroIntegration {
  return {
    name: '@company/platform-core',
    hooks: {
      'astro:config:setup': ({ injectRoute, injectScript }) => {
        injectRoute({
          pattern: '/health',
          entrypoint: '@company/platform-core/routes/health.ts',
          prerender: false,
        });
        injectScript('page', "import '@company/telemetry/init';");
      },
      'astro:config:done': ({ injectTypes }) => {
        injectTypes({
          filename: 'platform.d.ts',
          content: "declare module 'virtual:company/auth' { export const tenantId: string; }",
        });
      },
    },
  };
}
```

Platform-wide updates now ship as a single npm dependency bump instead of twenty repository edits.

```mermaid
flowchart TD
    A["Internal Platform Integration Package"] --> B["astro:config:setup (Inject Routes & Scripts)"]
    B --> C["astro:config:done (Inject Types, Register Adapter, Validate)"]
    C --> D["astro:build:setup / ssr / done (Post-Process Output)"]
    D --> E["Service Repo Registers One Line in Config"]
```

## 3. Build-time fail-fast with Adapter `supportedAstroFeatures`

When your company deploys to Kubernetes Node containers, static CDN buckets, and edge proxies, deployment targets belong in adapters. In Astro, an adapter is simply an integration that calls `setAdapter()` inside `astro:config:done`.

The standout design detail is **`AstroAdapterFeatureMap` (`supportedAstroFeatures`)**:

```ts
// withastro/astro: packages/astro/src/types/public/integrations.ts (excerpt)
export type AstroAdapterFeatureMap = {
  staticOutput?: AdapterSupport;
  hybridOutput?: AdapterSupport;
  serverOutput?: AdapterSupport;
  i18nDomains?: AdapterSupport;
  envGetSecret?: AdapterSupport;
  sharpImageService?: AdapterSupport;
};
```

Instead of only pointing to a server entrypoint, each adapter declares a **capability matrix**:

- A static CDN adapter marks `serverOutput` and `envGetSecret` as unsupported.
- If a product team enables a server-only feature against that static adapter, the build fails immediately with an actionable error instead of returning `500` in production.
- Runtime-specific lookups such as `getSecret()` from `astro:env/server` delegate to the adapter via `setGetEnv()`, keeping product code decoupled from `process.env`.

## 4. Comparing extension strategies and lifecycle discipline

| Extension approach | Strength | Operational limit |
| :--- | :--- | :--- |
| **Copied starter templates** | Fast initial bootstrap | Security and auth updates don't propagate across repos |
| **Unrestricted internal mutation** | Quick workarounds | Core refactors break downstream internal plugins |
| **Lifecycle hooks + narrow injection + feature maps (Astro pattern)** | Safe upgrades and build-time fail-fast | Requires up-front hook contract and type design |

> Warning: When exposing a config mutation hook like `updateConfig`, enforce a hard cutoff phase after which config becomes read-only. Astro restricts mutations to `astro:config:setup` and runs adapter registration and conflict checks in `astro:config:done` against the finalized config, avoiding hook-ordering races.
{: .prompt-warning }

Use these four checks when designing extension APIs for an internal framework:

- [ ] Can platform teams ship shared routes, scripts, and `.d.ts` types via declarative hooks instead of template copy-paste?
- [ ] Do you separate config mutation (`setup`) from read-only validation and adapter registration (`done`)?
- [ ] Do deployment adapters declare a supported-feature matrix so invalid combinations fail fast at build time?
- [ ] Are runtime-dependent APIs (like secret lookup) bridged through adapters instead of reading `process.env` directly?

### References

{% linkpreview "https://github.com/withastro/astro/blob/main/packages/astro/src/types/public/integrations.ts" %}

{% linkpreview "https://docs.astro.build/en/reference/integrations-reference/" %}

{% linkpreview "https://docs.astro.build/en/reference/adapter-reference/" %}
