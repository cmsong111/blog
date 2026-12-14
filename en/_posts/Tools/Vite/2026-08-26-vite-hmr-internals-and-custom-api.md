---
title: "Vite HMR module graph propagation and import.meta.hot API"
description: "Trace Vite v8.4.3 HMR from chokidar events and EnvironmentModuleGraph invalidation through propagateUpdate, WebSocket payloads, and import.meta.hot."
date: 2026-08-26 12:00:00 +0900
tags: [vite, dev-server, websocket, dx]
alt_url: /posts/vite-hmr-internals-and-custom-api/
mermaid: true
---

> Vite's Hot Module Replacement (HMR) skips full re-bundling on file edits by invalidating affected nodes in its module graph, walking importers to the nearest accepting boundary, and pushing a targeted payload over WebSocket. Here is how that pipeline works in `vitejs/vite` v8.4.3 and how to use `import.meta.hot` safely for state, cleanup, and custom dev events.

> All source references in this post come from `vitejs/vite` `v8.4.3` (`packages/vite/src/node/server/hmr.ts`, `moduleGraph.ts`, `environment.ts`, `ws.ts`, `client/client.ts`, and `shared/hmr.ts`).
{: .prompt-info }

---

## 1. How Vite ESM HMR differs from bundler-based HMR

Traditional bundler dev servers assemble an entire application into in-memory chunks before serving anything to the browser. Editing a single file forces the bundler to re-walk the dependency tree and rebuild every affected chunk. Once a codebase grows to thousands of modules, that loop stretches to several seconds, especially when you touch a shared utility or design-system entry point near the bottom of the graph.

