---
title: "사내 공통 SDK 배포를 위한 Gradle shadowJar와 bootJar 비교"
description: "Gradle shadowJar와 Spring Boot bootJar의 내부 구조 차이를 비교하고, 사내 SDK 배포 시 mergeServiceFiles 설정, relocate 격리, Nexus POM 정리 방법을 검증합니다."
date: 2026-09-05 10:00:00 +0900
tags: [gradle, spring-boot, build-tools, java]
alt_url: /en/posts/gradle-shadowjar-vs-bootjar-internal-sdk/
mermaid: true
---

> 사내 공통 SDK를 멀티 레포 환경에 배포할 때 `bootJar`는 중첩 JAR 구조 때문에 라이브러리 패키징과 의존성 격리에 맞지 않습니다. `com.gradleup.shadow`의 `relocate`, `duplicatesStrategy = INCLUDE` + `mergeServiceFiles()`, `components["shadow"]` 배포를 조합하면 소비자 서비스의 구버전 라이브러리와 충돌 없이 공존하는 SDK를 Nexus에 배포할 수 있습니다.

> 본 글의 모든 빌드 출력과 바이트코드 대조는 **Gradle 8.14.3, OpenJDK 21, Spring Boot 3.5.0, `com.gradleup.shadow` 9.2.2, Guava 33.4.0-jre / 18.0, SLF4J 2.0.16** 환경에서 직접 실행해 확인했습니다. Nexus 배포 검증은 원격 HTTP 서버 대신 로컬 파일 기반 Maven 저장소로 POM·Gradle Module Metadata(`.module`)와 소비자 의존성 해석을 확인했습니다.
{: .prompt-info }

## 사내 공통 SDK에서 bootJar 대신 shadowJar를 쓰는 이유

여러 마이크로서비스가 서로 다른 저장소에서 개발될 때 인증·로깅·공통 클라이언트 로직을 사내 SDK로 묶어 Sonatype Nexus 같은 내부 저장소에 배포하는 경우가 많습니다. 이때 팀에서 가장 먼저 부딪히는 질문은 Spring Boot의 `bootJar`와 `com.gradleup.shadow` 플러그인의 `shadowJar` 중 무엇으로 패키징할지입니다. 두 태스크 모두 의존성을 하나의 JAR로 묶지만, 아카이브 내부 구조와 클래스 로딩 방식이 완전히 다릅니다.

동일한 소스 코드와 의존성(`spring-boot-starter`, `com.google.guava:guava:33.4.0-jre`)으로 `bootJar`와 `shadowJar`를 각각 빌드해 `jar tf`와 `MANIFEST.MF`를 확인하면 차이가 바로 드러납니다.

```text
=== BOOTJAR MANIFEST ===
Main-Class: org.springframework.boot.loader.launch.JarLauncher
Start-Class: com.company.demo.DemoApplication
Spring-Boot-Version: 3.5.0
Spring-Boot-Classes: BOOT-INF/classes/
Spring-Boot-Lib: BOOT-INF/lib/

=== BOOTJAR LAYOUT (sample) ===
org/springframework/boot/loader/launch/JarLauncher.class
BOOT-INF/classes/com/company/demo/DemoApplication.class
BOOT-INF/lib/guava-33.4.0-jre.jar
BOOT-INF/lib/spring-core-6.2.7.jar

=== SHADOWJAR MANIFEST ===
Main-Class: com.company.demo.DemoApplication
Multi-Release: true

=== SHADOWJAR LAYOUT (sample) ===
com/company/demo/DemoApplication.class
com/google/common/base/Strings.class
org/springframework/boot/SpringApplication.class
```

`bootJar`는 의존성 JAR을 압축 해제하지 않고 `BOOT-INF/lib/*.jar` 아래 중첩 보관하며, 실행 시 Spring Boot 3.2 이후 경로인 `org.springframework.boot.loader.launch.JarLauncher`가 전용 클래스로더로 중첩 JAR을 읽습니다. 이 구조는 `java -jar`로 실행하는 단독 애플리케이션에 최적화되어 있지만, 다른 프로젝트의 컴파일·런타임 의존성으로 소비할 수 없고 패키지 리로케이션 API도 제공하지 않습니다.

반면 `shadowJar`는 의존성 JAR을 모두 풀어 `.class` 파일을 아카이브 루트에 평탄화(flatten)합니다. 동일 프로젝트 기준으로 아티팩트 용량은 둘 다 14MB였지만, ZIP 엔트리 수는 `bootJar`가 **154개**, `shadowJar`가 **10,146개**였습니다. 루트 네임스페이스로 평탄화되기 때문에 표준 JVM 클래스패스에서 일반 라이브러리 JAR처럼 바로 소비할 수 있고, 번들된 내부 라이브러리의 패키지를 바이트코드 수준에서 재작성(`relocate`)할 수 있습니다.

