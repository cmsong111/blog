---
title: "JVM process isolation, thread switching, and Linux memory"
description: "How Linux task_struct, page tables, TLB/PCID, CPU caches, cgroup throttling, and JVM thread pools or Virtual Threads shape production latency and OOM kills."
date: 2024-11-25 12:00:00 +0900
tags: [java, linux, concurrency, performance, backend]
alt_url: /posts/process-thread-context-switching-and-virtual-memory/
mermaid: true
---

> When a Spring Boot service pins CPU while throughput stalls, or a container exits with code 137 and no heap dump, JVM flags alone won't show the root cause. This guide connects Linux `task_struct`, page tables, cache and TLB costs, cgroup v2 throttling, JVM thread sizing, and kernel diagnostics.

> Based on Linux Kernel 6.x (cgroup v2) and Java 21 (HotSpot JVM) behavior.
{: .prompt-info }

## 1. Why JVM performance issues require looking at the Linux kernel

Running Spring Boot services on Linux eventually leads to incidents that application logs and JVM dashboards can't explain on their own. Two failure patterns show up again and again. In the first, CPU utilization climbs past 90% while requests per second flatten out and response latency stretches. In the second, heap graphs still show comfortable headroom, yet the container disappears with `Exit Code 137`, no `OutOfMemoryError` stack trace, and no heap dump.

Tuning `-Xmx`, swapping garbage collectors, or reading thread dumps only shows half of what happened. HotSpot JVM runs as a standard user-space process on top of the Linux kernel. Every Java platform thread you allocate, every byte of heap or off-heap memory you touch, every socket read, and every Kubernetes resource limit goes through the Linux scheduler, the virtual memory subsystem (MMU and page tables), and cgroup controllers.

Consider what happens when a team raises a thread pool to a few thousand threads to handle traffic spikes. Each active thread commits native stack space outside the Java heap (`-Xss`), and the kernel scheduler starts cycling thousands of runnable threads across a handful of CPU cores. Those switches keep evicting hot L1 and L2 cache lines. From a high-level CPU chart, the cores look busy, but the machine spends a growing share of its cycles shuffling threads and refilling caches instead of executing business logic. In containerized environments, tight cgroup CPU quotas create a different surprise: average CPU usage sits around 40%, yet p99 latency jumps by hundreds of milliseconds whenever threads burn through a 100ms quota early and get frozen until the next period.

In this post, I'll walk through how Linux models JVM processes and OS threads with `task_struct`, what context switching actually costs across L1/L2 caches and TLBs (including PCID and ASID), how multi-level page tables and demand paging interact with the OOM Killer, how cgroup v2 throttling shapes thread pool sizing and Java 21 Virtual Threads, and which Linux commands (`pidstat`, `vmstat`, `perf`, and `/proc`) expose each bottleneck directly. If you want the underlying Linux fundamentals first, see [Linux process lifecycle and states](/en/posts/linux-process-lifecycle-states-zombie-orphan/), [Linux page cache, swap, and OOM basics](/en/posts/linux-page-cache-swap-oom-and-load-average/), and [Linux namespaces, cgroups v2, and OverlayFS](/en/posts/linux-namespaces-cgroups-v2-overlayfs-containers/).

## 2. Linux task_struct and JVM process vs. OS thread memory

The Linux kernel doesn't maintain completely separate core abstractions for processes and threads. Inside the kernel, every schedulable execution unit is represented by a `task_struct`. When you launch a JVM, the kernel allocates an initial `task_struct` along with an isolated `mm_struct` that describes the process's virtual address space. That address space holds the executable code segment, global and static data, native heap, JVM heap, Metaspace, shared library mappings, and per-thread stacks.

Standard HotSpot platform threads (`java.lang.Thread`) map **1:1** to Linux kernel threads (LWPs, or Lightweight Processes) through NPTL (`pthread`). Under the hood, creating a thread invokes the `clone()` system call with sharing flags such as `CLONE_VM`, `CLONE_FILES`, `CLONE_SIGHAND`, and `CLONE_THREAD`:

- **`CLONE_VM`**: Shares the parent process's `mm_struct`, meaning the same virtual address space and page tables.
- **`CLONE_FILES`**: Shares the open file descriptor table, including sockets and file handles.
- **`CLONE_THREAD`**: Places the new task in the same thread group (TGID, the PID visible to user space) so signal delivery and process accounting stay unified.

