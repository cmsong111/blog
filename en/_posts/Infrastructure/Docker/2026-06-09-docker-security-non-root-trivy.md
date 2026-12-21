---
title: "Hardening Docker images with non-root users and Trivy scans"
description: "Run Docker containers as non-root without duplicating layers, harden runtime with read-only and cap-drop, and gate CI builds with Trivy."
date: 2026-06-09 12:00:00 +0900
tags: [docker, security, ci-cd, github-actions]
alt_url: /posts/docker-security-non-root-trivy/
mermaid: true
---

> If you omit `USER` in a Dockerfile, your container process runs as UID `0` (`root`) on the host Linux kernel as well. Here is how switching to a non-root user with `COPY --chown`, enforcing `--read-only` and `--cap-drop=ALL`, and gating CI images with `trivy` behave when measured locally.

> All commands and outputs below were verified on Docker Engine `29.9.3` (`linux/arm64`), `eclipse-temurin:21-jre-alpine`, `nginx:1.25-alpine`, and `Trivy 0.77.0` (Vulnerability DB `2026-12-08`).
{: .prompt-info }

## Why running as root inside a container is still dangerous

Docker isolates containers with Linux namespaces (PID, Mount, Network), yet under the default configuration (without user namespace remapping) a container shares the **exact same UID space as the host kernel**. A JVM process running as `uid=0(root)` inside a container is UID `0` from the host kernel's point of view.

Leaving containers at UID `0` opens two direct escalation paths when something goes wrong:

1. **Host volume and Docker socket exposure**: If a host directory or `/var/run/docker.sock` is mounted into the container, an in-container root process can read, modify, or overwrite host root-owned files with no additional privileges required.
2. **Container escape blast radius**: If a runtime or kernel vulnerability allows a process to break out of its namespace, a non-root UID (such as `10001`) lands on the host as an unprivileged account. UID `0` lands on the host with full root control.

Running `id` on the official `eclipse-temurin:21-jre-alpine` image confirms that it starts as root out of the box:

```bash
docker run --rm eclipse-temurin:21-jre-alpine id
```

```text
uid=0(root) gid=0(root) groups=0(root),1(bin),2(daemon),3(sys),4(adm),6(disk),10(wheel),11(floppy),20(dialout),26(tape),27(video)
```

Because container namespaces are only one layer of defense, effective hardening combines three controls: **build-time non-root `USER`**, **pre-deploy CI CVE scanning with Trivy**, and **runtime least privilege (`--read-only`, `--cap-drop=ALL`)**.

```mermaid
flowchart TD
    A["1. Build time<br/>USER 10001:10001 · COPY --chown"] --> B["2. CI security gate<br/>Trivy CVE scan (--exit-code 1)"]
    B -->|"Passes severity policy"| C["3. Runtime least privilege<br/>--read-only · --cap-drop=ALL"]
    B -->|"Fixable CRITICAL found"| D["Fail build & update base image"]
```

## Comparing isolation levels: root vs. non-root vs. distroless and rootless

You don't need to jump straight to the most restrictive setup for every service on day one. Comparing attack surface reduction against debugging and operational overhead helps you pick the right baseline for each workload.

| Dimension | Default `root` container | Slim base + non-root (`USER 10001`) | Distroless / Rootless Docker |
| :--- | :--- | :--- | :--- |
| **Container process UID** | `0` (`root`) | Fixed non-root UID (e.g., `10001`) | Non-root UID + no shell/pkg manager (Distroless) or unprivileged daemon (Rootless) |
| **Host escape blast radius** | Direct host root access | Limited to unprivileged host UID | Minimal (missing shell blocks post-exploitation tooling) |
| **Interactive debugging** | `docker exec sh` works | `docker exec sh` works | Harder (requires ephemeral debug containers like `kubectl debug`) |
| **Adoption effort** | Default | **Low** (a few Dockerfile lines) | Medium (requires host, port, and debugging workflow changes) |
| **Best fit** | Throwaway local tests only | Most production Spring Boot and backend APIs | Internet-facing auth/payment services and multi-tenant clusters |

Knowing **when not to force distroless or `--read-only` prematurely** saves hours of incident response pain. First, a distroless image strips out `/bin/sh`, `curl`, and standard OS tools—if your team doesn't yet have `kubectl debug` workflows or solid external metrics and tracing in place, start with Alpine or Debian slim plus a fixed numeric `USER` and `--cap-drop=ALL` before removing the shell. Second, turning on `--read-only` without first mapping every path the runtime writes to (`/tmp`, log buffers, upload caches) into `--tmpfs` or dedicated volumes causes immediate startup crashes; audit write paths in staging before enforcing it in production.

