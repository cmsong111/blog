---
title: "JSR-166 java.util.concurrent internals and Flow backpressure"
description: "Explore JSR-166 CAS and AQS queues, ConcurrentHashMap bin locks, ThreadPoolExecutor traps, ForkJoinPool carriers, CompletableFuture, and Flow backpressure."
date: 2026-11-10 09:00:00 +0900
tags: [java, jsr, concurrency, async, reactive]
alt_url: /posts/jsr-166-java-util-concurrent-and-flow/
mermaid: true
---

> Java services rarely manage raw `Thread` instances directly; they rely on locks, concurrent collections, executors, and async pipelines from `java.util.concurrent`. This post breaks down JSR-166 from CAS and AQS queues to `ConcurrentHashMap`, `ThreadPoolExecutor`, `ForkJoinPool` virtual-thread carriers, `CompletableFuture`, and JEP 266 `Flow` backpressure.

> All API behavior and code examples target **Java 21 LTS**, with each feature's introducing Java release and JSR or JEP noted in context.
{: .prompt-info }

---

## 1. JSR-166 design principles and evolution from Java 5 to Java 21

Before Java 5, writing concurrent Java code meant spawning `Thread` instances by hand and coordinating shared state with `synchronized` blocks, `Object.wait()`, and `notifyAll()`. That model broke down under production server load for two reasons. First, task logic was tightly coupled to thread creation, forcing teams to either spawn a thread per request or maintain brittle custom thread pools. Second, `synchronized` gave callers no way to interrupt a waiting thread, set a lock acquisition timeout, tune fairness, or separate concurrent readers from exclusive writers.

Where [JSR-133 (the Java Memory Model)](/en/posts/jsr-133-java-memory-model-happens-before/) defines low-level visibility and `happens-before` ordering rules, **JSR-166 (`java.util.concurrent`)**—led by Doug Lea—builds practical, composable concurrency primitives on top of those rules. Three design principles run through the entire package. First, decouple *what* runs (`Runnable`, `Callable`) from *how and where* it runs (`Executor`, `ExecutorService`). Second, minimize OS mutex contention by favoring non-blocking compare-and-swap (CAS) operations and fine-grained locking. Third, encapsulate tricky thread coordination patterns—barriers, latches, bounded queues, and concurrent maps—into tested standard building blocks.

JSR-166 didn't stop at Java 5. Through JSR-166y in Java 7, JSR-166e in Java 8, JEP 266 in Java 9, and Virtual Threads (JEP 444) in Java 21, the JDK expanded its concurrency model without breaking the original `ExecutorService` contract.

```mermaid
flowchart TD
    J5["Java 5 (JSR-166)<br/>ExecutorService, AQS, CHM"] --> J7["Java 7 (JSR-166y)<br/>ForkJoinPool Work-Stealing"]
    J7 --> J8["Java 8 (JSR-166e)<br/>CompletableFuture, StampedLock"]
    J8 --> J9["Java 9 (JEP 266)<br/>Flow API (Reactive Streams)"]
    J9 --> J21["Java 21 (JEP 444)<br/>Virtual Threads Executor"]
```

Each release targeted a specific bottleneck in server-side Java workloads:

| Release | Spec / JEP | Core APIs | Production problem solved |
| :--- | :--- | :--- | :--- |
| **Java 5** | JSR-166 | `ExecutorService`, `ReentrantLock`, `ConcurrentHashMap`, `Atomic*` | Controlled thread reuse, lock-free atomics, and fine-grained concurrent data structures |
| **Java 7** | JSR-166y | `ForkJoinPool`, `RecursiveTask`, `Phaser` | Balanced uneven CPU-bound divide-and-conquer workloads via work stealing |
| **Java 8** | JSR-166e | `CompletableFuture`, `StampedLock`, `LongAdder` | Non-blocking async composition, optimistic reads, and striped high-contention counters |
| **Java 9** | JEP 266 | `java.util.concurrent.Flow`, `SubmissionPublisher` | Standardized demand-driven backpressure between fast producers and slow consumers |
| **Java 21** | JEP 444 | `Executors.newVirtualThreadPerTaskExecutor()` | Scaled blocking I/O concurrency while keeping the familiar `ExecutorService` contract |

