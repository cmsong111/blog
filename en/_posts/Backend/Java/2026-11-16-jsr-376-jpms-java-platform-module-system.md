---
title: "JSR-376 JPMS module boundaries, reflection, and jlink runtimes"
description: "How JSR-376 JPMS resolves module graphs, blocks deep reflection on JDK 17+, and trims Spring Boot Docker images with jdeps and jlink."
date: 2026-11-16 09:00:00 +0900
tags: [java, jsr, architecture, docker, performance]
alt_url: /posts/jsr-376-jpms-java-platform-module-system/
mermaid: true
chart: true
---

> JSR-376 (JPMS) verifies module dependencies at compile and startup time and enforces package-level encapsulation. This post covers `module-info.java` design, JDK 17+ strong encapsulation errors, and building smaller Spring Boot Docker runtimes with `jdeps` and `jlink`.

> The examples use **Java 21 LTS, Spring Boot 3.x, and a multi-stage Docker build**.
{: .prompt-info }

## 1. Why the classpath breaks down and what JSR-376 solves

Through Java 8, the JVM relied on a flat classpath model. That design worked well for small applications, but it created three structural problems once backend services and library ecosystems scaled up.

The first problem is JAR Hell. The classpath is just an ordered list of JAR files and directories. The JVM scans them left to right without verifying whether a JAR's own dependencies are present. If a required library is missing, the process still boots and only crashes later with `NoClassDefFoundError` when execution reaches that code path. Worse, if two versions of the same library land on the classpath, the first class found silently shadows the second. A build can pass locally and fail in production purely because the classpath order changed.

The second problem is weak encapsulation across packages. In classic Java, `public` means accessible from everywhere. If a library needs to call a helper class across two of its own internal packages (`internal` or `impl`), it has to mark that class `public`. Nothing stops external callers from importing it directly. The JDK itself suffered from the same flaw: frameworks and libraries depended heavily on internal classes like `sun.misc.Unsafe` and `com.sun.crypto.provider`, making every JDK upgrade painful to maintain.

The third problem is the monolithic runtime (`rt.jar`). Even a minimal HTTP service running inside a container had to ship Swing, AWT, CORBA, SQL, and XML parsers as one indivisible runtime. As containers and cloud-native deployments became standard, shipping unused subsystems meant larger container images, slower cold pulls, and a wider surface area for security patches.

Project Jigsaw delivered [JSR-376 (Java Platform Module System, JPMS)](/en/posts/jcp-jsr-jep-jakarta-ee-overview/) in Java 9 to address these three gaps through **reliable configuration**, **strong encapsulation**, and a **scalable platform**. The JDK itself was split into roughly 70 standard modules such as `java.base`, `java.sql`, and `java.net.http`. Applications and libraries can now declare explicit module boundaries as well.

In day-to-day backend work, though, you should separate two distinct choices: modularizing your application code with `module-info.java`, and trimming the JDK runtime with `jlink`. Most Spring Boot services don't need full application modularization, yet every team running Java 17 or 21 still runs into JDK strong encapsulation and can benefit from `jlink` custom runtimes.

## 2. Designing module graphs with module-info.java

In JPMS, a module groups related packages under a single boundary defined by `module-info.java` at the source root. Classic Java checked access with `public`, `protected`, package-private, and `private`. JPMS adds two gates in front of those modifiers: **readability** and **accessibility**. For module A to use a `public` type in module B, module A must read module B (`requires`), and module B must export the package containing that type (`exports`).

| Directive | Purpose | Enforced at | Practical guidance |
| :--- | :--- | :--- | :--- |
| `requires` | Declares a dependency so this module can read the target | Compile + runtime | `java.base` is implicitly required by every module |
| `requires transitive` | Re-exports readability of a dependency to downstream callers | Compile + runtime | Use only when the dependency's types appear in your public API |
| `requires static` | Required at compile time, optional at runtime | Compile mandatory / runtime optional | Useful for compile-time annotations or optional integrations |
| `exports` | Exposes `public` types in a package to other modules | Compile + runtime | Restrict with `exports ... to <module>` for internal consumers |
| `opens` | Permits deep reflection (`setAccessible(true)`) on a package | Runtime only | Narrow with `opens ... to <module>` for frameworks |
| `uses` / `provides ... with` | Connects service consumers and providers via `ServiceLoader` | Compile + runtime | Lets you expose implementations without exporting internal packages |

Splitting a payment module and an order module shows how these directives work together in practice.

