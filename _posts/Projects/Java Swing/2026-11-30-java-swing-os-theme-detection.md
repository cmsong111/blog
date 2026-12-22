---
title: "Swing 앱에서 Windows·macOS 테마 설정 읽기"
description: "RSIS는 시작할 때 Windows 레지스트리나 macOS 사용자 설정을 읽어 테마를 고릅니다. JVM 옵션으로 라이트나 다크를 지정하면 운영체제 조회를 건너뜁니다."
date: 2026-11-30 00:00:04 +0900
tags: [java, swing, configuration]
alt_url: /en/posts/java-swing-os-theme-detection/
---

> RSIS는 `SYSTEM` 모드에서 창을 띄우기 전에 Windows나 macOS의 테마 설정을 읽습니다. 실행 옵션으로 라이트나 다크를 지정할 수 있고, 시스템 설정을 읽을 수 없으면 라이트로 시작합니다.

예제는 RSIS의 Java 17 버전을 기준으로 합니다.

## 테마 모드와 실제 팔레트 구분하기

[라이트·다크 테마](/posts/java-swing-figma-light-dark-theme/)를 만든 다음에는 첫 창에 쓸 팔레트를 골라야 했습니다. RSIS에서 `ThemeMode`는 실행할 때 요청한 `LIGHT`, `DARK`, `SYSTEM`을 담습니다. `ResolvedTheme`에는 화면에 적용할 라이트나 다크가 들어갑니다. Swing 패널은 결정된 팔레트를 받아 그립니다.

| 입력 | 운영체제 조회 | 첫 화면에 적용하는 값 |
| --- | --- | --- |
| `-Drsis.theme=LIGHT` | 생략 | 라이트 |
| `-Drsis.theme=DARK` | 생략 | 다크 |
| `-Drsis.theme=SYSTEM` 또는 옵션 생략 | 앱 시작 시 한 번 | 운영체제 감지 결과 |
| `SYSTEM`이며 조회할 수 없음 | 조회 실패 또는 미지원 OS | 라이트 |

