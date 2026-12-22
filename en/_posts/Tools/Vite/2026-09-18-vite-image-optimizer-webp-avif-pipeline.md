---
title: "Optimizing WebP, AVIF, and fallback images in Vite"
description: "Optimize image assets with Vite, Sharp, and SVGO, then serve explicit AVIF and WebP variants with a picture element and a fallback image."
date: 2026-09-18 12:00:00 +0900
tags: [vite, assets, performance, compression]
alt_url: /posts/vite-image-optimizer-webp-avif-pipeline/
mermaid: true
---

> On most landing and product pages, a single uncompressed hero PNG outweighs the entire JavaScript bundle and drags down Largest Contentful Paint (LCP). I run format-specific optimization with `vite-plugin-image-optimizer`, Sharp, and SVGO during the Vite build, then publish explicit AVIF, WebP, and fallback files inside a `<picture>` element so each browser downloads the smallest format it can decode.

---

## 1. Comparing build-time optimization and image CDNs

Google's Core Web Vitals threshold for a good LCP is 2.5 seconds. Before tuning codecs, resize source images to the dimensions the layout actually renders—oversized dimensions waste more bytes than codec choice alone. Once dimensions are right, pick a modern format hierarchy with a reliable fallback:

| Format | Role in the asset pipeline |
| :--- | :--- |
| **PNG** | Compatible fallback for UI graphics, logos, and transparency |
| **JPEG** | Compatible fallback for photographic assets |
| **WebP** | Broadly supported modern format with both lossy and lossless modes |
| **AVIF** | Smallest candidate when quality and encoding speed hold up at target dimensions |

You also need to decide *where* image processing should live: inside your Vite build or on an image CDN.

| Dimension | Build-time optimization (`vite-plugin-image-optimizer`) | Image CDN (Cloudflare Images, Imgix, Cloudinary) |
| :--- | :--- | :--- |
| **When work runs** | Once during CI/CD via Sharp and SVGO | On first edge request, then cached at the CDN |
| **Recurring cost** | Zero per-transform billing; works on plain static hosting | Usage-based pricing for transforms, storage, and bandwidth |
| **Best suited for** | Version-controlled landing, brand, and UI assets | User-uploaded media and large e-commerce catalogs |
| **CI build impact** | Scales with asset count and AVIF `effort` level | No extra load on frontend CI builds |

### When not to use build-time image optimization

Build-time optimization fits small-to-medium sets of static repository assets well, but it breaks down quickly in three scenarios:

- **User-uploaded or CMS-managed images**: Assets that don't exist in Git at build time can't pass through Vite. Handle them with an image CDN or an asynchronous backend media worker.
- **Thousands of high-resolution catalog photos**: Re-encoding hundreds or thousands of images into AVIF on every CI run spikes build duration and memory usage unless you build a dedicated artifact cache.
- **On-the-fly multi-width responsive variants**: Generating every combination of width (`320w`, `640w`, `1280w`, `1920w`) and format (`avif`, `webp`, `png`) at build time multiplies artifact file counts fast. An image CDN handles dynamic resizing much more cleanly.

---

## 2. Separating variant generation from optimization

One detail trips up many Vite setups: `vite-plugin-image-optimizer` applies Sharp and SVGO compression settings to existing files in the build—it does not automatically invent new `.avif` and `.webp` sibling files from a `.png` source unless those variants are generated first.

Keeping variant creation and build-time optimization conceptually separate makes the pipeline predictable. For example, a short prebuild script can call `sharp(input).avif(options).toFile(avifPath)` and `sharp(input).webp(options).toFile(webpPath)` to emit modern siblings into the asset directory before Vite bundles and optimizes everything together.

```mermaid
flowchart TD
    SRC["Source images (PNG / JPG / SVG)"] --> GEN["Create WebP and AVIF variants"]
    GEN --> OPT["Optimize assets with Sharp and SVGO"]
    SRC --> OPT
    OPT --> DIST["Publish variants and fallback in dist"]
    DIST --> B["Browser selects a picture source"]
```

With that split in place, every format lands in `dist/assets/images` under the same naming convention, while SVGO strips redundant metadata from vector assets without touching raster files.

---

## 3. Adding Sharp and SVGO to the Vite build

Install `vite-plugin-image-optimizer` together with `sharp` for raster formats and `svgo` for SVG files.

```bash
# Install the optimizer and its engines
pnpm add -D vite-plugin-image-optimizer sharp svgo
```

Configure per-format encoding options in `vite.config.ts`. The example below enables `includePublic: true` so static images placed in `public/` go through the same optimization pass as imported assets.

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import { ViteImageOptimizer } from 'vite-plugin-image-optimizer';

