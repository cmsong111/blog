---
title: "Configuring Vite environment variables and modes"
description: "Set environment precedence for development, staging, and production, load values in vite.config.ts, and verify what Vite embeds in the client bundle."
date: 2026-08-07 12:00:00 +0900
tags: [vite, configuration, frontend]
alt_url: /posts/vite-env-and-mode-configuration/
mermaid: true
---

> When a frontend app moves between local development, staging, and production, unclear environment injection can point traffic at the wrong backend or leak server secrets into the bundle. This guide walks through Vite's `import.meta.env` static replacement, `.env` file precedence and `VITE_` exposure rules, `loadEnv` inside `vite.config.ts`, and the cases where build-time env variables are the wrong tool.

> The examples use Vite, TypeScript, and pnpm. The screenshots show the staging and production builds in the example project.
{: .prompt-info }

---

## 1. How `import.meta.env` differs from `process.env`

In traditional Webpack setups such as Create React App, browser code read environment values through Node.js's global `process.env` object. Browsers don't have a native `process` global, so older bundlers had to simulate it with `DefinePlugin` replacements or heavy polyfills.

Vite builds directly on native ES modules and exposes environment variables through **`import.meta.env`**, a Vite extension of the standard ECMAScript `import.meta` metadata object. During local development, the Vite dev server supplies these values when transforming modules. During a production build, Vite replaces eligible references statically.

```typescript
// src/services/apiClient.ts
// Read environment values in browser code
const API_BASE_URL = import.meta.env.VITE_API_BASE_URL;
const IS_DEBUG_MODE = import.meta.env.DEV;
```

### Static replacement and dead code elimination

In a production build, Vite doesn't leave a runtime lookup against an environment dictionary. As code moves through esbuild and Rollup, Vite replaces expressions like `import.meta.env.VITE_API_BASE_URL` and `import.meta.env.DEV` with literal values.

```javascript
// Source before the build
if (import.meta.env.DEV) {
  console.log("Endpoint:", import.meta.env.VITE_API_BASE_URL);
}

// After replacement in the production bundle
if (false) {
  console.log("Endpoint:", "https://api.namju.kim");
}
```

Once `import.meta.env.DEV` becomes `false`, Rollup's dead code elimination and tree-shaking passes drop the entire unreachable branch from the output. Putting debug loggers, local mock setup, or internal diagnostic panels behind `import.meta.env.DEV` keeps them out of the shipped bundle.

### The `VITE_` prefix as an exposure boundary

Anything baked into a client bundle is public. Any user can open DevTools, inspect `dist/assets/*.js`, and read every embedded string. Build machines and CI runners often carry database URLs, payment secrets, and signing keys in their shell environment alongside frontend settings.

To stop those server-only values from leaking into the browser, Vite exposes only variables prefixed with **`VITE_`** by default (plus built-in keys such as `MODE`, `DEV`, `PROD`, `SSR`, and `BASE_URL`). Variables without that prefix stay invisible to client code even if they live in the same `.env` file. You can customize `envPrefix` in `vite.config.ts`, but setting it to an empty string (`''`) removes this guard and shouldn't be used in production projects.

---

## 2. Modes and `.env` file loading precedence

Vite picks a default mode from the command you run: `vite` starts in `development` mode, and `vite build` runs in `production` mode.

Most teams also need a **`staging`** environment for QA or pre-release checks. You can pass `--mode staging` to load staging configuration while still running a production build. Note that `--mode staging` changes `import.meta.env.MODE` and selects staging `.env` files, but `vite build` still executes the production bundling pipeline unless you explicitly change build options.

```bash
# bash
# Commands to run through the package scripts
pnpm vite build --mode staging
pnpm vite build --mode production
```

### Dotenv precedence and exposure boundary matrix

Vite loads `.env` files from the project root in a fixed priority order, where higher-priority files override lower-priority ones. Any variable that already exists in the shell or CI process environment before Vite starts wins over every `.env` file.

```mermaid
flowchart TD
    F1[".env.[mode].local (local mode overrides)"] -->|"Overrides"| F2[".env.[mode] (shared mode defaults)"]
    F2 -->|"Overrides"| F3[".env.local (local overrides for all modes)"]
    F3 -->|"Overrides"| F4[".env (shared defaults for all modes)"]
```

The table below maps precedence, Git tracking, and client exposure across every layer.

