---
title: "Self-hosting Gitea CI/CD with a rootless Docker Actions runner"
description: "Deploy lightweight self-hosted Git and CI/CD with Gitea, Authelia OIDC login enforcement, and a rootless Docker-in-Docker Actions runner."
date: 2026-10-23 10:00:00 +0900
tags: [docker-compose, homelab, git, ci-cd, security]
alt_url: /posts/gitea-rootless-docker-actions-runner-cicd/
mermaid: true
---

> GitLab is overkill for a single-node homelab when it consumes gigabytes of RAM just sitting idle. Here is how I deployed lightweight Gitea, locked sign-ins exclusively to Authelia OIDC, and isolated CI builds inside a rootless Docker-in-Docker Actions runner.

> Written for Gitea (`gitea/gitea:latest-rootless`), Gitea Act Runner (`gitea/runner:5-dind-rootless`), PostgreSQL, and Authelia OIDC on Docker Compose.
{: .prompt-info }

> This example originally used the standard `gitea/gitea:latest` image. I changed it to the rootless image that matches its volume paths and SSH port. If you installed the earlier version, read [how to check and recover the Gitea volume](/en/posts/gitea-docker-rootless-image-volume-ssh-paths/) before changing the tag or running `docker compose down`.
{: .prompt-info }

---

## Why self-host Git and CI/CD in a homelab

GitHub handles public repositories and open-source collaboration well, so I don't try to replace it for everything. Still, there are three cases where a local Git server pays off quickly:

- Keeping homelab Compose stacks, private configs, and internal scripts on your own network rather than a third-party host.
- Pushing and pulling large repositories or container images at gigabit LAN speed without external bandwidth caps.
- Running unlimited CI/CD minutes for personal builds without hitting GitHub Actions free-tier quotas.

**Gitea** is written in Go, keeps a very small memory footprint, and ships with **Gitea Actions**, which reuses GitHub Actions workflow syntax (`.gitea/workflows/`). Most `actions/checkout` and build steps transfer over with minimal changes.

| Option | Memory footprint | CI/CD model | Operational overhead | Best fit |
| :--- | :--- | :--- | :--- | :--- |
| **Gitea + Act Runner** | Lightweight Go binary | GitHub Actions-compatible workflows | Low (two Compose containers) | Low-power homelabs, private infra repos, Docker builds |
| **GitLab CE** | Heavy (several GB idle) | Full DevSecOps suite, native runners | High (upgrades, backups, tuning) | Teams needing integrated epics, security scanners, and enterprise RBAC |
| **GitHub Free/Pro** | Zero local resources | Managed runners (minute caps on private repos) | None (SaaS) | Public repos, external PRs, zero local maintenance |

**When not to self-host**: If you need external contributors to open pull requests, rely heavily on GitHub Marketplace apps and Dependabot, or don't yet have automated off-box backups for your PostgreSQL database and `gitea_data` volume, keep those repositories on GitHub until your backup and recovery flow is proven.

---

## Security architecture and rootless runner isolation

The fastest way to break host isolation in a self-hosted CI pipeline is mounting `/var/run/docker.sock` directly into the runner container or running a standard rootful `docker:dind` daemon. If a compromised dependency or workflow step runs a container that bind-mounts the host's `/` filesystem against that socket, it effectively owns root on the host machine.

To keep build jobs contained, I paired two controls in this stack:

1. **OIDC-only authentication**: Gitea's local password form, passkeys, and open self-registration are disabled (`ENABLE_PASSWORD_SIGNIN_FORM: "false"`). Every user must authenticate through [Authelia SSO](/en/posts/authelia-nginx-proxy-manager-sso-forward-auth/).
2. **Rootless DinD sandbox**: The `gitea/runner:5-dind-rootless` image runs its inner `dockerd` inside a separate user namespace under an unprivileged UID (`1000`) using `slirp4netns` for userspace networking. Build containers live inside that sandboxed daemon rather than the host's Docker engine.

```mermaid
flowchart TD
    Dev["Developer (HTTPS / SSH 2222)"] -->|"HTTPS (git.namju.kim)"| NPM["Nginx Proxy Manager"]
    Dev -->|"SSH (Port 2222)"| Gitea["Gitea Server (Port 3000)"]
    NPM -->|"proxy_network"| Gitea
    Gitea -->|"OIDC token check"| Auth["Authelia SSO"]
    Gitea -->|"Persistent storage"| PG["PostgreSQL (gitea DB)"]
    Runner["Gitea Act Runner (Rootless dockerd)"] -->|"Poll jobs (HTTPS/gRPC)"| Gitea
```

