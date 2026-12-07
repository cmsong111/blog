---
title: "Spring Boot의 optional 의존성 플러그인과 Feature Variants 비교"
description: "Spring Boot buildSrc의 OptionalDependenciesPlugin을 재현하고 Gradle 내장 registerFeature와 POM·GMM·단일 JAR 제약을 비교합니다."
date: 2026-08-16 10:00:00 +0900
tags: [gradle, spring-boot, build-tools, java]
alt_url: /en/posts/spring-boot-buildsrc-optional-dependencies-plugin/
mermaid: true
---

> 사내 공통 Java 라이브러리가 Jackson 같은 선택적 의존성을 컴파일과 테스트에서는 쓰되 소비자에게는 전이하지 않아야 할 때, Gradle에는 Maven의 `<optional>true</optional>`에 직접 대응하는 기본 Configuration이 없습니다. Spring Boot 본체 `buildSrc`의 `OptionalDependenciesPlugin` 패턴을 재현해 Gradle 내장 `java.registerFeature`와 메타데이터·런타임·단일 JAR 제약을 비교했습니다.

> 본문의 예제와 실행 출력은 **Gradle 8.14.8**, **OpenJDK 21.0.12.1 LTS**, **`jackson-databind` 2.18.3**, **JUnit 5.11.4** 환경의 로컬 Maven 저장소 배포 테스트에서 확인했습니다.
{: .prompt-info }

공통 라이브러리 모듈을 설계하다 보면 핵심 기능과 부가 기능을 한 모듈에 담고 싶은 순간이 옵니다. 예를 들어 기본 인사 기능은 순수 Java로 동작하지만, Jackson이 클래스패스에 있을 때만 JSON 직렬화를 지원하는 경우입니다.

Gradle에서 `implementation`으로 선언하면 소비자의 `runtimeClasspath`에 `jackson-databind`가 그대로 전이됩니다. 반대로 `compileOnly`를 쓰면 라이브러리 자체의 `runtimeClasspath`와 테스트 실행 시점에 클래스가 빠져 단위 테스트가 깨집니다. `compileOnly`와 `testImplementation`을 매번 짝지어 선언할 수도 있지만, 배포된 `.pom`에는 해당 의존성이 아예 기록되지 않아 Maven 소비자가 선택 의존성 존재를 알기 어렵습니다.

Spring Boot 본체 저장소(`spring-projects/spring-boot`)는 이 문제를 `buildSrc`의 `OptionalDependenciesPlugin`으로 해결합니다. 한편 Gradle 5.3부터는 내장 기능인 Feature Variants(`java.registerFeature`)도 선택적 의존성을 표현할 수 있습니다. 두 방식이 실제 `.pom`과 `.module`(Gradle Module Metadata)에 무엇을 남기고, 소비자 빌드와 Gradle 9.0 호환성에서 어떤 차이를 만드는지 직접 확인해 보았습니다.

## OptionalDependenciesPlugin 구현과 동작 원리

`OptionalDependenciesPlugin`은 [Spring Boot Gradle 플러그인의 반응형 아키텍처](/posts/spring-boot-gradle-plugin-reactive-java-action/)와 동일하게 `plugins.withType(...)` 콜백으로 동작합니다. 플러그인을 적용하는 시점에 다른 플러그인의 존재를 가정하지 않고, `JavaPlugin`과 `MavenPublishPlugin`이 감지될 때만 필요한 구성을 연결합니다.

