---
title: "Resolving TypeScript path aliases in Vite projects"
description: "Keep TypeScript and Vite path aliases aligned with resolve.alias or vite-tsconfig-paths, then verify module resolution and type safety in CI."
date: 2026-08-10 12:00:00 +0900
tags: [vite, typescript, configuration]
alt_url: /posts/vite-typescript-path-aliases/
mermaid: true
---

> Moving a deeply nested component often forces you to rewrite a chain of `../../../../` imports. Path aliases keep imports readable and refactor-friendly, but only if TypeScript and Vite resolve them to the exact same files. This guide compares manual `resolve.alias`, `vite-tsconfig-paths`, and Node.js subpath imports, and covers CI type checking, monorepo boundaries, and cases where aliases create more friction than value.

> The examples use Vite, TypeScript, and pnpm. The plugin setup uses `vite-tsconfig-paths`.
{: .prompt-info }

---

## 1. Why relative imports break and tools disagree

In a feature-oriented or layered frontend codebase, components several folders deep often import shared UI primitives, API clients, and helpers from the root of `src/`.

```typescript
// Relative imports break whenever the caller moves to another folder depth
import { UserCard } from '../../../../components/UserCard';
import { fetchUserProfile } from '../../../../services/userService';
import { formatDate } from '../../../../utils/formatDate';
```

Deep relative imports create two recurring costs:

- **Fragile refactors**: Moving a component up or down one directory changes the number of `../` segments and breaks every relative import inside it.
- **Higher reading overhead**: You have to mentally count parent folders from the current file just to tell where a dependency lives in the project tree.

Replacing those paths with `@components/UserCard` or `@/services/userService` decouples the import from the caller's folder depth. The catch is that **TypeScript (your IDE and `tsc`)** and **Vite (the dev server and Rollup/esbuild bundler)** read different configuration files.

```mermaid
flowchart TD
    TS["tsconfig.json (compilerOptions.paths)"] -->|"Resolves types"| IDE["VS Code types and autocomplete work"]
    Vite["vite.config.ts (resolve.alias missing)"] -->|"Module not found"| DevServer["Vite dev server and build fail"]
```

TypeScript's `compilerOptions.paths` only tells the type checker where to look for types. TypeScript doesn't rewrite those import specifiers for the runtime or bundler.

- **Configured only in `tsconfig.json`**: VS Code shows clean autocomplete and zero red squiggles, yet Vite fails immediately with `[plugin:vite:import-analysis] Failed to resolve import "@/components/Button"`.
- **Configured only in `vite.config.ts`**: Vite serves and builds the bundle, but the editor and `tsc` fail with `TS2307: Cannot find module`.

---

## 2. Comparing `resolve.alias`, `vite-tsconfig-paths`, and Node subpath imports

In a Vite + TypeScript codebase, you have three practical options for path aliases. The right pick depends on how many aliases you maintain, whether CSS files need them, and whether you publish packages.

| Option | Where mappings live | Extra plugin | CSS / SCSS `@import` support | Monorepo & library publishing | Best fit |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Vite `resolve.alias`** | Both `vite.config.ts` and `tsconfig.json` | None (built into Vite) | Works reliably | Manual sync per package | Small apps with 1–2 aliases or CSS alias needs |
| **`vite-tsconfig-paths`** | Single source in `tsconfig.json` | Yes (`vite-tsconfig-paths`) | Requires extra care or explicit alias | Configurable via `projects`; watch `.d.ts` emit | Medium-to-large TS apps with evolving aliases |
| **Node subpath imports (`#...`)** | Single source in `package.json` `"imports"` | None (Node, Vite, TS 5.4+ standard) | Varies by preprocessor | Clean per-package isolation | Shared Node/test/Vite setups preferring standards |

