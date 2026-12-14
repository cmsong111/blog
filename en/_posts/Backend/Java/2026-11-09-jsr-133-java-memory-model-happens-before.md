---
title: "Java Memory Model happens-before, barriers, and VarHandle"
description: "How JSR-133 prevents visibility and reordering bugs using happens-before rules, volatile barriers, final freeze actions, VarHandle modes, and jcstress."
date: 2026-11-09 09:00:00 +0900
tags: [java, jsr, concurrency, performance]
alt_url: /posts/jsr-133-java-memory-model-happens-before/
mermaid: true
---

> Concurrent Java code often passes local tests and then hangs or reads half-initialized state on multi-core servers because of visibility and instruction reordering. This note breaks down JSR-133's seven `happens-before` rules, the four `volatile` memory barriers, `final` freeze actions, `VarHandle` access modes, and `jcstress` verification so you can reason about thread safety without guessing.

> Examples target **Java 21** (JLS Chapter 17 and JEP 193 `VarHandle`). The memory-model rules follow JSR-133 and Doug Lea's JSR-133 Cookbook.
{: .prompt-info }

## 1. How visibility, atomicity, and reordering break concurrent code

Single-threaded Java programs follow as-if-serial semantics: the runtime can reorder instructions freely as long as the final result matches program order. Once two threads share a mutable field without synchronization, that illusion disappears. The optimizations that make CPUs and JIT compilers fast turn directly into intermittent production bugs across three dimensions: **visibility**, **atomicity**, and **instruction reordering**.

Consider a worker loop that polls a plain `boolean` flag until the main thread asks it to stop. On paper, the worker should exit after one second. Under HotSpot's C2 JIT compiler, the worker often spins forever.

```java
// src/main/java/com/example/jmm/VisibilityBugExample.java
package com.example.jmm;

public class VisibilityBugExample {

    private static boolean stopRequested = false;

    public static void main(String[] args) throws InterruptedException {
        Thread worker = new Thread(() -> {
            long count = 0;
            while (!stopRequested) {
                count++;
            }
            System.out.println("Worker stopped: " + count);
        });

        worker.start();
        Thread.sleep(1000);
        stopRequested = true; // No synchronization edge exists between this write and the worker loop.
        System.out.println("Stop requested.");
    }
}
```

Blaming "stale CPU caches" only tells half the story. Two independent layers cause this failure.

First, **hardware memory hierarchies are asymmetric**. Modern multi-core processors place per-core L1 and L2 caches in front of main memory, and they add **store buffers** and **invalidate queues** to hide cache-coherency latency. When Core 1 writes `stopRequested = true`, the write can sit in Core 1's store buffer before reaching shared memory or invalidating Core 2's cache line. Even after an invalidation message arrives, Core 2 may delay processing it and keep reading `false`.

Second, **the JIT compiler hoists loop reads and reorders instructions**. Inside the `while (!stopRequested)` loop, nothing modifies `stopRequested` and no synchronization boundary exists. Because the plain field access is a data race, the Java Memory Model allows C2 to optimize the loop under single-threaded rules. C2 can hoist the read out of the loop into `if (!stopRequested) { while (true) { count++; } }`. Once hoisted, the worker checks a CPU register forever, even if main memory eventually updates to `true`.

Visibility bugs also get tangled with **atomicity** and **reordering**. On 32-bit JVMs, a non-`volatile` write to a 64-bit `long` or `double` can split into two 32-bit writes, exposing a torn value to another thread (JLS §17.7). Even on 64-bit JVMs, compound operations like `count++` perform a read, an increment, and a write as three separate steps, so concurrent updates still lose increments. On top of that, compilers and out-of-order CPUs can reorder independent memory operations: one thread may write `a = 1; b = 2;` while another thread observes `b == 2` and `a == 0`. JSR-133 exists to give Java a portable contract that controls all three behaviors across every CPU architecture.

## 2. The seven happens-before rules and transitivity in JSR-133

The original Java 1.0 memory model left serious holes around `volatile` reordering and `final` field initialization, breaking idioms as common as double-checked locking. Java 5 replaced it with **JSR-133 (Java Memory Model and Thread Specification Revision)**, which still defines Chapter 17 of the Java Language Specification today.

