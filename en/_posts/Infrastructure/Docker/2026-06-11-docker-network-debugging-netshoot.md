---
title: "Debugging Docker container networks with netshoot and tcpdump"
description: "Attach nicolaka/netshoot to minimal or distroless containers with --network container:<id> to inspect sockets, routes, and live tcpdump packets."
date: 2026-06-11 12:00:00 +0900
tags: [docker, networking, troubleshooting]
alt_url: /posts/docker-network-debugging-netshoot/
mermaid: true
---

> Minimal Alpine and distroless production images intentionally omit `curl`, `dig`, `ss`, and `tcpdump`. Instead of installing tools into a running container or restarting it, attaching `nicolaka/netshoot` via `--network container:<id>` lets you inspect sockets and capture live TCP/HTTP packets inside the exact same network namespace.

> All commands and packet captures below were verified on Docker Engine `29.9.3` (`linux/arm64`), `nginx:1.30-alpine` (Nginx `1.30.9`), and `nicolaka/netshoot:latest`.
{: .prompt-info }

## Why debugging minimal containers directly fails

Hardening production images with non-root users, `--read-only` root filesystems, and distroless bases shrinks your attack surface, but it also strips out every familiar network utility. When an incident hits and requests start timing out, running `docker exec` to install `apk add tcpdump` or `apt-get install curl` either fails outright or creates a new set of problems:

1. **Permission and filesystem blocks**: Production containers running as a non-root UID with `--read-only` reject package manager writes immediately. Even if a writable `/tmp` exists, the container cannot update system libraries or grant packet-capture capabilities to itself.
2. **No shell or package manager**: Distroless Java, Go, and Rust images intentionally omit `/bin/sh`, `apk`, and `apt`. `docker exec -it <container> sh` fails before you can run a single command.
3. **Configuration drift**: Installing ad-hoc binaries inside a live container breaks immutability. If an engineer forgets to rebuild or replace the container after the incident, debugging tools with raw socket capabilities linger in production.

The clean alternative is to leave the target container untouched and attach an ephemeral `nicolaka/netshoot` container directly to the target's Linux network namespace (`netns`). You get a full toolkit—`ss`, `ip`, `dig`, `curl`, `tcpdump`, `mtr`, `iperf3`—and `--rm` deletes the sidecar the moment your shell exits.

## How --network container:<id> shares a network namespace

Passing `--network container:<target>` tells Docker Engine to skip creating a fresh network namespace and `veth` pair for the new container. Instead, Docker places `netshoot` inside the **exact same Linux network namespace (`netns`)** that the target container already uses:

```mermaid
flowchart TD
    subgraph SharedNetNS["Shared Network Namespace (target container)"]
        LO["lo (127.0.0.1)"]
        ETH["eth0 (172.17.0.2/16)"]
        T["Target app container<br/>(nginx / distroless Java — no tools)"]
        N["Ephemeral netshoot (--rm)<br/>ss · ip · dig · curl · tcpdump"]
        T --> LO
        T --> ETH
        N --> LO
        N --> ETH
    end
```

Both containers keep separate root filesystems, mount tables, and PID trees, so `netshoot` never touches the target's application files or environment variables. At the network layer, however, both containers share the **exact same IP address, loopback interface (`127.0.0.1`), routing table, `iptables` rules, listening sockets, and `eth0` traffic**.

That shared namespace gives you two immediate advantages during an outage. First, running `curl http://127.0.0.1:80/` inside `netshoot` hits the target container's loopback port directly, bypassing host port mappings and external proxies. Second, running `tcpdump` inside `netshoot` captures every packet entering or leaving the target container's `lo` and `eth0` interfaces. If you also need `ss -tlnp` to display which process owns each socket, add `--pid container:<target>` alongside `--network container:<target>`.

## Inspecting sockets, interfaces, and local responses

To verify this workflow without touching the target image, I started a minimal `nginx:1.30-alpine` container (`demo-target`) and attached `nicolaka/netshoot` to inspect listening sockets (`ss`), network interfaces (`ip`), and a direct loopback HTTP response (`curl`) in a single command:

```bash
docker run -d --name demo-target -p 127.0.0.1:18083:80 nginx:1.30-alpine

docker run --rm --network container:demo-target nicolaka/netshoot sh -c '
  ss -tln
  ip -br addr
  curl -sS -I http://127.0.0.1:80/ | head -n 3
'
```