```kotlin
// buildSrc/src/main/kotlin/com/example/build/OptionalDependenciesPlugin.kt
package com.example.build

import groovy.util.Node
import groovy.util.NodeList
import org.gradle.api.Plugin
import org.gradle.api.Project
import org.gradle.api.artifacts.ExternalModuleDependency
import org.gradle.api.plugins.JavaPlugin
import org.gradle.api.publish.PublishingExtension
import org.gradle.api.publish.maven.MavenPublication
import org.gradle.api.publish.maven.plugins.MavenPublishPlugin
import org.gradle.api.tasks.SourceSetContainer

class OptionalDependenciesPlugin : Plugin<Project> {

    companion object {
        const val OPTIONAL_CONFIGURATION_NAME = "optional"
    }

    override fun apply(project: Project) {
        val optional = project.configurations.create(OPTIONAL_CONFIGURATION_NAME) {
            isCanBeConsumed = false
            isCanBeResolved = false
            description = "Optional dependencies that are not transitive to consumers"
        }

        project.plugins.withType(JavaPlugin::class.java) {
            val sourceSets = project.extensions.getByType(SourceSetContainer::class.java)
            sourceSets.all {
                project.configurations.getByName(compileClasspathConfigurationName).extendsFrom(optional)
                project.configurations.getByName(runtimeClasspathConfigurationName).extendsFrom(optional)
            }
        }

        project.plugins.withType(MavenPublishPlugin::class.java) {
            project.extensions.configure(PublishingExtension::class.java) {
                publications.withType(MavenPublication::class.java).configureEach {
                    pom.withXml {
                        val optionalDeps = optional.allDependencies
                            .withType(ExternalModuleDependency::class.java)
                        if (optionalDeps.isEmpty()) return@withXml

                        val rootNode = asNode()
                        val dependenciesNode = (rootNode.get("dependencies") as NodeList)
                            .firstOrNull() as? Node
                            ?: rootNode.appendNode("dependencies")

                        optionalDeps.forEach { dep ->
                            val depNode = dependenciesNode.appendNode("dependency")
                            depNode.appendNode("groupId", dep.group)
                            depNode.appendNode("artifactId", dep.name)
                            dep.version?.let { depNode.appendNode("version", it) }
                            depNode.appendNode("scope", "compile")
                            depNode.appendNode("optional", "true")
                        }
                    }
                }
            }
        }
    }
}
```

`buildSrc/build.gradle.kts`에 `` `kotlin-dsl` ``과 `gradlePlugin` 블록으로 플러그인 ID(`com.example.optional-dependencies`)를 등록하면 라이브러리 모듈에서 곧바로 `optional(...)` 의존성을 선언할 수 있습니다.

핵심은 Configuration 연결 구조에 있습니다. `optional` Configuration은 `isCanBeConsumed = false`, `isCanBeResolved = false`로 선언하는 순수 버킷(bucket)입니다. `JavaPlugin`이 감지되면 `main`과 `test`를 포함한 모든 `SourceSet`의 `compileClasspath`와 `runtimeClasspath`가 `optional`을 상속합니다. 반면 외부로 노출되는 `apiElements`와 `runtimeElements`에는 연결하지 않습니다.

```mermaid
flowchart TD
    A["optional Configuration\n(버킷 전용)"] -->|"JavaPlugin 감지"| B["모든 SourceSet\ncompileClasspath · runtimeClasspath"]
    A -->|"MavenPublishPlugin 감지"| C["pom.withXml\nscope=compile, optional=true"]
    A -.->|"연결 안 함"| D["apiElements · runtimeElements\n(.module에 미포함)"]
    D --> E["소비자 runtimeClasspath\n비전이 유지"]
```

라이브러리 모듈(`:company-core`)의 `build.gradle.kts`는 다음처럼 간결하게 유지됩니다.

```kotlin
// company-core/build.gradle.kts
plugins {
    `java-library`
    `maven-publish`
    id("com.example.optional-dependencies")
}

dependencies {
    optional("com.fasterxml.jackson.core:jackson-databind:2.18.3")

    testImplementation("org.junit.jupiter:junit-jupiter:5.11.4")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
}
```

`:company-core` 내부에서 `dependencies --configuration compileClasspath`와 `runtimeClasspath`를 조회하면 둘 다 `jackson-databind:2.18.3`이 포함되어 컴파일과 단위 테스트가 정상 통과합니다.

## 배포 메타데이터와 소비자 비전이 검증

`:company-core:publish`로 로컬 Maven 저장소에 배포하면 `.pom`과 `.module`이 함께 생성됩니다. 먼저 `company-core-1.0.0.pom`을 보면 `pom.withXml` 콜백이 기록한 `<optional>true</optional>` 노드를 확인할 수 있습니다.

```xml
<!-- company-core-1.0.0.pom -->
  <modelVersion>4.0.0</modelVersion>
  <groupId>com.example</groupId>
  <artifactId>company-core</artifactId>
  <version>1.0.0</version>
  <dependencies>
    <dependency>
      <groupId>com.fasterxml.jackson.core</groupId>
      <artifactId>jackson-databind</artifactId>
      <version>2.18.3</version>
      <scope>compile</scope>
      <optional>true</optional>
    </dependency>
  </dependencies>
</project>
```

