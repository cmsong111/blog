---
title: "Handling PID 1 and graceful shutdown in Docker containers"
description: "Measure why docker stop hangs 10s before SIGKILL (Exit 137), and fix it with exec form, tini (--init), and Spring Boot graceful shutdown."
date: 2026-06-06 12:00:00 +0900
tags: [docker, linux, troubleshooting]
alt_url: /posts/docker-pid1-graceful-shutdown-tini/
mermaid: true
---

> When `docker stop` stalls for 10 seconds and finishes with `ExitCode=137`, your application never received `SIGTERM` and was terminated forcefully with `SIGKILL`. Comparing an `entrypoint.sh` wrapper, exec form, and `--init` (`tini`) locally shows how PID 1 signal rules control shutdown latency and exit codes.

> All measurements below were verified on Docker Engine `29.9.3` (`linux/arm64`) with `eclipse-temurin:21-jre-alpine` (`OpenJDK 21.0.12.1`).
{: .prompt-info }

## How docker stop triggers a 10-second SIGKILL

`docker stop` terminates a container in two distinct steps. First, Docker Engine sends `SIGTERM` (signal 15) to PID 1 inside the container and starts a grace timer—10 seconds by default, configurable with `-t`. If PID 1 exits cleanly before the timer expires, Docker marks the stop complete immediately. If PID 1 is still alive when the timer runs out, Docker sends `SIGKILL` (signal 9), which the kernel enforces unconditionally, killing the container with exit code `128 + 9 = 137`.

```mermaid
sequenceDiagram
    autonumber
    participant Docker as Docker Engine
    participant PID1 as PID 1 (sh / java / tini)
    participant App as Java App (child)

    Docker->>PID1: Send SIGTERM (15)
    alt Shell script as PID 1 (missing exec)
        Note over PID1: No signal handler → ignores SIGTERM
        Note over Docker: Waits 10s stop timeout
        Docker->>PID1: Send SIGKILL (9) → Exit 137
    else Exec form or tini (--init)
        PID1->>App: Forward SIGTERM (or handle directly)
        App->>App: Drain in-flight requests & close pools
        App-->>Docker: Clean exit (Exit 143 / 0)
    end
```

When a rolling deployment or container restart ends in `SIGKILL`, the impact goes far beyond a 10-second delay in your terminal:

- **Dropped in-flight HTTP requests (502)**: Multi-second API requests—payment confirmations, file uploads, or report exports—lose their upstream socket mid-response, causing reverse proxies to return `502 Bad Gateway` to clients.
- **Aborted transactions and duplicate message processing**: Database connections drop without committing or rolling back cleanly. Kafka consumers die before committing offsets for already-processed batches, triggering duplicate consumption after the replacement container boots.
- **Slow rolling restarts and rollbacks**: Every service container in a multi-service Compose stack wastes 10 seconds waiting for timeout before Docker moves on, stretching routine deployments and emergency rollbacks.

## Linux PID 1 signal rules and the shell-wrapper trap

Inside a container's isolated PID namespace, the Linux kernel treats PID 1 differently from every other process in two ways:

1. **Default signal actions don't apply**: A regular process terminates on an unhandled `SIGTERM` or `SIGINT`. PID 1 ignores any signal for which it hasn't explicitly registered a signal handler—a safeguard designed for host init systems like `systemd`.
2. **Orphaned process reaping (zombie cleanup)**: Whenever a parent process dies before its children, the kernel reparents those orphaned children to PID 1. If PID 1 never calls `wait()` to collect their exit statuses, zombie entries (`<defunct>`) pile up in the process table until the container hits its PID limit.

The most common container shutdown bug happens when `/bin/sh` occupies PID 1 and spawns your actual runtime (`java`, `node`, `python`) as a child process. Two everyday Dockerfile patterns cause this:

- Writing a shell-form instruction (`CMD java -jar app.jar`), which Docker wraps internally as `/bin/sh -c "java -jar app.jar"`.
- Calling `java -jar app.jar` from a startup wrapper script (`entrypoint.sh`) without `exec`, leaving `entrypoint.sh` at PID 1 while `java` runs as a child such as PID 7.

