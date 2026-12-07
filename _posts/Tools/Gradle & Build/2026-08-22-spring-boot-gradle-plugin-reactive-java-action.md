---
title: "Spring Boot Gradle 플러그인의 반응형 아키텍처와 Java·BOM 연동 원리"
description: "org.springframework.boot Gradle 플러그인이 PluginApplicationAction으로 java와 BOM 플러그인에 반응해 bootJar·Configuration·의존성 제약을 조립하는 원리를 정리합니다."
date: 2026-08-22 10:00:00 +0900
tags: [gradle, spring-boot, build-tools, java]
alt_url: /en/posts/spring-boot-gradle-plugin-reactive-java-action/
mermaid: true
---

> `org.springframework.boot` Gradle 플러그인은 단독으로 적용하면 `bootJar`나 `bootRun`을 만들지 않습니다. `java`나 `io.spring.dependency-management` 같은 다른 플러그인의 적용을 감지해 태스크·Configuration·BOM 제약을 동적으로 조립하는 반응형 구조를 실행 결과와 소스로 확인했습니다.

> 본문의 실험과 소스 대조는 **Gradle 8.14.8**, **OpenJDK 21.0.12.1 LTS**, **Spring Boot 3.5.16**, **`io.spring.dependency-management` 1.1.7** 환경에서 진행했습니다. Spring Boot 4.x 및 Gradle 9.x의 세부 변경 사항은 이 검증 범위에 포함하지 않습니다.
{: .prompt-info }

멀티모듈 Gradle 프로젝트에서 루트 프로젝트나 라이브러리 모듈에 `org.springframework.boot`를 적용하다 보면 예상과 다른 동작을 자주 마주칩니다. 플러그인을 선언했는데 `bootJar` 태스크가 없거나, 버전을 생략한 스타터 의존성이 갑자기 해석되지 않거나, `spring-boot-devtools`가 테스트와 패키징에서 어떻게 걸러지는지 헷갈리는 경우입니다.

이 동작들은 모두 Spring Boot Gradle 플러그인이 채택한 **반응형(Reactive) `PluginApplicationAction` 아키텍처**에서 비롯됩니다.

## 단독 적용 시 아무 태스크도 생기지 않는 이유

`build.gradle.kts`에 `java` 플러그인 없이 `org.springframework.boot`만 단독으로 선언하면 실행 가능한 Boot 태스크가 단 하나도 생성되지 않습니다.

```kotlin
// build.gradle.kts
plugins {
    id("org.springframework.boot") version "3.5.16"
}
```

이 상태에서 `./gradlew tasks --all --no-daemon`과 `./gradlew dependencies --no-daemon`을 실행하면 기본 Gradle 도움말·래퍼 태스크 외에 `bootJar`, `bootRun`, `bootTestRun`, `bootBuildImage`는 보이지 않습니다. Configuration 역시 비가해석(`canBeResolved = false`, 출력상 `(n)`) 상태인 `bootArchives` 하나만 존재합니다.

```text
> Task :dependencies

------------------------------------------------------------
Root project 's1-boot-only'
------------------------------------------------------------

bootArchives - Configuration for Spring Boot archive artifacts. (n)
No dependencies
```

`spring-boot-gradle-plugin-3.5.16`의 `SpringBootPlugin.apply(Project)` 소스를 확인하면 이유가 명확합니다. `apply()`는 다음 세 단계만 수행합니다.

1. `createExtension(project)`: `springBoot` DSL Extension 생성
2. `createBootArchivesConfiguration(project)`: `bootArchives` Configuration 생성
3. `registerPluginActions(project, bootArchives)`: 7개의 `PluginApplicationAction` 콜백 등록

등록되는 7개 액션은 `JavaPluginAction`, `WarPluginAction`, `DependencyManagementPluginAction`, `ApplicationPluginAction`, `KotlinPluginAction`, `NativeImagePluginAction`, `CycloneDxPluginAction`입니다. 각 액션은 `project.getPlugins().withType(pluginClass, (plugin) -> action.execute(project))`로 연결됩니다.

```mermaid
flowchart TD
    A["SpringBootPlugin.apply()"] --> B["springBoot Extension · bootArchives 생성"]
    B --> C["plugins.withType() 콜백 7종 등록"]
    C -->|"JavaPlugin 감지"| D["JavaPluginAction\nbootJar · bootRun · dev/prod Configuration"]
    C -->|"DependencyManagementPlugin 감지"| E["DependencyManagementPluginAction\nBOM_COORDINATES 자동 import"]
    C -->|"War · Kotlin · Native · CycloneDX 등"| F["나머지 5개 Action 동적 반응"]
```

