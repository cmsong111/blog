---
title: "gradle-git-properties로 Swagger UI에 마지막 커밋 정보 표시하기"
description: "Spring Boot에서 gradle-git-properties 플러그인과 GitProperties 빈을 활용해 Swagger UI에 마지막 커밋 해시, 브랜치, 커밋 링크, 배포 시각을 표시하는 방법과 테스트·CI·운영 주의사항을 정리합니다."
date: 2024-10-05 12:00:00 +0900
tags: [spring-boot, rest-api, documentation, gradle, git]
alt_url: /en/posts/swagger-git-properties-commit-info/
---

> 개발 서버 배포 후 프론트엔드와 협업할 때 "어느 커밋이 반영됐는지" 즉시 확인할 수 있도록, `gradle-git-properties`와 `GitProperties` 빈으로 Swagger UI 상단에 마지막 커밋 정보를 표시하는 방법을 정리합니다.

> 기준 환경: Spring Boot 3.x, Kotlin, Java 21, Gradle Kotlin DSL, `springdoc-openapi-starter-webmvc-ui`
{: .prompt-info }

## 도입 배경: 배포 커밋 확인 비용 줄이기

API 스펙을 수정해 개발 서버나 스테이징 서버에 배포한 뒤 프론트엔드와 연동하다 보면 "방금 머지한 커밋이 올라갔는지", "지금 떠 있는 서버가 `main` 브랜치인지 피처 브랜치인지" 확인하는 질문이 반복됩니다. QA 과정에서 버그 리포트가 올라왔을 때도 현재 서버가 이전 커밋을 띄우고 있었는지, 방금 배포된 빌드의 문제인지부터 따져야 합니다. 매번 GitHub Actions 실행 로그나 컨테이너 이미지 태그, 서버 SSH 접속 기록을 뒤지는 대신 협업 대상자가 이미 열어 두고 있는 API 문서 화면에 배포 정보를 노출하는 편이 훨씬 빠릅니다.

| 확인 방식 | 장점 | 단점 |
| :--- | :--- | :--- |
| CI 로그 / 컨테이너 태그 확인 | 애플리케이션 코드 수정 불필요 | 프론트엔드·QA가 직접 확인하기 번거롭고 접근 권한이 필요 |
| `/actuator/info` 엔드포인트 | 모니터링 도구·자동화 스크립트 연동에 적합 | API 문서와 화면이 분리되어 별도 URL을 기억해야 함 |
| Swagger UI `Info` 영역 | API 화면에서 커밋 링크·시각·브랜치 즉시 확인 | 운영 노출 제어·테스트 리소스·CI 체크아웃 관리 필요 |

Swagger UI 최상단 `Info` 영역에 커밋 해시, 브랜치, 커밋 링크, 커밋 시각, 빌드 버전을 표시하면 별도 메신저 문의 없이도 현재 배포 상태를 바로 검증할 수 있습니다.

### 언제 이 방식을 쓰지 말아야 하는가

모든 환경에 Swagger UI 커밋 정보를 노출할 수는 없습니다. 외부 파트너나 일반 사용자에게 공개하는 Public API 문서에는 내부 브랜치명, 커밋 메시지, 개발자 이메일, 저장소 URL 같은 정보가 보안상 노출되어서는 안 됩니다. 또한 `.git` 디렉터리가 포함되지 않는 소스 압축본(tarball) 기반 빌드 환경이나, 규제 요건상 빌드 메타데이터 노출을 금지하는 프로덕션 환경에서는 이 방식을 비활성화하고 내부 관제 도구에서만 버전 태그를 추적하는 편이 안전합니다.

## gradle-git-properties 플러그인 설정과 내부 동작

빌드 시점의 Git 메타데이터를 애플리케이션으로 넘기려면 `build.gradle.kts`에 `com.gorylenko.gradle-git-properties` 플러그인을 추가합니다.

