---
title: "Writing GitHub READMEs with badges, alerts, and Mermaid"
description: "Use Shields.io badges, GitHub Markdown alerts, and small Mermaid diagrams to make project status, setup requirements, and architecture easy to find."
date: 2024-12-16 12:00:00 +0900
tags: [github, documentation, dx]
alt_url: /posts/github-readme-badges-alerts-mermaid/
mermaid: true
---

> A README has to answer different questions quickly. I put status in a few badges, call attention to setup hazards with GitHub alerts, and keep a small architecture diagram alongside the code.

> The examples use GitHub Flavored Markdown and the Shields.io v1 static badge endpoint as of December 2024.
{: .prompt-info }

## Decide what belongs in the README

When a developer opens a repository for the first time, they usually look for three answers right away: **which runtime and framework the project expects**, **what setup pitfalls could break their local environment**, and **how requests flow across the main components**. A dense wall of prose buries those answers, while static PNG architecture screenshots quickly go stale because nobody wants to reopen a diagram tool just to rename one service.

A readable, maintainable README balances three lightweight building blocks:

1. **Badges for at-a-glance status**: Surface the runtime version, license, and live CI build or quality gate right at the top.
2. **Markdown alerts for operational hazards**: Visually separate missing environment variables, local-only flags, and destructive scripts from normal setup prose.
3. **Mermaid diagrams for living architecture**: Keep component flows as plain text inside the repository so pull requests update code and diagrams together.

Knowing **when not to use them** matters just as much. Packing fifteen decorative badges at the top buries a failing CI badge in visual noise, and placing an alert box in every section numbs readers to genuine `[!CAUTION]` warnings. Also consider where your README renders: if the same file is published directly to npm, PyPI, or Maven Central, GitHub-specific alert markers and complex Mermaid blocks may not render there. Keep sentences self-explanatory as plain blockquotes and move sprawling multi-service diagrams into dedicated docs.

## Add static and dynamic badges

### Static badge syntax and escaping rules

Shields.io static badges follow the path format `https://img.shields.io/badge/<LABEL>-<MESSAGE>-<COLOR>`. Query parameters control visual presentation: `style` (`flat`, `flat-square`, `for-the-badge`), `logo` (any Simple Icons slug), and `logoColor` for readable contrast.

```markdown
![Java 21](https://img.shields.io/badge/Java-21-ED8B00?style=flat&logo=openjdk&logoColor=white)
![Spring Boot 3.4](https://img.shields.io/badge/Spring_Boot-3.4-6DB33F?style=for-the-badge&logo=springboot&logoColor=white)
![License MIT](https://img.shields.io/badge/License-MIT-blue?style=flat-square)
```

In the path-based format, a single hyphen (`-`) separates fields and a single underscore (`_`) renders as a space. To display literal hyphens or underscores, double them (`--` and `__`). When a label or version string contains multiple punctuation characters, the `/static/v1` query endpoint is cleaner and less error-prone.

```markdown
<!-- Escape hyphens (--) and underscores (__) -->
![Build Status](https://img.shields.io/badge/build--status-passing-brightgreen)
![Spring Boot RC](https://img.shields.io/badge/Spring__Boot-3.4--RC1-6DB33F)

<!-- Use the query format for punctuation-heavy labels -->
![Spring Boot RC](https://img.shields.io/static/v1?label=Spring+Boot&message=3.4-RC1&color=6DB33F)
```

### Choosing between static and dynamic badges

Static badges work well for values that change only when you edit the repository anyway, such as the Java version or MIT license. For metrics that change continuously—CI status, SonarCloud quality gates, or Docker image tags—connect a dynamic badge so the README never drifts from reality.

| Type | Source / Path | Update trigger | Best suited for | Detail to check |
| :--- | :--- | :--- | :--- | :--- |
| **Static badge** | Shields.io `/badge/` | Manual edit | Tech stack, license | Update manually on version bumps |
| **GitHub Actions** | Repo `/workflows/<FILE>/badge.svg` | Every workflow run | CI build and test status | Pin branch with `?branch=main` |
| **SonarCloud** | `/api/project_badges/measure` | After each scan | Quality gate status | Specify both `project` and `metric` |
| **Docker Hub** | Shields.io `/docker/v/` | Cached registry API | Latest tag and image size | Cache can lag a few minutes |

```markdown
<!-- GitHub Actions workflow badge -->
[![CI](https://github.com/OWNER/REPO/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/OWNER/REPO/actions/workflows/ci.yml)

<!-- SonarCloud quality gate badge -->
[![Quality Gate](https://sonarcloud.io/api/project_badges/measure?project=PROJECT_KEY&metric=alert_status)](https://sonarcloud.io/summary/new_code?id=PROJECT_KEY)

<!-- Docker Hub version and image size badges -->
![Docker Version](https://img.shields.io/docker/v/USER/REPO?sort=semver)
![Docker Size](https://img.shields.io/docker/image-size/USER/REPO/latest)
```

