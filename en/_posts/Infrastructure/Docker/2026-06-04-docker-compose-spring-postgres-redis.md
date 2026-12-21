---
title: "Local PostgreSQL and Redis for Spring Boot with Docker Compose"
description: "Standardize local PostgreSQL 17 and Redis 7 dependencies for Spring Boot using Docker Compose, .env port isolation, healthchecks, and named volumes."
date: 2026-06-04 12:00:00 +0900
tags: [docker, docker-compose, spring-boot, postgresql, redis]
alt_url: /posts/docker-compose-spring-postgres-redis/
mermaid: true
---

> Locally installed databases drift quickly across developer laptops, causing SQL dialect differences and port collisions. Keeping Spring Boot inside your IDE while isolating PostgreSQL 17 and Redis 7 in Docker Compose delivers fast debugging alongside a reproducible team environment.

> All commands and outputs below were verified on Docker Engine `29.9.3`, Docker Compose `v5.7.1`, `postgres:17-alpine` (PostgreSQL `17.12`), and `redis:7-alpine`.
{: .prompt-info }

## Containerizing dependencies while keeping the app in your IDE

When a new engineer joins a backend team—or when you switch between multiple repositories on the same laptop—locally installed databases are one of the fastest ways to lose half a day. One machine runs PostgreSQL 15 from Homebrew, another runs PostgreSQL 17, and Redis authentication or persistence settings drift across laptops. Add two services competing for the default `5432` and `6379` ports, and onboarding breaks before anyone writes a line of business logic.

On the other hand, putting the Spring Boot application itself inside a Docker container during active development slows every edit with image rebuilds and slower debugger attachment. Keeping the application inside your host IDE (such as IntelliJ IDEA) while isolating only PostgreSQL 17 and Redis 7 in Docker Compose gives you both native IDE breakpoints with instant restarts and identical database versions across every developer machine.

```mermaid
flowchart TD
    subgraph Host["Host machine (IDE)"]
        App["Spring Boot (localhost:8080)"]
    end
    subgraph Compose["Docker Compose (default bridge)"]
        PG["PostgreSQL 17<br/>(127.0.0.1:15432 -> 5432)"]
        RD["Redis 7<br/>(127.0.0.1:16379 -> 6379)"]
        V1[("pg_data")]
        V2[("redis_data")]
        PG -.-> V1
        RD -.-> V2
    end
    App -->|"JDBC"| PG
    App -->|"Lettuce"| RD
```

Two design rules keep this hybrid setup safe and predictable. First, always bind published host ports to `127.0.0.1` instead of the default `0.0.0.0` wildcard so other devices on coffee-shop Wi-Fi or a shared office LAN can't reach your local database. Second, store PostgreSQL and Redis state in named Docker volumes (`pg_data` and `redis_data`) rather than inside the container's writable layer, so recreating or upgrading containers doesn't wipe your local seed data.

## Separating .env.example to prevent port collisions

Commit only `.env.example` with safe local defaults and add `.env` to `.gitignore`. When you run two microservices side by side on the same laptop, you can override `POSTGRES_HOST_PORT` and `REDIS_HOST_PORT` in `.env` without modifying the tracked `compose.yaml` file:

```ini
# .env.example (committed to Git)
POSTGRES_HOST_PORT=15432
POSTGRES_DB=app_dev
POSTGRES_USER=app_user
POSTGRES_PASSWORD=local_dev_pw

REDIS_HOST_PORT=16379
REDIS_PASSWORD=local_redis_pw
```

Remember that `.env` only substitutes `${VAR}` placeholders inside `compose.yaml`; Docker Compose does not inject `.env` keys into containers automatically. Any variable PostgreSQL needs at startup (`POSTGRES_DB`, `POSTGRES_USER`, `POSTGRES_PASSWORD`) must still appear explicitly under the service's `environment:` block. For the full precedence order across `.env`, `env_file`, `environment`, and `secrets`, see [Understanding .env, env_file, environment, and secrets precedence in Docker Compose](/en/posts/docker-compose-env-precedence-and-secrets/).