Instead of forcing developers to reason about x86 store buffers or ARM64 cache coherency, JSR-133 defines a partial order called **`happens-before`**.

> If action A `happens-before` action B (`hb(A, B)`), every memory write performed by A is guaranteed to be visible to B, and A's effects appear to occur before B. If two threads access the same variable with at least one write and no `happens-before` path connects them, the program has a data race and its outcome is unspecified.
{: .prompt-info }

JLS §17.4.5 specifies seven core `happens-before` rules plus transitivity:

1. **Program order rule**: Within a single thread, each action `happens-before` every subsequent action in program order. Compilers and CPUs may still reorder operations as long as single-threaded behavior stays unchanged.
2. **Monitor lock rule**: Unlocking a monitor (exiting a `synchronized` block or method) `happens-before` every subsequent lock acquisition on that same monitor.
3. **Volatile variable rule**: A write to a `volatile` field `happens-before` every subsequent read of that same field in synchronization order.
4. **Thread start rule**: A call to `thread.start()` `happens-before` any action executed inside the newly started thread. State prepared before `start()` is safely visible to the child thread.
5. **Thread termination rule**: All actions inside a thread `happen-before` another thread successfully returns from `thread.join()` on it (or observes `thread.isAlive() == false`).
6. **Interruption rule**: A thread calling `thread.interrupt()` `happens-before` the target thread detecting the interrupt—either by throwing `InterruptedException` or by observing `isInterrupted()` or `Thread.interrupted()`.
7. **Finalizer rule**: The end of an object's constructor `happens-before` the start of its `finalize()` method. Java deprecated `finalize()` in Java 9 and marked it for removal in JEP 421, but the rule remains part of JLS §17.4.5.

What makes these seven rules practical is **transitivity**: if `hb(A, B)` and `hb(B, C)`, then `hb(A, C)`. You don't need to mark every shared field `volatile`. A writer can populate plain fields first and then publish a single `volatile` flag (often called piggybacking) so the reader sees every preceding write.

```mermaid
flowchart TD
    A["Thread 1: data = 42<br/>(plain write)"] -->|"1. Program order"| B["Thread 1: ready = true<br/>(volatile write)"]
    B -->|"2. Volatile rule"| C["Thread 2: ready == true<br/>(volatile read)"]
    C -->|"3. Program order"| D["Thread 2: read data<br/>(guaranteed 42)"]
```

In this sequence, `data` is an ordinary field, yet the chain `hb(A, B) → hb(B, C) → hb(C, D)` guarantees that Thread 2 reads `42` whenever it observes `ready == true`. Higher-level utilities in `java.util.concurrent`—including `ReentrantLock`, `CountDownLatch`, `CompletableFuture`, and `BlockingQueue`—build directly on these edges so handoffs like `put()` to `take()` or `countDown()` to `await()` establish full `happens-before` visibility. I covered those concurrency primitives separately in [JSR-166 java.util.concurrent and Flow architecture](/en/posts/jsr-166-java-util-concurrent-and-flow/).

## 3. The four volatile memory barriers and hardware costs

`happens-before` is a language-level contract. To enforce it on real silicon, the JVM and JIT compiler emit **memory barriers** (also called memory fences) into the instruction stream. A barrier does two jobs at once: it stops the compiler from moving instructions across the boundary, and it instructs the CPU to drain store buffers or apply cache invalidations before proceeding.

Doug Lea's JSR-133 Cookbook classifies memory barriers into four types based on the load and store pairs they separate:

| Barrier | Ordering pattern | Guarantee |
| :--- | :--- | :--- |
| **`LoadLoad`** | `Load1; LoadLoad; Load2` | Ensures `Load1` completes before `Load2` and any later loads begin |
| **`StoreStore`** | `Store1; StoreStore; Store2` | Flushes `Store1` so its data becomes visible to other cores before `Store2` commits |
| **`LoadStore`** | `Load1; LoadStore; Store2` | Ensures `Load1` completes before `Store2` becomes visible to other cores |
| **`StoreLoad`** | `Store1; StoreLoad; Load2` | Ensures `Store1` is visible to all cores before `Load2` executes (full fence, highest cost) |

