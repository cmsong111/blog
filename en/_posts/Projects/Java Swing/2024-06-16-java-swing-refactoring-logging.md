---
title: "Adding SLF4J and Logback to a Java Swing app"
description: "Replace Swing console prints with SLF4J 2 and Logback, including provider resolution, rolling files, log levels, and deferred formatting."
date: 2024-06-16 12:00:00 +0000
tags: [java, swing, refactoring, logging]
alt_url: /posts/java-swing-refactoring-logging/
mermaid: true
image:
  path: /assets/images/2024-06-15/java-swing-thumbnail.png
  alt: Java Swing restaurant information desktop application
---

> My Swing project used `System.out.println()` for diagnostics and status updates. I moved those calls to SLF4J and Logback to control which messages appear and keep a rotating log on disk.

> The configuration examples use **SLF4J 2.x and Logback 1.5.12**.
{: .prompt-info }

## Why replace scattered console prints

When I reopened the original Swing project to refactor it, the first thing that jumped out was how many `System.out.println()` calls were scattered across frames, listeners, and HTTP helpers. Dropping a console print into a handler is convenient while checking a single variable during a class assignment, but leaving those calls in a desktop application causes three recurring problems.

First, `System.out` is a `PrintStream` whose `println()` method synchronizes on the stream instance (`synchronized (this)`). In a Swing app, the Event Dispatch Thread (EDT) handles painting and user input while worker threads handle network calls or database lookups. When both sides write to standard output at the same time, lock contention and blocking I/O can stall UI updates and make the window feel sluggish.

Second, raw console prints carry no severity level. You can't turn off verbose request traces in normal runs while keeping unexpected failures visible. Every debug statement either stays noisy forever or gets deleted and retyped the next time a bug shows up.

Third, `System.out.println()` gives you no built-in way to attach timestamps, thread names, or logger names consistently, and it won't rotate log files on disk. If a user hits a crash after closing the terminal, the diagnostic trail disappears unless you build file writing and rotation yourself. Moving to **SLF4J** and **Logback** solved all three issues without tying the Swing classes to a specific logging engine.

![Replacing direct console output in the Swing project](/assets/images/2024-06-16/screenshot-1.png)
_Figure 1. The original project used direct console output for diagnostics._

## What SLF4J does and where Logback fits

**SLF4J (Simple Logging Facade for Java)** is a logging facade rather than a logging engine. Application classes import `org.slf4j.Logger` and obtain instances from `LoggerFactory.getLogger(...)`, while a runtime backend such as Logback, Log4j 2, or JDK Logging (JUL) decides which events to keep, how to format them, and where to write them. Because the UI and service classes only depend on the facade, switching the backend later doesn't require touching application code.

Up through SLF4J 1.7, the API located its backend by searching the classpath for a static `org.slf4j.impl.StaticLoggerBinder` class. Starting with **SLF4J 2.0**, provider discovery moved to Java's standard `java.util.ServiceLoader` SPI mechanism. At startup, SLF4J reads `META-INF/services/org.slf4j.spi.SLF4JServiceProvider` from the backend JAR on the runtime classpath. Keeping exactly one provider on the classpath avoids ambiguous startup bindings.

```mermaid
flowchart TD
    APP["Swing application"] --> API["SLF4J API"]
    API -->|"ServiceLoader provider"| LB["Logback Classic"]
    API -.-> OTHER["Alternative logging provider"]
    LB --> CONSOLE["Color console appender"]
    LB --> FILE["Rolling file appender"]
```

Choosing consistent severity levels across the codebase matters just as much as wiring the dependency. I use SLF4J's five levels with clear boundaries so normal runs stay readable and troubleshooting stays targeted:

| Level | Priority | When I use it |
| :--- | :---: | :--- |
| `TRACE` | 1 (most verbose) | Narrowly scoped method entry/exit or loop-level state checks |
| `DEBUG` | 2 | Request parameters, EDT checks, and branch diagnostics while debugging |
| `INFO` | 3 | Normal lifecycle events such as startup, shutdown, and completed user actions |
| `WARN` | 4 | Recoverable anomalies, retries, or fallback paths worth investigating |
| `ERROR` | 5 (most severe) | Exceptions and failed external calls that require immediate attention |

## Adding a dependency and logging from the UI

