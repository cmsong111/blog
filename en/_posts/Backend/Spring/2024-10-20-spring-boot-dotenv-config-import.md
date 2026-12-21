---
title: "Loading .env files in Spring Boot without extra libraries"
description: "Load local .env files natively using Spring Boot's spring.config.import, with property precedence rules, production fail-fast setup, and common pitfalls."
date: 2024-10-20 12:00:00 +0900
tags: [spring-boot, configuration, security]
alt_url: /posts/spring-boot-dotenv-config-import/
---

> Spring Boot 2.4 introduced `spring.config.import`, which lets you load local `.env` files directly without adding third-party libraries or IDE plugins. This post covers how the built-in loader works, how property precedence resolves, how to enforce fail-fast startup in production, and the three gotchas that trip teams up.

> Tested with Spring Boot 3.x (supported since Spring Boot 2.4+).
{: .prompt-info }

## Why use built-in config import instead of plugins or libraries

Local development always involves secrets you don't want in Git: database passwords, JWT signing keys, and third-party API keys. A `.env` file is the simplest way to keep them out of version control, but Spring Boot doesn't read `.env` files automatically.

Teams usually reach for `dotenv-java` or an IntelliJ plugin like EnvFile. Both come with friction once you switch between launch paths: IDE plugins only apply inside IntelliJ run configurations, so launching the app from a terminal with `./gradlew bootRun` or running `./gradlew test` silently drops every variable. Third-party libraries solve CLI execution, but they add another dependency to track for initialization order and compatibility across Spring Boot upgrades.

| Aspect | `spring.config.import` (built-in) | `dotenv-java` / third-party | IDE plugin (EnvFile) |
| :--- | :--- | :--- | :--- |
| Extra dependency | None | Build dependency required | IDE plugin required |
| CLI (`bootRun`) support | Supported | Supported | Not supported |
| Spring integration | Native `Environment` property source | Manual bootstrap or listener | Injects OS env vars at launch |
| Parsing syntax | Java `.properties` | Shell `.env` | Varies by plugin |

### When not to use built-in config import

Built-in `spring.config.import` keeps IDE runs and CLI runs identical with zero extra dependencies, but it isn't a drop-in replacement for every `.env` workflow. **Don't use it** if your `.env` files rely on shell-specific syntax like variable expansion (`FOO=${BAR}`), `export KEY=VALUE` prefixes, or multiline PEM certificates and private keys—Java's `.properties` parser handles those differently. And in production, avoid storing plaintext `.env` files on server disks altogether; inject secrets through Kubernetes Secrets, AWS Secrets Manager, or HashiCorp Vault instead.

## How ConfigDataEnvironmentPostProcessor loads .env and resolves precedence

Early during startup, `ConfigDataEnvironmentPostProcessor` reads `application.yml`, sees `spring.config.import`, and hands each location entry through `ConfigDataImporter` to `StandardConfigDataLocationResolver`. The string `optional:file:.env[.properties]` breaks down into three instructions:

- `optional:`: Tells Spring Boot to continue booting if `.env` doesn't exist (essential for CI and Docker).
- `file:.env`: Looks for `.env` on the local filesystem rather than the classpath.
- `[.properties]`: Gives `PropertiesPropertySourceLoader` a format hint, since `.env` has no file extension.

Spring Boot registers the parsed key-value pairs as a `PropertySource` inside `MutablePropertySources` in the `Environment`. Once loaded there, those entries work both for explicit `${JWT_SECRET}` placeholders and for Spring Boot's relaxed binding rules. When resolving a value, precedence flows in this order:

1. **OS environment variables (`systemEnvironment`)**: Values injected via `docker run -e`, Kubernetes Secrets, or CI environment variables always win.
2. **Imported `.env` file**: External files imported via `spring.config.import` override the `application.yml` that declared them.
3. **`application.yml` fallback defaults**: Inline defaults (`${KEY:default}`) apply only when neither the OS environment nor `.env` defines the key.

Because of this hierarchy, local runs pick up `.env` automatically, while production containers without a `.env` file read straight from OS environment variables with no code changes. It also means you can override a single key for a one-off local run—such as `JWT_SECRET=temp ./gradlew bootRun`—without editing your `.env` file, because `systemEnvironment` always takes precedence.

## Local defaults and production fail-fast setup

A clean pattern is to keep safe dummy defaults in the shared `application.yml` for local development, and strip those defaults in `application-prod.yml` so production fails fast if a required secret is missing.

