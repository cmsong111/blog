---
title: "Follow the Windows or macOS theme in a Swing app"
description: "Read the Windows or macOS theme at startup, fall back to the light palette if the lookup fails, and override the theme with a JVM launch option."
date: 2026-11-30 00:00:04 +0900
tags: [java, swing, configuration]
alt_url: /posts/java-swing-os-theme-detection/
---

> My Swing restaurant app reads the Windows or macOS appearance setting before opening its first window in `SYSTEM` mode. A JVM option can pin either palette, and a failed lookup falls back to light.

The examples come from the Java 17 version of the Restaurant Information System (RSIS).

## Keep the requested mode and the palette separate

Once I had [two Swing palettes](/en/posts/java-swing-figma-light-dark-theme/), I had to decide which one to load before constructing the first window. At launch, a user can request light or dark explicitly, or ask the app to follow the desktop appearance. By the time Swing creates a panel, that preference has to resolve into a concrete palette that components can paint with immediately—otherwise panels end up branching on OS checks throughout the UI layer.

Separating `ThemeMode` (the launch preference) from `ResolvedTheme` (the concrete palette choice) keeps platform detection out of every view. With the lookup confined to startup code, each panel receives an `AppTheme` that already carries the exact colors it needs. Pinning `LIGHT` or `DARK` through a JVM property also makes visual regression checks and screenshots repeatable across different machines regardless of the host desktop setting.

| JVM option | System lookup | Palette at launch |
| --- | --- | --- |
| `-Drsis.theme=LIGHT` | Skipped | Light |
| `-Drsis.theme=DARK` | Skipped | Dark |
| `-Drsis.theme=SYSTEM` or omitted | Once at startup | Detected appearance |
| System mode with a failed or unavailable lookup | Failed or unsupported | Light |

RSIS reads `rsis.theme` as a JVM system property. The parser trims the value and converts it to uppercase, so `dark` works too. An empty or unrecognized value selects `SYSTEM`, keeping typos from aborting startup. I pin the theme for screenshots and use `SYSTEM` when I want to see what happens on a particular desktop. [RSIS theme mode](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/domain/settings/ThemeMode.java#L4-L29)

## Read the current Windows user's app preference

On Windows, RSIS asks the registry for `AppsUseLightTheme` under the current user's personalization settings rather than `SystemUsesLightTheme`. Windows stores the taskbar/shell theme and the application window theme separately, so reading `AppsUseLightTheme` keeps RSIS consistent with other desktop apps when a user pairs a dark taskbar with light application windows. The command uses `/v` to return one named value. You can run the same query in PowerShell to see what the detector receives. [Microsoft's reg query reference](https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/reg-query)

```powershell
reg query "HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize" /v AppsUseLightTheme
```

The output can include the full registry path, blank lines, and an indented value line. The parser finds the line with `AppsUseLightTheme` and reads its last whitespace-delimited field instead of assuming a fixed line number, which protects it from minor Windows locale or formatting differences. In `AppsUseLightTheme    REG_DWORD    0x0`, the `0x0` means dark, while `0x1` means light. The parser also returns light whenever the value name is missing or malformed.

JUnit tests the parser by passing it strings for dark, light, and a missing value. One fixture includes the registry path and blank lines. Another ends in Windows-style `CRLF`. You can run those cases on any development machine. On Windows, you can also compare the live `reg query` output with what the app logs at startup. [RSIS detector and Windows parser](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/infrastructure/system/WindowsMacOsThemeDetector.java#L24-L55)

## Use the global appearance preference on macOS

On macOS, RSIS runs `defaults read -g` under the logged-in account. The `-g` flag reads the user's global preferences, which apps can share. [Apple's preferences domain documentation](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/UserDefaults/AboutPreferenceDomains/AboutPreferenceDomains.html)

```bash
defaults read -g AppleInterfaceStyle
```

RSIS trims the output and compares it with `Dark`, ignoring case. A match selects dark. Other output, including an error message for a missing key—which macOS emits when the user has light mode selected—falls back to light. Both platforms return `ResolvedTheme`, so Windows and macOS output parsing stays inside one detector class. Any additional desktop backend only needs to read its native setting and return that same enum.

