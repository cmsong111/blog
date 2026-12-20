---
title: "Linux process lifecycle, states (R/S/D/Z), zombies, and orphans"
description: "Linux fork, execve, exit, and wait lifecycle, ps state codes R/S/D/T/Z, why kill -9 ignores zombies, and how PID 1 adopts orphans."
date: 2024-02-01 12:00:00 +0900
tags: [linux, architecture, troubleshooting, backend]
alt_url: /posts/linux-process-lifecycle-states-zombie-orphan/
mermaid: true
---

> Seeing hundreds of `<defunct>` processes in `ps aux` or a `D`-state process ignore `kill -9` makes sense once you trace how Linux creates and reaps processes. This post covers `fork → execve → exit → wait`, `ps` state codes (`R/S/D/T/Z`), why zombies survive `kill -9`, and how PID 1 handles orphans.

> Based on Linux Kernel 6.x (`procps-ng` `ps` and the POSIX process model).
{: .prompt-info }

## 1. Process creation and reaping: `fork()`, `execve()`, `exit()`, `wait()`

Unlike operating systems that provide a single `CreateProcess()` call to spawn a blank program from scratch, Linux splits process creation and cleanup into four distinct syscalls. Understanding that pipeline explains nearly every strange process-table symptom you will ever see in production:

1. **`fork()` / `clone()`**: Duplicates the parent's kernel descriptor (`task_struct`) and virtual memory mappings. Rather than copying gigabytes of RAM up front, Linux marks shared pages as **Copy-on-Write (CoW)** so physical pages stay shared until either the parent or the child modifies a page and triggers a page fault.
2. **`execve()`**: Replaces the child's address space, code, heap, and stack with a brand-new binary (`/usr/bin/java`, `/bin/ls`) while preserving the same PID and open file descriptors (except those marked `FD_CLOEXEC`).
3. **`exit()`**: Releases the process's user-space memory, closes all open file descriptors, and notifies the parent via `SIGCHLD`. Notably, the kernel does **not** erase the process table entry yet—it leaves behind the PID, exit status, and CPU usage counters in the **`Z` (Zombie)** state.
4. **`wait()` / `waitpid()`**: Once the parent reads the child's exit status (a step called **reaping**), the kernel frees the `task_struct` and returns the PID to the available pool.

```mermaid
flowchart TD
    A["Parent process (fork / clone)"] -->|"Spawn child"| B["Runnable or running (R)"]
    B -->|"Wait on I/O or event"| C["Sleeping (S / D)"]
    C -->|"Event completes"| B
    B -->|"exit() called"| D["Exited / Zombie (Z)"]
    D -->|"Parent calls wait()"| E["Removed from process table"]
```

In Linux, threads aren't a separate kernel abstraction—they are `task_struct` instances created via `clone()` with address-space sharing flags (`CLONE_VM | CLONE_FILES | CLONE_SIGHAND`). Every JVM platform thread maps directly to a kernel scheduling entity. For how that affects memory footprints and context-switch overhead, see [JVM process isolation, thread switching, and Linux memory](/en/posts/process-thread-context-switching-and-virtual-memory/).

