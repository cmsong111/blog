---
title: "폐쇄망 사내 환경을 위한 Gradle Init Script와 Custom Distribution 구성"
description: "프로젝트 빌드 스크립트를 수정하지 않고 Gradle Init Script로 사내 미러를 강제 치환하고, Custom Distribution과 Wrapper Basic Auth, SHA-256 검증을 구성하는 방법을 실험 로그와 함께 정리합니다."
date: 2026-09-06 10:00:00 +0900
tags: [gradle, build-tools, security, ci-cd, java]
alt_url: /en/posts/gradle-init-script-and-custom-distribution/
mermaid: true
---

> 외부 인터넷이 차단된 폐쇄망이나 보안 프록시 환경에서는 개별 프로젝트의 `mavenCentral()` 선언을 일일이 고치지 않고도 모든 요청을 사내 미러로 우회해야 합니다. Gradle 8.14.3과 로컬 모의 미러 서버 환경에서 Init Script, Custom Distribution, Wrapper Basic Auth, `distributionSha256Sum` 검증을 조합해 빌드 스크립트 무수정 라우팅이 실제로 동작하는 조건과 함정을 확인했습니다.

> 본 글의 실행 결과는 OpenJDK 21.0.12.1 LTS, Gradle 8.14.3, Python 3.14 로컬 HTTP 모의 미러 서버(`http://127.0.0.1:18081`) 환경에서 검증했습니다. 실제 사내 HTTPS·자체 서명 CA·기업 프록시 적용 시 추가 고려사항은 마지막 절에 정리합니다.
{: .prompt-info }

## 폐쇄망에서 프로젝트 스크립트 수정이 어려운 이유

사내 보안망에 수십 개의 Java/Kotlin 서비스 저장소가 운영되면 외부 `repo.maven.apache.org`나 `plugins.gradle.org` 접근이 방화벽에서 차단됩니다. 이 상태에서 프로젝트마다 `settings.gradle.kts`와 `build.gradle.kts`를 열어 사내 Nexus·Artifactory URL과 인증 코드를 넣으면 레포지토리 수가 늘어날수록 유지보수 비용이 급격히 커집니다.

사내 플랫폼 정책을 중앙에서 강제하는 대표적인 수단은 세 가지입니다. [Gradle Settings Plugin으로 사내 레포지토리와 컨벤션을 통합하는 방식](/posts/gradle-settings-plugin-and-publishable-conventions/)도 유효하지만, 프로젝트의 `settings.gradle.kts` 자체를 건드릴 수 없거나 `./gradlew` 실행 시점의 배포판 다운로드부터 통제해야 한다면 Init Script와 Custom Distribution이 필요합니다.

| 방식 | 적용 시점 | 프로젝트 파일 수정 | 배포판(Wrapper) 통제 | 적합한 상황 |
| :--- | :--- | :--- | :--- | :--- |
| **`--init-script` / `~/.gradle/init.d/`** | Gradle 기동 직후 | 불필요 | 불가 | CI 러너나 개발자 PC에 공통 미러 규칙을 주입할 때 |
| **Custom Gradle Distribution** | Wrapper zip 다운로드 시 | `gradle-wrapper.properties` 2줄 | 가능 | 전사 개발자와 CI가 별도 로컬 설정 없이 동일 `init.d/`를 자동 실행해야 할 때 |
| **Settings Plugin (`Plugin<Settings>`)** | `settings.gradle.kts` 평가 시 | 플러그인 선언 1줄 필요 | 불가 | 저장소별 명시적 버전 관리와 카탈로그·원격 캐시 조합이 필요할 때 |

### 도입을 피해야 하는 경우

