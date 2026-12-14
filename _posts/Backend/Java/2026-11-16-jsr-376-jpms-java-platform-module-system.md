---
title: "JSR-376 JPMS 모듈 시스템 원리와 jlink 런타임 경량화"
description: "Java 9 JSR-376(JPMS)의 module-info.java 설계, Split Package와 강한 캡슐화 대응, jdeps·jlink 기반 Docker 커스텀 JRE 경량화 기준을 정리합니다."
date: 2026-11-16 09:00:00 +0900
tags: [java, jsr, architecture, docker, performance]
alt_url: /en/posts/jsr-376-jpms-java-platform-module-system/
mermaid: true
chart: true
---

> Java 9에서 도입된 JSR-376(JPMS)은 컴파일·부팅 시점에 모듈 의존성을 검증하고 패키지 단위 캡슐화를 강제합니다. `module-info.java` 설계, JDK 17+ 강한 캡슐화 대응, 그리고 `jdeps`·`jlink`로 Spring Boot Docker 런타임을 경량화하는 실무 기준을 정리합니다.

> 본 문서는 Java 21 LTS, Spring Boot 3.x, Docker 멀티스테이지 빌드 환경을 기준으로 작성되었습니다.
{: .prompt-info }

## 1. 클래스패스 한계와 JSR-376(JPMS) 도입 배경

Java 8까지의 평면적인 클래스패스(Classpath) 모델은 대규모 백엔드 서비스가 커지면서 세 가지 한계를 드러냈습니다. 첫째는 JAR Hell이라 부르는 의존성 해석의 불확실성입니다. 클래스패스는 나열된 JAR를 왼쪽부터 순차 탐색할 뿐 의존성 완결성을 검증하지 않습니다. 필수 JAR가 빠져도 JVM은 정상 기동한 뒤 해당 클래스가 처음 로드될 때 `NoClassDefFoundError`를 던집니다. 같은 클래스를 담은 서로 다른 버전의 JAR가 함께 올라오면 앞선 클래스가 뒤를 가리는 Shadowing이 발생해 환경별 동작이 달라집니다.

둘째는 취약한 캡슐화입니다. 기존 Java의 `public`은 모든 클래스에 열려 있어 라이브러리 내부 구현 패키지(`internal`, `impl`)도 외부 호출을 막을 수 없었습니다. JDK 역시 `sun.misc.Unsafe` 같은 내부 API를 외부 라이브러리가 직접 참조하면서 업그레이드 호환성 비용이 커졌습니다. 셋째는 모놀리식 런타임(`rt.jar`)입니다. 단순 API 서버 컨테이너에도 Swing·AWT·CORBA가 모두 담긴 전체 런타임을 포함해야 해 이미지 크기와 보안 공격 표면이 불필요하게 컸습니다.

Project Jigsaw로 추진된 [JSR-376(JPMS)](/posts/jcp-jsr-jep-jakarta-ee-overview/)은 **신뢰할 수 있는 구성(Reliable Configuration)**, **강한 캡슐화**, 그리고 **JDK 자체의 모듈화(`java.base`, `java.sql`, `java.net.http` 등 약 70개 모듈)**로 이를 해결했습니다. 실무에서는 앱 코드의 `module-info.java` 전환과 `jlink` 기반 런타임 경량화를 분리해 판단해야 합니다.

## 2. module-info.java 지시자와 모듈 그래프 설계

모듈은 패키지의 상위 캡슐화 단위이며 루트의 `module-info.java`에 외부 계약을 선언합니다. 기존 접근 제어자 위에 **모듈 가독성(Readability)**과 **패키지 공개(Accessibility)** 관문이 추가됩니다. 모듈 A가 모듈 B의 `public` 타입을 쓰려면 A가 B를 `requires`로 읽고, B가 해당 패키지를 `exports`해야 합니다.

| 지시자 | 역할 | 적용 시점 | 실무 주의점 |
| :--- | :--- | :--- | :--- |
| `requires` | 대상 모듈 읽기 의존성 선언 | 컴파일 + 런타임 | `java.base`는 암묵적 포함 |
| `requires transitive` | 의존 모듈의 공개 타입을 호출 측에 전이 노출 | 컴파일 + 런타임 | 공개 메서드 시그니처 노출 타입에만 제한 |
| `requires static` | 컴파일 필수, 런타임 선택적 의존 | 컴파일 필수 / 런타임 선택 | 어노테이션·선택적 연동에 활용 |
| `exports` | 지정 패키지의 `public` 타입 공개 | 컴파일 + 런타임 | `exports ... to <모듈>`로 대상 제한 가능 |
| `opens` | 런타임 심층 리플렉션(`setAccessible(true)`) 허용 | 런타임 전용 | `opens ... to <모듈>`로 프레임워크만 개방 |
| `uses` / `provides ... with` | `ServiceLoader` 기반 구현체 결합 | 컴파일 + 런타임 | 내부 패키지 비공개 상태로 SPI 제공 |

