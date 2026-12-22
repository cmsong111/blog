---
title: "Precompressing Vite assets with Brotli and Gzip"
description: "Emit .br and .gz files during a Vite build, configure Nginx static compression, and verify content negotiation, fallback, and cache behavior."
date: 2026-09-14 12:00:00 +0900
tags: [vite, compression, performance, build-tools]
alt_url: /posts/vite-brotli-gzip-compression-plugin/
mermaid: true
---

> Compressing JavaScript and CSS on every HTTP request burns origin CPU and adds latency during traffic spikes. Instead of encoding text assets on the fly, I generate Brotli (`.br`) and Gzip (`.gz`) siblings during the Vite build and let Nginx serve the matching file straight from disk while keeping the uncompressed original as a fallback.

---

## 1. Choose when to spend CPU on compression

Gzip and Brotli cut text transfer sizes dramatically, often shrinking JavaScript and CSS bundles to a quarter of their raw byte size. The architectural question isn't whether to compress static text assets, but **where and when to pay the CPU cost**. Comparing on-the-fly compression against build-time precompression clarifies what changes across your CI pipeline and origin servers.

| Concern | Compression on request (Nginx / CDN dynamic) | Compression at build time (`vite-plugin-compression`) |
| :--- | :--- | :--- |
| **When work happens** | During each HTTP request or CDN cache fill | Once per content-hashed file during CI/CD |
| **Origin CPU load** | Scales with concurrent uncached requests | No online encoding; server only handles disk I/O and transfer |
| **Compression level** | Balanced against request latency (often Brotli 4–5) | Can use higher levels (up to Brotli 11) if build time allows |
| **TTFB impact** | Adds encoding and buffering delay before first byte | Matches raw static file serving speed |
| **Best suited for** | Dynamic API payloads, SSR HTML, per-request output | Immutable, content-hashed build assets (`.js`, `.css`, `.svg`) |

When static assets are precompressed, Nginx skips the compression pass completely. It inspects the incoming `Accept-Encoding` header, checks for a matching sibling file on disk, and streams those bytes directly to the socket. Even right after a deploy when caches are cold, the origin avoids repeating the same compression work thousands of times.

### When not to use build-time precompression

Precompressing inside Vite isn't always worth the extra moving parts. Skip or defer this setup in three common situations:

- **Your CDN already handles edge compression and caching**: Managed CDNs such as Cloudflare, CloudFront, or Fastly compress text responses at the edge and cache each encoding variant. Depending on your origin-fetch rules, the CDN might ignore or re-encode precompressed `.br` files anyway. Measure the headers on the actual public URL before adding build plugins.
- **Your payload is mostly binary media**: PNG, JPEG, WebP, AVIF, WOFF2, and MP4 files are already compressed internally. Running Gzip or Brotli over them wastes CI time and disk space while producing little to no reduction—and sometimes a slightly larger file.
- **CI build time or artifact storage is tight**: High-level Brotli compression (level 11) is noticeably slower than Gzip. In a monorepo that emits hundreds of chunks, precompression adds real minutes to CI and triples the file count in your deployment artifact (`.js`, `.js.gz`, and `.js.br`). Measure whether Brotli level 11 saves enough transfer bytes over a faster level to justify the build budget.

---

## 2. Serve a variant for the original URL

Content negotiation works without changing a single URL in your HTML or JavaScript. The browser still requests `/assets/index-D7a2.js` and advertises its supported codecs in `Accept-Encoding`. Nginx resolves that path against disk, picks the best precompressed sibling it can serve, and keeps the original `Content-Type` (`application/javascript`).

```mermaid
flowchart TD
    Client["Browser (Accept-Encoding: br, gzip)"] --> Nginx["Nginx static server"]
    Nginx --> Check{"Check precompressed sibling"}
    Check -->|"br accepted + .br exists"| ServeBr["Serve index.js.br (Content-Encoding: br)"]
    Check -->|"gzip accepted + .gz exists"| ServeGz["Serve index.js.gz (Content-Encoding: gzip)"]
    Check -->|"Neither available"| ServeRaw["Serve raw index.js"]
    ServeBr --> Done["Send response with Vary: Accept-Encoding"]
    ServeGz --> Done
    ServeRaw --> Done
```

