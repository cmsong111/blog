---
title: "Gradle Settings Plugin과 배포형 Spring 컨벤션 플러그인 설계"
description: "멀티 레포와 사내 Nexus 환경에서 Plugin<Settings>로 레포지토리를 통제하고, 배포형 Spring 컨벤션 플러그인으로 bootJar·금지 의존성·Configuration Cache를 표준화하는 방법을 다룹니다."
date: 2026-08-30 10:00:00 +0900
tags: [gradle, spring-boot, build-tools, architecture, testing]
alt_url: /en/posts/gradle-settings-plugin-and-publishable-conventions/
mermaid: true
---

> 여러 Git 레포지토리에 흩어진 Spring Boot 서비스의 빌드 설정을 통제하려면 `Plugin<Settings>`로 레포지토리 정책을 먼저 잠그고, 배포형 컨벤션 플러그인으로 `bootJar`, 금지 의존성, Configuration Cache 규칙을 묶어야 합니다. 이 글에서는 Gradle 8.14와 Spring Boot 3.4.5 환경에서 사내 Maven 저장소 배포부터 TestKit 검증까지 확인한 설계와 실행 결과를 정리합니다.

> 본문의 코드와 실행 로그는 macOS(Apple Silicon), Eclipse Temurin OpenJDK 21, Gradle 8.14, Spring Boot Gradle Plugin 3.4.5, JUnit 5.11.4 환경에서 검증했습니다. 사내 Sonatype Nexus 저장소는 로컬 파일 기반 Maven 저장소로 모사했으며, 외부 Maven Central 및 Gradle Plugin Portal 의존성은 실제 네트워크로 해석했습니다.
{: .prompt-info }

## 멀티 레포에서 build-logic의 한계와 아키텍처

단일 레포지토리 멀티모듈 프로젝트라면 앞서 다룬 [`build-logic` 컨벤션 플러그인](/posts/gradle-build-logic-convention-plugin-multimodule/)으로 빌드 로직을 깔끔하게 공유할 수 있습니다. 하지만 서비스가 여러 Git 레포지토리로 나뉘기 시작하면 문제가 달라집니다. 각 레포에 `build-logic`을 복사해 두는 순간 사내 Nexus 주소, Java Toolchain 버전, 보안 취약 라이브러리 차단 규칙이 레포마다 서서히 어긋납니다.

이때 빌드 로직 자체를 별도 레포지토리(`company-gradle-plugins`)로 분리해 사내 Nexus에 바이너리 플러그인으로 배포하면, 각 서비스 레포는 버전 번호만 올려 공통 규칙을 받을 수 있습니다. 구조는 크게 두 계층으로 나뉩니다.

```mermaid
flowchart TD
    A["플러그인 레포 (company-gradle-plugins)"] -->|"maven-publish"| B["사내 Maven 저장소 (Nexus)"]
    B -->|"id com.company.settings"| C["서비스 settings.gradle.kts"]
    C -->|"FAIL_ON_PROJECT_REPOS"| D["라이브러리 모듈 (:core)"]
    C -->|"FAIL_ON_PROJECT_REPOS"| E["실행 모듈 (:app)"]
```

- **Settings 계층 (`Plugin<Settings>`)**: `settings.gradle.kts` 평가 시점에 실행되어 모든 하위 모듈의 레포지토리 목록과 `RepositoriesMode.FAIL_ON_PROJECT_REPOS` 정책을 강제합니다.
- **Project 계층 (`Plugin<Project>`)**: 각 모듈의 `build.gradle.kts`에 적용되어 Java Toolchain, Spring Boot BOM, `bootJar`/plain `jar` 전환, 금지 의존성 차단, 공통 커스텀 태스크를 등록합니다.

모든 팀이 처음부터 배포형 플러그인을 구축할 필요는 없습니다. 조직 규모와 레포지토리 구조에 따라 선택 기준이 갈립니다.

