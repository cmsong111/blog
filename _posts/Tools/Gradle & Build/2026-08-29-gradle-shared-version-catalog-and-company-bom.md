---
title: "멀티 레포 환경을 위한 Gradle 공유 Version Catalog와 사내 BOM 배포"
description: "멀티 레포 환경에서 Gradle version-catalog와 java-platform BOM을 Nexus로 배포하고, 소비자 서비스에서 platform()과 enforcedPlatform()으로 버전을 통제하는 방법을 정리합니다."
date: 2026-08-29 10:00:00 +0900
tags: [gradle, spring-boot, build-tools, architecture, java]
alt_url: /en/posts/gradle-shared-version-catalog-and-company-bom/
mermaid: true
---

> 멀티 레포 환경에서 서비스마다 `libs.versions.toml`과 Spring Boot 버전을 복사해 관리하면 보안 패치와 라이브러리 버전이 빠르게 어긋납니다. `version-catalog`와 `java-platform` BOM을 사내 저장소에 함께 배포하고, 소비자 서비스에서 `io.spring.dependency-management` 없이 `platform()`과 `enforcedPlatform()`으로 버전을 제어하는 구성과 `dependencyInsight` 검증 결과를 정리합니다.

> 검증 환경: **Gradle 8.14.8(Wrapper), Eclipse Temurin OpenJDK 21(`21.0.12.1+1-LTS`), Spring Boot 3.5.16(macOS arm64)**. 외부 의존성은 Maven Central과 Gradle Plugin Portal에서 실제 내려받았고, 사내 Sonatype Nexus 저장소는 로컬 파일 기반 Maven2 레포지토리(`COMPANY_MAVEN_URL=file://...`)로 모사해 검증했습니다. 실제 Nexus 서버의 HTTPS 인증서·프록시 통신은 모사 범위 밖이며, 게시 코드에는 CI에서 그대로 쓸 수 있는 환경변수 패턴을 함께 적었습니다.
{: .prompt-info }

## 멀티 레포에서 버전 관리가 어긋나는 이유

단일 레포지토리라면 루트의 `gradle/libs.versions.toml`과 [Gradle build-logic 컨벤션 플러그인](/posts/gradle-build-logic-convention-plugin-multimodule/)만으로 모든 모듈의 의존성과 버전을 맞출 수 있습니다. 하지만 서비스가 별도 Git 레포지토리로 나뉘면 상황이 달라집니다. 각 레포에 카탈로그 파일을 복사하는 순간, 어떤 서비스는 `commons-lang3` 3.17.0을 쓰고 다른 서비스는 3.18.0을 쓰는 버전 파편화가 시작됩니다.

이 문제를 해결할 때 흔히 **공유 Version Catalog**와 **사내 BOM(`java-platform`)** 중 하나만 고르려다 한계에 부딪힙니다. 두 도구는 대체 관계가 아니라 담당하는 계층이 다릅니다.

| 구분 | 공유 Version Catalog (`version-catalog`) | 사내 BOM (`java-platform`) | 함께 사용할 때 |
| :--- | :--- | :--- | :--- |
| **주요 역할** | 좌표 별칭(`alias`), 번들(`bundles`), 플러그인 ID·버전 공유 | 라이브러리 버전 제약(`constraints`)과 전이 의존성 정렬 | 카탈로그는 **좌표·번들**, BOM은 **버전**으로 책임 분리 |
| **전이 의존성 통제** | 직접 선언한 항목만 영향 | 직접·전이 의존성 그래프 전체에 제약 적용 | Spring Boot BOM 상속 + 사내 패치 버전 일괄 상향 |
| **Maven 프로젝트 호환** | Gradle 전용(`.toml`) | 표준 Maven `.pom`(`<dependencyManagement>`) 동시 생성 | Gradle·Maven 혼재 조직에서도 동일 BOM 소비 가능 |
| **IDE 자동완성** | 타입 안전 접근자(`companyLibs.*`) 제공 | 없음 (좌표를 문자열로 작성) | 버전 문자열 없는 깔끔한 `build.gradle.kts` 유지 |

**언제 쓰지 말아야 하는가**: 모든 서비스가 하나의 모노레포에 있다면 로컬 `libs.versions.toml`과 `build-logic`만으로 충분합니다. 서비스가 1~2개뿐인 소규모 팀에서도 플랫폼 레포를 따로 두고 Nexus 배포·버전 릴리스 절차를 운영하는 비용이 얻는 이점보다 큽니다. 최소 3~4개 이상의 독립 레포에서 같은 Spring Boot·공통 라이브러리 기준선을 맞춰야 할 때 도입하는 편이 현실적입니다.

