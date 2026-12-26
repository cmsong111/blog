---
title: "Designing homelab networks across nine Docker Compose stacks"
description: "Split a gateway, identity, databases, and developer tools into nine Compose stacks, then test which containers can reach each other on shared networks."
date: 2026-12-24 10:00:00 +0900
tags: [docker-compose, homelab, networking, security, architecture]
alt_url: /posts/homelab-docker-compose-stacks-network-design/
mermaid: true
---

> My homelab runs 14 services in nine Compose stacks, connected by three shared networks and one internal network. This is how I divide them, along with a test showing that containers on a shared network can reach each other even when they publish no ports.

> For the network test, I used Alpine containers with the same network layout instead of the real services. It ran on Docker Engine 29.10.2 and Compose v5.8.1.
{: .prompt-info }

---

## 1. How I divide the services

My 2025 setup grew one service at a time: [Nginx Proxy Manager](/en/posts/cloudflare-ddns-nginx-proxy-manager-wildcard-ssl/), [Portainer](/en/posts/portainer-business-docker-container-git-stacks/), then [MariaDB and Redis](/en/posts/mariadb-redis-homelab-shared-database-cache/). More services now share PostgreSQL and a common login, so I keep a separate Compose file for each role.

| Stack | Services | Role |
| :--- | :--- | :--- |
| `gateway` | Nginx Proxy Manager, Cloudflare DDNS | Public requests and domains |
| `database` | PostgreSQL 18, Redis 8 | Shared data and sessions |
| `identity` | LLDAP, Authelia | Users and login |
| `development` | Gitea, Gitea runner | Git and Actions |
| `jenkins` | Jenkins LTS | CI server |
| `management` | Portainer EE LTS | Docker management |
| `monitoring` | Uptime Kuma 2 | Health checks and alerts |
| `knowledge` | Outline | Documents |
| `minecraft` | Drasl, Paper | Game accounts and server |

I ask whether two services can **change and stop together**. LLDAP and Authelia provide one login system and have a startup dependency, so they share a stack. PostgreSQL serves several apps, so it gets its own stack. Taking down Gitea shouldn't take down the database.

The folders use the same names:

```text
homelab/
├── gateway/docker-compose.yaml
├── database/docker-compose.yaml
├── identity/docker-compose.yaml
├── development/docker-compose.yaml
├── jenkins/docker-compose.yaml
├── management/docker-compose.yaml
├── monitoring/docker-compose.yaml
├── minecraft/docker-compose.yaml
└── services/knowledge/docker-compose.yaml
```

Each folder has an `.env` file that stays out of Git. In Compose, I mark secrets as required with syntax such as `${POSTGRES_PASSWORD:?required}`. If a value is missing, Compose stops with an error instead of starting a service with an empty password. An `.env.example` with placeholders shows which values you need:

```bash
SERVER_IP=192.0.2.10
POSTGRES_USER=postgres
POSTGRES_PASSWORD=replace-with-postgres-password
```

---

## 2. What each network does

Each Compose project gets its own default network. Services that talk to another stack need a shared external network, which you create first:

```bash
docker network create proxy_network
docker network create database_network
docker network create monitoring_network
```

```mermaid
flowchart TD
    U["User"] --> N["Nginx Proxy Manager"]
    N -->|"proxy_network"| W["Web services"]
    N -->|"proxy_network"| I["Authelia"]
    W -->|"database_network"| D["PostgreSQL / Redis"]
    I -->|"database_network"| D
    I -->|"identity_backend"| L["LLDAP"]
```

- `proxy_network` carries requests from the proxy to web services.
- `database_network` connects apps that need a database, plus Uptime Kuma for health checks.
- `monitoring_network` lets Uptime Kuma check the developer tools and game server.
- `identity_backend` lets Authelia look up users in LLDAP. The `identity` stack creates it with `internal: true`.

A Compose project doesn't own an external network. Running `docker compose down` in one stack leaves the network and its other connections in place. On a new server, you have to create the networks before starting the stacks.

Containers use names such as `postgres:5432` and `redis:6379` to connect. Nginx Proxy Manager reaches web services at addresses such as `authelia:9091` and `outline:3000`, so they don't need host ports. That leaves host ports for traffic that must arrive directly, such as HTTP(S), Git over SSH, and the game server.

---

## 3. What a shared network actually allows

Without `ports`, Docker doesn't publish the service on the host, so LAN and internet clients can't connect to it directly. A Linux host can still reach the container's IP address, and **containers on the same Docker network can still reach every listening port.** `expose` documents a port but doesn't restrict access either.

I copied the current network layout to mock containers and tried TCP connections between them. In this table, O means connected and X means blocked.

| From | PostgreSQL | Redis | LLDAP | Portainer | Jenkins |
| :--- | :---: | :---: | :---: | :---: | :---: |
| Nginx Proxy Manager | X | X | O | O | O |
| Jenkins | X | X | O | O | - |
| Minecraft | X | X | O | O | O |
| Gitea runner | X | X | O | O | O |
| Outline | O | O | O | O | O |

