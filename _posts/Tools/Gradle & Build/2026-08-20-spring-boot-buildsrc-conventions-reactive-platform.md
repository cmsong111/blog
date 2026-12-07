---
title: "Spring Boot buildSrc의 ConventionsPlugin과 반응형 사내 플러그인 설계"
description: "Spring Boot buildSrc의 ConventionsPlugin·DeployedPlugin 합성 패턴을 사내 Gradle 통합 플러그인으로 이식해 반응형 분기, TestKit, Configuration Cache, 재현 가능 JAR을 검증합니다."
date: 2026-08-20 10:00:00 +0900
tags: [gradle, spring-boot, build-tools, architecture, testing]
alt_url: /en/posts/spring-boot-buildsrc-conventions-reactive-platform/
mermaid: true
---

> 사내 멀티모듈 저장소가 커지면 `subprojects {}` 블록은 Configuration Cache와 Project Isolation을 가로막고, 역할별 컨벤션 플러그인을 모듈 유형마다 쪼개면 조합 수가 빠르게 불어납니다. Spring Boot 본체 `buildSrc`의 `ConventionsPlugin` · `DeployedPlugin` 반응형 합성 패턴을 사내 통합 플러그인 `com.company.conventions`로 이식해 3개 성격이 다른 모듈에서 선택적 규칙 적용, TestKit 검증, Configuration Cache 재사용(10s → 1s), 11.1MB `bootJar` 포함 4개 JAR의 SHA-256 바이트 일치를 확인했습니다.

> 본 글의 코드와 실행 결과는 macOS(ARM64), Eclipse Temurin OpenJDK `21.0.12.1` LTS, Gradle `8.14.8`, Spring Boot Gradle Plugin `3.5.16`, JUnit `5.11.4` 환경에서 Maven Central과 Gradle Plugin Portal의 실제 아티팩트를 해석해 확인했습니다. 원격 사내 Maven 저장소 업로드(`publish`) 대신 로컬 POM 생성(`generatePomFileForMavenJavaPublication`)과 `sourcesJar` 생성까지를 검증 범위로 삼았습니다.
{: .prompt-info }

## `subprojects {}`와 역할별 플러그인 난립을 넘어서

멀티모듈 Gradle 저장소에서 Java 버전, 인코딩, 테스트 플랫폼, Maven POM 메타데이터, Spring Boot 패키징 규칙을 통일하려 할 때 흔히 두 가지 방식 중 하나를 고릅니다. 첫 번째는 루트 `build.gradle.kts`에 `subprojects {}`를 두는 방식이고, 두 번째는 `company.java-library`, `company.published-lib`, `company.spring-app`처럼 역할별 컨벤션 플러그인을 나누어 두는 방식입니다.

`subprojects {}`는 시작은 간단하지만 루트 프로젝트가 하위 프로젝트의 내부 상태를 직접 변형하기 때문에 Gradle의 Project Isolation과 충돌하고, 모듈이 늘수록 조건문(`if (name.endsWith("-app"))`)이 루트에 몰립니다. 반대로 역할별 컨벤션 플러그인은 [멀티모듈 `build-logic` 컨벤션 플러그인](/posts/gradle-build-logic-convention-plugin-multimodule/)으로 구조를 깔끔하게 분리할 수 있지만, `java-library` + `maven-publish`, `java` + `spring-boot`, `java` + `spring-boot` + `maven-publish`처럼 조합이 늘어날수록 플러그인 ID와 유지보수 대상이 함께 증가합니다.

Spring Boot 본체 저장소(`spring-projects/spring-boot`)는 수백 개 모듈을 관리하면서 두 극단을 모두 피했습니다. `org.springframework.boot` 플러그인 자체가 [`PluginApplicationAction` 반응형 구조](/posts/spring-boot-gradle-plugin-reactive-java-action/)로 동작하는 것처럼, 본체 내부의 `buildSrc` 역시 단일 진입점 `ConventionsPlugin`이 `JavaConventions`, `DeployedPlugin` 등의 컨벤션 묶음을 합성하고 각 컨벤션이 `plugins.withType(...)`로 대상 기술 플러그인이 적용된 순간에만 반응하도록 설계했습니다.

