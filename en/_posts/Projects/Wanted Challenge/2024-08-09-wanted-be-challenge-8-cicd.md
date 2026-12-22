---
title: "Publishing multi-architecture Spring Boot images from CI"
description: "Gate native amd64 and arm64 Buildpacks images on GitHub Actions tests, generate coverage, and publish one OCI index from both builds."
date: 2024-08-09 12:00:00 +0000
tags: [spring-boot, github-actions, docker, ci-cd]
alt_url: /posts/Wanted-be-challenge-8-CICD/
mermaid: true
image:
  path: /assets/images/2024-08-01/wanted-challenge-banner.jpg
  alt: "Wanted Backend Challenge banner for the multi-architecture CI/CD pipeline"
---

> I put tests, SonarCloud analysis, and container publishing into one GitHub Actions workflow. The test result gates both native Buildpacks builds, and deployment sees a new multi-architecture image only after the two builds finish.

> The workflow uses **Spring Boot 3.5, Kotlin 1.9, Temurin Java 21, and GitHub Actions runners ubuntu-24.04 and ubuntu-24.04-arm**.
{: .prompt-info }

## Gating the release on the test job

Splitting CI (tests) and CD (image build and push) into separate workflow files creates two common problems. First, pushing to `main` triggers both workflows at once, running the full test suite twice or wasting runner minutes. Second, without an explicit job gate, a failing commit can still push a broken image to the registry. To prevent both, I merged the entire pipeline into a single `.github/workflows/ci-cd.yaml` file and put every release job behind `needs: test`.

Every feature-branch push and pull request targeting `main` runs only the `test` job for fast feedback. Only a push to `main` whose `test` job passes proceeds to the native multi-architecture image builds and manifest publication.

```mermaid
flowchart TD
    A["Push or PR"] --> B["test (Lint, Test, SonarCloud)"]
    B -->|"Main passes"| C["build-image (amd64)"]
    B -->|"Main passes"| D["build-image (arm64)"]
    C --> E["Publish OCI index"]
    D --> E
```

Each workflow run joins a `concurrency` group keyed by workflow name and Git ref with `cancel-in-progress: true`, so rapid follow-up pushes cancel stale runs immediately instead of queuing runners. I also declared minimal `permissions`—read access for code and issues, plus write access only for check runs and pull request comments—rather than relying on broad default token scopes.

{% raw %}
```yaml
# .github/workflows/ci-cd.yaml (triggers and concurrency)
name: CI/CD Pipeline

on:
  push:
    branches:
      - '**'
  pull_request:
    branches:
      - main

concurrency:
  group: ${{ github.workflow }}-${{ github.ref }}
  cancel-in-progress: true

permissions:
  contents: read
  issues: read
  checks: write
  pull-requests: write
```
{% endraw %}

Fork pull requests run with read-only tokens and no access to repository secrets. Designing the `test` job so linting and integration tests still succeed when `SONAR_TOKEN` or registry credentials are absent keeps external contributions verifiable without leaking secrets.

## Running tests against Redis and reporting coverage

The `test` job launches `redis:8-alpine` as a GitHub Actions service container with an explicit `redis-cli ping` health check. Without health checks, Spring Boot integration tests can boot before Redis accepts connections and fail intermittently. Before running any build task, `gradle/actions/wrapper-validation@v6` verifies the committed `gradle-wrapper.jar` checksum against known official releases, and `gradle/actions/setup-gradle@v6` manages Gradle dependency and build-cache restoration across runs. The job validates Kotlin formatting with `ktlintCheck` first, runs `test jacocoTestReport` under the `test` profile to produce JUnit and JaCoCo XML reports, and exports `VERSION` and `SHORT_SHA` as job outputs so `publish-manifest` can tag the exact same revision without checking out the repository again.

{% raw %}
```yaml
# .github/workflows/ci-cd.yaml (test job)
jobs:
  test:
    name: Lint, Test & SonarCloud
    runs-on: ubuntu-24.04
    outputs:
      version: ${{ steps.project-version.outputs.version }}
      short_sha: ${{ steps.project-version.outputs.short_sha }}

    services:
      redis:
        image: redis:8-alpine
        ports:
          - 6379:6379
        options: >-
          --health-cmd "redis-cli ping"
          --health-interval 10s
          --health-timeout 5s
          --health-retries 5

    steps:
      - uses: actions/checkout@v7
        with:
          fetch-depth: 0

      - uses: gradle/actions/wrapper-validation@v6

      - name: Set up JDK 21
        uses: actions/setup-java@v6
        with:
          java-version: '21'
          distribution: 'temurin'

      - name: Setup Gradle
        uses: gradle/actions/setup-gradle@v6

      - name: Extract project version and short SHA
        id: project-version
        run: |
          VERSION=$(./gradlew properties -q | grep '^version:' | awk '{print $2}')
          echo "version=${VERSION}" >> "$GITHUB_OUTPUT"
          echo "short_sha=${GITHUB_SHA::7}" >> "$GITHUB_OUTPUT"

      - name: Check Lint
        run: ./gradlew ktlintCheck

      - name: Run Tests & JaCoCo Report
        run: ./gradlew -Dspring.profiles.active=test test jacocoTestReport

      - name: Publish Test Results
        uses: EnricoMi/publish-unit-test-result-action@v2
        if: ${{ always() }}
        with:
          files: build/test-results/**/*.xml

      - name: Report to SonarCloud
        run: |
          if [ -n "$SONAR_TOKEN" ]; then
            ./gradlew sonar
          else
            echo "SONAR_TOKEN is not set; skipping SonarCloud analysis."
          fi
        env:
          GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}
          SONAR_TOKEN: ${{ secrets.SONAR_TOKEN }}
```
{% endraw %}

