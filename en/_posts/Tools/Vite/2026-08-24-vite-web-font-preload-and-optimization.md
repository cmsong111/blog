---
title: "Preloading self-hosted WOFF2 fonts in Vite"
description: "Self-host WOFF2 fonts in Vite, configure font-display: swap, inject hashed preload links at build time, and avoid bandwidth contention that hurts LCP."
date: 2026-08-24 12:00:00 +0900
tags: [vite, assets, performance]
alt_url: /posts/vite-web-font-preload-and-optimization/
mermaid: true
---

> A browser rarely fetches a web font right away because it only learns which faces are needed after downloading and parsing CSS. I moved WOFF2 fonts into the Vite build, added `font-display: swap`, and used a `transformIndexHtml` hook to preload the emitted hashed filenames—while keeping the preload list tight enough to avoid slowing down LCP.

---

## 1. Why external web fonts delay initial text rendering

Loading custom typography such as Pretendard, Inter, or Roboto through Google Fonts or another external CDN is quick to wire up, but it adds predictable bottlenecks to the critical rendering path.

1. **Extra cross-origin connection overhead**:
   - A typical external font setup splits delivery across two separate origins—one for the stylesheet (`fonts.googleapis.com`) and another for the binary font files (`fonts.gstatic.com`). Each origin requires its own DNS lookup, TCP handshake, and TLS negotiation before bytes start moving.
2. **Late resource discovery**:
   - Receiving the HTML document isn't enough for the browser to request a font. The browser downloads the stylesheet, parses CSSOM, combines DOM and CSSOM into the render tree, and only starts fetching the font binary once it confirms that visible text actually uses that `@font-face`.
3. **Invisible text and layout shifts**:
   - **FOIT (Flash of Invisible Text)**: The browser hides text while waiting for the font file, leaving blank regions on screen.
   - **FOUT (Flash of Unstyled Text)**: The browser paints fallback system text first and swaps in the custom font later. If the fallback and custom font have different character metrics, line wraps shift and increase Cumulative Layout Shift (CLS).

Self-hosting the font files on your application's own origin eliminates the extra third-party handshakes and puts font versions and cache headers directly under your deployment pipeline.

---

## 2. How font preloading changes the browser waterfall and its trade-offs

Adding `<link rel="preload">` to the HTML `<head>` moves font discovery out of CSS and into the initial document parse. The browser can download the stylesheet and the critical WOFF2 files in parallel so the font is already in memory when the render tree is ready.

```mermaid
sequenceDiagram
    autonumber
    actor B as Browser
    participant H as index.html
    participant C as index.css
    participant F as WOFF2 font
    Note over B, F: Default loading (late discovery after CSS)
    B->>H: Request and parse HTML
    B->>C: Download and parse CSS
    B->>F: Request font after render tree check
    F-->>B: Finish download and paint text
    Note over B, F: Vite preload pipeline (early parallel fetch)
    B->>H: Parse HTML with preload links
    par Parallel fetch
        B->>C: Download CSS
        B->>F: Fetch critical font immediately
    end
    Note over B: Font is ready when the render tree completes
```

### When not to preload fonts

Preloading is a high-priority override on the browser's network scheduler, not a free win. Overusing `<link rel="preload">` frequently makes Largest Contentful Paint (LCP) worse instead of better:

- **Preloading every weight and style**: If you preload ten weights (Thin through Black, plus italics), those binary font downloads compete directly with critical CSS, your hero image, and the main JavaScript bundle on slow connections. The browser finishes downloading fonts you don't need yet while delaying the actual LCP element.
- **Preloading below-the-fold or modal-only fonts**: If a preloaded font isn't used within a few seconds of page load, browsers log a wasted-preload warning and you've spent early bandwidth for nothing.
- **Large CJK dynamic subsets (`unicode-range`)**: Fonts split into dozens of subset chunks shouldn't be preloaded in bulk. Preload only the one or two weights guaranteed to appear in the initial viewport (such as Regular 400 and Bold 700), or let CSS discovery handle secondary weights naturally.