| 기준 | `build-logic` (Composite Build) | 배포형 Settings + Convention 플러그인 |
| :--- | :--- | :--- |
| **적합한 구조** | 단일 모노레포, 서비스 1~3개 | 멀티 레포(MSA), 서비스 5개 이상 |
| **변경 반영 속도** | 커밋 즉시 반영 (배포 불필요) | Nexus 배포 후 소비자 버전 갱신 필요 |
| **레포지토리 정책 강제** | 각 `settings.gradle.kts`에 수동 선언 | `Plugin<Settings>` 1줄로 일괄 강제 |
| **운영 부담** | 낮음 | 플러그인 버전 관리·호환성 테스트(TestKit) 필요 |

서비스가 1~2개뿐이거나 모노레포로 운영 중이라면 배포형 플러그인은 오히려 배포·버전 업그레이드 비용만 늘립니다. 여러 레포에 동일한 저장소 정책과 보안 게이트를 강제해야 하는 시점에 도입하는 것이 합리적입니다.

## Settings Plugin으로 사내 레포지토리 정책 강제하기

멀티 레포 환경에서 가장 먼저 무너지는 규칙은 레포지토리 선언입니다. 특정 모듈의 `build.gradle.kts`에 임의의 외부 저장소나 `mavenLocal()`이 들어가면 빌드 재현성이 깨지고 사내 미러·프록시 정책을 우회하게 됩니다.

`Plugin<Settings>` 구현체에서 `dependencyResolutionManagement`와 `RepositoriesMode.FAIL_ON_PROJECT_REPOS`를 설정하면 개별 모듈이 자체 `repositories` 블록을 추가하는 즉시 빌드를 차단할 수 있습니다.

```kotlin
// company-gradle-plugins/src/main/kotlin/com/company/build/CompanySettingsPlugin.kt
package com.company.build

import org.gradle.api.Plugin
import org.gradle.api.initialization.Settings
import org.gradle.api.initialization.resolve.RepositoriesMode
import java.net.URI

class CompanySettingsPlugin : Plugin<Settings> {

    override fun apply(settings: Settings) {
        val nexusUrl = settings.providers.gradleProperty("company.nexus.url")
            .orElse("https://nexus.company.internal/repository/maven-public/")

        settings.dependencyResolutionManagement {
            repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
            repositories {
                maven {
                    name = "companyNexus"
                    url = URI.create(nexusUrl.get())
                }
                mavenCentral()
            }
        }
    }
}
```

플러그인 생산자 레포의 `build.gradle.kts`에서는 `kotlin-dsl`과 `maven-publish` 플러그인을 적용하고, `gradlePlugin` 블록에 Settings Plugin과 Spring 컨벤션 플러그인을 등록해 사내 Nexus로 배포합니다.

```kotlin
// company-gradle-plugins/build.gradle.kts
plugins {
    `kotlin-dsl`
    `maven-publish`
}

group = "com.company.build"
version = "1.0.0"

repositories {
    mavenCentral()
    gradlePluginPortal()
}

java {
    toolchain {
        languageVersion.set(JavaLanguageVersion.of(21))
    }
}

dependencies {
    implementation("org.springframework.boot:spring-boot-gradle-plugin:3.4.5")

    testImplementation(platform("org.junit:junit-bom:5.11.4"))
    testImplementation("org.junit.jupiter:junit-jupiter")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
}

gradlePlugin {
    plugins {
        create("companySettings") {
            id = "com.company.settings"
            implementationClass = "com.company.build.CompanySettingsPlugin"
            displayName = "Company Settings Plugin"
        }
        create("companySpringService") {
            id = "com.company.spring-service"
            implementationClass = "com.company.build.CompanySpringServicePlugin"
            displayName = "Company Spring Service Convention Plugin"
        }
    }
}

publishing {
    repositories {
        maven {
            name = "companyNexus"
            val nexusUrl = providers.gradleProperty("company.nexus.url")
                .orElse("https://nexus.company.internal/repository/maven-releases/")
            url = uri(nexusUrl.get())
            credentials {
                username = providers.environmentVariable("NEXUS_USERNAME").orNull
                password = providers.environmentVariable("NEXUS_PASSWORD").orNull
            }
        }
    }
}

tasks.test {
    useJUnitPlatform()
}
```