```kotlin
// build.gradle.kts
plugins {
    kotlin("jvm") version "1.9.25"
    kotlin("plugin.spring") version "1.9.25"
    id("org.springframework.boot") version "3.5.16"
    id("io.spring.dependency-management") version "1.1.7"
    id("com.gorylenko.gradle-git-properties") version "2.5.7"
}

group = "org.project"
version = "2.0.0"

dependencies {
    implementation("org.springframework.boot:spring-boot-starter-web")
    implementation("org.springdoc:springdoc-openapi-starter-webmvc-ui:2.8.17")
}
```

이 설정만으로 `GitProperties` 빈이 자동 등록되는 내부 흐름은 다음과 같습니다.

1. **빌드 시 리소스 생성**: 플러그인이 등록한 `generateGitProperties` 태스크가 Gradle의 `processResources` 태스크에 연결됩니다. 빌드할 때 저장소의 `.git` 디렉터리에서 브랜치·커밋 해시·메시지·시각·원격 저장소 URL을 읽어 `build/resources/main/git.properties` 파일을 자동으로 생성합니다.
2. **조건부 자동 구성**: Spring Boot의 `ProjectInfoAutoConfiguration`이 `@ConditionalOnResource(resources = "${spring.info.git.location:classpath:git.properties}")` 조건을 평가합니다. 클래스패스에 `git.properties` 파일이 존재할 때만 `GitProperties` 빈을 컨텍스트에 등록하므로, 파일이 없으면 빈 자체가 만들어지지 않습니다.
3. **접두사 자동 제거와 조회**: `GitProperties`는 파일 내부의 `git.` 접두사를 자동으로 떼어 내어 메모리에 보관합니다. 덕분에 `gitProperties.branch`, `gitProperties.shortCommitId`, `gitProperties.commitTime` 같은 타입 안전 프로퍼티뿐 아니라 `gitProperties.get("commit.message.full")`처럼 임의 키도 바로 조회할 수 있습니다.

필요하다면 `build.gradle.kts`에 `gitProperties { ... }` 블록을 추가해 출력 동작을 세밀하게 제어할 수 있습니다. 예를 들어 `keys` 목록을 지정하면 커밋 작성자 이메일이나 빌드 호스트명 같은 민감 필드를 `git.properties` 파일 생성 단계에서 아예 제외할 수 있습니다. 또한 `.git` 폴더가 없는 환경에서 빌드가 중단되지 않게 하려면 `failOnNoGitDirectory = false` 옵션을 설정하는 방법도 플러그인에서 공식 지원합니다.

## SwaggerConfig에 커밋 정보 표시하기

자동 등록된 `GitProperties` 빈을 `SwaggerConfig`에 주입받아 OpenAPI `Info`의 `description`과 `version`을 구성합니다.

