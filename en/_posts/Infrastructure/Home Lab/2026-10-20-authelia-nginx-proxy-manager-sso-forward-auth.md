---
title: "Setting up Authelia SSO and Forward Auth in Nginx Proxy Manager"
description: "Protect self-hosted dashboards with Authelia Forward Auth in Nginx Proxy Manager, backed by LLDAP, Redis, PostgreSQL, and OIDC single sign-on."
date: 2026-10-20 10:00:00 +0900
tags: [docker-compose, homelab, nginx, sso, oidc]
alt_url: /posts/authelia-nginx-proxy-manager-sso-forward-auth/
mermaid: true
---

> Exposing internal admin panels directly to the internet leaves every service defending itself against brute-force logins and framework CVEs. Here is how I put Authelia in front of Nginx Proxy Manager for Forward Auth and wired it up as an OIDC provider backed by LLDAP, Redis, and PostgreSQL.

> Tested with Authelia v4.38+, Nginx Proxy Manager, LLDAP, PostgreSQL, and Redis on Docker Compose.
{: .prompt-info }

---

## Why self-hosted services need a central auth gate

Once a homelab grows past a handful of containers, authentication turns into the weakest link. Admin tools like Portainer or Uptime Kuma ship with basic local login forms, inconsistent session timeouts, and little or no brute-force protection. If a CVE lands in one web UI's auth handler, an attacker can reach it directly because the reverse proxy forwards the HTTP packet untouched.

Forward Auth moves that security boundary up to the reverse proxy layer. Instead of letting the backend container decide whether a request is valid, Nginx asks a central identity gateway first. Unauthenticated traffic never reaches the upstream app.

I chose **Authelia** because a single lightweight binary covers both halves of a homelab auth stack:

1. **Forward Auth (`auth_request`)**: Sits in front of apps that don't speak OIDC (or admin panels where you want a second outer gate) and blocks unauthenticated HTTP requests inside Nginx.
2. **OIDC (OpenID Connect) provider**: Issues standard OAuth2/OIDC tokens for modern apps like [Gitea](/en/posts/gitea-rootless-docker-actions-runner-cicd/) and [Outline Wiki](/en/posts/outline-wiki-self-hosted-oidc-sso-setup/), so every service shares one central directory.

| Approach | Best fit | Strengths | Trade-offs |
| :--- | :--- | :--- | :--- |
| **Forward Auth** | Legacy dashboards, internal admin panels without OIDC | Protects any HTTP app at the proxy with zero app changes | Requires per-host Nginx snippets; breaks non-browser API or webhook clients unless paths are bypassed |
| **OIDC Provider** | Apps with native OIDC (Gitea, Outline, Portainer BE) | Clean app-level role/group mapping and native sessions | Every client needs a hashed secret and registered redirect URI |
| **Per-app local auth** | Standalone public apps or independent APIs | Keeps working even if the central SSO container is down | Fragmented passwords, no unified 2FA or central brute-force rate limiting |

**When not to use Forward Auth**: Don't put Forward Auth in front of webhook receivers, mobile sync APIs, or Git over HTTPS endpoints without adding explicit `bypass` rules in Authelia. Programmatic clients can't follow a `302` redirect to an HTML login form and will fail with `401` or unexpected redirect responses. For those routes, either add a targeted `bypass` rule or rely on native OIDC and API token authentication.

---

## How the Forward Auth pipeline works

When a browser requests a protected domain such as `health.namju.kim`, Nginx Proxy Manager doesn't forward the request straight to the backend. It first fires an internal subrequest to Authelia's `/api/authz/auth-request` endpoint with the original method, URL, and session cookies attached.

```mermaid
sequenceDiagram
    autonumber
    actor User as Browser
    participant NPM as Nginx Proxy Manager
    participant Auth as Authelia
    participant App as Backend (Uptime Kuma)

    User->>NPM: GET https://health.namju.kim
    NPM->>Auth: auth_request (check session cookie)
    alt Unauthenticated (401)
        Auth-->>NPM: 401 + Location (auth.namju.kim)
        NPM-->>User: 302 Redirect to login portal
        User->>Auth: Submit credentials (LLDAP)
        Auth-->>User: Set session cookie & redirect back
    else Authenticated (200)
        Auth-->>NPM: 200 OK + Remote-User / Groups
        NPM->>App: Proxy original request
        App-->>User: Render dashboard
    end
```

