---
title: "Spring Boot buildSrc의 BomPlugin과 StarterPlugin 구현"
description: "Spring Boot 본체 buildSrc의 BomPlugin과 StarterPlugin 패턴을 Gradle 8.14.3에서 최소 구현해 BOM 생성, 버전 문서화, 스타터 규약 검증, Configuration Cache 호환을 확인합니다."
date: 2026-08-18 10:00:00 +0900
tags: [gradle, spring-boot, build-tools, java, architecture]
alt_url: /en/posts/spring-boot-buildsrc-bom-and-starter-plugins/
mermaid: true
---

> 사내 멀티모듈 플랫폼에서 BOM 버전 표와 Starter 모듈 규약을 수동으로 관리하면 POM, 문서, 의존성 스코프가 금세 어긋납니다. Spring Boot 본체 `buildSrc`의 `BomPlugin`과 `StarterPlugin` 패턴을 Gradle 8.14.3 `build-logic`으로 재현해 단일 선언으로 BOM·문서·검증·`META-INF/spring.provides`를 자동화하고 Configuration Cache 재사용까지 확인한 결과를 정리합니다.

> 본 글의 코드와 실행 로그는 macOS(arm64), OpenJDK 21.0.12.1 LTS, Gradle 8.14.3 환경에서 Maven Central 실제 의존성(`jackson-databind:2.18.3`, `guava:33.4.0-jre`, `slf4j-api:2.0.16`)을 해석·빌드해 확인했습니다.
{: .prompt-info }

## BOM과 Starter 규약을 코드로 강제하는 이유

플랫폼 팀이 공통 BOM과 여러 Starter 모듈을 운영하다 보면 비슷한 운영 사고가 반복됩니다. `java-platform` 모듈에 라이브러리 버전을 올렸지만 위키나 README 버전 표는 갱신하지 않아 서비스 팀과 버전이 어긋나고, 의존성 묶음 역할만 해야 할 Starter 모듈에 유틸리티 클래스가 슬그머니 들어가거나 `api` 대신 `implementation`으로 선언되어 소비자가 필요한 클래스를 컴파일 타임에 찾지 못하는 문제입니다.

Spring Boot 본체 저장소(`spring-projects/spring-boot`)는 수십 개의 Starter와 방대한 `spring-boot-dependencies` BOM을 리뷰어의 눈에만 의존하지 않고 `buildSrc` 내부의 `BomPlugin`과 `StarterPlugin`으로 통제합니다. [멀티모듈 `build-logic` 컨벤션 플러그인](/posts/gradle-build-logic-convention-plugin-multimodule/)과 [사내 BOM 설계](/posts/gradle-shared-version-catalog-and-company-bom/)를 한 단계 확장해, BOM 선언을 단일 진실 공급원(Single Source of Truth)으로 삼고 Starter 규약을 `check` 태스크에 묶어 빌드 타임에 차단하는 구조입니다.

```mermaid
flowchart TD
    A["build-logic<br/>(BomPlugin / StarterPlugin)"] -->|"BOM DSL"| B["company-dependencies<br/>(.pom + managed-versions.md)"]
    A -->|"Starter 규약"| C["company-starter-web<br/>(validateStarter + spring.provides)"]
    B -->|"platform()"| D["company-consumer-app<br/>(버전 없는 의존성 해석)"]
    B -->|"api(platform())"| C
```

이 패턴을 검증하기 위해 `build-logic`에 `com.example.bom`(`BomPlugin`)과 `com.example.starter`(`StarterPlugin`)를 작성하고, BOM 모듈(`company-dependencies`), 소비자 앱(`company-consumer-app`), 베이스 스타터(`company-starter-core`), 기능 스타터(`company-starter-web`) 4개 모듈로 멀티프로젝트를 구성했습니다.

## BomPlugin: 커스텀 DSL로 BOM과 버전 문서 동시 생성

`java-platform`만 쓰면 `dependencies { constraints { api("...") } }`에 좌표를 나열하는 것으로 끝납니다. 하지만 라이브러리별 버전 문서를 자동 생성하거나 그룹 단위로 모듈을 묶어 관리하려면 확장 DSL이 필요합니다.

