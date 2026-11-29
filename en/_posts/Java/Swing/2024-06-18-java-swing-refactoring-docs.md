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

> I added API documentation to my mixed Java and Kotlin Swing project and published it with GitHub Pages. Dokka turned source comments into a browsable reference for the project.

> This is the **June 2024 setup**, using **Dokka 1.9.10 and Java 17**. Newer Dokka versions have different Gradle conventions.
{: .prompt-info }

## Installing the Dokka plugin

Javadoc documents Java APIs and KDoc documents Kotlin APIs. Dokka reads Kotlin declarations and source documentation and can build an API reference for a codebase that includes both languages. It can generate formats such as HTML and Markdown through the relevant Gradle tasks and format support.

```gradle
plugins {
    id "org.jetbrains.dokka" version "1.9.10"
}
```

This project encountered a version conflict in the Dokka classpath at the time. The workaround pinned Jackson only for the Dokka configurations. That scope matters because it avoids changing the versions used by the Swing application's regular runtime.

```gradle
configurations.matching { it.name.startsWith("dokka") }.configureEach {
    resolutionStrategy.eachDependency {
        if (requested.group.startsWith("com.fasterxml.jackson")) {
            useVersion("2.15.3")
        }
    }
}
```

## Generating and previewing output

Run the HTML task and inspect the output under `build/dokka/html` in this setup.

```shell
./gradlew dokkaHtml
```

The Markdown task is another option when the corresponding format support is configured.

```shell
./gradlew dokkaMarkdown
```

![Generated Dokka API documentation](/assets/images/2024-06-18/screenshot-1.png)
_Figure 1. The generated API reference in the Swing project._

Opening a page directly through `file://` can interfere with features that load assets. Preview the generated directory through a local web server or through the deployed Pages site to check the navigation.

## Documenting a class, package, and module

Use KDoc to explain what a type represents and to describe its public parameters and properties. That gives users context that is hard to infer from the declaration alone.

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

Module and package documentation can group related declarations and explain conventions. The source text goes in a Markdown file configured as an include for Dokka.

```markdown
# Package name

Describe the package and its responsibilities.
```

```markdown
# Module TODO Swing Application

This module documents a desktop application written with Swing, Java, and Kotlin.

# Package org.example

Contains the application's main class.

# Package org.example.common

Contains shared classes, including font, color, and dimension constants and helper methods.
```

## Building and publishing with GitHub Actions

The example workflow runs when the refactor branch changes. It checks out the source, installs Java, generates the HTML, and publishes the generated directory to a dedicated `docs` branch. The action needs write access to that branch.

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

In the repository's Pages settings, pick branch deployment, select `docs`, and choose the root directory. Then open the published site and check that the sidebar works. The workflow's branch and directory have to match the settings.

![GitHub Pages settings selecting the docs branch](/assets/images/2024-06-18/screenshot-2.png)
_Figure 2. The repository publishes the root of the generated docs branch._

![Successful Dokka build and deployment in GitHub Actions](/assets/images/2024-06-18/screenshot-3.png)
_Figure 3. GitHub Actions records the documentation build and branch update._

## Verifying the published documentation

Open a package and a type through the generated sidebar. Confirm that their links and assets load on the deployed path, then put the documentation address in the README so users can find it. [Published Swing API reference](https://cmsong111.github.io/Restaurant-information-system/)

![Published Dokka reference with its navigation sidebar](/assets/images/2024-06-18/screenshot-4.png)
_Figure 4. The published API reference shows the package navigation._

The existing README example uses a linked badge. The documentation URL can also work as a plain text link.

```markdown
[![Dokka](https://img.shields.io/badge/Kdoc-7F52FF.svg?style=for-the-badge&logo=kotlin&logoColor=white)](https://cmsong111.github.io/Restaurant-information-system/)
```