Because `/bin/sh` doesn't forward `SIGTERM` to child processes and ignores unhandled `SIGTERM` as PID 1, your JVM never learns that Docker asked it to shut down.

> A subtle detail observed during testing: Alpine's BusyBox `ash` applies a tail-call `exec` optimization on simple single-command shell forms like `CMD java GracefulApp`, accidentally placing `java` at PID 1. The moment you add an `entrypoint.sh` script, trailing commands, or switch to Debian/Ubuntu `dash` or `bash`, `/bin/sh` stays at PID 1 and blocks `SIGTERM`. Never rely on shell-specific optimizations; always use exec form or explicit `exec`.
{: .prompt-warning }

## Measuring shell wrapper vs. exec form vs. --init (tini)

To measure the exact difference in shutdown latency and exit codes, I wrote a minimal Java 21 program (`GracefulApp`) that prints its PID on startup and registers a JVM shutdown hook simulating a 1-second request drain when `SIGTERM` arrives:

```java
// GracefulApp.java
public class GracefulApp {
    public static void main(String[] args) throws Exception {
        Runtime.getRuntime().addShutdownHook(new Thread(() -> {
            System.out.println("[SHUTDOWN] SIGTERM received! Draining in-flight requests (1s)...");
            try { Thread.sleep(1000); } catch (InterruptedException ignored) {}
            System.out.println("[SHUTDOWN] Graceful shutdown complete.");
        }));
        System.out.println("[START] App running. PID=" + ProcessHandle.current().pid());
        Thread.sleep(60000);
    }
}
```

First, I launched `GracefulApp` through an `entrypoint.sh` wrapper that omits `exec`, then ran `docker stop -t 10`:

```sh
#!/bin/sh
# entrypoint.sh (anti-pattern: missing exec)
echo "[ENTRYPOINT] Starting without exec..."
java GracefulApp
echo "[ENTRYPOINT] Done."
```

```text
# 1) entrypoint.sh without exec
PID   PPID  COMMAND
    1     0 entrypoint.sh
    7     1 java
[ENTRYPOINT] Starting without exec...
[START] App running. PID=7
# (ShutdownHook never ran)
Elapsed=10.13s  ExitCode=137
```

`entrypoint.sh` stayed at PID 1 while `java` ran as PID 7. When `SIGTERM` hit PID 1, the shell ignored it completely, the JVM shutdown hook never executed, and Docker waited the full **10.13 seconds** before killing the container with `ExitCode=137`.

