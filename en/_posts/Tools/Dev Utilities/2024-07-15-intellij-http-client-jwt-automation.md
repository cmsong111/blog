---
title: "Testing APIs and reusing JWTs in IntelliJ HTTP Client"
description: "Keep HTTP requests in Git, inject JWTs from login responses, test multipart uploads, and run IntelliJ HTTP Client scenarios from the ijhttp CLI."
date: 2024-07-15 12:00:00 +0900
tags: [dx, rest-client, testing, jwt]
alt_url: /posts/intellij-http-client-jwt-automation/
mermaid: true
---

> Copying a JWT out of a login response broke my flow every time I tested an authenticated API. Keeping the request and its response handler in an IntelliJ `.http` file let me run the whole sequence from the editor.

> The examples use IntelliJ IDEA Ultimate 2024.1 and JetBrains' `ijhttp` CLI.
{: .prompt-info }

## Keep API scenarios next to the code

Testing an endpoint dozens of times a day quickly exposes the friction of keeping API requests outside the repository. With a separate Postman collection, every renamed path or added request field meant updating two places by hand. Copying a freshly issued JWT from a login response and pasting it into an `Authorization` header broke my focus even more often.

IntelliJ HTTP Client stores requests in plain-text `.http` files, so they live in the same Git repository as the controller code. When a pull request changes an API contract, reviewers see the matching `.http` diff right next to the endpoint and can run the scenario directly from the IDE without importing a separate collection.

| Concern | IntelliJ HTTP Client (`.http`) | Postman |
| :--- | :--- | :--- |
| Version history | Plain-text files in Git with reviewable PR diffs | Cloud workspace sync or manual JSON export |
| License and access | Built into IntelliJ IDEA Ultimate; `ijhttp` CLI is free | Free tier available; approachable GUI for QA and PMs |
| Environment secrets | Separate shared and private JSON files | Workspace variables and Vault support |
| Extended workflows | JavaScript response assertions and CI CLI runner | Built-in mock servers and public API doc portals |

I use `.http` files when backend engineers own the scenarios, work inside the codebase, and want the same requests to run in CI. Knowing **when not to use it** is just as important. If many teammates don't hold an IntelliJ Ultimate license, or if non-developer QA and product teammates need to trigger endpoints and inspect payloads themselves, `.http` files add unnecessary friction. When a frontend team needs a hosted mock server or a public documentation portal before the backend is ready, Postman or an OpenAPI-first tool is a better fit.

## Split shared settings from private credentials

Checking `.http` files into Git only works if you separate shared environment hosts from sensitive credentials. IntelliJ HTTP Client supports this split natively with two files: `http-client.env.json` for shared defaults and `http-client.private.env.json` for secrets that never enter version control.

`http/http-client.env.json` (tracked in Git)

```json
{
  "local": {
    "baseUrl": "http://localhost:8080",
    "testEmail": "dev@example.com"
  },
  "dev": {
    "baseUrl": "https://dev-api.example.com",
    "testEmail": "dev@example.com"
  }
}
```

`http/http-client.private.env.json` (listed in `.gitignore`)

```json
{
  "local": {
    "testPassword": "local-dev-password"
  },
  "dev": {
    "testPassword": "dev-server-password"
  }
}
```

When you execute a request, the client loads `http-client.env.json` first and then reads `http-client.private.env.json`, merging properties under the active environment key (`local` or `dev`). If the same key appears in both files, the private file takes precedence and overrides the shared value. That lets you keep safe base URLs and non-sensitive test emails in Git while overriding passwords, client secrets, and API keys locally.

```gitignore
# .gitignore
**/http-client.private.env.json
.idea/httpRequests/
```

> The IDE stores request execution history—including bearer tokens and full response bodies—under `.idea/httpRequests/`. Add both `http-client.private.env.json` and `.idea/httpRequests/` to `.gitignore` before running your first authenticated request. If a credential is pushed by mistake, rotate it immediately and scrub it from Git history.
{: .prompt-warning }

Commit an `http-client.private.env.json.example` template with empty values so new teammates immediately see which keys they need to populate locally. In CI, generate or mount the private file from the pipeline's secret store at runtime, and double-check the active environment selector before running any state-changing request against a shared `dev` server.

## Capture the access token from the login response

Appending a {% raw %}`> {% ... %}`{% endraw %} JavaScript response handler block to a request lets you inspect the response, assert its contract, and store values for downstream requests. Grouping the login call and authenticated endpoints in the same file with `###` separators turns manual token copying into a single repeatable flow.

```mermaid
flowchart TD
    A["Load environment variables"] --> B["Send login request"]
    B --> C["Run response handler"]
    C --> D["Store access token"]
    D --> E["Send authenticated request"]
```

{% raw %}
```http
### 1. Log in and store the JWT
POST {{baseUrl}}/api/auth/login
Content-Type: application/json

{
  "email": "{{testEmail}}",
  "password": "{{testPassword}}"
}

> {%
    client.test("Login succeeds (200 OK)", function () {
        client.assert(response.status === 200, "Expected 200, received " + response.status);
        client.assert(response.body.accessToken !== undefined, "Missing accessToken");
    });

    client.global.set("accessToken", response.body.accessToken);
%}

### 2. Fetch the current member with the stored JWT
GET {{baseUrl}}/api/members/me
Authorization: Bearer {{accessToken}}
Accept: application/json
```
{% endraw %}