```mermaid
flowchart TD
    A["공통 소스 + 의존성 (Guava 33.4.0)"] --> B["bootJar (154개 엔트리)"]
    A --> C["shadowJar (10,146개 엔트리)"]
    B --> D["BOOT-INF/lib/*.jar 중첩 + JarLauncher"]
    C --> E["루트 .class 평탄화 + relocate 지원"]
    D --> F["단독 Spring Boot 실행 앱에 적합"]
    E --> G["사내 공통 SDK · CLI · Agent 배포에 적합"]
```

상황별 선택 기준은 아래 표처럼 정리할 수 있습니다.

| 비교 항목 | `bootJar` (Spring Boot 3.5.0) | `shadowJar` (`com.gradleup.shadow` 9.2.2) | `java-platform` BOM |
| :--- | :--- | :--- | :--- |
| 아카이브 구조 | `BOOT-INF/lib/*.jar` 중첩 | 루트 `.class` 평탄화 | 아티팩트 없음 (버전 제약 메타데이터) |
| ZIP 엔트리 수 (동일 의존성) | 154개 | 10,146개 | 해당 없음 |
| `Main-Class` | `JarLauncher` (`Start-Class` 위임) | 애플리케이션 메인 클래스 직접 지정 | 해당 없음 |
| 패키지 리로케이션 | 미지원 | 지원 (`relocate`) | 미지원 |
| 적합한 용도 | Spring Boot 실행 서비스 | 버전 격리가 필요한 사내 SDK, CLI, Lambda | 전사 공통 라이브러리 버전 정렬 |

**언제 `shadowJar`를 쓰지 말아야 하는지**도 분명합니다. 같은 Spring Boot 애플리케이션을 `shadowJar`에 `mergeServiceFiles()`만 적용해 실행하면 구동 자체는 성공하지만, `META-INF/spring.factories`나 `AutoConfiguration.imports`, Spring Boot 기본 로깅 설정 리소스가 기본 병합 대상에 포함되지 않아 Logback 포맷이 Spring Boot 기본 포맷 대신 raw Logback 포맷으로 떨어집니다. 따라서 Spring Boot 실행 서비스는 `bootJar`를 유지해야 합니다. 또한 여러 서비스가 프레임워크 버전을 통일하는 것이 목적이라면 SDK에 의존성을 중복 번들하는 대신 `java-platform` BOM으로 버전을 맞추는 편이 낫습니다.

## mergeServiceFiles()와 duplicatesStrategy 기본값 함정

여러 내부 모듈이나 라이브러리를 `shadowJar`로 합칠 때 가장 자주 놓치는 부분이 `META-INF/services/` SPI 파일 병합입니다. `ServiceLoader`로 구현체를 탐색하는 JDBC 드라이버, 인증 프로바이더, 직렬화 모듈 등은 동일한 경로의 `META-INF/services/<인터페이스명>` 파일을 각 JAR마다 가지고 있습니다.

`com.gradleup.shadow` 9.2.2에서는 기본 `shadowJar` 태스크와 커스텀 `ShadowJar` 태스크 모두 **기본 `duplicatesStrategy`가 `EXCLUDE`**로 설정되어 있습니다. 이 상태에서 `mergeServiceFiles()`만 호출하면 기대와 다르게 동작합니다. Gradle의 `Copy` 파이프라인이 중복 파일 필터링을 먼저 적용하기 때문에, 두 번째 모듈의 `META-INF/services/...` 파일이 `ServiceFileTransformer`에 도달하기 전에 조용히 탈락합니다.

동일한 SPI(`META-INF/services/com.company.spi.AuthProvider`)를 구현한 `:provider-oauth`와 `:provider-jwt` 두 모듈을 `shadowJar`로 묶어 실행한 결과는 다음과 같습니다.

```text
# Shadow 9.2.2 기본값 (duplicatesStrategy = EXCLUDE) + mergeServiceFiles()
> Task :sdk-bundle:shadowJar
DEFAULT shadowJar duplicatesStrategy = EXCLUDE
--- META-INF/services/com.company.spi.AuthProvider ---
com.company.spi.oauth.OAuthProvider
--- java -jar output ---
Loaded providers (1): [oauth2 (com.company.spi.oauth.OAuthProvider)]
```