외부 인터넷 접근이 허용된 소규모 팀이거나 사내 레포지토리가 몇 개 되지 않는다면 Custom Distribution은 과한 선택입니다. Gradle 마이너 버전이 올라갈 때마다 사내 배포판 zip을 다시 패키징하고 SHA-256을 갱신해야 하기 때문입니다. 또한 프로젝트 스크립트에 보이지 않는 전역 치환이 동작하면 신규 입사자가 레포지토리 해석 경로를 추적하기 어려워지므로, 투명한 선언이 우선이라면 Settings Plugin 쪽이 낫습니다.

## Init Script 실행 흐름과 두 가지 구현 함정

Custom Distribution에 내장된 `init.d/` 스크립트가 Wrapper 다운로드부터 의존성 해석까지 개입하는 전체 흐름은 다음과 같습니다.

```mermaid
flowchart TD
    A["./gradlew 실행"] --> B["Wrapper Basic Auth\n커스텀 zip 다운로드"]
    B --> C["distributionSha256Sum\n무결성 검증"]
    C --> D["내장 init.d/ 자동 로딩"]
    D --> E["settingsEvaluated & afterProject\n레포지토리 사내 미러 치환"]
    E --> F["사내 미러 서버\n401 챌린지 → 200 OK"]
```

직접 `company-mirror.init.gradle.kts`를 작성해 테스트하면서 공식 문서만 읽고 넘어가면 바로 부딪히는 두 가지 함정을 확인했습니다.

1. **최상위 스코프의 `providers` 미지원**: `*.init.gradle.kts`의 최상위 수신 객체는 `Gradle`입니다. 일반 `build.gradle.kts`처럼 최상위에서 `providers.gradleProperty(...)`를 호출하면 `Unresolved reference: providers` 컴파일 오류가 발생합니다. `gradle.settingsEvaluated` 내부의 `Settings.providers`와 `gradle.afterProject` 내부의 `Project.providers`를 통해 프로퍼티와 환경 변수를 읽어야 Configuration Cache 호환성을 유지할 수 있습니다.
2. **`beforeProject` 대신 `afterProject` 사용**: 기존 프로젝트의 `build.gradle.kts`에 `repositories { mavenCentral() }`가 선언되어 있다면, `beforeProject`나 일반 `allprojects` 블록은 `build.gradle.kts`가 평가되기 **이전**에 실행됩니다. 이때 `repositories.clear()`를 호출해도 뒤이어 프로젝트 스크립트가 `mavenCentral()`을 다시 추가해 버립니다. 프로젝트 평가가 끝난 직후인 `gradle.afterProject` 시점에 `clear()` 후 사내 미러를 등록해야 외부 레포지토리를 완전히 제거할 수 있습니다.

## 빌드 스크립트 무수정 사내 미러 치환 코드

검증에 사용한 소비자 프로젝트(`consumer-app`)는 사내 미러 존재를 전혀 알지 못한 채 기본 `gradlePluginPortal()`과 `mavenCentral()`만 선언합니다. 의존성으로 넣은 `com.company.internal:corp-utils:1.0.0`은 로컬 모의 미러에만 배포한 사내 아티팩트이므로, 미러 치환이 실패하면 절대 해석될 수 없습니다.

```kotlin
// consumer-app/settings.gradle.kts
pluginManagement {
    repositories {
        gradlePluginPortal()
        mavenCentral()
    }
}

rootProject.name = "consumer-app"
```

```kotlin
// consumer-app/build.gradle.kts
plugins {
    java
    application
}

java {
    toolchain {
        languageVersion.set(JavaLanguageVersion.of(21))
    }
}

repositories {
    mavenCentral()
}

dependencies {
    implementation("com.company.internal:corp-utils:1.0.0")
}

application {
    mainClass.set("com.company.app.Main")
}
```

이제 위 프로젝트를 한 줄도 건드리지 않고 모든 레포지토리를 사내 미러로 교체하는 Init Script입니다.