Under the hood, Nginx's `ngx_http_auth_request_module` holds the incoming request while waiting for Authelia's status code, without copying the request body. On failure, Authelia returns HTTP `401` along with a `Location` header pointing to `https://auth.namju.kim/?rd=...`. Nginx catches that `401` via `error_page 401 =302 $redirection_url;` and turns it into a browser redirect. Once the user signs in against [LLDAP](/en/posts/lldap-lightweight-directory-service-homelab/), Authelia writes the active session to Redis, sets a wildcard cookie scoped to `.namju.kim`, and sends the browser back to the original URL.

On subsequent requests to any other subdomain under `namju.kim`, the browser automatically sends that same session cookie. Authelia validates the cookie against Redis in memory without hitting LLDAP again, checks the requested domain against the `access_control` rules for the user's groups, and returns HTTP `200` with `Remote-User` and `Remote-Groups` headers populated. That keeps per-request latency low while still enforcing group-level isolation between admin panels and developer tools.

---

## Authelia Docker Compose and configuration

In `identity/docker-compose.yaml`, Authelia waits until LLDAP passes its health check before starting. I also set `X_AUTHELIA_CONFIG_FILTERS: template` so Authelia can read secret files—such as the OIDC RSA private key—directly inside `configuration.yml`.

```yaml
# identity/docker-compose.yaml (Authelia service excerpt)
  authelia:
    image: authelia/authelia:latest
    container_name: authelia
    restart: unless-stopped
    depends_on:
      lldap:
        condition: service_healthy
    environment:
      TZ: Asia/Seoul
      X_AUTHELIA_CONFIG_FILTERS: template
      AUTHELIA_AUTHENTICATION_BACKEND_LDAP_PASSWORD: "${LLDAP_ADMIN_PASSWORD:?required}"
      AUTHELIA_IDENTITY_VALIDATION_RESET_PASSWORD_JWT_SECRET: "${AUTHELIA_JWT_SECRET:?required}"
      AUTHELIA_SESSION_SECRET: "${AUTHELIA_SESSION_SECRET:?required}"
      AUTHELIA_STORAGE_ENCRYPTION_KEY: "${AUTHELIA_STORAGE_ENCRYPTION_KEY:?required}"
      AUTHELIA_STORAGE_POSTGRES_PASSWORD: ${AUTHELIA_DB_PASSWORD:?required}
    volumes:
      - ./authelia:/config
    networks:
      - proxy_network
      - identity_backend
      - database_network
```

### Core Authelia configuration (`authelia/configuration.yml`)

The configuration ties together four pieces: LLDAP for user and group lookups, Redis for low-latency active session checks, PostgreSQL (from the [shared homelab database stack](/en/posts/homelab-v2-postgresql-redis-database-stack/)) for persistent state and TOTP secrets, and domain-level access control rules defaulting to `default_policy: deny` so any unlisted subdomain is blocked automatically.

