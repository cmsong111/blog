---
title: "How Vite library mode bundles and publishes npm packages"
description: "How Vite 8 and Rolldown handle build.lib entries, external peer dependencies, CSS extraction, .d.ts generation, package.json exports, and tarball checks."
date: 2026-10-02 12:00:00 +0900
tags: [vite, typescript, build-tools, css]
alt_url: /posts/vite-library-mode-package-publishing/
mermaid: true
---

> An application build starts from `index.html`, inlines `node_modules`, and emits hashed chunks for a browser. A shared npm package needs the opposite contract: strict entry export preservation, externalized peer dependencies, predictable CSS paths, matching `.d.ts` declarations, and clean `package.json` `exports`. This note walks through how Vite 8 (`v8.4.3`, `rolldown@~1.4.0`) implements `build.lib` in source and how to design a reliable React and TypeScript publishing pipeline around it.

> All internal behavior references in this post come directly from `vitejs/vite` `v8.4.3` (`rolldown@~1.4.0`), specifically `packages/vite/src/node/build.ts` and `packages/vite/src/node/plugins/css.ts`. Vite 8 replaces `build.rollupOptions` with `build.rolldownOptions`, though legacy configs still map through `setupRollupOptionCompat`.
{: .prompt-info }

## 1. Where application and library bundling diverge

A standard frontend application build targets one runtime: the browser loading `index.html`. Vite collects JavaScript, CSS, fonts, and images from that HTML entry, splits dynamic `import()` boundaries into hashed chunks (`assets/[name]-[hash].js`), and bundles every dependency from `node_modules` directly into the output. Because the HTML document points to those generated URLs, the bundler doesn't need to keep unused exports alive on the entry module, and splitting CSS per async chunk improves initial paint performance.

Publishing a shared design system or utility package to npm flips every one of those assumptions. The consumer of a library build isn't a browser directly—it's another application's bundler, Node.js resolver, and TypeScript compiler. When a downstream app writes `import { Button } from '@namju/design-system'`, four contracts have to hold at the same time.

First, the build must start from one or more module entries like `src/index.ts` instead of `index.html`, and the bundler must preserve every public export signature rather than folding or eliminating exports it sees as unused. Second, if downstream teams still run CommonJS (`require`) alongside modern ESM (`import`) consumers, the output needs consistent format extensions that match `package.json`. Third, shared runtime dependencies such as `react` and `react-dom` must stay external. If your library bundles its own copy of React, the consuming app ends up running two React instances, which triggers invalid hook call errors and breaks shared React contexts. Fourth, consumers need `.d.ts` declarations that match the emitted JavaScript paths and a stable CSS path they can import without guessing hashed filenames.

Turning on `build.lib` in Vite doesn't just swap the input file. It flips a coordinated set of bundler defaults designed specifically for package distribution.

```mermaid
flowchart TD
    Entry["Entry resolution (build.lib.entry)"] --> Pres["Strict exports (preserveEntrySignatures: strict)"]
    Pres --> Ext["External filter (rolldownOptions.external)"]
    Ext --> Out["Format outputs (ES / CJS / UMD + CSS)"]
    Out --> Dts["Types and exports map (.d.ts + package.json)"]
```

In Vite 8's source code, enabling `build.lib` automatically changes four defaults under the hood. `resolveBuildEnvironmentOptions` flips `cssCodeSplit` to `false` so styles merge into a single stylesheet instead of scattering across chunks. `resolveRolldownOptions` sets `preserveEntrySignatures` to `'strict'` so Rolldown keeps every named export intact. For ES library builds minified by Oxc, Vite disables whitespace compression (`codegen: false`) and retains `/*#__PURE__*/` annotation comments so consumer bundlers can still tree-shake unused components downstream. Finally, `assetFileNames` drops content hashes (`[name].[ext]`), giving you deterministic paths to expose in `package.json`.

## 2. How Vite 8 resolves entries, formats, and filenames

