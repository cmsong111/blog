---
title: "JVM runtime memory areas, OOM types, and container sizing"
description: "Map HotSpot JVM heap and native memory, diagnose five OutOfMemoryError types with NMT, reduce heap size with Java 25 JEP 519, and size Docker containers."
date: 2024-12-09 12:00:00 +0900
tags: [java, performance, troubleshooting, docker]
alt_url: /posts/jvm-runtime-memory-areas-and-oom-types/
mermaid: true
chart: true
---

> Setting an 800MB heap inside a 1GB Docker container often ends in `OOMKilled (137)` with no Java exception in the logs because of native memory outside the heap. This post maps HotSpot JVM runtime memory areas, explains Java 25 Compact Object Headers (JEP 519), breaks down five `OutOfMemoryError` types with NMT commands, and outlines container heap sizing rules.

> Updated for **Java 21 LTS** and **Java 25 LTS (Eclipse Temurin / OpenJDK HotSpot JVM)** on **Linux cgroup v2 / Docker**, including Compact Object Headers (JEP 519), which graduated to a product feature in Java 25.
{: .prompt-info }

## 1. HotSpot JVM runtime memory layout

Debugging JVM memory issues starts with separating what the garbage collector manages from what the OS allocates outside the heap. When a dashboard shows heap usage sitting at 50% right before a container restarts, the cause is almost always native memory missing from that graph.

Inside the **Heap**, HotSpot stores every object instance and array created with `new`. Generational collectors—G1GC, Parallel GC, and Generational ZGC—split the heap into **Young Generation** and **Old Generation**. Each thread claims a private slice of Eden called a **TLAB (Thread-Local Allocation Buffer)** for lock-free allocation. Objects surviving Minor GC move between Survivor spaces (S0 and S1) before promotion to Old Generation. Below roughly 32GB of heap on 64-bit JVMs, **Compressed OOPs (`+UseCompressedOops`)** is enabled by default, packing object references into 4 bytes instead of 8.

Outside the heap, **Non-Heap and Native regions** directly consume physical RAM (RSS):

- **Metaspace**: Replaced PermGen in Java 8 and holds class metadata and method bytecode in native memory. Without `-XX:MaxMetaspaceSize`, it expands until OS memory runs out.
- **Thread Stacks**: Each Java platform thread maps to an OS thread with its own call stack. On Linux x86_64, `-Xss` defaults to 1MB, so hundreds of threads accumulate significant committed stack pages.
- **Code Cache**: Stores JIT-compiled native machine code (C1 and C2) across three segments since Java 9—`non-nmethods`, `profiled nmethods`, and `non-profiled nmethods`—capped at 240MB by default with tiered compilation.
- **Direct ByteBuffers (Off-Heap)**: NIO `ByteBuffer.allocateDirect()` and Netty pooled direct buffers call `Unsafe.allocateMemory()` directly, avoiding extra copies between user space and kernel socket buffers.
- **GC internals and JVM native overhead**: G1GC Card Tables, Remembered Sets (RSets), marking bitmaps, and symbol tables commonly add 10% to 20% of heap size in native memory.

```mermaid
flowchart TD
    RSS["Total Container RSS (cgroup v2 memory.max)"] --> HEAP["Heap (Young Eden/S0/S1 + Old)"]
    RSS --> META["Metaspace (class metadata)"]
    RSS --> STACK["Thread Stacks (threads x committed stack)"]
    RSS --> DIRECT["Code Cache & Direct ByteBuffers"]
    RSS --> NATIVE["GC internals (RSet/Card Table) & JVM native"]
```

To the Linux kernel, the JVM is a standard process mapping virtual pages onto 4KB physical frames. For the underlying page-fault behavior, see [my note on process context switching and virtual memory](/en/posts/process-thread-context-switching-and-virtual-memory/).

## 2. Why an 800MB heap triggers OOMKilled (137) in a 1GB container

Giving a 1GB container (`--memory=1g` or Kubernetes `limits.memory: 1Gi`) `-Xmx800m` is a classic production trap. The service boots cleanly, passes health checks, and then dies under real traffic with **Exit Code 137 (`OOMKilled`)** and zero Java error logs.

The failure happens because **HotSpot and the Linux kernel watch different ceilings**. HotSpot throws `OutOfMemoryError` only when an internal pool crosses its flag (`-Xmx` or `-XX:MaxMetaspaceSize`). Linux's OOM Killer enforces cgroup v2 `memory.max` against the process group's **total resident footprint** (anonymous RSS plus non-reclaimable kernel and slab memory):

