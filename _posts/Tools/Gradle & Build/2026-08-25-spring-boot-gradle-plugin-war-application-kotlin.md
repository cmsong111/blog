---
title: "Spring Boot Gradle 플러그인의 WAR·Application·Kotlin 연동"
description: "org.springframework.boot Gradle 플러그인이 war, application, kotlin 플러그인에 반응해 bootWar, boot 배포판, Kotlin 버전 정렬과 javaParameters를 구성하는 원리를 정리합니다."
date: 2026-08-25 10:00:00 +0900
tags: [gradle, spring-boot, kotlin, build-tools, java]
alt_url: /en/posts/spring-boot-gradle-plugin-war-application-kotlin/
mermaid: true
---

> `org.springframework.boot` Gradle 플러그인은 `war`, `application`, `org.jetbrains.kotlin.jvm` 플러그인이 함께 적용될 때 각각 `WarPluginAction`, `ApplicationPluginAction`, `KotlinPluginAction`을 실행해 패키징 구조와 컴파일 옵션을 자동으로 바꿉니다. 실행 가능한 WAR의 `WEB-INF/lib-provided/` 격리, `installBootDist`의 단일 JAR 스크립트, Kotlin 버전 정렬과 `-java-parameters` 자동 활성화를 실제 빌드와 바이트코드로 확인했습니다.

> 본문의 빌드 출력과 바이트코드 검증은 **macOS(Apple Silicon)**, **Gradle 8.14.8**, **OpenJDK 21.0.12.1 LTS**, **Spring Boot 3.5.16**, **`io.spring.dependency-management` 1.1.7**, **Kotlin JVM 플러그인 2.1.21** 환경에서 수행했습니다. 외부 단독 Apache Tomcat 배포, Windows `.bat` 실실행, AOT 실빌드는 이번 검증 범위에 포함하지 않습니다.
{: .prompt-info }

Spring Boot 프로젝트를 Gradle로 구성할 때 `java` 플러그인 외에 `war`나 `application`, `kotlin("jvm")`을 추가하면 별도 설정 없이도 새로운 태스크와 컴파일 옵션이 생겨납니다. [앞선 Spring Boot Gradle 플러그인의 반응형 아키텍처와 Java·BOM 연동 글](/posts/spring-boot-gradle-plugin-reactive-java-action/)에서 살펴본 것처럼, `SpringBootPlugin.apply()`가 다른 플러그인의 적용을 `plugins.withType(...)`로 감지해 대응하는 `PluginApplicationAction`을 실행하기 때문입니다.

이 글에서는 그중 실무에서 자주 마주치지만 내부 동작이 헷갈리기 쉬운 세 가지 액션(`WarPluginAction`, `ApplicationPluginAction`, `KotlinPluginAction`)이 무엇을 바꾸고 어떤 조건에서 다르게 동작하는지 확인합니다.

## 세 플러그인에 반응하는 공통 구조

`spring-boot-gradle-plugin-3.5.16`은 `SpringBootPlugin.apply(Project)` 시점에 7개의 `PluginApplicationAction` 콜백을 등록합니다. 이 가운데 패키징과 언어 연동에 직접 관여하는 세 액션의 트리거와 결과물은 다음과 같습니다.

```mermaid
flowchart TD
    A["SpringBootPlugin.apply()"] --> B["plugins.withType() 콜백 등록"]
    B -->|"WarPlugin 감지"| C["WarPluginAction\nbootWar · lib-provided 격리"]
    B -->|"ApplicationPlugin 감지"| D["ApplicationPluginAction\nboot 배포판 · jvmArgs 전파"]
    B -->|"KotlinPluginWrapper 감지"| E["KotlinPluginAction\nkotlin.version · javaParameters"]
```

세 액션 모두 플러그인 선언 순서에 영향을 받지 않습니다. `plugins {}` 블록에서 `org.springframework.boot`를 먼저 쓰든 나중에 쓰든 대상 플러그인이 적용되는 순간 콜백이 실행됩니다.

