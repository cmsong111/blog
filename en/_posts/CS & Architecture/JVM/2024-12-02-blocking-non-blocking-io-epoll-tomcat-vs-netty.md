---
title: "Linux epoll, blocking I/O models, and Tomcat vs. Netty"
description: "How the four socket I/O models, Linux epoll internals, Tomcat NIO, Netty EventLoops, and Java 21-25 Virtual Threads compare, plus ss, lsof, and jstack checks."
date: 2024-12-02 12:00:00 +0900
tags: [java, linux, networking, concurrency, reactive]
alt_url: /posts/blocking-non-blocking-io-epoll-tomcat-vs-netty/
mermaid: true
---

> People often compress Spring MVC vs. WebFlux into "Tomcat is blocking, Netty is non-blocking," but Tomcat uses Linux `epoll` for non-blocking socket multiplexing too. This post breaks down the four socket I/O models, `epoll` internals, Tomcat NIO and Netty EventLoop architectures, how Java 21–25 Virtual Threads shift the choice, and how to inspect live bottlenecks with `ss`, `lsof`, and `jstack`.

> Based on Linux Kernel 6.x (`epoll`), Java 21–25 (Virtual Threads, JEP 444 and JEP 491), and Spring Boot 3.x (Tomcat 10.1 / Reactor Netty).
{: .prompt-info }

When a backend service slows down under traffic spikes, the bottleneck often sits at the boundary between the OS network stack and the JVM thread model rather than in business logic. All 200 Tomcat workers stalling on a slow downstream call, or a handful of synchronous database queries freezing health checks on a Netty server, both trace back to how the kernel delivers socket events and which threads run your code afterward. For the underlying Linux prerequisites, see [Linux file descriptors and ulimit tuning](/en/posts/linux-file-descriptors-pipes-and-ulimit-tuning/) and [Linux network stack basics and ss/ip triage](/en/posts/linux-network-stack-sockets-dns-ss-ip/).

## 1. The four I/O models: blocking vs. sync at the socket level

Engineers often blur **blocking vs. non-blocking** with **synchronous vs. asynchronous**, though they describe different parts of a syscall. Blocking vs. non-blocking asks whether the kernel returns control right away when data isn't ready. Synchronous vs. asynchronous asks who checks completion and copies the bytes: if the calling thread polls readiness and copies from kernel space itself, it's synchronous; if the kernel finishes both the wait and copy and posts a completion event, it's asynchronous.

A socket `read()` splits into two phases. **Phase 1 waits for packets to arrive in the kernel socket receive buffer.** **Phase 2 copies those bytes from kernel space into a user-space buffer.** Classic blocking I/O sleeps the thread through both phases. A non-blocking socket (`O_NONBLOCK`) changes Phase 1: when the buffer is empty, the kernel returns `-1` with `EAGAIN` or `EWOULDBLOCK` immediately instead of parking the thread.

| I/O model | Control return | Completion & buffer copy | Common OS / JVM APIs |
| :--- | :--- | :--- | :--- |
| **Sync + Blocking** | After Phase 1 and Phase 2 | Calling thread waits and receives bytes | `InputStream.read()`, standard JDBC |
| **Sync + Non-Blocking** | Immediately (`EAGAIN`) | Caller checks readiness, then runs `read()` | `O_NONBLOCK` + `epoll`, Java NIO, Netty |
| **Async + Blocking** | Caller blocks on async work | Callee notifies, caller parks waiting | `CompletableFuture.get()`, `Mono.block()` |
| **Async + Non-Blocking** | Immediately | Kernel copies bytes and posts to completion queue | Linux `io_uring`, Windows IOCP |

Developers casually call `epoll`, Java NIO, and Netty "asynchronous non-blocking," yet under POSIX and *UNIX Network Programming* they are **synchronous non-blocking I/O (I/O multiplexing)**. `epoll_wait()` only signals that a socket has readable bytes; your event loop still calls `read()` and blocks briefly during Phase 2. True **asynchronous non-blocking I/O** requires `io_uring` or Windows IOCP, where the kernel completes the copy into a completion ring. Netty provides an asynchronous *programming model* (`ChannelFuture` and callbacks) on top of synchronous kernel multiplexing.

