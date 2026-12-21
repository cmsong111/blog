---
title: "Setting Docker resource limits and debugging JVM OOMKilled (137)"
description: "Configure Docker cgroup v2 memory limits, measure JVM MaxRAMPercentage behavior, and compare kernel OOMKilled (137) against OutOfMemoryError."
date: 2026-06-02 12:00:00 +0900
tags: [docker, performance, troubleshooting]
alt_url: /posts/docker-container-resource-limits-oom/
mermaid: true
---

> Without memory limits, a single leaking container can exhaust host RAM and trigger the Linux OOM Killer against unrelated services. Even with a limit in place, ignoring JVM off-heap overhead causes abrupt `OOMKilled` (`ExitCode=137`) crashes. Here is how cgroup v2 limits, Java 21 `MaxRAMPercentage`, and kernel OOM termination behave in practice.

> All commands and outputs below were verified on Docker Engine `29.9.3` (`linux/arm64`) with `eclipse-temurin:21-jre-alpine` (`OpenJDK 21.0.12.1`).
{: .prompt-info }

## Why unbounded containers destabilize the host

Docker containers share the host Linux kernel directly without a hypervisor boundary. If you omit `--memory` and `--cpus`, a container inherits full visibility and access to every CPU core and every megabyte of RAM on the machine.

When multiple backend services, databases, and reverse proxies share a single host, one memory leak or an unbounded response buffer creates a classic **noisy neighbor** failure. As the leaking container allocates pages, it pushes the host's available memory toward zero. Once the host runs dry, the Linux kernel invokes the global OOM Killer to reclaim memory and sends `SIGKILL` to whichever process scores highest in `oom_score`—which can easily be a healthy PostgreSQL instance, an ingress proxy, or even the SSH daemon instead of the offending container.

Setting explicit memory limits confines the OOM Killer to that container's own cgroup. If the service leaks memory, the kernel terminates only the misbehaving container while neighboring workloads keep serving requests. In production, resource limits aren't a micro-optimization; they're the minimum blast-radius boundary that protects the host.

## How Docker enforces CPU and memory via cgroup v2

Docker translates CLI flags and Compose resource blocks into Linux **cgroup v2** control files under `/sys/fs/cgroup/`. When you inspect those files from inside a running container, you see the exact limits enforced by the kernel scheduler and memory controller.

| Docker CLI flag | Compose (`deploy.resources.limits`) | cgroup v2 file | Kernel enforcement |
| :--- | :--- | :--- | :--- |
| `--memory=1g` | `memory: 1g` | `memory.max` | Triggers kernel OOM Killer (`ExitCode=137`) on breach |
| `--memory-swap=1g` | (`memswap_limit`) | `memory.swap.max` | Setting equal to `--memory` disables swap (`0`) |
| `--memory-reservation=512m` | `reservations.memory: 512m` | `memory.low` | Soft protection during host memory contention |
| `--cpus="1.5"` | `cpus: "1.5"` | `cpu.max` | Throttles CPU (`150ms` per `100ms` period); never kills |

Notice the asymmetry between CPU and memory enforcement. CPU is a compressible resource: when a container burns through its `150ms` quota inside a `100ms` CFS period, the kernel pauses its threads until the next period starts, adding latency without killing the process. Memory is incompressible: the moment a container's RSS plus page cache pressure cannot be reclaimed below `memory.max`, **the kernel terminates the process immediately with `SIGKILL`**.

> If you pass `--memory=1g` without `--memory-swap`, Docker defaults total RAM + swap to `2g` (allowing 1GB of disk swap). Swapping turns JVM garbage collection pauses into multi-second stalls as GC threads fault cold pages back from disk, so match `--memory-swap` to `--memory` to disable swap for predictable latency.
{: .prompt-warning }

## Measuring JVM heap sizing and MaxRAMPercentage

Giving a 1GB container `-Xmx1g` guarantees an `OOMKilled` crash right after startup or on the first real traffic spike. The Linux kernel enforces `memory.max` against the container's total Resident Set Size (RSS), not just the Java heap. A running JVM also allocates Metaspace for loaded classes, roughly 1MB of native stack per active thread, off-heap Direct Memory for Netty/NIO buffers, JIT Code Cache, GC internal structures, and native OS libraries.

```mermaid
flowchart TD
    C["Container cgroup memory.max (e.g., 1,024MB)"]
    C --> H["JVM Heap (60–75% recommended)"]
    C --> M["Metaspace (class metadata)"]
    C --> T["Thread Stacks (threads × ~1MB)"]
    C --> D["Direct Memory (Netty / NIO buffers)"]
    C --> N["Code Cache, GC overhead, native libs"]
```

