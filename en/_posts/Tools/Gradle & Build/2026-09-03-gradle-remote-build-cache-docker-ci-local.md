---
title: "Self-hosting a Gradle Remote Build Cache with Docker"
description: "Set up gradle/build-cache-node with Docker Compose, separate CI push and local pull permissions, and measure FROM-CACHE build speedups and cache misses."
date: 2026-09-03 10:00:00 +0900
tags: [gradle, docker, caching, ci-cd, performance]
alt_url: /posts/gradle-remote-build-cache-docker-ci-local/
mermaid: true
---

> Running a clean build on your laptop for a commit CI already compiled and tested wastes minutes on every branch switch. This guide sets up the official `gradle/build-cache-node:21.2.2` Docker container with separate CI write (`isPush = true`) and developer read (`isPush = false`) credentials, then verifies `FROM-CACHE` reuse, build speedups, and cache-miss recovery across isolated directories.

> All configurations and measurements in this post come from a 5-module Java 21 project running Gradle 9.9.2, OpenJDK 21.0.12.1 LTS, Docker 29.9.3, and `gradle/build-cache-node:21.2.2`.
{: .prompt-info }

## Why remote build caching works across machines

Gradle's local build cache (`$GRADLE_USER_HOME/caches/build-cache-1`) speeds up branch switches on a single laptop, but it cannot share outputs across developers or ephemeral CI runners. Once you run `clean` or check out a fresh commit, Gradle recompiles and retests code that CI already verified.

Before running any `@CacheableTask` such as `compileJava`, `compileTestJava`, or `test`, Gradle hashes the task class, classpath, normalized input contents and relative paths, and compiler or JVM flags into a 32-character hex cache key. When a remote HTTP build cache is configured, Gradle resolves each task through this flow:

```mermaid
flowchart TD
    CI["CI Runner (ci-writer)"] -->|"PUT /cache/<key> (isPush=true)"| NODE["Build Cache Node (Docker)"]
    NODE -->|"config.yaml access control"| STORE["Remote Cache Storage"]
    DEV["Developer Local (dev-reader)"] -->|"GET /cache/<key> (isPush=false)"| NODE
    NODE -->|"Restore tar.gz on hit"| LOCAL["Local Cache & FROM-CACHE"]
```

Relocatability makes cross-machine sharing possible. Because Gradle normalizes input file paths relative to the project rather than using absolute paths, a CI workspace and a developer's local checkout produce the same cache key. When Gradle pulls an entry from the remote node, it also populates the local cache so subsequent local builds skip the network round trip.

### Choosing a caching tier and when not to use it

| Option | Local Build Cache | Self-Hosted Remote Cache (Docker) | Gradle Develocity (Commercial) |
| :--- | :--- | :--- | :--- |
| **Sharing scope** | Single machine | Internal CI runners + all developers | Multi-region teams and replication |
| **Infrastructure** | None | One internal VM or container + disk | Paid license and cluster |
| **Access control** | Filesystem permissions | Per-user `read`/`readwrite` in `config.yaml` | SSO, fine-grained RBAC, geo-replication |
| **Diagnostics** | Local `--info` logs | Basic web UI (hit rate, storage) | Build Scan cache-miss comparison |

A remote build cache is not always faster. Skip it or narrow the cached tasks in two cases:

- **Slow links with huge artifacts**: If downloading multi-hundred-MB archives over a VPN takes longer than executing the task locally, remote caching slows builds down.
- **Non-deterministic task inputs**: If builds embed timestamps, absolute paths, or random values into task inputs, cache hits drop and you only pay the overhead of remote lookups and uploads.

## Running a Build Cache Node with Docker

The fastest way to host an internal cache server is running `gradle/build-cache-node` with Docker Compose. If you start the container without `conf/config.yaml`, the node refuses all cache traffic and logs this warning:

```text
WARNING: This build cache is unusable as a build cache due to its access control settings - anonymous access is disabled and no users are defined.
```

Before starting the service, create `cache-data/conf/config.yaml` to disable anonymous access (`anonymousLevel: none`) and split permissions between a CI writer (`ci-writer`) and a read-only developer account (`dev-reader`). Generate password hashes with the image's built-in `hash` command, which enforces at least 8 characters including a digit and a special character:

```bash
printf '%s' "$CI_CACHE_PASSWORD" \
  | docker run -i --rm --platform linux/amd64 gradle/build-cache-node:21.2.2 hash -p -
```

Place the generated salted hashes in `config.yaml`. Because `hash -p -` already includes double quotes in its output, paste it as-is without wrapping it in quotes again. Version `21.2.2` strictly validates `version: 5`—unsupported schema versions or unknown keys cause the container to exit immediately on startup.

```yaml
# cache-data/conf/config.yaml
version: 5
cache:
  accessControl:
    anonymousLevel: none
    users:
      ci-writer:
        password: <paste build-cache-node hash -p - output as-is>
        level: readwrite
      dev-reader:
        password: <paste build-cache-node hash -p - output as-is>
        level: read
```

Start the node with `docker-compose.yml`. Because `gradle/build-cache-node:21.2.2` publishes only a `linux/amd64` image, specify `platform: linux/amd64` when running locally on ARM64 hosts such as Apple Silicon.

```yaml
# docker-compose.yml
services:
  build-cache-node:
    image: gradle/build-cache-node:21.2.2
    platform: linux/amd64
    container_name: gradle-build-cache-node
    command:
      - start
      - --data-dir=/data
      - --port=5071
    ports:
      - "15071:5071"
    volumes:
      - ./cache-data:/data
    restart: unless-stopped
```

Verify access control with `curl` before pointing Gradle at the server. The `/cache/<key>` endpoint validates that `<key>` is a 32-character hex MD5 string and returns `HTTP 400` otherwise.

```bash
KEY="0123456789abcdef0123456789abcdef"

# 1) Anonymous access blocked -> HTTP 403
curl -s -o /dev/null -w "%{http_code}\n" "http://localhost:15071/cache/$KEY"

# 2) Read-only user PUT blocked -> HTTP 403
curl -s -o /dev/null -w "%{http_code}\n" -u "dev-reader:$DEV_CACHE_PASSWORD" \
  -X PUT -d "probe" "http://localhost:15071/cache/$KEY"

# 3) CI writer PUT and developer reader GET allowed -> HTTP 200
curl -s -o /dev/null -w "%{http_code}\n" -u "ci-writer:$CI_CACHE_PASSWORD" \
  -X PUT -d "probe" "http://localhost:15071/cache/$KEY"
curl -s -o /dev/null -w "%{http_code}\n" -u "dev-reader:$DEV_CACHE_PASSWORD" \
  "http://localhost:15071/cache/$KEY"
```

## Splitting CI and local developer Gradle settings

Allowing local developer machines to push (`isPush = true`) risks polluting the shared cache with unverified local changes or environment quirks. Keep CI as the single writer (`isPush = true`) and configure developer workstations as pull-only (`isPush = false`).

Enable build caching and parallel execution in `gradle.properties`:

```properties
# gradle.properties
org.gradle.caching=true
org.gradle.parallel=true
org.gradle.jvmargs=-Xmx2g -XX:MaxMetaspaceSize=512m
```

Configure the remote `HttpBuildCache` in `settings.gradle.kts`, reading credentials and the endpoint from environment variables. If you maintain many repositories and want to avoid copying this block everywhere, you can centralize it inside a [company-wide Gradle Settings plugin](/en/posts/gradle-settings-plugin-and-publishable-conventions/).

```kotlin
// settings.gradle.kts
import java.net.URI

rootProject.name = "commerce-platform"

include(
    "core-domain",
    "pricing-engine",
    "inventory-service",
    "order-service",
    "billing-service",
)

val isCi = System.getenv("CI").equals("true", ignoreCase = true)
val isPushEnabled = isCi || System.getenv("GRADLE_CACHE_PUSH").equals("true", ignoreCase = true)
val remoteCacheUrl = System.getenv("GRADLE_REMOTE_CACHE_URL") ?: "http://localhost:15071/cache/"
val cacheUser = System.getenv("GRADLE_CACHE_USER")
val cachePassword = System.getenv("GRADLE_CACHE_PASSWORD")

buildCache {
    local {
        isEnabled = true
    }
    remote<HttpBuildCache> {
        url = URI.create(remoteCacheUrl)
        // For local Docker HTTP testing only. Use HTTPS in production.
        isAllowInsecureProtocol = remoteCacheUrl.startsWith("http://")
        isPush = isPushEnabled
        if (!cacheUser.isNullOrBlank() && !cachePassword.isNullOrBlank()) {
            credentials {
                username = cacheUser
                password = cachePassword
            }
        }
    }
}
```

