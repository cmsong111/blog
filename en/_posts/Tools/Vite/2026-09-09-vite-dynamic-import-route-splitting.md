---
title: "How Vite __vitePreload and dynamic import() split routes"
description: "Trace Vite 8's __vitePreload helper, dynamicImportVars.ts limits, vite:preloadError recovery, and route-level code splitting trade-offs."
date: 2026-09-09 12:00:00 +0900
tags: [vite, code-splitting, frontend, performance]
alt_url: /posts/vite-dynamic-import-route-splitting/
mermaid: true
---

> Importing every route statically from a router file drags checkout widgets, admin dashboards, and heavy SDKs onto the first paint path. In this post, I trace Vite 8 (`v8.4.3`) source files—`importAnalysisBuild.ts` and `dynamicImportVars.ts`—to show how `__vitePreload` fetches child chunks and CSS in parallel, how to recover from post-deploy 404s with `vite:preloadError`, and where route splitting and prefetching pay off.

> The source references below come from `vitejs/vite` `v8.4.3` (`packages/vite/src/node/plugins/importAnalysisBuild.ts` and `dynamicImportVars.ts`).
{: .prompt-info }

---

## 1. Why static route imports slow down initial loads

Most single-page applications start with a clean, static router file. When an app only has three or four screens, eager imports look harmless and keep navigation instant. Once product features, third-party payment SDKs, and rich editors pile up, that same file quietly becomes the biggest drag on first-load performance.

```typescript
// src/router/index.tsx (eager imports pull every route into the initial graph)
import { createBrowserRouter } from 'react-router-dom';
import HomeView from '../pages/HomeView';
import ProductDetail from '../pages/ProductDetail';
import CheckoutView from '../pages/CheckoutView';
import UserProfile from '../pages/UserProfile';

export const router = createBrowserRouter([
  { path: '/', element: <HomeView /> },
  { path: '/products/:id', element: <ProductDetail /> },
  { path: '/checkout', element: <CheckoutView /> },
  { path: '/profile', element: <UserProfile /> },
]);
```

With static `import` statements, a visitor who lands on `/` and leaves ten seconds later still downloads the payment SDK reachable from `CheckoutView`, the charting or gallery libraries inside `ProductDetail`, and the avatar cropper in `UserProfile`. From the bundler's perspective, every static import must be fetched, parsed, compiled, and evaluated before the entry module finishes executing. Even if the user never clicks past the home screen, the browser still pays the full memory and CPU bill for dead routes. On mid-range mobile devices, main-thread JavaScript parse and evaluation time often hurts Time to Interactive (TTI) and Interaction to Next Paint (INP) even more than raw network transfer time.

Switching everything to dynamic `import()` isn't a free win either. Code splitting trims the initial bundle, but it introduces a runtime network round-trip and a potential request waterfall. Without preloading help, the browser has to execute the entry bundle before it discovers the route chunk, then parse the route chunk before it discovers shared utilities or stylesheets that the route depends on. On top of that, hashed filenames change on every deployment, so tabs left open across a release can hit 404 errors when users click a lazily loaded link.

To run route-level code splitting safely in production, `React.lazy(() => import(...))` syntax isn't enough. You need to understand how Vite wraps dynamic imports at build time to flatten waterfalls, what static analysis rules govern variable import paths, and how to catch stale-hash failures before users stare at a broken screen. The sections below walk through the exact Vite 8 plugin code behind each of those behaviors.

---

## 2. How `__vitePreload` fetches CSS and child chunks in parallel

In production builds, Vite eliminates async chunk waterfalls through `buildImportAnalysisPlugin` in `packages/vite/src/node/plugins/importAnalysisBuild.ts`. In Vite 8, this isn't a single plugin—it returns three coordinated plugins: `preloadHashPlugin` (`vite:build-import-analysis-chunk-hash`), `plugin` (`vite:build-import-analysis`), and `perEnvironmentPlugin('native:import-analysis-build', ...)` backed by Rolldown's `viteBuildImportAnalysisPlugin`.

