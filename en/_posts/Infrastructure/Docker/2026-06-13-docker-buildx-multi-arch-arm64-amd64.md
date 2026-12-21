---
title: "Building multi-arch ARM64 and AMD64 images with Docker Buildx"
description: "Fix exec format error across Apple Silicon and x86_64 servers by building multi-platform OCI images with Docker Buildx and $BUILDPLATFORM cross-builds."
date: 2026-06-13 12:00:00 +0900
tags: [docker, ci-cd, github-actions, build-tools]
alt_url: /posts/docker-buildx-multi-arch-arm64-amd64/
mermaid: true
---

> Pushing a default `docker build` image from an Apple Silicon Mac (`arm64`) to an x86_64 (`amd64`) Linux server fails immediately with `exec format error`. Docker Buildx packages both architectures behind a single OCI Image Index, and `FROM --platform=$BUILDPLATFORM` avoids slow QEMU emulation during compilation.

> All commands and outputs below were verified on Docker Engine `29.9.3` (`linux/arm64`, containerd image store enabled), Docker Buildx `v0.38.1`, and `alpine:3.21`.
{: .prompt-info }

## Why exec format error happens and how OCI Image Index solves it

Because containers share the host Linux kernel rather than emulating a separate CPU, compiled ELF binaries inside an image must match the host processor's instruction set architecture (ISA). When you run a default `docker build` on an Apple Silicon Mac (`arm64`), Docker produces a single-architecture `linux/arm64` image. Pushing that tag to an x86_64 (`amd64`) Linux server causes the kernel to reject the entrypoint binary immediately with `exec /bin/sh: exec format error`.

The standard solution is to publish an **OCI Image Index (Manifest List)** that groups multiple architecture-specific manifests behind a single human-readable tag such as `my-org/app:1.0`:

```mermaid
flowchart TD
    Tag["my-org/app:1.0<br/>(OCI Image Index / Manifest List)"]
    Tag -->|"linux/amd64"| AMD["AMD64 manifest<br/>(x86_64 Linux / EC2)"]
    Tag -->|"linux/arm64"| ARM["ARM64 manifest<br/>(Apple Silicon / AWS Graviton)"]
```

When a client runs `docker pull my-org/app:1.0`, Docker Engine inspects the index first, matches its own OS and CPU architecture, and downloads only the manifest and layers for that platform. Developers on Apple Silicon, CI runners on x86_64, and production clusters on AWS Graviton can all deploy the exact same tag without maintaining separate `-arm64` and `-amd64` naming schemes.

## Verifying multi-platform builds locally with Buildx

When you build for multiple platforms, every `RUN` instruction in a target-platform stage runs under QEMU user-mode emulation whenever the target differs from the host. To keep compilation fast, pin your builder stage to `FROM --platform=$BUILDPLATFORM` so compilation executes natively on the host CPU, and pass BuildKit's automatic `TARGETOS` and `TARGETARCH` arguments to produce artifacts for each target runtime stage:

```dockerfile
# Dockerfile (native builder + multi-arch runtime)
FROM --platform=$BUILDPLATFORM alpine:3.21 AS builder
ARG TARGETOS TARGETARCH
RUN mkdir -p /out && printf "built for %s/%s\n" "$TARGETOS" "$TARGETARCH" > /out/arch.txt

FROM alpine:3.21
COPY --from=builder /out/arch.txt /arch.txt
CMD ["cat", "/arch.txt"]
```

With Docker Engine 29's containerd image store enabled, you don't have to push to a remote registry just to verify a multi-platform index. Passing `--load` writes the full Manifest List straight into the local image store, where you can run both architectures under the same tag:

```bash
docker buildx version
docker buildx build --platform linux/amd64,linux/arm64 -t w2-13-multi:test --load .
docker image inspect w2-13-multi:test --format 'Id={{.Id}} Arch={{.Architecture}} Os={{.Os}}'
docker run --rm --platform linux/arm64 w2-13-multi:test
docker run --rm --platform linux/amd64 w2-13-multi:test
```

```text
github.com/docker/buildx v0.38.1
#11 exporting manifest list sha256:607efcc1484db85918e51d689df3c6d183bcec24f9f62852576ffad53f4ba22d done
Id=sha256:607efcc1484db85918e51d689df3c6d183bcec24f9f62852576ffad53f4ba22d Arch=arm64 Os=linux
# Output for --platform linux/arm64
built for linux/arm64
# Output for --platform linux/amd64
built for linux/amd64
```

Both `docker run --platform linux/arm64` and `docker run --platform linux/amd64` resolved from the same local tag `w2-13-multi:test` and printed their respective target architectures. For a closer look at how Engine 29 stores OCI indexes, layers, and SBOM attestations locally, see [Inspecting Docker Engine 29 containerd image store, OCI layers, and SBOMs](/en/posts/docker-engine-29-containerd-image-store-oci-sbom/).

> Warning: On legacy `overlay2` image stores (older Docker Engine versions or upgraded hosts that kept the classic graph driver), `docker buildx build --platform linux/amd64,linux/arm64 --load` fails because the classic store can only hold one architecture per tag. In that environment, create a `docker-container` builder driver and push directly to a registry with `--push`.
{: .prompt-warning }