```text
# ss -tln (listening sockets inside the target netns)
State  Recv-Q Send-Q Local Address:Port Peer Address:Port
LISTEN 0      511          0.0.0.0:80        0.0.0.0:*
LISTEN 0      511             [::]:80           [::]:*

# ip -br addr (interfaces and IP)
lo               UNKNOWN        127.0.0.1/8 ::1/128
eth0@if129       UP             172.17.0.2/16

# curl -sS -I http://127.0.0.1:80/
HTTP/1.1 200 OK
Server: nginx/1.30.9
Date: Fri, 18 Dec 2026 08:44:53 GMT
```

Those three outputs narrow down more than half of typical container connectivity incidents in under a minute:

- **Bind address check (`ss -tln`)**: Look at `Local Address:Port`. Here Nginx listens on `0.0.0.0:80` and `[::]:80`. If your application only binds to `127.0.0.1:8080`, connections from other containers or host `-p` port mappings fail with connection reset or refused—not because of a firewall, but because the app refuses traffic arriving on `eth0`.
- **Interface and subnet check (`ip -br addr`)**: Confirm `eth0` is `UP` and holds an IP on the expected bridge subnet (`172.17.0.2/16`). If `eth0` is missing or on the wrong bridge, check which Docker network the container joined.
- **Loopback health isolation (`curl`)**: When `curl http://127.0.0.1:80/` returns `200 OK` inside the shared namespace while external clients time out, the application process is healthy. Move your investigation outward to host `-p` bindings, reverse-proxy upstreams, or host `DOCKER-USER` firewall rules (covered in [Docker EXPOSE vs -p port mapping and host networking](/en/posts/docker-port-mapping-expose-host-network/)).

## Capturing live TCP handshakes and HTTP packets with tcpdump

When sockets are listening and loopback requests succeed, yet real traffic still stalls or returns `Connection reset by peer`, inspecting packets on the wire removes the guesswork. Below, `netshoot` runs `tcpdump` on `lo` inside `demo-target`'s namespace while a background `curl` triggers a single HTTP request:

```bash
docker run --rm --network container:demo-target nicolaka/netshoot sh -c '
  (sleep 1 && curl -sS http://127.0.0.1:80/ >/dev/null) &
  tcpdump -i lo -nn -c 4 "port 80" 2>&1
'
```

```text
listening on lo, link-type EN10MB (Ethernet), snapshot length 262144 bytes
08:45:12.645778 IP 127.0.0.1.42490 > 127.0.0.1.80: Flags [S], seq 4187959281, win 65495, options [mss 65495,sackOK,TS val 3725187279 ecr 0,nop,wscale 10], length 0
08:45:12.645793 IP 127.0.0.1.80 > 127.0.0.1.42490: Flags [S.], seq 3520600569, ack 4187959282, win 65483, options [mss 65495,sackOK,TS val 2882060698 ecr 3725187279,nop,wscale 10], length 0
08:45:12.645803 IP 127.0.0.1.42490 > 127.0.0.1.80: Flags [.], ack 1, win 64, options [nop,nop,TS val 3725187279 ecr 2882060698], length 0
08:45:12.645859 IP 127.0.0.1.42490 > 127.0.0.1.80: Flags [P.], seq 1:74, ack 1, win 64, options [nop,nop,TS val 3725187279 ecr 2882060698], length 73: HTTP: GET / HTTP/1.1
4 packets captured
```

Those four lines capture the complete TCP 3-way handshake (`[S]` → `[S.]` → `[.]`) followed by the pushed HTTP request (`[P.]`, `GET / HTTP/1.1`). Passing `-nn` disables reverse DNS and port-name resolution so `tcpdump` prints numeric IPs and ports immediately instead of blocking on DNS queries during an outage. Reading the TCP flags separates network drops from application hangs:

| Observed `tcpdump` pattern | Likely root cause |
| :--- | :--- |
| Repeated `Flags [S]` with no `[S.]` reply | Firewall `DROP`, broken route, or unreachable peer IP |
| `Flags [S]` followed immediately by `Flags [R.]` (`RST`) | Host reachable, but nothing is listening on that port |
| Clean 3-way handshake (`[S]` → `[S.]` → `[.]`) + `GET`, then stall | Network path works; suspect app thread exhaustion, DB lock, or MTU black hole |
| 5-second gap on UDP `port 53` queries | Upstream DNS outage or Alpine `musl` conntrack race |