Because the public URL stays identical across all three variants, the `Vary: Accept-Encoding` response header does the heavy lifting for shared caches. It tells intermediate proxies and CDNs that `/assets/index-D7a2.js` has multiple representations keyed by the client's accepted encodings. Without that header, a proxy can cache the Brotli payload and mistakenly hand it to a client that only understands Gzip or plain text.

---

## 3. Generate both compressed variants

Install `vite-plugin-compression` as a development dependency so it runs during the production build phase (`closeBundle`) and stays out of your runtime dependencies.

```bash
# Install the compression plugin
pnpm add -D vite-plugin-compression
```

Register the plugin twice in `vite.config.ts`—once for Gzip and once for Brotli. Modern browsers over HTTPS prefer Brotli, while older clients, corporate proxies, and some internal HTTP tooling still rely on Gzip.

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import compression from 'vite-plugin-compression';

export default defineConfig({
  plugins: [
    react(),

    // 1. Generate Gzip files (.gz)
    compression({
      algorithm: 'gzip',
      ext: '.gz',
      threshold: 1024, // Compress files at least 1 kB
      deleteOriginFile: false, // Keep the uncompressed fallback
      verbose: true, // Log compression results
    }),

    // 2. Generate Brotli files (.br)
    compression({
      algorithm: 'brotliCompress',
      ext: '.br',
      threshold: 1024,
      deleteOriginFile: false,
      verbose: true,
    }),
  ],
  build: {
    reportCompressedSize: false, // Avoid the separate built-in size report
  },
});
```

Three options deserve deliberate attention before you copy this into a repository:

- `threshold: 1024`: Files under 1 kB rarely shrink enough to offset compression framing overhead, and skipping them avoids cluttering `dist/` with tiny `.gz` and `.br` siblings.
- `deleteOriginFile: false`: Always keep the uncompressed original. Health checks, debugging scripts, and clients that send `Accept-Encoding: identity` fail with `404 Not Found` if only `.br` and `.gz` exist on disk.
- `build.reportCompressedSize: false`: By default, Vite runs its own gzip calculation pass just to print compressed sizes in the terminal. Since `vite-plugin-compression` already compresses the output and logs the exact results, turning off Vite's built-in report avoids redundant work.

Deploy the raw file and its `.gz` and `.br` siblings together as one atomic release. Mixing an older `.br` file with a freshly deployed unhashed file (such as `index.html`) leads to subtle version mismatches where Brotli clients receive stale markup while Gzip clients see the new release.

---

## 4. Enable Nginx static compression

On the web server side, enable `gzip_static` and `brotli_static` so Nginx looks for precompressed files on disk instead of invoking runtime compression.

```nginx
# /etc/nginx/conf.d/default.conf
server {
    listen 80;
    server_name portal.example.com;
    root /usr/share/nginx/html;
    index index.html;

    # 1. Enable the precompressed static modules
    gzip_static on;     # Use the .gz sibling when appropriate
    brotli_static on;   # Use the .br sibling (requires ngx_brotli)

    # 2. Cache settings and response headers
    location ~* \.(?:css|js|mjs|svg|woff2)$ {
        expires 1y;
        add_header Cache-Control "public, max-age=31536000, immutable";
        add_header Vary "Accept-Encoding";
        access_log off;
    }

    location / {
        try_files $uri $uri/ /index.html;
    }
}
```

> `gzip_static` and `brotli_static` both require their corresponding modules to be compiled into or loaded by your Nginx binary. Standard Debian and Alpine official Nginx images usually include `ngx_http_gzip_static_module`, but `ngx_brotli` is often a separate module or custom build. Verify loaded modules with `nginx -V` and test the configuration with `nginx -t` before reloading.
{: .prompt-info }

> **Cache policy and `Vary` hazards**: Never apply `Cache-Control: immutable` with a one-year lifetime to unhashed paths that are overwritten in place—scope that rule to Vite's content-hashed asset directory (`/assets/`) so browsers don't pin stale files. Likewise, confirm that `Vary: Accept-Encoding` survives any reverse proxy or CDN sitting in front of Nginx; dropping it can cause shared caches to serve `.br` bytes to a client that never requested Brotli.
{: .prompt-warning }

Another detail in Nginx is header inheritance: `add_header` inside a `location` block overrides `add_header` directives from the parent `server` block. If you declare security headers at the `server` level, repeat them or move them into a shared snippet included inside your static asset `location` block so they don't silently disappear on `.js` and `.css` responses.

---

## 5. Compare variants and test negotiated responses

Verify both the build artifacts and the live HTTP responses. A green build log only proves the files exist on disk; it doesn't prove Nginx is serving them.

### 5.1 Inspecting the Vite compression log

Run `pnpm build` and check the per-file compression table printed by the plugin.

![Vite compression output showing Gzip and Brotli sizes for static assets](/assets/images/2026-09-14/vite-compression-build-output-log.png)
_Figure 1. The Vite build log recording original, Gzip, and Brotli sizes for the vendor and entry bundles._

| Asset | Original | Gzip (`.gz`) | Brotli (`.br`) |
| :--- | :--- | :--- | :--- |
| `vendor-core-A1.js` | 284.10 kB | 78.20 kB (72.4% smaller) | 64.50 kB (77.3% smaller) |
| `index-D7a2.js` | 112.40 kB | 29.10 kB (74.1% smaller) | 24.80 kB (77.9% smaller) |

In this recorded build, Brotli shaved an extra 3.8 to 4.9 percentage points off Gzip, bringing both bundles down to under a quarter of their raw size. Compression works best after you trim dead dependencies—I pair this step with [bundle analysis and tree-shaking audits](/en/posts/vite-bundle-visualizer-tree-shaking-audit/) so good compression ratios don't mask a bloated JavaScript payload.

### 5.2 Verifying content negotiation with `curl`

Once deployed behind Nginx, request the same hashed asset with `Accept-Encoding: br, gzip` and inspect the headers.

![curl output with Content-Encoding br and Vary Accept-Encoding](/assets/images/2026-09-14/curl-content-encoding-brotli-response.png)
_Figure 2. The Nginx response returning `Content-Encoding: br`, `Vary: Accept-Encoding`, and a 25,395-byte payload._

- `content-encoding: br` confirms Nginx served `index-D7a2.js.br` directly from disk.
- `vary: Accept-Encoding` signals downstream proxies and CDNs to key their cache by client encoding support.
- `content-length: 25395` (~24.8 kB) confirms the compressed bytes went over the wire rather than the 112.40 kB original.

Don't stop at the Brotli happy path. Run two more `curl` checks against the same URL: one with `-H "Accept-Encoding: gzip"` to verify the `.gz` fallback, and one with `-H "Accept-Encoding: identity"` to verify the plain original still returns `200 OK` with no `Content-Encoding` header and the expected `Content-Type`. If your site sits behind a CDN, run all three checks against the public CDN hostname as well as the origin.

---

## 6. Operational caveats and pre-deployment checklist

Precompression splits responsibility across the build step and the web server, so small configuration drift on either side can quietly disable Brotli or break caching. Run through these checks before shipping the change to production:

- [ ] Keep `deleteOriginFile: false` and deploy the raw asset alongside its `.gz` and `.br` siblings from the same build so versions never drift.
- [ ] Confirm both `gzip_static` and `ngx_brotli` (`brotli_static`) are available in the production Nginx image and pass `nginx -t`.
- [ ] Test the same asset URL with `Accept-Encoding: br, gzip`, `gzip`, and `identity` to verify `Content-Encoding`, `Vary: Accept-Encoding`, and `Content-Length`.
- [ ] Restrict `Cache-Control: immutable` to content-hashed asset paths and verify that any upstream CDN preserves encoding negotiation instead of stripping `Vary`.

{% linkpreview "https://github.com/vbenjs/vite-plugin-compression" %}

{% linkpreview "https://nginx.org/en/docs/http/ngx_http_gzip_static_module.html" %}
