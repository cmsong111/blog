---
title: Fixture Monkey를 활용한 더미 데이터 생성
description: "정적 data.sql의 한계를 극복하기 위해 네이버 Fixture Monkey로 검증 어노테이션을 반영한 테스트 더미 데이터를 동적으로 생성하는 방법을 정리합니다."
date: 2025-03-24 12:00:00 +0000
tags: [java, testing, fixture-monkey, mock-data]
alt_url: /en/posts/fixture-monkey/
image:
  path: /assets/images/2025-03-24/fixture-monkey-banner.png
  alt: Fixture Monkey 프로젝트 배너
---

> 소규모 테스트에서는 `data.sql`로 충분했지만 테스트가 늘어날수록 정적 SQL 한 파일이 여러 테스트를 강하게 결합시키는 문제가 생겼습니다. 네이버의 Fixture Monkey와 Gradle `java-test-fixtures`를 조합해 Jakarta Validation 제약 조건에 맞는 Kotlin 회원가입 요청 데이터를 동적으로 생성하고 공유하는 방법을 정리합니다.

> 본 문서는 Fixture Monkey 1.1.11, Kotlin, Gradle Kotlin DSL, Jakarta Bean Validation 환경을 기준으로 작성되었습니다.
{: .prompt-info }

## 정적 픽스처(data.sql)의 한계와 Fixture Monkey 도입

스프링에서 테스트용 더미 데이터를 구성할 때, 보통 `data.sql` 파일을 많이 사용했습니다. 애플리케이션 기동 시 미리 정의된 레코드를 데이터베이스에 삽입해 주기 때문에 초반에는 설정 비용이 적다는 장점이 있습니다.

하지만 테스트 스위트가 커지면서 `data.sql` 방식의 한계가 뚜렷해졌습니다. 여러 테스트가 같은 레코드에 의존하게 되면서 한 시나리오를 위해 SQL 파일을 수정하면 무관한 기존 테스트가 깨지기 쉬워졌고, 테스트 코드만 읽어서는 어떤 컬럼 값이 DB에 들어 있는지 파악하기 어려워졌습니다. 고정된 샘플 몇 건만으로는 문자열 길이·정규식·특수문자 조합 같은 다양한 입력 케이스를 검증하기도 한계가 있었습니다.

이런 문제를 해결하려고 동적 테스트 데이터 생성 도구를 찾던 중 네이버에서 개발·유지보수하는 **Fixture Monkey**를 도입했습니다. Fixture Monkey는 Kotlin과 Java 객체의 `@NotNull`, `@NotBlank`, `@Size`, `@Pattern` 같은 Jakarta Bean Validation 어노테이션을 해석해 제약 조건을 만족하는 객체를 자동으로 생성합니다. 내부 값 생성에는 Jqwik 기반의 `Arbitrary`를 활용하므로 단순 난수 생성기보다 실제 검증 규칙에 가까운 데이터를 만들 수 있습니다.

| 방식 | 적합한 상황 | 한계와 주의점 |
| :--- | :--- | :--- |
| `data.sql` | DB 시나리오용 고정 기준 데이터가 필요할 때 | 공유 레코드 변경 시 무관한 테스트가 함께 깨짐 |
| 수동 빌더 / 팩토리 | 경계값이나 특정 입력 자체가 검증 대상일 때 | 필드가 늘어날수록 테스트 준비 코드가 길어짐 |
| Fixture Monkey | 단언과 무관한 나머지 필드를 유효한 값으로 채울 때 | 실패 재현을 위해 생성 값·시드 기록이 필요함 |

### 언제 무작위 픽스처를 쓰지 말아야 하는가

무작위 생성이 모든 테스트에 어울리는 것은 아닙니다. 중복 이메일 가입 차단 테스트라면 중복 대상 이메일 값은 테스트 코드에 명시적으로 고정하고, 이름이나 전화번호처럼 검증의 초점이 아닌 필드만 Fixture Monkey에 맡기는 편이 좋습니다. 검증 대상 값까지 무작위로 가려 버리면 실패 원인을 파악하기 어렵고, 경계값(0, 최댓값, 빈 문자열)이나 실패 케이스는 명시적 입력으로 고정해야 의도가 분명해집니다.

## Gradle java-test-fixtures 설정

테스트 코드에서 데이터 생성 책임과 검증 로직을 분리하기 위해 Gradle의 `java-test-fixtures` 플러그인을 함께 적용했습니다. 이 플러그인을 켜면 `src/testFixtures/kotlin` 소스 셋이 생겨 프로덕션 코드(`src/main`)에 테스트 도우미를 섞지 않고도 여러 테스트 클래스와 하위 모듈에서 픽스처를 재사용할 수 있습니다. 호출 측 테스트는 `RegisterRequest`만 받아 쓰면 되므로 Fixture Monkey 의존성을 픽스처 계층 안으로 숨길 수 있습니다.

