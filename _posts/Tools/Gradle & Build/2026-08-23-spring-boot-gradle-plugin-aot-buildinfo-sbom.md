---
title: "Spring Boot Gradle 플러그인의 AOT·BuildInfo·SBOM 연동 원리"
description: "org.springframework.boot Gradle 플러그인의 Native/AOT 자동 구성, bootBuildInfo 재현성 설정, CycloneDX SBOM 연동 원리와 버전 호환성 함정을 실증 결과로 정리합니다."
date: 2026-08-23 10:00:00 +0900
tags: [gradle, spring-boot, build-tools, aot, sbom]
alt_url: /en/posts/spring-boot-gradle-plugin-aot-buildinfo-sbom/
mermaid: true
---

> `org.springframework.boot` Gradle 플러그인은 `java`나 BOM 연동에만 머물지 않습니다. `org.graalvm.buildtools.native`와 `org.cyclonedx.bom` 플러그인을 감지해 AOT 소스 생성, 빌드 메타데이터, SBOM 패키징을 `bootJar` 파이프라인에 자동으로 엮어 주지만, JAR 내부 경로 이동과 버전 호환성 경계를 모르면 빌드 캐시가 깨지거나 SBOM이 경고 없이 누락될 수 있습니다.

> 본문의 실행 로그와 바이트코드 대조는 **Gradle 8.14.3**(Kotlin DSL), **OpenJDK 21.0.12.1 LTS**(표준 JVM), **Spring Boot 3.5.16**, **`io.spring.dependency-management` 1.1.7**, **`org.graalvm.buildtools.native` 0.10.6**, **`org.cyclonedx.bom` 2.3.1 / 2.4.1 / 3.6.1** 환경에서 확인했습니다. 로컬 환경에 GraalVM `native-image`가 없어 `nativeCompile`과 Docker 기반 `bootBuildImage`는 실행하지 않았습니다.
{: .prompt-info }

[Spring Boot Gradle 플러그인의 반응형 아키텍처](/posts/spring-boot-gradle-plugin-reactive-java-action/)에서 살펴본 것처럼, `org.springframework.boot`는 `PluginApplicationAction`을 통해 다른 플러그인의 적용을 감지하고 필요한 태스크와 설정을 동적으로 조립합니다. 이 반응형 설계는 애플리케이션 패키징 단계를 넘어 **AOT(Ahead-of-Time) 코드 생성**, **빌드 정보(`bootBuildInfo`)**, **SBOM(Software Bill of Materials) 자동 패키징**까지 이어집니다.

문제는 이 기능들이 자동으로 동작하는 만큼 겉으로 드러나지 않는 세부 규칙이 많다는 점입니다. 실제로 Spring Boot 3.5.16 환경에서 세 기능을 검증해 보면 흔히 알려진 문서 관용구와 다르게 동작하는 지점이 세 곳이나 드러납니다.

```mermaid
flowchart TD
    A["org.springframework.boot 적용"] --> B["NativeImagePluginAction"]
    A --> C["springBoot.buildInfo DSL"]
    A --> D["CycloneDxPluginAction"]
    B -->|"processAot · aotClasses"| E["bootJar 패키징"]
    C -->|"bootBuildInfo → classes"| E
    D -->|"cyclonedxBom → processResources"| E
    E -->|"BootJar.moveMetaInfToRoot"| F["JAR 루트 META-INF/* 배치"]
```

## NativeImagePluginAction과 AOT 자동 구성

Spring Boot 프로젝트에 `org.graalvm.buildtools.native` 플러그인을 추가하면 별도로 AOT 플러그인을 선언하지 않아도 AOT 파이프라인이 즉시 활성화됩니다.

```kotlin
// build.gradle.kts
plugins {
    java
    id("org.springframework.boot") version "3.5.16"
    id("io.spring.dependency-management") version "1.1.7"
    id("org.graalvm.buildtools.native") version "0.10.6"
}
```

