---
title: "JSR 269 annotation processing with javac, Lombok, and KSP"
description: "Trace javac annotation-processing rounds, build a JSR 269 processor, compare MapStruct and Lombok internals, and tune Gradle incremental builds and Kotlin KSP."
date: 2026-11-11 09:00:00 +0900
tags: [java, jsr, gradle, kotlin, build-tools]
alt_url: /posts/jsr-269-pluggable-annotation-processing/
mermaid: true
---

> JSR 269 embeds pluggable annotation processing directly into `javac` through a multi-round compile loop. This guide traces that round model, compares standard source generation in MapStruct and QueryDSL against Lombok's internal AST edits, and covers Gradle incremental compilation and the move from Kotlin KAPT to KSP.

> The examples and compiler behavior below target **Java 17–25 `javac`, Gradle 8.x, and Kotlin KSP 2.x**.
{: .prompt-info }

## 1. Why Java needed compile-time annotation processing

Most Spring Boot services pull in MapStruct, QueryDSL, or Lombok early in their lifecycle to remove repetitive DTO mapping, query metamodel boilerplate, and immutable value-object plumbing. All three libraries solve the same underlying problem: **runtime reflection is slow to initialize and fails too late**.

Reflection-based mappers and proxy generators scan the classpath at startup, query `Method` and `Field` metadata, and wire dynamic call paths on the fly. That approach feels convenient in a small demo, but once an application grows past a few hundred entities and DTOs, startup time climbs and Metaspace pressure increases. The worse failure mode is delayed feedback. If someone renames a field on an entity and forgets to update a reflective mapper, the project still compiles and passes unrelated tests. The failure only surfaces in production as an `IllegalArgumentException`, `NoSuchFieldException`, or a silent `null` field when real traffic hits that code path. Teams targeting GraalVM Native Image or Spring AOT pay an extra maintenance tax as well, because static reachability analysis cannot trace reflective lookups without hand-maintained reflection hints.

Compile-time code generation shifts that entire class of errors back to the build. When the compiler generates ordinary `.java` implementation files alongside your hand-written code, a broken field mapping fails the build immediately. At runtime, the JVM executes plain method calls with zero reflection overhead, and the JIT compiler can inline those calls just like hand-written Java.

Java 5 introduced a standalone CLI tool called `apt` (Annotation Processing Tool) for this purpose. However, `apt` ran outside `javac` and exposed Sun-specific `com.sun.mirror` packages, which made build integration and IDE support fragile across vendors. Java 6 replaced `apt` with **JSR 269 (Pluggable Annotation Processing API)**, folding annotation processing directly into `javac` through standard `javax.annotation.processing` and `javax.lang.model` packages. JSR 269 rests on one strict design rule: **processors inspect existing source elements through a read-only model and may only emit brand-new files**. That single constraint explains why MapStruct and Lombok ended up with completely different internal architectures.

## 2. Inside the javac compile pipeline and processing rounds

To debug missing generated classes or circular processor issues, you need a clear picture of where JSR 269 sits inside `javac`. The Java compiler does not run annotation processors in a single linear pass. Instead, it runs a **multi-round loop** that repeats parsing and symbol entry whenever a processor writes new source code.

```mermaid
flowchart TD
    S["Java source files (.java)"] --> P["1. Parse (syntax tree / AST)"]
    P --> E["2. Enter (symbol table registration)"]
    E --> AP["3. Annotation Processing (JSR 269 round)"]
    AP -->|"New .java files created (next round)"| P
    AP -->|"No new files (final round complete)"| AN["4. Analyze (type & flow checks)"]
    AN --> G["5. Generate (.class bytecode)"]
```

When compilation starts, `javac` parses your input `.java` files into an Abstract Syntax Tree (`Parse`) and registers class, method, and field declarations in its symbol table (`Enter`). It then starts Round 1 and invokes every discovered processor whose supported annotation types match the declarations in that round. If any processor calls `Filer.createSourceFile()` to generate `OrderMapperImpl.java`, `javac` does not proceed to bytecode generation. It feeds the newly generated file back through `Parse` and `Enter`, then triggers Round 2.

This round loop allows processors to chain naturally. Suppose Processor A generates a class in Round 1 and annotates that generated class with `@AutoService` or a framework marker. In Round 2, Processor B sees the generated type as a normal input element and emits its own follow-up files or service descriptors.

