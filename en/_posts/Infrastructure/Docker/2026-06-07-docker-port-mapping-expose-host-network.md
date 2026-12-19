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

`EXPOSE` is one of the most misunderstood Dockerfile instructions. Writing `EXPOSE 8080` does not open port `8080` on the host; it only records metadata in the image config documenting which port the containerized process intends to listen on.

Launching three containers from the same `nginx:1.30-alpine` image (which declares `EXPOSE 80`) and inspecting their port bindings shows the difference immediately:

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

- `demo-expose-only` lists `80/tcp` under `ExposedPorts`, yet `NetworkSettings.Ports` is `null`. Only other containers on the same user-defined bridge can reach port `80` internally.
- `demo-pub-loopback` binds strictly to `127.0.0.1:18081` and answers local `curl` requests with HTTP `200`.
- `demo-pub-all` binds every host IPv4 (`0.0.0.0`) and IPv6 (`::`) interface simply because the host IP prefix was omitted.

The only flag that acts on `EXPOSE` metadata automatically is `docker run -P` (uppercase), which maps every exposed port to a random ephemeral port on the host.

## Under the hood of -p: iptables DNAT and docker-proxy

When you publish `-p 8080:80` on Linux, Docker sets up two packet paths:

1. **External traffic (`PREROUTING` → `DOCKER` chain)**: Packets arriving on the host's external NIC hit `netfilter` `PREROUTING`, where DNAT rewrites the destination to the container bridge IP (`172.17.0.2:80`), then traverse the `FORWARD` chain toward the container's `veth` interface.
2. **Host-local traffic (`OUTPUT` / `docker-proxy`)**: Requests originating from the host itself (`127.0.0.1:8080`) traverse `OUTPUT` DNAT rules or Docker's userland `docker-proxy` listener into the container.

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

A classic Linux server incident happens when an operator locks down a VPS with `ufw default deny incoming` (allowing only 80 and 443) and then starts PostgreSQL with `-p 5432:5432`. Because Docker rewrites the packet in `PREROUTING` and forwards it through the `FORWARD` chain, **UFW's `INPUT` rules never see the traffic**, leaving port `5432` open to the public internet.

There are two clean defenses:

1. **Bind to `127.0.0.1` by default**: For databases, Redis, or apps sitting behind a local Nginx/Caddy reverse proxy, always write `-p 127.0.0.1:5432:5432`.
2. **Filter external traffic in `DOCKER-USER`**: Docker evaluates the `DOCKER-USER` chain ahead of its own `DOCKER` rules and preserves your rules across daemon restarts:

```bash
# Example: allow only new inbound connections from 10.0.0.0/8 on external NIC eth0
sudo iptables -I DOCKER-USER -i eth0 -m conntrack --ctstate NEW ! -s 10.0.0.0/8 -j DROP
```

Keep `-m conntrack --ctstate NEW` in place—omitting it drops return packets for outbound requests initiated by your containers. If your host also publishes on IPv6 (`::`), mirror the rule in `ip6tables`.

## When --network host helps and when to avoid it

Launching a container with `--network host` skips creating a separate `netns`, `veth pair`, and NAT layer altogether. The containerized process binds directly onto the host's network stack—so listening on `8080` opens host port `8080` immediately without `-p`.

| Criteria | Bridge + `-p 127.0.0.1` | Bridge + `-p 0.0.0.0` | `--network host` |
| :--- | :--- | :--- | :--- |
| **Network isolation** | Isolated (local only) | Isolated (externally reachable) | **None** (shares host NICs) |
| **NAT overhead** | `iptables` DNAT | `iptables` DNAT | **None** (lowest latency) |
| **Port collision risk** | Avoidable via host mapping | Avoidable via host mapping | **High** (no two apps on same port) |
| **UFW `INPUT` enforcement** | Safe (loopback only) | **Bypassed** (needs `DOCKER-USER`) | **Enforced** (hits host `INPUT`) |
| **Docker Desktop support** | Native | Native | Limited (Linux VM host by default) |

Reserve `--network host` for Linux-native workloads that genuinely need zero-NAT packet rates or large dynamic port ranges, such as `node_exporter` metrics agents or WebRTC media relays. Standard Spring Boot APIs and databases are safer and easier to manage on user-defined bridges.

## Production port-binding checklist

- **Omit `-p` for internal-only stores**: Services communicating over a user-defined bridge never need published host ports.
- **Prefix host bindings with `127.0.0.1:`**: Make `-p 127.0.0.1:8080:8080` your default unless the container must accept public traffic directly.
- **Audit listening sockets after deployment**: Verify active host bindings with `ss -tlnp`, and use [Debugging Docker container networks with netshoot and tcpdump](/en/posts/docker-network-debugging-netshoot/) when you need to inspect sockets or packets inside a container's own network namespace.

## References

- [Docker Docs — Dockerfile `EXPOSE` reference](https://docs.docker.com/reference/dockerfile/#expose)
- [Docker Docs — Packet filtering and firewalls (`DOCKER-USER`)](https://docs.docker.com/engine/network/packet-filtering-firewalls/)
- [Docker Docs — Host network driver (`--network host`)](https://docs.docker.com/engine/network/drivers/host/)
