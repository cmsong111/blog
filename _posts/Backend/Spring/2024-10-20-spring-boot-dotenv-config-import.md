---
title: "Spring Boot에서 별도 라이브러리 없이 .env 파일 로드하는 방법"
description: "Spring Boot 내장 spring.config.import로 별도 라이브러리 없이 .env 파일을 로드하는 방법과 프로퍼티 우선순위, 프로덕션 Fail-Fast 구성, 실무 주의사항을 정리합니다."
date: 2024-10-20 12:00:00 +0900
tags: [spring-boot, configuration, security]
alt_url: /en/posts/spring-boot-dotenv-config-import/
---

> Spring Boot 2.4부터 도입된 `spring.config.import`를 활용하면 외부 라이브러리나 IDE 플러그인 없이 `.env` 파일을 불러올 수 있습니다. 내부 로딩 원리와 우선순위, 프로덕션 Fail-Fast 구성, 실무 주의사항을 정리합니다.

> 본 문서는 Spring Boot 3.x (Spring Boot 2.4 이상) 기준으로 작성되었습니다.
{: .prompt-info }

## 외부 라이브러리나 IDE 플러그인 대신 내장 기능을 쓰는 이유

로컬 개발에서 DB 비밀번호, JWT 시크릿, 외부 API 키처럼 Git에 올리면 안 되는 값을 관리할 때 `.env` 파일은 가장 손쉬운 선택지입니다. 하지만 Spring Boot는 기본적으로 `.env` 파일을 읽지 않기 때문에, 많은 프로젝트가 `dotenv-java` 같은 서드파티 라이브러리를 추가하거나 IntelliJ의 EnvFile 플러그인에 의존합니다.

문제는 실행 경로가 달라질 때 드러납니다. IDE 플러그인은 IntelliJ 실행 구성에서만 동작하므로 터미널에서 `./gradlew bootRun`이나 `./gradlew test`를 실행할 때 환경 변수가 통째로 빠집니다. 반대로 외부 라이브러리는 Spring Boot 메이저 버전이 올라갈 때마다 초기화 타이밍이나 호환성을 따로 확인해야 합니다.

| 구분 | `spring.config.import` (내장) | `dotenv-java` 등 | IDE 플러그인 (EnvFile) |
| :--- | :--- | :--- | :--- |
| 의존성 | 불필요 | 라이브러리 추가 | IDE 플러그인 설치 |
| CLI 지원 | 지원 | 지원 | 미지원 |
| 통합 방식 | `Environment` 네이티브 | 별도 초기화 | OS 환경변수 주입 |
| 문법 | Java `.properties` | Shell `.env` | 플러그인별 상이 |

### 언제 내장 config import를 쓰지 말아야 하는가

내장 `spring.config.import`는 의존성 없이 IDE와 CLI 실행 환경을 통일해 주지만, 모든 `.env` 파일을 그대로 대체하지는 못합니다. `.env` 안에 Shell 스타일 변수 치환(`FOO=${BAR}`), `export KEY=VALUE` 접두사, 또는 여러 줄에 걸친 PEM 인증서·개인키 문자열이 들어 있다면 Java `.properties` 파서와 충돌합니다. 또한 운영 환경에서는 서버 디스크에 평문 `.env` 파일을 두기보다 Kubernetes Secret, AWS Secrets Manager, HashiCorp Vault 같은 전용 시크릿 관리 도구를 쓰는 것이 안전합니다.

## ConfigDataEnvironmentPostProcessor의 내부 동작 원리와 우선순위

애플리케이션 기동 초기에 `ConfigDataEnvironmentPostProcessor`가 `application.yml`을 읽으면서 `spring.config.import` 속성을 감지합니다. 이어서 `ConfigDataImporter`가 각 경로 문자열을 `StandardConfigDataLocationResolver`에 넘기고, `optional:file:.env[.properties]`는 세 조각으로 나뉘어 해석됩니다.

- `optional:`: 파일이 없어도 예외를 던지지 않고 다음 설정 소스로 넘어갑니다.
- `file:.env`: 클래스패스가 아니라 로컬 파일 시스템에서 `.env`를 탐색합니다.
- `[.properties]`: 확장자가 없는 `.env` 파일을 `PropertiesPropertySourceLoader`가 `.properties` 포맷으로 파싱하도록 힌트를 제공합니다.

파싱된 키-값은 `MutablePropertySources` 내부의 `PropertySource`로 `Environment`에 등록됩니다. `Environment`에 들어간 값은 `${JWT_SECRET}` 같은 플레이스홀더 치환뿐 아니라 Spring Boot의 Relaxed Binding 규칙도 그대로 적용됩니다. 최종 적용 우선순위는 다음과 같습니다.

1. **OS 환경변수 (`systemEnvironment`)**: Docker `-e`, Kubernetes Secret, CI 환경변수가 최우선입니다.
2. **`.env` 파일**: `spring.config.import`로 임포트된 외부 파일은 자신을 선언한 `application.yml`보다 우선순위가 높습니다.
3. **`application.yml` 기본값**: `${KEY:default}` 폴백 값은 상위 소스에 키가 없을 때만 쓰입니다.

