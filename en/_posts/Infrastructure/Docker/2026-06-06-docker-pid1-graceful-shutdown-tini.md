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

`docker stop` shuts down a container in two stages. First, Docker Engine sends `SIGTERM` (signal 15) to PID 1 inside the container and waits up to 10 seconds (configurable via `-t`). If PID 1 is still alive when the timer expires, Docker sends `SIGKILL` (signal 9), terminating the container immediately with exit code `128 + 9 = 137`.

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

A `SIGKILL` exit cuts active HTTP requests in half and turns routine deployments into user-facing errors:

- **Dropped in-flight requests (502)**: Long-running API calls such as payment confirmations or report exports lose their upstream connection mid-flight.
- **Uncommitted transactions and duplicate work**: Database pools close abruptly without draining, and Kafka consumers exit before committing processed offsets, triggering duplicate consumption after restart.
- **Slow rolling restarts**: Every container in a multi-service stack wastes 10 seconds waiting for timeout before Docker moves on.

## Linux PID 1 signal rules and the shell-wrapper trap

The Linux kernel treats PID 1 inside a PID namespace differently from normal processes in two ways:

1. **Default signal handlers are suppressed**: Regular processes terminate on an unhandled `SIGTERM`, but PID 1 ignores `SIGTERM` and `SIGINT` unless it explicitly installs a handler.
2. **Zombie reaping**: Orphaned child processes get reparented to PID 1. If PID 1 never calls `wait()`, zombie entries (`<defunct>`) accumulate in the process table.

The most common failure mode in containers happens when `/bin/sh` sits at PID 1 and spawns your runtime (`java`, `node`, `python`) as a child process—either via Dockerfile shell form or an `entrypoint.sh` script that omits `exec`.

> A subtle detail observed during testing: Alpine's BusyBox `ash` applies a tail-call `exec` optimization on simple single-command shell forms like `CMD java GracefulApp`, accidentally placing `java` at PID 1. The moment you add an `entrypoint.sh` script, trailing commands, or switch to Debian/Ubuntu `dash`/`bash`, `/bin/sh` stays at PID 1 and blocks `SIGTERM`. Never rely on shell-specific optimizations; always use exec form or explicit `exec`.
{: .prompt-warning }

## Measuring shell wrapper vs. exec form vs. --init (tini)

Using a minimal Java 21 program (`GracefulApp`) whose shutdown hook simulates a 1-second request drain, I compared three launch modes with `docker stop`:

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

First, running `GracefulApp` from an `entrypoint.sh` script without `exec`:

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

`entrypoint.sh` held PID 1, ignored `SIGTERM`, and waited the full **10.13 seconds** until Docker killed it with `ExitCode=137`.

Switching to exec form (`CMD ["java", "GracefulApp"]`) or adding `--init` (`docker-init` / `tini`) changed the outcome immediately:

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

| Launch mode | PID 1 | `SIGTERM` delivery | Measured stop time | Exit code | Reaps zombies |
| :--- | :--- | :---: | :---: | :---: | :---: |
| `entrypoint.sh` (no `exec`) | `entrypoint.sh` | Blocked | `10.13s` | `137` (`SIGKILL`) | No |
| Exec form (`CMD ["java", ...]`) | `java` | Direct | `1.14s` | `143` (`SIGTERM`) | App only |
| `docker run --init` / `tini` | `docker-init` (`tini`) | Forwarded | `1.11s` | `143` (`SIGTERM`) | **Yes** |

## Production patterns with exec form and tini

Choose between two clean patterns depending on whether your container needs startup logic:

1. **No wrapper script**: Use JSON-array `ENTRYPOINT` in the Dockerfile and enable `init: true` in Compose (or `--init` on CLI). Docker's built-in `tini` takes PID 1, forwards signals cleanly, and reaps orphaned children.
2. **Wrapper script needed**: End `entrypoint.sh` with `exec` so the JVM replaces the shell process in place instead of spawning as a child.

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

Always set `stop_grace_period` higher than your application's shutdown drain window so Docker does not cut off graceful termination early.

## Aligning Spring Boot graceful shutdown and checklist

Once `SIGTERM` reaches the JVM reliably, configure Spring Boot to stop accepting new requests and drain in-flight work before exiting:

```yaml
# application.yml (Spring Boot 3.x / 4.x)
server:
  shutdown: graceful

spring:
  lifecycle:
    timeout-per-shutdown-phase: 30s
```

Spring Boot 3.4 switched `server.shutdown` to `graceful` by default, but declaring `timeout-per-shutdown-phase` explicitly keeps your application and container budgets aligned.

- **Keep timeout budgets nested**: Set `spring.lifecycle.timeout-per-shutdown-phase` (e.g., `30s`) strictly lower than Compose's `stop_grace_period` (e.g., `35s`).
- **Treat `ExitCode=143` as normal for JVM `SIGTERM`**: OpenJDK exits with `128 + 15 = 143` on a clean `SIGTERM` shutdown. Do not confuse `143` with `137` (`SIGKILL`).
- **Drain upstream proxies before stopping**: On Kubernetes, pair `SIGTERM` with a short `preStop` sleep so endpoints detach before the server closes—see [Configuring Kubernetes probes, resource limits, and preStop graceful shutdown](/en/posts/kubernetes-probes-resource-limits-prestop-shutdown/).

## References

- [Docker Docs — `docker container stop` reference](https://docs.docker.com/reference/cli/docker/container/stop/)
- [Docker Docs — Compose `init` specification](https://docs.docker.com/reference/compose-file/services/#init)
- [Spring Boot Reference — Graceful Shutdown](https://docs.spring.io/spring-boot/reference/web/graceful-shutdown.html)
