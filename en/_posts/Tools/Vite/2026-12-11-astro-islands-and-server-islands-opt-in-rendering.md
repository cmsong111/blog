---
title: "Opt-in rendering boundaries in Astro Islands and Server Islands"
description: "An analysis of Astro's custom-element hydration, encrypted server-islands endpoints, and ClientRouter opt-in layers to guide MPA vs. SPA defaults."
date: 2026-12-11 12:00:00 +0900
tags: [vite, ssr, architecture, performance, frontend]
alt_url: /posts/astro-islands-and-server-islands-opt-in-rendering/
mermaid: true
---

> One of the first architectural defaults an internal web framework must choose is whether every route boots a full SPA runtime or starts as static HTML with opt-in interactivity. Examining Astro's `<astro-island>` wrapper and `server-islands/endpoint.ts` shows how to design clean opt-in rendering boundaries—and when not to use them.

> This post references `withastro/astro` (`astro@7.5.1`) and the official Astro documentation checked in December 2026.
{: .prompt-info }

## 1. Making zero-JS MPA the default baseline

Conventional SPA frameworks ship a client router, state container, and full UI runtime even on pages made mostly of text and images. As more product teams adopt an internal SPA framework, bundle budgets erode and every team ends up fighting LCP and TTI regressions on its own.

Astro flips that default. **Any component without a directive compiles to static HTML and CSS on the server and ships zero bytes of client JavaScript.** Dynamic behavior enters through three explicit opt-in layers:

- **Client interactivity**: `client:*` directives (Client Islands)
- **Personalized server fragments inside cached pages**: `server:defer` (Server Islands)
- **Animated page navigation**: `<ClientRouter />` (View Transitions API)

Instead of asking developers to opt *out* of overhead, teams pay runtime cost only where they explicitly opt *in*.

## 2. Partial hydration via the `<astro-island>` custom element

When you annotate a framework component such as `<Counter client:visible />`, Astro renders its initial HTML snapshot on the server and wraps it in a native `<astro-island>` custom element:

```html
<!-- Server-generated <astro-island> wrapper structure -->
<astro-island
  uid="Z1b2C3d"
  component-url="/_astro/Counter.hash.js"
  component-export="default"
  renderer-url="/_astro/client.hash.js"
  props='{"initialCount":[0,5]}'
  opts='{"name":"Counter","client":"visible"}'
>
  <div><button>-</button><span>5</span><button>+</button></div>
</astro-island>
```

Using a native custom element as the hydration boundary offers two practical advantages for framework authors:

1. **Standard DOM lifecycle**: The browser calls `connectedCallback()` automatically when `<astro-island>` enters the DOM, removing the need for a monolithic client bootstrapper.
2. **Isolated lazy triggers**: Each island evaluates its own trigger—`client:load`, `client:idle` (`requestIdleCallback`), `client:visible` (`IntersectionObserver`), `client:media` (`window.matchMedia`), or `client:only`—and dynamically calls `import()` on both `component-url` and `renderer-url` only when triggered.

Because islands hydrate independently, a slow or failing widget never blocks static markup or sibling islands.

## 3. Server Islands (`server:defer`) and encrypted fragment endpoints

Internal portals and storefronts frequently need a CDN-cached static page shell combined with a small personalized block such as a user avatar or cart badge. Fetching from client JS adds bundle weight and browser auth logic; switching the whole page to SSR sacrifices CDN caching.

Astro's **Server Islands (`server:defer`)** solve this with an internal dynamic route in `packages/astro/src/core/server-islands/endpoint.ts`:

```ts
// withastro/astro: packages/astro/src/core/server-islands/endpoint.ts (excerpt)
export const SERVER_ISLAND_COMPONENT = '_server-islands.astro';

export function getServerIslandRoute(prefix: string) {
  return `${prefix}[name]`;
}

export function injectServerIslandRoute(config: ConfigFields, routeManifest: RoutesList) {
  routeManifest.routes.unshift(getServerIslandRouteData(config));
}

export type RenderOptions = {
  encryptedComponentExport: string;
  encryptedProps: string;
  encryptedSlots: string;
};
```