- `Total RSS ≈ Heap + Metaspace + (Committed Stack per Thread × Thread Count) + Code Cache + Direct ByteBuffers + GC & JVM native`

Take a Spring Boot API using its 800MB heap under load alongside 120MB of Metaspace, 80MB of Code Cache, 80MB of G1GC overhead, 64MB of Direct Buffers, and 60MB of committed stacks across 150 threads (roughly 400KB touched per thread). Those six buckets reach **1,204MB**. Even while the heap stays under `-Xmx800m`, crossing the 1,024MB container cap triggers an immediate `SIGKILL (9)` from the kernel (`128 + 9 = 137`). Because a process can't trap `SIGKILL`, neither shutdown hooks nor OOM heap dumps ever run.

```json
{
  "type": "doughnut",
  "data": {
    "labels": [
      "Heap (800MB)",
      "Metaspace (120MB)",
      "Code Cache (80MB)",
      "G1GC Overhead (80MB)",
      "Direct Buffer (64MB)",
      "Thread Stacks (60MB)"
    ],
    "datasets": [
      {
        "label": "Memory Footprint (MB)",
        "data": [800, 120, 80, 80, 64, 60]
      }
    ]
  },
  "options": {
    "plugins": {
      "title": {
        "display": true,
        "text": "1,204MB total RSS breakdown with -Xmx800m in a 1GB container"
      }
    }
  }
}
```
{: .chart-js }

Distinguishing **Reserved**, **Committed**, and **RSS** clarifies why this hits at peak load. `mmap` reserves virtual address space (`Reserved`) without touching RAM; marking pages usable makes them `Committed`; physical RAM (`RSS`) is only backed when a thread accesses a 4KB page and triggers a page fault. That lazy mapping explains why 150 `-Xss1m` threads hold 60MB at idle and spike sharply when deep call stacks arrive under load. When you want to confirm whether the kernel actually killed a container, check `/sys/fs/cgroup/memory.events` for a non-zero `oom_kill` counter or run `kubectl describe pod` to look for `Last State: Terminated (Reason: OOMKilled, Exit Code: 137)`. Comparing `/sys/fs/cgroup/memory.current` against `memory.max` during a load test shows how close total RSS sits to the hard ceiling before production traffic ever hits.

## 3. Reducing heap footprint with Java 25 Compact Object Headers (JEP 519)

Capping non-heap pools stops silent kernel kills, while shrinking object overhead lets more data fit inside the heap itself. First shipped experimentally in Java 24 (JEP 450), **Compact Object Headers became a product feature in Java 25 LTS (JEP 519)** and cuts heap usage with a single flag and zero code changes.

Traditionally, every 64-bit HotSpot object carries an 8-byte **Mark Word** (hash code, GC age, lock state) plus a **Klass Pointer**. With default Compressed Class Pointers (`+UseCompressedClassPointers`), the header takes **12 bytes** (16 bytes uncompressed). Turning on `-XX:+UseCompactObjectHeaders` in Java 25 merges the Mark Word, a 22-bit compressed class pointer, GC age, and lock bits into a **single 8-byte (64-bit) header**. Unlike Java 24, `-XX:+UnlockExperimentalVMOptions` is no longer needed, though the flag remains opt-in.

| Object header mode | JDK version & flag | Header size | 8B-field object | 4B-field object | Notes |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Standard 64-bit (uncompressed) | `-XX:-UseCompressedClassPointers` | 16B | 24B | 24B | Heaps above 32GB |
| Compressed class pointers (default) | Java 8–25 default (`+UseCompressedClassPointers`) | 12B | 24B (4B padding) | 16B (0B padding) | 8-byte alignment |
| Compact Object Headers | **Java 25 LTS** `-XX:+UseCompactObjectHeaders` | **8B** | **16B (33% smaller)** | 16B (4B padding) | JEP 519 product feature (opt-in) |

Actual savings depend on **8-byte object alignment (`ObjectAlignmentInBytes=8`)**. An object with 8 bytes of fields shrinks from `12 + 8 + 4 (padding) = 24B` to `8 + 8 = 16B`—a 33% drop—whereas an object with 4 bytes of fields stays 16B either way (`12 + 4` vs. `8 + 4 + 4`). Services heavy on small DTOs, `HashMap$Node` entries, and `String` instances see the largest reduction.