## 2. From select and poll to Linux epoll internals

Early servers assigned one OS thread per TCP connection, which breaks down around 10,000 connections (the **C10K problem**). Each JVM thread reserves ~1 MB of stack memory (~10 GB for 10,000 threads), and the scheduler burns CPU on [context switching and cache misses](/en/posts/process-thread-context-switching-and-virtual-memory/). Linux I/O multiplexing evolved through three generations to solve this:

- **`select` (POSIX)**: Copies fixed bitmasks (`FD_SETSIZE = 1024`) into the kernel on every call and scans all `N` bits in `O(N)` time on return.
- **`poll`**: Uses a variable-length `struct pollfd[]` array to lift the 1,024 cap, but still copies the full array and scans `O(N)` entries every cycle.
- **`epoll` (Linux 2.5.44+)**: Keeps watched FDs inside kernel memory permanently and returns only the `K` active FDs in `O(1)` time relative to total `N` connections.

```mermaid
flowchart TD
    A["Tens of thousands of client FDs"] -->|"epoll_ctl register (O(log N))"| B["Kernel eventpoll red-black tree"]
    B -->|"NIC interrupt & ep_poll_callback"| C["Kernel Ready List (linked list)"]
    C -->|"epoll_wait returns K active FDs"| D["Tomcat Poller / Netty EventLoop"]
    D -->|"read/write syscalls"| E["Copy to user buffer & run handler"]
```

Three system calls manage the **RB-Tree** and **Ready List** inside `struct eventpoll`:

1. **`epoll_create1(EPOLL_CLOEXEC)`**: Allocates the kernel `eventpoll` instance with an RB-Tree for watched FDs and a doubly linked Ready List for active ones.
2. **`epoll_ctl(epfd, op, fd, &event)`**: Adds, updates, or removes an FD in the RB-Tree in `O(log N)` time and attaches `ep_poll_callback` to the socket's wait queue once per connection.
3. **`epoll_wait(epfd, events, maxevents, timeout)`**: When packets arrive, `ep_poll_callback` appends the FD to the Ready List and wakes sleeping threads; `epoll_wait()` returns only the `K` ready events without walking the tree.

`epoll` also supports two notification modes that directly affect JVM servers:

| Behavior | Level-Triggered (LT, default) | Edge-Triggered (ET, `EPOLLET`) |
| :--- | :--- | :--- |
| **Trigger condition** | Keeps firing as long as unread bytes remain in the kernel buffer | Fires once when buffer state transitions from empty to readable |
| **Safety & code complexity** | Safe if you read partially; next `epoll_wait()` notifies again | Must loop `read()` until `EAGAIN`/`EWOULDBLOCK`, or the socket stalls |
| **Syscall overhead** | Can wake threads repeatedly if reads lag behind arrivals | Cuts redundant wakeups under heavy packet rates |
| **JVM usage** | JDK NIO `EPollSelectorImpl` (Tomcat NIO, Netty `NioEventLoopGroup`) | Netty native transport (`EpollEventLoopGroup`, Linux only) |

Java's standard `Selector` uses **Level-Triggered (LT)** mode on Linux because `java.nio` must keep consistent cross-platform semantics. Netty's optional `netty-transport-native-epoll` module calls Linux `epoll` over JNI and defaults to **Edge-Triggered (ET)** mode, trimming both duplicate event wakeups and JDK NIO wrapper allocations on Linux containers.

## 3. Inside Tomcat NIO Connector: Acceptor, Poller, and Worker Pool

Tomcat 10.1 in Spring Boot 3.x dropped the old BIO (Blocking I/O) connector years ago and runs on the **NIO connector (`Http11NioProtocol` / `NioEndpoint`)** by default. That means Tomcat already relies on Linux `epoll` to accept sockets and watch idle Keep-Alive connections. The real architectural split between Tomcat and Netty starts **after `epoll_wait()` signals that a socket is readable**.

Tomcat divides request handling across three dedicated thread roles:

```mermaid
flowchart TD
    A["Incoming client TCP connection"] -->|"accept() & LimitLatch check"| B["Acceptor thread (default 1)"]
    B -->|"Enqueue PollerEvent"| C["Poller thread (epoll Selector)"]
    C -->|"OP_READ ready -> dispatch"| D["Worker Thread Pool (default max 200)"]
    D -->|"Servlet Filter / Controller / JDBC"| E["Write HTTP response & re-register Keep-Alive"]
```

- **`Acceptor` thread**: Calls `ServerSocketChannel.accept()` to pull completed TCP connections off the kernel Accept Queue. Before accepting, it acquires a permit from `LimitLatch` to enforce `max-connections`, flips the socket to non-blocking mode, and pushes a registration event to the `Poller`.
- **`Poller` thread**: Runs a tight loop over a Java NIO `Selector` backed by `epoll`. It registers incoming sockets for `OP_READ` events. Even if 5,000 browsers keep idle HTTP Keep-Alive connections open, those sockets sit quietly in the `Poller`'s `epoll` tree and consume zero worker threads.
- **`Worker Thread Pool` (`http-nio-8080-exec-*`)**: Once HTTP request bytes arrive on a socket, `Poller` submits a `SocketProcessor` task to a `ThreadPoolExecutor`. From here on, Tomcat switches to classic **thread-per-request** execution. One worker thread parses the HTTP request, runs Spring Security filters, invokes your `@Controller`, waits on JDBC or downstream HTTP calls, writes the response, and returns to the pool. If Keep-Alive stays active, the socket goes back to `Poller`.

Spring Boot's three core Tomcat properties map directly to these layers:

```yaml
# src/main/resources/application.yml
server:
  tomcat:
    threads:
      max: 200            # Max concurrent Worker threads executing requests (default 200)
      min-spare: 10       # Minimum idle Worker threads kept alive
    max-connections: 8192 # Max concurrent TCP connections held by Poller (epoll)
    accept-count: 100     # OS kernel Accept Queue (backlog) limit past max-connections
    connection-timeout: 20s # Wait limit for the first request line after TCP connect
```

A common misreading of `threads.max: 200` is assuming Tomcat can only serve 200 connected users. In practice, 5,000 idle Keep-Alive clients easily fit inside `max-connections: 8192` while `Poller` watches them. `threads.max: 200` caps **how many requests can actively execute—or sit blocked waiting on a database or external HTTP call—at the exact same millisecond**. If a slow downstream API ties up all 200 workers, `Poller` keeps delivering ready events into the executor queue, and request latency spikes across every endpoint on that instance.

## 4. Netty EventLoopGroup and ByteBuf zero-copy architecture

Reactor Netty, the default server engine behind Spring WebFlux, takes a different path. Instead of handing off ready sockets to a 200-thread worker pool, Netty implements the **Reactor pattern**: a small pool of `EventLoop` threads runs `epoll` polling, protocol decoding, routing, non-blocking downstream I/O, and response encoding on the same thread with no handoff.

A Netty `ServerBootstrap` normally pairs two `EventLoopGroup` instances:

- **`Boss EventLoopGroup`**: Usually a single thread bound to the listening socket to handle `OP_ACCEPT`. As soon as a client connects, Boss assigns the new `SocketChannel` permanently to one `EventLoop` in the worker group.
- **`Worker EventLoopGroup`**: A fixed pool sized to CPU cores (or `2 * cores`; Reactor Netty defaults to `max(4, CPU cores)`). Each `EventLoop` owns **one OS thread, one `Selector`/`epoll` instance, and an internal MPSC task queue**. Because a TCP `Channel` stays pinned to the same `EventLoop` for its entire lifetime, Netty avoids lock contention and cross-thread context switches on per-connection state.

Beyond the thread model, Netty's Linux throughput and low tail latency come from two design choices: **native `epoll` transport** and **`ByteBuf` memory management**.