```java
// payment-module/src/main/java/module-info.java
module com.example.payment {
    // Use transitive only because java.sql.Timestamp appears in public signatures
    requires transitive java.sql;
    // Allow optional metrics integration without requiring it at runtime
    requires static io.micrometer.core;

    exports com.example.payment.api;
    exports com.example.payment.spi;

    // Expose TossPgClient via ServiceLoader while keeping the internal package hidden
    provides com.example.payment.spi.PgClient
        with com.example.payment.internal.TossPgClient;
}
```

```java
// order-module/src/main/java/module-info.java
module com.example.order {
    requires com.example.payment;
    requires spring.context;

    exports com.example.order.service;

    // Open only the entity package to frameworks that need deep reflection
    opens com.example.order.domain to spring.core, org.hibernate.orm.core;

    uses com.example.payment.spi.PgClient;
}
```

Look closely at `com.example.payment`: it never exports `com.example.payment.internal`. Even if `TossPgClient` is declared `public`, downstream modules can't import or instantiate it directly. They have to obtain it through `ServiceLoader.load(PgClient.class)` using the SPI contract. You can also declare an `open module` to allow reflection across every package in the module, but qualified `opens ... to` keeps the exposure scoped to the exact framework modules that need it.

```mermaid
flowchart TD
    Order["com.example.order"] -->|"requires"| Payment["com.example.payment"]
    Payment -->|"requires transitive"| Sql["java.sql"]
    Order -.->|"transitive readability"| Sql
    Order -->|"opens (reflection)"| Framework["spring.core / hibernate"]
    Payment -->|"provides ... with"| SPI["PgClient SPI"]
    Order -->|"uses (ServiceLoader)"| SPI
```

Be conservative with `requires transitive`. Overusing it leaks implementation details up the dependency tree and couples callers to libraries they never chose. Reserve it for cases where a dependency's type shows up in your exported method parameters, return types, or class hierarchy. Keep internal dependencies behind plain `requires` so you can swap implementations later without breaking consumers.

## 3. Classpath vs. modulepath resolution and module types

To preserve backward compatibility, the JVM supports both `--class-path` (`-cp`) and `--module-path` (`-p`). Where you place a JAR changes how the JVM resolves dependencies and how strictly it validates the startup graph.

When you launch with `--module-path`, `ModuleFinder`, `Configuration`, and `ModuleLayer` resolve and validate the full module graph before `main()` runs. If a required module is missing, if two modules form a dependency cycle, or if two named modules contain the same package, the JVM aborts startup immediately. Configuration errors surface at boot instead of waiting for a rare request path in production.

| Module type | Placement and condition | What it can read | What it exposes | Practical risk |
| :--- | :--- | :--- | :--- | :--- |
| **Explicit Named Module** | On `--module-path` with `module-info.class` | Only modules declared via `requires` | Only packages declared in `exports` or `opens` | Fails immediately on Split Package |
| **Automatic Module** | On `--module-path` without `module-info.class` | All named modules and the unnamed module | Automatically exports and opens all packages | Filename-derived name can break later |
| **Unnamed Module** | Anything placed on `--class-path` | All named modules and other classpath classes | Exports all packages, but named modules can't read it | Classic Java 8 behavior; silent shadowing |

During migrations, **Unnamed Modules** and **Automatic Modules** cause most of the surprises. Every JAR on `--class-path` belongs to a single Unnamed Module. The Unnamed Module can read every exported package from the module path, but an Explicit Named Module can't declare `requires` on the Unnamed Module. That means once you turn your application into a Named Module, its direct dependencies also have to move onto `--module-path`.

When a legacy JAR without `module-info.class` lands on `--module-path`, the JVM promotes it to an **Automatic Module**. If the JAR's `META-INF/MANIFEST.MF` defines an `Automatic-Module-Name` entry, the JVM uses that stable name. Otherwise, it derives a name by stripping version numbers and replacing hyphens in the filename—turning `my-legacy-utils-1.4.2.jar` into `my.legacy.utils`. If the library author later adds a real `module-info.java` with a different name, every downstream build referencing the inferred name breaks. If you publish a shared library, setting `Automatic-Module-Name` in `MANIFEST.MF` is a low-cost way to lock down your module name even before writing `module-info.java`.

The other frequent migration blocker is a **Split Package**. If two separate Named Modules contain classes in the same package (for example, `com.example.common`), the JVM rejects startup with `LayerInstantiationException`—even if neither module exports that package. A classic example from Java 9+ upgrades was `javax.annotation`, which existed in both JDK modules and third-party artifacts like `jsr305` and `javax.annotation-api`. The classpath silently shadows duplicate packages, while the module path refuses to boot until you eliminate the overlap.