Enforcing `level: read` on the server acts as a second guardrail. When I forced `GRADLE_CACHE_PUSH=true` with the `dev-reader` account, the server rejected the upload with `403: Forbidden`, Gradle disabled the remote cache for the remainder of that run, and the local build still succeeded cleanly:

```text
Could not store entry 9f2769a60bdcf24e1e9eff98ef3b0982 in remote build cache: Storing entry at 'http://localhost:15071/cache/9f2769a60bdcf24e1e9eff98ef3b0982' response status 403: Forbidden
...
BUILD SUCCESSFUL in 3s
The remote build cache was disabled during the build due to errors.
```

## Measured build times and FROM-CACHE verification

To test real cross-directory reuse, I built a 5-module Java 21 + JUnit 5 project (`core-domain`, `pricing-engine`, `inventory-service`, `order-service`, `billing-service`) across two isolated directories and two separate `GRADLE_USER_HOME` paths. Dependencies were pre-warmed beforehand so downloads didn't skew wall-clock times, and the developer's local `build-cache-1` directory was deleted before every single timed run.

```bash
# 1) CI role: cold build pushing entries to an empty remote cache
CI=true \
GRADLE_CACHE_USER=ci-writer \
GRADLE_CACHE_PASSWORD="$CI_CACHE_PASSWORD" \
./gradlew clean test --build-cache --no-daemon

# 2) Developer role: separate directory + empty local cache pulling from remote
rm -rf "$DEV_GRADLE_USER_HOME/caches/build-cache-1"
GRADLE_CACHE_USER=dev-reader \
GRADLE_CACHE_PASSWORD="$DEV_CACHE_PASSWORD" \
./gradlew clean test --build-cache --no-daemon
```

