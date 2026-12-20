---
title: "Linux namespaces, cgroups v2, and OverlayFS behind containers"
description: "How containers isolate processes without a guest OS using Linux namespaces, cgroups v2 limits (cpu.max, memory.max), and OverlayFS."
date: 2024-03-29 12:00:00 +0900
tags: [linux, docker, architecture, backend]
alt_url: /posts/linux-namespaces-cgroups-v2-overlayfs-containers/
mermaid: true
---

> A Docker container isn't a lightweight virtual machine—to the Linux kernel, it's an ordinary host process wrapped in three kernel primitives. This post explains how **`namespaces`** isolate visibility, **`cgroups v2`** enforce resource limits, and **`OverlayFS`** layers container filesystems with copy-on-write.

> Based on Linux Kernel 6.x (`namespaces`, `cgroups v2` unified hierarchy, and `OverlayFS`).
{: .prompt-info }

## 1. A container is an isolated Linux process, not a VM

Virtual machines run a complete guest operating system and guest kernel on top of a hypervisor. Linux containers skip the hypervisor entirely: `runc` or `crun` spawns a normal Linux process on the **shared host kernel** and wraps it in three kernel mechanisms—**`namespaces`** for visibility isolation, **`cgroups v2`** for resource caps, and **`OverlayFS`** for a layered root filesystem.

```mermaid
flowchart TD
    A["Container process (java / nginx)"] --> B["namespaces (visibility: PID, Net, Mount)"]
    A --> C["cgroups v2 (limits: CPU, RAM, I/O)"]
    A --> D["OverlayFS (layered image & Copy-on-Write)"]
    B --> E["Shared host Linux kernel (Kernel 6.x)"]
    C --> E
    D --> E
```

Because there is no guest kernel to boot and no fixed RAM partition to reserve up front, containers start in milliseconds and pack far more densely on a single node. Run `ps -ef` on a Docker host and you can literally see every container's `java` or `nginx` process sitting in the host's process table. The trade-off is security boundary depth: every container shares the same host kernel syscall surface.

## 2. `namespaces`: seven axes of visibility isolation

Passing namespace flags to `clone()` or `unshare()` partitions global kernel resources so processes inside a namespace only see their own slice of the machine:

| Namespace | Isolated resource | Effect inside the container |
| :--- | :--- | :--- |
| **`pid`** | Process ID tree | Container entrypoint sees itself as `PID 1`; host processes stay hidden |
| **`net`** | Interfaces, ports, routes, firewall | Independent `lo`, `eth0` (`veth`), and port `8080` bindings |
| **`mnt`** | Filesystem mount points | Isolated root filesystem via `pivot_root` |
| **`uts`** | Hostname and domain name | Per-container `hostname` |
| **`ipc`** | Shared memory (`/dev/shm`), semaphores | Prevents POSIX IPC collisions across containers |
| **`user`** | `UID`/`GID` mapping | Container `root (0)` can map to unprivileged host `UID 100000+` |
| **`cgroup`** | `/sys/fs/cgroup` root view | Container sees only its own cgroup subtree |

Namespaces aren't exclusive to Docker. On any Linux host with `CAP_SYS_ADMIN` (or unprivileged user namespaces enabled), you can spin up a minimal isolated shell in one line using `unshare`:

```bash
sudo unshare --uts --pid --fork --mount-proc /bin/bash
hostname isolated-demo
ps -ef
```

Inside that shell, `hostname` changes without touching the host's name, and `ps -ef` shows `/bin/bash` as `PID 1` because `--mount-proc` remounted `/proc` for the new PID namespace. Under the hood, container runtimes simply combine those exact `unshare`/`clone` flags with `pivot_root` and `seccomp`/capabilities filtering.

## 3. `cgroups v2`: unified resource limits and accounting

Namespaces hide other processes, but they do nothing to stop one runaway process from burning 100% of host CPU or RAM. That enforcement belongs to **Control Groups (`cgroups v2`)**. Unlike `cgroups v1`, which scattered controllers across separate directory trees (`/sys/fs/cgroup/cpu/`, `/sys/fs/cgroup/memory/`), **`cgroups v2`** enforces a single unified hierarchy mounted at `/sys/fs/cgroup/`.

One detail that trips up engineers inspecting `cgroups v2` for the first time is the difference between the **root cgroup** (`/sys/fs/cgroup/`) and a **child slice or container cgroup** (such as `/sys/fs/cgroup/workload.slice/`). Checking Debian 12 (Linux 6.12) shows both side by side:

```bash
# 1. Root cgroup: controller activation and host-level summary files
ls /sys/fs/cgroup

# 2. Child slice / container cgroup: actual CPU and memory limit interfaces
ls /sys/fs/cgroup/workload.slice
```

```text
# /sys/fs/cgroup (root)
cgroup.controllers   cgroup.procs         cgroup.subtree_control
cpu.pressure         cpu.stat             cpuset.cpus.effective

# /sys/fs/cgroup/workload.slice (child slice — check /proc/self/cgroup for your path)
cpu.max              cpu.stat             memory.current
memory.events        memory.max           pids.max
```

Notice that cap files like `cpu.max` and `memory.max` do not live in the root `/sys/fs/cgroup/` directory—they appear on child cgroups once the parent enables those controllers in `cgroup.subtree_control`. Always read `/proc/self/cgroup` (or `/proc/<PID>/cgroup`) first to locate the exact slice path for a process.