빌드 오류나 경고 없이 두 번째 구현체인 `JwtProvider`가 사라졌습니다. 이를 해결하려면 태스크 전체의 `duplicatesStrategy`를 `INCLUDE`로 열어 `ServiceFileTransformer`가 중복 SPI 파일을 모두 받게 하고, `META-INF/services/**`를 제외한 나머지 일반 중복 리소스에만 다시 `EXCLUDE`를 적용해야 합니다.

```kotlin
// sdk-bundle/build.gradle.kts
plugins {
    java
    id("com.gradleup.shadow") version "9.2.2"
}

tasks.shadowJar {
    // 1. 기본값(EXCLUDE)을 INCLUDE로 전환해야 Transformer가 중복 SPI 파일을 수신함
    duplicatesStrategy = DuplicatesStrategy.INCLUDE

    // 2. META-INF/services/** 파일 내용 병합
    mergeServiceFiles()

    // 3. SPI 외 일반 중복 리소스는 EXCLUDE 유지
    filesNotMatching("META-INF/services/**") {
        duplicatesStrategy = DuplicatesStrategy.EXCLUDE
    }
}
```

위 설정을 적용한 뒤 다시 빌드하고 `unzip -p`와 `java -jar`로 확인하면 두 구현체가 모두 병합되어 로드됩니다.

```text
# duplicatesStrategy = INCLUDE + mergeServiceFiles() + filesNotMatching(...)
--- META-INF/services/com.company.spi.AuthProvider ---
com.company.spi.oauth.OAuthProvider
com.company.spi.jwt.JwtProvider
--- java -jar output ---
Loaded providers (2): [oauth2 (com.company.spi.oauth.OAuthProvider), jwt (com.company.spi.jwt.JwtProvider)]
```

## relocate로 바이트코드 수준 의존성 충돌 격리하기

사내 공통 SDK를 여러 레포에 배포하면 필연적으로 다이아몬드 의존성 충돌을 만납니다. 예를 들어 레거시 소비자 서비스는 Guava 21에서 제거된 `Objects.firstNonNull`에 의존해 `guava:18.0`에 버전이 고정(`strictly("18.0")`)되어 있는데, 사내 인증 SDK는 Guava 25.1에 추가된 `Strings.lenientFormat`을 사용하는 `guava:33.4.0-jre`에 의존하는 상황입니다.

일반 라이브러리처럼 비격리 상태로 배포한 `company-auth-sdk-unrelocated:1.0.0`을 소비자 앱에 넣으면 Gradle이 소비자 제약에 맞춰 Guava를 `18.0`으로 다운그레이드하고, 런타임에 SDK 메서드를 호출하는 순간 `NoSuchMethodError`로 프로세스가 종료됩니다.

```text
# :app-conflict:run (EXIT_CODE=1)
Consumer Guava source: file:/.../guava-18.0.jar
Consumer result: legacy-guava-18
Exception in thread "main" java.lang.NoSuchMethodError: 'java.lang.String com.google.common.base.Strings.lenientFormat(java.lang.String, java.lang.Object[])'
	at com.company.sdk.AuthTokenFormatter.formatHeader(AuthTokenFormatter.java:12)
	at com.company.app.ConsumerApp.main(ConsumerApp.java:15)
```

`shadowJar`의 `relocate("com.google.common", "com.company.sdk.shaded.guava")`를 적용하면 플러그인이 ASM 기반으로 클래스 파일의 경로뿐 아니라 SDK 내부 바이트코드의 상수 풀과 메서드 호출 대상까지 함께 재작성합니다.

실제로 리로케이션을 적용한 `company-auth-sdk-1.0.0.jar`를 `jar tf`로 조회하면 원본 `com/google/common/` 엔트리는 **0개**가 되고, `com/company/sdk/shaded/guava/` 아래로 **2,037개** 엔트리가 이동합니다. `javap -c`로 `AuthTokenFormatter.formatHeader` 바이트코드를 대조하면 호출 대상 자체가 바뀐 것을 확인할 수 있습니다.

```text
# relocate 적용 전 (company-auth-sdk-unrelocated-1.0.0.jar)
14: invokestatic  #9  // Method com/google/common/base/Strings.lenientFormat:(Ljava/lang/String;[Ljava/lang/Object;)Ljava/lang/String;

# relocate 적용 후 (company-auth-sdk-1.0.0.jar)
14: invokestatic  #23 // Method com/company/sdk/shaded/guava/base/Strings.lenientFormat:(Ljava/lang/String;[Ljava/lang/Object;)Ljava/lang/String;
```