`database_network` worked as intended. Jenkins and the game server couldn't connect to either database. On `proxy_network`, every service could reach every other service. The proxy is the only container that needs those connections, but one shared network doesn't enforce that rule.

This matters when Authelia protects an app. Nginx Proxy Manager can require a login, but a container already on `proxy_network` can request `http://uptime-kuma:3001` directly. That request never passes through the proxy. Keep the app's own login enabled, and move CI runners that execute outside code to a separate network.

---

## 4. Why LLDAP is still reachable

I set `internal: true` on `identity_backend`. A container attached only to that network couldn't connect to an outside address. LLDAP also joins `proxy_network`, however, because it serves an admin page:

```yaml
services:
  lldap:
    networks:
      - proxy_network
      - identity_backend
      - database_network
```

LLDAP can therefore reach the internet through another network, and containers on `proxy_network` can reach LLDAP's ports. The `internal` option **applies only to routes on that network**. It doesn't isolate a container that belongs to several networks. Keeping LDAP port 3890 off the host is different from blocking other containers.

To keep the admin page behind the proxy, create a network shared only by Nginx Proxy Manager and LLDAP:

```yaml
# identity/docker-compose.yaml
services:
  lldap:
    networks:
      - lldap_web
      - identity_backend
      - database_network

networks:
  lldap_web:
    external: true
```

Create it with `docker network create lldap_web`, then add it to Nginx Proxy Manager in the `gateway` stack. In a mock setup with this layout, Nginx Proxy Manager and Authelia could reach LLDAP. Jenkins, which was only on `proxy_network`, couldn't.

Apps on `database_network` can still reach LLDAP. Blocking them would mean splitting the database network by service as well. A network for every connection adds a lot of configuration, so I'd start with the identity server and any runner that executes outside code.

---

## 5. Published ports and the Docker socket

Two paths can bypass this network layout.

The first is a published host port. PostgreSQL and Redis bind to a specific address with `${SERVER_IP}:5432:5432`, but any LAN device that can reach that address can try to connect. If Redis has no password, that removes much of the benefit of a separate network. When every client is on `database_network`, remove `ports`. For occasional admin access, you can bind to `127.0.0.1:5432:5432` and use an SSH tunnel.

```diff
   redis:
-    ports:
-      - "${SERVER_IP:?required}:6379:6379"
     networks:
       - database_network
```

The second is the Docker socket. Portainer and Uptime Kuma mount `/var/run/docker.sock`. Anything that can use this API can create a container with a host directory mounted, which is close to having root on the host. The `:ro` option protects the socket file but doesn't block write requests to the API.

> Use separate, strong passwords for Portainer and Uptime Kuma. If you don't need public access, keep both behind a VPN. Uptime Kuma only needs to read container status, so you can also give it a socket proxy that allows only read requests.
{: .prompt-warning }

---

## 6. Starting and checking the stacks

`depends_on` works only within one Compose project. The `identity` stack can't use it to wait for PostgreSQL in the `database` stack. For a first start or a server move, I start the stacks in dependency order. Save this as `start-stacks.sh` and run it with `bash start-stacks.sh`:

```bash
set -e

docker compose -f database/docker-compose.yaml up -d --wait
docker compose -f identity/docker-compose.yaml up -d
docker compose -f gateway/docker-compose.yaml up -d

for stack in development services/knowledge management \
  monitoring jenkins minecraft; do
  docker compose -f "$stack/docker-compose.yaml" up -d
done
```

`--wait` waits for the PostgreSQL and Redis health checks. On a new installation, you also need to create an account and database for each app after starting `database`. The [shared PostgreSQL and Redis stack](/en/posts/homelab-v2-postgresql-redis-database-stack/) covers that step.

After a host reboot, Docker's restart policies start the containers instead of this script, so the order isn't guaranteed. Check that each app retries its database connection. Test at least one full reboot and confirm that every service comes back.

Before applying changes, check the variables and syntax in every file:

```bash
for file in */docker-compose.yaml services/*/docker-compose.yaml; do
  docker compose -f "$file" config --quiet || echo "Check: $file"
done
```

---

## 7. Checks before adding another service

For a new service, I choose its networks before its image.

- [ ] Does it need a separate stack because it stops or changes independently?
- [ ] Is it on `database_network` only if it needs to reach a database?
- [ ] Is it acceptable for other containers on the same network to reach it?
- [ ] Does it need a host port? If so, which address should that port use?
- [ ] If it uses the Docker socket, is it protected like an administrator account?
- [ ] Are secrets in `.env`, with only placeholders in the example?
- [ ] Are its named volume and database backed up together?

For the login stack, see [setting up LLDAP](/en/posts/lldap-lightweight-directory-service-homelab/) and [connecting Authelia](/en/posts/authelia-nginx-proxy-manager-sso-forward-auth/). For Gitea's storage paths, see [the standard and rootless image comparison](/en/posts/gitea-docker-rootless-image-volume-ssh-paths/).

{% linkpreview "https://docs.docker.com/engine/network/drivers/bridge/" %}
{% linkpreview "https://docs.docker.com/reference/compose-file/networks/" %}
