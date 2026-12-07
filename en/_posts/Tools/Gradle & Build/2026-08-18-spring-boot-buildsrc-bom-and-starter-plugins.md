---
title: "Implementing Spring Boot buildSrc BomPlugin and StarterPlugin"
description: "Reproducing Spring Boot's buildSrc BomPlugin and StarterPlugin in Gradle 8.14.3 for BOM generation, version docs, starter validation, and configuration cache."
date: 2026-08-18 10:00:00 +0900
tags: [gradle, spring-boot, build-tools, java, architecture]
alt_url: /posts/spring-boot-buildsrc-bom-and-starter-plugins/
mermaid: true
---

> Managing a shared BOM and multiple starter modules by hand causes POMs, version tables, and dependency scopes to drift out of sync. This post reproduces Spring Boot's `buildSrc` `BomPlugin` and `StarterPlugin` patterns in a Gradle 8.14.3 `build-logic` included build, covering BOM generation, automated Markdown version docs, build-time starter checks, `META-INF/spring.provides` packaging, and configuration cache reuse.

> All snippets and logs below come from builds on macOS (arm64), OpenJDK 21.0.12.1 LTS, and Gradle 8.14.3 resolving real Maven Central artifacts (`jackson-databind:2.18.3`, `guava:33.4.0-jre`, and `slf4j-api:2.0.16`).
{: .prompt-info }

## Why enforce BOM and starter rules in build plugins

Platform teams that maintain a shared BOM and several internal starters hit the same failures over and over. Someone bumps a version in the `java-platform` module and forgets to update the wiki table. Someone drops a utility class into a starter module that should only bundle dependencies. Or a starter declares a library with `implementation` instead of `api`, hiding classes that consumers expect at compile time.

The `spring-projects/spring-boot` repository doesn't leave those rules to code review. Its internal `buildSrc` plugins—`BomPlugin` and `StarterPlugin`—treat the BOM DSL as a single source of truth and wire starter conventions directly into Gradle's `check` lifecycle. Building on [multi-module `build-logic` convention plugins](/en/posts/gradle-build-logic-convention-plugin-multimodule/) and [company BOM design](/en/posts/gradle-shared-version-catalog-and-company-bom/), you can bring the same guardrails to an internal platform repository.

```mermaid
flowchart TD
    A["build-logic<br/>(BomPlugin / StarterPlugin)"] -->|"BOM DSL"| B["company-dependencies<br/>(.pom + managed-versions.md)"]
    A -->|"Starter checks"| C["company-starter-web<br/>(validateStarter + spring.provides)"]
    B -->|"platform()"| D["company-consumer-app<br/>(versionless resolution)"]
    B -->|"api(platform())"| C
```

To verify both patterns end to end, I set up a multi-project build with `build-logic` (`com.example.bom` and `com.example.starter`) and four modules: `company-dependencies` (BOM), `company-consumer-app` (consumer), `company-starter-core` (base starter), and `company-starter-web` (feature starter).

## BomPlugin: generating BOM POMs and version docs from one DSL

The built-in `java-platform` plugin lets you list coordinates inside `dependencies { constraints { api("...") } }`, which is enough for a POM. Once you also want generated version tables grouped by library name, a dedicated extension DSL keeps everything in one declaration.

The key design detail is avoiding `afterEvaluate`. As soon as `BomExtension.library(...)` runs, it registers each coordinate as a `java-platform` `api` constraint and appends an immutable, `Serializable` `ManagedLibrary` value object to a `ListProperty<ManagedLibrary>`. Wiring that `ListProperty` directly to the report task's `@Input` keeps evaluation order predictable and stays compatible with Gradle's configuration cache.

```java
// build-logic/src/main/java/com/example/buildlogic/bom/BomExtension.java (excerpt)
public void library(String name, String version, Action<LibraryHandler> action) {
    LibraryHandler handler = new LibraryHandler();
    action.execute(handler);
    for (GroupHandler group : handler.groups) {
        for (String module : group.modules) {
            ManagedLibrary managed = new ManagedLibrary(name, group.id, module, version);
            this.dependencies.getConstraints().add("api", managed.getCoordinates());
            this.managedLibraries.add(managed);
        }
    }
}
```

`BomPlugin` applies `JavaPlatformPlugin` and `MavenPublishPlugin`, publishes the `javaPlatform` component under a `bom` Maven publication, and lazily registers `GenerateBomReportTask` as `generateBomReport`.

