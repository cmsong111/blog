---
title: "Swing에서 운영체제의 라이트·다크 테마 설정 읽기"
description: "RSIS가 Windows 레지스트리와 macOS 설정값을 읽는 과정과, JVM 실행 옵션이 시스템 감지보다 우선하는 시작 시 테마 선택 흐름을 설명합니다."
date: 2026-11-30 00:00:04 +0900
tags: [java, swing, configuration]
alt_url: /en/posts/java-swing-os-theme-detection/
---

> RSIS는 창을 만들기 전에 Windows나 macOS의 테마 설정을 읽습니다. 시스템 설정을 따르는 모드와 JVM 실행 옵션으로 지정한 모드를 구분하고, 설정을 읽을 수 없으면 라이트 팔레트로 시작합니다.

이 글의 코드는 Java 17을 대상으로 하는 RSIS의 리팩토링 버전을 기준으로 합니다.

## 테마 모드와 실제 팔레트 구분하기

[라이트·다크 테마](/posts/java-swing-figma-light-dark-theme/)를 구현하고 나면 앱을 처음 열 때 어느 팔레트를 적용할지 정해야 합니다. 저는 RSIS에서 사용자가 요청한 모드와 화면에 적용할 결과를 따로 두었습니다. `ThemeMode`에는 `LIGHT`, `DARK`, `SYSTEM` 세 가지가 있고, `ResolvedTheme`에는 화면을 그리는 데 필요한 라이트와 다크만 있습니다.

| 입력 | 운영체제 조회 | 첫 화면에 적용하는 값 |
| --- | --- | --- |
| `-Drsis.theme=LIGHT` | 생략 | 라이트 |
| `-Drsis.theme=DARK` | 생략 | 다크 |
| `-Drsis.theme=SYSTEM` 또는 옵션 생략 | 앱 시작 시 한 번 | 운영체제 감지 결과 |
| `SYSTEM`이며 조회할 수 없음 | 실패하거나 지원하지 않는 환경 | 라이트 |

