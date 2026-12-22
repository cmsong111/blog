---
title: "Integrating Tailwind CSS v4 into a Vite project"
description: "Migrate a Vite project from Tailwind v3 PostCSS to the v4 Vite plugin, define theme tokens in CSS, weigh trade-offs, and compare build timing and CSS output."
date: 2026-08-21 12:00:00 +0900
tags: [vite, css, frontend, performance]
alt_url: /posts/vite-tailwind-css-v4-integration/
mermaid: true
---

> Moving Tailwind CSS from the v3 PostCSS pipeline to the v4 Vite plugin changed both my CSS entry point and the work Vite performs during a build. This guide walks through migrating to `@tailwindcss/vite`, compares the two architectures and their trade-offs, and reviews the build timing and CSS output measured on a sample project.

> The comparison and benchmarks below use a Tailwind v3 PostCSS setup alongside Tailwind v4 with `@tailwindcss/vite`.
{: .prompt-info }

---

## 1. Why Tailwind CSS v4 changes the Vite build pipeline

Tailwind CSS v3 sped up component styling, but its build pipeline carried structural overhead inside larger Vite applications. Understanding those limits explains why v4 changed both the compiler engine and the configuration model.

- **JavaScript runtime scanning and JIT generation**: In v3, Tailwind ran inside Node.js, scanning files with regular expressions and building large in-memory JavaScript structures to emit utility classes. As module counts grew, production builds and cold HMR cycles slowed down.
- **Manual `content` glob configuration**: Every project had to maintain `content: ['./src/**/*.{html,js,ts,jsx,tsx}']` inside `tailwind.config.js`. Whenever a team added a new workspace package or shared component folder and forgot to update the glob, the build succeeded silently while styles disappeared at runtime.
- **Multi-stage PostCSS chaining**: A standard v3 setup chained `tailwindcss`, `autoprefixer`, and `cssnano` inside PostCSS. Each stage parsed and walked the CSS AST again before producing the final bundle.

Tailwind CSS v4 addresses these bottlenecks by shifting the heavy work to native tooling and direct bundler integration:

1. **Oxide compiler engine**: The source scanner and core utility generator are rewritten in Rust to cut file scanning and rule generation time.
2. **Dedicated Vite plugin (`@tailwindcss/vite`)**: Instead of running through a PostCSS wrapper, Tailwind hooks directly into Vite's module graph and build lifecycle.
3. **Built-in Lightning CSS**: Vendor prefixing, modern CSS syntax lowering, and minification run in a single Rust pass without separate `autoprefixer` or `cssnano` packages.
4. **CSS-first configuration**: Theme tokens move out of `tailwind.config.js` into `@import "tailwindcss";` and `@theme` blocks inside your main stylesheet.

If you're still deciding between utility-first CSS and locally scoped stylesheets, see my earlier note on [CSS Modules scoped styling in Vite](/en/posts/vite-css-modules-scoped-styling/).

---

## 2. Comparing v3 PostCSS and v4 `@tailwindcss/vite`

In the v4 pipeline, source discovery, utility generation, and CSS optimization execute in one cohesive flow inside the Vite plugin.

```mermaid
flowchart TD
    A["Source files (.tsx / .vue)"] --> B["@tailwindcss/vite plugin"]
    B --> C["Oxide scanner (auto detection)"]
    C --> D["Utility rules & @theme generation"]
    D --> E["Lightning CSS transform & minify"]
    E --> F["Bundled CSS output"]
```

When diagnosing missing styles, I still separate source detection from CSS optimization. Oxide scans source files for class candidates first, and Lightning CSS transforms and minifies whatever Tailwind emits. If a class candidate isn't detected during scanning, the later CSS optimization pass can't bring it back.

The table below summarizes the practical differences between the two pipelines:

| Dimension | Tailwind CSS v3 (PostCSS) | Tailwind CSS v4 (`@tailwindcss/vite`) |
| :--- | :--- | :--- |
| **Scanner and engine** | JavaScript JIT running in Node.js | Rust-based Oxide scanner and engine |
| **Vite integration** | Configured via `postcss.config.js` | Registered directly in `vite.config.ts` |
| **Post-processing chain** | Separate `autoprefixer` and `cssnano` | Built-in Lightning CSS pass |
| **Theme configuration** | JavaScript/TypeScript object in `tailwind.config.js` | CSS-first `@theme` and `@utility` blocks |
| **Source detection** | Manual `content` globs | Automatic detection respecting `.gitignore`, plus `@source` |
| **Browser baseline** | Broader legacy browser coverage | Relies on modern CSS (`@layer`, `@property`, `color-mix()`) |