| Source / file | Precedence | Active modes | Commit to Git? | `VITE_*` exposed to client | Unprefixed vars exposed to client |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **OS / CI process env** | 1st (highest) | Current invocation | Never (injected) | Yes | No (`vite.config.ts` only) |
| **`.env.[mode].local`** | 2nd | Matching `[mode]` only | Ignore in `.gitignore` | Yes | No (`loadEnv` only) |
| **`.env.[mode]`** | 3rd | Matching `[mode]` only | Commit (team defaults) | Yes | No (`loadEnv` only) |
| **`.env.local`** | 4th | All modes | Ignore in `.gitignore` | Yes | No (`loadEnv` only) |
| **`.env`** | 5th (fallback) | All modes | Commit (base defaults) | Yes | No (`loadEnv` only) |

For `pnpm vite build --mode staging`, Vite resolves values in this order after process environment variables: `.env.staging.local`, `.env.staging`, `.env.local`, and finally `.env`. I commit shared non-secret defaults in `.env` and `.env.staging`, and keep personal overrides in ignored `.local` files. Restart the dev server whenever you edit a `.env` file so Vite reloads the updated values.

### Comparing staging and production build output

Running the staging and production build scripts shows how mode selection changes the injected endpoint and output size.

![Build logs comparing Vite staging and production modes](/assets/images/2026-08-07/vite-mode-build-staging-production.png)
_Figure 1. Staging and production builds inject different API endpoints and apply their respective minification settings._

In this example, the `staging` build embeds `https://api-staging.namju.kim`, while the `production` build embeds `https://api.namju.kim`. The production config also strips console calls through Terser, which accounts for part of the bundle size reduction. Switching `--mode` alone doesn't enable Terser; if build behavior diverges across environments, separate those layers cleanly as covered in [splitting Vite configuration by command and mode](/en/posts/vite-configuration-splitting-strategy/).

---

## 3. Loading environment values explicitly in `vite.config.ts`

A common trap is trying to read `import.meta.env` or `process.env.VITE_API_BASE_URL` directly at the top level of `vite.config.ts`.

Vite evaluates the config file before it resolves `root` and `envDir` to parse your `.env` files. At config evaluation time, `process.env` only contains variables already exported in your shell or CI runner, so values defined solely in `.env.staging` come back as `undefined`.

To read `.env` files inside the config, export a function from `defineConfig`, receive `mode`, and call Vite's **`loadEnv`** helper.

```typescript
// vite.config.ts
import { defineConfig, loadEnv } from 'vite';
import react from '@vitejs/plugin-react';

export default defineConfig(({ mode }) => {
  // 1. Read the dotenv files for this mode from the working directory.
  // An empty prefix loads values regardless of whether they start with VITE_.
  const env = loadEnv(mode, process.cwd(), '');

  console.log(`[vite.config] Current Mode: ${mode}`);
  console.log(`[vite.config] Target API: ${env.VITE_API_BASE_URL}`);

  return {
    plugins: [react()],
    server: {
      port: 3000,
      // Use the environment value as the API proxy target
      proxy: {
        '/api': {
          target: env.VITE_API_BASE_URL || 'http://localhost:8080',
          changeOrigin: true,
          rewrite: (path) => path.replace(/^\/api/, '')
        }
      }
    },
    define: {
      // Define an optional global constant
      __BUILD_TIMESTAMP__: JSON.stringify(new Date().toISOString())
    }
  };
});
```

Passing an empty string `''` as the third argument to `loadEnv` lets Node.js config code read both `VITE_` and unprefixed variables. Calling `loadEnv` doesn't expose those variables to the browser by itself. However, if you copy any loaded secret into `define` or a virtual module imported by client code, it will land in the client bundle. Keep config-only values (such as proxy targets or sourcemap upload tokens) strictly separate from browser constants.

---

## 4. Typing `import.meta.env` and verifying the bundle

Out of the box, TypeScript treats `import.meta.env` loosely enough that a typo in a custom variable name won't trigger a compile error. You only discover the mistake at runtime when a request goes to `undefined/users`.

Augmenting Vite's `ImportMetaEnv` interface in `src/vite-env.d.ts` via declaration merging gives you IDE autocomplete and compile-time checks across the codebase.

```typescript
// src/vite-env.d.ts
/// <reference types="vite/client" />

interface ImportMetaEnv {
  /** REST API base endpoint */
  readonly VITE_API_BASE_URL: string;
  /** Whether the local mock service worker is enabled */
  readonly VITE_ENABLE_MOCK: string;
  /** Sentry error tracking DSN */
  readonly VITE_SENTRY_DSN?: string;
  /** Application version */
  readonly VITE_APP_VERSION: string;
}

interface ImportMeta {
  readonly env: ImportMetaEnv;
}
```

