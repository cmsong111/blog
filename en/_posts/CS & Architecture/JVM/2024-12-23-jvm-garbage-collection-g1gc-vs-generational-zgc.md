---
title: "How JVM garbage collection works in G1GC and Generational ZGC"
description: "Compare G1GC regions, RSets, and SATB write barriers against JDK 21–25 Generational ZGC colored pointers, load/store barriers, and diagnostic commands."
date: 2024-12-23 12:00:00 +0900
tags: [java, performance, backend, observability]
alt_url: /posts/jvm-garbage-collection-g1gc-vs-generational-zgc/
mermaid: true
---

> Stop-The-World (STW) garbage collection pauses and Safepoint stalls are among the most frequent causes of p99 latency spikes in JVM backends. This post walks through the weak generational hypothesis and Time-To-Safepoint (TTSP), then compares G1GC against JDK 21–25 Generational ZGC across internals, failure modes, diagnostics, and workload selection.

> Based on **Java 21 LTS through Java 25 LTS (OpenJDK HotSpot JVM)**. Generational ZGC arrived in **JDK 21 (JEP 439)** behind `-XX:+ZGenerational`, became the default ZGC mode in **JDK 23 (JEP 474)**, and became the only ZGC mode in **JDK 24 (JEP 490)** after HotSpot removed non-generational ZGC—meaning `-XX:+UseZGC` alone runs Generational ZGC on JDK 24 and JDK 25 LTS.
{: .prompt-info }

## 1. Weak generational hypothesis, reachability, and TTSP

Modern HotSpot garbage collectors rely on two empirical observations known as the **Weak Generational Hypothesis**. First, most objects allocated by a backend service die right after a request or method finishes. Second, long-lived objects in the Old generation rarely hold references to newly allocated objects in the Young generation. Splitting the heap into Young and Old generations lets the collector reclaim short-lived objects in brief, frequent Young cycles instead of scanning the entire heap on every collection. For how these heap generations sit alongside Metaspace and off-heap memory, see [JVM runtime memory areas and OOM types](/en/posts/jvm-runtime-memory-areas-and-oom-types/).

To decide which objects are still alive, HotSpot uses **Reachability Analysis** instead of reference counting. Reference counting breaks down whenever two unreachable objects point to each other in a cycle. HotSpot avoids that by starting from **GC Roots**—local variables and operand stacks in active thread frames, `static` class fields, active JNI global references, and objects holding synchronization monitors—and walking the reference graph. Any object reachable from those roots stays live; everything else becomes eligible for reclamation regardless of circular references.

Scanning roots consistently or relocating objects in memory requires a **Stop-The-World (STW)** pause where mutator (application) threads stop mutating object graphs. HotSpot doesn't interrupt threads at arbitrary machine instructions. Instead, it waits for each thread to reach a **Safepoint**, a compiled code location where the JIT compiler has emitted an exact **OopMap (Ordinary Object Pointer Map)** showing which stack slots and CPU registers hold object references. Safepoint polls typically sit at method calls and returns, exception handlers, loop back-edges, and JNI exits.

When a backend service hits a 300 ms latency spike, teams often blame GC pause duration first. In practice, the real bottleneck is frequently **Time-To-Safepoint (TTSP)**—the time HotSpot spends waiting for every running thread to park at a Safepoint before GC work even begins. A classic trigger is a long `int`-indexed counted loop. To keep tight loops fast, the C2 JIT compiler omits Safepoint polls inside counted loops (or spaces them out via Loop Strip Mining). If even one thread is stuck inside a heavy counted loop, blocked on a major page fault while reading a `MappedByteBuffer`, or executing inside a JNI critical section, every other thread sits idle waiting at the Safepoint barrier. Separating `Reaching safepoint` time from `At safepoint` time in your logs is the fastest way to tell a TTSP stall apart from a real GC pause.

## 2. How G1GC uses Regions, RSets, and SATB barriers

**G1GC (Garbage-First)** has been HotSpot's default collector since Java 9. Rather than dividing the heap into two rigid contiguous blocks, G1GC partitions memory into equal-sized logical **Regions** ranging from 1 MB to 32 MB (always a power of two, sized automatically to target roughly 2,048 regions). Each region dynamically takes on an Eden, Survivor, Old, or Humongous role as allocation patterns shift.