Under JSR-133's conservative insertion strategy, the JVM wraps `volatile` writes and reads with barriers in the following order:

```mermaid
flowchart TD
    S1["Prior plain writes / reads"] --> B1["StoreStore barrier"]
    B1 --> VW["volatile write"]
    VW --> B2["StoreLoad barrier"]
    B2 --> VR["Subsequent volatile read"]
    VR --> B3["LoadLoad + LoadStore barriers"]
```

Each barrier protects a specific failure mode:
- **`StoreStore` before a `volatile` write**: Prevents ordinary writes made before the flag update (`data = 42`) from floating past the `volatile` write (`ready = true`).
- **`StoreLoad` after a `volatile` write**: Prevents a `volatile` write sitting in the store buffer from being bypassed by a subsequent `volatile` read. This is the most expensive barrier and subsumes the effects of the other three.
- **`LoadLoad` + `LoadStore` after a `volatile` read**: Prevents later ordinary reads (`data`) or writes from moving above the `volatile` read (`if (ready)`).

The actual runtime cost of these barriers depends heavily on CPU architecture:

- **x86-64 (Total Store Order / TSO)**: Hardware already forbids `LoadLoad`, `LoadStore`, and `StoreStore` reordering. The JIT compiler treats those three barriers as compiler-only scheduling fences and emits zero extra CPU instructions for them. Only `StoreLoad` requires an actual hardware fence—HotSpot typically emits `lock addl $0x0, (%rsp)` (cheaper than `mfence` on most x86 microarchitectures). As a result, `volatile` reads on x86-64 cost nearly the same as plain reads.
- **ARM64 / Apple Silicon / AWS Graviton (Weak Memory Model)**: Hardware aggressively reorders loads and stores. On ARM64, the JIT emits real ordering instructions such as `stlr` (store-release) for `volatile` writes, `ldar` (load-acquire) for `volatile` reads, or `dmb ish` fences. This hardware gap explains a classic production surprise: race-ridden code that runs cleanly on x86 developer laptops often starts failing as soon as you deploy it to ARM64 Graviton instances.

## 4. Choosing between volatile, synchronized, and atomic types

Adding `volatile` fixes the stop-flag bug, but it isn't a drop-in replacement for locks or atomic classes. Choosing the right primitive depends on how threads mutate shared state and whether multiple fields must stay consistent together.

| Mechanism | Visibility | Reordering guard | Compound atomicity | Blocking | Best fit |
| :--- | :---: | :---: | :---: | :---: | :--- |
| **`volatile`** | Yes | Yes | **No** | Non-blocking | Stop flags, single-writer / multi-reader immutable config snapshots |
| **`AtomicInteger` / `AtomicReference`** | Yes | Yes | **Yes** (single-variable CAS) | Lock-free | Request counters, state transitions via `compareAndSet`, sequence generators |
| **`LongAdder`** | Yes | Yes | **Yes** (striped cells) | Non-blocking | High-contention metrics and counters (`sum()` is eventually consistent) |
| **`synchronized` / `ReentrantLock`** | Yes | Yes | **Yes** (multi-field invariants) | Blocking | Critical sections updating related fields together |

The most common mistake is writing `count++` on a `volatile int`. In bytecode, `count++` compiles into three separate operations: read the field (`getfield`), add one (`iadd`), and write it back (`putfield`). Two threads can both read `10`, compute `11`, and write `11`, silently dropping one increment. `volatile` ensures each individual read and write sees fresh values, not that the three-step read-modify-write executes atomically.

Knowing **when not to use each primitive** saves more debugging time than memorizing their APIs:

- **When not to use `volatile`**: Avoid `volatile` whenever the new value depends on the previous value (`count++`, `enabled = !enabled`) or whenever two fields share an invariant (such as `min <= max`). Even if you mark both `min` and `max` as `volatile`, another thread can read between the two writes and observe an impossible state.
- **When not to use `Atomic*` CAS loops**: Under heavy write contention, `AtomicLong` forces dozens of cores to fight over a single cache line, spinning through repeated CAS failures. Switch to `LongAdder` for hot counters so threads update striped cells independently. Likewise, don't force multi-object updates into complex lock-free `AtomicReference` loops—the risk of subtle ABA bugs and unreadable retry logic rarely beats a clean `ReentrantLock`.
- **When to be careful with `synchronized`**: Never hold a monitor across network calls or slow disk I/O. On Java 21 LTS specifically, a virtual thread that blocks on I/O inside a `synchronized` block pins its carrier OS thread, shrinking throughput under load. Java 24 (JEP 491) removes this pinning limitation, but on Java 21 you should still use `ReentrantLock` around I/O-heavy critical sections. I covered this behavior in detail in [Java 21 virtual threads and carrier pinning](/en/posts/java-21-virtual-threads-carrier-pinning-guide/).

## 5. Safe publication with final freeze actions and double-checked locking

Beyond `volatile` and monitors, JSR-133 provides two safe-publication guarantees that show up constantly in backend services: **`final` field freeze semantics** and **`volatile`-backed double-checked locking (DCL)**.

Immutable objects can be shared across threads without any locking or `volatile` wrapper because of **JLS §17.5 (`final` field semantics)**. When an object's constructor finishes normally, the JVM executes a **freeze action** on its `final` fields. At the instruction level, the compiler inserts a `StoreStore` barrier between the `final` field writes and the constructor return. Any thread that later reads a reference to that object is guaranteed to see the initialized values of every `final` field—and the initial state of any object graph reachable through those `final` fields—even if the reference itself was published through a data race.

That guarantee breaks immediately if **`this` escapes before the constructor finishes**. Registering `this` with an event listener, storing `this` in a static registry, or starting a thread that captures `this` inside the constructor exposes the object before the freeze action runs. Another thread can then observe default values (`null`, `0`) for `final` fields that later change to their initialized values. Also remember that a `final` reference to a mutable collection (`final List<String> items = new ArrayList<>()`) only protects the state written before construction ends; later `items.add(...)` calls still require proper synchronization or defensive copies.

When you need lazy initialization without paying lock overhead on every call, double-checked locking pairs a fast-path check with a synchronized slow path:

```java
// src/main/java/com/example/jmm/LazySingleton.java
package com.example.jmm;

public final class LazySingleton {

    // Without volatile, allocation and constructor writes can reorder and expose a half-built instance.
    private static volatile LazySingleton instance;

    private final String configValue;
    private int retryLimit; // non-final field

    private LazySingleton() {
        this.configValue = "loaded-config";
        this.retryLimit = 3;
    }

    public static LazySingleton getInstance() {
        LazySingleton localRef = instance; // Read the volatile field only once on the fast path.
        if (localRef == null) {
            synchronized (LazySingleton.class) {
                localRef = instance;
                if (localRef == null) {
                    localRef = new LazySingleton();
                    instance = localRef; // StoreStore barrier publishes only after construction completes.
                }
            }
        }
        return localRef;
    }

    public String getConfigValue() {
        return configValue;
    }

    public int getRetryLimit() {
        return retryLimit;
    }
}
```

Here is why removing `volatile` from `instance` breaks DCL. At the machine level, `instance = new LazySingleton();` breaks into three steps:

1. Allocate heap memory for `LazySingleton`.
2. Run the constructor (`configValue = "loaded-config"`, `retryLimit = 3`).
3. Assign the memory address to the static `instance` field.

Without `volatile`, the compiler or CPU may reorder steps 2 and 3 because single-threaded execution can't tell the difference. If step 3 runs first, another thread calling `getInstance()` sees a non-null `localRef`, skips the `synchronized` block, and returns a **partially constructed object** whose `retryLimit` still reads `0` instead of `3`. Declaring `instance` as `volatile` inserts a `StoreStore` barrier before the publication write and a `LoadLoad` barrier after the fast-path read, blocking that reordering completely.

