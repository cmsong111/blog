---
title: "Gradle multi-module quality gates with JaCoCo and Spotless"
description: "Separate unit and integration tests with jvm-test-suite, aggregate multi-module JaCoCo reports, and enforce Spotless formatting under ./gradlew check."
date: 2026-09-01 10:00:00 +0900
tags: [gradle, testing, ci-cd, build-tools, java]
alt_url: /posts/gradle-jvm-test-suite-jacoco-spotless-quality-gate/
mermaid: true
---

> Keeping unit tests, integration tests, multi-module coverage, and code formatting aligned in a multi-module Gradle build gets messy once every module writes its own `sourceSets` and CI scripts. Wiring Gradle's built-in `jvm-test-suite` and `jacoco-report-aggregation` plugins with `com.diffplug.spotless` under `./gradlew check` gives you a single, Configuration Cache-compatible CI quality gate.

> All configuration snippets and command logs were verified on macOS (Apple Silicon) with Eclipse Adoptium OpenJDK `21.0.12.1+1-LTS`, Gradle `8.14.8`, Spotless `8.12.0` (`google-java-format` `2.0.0`), and JaCoCo `0.8.13`. Tests ran locally in the JVM with no external servers; only dependency resolution used Maven Central and the Gradle Plugin Portal.
{: .prompt-info }

## Multi-module quality gate layout and trade-offs

In a growing multi-module repository, quality checks usually drift apart in three ways. Teams copy manual `sourceSets` and `configurations` blocks for integration tests, leave JaCoCo reports scattered under each module's `build/reports` directory, and rely on IDE settings for formatting until style diffs clutter pull requests.

Binding all three checks to Gradle's standard `./gradlew check` lifecycle keeps CI simple. Each feature module runs its own formatting check, unit and integration suites, and coverage threshold verification, while a dedicated `:code-coverage-report` module aggregates coverage across modules.

```mermaid
flowchart TD
    A["./gradlew check"] --> B["Per-module spotlessCheck"]
    A --> C["Per-module test and integrationTest"]
    C --> D["jacocoTestCoverageVerification"]
    C --> E["code-coverage-report aggregation"]
    B --> F["CI quality gate passes"]
    D --> F
    E --> F
```

The operational difference shows up quickly once a repository passes two or three modules.

| Aspect | Manual `sourceSets` + per-module reports | `jvm-test-suite` + `jacoco-report-aggregation` + Spotless |
| :--- | :--- | :--- |
| **Integration test setup** | Manual source sets, configurations, and `Test` tasks | Declarative `testing.suites` block |
| **Multi-module coverage** | Custom merge scripts across subprojects | Dedicated aggregation module with cross-module resolution |
| **Format enforcement** | IDE-dependent, no automated CI fix path | `spotlessCheck` blocks builds; `spotlessApply` fixes locally |
| **CI entrypoint** | Chained task lists per pipeline | Single `./gradlew check` command |

This setup isn't worth the extra module everywhere. If you maintain a single-module service or a small utility library with no integration suite, adding a dedicated `:code-coverage-report` subproject adds structure without real payoff. Also note that `jacoco-report-aggregation` generates one report per test suite by default; if your pipeline requires a single merged XML file combining unit and integration runs, you'll still need a custom merge task or multi-path configuration in your analysis tool.

For larger monorepos or multi-repo platforms, wrap these blocks inside a [`build-logic` convention plugin](/en/posts/gradle-build-logic-convention-plugin-multimodule/) or a [publishable Gradle convention plugin](/en/posts/gradle-settings-plugin-and-publishable-conventions/). I'll show the per-module `build.gradle.kts` files directly here so every moving part stays visible.

## Separating unit and integration tests with jvm-test-suite

Gradle's built-in `jvm-test-suite` plugin removes the boilerplate of wiring custom source sets and dependency configurations. Declaring a suite inside `testing.suites` automatically creates `src/integrationTest/java`, `compileIntegrationTestJava`, the `integrationTest` task, and isolated test classpaths.

Start with a three-module `settings.gradle.kts` and pin the Spotless version in the root `build.gradle.kts`.

```kotlin
// settings.gradle.kts
rootProject.name = "company-quality-gate"

include(":core", ":api", ":code-coverage-report")
```

```kotlin
// build.gradle.kts
plugins {
    id("com.diffplug.spotless") version "8.12.0" apply false
}
```

In `:api`, register `integrationTest` alongside the default `test` suite and hook it into `check`.