### When not to migrate yet

Upgrading immediately isn't the right call for every repository. Hold off or plan a staged migration if any of these conditions apply:

- **Strict legacy browser requirements**: Tailwind CSS v4 relies on modern CSS features such as Cascade Layers (`@layer`), `@property`, and `color-mix()`. If your product must support older corporate browsers or outdated mobile WebViews, test your target browser matrix carefully before switching.
- **Heavy reliance on v3 JavaScript plugins or presets**: If an internal design system depends on complex v3 JS plugin APIs or third-party component kits that haven't shipped v4 compatibility, estimate the refactoring cost before removing `tailwind.config.js`.
- **Mixed Sass or Less preprocessors**: Tailwind v4 expects to own the CSS pipeline directly. Repositories that mix Tailwind utilities with deep Sass mixins and partials usually benefit from cleaning up those preprocessor boundaries before migrating.

---

## 3. Setting up Tailwind CSS v4 in Vite

### 3.1 Install packages and register the Vite plugin

Install Tailwind CSS v4 and its official Vite plugin. If PostCSS was only in the repository for Tailwind and Autoprefixer, you can remove those packages once the new build is verified. Keep your PostCSS setup if other plugins still depend on it.

```bash
# Install Tailwind CSS v4 and its Vite plugin
pnpm add tailwindcss@^4.0.0 @tailwindcss/vite@^4.0.0
```

Register `tailwindcss()` in `vite.config.ts` alongside your framework plugin. If you're migrating from v3, remove the old Tailwind entry from `postcss.config.js` so Tailwind doesn't run twice.

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import tailwindcss from '@tailwindcss/vite';

export default defineConfig({
  plugins: [
    // Register the Tailwind CSS v4 integration
    tailwindcss()
  ]
});
```

### 3.2 Define the CSS entry point and theme tokens

Replace the three `@tailwind` directives (`base`, `components`, `utilities`) with a single `@import "tailwindcss";` statement. Declare project colors and font stacks inside `@theme`, and define reusable custom utilities with `@utility`.

```css
/* src/styles/app.css */
@import "tailwindcss";

/* Theme tokens declared in the v4 CSS entry */
@theme {
  --color-brand-primary: #89b4fa;
  --color-brand-surface: #1e1e2e;
  --color-brand-accent: #fab387;

  --font-sans: 'Pretendard', system-ui, -apple-system, sans-serif;
  --font-mono: 'Menlo', monospace;
}

/* Example custom utility */
@utility glass-panel {
  background-color: rgba(30, 30, 46, 0.8);
  backdrop-filter: blur(12px);
  border: 1px solid rgba(255, 255, 255, 0.1);
}
```

Import this stylesheet from your application entry if your framework doesn't load it automatically. Declaring `--color-brand-primary` inside `@theme` automatically makes utilities such as `text-brand-primary`, `bg-brand-primary`, and `border-brand-primary` available across components. After verifying the build, delete the unused `tailwind.config.js` and Tailwind-only `postcss.config.js` files.

> **Production pitfall**: Automatic source detection ignores paths listed in `.gitignore` as well as `node_modules`. If your app imports styled components from a monorepo workspace package or an external UI library, add an explicit `@source "../packages/ui/src";` directive in your CSS entry so Oxide scans those files. Also avoid constructing utility names via string concatenation (such as `` `bg-${color}-500` ``)—the static scanner can't extract partial strings, so always map to complete class names.
{: .prompt-warning }

---

## 4. Verifying migrated styles in a component

Before cleaning up old configuration files, render a representative component that exercises standard utilities, custom `@theme` tokens, and `@utility` rules together.

```tsx
// src/components/DashboardCard.tsx
import React from 'react';