이 설계 덕분에 플러그인 적용 순서와 무관하게 연동이 동작합니다. 또한 `KotlinPlugin`이나 `NativeImagePlugin`처럼 빌드 스크립트 클래스패스에 없는 선택적 플러그인은 `withPluginClassOfAction` 내부의 `try / catch (Throwable)`가 조용히 건너뛰므로 불필요한 클래스패스 의존성을 강제하지 않습니다.

## JavaPluginAction이 태스크와 Configuration을 조립하는 순서

`plugins` 블록에 `java`를 추가하는 즉시 `JavaPluginAction`이 반응합니다.

```kotlin
// build.gradle.kts (핵심 발췌)
import org.springframework.boot.gradle.plugin.SpringBootPlugin
import org.springframework.boot.gradle.tasks.bundling.BootJar

plugins {
    java
    id("org.springframework.boot") version "3.5.16"
}

dependencies {
    val bootBom = platform(SpringBootPlugin.BOM_COORDINATES)
    implementation(bootBom)
    developmentOnly(bootBom)
    testAndDevelopmentOnly(bootBom)

    implementation("org.springframework.boot:spring-boot-starter-web")
    developmentOnly("org.springframework.boot:spring-boot-devtools")
    testAndDevelopmentOnly("org.springframework.boot:spring-boot-docker-compose")
}
```

이 설정으로 `./gradlew tasks --all --no-daemon`을 실행하면 `bootRun`, `bootTestRun`, `bootBuildImage`, `bootJar`, `resolveMainClassName`, `resolveTestMainClassName` 태스크가 즉시 등록됩니다. 동시에 개발·테스트·운영 의존성을 분리하는 3개 Configuration(`developmentOnly`, `testAndDevelopmentOnly`, `productionRuntimeClasspath`)도 생성됩니다. (`testAndDevelopmentOnly`는 Spring Boot 3.2.0부터 도입되었습니다.)

핵심은 `JavaPluginAction.execute()` 내부의 호출 순서입니다.

1. `configureProductionRuntimeClasspathConfiguration`: `runtimeClasspath`의 현재 상위 Configuration 목록(`getExtendsFrom()`)을 `productionRuntimeClasspath`에 복사하고, `shouldResolveConsistentlyWith(runtimeClasspath)`로 버전 일관성 제약을 겁니다. **이 시점에는 아직 개발 전용 Configuration이 `runtimeClasspath`에 연결되기 전입니다.**
2. `configureDevelopmentOnlyConfiguration`: `runtimeClasspath.extendsFrom(developmentOnly)`를 연결합니다.
3. `configureTestAndDevelopmentOnlyConfiguration`: `runtimeClasspath.extendsFrom(testAndDevelopmentOnly)`와 `testImplementation.extendsFrom(testAndDevelopmentOnly)`를 함께 연결합니다.

위 예제에서 각 Configuration을 `./gradlew dependencies --configuration <이름> --no-daemon`으로 조회한 실제 결과는 다음과 같습니다.

```text
=== runtimeClasspath ===
+--- org.springframework.boot:spring-boot-devtools -> 3.5.16
+--- org.springframework.boot:spring-boot-starter-web -> 3.5.16
\--- org.springframework.boot:spring-boot-docker-compose -> 3.5.16

=== testRuntimeClasspath ===
+--- org.springframework.boot:spring-boot-starter-web -> 3.5.16
\--- org.springframework.boot:spring-boot-docker-compose -> 3.5.16

=== productionRuntimeClasspath ===
+--- org.springframework.boot:spring-boot-starter-web -> 3.5.16
+--- org.springframework.boot:spring-boot-starter-web:{strictly 3.5.16} -> 3.5.16 (c)
```

`productionRuntimeClasspath`에 `{strictly 3.5.16}` 제약(`(c)`)이 붙은 것은 `shouldResolveConsistentlyWith(runtimeClasspath)` 때문입니다. 덕분에 개발 전용 의존성이 제외되더라도 나머지 운영 라이브러리의 버전 해석 결과는 로컬 `runtimeClasspath`와 일관되게 유지됩니다.