Next, I ran the same program using Dockerfile exec form (`CMD ["java", "GracefulApp"]`) and again with `docker run --init` (which injects Docker's built-in `tini` binary as `docker-init` at PID 1):

```text
# 2) Exec form: CMD ["java", "GracefulApp"]
PID   PPID  COMMAND
    1     0 java
[START] App running. PID=1
[SHUTDOWN] SIGTERM received! Draining in-flight requests (1s)...
[SHUTDOWN] Graceful shutdown complete.
StopElapsed=1.14s  ExitCode=143

# 3) docker run --init (tini)
PID   PPID  COMMAND
    1     0 docker-init
    7     1 java
[START] App running. PID=7
[SHUTDOWN] SIGTERM received! Draining in-flight requests (1s)...
[SHUTDOWN] Graceful shutdown complete.
StopElapsed=1.11s  ExitCode=143
```

Both fixes delivered `SIGTERM` to the JVM immediately, ran the 1-second drain hook to completion, and exited cleanly in **1.1 seconds** with `ExitCode=143` (`128 + 15`, standard JVM exit on `SIGTERM`).

| Launch mode | PID 1 | `SIGTERM` delivery | Measured stop time | Exit code | Reaps zombies |
| :--- | :--- | :---: | :---: | :---: | :---: |
| `entrypoint.sh` (no `exec`) | `entrypoint.sh` | Blocked | `10.13s` | `137` (`SIGKILL`) | No |
| Exec form (`CMD ["java", ...]`) | `java` | Direct | `1.14s` | `143` (`SIGTERM`) | App only |
| `docker run --init` / `tini` | `docker-init` (`tini`) | Forwarded | `1.11s` | `143` (`SIGTERM`) | **Yes** |

## Production patterns with exec form and tini

In production, pick between two clean launch patterns depending on whether your container needs startup scripting:

1. **No startup script required (Exec form + `--init`)**: Declare `ENTRYPOINT` using JSON-array exec form in the Dockerfile, and turn on `--init` (or `init: true` in Docker Compose). Docker's bundled `docker-init` (`tini`) runs as PID 1, forwards signals straight to your application, and reaps orphaned child processes automatically.
2. **Startup script required (explicit `exec` on the last line)**: If you need to expand environment variables or prepare files before starting the JVM, end `entrypoint.sh` with `exec`. The `exec` built-in replaces the shell process in place with `java` instead of spawning a child, so `java` inherits the shell's PID and receives `SIGTERM` directly.

```sh
#!/bin/sh
# entrypoint.sh (recommended)
set -e
exec java ${JAVA_OPTS} -jar /app/app.jar "$@"
```

```yaml
# compose.yaml
services:
  api:
    image: my-org/order-service:latest
    init: true
    stop_grace_period: 35s
```

Because Docker Compose defaults `stop_grace_period` to 10 seconds, always set it at least 5–10 seconds higher than your application's shutdown drain timeout. Otherwise, Docker will still send `SIGKILL` while Spring Boot is halfway through draining active requests.

You should also recognize **when not to bundle `tini` or rely on `--init`**. First, if you run a single static binary (Go or Rust) or a pure JVM service on a minimal `distroless` base image that never forks helper subprocesses, exec form alone already handles `SIGTERM` cleanly—adding a separate `tini` binary inside the image only adds unnecessary surface area. Second, Docker's `--init` flag doesn't carry over to Kubernetes manifests. If a containerized service spawns short-lived child processes (such as FFmpeg, PDF renderers, or headless browsers) and runs on Kubernetes, either enable `shareProcessNamespace: true` in the Pod spec or bake `tini` explicitly into the image with `ENTRYPOINT ["/sbin/tini", "--"]` so behavior stays identical across runtimes.

## Aligning Spring Boot graceful shutdown and checklist

Once `SIGTERM` reaches the JVM reliably, configure Spring Boot so the embedded web server stops accepting new connections while giving in-flight requests time to finish before closing datasource pools and beans:

```yaml
# application.yml (Spring Boot 3.x / 4.x)
server:
  shutdown: graceful

spring:
  lifecycle:
    timeout-per-shutdown-phase: 30s
```

Spring Boot 3.4 switched `server.shutdown` to `graceful` by default, yet declaring `timeout-per-shutdown-phase` explicitly keeps your application drain window visible and synchronized with container orchestration timeouts. Also watch out for the race between `SIGTERM` delivery and upstream reverse-proxy deregistration: if a load balancer routes a new request just after the server stops accepting traffic, callers briefly see 502 errors. On Kubernetes, pair `SIGTERM` with a short `preStop` hook—see [Configuring Kubernetes probes, resource limits, and preStop graceful shutdown](/en/posts/kubernetes-probes-resource-limits-prestop-shutdown/) for the full Pod termination sequence.

Before shipping a containerized service to production, run through these four shutdown checks:

- [ ] Does the Dockerfile use JSON-array exec form (`ENTRYPOINT [...]`) or end `entrypoint.sh` with `exec` so `/bin/sh` never blocks `SIGTERM` at PID 1?
- [ ] For containers that spawn child subprocesses, is `init: true` (`docker run --init`) or an explicit `tini` entrypoint configured to reap zombies?
- [ ] Are timeout budgets strictly nested (`spring.lifecycle.timeout-per-shutdown-phase: 30s` < Compose `stop_grace_period: 35s`) so Docker never interrupts an active drain with `SIGKILL`?
- [ ] Do monitoring alerts and batch scripts distinguish normal JVM `SIGTERM` exits (`ExitCode=143`) from forced `SIGKILL` terminations (`ExitCode=137`)?

{% linkpreview "https://docs.docker.com/reference/cli/docker/container/stop/" %}
{% linkpreview "https://docs.docker.com/reference/compose-file/services/#init" %}
{% linkpreview "https://docs.spring.io/spring-boot/reference/web/graceful-shutdown.html" %}
