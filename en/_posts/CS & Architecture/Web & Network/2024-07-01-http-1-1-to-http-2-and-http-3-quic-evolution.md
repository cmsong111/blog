---
title: "Packet loss and HOL blocking across HTTP/1.1, HTTP/2, and HTTP/3"
description: "Compare HTTP/1.1, HTTP/2 multiplexing with HPACK, and UDP-based HTTP/3 over QUIC, including HOL blocking, curl checks, and production rollout trade-offs."
date: 2024-07-01 12:00:00 +0900
tags: [networking, https, performance, backend]
alt_url: /posts/http-1-1-to-http-2-and-http-3-quic-evolution/
mermaid: true
---

> As web pages grew heavier and mobile networks became the default, HTTP evolved from sequential text over TCP to binary multiplexing, and finally to UDP-based QUIC. This post compares how HTTP/1.1, HTTP/2, and HTTP/3 tackle Head-of-Line (HOL) blocking, how to verify negotiation with `curl`, and where each protocol trips up in production.

> Standards reference: RFC 9110–9114 (HTTP/1.1–3), RFC 9000 (QUIC), Nginx 1.25.1+ / curl 8.x.
{: .prompt-info }

## HTTP/1.1 Keep-Alive and application-level HOL blocking

HTTP/1.1 made persistent connections (`Keep-Alive`) the default so browsers wouldn't pay a fresh TCP handshake on every asset. Even so, HTTP/1.1 messages are plain text without stream identifiers, which forces the server to return responses in the **exact order requests arrived**.

HTTP pipelining tried to send multiple requests back-to-back without waiting, but one slow response at the front of the queue still stalled every response behind it—**Application-level Head-of-Line (HOL) Blocking**. Combined with broken proxy support, browsers disabled pipelining altogether.

To work around sequential delivery, browsers opened several parallel TCP connections per origin, and teams invented **domain sharding** (splitting assets across `static1`, `static2`, `static3`) at the cost of extra DNS lookups and TLS handshakes. On top of that, every single request resent uncompressed headers like `Cookie` and `User-Agent`, wasting bandwidth on repetitive metadata.

## HTTP/2 binary framing and TCP-level HOL blocking

HTTP/2 (RFC 9113) replaced plaintext messages with a **binary framing layer**. Each request and response splits into `HEADERS` and `DATA` frames tagged with a unique **Stream ID**. Because frames can interleave arbitrarily over a single TCP connection, **multiplexing** solved application-level HOL blocking and made domain sharding unnecessary.

HPACK compresses repeated headers using a 61-entry static table and a per-connection dynamic table. It can also Huffman-encode string literals. Sensitive fields such as authorization credentials can use the never-indexed representation so intermediaries don't cache them in the dynamic table. HTTP/2 also adds per-stream and connection-level flow control via `WINDOW_UPDATE` frames, preventing one large download from starving smaller API responses sharing the same socket.

Look one layer down at the transport stack, though, and a major bottleneck remains: HTTP/2 still runs over a **single TCP byte stream**. TCP guarantees ordered delivery across the entire connection, not per HTTP/2 stream. If a TCP segment carrying data for Stream 1 is lost, the OS kernel holds back cleanly received segments for Streams 3 and 5 until the missing segment retransmits. Removing application-level HOL blocking exposed **TCP-level HOL blocking**, which can make HTTP/2 perform worse than HTTP/1.1 on lossy cellular networks.

## How HTTP/3 and QUIC redesign the transport layer

Extending TCP directly is notoriously slow because middleboxes—corporate firewalls, NAT routers, and load balancers—drop packets with unfamiliar TCP options, a problem known as protocol ossification. Instead of fighting TCP middleboxes, the IETF built **QUIC (RFC 9000)** in user space on top of **UDP**, implementing its own reliability, congestion control, and encryption, with **HTTP/3 (RFC 9114)** layered above it.

```mermaid
flowchart TD
    H1["HTTP/1.1 (TCP)<br/>Text · Sequential responses"]
    B1["Bottleneck: App-level HOL blocking<br/>Repeated headers · parallel connections"]
    H2["HTTP/2 (TCP)<br/>Binary multiplexing · HPACK"]
    B2["Bottleneck: TCP packet loss<br/>holds up bytes after the gap"]
    H3["HTTP/3 (QUIC over UDP)<br/>Independent streams · optional early data · CID"]

    H1 --> B1
    B1 -->|"Add binary framing"| H2
    H2 --> B2
    B2 -->|"Move transport to UDP"| H3
```

QUIC brings three structural upgrades:

1. **Integrated TLS 1.3 handshake.** QUIC negotiates transport and TLS together. A typical new connection takes 1 RTT. On reconnection, a client can send 0-RTT early data if the server allows it. See [the TLS 1.3 handshake and certificate checks](/en/posts/tls-1-3-handshake-certificate-chain-https/) for the two paths.
2. **Independent streams and QPACK.** A missing range of bytes holds up its own stream. Other streams can deliver data they have already received. Streams still share congestion control, and QPACK decoding can wait if a referenced dynamic table entry has yet to arrive.
3. **Connection migration via Connection ID (CID).** QUIC can identify the same connection after a client address or port changes. A switch from Wi-Fi to mobile data can preserve the connection when configuration and path validation permit it.