Once a round completes without any processor generating new source or class files, `javac` runs one last **final round** where `RoundEnvironment.processingOver()` returns `true`. The final round exists for cleanup, releasing internal buffers, or reporting deferred errors for types that never resolved in earlier rounds. You must not generate new source files when `processingOver()` is `true`: those files would never pass through a subsequent processing round, so `javac` rejects the call with a `FilerException` or a compiler warning. Always guard the top of `process()` with an explicit `processingOver()` check.

The `boolean` return value of `process()` is another common source of subtle bugs. Returning `true` tells `javac` that your processor **claimed** its declared annotation types, preventing later processors in the same round from seeing them. Returning `false` leaves those annotations unclaimed so other processors can inspect them too. If your processor reads shared annotations such as `@Entity` or `@Deprecated`, always return `false` so you do not starve other tools on the processor path.

> **JDK 23 disabled implicit annotation processing by default**: After warning via `-Xlint:options` in JDK 21, JDK 23 (JDK-8321314) stopped automatically running processors found on the regular `-classpath`. Unless you explicitly pass `-processor`, `-processorpath`, or `-proc:full`, `javac` skips annotation processing altogether. Gradle's `annotationProcessor` configuration already separates `-processorpath`, so standard Gradle builds keep working. Legacy scripts or Maven setups that placed processor JARs only on `compileOnly` or the main classpath will silently stop generating code on JDK 23+.
{: .prompt-warning }

## 3. Core JSR 269 APIs and building a custom processor

JSR 269 divides its API into two packages: `javax.annotation.processing` controls processor lifecycle and file output, while `javax.lang.model` exposes a read-only view of declarations and types. Right after `javac` instantiates a processor, it calls `init(ProcessingEnvironment)`. That environment hands you four core utilities:

- `Filer`: Creates new `.java` source files, `.class` files, or resource files under the compiler's output directory. Never write generated files directly with `java.io.File` or `Files.writeString()`, because doing so bypasses `javac` round tracking and breaks Gradle's incremental build model.
- `Messager`: Emits `NOTE`, `WARNING`, and `ERROR` diagnostics. Passing the offending `Element` as the third argument lets both the build log and your IDE jump directly to the exact file and line.
- `Elements` and `Types`: Provide symbol and type-system utilities such as package lookup, annotation mirror inspection, and assignability checks (`isAssignable`). Keep the boundary between `Element` and `TypeMirror` clear: an `Element` represents a declared program construct (a class, field, or method declaration), whereas a `TypeMirror` represents a concrete type use with resolved type arguments (such as `List<String>`).

To see how these pieces fit together, let's build a minimal processor that reads a `@GenerateMetadata` annotation and emits a companion constants class. Because the annotation only matters at compile time, it uses `RetentionPolicy.SOURCE`.

```java
// processor/src/main/java/com/example/apt/GenerateMetadata.java
package com.example.apt;

import java.lang.annotation.ElementType;
import java.lang.annotation.Retention;
import java.lang.annotation.RetentionPolicy;
import java.lang.annotation.Target;

@Target(ElementType.TYPE)
@Retention(RetentionPolicy.SOURCE)
public @interface GenerateMetadata {
}
```

Next, extend `AbstractProcessor`. Pay close attention to three details below: the `roundEnv.processingOver()` guard, validating `ElementKind.CLASS` before casting, and passing `typeElement` as the originating element to `Filer.createSourceFile()`. That originating element is what allows Gradle to map generated outputs back to their input source files during incremental compilation.

