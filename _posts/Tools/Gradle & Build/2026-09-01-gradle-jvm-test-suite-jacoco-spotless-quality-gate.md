---
title: "Gradle jvm-test-suite·JaCoCo·Spotless로 멀티모듈 품질 게이트 구성"
description: "멀티모듈 Gradle 프로젝트에서 jvm-test-suite로 테스트를 분리하고, jacoco-report-aggregation과 Spotless를 ./gradlew check 단일 CI 품질 게이트로 통합하는 방법을 정리합니다."
date: 2026-09-01 10:00:00 +0900
tags: [gradle, testing, ci-cd, build-tools, java]
alt_url: /en/posts/gradle-jvm-test-suite-jacoco-spotless-quality-gate/
mermaid: true
---

> 멀티모듈 Gradle 프로젝트에서 단위 테스트와 통합 테스트를 분리하고, 모듈별 커버리지 집계와 코드 포맷 검증까지 하나의 CI 명령으로 묶으려면 Gradle 내장 `jvm-test-suite`·`jacoco-report-aggregation`과 `com.diffplug.spotless`를 `check` 라이프사이클에 연결하는 구성이 가장 깔끔합니다. 이 글에서는 `:core`, `:api`, `:code-coverage-report` 3개 모듈을 기준으로 `./gradlew check` 단일 품질 게이트를 구축하고 Configuration Cache 재사용까지 확인한 설정과 실무 주의점을 정리합니다.

> 본문의 설정과 실행 로그는 macOS(Apple Silicon), Eclipse Adoptium OpenJDK `21.0.12.1+1-LTS`, Gradle `8.14.8`, Spotless `8.12.0`(`google-java-format` `2.0.0`), JaCoCo `0.8.13` 환경에서 검증했습니다. 외부 서버 호출 없이 로컬 JVM 단위·통합 테스트로 실행했으며, 의존성 다운로드만 Maven Central 및 Gradle Plugin Portal을 사용했습니다.
{: .prompt-info }

## 멀티모듈 품질 게이트 구조와 도입 기준

서비스 규모가 커져 멀티모듈로 나뉘면 품질 검증 단계가 쉽게 파편화됩니다. 통합 테스트를 위해 `sourceSets`와 `configurations`를 수동으로 엮은 빌드 스크립트가 모듈마다 복사되고, JaCoCo 리포트는 모듈별 `build/reports`에 흩어져 전체 커버리지를 한눈에 보기 어렵습니다. 포맷 규칙까지 IDE 설정에만 맡기면 PR마다 불필요한 스타일 변경이 리뷰를 가립니다.

이 세 가지 검증을 Gradle 표준 라이프사이클인 `./gradlew check` 아래에 모으면 CI 파이프라인이 단순해집니다. 각 모듈은 단위·통합 테스트, 개별 커버리지 임계치, 포맷 검사를 수행하고, 전용 집계 모듈(`:code-coverage-report`)이 전체 모듈의 커버리지 리포트를 취합합니다.

```mermaid
flowchart TD
    A["./gradlew check"] --> B["모듈별 spotlessCheck"]
    A --> C["모듈별 test 및 integrationTest"]
    C --> D["jacocoTestCoverageVerification"]
    C --> E["code-coverage-report 집계 리포트"]
    B --> F["CI 품질 게이트 통과"]
    D --> F
    E --> F
```

수동 설정과 표준 플러그인 조합의 차이는 프로젝트가 커질수록 분명해집니다.

| 비교 항목 | 수동 `sourceSets` + 개별 리포트 | `jvm-test-suite` + `jacoco-report-aggregation` + Spotless |
| :--- | :--- | :--- |
| **통합 테스트 구성** | 소스셋·컴파일·런타임·`Test` 태스크 수동 작성 | `testing.suites` 블록으로 선언적 자동 생성 |
| **멀티모듈 커버리지** | 모듈별 리포트 수동 병합 스크립트 필요 | 전용 집계 모듈에서 교차 모듈 커버리지 자동 취합 |
| **포맷 검증·수정** | IDE 설정 의존, CI 자동 수정 어려움 | `spotlessCheck` 차단 + `spotlessApply` 자동 수정 |
| **CI 진입점** | 파이프라인마다 여러 태스크 명령 나열 | `./gradlew check` 단일 명령으로 통일 |

