---
title: "Gradle init scripts and custom distributions in private networks"
description: "Redirect Gradle repositories to an internal mirror without editing build scripts, and bundle init.d scripts in a SHA-256-verified custom distribution."
date: 2026-09-06 10:00:00 +0900
tags: [gradle, build-tools, security, ci-cd, java]
alt_url: /posts/gradle-init-script-and-custom-distribution/
mermaid: true
---

> In air-gapped or proxy-restricted networks, editing `mavenCentral()` across dozens of service repositories doesn't scale. On Gradle 8.14.3 with a local mock mirror, combining an init script, a custom Gradle distribution, Wrapper HTTP Basic Auth, and `distributionSha256Sum` rerouted all dependency traffic to the internal mirror without touching a single line of `settings.gradle.kts` or `build.gradle.kts`.

> All commands and logs in this post were verified on OpenJDK 21.0.12.1 LTS, Gradle 8.14.3, and a Python 3.14 local HTTP mock server (`http://127.0.0.1:18081`). Production requirements for HTTPS, internal CAs, and corporate proxies are covered in the final section.
{: .prompt-info }

## Why editing every build script breaks down

Once an organization runs dozens of Java or Kotlin repositories behind a corporate firewall, outbound calls to `repo.maven.apache.org` and `plugins.gradle.org` fail by default. Hardcoding internal Nexus or Artifactory URLs and credentials into every `settings.gradle.kts` and `build.gradle.kts` creates a maintenance burden whenever a repository URL or credential policy changes.

You have three standard ways to centralize repository routing in Gradle. A [Gradle Settings Plugin](/en/posts/gradle-settings-plugin-and-publishable-conventions/) works well when you want explicit, versioned configuration per repository. When you can't modify existing build scripts—or need to control the Gradle distribution download itself—init scripts and custom distributions fill the gap.

| Approach | When it runs | Project file changes | Controls Wrapper zip | Best fit |
| :--- | :--- | :--- | :--- | :--- |
| **`--init-script` / `~/.gradle/init.d/`** | Before settings evaluation | None | No | Injecting mirror rules on CI runners or managed dev machines |
| **Custom Gradle Distribution** | On Wrapper download | 2 lines in `gradle-wrapper.properties` | Yes | Auto-loading `init.d/` across CI and local machines with zero local setup |
| **Settings Plugin (`Plugin<Settings>`)** | During `settings.gradle.kts` | 1 plugin line in settings | No | Explicit per-repo versioning, shared catalogs, and remote build cache |

### When not to use a custom distribution

Skip custom distributions if you work in a small team with direct internet access or only maintain a handful of repositories. Every Gradle upgrade requires repackaging the zip archive and recalculating its SHA-256 checksum. Hidden global repository overrides also make builds harder for new engineers to trace, so prefer a Settings Plugin whenever explicit declarations are acceptable.

## How init scripts hook into the build and two traps

Bundling an init script inside a custom distribution's `init.d/` directory lets Gradle enforce mirror routing from the moment `./gradlew` runs.

```mermaid
flowchart TD
    A["Run ./gradlew"] --> B["Wrapper Basic Auth\nDownload custom zip"]
    B --> C["Verify distributionSha256Sum"]
    C --> D["Auto-load bundled init.d/"]
    D --> E["settingsEvaluated & afterProject\nSwap repos to internal mirror"]
    E --> F["Internal Mirror\n401 challenge -> 200 OK"]
```

Testing `company-mirror.init.gradle.kts` against Gradle 8.14.3 surfaced two traps that aren't obvious until you run a real build:

1. **No top-level `providers` in init scripts**: The top-level receiver of `*.init.gradle.kts` is `Gradle`, not `Project` or `Settings`. Calling `providers.gradleProperty(...)` at the top level fails compilation with `Unresolved reference: providers`. Pass `Settings.providers` inside `gradle.settingsEvaluated` and `Project.providers` inside `gradle.afterProject` to read `gradle.properties` and environment variables while staying Configuration Cache-friendly.
2. **Use `afterProject` instead of `beforeProject` or plain `allprojects`**: When a project's `build.gradle.kts` declares `repositories { mavenCentral() }`, both `beforeProject` and plain `allprojects` execute *before* the build script runs. Clearing repositories there does nothing because `mavenCentral()` gets added right back during script evaluation. Running `repositories.clear()` inside `gradle.afterProject` removes declared external repositories after the project script finishes evaluating.

## Replacing repositories without modifying project files

The test consumer project (`consumer-app`) knows nothing about the internal mirror. It declares `gradlePluginPortal()` and `mavenCentral()` and depends on `com.company.internal:corp-utils:1.0.0`, an internal artifact published only to the local mock mirror. If mirror replacement fails, dependency resolution can't succeed.