### Limits of compile-time types and string parsing

This declaration is a compile-time contract only. It doesn't check whether a deployment pipeline actually supplied `VITE_API_BASE_URL`, and Vite always reads custom `.env` values as **strings**. If you set `VITE_ENABLE_MOCK=false` and write `if (import.meta.env.VITE_ENABLE_MOCK)`, JavaScript treats the non-empty string `"false"` as truthy.

Parse boolean flags explicitly (`import.meta.env.VITE_ENABLE_MOCK === 'true'`) and validate required keys once at application startup so missing config fails fast. On Vite versions that support `strictImportMetaEnv`, you can also opt in to stricter checks against unknown keys.

### Verifying the built output

After running a staging build, inspect `dist/assets/*.js` to confirm that the expected hostname was statically replaced and no unintended environment URL slipped in.

![Terminal checks for the API URL embedded in Vite's generated JavaScript](/assets/images/2026-08-07/vite-runtime-import-meta-env-terminal.png)
_Figure 2. The staging URL is inlined in the generated bundle, and the preview server is ready for a live request check._

Searching the emitted files with `grep` confirms that `import.meta.env.VITE_API_BASE_URL` disappeared and was replaced with `"https://api-staging.namju.kim"`. Launching `vite preview` and watching the actual network request verifies the end-to-end destination before deployment.

---

## 5. Production pitfalls and when not to use build-time env

> **Warning — Never put secrets in `VITE_` variables**: Every `VITE_` variable and every `define` constant is embedded as plain text in `dist/assets/*.js`. Anyone can inspect it in DevTools. Never store database credentials, AWS keys, payment secrets, or private signing tokens in `VITE_` variables—keep them behind a backend API or BFF proxy.
{: .prompt-warning }

### Access patterns that break static replacement

Vite's production replacement looks for direct static property access (`import.meta.env.VITE_XXX`). Destructuring or computed bracket lookups can miss static replacement and evaluate to `undefined` in production.

```typescript
// Avoid: static replacement may not rewrite destructured properties
const { VITE_API_BASE_URL } = import.meta.env;

// Prefer: reference the full static property path directly
const apiUrl = import.meta.env.VITE_API_BASE_URL;
```

Avoid dynamic lookups such as `import.meta.env[key]` as well. If you need to pick an endpoint dynamically, map known keys through an explicit object literal or `switch` statement where each branch reads the full `import.meta.env.VITE_*` identifier.

### When not to use Vite build-time environment variables

Build-time replacement works well when each target environment runs its own build step. It breaks down in three common cases:

- **Build-once, deploy-many container pipelines**: If your release process builds a single Docker image, verifies that exact image digest on staging, and promotes it unchanged to production, baking `VITE_API_BASE_URL` into the JS bundle forces a rebuild per environment. Instead, inject runtime configuration at container startup via a generated `/config.json` or a small `window.__APP_CONFIG__` script served by Nginx.
- **Live operational toggles**: Feature flags for A/B tests, maintenance banners, or kill switches that need to flip without a redeploy shouldn't live in `.env` files. Fetch them at runtime from a backend config endpoint or a dedicated feature-flag service.
- **Credentialed operations**: Any value that grants privileged access to third-party APIs or internal infrastructure belongs strictly on the server, never in a client bundle.

---

## 6. Summary and checklist

Vite's `import.meta.env` and mode system pair standard browser ESM semantics with build-time literal replacement and dead code elimination. When you lock down `.env` file precedence, read config-time values through `loadEnv`, type your keys in `vite-env.d.ts`, and inspect the emitted bundle, environment drift becomes much easier to catch before release.

Before shipping a Vite build pipeline, run through these four checks:

- [ ] Are `.env.local` and `.env.*.local` listed in `.gitignore` so personal overrides never enter version control?
- [ ] Are all `VITE_*` variables and `vite.config.ts` `define` entries free of secrets, private API keys, and credentials?
- [ ] Does client code read `import.meta.env.VITE_*` via direct static property access (no destructuring or dynamic keys) and parse boolean strings explicitly?
- [ ] Have you verified the substituted URLs inside `dist/assets/*.js`, and switched to runtime config injection if your pipeline promotes a single container image across environments?

{% linkpreview "https://vite.dev/guide/env-and-mode.html" %}
