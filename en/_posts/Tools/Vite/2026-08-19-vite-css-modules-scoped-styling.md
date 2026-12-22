---
title: "Scoping component CSS with Vite and PostCSS"
description: "See how Vite rewrites CSS Module class names, configure readable development names and PostCSS transforms, and check the compiled CSS."
date: 2026-08-19 12:00:00 +0900
tags: [vite, css, frontend]
alt_url: /posts/vite-css-modules-scoped-styling/
mermaid: true
---

> Two components can each define a `.container` class without leaking styles into each other. Vite turns local CSS Module selectors into unique hashed names at build time with zero runtime JavaScript cost, while PostCSS handles vendor prefixes and modern CSS syntax for your target browsers. This guide compares CSS Modules against Tailwind CSS and runtime CSS-in-JS, configures dev/prod class naming and PostCSS in `vite.config.ts`, and highlights the scoping pitfalls to watch in production.

> The example uses Vite's PostCSS-based CSS pipeline, React, TypeScript, Autoprefixer, and PostCSS Preset Env.
{: .prompt-info }

---

## 1. Comparing CSS Modules, Tailwind CSS, and CSS-in-JS

As a component-based frontend grows, isolating styles per component stops being optional. Naming conventions like BEM help keep global selectors organized, but they rely entirely on human discipline across every pull request.

Runtime CSS-in-JS libraries (such as Styled-components or Emotion) solve scoping and dynamic prop styling, at the cost of runtime work:

- Client-side CPU overhead to serialize rules and inject `<style>` tags during rendering
- Extra constraints around React 18+ Server Components (RSC) and SSR hydration
- Larger JavaScript bundles carrying the styling runtime

**CSS Modules** takes a **zero-runtime** path. You write standard CSS in a `*.module.css` file, and Vite rewrites local class names into unique hashes at build time while extracting plain static CSS chunks.

| Criterion | CSS Modules (built into Vite) | Tailwind CSS (utility-first) | Runtime CSS-in-JS (Styled-components, etc.) |
| :--- | :--- | :--- | :--- |
| **Runtime JS overhead** | None (static CSS chunks) | None (build-time utility generation) | Present (runtime serialization and injection) |
| **Style isolation** | File-scoped hashed class names | Atomic utility classes | Dynamically generated hashed classes |
| **RSC / SSR compatibility** | High (standard CSS links) | High (standard CSS links) | Extra setup and client boundaries required |
| **Dynamic styling** | CSS variables (`--var`) + conditional classes | Conditional utility classes | Strong for complex JS-driven style logic |
| **Best fit** | Teams wanting plain CSS with strict scoping | Design-token systems built for rapid UI assembly | Highly dynamic runtime style computation |

If your team prefers a utility-first workflow on Vite, see [integrating Tailwind CSS v4 with Vite](/en/posts/vite-tailwind-css-v4-integration/).

---

## 2. How Vite transforms CSS Modules and PostCSS

Vite's built-in `vite:css` and `vite:css-post` plugins recognize `.module.css`, `.module.scss`, and `.module.less` files automatically (once the relevant preprocessor is installed) and pass them through the PostCSS-based module pipeline.

```mermaid
flowchart TD
    A["Button.module.css (.container)"] --> B["Vite CSS pipeline (PostCSS)"]
    B --> C["Generate hashed class name (Button_container__a8B3c)"]
    C --> D["Export JS class map (export default)"]
    C --> E["Emit static CSS chunk (dist/assets/index-[hash].css)"]
    D --> F["Apply in component (className=styles.container)"]
```

The transformation happens in four steps:

1. **Detection**: Vite identifies files matching the `*.module.*` convention.
2. **Scoped hashing**: Local selectors are rewritten according to your `generateScopedName` template.
3. **JS map export**: Vite emits an ES module mapping each original class name to its hashed output.
4. **CSS extraction**: Production builds collect the transformed CSS rules into hashed static CSS chunks.

