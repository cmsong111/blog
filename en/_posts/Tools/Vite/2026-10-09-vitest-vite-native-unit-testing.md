---
title: "Vitest best practices for mocking, worker pools, and coverage"
description: "Practical Vitest best practices covering Vite ModuleRunner internals, test environments, worker pool isolation, vi.mock hoisting, V8 coverage, and CI tuning."
date: 2026-10-09 12:00:00 +0900
tags: [vite, testing, frontend, typescript, ci-cd]
alt_url: /posts/vitest-vite-native-unit-testing/
mermaid: true
---

> Running Jest inside a Vite project splits your codebase across two module pipelines, so path aliases, ESM resolution, and plugin transforms drift out of sync. This post traces how `vitest-dev/vitest` reuses Vite's `createServer()` and `ModuleRunner`, then lays out practical Vitest best practices for test environments, worker pools, `vi.mock` hoisting, V8 coverage gates, and CI tuning.

> The internals and default options below reflect the `vitest-dev/vitest` v4/v5 source tree (`peerDependencies.vite: "^6.4.0 || ^7.0.0 || ^8.0.0"`) alongside Vite `v8.4.3`.
{: .prompt-info }

| Area | Recommended default | Anti-pattern to avoid |
| :--- | :--- | :--- |
| **Config layout** | Import `defineConfig` from `vitest/config`; split `node` and DOM suites with `test.projects` | Copying removed `test.workspace` / `test.poolOptions` keys or mismatching `@vitest/*` versions |
| **Test environment** | Default to `node` for logic, `happy-dom` for components, Browser Mode for real layout/APIs | Applying `jsdom` globally to pure utility tests and paying DOM startup cost everywhere |
| **Mock cleanup** | Enable both `clearMocks: true` and `restoreMocks: true`; use `vi.hoisted()` with `vi.mock()` | Spying on `globalThis.fetch` without restoring originals, leaking state across files |
| **Coverage & CI** | Use `provider: 'v8'` with explicit `thresholds`; run `vitest run` with bounded workers in CI | Leaving watch mode enabled or spawning unbounded workers that trigger container OOMs |

---

## 1. Why Jest's dual pipeline breaks down in Vite projects

Jest has served as the default JavaScript test runner for years, and it still works well in legacy CommonJS codebases. Once you adopt Vite, though, pairing Vite with Jest creates structural friction that compounds as the repository grows. The first problem is duplicated configuration. In a Vite application, you declare [TypeScript path aliases](/en/posts/vite-typescript-path-aliases/), CSS Modules rules, and asset plugins in `vite.config.ts`. Jest doesn't read that file, so you have to mirror those rules inside `jest.config.ts` using `moduleNameMapper` and custom `transform` entries. Every time someone adds a new alias or tweaks a plugin option in Vite without updating Jest, imports resolve in the browser and fail in the test suite.

The second problem is running two completely separate transpilation stacks. Vite assumes native ESM from the start and relies on fast compilers (Oxc/Rolldown in Vite 8, esbuild/Rollup in earlier releases) for development and builds. Jest was built around CommonJS and Node's VM module loader, so TypeScript and JSX files usually pass through `ts-jest` or `babel-jest` during tests. Importing pure ESM packages often requires `--experimental-vm-modules` or fragile `transformIgnorePatterns` overrides. Startup latency climbs, stack traces drift, and test maintenance turns into build-tool maintenance.

Vitest removes that second pipeline altogether. In `packages/vitest/package.json`, `vite` isn't an optional integration—it's a required `peerDependency` (`"^6.4.0 || ^7.0.0 || ^8.0.0"`). When Vitest boots a run, `createViteServer()` in `packages/vitest/src/node/vite.ts` calls Vite's `createServer(inlineConfig)` directly. Instead of re-implementing module resolution and TypeScript transforms, Vitest spins up a Vite server instance as its core transformation engine and inherits your existing `resolve.alias`, `define`, and `plugins` from `vite.config.ts`.