| 선언 위치 (라이브러리) | `runtimeClasspath` (`bootRun`) | `testRuntimeClasspath` (`test`, `bootTestRun`) | `productionRuntimeClasspath` | 기본 `bootJar` | 커스텀 `bootJar` (`developmentOnly` 포함) |
| :--- | :---: | :---: | :---: | :---: | :---: |
| `implementation` (`spring-boot-starter-web`) | 포함 | 포함 | 포함 (`{strictly 3.5.16}`) | 포함 (전이 JAR) | 포함 |
| `developmentOnly` (`spring-boot-devtools`) | 포함 | 제외 | 제외 | 제외 | 포함 (`spring-boot-devtools-3.5.16.jar`) |
| `testAndDevelopmentOnly` (`spring-boot-docker-compose`) | 포함 | 포함 | 제외 | 제외 | 제외 |

## bootJar 클래스패스 계산과 JarTypeFileSpec 필터링

`bootJar`가 실행 가능한 Fat JAR을 패키징할 때 어떤 기준으로 `BOOT-INF/lib/`를 추려내는지 `JavaPluginAction.configureBootJarTask`에서 직접 확인할 수 있습니다.

```java
// JavaPluginAction.java (Spring Boot 3.5.16)
Callable<FileCollection> classpath = () -> mainSourceSet.getRuntimeClasspath()
    .minus((developmentOnly.minus(productionRuntimeClasspath)))
    .minus((testAndDevelopmentOnly.minus(productionRuntimeClasspath)))
    .filter(new JarTypeFileSpec());
```

여기서 눈여겨볼 지점이 두 가지입니다.

첫째, 단순히 `developmentOnly`를 빼지 않고 `developmentOnly.minus(productionRuntimeClasspath)` 차집합을 뺍니다. 만약 개발 전용 라이브러리가 `implementation` 등 운영 의존성과 전이적으로 겹치는 공통 라이브러리를 갖고 있다면, 그 공통 라이브러리까지 `bootJar`에서 지워지는 사고를 막기 위해서입니다.

둘째, 마지막 `.filter(new JarTypeFileSpec())`가 `MANIFEST.MF`에 `Spring-Boot-Jar-Type: dependencies-starter` 메타데이터가 적힌 스타터 JAR 자체를 제외합니다. 실제로 위 예제에서 `./gradlew clean bootJar --no-daemon`을 실행해 `jar tf`로 `BOOT-INF/lib/`를 열어보면 `spring-boot-starter-web-3.5.16.jar`는 없고, 대신 `spring-webmvc-6.2.19.jar`, `spring-web-6.2.19.jar`, `tomcat-embed-core` 같은 실제 구현 JAR **31개**만 들어 있습니다. (`bootJar`와 일반 라이브러리 JAR·`shadowJar` 패키징 구조의 차이는 [내부 SDK 배포에서 ShadowJar와 BootJar를 구분해 써야 하는 이유](/posts/gradle-shadowjar-vs-bootjar-internal-sdk/)에서 별도로 다룹니다.)

원격 디버깅이나 특수 환경에서 `developmentOnly`만 의도적으로 `bootJar`에 포함해야 한다면 `bootJar` 태스크의 `classpath`에 추가합니다.

```kotlin
// build.gradle.kts
tasks.named<BootJar>("bootJar") {
    classpath(configurations.developmentOnly)
}
```

이 옵션을 켜고 다시 빌드한 뒤 기본 `bootJar`와 `BOOT-INF/lib/` 목록을 `diff -u`로 비교하면 JAR 개수가 31개에서 32개로 늘어나며 `spring-boot-devtools-3.5.16.jar` 1개만 추가되고 `spring-boot-docker-compose`는 여전히 제외됩니다.

```diff
--- bootjar-default-libs.txt (31 JARs)
+++ bootjar-devonly-libs.txt (32 JARs)
@@ -19,6 +19,7 @@
 BOOT-INF/lib/spring-beans-6.2.19.jar
 BOOT-INF/lib/spring-boot-3.5.16.jar
 BOOT-INF/lib/spring-boot-autoconfigure-3.5.16.jar
+BOOT-INF/lib/spring-boot-devtools-3.5.16.jar
 BOOT-INF/lib/spring-boot-jarmode-tools-3.5.16.jar
 BOOT-INF/lib/spring-context-6.2.19.jar
 BOOT-INF/lib/spring-core-6.2.19.jar
```

## DependencyManagementPluginAction과 네이티브 platform() 비교