Vite only injects the preload wrapper when `getInsertPreload(environment)` returns `true`:

```typescript
const getInsertPreload = (environment: PartialEnvironment) =>
  environment.config.consumer === 'client' &&
  !config.isWorker &&
  !config.build.lib
```

Web workers and library builds skip preload injection because they either lack DOM access to append `<link>` tags or leave final app bundling to the consuming application.

During the build transform, Vite rewrites each dynamic `import('./CheckoutView')` into a call wrapped by `__vitePreload` alongside a placeholder marker (`__VITE_PRELOAD__`):

```javascript
// Conceptual transformed output before generateBundle replaces the marker
__vitePreload(
  () => import('./CheckoutView-A9c1.js'),
  __VITE_PRELOAD__,
  // Added as a 3rd argument only when base is './' / '' or experimental.renderBuiltUrl is used
  import.meta.url,
);
```

Later, in `generateBundle`, once Rolldown has finalized every chunk and CSS asset, Vite parses each chunk containing `__VITE_PRELOAD__` with `es-module-lexer`. For every dynamic import, it runs `collectPreloadDependencies` to walk transitive dependencies via depth-first search (DFS). Two implementation details stand out in the source:

1. **Owner exclusion and CSS cascade order**: `collectPreloadDependencies` seeds `visited` with `new Set([ownerFileName])` so chunks already loaded by the importer are skipped and cycles never loop. It pushes the JS chunk first, recursively visits `imports`, and appends the chunk's own `css` files last. When the browser appends `<link rel="stylesheet">` tags to `<head>`, the route's own styles land after shared dependency styles, preserving CSS cascade precedence.
2. **Stack-based matching for nested imports**: If you write `import('a').then(() => import('b'))`, the inner import's `__VITE_PRELOAD__` marker appears in the generated code before the outer import's marker. Pairing each import with the next marker in text order would assign `b`'s dependencies to `a` and drop `a`'s CSS to `void 0`. `matchImportsToPreloadMarkers` solves this in one pass with a stack, matching each marker to the innermost still-open dynamic import.

Rather than repeating the same asset URL strings across every dynamic import in a file, `generateBundle` deduplicates them into a compact `__vite__mapDeps` index table prepended to the top of the chunk and replaces each `__VITE_PRELOAD__` marker with `__vite__mapDeps([0, 2, 3])`:

```javascript
// Injected at the top of the emitted chunk by generateBundle
const __vite__mapDeps = (i, m = __vite__mapDeps, d = (m.f || (m.f = [
  "assets/CheckoutView-A9c1.js",
  "assets/payment-sdk-C4e2.js",
  "assets/CheckoutView-D9a1.css"
]))) => i.map((i) => d[i]);
```

At runtime in the browser, calling `__vitePreload(baseModule, deps, importerUrl)` runs the following parallel preload flow:

```mermaid
flowchart TD
    Call["__vitePreload(baseModule, deps)"] --> Check["__VITE_IS_MODERN__ && deps.length > 0"]
    Check -->|"Iterate deps"| Dedup["preloadOnce(seen, href) deduplicates requests"]
    Dedup --> Branch{"Is .css file?"}
    Branch -->|"JS chunk"| LinkJS["Append <link rel='modulepreload'> (non-blocking)"]
    Branch -->|"CSS file"| LinkCSS["Append <link rel='stylesheet'> and await load/error"]
    LinkJS --> RunBase["After allSettled, invoke baseModule()"]
    LinkCSS --> RunBase
    RunBase -->|"On failure"| ErrEvent["window.dispatchEvent('vite:preloadError')"]
```

Reading the actual `preload` helper in `importAnalysisBuild.ts` reveals several subtle production guards that are easy to miss from high-level docs:

- **In-flight deduplication (`preloadOnce`)**: `seen` stores the active Promise keyed by `dep.href`. Concurrent calls for the same URL reuse one `<link>` element instead of appending duplicates. On success, `seen[href]` is set to `undefined` to short-circuit future calls; on error, `delete seen[href]` removes the key so a retry can run later.
- **SSR DOM detection**: Before inserting a `<link>`, Vite scans existing `document.getElementsByTagName('link')` entries into `preloadedHrefs.all` and `preloadedHrefs.styles`. If SSR markup already included the stylesheet or `modulepreload` tag, Vite skips inserting a second copy—unless that CSS URL previously failed and was recorded in `failedCssLinks`.
- **Blocking CSS vs. non-blocking JS**: For JS dependencies, Vite appends `<link rel="modulepreload">` (or `rel="preload"` with `as="script"` if `detectScriptRel()` sees no `modulepreload` support) without returning a Promise, so the browser starts fetching child chunks in parallel right away. For `.css` files, it returns a Promise tied to `load` and `error` events so `baseModule()` waits until stylesheets apply, avoiding a flash of unstyled content (FOUC).
- **CSP nonce forwarding**: If `<meta property="csp-nonce" nonce="...">` exists in the document, Vite reads `cspNonceMeta?.nonce || cspNonceMeta?.getAttribute('nonce')` and copies the nonce onto every dynamically created `<link>` tag.
- **CSS survives `build.modulePreload: false`**: Even if you disable JS preloading via `build.modulePreload: false` or filter dependencies with `modulePreload.resolveDependencies`, `importAnalysisBuild.ts` separates `.css` entries from JS entries so user callbacks can't accidentally drop required stylesheets. And if a dynamic import points to a pure CSS chunk whose empty JS wrapper was stripped (`removedPureCssFilesCache`), Vite rewrites the `import(...)` itself to `Promise.resolve({})` while keeping the `.css` file in the preload list.

---

## 3. Static analysis limits of `dynamicImportVars.ts`

When teams try to load pages, locale bundles, or dashboard widgets dynamically by name, they often reach for template-literal dynamic imports:

```typescript
// Variable path dynamic import
const loadPage = (pageName: string) => import(`./pages/${pageName}.tsx`);
```

Browsers can't bundle an arbitrary runtime string ahead of time, so Vite bridges the gap with `dynamicImportVarsPlugin` in `packages/vite/src/node/plugins/dynamicImportVars.ts`. For bundled builds (`environment.config.isBundled`), Vite delegates to Rolldown's `nativeDynamicImportVarsPlugin`; in unbundled environments such as the dev server, it parses imports with `es-module-lexer` and converts template literals using `dynamicImportToGlob` from `@rollup/plugin-dynamic-import-vars`.

Under the hood, Vite isn't doing runtime filesystem resolution. Whenever it sees a dynamic import whose specifier starts with a backtick (`` ` ``) and doesn't contain `/* @vite-ignore */`, `transformDynamicImport` converts it into a static `import.meta.glob(...)` map wrapped by the virtual module `\0vite/dynamic-import-helper.js`:

```javascript
// Transformed form generated by dynamicImportVarsPlugin
import __variableDynamicImportRuntimeHelper from "\0vite/dynamic-import-helper.js";

const loadPage = (pageName) =>
  __variableDynamicImportRuntimeHelper(
    import.meta.glob("./pages/*.tsx"),
    `./pages/${pageName}.tsx`,
    3, // rawPattern.split('/').length
  );
```

Looking at `dynamicImportHelper` directly explains the exact runtime error developers hit when variable imports fail:

```javascript
// Excerpt from packages/vite/src/node/plugins/dynamicImportVars.ts
const dynamicImportHelper = (glob, path, segs) => {
  const v = glob[path];
  if (v) {
    return typeof v === 'function' ? v() : Promise.resolve(v);
  }
  return new Promise((_, reject) => {
    (typeof queueMicrotask === 'function' ? queueMicrotask : setTimeout)(
      reject.bind(
        null,
        new Error(
          'Unknown variable dynamic import: ' +
            path +
            (path.split('/').length !== segs
              ? '. Note that variables only represent file names one level deep.'
              : ''),
        ),
      ),
    );
  });
};
```

Because the transform compiles down to a bounded glob map, three constraints always apply:

1. **Variables match one directory level deep**: If `pageName` contains a slash such as `'admin/Dashboard'`, `path.split('/').length` won't match `segs`, and the helper rejects with `Unknown variable dynamic import`. To load nested directories, either put the slash in the literal (`import(\`./pages/${dir}/${file}.tsx\`)`) or use `import.meta.glob('./pages/**/*.tsx')` directly.
2. **Start with a relative path (or resolvable alias) and keep an explicit extension**: Passing a bare `import(someVar)` or an overly broad directory prefix either skips transformation or forces the bundler to emit chunks for dozens of unrelated files in that folder, slowing down every build.
3. **Escape hatches use `/* @vite-ignore */`**: If you intentionally load an external ESM URL at runtime, adding `/* @vite-ignore */` matches `hasViteIgnoreRE` so Vite leaves the native `import()` untouched.

For application routers where the set of screens is known ahead of time, an explicit route factory map or a scoped `import.meta.glob` gives you predictable chunk boundaries and strict TypeScript checking without the surprises of variable template imports.

---

## 4. Recovering from post-deploy 404s with `vite:preloadError`

Once you deploy route-based code splitting to production, a failure mode shows up that almost never appears locally. Vite stamps content hashes into chunk filenames (`CheckoutView-A9c1.js`). After a new release goes live, `index.html` points to the new hash (`CheckoutView-B4f9.js`), while any user who already had a browser tab open before the deploy still holds the old entry bundle in memory.

When that user clicks **Checkout**, the browser requests the deleted `CheckoutView-A9c1.js` (or its old CSS file). On static hosts or Nginx setups with SPA fallback (`try_files $uri /index.html`), the server returns `index.html` with a `text/html` MIME type instead of a clean JS file, triggering `Failed to fetch dynamically imported module`. If a stylesheet fails to load, `importAnalysisBuild.ts` saves the element in `failedCssLinks[dep.href]` and rejects with `Unable to preload CSS for ...`.

Vite exposes a dedicated hook for this exact scenario in `handlePreloadError` inside `importAnalysisBuild.ts`:

```javascript
// packages/vite/src/node/plugins/importAnalysisBuild.ts (handlePreloadError)
function handlePreloadError(err) {
  const e = new Event('vite:preloadError', { cancelable: true });
  e.payload = err;
  window.dispatchEvent(e);
  if (!e.defaultPrevented) {
    throw err;
  }
}
```

Inside `__vitePreload`, after `allSettled` resolves, Vite loops through rejected preload results and passes each reason to `handlePreloadError`, then runs `baseModule().catch(handlePreloadError)`. Unless a listener calls `event.preventDefault()`, the original error is rethrown and bubbles up to your React `ErrorBoundary` or `unhandledrejection` handler.

The practical recovery pattern is to reload the page so the browser fetches the latest `index.html` and matching chunk manifest—**guarded by a `sessionStorage` cooldown** so a genuine offline state or CDN outage never traps the tab in an infinite reload loop:

```typescript
// src/utils/preloadRecovery.ts
const RELOAD_GUARD_KEY = 'vite-preload-reload-at';
const RELOAD_COOLDOWN_MS = 10_000;

export function registerPreloadErrorRecovery(): void {
  window.addEventListener('vite:preloadError', (event) => {
    const now = Date.now();
    const lastReload = Number(sessionStorage.getItem(RELOAD_GUARD_KEY) ?? '0');

    // If we already reloaded within 10 seconds, stop looping and let ErrorBoundary render
    if (now - lastReload < RELOAD_COOLDOWN_MS) {
      return;
    }

    event.preventDefault();
    sessionStorage.setItem(RELOAD_GUARD_KEY, String(now));
    window.location.reload();
  });
}
```