```yaml
# identity/authelia/configuration.yml
server:
  address: "tcp://:9091"

log:
  level: info

totp:
  issuer: "namju.kim"

authentication_backend:
  password_reset:
    disable: true
  password_change:
    disable: true
  ldap:
    implementation: custom
    address: "ldap://lldap:3890"
    base_dn: "dc=namju,dc=kim"
    additional_users_dn: "ou=people"
    users_filter: "(&(|({username_attribute}={input})({mail_attribute}={input}))(objectClass=person))"
    username_attribute: "uid"
    mail_attribute: "mail"
    display_name_attribute: "displayName"
    additional_groups_dn: "ou=groups"
    groups_filter: "(member={dn})"
    group_name_attribute: "cn"
    user: "uid=admin,ou=people,dc=namju,dc=kim"

access_control:
  default_policy: deny
  rules:
    - domain: health.namju.kim
      subject:
        - "group:admin"
      policy: one_factor

    - domain: traffic.namju.kim
      subject:
        - "group:admin"
      policy: one_factor

    - domain: git.namju.kim
      subject:
        - "group:developer"
      policy: one_factor

    - domain: outline.namju.kim
      subject:
        - "group:guest"
        - "group:admin"
        - "group:developer"
      policy: one_factor

session:
  cookies:
    - domain: "namju.kim"
      authelia_url: "https://auth.namju.kim"
      inactivity: "5 minutes"
      expiration: "1 hour"
      remember_me: "1 month"
  redis:
    host: redis
    port: 6379
    database_index: 0

storage:
  postgres:
    address: tcp://postgres:5432
    database: authelia
    username: authelia_user
    password: ${AUTHELIA_DB_PASSWORD:?required}

identity_providers:
  oidc:
    hmac_secret: "54c5a054c396ad124500b89b1e7d603b39ecbc35c37b26b9ce56d3bd921be7296423442308e23463289beb4ad3c169543e3b3b5c76e148692639e39cd0a3c5ca"
    jwks:
      - key: '{% raw %}{{ secret "/config/secrets/oidc/private.pem" | mindent 10 "|" | msquote }}{% endraw %}'
    clients:
      - client_id: portainer
        client_name: Portainer BE
        client_secret: "$pbkdf2-sha512$310000$gI2d1fup36kXKjCy.OvgqQ$1nvV5YblpBtrIOfBhvtEKvbnVKchCsxtZ64upAKVI/21jQr2crhPJOp/n/e49blfHkSjLRvF4ONuLywII9lt7w"
        public: false
        authorization_policy: one_factor
        redirect_uris:
          - https://portainer.namju.kim
        scopes:
          - openid
          - profile
          - groups
          - email
        response_types:
          - code
        grant_types:
          - authorization_code
        token_endpoint_auth_method: client_secret_post
```

### Generating hashed OIDC client secrets

Starting with Authelia v4.38, plaintext `client_secret` values are rejected at startup. Generate a random secret and its PBKDF2-SHA512 digest directly from the running container, store the digest in `configuration.yml`, and paste the plaintext value into the client app:

```bash
docker exec authelia \
  authelia crypto hash generate pbkdf2 \
  --variant sha512 \
  --random \
  --random.length 64 \
  --random.charset rfc3986
```

---

## Wiring up Nginx Proxy Manager snippets

To avoid pasting 30 lines of Nginx directives into every proxy host, mount a local snippets directory into Nginx Proxy Manager (`- ./npm/snippets:/snippets`) and drop in two reusable files.

### 1. Internal auth subrequest endpoint (`authelia-location.conf`)

This snippet marks `/internal/authelia/authz` as `internal;` so external browsers can't hit it directly, and disables request-body forwarding (`proxy_pass_request_body off;` plus an empty `Content-Length`) so large POST uploads aren't buffered through Authelia.

```nginx
# /snippets/authelia-location.conf
set $upstream_authelia http://authelia:9091/api/authz/auth-request;

location /internal/authelia/authz {
    internal;
    proxy_pass $upstream_authelia;

    proxy_set_header X-Original-Method $request_method;
    proxy_set_header X-Original-URL $scheme://$host$request_uri;
    proxy_set_header X-Forwarded-For $remote_addr;
    proxy_set_header Content-Length "";
    proxy_set_header Connection "";

    proxy_pass_request_body off;
    proxy_next_upstream error timeout invalid_header http_500 http_502 http_503;
    proxy_redirect http:// $scheme://;
    proxy_http_version 1.1;
    proxy_cache_bypass $cookie_session;
    proxy_no_cache $cookie_session;
    proxy_buffers 4 32k;
    client_body_buffer_size 128k;

    send_timeout 5m;
    proxy_read_timeout 240;
    proxy_send_timeout 240;
    proxy_connect_timeout 240;
}
```

### 2. Auth enforcement and header forwarding (`authelia-authrequest.conf`)