배포가 끝나면 소비자 레포(`payment-service`)의 `settings.gradle.kts`는 `pluginManagement`에서 사내 Nexus를 가리킨 뒤 `com.company.settings` 플러그인만 적용하면 됩니다.

```kotlin
// payment-service/settings.gradle.kts
pluginManagement {
    repositories {
        maven {
            name = "companyNexus"
            url = uri("https://nexus.company.internal/repository/maven-public/")
        }
        gradlePluginPortal()
    }
}

plugins {
    id("com.company.settings") version "1.0.0"
}

rootProject.name = "payment-service"
include(":core", ":app")
```

이 상태에서 소비자 `:app/build.gradle.kts`에 임의로 `repositories { mavenCentral() }`을 선언하고 `./gradlew :app:help`를 실행하면 프로젝트 설정 단계에서 즉시 실패합니다.

```text
* Where:
Build file '/.../payment-service/app/build.gradle.kts' line: 14

* What went wrong:
Build was configured to prefer settings repositories over project repositories but repository 'MavenRepo' was added by build file 'app/build.gradle.kts'

BUILD FAILED in 588ms
```

> **단일 JAR 배포 시 하위 모듈 버전 생략 주의**: `com.company.settings`와 `com.company.spring-service`를 같은 아티팩트(`company-gradle-plugins:1.0.0`)로 배포하면, `settings.gradle.kts`가 Settings Plugin을 로드하는 시점에 동일 JAR이 이미 빌드 클래스패스에 올라갑니다. 이때 하위 모듈 `build.gradle.kts`에 `id("com.company.spring-service") version "1.0.0"`처럼 버전을 다시 적으면 `The request for this plugin could not be satisfied because the plugin is already on the classpath with an unknown version` 에러가 발생합니다. 하위 모듈에서는 버전을 생략해 `id("com.company.spring-service")`만 선언해야 하며, 두 플러그인을 독립적으로 버저닝해야 한다면 별도 아티팩트로 분리해 배포해야 합니다.
{: .prompt-warning }

## Spring 컨벤션 플러그인과 bootJar·금지 의존성 제어

서비스마다 실행 가능한 Spring Boot 애플리케이션 모듈(`:app`)과 공통 도메인·유틸리티 라이브러리 모듈(`:core`)이 공존합니다. 두 모듈에 똑같은 플러그인을 적용하되, 모듈 성격에 따라 달라지는 옵션만 타입 안전한 Extension DSL로 열어 두면 설정 중복을 줄이면서 예외를 안전하게 허용할 수 있습니다.

```kotlin
// company-gradle-plugins/src/main/kotlin/com/company/build/CompanyServiceExtension.kt
package com.company.build

import org.gradle.api.provider.Property
import org.gradle.api.provider.SetProperty

abstract class CompanyServiceExtension {
    abstract val executable: Property<Boolean>
    abstract val javaVersion: Property<Int>
    abstract val forbiddenModules: SetProperty<String>

    init {
        executable.convention(true)
        javaVersion.convention(21)
        forbiddenModules.convention(
            setOf(
                "log4j:log4j",
                "commons-logging:commons-logging",
                "com.company.legacy:old-auth-client"
            )
        )
    }
}
```

`CompanySpringServicePlugin`은 이 Extension을 등록하고 Java Toolchain, Spring Boot 네이티브 BOM(`platform(SpringBootPlugin.BOM_COORDINATES)`), `bootJar`/plain `jar` 전환, 금지 의존성 차단 정책을 한 번에 구성합니다.

