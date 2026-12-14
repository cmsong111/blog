---
title: "Opt-in rendering boundaries in Astro Islands and Server Islands"
description: "How Astro 7.5.1 implements custom-element hydration, encrypted server-islands endpoints, and ClientRouter opt-in layers to guide MPA vs. SPA defaults."
date: 2026-12-11 12:00:00 +0900
tags: [vite, ssr, architecture, performance, frontend]
alt_url: /posts/astro-islands-and-server-islands-opt-in-rendering/
mermaid: true
---

> When designing an internal web framework, the first architectural default to lock down is whether every route boots a full SPA runtime or starts as static HTML with opt-in interactivity and dynamic fragments. Examining `astro-island.ts`, `server-islands/endpoint.ts`, and `transitions/router.ts` in `withastro/astro` (`astro@7.5.1`) reveals how Astro builds opt-in rendering boundaries—and when an MPA default is the wrong fit.

> This post references `withastro/astro` (`astro@7.5.1`) source code and the official Astro documentation checked in December 2026.
{: .prompt-info }

## 1. Making zero-JS MPA the default baseline

When platform teams start building an internal web framework, shipping a React SPA template as the standard starting point feels fast and safe. The cost shows up once ten or thirty product teams build on top of it. Pages that are 90% static text and images—internal announcements, engineering documentation, marketing sites, or product detail pages—still ship a full UI framework runtime, a client-side router, global state containers, and the entire shared design system to every browser.

A traditional SPA default turns performance into an **opt-out discipline**. Each product team has to remember route-level code splitting, audit transitive dependencies, and keep heavy chart or date libraries out of shared layouts. One stray `import` in a header component degrades Largest Contentful Paint (LCP) and Interaction to Next Paint (INP) across every route. Even with CI bundle-size gates and periodic cleanup sprints, initial JavaScript payloads creep upward with every release.

Astro flips that cost model on its head. **Any `.astro` component without an explicit directive compiles to static HTML and CSS at build time or on the server, shipping zero bytes of client JavaScript.** Instead of asking product teams to strip overhead back out, the framework requires teams to opt in to runtime cost through three explicit layers:

- **Client interactivity (`client:*`)**: Hydrate only the specific UI components that need browser events or local state—such as search bars, carousels, or interactive charts—as isolated Client Islands.
- **Dynamic server fragments (`server:defer`)**: Keep the outer page shell statically cached on a CDN while deferring personalized blocks—like a logged-in user avatar, role badge, or cart counter—to asynchronous Server Islands.
- **Smooth navigation UX (`<ClientRouter />`)**: Enable View Transitions API page swaps only on routes where full-document reloads feel jarring or where widgets like media players and sidebars must keep their DOM state across navigations.

This boundary connects directly to [how Astro splits four Vite environments and virtual modules](/en/posts/astro-vite-environment-api-and-virtual-modules/). Because the bundler separates `client`, `ssr`, `astro`, and `prerender` graphs at build time, server-only code stays off the browser bundle and only explicitly opted-in island chunks ever reach the client. From an internal platform perspective, the goal isn't a framework that runs fast when developers tune it carefully—it's a default where teams pay runtime cost strictly in proportion to what they opt into.

## 2. The `<astro-island>` custom element and serialization contract

When you place a directive on a UI framework component such as `<Counter client:visible initialCount={5} />`, Astro renders its initial HTML snapshot on the server and wraps that output in a native browser custom element: `<astro-island>`. Reading `packages/runtime/src/internal/server/astro-island.ts` shows that this wrapper acts as a strict contract between server rendering and client hydration, covering module URLs, typed serialization, prototype safety, and slot boundaries.

```html
<!-- Server-generated <astro-island> wrapper in Astro 7.5.1 -->
<astro-island
  uid="Z1b2C3d"
  component-url="/_astro/Counter.hash.js"
  component-export="default"
  renderer-url="/_astro/client.hash.js"
  props='{"initialCount":[0,5],"updatedAt":[3,"2026-12-11T03:00:00.000Z"]}'
  ssr
  client="visible"
  opts='{"name":"Counter","value":{"rootMargin":"200px"}}'
  await-children
>
  <div><button>-</button><span>5</span><button>+</button></div>
  <!--astro:end-->
</astro-island>
```

