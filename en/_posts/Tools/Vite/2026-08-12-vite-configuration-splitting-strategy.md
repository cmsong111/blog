---
title: "Splitting Vite configuration by command and mode"
description: "Use Vite's mergeConfig to share plugins and aliases, keep development proxy settings separate, and verify staging and production builds."
date: 2026-08-12 12:00:00 +0900
tags: [vite, configuration, build-tools]
alt_url: /posts/vite-configuration-splitting-strategy/
mermaid: true
---

> A single `vite.config.ts` is easy to start with, but once local proxies, HMR options, hidden staging source maps, Terser stripping, and manual vendor chunks pile up, nested conditionals make every edit risky. This guide compares single-file branching against `mergeConfig`-based splitting, walks through a three-layer `base`/`dev`/`prod` setup, and covers merge pitfalls and when to keep one file.

> The build examples use Vite and pnpm. The production snippet uses the Rollup-compatible configuration field and includes a note for Vite 8.
{: .prompt-info }

---

## 1. Why a single `vite.config.ts` grows fragile and how strategies compare

At the start of a project, one `vite.config.ts` file is all you need. As the app moves toward production, each environment pulls the config in a different direction:

- **Development (`dev`)**: Fast inline source maps, local API proxying, HMR WebSocket overrides, and mock middleware.
- **Staging (`staging`)**: Production-like chunk splitting paired with hidden source maps for error tracking and QA triage.
- **Production (`prod`)**: Stripping `console.log` and `debugger` calls through Terser, splitting long-lived vendor chunks, and hashed asset filenames.

Keeping every branch inside one function quickly produces overlapping ternaries:

```typescript
// Example of a single config with overlapping conditions
export default defineConfig(({ command, mode }) => {
  const isDev = command === 'serve';
  const isProd = mode === 'production';

  return {
    server: isDev ? { proxy: { ... } } : undefined,
    build: {
      sourcemap: isDev ? 'inline' : isProd ? false : 'hidden',
      minify: isProd ? 'terser' : 'esbuild',
      terserOptions: isProd ? { compress: { drop_console: true } } : undefined
    }
  };
});
```

Once that file stretches past a hundred lines, changing a dev proxy or staging source-map flag can accidentally alter production output. The table below compares both approaches so you can pick the right threshold for your repo.

| Criterion | Single `defineConfig(({ command, mode }))` file | Modular split with `mergeConfig` (`base` / `dev` / `prod`) |
| :--- | :--- | :--- |
| **Initial setup** | Minimal (one file, no extra CLI flags) | Moderate (three files plus `--config` in scripts) |
| **Isolation between environments** | Low (nested ternaries make unintended edits easy) | High (dev and prod concerns live in separate files) |
| **Code review clarity** | Hard to scan once the file exceeds ~100 lines | File path immediately signals which environment changed |
| **Tool auto-discovery (Vitest, IDE)** | Automatically finds root `vite.config.ts` | Needs a root entry or explicit `--config` path |
| **Best fit** | Small configs (<50 lines) or apps differing only by `.env` | Growing apps with divergent proxy, chunk, and minifier rules |

---

## 2. Three-layer config architecture and how `mergeConfig` works

Splitting configuration into three focused modules gives each file one clear owner.

```mermaid
flowchart TD
    Base["vite.config.base.ts (shared)<br/>React plugin / tsconfigPaths / extensions"]
    Dev["vite.config.dev.ts (development)<br/>Local server / API proxy / inline sourcemap"]
    Prod["vite.config.prod.ts (production)<br/>Terser drop_console / manualChunks / hashed names"]
    Base -->|"mergeConfig()"| Dev
    Base -->|"mergeConfig()"| Prod
```

1. **`vite.config.base.ts`**: Holds framework plugins, path alias resolution, and file extension conventions shared across every command.
2. **`vite.config.dev.ts`**: Owns the local dev server port, host binding, API proxy rewrites, and dev-side build source maps.
3. **`vite.config.prod.ts`**: Owns the output directory, minifier policy, vendor chunk rules, and content-hashed filenames.

### Why `mergeConfig` beats `Object.assign` and object spread

