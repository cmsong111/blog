---
title: "Framework extension seams in Astro Integrations and Adapters"
description: "How withastro/astro's Integrations API, InjectedScriptStage, Adapter feature maps, and setGetEnv() isolate platform extensions and fail fast at build time."
date: 2026-12-13 12:00:00 +0900
tags: [vite, architecture, ssr, dx, configuration]
alt_url: /posts/astro-integrations-and-adapter-api-extension-seams/
mermaid: true
---

> Once ten or more teams adopt an internal web framework, requests for SSO callback routes, `/health` endpoints, telemetry scripts, and deployment-specific edge cases flood the core repository. Reading `withastro/astro` (`astro@7.5.1`) shows how its Integrations API and Adapter API move those concerns into versioned packages while rejecting invalid feature combinations at build time.

> This post references `withastro/astro` (`astro@7.5.1`) source files—specifically `packages/astro/src/types/public/integrations.ts`, `packages/astro/src/integrations/features-validation.ts`, and `packages/astro/src/env/runtime.ts`—alongside official Astro documentation checked in December 2026.
{: .prompt-info }

## 1. Why template copy-paste breaks internal framework maintenance

Most internal web frameworks begin as a single starter repository. You drop an SSO callback route (`/auth/callback`), a Kubernetes liveness probe (`/health`), a Real User Monitoring (RUM) snippet, security header middleware, and an environment loader into that starter, then tell product teams to clone it. When only two or three services exist, copying a template is the fastest path to shipping.

Six months later, twenty service repositories have drifted in twenty different directions. One team appends a database ping to `/health`. Another team rewrites the redirect query parameter inside `/auth/callback`. A third team moves the RUM script tag to work around a layout quirk. The moment security asks for an OAuth state validation fix or observability ships a breaking SDK upgrade, the platform team faces twenty manual pull requests with twenty merge conflicts.

Stuffing every shared feature and deployment quirk into the framework core creates the opposite failure mode. As soon as your company runs static S3/CDN marketing pages, Node.js Kubernetes containers for internal admin apps, and edge BFFs on Cloudflare Workers or an internal proxy, the core accumulates branches like `if (target === 's3')`. Fixing a bug for one deployment target breaks builds for another, and every core release turns into a high-risk event.

Astro avoids both traps by drawing two explicit extension seams. The **Integrations API** exposes lifecycle hooks and narrow injection primitives for routes, scripts, middleware, renderers, and generated types. The **Adapter API** isolates deployment target entrypoints and declares a capability matrix that core validates before shipping. Opening `packages/astro/src/types/public/integrations.ts` in `astro@7.5.1` gives you a concrete blueprint for which permissions a core should grant—and when it should revoke them.

## 2. Splitting config mutation from finalization in setup and done hooks

A common mistake in homegrown plugin systems is passing the same mutable config object to every hook. If Plugin A reads and validates `config.site` before Plugin B mutates it, behavior depends on array order in the user's config file. Debugging those ordering races wastes hours across teams.

Astro's `BaseIntegrationHooks` avoids this by splitting configuration into two hard phases: **mutable registration in `astro:config:setup`** and **read-only finalization in `astro:config:done`**. The `astro@7.5.1` hook signatures show how strictly the API separates those capabilities:

```ts
// withastro/astro (astro@7.5.1): packages/astro/src/types/public/integrations.ts (excerpt)
export interface BaseIntegrationHooks {
  'astro:config:setup': (options: {
    config: AstroConfig;
    command: 'dev' | 'build' | 'preview' | 'sync';
    isRestart: boolean;
    updateConfig: (newConfig: DeepPartial<AstroConfig>) => AstroConfig;
    addRenderer: (renderer: AstroRenderer) => void;
    addWatchFile: (path: URL | string) => void;
    injectScript: (stage: InjectedScriptStage, content: string) => void;
    injectRoute: (injectRoute: InjectedRoute) => void;
    addClientDirective: (directive: ClientDirectiveConfig) => void;
    addDevToolbarApp: (entrypoint: DevToolbarAppEntry) => void;
    addMiddleware: (mid: AstroIntegrationMiddleware) => void;
    createCodegenDir: () => URL;
    logger: AstroIntegrationLogger;
  }) => void | Promise<void>;

  'astro:config:done': (options: {
    config: AstroConfig;
    setAdapter: (adapter: AstroAdapter) => void;
    injectTypes: (injectedType: InjectedType) => URL;
    logger: AstroIntegrationLogger;
    buildOutput: 'static' | 'server';
  }) => void | Promise<void>;
}
```

