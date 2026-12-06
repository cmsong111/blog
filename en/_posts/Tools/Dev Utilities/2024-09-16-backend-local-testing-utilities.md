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

An email template, a payment callback, and a slow upstream response all require different evidence. I want to inspect the rendered email, capture the callback headers and body, or reproduce a failure that the upstream sandbox rarely emits. It helps to choose tools that reveal the relevant part of the exchange.

| Tool | Use | Where it runs | Limitation |
| :--- | :--- | :--- | :--- |
| Mailpit | Inspect outbound SMTP and message rendering | Local Docker container | Select the local mail profile before sending |
| Webhook.site | Inspect incoming third-party callbacks | Hosted receiver | Keep production data and credentials out |
| httpbin.org | Request delays, statuses, and header echoes | Public HTTP endpoint | Availability and timing vary |
| JSONPlaceholder | Explore REST resources and DTO mapping | Public HTTP endpoint | The fake write responses don't persist data |

I use public endpoints for interactive investigation. Tests that run in CI need fixtures I control so a remote outage doesn't become a failed build.

## Capture outgoing mail with Mailpit

A local verification email should stay on the development machine. Mailpit provides an SMTP endpoint on port `1025` and a web UI on port `8025`. It captures messages for inspection without relaying them by default. The UI lets me check the HTML and plain-text renderings and see whether an attachment arrived.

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

Point the local Spring Boot profile, `application-local.yml`, at the capture service. Mailpit's default local SMTP configuration does not require authentication or TLS.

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

After starting Compose and activating the local profile, send the message through `JavaMailSender` and open `http://localhost:8025`. I check the recipient and subject first, then the actual link in both MIME versions. If the Spring process also runs in Compose, use the Mailpit service name for the mail host. Inside its own container, `localhost` refers to the Spring container.

> Keep the test SMTP settings in the local profile. A production SMTP account in the default configuration can send development messages to real recipients by accident.
{: .prompt-warning }

## Record a sandbox callback with Webhook.site

Payment providers and OAuth integrations can be difficult to debug from docs alone. A sandbox callback captured by [Webhook.site](https://webhook.site/) shows the incoming HTTP method, query parameters, headers, and raw body. For example, a provider may deliver a signature in `X-Hub-Signature-256`, or encode a nested value differently from the documentation sample.

I use the service's `Copy as cURL` action to capture the request, point the copied sandbox request at `localhost:8080`, and replay it when working on the controller and DTO mapping. Keep the original body encoding when the verification logic depends on raw bytes. A tunnel such as ngrok or Cloudflare Tunnel is useful later if the provider must call the development server directly.

> Anyone with a free receiver URL may be able to view incoming requests. Send sandbox data and sample secrets only. Keep production API keys, real payment records, and customer information out of hosted captures.
{: .prompt-warning }

## Reproduce delays and server errors with httpbin

The normal success response doesn't exercise a timeout or a 503 branch. [httpbin](https://httpbin.org/) makes those responses easy to ask for directly.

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

A second request introduces a two-second delay. The time shown by `curl` includes network overhead and can vary.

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

To see whether a request header made it to the server, send it to the echo endpoint.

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

Spring's `JdkClientHttpRequestFactory` can give a `RestClient` a one-second read timeout. With that setup, `/delay/2` exercises `ResourceAccessException` and `/status/503` exercises `HttpServerErrorException.ServiceUnavailable`. Keeping them separate makes the handling policy easier to verify. A read timeout and a completed HTTP response with an error status provide different evidence about what happened upstream.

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

Use the public endpoint for an interactive check. A self-hosted httpbin container, WireMock, or MockWebServer gives repeatable timing and response fixtures for automated tests.

## Prototype REST mapping with JSONPlaceholder

[JSONPlaceholder](https://jsonplaceholder.typicode.com/) provides sample `/posts` and `/users` resources. I can check that the client maps the shape of a conventional REST response while a partner API is still unavailable.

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

The write endpoints are useful for exercising request serialization and mapping the returned body.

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

That `id: 101` is a simulated response. A subsequent `GET /posts/101` returns 404 because the API didn't persist the POST. Use a stateful local mock or a test database when the test needs to prove create-then-read behavior.

## Choose repeatable checks for CI

- Check a rendered message in Mailpit before testing mail delivery with a sandbox account.
- Replay a sanitized callback locally when verifying payload mapping or header handling.
- Exercise the timeout and HTTP error paths separately with a server you control.
- Use JSONPlaceholder to explore response shapes and local stateful fixtures for write semantics.
- Keep CI independent of shared public services by using WireMock, MockWebServer, or Testcontainers.

[JSONPlaceholder guide](https://jsonplaceholder.typicode.com/guide/)