It also helps to understand the two Buildx builder drivers you will encounter in practice. The default `docker` driver talks directly to the local daemon's BuildKit instance, which now supports multi-platform `--load` once the containerd image store is enabled, but does not support external cache exporters like `type=gha` or `type=registry`. The `docker-container` driver—which `docker/setup-buildx-action` creates automatically in CI—runs BuildKit inside a dedicated container so it can export full OCI Image Indexes, provenance attestations, and remote layer caches across runs. Notice also that even when the builder stage uses `--platform=$BUILDPLATFORM`, the final `FROM alpine:3.21` runtime stage still resolves once per target architecture so each output image bundles the matching native libc and runtime binaries.

## Avoiding QEMU emulation overhead by stack

Buildx relies on QEMU user-mode emulation whenever it executes a `RUN` command for a foreign CPU architecture. Emulating lightweight shell commands is barely noticeable, but running a JVM Gradle build or a Rust compiler under QEMU slows compilation dramatically and can trigger CI timeouts. Match your cross-build strategy to your runtime:

| Stack | Recommended approach | Why it stays fast |
| :--- | :--- | :--- |
| **Java / Kotlin (Spring Boot)** | `FROM --platform=$BUILDPLATFORM eclipse-temurin:21-jdk AS builder` | JVM bytecode is architecture-independent; build the JAR once natively and copy it into per-arch JRE stages |
| **Go** | `FROM --platform=$BUILDPLATFORM golang:1.24 AS builder` + `GOOS=$TARGETOS GOARCH=$TARGETARCH go build` | Uses Go's built-in cross-compiler with zero QEMU overhead |
| **C/C++ or native extensions (Python, Node)** | Build per arch on native CI runners (`ubuntu-latest` + `ubuntu-24.04-arm`), then merge via `docker buildx imagetools create` | Eliminates emulation for native compilation completely |

For a Spring Boot service, adding `--platform=$BUILDPLATFORM` to the JDK builder stage is usually all it takes. Gradle compiles the JAR once at native host speed, and BuildKit copies that exact JAR into both the `linux/amd64` and `linux/arm64` JRE runtime images without ever invoking QEMU for Java compilation.

### QEMU emulation vs. remote native builders (and when to skip multi-arch)

When designing a CI pipeline, weigh three build topologies against your team's stack:

| Build topology | Setup complexity | Build speed | Best fit |
| :--- | :---: | :---: | :--- |
| **Single runner + QEMU** | Low | Slow on heavy compiles | Minimal images with simple file copies or shell steps |
| **`$BUILDPLATFORM` cross-compilation** | Low | Fast (native compile) | Java/Kotlin, Go, and static frontend bundles |
| **Native runner matrix / remote Buildx nodes** | Medium to high | Fastest (native on all arches) | C/C++, Rust, or Python/Node images with native C extensions |

You should also know **when not to use QEMU or multi-arch builds at all**. First, if every local dev environment, CI runner, and production server runs a single architecture (`linux/amd64`) and you have no plans to adopt ARM servers like AWS Graviton, publishing multi-arch images only doubles build minutes and registry storage for no gain. Second, avoid running C/C++, Rust, or heavy native-addon builds through QEMU emulation—the CPU and memory overhead causes flaky builds and long queues. Use native CI runners (`ubuntu-24.04-arm` paired with `ubuntu-latest`) or remote Buildx builder nodes and combine the pushed digests with `docker buildx imagetools create`.

## Multi-arch GitHub Actions workflow

In GitHub Actions, `docker/setup-qemu-action`, `docker/setup-buildx-action`, and `docker/build-push-action` wire up multi-platform builds and GitHub Actions layer caching (`type=gha`) in a few lines:

```yaml
# .github/workflows/multi-arch.yml (excerpt)
- name: Set up QEMU
  uses: docker/setup-qemu-action@v3

- name: Set up Docker Buildx
  uses: docker/setup-buildx-action@v3

- name: Build and push multi-arch image
  uses: docker/build-push-action@v6
  with:
    context: .
    platforms: linux/amd64,linux/arm64
    push: true
    tags: ghcr.io/my-org/order-service:${{ github.sha }}
    cache-from: type=gha
    cache-to: type=gha,mode=max
```

Even with `setup-qemu-action` registered as a fallback for any target-stage `RUN` step (such as `apk add`), pinning your heavy builder stage to `--platform=$BUILDPLATFORM` ensures the main compilation stays native on the runner. Setting `mode=max` on `cache-to` caches intermediate builder stages as well as final runtime layers, which keeps repeat CI runs fast.

## Production checklist

Before wiring multi-arch builds into your deployment pipeline, verify these four items:

- [ ] **Verify base image platform support first**: Run `docker buildx imagetools inspect eclipse-temurin:21-jre-alpine` to confirm both `linux/amd64` and `linux/arm64` manifests exist before adding them to `platforms`.
- [ ] **Pin `$BUILDPLATFORM` on architecture-neutral builders**: Always mark Java, Kotlin, Go, and static frontend builder stages with `FROM --platform=$BUILDPLATFORM` so compilation never runs under QEMU.
- [ ] **Inspect the published OCI Image Index**: After pushing, run `docker buildx imagetools inspect <image>:<tag>` to confirm digests for every target platform appear under the tag.
- [ ] **Move native-extension builds off QEMU**: For C/C++, Rust, or native Python/Node addons, split builds across native CI runners and assemble the final index with `docker buildx imagetools create`.

## References

{% linkpreview "https://docs.docker.com/build/building/multi-platform/" %}
{% linkpreview "https://docs.docker.com/reference/cli/docker/buildx/build/" %}
{% linkpreview "https://docs.docker.com/engine/storage/containerd/" %}