Vitest layers test-specific behavior onto that server through `VitestCorePlugin` in `packages/vitest/src/node/plugins/index.ts`. That factory returns standard Vite plugins—including `CSSEnablerPlugin`, `MocksPlugins`, `CoverageTransform`, `VitestCoreResolver`, `NormalizeURLPlugin`, `MetaEnvReplacerPlugin`, and `SsrRunnerFixerPlugin`—that plug directly into Vite's [plugin lifecycle hooks](/en/posts/vite-plugin-lifecycle-hooks-overview/). Inside `configResolved`, when watch mode is disabled (for example in `vitest run` or CI), Vitest sets `server.watch = null` so Vite skips chokidar file watching and avoids unnecessary file-descriptor overhead.

On the worker side, module execution runs through `VitestModuleRunner` in `packages/vitest/src/runtime/moduleRunner/moduleRunner.ts`, which directly extends `ModuleRunner` from `vite/module-runner`. When a worker evaluates a test file or one of its imports, `VitestTransport` requests the transformed module from the main Vite server over RPC and executes it with `hmr: false` and `sourcemapInterceptor: 'prepareStackTrace'`. Stack traces point to exact TypeScript lines, and your tests execute the same transformed output your dev server produces.

```mermaid
flowchart TD
    Config["vite.config.ts (alias, plugins, test)"] --> Server["Vite Server (createViteServer)"]
    Server --> Plugins["VitestCorePlugin (Mocks, Coverage, Resolver)"]
    Plugins --> Transport["VitestTransport RPC"]
    Transport --> Runner["VitestModuleRunner (vite/module-runner)"]
    Runner --> Pool["Worker Pool (forks / threads / browser)"]
```

---

## 2. Unifying vite.config.ts and splitting test projects

The cleanest starting point is changing a single import in `vite.config.ts`: import `defineConfig` from `vitest/config` instead of `vite`. That gives you full TypeScript autocomplete for the `test` block without maintaining a second config file. If your production build config grows complex, or if a monorepo needs different test profiles per package, move test settings into `vitest.config.ts` and compose them with `mergeConfig(viteConfig, defineConfig({ test: ... }))`.

Install `vitest` together with the optional peer packages you actually need—such as `@vitest/coverage-v8`, a DOM simulator, and Testing Library. Keep `vitest` and all `@vitest/*` companions (`@vitest/coverage-v8`, `@vitest/ui`, `@vitest/browser-playwright`) pinned to the exact same minor version, because they share internal RPC payloads and config types.

```bash
# Install Vitest, the V8 coverage provider, and DOM testing helpers
pnpm add -D vitest @vitest/coverage-v8 happy-dom @testing-library/react @testing-library/jest-dom
```

Vitest 4 and 5 also simplified two areas of the config schema that often trip up teams migrating from older guides. Checking `packages/vitest/src/node/config/resolveConfig.ts` confirms that `test.poolOptions` was removed in Vitest 4—all former pool options now live directly at the top level of `test`. Likewise, `test.workspace` was removed in favor of `test.projects`. Copying a legacy `poolOptions` or `vitest.workspace.ts` snippet triggers deprecation warnings or startup errors, so stick to the flat top-level schema.

```typescript
// vite.config.ts
import { defineConfig } from 'vitest/config';
import react from '@vitejs/plugin-react';
import path from 'node:path';

export default defineConfig({
  plugins: [react()],
  resolve: {
    alias: {
      '@': path.resolve(__dirname, './src'),
    },
  },
  test: {
    // 1. Prefer explicit imports; set true only if migrating a large Jest suite
    globals: false,
    // 2. Defaults to 'node'; switch to a DOM simulator only when UI tests dominate
    environment: 'happy-dom',
    // 3. Runs inside each worker before every test file
    setupFiles: ['./src/test/setup.ts'],
    // 4. Keep spies and mocks isolated between tests
    clearMocks: true,
    restoreMocks: true,
    // 5. V8 code coverage with CI quality gates
    coverage: {
      provider: 'v8',
      reporter: ['text', 'json', 'html'],
      exclude: ['node_modules/', 'src/test/**', '**/*.d.ts'],
      thresholds: {
        statements: 80,
        branches: 80,
        functions: 80,
        lines: 80,
      },
    },
  },
});
```