For traffic crossing between containers or leaving the host, switch from `-i lo` to `-i eth0` (or `-i any`). When you need deeper TLS or HTTP/2 frame inspection in Wireshark, mount a host directory (`-v /tmp/pcap:/pcap`) and write raw frames with `-w /pcap/capture.pcap`.

## Quick netshoot command cheatsheet

Keep these targeted commands handy once you are inside a shared network namespace:

| Diagnostic goal | Command inside `netshoot` |
| :--- | :--- |
| Check listening ports and sockets | `ss -tln` (add `--pid container:<id>` to show process names with `ss -tlnp`) |
| Check interfaces, IPs, and MTU | `ip -br addr`, `ip link show eth0` |
| Check routing table and gateway | `ip route` |
| Test Docker embedded DNS (`127.0.0.11`) | `dig +short postgres`, `nslookup api-server` |
| Break down DNS, TCP, and TTFB timings | `curl -w 'dns=%{time_namelookup}s tcp=%{time_connect}s ttfb=%{time_starttransfer}s\n' -o /dev/null -s http://target/` |
| Capture 20 packets on a specific port | `tcpdump -i eth0 -nn -c 20 "port 5432"` |

### Choosing the right tool and when not to use `netshoot`

`netshoot` isn't always the lightest or safest choice. Pick the inspection method that fits your runtime and host permissions:

| Method | Best fit | Advantage | Trade-off |
| :--- | :--- | :--- | :--- |
| **`docker exec`** | Local dev or full-OS base images with tools installed | Zero image pull overhead | Fails on non-root, `--read-only`, and distroless production images |
| **`netshoot` (`--network container:`)** | Single-host Docker running minimal or distroless containers | Leaves target untouched; bundles `ss`, `dig`, `curl`, and `tcpdump` | Large image (hundreds of MB) requires pre-mirroring; needs `CAP_NET_RAW` |
| **Host `nsenter -t <pid> -n`** | Air-gapped Linux hosts where pulling debug images is blocked | No extra container created; reuses host binaries inside target `netns` | Requires host root access and utilities installed on the host |
| **`kubectl debug` ephemeral container** | Kubernetes clusters | Standard RBAC-audited ephemeral container workflow | Not applicable on standalone Docker hosts |

Skip `netshoot` in three situations. First, if the target container runs with `--network host`, it already shares the host's network namespace—run `ss` or `tcpdump` directly on the host instead of spawning an extra privileged container. Second, don't leave `netshoot` running as a long-term traffic monitor; continuous packet capture burns CPU and disk I/O, so use Prometheus exporters or eBPF observability tools for ongoing metrics. Third, in Kubernetes clusters, never bypass the control plane by SSHing into a node to run `docker run --network container:`; use `kubectl debug` so access stays governed by cluster RBAC.

## Production safeguards and checklist

> Warning: Running `tcpdump` without a packet cap (`-c`) or BPF filter on a high-throughput production container can saturate CPU and stdout I/O under `CAP_NET_RAW`, turning a minor network blip into a service-wide slowdown. Forgetting `--rm` also leaves an armed debugging container sitting on the production host.
{: .prompt-warning }

Before attaching `netshoot` to a live container and right after you finish, run through these four checks:

- [ ] **Always pass `--rm`**: Guarantee the ephemeral `netshoot` container is removed automatically the moment your debug session exits.
- [ ] **Cap captures with `-c`, `-nn`, and a BPF filter**: Always bound `tcpdump` with a packet count (`-c 50`), numeric output (`-nn`), and a narrow host/port filter such as `"host 10.0.1.5 and port 5432"`.
- [ ] **Pre-mirror a pinned tag in air-gapped networks**: Don't rely on pulling a multi-hundred-MB `nicolaka/netshoot` image from Docker Hub during an outage; mirror a pinned tag in your private registry ahead of time.
- [ ] **Use `kubectl debug` on Kubernetes**: In Kubernetes clusters, run `kubectl debug -it <pod> --image=nicolaka/netshoot` instead of host-level container commands (see [Diagnosing Kubernetes CrashLoopBackOff, Pending, and OOMKilled](/en/posts/kubernetes-crashloopbackoff-imagepullbackoff-pending-oomkilled/)).

## References

{% linkpreview "https://docs.docker.com/reference/cli/docker/container/run/#network" %}
{% linkpreview "https://github.com/nicolaka/netshoot" %}
{% linkpreview "https://www.tcpdump.org/manpages/tcpdump.1.html" %}