`build.gradle.kts` 파일에 `java-test-fixtures` 플러그인을 적용하고, Fixture Monkey 관련 라이브러리를 `testFixturesImplementation`으로 선언합니다.

```kotlin
plugins {
    id("java-test-fixtures")
}

dependencies {
    val fixtureMonkeyVersion = "1.1.11"
    testFixturesImplementation("com.navercorp.fixturemonkey:fixture-monkey-starter-kotlin:$fixtureMonkeyVersion")
    testFixturesImplementation("com.navercorp.fixturemonkey:fixture-monkey-jakarta-validation:$fixtureMonkeyVersion")
}
```

`fixture-monkey-starter-kotlin`은 Kotlin 생성자·기본 인자 처리와 Jqwik 연동을 포함하고, `fixture-monkey-jakarta-validation`은 Bean Validation 어노테이션을 값 생성 제약으로 연결합니다. 두 아티팩트는 핵심 API 버전이 맞물려 있으므로 반드시 같은 버전 변수(`fixtureMonkeyVersion`)로 묶어 관리합니다.

## UsersFixture 생성기 구성과 내부 동작

이제 `src/testFixtures/kotlin` 디렉터리에 테스트 픽스처를 정의합니다. 예시로 `UsersFixture.kt`를 만들어 `RegisterRequest` 무작위 인스턴스를 반환하는 메서드를 두었습니다.

내부적으로 `FixtureMonkey.builder()`는 등록된 플러그인 체인을 통해 객체 생성 전략(`ObjectIntrospector`)과 제약 추출기(`BeanValidationIntrospector` 등)를 조합합니다. `KotlinPlugin()`은 Kotlin data class의 주 생성자와 nullable 타입을 해석하고, `SimpleValueJqwikPlugin()`은 Jqwik 기반 기본 값 생성기를 제공하며, `JakartaValidationPlugin()`은 필드에 붙은 `@NotBlank`, `@Size`, `@Pattern` 제약을 생성기에 반영합니다. 이렇게 구성한 인스턴스에서 `giveMe(size)`를 호출하면 리스트를, `giveMeOne()`을 호출하면 단일 객체를 바로 얻을 수 있습니다.

`src/testFixtures/kotlin/UsersFixture.kt`
```kotlin
import com.navercorp.fixturemonkey.FixtureMonkey
import com.navercorp.fixturemonkey.api.plugin.SimpleValueJqwikPlugin
import com.navercorp.fixturemonkey.jakarta.validation.plugin.JakartaValidationPlugin
import com.navercorp.fixturemonkey.kotlin.KotlinPlugin
import com.navercorp.fixturemonkey.kotlin.giveMe
import com.navercorp.fixturemonkey.kotlin.giveMeOne

object UsersFixture {
    private val fixtureMonkey: FixtureMonkey = FixtureMonkey.builder()
        .plugin(KotlinPlugin())
        .plugin(SimpleValueJqwikPlugin())
        .plugin(JakartaValidationPlugin())
        .build()

    fun getRandomRegisterRequest(size: Int): List<RegisterRequest> {
        return fixtureMonkey.giveMe(size)
    }

    fun getRandomRegisterRequest(): RegisterRequest {
        return fixtureMonkey.giveMeOne()
    }
}
```

이처럼 Fixture Monkey와 `testFixtures`를 결합하면 테스트의 Arrange 단계가 한 줄로 정리됩니다. 여러 테스트 클래스가 같은 픽스처를 공유할 때는 공통 도메인 기본값만 `UsersFixture`에 두고, 특정 시나리오에 필요한 필드 덮어쓰기는 각 테스트 호출 지점에 남겨 두는 편이 유지보수에 유리합니다.

## 검증 어노테이션 기반 회원가입 요청 생성

회원가입 요청 DTO인 `RegisterRequest`는 Kotlin의 `@field:` 유즈 사이트 타깃으로 백킹 필드에 Jakarta Validation 어노테이션을 부착했습니다. `@Schema`의 `example`은 OpenAPI 문서용 메타데이터이고, Fixture Monkey는 `@NotNull`, `@NotBlank`, `@Size`, `@Pattern` 같은 검증 어노테이션을 읽어 값을 생성합니다.