Here is how a deferred fragment flows end to end:

1. At build/setup time, `injectServerIslandRoute()` prepends an internal dynamic route (`origin: 'internal'`, `prerender: false`, `${prefix}[name]`) to the route manifest.
2. The main HTML response ships only the `slot="fallback"` placeholder and a small fetch snippet, so the outer page stays CDN-cacheable.
3. When the browser requests the fragment endpoint, the server enforces a payload cap via `readBodyWithLimit()` (mitigating oversized-body DoS), decrypts `encryptedComponentExport`, `encryptedProps`, and `encryptedSlots` with `decryptString()`, renders the component, and returns the HTML fragment.

```mermaid
flowchart TD
    A["Browser Page Request"] --> B["CDN Returns Static HTML Shell + Fallback"]
    B --> C["Async Fetch: /_server-islands/[name]"]
    C --> D["readBodyWithLimit & Decrypt Props/Slots"]
    D --> E["Server-Render Personalized Fragment"]
    E --> F["Swap Fallback DOM with Fragment HTML"]
```

If you implement fragment endpoints in an internal framework, encrypting serialized props and export identifiers with a server key—and enforcing strict body size limits—prevents clients from tampering with server component inputs.

## 4. Bridging MPA navigation gaps with `<ClientRouter />`

The main complaint against MPAs is full-document reloads: screens flash and transient UI state (such as a sidebar scroll position or audio player) resets. Astro addresses this as an opt-in layer through `<ClientRouter />` (replacing the older `<ViewTransitions />`).

- Adding `<ClientRouter />` to a layout `<head>` intercepts navigations, fetches the target HTML, and swaps the DOM using the browser's View Transitions API.
- Developers can opt into element morphing (`transition:name`) or keep specific islands mounted across navigations (`transition:persist`).
- Combined with Server Islands, the outer shell transitions immediately while `server:defer` fragments resolve asynchronously.

## 5. Choosing MPA vs. SPA defaults for internal workloads

Islands architecture is not the right default for every company. Base the default on the workload most of your teams ship.

| Dimension | Zero-JS MPA + Islands default | Traditional SPA default |
| :--- | :--- | :--- |
| **Best-fit internal apps** | Portals, internal docs, marketing sites, storefronts | State-heavy admin dashboards, collaborative editors, live ops consoles |
| **Cross-page state** | Resets on navigation unless persisted via cookies, storage, or `transition:persist` | Persistent in-memory global stores (Zustand/Redux) |
| **Initial bundle & SEO** | Zero JS by default; fast first paint out of the box | Larger initial payload; requires active route-splitting discipline |

> Warning: If 80% of your company's web apps are dense internal back-office dashboards where every table, filter, and modal shares live client state, forcing a zero-JS MPA default pushes teams to slap `client:load` onto everything and adds friction. Reserve MPA-first defaults for content-heavy portals, docs, and customer-facing storefronts.
{: .prompt-warning }

Before adopting opt-in rendering layers in an internal framework, check these four items:

- [ ] Have you confirmed whether your primary internal workload is content/portal-driven or state-heavy SPA?
- [ ] If adopting partial hydration, have you standardized a custom-element wrapper and lazy triggers (`visible`, `idle`)?
- [ ] For deferred server fragments, do you encrypt serialized props with a server key and cap request body sizes?
- [ ] Do you offer an opt-in transition layer (like `<ClientRouter />`) for routes that need smooth navigation or persisted widgets?

### References

{% linkpreview "https://github.com/withastro/astro/blob/main/packages/astro/src/core/server-islands/endpoint.ts" %}

{% linkpreview "https://docs.astro.build/en/concepts/islands/" %}

{% linkpreview "https://docs.astro.build/en/guides/server-islands/" %}
