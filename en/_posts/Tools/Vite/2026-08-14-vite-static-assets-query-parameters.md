---
title: "Controlling static assets with Vite import queries"
description: "Choose when Vite imports an asset as text, returns a URL, inlines it, or emits a worker, then inspect the build and development responses."
date: 2026-08-14 12:00:00 +0900
tags: [vite, assets, build-tools]
alt_url: /posts/vite-static-assets-query-parameters/
mermaid: true
---

> An image, a GLSL shader, and a Web Worker can all look like ordinary ES imports, yet how Vite bundles each one directly shapes initial load time and HTTP caching. This guide explains Vite's `vite:asset` pipeline, compares `?url`, `?raw`, `?inline`, and `?worker` queries side by side, shows how to inspect both production builds and dev server responses, and outlines when inlining hurts more than it helps.

> The examples use Vite, TypeScript, and pnpm, including production build output and local dev-server inspection.
{: .prompt-info }

---

## 1. How Vite processes static assets by default

In Webpack setups, controlling how a static file enters the bundle usually meant chaining `file-loader`, `url-loader`, and `raw-loader`, or configuring Webpack 5 `asset/resource`, `asset/inline`, and `asset/source` rules in the config file.

Vite handles common static assets out of the box through its built-in `vite:asset` plugin. Importing a supported asset resolves to a public URL string by default. During development, Vite serves the file path from the dev server. During a production build, Vite checks `build.assetsInlineLimit` (default: 4,096 bytes, or 4 KB): files below the threshold are inlined as Base64 data URLs to save an HTTP round trip, while larger files are emitted under `dist/assets/` with content hashes.

Real apps frequently need finer control at the import site:

- Reading GLSL shaders (`.vert`, `.frag`) in WebGL or Three.js as plain text without an extra runtime `fetch`
- Inlining a critical above-the-fold brand logo as a data URL even if it exceeds 4 KB
- Forcing a small file or a non-default extension to stay an independently cacheable HTTP URL
- Spawning a background Web Worker in its own chunk or as an inline `Blob`

Vite solves all four cases with explicit query suffixes on the import specifier.

```mermaid
flowchart TD
    A["import asset from './file.ext'"] --> B{"Asset query suffix"}
    B -->|"?raw"| C["Read file as UTF-8 text<br/>export default '...'"]
    B -->|"?url / ?no-inline"| D["Resolve public asset URL<br/>/assets/file-[hash].ext"]
    B -->|"?inline"| E["Force Base64 data URL<br/>data:mime;base64,..."]
    B -->|"Default import"| F{"Size <= assetsInlineLimit (4KB)?"}
    F -->|"Yes"| E
    F -->|"No"| D
```

Exact emission behavior can also vary with asset type, library mode, or a custom function passed to `assetsInlineLimit`, so always verify the emitted `dist/assets/` directory before relying on a delivery format.

---

## 2. Comparing `?url`, `?raw`, `?inline`, and `?worker`

Each query suffix changes both the runtime value returned by `import` and how the asset lands in production output.

| Query suffix | Runtime value | Production build output | Separate HTTP cache | Typical use cases |
| :--- | :--- | :--- | :--- | :--- |
| **`?url`** (and **`?no-inline`**) | URL string (`string`) | Resolves as asset URL (`?no-inline` guarantees a separate emitted file regardless of size) | Yes, when emitted as a file | Custom extensions as URLs, small assets needing own cache |
| **`?raw`** | Raw UTF-8 text (`string`) | Inlined as a string literal inside the JS bundle | No (tied to JS chunk) | GLSL shaders, SQL queries, Markdown, text templates |
| **`?inline`** | Data URL (`string`) | Ignores `assetsInlineLimit` and inlines as `data:` URI | No (tied to JS chunk) | Above-the-fold logos or critical UI badges > 4 KB |
| **`?worker`** / **`?worker&inline`** | `Worker` constructor | Emits a separate worker chunk (`&inline` bundles as Blob URL) | Only for separate chunk | Heavy parsing, image processing, off-thread compute |

