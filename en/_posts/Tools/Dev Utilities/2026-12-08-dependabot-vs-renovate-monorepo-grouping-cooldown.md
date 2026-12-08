---
title: "Dependabot and Renovate for monorepo grouping and cooldowns"
description: "Compare GitHub Dependabot and Mend Renovate on supply chain cooldowns, monorepo grouping, regex managers, and Gradle major update guards using local runs."
date: 2026-12-08 09:00:00 +0900
tags: [github, ci-cd, monorepo, security, automation]
alt_url: /posts/dependabot-vs-renovate-monorepo-grouping-cooldown/
mermaid: true
---

> Dependabot now ships with multi-directory globs, multi-ecosystem groups, and a default 3-day cooldown, so "monorepo means Renovate" is no longer automatic. Still, the two tools diverge sharply on non-standard version files, shared organization presets, and fine-grained Gradle plugin guards.

> Dependabot behavior below is backed by GitHub's official docs and local JSON Schema validation against SchemaStore `dependabot-2.0.json` (`ajv` + `js-yaml`, downloaded 2026-12-09). Server-only runtime behaviors—actual PR creation, security-update bypass, and non-SemVer ecosystem rejection—are noted as official-doc boundaries. Renovate results come from running **Renovate CLI `42.99.0`** on macOS ARM64 with Node.js `v22.23.3` using `renovate-config-validator --strict` and `renovate --platform=local --dry-run=lookup --repository-cache=reset` against public registries.
{: .prompt-info }

## What changed between Dependabot and Renovate

A few years ago, running Dependabot on a monorepo meant drowning in one-PR-per-package noise with no built-in way to delay freshly published packages. By late 2026, `.github/dependabot.yml` supports multi-path `directories` with globs (`/*`), per-ecosystem `groups`, and top-level `multi-ecosystem-groups`. More importantly, since the **2026-07-14 GitHub Changelog**, Dependabot applies a default 3-day `cooldown` to version updates across supported ecosystems.

Even with those upgrades, four practical questions decide which tool fits a team: how cooldowns interact with urgent security patches, how well each tool handles monorepos and non-standard files like `Makefile`, how reliably you can block risky Gradle major upgrades, and how much hosting overhead you want to own.

| Capability | GitHub Dependabot | Mend Renovate (`42.99.0`) |
| :--- | :--- | :--- |
| Platforms | GitHub only | GitHub, GitLab, Bitbucket, Gitea, Azure DevOps |
| Supply chain cooldown | Default 3 days (since 2026-07-14), configurable 0–90 days | `minimumReleaseAge` + `internalChecksFilter` + `minimumReleaseAgeBehaviour` |
| Security patch bypass | Security Updates bypass cooldown (per GitHub docs) | `vulnerabilityAlerts.minimumReleaseAge: null` by default (immediate PR) |
| Monorepo detection & grouping | Explicit `directories`, `groups`, `multi-ecosystem-groups` | Automatic workspace discovery + `packageRules` (`groupName`) |
| Non-standard version files | Not supported | `customManagers` (Regex, etc.) for `Makefile` and scripts |
| Shared org policies | Per-repository `.github/dependabot.yml` | Remote presets via `extends` |
| Automerge | None built in (requires GitHub Actions workflow) | Native `automerge` + `platformAutomerge: true` by default |
| Execution model | GitHub-managed (zero infrastructure) | Mend Hosted App, GitHub Action, GitLab `renovate-runner`, or self-hosted |

## Supply chain cooldowns and security patch bypass

When attackers hijack a maintainer account and publish a malicious release, registries usually pull the package within hours or a few days. A cooldown holds back routine version PRs during that early window.

### Dependabot `cooldown` and where schema validation stops

Dependabot lets you set `default-days` plus `semver-major-days`, `semver-minor-days`, and `semver-patch-days` from `0` (disabled) to `90`. You can scope rules with `include` and `exclude` (up to 150 entries each), and `exclude` always wins on overlap. Per GitHub's documentation, Security Updates bypass cooldown so CVE fixes open immediately.