```kotlin
import io.swagger.v3.oas.annotations.media.Schema
import jakarta.validation.constraints.NotBlank
import jakarta.validation.constraints.NotNull
import jakarta.validation.constraints.Pattern
import jakarta.validation.constraints.Size

/** 회원가입 폼 */
@Schema(description = "회원가입 폼")
data class RegisterRequest(
    /** 이메일 */
    @field:Schema(description = "이메일", example = "test12345@test.com")
    @field:Size(max = 254, message = "이메일은 254자 이하로 입력해주세요")
    @field:Pattern(
        regexp = "^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\\.[a-zA-Z]{2,}$",
        message = "이메일 형식이 올바르지 않습니다",
    )
    val email: String,
    /** 전화번호 */
    @field:Pattern(
        regexp = "^01(?:0|1|[6-9])-(?:\\d{3}|\\d{4})-\\d{4}\$",
        message = "전화번호 형식이 올바르지 않습니다",
    )
    @field:Schema(description = "전화번호", example = "010-1234-5678")
    @field:NotNull(message = "전화번호를 입력해주세요")
    val phone: String,
    /** 이름 */
    @field:Schema(description = "이름", example = "홍길동")
    @field:NotBlank(message = "이름을 입력해주세요")
    @field:Pattern(
        regexp = "^[가-힣a-zA-Z]{2,10}\$",
        message = "이름은 한글 또는 영어로만 작성해주세요",
    )
    val name: String,
    /** 비밀번호 */
    @field:Schema(description = "비밀번호", example = "Password1234~!")
    @field:NotBlank(message = "비밀번호를 입력해주세요")
    @field:Pattern(
        regexp = "^(?=.*[a-z])(?=.*[A-Z])(?=.*\\d)(?=.*[^\\da-zA-Z]).{5,}\$",
        message = "비밀번호는 대소문자, 숫자, 특수문자를 포함한 5자 이상이어야 합니다",
    )
    val password: String,
)
```

| 어노테이션 | 설명 |
| :--- | :--- |
| `@NotBlank` | `null` 또는 공백 문자열(`""`, `" "`)을 허용하지 않음 (문자열 전용) |
| `@NotNull` | `null` 값을 허용하지 않음 |
| `@Size` | 문자열·컬렉션의 길이 또는 크기를 지정 범위로 제한 |
| `@Pattern` | 정규 표현식을 만족하는 문자열 형식 검증 |

생성된 샘플을 확인하기 위해 프로젝트 내부에 작성한 `prettyJson()` 확장 함수로 3건의 요청을 출력해 보았습니다. 해당 확장 함수가 없는 프로젝트라면 Jackson `ObjectMapper`의 `writerWithDefaultPrettyPrinter()`로 동일하게 확인할 수 있습니다.

```kotlin
println(
    UsersFixture.getRandomRegisterRequest(3).prettyJson(),
)
```

실행할 때마다 값은 달라지며, 실제로 아래처럼 이메일 길이·전화번호 형식·한글/영문 이름·특수문자 포함 비밀번호 조건을 만족하는 데이터가 생성됩니다.