같은 시점에 생성된 `company-core-1.0.0.module`(Gradle Module Metadata)에는 `apiElements`와 `runtimeElements` 두 variant만 존재하며 `jackson-databind`는 포함되지 않습니다. 덕분에 Maven 소비자는 `.pom`의 `<optional>true</optional>`를 보고, Gradle 소비자는 `.module`의 variant 정의를 보고 모두 비전이 계약을 지킵니다.

실제 소비자 모듈(`:consumer-app`)에서 `implementation("com.example:company-core:1.0.0")`만 선언한 뒤 `runtimeClasspath`를 확인한 결과입니다.

```text
# Jackson 미선언 (:consumer-app)
runtimeClasspath - Runtime classpath of source set 'main'.
\--- com.example:company-core:1.0.0
```

소비자 테스트에서 비-JSON 기능(`CoreGreeter.greet`)과 JSON 기능(`OptionalJsonSerializer.toJson`)을 함께 호출해 런타임 동작을 검증했습니다.

```java
// consumer-app/src/test/java/com/example/consumer/ConsumerAppTest.java
@Test
void jacksonTransitivityMatchesOptionalContract() {
    if (!includeJackson) {
        assertThrows(ClassNotFoundException.class,
            () -> Class.forName("com.fasterxml.jackson.databind.ObjectMapper"));
        NoClassDefFoundError error = assertThrows(NoClassDefFoundError.class,
            () -> OptionalJsonSerializer.toJson(Map.of("ok", true)));
        assertInstanceOf(ClassNotFoundException.class, error.getCause());
    } else {
        String json = OptionalJsonSerializer.toJson(Map.of("ok", true));
        assertEquals("{\"ok\":true}", json);
    }
}
```

Jackson을 선언하지 않은 기본 실행에서는 `CoreGreeter.greet("Gradle")`이 정상 동작하면서도 `Class.forName("com.fasterxml.jackson.databind.ObjectMapper")`는 `ClassNotFoundException`을, `OptionalJsonSerializer.toJson(...)`은 `ClassNotFoundException`을 원인으로 갖는 `NoClassDefFoundError`를 발생시켰습니다. 소비자가 `implementation("com.fasterxml.jackson.core:jackson-databind:2.18.3")`을 명시해 `-PincludeJackson=true`로 실행하면 `runtimeClasspath`에 Jackson이 추가되고 직렬화 결과가 `{"ok":true}`로 통과합니다.

## Gradle 내장 Feature Variants와 대조

커스텀 플러그인을 쓰지 않고 Gradle `java` 플러그인의 `registerFeature`를 사용하면 설정 방식과 메타데이터 구조가 달라집니다. 비교를 위해 별도 모듈(`:company-core-feature`)에 `jsonSupport` 기능을 등록했습니다.

```kotlin
// company-core-feature/build.gradle.kts
plugins {
    `java-library`
    `maven-publish`
}

java {
    registerFeature("jsonSupport") {
        usingSourceSet(sourceSets["main"])
    }
}

dependencies {
    "jsonSupportImplementation"("com.fasterxml.jackson.core:jackson-databind:2.18.3")

    testImplementation("org.junit.jupiter:junit-jupiter:5.11.4")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
}
```

배포 결과 `pom.withXml`을 작성하지 않았는데도 `company-core-feature-1.0.0.pom`에 `<scope>runtime</scope>`와 `<optional>true</optional>`가 자동 생성되었습니다(`jsonSupportApi`를 쓰면 `<scope>compile</scope>`이 됩니다). 더 큰 차이는 `company-core-feature-1.0.0.module`에 나타납니다.

```json
{
  "name": "jsonSupportRuntimeElements",
  "attributes": {
    "org.gradle.category": "library",
    "org.gradle.usage": "java-runtime"
  },
  "dependencies": [
    {
      "group": "com.fasterxml.jackson.core",
      "module": "jackson-databind",
      "version": { "requires": "2.18.3" }
    }
  ],
  "capabilities": [
    {
      "group": "com.example",
      "name": "company-core-feature-json-support",
      "version": "1.0.0"
    }
  ]
}
```