## WarPluginAction이 실행 가능한 WAR를 조립하는 방식

기존 레거시 서블릿 컨테이너 배포와 단독 실행을 함께 요구받는 환경에서는 `war` 플러그인을 추가합니다. `WarPluginAction`이 `WarPlugin`을 감지하면 `bootWar` 태스크를 등록하고, 기본 `war` 태스크에는 `archiveClassifier = "plain"`을 지정해 산출물 이름이 겹치지 않게 분리합니다. 동시에 `bootArchives` Configuration의 산출물이 `.war`로 교체되어 `assemble`을 실행하면 `bootWar`와 `war`가 함께 동작합니다.

```kotlin
// build.gradle.kts
plugins {
    java
    war
    id("org.springframework.boot") version "3.5.16"
    id("io.spring.dependency-management") version "1.1.7"
}

java {
    toolchain {
        languageVersion = JavaLanguageVersion.of(21)
    }
}

repositories {
    mavenCentral()
}

dependencies {
    implementation("org.springframework.boot:spring-boot-starter-web")
    providedRuntime("org.springframework.boot:spring-boot-starter-tomcat")
}
```

외부 서블릿 컨테이너가 애플리케이션을 초기화하려면 `SpringBootServletInitializer`를 상속한 클래스를 함께 두어야 합니다.

```java
// src/main/java/com/example/war/ServletInitializer.java
package com.example.war;

import org.springframework.boot.builder.SpringApplicationBuilder;
import org.springframework.boot.web.servlet.support.SpringBootServletInitializer;

public class ServletInitializer extends SpringBootServletInitializer {

    @Override
    protected SpringApplicationBuilder configure(SpringApplicationBuilder application) {
        return application.sources(DemoWarApplication.class);
    }
}
```

핵심은 `providedRuntime`에 선언한 내장 Tomcat의 배치 위치입니다. `./gradlew assemble --no-daemon`으로 생성된 두 WAR 파일의 내부를 `jar tf`와 `unzip -p`로 비교하면 차이가 분명하게 드러납니다.

| 비교 항목 | `bootWar` (`exp-war-0.0.1-SNAPSHOT.war`) | `war` (`exp-war-0.0.1-SNAPSHOT-plain.war`) |
| :--- | :--- | :--- |
| `archiveClassifier` | `""` (`bootArchives` 등록) | `"plain"` (`WarPluginAction.classifyWarTask`) |
| 파일 크기 | 20M | 14M |
| `MANIFEST.MF` `Main-Class` | `org.springframework.boot.loader.launch.WarLauncher` | 없음 (`Manifest-Version: 1.0`만 기록) |
| `WEB-INF/lib/` JAR 수 | 26개 (Tomcat JAR **0개**) | 29개 (빈 starter JAR 4개 포함, `providedRuntime` 제외) |
| `WEB-INF/lib-provided/` JAR 수 | **4개** (`tomcat-embed-*` 3종 + `jakarta.annotation-api`) | **0개** (디렉터리 없음) |
| `java -jar` 단독 실행 | 가능 (`WarLauncher`가 `lib-provided`까지 로드) | 불가 (`no main manifest attribute`) |

`bootWar` 산출물의 `META-INF/MANIFEST.MF`와 `WEB-INF/lib-provided/`를 직접 확인한 결과입니다.