---

## 3. Self-hosting WOFF2 files and configuring `font-display`

### 3.1 Keep only the WOFF2 weights needed on first paint

Modern browsers support **WOFF2**, which offers the best compression ratio among web font formats, so you don't need legacy TTF, EOT, or WOFF fallbacks for modern web apps. I place only the primary Regular (400) and Bold (700) files in `src/assets/fonts/` and let less common weights load lazily through normal CSS discovery.

### 3.2 Declare `@font-face` with `font-display: swap`

Setting `font-display: swap` tells the browser to paint text immediately using the system fallback stack and swap to `Pretendard` as soon as the WOFF2 file arrives.

```css
/* src/styles/fonts.css */
@font-face {
  font-family: 'Pretendard';
  font-style: normal;
  font-weight: 400;
  font-display: swap;
  src: url('../assets/fonts/Pretendard-Regular.woff2') format('woff2');
}

@font-face {
  font-family: 'Pretendard';
  font-style: normal;
  font-weight: 700;
  font-display: swap;
  src: url('../assets/fonts/Pretendard-Bold.woff2') format('woff2');
}

body {
  font-family: 'Pretendard', -apple-system, BlinkMacSystemFont, system-ui, sans-serif;
}
```

If minimizing layout shift matters more than always showing the custom font on a cold visit, `font-display: optional` is a reasonable alternative—it gives the font a very short block window and skips swapping if the download misses that window. For most product interfaces, `swap` paired with preloading the one or two primary weights strikes a practical balance between fast first paint and visual consistency.

---

## 4. Injecting hashed preload links at Vite build time

During a production build, Vite appends a content hash to static assets (`Pretendard-Regular-[hash].woff2`) for long-term cache busting. Hardcoding a static URL in `index.html` breaks as soon as the hash changes.