The test report step sets `if: {% raw %}${{ always() }}{% endraw %}` so failed assertions still show up inline under GitHub Checks instead of disappearing behind a red job log. The SonarCloud step checks whether `SONAR_TOKEN` is populated before invoking `./gradlew sonar`, keeping fork PRs green when secrets are unavailable. On the Gradle side, `JacocoReport` emits XML alongside HTML, and the `sonar` block points SonarCloud directly at the Kotlin source trees, compiled bytecode directories, JUnit XML, and JaCoCo coverage report while excluding request/response DTOs and configuration classes from coverage noise.

```kotlin
// build.gradle.kts (JaCoCo and SonarCloud configuration)
tasks.withType<JacocoReport> {
    reports {
        xml.required.set(true)
        html.required.set(true)
    }
}

sonar {
    properties {
        property("sonar.projectKey", "cmsong111_Wanted-PreOnBoarding-Backend-Challenge")
        property("sonar.organization", "cmsong111")
        property("sonar.host.url", "https://sonarcloud.io")
        property("sonar.language", "kotlin")
        property("sonar.sources", "src/main/kotlin")
        property("sonar.tests", "src/test/kotlin")
        property("sonar.java.binaries", "build/classes/kotlin/main")
        property("sonar.java.test.binaries", "build/classes/kotlin/test")
        property("sonar.junit.reportPaths", "build/test-results/test")
        property("sonar.coverage.jacoco.xmlReportPaths", "build/reports/jacoco/test/jacocoTestReport.xml")
        property(
            "sonar.exclusions",
            "**/presentation/request/**, **/presentation/response/**, **/config/**",
        )
    }
}
```

## Building both architectures natively

Instead of maintaining a hand-written `Dockerfile`, I used Spring Boot's `bootBuildImage` task powered by Cloud Native Buildpacks (Paketo). The builder automatically supplies OS security patches, a JRE layer, and the Paketo JVM memory calculator tuned to container cgroup limits. Rebuilding against an updated builder refreshes those runtime layers without editing container scripts.

By default, Buildpacks pins the image creation timestamp to `1980-01-01` for reproducible builds. During operations, seeing a 1980 timestamp in registry dashboards makes it harder to tell when an image was actually built, so I configured `createdDate = "now"`. The trade-off is that two builds from identical source inputs now differ in image metadata, which is acceptable for this service.

```kotlin
// build.gradle.kts (BootBuildImage configuration)
import org.springframework.boot.gradle.tasks.bundling.BootBuildImage

tasks.withType<BootBuildImage>().configureEach {
    createdDate = "now"
}
```

For multi-architecture (`amd64` and `arm64`) delivery, I chose native GitHub Actions runners (`ubuntu-24.04` and `ubuntu-24.04-arm`) over QEMU emulation.

| Approach | Build execution | Trade-offs and operational cost |
| :--- | :--- | :--- |
| QEMU emulation | One `amd64` host emulates `arm64` instructions | Single job, but ARM64 JVM and Buildpacks steps run several times slower and risk timeouts |
| Native matrix + `imagetools create` | Each architecture builds natively in parallel | Requires a two-runner matrix plus a lightweight manifest-stitching job |

Each matrix job builds and pushes a fixed intermediate tag (`build-amd64` or `build-arm64`) rather than minting throwaway per-commit staging tags that clutter Docker Hub. Setting `fail-fast: false` on the matrix strategy ensures that if one architecture hits a runner or buildpack issue, the sibling architecture still finishes so I can tell immediately whether the failure is platform-specific or affects both builds. Once both architecture builds succeed, `publish-manifest` runs `docker buildx imagetools create` to combine them into a single OCI Image Index tagged with `latest`, `VERSION`, and `SHORT_SHA`.