Vite skips upfront bundling by serving native ES Modules (ESM) during development. As I covered in [Vite's native ESM architecture](/en/posts/vite-native-esm-architecture/), the server transforms a module only when the browser requests it and tracks edges in an in-memory module graph. On a file edit, Vite invalidates the modified node, walks up its `importers` set until it hits an accepting boundary, and tells the browser to fetch only that boundary over ESM. Update latency therefore scales with the graph depth from the edited file to its boundary rather than the repository's total module count.

In `vitejs/vite` v8.4.3, one HMR cycle moves through six stages. `chokidar` detects a file event and passes the normalized path to `handleHMRUpdate`, which filters config restarts and runs each environment's `hotUpdate` plugin hooks. Next, `updateModules` pairs `propagateUpdate` boundary discovery with `EnvironmentModuleGraph.invalidateModule` cache eviction. Finally, `NormalizedHotChannel` sends a payload over WebSocket (`hot.send`), and `/@vite/client` with `HMRClient` runs `dispose` callbacks before fetching the replacement module through a dynamic `import()`.

```mermaid
flowchart TD
    Watch["chokidar detects file change"] --> Hook["handleHMRUpdate and hotUpdate hooks"]
    Hook --> Graph["EnvironmentModuleGraph invalidation"]
    Graph --> Prop["propagateUpdate boundary search"]
    Prop -->|"Boundary found"| Ws["hot.send WebSocket update"]
    Prop -->|"Root reached / dead end"| Reload["Send full-reload payload"]
    Ws --> Client["HMRClient dispose then dynamic import"]
```

Framework plugins such as React Fast Refresh and Vue SFC wire component boundaries automatically, so ordinary component edits rarely need manual HMR hooks. You reach for the raw `import.meta.hot` API once you maintain code outside framework components—module-scoped timers, WebSocket clients, vanilla stores, or dev tooling that exchanges events with the Vite server and must clean up side effects or preserve state across module replacements.

---

## 2. From chokidar file events to environment module invalidation

File watching begins in `packages/vite/src/node/server/index.ts`. Unless `server.watch` is `null`, `createServer` starts `chokidar.watch` on the project root, `config.configFileDependencies`, and active mode `.env` files. On modification, `onFileChange` normalizes the path, triggers every environment's `pluginContainer.watchChange`, clears stale entries via `environment.moduleGraph.onFileChange(file)`, and calls `handleHMRUpdate('update', file, server)`. File creation and deletion go through `onFileAddUnlink`, where unlinking invokes `onFileDelete` to remove that node from each imported child's `importers` set.

Inside `packages/vite/src/node/server/hmr.ts`, `handleHMRUpdate` resolves three fast paths before walking the graph:

1. **Config and `.env` edits**: Changes to `vite.config.*`, config dependencies, or active `.env` files trigger `restartServerWithUrls(server)` because partial hot swapping isn't safe.
2. **Client runtime edits**: Edits inside Vite's client directory (`normalizedClientDir`) send `full-reload` to every environment and return.
3. **Empty-buffer read race**: `contextMeta.read` calls `readModifiedFile` instead of raw `fs.readFile`. When editors or Vue SFC saves emit an event before flushing bytes (`vitejs/vite#610`), `readModifiedFile` polls `mtimeMs` up to 10 times at 10 ms intervals before re-reading.

Under Vite v8.4.3's **Environment API**, each `DevEnvironment` in `server.environments` (`client`, `ssr`, or custom runtimes) owns its own `EnvironmentModuleGraph` and `hot` channel. `handleHMRUpdate` gathers nodes per environment via `getModulesByFile(file)`. For `create` events, it also merges `_hasResolveFailedErrorModules` so broken imports recover immediately once a missing file appears. Plugins sorted by `order: 'pre' | 'post'` run their `hotUpdate` hooks (legacy `handleHotUpdate` remains only for `client` `update` events with a `removePluginHookHandleHotUpdate` deprecation warning), and `hotUpdateEnvironments` executes `hmr(environment)` across all environments in parallel via `Promise.all`. See [my Vite plugin lifecycle hooks overview](/en/posts/vite-plugin-lifecycle-hooks-overview/) for the broader hook sequence.

`EnvironmentModuleGraph` (`packages/vite/src/node/server/moduleGraph.ts`) indexes each `EnvironmentModuleNode` across four maps: `urlToModuleMap`, `idToModuleMap`, `etagToModuleMap` (HTTP 304 fast path), and `fileToModulesMap` (mapping one physical file to multiple query variants like `?raw`, `?url`, or SFC blocks).

A key optimization in `invalidateModule` is **hard vs. soft invalidation**. The edited module receives `invalidationState = 'HARD_INVALIDATED'`, dropping its `transformResult` and ETag so the next request re-transforms it from scratch. Upstream JS importers that statically import it (`importer.staticImportedUrls?.has(mod.url)` and `importer.type === 'js'`) get `softInvalidate = true`, keeping their prior `transformResult` in `invalidationState`. On the next `transformRequest`, Vite rewrites only their `?t=` import timestamps without re-parsing the upstream file. Direct CSS files and non-static watched/glob dependencies stay hard-invalidated because their output can change directly.

---

## 3. Boundary search in propagateUpdate and circular import guards

Vite knows which modules accept updates ahead of time because `packages/vite/src/node/plugins/importAnalysis.ts` inspects every transformed JS module. When it detects `import.meta.hot`, it prepends `__vite__createHotContext` initialization and scans `hot.accept(...)` and `hot.acceptExports(...)` arguments with `lexAcceptedHmrDeps` and `lexAcceptedHmrExports` in `hmr.ts`.

Instead of parsing a full AST for every call, `lexAcceptedHmrDeps` uses a five-state lexer (`LexerState`). A string literal or array of string literals registers dependency acceptance (`false`); a callback or empty argument list marks self-acceptance (`true`). Variables or template literals with `${...}` interpolation throw `import.meta.hot.accept() can only accept string literals or an Array of string literals` at transform time. `updateModuleInfo` writes the result into `isSelfAccepting`, `acceptedHmrDeps`, `acceptedHmrExports`, and `importedBindings`.

On an edit, `updateModules` calls `propagateUpdate` on each changed node and checks five branches in order:

1. **Unanalyzed node guard**: If `node.id` exists while `node.isSelfAccepting === undefined`, the browser hasn't loaded the module yet (`vitejs/vite#7561`). Propagation returns `false`.
2. **Self-accepting boundary**: If `node.isSelfAccepting` is `true`, Vite pushes `{ boundary: node, acceptedVia: node }` and stops.
3. **Partial export acceptance**: If `node.acceptedHmrExports` is set, Vite adds `node` itself as a boundary first so its fresh version evaluates before any importer reloads. For each `importer`, `areAllImportsAccepted(importedBindingsFromNode, node.acceptedHmrExports)` halts propagation along that edge when every imported symbol is covered.
4. **Dead-end check**: If the node isn't self-accepting or partially accepting and `node.importers.size === 0`, propagation returns `true` and flips `needFullReload`.
5. **Importer boundary or recursion**: If `importer.acceptedHmrDeps.has(node)`, Vite records `{ boundary: importer, acceptedVia: node }` and stops that branch; otherwise it recurses into importers outside `currentChain`.

Whenever `propagateUpdate` records a boundary, `isNodeWithinCircularImports(node, currentChain)` checks whether any upstream importer loops back into `nodeChain`. If a cycle exists, `isWithinCircularImport: true` rides along on the `Update` object. Re-evaluating a module inside a cycle via dynamic `import()` can break evaluation order and trigger TDZ `ReferenceError`s, so `@vite/client` catches rejections on circular-flagged imports, logs a `vite --debug hmr` hint, and calls `pageReload()`.

| Boundary type | Server node metadata | Payload `path` / `acceptedPath` | Upward propagation |
| :--- | :--- | :--- | :--- |
| **Self-accepting** | `isSelfAccepting: true` | `node.url` / `node.url` | Stops immediately |
| **Dependency-accepting** | `importer.acceptedHmrDeps.has(node)` | `importer.url` / `node.url` | Stops at `importer` |
| **Partial export accept** | `acceptedHmrExports` + `importedBindings` | `node.url` / `node.url` (+ unaccepted importers) | Stops where all imported bindings are accepted |
| **HTML / dead end** | `importers.size === 0` or non-JS `.html` | `type: 'full-reload'` | Full page reload |
| **Circular-import boundary** | `isWithinCircularImport: true` | Standard `js-update` + circular flag | Falls back to `pageReload()` on error or `invalidate` |

---

## 4. WebSocket transport and browser HMRClient execution

After collecting boundaries, `updateModules` emits the payload via `hot.send` on the environment's `NormalizedHotChannel`. For the `client` environment, `packages/vite/src/node/server/ws.ts` runs the WebSocket server.

`ws.ts` separates two subprotocols. `vite-hmr` carries HMR traffic and verifies the query `token` against `config.webSocketToken` with `crypto.timingSafeEqual` before `wss.handleUpgrade`, blocking Cross-Site WebSocket Hijacking (CSWSH). `vite-ping` carries no payload and connects without a token so browsers can detect restarts before fetching a fresh `/@vite/client`. `normalizeHotChannel` also gates sends when `server.hmr` is `false`, letting `connected`, `ping`, `custom`, and `error` through while suppressing `update` payloads.

```typescript
// Update payload emitted by updateModules() in packages/vite/src/node/server/hmr.ts
{
  type: 'update',
  updates: [
    {
      type: 'js-update',
      timestamp: 1787625600123,
      path: '/src/features/counter.ts',
      acceptedPath: '/src/features/counter.ts',
      explicitImportRequired: false,
      isWithinCircularImport: false,
      firstInvalidatedBy: undefined
    }
  ]
}
```

In the browser, `/@vite/client` (`packages/vite/src/client/client.ts`) connects through `createWebSocketModuleRunnerTransport`. When an inferred proxy host fails and no `hmrPort` is configured, it retries once against `directSocketHost`. On disconnect (`vite:ws:disconnect`), an inline `SharedWorker` (or main-thread fallback under Trusted Types) polls `vite-ping` every second while `document.visibilityState === 'visible'` and calls `location.reload()` once the server returns.

`handleMessage` dispatches by `payload.type`. On `update`, it notifies `vite:beforeUpdate` and checks `clearOverlayOrReloadOnFirstUpdate()`: if the page initially opened with a compile error overlay (`isFirstUpdate && hasErrorOverlay()`), Vite calls `location.reload()` because the module tree never finished loading. Normal `js-update` items go to `HMRClient.queueUpdate` (`packages/vite/src/shared/hmr.ts`), which pushes `fetchUpdate` promises into `updateQueue`, yields one microtask (`await Promise.resolve()`) to batch the same payload, waits on `Promise.all(loading)`, and executes apply callbacks strictly in server order.

Each `fetchUpdate` runs five steps:

1. Look up `hotModulesMap.get(path)` and return early if that code-split chunk hasn't loaded yet (`vitejs/vite#721`).
2. Snapshot `qualifiedCallbacks` whose `deps` include `acceptedPath`.
3. `await` `disposeMap.get(acceptedPath)` with `dataMap.get(acceptedPath)` so outgoing side effects stop first.
4. Run `importUpdatedModule` with `?t=${timestamp}` (or `?import&t=${timestamp}` when `explicitImportRequired` is true) via `import(/* @vite-ignore */ browserUrl)`.
5. Return a closure that sets `currentFirstInvalidatedBy`, runs each `qualifiedCallbacks` handler with the new module namespace, and clears it in `finally`.

CSS updates take two routes. JS-imported styles go through `updateStyle(id, content)`, updating `<style data-vite-dev-id="...">` only when `textContent` actually changed so SSR `@font-face` rules don't flicker. Direct `<link>` edits arrive as `css-update`; `client.ts` clones the tag via `el.cloneNode()`, inserts the timestamped clone after the original, and removes the old `<link>` on `load` or `error` to prevent a Flash of Unstyled Content.

---

## 5. Practical import.meta.hot patterns for state and cleanup

When a module reloads and runs `new HMRContext(hmrClient, ownerPath)`, the constructor resets `mod.callbacks` and clears stale listeners tracked in `ctxToListenersMap`, while `dataMap.get(ownerPath)` persists across swaps via `import.meta.hot.data`.

Five methods handle almost every manual HMR task:

- `accept()`: No args or callback only marks self-acceptance; a string literal or array registers dependency acceptance.
- `acceptExports(names, cb)`: Marks specific exports safe to swap without reloading unaffected importers.
- `dispose(cb)`: Runs before replacement or pruning to stop timers, close sockets, detach global listeners, and save state into `data`.
- `prune(cb)`: Runs when no file imports the module anymore. `updateModuleInfo` returns zero-importer nodes as `noLongerImported`, `handlePrunedModules` sends `prune`, and `prunePaths` executes `dispose` → `prune` → `dataMap.delete(path)`.
- `invalidate(message)`: Sends `vite:invalidate` when an `accept` callback detects an incompatible edit. `DevEnvironment.invalidateModule` deduplicates multi-tab requests with `lastHMRInvalidationReceived`, re-runs `updateModules` on `mod.importers`, and falls back to `full-reload` (`circular import invalidate`) if the chain loops back to `firstInvalidatedBy`.

Here is a combined pattern in `src/services/heartbeatSession.ts` guarded by `if (import.meta.hot)` so production builds strip it cleanly:

```typescript
// src/services/heartbeatSession.ts
interface SessionSnapshot {
  schemaVersion: number;
  userId: string;
  pingCount: number;
}

const CURRENT_SCHEMA = 2;
const restored = import.meta.hot?.data.snapshot as SessionSnapshot | undefined;
export const session: SessionSnapshot =
  restored && restored.schemaVersion === CURRENT_SCHEMA
    ? restored
    : { schemaVersion: CURRENT_SCHEMA, userId: 'usr_guest', pingCount: 0 };

let timerId: number | null = null;

export function startHeartbeat(): void {
  if (timerId !== null) return;
  timerId = window.setInterval(() => {
    session.pingCount += 1;
    console.log(`[Heartbeat] user=${session.userId} count=${session.pingCount}`);
  }, 3000);
}

export function stopHeartbeat(): void {
  if (timerId !== null) {
    window.clearInterval(timerId);
    timerId = null;
  }
}

startHeartbeat();

if (import.meta.hot) {
  import.meta.hot.dispose((data) => {
    stopHeartbeat();
    data.snapshot = session;
  });

  import.meta.hot.prune((data) => {
    stopHeartbeat();
    delete data.snapshot;
    console.log('[HMR] heartbeatSession pruned from module graph.');
  });

  import.meta.hot.accept((newModule) => {
    if (!newModule || newModule.session.schemaVersion !== CURRENT_SCHEMA) {
      import.meta.hot?.invalidate('Session module or schema changed');
    }
  });
}
```

| Scenario | Recommended approach | Why |
| :--- | :--- | :--- |
| React, Vue, or Svelte components | **Leave it to the framework plugin** | Official plugins inject boundaries and preserve component state automatically |
| Module-scoped timers, sockets, or global listeners | **`hot.dispose()` + `hot.prune()` when needed** | Prevents zombie timers or duplicate sockets on every save |
| Vanilla store or canvas state that should survive edits | **`hot.data` + `hot.accept()`** | `dataMap` persists in memory with no WebSocket round trip |
| Incompatible config or schema change | **`hot.invalidate()` inside `hot.accept()`** | Escalates only unsafe edits to importers or a full reload |
| Pure helper functions, types, or constants | **Do not call `hot.accept()`** | Consumers must re-evaluate with updated exports |

Knowing **when not to use `import.meta.hot`** prevents subtle bugs. Putting `hot.accept()` inside a pure utility or constants file makes it a self-accepting boundary and blocks propagation upward. The browser loads the new module, yet callers still hold stale export references—so edits appear to do nothing. Avoid manual `accept()` inside framework components for the same reason: it conflicts with the official plugin's injected boundaries.

---

## 6. Custom WebSocket event bridge and local verification

The HMR WebSocket also works as a bidirectional dev-only channel between a Vite plugin and the browser. In `configureServer(server)`, `server.hot` (`server.environments.client.hot`, aliased as `server.ws`) wraps string events into `{ type: 'custom', event, data }`. Use `client.send(...)` to reply to one tab and `server.hot.send(...)` to broadcast to all connected clients.

```typescript
// plugins/hmrMetricBridgePlugin.ts
import type { Plugin, ViteDevServer } from 'vite';

export function hmrMetricBridgePlugin(): Plugin {
  return {
    name: 'vite-plugin-hmr-metric-bridge',
    configureServer(server: ViteDevServer) {
      server.hot.on('app:client-metric', (data, client) => {
        console.log('[vite:custom-ws] Received metric from client:', data);
        client.send('app:server-ack', {
          status: 'SUCCESS',
          receivedAt: Date.now(),
        });
      });

      server.hot.on('vite:client:connect', () => {
        server.hot.send('app:config-sync', {
          theme: 'dark',
          featureFlags: { betaTable: true },
        });
      });
    },
  };
}
```

On the client, top-level `hot.on()` listeners are cleared automatically via `ctxToListenersMap` on the next swap, while listeners attached inside callbacks should unsubscribe with `hot.off()` during `hot.dispose()`.

```typescript
// src/telemetry/hmrClientTelemetry.ts
if (import.meta.hot) {
  const onServerAck = (payload: { status: string; receivedAt: number }) => {
    console.log('[HMR Client] Server acknowledged payload:', payload);
  };
  const onConfigSync = (config: { theme: string; featureFlags: Record<string, boolean> }) => {
    console.log('[HMR Client] Syncing runtime config:', config);
  };

  import.meta.hot.on('app:server-ack', onServerAck);
  import.meta.hot.on('app:config-sync', onConfigSync);
  import.meta.hot.send('app:client-metric', {
    fps: 60,
    memoryMb: 42.1,
    route: window.location.pathname,
    timestamp: Date.now(),
  });

  import.meta.hot.dispose(() => {
    import.meta.hot?.off('app:server-ack', onServerAck);
    import.meta.hot?.off('app:config-sync', onConfigSync);
  });
}
```

To trace unexpected full reloads or boundary paths locally, start Vite with its HMR debug flag:

```bash
# Enable vite:hmr debug logs (boundary discovery, circular imports, prune events)
npx vite --debug hmr
```

That flag enables `debugHmr` in `hmr.ts`, printing `[file change]`, `[propagate update]`, `circular imports detected: ...`, and `[dispose]` lines. Editing a self-accepting `counter.ts` module invalidates only that node and pushes a `js-update` payload over WebSocket:

![Vite dev server HMR update and WebSocket log](/assets/images/2026-08-26/vite-hmr-client-ws-update-terminal.png)
_Figure 1. Local Vite dev server emitting a `js-update` payload over WebSocket after editing a self-accepting `counter.ts` module._

Sending `app:client-metric` through `import.meta.hot.send()` produces the round trip below, where the plugin replies with `app:server-ack` and broadcasts `app:config-sync`:

![Custom HMR WebSocket event request and server acknowledgment log](/assets/images/2026-08-26/vite-hmr-custom-event-log-terminal.png)
_Figure 2. Bidirectional custom HMR events (`app:client-metric` and `app:server-ack`) exchanged between the browser and `configureServer`._

---

## 7. Development caveats and pre-merge checklist

Four recurring issues trace directly to how Vite parses and transports HMR code:

> **Watch out for dynamic `hot.accept()` paths and dead-code elimination**
> `lexAcceptedHmrDeps` accepts only string literals or arrays of string literals, so passing a variable (`hot.accept(depPath, cb)`) or template interpolation (`hot.accept(`./${name}`, cb)`) fails at transform time. Avoid aliasing `const hot = import.meta.hot` outside `if (import.meta.hot)`: production builds replace `import.meta.hot` with `undefined`, and indirect aliases can stop dead-code elimination from removing dev-only handlers.
{: .prompt-warning }

Behind Docker or an Nginx reverse proxy, the WebSocket host inferred from `import.meta.url` often disagrees with the exposed port, causing `@vite/client` to fail once and fall back to `directSocketHost`. Configure `server.hmr` (`clientPort`, `protocol`, `host`) explicitly in `vite.config.ts`. If edits keep falling back to full reloads without an obvious dead end, run `npx vite --debug hmr` and inspect `circular imports detected` lines—extracting shared types or helpers into a leaf module breaks the cycle.

Run through these five checks before merging custom HMR or dev-channel code:

- **Verify production tree-shaking**: Keep every `import.meta.hot` call inside `if (import.meta.hot)` and confirm `vite build` output omits dev handlers and custom event names.
- **Pair every side effect with cleanup**: Match each module-level `setInterval`, `addEventListener`, socket, or dynamic `hot.on` listener with `hot.dispose()` (and `hot.prune()` when applicable).
- **Validate restored `hot.data` shapes**: Guard cached objects with a schema version or runtime check, and call `hot.invalidate()` on incompatible edits.
- **Keep pure modules boundary-free**: Skip `hot.accept()` in utilities, constants, and type modules so changes propagate to consumers.
- **Test proxy and container WebSocket paths**: Confirm `@vite/client` connects without fallback warnings and `npx vite --debug hmr` reports the expected boundary.

### References

{% linkpreview "https://vite.dev/guide/api-hmr" %}

{% linkpreview "https://vite.dev/guide/api-environment" %}

{% linkpreview "https://github.com/vitejs/vite/blob/main/packages/vite/src/node/server/hmr.ts" %}