---

## 3. Applying each import query in practice

### `?raw`: import file contents as a plain string

Appending `?raw` tells Vite not to execute the file as code or emit a URL. Instead, Vite reads the file as UTF-8 text and wraps it in a default string export.

```typescript
// src/graphics/renderPipeline.ts
import waterVertexShader from './shaders/water.vert?raw';
import waterFragmentShader from './shaders/water.frag?raw';

export function createWaterProgram(gl: WebGL2RenderingContext): WebGLProgram {
  const vs = compileShader(gl, gl.VERTEX_SHADER, waterVertexShader);
  const fs = compileShader(gl, gl.FRAGMENT_SHADER, waterFragmentShader);
  return linkProgram(gl, vs, fs);
}
```

Because the shader source is embedded in the JavaScript module at build time, you skip runtime `fetch('/shaders/water.frag')` calls along with their loading and error-handling branches.

### `?url` and `?no-inline`: keep an independently cacheable URL

`?url` forces Vite to treat any file—even one with an unrecognized extension—as a static asset URL. Keep in mind that `?url` alone can still inline files smaller than `assetsInlineLimit` as data URLs. When you specifically need a separate HTTP file for a small image so the browser can cache it independently, use `?no-inline`.

```typescript
// src/services/pdfDownloader.ts
import templateThumbnailUrl from '../assets/tiny-preview.png?no-inline';

export function getThumbnailLink(): string {
  // Return a separate HTTP URL even for this small image
  return templateThumbnailUrl; 
}
```

Base64 encoding adds roughly 33% overhead to raw binary payloads before compression, and inlined assets share the lifetime of the JavaScript chunk that embeds them. Compare compressed transfer sizes and cache reuse before choosing inline versus emitted delivery.

### `?inline`: force a critical asset into a data URL

When an above-the-fold brand logo exceeds 4 KB and you want zero flash of missing image on first paint, `?inline` overrides `assetsInlineLimit` and embeds the resource as a data URL. (Depending on the optimizer, SVGs may be URL-encoded rather than Base64-encoded.)

```typescript
// src/components/CriticalBrandLogo.tsx
import brandLogoDataUri from '../assets/brand-logo.svg?inline';

export function BrandLogo() {
  return <img src={brandLogoDataUri} alt="Brand Logo" width={160} height={40} />;
}
```

### `?worker` and `?worker&inline`: instantiate Web Workers cleanly

Appending `?worker` emits the target file as a standalone worker chunk and returns a constructor you can instantiate directly.

```typescript
// src/services/computeBridge.ts
// Constructor for the worker emitted in a separate chunk
import ComputeWorker from '../workers/heavyComputation.worker?worker';

const worker = new ComputeWorker();
worker.postMessage({ data: [1, 2, 3] });
```

If you need a self-contained single bundle without a separate worker request, `?worker&inline` wraps the worker code into an inline `Blob` URL.

---

## 4. Configuring build limits and TypeScript declarations

### Adjusting Vite build options

Use `vite.config.ts` to tune the global inline threshold, stabilize emitted filenames, and register extra binary extensions such as 3D models (`gltf`, `glb`, `hdr`).

```typescript
// vite.config.ts
import { defineConfig } from 'vite';

export default defineConfig({
  build: {
    // Raise the inline limit from 4 KB to 8 KB
    assetsInlineLimit: 8192,
    rollupOptions: {
      output: {
        // Keep emitted asset names consistent
        assetFileNames: 'assets/[name]-[hash][extname]',
        chunkFileNames: 'assets/[name]-[hash].js',
        entryFileNames: 'assets/[name]-[hash].js'
      }
    }
  },
  // Recognize additional asset extensions
  assetsInclude: ['**/*.gltf', '**/*.glb', '**/*.hdr']
});
```

### Extending TypeScript ambient declarations

`vite/client` ships default declarations for standard asset queries, and you can declare explicit ambient patterns in `src/vite-env.d.ts` so `tsc` recognizes custom extensions paired with `?raw`, `?url`, or `?inline`.

