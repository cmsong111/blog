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

A single-stage Dockerfile that copies the repository and runs Gradle inside `eclipse-temurin:21-jdk` works on a laptop, so teams often ship it to staging and production unchanged. The syntax is valid, but packing the build environment and runtime into one `FROM` stage drags three expensive liabilities into every image pull:

1. **Full JDK overhead**: Running compiled bytecode only requires a JRE, yet `javac`, C headers, `jmod` archives, and developer diagnostics stay baked into the final image. Every node scaling up a new replica has to pull hundreds of megabytes that the running JVM will never execute.
2. **Leaked build artifacts and sources**: `COPY . .` pulls in source files, test fixtures, and intermediate `.class` outputs. Even if you delete those files in a later `RUN rm -rf` instruction, Docker stores each instruction as an immutable layer, so the deleted bytes remain inside lower layers of the image history.
3. **Wider CVE surface**: Build images ship shells, compilers, and OS package managers that security scanners flag continuously. Separating the build stage from the runtime stage cuts the number of installed packages you have to track and patch.

To measure the concrete footprint difference without Gradle noise, I built two images from the same minimal Java 21 class (`App.java`) and a 25MB dummy dependency JAR (`deps-mock.jar`). The first stays inside `eclipse-temurin:21-jdk`; the second compiles in a `builder` stage and copies only the compiled class and dependency JAR into `eclipse-temurin:21-jre-alpine`:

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

Moving from a single JDK stage to an Alpine JRE runner reduced the local stored image size from **799MB to 347MB (56.6% smaller)** without touching the application code. Those figures reflect local uncompressed storage under the containerd image store; the compressed transfer size pushed to a container registry shrinks even further.

## Keeping layer caches warm with Spring Boot Layered JAR

Multi-stage builds eliminate the JDK, but copying a single 60MB Spring Boot Fat JAR with `COPY --from=builder app.jar app.jar` still breaks Docker layer caching on every commit. Docker caches image layers by content digest, so editing a single line in a controller changes the checksum of the entire Fat JAR. That invalidates the `COPY` layer and forces CI to rebuild and upload all 60MB to your registry on every release, even though 95% of those bytes are unchanged third-party dependencies.

Spring Boot's **Layered JAR** solves this by embedding a `BOOT-INF/layers.idx` manifest inside the executable JAR. That index groups the archive into four ordered layers from least frequently changed to most frequently changed: external `dependencies`, the `spring-boot-loader`, `snapshot-dependencies`, and your own `application` classes and resources.

```mermaid
flowchart TD
    B["Stage 1: JDK Builder<br/>bootJar + jarmode=tools extract"] --> L1["Bottom layer: dependencies & loader<br/>rarely changes · cache hit"]
    L1 --> L2["Middle layer: snapshot-dependencies<br/>rebuilds on snapshot updates"]
    L2 --> L3["Top layer: application<br/>changes per commit · tiny push"]
    L3 --> R["Stage 2: JRE Alpine Runtime<br/>Non-root · JarLauncher"]
```

In Spring Boot 3.3+ and 4.x, extract those layers using the unified `-Djarmode=tools` command, which replaces the older `layertools` mode:

```bash
java -Djarmode=tools -jar app.jar extract --layers --launcher --destination extracted
```

Passing `--launcher` unpacks the `org.springframework.boot.loader.launch.JarLauncher` classes into `spring-boot-loader/` so the runtime stage can start the unpacked application directly without repackaging a JAR. When you `COPY` `dependencies` first and `application` last in the runtime stage, routine code edits reuse the cached lower layers locally and in the registry—only the tiny `application` layer changes and transfers.

## Production multi-stage Dockerfile for Spring Boot

Combining BuildKit cache mounts, Layered JAR extraction, and a fixed numeric non-root user gives you a clean production baseline. Notice how each `COPY` instruction sets ownership inline with `--chown=10001:10001`. Avoid copying files as `root` and running `RUN chown -R 10001:10001 /app` afterward: on overlayfs, changing file metadata in a subsequent `RUN` layer copies up every touched JAR into that new layer, nearly doubling the size of your dependency layers.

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

Two details in Stage 1 also keep rebuilds predictable. First, copying `gradlew`, `settings.gradle.kts`, and `build.gradle.kts` before `COPY src ./src` lets Docker skip dependency resolution whenever only application source files change. Second, the `--mount=type=cache` flags persist Gradle's downloaded artifacts across builds inside BuildKit's cache directory without writing them into any final image layer.