Instead, you can write a small Vite plugin using the `transformIndexHtml` hook with `enforce: 'post'`. At that stage, `ctx.bundle` contains the final emitted filenames, so the plugin can inject exact `<link rel="preload">` tags for only the selected faces. For a closer look at how this hook orders HTML transforms, see [working with Vite's transformIndexHtml hook](/en/posts/vite-plugin-transform-index-html/).

```typescript
// plugins/vitePluginFontPreload.ts
import { Plugin } from 'vite';

export function fontPreloadPlugin(): Plugin {
  return {
    name: 'vite-plugin-font-preload',
    enforce: 'post',
    transformIndexHtml(html, ctx) {
      if (!ctx.bundle) return html;

      const fontPreloadTags: string[] = [];

      // Find WOFF2 font assets in the output bundle.
      for (const [fileName, file] of Object.entries(ctx.bundle)) {
        if (file.type === 'asset' && fileName.endsWith('.woff2')) {
          // Generate preloads only for the selected Pretendard faces.
          if (fileName.includes('Pretendard')) {
            fontPreloadTags.push(
              `<link rel="preload" href="/${fileName}" as="font" type="font/woff2" crossorigin>`
            );
          }
        }
      }

      // Insert preload tags just before the closing head tag.
      return html.replace('</head>', `  ${fontPreloadTags.join('\n  ')}\n</head>`);
    }
  };
}
```

> **Production pitfall**: Always include `crossorigin` on font preload links—even for same-origin fonts. Browsers fetch `@font-face` resources in anonymous CORS mode, so omitting `crossorigin` causes a credential-mode mismatch and forces the browser to **download the same font file twice**. Also check your Vite `base` setting: this snippet assumes deployment at `/`. If your app runs under a subpath or a separate CDN origin, prepend the configured base URL so the preload `href` matches the final CSS URL byte for byte.
{: .prompt-warning }

Register the plugin in `vite.config.ts`:

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import { fontPreloadPlugin } from './plugins/vitePluginFontPreload';

export default defineConfig({
  plugins: [
    fontPreloadPlugin()
  ],
  build: {
    rollupOptions: {
      output: {
        assetFileNames: (assetInfo) => {
          // Write hashed font assets under dist/assets.
          if (assetInfo.name && assetInfo.name.endsWith('.woff2')) {
            return 'assets/[name]-[hash][extname]';
          }
          return 'assets/[name]-[hash][extname]';
        }
      }
    }
  }
});
```

---

## 5. Verifying the build output, cache headers, and performance metrics

### 5.1 Inspecting emitted assets and `dist/index.html`

Run `pnpm vite build` and verify that the generated `dist/index.html` references the exact hashed WOFF2 filenames written to `dist/assets/`.

![Hashed WOFF2 assets and generated preload tags in the Vite build](/assets/images/2026-08-24/vite-font-build-preload-tags.png)
_Figure 1. Vite emits hashed Regular and Bold WOFF2 files (`Pretendard-Regular-C92pMqLk.woff2`, `Pretendard-Bold-Dh38kL0p.woff2`) and injects matching preload links into `dist/index.html`._

### 5.2 Checking HTTP cache headers and `font-display` with `curl`

Start `vite preview` (port 4173) or serve the bundle behind your target web server, then inspect the response headers and emitted CSS with `curl`.

![Font request response headers and font-display rule in the preview](/assets/images/2026-08-24/vite-font-network-timing-curl.png)
_Figure 2. Verifying `Cache-Control` headers on the served WOFF2 response and `font-display: swap` in the built stylesheet._

- The font response returns `Cache-Control: public, max-age=31536000, immutable`, allowing browsers to cache the file for a year without revalidation. Because Vite changes the content hash whenever the font file changes, immutable caching is safe—just make sure your production host (Nginx, CloudFront, Cloudflare) actually serves that header rather than relying on `vite preview` defaults.
- The compiled CSS retains `font-display: swap`, preventing invisible text during slow loads.

### 5.3 Before-and-after measurement summary

| Metric | Before (External CDN fonts) | After (Local WOFF2 + Preload) |
| :--- | :--- | :--- |
| **Connected origins** | 3 (app + Google Fonts + gstatic) | **1 (app origin only)** |
| **Font discovery timing** | After render tree creation (late discovery) | **Parallel download from initial HTML** |
| **Text visibility** | FOIT during font fetch | **Fallback text via `font-display: swap`** |
| **Recorded LCP** | ~1.4 s | **~0.6 s (57% shorter)** |
| **Cache policy** | Controlled by external CDN | **1-year immutable caching (`immutable`)** |

These numbers reflect this specific page and cold-cache measurement setup, not a universal LCP guarantee. Always test with matching viewport and network throttling, confirm the same LCP candidate wins in both runs, and check the browser Network tab to ensure each font downloads only once.

---

## 6. Summary and deployment checklist

Combining self-hosted WOFF2 files, `font-display: swap`, and a build-time Vite preload hook removes third-party connection overhead and moves critical font requests ahead of CSS parsing. The key discipline is preloading only the weights visible on first paint so you don't starve other LCP resources.

Verify these four items before deploying:

- [ ] Limit `<link rel="preload">` to the 1–2 font weights rendered above the fold so preloads don't compete with critical CSS or hero images.
- [ ] Confirm every font preload tag includes `as="font" type="font/woff2" crossorigin` and verify in browser DevTools that no font is fetched twice.
- [ ] Ensure the preload `href` accounts for Vite's `base` path or CDN prefix and matches the emitted `@font-face` URL verbatim.
- [ ] Configure `Cache-Control: public, max-age=31536000, immutable` for hashed `.woff2` assets on your production web server or CDN.

{% linkpreview "https://developer.mozilla.org/en-US/docs/Web/HTML/Reference/Attributes/rel/preload" %}

{% linkpreview "https://web.dev/articles/font-best-practices" %}