Validating a monorepo `.github/dependabot.yml` and four edge cases against SchemaStore's `dependabot-2.0.json` highlights an important gap:

```text
=== dependabot-valid.yml ===
PASS: dependabot-valid.yml
EXIT=0
=== dependabot-zero-cooldown.yml ===
PASS: dependabot-zero-cooldown.yml
EXIT=0
=== dependabot-invalid-cooldown.yml ===
FAIL: dependabot-invalid-cooldown.yml
  - /updates/0/cooldown additionalProperties: must NOT have additional properties ({"additionalProperty":"days"})
  - /updates/0/cooldown/default-days maximum: must be <= 90 ({"comparison":"<=","limit":90})
EXIT=1
=== dependabot-invalid-dirs.yml ===
FAIL: dependabot-invalid-dirs.yml
  - /updates/0 oneOf: must match exactly one schema in oneOf ({"passingSchemas":[0,1]})
EXIT=1
=== dependabot-nonsemver-actions.yml ===
PASS: dependabot-nonsemver-actions.yml
EXIT=0
```

Schema validation catches `default-days: 91`, unknown keys like `days`, and combining `directory` with `directories`. However, putting `semver-major-days: 14` under `github-actions` (`dependabot-nonsemver-actions.yml`) still exited with `0`. GitHub's docs forbid `semver-*-days` on non-SemVer ecosystems (`github-actions`, `docker`, `terraform`), which means that check happens only on GitHub's servers at runtime—not in SchemaStore.

### Renovate `minimumReleaseAge` fallback and timestamp rules

Renovate controls cooldowns with `minimumReleaseAge` (for example, `"7 days"`). Inspecting Renovate `42.99.0`'s built-in option defaults confirms three helpful settings out of the box: `internalChecksFilter` already defaults to `"strict"`, `minimumReleaseAgeBehaviour` defaults to `"timestamp-required"`, and `vulnerabilityAlerts` defaults to `minimumReleaseAge: null`, `prCreation: "immediate"`, and `commitMessageSuffix: "[SECURITY]"`. Security fixes bypass the global cooldown automatically. I still declare `"internalChecksFilter": "strict"` explicitly in `renovate.json` so a shared preset can't silently relax it.

Running local dry-runs on 2026-12-08 against public npm package `axios` (`1.22.0` was 5 days old; `1.21.1` was 28 days old) and Docker Hub's `eclipse-temurin` (which returns no `releaseTimestamp`) shows three distinct behaviors:

1. **Automatic fallback**: Starting from `axios` `1.7.0`, an unrestricted run proposes `1.22.0`. With `minimumReleaseAge: "7 days"`, Renovate falls back to **`1.21.1`**, the latest release past the 7-day gate.
2. **Suppressing sole candidates**: Starting from `axios` `1.21.1`, where `1.22.0` is the only newer version, `internalChecksFilter: "strict"` attaches `"pendingChecks": true` to hold back PR creation. Switching to `"none"` strips that flag.
3. **Missing timestamps**: Because Docker Hub doesn't expose a `releaseTimestamp` for `eclipse-temurin`, the default `timestamp-required` marks it `"pendingChecks": true`. Switching to `timestamp-optional` lets the update proceed.

```json
// minimumReleaseAge: "7 days", internalChecksFilter: "strict", minimumReleaseAgeBehaviour: "timestamp-required"
{
  "depName": "axios",
  "newValue": "1.22.0",
  "releaseTimestamp": "2026-12-02T19:09:08.591Z",
  "newVersionAgeInDays": 5,
  "pendingChecks": true
}
{
  "depName": "eclipse-temurin",
  "newValue": "21.0.13_9-jre-alpine",
  "pendingChecks": true
}
```

```mermaid
flowchart TD
    A["New version candidate found"] --> B{"Vulnerability alert?"}
    B -->|"Yes"| C["Bypass cooldown and open PR"]
    B -->|"No"| D{"Passes age and timestamp?"}
    D -->|"Under 7 days or no timestamp"| E["Hold with pendingChecks"]
    D -->|"Past 7 days or fallback"| F["Eligible for PR creation"]
```