```kotlin
// consumer-app/settings.gradle.kts
pluginManagement {
    repositories {
        gradlePluginPortal()
        mavenCentral()
    }
}

rootProject.name = "consumer-app"
```

```kotlin
// consumer-app/build.gradle.kts
plugins {
    java
    application
}

java {
    toolchain {
        languageVersion.set(JavaLanguageVersion.of(21))
    }
}

repositories {
    mavenCentral()
}

dependencies {
    implementation("com.company.internal:corp-utils:1.0.0")
}

application {
    mainClass.set("com.company.app.Main")
}
```

The init script below replaces plugin management, dependency resolution management, and project-level repositories without editing either file above.

```kotlin
// company-mirror.init.gradle.kts
import org.gradle.api.artifacts.dsl.RepositoryHandler
import org.gradle.api.provider.ProviderFactory

fun resolveConfig(providers: ProviderFactory): Triple<String, String?, String?> {
    val mirrorUrl = providers.gradleProperty("internalRepoUrl")
        .orElse(providers.environmentVariable("INTERNAL_REPO_URL"))
        .orElse("http://127.0.0.1:18081/repository/maven-public/")
        .get()
    val repoUser = providers.gradleProperty("internalRepoUser")
        .orElse(providers.environmentVariable("INTERNAL_REPO_USER"))
        .orNull
    val repoPassword = providers.gradleProperty("internalRepoPassword")
        .orElse(providers.environmentVariable("INTERNAL_REPO_PASSWORD"))
        .orNull
    return Triple(mirrorUrl, repoUser, repoPassword)
}

fun RepositoryHandler.replaceWithInternalMirror(
    scopeLabel: String,
    mirrorUrl: String,
    repoUser: String?,
    repoPassword: String?,
    log: (String) -> Unit
) {
    val previousRepos = map { it.name }
    clear()
    maven {
        name = "CompanyInternalMirror"
        url = uri(mirrorUrl)
        // Local HTTP mock only; enforce HTTPS with your corporate CA in production
        isAllowInsecureProtocol = mirrorUrl.startsWith("http://")
        if (!repoUser.isNullOrBlank() && !repoPassword.isNullOrBlank()) {
            credentials {
                username = repoUser
                password = repoPassword
            }
        }
    }
    log("[company-mirror] Replaced $scopeLabel repositories $previousRepos -> [$mirrorUrl]")
}

gradle.settingsEvaluated {
    val (mirrorUrl, repoUser, repoPassword) = resolveConfig(providers)
    pluginManagement.repositories.replaceWithInternalMirror(
        "pluginManagement", mirrorUrl, repoUser, repoPassword
    ) { logger.lifecycle(it) }

    if (dependencyResolutionManagement.repositories.isNotEmpty()) {
        dependencyResolutionManagement.repositories.replaceWithInternalMirror(
            "dependencyResolutionManagement", mirrorUrl, repoUser, repoPassword
        ) { logger.lifecycle(it) }
    }
}

gradle.afterProject {
    if (repositories.isNotEmpty()) {
        val (mirrorUrl, repoUser, repoPassword) = resolveConfig(providers)
        repositories.replaceWithInternalMirror(
            "project(${project.path})", mirrorUrl, repoUser, repoPassword
        ) { logger.lifecycle(it) }
    }
}
```

The `if (repositories.isNotEmpty())` guard inside `gradle.afterProject` matters if a repository already enforces `RepositoriesMode.FAIL_ON_PROJECT_REPOS` in `settings.gradle.kts`. When project repositories are empty, the script leaves them alone and replaces `dependencyResolutionManagement.repositories` instead.

## Packaging a custom distribution with Wrapper auth and SHA-256

Asking every developer to copy files into `~/.gradle/init.d/` leads to drift and missing updates. Instead, place `company-mirror.init.gradle.kts` inside the official Gradle distribution's `init.d/` folder, zip it back up, and compute its SHA-256 hash.

```bash
# Bundle the init script into the official gradle-8.14.3 distribution
cp company-mirror.init.gradle.kts gradle-8.14.3/init.d/company-mirror.init.gradle.kts
zip -rq gradle-8.14.3-company-bin.zip gradle-8.14.3
shasum -a 256 gradle-8.14.3-company-bin.zip
# 95c66bbfdb505f3f7e18c043d72222be2972fe72a3af2536cc604868f0b84af5  gradle-8.14.3-company-bin.zip
```

Host the archive on your internal server and pin both the URL and checksum in `gradle/wrapper/gradle-wrapper.properties`.

