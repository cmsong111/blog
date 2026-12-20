---
title: "Linux signals (SIGTERM, SIGKILL) and PID 1 graceful shutdown"
description: "How Linux delivers SIGTERM, SIGKILL, and SIGHUP, exit codes 143 and 137, why PID 1 drops default signals, and exec shutdown setup."
date: 2024-02-12 12:00:00 +0900
tags: [linux, architecture, troubleshooting, backend]
alt_url: /posts/linux-signals-sigterm-sigkill-pid1-shutdown/
mermaid: true
---

> When a service ignores `SIGTERM` during a deploy, hangs for 10 seconds, and dies with `Exit Code 137`, the cause usually lies in Linux signal delivery and PID 1 rules. This post covers key signals, the `128 + N` exit code convention, why PID 1 ignores default signal actions, and how `exec` fixes graceful shutdown.

> Based on Linux Kernel 6.x (`man 7 signal`, `man 2 kill`, and POSIX signal behavior).
{: .prompt-info }

## 1. Core Linux signals and default actions

Signals are asynchronous software notifications delivered by the kernel or another process via the `kill()` syscall. They let operators, init systems, and container orchestrators tell a running process to shut down gracefully, reload its configuration, dump diagnostic state, or stop immediately.

| Signal | Number | Default action | Catchable / ignorable | Typical use |
| :--- | :--- | :--- | :--- | :--- |
| **`SIGHUP`** | `1` | Terminate | Yes | Terminal hangup; reload config in NGINX/daemons |
| **`SIGINT`** | `2` | Terminate | Yes | `Ctrl+C` interactive interrupt |
| **`SIGQUIT`** | `3` | Terminate + core dump | Yes | `Ctrl+\`; triggers JVM thread dump |
| **`SIGKILL`** | `9` | Immediate kill | **No** | Kernel terminates process with no cleanup |
| **`SIGTERM`** | `15` | Terminate | Yes | Default graceful stop (`kill`, `systemctl stop`, `docker stop`) |
| **`SIGCHLD`** | `17` | Ignore | Yes | Notifies parent that a child exited |
| **`SIGSTOP`** | `19` | Pause (`T` state) | **No** | Kernel pauses execution until `SIGCONT` |

Every standard signal has one of three dispositions inside a process: run the kernel's **default action**, **ignore** the signal, or invoke a user-space **signal handler**. Only **`SIGKILL (9)`** and **`SIGSTOP (19)`** bypass user space completely—the kernel enforces them unconditionally, so an application can never intercept, defer, or block them.

In day-to-day backend operations, knowing the difference between `SIGHUP`, `SIGQUIT`, and `SIGTERM` pays off quickly. Sending `SIGHUP` to NGINX or HAProxy reloads configuration without dropping open TCP connections. Sending `SIGQUIT` (`kill -3 <PID>`) to a JVM does not terminate the process at all—the JVM catches `SIGQUIT` and prints a full thread dump to `stdout`, which is often the fastest way to inspect a deadlock when `jstack` isn't available.

## 2. Exit codes `143` and `137` (`128 + signal number`)

When a process terminates because of an uncaught signal rather than calling `exit(code)` normally, POSIX shells and container runtimes encode that signal number as **`128 + signal`**. Running a quick test on Debian 12 (Linux 6.12) confirms both numbers directly:

```bash
bash -c 'sleep 10 & pid=$!; kill -15 $pid; wait $pid; echo SIGTERM_RC=$?'
bash -c 'sleep 10 & pid=$!; kill -9 $pid; wait $pid; echo SIGKILL_RC=$?'
```

```text
SIGTERM_RC=143
SIGKILL_RC=137
```

- **`143` (`128 + 15`)**: Terminated by `SIGTERM`. In Kubernetes or Docker logs, `143` is not automatically a bug—many runtimes (including default JVM shutdown hooks when no custom exit code overrides them) exit with `143` after finishing graceful cleanup, while frameworks like Spring Boot may return `0` or `143` depending on how the shutdown hook finishes.
- **`137` (`128 + 9`)**: Killed forcefully by `SIGKILL`. Whenever you see `Exit Code 137` in production alerts, narrow it down to two distinct root causes:
  1. **Graceful shutdown timeout**: The orchestrator sent `SIGTERM`, waited for its grace period (`10s` in Docker by default, `30s` in Kubernetes), and escalated to `SIGKILL` because the process didn't exit in time.
  2. **OOM Killer**: The process or container hit its memory limit (`memory.max`) and the kernel OOM Killer sent `SIGKILL`. Check `dmesg -T`, `docker inspect --format '{{.State.OOMKilled}}'`, or Kubernetes `Last State: OOMKilled` to tell the two apart immediately.

## 3. Why PID 1 ignores `SIGTERM` by default

One of the most surprising rules in Linux—documented in `man 2 kill` and `man 7 pid_namespaces`—is that **PID 1 is immune to any signal whose disposition is still set to its default action**. The kernel drops unhandled `SIGTERM` and `SIGINT` signals aimed at PID 1 so an accidental `kill -15 1` on a host can never crash the entire operating system.

For PID 1 to react to `SIGTERM`, the process must explicitly register a custom signal handler via `sigaction()` or `signal()`. That rule applies identically inside every container's isolated PID namespace:

- **App with an explicit handler (e.g., JVM, Go with `signal.Notify`, NGINX)**: Receives `SIGTERM` as PID 1 and runs its shutdown sequence.
- **Shell script, Python script without `signal.signal(SIGTERM, ...)`, or simple binary with default handlers**: Silently drops `SIGTERM` when running as PID 1. `docker stop` stalls for the full timeout, then the container runtime sends `SIGKILL` from the **host** PID namespace (which Linux permits even against a container's PID 1), ending the container with `Exit Code 137`.

For practical `tini`, `Dockerfile`, and `stop_grace_period` patterns built on this rule, see [Handling PID 1 and graceful shutdown in Docker containers](/en/posts/docker-pid1-graceful-shutdown-tini/).

## 4. Shell wrapper (`sh -c`) vs. `exec` replacement

Even when your application registers a proper `SIGTERM` handler—such as Spring Boot with `server.shutdown=graceful`—a single packaging mistake breaks graceful shutdown completely: launching the app through a shell wrapper.

In Dockerfiles, using the shell form (`CMD java -jar /app/app.jar`) wraps the command in `/bin/sh -c "java -jar /app/app.jar"`. That makes `/bin/sh` PID 1 and `java` a child process (for example, PID 7). Standard `/bin/sh` does **not** forward `SIGTERM` to its child processes; it sits waiting on `wait()` while your JVM never learns a deploy is happening.

```mermaid
flowchart TD
    A["Stop request (SIGTERM -> PID 1)"] -->|"Shell wrapper (sh -c)"| B["PID 1: /bin/sh (does not forward)"]
    B -->|"Child app (PID 7) never sees SIGTERM"| C["Timeout -> SIGKILL (Exit 137)"]
    A -->|"exec replacement"| D["PID 1: Application (receives SIGTERM)"]
    D -->|"Drain in-flight requests & close pools"| E["Clean exit (Exit 0 / 143)"]
