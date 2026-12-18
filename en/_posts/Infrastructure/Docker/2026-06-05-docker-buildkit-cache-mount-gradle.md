---
title: "Speeding up Gradle Docker builds with BuildKit cache mounts"
description: "Keep Gradle dependency caches warm across Docker layer invalidations with BuildKit --mount=type=cache, measured locally and wired into GitHub Actions."
date: 2026-06-05 12:00:00 +0900
tags: [docker, caching, gradle, ci-cd]
alt_url: /posts/docker-buildkit-cache-mount-gradle/
mermaid: true
---

> Docker's layer cache invalidates every step below a modified `COPY` instruction, forcing `./gradlew bootJar` to re-download hundreds of megabytes of dependencies whenever `build.gradle.kts` changes. BuildKit's `--mount=type=cache` keeps dependency caches outside the image layers so incremental builds stay fast without bloating the final image.

> Cache-mount timings below were measured on Docker Engine `29.9.3` (`linux/arm64`), Docker Buildx `v0.38.1`, and `alpine:3.21`.
{: .prompt-info }

## Why standard Docker layer caching still re-downloads dependencies

Copying `build.gradle.kts` before `src/` protects you from source-only edits, but adding a single library invalidates the dependency layer and wipes `/root/.gradle/caches` inside the build container. Every JAR must then be fetched from remote repositories all over again.

Moving dependency caches into a persistent BuildKit cache mount decouples package storage from Dockerfile layer invalidation:

```mermaid
flowchart LR
    subgraph Normal["Standard RUN (cache inside layer)"]
        N1["Edit src or build.gradle"] --> N2["RUN layer invalidated"]
        N2 --> N3["Re-download all dependencies"]
    end
    subgraph CacheMount["BuildKit --mount=type=cache"]
        C1["Edit src or build.gradle"] --> C2["RUN re-executes"]
        C2 --> C3["Reuse BuildKit cache mount<br/>(fetch only changed artifacts)"]
    end
```

## Measuring BuildKit cache mounts locally

`RUN --mount=type=cache,target=...` attaches a BuildKit-managed directory only while that `RUN` step executes and detaches it before committing the layer. Build speed improves while the final image carries zero cache bloat.

Testing an identical workload—fetching `spring-core` and `jackson-databind` JARs from Maven Central while invalidating `COPY stamp.txt .` on every build—illustrates both the caching behavior and the overhead boundary clearly:

```dockerfile
# Dockerfile.nocache (cache baked into layer)
FROM eclipse-temurin:21-jre-alpine
WORKDIR /app
COPY stamp.txt .
RUN mkdir -p /root/.cache/jars \
    && [ -f /root/.cache/jars/spring-core.jar ] || wget -qO /root/.cache/jars/spring-core.jar https://repo1.maven.org/maven2/org/springframework/spring-core/6.2.1/spring-core-6.2.1.jar \
    && [ -f /root/.cache/jars/jackson.jar ] || wget -qO /root/.cache/jars/jackson.jar https://repo1.maven.org/maven2/com/fasterxml/jackson/core/jackson-databind/2.18.2/jackson-databind-2.18.2.jar \
    && cp /root/.cache/jars/*.jar /app/
```

```dockerfile
# Dockerfile.cache (BuildKit cache mount)
# syntax=docker/dockerfile:1
FROM eclipse-temurin:21-jre-alpine
WORKDIR /app
COPY stamp.txt .
RUN --mount=type=cache,id=demo-jars,target=/root/.cache/jars \
    ([ -f /root/.cache/jars/spring-core.jar ] || wget -qO /root/.cache/jars/spring-core.jar https://repo1.maven.org/maven2/org/springframework/spring-core/6.2.1/spring-core-6.2.1.jar) \
    && ([ -f /root/.cache/jars/jackson.jar ] || wget -qO /root/.cache/jars/jackson.jar https://repo1.maven.org/maven2/com/fasterxml/jackson/core/jackson-databind/2.18.2/jackson-databind-2.18.2.jar) \
    && cp /root/.cache/jars/*.jar /app/
```

```text
# Warm rebuild after editing stamp.txt (2 JARs)
Standard RUN (nocache):    0.62s | Image size 309MB (re-downloads every build + leaves cache in layer)
Cache mount (cache_mount): 1.01s | Image size 302MB (0 remote downloads + cache excluded from final image)
```

Two practical takeaways stand out. First, `--mount=type=cache` survives layer invalidation, eliminates repeat remote downloads, and keeps the 7MB cache out of the final image (`302MB` vs `309MB`). Second, for tiny 3MB downloads on a fast connection, mount setup overhead can match download time; the real speedup shows up once a Spring Boot Gradle build pulls dozens of JARs totaling hundreds of megabytes.

## Mounting Gradle caches in a multi-stage Dockerfile

Gradle writes downloaded dependencies and wrapper distributions to two paths:

- `/root/.gradle/caches`: downloaded JARs and transformed artifact caches
- `/root/.gradle/wrapper`: Gradle distribution archives fetched by `./gradlew`

Mount both directories explicitly during the build step:

```dockerfile
# syntax=docker/dockerfile:1
FROM eclipse-temurin:21-jdk AS builder
WORKDIR /workspace

COPY gradlew settings.gradle.kts build.gradle.kts ./
COPY gradle ./gradle
COPY src ./src

RUN --mount=type=cache,id=gradle-caches,target=/root/.gradle/caches \
    --mount=type=cache,id=gradle-wrapper,target=/root/.gradle/wrapper \
    ./gradlew bootJar --no-daemon -x test
```

Assigning explicit `id=` values makes caches easy to inspect and share across services on the same builder. Pair this builder stage with the runtime stage from [Optimizing Spring Boot Docker images with multi-stage builds](/en/posts/docker-image-multistage-build/).

## Persisting BuildKit caches in GitHub Actions

Ephemeral GitHub Actions runners start with an empty disk on every job, so local cache mounts disappear unless you attach a remote cache backend via `docker/build-push-action`:

```yaml
# .github/workflows/build.yml (excerpt)
- name: Set up Docker Buildx
  uses: docker/setup-buildx-action@v3

- name: Build and push image
  uses: docker/build-push-action@v6
  with:
    context: .
    push: true
    tags: ghcr.io/my-org/order-service:${{ github.sha }}
    cache-from: type=gha
    cache-to: type=gha,mode=max
```

Always set `mode=max` so intermediate `builder` stage layers are exported alongside the final runtime stage. If a large monorepo hits GitHub Actions' 10GB cache quota, switch to a container registry cache (`type=registry,ref=ghcr.io/my-org/order-service:buildcache,mode=max`).

## Operational pitfalls and checklist

- **Prevent concurrent Gradle lock contention**: When parallel matrix jobs share a builder, add `,sharing=locked` to `--mount=type=cache,target=/root/.gradle/caches,sharing=locked` to serialize access cleanly.
- **Clearing stuck cache mounts**: `docker build --no-cache` skips layer cache but can keep cache mounts intact. Prune cache mounts explicitly with `docker builder prune --filter type=exec.cachemount`.
- **Track host cache disk growth**: Inspect BuildKit cache usage periodically with `docker buildx du` so long-lived CI runners do not run out of disk space.

## References

- [Docker Docs — Optimize cache usage in builds](https://docs.docker.com/build/cache/optimize/)
- [Docker Docs — GitHub Actions cache backend (`type=gha`)](https://docs.docker.com/build/cache/backends/gha/)
- [Gradle Documentation — Build Cache](https://docs.gradle.org/current/userguide/build_cache.html)
