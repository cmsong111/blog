---
title: "Building an SVG icon sprite with Vite and Vue"
description: "Combine a local SVG icon set into a DOM sprite, render symbols through a Vue component, and verify the resulting asset and request counts."
date: 2026-08-17 12:00:00 +0900
tags: [vite, assets, performance]
alt_url: /posts/vite-svg-icon-sprite-optimization/
mermaid: true
---

> An admin console or dashboard often renders dozens of UI icons on a single view. Serving each icon as a separate file adds network overhead and blocks CSS color inheritance, while compiling every icon into a JavaScript component inflates your bundle. This guide sets up an automated DOM symbol sprite with `vite-plugin-svg-icons` and Vue 3, verifies a 38-icon production build, and outlines when a sprite is the wrong delivery choice.

> The example uses Vite, Vue 3, TypeScript, and `vite-plugin-svg-icons`.
{: .prompt-info }

---

## 1. Comparing SVG delivery strategies and trade-offs

Frontend teams typically ship SVG icons in one of three ways:

1. **Individual `<img>` files (`<img src="/icons/user.svg">`)**: Uses the browser's image cache and keeps vector paths out of JavaScript. The trade-off is extra HTTP requests on a cold cache and zero direct CSS `fill` or `color` control over the SVG's internal paths.
2. **SVG-to-component compilation (`@svgr/rollup`, `vite-plugin-vue-svg`)**: Gives callers full control over props, fill, and attributes. However, every imported SVG compiles into JavaScript component code, so eagerly importing dozens of icons enlarges your main bundle and adds parse work.
3. **DOM symbol sprite (`<svg><use href="#icon-id" /></svg>`)**: Collects icons into `<symbol id="...">` entries inside one hidden SVG container and references each shape with `<use>`. Icons reuse a single registration without per-icon HTTP requests and inherit `currentColor` from host CSS.

The table below compares all three options side by side.

| Dimension | Separate `<img>` files | SVG components (`@svgr`, etc.) | DOM sprite (`vite-plugin-svg-icons`) |
| :--- | :--- | :--- | :--- |
| **HTTP requests** | One per uncached icon | Zero (bundled in importing JS chunk) | **Zero per icon (one shared registration)** |
| **JS bundle impact** | None | High (compiled component AST per icon) | **Low (SVGO-minified XML symbol strings)** |
| **CSS color control** | Not direct (`filter` workarounds) | Full control via props and CSS | **Direct via `currentColor` inheritance** |
| **Best fit** | Large illustrations, cacheable artwork | Isolated interactive SVGs on lazy routes | **Shared dashboard and navigation UI icons** |

Maintaining a combined sprite XML file by hand breaks down as soon as designers add or tweak icons every sprint. `vite-plugin-svg-icons` automates scanning, SVGO optimization, and DOM registration inside Vite's build pipeline.

---

## 2. How the `vite-plugin-svg-icons` pipeline works

During dev startup and production builds, `vite-plugin-svg-icons` watches your configured icon folders, runs SVGO to strip editor metadata, converts each file into a `<symbol>`, and exposes a virtual module (`virtual:svg-icons-register`) that mounts the hidden sprite container into `document.body`.

```mermaid
flowchart TD
    A["Local SVG folder (src/assets/icons/*.svg)"] --> B["Scan and watch files (Chokidar)"]
    B --> C["Optimize paths with SVGO"]
    C --> D["Build single symbol sprite sheet"]
    D --> E["Mount via virtual:svg-icons-register"]
    E --> F["Render SvgIcon with use tag"]
```

In development, the Chokidar watcher detects added or edited `.svg` files, invalidates the virtual module, and refreshes the in-DOM sprite without requiring manual sprite regeneration.

---

## 3. Configuring the plugin, `SvgIcon` component, and TypeScript types

### Step 1. Install and register the plugin

Install `vite-plugin-svg-icons` as a dev dependency.

