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

Putting the Spring Boot application itself inside a container during active development slows down every edit with rebuilds. Running only PostgreSQL and Redis in Docker Compose gives you native IDE breakpoints and hot reload while guaranteeing identical database versions across the team.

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
        PG --- V1
        RD --- V2
    end
    App -->|"JDBC"| PG
    App -->|"Lettuce"| RD
```

Binding published ports to `127.0.0.1` prevents other machines on shared Wi-Fi or office networks from reaching your local development database.

## Separating .env.example to prevent port collisions

Commit only `.env.example` with safe defaults and add `.env` to `.gitignore`. Developers running multiple stacks simultaneously can override host ports in `.env` without touching `compose.yaml`:

```ini
# .env.example (committed to Git)
POSTGRES_HOST_PORT=15432
POSTGRES_DB=app_dev
POSTGRES_USER=app_user
POSTGRES_PASSWORD=local_dev_pw

REDIS_HOST_PORT=16379
REDIS_PASSWORD=local_redis_pw
```

Remember that `.env` substitutes `${VAR}` placeholders inside `compose.yaml` and does not inject variables automatically into containers. For full precedence rules and `secrets` usage, see [Understanding .env, env_file, environment, and secrets precedence in Docker Compose](/en/posts/docker-compose-env-precedence-and-secrets/).

## Standard compose.yaml and startup verification

Use the standard `compose.yaml` filename without the obsolete top-level `version:` key:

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

Running `docker compose up -d --wait` blocks until both healthchecks pass:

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

## Connecting Spring Boot's local profile

Point `application-local.yml` at `127.0.0.1` using matching defaults:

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

While `spring-boot-docker-compose` can auto-discover `compose.yaml` on startup, explicit `application-local.yml` placeholders remain easier to debug when switching ports across multiple repositories.

## Team workflow checklist

- **Bind local ports to `127.0.0.1`**: Avoid exposing development databases on `0.0.0.0`.
- **Keep `down` and `down -v` distinct**: Use `docker compose down` to preserve volumes and `docker compose down -v` only when resetting schemas from scratch.
- **Move optional tools behind profiles**: As pgAdmin or monitoring tools grow, split them using [Splitting Docker Compose stacks with profiles and overrides](/en/posts/docker-compose-profiles-override/).

## References

- [Docker Docs — Compose File Reference](https://docs.docker.com/reference/compose-file/)
- [Docker Docs — `docker compose up --wait`](https://docs.docker.com/reference/cli/docker/compose/up/)
- [Spring Boot Reference — Docker Compose Support](https://docs.spring.io/spring-boot/reference/features/dev-services.html#features.dev-services.docker-compose)