| Dimension | HTTP/1.1 | HTTP/2 | HTTP/3 (QUIC) |
| :--- | :--- | :--- | :--- |
| **Transport** | TCP | TCP | UDP (QUIC reliability built in) |
| **Multiplexing** | None (multiple connections) | Single TCP connection | Independent QUIC streams |
| **Header compression** | None | HPACK | QPACK |
| **HTTPS handshake** | TCP 1 + TLS 1–2 RTT | TCP 1 + TLS 1–2 RTT | Typically 1 RTT / optional 0-RTT on resumption |
| **HOL blocking** | App + TCP layers | TCP layer remains | Eliminated at transport layer |
| **Network switching** | Connection drops | Connection drops | Can survive after path validation |

## Verifying protocol negotiation with Nginx and curl

Over HTTPS, ALPN selects `h2` for HTTP/2 or `h3` for HTTP/3. Because a browser doesn't know ahead of time whether a domain supports UDP-based QUIC, the first visit typically connects over TCP (HTTP/2) and discovers HTTP/3 through the `Alt-Svc` response header—or an HTTPS DNS record—before upgrading subsequent requests. This configuration example requires Nginx 1.25.1 or later with both HTTP/2 and HTTP/3 modules built in.

```nginx
# /etc/nginx/conf.d/api.conf
server {
    listen 443 quic reuseport;
    listen 443 ssl;
    http2 on;

    server_name api.example.com;
    ssl_certificate     /etc/letsencrypt/live/api.example.com/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/api.example.com/privkey.pem;
    ssl_protocols       TLSv1.3;

    add_header Alt-Svc 'h3=":$server_port"; ma=86400' always;
}
```

These example commands check the negotiated version and timings. Check `curl -V` for the HTTP2 and HTTP3 features. Read the status line when using `--http2`. Use `--http3-only` to rule out protocol fallback.

```bash
# 1. Verify HTTP/2 response and Alt-Svc advertisement header
curl -sS --http2 -D - -o /dev/null https://api.example.com | grep -iE "^HTTP/|alt-svc"

# 2. Force HTTP/3 and measure connect, TLS, and TTFB timings
curl -sS -o /dev/null --http3-only \
  -w "proto=%{http_version} connect=%{time_connect}s tls=%{time_appconnect}s ttfb=%{time_starttransfer}s\n" \
  https://api.example.com
```

These commands check negotiation and the response. The reported `connect`, `tls`, and `ttfb` timings are cumulative from the start of the request.

**Local HTTP/2 check.** With curl 8.7.1, a GET to a Node.js HTTPS test server returned `HTTP/2 200` and the configured example `Alt-Svc` header. This curl build lacked HTTP/3 support, so the second command and UDP fallback remain diagnostic examples.

## Production trade-offs and when not to use HTTP/2 or HTTP/3

Protocol upgrades aren't free, and forcing the newest version everywhere causes real outages if your infrastructure isn't ready.

> Warning: Many corporate firewalls and public Wi-Fi networks block or throttle UDP port 443. Never deploy HTTP/3 alone—always serve TCP 443 (HTTP/2) alongside it to let clients fall back if QUIC fails.
{: .prompt-warning }


- **0-RTT replay.** Early data can be replayed and the same request processed again. Avoid sending requests with side effects, such as payments, as early data. A server can decline early processing for requests it cannot safely replay.
- **Long-lived connections and L4 load balancing**: Because HTTP/2 multiplexes thousands of requests over one long-lived TCP connection, an L4 load balancer can keep existing connections on the original backends even after autoscaling. New connections can reach the new backends. If the imbalance persists, consider L7 or client-side load balancing.
- **When to skip HTTP/3**: Inside a low-latency datacenter where service-to-service hops run over sub-millisecond links with near-zero packet loss, QUIC's user-space UDP processing and per-packet encryption often burn more CPU than kernel-offloaded TCP without delivering a meaningful latency win. Terminate HTTP/3 at the CDN or edge proxy facing mobile and public internet clients, and keep internal hops on HTTP/2 or HTTP/1.1 unless measurements prove otherwise.

Before enabling HTTP/2 or HTTP/3 in production, check these points:

- [ ] Keep TCP 443 (HTTP/2) active whenever advertising HTTP/3 via `Alt-Svc` so UDP-blocked clients fall back cleanly.
- [ ] Disable 0-RTT early data on non-idempotent routes (or leave `ssl_early_data off` unless you have anti-replay tokens).
- [ ] Check whether long-lived HTTP/2 or gRPC connections are keeping traffic on old backends after autoscaling.
- [ ] Verify both `Alt-Svc` headers and `--http3-only` timings from outside your corporate network using `curl`.

## References

{% linkpreview "https://datatracker.ietf.org/doc/html/rfc9113" %}

{% linkpreview "https://datatracker.ietf.org/doc/html/rfc9114" %}

- [RFC 9000 - QUIC](https://datatracker.ietf.org/doc/html/rfc9000)
- [RFC 9204 - QPACK](https://www.rfc-editor.org/rfc/rfc9204.html#section-2.1.2)
- [RFC 8470 - Using Early Data in HTTP](https://www.rfc-editor.org/rfc/rfc8470.html)
- [Nginx HTTP/2](https://nginx.org/en/docs/http/ngx_http_v2_module.html#http2) · [Nginx HTTP/3](https://nginx.org/en/docs/http/ngx_http_v3_module.html)
- [RFC 7541 - HPACK](https://www.rfc-editor.org/rfc/rfc7541.html)
- [curl - HTTP/3 options and timings](https://curl.se/docs/manpage.html#--http3-only)