```kotlin
// src/main/kotlin/org/project/portfolio/config/SwaggerConfig.kt
package org.project.portfolio.config

import io.swagger.v3.oas.models.Components
import io.swagger.v3.oas.models.OpenAPI
import io.swagger.v3.oas.models.info.Contact
import io.swagger.v3.oas.models.info.Info
import io.swagger.v3.oas.models.security.SecurityScheme
import org.springframework.boot.info.GitProperties
import org.springframework.context.annotation.Bean
import org.springframework.stereotype.Component
import java.time.ZonedDateTime
import java.time.format.DateTimeFormatter

/** Swagger 설정 */
@Component
class SwaggerConfig(
    private val gitProperties: GitProperties,
) {
    @Bean
    fun openAPI(): OpenAPI {
        return OpenAPI().components(
            Components().apply {
                securitySchemes(
                    mapOf(
                        BEARER_AUTH to securityScheme(),
                    ),
                )
            },
        ).info(info())
    }

    /**
     * Bearer Auth Security Scheme
     */
    private fun securityScheme(): SecurityScheme {
        return SecurityScheme()
            .type(SecurityScheme.Type.HTTP)
            .description(
                """<h3>Bearer Auth</h3>
                <p>JWT Token을 발급받아 Header에 넣어 요청합니다.</p>
                <p>Bearer [JWT Token 값]</p>
                """.trimIndent(),
            )
            .scheme("bearer")
            .bearerFormat("JWT")
    }

    /**
     * OpenAPI Info
     */
    private fun info(): Info {
        // Timezone 적용
        val zonedDateTime: ZonedDateTime = ZonedDateTime.ofInstant(gitProperties.commitTime, ZonedDateTime.now().zone)
        val formatter: DateTimeFormatter = DateTimeFormatter.ofPattern("yyyy년 MM월 dd일 a hh:mm")

        // Commit URL
        val commitUrl: String = gitProperties.get("remote.origin.url").replace(".git", "/commit/${gitProperties.shortCommitId}")

        return Info().apply {
            title = "Portfolio Article API"
            description = """<h2>Article API</h2>
                <p>You can See Full Source Code at <a target="_blank" href="${gitProperties.get("remote.origin.url")}">Github</a></p>
                <p>API Document is generated by Swagger</p>
                |<h4>Last Commit Information</h4>
                |<p><strong>Message:</strong> ${gitProperties.get("commit.message.full")}</p>
                |<p><strong>Branch:</strong> ${gitProperties.branch}</p>
                |<p><strong>Commit URL:</strong> <a href="$commitUrl" target="_blank">$commitUrl</a></p>
                |<p><strong>Commit ID:</strong> ${gitProperties.commitId}</p>
                |<p><strong>Commit Time:</strong> ${zonedDateTime.format(formatter)}</p>
                |<p><strong>Committed by:</strong> ${gitProperties.get("commit.user.name")} (${gitProperties.get("commit.user.email")})</p>
            """.trimMargin()
            termsOfService = ""
            contact = Contact().apply {
                name = "Namju Kim"
                email = "user@example.com"
            }
            version = gitProperties.get("build.version")
        }
    }

    companion object {
        const val BEARER_AUTH: String = "Bearer_Authentication"
    }
}
```

`gitProperties.commitTime`은 `Instant`이므로 `ZonedDateTime.ofInstant(...)`로 변환해 포맷팅합니다. Docker 컨테이너 기본 타임존이 `UTC`라면 `ZonedDateTime.now().zone`도 `UTC`를 반환하므로, 컨테이너 환경 변수에 `TZ=Asia/Seoul`을 설정하거나 코드에서 `ZoneId.of("Asia/Seoul")`을 명시해야 팀이 기대하는 한국 시각으로 출력됩니다.

`remote.origin.url`의 `.git`을 `/commit/${gitProperties.shortCommitId}`로 치환하면 클릭 한 번으로 GitHub 커밋 diff로 이동합니다. 다만 로컬이나 CI 환경의 `origin` 원격 주소가 HTTPS(`https://github.com/org/repo.git`)가 아니라 SSH 형식(`git@github.com:org/repo.git`)으로 잡혀 있다면 단순 `.replace(".git", ...)`만으로는 브라우저에서 열리는 링크가 되지 않습니다. SSH 원격을 쓰는 팀이라면 `git@github.com:` 접두사를 `https://github.com/`으로 함께 치환하거나, `remote.origin.url`이 비어 있을 때의 폴백 문자열을 두는 편이 안전합니다. 또한 `gitProperties.get(...)`은 해당 키가 파일에 없으면 `null`을 반환하므로, 커스텀 `keys` 제한을 걸었다면 null 안전 처리(`?: ""`)도 함께 챙겨야 합니다.

## 테스트와 CI/CD, 운영 환경 주의사항

### 1. 테스트 환경의 `NoSuchBeanDefinitionException` 방지

IDE에서 `processResources` 없이 테스트를 실행하면 `git.properties`가 없어 `GitProperties` 빈이 등록되지 않고, `SwaggerConfig` 주입 단계에서 `NoSuchBeanDefinitionException`이 발생합니다.

`GitProperties?` nullable 주입 대신 `src/test/resources/git.properties` 더미 파일을 두면 프로덕션 코드에 null 분기를 넣지 않고도 `info()` 로직까지 그대로 검증할 수 있습니다.

