---
title: "JSR-305에서 JSpecify로 Java Nullability와 Spring·Kotlin 연동"
description: "JSR-305의 휴면 상태와 JPMS Split Package 한계를 짚어보고, JSpecify 1.0의 TYPE_USE 문법, Spring Framework 7 채택, Kotlin 플랫폼 타입 제거, NullAway CI 게이트 구성을 정리합니다."
date: 2026-11-12 09:00:00 +0900
tags: [java, jsr, spring, kotlin]
alt_url: /en/posts/jsr-305-to-jspecify-java-nullability/
mermaid: true
---

> 휴면 상태에 머문 **JSR-305**의 구조적 한계를 짚어보고, **JSpecify 1.0**의 `TYPE_USE` 문법과 Spring Framework 7·Kotlin 2.1+·NullAway CI 게이트 구성을 정리합니다.

> 본문은 **JSpecify 1.0.0, Java 21, Spring Framework 7(Spring Boot 4), Kotlin 2.1+, NullAway 0.12+** 기준으로 작성했습니다.
{: .prompt-info }

자바는 참조 타입이 기본적으로 `null`을 허용하므로 `NullPointerException(NPE)`이 런타임까지 숨어 있기 쉽습니다. 언어 문법으로 `String`과 `String?`을 나누는 Kotlin과 달리, 자바 생태계는 어노테이션과 정적 분석기에 의존해 왔습니다. 하지만 어느 패키지의 `@Nullable`을 쓸지 합의가 없어 `javax.annotation`, `org.jetbrains.annotations`, `org.springframework.lang`이 한 프로젝트에 뒤섞이는 혼란이 오래 이어졌습니다.

---

## 1. JSR-305가 휴면 상태에 머문 배경과 JPMS·타입 시스템 한계

2006년 제안된 **JSR-305**는 `javax.annotation.Nullable`과 `@Nonnull`을 표준화하려던 시도였습니다. FindBugs와 Guava로 널리 퍼졌지만 최종 승인 없이 **휴면(Dormant)** 상태로 남았고, 세 가지 구조적 문제가 누적되었습니다.

첫째는 **JPMS(Java 9+) Split Package 충돌**입니다. `findbugs:jsr305`의 `javax.annotation` 패키지는 JDK의 `java.xml.ws.annotation` 및 Jakarta 이전 `javax.annotation-api`와 겹칩니다. [JPMS 모듈 시스템](/posts/jsr-376-jpms-java-platform-module-system/)은 두 명명 모듈의 동일 패키지 내보내기를 금지하므로 모듈 패스 전환 시 충돌이 발생합니다.

둘째는 **비표준 `@TypeQualifierDefault` 의존**입니다. JSR-305에 패키지 기본 Non-Null 규약이 없어 Spring 5~6 등이 `@Nonnull`과 `@TypeQualifierDefault`로 `@NonNullApi`를 만들었지만, 명세가 닫혀 있지 않아 도구마다 제네릭·오버라이드 해석이 달랐습니다.

셋째는 **Java 8 이전의 선언 위치 제약**입니다. `ElementType.TYPE_USE`가 없던 시절 설계되어 `List<@Nullable String>` 같은 제네릭 인자나 배열 원소의 Nullability를 표현할 수 없었고, 결국 벤더별 어노테이션 파편화로 이어졌습니다.

```mermaid
flowchart TD
    J305["JSR-305 (2006, Dormant)<br/>javax.annotation / TYPE_USE 미지원"] --> FRAG["생태계 파편화<br/>JetBrains · Spring lang · SpotBugs"]
    J305 --> SPLIT["JPMS Split Package 충돌<br/>javax.annotation 패키지 중복"]
    FRAG --> SPEC["JSpecify 1.0 (2024)<br/>org.jspecify.annotations"]
    SPLIT --> SPEC
    SPEC --> ADOPT["공통 채택<br/>Spring 7 · Kotlin 2.1+ · NullAway"]
```

---

## 2. JSpecify 1.0의 4가지 어노테이션과 TYPE_USE 정밀 문법