The second snippet invokes `auth_request`, copies identity headers (`Remote-User`, `Remote-Groups`, `Remote-Email`, `Remote-Name`) to the upstream service, and converts `401` responses into `302` redirects.

```nginx
# /snippets/authelia-authrequest.conf
auth_request /internal/authelia/authz;

auth_request_set $user $upstream_http_remote_user;
auth_request_set $groups $upstream_http_remote_groups;
auth_request_set $name $upstream_http_remote_name;
auth_request_set $email $upstream_http_remote_email;

proxy_set_header Remote-User $user;
proxy_set_header Remote-Groups $groups;
proxy_set_header Remote-Email $email;
proxy_set_header Remote-Name $name;

auth_request_set $redirection_url $upstream_http_location;
error_page 401 =302 $redirection_url;
```

---

## Applying the snippets and verifying the flow

In Nginx Proxy Manager, open any proxy host you want to protect (for example, `health.namju.kim`), switch to the **Advanced** tab, and include both snippets:

```nginx
include /snippets/authelia-location.conf;
include /snippets/authelia-authrequest.conf;
```

```mermaid
flowchart TD
    Browser["Browser (signed out)"] -->|"GET health.namju.kim"| NPM["Nginx Proxy Manager"]
    NPM -->|"Subrequest returns 401"| Redirect["302 to auth.namju.kim"]
    Redirect -->|"LLDAP login succeeds"| Cookie["Session cookie set (.namju.kim)"]
    Cookie -->|"Replay original request"| App["Uptime Kuma dashboard"]
```

Save the host and open `https://health.namju.kim` in a private browser window. Instead of seeing Uptime Kuma, you should land immediately on `https://auth.namju.kim`. Sign in with an LLDAP account belonging to `group:admin`, and Authelia sets the shared `.namju.kim` session cookie and redirects you back to the dashboard. Finally, inspect `docker logs authelia` to confirm clean startup with zero LDAP bind or Redis connection errors.

If the browser loops back to `auth.namju.kim` immediately after a successful login, check two things first: confirm the cookie `domain` in `configuration.yml` matches the shared parent domain (`namju.kim`), and verify that the target subdomain's ACL rule includes the exact LLDAP group name returned in `memberOf`. If Nginx returns `500` or `502` on every request, confirm that both `authelia` and Nginx Proxy Manager are attached to `proxy_network` and that `/snippets` is mounted at the expected container path.

---

## Production caveats and checklist

Before rolling Forward Auth and OIDC across every host in your homelab, watch out for two common operational pitfalls.

> **Container DNS caching and header spoofing**: `set $upstream_authelia http://authelia:9091/...` relies on Nginx Proxy Manager and Authelia sharing `proxy_network`. If you recreate the Authelia container and its IP changes while Nginx holds a stale DNS entry, add `resolver 127.0.0.11 valid=30s;` inside the location block so Nginx re-resolves Docker's embedded DNS. Also, never publish backend app ports directly to the host if the app trusts `Remote-User` headers—direct access bypasses NPM and opens the door to header spoofing.
{: .prompt-warning }

> **Cookie scope and TLS**: Authelia refuses to set session cookies over plain HTTP. Make sure `auth.namju.kim` and every protected subdomain terminate HTTPS at Nginx Proxy Manager under the same root domain (`namju.kim`).
{: .prompt-info }

Before enabling this across all hosts, verify these four items:

- [ ] `default_policy: deny` is set in `access_control`, with explicit group rules for every protected subdomain
- [ ] OIDC `client_secret` values are PBKDF2 digests generated via `authelia crypto hash generate pbkdf2`, never plaintext strings
- [ ] `X_AUTHELIA_CONFIG_FILTERS: template` is enabled whenever `{% raw %}{{ secret "..." }}{% endraw %}` is used in `configuration.yml`
- [ ] Webhook, API, and Git over HTTPS endpoints have explicit `bypass` rules or use native OIDC/token auth instead of Forward Auth

{% linkpreview "https://www.authelia.com/overview/prologue/introduction/" %}