## Non-root user setup and COPY --chown layer size measurement

A classic mistake when switching a Dockerfile to a non-root user is running `COPY` first and then fixing file ownership in a separate `RUN chown -R` instruction. Because Docker's OverlayFS uses copy-on-write, modifying file metadata in a subsequent layer forces Docker to **copy the entire artifact into the new layer**, doubling its footprint inside the image.

To measure the exact impact, I built two Dockerfiles containing a 20MB dummy artifact (`app.bin`) and compared their image sizes and layer histories:

```dockerfile
# Dockerfile.bad-chown (anti-pattern: COPY followed by RUN chown -R)
FROM eclipse-temurin:21-jre-alpine
RUN addgroup -S appgroup && adduser -S appuser -G appgroup
WORKDIR /app
COPY app.bin /app/app.bin
RUN chown -R appuser:appgroup /app
USER appuser
CMD ["id"]
```

```dockerfile
# Dockerfile.good-chown (recommended: single layer via COPY --chown)
FROM eclipse-temurin:21-jre-alpine
RUN addgroup -S appgroup && adduser -S appuser -G appgroup
WORKDIR /app
COPY --chown=appuser:appgroup app.bin /app/app.bin
USER appuser
CMD ["id"]
```

Inspecting the built images with `docker image ls`, `docker history`, and `docker run`:

```bash
docker image ls --format '{{.Repository}}:{{.Tag}} -> {{.Size}}' | grep -E 'w1-5-(bad|good)'
docker history --format '{{.Size}}\t{{.CreatedBy}}' w1-5-bad | head -n 5
docker history --format '{{.Size}}\t{{.CreatedBy}}' w1-5-good | head -n 5
docker run --rm w1-5-good id
```

```text
w1-5-good:latest -> 337MB
w1-5-bad:latest  -> 379MB

# w1-5-bad (RUN chown -R duplicates the 21MB layer)
0B      USER appuser
21MB    RUN /bin/sh -c chown -R appuser:appgroup /app
21MB    COPY app.bin /app/app.bin

# w1-5-good (COPY --chown writes the 21MB layer once)
0B      USER appuser
21MB    COPY --chown=appuser:appgroup app.bin /app/app.bin

# Verified non-root execution
uid=100(appuser) gid=101(appgroup) groups=101(appgroup)
```

