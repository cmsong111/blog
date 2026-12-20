---
title: "Linux Netfilter hooks, iptables vs. nftables, and NAT flow"
description: "How Linux Netfilter's five hooks split INPUT and FORWARD, where DNAT and SNAT/MASQUERADE run, iptables-nft vs. nftables, and conntrack."
date: 2024-03-25 12:00:00 +0900
tags: [linux, networking, security, troubleshooting]
alt_url: /posts/linux-netfilter-iptables-nftables-nat-basics/
mermaid: true
---

> Blocking a port in `INPUT` or `ufw` while a published Docker port stays reachable—or placing a port-forwarding rule in the wrong chain—happens when you don't trace Linux's **Netfilter** hooks. This post maps the five hooks, `DNAT` vs. `SNAT`/`MASQUERADE`, `iptables-nft` vs. `nftables`, and `conntrack` stateful firewalls.

> Based on Linux Kernel 6.x (`Netfilter`, `nftables` / `iptables-nft`, and `conntrack`).
{: .prompt-info }

## 1. The five Netfilter hooks and packet paths

Whether you configure firewalls with `iptables`, `nftables`, `ufw`, or `firewalld`, every one of those tools programs the same in-kernel **Netfilter** framework. As packets travel through the Linux network stack, Netfilter exposes five hooks where filtering and address translation rules execute:

```mermaid
flowchart TD
    A["PREROUTING (DNAT)"] --> B{"Kernel routing"}
    B -->|"Local host"| C["INPUT (local process)"]
    B -->|"Other host / container"| D["FORWARD (routed traffic)"]
    E["OUTPUT (local egress)"] --> F["POSTROUTING (SNAT / MASQUERADE)"]
    D --> F
```

The **kernel routing decision** right after `PREROUTING` divides every inbound packet into one of two mutually exclusive paths:

- **Traffic destined for the host itself**: `PREROUTING → Routing → INPUT → Local process`
- **Traffic forwarded to another host or container**: `PREROUTING → Routing → FORWARD → POSTROUTING → Outbound NIC`
- **Traffic originated by a local process**: `Local process → Routing → OUTPUT → POSTROUTING → Outbound NIC`

This split explains one of the most notorious surprises in Linux server operations: why `ufw deny 8080` fails to block a Docker container published with `-p 8080:80`. Docker inserts a **`DNAT`** rule in **`PREROUTING`** that rewrites the packet's destination IP from the host's public IP to the container's private bridge IP (`172.17.0.x:80`). When the packet hits the routing decision one microsecond later, the kernel sees a non-local destination IP and routes it straight into **`FORWARD`**, never touching **`INPUT`** (where `ufw` places its default host rules). For Docker's `DOCKER-USER` chain and port-mapping behavior, see [Docker port mapping, EXPOSE, and host networking](/en/posts/docker-port-mapping-expose-host-network/).

## 2. `filter` vs. `nat` tables: `DNAT`, `SNAT`, and `MASQUERADE`

Packet filtering (`ACCEPT`, `DROP`, `REJECT`) belongs in the `filter` table (`INPUT`, `FORWARD`, `OUTPUT`), whereas address and port translation belongs in the `nat` table. Placing each NAT action on the right hook is mandatory because routing depends on destination addresses while egress interfaces determine source addresses:

| Translation | Rewrites | Hook (chain) | Common use |
| :--- | :--- | :--- | :--- |
| **`DNAT`** | Destination IP & port | **`PREROUTING`** (`OUTPUT` for local) | Port forwarding, Docker `-p`, inbound load balancing |
| **`SNAT`** | Source IP & port (static IP) | **`POSTROUTING`** | Private subnet egress via a fixed public IP |
| **`MASQUERADE`** | Source IP & port (dynamic egress IP) | **`POSTROUTING`** | Container and DHCP outbound internet NAT |

Think of the sequence geometrically: **`DNAT`** must happen in **`PREROUTING`** *before* the routing decision so the kernel forwards the packet toward the new destination (or in `OUTPUT` when a local host process initiates the connection). **`SNAT`** and **`MASQUERADE`** must happen in **`POSTROUTING`** *after* routing has already chosen the outgoing interface (`eth0`, `ens3`), so the kernel knows which egress IP to stamp onto the packet. Choose static `SNAT` over `MASQUERADE` on high-throughput gateways with fixed public IPs, because `MASQUERADE` performs an extra interface address lookup on each new connection.

Also note that `nat` rules only evaluate the **first packet** of a new connection. Once `conntrack` records the translation mapping, the kernel automatically rewrites every subsequent packet and reverse-translates reply packets without walking the `nat` table again.

## 3. `iptables-legacy`, `iptables-nft`, and `nftables`

Modern Debian 12, Ubuntu 24.04, and RHEL 9 kernels run **`nftables`** (`nf_tables`) as their native packet-filtering engine. For backward compatibility with existing scripts and orchestrators, distributions still ship the `iptables` CLI—but as **`iptables-nft`**, a translation wrapper that compiles `iptables` rules into `nf_tables` bytecode underneath.

```bash
# 1. Check whether iptables targets nf_tables or legacy xtables
iptables --version

# 2. Inspect filter and nat counters (packet & byte hits per rule)
sudo iptables -L -n -v --line-numbers
sudo iptables -t nat -L -n -v --line-numbers

# 3. Dump the unified nftables ruleset
sudo nft list ruleset
```