`logback-classic` pulls in matching versions of `logback-core` and `slf4j-api` as transitive dependencies. Declaring a single stable `logback-classic` artifact is safer than pinning separate `slf4j-api` alpha releases, because it prevents API/provider version mismatches between SLF4J 1.7 and 2.x. A reusable library should depend only on `slf4j-api`, while a runnable Swing desktop application includes the concrete provider.

```xml
<!-- pom.xml -->
<dependency>
    <groupId>ch.qos.logback</groupId>
    <artifactId>logback-classic</artifactId>
    <version>1.5.12</version>
</dependency>
```

```kotlin
// build.gradle.kts
dependencies {
    implementation("ch.qos.logback:logback-classic:1.5.12")
}
```

The Swing frame defines a static class-named logger via `LoggerFactory.getLogger(MainFrame.class)` and passes dynamic values through `{}` placeholders rather than string concatenation. In the second example, Lombok's `@Slf4j` generates the exact same `private static final Logger log` field at compile time, and the SLF4J 2.x fluent API (`log.atInfo().addKeyValue(...)`) attaches structured key-value pairs cleanly.

```java
// src/main/java/com/example/swing/MainFrame.java
package com.example.swing;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

public class MainFrame {

    private static final Logger log = LoggerFactory.getLogger(MainFrame.class);

    public void loadUserProfile(String userId) {
        log.info("Loading the user profile. userId={}", userId);
        log.debug("Running on the event dispatch thread: isEDT={}", javax.swing.SwingUtilities.isEventDispatchThread());
    }
}
```

```java
// src/main/java/com/example/swing/OrderPanel.java
package com.example.swing;

import lombok.extern.slf4j.Slf4j;

@Slf4j
public class OrderPanel {

    public void submitOrder(String orderId, int amount) {
        // SLF4J 2.x fluent API supports structured arguments and lazy evaluation.
        log.atInfo()
            .addKeyValue("orderId", orderId)
            .addKeyValue("amount", amount)
            .log("Order request sent.");
    }
}
```

A console record prints the timestamp, thread name, severity level, and logger name on one line, so I can tell right away whether an action ran on `main`, the Swing EDT, or a background worker.

```text
03:01:10.885 [main] INFO  com.example.swing.MainFrame - Loading the user profile. userId=cmsong111
```

## Configuring the console and rotating files

Unlike Spring Boot, a standalone Java Swing project doesn't ship with a preconfigured color console layout or file rotation. Adding `src/main/resources/logback.xml` lets Logback pick up both appenders automatically at startup. The configuration below separates a color-coded console pattern for local runs from a plain-text rolling file appender that archives logs on disk.

Setting `<root level="INFO">` keeps third-party libraries quiet by default, while `<logger name="com.example.swing" level="DEBUG" />` turns on detailed traces only for the application's own package. `SizeAndTimeBasedRollingPolicy` rotates whenever the active file exceeds `20MB` or the calendar day rolls over, compresses older files into `.gz` archives, keeps up to 14 days of history, and enforces a `500MB` total cap so logs never fill the disk even if nobody cleans the folder manually.

```xml
<!-- src/main/resources/logback.xml -->
<?xml version="1.0" encoding="UTF-8"?>
<configuration>
    <property name="LOG_DIR" value="./logs" />
    <property name="CONSOLE_PATTERN"
              value="%d{yyyy-MM-dd HH:mm:ss.SSS} %highlight(%-5level) [%thread] %cyan(%logger{20}) - %msg%n" />
    <property name="FILE_PATTERN"
              value="%d{yyyy-MM-dd HH:mm:ss.SSS} %-5level [%thread] %logger{36} - %msg%n" />

    <!-- Color console appender for development -->
    <appender name="CONSOLE" class="ch.qos.logback.core.ConsoleAppender">
        <encoder>
            <pattern>${CONSOLE_PATTERN}</pattern>
        </encoder>
    </appender>

    <!-- Date- and size-based rolling file appender -->
    <appender name="FILE" class="ch.qos.logback.core.rolling.RollingFileAppender">
        <file>${LOG_DIR}/app.log</file>
        <rollingPolicy class="ch.qos.logback.core.rolling.SizeAndTimeBasedRollingPolicy">
            <fileNamePattern>${LOG_DIR}/app.%d{yyyy-MM-dd}.%i.log.gz</fileNamePattern>
            <maxFileSize>20MB</maxFileSize>
            <maxHistory>14</maxHistory>
            <totalSizeCap>500MB</totalSizeCap>
        </rollingPolicy>
        <encoder>
            <pattern>${FILE_PATTERN}</pattern>
        </encoder>
    </appender>

    <!-- Enable DEBUG for the application package and leave other loggers at INFO -->
    <logger name="com.example.swing" level="DEBUG" />

    <root level="INFO">
        <appender-ref ref="CONSOLE" />
        <appender-ref ref="FILE" />
    </root>
</configuration>
```