> The official `postgres` image only reads `POSTGRES_USER`, `POSTGRES_PASSWORD`, and `POSTGRES_DB` when its data directory (`/var/lib/postgresql/data`) is empty on first boot. If you edit credentials in `.env` after `pg_data` already exists and rerun `docker compose up -d`, PostgreSQL ignores the new values and keeps the old role and password. Either reset the volume with `docker compose down -v` or update the password explicitly with `ALTER USER`.
{: .prompt-warning }

## Standard compose.yaml and startup verification

Use the Compose Specification filename `compose.yaml` and drop the obsolete top-level `version:` key. Defining explicit health checks on both services lets Compose wait until PostgreSQL and Redis actually accept queries, preventing `Connection refused` errors when Spring Boot starts right after container creation:

```yaml
# compose.yaml
services:
  postgres:
    image: postgres:17-alpine
    ports:
      - "127.0.0.1:${POSTGRES_HOST_PORT:-5432}:5432"
    environment:
      POSTGRES_DB: ${POSTGRES_DB}
      POSTGRES_USER: ${POSTGRES_USER}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -h 127.0.0.1 -U ${POSTGRES_USER} -d ${POSTGRES_DB}"]
      interval: 2s
      timeout: 3s
      retries: 10
    volumes:
      - pg_data:/var/lib/postgresql/data

  redis:
    image: redis:7-alpine
    ports:
      - "127.0.0.1:${REDIS_HOST_PORT:-6379}:6379"
    command: ["redis-server", "--requirepass", "${REDIS_PASSWORD}", "--appendonly", "yes"]
    healthcheck:
      test: ["CMD-SHELL", "REDISCLI_AUTH=${REDIS_PASSWORD} redis-cli ping | grep -q PONG"]
      interval: 2s
      timeout: 3s
      retries: 5
    volumes:
      - redis_data:/data

volumes:
  pg_data:
  redis_data:
```

In the Redis health check, passing the password through `REDISCLI_AUTH` instead of `-a` avoids both the `Using a password with '-a' on the command line interface can be unsafe` warning on stderr and leaking the password into `ps` output. Turning on `--appendonly yes` persists local cache and session fixtures in `redis_data` across container restarts.

Using named volumes (`pg_data` and `redis_data`) instead of host bind mounts like `./pgdata:/var/lib/postgresql/data` also prevents a common cross-platform headache. On macOS and Windows, Docker Desktop routes bind mounts across the VM filesystem boundary, which slows down PostgreSQL `fsync` writes and frequently breaks PostgreSQL's strict `0700` data-directory ownership checks. Named volumes live directly inside the Linux VM's native filesystem, keeping startup and migrations fast across every developer's OS.

Running `docker compose up -d --wait` blocks the shell until both containers report `healthy`, making it safe to chain directly into local startup scripts. Passing `-T` to `docker compose exec` disables pseudo-TTY allocation so `psql` and `redis-cli` exit cleanly in non-interactive shells or Makefile targets:

```bash
cp .env.example .env
docker compose up -d --wait
docker compose ps --format 'table {{.Service}}\t{{.Status}}\t{{.Ports}}'
docker compose exec -T postgres psql -U app_user -d app_dev -c "SELECT version();"
docker compose exec -T -e REDISCLI_AUTH=local_redis_pw redis redis-cli ping
```

```text
✔ Container w2-04-redis-1    Healthy   2.2s
✔ Container w2-04-postgres-1 Healthy   2.7s

SERVICE    STATUS                   PORTS
postgres   Up 2 seconds (healthy)   127.0.0.1:15432->5432/tcp
redis      Up 2 seconds (healthy)   127.0.0.1:16379->6379/tcp

PostgreSQL 17.12 on aarch64-unknown-linux-musl, compiled by gcc (Alpine 15.2.0) 15.2.0, 64-bit
PONG
```

Both containers bound strictly to `127.0.0.1`, reached `healthy` in under three seconds, and responded to live SQL and Redis `PING` checks.

## Connecting Spring Boot's local profile and choosing the right alternative