Even if two files declare `.container`, their generated hashes never collide, and moving a component to another directory keeps the imported map aligned with the emitted stylesheet.

---

## 3. Configuring scoped names and PostCSS in `vite.config.ts`

### Customizing `generateScopedName` and PostCSS plugins

In development, readable names (`Button_container__a8B3c`) make DevTools inspection straightforward. In production, shorter hashed names (`_a8B3c9d1`) trim CSS payload size. Keeping `scopeBehaviour: 'local'` ensures every selector inside a `*.module.css` file is scoped by default unless you explicitly opt a selector out with `:global(...)`.

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import autoprefixer from 'autoprefixer';
import postcssPresetEnv from 'postcss-preset-env';

export default defineConfig(({ mode }) => {
  const isDev = mode === 'development';

  return {
    css: {
      modules: {
        // Template for the scoped class name
        // Development: file name, local class, and a short hash
        // Production: underscore plus an eight-character hash
        generateScopedName: isDev
          ? '[name]_[local]__[hash:base64:5]'
          : '_[hash:base64:8]',

        // Expose kebab-case classes as camelCase properties
        // .button-container -> styles.buttonContainer
        localsConvention: 'camelCaseOnly',

        // Scope mode (default: local)
        scopeBehaviour: 'local'
      },
      postcss: {
        plugins: [
          // 1. Add vendor prefixes for the supported browsers
          autoprefixer(),
          // 2. Transform selected newer CSS syntax for older browsers
          postcssPresetEnv({
            stage: 2,
            features: {
              'nesting-rules': true
            }
          })
        ]
      }
    }
  };
});
```

### Declaring browser targets in `.browserslistrc`

Keep a `.browserslistrc` file at the project root so Autoprefixer and PostCSS Preset Env share one reviewable target list.

```text
# .browserslistrc
> 0.5%
last 2 versions
Firefox ESR
not dead
```

If you later switch Vite's CSS engine to Lightning CSS (`css.transformer: 'lightningcss'`), check which `css.modules` and PostCSS options carry over before reusing this block as-is.

---

## 4. Writing scoped styles, `:global` rules, and TypeScript types

### Local rules and explicit `:global` boundaries

Use `:global(...)` inside a local selector when a component needs to style a class owned by a third-party library or a global icon convention.

```css
/* src/components/Button.module.css */
.container {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  padding: 0.625rem 1.25rem;
  border-radius: 0.5rem;
  font-weight: 600;
  cursor: pointer;
  user-select: none;
  transition: all 0.2s ease-in-out;
}

.primary {
  background-color: #89b4fa;
  color: #1e1e2e;
}

/* Match a global icon or a third-party selector */
.container :global(.custom-icon) {
  margin-right: 0.5rem;
  fill: currentColor;
}
```

### Consuming the class map in React

With `localsConvention: 'camelCaseOnly'`, kebab-case selectors in CSS map to camelCase properties on the imported `styles` object.

```tsx
// src/components/Button.tsx
import React from 'react';
import styles from './Button.module.css';

interface ButtonProps {
  variant?: 'primary' | 'secondary';
  children: React.ReactNode;
  onClick?: () => void;
}

export function Button({ variant = 'primary', children, onClick }: ButtonProps) {
  return (
    <button
      type="button"
      className={`${styles.container} ${styles[variant]}`}
      onClick={onClick}
    >
      {children}
    </button>
  );
}
```

### TypeScript ambient declarations

Add a module declaration in `src/vite-env.d.ts` so TypeScript recognizes `.module.css` imports cleanly.

```typescript
// src/vite-env.d.ts
/// <reference types="vite/client" />

