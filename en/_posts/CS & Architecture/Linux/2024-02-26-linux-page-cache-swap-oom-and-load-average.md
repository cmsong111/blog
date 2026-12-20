---
title: "Linux page cache, swap, OOM basics, and reading Load Average"
description: "Why free -h looks full under healthy page caching, MemAvailable, vm.swappiness, the OOM Killer, and Linux Load Average with D-state."
date: 2024-02-26 12:00:00 +0900
tags: [linux, performance, monitoring, troubleshooting]
alt_url: /posts/linux-page-cache-swap-oom-and-load-average/
mermaid: true
---

> Seeing almost zero `free` memory in `free -h` doesn't mean your server is out of RAM, and a high `Load Average` with 20% CPU usage doesn't mean you need more CPU cores. This post explains Linux's page cache, `MemAvailable`, swap and `vm.swappiness`, the OOM Killer, and why Linux Load Average includes uninterruptible I/O (`D`).

> Based on Linux Kernel 6.x (`procps-ng` `free`, `/proc/meminfo`, and `/proc/loadavg`).
{: .prompt-info }

## 1. Page cache and dirty pages

Linux follows a simple philosophy: unused RAM is wasted RAM. Whenever any process reads a file from disk—whether a JAR archive, an NGINX static asset, or a PostgreSQL table page—the kernel stores those 4 KiB blocks in the **Page Cache** in main memory. Subsequent reads hit RAM in tens of nanoseconds instead of waiting hundreds of microseconds to milliseconds on NVMe or network-attached block storage.

```mermaid
flowchart TD
    A["Application read / write"] -->|"Read hit"| B["Kernel Page Cache (RAM)"]
    B -->|"Read miss"| C["Storage (SSD / NVMe)"]
    C -->|"Load page"| B
    A -->|"Write"| D["Dirty Page (unflushed)"]
    D -->|"Background writeback / fsync"| C
```

Writes pass through the same cache by default. When an application calls `write()`, the kernel copies the bytes into RAM, marks those pages as **Dirty Pages**, and returns control immediately. Background kernel writeback threads flush dirty pages to storage asynchronously once thresholds such as `vm.dirty_background_ratio` or `vm.dirty_expire_centisecs` are reached. Databases that cannot risk losing committed transactions on a power cut bypass that delay by issuing `fsync()`/`fdatasync()` or opening data files with `O_DIRECT`.

## 2. Reading `free -h`: watch `available`, not `free`

Because the kernel reclaims clean page cache pages almost instantaneously whenever an application allocates new memory, a server with 128 GiB of RAM and only 300 MiB in the `free` column is usually completely healthy. Comparing `free -h` with `/proc/meminfo` on Debian 12 (Linux 6.12) shows how the columns map to kernel counters:

```bash
free -h
grep -E '^(MemTotal|MemFree|MemAvailable|Buffers|Cached|Dirty|Writeback):' /proc/meminfo
```

```text
               total        used        free      shared  buff/cache   available
Mem:           7.8Gi       799Mi       7.1Gi        11Mi        80Mi       7.0Gi
Swap:             0B          0B          0B

MemTotal:        8138460 kB
MemFree:         7423404 kB
MemAvailable:    7319872 kB
Buffers:            3492 kB
Cached:            69012 kB
Dirty:                20 kB
Writeback:             0 kB
```

| Field | Meaning | Monitoring guidance |
| :--- | :--- | :--- |
| **`free`** | Completely unallocated RAM | Naturally drops over uptime; poor alert metric |
| **`buff/cache`** | Block metadata (`Buffers`) + file cache (`Cached`) + reclaimable slab | Reclaimed automatically under memory pressure |
| **`available`** | Estimated RAM available for new workloads without swapping | **Primary headroom metric** (`MemAvailable / MemTotal`) |
| **`Dirty` / `Writeback`** | Modified pages awaiting or undergoing disk flush | Sustained spikes signal storage write bottlenecks |

Notice that `available` (`7.0Gi`) is slightly lower than `free + buff/cache` because the kernel subtracts low-watermarks and un-reclaimable portions of cache (such as `tmpfs` files under `/dev/shm` and active working-set pages that cannot be evicted without thrashing). Alerting on `MemAvailable / MemTotal` (for example, warning below 15% and paging below 5%) eliminates the false alarms caused by `MemFree`-based dashboards.

## 3. Swap, `vm.swappiness`, and the OOM Killer

Process memory falls into two broad buckets: **file-backed pages** (clean page cache that can be dropped and re-read from disk) and **anonymous pages** (process heaps, thread stacks, and `malloc` allocations that have no backing file). When memory tightens, the kernel decides how aggressively to evict file-backed cache versus pushing cold anonymous pages out to swap.

`/proc/sys/vm/swappiness` (range `0`–`200`, default `60` on Linux 6.x) controls that balance: lower values tell the kernel to prefer reclaiming page cache, while higher values swap anonymous memory earlier. One common misconception is that `vm.swappiness=0` turns swap off. It does **not**—it only instructs the kernel to avoid swapping anonymous pages unless it is about to run out of memory completely. To disable swap outright, run `sudo swapoff -a` and remove or comment out swap lines in `/etc/fstab`.

