---
title: "Read Windows and macOS theme preferences from Swing"
description: "Read Windows and macOS theme preferences at Swing startup, handle a failed lookup, and let a JVM flag override the system setting."
date: 2026-11-30 00:00:04 +0900
tags: [java, swing, configuration]
alt_url: /posts/java-swing-os-theme-detection/
---

> My Swing restaurant app reads the Windows or macOS appearance preference before it creates the first window. A JVM flag can force either palette, and a failed system lookup leaves the app with a usable light theme.

The examples come from the Java 17 version of the Restaurant Information System (RSIS).

## Keep the requested mode and the palette separate

Once I had [two Swing palettes](/en/posts/java-swing-figma-light-dark-theme/), I needed a way to choose one before the first panel was built. The application has two different decisions to represent. A launch setting says whether the app should use light, use dark, or ask the system. The UI itself needs one concrete palette.

I use `ThemeMode` for the launch setting and `ResolvedTheme` for the result. That keeps platform checks in the startup code. A panel can receive a fully configured `AppTheme` even when the platform preference was missing. It also makes a run with an explicit theme independent of the machine's desktop settings.

| JVM option | System lookup | Palette at launch |
| --- | --- | --- |
| `-Drsis.theme=LIGHT` | Skipped | Light |
| `-Drsis.theme=DARK` | Skipped | Dark |
| `-Drsis.theme=SYSTEM` or omitted | Once at startup | Detected appearance |
| System mode with a failed or unavailable lookup | Fallback | Light |

The current implementation accepts a JVM system property. It normalizes case and whitespace, and an unrecognized option resolves to `SYSTEM`. Use an explicit value for screenshots that should be reproducible on different machines. Use system mode to check what a typical launch will look like on a configured desktop. [RSIS theme mode](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/domain/settings/ThemeMode.java#L4-L29)

## Read the current Windows user's app preference

On Windows, RSIS asks the registry for `AppsUseLightTheme` under the current user's personalization settings. The command uses `/v` to return one named value. You can run the same query in PowerShell to see what the detector receives. [Microsoft's reg query reference](https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/reg-query)

```powershell
reg query "HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize" /v AppsUseLightTheme
```

The output can include the full registry path, blank lines, and an indented value line. The parser searches for the value name and reads the last whitespace-separated field on that line. For example, `AppsUseLightTheme    REG_DWORD    0x0` resolves to dark. An ending of `0x1` resolves to light. If the command returns text without the value name, the parser returns light.

The implementation puts this interpretation in a plain Java method. Its JUnit test feeds the method strings for the dark value, the light value, and missing data. This makes the parsing test independent of the host OS and its current settings. Reading the registry on an actual Windows desktop is a separate check you can do when testing startup. [RSIS detector and Windows parser](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/infrastructure/system/WindowsMacOsThemeDetector.java#L24-L55)

## Use the global appearance preference on macOS

The equivalent probe in RSIS is a read through the `defaults` command. The `-g` flag selects the global preferences domain. This is a per-user lookup that the app runs under the same account as the UI. [Apple's preferences domain documentation](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/UserDefaults/AboutPreferenceDomains/AboutPreferenceDomains.html)

```bash
defaults read -g AppleInterfaceStyle
```

RSIS trims the output and compares it with `Dark`, ignoring case. A match selects dark. Other output, including a missing key, produces light. Keeping the lookup behind an OS-specific implementation gives the rest of the app a simple result. It also gives the application a place to add another platform probe if one becomes necessary.

This approach suits applications that need an initial palette. A desktop application that must update appearance while it is open needs a way to observe changes and reapply its theme to live components. RSIS chooses the palette once during startup, so you can relaunch it after changing the desktop setting.

## Resolve the palette before entering the EDT

The launch code reads the JVM setting first. That determines whether the external process needs to run at all. The relevant startup excerpt uses the typography that RSIS loads from its bundled fonts.

```java
ThemeMode mode = ThemeMode.parse(System.getProperty("rsis.theme"));
ResolvedTheme resolved = mode.resolve(mode == ThemeMode.SYSTEM
        ? new WindowsMacOsThemeDetector().detect()
        : ResolvedTheme.LIGHT);
AppTheme theme = AppTheme.of(resolved, typography);
```

A system lookup runs through `ProcessBuilder` with a three-second wait limit. A timeout or I/O failure leads to the light fallback. The detector restores the thread's interrupt flag if the wait was interrupted. This work happens on the startup thread. Once the palette is ready, RSIS schedules Swing initialization with `SwingUtilities.invokeLater` and installs the theme defaults before creating its screens. [RSIS startup sequence](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/RsisApplication.java#L120-L147)

![RSIS starts in light mode with SYSTEM on the Linux verification runner](/assets/images/2026-11-30/rsis-start-system-linux.png)
_Figure 1. On the Linux runner, SYSTEM resolves to the light fallback._

![RSIS starts in dark mode with an explicit DARK override](/assets/images/2026-11-30/rsis-start-explicit-dark.png)
_Figure 2. The same runner starts with the dark palette when DARK is set explicitly._

## Verify the lookup and the override

Set the desktop to dark and try the two launch modes using a checkout of RSIS. Close the first window before launching the second instance. The startup log records both the requested mode and the applied palette. With a working system probe, the first run should open in dark and the second in light. Open the same view in each run so the palette change is easy to compare.

```bash
./gradlew shadowJar
java -Drsis.theme=SYSTEM -jar build/libs/restaurant-information-system-2.0.0-SNAPSHOT-all.jar
java -Drsis.theme=LIGHT -jar build/libs/restaurant-information-system-2.0.0-SNAPSHOT-all.jar
./gradlew test --tests 'org.example.rsis.infrastructure.system.WindowsMacOsThemeDetectorTest'
```

In Windows PowerShell, use `.\gradlew.bat` for the Gradle commands and quote JVM options such as `"-Drsis.theme=SYSTEM"`. The parser test lets you check representative Windows outputs from any development machine. The two launches check how the chosen palette reaches the first window.

- [ ] Launch in `SYSTEM` on a dark desktop and check the resolved palette.
- [ ] Force `LIGHT` on the same desktop and compare the same view.
- [ ] Keep a light fallback for missing settings, failed commands, and unhandled platforms.
