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

In a certificate-based HTTPS handshake, ECDHE lets both peers agree on a shared secret without sending it over the wire. The server signs the handshake to prove it holds the private key for its certificate. Both sides derive traffic keys from the shared secret, then protect HTTP data with a symmetric AEAD cipher such as AES-GCM or ChaCha20-Poly1305.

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

A `HelloRetryRequest` asking for a different key share adds a round trip. Resumption can use a pre-shared key (PSK) on its own or combine it with an ephemeral key exchange. PSK-only sessions and 0-RTT early data lack forward secrecy. Early data can also be replayed, so reserve it for requests the server can safely process more than once.

## X.509 certificate chains and SNI

The server sends its leaf certificate first, followed by any intermediate certificates the client needs to build a path. The root typically comes from the client's trust store. The client validates the certification path and validity periods, then checks the requested hostname against the leaf certificate's Subject Alternative Name (SAN).

When several HTTPS domains share an IP address, the server has to choose a certificate before it can read the HTTP request. It can use the Server Name Indication (SNI) in the `ClientHello`. With Encrypted Client Hello (ECH), the inner `ClientHello` carrying the real server name is encrypted.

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

`-showcerts` lists the certificates the server sent. The verification log can also include the depth of a root found in the local trust store.

**Local TLS check.** I used OpenSSL 3.6.5 with temporary certificates. With the address and hostname set to the local server and its certificate trusted, the `s_client` command reported `TLSv1.3` and `Verify return code: 0 (ok)`. Changing only the verification hostname stopped the connection with error 62. In a separate local chain check, omitting the intermediate returned error 20.

## Production certificate pitfalls and checklist

A client that caches a missing intermediate or fetches it through AIA may still connect successfully. A client that cannot build the certification path fails verification.

The default SunJSSE implementation in Java 21 uses `javax.net.ssl.trustStore` when set. Otherwise it looks for `jssecacerts` and then `cacerts`. For a private CA, import its root into a dedicated truststore and point the JVM to that file.

```bash
keytool -importcert \
  -alias internal-root-ca \
  -file /etc/ssl/certs/internal-root-ca.crt \
  -keystore /app/certs/custom-truststore.p12 \
  -storetype PKCS12 -storepass:env TRUSTSTORE_PASSWORD
```

A server may keep serving the old certificate if it fails to reload after renewal. Check expiration at the live HTTPS endpoint as well as on disk.

- [RFC 9846 - TLS 1.3](https://www.rfc-editor.org/rfc/rfc9846.html) · [RFC 8446 at original publication](https://www.rfc-editor.org/rfc/rfc8446.html)
- [RFC 5280 - Internet X.509 Public Key Infrastructure](https://datatracker.ietf.org/doc/html/rfc5280)
- [OpenSSL 3.6 - s_client](https://docs.openssl.org/3.6/man1/openssl-s_client/)
- [Java 21 - JSSE Reference Guide](https://docs.oracle.com/en/java/javase/21/security/java-secure-socket-extension-jsse-reference-guide.html)