| 비교 항목 | 루트 `subprojects {}` | 역할별 컨벤션 플러그인 | 단일 진입점 반응형 합성 (`com.company.conventions`) |
| :--- | :--- | :--- | :--- |
| 모듈 `build.gradle.kts` 선언 | 선언 없음 (루트 암묵 적용) | 역할마다 다른 플러그인 ID 선택 | 모든 모듈이 동일한 `id("com.company.conventions")` 1줄 |
| 기능 조합 확장성 | 루트 `if/when` 분기 비대화 | 조합마다 신규 플러그인 ID 증가 | 기술 플러그인 조합에 따라 자동 분기 |
| Project Isolation 호환 | 비호환 (교차 프로젝트 변형) | 호환 | 호환 (자기 프로젝트 내부에서만 반응) |
| 규칙 적용 시점 제어 | 평가 순서 의존 높음 | 플러그인 강제 적용으로 불필요 태스크 생성 가능 | 대상 플러그인이 없으면 순수 no-op |

물론 모든 저장소에 반응형 합성이 정답은 아닙니다. 모듈이 2~3개뿐인 소규모 저장소라면 단순한 Precompiled Script Plugin 한두 개가 코드량도 적고 파악하기도 쉽습니다. 또한 사내 정책상 모든 서비스 모듈이 기술 플러그인(`java`, `org.springframework.boot`) 선언 자체를 생략하고 단일 플러그인 하나로 강제 적용받기를 원한다면, 반응형(Reactive) 방식 대신 명시적 적용(Imperative) 컨벤션 플러그인이 맞습니다. 반응형 패턴은 **각 모듈이 자신이 쓰는 기술 플러그인을 직접 선언하되, 공통 규약만 한 곳에서 일관되게 주입**하고 싶을 때 가장 잘 맞습니다.

```mermaid
flowchart TD
    A["com.company.conventions<br/>(ConventionsPlugin)"] --> B["JavaConventions<br/>(withType JavaBasePlugin)"]
    A --> C["DeployedConventions<br/>(withType MavenPublishPlugin)"]
    A --> D["SpringBootConventions<br/>(withPlugin org.springframework.boot)"]
    B --> E["Toolchain 21 · UTF-8 · -parameters<br/>JUnit 5 · Reproducible JAR"]
    C --> F["sourcesJar · 공통 POM 메타데이터"]
    D --> G["bootBuildInfo time 제외<br/>plain jar 비활성화"]
```

## 단일 진입점 `ConventionsPlugin`과 3개 반응형 컨벤션 구현

이 패턴을 사내 통합 플랫폼으로 이식하기 위해 `build-logic` included build를 만들고 `com.company.conventions` 플러그인을 등록했습니다. `SpringBootExtension` 타입을 컴파일 타임에 안전하게 참조하려면 `build-logic/build.gradle.kts`에 `spring-boot-gradle-plugin` 의존성을 함께 선언합니다.

```kotlin
// build-logic/build.gradle.kts
plugins {
    `kotlin-dsl`
}

group = "com.company.buildlogic"
version = "1.0.0"

java {
    toolchain {
        languageVersion.set(JavaLanguageVersion.of(21))
    }
}

dependencies {
    implementation("org.springframework.boot:spring-boot-gradle-plugin:3.5.16")

    testImplementation(platform("org.junit:junit-bom:5.11.4"))
    testImplementation("org.junit.jupiter:junit-jupiter")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
}

gradlePlugin {
    plugins {
        register("companyConventions") {
            id = "com.company.conventions"
            implementationClass = "com.company.conventions.ConventionsPlugin"
            displayName = "Company Reactive Conventions Plugin"
            description = "Reactively applies Java, Maven Publish, and Spring Boot conventions."
        }
    }
}

tasks.withType<Test>().configureEach {
    useJUnitPlatform()
}
```

진입점 클래스 `ConventionsPlugin`은 어떤 기술 플러그인도 직접 `apply`하지 않습니다. 대신 세 개의 컨벤션 클래스에 `project`를 넘겨 리스너만 등록합니다. 따라서 기술 플러그인이 없는 빈 모듈에 `com.company.conventions`를 단독으로 적용해도 `compileJava`, `sourcesJar`, `publish`, `bootJar`, `bootBuildInfo` 태스크가 하나도 생기지 않습니다.

