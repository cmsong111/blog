---
title: "Linux file descriptors, pipes, redirection, and ulimit tuning"
description: "How Linux maps files, pipes, and sockets to integer FDs, > out.log 2>&1 order, and fixing Too many open files in systemd and ulimit."
date: 2024-03-04 12:00:00 +0900
tags: [linux, architecture, troubleshooting, backend]
alt_url: /posts/linux-file-descriptors-pipes-and-ulimit-tuning/
mermaid: true
---

> Seeing `Too many open files` during a load test even when your API barely touches disk—or editing `/etc/security/limits.conf` only to watch `systemd` ignore it—comes down to how Linux abstracts sockets as file descriptors and enforces FD limits by layer. This post covers the 3-tier FD table, shell redirection order, and `ulimit` vs. `systemd` `LimitNOFILE=`.

> Based on Linux Kernel 6.x (Debian 12 / Ubuntu 24.04 LTS, `systemd`, and Bash).
{: .prompt-info }

## 1. Files, pipes, and sockets share one integer FD table

Under Unix's "everything is a file" model, Linux assigns a non-negative integer **file descriptor (FD)** to regular files, anonymous pipes, device nodes, TCP/UDP sockets, Unix domain sockets, and `epoll` instances alike. Every process starts with three standard descriptors already open: `0` (`stdin`), `1` (`stdout`), and `2` (`stderr`). Each subsequent `open()`, `pipe()`, `socket()`, or `accept()` call returns the lowest unused integer (`3`, `4`, `5`, and so on).

That unified numbering explains why an API server that never reads a local file still crashes with `Too many open files` under a traffic spike. Holding 5,000 open client TCP connections, 200 database pool sockets, and a handful of `epoll` descriptors consumes over 5,200 FDs all by itself.

```mermaid
flowchart TD
    A["Per-process FD table (0, 1, 2, 3...)"] -->|"Private to process"| B["Kernel Open File Table (offset & flags)"]
    B -->|"Shared across dup2 / fork"| C["VFS inode table (metadata & data blocks)"]
```

Notice the middle layer in the kernel: Linux does not point a process FD directly to an `inode`. Instead, it inserts a system-wide **Open File Description** (`struct file`) that holds the current read/write offset and status flags (`O_APPEND`, `O_NONBLOCK`):

- **Two independent `open()` calls on the same file**: Create two separate Open File Descriptions, so each caller advances its own read/write cursor independently.
- **FDs duplicated via `dup2()` or inherited across `fork()`**: Point to the **same** Open File Description. When a shell redirects both `stdout` and `stderr` to one log file via `> app.log 2>&1`, both descriptors share the same write offset so output appends cleanly without overwriting each other from byte 0.

## 2. Shell pipes and `> out.log 2>&1` redirection order

A shell pipeline (`cmd1 | cmd2`) creates an in-memory kernel buffer via `pipe()`, connects `cmd1`'s `stdout` (FD `1`) to the write end, and connects `cmd2`'s `stdin` (FD `0`) to the read end. Because `pipe()` wires only FD `1` by default, error messages written to `stderr` (FD `2`) bypass the pipe unless you redirect them explicitly.

Bash evaluates redirections **strictly from left to right**, translating each one into a `dup2()` syscall. Swapping the order of `> file` and `2>&1` produces completely different behavior, as verified on Debian 12 (Linux 6.12):

```bash
# Correct: redirect fd 1 to file first, then point fd 2 to fd 1's target (file)
(echo OUT; echo ERR >&2) > a.txt 2>&1

# Wrong: point fd 2 to original fd 1 (pipe/terminal) first, then redirect only fd 1
(echo OUT; echo ERR >&2) 2>&1 > b.txt | sed 's/^/PIPE:/'
```

```text
# a.txt contains both OUT and ERR
OUT
ERR

# Second command leaks ERR to the pipe while b.txt captures only OUT
PIPE:ERR
OUT
```

Read `2>&1` as "copy whatever FD `1` points to right now into FD `2`," not as a permanent symbolic link between the two. In the first command, `> a.txt` points FD `1` at `a.txt`, and `2>&1` then copies `a.txt` into FD `2`. In the second command, `2>&1` points FD `2` at the pipe's write end first, and only afterward does `> b.txt` redirect FD `1` to `b.txt`—leaving `ERR` leaking straight into `sed`. In Bash 4+, `&> a.txt` is shorthand for `> a.txt 2>&1`, though POSIX `/bin/sh` scripts should stick with the explicit `> a.txt 2>&1` form for portability.

## 3. Two limit layers behind `Too many open files`: `ulimit -n` vs. `fs.file-max`

Linux enforces file descriptor limits at two completely separate levels: per-process (`RLIMIT_NOFILE`) and host-wide (`fs.file-max`). Checking both on Debian 12 (Linux 6.12) shows how they sit side by side:

```bash
echo "soft=$(ulimit -Sn) hard=$(ulimit -Hn) file_max=$(cat /proc/sys/fs/file-max)"
```

```text
soft=1048576 hard=1048576 file_max=804561
```