> Bot-level cooldowns only govern automated PRs. To block a developer from pulling a brand-new malicious package during local `npm install`, pair them with package manager controls such as `npm`'s `min-release-age`, `pnpm`'s `minimumReleaseAge`, and `ignore-scripts`.
{: .prompt-tip }

## Monorepo grouping and non-standard version files

To compare both tools on identical ground, I tested a small monorepo containing `frontend/package.json`, `backend/gradle/libs.versions.toml`, a `Dockerfile`, and a `Makefile`.

### Dependabot `.github/dependabot.yml`

Dependabot requires listing each ecosystem and path. You can group multiple paths under `directories` and combine `docker` and `github-actions` into one weekly PR with `multi-ecosystem-groups`.

```yaml
# .github/dependabot.yml
version: 2

multi-ecosystem-groups:
  weekly-platform:
    schedule:
      interval: "weekly"
      day: "monday"
      time: "09:00"
      timezone: "Asia/Seoul"
    labels:
      - "dependencies"
      - "weekly-batch"

updates:
  - package-ecosystem: "npm"
    directories:
      - "/frontend"
      - "/packages/*"
    schedule:
      interval: "weekly"
      day: "monday"
      time: "09:00"
      timezone: "Asia/Seoul"
    cooldown:
      default-days: 7
      semver-major-days: 14
      semver-minor-days: 7
      semver-patch-days: 3
      exclude:
        - "@my-org/*"
    groups:
      npm-minor-patch:
        applies-to: "version-updates"
        update-types:
          - "minor"
          - "patch"
    open-pull-requests-limit: 5

  - package-ecosystem: "gradle"
    directory: "/backend"
    schedule:
      interval: "weekly"
      day: "monday"
      time: "09:00"
      timezone: "Asia/Seoul"
    cooldown:
      default-days: 7
      semver-major-days: 14
    groups:
      spring-ecosystem:
        applies-to: "version-updates"
        patterns:
          - "org.springframework*"
    ignore:
      - dependency-name: "org.cyclonedx.bom"
        update-types:
          - "version-update:semver-major"
    open-pull-requests-limit: 5

  - package-ecosystem: "docker"
    directory: "/"
    multi-ecosystem-group: "weekly-platform"
    cooldown:
      default-days: 7

  - package-ecosystem: "github-actions"
    directory: "/"
    multi-ecosystem-group: "weekly-platform"
    cooldown:
      default-days: 7
```

### Renovate `renovate.json` and a `Makefile` regex manager

Renovate scans the repository without manual directory lists. You can share policies across dozens of repositories via `extends` (such as `"github>org/repo:preset"`), and `config:recommended` enables `dependencyDashboard` so pending updates stay visible in a single issue.

```json
// renovate.json
{
  "$schema": "https://docs.renovatebot.com/renovate-schema.json",
  "extends": [
    "config:recommended"
  ],
  "minimumReleaseAge": "7 days",
  "minimumReleaseAgeBehaviour": "timestamp-optional",
  "internalChecksFilter": "strict",
  "packageRules": [
    {
      "matchManagers": ["npm"],
      "matchUpdateTypes": ["minor", "patch"],
      "groupName": "npm non-major"
    },
    {
      "matchManagers": ["gradle"],
      "matchPackageNames": ["/^org\\.springframework/"],
      "groupName": "spring ecosystem"
    }
  ],
  "customManagers": [
    {
      "customType": "regex",
      "managerFilePatterns": ["/(^|/)Makefile$/"],
      "matchStrings": [
        "TRIVY_VERSION\\s*:=\\s*(?<currentValue>[\\d.]+)"
      ],
      "depNameTemplate": "aquasec/trivy",
      "datasourceTemplate": "docker"
    }
  ]
}
```

Before pushing `renovate.json`, run `renovate-config-validator --strict`. In my test, legacy keys (`config:base`, `stabilityDays`, and `regexManagers` with `fileMatch`) failed with `EXIT=1` and printed an auto-migrated `newConfig` using `config:recommended`, `minimumReleaseAge`, and `customManagers` with `managerFilePatterns`.