```kotlin
// company-mirror.init.gradle.kts
import org.gradle.api.artifacts.dsl.RepositoryHandler
import org.gradle.api.provider.ProviderFactory

fun resolveConfig(providers: ProviderFactory): Triple<String, String?, String?> {
    val mirrorUrl = providers.gradleProperty("internalRepoUrl")
        .orElse(providers.environmentVariable("INTERNAL_REPO_URL"))
        .orElse("http://127.0.0.1:18081/repository/maven-public/")
        .get()
    val repoUser = providers.gradleProperty("internalRepoUser")
        .orElse(providers.environmentVariable("INTERNAL_REPO_USER"))
        .orNull
    val repoPassword = providers.gradleProperty("internalRepoPassword")
        .orElse(providers.environmentVariable("INTERNAL_REPO_PASSWORD"))
        .orNull
    return Triple(mirrorUrl, repoUser, repoPassword)
}

fun RepositoryHandler.replaceWithInternalMirror(
    scopeLabel: String,
    mirrorUrl: String,
    repoUser: String?,
    repoPassword: String?,
    log: (String) -> Unit
) {
    val previousRepos = map { it.name }
    clear()
    maven {
        name = "CompanyInternalMirror"
        url = uri(mirrorUrl)
        // 로컬 HTTP 모의 서버 실험용 옵션 (운영 사내 환경에서는 HTTPS 강제)
        isAllowInsecureProtocol = mirrorUrl.startsWith("http://")
        if (!repoUser.isNullOrBlank() && !repoPassword.isNullOrBlank()) {
            credentials {
                username = repoUser
                password = repoPassword
            }
        }
    }
    log("[company-mirror] Replaced $scopeLabel repositories $previousRepos -> [$mirrorUrl]")
}

gradle.settingsEvaluated {
    val (mirrorUrl, repoUser, repoPassword) = resolveConfig(providers)
    pluginManagement.repositories.replaceWithInternalMirror(
        "pluginManagement", mirrorUrl, repoUser, repoPassword
    ) { logger.lifecycle(it) }

    if (dependencyResolutionManagement.repositories.isNotEmpty()) {
        dependencyResolutionManagement.repositories.replaceWithInternalMirror(
            "dependencyResolutionManagement", mirrorUrl, repoUser, repoPassword
        ) { logger.lifecycle(it) }
    }
}

gradle.afterProject {
    if (repositories.isNotEmpty()) {
        val (mirrorUrl, repoUser, repoPassword) = resolveConfig(providers)
        repositories.replaceWithInternalMirror(
            "project(${project.path})", mirrorUrl, repoUser, repoPassword
        ) { logger.lifecycle(it) }
    }
}
```

`gradle.afterProject` 내부에 `if (repositories.isNotEmpty())` 가드를 둔 이유는 `settings.gradle.kts`에서 이미 `RepositoriesMode.FAIL_ON_PROJECT_REPOS`를 강제하는 프로젝트와의 충돌을 피하기 위해서입니다. 프로젝트 레벨 레포지토리가 비어 있다면 건드리지 않고, `dependencyResolutionManagement.repositories`만 치환합니다.

## Custom Distribution 패키징과 Wrapper 인증·무결성 고정

개발자마다 `~/.gradle/init.d/`에 파일을 복사하도록 안내하면 누락과 버전 불일치가 반드시 생깁니다. 공식 Gradle 배포판의 `init.d/` 디렉토리에 위 스크립트를 포함해 사내 전용 zip으로 다시 묶으면, Wrapper가 배포판을 내려받는 순간부터 모든 빌드에 자동 적용됩니다.

```bash
# 공식 gradle-8.14.3 배포판 디렉토리 내부에 Init Script 배치 후 재패키징
cp company-mirror.init.gradle.kts gradle-8.14.3/init.d/company-mirror.init.gradle.kts
zip -rq gradle-8.14.3-company-bin.zip gradle-8.14.3
shasum -a 256 gradle-8.14.3-company-bin.zip
# 95c66bbfdb505f3f7e18c043d72222be2972fe72a3af2536cc604868f0b84af5  gradle-8.14.3-company-bin.zip
```

