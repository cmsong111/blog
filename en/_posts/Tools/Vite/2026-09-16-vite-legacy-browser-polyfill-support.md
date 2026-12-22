---
title: "Serving legacy JavaScript separately with Vite"
description: "Configure Vite's legacy plugin for older browsers and WebViews, then validate the modern ES module and SystemJS assets in the built HTML."
date: 2026-09-16 12:00:00 +0900
tags: [vite, vite-plugin, frontend, build-tools]
alt_url: /posts/vite-legacy-browser-polyfill-support/
mermaid: true
---

> Older Android WebViews and managed enterprise browsers often need syntax downleveling and `core-js` polyfills that modern browsers don't need. Instead of shipping a heavier ES5 bundle to everyone, I use `@vitejs/plugin-legacy` to emit separate modern ES module and legacy SystemJS assets so only older clients pay the extra download and parse cost.

---

## 1. Comparing modern-only builds and differential serving

Vite's default production target (`build.target: 'modules'`) assumes browsers that support native ES modules, dynamic `import()`, and `import.meta`—roughly Chrome 87+, Firefox 78+, Safari 14+, and Edge 88+. That default keeps bundles small and fast, but it breaks on older POS terminals, locked-down corporate desktops, and legacy mobile WebViews.

Before reaching for a plugin, compare what changes between Vite's default modern-only build and differential serving with `@vitejs/plugin-legacy`:

| Dimension | Modern ESM only (`build.target: 'modules'`) | Differential serving (`@vitejs/plugin-legacy`) |
| :--- | :--- | :--- |
| **Browser coverage** | Native ESM + dynamic `import` browsers | Adds Browserslist-selected older browsers and WebViews |
| **Emitted bundles** | Single set of modern ESM chunks | Modern ESM chunks + legacy SystemJS chunks + `core-js` polyfills |
| **Build time & artifacts** | Single Rollup pass, smallest output | Two build passes + Terser minification (**roughly 2x build time and bundle count**) |
| **Modern browser payload** | Minimal; no legacy polyfill bytes | Same modern JS bundle, plus small inline feature-detection scripts |
| **CSP impact** | Straightforward external script rules | Injects inline `<script>` blocks that require CSP hash or nonce handling |

Syntax transforms and API polyfills solve two separate failures. Lowering syntax lets an older JavaScript parser read the file, but it doesn't add missing runtime APIs such as `Promise.prototype.finally` or `Object.fromEntries`. Adding polyfills supplies missing APIs, but an older engine still throws a syntax error if it hits unsupported grammar. Differential serving keeps both additions out of the modern bundle by emitting two distinct entry paths.

### When not to use `@vitejs/plugin-legacy`

Because `@vitejs/plugin-legacy` effectively doubles the Rollup output pass and adds Terser minification for legacy chunks, it introduces measurable CI and maintenance costs. Skip it in three cases:

- **Your real traffic doesn't include legacy browsers**: If you control the runtime floor—such as an internal dashboard, an Electron shell, or a recent mobile WebView on Chrome 87+ / Safari 14+—the legacy pass doubles build time and artifact size for zero users.
- **You only need slightly older syntax, not SystemJS or polyfills**: When every supported browser already handles native ES modules and only trips over newer syntax (for example ES2022 class fields), adjusting `build.target` alone is faster and simpler than running a dual-bundle pipeline.
- **Your deployment enforces a strict CSP without inline script automation**: The plugin injects inline scripts into `index.html` for feature detection and legacy bootstrapping. If your hosting layer blocks `'unsafe-inline'` and doesn't automatically compute script hashes or inject nonces, the generated HTML will fail at runtime.

---

## 2. How the HTML selects a bundle

At runtime, the browser receives one `index.html` document and decides which asset path to execute based on its native module and feature support.

```mermaid
sequenceDiagram
    autonumber
    participant B as Browser
    participant H as Built HTML
    participant M as Modern ESM entry
    participant L as Legacy assets
    B->>H: Request page
    H-->>B: Return script entries
    alt Modern path supported
        B->>M: Load native module
    else Legacy path required
        B->>L: Load polyfills and then the SystemJS entry
    end
```

The built HTML pairs `<script type="module">` for modern browsers with `<script nomodule>` for legacy browsers, but it doesn't rely on the `nomodule` attribute alone. Some intermediate browsers recognize `type="module"` yet lack newer module features such as dynamic `import()` or `import.meta`. To handle that middle tier safely, `@vitejs/plugin-legacy` inserts a short inline feature-detection snippet that falls back to the SystemJS legacy entry whenever the modern check fails.

---

## 3. Configuring targets, polyfills, and minification

Install `@vitejs/plugin-legacy` alongside `terser`. Even though Vite uses esbuild by default for modern minification, the legacy plugin relies on Terser to minify legacy chunks.

```bash
# Install the build dependencies
pnpm add -D @vitejs/plugin-legacy
pnpm add -D terser # Install Terser for legacy chunk minification
```

Next, register the plugin in `vite.config.ts` with a concrete Browserslist query and explicit polyfill choices driven by your compatibility tests.

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import legacy from '@vitejs/plugin-legacy';