결제 모듈과 주문 모듈을 나눈 예시는 다음과 같습니다.

```java
// payment-module/src/main/java/module-info.java
module com.example.payment {
    requires transitive java.sql; // 공개 API 반환 타입에 java.sql.Timestamp 노출 시
    requires static io.micrometer.core; // 런타임 선택적 메트릭 연동

    exports com.example.payment.api;
    exports com.example.payment.spi;

    // internal 패키지는 exports하지 않고 ServiceLoader 구현체로만 제공
    provides com.example.payment.spi.PgClient
        with com.example.payment.internal.TossPgClient;
}
```

```java
// order-module/src/main/java/module-info.java
module com.example.order {
    requires com.example.payment;
    requires spring.context;

    exports com.example.order.service;
    // Spring 필드 주입과 Hibernate 프록시 생성을 위해 도메인 패키지만 개방
    opens com.example.order.domain to spring.core, org.hibernate.orm.core;

    uses com.example.payment.spi.PgClient;
}
```

`com.example.payment.internal`을 `exports`하지 않았으므로 `TossPgClient`가 `public`이어도 외부에서 직접 생성할 수 없으며 `ServiceLoader`로만 주입받습니다. `open module`로 전체 리플렉션을 열 수도 있지만, 필요한 패키지만 `opens ... to`로 좁히는 편이 안전합니다.

```mermaid
flowchart TD
    Order["com.example.order"] -->|"requires"| Payment["com.example.payment"]
    Payment -->|"requires transitive"| Sql["java.sql"]
    Order -.->|"전이 가독성"| Sql
    Order -->|"opens (리플렉션)"| Framework["spring.core / hibernate"]
    Payment -->|"provides ... with"| SPI["PgClient SPI"]
    Order -->|"uses (ServiceLoader)"| SPI
```

`requires transitive`를 남용하면 내부 의존성이 상위 모듈로 번져 결합도가 높아집니다. 공개 메서드 파라미터·반환 타입이나 상속 계층에 외부 타입이 직접 드러날 때만 제한적으로 사용합니다.

## 3. Classpath와 Modulepath의 부팅 검증 및 모듈 유형

JVM은 하위 호환성을 위해 `--class-path`(`-cp`)와 `--module-path`(`-p`)를 병행합니다. `--module-path`로 기동하면 `main()` 실행 전 `ModuleFinder`, `Configuration`, `ModuleLayer`가 전체 모듈 그래프를 검증합니다. 의존 모듈 누락, 순환 참조, 패키지 중복이 있으면 코드를 한 줄도 실행하지 않고 즉시 부팅을 중단합니다.

| 모듈 유형 | 배치 경로 및 조건 | 읽기 범위 | 외부 노출 규칙 | 실무 주의점 |
| :--- | :--- | :--- | :--- | :--- |
| **Explicit Named Module** | `--module-path` + `module-info.class` | `requires` 선언 모듈만 | `exports` / `opens` 패키지만 | Split Package 시 부팅 실패 |
| **Automatic Module** | `--module-path` + `module-info.class` 없음 | 모든 Named + Unnamed | 모든 패키지 자동 공개·개방 | 파일명 기반 이름 추론 위험 |
| **Unnamed Module** | `--class-path`의 모든 JAR | 모든 Named + Unnamed | 전체 노출 (Named에서 읽기 불가) | 기존 Java 8 호환, Shadowing 발생 |

클래스패스의 모든 JAR는 하나의 **Unnamed Module**에 속합니다. Unnamed Module은 모든 공개 모듈을 읽을 수 있지만, Named Module은 Unnamed Module을 `requires`할 수 없습니다. 따라서 앱을 Named Module로 전환하면 직접 의존성도 `--module-path`로 옮겨야 합니다.

`module-info.class`가 없는 레거시 JAR를 `--module-path`에 올리면 **Automatic Module**이 됩니다. `MANIFEST.MF`에 `Automatic-Module-Name`이 없으면 파일명(`my-legacy-utils-1.4.2.jar` → `my.legacy.utils`)에서 이름을 추론하므로, 추후 정식 모듈명이 달라지면 의존 빌드가 깨집니다. 공용 라이브러리는 `Automatic-Module-Name`을 미리 고정해 두어야 합니다.

