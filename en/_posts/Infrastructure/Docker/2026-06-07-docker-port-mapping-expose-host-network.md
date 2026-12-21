---
title: "Docker EXPOSE vs -p port mapping and host networking"
description: "Verify how Dockerfile EXPOSE differs from -p bindings locally, why 0.0.0.0 bypasses Ubuntu UFW via iptables, and when --network host makes sense."
date: 2026-06-07 12:00:00 +0900
tags: [docker, networking, linux]
alt_url: /posts/docker-port-mapping-expose-host-network/
mermaid: true
---

> Declaring `EXPOSE 80` in a Dockerfile never publishes a port on the host machine. Conversely, passing `-p 8080:80` without a host IP binds to both `0.0.0.0` and `::`, which bypasses default Ubuntu UFW firewall rules and exposes internal services to the internet. Here is what `docker inspect` shows for each mode, how `iptables` routes published ports, and when to use `--network host`.

> All `docker inspect` and `curl` outputs below were verified on Docker Engine `29.9.3` (`linux/arm64`) with `nginx:1.30-alpine`. The UFW and `DOCKER-USER` `iptables` behavior applies to Linux hosts (Ubuntu/Debian).
{: .prompt-info }

## Why EXPOSE does not publish ports

`EXPOSE` is one of the most misunderstood Dockerfile instructions. Adding `EXPOSE 8080` looks like a network rule, so engineers often assume it opens port `8080` on the host automatically. In reality, **`EXPOSE` only writes metadata into the image config** documenting which port the containerized process intends to listen on—it publishes nothing on the host network stack.

To see the exact difference in runtime metadata and socket bindings, I launched three containers from the same `nginx:1.30-alpine` image (which already declares `EXPOSE 80`) and inspected them with `docker inspect`:

```bash
# 1) EXPOSE only (no -p flag)
docker run -d --name demo-expose-only nginx:1.30-alpine

# 2) Published on loopback (127.0.0.1) only
docker run -d --name demo-pub-loopback -p 127.0.0.1:18081:80 nginx:1.30-alpine

# 3) Host IP omitted (-p 18082:80) -> binds all interfaces (0.0.0.0 and ::)
docker run -d --name demo-pub-all -p 18082:80 nginx:1.30-alpine

docker inspect --format 'expose-only: Exposed={{json .Config.ExposedPorts}} Ports={{json .NetworkSettings.Ports}}' demo-expose-only
docker inspect --format 'pub-loopback: Ports={{json .NetworkSettings.Ports}}' demo-pub-loopback
docker inspect --format 'pub-all: Ports={{json .NetworkSettings.Ports}}' demo-pub-all
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:18081/
```

```text
expose-only:  Exposed={"80/tcp":{}} Ports={"80/tcp":null}
pub-loopback: Ports={"80/tcp":[{"HostIp":"127.0.0.1","HostPort":"18081"}]}
pub-all:      Ports={"80/tcp":[{"HostIp":"0.0.0.0","HostPort":"18082"},{"HostIp":"::","HostPort":"18082"}]}
200
```

Three details stand out immediately from the inspect output:

- `demo-expose-only` lists `80/tcp` under `ExposedPorts`, yet `NetworkSettings.Ports` is `null`. The host can't reach it directly; only peer containers attached to the same user-defined bridge network can connect to its container IP or DNS name on port `80`.
- `demo-pub-loopback` binds strictly to `127.0.0.1:18081`, answering local `curl` requests with HTTP `200` while staying unreachable from external network interfaces.
- `demo-pub-all` omits the host IP prefix, and Docker silently binds every IPv4 (`0.0.0.0`) and IPv6 (`::`) interface on the host.

The only CLI option that acts on `EXPOSE` metadata directly is `docker run -P` (uppercase), which publishes every exposed port in the image onto random ephemeral host ports. In production Compose files, always declare explicit `-p` mappings (or omit them entirely for internal services) rather than relying on `EXPOSE`.

## Under the hood of -p: iptables DNAT and docker-proxy

When you run a container with `-p 8080:80` on a Linux host, Docker wires up two separate packet paths so both remote clients and local host processes can reach the container:

1. **External traffic (`iptables` NAT `PREROUTING` → `DOCKER` chain)**: Packets arriving on the host's external NIC for port `8080` hit `netfilter` `PREROUTING`, where DNAT rewrites the destination address and port to the container's bridge IP (`172.17.0.2:80`). Because the rewritten destination is no longer the host itself, the kernel routes the packet through the `FORWARD` chain toward the container's `veth` interface on `docker0` or a custom `br-*` bridge.
2. **Host-local traffic (`OUTPUT` chain / `docker-proxy`)**: Connections initiated from the host itself toward `127.0.0.1:8080` don't pass through `PREROUTING`. Instead, Docker handles them via `OUTPUT` chain DNAT rules or its userland `docker-proxy` listener bound to the host port.

```mermaid
flowchart TD
    Ext["External client request<br/>(HostIP:18082)"] --> Pre["iptables PREROUTING<br/>DNAT -> 172.17.0.2:80"]
    Pre --> Fwd["iptables FORWARD chain"]
    Fwd --> DUser["1. DOCKER-USER chain<br/>(custom allow/deny rules)"]
    DUser --> Docker["2. DOCKER chain<br/>(permits published container port)"]
    Docker --> Cont["Container eth0:80"]
    UFW["Default UFW rules<br/>(INPUT chain — bypassed!)"] -.->|"Not on FORWARD path"| Pre
```