다만 모든 저장소에 이 구성을 그대로 올릴 필요는 없습니다. 단일 모듈 소규모 프로젝트이거나 통합 테스트가 없는 순수 유틸리티 라이브러리라면 전용 `:code-coverage-report` 모듈을 두는 편이 오히려 구조를 복잡하게 만듭니다. 또한 `jacoco-report-aggregation`은 기본으로 테스트 스위트별 리포트를 분리 생성하므로, 단위·통합 테스트를 합친 단일 XML 파일 하나만 필요하다면 별도 병합 태스크나 분석 도구(SonarQube 등)의 다중 경로 설정을 함께 설계해야 합니다.

멀티모듈 수가 많거나 여러 저장소에 같은 규칙을 배포해야 한다면 앞서 다룬 [`build-logic` 컨벤션 플러그인](/posts/gradle-build-logic-convention-plugin-multimodule/)이나 [배포형 Gradle 컨벤션 플러그인](/posts/gradle-settings-plugin-and-publishable-conventions/)으로 공통 블록을 감싸는 편이 유지보수에 유리합니다. 이 글에서는 동작 원리가 투명하게 드러나도록 각 모듈의 `build.gradle.kts` 기준으로 설명합니다.

## jvm-test-suite로 단위·통합 테스트 분리하기

Gradle 내장 `jvm-test-suite` 플러그인을 적용하면 `sourceSets`와 `configurations`를 직접 건드리지 않고도 `integrationTest` 스위트를 선언할 수 있습니다. 플러그인이 내부적으로 `src/integrationTest/java` 소스 디렉터리, `compileIntegrationTestJava`, `integrationTest` 태스크와 전용 의존성 구성을 자동으로 등록합니다.

먼저 루트 `settings.gradle.kts`에 3개 모듈을 선언하고, 루트 `build.gradle.kts`에 Spotless 플러그인 버전을 고정합니다.

```kotlin
// settings.gradle.kts
rootProject.name = "company-quality-gate"

include(":core", ":api", ":code-coverage-report")
```

```kotlin
// build.gradle.kts
plugins {
    id("com.diffplug.spotless") version "8.12.0" apply false
}
```

다음은 단위 테스트와 통합 테스트를 모두 가지는 `:api` 모듈의 `testing` 블록입니다.

```kotlin
// api/build.gradle.kts
plugins {
    java
    `jvm-test-suite`
    jacoco
    id("com.diffplug.spotless")
}

repositories {
    mavenCentral()
}

dependencies {
    implementation(project(":core"))
}

testing {
    suites {
        val test by getting(JvmTestSuite::class) {
            useJUnitJupiter()
        }

        register<JvmTestSuite>("integrationTest") {
            useJUnitJupiter()

            dependencies {
                implementation(project())
                implementation(project(":core"))
            }

            targets {
                all {
                    testTask.configure {
                        shouldRunAfter(test)
                    }
                }
            }
        }
    }
}

tasks.named("check") {
    dependsOn(testing.suites.named("integrationTest"))
}
```

여기서 한 단계 더 눈여겨볼 동작이 두 가지 있습니다. 첫째, `integrationTest` 내부의 `implementation(project())`는 모듈의 컴파일 클래스 디렉터리가 아니라 JAR 아티팩트(`:api:jar`)를 소비합니다. 통합 테스트가 실제 패키징된 아티팩트를 대상으로 실행되므로 리소스 누락이나 패키지 가시성 문제를 일찍 잡아냅니다. 둘째, `shouldRunAfter(test)`는 `dependsOn` 같은 강한 의존이 아니라 같은 빌드에서 함께 실행될 때 단위 테스트를 우선 실행하도록 유도하는 순서 힌트입니다. 따라서 `./gradlew :api:check`에서는 단위 테스트가 먼저 실행되지만, `./gradlew :api:integrationTest` 단독 실행은 막지 않습니다.

