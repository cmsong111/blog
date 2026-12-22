---
title: "Running TypeScript and ESLint checks alongside Vite"
description: "Run TypeScript and ESLint diagnostics in a background worker with vite-plugin-checker, compare against IDE and CI checks, and avoid duplicate build overhead."
date: 2026-09-02 12:00:00 +0900
tags: [vite, vite-plugin, dx, typescript]
alt_url: /posts/vite-plugin-checker-fast-feedback/
mermaid: true
---

> Vite can serve and even bundle code containing type errors because transpiling TypeScript and type-checking a project are separate jobs. I use `vite-plugin-checker` to surface TypeScript and ESLint errors in the background while developing, while keeping explicit CLI commands as the quality gate in CI.

---

## 1. Why Vite's TypeScript transform skips type checking

Running the official TypeScript compiler (`tsc`) as both transpiler and type checker couples syntax stripping with whole-project semantic analysis. On repositories with thousands of modules, that full semantic pass takes seconds and slows down every save.

To keep dev server reloads fast, Vite delegates per-file TypeScript transpilation to **esbuild**:

- **What esbuild does**: It strips TypeScript interfaces, generics, and type annotations from each file and emits plain JavaScript immediately.
- **What it skips**: It never checks types across files. Even an obvious prop mismatch compiles cleanly during `vite dev` and `vite build`.

```typescript
// src/components/UserProfile.tsx
interface UserProps {
  userId: string;
  userAge: number; // Expects a number
}

export function UserProfile(props: UserProps) {
  return <div>{props.userId} ({props.userAge})</div>;
}

// Incorrect use from another file
<UserProfile userId="namju" userAge="thirty-two" /> 
// -> Transpilation can emit this even with a type error.
```

The caller passes a string where `UserProfile` expects a number, yet Vite emits JavaScript and hands it to the browser without complaint. If you refactor a shared interface and don't happen to have every caller open in your editor, broken code can slip straight into a build unless a dedicated type checker runs.

---

## 2. How `vite-plugin-checker` isolates diagnostics and compares to alternatives

Running `tsc` synchronously on Vite's main thread would wipe out sub-second HMR. `vite-plugin-checker` avoids blocking module serving by spawning background Node worker threads that run `tsc --noEmit` and ESLint in parallel, then pushing diagnostics to both the terminal and the browser overlay.

```mermaid
flowchart TD
    A["Source file change"] --> B["Vite main thread (esbuild HMR)"]
    A -.-> C["Background worker (vite-plugin-checker)"]
    C --> D["Parallel tsc --noEmit & ESLint"]
    D -->|"On error"| E["Terminal log & browser overlay"]
    B --> F["@vite/client instant UI update"]
```

When diagnosing latency, this split helps pinpoint the bottleneck: if browser updates lag, inspect Vite's transform pipeline; if the UI updates instantly but errors appear seconds later, inspect the checker's project scope and TypeScript configuration.

Each checking approach fills a different role in a team workflow:

| Dimension | `vite-plugin-checker` | IDE language server (VS Code, etc.) | CI / CLI (`tsc --noEmit`) |
| :--- | :--- | :--- | :--- |
| **Execution trigger** | Continuous watch during `vite dev` | While editing open files in the IDE | On commit hook or CI pipeline run |
| **Project scope** | Full configured `tsconfig` graph | Mostly open files (editor-dependent) | Whole repository or workspace |
| **Feedback surface** | Terminal + browser overlay badge | Editor Problems panel and squiggles | CI job logs and merge protection |
| **Local resource cost** | Extra worker CPU and memory | Single IDE language server process | Zero overhead during local coding |
| **Primary role** | Live repo-wide regression feedback | Inline autocomplete and quick fixes | Authoritative merge and release gate |

### When not to use `vite-plugin-checker`

- **Memory-constrained laptops or very large monorepos**: Even though the worker doesn't block Vite's main thread directly, it still competes for CPU cores and RAM alongside your IDE's TypeScript server. On huge workspaces, running two full TypeScript language processes at once can trigger fan noise and sluggishness.
- **As a replacement for CI checks**: The plugin is a developer feedback loop, not a merge gate. Always run standalone `tsc --noEmit` and `eslint .` steps in CI so broken PRs fail deterministically.

---

## 3. Installing `vite-plugin-checker` and tuning the overlay

Install the plugin along with TypeScript and ESLint as development dependencies:

```bash
pnpm add -D vite-plugin-checker typescript eslint
```

### 3.1 Registering TypeScript and ESLint in `vite.config.ts`

Enable both checkers and tune the browser overlay so diagnostics stay visible without blocking the page you're inspecting:

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import checker from 'vite-plugin-checker';