## 아키텍처와 역할 분리

멀티 레포 환경에서는 생산자 레포(`company-platform`)가 `company-bom`과 `company-catalog` 두 아티팩트를 사내 Nexus로 배포하고, 각 서비스 레포(`order-service` 등)가 이를 내려받아 소비하는 구조로 나눕니다.

```mermaid
flowchart TD
    P["생산자 레포 (company-platform)"] --> BOM["company-bom (java-platform)"]
    P --> CAT["company-catalog (version-catalog)"]
    BOM -->|"publish (.pom / .module)"| NEXUS["사내 Nexus Maven2 저장소"]
    CAT -->|"publish (.toml)"| NEXUS
    NEXUS -->|"from() + platform()"| SVC["소비자 서비스 레포 (order-service)"]
```

핵심 설계 원칙은 **버전의 단일 진실 공급원(Single Source of Truth)을 BOM에 두는 것**입니다. `libs.versions.toml`에 개별 라이브러리 버전을 함께 적어두면 BOM과 카탈로그의 버전이 어긋났을 때 추적이 어려워집니다. 따라서 카탈로그에는 `company-bom` 버전과 Gradle 플러그인 버전만 두고, 일반 라이브러리 항목은 버전 없이 좌표(`module`)만 등록합니다.

한 단계 더 들어가 보면, `java-platform` 플러그인으로 배포할 때 Gradle은 두 가지 메타데이터를 함께 생성합니다.
1. **`company-bom-1.0.0.pom`**: 표준 Maven `<dependencyManagement>`와 `<scope>import</scope>`를 담고 있어 사내 Maven 서비스에서도 그대로 import할 수 있습니다.
2. **`company-bom-1.0.0.module`**: Gradle Module Metadata 파일로 `org.gradle.category: platform` 속성과 `dependencyConstraints`를 기록합니다. Gradle 소비자는 이 메타데이터를 읽어 의존성 그래프 해석 단계에서 버전 제약으로 반영합니다.

## 생산자 레포: 사내 BOM과 공유 Version Catalog 배포

생산자 레포(`company-platform`)는 `company-bom`과 `company-catalog` 두 서브프로젝트로 구성합니다.

### 사내 BOM (`company-bom/build.gradle.kts`)

`java-platform` 모듈에서 다른 BOM(`spring-boot-dependencies` 등)을 상속하려면 `javaPlatform { allowDependencies() }` 선언이 필수입니다. 이를 빠뜨리면 플랫폼 프로젝트가 일반 의존성을 가질 수 없다는 빌드 에러가 발생합니다.

```kotlin
// company-platform/company-bom/build.gradle.kts
plugins {
    `java-platform`
    `maven-publish`
}

group = "com.company.platform"
version = "1.0.0"

javaPlatform {
    // 다른 BOM(spring-boot-dependencies 등)을 import하려면 반드시 허용해야 함
    allowDependencies()
}

dependencies {
    // 1. 기준 프레임워크 BOM 상속 (Spring Boot 3.5.16)
    api(platform("org.springframework.boot:spring-boot-dependencies:3.5.16"))

    // 2. 사내 표준 라이브러리 버전 고정 및 Spring Boot BOM 제약 오버라이드
    constraints {
        // Spring Boot 3.5.16 기본값(3.17.0) 대신 사내 패치 버전(3.18.0)으로 상향 통제
        api("org.apache.commons:commons-lang3:3.18.0")
        // Spring Boot BOM에 없는 사내 공통 라이브러리 버전 통제
        api("com.google.guava:guava:33.7.2-jre")
    }
}

publishing {
    publications {
        create<MavenPublication>("companyBom") {
            from(components["javaPlatform"])
            artifactId = "company-bom"
        }
    }
    repositories {
        maven {
            name = "CompanyNexus"
            // 프로덕션 CI: 기본 Nexus URL + NEXUS_USERNAME / NEXUS_PASSWORD 환경변수
            // 로컬 검증: COMPANY_MAVEN_URL=file:///tmp/gradle-exp-1/local-nexus-repo
            val repoUrl = providers.environmentVariable("COMPANY_MAVEN_URL")
                .orElse("https://nexus.company.internal/repository/maven-releases/")
                .get()
            url = uri(repoUrl)
            if (repoUrl.startsWith("http://") || repoUrl.startsWith("https://")) {
                credentials {
                    username = providers.environmentVariable("NEXUS_USERNAME").orNull
                    password = providers.environmentVariable("NEXUS_PASSWORD").orNull
                }
            }
        }
    }
}
```