{% raw %}
```yaml
# .github/workflows/ci-cd.yaml (multi-architecture build and index publishing)
  build-image:
    name: Build & Push Image (${{ matrix.arch }})
    needs: test
    if: github.event_name == 'push' && github.ref == 'refs/heads/main'
    runs-on: ${{ matrix.runner }}
    strategy:
      fail-fast: false
      matrix:
        include:
          - arch: amd64
            runner: ubuntu-24.04
          - arch: arm64
            runner: ubuntu-24.04-arm

    steps:
      - uses: actions/checkout@v7
        with:
          fetch-depth: 0

      - uses: gradle/actions/wrapper-validation@v6

      - name: Set up JDK 21
        uses: actions/setup-java@v6
        with:
          java-version: '21'
          distribution: 'temurin'

      - name: Setup Gradle
        uses: gradle/actions/setup-gradle@v6

      - name: Login to Docker Hub
        uses: docker/login-action@v4
        with:
          username: ${{ vars.DOCKERHUB_USERNAME }}
          password: ${{ secrets.DOCKERHUB_TOKEN }}

      - name: Build & Push Boot Image (${{ matrix.arch }})
        env:
          IMAGE_TAG: cmsong111/portfolio-server:build-${{ matrix.arch }}
        run: |
          ./gradlew bootBuildImage --imageName="$IMAGE_TAG"
          docker push "$IMAGE_TAG"

  publish-manifest:
    name: Publish Multi-Arch Manifest
    needs: [test, build-image]
    if: github.event_name == 'push' && github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04

    steps:
      - name: Login to Docker Hub
        uses: docker/login-action@v4
        with:
          username: ${{ vars.DOCKERHUB_USERNAME }}
          password: ${{ secrets.DOCKERHUB_TOKEN }}

      - name: Create & Push Multi-Arch Manifest
        env:
          VERSION: ${{ needs.test.outputs.version }}
          SHORT_SHA: ${{ needs.test.outputs.short_sha }}
        run: |
          docker buildx imagetools create \
            -t "cmsong111/portfolio-server:latest" \
            -t "cmsong111/portfolio-server:${VERSION}" \
            -t "cmsong111/portfolio-server:${SHORT_SHA}" \
            "cmsong111/portfolio-server:build-amd64" \
            "cmsong111/portfolio-server:build-arm64"
```
{% endraw %}

Fixed intermediate tags come with one important caveat: they are mutable. If two workflows push to `build-amd64` and `build-arm64` at the same time, `publish-manifest` could stitch an `amd64` image from commit A together with an `arm64` image from commit B. In this repository, the `concurrency` group serializes `main` runs to avoid overlap. On busy repositories with frequent merges, passing immutable image digests (`@sha256:...`) via job outputs gives a stronger guarantee.

## Diagnosing SonarCloud and credential failures

### Shallow clone history and Automatic Analysis conflicts

`actions/checkout` defaults to `fetch-depth: 1`, which truncates Git history so SonarCloud cannot compute blame annotations or New Code periods accurately. Setting `fetch-depth: 0` fetches full commit history so static analysis and quality gates work reliably.

Running `./gradlew sonar` while SonarCloud's built-in **Automatic Analysis** is still enabled also fails the build immediately:

```text
ERROR: You are running CI analysis while Automatic Analysis is enabled.
Please consider disabling one or the other.
```

> Automatic Analysis cannot ingest JaCoCo XML coverage reports generated during CI. To include test coverage in your quality gate, disable Automatic Analysis under SonarCloud's `Administration > Analysis Method` and switch to CI-based analysis.
{: .prompt-warning }

### Separating variables, secrets, and rollback tags

I split credentials between GitHub Actions Variables and Secrets based on sensitivity so non-secret identifiers stay visible in workflow configuration while tokens remain masked.

| Storage | Name | Purpose |
| :--- | :--- | :--- |
| GitHub Actions variable | `DOCKERHUB_USERNAME` | Docker Hub login account |
| GitHub Actions secret | `DOCKERHUB_TOKEN` | Registry access token |
| GitHub Actions secret | `SONAR_TOKEN` | SonarCloud analysis token |

The `publish-manifest` job reads `VERSION` and `SHORT_SHA` straight from `needs.test.outputs` instead of running Gradle a second time. Tagging every release with both the Gradle project version and the seven-character commit SHA lets you trace a running container back to the exact commit even when multiple commits land before a version bump.

Because `publish-manifest` updates `latest` only after both native builds finish, an auto-updater like Watchtower running on either x86_64 or ARM64 servers pulls the right platform digest atomically. Always keep the `VERSION` or `SHORT_SHA` tags handy so you can pin a known-good digest for a fast rollback if a release misbehaves.

## Checking the pipeline before deployment

Merging verification, static analysis, and native multi-architecture builds into one workflow eliminated duplicate test runs and kept registry tags clean. Before turning on automatic deployment against this pipeline, verify four items:

- [ ] Intentionally break a test and confirm that both `build-image` matrix jobs and `publish-manifest` are blocked.
- [ ] Open a fork PR without repository secrets and verify that `ktlintCheck` and integration tests still pass cleanly.
- [ ] Run `docker buildx imagetools inspect` on the published tag to confirm both `linux/amd64` and `linux/arm64` manifests point to the expected revision.
- [ ] Verify that your server can roll back to a `VERSION` or `SHORT_SHA` tag before configuring deployment tooling to track `latest`.

{% linkpreview "https://docs.spring.io/spring-boot/3.5/gradle-plugin/packaging-oci-image.html" %}
{% linkpreview "https://docs.docker.com/reference/cli/docker/buildx/imagetools/create/" %}
{% linkpreview "https://github.com/cmsong111/Wanted-PreOnBoarding-Backend-Challenge" %}
