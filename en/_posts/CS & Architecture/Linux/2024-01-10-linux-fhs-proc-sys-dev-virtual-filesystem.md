---
title: "Linux FHS layout and /proc, /sys, /dev virtual filesystems"
description: "FHS 3.0 directory roles and usr-merge, how /proc, /sys, /dev, and tmpfs work without disk blocks, and persisting sysctl tuning."
date: 2024-01-10 12:00:00 +0900
tags: [linux, architecture, storage, troubleshooting]
alt_url: /posts/linux-fhs-proc-sys-dev-virtual-filesystem/
mermaid: true
---

> `/proc/cpuinfo` reports a file size of `0` bytes, yet `cat /proc/cpuinfo` prints full processor details. This post explains FHS 3.0 directory roles and `usr-merge`, how virtual filesystems (`/proc`, `/sys`, `/dev`, `tmpfs`) work without disk blocks, which `/proc` paths matter during incidents, and how to persist `sysctl` settings.

> Based on Linux Kernel 6.x (Debian 12 Bookworm / Ubuntu 24.04 LTS) and Filesystem Hierarchy Standard (FHS) 3.0.
{: .prompt-info }

## 1. FHS 3.0 core directories and `usr-merge`

Linux distributions follow **FHS 3.0** so configuration, logs, binaries, and runtime files stay in predictable locations across hosts. Whether you SSH into a Debian container, an Ubuntu VM, or a RHEL bare-metal server, knowing which directory owns static config versus ephemeral runtime state lets you narrow down an incident in seconds instead of running blind `find /` scans. Eight top-level directories cover most day-to-day server operations:

| Path | Core role | Common files to inspect |
| :--- | :--- | :--- |
| `/etc` | Host-wide static configuration | `/etc/hosts`, `/etc/resolv.conf`, `/etc/systemd/system/`, `/etc/sysctl.d/` |
| `/var` | Variable runtime data that grows over time | `/var/log/`, `/var/lib/docker/`, `/var/cache/` |
| `/usr` | Read-mostly system binaries and libraries | `/usr/bin/`, `/usr/sbin/`, `/usr/lib/`, `/usr/share/` |
| `/opt` | Third-party software outside distro packages | Vendor JDKs, monitoring agents, standalone binaries |
| `/run` | Per-boot runtime state (`tmpfs`) | PID files, Unix sockets (`/run/docker.sock`, `/run/systemd/`) |
| `/tmp` | World-writable temporary files (cleared on reboot/age) | Scratch files, build caches |
| `/home`, `/root` | User and `root` home directories | Shell profiles, SSH keys (`.ssh/`) |
| `/boot` | Kernel images and bootloader files | `vmlinuz-*`, `initrd.img-*`, `/boot/grub/` |

Historically, `/bin` and `/sbin` held minimal single-user recovery binaries so the root partition could boot even before `/usr` was mounted from a separate disk or network share. Modern Debian 12, Ubuntu 24.04, and RHEL 9 hosts have largely retired that split through **`usr-merge`**. Because `initramfs` mounts `/usr` early in boot, `/bin`, `/sbin`, and `/lib` are now symlinks into `/usr/*`. Checking a Debian 12 host confirms this directly:

```bash
ls -ld /bin /sbin /lib /lib64
```

```text
lrwxrwxrwx 1 root root 7 Nov 23 00:00 /bin -> usr/bin
lrwxrwxrwx 1 root root 7 Nov 23 00:00 /lib -> usr/lib
lrwxrwxrwx 1 root root 9 Nov 23 00:00 /lib64 -> usr/lib64
lrwxrwxrwx 1 root root 8 Nov 23 00:00 /sbin -> usr/sbin
```

In practice, `/bin/bash` and `/usr/bin/bash` resolve to the exact same inode, and splitting `/usr` onto a separate disk partition is no longer recommended. That also simplifies immutable root filesystem setups and read-only `/usr` mounts used in hardened production images.

## 2. Virtual filesystems that occupy no disk blocks

Linux's **Virtual File System (VFS)** exposes kernel memory structures and hardware devices through the same `open`, `read`, and `write` syscalls used for disk files. That uniform interface lets standard utilities like `cat`, `grep`, `awk`, and `ls` inspect live kernel state without shipping a custom binary for every subsystem.

```mermaid
flowchart TD
    A["User commands (cat / grep / ls)"] -->|"open / read syscalls"| B["Kernel VFS (Virtual File System)"]
    B -->|"Disk paths (/, /var)"| C["Block filesystems (ext4 / xfs)"]
    B -->|"Kernel state (/proc, /sys)"| D["Virtual filesystems (procfs / sysfs)"]
    B -->|"Devices & RAM (/dev, /run)"| E["Device & memory FS (devtmpfs / tmpfs)"]
```