Plain JavaScript `Object.assign` or `{ ...base, ...prod }` only copies top-level keys shallowly. If the production overlay defines `build` or `plugins`, a shallow spread wipes out the entire `build` object or shared `plugins` array from `base`.

Vite's **`mergeConfig`** helper performs a config-aware deep merge:

- **Arrays (such as `plugins`)**: Concatenates overlay plugins after the base plugins instead of replacing the array.
- **Nested objects (`server`, `build`, `resolve`)**: Recursively merges nested properties so base defaults survive unless explicitly overridden.
- **Aliases (`resolve.alias`)**: Normalizes object and array alias forms before merging them.

---

## 3. Implementing `base`, `dev`, and `prod` config modules

### Shared base: `vite.config.base.ts`

The base module registers React and loads TypeScript path aliases. For how `vite-tsconfig-paths` stays aligned with `tsconfig.json`, see [resolving TypeScript path aliases in Vite projects](/en/posts/vite-typescript-path-aliases/).

```typescript
// vite.config.base.ts
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import tsconfigPaths from 'vite-tsconfig-paths';

export default defineConfig({
  plugins: [
    react(),
    tsconfigPaths()
  ],
  resolve: {
    extensions: ['.mjs', '.js', '.ts', '.jsx', '.tsx', '.json']
  }
});
```

### Local development server: `vite.config.dev.ts`

The development overlay layers the local port, network host binding, and `/api` proxy rewrite onto the base. Its `build.sourcemap: 'inline'` applies when testing builds with the dev overlay; Vite's dev server transforms handle their own source maps.

```typescript
// vite.config.dev.ts
import { defineConfig, mergeConfig } from 'vite';
import baseConfig from './vite.config.base';

export default mergeConfig(
  baseConfig,
  defineConfig({
    server: {
      port: 3000,
      host: true,
      open: false,
      proxy: {
        '/api': {
          target: 'http://localhost:8080',
          changeOrigin: true,
          rewrite: (path) => path.replace(/^\/api/, '')
        }
      }
    },
    build: {
      sourcemap: 'inline'
    }
  })
);
```

### Production bundle: `vite.config.prod.ts`

The production overlay sets `outDir`, disables source maps, configures Terser to strip console and debugger statements (install `terser` as a dev dependency when selecting `minify: 'terser'`), and splits React and UI utilities into separate vendor chunks with content hashes.

```typescript
// vite.config.prod.ts
import { defineConfig, mergeConfig } from 'vite';
import baseConfig from './vite.config.base';

export default mergeConfig(
  baseConfig,
  defineConfig({
    build: {
      outDir: 'dist',
      sourcemap: false,
      minify: 'terser',
      terserOptions: {
        compress: {
          drop_console: true,
          drop_debugger: true
        }
      },
      // Prefer build.rolldownOptions on Vite 8 (object-form manualChunks is unsupported)
      rollupOptions: {
        output: {
          // Group third-party chunks for long-lived browser caching
          manualChunks(id) {
            if (!id.includes('node_modules')) return;
            if (id.includes('react') || id.includes('react-dom')) {
              return 'vendor-react';
            }
            if (
              id.includes('lucide-react') ||
              id.includes('clsx') ||
              id.includes('tailwind-merge')
            ) {
              return 'vendor-ui';
            }
          },
          chunkFileNames: 'assets/js/[name]-[hash].js',
          entryFileNames: 'assets/js/[name]-[hash].js',
          assetFileNames: 'assets/[ext]/[name]-[hash].[ext]'
        }
      }
    }
  })
);
```

A vendor chunk only helps browser caching when its URL and content hash remain stable across app deployments. Because chunk boundaries can shift module graphs and hashes, inspect the generated output after editing `manualChunks` instead of assuming unrelated edits keep every vendor URL intact.

---

## 4. Wiring `package.json` scripts and verifying builds

Pass `--config` in `package.json` scripts to bind each command to its overlay. Both build commands below run `tsc --noEmit` first and share the production overlay while `--mode` picks staging or production `.env` files—see [configuring Vite environment variables and modes](/en/posts/vite-env-and-mode-configuration/) for the dotenv precedence rules.

