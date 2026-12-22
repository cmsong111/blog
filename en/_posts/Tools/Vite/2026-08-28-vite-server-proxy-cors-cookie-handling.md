---
title: "Proxying API requests and cookies with Vite"
description: "Use Vite server.proxy to avoid local CORS friction, compare proxy alternatives, forward WebSockets, and rewrite Set-Cookie headers cleanly during development."
date: 2026-08-28 12:00:00 +0900
tags: [vite, dev-server, networking, security]
alt_url: /posts/vite-server-proxy-cors-cookie-handling/
mermaid: true
---

> Running a Vite SPA on port 5173 against a backend API on port 8080 puts the two servers on different origins even though both share `localhost`. I route local API traffic through Vite's `server.proxy` so the frontend keeps relative paths, avoids local CORS noise, and lets me inspect and adapt `Set-Cookie` headers without polluting backend code.

---

## 1. Why local CORS and session cookies fail for different reasons

A typical full-stack local setup splits the frontend and backend across two ports:

- **Frontend (Vite Dev Server)**: `http://localhost:5173`
- **Backend API (Spring Boot / Express)**: `http://localhost:8080`

Browsers enforce the **Same-Origin Policy (SOP)** based on the exact tuple of scheme, host, and port. Because the ports differ, `http://localhost:5173` and `http://localhost:8080` are cross-origin.

When local authentication breaks, it helps to separate two distinct browser checks instead of lumping them together under "CORS issues":

1. **Origin checks (CORS)**: Calling `http://localhost:8080` directly from `http://localhost:5173` requires the backend to return matching `Access-Control-Allow-Origin` and `Access-Control-Allow-Credentials` headers and to accept `OPTIONS` preflight requests.
2. **Cookie eligibility checks (`Set-Cookie`)**: Cookies don't include a port attribute, so two `localhost` ports can be same-site. Even so, `Domain`, `Path`, `SameSite`, and `Secure` still decide whether the browser stores and sends a cookie. If a staging or production-like backend issues `Domain=.backend.internal` or marks the cookie `Secure` over plain HTTP, enabling CORS alone won't make the browser keep that session.

Instead of adding temporary local-only CORS exceptions throughout the backend, putting Vite in front as a development reverse proxy keeps browser traffic on a single origin (`localhost:5173`) and mirrors how an API gateway or Nginx serves the app in production.

---

## 2. How Vite `server.proxy` works and how it compares to alternatives

Under the hood, Vite's dev server combines `connect` middleware with `http-proxy` to forward matching paths server-side.

```mermaid
sequenceDiagram
    autonumber
    actor Browser as Browser (5173)
    participant Vite as Vite Dev Server (5173)
    participant Backend as Backend API (8080)
    Note over Browser,Vite: Browser sees one origin (localhost:5173)
    Browser->>Vite: GET /api/v1/users/me (Cookie)
    Note over Vite: Match route, rewrite path, change Host
    Vite->>Backend: GET /v1/users/me (Host: 8080)
    Backend-->>Vite: 200 OK (Set-Cookie)
    Note over Vite: proxyRes hook adjusts Set-Cookie
    Vite-->>Browser: 200 OK (Set-Cookie: Path=/; SameSite=Lax)
```

Because `fetch('/api/v1/users/me')` stays on `localhost:5173`, the browser doesn't trigger CORS preflights. Before adopting `server.proxy`, though, compare it against the other two common local setups:

| Dimension | Vite `server.proxy` | Backend CORS headers | Local Nginx reverse proxy |
| :--- | :--- | :--- | :--- |
| **Runtime scope** | Dev server only (`vite dev`) | Shared across dev, staging, and prod | Matches production routing topology |
| **Setup overhead** | Minimal (`vite.config.ts` only) | Low (backend filter/middleware) | Moderate (Docker/Nginx config) |
| **Browser CORS preflights** | Eliminated (same-origin) | Active (`OPTIONS` + credentials rules) | Eliminated (same-origin) |
| **Cookie and TLS fidelity** | Can rewrite locally via `proxyRes` | Sensitive to cross-origin cookie rules | Reproduces production TLS and cookies |
| **Best fit** | Everyday SPA + single API dev | Separate frontend/API domains in prod | Multi-service routing or strict TLS tests |