핵심 설계는 `afterEvaluate`를 쓰지 않는 것입니다. `BomExtension.library(...)`가 호출되는 즉시 `dependencies.getConstraints().add("api", coordinates)`로 `java-platform` 제약을 등록하면서, 동시에 `Serializable` 불변 값 객체 `ManagedLibrary`를 `ListProperty<ManagedLibrary>`에 쌓습니다. Gradle의 Provider API를 통해 이 `ListProperty`를 문서 생성 태스크의 `@Input`에 바로 연결하면 평가 순서 문제와 Configuration Cache 직렬화 문제를 한꺼번에 피할 수 있습니다.

```java
// build-logic/src/main/java/com/example/buildlogic/bom/BomExtension.java (핵심 발췌)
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

`BomPlugin`은 `JavaPlatformPlugin`과 `MavenPublishPlugin`을 함께 적용해 `javaPlatform` 컴포넌트 기반의 `bom` Maven Publication을 등록하고, `GenerateBomReportTask`를 `generateBomReport` 태스크로 지연 등록(`register`)합니다.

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

`GenerateBomReportTask`는 `@Input ListProperty<ManagedLibrary> getLibraries()`와 `@OutputFile RegularFileProperty getOutputFile()`만 선언하므로, 선언 목록이 바뀌지 않으면 Gradle 업투데이트(UP-TO-DATE) 검사가 그대로 동작합니다. BOM 모듈은 아래와 같이 라이브러리 이름·버전·모듈 목록만 선언하면 됩니다.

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

`generatePomFileForBomPublication`, `generateBomReport`, 그리고 `implementation(platform(project(":company-dependencies")))`로 BOM을 참조하는 `company-consumer-app:compileJava`를 실행하면 세 가지 산출물이 한 번에 검증됩니다.

먼저 `company-dependencies/build/publications/bom/pom-default.xml`에 `<packaging>pom</packaging>`과 5개 `<dependencyManagement>` 항목이 생성됩니다.

```xml
<!-- company-dependencies/build/publications/bom/pom-default.xml (발췌) -->
<packaging>pom</packaging>
<dependencyManagement>
  <dependencies>
    <dependency>
      <groupId>com.fasterxml.jackson.core</groupId>
      <artifactId>jackson-databind</artifactId>
      <version>2.18.3</version>
    </dependency>
    <!-- jackson-core, jackson-annotations, guava:33.4.0-jre, slf4j-api:2.0.16 동일 형식 -->
  </dependencies>
</dependencyManagement>
```

동시에 `company-dependencies/build/reports/bom/managed-versions.md`에는 정렬된 Markdown 버전 표가 출력됩니다.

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

소비자 모듈에서 버전을 생략하고 선언한 `jackson-databind`와 `guava`에 대해 `dependencyInsight`를 실행하면 `project :company-dependencies`의 제약으로 버전이 해석되었음을 확인할 수 있습니다.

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

`guava` 역시 동일하게 `com.google.guava:guava:33.4.0-jre (by constraint)`로 해석되어 `compileJava`가 통과했습니다.

## StarterPlugin: 소스 유입 차단과 spring.provides 패키징

Spring Boot 생태계에서 Starter 모듈은 자동 설정이나 비즈니스 로직을 직접 품지 않고 의존성 조합만 노출하는 메타 모듈입니다. 실제 구현 코드는 별도 `autoconfigure` 또는 `core` 모듈에 두고, Starter는 `api` 스코프로 필요한 의존성만 조합합니다.

`StarterPlugin`은 이 규약을 두 태스크로 자동화합니다.

1. **`validateStarter` (`check`에 자동 연결)**: `src/main/java`와 `src/main/kotlin`의 소스 파일 유입 여부, 필수 베이스 스타터(`company-starter-core`)의 `api` 선언 여부, 금지 스코프(`implementation`, `runtimeOnly`) 사용 여부를 검사해 위반이 있으면 모든 항목을 모아 `GradleException`으로 빌드를 중단합니다.
2. **`generateSpringProvides` (`jar`에 자동 연결)**: `api` 의존성 중 `Category.REGULAR_PLATFORM`과 `Category.ENFORCED_PLATFORM` 속성을 가진 BOM 플랫폼 의존성을 걸러낸 뒤, 나머지 아티팩트 이름을 정렬해 `META-INF/spring.provides`를 생성하고 최종 JAR의 `META-INF` 디렉터리에 패키징합니다.

Configuration Cache를 깨뜨리지 않으려면 태스크 액션 내부에서 `project.getConfigurations()`를 직접 읽지 않아야 합니다. 아래처럼 설정 단계에서 `project.provider(...)`로 의존성 이름 목록(`List<String>`)만 추출해 `ListProperty<String>`에 바인딩하면, 실행 단계에는 직렬화 가능한 문자열 목록만 남습니다.

```java
// build-logic/src/main/java/com/example/buildlogic/starter/StarterPlugin.java (핵심 발췌)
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

