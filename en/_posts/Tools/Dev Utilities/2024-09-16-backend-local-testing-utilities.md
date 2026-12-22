---
title: "Four tools for testing backend integrations locally"
description: "Capture local email with Mailpit, inspect sandbox webhooks, and exercise HTTP failures and REST client mapping without depending on production services."
date: 2024-09-16 12:00:00 +0900
tags: [backend, testing, rest-api, dx]
alt_url: /posts/backend-local-testing-utilities/
---

> Testing an external integration locally is easier when I can see what crosses the network. I use Mailpit for outgoing email, Webhook.site for a first look at sandbox callbacks, and public HTTP fixtures to explore client behavior.

> These examples use Spring Boot 3.3, Kotlin, Java 21, and Docker Compose.
{: .prompt-info }

## Match the tool to the integration boundary

When building a backend service locally, verifying external integration boundaries often takes longer than writing the core domain logic. Sending test emails through a real SMTP server risks hitting quotas or emailing real users. Debugging payment or OAuth callbacks solely from documentation fails whenever a provider sends an undocumented header or nested JSON field. And forcing a healthy sandbox API to emit a 503 error or a slow response so you can test `RestClient` timeouts is rarely straightforward.

Choosing a focused utility for each boundary lets you inspect what actually crosses the wire without touching production infrastructure.

| Tool | Primary use | Where it runs | Key feature | Main limitation |
| :--- | :--- | :--- | :--- | :--- |
| **Mailpit** | Local SMTP capture | Local Docker container | SMTP on `1025`, Web UI preview on `8025` | Misconfigured profiles can send via prod SMTP |
| **Webhook.site** | Third-party callback inspection | Hosted web SaaS | Real-time method, headers, and raw body | Never send real PII or production secrets |
| **httpbin.org** | HTTP latency and error checks | Public HTTP service | `/status/{code}`, `/delay/{n}`, `/headers` | Unreliable for automated CI pipelines |
| **JSONPlaceholder** | Quick REST CRUD prototyping | Public REST API | Standard `/posts` and `/users` JSON | Write requests return fake, non-persisted data |

I rely on these four tools for interactive local exploration. Once a check moves into automated CI, replace public endpoints with local test doubles you control so an upstream hiccup never breaks a merge gate.

## Capture outgoing mail with Mailpit

Wiring a local Spring Boot app directly to Gmail SMTP or AWS SES clutters test inboxes and invites accidental sends. **Mailpit** is the actively maintained Go replacement for the archived MailHog project. It runs in a lightweight container, intercepts SMTP traffic on port `1025`, stores messages locally in SQLite or memory without relaying them, and renders HTML, plain-text parts, and attachments immediately in a Web UI on port `8025`.

```yaml
# docker-compose.yml
services:
  mailpit:
    image: axllent/mailpit:latest
    container_name: mailpit
    restart: unless-stopped
    ports:
      - "1025:1025" # SMTP port
      - "8025:8025" # Web UI port
    environment:
      MP_MAX_MESSAGES: 500
```

Point your local Spring Boot profile (`application-local.yml`) at Mailpit. By default, Mailpit accepts local SMTP connections without authentication or STARTTLS.

```yaml
# src/main/resources/application-local.yml
spring:
  mail:
    host: localhost
    port: 1025
    properties:
      mail:
        smtp:
          auth: false
          starttls:
            enable: false
```

Start Docker Compose, activate the `local` profile, trigger `JavaMailSender`, and open `http://localhost:8025`. Every outgoing message lands in the local inbox where you can verify recipients, subject encoding, HTML layout, and verification links across both MIME parts. If the Spring Boot application itself runs inside Docker Compose, replace `localhost` with the `mailpit` service name so container networking resolves the SMTP host properly.

> Keep Mailpit settings strictly inside `application-local.yml` and never leave live production SMTP credentials in the default `application.yml`. A missing profile flag during local testing can send verification emails to real customers.
{: .prompt-warning }

## Record a sandbox callback with Webhook.site

Asynchronous callbacks—such as payment gateway notifications or OAuth webhooks—are notoriously hard to debug when the live payload differs slightly from the provider's docs. [Webhook.site](https://webhook.site/) generates a unique public receiver URL on arrival and streams every incoming request's HTTP method, query string, headers (such as `X-Hub-Signature-256`), and raw body over WebSocket in real time.

My preferred local loop is to point the provider's sandbox webhook at Webhook.site first, inspect the exact headers and raw payload, and then click `Copy as cURL`. Pointing that copied command at `http://localhost:8080` lets me replay the exact request repeatedly while iterating on controller deserialization and signature verification. Keep the original raw body bytes intact when checking HMAC signatures. Only introduce a tunnel like ngrok or Cloudflare Tunnel later, when the provider must receive a live HTTP response from your local server during end-to-end integration.

> Anyone who knows a free Webhook.site URL can read the captured requests. Send only sandbox dummy payloads and sample secrets—never route customer PII, production API keys, or live payment data through a hosted receiver.
{: .prompt-warning }

## Reproduce delays and server errors with httpbin

A healthy sandbox that always returns `200 OK` won't tell you whether your HTTP client actually enforces timeouts or handles `5xx` responses cleanly. [httpbin.org](https://httpbin.org/) lets you request exact status codes, artificial delays, and header echoes on demand. Here is what the live responses look like with `curl`.

```bash
# Inspect a 503 response
curl -i -sS https://httpbin.org/status/503
```

```text
HTTP/2 503
access-control-allow-origin: *
content-length: 0
content-type: text/html; charset=utf-8
```

A second request asks the server to hold the response for two seconds. Total elapsed time includes network round-trip overhead and varies with latency.

