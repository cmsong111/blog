---
title: "Splitting four Vite environments and virtual modules in Astro"
description: "How astro@7.5.1 splits client, ssr, astro, and prerender via Vite's Environment API, centralizes dependency rules, and guards server-only virtual modules."
date: 2026-12-10 12:00:00 +0900
tags: [vite, vite-plugin, ssr, architecture, dev-server]
alt_url: /posts/astro-vite-environment-api-and-virtual-modules/
mermaid: true
---

> Once a web framework targets Node.js servers, static CDNs, and edge runtimes like Cloudflare Workers at the same time, "works in `dev`, breaks in production" bugs become routine. I walk through `withastro/astro` to see how it splits four Vite environments and enforces strict client/server boundaries on virtual modules.

> This post references the actual `withastro/astro` source (`astro@7.5.1`, `vite@^8.4.2`) inspected in December 2026.
{: .prompt-info }

## 1. Why a binary client/server split breaks on multi-target apps

Before Vite 6, meta-frameworks separated browser bundles from server rendering with a single `ssr: boolean` flag. As covered in [Vite SSR architecture and entry separation](/en/posts/vite-ssr-architecture-and-entry-separation/), the dev server executed SSR modules inside the local Node.js process via `server.ssrLoadModule()`, and plugins branched on `options?.ssr` inside their hooks. That model stays simple as long as your app deploys to a single Node.js server.

Once a framework supports static HTML prerendering, Node.js servers, and non-Node edge runtimes such as Cloudflare `workerd` or Deno inside one codebase, a binary `ssr` boolean breaks down in three concrete ways.

First is **dev-to-production runtime drift**. Because `ssrLoadModule` runs on the local Node.js module loader, code that imports `node:fs`, `Buffer`, or Node-specific socket APIs passes local development without complaint. Those assumptions only explode after deployment to `workerd`, where the runtime lacks those globals or exposes different bindings. Simulating edge bindings like KV, D1, or R2 inside Node.js forces teams to maintain fragile local proxies and polyfills.

Second is **build-time prerender collision in hybrid apps**. A single project often mixes on-demand SSR endpoints with static pages rendered to HTML at build time. Dynamic routes must be bundled for the target deployment adapter (such as a Cloudflare Worker bundle with strict externalization rules), while static pages only need to execute on the build machine to emit HTML files. Forcing both workloads into one `ssr` environment lets adapter constraints interfere with static rendering, or leaks build-only helpers into the production server bundle.

Third is **virtual module graph leakage**. Meta-frameworks inject route tables, config objects, and middleware lists as virtual modules rather than committed files. When plugins rely only on an `ssr` flag, stopping a client component from accidentally importing a server-only virtual module becomes error-prone. Either server internals (`outDir`, `srcDir`, route manifests) slip into browser chunks, or the build fails late with a vague unresolved-import error.

Astro 6 adopted **Vite's Environment API** in its core, and Astro 7 paired it with **Vite 8 (Rolldown) hook filters** to solve all three issues at the architecture level. Below, I trace the `astro@7.5.1` source file by file to see how those boundaries are enforced in practice.

## 2. Astro's four Vite environments and why each exists

In `packages/astro/src/core/constants.ts`, Astro replaces the binary client/server toggle with **four named environments** exported as a frozen constant object and a union type:

```ts
// withastro/astro (astro@7.5.1): packages/astro/src/core/constants.ts
export const ASTRO_VITE_ENVIRONMENT_NAMES = {
	// Classic Vite server runtime environment (Node, Cloudflare workerd, etc.)
	ssr: 'ssr',
	// Browser bundle environment
	client: 'client',
	// Dev-only runnable fallback when `ssr` isn't locally runnable
	// and core internals need `runner.import`
	astro: 'astro',
	// Build-time environment dedicated to rendering static pages
	prerender: 'prerender',
} as const;

export type AstroEnvironmentNames =
	(typeof ASTRO_VITE_ENVIRONMENT_NAMES)[keyof typeof ASTRO_VITE_ENVIRONMENT_NAMES];
```

Each environment owns an isolated module graph, its own dependency optimization cache, and an explicit plugin scope inside Vite. The top-level split looks like this:

```mermaid
flowchart TD
    A["Vite Dev / Build Server"] --> B["client (Browser Chunks)"]
    A --> C["ssr (Production Runtime)"]
    A --> D["astro (Dev-Only Runnable Fallback)"]
    A --> E["prerender (Build Static HTML)"]
```