| Dimension | `NioEventLoopGroup` (JDK NIO) | `EpollEventLoopGroup` (Linux Native JNI) |
| :--- | :--- | :--- |
| **Underlying API** | Standard Java `Selector` (Linux LT mode) | Direct JNI calls to kernel `epoll` (ET mode supported) |
| **Portability** | macOS, Windows, and Linux | Linux only (requires `netty-transport-native-epoll`) |
| **GC & socket options** | Allocates JDK NIO `SelectionKey` wrappers | Minimal object churn; supports `SO_REUSEPORT` and `TCP_FASTOPEN` |

For I/O buffers, Netty replaces JDK `java.nio.ByteBuffer` with its own **`ByteBuf`** abstraction:

1. **Off-Heap Direct Memory with pooling (`PooledByteBufAllocator`)**: When you write a JVM Heap `byte[]` to a socket, the JVM first copies it into a temporary native direct buffer so garbage collection won't relocate the array mid-syscall. Netty allocates **Off-Heap Direct Buffers** directly, skipping that extra copy. Because allocating and freeing off-heap buffers is expensive, `PooledByteBufAllocator` (modeled after `jemalloc`) recycles buffer slabs to keep GC pressure low.
2. **Logical zero-copy (`CompositeByteBuf`, `slice`) and kernel zero-copy (`FileRegion`)**: Combining an HTTP header buffer and body buffer doesn't require allocating a merged array—`CompositeByteBuf` exposes them as one logical buffer. When streaming static files, `DefaultFileRegion` invokes Linux `sendfile(2)` so the kernel transfers bytes straight from the disk page cache to the socket buffer without copying into user space at all.

```java
// Selecting native Linux epoll vs. portable NIO in Netty (Reactor Netty internal pattern)
EventLoopGroup bossGroup = Epoll.isAvailable()
    ? new EpollEventLoopGroup(1)
    : new NioEventLoopGroup(1);
EventLoopGroup workerGroup = Epoll.isAvailable()
    ? new EpollEventLoopGroup()
    : new NioEventLoopGroup();
```

> Direct buffers live outside the JVM Heap, so the garbage collector doesn't reclaim them right away. In custom Netty handlers, forgetting to call `ReferenceCountUtil.release()` on a `ByteBuf` triggers `OutOfDirectMemoryError`. Always cap off-heap memory with `-XX:MaxDirectMemorySize` in production and run `-Dio.netty.leakDetection.level=PARANOID` during load tests.
{: .prompt-warning }

## 5. Choosing between Tomcat with Virtual Threads and Netty in Java 21–25

**Virtual Threads in Java 21 (JEP 444)**—and **JEP 491 in Java 24 and Java 25 LTS**, which removes carrier-thread pinning inside `synchronized` blocks—reshaped the Tomcat vs. Netty trade-off. Enabling `spring.threads.virtual.enabled=true` in Spring Boot 3.2+ replaces Tomcat's 200-thread pool with `VirtualThreadPerTaskExecutor`. When a request hits blocking JDBC or `RestClient` I/O, the JVM unmounts the virtual thread's stack to the heap and hands the OS carrier thread to another task while the JVM's `epoll` `Poller` watches the socket. You keep imperative code and clean stack traces with high I/O concurrency. For pinning details, see [Java 21 Virtual Threads and Carrier Thread Pinning](/en/posts/java-21-virtual-threads-carrier-pinning-guide/).

| Decision factor | Tomcat (Platform Threads) | Tomcat + Virtual Threads (Java 21–25) | Netty (Spring WebFlux) |
| :--- | :--- | :--- | :--- |
| **Multiplexing** | NIO `Poller` (`epoll` LT) | NIO `Poller` + JVM virtual-thread `Poller` (`epoll`) | `EventLoop` (`epoll` LT/ET) |
| **Programming style** | Imperative (thread-per-request) | Imperative (virtual-thread-per-request) | Reactive pipeline (`Mono`/`Flux`) |
| **Driver ecosystem** | Full JPA, JDBC, `RestClient` support | Full JPA, JDBC, `RestClient` (Java 24+ removes `synchronized` pinning) | Requires non-blocking stack end-to-end (R2DBC, `WebClient`, Reactive Redis) |
| **Memory & latency** | ~1 MB stack per thread; clear concurrency cap | Few KB heap stack per virtual thread; high I/O concurrency | Tiny thread count, off-heap zero-copy; lowest overhead at extreme scale |
| **Debugging & tracing** | Clean stack traces, MDC works out of the box | Clean stack traces (prefer `ScopedValue` over `ThreadLocal`) | Async stack traces harder to read; requires context propagation |
| **Best fit** | Standard CRUD, traditional enterprise services | External API fan-out, LLM calls, slow I/O services on JDBC/JPA | API gateways, SSE/WebSocket hubs, streaming & strict backpressure |