When you declare `build.lib` in `vite.config.ts`, Vite 8 routes your config through `resolveRolldownOptions` and `resolveBuildOutputs` in `packages/vite/src/node/build.ts` to construct Rolldown's input map and output array. Knowing the exact branching rules in that file saves a lot of guesswork when you add secondary entry points or debug mismatched file extensions.

Start with entry resolution (`build.ts` L611–627). `build.lib.entry` accepts a single string path, an array of paths, or an object map (`Record<string, string>`). If you omit `build.lib.entry`, Vite falls back to the top-level `input` option; if both are missing, it throws immediately. Next, `resolveBuildOutputs` (`build.ts` L1060–1114) picks default output formats based on how many entries you declared:

- **Single entry**: omitting `build.lib.formats` defaults to `['es', 'umd']`.
- **Multiple entries**: when `Object.values(libOptions.entry).length > 1`, the default switches to `['es', 'cjs']`.
- **UMD and IIFE guardrails**: combining multiple entries with `'umd'` or `'iife'` throws `Multiple entry points are not supported when output formats include "umd" or "iife".`. Even with a single entry, omitting `build.lib.name` (the global variable name) fails at the same check.
- **Output array precedence**: if you pass an array directly to `build.rolldownOptions.output`, Vite logs a warning that `build.lib.formats` is ignored and requires an explicit `name` on any `umd` or `iife` output object in that array.

Extension selection (`resolveOutputJsExtension`, `build.ts` L1016–1025) reads the nearest `package.json` `"type"` field. If your `exports` map doesn't match this table, your package will build cleanly and fail when someone imports it.

| `package.json` `"type"` | `format: 'es'` extension | `format: 'cjs'` extension | `format: 'umd'` filename pattern |
| :--- | :--- | :--- | :--- |
| `"module"` | `.js` | `.cjs` | `${name}.umd.cjs` |
| Omitted or `"commonjs"` | `.mjs` | `.js` | `${name}.umd.js` |

`resolveLibFilename` (`build.ts` L1027–1058) checks `build.lib.fileName` in order: if it's a function `(format, entryName) => string`, Vite uses the return value directly; if it's a string, Vite uses that as the base name. Otherwise, single string entries use `package.json`'s unscoped `name`, while multi-entry builds use each entry's key (`entryName`).

Two more details in `resolveRolldownOptions` directly affect downstream consumers. First, lines 661–665 set `preserveEntrySignatures` to `'allow-extension'` for SSR, `'strict'` for library mode, and `false` for standard apps. `'strict'` guarantees that Rolldown won't strip or merge public exports. Second, lines 745–758 and 809–821 adjust Oxc minification specifically for ES library output: when `build.minify` is the default `'oxc'`, Vite passes `{ compress: true, mangle: true, codegen: false }` and keeps `comments.annotation: true`. Preserving whitespace and `/*#__PURE__*/` annotations prevents minification from breaking tree shaking when a downstream app bundles your library.

For a design system with multiple entry points (`index`, `button`, `modal`), declaring an object `entry` map and pinning `formats` to `['es', 'cjs']` keeps the output predictable:

```typescript
// vite.config.ts (Vite 8 + Rolldown)
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import dts from 'vite-plugin-dts';
import { resolve } from 'node:path';
import pkg from './package.json' with { type: 'json' };

const externalPackages = [
  ...Object.keys(pkg.peerDependencies ?? {}),
  ...Object.keys(pkg.dependencies ?? {}),
];

// Match bare specifiers and subpaths like 'react/jsx-runtime' or 'react-dom/client'
const externalMatchers = externalPackages.map(
  (name) => new RegExp(`^${name.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}(/.*)?$`),
);

export default defineConfig({
  plugins: [
    react(),
    dts({
      tsconfigPath: './tsconfig.build.json',
      outDir: 'dist',
      rollupTypes: false,
    }),
  ],
  build: {
    lib: {
      entry: {
        index: resolve(__dirname, 'src/index.ts'),
        button: resolve(__dirname, 'src/components/Button.tsx'),
        modal: resolve(__dirname, 'src/components/Modal.tsx'),
      },
      formats: ['es', 'cjs'],
      fileName: (format, entryName) =>
        `${entryName}.${format === 'es' ? 'js' : 'cjs'}`,
      cssFileName: 'style',
    },
    rolldownOptions: {
      external: externalMatchers,
    },
    sourcemap: true,
    emptyOutDir: true,
  },
});
```