실제로 `:api:test`와 `:api:integrationTest`를 각각 실행해 분리가 의도대로 동작하는지 확인했습니다.

```text
# ./gradlew :api:test --rerun-tasks --console=plain
> Task :core:compileJava
> Task :api:compileJava
> Task :api:classes
> Task :api:compileTestJava
> Task :api:testClasses
> Task :core:jar

> Task :api:test

OrderServiceUnitTest > findsExistingOrder() PASSED
OrderServiceUnitTest > rejectsZeroQuantity() PASSED
OrderServiceUnitTest > placesConfirmedOrder() PASSED
OrderServiceUnitTest > cancelsExistingOrder() PASSED

BUILD SUCCESSFUL in 2s
5 actionable tasks: 5 executed
```

```text
# ./gradlew :api:integrationTest --rerun-tasks --console=plain
> Task :core:compileJava
> Task :api:compileJava
> Task :api:classes
> Task :api:jar
> Task :api:compileIntegrationTestJava
> Task :api:integrationTestClasses
> Task :core:jar

> Task :api:integrationTest

OrderServiceIntegrationTest > placesAndCancelsVipOrderEndToEnd() PASSED
OrderServiceIntegrationTest > rejectsUnknownOrderCancellation() PASSED

BUILD SUCCESSFUL in 820ms
6 actionable tasks: 6 executed
```

`:api:test`에서는 `OrderServiceUnitTest`만 실행되었고 `integrationTest`는 건드리지 않았습니다. 반대로 `:api:integrationTest` 실행 로그에서는 `:api:jar`가 먼저 생성된 뒤 `OrderServiceIntegrationTest`만 단독 실행되는 태스크 그래프를 확인할 수 있습니다.

> **주의**: Gradle `8.14.8`에서 버전 인자 없이 `useJUnitJupiter()`를 호출하면 `org.junit.jupiter:junit-jupiter:5.8.2`가 기본 해석됩니다. 최신 JUnit 5 기능이나 사내 보안 정책에 맞추려면 `useJUnitJupiter("5.12.2")`처럼 버전을 명시하거나 Version Catalog·BOM으로 고정하는 편이 안전합니다.
{: .prompt-warning }

## jacoco-report-aggregation 통합 리포트와 임계치 게이트

멀티모듈 프로젝트에서 각 모듈의 커버리지를 하나로 모으려면 `jacoco-report-aggregation` 플러그인을 전용 집계 모듈(`:code-coverage-report`)에 적용합니다. 프로덕션 소스 없이 `base`와 `jacoco-report-aggregation`만 선언하고, 집계 대상 모듈을 `jacocoAggregation` 의존성으로 연결합니다.

```kotlin
// code-coverage-report/build.gradle.kts
plugins {
    base
    `jacoco-report-aggregation`
}

repositories {
    mavenCentral()
}

dependencies {
    jacocoAggregation(project(":core"))
    jacocoAggregation(project(":api"))
}

reporting {
    reports {
        val testCodeCoverageReport by creating(JacocoCoverageReport::class) {
            testSuiteName = "test"
        }
        val integrationTestCodeCoverageReport by creating(JacocoCoverageReport::class) {
            testSuiteName = "integrationTest"
        }
    }
}

tasks.named("check") {
    dependsOn(
        tasks.named<JacocoReport>("testCodeCoverageReport"),
        tasks.named<JacocoReport>("integrationTestCodeCoverageReport"),
    )
}
```

오래된 예제 중에는 `testType.set(TestSuiteType.UNIT_TEST)`를 사용하는 코드가 남아 있지만, Gradle `8.14.8` Kotlin DSL에서는 `Unresolved reference` 컴파일 오류가 발생합니다. `testSuiteName = "test"`와 `testSuiteName = "integrationTest"`처럼 스위트 이름을 직접 지정해야 정상 동작합니다.

`./gradlew clean check` 실행 후 `code-coverage-report/build/reports/jacoco/` 아래에 생성된 XML과 HTML 리포트를 확인한 실측 결과는 다음과 같습니다.