`.module`에 `jsonSupportApiElements`와 `jsonSupportRuntimeElements` variant가 추가되고 `capabilities` 블록이 기록됩니다. 덕분에 Gradle 소비자(`:consumer-feature-app`)는 Jackson의 좌표나 버전을 직접 알지 못해도 capability만 요청해 기능을 활성화할 수 있습니다.

```kotlin
// consumer-feature-app/build.gradle.kts
dependencies {
    implementation("com.example:company-core-feature:1.0.0")
    implementation("com.example:company-core-feature:1.0.0") {
        capabilities {
            requireCapability("com.example:company-core-feature-json-support")
        }
    }
}
```

capability를 요청하지 않으면 `runtimeClasspath`에 `company-core-feature:1.0.0`만 남고, 요청하면 아래처럼 라이브러리가 지정한 `jackson-databind:2.18.3`이 자동 해결됩니다.

```text
# capability 요청 시 (:consumer-feature-app)
runtimeClasspath - Runtime classpath of source set 'main'.
+--- com.example:company-core-feature:1.0.0
|    \--- com.fasterxml.jackson.core:jackson-databind:2.18.3
|         +--- com.fasterxml.jackson.core:jackson-annotations:2.18.3
|         +--- com.fasterxml.jackson.core:jackson-core:2.18.3
|         \--- com.fasterxml.jackson:jackson-bom:2.18.3 (*)
\--- com.example:company-core-feature:1.0.0 (*)
```

여기까지만 보면 `registerFeature`가 상위 호환처럼 보입니다. 하지만 `--warning-mode all`로 `:company-core-feature:publish`를 실행하면 Gradle 8.14.8이 두 가지 중요한 경고를 출력합니다.

```text
> Configure project :company-core-feature
The 'jsonSupport' feature was created using the main source set. This behavior has been deprecated. This will fail with an error in Gradle 9.0. The main source set is reserved for production code and should not be used for features. Use another source set instead.

> Task :company-core-feature:generatePomFileForMavenJavaPublication
Maven publication 'mavenJava' pom metadata warnings (silence with 'suppressPomMetadataWarningsFor(variant)'):
  - Variant jsonSupportApiElements:
      - Declares capability com.example:company-core-feature-json-support:1.0.0 which cannot be mapped to Maven
  - Variant jsonSupportRuntimeElements:
      - Declares capability com.example:company-core-feature-json-support:1.0.0 which cannot be mapped to Maven
```

첫 번째 경고는 실무 아키텍처에 직접적인 영향을 줍니다. **`usingSourceSet(sourceSets["main"])`은 Gradle 8.14.8에서 deprecated이며 Gradle 9.0에서 오류로 승격됩니다.** 앞으로 `registerFeature`를 쓰려면 기능별 별도 소스셋(`sourceSets.create("jsonSupport")`)과 별도 classifier JAR로 분리해야 합니다. `spring-boot-autoconfigure`처럼 단일 메인 JAR 안에 수많은 `@ConditionalOnClass` 선택 코드를 담아야 하는 구조에서는 `registerFeature`로 전환하기 어렵습니다. Spring Boot 본체가 여전히 `OptionalDependenciesPlugin`을 유지하는 핵심 이유입니다.

## 선택 기준표와 언제 쓰지 말아야 하는가

두 방식의 차이를 배포 아티팩트, 소비자 경험, Gradle 9.0 호환성 기준으로 정리했습니다.

| 비교 항목 | `OptionalDependenciesPlugin` | `java.registerFeature` (Feature Variants) |
| :--- | :--- | :--- |
| **구현 방식** | `buildSrc` 또는 컨벤션 플러그인 직접 작성 | Gradle `java` 플러그인 내장 DSL |
| **의존성 선언** | `optional("...:jackson-databind:2.18.3")` | `"jsonSupportImplementation"("...:jackson-databind:2.18.3")` |
| **배포 `.pom`** | `pom.withXml`로 `<scope>compile</scope>`, `<optional>true</optional>` 주입 | `<scope>runtime</scope>`(`*Api`는 `compile`), `<optional>true</optional>` 자동 생성 |
| **배포 `.module` (GMM)** | `apiElements`·`runtimeElements`만 생성(미기록) | 기능별 `*ApiElements`·`*RuntimeElements`와 `capabilities` 기록 |
| **Gradle 소비자 선택** | 소비자가 의존성 좌표·버전을 직접 선언 | 소비자가 `requireCapability(...)`만 선언(버전은 라이브러리 제공) |
| **Maven 소비자 동작** | `.pom`의 `<optional>true</optional>` 확인 후 직접 추가 | capability 매핑 불가(경고 발생), `.pom` 보고 직접 추가 |
| **단일 JAR(`main` 소스셋)** | 가능(경고 없음, Gradle 9.0 호환) | Gradle 8.14 deprecated, **Gradle 9.0 오류**(별도 소스셋·JAR 필요) |
| **적합한 사용처** | 단일 JAR + `@ConditionalOnClass` + Maven/Gradle 혼합 소비자 | 기능별 소스셋/JAR 분리가 가능하고 Gradle 소비자가 주력일 때 |