```kotlin
// company-gradle-plugins/src/main/kotlin/com/company/build/CompanySpringServicePlugin.kt
package com.company.build

import org.gradle.api.GradleException
import org.gradle.api.Plugin
import org.gradle.api.Project
import org.gradle.api.plugins.JavaPluginExtension
import org.gradle.api.tasks.bundling.Jar
import org.gradle.jvm.toolchain.JavaLanguageVersion
import org.springframework.boot.gradle.plugin.SpringBootPlugin
import org.springframework.boot.gradle.tasks.bundling.BootJar

class CompanySpringServicePlugin : Plugin<Project> {

    override fun apply(project: Project) {
        project.pluginManager.apply("java")
        project.pluginManager.apply("org.springframework.boot")

        val extension = project.extensions.create(
            "companyService",
            CompanyServiceExtension::class.java
        )

        // 1. Java Toolchain 표준화 (기본 Java 21)
        project.extensions.configure(JavaPluginExtension::class.java) {
            toolchain.languageVersion.set(
                extension.javaVersion.map { JavaLanguageVersion.of(it) }
            )
        }

        // 2. Gradle 네이티브 platform()으로 Spring Boot BOM 적용
        project.dependencies.add(
            "implementation",
            project.dependencies.platform(SpringBootPlugin.BOM_COORDINATES)
        )

        // 3. bootJar / plain jar 제어
        project.tasks.named("jar", Jar::class.java) {
            archiveClassifier.set(extension.executable.map { isExec -> if (isExec) "plain" else "" })
        }

        project.afterEvaluate {
            val isExecutable = extension.executable.get()
            project.tasks.named("bootJar", BootJar::class.java) {
                enabled = isExecutable
            }
            project.tasks.named("jar", Jar::class.java) {
                enabled = !isExecutable
            }

            // 4. 금지 의존성 차단 (불변 Set 캡처로 Configuration Cache 호환 유지)
            val forbidden = extension.forbiddenModules.get().toSet()
            project.configurations.configureEach {
                resolutionStrategy.eachDependency {
                    val coords = "${requested.group}:${requested.name}"
                    if (coords in forbidden) {
                        throw GradleException(
                            "[Company Policy] Forbidden dependency detected: $coords:${requested.version}. " +
                                "사내 보안·표준 정책에 따라 해당 모듈은 사용할 수 없습니다. " +
                                "SLF4J/Logback 또는 사내 승인 모듈로 교체하세요."
                        )
                    }
                }
            }
        }

        // 5. Configuration Cache 호환 메타데이터 태스크 등록
        project.tasks.register("generateServiceMetadata", GenerateServiceMetadataTask::class.java) {
            group = "company"
            serviceName.set(project.name)
            serviceVersion.set(project.provider { project.version.toString() })
            stagingFile.set(project.layout.buildDirectory.file("company-meta/staging/service.properties"))
            publishDir.set(project.layout.buildDirectory.dir("company-meta/published"))
        }
    }
}
```

### 라이브러리 모듈에서 `bootJar`를 꺼야 하는 이유

라이브러리 모듈(`:core`)에 `executable.set(true)`가 그대로 남아 있으면 두 가지 문제가 생깁니다. 첫째, 메인 클래스가 없는 상태에서는 `:core:bootJar` 태스크가 `Main class name has not been configured and it could not be resolved` 에러로 실패합니다. 둘째, 억지로 더미 메인 클래스를 넣어 `bootJar`를 만들더라도 실행 모듈(`:app`)이 그 JAR을 컴파일 클래스패스로 참조하면 클래스가 `BOOT-INF/classes/` 아래에 중첩되어 있어 `javac`가 패키지를 찾지 못합니다.

