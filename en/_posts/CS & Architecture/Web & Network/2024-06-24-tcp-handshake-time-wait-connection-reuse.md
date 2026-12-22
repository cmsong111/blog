---
title: "Why TCP keeps connections in TIME_WAIT"
description: "Understand TCP 3-way and 4-way handshakes, why TIME_WAIT persists after close, and how to diagnose ephemeral port exhaustion with HTTP connection pooling."
date: 2024-06-24 12:00:00 +0900
tags: [networking, linux, performance, troubleshooting]
alt_url: /posts/tcp-handshake-time-wait-connection-reuse/
mermaid: true
---

> When outbound API calls spike and your backend starts throwing `Cannot assign requested address` or random multi-second delays, the TCP connection lifecycle offers a useful place to start investigating. This post walks through Linux handshake queues, why `TIME_WAIT` lasts 2MSL, how to diagnose port exhaustion, and how to fix it with proper connection pooling.

> Environment reference: RFC 9293 (TCP), Linux Kernel 6.x, Spring Boot 3.2+ / Apache HttpClient 5.2+ / Java 21.
{: .prompt-info }

## TCP 3-way handshake and Linux kernel queues

TCP synchronizes sequence numbers (ISN) in both directions through a `SYN` -> `SYN-ACK` -> `ACK` 3-way handshake before entering the `ESTABLISHED` state. Inside the Linux kernel, every listening socket sits behind two separate queues that manage this transition:

1. **SYN Queue**: Holds half-open `SYN_RECV` connections where the server has received `SYN` and sent `SYN-ACK`. Its capacity is influenced by `net.ipv4.tcp_max_syn_backlog`.
2. **Accept Queue**: Holds fully established sockets after the final `ACK` arrives. Its size is capped at `min(backlog, net.core.somaxconn)`, and entries only drain when the server process calls `accept()`.

When traffic spikes and the Accept Queue fills up, Linux can drop a new `SYN` or, with the default `tcp_abort_on_overflow = 0`, leave a final `ACK` unprocessed. Retransmissions can delay connection setup by 1 second, then 3 seconds, depending on the client's RTO backoff.

Notice how the application and kernel caps interact: even if you raise `net.core.somaxconn` to 4096, a Tomcat or Nginx listener that calls `listen(fd, 128)` still caps its Accept Queue at 128. Both the application `backlog` setting and the kernel `somaxconn` limit must be raised together when tuning for bursty inbound traffic. If the SYN Queue fills under a flood, Linux falls back to SYN cookies (`net.ipv4.tcp_syncookies = 1`) rather than dropping every new handshake, though SYN cookies disable some TCP options such as window scaling.

## The 4-way close and why TIME_WAIT remains after close

Closing a TCP connection tears down each direction independently in the four steps shown below. The side that sends the first `FIN` performs an **Active Close**; the side that receives it performs a **Passive Close**.

```mermaid
sequenceDiagram
    participant C as Client
    participant S as Server
    C->>S: FIN (Active Close)
    Note over C: FIN_WAIT_1
    S-->>C: ACK
    Note over S: CLOSE_WAIT
    Note over C: FIN_WAIT_2
    S->>C: FIN (Passive Close)
    Note over S: LAST_ACK
    C-->>S: Final ACK
    Note over C: TIME_WAIT (Linux 60 s)
    Note over S: CLOSED
```

After sending the final `ACK`, the Active Close side doesn't transition straight to `CLOSED`. It stays in **`TIME_WAIT`** for **2MSL** (Linux 6.12 sets `TCP_TIMEWAIT_LEN` to 60 seconds) for two specific reasons:

- **Protecting the final ACK**: If the final `ACK` gets lost on the network, the peer stuck in `LAST_ACK` will retransmit its `FIN`. If the Active Close socket had already vanished, the kernel would reply with `RST`, causing an abnormal close on the peer. Holding `TIME_WAIT` gives the kernel time to resend the `ACK`.
- **Preventing stale packet corruption**: If a new connection immediately reuses the exact same 4-tuple `(src IP, src port, dst IP, dst port)`, delayed packets from the old connection could arrive late and corrupt the new byte stream. Waiting 2MSL lets old segments drain from the network.