이 파편화를 끝내기 위해 Google, JetBrains, Broadcom(Spring), Meta, Oracle, Uber가 참여한 컨소시엄이 2024년 **JSpecify 1.0.0**을 릴리즈했습니다. `org.jspecify:jspecify:1.0.0`은 외부 의존성이 없는 경량 JAR이며, `module-info.class`에 전용 모듈명 `org.jspecify`와 패키지 `org.jspecify.annotations`를 선언해 JPMS 충돌을 차단합니다.

| 어노테이션 | 적용 대상 (`@Target`) | 역할과 의미론 |
| :--- | :--- | :--- |
| `@NullMarked` | `MODULE`, `PACKAGE`, `TYPE`, `METHOD`, `CONSTRUCTOR` | 지정 범위의 타입 사용을 **기본 Non-Null**로 선언 |
| `@NullUnmarked` | `MODULE`, `PACKAGE`, `TYPE`, `METHOD`, `CONSTRUCTOR` | `@NullMarked` 안에서 특정 구간만 **미지정** 상태로 해제 |
| `@Nullable` | `TYPE_USE` | 해당 타입 사용 위치에 `null` 허용 명시 |
| `@NonNull` | `TYPE_USE` | `@NullUnmarked` 구간이나 타입 변수에서 Non-Null 명시 |

네 어노테이션 모두 `RetentionPolicy.RUNTIME`을 갖습니다. JVM이 런타임 검사를 추가하지는 않지만, 바이트코드(`RuntimeVisibleTypeAnnotations`)에 계약이 남아 JAR만 참조하는 Kotlin 컴파일러와 정적 분석기가 타입을 읽습니다.

`@NullMarked` 패키지 안에서 제네릭·배열·중첩 타입을 표기할 때는 `TYPE_USE` 규칙(JLS 9.7.4)을 지켜야 합니다.

```java
// @NullMarked가 적용된 패키지 내부 예시
package com.example.catalog;

import java.util.List;
import java.util.Map;
import org.jspecify.annotations.NonNull;
import org.jspecify.annotations.Nullable;

public interface CatalogQueries<T extends @Nullable Object> {

    // 1. 제네릭 타입 인자 구분
    List<@Nullable String> nonNullListWithNullableElements();
    @Nullable List<String> nullableListWithNonNullElements();
    Map<String, @Nullable List<@Nullable String>> nestedGenericContract();

    // 2. 타입 변수 경계와 Non-Null 투영
    // T 상한이 @Nullable Object여도 반환값 @NonNull T는 null을 반환하지 않음을 보장
    @NonNull T requirePresent(String key);

    // 3. 배열의 TYPE_USE 위치 (대괄호 바로 앞이 배열 참조 자체를 수식)
    @Nullable String[] nonNullArrayOfNullableStrings();
    String @Nullable [] nullableArrayOfNonNullStrings();
    @Nullable String @Nullable [] nullableArrayOfNullableStrings();

    // 4. 중첩 클래스 (한정자 Outer가 아닌 실제 타입 Inner 앞에 배치)
    Outer.@Nullable Inner findNestedEntry(String code);

    final class Outer {
        public static final class Inner {}
    }
}
```

규칙은 단순합니다. `TYPE_USE` 어노테이션은 **바로 뒤 타입 구성 요소**를 수식합니다. `String @Nullable []`은 배열 자체가 Nullable이고 원소는 Non-Null이며, `@Nullable String[]`은 원소가 Nullable입니다. 중첩 클래스도 한정자 `Outer`가 아닌 `Outer.@Nullable Inner`로 적어야 컴파일됩니다.

---

## 3. Nullability 어노테이션 대안 비교와 적용 한계

실무에서는 여러 Nullability 어노테이션이 공존하므로, 도입 기준을 표로 정리해 두는 편이 명확합니다.