적용 전후로 등록된 플러그인과 소스셋을 비교하면 `NativeImagePluginAction`이 `org.graalvm.buildtools.gradle.NativeImagePlugin`을 감지하는 순간 `org.springframework.boot.aot`(`SpringBootAotPlugin`)를 자동으로 적용한다는 사실을 확인할 수 있습니다.

```text
# 적용 전
PLUGIN: org.springframework.boot.gradle.plugin.SpringBootPlugin
SOURCESET: main
SOURCESET: test

# org.graalvm.buildtools.native 0.10.6 적용 후
PLUGIN: org.springframework.boot.gradle.plugin.SpringBootPlugin
PLUGIN: org.graalvm.buildtools.gradle.NativeImagePlugin$Inject
PLUGIN: org.springframework.boot.gradle.plugin.SpringBootAotPlugin
SOURCESET: aot
SOURCESET: aotTest
SOURCESET: main
SOURCESET: test
```

`./gradlew tasks --all --no-daemon` 출력의 차이를 `diff -u`로 비교하면 총 20개의 신규 태스크가 추가됩니다. 핵심 태스크만 추리면 다음과 같습니다.

```diff
+aotClasses - Assembles aot classes.
+aotTestClasses - Assembles aot test classes.
+collectReachabilityMetadata - Obtains native reachability metadata for the runtime classpath configuration
+compileAotJava - Compiles aot Java source.
+compileAotTestJava - Compiles aot test Java source.
+nativeCompile - Compiles a native image for the main binary
+processAot
+processTestAot
```

주목할 점은 **표준 OpenJDK 21 LTS 환경에서도 GraalVM 없이 AOT 코드 생성과 컴파일까지 실행할 수 있다**는 점입니다. `./gradlew processAot compileAotJava --no-daemon`을 실행하면 Spring Boot가 애플리케이션 컨텍스트를 빌드 타임에 분석해 빈 정의 코드와 GraalVM 리치빌리티 메타데이터를 생성합니다.

```text
> Task :compileJava
> Task :processResources NO-SOURCE
> Task :classes
> Task :resolveMainClassName
> Task :processAot
  :: Spring Boot ::               (v3.5.16)
  INFO ... com.example.demo.DemoApplication : Starting DemoApplication using Java 21.0.12.1 ...
> Task :compileAotJava

BUILD SUCCESSFUL in 8s
4 actionable tasks: 4 executed
```

최소 웹 애플리케이션 기준 `build/generated/aotSources/` 아래 55개 Java 파일과 `build/generated/aotResources/META-INF/native-image/` 아래 3개 설정 파일이 생성됩니다.

```text
build/generated/aotSources/com/example/demo/DemoApplication__ApplicationContextInitializer.java
build/generated/aotSources/com/example/demo/DemoApplication__BeanDefinitions.java
build/generated/aotSources/com/example/demo/DemoApplication__BeanFactoryRegistrations.java
... (총 55개)

build/generated/aotResources/META-INF/native-image/com.example/s4-native-aot/native-image.properties
build/generated/aotResources/META-INF/native-image/com.example/s4-native-aot/reflect-config.json
build/generated/aotResources/META-INF/native-image/com.example/s4-native-aot/resource-config.json
```

생성된 `DemoApplication__BeanDefinitions.java`를 열어 보면 런타임 리플렉션 대신 생성자 참조(`DemoApplication::new`)로 빈 인스턴스를 공급하는 코드가 만들어져 있습니다.

```java
// build/generated/aotSources/com/example/demo/DemoApplication__BeanDefinitions.java
@Generated
public class DemoApplication__BeanDefinitions {
  public static BeanDefinition getDemoApplicationBeanDefinition() {
    RootBeanDefinition beanDefinition = new RootBeanDefinition(DemoApplication.class);
    beanDefinition.setInstanceSupplier(DemoApplication::new);
    return beanDefinition;
  }
}
```

이 상태에서 `./gradlew bootJar --no-daemon`을 실행하면 `processAot` → `compileAotJava` → `aotClasses` → `collectReachabilityMetadata` → `bootJar` 순서로 의존성이 자동 연결됩니다. 패키징된 JAR의 `META-INF/MANIFEST.MF`에는 `Spring-Boot-Native-Processed: true` 속성이 추가되고, AOT 클래스와 `META-INF/native-image/` 리소스가 함께 담깁니다.