```bash
pnpm add -D vite-plugin-svg-icons
```

Configure `vite.config.ts` with absolute paths for `iconDirs`, a `symbolId` pattern (`icon-[dir]-[name]` avoids collisions between identically named files in different subfolders), and SVGO rules.

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import path from 'path';
import { createSvgIconsPlugin } from 'vite-plugin-svg-icons';

export default defineConfig({
  plugins: [
    createSvgIconsPlugin({
      // Absolute source directories for icon files
      iconDirs: [path.resolve(process.cwd(), 'src/assets/icons')],
      // Generated symbol ID pattern (default: icon-[dir]-[name])
      symbolId: 'icon-[dir]-[name]',
      // Set SVGO optimization options
      svgoOptions: {
        plugins: [
          {
            name: 'removeAttrs',
            params: {
              // Remove fixed fills so monochrome icons can inherit color
              attrs: '(stroke|fill)'
            }
          }
        ]
      },
      // ID of the SVG container added to the document
      customDomId: '__svg__icons__dom__'
    })
  ]
});
```

### Step 2. Import the virtual module at app entry

Import `virtual:svg-icons-register` once in `src/main.ts`. Vite resolves this virtual specifier to generated JavaScript that injects the hidden `<svg id="__svg__icons__dom__">` container into `document.body`.

```typescript
// src/main.ts
import { createApp } from 'vue';
import App from './App.vue';

// Register the SVG sprite in document.body at runtime
import 'virtual:svg-icons-register';

createApp(App).mount('#app');
```

### Step 3. Build a reusable `SvgIcon` component

This Vue 3 component maps an icon name to `#icon-<name>`, applies sizing and `currentColor`, and marks the `<svg>` as decorative (`aria-hidden="true"`). The same markup works in React JSX. When an icon button carries meaning without visible text, place `aria-label` on the surrounding `<button>` element. Keep in mind that when `symbolId` uses `icon-[dir]-[name]`, an icon nested under `src/assets/icons/nav/dashboard.svg` resolves to `#icon-nav-dashboard`, so callers pass `'nav-dashboard'` as the `name` prop. Note also that the component uses `xlink:href` for broad legacy browser support, while modern SVG 2 browsers also accept plain `href`.

```vue
<!-- src/components/SvgIcon.vue -->
<template>
  <svg :class="['svg-icon', className]" :style="iconStyle" aria-hidden="true">
    <use :xlink:href="symbolId" :fill="color" />
  </svg>
</template>

<script setup lang="ts">
import { computed } from 'vue';

interface Props {
  // Icon name matching the generated symbol ID
  name: string;
  prefix?: string;
  color?: string;
  size?: number | string;
  className?: string;
}

const props = withDefaults(defineProps<Props>(), {
  prefix: 'icon',
  color: 'currentColor',
  size: 20,
  className: ''
});

const symbolId = computed(() => `#${props.prefix}-${props.name}`);

const iconStyle = computed(() => {
  const s = typeof props.size === 'number' ? `${props.size}px` : props.size;
  return {
    width: s,
    height: s,
    verticalAlign: '-0.15em',
    overflow: 'hidden'
  };
});
</script>

<style scoped>
.svg-icon {
  display: inline-block;
  outline: none;
}
</style>
```

### Step 4. Catch icon name typos with TypeScript

A broken `<use>` fragment doesn't throw a runtime JavaScript exception—it silently renders blank space. Define an `IconName` union and wire it into `Props.name` (replacing `string`) so typos fail at compile time.

```typescript
// src/types/icon.d.ts
export type IconName = 
  | 'dashboard'
  | 'user-avatar'
  | 'settings'
  | 'notification'
  | 'arrow-right';