생성된 zip을 사내 배포 서버에 올린 뒤, 프로젝트의 `gradle/wrapper/gradle-wrapper.properties`에 URL과 SHA-256 체크섬을 고정합니다.

```properties
# consumer-app/gradle/wrapper/gradle-wrapper.properties
distributionBase=GRADLE_USER_HOME
distributionPath=wrapper/dists
distributionUrl=http\://127.0.0.1:18081/distributions/gradle-8.14.3-company-bin.zip
distributionSha256Sum=95c66bbfdb505f3f7e18c043d72222be2972fe72a3af2536cc604868f0b84af5
networkTimeout=10000
validateDistributionUrl=true
zipStoreBase=GRADLE_USER_HOME
zipStorePath=wrapper/dists
```

Wrapper 다운로드와 사내 미러 인증에 필요한 자격증명은 절대 `distributionUrl`에 `https://user:pass@host/...` 형태로 넣지 않습니다. Git 저장소 밖의 `~/.gradle/gradle.properties`(또는 CI 시크릿 환경 변수)에 분리합니다.

```properties
# ~/.gradle/gradle.properties (Git 커밋 금지)
systemProp.gradle.wrapperUser=ci-mirror
systemProp.gradle.wrapperPassword=<MASKED_PASSWORD>

internalRepoUser=ci-mirror
internalRepoPassword=<MASKED_PASSWORD>
```

## 실험 로그로 확인한 인증 흐름과 무결성 차단

로컬 모의 사내 미러 서버(`127.0.0.1:18081`, HTTP Basic Auth 필수)를 띄운 상태에서 네 가지 시나리오를 순서대로 검증했습니다.

### 1. 자격증명 누락 시 즉시 401 차단

`--init-script`만 넘기고 자격증명을 주지 않으면 `pluginManagement`와 `project(:)` 레포지토리가 모두 `127.0.0.1:18081`로 치환된 뒤 `401 Unauthorized`로 실패(종료 코드 `1`)합니다. Wrapper 자격증명이 빠진 상태에서도 커스텀 zip 다운로드 단계에서 곧바로 `HTTP 401` 예외가 발생합니다.

```text
[company-mirror] Replaced pluginManagement repositories [Gradle Central Plugin Repository, MavenRepo] -> [http://127.0.0.1:18081/repository/maven-public/]
[company-mirror] Replaced project(:) repositories [MavenRepo] -> [http://127.0.0.1:18081/repository/maven-public/]
> Could not GET 'http://127.0.0.1:18081/repository/maven-public/com/company/internal/corp-utils/1.0.0/corp-utils-1.0.0.pom'. Received status code 401 from server: Unauthorized
```

### 2. Custom Distribution 자동 `init.d/` 실행과 인증 방식 차이

`~/.gradle/gradle.properties`에 자격증명을 넣고, `--init-script` 플래그 없이 초기화된 `GRADLE_USER_HOME`에서 `./gradlew clean run --info --no-daemon`을 실행한 결과입니다.

```text
Downloading http://127.0.0.1:18081/distributions/gradle-8.14.3-company-bin.zip
[company-mirror] Replaced pluginManagement repositories [Gradle Central Plugin Repository, MavenRepo] -> [http://127.0.0.1:18081/repository/maven-public/]
[company-mirror] Replaced project(:) repositories [MavenRepo] -> [http://127.0.0.1:18081/repository/maven-public/]
> Task :compileJava
Downloading http://127.0.0.1:18081/repository/maven-public/com/company/internal/corp-utils/1.0.0/corp-utils-1.0.0.pom ...
Downloading http://127.0.0.1:18081/repository/maven-public/com/company/internal/corp-utils/1.0.0/corp-utils-1.0.0.module ...
Downloading http://127.0.0.1:18081/repository/maven-public/com/company/internal/corp-utils/1.0.0/corp-utils-1.0.0.jar ...
> Task :run
[CORP-MIRROR-OK] Resolved com.company.internal:corp-utils:1.0.0 for consumer-app
BUILD SUCCESSFUL in 11s
```