## Why 0.0.0.0 bindings bypass Ubuntu UFW firewalls

A classic Linux VPS security incident starts cleanly: an operator enables `ufw default deny incoming`, allows only ports `80`, `443`, and `22`, and assumes the box is locked down. Weeks later, someone starts PostgreSQL or Redis with `-p 5432:5432` for quick debugging—and **port `5432` immediately becomes reachable from the public internet despite UFW**.

The packet flow diagram above explains why:

- UFW's default inbound deny policy attaches to the **`INPUT` chain**, which only filters packets whose final destination is the host itself.
- Docker's `-p 5432:5432` rule rewrites incoming packets in **`PREROUTING`** to the container's bridge IP before `INPUT` is ever evaluated, sending them straight through the **`FORWARD` chain** where Docker's own `DOCKER` chain accepts them.

You have two reliable ways to close this exposure:

1. **Bind to `127.0.0.1` by default**: For databases, Redis, internal admin tools, or backend services sitting behind a host Nginx/Caddy reverse proxy or SSH tunnel, always prefix the mapping with `127.0.0.1:` (for example, `-p 127.0.0.1:5432:5432`). Loopback bindings never accept external packets on public NICs.
2. **Filter published ports in the `DOCKER-USER` chain**: If external clients must reach a published container port only from specific CIDR ranges, insert rules into **`DOCKER-USER`**. Docker always evaluates `DOCKER-USER` before its own `DOCKER` chain and preserves your rules across daemon restarts:

```bash
# Example: allow only new inbound connections from 10.0.0.0/8 on external NIC eth0
sudo iptables -I DOCKER-USER -i eth0 -m conntrack --ctstate NEW ! -s 10.0.0.0/8 -j DROP
```

> **Watch out for missing `--ctstate NEW` and IPv6 (`ip6tables`) gaps.**
> If you omit `-m conntrack --ctstate NEW` from a `DOCKER-USER` drop rule, the firewall also drops `ESTABLISHED,RELATED` return packets for outbound requests initiated by your containers, breaking external API calls and package downloads. Also note that omitting the host IP in `-p` binds IPv6 (`::`) alongside IPv4 (`0.0.0.0`) as seen in `docker inspect` above—on IPv6-enabled Linux servers, mirror your `DOCKER-USER` rules in `ip6tables` so IPv6 traffic doesn't slip past.
{: .prompt-warning }

## When --network host helps and when to avoid it

Launching a container with `--network host` skips creating an isolated network namespace (`netns`), `veth pair`, and `iptables` NAT layer entirely. The containerized process shares the host's network stack directly: if your app listens on port `8080`, host port `8080` opens immediately without any `-p` flag.

| Criteria | Bridge + `-p 127.0.0.1` | Bridge + `-p 0.0.0.0` | `--network host` |
| :--- | :--- | :--- | :--- |
| **Network isolation** | Isolated (local only) | Isolated (externally reachable) | **None** (shares host NICs) |
| **NAT overhead** | `iptables` DNAT | `iptables` DNAT | **None** (lowest latency) |
| **Port collision risk** | Avoidable via host mapping | Avoidable via host mapping | **High** (no two apps on same port) |
| **UFW `INPUT` enforcement** | Safe (loopback only) | **Bypassed** (needs `DOCKER-USER`) | **Enforced** (hits host `INPUT`) |
| **Docker Desktop support** | Native | Native | Limited (Linux VM host by default) |

Knowing **when not to use `--network host`** prevents painful deployment bottlenecks. Avoid it for standard Spring Boot APIs, PostgreSQL, or Redis containers: you lose container network isolation, can't remap ports to run two versions side by side for blue/green rollouts, and lose cross-platform parity because Docker Desktop on macOS and Windows shares the internal Linux VM's network rather than the laptop's host interfaces. Reserve `--network host` for Linux-native workloads that genuinely need zero-NAT packet throughput or wide dynamic port ranges—such as `node_exporter` host metrics agents, WebRTC/RTP media relays, or high-PPS edge proxies.

## Production port-binding checklist

After deploying on Linux, audit active host sockets with `ss -tlnp` and verify from an external machine that no unintended `0.0.0.0` bindings slipped into production. When you need to inspect sockets or capture traffic inside a container's own network namespace, see [Debugging Docker container networks with netshoot and tcpdump](/en/posts/docker-network-debugging-netshoot/).

Before applying container port mappings in production, check these four items:

- [ ] Have you removed `-p` entirely from internal-only databases, caches, and brokers that only peer containers on a user-defined bridge need to reach?
- [ ] Do local services and apps behind a reverse proxy (Nginx, Caddy) bind explicitly to `127.0.0.1:` (e.g., `-p 127.0.0.1:8080:8080`) instead of omitting the host IP?
- [ ] On Linux hosts with externally published container ports, are `DOCKER-USER` rules (in both `iptables` and `ip6tables` when IPv6 is enabled) configured with `-m conntrack --ctstate NEW`?
- [ ] Did you verify after deployment with `ss -tlnp` and `docker ps` that no unintended `0.0.0.0` or `::` listeners are exposed?

{% linkpreview "https://docs.docker.com/reference/dockerfile/#expose" %}
{% linkpreview "https://docs.docker.com/engine/network/packet-filtering-firewalls/" %}
{% linkpreview "https://docs.docker.com/engine/network/drivers/host/" %}