```java
// build-logic/src/main/java/com/example/buildlogic/bom/BomPlugin.java
public class BomPlugin implements Plugin<Project> {

    @Override
    public void apply(Project project) {
        project.getPlugins().apply(JavaPlatformPlugin.class);
        project.getPlugins().apply(MavenPublishPlugin.class);

        BomExtension bom = project.getExtensions().create(
                "bom",
                BomExtension.class,
                project.getDependencies(),
                project.getObjects()
        );

        project.getExtensions().configure(PublishingExtension.class, publishing ->
                publishing.getPublications().create("bom", MavenPublication.class, pub ->
                        pub.from(project.getComponents().getByName("javaPlatform"))
                )
        );

        project.getTasks().register("generateBomReport", GenerateBomReportTask.class, task -> {
            task.setGroup("documentation");
            task.setDescription("Generates a Markdown table of BOM-managed dependency versions.");
            task.getLibraries().set(bom.getManagedLibraries());
            task.getOutputFile().set(
                    project.getLayout().getBuildDirectory().file("reports/bom/managed-versions.md")
            );
        });
    }
}
```

Because `GenerateBomReportTask` declares only `@Input ListProperty<ManagedLibrary>` and `@OutputFile RegularFileProperty`, Gradle skips it as `UP-TO-DATE` whenever the declared libraries stay unchanged. The BOM module itself stays concise:

```kotlin
// company-dependencies/build.gradle.kts
plugins {
    id("com.example.bom")
}

bom {
    library("Jackson", "2.18.3") {
        group("com.fasterxml.jackson.core") {
            modules = listOf("jackson-databind", "jackson-core", "jackson-annotations")
        }
    }
    library("Guava", "33.4.0-jre") {
        group("com.google.guava") {
            modules = listOf("guava")
        }
    }
    library("SLF4J", "2.0.16") {
        group("org.slf4j") {
            modules = listOf("slf4j-api")
        }
    }
}
```

Running `generatePomFileForBomPublication`, `generateBomReport`, and `:company-consumer-app:compileJava` verifies all three outputs at once. First, `company-dependencies/build/publications/bom/pom-default.xml` contains `<packaging>pom</packaging>` and all five `<dependencyManagement>` entries:

```xml
<!-- company-dependencies/build/publications/bom/pom-default.xml (excerpt) -->
<packaging>pom</packaging>
<dependencyManagement>
  <dependencies>
    <dependency>
      <groupId>com.fasterxml.jackson.core</groupId>
      <artifactId>jackson-databind</artifactId>
      <version>2.18.3</version>
    </dependency>
    <!-- jackson-core, jackson-annotations, guava:33.4.0-jre, slf4j-api:2.0.16 omitted -->
  </dependencies>
</dependencyManagement>
```

Second, `company-dependencies/build/reports/bom/managed-versions.md` outputs a sorted Markdown table:

```markdown
# Managed Dependency Versions

| Library | Group ID | Artifact ID | Version |
| :--- | :--- | :--- | :--- |
| Guava | `com.google.guava` | `guava` | `33.4.0-jre` |
| Jackson | `com.fasterxml.jackson.core` | `jackson-annotations` | `2.18.3` |
| Jackson | `com.fasterxml.jackson.core` | `jackson-core` | `2.18.3` |
| Jackson | `com.fasterxml.jackson.core` | `jackson-databind` | `2.18.3` |
| SLF4J | `org.slf4j` | `slf4j-api` | `2.0.16` |
```

Third, in `company-consumer-app`, which imports `implementation(platform(project(":company-dependencies")))` and declares `jackson-databind` and `guava` without versions, `dependencyInsight` confirms that both versions come from the BOM constraint:

```text
> Task :company-consumer-app:dependencyInsight
com.fasterxml.jackson.core:jackson-databind:2.18.3 (by constraint)
...
com.fasterxml.jackson.core:jackson-databind:2.18.3
+--- project :company-dependencies
|    \--- runtimeClasspath
...
com.fasterxml.jackson.core:jackson-databind -> 2.18.3
\--- runtimeClasspath
```

Running `dependencyInsight` for `guava` shows the exact same `(by constraint)` resolution to `33.4.0-jre`, and `compileJava` succeeds without explicit versions.

## StarterPlugin: blocking source code and packaging spring.provides

In Spring Boot's module layout, a starter is a pure dependency descriptor. Auto-configuration and runtime code live in separate modules, while the starter exposes a curated set of `api` dependencies.

`StarterPlugin` enforces this boundary with two tasks:

1. **`validateStarter` (wired into `check`)**: Rejects any `.java` or `.kt` files under `src/main`, verifies that the required base starter (`company-starter-core`) appears in `api`, and rejects dependencies declared in forbidden scopes (`implementation`, `runtimeOnly`). If multiple rules fail, it reports every violation together and fails the build.
2. **`generateSpringProvides` (wired into `jar`)**: Filters out BOM platform dependencies (`Category.REGULAR_PLATFORM` and `Category.ENFORCED_PLATFORM`) from `api`, sorts the remaining artifact names, writes `META-INF/spring.provides`, and packages it into the JAR's `META-INF` directory.