| 어노테이션 세트 | 패키지 기본 Non-Null | `TYPE_USE` 제네릭·배열 | JPMS 안전성 | 주요 지원 생태계 |
| :--- | :--- | :--- | :--- | :--- |
| **JSR-305 (`findbugs:jsr305`)** | 비표준(`@TypeQualifierDefault`) | 미지원 | Split Package 위험 | 레거시 호환용 |
| **JetBrains (`org.jetbrains.annotations`)** | 미지원 | 지원 | 안전 | IntelliJ, Kotlin |
| **Spring 5~6 (`org.springframework.lang`)** | `@NonNullApi` (JSR-305 의존) | 미지원 | 전이 의존 주의 | Spring 7 Deprecated |
| **Checker Framework** | 도구 전용 설정 | 지원 | 안전 | 최고 엄격도, 빌드 비용 높음 |
| **JSpecify 1.0 (`org.jspecify.annotations`)** | 표준 `@NullMarked` | 완벽 지원 | 전용 모듈 `org.jspecify` | **Spring 7, Kotlin 2.1+, NullAway** |

[Jakarta Bean Validation](/posts/jsr-380-jakarta-bean-validation/)의 `@NotNull`과는 층위가 다릅니다. `@NotNull`은 HTTP DTO 등 외부 경계에서 **런타임 입력을 검증**해 `400 Bad Request`를 반환하고, JSpecify는 내부 코드의 **컴파일 타임 계약**입니다. `@NullMarked`만 믿고 DTO에서 `@NotNull`을 빼면 Jackson이 `null`을 그대로 주입하므로 둘은 함께 써야 합니다.

다음 세 경우에는 전면 도입을 보류하거나 범위를 좁혀야 합니다.

- **분석기·Kotlin 소비자가 없는 순수 Java**: NullAway 같은 CI 게이트 없이 `@NullMarked`만 달면 `null` 전달을 막지 못합니다.
- **구형 바이트코드 도구**: Java 8 미만 호환이 필요하거나 구형 조작기가 `RuntimeVisibleTypeAnnotations`를 못 읽으면 빌드가 깨집니다.
- **미주석 서드파티 래퍼**: 어노테이션이 없는 외부 라이브러리 반환값은 `@NullMarked` 안에서도 미지정(unspecified)이므로 방어 검사를 생략하면 안 됩니다.

---

## 4. Spring Framework 7과 Spring Boot 4의 JSpecify 전면 채택

Spring Framework 5~6의 `org.springframework.lang.Nullable`과 `@NonNullApi`는 내부적으로 JSR-305의 `@Nonnull`과 `@TypeQualifierDefault`에 의존했습니다. 이 때문에 `ResponseEntity<@Nullable Body>`나 `Map<String, @Nullable Object>` 같은 제네릭 Nullability를 표현하지 못했고 휴면 스펙의 제약을 그대로 안고 있었습니다.

**Spring Framework 7(Spring Boot 4 기반)**은 `org.springframework.lang` Nullability 어노테이션을 Deprecated하고, Spring Core·MVC·WebFlux·Data·Security 전반에 **JSpecify 1.0**을 전면 채택했습니다.

실무 변화는 세 가지입니다. 첫째, `RestClient`·`JdbcClient`·`ConversionService`의 제네릭 인자가 `TYPE_USE`로 정밀해져 키·값 Nullability가 정확히 전달됩니다. 둘째, Spring Data 4+에서 `@Nullable Member findByEmail(String email)`과 `Member getById(String id)`의 조회 계약이 시그니처만으로 구분됩니다. 셋째, Spring 7이 `org.jspecify:jspecify`를 API 의존성으로 노출하므로 JSR-305 없이 바로 쓸 수 있고 OpenRewrite로 일괄 전환할 수 있습니다.

> Spring Boot 3.x에서도 `org.jspecify:jspecify:1.0.0`을 먼저 추가해 도메인 패키지에 적용해 두면 Spring Boot 4 업그레이드 변경 폭을 줄일 수 있습니다.
{: .prompt-tip }

---

## 5. Kotlin 플랫폼 타입 제거와 JSpecify Strict Mode 동작