```text
# unzip -p build/libs/exp-war-0.0.1-SNAPSHOT.war META-INF/MANIFEST.MF
Manifest-Version: 1.0
Main-Class: org.springframework.boot.loader.launch.WarLauncher
Start-Class: com.example.war.DemoWarApplication
Spring-Boot-Version: 3.5.16
Spring-Boot-Classes: WEB-INF/classes/
Spring-Boot-Lib: WEB-INF/lib/

# jar tf build/libs/exp-war-0.0.1-SNAPSHOT.war | grep '^WEB-INF/lib-provided/'
WEB-INF/lib-provided/
WEB-INF/lib-provided/jakarta.annotation-api-2.1.1.jar
WEB-INF/lib-provided/tomcat-embed-websocket-10.1.55.jar
WEB-INF/lib-provided/tomcat-embed-core-10.1.55.jar
WEB-INF/lib-provided/tomcat-embed-el-10.1.55.jar
```

`WEB-INF/lib/`에는 Tomcat JAR가 하나도 들어가지 않고 4개만 `WEB-INF/lib-provided/`에 격리됩니다. 덕분에 외부 서블릿 컨테이너는 표준 규격에 따라 `WEB-INF/lib/`만 로드해 클래스 충돌을 피하고, 반대로 로컬이나 컨테이너에서 `java -jar`로 직접 실행할 때는 `WarLauncher`가 `WEB-INF/lib-provided/`까지 클래스패스에 올려 내장 Tomcat을 띄웁니다.

실제로 `java -jar build/libs/exp-war-0.0.1-SNAPSHOT.war --server.port=18087`로 실행하자 0.588초 만에 내장 Tomcat이 기동되었고 `/ping` 요청이 `ok-from-boot-war`를 반환했습니다. 다만 이번 검증에서는 아카이브 구조와 `ServletInitializer.class` 포함, `java -jar` 단독 기동까지 확인했으며, 외부 단독 Apache Tomcat 10.1.x 서버에 배포해 기동하는 단계는 로컬에 별도 Tomcat 인스턴스가 없어 실행하지 않았습니다.

## ApplicationPluginAction과 boot 배포판 생성 구조

실행 스크립트와 압축 배포본(`.tar`, `.zip`)이 필요해 Gradle 기본 `application` 플러그인을 적용하면 `ApplicationPluginAction`이 반응합니다. 이 액션은 기존 `main` 배포판 옆에 `boot`라는 새 배포판(`distributions["boot"]`, 기본 이름 `<project>-boot`)을 만들고 `bootStartScripts`, `bootDistTar`, `bootDistZip`, `installBootDist` 태스크를 자동 등록합니다.

```kotlin
// build.gradle.kts
plugins {
    application
    id("org.springframework.boot") version "3.5.16"
    id("io.spring.dependency-management") version "1.1.7"
}

application {
    mainClass = "com.example.app.DemoAppApplication"
    applicationDefaultJvmArgs = listOf("-Ddemo.greeting=hello-from-application-plugin")
}

dependencies {
    implementation("org.springframework.boot:spring-boot-starter-web")
}
```

한 가지 더 눈여겨볼 점은 `application.applicationDefaultJvmArgs`의 전파입니다. `ApplicationPluginAction`은 이 JVM 옵션을 `bootStartScripts`의 `DEFAULT_JVM_OPTS`뿐 아니라 `bootRun`과 `bootTestRun` 태스크의 `jvmArgs`에도 자동으로 복사합니다.

`./gradlew installBootDist installDist bootDistZip distZip --no-daemon`을 실행해 두 배포판의 구조를 비교한 결과는 다음과 같습니다.

| 비교 항목 | `installBootDist` (`distributions["boot"]`) | `installDist` (`distributions["main"]`) |
| :--- | :--- | :--- |
| 설치 경로 | `build/install/exp-application-boot/` | `build/install/exp-application/` |
| 배포 ZIP 크기 | 18M (`exp-application-boot-0.0.1-SNAPSHOT.zip`) | 18M (`exp-application-0.0.1-SNAPSHOT.zip`) |
| `lib/` JAR 구성 | **단일 `bootJar` 1개** (20M) | **35개 JAR 분산** (`-plain.jar` + 의존성 34개) |
| 셸 스크립트 크기 | `bin/exp-application` 5.2K (`.bat` 2.2K) | `bin/exp-application` 10K (`.bat` 4.4K) |
| 실행 명령 구조 | `java $DEFAULT_JVM_OPTS ... -jar "$JARPATH"` | 35개 경로를 나열한 `CLASSPATH=...`로 메인 클래스 실행 |