```typescript
// src/vite-env.d.ts
/// <reference types="vite/client" />

// The raw query returns a string
declare module '*?raw' {
  const content: string;
  export default content;
}

// The URL query returns a URL string
declare module '*?url' {
  const src: string;
  export default src;
}

// The inline query returns a data URL string
declare module '*?inline' {
  const dataUri: string;
  export default dataUri;
}
```

Ambient declarations only describe the TypeScript interface; they don't alter how Vite bundles a file. Keep your type declarations aligned with the actual emitted output.

---

## 5. Verifying output, production pitfalls, and when not to inline

### Inspecting the production build

Run `pnpm vite build` to verify which assets were folded into JavaScript and which ones were emitted under `dist/assets/`.

![Vite build output for text, inline, and emitted asset imports](/assets/images/2026-08-14/vite-assets-query-build-terminal.png)
_Figure 1. The production build lists emitted static files separately from the JavaScript bundle holding `?raw` and `?inline` resources._

In the sample build, `water.frag` (`?raw`) and `small-badge.svg` (`?inline`) don't appear as standalone files in `dist/assets/`—both are embedded in the JS bundle—while `banner.png` and standard large assets are emitted with content hashes.

### Inspecting dev server responses with `curl`

With the dev server running at `http://localhost:5173`, request each query variant via `curl` (or check the browser Network tab) to see the ESM wrapper Vite generates.

![curl responses for Vite asset query variants on the development server](/assets/images/2026-08-14/vite-assets-serve-network-curl.png)
_Figure 2. Development server responses show the ESM module generated for `?raw`, `?url`, and `?inline`._

- `shader.frag?raw` returns an ES module exporting the raw GLSL string.
- `logo.svg?url` returns `export default "/src/assets/logo.svg"`.
- `badge.svg?inline` returns a module exporting a `data:` URI string.

> **Warning — Base64 bundle bloat and CSP `worker-src` blocks**: Forcing large images into JS with `?inline` adds ~33% Base64 size overhead, increases JavaScript parse time, and invalidates the asset's cache on every code deploy. In addition, `?worker&inline` instantiates workers through `Blob` URLs, which strict production Content-Security-Policy headers (`worker-src 'self'`) block at runtime.
{: .prompt-warning }

### When not to use `?inline` or `?raw`

Import queries are sharp tools, and overusing them degrades page performance:

- **Medium or large assets reused across routes**: Embedding shared banners, PDFs, or web fonts inside a JS chunk destroys independent HTTP caching and delays script parsing. Emit them as hashed static files instead.
- **Dozens of UI SVG icons**: Inlining 30+ icons individually with `?raw` or `?inline` bloats your JavaScript bundle. For shared icon sets, compile a single DOM symbol sprite as covered in [building an SVG icon sprite with Vite and Vue](/en/posts/vite-svg-icon-sprite-optimization/).
- **Runtime-computed file paths**: Static import queries require paths Vite can analyze at build time. For dynamic filenames, serve files from `public/` or use `new URL(`./assets/${name}.png`, import.meta.url)`.

---

## 6. Summary and checklist

Vite's `?raw`, `?url`, `?no-inline`, `?inline`, and `?worker` suffixes let you control asset delivery right at the import statement without wrestling with loader chains. Always check the actual `dist/assets/` output and route network behavior so you eliminate real round trips without bloating your JavaScript chunks.

Before shipping asset query changes, verify these four items:

- [ ] Is `?inline` restricted to small, above-the-fold assets rather than large or multi-route images that benefit from independent HTTP caching?
- [ ] For small files that must remain standalone HTTP URLs, have you confirmed in `dist/assets/` that they were emitted separately (using `?no-inline` where needed)?
- [ ] If you use `?worker&inline`, does your production Content-Security-Policy permit `blob:` workers under `worker-src`?
- [ ] Do your `src/vite-env.d.ts` ambient declarations cover every custom extension and query suffix so `tsc --noEmit` passes cleanly?

{% linkpreview "https://vite.dev/guide/assets.html" %}