Two pairs of config options deserve explicit clarity before a suite scales. First, `setupFiles` vs `globalSetup`: `setupFiles` execute inside each worker before every test file, making them the right place for `@testing-library/jest-dom/vitest` matchers and `afterEach` cleanup hooks. `globalSetup` runs once in the main Node process before the entire suite starts and tears down once at the end, which fits heavy one-time work like booting a test container or binding a local mock HTTP server.

Second, know the difference between the three mock-cleanup flags. `clearMocks` clears call history (`mock.calls` and `mock.results`) while keeping the mock implementation. `mockReset` wipes both call history and mock implementations, turning them into empty functions. `restoreMocks` goes one step further and restores original implementations wrapped by `vi.spyOn()`. In `packages/vitest/src/defaults.ts`, `configDefaults` enables `clearMocks: true` by default while leaving `restoreMocks` and `mockReset` set to `false`. Whenever tests spy on globals like `globalThis.fetch` or `Date.now`, turning on `restoreMocks: true` (or calling `vi.restoreAllMocks()` in `afterEach`) prevents one file's stub from bleeding into the next test.

```typescript
// src/test/setup.ts
import '@testing-library/jest-dom/vitest';
import { cleanup } from '@testing-library/react';
import { afterEach, vi } from 'vitest';

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});
```

Once a repository mixes pure domain logic with React/Vue components, a single global `environment` wastes CPU cycles. Split the suite with `test.projects` so unit tests stay on bare `node` while UI component tests boot `happy-dom` only when needed.

```typescript
// vitest.config.ts (splitting unit and UI projects)
import { defineConfig, mergeConfig } from 'vitest/config';
import viteConfig from './vite.config';

export default mergeConfig(
  viteConfig,
  defineConfig({
    test: {
      projects: [
        {
          extends: true,
          test: {
            name: 'unit',
            include: ['src/**/*.unit.spec.ts'],
            environment: 'node',
          },
        },
        {
          extends: true,
          test: {
            name: 'ui',
            include: ['src/**/*.ui.spec.tsx'],
            environment: 'happy-dom',
            setupFiles: ['./src/test/setup.ts'],
          },
        },
      ],
    },
  }),
);
```

---

## 3. Choosing an environment: node, happy-dom, jsdom, and Browser Mode

Vitest defaults `test.environment` to `node`, and that default is deliberate. Setting `jsdom` or `happy-dom` globally across a frontend repo forces every pure utility, state reducer, and API client test to allocate a simulated `window` and `document` on startup. Match the environment to the exact browser API surface each test actually exercises.

| Environment | Implementation package | Startup cost | DOM & CSSOM fidelity | Best fit |
| :--- | :--- | :--- | :--- | :--- |
| **`node` (default)** | Native Node.js runtime | Lowest | None (no DOM APIs) | Pure utilities, domain logic, API clients, server/BFF code |
| **`happy-dom`** | Lightweight JS DOM (`happy-dom`) | Low | Medium-high (core DOM & Fetch) | Most React/Vue component unit tests, fast watch feedback |
| **`jsdom`** | WHATWG-focused JS DOM (`jsdom`) | Medium | High (mature spec coverage) | Jest migrations, tests relying on edge-case DOM APIs missing in `happy-dom` |
| **Browser Mode** | Real Chromium/Firefox/WebKit (`@vitest/browser-playwright`) | High (browser launch) | 100% (real layout & paint) | Layout geometry, focus traps, CSS media queries, Canvas, Shadow DOM |

Knowing **when not to use simulated DOM (`happy-dom` or `jsdom`)** saves hours of brittle debugging. Both packages emulate DOM APIs in JavaScript inside Node.js; neither runs a real layout engine or paint pipeline. If a test needs real pixel coordinates from `getBoundingClientRect()`, viewport reactions from `IntersectionObserver` or `ResizeObserver`, CSS Grid or `position: sticky` behavior, keyboard focus traps, or Canvas rendering, mocking those APIs in `jsdom` is an anti-pattern. You end up testing your own polyfills instead of browser behavior, producing green builds that still break in production.

