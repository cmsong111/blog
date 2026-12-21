---
title: "Controlling Docker Compose startup order with healthchecks"
description: "Reproduce Connection refused startup failures under default depends_on, then chain PostgreSQL healthchecks and one-shot Flyway migrations in Docker Compose."
date: 2026-06-08 12:00:00 +0900
tags: [docker-compose, healthcheck, postgresql, spring-boot]
alt_url: /posts/docker-compose-depends-on-healthy/
mermaid: true
---

> Listing a database under `depends_on` in Docker Compose does not stop your application from failing with `Connection refused` while PostgreSQL is still initializing. Combining `condition: service_healthy` with `condition: service_completed_successfully` enforces a strict `PostgreSQL ready → Flyway migrate → app start` chain.

> All commands and logs below were verified on Docker Engine `29.9.3`, Docker Compose `v5.7.1`, `postgres:17-alpine` (PostgreSQL `17.12`), and `flyway/flyway:11-alpine`.
{: .prompt-info }

## Why default depends_on fails with Connection refused

When grouping a backend service and a database in a single `compose.yaml` for local development or CI integration tests, `depends_on` is usually the first option engineers reach for. The problem is that the short list syntax (`depends_on: [postgres]`) only waits for Docker to **start** the dependency container—it never verifies whether PostgreSQL is actually listening on TCP port `5432` and ready to accept SQL queries.

On a fresh volume, the official PostgreSQL image runs `initdb` to initialize the data directory, boots a temporary local server to create the default database and roles, shuts that bootstrap instance down, and then launches the real TCP listening server. If your application starts during those first few seconds, its first database connection fails immediately.

In [Handling service healthchecks and restarts in Docker Compose](/en/posts/docker-compose-healthcheck-restart/), I tested basic `service_healthy` behavior with Nginx. Here, I reproduce the PostgreSQL 17 startup race directly and extend it into a three-stage chain that runs one-shot Flyway schema migrations before the application boots.

```yaml
# compose-bad.yaml (reproducing default depends_on race)
services:
  postgres:
    image: postgres:17-alpine
    environment:
      POSTGRES_DB: appdb
      POSTGRES_USER: appuser
      POSTGRES_PASSWORD: secret

  app:
    image: postgres:17-alpine
    depends_on:
      - postgres
    environment:
      PGPASSWORD: secret
    command: ["psql", "-h", "postgres", "-U", "appuser", "-d", "appdb", "-c", "SELECT 1;"]
```

Launching this stack starts `app-1` the instant `postgres-1` enters the running state, hitting `postgres:5432` before PostgreSQL finishes initialization and exiting with status code `2`:

```bash
docker compose -f compose-bad.yaml up --abort-on-container-exit --exit-code-from app
```

```text
Container w1-2-bad-app-1 Starting
app-1       | psql: error: connection to server at "postgres" (172.26.0.2), port 5432 failed: Connection refused
app-1       | 	Is the server running on that host and accepting TCP/IP connections?
app-1 exited with code 2
```

A Spring Boot container hits the exact same race window: HikariCP tries to open its initial connection pool against `postgres:5432`, throws `PSQLException: Connection to postgres:5432 refused`, and aborts application context startup.

## Container started vs. service healthy

The long-form `depends_on` syntax closes the gap between "container started" and "dependency ready" by letting Compose gate each stage on an explicit health check or exit code. Chaining those conditions removes the startup race completely:

```mermaid
flowchart TD
    A["1. Start PostgreSQL (running initdb)"] --> B["2. Pass pg_isready healthcheck (healthy)"]
    B -->|"service_healthy"| C["3. Run one-shot Flyway migration"]
    C -->|"service_completed_successfully (exit 0)"| D["4. Start application container"]
    D --> E["5. Query initialized schema and serve traffic"]
```

Docker Compose supports three dependency conditions under the long-form `depends_on` block:

| Condition | What Compose waits for | Typical use case |
| :--- | :--- | :--- |
| `service_started` (default) | Target container process has started | Loosely coupled helper services |
| `service_healthy` | Target `healthcheck` reports `healthy` | Long-running stores (PostgreSQL, Redis, Kafka) |
| `service_completed_successfully` | Target container exits with status `0` | One-shot jobs (Flyway, Liquibase, seed scripts) |