`org.springframework.boot` 플러그인 자체는 BOM(Bill of Materials)을 적용하지 않습니다. `java`와 `org.springframework.boot`만 적용한 상태에서 `io.spring.dependency-management`와 `platform(...)`을 모두 빼고 버전 없는 의존성을 선언하면 `./gradlew compileJava --no-daemon`이 종료 코드 `1`로 실패합니다.

```text
> Task :compileJava FAILED

* What went wrong:
Execution failed for task ':compileJava'.
> Could not resolve all files for configuration ':compileClasspath'.
   > Could not find org.springframework.boot:spring-boot-starter:.
```

여기에 `id("io.spring.dependency-management") version "1.1.7"`만 추가하면 별도의 `dependencyManagement { imports { ... } }` 블록을 적지 않아도 빌드가 통과합니다. `DependencyManagementPluginAction`이 `DependencyManagementPlugin` 적용을 감지해 `SpringBootPlugin.BOM_COORDINATES`(`org.springframework.boot:spring-boot-dependencies:3.5.16`)를 자동 import하기 때문입니다.

```java
// DependencyManagementPluginAction.java (Spring Boot 3.5.16)
final class DependencyManagementPluginAction implements PluginApplicationAction {

    @Override
    public void execute(Project project) {
        project.getExtensions()
            .findByType(DependencyManagementExtension.class)
            .imports((importsHandler) -> importsHandler.mavenBom(SpringBootPlugin.BOM_COORDINATES));
    }

    @Override
    public Class<? extends Plugin<Project>> getPluginClass() {
        return DependencyManagementPlugin.class;
    }
}
```

반대로 `io.spring.dependency-management` 플러그인을 제거하고 Gradle 네이티브 `implementation(platform(SpringBootPlugin.BOM_COORDINATES))`를 선언해도 `compileJava`는 동일하게 성공합니다. 다만 `./gradlew dependencyInsight --dependency spring-boot-starter --configuration compileClasspath --no-daemon`으로 확인해 보면 내부 버전 해석 방식이 다릅니다.

```text
# io.spring.dependency-management 자동 반응
org.springframework.boot:spring-boot-starter:3.5.16 (selected by rule)
org.springframework.boot:spring-boot-starter -> 3.5.16
\--- compileClasspath

# Gradle 네이티브 platform(SpringBootPlugin.BOM_COORDINATES)
org.springframework.boot:spring-boot-starter:3.5.16 (by constraint)
org.springframework.boot:spring-boot-starter:3.5.16
\--- org.springframework.boot:spring-boot-dependencies:3.5.16
     \--- compileClasspath
```

`io.spring.dependency-management`는 플러그인의 resolution rule로 버전을 주입(`selected by rule`)하고, 네이티브 `platform()`은 `spring-boot-dependencies`를 Gradle 의존성 그래프 노드로 올려 표준 제약(`by constraint`)으로 해결합니다. (사내 공통 BOM과 Version Catalog를 조합하는 패턴은 [공용 Version Catalog와 사내 BOM으로 멀티 레포지토리 의존성 통일하기](/posts/gradle-shared-version-catalog-and-company-bom/)를 참고할 수 있습니다.)

| 비교 항목 | `io.spring.dependency-management` | Gradle 네이티브 `platform(SpringBootPlugin.BOM_COORDINATES)` |
| :--- | :--- | :--- |
| 버전 해석 방식 | 플러그인 resolution rule (`selected by rule`) | Gradle 표준 constraint (`by constraint`) |
| 적용 범위 | 프로젝트의 모든 Configuration에 전역 적용 | 선언한 Configuration과 이를 상속하는 계층에만 적용 |
| Maven `<exclusions>` 처리 | Maven BOM의 exclusion 규칙을 그대로 모방 | Gradle 표준 모듈 메타데이터/충돌 해결 규칙 우선 |
| 버전 오버라이드 | `ext["...version"]` 프로퍼티 문법 지원 | Version Catalog·`enforcedPlatform`·직접 제약 선언 |
| 권장 상황 | 기존 Maven 프로퍼티 오버라이드에 의존하는 레거시 프로젝트 | 신규 Gradle 프로젝트, 사내 BOM·Version Catalog 통합 환경 |