```text
$ jar tf core/build/libs/core-1.0.0.jar | grep MoneyFormatter
BOOT-INF/classes/com/company/payment/core/MoneyFormatter.class

> Task :app:compileJava FAILED
/.../PaymentApplication.java:3: error: package com.company.payment.core does not exist
import com.company.payment.core.MoneyFormatter;
                               ^
BUILD FAILED in 434ms
```

`:core/build.gradle.kts`에 `companyService { executable.set(false) }`를 선언하면 `:core:bootJar`는 `SKIPPED`되고 루트 패키지 구조의 평면 JAR(`core-1.0.0.jar`)가 생성됩니다. `:app`은 평면 JAR을 정상 컴파일하고 최종 실행 JAR의 `BOOT-INF/lib/core-1.0.0.jar`에 포함합니다.

```text
$ jar tf core/build/libs/core-1.0.0.jar
META-INF/
META-INF/MANIFEST.MF
com/company/payment/core/MoneyFormatter.class

$ jar tf app/build/libs/app-1.0.0.jar | grep -E "^(BOOT-INF/classes/|BOOT-INF/lib/core|org/springframework/boot/loader/launch/JarLauncher)"
org/springframework/boot/loader/launch/JarLauncher.class
BOOT-INF/classes/com/company/payment/app/PaymentApplication.class
BOOT-INF/lib/core-1.0.0.jar
```

### 컴파일 전 단계에서 금지 의존성 차단

`configurations.configureEach`와 `resolutionStrategy.eachDependency`를 사용하면 금지 목록에 포함된 의존성이 들어왔을 때 컴파일이 시작되기 전에 의존성 해석 단계에서 명확한 안내 메시지와 함께 빌드를 중단합니다. `:app`에 `implementation("log4j:log4j:1.2.17")`을 추가했을 때의 실제 실패 로그입니다.

```text
> Task :app:compileJava FAILED
* What went wrong:
Execution failed for task ':app:compileJava'.
> Could not resolve all files for configuration ':app:compileClasspath'.
   > Could not resolve log4j:log4j:1.2.17.
     Required by:
         project :app
      > [Company Policy] Forbidden dependency detected: log4j:log4j:1.2.17. 사내 보안·표준 정책에 따라 해당 모듈은 사용할 수 없습니다. SLF4J/Logback 또는 사내 승인 모듈로 교체하세요.
```

여기서 핵심은 `afterEvaluate` 안에서 `extension.forbiddenModules.get().toSet()`으로 불변 `Set<String>`을 미리 캡처해 둔 점입니다. 람다 내부에서 `Project`나 가변 `Extension` 객체를 직접 붙잡고 있으면 Configuration Cache 직렬화 단계에서 문제가 생기기 쉽습니다.

## Configuration Cache 호환 커스텀 태스크 작성

사내 컨벤션 플러그인에는 서비스 메타데이터 생성, 빌드 정보 파일 복사 같은 커스텀 태스크가 자주 들어갑니다. 이때 습관처럼 `@TaskAction` 안에서 `project.layout.buildDirectory`, `project.name`, `project.version`을 호출하면 `--configuration-cache` 옵션이 켜진 순간 빌드가 깨집니다.