export default defineConfig({
  plugins: [
    react(),
    legacy({
      // 1. Supported browser targets in Browserslist syntax
      targets: ['defaults', 'not IE 11', 'chrome >= 64', 'ios >= 12'],

      // 2. Explicit polyfills for the legacy bundle
      polyfills: [
        'es.promise.finally',
        'es.array.flat-map',
        'es.object.from-entries',
      ],

      // 3. Add modern polyfills only when required
      modernPolyfills: false,

      // 4. Emit modern chunks alongside legacy output
      renderModernChunks: true,
    }),
  ],
  build: {
    // Example modern build target. Check the installed plugin's target handling.
    target: 'es2020',
  },
});
```

Keep four configuration details in mind when adapting this snippet:

- `targets`: Tighten the Browserslist query to the actual devices in your analytics or enterprise contract. Widening the floor unnecessarily inflates both the `core-js` polyfill chunk and Babel's syntax helpers.
- `polyfills`: Listing only the specific `core-js` modules your app uses keeps the legacy polyfill bundle predictable. If you omit this list, the plugin detects polyfills automatically from your source code, which is convenient but should still be audited in the build output.
- `modernPolyfills: false`: Leaving modern polyfills off keeps the modern bundle lean, provided your modern browser floor already implements every API your code calls.
- `renderModernChunks: true`: Emits both modern and legacy outputs. Setting it to `false` disables differential serving and forces every user onto the legacy bundle, which defeats the main performance goal.

---

## 4. Handling early Safari module quirks and strict CSP

Safari 10.1 is a well-known historical edge case: it supports `<script type="module">` but ignores the `nomodule` attribute, causing it to download and execute **both** the modern and legacy bundles at once. `@vitejs/plugin-legacy` automatically injects a small inline workaround into `index.html` to intercept `beforeload` and block duplicate legacy fetches on affected browsers.

```html
<script nomodule>
  !function(){
    var e=document,t=e.createElement("script");
    if(!("noModule"in t)&&"onbeforeload"in t){
      var n=!1;
      e.addEventListener("beforeload",function(e){
        if(e.target===t)n=!0;else if(!e.target.hasAttribute("nomodule")||!n)return;
        e.preventDefault()
      },!0);
      t.type="module";t.src=".";e.head.appendChild(t);t.remove()
    }
  }();
</script>
```

You don't need to maintain this snippet by hand—let the installed plugin version emit its own compatibility script. However, the presence of injected inline scripts introduces production edge cases that often surface only after staging deployment.

> **Production pitfalls (CSP, Terser, and modern polyfill gaps)**:
> 1. **Strict CSP blocks inline bootstrap scripts**: `@vitejs/plugin-legacy` writes inline `<script>` tags into `dist/index.html` for feature detection, Safari 10 handling, and SystemJS startup. If your production headers forbid `'unsafe-inline'`, extract and allowlist their SHA-256 hashes or attach a per-request nonce—otherwise both modern detection and legacy fallback silently fail.
> 2. **Missing `terser` fails the production build**: Legacy chunk minification requires `terser` in `devDependencies`; omitting it passes `vite dev` cleanly and fails only when CI runs `vite build`.
> 3. **Silent runtime errors with `modernPolyfills: false`**: A browser that supports ESM (for example Safari 14) still lacks newer APIs like `Array.prototype.at` or `structuredClone`. If your app calls those APIs, either switch `modernPolyfills` to `true` (or an explicit list) or avoid the APIs on the modern path.
{: .prompt-warning }

---

## 5. Inspecting a production build and generated HTML

Run `pnpm build` and confirm that Vite emits separate modern, legacy, and polyfill chunks in two distinct passes.

![Separate modern, legacy, and polyfill outputs during the Vite build](/assets/images/2026-09-16/vite-legacy-build-output-terminal.png)
_Figure 1. The production build emits distinct modern, legacy, and `core-js` polyfill bundles._

In this recorded build output, the bundle sizes break down cleanly across the two paths:

- **Modern entry (`index-modern-B2c.js`)**: 124.50 kB (gzip: 38.10 kB)
- **Legacy entry (`index-legacy-D9a.js`)**: 168.40 kB (gzip: 49.30 kB)
- **Legacy polyfills (`polyfills-legacy-A8f.js`)**: 68.20 kB (gzip: 22.40 kB)

Modern browsers download only the 124.50 kB ESM bundle. Only older browsers that miss the module check fetch the 168.40 kB legacy entry and the 68.20 kB polyfill chunk.

Next, inspect `dist/index.html` directly to verify how the module and legacy script tags are placed.

![The module and nomodule scripts in the emitted HTML](/assets/images/2026-09-16/vite-legacy-html-script-tags-curl.png)
_Figure 2. The emitted `dist/index.html` separating the `<script type="module">` entry from the `<script nomodule>` legacy loader._

- In `<head>`: `<script type="module" crossorigin src="/assets/index-modern-B2c.js"></script>`
- At the end of `<body>`: `<script nomodule ... src="/assets/polyfills-legacy-A8f.js"></script>` followed by the SystemJS loader for `<script nomodule ... src="/assets/index-legacy-D9a.js">`

Test the built output under the exact `base` path and Content Security Policy used in production. Use a fresh browser profile with an empty cache on one current browser and one real legacy target (or managed WebView). A warm cache can hide accidental double downloads, and DevTools emulation alone won't catch missing WebView APIs.

---

## 6. Pre-deployment checklist and summary

Differential serving with `@vitejs/plugin-legacy` protects modern users from ES5 and polyfill bloat while keeping older devices functional. Because it doubles the build output and adds inline scripts to `index.html`, verify these four points before shipping:

- [ ] Narrow `targets` in `vite.config.ts` to the real Browserslist floor your product must support, and confirm `build.target` alone isn't sufficient.
- [ ] Verify `terser` is declared in `devDependencies` and that the doubled build duration fits within your CI budget.
- [ ] Serve `dist/index.html` behind your production `Content-Security-Policy` and `base` path to confirm no inline detection or SystemJS scripts are blocked.
- [ ] Test with a clean cache in both a current browser and a real legacy browser or WebView, confirming only one bundle path downloads and polyfilled APIs work.

{% linkpreview "https://github.com/vitejs/vite/tree/main/packages/plugin-legacy" %}

{% linkpreview "https://vite.dev/guide/build.html" %}