Knowing **when not to use Browser Mode** matters just as much. Running currency formatters, schema validators, or reducers inside a real headless browser pays browser-context and IPC overhead for zero extra confidence. A practical three-tier split keeps feedback fast and trustworthy:

1. **Base layer (`node`)**: Pure business rules, parsers, formatters, and mocked HTTP boundary tests.
2. **Component layer (`happy-dom` or `jsdom`)**: Conditional rendering, prop-driven state, event callbacks, and ARIA role queries (`getByRole`) that don't depend on pixel layout. For one-off files, add a `// @vitest-environment happy-dom` docblock at the top of the file instead of changing the global default.
3. **Browser layer (Browser Mode)**: Design-system primitives, modal focus management, responsive widgets, and Web API contracts that truly require Chromium, Firefox, or WebKit via `@vitest/browser-playwright`.

---

## 4. Worker pools, isolation, and test performance trade-offs

Once a test suite grows past a few dozen files, execution speed and stability depend heavily on two knobs: `pool` and `isolate`. Inside `packages/vitest/src/node/pools/workers/`, Vitest ships four primary execution workers—`forksWorker.ts`, `threadsWorker.ts`, `vmForksWorker.ts`, and `vmThreadsWorker.ts`—alongside `typecheckWorker.ts` for type tests.

In Vitest 4 and 5, `packages/vitest/src/node/config/resolveConfig.ts` sets `resolved.pool ??= 'forks'` as the default. Earlier versions defaulted to `threads`, and the switch to `forks` reflects real-world Node.js constraints. `threads` (`node:worker_threads`) starts quickly and shares process memory efficiently, so it runs pure JavaScript/TypeScript suites with lower RAM overhead. However, worker threads don't support process-wide APIs like `process.chdir()`, and loading native C++ addons (`sharp`, `canvas`, `bcrypt`, `better-sqlite3`) inside worker threads can trigger segmentation faults or hang during worker teardown. `forks` (`node:child_process`) isolates each worker in its own OS child process, preventing native addon crashes and process-global collisions at a modest memory cost.

| Worker pool (`pool`) | Node.js primitive | Speed & memory profile | Strengths | Caveats |
| :--- | :--- | :--- | :--- | :--- |
| **`forks` (default)** | `node:child_process` | Moderate startup & RAM | Strongest process isolation; safe for native C++ addons and `process.chdir()` | Higher memory footprint than `threads` at high worker counts |
| **`threads`** | `node:worker_threads` | Fast startup, lower RAM | High throughput on pure JS/TS test suites | No `process.chdir()`; native addons may segfault or hang on exit |
| **`vmThreads`** | `worker_threads` + `node:vm` | Very fast per-file isolation | Lightweight VM context reset between files | Node `vm` memory-leak risks; cross-context `instanceof` quirks |
| **`vmForks`** | `child_process` + `node:vm` | Fast isolation + process safety | Combines `vm` speed with child-process crash isolation | Same cross-context `vm` caveats; watch worker memory growth |

The other tempting performance lever is `isolate: false`. With the default `isolate: true`, Vitest resets the module graph and global state before each test file so files can't poison each other. When dozens of test files import a heavy UI kit or icon bundle, re-evaluating that module graph on every file becomes the dominant bottleneck.

Turning on `isolate: false` lets workers reuse already-evaluated modules across test files and can cut runtime significantly. The trade-off is strict discipline: if any file mutates `process.env.TZ`, registers a global listener, or leaves dirty state in a module-level singleton, tests pass in isolation and fail randomly in full runs depending on file scheduling order. Keep `isolate: true` as the default for stateful and DOM suites, and enable `isolate: false` selectively inside a dedicated `unit` project whose tests are strictly stateless.

---

## 5. How vi.mock hoisting works, API mocking, and in-source testing

Vitest's `vi` namespace mirrors Jest's `jest` API closely, but ESM module mocking has one rule that catches nearly every newcomer off guard. Static ESM `import` statements are hoisted and evaluated before any code in the module body runs. If `vi.mock('./paymentGateway')` executed where you wrote it, the top-level `import` would already hold bindings to the real module.