The first CI build (`--no-daemon`) executed 19 tasks, uploaded 15 cache entries (`124K` across the node's data directory) to the node, and finished in **5.082s**. That's roughly 1.0s slower than the `--no-build-cache` baseline median (**4.037s**), reflecting initial cache lookup misses plus archive packing and HTTP PUT overhead.

On the developer side, all **15 cacheable tasks** (`compileJava`, `compileTestJava`, and `test` across 5 modules) restored as `FROM-CACHE`. Running with `--info` confirmed Gradle fetched each key from the `pull-only` remote HTTP cache:

```text
Using remote HTTP build cache for the root build (pull-only, allowInsecureProtocol = true, allowUntrustedServer = false, authenticated = true, url = http://localhost:15071/cache/, useExpectContinue = false).
Loaded cache entry for task ':core-domain:compileJava' with cache key 8dfd15584f831449b31f6ead1418131a
...
> Task :core-domain:compileJava FROM-CACHE
> Task :pricing-engine:compileJava FROM-CACHE
> Task :inventory-service:compileJava FROM-CACHE
> Task :order-service:compileJava FROM-CACHE
> Task :billing-service:compileJava FROM-CACHE
...
> Task :billing-service:test FROM-CACHE

BUILD SUCCESSFUL in 2s
24 actionable tasks: 9 executed, 15 from cache
```

Here are the 3-run median wall-clock times across both `--no-daemon` and Warm Gradle Daemon runs:

| Mode | Baseline (`--no-build-cache`) | Remote Cache Hit (`FROM-CACHE`) | Reduction | `FROM-CACHE` Tasks |
| :--- | :---: | :---: | :---: | :---: |
| **`--no-daemon`** (3-run median) | 4.037s (3.973–4.229s) | **2.903s** (2.884–2.966s) | **-28.1%** | 15 / 24 |
| **Warm Daemon** (3-run median) | 1.861s (1.857–2.398s) | **0.868s** (0.486–1.065s) | **-53.4%** | 15 / 24 |

```mermaid
xychart-beta
    title "Clean build median time (seconds, lower is faster)"
    x-axis ["No-Daemon Base", "No-Daemon Cache", "Warm Base", "Warm Cache"]
    y-axis "Seconds (s)" 0 --> 5
    bar [4.037, 2.903, 1.861, 0.868]
```

Because `--no-daemon` pays roughly 2.5s of one-shot JVM startup on every run, the relative savings look modest at 28.1%. With a warm daemon matching day-to-day local development, median build time dropped by **53.4%** (and down to 0.486s, or -73.8%, on the third run).

## Partial cache hits and non-deterministic cache misses

Full cache hits happen right after pulling `main`, but day-to-day work usually hits two other patterns: editing a single module, or debugging why a task refuses to cache.

### Partial hits when editing a leaf module

After modifying only the leaf `billing-service` module and running `clean test --build-cache --no-daemon`, all 12 cacheable tasks in the four upstream modules remained `FROM-CACHE`. Only the 3 tasks in `billing-service` executed (3.996s total, 12 from cache, 12 executed). Changing a public ABI in a root module like `core-domain`, by contrast, invalidates downstream modules as expected.

### Cache misses from non-deterministic inputs

If `:test` tasks keep executing instead of pulling `FROM-CACHE`, check for dynamic values leaking into task inputs. Injecting `Instant.now()` as a `Test` system property reproduces the problem immediately:

```kotlin
// build.gradle.kts (reproducing a non-deterministic input)
tasks.withType<Test>().configureEach {
    if (providers.gradleProperty("breakCacheWithTimestamp").map(String::toBoolean).getOrElse(false)) {
        // Changes the task input hash on every run, forcing a cache miss
        systemProperty("build.timestamp", java.time.Instant.now().toString())
    }
}
```

With `-PbreakCacheWithTimestamp=true`, all 10 compilation tasks stayed `FROM-CACHE`, while **all 5 `:test` tasks missed and re-executed** (3.891s, 10 from cache, 14 executed):

```text
> Task :core-domain:compileJava FROM-CACHE
> Task :billing-service:compileTestJava FROM-CACHE
> Task :order-service:test
> Task :inventory-service:test
> Task :billing-service:test
> Task :core-domain:test
> Task :pricing-engine:test

BUILD SUCCESSFUL in 3s
24 actionable tasks: 14 executed, 10 from cache
```

Removing the flag immediately restored all 15 tasks to `FROM-CACHE` (2.875s). In real codebases, timestamps, Git commit hashes, absolute file paths, and build-time comments in generated sources are the most common culprits behind low hit rates.

## Production caveats and checklist

Keep these constraints from the benchmark in mind before rolling the setup out to a team:

> Remove `isAllowInsecureProtocol = true` in production. Terminate TLS (HTTPS) in front of the cache node with Nginx or a Kubernetes Ingress and keep the default `false` so HTTP Basic Auth credentials never travel in plaintext.
{: .prompt-warning }

- **Loopback vs. corporate network**: These numbers were measured over `localhost:15071`. Over a corporate LAN or VPN, test with your team's real artifact sizes to make sure download latency stays below local execution time.
- **Image architecture and suite size**: `gradle/build-cache-node:21.2.2` is `linux/amd64` only and ran under Docker Desktop emulation on Apple Silicon (`arm64`). Native `x86_64` Linux hosts avoid emulation overhead, and larger multi-minute test suites see higher percentage savings than a 5-module benchmark.
- **Branch isolation for pushes**: Restrict `isPush = true` to protected CI branches such as `main` or `release/*` so untrusted pull requests cannot overwrite shared cache entries.

### Pre-rollout checklist

- [ ] Set `anonymousLevel: none` and separate `readwrite` (CI) and `read` (developer) users in `config.yaml`.
- [ ] Terminate HTTPS at a reverse proxy and leave `isAllowInsecureProtocol` at its default (`false`).
- [ ] Enable `isPush = true` only on protected CI branches and keep developer workstations pull-only.
- [ ] Audit `--info` logs to verify timestamps, absolute paths, or random values aren't invalidating task keys.
- [ ] Cap disk usage on the cache node volume and treat stored entries as ephemeral, rebuildable data.

### References

{% linkpreview "https://docs.gradle.org/current/userguide/build_cache.html" %}

{% linkpreview "https://docs.gradle.com/build-cache-node/" %}
