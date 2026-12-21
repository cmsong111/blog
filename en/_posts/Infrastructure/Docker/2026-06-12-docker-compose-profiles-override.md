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

As a backend repository grows, helper containers pile up next to PostgreSQL and Redis: pgAdmin for inspecting schemas, Prometheus and Grafana for metrics, local mail catchers, and queue dashboards. Starting all of them by default burns gigabytes of laptop memory even when you only want to run a quick integration test against Postgres. At the same time, if teammates edit `compose.yaml` directly to dodge a local port conflict on `5432`, every pull request risks leaking personal tweaks into Git.

Docker Compose separates those two concerns into two distinct features:

```mermaid
flowchart TD
    Base["compose.yaml (committed)<br/>Core services + profiled tools"] --> Merge["docker compose config merge"]
    Override["compose.override.yaml (.gitignore)<br/>Personal ports & local mounts"] --> Merge
    Merge --> Run["Final active stack"]
```

- **`profiles`**: Controls **which optional service groups** start from the shared, Git-tracked `compose.yaml`.
- **`compose.override.yaml`**: Controls **per-developer overrides**—host ports, local bind mounts, or extra debug environment variables—inside an untracked file listed in `.gitignore`.

Splitting ownership this way keeps the shared team baseline clean while giving every engineer room to adjust local bindings without touching committed files.

## Gating optional services with profiles

Any service in `compose.yaml` **without** a `profiles` attribute (`postgres`, `redis`) starts automatically on a plain `docker compose up`. Services assigned `profiles: ["tools"]` or `profiles: ["monitoring"]` stay dormant until you explicitly enable one of their profiles. A single service can belong to multiple profiles if you want it available under more than one group.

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

Watch your `depends_on` edges when assigning profiles. If a core service without a profile declares `depends_on` pointing to a profiled service, running `docker compose up` without that profile fails because the dependency isn't enabled. Keep `profiles` strictly on leaf or helper services—admin UIs, observability stacks, and one-off runners—that depend on core infrastructure rather than the other way around. Conversely, when you start a profiled service directly with `docker compose --profile tools up -d`, Compose automatically brings up both the unprofiled core services (`postgres`, `redis`) and every service tagged with `tools`.

Another subtle behavior shows up during teardown. Running a plain `docker compose down` only stops services active in the current command's profile scope. If you previously started `pgadmin` under `--profile tools`, a bare `docker compose down` leaves `pgadmin` running and still bound to port `5050` until you explicitly pass `docker compose --profile '*' down`.

## Personalizing ports with compose.override.yaml

When `compose.override.yaml` sits in the same directory as `compose.yaml`, Docker Compose loads and merges both files automatically on `up`, `down`, and `config`—no extra flags required. Adding `compose.override.yaml` to `.gitignore` lets each developer remap host ports or attach local volumes without dirtying `git status`.

```yaml
# compose.override.yaml (listed in .gitignore)
services:
  postgres:
    ports:
      - "127.0.0.1:25432:5432"
```

Merge behavior depends on the YAML field type, and misunderstanding it causes subtle bugs:

- **Scalars** (`image`, `command`, `restart`): The later file **replaces** the earlier value.
- **Mappings** (`environment`, `labels`): Keys from both files **merge**, with later values overriding matching keys.
- **Sequences** (`ports`, `volumes`, `devices`): Items **append** instead of replacing.

In the example above, `postgres` in `compose.yaml` declares no `ports` block, so `compose.override.yaml` exposes only `127.0.0.1:25432:5432`. If `compose.yaml` had already published `5432:5432`, adding `25432:5432` in the override file would open **both** host ports at the same time—and still fail if `5432` is already occupied on your machine. When you genuinely need an override file to discard a base list instead of appending to it, modern Compose versions support the YAML `!override` tag (for example, `ports: !override ["127.0.0.1:25432:5432"]`) or `!reset` to clear the field completely. Even so, keeping host port declarations out of the shared file—or parameterizing them with `${PG_PORT:-5432}:5432` in `.env`—stays easier for teammates to read at a glance.