Vitest solves this during Vite's transform phase. In `packages/vitest/src/node/plugins/mocks.ts`, `MocksPlugins` registers `hoistMocksPlugin` and `automockPlugin` from `@vitest/mocker/node` directly inside Vite's plugin pipeline. Before the worker evaluates a test file, the AST transform scans for `vi.mock()`, `vi.unmock()`, and `vi.hoisted()` calls and hoists them above every static `import`.

That hoisting step explains a common runtime failure: declaring `const mockCharge = vi.fn()` in the file body and referencing it inside `vi.mock('./paymentGateway', () => ({ chargeCard: mockCharge }))` throws `ReferenceError: Cannot access 'mockCharge' before initialization`. The `vi.mock` factory moved to the top of the file, while `const mockCharge` stayed below the imports. Wrap shared mock references in `vi.hoisted()` so both declarations lift together.

```typescript
// src/services/orderService.spec.ts (vi.hoisted + vi.mock pattern)
import { describe, it, expect, vi } from 'vitest';

const { mockCharge } = vi.hoisted(() => ({
  mockCharge: vi.fn(),
}));

vi.mock('./paymentGateway', () => ({
  chargeCard: mockCharge,
}));

import { checkoutOrder } from './orderService';

describe('checkoutOrder', () => {
  it('passes the computed total to the payment gateway', async () => {
    mockCharge.mockResolvedValueOnce({ approved: true, txId: 'tx_1001' });

    const receipt = await checkoutOrder([{ price: 12000, qty: 2 }]);

    expect(mockCharge).toHaveBeenCalledWith(24000);
    expect(receipt.txId).toBe('tx_1001');
  });
});
```

Avoid reaching for `vi.mock()` on every dependency. Over-mocking internal modules couples tests to implementation details and hides integration bugs. Place mocks strictly at the outer boundary:

- **Pure functions and formatters**: Don't mock anything. Assert real inputs, locale formatting, and invalid-input fallbacks directly.
- **System and network boundaries (`fetch`, clocks, env vars)**: Prefer `vi.spyOn(globalThis, 'fetch')`, `vi.useFakeTimers()`, and `vi.stubEnv()`. Spying at the network edge exercises your real URL construction, headers, status checks, and JSON parsing.
- **Heavy third-party SDKs**: Reserve `vi.mock()` + `vi.hoisted()` for modules that can't initialize cleanly in tests (payment SDKs, analytics clients, native drivers).

Here are minimal, concrete examples for a pure formatter and a `fetch`-based API client:

```typescript
// src/utils/formatters.ts
export function formatCurrency(amount: number, currency: string = 'KRW'): string {
  if (Number.isNaN(amount)) return '0 \uC6D0';
  return new Intl.NumberFormat('ko-KR', {
    style: 'currency',
    currency,
  }).format(amount);
}
```

```typescript
// src/utils/formatters.spec.ts
import { describe, it, expect } from 'vitest';
import { formatCurrency } from './formatters';

describe('formatCurrency', () => {
  it('formats a valid amount as Korean won', () => {
    const result = formatCurrency(15000);
    expect(result).toMatch(/15,000/);
  });

  it('returns the fallback for NaN', () => {
    expect(formatCurrency(NaN)).toBe('0 \uC6D0');
  });
});
```

```typescript
// src/services/apiClient.ts
export interface UserResponse {
  id: number;
  name: string;
  role: string;
}

export async function fetchUserProfile(userId: number): Promise<UserResponse> {
  const response = await fetch(`/api/users/${userId}`, {
    headers: {
      Authorization: 'Bearer test-token',
    },
  });

  if (!response.ok) {
    throw new Error(`API error: ${response.status}`);
  }

  return response.json();
}
```

