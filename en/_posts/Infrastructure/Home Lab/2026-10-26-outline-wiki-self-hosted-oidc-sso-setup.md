---
title: "Self-hosting Outline Wiki with Authelia OIDC and local storage"
description: "Run Outline Wiki in Docker Compose with Authelia OIDC SSO, local file storage instead of S3, PostgreSQL, Redis, and Gmail SMTP notifications."
date: 2026-10-26 10:00:00 +0900
tags: [docker-compose, homelab, sso, oidc, postgresql]
alt_url: /posts/outline-wiki-self-hosted-oidc-sso-setup/
mermaid: true
---

> Cloud note tools like Notion get awkward when you want to document internal server IPs, network topologies, or private runbooks. Here is how I self-hosted Outline Wiki with Authelia OIDC single sign-on, local volume file storage instead of S3, and Gmail SMTP alerts.

> Tested with Outline (`outlinewiki/outline:latest`), PostgreSQL, Redis 8 Alpine, Authelia OIDC, and Nginx Proxy Manager on Docker Compose.
{: .prompt-info }

---

## Why Outline fits a homelab knowledge base

I used to keep server runbooks and study notes in cloud SaaS tools, and three annoyances kept showing up:

- If external internet drops, local infrastructure documentation goes unreachable right when you need it for recovery.
- Storing private network diagrams, internal hostnames, and runbooks on a third-party cloud feels unnecessary when you already run a home server.
- SaaS tools don't integrate with a local SSO portal, leaving yet another account and session lifecycle to manage.

**Outline** is an open-source React and Node.js wiki with fast Markdown editing, slash (`/`) commands, code syntax highlighting, real-time collaboration, and nested document trees.

One design choice to know upfront: Outline has **no built-in username/password registration**. It delegates authentication completely to an external identity provider (OIDC, Google, Slack, etc.). Because I already run [Authelia as an OIDC provider](/en/posts/authelia-nginx-proxy-manager-sso-forward-auth/) backed by [LLDAP](/en/posts/lldap-lightweight-directory-service-homelab/), Outline plugs straight into the existing identity stack.

| Option | Auth model | Required dependencies | File storage | Best fit |
| :--- | :--- | :--- | :--- | :--- |
| **Outline (local storage)** | External OIDC/OAuth2 required | PostgreSQL + Redis + IdP | Local Docker volume (`FILE_STORAGE=local`) | Homelabs already running Authelia/Authentik that want Notion-like editing |
| **Wiki.js** | Built-in local auth + OIDC/LDAP | PostgreSQL (or SQLite/MySQL) | DB, Git sync, or local storage | Docs needing bidirectional Git sync or flexible editors |
| **BookStack** | Built-in local auth + OIDC/LDAP | MySQL/MariaDB | Local filesystem or S3 | Standalone wikis when you don't want to run an OIDC IdP or Redis |

**When not to use Outline or local file storage**: If your homelab doesn't already run an OIDC IdP and Redis, spinning up those extra services just to host a personal wiki adds unnecessary operational weight—BookStack or Wiki.js is simpler standalone. Likewise, if you plan to run multiple Outline replicas behind a load balancer, `FILE_STORAGE: local` won't share uploads across containers. In that case, point Outline at an S3-compatible store like [MinIO](/en/posts/minio-s3-compatible-object-storage-homelab/). For a single-node homelab, a named Docker volume saves you an entire extra service.

---

## Outline Wiki architecture and how it works

Outline sits behind Nginx Proxy Manager on `proxy_network` and shares the central [PostgreSQL and Redis stack](/en/posts/homelab-v2-postgresql-redis-database-stack/) on `database_network`. Attachments write directly into a local volume mounted at `/var/lib/outline/data`, while document invites and notifications go out over Gmail SMTP on port `465`.

```mermaid
flowchart TD
    User["Browser"] -->|"HTTPS (outline.namju.kim)"| NPM["Nginx Proxy Manager"]
    NPM -->|"proxy_network (3000)"| Outline["Outline Wiki (Node.js)"]
    Outline -->|"OIDC token exchange"| Auth["Authelia SSO"]
    Outline -->|"Documents & history"| PG["PostgreSQL (outline DB)"]
    Outline -->|"Sessions & Pub/Sub"| RD["Redis 8 (Alpine)"]
    Outline -.->|"Invites & alerts (SMTP 465)"| Gmail["Gmail SMTP"]
```