> Warning: Passing `-f compose.yaml` manually disables automatic loading of `compose.override.yaml`. Whenever you pass `-f`, Compose reads only the files you list, so you must write `-f compose.yaml -f compose.override.yaml` explicitly if you still want the override applied.
{: .prompt-warning }

## Verifying the merged configuration with docker compose config

Before booting containers, running `docker compose config --services` and `docker compose config` prints the exact merged model without creating any networks or containers. Here is the verified output against the two files above:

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

Without flags, only `postgres` and `redis` appear. Adding `--profile tools` activates `pgadmin`, and passing `COMPOSE_PROFILES=tools,monitoring` brings in both optional stacks while keeping the core services intact. The final check confirms that `compose.override.yaml` merged automatically and published port `25432` on the host.

If you regularly work with the same combination of tools, place `COMPOSE_PROFILES=tools,monitoring` inside your local `.env` file. Compose reads `.env` automatically, so you won't have to repeat `--profile` flags on every command. You can also discover every optional profile declared in an unfamiliar repository by running `docker compose config --profiles` without reading through the entire YAML file, or pair `COMPOSE_PROFILES` with `COMPOSE_FILE=compose.yaml:compose.override.yaml` in `.env` when you want explicit file ordering without typing `-f` flags on every invocation.

## When to move from profiles to include

Profiles and overrides work well for a single repository with a handful of helper services. Once a monorepo grows past roughly ten services across separate teams, piling more profiles into one `compose.yaml` becomes hard to read and review. At that point, splitting sub-stacks with `include` scales much better:

| Mechanism | Best fit | Advantage | Trade-off |
| :--- | :--- | :--- | :--- |
| **`profiles`** | Optional helpers in one repo | Single-file toggle control | Gets noisy past ~10 services |
| **`compose.override.yaml`** | Personal port/mount tweaks | Zero-flag automatic merge | Disabled when passing `-f` manually; list fields append |
| **`include`** | Multi-service monorepos | Preserves relative paths and per-module `.env` | Overkill for a single small app |

There are also two clear cases where you **should not** rely on `compose.override.yaml` or `profiles`. First, never use auto-loaded `compose.override.yaml` for staging or production deployments. If a leftover dev override sits on a server, running a bare `docker compose up -d` silently merges local bind mounts or debug ports into production. Always pin production commands with explicit `-f` flags such as `docker compose -f compose.yaml -f compose.prod.yaml up -d`. Second, don't use `profiles` to simulate separate microservice repositories inside one giant YAML file; when services need their own relative build contexts and `.env` files, switch to `include` as shown in [Modularizing multi-service Compose stacks with include](/en/posts/docker-compose-include-monorepo-modularization/).

## Team workflow checklist

Before rolling out `profiles` and `compose.override.yaml` across a team repository, lock down these four conventions:

- [ ] **Commit `compose.override.yaml.example`, ignore `compose.override.yaml`**: Give new teammates a ready-to-copy template while keeping personal overrides out of Git history.
- [ ] **Avoid list-append port collisions**: Because `ports` and `volumes` append during merges, either drive host ports via `.env` variables (`${PG_PORT:-5432}:5432`) or declare them in only one file.
- [ ] **Shut down profiled services cleanly**: Run `docker compose --profile '*' down` when tearing down your stack so containers launched under optional profiles don't linger in the background.
- [ ] **Pass explicit `-f` flags in CI and production**: Never rely on implicit override discovery outside local laptops; list `-f compose.yaml -f compose.prod.yaml` explicitly in deployment scripts.

## References

{% linkpreview "https://docs.docker.com/compose/how-tos/profiles/" %}
{% linkpreview "https://docs.docker.com/compose/how-tos/multiple-compose-files/merge/" %}