의도적으로 두 가지 규약 위반을 만들어 `./gradlew :company-starter-web:check --no-daemon`을 실행한 결과입니다.

첫 번째로 `company-starter-web/src/main/java` 아래에 `AccidentalService.java`를 1개 추가하자 `validateStarter`가 즉시 실패(종료 코드 1)하며 문제 파일명을 보고했습니다.

```text
> Task :company-starter-web:validateStarter FAILED

* What went wrong:
Execution failed for task ':company-starter-web:validateStarter'.
> Starter validation failed:
   - Starter module must not contain main source files, found: [AccidentalService.java]
```

두 번째로 `company-starter-web/build.gradle.kts`에서 `api(project(":company-starter-core"))`를 빼고 `implementation("org.slf4j:slf4j-api")`를 추가하자 두 위반이 한 번에 리포트되며 빌드가 중단(종료 코드 1)되었습니다.

```text
> Task :company-starter-web:validateStarter FAILED

* What went wrong:
Execution failed for task ':company-starter-web:validateStarter'.
> Starter validation failed:
   - Starter module must declare required base starter in 'api': company-starter-core
   - Starter module must not declare dependencies in forbidden scopes (use 'api'): [implementation:slf4j-api]
```

위반을 모두 되돌리고 `:company-starter-web:check`와 `:company-starter-web:jar`를 실행하면 빌드가 통과합니다. 생성된 JAR을 `jar tf`와 `unzip -p`로 열어보면 클래스 파일은 0개이고, `platform(project(":company-dependencies"))`가 제외된 `META-INF/spring.provides`만 깔끔하게 패키징되어 있습니다.

```text
$ jar tf company-starter-web/build/libs/company-starter-web-1.0.0.jar
META-INF/
META-INF/MANIFEST.MF
META-INF/spring.provides

$ unzip -p company-starter-web/build/libs/company-starter-web-1.0.0.jar META-INF/spring.provides
provides: company-starter-core,guava,jackson-databind
```

베이스 스타터(`company-starter-core`, `requireBaseStarter = false`)의 JAR에서도 `provides: slf4j-api`가 동일하게 패키징되었습니다.

## Configuration Cache 호환과 파일 변경 감지

사내 플러그인은 기능이 맞아도 Configuration Cache를 깨뜨리면 CI와 로컬 빌드 속도를 깎아먹습니다. `clean` 이후 BOM 생성, 소비자 컴파일, Starter 검증·JAR 태스크를 묶어 `--configuration-cache --no-daemon`으로 2회 연속 실행해 캐시 저장과 재사용을 확인했습니다.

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

내장 `GenerateMavenPom` 태스크는 Gradle 기본 정책상 매번 실행되지만 Configuration Cache 재사용에는 영향을 주지 않으며, 커스텀 태스크(`generateBomReport`, `validateStarter`, `generateSpringProvides`)는 모두 `UP-TO-DATE`로 건너뛰어 2초에서 1초로 단축되었습니다.

캐시가 저장된 상태에서 `company-starter-web/src/main/java`에 `LateAdded.java`를 추가하고 `--configuration-cache`로 `check`를 다시 실행했을 때도 `@InputFiles` 변경을 감지해 `validateStarter FAILED`(종료 코드 1)로 차단했고, 파일을 삭제한 뒤 재실행하자 기존 캐시를 그대로 재사용하며 `BUILD SUCCESSFUL`(1초)로 복구되었습니다.

## 대안 비교와 Spring Boot 본체 대비 한계

BOM과 Starter 규약을 관리하는 방식은 조직 규모와 모듈 수에 따라 선택이 달라집니다.

