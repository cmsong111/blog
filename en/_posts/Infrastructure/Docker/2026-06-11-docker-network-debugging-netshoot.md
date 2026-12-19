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

Hardening production images with non-root users, `--read-only` root filesystems, and distroless bases shrinks your attack surface, but it also strips out every familiar network utility. Trying to run `apk add tcpdump` or `apt-get install curl` via `docker exec` fails or causes trouble for three reasons:

1. **Permission blocks**: Non-root and `--read-only` containers reject package installations outright.
2. **No shell or package manager**: Distroless images contain neither `/bin/sh` nor `apt`/`apk`.
3. **Configuration drift**: Modifying a live production container leaves stale binaries behind and breaks immutability.

The clean solution is to launch an ephemeral `nicolaka/netshoot` container attached directly to the target container's network namespace, inspect the traffic, and remove it automatically with `--rm`.

## How --network container:<id> shares a network namespace

Passing `--network container:<target>` tells Docker to skip creating a new network namespace and `veth pair`, placing the `netshoot` container inside the **exact same Linux network namespace (`netns`)** as the target container:

```mermaid
flowchart TD
    subgraph SharedNetNS["Shared Network Namespace (target container)"]
        LO["lo (127.0.0.1)"]
        ETH["eth0 (172.17.0.2/16)"]
        T["Target app container<br/>(nginx / distroless Java — no tools)"]
        N["Ephemeral netshoot (--rm)<br/>ss · ip · dig · curl · tcpdump"]
        T --- LO
        T --- ETH
        N --- LO
        N --- ETH
    end
```

Both containers keep separate filesystems and PID trees, while sharing the same IP address, loopback interface (`127.0.0.1`), routing table, listening sockets, and `eth0` traffic. Calling `curl http://127.0.0.1:80/` from `netshoot` reaches the target process directly on loopback, and `tcpdump` observes every packet entering or leaving the target.

## Inspecting sockets, interfaces, and local responses

Starting a minimal `nginx:1.30-alpine` container (`demo-target`) and attaching `nicolaka/netshoot` verifies listening sockets, interface addresses, and loopback HTTP responses in one pass:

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

Those three checks quickly separate application issues from host networking issues:

- If `ss -tln` shows the process bound to `127.0.0.1:8080` instead of `0.0.0.0:8080`, external connections fail because of the app's bind address—not Docker networking.
- If `curl http://127.0.0.1:80/` returns `200 OK` inside the namespace while external requests fail, the app is healthy and the fault lies in host `-p` bindings, reverse-proxy routing, or host firewall rules (covered in [Docker EXPOSE vs -p port mapping and host networking](/en/posts/docker-port-mapping-expose-host-network/)).

## Capturing live TCP handshakes and HTTP packets with tcpdump

When sockets look healthy yet requests time out or reset intermittently, capturing packets directly inside the shared namespace removes all guesswork:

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

Reading the TCP flags narrows the root cause immediately:

| Observed `tcpdump` pattern | Likely root cause |
| :--- | :--- |
| Repeated `Flags [S]` with no `[S.]` reply | Firewall `DROP`, broken route, or unreachable peer IP |
| `Flags [S]` followed immediately by `Flags [R.]` (`RST`) | Host reachable, but nothing is listening on that port |
| Clean 3-way handshake + `GET`, then stall | Network OK; suspect app thread exhaustion, DB lock, or MTU black hole |
| 5-second gap on UDP `port 53` queries | Upstream DNS outage or Alpine `musl` conntrack race |

For traffic leaving the container toward another container or external host, capture on `-i eth0` (or `-i any`), and add `-w /tmp/capture.pcap` with a bind mount when you want to inspect the trace in Wireshark.

## Quick netshoot command cheatsheet

| Diagnostic goal | Command inside `netshoot` |
| :--- | :--- |
| Check listening ports and sockets | `ss -tln` (add `--pid container:<id>` to show process names with `ss -tlnp`) |
| Check interfaces, IPs, and MTU | `ip -br addr`, `ip link show eth0` |
| Check routing table and gateway | `ip route` |
| Test Docker embedded DNS (`127.0.0.11`) | `dig +short postgres`, `nslookup api-server` |
| Break down DNS, TCP, and TTFB timings | `curl -w 'dns=%{time_namelookup}s tcp=%{time_connect}s ttfb=%{time_starttransfer}s\n' -o /dev/null -s http://target/` |
| Capture 20 packets on a specific port | `tcpdump -i eth0 -nn -c 20 "port 5432"` |

## Production safeguards

- **Always pass `--rm`**: Ensure ephemeral debug containers are removed the moment you exit.
- **Bound packet captures with `-c` and BPF filters**: `tcpdump` requires `CAP_NET_RAW`, and an unfiltered capture on a busy production container can saturate CPU and stdout; always scope captures with `-c <count>` and a host/port filter.
- **Mirror `nicolaka/netshoot` internally**: Do not wait for an outage to pull a multi-hundred-MB image from Docker Hub in restricted environments; mirror a pinned tag in your private registry.
- **Using Kubernetes instead of Docker?**: Run the same namespace-sharing workflow via ephemeral containers (`kubectl debug -it <pod> --image=nicolaka/netshoot`), covered in [Diagnosing Kubernetes CrashLoopBackOff, Pending, and OOMKilled](/en/posts/kubernetes-crashloopbackoff-imagepullbackoff-pending-oomkilled/).

## References

- [Docker Docs — `docker run --network container:` reference](https://docs.docker.com/reference/cli/docker/container/run/#network)
- [nicolaka/netshoot GitHub repository](https://github.com/nicolaka/netshoot)
- [tcpdump official manual](https://www.tcpdump.org/manpages/tcpdump.1.html)