```bash
npx --yes --package renovate -- renovate-config-validator --strict renovate.json
```

```text
INFO: Validating renovate.json as global config
INFO: Config validated successfully
```

Next, I ran a local lookup dry-run against the monorepo, including a `Makefile` declaring `TRIVY_VERSION := 0.58.0`. One local gotcha: `--platform=local` only reads `renovate.json` if the file is committed to Git; an uncommitted file is skipped.

```bash
LOG_LEVEL=debug LOG_FORMAT=json npx --yes renovate \
  --platform=local --dry-run=lookup --repository-cache=reset
```

```text
- dockerfile (Dockerfile):
    eclipse-temurin 21.0.5_11-jre-alpine -> 21.0.13_9-jre-alpine (patch), 25.0.5_8-jre-alpine (major)
- gradle (backend/gradle/libs.versions.toml):
    spring-boot-starter-web (currentValue: null) -> updates: []
    jackson-databind        (currentValue: null) -> updates: []
    org.springframework.boot 3.5.0 -> 3.5.16 (branch: renovate/spring-ecosystem), 4.2.0 (branch: renovate/major-spring-ecosystem)
    org.cyclonedx.bom        2.4.1 -> 3.6.1  (branch: renovate/major-cyclonedx.bom)
- npm (frontend/package.json):
    axios       1.7.0  -> 1.21.1  (branch: renovate/npm-non-major)
    lodash      4.17.20 -> 4.18.1 (branch: renovate/npm-non-major)
    @types/node 22.10.0 -> 22.20.7 (branch: renovate/npm-non-major), 26.6.11 (branch: renovate/node-26.x)
- regex (Makefile):
    aquasec/trivy 0.58.0 -> 0.77.0 (datasource: docker, branch: renovate/aquasec-trivy-0.x)
```

Renovate picked up all four managers without a single path entry. It batched the three non-major npm updates into `renovate/npm-non-major`, split `@types/node` major (`26.6.11`) onto `renovate/node-26.x`, and resolved `aquasec/trivy` from `0.58.0` to `0.77.0` straight out of `Makefile`—something Dependabot can't touch.

## Guarding Gradle major upgrades in Spring Boot

