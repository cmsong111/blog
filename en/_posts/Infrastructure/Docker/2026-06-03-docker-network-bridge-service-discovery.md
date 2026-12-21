---
title: "Docker bridge networks and embedded DNS service discovery"
description: "Compare Docker's default bridge against user-defined bridges locally, inspect 127.0.0.11 embedded DNS and aliases, and trace veth pair packet flow."
date: 2026-06-03 12:00:00 +0900
tags: [docker, networking, dns]
alt_url: /posts/docker-network-bridge-service-discovery/
mermaid: true
---

> Containers launched with `docker run --name` on Docker's default bridge cannot resolve each other by name and fail with `NXDOMAIN`. Switching to a user-defined bridge enables Docker's embedded DNS server (`127.0.0.11`), resolving container names and network aliases automatically. Here is how both networks behave locally and how Linux network namespaces and `veth` pairs move packets underneath.

> All commands and outputs below were verified on Docker Engine `29.9.3` (`linux/arm64`), `nginx:1.30-alpine`, and `alpine:3.21`.
{: .prompt-info }

## Why container names fail to resolve on the default bridge

One of the first surprises when moving from single-container tutorials to multi-container setups is naming a container `--name web` and discovering that another container on the same host gets `NXDOMAIN` when looking up `web`. In [Running Docker containers with volumes, bind mounts, and bridge networks](/en/posts/docker-container-volumes-networks/), I introduced basic bridge usage; here I dig into why the default bridge and user-defined bridges behave differently at the DNS and kernel layers.

When you run `docker run` without `--network`, Docker attaches the container to the **default bridge (`bridge`, backed by `docker0` on the host)**. For backward compatibility, the default bridge intentionally disables automatic DNS resolution between containers. Two containers in the same `172.17.0.0/16` subnet can reach each other by IP address, but the moment a container restarts and receives a new IP, hardcoded addresses break.

By contrast, any **user-defined bridge** created with `docker network create`—including the per-project default bridge created automatically by Docker Compose—attaches Docker's embedded DNS server at `127.0.0.11`. Containers on that bridge resolve each other by container name, short ID, or `--network-alias` without exposing ports to the host.

## Linux network namespaces and veth pairs under the hood

Understanding why `localhost` behaves differently inside containers comes down to two Linux kernel primitives:

- **Network namespaces (`netns`)**: Each container gets an isolated network stack with its own `lo`, `eth0`, IP address, routing table, and firewall rules. Container A's `localhost` is completely separate from Container B's `localhost` and the host machine's `localhost`.
- **Virtual Ethernet pairs (`veth pair`)**: A `veth pair` acts like a virtual patch cable where packets entering one end exit the other. When Docker starts a container, it creates a `veth pair`, moves one end into the container's `netns` as `eth0`, and attaches the host-side end to the Linux bridge (`docker0` or `br-<id>`).

```mermaid
flowchart TD
    subgraph C1["Container A (netns A)"]
        A1["eth0 (172.26.0.3)<br/>/etc/resolv.conf -> 127.0.0.11"]
    end
    subgraph Host["Host Linux kernel"]
        BR["User-defined bridge (br-xxxx)<br/>L2 virtual switch"]
        DNS["Docker embedded DNS (127.0.0.11:53)"]
    end
    subgraph C2["Container B (netns B, alias: web-api)"]
        B1["eth0 (172.26.0.2)"]
    end
    A1 -->|"1. DNS query (web-api)"| DNS
    DNS -->|"2. Reply 172.26.0.2"| A1
    A1 -->|"3. veth pair L2 forward"| BR
    BR -->|"4. veth pair deliver"| B1
```

Traffic between two containers on the same bridge stays inside host kernel memory without touching physical network cards. Meanwhile, containers attached to separate user-defined bridges remain isolated at Layer 2 and Layer 3, preventing accidental cross-stack access on a shared host.

## Verifying default bridge vs. user-defined bridge locally

Inspecting `/etc/resolv.conf` and running `nslookup` across both bridge types makes the mechanism concrete.

### 1. Default bridge: DNS fails with NXDOMAIN while IP succeeds

```bash
docker run -d --name demo-def-a nginx:1.30-alpine
docker run --rm --name demo-def-b alpine:3.21 sh -c '
  cat /etc/resolv.conf
  nslookup demo-def-a 2>&1 || echo "EXIT=$?"
'
```

```text
# default bridge /etc/resolv.conf
nameserver 192.168.65.7
# Based on host file: '/etc/resolv.conf' (legacy)

# nslookup demo-def-a
Server:		192.168.65.7
Address:	192.168.65.7:53

** server can't find demo-def-a: NXDOMAIN
EXIT=1
```

On the default bridge, Docker copies the host's upstream resolver (`192.168.65.7`) straight into `/etc/resolv.conf`. That upstream server knows nothing about local container names, so `nslookup` exits with code `1` (`NXDOMAIN`). Fetching the container directly by its bridge IP (`172.17.0.2`), however, works immediately:

```bash
DEF_IP=$(docker inspect -f '{{range.NetworkSettings.Networks}}{{.IPAddress}}{{end}}' demo-def-a)
docker run --rm alpine:3.21 sh -c "wget -qO- http://$DEF_IP/ | grep -o '<title>.*</title>'"
```

```text
<title>Welcome to nginx!</title>
```

### 2. User-defined bridge: embedded DNS (127.0.0.11) and aliases

Creating a user-defined bridge `app-net` and attaching `demo-usr-a` with `--network-alias web-api` changes `/etc/resolv.conf` automatically:

```bash
docker network create --driver bridge app-net
docker run -d --name demo-usr-a --network app-net --network-alias web-api nginx:1.30-alpine
docker run --rm --name demo-usr-b --network app-net alpine:3.21 sh -c '
  cat /etc/resolv.conf
  nslookup demo-usr-a
  nslookup web-api
  wget -qO- http://web-api/ | grep -o "<title>.*</title>"
'
```

```text
# user-defined bridge /etc/resolv.conf
nameserver 127.0.0.11
options ndots:0
# Based on host file: '/etc/resolv.conf' (internal resolver)
# ExtServers: [host(192.168.65.7)]

Server:		127.0.0.11
Address:	127.0.0.11:53
Name:	demo-usr-a
Address: 172.26.0.2

Server:		127.0.0.11
Address:	127.0.0.11:53
Name:	web-api
Address: 172.26.0.2

<title>Welcome to nginx!</title>
```

Both the container name (`demo-usr-a`) and the alias (`web-api`) resolved to `172.26.0.2` via `127.0.0.11`, and the HTTP request returned the Nginx welcome page.

## How Docker's embedded DNS server (127.0.0.11) resolves queries

When a process inside a user-defined bridge sends a DNS request to `127.0.0.11:53`, container `iptables` rules redirect the packet to a local listener owned by Docker Engine. The resolver processes queries in three steps:

1. **Local network lookup**: If the queried name matches a container name, short ID, or `--network-alias` (Compose service name) on any user-defined network the caller belongs to, Docker returns the current container IP(s) immediately.
2. **External forwarding**: Any name not found in the local registry (such as `api.github.com` or `repo1.maven.org`) is forwarded to the host's upstream DNS servers listed under `ExtServers`.
3. **Round-robin across aliases**: If multiple containers share the same `--network-alias`, Docker returns multiple A records in rotating order, enabling lightweight DNS-based load distribution.

| Capability | Default bridge (`docker0`) | User-defined bridge (`docker network create`) |
| :--- | :--- | :--- |
| **Automatic DNS discovery** | Disabled (legacy `--link` only; deprecated) | **Enabled** (`127.0.0.11`, names and aliases) |
| **Network isolation** | All default containers share one L2 domain | Isolated per bridge network |
| **Hot attach / detach** | Requires container recreation | Live `docker network connect/disconnect` |
| **Custom subnet and MTU** | Requires daemon-wide `daemon.json` edits | Configurable per network (`--subnet`, MTU) |

## Common pitfalls in Docker Compose and JVM services

Docker Compose automatically creates a user-defined bridge (`<project>_default`) and registers each service name as a network alias. Even so, three networking pitfalls come up repeatedly in backend stacks:

- **Calling `localhost` from inside another container**: A Spring Boot app running in your host IDE reaches PostgreSQL at `127.0.0.1:15432`, but once the app itself runs inside Compose, `localhost` points to the app container's own loopback interface. Container-to-container URLs must use the service name and internal container port (`postgres:5432`).
- **Cross-project DNS lookups fail by default**: Two separate Compose projects live on separate bridges, so service names from Stack A will not resolve inside Stack B. To connect stacks selectively or block outbound DB access, use `external: true` and `internal: true` networks as covered in [Isolating networks with internal and connecting multi-stack apps via external networks in Docker Compose](/en/posts/docker-compose-internal-external-network-isolation/).
- **JVM DNS caching after container replacement**: If a dependency container restarts and receives a new IP on the bridge, stale DNS caches can cause brief connection failures. Modern OpenJDK defaults to a 30-second positive TTL (`networkaddress.cache.ttl=30`), so in high-churn environments you can lower it explicitly via `-Dsun.net.inetaddr.ttl=5` or `java.security`.

> Docker automatically allocates user-defined bridge subnets from the `172.17.0.0/16`–`172.31.0.0/16` pool by default. If your corporate VPN or cloud VPC uses an overlapping CIDR block, outbound traffic from containers to internal company hosts gets swallowed by the local bridge route. Configure `default-address-pools` in `/etc/docker/daemon.json` or pass an explicit non-overlapping `--subnet` to avoid silent routing black holes.
{: .prompt-warning }

A user-defined bridge is the default workhorse for single-host workloads, but don't force it where another network driver fits better. Bridge networks are scoped to a single Docker daemon, so multi-host container communication requires a Swarm `overlay` network or a Kubernetes CNI plugin instead. Likewise, if a workload pushes extreme packet rates where kernel NAT (`iptables`/`nftables`) overhead becomes measurable—or if a monitoring agent needs direct access to host interfaces—evaluate `host` networking rather than routing everything through a virtual bridge.

## Production checklist

Verify these four items before deploying containers on bridge networks:

- [ ] Never run production workloads on the default bridge (`docker0`)—always attach containers to an explicit user-defined bridge or manage them through Compose.
- [ ] Remove legacy `--link` flags, which inject static `/etc/hosts` entries that break as soon as a target container restarts with a new IP.
- [ ] Keep internal dependencies unpublished: containers on the same user-defined bridge talk over internal container ports without `-p` host bindings (see [Docker EXPOSE vs -p port mapping and host networking](/en/posts/docker-port-mapping-expose-host-network/) for the full boundary).
- [ ] Confirm that your Docker `default-address-pools` or custom `--subnet` doesn't collide with corporate VPN/VPC CIDRs, and verify DNS cache TTLs in both the JVM and reverse proxies.

## References

{% linkpreview "https://docs.docker.com/engine/network/drivers/bridge/" %}
{% linkpreview "https://docs.docker.com/engine/network/#dns-services" %}
{% linkpreview "https://docs.docker.com/compose/how-tos/networking/" %}