이때 모의 서버에 기록된 접근 로그를 보면 Wrapper와 의존성 해석기의 HTTP Basic Auth 동작 차이가 선명하게 드러납니다.

```text
2026-12-06T16:02:24Z 127.0.0.1 GET /distributions/gradle-8.14.3-company-bin.zip auth=basic:ok status=200
2026-12-06T16:02:35Z 127.0.0.1 GET /repository/maven-public/com/company/internal/corp-utils/1.0.0/corp-utils-1.0.0.pom auth=missing status=401
2026-12-06T16:02:35Z 127.0.0.1 GET /repository/maven-public/com/company/internal/corp-utils/1.0.0/corp-utils-1.0.0.pom auth=basic:ok status=200
2026-12-06T16:02:35Z 127.0.0.1 GET /repository/maven-public/com/company/internal/corp-utils/1.0.0/corp-utils-1.0.0.module auth=basic:ok status=200
2026-12-06T16:02:35Z 127.0.0.1 GET /repository/maven-public/com/company/internal/corp-utils/1.0.0/corp-utils-1.0.0.jar auth=basic:ok status=200
```

Gradle Wrapper(`HttpURLConnection`)는 `systemProp.gradle.wrapperUser`가 설정되면 첫 요청부터 `Authorization: Basic` 헤더를 선제 전송(preemptive)해 단번에 `200 OK`를 받습니다. 반면 Gradle 의존성 해석기(Apache HttpClient 기반)는 기본 설정에서 첫 요청을 익명으로 보내 서버의 `401 WWW-Authenticate: Basic` 챌린지를 받은 뒤 두 번째 요청부터 인증 헤더를 붙여 `200 OK`로 아티팩트를 내려받습니다. 사내 방화벽이나 WAF가 `401` 응답을 비정상 접근으로 오탐해 IP를 차단하는 정책이 있다면 이 챌린지-응답 패턴을 미리 예외 처리해 두어야 합니다.

### 3. `distributionSha256Sum` 변조 차단 확인

`gradle-wrapper.properties`의 `distributionSha256Sum`을 `0000...`으로 바꾼 뒤 `./gradlew --version`을 실행하면, zip을 내려받은 직후 체크섬 검증 단계에서 빌드가 즉시 중단(종료 코드 `1`)됩니다.

```text
Downloading http://127.0.0.1:18081/distributions/gradle-8.14.3-company-bin.zip
WARNING Using HTTP Basic Authentication over an insecure connection to download the Gradle distribution. Please consider using HTTPS.
Exception in thread "main" java.lang.RuntimeException: Verification of Gradle distribution failed!
Expected checksum: '0000000000000000000000000000000000000000000000000000000000000000'
Actual checksum:   '95c66bbfdb505f3f7e18c043d72222be2972fe72a3af2536cc604868f0b84af5'
```

## 실제 사내 HTTPS·프록시·Nexus 운영 시 주의사항

로컬 HTTP 모의 서버 실험에서는 평문 통신을 허용했지만, 실제 사내 운영 환경으로 옮길 때는 다음 네 가지를 반드시 보완해야 합니다.

> **주의**: 위 로그에 출력된 `WARNING Using HTTP Basic Authentication over an insecure connection` 경고처럼, 운영 사내망에서는 평문 HTTP + Basic Auth 조합을 사용하면 안 됩니다. `isAllowInsecureProtocol`을 제거하고 HTTPS를 강제해야 합니다.
{: .prompt-warning }