### 공유 Version Catalog (`company-catalog`)

카탈로그 TOML 파일에서는 BOM과 플러그인 버전만 선언하고, 라이브러리들은 `module` 좌표만 등록합니다. 자주 함께 쓰는 조합은 `[bundles]`로 묶어두면 소비자 스크립트가 훨씬 간결해집니다.

```toml
# company-platform/company-catalog/libs.versions.toml
[versions]
companyBom = "1.0.0"
springBoot = "3.5.16"

[libraries]
company-bom = { module = "com.company.platform:company-bom", version.ref = "companyBom" }
# 버전은 company-bom에서 중앙 통제하므로 카탈로그에는 좌표(alias)만 등록
spring-boot-starter-web = { module = "org.springframework.boot:spring-boot-starter-web" }
spring-boot-starter-test = { module = "org.springframework.boot:spring-boot-starter-test" }
commons-lang3 = { module = "org.apache.commons:commons-lang3" }
guava = { module = "com.google.guava:guava" }

[bundles]
spring-web-standard = ["spring-boot-starter-web", "commons-lang3", "guava"]

[plugins]
spring-boot = { id = "org.springframework.boot", version.ref = "springBoot" }
```

`company-catalog/build.gradle.kts`는 `version-catalog` 플러그인으로 위 TOML 파일을 읽어 `components["versionCatalog"]`를 배포합니다. 저장소 설정(`publishing.repositories`)은 `company-bom`과 동일한 환경변수 패턴을 사용합니다.

```kotlin
// company-platform/company-catalog/build.gradle.kts
plugins {
    `version-catalog`
    `maven-publish`
}

group = "com.company.platform"
version = "1.0.0"

catalog {
    versionCatalog {
        from(files("libs.versions.toml"))
    }
}

publishing {
    publications {
        create<MavenPublication>("companyCatalog") {
            from(components["versionCatalog"])
            artifactId = "company-catalog"
        }
    }
    repositories {
        maven {
            name = "CompanyNexus"
            val repoUrl = providers.environmentVariable("COMPANY_MAVEN_URL")
                .orElse("https://nexus.company.internal/repository/maven-releases/")
                .get()
            url = uri(repoUrl)
            if (repoUrl.startsWith("http://") || repoUrl.startsWith("https://")) {
                credentials {
                    username = providers.environmentVariable("NEXUS_USERNAME").orNull
                    password = providers.environmentVariable("NEXUS_PASSWORD").orNull
                }
            }
        }
    }
}
```

생산자 레포에서 `./gradlew publish`를 실행하면 BOM의 `.pom`/`.module`과 카탈로그의 `.toml`이 함께 배포됩니다.

```text
> Task :company-bom:generateMetadataFileForCompanyBomPublication
> Task :company-bom:generatePomFileForCompanyBomPublication
> Task :company-bom:publishCompanyBomPublicationToCompanyNexusRepository
> Task :company-bom:publish
> Task :company-catalog:generateCatalogAsToml
> Task :company-catalog:generateMetadataFileForCompanyCatalogPublication
> Task :company-catalog:generatePomFileForCompanyCatalogPublication
> Task :company-catalog:publishCompanyCatalogPublicationToCompanyNexusRepository
> Task :company-catalog:publish

BUILD SUCCESSFUL in 6s
```

생성된 `company-bom-1.0.0.pom`을 열어보면 `constraints`와 `api(platform(...))` 선언이 표준 Maven `<dependencyManagement>`로 변환된 것을 확인할 수 있습니다.

```xml
<!-- company-bom-1.0.0.pom 발췌 -->
<packaging>pom</packaging>
<dependencyManagement>
  <dependencies>
    <dependency>
      <groupId>org.apache.commons</groupId>
      <artifactId>commons-lang3</artifactId>
      <version>3.18.0</version>
    </dependency>
    <dependency>
      <groupId>com.google.guava</groupId>
      <artifactId>guava</artifactId>
      <version>33.7.2-jre</version>
    </dependency>
    <dependency>
      <groupId>org.springframework.boot</groupId>
      <artifactId>spring-boot-dependencies</artifactId>
      <version>3.5.16</version>
      <type>pom</type>
      <scope>import</scope>
    </dependency>
  </dependencies>
</dependencyManagement>
```

## 소비자 레포: 별도 서비스에서 카탈로그와 BOM 적용

별도 Git 레포지토리의 소비자 서비스(`order-service`)에서는 `settings.gradle.kts`에 사내 Nexus 그룹 저장소(`maven-public`)와 `versionCatalogs`를 연결합니다.