```kotlin
// company-gradle-plugins/src/main/kotlin/com/company/build/ServiceMetadataTasks.kt
package com.company.build

import org.gradle.api.DefaultTask
import org.gradle.api.file.DirectoryProperty
import org.gradle.api.file.FileSystemOperations
import org.gradle.api.file.RegularFileProperty
import org.gradle.api.provider.Property
import org.gradle.api.tasks.Input
import org.gradle.api.tasks.OutputDirectory
import org.gradle.api.tasks.OutputFile
import org.gradle.api.tasks.TaskAction
import javax.inject.Inject

// [안티패턴] @TaskAction 내부에서 Task.project 직접 참조
abstract class BrokenServiceMetadataTask : DefaultTask() {
    @TaskAction
    fun generate() {
        val outputFile = project.layout.buildDirectory
            .file("company-meta/broken-service.properties").get().asFile
        outputFile.parentFile.mkdirs()
        outputFile.writeText("service=${project.name}\nversion=${project.version}\n")
    }
}

// [권장 패턴] Property<T> + RegularFileProperty + @Inject FileSystemOperations
abstract class GenerateServiceMetadataTask : DefaultTask() {
    @get:Input abstract val serviceName: Property<String>
    @get:Input abstract val serviceVersion: Property<String>
    @get:OutputFile abstract val stagingFile: RegularFileProperty
    @get:OutputDirectory abstract val publishDir: DirectoryProperty
    @get:Inject abstract val fileSystemOperations: FileSystemOperations

    @TaskAction
    fun generate() {
        val metaFile = stagingFile.get().asFile
        metaFile.parentFile.mkdirs()
        metaFile.writeText("service=${serviceName.get()}\nversion=${serviceVersion.get()}\n")
        fileSystemOperations.copy {
            from(metaFile)
            into(publishDir)
        }
    }
}
```

Configuration Cache는 구성 단계(Configuration Phase)가 끝난 뒤 태스크 그래프와 입력 프로퍼티만 직렬화해 디스크에 저장합니다. 실행 단계(Execution Phase)에는 `Project` 모델 자체가 존재하지 않으므로 `Task.project`를 호출하면 즉시 오류가 납니다. 또한 요청한 태스크 목록이 달라지면(`clean build` vs `build`) 별도의 캐시 엔트리가 저장되므로, 캐시 재사용을 확인하려면 동일한 태스크 목록으로 2회 연속 실행해야 합니다. 실제로 `BrokenServiceMetadataTask`를 `--configuration-cache`로 실행하면 3건의 문제와 함께 캐시가 폐기되고, 수정한 태스크는 동일 명령 2회차에서 캐시를 재사용합니다.

```text
# 안티패턴 실행: ./gradlew :app:generateBrokenServiceMetadata --configuration-cache
- Task `:app:generateBrokenServiceMetadata` of type `com.company.build.BrokenServiceMetadataTask`: invocation of 'Task.project' at execution time is unsupported.
BUILD FAILED in 390ms
Configuration cache entry discarded with 3 problems.

# 권장 패턴 1회차 (캐시 저장): ./gradlew build generateServiceMetadata --configuration-cache
> Task :core:bootJar SKIPPED
> Task :app:jar SKIPPED
BUILD SUCCESSFUL in 414ms
Configuration cache entry stored.

# 권장 패턴 2회차 (캐시 재사용): ./gradlew build generateServiceMetadata --configuration-cache
Reusing configuration cache.
> Task :core:bootJar SKIPPED
> Task :app:jar SKIPPED
BUILD SUCCESSFUL in 315ms
Configuration cache entry reused.
```

파일 복사나 삭제가 필요할 때도 `project.copy {}` 대신 `@get:Inject abstract val fileSystemOperations: FileSystemOperations`를 주입받아 사용하면 Configuration Cache를 깨뜨리지 않고 재사용(`Reusing configuration cache.`)할 수 있습니다.

## Gradle TestKit으로 플러그인 정책 자동 검증하기

배포형 플러그인은 한 번 잘못 배포되면 여러 서비스 레포의 빌드를 동시에 멈출 수 있습니다. 따라서 Nexus에 배포하기 전에 `GradleRunner`(TestKit)로 실제 임시 Gradle 프로젝트를 생성하고 실패해야 할 정책과 성공해야 할 시나리오를 자동 테스트해야 합니다.