Notice also the `LazySingleton localRef = instance;` local variable. Reading `instance` into a local variable ensures the fast path performs only one `volatile` read instead of two (once for the `null` check and once for `return`). On ARM64, cutting that second `ldar` instruction avoids unnecessary barrier overhead on hot paths.

> If your lazy singleton takes no constructor arguments, prefer the **initialization-on-demand holder idiom** (`private static class Holder { static final LazySingleton INSTANCE = new LazySingleton(); }`) over DCL. Class initialization (JLS §12.4.2) handles thread safety inside the JVM without requiring a `volatile` read on every access. Reserve DCL for instance-level lazy fields or initialization that depends on runtime arguments.
{: .prompt-tip }

## 6. Four memory ordering modes in VarHandle

Before Java 9, tuning memory ordering finer than `volatile` forced library authors into internal `sun.misc.Unsafe` calls. Java 9 (JEP 193) introduced **`java.lang.invoke.VarHandle`**, bringing a standard four-tier memory-ordering spectrum—closely aligned with C++11 atomics—that powers modern `ConcurrentHashMap`, `ForkJoinPool`, and `AbstractQueuedSynchronizer` internals.

| Access mode | Core methods | Ordering guarantee | Typical use case |
| :--- | :--- | :--- | :--- |
| **Plain** | `get`, `set` | Same as ordinary field access (no cross-thread guarantees) | Thread-confined data or fields already guarded by a lock |
| **Opaque** | `getOpaque`, `setOpaque` | Program order, bitwise atomicity, and coherence for one variable; **reordering with other variables is allowed** | Standalone stop flags or diagnostic counters unrelated to other state |
| **Acquire / Release** | `getAcquire`, `setRelease` | Writes before `setRelease` become visible to reads after `getAcquire`; **omits `StoreLoad`** | Single-producer / single-consumer (SPSC) ring buffers and one-way publication |
| **Volatile** | `getVolatile`, `setVolatile` | Acquire/Release plus total global order across all volatile accesses (includes `StoreLoad`) | Mutual-exclusion protocols (Dekker/Peterson) requiring sequential consistency |

The practical performance difference lies between **Acquire/Release** and **Volatile**. `setRelease` enforces `LoadStore` and `StoreStore` before the write, skipping the costly `StoreLoad` full fence afterward. In a one-way handoff where a producer populates payload fields and publishes a flag with `setRelease`, while a consumer polls with `getAcquire` and then reads the payload, a `StoreLoad` barrier adds latency without adding safety. On ARM64, `setRelease` compiles directly to `stlr` and `getAcquire` to `ldar`, cutting overhead in tight polling loops.

```java
// src/main/java/com/example/jmm/VarHandlePublicationExample.java
package com.example.jmm;

import java.lang.invoke.MethodHandles;
import java.lang.invoke.VarHandle;

public class VarHandlePublicationExample {

    private static final VarHandle READY_HANDLE;

    static {
        try {
            READY_HANDLE = MethodHandles.lookup()
                .findVarHandle(VarHandlePublicationExample.class, "ready", boolean.class);
        } catch (ReflectiveOperationException e) {
            throw new ExceptionInInitializerError(e);
        }
    }

    private int payload;
    private boolean ready; // Plain field; ordering mode is chosen at each call site.

    public void publish(int value) {
        this.payload = value;
        // Release semantics prevent payload = value from moving after ready = true.
        READY_HANDLE.setRelease(this, true);
    }

    public int readIfReady() {
        // Acquire semantics ensure observing true makes the prior payload write visible.
        if ((boolean) READY_HANDLE.getAcquire(this)) {
            return this.payload;
        }
        return -1;
    }
}
```

Always store `VarHandle` instances in `static final` fields. HotSpot's C2 compiler only constant-folds and inlines `VarHandle` calls into raw machine instructions when the handle is a compile-time constant. In everyday Spring or backend application code, stick with `volatile`, `Atomic*`, and `java.util.concurrent` for readability. Reach for `VarHandle`'s Opaque or Acquire/Release modes only in low-level data structures or hot-path libraries where profiling proves `StoreLoad` barriers are an actual bottleneck.

## 7. Verifying memory-model bugs with jcstress and production checklist