동일한 Guava `18.0` 고정 소비자 앱에서 리로케이션된 `company-auth-sdk:1.0.0`을 호출하면 소비자는 외부 `guava-18.0.jar`를, SDK는 내부 `com.company.sdk.shaded.guava`를 각자 사용해 충돌 없이 정상 종료(종료 코드 `0`)됩니다.

```text
# :app-isolated:run (EXIT_CODE=0)
Consumer Guava source: file:/.../guava-18.0.jar
Consumer result: legacy-guava-18
[main] INFO com.company.sdk.AuthTokenFormatter - Formatted auth header for user=namju
SDK result: Bearer namju:ADMIN
```

다만 `relocate`에도 구조적 한계가 있습니다. `Class.forName("com.google.common...")`처럼 문자열 리터럴로 조립하는 리플렉션 참조나 JNI 네이티브 심볼은 자동 치환이 실패할 수 있습니다. 또한 SDK의 공개 메서드 파라미터나 반환 타입에 리로케이션 대상 라이브러리의 타입을 노출하면 소비자 코드가 컴파일되지 않으므로, 리로케이션은 SDK 내부 구현 상세로만 숨긴 의존성에 한정해야 합니다.

## Nexus 배포 시 components["shadow"]로 POM과 의존성 정리하기

JAR 내부에서 패키지를 격리했더라도 Maven 배포 메타데이터를 잘못 구성하면 절반만 해결한 셈입니다. `maven-publish`에서 `from(components["java"])`에 `artifact(tasks.shadowJar)`를 덧붙이는 실수를 자주 하는데, 이 방식은 원본 `implementation` 의존성(`guava:33.4.0-jre`)을 `.pom`과 `.module`에 그대로 남겨 소비자의 클래스패스에 중복·충돌 의존성을 계속 전파합니다.

해결책은 `from(components["shadow"])`를 사용하고 의존성 구성을 역할에 따라 분리하는 것입니다.

- `implementation(...)`: Shadow JAR 안에 번들·리로케이션하고, 배포되는 `.pom`·`.module`에서는 제거합니다.
- `shadow(...)` + `compileOnly(...)`: Shadow JAR에는 넣지 않고, 소비자의 런타임 의존성(`runtime` 스코프)으로 위임합니다. `slf4j-api`, `jakarta.*`, Spring 타입처럼 소비자 애플리케이션과 공유해야 하는 API는 반드시 이 경로로 빼야 합니다.

단일 레포에서 [Gradle `build-logic` 컨벤션 플러그인](/posts/gradle-build-logic-convention-plugin-multimodule/)으로 공통 설정을 묶었다면, 멀티 레포용 사내 SDK 배포 모듈에서는 아래와 같이 `java-library`, `maven-publish`, `com.gradleup.shadow`를 조합합니다.

```kotlin
// sdk-relocated/build.gradle.kts
plugins {
    `java-library`
    `maven-publish`
    id("com.gradleup.shadow") version "9.2.2"
}

group = "com.company"
version = "1.0.0"

dependencies {
    // Shadow JAR에 번들 + 리로케이션되며, 배포 POM에서는 자동 제외됨
    implementation("com.google.guava:guava:33.4.0-jre")

    // Shadow JAR에는 넣지 않고, 소비자 런타임(POM runtime scope)으로 위임
    shadow("org.slf4j:slf4j-api:2.0.16")
    compileOnly("org.slf4j:slf4j-api:2.0.16")
}

tasks.shadowJar {
    archiveClassifier.set("")
    duplicatesStrategy = DuplicatesStrategy.INCLUDE
    mergeServiceFiles()
    filesNotMatching("META-INF/services/**") {
        duplicatesStrategy = DuplicatesStrategy.EXCLUDE
    }
    relocate("com.google.common", "com.company.sdk.shaded.guava")
}

tasks.jar {
    archiveClassifier.set("plain")
}

publishing {
    publications {
        create<MavenPublication>("shadow") {
            artifactId = "company-auth-sdk"
            from(components["shadow"])
        }
    }
    repositories {
        maven {
            name = "companyNexus"
            url = uri("https://nexus.company.internal/repository/maven-releases/")
        }
    }
}
```

로컬 Maven 저장소로 `publish`를 실행해 생성된 `company-auth-sdk-1.0.0.pom`을 열어 보면 `guava`는 완전히 빠지고 `slf4j-api`만 `runtime` 스코프로 남습니다. 배포된 JAR 안에도 `org/slf4j/` 엔트리는 **0개**여서 소비자 앱의 `slf4j-simple:2.0.16`(또는 실무의 Logback) 바인딩과 충돌하지 않았습니다.