Call `registerPreloadErrorRecovery()` at the top of `main.tsx` before mounting React. If the reload succeeds and fetches the new asset graph, the user lands smoothly on the target screen. If the failure repeats within 10 seconds, the listener skips `event.preventDefault()`, letting your `ErrorBoundary` show a clear retry prompt instead of blinking forever.

---

## 5. Route splitting trade-offs and intent-based prefetching

With the preload mechanics and error recovery in place, you can wire up route splitting with `React.lazy()` and `Suspense`. Place the `Suspense` boundary close to the route outlet rather than wrapping the entire application shell, so your navigation bar and frame stay steady during transitions.

```tsx
// src/router/index.tsx
import React, { Suspense, lazy } from 'react';
import { createBrowserRouter } from 'react-router-dom';
import HomeView from '../pages/HomeView'; // Keep the default landing route eager

// Export factories so both React.lazy and intent-based prefetch share them
export const loadProductDetail = () => import('../pages/ProductDetail');
export const loadCheckoutView = () => import('../pages/CheckoutView');
export const loadUserProfile = () => import('../pages/UserProfile');

const ProductDetail = lazy(loadProductDetail);
const CheckoutView = lazy(loadCheckoutView);
const UserProfile = lazy(loadUserProfile);

const RouteFallback: React.FC = () => (
  <div className="route-skeleton" role="status" aria-live="polite">
    Loading page...
  </div>
);

export const router = createBrowserRouter([
  { path: '/', element: <HomeView /> },
  {
    path: '/products/:id',
    element: (
      <Suspense fallback={<RouteFallback />}>
        <ProductDetail />
      </Suspense>
    ),
  },
  {
    path: '/checkout',
    element: (
      <Suspense fallback={<RouteFallback />}>
        <CheckoutView />
      </Suspense>
    ),
  },
  {
    path: '/profile',
    element: (
      <Suspense fallback={<RouteFallback />}>
        <UserProfile />
      </Suspense>
    ),
  },
]);
```

Exporting the factory functions lets you call the exact same `__vitePreload`-wrapped import when a user hovers over or focuses a link. Pointer hover typically gives you a 100–300 ms head start before the click lands, which is often enough for small or warm-cached chunks to finish loading before React even tries to render them.

```typescript
// src/utils/prefetch.ts
type ComponentFactory = () => Promise<unknown>;

const prefetchedSet = new Set<ComponentFactory>();

function shouldSkipPrefetch(): boolean {
  const conn = (navigator as Navigator & {
    connection?: { saveData?: boolean; effectiveType?: string };
  }).connection;
  if (!conn) return false;
  return Boolean(conn.saveData || conn.effectiveType === '2g' || conn.effectiveType === 'slow-2g');
}

export function prefetchComponent(factory: ComponentFactory): void {
  if (prefetchedSet.has(factory) || shouldSkipPrefetch()) {
    return;
  }
  prefetchedSet.add(factory);
  factory().catch((err) => {
    console.warn('[Prefetch] Module prefetch failed:', err);
    prefetchedSet.delete(factory); // Allow a retry if a later attempt happens
  });
}
```

```tsx
// src/components/PrefetchLink.tsx
import React from 'react';
import { Link, LinkProps } from 'react-router-dom';
import { prefetchComponent } from '../utils/prefetch';

interface PrefetchLinkProps extends LinkProps {
  prefetchFactory?: () => Promise<unknown>;
}

export const PrefetchLink: React.FC<PrefetchLinkProps> = ({
  to,
  prefetchFactory,
  children,
  onMouseEnter,
  onFocus,
  ...rest
}) => {
  const trigger = () => {
    if (prefetchFactory) {
      prefetchComponent(prefetchFactory);
    }
  };

  return (
    <Link
      to={to}
      onMouseEnter={(e) => {
        trigger();
        onMouseEnter?.(e);
      }}
      onFocus={(e) => {
        trigger();
        onFocus?.(e);
      }}
      {...rest}
    >
      {children}
    </Link>
  );
};
```