Knowing **when not to use** each option matters just as much as knowing its strengths:

- **Don't pick WebFlux + Netty** if your core persistence layer runs on JPA/Hibernate or blocking JDBC drivers, or if internal company SDKs wrap synchronous HTTP clients. Offloading blocking calls onto `boundedElastic` inside a WebFlux app gives you the operational complexity of reactive code without its concurrency benefits.
- **Don't expect Virtual Threads to speed up CPU-bound work.** Neither Virtual Threads nor WebFlux adds CPU cores—video transcoding, heavy JSON serialization, or bcrypt hashing still saturate physical cores. Also watch out for downstream overload: if HikariCP only holds 20 database connections and you let 5,000 virtual threads hit it uncapped, connection wait queues will explode. Put a `Semaphore` or bulkhead in front of scarce downstream resources.
- **Still choose Netty** when you hold hundreds of thousands of long-lived WebSocket or SSE streams per node, need Reactive Streams **backpressure** to prevent fast producers from OOM-ing slow consumers, implement custom binary TCP protocols, or build zero-copy API gateways.

## 6. Inspecting kernel sockets and JVM threads with ss, lsof, and jstack

When latency jumps during a load test or production incident, guessing between kernel queues, Tomcat workers, and Netty EventLoops wastes time. Three commands—`ss`, `lsof` (or `/proc`), and `jstack`—pin down the exact layer in under a minute.

```bash
# 1. Inspect the listening Accept Queue (Recv-Q) and backlog cap (Send-Q) on port 8080
ss -lnt '( sport = :8080 )'
# Sample output:
# State   Recv-Q  Send-Q  Local Address:Port  Peer Address:Port
# LISTEN  0       100     *:8080              *:*

# 2. Count TCP connection states (ESTABLISHED, TIME_WAIT, CLOSE_WAIT) on port 8080
ss -ant '( sport = :8080 )' | awk 'NR>1 {print $1}' | sort | uniq -c

# 3. Check total socket/epoll FDs and verify the JVM's kernel epoll instances
lsof -p <JVM_PID> | grep -E 'IPv4|IPv6|eventpoll' | wc -l
ls -l /proc/<JVM_PID>/fd | grep anon_inode:eventpoll
```

On a `LISTEN` socket in `ss -lnt`, **`Recv-Q` shows how many completed TCP handshakes are waiting in the kernel Accept Queue for `Acceptor` or `Boss` to call `accept()`**, and **`Send-Q` shows the effective backlog cap (`min(accept-count, net.core.somaxconn)`)**. If `Recv-Q` approaches `Send-Q`, your JVM isn't accepting connections fast enough and the kernel is dropping packets or forcing client timeouts. Meanwhile, if the FD count from `lsof` approaches the container's `ulimit -n` (`Max open files` in `/proc/<PID>/limits`), the JVM will start failing new connections and file opens with `Too many open files`.

Once the socket layer looks healthy, take a thread dump with `jstack` to see what your JVM threads are actually waiting on:

```bash
# 4. Inspect Tomcat Worker threads or Netty EventLoop threads
jstack <JVM_PID> | grep -E "http-nio-8080-exec-|reactor-http-epoll-|nioEventLoopGroup" -A 12
```

Two stack patterns stand out immediately:

- **Healthy vs. blocked Netty `EventLoop`**: A healthy `reactor-http-epoll-1` thread sits in `RUNNABLE` inside `io.netty.channel.epoll.Native.epollWait0(Native Method)` waiting for kernel events. If you instead see `Thread.sleep`, `HikariPool.getConnection`, or `BlockingSingleSubscriber.blockingGet` in that stack, an **EventLoop blocking bug** is actively stalling the server.
- **Exhausted Tomcat worker pool**: If nearly all threads from `http-nio-8080-exec-1` through `exec-200` are parked in `SocketInputStream.socketRead0` or `HikariPool.getConnection`, slow downstream responses have filled the worker pool and are likely cascading into [connection pool timeouts and socket churn](/en/posts/tcp-handshake-time-wait-connection-reuse/).