Running `findmnt` on Debian 12 (Linux Kernel 6.12) shows that none of these mounts point to a block device:

```bash
findmnt -t proc,sysfs,devtmpfs,tmpfs -o TARGET,SOURCE,FSTYPE,OPTIONS
```

```text
TARGET     SOURCE  FSTYPE OPTIONS
/proc      proc    proc   rw,relatime
/dev       tmpfs   tmpfs  rw,nosuid,size=65536k,mode=755
└─/dev/shm shm     tmpfs  rw,nosuid,nodev,noexec,relatime,size=2097152k
/sys       sysfs   sysfs  rw,nosuid,nodev,noexec,relatime
```

> On bare-metal hosts and VMs, `/dev` mounts as `devtmpfs`. Inside containers, the runtime mounts a size-limited `tmpfs` at `/dev` for isolation.
{: .prompt-info }

`ls -l /proc/cpuinfo /proc/meminfo` reports `0` bytes because those entries have no backing blocks on disk. When a process calls `read()`, the kernel dynamically serializes live in-memory kernel structures into a text buffer and hands it back to user space. That is also why tools expecting a pre-known file size (such as `stat()`-based buffer allocators) can misread `/proc` files unless they loop until `read()` returns EOF.

| Path | Filesystem type | Backing store | Primary purpose |
| :--- | :--- | :--- | :--- |
| `/proc` | `proc` (`procfs`) | Kernel memory (generated on read) | Process state (`/proc/<PID>/`), CPU/memory stats, `sysctl` knobs |
| `/sys` | `sysfs` | Kernel memory (generated on read) | Hardware device tree, driver attributes, `cgroup v2` (`/sys/fs/cgroup`) |
| `/dev` | `devtmpfs` (`tmpfs` in containers) | Kernel device nodes | Disks (`/dev/sda`), terminals (`/dev/pts/*`), `/dev/null`, `/dev/urandom` |
| `/run`, `/dev/shm` | `tmpfs` | RAM (+ swap if enabled) | Fast ephemeral runtime state and POSIX shared memory |

## 3. Essential `/proc` paths for incident triage

Tools like `ps`, `top`, `free`, `uptime`, and `lsof` all parse `/proc` underneath. Inside minimal distroless or Alpine containers where those utilities aren't installed—or when you don't want to install debug packages on a struggling production node—you can read `/proc` directly with shell built-ins:

- **Host-wide state**: `/proc/meminfo` (raw source behind `free -h`), `/proc/loadavg`, `/proc/cpuinfo`, and `/proc/uptime`.
- **Per-process state (`/proc/<PID>/`)**:
  - `status`: Process state, thread count (`Threads`), virtual/resident memory (`VmSize`, `VmRSS`), and voluntary versus involuntary context switch totals.
  - `limits`: Effective resource limits (`Max open files`, `Max processes`) actually applied to that running process, which beats guessing from `/etc/security/limits.conf`.
  - `fd/`: Symlinks for every open file descriptor (regular files, pipes, sockets, `epoll` handles), making leaked sockets or unlinked-but-open log files visible immediately.
  - `cmdline` and `environ`: Launch arguments and environment variables (null-delimited; pipe through `tr '\0' '\n'` to read cleanly).
  - `maps` and `smaps_rollup`: Memory mappings and proportional/resident set breakdown when chasing native memory leaks outside a managed heap.

Inspecting `/proc/self` on Linux 6.12 produces immediate diagnostics with zero extra packages:

```bash
grep -E "^(Name|Pid|PPid|State|VmSize|VmRSS|Threads):" /proc/self/status
grep -E "^(Limit|Max open files|Max processes)" /proc/self/limits
ls -l /proc/self/fd
```

```text
Name:   grep
State:  R (running)
Pid:    454
PPid:   448
VmSize:     3848 kB
VmRSS:       164 kB
Threads:        1

Limit                     Soft Limit           Hard Limit           Units
Max processes             unlimited            unlimited            processes
Max open files            1048576              1048576              files

lr-x------ 1 spark spark 64 Dec 20 04:42 0 -> pipe:[18523]
l-wx------ 1 spark spark 64 Dec 20 04:42 1 -> pipe:[23510]
l-wx------ 1 spark spark 64 Dec 20 04:42 2 -> pipe:[23510]
lr-x------ 1 spark spark 64 Dec 20 04:42 3 -> /proc/456/fd
```

Notice how `/proc/self` automatically resolves to the PID of the command reading it (`454` for `grep`, `456` for `ls`). For JVM-specific diagnostics built on these paths, see [JVM process isolation, thread switching, and Linux memory](/en/posts/process-thread-context-switching-and-virtual-memory/) (`VmRSS` in `status`) and [Linux epoll, blocking I/O models, and Tomcat vs. Netty](/en/posts/blocking-non-blocking-io-epoll-tomcat-vs-netty/) (`eventpoll` entries in `fd/`).