1. **사내 자체 서명 CA(TLS TrustStore) 처리**: 사내 Private CA 인증서를 쓰는 Nexus/Artifactory에 연결하면 `PKIX path building failed` 오류가 발생합니다. JDK의 `cacerts`에 사내 루트 CA를 `keytool -importcert`로 등록하거나, `GRADLE_OPTS`·`gradle.properties`에 `systemProp.javax.net.ssl.trustStore`와 `trustStorePassword`를 지정합니다. TrustStore 파일과 비밀번호는 갱신 주기와 보안 관리를 위해 Custom Distribution zip 안에 동봉하지 않는 편이 안전합니다.
2. **기업 프록시와 `nonProxyHosts` 분리**: 외부 통신이 프록시를 거쳐야 한다면 `~/.gradle/gradle.properties`에 `http`·`https` 프록시를 모두 지정하되, 사내 미러 도메인은 프록시를 타지 않도록 파이프(`|`) 구분자로 예외를 둡니다. 프록시 자체가 Basic Auth를 요구하고 JDK HTTPS 터널링에서 차단된다면 `GRADLE_OPTS="-Djdk.http.auth.tunneling.disabledSchemes="` 조정이 필요할 수 있습니다.

```properties
# ~/.gradle/gradle.properties (사내 프록시 환경 예시)
systemProp.http.proxyHost=proxy.corp.internal
systemProp.http.proxyPort=3128
systemProp.https.proxyHost=proxy.corp.internal
systemProp.https.proxyPort=3128
systemProp.http.nonProxyHosts=localhost|127.0.0.1|*.corp.internal
systemProp.https.nonProxyHosts=localhost|127.0.0.1|*.corp.internal
```

3. **Nexus/Artifactory 그룹 저장소에 Plugin Portal 프록시 포함**: `gradlePluginPortal()`과 `mavenCentral()`을 하나의 그룹 저장소(`/repository/maven-public/`)로 치환할 때, Maven Central 프록시만 넣으면 `plugins { id("...") }`의 플러그인 마커 아티팩트(`.gradle.plugin`)를 찾지 못합니다. 반드시 `https://plugins.gradle.org/m2/` 프록시 저장소를 그룹 멤버로 함께 묶어야 합니다.
4. **`buildSrc`와 Composite Build 중복 로그**: `buildSrc`나 `includeBuild`를 포함하는 프로젝트에서는 포함된 빌드마다 Init Script의 `settingsEvaluated`가 실행되므로 치환 로그가 여러 번 출력될 수 있습니다. 이는 정상 동작이며, 모든 하위 빌드의 레포지토리가 빠짐없이 치환되고 있다는 신호입니다.

### 실무 적용 전 점검 체크리스트

- [ ] `*.init.gradle.kts`에서 `providers`를 최상위가 아닌 `settingsEvaluated`/`afterProject` 내부에서 호출했는가?
- [ ] `gradle.afterProject`에 `if (repositories.isNotEmpty())` 가드를 넣어 `FAIL_ON_PROJECT_REPOS` 설정과 충돌하지 않는가?
- [ ] `gradle-wrapper.properties`에 `distributionSha256Sum`을 고정하고, 자격증명은 `~/.gradle/gradle.properties`나 CI Secret으로 분리했는가?
- [ ] 사내 그룹 저장소에 Maven Central과 Gradle Plugin Portal(`https://plugins.gradle.org/m2/`) 프록시가 모두 포함되어 있는가?
- [ ] 운영 환경에서 `isAllowInsecureProtocol`을 제거하고 HTTPS + 사내 CA TrustStore 검증을 마쳤는가?

## 참고 자료

{% linkpreview "https://docs.gradle.org/8.14.3/userguide/init_scripts.html" %}
{% linkpreview "https://docs.gradle.org/8.14.3/userguide/gradle_wrapper.html" %}
{% linkpreview "https://docs.gradle.org/8.14.3/userguide/organizing_gradle_projects.html#sec:custom_gradle_distribution" %}