```kotlin
// build-logic/src/main/kotlin/com/company/conventions/ConventionsPlugin.kt
package com.company.conventions

import org.gradle.api.Plugin
import org.gradle.api.Project

class ConventionsPlugin : Plugin<Project> {

    override fun apply(project: Project) {
        JavaConventions().apply(project)
        DeployedConventions().apply(project)
        SpringBootConventions().apply(project)
    }
}
```

### `JavaConventions`: `JavaBasePlugin`에 반응하는 공통 Java 규칙

`JavaPlugin` 대신 상위 기반 플러그인인 `JavaBasePlugin`에 반응하도록 걸면 `java`, `java-library`, `application` 등 JVM 기반 플러그인을 한 번에 포괄합니다. 모든 태스크 설정은 `configureEach` 지연 API를 사용해 불필요한 태스크 실체화를 막고 Configuration Cache 호환성을 유지합니다.

```kotlin
// build-logic/src/main/kotlin/com/company/conventions/JavaConventions.kt
package com.company.conventions

import org.gradle.api.Project
import org.gradle.api.plugins.JavaBasePlugin
import org.gradle.api.plugins.JavaPluginExtension
import org.gradle.api.tasks.bundling.AbstractArchiveTask
import org.gradle.api.tasks.compile.JavaCompile
import org.gradle.api.tasks.testing.Test
import org.gradle.jvm.toolchain.JavaLanguageVersion

class JavaConventions {

    fun apply(project: Project) {
        project.plugins.withType(JavaBasePlugin::class.java) {
            configureToolchain(project)
            configureJavaCompile(project)
            configureTesting(project)
            configureReproducibleArchives(project)
        }
    }

    private fun configureToolchain(project: Project) {
        project.extensions.configure(JavaPluginExtension::class.java) {
            toolchain.languageVersion.set(JavaLanguageVersion.of(21))
        }
    }

    private fun configureJavaCompile(project: Project) {
        project.tasks.withType(JavaCompile::class.java).configureEach {
            options.encoding = "UTF-8"
            if (!options.compilerArgs.contains("-parameters")) {
                options.compilerArgs.add("-parameters")
            }
        }
    }

    private fun configureTesting(project: Project) {
        project.tasks.withType(Test::class.java).configureEach {
            useJUnitPlatform()
        }
    }

    private fun configureReproducibleArchives(project: Project) {
        project.tasks.withType(AbstractArchiveTask::class.java).configureEach {
            isPreserveFileTimestamps = false
            isReproducibleFileOrder = true
        }
    }
}
```

### `DeployedConventions`: `MavenPublishPlugin`에 반응하는 배포 규칙

Spring Boot 본체의 `DeployedPlugin` 역할을 옮긴 클래스입니다. `maven-publish` 플러그인이 적용된 모듈에서만 활성화되며, 내부에서 다시 `JavaPlugin` 존재 여부를 확인해 `withSourcesJar()`를 켭니다. 덕분에 BOM 전용(`java-platform`)이나 비-Java 배포 모듈에서는 불필요한 `sourcesJar`를 만들지 않고, 모든 `MavenPublication`에는 공통 `<organization>`, `<licenses>`, `<scm>` 메타데이터가 자동 주입됩니다.

```kotlin
// build-logic/src/main/kotlin/com/company/conventions/DeployedConventions.kt
package com.company.conventions

import org.gradle.api.Project
import org.gradle.api.plugins.JavaPlugin
import org.gradle.api.plugins.JavaPluginExtension
import org.gradle.api.publish.PublishingExtension
import org.gradle.api.publish.maven.MavenPublication
import org.gradle.api.publish.maven.plugins.MavenPublishPlugin

class DeployedConventions {

    fun apply(project: Project) {
        project.plugins.withType(MavenPublishPlugin::class.java) {
            configureSourcesJar(project)
            configurePomMetadata(project)
        }
    }

    private fun configureSourcesJar(project: Project) {
        project.plugins.withType(JavaPlugin::class.java) {
            project.extensions.configure(JavaPluginExtension::class.java) {
                withSourcesJar()
            }
        }
    }

    private fun configurePomMetadata(project: Project) {
        project.extensions.configure(PublishingExtension::class.java) {
            publications.withType(MavenPublication::class.java).configureEach {
                pom {
                    organization {
                        name.set("Company Platform Engineering")
                        url.set("https://company.example.com")
                    }
                    licenses {
                        license {
                            name.set("Apache License, Version 2.0")
                            url.set("https://www.apache.org/licenses/LICENSE-2.0")
                        }
                    }
                    scm {
                        connection.set("scm:git:https://github.com/company-example/platform.git")
                        developerConnection.set("scm:git:ssh://git@github.com/company-example/platform.git")
                        url.set("https://github.com/company-example/platform")
                    }
                }
            }
        }
    }
}
```