```

You fix this in two places. First, use the JSON **exec form** (`ENTRYPOINT ["java", "-jar", "/app/app.jar"]`) in Dockerfiles so no intermediate shell spawns at all. Second, whenever you genuinely need an entrypoint shell script to compute heap flags, read secrets, or validate environment variables before starting the app, end the script with `exec`:

```bash
#!/usr/bin/env bash
set -euo pipefail

export JAVA_OPTS="${JAVA_OPTS:--Xms512m -Xmx512m}"

# Replace the shell process with the JVM so SIGTERM reaches it directly
exec java $JAVA_OPTS -jar /app/app.jar
```

The shell built-in `exec` calls `execve()` directly without `fork()`, replacing the shell image in place. Your JVM inherits PID 1, receives `SIGTERM` immediately, and logs its full shutdown sequence.

## 5. When not to use `SIGKILL` and aligning shutdown phases

Habitually restarting services with `kill -9` turns routine deploys into user-facing 502 errors. Because `SIGKILL` tears down the process immediately, active HTTP clients get TCP resets, open database transactions linger until lock timeouts expire, Kafka consumers lose uncommitted offsets and trigger longer rebalances, and buffered log lines vanish before flushing to disk. Reserve `SIGKILL` strictly for deadlocked or unresponsive processes that outlive a reasonable `SIGTERM` wait.

A reliable zero-downtime shutdown aligns four timed stages from the outside in:

1. **Deregister from traffic first**: Fail readiness probes or run a short Kubernetes `preStop` sleep (`5s`) so load balancers and kube-proxy stop routing new requests to the terminating instance before the app closes its listening socket.
2. **Stop accepting new work**: On `SIGTERM`, close the accept loop (or reject new connections cleanly) while keeping active keep-alive and in-flight requests running.
3. **Drain workers and external pools**: Wait for in-flight HTTP handlers and message listeners to finish, flush metrics/logs, and close database and Redis pools cleanly.
4. **Keep inner timeouts strictly shorter than outer timeouts**: Make sure `preStop + app drain timeout < orchestrator SIGKILL timeout`. For example, if Spring Boot's `timeout-per-shutdown-phase` is `30s` and your `preStop` hook sleeps `5s`, set `terminationGracePeriodSeconds` (or `systemd` `TimeoutStopSec=`) to at least `45s`.

## 6. Production pitfalls and checklist

> **Don't invert your shutdown timeouts.** Setting Spring Boot's `timeout-per-shutdown-phase` to `30s` inside a Docker container with the default `10s` stop timeout guarantees `SIGKILL (137)` cuts off in-flight work at the 10-second mark. Always give the outer supervisor (`systemd`, Docker, Kubernetes) 5–10 seconds more than the app's total drain window.
{: .prompt-warning }

- [ ] **Check `exec` in entrypoints**: Verify startup scripts use `exec` and Dockerfiles use exec-form `ENTRYPOINT`/`CMD` so `/bin/sh` isn't swallowing `SIGTERM` as PID 1.
- [ ] **Alert on `137` separately from `143`**: Distinguish forced kills and OOMs (`137`) from expected `SIGTERM` exits (`143`), and cross-check `OOMKilled` state before blaming shutdown timeouts.
- [ ] **Align timeout tiers**: Confirm `preStop + app drain timeout < systemd/Docker/Kubernetes grace period`.
- [ ] **Test `kill -15` in staging**: Send `SIGTERM` directly while synthetic traffic runs and confirm zero 5xx errors and clean shutdown logs appear before exit.

### References

{% linkpreview "https://man7.org/linux/man-pages/man7/signal.7.html" %}

{% linkpreview "https://man7.org/linux/man-pages/man2/kill.2.html" %}

{% linkpreview "https://man7.org/linux/man-pages/man7/pid_namespaces.7.html" %}
