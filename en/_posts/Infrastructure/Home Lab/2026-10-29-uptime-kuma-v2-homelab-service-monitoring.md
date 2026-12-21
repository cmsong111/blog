---
title: "Monitoring homelab containers with Uptime Kuma v2 and Authelia"
description: "Deploy Uptime Kuma v2 across Docker networks to monitor PostgreSQL, Redis, Gitea, and Outline, with Authelia Forward Auth gating dashboard access."
date: 2026-10-29 10:00:00 +0900
tags: [docker-compose, homelab, monitoring, healthcheck, sso]
alt_url: /posts/uptime-kuma-v2-homelab-service-monitoring/
mermaid: true
---

> When a shared database or identity container silently crashes in a homelab, every downstream app fails at once. Here is how I deployed Uptime Kuma v2 across three Docker networks to watch container lifecycles and internal ports while locking the dashboard behind Authelia Forward Auth.

> Tested with Uptime Kuma v2 (`louislam/uptime-kuma:2`), Docker Compose, Nginx Proxy Manager, and Authelia Forward Auth.
{: .prompt-info }

---

## Why Uptime Kuma v2 fits as a homelab control plane

In a multi-stack homelab, core infrastructure containers sit directly beneath everything else:

- If PostgreSQL or Redis goes down, Authelia, Gitea, and Outline all break together.
- If LLDAP stalls, every SSO login across the domain fails.
- If Nginx Proxy Manager fails to renew a TLS certificate, external access drops across every subdomain.

You want a lightweight monitor that catches both container exits and internal port failures quickly. **Uptime Kuma v2 (`louislam/uptime-kuma:2`)** builds on v1 (which I covered in my earlier [Uptime Kuma v1 guide](/en/posts/uptime-kuma-service-monitoring-status-page/)) with a faster backend engine, cleaner notification pipelines, and improved tag and status-page management—while staying light enough to run continuously on a small server.

| Tool | Primary strength | Resource cost | Best fit |
| :--- | :--- | :--- | :--- |
| **Uptime Kuma v2** | HTTP/TCP/Docker container probes + instant alerts + status pages | Lightweight (single container) | Fast up/down health checks and push notifications for homelabs |
| **Prometheus + Grafana** | Time-series metrics, CPU/RAM graphs, PromQL alerting | Moderate (exporters + TSDB + UI) | Deep resource trends, latency histograms, and long-term observability |
| **Docker `HEALTHCHECK` only** | Local container restart triggers | Zero extra containers | Self-healing single containers without external alerting |

**When Uptime Kuma isn't enough**: Uptime Kuma tells you *that* a service is down or slow to respond, not *why* its heap or database connection pool filled up. Pair it with [Prometheus and Grafana](/en/posts/grafana-homelab-dashboard-alerting-setup/) if you also need historical resource metrics and bottleneck analysis.

### v1 to v2 migration notes

If you are upgrading from Uptime Kuma v1 (`louislam/uptime-kuma:1`), **back up the entire `uptime_kuma_data` (`/app/data`) volume before switching the image tag to `:2`**. On first boot, v2 runs an automatic SQLite schema migration that cannot be rolled back cleanly to v1. Uptime Kuma v2 also introduces an external MariaDB backend option for large installations, though for a homelab with a few dozen monitors, sticking with the built-in SQLite store keeps your monitoring stack independent from the database it monitors.

---

## Multi-network topology and socket isolation

Because Uptime Kuma needs to probe internal database ports, CI services, and web endpoints without publishing those internal ports to the host or internet, I attach it to three isolated Docker networks:

- **`proxy_network`**: Serves the dashboard at `health.namju.kim` through Nginx Proxy Manager and lets Uptime Kuma reach web apps on the proxy tier.
- **`database_network`**: Runs direct TCP checks against `postgres:5432` and `redis:6379` over internal Docker DNS.
- **`monitoring_network`**: Probes internal services such as Gitea and the Actions runner.

```mermaid
flowchart TD
    Admin["Admin Browser"] -->|"health.namju.kim"| NPM["Nginx Proxy Manager"]
    NPM -->|"Forward Auth (group:admin)"| Auth["Authelia SSO"]
    NPM -->|"proxy_network (3001)"| UK["Uptime Kuma v2"]
    UK -->|"Inspect container states"| Sock["/var/run/docker.sock (:ro)"]
    UK -->|"TCP 5432 / 6379"| NetDB["database_network (PG, Redis)"]
    UK -->|"Internal service checks"| NetMon["monitoring_network (Gitea, Runner)"]
```

To inspect container lifecycle states (`running`, `restarting`, `exited`) directly, the container mounts `/var/run/docker.sock` with `:ro`. Keep in mind that on Linux, `:ro` on a Unix domain socket does not block Docker API write requests—I cover that exact security boundary and the socket-proxy alternative in the caveats section below.

---

## Uptime Kuma v2 Docker Compose configuration

Here is `monitoring/docker-compose.yaml`. Omitting a `ports:` block ensures port `3001` is only reachable through Nginx Proxy Manager over `proxy_network`, never directly on the host interface.

```yaml
# monitoring/docker-compose.yaml
name: monitoring

services:
  uptime-kuma:
    image: louislam/uptime-kuma:2
    container_name: uptime-kuma
    restart: unless-stopped
    environment:
      TZ: Asia/Seoul
    volumes:
      - uptime_kuma_data:/app/data
      # Mount host Docker socket to inspect container health states
      - /var/run/docker.sock:/var/run/docker.sock:ro
    networks:
      - proxy_network
      - monitoring_network
      - database_network

volumes:
  uptime_kuma_data:

networks:
  proxy_network:
    external: true
  monitoring_network:
    external: true
  database_network:
    external: true
```