```properties
# consumer-app/gradle/wrapper/gradle-wrapper.properties
distributionBase=GRADLE_USER_HOME
distributionPath=wrapper/dists
distributionUrl=http\://127.0.0.1:18081/distributions/gradle-8.14.3-company-bin.zip
distributionSha256Sum=95c66bbfdb505f3f7e18c043d72222be2972fe72a3af2536cc604868f0b84af5
networkTimeout=10000
validateDistributionUrl=true
zipStoreBase=GRADLE_USER_HOME
zipStorePath=wrapper/dists
```

Never embed `https://user:pass@host/...` inside `distributionUrl`—that leaks credentials into Git history. Keep both Wrapper and repository credentials in `~/.gradle/gradle.properties` (or inject them via CI secrets and `GRADLE_OPTS`).

```properties
# ~/.gradle/gradle.properties (do not commit to Git)
systemProp.gradle.wrapperUser=ci-mirror
systemProp.gradle.wrapperPassword=<MASKED_PASSWORD>

internalRepoUser=ci-mirror
internalRepoPassword=<MASKED_PASSWORD>
```

## Verifying authentication flows and checksum enforcement

I tested four scenarios against the local HTTP Basic Auth mock mirror (`127.0.0.1:18081`) using fresh `GRADLE_USER_HOME` directories.

### 1. Missing credentials fail fast with HTTP 401

Running Gradle with `--init-script` and no credentials replaces both `pluginManagement` and `project(:)` repositories with `127.0.0.1:18081` and fails with `401 Unauthorized` (exit code `1`). Likewise, running `./gradlew` without `systemProp.gradle.wrapperUser` fails immediately on the custom zip download with an `HttpURLConnection` `401` error.

```text
[company-mirror] Replaced pluginManagement repositories [Gradle Central Plugin Repository, MavenRepo] -> [http://127.0.0.1:18081/repository/maven-public/]
[company-mirror] Replaced project(:) repositories [MavenRepo] -> [http://127.0.0.1:18081/repository/maven-public/]
> Could not GET 'http://127.0.0.1:18081/repository/maven-public/com/company/internal/corp-utils/1.0.0/corp-utils-1.0.0.pom'. Received status code 401 from server: Unauthorized
```

### 2. Automatic `init.d/` execution and preemptive vs. challenge auth

With credentials placed in `~/.gradle/gradle.properties`, running `./gradlew clean run --info --no-daemon` **without** `--init-script` downloads the custom zip, verifies its checksum, auto-loads `init.d/company-mirror.init.gradle.kts`, resolves `corp-utils:1.0.0`, and succeeds (exit code `0`).

```text
Downloading http://127.0.0.1:18081/distributions/gradle-8.14.3-company-bin.zip
[company-mirror] Replaced pluginManagement repositories [Gradle Central Plugin Repository, MavenRepo] -> [http://127.0.0.1:18081/repository/maven-public/]
[company-mirror] Replaced project(:) repositories [MavenRepo] -> [http://127.0.0.1:18081/repository/maven-public/]
> Task :compileJava
Downloading http://127.0.0.1:18081/repository/maven-public/com/company/internal/corp-utils/1.0.0/corp-utils-1.0.0.pom ...
Downloading http://127.0.0.1:18081/repository/maven-public/com/company/internal/corp-utils/1.0.0/corp-utils-1.0.0.module ...
Downloading http://127.0.0.1:18081/repository/maven-public/com/company/internal/corp-utils/1.0.0/corp-utils-1.0.0.jar ...
> Task :run
[CORP-MIRROR-OK] Resolved com.company.internal:corp-utils:1.0.0 for consumer-app
BUILD SUCCESSFUL in 11s
```

The mock server access log reveals an operational difference between the Wrapper and Gradle's dependency resolver:

```text
2026-12-06T16:02:24Z 127.0.0.1 GET /distributions/gradle-8.14.3-company-bin.zip auth=basic:ok status=200
2026-12-06T16:02:35Z 127.0.0.1 GET /repository/maven-public/com/company/internal/corp-utils/1.0.0/corp-utils-1.0.0.pom auth=missing status=401
2026-12-06T16:02:35Z 127.0.0.1 GET /repository/maven-public/com/company/internal/corp-utils/1.0.0/corp-utils-1.0.0.pom auth=basic:ok status=200
2026-12-06T16:02:35Z 127.0.0.1 GET /repository/maven-public/com/company/internal/corp-utils/1.0.0/corp-utils-1.0.0.module auth=basic:ok status=200
2026-12-06T16:02:35Z 127.0.0.1 GET /repository/maven-public/com/company/internal/corp-utils/1.0.0/corp-utils-1.0.0.jar auth=basic:ok status=200
```