### `SpringBootConventions`: 실행 앱 모듈을 위한 `bootBuildInfo`와 `jar` 제어

외부 플러그인 ID를 기준으로 반응할 때는 `project.pluginManager.withPlugin("org.springframework.boot")`가 간결합니다. 여기서 중요한 실무 포인트가 하나 있습니다. `SpringBootExtension.buildInfo`는 기본적으로 현재 빌드 시각(`build.time`)을 `META-INF/build-info.properties`에 기록합니다. 이 값이 매 빌드마다 바뀌면 `AbstractArchiveTask`에서 파일 타임스탬프를 제거하더라도 `bootJar`의 해시가 매번 달라집니다. `excludes.set(setOf("time"))`으로 `build.time`을 빼고, 실행 앱 모듈의 plain `jar` 태스크를 비활성화해 단일 실행 아카이브만 남기도록 구성했습니다.

```kotlin
// build-logic/src/main/kotlin/com/company/conventions/SpringBootConventions.kt
package com.company.conventions

import org.gradle.api.Project
import org.gradle.api.plugins.JavaPlugin
import org.gradle.api.tasks.bundling.Jar
import org.springframework.boot.gradle.dsl.SpringBootExtension

class SpringBootConventions {

    fun apply(project: Project) {
        project.pluginManager.withPlugin("org.springframework.boot") {
            configureBuildInfo(project)
            configureExecutableAppDefaults(project)
        }
    }

    private fun configureBuildInfo(project: Project) {
        project.extensions.configure(SpringBootExtension::class.java) {
            buildInfo {
                excludes.set(setOf("time"))
            }
        }
    }

    private fun configureExecutableAppDefaults(project: Project) {
        project.plugins.withType(JavaPlugin::class.java) {
            // 실행 앱 모듈은 실행 가능한 bootJar를 단일 산출물로 유지하고 plain jar는 비활성화
            project.tasks.named("jar", Jar::class.java) {
                enabled = false
            }
        }
    }
}
```

## 3개 모듈에서 확인한 반응형 분기 매트릭스

실제 멀티모듈 샘플 저장소에 성격이 서로 다른 3개 모듈(`:pure-java-util`, `:published-lib`, `:web-app`)을 두고, 모두 동일하게 `id("com.company.conventions")` 한 줄만 적용했습니다.

```kotlin
// pure-java-util/build.gradle.kts
plugins {
    `java-library`
    id("com.company.conventions")
}
```

```kotlin
// published-lib/build.gradle.kts
plugins {
    `java-library`
    `maven-publish`
    id("com.company.conventions")
}

// DeployedConventions는 공통 pom {} 메타데이터만 주입하므로 Publication 자체는 각 모듈이 선언합니다.
publishing {
    publications {
        create<MavenPublication>("mavenJava") {
            from(components["java"])
        }
    }
}
```

```kotlin
// web-app/build.gradle.kts
plugins {
    java
    id("org.springframework.boot")
    id("com.company.conventions")
}
```

각 모듈에 대해 `./gradlew ":<module>:tasks" --all`과 `assemble`, `:published-lib:generatePomFileForMavenJavaPublication`을 실행해 등록 태스크와 생성 산출물을 확인한 결과는 다음과 같습니다.