Java 21 Virtual Threads fit into existing Spring and JDBC codebases largely because Java 5 separated task submission from thread scheduling behind `ExecutorService`. Callers still submit `Runnable` or `Callable` tasks; only the executor decides whether a task runs on a fixed pool of OS threads or a lightweight virtual thread. Keeping the same interface, however, doesn't mean the runtime costs or failure modes are identical. The sections below walk through each layer's internals and the traps that show up in production.

---

## 2. CAS and the CLH wait queue inside AbstractQueuedSynchronizer

The performance foundation of `java.util.concurrent` is **Compare-And-Swap (CAS)**. Classes such as `AtomicInteger` and `AtomicReference` update a value without acquiring a monitor lock: they check whether the current memory value matches an expected value, and only swap in the new value if it still matches. Since Java 9, `VarHandle` (replacing internal `sun.misc.Unsafe` calls) compiles these operations down to a single CPU atomic instruction—`LOCK CMPXCHG` on x86, or `LDXR`/`STXR` and LSE `CASAL` on ARM. Under low contention, threads pass straight through in user space without paying for a kernel-mode context switch.

CAS comes with two well-known limits. First is the **ABA problem**: if another thread changes a value from `A` to `B` and back to `A`, a plain CAS check sees `A` and assumes nothing changed. When that matters, `AtomicStampedReference` pairs the reference with an integer version stamp. Second, under heavy write contention across dozens of cores, repeated CAS retries on a single `AtomicLong` create cache-line bouncing across CPU cores. Java 8 introduced `LongAdder` to solve this by spreading updates across a `base` field and a striped `Cell[]` array indexed by thread hash, summing the cells only when `sum()` is called.

When threads genuinely need to block and wait—such as holding an exclusive lock or waiting for permits—JSR-166 delegates the machinery to **`AbstractQueuedSynchronizer` (AQS)**. `ReentrantLock`, `Semaphore`, `CountDownLatch`, and `ReentrantReadWriteLock` all embed a private `Sync` subclass extending AQS, differing only in how they interpret a single `volatile int state` field:

- `ReentrantLock`: `state == 0` means unlocked; `>= 1` tracks the reentrant hold count.
- `Semaphore`: `state` holds the number of remaining permits.
- `CountDownLatch`: `state` counts down to `0`, releasing all waiting threads once it hits zero.
- `ReentrantReadWriteLock`: splits the 32-bit `state` into the upper 16 bits (shared read holds) and lower 16 bits (exclusive write reentrancy).

Inside AQS, failed `tryAcquire()` attempts don't spin indefinitely. Instead, AQS wraps the waiting thread in a `Node`, appends it via CAS to the `tail` of a **CLH-variant doubly linked FIFO queue**, and parks the thread with `LockSupport.park()`. The thread enters `WAITING` state and consumes no CPU. When the lock holder calls `release()`, AQS updates `state` and invokes `LockSupport.unpark()` on the next active node in the queue.

```java
// src/main/java/com/example/concurrency/AqsFairnessDemo.java
package com.example.concurrency;

import java.util.concurrent.TimeUnit;
import java.util.concurrent.locks.ReentrantLock;

public class AqsFairnessDemo {

    // Nonfair mode (default: false) allows newly arriving threads to barge ahead
    // of waking waiters, improving overall throughput.
    // Fair mode (true) checks hasQueuedPredecessors() and enforces strict FIFO order.
    private final ReentrantLock lock = new ReentrantLock(false);

    public boolean tryUpdateWithTimeout(Runnable criticalSection, long timeoutMs)
            throws InterruptedException {
        // Unlike synchronized, ReentrantLock supports timed and interruptible waits.
        if (!lock.tryLock(timeoutMs, TimeUnit.MILLISECONDS)) {
            return false;
        }
        try {
            criticalSection.run();
            return true;
        } finally {
            // Always unlock in finally so exceptions never leak the lock.
            lock.unlock();
        }
    }
}
```

`ReentrantLock` defaults to **nonfair** mode for throughput. In fair mode, when a thread releases the lock, the lock sits idle while the OS scheduler wakes the head thread from `LockSupport.unpark()`. In nonfair mode, a running thread arriving at that exact moment can grab the lock via CAS (barging), finish its short critical section, and release it before the parked thread even resumes. Stick with nonfair mode unless you actually observe thread starvation or need tight tail-latency bounds on lock wait times.

---