In Stage 2, notice `USER 10001:10001` uses a numeric UID and GID rather than the username `appuser`. Kubernetes `securityContext.runAsNonRoot: true` checks whether the image declares a numeric non-zero UID before launching the container; if you write `USER appuser`, the kubelet cannot verify that `appuser` isn't UID `0` without reading `/etc/passwd` and rejects the Pod at admission time. After building, you can confirm the final layer breakdown and size with `docker history <image>` to verify that `application` sits cleanly on top of the cached dependency layers.

> Two common mistakes break this Dockerfile in CI. First, Spring Boot 3.2+ relocated `JarLauncher` from `org.springframework.boot.loader.JarLauncher` to **`org.springframework.boot.loader.launch.JarLauncher`**; keeping the old class path fails at startup with `ClassNotFoundException`. Second, if you leave Gradle's default `jar` task enabled, `build/libs/*.jar` matches both the executable boot JAR and the `*-plain.jar` archive, causing the `jarmode=tools` extraction step to fail.
{: .prompt-warning }

## Choosing the right runtime base image and when not to use multi-stage Dockerfiles

Don't pick a runtime base image by megabytes alone. Match it to your native library dependencies and how your team debugs containers in production:

| Base image | Strengths | Trade-offs | Best fit |
| :--- | :--- | :--- | :--- |
| `eclipse-temurin:21-jre-alpine` | Smallest size and fastest pull times | Uses `musl libc` (watch native libraries and DNS quirks) | Standard REST APIs and microservices |
| `eclipse-temurin:21-jre-noble` | Full `glibc` compatibility and familiar tools | Larger footprint than Alpine | Apps with JNI or native C/C++ bindings |
| `gcr.io/distroless/java21-debian12` | No shell or package manager; minimal CVEs | No interactive `sh` (requires `kubectl debug` or `netshoot`) | Strict security compliance workloads |

Writing and maintaining a custom multi-stage Dockerfile isn't always the right choice, either. Skip it in two situations:

- **Your CI pipeline already compiles, tests, and signs the JAR in an earlier job**: Running Gradle a second time inside `docker build` duplicates work and complicates artifact provenance. In that workflow, pass the pre-built boot JAR into a lightweight runtime Dockerfile that only runs `jarmode=tools extract` and copies the four layers.
- **You need org-wide JVM base image standardization across dozens of services**: Maintaining copy-pasted Dockerfiles in every repository causes base image tags and security patches to drift. Cloud Native Buildpacks (`./gradlew bootBuildImage`) or Google Jib build layered Spring Boot images directly from Gradle without hand-maintained Dockerfiles.

To cut Gradle dependency download times inside Stage 1 as well, pair this setup with [Speeding up Gradle Docker builds with BuildKit cache mounts](/en/posts/docker-buildkit-cache-mount-gradle/). For non-root `COPY --chown` details and Trivy vulnerability scanning, see [Hardening Docker images with non-root users and Trivy scans](/en/posts/docker-security-non-root-trivy/).

## Practical checklist before shipping

Verify these four items before pushing your multi-stage Spring Boot image to production:

- [ ] Maintain a `.dockerignore` file excluding `.git`, `build/`, `.gradle/`, and IDE metadata so unrelated edits never bloat the build context or invalidate `COPY` layers.
- [ ] Disable Gradle's plain JAR task (`tasks.named<Jar>("jar") { enabled = false }`) in `build.gradle.kts` so `build/libs/` contains only the executable boot JAR.
- [ ] If you choose Alpine, verify whether your app needs `apk add --no-cache tzdata` (for `TZ=Asia/Seoul` or regional timezones) or font packages for PDF and image rendering.
- [ ] Confirm that `ENTRYPOINT` uses JSON exec form with `org.springframework.boot.loader.launch.JarLauncher` (Spring Boot 3.2+) so signals reach the JVM directly.

## References

{% linkpreview "https://docs.docker.com/build/building/multi-stage/" %}
{% linkpreview "https://docs.spring.io/spring-boot/reference/packaging/container-images/efficient-images.html" %}
{% linkpreview "https://hub.docker.com/_/eclipse-temurin" %}
