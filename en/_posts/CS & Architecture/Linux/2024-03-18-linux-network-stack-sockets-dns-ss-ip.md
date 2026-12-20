---
title: "Linux network stack basics, DNS resolution, and ss/ip triage"
description: "Inspecting interfaces, routes, and sockets with ip and ss, tracing nsswitch.conf, /etc/hosts, and resolv.conf, and 4-step triage."
date: 2024-03-18 12:00:00 +0900
tags: [linux, networking, dns, troubleshooting]
alt_url: /posts/linux-network-stack-sockets-dns-ss-ip/
mermaid: true
---

> When outbound API calls time out or a service fails to bind a port, replacing legacy `ifconfig` and `netstat` with `ip` and `ss`—and tracing the real DNS lookup chain (`/etc/nsswitch.conf` → `/etc/hosts` → `/etc/resolv.conf`)—isolates the failing layer quickly.

> Based on Linux Kernel 6.x (`iproute2` `ip`/`ss`, `glibc` NSS, Debian 12 / Ubuntu 24.04 LTS).
{: .prompt-info }

## 1. Network interfaces and routing with `ip`

Modern Debian, Ubuntu, and RHEL installations ship **`iproute2` (`ip`, `ss`)** by default and no longer install legacy `net-tools` (`ifconfig`, `route`, `netstat`). Beyond availability, `ip` reads full kernel routing tables, multiple IPv4/IPv6 addresses per NIC, and container virtual links that `ifconfig` truncates or hides.

Four interface types account for almost every host and container layout you will inspect:

- **`lo` (Loopback)**: Internal host-only interface (`127.0.0.1`, `::1`). Packets never leave memory or hit a physical NIC.
- **Physical / virtual NICs (`eth0`, `ens3`, `enp0s3`)**: Primary Ethernet or cloud VPC interfaces carrying external traffic.
- **`veth` pairs (`veth*`)**: Virtual Ethernet cables with two ends—one inside a container's network namespace, the other plugged into a host bridge.
- **Software Bridges (`docker0`, `br-*`, `cni0`)**: Virtual Layer-2 switches inside the Linux kernel connecting container `veth` ends to the host routing stack.

Three `ip` commands tell you the complete interface and routing picture in seconds:

```bash
# 1. Compact view of interface state (UP/DOWN) and IP addresses
ip -br addr

# 2. Inspect routing table and default gateway
ip route

# 3. Ask the kernel which interface (dev) and source IP (src) reach a destination
ip route get 1.1.1.1
```

On multi-homed cloud hosts running VPN tunnels, Kubernetes CNI overlays, or multiple Docker bridges, **`ip route get <IP>`** eliminates guesswork. Instead of reading 30 CIDR rows by eye and miscalculating longest-prefix match, you ask the kernel directly which `via` gateway, `dev` interface, and `src` IP it selects for that exact destination.

## 2. Replacing `netstat` with `ss`

`netstat` works by reading and parsing plain-text tables in `/proc/net/tcp`. On a busy API gateway or Redis node with 50,000 open sockets, `netstat` can freeze for several seconds and burn CPU just formatting output. **`ss` (Socket Statistics)** talks directly to the kernel's binary `netlink` (`tcp_diag`) interface and returns the same snapshot in milliseconds.

| Goal | `ss` command | Key columns |
| :--- | :--- | :--- |
| **Listening TCP/UDP ports and owning processes** | `ss -lntup` (with `sudo`) | `Local Address:Port`, `Process` |
| **Accept Queue backlog on port 8080** | `ss -lnt '( sport = :8080 )'` | `Recv-Q` (queued) vs. `Send-Q` (cap) |
| **TCP connection state distribution** | `ss -ant \| awk 'NR>1 {print $1}' \| sort \| uniq -c` | `ESTAB`, `TIME-WAIT`, `CLOSE-WAIT` |

Three socket signals show up repeatedly during production incidents:

1. **Loopback-only bind (`127.0.0.1:8080`)**: When `ss -lntup` shows `127.0.0.1:8080` instead of `0.0.0.0:8080` or `[::]:8080`, local `curl localhost:8080` succeeds while external load balancers and sibling containers get `Connection refused`.
2. **Accept Queue saturation (`Recv-Q` approaching `Send-Q`)**: On `LISTEN` sockets, `Recv-Q` is the number of completed 3-way-handshake connections waiting for the app to call `accept()`, and `Send-Q` is the effective backlog limit (clamped by `net.core.somaxconn`). If `Recv-Q` stays near `Send-Q`, your application worker pool is saturated and new clients start timing out.
3. **Climbing `CLOSE-WAIT` sockets**: `CLOSE-WAIT` means the remote peer sent `FIN`, the kernel acknowledged it, and your local process still hasn't called `close()`. Unlike `TIME-WAIT` (which expires automatically), rising `CLOSE-WAIT` counts almost always point to an application-level socket or HTTP connection-pool leak. For TCP state transitions and `TIME_WAIT` tuning, see [TCP 3-way handshake, TIME_WAIT, and connection reuse](/en/posts/tcp-handshake-time-wait-connection-reuse/).

## 3. How Linux resolves hostnames: `nsswitch.conf` → `hosts` → `resolv.conf`