## 3. ConcurrentHashMap internals: Node array, CAS, and bin locks

Legacy `Hashtable` and `Collections.synchronizedMap()` guard every read and write with a single map-wide monitor lock, turning any shared map into a serial bottleneck. Java 5's `ConcurrentHashMap` improved on this by partitioning the map into 16 `Segment` objects (each extending `ReentrantLock`), but write concurrency capped out at the segment count and memory overhead was high.

**Java 8 discarded `Segment` entirely and rebuilt `ConcurrentHashMap` around a flat `Node<K, V>[] table` array using CAS and per-bin locks.** Three execution paths define its behavior:

1. **Reads (`get`) are lock-free.** `Node.val` and `Node.next` are `volatile`, giving readers full JMM visibility guarantees as they traverse a bucket without acquiring any lock.
2. **Inserting into an empty bucket uses CAS only.** When `tabAt(tab, i)` is `null`, `casTabAt` atomically installs the new `Node` with zero locking.
3. **Collisions lock only the bucket's head node.** When a bucket already holds entries, `putVal()` enters `synchronized (f)` on the first node `f` of that specific bin. Because locking granularity shrinks to a single hash bucket, write concurrency scales naturally as the table grows.

If hash collisions pile up in a single bin, `ConcurrentHashMap` protects against worst-case $O(n)$ scans. Once a bucket's linked list reaches `TREEIFY_THRESHOLD` (`8`) and the overall table length is at least `MIN_TREEIFY_CAPACITY` (`64`), the bin converts to a `TreeBin` (a red-black tree), bringing lookups down to $O(\log n)$. If the table has fewer than 64 slots, the map resizes first instead of treeifying.

Resizing is also cooperative rather than single-threaded. As buckets migrate to the new array, the old bucket slot is replaced with a `ForwardingNode` marker. Any other thread that hits a `ForwardingNode` during a write calls `helpTransfer()` and assists with migrating remaining ranges of the table. Meanwhile, `size()` and `mappingCount()` avoid a global counter lock by spreading increments across `baseCount` and a `CounterCell[]` array (the same striped pattern behind `LongAdder`), returning a fast approximate snapshot.

The most common production bug with `ConcurrentHashMap` is assuming that individual method safety makes **compound operations** atomic. Calling `get()` followed by `put()` leaves a race window between the two calls. Always use `compute()`, `computeIfAbsent()`, or `merge()` when the new value depends on the current one.

```java
// src/main/java/com/example/concurrency/ConcurrentMapPatterns.java
package com.example.concurrency;

import java.util.concurrent.ConcurrentHashMap;

public class ConcurrentMapPatterns {

    private final ConcurrentHashMap<String, Long> hitCounts = new ConcurrentHashMap<>();

    // Broken: concurrent threads race between get() and put(), losing increments.
    public void incrementUnsafe(String key) {
        Long current = hitCounts.get(key);
        hitCounts.put(key, current == null ? 1L : current + 1L);
    }

    // Safe: merge() executes the read and update atomically under the bin lock.
    public void incrementSafe(String key) {
        hitCounts.merge(key, 1L, Long::sum);
    }
}
```

> **Warning**: Never run slow blocking I/O (HTTP calls, database queries) or recursively mutate another key of the same `ConcurrentHashMap` inside `computeIfAbsent()` or `compute()`. The lambda executes while holding `synchronized (f)` on the bucket head. Blocking there stalls unrelated keys that hash to the same bin, and recursive updates can throw `IllegalStateException: Recursive update` or deadlock across two bin locks.
{: .prompt-warning }

---

## 4. ThreadPoolExecutor core, queue, and max thread traps

When configuring `ThreadPoolExecutor`, many engineers expect it to grow from `corePoolSize` up to `maximumPoolSize` first, and only start queuing tasks once all max threads are busy. **`ThreadPoolExecutor.execute()` does the exact opposite.** Once core threads are busy, new tasks go into `workQueue` first; non-core threads are created only after `workQueue.offer()` fails because the queue is full.

```mermaid
flowchart TD
    S["execute(task) called"] --> C1{"workerCount < corePoolSize?"}
    C1 -->|"Yes"| W1["Start core worker thread"]
    C1 -->|"No"| C2{"workQueue.offer(task)?"}
    C2 -->|"Yes"| Q1["Wait in queue for idle worker"]
    C2 -->|"No (queue full)"| C3{"workerCount < maximumPoolSize?"}
    C3 -->|"Yes"| W2["Start non-core worker thread"]
    C3 -->|"No"| R1["Invoke RejectedExecutionHandler"]
```