You should also know **when not to rely on `depends_on` chaining**. First, Compose evaluates `depends_on` only during initial startup (`docker compose up`); if PostgreSQL crashes and restarts ten minutes later, Compose won't re-run your dependency graph or pause your app. Second, chaining five or six application microservices together with `service_healthy` turns every slow boot or transient bug in one service into a full-stack local outage. Reserve `depends_on` conditions for stateful infrastructure (databases, caches, brokers) and one-shot schema migrations, and handle peer service outages at the application layer with timeouts, retries, and readiness probes.

## Defining reliable PostgreSQL and Redis healthchecks

Before a downstream service can wait on `service_healthy`, the dependency itself needs a `healthcheck` command that reflects true readiness rather than a superficial process check:

- **PostgreSQL**: Run `pg_isready -U <user> -d <db>`. Passing the target database name with `-d` reduces false positives before database creation completes.
- **Redis**: Run `redis-cli ping` and check for a clean exit. If authentication is enabled, pass the password via the `REDISCLI_AUTH` environment variable rather than `-a "$REDIS_PASSWORD"` so credentials don't appear in container process listings.

```yaml
# PostgreSQL and Redis healthcheck definitions
services:
  postgres:
    image: postgres:17-alpine
    environment:
      POSTGRES_DB: appdb
      POSTGRES_USER: appuser
      POSTGRES_PASSWORD: secret
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U appuser -d appdb"]
      interval: 2s
      timeout: 3s
      retries: 10
      start_period: 5s

  redis:
    image: redis:7-alpine
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 2s
      timeout: 3s
      retries: 5
```

Use `CMD-SHELL` when the command needs shell variable expansion (such as `$$POSTGRES_USER` escaped for Compose) or shell operators, and use the `CMD` array form when all arguments are static.

Understanding how the four timer fields (`interval`, `timeout`, `retries`, and `start_period`) drive Docker Engine's health state machine (`starting` → `healthy` or `unhealthy`) prevents flaky timeouts:

- During `start_period: 5s`, failed `pg_isready` probes don't count toward `retries`. If PostgreSQL finishes initializing early and a probe succeeds during `start_period`, Docker transitions the container straight to `healthy` without waiting out the rest of the window.
- Once `start_period` elapses, Docker runs the probe every `interval` (`2s`), aborts any hanging check after `timeout` (`3s`), and marks the container `unhealthy` only after `retries` (`10`) consecutive failures. When a database takes longer to bootstrap or replay WAL logs, extend `start_period` rather than inflating `retries` blindly so real runtime failures are still detected quickly.

## Verifying a three-stage PostgreSQL, Flyway, and app chain

Waiting for PostgreSQL to accept TCP connections isn't enough if your schema lives in a separate migration tool. If the application starts before migrations complete, queries fail immediately with `relation does not exist`. Separating Flyway into a one-shot container and gating `app` on both `postgres` (`service_healthy`) and `flyway` (`service_completed_successfully`) enforces the full three-stage sequence:

```sql
-- sql/V1__init.sql
CREATE TABLE IF NOT EXISTS orders (
    id SERIAL PRIMARY KEY,
    item_name VARCHAR(100) NOT NULL
);
INSERT INTO orders (item_name) VALUES ('sample-order');
```

```yaml
# compose-good.yaml
services:
  postgres:
    image: postgres:17-alpine
    environment:
      POSTGRES_DB: appdb
      POSTGRES_USER: appuser
      POSTGRES_PASSWORD: secret
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U appuser -d appdb"]
      interval: 2s
      timeout: 3s
      retries: 10
      start_period: 5s

  flyway:
    image: flyway/flyway:11-alpine
    depends_on:
      postgres:
        condition: service_healthy
    command:
      - -url=jdbc:postgresql://postgres:5432/appdb
      - -user=appuser
      - -password=secret
      - -connectRetries=5
      - migrate
    volumes:
      - ./sql:/flyway/sql:ro

  app:
    image: postgres:17-alpine
    depends_on:
      postgres:
        condition: service_healthy
      flyway:
        condition: service_completed_successfully
    environment:
      PGPASSWORD: secret
    command: ["psql", "-h", "postgres", "-U", "appuser", "-d", "appdb", "-c", "SELECT id, item_name FROM orders;"]
```

