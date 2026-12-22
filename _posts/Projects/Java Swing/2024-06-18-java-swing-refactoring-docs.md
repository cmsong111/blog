---
title: Dokka를 활용한 코드 문서화 (with 배포)
description: Kotlin 프로젝트에 Gradle Dokka 플러그인을 적용해 HTML·Markdown API 문서를 생성하고, GitHub Actions와 GitHub Pages로 자동 배포하는 방법을 정리합니다.
date: 2024-06-18 12:00:00 +0000
tags: [java, swing, refactoring, documentation]
alt_url: /en/posts/java-swing-refactoring-docs/
image:
  path: /assets/images/2024-06-15/java-swing-thumbnail.png
---

> Java와 Kotlin 코드가 함께 들어 있는 Swing 리팩토링 프로젝트에 **Dokka**를 도입해 API 레퍼런스 문서를 생성하고, **GitHub Actions와 GitHub Pages**로 자동 배포한 과정을 정리합니다. Javadoc과의 차이, 의존성 충돌 우회 방법, 로컬 `file://` 미리보기와 CI 배포 시 주의할 지점까지 함께 다룹니다.

> 본 글의 설정은 **2024년 6월 기준 Dokka 1.9.10, Java 17, Gradle** 환경을 기준으로 작성되었습니다. 이후 출시된 Dokka 2.x에서는 Gradle 플러그인 설정 DSL이 일부 변경되었으므로 최신 버전 적용 시 공식 마이그레이션 가이드를 함께 확인하시기 바랍니다.
{: .prompt-info }

## Dokka란 무엇이며 Javadoc과 어떻게 다른가

프로젝트를 진행하다 보면 팀원 간의 코드 공유나 몇 달 뒤 스스로 구조를 다시 파악하기 위해 API 문서화가 필요해집니다. 소스 코드에 주석을 남기는 것만으로도 도움이 되지만, 문서화 도구를 붙이면 클래스 계층·패키지 구조·매개변수 설명을 브라우저에서 검색 가능한 정적 사이트로 유지할 수 있습니다.

기존 Java 프로젝트에서는 표준 도구인 **Javadoc**을 사용해 왔습니다. 하지만 Swing 프로젝트를 리팩토링하면서 Kotlin 파일을 함께 도입하자 Javadoc만으로는 Kotlin의 `data class`, `object`, 확장 함수, 널 가능성(`?`) 정보를 제대로 문서화할 수 없었습니다. **Dokka**는 JetBrains가 공식 제공하는 Kotlin 문서화 엔진으로, Kotlin(KDoc)과 Java(Javadoc) 소스를 동시에 파싱해 HTML, Markdown(GFM), Javadoc 등 다양한 형식으로 출력할 수 있습니다.

| 비교 항목 | Javadoc (JDK 내장) | Dokka (JetBrains Gradle 플러그인) |
| :--- | :--- | :--- |
| 지원 언어 | Java 전용 | Kotlin 및 Java 혼합 코드베이스 지원 |
| 주석 문법 | Javadoc (`@param`, `@return`, HTML 태그) | KDoc (Markdown 문법 + `@property`, `@param`, `@return`) + Javadoc 호환 |
| 출력 형식 | HTML 중심 | HTML(검색·사이드바 포함), Markdown(GFM), Jekyll, Javadoc 포맷 |
| 빌드 통합 | JDK 내장(`javadoc` 태스크)으로 의존성 추가 불필요 | Gradle/Maven 플러그인 추가 필요, 플러그인 클래스패스 관리 필요 |
| 적합한 경우 | 순수 Java 라이브러리, 외부 의존성을 최소화해야 할 때 | Kotlin 전용 또는 Java/Kotlin 혼합 프로젝트, 검색 가능한 웹 문서가 필요할 때 |

순수 Java만 사용하는 소규모 프로젝트라면 JDK 기본 `javadoc` 태스크만으로 충분하며 빌드 의존성도 늘지 않습니다. 반대로 Kotlin과 Java가 공존하는 프로젝트에서 두 언어의 공개 API를 하나의 탐색 트리 안에 묶어야 한다면 Dokka가 훨씬 실용적입니다. 다만 플러그인 자체가 Kotlin 컴파일러 분석기와 Jackson 같은 라이브러리를 클래스패스로 끌어오므로, 프로젝트 의존성과 버전이 부딪힐 때 범위를 격리해 다루는 관리 비용이 따릅니다.

## Gradle Dokka 플러그인 설치와 Jackson 충돌 우회

Dokka를 적용하려면 `build.gradle`의 `plugins` 블록에 Gradle 플러그인을 추가합니다.

```gradle
plugins {
    id "org.jetbrains.dokka" version "1.9.10"
}
```