| Layer | How to inspect | Scope | Error on overflow |
| :--- | :--- | :--- | :--- |
| **Process Soft Limit** | `ulimit -Sn` / `/proc/<PID>/limits` | Single process (can raise up to Hard) | `EMFILE` (`Too many open files`) |
| **Process Hard Limit** | `ulimit -Hn` / `/proc/<PID>/limits` | Single process cap (`root` to raise) | `EMFILE` |
| **System-wide cap** | `/proc/sys/fs/file-max` | All processes on the host combined | `ENFILE` (`File table overflow`) |

You might notice in the output above that the per-process limit (`1048576`) is actually higher than the host's `fs.file-max` (`804561`). That happens regularly in containers and modern `systemd`/`runc` environments where `RLIMIT_NOFILE` is configured independently of the kernel's RAM-scaled `fs.file-max`. In that case, whichever ceiling you hit first wins: a single process hits `EMFILE` at its Soft Limit, while the entire host hits `ENFILE` if aggregate open files across all processes reach `fs.file-max`.

Over 95% of real-world web and API incidents hit the per-process **Soft Limit (`EMFILE`)** because many legacy init setups or shells default to `1024`. Once a server hits `EMFILE`, `accept()` starts failing in a tight loop or drops incoming connections while CPU stays low. For how Tomcat and Netty multiplex tens of thousands of socket FDs over `epoll`, see [Linux epoll, blocking I/O models, and Tomcat vs. Netty](/en/posts/blocking-non-blocking-io-epoll-tomcat-vs-netty/).

## 4. Why `limits.conf` doesn't apply to `systemd` services

One of the most common troubleshooting loops on Linux servers goes like this: an engineer raises `nofile 65536` in `/etc/security/limits.conf`, restarts the service with `systemctl restart app`, and watches `Too many open files` fire again ten minutes later.

The reason is straightforward: `/etc/security/limits.conf` is read by **`pam_limits.so`** during interactive login sessions (such as SSH or `su`). Daemons launched by `systemd` never pass through PAM login sessions, so `systemd` ignores `limits.conf` completely.

| How the process starts | Where to set the FD cap | How to verify |
| :--- | :--- | :--- |
| **Interactive SSH shell** | `/etc/security/limits.conf` (or `limits.d/*.conf`) | Re-login and run `ulimit -Sn` |
| **`systemd` service** | `LimitNOFILE=65536` in `[Service]` | `grep "Max open files" /proc/<PID>/limits` |
| **Docker container** | `docker run --ulimit nofile=65536:65536` or Compose `ulimits:` | Check `/proc/1/limits` inside container |

Never assume a configuration edit took effect until you inspect the running process directly in `/proc/<PID>/limits` and count live descriptors under `/proc/<PID>/fd/`:

```bash
# 1. Verify the effective Soft/Hard FD limits on a live process
grep "Max open files" /proc/<PID>/limits

# 2. Count currently open FDs and inspect what types dominate (sockets, pipes, files)
ls /proc/<PID>/fd | wc -l
ls -l /proc/<PID>/fd | head -n 20
```

## 5. Why setting `ulimit -n` excessively high backfires

When `Too many open files` strikes, it's tempting to set `LimitNOFILE=infinity` or `1073741816` and never think about it again. That shortcut has bitten real production fleets—most famously when older `systemd` and Docker defaults bumped container `RLIMIT_NOFILE` above one billion.

Many legacy C binaries, language runtimes, and subprocess wrappers close inherited FDs before calling `execve()` by running a loop from FD `3` up to `RLIMIT_NOFILE` calling `close(fd)` (instead of using Linux 5.9+'s `close_range()` syscall). When `RLIMIT_NOFILE` is `1073741816`, spawning a tiny helper script burns seconds of 100% CPU looping over a billion empty numbers. Keep production API and proxy servers in a sensible range (`65536` to `1048576`), where `close()` loops finish in milliseconds and connection headroom stays generous.

## 6. Production pitfalls and checklist

> **Don't mask an FD leak by raising `LimitNOFILE`.** If an HTTP client forgets to close response bodies or a file stream leaks inside an error path, bumping `LimitNOFILE` from `1024` to `65536` only postpones the crash by a few days. Watch whether `ls /proc/<PID>/fd | wc -l` climbs monotonically even after traffic subsides.
{: .prompt-warning }

- [ ] **Check `/proc/<PID>/limits`**: Verify `Max open files` on the live process after deployment instead of trusting `/etc/security/limits.conf`.
- [ ] **Alert before exhaustion**: Page when open FDs cross 70–80% of the process Soft Limit, and track `CLOSE-WAIT` sockets separately to catch leaks early.
- [ ] **Verify redirection order**: Use `> app.log 2>&1` (never `2>&1 > app.log`) in cron jobs and batch scripts so `stderr` isn't silently dropped.
- [ ] **Pick a sensible ceiling**: Move off `1024`, but stay in the `65536`–`1048576` band to avoid slow `close()` loops on subprocess creation.

### References

{% linkpreview "https://man7.org/linux/man-pages/man2/open.2.html" %}

{% linkpreview "https://man7.org/linux/man-pages/man5/limits.conf.5.html" %}

{% linkpreview "https://www.freedesktop.org/software/systemd/man/latest/systemd.exec.html" %}