```java
// processor/src/main/java/com/example/apt/MetadataProcessor.java
package com.example.apt;

import java.io.IOException;
import java.io.Writer;
import java.util.Set;
import javax.annotation.processing.AbstractProcessor;
import javax.annotation.processing.Filer;
import javax.annotation.processing.Messager;
import javax.annotation.processing.RoundEnvironment;
import javax.annotation.processing.SupportedAnnotationTypes;
import javax.lang.model.SourceVersion;
import javax.lang.model.element.Element;
import javax.lang.model.element.ElementKind;
import javax.lang.model.element.TypeElement;
import javax.tools.Diagnostic;
import javax.tools.JavaFileObject;

@SupportedAnnotationTypes("com.example.apt.GenerateMetadata")
public class MetadataProcessor extends AbstractProcessor {

    @Override
    public SourceVersion getSupportedSourceVersion() {
        return SourceVersion.latestSupported();
    }

    @Override
    public boolean process(Set<? extends TypeElement> annotations, RoundEnvironment roundEnv) {
        if (roundEnv.processingOver() || annotations.isEmpty()) {
            return false;
        }

        Filer filer = processingEnv.getFiler();
        Messager messager = processingEnv.getMessager();

        for (Element element : roundEnv.getElementsAnnotatedWith(GenerateMetadata.class)) {
            if (element.getKind() != ElementKind.CLASS) {
                messager.printMessage(
                        Diagnostic.Kind.ERROR,
                        "@GenerateMetadata can only be declared on a class.",
                        element
                );
                continue;
            }

            TypeElement typeElement = (TypeElement) element;
            String packageName = processingEnv.getElementUtils()
                    .getPackageOf(typeElement)
                    .getQualifiedName()
                    .toString();
            String className = typeElement.getSimpleName().toString();
            String generatedName = className + "Metadata";
            String qualifiedName = packageName.isEmpty()
                    ? generatedName
                    : packageName + "." + generatedName;

            try {
                // Pass typeElement as the originating element so Gradle can track incremental outputs.
                JavaFileObject file = filer.createSourceFile(qualifiedName, typeElement);
                try (Writer writer = file.openWriter()) {
                    if (!packageName.isEmpty()) {
                        writer.write("package " + packageName + ";\n\n");
                    }
                    writer.write("public final class " + generatedName + " {\n");
                    writer.write("    public static final String TARGET = \"" + className + "\";\n");
                    writer.write("}\n");
                }
            } catch (IOException e) {
                messager.printMessage(
                        Diagnostic.Kind.ERROR,
                        "Failed to generate metadata source: " + e.getMessage(),
                        element
                );
            }
        }
        return true;
    }
}
```

Hardcoding `@SupportedSourceVersion(SourceVersion.RELEASE_21)` causes `javac` to emit noisy `Supported source version 'RELEASE_21' less than -source '25'` warnings every time you upgrade your JDK. Overriding `getSupportedSourceVersion()` to return `SourceVersion.latestSupported()` avoids that churn while keeping the processor portable across LTS releases.

Writing the class alone does not make `javac` run it. Register the processor's fully qualified class name using Java's Service Provider Interface (SPI) descriptor under `META-INF/services/`. In larger codebases, many teams annotate the processor with Google's `@AutoService(Processor.class)` so this descriptor stays in sync automatically.

```text
// processor/src/main/resources/META-INF/services/javax.annotation.processing.Processor
com.example.apt.MetadataProcessor
```

In the consuming Gradle module, keep the annotation available to the compiler via `compileOnly` and wire the processor itself to `annotationProcessor`. Separating those two configurations prevents code-generation dependencies such as JavaPoet from leaking into your runtime application JAR.

```kotlin
// app/build.gradle.kts
dependencies {
    compileOnly(project(":processor"))
    annotationProcessor(project(":processor"))
}

tasks.withType<JavaCompile>().configureEach {
    // Enable these flags when diagnosing whether a processor loaded and how many rounds ran.
    // options.compilerArgs.addAll(listOf("-XprintRounds", "-XprintProcessorInfo"))
}
```

After `./gradlew :app:compileJava`, inspect `app/build/generated/sources/annotationProcessor/java/main/` to read the emitted `.java` files directly. If an expected class never appears, pass `-XprintRounds` and `-XprintProcessorInfo` to `javac` before debugging application code. Those two flags immediately show which processors `javac` discovered, which annotations each round saw, and whether your processor ran at all.

## 4. Standard source generation vs Lombok AST modification

On the surface, MapStruct, QueryDSL, and Lombok all remove boilerplate during compilation. Under the hood, they split into two fundamentally different architectures: **standard new-file generation** versus **non-standard in-place AST mutation**.

```mermaid
flowchart TD
    SRC["Source files (Order.java / OrderMapper.java)"] --> STD["Standard JSR 269 (MapStruct / QueryDSL)"]
    SRC --> LOM["Internal AST mutation (Lombok)"]
    STD --> FILER["Call Filer.createSourceFile"]
    FILER --> NEW["Emit new .java (OrderMapperImpl / QOrder)"]
    LOM --> JCT["Unwrap javac JCTree and TreeMaker"]
    JCT --> MUT["Inject getters and builders into original AST"]
```