| 리포트 (`testSuiteName`) | 패키지 | LINE 커버리지 | BRANCH 커버리지 | INSTRUCTION 커버리지 |
| :--- | :--- | :---: | :---: | :---: |
| **`testCodeCoverageReport`** (`test`) | `com/company/quality/core` | `9 / 12` (`75.00%`) | `7 / 10` (`70.00%`) | `43 / 52` (`82.69%`) |
| **`testCodeCoverageReport`** (`test`) | `com/company/quality/api` | `18 / 20` (`90.00%`) | `3 / 4` (`75.00%`) | `87 / 106` (`82.08%`) |
| **`testCodeCoverageReport` 합계** | **전체 (`:core` + `:api`)** | **`27 / 32` (`84.38%`)** | **`10 / 14` (`71.43%`)** | **`130 / 158` (`82.28%`)** |
| **`integrationTestCodeCoverageReport`** (`integrationTest`) | `com/company/quality/core` | `6 / 12` (`50.00%`) | `4 / 10` (`40.00%`) | `31 / 52` (`59.62%`) |
| **`integrationTestCodeCoverageReport`** (`integrationTest`) | `com/company/quality/api` | `18 / 20` (`90.00%`) | `3 / 4` (`75.00%`) | `88 / 106` (`83.02%`) |
| **`integrationTestCodeCoverageReport` 합계** | **전체 (`:api` 통합 테스트 실행분)** | **`24 / 32` (`75.00%`)** | **`7 / 14` (`50.00%`)** | **`119 / 158` (`75.32%`)** |

주목할 점은 `integrationTestCodeCoverageReport` 결과입니다. `:core` 모듈에는 `integrationTest` 스위트가 없지만, `:api:integrationTest`가 호출한 `:core` 클래스(`PriceCalculator`)의 실행 이력이 교차 모듈로 함께 집계되어 `50.00%`로 기록되었습니다. `jacoco-report-aggregation`이 Variant 기반으로 하위 모듈의 클래스·소스·실행 데이터를 모두 해석하기 때문입니다.

리포트 생성만으로는 커버리지 하락을 막을 수 없으므로, 각 모듈(`:core`, `:api`)에 `jacocoTestCoverageVerification` 태스크를 추가해 최소 임계치 미달 시 빌드를 실패시킵니다. Kotlin DSL에서는 `import java.math.BigDecimal` 선언이 파일 최상단(`plugins {}` 블록 위)에 있어야 컴파일이 통과합니다.

```kotlin
// api/build.gradle.kts (core/build.gradle.kts에도 동일 적용)
// 주의: import 선언은 파일 최상단(plugins {} 위)에 배치합니다.
import java.math.BigDecimal

val minLineCoverage = providers.gradleProperty("minLineCoverage")
    .map { BigDecimal(it) }
    .orElse(BigDecimal("0.70"))

tasks.jacocoTestCoverageVerification {
    dependsOn(tasks.test)
    violationRules {
        rule {
            limit {
                counter = "LINE"
                value = "COVEREDRATIO"
                minimum = minLineCoverage.get()
            }
        }
    }
}

tasks.named("check") {
    dependsOn(tasks.jacocoTestCoverageVerification)
}
```

임계치를 `0.95`로 올려 실패 동작을 확인하고, 기본값 `0.70`으로 통과 여부를 검증했습니다.

```text
# ./gradlew jacocoTestCoverageVerification -PminLineCoverage=0.95 --continue --rerun-tasks --console=plain
> Task :api:jacocoTestCoverageVerification FAILED
[ant:jacocoReport] Rule violated for bundle api: lines covered ratio is 0.90, but expected minimum is 0.95

> Task :core:jacocoTestCoverageVerification FAILED
[ant:jacocoReport] Rule violated for bundle core: lines covered ratio is 0.75, but expected minimum is 0.95

FAILURE: Build completed with 2 failures.
BUILD FAILED in 1s
```

```text
# ./gradlew jacocoTestCoverageVerification -PminLineCoverage=0.70 --rerun-tasks --console=plain
> Task :api:jacocoTestCoverageVerification
> Task :core:jacocoTestCoverageVerification

BUILD SUCCESSFUL in 1s
9 actionable tasks: 9 executed
```