Each attribute carries a narrow responsibility. `component-url` points to the component's client ESM chunk, and `renderer-url` points to the framework-specific hydrator (for example, React's `hydrateRoot` or Vue's `createSSRApp`). The `ssr` boolean attribute marks an island whose server HTML has not been hydrated yet. Meanwhile, `client` names the directive (`visible`, `idle`, and so on), and `opts` passes directive options such as `rootMargin` or `timeout` as JSON.

The first implementation detail worth studying is **top-down tuple serialization for `props`**. Plain `JSON.stringify` flattens `Date`, `RegExp`, `Map`, `Set`, `BigInt`, `URL`, and typed arrays into strings or drops them outright. Standard `JSON.parse` revivers run bottom-up (from leaf nodes to parents), which makes reconstructing nested rich types error-prone. Astro encodes every value as a `[typeCode, value]` tuple and restores it top-down through `reviveObject` and `reviveTuple`:

```ts
// withastro/astro@7.5.1: packages/runtime/src/internal/server/astro-island.ts (excerpt)
const FORBIDDEN_COMPONENT_EXPORT_KEYS = new Set(['__proto__', 'constructor', 'prototype']);

const propTypes: PropTypeSelector = {
  0: (value) => reviveObject(value),
  1: (value) => reviveArray(value),
  2: (value) => new RegExp(value),
  3: (value) => new Date(value),
  4: (value) => new Map(reviveArray(value)),
  5: (value) => new Set(reviveArray(value)),
  6: (value) => BigInt(value),
  7: (value) => new URL(value),
  8: (value) => new Uint8Array(value),
  9: (value) => new Uint16Array(value),
  10: (value) => new Uint32Array(value),
  11: (value) => Number.POSITIVE_INFINITY * value,
};
```

The second detail is **prototype pollution defense and strict slot scoping**. Because `component-export` supports dotted paths like `Tabs.Panel`, `astro-island.ts` rejects any segment in `FORBIDDEN_COMPONENT_EXPORT_KEYS` (`__proto__`, `constructor`, `prototype`) and checks `Object.hasOwn()` at every traversal step before indexing into the loaded module. When collecting projected child slots (`<astro-slot>` and `<template data-astro-template>`), the island verifies `closest(this.tagName)?.isSameNode(this)` so a parent island never steals slots belonging to a nested child island. Finally, the custom element declares `static observedAttributes = ['props']` and calls `this.hydrate()` inside `attributeChangedCallback()`, giving external code a clean hook to re-hydrate an individual island if its serialized `props` attribute changes.

## 3. `connectedCallback` lifecycle and the five Client Directives

Using a native custom element as the hydration boundary eliminates the need for a global client bootstrapper that walks the document on startup. As soon as the HTML parser inserts `<astro-island>` into the DOM, the browser invokes `connectedCallback()`. Under streaming SSR, however, the opening `<astro-island>` tag can arrive before its server-rendered child markup finishes streaming down the wire.

`AstroIsland.connectedCallback()` handles streaming explicitly. If the element carries `await-children` and `document.readyState` is still `loading`, it does not hydrate immediately. Instead, it attaches a `MutationObserver` watching `childList` until the server's sentinel comment node (`<!--astro:end-->`) appears as `lastChild`, removes that marker, and then proceeds. Because an upstream proxy or HTML minifier might strip comments, it also registers a `DOMContentLoaded` listener as a fallback so the island never stalls indefinitely.

Once children are ready (and any `before-hydration-url` hook has loaded), `start()` invokes `Astro[directive]`. When the directive fires, the island fetches `component-url` and `renderer-url` in parallel with `Promise.all` through `importWithRetry()`. Browsers cache failed ESM fetches inside their module map keyed by URL, so a naive second `import()` of the same URL fails immediately. Astro works around this by waiting 1,000 ms and retrying with a `?astro-retry=<timestamp>` query parameter so the server and browser module map treat it as a fresh request. If hydration still throws, `handleHydrationError()` dispatches a cancelable `astro:hydration-error` custom event and isolates the failure to that island without taking down static content or sibling islands.