| Interface | Kernel backend | Strengths | Caveats |
| :--- | :--- | :--- | :--- |
| **`iptables-legacy`** | `xtables` | Legacy kernel compatibility | Full-table reload on edits; separate IPv4/IPv6 tools |
| **`iptables-nft`** | `nf_tables` | Familiar CLI on `nftables` backend | Mixing with `legacy` hides rules across tools |
| **`nftables` (`nft`)** | `nf_tables` | Unified `inet` IPv4/IPv6 tables, atomic swaps, fast sets | Standard for new hosts and automation |

With legacy `iptables`, every single rule insertion required downloading, modifying, and atomically replacing the entire table—a bottleneck that slowed down large Kubernetes clusters running `kube-proxy` in `iptables` mode. `nftables` eliminates linear chain scans with native hash sets and maps (`tcp dport { 22, 80, 443 }`), supports dual-stack IPv4/IPv6 inside a single `inet` family table, and reloads rulesets atomically via `nft -f`.

## 4. Stateful firewalling with `conntrack`

Without state tracking, allowing outbound HTTPS from a server would force you to leave inbound ephemeral ports (`32768`–`60999`) wide open for return packets. Netfilter's **`conntrack`** subsystem tracks every active TCP, UDP, and ICMP flow in a kernel hash table so a single `ct state established,related accept` rule permits return traffic automatically while blocking unsolicited inbound probes:

```nft
# /etc/nftables.conf (example)
table inet filter {
    chain input {
        type filter hook input priority 0; policy drop;

        iif "lo" accept
        ct state established,related accept
        ct state invalid drop

        tcp dport { 22, 80, 443 } accept
    }

    chain forward {
        type filter hook forward priority 0; policy drop;
    }

    chain output {
        type filter hook output priority 0; policy accept;
    }
}
```

Placing `ct state established,related accept` near the top of `input` also acts as a fast path: once a TCP handshake succeeds, subsequent packets in that flow match immediately on the second rule without evaluating dozens of port or IP allowlist entries below it.

When troubleshooting a dropped connection under a stateful firewall, remember that `conntrack` tracks connection tuples (`src IP`, `src port`, `dst IP`, `dst port`, `protocol`) with strict timeouts. Asymmetric routing—where outbound `SYN` packets leave through one gateway and return `SYN-ACK` packets arrive through a different interface or firewall—causes `conntrack` to flag the packet as `ct state invalid` and drop it silently. Checking live entries with `sudo conntrack -L` (or `sudo nft monitor trace` on a temporary trace rule) lets you watch the exact hook, chain, and verdict applied to a test packet in real time instead of guessing which rule fired.

Similarly, on Linux hosts running Docker or Kubernetes, check the `DOCKER-USER` chain before adding host-wide `FORWARD` drops. Docker guarantees that `DOCKER-USER` is evaluated before its own container routing rules, making it the safe place to restrict which external subnets can reach published container ports without breaking inter-container bridge traffic. For Kubernetes nodes, remember that `kube-proxy` in `iptables` or `nftables` mode continuously reconciles `PREROUTING` and `OUTPUT` service rules, so manual edits inside its chains get overwritten on the next sync cycle.

## 5. Patterns to avoid when editing firewall rules

Two operational mistakes account for most firewall-induced outages:

- **Mixing `iptables-legacy` and `iptables-nft` on the same host**: If Docker writes rules through `iptables-nft` while an older ops script invokes `iptables-legacy`, both backends run in parallel inside the kernel while neither CLI displays the other's rules. Audit `update-alternatives --display iptables` and keep every tool on one backend.
- **Applying `policy drop` remotely without a safety net**: One typo in an SSH allow rule locks you out of a cloud VM instantly. Always syntax-check with `nft -c -f /etc/nftables.conf` first, keep an existing SSH session open while testing a second login, and arm a 2-minute rollback timer (`systemd-run --on-active=120s nft flush ruleset` or `at`) before enforcing remote `drop` policies.

## 6. Production pitfalls and checklist

> **Watch for `nf_conntrack: table full, dropping packet` on busy NAT gateways or container nodes.** Bursts of short-lived HTTP or DNS connections can exhaust `net.netfilter.nf_conntrack_max` and silently drop new flows while CPU and bandwidth look idle. Monitor `/proc/sys/net/netfilter/nf_conntrack_count` against `nf_conntrack_max` alongside `dmesg`.
{: .prompt-warning }

- [ ] **Unify the backend**: Verify `iptables --version` and `nft list ruleset` don't split rules across `legacy` and `nf_tables`.
- [ ] **Separate `INPUT` from `FORWARD`**: Account for container and routed traffic entering `FORWARD` via `PREROUTING` `DNAT` instead of `INPUT`.
- [ ] **Debug with packet counters**: Use `iptables -L -n -v` or `nft` `counter` statements to confirm which exact rule is matching or dropping packets.
- [ ] **Monitor `conntrack` headroom**: Alert before `nf_conntrack_count / nf_conntrack_max` crosses 80%, and size `nf_conntrack_max` and `hashsize` appropriately on high-RPS NAT hosts.

### References

{% linkpreview "https://wiki.nftables.org/wiki-nftables/index.php/Netfilter_hooks" %}

{% linkpreview "https://man7.org/linux/man-pages/man8/iptables.8.html" %}

{% linkpreview "https://docs.kernel.org/networking/nf_conntrack-sysctl.html" %}