In incident rooms, `TIME_WAIT` and `CLOSE_WAIT` get mixed up constantly, even though they have opposite root causes and fixes:

| Dimension | TIME_WAIT | CLOSE_WAIT |
| :--- | :--- | :--- |
| **Which side enters it** | Active Close (initiated shutdown) | Passive Close (received `FIN`) |
| **Root cause** | Normal TCP close safety window | Peer sent FIN, waiting for the local application to close |
| **Lifetime** | Automatically reclaimed after 2MSL (60 s) | Until the local application closes the socket |
| **Failure symptom** | Ephemeral port exhaustion | File descriptor (FD) exhaustion |
| **Primary fix** | HTTP Keep-Alive and connection pooling | Fix stream/client closing and timeouts |

## Diagnosing ephemeral port exhaustion on Linux

A backend service that calls external APIs at high volume frequently acts as the Active Close side. For each outbound connection, Linux allocates an ephemeral port from `net.ipv4.ip_local_port_range` (default `32768 60999`, giving 28,232 ports).

Opening 500 connections per second from one source IP to one destination and closing each from the client side would require around 30,000 ephemeral ports over 60 seconds. This is an estimate. Actual counts depend on close behavior and reuse. Because TCP identifies a connection by its full 4-tuple `(src IP, src port, dst IP, dst port)`, port exhaustion happens per `(dst IP, dst port)` target—not globally across every external host your service talks to. Calling one internal API gateway or NATed database endpoint at high volume hits the wall much sooner than traffic spread across dozens of destinations. When automatic port allocation runs out, Linux `connect()` can return `EADDRNOTAVAIL`.

These Linux diagnostic commands use an example destination IP. Replace it with the address you are investigating.

```bash
# 1. Count sockets grouped by TCP state
ss -tan | awk 'NR>1 {cnt[$1]++} END {for (s in cnt) print s, cnt[s]}' | sort -k2 -nr

# 2. Count TIME-WAIT sockets pinned to a specific destination
ss -Htan state time-wait dst 10.20.30.40:443 | wc -l

# 3. Inspect ephemeral port range, Accept Queue limits, and TIME_WAIT reuse flag
sysctl net.ipv4.ip_local_port_range net.core.somaxconn net.ipv4.tcp_max_syn_backlog net.ipv4.tcp_tw_reuse

# 4. Check cumulative Accept Queue overflows and drops
nstat -az TcpExtListenOverflows TcpExtListenDrops
```

`nstat -az` shows cumulative counts. Compare readings before and after the incident interval to see what increased.

## Fixing port exhaustion with HTTP connection pooling

HTTP persistent connections and pooling let requests reuse `ESTABLISHED` sockets, reducing handshakes and `TIME_WAIT` buildup. This configuration example uses the `RestClient.Builder` available in Spring Boot 3.2 and up with Apache HttpClient 5.2 or later. Spring destroys the request factory at shutdown, closing the pool and its idle eviction thread.

```kotlin
// src/main/kotlin/com/example/config/HttpClientConfig.kt
package com.example.config

import org.apache.hc.client5.http.config.ConnectionConfig
import org.apache.hc.client5.http.impl.classic.HttpClients
import org.apache.hc.client5.http.impl.io.PoolingHttpClientConnectionManagerBuilder
import org.apache.hc.core5.util.TimeValue
import org.apache.hc.core5.util.Timeout
import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Configuration
import org.springframework.http.client.HttpComponentsClientHttpRequestFactory
import org.springframework.web.client.RestClient

@Configuration(proxyBeanMethods = false)
class HttpClientConfig {

    @Bean
    fun externalRequestFactory(): HttpComponentsClientHttpRequestFactory {
        val connConfig = ConnectionConfig.custom()
            .setConnectTimeout(Timeout.ofSeconds(2))
            .setSocketTimeout(Timeout.ofSeconds(5))
            .setTimeToLive(TimeValue.ofMinutes(3))
            .build()

        val manager = PoolingHttpClientConnectionManagerBuilder.create()
            .setDefaultConnectionConfig(connConfig)
            .setMaxConnTotal(200)
            .setMaxConnPerRoute(50)
            .build()

        val httpClient = HttpClients.custom()
            .setConnectionManager(manager)
            .evictExpiredConnections()
            .evictIdleConnections(TimeValue.ofSeconds(30))
            .build()

        return HttpComponentsClientHttpRequestFactory(httpClient)
    }

    @Bean
    fun externalRestClient(
        builder: RestClient.Builder,
        externalRequestFactory: HttpComponentsClientHttpRequestFactory,
    ): RestClient = builder.requestFactory(externalRequestFactory).build()
}
```