Scanning the entire Old generation during every Young GC would erase the benefit of generational separation. G1GC avoids that with two data structures: a **Card Table** that divides the heap into 512-byte cards, and a per-region **Remembered Set (RSet)** that records which external cards contain references pointing into that region. Whenever application code writes an object reference into a field, a JIT-emitted **Post-Write Barrier** checks whether the reference crosses regions (especially Old-to-Young). If it does, the barrier marks the card dirty and enqueues it into a thread-local log buffer. Background Concurrent Refinement threads drain those buffers into the target region's RSet. During Young GC, G1GC only needs to scan Young RSets to locate Old-to-Young pointers. The trade-off is memory and scan overhead: hot regions referenced from across the heap can coarsen their RSet representation from sparse to fine-grained bitmaps and finally to a coarse bitmap, increasing both native memory footprint and scan cost.

During concurrent marking, G1GC preserves graph completeness with a **SATB (Snapshot-At-The-Beginning) Pre-Write Barrier**. If a mutator overwrites an existing reference field while concurrent marking is active, the Pre-Write Barrier records the old reference in a thread-local SATB buffer before the store completes. That guarantees G1GC never misses an object that was live when marking began, letting the final Remark STW pause drain only the SATB buffers instead of rescanning the full heap.

```mermaid
flowchart TD
    A["Young GC (evacuate Eden and Survivor)"] --> B{"Old occupancy >= IHOP?"}
    B -->|"Below threshold"| A
    B -->|"Reached"| C["Concurrent Mark (SATB barrier active)"]
    C --> D["Remark and Cleanup (rank garbage ratio)"]
    D --> E["Mixed GC (Young + high-garbage Old regions)"]
```

G1GC coordinates three collection phases. Under normal allocation, Eden fills up and triggers a short STW **Young GC** that evacuates surviving objects into Survivor or Old regions. Once Old generation occupancy crosses the **Adaptive IHOP (Initiating Heap Occupancy Percent, initially 45%)**, G1GC piggybacks Initial Mark onto the next Young GC and starts **Concurrent Mark**. After Remark and Cleanup compute liveness ratios for each Old region, G1GC runs a series of **Mixed GC** cycles that evacuate Young regions together with the Old regions holding the highest ratio of reclaimable garbage ("garbage first"). Regions whose live ratio stays below `-XX:G1MixedGCLiveThresholdPercent` (default 85%) qualify for collection, and Mixed GC stops once reclaimable space drops below `-XX:G1HeapWastePercent` (default 5%).

One common mistake in G1GC tuning is treating `-XX:MaxGCPauseMillis` (default `200` ms) as a hard ceiling. It's a **soft pause target**. G1GC uses historical per-region copy cost estimates to shrink or grow the Young generation and cap how many Old regions enter a Mixed GC Collection Set (CSet). Setting `-XX:MaxGCPauseMillis` aggressively low—say, `10` or `20` ms—forces G1GC to shrink Young generation so tightly that Young GCs fire constantly and short-lived objects promote prematurely into Old. Once Old fills faster than Mixed GC can reclaim it, G1GC hits an **Evacuation Failure (`To-space exhausted`)** and falls back to a multi-second Full GC.

## 3. Generational ZGC: colored pointers, barriers, and concurrent relocation

G1GC marks objects concurrently, but it still copies and compacts surviving objects inside STW pauses. As heap sizes grow into tens of gigabytes and live data sets expand, evacuation pauses naturally stretch into tens or hundreds of milliseconds.

Original single-generation ZGC broke that scaling wall by relocating objects concurrently with mutator threads, keeping STW pauses below a millisecond regardless of heap size. The downside was that single-generation ZGC scanned the entire heap on every cycle. On high-allocation web services, background GC threads burned significant CPU and demanded large heap headroom just to keep pace with short-lived request garbage.

**Generational ZGC** fixes that by bringing Young and Old generations into ZGC's concurrent architecture. Introduced in **JDK 21 via JEP 439** (`-XX:+UseZGC -XX:+ZGenerational`), it reclaims short-lived objects cheaply in Young collections, cutting both CPU usage and required memory headroom compared to single-generation ZGC. In **JDK 23 (JEP 474)**, Generational ZGC became the default mode and non-generational ZGC was deprecated. In **JDK 24 (JEP 490)**, HotSpot removed the non-generational ZGC implementation entirely. On JDK 24 and **JDK 25 LTS**, passing `-XX:+UseZGC` alone activates Generational ZGC, while `-XX:+ZGenerational` is deprecated/obsolete and `-XX:-ZGenerational` fails JVM startup. If you're upgrading from JDK 21, strip `-XX:-ZGenerational` (and clean up `-XX:+ZGenerational`) from your launch scripts beforehand.