Only add UMD (`formats: ['es', 'umd']`, `name`, and `rolldownOptions.output.globals`) when consumers actually load your package via a `<script>` tag or CDN global. If every consumer runs a bundler or Node.js, sticking to `['es', 'cjs']`—or ESM-only `['es']`—cuts your test matrix in half.

## 3. Blocking peer dependencies with build.rolldownOptions.external

The fastest way to break a React component library is accidentally bundling React into `dist/`. Declaring `"peerDependencies": { "react": "^18.0.0 || ^19.0.0" }` in `package.json` tells npm what the consumer must install, but neither Vite nor Rolldown reads `peerDependencies` to externalize modules automatically. Unless you pass those packages to `build.rolldownOptions.external`, Rolldown resolves `node_modules/react` and inlines it straight into your library bundle.

Even teams that remember `external: ['react', 'react-dom']` hit a subtle trap with the modern React JSX transform (`jsx: "react-jsx"`). Compiled components import `react/jsx-runtime`, not `react`. String entries in `external` match exact module IDs, so `react/jsx-runtime`, `react-dom/client`, and subpath imports like `lodash-es/debounce` slip past a plain string array and get bundled anyway. Generating regex matchers (`^${pkg}(/.*)?$`) directly from `package.json`'s `peerDependencies` and `dependencies` closes that leak for both root and subpath imports.

Vite 8 also guards against the opposite mistake: broken or misspelled imports that aren't installed and aren't marked external. In `build.ts`, `onRollupLog` (L1140–1152) intercepts Rolldown's `UNRESOLVED_IMPORT` diagnostic (excluding `?commonjs-external` helpers) and throws an error instructing you to add the module to `build.rolldownOptions.external` if externalization was intentional. That turns silent runtime import failures into immediate build failures.

Keep the public surface explicit as well. Re-export components, hooks, and types from a clean entry file so consumers don't reach into internal directories.

```typescript
// src/components/Button.tsx
import type { ButtonHTMLAttributes, FC } from 'react';
import './Button.css';

export interface ButtonProps extends ButtonHTMLAttributes<HTMLButtonElement> {
  variant?: 'primary' | 'secondary' | 'danger';
  size?: 'sm' | 'md' | 'lg';
}

export const Button: FC<ButtonProps> = ({
  variant = 'primary',
  size = 'md',
  children,
  className = '',
  ...props
}) => {
  return (
    <button
      className={`nds-button nds-button--${variant} nds-button--${size} ${className}`.trim()}
      {...props}
    >
      {children}
    </button>
  );
};
```

```typescript
// src/index.ts
export { Button } from './components/Button';
export type { ButtonProps } from './components/Button';

export { Modal } from './components/Modal';
export type { ModalProps } from './components/Modal';

export { useModal } from './hooks/useModal';
```

Running `pnpm build` executes Rolldown to emit the JavaScript formats and extracted CSS, followed by declaration generation into `dist/`.

![Vite library build outputs for JavaScript, CSS, and declarations](/assets/images/2026-10-02/vite-library-mode-build-output.png)
_Figure 1. Reference single-entry build output showing ESM/UMD bundles, CSS, and emitted declaration files in dist._

After building, inspect the top of `dist/index.js` directly. You should see bare imports such as `import { jsx } from "react/jsx-runtime"` and a bundle size measured in a few kilobytes. If a single button component produces a 40+ KB file, a peer dependency or subpath runtime leaked into the bundle.

## 4. Choosing a .d.ts generation strategy and when to skip build.lib

Vite and Rolldown strip TypeScript syntax through Oxc, which is fast, but they don't run the TypeScript type checker or emit `.d.ts` files. You have to pair the JS build with a declaration strategy. In practice, three options cover almost every team's needs.