**MapStruct** and **QueryDSL** follow the JSR 269 contract strictly. MapStruct reads an `@Mapper` interface and emits a brand-new `OrderMapperImpl.java` file through `Filer`. QueryDSL reads a JPA `@Entity` class and emits a separate `QOrder.java` metamodel. Because neither tool modifies your original source file, you can open the generated `.java` file in your IDE, set breakpoints inside a generated mapper, and step through every line in the debugger. IDEs need no custom plugin to understand the output—recognizing Gradle's generated-sources directory is enough.

**Lombok** solves a problem JSR 269 intentionally refuses to allow. `@Getter`, `@Setter`, and `@Builder` do not create a companion class; they must inject methods and constructors **directly into the annotated `Order.java` class itself**. Because `javax.lang.model` is strictly read-only, Lombok uses JSR 269's `Processor` interface only as an entry point to get loaded by `javac`. Once inside the compiler process, Lombok unwraps `ProcessingEnvironment` into `com.sun.tools.javac.processing.JavacProcessingEnvironment` and reaches into `jdk.compiler` internals (`com.sun.tools.javac.tree.JCTree`, `TreeMaker`, and `JavacTrees`) to mutate the in-memory AST directly. After [JPMS strong encapsulation](/en/posts/jsr-376-jpms-java-platform-module-system/) locked down internal JDK packages starting in Java 9 and tightened them further in Java 16+, Lombok had to rely on `sun.misc.Unsafe` and internal module-opening tricks just to keep accessing those compiler classes.

That architectural split produces a clear set of operational trade-offs:

| Dimension | Standard JSR 269 (MapStruct, QueryDSL) | Non-standard AST mutation (Lombok) |
| :--- | :--- | :--- |
| **Compiler mechanism** | Generates new `.java` files through `Filer` | Mutates `javac`'s internal `JCTree` AST in memory |
| **Inspection and debugging** | Plain `.java` source under `build/generated/...` | No generated `.java` file (requires decompiling or delombok) |
| **IDE support** | Works via standard generated-sources indexing | Requires a dedicated IDE plugin (such as IntelliJ Lombok Plugin) |
| **JDK upgrade risk** | Low; relies only on public `java.compiler` APIs | High; breaks whenever `javac` refactors internal AST classes |
| **JPMS encapsulation impact** | None | Ongoing maintenance to bypass `jdk.compiler` module boundaries |

When teams upgrade from JDK 17 to JDK 21 or 25, a stale Lombok version is frequently the very first thing that breaks the build. Internal compiler changes—such as `NoSuchFieldError` on refactored `JCTree` fields or `TypeTag` renames—halt compilation until Lombok releases a compatible patch. Combining **Lombok and MapStruct on the same classes** adds an ordering dependency as well. MapStruct needs to read the getters and setters that Lombok injects into the AST. Without `org.projectlombok:lombok-mapstruct-binding` on your `annotationProcessor` path, MapStruct may not see Lombok-generated accessors and can quietly generate a mapper that leaves target fields `null`.

Knowing **when not to use Lombok or annotation processors** saves just as much effort. For immutable DTOs, API request/response payloads, and value objects on Java 16+, Java `record` gives you canonical constructors, accessors, `equals`, `hashCode`, and `toString` as a first-class language feature with zero compiler hacks and zero IDE plugins. MapStruct already maps `record` types cleanly. Likewise, if a mapper only copies two or three fields, a plain static factory method (`OrderResponse.from(order)`) compiles faster and reads more directly than wiring another processor into your build.

## 5. Gradle incremental compilation: isolating vs aggregating processors

In multi-module Gradle repositories, adding a single annotation processor often causes an unexpected build slowdown: editing one Java file suddenly triggers a full recompilation of the entire module. This happens whenever Gradle cannot prove which generated files depend on which input sources.

For ordinary Java files, Gradle tracks class-to-class dependencies from compiled bytecode. Annotation processors break that graph because a processor can inspect arbitrary annotated types and generate files Gradle cannot predict ahead of time. To stay correct, **Gradle disables incremental Java compilation for the entire module** whenever even one processor on the path fails to declare its incrementality model.

