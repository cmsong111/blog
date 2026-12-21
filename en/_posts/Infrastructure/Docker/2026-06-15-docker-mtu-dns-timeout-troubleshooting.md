---
title: "Fixing Docker MTU mismatches and 5-second Alpine DNS delays"
description: "Reproduce Docker bridge MTU mismatches with iputils ping -M do locally, fix PMTU black holes, and diagnose 5-second Alpine musl DNS latency."
date: 2026-06-15 12:00:00 +0900
tags: [docker, networking, dns, troubleshooting]
alt_url: /posts/docker-mtu-dns-timeout-troubleshooting/
mermaid: true
---

> Sometimes `curl` works instantly on the host while the exact same request inside a container stalls during TLS handshakes or adds an unexplained 5-second delay on external API calls. Both symptoms trace back to two classic container networking traps: **bridge MTU mismatches (PMTU black holes)** and **Alpine `musl` parallel DNS races**. Here is how to reproduce the MTU boundary locally and resolve both issues cleanly.

> All custom bridge MTU and `ping -M do` outputs below were verified on Docker Engine `29.9.3` (`linux/arm64`), `alpine:3.21` (`musl libc 1.2.5`), and `nicolaka/netshoot:latest`.
{: .prompt-info }

## Two stalls that only appear inside containers

The hardest Docker network bugs aren't clean `Connection refused` errors—they are connections where the TCP 3-way handshake succeeds, only for the request to hang mid-flight or spike unpredictably. In production, two recurring container-only symptoms explain most of these incidents:

1. **MTU mismatch (PMTU black hole)**: Short `ping` probes and small HTTP headers succeed right away, while TLS handshakes with multi-certificate chains or JSON payloads larger than ~1.4 KB stall until the client times out. This appears whenever the host uplink—such as a cloud VPC, WireGuard or OpenVPN tunnel, or VXLAN overlay—runs an MTU smaller than `1500` (`1450`, `1420`, or `1400`) while Docker's bridge interfaces stay at their default `1500`.
2. **5-second DNS timeouts**: Outbound calls to external APIs or internal hostnames normally resolve in a few milliseconds, yet periodically stall by almost exactly 5 seconds. On Alpine Linux (`musl libc`), parallel IPv4 (`A`) and IPv6 (`AAAA`) UDP queries can collide inside the Linux kernel's `conntrack` NAT table, silently dropping one packet until the resolver's 5-second retry timer fires.

Because both bugs leave basic connectivity checks looking green, guessing wastes hours. Separating the two starts with understanding what happens inside the bridge and stub resolver.

## How bridge MTU mismatches create a PMTU black hole

**MTU (Maximum Transmission Unit)** defines the largest IP packet an interface can transmit in a single frame without fragmentation. When your container `eth0` and Docker bridge assume MTU `1500`, but the host's VPN tunnel or cloud NIC only permits `1400`, the container sends 1500-byte TCP segments with the Don't Fragment (`DF`) flag set:

```mermaid
flowchart TD
    C["Container eth0 (MTU 1500)<br/>1480B payload + 20B IP header = 1500B (DF=1)"] --> B["Docker bridge (MTU 1500)"]
    B --> H["Host NIC / VPN tunnel (MTU 1400)<br/>Exceeds MTU → packet dropped"]
    H -.->|"ICMP Fragmentation Needed (blocked by firewall)"| C
```

On an open network, Path MTU Discovery (PMTUD) handles this automatically: the intermediate router drops the oversized packet and returns `ICMP Type 3 Code 4 (Fragmentation Needed)` so the sender shrinks its MSS and retransmits. In cloud VPCs and hardened corporate networks, however, security groups or host firewalls frequently block ICMP wholesale. Without that ICMP error, the container never learns its packets are being dropped, keeps retransmitting the same oversized TLS or HTTP segment, and eventually hits a read timeout—a classic **PMTU black hole**.

## Reproducing the MTU boundary locally with ping -M do