OpenJDK's JEP 519 and SPECjbb2015 benchmarks report **10% to 22% lower heap usage** and **5% to 8% lower CPU time** thanks to denser CPU cache lines and fewer GC cycles. In practice, fitting more live objects inside the same heap also reduces Minor GC frequency and trims tail latency on allocation-heavy REST APIs. Before enabling it in production, verify two limits: the 22-bit class pointer caps compressed class space (plenty for normal services, though platforms generating millions of dynamic classes should test it), and older APM agents or native profilers reading raw header offsets need Java 25–compatible updates first. You can confirm the flag is active at runtime by running `jcmd <pid> VM.flags` and verifying `+UseCompactObjectHeaders` appears in the output.

## 4. Five OutOfMemoryError types: causes, triggers, and fixes

Unlike a silent kernel OOMKill, crossing a JVM limit throws an `OutOfMemoryError` whose detail message points directly to the failing pool.

| OOM detail message | Memory area | Common cause | First diagnostic & fix |
| :--- | :--- | :--- | :--- |
| `Java heap space` | Heap | Unbounded caches, full-table JPA loads, small heap | Inspect heap dump Dominator Tree, paginate, tune `-Xmx` |
| `Metaspace` | Native (Metaspace) | Dynamic proxy churn, classloader leaks | Run `jcmd VM.classloaders`, cap `MaxMetaspaceSize` |
| `Direct buffer memory` | Direct ByteBuffer | Unreleased Netty `ByteBuf`, slow GC `Cleaner` | Audit `release()`, tune `MaxDirectMemorySize` |
| `unable to create native thread` | OS threads / Native | Unbounded pools, `nproc`/`pids.max`/RAM limit | Bound pools, trim `-Xss`, or use Virtual Threads |
| `GC overhead limit exceeded` | Heap / GC | >98% time in GC reclaiming <2% of heap | Treat as heap exhaustion/leak; dump and fix retention |

- **`Java heap space`**: Fired when Full GC cannot free space for a new allocation. Unbounded `static` maps and JPA `findAll()` bulk loads are common culprits. Bumping `-Xmx` only delays a leak; inspect the Dominator Tree in Eclipse MAT to find what retains the graph.
- **`Metaspace`**: Triggered by repeated CGLIB/ByteBuddy proxy creation or Groovy/SpEL script compilation under leaking classloaders. Watch `jcmd <pid> VM.classloaders` to confirm whether classloader counts climb steadily.
- **`Direct buffer memory`**: Happens in Spring WebFlux, Lettuce, or gRPC when `ByteBuf` calls miss `ReferenceCountUtil.release()`, or when infrequent Old Gen GC delays `Cleaner` reclamation. Enable `-Dio.netty.leakDetection.level=paranoid` in staging to log exact allocation stack traces.
- **`unable to create native thread`**: Raised when `pthread_create()` fails due to exhausted native RAM or OS caps (`ulimit -u`, cgroup `pids.max`, `vm.max_map_count`). Replace `Executors.newCachedThreadPool()` with bounded pools, trim `-Xss`, or move I/O-bound workloads to Java 21+ Virtual Threads.
- **`GC overhead limit exceeded`**: A guardrail signaling near-total heap exhaustion. Don't turn it off with `-XX:-UseGCOverheadLimit`—`Java heap space` will follow right behind it. For collector pause and throughput trade-offs, see [my post on G1GC vs. Generational ZGC](/en/posts/jvm-garbage-collection-g1gc-vs-generational-zgc/).

You can test both OOM triggers and your heap dump path safely in staging with this minimal reproducer:

```java
// OomReproducer.java (minimal Java 21 / 25 verification snippet)
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.List;

public class OomReproducer {
    public static void main(String[] args) {
        String mode = args.length > 0 ? args[0] : "direct";

        if ("direct".equals(mode)) {
            // Run: java -Xmx64m -XX:MaxDirectMemorySize=16m OomReproducer direct
            List<ByteBuffer> buffers = new ArrayList<>();
            while (true) {
                buffers.add(ByteBuffer.allocateDirect(1024 * 1024)); // 1MB off-heap per iteration
            }
        } else if ("heap".equals(mode)) {
            // Run: java -Xmx64m -XX:+HeapDumpOnOutOfMemoryError -XX:HeapDumpPath=/tmp/heap.hprof OomReproducer heap
            List<byte[]> chunks = new ArrayList<>();
            while (true) {
                chunks.add(new byte[1024 * 1024]); // 1MB on-heap per iteration
            }
        }
    }
}
```

## 5. Practical diagnosis with NMT, jcmd, and jmap

When container RSS climbs while heap usage stays flat, measure which native bucket is growing with **Native Memory Tracking (NMT)**. Enable it at startup via `-XX:NativeMemoryTracking=summary` (it cannot be toggled at runtime). `summary` mode adds roughly 1% to 2% overhead, making it safe for production; save `detail` mode (5% to 10% overhead) for staging or a single canary pod after confirming a leak.