Modern JVMs enable `+UseContainerSupport` by default and read cgroup memory ceilings automatically, but the default heap fraction changes sharply depending on container size. Testing `eclipse-temurin:21-jre-alpine` at 256MB and 1GB shows the heuristic in action:

```bash
# 256MB container
docker run --rm --memory=256m --memory-swap=256m eclipse-temurin:21-jre-alpine sh -c '
  echo "cgroup memory.max: $(cat /sys/fs/cgroup/memory.max)"
  java -XX:+PrintFlagsFinal -version 2>&1 | grep -E "MaxHeapSize|MaxRAMPercentage"
  java -XX:MaxRAMPercentage=75.0 -XX:+PrintFlagsFinal -version 2>&1 | grep -E "MaxHeapSize|MaxRAMPercentage"
'

# 1GB container
docker run --rm --memory=1g --memory-swap=1g eclipse-temurin:21-jre-alpine sh -c '
  echo "cgroup memory.max: $(cat /sys/fs/cgroup/memory.max)"
  java -XX:+PrintFlagsFinal -version 2>&1 | grep -E "MaxHeapSize|MaxRAMPercentage"
  java -XX:MaxRAMPercentage=75.0 -XX:+PrintFlagsFinal -version 2>&1 | grep -E "MaxHeapSize|MaxRAMPercentage"
'
```

```text
# 256MB container
cgroup memory.max: 268435456
default:             MaxHeapSize = 132120576 (~126MB, small-container MinRAMPercentage 50% heuristic)
MaxRAMPercentage=75: MaxHeapSize = 201326592 (192MB)

# 1GB container
cgroup memory.max: 1073741824
default:             MaxHeapSize = 268435456 (256MB, default MaxRAMPercentage 25%)
MaxRAMPercentage=75: MaxHeapSize = 805306368 (768MB)
```

In containers of 1GB or larger, the default `MaxRAMPercentage=25.0` leaves 75% of your paid RAM unused by the heap (`256MB` out of `1GB`). On a Spring Boot service with moderate traffic, that default triggers frequent GC cycles and premature `OutOfMemoryError` failures even though three-quarters of the container's memory budget sits idle. Passing `-XX:MaxRAMPercentage=75.0` scales the heap to `768MB` while reserving `256MB` for Metaspace, thread stacks, and direct buffers—and automatically adjusts if you later resize the container to 2GB or 4GB without editing the Dockerfile.

## Kernel OOMKilled (137) vs. JVM OutOfMemoryError (1)

Two containers can crash under memory pressure in completely different ways: a **kernel cgroup kill (`ExitCode=137`)** versus a **controlled JVM `OutOfMemoryError` (`ExitCode=1`)**. Knowing which layer pulled the trigger tells you whether to inspect Java heap retention or native/off-heap allocations.

Compile a small Java allocator (`javac OomTest.java`) and run both modes inside a `128m` container to reproduce the two failure paths side by side:

```java
// OomTest.java (reproduces direct vs. heap memory exhaustion)
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.List;

public class OomTest {
    public static void main(String[] args) {
        String mode = args.length > 0 ? args[0] : "direct";
        List<Object> list = new ArrayList<>();
        for (int i = 1; i <= 200; i++) {
            if ("direct".equals(mode)) {
                ByteBuffer buf = ByteBuffer.allocateDirect(8 * 1024 * 1024);
                for (int j = 0; j < buf.capacity(); j += 4096) buf.put(j, (byte) 1);
                list.add(buf);
            } else {
                byte[] b = new byte[8 * 1024 * 1024];
                for (int j = 0; j < b.length; j += 4096) b[j] = 1;
                list.add(b);
            }
            System.out.println("Allocated " + (i * 8) + " MB (" + mode + ")");
        }
    }
}
```

```bash
javac OomTest.java

# 1) Direct memory exceeds cgroup 128m -> kernel OOMKilled (137)
docker run --name w1-3-oom --memory=128m --memory-swap=128m \
  -v "$PWD:/app" -w /app eclipse-temurin:21-jre-alpine \
  java -XX:MaxDirectMemorySize=256m OomTest direct
docker inspect --format 'Status={{.State.Status}} ExitCode={{.State.ExitCode}} OOMKilled={{.State.OOMKilled}}' w1-3-oom

# 2) Heap capped safely inside 128m -> JVM OutOfMemoryError (1)
docker run --name w1-3-safe --memory=128m --memory-swap=128m \
  -v "$PWD:/app" -w /app eclipse-temurin:21-jre-alpine \
  java -Xmx64m OomTest heap
docker inspect --format 'Status={{.State.Status}} ExitCode={{.State.ExitCode}} OOMKilled={{.State.OOMKilled}}' w1-3-safe
```