The hardest dependency bugs happen when a major upgrade passes CI while silently dropping behavior. As I showed in [my earlier breakdown of Spring Boot's Gradle plugin wiring](/en/posts/spring-boot-gradle-plugin-aot-buildinfo-sbom/), bumping `org.cyclonedx.bom` from 2.x to 3.x on Spring Boot 3.5.x succeeds with zero build warnings while omitting the SBOM from `bootJar`.

In `backend/gradle/libs.versions.toml`, BOM-managed libraries without explicit versions (`spring-boot-starter-web` and `jackson-databind`) show up as `currentValue: null` with `updates: []`, so they follow the Spring Boot BOM automatically.

The `[plugins]` block is where you can get burned. Without a guard, Renovate proposes `org.cyclonedx.bom` `2.4.1` → `3.6.1`. When I first tried blocking it with `matchPackageNames: ["org.cyclonedx.bom"]`, **the rule silently missed and `3.6.1` remained in the update list**:

```json
// matchPackageNames: ["org.cyclonedx.bom"] -> silently fails to match
{
  "depName": "org.cyclonedx.bom",
  "packageName": "org.cyclonedx.bom:org.cyclonedx.bom.gradle.plugin",
  "currentValue": "2.4.1",
  "updates": [
    { "newValue": "3.6.1", "updateType": "major", "branchName": "renovate/major-cyclonedx.bom" }
  ]
}
```

Renovate's Gradle manager sets `depName` to `"org.cyclonedx.bom"`, but matches `matchPackageNames` against the Gradle Plugin Portal marker artifact: **`org.cyclonedx.bom:org.cyclonedx.bom.gradle.plugin`**. Switching `matchPackageNames` to that marker coordinate with `"allowedVersions": "<3.0.0"` cleared the candidate completely:

```json
// matchPackageNames: ["org.cyclonedx.bom:org.cyclonedx.bom.gradle.plugin"] + allowedVersions: "<3.0.0"
{
  "depName": "org.cyclonedx.bom",
  "packageName": "org.cyclonedx.bom:org.cyclonedx.bom.gradle.plugin",
  "currentValue": "2.4.1",
  "updates": []
}
```

In `.github/dependabot.yml`, the equivalent guard uses an `ignore` entry with `dependency-name: "org.cyclonedx.bom"` and `update-types: ["version-update:semver-major"]`. Because each tool resolves plugin identifiers differently, always verify a major-version block with a dry-run or first run rather than assuming the rule matched.

## Automerge and self-hosting operational costs

Renovate wins on raw capability, but that flexibility comes with real operational overhead.

- **Automerge**: In Renovate `42.99.0`, `platformAutomerge` defaults to `true`. Setting `automerge: true` delegates merging to GitHub or GitLab branch protection and merge queues. Dependabot has no native automerge; you have to maintain a GitHub Actions workflow using `dependabot/fetch-metadata`.
- **Infrastructure and `GITHUB_COM_TOKEN`**: Dependabot requires zero runners or token rotation on GitHub, and connects to private registries via `registries` plus GitHub Secrets. Running Renovate via GitHub Action, GitLab `renovate-runner`, or self-hosted CE/EE means owning the schedule, cache, and runner isolation (important because package manager updates can invoke install scripts).
- **Token requirement for GitHub datasources**: When I ran the `Makefile` regex manager with `datasourceTemplate: "github-releases"` and no `GITHUB_COM_TOKEN`, Renovate skipped the lookup with the warning below. Even on self-hosted GitLab, you practically need a read-only `GITHUB_COM_TOKEN` for release notes and GitHub-hosted datasources.

```json
{"level":40,"msg":"GitHub token is required for some dependencies"}
```

> Warning: Never run Dependabot and Renovate on the same ecosystem in the same repository. They will overwrite each other's lockfiles and trigger competing PR rebase loops. Disable Dependabot version updates first before enabling Renovate.
{: .prompt-warning }

## Choosing between them and rollout checklist

Don't migrate to Renovate just because its feature matrix is longer. **Stay on Dependabot** if your team lives exclusively on GitHub, relies only on standard supported ecosystems (npm, Gradle, Docker, GitHub Actions), manages a small number of repositories where copying `.github/dependabot.yml` isn't painful, and doesn't want to maintain runners or token rotation. Dependabot's default 3-day cooldown and grouping cover that baseline cleanly.

Move to Renovate when two or more of the following apply:

| Decision factor | Stay on Dependabot | Move to Renovate |
| :--- | :--- | :--- |
| Git platform | GitHub only | GitLab, Bitbucket, Gitea, or mixed self-hosted |
| Scale & presets | Few repos, static paths | Dozens of repos (`extends` presets) or dynamic monorepos |
| Non-standard files | None | Versions inside `Makefile`, custom `Dockerfile`, or CI scripts |
| Cooldown & automerge | 3–90 day defaults, manual merge | Missing-timestamp control (`timestamp-optional`), native `platformAutomerge` |

Before rolling out either configuration, run through four checks:

1. **Verify cooldown edge cases**: Keep `semver-*-days` off non-SemVer ecosystems (`docker`, `github-actions`) in Dependabot, and decide whether Docker images without timestamps need `timestamp-optional` in Renovate.
2. **Test major-version guards**: For Gradle plugins, confirm with `renovate --platform=local --dry-run=lookup` that the marker artifact coordinate actually yields `updates: []`.
3. **Gate configs in CI**: Run `renovate-config-validator --strict` or SchemaStore YAML validation on pull requests so typos and deprecated keys fail before merge.
4. **Prevent bot collisions**: Turn off Dependabot version updates before onboarding Renovate, and provision a read-only `GITHUB_COM_TOKEN` on isolated runners if self-hosting.

## References

{% linkpreview "https://docs.github.com/en/code-security/dependabot/working-with-dependabot/dependabot-options-reference" %}

{% linkpreview "https://docs.renovatebot.com/configuration-options/" %}

{% linkpreview "https://docs.renovatebot.com/modules/manager/regex/" %}
