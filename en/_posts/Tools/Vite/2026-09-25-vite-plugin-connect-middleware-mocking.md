---
title: "Mocking API routes inside the Vite development server"
description: "Use a Connect middleware plugin to test same-origin API responses, status codes, latency, and failure states from one Vite dev process."
date: 2026-09-25 12:00:00 +0900
tags: [vite, vite-plugin, dev-server, mock-data]
alt_url: /posts/vite-plugin-connect-middleware-mocking/
mermaid: true
---

> When an API contract is finalized before the backend endpoints are ready, spinning up a separate mock server or managing a browser service worker adds friction to local setup. I put a small Connect middleware inside Vite's development server via `configureServer` so the browser can exercise same-origin JSON responses, simulated latency, and failure branches from one `npm run dev` command.

---

## 1. Comparing three frontend mocking approaches

Frontend teams usually pick between three mocking architectures. Each intercepts requests at a different boundary and carries its own trade-offs.

| Dimension | Vite `configureServer` middleware | MSW (Mock Service Worker) | Standalone server (`json-server` / Express) |
| :--- | :--- | :--- | :--- |
| **Interception point** | Inside Vite's Node.js dev server | Browser Service Worker or Node test runner | Separate HTTP process on its own port |
| **Startup & CORS** | Single `npm run dev` command, same origin (no CORS) | Same origin, requires `public/mockServiceWorker.js` | Extra terminal/port; requires proxy or CORS config |
| **Production isolation** | Excluded from builds with `apply: 'serve'` | Needs conditional init guard to stay out of prod | Completely separate from frontend bundle |
| **Best suited for** | Fast local UI work with predictable fixtures | Browser/component tests, Storybook, preview builds | Sharing one mock server across web and mobile apps |

Because Vite's middleware listens on the same host and port as the frontend (`http://localhost:5173`), client code can call relative `/api/...` paths without CORS errors or a separate proxy process. Once the real backend is ready, you disable the mock plugin and switch to [Vite's dev server proxy for CORS and cookies](/en/posts/vite-server-proxy-cors-cookie-handling/) without rewriting your API client.

### When not to use `configureServer` middleware

Connect middleware inside Vite is intentionally narrow in scope. Choose a different tool in three situations:

- **You need mocking in `vite preview`, Storybook, or deployed PR previews**: `configureServer` only runs under `vite dev`. If automated browser tests or stakeholder previews need mocked APIs on built assets, MSW is a better fit.
- **Non-Vite clients share the same fixtures**: Native mobile apps or separate microservices can't rely on a frontend dev server. Stand up a dedicated Express or OpenAPI-backed mock server instead.
- **You are validating authentication, cookies, or CORS**: Local mock middleware only imitates response payloads; it can't catch real backend `SameSite` cookie rejections, TLS issues, or reverse-proxy CORS headers.

---

## 2. Registering Connect middleware in the right order

Vite's development server (`ViteDevServer`) runs on **Connect**, a lightweight Node.js middleware stack. Connect executes registered handlers in order: calling `res.end()` finishes the HTTP response immediately, while calling `next()` passes control down the chain.

```mermaid
flowchart TD
    Req["Browser request (GET /api/v1/users/me)"] --> Mock["Custom mock middleware (pre)"]
    Mock -->|"Matched path and method"| Res["Return JSON response (res.end)"]
    Mock -->|"Unmatched: call next()"| Vite["Vite built-in middleware (ESM, static, HTML)"]
    Vite --> App["Serve module, asset, or SPA fallback"]
```

Inside `configureServer(server)`, *where* you register your handler controls whether it runs before or after Vite's internal middleware:

- **Pre-middleware (before Vite's built-ins)**: Calling `server.middlewares.use(...)` directly inside `configureServer` intercepts requests before Vite's static file serving, ESM transforms, and SPA `index.html` fallback. API mocks belong here so `/api/...` routes don't fall through to `index.html`.
- **Post-middleware (after Vite's built-ins)**: Returning a function from `configureServer` registers middleware that runs after Vite's internal stack—useful for custom 404 handlers or fallback logging, not API interception.

Always match both the HTTP method and the pathname (stripping query strings) so a mock route never swallows unrelated Vite requests. Splitting `req.url` on `?` ensures a request like `GET /api/v1/products?category=laptop&page=2` still resolves to the `/api/v1/products` handler. When a fixture needs pagination or filtering behavior, parse `new URL(req.url, 'http://localhost').searchParams` inside the handler's `response(req, body)` callback rather than registering separate static routes for each query combination. That keeps the route table small while still letting the UI test sorting, empty search results, and page boundaries.

---

## 3. Implementing delays, responses, and fall-through

Keep HTTP transport plumbing inside the plugin and move scenario data into a separate handler array. That keeps `vite.config.ts` readable and makes it easy to update fixtures when the API contract changes.

### 3.1 Writing `vite-plugin-dev-mock`

```typescript
// plugins/vite-plugin-dev-mock.ts
import type { Plugin, ViteDevServer } from 'vite';
import type { IncomingMessage, ServerResponse } from 'node:http';

export interface MockHandler {
  url: string;
  method: 'GET' | 'POST' | 'PUT' | 'DELETE' | 'PATCH';
  status?: number;
  delay?: number;
  response: (req: IncomingMessage, body?: any) => any;
}

export interface DevMockOptions {
  prefix?: string;
  handlers: MockHandler[];
}

export function devMockPlugin(options: DevMockOptions): Plugin {
  const prefix = options.prefix || '/api';

  // Parse the HTTP request body
  const parseRequestBody = (req: IncomingMessage): Promise<any> => {
    return new Promise((resolve) => {
      let bodyStr = '';
      req.on('data', (chunk) => {
        bodyStr += chunk;
      });
      req.on('end', () => {
        try {
          resolve(bodyStr ? JSON.parse(bodyStr) : {});
        } catch {
          resolve(bodyStr);
        }
      });
    });
  };

  return {
    name: 'vite-plugin-dev-mock',
    // Run only when serving
    apply: 'serve',

    configureServer(server: ViteDevServer) {
      console.log('\x1b[35m[vite-plugin-dev-mock]\x1b[0m Scanning mock endpoint handlers...');

      options.handlers.forEach((h) => {
        const methodTag = h.method === 'POST' ? '\x1b[33m[POST]\x1b[0m' : '\x1b[32m[GET]\x1b[0m ';
        console.log(`  \x1b[32m✔\x1b[0m ${methodTag}   ${h.url.padEnd(26)} (delay: ${h.delay || 0}ms, status: ${h.status || 200})`);
      });

      // Add the mock before Vite's built-in middleware
      server.middlewares.use(async (req: IncomingMessage, res: ServerResponse, next: () => void) => {
        const reqUrl = req.url?.split('?')[0];
        const reqMethod = req.method?.toUpperCase();

        if (!reqUrl || !reqUrl.startsWith(prefix)) {
          return next(); // Continue through Vite for non-API requests
        }

        // Match a registered handler
        const matchedHandler = options.handlers.find(
          (h) => h.url === reqUrl && h.method === reqMethod
        );

        if (!matchedHandler) {
          return next();
        }

        // Parse the body and simulate latency
        const parsedBody = reqMethod !== 'GET' ? await parseRequestBody(req) : undefined;
        const delayMs = matchedHandler.delay || 0;
        const statusCode = matchedHandler.status || 200;

        setTimeout(() => {
          const responseData = matchedHandler.response(req, parsedBody);

          res.writeHead(statusCode, {
            'Content-Type': 'application/json; charset=utf-8',
            'X-Powered-By': 'Vite-Dev-Mock-Plugin',
            'X-Mock-Latency': `${delayMs}ms`,
          });
          res.end(JSON.stringify(responseData, null, 2));
        }, delayMs);
      });

      console.log('\x1b[35m[vite-plugin-dev-mock]\x1b[0m Connect middleware stack initialized successfully.');
    },
  };
}
```

### 3.2 Defining mock route handlers

Each handler receives the raw request and parsed body, so a single route can return both success and validation-failure payloads instead of serving static JSON only.

```typescript
// mock/handlers.ts
import type { MockHandler } from '../plugins/vite-plugin-dev-mock';

export const mockHandlers: MockHandler[] = [
  {
    url: '/api/v1/health',
    method: 'GET',
    delay: 0,
    status: 200,
    response: () => ({ status: 'UP', timestamp: new Date().toISOString() }),
  },
  {
    url: '/api/v1/users/me',
    method: 'GET',
    delay: 80,
    status: 200,
    response: () => ({
      id: 'usr_9921',
      name: 'Namju Kim',
      role: 'STAFF_ENGINEER',
      department: 'Platform Architecture',
    }),
  },
  {
    url: '/api/v1/auth/login',
    method: 'POST',
    delay: 150,
    status: 200,
    response: (_req, body) => {
      if (body?.email === 'engineer@namju.kim') {
        return {
          code: 'SUCCESS',
          message: 'Authentication succeeded.',
          data: {
            accessToken: 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.e30.mock_signature',
            user: {
              id: 'usr_9921',
              name: 'Namju Kim',
              role: 'STAFF_ENGINEER',
            },
          },
        };
      }
      return { code: 'UNAUTHORIZED', message: 'The email or password is incorrect.' };
    },
  },
  {
    url: '/api/v1/products',
    method: 'GET',
    delay: 100,
    status: 200,
    response: () => [
      { id: 'prod_1', name: 'MacBook Pro 16', price: 3690000, stock: 12 },
      { id: 'prod_2', name: 'Studio Display', price: 2090000, stock: 5 },
    ],
  },
  {
    url: '/api/v1/orders',
    method: 'POST',
    delay: 200,
    status: 201,
    response: (_req, body) => ({
      orderId: 'ord_' + Date.now(),
      totalAmount: body?.amount || 0,
      status: 'PAID',
    }),
  },
];
```

### 3.3 Registering the plugin in `vite.config.ts`

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import { devMockPlugin } from './plugins/vite-plugin-dev-mock';
import { mockHandlers } from './mock/handlers';

export default defineConfig({
  plugins: [
    devMockPlugin({
      prefix: '/api',
      handlers: mockHandlers,
    }),
  ],
});
```

---

## 4. Verifying the developer workflow and failure branches

Start the dev server with `npm run dev` and confirm the registered endpoints appear in the startup log before testing from the browser or `curl`.

![Vite startup with the mock routes registered](/assets/images/2026-09-25/vite-mock-middleware-server-boot.png)
_Figure 1. Vite dev server startup printing the registered Connect middleware mock routes._

Next, send a `POST` request to `/api/v1/auth/login` on the Vite port with `curl` and inspect both the response headers and the JSON payload.

![curl response showing Vite mock headers and the JSON body](/assets/images/2026-09-25/vite-mock-middleware-curl-test.png)
_Figure 2. A `curl` request against the Vite dev port returning the simulated 154 ms latency and custom mock headers._

In the captured run:
- The endpoint returned `HTTP 200 OK` after the configured delay (154 ms observed).
- `X-Powered-By: Vite-Dev-Mock-Plugin` and `X-Mock-Latency: 154ms` made it obvious in DevTools that the response came from the local mock rather than a proxied backend.

Don't stop after verifying the happy path. Exercise slow responses to confirm loading spinners stay visible and duplicate clicks are guarded, send invalid credentials to confirm error messages render cleanly, and test a nonmatching asset URL to make sure Vite's module and HMR traffic still passes through untouched.

---

## 5. Keeping mocks out of production and handling edge cases

Local mocks are safe only when the boundary between dev tooling and production bundles stays airtight.

> **Production and middleware pitfalls**:
> 1. **Enforce `apply: 'serve'` and never import `mock/handlers.ts` from `src/`**: `configureServer` doesn't execute during `vite build`, but keeping `apply: 'serve'` explicit and keeping handler files outside your client import graph guarantees dummy JWTs and test accounts never leak into production JavaScript.
> 2. **Avoid overly broad prefixes or missing `return next()`**: Setting `prefix: '/'` or forgetting to return `next()` on unmatched paths can swallow `/@vite/client`, HMR updates, or static assets.
> 3. **Guard async stream errors**: Because Connect doesn't automatically catch rejected promises in older middleware patterns, wrap body parsing and handler execution in `try/catch` in larger plugins so malformed payloads return a clean `500` JSON response instead of hanging the request.
{: .prompt-warning }

Once the core middleware is stable, two Vite server hooks make day-to-day testing faster:

- **Live error toggles via `server.ws`**: Send custom WebSocket events from a small dev-only panel to flip routes into HTTP 500 or HTTP 401 mode on demand, letting you verify error boundaries and token-refresh retry loops without editing files.
- **Hot-reloading handler files via `server.watcher`**: Watch `mock/*.ts` and swap the active handler array atomically on change so you can adjust fixtures without restarting `vite dev`.

---

## 6. Pre-deployment checklist and summary

Putting lightweight API mocks inside Vite's Connect stack eliminates extra local processes and CORS boilerplate while keeping fixtures close to the UI code. Before rolling it out to a team, check these four items:

- [ ] Confirm `apply: 'serve'` is set on the plugin and inspect `dist/` after `npm run build` to verify zero mock routes or dummy tokens exist in the bundle.
- [ ] Verify that non-API module, static asset, and HMR requests pass cleanly through `return next()`.
- [ ] Exercise success, delayed-loading, invalid-input, and error-status (`401`/`500`) branches against the UI.
- [ ] Switch off the mock plugin when integrating with staging or production APIs so real authentication, cookies, and CORS rules are tested end to end.

{% linkpreview "https://vite.dev/guide/api-plugin.html" %}