`installDist`가 의존성 JAR 35개를 모두 펼쳐 놓고 긴 `CLASSPATH` 문자열을 조립하는 반면, `installBootDist`는 커스텀 시작 스크립트 템플릿을 사용해 단일 `bootJar`만 `lib/`에 넣고 `-jar "$JARPATH"`로 실행합니다. 실제로 생성된 스크립트를 실행해 보면 `applicationDefaultJvmArgs`로 넘긴 시스템 프로퍼티가 그대로 전달됩니다.

```text
# ./build/install/exp-application-boot/bin/exp-application --spring.main.web-application-type=none
... INFO ... com.example.app.DemoAppApplication : Started DemoAppApplication in 0.382 seconds (process running for 0.547)
DEMO_OUTPUT greeting=hello-from-application-plugin
```

macOS 환경에서 검증했기 때문에 `exp-application.bat`은 생성 여부와 파일 크기(2.2K vs 4.4K)까지만 확인했고 Windows 환경에서의 실실행은 다루지 않았습니다.

## KotlinPluginAction의 버전 정렬과 javaParameters 자동화

Spring Boot 3.5.16의 BOM(`spring-boot-dependencies:3.5.16`)은 `<kotlin.version>` 기본값으로 `1.9.25`를 선언합니다. 그런데 최신 Kotlin 2.1.21 플러그인을 적용한 프로젝트에서 버전을 생략한 `implementation("org.jetbrains.kotlin:kotlin-reflect")`를 추가해도 `1.9.25`로 내려가지 않고 `2.1.21`이 선택됩니다.

`spring-boot-gradle-plugin-3.5.16.jar`의 `KotlinPluginAction` 바이트코드를 `javap -c`로 확인해 보면 `KotlinPluginWrapper` 감지 시 다음 세 메서드를 차례로 실행합니다.

1. `configureKotlinVersionProperty(Project)`: `project.extra.has("kotlin.version")`이 `false`일 때 현재 적용된 Kotlin 플러그인 버전(`2.1.21`)을 `project.extra["kotlin.version"]`에 기록합니다.
2. `enableJavaParametersOption(Project)`: 모든 `KotlinCompile` 태스크에 `javaParameters = true`를 설정합니다.
3. `repairDamageToAotCompileConfigurations(Project)`: `org.springframework.boot.aot` 플러그인이 함께 적용된 경우 AOT 컴파일 Configuration을 보정합니다(본 검증에서는 바이트코드 호출 경로만 확인했으며 AOT 실빌드는 수행하지 않았습니다).

이 자동 정렬이 실제로 어떻게 의존성 해석에 반영되는지 세 가지 조건으로 대조했습니다.

```kotlin
// kotlin-with-dm/build.gradle.kts
plugins {
    kotlin("jvm") version "2.1.21"
    id("org.springframework.boot") version "3.5.16"
    id("io.spring.dependency-management") version "1.1.7"
}

dependencies {
    implementation("org.springframework.boot:spring-boot-starter")
    implementation("org.jetbrains.kotlin:kotlin-reflect")
}
```

| 시나리오 | `project.extra["kotlin.version"]` | `kotlin-stdlib` 해석 | `kotlin-reflect` 해석 | `javaParameters` |
| :--- | :--- | :--- | :--- | :--- |
| `io.spring.dependency-management` (기본) | `2.1.21` (자동 설정) | `2.1.21` (`selected by rule`) | `2.1.21` (`Selected by rule`) | `true` |
| DM + `-Pkotlin.version=2.0.21` | `2.0.21` (사용자 값 유지) | — | `2.0.21` (`2.1.21 -> 2.0.21`) | `true` |
| `platform(SpringBootPlugin.BOM_COORDINATES)` | `2.1.21` (설정되나 미참조) | `2.1.21` (`1.9.25 -> 2.1.21`) | `2.1.21` (`1.9.25 -> 2.1.21`) | `true` |