Each loading strategy trades initial bundle size against navigation latency and wasted bandwidth. Use the matrix below to match the strategy to the screen:

| Strategy | Initial bundle impact | Transition latency | Wasted bandwidth risk | Best fit |
| :--- | :--- | :--- | :--- | :--- |
| **Static `import`** | Increases entry graph | 0 ms (immediate) | High for secondary screens | Primary landing route (`HomeView`), shared layout |
| **Route `import()`** | Shrinks entry graph | 1 RTT + parse time | Low (loads on demand) | Heavy secondary routes (checkout, admin, settings) |
| **Hover / Focus prefetch** | Keeps entry small | Low (head start before click) | Low (explicit user intent) | Top nav links and primary CTA buttons |
| **Viewport prefetch** | Keeps entry small | Very low | High if applied to lists | One dominant next-step link per page |
| **Custom `resolveDependencies`** | Fine-grained control | Depends on filter | Controlled | Excluding heavy optional JS preloads on specific routes |

Knowing **when not to split or prefetch** matters just as much. First, don't hide the default landing route (`HomeView`) behind a lazy boundary in a pure client-rendered SPA unless your HTML already preloads it—otherwise the browser pays an extra sequential hop after `index.js` runs just to render the home page. Second, avoid splitting tiny 5–10 kB components or simple modals; extra HTTP requests and chunk runtime boilerplate outweigh the savings. Third, never attach `IntersectionObserver` viewport prefetching to every card in a long product feed, or a single scroll will download dozens of route chunks and recreate the exact bandwidth problem you tried to fix. Checking `navigator.connection.saveData` and skipping prefetch on 2G links keeps mobile users from paying for speculative downloads.

Pair route splitting with a deliberate vendor strategy—covered in [splitting Vite vendor chunks with Rollup manualChunks](/en/posts/vite-rollup-manual-chunks-vendor-splitting/)—so heavy third-party libraries don't get duplicated or dragged back into the wrong chunk.

---

## 6. Verifying build chunks and `modulepreload` headers

After wiring up dynamic imports, inspect the production build output (`pnpm build`) to confirm that each secondary route emitted its own chunk and that Vite generated the expected `__vite__mapDeps` and `modulepreload` directives.

![Terminal showing separate Vite production chunks for home, product, checkout, and profile](/assets/images/2026-09-09/vite-dynamic-import-build-chunks.png)
_Figure 1. Example production build output showing separate chunks for HomeView, ProductDetail, CheckoutView, and UserProfile._

In this sample build, the four routes split into distinct files:

| Route chunk | Raw size | Gzip size | Needed on `/` |
| :--- | :--- | :--- | :--- |
| `HomeView-D1a8.js` | 34.12 kB | 10.45 kB | Yes |
| `ProductDetail-E4b2.js` | 62.40 kB | 18.20 kB | No |
| `CheckoutView-A9c1.js` | 88.15 kB | 25.80 kB | No |
| `UserProfile-F2e7.js` | 41.20 kB | 12.10 kB | No |

You can also inspect `dist/index.html` and the emitted entry chunk directly from the terminal to verify what Vite wired into the preload table:

```bash
# 1. Check modulepreload tags injected into dist/index.html
grep -E '(modulepreload|type="module")' dist/index.html

# 2. Inspect the __vite__mapDeps array injected into the entry chunk
grep -oE '__vite__mapDeps=\([^)]+\).*?\]' dist/assets/index-*.js
```