Because of those flags, every thread inside one JVM reads and writes the same **Code, Data, JVM Heap, Metaspace, and open file descriptors** with zero copying. Each thread keeps only its own **call stack (`-Xss`), CPU register state (including the program counter and stack pointer), and thread-local storage (TLS)**. For a closer look at how HotSpot divides Heap, Metaspace, and Direct Buffers—and which Java `OutOfMemoryError` variants each area triggers—see [JVM runtime memory areas and OOM types](/en/posts/jvm-runtime-memory-areas-and-oom-types/).

| Aspect | OS process (JVM) | OS thread (Java platform thread) |
| :--- | :--- | :--- |
| **Kernel representation** | Own `task_struct` + own `mm_struct` | Own `task_struct` + shared parent `mm_struct` |
| **Primary role** | Memory, FD, and signal isolation boundary | Unit of CPU execution and kernel scheduling |
| **Shared regions** | None (requires IPC) | Code, Data, JVM Heap, Metaspace, open FDs |
| **Private regions** | Full virtual address space and registers | Call stack (`-Xss` + guard page), registers, PC, TLS |
| **Switch cost** | Higher (page table context change) | Lower (same address space) |

Sharing the heap lets worker threads reuse database connection pools and in-memory caches without IPC or serialization overhead. The trade-off appears as concurrency grows: shared mutable state introduces lock contention, and every added thread increases kernel `task_struct` bookkeeping and native stack memory linearly. On 64-bit Linux, HotSpot also maps guard pages at the end of each thread stack to detect stack overflows, so spawning OS threads isn't cheap.

## 3. Direct and indirect costs of context switching on CPU caches and TLB

Whenever more threads enter the runnable state (`TASK_RUNNING`) than there are available CPU cores, the Linux scheduler (EEVDF since Kernel 6.6, CFS in earlier releases) multiplexes cores across those threads. Saving the outgoing thread's execution state and loading the next thread's state is a **context switch**.

Linux splits context switches into two distinct categories, and telling them apart matters during triage:

- **Voluntary context switches (`cswch/s`)**: A thread gives up the CPU on its own because it's waiting on network I/O, disk reads, a `synchronized` or `ReentrantLock` acquisition, or `Thread.sleep()`. High voluntary switching is normal on I/O-heavy web services.
- **Nonvoluntary context switches (`nvcswch/s`)**: The scheduler forcibly preempts a thread while it still wants to run because its time slice expired or a higher-priority task became runnable. Rising `nvcswch/s` is a clear sign that too many runnable threads are competing for too few cores.

```mermaid
flowchart TD
    A["Thread A runs (user mode)"] -->|"Time slice expired / I/O wait"| B["Enter kernel mode & save registers"]
    B --> C["Scheduler picks next task_struct"]
    C --> D["Restore Thread B registers & stack"]
    D -->|"L1/L2 cache misses & pipeline flush"| E["Thread B runs (warm up working set)"]
```

Context-switch overhead has a **direct cost** and an **indirect cost**, and production bottlenecks almost always come from the indirect side.

The direct cost covers the user-to-kernel mode transition, saving general-purpose registers, stack pointers, and instruction pointers into the kernel stack and `task_struct`, selecting the next runnable task, and restoring its registers before returning to user mode. On modern CPUs, that raw switch takes only a few microseconds.

The real performance hit starts right after the switch completes. First is **L1/L2 CPU cache pollution**. Each CPU core has small, fast L1 caches (tens of KB, ~1 ns latency) and L2 caches (hundreds of KB to a few MB, ~3–5 ns) filled with the working set of the thread that just ran. When another thread takes over that core, it loads completely different objects and instructions, evicting the previous thread's hot cache lines. When the first thread returns to the core later, its data is gone (cold misses) and must be fetched again from main RAM (tens to ~100 ns). Branch predictor tables and the CPU instruction pipeline take a hit at the same time.

Second is **TLB (Translation Lookaside Buffer) pressure**. The TLB caches recent virtual-to-physical address translations. Switching between two different **processes** changes the page table base register (`CR3` on x86-64). On older hardware, every `CR3` write flushed the entire TLB. Modern x86-64 CPUs use **PCID (Process-Context Identifier)** and ARM64 CPUs use **ASID (Address Space ID)** to tag TLB entries by address space, preserving many translations across process switches. Even with PCID/ASID, tag slots are finite, and Meltdown mitigations (KPTI) still add overhead at user/kernel boundaries.

Switching between **threads in the same JVM** avoids a `CR3` change because both threads share the same `mm_struct` and page tables. That keeps TLB invalidation lower than a cross-process switch. Still, intra-JVM thread switches pay the full price of L1/L2 cache eviction, pipeline flushes, and cache-line transfers whenever the scheduler moves a thread to a different core (`cpu-migrations`).

