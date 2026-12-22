---
title: "Setting up trusted local HTTPS for a Vite app"
description: "Compare vite-plugin-basic-ssl with mkcert, issue a trusted localhost certificate safely, and verify TLS trust and HTTP/2 ALPN negotiation with curl."
date: 2026-08-31 12:00:00 +0900
tags: [vite, https, dev-server, security]
alt_url: /posts/vite-local-https-mkcert-setup/
mermaid: true
---

> I enable local HTTPS on Vite whenever I need to test an OAuth callback, verify `SameSite=None; Secure` cookies, debug a web app from a phone on the LAN, or inspect HTTP/2 negotiation. This guide compares `vite-plugin-basic-ssl` against `mkcert`, highlights key-handling pitfalls, and verifies both TLS trust and ALPN `h2` with `curl`.

---

## 1. Why local HTTPS matters beyond `localhost`

Modern browsers treat loopback origins such as `http://localhost` and `http://127.0.0.1` as potentially trustworthy, so some browser APIs work over plain HTTP on your own laptop. Once development moves closer to real production constraints, though, plain HTTP runs into hard walls:

1. **Secure-context APIs on LAN hostnames and mobile devices**:
   - APIs like `navigator.serviceWorker`, `window.crypto.subtle`, `navigator.geolocation`, and `navigator.mediaDevices.getUserMedia` require a secure context.
   - Even if those APIs run on `http://localhost`, opening the same dev server from a phone on your Wi-Fi network or via a custom local hostname (`local.my-app.internal`) blocks them immediately unless HTTPS is active.
2. **OAuth callbacks and strict cookie attributes**:
   - Many OAuth 2.0 and social login providers only accept `https://` redirect URIs.
   - Cookies carrying `SameSite=None; Secure` or `__Host-` prefixes are rejected by browsers over plain HTTP.
3. **HTTP/2 protocol verification**:
   - Browsers negotiate HTTP/2 (`h2`) over TLS via ALPN (Application-Layer Protocol Negotiation). Serving over TLS confirms encryption works, but you still need to inspect the handshake to confirm HTTP/2 was actually selected.

---

## 2. Comparing `vite-plugin-basic-ssl` and `mkcert`

When adding HTTPS to Vite, you usually choose between a quick self-signed certificate (`vite-plugin-basic-ssl`) and a locally trusted CA (`mkcert`).

| Dimension | `vite-plugin-basic-ssl` | `mkcert` (+ `vite-plugin-mkcert`) |
| :--- | :--- | :--- |
| **Certificate type** | Generated self-signed certificate | Signed by a local root CA |
| **Setup effort** | Minimal (install and register one plugin) | Moderate (one-time local root CA install) |
| **Browser trust** | Shows a warning screen to bypass manually | Trusted cleanly with no warning |
| **Mobile and external devices** | Frequently rejected with no clean override | Trusted after installing the public `rootCA.pem` |
| **Best fit** | Short one-off protocol checks | Daily OAuth, cookie, and cross-device testing |

A self-signed certificate works fine for a five-minute test, but clicking past warnings grows tedious and mobile WebViews or strict HTTP clients often refuse self-signed certs outright. For ongoing team development, `mkcert` is far less fragile.

### When not to add local HTTPS

Local HTTPS isn't mandatory for every Vite repository:

- **Pure UI or component library work**: If your app doesn't touch OAuth callbacks, `Secure` cookies, camera/geolocation APIs, or LAN mobile testing, plain `http://localhost:5173` keeps onboarding fast with zero certificate setup.
- **Locked-down corporate workstations**: If endpoint security policies prohibit adding a user-generated root CA to the OS trust store (`mkcert -install`), use an IT-issued internal development certificate or a dedicated reverse proxy instead of fighting local trust stores.

---

## 3. Setting up `mkcert` and configuring Vite HTTPS

`mkcert` generates a local Certificate Authority unique to your machine, installs its public root into your OS and browser trust stores, and signs certificates for the exact local hostnames and IP addresses you pass in.

```mermaid
flowchart TD
    A["Install mkcert CLI"] --> B["Trust local root CA (mkcert -install)"]
    B --> C["Issue localhost cert & private key"]
    C --> D["Wire into Vite server.https"]
    D --> E["Trusted HTTPS dev server"]
```

### 3.1 Install `mkcert` and issue a certificate

On macOS, install `mkcert` with Homebrew, register the local root CA once, and generate a certificate in your project root:

```bash
# 1. Install mkcert
brew install mkcert

# 2. Trust the local root CA once
mkcert -install

# 3. Issue the localhost certificate and key in the project root
mkcert localhost 127.0.0.1 ::1
```

Running these commands writes `localhost.pem` (the certificate) and `localhost-key.pem` (the private key).

> **Security pitfall**: Add `*-key.pem` and `localhost*.pem` to `.gitignore` so private keys never enter Git history. Even more importantly, **never share or commit the local root CA private key (`rootCA-key.pem` inside `mkcert -CAROOT`)**. Anyone holding that key can sign trusted certificates for any domain on machines that trust your CA. Every developer should run `mkcert -install` locally to maintain their own isolated root CA.
{: .prompt-warning }

### 3.2 Configure `server.https` in `vite.config.ts`

Read the generated key and certificate with Node's `fs` module and pass them to `server.https`:

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import fs from 'node:fs';
import path from 'node:path';