`astro:config:setup` is the only place where an integration can mutate configuration or register framework building blocks. Here, a package calls `updateConfig` to merge Astro or Vite settings, `injectRoute` to add virtual or shared routes, and `injectScript` to attach client or SSR scripts. It also houses `addRenderer` for UI-agnostic rendering (covered in [my deep dive on Astro's UI-agnostic renderer contract](/en/posts/astro-react-integration-ui-agnostic-renderer/)), `addMiddleware` with explicit `order: 'pre' | 'post'` execution ordering, `addWatchFile` to restart the dev server when external config changes, and `createCodegenDir` to claim a dedicated code generation directory. Because Astro passes both `command` (`'dev' | 'build' | 'preview' | 'sync'`) and `isRestart`, integrations can skip expensive initialization during dev restarts or restrict telemetry injection to production builds.

`astro:config:done` strips out `updateConfig`, `injectRoute`, and `injectScript`. Every integration now sees the finalized `config` and resolved `buildOutput` (`'static' | 'server'`). Notice two deliberate placements in `astro:config:done`: **`injectTypes` and `setAdapter` live in `done`, not `setup`**. Virtual module declarations (see [how Astro pairs Vite Environment API with virtual modules](/en/posts/astro-vite-environment-api-and-virtual-modules/)) often depend on the merged config or final `buildOutput`. Emitting `.d.ts` files inside `astro:config:done` guarantees that generated types match what the build actually resolves. Likewise, registering the adapter in `done` lets Astro validate feature compatibility against the complete, frozen configuration.

Applying this two-phase split to an internal platform package produces a clean boundary for service repositories:

```ts
// Example internal platform integration (@company/platform-core)
import type { AstroIntegration } from 'astro';

export function companyPlatformIntegration(options: { serviceName: string }): AstroIntegration {
  return {
    name: '@company/platform-core',
    hooks: {
      'astro:config:setup': ({ injectRoute, injectScript, addMiddleware, command }) => {
        // Inject shared endpoints without touching the service repo's src/pages/
        injectRoute({
          pattern: '/health',
          entrypoint: '@company/platform-core/routes/health.ts',
          prerender: false,
        });
        injectRoute({
          pattern: '/auth/callback',
          entrypoint: '@company/platform-core/routes/sso-callback.ts',
          prerender: false,
        });

        // Run platform tracing and auth checks ahead of app middleware
        addMiddleware({
          order: 'pre',
          entrypoint: '@company/platform-core/middleware/trace.ts',
        });

        // Attach RUM only during production builds
        if (command === 'build') {
          injectScript('page', `import { initRum } from '@company/telemetry'; initRum(${JSON.stringify(options.serviceName)});`);
        }
      },
      'astro:config:done': ({ injectTypes, config, logger }) => {
        // Emit ambient .d.ts declarations after all config mutations finish
        injectTypes({
          filename: 'company-platform.d.ts',
          content: `
            declare module 'virtual:company/context' {
              export const serviceName: string;
              export const siteOrigin: string | undefined;
            }
          `,
        });
        if (!config.site) {
          logger.warn('config.site is unset; SSO callback URLs will fall back to the request Host header.');
        }
      },
    },
  };
}
```

Product teams register `companyPlatformIntegration({ serviceName: 'billing-web' })` with one line in `astro.config.mjs`. When your security team updates the SSO flow or adds a field to `virtual:company/context`, product repos pick up both the runtime code and fresh TypeScript definitions with a single npm version bump.

```mermaid
flowchart TD
    A["Internal Platform Integration Package"] --> B["astro:config:setup (Merge Config, Routes, Middleware, Scripts)"]
    B --> C["Config Freeze Cutoff"]
    C --> D["astro:config:done (injectTypes, setAdapter, Final Validation)"]
    D --> E["astro:build:* / astro:server:* (Build Artifacts & Dev Server)"]
```

## 3. Controlling injection timing with `InjectedScriptStage` and `injectRoute`

If an internal framework only exposes a single "append `<script>` to `<head>`" hook, platform teams quickly run into conflicting needs. A dark-mode theme bootstrap must run inline before first paint to prevent a flash of unstyled content. An error tracker should go through Vite bundling and tree-shaking. A server-side request metric hook needs to execute in page frontmatter, never in the browser.

In `packages/astro/src/types/public/integrations.ts`, Astro models these four execution slots with the `InjectedScriptStage` union type:

```ts
// withastro/astro (astro@7.5.1): packages/astro/src/types/public/integrations.ts
export type InjectedScriptStage =
  | 'before-hydration'
  | 'head-inline'
  | 'page'
  | 'page-ssr';
```

These stages differ in both **execution timing** and **whether Vite processes the code**. Choosing the wrong stage introduces subtle runtime failures or bloats static pages:

| Stage (`InjectedScriptStage`) | Execution location and timing | Processed by Vite? | Internal platform use cases | Operational pitfalls |
| :--- | :--- | :--- | :--- | :--- |
| **`head-inline`** | Inline `<script>` inside `<head>` on every page | **No (raw string injected as-is)** | Theme initialization, early boot flags, inline RUM bootstrap | Bare `import` statements or TypeScript syntax fail at runtime in the browser; strict CSP (`script-src`) requires matching hashes or nonces |
| **`before-hydration`** | Client-side right before island hydration runs | **Yes (resolved & bundled)** | Custom element polyfills, pre-hydration state bridges | Won't run on pure static pages that contain zero interactive islands |
| **`page`** | Bundled into every page's client JS chunk | **Yes (resolved & bundled)** | Error tracking (Sentry), click analytics, session keep-alive | Forces a client JS bundle onto otherwise zero-JS pages, so payload size needs strict review |
| **`page-ssr`** | Injected into the frontmatter of every `.astro` page | **Yes (Vite SSR pipeline)** | Per-page server metric hooks, SSR logger context wiring | Runs on every page render on the server; avoid heavy side effects or shared global mutation |

The sharpest edge case here is `head-inline`. Because Astro inserts the string verbatim into `<head>` without passing it through Vite, `import '@company/sdk'` or TypeScript annotations slip past the build and throw a `SyntaxError` in production browsers. Conversely, `page` gets full Vite bundling and minification, but attaching a heavy SDK to `page` quietly erodes the zero-JS default of an MPA. During platform code reviews, ask whether a shared script truly belongs in `page` across every route or can move to `before-hydration` or a route-scoped layout.

Route injection (`injectRoute`) needs similar visibility into conflicts. After collecting both file-system routes (`src/pages/`) and injected routes from `astro:config:setup`, Astro runs `astro:route:setup` and `astro:routes:resolved`. The `astro:routes:resolved` hook hands integrations an array of `IntegrationResolvedRoute` objects containing `pattern`, `patternRegex`, `entrypoint`, `isPrerendered`, `origin`, and a `generate(params)` helper. An internal platform integration can inspect that resolved table to fail the build if a product team accidentally shadows a reserved path like `/health` or marks `/auth/callback` as prerendered.

## 4. Post-processing artifacts and custom prerenderers in `astro:build:*`

Once configuration freezes and `astro build` starts, the core orchestrates Vite client/server builds, static prerendering, and SSR manifest emission. Internal platforms frequently need to tap into specific points of that pipeline—generating CDN `_headers` files, emitting routing manifests for an internal Kubernetes ingress controller, or building a static search index right after pages finish rendering.

`astro@7.5.1` breaks the build lifecycle into five focused hooks, passing each hook only the artifacts that exist at that moment:

| Build hook (in order) | Key parameters | Allowed actions | Internal platform use cases |
| :--- | :--- | :--- | :--- |
| **`astro:build:start`** | `setPrerenderer`, `logger` | Register an `AstroPrerenderer` or factory | Run static prerendering inside a non-Node runtime (such as `workerd`) instead of the host Node process |
| **`astro:build:setup`** | `vite`, `pages`, `target` (`'client' \| 'server'`), `updateConfig` | Mutate Vite `InlineConfig` per build target | Adjust `ssr.external` for server builds or customize Rolldown entry inputs per target |
| **`astro:build:generated`** | `dir`, `routeToHeaders` (`Map<string, HeaderPayload>`) | Post-process generated static files | Convert per-route static `Headers` into CDN `_headers`, CloudFront, or Nginx header rules |
| **`astro:build:ssr`** | `manifest` (`SerializedSSRManifest`), `middlewareEntryPoint` | Consume SSR manifest and middleware path | Emit deployment routing tables, serverless function bundles, or edge middleware packages |
| **`astro:build:done`** | `pages`, `dir`, `assets`, `collections` | Inspect final outputs and write sidecar files | Generate sitemaps, internal search indexes, SRI asset manifests, or CDN cache invalidation lists |

Two hooks in `astro@7.5.1` stand out for internal framework architects.

First, `astro:build:start` introduces `setPrerenderer`, accepting an `AstroPrerenderer` (`setup`, `getStaticPaths`, `render`, `teardown`) or an `AstroPrerendererFactory`. By default, Astro prerenders static pages inside the Node.js process running the build. When your target runtime is non-Node—such as Cloudflare's `workerd` or a custom internal edge runtime—prerendering in Node can hide missing APIs or runtime discrepancies until production. Letting an adapter supply its own prerenderer moves static page generation into the exact runtime that serves traffic.

Second, `astro:build:generated` pairs `routeToHeaders` with `adapterFeatures.staticHeaders`. In a typical static build, calling `Astro.response.headers.set('Cache-Control', ...)` inside a page gets dropped because only HTML files land on disk. When an adapter enables `staticHeaders: true`, Astro records the `Headers` emitted by each static route and passes the map into `astro:build:generated`. Your internal CDN or reverse-proxy adapter can translate that map directly into host-specific header configuration files without asking developers to maintain duplicate YAML or Nginx snippets.

## 5. Build-time fail-fast with Adapter API and `supportedAstroFeatures`

When an organization deploys to multiple targets—static S3 buckets, Kubernetes Node.js containers, and edge proxies—Astro's cleanest architectural decision is **treating an adapter as an ordinary integration that calls `setAdapter()` inside `astro:config:done`**. Because an adapter is already an integration, it can register Vite plugins in `astro:config:setup`, customize prerendering in `astro:build:start`, and package host manifests in `astro:build:ssr` without inventing a second plugin system.

Looking at `AstroAdapter` in `astro@7.5.1`, the contract has three parts:

1. **Entrypoint resolution (`entrypointResolution`)**: Astro 6 deprecated the older `'explicit'` mode (`createExports()`, `exports`, and `args`) in favor of **`entrypointResolution: 'auto'`**. Under `'auto'`, an adapter exports a standard module via `serverEntrypoint` or customizes `vite.build.rolldownOptions.input` directly for its target host.
2. **Output shape controls (`adapterFeatures: AstroAdapterFeatures`)**: Flags such as `middlewareMode` (`'classic' | 'edge'`), `buildOutput` (`'static' | 'server'`), `staticHeaders`, `preserveBuildClientDir`, and `preserveBuildServerDir` tell the build how to structure directories and bundle middleware.
3. **Capability matrix (`supportedAstroFeatures: AstroAdapterFeatureMap`)**: A declarative map telling core which built-in framework features this adapter supports.

The capability matrix is the pattern most worth adopting in an internal framework. Here is how `integrations.ts` defines the contract:

```ts
// withastro/astro (astro@7.5.1): packages/astro/src/types/public/integrations.ts (excerpt)
export type AdapterSupportWithMessage = {
  support: Exclude<AdapterSupportsKind, 'stable'>;
  message: string;
  suppress?: 'all' | 'default';
};

export type AdapterSupport = AdapterSupportsKind | AdapterSupportWithMessage;

export type AstroAdapterFeatureMap = {
  staticOutput?: AdapterSupport;
  hybridOutput?: AdapterSupport;
  serverOutput?: AdapterSupport;
  i18nDomains?: AdapterSupport;
  envGetSecret?: AdapterSupport;
  sharpImageService?: AdapterSupport;
};
```

And here is how `packages/astro/src/integrations/features-validation.ts` enforces it at build time. Notice the default value assigned to every omitted key:

```ts
// withastro/astro (astro@7.5.1): packages/astro/src/integrations/features-validation.ts (excerpt)
export const AdapterFeatureStability = {
  STABLE: 'stable',
  DEPRECATED: 'deprecated',
  UNSUPPORTED: 'unsupported',
  EXPERIMENTAL: 'experimental',
  LIMITED: 'limited',
} as const;

export function validateSupportedFeatures(
  adapterName: string,
  featureMap: AstroAdapterFeatureMap,
  settings: AstroSettings,
  logger: AstroLogger,
): ValidationResult {
  const {
    serverOutput = AdapterFeatureStability.UNSUPPORTED,
    staticOutput = AdapterFeatureStability.UNSUPPORTED,
    hybridOutput = AdapterFeatureStability.UNSUPPORTED,
    i18nDomains = AdapterFeatureStability.UNSUPPORTED,
    envGetSecret = AdapterFeatureStability.UNSUPPORTED,
    sharpImageService = AdapterFeatureStability.UNSUPPORTED,
  } = featureMap;
  // Throws immediately when enabled user config requires an unsupported feature
  // ...
}
```

That **deny-by-default** rule does heavy lifting in real organizations. Suppose your core framework team adds a new server-side capability—say, an image optimization worker or distributed session store—and adds a key to the feature map. Older adapters that haven't implemented it yet don't list the key, so `validateSupportedFeatures` defaults it to `'unsupported'`. If a product team turns the feature on while still targeting an incompatible host, the build fails immediately rather than shipping broken code that throws HTTP 500s in production.

Using `AdapterSupportWithMessage`, an internal adapter can also replace generic errors with actionable internal guidance:

```ts
// Example internal static S3/CDN adapter (@company/adapter-s3-static)
import type { AstroIntegration } from 'astro';

export function companyS3StaticAdapter(): AstroIntegration {
  return {
    name: '@company/adapter-s3-static',
    hooks: {
      'astro:config:done': ({ setAdapter }) => {
        setAdapter({
          name: '@company/adapter-s3-static',
          entrypointResolution: 'auto',
          adapterFeatures: {
            buildOutput: 'static',
            staticHeaders: true,
          },
          supportedAstroFeatures: {
            staticOutput: 'stable',
            hybridOutput: {
              support: 'unsupported',
              message: 'The S3 static adapter does not run server routes. Switch to @company/adapter-k8s-node for SSR.',
            },
            serverOutput: {
              support: 'unsupported',
              message: 'output: "server" cannot deploy to S3 buckets. Check the internal hosting guide.',
            },
            envGetSecret: {
              support: 'unsupported',
              message: 'Server secrets (getSecret) are unavailable in static S3 builds.',
            },
            sharpImageService: 'stable',
          },
        });
      },
    },
  };
}
```

When a developer adds `export const prerender = false` or declares a secret in `env.schema` on a static S3 repo, CI catches the mismatch in seconds and points them to the exact adapter they need.

## 6. Decoupling runtime secret lookups with the `setGetEnv()` bridge

Direct `process.env.PAYMENT_API_KEY` calls are one of the fastest ways to lock application code to a single host runtime. That lookup works inside a standard Node.js container, but breaks on Cloudflare Workers (where secrets arrive through per-request `env` bindings) and violates security rules in Kubernetes clusters that mount secrets as files under `/var/run/secrets/` or require a Vault/KMS client.

Astro decouples secret retrieval with a tiny bridge in `packages/astro/src/env/runtime.ts`, exposed to adapters via `astro/env/setup`:

```ts
// withastro/astro (astro@7.5.1): packages/astro/src/env/runtime.ts (excerpt)
export type GetEnv = (key: string) => string | undefined;
type OnSetGetEnv = () => void;

let _getEnv: GetEnv = (key) => process.env[key];

export function setGetEnv(fn: GetEnv) {
  _getEnv = fn;
  _onSetGetEnv();
}

let _onSetGetEnv: OnSetGetEnv = () => {};

export function setOnSetGetEnv(fn: OnSetGetEnv) {
  _onSetGetEnv = fn;
}

export function getEnv(...args: Parameters<GetEnv>) {
  return _getEnv(...args);
}
```

The bridge works in three steps:

1. **Sensible default**: Without a custom adapter override, `_getEnv` falls back to `process.env[key]` for local Node development.
2. **Early boot override in the adapter**: The adapter's `serverEntrypoint` imports `setGetEnv` from `astro/env/setup` and registers a runtime-specific lookup function before handling requests. A Kubernetes adapter can read mounted secret files or a Vault sidecar cache; an edge adapter wires in its platform bindings.
3. **Paired build-time guard**: `supportedAstroFeatures.envGetSecret` pairs directly with this runtime bridge. If an adapter does not implement `setGetEnv()` and marks `envGetSecret` as `'unsupported'`, any repo calling `getSecret()` fails during the build.

```ts
// Example internal Kubernetes adapter entrypoint (@company/adapter-k8s-node/server.ts)
import fs from 'node:fs';
import { setGetEnv } from 'astro/env/setup';

const secretCache = new Map<string, string>();

// Register the platform secret lookup once at server startup
setGetEnv((key) => {
  if (secretCache.has(key)) return secretCache.get(key);
  const mountedPath = `/var/run/secrets/company/${key}`;
  if (fs.existsSync(mountedPath)) {
    const value = fs.readFileSync(mountedPath, 'utf8').trim();
    secretCache.set(key, value);
    return value;
  }
  return process.env[key];
});
```

Application code only ever writes `import { getSecret } from 'astro:env/server'`. Developers test against `.env` locally, staging reads Kubernetes secret mounts, and edge deployments read host bindings—all without changing a single line of business logic.

## 7. Comparing extension strategies and a design checklist

Before copying Astro's Integrations and Adapter seams into an internal framework, weigh them against simpler alternatives and check whether your organization actually needs the extra contract surface.

| Extension strategy | Strengths | Operational limits | Best-fit team scale |
| :--- | :--- | :--- | :--- |
| **Copied starter templates** | Zero upfront API design, full local freedom | Security, auth, and telemetry fixes cannot propagate cleanly past ~10 repos | 1–3 services or early prototypes |
| **Direct internal mutation (monkey-patching)** | Fast one-off workarounds | Core refactors break downstream internal plugins unpredictably | Avoid except for short-lived hotfixes |
| **Lifecycle hooks + narrow injection + capability matrix (Astro pattern)** | Safe core upgrades, versioned platform packages, build-time fail-fast | Upfront cost to design hook contracts, TypeScript types, and compatibility tests | 5–10+ services or 2+ deployment targets |

**When not to build this pattern**: If your company runs two or three web apps and deploys all of them to one standardized Kubernetes Node.js container, building a full `supportedAstroFeatures` matrix and custom `AstroPrerenderer` contract is over-engineering. At that scale, a shared npm utility library plus a single Vite or Astro config preset keeps maintenance low without locking you into premature hook contracts. Introduce formal extension seams when competing team requirements or multiple deployment targets actually start colliding inside your core repo.

When you do open these seams, watch out for three operational pitfalls:

> Warning: Whenever you expose a config mutation hook like `updateConfig`, enforce a strict config freeze cutoff. Allowing config mutations inside `done` or `build` hooks invalidates earlier adapter validation and `injectTypes` output, creating nondeterministic bugs tied to plugin array order. Likewise, because raw injection stages like `head-inline` bypass Vite's parser and bundler, run CI checks against the built HTML and browser console to catch syntax errors and CSP violations before release.
{: .prompt-warning }

Use these five checks when designing or auditing extension seams in an internal web framework:

- [ ] **Declarative injection over template copy-paste**: Can platform teams ship shared routes (`/health`, `/auth/callback`), middleware, telemetry scripts, and virtual module `.d.ts` files through versioned hooks (`injectRoute`, `addMiddleware`, `injectScript`, `injectTypes`)?
- [ ] **Mutation vs. validation split**: Are config mutations confined to `setup`, while type generation (`injectTypes`), adapter registration (`setAdapter`), and conflict checks run against frozen config in `done`?
- [ ] **Explicit script injection stages**: Do you separate raw inline injection (`head-inline`) from Vite-bundled stages (`before-hydration`, `page`, `page-ssr`) and guard zero-JS pages against accidental bundle bloat?
- [ ] **Deny-by-default capability matrix**: Do deployment adapters declare a `supportedFeatures` map where omitted keys default to `unsupported` and fail fast at build time with actionable messages?
- [ ] **Runtime adapter bridges**: Are host-dependent behaviors—secret lookup (`setGetEnv`), custom prerendering (`setPrerenderer`), and static header output (`routeToHeaders`)—delegated to adapters so application code stays free of `process.env` and host-specific APIs?

### References

{% linkpreview "https://github.com/withastro/astro/blob/main/packages/astro/src/types/public/integrations.ts" %}

{% linkpreview "https://docs.astro.build/en/reference/integrations-reference/" %}

{% linkpreview "https://docs.astro.build/en/reference/adapter-reference/" %}