To observe the exact byte boundary locally, I created a user-defined Docker bridge with MTU `1400` and probed it with the Don't Fragment flag enabled. Because an IPv4 header takes 20 bytes and an ICMP header takes 8 bytes (`28` bytes total), the largest unfragmented ICMP payload that fits inside a `1400`-byte link is `1400 - 28 = 1372` bytes:

```bash
docker network create --driver bridge -o com.docker.network.driver.mtu=1400 demo-mtu-net
docker run -d --name demo-mtu-srv --network demo-mtu-net alpine:3.21 sleep 30

# Use netshoot (includes iputils ping with -M do)
docker run --rm --network demo-mtu-net nicolaka/netshoot sh -c '
  ip link show eth0 | head -n 2
  ping -c 1 -M do -s 1372 demo-mtu-srv | grep -E "bytes from|packets transmitted"
  ping -c 1 -M do -s 1373 demo-mtu-srv 2>&1 || echo "EXIT=$?"
'
```

```text
11: eth0@if140: <BROADCAST,MULTICAST,UP,LOWER_UP,M-DOWN> mtu 1400 qdisc noqueue state UP

# DF payload 1372 (1372 + 28 = 1400 -> succeeds)
1380 bytes from demo-mtu-srv.demo-mtu-net (172.26.0.2): icmp_seq=1 ttl=64 time=0.047 ms
1 packets transmitted, 1 received, 0% packet loss, time 0ms

# DF payload 1373 (1373 + 28 = 1401 -> rejected immediately)
PING demo-mtu-srv (172.26.0.2) 1373(1401) bytes of data.
ping: sendmsg: Message too large
1 packets transmitted, 0 received, +1 errors, 100% packet loss, time 0ms
EXIT=1
```

A single extra byte—`1373` instead of `1372`—crosses the 1400-byte wire limit and fails immediately with `Message too large`. In a real black hole where the bottleneck sits one hop past the bridge, the local interface accepts the 1500-byte packet, and the remote hop silently drops it instead of returning a local `sendmsg` error. Running `ping -M do -s <size>` against your actual upstream destination lets you binary-search the true path MTU in seconds.

> Note from testing: BusyBox `ping` inside `alpine:3.21` does not implement `-M do` and fails with `ping: unrecognized option: M`. Attach `nicolaka/netshoot` (see [Debugging Docker container networks with netshoot and tcpdump](/en/posts/docker-network-debugging-netshoot/)) whenever you need `iputils` `ping` for DF path-MTU probes.
{: .prompt-info }

### Aligning Docker MTU globally or per Compose network

Check your host uplink MTU first (`ip link show eth0`, for example `1450` or `1400`), then set Docker's bridge MTU to match or sit slightly below it. The critical detail many teams miss is that `/etc/docker/daemon.json`'s `"mtu"` key applies **only to the default `docker0` bridge**. User-defined bridges and Docker Compose networks do not inherit `"mtu"` from `daemon.json`; you must set `com.docker.network.driver.mtu` explicitly under `driver_opts`.

`/etc/docker/daemon.json` (default `docker0` bridge only):

```json
{
  "mtu": 1400
}
```

```yaml
# compose.yaml (user-defined bridge and Compose networks)
networks:
  app-net:
    driver: bridge
    driver_opts:
      com.docker.network.driver.mtu: "1400"
```

After updating `daemon.json`, restart the daemon (`sudo systemctl restart docker`). For existing user-defined bridges or Compose networks, adding `driver_opts` to `compose.yaml` doesn't retroactively modify an already-created bridge—you must tear down and recreate the network (`docker compose down && docker compose up -d`) so the new MTU applies to every container's `eth0`.

> Warning: Setting `"mtu": 1400` only in `/etc/docker/daemon.json` leaves every Compose network stuck at MTU `1500`. Conversely, don't blindly lower MTU to `1280` on a healthy `1500`-byte host link—excessively small MTUs split bulk transfers into more packets and add header overhead. Always match the actual host `ip link` and `ping -M do` measurement.
{: .prompt-warning }

## Diagnosing 5-second Alpine (musl libc) DNS delays

When `curl` shows that the stall happens during name resolution (`dns=5.0xxs`) rather than TLS or payload transfer, and the container runs on Alpine (`alpine:3.21`, `musl libc 1.2.5`), look at how `musl`'s stub resolver differs from `glibc`:

- **Parallel A and AAAA queries**: When resolving a hostname, `musl` fires IPv4 (`A`) and IPv6 (`AAAA`) UDP queries simultaneously from the **exact same source port**.
- **Linux `conntrack` NAT races**: Both UDP packets reach the host's `iptables` SNAT/MASQUERADE `conntrack` table at virtually the same microsecond. Under concurrency, the kernel can collide while inserting the two entries and drop one packet, forcing the resolver to wait out its default 5-second retry timeout before succeeding.
- **`glibc` workarounds are ignored**: Adding `options single-request-reopen` to `/etc/resolv.conf` fixes the same race on `glibc`, but `musl` does not implement that option and silently ignores it.

Inspecting `alpine:3.21` attached to a user-defined bridge shows the active `musl` version and the resolver file Docker injects:

```bash
docker run --rm --network demo-mtu-net alpine:3.21 sh -c '
  ldd --version 2>&1 | head -n 2
  cat /etc/resolv.conf
'
```

```text
musl libc (aarch64)
Version 1.2.5

nameserver 127.0.0.11
options ndots:0
```

Docker's embedded DNS (`127.0.0.11`) writes `options ndots:0` on user-defined bridges to avoid wasteful search-domain loops, which helps, but doesn't eliminate parallel `A`/`AAAA` NAT races to upstream resolvers. Production workloads hitting 5-second DNS spikes have three practical options:

| Mitigation | How it works | Trade-offs |
| :--- | :--- | :--- |
| **Switch to Debian slim** (`eclipse-temurin:21-jre-noble` / `debian-slim`) | Uses `glibc` resolver and honors `options single-request-reopen` | Adds tens of MB to image size, but eliminates `musl` DNS and native library quirks |
| **Prefer IPv4 in JVM** (`-Djava.net.preferIPv4Stack=true`) | Skips unnecessary `AAAA` lookups on IPv4-only networks | Keeps Alpine's small footprint while eliminating parallel `A`/`AAAA` races |
| **Local DNS caching (CoreDNS / NodeLocal DNSCache)** | Resolves queries over a local or TCP path without UDP NAT `conntrack` contention | Standard fix for high-throughput Kubernetes clusters |

Know **when not to use Alpine** as your production base image. If your service makes frequent outbound HTTP calls, runs in a dual-stack IPv6 environment, or loads JNI/native libraries, saving 30–50 MB on image size isn't worth chasing `musl` DNS timeouts and resolver quirks. Starting from `debian-slim` or `ubuntu-noble` (`glibc`) is the safer default for production backend workloads.

## Fast troubleshooting checklist

When container-only latency spikes or mid-flight hangs show up, walk through these four checks in order:

- [ ] **Split timings with `curl`**: Run `curl -w 'dns=%{time_namelookup}s tcp=%{time_connect}s tls=%{time_appconnect}s ttfb=%{time_starttransfer}s\n' -o /dev/null -s https://target/` to distinguish a 5-second `dns` spike from a `tls`/`ttfb` MTU stall.
- [ ] **Compare host vs. container MTU**: Inspect host `ip link` and container `eth0`; if the container MTU is higher, align both `daemon.json` (default bridge) and Compose `driver_opts` (user-defined bridges), then recreate existing networks.
- [ ] **Probe the wire boundary with DF `ping`**: Use `nicolaka/netshoot` and `ping -c 1 -M do -s <MTU-28> <target>` to verify the exact passing payload size before and after your fix.
- [ ] **Mitigate Alpine DNS races**: When `dns=5.0xxs` appears under load, add `-Djava.net.preferIPv4Stack=true` on IPv4-only JVM apps or switch to a `glibc`-based slim runtime image.

## References

{% linkpreview "https://docs.docker.com/engine/network/drivers/bridge/#options" %}
{% linkpreview "https://docs.docker.com/reference/cli/dockerd/#daemon-configuration-file" %}
{% linkpreview "https://wiki.musl-libc.org/functional-differences-from-glibc.html#Name-Resolver/DNS" %}