```typescript
// src/services/apiClient.spec.ts
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { fetchUserProfile } from './apiClient';

describe('apiClient', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  it('returns the parsed user on a successful GET', async () => {
    const mockUser = { id: 1, name: 'Namju Kim', role: 'admin' };

    const fetchSpy = vi.spyOn(globalThis, 'fetch').mockResolvedValueOnce({
      ok: true,
      status: 200,
      json: async () => mockUser,
    } as Response);

    const data = await fetchUserProfile(1);

    expect(data).toEqual(mockUser);
    expect(fetchSpy).toHaveBeenCalledTimes(1);
    expect(fetchSpy).toHaveBeenCalledWith('/api/users/1', {
      headers: { Authorization: 'Bearer test-token' },
    });
  });

  it('throws on a 401 Unauthorized response', async () => {
    vi.spyOn(globalThis, 'fetch').mockResolvedValueOnce({
      ok: false,
      status: 401,
    } as Response);

    await expect(fetchUserProfile(99)).rejects.toThrow('API error: 401');
  });
});
```

Run the suite once without watch mode using `pnpm vitest run`:

```bash
# Run the full suite once in non-interactive mode
pnpm vitest run
```

![Vitest terminal output after tests and fetch mocks pass](/assets/images/2026-10-09/vitest-run-terminal-pass.png)
_Figure 1. One-shot `pnpm vitest run` completing four test files (18 tests) in 312 ms._

Vitest also supports **in-source testing**, inspired by Rust's `#[cfg(test)]`. Add `test.includeSource: ['src/**/*.{js,ts}']` and `define: { 'import.meta.vitest': 'undefined' }` in `vite.config.ts`, then place small unit checks at the bottom of a module to test private helpers without exporting them. During a production build, Vite replaces `import.meta.vitest` with `undefined` and tree-shakes the entire block out of the bundle.

```typescript
// src/utils/slugify.ts (in-source testing example)
function normalizeSpaces(input: string): string {
  return input.trim().replace(/\s+/g, '-');
}

export function toSlug(title: string): string {
  return normalizeSpaces(title).toLowerCase();
}

if (import.meta.vitest) {
  const { it, expect } = import.meta.vitest;
  it('collapses repeated whitespace into a single hyphen', () => {
    expect(normalizeSpaces('  hello   vitest  ')).toBe('hello-vitest');
  });
}
```

Keep in-source tests limited to tiny private helpers. Putting large component suites or heavy mocks inside production source files hurts readability, and forgetting the `define` replacement risks shipping test blocks into production bundles.

---

## 6. Code coverage with V8 vs Istanbul and threshold gates

Vitest ships two official coverage providers—`@vitest/coverage-v8` and `@vitest/coverage-istanbul`—and sets `provider: 'v8'` as the default in `coverageConfigDefaults` (`packages/vitest/src/defaults.ts`).

The two providers collect coverage through different mechanisms. **The `v8` provider** uses Node.js's built-in V8 coverage profiler without rewriting your source files ahead of time. Because there's no pre-execution AST instrumentation pass, test execution stays fast and memory overhead stays low; after tests finish, Vitest remaps raw V8 ranges back to original TypeScript lines using source maps and AST analysis (`ast-v8-to-istanbul`). **The `istanbul` provider** hooks into `CoverageTransform` inside `VitestCorePlugin` and injects counter statements into your AST before execution. That extra transform slows execution down, but it works on non-V8 engines—including Firefox and WebKit in Browser Mode—and matches legacy Istanbul branch counting byte for byte.

| Dimension | `@vitest/coverage-v8` (default) | `@vitest/coverage-istanbul` |
| :--- | :--- | :--- |
| **Mechanism** | Native V8 engine profiler + AST remapping | Pre-execution Babel AST instrumentation |
| **Speed & memory** | Faster execution, lower memory overhead | Slower due to transform and counter injection |
| **Supported runtimes** | Node.js and Chromium Browser Mode | Node.js and all browsers (including Firefox & WebKit) |
| **Best fit** | Most Node, `happy-dom`/`jsdom`, and Chromium CI runs | Cross-browser coverage or strict Istanbul report parity |

Run coverage collection and enforce the thresholds declared in `vite.config.ts` with `--coverage`:

```bash
# Measure V8 coverage and verify the 80% threshold gate
pnpm vitest run --coverage
```

![Vitest V8 coverage report and threshold result](/assets/images/2026-10-09/vitest-coverage-v8-report.png)
_Figure 2. `@vitest/coverage-v8` table showing 94.82% statements, 91.66% branches, 95.23% functions, and 94.82% lines against the 80% gate._