From a framework design perspective, the interesting part isn't `client` or `ssr`—it's why Astro splits **`astro` and `prerender` away from `ssr`**.

The `astro` environment acts as a **dev-only runnable fallback**. Under Vite's Environment API, an adapter can replace the `ssr` environment with a custom runtime (such as a `workerd` process). When that happens, `ssr` is no longer a standard `RunnableDevEnvironment`, so Astro's dev server core cannot call `runner.import()` on it to evaluate internal modules or config helpers. Keeping a separate `astro` runnable environment lets core dev internals load modules safely without touching the target runtime. As the source comment warns, `astro` is strictly for development and never ships to production.

The `prerender` environment isolates **build-time static page generation**. During `astro build` on a hybrid site, dynamic routes compile inside `ssr` for the target adapter while static routes render inside `prerender` to produce HTML files. Notice the practical warning written directly in `constants.ts`: if your plugin runs in `ASTRO_VITE_ENVIRONMENT_NAMES.ssr`, you usually need to register it for `ASTRO_VITE_ENVIRONMENT_NAMES.prerender` as well, or static builds will miss the plugin entirely.

Here is how the four environments compare across lifecycle and responsibility:

| Environment | Active phase | Runtime / Output | Core job and reason for isolation |
| :--- | :--- | :--- | :--- |
| `client` | `dev` / `build` | Browser JS & CSS chunks | Client islands, `<script>` bundling, and browser HMR |
| `ssr` | `dev` / `build` | Target server runtime (Node, `workerd`, etc.) | On-demand routes, API endpoints, and adapter-specific bundles |
| `astro` | `dev` only | Local Node runnable runner | Safe `runner.import` fallback when `ssr` is non-runnable locally |
| `prerender` | `build` only | Build-time static HTML generator | Isolates static page rendering from production `ssr` adapter constraints |

Centralizing these names in `ASTRO_VITE_ENVIRONMENT_NAMES` and `AstroEnvironmentNames` keeps every core plugin and third-party adapter aligned without fragile string literals scattered across the repo.

## 3. Centralizing dependency resolution and pre-bundling in configEnvironment

Once a framework manages four module graphs, dependency resolution rules quickly drift if every plugin patches `ssr.noExternal` or `optimizeDeps` on its own. Some packages must always pass through Vite's transform pipeline (`noExternal`), legacy CJS packages may need to stay external only in dev (`external`), and monorepos need strict deduplication (`dedupe`) so core singletons don't split into two copies.

Astro centralizes all of these rules in a single plugin—`packages/astro/src/vite-plugin-environment/index.ts`—using Vite's `configEnvironment` hook:

```ts
// withastro/astro (astro@7.5.1): packages/astro/src/vite-plugin-environment/index.ts (excerpt)
const ONLY_DEV_EXTERNAL = [
	'prismjs/components/index.js',
	'string-width',
];

const ALWAYS_NOEXTERNAL = [
	'astro',
	'astro/components',
	'@nanostores/preact',
	'@fontsource/*',
	'neotraverse',
];

export function vitePluginEnvironment({
	command,
	settings,
	astroPkgsConfig,
}: Payload): vite.Plugin {
	const srcDirPattern = convertPathToPattern(fileURLToPath(settings.config.srcDir));

	return {
		name: 'astro:environment',
		configEnvironment(environmentName, _options): EnvironmentOptions {
			const finalEnvironmentOptions: EnvironmentOptions = {
				optimizeDeps: { include: [], exclude: [] },
				resolve: {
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

				if (_options.optimizeDeps?.noDiscovery === false) {
					finalEnvironmentOptions.optimizeDeps = {
						entries: [`${srcDirPattern}**/*.{ts,js,mjs,mts,jsx,tsx,vue,svelte,html,astro,mdx}`],
						extensions: ['.mts'],
						include: [],
						exclude: [],
					};
				}
			}

			if (environmentName === ASTRO_VITE_ENVIRONMENT_NAMES.client) {
				finalEnvironmentOptions.optimizeDeps = {
					include: [
						'astro > html-escaper',
						'astro/runtime/client/dev-toolbar/entrypoint.js',
					],
					exclude: ['astro:*', 'virtual:astro:*', 'astro/virtual-modules/prefetch.js'],
					entries: [`${srcDirPattern}**/*.{jsx,tsx,vue,svelte,html,astro,mdx}`],
					rolldownOptions: {
						plugins: [rolldownAstroClientScanPlugin()],
					},
				};
			}

			return finalEnvironmentOptions;
		},
	};
}
```