| 항목 / 태스크 | `:pure-java-util` (`java-library`) | `:published-lib` (`java-library` + `maven-publish`) | `:web-app` (`java` + `org.springframework.boot`) |
| :--- | :---: | :---: | :---: |
| `JavaConventions` | 활성 | 활성 | 활성 |
| `DeployedConventions` | 미활성 | 활성 | 미활성 |
| `SpringBootConventions` | 미활성 | 미활성 | 활성 |
| `compileJava` / `test` | 존재 | 존재 | 존재 |
| `jar` | 존재 (`pure-java-util-1.0.0.jar`) | 존재 (`published-lib-1.0.0.jar`) | 존재하나 `enabled = false` (`SKIPPED`) |
| `sourcesJar` | 미생성 | 자동 생성 (`published-lib-1.0.0-sources.jar`) | 미생성 |
| `publish` / POM 생성 | 미생성 | 존재 (공통 메타데이터 자동 주입) | 미생성 |
| `bootJar` / `bootBuildInfo` | 미생성 | 미생성 | 존재 (`web-app-1.0.0.jar`, `build.time` 제외) |

개별 산출물의 내부 내용도 의도대로 반영됐습니다. `:pure-java-util`의 JUnit 5 테스트에서는 리플렉션으로 컴파일된 메서드 파라미터명(`recipientName`, `localeCode`)이 `-parameters` 옵션 덕분에 보존됨을 확인했습니다. `:published-lib`이 생성한 `pom-default.xml`에는 모듈 `build.gradle.kts`에 별도 POM 블록을 쓰지 않았는데도 공통 메타데이터 3종이 들어갔습니다.

```xml
<!-- published-lib/build/publications/mavenJava/pom-default.xml (발췌) -->
<organization>
  <name>Company Platform Engineering</name>
  <url>https://company.example.com</url>
</organization>
<licenses>
  <license>
    <name>Apache License, Version 2.0</name>
    <url>https://www.apache.org/licenses/LICENSE-2.0</url>
  </license>
</licenses>
<scm>
  <connection>scm:git:https://github.com/company-example/platform.git</connection>
  <developerConnection>scm:git:ssh://git@github.com/company-example/platform.git</developerConnection>
  <url>https://github.com/company-example/platform</url>
</scm>
```

`:web-app`의 `META-INF/build-info.properties`에서도 `build.time` 항목이 제외되고 4개 속성만 남았으며, `assemble` 실행 시 `:web-app:jar`는 `SKIPPED`로 건너뛰었습니다.

```properties
# web-app/build/resources/main/META-INF/build-info.properties
build.artifact=web-app
build.group=com.company.sample
build.name=web-app
build.version=1.0.0
```

## TestKit, Configuration Cache, 재현 가능 JAR 검증

사내 통합 플러그인은 한 번 깨지면 전체 서비스 빌드가 멈추기 때문에, 플러그인 자체에 자동화된 기능 테스트를 붙이고 Configuration Cache와 재현 가능 빌드까지 함께 확인해야 합니다.

### 1. Gradle TestKit으로 4개 반응형 분기 자동 검증

`build-logic/src/test/kotlin`에 `GradleRunner` 기반의 `ConventionsPluginFunctionalTest`를 작성해 4가지 시나리오를 검증했습니다.

1. `com.company.conventions` 단독 적용 시 `compileJava`, `sourcesJar`, `publish`, `bootJar`, `bootBuildInfo`가 모두 미등록 상태인지 확인
2. `java-library` 분기에서 Java 21 Toolchain, UTF-8, `-parameters`, JUnit Platform, 재현 가능 JAR 설정만 켜지고 `sourcesJar`·`publish`·`bootJar`가 없는지 확인
3. `maven-publish` 분기에서 `sourcesJar`와 공통 POM 메타데이터가 생성되고 `bootJar`가 없는지 확인
4. `org.springframework.boot` 분기에서 `bootBuildInfo`가 `time`을 제외하고 plain `jar`가 비활성화되며 `publish` 태스크가 없는지 확인