| File | Role | How to read it in production |
| :--- | :--- | :--- |
| **`cpu.max`** | CPU quota (`quota period`, e.g., `200000 100000`) | Allows 200 ms of CPU time every 100 ms (2 cores) |
| **`cpu.stat`** | Usage and throttling (`nr_throttled`, `throttled_usec`) | Explains p99 spikes when average CPU looks low |
| **`memory.max`** | Hard memory ceiling in bytes | Triggers page cache reclaim, then OOM Killer |
| **`memory.events`** | `low`, `high`, `max`, `oom`, `oom_kill` counters | `oom_kill > 0` confirms cgroup OOM termination |
| **`pids.max`** | Maximum tasks/threads allowed | Stops fork bombs or zombie leaks from starving the host |

Watching **`cpu.stat`** solves one of the most puzzling Kubernetes latency mysteries: an API pod averaging only 40% CPU still suffers 150 ms p99 spikes because bursty GC or request threads burn through the 100 ms `cpu.max` quota in 20 ms and sit throttled for the remaining 80 ms. Meanwhile, `memory.current` includes file page cache inside the container, and `memory.events` (`oom_kill`) gives you ground truth on cgroup OOM kills. For JVM cgroup detection and Docker OOM debugging, see [JVM process isolation, thread switching, and Linux memory](/en/posts/process-thread-context-switching-and-virtual-memory/) and [Docker container CPU and memory resource limits and OOM troubleshooting](/en/posts/docker-container-resource-limits-oom/).

## 4. `OverlayFS`: layered images and copy-on-write

Container images share base OS and runtime layers across dozens of running containers without duplicating gigabytes of disk space thanks to **`OverlayFS`** (Docker's `overlay2` storage driver). `OverlayFS` stacks four directory roles into a single unified mount (`/` inside the container):

- **`lowerdir`**: One or more immutable, read-only image layers shared by every container built from that image.
- **`upperdir`**: A thin, per-container writable layer holding only files created or modified after startup.
- **`workdir`**: An internal scratch directory required by the kernel on the same filesystem as `upperdir` to guarantee atomic file operations.
- **`merged`**: The combined view exposed as the container's root filesystem.

Reads hit `upperdir` first and fall through to `lowerdir` with almost zero overhead. The moment a container modifies an existing file from `lowerdir`, the kernel performs **Copy-on-Write (`copy-up`)**—copying the entire file from `lowerdir` into `upperdir` before applying the edit. Deleting a `lowerdir` file doesn't touch the shared image; instead, `OverlayFS` creates a zero-byte **whiteout** character device (`0/0`) in `upperdir` that hides the underlying file from `merged`.

Because `copy-up` duplicates the whole file even for a single-byte write, opening a multi-gigabyte SQLite database or appending to a large pre-baked log file inside `OverlayFS` causes severe write amplification and bloats `/var/lib/docker/overlay2/`.

## 5. Containers vs. VMs: when standard containers aren't enough

| Aspect | Linux containers (`namespaces` + `cgroups`) | Virtual machines (hypervisor) |
| :--- | :--- | :--- |
| **Kernel** | Shared host kernel | Dedicated guest kernel per VM |
| **Startup & density** | Milliseconds; high density | Tens of seconds; fixed memory overhead |
| **Isolation boundary** | Kernel exploits or `--privileged` affect host | Hardware-enforced virtualization boundary |
| **Best fit** | Microservices, CI/CD, trusted internal workloads | Untrusted multi-tenant code, different OS kernels |

Standard Linux containers provide strong resource control and operational convenience, not hardware-grade multi-tenant security. If your platform executes arbitrary user-submitted code—such as a serverless sandbox, online judge, or multi-tenant CI runner—pair containers with a microVM runtime (**Firecracker**, **Kata Containers**) or a user-space kernel (**gVisor**) so a kernel bug cannot jump across tenants.

## 6. Production pitfalls and checklist

> **Don't write database files or heavy logs into `OverlayFS`'s writable `upperdir`.** Copying up large files burns disk I/O, and accumulated write layers and whiteouts silently fill `/var/lib/docker/overlay2`. Mount Docker volumes or bind mounts for any write-heavy persistent state, and stream application logs to `stdout`/`stderr`.
{: .prompt-warning }

- [ ] **Avoid privileged shortcuts**: Audit containers for unnecessary `--privileged`, `--net=host`, or `--pid=host` flags that punch holes straight through namespace isolation.
- [ ] **Track `cgroups v2` counters**: Alert on `memory.events` (`oom_kill`) and `cpu.stat` (`nr_throttled` / `throttled_usec`) inside each workload's child cgroup.
- [ ] **Bypass `OverlayFS` for state**: Keep databases, uploads, and build caches on mounted volumes so `copy-up` never stalls writes.
- [ ] **Debug one layer deeper**: When PID 1 ignores `SIGTERM`, bind mounts hit `EACCES`, or `EMFILE` fires inside a container, trace it straight back to the underlying Linux kernel primitive.

### References

{% linkpreview "https://man7.org/linux/man-pages/man7/namespaces.7.html" %}

{% linkpreview "https://docs.kernel.org/admin-guide/cgroup-v2.html" %}

{% linkpreview "https://docs.kernel.org/filesystems/overlayfs.html" %}