Node.js subpath imports (`"#components/*": "./src/components/*"` in `package.json`) require the `#` prefix, but Node, TypeScript (`moduleResolution: "bundler"` or `"nodenext"`), and Vite all understand them natively without extra plugins. If your team already standardizes on `@/` or `@components/` prefixes, you'll choose between manual `resolve.alias` and `vite-tsconfig-paths`.

---

## 3. Approach 1: Manual mapping with `resolve.alias`

The zero-dependency approach defines aliases directly under `resolve.alias` in `vite.config.ts` and mirrors them in `tsconfig.json`.

Because Node.js ESM configs don't provide CommonJS `__dirname`, use `fileURLToPath` with `new URL(..., import.meta.url)` to build OS-safe absolute paths.

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import { fileURLToPath, URL } from 'node:url';

export default defineConfig({
  plugins: [react()],
  resolve: {
    alias: {
      '@': fileURLToPath(new URL('./src', import.meta.url)),
      '@components': fileURLToPath(new URL('./src/components', import.meta.url)),
      '@services': fileURLToPath(new URL('./src/services', import.meta.url)),
      '@utils': fileURLToPath(new URL('./src/utils', import.meta.url))
    }
  }
});
```

Mirror the exact same prefixes in `tsconfig.json` so the type checker and IDE agree with Vite.

```json
// tsconfig.json
{
  "compilerOptions": {
    "baseUrl": ".",
    "paths": {
      "@/*": ["src/*"],
      "@components/*": ["src/components/*"],
      "@services/*": ["src/services/*"],
      "@utils/*": ["src/utils/*"]
    }
  }
}
```

I keep manual mappings when a repo only has `@/` or when a bundler alias intentionally points to a shim that TypeScript shouldn't see. Once a team adds feature-level aliases frequently, maintaining two lists side by side invites config drift.

---

## 4. Approach 2: Single source of truth with `vite-tsconfig-paths`

When you want `tsconfig.json` to be the single source of truth, `vite-tsconfig-paths` reads `baseUrl` and `paths` during Vite/Rollup's `resolveId` hook and maps imports automatically.

### Installing and registering the plugin

Install the plugin as a development dependency.

```bash
# bash
pnpm add -D vite-tsconfig-paths
```

Register it in `vite.config.ts`. If you split your Vite config across base, dev, and prod layers as described in [splitting Vite configuration by command and mode](/en/posts/vite-configuration-splitting-strategy/), put `tsconfigPaths()` in `vite.config.base.ts` so every command shares the same resolver rules.

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import tsconfigPaths from 'vite-tsconfig-paths';

export default defineConfig({
  plugins: [
    react(),
    // Resolve imports using paths from tsconfig.json
    tsconfigPaths()
  ]
});
```

Define `moduleResolution: "bundler"` and your `paths` table in the root `tsconfig.json`.

```json
// tsconfig.json
{
  "compilerOptions": {
    "target": "ES2022",
    "lib": ["DOM", "DOM.Iterable", "ES2022"],
    "module": "ESNext",
    "moduleResolution": "bundler",
    "baseUrl": ".",
    "paths": {
      "@/*": ["src/*"],
      "@components/*": ["src/components/*"],
      "@services/*": ["src/services/*"],
      "@utils/*": ["src/utils/*"]
    },
    "strict": true,
    "skipLibCheck": true
  },
  "include": ["src"]
}
```

### Verifying alias resolution in a production build

Run `pnpm build` to confirm Rollup resolves every aliased import cleanly without falling back to unresolved external modules.

![Vite production build showing successful TypeScript alias resolution](/assets/images/2026-08-10/vite-path-alias-build-success.png)
_Figure 1. The sample production build resolves all four `tsconfig.json` path patterns and finishes in 368 milliseconds._

The build log shows all four alias patterns picked up from `tsconfig.json` and bundled cleanly with zero missing-module errors.

---

## 5. CI type checking, monorepo pitfalls, and when not to use aliases

### Running `tsc --noEmit` alongside Vite