## 4. Multi-level page tables, demand paging, and the OOM Killer

Linux gives every process its own virtual address space, and the hardware **MMU (Memory Management Unit)** translates virtual addresses into physical RAM frames. On 64-bit x86-64 systems using 4KB pages, a flat page table would waste massive amounts of memory. Instead, Linux uses a **4-level page table hierarchy (PGD → P4D/PUD → PMD → PTE)** so unused virtual address ranges don't allocate lower-level tables at all.

```mermaid
flowchart TD
    A["CPU accesses virtual address"] --> B["MMU checks TLB cache"]
    B -->|"TLB hit"| C["Access physical RAM frame"]
    B -->|"TLB miss"| D["Walk multi-level page tables"]
    D -->|"Unmapped (Page Fault)"| E["Kernel maps frame or reads swap"]
```

On every memory reference, the MMU checks the TLB first. On a TLB miss, the hardware page table walker traverses the 4-level table in memory. If the leaf entry (PTE) doesn't point to a backing physical frame yet, the CPU raises a **page fault** exception and traps into the kernel.

That trap is how Linux implements **demand paging**. Starting a JVM with `-Xmx4g` doesn't immediately consume 4GB of physical RAM. The kernel only reserves the virtual range via `mmap` and assigns physical frames lazily on first touch when the JVM writes objects into those pages. That's why **`RSS` (Resident Set Size)**—actual physical RAM currently mapped—matters far more for capacity planning than **`VSZ` (Virtual Size)**.

Not all page faults cost the same:

- **Minor page fault**: The kernel maps a free RAM frame or links a page that's already sitting in the OS page cache. No disk I/O occurs, so the fault finishes in microseconds. Freshly started JVMs trigger bursts of minor faults as the heap warms up; setting `-XX:+AlwaysPreTouch` forces HotSpot to touch and map heap pages at startup to avoid those faults during live traffic.
- **Major page fault**: The required page was swapped out to disk or must be read from file-backed storage. Disk I/O stalls the faulting thread for milliseconds.

Where this turns into an outage is the combination of **Linux memory overcommit** and the **OOM Killer**. Linux lets processes reserve more virtual memory than physical RAM exists. Inside a JVM container, `-Xmx` only bounds the Java heap. Metaspace, CodeCache, Direct ByteBuffers (Netty and NIO), per-thread native stacks (`-Xss`), GC internal data structures, and JNI allocations all stack on top of the heap to form total process `RSS`.

When total `RSS` hits the host memory ceiling or the container's cgroup `memory.max` limit and the kernel can't reclaim enough page cache, the **OOM Killer** steps in. It scores candidate processes using their memory share and `/proc/<pid>/oom_score_adj`, picks the highest `oom_score` (almost always the JVM), and sends **`SIGKILL (9)`**. Because no process can catch or ignore `SIGKILL`, the JVM dies immediately with no shutdown hooks, no `OutOfMemoryError`, and no `-XX:+HeapDumpOnOutOfMemoryError` file. Docker and Kubernetes record **`Exit Code 137`** (`128 + 9`) and `OOMKilled`.

## 5. Container cgroup CPU throttling, thread pool sizing, and Virtual Threads

In Docker and Kubernetes, **cgroup v2 CPU limits** affect JVM latency far more directly than the host's physical core count. In cgroup v2, `/sys/fs/cgroup/cpu.max` stores `<quota> <period>` in microseconds. A Kubernetes setting of `limits.cpu: "2"` typically maps to `200000 100000`—meaning 200ms of total CPU time across all threads every 100ms period.

That quota mechanism causes **CPU throttling** spikes that catch many teams off guard. On a 16-core host, suppose 8 Tomcat worker threads plus 2 GC or JIT compiler threads wake up simultaneously inside your 2-core container. Those 10 threads consume the full 200ms CPU quota in just **20ms of wall-clock time**. The kernel then **freezes every runnable thread in the container for the remaining 80ms** of that period. A 1-minute average CPU graph might sit calmly at 40–50%, while p99 latency jumps in 100ms steps on every burst.

Modern HotSpot JVMs (Java 11 through Java 21) enable `-XX:+UseContainerSupport` by default, reading cgroup limits to calculate `Runtime.getRuntime().availableProcessors()`, default GC thread counts, and `ForkJoinPool.commonPool()` parallelism. If fractional CPU limits (such as `1500m`, which rounds up to 2) or bursty workloads produce unexpected thread counts, setting `-XX:ActiveProcessorCount` explicitly gives you deterministic sizing.

With those kernel boundaries clear, choosing between platform thread pools and Java 21 **Virtual Threads** becomes straightforward:

- **CPU-bound workloads**: Encryption, compression, serialization, and heavy computation keep cores saturated without waiting. Adding threads past the effective core count `N` (or `N + 1`) doesn't raise throughput; it only drives up `nvcswch/s` and L1/L2 cache misses.
- **I/O-bound workloads**: When threads spend most of their time in `WAITING` on database queries or upstream HTTP calls, you need more concurrent tasks than CPU cores. You can use `N × (1 + wait_time / compute_time)` as an initial estimate, then load-test to find the exact ceiling before `nvcswch/s` and p99 latency bend upward.
- **Java 21 Virtual Threads**: A blocked platform thread still ties up an OS `task_struct` and up to `-Xss` (1MB default) of native stack space. Virtual Threads live in user space as lightweight continuations mounted onto a small pool of carrier platform threads (`ForkJoinPool`). When a virtual thread hits blocking I/O, the JVM unmounts it and runs another virtual thread on the same carrier without a kernel context switch. That lets a service hold tens of thousands of concurrent I/O operations with few OS threads and low `nvcswch/s`. For carrier pinning pitfalls and lock fixes, see [Java 21 Virtual Threads internals and carrier pinning guide](/en/posts/java-21-virtual-threads-carrier-pinning-guide/).

| Execution model | Best-fit workload | Sizing guideline | Main kernel and memory cost |
| :--- | :--- | :--- | :--- |
| **Platform thread pool (CPU-bound)** | Crypto, compression, CPU-heavy loops | Effective cores `N` to `N + 1` | Exceeding `N` spikes `nvcswch/s` and L1/L2 cache misses |
| **Platform thread pool (I/O-bound)** | Blocking JDBC/HTTP apps (e.g., Java 17 and earlier) | Load-tested cap (usually tens to low hundreds) | `-Xss` native stack per thread + OS scheduling overhead |
| **Virtual Threads (Java 21+)** | High-concurrency blocking network and DB I/O | Carrier pool sized to cores; one virtual thread per task | Small heap-allocated stack chunks; minimal kernel switches |

**Know when not to use Virtual Threads or oversized pools.** First, Virtual Threads won't speed up **CPU-bound work**—they add user-space scheduling overhead with no I/O wait to hide, so stick with a fixed platform pool sized to `N` or `N + 1`. Second, on Java 21, running long blocking I/O inside a `synchronized` block or a JNI native frame **pins** the virtual thread to its carrier OS thread, collapsing concurrency back down to the carrier pool size. Third, never let Virtual Threads remove backpressure: if your database connection pool holds 50 connections, spawning 20,000 unbounded virtual threads just shifts contention to the DB pool unless you bound downstream concurrency with a `Semaphore` or bulkhead.

## 6. Diagnosing kernel bottlenecks with pidstat, vmstat, perf, and /proc

Before changing JVM flags or thread pool sizes during an incident, inspect the kernel counters directly. On Linux Kernel 6.x hosts or diagnostic containers with `sysstat`, `procps`, and `perf` installed, these six commands separate CPU saturation, cache thrashing, cgroup throttling, swap stalls, and native memory growth in under a minute:

```bash
# 1. Sample voluntary (cswch/s) vs. nonvoluntary (nvcswch/s) switches for the JVM (1s x 5)
pidstat -w -p <JVM_PID> 1 5

# 2. Check system-wide runqueue (r), context switches (cs), and swap activity (si/so)
vmstat 1 5

# 3. Measure hardware cache misses, TLB misses, and CPU migrations over 10 seconds
perf stat -e context-switches,cpu-migrations,L1-dcache-load-misses,dTLB-load-misses \
  -p <JVM_PID> -- sleep 10

# 4. Inspect virtual/physical memory (VSZ/RSS), thread count, and cumulative switches
grep -E "VmSize|VmRSS|RssAnon|Threads|ctxt_switches" /proc/<JVM_PID>/status

# 5. Check cgroup v2 CPU throttling and OOM kill counters (inside the container)
cat /sys/fs/cgroup/cpu.stat
cat /sys/fs/cgroup/memory.events

# 6. Search kernel ring buffer for OOM Killer terminations (requires host access)
dmesg -T | grep -i -E "killed process|out of memory"
```

Use this table to map what you see in the output to the underlying bottleneck:

| Observed symptom | Command | Metric to watch | Interpretation and next step |
| :--- | :--- | :--- | :--- |
| High CPU, flat throughput | `pidstat -w`, `vmstat` | Spiking `nvcswch/s`, `r` > effective cores | Too many runnable threads; shrink thread pools or isolate CPU-bound tasks |
| Poor multi-core scaling | `perf stat` | High `L1-dcache-load-misses`, `dTLB-load-misses`, `cpu-migrations` | Cache pollution and core bouncing; cut thread count and check lock contention |
| Low average CPU, p99 spikes | `/sys/fs/cgroup/cpu.stat` | Growing `nr_throttled`, `throttled_usec` | Hitting cgroup CPU quota; raise or remove `limits.cpu` |
| `Exit Code 137` with free heap | `/proc/<PID>/status`, `memory.events`, `dmesg` | `VmRSS` >> `-Xmx`, `oom_kill` > 0 | Native memory growth (stacks, Direct Buffers, Metaspace); run `jcmd VM.native_memory` |
| Multi-second GC STW pauses | `vmstat` | Non-zero `si` or `so` | Heap pages swapped to disk causing major page faults; disable swap |

A high `cswch/s` number by itself isn't a bug—any busy I/O service yields voluntarily while waiting on sockets. Focus on whether **`nvcswch/s` stays elevated or `vmstat`'s `r` column sits above 2× your container's effective core count**. Likewise, if `VmRSS` in `/proc/<JVM_PID>/status` climbs far past `-Xmx`, don't chase heap dumps; run `jcmd <JVM_PID> VM.native_memory summary` (with `-XX:NativeMemoryTracking=summary`) to pinpoint whether thread stacks (`Threads` × `-Xss`), Metaspace, or off-heap Direct Buffers are pushing the container into the OOM Killer.

## 7. Production pitfalls and operational checklist

> Leaving thread pools unbounded, keeping disk swap turned on, or setting tight Kubernetes CPU `limits` on a bursty JVM leads directly to CPU thrashing, multi-second GC pauses, and periodic p99 latency spikes.
{: .prompt-warning }

Three operational traps cause most kernel-level JVM incidents in production:

**First, oversized platform thread pools and `-Xss` native stack bloat.** On 64-bit Linux, HotSpot defaults to `-Xss1m`. Using unbounded executors like `Executors.newCachedThreadPool()` or setting Tomcat `max-threads` into the thousands lets a traffic spike commit gigabytes of native `RSS` purely for thread stacks while pushing `nvcswch/s` and cache misses into **thrashing**, where more threads produce lower throughput. Always cap platform pools with explicit max sizes and bounded queues; for standard web services without deep recursion, load-testing `-Xss512k` can also trim stack footprint.

**Second, enabled swap and Transparent Huge Pages (THP) compaction stalls.** When idle JVM heap pages get paged out to disk swap, the next GC marking cycle touches the entire heap and triggers a storm of **major page faults**, stretching a normal 30ms stop-the-world pause into multiple seconds. On top of that, setting Linux `transparent_hugepage` to `always` can stall application threads while the kernel synchronously compacts memory to assemble 2MB pages. On production JVM nodes, disable swap (`swapoff -a` or block `memorySwap` in containers) and keep `-Xmx` within **70–75% of the container memory limit** so Metaspace, stacks, Direct Buffers, and OS overhead stay safely below `memory.max`.

**Third, overly tight Kubernetes CPU `limits`.** HotSpot relies on short multi-core bursts during startup, C1/C2 JIT compilation, and parallel GC phases. Putting a narrow `limits.cpu` (like `500m` or `1000m`) on a latency-sensitive service causes `nr_throttled` to climb every 100ms period and wrecks tail latency even when average CPU looks fine. If multi-tenant policy requires CPU limits, monitor the throttled ratio from `/sys/fs/cgroup/cpu.stat` as a first-class alert alongside p99 latency.

Before shipping a JVM service to production or tuning it under load, run through these five checks:

- [ ] Are you alerting on process `VmRSS` (or container memory working set) rather than only Java heap utilization?
- [ ] Have you checked `pidstat -w` and `vmstat` under load to confirm `nvcswch/s` isn't spiking and runqueue `r` stays reasonable?
- [ ] Are all platform thread pools explicitly bounded, and do Virtual Threads workloads guard downstream resources and avoid `synchronized` pinning?
- [ ] Is disk swap disabled on JVM hosts/containers, with `-Xmx` capped at 70–75% of the container memory limit?
- [ ] Are you tracking `nr_throttled` and `throttled_usec` from `/sys/fs/cgroup/cpu.stat` in your container metrics?

### References

{% linkpreview "https://docs.kernel.org/scheduler/sched-design-CFS.html" %}
{% linkpreview "https://docs.kernel.org/admin-guide/cgroup-v2.html" %}
{% linkpreview "https://openjdk.org/jeps/444" %}