### When not to rely on `server.proxy`

- **Your production app calls a separate API domain**: If production runs the SPA at `app.example.com` and calls `api.example.com` directly, hiding CORS behind `server.proxy` locally can mask missing `Access-Control-*` headers or broken `SameSite=None` cookie configurations until deployment.
- **You need to verify strict TLS cookie rules**: Stripping `Secure` in a `proxyRes` hook is a convenience for plain HTTP development. If your auth flow depends on `SameSite=None; Secure` or `__Host-` cookie prefixes, test over trusted local HTTPS using [mkcert with Vite](/en/posts/vite-local-https-mkcert-setup/) rather than weakening cookie flags.

---

## 3. Configuring HTTP and WebSocket proxy routes

Declare your proxy rules under `server.proxy` in `vite.config.ts`:

```typescript
// vite.config.ts
import { defineConfig } from 'vite';

export default defineConfig({
  server: {
    port: 5173,
    proxy: {
      // Proxy requests whose path starts with '/api'
      '/api': {
        target: 'http://localhost:8080',
        changeOrigin: true,
        rewrite: (path) => path.replace(/^\/api/, ''),
        secure: false,
        ws: true
      }
    }
  }
});
```

Here is what each option changes on the wire:

- **`target`**: Sets the upstream backend URL that receives forwarded traffic.
- **`changeOrigin: true`**: Rewrites the upstream `Host` header to `localhost:8080`. Virtual-hosted backends and Spring Boot / Nginx host checks often reject requests if the original `localhost:5173` host header passes through unchanged.
- **`rewrite`**: Adjusts the path before forwarding. Stripping `/api` sends `/api/v1/users` upstream as `/v1/users` while the browser keeps its original `/api/...` URL.
- **`secure: false`**: Disables TLS certificate verification when proxying to a local or staging backend using a self-signed certificate.
- **`ws: true`**: Enables WebSocket upgrade forwarding. Turn this on if your backend uses native WebSockets, SockJS, or STOMP over `/api`.

> **Production pitfall**: `server.proxy` exists **only inside the Vite development server (`vite` / `vite dev`)**. Static bundles emitted by `vite build` don't contain a proxy server. You must configure equivalent `/api` path rewriting, `Host` forwarding, and WebSocket upgrade headers in your production Nginx, Ingress, CloudFront, or API Gateway layer.
{: .prompt-warning }

---

## 4. Forwarding and rewriting `Set-Cookie` headers locally

When a login endpoint returns a `Set-Cookie` header scoped to a deployment domain (`Domain=.backend.internal`) or marked `Secure`, a plain-HTTP browser on `http://localhost:5173` drops it silently.

Vite's `configure` callback exposes the underlying `http-proxy` instance so you can hook `proxyReq`, `proxyRes`, and `error` events and rewrite response cookies for local development:

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import type { HttpProxy } from 'vite';