```kotlin
// build-logic/src/test/kotlin/com/company/conventions/ConventionsPluginFunctionalTest.kt (핵심 발췌)
class ConventionsPluginFunctionalTest {

    @TempDir
    lateinit var testProjectDir: File

    private fun runner(vararg args: String): GradleRunner {
        return GradleRunner.create()
            .withProjectDir(testProjectDir)
            .withPluginClasspath()
            .withArguments(*args, "--stacktrace")
            .forwardOutput()
    }

    @Test
    fun `applying conventions alone registers no java publish or boot tasks`() {
        File(testProjectDir, "settings.gradle.kts").writeText("""rootProject.name = "empty-module"""")
        File(testProjectDir, "build.gradle.kts").writeText(
            """
            plugins {
                id("com.company.conventions")
            }

            tasks.register("inspectTasks") {
                doLast {
                    val names = project.tasks.names
                    println("HAS_COMPILE_JAVA=" + ("compileJava" in names))
                    println("HAS_BOOT_JAR=" + ("bootJar" in names))
                }
            }
            """.trimIndent()
        )
        val result = runner("inspectTasks").build()
        assertEquals(TaskOutcome.SUCCESS, result.task(":inspectTasks")?.outcome)
        assertTrue(result.output.contains("HAS_COMPILE_JAVA=false"))
        assertTrue(result.output.contains("HAS_BOOT_JAR=false"))
    }
}
```

`./gradlew -p build-logic test --rerun-tasks --no-daemon` 실행 결과 4개 테스트가 모두 통과했습니다(총 `4.972s`, 실패 0, 스킵 0).

### 2. `--configuration-cache` 2회 연속 실행 (Store → Reuse)

멀티모듈 샘플 프로젝트에서 `org.gradle.configuration-cache.problems=fail` 조건으로 `./gradlew check --configuration-cache --no-daemon`을 두 번 연속 실행했습니다. 1회차에 캐시를 저장하고 2회차에 즉시 재사용하며 소요 시간이 `10s`에서 `1s`로 줄었습니다.

```text
=== RUN 1 (Store CC) ===
Calculating task graph as no cached configuration is available for tasks: check
> Task :web-app:bootBuildInfo
> Task :pure-java-util:compileJava
...
BUILD SUCCESSFUL in 10s
16 actionable tasks: 12 executed, 4 up-to-date
Configuration cache entry stored.

=== RUN 2 (Reuse CC) ===
Reusing configuration cache.
> Task :web-app:bootBuildInfo UP-TO-DATE
> Task :pure-java-util:compileJava UP-TO-DATE
...
BUILD SUCCESSFUL in 1s
12 actionable tasks: 12 up-to-date
Configuration cache entry reused.
```

### 3. 2초 간격 `clean assemble`로 4개 JAR SHA-256 일치 확인

`JavaConventions`의 아카이브 정규화와 `SpringBootConventions`의 `build.time` 제외가 합쳐졌을 때 실제로 바이트 단위로 동일한 JAR이 나오는지 확인하기 위해, 1차 빌드 후 2초를 대기(`sleep 2`)한 뒤 `--no-build-cache` 옵션으로 `clean assemble`을 다시 돌리고 4개 JAR의 SHA-256 해시를 비교했습니다.

```text
=== BUILD 1 SHA-256 ===
525606047d7fd2bf59f1aa35d3ec080293f63dc400459ff38273a9f42acbc2e4  pure-java-util/build/libs/pure-java-util-1.0.0.jar
5cb5ccc9c2bcacee7bdc063acb939b0fe8779dfe850d1994530d056e0740f4d2  published-lib/build/libs/published-lib-1.0.0.jar
a70ea03bcc41d9d9020bba1594647dd94aa902b2d126146a7aa0285c6e1452ab  published-lib/build/libs/published-lib-1.0.0-sources.jar
2854e5741859ec544bf93fa3a3310a9ac13813c60a9a2ae8a4542096aee1320d  web-app/build/libs/web-app-1.0.0.jar

=== BUILD 2 SHA-256 (after clean + 2s) ===
525606047d7fd2bf59f1aa35d3ec080293f63dc400459ff38273a9f42acbc2e4  pure-java-util/build/libs/pure-java-util-1.0.0.jar
5cb5ccc9c2bcacee7bdc063acb939b0fe8779dfe850d1994530d056e0740f4d2  published-lib/build/libs/published-lib-1.0.0.jar
a70ea03bcc41d9d9020bba1594647dd94aa902b2d126146a7aa0285c6e1452ab  published-lib/build/libs/published-lib-1.0.0-sources.jar
2854e5741859ec544bf93fa3a3310a9ac13813c60a9a2ae8a4542096aee1320d  web-app/build/libs/web-app-1.0.0.jar
```