```xml
<!-- company-auth-sdk-1.0.0.pom (components["shadow"] 기반) -->
<dependencies>
  <dependency>
    <groupId>org.slf4j</groupId>
    <artifactId>slf4j-api</artifactId>
    <version>2.0.16</version>
    <scope>runtime</scope>
  </dependency>
</dependencies>
```

소비자 프로젝트에서 `./gradlew dependencies --configuration runtimeClasspath`를 실행해 비교하면 전이 의존성 그래프의 차이가 명확하게 드러납니다.

```text
# 소비자 :app-conflict runtimeClasspath (비격리 SDK → Guava 강제 다운그레이드)
+--- com.google.guava:guava:{strictly 18.0} -> 18.0
+--- com.company:company-auth-sdk-unrelocated:1.0.0
|    +--- com.google.guava:guava:33.4.0-jre -> 18.0
|    \--- org.slf4j:slf4j-api:2.0.16
\--- org.slf4j:slf4j-simple:2.0.16

# 소비자 :app-isolated runtimeClasspath (격리 SDK → Guava 전이 의존성 없음)
+--- com.google.guava:guava:{strictly 18.0} -> 18.0
+--- com.company:company-auth-sdk:1.0.0
|    \--- org.slf4j:slf4j-api:2.0.16
\--- org.slf4j:slf4j-simple:2.0.16
```

참고로 이 검증은 로컬 파일 기반 Maven 저장소에서 `.pom`, `.module`, 소비자 의존성 해석을 확인한 결과입니다. 실제 사내 Nexus 운영 환경에서는 `credentials` HTTP 인증 설정, 사내 CA 인증서 신뢰, 릴리스/SNAPSHOT 덮어쓰기 정책을 함께 구성해야 합니다.

## 운영 함정과 적용 전 체크리스트

> **프로덕션 적용 시 주의할 3가지 함정**
> 1. **Gradle–Shadow 버전 호환 구간**: `com.gradleup.shadow`는 Gradle 버전에 따라 지원 범위가 엄격합니다. Gradle 8.11~8.x에서는 Shadow `9.0.x`~`9.2.x`를 사용해야 하며, Shadow `9.3.0+`는 Gradle 9.0+, `9.5.0+`는 Gradle 9.2+를 요구합니다.
> 2. **아티팩트 크기 증가와 `minimize()`**: 위 실험에서 Guava 전체를 쉐이딩한 `company-auth-sdk-1.0.0.jar`는 원본 thin JAR(`1.2KB`)에서 **3.3MB**로 커졌습니다. 프로덕션 SDK에서는 미사용 클래스를 제거하는 `minimize()` 적용을 검토하되, SPI나 리플렉션으로 동적 로드되는 의존성은 `exclude(dependency(...))`로 보호해야 합니다(본 실험에서는 리로케이션 결과 관찰을 위해 `minimize()`는 별도 측정하지 않았습니다).
> 3. **이중 아티팩트 충돌 방지**: `com.gradleup.shadow` 9.x는 `java` 컴포넌트에도 shadow variant를 추가할 수 있습니다. `shadow` 퍼블리케이션만 단독 배포할 때는 `tasks.jar { archiveClassifier.set("plain") }`로 기본 JAR 파일명 충돌을 피하거나 `shadow { addShadowVariantIntoJavaComponent = false }`를 명시하는 편이 안전합니다.
{: .prompt-warning }

사내 공통 SDK를 Nexus에 배포하기 전에 아래 항목을 순서대로 점검하면 대부분의 런타임 충돌을 사전에 막을 수 있습니다.

- [ ] `jar tf`로 원본 패키지(`com/google/common/` 등)가 0개인지, `org/slf4j/` 같은 공용 퍼사드 클래스가 번들되지 않았는지 확인했는가?
- [ ] `unzip -p <sdk>.jar META-INF/services/<SPI>`로 모든 서비스 구현체가 누락 없이 병합되었는지 확인했는가?
- [ ] `javap -c`로 핵심 SDK 클래스의 호출 대상이 리로케이션된 패키지로 재작성되었는지 확인했는가?
- [ ] 배포된 `.pom`과 `.module`에 내부 번들 의존성이 빠지고 `shadow(...)`로 선언한 외부 위임 의존성만 `runtime` 스코프로 남았는가?
- [ ] 공개 메서드 시그니처에 리로케이션 대상 타입이 노출되지 않았는가?

{% linkpreview "https://gradleup.com/shadow/" %}

{% linkpreview "https://docs.spring.io/spring-boot/gradle-plugin/packaging.html" %}
