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

When grouping a backend service and a database in one `compose.yaml`, the short-form `depends_on` list only waits for Docker to **start** the dependency container. It does not check whether the database inside that container is actually accepting TCP connections.

On a fresh volume, the official PostgreSQL image runs `initdb`, boots a temporary local server to initialize the database and roles, shuts it down, and then starts the main listening process. If your application starts during those first few seconds, its initial connection fails immediately.

In [Handling service healthchecks and restarts in Docker Compose](/en/posts/docker-compose-healthcheck-restart/), I tested `service_healthy` with Nginx. Here, I reproduce the PostgreSQL startup race directly and extend the chain to include one-shot Flyway schema migrations.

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

Running this stack launches `app-1` right after `postgres-1` starts, causing an immediate failure against `postgres:5432`:

```bash
docker compose -f compose-bad.yaml up --abort-on-container-exit --exit-code-from app
```

```text
Container w1-2-bad-app-1 Starting
app-1       | psql: error: connection to server at "postgres" (172.26.0.2), port 5432 failed: Connection refused
app-1       | 	Is the server running on that host and accepting TCP/IP connections?
app-1 exited with code 2
```

A Spring Boot container hits the same failure window when HikariCP attempts to open its initial pool against `postgres:5432` and aborts context startup.

## Container started vs. service healthy

The long-form `depends_on` syntax bridges that gap by letting Compose wait for explicit health or completion states before starting downstream containers.

```mermaid
sequenceDiagram
    autonumber
    participant Compose as Docker Compose
    participant DB as PostgreSQL
    participant Flyway as Flyway (One-shot)
    participant App as Application

    Compose->>DB: Start container (initdb running)
    loop Poll pg_isready every interval
        Compose->>DB: pg_isready -U appuser -d appdb
        DB-->>Compose: Non-zero (starting)
    end
    DB-->>Compose: Exit 0 (healthy)
    Compose->>Flyway: service_healthy met → run migrate
    Flyway->>DB: Apply V1__init.sql
    Flyway-->>Compose: Exit 0
    Compose->>App: service_completed_successfully met → start app
    App->>DB: Query initialized schema
```

Compose supports three dependency conditions:

| Condition | What Compose waits for | Typical use case |
| :--- | :--- | :--- |
| `service_started` (default) | Target container process has started | Loosely coupled helper services |
| `service_healthy` | Target `healthcheck` reports `healthy` | Long-running stores (PostgreSQL, Redis, Kafka) |
| `service_completed_successfully` | Target container exits with status `0` | One-shot jobs (Flyway, Liquibase, seed scripts) |

## Defining reliable PostgreSQL and Redis healthchecks

Before referencing `service_healthy`, the dependency itself needs an accurate `healthcheck` block.

- **PostgreSQL**: Use `pg_isready -U <user> -d <db>`. Passing the target database name prevents false positives before database creation completes.
- **Redis**: Use `redis-cli ping` (or pass `REDISCLI_AUTH` via environment variable instead of `-a` flags when authentication is enabled).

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

Use `CMD-SHELL` when you need shell variable expansion (such as `$$POSTGRES_USER`), and `CMD` array form when all arguments are static.

## Verifying a three-stage PostgreSQL, Flyway, and app chain

Even after PostgreSQL accepts connections, an application starting before schema migrations finish will fail with `relation does not exist`. Separating Flyway into a one-shot service and gating the app on both `postgres(service_healthy)` and `flyway(service_completed_successfully)` solves this cleanly.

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

Starting the stack with `docker compose up -d` produced the exact expected sequence:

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

PostgreSQL became healthy at `5.2s`, Flyway applied `V1__init.sql` and exited `0` at `6.2s`, and `app` started immediately afterward and queried the `sample-order` row without errors.

## Operational pitfalls to watch out for

Testing this chain locally surfaced three practical traps worth guarding against:

- **One-shot containers clash with `--exit-code-from`**: Running `docker compose up --exit-code-from app` in CI implicitly turns on `--abort-on-container-exit`. As soon as the one-shot `flyway` container finishes with exit code `0`, Compose tears down the entire stack—including `postgres`—causing `app` to fail with `could not translate host name "postgres"`. In CI, start the stack with `docker compose up -d` and then run your test job via `docker compose run --rm`, or wait on the target container explicitly.
- **Temporary `initdb` server false positives**: During first-time initialization, the PostgreSQL image briefly starts a temporary server on a Unix socket. Passing `-h 127.0.0.1` alongside `-U` and `-d` to `pg_isready` ensures the check verifies TCP readiness rather than the temporary bootstrap socket.
- **Startup ordering is not runtime resilience**: Compose only evaluates `depends_on` during startup. If PostgreSQL restarts later, Compose will not re-run your dependency graph, so applications still need sensible connection-pool retry and timeout settings.

## References

- [Docker Docs — Compose `depends_on` reference](https://docs.docker.com/reference/compose-file/services/#depends_on)
- [Docker Docs — Control startup and shutdown order in Compose](https://docs.docker.com/compose/how-tos/startup-order/)
- [PostgreSQL Documentation — `pg_isready`](https://www.postgresql.org/docs/current/app-pg-isready.html)