Generational ZGC keeps STW pauses under 1 ms by combining **Colored Pointers**, a **Load Barrier**, a **Store Barrier**, and **Concurrent Relocation**. ZGC encodes GC metadata—marking state, relocation status, and generational color bits—directly into unused bits of 64-bit object references. Single-generation ZGC relied on virtual memory multi-mapping so pointers with different color bits mapped to the same physical pages, which caused Linux tools like `top` and `ps` to report roughly 3x inflated RSS values. Generational ZGC redesigned colored pointers so the load and store barriers strip color bits via fast bit shifts and masks instead of multi-mapping, removing both address-space limits and misleading RSS numbers.

```mermaid
flowchart TD
    A["GC phase transition (sub-ms STW)"] --> B["Concurrent marking and ZPage selection"]
    B --> C["Application loads reference (Load Barrier)"]
    C -->|"Good color (Fast Path)"| D["Access object field immediately"]
    C -->|"Bad color (Slow Path)"| E["Copy object, update forwarding table, self-heal pointer"]
```

Whenever application code reads a reference from the heap, the **Load Barrier** checks its color bits. If the color matches the current GC phase (Good Color), execution takes the fast path with a single predicted branch and accesses the object immediately. If the object sits in a ZPage currently undergoing relocation (Bad Color), the thread enters the slow path and consults the forwarding table. If the object hasn't moved yet, the mutator thread copies it to its new address and registers the forwarding entry; if another thread already moved it, the mutator reads the new address. Next, the barrier atomically overwrites (CAS) the stale heap reference with the new address and good color—a step called **Self-Healing**. Every subsequent load of that reference takes the fast path with zero extra work.

Unlike single-generation ZGC, Generational ZGC also runs a **Store Barrier** on reference writes. Separating Young and Old generations requires tracking Old-to-Young pointers in per-page remembered set bitmaps, and concurrent marking still needs SATB-style protection when mutators overwrite references mid-cycle. Because the Store Barrier updates remembered sets and marking metadata concurrently, Young collections stay independent of Old generation size. Thread-stack root scanning also runs concurrently via thread-local handshakes (JEP 376), leaving only brief phase-transition synchronizations (`Pause Mark Start`, `Pause Mark End`, `Pause Relocate Start`) inside STW—typically 0.1 ms to under 1 ms whether your heap is 4 GB or 256 GB.

## 4. Comparing G1GC vs. Generational ZGC and workload fit

Choosing between G1GC and Generational ZGC isn't about picking a "newer" collector. It's a direct trade-off between **maximum throughput at lower resource cost (G1GC)** and **consistently sub-millisecond tail latency (Generational ZGC)**.

| Dimension | G1GC (HotSpot default) | Generational ZGC |
| :--- | :--- | :--- |
| **STW pause latency** | Tens of ms to ~200 ms (`MaxGCPauseMillis` soft target) | Under 1 ms (independent of heap and live set size) |
| **Object relocation** | Synchronous copy inside STW pauses | Concurrent relocation alongside mutators |
| **Barrier overhead** | Post-Write + SATB Pre-Write Barrier (lower) | Load Barrier + Store Barrier (higher) |
| **Peak throughput** | Higher | Slightly lower than G1GC (much better than single-gen ZGC) |
| **Memory and CPU headroom** | Low to moderate (RSet native memory footprint) | Higher (needs 20–30%+ heap headroom and spare CPU cores) |
| **Activation by JDK version** | Default (`-XX:+UseG1GC`) | JDK 21: `-XX:+UseZGC -XX:+ZGenerational`<br/>JDK 23: `-XX:+UseZGC` (default mode)<br/>JDK 24–25: `-XX:+UseZGC` (only mode; `-ZGenerational` removed) |
| **Primary failure mode** | Humongous fragmentation, Evacuation Failure, Full GC | Allocation Stall (mutator blocks when headroom/CPU runs out) |
| **Best-fit workloads** | General REST APIs, batch jobs, small containers (<= 2 GB) | Strict p99/p999 SLA APIs, in-memory caches, large heaps (>= 4 GB) |