```text
Manifest-Version: 1.0
Spring-Boot-Native-Processed: true
Main-Class: org.springframework.boot.loader.launch.JarLauncher
Start-Class: com.example.demo.DemoApplication
Spring-Boot-Version: 3.5.16
```

다만 이번 검증은 표준 OpenJDK 21 환경에서 수행했으므로 실제 네이티브 바이너리를 만드는 `./gradlew nativeCompile`과 Cloud Native Buildpacks 기반 `./gradlew bootBuildImage`는 실행하지 않았습니다. 네이티브 바이너리 크기나 기동 시간을 평가하려면 GraalVM JDK 21 환경에서 별도로 측정해야 합니다.

## bootBuildInfo 메타데이터 생성과 재현 가능한 빌드

Actuator의 `/actuator/info` 엔드포인트나 운영 로그에 배포 버전·커밋 해시를 남길 때 자주 쓰는 `bootBuildInfo` 태스크는 `springBoot { buildInfo { ... } }` 블록을 선언하는 순간 등록됩니다. 동시에 `classes` 태스크가 `bootBuildInfo`에 의존하도록 자동 연결되므로 별도 태스크를 호출하지 않아도 `bootJar` 빌드 시 `build/resources/main/META-INF/build-info.properties`가 생성됩니다.

그런데 실무에서 이 설정을 적용하다 보면 두 가지 지점에서 예상과 다른 동작을 만나게 됩니다.

### 1. JAR 내부 경로는 `BOOT-INF/classes/`가 아니라 루트 `META-INF/`입니다

`build/resources/main/META-INF/build-info.properties`가 일반 리소스 디렉터리에 생성되다 보니, 최종 `bootJar` 안에서도 `BOOT-INF/classes/META-INF/build-info.properties`에 들어 있을 것이라 생각하기 쉽습니다. 실제로 `unzip -p build/libs/app.jar BOOT-INF/classes/META-INF/build-info.properties`를 실행하면 파일이 없다는 오류(`caution: filename not matched`)가 발생합니다.

Spring Boot 3.5.16의 `BootJar.moveMetaInfToRoot`가 `META-INF/aop.xml`, `*.kotlin_module`, `META-INF/services/**`를 제외한 `META-INF/*` 리소스를 **JAR 루트의 `META-INF/`로 이동**시키기 때문입니다. 다음 명령으로 바이트 단위 일치를 바로 확인할 수 있습니다.

```bash
diff -u build/resources/main/META-INF/build-info.properties \
  <(unzip -p build/libs/s5-buildinfo-0.0.1-SNAPSHOT.jar META-INF/build-info.properties)
# 종료 코드: 0
```

### 2. Spring Boot 3.x에서 `time = null`은 `build.time`을 제거하지 못합니다

기본 설정으로 `bootBuildInfo`를 실행하면 매 빌드마다 `build.time=2026-12-07T12\:24\:05.340683Z`처럼 현재 시각이 기록됩니다. 이 값이 바뀌면 JAR 해시와 [Gradle 빌드 캐시](/posts/gradle-remote-build-cache-docker-ci-local/)의 다운스트림 입력이 매번 무효화됩니다.

Spring Boot 2.x 시절의 블로그 글이나 오래된 설정에는 이를 막기 위해 `properties { time = null }`을 쓰는 관용구가 많이 남아 있습니다. 하지만 Spring Boot 3.5.16에서 `properties { time = null }`을 넣고 `clean bootBuildInfo`를 두 번 실행해 보면 `build.time`이 여전히 현재 시각으로 기록되고 파일 SHA-256도 매번 바뀝니다(`07d46ff4...` → `f905b5d9...`).

바이트코드를 확인하면 원인이 분명합니다. `BuildInfoProperties`의 `time`은 `Property<String>` 타입이며, 내부 `getTimeIfNotExcluded()` 메서드가 값이 비어 있을 때 `creationTime`(`Instant.now()`)으로 fallback하도록 구현되어 있습니다. `build.time`을 실제로 제거하려면 `excludes` 속성에 `"time"`을 명시해야 합니다.

