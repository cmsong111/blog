---
title: "Generating and publishing Swing API docs with Dokka"
description: "Generate Kotlin and Java API docs with Dokka, add KDoc and module descriptions, and publish the output through GitHub Actions and Pages."
date: 2024-06-18 12:00:00 +0000
tags: [java, swing, refactoring, documentation]
alt_url: /posts/java-swing-refactoring-docs/
image:
  path: /assets/images/2024-06-15/java-swing-thumbnail.png
  alt: Java Swing restaurant information desktop application
---

> I added API documentation to my mixed Java and Kotlin Swing project with **Dokka** and automated publishing through **GitHub Actions and GitHub Pages**. This note covers how Dokka compares with Javadoc, how I isolated a Gradle Jackson conflict, and what to check when previewing and deploying the generated site.

> This is the **June 2024 setup**, using **Dokka 1.9.10, Java 17, and Gradle**. Dokka 2.x introduced a new Gradle plugin DSL, so check the official migration guide if you're configuring a newer release.
{: .prompt-info }

## What Dokka does and how it compares to Javadoc

Leaving comments in source files helps when you're reading a class directly, but a browsable API reference is much easier to navigate once a project grows beyond a few packages. In pure Java repositories, the JDK's built-in **Javadoc** tool handles that job out of the box.

Once I started adding Kotlin files alongside the existing Swing Java code, Javadoc could no longer document Kotlin declarations such as `data class`, `object` singletons, extension functions, or nullability signatures. **Dokka** is JetBrains' official documentation engine for Kotlin. It parses both Kotlin (KDoc) and Java (Javadoc) sources in the same build and outputs HTML, GitHub Flavored Markdown, or Javadoc-style pages.

| Criterion | Javadoc (JDK built-in) | Dokka (JetBrains Gradle plugin) |
| :--- | :--- | :--- |
| Language support | Java only | Kotlin and mixed Java/Kotlin codebases |
| Comment syntax | Javadoc tags (`@param`, `@return`, HTML) | KDoc (Markdown + `@property`, `@param`, `@return`) and Javadoc |
| Output formats | HTML | HTML with search & sidebar, Markdown (GFM), Jekyll, Javadoc |
| Build overhead | Built into the JDK; zero extra dependencies | Requires Gradle/Maven plugin and isolated plugin classpath |
| Best fit | Pure Java libraries keeping build dependencies minimal | Kotlin or mixed Java/Kotlin projects needing a searchable web reference |

If a codebase is 100% Java and you want zero extra build plugins, standard `javadoc` is simpler and faster to maintain. When a Swing app mixes Java views with Kotlin repositories and DTOs, Dokka keeps both languages inside one package tree. The trade-off is that Dokka pulls its own compiler and serialization dependencies onto its Gradle configurations, so you occasionally have to pin conflicting versions without touching the application's runtime classpath.

## Installing the Dokka plugin and pinning Jackson

Apply the Dokka Gradle plugin in `build.gradle`:

```gradle
plugins {
    id "org.jetbrains.dokka" version "1.9.10"
}
```

At the time of this setup (June 2024), Dokka 1.9.10 hit a Jackson version conflict inside its own classpath. Rather than downgrading Jackson across the entire application, I scoped a resolution strategy strictly to configurations whose names start with `dokka` and pinned Jackson to `2.15.3`.

```gradle
configurations.matching { it.name.startsWith("dokka") }.configureEach {
    resolutionStrategy.eachDependency {
        if (requested.group.startsWith("com.fasterxml.jackson")) {
            useVersion("2.15.3")
        }
    }
}
```

Scoping the workaround to `dokka*` configurations keeps the Swing application's own runtime serialization libraries untouched while letting documentation tasks finish cleanly. If your project uses Gradle's Kotlin DSL (`build.gradle.kts`) instead of Groovy, the same logic applies through `configurations.matching { it.name.startsWith("dokka") }.configureEach` with `resolutionStrategy.eachDependency`. When upgrading to a newer Dokka release later, remove the pin and run `./gradlew dokkaHtml --refresh-dependencies` to verify whether the upstream conflict has already been resolved.

## Generating HTML or Markdown output and previewing locally

Run the `dokkaHtml` task to build the static HTML reference under `build/dokka/html`:

```shell
./gradlew dokkaHtml
```

Gradle compiles the project's source sets as needed, analyzes both Java and Kotlin declarations, and writes a self-contained static directory containing `index.html`, package pages, search indices, and stylesheets. If you prefer Markdown files for a GitHub wiki or an internal docs repository, Dokka also provides a Markdown task when that format is enabled:

```shell
./gradlew dokkaMarkdown
```

![Generated Dokka API documentation](/assets/images/2024-06-18/screenshot-1.png)
_Figure 1. The generated API reference in the Swing project._

Opening `build/dokka/html/index.html` directly over `file://` renders the main content pane, but the left navigation sidebar and search bar stay broken. Dokka's client-side script fetches navigation JSON fragments dynamically, and modern browsers block local `fetch` requests under the `file://` scheme due to CORS restrictions. To test the generated site locally before pushing a commit, serve `build/dokka/html` over HTTP with `python3 -m http.server --directory build/dokka/html 8000` and open `http://localhost:8000`, or inspect the published output on GitHub Pages.