Starting the stack with `docker compose up -d` and inspecting the logs and container states confirms the exact handoff order:

```bash
docker compose -f compose-good.yaml up -d
docker compose -f compose-good.yaml logs flyway
docker compose -f compose-good.yaml logs app
docker compose -f compose-good.yaml ps -a --format 'table {{.Service}}\t{{.State}}\t{{.Status}}'
```

```text
✔ Container w1-2-good-postgres-1 Healthy   5.2s
✔ Container w1-2-good-flyway-1   Exited    6.2s
✔ Container w1-2-good-app-1      Started   6.2s

flyway-1 | Database: jdbc:postgresql://postgres:5432/appdb (PostgreSQL 17.12)
flyway-1 | Migrating schema "public" to version "1 - init"
flyway-1 | Successfully applied 1 migration to schema "public", now at version v1 (execution time 00:00.004s)

app-1    |  id |  item_name
app-1    | ----+--------------
app-1    |   1 | sample-order
app-1    | (1 row)

SERVICE    STATE     STATUS
app        exited    Exited (0) 2 seconds ago
flyway     exited    Exited (0) 2 seconds ago
postgres   running   Up 8 seconds (healthy)
```

PostgreSQL became `Healthy` at `5.2s`, Flyway applied `V1__init.sql` in `0.004s` and exited `0` at `6.2s`, and `app` started right afterward and read `sample-order` from the `orders` table without a single retry error.

Two subtle configuration choices in `compose-good.yaml` keep this three-stage chain safe in real projects. First, keeping `-connectRetries=5` on the Flyway command adds defense-in-depth against brief connection resets right after `pg_isready` passes, while mounting `./sql:/flyway/sql:ro` read-only ensures the migration container can't mutate host SQL scripts. Second, never attach `restart: always` or `restart: unless-stopped` to a one-shot migration service: if a migration fails due to a SQL syntax error or checksum mismatch, `flyway` must exit non-zero and block `app` from starting rather than looping endlessly.

## Operational pitfalls and checklist

> **Watch out for `--exit-code-from` clashing with one-shot migration containers in CI.**
> Running `docker compose up --exit-code-from app` in a CI script implicitly turns on `--abort-on-container-exit`. The moment the one-shot `flyway` container finishes normally with exit code `0`, Compose treats that exit as a trigger to stop the entire stack—including `postgres`—causing `app` to fail immediately with `could not translate host name "postgres"`. When your stack includes one-shot migration containers in CI, bring up the dependencies with `docker compose up -d` first, then run your test job via `docker compose run --rm` or wait on the target container with `docker wait`.
{: .prompt-warning }

Two additional edge cases show up regularly in local and CI stacks:

- **Temporary `initdb` socket false positives**: During first-time initialization, the PostgreSQL image briefly runs a temporary bootstrap server over a Unix domain socket. Passing `-h 127.0.0.1` alongside `-U` and `-d` in `pg_isready -h 127.0.0.1 -U appuser -d appdb` forces the probe over TCP loopback so it doesn't pass early against the bootstrap socket.
- **Startup order isn't runtime resilience**: Because Compose only enforces `depends_on` on startup, pair it with application-level connection-pool settings (such as HikariCP `initialization-fail-timeout` and `connection-timeout`) and retry policies so the app survives mid-run database restarts.

Before rolling out Compose startup ordering in development or CI, check these four items:

- [ ] Do stateful dependencies like PostgreSQL and Redis define accurate `healthcheck` probes (including `-d <db>` and `-h 127.0.0.1` for PostgreSQL)?
- [ ] Are one-shot schema migrations (Flyway, Liquibase) gated with `condition: service_completed_successfully` so the app waits for both DB readiness and migration completion?
- [ ] In CI scripts with one-shot containers, did you avoid `docker compose up --exit-code-from` in favor of `up -d` followed by `docker compose run --rm` or `docker wait`?
- [ ] Does your application still configure connection-pool timeouts and retries to handle database restarts after initial startup?

{% linkpreview "https://docs.docker.com/reference/compose-file/services/#depends_on" %}
{% linkpreview "https://docs.docker.com/compose/how-tos/startup-order/" %}
{% linkpreview "https://www.postgresql.org/docs/current/app-pg-isready.html" %}