적용 당시(2024년 6월 15일 기준) Dokka 플러그인 실행 시 내부 클래스패스에서 Jackson 버전 충돌이 발생했습니다. 애플리케이션 런타임 의존성 전체의 Jackson 버전을 강제로 내리지 않고, 이름이 `dokka`로 시작하는 Gradle 구성(configuration)에만 한정해 Jackson을 `2.15.3`으로 고정하면 충돌을 안전하게 우회할 수 있습니다. (dependency 블록 근처에 추가합니다.)

```gradle
configurations.matching { it.name.startsWith("dokka") }.configureEach {
    resolutionStrategy.eachDependency {
        if (requested.group.startsWith("com.fasterxml.jackson")) {
            useVersion("2.15.3")
        }
    }
}
```

이처럼 `configurations.matching { it.name.startsWith("dokka") }`로 범위를 좁혀 두면, Swing 앱이 실제 실행할 때 쓰는 JSON 직렬화 라이브러리 버전에는 영향을 주지 않으면서 문서 생성 태스크만 안정적으로 통과시킬 수 있습니다.

## HTML·Markdown 문서 생성과 로컬 미리보기

플러그인 설정이 끝나면 Gradle 태스크로 문서를 생성합니다. HTML API 문서는 아래 명령어로 빌드합니다.

```shell
./gradlew dokkaHtml
```

명령이 완료되면 `build/dokka/html` 디렉터리에 정적 HTML·CSS·JS 자산이 생성됩니다. 문서 저장소나 위키에 넣기 위해 Markdown 형식이 필요하다면 아래 태스크를 실행합니다.

```shell
./gradlew dokkaMarkdown
```

![생성 결과](/assets/images/2024-06-18/screenshot-1.png)
_그림 1. Dokka로 로컬에 생성한 Java Swing 프로젝트 API 문서 화면._

생성된 `build/dokka/html/index.html`을 파일 탐색기에서 더블클릭해 `file://` 경로로 열면 본문은 보이지만 좌측 사이드바 목차와 검색 기능이 정상 동작하지 않습니다. Dokka의 HTML 출력물은 JavaScript로 네비게이션 JSON 데이터를 비동기 로드하는데, 브라우저 보안 정책(CORS)이 `file://` 스킴의 로컬 `fetch` 요청을 차단하기 때문입니다. 로컬에서 전체 기능을 확인하려면 `python3 -m http.server` 같은 간단한 정적 웹 서버로 `build/dokka/html`을 띄우거나, 아래처럼 GitHub Pages에 배포해 확인해야 합니다.

## KDoc 주석과 모듈·패키지 설명 작성하기

Dokka가 의미 있는 문서를 만들려면 클래스, 프로퍼티, 공개 메서드에 KDoc 주석을 남겨야 합니다. 문법은 Javadoc과 유사하지만 본문에서 Markdown을 그대로 쓸 수 있고, Kotlin 프로퍼티에는 `@property` 태그를 사용할 수 있습니다.

```kotlin
/**
 * 이 클래스는 사람을 나타내는 클래스입니다.
 * @property name 사람의 이름
 * @property age 사람의 나이
 */
class Person(
    val name: String,
    val age: Int
) {
    /**
     * 이 함수는 사람의 이름을 출력합니다.
     */
    fun printName() {
        println(name)
    }
}
```

개별 클래스 주석만으로는 모듈 전체의 역할이나 패키지 간 경계를 파악하기 어렵습니다. 이럴 때는 모듈·패키지 설명용 Markdown 파일(`docs.md` 등)을 만들고 Gradle Dokka 설정의 `includes`에 연결합니다.

```markdown
# 패키지명

패키지에 대한 설명을 작성합니다.
```

### 예시

실제 Swing 프로젝트에서는 모듈 개요와 각 패키지의 책임을 다음과 같이 정리했습니다.

```markdown
# Module TODO Swing Application

해당 문서는 Swing을 이용한 Java, Kotlin 어플리케이션 개발 방법에 대한 문서입니다.

# Package org.example

Main 클래스가 존재하는 패키지입니다.

# Package org.example.common

공통적으로 사용되는 클래스들이 존재하는 패키지입니다. Font, Color, Dimension 등의 상수값과 공통적으로 사용되는 메소드를 정의합니다.
```

## GitHub Actions와 GitHub Pages로 자동 배포하기

코드를 수정할 때마다 로컬에서 문서를 다시 빌드해 수동으로 올리면 문서가 금방 낡아 버립니다. GitHub Actions 워크플로우를 구성해 브랜치에 푸시될 때마다 `dokkaHtml`을 실행하고 결과물을 `docs` 브랜치로 자동 배포하도록 연결했습니다.

### 1. GitHub 액션 설정

`.github/workflows/dokka.yml` 파일을 생성하고 다음과 같이 작성합니다.

