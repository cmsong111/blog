---
title: "Injecting environment-specific HTML tags with Vite"
description: "Use transformIndexHtml and HtmlTagDescriptor to configure entry HTML, crawler directives, social metadata, and scripts per deployment mode."
date: 2026-09-28 12:00:00 +0900
tags: [vite, vite-plugin, seo]
alt_url: /posts/vite-plugin-transform-index-html/
mermaid: true
---

> Development, staging, and production deployments rarely share the exact same `index.html`. Instead of maintaining separate HTML templates or brittle regex replacements, I use Vite's `transformIndexHtml` hook and `HtmlTagDescriptor` objects to inject environment banners, crawler directives, Open Graph metadata, and external scripts from one plugin—while watching closely for XSS, CSP, and build-mode pitfalls.

---

## 1. Comparing HTML injection strategies across environments

In a Vite SPA, `index.html` is both the root of the module graph and the first document read by search crawlers and social preview bots before any JavaScript runs. Three common mechanisms let you customize that HTML, each with clear trade-offs:

| Dimension | `transformIndexHtml` hook | `.env` `%VITE_*%` substitution | SSR / edge template rendering |
| :--- | :--- | :--- | :--- |
| **Execution point** | Dev server request + `vite build` | Placeholder replacement in `index.html` | Every HTTP request on server or edge |
| **Conditional tags** | Full programmatic control over tag arrays | Value interpolation only; no conditional blocks | Dynamic per route, header, or user session |
| **Structural safety** | `HtmlTagDescriptor` targets exact DOM slots | Raw string interpolation; empty vars can break markup | Template engines provide context-aware escaping |
| **Artifact promotion** | Requires one build per mode | Requires one build per mode | Promotes one immutable build across environments |

If you only need to swap a document title or an API origin string, Vite's built-in `%VITE_*%` substitution covered in [configuring Vite environment variables and modes](/en/posts/vite-env-and-mode-configuration/) is simpler and needs zero custom code. Once you need to add or omit entire `<meta>`, `<script>`, or banner elements based on mode, `transformIndexHtml` is a cleaner boundary.

### When not to use `transformIndexHtml`

Build-time HTML transformation has two hard limits:

- **Promoting one immutable artifact across staging and production**: If your deployment pipeline builds a single container image once and promotes it through environments, baking mode-specific analytics or canonical URLs into `dist/index.html` breaks that workflow. Inject runtime config at serve time via a proxy, edge worker, or `/config.json` endpoint instead.
- **Per-route or per-record social metadata**: Search and social bots inspecting `/posts/123` or `/products/456` won't get unique `og:title` and `og:image` tags from a single static `index.html`. Dynamic per-URL metadata requires SSR or edge HTML rewriting.

---

## 2. How `transformIndexHtml` orders and places tag descriptors

Vite invokes `transformIndexHtml` both when `vite dev` serves `index.html` and when `vite build` emits `dist/index.html`. A hook can return a transformed HTML string, an array of `HtmlTagDescriptor` objects, or an object combining both.

```mermaid
flowchart TD
    HookCall["Load index.html and run transformIndexHtml"] --> HeadPrepend["head-prepend (charset and priority meta)"]
    HeadPrepend --> Head["head (meta, title, stylesheets)"]
    Head --> BodyPrepend["body-prepend (dev banners and top markup)"]
    BodyPrepend --> Body["body (entry scripts and external libs)"]
    Body --> FinalHtml["Serve in dev or emit dist/index.html"]
```

A plain string replacement works for a single tightly controlled element, but regex patterns are easy to trip up with HTML comments or matching attributes:

```typescript
transformIndexHtml(html) {
  return html.replace(/<title>(.*?)<\/title>/, '<title>New title</title>');
}
```

When managing several tags across environments, return typed `HtmlTagDescriptor` objects instead:

```typescript
export interface HtmlTagDescriptor {
  tag: string;
  attrs?: Record<string, string | boolean | undefined>;
  children?: string | HtmlTagDescriptor[];
  injectTo?: 'head' | 'body' | 'head-prepend' | 'body-prepend';
}
```

Setting `order: 'pre'` on the hook runs your plugin before Vite's built-in HTML processing. That ordering matters whenever an injected tag references a local asset or script that still needs Vite to resolve and hash its URL. Conversely, `order: 'post'` runs after Vite has injected its own bundled script and CSS links, which is useful when you need to inspect final hashed asset URLs or attach integrity attributes.

