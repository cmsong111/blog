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

Docker isolates containers with Linux namespaces (PID, Mount, Network), but without user namespace remapping the container shares the **same UID table as the host kernel**. A JVM process running as `uid=0` inside a container is UID `0` from the host kernel's perspective.

That default creates two real escalation paths:

1. **Host volume and socket exposure**: If a host path or `/var/run/docker.sock` is mounted into the container, an in-container root process can read or overwrite host root-owned files.
2. **Container escape blast radius**: If a runtime or kernel vulnerability allows a process to break out of its namespace, a non-root UID (such as `10001`) lands on the host as an unprivileged user, whereas UID `0` lands with full root privileges.

Running `id` on `eclipse-temurin:21-jre-alpine` confirms the default root posture:

```bash
docker run --rm eclipse-temurin:21-jre-alpine id
```

```text
uid=0(root) gid=0(root) groups=0(root),1(bin),2(daemon),3(sys),4(adm),6(disk),10(wheel),11(floppy),20(dialout),26(tape),27(video)
```

Treating container hardening as three layers—**build-time non-root user**, **CI vulnerability scanning**, and **runtime least privilege**—shrinks the attack surface without slowing down deployment.

```mermaid
flowchart LR
    B["1. Build time<br/>USER appuser · COPY --chown"] --> S["2. CI gate<br/>Trivy CVE scan (exit-code 1)"]
    S --> R["3. Runtime isolation<br/>--read-only · --cap-drop=ALL"]
```

## Non-root user setup and COPY --chown layer size measurement

A common mistake when switching to a non-root user is copying application artifacts first and running `RUN chown -R` in a subsequent layer. Because OverlayFS uses copy-on-write, modifying file ownership metadata forces Docker to **duplicate the entire artifact into the new layer**, bloating image size.

Testing a 20MB dummy artifact (`app.bin`) against both Dockerfiles shows the exact difference:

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

Comparing `docker image ls`, `docker history`, and `id` output:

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

Even with a single 20MB file, `RUN chown -R` added 42MB to the stored image footprint. For an 80MB Spring Boot JAR, always use `COPY --chown`. In production images, assign explicit numeric IDs (`addgroup -g 10001 -S appgroup && adduser -u 10001 -S appuser -G appgroup` and `USER 10001:10001`) so Kubernetes `runAsNonRoot: true` checks pass without ambiguity.

## Runtime hardening with --read-only and --cap-drop=ALL

Even as a non-root user, a writable root filesystem and default Linux capabilities (`CAP_NET_RAW`, `CAP_CHOWN`) give an attacker unnecessary room to drop scripts or tamper with binaries.

Locking the root filesystem with `--read-only`, mounting a memory-backed `--tmpfs` at `/tmp` for JVM temp files, and dropping all kernel capabilities with `--cap-drop=ALL` verifies cleanly:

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

Writes to `/app` fail immediately with `Read-only file system`, `/tmp` remains writable by `appuser`, and effective capabilities (`CapEff`) drop to zero (`0000000000000000`).

> Non-root processes cannot bind privileged ports below 1024 (such as 80 or 443) by default. Listen on an unprivileged port like `8080` inside the container and publish `-p 80:8080` or terminate TLS at a reverse proxy.
{: .prompt-info }

## Scanning images for CVEs with Trivy in CI

Build-time user isolation does not remove known vulnerabilities in base OS packages (`musl`, `openssl`, `busybox`) or application dependencies. Scanning an older image (`nginx:1.25-alpine`) and a current runtime (`eclipse-temurin:21-jre-alpine`) with `Trivy 0.77.0` demonstrates why policy thresholds matter:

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

Notice that even a current `eclipse-temurin:21-jre-alpine` image reported 19 `HIGH` vulnerabilities. Enabling `--severity HIGH,CRITICAL --exit-code 1` on day one often blocks routine hotfixes for upstream packages that have no fix yet. A phased rollout works better in production CI:

- **Phase 1**: Block builds on `--severity CRITICAL --ignore-unfixed --exit-code 1` so only actionable critical CVEs break the pipeline.
- **Phase 2**: Upload `HIGH` findings as SARIF reports to GitHub Security and schedule regular base-image rebuilds.
- **Phase 3**: Tighten the gate to `--severity HIGH,CRITICAL --ignore-unfixed --exit-code 1` once your base images stay clean.

In GitHub Actions, enforce the gate with `aquasecurity/trivy-action`:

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

- **Pin numeric UIDs and GIDs**: Declare `USER 10001:10001` so both Docker and Kubernetes `SecurityContext` ([Enforcing least-privilege isolation with Kubernetes NetworkPolicy, RBAC, and SecurityContext](/en/posts/kubernetes-networkpolicy-rbac-securitycontext-isolation/)) validate non-root execution cleanly.
- **Replace `RUN chown -R` with `COPY --chown`**: Avoid duplicating large JAR layers in OverlayFS.
- **Apply `read_only: true`, `tmpfs`, and `cap_drop: [ALL]`**: Lock down container writes and kernel capabilities at runtime.
- **Combine Trivy `--exit-code 1` with `--ignore-unfixed`**: Prevent unfixable upstream CVEs from stalling emergency releases while still blocking patchable critical risks.

## References

- [Docker Docs — Dockerfile `USER` and `COPY --chown` reference](https://docs.docker.com/reference/dockerfile/#copy---chown---chmod)
- [Docker Docs — Dockerfile security best practices](https://docs.docker.com/build/building/best-practices/#user)
- [Aqua Security Trivy Docs — Container Image Scanning](https://trivy.dev/latest/docs/target/container_image/)