> **주의**: 기본 `jacocoTestCoverageVerification` 태스크는 단위 테스트 실행 데이터(`test.exec`)만 읽습니다. 실제로 초기 실험에서 `OrderService.cancelOrder()`를 `integrationTest`에서만 호출하고 `test`에서는 호출하지 않았을 때, `:api:jacocoTestCoverageVerification`이 `0.68 < 0.70`으로 실패했습니다. 통합 테스트 커버리지까지 합산해 임계치를 검증하려면 `executionData`에 `integrationTest.exec`를 추가하거나, SonarQube 등에서 `sonar.coverage.jacoco.xmlReportPaths`로 두 통합 XML 리포트를 함께 전달해야 합니다.
{: .prompt-warning }

## Spotless로 코드 포맷 차단과 자동 수정 표준화하기

코드 스타일 검증은 `com.diffplug.spotless`를 적용해 CI에서는 `spotlessCheck`로 위반을 차단하고, 로컬 개발 환경에서는 `spotlessApply`로 즉시 수정하는 흐름으로 통일합니다. `:core`와 `:api` 모듈에 아래 블록을 추가합니다.

```kotlin
// core/build.gradle.kts, api/build.gradle.kts 공통
spotless {
    java {
        googleJavaFormat()
        removeUnusedImports()
        trimTrailingWhitespace()
        endWithNewline()
    }
}
```

Spotless `8.12.0`은 기본으로 `google-java-format` `2.0.0`을 해석합니다. `PriceCalculator.java`에 의도적으로 미사용 `import java.util.ArrayList;`와 깨진 들여쓰기·공백을 넣은 뒤 `./gradlew spotlessCheck`를 실행하자 종료 코드 `1`과 함께 정확한 unified diff가 출력되었습니다.

```text
# ./gradlew spotlessCheck --console=plain
> Task :core:spotlessJava
> Task :core:spotlessJavaCheck FAILED

* What went wrong:
Execution failed for task ':core:spotlessJavaCheck'.
> The following files had format violations:
      src/main/java/com/company/quality/core/PriceCalculator.java
          @@ -1,12 +1,10 @@
           package·com.company.quality.core;
           
          -import·java.util.ArrayList;
          -
           public·class·PriceCalculator·{
           
          -······public·long·calculateFinalPrice(long·basePrice,int·discountPercent,boolean·vip){
          -····if(basePrice<0){
          -··········throw·new·IllegalArgumentException("basePrice·must·not·be·negative");
          +··public·long·calculateFinalPrice(long·basePrice,·int·discountPercent,·boolean·vip)·{
          +····if·(basePrice·<·0)·{
          +······throw·new·IllegalArgumentException("basePrice·must·not·be·negative");
  Run './gradlew spotlessApply' to fix all violations.

BUILD FAILED in 316ms
```

이어서 `./gradlew spotlessApply`를 실행해 위반을 자동 수정(종료 코드 `0`)한 뒤 다시 `./gradlew spotlessCheck`를 돌리면 모든 모듈이 통과합니다. 이번 검증은 Java 소스(`googleJavaFormat`)를 대상으로 했으며, Kotlin 소스나 Gradle Kotlin DSL(`.gradle.kts`)까지 함께 통제하려면 `kotlin { ktfmt() }` 또는 `kotlinGradle { ktlint() }` 블록을 별도로 추가해야 합니다.

## ./gradlew check 단일 CI 게이트 통합과 Configuration Cache 검증

`spotlessCheck`는 `java` 또는 `base` 플러그인이 적용된 모듈에서 `check` 라이프사이클에 자동으로 연결됩니다. 여기에 앞서 구성한 `integrationTest`, `jacocoTestCoverageVerification`, 그리고 `:code-coverage-report`의 두 집계 리포트 태스크까지 `check`에 의존성을 걸어 두면 CI 파이프라인은 `./gradlew clean check` 명령 하나만 실행하면 됩니다.