To keep incremental builds working, processor authors declare each processor as either **`isolating`** or **`aggregating`** in `META-INF/gradle/incremental.annotation.processors` (or dynamically via `getSupportedOptions()`):

```text
// processor/src/main/resources/META-INF/gradle/incremental.annotation.processors
com.example.apt.MetadataProcessor,isolating
```

Choosing the right category directly determines how much work Gradle repeats on every edit:

| Category | `isolating` processor | `aggregating` processor | Undeclared (non-incremental) |
| :--- | :--- | :--- | :--- |
| **Input → output mapping** | 1 originating type → 0 or more generated files | N input types → 1 or more combined files | Unknown to Gradle |
| **`originatingElements` rule** | Must pass **exactly 1** originating element to `Filer` | Pass all contributing elements (or omit) | Unconstrained |
| **Cost of editing 1 file** | Reprocesses only the changed file and its generated output | Reprocesses all annotated inputs for the aggregate output | **Full module recompilation** |
| **Typical examples** | MapStruct mappers, QueryDSL `Q` types, `MetadataProcessor` | `@AutoService`, Dagger/Hilt root components, route registries | Legacy custom processors |

An **`isolating` processor** delivers the fastest feedback loop. Because each generated file depends on exactly one annotated source type (`Order.java` → `OrderMetadata.java`), editing `Order.java` lets Gradle reprocess only `Order` and its direct dependents while reusing cached `.class` files for the rest of the module. The contract is strict: if an `isolating` processor omits `originatingElement`, passes more than one element, or reads annotations from unrelated types, Gradle either falls back to full compilation or serves stale outputs.

An **`aggregating` processor** collects multiple annotated types across a module to produce a shared artifact, such as a service registry, a router table, or a `META-INF/services` descriptor. Editing an annotated class forces Gradle to reprocess the aggregated inputs, which is slower than `isolating`, but still avoids recompiling unrelated business classes across the module.

You can verify whether your Gradle build is actually running incrementally—or silently falling back because of a single non-incremental processor—with one command:

```bash
./gradlew :app:compileJava --info | grep -i "incremental"
```

If the output prints `Full recompilation is required because 'com.example.LegacyProcessor' is not incremental.`, you have found the exact bottleneck. Whenever you write an internal annotation processor for a shared platform module, design it as `isolating` by default and treat incremental-fallback warnings as a CI check.

## 6. Moving from KAPT to KSP in Kotlin builds

When a backend team adopts Kotlin—or runs mixed Java and Kotlin modules—standard JSR 269 processors hit a hard architectural boundary. **JSR 269 only speaks `javac`'s AST and `javax.lang.model`, so it cannot read `.kt` files directly.**

Early Kotlin builds bridged that gap with **KAPT (Kotlin Annotation Processing Tool)**. KAPT inserts a **Java stub generation phase** in front of `javac`: `kotlinc` parses every Kotlin file, strips method bodies, and emits synthetic `.java` stub files. Next, `javac` runs standard JSR 269 processors against those stubs. Finally, `kotlinc` compiles both the original Kotlin sources and the newly generated Java files together.

```mermaid
flowchart TD
    KT["Kotlin sources (.kt)"] --> KAPT["KAPT: generate Java stubs (.java)"]
    KAPT --> JAVAC["javac: run JSR 269 processors"]
    JAVAC --> OUT1["Compile generated Java + Kotlin"]

    KT --> KSP["KSP: inspect Kotlin symbols directly"]
    KSP --> OUT2["Emit .kt/.java + final compile"]
```

KAPT let Kotlin projects reuse existing Java libraries like MapStruct and QueryDSL right away, but it carries two heavy costs. First, **build times climb sharply** because the toolchain parses and resolves the codebase twice—once in `kotlinc` to emit Java stubs, and again in `javac` to build symbol tables for those stubs. Second, **Kotlin language semantics get flattened** in translation. Nullability (`String` vs `String?`), `internal` visibility, default parameter values, extension functions, and `sealed` hierarchies do not map cleanly to Java stubs; processors have to decode encoded `@Metadata` annotations to recover them, which is fragile and slow.

**KSP (Kotlin Symbol Processing)** removes the Java stub layer entirely. It exposes a Kotlin-native symbol model (`KSClassDeclaration`, `KSType`, `KSAnnotation`) so processors read Kotlin declarations directly and generate `.kt` or `.java` files in a single pass. Even better, **KSP2** decouples symbol processing from `kotlinc` compiler-plugin internals by running as a standalone tool on top of the Kotlin Analysis API. That gives KSP2 clean support for the Kotlin K2 compiler and insulates builds from internal `kotlinc` version churn.

