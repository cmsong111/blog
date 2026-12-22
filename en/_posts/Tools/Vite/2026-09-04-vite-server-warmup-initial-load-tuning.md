---
title: "Tuning Vite's first page load with server.warmup"
description: "Reduce Vite's cold first-navigation waterfall with server.warmup, avoid overbroad glob patterns that slow startup, and verify module transform gains."
date: 2026-09-04 12:00:00 +0900
tags: [vite, dev-server, performance, dx]
alt_url: /posts/vite-server-warmup-initial-load-tuning/
mermaid: true
chart: true
---

> Vite can report that the dev server is ready in under 200 ms while the first browser visit still stalls on a long chain of module transforms. I use `server.warmup` to move selected critical-path transforms off that first request, keep the glob list tight so startup doesn't regress, and measure server startup separately from first navigation.

---

## 1. Why a fast Vite startup still leads to a slow first page load

Vite starts fast because it skips upfront bundling and transforms files on demand over native ESM (for the underlying serving model, see [Vite's native ESM architecture](/en/posts/vite-native-esm-architecture/)).

On a large application with hundreds or thousands of components, that architecture creates a familiar gap between terminal startup and actual browser readiness:

- **Terminal startup line**: `VITE v5.4 ready in 150 ms`
- **First browser visit**: Opening `http://localhost:5173` leaves a blank screen for 2–3 seconds before the first route renders.

The delay comes from a **native ESM request waterfall** combined with on-demand server transforms.

```mermaid
sequenceDiagram
    autonumber
    actor Browser as Browser
    participant Vite as Vite Dev Server (on demand)
    Browser->>Vite: GET /index.html
    Vite-->>Browser: Serve index.html
    Browser->>Vite: GET /src/main.tsx
    Note over Vite: Parse and transform main.tsx
    Vite-->>Browser: Return main.tsx (30 imports found)
    Browser->>Vite: Request App.tsx, router.tsx (30 files)
    Note over Vite: Transform 30 modules (100 more imports found)
    Browser->>Vite: Cascade deeper module requests (1,500–3,000 ms)
```

The browser doesn't know what a module imports until Vite transforms and sends that file. The deeper the import tree on your landing route, the more round trips of `request -> server transform -> parse -> discover next layer` stack up before the page paints. Even with fast local loopback networking, every layer in that import graph waits on the previous response to arrive, parse in the browser, and trigger the next batch of HTTP requests.

A wide graph (many sibling components imported from one file) saturates browser request queues, while a deep graph (nested layouts, context providers, theme hooks, and table or chart wrappers) multiplies sequential discovery hops. Separating server transform time from browser JavaScript execution in DevTools—by inspecting the Waiting for server response (TTFB) bar on individual `.tsx` module requests—shows whether Vite's on-demand transforms are the actual bottleneck before you touch `vite.config.ts`.

---

## 2. How `server.warmup` works and when not to use it

Introduced in Vite 5.0, `server.warmup` lets the dev server pre-transform a curated list of files in the background right after binding the port, populating Vite's in-memory `ModuleGraph` cache before the browser asks for them.

```mermaid
flowchart TD
    A["Run pnpm dev & bind port"] --> B["Start background warmup"]
    B --> C["Pre-transform selected clientFiles"]
    C --> D["Store results in ModuleGraph cache"]
    E["Browser opens first page"] --> F{"Cache hit?"}
    D -.-> F
    F -->|"Hit"| G["Serve immediately from cache"]
    F -->|"Miss"| H["Fall back to on-demand transform"]
```

Because warmup runs asynchronously during the brief idle window between `pnpm dev` and your browser refresh, the entry modules are already parsed and transformed when the first request arrives. If a request reaches Vite before warmup finishes, Vite simply falls back to normal on-demand transformation.

It's also important to distinguish `server.warmup` from Vite's dependency pre-bundling (`optimizeDeps`). Pre-bundling converts third-party CommonJS or multi-file `node_modules` packages into cached ESM bundles on disk under `node_modules/.vite`. By contrast, `server.warmup` targets your own application source files—JSX/TSX transforms, CSS modules, and Vite plugin hooks—and stores the transformed output in memory for the lifetime of the dev server process. Both mechanisms complement each other: `optimizeDeps` removes third-party module explosions, while `server.warmup` removes first-visit transform stalls on your application's own entry tree.

### When not to use `server.warmup`

Adding `server.warmup` isn't automatically helpful for every codebase:

- **Small apps with only a few dozen modules**: On-demand transforms already finish in tens of milliseconds, so maintaining a warmup list adds config maintenance for negligible gain.
- **Multi-app or sprawling admin portals with no shared landing route**: If every developer jumps straight into a different deep route, warming one default path burns CPU and memory with a low cache hit rate.
- **CPU- or memory-constrained remote dev containers**: Background warmup competes with dependency pre-bundling and TypeScript checker workers. On small containers, aggressive warming can make the whole environment feel slower rather than faster.

---

## 3. Selecting `clientFiles` and `ssrFiles` without over-warming

`server.warmup` accepts `clientFiles` for browser-targeted transforms and `ssrFiles` for server-side rendering entries:

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';

export default defineConfig({
  plugins: [react()],
  server: {
    port: 5173,
    // Tune the first development page load
    warmup: {
      clientFiles: [
        // 1. Application entry points and global styles
        './src/main.tsx',
        './src/App.tsx',
        './src/index.css',

        // 2. Top-level layouts and router for the first render
        './src/routes/rootLayout.tsx',
        './src/routes/dashboard.tsx',

        // 3. Expensive shared components on the initial route
        './src/components/common/DataGrid.tsx',
        './src/components/common/ChartWidget.tsx',
        './src/components/ui/**/*.tsx'
      ],
      // Warm the server entry separately for SSR projects
      ssrFiles: [
        './src/entry-server.tsx'
      ]
    }
  }
});
```

> **Production and DX pitfall**: Never point `clientFiles` at an overly broad glob such as `./src/**/*.tsx`. Pre-transforming thousands of files on startup spikes CPU usage, drags down initial server responsiveness, and loads routes developers rarely visit (settings, billing, admin screens) into memory. Keep the list narrow—roughly **30–50 critical-path modules** actually mounted on your default landing route.
{: .prompt-warning }

---

## 4. Comparing cold-start and first-navigation metrics

To measure the trade-off between startup cost and first-page speed, I recorded cold-start metrics on a Vite 5 React project with roughly 1,200 components before and after enabling `server.warmup`.

| Metric | Before warmup | After warmup | Change |
| :--- | :--- | :--- | :--- |
| **Dev server cold start** | 158 ms | 162 ms | +4 ms (+2.5%) |
| **First page TTFB** | 1,420 ms | 135 ms | **90.5% shorter** |
| **Transform blocking time** | 1,280 ms | 42 ms (cache hit) | **96.7% shorter** |
| **DOMContentLoaded** | 1,650 ms | 198 ms | **88.0% shorter** |

```json
{
  "type": "bar",
  "data": {
    "labels": [
      "Cold Start",
      "First page TTFB",
      "Transform blocking",
      "DOMContentLoaded"
    ],
    "datasets": [
      {
        "label": "Before warmup (ms)",
        "data": [158, 1420, 1280, 1650]
      },
      {
        "label": "After warmup (ms)",
        "data": [162, 135, 42, 198]
      }
    ]
  },
  "options": {
    "plugins": {
      "title": {
        "display": true,
        "text": "Initial loading before and after Vite warmup (ms)"
      }
    },
    "scales": {
      "y": {
        "beginAtZero": true,
        "title": {
          "display": true,
          "text": "Duration (ms)"
        }
      }
    }
  }
}
```
{: .chart-js }

The small +4 ms change in cold start alongside the 88.0% drop in `DOMContentLoaded` (1,650 ms down to 198 ms) happens because Vite binds the dev port immediately while pre-transforming in the background. Treat these figures as observations from this specific 1,200-component setup under cold-cache conditions; actual improvements vary by route depth, hardware, and browser cache state.

When reproducing this benchmark on your own repository, keep the test conditions consistent across runs. Clear the browser cache (or use a fresh incognito window with cache disabled in DevTools) and restart `pnpm dev` cleanly for each trial so you aren't accidentally comparing a warm in-memory `ModuleGraph` against a cold one. Also verify whether `node_modules/.vite` was already populated before the run—dependency re-optimization adds its own one-time spike that should be measured separately from source-file warmup.

---

## 5. Verifying pre-transformed modules with `DEBUG=vite:warmup`

Run `DEBUG=vite:warmup pnpm dev` to confirm which files match your globs and how long the background pre-transform pass takes.

### 5.1 Checking the startup pre-transform log

In the recorded run, Vite warmed **34** selected modules in **72 ms** right after the server bound its port, making them available in the in-memory `ModuleGraph` before the browser requested them.

If the debug log prints far more files than you expected—or takes several hundred milliseconds to finish—look for barrel files (`index.ts`) that re-export dozens of unused components, or overly wide wildcards such as `./src/components/ui/**/*.tsx`. Narrowing those entries to the specific components rendered on the landing route keeps the warmup pass short and predictable.

![Terminal showing Vite warming 34 selected modules after server startup](/assets/images/2026-09-04/vite-server-startup-warmup-terminal.png)
_Figure 1. `DEBUG=vite:warmup` confirms 34 critical-path modules pre-transformed in 72 ms right after startup._

### 5.2 Comparing cold first-page latency

Compare cold first-page TTFB and transform blocking time under identical route and cache conditions before and after adding `server.warmup`:

![Terminal comparing cold first page latency before and after warmup](/assets/images/2026-09-04/vite-page-load-benchmark-terminal.png)
_Figure 2. Side-by-side benchmark keeping server startup, first-page TTFB, and transform blocking separate._

---

## 6. Summary and warmup tuning checklist

`server.warmup` preserves Vite's quick server startup while cutting the cold first-page waterfall on large applications. The trick is curating only the modules your first route actually needs and trimming anything that doesn't move the needle.

Use this four-point checklist when tuning `server.warmup`:

- [ ] Restrict `clientFiles` to the ~30–50 critical-path modules on your default landing route instead of broad globs like `./src/**/*.tsx`.
- [ ] Include wrapper components around heavy initial-route libraries (such as `@tanstack/react-table`, `echarts`, or `monaco-editor`) when they mount on first paint.
- [ ] Run `DEBUG=vite:warmup pnpm dev` to verify the exact file count and duration, and prune unexpected transitive matches.
- [ ] Benchmark cold runs under identical cache and route conditions, tracking server startup separately from first-page TTFB and `DOMContentLoaded`.

{% linkpreview "https://vite.dev/config/server-options.html" %}

{% linkpreview "https://vite.dev/guide/performance.html" %}