```kotlin
// company-gradle-plugins/src/test/kotlin/com/company/build/CompanyPluginsFunctionalTest.kt (핵심 발췌)
class CompanyPluginsFunctionalTest {

    @TempDir
    lateinit var testProjectDir: File

    @Test
    fun `settings plugin blocks project-level repositories with FAIL_ON_PROJECT_REPOS`() {
        File(testProjectDir, "settings.gradle.kts").writeText(
            """
            plugins { id("com.company.settings") }
            rootProject.name = "test-consumer"
            """.trimIndent()
        )
        File(testProjectDir, "build.gradle.kts").writeText(
            """
            plugins { java }
            repositories { mavenCentral() }
            """.trimIndent()
        )

        val result = GradleRunner.create()
            .withProjectDir(testProjectDir)
            .withPluginClasspath()
            .withArguments("help", "--stacktrace")
            .buildAndFail()

        assertTrue(result.output.contains("prefer settings repositories over project repositories"))
    }
}
```

같은 방식으로 다음 세 가지 정책을 JUnit 5 테스트 스위트로 묶어 `gradle test --rerun-tasks`에서 모두 통과함을 확인했습니다.

1. `FAIL_ON_PROJECT_REPOS` 위반 시 `buildAndFail()`과 에러 메시지 검증
2. 금지 의존성(`log4j:log4j:1.2.17`) 선언 시 `compileJava` 실패 및 사내 정책 안내 문구 검증
3. `BrokenServiceMetadataTask`의 Configuration Cache 실패 확인 후, `GenerateServiceMetadataTask`의 1회차 `Configuration cache entry stored.` 및 2회차 `Reusing configuration cache.` 검증

## 적용 한계와 실무 도입 체크리스트

이번 검증에는 몇 가지 전제와 한계가 있습니다.

- **로컬 모사 Nexus 범위**: 실험에서는 로컬 파일 기반 Maven 저장소(`file://`)로 사내 Nexus 배포와 소비를 검증했습니다. 실제 사내 환경에서는 Nexus의 HTTP/HTTPS Basic·Token 인증, 사내 루트 CA 인증서 신뢰 설정, 호스팅·프록시 그룹 저장소 라우팅을 운영 네트워크에서 추가로 확인해야 합니다.
- **금지 의존성 예외 처리**: `eachDependency` 훅은 직접 선언뿐 아니라 전이(transitive) 의존성도 모두 검사합니다. 레거시 모듈 이전 기간에 특정 서비스만 일시적으로 예외를 허용해야 한다면, Extension DSL에 `allowedForbiddenModules` 같은 만료 기한 기반 예외 목록을 추가로 설계해야 합니다.
- **Java 모듈 플러그인 범위**: 본 예제는 `java` + `org.springframework.boot` 조합을 기준으로 검증했습니다. 라이브러리 모듈에서 `api`와 `implementation` 전이 스코프를 분리해야 한다면 `executable == false` 분기에서 `java-library` 플러그인을 적용하도록 확장하는 편이 좋습니다.

실무에 배포형 Settings + Spring 컨벤션 플러그인을 도입하기 전 아래 항목을 점검해 보세요.

- [ ] Settings Plugin과 Convention Plugin을 단일 JAR로 묶을지(버전 단일화), 별도 아티팩트로 분리할지(독립 버저닝) 결정했는가
- [ ] `RepositoriesMode.FAIL_ON_PROJECT_REPOS` 적용 시 기존 서비스 레포의 개별 `repositories` 블록 정리 일정을 잡았는가
- [ ] 라이브러리 모듈에서 `bootJar`를 끄고 평면 `jar`를 생성하도록 Extension 기본값과 예외 기준을 문서화했는가
- [ ] 모든 커스텀 태스크에서 `Task.project` 참조를 제거하고 `Property<T>`와 `@Inject FileSystemOperations`를 사용했는가
- [ ] TestKit 테스트에 `--configuration-cache` 2회 연속 실행 검증을 CI 게이트로 포함했는가

### 참고 자료

{% linkpreview "https://docs.gradle.org/8.14/userguide/custom_plugins.html" %}
{% linkpreview "https://docs.gradle.org/8.14/userguide/configuration_cache.html" %}
{% linkpreview "https://docs.spring.io/spring-boot/gradle-plugin/packaging.html" %}