That branching order explains why the convenience factories on `Executors` cause production outages:

- **`Executors.newFixedThreadPool(n)`** pairs a fixed thread count with an unbounded `LinkedBlockingQueue` (`Integer.MAX_VALUE`). `offer()` effectively never fails, `maximumPoolSize` never triggers, and a slow downstream dependency piles tasks into heap memory until the JVM crashes with `OutOfMemoryError`.
- **`Executors.newCachedThreadPool()`** pairs a zero-capacity `SynchronousQueue` with `maximumPoolSize = Integer.MAX_VALUE`. A traffic spike spawns OS threads without bound, exhausting native stack memory and thrashing the CPU scheduler.

For platform thread pools in production, instantiate `ThreadPoolExecutor` directly with three explicit choices: a **bounded queue** (`ArrayBlockingQueue` or capacity-limited `LinkedBlockingQueue`), a **named `ThreadFactory`**, and a **`RejectedExecutionHandler`** matched to your failure policy.

| Rejection policy | Behavior | Best fit | Operational caveat |
| :--- | :--- | :--- | :--- |
| `AbortPolicy` (default) | Throws `RejectedExecutionException` immediately | APIs that should fail fast and return HTTP 429 or 503 | Uncaught rejections bubble up to the caller thread |
| `CallerRunsPolicy` | Runs the task directly on the submitting thread | Batch jobs or internal pipelines needing natural backpressure | Running heavy work on a Tomcat request thread stalls HTTP acceptance |
| `DiscardPolicy` | Silently drops the incoming task without throwing | Best-effort metrics or telemetry where drops are acceptable | Silent data loss hides overload unless you emit a counter |
| `DiscardOldestPolicy` | Drops the oldest queued task and retries `execute()` | Real-time quotes or sensor feeds where freshness wins | Unsafe with `PriorityBlockingQueue` (drops highest-priority work) |

Here is a minimal factory that puts bounded capacity, named threads, and fast-fail rejection in place:

```java
// src/main/java/com/example/concurrency/BoundedExecutorFactory.java
package com.example.concurrency;

import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.ThreadFactory;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

public final class BoundedExecutorFactory {

    private BoundedExecutorFactory() {}

    public static ThreadPoolExecutor createIoPool(int core, int max, int queueCapacity) {
        AtomicInteger seq = new AtomicInteger(1);
        ThreadFactory namedFactory = r -> {
            Thread t = new Thread(r, "order-io-" + seq.getAndIncrement());
            t.setDaemon(false);
            return t;
        };

        ThreadPoolExecutor executor = new ThreadPoolExecutor(
                core,
                max,
                60L,
                TimeUnit.SECONDS,
                new ArrayBlockingQueue<>(queueCapacity),
                namedFactory,
                new ThreadPoolExecutor.AbortPolicy()
        );
        // Enable this if idle core threads should also expire after keepAliveTime.
        executor.allowCoreThreadTimeOut(false);
        return executor;
    }
}
```

Naming threads pays off immediately during an incident. When you capture a thread dump with `jstack` or `jcmd <pid> Thread.print`, seeing `order-io-17` instead of `pool-3-thread-17` tells you within seconds which subsystem's pool saturated. During graceful shutdown, always use a two-phase sequence: call `shutdown()` to stop new submissions, wait with `awaitTermination()`, and only call `shutdownNow()` if in-flight tasks exceed the shutdown budget.

---

## 5. ForkJoinPool work stealing and Virtual Threads carrier pools

In `ThreadPoolExecutor`, every worker contends on a single shared `BlockingQueue`. For CPU-bound workloads that split into thousands of fine-grained subtasks, lock contention on that shared queue becomes the bottleneck. Java 7 (JSR-166y) solved this with **`ForkJoinPool`** and its **work-stealing** scheduler, where each worker owns a private double-ended queue (`WorkQueue`, a deque).

When a worker splits a task with `fork()`, it pushes the subtask onto the **top** of its own deque and pops from the same top in **LIFO** order. Processing the most recently split chunk keeps hot data inside L1/L2 CPU caches. When another worker runs out of local tasks, it steals work from the **base (tail)** of a busy worker's deque in **FIFO** order. Because owner and thief operate on opposite ends of the deque, contention stays low, and the tail typically holds larger, unsplit subtrees that keep the thief busy without stealing again immediately.