Treating 100% line coverage as a mandatory target backfires quickly. Teams end up writing shallow tests for trivial getters and boilerplate wrappers that break on every refactor without catching real defects. Three practical habits produce far better gates:

1. **Watch branch coverage before line coverage.** Production bugs hide in untested error branches (`!response.ok`), permission denials, and empty-state fallbacks.
2. **Exclude generated files and test harnesses explicitly.** Keep `**/*.d.ts`, `src/test/**`, and pure re-export barrel files out of the denominator via `coverage.exclude`.
3. **Ratchet legacy repos incrementally.** Instead of demanding 80% on day one, use `thresholds.autoUpdate: true` or `perFile: true` so coverage can't regress on new pull requests while legacy modules catch up.

---

## 7. CI pipeline tuning and production checklist

Vitest adjusts key defaults automatically when it detects a CI runner. In `packages/vitest/src/defaults.ts`, `watch` evaluates to `!isCI && process.stdin.isTTY && !isAgent`, and `allowOnly` evaluates to `!isCI`. On CI, Vitest disables file watching (`server.watch = null`) without extra flags and fails the build if someone accidentally commits `it.only` or `describe.only`.

Check the runtime floor too: `vitest-dev/vitest` specifies `engines.node: "^22.12.0 || ^24.0.0 || >=26.0.0"`, so pin your GitHub Actions workflow to Node.js 22 LTS or newer. On 2-vCPU hosted runners, spawning too many workers increases context switching and can trigger out-of-memory kills; tune `maxWorkers` when needed, and split large suites across parallel matrix jobs with `--shard=1/3` plus `--merge-reports` once single-job runs pass three to five minutes.

```yaml
# .github/workflows/test.yml
name: Unit Test & Coverage

on:
  push:
    branches: [main]
  pull_request:
    branches: [main]

jobs:
  test:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: pnpm/action-setup@v4
        with:
          version: 9
      - uses: actions/setup-node@v4
        with:
          node-version: 22
          cache: 'pnpm'

      - run: pnpm install --frozen-lockfile
      - name: Run Vitest with Coverage
        run: pnpm vitest run --coverage --reporter=default --reporter=github-actions
```

> **Three production pitfalls that surface after adoption**:
> 1. **Dev-only Vite plugins leaking into tests**: Local HTTPS cert plugins, bundle visualizers, or PWA service-worker generators load during test startup if they sit unconditionally in `vite.config.ts`. Guard them with `!process.env.VITEST`.
> 2. **Leaked fake timers**: Calling `vi.useFakeTimers()` without a matching `vi.useRealTimers()` in `afterEach` stalls subsequent `setTimeout` calls and Testing Library `waitFor` loops until the test times out.
> 3. **Mismatched `@vitest/*` versions**: Upgrading `vitest` while leaving `@vitest/coverage-v8` or `@vitest/browser-playwright` on an older minor version causes opaque RPC serialization errors.
{: .prompt-warning }

Before rolling Vitest out across a team repository, run through these five checks:

- [ ] Pin `vitest` and all `@vitest/*` companion packages to matching versions, and verify Vite (`^6.4 || ^7 || ^8`) and Node.js (`22+`) compatibility.
- [ ] Share `resolve.alias` and core transform plugins from `vite.config.ts`, while excluding dev-only plugins with `!process.env.VITEST`.
- [ ] Separate pure logic (`node`), component unit tests (`happy-dom`/`jsdom`), and layout-sensitive tests (Browser Mode) via `test.projects` or per-file `@vitest-environment`.
- [ ] Declare spy references used inside `vi.mock()` factories with `vi.hoisted()`, and enable `restoreMocks: true` alongside timer cleanup to prevent cross-test leaks.
- [ ] Run `vitest run --coverage` in CI with `--reporter=github-actions` and require the check in branch protection rules so failing tests or coverage regressions block merges (`exit 1`).

### References

{% linkpreview "https://vitest.dev/guide/" %}

{% linkpreview "https://vitest.dev/config/" %}

{% linkpreview "https://vitest.dev/guide/mocking" %}

{% linkpreview "https://vitest.dev/guide/coverage" %}