export default defineConfig({
  server: {
    port: 5173,
    https: {
      key: fs.readFileSync(path.resolve(__dirname, 'localhost-key.pem')),
      cert: fs.readFileSync(path.resolve(__dirname, 'localhost.pem'))
    }
  }
});
```

### 3.3 Automating certificate generation with `vite-plugin-mkcert`

If you want `pnpm dev` to manage certificates automatically instead of keeping `.pem` files in the workspace, `vite-plugin-mkcert` handles generation for you. Check the installed Vite and plugin type definitions before adopting the boolean `https: true` option, as TypeScript option types can vary across Vite major versions.

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import mkcert from 'vite-plugin-mkcert';

export default defineConfig({
  plugins: [
    mkcert({
      hosts: ['localhost', '127.0.0.1', 'local.my-app.internal']
    })
  ],
  server: {
    port: 5173,
    https: true // The plugin supplies the certificate
  }
});
```

---

## 4. How TLS ALPN negotiates HTTP/2 in Vite

Enabling HTTPS on Vite also opens the door to **HTTP/2 multiplexing**. Under HTTP/1.1, browsers typically cap concurrent TCP connections per host at six, which can queue requests when a large native ESM app loads dozens of source modules at once.

```mermaid
sequenceDiagram
    autonumber
    actor Client as Browser / curl
    participant TLS as TLS handshake (ALPN)
    participant Vite as Vite HTTPS server
    Client->>TLS: Client Hello (ALPN: h2, http/1.1)
    TLS->>Vite: Validate mkcert certificate
    Vite-->>TLS: Server Hello (ALPN: h2 accepted)
    TLS-->>Client: TLS session established
    Client->>Vite: Parallel streams for main.tsx, App.tsx
    Vite-->>Client: Interleaved response frames (200 OK)
```

When ALPN negotiates `h2`, multiple module requests share one TCP connection as parallel streams. Keep two caveats in mind: HTTP/2 removes connection-level queuing, not server-side module transform time, and certain `server.proxy` configurations can cause Vite to fall back to HTTP/1.1. Specifically, Node's `http2` compatibility layer isn't compatible with every `http-proxy` WebSocket or raw TCP upgrade path, so Vite automatically steps down to HTTP/1.1 when a proxy rule is present in `server.proxy`. Always verify the negotiated protocol against your actual config rather than assuming `https://` guarantees HTTP/2.

Understanding that distinction saves time during performance audits. If your DevTools Network tab still shows `http/1.1` in the Protocol column after enabling `server.https`, check whether `server.proxy` is active before blaming your certificate or OS trust store. The certificate can be completely valid and trusted while the connection intentionally stays on HTTP/1.1.

---

## 5. Verifying the certificate and HTTP/2 negotiation

I verify local HTTPS in two steps: confirming the local CA and certificate names first, then checking TLS verification and ALPN with `curl`.

### 5.1 Checking `mkcert` installation and certificate output

![Terminal showing the mkcert local CA and localhost certificate creation](/assets/images/2026-08-31/mkcert-local-ca-install-terminal.png)
_Figure 1. `mkcert -install` registers the local root CA and issues a certificate covering `localhost`, `127.0.0.1`, and `::1`._

If you test from a phone over Wi-Fi, remember that a `localhost` certificate won't match your machine's LAN IP address. Re-issue the certificate with the LAN IP included, and install only the public `rootCA.pem` file (never `rootCA-key.pem`) onto the test phone.

### 5.2 Verifying TLS trust and HTTP/2 ALPN with `curl`

With Vite running on `https://localhost:5173/`, run `curl -Iv --http2 https://localhost:5173/` and inspect the handshake output:

![curl output showing that Vite negotiated HTTP/2 and passed certificate verification](/assets/images/2026-08-31/vite-https-http2-curl-verify-terminal.png)
_Figure 2. `curl -Iv --http2` confirms `* SSL certificate verify ok.`, `* ALPN: server accepted h2`, and an `HTTP/2 200` response._

Look for all three signals together: `* SSL certificate verify ok.`, `* ALPN: server accepted h2`, and `HTTP/2 200`. Don't pass `-k` (`--insecure`) during this check, or you'll skip the trust verification you're trying to prove. Keep in mind that `curl`, Chrome, Safari, and Firefox don't always read the exact same trust store: macOS Keychain covers Safari and Chrome, while Firefox uses its own NSS database (which `mkcert -install` updates automatically when `nss` is installed). If `curl` succeeds but Firefox still warns, re-run `mkcert -install` after installing `nss` and restart the browser. If you also forward API requests through Vite, repeat this check after setting up your [local API proxy](/en/posts/vite-server-proxy-cors-cookie-handling/).

---

## 6. Summary and team setup checklist

Trusted local HTTPS lets you validate OAuth redirects, `Secure` cookies, mobile LAN access, and HTTP/2 multiplexing under conditions much closer to production. Keep the setup safe and repeatable across a team with these four checks:

- [ ] Add `*-key.pem` and `localhost*.pem` to `.gitignore` so local certificate keys never enter version control.
- [ ] Document `mkcert -install` in your project README or setup script so every teammate generates an isolated local CA, and never share `rootCA-key.pem`.
- [ ] Include every hostname or LAN IP address your browser or mobile test devices actually visit when issuing the certificate.
- [ ] Run `curl -Iv --http2 https://localhost:5173/` (without `-k`) to verify both certificate trust (`SSL certificate verify ok`) and ALPN `h2` negotiation.

{% linkpreview "https://github.com/FiloSottile/mkcert" %}

{% linkpreview "https://developer.mozilla.org/en-US/docs/Web/Security/Secure_Contexts" %}
