---
title: "TLS 1.3 handshakes and certificate checks with OpenSSL"
description: "Trace the TLS 1.3 handshake, see when forward secrecy applies, and use OpenSSL to check the certificate chain and hostname."
date: 2024-07-08 12:00:00 +0900
tags: [networking, https, security, dns]
alt_url: /posts/tls-1-3-handshake-certificate-chain-https/
mermaid: true
---

> HTTPS pairs asymmetric and symmetric cryptography to solve key distribution, server authentication, and bulk throughput at the same time. This post covers the TLS 1.3 1-RTT handshake and mandatory PFS, how X.509 certificate chains and SNI work, and how I diagnose TLS failures in production with `openssl`.

> Reference environment: RFC 9846 (TLS 1.3), RFC 5280 (X.509 PKI), OpenSSL 3.x / Java 21
{: .prompt-info }

## Why HTTPS combines asymmetric and symmetric encryption

To protect HTTP traffic over an untrusted network, TLS has to guarantee three properties at the same time: **confidentiality** so eavesdroppers can't read payloads, **integrity** so tampering gets caught immediately, and **authentication** so the client knows it's talking to the real domain owner rather than an active attacker.

Neither cryptographic family solves all three alone. Symmetric encryption is fast enough for gigabits of HTTP traffic, but two parties that have never met can't safely send a shared secret over a public wire (the key-distribution problem). Asymmetric cryptography solves key distribution and identity verification with public/private key pairs, yet encrypting every HTTP response body with RSA or elliptic-curve math would burn far too much CPU.

That's why a certificate-based HTTPS handshake splits the job across a hybrid pipeline. First, **ECDHE (Elliptic Curve Diffie-Hellman Ephemeral)** lets both peers agree on a shared secret without sending that secret over the wire. Second, the server signs the handshake transcript (`CertificateVerify`) with the private key matching its X.509 certificate, proving it actually controls that key. Third, both sides derive session keys from the shared secret and switch to a symmetric **AEAD (Authenticated Encryption with Associated Data)** cipher—such as AES-GCM or ChaCha20-Poly1305—which encrypts the HTTP stream and attaches an authentication tag to every record.

## TLS 1.2 vs. TLS 1.3 handshakes

A typical full TLS 1.2 handshake took 2 RTTs after the [TCP handshake](/en/posts/tcp-handshake-time-wait-connection-reuse/). TLS 1.2 allowed static RSA key exchange, so someone who later obtained the server's private key could decrypt traffic they had previously recorded. TLS 1.3 removed static RSA key exchange.

This diagram shows a full handshake with an ECDHE key exchange and server authentication. The server accepts the `key_share` from the first `ClientHello`.

```mermaid
sequenceDiagram
    participant C as Client
    participant S as Server
    C->>S: ClientHello + key_share + SNI
    S-->>C: ServerHello + key_share
    Note over C,S: Derive handshake keys from the shared secret
    S-->>C: EncryptedExtensions + Certificate + CertificateVerify + Finished
    Note over C: Verify the server certificate and handshake signature
    C->>S: Finished (handshake keys)
    C->>S: HTTP request (application keys)
    S-->>C: HTTP response (application keys)
```

| Aspect | TLS 1.2 | TLS 1.3 |
| :--- | :--- | :--- |
| Typical full handshake | 2 RTTs | 1 RTT |
| Session resumption | 1 RTT | 1 RTT, with optional 0-RTT early data |
| Key establishment | RSA, DHE, ECDHE, among others | (EC)DHE, PSK, PSK + (EC)DHE |
| Forward secrecy | Available with an ephemeral key exchange | Available with an ephemeral key exchange |
| Server certificate | Plaintext | Encrypted after `ServerHello` with handshake keys |

TLS 1.3 cuts a full round trip by letting the client send a speculative `key_share` for a common group such as `x25519` inside the very first `ClientHello`. When the server supports that group, it replies with its own `key_share` in `ServerHello`, derives handshake keys right away, and sends `EncryptedExtensions`, `Certificate`, `CertificateVerify`, and `Finished` in the same flight. Encrypting the server certificate after `ServerHello` also hides certificate metadata that traveled in plaintext under TLS 1.2.

If the server doesn't accept the client's offered group, it answers with a `HelloRetryRequest` asking for a different `key_share`, which adds one round trip. Session resumption can use a pre-shared key (PSK) alone or combine PSK with an ephemeral key exchange (`psk_dhe_ke`). PSK-only sessions and 0-RTT early data don't provide forward secrecy for that first flight. Early data can also be replayed by an on-path attacker, so reserve it strictly for idempotent read requests that the server can safely process more than once.

## X.509 certificate chains and SNI

A TLS client doesn't trust a server's certificate in isolation. Instead, it validates a **chain of trust** from the server's leaf certificate up to a **Root CA** pre-installed in the operating system or JVM truststore. In public PKI, Root CA private keys stay offline to limit blast radius, and one or more **Intermediate CAs** sign the actual leaf certificates issued to domains.

Because clients only ship with root certificates, the server must send its leaf certificate first, followed by every intermediate certificate required to bridge the gap to that root (typically packaged as `fullchain.pem`). Sending the root certificate itself wastes bytes because the client ignores an untrusted root from the wire and looks up its own local copy anyway. Once the path builds cleanly, the client checks validity dates, signatures, and whether the requested hostname matches an entry in the leaf certificate's **Subject Alternative Name (SAN)** extension. Modern TLS clients and RFC 5280 rely on SAN matching rather than the deprecated `CN` (Common Name) field.