export default defineConfig({
  plugins: [
    checker({
      // 1. Enable TypeScript checking
      typescript: true, // or { tsconfigPath: './tsconfig.app.json' }

      // 2. Enable ESLint flat configuration
      eslint: {
        useFlatConfig: true,
        lintCommand: 'eslint "./src/**/*.{ts,tsx}"'
      },

      // 3. Configure the browser overlay
      overlay: {
        initialIsOpen: false, // Keep the overlay collapsed on load
        position: 'tr',       // Show it in the top-right corner
        badge: true           // Show a compact error count
      },

      // 4. Control terminal output
      terminal: true,

      // 5. Framework option for Vue projects
      // vueTsc: true,
      
      // 6. Option when using Biome
      // biome: true
    })
  ]
});
```

### 3.2 Practical tuning choices

By default, a single type error opens a full-screen overlay that hides the UI while you're mid-refactor. Setting `initialIsOpen: false` with `badge: true` collapses it into a small corner counter you can click when you want full details, while the terminal still prints the file path and line number.

If your repository separates application code from tests (`*.spec.ts`) or Storybook stories, point `typescript` at `{ tsconfigPath: './tsconfig.app.json' }` so the worker only scans runtime source files. Keep `lintCommand` aligned with your `eslint.config.js` ignore rules so local feedback matches CI.

It also pays to check how `vite-plugin-checker` behaves with framework-specific compilers and alternative linters. In a Vue repository, standard `typescript: true` won't type-check `.vue` single-file component templates, so you need `vueTsc: true` instead. Likewise, teams migrating from ESLint to Biome can swap the `eslint` block for `biome: true` without changing the rest of the overlay or terminal setup. Whichever engine you enable, test that editing a file triggers an incremental re-check rather than a full cold scan on every save—especially if your `tsconfig.json` includes generated build folders or large declaration directories by mistake.

---

## 4. Separating development feedback from production CI gates

You can instruct `vite-plugin-checker` to fail `vite build` by setting `enableBuild: true`:

```typescript
// vite.config.ts
export default defineConfig({
  plugins: [
    checker({
      typescript: true,
      enableBuild: true // Run diagnostics during the production build
    })
  ]
});
```

For larger pipelines, I prefer keeping explicit scripts in `package.json` so type checking, linting, and bundling run as distinct CI jobs with independent caches and clear failure logs:

```json
// package.json
{
  "scripts": {
    "dev": "vite",
    "type-check": "tsc --noEmit",
    "lint": "eslint .",
    "build": "tsc --noEmit && vite build"
  }
}
```

> **Production pitfall**: Never turn on `enableBuild: true` at the same time your `package.json` build script runs `tsc --noEmit && vite build`. Doing both executes `tsc` twice inside CI, wasting runner minutes and risking out-of-memory failures on small containers. If CI already runs dedicated `type-check` and `lint` jobs, leave `enableBuild: false` and treat the plugin strictly as a local dev feedback tool.
{: .prompt-warning }

---

## 5. Verifying worker diagnostics and the production build

Before trusting a new checker configuration, introduce an intentional type error so you can tell a working checker apart from a silently misconfigured one.

### 5.1 Confirming background worker detection

In this run, the Vite dev server reported ready in **154 ms**, and the background worker independently reported `TS2322: Type 'string' is not assignable to type 'number'` on `UserProfile.tsx`.

![Terminal showing a TS2322 diagnostic reported by the checker worker](/assets/images/2026-09-02/vite-plugin-checker-terminal-error-output.png)
_Figure 1. The dev server starts in 154 ms while the background worker catches the `TS2322` prop mismatch._

### 5.2 Confirming a clean production build after the fix

After updating the caller to pass a number (`userAge={32}`), running `pnpm run build` passes both TypeScript and ESLint checks with zero errors and emits the production bundle.

When validating a CI pipeline, go one step further and confirm that the failing command actually returns a nonzero exit code. Some wrapper scripts pipe formatter output through a second command and accidentally mask the original exit status, allowing a red diagnostic log to pass as a green build. Verifying both the failure path and the clean build once up front prevents false confidence later.

![Vite build terminal with zero TypeScript and ESLint errors after correcting the prop](/assets/images/2026-09-02/vite-plugin-checker-build-pass-terminal.png)
_Figure 2. Fixing the prop type clears all TypeScript and ESLint diagnostics and completes the production build._

If the dev server feels sluggish on first load before any checker diagnostics even appear, inspect module pre-transformation separately in [tuning Vite's first page load with server.warmup](/en/posts/vite-server-warmup-initial-load-tuning/).

---

## 6. Summary and setup checklist

`vite-plugin-checker` bridges the gap between esbuild's fast HMR and whole-project type safety without turning `vite dev` into a sluggish compiler loop. Check these four items when wiring it into a repository:

- [ ] Scope `typescript` to an application-only config (such as `tsconfig.app.json`) so tests, stories, and generated files don't slow down the worker.
- [ ] Configure `overlay: { initialIsOpen: false, badge: true }` so errors stay visible without covering layouts mid-edit.
- [ ] Set `enableBuild: false` if your CI pipeline already runs `tsc --noEmit` and `eslint .`, avoiding duplicate checks on constrained runners.
- [ ] Verify both the local worker alert and a nonzero CI exit code once with an intentional type error (`TS2322`) before relying on the setup.

{% linkpreview "https://vite-plugin-checker.netlify.app/" %}

{% linkpreview "https://vite.dev/guide/features.html" %}