```kotlin
// build.gradle.kts
springBoot {
    buildInfo {
        excludes.set(setOf("time"))
        properties {
            artifact = "demo-service"
            version = "1.2.3"
            group = "com.example.demo"
            name = "Demo Service"
            additional.set(mapOf(
                "git.commit" to "abc1234",
                "team" to "platform"
            ))
        }
    }
}
```

`excludes.set(setOf("time"))`을 적용하면 `build.time` 항목이 완전히 빠집니다.

```properties
build.artifact=demo-service
build.git.commit=abc1234
build.group=com.example.demo
build.name=Demo Service
build.team=platform
build.version=1.2.3
```

`clean` 후 반복 빌드에서도 출력 파일의 SHA-256(`02079e080095556a584765734357ec28960ed61520068899d9356521bd5068f6`)이 동일하게 유지되며, 증분 빌드에서는 `> Task :bootBuildInfo UP-TO-DATE`, `--configuration-cache` 2회차 실행에서는 `Configuration cache entry reused.`와 함께 `UP-TO-DATE`를 확인했습니다.

| 설정 방식 (Spring Boot 3.5.16) | `build.time` 출력 여부 | `clean` 재빌드 SHA-256 | 증분 빌드 상태 |
| :--- | :--- | :--- | :--- |
| 기본 설정 (`excludes` 미지정) | 매 빌드 현재 시각 기록 | 매번 변경 | 입력 변경 시 재실행 |
| `properties { time = null }` | 매 빌드 현재 시각 기록 (`creationTime` fallback) | 매번 변경 | 입력 변경 시 재실행 |
| `buildInfo { excludes.set(setOf("time")) }` | 완전히 제외 | 동일 (`02079e08...`) | `UP-TO-DATE` |

> 참고로 `BuildInfo` 태스크 클래스 자체에는 `@CacheableTask` 애노테이션이 붙어 있지 않습니다. 따라서 `clean` 후 `--build-cache`를 켜더라도 `:bootBuildInfo` 태스크는 `FROM-CACHE`가 아닌 재실행으로 표시됩니다. 다만 출력 바이트가 결정적으로 동일하므로 다운스트림 태스크의 캐시 무효화를 막아 줍니다.
{: .prompt-info }

## CycloneDxPluginAction의 SBOM 자동 패키징과 3.x 호환성 함정

Spring Boot 3.3 이후 도입된 SBOM 자동 패키징은 `org.cyclonedx.bom` 플러그인을 추가하는 것만으로 동작합니다. 별도의 Copy 태스크나 Manifest 설정을 작성할 필요가 없습니다.

```kotlin
// build.gradle.kts
plugins {
    java
    id("org.springframework.boot") version "3.5.16"
    id("io.spring.dependency-management") version "1.1.7"
    id("org.cyclonedx.bom") version "2.4.1"
}
```

`org.cyclonedx.bom` `2.3.1`과 `2.4.1`에서 `./gradlew clean bootJar --no-daemon`을 실행하면 `CycloneDxPluginAction`이 자동으로 `cyclonedxBom` 태스크를 `processResources` → `classes` → `bootJar` 파이프라인에 연결합니다.

```text
> Task :clean
> Task :compileJava
> Task :cyclonedxBom
> Task :processResources
> Task :classes
> Task :resolveMainClassName
> Task :bootJar
BUILD SUCCESSFUL in 9s
```

생성된 JAR를 `jar tf`와 `unzip -p`로 검사하면 CycloneDX 1.6 JSON 파일이 `BootJar.moveMetaInfToRoot`를 거쳐 JAR 루트의 `META-INF/sbom/application.cdx.json`에 들어가 있고, `META-INF/MANIFEST.MF`에도 두 개의 SBOM 메타데이터가 자동 기록된 것을 볼 수 있습니다(아래 JSON 발췌는 `2.3.1` 실행 결과이며 `2.4.1`에서도 동일한 구조로 패키징됩니다).