```text
# Case 1: Kernel OOMKilled (ExitCode 137)
Allocated 88 MB (direct)
Allocated 96 MB (direct)
Allocated 104 MB (direct)
Status=exited ExitCode=137 OOMKilled=true

# Case 2: JVM OutOfMemoryError (ExitCode 1)
Allocated 48 MB (heap)
Allocated 56 MB (heap)
Exception in thread "main" java.lang.OutOfMemoryError: Java heap space
	at OomTest.main(OomTest.java:14)
Status=exited ExitCode=1 OOMKilled=false
```

In Case 1, native direct memory pushed total RSS over `128m` after allocating `104 MB`, so the kernel killed the process instantly with `SIGKILL` (`128 + 9 = 137`). Because `SIGKILL` cannot be caught by user space, the JVM had no chance to flush logs, print a stack trace, or write a heap dump (`-XX:+HeapDumpOnOutOfMemoryError`).

In Case 2, capping heap at `64m`—safely below the `128m` cgroup ceiling—let the JVM detect the exhaustion itself and throw `java.lang.OutOfMemoryError` (`OOMKilled=false`). Pairing that cap with `-XX:+ExitOnOutOfMemoryError` ensures the container still exits cleanly so Docker or your orchestrator can restart it, while giving you the exact stack trace and `.hprof` dump needed for root-cause analysis.

## Trade-offs, Compose limits template, and production checklist

Applying the same rigid limits to every service backfires in two common scenarios:

- **Tight CPU `limits` on bursty, latency-sensitive APIs**: Because cgroup v2 `cpu.max` enforces quotas in 100ms slices, a Spring Boot service warming up its JIT compiler or handling a brief traffic spike can burn its quota in 20ms and sit frozen for the remaining 80ms—even while host CPU cores sit idle. For latency-sensitive APIs on dedicated hosts, set generous CPU ceilings or rely on relative CPU weights (`cpu_shares`) instead of aggressive hard caps.
- **Using `MaxRAMPercentage=75.0` blindly on tiny (`< 512MB`) or very large (`16GB+`) containers**: In a 256MB container, 75% leaves only 64MB for Metaspace, thread stacks, and native buffers—too narrow for most Spring Boot apps. At the other extreme, leaving 25% off-heap on a 16GB container wastes gigabytes of RAM unless your app actually needs massive direct buffers.

| Heap sizing approach | How it works | Strengths | When to avoid it |
| :--- | :--- | :--- | :--- |
| **JVM default (unset)** | 25% on `>= 1GB`, 50% `MinRAMPercentage` on small containers | Zero extra flags | Production containers `>= 1GB` (leaves 75% RAM idle) |
| **`-XX:MaxRAMPercentage=65–75`** | Scales heap automatically from cgroup `memory.max` | Resize container memory without editing Dockerfile | Tiny `< 512MB` or `16GB+` containers |
| **Fixed `-Xms` / `-Xmx`** | Pins heap ceiling in absolute bytes | Exact off-heap headroom accounting | Autoscaled or frequently resized container tiers |

Docker Compose applies `deploy.resources` directly on standalone hosts as well as Swarm clusters:

```yaml
# compose.yaml
services:
  api:
    image: my-org/order-service:latest
    environment:
      JAVA_TOOL_OPTIONS: >-
        -XX:MaxRAMPercentage=70.0
        -XX:InitialRAMPercentage=70.0
        -XX:+ExitOnOutOfMemoryError
        -XX:+HeapDumpOnOutOfMemoryError
        -XX:HeapDumpPath=/tmp/heapdump.hprof
    deploy:
      resources:
        limits:
          cpus: "2.0"
          memory: 1G
        reservations:
          cpus: "0.5"
          memory: 512M
    memswap_limit: 1G
```

Check these four items before rolling limits to production:

- [ ] Leave 25–35% headroom for non-heap memory—for Netty, WebFlux, or gRPC workloads with heavy direct-buffer usage, lower `MaxRAMPercentage` to 60–65% and bound `-XX:MaxDirectMemorySize` explicitly.
- [ ] Match `memswap_limit` to `memory` so JVM garbage collection never thrashes against disk swap.
- [ ] Verify `docker inspect --format '{{.State.OOMKilled}}'` before assuming `ExitCode=137` is an OOM—`docker stop` timeouts also send `SIGKILL` and exit with code 137.
- [ ] Align `requests` and `limits` with Kubernetes QoS classes (`Guaranteed` vs. `Burstable`) when migrating—see [Configuring Kubernetes probes, resource limits, and preStop graceful shutdown](/en/posts/kubernetes-probes-resource-limits-prestop-shutdown/).

## References

{% linkpreview "https://docs.docker.com/engine/containers/resource_constraints/" %}
{% linkpreview "https://docs.docker.com/reference/compose-file/deploy/#resources" %}
{% linkpreview "https://docs.kernel.org/admin-guide/cgroup-v2.html" %}