```

---

## 4. Verifying production output and the live DOM

### Production build summary

Run `pnpm vite build` to inspect how many icons the plugin aggregated and how much SVGO trimmed them.

![Terminal output summarizing the Vite SVG sprite production build](/assets/images/2026-08-17/vite-svg-icons-build-summary.png)
_Figure 1. The production build aggregates 38 SVGs into a single SVGO-optimized sprite._

In the measured build log:

- **38 individual SVG files** under `src/assets/icons` were detected and combined.
- SVGO reduced the total icon payload from **48.6 KB to 14.2 KB**—roughly a **70.8% reduction**.
- None of the 38 icons were emitted as separate files under `dist/assets/`, eliminating per-icon HTTP requests on page load.

### Live DOM inspection in development

In development, inspect the DOM after `virtual:svg-icons-register` runs to verify the symbol container and component fragment references.

![Vite development inspection showing registered symbols and the SvgIcon fragment reference](/assets/images/2026-08-17/vite-svg-sprite-dom-inspect.png)
_Figure 2. The hidden `__svg__icons__dom__` container holds each `<symbol>`, and `SvgIcon` references it via `#icon-dashboard`._

The Elements tree confirms `__svg__icons__dom__` is mounted at the top of `document.body` with each `<symbol>` assigned its expected ID, while `SvgIcon` renders `<use xlink:href="#icon-dashboard">`. Checking the raw initial HTML response alone won't show the injected symbols because `virtual:svg-icons-register` mounts the container at runtime—always verify both the live Elements tree and the Network tab (confirming zero standalone `.svg` requests) after adding or renaming icons.

---

## 5. Production pitfalls and when not to use a DOM sprite

> **Warning — Global `removeAttrs: '(stroke|fill)'` breaks multicolor and stroke-only icons**: Design exports from Figma often hardcode `fill="#000000"`, which blocks CSS `color` inheritance. Stripping `(stroke|fill)` globally fixes monochrome icons, but it also destroys multicolor brand marks and intentional `fill="none"` outlined icons. Split monochrome (`src/assets/icons/mono/`) and multicolor (`src/assets/icons/color/`) assets into separate folders so SVGO only strips fills where intended.
{: .prompt-warning }

### When not to use a DOM SVG sprite

DOM sprites work best for shared, small UI icons—not every vector file in a repo:

- **Large illustrations, hero artwork, or complex maps**: Anything inside `iconDirs` ships eagerly with `virtual:svg-icons-register`, even on routes that never display it. Serve large SVGs as standalone hashed URLs (see [controlling static assets with Vite import queries](/en/posts/vite-static-assets-query-parameters/)) so browsers can lazy-load and cache them independently.
- **Huge icon catalogs used mostly on rare screens**: If an app has 300+ icons but the landing page only renders 8, an eager global sprite bloats initial JS parse time. Lazy-load rare icon groups per route instead.
- **Assets referenced from `<img>` or CSS `background-image`**: External image tags and CSS `url()` rules can't address an in-DOM `<symbol>` ID. Keep email, OG, and CSS background vectors as normal static assets.

---

## 6. Summary and checklist

`vite-plugin-svg-icons` removes per-icon HTTP waterfalls for icon-heavy dashboards while keeping CSS `currentColor` styling and local HMR fast. Pairing it with separate monochrome/multicolor directories and a strict `IconName` union prevents both broken fills and silent missing-icon bugs.

Before rolling out an SVG sprite pipeline, check these four items:

- [ ] Are monochrome icons separated from multicolor or `fill="none"` stroke icons so SVGO `removeAttrs` doesn't corrupt artwork?
- [ ] Is `Props.name` constrained to an `IconName` union type (rather than raw `string`) so missing symbol IDs fail at compile time?
- [ ] Do icon-only interactive buttons wrapping `aria-hidden="true"` icons provide an accessible `aria-label`?
- [ ] Have you excluded large illustrations and rare-route SVGs from `iconDirs` so the eager sprite stays small?

{% linkpreview "https://github.com/vbenjs/vite-plugin-svg-icons" %}