```text
# unzip -p build/libs/s6-cyclonedx-0.0.1-SNAPSHOT.jar META-INF/MANIFEST.MF
Manifest-Version: 1.0
Sbom-Format: CycloneDX
Sbom-Location: META-INF/sbom/application.cdx.json
Main-Class: org.springframework.boot.loader.launch.JarLauncher
Start-Class: com.example.demo.DemoApplication
Spring-Boot-Version: 3.5.16
```

```json
{
  "bomFormat" : "CycloneDX",
  "specVersion" : "1.6",
  "serialNumber" : "urn:uuid:714bc4e5-f931-41ce-bbbc-9ce91ea9fa54",
  "version" : 1,
  "metadata" : {
    "timestamp" : "2026-12-07T12:25:39Z",
    "tools" : {
      "components" : [
        {
          "type" : "application",
          "author" : "CycloneDX",
          "name" : "cyclonedx-gradle-plugin",
          "version" : "2.3.1"
        }
      ]
    }
  }
}
```

### CycloneDX 3.x(`3.6.1`)로 올리면 경고 없이 SBOM이 통째로 빠집니다

실무에서 Renovate나 Dependabot으로 플러그인을 최신화할 때 가장 위험한 지점이 바로 여기입니다. `org.cyclonedx.bom` 버전만 `3.6.1`로 올려 `./gradlew clean bootJar --no-daemon`을 실행해 보면 **빌드는 종료 코드 0, 경고 0건으로 말끔히 성공**합니다.

하지만 실행 태스크 목록을 보면 `:cyclonedxBom`이 아예 실행되지 않았고, `MANIFEST.MF`의 `Sbom-Format`·`Sbom-Location`과 `META-INF/sbom/application.cdx.json`도 모두 사라져 있습니다.

원인은 클래스명 변경과 `SpringBootPlugin`의 방어적 로딩 방식이 맞물린 결과입니다. `javap`와 `cyclonedx-gradle-plugin-3.6.1.jar` 클래스 목록을 대조하면 차이가 바로 보입니다.

- **Spring Boot 3.5.16 `CycloneDxPluginAction`이 찾는 클래스**: `org.cyclonedx.gradle.CycloneDxPlugin`(대문자 `D`), `org.cyclonedx.gradle.CycloneDxTask`
- **CycloneDX 3.6.1의 실제 클래스**: `org.cyclonedx.gradle.CyclonedxPlugin`(소문자 `d`), `org.cyclonedx.gradle.CyclonedxDirectTask`, `org.cyclonedx.gradle.CyclonedxAggregateTask`

`SpringBootPlugin`은 선택적 플러그인 액션(`PluginApplicationAction`)을 로드할 때 대상 클래스가 없으면 예외를 던지지 않고 조용히 건너뜁니다. 덕분에 플러그인을 안 쓰는 프로젝트에서는 오류가 나지 않지만, 메이저 버전이 바뀌어 클래스명이 달라진 경우에는 **조용한 누락(silent skip)**으로 이어집니다. Spring Boot 3.5.x에서 자동 연동을 쓰려면 `org.cyclonedx.bom`을 **2.x(`2.4.1`)**로 고정해야 합니다.

> **주의**: 의존성 자동 업데이트 도구(Renovate, Dependabot)가 `org.cyclonedx.bom`을 3.x로 올리면 Spring Boot 3.5.x 빌드는 실패하지 않은 채 SBOM만 누락합니다. 보안 감사용 SBOM이 필수라면 CI 단계에서 `bootJar` 내부의 `META-INF/sbom/application.cdx.json` 존재 여부를 반드시 검증해야 합니다.
{: .prompt-warning }

## 기능별 선택 기준과 도입을 피해야 할 상황

세 기능 모두 플러그인 한 줄이나 블록 하나로 켜지지만, 빌드 시간과 유지보수 비용이 다르므로 서비스 특성에 맞게 골라 써야 합니다.