```bash
# Inspect a two-second delay (about 2.6 seconds with network overhead in this example)
curl -sS -w "\nHTTP_CODE:%{http_code} TIME:%{time_total}s\n" https://httpbin.org/delay/2
```

```json
{
  "args": {},
  "headers": {
    "Accept": "*/*",
    "Host": "httpbin.org",
    "User-Agent": "curl/8.7.1"
  },
  "method": "GET",
  "origin": "203.0.113.10",
  "url": "https://httpbin.org/delay/2"
}
HTTP_CODE:200 TIME:2.595131s
```

To confirm that a custom trace or authorization header actually leaves your client intact, hit `/headers` and read the echoed JSON.

```bash
# Ask the server to echo a custom header
curl -sS -H "X-Trace-Id: req-20240916" https://httpbin.org/headers
```

```json
{
  "headers": {
    "Accept": "*/*",
    "Host": "httpbin.org",
    "User-Agent": "curl/8.7.1",
    "X-Trace-Id": "req-20240916"
  }
}
```

Configuring Spring's `RestClient` with `JdkClientHttpRequestFactory` and a one-second connect and read timeout lets you verify both failure paths directly. Calling `/delay/2` raises `ResourceAccessException`, while `/status/503` raises `HttpServerErrorException.ServiceUnavailable`. Separating those two branches matters in production because a read timeout leaves upstream state ambiguous, whereas an explicit `503` confirms the server rejected the request.

```kotlin
// src/main/kotlin/com/example/demo/client/HttpBinClientConfig.kt
package com.example.demo.client

import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Configuration
import org.springframework.http.client.JdkClientHttpRequestFactory
import org.springframework.web.client.RestClient
import java.net.http.HttpClient
import java.time.Duration

@Configuration
class HttpBinClientConfig {

    @Bean
    fun httpBinRestClient(builder: RestClient.Builder): RestClient {
        val httpClient = HttpClient.newBuilder()
            .connectTimeout(Duration.ofSeconds(1))
            .build()

        val requestFactory = JdkClientHttpRequestFactory(httpClient).apply {
            setReadTimeout(Duration.ofSeconds(1))
        }

        return builder
            .baseUrl("https://httpbin.org")
            .requestFactory(requestFactory)
            .build()
    }
}
```

Because public `httpbin.org` can slow down under shared traffic, keep it for manual local checks. For automated CI tests, run a local Docker container (`kennethreitz/httpbin`), WireMock, or MockWebServer for deterministic latency and responses.

## Prototype REST mapping with JSONPlaceholder

When a partner API is still under construction and you want to verify `RestClient` serialization and DTO deserialization right away, [JSONPlaceholder](https://jsonplaceholder.typicode.com/) exposes clean `/posts` and `/users` REST resources with zero setup.

```bash
# Fetch one post
curl -sS https://jsonplaceholder.typicode.com/posts/1
```

```json
{
  "userId": 1,
  "id": 1,
  "title": "sunt aut facere repellat provident occaecati excepturi optio reprehenderit",
  "body": "quia et suscipit\nsuscipit recusandae consequuntur expedita et cum\nreprehenderit molestiae ut ut quas totam\nnostrum rerum est autem sunt rem eveniet architecto"
}
```

You can also exercise `POST`, `PUT`, `PATCH`, and `DELETE` requests to check request-body serialization and response parsing.

```bash
# Send a create request (simulated response)
curl -sS -X POST https://jsonplaceholder.typicode.com/posts \
  -H "Content-Type: application/json" \
  -d '{"title":"test","body":"hello","userId":1}'
```

```json
{
  "title": "test",
  "body": "hello",
  "userId": 1,
  "id": 101
}
```

Keep one critical caveat in mind: every mutating call returns a **simulated (fake) response**. The `POST` above returns `id: 101`, but nothing is written on the server, so a follow-up `GET /posts/101` returns `404`. Use JSONPlaceholder to check client wiring and JSON mapping, and switch to a stateful local mock server whenever your test needs create-then-read consistency.

## Choose repeatable checks for CI

### Local mock tools vs. live external integrations (when not to use them)

These four utilities accelerate local feedback loops, but they cannot replace every integration check. Move to a staging sandbox or a controlled local test double in three cases:

- **Real email deliverability and DNS authentication (SPF/DKIM/DMARC)**: Mailpit verifies message content and MIME rendering, not whether AWS SES or Gmail accepts your sending domain without flagging spam. Validate deliverability and TLS handshakes in staging.
- **Live signature verification and network policies**: Once Webhook.site reveals the payload shape, verify real HMAC signing keys, IP allowlists, and mTLS handshakes against the provider's actual sandbox environment.
- **Automated CI pipelines**: Depending on public `httpbin.org` or `JSONPlaceholder` in CI turns third-party downtime into flaky builds. Keep CI deterministic with WireMock, MockWebServer, or Testcontainers.

### Practical checklist

- [ ] Mailpit settings live strictly in `application-local.yml`, and no production SMTP credentials remain in the default `application.yml`.
- [ ] Only sanitized sandbox payloads and dummy secrets are sent to Webhook.site—never real customer PII or live API keys.
- [ ] `RestClient` configures both `connectTimeout` and `readTimeout`, and tests timeout (`/delay/2`) and 5xx (`/status/503`) exception paths separately.
- [ ] Automated CI suites use WireMock, MockWebServer, or local containers instead of calling public `httpbin.org` or `JSONPlaceholder`.

{% linkpreview "https://mailpit.axllent.org/" %}

{% linkpreview "https://httpbin.org/" %}

{% linkpreview "https://jsonplaceholder.typicode.com/guide/" %}