현재 설정은 실행 시 전달하는 JVM 시스템 속성입니다. 소문자로 입력해도 파서가 앞뒤 공백을 제거하고 대문자로 정규화합니다. 빈 값이나 알 수 없는 이름은 `SYSTEM`으로 처리합니다. [테마 모드 소스](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/domain/settings/ThemeMode.java#L4-L29)

## Windows에서 앱 색상 설정 읽기

Windows에서는 로그인한 계정의 설정을 `HKCU`에서 읽습니다. `/v`로 `AppsUseLightTheme`이라는 값 하나를 지정하면, RSIS가 필요한 값만 조회할 수 있습니다. 다음 명령은 설정을 조회합니다. [Microsoft의 reg query 구문](https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/reg-query)

```powershell
reg query "HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize" /v AppsUseLightTheme
```

파서는 출력에서 `AppsUseLightTheme`이 들어 있는 줄을 찾고 마지막 토큰을 읽습니다. 예시 출력 `AppsUseLightTheme    REG_DWORD    0x0`은 다크, `0x1`은 라이트입니다. 앞에 붙는 레지스트리 경로와 들여쓰기, 줄바꿈은 판단에 영향을 주지 않습니다. 값 이름이 없는 오류 출력은 라이트로 처리합니다. 테스트에 여러 줄과 Windows식 줄바꿈이 들어 있는 이유도 이 구문을 보존하기 위해서입니다. [Windows 파서와 감지기](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/infrastructure/system/WindowsMacOsThemeDetector.java#L24-L55)

## macOS에서 전역 모양 읽기

macOS에서는 `defaults`로 사용자 설정의 전역 도메인을 읽습니다. `-g`가 가리키는 도메인은 시스템이 여러 앱에 공통으로 제공하는 환경설정을 담습니다. 다음 명령에서 얻은 값을 공백을 제거한 뒤 `Dark`와 대소문자 구분 없이 비교합니다. 일치하면 다크, 다른 출력이면 라이트입니다. 라이트 환경에서 키가 없어 오류가 반환되는 경우도 같은 기본값으로 이어집니다. [Apple의 사용자 설정 문서](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/UserDefaults/AboutPreferenceDomains/AboutPreferenceDomains.html)

```bash
defaults read -g AppleInterfaceStyle
```

이 조회는 RSIS의 운영체제별 구현에 묶어 둡니다. 다른 데스크톱 환경을 지원하려면 그 환경에서 어떤 설정이 앱의 모양을 뜻하는지 먼저 확인하고 감지기를 확장할 수 있습니다. 이미 스타일을 사용자가 고르는 앱이나 디자인 갤러리에서 동일한 결과를 반복해서 얻어야 한다면 실행 옵션으로 팔레트를 고정하는 편이 맞습니다.

## 화면을 만들기 전에 테마 확정하기

다음은 시작 코드에서 테마를 결정하는 부분입니다. 명시한 모드는 운영체제 조회를 건너뜁니다. 감지 결과가 나오면 `AppTheme`을 만들고, 이후 `SwingUtilities.invokeLater` 안에서 `AppThemeDefaults.install(theme)`을 호출해 기본값을 적용합니다. [RSIS 시작 코드](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/RsisApplication.java#L120-L147)

```java
ThemeMode mode = ThemeMode.parse(System.getProperty("rsis.theme"));
ResolvedTheme resolved = mode.resolve(mode == ThemeMode.SYSTEM
        ? new WindowsMacOsThemeDetector().detect()
        : ResolvedTheme.LIGHT);
AppTheme theme = AppTheme.of(resolved, typography);
```

`ProcessBuilder`로 실행한 조회 명령은 EDT 밖에서 최대 3초까지 기다립니다. 조회 시간이 초과되거나 실행 중 입출력 오류가 나면 라이트를 선택합니다. 대기가 인터럽트되면 인터럽트 플래그를 복원합니다. 첫 창이 뜬 뒤에는 운영체제 테마를 다시 읽는 경로가 없으므로 설정을 바꾼 결과는 앱을 다시 열어 확인합니다.

![Linux 검증 환경에서 SYSTEM으로 띄운 라이트 RSIS 창](/assets/images/2026-11-30/rsis-start-system-linux.png)
_그림 1. Linux 검증 환경에서 SYSTEM을 지정했을 때의 기본 라이트 화면입니다._

![같은 환경에서 DARK를 명시해 띄운 다크 RSIS 창](/assets/images/2026-11-30/rsis-start-explicit-dark.png)
_그림 2. 같은 환경에 DARK를 명시했더니 시작부터 다크 팔레트가 적용됩니다._

## 두 가지 방법으로 선택 결과 확인하기

운영체제를 다크로 설정한 다음, 각 실행 사이에 기존 창을 닫고 아래 두 명령을 순서대로 실행합니다. 두 창에서 동일한 화면을 열고 로그의 `모드`와 `적용`을 비교하면 OS 감지 결과와 JVM 속성의 우선순위를 확인할 수 있습니다. RSIS의 Windows 파서 테스트는 레지스트리를 직접 읽는 대신 `0x0`, `0x1`, 값 이름이 없는 출력을 넣어 확인합니다.

```bash
./gradlew shadowJar
java -Drsis.theme=SYSTEM -jar build/libs/restaurant-information-system-2.0.0-SNAPSHOT-all.jar
java -Drsis.theme=LIGHT -jar build/libs/restaurant-information-system-2.0.0-SNAPSHOT-all.jar
./gradlew test --tests 'org.example.rsis.infrastructure.system.WindowsMacOsThemeDetectorTest'
```

Windows PowerShell에서는 `./gradlew` 대신 `.\gradlew.bat`를 쓰고 JVM 속성 인자를 `"-Drsis.theme=SYSTEM"`처럼 인용합니다. 아래 기준으로 시작 화면을 확인합니다.

- [ ] 운영체제가 다크일 때 `SYSTEM`이 다크를 적용합니다.
- [ ] 운영체제가 다크여도 `LIGHT`를 지정하면 라이트를 적용합니다.
- [ ] 설정값이 없거나 조회가 실패한 환경에서도 라이트로 시작합니다.