| Strategy | How it works | Strengths | Trade-offs | Best fit |
| :--- | :--- | :--- | :--- | :--- |
| **`tsc --emitDeclarationOnly`** | Runs the official TypeScript compiler after `vite build` | Exact TypeScript compatibility, supports project references, no Vite plugin lag | Two-step build script (`vite build && tsc`); doesn't roll declarations into one file | Monorepo packages and teams that prioritize strict type accuracy |
| **`vite-plugin-dts`** | Invokes the TS Compiler API (and optional API Extractor) in `closeBundle` | Single `vite build` command; supports `rollupTypes: true` for bundled `.d.ts` | Can lag behind Vite major upgrades; `rollupTypes: true` often chokes on complex generics or module augmentation | Single-entry public npm packages wanting one-command builds |
| **`tsdown` (Rolldown + `isolatedDeclarations`)** | Drives Rolldown and Oxc declaration emit without Vite | Very fast builds; handles dual `.d.ts` and `.d.cts` cleanly out of the box | No Vite asset pipeline for CSS Modules, SVGs, or Vue/Svelte SFCs | Pure TypeScript utilities, API SDKs, and Node.js CLIs |

When you choose `tsc --emitDeclarationOnly`, isolate build settings in `tsconfig.build.json` so test files and Storybook stories stay out of `dist/`:

```json
// tsconfig.build.json
{
  "extends": "./tsconfig.json",
  "compilerOptions": {
    "noEmit": false,
    "declaration": true,
    "emitDeclarationOnly": true,
    "declarationMap": true,
    "outDir": "./dist",
    "rootDir": "./src"
  },
  "include": ["src"],
  "exclude": ["src/**/*.test.ts", "src/**/*.test.tsx", "src/**/*.stories.tsx"]
}
```

Enabling `declarationMap: true` lets consumers in a monorepo jump straight to `.tsx` source files with Go to Definition. Just remember that if you publish to npm without including `src/` in `files`, declaration maps point to missing files—either turn `declarationMap` off for public releases or ship `src/` intentionally.

It's equally important to know **when not to use Vite `build.lib`**. Vite shines when your library ships UI components that rely on JSX, CSS Modules, PostCSS, SVGs, or framework plugins. If you're building a pure TypeScript utility library, a backend SDK, or a Node.js CLI with no CSS or browser assets, Vite adds browser-oriented defaults (`platform: 'browser'`, asset plugins) that you end up fighting or disabling. For pure TypeScript packages, running `tsc` directly or using a dedicated library bundler like `tsdown` keeps the configuration smaller and avoids dual-format `.d.ts`/`.d.cts` headaches. Similarly, if you use `vite-plugin-dts` with multiple entries, leave `rollupTypes: false` or switch to `tsc --emitDeclarationOnly`; `rollupTypes: true` delegates to `@microsoft/api-extractor`, which frequently breaks on declaration merging and re-exported types.

## 5. CSS extraction defaults and stylesheet distribution

CSS behaves differently in library mode than in application builds. In `packages/vite/src/node/build.ts` (L458), Vite initializes `cssCodeSplit` to `!raw.lib`. Because `cssCodeSplit` defaults to `false`, every stylesheet imported anywhere in your component tree merges into a single CSS bundle.

How Vite names that CSS file changed after Vite 5. In `packages/vite/src/node/plugins/css.ts`, `resolveLibCssFilename` (L3841–3861) resolves the filename in three steps:

1. If `build.lib.cssFileName` is a string, emit `${cssFileName}.css`.
2. Else if `build.lib.fileName` is a string, emit `${fileName}.css` (skipped when `fileName` is a function).
3. Otherwise, derive `${pkgName}.css` from the nearest `package.json` `name` (with any `@scope/` prefix removed).

Older tutorials still assume Vite always emits `dist/style.css`. In Vite 6 through Vite 8, omitting `cssFileName` while using a function `fileName` produces `dist/design-system.css` instead of `dist/style.css`. Setting `cssFileName: 'style'` explicitly decouples the stylesheet path from your package name and keeps `package.json` `exports` stable.

You have three practical ways to distribute component CSS:

| CSS distribution pattern | Configuration | Pros | Cons and operational risks |
| :--- | :--- | :--- | :--- |
| **Single extracted stylesheet (recommended)** | Default (`cssCodeSplit: false`) + `cssFileName: 'style'` | One explicit import at app root; works cleanly with SSR, caching, and strict CSP | Consumers load the full library stylesheet even when using one component |
| **Per-entry split CSS** | Set `build.cssCodeSplit: true` | Consumers only load CSS for the subpaths they import (`button`, `modal`) | Requires documenting per-entry CSS imports or maintaining bundler integration |
| **Runtime JS `<style>` injection** | Add `vite-plugin-css-injected-by-js` | Zero extra CSS import line for client-only consumers | Causes unstyled flashes (FOUC) on SSR initial render; blocked by strict `style-src 'self'` CSP headers |

For most React component libraries, a single extracted stylesheet is the safest default. Consumers import it once at the application boundary so their framework can optimize and preload it normally:

```typescript
// Consuming application entry (src/main.tsx)
import '@namju/design-system/style.css';
import { Button } from '@namju/design-system';
```

If your design system grows to hundreds of kilobytes of CSS and needs per-component loading, enable `build.cssCodeSplit: true` and expose explicit CSS subpaths (`"./button.css": "./dist/button.css"`) in `exports`. Note one guardrail from `build.ts` L639–651: when `cssCodeSplit` is `false`, passing a `.css` file directly inside `rolldownOptions.input` throws an error. If you need standalone CSS entry points, either turn `cssCodeSplit: true` on or run a separate CSS build step.

## 6. Designing package.json exports and tree-shaking metadata

A clean `dist/` directory still fails in consumer apps if `package.json` misdeclares entry conditions, omits CSS from `sideEffects`, or leaks internal files. Here is a production baseline for a multi-entry React library shipping both ESM and CJS:

```json
// package.json
{
  "name": "@namju/design-system",
  "version": "1.0.0",
  "description": "Shared React design system components",
  "type": "module",
  "main": "./dist/index.cjs",
  "module": "./dist/index.js",
  "types": "./dist/index.d.ts",
  "exports": {
    ".": {
      "import": {
        "types": "./dist/index.d.ts",
        "default": "./dist/index.js"
      },
      "require": {
        "types": "./dist/index.d.cts",
        "default": "./dist/index.cjs"
      }
    },
    "./button": {
      "import": {
        "types": "./dist/components/Button.d.ts",
        "default": "./dist/button.js"
      },
      "require": {
        "types": "./dist/components/Button.d.cts",
        "default": "./dist/button.cjs"
      }
    },
    "./style.css": "./dist/style.css"
  },
  "files": [
    "dist",
    "README.md",
    "LICENSE"
  ],
  "sideEffects": [
    "**/*.css"
  ],
  "peerDependencies": {
    "react": "^18.0.0 || ^19.0.0",
    "react-dom": "^18.0.0 || ^19.0.0"
  },
  "scripts": {
    "build": "vite build",
    "prepublishOnly": "pnpm build && npx publint"
  }
}
```

Four rules in this manifest prevent the most common consumer breakages.

First, **condition ordering and separate types for dual packages**. Node.js and TypeScript (`node16`, `nodenext`, `bundler`) evaluate `exports` keys top to bottom, so `"types"` must come before `"default"`, `"import"`, or `"require"`. When `"type": "module"` is set and you ship both ESM and CJS, pointing both branches to a single `.d.ts` file makes TypeScript under `node16` complain that the CJS entry is masquerading as ESM. Nesting `"types"` inside `"import"` (`.d.ts`) and `"require"` (`.d.cts`) resolves both module systems cleanly. If you drop CommonJS and ship ESM only, you can remove the `"require"` blocks entirely.

Second, **encapsulation via `exports`**. Once `exports` exists in `package.json`, Node.js and modern bundlers reject any deep import not listed there with `ERR_PACKAGE_PATH_NOT_EXPORTED`. That protects internal files from accidental coupling, but it also means you must explicitly list `./style.css` (and `./package.json` if tooling reads it) or consumers won't be able to import them.