Gradle 8.x 이상에서 CI 빌드 속도를 확보하려면 Configuration Cache 호환성도 함께 확인해야 합니다. `./gradlew clean check --configuration-cache`를 실행한 뒤 이어서 `./gradlew check --configuration-cache`를 연속 실행해 캐시 저장과 재사용을 검증했습니다.

```text
# 1회차: ./gradlew clean check --configuration-cache --console=plain
Calculating task graph as no cached configuration is available for tasks: clean check
...
> Task :core:spotlessCheck
> Task :api:spotlessCheck
> Task :core:test
> Task :api:test
> Task :api:integrationTest
> Task :api:jacocoTestCoverageVerification
> Task :core:jacocoTestCoverageVerification
> Task :api:check
> Task :core:check
> Task :code-coverage-report:integrationTestCodeCoverageReport
> Task :code-coverage-report:testCodeCoverageReport
> Task :code-coverage-report:check

BUILD SUCCESSFUL in 1s
21 actionable tasks: 21 executed
Configuration cache entry stored.
```

```text
# 2회차(캐시 히트): ./gradlew check --configuration-cache --console=plain
Reusing configuration cache.
...
> Task :code-coverage-report:testCodeCoverageReport UP-TO-DATE
> Task :code-coverage-report:integrationTestCodeCoverageReport UP-TO-DATE
> Task :code-coverage-report:check UP-TO-DATE

BUILD SUCCESSFUL in 283ms
18 actionable tasks: 18 up-to-date
Configuration cache entry reused.
```

첫 실행에서 21개 태스크가 모두 오류 없이 통과하며 Configuration Cache가 저장되었고, 재실행에서는 캐시를 재사용해 18개 태스크가 모두 `UP-TO-DATE`로 `283ms` 만에 끝났습니다. `providers.gradleProperty("minLineCoverage")`처럼 Provider API로 외부 프로퍼티를 읽도록 구성했기 때문에 Configuration Cache 제약에도 걸리지 않습니다.

사내 대규모 모노레포나 멀티 레포 환경이라면 이 설정을 각 모듈에 복붙하는 대신 컨벤션 플러그인(`com.company.java-quality-gate`)으로 추출하고, 모듈별로 달라지는 `minLineCoverage` 같은 예외 값만 Extension DSL로 노출하는 구조가 가장 안정적입니다.

## 운영 함정 및 실무 적용 체크리스트

이번 구성을 실제 팀 프로젝트에 옮길 때 자주 마주치는 함정을 점검 항목으로 정리했습니다.

- **JUnit 5 버전 고정**: `useJUnitJupiter()`를 인자 없이 두면 Gradle 8.14.8 기본값인 `5.8.2`가 들어갑니다. 버전 문자열을 명시하거나 Version Catalog·BOM으로 통일하세요.
- **Kotlin DSL 스위트 지정 속성**: `jacoco-report-aggregation`에서는 `testType` 대신 `testSuiteName = "test"` / `testSuiteName = "integrationTest"`를 사용하세요.
- **임계치 검증 범위 확인**: `jacocoTestCoverageVerification`은 기본적으로 `test.exec`만 평가합니다. 통합 테스트 커버리지까지 게이트에 포함할지, 단위 테스트 기준으로만 잠글지 팀 합의를 먼저 정해야 합니다.
- **리포트 소비 도구 연동**: `testCodeCoverageReport.xml`과 `integrationTestCodeCoverageReport.xml`은 분리 생성되므로, SonarQube 등 외부 품질 대시보드에는 두 경로를 쉼표로 함께 넘기거나 별도 병합 태스크를 두어야 합니다.
- **CI와 로컬 워크플로 분리**: CI에서는 `./gradlew check --configuration-cache`로 차단만 수행하고, 개발자 로컬에서는 pre-commit 훅이나 IDE 액션에 `./gradlew spotlessApply`를 연결해 마찰을 줄이세요.

{% linkpreview "https://docs.gradle.org/8.14/userguide/jvm_test_suite_plugin.html" %}

{% linkpreview "https://docs.gradle.org/8.14/userguide/jacoco_report_aggregation_plugin.html" %}

{% linkpreview "https://github.com/diffplug/spotless/tree/main/plugin-gradle" %}