**`OptionalDependenciesPlugin`을 쓰지 말아야 하는 경우**는 소비자가 어떤 의존성 조합과 버전을 추가해야 할지 매번 문서로 안내해야 하는 복잡한 기능 묶음입니다. 예를 들어 특정 커넥터나 어댑터를 활성화하려면 3~4개 라이브러리의 호환 버전을 함께 올려야 한다면, 기능별 소스셋으로 분리해 `registerFeature`로 묶어 제공하는 편이 소비자 실수를 줄입니다.

반대로 **`registerFeature`에 `main` 소스셋을 묶어 쓰지 말아야 하는 경우**는 Gradle 9.0 업그레이드를 염두에 둔 단일 JAR 라이브러리입니다. 단일 아티팩트 구조를 유지해야 한다면 `OptionalDependenciesPlugin` 패턴을 쓰거나, 아예 선택 기능 자체를 별도 모듈로 분리하는 편이 안전합니다.

## 실무 함정과 적용 체크리스트

실험 과정에서 확인한 두 가지 실무 함정은 프로덕션 라이브러리 배포 전에 반드시 짚어야 합니다.

> **JVM 클래스 검증 격리 주의**: 선택 의존성에 속한 타입(예: `catch (JsonProcessingException e)`)을 기본 기능 메서드(`CoreGreeter.greet`)와 같은 클래스에 두면, Jackson이 없는 소비자에서 `greet()`만 호출해도 JVM 바이트코드 검증 단계에서 `NoClassDefFoundError: com/fasterxml/jackson/core/JsonProcessingException`이 즉시 발생합니다. 선택 의존성을 참조하는 코드는 반드시 별도 클래스(`CoreGreeter`와 `OptionalJsonSerializer`)로 분리해야 합니다.
{: .prompt-warning }

> **BOM 버전 생략 시 `dep.version` 누락 주의**: 본문의 최소 `OptionalDependenciesPlugin`은 `dep.version`을 그대로 POM에 기록합니다. 만약 [사내 BOM(`platform(...)`)](/posts/gradle-shared-version-catalog-and-company-bom/)에 버전 관리를 위임해 `optional("com.fasterxml.jackson.core:jackson-databind")`처럼 버전을 생략하면 `dep.version`이 `null`이 되어 `<version>` 태그가 빠진 불완전한 POM이 만들어집니다. BOM과 함께 쓰려면 Spring Boot 본체의 배포 컨벤션처럼 해결된 구성(`ResolvedComponentResult`)에서 최종 버전을 조회해 POM에 채우는 보강이 필요합니다.
{: .prompt-warning }

사내 라이브러리에 선택 의존성을 도입하기 전 아래 항목을 점검해 보세요.

- [ ] 선택 기능을 단일 JAR에 유지해야 하는가, 별도 소스셋(classifier JAR) 또는 별도 모듈로 나눌 수 있는가?
- [ ] 선택 의존성 타입을 참조하는 코드와 기본 기능 클래스가 완전히 분리되어 있고, 소비자 모듈에서 미선언·선언 두 경로를 모두 테스트하는가?
- [ ] `optional(...)` 선언 시 BOM으로 버전을 생략한다면 POM 생성 단계에서 해결된 버전을 채워 넣는 로직이 검증되었는가?
- [ ] `registerFeature`를 선택했다면 `--warning-mode all`에서 Gradle 9.0 deprecation 경고가 없는지 확인했는가?

{% linkpreview "https://docs.gradle.org/8.14.8/userguide/feature_variants.html" %}

{% linkpreview "https://docs.gradle.org/8.14.8/userguide/upgrading_version_8.html#deprecate_register_feature_main_source_set" %}