export default defineConfig({
  server: {
    port: 5173,
    proxy: {
      '/api': {
        target: 'http://localhost:8080',
        changeOrigin: true,
        rewrite: (path) => path.replace(/^\/api/, ''),
        configure: (proxy: HttpProxy.Server) => {
          // 1. Log the proxied request for debugging
          proxy.on('proxyReq', (proxyReq, req) => {
            console.log(`[vite:proxy] ${req.method} ${req.url} -> ${proxyReq.path}`);
          });

          // 2. Rework Set-Cookie on the upstream response
          proxy.on('proxyRes', (proxyRes, req, res) => {
            const setCookieHeaders = proxyRes.headers['set-cookie'];

            if (setCookieHeaders) {
              const rewrittenCookies = setCookieHeaders.map((cookieStr) => {
                return cookieStr
                  // Remove the upstream Domain to make the cookie host-only
                  .replace(/Domain=[^;]+;?/gi, '')
                  // Local HTTP example only: remove Secure
                  .replace(/Secure;?/gi, '')
                  // Set the local session policy to SameSite=Lax
                  .replace(/SameSite=Strict/gi, 'SameSite=Lax')
                  .trim();
              });

              // Return the rewritten headers to the browser
              proxyRes.headers['set-cookie'] = rewrittenCookies;
              console.log('[vite:proxy] Rewritten Set-Cookie for local dev:', rewrittenCookies);
            }
          });

          // 3. Handle an upstream connection failure
          proxy.on('error', (err, req, res) => {
            console.error('[vite:proxy] Proxy error encountered:', err.message);
          });
        }
      }
    }
  }
});
```

Node exposes `proxyRes.headers['set-cookie']` as an array of strings, so mapping over each entry preserves multiple cookies and avoids splitting on commas inside `Expires` timestamps. Leave attributes like `HttpOnly` untouched, and double-check that the cookie's `Path` still matches the browser-visible `/api` route—a valid domain won't help if `Path=/v1` prevents the browser from attaching the cookie to `/api/v1/...`.

Notice also how the `proxyReq` and `error` listeners pull their weight during daily debugging. When an API call unexpectedly returns `404` or hangs, the `proxyReq` log immediately shows the exact rewritten upstream path Vite sent to port `8080`, letting you tell a wrong `rewrite` regex apart from a missing backend route in one glance. Meanwhile, the `error` handler surfaces `ECONNREFUSED` or socket-reset failures cleanly in the Vite terminal when the backend server is still restarting, instead of leaving the browser with an opaque `500` status.

---

## 5. Verifying proxied API routes and cookie rewriting

When validating a proxy configuration, I test plain route forwarding first and session cookie persistence second so routing errors never get confused with authentication failures.

### 5.1 Checking forwarded API paths

Calling `/api/v1/users/me` against port `5173` confirms that Vite strips the `/api` prefix, forwards the request to `localhost:8080`, and returns the `200 OK` JSON payload under the frontend origin.

![Terminal showing the API response through the Vite development proxy](/assets/images/2026-08-28/vite-proxy-request-debug-terminal.png)
_Figure 1. Vite receives `/api/v1/users/me` on port 5173, strips the prefix, and returns the upstream 200 OK response._

### 5.2 Checking rewritten `Set-Cookie` headers

Next, trigger a login request and inspect the response headers returned by the proxy to confirm that the `proxyRes` hook rewrote the `Set-Cookie` attributes as expected.

![Terminal showing the session Set-Cookie header after rewriting](/assets/images/2026-08-28/vite-proxy-cookie-rewrite-terminal.png)
_Figure 2. The `proxyRes` hook outputs the adjusted `Set-Cookie` header for the browser-visible localhost origin._

Finish the check in browser DevTools: verify the cookie appears under Application -> Cookies with the expected attributes, then fire an authenticated follow-up request and confirm the browser sends the `Cookie` header back automatically. If the cookie appears in the response headers but never shows up in the storage table, check the warning triangle next to `Set-Cookie` in the Network panel—Chrome explains the exact rejection reason (such as `SameSite=None` without `Secure`, or a `Domain` mismatch).

---

## 6. Summary and production alignment checklist

Vite's `server.proxy` lets you keep relative `/api` calls across the frontend while avoiding local CORS friction and inspecting session cookies directly. The main discipline is treating the proxy as a development mirror of your production gateway rather than a substitute for it.

Verify these four points before shipping:

- [ ] Configure your frontend HTTP client (`fetch`, Axios) with a relative base path (`/api`) instead of hardcoding `http://localhost:8080`.
- [ ] Mirror the `/api` path rewrite, `Host` header handling, and WebSocket upgrade rules in your production Nginx, Ingress, or API Gateway configuration (`server.proxy` doesn't run in `vite build`).
- [ ] Keep `HttpOnly` intact during any local `Set-Cookie` rewrite and confirm the cookie `Path` matches the browser-visible `/api` prefix.
- [ ] Use trusted local HTTPS instead of stripping `Secure` when testing `SameSite=None; Secure` or `__Host-` cookie policies.

{% linkpreview "https://vite.dev/config/server-options.html" %}

{% linkpreview "https://developer.mozilla.org/en-US/docs/Web/HTTP/Reference/Headers/Set-Cookie" %}