| 기능 | 활성화 트리거 | 주요 산출물 (`bootJar` 기준) | 적합한 상황 | 도입을 피하거나 보류할 상황 |
| :--- | :--- | :--- | :--- | :--- |
| **AOT (`NativeImagePluginAction`)** | `org.graalvm.buildtools.native` 적용 | `aotSources`, `META-INF/native-image/*`, `Spring-Boot-Native-Processed: true` | GraalVM 네이티브 이미지 배포 또는 기동 시간 단축이 목표인 서비스 | 일반 JVM 배포만 쓰면서 동적 프록시·리플렉션 제약과 `processAot` 빌드 시간을 감수할 이유가 없는 서비스 |
| **BuildInfo (`bootBuildInfo`)** | `springBoot { buildInfo { ... } }` 선언 | `META-INF/build-info.properties` | Actuator `/actuator/info`·운영 로그에 버전·커밋 해시 노출 | 빌드 메타데이터를 사용하지 않거나, `excludes` 없이 타임스탬프를 넣어 캐시 적중률만 떨어뜨리는 경우 |
| **SBOM (`CycloneDxPluginAction`)** | `org.cyclonedx.bom` 2.x 적용 | `META-INF/sbom/application.cdx.json`, `MANIFEST.MF`의 `Sbom-*` | 공급망 보안 감사·취약점 스캔(Dependency-Track 등) 대상 서비스 | 내부 일회성 도구·프로토타입이거나 CycloneDX 3.x 단독 태스크 파이프라인을 별도 운영하는 경우 |

특히 일반 JVM 환경에서 동작하는 서비스에 "나중에 네이티브로 갈 수도 있다"는 이유로 `org.graalvm.buildtools.native`를 미리 넣어 두는 것은 피하는 편이 좋습니다. `bootJar`를 실행할 때마다 `processAot`와 `compileAotJava`, `collectReachabilityMetadata`가 매번 실행되어 빌드 시간이 늘어나고, 빌드 타임에 컨텍스트를 띄울 수 없는 환경 변수·외부 연결 설정이 있으면 `processAot` 단계에서 빌드가 깨집니다.

## 운영 함정과 적용 전 점검 체크리스트

실제 CI/CD 파이프라인에 세 기능을 넣기 전에 다음 네 가지를 확인해 두면 조용한 누락과 캐시 무효화를 막을 수 있습니다.

1. **`META-INF/` 루트 경로 기준으로 검증 스크립트 작성**: `bootJar` 내부의 `build-info.properties`와 `application.cdx.json`은 `BOOT-INF/classes/META-INF/`가 아니라 JAR 루트 `META-INF/`에 위치합니다. `unzip -p build/libs/*.jar META-INF/build-info.properties`처럼 루트 경로로 검사합니다.
2. **Spring Boot 3.x `buildInfo`에 `excludes.set(setOf("time"))` 적용**: `time = null`은 효과가 없습니다. `clean` 후 연속 두 번 빌드한 `build-info.properties`의 `shasum -a 256` 결과가 같은지 확인합니다.
3. **Spring Boot 3.5.x에서 `org.cyclonedx.bom` 2.x 버전 고정 및 CI 검증 추가**: Renovate/Dependabot이 3.x로 올리지 못하도록 버전 규칙을 걸고, CI에서 `jar tf build/libs/*.jar | grep -q '^META-INF/sbom/application.cdx.json$'` 같은 단언을 넣어 무음 누락을 차단합니다.
4. **AOT 도입 시 표준 JVM 검증과 GraalVM 네이티브 검증 분리**: `processAot compileAotJava`는 표준 JDK 21 CI에서도 빠르게 검증할 수 있지만, 실제 바이너리 링크 오류와 런타임 리플렉션 누락은 GraalVM `nativeCompile` 및 `nativeTest` 파이프라인에서 별도로 확인해야 합니다.

## 참고 자료

{% linkpreview "https://docs.spring.io/spring-boot/gradle-plugin/packaging.html" %}

{% linkpreview "https://docs.spring.io/spring-boot/gradle-plugin/integrating-with-actuator.html" %}

{% linkpreview "https://docs.spring.io/spring-boot/gradle-plugin/aot.html" %}
