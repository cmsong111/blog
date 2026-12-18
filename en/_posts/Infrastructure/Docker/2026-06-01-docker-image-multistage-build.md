---
title: "Optimizing Spring Boot Docker images with multi-stage builds"
description: "Compare single-stage JDK vs. multi-stage JRE image sizes locally and preserve Docker layer caching with Spring Boot Layered JAR (jarmode=tools)."
date: 2026-06-01 12:00:00 +0900
tags: [docker, spring-boot, performance]
alt_url: /posts/docker-image-multistage-build/
mermaid: true
---

> Building and running a Java service inside a single JDK stage ships the compiler, build cache, and source tree into production. Separating the builder from a minimal JRE runtime and extracting Spring Boot layers with `jarmode=tools` cuts image size in half while keeping layer caches warm across code edits.

> Image sizes below were measured on Docker Engine `29.9.3` (`linux/arm64`, containerd image store enabled) using `eclipse-temurin:21-jdk` and `eclipse-temurin:21-jre-alpine`. The `jarmode=tools` extraction syntax applies to Spring Boot 3.3+ and 4.x.
{: .prompt-info }

## Why single-stage JDK images bloat quickly

A single-stage Dockerfile that copies the repository and runs Gradle inside `eclipse-temurin:21-jdk` works locally, but it drags three expensive liabilities into every deployment:

1. **Full JDK overhead**: Production containers only need a JRE, yet `javac`, headers, and diagnostic tools stay baked into the final image.
2. **Leaked build artifacts and sources**: `COPY . .` and Gradle caches remain trapped in lower layers even if deleted later.
3. **Wider CVE surface**: Package managers and build utilities inflate vulnerability scan reports.

Measuring a minimal Java 21 class (`App.java`) paired with a 25MB dummy dependency JAR (`deps-mock.jar`) shows the immediate difference between single-stage and multi-stage builds:

```dockerfile
# Dockerfile.single (single-stage JDK image)
FROM eclipse-temurin:21-jdk
WORKDIR /workspace
COPY App.java deps-mock.jar ./
RUN javac App.java
CMD ["java", "App"]
```

```dockerfile
# Dockerfile.multi (multi-stage: JDK builder -> Alpine JRE runner)
FROM eclipse-temurin:21-jdk AS builder
WORKDIR /workspace
COPY App.java deps-mock.jar ./
RUN javac App.java

FROM eclipse-temurin:21-jre-alpine
WORKDIR /app
COPY --from=builder /workspace/deps-mock.jar /app/lib/deps-mock.jar
COPY --from=builder /workspace/App.class /app/App.class
CMD ["java", "App"]
```

```bash
docker build -t w2-01-single -f Dockerfile.single .
docker build -t w2-01-multi -f Dockerfile.multi .
docker image ls --format '{{.Repository}}:{{.Tag}} -> {{.Size}}' | grep w2-01
docker run --rm w2-01-multi
```

```text
w2-01-single:latest -> 799MB
w2-01-multi:latest  -> 347MB
Hello from Java 21.0.13.1
```

Moving from a single JDK stage to an Alpine JRE runner reduced the local stored image size from **799MB to 347MB (56.6% smaller)** without touching the application code.

## Keeping layer caches warm with Spring Boot Layered JAR

Multi-stage builds eliminate the JDK, but copying one 60MB Fat JAR (`COPY --from=builder app.jar app.jar`) still breaks Docker layer caching on every single commit: changing one line of controller code alters the entire JAR hash and forces a full 60MB layer upload.

Spring Boot's **Layered JAR** splits the archive into four layers ordered from least frequently changed to most frequently changed:

```mermaid
flowchart TD
    B["Stage 1: Builder (eclipse-temurin:21-jdk)"] --> J["Build bootJar & extract layers"]
    J --> L1["1. dependencies (rarely changes · cache hit)"]
    J --> L2["2. spring-boot-loader (cache hit)"]
    J --> L3["3. snapshot-dependencies"]
    J --> L4["4. application (changes per commit · tens of KB)"]
    L1 --> R["Stage 2: Runtime (eclipse-temurin:21-jre-alpine)"]
    L2 --> R
    L3 --> R
    L4 --> R
```