Next, check the HTTP response headers on the server or CDN that actually serves your built files.

![Terminal checking generated modulepreload links and static asset caching headers](/assets/images/2026-09-09/vite-network-modulepreload-waterfall-terminal.png)
_Figure 2. Example check of generated modulepreload tags in HTML alongside immutable cache headers on a hashed chunk._

Keep one distinction clear here: `vite preview` is a local preview server and doesn't attach production caching headers like `Cache-Control: public, max-age=31536000, immutable` by default. Configure those headers on Nginx, CloudFront, Cloudflare Pages, or whichever web server sits in front of `dist/`:

- `/assets/*`: Set `Cache-Control: public, max-age=31536000, immutable`. Content hashes guarantee a new filename whenever code changes, so browsers can safely serve repeat visits straight from disk cache.
- `/index.html`: Set `Cache-Control: no-cache`. Because `index.html` has no content hash, browsers must revalidate it so they always receive the latest chunk manifest after a deployment.

If a large library still shows up inside your initial entry bundle after splitting routes, run a [Vite bundle visualizer and tree-shaking audit](/en/posts/vite-bundle-visualizer-tree-shaking-audit/) to trace which static import is still pulling it in.

---

## 7. Production pitfalls and deployment checklist

Dynamic imports and `__vitePreload` take little code to enable, but caching headers, deploy pipelines, and browser features interact in ways that can break live sessions if left unchecked.

> **Watch out for four common production traps:**
> 1. **Caching `index.html` with a long `max-age`**: If `index.html` stays cached in the browser or CDN, calling `window.location.reload()` inside `vite:preloadError` reloads the exact same stale HTML and fails again.
> 2. **Reloading without a cooldown guard**: Calling `window.location.reload()` unconditionally on `vite:preloadError` throws offline users or users hitting a brief CDN blip into an endless reload loop.
> 3. **Deleting previous hashed assets immediately on deploy**: Running `aws s3 sync --delete` or wiping old `/assets/*` files during rollout guarantees that active tabs immediately hit 404s. Keeping the previous one or two releases of hashed assets around for a short retention window sharply reduces live preload errors.
> 4. **Browser support for Vite 8 `build.chunkImportMap`**: In `importAnalysisBuild.ts`, `importMetaResolve` relies on `import.meta.resolve` when `chunkImportMap` is enabled, and `preloadHashPlugin` augments chunk hashes for partial import maps. Verify your target browser matrix supports `importmap` and `import.meta.resolve` before turning it on.
{: .prompt-warning }

Before shipping route-based dynamic imports to production, run through these five checks:

1. **Keep the landing path flat**: Verify that `HomeView` isn't stuck behind an unnecessary lazy boundary that adds a sequential hop on `/`.
2. **Audit variable dynamic imports**: Confirm no template-literal `import()` expects multi-level paths, and replace loose variable imports with explicit route factories or scoped `import.meta.glob` maps where possible.
3. **Wire up guarded `vite:preloadError` recovery**: Register the listener with a `sessionStorage` cooldown in `main.tsx`, and test that a repeated failure falls through to your `ErrorBoundary` UI.
4. **Bound prefetching**: Deduplicate prefetch calls with a `Set` and skip speculative fetches when `navigator.connection.saveData` or `2g` is active.
5. **Verify separated cache headers**: Run `curl -I` against your production host to confirm `index.html` returns `no-cache` while hashed `/assets/*` files return `immutable`.

### References

{% linkpreview "https://vite.dev/guide/features.html#preload-directives-generation" %}
{% linkpreview "https://vite.dev/guide/build.html#load-error-handling" %}
{% linkpreview "https://github.com/vitejs/vite/blob/main/packages/vite/src/node/plugins/importAnalysisBuild.ts" %}
{% linkpreview "https://github.com/vitejs/vite/blob/main/packages/vite/src/node/plugins/dynamicImportVars.ts" %}