| 관리 방식 | 적합한 상황 | 장점 | 단점 및 주의점 |
| :--- | :--- | :--- | :--- |
| **수동 `java-platform` + PR 리뷰** | BOM 1개, Starter 1~3개 소규모 팀 | 플러그인 유지보수 비용 0, 학습 곡선 낮음 | 버전 문서 누락, Starter 소스 유입을 사람이 놓치기 쉬움 |
| **저장소 내부 `build-logic` 커스텀 플러그인** | 단일 모노레포 내 모듈 10개 이상, Starter 3개 이상 | 단일 선언으로 POM·문서·검증 일원화, `check` 강제 | DSL 변경 시 `build-logic` 코드와 테스트 함께 관리 필요 |
| **배포형 Gradle 플러그인(별도 저장소)** | 여러 서비스 저장소가 동일한 BOM·Starter 규약을 공유 | 조직 전체 표준 버전 관리, 중앙 배포 가능 | 플러그인 버전 업그레이드 배포 파이프라인 필요 |

**언제 쓰지 말아야 하는가**: 관리할 외부 라이브러리가 10개 미만이고 Starter 모듈이 1~2개뿐이라면 커스텀 `BomPlugin`과 `StarterPlugin`은 과한 추상화입니다. 이런 규모에서는 표준 `java-platform` + Version Catalog(`libs.versions.toml`)와 간단한 PR 체크리스트만으로 충분합니다.

또한 이 글의 최소 구현과 **Spring Boot 본체 `buildSrc` 구현의 차이**를 구분해야 합니다.
- **Spring Boot 본체 `BomPlugin`**: 단순 `api` constraint 등록을 넘어 `pom.withXml` 기반의 Maven `<properties>` 버전 프로퍼티 주입, 외부 BOM import(`allowDependencies()`), 라이브러리 업그레이드 정책(`upgrade.policy`) 및 `bomr` 자동 버전 업그레이드 도구 연동까지 제공합니다.
- **Spring Boot 본체 `StarterPlugin`**: 선언된 `api` 의존성(`Configuration.getDependencies()`)만 검사하는 최소 구현과 달리, 실제 해석된 의존성 그래프(resolved graph)까지 검사해 `commons-logging` 같은 금지 전이 의존성 유입을 차단합니다. 사내에서 전이 의존성 충돌까지 막아야 한다면 `ArtifactView`나 `ResolvedComponentResult`를 Configuration Cache 안전 입력으로 변환해 `ValidateStarterTask`에 추가해야 합니다.

## 실무 적용 체크리스트 및 참고 자료

> `StarterPlugin`에서 `apiConfig.getDependencies()`를 `TaskAction` 내부에서 직접 호출하면 Configuration Cache가 즉시 실패합니다. 반드시 설정 단계에서 `project.provider(...)`로 원시 값(`List<String>`)으로 변환해 `ListProperty`에 넘기고, `ValidateStarterTask`의 소스 트리는 `@InputFiles`와 `@PathSensitive(PathSensitivity.RELATIVE)`를 함께 선언해 파일 추가·삭제가 캐시 무효화에 반영되도록 유지하세요.
{: .prompt-warning }

실무 저장소에 이 패턴을 도입하기 전 아래 항목을 점검해 두면 시행착오를 줄일 수 있습니다.

- [ ] `BomExtension`이 `afterEvaluate` 없이 `dependencies.getConstraints().add(...)`와 `ListProperty<ManagedLibrary>`를 동시에 갱신하는가
- [ ] `GenerateBomReportTask`의 출력 문서를 CI에서 비교하거나 문서 저장소에 자동 동기화할 경로가 정해져 있는가
- [ ] `StarterPlugin`의 `generateSpringProvides`가 `Category.REGULAR_PLATFORM` / `ENFORCED_PLATFORM` 의존성을 제외하고 있는가
- [ ] 베이스 스타터 자체 모듈에는 `requireBaseStarter = false`처럼 자기 참조를 피하는 예외 플래그가 열려 있는가
- [ ] `--configuration-cache`를 켠 상태로 2회 연속 실행해 저장→재사용과 소스 파일 추가·삭제 감지를 테스트했는가

{% linkpreview "https://docs.gradle.org/8.14.3/userguide/java_platform_plugin.html" %}
{% linkpreview "https://docs.gradle.org/8.14.3/userguide/configuration_cache.html" %}
{% linkpreview "https://github.com/spring-projects/spring-boot/tree/main/buildSrc" %}
