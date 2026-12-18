---
title: "Splitting Docker Compose stacks with profiles and overrides"
description: "Keep local Compose stacks lightweight by gating optional services with profiles, customizing ports with compose.override.yaml, and verifying merges via config."
date: 2026-06-12 12:00:00 +0900
tags: [docker-compose, configuration, dx]
alt_url: /posts/docker-compose-profiles-override/
mermaid: true
---

> Stuffing pgAdmin, Prometheus, and Grafana into a default `compose.yaml` burns gigabytes of laptop RAM every time you run `docker compose up`. Separating optional tools with `profiles` and personalizing local ports with `compose.override.yaml` keeps the shared stack fast and Git diffs clean.

> All `docker compose config` outputs below were verified on Docker Engine `29.9.3` and Docker Compose `v5.7.1`.
{: .prompt-info }

## Separating shared choices from personal overrides

As a project grows, utility containers accumulate alongside PostgreSQL and Redis. Solving both resource bloat and personal port conflicts works best when you assign each concern to its dedicated Compose mechanism:

```mermaid
flowchart LR
    Base["compose.yaml (committed)<br/>Core services + profiled tools"] --> Merge["docker compose config merge"]
    Override["compose.override.yaml (.gitignore)<br/>Personal ports & local mounts"] --> Merge
    Merge --> Run["Final active stack"]
```

- **`profiles`**: Controls **which optional service groups** start from the shared `compose.yaml`.
- **`compose.override.yaml`**: Controls **per-developer overrides** (ports, bind mounts, debug flags) outside Git tracking.

## Gating optional services with profiles

Services without a `profiles` key (`postgres`, `redis`) always start by default. Services tagged with `profiles` start only when explicitly requested:

```yaml
# compose.yaml (committed to Git)
services:
  postgres:
    image: postgres:17-alpine
    environment:
      POSTGRES_PASSWORD: secret

  redis:
    image: redis:7-alpine

  pgadmin:
    image: dpage/pgadmin4:latest
    profiles: ["tools"]
    ports:
      - "127.0.0.1:5050:80"

  prometheus:
    image: prom/prometheus:latest
    profiles: ["monitoring"]
    ports:
      - "127.0.0.1:9090:9090"
```

## Personalizing ports with compose.override.yaml

When `compose.override.yaml` sits next to `compose.yaml`, Compose merges it automatically on every `up` or `config` call. Adding it to `.gitignore` lets each developer customize host ports without touching shared files:

```yaml
# compose.override.yaml (listed in .gitignore)
services:
  postgres:
    ports:
      - "127.0.0.1:25432:5432"
```

> Passing `-f compose.yaml` manually disables automatic loading of `compose.override.yaml`. Whenever you pass `-f`, list every file explicitly (`-f compose.yaml -f compose.override.yaml`).
{: .prompt-warning }

## Verifying the merged configuration with docker compose config

Inspecting the effective service list and port mappings before starting containers confirms exact merge behavior:

```bash
# 1) Default (no profiles)
docker compose config --services

# 2) Enable the tools profile
docker compose --profile tools config --services

# 3) Enable multiple profiles via COMPOSE_PROFILES
COMPOSE_PROFILES=tools,monitoring docker compose config --services

# 4) Verify merged port mapping from override
docker compose config | grep -A 6 'published:'
```

```text
# 1) Default
postgres
redis

# 2) --profile tools
pgadmin
postgres
redis

# 3) COMPOSE_PROFILES=tools,monitoring
postgres
prometheus
redis
pgadmin

# 4) Merged override port
        published: "25432"
```

Setting `COMPOSE_PROFILES=tools,monitoring` inside your local `.env` makes that combination persistent without repeating `--profile` flags on every command.

## When to move from profiles to include

Once a monorepo spans multiple independent services, splitting stacks into sub-files with `include` scales better than piling profiles into one file:

| Mechanism | Best fit | Advantage | Trade-off |
| :--- | :--- | :--- | :--- |
| **`profiles`** | Optional helpers in one repo | Single-file toggle control | Gets noisy past ~10 services |
| **`compose.override.yaml`** | Personal port/mount tweaks | Zero-flag automatic merge | Disabled when passing `-f` manually |
| **`include`** | Multi-service monorepos | Preserves relative paths and per-module `.env` | Overkill for a single small app |

For monorepo modularization, see [Modularizing multi-service Compose stacks with include](/en/posts/docker-compose-include-monorepo-modularization/).

## Team workflow checklist

- **Commit `compose.override.yaml.example`, ignore `compose.override.yaml`**: Gives teammates a clean template without dirtying Git status.
- **Remember that list fields append**: `ports` and `volumes` append rather than replace during merges. Manage host ports via `.env` variables or declare them in only one file.
- **Shut down profiled services cleanly**: Run `docker compose --profile '*' down` so containers started under optional profiles are stopped as well.

## References

- [Docker Docs — Using profiles with Compose](https://docs.docker.com/compose/how-tos/profiles/)
- [Docker Docs — Merge Compose files](https://docs.docker.com/compose/how-tos/multiple-compose-files/merge/)