The second argument, `ctx: IndexHtmlTransformContext`, also carries useful runtime signals. During `vite dev`, `ctx.server` exposes the active `ViteDevServer` instance, whereas during `vite build`, `ctx.bundle` exposes the emitted Rollup bundle. In multi-page applications (MPAs) with more than one HTML entry, check `ctx.path` or `ctx.filename` inside the handler so landing pages and internal admin pages don't inherit the same Open Graph tags or tracking scripts.

---

## 3. Building and registering the environment plugin

The plugin below captures `config.mode` in `configResolved`, then returns a different set of `HtmlTagDescriptor` items for development versus production.

```typescript
// plugins/vite-plugin-html-env.ts
import type { Plugin, HtmlTagDescriptor, IndexHtmlTransformContext } from 'vite';

export interface HtmlEnvOptions {
  siteTitle: string;
  canonicalUrl?: string;
  gtmId?: string;
  enableCdn?: boolean;
}

export function htmlEnvPlugin(options: HtmlEnvOptions): Plugin {
  let isProduction = false;

  return {
    name: 'vite-plugin-html-env',

    configResolved(config) {
      isProduction = config.mode === 'production';
    },

    transformIndexHtml: {
      order: 'pre', // Run before ordinary HTML transforms
      handler(html: string, ctx: IndexHtmlTransformContext): HtmlTagDescriptor[] {
        const tags: HtmlTagDescriptor[] = [];

        // 1. Configure the shared title
        const titleText = isProduction ? options.siteTitle : `[DEV] ${options.siteTitle}`;
        tags.push({
          tag: 'title',
          children: titleText,
          injectTo: 'head',
        });

        if (!isProduction) {
          // 2. Add development metadata and the banner
          tags.push(
            {
              tag: 'meta',
              attrs: { name: 'robots', content: 'noindex, nofollow' },
              injectTo: 'head',
            },
            {
              tag: 'meta',
              attrs: { name: 'app:env', content: 'development' },
              injectTo: 'head',
            },
            {
              tag: 'meta',
              attrs: { name: 'app:git-branch', content: 'feature/seo-transform' },
              injectTo: 'head',
            },
            {
              tag: 'div',
              attrs: {
                id: 'dev-banner',
                style: 'background:#f38ba8;color:#11111b;text-align:center;font-size:12px;padding:4px;font-weight:bold;',
              },
              children: '⚠️ LOCAL DEVELOPMENT ENVIRONMENT - DO NOT USE FOR PROD DATA',
              injectTo: 'body-prepend',
            }
          );
        } else {
          // 3. Add production Open Graph metadata and scripts
          tags.push(
            {
              tag: 'meta',
              attrs: { property: 'og:title', content: options.siteTitle },
              injectTo: 'head',
            },
            {
              tag: 'meta',
              attrs: { property: 'og:type', content: 'website' },
              injectTo: 'head',
            },
            {
              tag: 'meta',
              attrs: { property: 'og:url', content: options.canonicalUrl || 'https://namju.kim' },
              injectTo: 'head',
            },
            {
              tag: 'meta',
              attrs: { property: 'og:image', content: `${options.canonicalUrl}/assets/images/og-main.png` },
              injectTo: 'head',
            }
          );

          if (options.gtmId) {
            tags.push({
              tag: 'script',
              attrs: {
                src: `https://www.googletagmanager.com/gtag/js?id=${options.gtmId}`,
                async: true,
              },
              injectTo: 'head',
            });
          }

          if (options.enableCdn) {
            tags.push({
              tag: 'script',
              attrs: {
                src: 'https://esm.sh/react@18.3.1',
                crossorigin: true,
              },
              injectTo: 'head',
            });
          }
        }

        return tags;
      },
    },
  };
}
```

Register the plugin in `vite.config.ts` with your site title, canonical origin, and optional script flags:

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import { htmlEnvPlugin } from './plugins/vite-plugin-html-env';

export default defineConfig({
  plugins: [
    htmlEnvPlugin({
      siteTitle: 'Commit Log Dashboard',
      canonicalUrl: 'https://namju.kim',
      gtmId: 'G-TRACKER99',
      enableCdn: true,
    }),
  ],
});
```