Nested islands also enforce top-down ordering inside `hydrate()`. Before mounting, an island checks `this.parentElement?.closest('astro-island[ssr]')`. If an unhydrated ancestor exists, the child waits for the parent's `astro:hydrate` event with `{ once: true }`, hydrates only after the parent completes, removes its own `ssr` attribute, and dispatches `astro:hydrate` for any deeper descendants.

The five built-in directives in `packages/runtime/src/internal/client/*.ts` cover distinct loading triggers:

| Directive | Underlying trigger in `astro@7.5.1` | Initial SSR HTML | Typical internal UI use case |
| :--- | :--- | :--- | :--- |
| `client:load` | Calls `load()` immediately when connected | Included | Above-the-fold search bars, checkout or auth forms needed on first interaction |
| `client:idle` | Uses `window.requestIdleCallback(cb, { timeout })`, falling back to `setTimeout(cb, timeout \|\| 200)` on unsupported browsers | Included | Header notification menus, chat launchers, secondary controls below first-paint priority |
| `client:visible` | Observes `for (const child of el.children)` with `IntersectionObserver` (supporting `rootMargin`) because `<astro-island>` uses `display: contents` | Included | Below-the-fold comment threads, review filters, heavy interactive charts |
| `client:media` | Evaluates `window.matchMedia(query)` immediately; if false, attaches a `{ once: true }` `change` listener | Included | Mobile-only drawer navigation (`(max-width: 768px)`), desktop-only side toolbars |
| `client:only` | Skips server rendering completely and mounts on the client with the declared framework renderer | Omitted | Canvas, WebGL, or `window`-bound internal visualizers that cannot run under SSR |

The `client:visible` implementation highlights a subtle browser quirk that internal framework authors frequently miss. Giving a wrapper custom element `display: contents` keeps it from disturbing CSS Grid or Flex layouts, but it also removes the element's layout box—meaning `IntersectionObserver` never fires if you observe `<astro-island>` itself. Observing `el.children` instead and calling `io.disconnect()` on the first intersection prevents both broken triggers and lingering observer references.

## 4. Server Islands (`server:defer`), virtual manifests, and internal routes

Internal portals and customer-facing storefronts hit the same caching dilemma over and over: 95% of the page is identical for every visitor and belongs in a CDN edge cache, while 5% is user-specific—a profile avatar, permission badge, or cart count. Fetching that 5% from client-side JavaScript drags authentication helpers, data-fetching libraries, and UI bundles back into the browser. Rendering the whole page dynamically with SSR throws away CDN cache hit rates for the static majority.

Astro's **Server Islands (`server:defer`)** split the static shell from dynamic fragments using two coordinated pieces. First, `packages/astro/src/core/server-islands/vite-plugin-server-islands.ts` discovers every deferred component during transform and wires it into a virtual manifest (`virtual:astro:server-island-manifest`):

```ts
// withastro/astro@7.5.1: packages/astro/src/core/server-islands/vite-plugin-server-islands.ts (excerpt)
export const SERVER_ISLAND_MANIFEST = 'virtual:astro:server-island-manifest';
export const RESOLVED_SERVER_ISLAND_MANIFEST = '\0' + SERVER_ISLAND_MANIFEST;

for (const comp of astro.serverComponents) {
  if (!settings.adapter) {
    throw new AstroError(AstroErrorData.NoAdapterInstalledServerIslands);
  }
  const island = serverIslandsState.discover({
    resolvedPath,
    localName: comp.localName,
    specifier: comp.specifier ?? comp.resolvedPath,
    importer: id,
  });
  if (isBuildSsr && !serverIslandsState.hasReferenceId(resolvedPath)) {
    const referenceId = this.emitFile({
      type: 'chunk',
      id: island.specifier,
      importer: island.importer,
      name: island.islandName,
    });
    serverIslandsState.setReferenceId(resolvedPath, referenceId);
  }
}
```