```yml
name: Docs CI
# refactor 브랜치에 push 이벤트가 발생하면 실행
on:
  push:
    branches: ["refactor"]

jobs:
  docs:
    runs-on: ubuntu-latest

    steps:
        # Java 17 환경 설정
      - uses: actions/checkout@v4
      - name: Set up JDK 17
        uses: actions/setup-java@v4
        with:
          java-version: "17"
          distribution: "temurin"

      - name: permissions
        run: chmod +x gradlew

        # Dokka HTML 문서 생성
      - name: Build Documentation
        run: ./gradlew dokkaHtml

        # GitHub Pages에 배포 (docs 브랜치)
      - name: Deploy Documentation to GitHub Pages
        uses: JamesIves/github-pages-deploy-action@v4
        with:
          BRANCH: docs
          FOLDER: build/dokka/html
```

> 기본 `GITHUB_TOKEN` 권한이 읽기 전용(`read-only`)으로 설정된 저장소에서는 `JamesIves/github-pages-deploy-action@v4`가 `docs` 브랜치로 푸시할 때 `403 Permission denied` 오류가 발생합니다. 워크플로우에 `permissions: contents: write`를 명시하거나 저장소 `Settings → Actions → General`의 Workflow permissions를 확인해야 합니다. 또한 `build/dokka/html`을 `file://`로 열었을 때 사이드바가 비어 보이는 현상은 배포 오류가 아니라 브라우저 CORS 제한이므로 반드시 HTTP(S) 환경에서 검증해야 합니다.
{: .prompt-warning }

### 2. GitHub Pages 설정

1. GitHub 저장소의 `Settings → Pages`로 이동합니다.
2. Source를 `Deploy from a branch`로 두고 대상 브랜치를 `docs`로 선택합니다. 첫 워크플로우가 성공하면 `docs` 브랜치가 자동으로 생성됩니다.
3. 디렉터리를 `/(root)`로 설정합니다.
4. `Save`를 클릭합니다.

![GitHub 저장소 Settings의 Pages 배포 브랜치(docs) 설정 화면](/assets/images/2024-06-18/screenshot-2.png)
_그림 2. GitHub 저장소 Settings에서 Pages 배포 브랜치를 `docs`로 지정한 설정 화면._

### 3. 확인

GitHub Actions 탭에서 `Docs CI` 워크플로우의 빌드와 배포 단계가 모두 통과했는지 확인합니다.

![GitHub Actions 탭에서 Dokka 문서 배포 워크플로우 실행 결과](/assets/images/2024-06-18/screenshot-3.png)
_그림 3. GitHub Actions에서 Dokka 문서 빌드 및 `docs` 브랜치 배포가 완료된 실행 결과._

배포가 완료되면 `docs` 브랜치 루트에 HTML 문서가 푸시되며, GitHub Pages URL로 즉시 접근할 수 있습니다.

## 배포 결과 확인과 점검 체크리스트

리팩토링 프로젝트에서 Dokka로 생성해 GitHub Pages에 배포한 결과 화면입니다.

[https://cmsong111.github.io/Restaurant-information-system/](https://cmsong111.github.io/Restaurant-information-system/)

![GitHub Pages에 배포된 Dokka API 문서 화면과 좌측 목차](/assets/images/2024-06-18/screenshot-4.png)
_그림 4. GitHub Pages에 배포되어 좌측 목차가 정상 동작하는 Dokka API 문서 화면._

로컬 `file://`로 열었을 때 비어 있던 좌측 사이드바 목차와 패키지 탐색 트리가 HTTP(S) 배포 환경에서는 정상적으로 표시되는 것을 확인할 수 있습니다.

### README 배지 연결 팁

GitHub `README.md` 상단에 아래처럼 배지를 달아 두면 저장소를 방문한 사람이 API 문서로 바로 이동할 수 있습니다.

[![Dokka](https://img.shields.io/badge/Kdoc-7F52FF.svg?style=for-the-badge&logo=kotlin&logoColor=white)](https://cmsong111.github.io/Restaurant-information-system/)

```markdown
[![Dokka](https://img.shields.io/badge/Kdoc-7F52FF.svg?style=for-the-badge&logo=kotlin&logoColor=white)](https://cmsong111.github.io/Restaurant-information-system/)
```

Dokka 문서 자동화 파이프라인을 도입한 뒤 아래 항목을 점검합니다.

- [ ] `dokka*` 구성의 의존성 충돌 우회 설정이 애플리케이션 런타임 의존성에 영향을 주지 않는지 확인합니다.
- [ ] 모듈·패키지 설명 Markdown 파일이 `includes`에 연결되어 배포된 문서 상단에 표시되는지 확인합니다.
- [ ] GitHub Actions 워크플로우가 `docs` 브랜치에 푸시할 수 있는 `contents: write` 권한을 갖추었는지 점검합니다.
- [ ] 배포된 GitHub Pages URL에서 좌측 패키지 목차, 검색창, 클래스 상세 링크가 깨지지 않고 열리는지 직접 확인합니다.

{% linkpreview "https://kotlinlang.org/docs/dokka-introduction.html" %}
{% linkpreview "https://kotlinlang.org/docs/kotlin-doc.html" %}