## 4. Strong encapsulation on JDK 17+ and InaccessibleObjectException

Even if you keep your entire application on `--class-path` with zero `module-info.java` files, upgrading to Java 17 or 21 still exposes you to JPMS through **strong encapsulation** of the JDK itself.

From Java 9 through Java 15, the JVM defaulted to `--illegal-access=permit`. Code in the Unnamed Module could still reach into JDK internals via reflection while printing a warning. Java 16 (JEP 396) flipped the default to `deny`, and Java 17 (JEP 403) removed `--illegal-access` altogether. Attempting deep reflection (`Field.setAccessible(true)`) against an internal JDK package—or any named module package that is exported but not opened—now throws `InaccessibleObjectException` immediately.

```text
java.lang.reflect.InaccessibleObjectException: Unable to make field private final byte[] java.lang.String.value accessible: module java.base does not "opens java.lang" to unnamed module @5e265ba4
    at java.base/java.lang.reflect.AccessibleObject.throwInaccessibleObjectException(AccessibleObject.java:391)
    at java.base/java.lang.reflect.AccessibleObject.checkCanSetAccessible(AccessibleObject.java:367)
    at java.base/java.lang.reflect.Field.checkCanSetAccessible(Field.java:183)
    at java.base/java.lang.reflect.Field.setAccessible(Field.java:177)
```

In production upgrades, this failure almost always comes from serialization, proxying, or test tooling. Older versions of Gson, Kryo, or XStream often reflect into private fields of `java.time.LocalDate` or unmodifiable collections. Older Mockito, ByteBuddy, or CGLIB versions call protected methods like `ClassLoader.defineClass`. Spring Boot 3.x, Hibernate 6, and recent Jackson releases have moved to supported APIs like `MethodHandles.Lookup`, but a single aging internal library or vendor SDK is enough to trigger the crash.

```mermaid
flowchart TD
    Boot["JVM startup (ModuleLayer check)"] --> Split{"Same package in two Named Modules?"}
    Split -->|"Yes"| ErrSplit["LayerInstantiationException (boot fails)"]
    Split -->|"No"| Reflect{"Runtime setAccessible(true) call?"}
    Reflect -->|"Only exports declared"| ErrOpen["InaccessibleObjectException"]
    Reflect -->|"opens or --add-opens granted"| Pass["Deep reflection succeeds"]
```

When you need to unblock an upgrade while waiting for a library fix, the JVM provides two targeted escape hatches:

- `--add-opens <module>/<package>=<target>`: Grants deep reflective access to non-public members at runtime. Use `ALL-UNNAMED` as the target for classpath applications.
- `--add-exports <module>/<package>=<target>`: Exposes `public` types in an unexported package at compile time and runtime.

```bash
# Temporary workaround for a legacy serializer reflecting into java.time internals
java --add-opens java.base/java.time=ALL-UNNAMED -jar app.jar
```

Treat `--add-opens` as **temporary compatibility debt**, not a permanent fix. If you keep piling flags like `--add-opens java.base/java.lang=ALL-UNNAMED` and `java.base/java.util=ALL-UNNAMED` into your startup script, you lose track of which dependency needed them, and your app stays fragile whenever a future LTS changes internal JDK fields. Document the exact offending library and target upgrade version beside every flag, then delete the flag as soon as the dependency is updated.

## 5. Trimming Spring Boot Docker images with jdeps and jlink

The highest-return use of JPMS for most backend teams isn't modularizing application code—it's pairing **`jdeps`** and **`jlink`** to build a custom JRE for Docker. You can keep deploying a standard classpath-based Spring Boot Fat JAR while stripping the container runtime down to only the JDK modules your service actually uses. Combined with [Docker multi-stage builds](/en/posts/docker-image-multistage-build/), this removes both build tools and unused JDK subsystems from your production image.

