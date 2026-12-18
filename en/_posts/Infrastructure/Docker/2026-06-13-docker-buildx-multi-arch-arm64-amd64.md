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

Because containers share the host Linux kernel, compiled binaries inside the image must match the host CPU instruction set. An `arm64` image deployed to an `amd64` host fails at process launch with `exec /bin/sh: exec format error`.

An **OCI Image Index (Manifest List)** solves this by grouping platform-specific manifests under one tag (`my-org/app:1.0`):

```mermaid
flowchart TD
    Tag["my-org/app:1.0<br/>(OCI Image Index / Manifest List)"]
    Tag -->|"linux/amd64"| AMD["AMD64 manifest<br/>(x86_64 Linux / EC2)"]
    Tag -->|"linux/arm64"| ARM["ARM64 manifest<br/>(Apple Silicon / AWS Graviton)"]
```

When a host runs `docker pull my-org/app:1.0`, Docker Engine automatically resolves and downloads only the manifest matching its local architecture.

## Verifying multi-platform builds locally with Buildx

Pinning the builder stage to `FROM --platform=$BUILDPLATFORM` runs compilation natively on the host CPU while reading `TARGETOS` and `TARGETARCH` for the target runtime stage:

```dockerfile
# Dockerfile (native builder + multi-arch runtime)
FROM --platform=$BUILDPLATFORM alpine:3.21 AS builder
ARG TARGETOS TARGETARCH
RUN mkdir -p /out && printf "built for %s/%s\n" "$TARGETOS" "$TARGETARCH" > /out/arch.txt

FROM alpine:3.21
COPY --from=builder /out/arch.txt /arch.txt
CMD ["cat", "/arch.txt"]
```

With Docker Engine 29's containerd image store enabled, you can `--load` a multi-platform Manifest List straight into the local image store without pushing to a remote registry first:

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

Both `--platform linux/arm64` and `--platform linux/amd64` resolved from the same local tag `w2-13-multi:test`. For how Engine 29 stores OCI indexes and attestations locally, see [Inspecting Docker Engine 29 containerd image store, OCI layers, and SBOMs](/en/posts/docker-engine-29-containerd-image-store-oci-sbom/).

> On legacy `overlay2` image stores, `docker buildx build --platform linux/amd64,linux/arm64 --load` fails because the classic store holds only a single architecture per tag. Use a `docker-container` builder driver and push directly with `--push` instead.
{: .prompt-warning }

## Avoiding QEMU emulation overhead by stack

Running heavy compilers under QEMU user-mode emulation can slow builds by 5–10x. Choose the cross-build strategy that fits your runtime:

| Stack | Recommended approach | Why it stays fast |
| :--- | :--- | :--- |
| **Java / Kotlin (Spring Boot)** | `FROM --platform=$BUILDPLATFORM eclipse-temurin:21-jdk AS builder` | JVM bytecode is architecture-independent; build the JAR once natively and copy into per-arch JRE stages |
| **Go** | `FROM --platform=$BUILDPLATFORM golang:1.24 AS builder` + `GOOS=$TARGETOS GOARCH=$TARGETARCH go build` | Uses Go's built-in cross-compiler with zero QEMU overhead |
| **C/C++ or native extensions** | Build per arch on native CI runners (`ubuntu-latest` + `ubuntu-24.04-arm`), then merge via `docker buildx imagetools create` | Eliminates emulation for native compilation completely |

## Multi-arch GitHub Actions workflow

In GitHub Actions, pair `setup-qemu-action` and `setup-buildx-action` with `build-push-action`:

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

## Production checklist

- **Verify base image platform support first**: Run `docker buildx imagetools inspect eclipse-temurin:21-jre-alpine` to confirm both `linux/amd64` and `linux/arm64` exist before adding them to `platforms`.
- **Pin `$BUILDPLATFORM` on architecture-neutral builders**: Java, Kotlin, Go, and static frontend builds should never compile under QEMU.
- **Inspect the published index**: Confirm both digests appear under the pushed tag with `docker buildx imagetools inspect <image>:<tag>`.

## References

- [Docker Docs — Multi-platform builds](https://docs.docker.com/build/building/multi-platform/)
- [Docker Docs — `docker buildx build` reference](https://docs.docker.com/reference/cli/docker/buildx/build/)
- [Docker Docs — containerd image store](https://docs.docker.com/engine/storage/containerd/)