Looking one layer deeper explains why Outline requires both PostgreSQL and Redis. PostgreSQL stores durable state: document content, collection hierarchies, revision history, and user permissions. Redis handles active session caching, WebSocket Pub/Sub fan-out when multiple tabs or collaborators edit the same page simultaneously, and background job queues for search indexing and outbound email delivery. Binary attachments stay out of the database on the `outline_data` volume so database dumps stay compact.

Because Outline runs strictly as a backend service on port `3000` inside `proxy_network`, it never binds a host port directly. Nginx Proxy Manager terminates TLS for `outline.namju.kim`, forwards standard HTTPS requests and WebSocket upgrades to the container, and leaves user authentication to Outline's built-in OIDC client rather than layering a redundant Forward Auth gate on top. That avoids double login prompts and keeps API tokens and mobile/PWA sessions working as expected.

---

## Outline Docker Compose configuration

Here is `services/knowledge/docker-compose.yaml`. Generate distinct 32-byte hex values for `OUTLINE_SECRET_KEY` and `OUTLINE_UTILS_SECRET` with `openssl rand -hex 32` and store them in `.env`.

```yaml
# services/knowledge/docker-compose.yaml
name: knowledge

services:
  outline:
    image: outlinewiki/outline:latest
    container_name: outline
    restart: unless-stopped
    environment:
      TZ: Asia/Seoul
      NODE_ENV: production
      PORT: "3000"

      # Public URL and reverse proxy trust
      URL: https://outline.namju.kim
      FORCE_HTTPS: "false"
      PROXY_HEADERS_TRUSTED: "true"

      # App secrets (generate with: openssl rand -hex 32)
      SECRET_KEY: ${OUTLINE_SECRET_KEY:?required}
      UTILS_SECRET: ${OUTLINE_UTILS_SECRET:?required}

      # PostgreSQL and Redis connections
      DATABASE_URL: "postgres://outline_user:${OUTLINE_DB_PASSWORD}@postgres:5432/outline"
      PGSSLMODE: disable
      REDIS_URL: redis://redis:6379

      # Local volume storage without AWS S3 (25 MB upload limit)
      FILE_STORAGE: local
      FILE_STORAGE_LOCAL_ROOT_DIR: /var/lib/outline/data
      FILE_STORAGE_UPLOAD_MAX_SIZE: "26214400"

      # Authelia OIDC SSO endpoints
      OIDC_CLIENT_ID: outline
      OIDC_CLIENT_SECRET: ${OUTLINE_OIDC_SECRET:?required}
      OIDC_AUTH_URI: https://auth.namju.kim/api/oidc/authorization
      OIDC_TOKEN_URI: https://auth.namju.kim/api/oidc/token
      OIDC_USERINFO_URI: https://auth.namju.kim/api/oidc/userinfo
      OIDC_USERNAME_CLAIM: preferred_username
      OIDC_DISPLAY_NAME: Authelia
      OIDC_SCOPES: "openid offline_access profile email"

      # Outbound email notifications (Gmail App Password)
      EMAIL_ENABLED: "true"
      SMTP_HOST: smtp.gmail.com
      SMTP_PORT: 465
      SMTP_SECURE: true
      SMTP_USERNAME: ${OUTLINE_SMTP_USER:?required}
      SMTP_PASSWORD: ${OUTLINE_SMTP_PASSWORD:?required}
      SMTP_FROM_EMAIL: ${OUTLINE_SMTP_FROM_EMAIL:?required}
      SMTP_REPLY_EMAIL: ${OUTLINE_SMTP_FROM_EMAIL:?required}

    volumes:
      - outline_data:/var/lib/outline/data

    networks:
      - proxy_network
      - database_network

volumes:
  outline_data:

networks:
  proxy_network:
    external: true
  database_network:
    external: true
```

### Preventing reverse-proxy redirect loops

When Outline runs behind Nginx Proxy Manager, two flags prevent the most common startup failure:

- **`PROXY_HEADERS_TRUSTED: "true"`**: Tells Outline to trust `X-Forwarded-Proto` and `X-Forwarded-For` from Nginx. Without it, Outline assumes incoming requests arrived over plain HTTP and bounces browsers into an infinite redirect loop.
- **`FORCE_HTTPS: "false"`**: Leaves TLS termination strictly to Nginx Proxy Manager instead of having Node.js issue conflicting HTTPS redirects.

Setting `FILE_STORAGE_UPLOAD_MAX_SIZE: "26214400"` caps individual uploads at 25 MB. For Gmail SMTP on port `465` (`SMTP_SECURE: true`), enable 2FA on your Google account and generate a dedicated App Password rather than using your primary password.