When an application calls `getaddrinfo()` (inside `glibc`, the JVM, Python, or Go's cgo resolver), Linux does not jump straight to a DNS server. It walks the **Name Service Switch (NSS)** chain in order:

```mermaid
flowchart TD
    A["Application (getaddrinfo)"] --> B["/etc/nsswitch.conf (hosts: order)"]
    B -->|"1st: files"| C["/etc/hosts lookup"]
    C -->|"No match"| D["2nd: dns (/etc/resolv.conf)"]
    D -->|"UDP/TCP 53 query"| E["Local stub or upstream DNS server"]
```

Checking a Debian 12 host confirms the active configuration and resolution result:

```bash
grep '^hosts:' /etc/nsswitch.conf
cat /etc/resolv.conf
getent hosts localhost
```

```text
hosts:          files mdns4_minimal [NOTFOUND=return] dns

nameserver 127.0.0.1

::1             localhost
```

Two practical rules save hours during DNS incidents:

1. **Test with `getent hosts`, not only `dig` or `nslookup`**: `dig` and `nslookup` send raw queries straight to the nameserver in `/etc/resolv.conf` and completely ignore `/etc/hosts` and `/etc/nsswitch.conf`. If a stale entry in `/etc/hosts` is hijacking traffic to an old IP, `dig` will show the new IP while your app keeps hitting the old one. `getent hosts <domain>` runs the exact `glibc` NSS pipeline your services use.
2. **Audit `search` and `ndots` in `/etc/resolv.conf`**: `options ndots:5` (Kubernetes's default) tells the resolver that any hostname with fewer than 5 dots should be tested against every `search` suffix first (`api.example.com.default.svc.cluster.local`, `api.example.com.svc.cluster.local`, and so on) before querying the external FQDN. That multiplies DNS UDP traffic and can trigger CoreDNS throttling or conntrack drops. For container DNS and MTU failure modes, see [Docker bridge networking and service discovery](/en/posts/docker-network-bridge-service-discovery/) and [Troubleshooting Docker MTU and DNS timeouts](/en/posts/docker-mtu-dns-timeout-troubleshooting/).

## 4. A 4-step connectivity triage workflow

When a backend call fails with a vague timeout or connect exception, walk bottom-up through four deterministic checks instead of guessing:

```bash
# 1. Verify full-path DNS resolution (NSS + /etc/hosts + DNS)
getent hosts api.example.com

# 2. Verify kernel routing decision (gateway, egress NIC, source IP)
ip route get <RESOLVED_IP>

# 3. Verify TCP 3-way handshake with a 3s timeout
nc -vz -w 3 <RESOLVED_IP> 443

# 4. Inspect local socket state (SYN-SENT, ESTAB, CLOSE-WAIT)
ss -ant '( dport = :443 )'
```

Read step 3's error message carefully—it immediately separates two completely different network failures:

- **`Connection refused` (fast, milliseconds)**: Packets reached the destination host and the kernel replied with TCP `RST`. Either the target service is down, it bound to `127.0.0.1` instead of `0.0.0.0`, or a firewall explicitly returned `REJECT`.
- **`Operation timed out` (stalls until timeout)**: `ss -ant` shows sockets stuck in `SYN-SENT`. Packets are being silently swallowed by a security group `DROP` rule, asymmetric routing, a dead intermediate gateway, or a Path MTU black hole.

## 5. Why `ping` is an unreliable service check

Testing a broken API with `ping api.example.com` produces both false negatives and false positives. Cloud load balancers, NAT gateways, and hardened VPC security groups routinely block ICMP Echo (`ping`) while forwarding TCP 443 normally—making healthy services look "down." Conversely, a host can reply to `ping` while its NGINX or Spring Boot process is crashed, overloaded on its accept queue, or blocked on port 443.

Always test the real transport protocol and port with `nc -vz -w 3` or `curl -v --connect-timeout 3`. When debugging intermittent latency or packet loss beyond a single handshake, follow up with `ss -ti '( dport = :443 )'` to inspect per-socket kernel TCP metrics (`rtt`, `retrans`, `cwnd`, and `pmtu`). Spiking retransmission counts or an unexpectedly small `pmtu` value immediately points you to congestion or encapsulation overhead on the network path rather than application code.

For TLS endpoints, `curl -v --connect-timeout 3 https://api.example.com/health` goes one step further by separating DNS lookup time, TCP connect time, TLS handshake failure (expired certificate or wrong SNI), and HTTP status codes in one trace.

## 6. Production pitfalls and checklist

> **Don't hand-edit `/etc/resolv.conf` when it's a symlink managed by `systemd-resolved` or NetworkManager.** Run `ls -l /etc/resolv.conf` first; direct edits to `/run/systemd/resolve/stub-resolv.conf` disappear on DHCP renewal or reboot. Configure persistent DNS through `netplan`, NetworkManager, or `/etc/systemd/resolved.conf.d/` instead.
{: .prompt-warning }

- [ ] **Verify bind addresses**: Confirm `ss -lntup` shows `0.0.0.0` (or the intended interface), not `127.0.0.1`.
- [ ] **Test DNS with `getent hosts`**: Match your application's actual `glibc` NSS lookup order before trusting `dig` alone.
- [ ] **Test real TCP ports**: Use `ip route get`, `nc -vz`, and `curl -v` instead of relying on `ping`.
- [ ] **Monitor `Recv-Q` and `CLOSE-WAIT`**: Catch accept-queue saturation and application socket leaks before clients see timeouts.

### References

{% linkpreview "https://man7.org/linux/man-pages/man8/ss.8.html" %}

{% linkpreview "https://man7.org/linux/man-pages/man8/ip-route.8.html" %}

{% linkpreview "https://man7.org/linux/man-pages/man5/nsswitch.conf.5.html" %}