Java·Kotlin 혼용 프로젝트에서 가장 잦은 NPE 원인은 **플랫폼 타입(`T!`)**입니다. Nullability가 없는 자바 메서드의 `String`은 Kotlin에서 `String!`으로 추론되어 `null` 검사 없이 컴파일을 통과합니다.

**Kotlin 2.1+**부터는 JSpecify 어노테이션이 기본 **엄격 모드(Strict Mode)**로 동작해 별도 플래그 없이도 `@NullMarked` 자바 API 위반을 컴파일 에러로 차단합니다.

```kotlin
// build.gradle.kts (Java 21 + Kotlin 2.1+)
dependencies {
    implementation("org.jspecify:jspecify:1.0.0")
}
```

먼저 `package-info.java`에 `@NullMarked`를 선언해 패키지 기본값을 Non-Null로 고정합니다.

```java
// src/main/java/com/example/member/package-info.java
@NullMarked
package com.example.member;

import org.jspecify.annotations.NullMarked;
```

Java 인터페이스에서는 `null`이 허용되는 위치에만 `@Nullable`을 붙입니다.

```java
// src/main/java/com/example/member/MemberRepository.java
package com.example.member;

import java.util.List;
import org.jspecify.annotations.Nullable;

public interface MemberRepository {

    // @NullMarked 적용: (String) -> Member
    Member getById(String id);

    // 조회 실패 가능 지점만 명시: (String) -> Member?
    @Nullable Member findByEmail(String email);

    // 리스트는 Non-Null, 원소만 Nullable: (String) -> List<String?>
    List<@Nullable String> findNicknamesByTeam(String teamId);
}
```

Kotlin 2.1+ 호출부에서는 플랫폼 타입이 완전히 사라지고 정확한 타입이 강제됩니다.

```kotlin
// src/main/kotlin/com/example/member/MemberService.kt
package com.example.member

class MemberService(
    private val memberRepository: MemberRepository
) {
    fun resolveDisplayName(email: String): String {
        val member: Member? = memberRepository.findByEmail(email)
        return member?.name ?: "Guest"
    }

    fun collectValidNicknames(teamId: String): List<String> {
        // List<String?> 로 추론되므로 filterNotNull() 없이는 컴파일 불가
        val nicknames: List<String?> = memberRepository.findNicknamesByTeam(teamId)
        return nicknames.filterNotNull()
    }

    fun loadRequiredMember(id: String): Member {
        return memberRepository.getById(id)
    }
}
```

Kotlin 2.0.x 모듈에서는 `compilerOptions`에 `freeCompilerArgs.add("-Xjspecify-annotations=strict")`를 추가해야 CI에서 경고가 묻히지 않습니다. Kotlin 2.1+ 업그레이드 직후 레거시 자바 코드 때문에 빌드가 막히면 일시적으로 `-Xjspecify-annotations=warn`으로 정리한 뒤 기본 `strict`로 복귀합니다.

---

## 6. Error Prone과 NullAway로 구성하는 CI 빌드 타임 검증 게이트

어노테이션만으로는 런타임 `Objects.requireNonNull()`이 삽입되지 않습니다. 순수 Java 프로젝트나 Java 구현체 내부의 계약 위반을 막으려면 **Error Prone + Uber NullAway**를 CI 빌드 게이트로 연결해야 합니다.

Error Prone은 [JSR-269 어노테이션 프로세서](/posts/jsr-269-pluggable-annotation-processing/)와 달리 `javac` 컴파일러 플러그인으로 AST와 타입 심볼을 직접 분석합니다. NullAway는 메서드 제어 흐름과 필드 초기화 검사에 집중해 Checker Framework 대비 빌드 오버헤드를 10% 내외로 억제합니다.

```kotlin
// build.gradle.kts
import net.ltgt.gradle.errorprone.errorprone

plugins {
    java
    id("net.ltgt.errorprone") version "4.1.0"
}

dependencies {
    implementation("org.jspecify:jspecify:1.0.0")

    errorprone("com.google.errorprone:error_prone_core:2.36.0")
    errorprone("com.uber.nullaway:nullaway:0.12.3")
}

tasks.withType<JavaCompile>().configureEach {
    options.errorprone {
        error("NullAway")
        option("NullAway:AnnotatedPackages", "com.example.member")
        option("NullAway:JSpecifyMode", "true")
    }
}
```