When both RAM and swap—or a container's cgroup `memory.max` ceiling—are exhausted and reclaim cannot free pages fast enough, the kernel invokes the **OOM Killer**. It scores candidate processes via `/proc/<PID>/oom_score` (weighted by RSS and adjustable via `oom_score_adj` from `-1000` to `1000`) and terminates the highest-scoring victim with `SIGKILL (9)` (`Exit Code 137`). For JVM native memory accounting and container OOM diagnostics, see [JVM process isolation, thread switching, and Linux memory](/en/posts/process-thread-context-switching-and-virtual-memory/) and [Docker container CPU and memory resource limits and OOM troubleshooting](/en/posts/docker-container-resource-limits-oom/).

## 4. Why Linux `Load Average` differs from CPU utilization

Checking `uptime` or `/proc/loadavg` gives you the classic 1-, 5-, and 15-minute moving averages alongside live runnable task counts. Running both on Debian 12 (Linux 6.12) shows the raw fields:

```bash
uptime
cat /proc/loadavg
```

```text
 05:16:40 up 34 min,  0 users,  load average: 0.00, 0.03, 0.04
0.00 0.03 0.04 1/180 523
```

In `/proc/loadavg`, `1/180` means 1 task is currently runnable out of 180 total kernel scheduling entities (processes and threads), and `523` is the most recently created PID.

Here is the Linux-specific detail that catches engineers coming from other Unix systems: **Linux Load Average counts both runnable tasks (`R`) and tasks in uninterruptible sleep (`D`, typically blocked waiting on disk or NFS I/O)**. That means Load Average measures *overall system demand across CPU and uninterruptible I/O*, not CPU utilization alone.

Always interpret Load Average relative to your effective CPU core count (`nproc`) and cross-check it against CPU wait metrics:

| Pattern | CPU (`us`/`sy`) | I/O wait (`wa`) | Load Average | Root cause & next command |
| :--- | :--- | :--- | :--- | :--- |
| **CPU saturation** | High (90%+) | Low | > cores | Too many runnable threads (`pidstat -u 1`, `vmstat 1` `r` column) |
| **Disk / NFS I/O stall** | Low (10–20%) | **High** | **>> cores** | Queued `D`-state tasks (`iostat -xz 1`, `ps -eo stat,comm \| grep ^D`) |
| **Healthy busy host** | 70–80% | Low | <= cores | Efficient core use; watch p99 latency |

Watching the 1-minute versus 15-minute numbers also tells you directionality: `12.4, 6.1, 2.3` on an 8-core box means load is climbing rapidly right now, whereas `2.1, 6.8, 11.9` means the spike is already subsiding. Pair `vmstat 1` (`r` runnable, `b` blocked in `D`, `si`/`so` swap-in/out, `wa` I/O wait) with `iostat -xz 1` before scaling CPU cores on a high-load alert.

## 5. When to disable vs. keep swap

Swap isn't universally evil—its usefulness depends entirely on your latency tolerance:

- **Production JVM, database, and Kubernetes nodes**: Disable swap. During a full GC cycle or a large database index scan, touching swapped-out heap pages triggers cascading major page faults (`majflt`), turning 30 ms pauses into multi-second tail-latency stalls that look like network partitions to upstream callers. A fast OOM restart on a redundant replica is almost always preferable to a zombie node thrashing swap for 20 minutes.
- **Small dev VMs, jump hosts, and CI build boxes**: Keeping a modest 1–2 GiB swap file or compressed `zram` device acts as a cheap safety cushion so occasional linker or webpack memory spikes finish slowly instead of crashing the build.

When evaluating whether an application is actually under memory pressure—before the OOM Killer fires—watch `vmstat 1` (`si`/`so` swap activity) and Linux Pressure Stall Information (`/proc/pressure/memory`, `some avg10` and `full avg10`). Rising `some`/`full` memory pressure percentages show that threads are actively stalling in direct reclaim trying to free pages, giving you an early warning signal minutes before `dmesg` logs a killed process.

## 6. Production pitfalls and checklist

> **Don't schedule `echo 3 > /proc/sys/vm/drop_caches` on cron to "make `free -h` look cleaner."** Flushing the page cache throws away every hot binary, library, and database index page in RAM, forcing synchronous disk reads that spike I/O wait and p99 latency immediately.
{: .prompt-warning }

- [ ] **Alert on `MemAvailable`**: Base memory alerts on `MemAvailable / MemTotal`, never `MemFree`.
- [ ] **Correlate Load Average with `vmstat 1`**: Check `r` (runnable), `b` (`D`-state blocked), `wa`, and `si`/`so` together before assuming CPU exhaustion.
- [ ] **Verify swap policy**: Run `swapon --show` on production JVM and database hosts to confirm swap matches your latency requirements.
- [ ] **Check kernel OOM logs**: After unexplained `Exit Code 137` restarts, inspect `dmesg -T | grep -i -E "killed process|out of memory"`.

### References

{% linkpreview "https://man7.org/linux/man-pages/man1/free.1.html" %}

{% linkpreview "https://docs.kernel.org/admin-guide/sysctl/vm.html" %}

{% linkpreview "https://man7.org/linux/man-pages/man5/proc.5.html" %}