`-Drsis.theme`은 JVM 시스템 속성입니다. 파서는 값의 앞뒤 공백을 자르고 대문자로 바꾸므로 `dark`도 `DARK`와 같이 처리합니다. 값이 비어 있거나 모르는 이름이면 `SYSTEM`을 씁니다. [테마 모드 소스](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/domain/settings/ThemeMode.java#L4-L29)

## Windows에서 앱 색상 설정 읽기

Windows에서는 현재 사용자의 레지스트리 설정을 `HKCU`에서 읽습니다. `reg query`에 `/v AppsUseLightTheme`을 넘겨 앱의 라이트 모드 설정값을 가져옵니다. [Microsoft의 reg query 구문](https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/reg-query)

```powershell
reg query "HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize" /v AppsUseLightTheme
```

파서는 출력에서 `AppsUseLightTheme`이 있는 줄을 찾아 공백으로 나눈 뒤 마지막 값을 읽습니다. `AppsUseLightTheme    REG_DWORD    0x0`의 `0x0`은 다크, `0x1`은 라이트입니다. 레지스트리 경로가 별도 줄에 나오거나 값 앞에 들여쓰기가 있어도 이 규칙으로 읽을 수 있습니다. 값 이름을 찾지 못하면 라이트로 처리합니다. 테스트에는 레지스트리 경로와 여러 줄이 붙은 출력, Windows 줄바꿈(`CRLF`)이 포함된 출력을 넣었습니다. [Windows 파서와 감지기](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/infrastructure/system/WindowsMacOsThemeDetector.java#L24-L55)

## macOS에서 전역 모양 읽기

macOS에서는 `defaults read -g`로 여러 앱이 공유하는 현재 사용자의 전역 설정을 읽습니다. RSIS는 명령 출력의 앞뒤 공백을 걷어낸 뒤 대소문자를 무시하고 `Dark`와 비교합니다. 일치하면 다크를 적용합니다. 키가 없어서 오류 메시지가 나오면 라이트로 시작합니다. [Apple의 사용자 설정 문서](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/UserDefaults/AboutPreferenceDomains/AboutPreferenceDomains.html)

```bash
defaults read -g AppleInterfaceStyle
```

운영체제마다 읽는 값이 달라서 설정 조회는 감지기 한 곳에 모았습니다. 네이티브 JNI·JNA 바인딩 대신 OS 기본 명령(`reg query`, `defaults read`)을 선택한 이유는 추가 네이티브 바이너리나 아키텍처별 빌드 분기 없이 순수 Java 17만으로 Windows와 macOS를 지원할 수 있기 때문입니다. 다른 데스크톱을 지원할 때는 그 환경에서 앱 테마를 나타내는 설정을 먼저 확인합니다. 디자인 갤러리처럼 여러 컴퓨터에서 같은 테마로 결과물을 만들어야 할 때는 실행 옵션으로 팔레트를 고정합니다.

다만 이 접근에는 분명한 트레이드오프가 있습니다. 앱 실행 중 사용자가 운영체제 테마를 바꿨을 때 재시작 없이 즉시 팔레트를 전환해야 한다면, 단발성 서브프로세스 조회만으로는 부족하며 OS 이벤트 리스너와 Swing 컴포넌트 트리 전체 재도색 로직이 필요합니다. 또한 Linux 데스크톱(GNOME, KDE 등)처럼 테마 저장 방식이 분산된 환경이나 외부 프로세스 실행이 제한된 샌드박스 환경에서는 서브프로세스 감지 대신 XDG Desktop Portal 연동이나 명시적 설정 파일·JVM 옵션을 우선해야 합니다.

## 화면을 만들기 전에 테마 확정하기

시작 코드는 `SYSTEM`일 때만 운영체제 감지기를 호출합니다. 라이트나 다크를 지정했다면 그 값으로 `AppTheme`을 만듭니다. 이후 `SwingUtilities.invokeLater` 안에서 `AppThemeDefaults.install(theme)`을 호출해 Swing 기본값을 적용합니다. [RSIS 시작 코드](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/RsisApplication.java#L120-L147)

```java
ThemeMode mode = ThemeMode.parse(System.getProperty("rsis.theme"));
ResolvedTheme resolved = mode.resolve(mode == ThemeMode.SYSTEM
        ? new WindowsMacOsThemeDetector().detect()
        : ResolvedTheme.LIGHT);
AppTheme theme = AppTheme.of(resolved, typography);
```

시작 스레드는 `ProcessBuilder`로 명령을 실행하고 종료를 최대 3초 기다립니다. 시간이 초과되거나 입출력 오류가 나면 라이트를 적용합니다. 대기 중 인터럽트가 발생하면 스레드의 인터럽트 플래그를 복원합니다. RSIS는 시작할 때 한 번만 테마를 고르므로 운영체제 테마를 바꿨다면 앱을 다시 엽니다.

> 주의: 외부 명령 실행(`ProcessBuilder`)은 반드시 EDT 밖의 시작 스레드에서 타임아웃을 두고 수행해야 합니다. EDT에서 프로세스 종료를 기다리면 첫 창이 뜨기 전에 UI 이벤트 처리가 멈추며, 타임아웃이나 인터럽트 플래그 복원이 빠지면 OS 명령이 지연될 때 앱 시작 자체가 무한 대기 상태에 빠질 수 있습니다.
{: .prompt-warning }

![Linux 검증 환경에서 SYSTEM으로 띄운 라이트 RSIS 창](/assets/images/2026-11-30/rsis-start-system-linux.png)
_그림 1. Linux에서 `SYSTEM`으로 시작하면 기본값인 라이트가 적용됩니다._

![같은 환경에서 DARK를 명시해 띄운 다크 RSIS 창](/assets/images/2026-11-30/rsis-start-explicit-dark.png)
_그림 2. 같은 환경에서 `DARK`를 지정해 연 첫 창입니다._

## 두 가지 방법으로 선택 결과 확인하기

Windows나 macOS의 테마를 다크로 바꾼 뒤 아래 Java 명령으로 앱을 한 번씩 실행합니다. 첫 창을 닫고 다음 옵션으로 시작한 뒤 같은 화면을 엽니다. 로그의 `모드`와 `적용`을 비교하면 JVM 옵션이 최종 팔레트에 어떻게 반영되는지 확인할 수 있습니다. Windows 파서 테스트에는 `0x0`, `0x1`, 값 이름이 누락된 출력 문자열을 직접 넘깁니다.

```bash
./gradlew shadowJar
java -Drsis.theme=SYSTEM -jar build/libs/restaurant-information-system-2.0.0-SNAPSHOT-all.jar
java -Drsis.theme=LIGHT -jar build/libs/restaurant-information-system-2.0.0-SNAPSHOT-all.jar
./gradlew test --tests 'org.example.rsis.infrastructure.system.WindowsMacOsThemeDetectorTest'
```

Windows PowerShell에서는 `.\gradlew.bat`를 사용하고 JVM 옵션을 `"-Drsis.theme=SYSTEM"`처럼 따옴표로 감쌉니다.

- [ ] 운영체제가 다크일 때 `SYSTEM` 모드가 다크 팔레트를 적용하는지 확인합니다.
- [ ] 운영체제가 다크여도 `-Drsis.theme=LIGHT`를 지정하면 OS 조회를 건너뛰고 라이트를 적용하는지 확인합니다.
- [ ] 설정값이 없거나 명령이 실패·타임아웃된 환경에서도 예외 없이 라이트로 시작하는지 확인합니다.
- [ ] 외부 명령 실행이 EDT가 아닌 시작 스레드에서 타임아웃과 함께 수행되는지 확인합니다.

{% linkpreview "https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/reg-query" %}

{% linkpreview "https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/UserDefaults/AboutPreferenceDomains/AboutPreferenceDomains.html" %}