Notice the communication direction for the runner: `gitea-runner` doesn't open any inbound ports. It polls `GITEA_INSTANCE_URL` outbound over HTTPS/gRPC to pick up queued workflow jobs, which keeps firewall rules simple and reduces attack surface.

Separating the Git SSH endpoint onto port `2222` also keeps host administration cleanly isolated from developer traffic. On client workstations, a small `~/.ssh/config` block mapping `Host git.namju.kim` to `Port 2222` and `User git` lets `git clone` and `git push` run over standard SSH keys without colliding with the server's own OpenSSH daemon on port `22`. Meanwhile, HTTPS clones and web sessions stay behind Nginx Proxy Manager on `proxy_network`, while PostgreSQL traffic stays restricted to `database_network`.

---

## Docker Compose setup for Gitea and the runner

Here is the full `development/docker-compose.yaml`. Gitea binds SSH on port `2222` (avoiding a conflict with the host's port `22`) and connects to the shared `database_network` provisioned in my [PostgreSQL and Redis stack](/en/posts/homelab-v2-postgresql-redis-database-stack/).

```yaml
# development/docker-compose.yaml
name: development

services:
  gitea:
    image: gitea/gitea:latest-rootless
    container_name: gitea
    restart: unless-stopped
    environment:
      TZ: Asia/Seoul

      # PostgreSQL connection
      GITEA__database__DB_TYPE: postgres
      GITEA__database__HOST: postgres:5432
      GITEA__database__NAME: gitea
      GITEA__database__USER: gitea_user
      GITEA__database__PASSWD: ${GITEA_DB_PASSWORD:?required}
      GITEA__database__SSL_MODE: disable

      # Server and public URL settings
      GITEA__server__DOMAIN: git.namju.kim
      GITEA__server__ROOT_URL: https://git.namju.kim/
      GITEA__server__PROTOCOL: http
      GITEA__server__HTTP_PORT: 3000

      # Git SSH port (2222 to avoid colliding with host sshd on 22)
      GITEA__server__SSH_DOMAIN: git.namju.kim
      GITEA__server__SSH_PORT: 2222
      GITEA__server__SSH_LISTEN_PORT: 2222

      # Registration and sign-in restrictions
      GITEA__service__DISABLE_REGISTRATION: "false"
      GITEA__service__ALLOW_ONLY_EXTERNAL_REGISTRATION: "true"
      GITEA__service__SHOW_REGISTRATION_BUTTON: "false"
      GITEA__service__ENABLE_PASSWORD_SIGNIN_FORM: "false"
      GITEA__service__ENABLE_PASSKEY_AUTHENTICATION: "false"
      GITEA__service__REQUIRE_SIGNIN_VIEW: "true"

      # Automatic account provisioning via OIDC
      GITEA__oauth2_client__ENABLE_AUTO_REGISTRATION: "true"
      GITEA__oauth2_client__USERNAME: preferred_username

      # Enable package registry and Gitea Actions
      GITEA__packages__ENABLED: "true"
      GITEA__actions__ENABLED: "true"

    ports:
      - "${SERVER_IP:?required}:2222:2222"

    volumes:
      - gitea_data:/var/lib/gitea
      - gitea_config:/etc/gitea

    networks:
      - proxy_network
      - database_network
      - monitoring_network

  runner:
    image: gitea/runner:5-dind-rootless
    container_name: gitea-runner
    restart: unless-stopped
    privileged: true
    environment:
      TZ: Asia/Seoul
      GITEA_INSTANCE_URL: https://git.namju.kim
      GITEA_RUNNER_REGISTRATION_TOKEN: ${GITEA_RUNNER_TOKEN:?required}
      GITEA_RUNNER_NAME: homelab-runner
      GITEA_RUNNER_LABELS: "ubuntu-latest:docker://node:22-bookworm,docker:docker://docker:dind"
      CONFIG_FILE: /config.yaml
      DOCKERD_ROOTLESS_ROOTLESSKIT_NET: slirp4netns
      DOCKERD_ROOTLESS_ROOTLESSKIT_MTU: "65520"
    volumes:
      - runner_data:/data
      - runner_docker:/home/rootless/.local/share/docker
      - ./gitea/config.yaml:/config.yaml:ro
    networks:
      - proxy_network
      - monitoring_network

volumes:
  gitea_data:
  gitea_config:
  runner_data:
  runner_docker:

networks:
  proxy_network:
    external: true
  database_network:
    external: true
  monitoring_network:
    external: true
```

A few environment variables here do the heavy lifting:

- **`ALLOW_ONLY_EXTERNAL_REGISTRATION: "true"` + `ENABLE_AUTO_REGISTRATION: "true"`**: Blocks manual sign-up forms while letting first-time Authelia OIDC users provision a Gitea account automatically on login.
- **`REQUIRE_SIGNIN_VIEW: "true"`**: Hides all repositories and user profiles behind the sign-in screen for unauthenticated visitors.
- **`GITEA_RUNNER_LABELS`**: Maps workflow `runs-on: ubuntu-latest` targets to the `node:22-bookworm` container image.
- **`DOCKERD_ROOTLESS_ROOTLESSKIT_NET: slirp4netns` + `MTU: "65520"`**: Gives the rootless network stack reliable outbound connectivity for pulling images and packages without requiring host root privileges inside the nested daemon.

---

## Connecting Gitea to Authelia OIDC

Once Gitea is up, open the admin console at `https://git.namju.kim/admin/auths` and add a new **OAuth2** authentication source:

- **Authentication Name**: `Authelia`
- **OAuth2 Provider**: `OpenID Connect`
- **Client ID**: `gitea`
- **Client Secret**: The plaintext secret matching the PBKDF2 hash registered in Authelia
- **OpenID Connect Auto Discovery URL**: `https://auth.namju.kim/.well-known/openid-configuration`

After saving, visiting `https://git.namju.kim` hides the username and password fields and displays only the **Sign in with Authelia** button. Clicking it bounces through Authelia SSO, reads the `preferred_username` claim from the OIDC token, and provisions the Gitea user automatically on first sign-in.

> **First admin account bootstrap**: If you set `ENABLE_PASSWORD_SIGNIN_FORM: "false"` before creating your initial admin user, you can lock yourself out of `/admin/auths`. Either leave password login enabled just long enough to register the Authelia OIDC source, or manage the initial admin account via `docker exec -u git gitea gitea admin user ...`.
{: .prompt-info }

---

## Registering the Actions runner and verifying a build

With Gitea running and OIDC working, register the runner in three steps:

1. In Gitea, open **Site Administration → Actions → Runners** and copy the **Registration Token**.
2. Add `GITEA_RUNNER_TOKEN=<your-token>` to `development/.env`.
3. Start the runner container and check `docker logs gitea-runner` to confirm it registers cleanly as `homelab-runner`:

```bash
docker compose up -d runner
```

### Smoke-testing the rootless pipeline (`.gitea/workflows/build-test.yaml`)

Add a minimal workflow to a test repository to verify that jobs execute inside the rootless Docker daemon:

```yaml
name: Rootless Docker Build Test

on: [push]

jobs:
  test-build:
    runs-on: ubuntu-latest
    steps:
      - name: Checkout Code
        uses: actions/checkout@v4

      - name: Check User and Environment
        run: |
          whoami
          docker version
          id
```

Push the commit and open the **Actions** tab in Gitea. The job picks up `ubuntu-latest`, executes the steps inside `gitea-runner`'s nested `dockerd`, and finishes green without ever touching the host Docker socket.

If a workflow stays stuck in the **Queued** state, inspect `docker logs gitea-runner` first. The two most common causes are a label mismatch—where `runs-on:` in the workflow YAML doesn't match any prefix defined in `GITEA_RUNNER_LABELS`—or a TLS/DNS issue preventing the runner container from reaching `https://git.namju.kim`. Confirming that the runner container shares `proxy_network` and that `GITEA_RUNNER_REGISTRATION_TOKEN` was copied from the current Gitea instance resolves most registration failures immediately.

---

## Production caveats and checklist

A rootless runner removes the worst host-socket risks, but two operational details still need ongoing attention.

> **Why `privileged: true` is still set and why build caches grow**: RootlessKit inside Docker requires user-namespace creation and mount capabilities that standard unprivileged containers block by default. Even with `privileged: true` on the outer runner container, the inner `dockerd` drops to UID `1000` inside a separate user namespace—far safer than mounting `/var/run/docker.sock`, though you should still avoid running untrusted public pull requests on a homelab runner. Also watch disk usage on the `runner_docker` volume, since nested Docker build caches accumulate quickly over time.
{: .prompt-warning }

Before calling your CI/CD setup complete, verify these four items:

- [ ] `gitea_data` and the `gitea` PostgreSQL database are included in your automated backup schedule
- [ ] Port `2222` is bound to `${SERVER_IP}` and restricted to the intended network scope
- [ ] Unauthenticated requests to `https://git.namju.kim` hide repositories (`REQUIRE_SIGNIN_VIEW: "true"`) and show only the Authelia login button
- [ ] `runner_docker` volume disk usage is monitored and pruned on a schedule so nested build caches don't fill the host disk

{% linkpreview "https://docs.gitea.com/usage/actions/overview" %}