All monitor definitions, notification channels, and SQLite heartbeat history live inside `uptime_kuma_data`, so container upgrades and recreations preserve your setup automatically.

---

## Gating the dashboard with Authelia Forward Auth

A monitoring dashboard reveals internal container names, private hostnames, ports, and service topology. Even though Uptime Kuma has its own login form, I put [Authelia Forward Auth](/en/posts/authelia-nginx-proxy-manager-sso-forward-auth/) in front of `health.namju.kim` so only `group:admin` users can reach the app at all.

In `identity/authelia/configuration.yml`, the ACL rule restricts `health.namju.kim` to admins:

```yaml
# identity/authelia/configuration.yml (excerpt)
access_control:
  default_policy: deny
  rules:
    - domain: health.namju.kim
      subject:
        - "group:admin"
      policy: one_factor
```

Then, in Nginx Proxy Manager, create the `health.namju.kim` proxy host pointing to `uptime-kuma:3001` with **Websockets Support** enabled (Uptime Kuma's UI relies on Socket.IO for live updates), and paste the two Authelia snippets into the **Advanced** tab:

```nginx
include /snippets/authelia-location.conf;
include /snippets/authelia-authrequest.conf;
```

Unauthenticated visitors hitting `health.namju.kim` now get redirected straight to Authelia before a single byte reaches Uptime Kuma.

---

## Core monitors and instant alerts

Checking only whether a container is running misses cases where a process stays alive while returning HTTP `502` or serving an expired TLS certificate. Combining container probes, HTTPS endpoint checks, and internal TCP handshakes closes those blind spots:

| Monitor type | Target | Check method | What it catches |
| :--- | :--- | :--- | :--- |
| **Docker Container** | `postgres`, `redis`, `lldap`, `authelia`, `gitea`, `outline` | Docker socket inspection | Container crashes, OOM kills, restart loops |
| **HTTP(s)** | `https://auth.namju.kim/api/health` | HTTP `200 OK` | Authelia API health and TLS validity |
| **HTTP(s)** | `https://git.namju.kim/api/v1/version` | HTTP `200 OK` | Gitea web server responsiveness |
| **HTTP(s)** | `https://outline.namju.kim` | HTTP `200 OK` | Outline Wiki availability |
| **TCP Port** | `postgres:5432`, `redis:6379` | TCP handshake | Internal DB/cache port reachability |
| **TCP Port** | `git.namju.kim:2222` | TCP handshake | External Git SSH port binding |

### Wiring up Telegram or Discord alerts

Under **Settings → Notifications**, add a Telegram bot token and chat ID (or a Discord webhook URL) and enable **Default enabled on all new monitors**. That way every new probe automatically sends push alerts on failure without having to remember to attach a notification channel each time.

---

## Starting the stack and verifying network bindings

Create `monitoring_network` if it doesn't exist yet, start Uptime Kuma v2, and confirm all three network attachments:

```bash
# 1. Create the shared monitoring network (if missing)
docker network create monitoring_network

# 2. Start Uptime Kuma v2
docker compose up -d

# 3. Verify attached Docker networks
docker inspect uptime-kuma --format='{% raw %}{{range $net, $conf := .NetworkSettings.Networks}}{{$net}} {{end}}{% endraw %}'
# Output: proxy_network monitoring_network database_network
```

Open `https://health.namju.kim`, sign in through Authelia, and confirm that every Docker container, HTTP, and TCP monitor reports **UP**. Beyond clicking the **Test** button in notification settings, briefly stopping and restarting a non-critical test container confirms that both down and recovery alerts actually reach your phone.

---

## Production caveats and checklist

Before leaving the monitoring stack unattended, keep two operational boundaries in mind.

> **Reality of `/var/run/docker.sock:ro` and v1-to-v2 backups**: On Linux, mounting a Unix domain socket read-only (`:ro`) only prevents unlinking or modifying the socket file itself—it does **not** stop a process from sending write HTTP requests (`POST`/`DELETE`) to the Docker daemon over that socket. It is practical as a baseline in a single-admin homelab behind Authelia, but if you want true read-only API enforcement, place `tecnativa/docker-socket-proxy` in front of the socket and expose only `CONTAINERS=1`. Also remember to back up `uptime_kuma_data` before upgrading from v1 to v2 since the schema migration is one-way.
{: .prompt-warning }

> **Socket.IO and public status pages**: If you expose a public status page later, remember that Authelia Forward Auth on `health.namju.kim` blocks anonymous visitors. Either add an Authelia `bypass` rule for `/status/*` and `/assets/*`, or serve public status pages on a separate host.
{: .prompt-info }

Before wrapping up your monitoring setup, check these four items:

- [ ] **Websockets Support** is enabled in Nginx Proxy Manager for `health.namju.kim` so live Socket.IO updates don't disconnect
- [ ] `uptime_kuma_data` (SQLite DB and monitor history) is backed up regularly, including a pre-upgrade snapshot before moving from v1 to v2
- [ ] Alert delivery is verified with both the **Test** button and a brief stop/start of a non-critical test container
- [ ] All three external networks (`proxy_network`, `monitoring_network`, `database_network`) appear in `docker inspect uptime-kuma`

{% linkpreview "https://github.com/louislam/uptime-kuma" %}