Knowing **when not to use Generational ZGC** saves more incidents than tuning flags. First, avoid ZGC on small containers provisioned with 1–2 GB of RAM and 1–2 vCPUs. Concurrent marking and relocation compete directly with application threads for CPU cycles. In Kubernetes pods with tight `resources.limits.cpu`, Linux CFS throttling starves ZGC's background threads, hurting both throughput and tail latency. Second, skip ZGC for batch jobs, ETL pipelines, and overnight settlement tasks where total completion time matters far more than 100 ms pauses—G1GC (or Parallel GC when pauses don't matter at all) finishes those workloads faster with less memory.

Generational ZGC pays off when you run heaps of 4 GB or larger, keep 20–30% spare CPU capacity, and serve latency-sensitive APIs, trading engines, or large local caches where a single 150 ms Mixed GC pause breaks downstream timeouts or SLA budgets.

## 5. Handling G1GC humongous allocations and ZGC stalls

Both collectors stay predictable under steady load and fail sharply when workloads cross their structural limits.

In **G1GC**, the most common surprise is **Humongous Object allocation**. Any single object larger than 50% of a Region—such as a 2.5 MB `byte[]` buffer or a large serialized JSON payload on a 4 MB Region heap—skips Eden and allocates directly into contiguous Old regions marked as Humongous (`Starts` / `Continues`). Heavy humongous allocation causes two problems at once. First, unused tail space inside the last humongous region cannot hold other objects, creating internal fragmentation. Second, when G1GC can't find enough contiguous free regions, it triggers early concurrent cycles or falls back to a multi-second **Full GC**. While G1GC can eagerly reclaim short-lived humongous arrays during Young GC, any temporary retention or burst of large allocations overwhelms that optimization. The cleanest fix is streaming large payloads in chunks (`InputStream`, Jackson `JsonParser`) instead of buffering them whole in memory. If large arrays are unavoidable, bump `-XX:G1HeapRegionSize` (for example, to 8 MB or 16 MB) so those allocations drop below the 50% threshold.

In **Generational ZGC**, the primary failure mode is an **Allocation Stall**. ZGC relies on background threads reclaiming ZPages fast enough to stay ahead of mutator allocation. If a traffic burst pushes the allocation rate (MB/s) past ZGC's reclamation speed and free heap runs dry, allocating threads block until a ZPage frees up. That turns a sub-millisecond collector into a multi-hundred-millisecond stall.

Preventing Allocation Stalls comes down to three levers. First, size the heap with at least **20–30% free headroom** above your live set and peak allocation burst. If you want to return unused memory to the OS during quiet periods without losing burst protection, set **`-XX:SoftMaxHeapSize`** below `-Xmx`; ZGC targets the soft limit during normal traffic and expands up to `-Xmx` during spikes. Second, give the container enough CPU headroom so CFS throttling doesn't starve ZGC's concurrent workers, and verify `-XX:ConcGCThreads` isn't artificially constrained. Third, if you run ZGC alongside Java 21 Virtual Threads and see tail latency spikes that don't show up as Allocation Stalls, cross-check thread dumps against carrier pinning using the diagnostics in [Java 21 virtual threads and carrier pinning](/en/posts/java-21-virtual-threads-carrier-pinning-guide/).

## 6. Diagnosing GC behavior with Unified Logging, jcmd, and jstat

Never switch collectors based solely on APM average latency charts. Measure pause distributions, TTSP, allocation rate, and stall counters before and after the change using **Unified GC Logging (`-Xlog`)**, `jcmd`, and `jstat`.

```bash
# 1. JDK 21 LTS: enable Generational ZGC with rotating GC and Safepoint logs
java -Xms4g -Xmx4g \
  -XX:+UseZGC -XX:+ZGenerational \
  -Xlog:gc*,safepoint:file=/var/log/app/gc.log:time,uptime,level,tags:filecount=5,filesize=20m \
  -jar app.jar

# 2. JDK 24 / JDK 25 LTS: -XX:+UseZGC runs Generational ZGC by default (no -XX:+ZGenerational)
java -Xms4g -Xmx4g -XX:SoftMaxHeapSize=3g \
  -XX:+UseZGC \
  -Xlog:gc*,safepoint:file=/var/log/app/gc.log:time,uptime,level,tags:filecount=5,filesize=20m \
  -jar app.jar
```