서로 다른 두 Named Module이 같은 패키지(`com.example.common`)를 포함하면 `exports` 여부와 무관하게 **Split Package** 충돌로 부팅 시 `LayerInstantiationException`이 발생합니다. 과거 `javax.annotation`이 JDK와 `jsr305` JAR에 공존하며 일으킨 충돌이 대표적이며, 모듈화 전에 패키지 중복부터 해소해야 합니다.

## 4. JDK 16·17+ 강한 캡슐화와 InaccessibleObjectException 대응

앱을 `--class-path`로 실행해도 Java 17·21 업그레이드 시 JDK 자체의 **강한 캡슐화**와 마주치게 됩니다. Java 9~15는 `--illegal-access=permit`이 기본값이라 경고만 찍고 내부 리플렉션을 허용했지만, JDK 16(JEP 396)에서 기본값이 `deny`로 바뀌었고 JDK 17(JEP 403)에서는 옵션 자체가 제거되었습니다. 이제 `exports`만 되고 `opens`되지 않은 패키지나 JDK 내부 패키지에 `setAccessible(true)`를 호출하면 즉시 `InaccessibleObjectException`이 발생합니다.

```text
java.lang.reflect.InaccessibleObjectException: Unable to make field private final byte[] java.lang.String.value accessible: module java.base does not "opens java.lang" to unnamed module @5e265ba4
    at java.base/java.lang.reflect.AccessibleObject.throwInaccessibleObjectException(AccessibleObject.java:391)
    at java.base/java.lang.reflect.Field.checkCanSetAccessible(Field.java:183)
```

주로 구버전 Gson·Kryo·XStream이 `java.time`이나 컬렉션의 `private` 필드에 접근하거나, 구형 Mockito·CGLIB이 `ClassLoader.defineClass`를 호출할 때 터집니다. Spring Boot 3.x, Hibernate 6, 최신 Jackson은 `MethodHandles.Lookup` 등 공개 API로 대응을 마쳤지만 오래된 사내 라이브러리나 SDK가 남아 있으면 여전히 발생합니다.

```mermaid
flowchart TD
    Boot["JVM 부팅 (ModuleLayer 검증)"] --> Split{"동일 패키지가 두 Named Module에 존재?"}
    Split -->|"예"| ErrSplit["LayerInstantiationException (부팅 중단)"]
    Split -->|"아니오"| Reflect{"런타임 setAccessible(true) 호출?"}
    Reflect -->|"exports만 선언됨"| ErrOpen["InaccessibleObjectException"]
    Reflect -->|"opens 또는 --add-opens 허용"| Pass["심층 리플렉션 정상 실행"]
```

레거시 교체 전 임시 우회가 필요하면 JVM 실행 인자로 특정 패키지만 개방합니다. `--add-opens`는 런타임 심층 리플렉션을, `--add-exports`는 비공개 패키지의 `public` 타입 접근을 허용합니다.

```bash
# 구형 직렬화 라이브러리의 java.time 내부 필드 접근 임시 우회 예시
java --add-opens java.base/java.time=ALL-UNNAMED -jar app.jar
```

`--add-opens`는 영구 해결책이 아닌 **호환성 부채**로 관리해야 합니다. 실행 스크립트에 무분별하게 누적하면 원인 라이브러리 추적이 어려워지고 차기 LTS 업그레이드에서 내부 필드 변경 시 장애로 이어집니다. 원인 의존성과 제거 목표 버전을 기록해 두고 업그레이드 즉시 옵션을 삭제합니다.

## 5. jdeps와 jlink로 Spring Boot Docker 커스텀 JRE 빌드

실무 백엔드에서 JPMS의 효과가 가장 큰 영역은 **`jdeps`와 `jlink`를 조합한 커스텀 JRE 경량화**입니다. 앱은 기존 Spring Boot Fat JAR로 유지하되 컨테이너 런타임만 필요한 JDK 모듈로 조립합니다. [Docker 멀티스테이지 빌드 최적화](/posts/docker-image-multistage-build/)와 결합하면 개발 도구와 미사용 표준 모듈을 운영 이미지에서 제거할 수 있습니다.

Spring Boot 3.x Fat JAR는 의존 라이브러리가 `BOOT-INF/lib/*.jar` 안에 중첩되어 있어 `app.jar`만 넘기면 `jdeps`가 내부 의존성을 놓칩니다. 반드시 `jar -xf`로 압축을 푼 뒤 `--class-path 'unpacked/BOOT-INF/lib/*'`를 지정해야 합니다.