`NullAway:JSpecifyMode=true`를 켜야 제네릭·배열·`@NullUnmarked`를 JSpecify 1.0 명세대로 검사합니다. 점진 도입 시 `NullAway:OnlyNullMarked=true`를 쓰면 `@NullMarked`가 붙은 패키지와 클래스만 자동 검사합니다.

`@Nullable` 값을 검사 없이 역참조하거나 Non-Null 파라미터에 넘기면 `./gradlew compileJava`가 실패합니다.

```text
> Task :compileJava FAILED
src/main/java/com/example/member/MemberNotifier.java:18: error: [NullAway] dereferenced expression member is @Nullable
        return member.getEmail().toLowerCase();
                     ^
src/main/java/com/example/member/MemberNotifier.java:24: error: [NullAway] passing @Nullable parameter 'nickname' where @NonNull is required
        sendGreeting(nickname);
                     ^
2 errors
```

테스트 소스는 Mockito `any()` 때문에 오탐이 잦으므로, 초기에는 `compileJava`에만 `error("NullAway")`를 강제하고 `compileTestJava`는 분리해 두는 편이 실용적입니다.

---

## 7. 레거시 코드베이스 점진적 마이그레이션과 실무 체크리스트

대규모 프로젝트에 한 번에 `@NullMarked`를 적용하면 에러가 쏟아집니다. 핵심·신규 패키지의 `package-info.java`부터 `@NullMarked`와 `NullAway:OnlyNullMarked=true`를 적용하고, 미정리 레거시 클래스에는 `@SuppressWarnings` 대신 **`@NullUnmarked`**를 붙여 NullAway와 Kotlin 모두에 미지정 상태를 알립니다.

운영에서 조심할 지점은 **리플렉션·역직렬화 경계**입니다. JPA 기본 생성자, Jackson 바인딩, `@Value` 주입은 생성자 검사를 우회합니다. DTO는 `record`·생성자 바인딩·`@NotNull`을 조합하고, JPA 지연 초기화 필드는 명시적 생성자나 `@NullUnmarked`로 관리합니다.

> 외부 입력 경계(Controller DTO, Kafka 메시지, 외부 API 응답)는 `@NullMarked`만으로 런타임 `null` 유입을 막지 못하므로 Bean Validation(`@NotNull`, `@NotBlank`)을 반드시 유지해야 합니다.
{: .prompt-warning }

도입 전후로 다음 5가지를 점검합니다.

- **JSR-305 전이 의존성 정리**: `./gradlew dependencies`로 `findbugs:jsr305`를 확인하고 `org.jspecify.annotations` 외 import를 금지합니다.
- **패키지 단위 점진 전환**: 신규·핵심 패키지부터 `@NullMarked`를 적용하고 미정리 구간은 `@NullUnmarked`로 격리합니다.
- **CI 빌드 게이트 고정**: Java는 Error Prone + NullAway(`JSpecifyMode=true`, `OnlyNullMarked=true`)를 에러로, Kotlin은 2.1+ Strict Mode를 확인합니다.
- **`TYPE_USE` 문법 리뷰**: `String @Nullable []`과 `@Nullable String[]`, `Outer.@Nullable Inner` 위치를 확인합니다.
- **외부 경계 런타임 검증**: Controller DTO와 외부 응답 모델에는 `@NotNull`과 기본값 처리를 유지합니다.

### 참고 자료

{% linkpreview "https://jspecify.dev/docs/user-guide/" %}

{% linkpreview "https://jspecify.dev/docs/spec/" %}

{% linkpreview "https://docs.spring.io/spring-framework/reference/core/null-safety.html" %}

{% linkpreview "https://kotlinlang.org/docs/java-interop.html#nullability-annotations" %}

{% linkpreview "https://github.com/uber/NullAway/wiki/JSpecify-Support" %}