**언제 쓰지 말아야 하는가**: 신규 Gradle 프로젝트에서 Maven식 `ext["...version"]` 오버라이드가 필요 없는데도 관성적으로 `io.spring.dependency-management`를 추가하면, Gradle 네이티브 의존성 제약 모델과 플러그인의 resolution rule이 겹쳐 `dependencyInsight` 추적이 번거로워집니다. 반대로 기존 팀 컨벤션이 `ext` 프로퍼티 오버라이드에 깊게 의존하고 있다면, 모든 Configuration의 `platform()` 선언 위치를 정리하기 전에 성급히 네이티브 `platform()`으로 전환하지 않는 편이 안전합니다.

## 실무 적용 시 주의할 운영 함정

실제 프로젝트에 위 원리를 적용할 때 자주 부딪히는 함정 세 가지를 짚어둡니다.

> **주의: 네이티브 `platform()` 사용 시 `developmentOnly`·`testAndDevelopmentOnly` 누락**
> `io.spring.dependency-management`는 모든 Configuration에 BOM을 전역 적용하지만, Gradle 네이티브 `platform()`은 선언한 Configuration 계층에만 적용됩니다. `JavaPluginAction`이 `bootJar` 클래스패스를 계산할 때 `developmentOnly`와 `testAndDevelopmentOnly`를 직접 해석하므로, 네이티브 `platform()`만 쓸 때는 `implementation`뿐 아니라 `developmentOnly`, `testAndDevelopmentOnly`(필요 시 `annotationProcessor`)에도 `platform(SpringBootPlugin.BOM_COORDINATES)`를 선언해야 버전 생략이 실패하지 않습니다.
{: .prompt-warning }

1. **간접 `java` 플러그인 적용에 의한 자동 활성화**: `build.gradle.kts`에 `java`를 직접 적지 않았더라도 `kotlin("jvm")`, `groovy`, `application`처럼 내부적으로 `java` 플러그인을 적용하는 플러그인이 있으면 `JavaPluginAction`이 즉시 실행됩니다. 공통 라이브러리 모듈에서 `bootJar`를 비활성화하고 일반 `jar`만 발행하려면 `org.springframework.boot`를 `apply false`로 두거나 `tasks.bootJar { enabled = false }`, `tasks.jar { enabled = true }`를 명시해야 합니다.
2. **`bootJar` 검증 시 스타터 JAR 이름 검색 착각**: `jar tf` 출력에서 `spring-boot-starter-web` 문자열이 보이지 않는다고 의존성이 빠진 것이 아닙니다. `JarTypeFileSpec`이 `dependencies-starter` 타입의 메타 JAR만 제거한 것이므로 `spring-webmvc`, `tomcat-embed-core` 같은 실제 라이브러리 JAR 기준으로 검증해야 정확합니다.
3. **Configuration 간 버전 불일치 오해**: `productionRuntimeClasspath`에 `{strictly ...}` 제약이 출력되는 것은 사용자가 강제 잠금을 건 것이 아니라 `JavaPluginAction`의 `shouldResolveConsistentlyWith(runtimeClasspath)`가 정상 작동하고 있다는 신호입니다.

## 정리 및 점검 체크리스트

`org.springframework.boot` 플러그인은 필요한 기능을 미리 다 만들어두는 대신 `PluginApplicationAction`으로 다른 플러그인에 반응해 태스크와 Configuration을 조립합니다. 이 구조를 이해하면 멀티모듈 구성이나 BOM 전환 시 불필요한 시행착오를 줄일 수 있습니다.

- [ ] `bootJar`가 필요 없는 라이브러리 모듈에 `org.springframework.boot`와 `java`(또는 `kotlin("jvm")`)가 함께 적용되어 있지 않은지 확인했는가?
- [ ] 로컬 전용 도구(`spring-boot-devtools`)는 `developmentOnly`에, 테스트와 로컬 실행 모두 필요한 도구(`spring-boot-docker-compose`)는 `testAndDevelopmentOnly`에 구분해 선언했는가?
- [ ] `io.spring.dependency-management` 대신 네이티브 `platform(SpringBootPlugin.BOM_COORDINATES)`를 쓸 때 `developmentOnly`·`testAndDevelopmentOnly`·`annotationProcessor`에도 `platform(...)`을 선언했는가?
- [ ] `bootJar` 내부 JAR 검증 시 스타터 메타 JAR 대신 전이된 실제 구현 JAR과 `./gradlew dependencyInsight` 출력을 기준으로 확인했는가?

{% linkpreview "https://docs.spring.io/spring-boot/gradle-plugin/reacting.html" %}
{% linkpreview "https://docs.spring.io/spring-boot/gradle-plugin/managing-dependencies.html" %}