`ForkJoinPool.commonPool()` is a JVM-wide shared pool that backs parallel streams (`parallelStream()`) and `CompletableFuture` async methods when no `Executor` is specified. Its default parallelism is `Runtime.getRuntime().availableProcessors() - 1` (minimum 1). Because `commonPool()` assumes CPU-bound work, running blocking I/O inside it starves every parallel stream and default async stage in the JVM. If blocking inside a `ForkJoinPool` is unavoidable, wrap the wait in `ForkJoinPool.ManagedBlocker` so the pool can spin up a temporary compensation thread.

In **Java 21 (JEP 444)**, `ForkJoinPool` took on a second major role as the default scheduler for **Virtual Threads**. Virtual threads don't map 1:1 to OS threads. Instead, the JVM mounts them onto platform **carrier threads** managed by a dedicated **FIFO-mode `ForkJoinPool`** that is completely separate from `ForkJoinPool.commonPool()`. Its default parallelism equals `Runtime.getRuntime().availableProcessors()`, tunable via `-Djdk.virtualThreadScheduler.parallelism`.

When a virtual thread hits a blocking point—such as a socket read or `LockSupport.park()`—the JVM copies its stack frames onto the heap and **unmounts** it from the carrier thread. The carrier immediately picks up the next runnable virtual thread from the `ForkJoinPool` queue, letting a handful of OS threads juggle tens of thousands of concurrent I/O waits. On Java 21, there is one sharp edge: blocking inside a `synchronized` block or a JNI native frame pins the virtual thread to its carrier (**carrier pinning**), blocking the OS thread until the I/O finishes (Java 24's JEP 491 later lifted the `synchronized` pinning limit). On Java 21, replace `synchronized` around I/O paths with `ReentrantLock`; I covered pinning diagnostics and fixes in detail in [Java 21 virtual threads and carrier pinning](/en/posts/java-21-virtual-threads-carrier-pinning-guide/).

---

## 6. CompletableFuture pipelines and executor isolation pitfalls

Java 5's `Future` forces callers to block on `get()` and offers no built-in way to chain stages or recover from errors. Java 8 (JSR-166e) introduced **`CompletableFuture`**, implementing both `Future` and `CompletionStage` so downstream callbacks trigger automatically from an internal completion stack as each stage finishes.

Three composition methods cover most real-world pipelines:

- `thenApply(fn)`: transforms a completed value `T` into `U` synchronously (like `map`).
- `thenCompose(fn)`: flattens a dependent async call that itself returns a `CompletableFuture<U>` (like `flatMap`). Using `thenApply` here produces a nested `CompletableFuture<CompletableFuture<U>>`.
- `thenCombine(other, fn)`: waits for two independent futures to finish and merges both results.

Thread selection in `CompletableFuture` trips up teams regularly. Non-`Async` methods like `thenApply()` run on **whichever thread completed the previous stage**—or on the **calling thread** if that stage already finished. Methods with the `Async` suffix but no `Executor` argument (`supplyAsync(fn)`, `thenApplyAsync(fn)`) default to `ForkJoinPool.commonPool()`. If any stage performs blocking network or database I/O, pass an explicit `Executor` to both the entry point and every blocking `*Async` stage so you never starve `commonPool()`.

The Java 21 example below fetches product details, stock count, and member tier in parallel for an order summary, isolating all blocking I/O on a virtual-thread executor and applying explicit timeouts and fallbacks:

```java
// src/main/java/com/example/order/OrderAggregationService.java
package com.example.order;

import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;

public class OrderAggregationService implements AutoCloseable {

    // Isolate blocking I/O from ForkJoinPool.commonPool().
    // On Java 21+, a virtual-thread executor handles high I/O wait counts cleanly.
    private final ExecutorService ioExecutor = Executors.newVirtualThreadPerTaskExecutor();

    public OrderSummary loadOrderSummary(String userId, String productId) {
        CompletableFuture<ProductInfo> productFuture = CompletableFuture
                .supplyAsync(() -> fetchProduct(productId), ioExecutor)
                .orTimeout(2, TimeUnit.SECONDS);

        CompletableFuture<Integer> stockFuture = CompletableFuture
                .supplyAsync(() -> fetchStock(productId), ioExecutor)
                .orTimeout(2, TimeUnit.SECONDS)
                .exceptionally(ex -> 0); // Fall back to 0 when stock lookup fails.

        CompletableFuture<String> gradeFuture = CompletableFuture
                .supplyAsync(() -> fetchMemberGrade(userId), ioExecutor)
                .completeOnTimeout("STANDARD", 2, TimeUnit.SECONDS)
                .exceptionally(ex -> "STANDARD");

        return productFuture
                .thenCombine(stockFuture, PartialOrder::new)
                .thenCombine(gradeFuture, (partial, grade) ->
                        new OrderSummary(partial.product().name(), partial.stock(), grade))
                .join();
    }

    private ProductInfo fetchProduct(String productId) {
        return new ProductInfo(productId, "Mechanical Keyboard");
    }

    private int fetchStock(String productId) {
        return 42;
    }

    private String fetchMemberGrade(String userId) {
        return "VIP";
    }

    @Override
    public void close() {
        ioExecutor.close();
    }

    public record ProductInfo(String id, String name) {}
    private record PartialOrder(ProductInfo product, int stock) {}
    public record OrderSummary(String productName, int availableStock, String memberGrade) {}
}
```

> **Production caveat**: `orTimeout()` and `completeOnTimeout()` (added in Java 9) only complete the `CompletableFuture` with a `TimeoutException` or fallback value—they **do not interrupt or cancel the underlying HTTP request or JDBC query**. Always configure socket connect and read timeouts on the underlying client as well, or timed-out calls will keep occupying threads and connections in the background. Also distinguish `exceptionally()` (runs only on failure) from `handle((value, ex) -> ...)` (runs on both success and failure), and if a `0` stock fallback carries a different business meaning than a genuine out-of-stock item, encode that distinction in the return type.
{: .prompt-warning }

---

## 7. JEP 266 Flow backpressure and choosing the right concurrency model

`CompletableFuture` models a **single asynchronous result**. When data arrives as a continuous stream—logs, live events, or large HTTP payloads—a fast producer can overwhelm a slow consumer and exhaust heap memory with unbounded buffers. Java 9 (JEP 266) brought the **Reactive Streams** contract into the JDK as four nested interfaces inside `java.util.concurrent.Flow`:

- `Flow.Publisher<T>`: produces items via `subscribe(Subscriber)`.
- `Flow.Subscriber<T>`: consumes signals via `onSubscribe`, `onNext`, `onError`, and `onComplete`.
- `Flow.Subscription`: links a publisher and subscriber, giving the consumer a **backpressure channel through `request(n)` and `cancel()`**.
- `Flow.Processor<T, R>`: implements both `Subscriber` and `Publisher` as an intermediate transformation stage.

The protocol is a **push-pull hybrid**. The subscriber pulls capacity by advertising demand via `request(n)`, and the publisher pushes `onNext()` items strictly within that outstanding demand.

```mermaid
sequenceDiagram
    participant P as Flow.Publisher
    participant S as Flow.Subscription
    participant C as Flow.Subscriber

    C->>P: subscribe(subscriber)
    P->>C: onSubscribe(subscription)
    C->>S: request(2)
    S->>P: Forward demand (2)
    P->>C: onNext(item1)
    P->>C: onNext(item2)
    C->>S: request(2)
    P->>C: onNext(item3)
    P->>C: onComplete()
```

For tests or lightweight in-process pipelines, the JDK ships `SubmissionPublisher`, which maintains a per-subscriber ring buffer (defaulting to `Flow.defaultBufferSize()`, 256 items). Calling `submit(item)` **blocks the producer thread** when a subscriber's buffer fills up, applying natural backpressure. When you prefer dropping items or timing out instead of blocking the producer, use `offer(item, timeout, unit, onDrop)`.

```java
// src/main/java/com/example/flow/BackpressureDemo.java
package com.example.flow;

import java.util.concurrent.CountDownLatch;
import java.util.concurrent.Flow;
import java.util.concurrent.SubmissionPublisher;

public class BackpressureDemo {

    public static void main(String[] args) throws InterruptedException {
        CountDownLatch done = new CountDownLatch(1);
        try (SubmissionPublisher<String> publisher = new SubmissionPublisher<>()) {
            publisher.subscribe(new BoundedSubscriber(2, done));

            for (int i = 1; i <= 5; i++) {
                publisher.submit("event-" + i);
            }
        }
        // Wait until the asynchronous subscriber finishes after close().
        done.await();
    }

    static class BoundedSubscriber implements Flow.Subscriber<String> {
        private final int batchSize;
        private final CountDownLatch done;
        private Flow.Subscription subscription;
        private int processedInBatch = 0;

        BoundedSubscriber(int batchSize, CountDownLatch done) {
            this.batchSize = batchSize;
            this.done = done;
        }

        @Override
        public void onSubscribe(Flow.Subscription subscription) {
            this.subscription = subscription;
            this.subscription.request(batchSize);
        }

        @Override
        public void onNext(String item) {
            System.out.println("Processed: " + item);
            processedInBatch++;
            if (processedInBatch == batchSize) {
                processedInBatch = 0;
                subscription.request(batchSize);
            }
        }

        @Override
        public void onError(Throwable throwable) {
            throwable.printStackTrace();
            done.countDown();
        }

        @Override
        public void onComplete() {
            System.out.println("Stream completed.");
            done.countDown();
        }
    }
}
```

In production services, you rarely implement `Flow` from scratch—you use **Project Reactor (Spring WebFlux)**, **RxJava**, or **Mutiny**. Project Reactor 3.x targets `org.reactivestreams.*` and bridges cleanly to `java.util.concurrent.Flow` via `JdkFlowAdapter`, while Java 11's `java.net.http.HttpClient` uses `Flow.Publisher<ByteBuffer>` and `Flow.Subscriber<List<ByteBuffer>>` directly for streaming request and response bodies.

When deciding which concurrency abstraction fits a service, start with the workload shape and resource boundary:

| Model / API | Best-fit workload | Backpressure & resource control | Primary pitfall |
| :--- | :--- | :--- | :--- |
| **`ThreadPoolExecutor`** | CPU-bound work or strict concurrency caps on downstream calls | Bounded queue + max threads + rejection policy | OOM from `Executors.newFixedThreadPool`'s unbounded queue |
| **Virtual Threads (`newVirtualThreadPerTaskExecutor`)** | High-concurrency blocking I/O (JDBC, HTTP) on Java 21+ | No built-in concurrency cap; pair with `Semaphore` to protect downstreams | Carrier pinning inside `synchronized` blocks on Java 21 |
| **`CompletableFuture`** | Fan-out/fan-in composition over a finite set of async calls | Dedicated `Executor` + `orTimeout()` + client socket timeouts | Starving `commonPool()` when `Executor` is omitted |
| **`Flow` / Reactive Streams** | Continuous or large streams, SSE/WebSocket, mismatched producer/consumer speeds | Standardized `Subscription.request(n)` demand control | Steep debugging cost; blocking JDBC stalls event loops |

**When not to use Reactive Streams (`Flow` / WebFlux):** If your service handles standard request-response CRUD APIs backed by a blocking JDBC driver (JPA/Hibernate), adopting a reactive stack buys little while hurting stack-trace readability and risking accidental event-loop blocking. On Java 21+, virtual threads paired with a `Semaphore` for downstream concurrency limits keep imperative code simple and easier to debug. Save `Flow` and reactive pipelines for workloads where streaming delivery and consumer-driven backpressure are real architectural requirements.

Before shipping concurrent Java code to production, run through four checks:

- **Executor isolation**: verify that blocking I/O never lands on `ForkJoinPool.commonPool()` or an HTTP event loop.
- **Bounded resources**: confirm that every queue capacity, virtual-thread downstream `Semaphore`, and stream buffer has an explicit upper bound.
- **End-to-end timeouts**: pair `CompletableFuture.orTimeout()` with connect and read timeouts on the underlying HTTP and database clients.
- **Atomic boundaries**: replace `get()`-then-`put()` sequences on `ConcurrentHashMap` with `compute()` or `merge()`, and keep blocking I/O and recursive map writes out of those lambdas.

### References

{% linkpreview "https://docs.oracle.com/en/java/javase/21/docs/api/java.base/java/util/concurrent/package-summary.html" %}

{% linkpreview "https://openjdk.org/jeps/266" %}

{% linkpreview "https://openjdk.org/jeps/444" %}