```yaml
# src/main/resources/application.yml
spring:
  application:
    name: portfolio

  config:
    import: optional:file:.env[.properties]

  profiles:
    default: local

jwt:
  secret: ${JWT_SECRET:local-dev-secret-key-for-testing-only}
  issuer: ${JWT_ISSUER:localhost}
  access-expiry: ${JWT_ACCESS_EXPIRATION:3600}
  refresh-expiry: ${JWT_REFRESH_EXPIRATION:604800}

storage:
  imgbb:
    api-key: ${IMGBB_API_KEY:dummy-api-key}
```

```yaml
# src/main/resources/application-prod.yml
spring:
  datasource:
    url: ${DATABASE_URL}
    username: ${DATABASE_USERNAME}
    password: ${DATABASE_PASSWORD}
    driver-class-name: ${DATABASE_DRIVER:org.postgresql.Driver}

  data:
    redis:
      host: ${REDIS_HOST:localhost}
      port: ${REDIS_PORT:6379}
      database: ${REDIS_DATABASE:0}
      username: ${REDIS_USERNAME:}
      password: ${REDIS_PASSWORD:}

jwt:
  secret: ${JWT_SECRET}
```

When running with the `prod` profile, omitting `DATABASE_URL` or `JWT_SECRET` immediately aborts startup with `IllegalArgumentException: Could not resolve placeholder` instead of silently booting with a dummy key.

Keep file placement and responsibilities clearly separated. Always place `.env` in the repository root—never inside `src/main/resources/`—so `./gradlew bootJar` can never package your local secrets into the executable JAR. Put non-sensitive local toggles (like SQL formatting or debug log levels) in a committed `application-local.yml`, and reserve the Git-ignored `.env` exclusively for personal credentials and API keys. To share the expected variable names with teammates, commit a blank `.env.template` file to Git and ignore `.env`:

```properties
# .env.template (committed to Git)
JWT_SECRET=
IMGBB_API_KEY=
```

```gitignore
# .gitignore
.env
```

New teammates just copy the template and fill in their local values:

```bash
cp .env.template .env
```

## Three pitfalls to watch out for

### 1. Forgetting `optional:` breaks CI and Docker

If you write `file:.env[.properties]` without the `optional:` prefix, Spring Boot throws `ConfigDataLocationNotFoundException` whenever `.env` is absent. That immediately breaks CI pipelines and production Docker images. Always include `optional:` for local-only files.

### 2. Quotes and backslashes follow Java `.properties` rules

Shell loaders and Node.js `dotenv` strip surrounding quotes (`"..."`). `PropertiesPropertySourceLoader` does not—it follows Java `.properties` syntax, so quotes stay inside the value string.

```properties
# Wrong: quotes become part of the resolved value
JWT_SECRET="my-secret-key"

# Correct: raw value with no surrounding quotes
JWT_SECRET=my-secret-key
```

> Stray quotes in API keys or JWT secrets cause silent `401 Unauthorized` responses or signature validation failures. Also remember that Java `.properties` treats backslashes (`\`) as escape characters, so escape literal backslashes as `\\`.
{: .prompt-warning }

### 3. Relative paths depend on the JVM working directory and can affect tests

`file:.env` resolves relative to the **JVM's current working directory**, not necessarily your Git repository root. If you run a submodule from a subdirectory or invoke `java -jar` from another folder, Spring Boot won't find `.env`. Either set your IDE run configuration's working directory to the repo root, or list both locations:

```yaml
spring:
  config:
    import: optional:file:.env[.properties],optional:file:../.env[.properties]
```

Watch out for integration tests as well. When `@SpringBootTest` loads your main `application.yml`, it will also load a local `.env` if one exists in the working directory. To keep real developer API keys from leaking into automated tests, override those properties explicitly in `src/test/resources/application.yml` or isolate test runs under a dedicated `test` profile.

## Summary checklist

Combining `spring.config.import: optional:file:.env[.properties]` with a committed `.env.template`, `.gitignore`, and fail-fast production overrides keeps local setup simple without compromising production safety. Check these four items before rolling it out:

- [ ] Prefix local `.env` imports with `optional:` so CI and containers boot cleanly without the file.
- [ ] Omit surrounding quotes around values in `.env` and double-escape any literal backslashes.
- [ ] Keep `.env` at the project root (never under `src/main/resources/`) and block it in `.gitignore`.
- [ ] Remove fallback defaults for secrets in `application-prod.yml` so missing env vars fail fast at startup.

{% linkpreview "https://docs.spring.io/spring-boot/reference/features/external-config.html" %}