Three pattern directives do most of the readability work here:

- `%highlight(%-5level)` color-codes each level (`ERROR` in red, `WARN` in yellow, `INFO` in blue) so failures stand out while scanning console output.
- `%cyan(%logger{20})` abbreviates long package names and highlights the class name in cyan.
- `SizeAndTimeBasedRollingPolicy` combines daily rotation with per-file size limits and a hard `totalSizeCap` so log retention stays bounded on desktop machines.

![Color-coded console level output](/assets/images/2024-06-16/screenshot-2.png)
_Figure 2. The console formatter makes different log levels easier to distinguish._

## Pitfalls when adopting SLF4J and Logback

### 1. Avoid eager string concatenation in disabled log levels

Writing `log.debug("payload=" + heavyObject.toJson())` evaluates `heavyObject.toJson()` and builds the concatenated string before SLF4J even checks whether `DEBUG` is enabled. For plain values, pass them through `{}` placeholders so formatting happens only when the message is actually logged. For expensive computations such as JSON serialization, use SLF4J 2.x's fluent supplier (`log.atDebug().addArgument(() -> heavyObject.toJson()).log("payload={}")`) to defer evaluation lazily.

### 2. Never leave `<root level="TRACE">` enabled globally

Setting the root logger to `TRACE` or `DEBUG` turns on verbose internal output not just for your own Swing classes, but also for every library on the classpath—Retrofit, OkHttp, Netty, and JDBC drivers included. That noise buries your own diagnostics and burns CPU and disk I/O rapidly. Keep `<root level="INFO">` as the baseline and lower the level only on your application package.

> Leaving `<root level="TRACE">` or `<root level="DEBUG">` enabled globally can flood the local disk with HTTP client and serializer internals, and synchronous file writes on the Swing EDT can make the UI stutter. Also watch startup output for `SLF4J: Class path contains multiple SLF4J providers`: if a transitive dependency pulls in `slf4j-simple` or `slf4j-reload4j`, SLF4J may bind the wrong provider and silently ignore `logback.xml`.
{: .prompt-warning }

### 3. Resolve duplicate SLF4J provider bindings

When a transitive dependency brings in another binding JAR, inspect the dependency tree with `mvn dependency:tree` or `./gradlew dependencies` and exclude the conflicting artifact so only `logback-classic` remains on the runtime classpath.

### 4. Trade-offs of choosing Logback

For a single-process Swing desktop app, Logback is a practical default: it shares the same configuration conventions as Spring Boot and requires minimal setup. If you're building a high-throughput backend that emits tens of thousands of log events per second, Log4j 2's lock-free `AsyncLogger` offers lower tail latency at the cost of extra configuration. Inside a Swing app, if synchronous file I/O ever becomes noticeable on the EDT, wrapping the `RollingFileAppender` in Logback's `AsyncAppender` is a straightforward middle ground.

## Takeaways and verification checklist

Replacing `System.out.println()` with SLF4J 2.x and Logback decoupled the Swing UI from any single logging engine, gave each package its own verbosity level, and added bounded on-disk retention for post-mortem debugging.

Before wrapping up a logging migration, run through these four checks:

- [ ] Replace remaining `System.out.println()` debug prints with class-scoped `Logger` calls using `{}` placeholders and appropriate levels.
- [ ] Keep `<root level="INFO">` in `logback.xml` and scope `DEBUG` strictly to your application package.
- [ ] Configure `maxFileSize`, `maxHistory`, and `totalSizeCap` on `RollingFileAppender` so desktop logs stay bounded.
- [ ] Start the app, trigger work on both the EDT and a background thread, and confirm that both console and file outputs record the events without any `multiple SLF4J providers` warning.

{% linkpreview "https://www.slf4j.org/manual.html" %}
{% linkpreview "https://logback.qos.ch/manual/configuration.html" %}