```json
// package.json
{
  "scripts": {
    "dev": "vite --config vite.config.dev.ts",
    "build:staging": "tsc --noEmit && vite build --config vite.config.prod.ts --mode staging",
    "build:prod": "tsc --noEmit && vite build --config vite.config.prod.ts --mode production",
    "preview": "vite preview"
  }
}
```

If staging needs `sourcemap: 'hidden'` while production disables source maps, add a small `vite.config.staging.ts` overlay or wrap `vite.config.prod.ts` in `defineConfig(({ mode }) => ...)` solely for that option.

### Verifying the development server

Run `pnpm run dev` and confirm the server binds the expected port and proxies `/api` requests to the local backend with the rewritten path.

![Vite development console showing the merged config and local proxy](/assets/images/2026-08-12/vite-config-splitting-dev-build-console.png)
_Figure 1. The development overlay merges with the shared base and binds the backend proxy._

### Verifying the production build

Run `pnpm run build:prod` and inspect `dist/assets/js/` to confirm `vendor-react` and `vendor-ui` are emitted as separate chunks. On Vite 8, prefer `build.rolldownOptions`; the function form of `manualChunks` shown here remains compatible across Rollup and Rolldown, though exact output options depend on your installed version.

![Production output showing separately emitted React and UI vendor chunks](/assets/images/2026-08-12/vite-config-splitting-prod-build-console.png)
_Figure 2. The production build emits independent `vendor-react` and `vendor-ui` chunks alongside the app bundle._

---

## 5. Operational pitfalls and when not to split Vite configs

> **Warning — Function configs and duplicate plugins in `mergeConfig`**: `mergeConfig(defaults, overrides)` only merges **plain config objects**, not callback functions returned by `defineConfig(({ mode }) => ({ ... }))`. Passing a function directly throws at runtime. If an overlay needs `mode` or `loadEnv`, evaluate the callbacks inside an outer `defineConfig((env) => mergeConfig(baseConfig, prodOverrides(env)))`. Also avoid registering the same plugin in both `base` and `dev`/`prod`: because `mergeConfig` concatenates arrays, duplicate entries run twice.
{: .prompt-warning }

### Watch for tools expecting a root `vite.config.ts`

If you delete `vite.config.ts` completely and keep only `vite.config.dev.ts` and `vite.config.prod.ts`, tools that auto-discover the default filename—such as `vite preview`, Vitest, Storybook, or editor plugins—may run without your aliases or React plugin. When those tools live in the repo, keep a thin root `vite.config.ts` that delegates by `command`, or pass the config file explicitly in each tool's configuration.

### When not to split `vite.config.ts`

Splitting config files reduces cognitive load in complex apps, not in every repo:

- **Small configs under ~50 lines**: If your project only registers two plugins and a single proxy rule, spreading those settings across three files adds indirection without solving a real problem.
- **Environments that differ only by `.env` values**: When dev, staging, and production share identical chunking, minification, and plugins, stick to one `vite.config.ts` and separate values through `.env.[mode]` files.
- **Meta-frameworks wrapping Vite**: If a framework owns the top-level config file and exposes a nested `vite` hook, extract plain helper functions inside that framework config instead of maintaining separate `--config` entrypoints.

---

## 6. Summary and checklist

Splitting a growing Vite config into `base`, `dev`, and `prod` modules with `mergeConfig` keeps environment-specific build policies isolated and easy to review. Whenever you edit the shared base, verify both the dev proxy and the production chunk output locally so array ordering or inherited nested keys never surprise CI.

Before adopting a split Vite config, check these four items:

- [ ] Does every `mergeConfig` call receive plain objects (evaluating any `({ mode }) => ...` callbacks first)?
- [ ] Have you confirmed no plugin is registered in both `vite.config.base.ts` and an environment overlay?
- [ ] Do `vite preview`, Vitest, and IDE tools either have a thin root `vite.config.ts` entrypoint or an explicit `--config` path?
- [ ] After editing `base`, have you verified both `pnpm dev` (proxy routing) and `pnpm build:prod` (vendor chunks and source-map policy)?

{% linkpreview "https://vite.dev/config/" %}