`io.spring.dependency-management`를 쓸 때는 이 플러그인이 `project.extra["kotlin.version"]`을 읽어 BOM 프로퍼티를 덮어쓰기 때문에 `kotlin-stdlib`와 `kotlin-reflect`가 모두 규칙(`Selected by rule`)으로 `2.1.21`에 고정됩니다. 반대로 사용자가 `-Pkotlin.version=2.0.21`처럼 프로퍼티를 미리 지정하면 `extra.has("kotlin.version")`이 `true`가 되어 `KotlinPluginAction`이 덮어쓰지 않고 사용자 오버라이드를 존중합니다.

반면 `io.spring.dependency-management` 없이 Gradle 네이티브 `platform(SpringBootPlugin.BOM_COORDINATES)`를 쓰면 동작 경로가 달라집니다.

```text
# ./gradlew :kotlin-with-platform:dependencyInsight --configuration compileClasspath --dependency kotlin-reflect --no-daemon --quiet
org.jetbrains.kotlin:kotlin-reflect:2.1.21
   Selection reasons:
      - By constraint
      - By conflict resolution: between versions 2.1.21 and 1.9.25

org.jetbrains.kotlin:kotlin-reflect:1.9.25 -> 2.1.21
\--- org.springframework.boot:spring-boot-dependencies:3.5.16
```

Gradle의 `platform()`은 `project.extra["kotlin.version"]`을 읽지 않습니다. 그래서 BOM이 요구하는 `1.9.25` 제약이 그대로 유입된 뒤, Kotlin 플러그인이 추가한 `2.1.21`과의 버전 충돌 해소(`between versions 2.1.21 and 1.9.25`)를 거쳐 상위 버전인 `2.1.21`이 선택됩니다. 이번처럼 플러그인 버전이 BOM보다 높을 때는 결과가 같아 보이지만, 플러그인 버전이 BOM보다 낮거나 특정 버전으로 강제 다운그레이드해야 할 때는 `-Pkotlin.version`이 전혀 먹히지 않으므로 차이를 알고 있어야 합니다.

한편 `enableJavaParametersOption`의 효과는 컴파일된 `.class` 파일의 바이트코드로 바로 확인할 수 있습니다. 별도의 `freeCompilerArgs` 없이 컴파일한 뒤 `javap -v`를 실행하면 `MethodParameters` 속성에 파라미터 이름이 그대로 남아 있습니다.

```text
# javap -v kotlin-with-dm/build/classes/kotlin/main/com/example/kt/DemoKotlinApplication.class | grep -A 6 "MethodParameters:"
    MethodParameters:
      Name                           Flags
      userName
      repeatCount
```

Spring MVC의 `@RequestParam`, `@PathVariable`, Jackson 역직렬화처럼 런타임에 파라미터 이름을 리플렉션으로 읽는 기능은 이 옵션 덕분에 별도 컴파일러 플래그를 추가하지 않아도 동작합니다.

## 상황별 선택 기준과 쓰지 말아야 할 경우

세 플러그인의 반응형 연동은 편리하지만, 모든 프로젝트에 무작정 적용하면 빌드 산출물과 설정만 복잡해집니다. 배포 대상과 의존성 관리 방식에 따라 선택 기준을 나누어 두는 편이 안전합니다.