On a running JVM, you can inspect active flags, heap layout, and generation occupancy without restarting the process:

```bash
# Print final effective JVM flags (active GC, heap bounds, Region size)
jcmd <pid> VM.flags

# Inspect current heap usage, Young/Old breakdown, and Metaspace summary
jcmd <pid> GC.heap_info

# Stream generation utilization and GC counters every 1 second (useful for G1GC)
jstat -gcutil <pid> 1000
```

When reading the logs, focus on three signals. First, compare `Reaching safepoint` against `At safepoint` in `safepoint` log lines. If `At safepoint` is 0.3 ms while `Reaching safepoint` hits 180 ms, you have a TTSP problem (counted loop, page fault, or JNI), not a GC tuning problem. Second, in G1GC logs, grep for `G1 Humongous Allocation`, `To-space exhausted`, and `Pause Full`. Repeated `Pause Young (Concurrent Start)` events triggered by humongous allocations point straight to oversized buffers or a too-small Region size. Third, in Generational ZGC logs, confirm `Allocation Stall` count stays at **zero**, and inspect `Minor Collection` (Young), `Major Collection` (Young+Old), and `gc,phases` pause lines.

```text
# Representative Unified Logging patterns to inspect during GC triage
[124.512s][info][safepoint] Safepoint "G1CollectForAllocation", Time since last: 2150ms, Reaching safepoint: 0.42ms, At safepoint: 18.75ms, Total: 19.17ms
[128.904s][info][gc       ] GC(42) Minor Collection (Allocation Rate) 2048M(50%)->612M(15%) 14.210ms
[128.904s][info][gc,phases] GC(42) Y: Pause Mark Start 0.041ms
[128.918s][info][gc,phases] GC(42) Y: Pause Relocate Start 0.058ms
```

Notice the distinction in the ZGC lines above: `14.210ms` is the total concurrent duration of the `Minor Collection` running alongside application threads, whereas the actual STW pauses are only `Pause Mark Start` (`0.041ms`) and `Pause Relocate Start` (`0.058ms`) under `gc,phases`. Reading `gc,phases` alongside `gc` keeps you from mistaking concurrent cycle time for stop-the-world latency.

## 7. Production migration checklist and takeaways

> Warning: Dropping `-XX:MaxGCPauseMillis` too low in G1GC or enabling Generational ZGC on CPU-throttled small containers can make p99 latency worse through Evacuation Failures or Allocation Stalls. Always validate collector changes under staging load with Unified GC logs enabled.
{: .prompt-warning }

Before rolling a GC switch or flag change to production, run through these five checks:

- [ ] **Capture a baseline**: Record p99 latency, peak `Reaching safepoint` (TTSP), and allocation rate (MB/s) using `-Xlog:gc*,safepoint`.
- [ ] **Pin heap bounds inside container limits**: Set `-Xms` equal to `-Xmx` (or pair `-XX:SoftMaxHeapSize` with `-Xmx` on ZGC) to avoid resize pauses, and leave room below the container memory limit for Metaspace, Direct Buffers, thread stacks, and RSets.
- [ ] **Audit G1GC failure signals**: Check logs for `G1 Humongous Allocation`, `To-space exhausted`, and `Pause Full`; stream oversized payloads or adjust `-XX:G1HeapRegionSize` before changing collectors.
- [ ] **Verify ZGC infrastructure headroom**: Confirm at least 4 GB heap, 20–30%+ free headroom above live data, zero Linux CFS CPU throttling, and zero `Allocation Stall` events under peak load tests.
- [ ] **Clean up JDK 24/25 flags**: Remove `-XX:-ZGenerational` (removed in JEP 490) and obsolete `-XX:+ZGenerational` flags when upgrading from JDK 21 to JDK 24 or JDK 25 LTS.

Collector selection comes down to latency budgets and infrastructure headroom, not trends. Start by using Unified GC logs and `jcmd` to separate TTSP delays, humongous fragmentation, and STW relocation pauses—then match G1GC or Generational ZGC to the workload you actually measured.

### References

{% linkpreview "https://openjdk.org/jeps/439" %}
{% linkpreview "https://openjdk.org/jeps/474" %}
{% linkpreview "https://openjdk.org/jeps/490" %}
{% linkpreview "https://docs.oracle.com/en/java/javase/21/gctuning/introduction-to-garbage-collection-tuning.html" %}
