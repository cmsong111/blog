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

Docker caches each Dockerfile instruction using a hash of the parent layer combined with the command and the checksums of copied files. That model works well when upstream instructions rarely change, because Docker skips unchanged layers in milliseconds. The trouble starts the moment any single file in an earlier `COPY` changes: Docker invalidates that layer and every instruction beneath it in a chain reaction.

Many Gradle Dockerfiles work around source edits by copying `build.gradle.kts`, `settings.gradle.kts`, and the `gradle/` wrapper first, running `./gradlew dependencies`, and only then copying `src/`. That pattern protects you while you edit Kotlin or Java application code. Yet the moment you add one library or bump a single dependency version in `build.gradle.kts`, the file checksum changes, the dependency layer invalidates, and Docker executes the `RUN` step in a fresh container with an empty `/root/.gradle/caches` directory.

The underlying limitation is simple: **standard `RUN` instructions store downloaded dependencies inside the image layer itself**. When that layer breaks, all previously downloaded JARs vanish along with it, forcing Gradle to fetch hundreds of megabytes from Maven Central from scratch. Even worse, if you forget to use a multi-stage build or fail to clean up `/root/.gradle` in the same `RUN` instruction, those cached artifacts remain baked into the final image and inflate every pull and push.

BuildKit solves this by decoupling package caches from Dockerfile layer invalidation. With `--mount=type=cache`, BuildKit attaches a persistent, builder-managed directory only while the `RUN` command executes and detaches it before committing the layer. Even when a `COPY` change forces the `RUN` step to re-execute, Gradle still sees every previously downloaded JAR on disk and fetches only the delta.

```mermaid
flowchart TD
    A["Edit src or build.gradle.kts"] --> B["COPY layer checksum changes"]
    B --> C["RUN ./gradlew layer invalidated"]
    C --> D["Standard RUN: empty /root/.gradle re-downloads all JARs"]
    C --> E["--mount=type=cache: attach persistent BuildKit cache"]
    E --> F["Fetch only changed artifacts and detach mount"]
```

## Measuring BuildKit cache mounts locally

`RUN --mount=type=cache,target=...` mounts a BuildKit-managed directory at the specified path inside the build container for the duration of that single `RUN` step. Because BuildKit unmounts the directory before committing the layer diff, the build step gets full read/write access to warm caches while the resulting image layer carries zero bytes of cache bloat.

To verify both the caching behavior and its overhead boundary, I built two Dockerfiles that download `spring-core` and `jackson-databind` JARs from Maven Central and copy them into `/app/`. Before each warm rebuild, I modified `stamp.txt` so the preceding `COPY stamp.txt .` layer invalidated every time.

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

Two practical facts emerge from this measurement:

1. **Zero remote re-downloads and smaller images**: Even though `stamp.txt` invalidated the `RUN` layer on every rebuild, `--mount=type=cache` kept both JARs warm on the host builder, eliminated all remote downloads, and shaved the 7MB cache directory off the final image (`302MB` vs. `309MB`).
2. **Mount setup overhead matters for tiny downloads**: Fetching only two small JARs (~3MB total) over a fast connection took `0.62s` with a standard `RUN`, whereas mounting and unmounting the BuildKit cache took `1.01s`. Cache mounts don't pay off for trivial 2–3MB fetches; they deliver substantial wall-clock savings once a real Spring Boot Gradle project pulls dozens of transitive dependencies totaling hundreds of megabytes and runs Gradle artifact transforms.

## Comparing cache strategies and when not to use cache mounts

No single Docker caching mechanism covers local laptops, long-lived self-hosted runners, and ephemeral cloud CI runners equally well. Pick and combine them based on where the builder runs and what invalidates most often.

| Strategy | Standard layer cache | BuildKit `--mount=type=cache` | Remote cache (`type=gha` / `type=registry`) |
| :--- | :--- | :--- | :--- |
| **Storage location** | Local image layer store | Host BuildKit cache volume | GitHub Actions cache or container registry |
| **Resilience to `build.gradle` edits** | Low (invalidates entire downstream layer) | **High** (downloads only changed artifacts) | Medium (restores intermediate layers with `mode=max`) |
| **Final image size impact** | Bloats image if not cleaned in same `RUN` | **Zero bytes** (unmounted before commit) | Zero bytes (stored out-of-band as cache metadata) |
| **Persistence on ephemeral CI VMs** | None (lost when job ends) | None on its own (tied to builder disk) | **High** (persists across workflow runs) |
| **Best fit** | Infrequently changing OS/tool layers | Local dev, self-hosted runners, Gradle/npm caches | Ephemeral hosted CI runners (GitHub Actions) |