```bash
# 1. Boot with NMT summary, automatic OOM heap dump, and fast exit
java -XX:NativeMemoryTracking=summary \
  -XX:+HeapDumpOnOutOfMemoryError \
  -XX:HeapDumpPath=/var/log/jvm/heapdump.hprof \
  -XX:+ExitOnOutOfMemoryError \
  -jar app.jar

# 2. Check current reserved and committed memory per region (MB)
jcmd <pid> VM.native_memory summary scale=MB

# 3. Capture a baseline after warm-up, then diff 15-30 minutes later
jcmd <pid> VM.native_memory baseline
jcmd <pid> VM.native_memory summary.diff scale=MB

# 4. Capture a live heap dump manually (triggers STW; drain traffic first)
jcmd <pid> GC.heap_dump /var/log/jvm/live-heap.hprof
jmap -dump:live,format=b,file=/var/log/jvm/live-heap.hprof <pid>
```

Watch the signed `+` deltas next to `committed` in `summary.diff`:

```text
Native Memory Tracking:

Total: reserved=2412MB +14MB, committed=1186MB +92MB

-                 Java Heap (reserved=1280MB, committed=1280MB)
-                     Class (reserved=264MB +2MB, committed=118MB +14MB)
-                    Thread (reserved=156MB +12MB, committed=68MB +11MB)
-                      Code (reserved=248MB, committed=84MB +3MB)
-                        GC (reserved=142MB, committed=96MB +2MB)
-                     Other (reserved=192MB +62MB, committed=192MB +62MB)
```

Growth in `Class` signals proxy or classloader leaks, `Thread` points to unclosed pools, and `Other` or `Internal` flags Direct ByteBuffer leaks. When `summary.diff` confirms a steady native climb in one of those buckets, switch a single canary or staging instance to `-XX:NativeMemoryTracking=detail` and run `jcmd <pid> VM.native_memory detail.diff scale=MB` to print the exact C++ call sites responsible for the growth. Remember NMT's **blind spot**: it only tracks HotSpot's own allocators (`os::malloc`, `mmap`). If container RSS hits 1.8GB while NMT `Total committed` stays at 1.1GB, the 700MB gap comes from outside JVM tracking—JNI libraries (RocksDB, Snappy, Zstd), unclosed `Deflater`/`Inflater` streams, or `glibc` malloc arena fragmentation—so inspect `pmap -x <pid>` for stacked 64MB anonymous blocks. Also note that `jcmd GC.heap_dump` and `jmap -dump:live` trigger a **long Stop-The-World pause**: always drain traffic from the pod first and verify free disk space exceeds `-Xmx`.

## 6. Sizing container heaps and choosing JVM flags

Since Java 11 (including Java 21 and 25 LTS), `-XX:+UseContainerSupport` is enabled by default and reads cgroup v2 `memory.max` automatically. The safest approach is **subtract-first budgeting**: deduct a fixed non-heap baseline (350MB to 512MB for Spring Boot) from the container limit, then assign the rest to the heap.

| Container limit | Non-heap headroom | Recommended heap | Flag strategy | Notes |
| :--- | :--- | :--- | :--- | :--- |
| **512MB** | ~256MB | 192–256MB | Fixed `-Xms224m -Xmx224m` | Minimal Spring Boot / light workers |
| **1GB** | 400–512MB | 512MB | Fixed `-Xms512m -Xmx512m` (or `50.0%`) | Avoid `MaxRAMPercentage=70.0` here |
| **2GB** | 650–750MB | ~1.3GB | `Initial/MaxRAMPercentage=65.0` | Standard Spring Boot API baseline |
| **4GB** | 1.0–1.2GB | ~2.8GB | `Initial/MaxRAMPercentage=70.0` | Non-heap share shrinks; percentages fit well |
| **8GB+** | 1.6–2.0GB | 6.0GB+ | `Initial/MaxRAMPercentage=75.0` | Verify G1GC RSet and Direct Buffers with NMT |

Know **when not to use `-XX:MaxRAMPercentage`**. First, skip high percentages like `70.0` on **small containers (1GB or less)**: leaving 308MB for Metaspace, Code Cache, stacks, and GC invites constant `OOMKilled` crashes. Second, avoid high heap ratios on **off-heap-heavy workloads** like Netty streaming gateways, gRPC proxies, or Kafka Streams with RocksDB; reserve 40% to 50% for native memory first. Third, if sidecar binaries share the same container, pin an explicit `-Xmx` so the JVM doesn't assume it owns the entire cgroup limit.