Five engineering decisions packed into these 120 lines translate directly to internal frameworks.

First is **global `resolve.dedupe: ['astro']`**. In pnpm workspaces or monorepos, a third-party integration package and the root application can resolve different copies of the framework core. If your core holds module-level registries or request context helpers, duplicate instances produce subtle runtime failures. Setting `dedupe` once in the base `EnvironmentOptions` guarantees every environment resolves the same core instance.

Second is **splitting `ALWAYS_NOEXTERNAL` from `ONLY_DEV_EXTERNAL`**. Every entry in `ALWAYS_NOEXTERNAL` solves a concrete bundler problem: `astro` and `astro/components` must run through Vite because native ESM fails on nested `.astro` imports and certain `exports` maps; `@fontsource/*` ships CSS assets that require Vite processing; and `neotraverse` must be bundled so prerender output resolves Astro's own copy instead of an older hoisted transitive version. Conversely, `ONLY_DEV_EXTERNAL` (`prismjs/components/index.js` and `string-width`) isolates CJS dependencies that break inside Vite's dev transform pipeline. Gating that list on `command === 'dev'` fixes local development without altering production bundling.

Third is **the `_options.resolve?.noExternal !== true` guard**. Edge adapters such as Cloudflare Workers set `resolve.noExternal: true` because the entire worker must bundle into a self-contained artifact. If your core plugin overwrote `noExternal` and `external` with arrays blindly, you would break edge bundling. Checking `_options.resolve?.noExternal !== true` preserves adapter intent.

Fourth is **upfront server dependency scanning for edge runtimes**. The `_options.optimizeDeps?.noDiscovery === false` branch targets server environments with active dependency discovery (such as `workerd`). Discovering a new dependency mid-request triggers late re-optimization, which reloads `workerd` modules while a request is still in flight. Scanning `srcDirPattern` upfront—and explicitly adding `extensions: ['.mts']` since Vite doesn't classify `.mts` as scannable by default—prevents those mid-request reloads.

Fifth is **client-side `optimizeDeps` exclusions and `rolldownAstroClientScanPlugin`**. Listing `astro:*` and `virtual:astro:*` in `exclude` stops Vite's pre-bundler from trying to resolve virtual specifiers as npm packages. Meanwhile, `.astro` files don't render on the client, yet their `<script>` tags can import workspace dependencies. Instead of relying on Vite's regex HTML scanner, Astro 7.5.1 passes `rolldownAstroClientScanPlugin()` into `rolldownOptions.plugins`. That scanner calls `@astrojs/compiler-rs` to extract only real hoisted scripts, ignoring `is:inline` scripts and markup-like strings inside expressions. Catching those workspace imports during the initial scan avoids late re-optimizations that trigger `504 Outdated Optimize Dep` errors on already-served modules like the dev toolbar.

## 4. Guarding server-only virtual modules across environments

As explained in [Vite plugin virtual modules in depth](/en/posts/vite-plugin-virtual-modules-in-depth/), virtual modules inject filesystem-derived state (routes, configs, env schemas) into runtime code without writing generated files into source directories. In a multi-environment framework, though, virtual modules introduce a clear risk: what happens when a developer imports `astro:config/server` inside a browser component?

Astro builds a **two-layer defense** across plugin registration (`applyToEnvironment`) and module loading (`this.environment.name`).

At the lower layer, `packages/astro/src/manifest/serialized.ts` restricts the internal `virtual:astro:manifest` plugin using `applyToEnvironment`:

```ts
// withastro/astro (astro@7.5.1): packages/astro/src/manifest/serialized.ts (excerpt)
applyToEnvironment(environment) {
	return (
		environment.name === ASTRO_VITE_ENVIRONMENT_NAMES.astro ||
		environment.name === ASTRO_VITE_ENVIRONMENT_NAMES.ssr ||
		environment.name === ASTRO_VITE_ENVIRONMENT_NAMES.prerender
	);
}
```

Because of this hook, `virtual:astro:manifest`—and the server-only virtual modules it imports, such as `virtual:astro:routes` and `virtual:astro:pages`—never register in the `client` environment at all.

At the user-facing layer, `packages/astro/src/manifest/virtual-module.ts` exposes both `astro:config/server` and `astro:config/client` from a single plugin (`astro-manifest-plugin`) that runs in every environment:

```ts
// withastro/astro (astro@7.5.1): packages/astro/src/manifest/virtual-module.ts (excerpt)
const VIRTUAL_SERVER_ID = 'astro:config/server';
const RESOLVED_VIRTUAL_SERVER_ID = '\0' + VIRTUAL_SERVER_ID;
const VIRTUAL_CLIENT_ID = 'astro:config/client';
const RESOLVED_VIRTUAL_CLIENT_ID = '\0' + VIRTUAL_CLIENT_ID;

export default function virtualModulePlugin({ settings }: { settings: AstroSettings }): Plugin {
	const config = settings.config;
	// Pre-compute clientConfigCode from settings.config (applying the same i18n
	// toRoutingStrategy -> toFallbackType -> fromRoutingStrategy roundtrip) so
	// astro:config/client inlines safe fields without importing virtual:astro:manifest.

	return {
		name: 'astro-manifest-plugin',
		resolveId: {
			filter: {
				id: new RegExp(`^(${VIRTUAL_SERVER_ID}|${VIRTUAL_CLIENT_ID})$`),
			},
			handler(id) {
				if (id === VIRTUAL_SERVER_ID) return RESOLVED_VIRTUAL_SERVER_ID;
				if (id === VIRTUAL_CLIENT_ID) return RESOLVED_VIRTUAL_CLIENT_ID;
			},
		},
		load: {
			filter: {
				id: new RegExp(`^(${RESOLVED_VIRTUAL_SERVER_ID}|${RESOLVED_VIRTUAL_CLIENT_ID})$`),
			},
			handler(id) {
				if (id === RESOLVED_VIRTUAL_CLIENT_ID) {
					return { code: clientConfigCode };
				}
				if (id === RESOLVED_VIRTUAL_SERVER_ID) {
					if (this.environment.name === ASTRO_VITE_ENVIRONMENT_NAMES.client) {
						throw new AstroError({
							...AstroErrorData.ServerOnlyModule,
							message: AstroErrorData.ServerOnlyModule.message(VIRTUAL_SERVER_ID),
						});
					}
					const code = `
import { manifest } from '${SERIALIZED_MANIFEST_ID}'
import { fromRoutingStrategy } from "astro/app";
// Re-exports server fields: base, build, cacheDir, outDir, publicDir, srcDir, root, etc.
`;
					return { code };
				}
			},
		},
	};
}
```

Three design choices stand out here:

1. **Fail fast with an actionable error**: If `astro:config/server` were hidden via `applyToEnvironment`, a mistaken client import would fail with Vite's generic "Failed to resolve import" error. By resolving the ID in all environments and checking `this.environment.name === ASTRO_VITE_ENVIRONMENT_NAMES.client` inside `load`, Astro throws `AstroErrorData.ServerOnlyModule` immediately at bundle or dev transform time.
2. **Inline safe client values instead of importing the server manifest**: `astro:config/server` imports `virtual:astro:manifest` and exposes filesystem URLs (`cacheDir`, `outDir`, `publicDir`, `srcDir`, `root`, `build.server`, `build.client`). `astro:config/client` cannot touch `virtual:astro:manifest` because that module is excluded from the `client` environment. Instead, the plugin pre-serializes only browser-safe fields (`base`, `trailingSlash`, `serverIslandRoutePrefix`, `site`, `compressHTML`, `build.format`, `i18n`, `image`) directly from `settings.config`, running `i18n` through the same `toRoutingStrategy` → `toFallbackType` → `fromRoutingStrategy` roundtrip so client and server values never diverge.
3. **Stick to the `\0` resolved-ID prefix**: Prefixing resolved virtual IDs with a null byte (`\0`) signals to Rollup, Rolldown, and downstream plugins not to treat the specifier as a filesystem path or run unrelated transforms on it.

## 5. Cutting plugin overhead with Vite 8 Rolldown hook filters

Look closely at `resolveId` and `load` in both `manifest/virtual-module.ts` and `manifest/serialized.ts`. Neither hook is a plain function anymore—both use the `{ filter, handler }` object hook form introduced for **Rolldown**, Vite 8's Rust-based bundler.

In traditional Rollup plugins, `resolveId(id)` and `load(id)` execute in JavaScript for every module in the graph. Even when a plugin only cares about two virtual specifiers (`astro:config/server` and `astro:config/client`), the bundler still invokes the JS function across thousands of `.ts`, `.tsx`, and `node_modules` files just to return `undefined` on line one.