이 우선순위 덕분에 로컬에서는 `.env`로 기본값을 덮어쓰고, 운영에서는 `.env` 파일 없이 OS 환경변수만 주입해도 코드나 설정 변경 없이 그대로 동작합니다. 또한 같은 키가 OS 환경변수와 `.env`에 동시에 있어도 OS 환경변수가 이기므로, 로컬에서 특정 키만 임시로 바꿔 테스트할 때 `JWT_SECRET=temp ./gradlew bootRun`처럼 한 번만 덮어쓸 수 있습니다.

## 로컬 개발과 프로덕션 Fail-Fast 설정 구성

안전한 운영을 위해 공통 `application.yml`에는 로컬용 기본값을 두고, `application-prod.yml`에서는 민감 정보의 기본값을 제거해 누락 시 기동 단계에서 즉시 실패(Fail-Fast)하도록 구성합니다.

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

`prod` 프로파일에서 `DATABASE_URL`이나 `JWT_SECRET`이 빠지면 더미 값으로 실행되지 않고 `IllegalArgumentException: Could not resolve placeholder` 예외로 기동이 중단됩니다.

여기서 파일 위치와 역할 분리가 중요합니다. `.env` 파일은 절대 `src/main/resources/` 안에 두지 않고 프로젝트 루트에 둡니다. 리소스 디렉터리에 넣으면 `./gradlew bootJar`로 패키징할 때 민감 키가 JAR 파일 내부에 그대로 포함될 수 있기 때문입니다. 로그 레벨이나 SQL 포맷팅처럼 팀 전체가 공유해도 되는 로컬 설정은 Git에 커밋하는 `application-local.yml`에 두고, 개인별 API 키와 비밀번호만 `.gitignore`로 차단된 `.env`에 분리하는 편이 관리하기 깔끔합니다. 팀원과 필요한 키 목록을 공유하기 위해 빈 값만 적은 `.env.template`을 Git에 커밋합니다.

```properties
# .env.template (Git 커밋)
JWT_SECRET=
IMGBB_API_KEY=
```

```gitignore
# .gitignore
.env
```

```bash
cp .env.template .env
```

## 실무 적용 시 자주 겪는 주의사항

### 1. `optional:` 누락 시 CI/Docker 기동 실패

`optional:` 없이 `file:.env[.properties]`만 적으면 `.env`가 없는 CI나 Docker 환경에서 `ConfigDataLocationNotFoundException`이 발생하며 부팅에 실패합니다. 로컬 전용 파일에는 반드시 `optional:`을 붙여야 합니다.

### 2. Shell `.env`와 Java `.properties`의 따옴표 처리 차이

Shell이나 Node.js `dotenv`는 양옆 따옴표(`"..."`)를 제거하지만, `PropertiesPropertySourceLoader`는 Java `.properties` 규칙을 따라 따옴표를 값의 일부로 포함합니다.

```properties
# 잘못된 예시: 따옴표까지 문자열에 포함됨
JWT_SECRET="my-secret-key"

# 올바른 예시: 따옴표 없이 순수 값만 작성
JWT_SECRET=my-secret-key
```

> 주의: 따옴표가 섞이면 API 401 오류나 JWT 서명 검증 실패로 이어집니다. 백슬래시(`\`) 역시 이스케이프 문자로 해석되므로 `\\`로 작성해야 합니다.
{: .prompt-warning }

### 3. Working Directory 기준 경로와 테스트 프로필 간섭 주의

`file:.env`는 프로젝트 루트가 아니라 **JVM 실행 시점의 현재 작업 디렉토리(Working Directory)** 기준입니다. 멀티 모듈 하위 경로나 다른 위치에서 `java -jar`로 실행하면 `.env`를 찾지 못하므로, IDE 작업 디렉토리를 루트로 맞추거나 `optional:file:.env[.properties];optional:file:../.env[.properties]`로 상위 경로를 함께 지정합니다.

한 가지 더 챙길 지점은 통합 테스트입니다. `@SpringBootTest`가 기본 `application.yml`을 읽으면 프로젝트 루트의 `.env` 파일도 함께 로드될 수 있습니다. 로컬 개발용 외부 API 키가 테스트 실행 중에 의도치 않게 주입되는 일을 막으려면, `src/test/resources/application.yml`에서 테스트용 더미 키를 명시하거나 `test` 프로필로 분리해 두는 편이 안전합니다.

## 정리

`spring.config.import: optional:file:.env[.properties]`에 `.env.template` 공유, `.gitignore` 차단, `application-prod.yml`의 Fail-Fast 구성을 결합하면 별도 라이브러리 없이도 로컬 편의성과 운영 보안을 함께 챙길 수 있습니다. 적용 전 아래 항목을 확인해 두면 실수를 줄일 수 있습니다.

- [ ] `spring.config.import` 경로 앞에 `optional:`을 붙여 CI·Docker 환경 기동 실패를 막았는가?
- [ ] `.env` 값에서 불필요한 양옆 따옴표(`"..."`)를 제거하고 백슬래시(`\`)를 이스케이프했는가?
- [ ] `.env`를 `src/main/resources/`가 아닌 프로젝트 루트에 두고 `.gitignore`에 등록했는가?
- [ ] `application-prod.yml`에서 민감 키의 기본값을 제거해 누락 시 Fail-Fast로 중단되도록 구성했는가?

{% linkpreview "https://docs.spring.io/spring-boot/reference/features/external-config.html" %}