Here is a production Dockerfile baseline for **Eclipse Temurin Java 25 LTS** on a **2GB container**:

```dockerfile
# Dockerfile (Eclipse Temurin Java 25 LTS / recommended baseline for a 2GB container)
FROM eclipse-temurin:25-jre-noble
WORKDIR /app
COPY build/libs/app.jar app.jar

ENV MALLOC_ARENA_MAX=2
ENV JAVA_OPTS="\
  -XX:InitialRAMPercentage=65.0 \
  -XX:MaxRAMPercentage=65.0 \
  -XX:+UseCompactObjectHeaders \
  -XX:MaxMetaspaceSize=256m \
  -XX:MaxDirectMemorySize=128m \
  -XX:ReservedCodeCacheSize=128m \
  -XX:NativeMemoryTracking=summary \
  -XX:+HeapDumpOnOutOfMemoryError \
  -XX:HeapDumpPath=/var/log/jvm/heapdump.hprof \
  -XX:+ExitOnOutOfMemoryError"

ENTRYPOINT ["sh", "-c", "exec java $JAVA_OPTS -jar /app/app.jar"]
```

`exec java` makes the JVM PID 1 so `SIGTERM` reaches it directly, while explicit non-heap caps force descriptive JVM exceptions and heap dumps before the kernel kills the container silently. If you are still on Java 21 LTS rather than Java 25 LTS, swap the base image to `eclipse-temurin:21-jre-jammy` (or `21-jre-noble`) and remove `-XX:+UseCompactObjectHeaders`; every other sizing, NMT, and OOM flag in the snippet works identically.

## 7. Production memory pitfalls and deployment checklist

> Leaving initial heap unpinned or omitting `MaxDirectMemorySize` and `ExitOnOutOfMemoryError` makes containers look healthy at idle, then crash repeatedly with `OOMKilled` at peak traffic—or stay alive in a zombie state failing requests while passing health checks.
{: .prompt-warning }

Four pitfalls account for most container JVM memory incidents:

First, **leaving initial heap below max heap (`-Xms < -Xmx` or `InitialRAMPercentage < MaxRAMPercentage`)**. A low initial heap hides overcommitted budgets until peak traffic arrives, adding heap-resizing and page-fault latency right under load. In single-purpose containers, pin initial and max heap to the same value so sizing errors fail fast at startup.

Second, **omitting `-XX:MaxDirectMemorySize`**. When unset, HotSpot defaults the direct memory ceiling to **`-Xmx`**, letting a 2GB container with a 1.3GB heap allocate another 1.3GB off-heap. Always cap it explicitly (`128m` to `256m` for typical Netty/NIO services).

Third, **Linux `glibc` malloc arena fragmentation**. In multi-threaded containers, `glibc` allocates up to `8 × CPU cores` 64MB arenas that rarely return fragmented pages to the OS, driving RSS upward invisibly to NMT. Setting `ENV MALLOC_ARENA_MAX=2` or preloading `jemalloc` curbs this drift.

Fourth, **ephemeral dump paths and missing `-XX:+ExitOnOutOfMemoryError`**. Writing `.hprof` files to container overlayfs loses the evidence on pod restart (or fills node disk). Mount a bounded persistent volume for dumps, and add `-XX:+ExitOnOutOfMemoryError` so a single-thread OOM triggers a clean restart instead of leaving a broken JVM serving errors.

Run through these five checks before deploying:

- [ ] Did you subtract a fixed non-heap baseline (350–512MB) before setting `-Xmx` or `MaxRAMPercentage`?
- [ ] Are `InitialRAMPercentage` and `MaxRAMPercentage` (or `-Xms` and `-Xmx`) pinned identically in dedicated containers?
- [ ] Are `MaxMetaspaceSize`, `MaxDirectMemorySize`, and `ReservedCodeCacheSize` explicitly capped?
- [ ] Did you enable `-XX:NativeMemoryTracking=summary` and compare `jcmd VM.native_memory summary.diff` against container RSS under load?
- [ ] Are persistent-volume `HeapDumpOnOutOfMemoryError`, `ExitOnOutOfMemoryError`, and—on Java 25 LTS—`-XX:+UseCompactObjectHeaders` verified in staging?

### References

{% linkpreview "https://openjdk.org/jeps/519" %}

{% linkpreview "https://docs.oracle.com/en/java/javase/25/vm/native-memory-tracking.html" %}

{% linkpreview "https://docs.oracle.com/en/java/javase/25/docs/specs/man/java.html" %}