Notice that `vite build --mode staging` keeps `config.mode` as `'staging'` rather than `'production'`, which prevents production analytics from firing on staging builds. Still, remember that `noindex` is only a hint to cooperative crawlers—gate staging environments at the server or network layer rather than relying on a `<meta>` tag for access control.

---

## 4. Inspecting development and production HTML outputs

Verify both the served development HTML and the built `dist/index.html` after wiring the plugin.

### 4.1 Checking `npm run dev` output

![Injected development metadata and banner in the entry HTML](/assets/images/2026-09-28/vite-html-transform-dev-inspect.png)
_Figure 1. Development HTML showing injected `noindex`, `app:env: development`, and the top warning banner._

Inspecting the HTTP response confirms `<meta name="robots" content="noindex, nofollow">` and `<meta name="app:env" content="development">` inside `<head>`, while `<div id="dev-banner">` sits at the start of `<body>`.

### 4.2 Checking `npm run build --mode production` output

![Built HTML showing production Open Graph tags and external scripts](/assets/images/2026-09-28/vite-html-transform-dist-output.png)
_Figure 2. Production `dist/index.html` with Open Graph metadata and configured external scripts._

In the production output, the development banner and `noindex` tag are gone. `og:title`, `og:type`, `og:url`, and `og:image` point to the configured production origin, and the GTM and CDN `<script>` tags appear only when their options are enabled.

Before signing off on the build, load `dist/index.html` through `vite preview` and block third-party script domains in DevTools Network Request Blocking. Optional trackers such as Google Tag Manager should fail silently without throwing uncaught errors or stalling initial application rendering. If an externalized CDN library fails to load, confirm your error boundary or fallback strategy surfaces a clear failure state instead of a blank screen.

---

## 5. Security, CSP, and external dependency caveats

Generating HTML tags inside a build plugin touches security headers and module bundling in ways that are easy to overlook during local testing.

> **XSS, CSP, and CDN externalization pitfalls**:
> 1. **Unescaped `children` can introduce XSS**: Vite serializes `HtmlTagDescriptor.children` directly into the output HTML without HTML-escaping it. Never interpolate untrusted request parameters, user-controlled strings, or unsanitized environment variables into `children` or inline `<script>` blocks.
> 2. **Inline attributes and strict CSP**: Injecting inline `style="..."` attributes (like the dev banner above) or inline `<script>` tags violates strict `Content-Security-Policy` rules that forbid `'unsafe-inline'`. Prefer setting CSP as an HTTP response header rather than a `<meta>` tag so directives like `frame-ancestors` and reporting work properly, and add every injected external script host (`googletagmanager.com`, `esm.sh`) to your `script-src` allowlist.
> 3. **CDN scripts don't exclude packages automatically**: Adding a `<script src="https://esm.sh/react@18.3.1">` tag does not stop Rollup from bundling React into your JavaScript chunks. Pair CDN injection with `build.rollupOptions.external` and matching browser module resolution (such as an import map) or you will ship the dependency twice.
{: .prompt-warning }

Use `head-prepend` for tags that the browser parser must see at the very top of the document, such as `<meta charset="UTF-8">`. Also make sure only one owner emits `<title>`—if the source `index.html` already contains a `<title>` tag, pushing another one via `HtmlTagDescriptor` leaves duplicate `<title>` elements in the final document.

---

## 6. Pre-deployment checklist and summary

`transformIndexHtml` with `HtmlTagDescriptor` keeps environment-specific metadata and script tags declarative and type-checked inside your Vite configuration. Before deploying, run through these four checks:

- [ ] Inspect the generated HTML for `dev`, `staging`, and `production` modes separately to confirm `noindex`, dev banners, GTM, and Open Graph URLs land only where intended.
- [ ] Audit every value passed into `attrs` and `children` for untrusted input, and verify all injected third-party script origins are allowed by your production CSP header.
- [ ] If you inject external CDN scripts, confirm `build.rollupOptions.external` and runtime module resolution match so libraries aren't bundled twice.
- [ ] Confirm there are no duplicate `<title>` or conflicting metadata tags between the base `index.html` template and your plugins.

{% linkpreview "https://vite.dev/guide/api-plugin.html" %}

{% linkpreview "https://vite.dev/guide/env-and-mode.html" %}