With a Rust bundler, every unnecessary JS hook call pays an N-API bridge roundtrip to cross between Rust and JavaScript and serialize module strings. Multiply 20 framework plugins by 5,000 modules and those empty checks add measurable latency to dev startup and production builds.

Declaring `filter: { id: RegExp }` moves the match check into Rust. Rolldown compiles the regex on the native side and skips invoking the JS `handler` whenever a module ID does not match:

```ts
// Object hook syntax lets Rolldown filter non-matching IDs in Rust before crossing to JS
resolveId: {
	filter: {
		id: new RegExp(`^(${VIRTUAL_SERVER_ID}|${VIRTUAL_CLIENT_ID})$`),
	},
	handler(id) {
		if (id === VIRTUAL_SERVER_ID) return RESOLVED_VIRTUAL_SERVER_ID;
		if (id === VIRTUAL_CLIENT_ID) return RESOLVED_VIRTUAL_CLIENT_ID;
	},
},
```

Two practical rules apply when adopting Rolldown hook filters in your own plugins.

First, **anchor and escape your patterns cleanly**. Omitting `^` and `$` lets substring matches slip through the Rust filter into JS. In `load.filter.id`, make sure the regex matches the `\0`-prefixed resolved ID returned by `resolveId`. If your virtual module IDs can contain regex metacharacters like `.` or `+`, escape them before building the `RegExp`.

Second, **separate static filtering from dynamic guards**. Because Rolldown evaluates `filter` in Rust, it only accepts static patterns—not arbitrary JS predicates like `this.environment.name`. Astro layers three mechanisms cleanly: `applyToEnvironment` filters whole plugins per environment, `filter: { id }` filters module IDs in Rust, and `this.environment.name` inside `handler` produces clear domain errors for the few matched virtual modules.

## 6. Keeping virtual modules and .d.ts declarations in sync

Runtime guards only cover half the problem. If TypeScript doesn't know what a virtual module exports, product engineers hit `TS2307: Cannot find module 'company:config/client'` in their editor, or maintain hand-written `env.d.ts` files that drift out of sync with the actual plugin output.

Astro addresses this in `packages/astro/src/core/sync/index.ts`. During `syncInternal`, core modules and integrations push generated type definitions into `settings.injectedTypes`. Astro then writes `.astro/types.d.ts` and wires `src/env.d.ts` to reference it. Teams never edit virtual module declarations by hand, and type checking stays aligned with the current project config.

When building an internal framework, pair every virtual module plugin with a type generator driven by the same config schema:

```ts
// packages/framework/src/vite/virtual-config.ts
import { mkdir, writeFile } from 'node:fs/promises';
import path from 'node:path';
import type { Plugin } from 'vite';

const CLIENT_ID = 'company:config/client';
const SERVER_ID = 'company:config/server';

export async function syncVirtualConfigTypes(rootDir: string): Promise<void> {
	const dtsDir = path.join(rootDir, '.framework');
	await mkdir(dtsDir, { recursive: true });

	const content = `// Auto-generated by framework sync. Do not edit manually.
declare module '${CLIENT_ID}' {
	export const base: string;
	export const site: string | undefined;
}

declare module '${SERVER_ID}' {
	export const base: string;
	export const internalApiUrl: string;
}
`;
	await writeFile(path.join(dtsDir, 'types.d.ts'), content, 'utf-8');
}

export function companyConfigPlugin(
	rootDir: string,
	config: { base: string; site?: string; internalApiUrl: string },
): Plugin {
	return {
		name: 'company:virtual-config',
		async configResolved() {
			// Regenerate .d.ts whenever dev or build starts
			await syncVirtualConfigTypes(rootDir);
		},
		resolveId: {
			filter: { id: new RegExp(`^(${CLIENT_ID}|${SERVER_ID})$`) },
			handler(id) {
				return '\0' + id;
			},
		},
		load: {
			filter: { id: new RegExp(`^\0(${CLIENT_ID}|${SERVER_ID})$`) },
			handler(id) {
				if (id === '\0' + CLIENT_ID) {
					return `export const base = ${JSON.stringify(config.base)};\nexport const site = ${JSON.stringify(config.site)};`;
				}
				if (id === '\0' + SERVER_ID) {
					if (this.environment.name === 'client') {
						throw new Error(`[company:framework] "${SERVER_ID}" cannot be imported in the client environment.`);
					}
					return `export const base = ${JSON.stringify(config.base)};\nexport const internalApiUrl = ${JSON.stringify(config.internalApiUrl)};`;
				}
			},
		},
	};
}
```