export function DashboardCard() {
  return (
    <div className="glass-panel rounded-2xl p-6 shadow-xl transition hover:scale-[1.02]">
      <h3 className="font-sans text-xl font-bold text-brand-primary">
        System resource monitoring
      </h3>
      <p className="mt-2 text-sm text-gray-300">
        View current resource usage in one place.
      </p>
      <button className="mt-4 rounded-lg bg-brand-accent px-4 py-2 font-semibold text-gray-950 transition hover:brightness-110">
        View details
      </button>
    </div>
  );
}
```

A clean build only proves that Vite processed the files without syntax errors; it doesn't prove every class made it into the emitted CSS. When I check a migrated component, I verify three specific things in browser developer tools:

1. **Custom utility output**: Confirm that `glass-panel` applies `backdrop-filter: blur(12px)` and the expected translucent background in the Computed styles panel.
2. **Theme token resolution**: Check that `text-brand-primary` and `bg-brand-accent` resolve to `#89b4fa` and `#fab387` through the generated CSS custom properties.
3. **State variants and arbitrary values**: Trigger `hover:scale-[1.02]` and `hover:brightness-110` on a production preview build to make sure variant rules weren't dropped or overridden by cascade order changes.

Before deleting `tailwind.config.js`, audit any custom breakpoints, keyframes, font families, or plugins from v3 and confirm each one has an equivalent in your CSS entry.

---

## 5. Benchmarking build speed and inspecting debug logs

To see how the architecture change affects build time and output size, I compared the Tailwind v3 PostCSS pipeline against Tailwind v4 with `@tailwindcss/vite` on the same project.

### 5.1 Production build benchmark (`hyperfine`)

The sample benchmark ran `hyperfine` across 10 production builds on a project containing 24 modules and roughly 140 utility classes.

![Hyperfine results for Tailwind v3 PostCSS and Tailwind v4 Vite builds](/assets/images/2026-08-21/vite-tailwind-v4-build-benchmark.png)
_Figure 1. Ten production builds comparing the Tailwind v3 PostCSS setup and Tailwind v4 Vite plugin on the sample project._

- **v3 PostCSS build**: averaged **862.4 ms**
- **v4 Oxide build**: averaged **161.8 ms** (about **5.33x faster** in this test)
- **CSS bundle size**: dropped from **22.4 KB** to **13.9 KB** (about **37.9% smaller**) as Lightning CSS trimmed unused rules and custom properties.

Treat these figures as observations from this specific sample project and machine. Actual speedups depend on module count, remaining PostCSS plugins, and local CPU speed, so measure your own repository before and after switching.

### 5.2 Inspecting CSS transforms with `--debug vite:css`

Running `pnpm vite build --debug vite:css` exposes the internal scanning and Lightning CSS transformation steps during the build.

![Vite CSS debug output showing the Tailwind scanner and Lightning CSS transformation](/assets/images/2026-08-21/vite-tailwind-v4-lightningcss-transform.png)
_Figure 2. Debug log showing the Oxide scanner timing and Lightning CSS transformation output in the sample build._

Two details stand out in the log:

- The Oxide scanner finished traversing the module ASTs in **4.8 ms** and extracted **146** utility class candidates.
- Built-in Lightning CSS flattened nested CSS rules and pruned unused theme custom properties (retaining **48** definitions out of **1,420** candidates) in a single pass with no external PostCSS chain required.

---

## 6. Summary and migration checklist

Pairing Tailwind CSS v4 with `@tailwindcss/vite` removes the PostCSS wrapper overhead, brings theme tokens into standard CSS, and consolidates prefixing and minification into Lightning CSS. The main trade-offs are the newer browser baseline and the need to declare `@source` explicitly for files outside default scanning rules.

Run through this checklist before rolling out the migration:

- [ ] Confirm your target browser support matrix covers Tailwind CSS v4's modern CSS features (`@layer`, `@property`, `color-mix()`).
- [ ] Add explicit `@source` directives in your CSS entry for any monorepo workspace packages or external UI libraries ignored by `.gitignore` or `node_modules`.
- [ ] Verify whether `postcss.config.js` still hosts non-Tailwind plugins before removing PostCSS dependencies.
- [ ] Run `pnpm vite build --debug vite:css` and inspect the rendered app to verify `@theme` tokens, `@utility` rules, and hover/responsive variants in the production bundle.

{% linkpreview "https://tailwindcss.com/docs/installation/using-vite" %}

{% linkpreview "https://tailwindcss.com/docs/detecting-classes-in-source-files" %}