Even for a single 20MB file, `RUN chown -R` inflated the stored image by 42MB (`379MB` vs. `337MB`, reflecting containerd's compressed and uncompressed layer storage). On an 80MB Spring Boot fat JAR, the waste is much larger—always pass `--chown` directly to `COPY`.

In production Dockerfiles, pin **explicit numeric UIDs and GIDs** (`addgroup -g 10001 -S appgroup && adduser -u 10001 -S appuser -G appgroup` followed by `USER 10001:10001`). Kubernetes `runAsNonRoot: true` checks reject string usernames like `USER appuser` when it can't verify the numeric UID from the image metadata, whereas `USER 10001:10001` passes without extra overrides.

## Runtime hardening with --read-only and --cap-drop=ALL

Running as a non-root user still leaves unnecessary attack surface if the container's root filesystem stays writable and default Linux capabilities (`CAP_NET_RAW`, `CAP_CHOWN`, and others) remain enabled.

Locking the root filesystem with `--read-only`, mounting a memory-backed `--tmpfs` at `/tmp` for JVM temporary files, and stripping every kernel capability with `--cap-drop=ALL` verifies cleanly:

```bash
docker run --rm \
  --read-only \
  --tmpfs /tmp:rw,noexec,nosuid \
  --cap-drop=ALL \
  w1-5-good sh -c '
    touch /app/test 2>&1 || true
    touch /tmp/test && ls -l /tmp/test
    grep CapEff /proc/self/status
  '
```

```text
touch: cannot touch '/app/test': Read-only file system
-rw-r--r-- 1 appuser appgroup 0 Dec 18 08:20 /tmp/test
CapEff: 0000000000000000
```

Writes to `/app` fail immediately with `Read-only file system`, `/tmp` accepts temporary files owned by `appuser`, and the process's effective capability mask (`CapEff`) drops to all zeros (`0000000000000000`).

> **Watch out for privileged ports (< 1024) and `noexec` on `/tmp`.**
> Non-root containers with `--cap-drop=ALL` can't bind privileged ports below 1024 (such as `80` or `443`). Configure your app to listen on an unprivileged port like `8080` and terminate external `80`/`443` traffic via host port mapping (`-p 80:8080`) or a reverse proxy (Nginx, Envoy). Also test `--tmpfs /tmp:rw,noexec,nosuid` carefully with JVM workloads: native libraries (such as Netty native transport or RocksDB) that extract `.so` binaries into `/tmp` and execute them will fail if `noexec` is set on `/tmp`.
{: .prompt-warning }

## Scanning images for CVEs with Trivy in CI

Build-time user isolation doesn't patch known CVEs inside base OS packages (`musl`, `openssl`, `busybox`) or application JAR dependencies. Scanning both an older base image (`nginx:1.25-alpine`) and a current runtime (`eclipse-temurin:21-jre-alpine`) with `Trivy 0.77.0` highlights why CI gate thresholds need a phased rollout:

```bash
# 1) Older base image (fail on HIGH or CRITICAL)
trivy image --quiet --severity HIGH,CRITICAL --exit-code 1 nginx:1.25-alpine
echo "exit_code=$?"

# 2) Current runtime image (fail on HIGH or CRITICAL)
trivy image --quiet --severity HIGH,CRITICAL --exit-code 1 eclipse-temurin:21-jre-alpine
echo "exit_code=$?"

# 3) Practical initial CI gate (fail only on fixed CRITICAL CVEs)
trivy image --quiet --severity CRITICAL --ignore-unfixed --exit-code 1 eclipse-temurin:21-jre-alpine
echo "exit_code=$?"
```

```text
# nginx:1.25-alpine (HIGH, CRITICAL)
Total: 20 (HIGH: 17, CRITICAL: 3)
exit_code=1

# eclipse-temurin:21-jre-alpine (HIGH, CRITICAL)
Total: 19 (HIGH: 19, CRITICAL: 0)
exit_code=1

# eclipse-temurin:21-jre-alpine (CRITICAL, --ignore-unfixed)
Total: 0
exit_code=0
```

Even a current official `eclipse-temurin:21-jre-alpine` image reported 19 `HIGH` vulnerabilities. Turning on `--severity HIGH,CRITICAL --exit-code 1` on day one will break routine hotfixes over upstream vulnerabilities that don't have a patch yet. A three-phase rollout keeps pipelines moving while tightening security steadily:

- **Phase 1**: Fail builds only on `--severity CRITICAL --ignore-unfixed --exit-code 1` so actionable critical vulnerabilities never reach production.
- **Phase 2**: Upload `HIGH` findings as SARIF reports to GitHub Security and schedule weekly base-image and dependency rebuilds.
- **Phase 3**: Raise the blocking gate to `--severity HIGH,CRITICAL --ignore-unfixed --exit-code 1` once your base images stay consistently clean.

In GitHub Actions, enforce the Phase 1 gate using `aquasecurity/trivy-action`:

```yaml
# .github/workflows/ci-security.yml (excerpt)
- name: Scan Docker image for fixed CRITICAL vulnerabilities
  uses: aquasecurity/trivy-action@0.28.0
  with:
    image-ref: 'my-org/order-service:${{ github.sha }}'
    format: 'table'
    exit-code: '1'
    ignore-unfixed: true
    severity: 'CRITICAL'
```

## Production hardening checklist

Non-root image design and runtime least privilege carry straight into Kubernetes `SecurityContext` policies—see [Enforcing least-privilege isolation with Kubernetes NetworkPolicy, RBAC, and SecurityContext](/en/posts/kubernetes-networkpolicy-rbac-securitycontext-isolation/) for the cluster-side controls.

Before shipping hardened container images to production, check these four items:

- [ ] Does your Dockerfile declare a pinned numeric `USER 10001:10001` so both Docker and Kubernetes `runAsNonRoot: true` validate cleanly?
- [ ] Did you replace `RUN chown -R` with `COPY --chown=10001:10001` to avoid duplicating large JAR layers in OverlayFS?
- [ ] Are `read_only: true`, required `/tmp` `tmpfs` mounts, and `cap_drop: [ALL]` configured and verified against a real startup test?
- [ ] Is Trivy wired into CI with `--ignore-unfixed --exit-code 1` so patchable critical CVEs fail the build without blocking urgent hotfixes on unfixed upstream advisories?

{% linkpreview "https://docs.docker.com/reference/dockerfile/#copy---chown---chmod" %}
{% linkpreview "https://docs.docker.com/build/building/best-practices/#user" %}
{% linkpreview "https://trivy.dev/latest/docs/target/container_image/" %}
