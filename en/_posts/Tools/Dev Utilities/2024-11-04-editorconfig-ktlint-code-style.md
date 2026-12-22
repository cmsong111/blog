---
title: "Enforcing Kotlin code style with EditorConfig and ktlint"
description: "Align IntelliJ formatting with ktlint, run the Kotlin Gradle lint tasks, and gate GitHub pull requests without mixing formatting changes into features."
date: 2024-11-04 12:00:00 +0900
tags: [kotlin, gradle, ci-cd, dx]
alt_url: /posts/editorconfig-ktlint-code-style/
---

> I wanted code review time to go to behavior and design. Putting the Kotlin formatting rules in `.editorconfig` and enforcing them through ktlint made routine whitespace and import changes consistent across the team.

> The examples use Kotlin 1.9 or later, Gradle Kotlin DSL, IntelliJ IDEA, and the `org.jlleitschuh.gradle.ktlint` 12.1.x plugin with ktlint 1.x.
{: .prompt-info }

## Give the editor and build the same rules

Pull request reviews lose momentum quickly when reviewers spend time commenting on indentation, wildcard imports, or missing trailing newlines. A written style guide in a README helps, but it still relies on every contributor remembering to format files before pushing. Enforcing rules automatically in both the IDE and CI removes that friction.

I pair `.editorconfig` with `ktlint` so the editor and the build read from a single source of truth. `.editorconfig` tells IntelliJ IDEA how to format code while you type or run `Reformat Code`. `ktlint` verifies Kotlin conventions during Gradle builds and can rewrite fixable violations in bulk. Because `ktlint` reads `.editorconfig` directly, you don't need to keep two separate style configurations in sync.

| Tool | Role | When it runs | Enforcement | Scope |
| :--- | :--- | :--- | :--- | :--- |
| **`.editorconfig`** | Defines editor formatting rules | While editing or reformatting in IDE | Advisory only | Charset, line endings, indentation, imports |
| **`ktlint` (`ktlint-gradle`)** | Static style check and auto-formatting | Gradle tasks and CI builds | Strict (fails the build) | Full Kotlin coding conventions |

Knowing **when ktlint is not enough** also saves time. `ktlint` focuses strictly on syntax-level formatting and style conventions; it doesn't inspect cyclomatic complexity, unused functions, or bug-prone patterns. If your team needs semantic static analysis, pair it with `detekt`. Conversely, if you want zero configuration debates and strict Google-style formatting with no rule toggles, `ktfmt` (via Spotless) is a simpler fit.

## Configure EditorConfig at the repository root

IntelliJ IDEA picks up a root `.editorconfig` automatically without extra plugins and gives it precedence over personal IDE preferences. Always declare `root = true` at the top so an unrelated `.editorconfig` in a developer's parent directory can't bleed into the project.

The configuration below comes from a Spring Boot and Kotlin backend project.

```ini
# /.editorconfig
root = true

[*]
charset = utf-8
end_of_line = lf
indent_style = space
indent_size = 4
insert_final_newline = true

[*.{kt,kts}]
ij_kotlin_code_style_defaults = KOTLIN_OFFICIAL
ktlint_code_style = intellij_idea
ktlint_function_signature_body_expression_wrapping = multiline
ktlint_standard_function-expression-body = disabled

ktlint_standard_indent = disabled
ktlint_standard_string-template-indent = disabled

# Disable wildcard imports
ij_kotlin_name_count_to_use_star_import = 2147483647
ij_kotlin_name_count_to_use_star_import_for_members = 2147483647
ij_kotlin_packages_to_use_import_on_demand = unset
```

- **`charset`, `end_of_line`, and `insert_final_newline`**: Eliminates noisy cross-OS Git diffs caused by CRLF/LF mismatches or missing final newlines.
- **`ktlint_code_style = intellij_idea`**: The default `ktlint_official` style disagrees with IntelliJ's `Reformat Code` (`Cmd + Option + L` on macOS) on several multiline wrapping rules. Setting `intellij_idea` keeps IDE formatting aligned with `ktlintCheck`.
- **Blocking wildcard imports**: Setting `ij_kotlin_name_count_to_use_star_import` to `2147483647` and unsetting `ij_kotlin_packages_to_use_import_on_demand` prevents IntelliJ's Optimize Imports action from collapsing imports into `.*`, which satisfies `standard:no-wildcard-imports` and keeps PR diffs explicit.

> Watch out for rule conflicts between `.editorconfig` and `ktlint`. If `ktlint_code_style` stays at `ktlint_official`, if a nested submodule contains a second `.editorconfig`, or if IntelliJ still collapses star imports, running `Reformat Code` in the IDE will immediately break `ktlintCheck` in an endless loop. Always verify `root = true` and test both tools together.
{: .prompt-warning }

After updating any property, pick a file that contains multiple imports and multiline function signatures, run `Reformat Code` in IntelliJ, and immediately execute `./gradlew ktlintCheck`. Include both `.kt` and `.kts` in the `[*.{kt,kts}]` glob so `build.gradle.kts` follows the same rules as application code. If a single file still formats differently between the IDE and Gradle, check three things in order: whether `ktlint_code_style` is set to `intellij_idea`, whether a submodule contains an older `.editorconfig` overriding the root file, and whether the IntelliJ plugin and Gradle plugin are reading the same ktlint 1.x rule names.

## Use the Gradle check and format tasks