Two practical details stand out in this plugin. First, if a project uses `server:defer` without configuring a server adapter (`settings.adapter`), the plugin fails early at build time with `NoAdapterInstalledServerIslands` rather than deploying broken runtime fetches to static hosting. Second, in dev mode (`configureServer`), when a new server island is discovered, Astro avoids calling a full `env.moduleGraph.invalidateModule()` on the virtual manifest. Instead, it clears only `mod.transformResult = null` (and deletes its ETag). In pre-bundled SSR environments such as Cloudflare, full invalidation cascades across the entire SSR module graph and causes concurrent requests to hit partially initialized modules.

The second piece lives in `packages/astro/src/core/server-islands/endpoint.ts` and `packages/runtime/src/internal/server/render/server-islands.ts`. During setup, `injectServerIslandRoute()` prepends (`unshift`) an internal dynamic route (`origin: 'internal'`, `prerender: false`, defaulting to `/_server-islands/[name]`) to the route manifest. When rendering the main page, Astro outputs only the `slot="fallback"` placeholder markup plus a small inline `<script type="module" data-astro-rerun>` tag, leaving the outer HTML document completely safe for CDN caching.

```mermaid
flowchart TD
    A["Browser Page Request"] --> B["CDN: Static HTML Shell + Fallback"]
    B --> C["Inline Script Fetches /_server-islands/[name]"]
    C --> D["readBodyWithLimit & AES-GCM Decryption"]
    D --> E["SSR Personalized Fragment (Set-Cookie OK)"]
    E --> F["Replace Fallback DOM with Fragment HTML"]
```

Even the transport method between browser and endpoint is tuned for caching. Inside `server-islands.ts`, `isWithinURLLimit()` checks whether the full URL with encrypted `e` (export), `p` (props), and `s` (slots) query parameters stays under **2,048 characters**. If it fits, the browser sends a `GET` request; if it exceeds 2,048 characters, it switches to `POST` with a JSON body. Preferring `GET` lets a server island set `Astro.response.headers.set('Cache-Control', ...)` so private browser caches or edge caches can reuse the fragment response when appropriate. If Content Security Policy (CSP) is enabled, `ServerIslandComponent.initImpl()` also records SHA digests of both the replacer and inline fetch scripts in `extraScriptHashes` so strict CSP headers don't block deferred islands.

## 5. Server Islands security model: AES-GCM, AAD binding, and body limits

If you build an Edge Side Includes (ESI) or fragment endpoint inside your own internal framework, the most dangerous shortcut is accepting plaintext component names, props, or slot HTML from the browser. An endpoint like `/_server-islands/UserBadge?export=default&props={"role":"admin"}` lets any client escalate props, invoke unintended exports from the same module, or inject arbitrary `<script>` markup through forged slot strings.

`packages/astro/src/core/server-islands/endpoint.ts` and `packages/runtime/src/internal/core/encryption.ts` close those attack paths with four layered defenses:

```ts
// withastro/astro@7.5.1: packages/astro/src/core/server-islands/endpoint.ts (excerpt)
const DEFAULT_BODY_SIZE_LIMIT = 1024 * 1024; // 1MB

const body = await readBodyWithLimit(request, bodySizeLimit);
const data = JSON.parse(new TextDecoder().decode(body));
if (Object.hasOwn(data, 'slots') && typeof data.slots === 'object') {
  return badRequest('Plaintext slots are not allowed. Slots must be encrypted.');
}
if (Object.hasOwn(data, 'componentExport') && typeof data.componentExport === 'string') {
  return badRequest('Plaintext componentExport is not allowed. componentExport must be encrypted.');
}

componentExport = await decryptString(key, data.encryptedComponentExport, `export:${componentId}`);
const propString = await decryptString(key, encryptedProps, `props:${componentId}`);
const slotsString = await decryptString(key, encryptedSlots, `slots:${componentId}`);
```

Here is what each defense guarantees in production:

1. **256-bit Web Crypto AES-GCM encryption**: `encryption.ts` encrypts payloads using `crypto.subtle` with 256-bit `AES-GCM` and a fresh 12-byte random IV (prefixed as 24 uppercase hex characters before the Base64 ciphertext). Because AES-GCM is authenticated encryption, modifying a single bit invalidates the authentication tag, causing `decryptString()` to fail and the endpoint to return HTTP `400`.
2. **Context binding via AAD (`additionalData`)**: Every encrypt/decrypt call passes an authenticated context string—`export:${componentId}`, `props:${componentId}`, or `slots:${componentId}`—as AES-GCM `additionalData`. Even though AAD is not stored in the ciphertext, both sides must supply the exact same string. That stops an attacker from copying a valid `encryptedProps` blob from one island and replaying it into `encryptedSlots` or into a different island's endpoint.
3. **Streaming body-size cap (`readBodyWithLimit`)**: `packages/astro/src/core/request-body.ts` first checks `Content-Length` for early rejection against the 1 MB default (`security.serverIslandBodySizeLimit`), then reads `request.body.getReader()` chunk by chunk while tracking cumulative bytes. If a client sends an oversized chunked-transfer body without `Content-Length`, `BodySizeLimitError` aborts the read before memory spikes and returns HTTP `413`. Non-`GET`/`POST` methods return HTTP `405`, and plaintext `slots` or `componentExport` fields in `POST` payloads fail immediately with HTTP `400`.
4. **Crawler isolation and header propagation**: The endpoint sets `X-Robots-Tag: noindex` on every response so search engines never index raw fragment URLs. It also wraps Astro components with `Component.propagation = 'self'` and sets `result._metadata.routeHasPropagation = true`, forcing the streaming runtime to await the island before flushing response headers. That allows a deferred server island to issue `Set-Cookie` headers or register head assets for async slots without hitting "headers already sent" failures.

> Warning: In Kubernetes or multi-instance deployments, you must inject the same **`ASTRO_KEY`** environment variable across your build pipeline and every server replica. Without a fixed key, each build generates a fresh ephemeral key; during rolling deployments, cached static HTML shells from the previous release will fail decryption with HTTP `400` when they hit new pods. Astro also tracks `hashCryptoKey()` (a SHA-256 hex digest) so incremental build caches invalidate cleanly whenever you rotate `ASTRO_KEY`.
{: .prompt-warning }

## 6. Bridging MPA navigation gaps with `<ClientRouter />`

Even when teams love zero-JS initial loads, the first complaint against an MPA default is page navigation UX. Full-document reloads cause visible flashes, reset sidebar scroll positions, interrupt playing audio or video elements, and wipe transient client state on every link click.

Rather than abandoning MPA defaults for a permanent SPA shell, Astro offers `<ClientRouter />` (replacing the older `<ViewTransitions />`) as a third opt-in layer. Dropping `<ClientRouter />` into a layout `<head>` activates `packages/astro/src/transitions/router.ts`, which intercepts link clicks and `popstate` events, fetches the next document's HTML, and swaps the DOM through the browser's View Transitions API (`document.startViewTransition`).

Under the hood, `router.ts` solves several hard problems that ad-hoc `fetch` + `innerHTML` routers get wrong:

- **Directional history and scroll restoration**: The browser's History API doesn't tell you whether a `popstate` event moved backward or forward. `router.ts` increments a `currentHistoryIndex` stored in history state to set `data-astro-transition` direction attributes, and tracks `scrollX`/`scrollY` per history entry so back navigation restores the exact scroll position.
- **Screen-reader route announcements**: Without full page reloads, assistive technologies can miss client-side route changes. `announce()` appends an `.astro-route-announcer` element with `aria-live="assertive"` and `aria-atomic="true"`, then writes `document.title` (or the first `<h1>` text) after a 60 ms delay so screen readers reliably announce the new page.
- **Persisted islands (`transition:persist`) and safe unmounting**: Tagging a component such as a global audio player or live search widget with `transition:persist` (`data-astro-transition-persist`) moves the existing DOM node into the incoming document during `doSwap`. Because `AstroIsland.disconnectedCallback()` listens for `astro:after-swap` (`{ once: true }`) and checks `if (!this.isConnected)` before firing `astro:unmount`, persisted islands keep their mounted component instance and internal state intact across navigations.