## 4. Reading `/sys` and tuning kernel parameters with `sysctl`

While `/proc` started out as a process directory and later absorbed general kernel statistics, `/sys` (`sysfs`) enforces a strict one-value-per-file hierarchy modeled directly on the kernel's internal object tree (`kobject`). Operations teams lean on `/sys` to inspect block I/O schedulers (`/sys/block/sda/queue/scheduler`), network interface speeds and link state (`/sys/class/net/eth0/operstate`), CPU topology and frequency governors (`/sys/devices/system/cpu/`), and `cgroup v2` resource controllers (`/sys/fs/cgroup/`).

Meanwhile, runtime kernel tuning parameters live under `/proc/sys/`, and the `sysctl` utility simply translates path slashes (`/`) into dots (`.`):

```bash
# 1. Read the same parameter directly or through sysctl
cat /proc/sys/net/core/somaxconn
sysctl net.core.somaxconn

# 2. Apply a runtime change (resets on reboot)
sudo sysctl -w net.core.somaxconn=8192

# 3. Persist across reboots via /etc/sysctl.d/99-app-network.conf
# net.core.somaxconn = 8192
sudo sysctl --system
```

On Debian 12 (Linux 6.12), `/proc/sys/net/core/somaxconn` defaults to `4096`. Raising Tomcat's `accept-count` or NGINX's `backlog` above that ceiling has no effect until `somaxconn` is raised too, because the kernel silently clamps any `listen()` backlog argument to `somaxconn`.

## 5. Persistence and `tmpfs` trade-offs (what to avoid)

Because virtual filesystems look identical to normal directories in `ls`, teams occasionally treat RAM-backed paths like durable storage or assume runtime writes under `/proc/sys/` survive reboots. Those mismatches show up during the worst moments—usually right after a scheduled host patch or an unexpected OOM kill.

| Goal | Pattern to avoid | Recommended approach | Why |
| :--- | :--- | :--- | :--- |
| **Permanent kernel tuning** | Only running `sysctl -w` or echoing to `/proc/sys/` | Add `/etc/sysctl.d/99-*.conf` and run `sysctl --system` | `/proc/sys` edits live only in RAM and vanish on reboot |
| **Large temporary files** | Writing multi-GB scratch files to `/dev/shm` or `/run` | Use disk-backed `/var/tmp` or a dedicated volume | `tmpfs` consumes RAM directly and triggers container OOM |
| **Persistent app state** | Storing DB files or uploads in `/tmp` or `/run` | Store under `/var/lib/<service>/` or a mounted volume | `/run` resets every boot and `/tmp` is periodically purged |
| **Container kernel tuning** | Running `sysctl -w` inside an unprivileged container | Pass allowed namespaced sysctls via Docker/Kubernetes | Unprivileged containers mount `/proc/sys` read-only |

Watch `/dev/shm` sizing closely in containers. Docker caps `/dev/shm` at 64 MB by default, which causes headless Chromium, Java IPC buffers, or PostgreSQL parallel workers to crash with `Bus error` or `No space left on device` even when the host has gigabytes of free disk space. Conversely, allocating a multi-gigabyte `/dev/shm` still counts against your container's `memory.max` limit—so filling `/dev/shm` can push an otherwise healthy application straight into the OOM Killer.

## 6. Production pitfalls and checklist

> **Put custom kernel settings in `/etc/sysctl.d/99-custom.conf` instead of editing `/etc/sysctl.conf`.** Drop-in files avoid package upgrade conflicts and keep override order explicit (`systemd-sysctl` loads files in lexical order, so `99-*` wins reliably). If `sysctl -w` fails with `Read-only file system` inside a container, configure it at the host or orchestrator level (`docker run --sysctl` or Kubernetes `securityContext.sysctls`).
{: .prompt-warning }

- [ ] **Separate disk from `tmpfs`**: Distinguish real block filesystems (`ext4`/`xfs`) from RAM-backed `tmpfs` (`/run`, `/dev/shm`) when reading `df -h` or `findmnt`.
- [ ] **Verify live limits**: Check `/proc/<PID>/limits` rather than trusting `/etc/security/limits.conf` alone.
- [ ] **Persist emergency tweaks**: Mirror any `sysctl -w` hotfix into `/etc/sysctl.d/` and apply it with `sysctl --system` so a reboot doesn't revert it.
- [ ] **Keep state out of `/tmp` and `/run`**: Confirm databases, queues, and logs write to `/var/lib/` or `/var/log/` on persistent storage.

### References

{% linkpreview "https://refspecs.linuxfoundation.org/FHS_3.0/fhs/index.html" %}

{% linkpreview "https://man7.org/linux/man-pages/man5/proc.5.html" %}

{% linkpreview "https://docs.kernel.org/filesystems/sysfs.html" %}