| Dimension | KAPT (`kotlin-kapt`) | KSP (`com.google.devtools.ksp`) |
| :--- | :--- | :--- |
| **Execution model** | `.kt` → Java stubs → `javac` JSR 269 | Direct Kotlin symbol analysis (KSP2 uses Analysis API) |
| **Build speed** | High overhead from stub generation and double analysis | Much faster; skips stub generation entirely |
| **Kotlin type fidelity** | Loses nullability, defaults, `internal`, and extensions in stubs | Preserves full Kotlin nullability, modifiers, and declarations |
| **Generated output** | Primarily `.java` files | Native `.kt` and `.java` files |
| **Library compatibility** | Runs most existing Java JSR 269 processors | Requires processors explicitly written for KSP |

The migration decision in Kotlin projects is straightforward. For libraries that already ship official KSP processors—Room, Moshi, Dagger/Hilt, Kotshi, and Koin Annotations—switch to KSP2 to cut build times and stay aligned with Kotlin K2. If your codebase still depends on JSR 269-only libraries such as MapStruct or classic QueryDSL JPA, isolate those processors inside a dedicated module so they do not force KAPT stub generation onto every Kotlin module, or plan a gradual move toward Kotlin-native alternatives such as Kotlin JDSL, Exposed, Konvert, or explicit extension-function mappers. You can run KAPT and KSP side by side during a migration, but stub generation overhead stays active in any module that still keeps even one `kapt(...)` dependency.

## 7. Production pitfalls and adoption checklist

Annotation processors keep runtime code fast and type-safe, but because they hook directly into the compiler, small configuration mistakes tend to surface as silent bugs or abrupt upgrade failures.

> **Four annotation-processing traps to watch for in production builds**
> 1. **Silent null mappings when `lombok-mapstruct-binding` is missing**: Combining Lombok and MapStruct without the binding dependency often compiles cleanly while generating mapper methods that skip Lombok accessors and leave target fields `null`.
> 2. **Generating files during `processingOver()`**: Forgetting the `roundEnv.processingOver()` guard in a custom processor triggers `FilerException` or uncompiled-file warnings on the final round.
> 3. **One non-incremental processor disabling incremental builds for a whole module**: A single processor missing `incremental.annotation.processors` forces Gradle back to full Java recompilation on every edit.
> 4. **Missing generated classes on JDK 23+**: Legacy builds that left processor JARs on `implementation` or `compileOnly` without `-processorpath` or `-proc:full` stop invoking those processors altogether on JDK 23 and newer.
{: .prompt-warning }

Before adding a new annotation processor or upgrading your JDK and Kotlin toolchains, run through these five checks:

- **Check language built-ins first**: Before pulling in Lombok for DTOs or value objects, verify whether Java 16+ `record` or Kotlin `data class` already removes the boilerplate without compiler-internal dependencies.
- **Keep processor paths explicit**: Separate `compileOnly` and `annotationProcessor` (or `ksp`) in Gradle so builds stay compatible with JDK 23+ and never bundle code-generation libraries into runtime JARs.
- **Verify generated source for multi-processor setups**: When combining Lombok and MapStruct, confirm `lombok-mapstruct-binding` is declared and inspect the generated mapper under `build/generated/sources/annotationProcessor/` to ensure every field is actually mapped.
- **Audit Gradle incremental compilation**: Run `./gradlew compileJava --info | grep -i "incremental"` after adding any processor, and declare `isolating` or `aggregating` plus `originatingElements` in every custom processor you maintain.
- **Track a KAPT exit plan in Kotlin modules**: Inventory every `kapt(...)` dependency, migrate supported libraries to KSP2, and isolate remaining JSR 269 tools into small modules so KAPT stubs do not slow down your entire repository.

### References

{% linkpreview "https://docs.oracle.com/en/java/javase/21/docs/api/java.compiler/javax/annotation/processing/package-summary.html" %}

{% linkpreview "https://docs.gradle.org/current/userguide/java_plugin.html#sec:incremental_annotation_processing" %}

{% linkpreview "https://kotlinlang.org/docs/ksp-overview.html" %}