> External Shields.io servers cannot authenticate against private repositories, so dynamic Shields.io badges break on private repos. Use GitHub Actions' native `badge.svg` URL for private CI status so authenticated collaborators see the live result.
{: .prompt-warning }

Always wrap CI and quality-gate badge images in a Markdown link pointing to the workflow run list or dashboard. The badge tells you at a glance whether something is red, and one click takes you straight to the failing logs. Check the `?branch=` query during review so a release-branch badge and a `main`-branch badge don't get mixed up. Also keep in mind that GitHub proxies external badge images through its Camo image cache, so a newly updated Docker tag or Shields.io color tweak can take a few minutes to refresh on the repository homepage.

## Reserve Markdown alerts for information that needs it

GitHub Flavored Markdown supports five official alert callouts that highlight prerequisites and operational risks without raw HTML. Choose the marker based on what action the reader needs to take.

| Marker | Tone | When to use | README example |
| :--- | :--- | :--- | :--- |
| `[!NOTE]` | Reference | Helpful background context | Supported OS or runtime flags |
| `[!TIP]` | Advice | Optional productivity shortcut | Docker Compose one-liner |
| `[!IMPORTANT]` | Prerequisite | Required step before running | Mandatory JDK version or `.env` file |
| `[!WARNING]` | Warning | Preventable misconfiguration | Deprecated flag or local-only profile |
| `[!CAUTION]` | Danger | Data loss or security hazard | DB reset script or secret handling |

```markdown
> [!NOTE]
> Tested with Java 21 and virtual threads enabled.

> [!TIP]
> Start PostgreSQL and Redis together with `docker compose up -d`.

> [!IMPORTANT]
> Copy `.env.example` to `.env` and fill in the required values before starting.

> [!WARNING]
> Use `ddl-auto=create` only in the local profile.

> [!CAUTION]
> Running `scripts/reset-db.sh` deletes all existing volume data.
```

Keep two constraints in mind when writing alerts. First, **alerts cannot be nested**—putting one alert inside another breaks parsing and falls back to plain blockquotes. Second, because this syntax is a GitHub extension, package registries and standard Markdown viewers display `[!NOTE]` as literal text. Write each sentence so it still reads clearly even without the colored border.

## Keep architecture diagrams in the diff

Maintaining architecture diagrams as exported PNG files forces developers to track down the original diagram source for every minor change and makes binary diffs opaque in pull requests. GitHub renders fenced `mermaid` code blocks natively inside a sandboxed iframe, automatically adapts them to light and dark mode, and lets reviewers inspect every added node or changed edge directly in `git diff`.

Keep diagrams vertical (`flowchart TD`) with four to six core nodes so labels stay legible on narrow screens and mobile browsers.

```mermaid
flowchart TD
    Client["Client (Web / Mobile)"] --> Gateway["API Gateway (/api/v1)"]
    Gateway -->|"Validate JWT"| App["Spring Boot App"]
    App --> Cache["Redis (Session / Cache)"]
    App --> DB["PostgreSQL (Primary DB)"]
```

The single most common syntax failure in Mermaid is **unquoted special characters**. Parentheses `()`, brackets `[]`, slashes `/`, colons `:`, and ampersands `&` have syntactic meaning in Mermaid, so always wrap labels containing them in double quotes—for example `Gateway["API Gateway (/api/v1)"]`. Keep edge labels concise (`"Validate JWT"`) so they don't stretch the layout horizontally. Avoid hardcoding custom `style` fill colors unless you test both light and dark GitHub themes, because fixed light backgrounds can turn text unreadable in dark mode. Because GitHub's bundled Mermaid runtime can lag behind the latest upstream release, always open the pull request's Preview tab instead of assuming your local IDE preview matches GitHub.

## Review the rendered README

In practice, three to five focused badges, one or two high-signal alerts, and a single vertical Mermaid diagram give most repositories all the structure they need. Treat recurring onboarding questions as a signal for what to promote into those blocks so the README evolves alongside the code.

### README authoring and PR review checklist

- [ ] Top badges are limited to 3–5 high-signal items (runtime, license, CI), and private repositories use GitHub's native `badge.svg` URL.
- [ ] Markdown alerts are never nested and still read clearly if rendered as plain blockquotes outside GitHub.
- [ ] Mermaid diagrams use vertical `flowchart TD` with 4–6 nodes and double-quote any label containing parentheses, slashes, or colons.
- [ ] Checked GitHub's PR Preview tab to confirm clickable badge links, alert rendering, and diagram legibility on narrow viewports.

{% linkpreview "https://shields.io/badges" %}

{% linkpreview "https://docs.github.com/en/get-started/writing-on-github/getting-started-with-writing-and-formatting-on-github/basic-writing-and-formatting-syntax" %}

{% linkpreview "https://docs.github.com/en/get-started/writing-on-github/working-with-advanced-formatting/creating-diagrams" %}