Vite uses esbuild to strip TypeScript syntax quickly without running full type checking. A green `vite build` proves Vite resolved and transformed the imports, not that your types are valid. Always gate CI and production builds with `tsc --noEmit`.

```json
// package.json
{
  "scripts": {
    "dev": "vite",
    "typecheck": "tsc --noEmit",
    "build": "tsc --noEmit && vite build"
  }
}
```

Run the type check locally to confirm every aliased import resolves cleanly under `tsc`.

![Terminal output confirming a clean tsc noEmit run](/assets/images/2026-08-10/vite-tsc-type-check-verification.png)
_Figure 2. `pnpm exec tsc --noEmit` resolves all aliased paths with zero errors._

When an alias fails in only one tool, run `tsc --noEmit --traceResolution` to see how TypeScript walked the filesystem, and use `--explainFiles` to verify why `@components/UserCard` or `@services/userService` entered the compilation graph. A typo in a prefix and a file sitting outside `include` often look identical in browser error messages.

### Scoping `projects` in a monorepo

In a pnpm workspace, Nx repo, or Turborepo with multiple `tsconfig.json` files, automatic config discovery can accidentally bind an importer to the wrong parent or sibling config. Pass the `projects` option explicitly to lock down which configs the plugin reads.

```typescript
// vite.config.ts (monorepo)
import { defineConfig } from 'vite';
import tsconfigPaths from 'vite-tsconfig-paths';

export default defineConfig({
  plugins: [
    tsconfigPaths({
      projects: ['./tsconfig.json', '../../packages/*/tsconfig.json']
    })
  ]
});
```

> **Warning — CSS imports and published `.d.ts` files**: `vite-tsconfig-paths` targets JS/TS module resolution, so CSS or SCSS `@import` statements using aliases may still fail unless you define an explicit Vite `resolve.alias` or use relative paths. Also, if you publish an npm library with `tsconfig.json` `@/` aliases, emitted `.d.ts` files keep the raw `@/` specifiers and break downstream consumers unless you rewrite or bundle declarations.
{: .prompt-warning }

### When not to use path aliases or `vite-tsconfig-paths`

Path aliases help inside applications, but they aren't the right default everywhere:

- **Published npm libraries**: If you ship a package built in Vite library mode, unrewritten `@/` aliases in `.d.ts` files break consumer type checking. Stick to relative imports, Node `#` subpath imports, or a verified declaration bundler.
- **Small single-app repos with one alias**: If you only ever need `@/` pointing to `src/`, three lines in `resolve.alias` avoid an extra third-party plugin to maintain across Vite major upgrades.
- **Cross-package imports in a monorepo**: Shared packages (such as `packages/ui`) should never rely on an app-specific `@/` alias. Always import across workspace boundaries through explicit package names (`@org/ui`) so dependency edges stay visible.

---

## 6. Summary and checklist

Reliable path aliases come down to keeping `tsc` and Vite on the same resolution rules. For growing TypeScript apps, declaring paths once in `tsconfig.json`, wiring `vite-tsconfig-paths`, and gating builds with `tsc --noEmit && vite build` prevents config drift without slowing down local development.

Before rolling out path aliases across a repo, verify these four items:

- [ ] Does your `build` script and CI pipeline run `tsc --noEmit` before `vite build` so type errors cannot ship silently?
- [ ] Have you tested any CSS or SCSS alias imports in a full production build, or kept them on `resolve.alias` / relative paths?
- [ ] In a monorepo, have you scoped `vite-tsconfig-paths` with `projects` and verified that shared packages never depend on app-local aliases?
- [ ] If the package publishes `.d.ts` files to npm, have you confirmed no unresolved `@/` aliases leak into the emitted declarations?

{% linkpreview "https://vite.dev/config/shared-options.html#resolve-alias" %}

{% linkpreview "https://github.com/aleclarson/vite-tsconfig-paths" %}