Visibility and reordering bugs are notorious because **ordinary JUnit tests almost never catch them**. Adding a single `System.out.println` or logger call introduces an internal `synchronized` block that acts as an accidental memory barrier and masks the bug. On top of that, HotSpot runs code in the interpreter before tiered compilation promotes it to C1 and C2, so short unit tests rarely trigger loop hoisting or aggressive instruction scheduling. A hundred green test runs prove nothing about data-race freedom.

OpenJDK's **`jcstress` (Java Concurrency Stress)** harness solves this testing gap. It pins multiple actor threads to separate physical CPU cores, varies memory layout to change cache-line alignment, and runs millions of iterations across interpreter, C1, and C2 compiler modes. Each observed outcome is categorized as `ACCEPTABLE`, `ACCEPTABLE_INTERESTING`, or `FORBIDDEN`.

```java
// src/jcstress/java/com/example/jmm/ReorderingStressTest.java
package com.example.jmm;

import org.openjdk.jcstress.annotations.*;
import org.openjdk.jcstress.infra.results.II_Result;

@JCStressTest
@Outcome(id = "0, 1", expect = Expect.ACCEPTABLE, desc = "actor2 completed first")
@Outcome(id = "1, 0", expect = Expect.ACCEPTABLE, desc = "actor1 completed first")
@Outcome(id = "1, 1", expect = Expect.ACCEPTABLE, desc = "both writes visible to each other")
@Outcome(id = "0, 0", expect = Expect.ACCEPTABLE_INTERESTING, desc = "StoreLoad reordering observed without volatile")
@State
public class ReorderingStressTest {

    int x;
    int y;

    @Actor
    public void actor1(II_Result r) {
        x = 1;
        r.r1 = y;
    }

    @Actor
    public void actor2(II_Result r) {
        y = 1;
        r.r2 = x;
    }
}
```

This classic test demonstrates Store-Load reordering. Intuitively, both actors write `1` before reading the other variable, so `(0, 0)` looks impossible. With plain fields, however, even x86-64 CPUs buffer `x = 1` and `y = 1` in per-core store buffers while executing `r.r1 = y` and `r.r2 = x` early, producing `(0, 0)` reliably under `jcstress`. Marking `x` and `y` as `volatile` inserts `StoreLoad` barriers and eliminates `(0, 0)` completely—turning any `(0, 0)` sighting into a `FORBIDDEN` violation.

> You don't need `jcstress` on standard CRUD services. Reserve it for custom caches, lock-free queues, or `VarHandle`-based state machines where correctness depends directly on JMM ordering. Running those suites on multi-core CI runners (ideally including ARM64) catches reordering bugs that manual code review misses.
{: .prompt-warning }

Before shipping concurrent Java code, run through these five checks to verify that your `happens-before` paths actually hold:

1. **Trace every cross-thread edge**: For any mutable field accessed by multiple threads with at least one writer, name the exact `happens-before` mechanism (`volatile`, monitor lock, `Atomic*`, or `java.util.concurrent` handoff) connecting the write to every read.
2. **Separate compound updates and multi-field invariants**: Never run `++`, `+=`, or check-then-act logic on a `volatile` field, and never split coupled fields into independent `volatile` variables.
3. **Keep `this` inside the constructor**: If callers rely on `final` field freeze semantics, verify that the constructor never leaks `this` to listeners, static registries, or newly started threads.
4. **Pair stop flags with real cancellation**: A `volatile` stop flag won't wake a worker blocked on socket I/O or `BlockingQueue.take()`. Combine it with `Thread.interrupt()` or closing the underlying channel.
5. **Judge correctness by JLS §17.4.5, not x86 test runs**: Passing tests on an x86 laptop doesn't mean the code is race-free on ARM64 servers. Rely on the JMM specification, not observed timing.

### References

{% linkpreview "https://docs.oracle.com/javase/specs/jls/se21/html/jls-17.html" %}

{% linkpreview "https://gee.cs.oswego.edu/dl/jmm/cookbook.html" %}

{% linkpreview "https://openjdk.org/jeps/193" %}

{% linkpreview "https://github.com/openjdk/jcstress" %}