| 상황 | 권장 구성 | 이유 |
| :--- | :--- | :--- |
| Docker·Kubernetes 등 컨테이너 배포 | 기본 `bootJar` (`java` 플러그인만 사용) | `war`나 `application` 없이도 레이어드 JAR·Buildpacks로 가장 단순하게 배포 가능 |
| 외부 Tomcat·JBoss 배포와 로컬 단독 실행 병행 | `war` + `providedRuntime` + `ServletInitializer` | `bootWar`가 Tomcat을 `WEB-INF/lib-provided/`로 격리해 양쪽 요구를 동시에 충족 |
| VM·베어메탈 서버에 실행 스크립트·JVM 옵션 포함 압축 배포 | `application` + `bootDistZip`/`installBootDist` | 단일 `bootJar`와 표준 `DEFAULT_JVM_OPTS` 시작 스크립트를 한 번에 패키징 |
| Kotlin + `-Pkotlin.version` 오버라이드 필요 | `io.spring.dependency-management` 유지 | `KotlinPluginAction`이 채운 `extra["kotlin.version"]`과 사용자 오버라이드가 그대로 반영 |
| Gradle 네이티브 제약·Version Catalog 중심 멀티모듈 | `platform(SpringBootPlugin.BOM_COORDINATES)` | `extra` 프로퍼티 의존을 없애고 Gradle 표준 충돌 해소 규칙으로 일관성 유지 |

**쓰지 말아야 할 경우**도 분명합니다. 외부 서블릿 컨테이너를 쓰지 않는 신규 컨테이너 서비스에 관성적으로 `war` 플러그인을 넣으면 불필요한 `ServletInitializer`와 `-plain.war` 산출물만 늘어납니다. 마찬가지로 Docker 이미지 안에서 `java -jar app.jar`로 직접 띄우는 환경에 `application` 플러그인을 추가하면 쓰지 않는 `installDist`·`bootDistTar` 태스크와 셸 스크립트 유지 부담만 생깁니다. `platform()`을 쓰면서 `gradle.properties`에 `kotlin.version`을 적어 두고 버전이 바뀔 것이라 기대하는 구성 역시 피해야 합니다.

## 운영 함정과 적용 체크리스트

> **주의**: `war` 플러그인을 적용할 때 `spring-boot-starter-tomcat`을 `providedRuntime`으로 내리지 않으면 Tomcat JAR가 `WEB-INF/lib/`에 그대로 들어가 외부 서블릿 컨테이너와 클래스 충돌을 일으킵니다. 또한 `application` 플러그인을 함께 쓸 때 `installDist` 대신 `installBootDist`(또는 `bootDistZip`)를 CI 배포 산출물로 지정해야 35개 분산 JAR 대신 단일 실행 JAR 구조가 유지됩니다.
{: .prompt-warning }

실무 프로젝트에 위 세 플러그인을 적용하거나 기존 빌드를 점검할 때는 아래 항목을 차례로 확인하면 됩니다.

- **`war` 사용 시 `WEB-INF/lib-provided/` 검증**: `jar tf build/libs/*.war | grep tomcat`으로 Tomcat JAR가 `WEB-INF/lib/`가 아닌 `WEB-INF/lib-provided/`에만 있는지 확인합니다.
- **`application` 배포 산출물 확인**: CI 파이프라인이 `distZip`/`installDist`가 아닌 `bootDistZip`/`installBootDist`를 참조하는지, `applicationDefaultJvmArgs`가 `bootRun`과 배포 스크립트 양쪽에 의도대로 들어가는지 점검합니다.
- **Kotlin 버전 해석 경로 확인**: `platform()` 전환 후에는 `./gradlew dependencyInsight --configuration compileClasspath --dependency kotlin-reflect`로 의도한 버전이 어떤 이유로 선택되었는지 확인합니다.
- **중복 컴파일러 옵션 정리**: `KotlinPluginAction`이 이미 `javaParameters = true`를 켜 주므로 `build.gradle.kts`에 불필요하게 중복 선언된 `-java-parameters` 옵션이 있다면 정리해도 됩니다.

{% linkpreview "https://docs.spring.io/spring-boot/gradle-plugin/reacting.html" %}