## Writing KDoc comments and module/package docs

Dokka turns KDoc and Javadoc comments into structured entries. KDoc supports Markdown formatting inline and adds tags such as `@property` for Kotlin constructor properties that callers can't infer from types alone.

```kotlin
/**
 * Represents a person.
 * @property name The person's name
 * @property age The person's age
 */
class Person(
    val name: String,
    val age: Int
) {
    /**
     * Prints the person's name.
     */
    fun printName() {
        println(name)
    }
}
```

Class-level comments alone don't explain how packages fit together or why constants and helpers live in a particular module. To document module-wide conventions and package responsibilities, write a Markdown file (for example `docs.md`) and register it in Dokka's `includes` configuration (`dokkaHtml.configure { dokkaSourceSets.configureEach { includes.from("docs.md") } }`). Dokka matches each `# Module ...` and `# Package ...` heading in that file and injects the prose directly at the top of the corresponding module or package overview page.

```markdown
# Package name

Describe the package and its responsibilities.
```

In the Swing repository, I used that file to summarize the module and each package boundary:

```markdown
# Module TODO Swing Application

This module documents a desktop application written with Swing, Java, and Kotlin.

# Package org.example

Contains the application's main class.

# Package org.example.common

Contains shared classes, including font, color, and dimension constants and helper methods.
```

## Building and publishing with GitHub Actions and Pages

Rebuilding and uploading HTML manually guarantees the reference will drift behind the code. I added `.github/workflows/dokka.yml` so every push to the `refactor` branch installs Java 17, runs `./gradlew dokkaHtml`, and publishes `build/dokka/html` to a dedicated `docs` branch.

```yml
name: Docs CI
# Run when a commit is pushed to the refactor branch
on:
  push:
    branches: ["refactor"]

jobs:
  docs:
    runs-on: ubuntu-latest

    steps:
        # Set up Java 17
      - uses: actions/checkout@v4
      - name: Set up JDK 17
        uses: actions/setup-java@v4
        with:
          java-version: "17"
          distribution: "temurin"

      - name: permissions
        run: chmod +x gradlew

        # Build the Dokka HTML reference
      - name: Build Documentation
        run: ./gradlew dokkaHtml

        # Publish the generated files to the docs branch
      - name: Deploy Documentation to GitHub Pages
        uses: JamesIves/github-pages-deploy-action@v4
        with:
          BRANCH: docs
          FOLDER: build/dokka/html
```

> On repositories where the default `GITHUB_TOKEN` is read-only, `JamesIves/github-pages-deploy-action@v4` fails with a `403` permission error when pushing to the `docs` branch. Add `permissions: contents: write` to the workflow or check `Settings → Actions → General` workflow permissions. Also don't confuse an empty sidebar over `file://` with a broken CI build—always verify navigation over HTTP(S).
{: .prompt-warning }

After the first workflow run creates the `docs` branch, open the repository's **Settings → Pages**, select branch deployment, choose `docs`, set the folder to `/(root)`, and click **Save**. The branch and directory here must match the workflow's `BRANCH` and `FOLDER` inputs.

![GitHub Pages settings selecting the docs branch](/assets/images/2024-06-18/screenshot-2.png)
_Figure 2. The repository publishes the root of the generated docs branch._

Check the **Actions** tab to confirm that both the Dokka build step and the branch deployment succeeded:

![Successful Dokka build and deployment in GitHub Actions](/assets/images/2024-06-18/screenshot-3.png)
_Figure 3. GitHub Actions records the documentation build and branch update._

## Verifying the published docs and checklist

Once GitHub Pages finishes publishing, open the live URL and click through a package and a class from the sidebar to confirm that assets and links resolve properly. Because the workflow publishes directly to the `docs` branch root, check that relative CSS and search-index links load cleanly under your repository's subpath (`/Restaurant-information-system/`). [Published Swing API reference](https://cmsong111.github.io/Restaurant-information-system/)

![Published Dokka reference with its navigation sidebar](/assets/images/2024-06-18/screenshot-4.png)
_Figure 4. The published API reference shows the package navigation._

Adding a linked badge at the top of `README.md` makes the published reference easy to discover from the repository landing page:

[![Dokka](https://img.shields.io/badge/Kdoc-7F52FF.svg?style=for-the-badge&logo=kotlin&logoColor=white)](https://cmsong111.github.io/Restaurant-information-system/)

```markdown
[![Dokka](https://img.shields.io/badge/Kdoc-7F52FF.svg?style=for-the-badge&logo=kotlin&logoColor=white)](https://cmsong111.github.io/Restaurant-information-system/)
```

Before calling a Dokka publishing pipeline done, verify these four points:

- [ ] Confirm that any dependency pinning is scoped to `dokka*` configurations so it doesn't alter the application's runtime classpath.
- [ ] Verify that your module and package Markdown file is included and renders at the top of the generated reference.
- [ ] Ensure the GitHub Actions workflow has `contents: write` permission to update the `docs` branch.
- [ ] Open the live GitHub Pages URL over HTTPS and verify that the left sidebar, search box, and class links all work.

{% linkpreview "https://kotlinlang.org/docs/dokka-introduction.html" %}
{% linkpreview "https://kotlinlang.org/docs/kotlin-doc.html" %}