Gradle Wrapper (`HttpURLConnection`) sends `Authorization: Basic` preemptively on its first request and gets `200 OK` right away. Gradle's dependency resolver (Apache HttpClient) sends an unauthenticated first request, waits for a `401 WWW-Authenticate: Basic` challenge, and then authenticates on the second request (`401` -> `200 OK`). If your corporate WAF or intrusion-prevention rule blocks clients after repeated `401` responses, account for this expected challenge-response handshake.

### 3. Blocking tampered distributions with `distributionSha256Sum`

Changing `distributionSha256Sum` to `0000...` and running `./gradlew --version` aborts execution immediately after download (exit code `1`):

```text
Downloading http://127.0.0.1:18081/distributions/gradle-8.14.3-company-bin.zip
WARNING Using HTTP Basic Authentication over an insecure connection to download the Gradle distribution. Please consider using HTTPS.
Exception in thread "main" java.lang.RuntimeException: Verification of Gradle distribution failed!
Expected checksum: '0000000000000000000000000000000000000000000000000000000000000000'
Actual checksum:   '95c66bbfdb505f3f7e18c043d72222be2972fe72a3af2536cc604868f0b84af5'
```

## Production caveats for HTTPS, corporate proxies, and Nexus

Because the test above ran against a local HTTP mock server, moving this setup into production requires four additional controls.

> **Warning**: As the Wrapper output warns (`WARNING Using HTTP Basic Authentication over an insecure connection`), never send Basic Auth over plaintext HTTP in production. Remove `isAllowInsecureProtocol` and enforce HTTPS for both the distribution server and the artifact mirror.
{: .prompt-warning }

1. **Internal CA certificates (TLS TrustStore)**: Connecting to a Nexus or Artifactory instance signed by a private corporate CA fails with `PKIX path building failed`. Import the root CA into the JDK `cacerts` via `keytool -importcert`, or configure `systemProp.javax.net.ssl.trustStore` and `systemProp.javax.net.ssl.trustStorePassword` in `gradle.properties` or `GRADLE_OPTS`. Keep the trustStore outside the custom distribution zip so certificate rotation doesn't force a Gradle repackage.
2. **Corporate HTTP/HTTPS proxies and `nonProxyHosts`**: Configure both `http` and `https` proxy properties in `~/.gradle/gradle.properties`, and exclude internal mirror hostnames with pipe-delimited (`|`) `nonProxyHosts`. If your proxy requires Basic Auth over HTTPS tunneling and the JDK blocks it by default, you may also need `GRADLE_OPTS="-Djdk.http.auth.tunneling.disabledSchemes="`.

```properties
# ~/.gradle/gradle.properties (corporate proxy example)
systemProp.http.proxyHost=proxy.corp.internal
systemProp.http.proxyPort=3128
systemProp.https.proxyHost=proxy.corp.internal
systemProp.https.proxyPort=3128
systemProp.http.nonProxyHosts=localhost|127.0.0.1|*.corp.internal
systemProp.https.nonProxyHosts=localhost|127.0.0.1|*.corp.internal
```

3. **Include the Gradle Plugin Portal in your group repository**: When replacing both `gradlePluginPortal()` and `mavenCentral()` with one group URL (`/repository/maven-public/`), your Nexus or Artifactory group must include a proxy for `https://plugins.gradle.org/m2/` alongside Maven Central. Without it, plugin marker artifacts (`.gradle.plugin`) won't resolve.
4. **Multiple `settingsEvaluated` logs in composite builds**: Projects using `buildSrc` or `includeBuild` evaluate settings once per included build, so `[company-mirror]` log lines appear multiple times. That's expected and confirms that included builds also route through the mirror.

### Pre-rollout checklist

- [ ] Read `providers` inside `settingsEvaluated` and `afterProject`, never at the init script top level.
- [ ] Guard `gradle.afterProject` with `if (repositories.isNotEmpty())` to stay compatible with `FAIL_ON_PROJECT_REPOS`.
- [ ] Pin `distributionSha256Sum` in `gradle-wrapper.properties` and store credentials outside Git.
- [ ] Verify your Nexus/Artifactory group proxies both Maven Central and `https://plugins.gradle.org/m2/`.
- [ ] Remove `isAllowInsecureProtocol` and test over HTTPS with your corporate CA trustStore.

## References

{% linkpreview "https://docs.gradle.org/8.14.3/userguide/init_scripts.html" %}
{% linkpreview "https://docs.gradle.org/8.14.3/userguide/gradle_wrapper.html" %}
{% linkpreview "https://docs.gradle.org/8.14.3/userguide/organizing_gradle_projects.html#sec:custom_gradle_distribution" %}