Third, **`sideEffects` and CSS retention**. Setting `"sideEffects": false` tells consumer bundlers they can drop any module whose exports aren't referenced. That sounds great for JavaScript tree shaking, except `import '@namju/design-system/style.css'` has no bindings—so bundlers can legally drop your entire stylesheet. Declaring `"sideEffects": ["**/*.css"]` preserves stylesheets while still letting bundlers eliminate unused components. To verify that unused components actually disappear from a consuming app's bundle, you can run the same inspection workflow from [auditing bundle size and tree shaking with Vite visualizers](/en/posts/vite-bundle-visualizer-tree-shaking-audit/).

Fourth, **allowlisting `files` and keeping legacy fallbacks**. Listing only `dist`, `README.md`, and `LICENSE` in `files` stops source files, tests, `.env` files, and build configs from leaking into the published tarball. Keep top-level `main`, `module`, and `types` fields alongside `exports` so older TypeScript projects (`moduleResolution: "node"`) and legacy tools still resolve the root entry.

## 7. Verifying the tarball before publishing to npm

A green `vite build` only proves your files compiled. It doesn't prove that `files` included every declaration, that `exports` points to real paths, or that TypeScript resolves your package under both ESM and CommonJS. Run three checks before every release.

First, inspect the tarball contents and run static package linters:

```bash
# 1. Preview exact tarball contents and size without writing a .tgz file
npm pack --dry-run

# 2. Validate package.json exports, formats, and declaration resolution
npx publint
npx @arethetypeswrong/cli --pack .
```

![npm pack dry-run output for the component package](/assets/images/2026-10-02/npm-pack-dry-run-tarball-verify.png)
_Figure 2. Reference npm pack --dry-run output listing the published dist entries, declarations, and tarball size._

`publint` checks that every path in `exports`, `main`, `module`, and `types` exists inside the tarball and matches your `"type"` field. `@arethetypeswrong/cli` (`attw --pack .`) goes a step further by simulating TypeScript module resolution across `node10`, `node16 (from CJS)`, `node16 (from ESM)`, and `bundler`, catching masquerading-as-ESM/CJS bugs before users hit them.

Second, avoid relying on `npm link` or `pnpm link --global` as your final release test. Symlinks point straight to your repository root, so missing `files` entries appear to work locally, and a lingering `node_modules/react` inside the linked library folder can trigger duplicate-React errors that don't reflect a real install. Inside a monorepo, use `workspace:*` dependencies as covered in [setting up a Vite monorepo with pnpm Workspaces](/en/posts/vite-pnpm-workspaces-monorepo-setup/). Before publishing externally, pack a real `.tgz` archive and install it into a clean consumer project:

```bash
# Pack the exact release archive and test it in a clean consumer app
npm pack
cd ../sandbox-consumer-app
pnpm add ../design-system/namju-design-system-1.0.0.tgz
pnpm exec tsc --noEmit && pnpm build
```

> **Release pitfall**: If `prepublishOnly` only runs `vite build` without `emptyOutDir: true`, type checks, and `publint`, stale files left in `dist/` from an earlier branch or broken `exports` mappings can ship straight to npm. Wire `emptyOutDir: true`, `publint`, and `attw` into your CI release job.
{: .prompt-warning }

Before tagging a release, run through this five-point check:

1. Confirm `dist/` JS files keep `react` and `react/jsx-runtime` as external imports rather than inlined code.
2. Verify `build.lib.cssFileName` matches the stylesheet path in `exports` and that `"sideEffects": ["**/*.css"]` is set.
3. Run `npx publint` and `npx @arethetypeswrong/cli --pack .` with zero errors or masquerading-format warnings.
4. Check `npm pack --dry-run` to ensure only `dist/`, `README.md`, and `LICENSE` enter the archive—no `src/` or test files.
5. Install the generated `.tgz` into a separate consumer app and verify `tsc --noEmit`, production build, and rendered styles.

### References

{% linkpreview "https://vite.dev/guide/build.html#library-mode" %}

{% linkpreview "https://nodejs.org/api/packages.html#conditional-exports" %}

{% linkpreview "https://publint.dev/" %}