Applying `org.jlleitschuh.gradle.ktlint` in `build.gradle.kts` guarantees that every developer and CI runner executes the exact same ktlint version without installing a global CLI binary. Excluding generated code (`**/generated/**`) prevents build failures on QueryDSL Q-types, OpenAPI client stubs, or protobuf Kotlin classes that developers never edit by hand.

```kotlin
// /build.gradle.kts
plugins {
    kotlin("jvm") version "1.9.25"
    id("org.jlleitschuh.gradle.ktlint") version "12.1.1"
}

ktlint {
    verbose.set(true)
    outputToConsole.set(true)
    filter {
        exclude("**/generated/**")
    }
}
```

In a multi-module Gradle build, you can apply the plugin across modules via a shared convention plugin or `subprojects` block while keeping a single `.editorconfig` at the repository root. Setting `verbose.set(true)` and `outputToConsole.set(true)` ensures rule IDs print directly in local terminals and CI logs without hunting for XML or plain-text report files under `build/reports/ktlint/`.

Two Gradle tasks cover daily development: `ktlintCheck` inspects files without modifying them, while `ktlintFormat` automatically rewrites fixable violations.

```bash
# Check for style violations without editing files
./gradlew ktlintCheck

# Apply all automatic fixes
./gradlew ktlintFormat
```

The plugin wires `ktlintCheck` into Gradle's standard `check` lifecycle task, so `./gradlew check` and `./gradlew build` enforce code style alongside unit tests. Locally, I run `ktlintFormat` first to clean up whitespace and imports, then run `ktlintCheck` to catch anything that still needs a manual edit. Always review the formatted diff before committing—especially when rolling the plugin out to an older repository.

## Add a pull request check in GitHub Actions

To prevent unformatted commits from slipping into `main`, add `./gradlew ktlintCheck` as an early step in your CI workflow. Placing lint ahead of `./gradlew test` gives fast feedback (Fail-Fast) so CI doesn't waste minutes running tests on a branch that will fail a deterministic style check.

```yaml
# /.github/workflows/ci-cd.yaml
name: CI Pipeline

on:
  push:
    branches: ['**']
  pull_request:
    branches: [main]

jobs:
  test:
    name: Lint & Test
    runs-on: ubuntu-24.04

    steps:
      - uses: actions/checkout@v4

      - name: Set up JDK 21
        uses: actions/setup-java@v4
        with:
          java-version: '21'
          distribution: 'temurin'

      - name: Setup Gradle
        uses: gradle/actions/setup-gradle@v4

      - name: Check Lint
        run: ./gradlew ktlintCheck

      - name: Run Tests
        run: ./gradlew test
```

When a violation occurs, the CI log prints the exact file path, line and column number, and ktlint rule ID so contributors can fix it immediately.

```text
> Task :ktlintMainSourceSetCheck FAILED
/src/main/kotlin/org/project/domain/OrderService.kt:3:1: Wildcard import (standard:no-wildcard-imports)
/src/main/kotlin/org/project/domain/OrderService.kt:18:25: Missing spacing around "=" (standard:spacing-around-operators)
```

On a brand-new repository, enable the CI gate from the first pull request. On an existing codebase, run `ktlintCheck` once to gauge the blast radius before enforcing it. With `gradle/actions/setup-gradle@v4` caching the Gradle build cache across workflow runs, `ktlintCheck` only re-checks changed source sets on subsequent commits, keeping pull request feedback fast even in larger repositories. Treat CI as a read-only verifier rather than an auto-committing bot so every source change remains deliberate and visible in Git.

## Roll out formatting without burying feature diffs

- **Separate the initial formatting commit**: Mixing `ktlintFormat` changes into a feature PR makes code review painful and pollutes `git blame`. Land a dedicated format-only commit first and record its full SHA in `.git-blame-ignore-revs` at the repository root. GitHub honors `.git-blame-ignore-revs` automatically in its web blame view, and teammates can opt in locally with `git config blame.ignoreRevsFile .git-blame-ignore-revs` so original authorship stays intact.
- **Disable individual rules instead of `disabled_rules`**: ktlint 1.0 removed the legacy `disabled_rules` property. When the team agrees to relax a rule, disable only that rule using `ktlint_standard_<rule-id> = disabled` and add a short comment explaining why.
- **Weigh the trade-off of Git pre-commit hooks**: `./gradlew addKtlintCheckGitPreCommitHook` can block unformatted commits locally, but spinning up Gradle on every commit adds noticeable latency.

> Keep pre-commit hooks optional so they don't slow down local iteration, and rely on GitHub Actions `ktlintCheck` as the shared enforcement gate for the team.
{: .prompt-tip }

## Checklist and references

Before rolling out `.editorconfig` and `ktlint` across a Kotlin repository, verify these four items:

- [ ] Root `.editorconfig` declares `root = true`, sets `ktlint_code_style = intellij_idea` under `[*.{kt,kts}]`, and disables IntelliJ wildcard imports.
- [ ] Running IntelliJ `Reformat Code` followed immediately by `./gradlew ktlintCheck` produces zero rule conflicts.
- [ ] Any bulk `ktlintFormat` migration on an existing repository is isolated in its own commit and listed in `.git-blame-ignore-revs`.
- [ ] GitHub Actions runs `./gradlew ktlintCheck` before `./gradlew test` so style violations fail fast.

{% linkpreview "https://editorconfig.org/" %}

{% linkpreview "https://github.com/pinterest/ktlint" %}

{% linkpreview "https://github.com/JLLeitschuh/ktlint-gradle" %}
