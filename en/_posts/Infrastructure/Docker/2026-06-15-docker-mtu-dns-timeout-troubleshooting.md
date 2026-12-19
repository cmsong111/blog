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

The hardest Docker network bugs are not hard `Connection refused` failures—they are connections that succeed on TCP handshake and then hang or stall mid-flight:

1. **MTU mismatch (PMTU black hole)**: Short pings and tiny HTTP responses succeed, while TLS handshakes with large certificate chains or payloads over ~1.4KB hang until timeout. This happens whenever the host uplink (cloud VPC, WireGuard/OpenVPN tunnel, VXLAN overlay) has an MTU below 1500 while Docker bridges keep the 1500 default.
2. **5-second DNS timeouts**: Outbound API requests normally complete in milliseconds but periodically spike by exactly 5 seconds. On Alpine (`musl libc`), parallel IPv4 (`A`) and IPv6 (`AAAA`) UDP queries can race inside the Linux `conntrack` NAT table, dropping one packet until the 5-second resolver retry fires.

## How bridge MTU mismatches create a PMTU black hole

**MTU (Maximum Transmission Unit)** caps the largest IP packet an interface can transmit without fragmentation. If your container `eth0` and bridge assume MTU `1500` while the host's VPN or cloud interface only accepts `1400`, containers emit 1500-byte packets with the Don't Fragment (`DF`) flag set:

```mermaid
flowchart TD
    C["Container eth0 (MTU 1500)<br/>1480B payload + 20B IP header = 1500B (DF=1)"] --> B["Docker bridge (MTU 1500)"]
    B --> H["Host NIC / VPN tunnel (MTU 1400)<br/>Exceeds MTU → packet dropped"]
    H -.->|"ICMP Fragmentation Needed (blocked by firewall)"| C
```

Normally, Path MTU Discovery relies on routers returning `ICMP Type 3 Code 4 (Fragmentation Needed)` so the sender shrinks its segment size. When cloud security groups or host firewalls drop ICMP blanket-style, those error messages never arrive and TCP stalls indefinitely.

## Reproducing the MTU boundary locally with ping -M do

Creating a custom Docker bridge with MTU `1400` demonstrates the exact byte boundary. Accounting for the 20-byte IPv4 header and 8-byte ICMP header (`28` bytes total), the maximum DF payload across a `1400`-byte link is `1400 - 28 = 1372` bytes:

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

> Note from testing: BusyBox `ping` inside `alpine:3.21` does not implement `-M do` (`ping: unrecognized option: M`). Use `nicolaka/netshoot` (see [Debugging Docker container networks with netshoot and tcpdump](/en/posts/docker-network-debugging-netshoot/)) whenever running DF path-MTU probes.
{: .prompt-info }

### Aligning Docker MTU globally or per Compose network

Match Docker's MTU to your host uplink MTU (found via `ip link show eth0`, e.g., `1450` or `1400`). Note that `/etc/docker/daemon.json`'s `"mtu"` applies **only to the default `docker0` bridge**; user-defined bridges and Compose networks do not inherit it and require `com.docker.network.driver.mtu` explicitly.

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

After updating `daemon.json`, restart Docker (`sudo systemctl restart docker`). For existing user-defined bridges or Compose networks, add `driver_opts` and recreate the network so the new MTU takes effect.

## Diagnosing 5-second Alpine (musl libc) DNS delays

Intermittent 5-second spikes inside `alpine:3.21` (`musl libc 1.2.5`) stem from how `musl`'s stub resolver differs from `glibc`:

- **Parallel A and AAAA queries**: `musl` sends IPv4 (`A`) and IPv6 (`AAAA`) UDP queries simultaneously from the same source port.
- **Linux `conntrack` NAT races**: When both UDP packets hit `iptables` SNAT/MASQUERADE at the exact same instant, one entry can collide and drop, forcing the client to wait for the 5-second DNS retry timeout.
- **Unsupported `glibc` workarounds**: Adding `options single-request-reopen` to `/etc/resolv.conf` fixes `glibc`, but `musl` ignores that option completely.

Inspecting `alpine:3.21` on a user-defined bridge shows the active `musl` version and resolver config:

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

While Docker's `options ndots:0` avoids unnecessary search-domain loops, production services hitting `conntrack` DNS timeouts have three practical remedies:

| Mitigation | How it works | Trade-offs |
| :--- | :--- | :--- |
| **Switch to Debian slim** (`eclipse-temurin:21-jre-noble` / `debian-slim`) | Uses `glibc` resolver and honors `options single-request-reopen` | Adds tens of MB to image size, but eliminates `musl` DNS and native quirks |
| **Prefer IPv4 in JVM** (`-Djava.net.preferIPv4Stack=true`) | Skips unnecessary `AAAA` lookups on IPv4-only networks | Keeps Alpine's small footprint while removing parallel A/AAAA races |
| **Local DNS caching (CoreDNS / NodeLocal DNSCache)** | Resolves queries locally without UDP NAT `conntrack` contention | Standard fix for high-throughput Kubernetes clusters |

## Fast troubleshooting checklist

1. **Split timings with `curl`**: Run `curl -w 'dns=%{time_namelookup}s tcp=%{time_connect}s tls=%{time_appconnect}s ttfb=%{time_starttransfer}s\n' -o /dev/null -s https://target/` to tell whether the stall is DNS (`5.0s`) or TLS/payload transfer (MTU).
2. **Compare host vs. container MTU**: If the container bridge MTU exceeds the host uplink MTU, lower Docker's MTU to match or sit below the uplink.
3. **Probe with DF `ping`**: Use `netshoot` and `ping -c 1 -M do -s <MTU-28>` to confirm the exact passing payload size.
4. **Mitigate Alpine DNS races**: When `dns=5.0xxs` appears under load, add `-Djava.net.preferIPv4Stack=true` or move to a `glibc`-based slim runtime image.

## References

- [Docker Docs — Bridge network driver options (`com.docker.network.driver.mtu`)](https://docs.docker.com/engine/network/drivers/bridge/#options)
- [Docker Docs — Docker daemon configuration (`daemon.json` `mtu`)](https://docs.docker.com/reference/cli/dockerd/#daemon-configuration-file)
- [musl libc Wiki — Functional differences from glibc (DNS resolver)](https://wiki.musl-libc.org/functional-differences-from-glibc.html#Name-Resolver/DNS)