declare module '*.module.css' {
  const classes: { readonly [key: string]: string };
  export default classes;
}
```

Because the index signature `{ readonly [key: string]: string }` accepts any string key, TypeScript won't catch a misspelled class name on its own. For strict class-name autocomplete and compile-time checks on larger codebases, pair this with `vite-plugin-sass-dts` or `typescript-plugin-css-modules`.

---

## 5. Build verification, production pitfalls, and when not to use CSS Modules

### Checking scoped class names in production builds

Run `pnpm vite build` and verify that the emitted CSS chunk contains the expected scoped selectors matching your runtime class attributes.

![Vite terminal output showing generated CSS Modules selectors and chunks](/assets/images/2026-08-19/vite-css-modules-build-output.png)
_Figure 1. The build output shows scoped class names and the emitted static CSS chunk._

In the sample build, `dist/assets/index-E3x1o9k.css` emits `Button_container__a8B3c` and `Button_primary__f9D2z`, ensuring identical `.container` rules in other components stay isolated. Before rolling out a new naming template, render two separate components that both declare `.container` and confirm each receives a distinct hash suffix in the built stylesheet and live DOM.

### Checking PostCSS vendor prefixes

Inspect compiled rules that rely on browser-target prefixing to confirm PostCSS processed them as expected.

![Terminal output showing PostCSS vendor prefix and modern CSS transforms](/assets/images/2026-08-19/vite-postcss-autoprefixer-build.png)
_Figure 2. The PostCSS pipeline injects target-dependent vendor prefixes into the output CSS._

In the `.modern-grid` rule, `user-select` and `backdrop-filter` receive `-webkit-` and `-moz-` prefixes driven by `.browserslistrc`.

> **Warning — `undefined` class names, top-level `:global` leaks, and duplicate Autoprefixer runs**:
> 1. If `ButtonProps` allows `variant="secondary"` but `.secondary` isn't defined in `Button.module.css`, `styles[variant]` evaluates to `undefined` and renders a literal `"undefined"` class in the DOM. Likewise, `localsConvention: 'camelCaseOnly'` drops original kebab-case keys, so legacy bracket lookups fail silently.
> 2. Writing a bare top-level `:global(.custom-icon)` without scoping it under a local ancestor (`.container :global(.custom-icon)`) leaks that rule across the entire application.
> 3. `postcss-preset-env` already bundles Autoprefixer internally—check its `autoprefixer` option when registering standalone `autoprefixer()` alongside it so prefixing doesn't run twice.
{: .prompt-warning }

### When not to use CSS Modules

CSS Modules is lightweight and predictable, yet it isn't always the best fit:

- **Teams standardized on Tailwind CSS**: Mixing utility classes with parallel `.module.css` files forces developers to jump between files and creates avoidable specificity fights.
- **Deeply dynamic, state-computed stylesheets**: Simple theme tokens belong in CSS custom properties (`--btn-bg`), but if complex layout or color math must be computed dynamically from arbitrary runtime props, CSS Modules can feel rigid.
- **Minimal static sites**: Small landing pages or documentation sites with a handful of components often need nothing more than plain CSS organized with `@layer` cascade layers.

---

## 6. Summary and checklist

Pairing Vite's built-in CSS Modules with PostCSS gives you build-time style isolation, zero runtime JavaScript overhead, and automated browser prefixing in one pipeline. Splitting dev/prod naming templates, scoping `:global` exceptions tightly, and keeping `.browserslistrc` in version control prevent most stylesheet regressions before release.

Before adopting this setup in production, verify these four items:

- [ ] Does `generateScopedName` produce readable names in development and compact hashes in production, matching the DOM classes at runtime?
- [ ] Under `localsConvention: 'camelCaseOnly'`, have you guarded dynamic lookups like `styles[variant]` so missing classes never render `"undefined"`?
- [ ] Is every `:global(...)` selector nested under a local component class rather than leaking globally at the top level?
- [ ] Is `.browserslistrc` tracked in Git, and have you verified `postcss-preset-env` and `autoprefixer` aren't running duplicate prefix passes?

{% linkpreview "https://vite.dev/config/shared-options.html#css-modules" %}