## 7. Production pitfalls: EventLoop starvation, pool exhaustion, and checklist

> Calling `Thread.sleep()`, synchronous JDBC/JPA, `RestTemplate`, or `Mono.block()` on a Netty `EventLoop` thread can stall an entire WebFlux instance.
{: .prompt-warning }

Consider a Spring WebFlux pod running on 4 CPU cores. Reactor Netty starts 4 `EventLoop` threads to multiplex thousands of client sockets. If a single endpoint runs a 3-second legacy JDBC query or `Thread.sleep(3000)` directly on the `EventLoop`, that thread can't return to `epoll_wait()` for 3 seconds. Just **4 concurrent hits** to that endpoint pin all 4 `EventLoop` threads, causing **EventLoop starvation**: thousands of unrelated requests stall and even `/actuator/health` liveness probes time out, forcing Kubernetes to restart the pod.

When you can't avoid a blocking dependency inside WebFlux, isolate it on a bounded scheduler and wire **BlockHound** into your test suite so accidental blocking calls fail CI before deployment:

```kotlin
// src/main/kotlin/com/example/profile/LegacyProfileService.kt
// Offload unavoidable synchronous JDBC calls onto boundedElastic
fun loadLegacyProfile(userId: Long): Mono<UserProfile> =
    Mono.fromCallable { legacyJdbcRepository.findById(userId) }
        .subscribeOn(Schedulers.boundedElastic())
```

```kotlin
// src/test/kotlin/com/example/BlockHoundSetupTest.kt
// Install BlockHound before tests run (JUnit 5 / Reactor)
// Dependency: testImplementation("io.projectreactor.tools:blockhound:1.0.10.RELEASE")
@BeforeAll
fun setupBlockHound() {
    BlockHound.install()
}
```

On Tomcat (Spring MVC), the mirror-image failure is **worker thread pool exhaustion** caused by missing timeouts. When a partner API hangs without closing the TCP socket and your HTTP client has no read timeout, all 200 worker threads fill up in minutes and healthy internal endpoints start returning 503s. Turning on Virtual Threads stops the Tomcat thread pool itself from running dry, but shifts the failure downstream—unbounded virtual threads will swamp HikariCP or overwhelm a fragile downstream service unless you cap concurrency explicitly.

Before shipping a high-concurrency JVM service, run through these five checks:

- [ ] **Verify end-to-end driver support**: Before adopting WebFlux/Netty, confirm your database (R2DBC), Redis, HTTP client, and internal SDKs are genuinely non-blocking.
- [ ] **Guard EventLoops automatically**: Enable `BlockHound` in WebFlux integration tests and isolate unavoidable blocking calls on `Schedulers.boundedElastic()`.
- [ ] **Set strict timeouts and bulkheads**: On Tomcat (platform or Virtual Threads), configure explicit connect and read timeouts on every `RestClient`, `WebClient`, and JDBC pool, and cap downstream concurrency.
- [ ] **Align kernel backlog and FD limits**: During load tests, confirm `ss -lnt` `Recv-Q` stays well below `Send-Q` and container `ulimit -n` comfortably exceeds `server.tomcat.max-connections`.
- [ ] **Track off-heap direct memory**: On Netty services, set `-XX:MaxDirectMemorySize` explicitly and monitor Direct Buffer usage in Prometheus/Grafana to catch leaks early.

### References

{% linkpreview "https://man7.org/linux/man-pages/man7/epoll.7.html" %}

{% linkpreview "https://tomcat.apache.org/tomcat-10.1-doc/config/http.html" %}

{% linkpreview "https://netty.io/wiki/native-transports.html" %}

{% linkpreview "https://openjdk.org/jeps/444" %}

{% linkpreview "https://openjdk.org/jeps/491" %}