You should also recognize **when not to use `--mount=type=cache`**. First, never point `target=` at an output directory that must survive into the final image (such as `/app/build/libs`). BuildKit unmounts the cache directory as soon as the `RUN` step finishes, leaving that path empty in the committed layer; always mount only package or build cache directories and write build outputs into regular container paths. Second, avoid shared cache mounts in strict hermetic or compliance-audited release pipelines where leftover state from a previous build could compromise reproducibility—use an immutable internal artifact mirror or a clean isolated build instead. Third, as the local test above showed, if a step downloads only a few megabytes and rarely invalidates, standard layer caching avoids unnecessary mount overhead.

## Mounting Gradle caches in a multi-stage Dockerfile

Gradle writes external downloads and reusable transform outputs to two main paths inside the container's home directory:

- `/root/.gradle/caches`: downloaded Maven JARs, POM metadata, and Gradle artifact transform caches
- `/root/.gradle/wrapper`: Gradle distribution archives and unpacked binaries fetched by `./gradlew`

Mounting both directories during the build step keeps both the Gradle wrapper and every previously resolved dependency warm across edits to `build.gradle.kts` and `src/`:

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

A few implementation details make this pattern reliable in multi-service repositories:

- **Assign explicit `id=` values**: Setting `id=gradle-caches` makes it easy to inspect cache size with `docker buildx du` and share dependencies across Spring Boot microservices built on the same host. If two projects use incompatible Gradle configurations or private repository credentials, prefix the `id` with the service name to keep caches isolated.
- **Keep `--no-daemon` enabled**: Inside a container build, a background Gradle daemon only wastes memory and exits when the container stops. Because the cache mount persists JARs and transform caches on disk across invocations, running `--no-daemon` still avoids repeat network downloads.
- **Pair with a slim runtime stage**: Copy only the built JAR or extracted layers from `builder` into a minimal JRE runtime stage, as covered in [Optimizing Spring Boot Docker images with multi-stage builds](/en/posts/docker-image-multistage-build/).

## Persisting BuildKit caches in GitHub Actions

GitHub Actions hosted runners (`ubuntu-latest`) spin up a brand-new ephemeral VM for every job. A Dockerfile with `--mount=type=cache` speeds up local rebuilds immediately, yet on a clean hosted runner the local BuildKit cache directory starts empty every time unless you wire in a remote cache backend via `docker/build-push-action`.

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

Keep three CI constraints in mind when configuring remote cache backends:

- **Always set `mode=max`**: The default `mode=min` exports only layers that appear in the final runtime stage. Without `mode=max`, BuildKit discards intermediate `builder` stage layers between runs, forcing a full compile on every commit.
- **Switch to `type=registry` if you hit the 10GB cap**: GitHub Actions enforces a 10GB cache quota per repository. In large monorepos where cache entries evict frequently, switching to a container registry cache (`type=registry,ref=ghcr.io/my-org/order-service:buildcache,mode=max`) provides more predictable retention.
- **Know what `type=gha` caches**: `type=gha` persists BuildKit layer cache across runs, whereas local `exec.cachemount` directories aren't automatically exported into every remote cache backend in the same way. If `build.gradle.kts` changes frequently in CI, pair BuildKit caching with a self-hosted persistent BuildKit builder or manage the Gradle cache explicitly with `gradle/actions/setup-gradle`.

## Operational pitfalls and checklist

> **Watch out for concurrent Gradle lock contention and `--no-cache` surprises.**
> BuildKit cache mounts default to `sharing=shared`. If parallel matrix jobs on the same builder run `./gradlew` against the same `id=gradle-caches` mount simultaneously, Gradle can hit `.lock` contention or corrupt cache metadata. Add `,sharing=locked` (`--mount=type=cache,id=gradle-caches,target=/root/.gradle/caches,sharing=locked`) on shared or parallel builders so BuildKit serializes access cleanly. Also remember that `docker build --no-cache` only bypasses Dockerfile layer caches and can leave cache mounts intact; to wipe a corrupted cache mount, run `docker builder prune --filter type=exec.cachemount` explicitly.
{: .prompt-warning }

Before rolling BuildKit cache mounts into your build pipeline, verify these four items:

- [ ] Does your Dockerfile declare `# syntax=docker/dockerfile:1` at the top and mount both `/root/.gradle/caches` and `/root/.gradle/wrapper` with `--mount=type=cache`?
- [ ] Have you evaluated `sharing=locked` on shared or parallel CI builders to prevent concurrent Gradle `.lock` collisions?
- [ ] On ephemeral runners like GitHub Actions, did you configure `cache-to: type=gha,mode=max` (or `type=registry,...,mode=max`) so intermediate `builder` layers persist?
- [ ] Do you inspect builder disk growth periodically with `docker buildx du` and prune stale mounts with `docker builder prune --filter type=exec.cachemount` when needed?

{% linkpreview "https://docs.docker.com/build/cache/optimize/" %}
{% linkpreview "https://docs.docker.com/build/cache/backends/gha/" %}
{% linkpreview "https://docs.gradle.org/current/userguide/build_cache.html" %}