**Local run.** I used this configuration with Java 21, Kotlin 1.9.25, Spring Framework 6.2.19, and HttpClient 5.5.2 to send two GETs to the same test server. Both returned 200 and arrived from the same client-side port. Closing the Spring context shut down the pool. The `ss` commands and port exhaustion estimate above are separate Linux diagnostics.

Three settings here matter most in practice:

- **`maxConnPerRoute`**: Apache HttpClient's default per-route cap is tiny (5 connections). If most of your outbound traffic hits one partner API or internal gateway, raise `maxConnPerRoute` to match your concurrency target.
- **`evictIdleConnections`**: Set your client idle eviction shorter than the upstream server's Keep-Alive timeout (for example, 30 s when Nginx is at 65 s or AWS ALB is at 60 s). This reduces the chance of borrowing a socket the upstream has already closed.
- **`timeToLive`**: Cap the total lifetime of a pooled socket (3 minutes above) even when it stays busy. Behind cloud load balancers or Kubernetes services whose backend IPs rotate via DNS, an unbounded connection lifetime pins traffic to old nodes until a socket error forces a reconnect.

## When not to rely on kernel tweaks and production pitfalls

> On Linux 6.12, the default `tcp_tw_reuse` value of `2` applies to loopback. Setting `1` allows reuse beyond loopback when safe. The timestamp problem with multiple hosts behind NAT applied to [`tcp_tw_recycle`](https://github.com/torvalds/linux/commit/4396e46187ca5070219b81773c4e65088dac50cc), which Linux removed in 4.12.
{: .prompt-warning }

Don't reach for `sysctl` flags as your first move. Widening `ip_local_port_range` or enabling `tcp_tw_reuse` is a reasonable stopgap for short-lived CLI workers or legacy binaries that can't pool connections, but it only hides a connection leak in a long-running backend. And if you see `CLOSE_WAIT` climbing instead of `TIME_WAIT`, no kernel parameter will help—check your application code to confirm every HTTP response `InputStream` is closed cleanly via `use` or `try-with-resources`.

Keep this diagnostic checklist handy during network incidents:

- [ ] Run `ss -tan` first to separate `TIME_WAIT` (active close / no pooling) from `CLOSE_WAIT` (unclosed streams).
- [ ] Check `nstat -az TcpExtListenOverflows` when clients report sudden 1 s or 3 s connect stalls.
- [ ] Size `maxConnPerRoute` and `maxConnTotal` explicitly on your HTTP client instead of relying on library defaults.
- [ ] Keep client idle eviction strictly shorter than upstream proxy/load-balancer idle timeouts.

## References

{% linkpreview "https://datatracker.ietf.org/doc/html/rfc9293" %}

{% linkpreview "https://docs.kernel.org/networking/ip-sysctl.html" %}

- [Spring Framework 6.1 - HttpComponentsClientHttpRequestFactory](https://docs.spring.io/spring-framework/docs/6.1.x/javadoc-api/org/springframework/http/client/HttpComponentsClientHttpRequestFactory.html#destroy())
- [iproute2 - ss](https://man7.org/linux/man-pages/man8/ss.8.html)
- [Linux 6.12 - SNMP counters](https://docs.kernel.org/6.12/networking/snmp_counter.html#tcpextlistenoverflows-and-tcpextlistendrops)