`<ClientRouter />` also composes cleanly with Server Islands. Because each deferred fragment's inline fetch script carries `data-astro-rerun`, the router re-executes those scripts right after swapping in the new static HTML shell, letting `server:defer` fragments stream in asynchronously on the target page. The main operational caveat is that once `<ClientRouter />` is active, your global JS context persists across navigations—so any `window` or `document` event listeners registered in plain `<script>` tags need cleanup on `astro:before-swap` and setup on `astro:page-load` to avoid leaking handlers.

## 7. Choosing MPA vs. SPA defaults for internal workloads

Islands architecture and opt-in rendering boundaries solve real bundle-bloat problems, but they aren't the right default for every engineering organization. Pick your internal framework's baseline according to the actual distribution of apps your teams ship and maintain.

| Dimension | Zero-JS MPA + Islands default | Traditional SPA default |
| :--- | :--- | :--- |
| **Best-fit internal workloads** | Company portals, engineering docs, wikis, marketing sites, customer storefronts | Dense back-office admin tools, real-time ops consoles, canvas or collaborative editors |
| **Cross-page client state** | Resets on navigation unless carried via URL, cookies, storage, or `transition:persist` | Lives continuously in memory across routes (Zustand, TanStack Query caches, etc.) |
| **Initial bundle & Core Web Vitals** | Zero JS by default; fast first paint and strong SEO without ongoing tuning | Upfront runtime and hydration cost; requires active route splitting and bundle budgets |
| **CDN caching + personalization** | Static HTML shell stays CDN-cached while `server:defer` handles user-specific slices | Static app shell fetches APIs on the client, or full-page SSR complicates edge caching |
| **Team ergonomics & learning curve** | Developers must reason about server/client serialization boundaries (`props`, `client:*`) | Unified component and state model inside a single UI framework (React/Vue) |

> Warning: If 80% of your company's web apps are dense internal back-office dashboards—where dozens of filters, sortable tables, multi-step modals, and live WebSocket streams share state on one screen—don't force a zero-JS MPA default. Teams will end up slapping `client:load` onto almost every component and bolting on cross-island state stores (like Nano Stores), creating more complexity than a straightforward SPA. Reserve MPA-first defaults for content-heavy portals, docs, and customer-facing pages.
{: .prompt-warning }

If your platform team serves both workloads, maintaining **two opinionated presets** beats forcing one model onto everyone: a zero-JS MPA preset with opt-in islands for portals, docs, and public storefronts, paired with an SPA preset built around [Vite route-level dynamic import code splitting](/en/posts/vite-dynamic-import-route-splitting/) and a shared API client for state-heavy back-office apps.

Before introducing opt-in rendering boundaries into an internal framework, verify these five items:

- [ ] Have you classified your organization's actual apps into content/portal workloads vs. state-heavy back-office workloads?
- [ ] For partial hydration, have you standardized a custom-element wrapper, top-down typed prop serialization, and child-observing `IntersectionObserver` triggers (`display: contents`)?
- [ ] For deferred server fragments, do you encrypt `props`, `slots`, and `componentExport` with AES-GCM + AAD context binding and enforce streaming body limits (`readBodyWithLimit`)?
- [ ] In multi-instance and rolling-deploy environments, is your fragment encryption key (`ASTRO_KEY` equivalent) managed centrally with a cache-invalidation path for key rotation?
- [ ] For routes that need smooth transitions or persisted widgets, do you provide an opt-in router (`<ClientRouter />` / `transition:persist`) alongside clear lifecycle rules for cleaning up global event listeners?

### References

{% linkpreview "https://github.com/withastro/astro/blob/astro%407.5.1/packages/astro/src/core/server-islands/endpoint.ts" %}

{% linkpreview "https://github.com/withastro/astro/blob/astro%407.5.1/packages/astro/src/core/server-islands/vite-plugin-server-islands.ts" %}

{% linkpreview "https://docs.astro.build/en/concepts/islands/" %}

{% linkpreview "https://docs.astro.build/en/guides/server-islands/" %}