Point `application-local.yml` at `127.0.0.1` with defaults that mirror `.env.example`. That way, a developer can clone the repository, run `docker compose up -d --wait`, and start the Spring Boot application with `--spring.profiles.active=local` without editing any configuration files:

```yaml
# src/main/resources/application-local.yml
spring:
  datasource:
    url: jdbc:postgresql://127.0.0.1:${POSTGRES_HOST_PORT:15432}/${POSTGRES_DB:app_dev}
    username: ${POSTGRES_USER:app_user}
    password: ${POSTGRES_PASSWORD:local_dev_pw}
  data:
    redis:
      host: 127.0.0.1
      port: ${REDIS_HOST_PORT:16379}
      password: ${REDIS_PASSWORD:local_redis_pw}
```

Spring Boot also offers `spring-boot-docker-compose`, which detects a root `compose.yaml` and wires datasource and Redis properties automatically on startup. By default, it also stops your Compose services every time you stop the IDE run configuration unless you override `spring.docker.compose.lifecycle-management=start-only`. That convenience works well for a single repository, but when you juggle multiple Compose stacks or frequently override ports in `.env`, explicit placeholders in `application-local.yml` make it immediately obvious which port and database your IDE process is hitting.

A long-lived local Compose stack isn't the right tool for every workflow. Match your database environment to the task:

| Dimension | Local Docker Compose (long-lived) | Testcontainers (`@ServiceConnection`) | Shared remote Dev DB |
| :--- | :--- | :--- | :--- |
| **Best fit** | Daily local feature work and manual API testing | Automated JUnit 5 integration tests and CI | Large anonymized datasets or cross-team integration |
| **Data isolation** | Per-developer (leftover rows persist across runs) | **Fresh container per test run** on random ports | Shared schema and rows across developers (frequent collisions) |
| **Offline work & speed** | Works offline; instant connect once started | Works offline; pays container startup per test suite | Requires network/VPN; zero local setup |
| **Maintenance overhead** | Low (`.env` and `compose.yaml` in Git) | Low (test code + Docker daemon) | Higher (cloud spend, IAM, firewall, shared migrations) |

Avoid relying on a long-lived local Compose stack in three situations:

- **Automated JUnit 5 integration tests and CI pipelines**: Pointing integration tests at a persistent Compose database lets leftover rows or locks from one test break the next. Use Testcontainers (`@ServiceConnection`) so every test run boots a clean, ephemeral container on an isolated port.
- **Query tuning against multi-gigabyte anonymized datasets**: Loading tens of gigabytes of production-like data onto every developer laptop burns disk space and memory. Connect read-only to a remote staging or dev database instead.
- **Verifying container-to-container networking or JVM memory limits**: Running Spring Boot on the host only exercises `127.0.0.1` loopback traffic. Before shipping a new Dockerfile or network layout, run the containerized app inside Compose to verify service-name DNS (`postgres:5432`) and cgroup memory limits.

## Team workflow checklist

Verify these four items before rolling a local Compose stack out to your team:

- [ ] Bind every local database and cache port to `127.0.0.1` (`127.0.0.1:${POSTGRES_HOST_PORT:-5432}:5432`) so development services never listen on `0.0.0.0`.
- [ ] Commit only `.env.example` and list `.env` in `.gitignore` so personal port overrides never pollute pull requests.
- [ ] Document the difference between `docker compose down` (keeps volumes) and `docker compose down -v` (wipes volumes and re-runs PostgreSQL initialization) in the repository README.
- [ ] Move optional tooling like pgAdmin, Redis Insight, or Prometheus behind Compose profiles—see [Splitting Docker Compose stacks with profiles and overrides](/en/posts/docker-compose-profiles-override/)—so the default stack stays fast.

## References

{% linkpreview "https://docs.docker.com/reference/compose-file/" %}
{% linkpreview "https://docs.docker.com/reference/cli/docker/compose/up/" %}
{% linkpreview "https://docs.spring.io/spring-boot/reference/features/dev-services.html#features.dev-services.docker-compose" %}