```kotlin
// api/build.gradle.kts
plugins {
    java
    `jvm-test-suite`
    jacoco
    id("com.diffplug.spotless")
}

repositories {
    mavenCentral()
}

dependencies {
    implementation(project(":core"))
}

testing {
    suites {
        val test by getting(JvmTestSuite::class) {
            useJUnitJupiter()
        }

        register<JvmTestSuite>("integrationTest") {
            useJUnitJupiter()

            dependencies {
                implementation(project())
                implementation(project(":core"))
            }

            targets {
                all {
                    testTask.configure {
                        shouldRunAfter(test)
                    }
                }
            }
        }
    }
}

tasks.named("check") {
    dependsOn(testing.suites.named("integrationTest"))
}
```

Two details matter under the hood. First, `implementation(project())` inside a `JvmTestSuite` consumes the module's JAR artifact (`:api:jar`), not its raw compiled classes directory—catching packaging and visibility issues early. Second, `shouldRunAfter(test)` is a soft ordering hint rather than a hard `dependsOn` dependency: when both suites run in the same build (such as `./gradlew :api:check`), Gradle favors running unit tests first without blocking standalone `./gradlew :api:integrationTest` runs.

Running each task independently confirms clean isolation:

```text
# ./gradlew :api:test --rerun-tasks --console=plain
> Task :core:compileJava
> Task :api:compileJava
> Task :api:classes
> Task :api:compileTestJava
> Task :api:testClasses
> Task :core:jar

> Task :api:test

OrderServiceUnitTest > findsExistingOrder() PASSED
OrderServiceUnitTest > rejectsZeroQuantity() PASSED
OrderServiceUnitTest > placesConfirmedOrder() PASSED
OrderServiceUnitTest > cancelsExistingOrder() PASSED

BUILD SUCCESSFUL in 2s
5 actionable tasks: 5 executed
```

```text
# ./gradlew :api:integrationTest --rerun-tasks --console=plain
> Task :core:compileJava
> Task :api:compileJava
> Task :api:classes
> Task :api:jar
> Task :api:compileIntegrationTestJava
> Task :api:integrationTestClasses
> Task :core:jar

> Task :api:integrationTest

OrderServiceIntegrationTest > placesAndCancelsVipOrderEndToEnd() PASSED
OrderServiceIntegrationTest > rejectsUnknownOrderCancellation() PASSED

BUILD SUCCESSFUL in 820ms
6 actionable tasks: 6 executed
```

`:api:test` ran only `OrderServiceUnitTest` and skipped `integrationTest`. `:api:integrationTest` built `:api:jar` first and ran only `OrderServiceIntegrationTest`.

> **Watch the default JUnit version**: Calling `useJUnitJupiter()` without an argument on Gradle `8.14.8` resolves `org.junit.jupiter:junit-jupiter:5.8.2`. In production builds, pass an explicit version such as `useJUnitJupiter("5.12.2")` or pin it through a Version Catalog or BOM.
{: .prompt-warning }

## Multi-module coverage aggregation and threshold gates

To aggregate coverage across subprojects without custom Ant merge scripts, create a dedicated `:code-coverage-report` module with `base` and `jacoco-report-aggregation`, then list target modules under `jacocoAggregation`.

```kotlin
// code-coverage-report/build.gradle.kts
plugins {
    base
    `jacoco-report-aggregation`
}

repositories {
    mavenCentral()
}

dependencies {
    jacocoAggregation(project(":core"))
    jacocoAggregation(project(":api"))
}

reporting {
    reports {
        val testCodeCoverageReport by creating(JacocoCoverageReport::class) {
            testSuiteName = "test"
        }
        val integrationTestCodeCoverageReport by creating(JacocoCoverageReport::class) {
            testSuiteName = "integrationTest"
        }
    }
}

tasks.named("check") {
    dependsOn(
        tasks.named<JacocoReport>("testCodeCoverageReport"),
        tasks.named<JacocoReport>("integrationTestCodeCoverageReport"),
    )
}
```

Older guides still show `testType.set(TestSuiteType.UNIT_TEST)`, which fails with an `Unresolved reference` compile error in Gradle `8.14.8` Kotlin DSL. Use `testSuiteName = "test"` and `testSuiteName = "integrationTest"` instead.

After running `./gradlew clean check`, the XML and HTML reports under `code-coverage-report/build/reports/jacoco/` recorded the following numbers:

| Report (`testSuiteName`) | Package | LINE coverage | BRANCH coverage | INSTRUCTION coverage |
| :--- | :--- | :---: | :---: | :---: |
| **`testCodeCoverageReport`** (`test`) | `com/company/quality/core` | `9 / 12` (`75.00%`) | `7 / 10` (`70.00%`) | `43 / 52` (`82.69%`) |
| **`testCodeCoverageReport`** (`test`) | `com/company/quality/api` | `18 / 20` (`90.00%`) | `3 / 4` (`75.00%`) | `87 / 106` (`82.08%`) |
| **`testCodeCoverageReport` total** | **All (`:core` + `:api`)** | **`27 / 32` (`84.38%`)** | **`10 / 14` (`71.43%`)** | **`130 / 158` (`82.28%`)** |
| **`integrationTestCodeCoverageReport`** (`integrationTest`) | `com/company/quality/core` | `6 / 12` (`50.00%`) | `4 / 10` (`40.00%`) | `31 / 52` (`59.62%`) |
| **`integrationTestCodeCoverageReport`** (`integrationTest`) | `com/company/quality/api` | `18 / 20` (`90.00%`) | `3 / 4` (`75.00%`) | `88 / 106` (`83.02%`) |
| **`integrationTestCodeCoverageReport` total** | **All (`:api` integration run)** | **`24 / 32` (`75.00%`)** | **`7 / 14` (`50.00%`)** | **`119 / 158` (`75.32%`)** |

Notice the cross-module attribution in `integrationTestCodeCoverageReport`: even though `:core` defines no `integrationTest` suite, calls from `:api:integrationTest` into `PriceCalculator` in `:core` still showed up as `50.00%` line coverage because `jacoco-report-aggregation` resolves classes, sources, and execution data across project variants.

Reports alone don't stop regressions, so add `jacocoTestCoverageVerification` to `:core` and `:api` to fail builds when coverage drops below a floor. Place `import java.math.BigDecimal` at the top of the file above `plugins {}` so the Kotlin DSL script compiles cleanly:

```kotlin
// api/build.gradle.kts (same block in core/build.gradle.kts)
// Note: place the import statement at the top of the file, above plugins {}.
import java.math.BigDecimal

val minLineCoverage = providers.gradleProperty("minLineCoverage")
    .map { BigDecimal(it) }
    .orElse(BigDecimal("0.70"))

tasks.jacocoTestCoverageVerification {
    dependsOn(tasks.test)
    violationRules {
        rule {
            limit {
                counter = "LINE"
                value = "COVEREDRATIO"
                minimum = minLineCoverage.get()
            }
        }
    }
}

tasks.named("check") {
    dependsOn(tasks.jacocoTestCoverageVerification)
}
```

Raising the threshold to `0.95` blocks both modules (exit code `1`), while the `0.70` baseline passes (exit code `0`):

```text
# ./gradlew jacocoTestCoverageVerification -PminLineCoverage=0.95 --continue --rerun-tasks --console=plain
> Task :api:jacocoTestCoverageVerification FAILED
[ant:jacocoReport] Rule violated for bundle api: lines covered ratio is 0.90, but expected minimum is 0.95

> Task :core:jacocoTestCoverageVerification FAILED
[ant:jacocoReport] Rule violated for bundle core: lines covered ratio is 0.75, but expected minimum is 0.95

FAILURE: Build completed with 2 failures.
BUILD FAILED in 1s
```

```text
# ./gradlew jacocoTestCoverageVerification -PminLineCoverage=0.70 --rerun-tasks --console=plain
> Task :api:jacocoTestCoverageVerification
> Task :core:jacocoTestCoverageVerification

BUILD SUCCESSFUL in 1s
9 actionable tasks: 9 executed
```

> **Default verification scope**: `jacocoTestCoverageVerification` reads only `test.exec` by default. In an early run where `OrderService.cancelOrder()` was exercised only by `integrationTest`, `:api:jacocoTestCoverageVerification` failed at `0.68 < 0.70`. If you want integration coverage included in the gate, explicitly add `integrationTest.exec` to `executionData`, or pass both aggregated XML reports to SonarQube via `sonar.coverage.jacoco.xmlReportPaths`.
{: .prompt-warning }

## Blocking format drift and auto-fixing with Spotless

Add `com.diffplug.spotless` to `:core` and `:api` so CI fails fast on formatting drift while developers fix violations with one command.

```kotlin
// Shared in core/build.gradle.kts and api/build.gradle.kts
spotless {
    java {
        googleJavaFormat()
        removeUnusedImports()
        trimTrailingWhitespace()
        endWithNewline()
    }
}
```

Spotless `8.12.0` resolves `google-java-format` `2.0.0` by default. Injecting an unused `import java.util.ArrayList;` and broken indentation into `PriceCalculator.java` caused `./gradlew spotlessCheck` to fail with exit code `1` and print the exact unified diff:

```text
# ./gradlew spotlessCheck --console=plain
> Task :core:spotlessJava
> Task :core:spotlessJavaCheck FAILED

* What went wrong:
Execution failed for task ':core:spotlessJavaCheck'.
> The following files had format violations:
      src/main/java/com/company/quality/core/PriceCalculator.java
          @@ -1,12 +1,10 @@
           package·com.company.quality.core;
           
          -import·java.util.ArrayList;
          -
           public·class·PriceCalculator·{
           
          -······public·long·calculateFinalPrice(long·basePrice,int·discountPercent,boolean·vip){
          -····if(basePrice<0){
          -··········throw·new·IllegalArgumentException("basePrice·must·not·be·negative");
          +··public·long·calculateFinalPrice(long·basePrice,·int·discountPercent,·boolean·vip)·{
          +····if·(basePrice·<·0)·{
          +······throw·new·IllegalArgumentException("basePrice·must·not·be·negative");
  Run './gradlew spotlessApply' to fix all violations.

BUILD FAILED in 316ms
```

Running `./gradlew spotlessApply` fixed the file cleanly (exit code `0`), and a follow-up `./gradlew spotlessCheck` passed across all modules. This verification covers Java sources with `googleJavaFormat()`; if your repository also contains Kotlin or Gradle Kotlin DSL files, add separate `kotlin { ktfmt() }` or `kotlinGradle { ktlint() }` blocks.

## Unifying the gate under ./gradlew check and Configuration Cache

Spotless automatically attaches `spotlessCheck` to `check` whenever `java` or `base` is applied. With `integrationTest`, `jacocoTestCoverageVerification`, and both aggregated coverage reports also wired to `check`, CI only needs `./gradlew clean check`.

Running the full gate with `--configuration-cache` verified both cache storage on a clean build and cache reuse on a follow-up run:

```text
# Run 1: ./gradlew clean check --configuration-cache --console=plain
Calculating task graph as no cached configuration is available for tasks: clean check
...
> Task :core:spotlessCheck
> Task :api:spotlessCheck
> Task :core:test
> Task :api:test
> Task :api:integrationTest
> Task :api:jacocoTestCoverageVerification
> Task :core:jacocoTestCoverageVerification
> Task :api:check
> Task :core:check
> Task :code-coverage-report:integrationTestCodeCoverageReport
> Task :code-coverage-report:testCodeCoverageReport
> Task :code-coverage-report:check

BUILD SUCCESSFUL in 1s
21 actionable tasks: 21 executed
Configuration cache entry stored.
```

```text
# Run 2 (cache hit): ./gradlew check --configuration-cache --console=plain
Reusing configuration cache.
...
> Task :code-coverage-report:testCodeCoverageReport UP-TO-DATE
> Task :code-coverage-report:integrationTestCodeCoverageReport UP-TO-DATE
> Task :code-coverage-report:check UP-TO-DATE

BUILD SUCCESSFUL in 283ms
18 actionable tasks: 18 up-to-date
Configuration cache entry reused.
```

All 21 tasks executed and stored the cache cleanly on the first run; the second run reused the Configuration Cache and completed 18 `UP-TO-DATE` tasks in `283ms`. Reading `minLineCoverage` through `providers.gradleProperty(...)` keeps the build free of Configuration Cache violations.

Once this setup stabilizes across multiple modules or repositories, extract it into a convention plugin (`com.company.java-quality-gate`) and expose only per-module overrides such as `minLineCoverage` through an Extension DSL.

## Production pitfalls and rollout checklist

Before rolling this quality gate out to a team repository, verify five details:

- **Pin JUnit 5 explicitly**: Avoid bare `useJUnitJupiter()` on Gradle `8.14.8`, which defaults to JUnit `5.8.2`. Pass a version string or manage it through a Version Catalog/BOM.
- **Use `testSuiteName` in Kotlin DSL**: Configure `JacocoCoverageReport` with `testSuiteName = "test"` and `"integrationTest"` rather than deprecated `testType` examples.
- **Decide the verification data scope**: `jacocoTestCoverageVerification` evaluates `test.exec` by default. Align early on whether the threshold enforces unit coverage alone or unit plus integration coverage.
- **Wire multiple XML reports to external dashboards**: Because `jacoco-report-aggregation` emits one XML per suite, pass both paths to SonarQube or add a dedicated merge task if a single file is mandatory.
- **Separate CI enforcement from local formatting**: Run `./gradlew check --configuration-cache` in CI to block regressions, and hook `./gradlew spotlessApply` into local developer workflows so formatting fixes stay frictionless.

{% linkpreview "https://docs.gradle.org/8.14/userguide/jvm_test_suite_plugin.html" %}

{% linkpreview "https://docs.gradle.org/8.14/userguide/jacoco_report_aggregation_plugin.html" %}

{% linkpreview "https://github.com/diffplug/spotless/tree/main/plugin-gradle" %}