When several HTTPS domains share a single IP address—standard behind cloud load balancers, CDNs, or reverse proxies—the server has to pick the right certificate before it can decrypt the HTTP `Host` header. It reads the **Server Name Indication (SNI)** extension inside the client's `ClientHello` to select the matching certificate. Because plain SNI travels unencrypted, network observers can still see which hostname a client is connecting to; **Encrypted Client Hello (ECH)** closes that gap by encrypting the inner `ClientHello` that carries the real server name.

## Debugging TLS 1.3 and certificate chains with OpenSSL

Replace the example hostname with the endpoint you are diagnosing. `-servername` sets SNI, while `-verify_hostname` checks the certificate against the requested name. `-verify_return_error` aborts on a verification failure. For a private CA, pass its trusted root PEM with `-verifyCAfile`.

```bash
# 1. Verify TLS 1.3 negotiation and inspect the certificates sent by the server
openssl s_client -connect api.example.com:443 \
  -servername api.example.com -tls1_3 -showcerts \
  -verify_hostname api.example.com -verify_return_error < /dev/null

# 2. Quickly inspect subject, issuer, expiry dates, and SAN entries
openssl s_client -connect api.example.com:443 \
  -servername api.example.com < /dev/null 2>/dev/null \
  | openssl x509 -noout -subject -issuer -dates -ext subjectAltName
```

`-showcerts` lists the certificates the server sent in order, starting at depth `0` (leaf) and moving up through depth `1` (intermediate). The verification log can also include the depth of a root found in the local trust store. When triaging a broken endpoint, focus on three lines in the output: the negotiated protocol (`TLSv1.3`) and cipher suite, the `Certificate chain` depths confirming intermediates are present, and the final `Verify return code` (`0 (ok)` means valid; `20` points to a missing intermediate or untrusted root; `62` flags a hostname mismatch against SAN).

**Local TLS check.** I used OpenSSL 3.6.5 with temporary certificates. With the address and hostname set to the local server and its certificate trusted, the `s_client` command reported `TLSv1.3` and `Verify return code: 0 (ok)`. Changing only the verification hostname stopped the connection with error 62. In a separate local chain check, omitting the intermediate returned error 20.

## Production certificate pitfalls and checklist

> Warning: **Missing intermediate certificates** often look fine in desktop browsers—which cache intermediates or fetch them via AIA—while breaking JVM, Go, and `curl` clients with `unable to get local issuer certificate` (error 20). Likewise, **TLS 1.3 0-RTT early data** is vulnerable to replay attacks, so never enable it on non-idempotent routes such as payments or order creation.
{: .prompt-warning }

A client that caches a missing intermediate or fetches it through Authority Information Access (AIA) may still connect without visible errors. Server-to-server HTTP clients and background workers rarely perform AIA chasing, so a server misconfigured with `cert.pem` instead of `fullchain.pem` fails verification the moment a backend service calls it.

The default SunJSSE implementation in Java 21 uses `javax.net.ssl.trustStore` when set; otherwise it falls back to `jssecacerts` and then the JDK's `cacerts`. Avoid editing the global JDK `cacerts` in place, since container rebuilds or JDK patch upgrades wipe those changes. For a private or internal CA, import its root certificate into a dedicated PKCS12 truststore and pass `-Djavax.net.ssl.trustStore=/app/certs/custom-truststore.p12` to the JVM.

```bash
keytool -importcert \
  -alias internal-root-ca \
  -file /etc/ssl/certs/internal-root-ca.crt \
  -keystore /app/certs/custom-truststore.p12 \
  -storetype PKCS12 -storepass:env TRUSTSTORE_PASSWORD
```

Certificate renewal can also fail silently at the reload step: Certbot or an ACME client writes the new files to disk, yet Nginx or an ingress controller keeps serving the old certificate from memory until reloaded. Always monitor expiration against the live HTTPS endpoint rather than relying solely on files on disk.

Run through this checklist whenever you deploy or rotate TLS certificates:

- [ ] Confirm `TLSv1.3` negotiation and `Verify return code: 0 (ok)` with `openssl s_client -showcerts -verify_hostname <host> -verify_return_error`.
- [ ] Serve the full certificate chain (`fullchain.pem`) containing both the leaf and intermediate CA certificates.
- [ ] Keep 0-RTT early data (`ssl_early_data`) disabled on any route that mutates state or isn't strictly idempotent.
- [ ] Alert on certificate expiration by probing live HTTPS endpoints, not just checking certificate files on disk.

## References

{% linkpreview "https://www.rfc-editor.org/rfc/rfc9846.html" %}

{% linkpreview "https://datatracker.ietf.org/doc/html/rfc5280" %}

- [RFC 9846 - TLS 1.3](https://www.rfc-editor.org/rfc/rfc9846.html)
- [OpenSSL 3.6 - s_client](https://docs.openssl.org/3.6/man1/openssl-s_client/)
- [Java 21 - JSSE Reference Guide](https://docs.oracle.com/en/java/javase/21/security/java-secure-socket-extension-jsse-reference-guide.html)