일반 라이브러리 JAR 2개, `sources.jar` 1개는 물론 11.1MB 크기의 실행 가능한 Spring Boot `bootJar`(`web-app-1.0.0.jar`)까지 4개 아카이브의 SHA-256이 `diff -u` 기준 0바이트 차이로 완전히 일치했습니다.

## 운영 함정과 실무 적용 체크리스트

> **주의: `build-logic`에 외부 플러그인 의존성을 넣어도 `pluginManagement` 버전 선언이 필요합니다.**
> `build-logic/build.gradle.kts`에 `implementation("org.springframework.boot:spring-boot-gradle-plugin:3.5.16")`을 선언했더라도, 하위 모듈이 `plugins { id("org.springframework.boot") }`처럼 버전 없이 플러그인 ID를 쓰려면 루트 `settings.gradle.kts`의 `pluginManagement { plugins { ... } }`에 버전을 선언해야 합니다(또는 루트 `build.gradle.kts`에 `apply false` 선언). 이를 빠뜨리면 실제 빌드에서 `Plugin [id: 'org.springframework.boot'] was not found` 오류가 발생합니다.
{: .prompt-warning }

```kotlin
// settings.gradle.kts
pluginManagement {
    includeBuild("build-logic")
    plugins {
        id("org.springframework.boot") version "3.5.16"
    }
    repositories {
        gradlePluginPortal()
        mavenCentral()
    }
}
```

TestKit 작성 시에도 주의할 점이 하나 있습니다. Gradle 8.14.8에서 TestKit 내부의 임시 검증 태스크가 `doLast` 블록 안에서 `project`를 직접 참조하면 Gradle 9.0 호환성 경고(`Deprecated Gradle features were used in this build`)가 출력됩니다. 플러그인 본체(`ConventionsPlugin`과 3개 컨벤션 클래스)는 지연 설정 API만 사용해 멀티모듈 `--configuration-cache` 실행에서 경고와 문제가 0건이었지만, Gradle 9.x 업그레이드를 대비한다면 테스트용 검증 태스크 역시 `project` 대신 태스크 입력이나 `providers`를 통해 값을 캡처하는 편이 안전합니다.

이번 검증에는 명확한 범위 한계도 있습니다. 단일 macOS ARM64 머신과 동일 JDK(OpenJDK 21.0.12.1)에서 Gradle 8.14.8과 Spring Boot 3.5.16 기준으로 확인했기 때문에, Gradle 9.x 환경, Kotlin/JVM 멀티언어 모듈 추가 시의 상호작용, 서로 다른 OS/JDK 간 크로스 머신 바이트 동일성, 그리고 원격 사내 Maven 저장소 인증 및 실제 `publish` 업로드는 팀 환경에 맞춰 별도 확인이 필요합니다.

실무 저장소에 이 패턴을 도입하기 전에 아래 4가지를 먼저 점검해 보시기 바랍니다.

- [ ] **진입점 플러그인의 순수 반응형 유지**: `ConventionsPlugin`이 `java`나 `org.springframework.boot`를 직접 `apply`하지 않고 `plugins.withType(...)` / `pluginManager.withPlugin(...)` 리스너만 등록하는가?
- [ ] **외부 플러그인 버전 관리 일원화**: `build-logic`의 플러그인 의존성 버전과 루트 `settings.gradle.kts` `pluginManagement`(또는 Version Catalog)의 버전이 같은 출처를 바라보는가?
- [ ] **재현 가능 빌드 저해 요소 제거**: `AbstractArchiveTask`의 타임스탬프 제거와 함께 `bootBuildInfo`의 `time` 속성이나 Git 커밋 시각처럼 빌드마다 바뀌는 메타데이터를 명시적으로 제외했는가?
- [ ] **TestKit + Configuration Cache 회귀 방지**: 새 컨벤션 분기를 추가할 때마다 TestKit 시나리오와 `--configuration-cache` 2회 연속 실행을 CI 게이트에 포함했는가?

### 참고 자료

{% linkpreview "https://docs.gradle.org/8.14.8/userguide/sharing_build_logic_between_subprojects.html" %}

{% linkpreview "https://docs.gradle.org/8.14.8/userguide/configuration_cache.html" %}

{% linkpreview "https://docs.spring.io/spring-boot/gradle-plugin/reacting.html" %}