```kotlin
// order-service/settings.gradle.kts
rootProject.name = "order-service"

dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        maven {
            name = "CompanyNexus"
            val repoUrl = providers.environmentVariable("COMPANY_MAVEN_URL")
                .orElse("https://nexus.company.internal/repository/maven-public/")
                .get()
            url = uri(repoUrl)
            if (repoUrl.startsWith("http://") || repoUrl.startsWith("https://")) {
                credentials {
                    username = providers.environmentVariable("NEXUS_USERNAME").orNull
                    password = providers.environmentVariable("NEXUS_PASSWORD").orNull
                }
            }
        }
        mavenCentral()
    }
    versionCatalogs {
        create("companyLibs") {
            from("com.company.platform:company-catalog:1.0.0")
        }
    }
}
```

이제 `order-service/build.gradle.kts`에서는 `io.spring.dependency-management` 플러그인을 빼고, Gradle 네이티브 `implementation(platform(companyLibs.company.bom))`과 버전 없는 카탈로그 별칭만 선언합니다.

```kotlin
// order-service/build.gradle.kts
plugins {
    java
    alias(companyLibs.plugins.spring.boot)
    // io.spring.dependency-management 미적용
}

version = "0.1.0"

dependencies {
    implementation(platform(companyLibs.company.bom))

    // 개별 라이브러리 버전 선언 없이 카탈로그 별칭과 번들만 참조
    implementation(companyLibs.bundles.spring.web.standard)
    testImplementation(companyLibs.spring.boot.starter.test)
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
}

tasks.test {
    useJUnitPlatform()
}
```

이 상태로 `./gradlew clean test bootJar`를 실행하면 `io.spring.dependency-management` 없이도 테스트와 24MB 크기의 실행 가능 `bootJar` 패키징이 모두 성공(종료 코드 `0`)합니다. 실제 의존성 해석 경로는 `dependencyInsight`로 확인할 수 있습니다.

```bash
./gradlew dependencyInsight --dependency commons-lang3 --configuration compileClasspath
```

```text
> Task :dependencyInsight
org.apache.commons:commons-lang3:3.18.0
   Selection reasons:
      - By constraint
      - By conflict resolution: between versions 3.18.0 and 3.17.0

org.apache.commons:commons-lang3:3.18.0
\--- com.company.platform:company-bom:1.0.0
     \--- compileClasspath

org.apache.commons:commons-lang3 -> 3.18.0
\--- compileClasspath

org.apache.commons:commons-lang3:3.17.0 -> 3.18.0
\--- org.springframework.boot:spring-boot-dependencies:3.5.16
     \--- com.company.platform:company-bom:1.0.0
          \--- compileClasspath
```

로그를 보면 Spring Boot 3.5.16 BOM이 제안한 `3.17.0`과 사내 `company-bom:1.0.0`이 선언한 `3.18.0` 사이에서 충돌 해결이 일어나 `3.18.0`이 선택되었습니다. 같은 방식으로 확인했을 때 Spring Boot BOM을 거친 `jackson-databind:2.21.4`와 사내 BOM이 단독 관리하는 `guava:33.7.2-jre`도 모두 `By constraint`로 정확히 해석되었습니다.

## `platform()` vs `enforcedPlatform()`과 `extra` 오버라이드 비교

Spring Boot 공식 문서는 Gradle 네이티브 `platform()`을 기본 권장 방식으로 안내합니다. 기존에 `io.spring.dependency-management` 플러그인을 쓰던 팀이 네이티브 `platform()`으로 옮길 때 가장 많이 혼동하는 지점은 **버전 오버라이드 동작**입니다.

동일한 `order-service`에서 `commons-lang3`에 대해 5가지 조건을 `dependencyInsight`로 실행해 비교한 결과는 다음과 같습니다.

| 소비자 BOM 선언 | 소비자 추가 요청 | 최종 선택 버전 | `dependencyInsight` 핵심 사유 |
| :--- | :--- | :---: | :--- |
| `platform(company-bom)` | 버전 생략 (카탈로그) | `3.18.0` | `By constraint`, `conflict resolution: 3.18.0 and 3.17.0` |
| `platform(company-bom)` | `commons-lang3:3.20.0` (상향) | `3.20.0` | `conflict resolution: 3.20.0, 3.18.0 and 3.17.0` (`3.18.0 -> 3.20.0`) |
| `platform(company-bom)` | `commons-lang3:3.14.0` (하향) | `3.18.0` | `conflict resolution: 3.18.0, 3.14.0 and 3.17.0` (`3.14.0 -> 3.18.0`) |
| `enforcedPlatform(company-bom)` | `commons-lang3:3.20.0` (상향) | `3.18.0` | `By constraint`, **`Forced`** (`3.20.0 -> 3.18.0`) |
| `platform(company-bom)` | `extra["commons-lang3.version"] = "3.20.0"` | `3.18.0` | `ext` 프로퍼티 완전 무시, 기본 BOM 제약 유지 |