When the server responds with `Content-Type: application/json`, the HTTP Client automatically parses the response body into a JavaScript object. You can read `response.body.accessToken` or nested JSON fields directly without calling `JSON.parse()`. Values saved through `client.global.set()` live in the IDE's session memory, so any subsequent request—even in a different `.http` file during the same session—can expand {% raw %}`{{accessToken}}`{% endraw %} in its `Authorization` header.

Because `client.global` is volatile session state, restarting IntelliJ or starting a fresh `ijhttp` process clears every stored token. Always place the login request at the top of a scenario file so execution order is obvious. When running individual requests in the IDE, watch the login assertion result closely: if login fails while a previous token is still cached in memory, downstream requests can temporarily succeed with a stale token and hide an authentication regression.

## Assert the response and upload a file

`client.test()` groups related checks and `client.assert()` fails the test whenever a condition evaluates to false. IntelliJ reports the pass/fail breakdown in the **Services** tool window under the `Tests` tab, giving you feedback similar to a JUnit run. For endpoints that accept file uploads, `multipart/form-data` requests can stream local binary fixtures directly via the `< ./path` syntax.

{% raw %}
```http
### Upload a profile image and metadata
POST {{baseUrl}}/api/members/me/profile-image
Authorization: Bearer {{accessToken}}
Content-Type: multipart/form-data; boundary=WebAppBoundary

--WebAppBoundary
Content-Disposition: form-data; name="metadata"
Content-Type: application/json

{
  "displayName": "Namju Kim",
  "isPublic": true
}
--WebAppBoundary
Content-Disposition: form-data; name="file"; filename="avatar.png"
Content-Type: image/png

< ./fixtures/avatar.png
--WebAppBoundary--

> {%
    client.test("Upload succeeds and returns an image URL", function () {
        client.assert(response.status === 200 || response.status === 201, "Upload failed: " + response.status);
        client.assert(response.contentType.mimeType === "application/json", "Expected a JSON response");
        client.assert(response.body.imageUrl && response.body.imageUrl.startsWith("https://"), "Missing HTTPS imageUrl");
    });
%}
```
{% endraw %}

File paths after `<` resolve relative to the `.http` file's own directory. If you prefer an explicit project-root path, use {% raw %}`< {{$projectRoot}}/http/fixtures/avatar.png`{% endraw %} so the request stays portable across developer machines and CI checkouts.

Two multipart formatting details cause most 400 and 415 errors. First, each part must have **one blank line** between its part headers and its body, and the final boundary must close with two trailing hyphens (`--WebAppBoundary--`). Second, when calling a Spring MVC endpoint that binds a JSON DTO and a file via `@RequestPart`, declare `Content-Type: application/json` on the metadata part itself. Without it, Spring falls back to `application/octet-stream` and rejects the request with `415 Unsupported Media Type`.

## Run the same request file in CI

JetBrains publishes the standalone **`ijhttp`** CLI so the exact `.http` scenarios you run in the editor can act as smoke or contract checks in a terminal or CI pipeline. On macOS, you can install it with Homebrew.

```bash
# Install through Homebrew and run the scenario
brew install ijhttp

ijhttp --env-file http/http-client.env.json \
       --private-env-file http/http-client.private.env.json \
       --env dev \
       http/auth-and-profile.http
```

If your CI runner already has Docker, the official container image avoids installing a separate binary and resolves paths under the mounted `/workdir` directory.

```bash
# Run in Docker and produce a JUnit report
docker run --rm -i \
  -v "$PWD:/workdir" \
  jetbrains/intellij-http-client \
  --env-file http/http-client.env.json \
  --private-env-file http/http-client.private.env.json \
  --env dev \
  --report \
  http/auth-and-profile.http
```

Passing `--report` writes a JUnit XML file to `reports/report.xml`, which CI platforms can parse to surface failing assertions and fail the build automatically. Before wiring a scenario into a merge gate, watch out for three operational pitfalls:

1. **Accidentally committing private environments**: Configure `.gitignore` first and commit an empty `.example` file so contributors never copy real credentials into tracked files.
2. **Hidden ordering dependencies on `client.global`**: Since every `ijhttp` invocation starts with empty global state, verify that the file runs cleanly from top to bottom rather than relying on tokens left over from an earlier IDE run.
3. **Malformed multipart boundaries or missing fixtures**: Relative paths must exist in the repository checkout, and any missing blank line or closing `--` on the boundary will break the upload with a 400 error.

## Checklist and references

Before standardizing `.http` scenarios and `ijhttp` checks across a repository, confirm these four items:

- [ ] Both `**/http-client.private.env.json` and `.idea/httpRequests/` are listed in `.gitignore`, and a safe `.example` template is committed for onboarding.
- [ ] The login request sits at the top of the scenario file and asserts both `response.status` and the presence of `accessToken` via `client.assert()`.
- [ ] Multipart `@RequestPart` requests specify `Content-Type: application/json` on JSON parts, include a blank line before each body, and close with `--boundary--`.
- [ ] The CI job runs `ijhttp --report`, publishes `reports/report.xml`, and fails the pipeline when any assertion fails.

{% linkpreview "https://www.jetbrains.com/help/idea/http-client-in-product-code-editor.html" %}

{% linkpreview "https://www.jetbrains.com/help/idea/http-client-cli.html" %}