Hook type generation into three places so it never goes stale: `dev` startup (plus your config file watcher), `build` startup, and a standalone `framework sync` CLI command. Add `.framework/` to `.gitignore`, and run `framework sync && tsc --noEmit` in CI so type checks pass on clean checkouts without committing generated files.

## 7. Decision criteria, production pitfalls, and checklist

Splitting four Vite environments pays off for multi-target frameworks, not for every web app. Compare the trade-offs before adding custom environments to your build pipeline:

| Concern | Single SSR environment (`ssrLoadModule`) | Vite Environment API (multi-environment) |
| :--- | :--- | :--- |
| **Local edge/worker parity** | Relies on Node.js mocks and manual polyfills | Runs the target runtime (`workerd`, etc.) directly in dev |
| **Server-only module safety** | Caught late at runtime or during bundle audits | Blocked immediately via `applyToEnvironment` + `this.environment.name` |
| **Hybrid static prerendering** | Competes with SSR adapter plugin branches | Isolated inside a dedicated `prerender` build environment |
| **Dependency & pre-bundle rules** | Concentrated in global `ssr.noExternal`, prone to conflicts | Scoped per environment inside `configEnvironment` |
| **Implementation & maintenance cost** | Low (single graph, standard plugins) | Medium to high (runner lifecycle, multi-graph invalidation) |
| **Best fit** | Single Node.js server apps, pure client SPAs | Internal meta-frameworks, multi-target or hybrid SSR apps |

**When not to use this pattern**: If your application deploys exclusively to one Node.js server or runs as a client-only SPA—with no edge runtime target and no build-time static prerendering—introducing four custom environments adds runner lifecycle and cache-invalidation overhead for zero practical gain. Wait until you actually support multiple deployment targets or maintain a shared framework core used by several product teams.

If you do adopt Vite's Environment API, watch out for four recurring operational pitfalls:

> Warning: When running custom Vite module runners across multiple environments, invalidating Vite's `moduleGraph` on file edits is not enough. You also need to clear each runner's `evaluatedModules` cache, or dev servers will keep serving stale virtual manifests and route tables.
{: .prompt-warning }

1. **Stale runner `evaluatedModules` caches**: Whenever a file watcher regenerates a virtual module, invalidate both the module graph node and the runner's evaluated cache for every affected server environment (`ssr`, `astro`).
2. **Forgetting `prerender` next to `ssr`**: Writing `environment.name === 'ssr'` out of habit works in `dev` and dynamic deployments, then fails during production builds with static routes. Audit every server-side plugin against `ssr`, `astro`, and `prerender` together.
3. **Clobbering adapter `resolve.noExternal: true`**: Skipping the `_options.resolve?.noExternal !== true` check in `configEnvironment` overwrites edge adapter settings with an array, breaking self-contained worker bundles after deployment.
4. **Missing `optimizeDeps.exclude` for virtual prefixes**: If you introduce custom virtual specifiers (`company:*`, `virtual:company:*`) without excluding them from client `optimizeDeps`, Vite's dependency pre-bundler tries to resolve them from `node_modules` and fails on dev startup.

Use this five-point checklist before shipping your framework's environment and virtual module layer:

- [ ] Are deployment targets (`client`, `ssr`, `prerender`) and any dev-only runnable fallback (`astro`) defined centrally as constants and a union type?
- [ ] Does `configEnvironment` set `resolve.dedupe` for core framework packages while preserving adapter `resolve.noExternal === true` settings?
- [ ] Do internal server virtual modules use `applyToEnvironment`, and do user-facing server virtual modules throw an explicit error when `this.environment.name === 'client'`?
- [ ] Do virtual module hooks declare Rolldown `filter: { id }` patterns, and are custom virtual prefixes listed in client `optimizeDeps.exclude`?
- [ ] Do `dev`, `build`, and a standalone `sync` CLI regenerate `.d.ts` declarations for every virtual module?

### References

{% linkpreview "https://github.com/withastro/astro/blob/astro%407.5.1/packages/astro/src/core/constants.ts" %}

{% linkpreview "https://github.com/withastro/astro/blob/astro%407.5.1/packages/astro/src/vite-plugin-environment/index.ts" %}

{% linkpreview "https://github.com/withastro/astro/blob/astro%407.5.1/packages/astro/src/manifest/virtual-module.ts" %}

{% linkpreview "https://vite.dev/guide/api-environment.html" %}