Note one operational gotcha with `fork()` on large-heap services: even with Copy-on-Write, `fork()` still has to duplicate the parent's page tables. On a JVM or Redis instance holding tens of gigabytes of RAM, calling `fork()` to launch a tiny helper script or trigger a background snapshot can stall the process briefly and spike memory usage if active writes dirty shared pages. That's why modern runtimes (including Java's `ProcessBuilder` on Linux) prefer `posix_spawn()` / `vfork()` when launching subprocesses.

## 2. Reading `ps` state codes (`R`, `S`, `D`, `T`, `Z`)

When an application feels sluggish or unresponsive, the `STAT` column in `ps aux` or `ps -eo pid,ppid,stat,wchan:24,comm` tells you immediately what the kernel scheduler thinks each process is doing.

| State | Kernel name | Meaning | `SIGKILL` response | Operational signal |
| :--- | :--- | :--- | :--- | :--- |
| **`R`** | Running / Runnable | Running on CPU or waiting in the runqueue | Immediate | Sustained `R` > cores signals CPU saturation |
| **`S`** | Interruptible Sleep | Waiting on sockets, timers, or locks | Immediate | Normal state for idle/waiting server processes |
| **`D`** | Uninterruptible Sleep | Waiting on low-level kernel I/O (disk, NFS) | **Deferred until I/O finishes** | Storage stall, hung NFS mount, rising Load Average |
| **`T`** | Stopped | Paused by `SIGSTOP`/`Ctrl+Z` or `ptrace` | Responds to `SIGCONT`/`SIGKILL` | Forgotten `Ctrl+Z` job or attached debugger |
| **`Z`** | Zombie (`defunct`) | Already exited; waiting for parent `wait()` | **No effect (already dead)** | Parent reaping bug or missing container PID 1 init |

`ps` often appends modifier characters next to the primary state—for instance, `Ssl` means interruptible sleep (`S`), session leader (`s`), and multi-threaded (`l`), while `R+` marks a foreground runnable process.

The state that trips up engineers most often is **`D` (Uninterruptible Sleep)**. A process enters `D` while executing inside a kernel code path that cannot safely be aborted mid-flight—such as waiting for a block device driver, an NVMe controller, or a hard-mounted NFS server to complete a page read or metadata commit. Because aborting that syscall could leave filesystem structures half-written, the kernel refuses to deliver any signal, including `SIGKILL (9)`, until the underlying I/O returns.

If you see processes piling up in `D` state, don't waste time running `kill -9` in a loop. Inspect where they are stuck inside the kernel:

```bash
# 1. List D-state processes with their kernel wait channel
ps -eo pid,ppid,stat,wchan:28,comm | awk '$3 ~ /^D/ {print}'

# 2. Read the exact kernel call stack of a stuck D-state process (requires root)
sudo cat /proc/<PID>/stack

# 3. Check kernel logs for disk timeouts or hung NFS servers
dmesg -T | grep -i -E "blocked for more than|nfs|i/o error|nvme"
```

When `dmesg` prints `INFO: task ... blocked for more than 120 seconds`, the problem sits in storage or network storage availability, not in your application code. Restoring the NFS export, detaching a failed block volume, or failing over the node is the only clean way out.

## 3. Why `kill -9` can't remove a zombie process

A zombie (`Z`, shown as `<defunct>` in `ps aux`) isn't a runaway process—it is already dead. Its heap, stack, and open file descriptors were released the instant it called `exit()`. The only thing left is a tiny entry in the kernel's process table holding its exit code until the parent collects it via `wait()` or `waitpid()`.

Sending `SIGKILL` to a zombie does nothing because there is no executing thread left to receive a signal. Instead, trace the parent PID (`PPID`):

```bash
# 1. List zombies together with their parent PID (PPID)
ps -eo pid,ppid,stat,comm | awk '$3 ~ /^Z/ {print}'

# 2. Inspect the parent process that failed to reap them
ps -fp <PPID>
```

A handful of zombies consumes almost zero RAM, so a single `<defunct>` entry rarely warrants an emergency restart. Unbounded zombie growth is a different story. Every zombie occupies a PID slot against `/proc/sys/kernel/pid_max` (often `4194304` on 64-bit hosts) and, much more tightly, against a container's cgroup **`pids.max`** limit (frequently `1024`–`4096`). Once that ceiling fills up, new `fork()` and `pthread_create()` calls fail with `Resource temporarily unavailable` (`EAGAIN`), and even SSHing into the node or running `kubectl exec` stops working.

To clear existing zombies immediately, you either send `SIGCHLD` to a parent that supports manual reaping, or restart the **parent process (`PPID`)**. Once the parent exits, the kernel reparents its leftover children to PID 1, which reaps them on the spot.

## 4. Orphans and PID 1 reaping

Zombies and orphans get confused constantly in incident postmortems, even though their causes and resource impacts are exact opposites:

| Aspect | Zombie (`Z`) | Orphan |
| :--- | :--- | :--- |
| **Alive?** | No (exited, exit code retained) | **Yes (still running normally)** |
| **Cause** | Child exited, parent never called `wait()` | **Parent exited** before the child |
| **Kernel action** | Waits until parent reaps it | Immediately reparented to PID 1 (or a child subreaper) |
| **Resource use** | PID slot only | Continues consuming CPU, RAM, and FDs |

When a parent process crashes or exits before its children finish, those running children become **orphans**. The kernel immediately sets their `PPID` to `1` (or to the nearest ancestor registered via `prctl(PR_SET_CHILD_SUBREAPER)`).

On a full Linux host, `systemd` runs as PID 1 and maintains a dedicated `SIGCHLD` reaping loop, so adopted orphans disappear cleanly the moment they finish. Inside a container, however, each container has its own PID namespace where your application or entrypoint script often runs as PID 1. Standard web servers, Python scripts, and Node.js apps only call `wait()` on direct children they spawned themselves—they never expect to inherit strangers from dead intermediate processes. When an adopted orphan finishes inside that container, nobody reaps it, and it stays a zombie forever until the container restarts.

That is the exact problem lightweight init shims like **`tini`** (enabled via `docker run --init` or Docker Compose `init: true`) solve: `tini` takes PID 1, spawns your application as PID 2, forwards signals cleanly, and automatically reaps any adopted orphan that exits.

## 5. When not to reach for `kill -9`

Reaching for `kill -9` as a first reflex causes more outages than it resolves, and in two process states it doesn't even work:

- **Healthy `S`/`R` services**: Send `SIGTERM (15)` first so in-flight HTTP requests finish, database transactions commit or roll back cleanly, and consumer offsets flush. Jumping straight to `SIGKILL` leaves half-written lock files and dropped client connections.
- **`D`-state stalls**: `kill -9` queues silently without interrupting the kernel I/O call. Diagnose the underlying disk, controller, or NFS server with `/proc/<PID>/stack` and `dmesg`.
- **`Z`-state zombies**: The process is already dead. Fix the reaping bug in the parent code or restart the parent (`PPID`).

## 6. Production pitfalls and checklist

> **Don't run subprocess-spawning apps (Python `subprocess`, Node `child_process`, Chromium, `ffmpeg`, or shell workers) as container PID 1 without `tini` or `init: true`.** Unreaped orphans accumulate as zombies until the container hits `pids.max` and refuses to spawn new threads or health-check processes.
{: .prompt-warning }

- [ ] **Inspect `PPID` on zombies**: Trace the parent process with `ps -eo pid,ppid,stat,comm` instead of running `kill -9` on `<defunct>` PIDs.
- [ ] **Separate `R` from `D` under high load**: Check whether Load Average spikes come from CPU runqueue contention (`R`) or uninterruptible I/O stalls (`D`) via `/proc/<PID>/stack` and `dmesg`.
- [ ] **Reap child processes in code**: Always call `wait()`/`waitFor()` (or install a `SIGCHLD` handler / `SIG_IGN`) whenever your application spawns external commands.
- [ ] **Enable container reaping**: Use `init: true` or `tini` as PID 1 in containers that spawn child processes, and monitor `pids.current` against `pids.max`.

### References

{% linkpreview "https://man7.org/linux/man-pages/man2/fork.2.html" %}

{% linkpreview "https://man7.org/linux/man-pages/man2/waitpid.2.html" %}

{% linkpreview "https://man7.org/linux/man-pages/man1/ps.1.html" %}