```dockerfile
# Dockerfile (Java 21 LTS + Spring Boot 3.x jlink 멀티스테이지 빌드)
FROM eclipse-temurin:21-jdk-jammy AS builder
WORKDIR /workspace

COPY build/libs/app.jar app.jar

# 1. Spring Boot Fat JAR 압축 해제
RUN mkdir -p unpacked && (cd unpacked && jar -xf ../app.jar)

# 2. jdeps로 필요한 JDK 모듈 목록 추출
RUN jdeps --ignore-missing-deps -q \
    --recursive \
    --multi-release 21 \
    --print-module-deps \
    --class-path 'unpacked/BOOT-INF/lib/*' \
    app.jar > deps.info

# 3. jlink로 최소 커스텀 JRE 조립 (동적 로드되는 TLS·인코딩 모듈 추가)
RUN jlink \
    --add-modules "$(cat deps.info),jdk.crypto.ec,jdk.charsets" \
    --strip-debug \
    --no-man-pages \
    --no-header-files \
    --compress=zip-6 \
    --output /custom-jre

# 4. 슬림 베이스 이미지에 커스텀 JRE와 앱만 복사
FROM debian:bookworm-slim
ENV JAVA_HOME=/opt/java/openjdk
ENV PATH="${JAVA_HOME}/bin:${PATH}"

COPY --from=builder /custom-jre "${JAVA_HOME}"
COPY --from=builder /workspace/app.jar /app/app.jar

WORKDIR /app
EXPOSE 8080
ENTRYPOINT ["java", "-jar", "/app/app.jar"]
```

`--multi-release 21`은 Multi-Release JAR를 Java 21 기준으로 해석하며, Java 21 `jlink`에서는 `--compress=zip-6`이 표준입니다. `--strip-debug`는 디버그 심볼을 제거하므로 스택 트레이스 줄 번호나 프로파일러 요구사항에 맞춰 적용 여부를 결정합니다.

| 베이스 구성 | 대략적인 이미지 크기 | 특징 |
| :--- | :--- | :--- |
| `eclipse-temurin:21-jdk-jammy` | 약 430 MB | 개발 도구 전체 포함 (운영 비권장) |
| `eclipse-temurin:21-jre-jammy` | 약 270 MB | 전체 표준 JDK 모듈 포함 |
| `debian:bookworm-slim` + `jlink` JRE | **약 120~140 MB** | 필요 모듈만 포함, Pull 단축 및 공격 표면 축소 |

```json
{
  "type": "bar",
  "data": {
    "labels": [
      "eclipse-temurin:21-jdk-jammy",
      "eclipse-temurin:21-jre-jammy",
      "debian:bookworm-slim + jlink JRE"
    ],
    "datasets": [
      {
        "label": "런타임 이미지 크기 (MB)",
        "data": [430, 270, 130]
      }
    ]
  },
  "options": {
    "indexAxis": "y",
    "plugins": {
      "title": {
        "display": true,
        "text": "Java 21 컨테이너 베이스 이미지별 대략적 용량 비교 (MB)"
      },
      "legend": {
        "display": false
      }
    },
    "scales": {
      "x": {
        "beginAtZero": true,
        "title": {
          "display": true,
          "text": "대략적인 크기 (MB)"
        }
      }
    }
  }
}
```
{: .chart-js }

## 6. 실무 Spring Boot 환경에서 JPMS를 도입할 때와 피할 때

일반적인 Spring Boot 비즈니스 서비스에서는 **애플리케이션 코드 전체에 `module-info.java`를 도입하지 않는 편이 유리합니다.** Spring 생태계는 클래스패스 스캐닝과 리플렉션 빈 주입, CGLIB·ByteBuddy 프록시에 깊게 의존합니다. 수십 개 의존성 중 하나라도 Split Package가 있으면 빌드가 막히고, 엔티티·설정·DTO 패키지를 매번 `opens`로 관리하는 비용이 캡슐화 이점을 넘어서기 쉽습니다.

| 접근 방식 | 적합한 상황 | 장점 | 한계 및 주의점 |
| :--- | :--- | :--- | :--- |
| **Classpath + `jlink` JRE** | 대다수 Spring Boot 웹·API·배치 서비스 | 생태계 호환성 유지, 컨테이너 경량화 즉시 확보 | 앱 내부 패키지 캡슐화는 미강제 |
| **Gradle 멀티모듈 + ArchUnit / Spring Modulith** | 도메인 경계가 필요한 중대형 서비스 | 빌드 의존성 분리, 테스트 기반 아키텍처 검증 | JVM 런타임 수준의 강제 차단은 아님 |
| **Full JPMS (`module-info.java`)** | 공개 SDK·공용 라이브러리, CLI·데스크톱 앱 | 컴파일·런타임 이중 캡슐화, SPI·`jlink` 결합 | Split Package·`opens` 관리 비용 높음 |