I chose standard OS CLI utilities (`reg query` and `defaults read`) over JNI or JNA bindings because RSIS can stay pure Java 17 without shipping platform-specific native libraries or maintaining separate architecture builds. That choice has clear trade-offs, though. First, RSIS resolves the palette once at startup, so switching the desktop appearance while the app is open requires a relaunch; live theme switching would require an OS preference listener and a full Swing component-tree repaint pass. Second, subprocess detection does not generalize cleanly to fragmented Linux desktops (where GNOME, KDE, and Wayland environments store appearance settings differently) or locked-down sandboxes that forbid spawning external commands—in those environments, use XDG Desktop Portal integration or an explicit configuration option instead.

## Resolve the palette before entering the EDT

Startup reads the JVM property first and runs the detector only for `SYSTEM`. It then builds the `AppTheme` with the palette and typography RSIS loaded from its bundled fonts.

```java
ThemeMode mode = ThemeMode.parse(System.getProperty("rsis.theme"));
ResolvedTheme resolved = mode.resolve(mode == ThemeMode.SYSTEM
        ? new WindowsMacOsThemeDetector().detect()
        : ResolvedTheme.LIGHT);
AppTheme theme = AppTheme.of(resolved, typography);
```

The startup thread launches the OS command with `ProcessBuilder` and waits up to three seconds for it to exit. A timeout, non-zero exit code, or I/O failure selects light so the app never fails to boot because of an appearance check. If something interrupts the wait, the detector restores the thread's interrupt flag before returning the fallback. Once the palette is ready, RSIS hands off to `SwingUtilities.invokeLater`. On the event dispatch thread, it installs the theme defaults and builds the screens with a single consistent palette from the very first frame. [RSIS startup sequence](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/RsisApplication.java#L120-L147)

> Warning: Never run `ProcessBuilder` theme detection on the Swing EDT, and never wait on an OS subprocess without a bounded timeout. Blocking the EDT delays window creation and freezes input dispatch; omitting a timeout or swallowing `InterruptedException` without restoring the interrupt flag can hang startup indefinitely if a system utility stalls.
{: .prompt-warning }

![RSIS starts in light mode with SYSTEM on the Linux verification runner](/assets/images/2026-11-30/rsis-start-system-linux.png)
_Figure 1. On the Linux runner, `SYSTEM` opens the app in the default light theme._

![RSIS starts in dark mode with an explicit DARK override](/assets/images/2026-11-30/rsis-start-explicit-dark.png)
_Figure 2. The same app starts in dark mode on Linux with an explicit `DARK` setting._

## Verify the lookup and the override

On Windows or macOS, set the desktop to dark and run each Java command from an RSIS checkout. Close the app cleanly between runs so each launch evaluates the startup path from scratch. With a working system lookup, `SYSTEM` should open in dark and `LIGHT` should open in light. Compare the same view in both runs. The startup log records the requested mode and the palette that was applied.

```bash
./gradlew shadowJar
java -Drsis.theme=SYSTEM -jar build/libs/restaurant-information-system-2.0.0-SNAPSHOT-all.jar
java -Drsis.theme=LIGHT -jar build/libs/restaurant-information-system-2.0.0-SNAPSHOT-all.jar
./gradlew test --tests 'org.example.rsis.infrastructure.system.WindowsMacOsThemeDetectorTest'
```

In Windows PowerShell, use `.\gradlew.bat` for Gradle and quote JVM options like `"-Drsis.theme=SYSTEM"`. Run the parser test on any development machine to check the Windows output cases without changing the desktop theme. Even on a Linux verification runner where OS detection is unsupported, launching once with `SYSTEM` and once with `DARK` verifies both the safe light fallback and the explicit override path deterministically.

- [ ] Launch in `SYSTEM` mode on a dark Windows or macOS desktop and verify the resolved palette is dark.
- [ ] Force `-Drsis.theme=LIGHT` on the same dark desktop and confirm the app skips the OS lookup and renders in light mode.
- [ ] Verify that missing keys, failed commands, timeouts, and unsupported platforms fall back cleanly to light mode.
- [ ] Confirm that subprocess execution runs on the startup thread (not the EDT) with a bounded timeout and proper interrupt handling.

{% linkpreview "https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/reg-query" %}

{% linkpreview "https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/UserDefaults/AboutPreferenceDomains/AboutPreferenceDomains.html" %}