One detail trips people up with Spring Boot 3.x Fat JARs: dependencies are nested inside `BOOT-INF/lib/*.jar`. If you point `jdeps` directly at `app.jar`, it won't inspect those nested JARs accurately. You need to unpack the archive in the builder stage and pass `--class-path 'unpacked/BOOT-INF/lib/*'` so `jdeps` sees the full dependency tree.

```dockerfile
# Dockerfile (Java 21 LTS + Spring Boot 3.x multi-stage jlink build)
FROM eclipse-temurin:21-jdk-jammy AS builder
WORKDIR /workspace

COPY build/libs/app.jar app.jar

# 1. Unpack the Spring Boot Fat JAR so jdeps can inspect nested libraries
RUN mkdir -p unpacked && (cd unpacked && jar -xf ../app.jar)

# 2. Compute the required JDK module list
RUN jdeps --ignore-missing-deps -q \
    --recursive \
    --multi-release 21 \
    --print-module-deps \
    --class-path 'unpacked/BOOT-INF/lib/*' \
    app.jar > deps.info

# 3. Assemble a minimal custom JRE (explicitly add dynamic TLS and charset modules)
RUN jlink \
    --add-modules "$(cat deps.info),jdk.crypto.ec,jdk.charsets" \
    --strip-debug \
    --no-man-pages \
    --no-header-files \
    --compress=zip-6 \
    --output /custom-jre

# 4. Copy only the custom JRE and application into a slim base image
FROM debian:bookworm-slim
ENV JAVA_HOME=/opt/java/openjdk
ENV PATH="${JAVA_HOME}/bin:${PATH}"

COPY --from=builder /custom-jre "${JAVA_HOME}"
COPY --from=builder /workspace/app.jar /app/app.jar

WORKDIR /app
EXPOSE 8080
ENTRYPOINT ["java", "-jar", "/app/app.jar"]
```

A few flags in this Dockerfile matter for Java 21. `--multi-release 21` tells `jdeps` to read the Java 21 bytecode entries inside Multi-Release JARs such as Jackson or Log4j. In Java 21, `jlink` uses `--compress=zip-6` (`zip-0` through `zip-9`) instead of the deprecated `--compress=2` flag. `--strip-debug` shrinks the image further by stripping debug attributes, though you should verify whether your production stack traces or profiler require line-number tables before enabling it.

For a typical Spring Boot 3.x web service, the image size drop looks roughly like this (exact numbers vary by base OS packages and dependency count):

| Image configuration | Approximate size | Characteristics |
| :--- | :--- | :--- |
| `eclipse-temurin:21-jdk-jammy` | ~430 MB | Full JDK including `javac` and dev tools (avoid in production) |
| `eclipse-temurin:21-jre-jammy` | ~270 MB | Complete standard JRE with many unused modules |
| `debian:bookworm-slim` + `jlink` JRE | **~120–140 MB** | Only required JDK modules; faster pulls and smaller attack surface |

```json
{
  "type": "bar",
  "data": {
    "labels": [
      "eclipse-temurin:21-jdk-jammy",
      "eclipse-temurin:21-jre-jammy",
      "debian:bookworm-slim + jlink JRE"
    ],
    "datasets": [
      {
        "label": "Runtime image size (MB)",
        "data": [430, 270, 130]
      }
    ]
  },
  "options": {
    "indexAxis": "y",
    "plugins": {
      "title": {
        "display": true,
        "text": "Approximate Java 21 container image sizes (MB)"
      },
      "legend": {
        "display": false
      }
    },
    "scales": {
      "x": {
        "beginAtZero": true,
        "title": {
          "display": true,
          "text": "Approximate size (MB)"
        }
      }
    }
  }
}
```
{: .chart-js }

Cutting the runtime image by more than half speeds up container pulls during autoscaling and removes unused JDK modules from vulnerability scanners like Trivy.

## 6. When to adopt JPMS in Spring Boot—and when to skip it

After learning JPMS, the natural question is whether to add `module-info.java` to your Spring Boot backend. For most business applications, **skipping full JPMS in application code is the better engineering trade-off.**

Spring Boot leans heavily on classpath scanning, reflective dependency injection, and runtime proxy generation (CGLIB and ByteBuddy). Across dozens or hundreds of transitive dependencies, a single Split Package or an unmaintained JAR without `Automatic-Module-Name` can stall your build. Maintaining explicit `opens ... to spring.core, spring.beans, org.hibernate.orm.core, com.fasterxml.jackson.databind` declarations for every configuration, entity, and DTO package also adds friction that rarely pays back in a single-team service.

| Approach | Best fit | Strengths | Trade-offs and limits |
| :--- | :--- | :--- | :--- |
| **Classpath + `jlink` custom JRE** | Most Spring Boot APIs, web apps, and batch jobs | Full ecosystem compatibility with immediate image size savings | No JVM-enforced encapsulation between internal app packages |
| **Gradle multi-module + ArchUnit / Spring Modulith** | Medium-to-large backend services needing strict domain boundaries | Clean compile-time separation and CI-tested architecture rules without reflection friction | Enforced by build and tests rather than the JVM module layer |
| **Full JPMS (`module-info.java`)** | Published SDKs, shared libraries, CLI tools, desktop apps | Strict compile- and runtime encapsulation, `ServiceLoader` plugins, native `jlink` integration | High maintenance cost for Split Packages and `opens` rules |

Know clearly **when not to use `module-info.java`**. First, avoid it in standard Spring Boot microservices that pull in many starters and internal legacy libraries. If your goal is enforcing domain boundaries, separate modules as Gradle subprojects using `implementation` vs. `api` dependencies, and add ArchUnit or Spring Modulith tests in CI. You get fast feedback without fighting the module path. Second, if you write Spring services in Kotlin, compiler plugins (`all-open`, `no-arg`) and KSP/KAPT code generation add extra friction on the module path, making Gradle boundaries and test-enforced rules much cleaner.

On the other hand, **full JPMS shines in specific scenarios**. If you maintain a shared SDK or client library consumed by multiple teams or external users, `module-info.java` gives you real protection against callers depending on internal classes. Even if you aren't ready to write `module-info.java`, adding `Automatic-Module-Name` to `MANIFEST.MF` and keeping packages free of overlaps makes your library safe for modular consumers. Standalone CLI tools and desktop applications packaged with `jlink` or `jpackage` are another strong fit where JPMS works cleanly from end to end.

## 7. Operational pitfalls and a pre-release checklist

Custom `jlink` runtimes and JPMS flags have a common failure mode: unit tests pass on a full local JDK, and the container crashes only in staging or production.

The biggest culprit is **dynamic modules missed by static `jdeps` analysis**. Because `jdeps` only inspects bytecode references, it misses modules loaded at runtime via `ServiceLoader`, reflection, or JVM agents. Watch closely for these five modules:

- `jdk.crypto.ec`: Required for elliptic-curve TLS/HTTPS handshakes. Missing it causes `SSLHandshakeException` or `NoSuchAlgorithmException` on outbound HTTPS requests.
- `jdk.charsets`: Provides non-default character encodings such as `EUC-KR`, `MS949`, and `Shift_JIS`. Omitting it triggers `UnsupportedCharsetException` when reading legacy files or external payloads.
- `java.instrument`: Required whenever you attach a Java APM agent (`-javaagent`) such as OpenTelemetry, Datadog, or Pinpoint.
- `jdk.management` / `jdk.management.agent`: Needed for JMX metrics and remote diagnostic tools.
- `jdk.localedata`: Needed when formatting dates, numbers, or currencies outside the default US English locale.

Right after building a custom JRE image, inspect what actually landed inside the container and scan your JAR for JDK internal usage before upgrading LTS versions:

```bash
# 1. Verify the exact JDK modules bundled in your custom JRE container
docker run --rm my-app:latest java --list-modules

# 2. Scan application and dependency JARs for JDK internal API usage before upgrading
jdeps --jdk-internals --multi-release 21 --class-path 'unpacked/BOOT-INF/lib/*' app.jar
```

Running `jdeps --jdk-internals` ahead of a Java 17 or 21 migration surfaces libraries calling encapsulated `sun.*` APIs before they crash with `InaccessibleObjectException` in production.

> After introducing a `jlink` custom JRE, run end-to-end verification in staging under production-like conditions: outbound HTTPS calls, database connection pool startup, non-UTF-8 character encodings, APM `-javaagent` attachment, and JMX or Actuator metrics.
{: .prompt-warning }

Before shipping JPMS changes or a custom JRE to production, run through this checklist:

- [ ] **Separate the goal**: Decide upfront whether you need application modularization (`module-info.java`) or only a trimmed runtime (`jdeps` + `jlink`).
- [ ] **Audit internal APIs early**: Run `jdeps --jdk-internals` before LTS upgrades, and track every temporary `--add-opens` flag with the owning library and planned removal version.
- [ ] **Add dynamic modules explicitly**: Include `jdk.crypto.ec`, `jdk.charsets`, `java.instrument`, or `jdk.localedata` as needed, and confirm with `java --list-modules`.
- [ ] **Protect shared libraries**: Set `Automatic-Module-Name` in `MANIFEST.MF` and verify there are no Split Packages across artifacts.
- [ ] **Validate in staging**: Test real TLS handshakes, JDBC driver loading, character encodings, and APM agents inside the final custom JRE container.

### References

{% linkpreview "https://openjdk.org/projects/jigsaw/spec/" %}

{% linkpreview "https://openjdk.org/jeps/403" %}

{% linkpreview "https://docs.oracle.com/en/java/javase/21/docs/specs/man/jlink.html" %}