export default defineConfig({
  plugins: [
    react(),
    ViteImageOptimizer({
      // Match the supported image extensions.
      test: /\.(jpe?g|png|gif|tiff|webp|svg|avif)$/i,
      includePublic: true, // Include assets from the public directory.
      logStats: true,      // Show optimization statistics in the build output.

      // Set optimization options for each format.
      png: {
        quality: 85,
        compressionLevel: 8,
      },
      jpeg: {
        quality: 80,
        progressive: true,
      },
      webp: {
        lossless: false,
        quality: 80,
      },
      avif: {
        lossless: false,
        quality: 75,
        effort: 5, // AVIF encoder effort (0-9).
      },
      svg: {
        multipass: true,
        plugins: [
          {
            name: 'preset-default',
            params: {
              overrides: {
                removeViewBox: false, // Keep viewBox for responsive sizing.
              },
            },
          },
          'sortAttrs',
          {
            name: 'addAttributesToSVGElement',
            params: {
              attributes: [{ xmlns: 'http://www.w3.org/2000/svg' }],
            },
          },
        ],
      },
    }),
  ],
});
```

Three settings deserve careful tuning before you commit them across a whole project:

- `avif.effort: 5`: Sharp's AVIF `effort` runs from `0` (fastest) to `9` (slowest). Moving from `5` to `8` or `9` can multiply encoding time dramatically for only a tiny byte reduction. Start around `4` or `5` and measure CI duration.
- `lossless: false` on WebP and AVIF: Lossy compression saves the most bytes on photographs, but sharp UI screenshots and logos with thin text can develop ringing artifacts. Visually inspect both categories separately before applying one global quality threshold.
- `removeViewBox: false`: Keeping `viewBox` in SVGO prevents responsive CSS sizing (`width: 100%; height: auto`) from collapsing or clipping vector icons.

---

## 4. Letting the browser choose a variant with `picture`

A `<picture>` element lets the browser evaluate `<source>` candidates from top to bottom and fetch only the first format it supports. Place AVIF first, WebP second, and keep the compatible PNG or JPEG on the inner `<img>` element along with descriptive `alt` text.

```tsx
// src/components/OptimizedImage.tsx
import React from 'react';

interface OptimizedImageProps {
  name: string; // Example: 'hero-banner'
  alt: string;
  className?: string;
}

export const OptimizedImage: React.FC<OptimizedImageProps> = ({
  name,
  alt,
  className,
}) => {
  return (
    <picture className={className}>
      {/* 1. Prefer AVIF where supported. */}
      <source
        type="image/avif"
        srcSet={`/assets/images/${name}.avif`}
      />
      {/* 2. Offer WebP as the next source. */}
      <source
        type="image/webp"
        srcSet={`/assets/images/${name}.webp`}
      />
      {/* 3. Keep a PNG fallback. */}
      <img
        src={`/assets/images/${name}.png`}
        alt={alt}
        loading="lazy"
        decoding="async"
      />
    </picture>
  );
};
```

> **Production pitfalls (LCP lazy-loading, base paths, and MIME types)**:
> 1. **Don't lazy-load the LCP hero image**: The reusable component above sets `loading="lazy"`, which is right for below-the-fold images. Using `loading="lazy"` on an above-the-fold hero banner delays discovery until layout runs and hurts LCP. Expose a prop so hero images render with `loading="eager"` and `fetchPriority="high"`.
> 2. **Watch root-relative `/assets/images/` paths**: A leading slash assumes the app is hosted at the domain root (`/`). If you deploy under a subpath via Vite's `base` option, prefix URLs with `import.meta.env.BASE_URL` or import assets statically so links don't return `404`.
> 3. **Verify `image/avif` and `image/webp` MIME types**: Older static web servers sometimes lack an `image/avif` mapping and serve `.avif` files as `application/octet-stream`, which causes some browsers to skip or fail rendering.
{: .prompt-warning }

---

## 5. Checking source and output sizes

Run `pnpm build` and inspect both the optimizer summary and the actual emitted files in `dist/assets/images`.

### 5.1 Reviewing the build console report

![Vite optimizer output with size changes per format](/assets/images/2026-09-18/vite-image-optimizer-terminal-summary.png)
_Figure 1. The build report listing before-and-after byte sizes for each optimized asset._

In the recorded build, the four sample assets shrank as follows:

- `hero-banner.png`: 2,450.12 kB → **384.20 kB (-84.32%)**
- `feature-mockup.jpg`: 1,280.40 kB → **192.10 kB (-85.00%)**
- `app-logo.svg`: 68.50 kB → **21.30 kB (-68.91%)**
- `partner-brands.png`: 840.20 kB → **145.80 kB (-82.65%)**

Across those four static assets, total size dropped from 4.64 MB to **743.4 kB**, saving roughly 3.9 MB on cold loads.

### 5.2 Inspecting `dist/assets/images` and live browser selection

Verify that every variant referenced by `<picture>` actually exists in `dist/assets/images` and matches the expected container metadata.

![AVIF and WebP assets in the output directory](/assets/images/2026-09-18/image-assets-dist-verification-terminal.png)
_Figure 2. Terminal check confirming `hero-banner.avif`, `hero-banner.webp`, and `app-logo.min.svg` in the output directory._

- `hero-banner.avif`: 248 KB (10-bit AVIF container verified via `file`)
- `hero-banner.webp`: 384 KB
- `app-logo.min.svg`: 21 KB

Finally, open the built page in real browsers and inspect both `img.currentSrc` and the DevTools network waterfall. Confirm that an AVIF-capable browser fetches only `.avif` (never both `.avif` and `.png`), and measure LCP under the same network throttling profile as your baseline. Keep image optimization measurements separate from JavaScript splitting or Brotli changes so you know which change drove the improvement.

---

## 6. Pre-deployment checklist and summary

Running Sharp and SVGO inside Vite removes manual compression steps for version-controlled images and cuts cold-load payloads without adding an external image CDN. Before merging the pipeline, check these four items:

- [ ] Confirm source images are sized to their rendered dimensions and visually inspect logos and UI screenshots after lossy WebP/AVIF encoding.
- [ ] Ensure above-the-fold LCP hero images use `loading="eager"` (and `fetchPriority="high"` where appropriate) instead of `loading="lazy"`.
- [ ] Verify `.avif`, `.webp`, and fallback files all exist in `dist/assets/images`, respect your Vite `base` path, and return `image/avif` / `image/webp` `Content-Type` headers.
- [ ] Check CI build duration and memory headroom with your chosen `avif.effort` setting, and move dynamic or large catalog media to an image CDN instead.

{% linkpreview "https://github.com/FatehAK/vite-plugin-image-optimizer" %}

{% linkpreview "https://sharp.pixelplumbing.com/" %}