```properties
# src/test/resources/git.properties
git.branch=File-Upload
git.build.host=MacBook-Pro.local
git.build.user.email=user@example.com
git.build.user.name=Namju Kim
git.build.version=0.0.1-SNAPSHOT
git.closest.tag.commit.count=
git.closest.tag.name=
git.commit.id=e0635482080626111ba16e5d1987f731d6fbe3be
git.commit.id.abbrev=e063548
git.commit.id.describe=
git.commit.message.full=cicd\: lint\n
git.commit.message.short=cicd\: lint
git.commit.time=2025-03-09T22\:23\:32+0900
git.commit.user.email=user@example.com
git.commit.user.name=Namju Kim
git.dirty=true
git.remote.origin.url=https\://github.com/cmsong111/Wanted-PreOnBoarding-Backend-Challenge.git
git.tags=
git.total.commit.count=49
```

### 2. GitHub Actions Shallow Clone(`fetch-depth: 0`)

`actions/checkout` 기본값은 `fetch-depth: 1`(얕은 클론)이라 태그와 전체 커밋 수가 누락됩니다. 체크아웃 단계에 `fetch-depth: 0`을 지정해 전체 히스토리를 가져옵니다.

```yaml
# .github/workflows/ci-cd.yaml
steps:
  - uses: actions/checkout@v7
    with:
      fetch-depth: 0
```

### 3. Docker 멀티스테이지 빌드에서 `.git` 누락 주의

`.dockerignore`에 `.git`을 제외해 둔 상태에서 Docker 멀티스테이지 빌드 내부에서 `./gradlew bootJar`를 실행하면 `generateGitProperties` 태스크가 `.git` 디렉터리를 찾지 못해 빌드가 실패할 수 있습니다. Docker 이미지 크기를 줄이려고 `.git`을 제외하는 프로젝트라면, CI 러너에서 먼저 `./gradlew generateGitProperties` 또는 `./gradlew bootJar`를 실행한 뒤 산출물 JAR만 이미지로 복사하거나, 필요한 시점에만 `.git` 메타데이터를 빌드 스테이지에 마운트하는 구성이 안정적입니다.

### 4. 프로덕션 환경 Swagger 노출 제어

커밋 메시지·브랜치명·이메일·저장소 URL은 내부 정보이므로 운영 프로필(`application-prod.yml`)에서 기본 비활성화합니다.

```yaml
# src/main/resources/application-prod.yml
springdoc:
  api-docs:
    enabled: ${SWAGGER_ENABLED:false}
  swagger-ui:
    enabled: ${SWAGGER_ENABLED:false}
```

> 주의: `swagger-ui.enabled`만 끄면 `/v3/api-docs` JSON에 커밋 정보가 그대로 노출됩니다. `api-docs.enabled`도 반드시 함께 꺼야 합니다.
{: .prompt-warning }

## 정리

`gradle-git-properties`와 `GitProperties` 빈을 `SwaggerConfig`에 연결하면 별도 소통 없이도 Swagger UI에서 현재 서버의 배포 커밋을 즉시 확인할 수 있습니다. 프로젝트에 도입하기 전에 아래 항목을 점검하면 테스트·CI·운영 환경에서 발생하는 문제를 미리 막을 수 있습니다.

- [ ] `src/test/resources/git.properties` 더미 파일을 추가해 IDE 단독 테스트에서 `NoSuchBeanDefinitionException`이 나지 않는지 확인했는가?
- [ ] GitHub Actions 체크아웃 단계에 `fetch-depth: 0`을 설정해 태그와 커밋 수가 정상 기록되는지 확인했는가?
- [ ] 컨테이너 타임존(`TZ` 또는 `ZoneId`)과 `remote.origin.url`의 HTTPS/SSH 형식을 검증했는가?
- [ ] `application-prod.yml`에서 `springdoc.swagger-ui.enabled`와 `springdoc.api-docs.enabled`를 모두 기본 비활성화했는가?

{% linkpreview "https://github.com/n0mer/gradle-git-properties" %}

{% linkpreview "https://docs.spring.io/spring-boot/reference/actuator/endpoints.html#actuator.endpoints.info.git-commit-information" %}