In Spring Boot 3.3+ and 4.x, extract layers using the unified `-Djarmode=tools` command (replacing legacy `layertools`):

```bash
java -Djarmode=tools -jar app.jar extract --layers --launcher --destination extracted
```

Copying `dependencies` first and `application` last ensures that routine code changes only rebuild and push the tiny top layer.

## Production multi-stage Dockerfile for Spring Boot

Combining BuildKit cache mounts, Layered JAR extraction, and a fixed numeric non-root user gives a clean production baseline:

```dockerfile
# syntax=docker/dockerfile:1

FROM eclipse-temurin:21-jdk AS builder
WORKDIR /workspace

COPY gradlew settings.gradle.kts build.gradle.kts ./
COPY gradle ./gradle
RUN --mount=type=cache,target=/root/.gradle/caches \
    --mount=type=cache,target=/root/.gradle/wrapper \
    ./gradlew dependencies --no-daemon

COPY src ./src
RUN --mount=type=cache,target=/root/.gradle/caches \
    --mount=type=cache,target=/root/.gradle/wrapper \
    ./gradlew bootJar --no-daemon -x test

RUN java -Djarmode=tools -jar build/libs/*.jar extract --layers --launcher --destination extracted

FROM eclipse-temurin:21-jre-alpine AS runner
WORKDIR /app

RUN addgroup -g 10001 -S appgroup && adduser -u 10001 -S appuser -G appgroup

COPY --from=builder --chown=10001:10001 /workspace/extracted/dependencies/ ./
COPY --from=builder --chown=10001:10001 /workspace/extracted/spring-boot-loader/ ./
COPY --from=builder --chown=10001:10001 /workspace/extracted/snapshot-dependencies/ ./
COPY --from=builder --chown=10001:10001 /workspace/extracted/application/ ./

USER 10001:10001
EXPOSE 8080

ENTRYPOINT ["java", "-XX:MaxRAMPercentage=75.0", "org.springframework.boot.loader.launch.JarLauncher"]
```

Note that Spring Boot 3.2+ moved `JarLauncher` to **`org.springframework.boot.loader.launch.JarLauncher`**; using the older package path fails at startup with `ClassNotFoundException`.

## Choosing the right runtime base image

| Base image | Strengths | Trade-offs | Best fit |
| :--- | :--- | :--- | :--- |
| `eclipse-temurin:21-jre-alpine` | Smallest size and fastest pull times | Uses `musl libc` (watch native libraries and DNS quirks) | Standard REST APIs and microservices |
| `eclipse-temurin:21-jre-noble` | Full `glibc` compatibility and familiar tools | Larger footprint than Alpine | Apps with JNI or native C/C++ bindings |
| `gcr.io/distroless/java21-debian12` | No shell or package manager; minimal CVEs | No interactive `sh` (requires `kubectl debug` or `netshoot`) | Strict security compliance workloads |

To cut Gradle dependency download times inside Stage 1 as well, pair this setup with [Speeding up Gradle Docker builds with BuildKit cache mounts](/en/posts/docker-buildkit-cache-mount-gradle/). For non-root `COPY --chown` details, see [Hardening Docker images with non-root users and Trivy scans](/en/posts/docker-security-non-root-trivy/).

## Practical checklist before shipping

- **Maintain a `.dockerignore` file**: Exclude `.git`, `build/`, `.gradle/`, and IDE metadata so unrelated edits never invalidate `COPY` layers.
- **Disable the plain JAR task**: Set `tasks.named<Jar>("jar") { enabled = false }` in `build.gradle.kts` so `build/libs/` contains only the executable boot JAR.
- **Install `tzdata` on Alpine if needed**: Alpine omits timezone databases by default; add `apk add --no-cache tzdata` if your service relies on `TZ=Asia/Seoul` or locale-specific formatting.

## References

- [Docker Docs — Multi-stage builds](https://docs.docker.com/build/building/multi-stage/)
- [Spring Boot Reference — Efficient Container Images (`jarmode=tools`)](https://docs.spring.io/spring-boot/reference/packaging/container-images/efficient-images.html)
- [Eclipse Temurin Official Docker Images](https://hub.docker.com/_/eclipse-temurin)