To stay configuration-cache safe, the plugin never touches `Project` or `Configuration` inside a task action. Instead, it maps dependency names into plain `List<String>` values via `project.provider(...)` during configuration and binds them to `ListProperty<String>` inputs.

```java
// build-logic/src/main/java/com/example/buildlogic/starter/StarterPlugin.java (excerpt)
TaskProvider<ValidateStarterTask> validateStarter = project.getTasks().register(
        "validateStarter",
        ValidateStarterTask.class,
        task -> {
            task.getMainSourceFiles().from(
                    project.fileTree("src/main/java", tree -> tree.include("**/*.java")),
                    project.fileTree("src/main/kotlin", tree -> tree.include("**/*.kt"))
            );
            task.getRequireBaseStarter().set(extension.getRequireBaseStarter());
            task.getBaseStarterArtifact().set(extension.getBaseStarterArtifact());
            task.getApiDependencies().set(project.provider(() ->
                    apiConfig.getDependencies().stream()
                            .map(Dependency::getName).sorted().toList()
            ));
            task.getForbiddenScopeDependencies().set(project.provider(() -> {
                List<String> forbidden = new ArrayList<>();
                for (String scope : FORBIDDEN_SCOPES) {
                    Configuration cfg = project.getConfigurations().findByName(scope);
                    if (cfg != null) {
                        for (Dependency dep : cfg.getDependencies()) {
                            forbidden.add(scope + ":" + dep.getName());
                        }
                    }
                }
                return forbidden;
            }));
            task.getReportFile().set(
                    project.getLayout().getBuildDirectory().file("reports/starter/validation.txt")
            );
        }
);
project.getTasks().named("check").configure(check -> check.dependsOn(validateStarter));

TaskProvider<GenerateSpringProvidesTask> generateSpringProvides = project.getTasks().register(
        "generateSpringProvides",
        GenerateSpringProvidesTask.class,
        task -> {
            task.getProvidedArtifacts().set(project.provider(() ->
                    apiConfig.getDependencies().stream()
                            .filter(dep -> !isPlatformDependency(dep))
                            .map(Dependency::getName).distinct().sorted().toList()
            ));
            task.getOutputFile().set(
                    project.getLayout().getBuildDirectory().file("generated/starter/META-INF/spring.provides")
            );
        }
);
project.getTasks().named("jar", Jar.class).configure(jar ->
        jar.from(
                generateSpringProvides.flatMap(GenerateSpringProvidesTask::getOutputFile),
                spec -> spec.into("META-INF")
        )
);
```

I tested two failure modes on `company-starter-web` with `./gradlew :company-starter-web:check --no-daemon`.

First, dropping `AccidentalService.java` into `company-starter-web/src/main/java` failed the build immediately (exit code 1) with the offending filename:

```text
> Task :company-starter-web:validateStarter FAILED

* What went wrong:
Execution failed for task ':company-starter-web:validateStarter'.
> Starter validation failed:
   - Starter module must not contain main source files, found: [AccidentalService.java]
```

Second, removing `api(project(":company-starter-core"))` and adding `implementation("org.slf4j:slf4j-api")` reported both violations in one pass (exit code 1):

```text
> Task :company-starter-web:validateStarter FAILED

* What went wrong:
Execution failed for task ':company-starter-web:validateStarter'.
> Starter validation failed:
   - Starter module must declare required base starter in 'api': company-starter-core
   - Starter module must not declare dependencies in forbidden scopes (use 'api'): [implementation:slf4j-api]
```

After restoring the valid dependencies and running `check` and `jar`, the build passed. Inspecting the JAR with `jar tf` and `unzip -p` confirms zero compiled `.class` files and a clean `META-INF/spring.provides` with the BOM platform filtered out:

```text
$ jar tf company-starter-web/build/libs/company-starter-web-1.0.0.jar
META-INF/
META-INF/MANIFEST.MF
META-INF/spring.provides

$ unzip -p company-starter-web/build/libs/company-starter-web-1.0.0.jar META-INF/spring.provides
provides: company-starter-core,guava,jackson-databind
```

The base starter (`company-starter-core`, configured with `requireBaseStarter = false`) produced `provides: slf4j-api` in the same way.

## Verifying configuration cache reuse and file change detection

Custom plugins that break Gradle's configuration cache slow down both local builds and CI. After running `clean`, I ran the full set of BOM, consumer, and starter tasks twice with `--configuration-cache --no-daemon`:

```text
=== RUN 1 (STORE CONFIGURATION CACHE) ===
> Task :company-dependencies:generatePomFileForBomPublication
> Task :company-dependencies:generateBomReport
> Task :company-starter-core:generateSpringProvides
> Task :company-starter-web:generateSpringProvides
> Task :company-starter-web:validateStarter
> Task :company-starter-core:validateStarter
> Task :company-starter-web:jar
> Task :company-consumer-app:compileJava
BUILD SUCCESSFUL in 2s
Configuration cache entry stored.

=== RUN 2 (REUSE CONFIGURATION CACHE) ===
Reusing configuration cache.
> Task :company-dependencies:generatePomFileForBomPublication
> Task :company-starter-core:validateStarter UP-TO-DATE
> Task :company-starter-core:generateSpringProvides UP-TO-DATE
> Task :company-starter-web:generateSpringProvides UP-TO-DATE
> Task :company-starter-web:validateStarter UP-TO-DATE
> Task :company-dependencies:generateBomReport UP-TO-DATE
> Task :company-consumer-app:compileJava UP-TO-DATE
> Task :company-starter-web:jar UP-TO-DATE
> Task :company-starter-web:check UP-TO-DATE
BUILD SUCCESSFUL in 1s
Configuration cache entry reused.
```

Gradle's built-in `GenerateMavenPom` task always re-runs by default, but it doesn't block cache reuse. Every custom task (`generateBomReport`, `validateStarter`, `generateSpringProvides`) reported `UP-TO-DATE`, dropping build time from 2 seconds to 1 second.

I also checked incremental file detection with the cache warm: adding `LateAdded.java` under `company-starter-web/src/main/java` triggered `@InputFiles` invalidation and failed `validateStarter` (exit code 1). Deleting that file and re-running `:company-starter-web:check --configuration-cache` reused the cache entry and returned `BUILD SUCCESSFUL` in 1 second.

## Trade-offs, limits, and differences from Spring Boot's buildSrc

Pick the level of build automation that matches your module count and team structure:

| Approach | Best fit | Pros | Trade-offs |
| :--- | :--- | :--- | :--- |
| **Manual `java-platform` + PR review** | 1 BOM, 1–3 starters | Zero plugin maintenance, low onboarding cost | Version docs and starter boundaries rely on human review |
| **In-repo `build-logic` plugins** | Monorepo with 10+ modules and 3+ starters | Single DSL for POM + docs, enforced in `check` | Team owns plugin code, tests, and Gradle upgrades |
| **Published Gradle plugins (separate repo)** | Multiple repositories sharing one platform | Centralized versioning and rollout across repos | Requires plugin release pipeline and upgrade coordination |

**When not to use this pattern**: If your team manages fewer than ten external libraries and only one or two starter modules, a custom `BomPlugin` and `StarterPlugin` add more code than they save. A plain `java-platform` module paired with a Gradle version catalog (`libs.versions.toml`) and a short PR checklist is easier to maintain.

Keep in mind where this minimal implementation stops compared to **Spring Boot's actual `buildSrc`**:
- **Spring Boot's `BomPlugin`** goes beyond `api` constraints. It injects Maven `<properties>` version entries via `pom.withXml`, supports importing external BOMs (`allowDependencies()`), and integrates upgrade policies (`upgrade.policy`) with Spring Boot's `bomr` automated upgrade tool.
- **Spring Boot's `StarterPlugin`** inspects the resolved dependency graph to block forbidden transitive artifacts such as `commons-logging`. The minimal `StarterPlugin` here checks declared `Configuration.getDependencies()` entries only; checking transitive graphs in a configuration-cache-safe way requires mapping an `ArtifactView` or `ResolvedComponentResult` into serializable task inputs.

## Production checklist and references

> Reading `Configuration.getDependencies()` inside a `@TaskAction` breaks Gradle's configuration cache. Convert dependency names into a `List<String>` through `project.provider(...)` during configuration, and annotate `ValidateStarterTask`'s source collection with both `@InputFiles` and `@PathSensitive(PathSensitivity.RELATIVE)` so added or removed files always trigger re-validation.
{: .prompt-warning }

Before adopting these plugins in a production repository, check the following:

- [ ] `BomExtension` updates `dependencies.getConstraints()` and `ListProperty<ManagedLibrary>` immediately without `afterEvaluate`.
- [ ] CI either diffs `managed-versions.md` or publishes it automatically so version docs never lag behind the BOM.
- [ ] `generateSpringProvides` filters out both `REGULAR_PLATFORM` and `ENFORCED_PLATFORM` dependencies from `META-INF/spring.provides`.
- [ ] Your base starter exposes an opt-out flag (`requireBaseStarter = false`) so it doesn't fail checking for itself.
- [ ] You run a two-pass `--configuration-cache` test covering cache store, reuse, and source-file addition/deletion.

{% linkpreview "https://docs.gradle.org/8.14.3/userguide/java_platform_plugin.html" %}
{% linkpreview "https://docs.gradle.org/8.14.3/userguide/configuration_cache.html" %}
{% linkpreview "https://github.com/spring-projects/spring-boot/tree/main/buildSrc" %}