**JPMS(`module-info.java`)를 피해야 할 상황**은 명확합니다. 다양한 Starter와 레거시 사내 라이브러리를 조합하는 Spring Boot 서비스에서 도메인 경계를 강제하고 싶다면 Gradle 서브프로젝트(`api`/`implementation`)와 ArchUnit·Spring Modulith 테스트로 CI에서 검증하는 편이 훨씬 실용적입니다. Kotlin과 Spring을 함께 쓰는 환경에서도 `all-open`·KSP 플러그인과 모듈패스가 맞물려 설정 복잡도가 높아집니다.

반면 여러 팀이나 외부에 배포하는 **공용 SDK·클라이언트 라이브러리**라면 `module-info.java`로 내부 구현을 감출 가치가 큽니다. 완전한 모듈화 전이라도 `MANIFEST.MF`에 `Automatic-Module-Name`을 선언하고 Split Package를 방지해 두어야 합니다. `jpackage`·`jlink`로 단일 바이너리를 배포하는 CLI·데스크톱 앱도 JPMS가 잘 맞습니다.

## 7. 운영 함정과 실무 점검 체크리스트

커스텀 JRE 도입 시 로컬 테스트는 통과하고 운영에서 장애가 나는 가장 흔한 원인은 **`jdeps` 정적 분석이 놓치는 동적 모듈**입니다. 바이트코드 정적 참조만 추적하므로 런타임 동적 로드 모듈은 직접 추가해야 합니다.

- `jdk.crypto.ec`: 타원곡선 TLS/HTTPS 핸드셰이크 필수 모듈(누락 시 `SSLHandshakeException`).
- `jdk.charsets`: `EUC-KR`·`MS949` 등 비표준 인코딩 처리(누락 시 `UnsupportedCharsetException`).
- `java.instrument`: Datadog, Pinpoint, OpenTelemetry 등 APM `-javaagent` 부착에 필수.
- `jdk.management` / `jdk.localedata`: JMX 메트릭 수집과 비영어권 로케일 포맷팅에 필요.

빌드 직후에는 컨테이너 내부 모듈 목록과 내부 API 의존 여부를 명령으로 직접 검증합니다.

```bash
# 1. 커스텀 JRE 컨테이너에 실제 포함된 JDK 모듈 확인
docker run --rm my-app:latest java --list-modules

# 2. LTS 업그레이드 전 JDK 내부 API 참조 라이브러리 사전 진단
jdeps --jdk-internals --multi-release 21 --class-path 'unpacked/BOOT-INF/lib/*' app.jar
```

> `jlink` 커스텀 JRE를 적용했다면 스테이징 환경에서 외부 HTTPS 호출, DB 커넥션 풀 초기화, 비표준 인코딩, APM `-javaagent` 부착, Actuator·JMX 메트릭까지 통합 테스트로 누락 모듈 여부를 반드시 검증해야 합니다.
{: .prompt-warning }

- [ ] **목적 분리**: 앱 코드 모듈화(`module-info.java`)가 필요한지, 런타임 경량화(`jlink`)만 필요한지 먼저 구분했는가?
- [ ] **내부 API 진단**: `jdeps --jdk-internals`로 캡슐화 위반 라이브러리를 찾고, 불가피한 `--add-opens`는 제거 계획과 함께 기록했는가?
- [ ] **동적 모듈 보완**: `jdk.crypto.ec`, `jdk.charsets`, `java.instrument` 등 동적 모듈을 추가하고 `java --list-modules`로 확인했는가?
- [ ] **라이브러리 호환성**: 배포용 JAR에 `Automatic-Module-Name`을 지정하고 Split Package가 없는지 점검했는가?
- [ ] **스테이징 검증**: 커스텀 JRE 컨테이너에서 실제 TLS, DB 드라이버, 인코딩, APM 에이전트 동작을 확인했는가?

### 참고 자료

{% linkpreview "https://openjdk.org/projects/jigsaw/spec/" %}

{% linkpreview "https://openjdk.org/jeps/403" %}

{% linkpreview "https://docs.oracle.com/en/java/javase/21/docs/specs/man/jlink.html" %}