---

## Registering Outline as an Authelia OIDC client

Add the `outline` client under `identity_providers.oidc.clients` in `identity/authelia/configuration.yml` and restart Authelia:

```yaml
# identity/authelia/configuration.yml (Outline OIDC excerpt)
      - client_id: outline
        client_name: Outline
        client_secret: '$pbkdf2-sha512$310000$/xmjkLoxQOA.zHN4vXwdqg$OXtGoOfLtdVVDA8Y0EiZ.zaSffbl/f9U8KKg8g7yUbTrLV6MIcsVGirISKsM7bfe5MPcia8sCNcFsEbj5S8mxg'
        public: false
        authorization_policy: one_factor
        require_pkce: false
        redirect_uris:
          - https://outline.namju.kim/auth/oidc.callback
        scopes:
          - openid
          - offline_access
          - profile
          - email
        response_types:
          - code
        grant_types:
          - authorization_code
          - refresh_token
        token_endpoint_auth_method: client_secret_post
```

Pay close attention to two fields here:

- **`redirect_uris`**: Must match `https://outline.namju.kim/auth/oidc.callback` exactly. Any trailing slash or path mismatch causes Authelia to reject the authorization request with `invalid_redirect_uri`.
- **`scopes` and `grant_types`**: Include `offline_access` and `refresh_token` alongside `email` and `profile` so Outline can exchange the authorization code at `OIDC_TOKEN_URI`, fetch `preferred_username` from `OIDC_USERINFO_URI`, and refresh sessions without forcing constant re-authentication.

---

## Starting the stack and verifying SSO login

Bring up the container and check `docker logs outline` to verify that PostgreSQL migrations complete and Redis connects cleanly:

```bash
docker compose up -d
```

Open `https://outline.namju.kim` in your browser. You should see Outline's sign-in screen with a **Continue with Authelia** button.

```mermaid
flowchart TD
    Step1["1. Open outline.namju.kim"] --> Step2["2. Click Continue with Authelia"]
    Step2 --> Step3["3. Sign in on auth.namju.kim (LLDAP)"]
    Step3 --> Step4["4. Approve consent & enter workspace"]
```

Clicking the button redirects to `auth.namju.kim`. After signing in with your LLDAP account and approving the OIDC consent prompt, Outline creates your workspace user automatically and drops you into the editor. Paste or upload a test image to confirm it writes straight to `/var/lib/outline/data` and renders without delay over the local network.

If sign-in fails right after Authelia redirects back to `/auth/oidc.callback`, check `docker logs outline` alongside `docker logs authelia`. Most callback errors trace back to one of three mismatches: the plaintext `OIDC_CLIENT_SECRET` in Outline's `.env` doesn't match the PBKDF2 digest stored in Authelia, `OIDC_TOKEN_URI` cannot be resolved from inside the Outline container, or `redirect_uris` in Authelia contains a stray trailing slash. Fixing the mismatched value and restarting the affected container clears the error without needing to reset the database.

---

## Production caveats and checklist

Once Outline is running, two configuration details commonly trip up upgrades and backups if overlooked.

> **Local volume permissions (`UID 1001`) and synchronized backups**: Outline's container runs as a non-root user (`nodejs`, UID `1001`). Named Docker volumes handle ownership automatically, but if you switch to a host bind mount, run `chown -R 1001:1001` on the host directory or image uploads will fail with `EACCES`. Because attachment metadata lives in PostgreSQL while binary files live in `outline_data`, always back up both together on the same schedule so restored documents don't end up with broken image links.
{: .prompt-warning }

> **WebSockets in Nginx Proxy Manager**: Outline relies on WebSockets for real-time collaborative editing and live document updates. Make sure **Websockets Support** is toggled on in the Nginx Proxy Manager host settings for `outline.namju.kim`.
{: .prompt-info }

Before migrating your notes into Outline, verify these four items:

- [ ] **Websockets Support** is enabled on the `outline.namju.kim` proxy host in Nginx Proxy Manager
- [ ] Both the `outline` PostgreSQL database and the `outline_data` volume are backed up together on the same schedule
- [ ] `OUTLINE_SMTP_PASSWORD` uses a dedicated Gmail App Password (with 2FA enabled), not your primary Google password
- [ ] Signing out and back in works cleanly through Authelia without redirect loops or `invalid_redirect_uri` errors

{% linkpreview "https://docs.getoutline.com/s/hosting" %}