```json
[ {
  "email" : "JD_PJfkJPEUPugIC%STbwvIA9emM@pBYfF4vxOVPJATLMUTZ7uJdxE628L9HPbAAtbbu.ZKKZxqtK",
  "phone" : "010-711-9539",
  "name" : "홳테뮊붇쑕뻗붡샥쬼",
  "password" : "e@?H{n L\\#rWlsT^PM23\"#RQUS/@iEK;\"kW@poS\\[$,yMsc52_<peT d2p`E5am(2}QgZTXTpj,'K(rX~O:C=ffBvE'HJ63sq<AFZ.FL Uw%k\"b&=5c@s,;WYjn5{B,Vijx]p8 q4T8K);[q%c,`}4BT'&qoo}_FY!W8/4Ej6i!+~!te`Ho;{364TJmK,-PqdIM-=:D@>F~&)26pW'S\\9\"5TG21/&;N8lM=ZS%`}R\\ @t1AaL^;kBVx_|A*ioW;-O[*2!Y|s=E'_$7M1|)5Yu8O}9A5,/8O:AQ`,|Z^bR^Tn`L=u+c"
}, {
  "email" : "ZJTxPio0khu6E+FGagD5wMmGitx.K1TTPQ.d2c_+KN+azf3gI049pZNuVI_E0UHR%5tJJBOv.@nEk7DUqAeUgHYMPIu1SyDrUKbtly2B3G3s5CN7QiFLU0b8rtbDIK699swITAt2sO.qSdjH4IxyRtdn4ZI2iwQ.QfpaZlctB",
  "phone" : "010-997-3963",
  "name" : "쩀쫔빙끦졇헡쑳쭹",
  "password" : "YcYA.n'FR`[>5per7|sNneO7!@K~u]9MgB&p0[ !q=H.F'i\"Y/Qa*]^ip28c'\\qsn^XZ34X(()PX&NEF!D` qQQxo>\\EA9&:3n*/gO!)# L1DAb{IxmH~.1{.+]5aQ>\\qH]>x&`}j3!(myqplYT7DK/Qm-A?dHqff`R`OZGg)F*7/H.srQ\"AXN0skCx_|7<~=LmT~a\"_V\\yyAzlMa'>PQg/EuwIU],p-^|t'D[#F'N\\A:.oF<`I8rIoNPzvKH.8ye`<7Y={<<K8KO>T \"fo}K:KPo1ScKB'"
}, {
  "email" : "R.0km.5@2oNfdzWLQdrMJBQ2Wn4TtFerKFfhzW2YrmuvgwKI.NfIokRDuBlbjkaESlQWEJJsllVlhrkUrGUjdhKcMNRPjoeuuhPuAUrImiNWlnZswiPSWYGvmzFIkxKcdUJFIas",
  "phone" : "010-024-9565",
  "name" : "G잭씵",
  "password" : "[7RyTr!anY8oj|@xkx`:z5EXP YpI)v}+Bm$2nn7l+.f44Ce#-r6|,IrQ]Jcrc.dO9xX8x6/Ait)lx:4k29*:/TNnf]w+s\"!E!c^<W1bE}87_JiZ>|7q0,bHDns hwv<\"A$+o}whNH()&LHAQmaAJUG!m/C92dhH.p5Vc2m=GSWC7yM==:m(-`4};&y8XK|m;iH{eVlnF:\"J%C='=X`~eMWB+@3 []r]Qv-:.sL~rj54HAcR[lM>MdZqmyE#y*zi57_G(/8ptMnX`$Bqp4\\$\\f\\3-yW6K#O#[-}.}ga%EY(n\\CJ:rb'"
} ]
```

출력된 비밀번호를 보면 길이가 매우 길고 특수문자가 다양하게 섞여 있습니다. 사람 손으로 직접 만든 `"Password1234~!"` 같은 고정 샘플로는 놓치기 쉬운 극단적 문자열 길이, 이스케이프 문자, 다양한 한글 음절 조합을 자연스럽게 테스트에 밀어 넣을 수 있다는 점이 큰 강점입니다.

## 실무 적용 시 주의사항과 한계

무작위 픽스처를 통합 테스트나 CI 파이프라인에 그대로 얹기 전에 몇 가지 함정을 짚고 넘어가야 합니다.

첫째, Fixture Monkey는 단일 필드의 어노테이션만 읽을 뿐 **필드 간 관계나 DB 유니크 제약**은 알지 못합니다. 예를 들어 `email`이 DB에서 `UNIQUE`여야 하거나 시작 시각이 종료 시각보다 앞서야 하는 규칙, 또는 비밀번호 최대 길이 컬럼 제한(`VARCHAR(255)`)과 정규식(`.{5,}`처럼 상한이 없는 패턴)이 어긋나는 문제는 생성기가 자동으로 맞춰 주지 않습니다. 실제로 위 출력의 `password`처럼 상한이 없는 `@Pattern`은 수백 자 길이의 문자열을 만들어 DB 컬럼 길이 초과 오류를 일으킬 수 있으므로 `@Size(max = ...)`를 함께 선언하거나 픽스처 빌더에서 명시적으로 길이를 제한해야 합니다.

> 주의: 무작위 픽스처가 테스트에서 간헐적 실패(Flaky Test)를 일으키면 실패 당시의 입력 객체나 랜덤 시드를 로그에 남기지 않았을 때 로컬에서 재현하기 어렵습니다. 또한 전방 탐색(`(?=...)`)이 여러 개 중첩된 복잡한 `@Pattern` 정규식은 문자열 생성 실패나 테스트 시간 지연으로 이어질 수 있으므로, 통합 테스트에 붙이기 전에 소량 배치로 실제 Jakarta `Validator` 통과 여부와 생성 속도를 먼저 검증해야 합니다.
{: .prompt-warning }

## 정리 및 참고 자료

Fixture Monkey와 Gradle `java-test-fixtures`를 함께 쓰면 `data.sql`에 묶여 있던 테스트 결합도를 낮추고, 검증 어노테이션을 반영한 다양한 입력을 간결하게 생성할 수 있습니다. 도입 전 아래 항목을 점검해 두면 안정적으로 운영할 수 있습니다.

- [ ] 통합 테스트에 적용하기 전에 생성된 샘플 배치가 실제 애플리케이션의 Jakarta `Validator`를 통과하는지 확인했는가?
- [ ] 경계값, 중복 식별자, 실패 케이스처럼 단언의 핵심이 되는 필드는 무작위 대신 명시적 값으로 고정했는가?
- [ ] 테스트 실패 시 생성된 입력이나 시드를 로그로 남겨 동일 케이스를 재현할 수 있게 구성했는가?
- [ ] 여러 테스트가 공통으로 의존하는 기준 데이터는 무작위 픽스처가 아닌 결정적(deterministic) 설정으로 분리했는가?

{% linkpreview "https://naver.github.io/fixture-monkey/" %}

{% linkpreview "https://docs.gradle.org/current/userguide/java_testing.html" %}