`enforcedPlatform()`을 적용했을 때의 `dependencyInsight` 출력은 일반 `platform()`과 분명히 다릅니다.

```text
> Task :dependencyInsight
org.apache.commons:commons-lang3:3.18.0
   Selection reasons:
      - By constraint
      - Forced

org.apache.commons:commons-lang3:3.18.0
\--- com.company.platform:company-bom:1.0.0
     \--- compileClasspath (requested com.company.platform:company-bom:{strictly 1.0.0})

org.apache.commons:commons-lang3:3.20.0 -> 3.18.0
\--- compileClasspath
```

결과에서 읽을 수 있는 실무 선택 기준은 명확합니다.
- **기본은 `platform()`을 사용합니다.** 사내 BOM보다 낮은 버전을 실수로 선언해도 BOM 버전(`3.18.0`)이 하한선으로 방어해 주고, 긴급 보안 패치처럼 특정 서비스만 상위 버전(`3.20.0`)으로 올려야 할 때는 충돌 해결 규칙(highest version wins)에 따라 예외적으로 상향할 수 있습니다.
- **`enforcedPlatform()`은 예외적인 강제 고정에만 씁니다.** 소비자가 상위 버전을 명시해도 `Forced`로 다운그레이드하므로, 전이 의존성이 더 높은 버전을 요구할 때 런타임 `NoSuchMethodError`를 유발할 수 있습니다.
- **`extra["...version"]` 패턴은 네이티브 `platform()`에서 동작하지 않습니다.** 기존 `io.spring.dependency-management` 플러그인을 제거할 때 빌드 스크립트에 남아 있던 `extra` 버전 오버라이드는 에러 없이 무시되므로, 반드시 `constraints {}`나 명시적 버전 선언으로 옮겨야 합니다.

## 운영 시 주의사항과 정리

> **운영 전환 시 주의할 3가지 함정**
> 1. **공통 라이브러리에 `enforcedPlatform()`을 `api`로 노출 금지**: 애플리케이션 모듈(`order-service`)이 아닌 사내 공통 라이브러리 모듈이 `api(enforcedPlatform(...))`을 배포하면, 그 라이브러리를 쓰는 모든 서비스의 의존성 버전이 강제 고정됩니다.
> 2. **카탈로그와 BOM의 릴리스 동기화**: `company-catalog`의 `libs.versions.toml` 안에 `companyBom = "1.0.0"`이 들어 있으므로, BOM을 새 버전으로 올릴 때 카탈로그도 같은 파이프라인에서 함께 버전업하고 배포해야 소비자 쪽에서 `from("...:1.0.1")` 한 줄만 바꿔 두 가지를 동시에 갱신할 수 있습니다.
> 3. **Nexus 저장소 경로 분리**: 배포(`publish`)는 Hosted 저장소(`maven-releases`)로 보내고, 소비(`settings.gradle.kts`)는 Proxy·Hosted를 묶은 Group 저장소(`maven-public`)에서 받도록 분리해야 외부 의존성과 사내 아티팩트를 안정적으로 관리할 수 있습니다.
{: .prompt-warning }

실무에 바로 적용하기 전 아래 체크리스트를 점검해 두면 시행착오를 줄일 수 있습니다.

- [ ] `company-bom`과 `company-catalog`의 역할을 "버전 제약"과 "좌표·번들 별칭"으로 분리했는가?
- [ ] `java-platform` 모듈에 `javaPlatform { allowDependencies() }`를 선언하고 Spring Boot BOM을 `api(platform(...))`으로 상속했는가?
- [ ] 소비자 서비스에서 `io.spring.dependency-management`를 제거하기 전, 기존 `extra["...version"]` 오버라이드를 모두 `constraints`나 명시적 버전으로 이전했는가?
- [ ] CI 배포 파이프라인에서 Nexus 자격증명을 코드가 아닌 환경변수(`NEXUS_USERNAME`, `NEXUS_PASSWORD`)로 주입하고 있는가?

{% linkpreview "https://docs.gradle.org/current/userguide/platforms.html" %}

{% linkpreview "https://docs.gradle.org/current/userguide/java_platform_plugin.html" %}

{% linkpreview "https://docs.spring.io/spring-boot/gradle-plugin/managing-dependencies.html" %}
