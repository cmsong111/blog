---
title: "H2에서 PostgreSQL로 옮긴 결제 시스템의 동시성 검증"
description: "같은 결제 테스트를 H2와 PostgreSQL 17에서 실행하고, 서버 3대 동시 시작과 Flyway 도입, 기존 DB 이전, 혼합 부하, 결함 주입으로 H2 테스트를 어디까지 믿을 수 있는지 확인한 과정을 정리합니다."
date: 2026-07-22 12:00:00 +0900
tags: [spring-boot, kotlin, postgresql, testing, concurrency]
alt_url: /en/posts/billing-h2-to-postgresql-concurrency-verification/
mermaid: true
redirect_from:
  - /posts/ai-payment-system-qa-concurrency-failure-verification/
---

> H2에서 통과한 결제 테스트는 PostgreSQL에서도 통과했습니다. 하지만 빈 PostgreSQL에 서버 3대를 동시에 띄우자 2대가 시작하지 못했고, 해지와 갱신의 경합 테스트는 한쪽 순서만 확인하고 있었습니다. DB를 바꾸는 것과 테스트를 검증하는 것이 각각 무엇을 찾아냈는지 정리합니다.

> Java 21, Kotlin 2.3.21, Spring Boot 4.1.4, Flyway 12.4에서 H2 2.4.240과 PostgreSQL 17을 비교했습니다. 결제 응답은 모두 MockWebServer로 만든 가짜 서버가 보냈으며, 실제 토스페이먼츠 API로는 확인하지 않았습니다. 동시성 결과는 한 PC에서 관찰한 것입니다. 코드는 핵심만 발췌했고 import와 일부 주석은 생략했습니다.
{: .prompt-info }

## 1. H2 테스트가 답할 수 있는 질문과 없는 질문

H2는 메모리에서 바로 뜨므로 Docker 없이도 테스트를 돌릴 수 있습니다. `MODE=PostgreSQL`을 켜면 `ON CONFLICT DO NOTHING` 같은 문법도 받아 줍니다. 이 예제도 H2로 시작했습니다.

다만 이 모드는 H2가 PostgreSQL처럼 동작하게 만들지 않습니다. H2 문서도 DB 사이의 차이 중 일부만 구현했다고 설명합니다. 정렬할 때 `NULL`을 어디에 둘지도 별도 옵션(`DEFAULT_NULL_ORDERING`)입니다. 예제는 이 옵션을 켜지 않는 대신 순서가 중요한 쿼리에 `NULLS LAST`를 직접 적었습니다.

{% linkpreview "https://www.h2database.com/html/features.html" %}

실제로 두 DB에서 전체 테스트를 돌렸을 때 실패는 어느 쪽에도 없었습니다. 출력도 소요 시간, 경합의 순서 분포, 작업별 성공 횟수처럼 실행마다 바뀌는 값만 달랐습니다. H2 테스트가 쓸모없었던 것은 아닙니다. 6절에서 보듯 업무 규칙의 실수와 빠뜨린 잠금은 H2에서도 드러났습니다.

그런데도 놓친 것이 있었습니다. 확인할 질문을 나눠 보면 이유가 보입니다.

| 질문 | H2 | PostgreSQL | 둘 다로 부족한 이유 |
| :--- | :---: | :---: | :--- |
| 일할 계산, 만료순 차감 같은 규칙이 맞는가 | 가능 | 가능 | |
| 계정 잠금이 동시 요청을 막는가 | 이 예제에서는 가능 | 필요 | 잠금을 뺐을 때 실패하는지도 봐야 함 |
| 원장의 `TRUNCATE`를 막는가 | 불가능 | 필요 | |
| 서버 여러 대가 빈 DB에서 시작할 수 있는가 | 불가능 | 필요 | 통합 테스트가 아니라 프로세스를 여러 개 띄워야 함 |
| 테스트가 두 실행 순서를 모두 지나갔는가 | 알 수 없음 | 알 수 없음 | DB가 아니라 테스트의 문제 |

네 번째 질문은 특히 H2로 재현할 수 없습니다. `jdbc:h2:mem:` DB는 한 JVM 안에서만 접근할 수 있습니다. 서버마다 자기만의 빈 DB를 갖기 때문에 마이그레이션이 겹칠 일이 없습니다. 마지막 질문은 어떤 DB를 써도 저절로 풀리지 않습니다. 이 글은 표의 아래쪽 세 질문을 주로 다룹니다.

## 2. 같은 테스트를 두 DB에서 실행하기

PostgreSQL용 테스트를 따로 만들면 시간이 지나면서 두 묶음이 달라지기 쉽습니다. 그래서 테스트 클래스는 그대로 두고, 프로필만 바꾸는 Gradle 작업을 추가했습니다.

```kotlin
// build.gradle.kts
testRuntimeOnly("org.testcontainers:testcontainers-postgresql") // dependencies 블록 안

tasks.register<Test>("postgresTest") {
	description = "test 와 같은 테스트를 Docker 로 띄운 PostgreSQL 에서 실행한다."
	group = "verification"
	testClassesDirs = sourceSets.test.get().output.classesDirs
	classpath = sourceSets.test.get().runtimeClasspath
	systemProperty("spring.profiles.active", "postgres")
	systemProperty("expected.db", "PostgreSQL")
	// 컨테이너는 테스트 JVM 이 끝날 때 지우므로 정리용 컨테이너(Ryuk)를 따로 띄우지 않는다.
	environment("TESTCONTAINERS_RYUK_DISABLED", "true")
	outputs.upToDateWhen { false }
}
```

`./gradlew test`는 H2로, `./gradlew postgresTest`는 Docker가 띄운 PostgreSQL로 실행합니다. 접속 주소는 테스트 리소스의 `config` 폴더에서 덮어씁니다.

```properties
# src/test/resources/config/application.properties
test.db-name=billing
spring.datasource.url=jdbc:h2:mem:${test.db-name};MODE=PostgreSQL;DB_CLOSE_DELAY=-1
```

```properties
# src/test/resources/config/application-postgres.properties
spring.datasource.url=jdbc:tc:postgresql:17-alpine:///${test.db-name}
spring.datasource.username=test
spring.datasource.password=test
```

`jdbc:tc:`로 시작하는 주소를 쓰면 Testcontainers의 JDBC 드라이버가 컨테이너를 띄우고 연결합니다. 테스트 코드에 컨테이너 선언이 필요 없어 H2와 같은 클래스를 그대로 쓸 수 있습니다. 시계를 옮기는 테스트는 `test.db-name`을 바꿔 별도의 DB를 사용합니다. PostgreSQL만 쓰는 프로젝트라면 [`@ServiceConnection`](/posts/testcontainers-service-connection/)으로 컨테이너를 코드에 드러내는 편이 다루기 쉽습니다.

{% linkpreview "https://java.testcontainers.org/modules/databases/jdbc/" %}

> 정리용 컨테이너인 Ryuk를 끄면 테스트 JVM이 강제로 종료됐을 때 PostgreSQL 컨테이너가 남을 수 있습니다. 실행이 끝나면 환경을 통째로 지우는 CI가 아니라면 켜 두는 편이 안전합니다.
{: .prompt-warning }

프로필을 바꾸는 방식에는 함정이 하나 있습니다. 프로필이 전달되지 않으면 `postgresTest`가 조용히 H2로 돌고 전부 통과합니다. 그래서 어떤 DB에 연결됐는지도 테스트합니다. 기대값은 프로필이 아니라 Gradle 작업이 넘긴 `expected.db`에서 읽습니다. 프로필로 기대값을 정하면 프로필이 빠졌을 때 기대값까지 H2로 바뀌기 때문입니다.

```kotlin
// DatabaseTest.kt
private val product by lazy { dataSource.connection.use { it.metaData.databaseProductName } }

@Test
fun `기대한 데이터베이스에서 실행된다`() {
    assertEquals(System.getProperty("expected.db") ?: "H2", product)
}
```

프로젝트 복사본에서 `spring.profiles.active` 줄을 지우고 `postgresTest`를 실행하자 `expected: <PostgreSQL> but was: <H2>`로 실패했습니다.

## 3. DB마다 다르게 만든 원장 트리거

테이블 정의는 두 DB가 같은 SQL을 씁니다. SQL 파일 중에서는 원장의 수정을 막는 트리거만 다릅니다. PostgreSQL은 PL/pgSQL 함수를 호출하고, H2는 Java 인터페이스를 구현한 클래스를 호출합니다. 잠금 대기 시간(10초)을 정하는 `connection-init-sql`도 문법이 달라 프로필별로 두었습니다.

```properties
# application.properties
spring.flyway.locations=classpath:db/migration,classpath:db/vendor/{vendor}
```

Spring Boot가 `{vendor}`를 `h2`나 `postgresql`로 바꿉니다. 공통 파일은 `db/migration`에, 트리거는 `db/vendor`의 각 폴더에 같은 버전 번호로 둡니다. 어느 DB에서나 `V1`, `V1_1`, `V2` 순서로 적용됩니다. 이 글의 동시 시작과 기존 DB 이전 실험은 `V2`까지 있을 때 실행했고, 지금은 컬럼 두 개를 더하는 `V3`가 뒤에 붙었습니다.

```sql
-- db/vendor/h2/V1_1__ledger_triggers.sql (두 테이블 중 하나만 발췌)
CREATE TRIGGER IF NOT EXISTS trg_ledger_lines_immutable BEFORE UPDATE, DELETE ON ledger_lines
    FOR EACH ROW CALL 'com.namju.billing.ledger.ImmutableLedgerTrigger';
```

```sql
-- db/vendor/postgresql/V1_1__ledger_triggers.sql (두 테이블 중 하나만 발췌)
CREATE OR REPLACE FUNCTION reject_ledger_change() RETURNS trigger LANGUAGE plpgsql AS
'BEGIN RAISE EXCEPTION ''원장은 append-only 입니다. 정정은 역분개로 처리하세요.''; END;';

CREATE OR REPLACE TRIGGER trg_ledger_lines_immutable BEFORE UPDATE OR DELETE OR TRUNCATE ON ledger_lines
    FOR EACH STATEMENT EXECUTE FUNCTION reject_ledger_change();
```

이름과 오류 메시지는 같지만 보호 범위는 다릅니다. H2 쪽은 `UPDATE`와 `DELETE`를 행마다 막고, PostgreSQL 쪽은 `TRUNCATE`까지 문장 단위로 막습니다. H2 테스트가 통과했다고 PostgreSQL 함수가 맞다는 뜻은 아닙니다. H2에서는 그 SQL이 한 번도 실행되지 않습니다.

그래서 PostgreSQL에서만 실행되는 테스트를 하나 두었습니다. 두 원장 테이블에 `UPDATE`, `DELETE`, `TRUNCATE`를 각각 실행하고, 여섯 문장이 모두 `append-only` 메시지로 실패하는지 확인합니다. H2에서는 `assumeTrue`로 건너뜁니다. 통과가 아니라 건너뜀으로 표시되므로 확인하지 않았다는 사실이 결과에 남습니다. 트리거가 원장에서 맡는 역할은 [복식부기 원장과 만료순 차감](/posts/ai-credit-double-entry-ledger-fefo/)에서 설명했습니다.

H2 트리거에는 숨은 비용도 있습니다. `org.h2.api.Trigger`를 구현한 클래스가 운영 코드에 있어서 H2를 테스트 의존성으로 내릴 수 없습니다. 로컬 실행에도 H2를 쓰므로 받아들였지만, 그렇지 않다면 이 분기를 유지할 이유가 줄어듭니다.

## 4. 마이그레이션 검증

### 빈 DB에 서버 3대가 동시에 시작할 때

처음에는 Flyway 없이 `CREATE TABLE IF NOT EXISTS`로 채운 스크립트를 서버가 시작할 때마다 실행했습니다. 테이블이 이미 있으면 넘어가므로 여러 번 실행해도 안전해 보입니다. H2 테스트와 서버 1대로는 문제가 없었습니다.

서버 프로세스 3개를 빈 PostgreSQL에 동시에 붙이자 결과가 달랐습니다.

| 구성 | 반복 | 결과 |
| :--- | ---: | :--- |
| `CREATE ... IF NOT EXISTS` 스크립트 | 2회 | 매번 1대만 시작하고 2대는 실패 |
| Flyway | 3회 | 매번 3대 모두 시작 |

실패한 서버의 로그에는 다음 오류가 있었습니다.

```text
ERROR: duplicate key value violates unique constraint "pg_class_relname_nsp_index"
ERROR: duplicate key value violates unique constraint "pg_type_typname_nsp_index"
```

위반한 것은 예제의 제약이 아니라 PostgreSQL이 테이블과 타입의 이름을 관리하는 시스템 카탈로그의 인덱스입니다. 오류로 보아 두 세션이 모두 "아직 없다"고 판단한 뒤 같은 이름을 등록하려 한 것으로 해석했습니다. `IF NOT EXISTS`는 이미 있는 테이블을 건너뛸 뿐, 확인과 생성 사이의 경합까지 막지 못했습니다. 조회한 뒤 저장하는 애플리케이션 코드의 경합과 같은 모양입니다.

Flyway는 DB의 잠금으로 여러 노드의 마이그레이션을 조정합니다. 한 서버가 적용하는 동안 나머지는 기다리고, 차례가 오면 이력을 확인해 이미 적용된 버전은 넘어갑니다.

```mermaid
sequenceDiagram
    participant A as 서버 A
    participant DB as PostgreSQL
    participant B as 서버 B
    A->>DB: 마이그레이션 잠금
    B->>DB: 잠금 요청 (대기)
    A->>DB: V1 적용
    A->>DB: 잠금 해제
    DB-->>B: 잠금 획득
    B->>DB: 이력 확인
    Note over B: V1은 건너뜀
    Note over A,B: 다음 버전도 같은 방식
```

기본 설정의 Flyway는 버전마다 잠금을 얻고 이력을 다시 확인하므로, 서버들이 버전을 나눠 적용할 수도 있습니다.

기다리는 횟수에는 한도가 있습니다. 기본값은 [1초 간격 50회](https://documentation.red-gate.com/fd/flyway-lock-retry-count-setting-277579009.html)이므로, 마이그레이션 하나가 이보다 오래 걸리면 나머지 서버가 시작에 실패할 수 있습니다. 그때는 `spring.flyway.lock-retry-count`를 늘리거나 마이그레이션을 배포 전에 따로 실행합니다.

{% linkpreview "https://documentation.red-gate.com/fd/frequently-asked-questions-277579363.html" %}

이 결함은 테스트를 PostgreSQL로 바꾸기만 해서는 드러나지 않습니다. 통합 테스트는 보통 애플리케이션 컨텍스트를 하나씩 띄우기 때문입니다. 배포할 때처럼 프로세스를 여러 개 띄워 봐야 합니다. Flyway를 도입했다면 `schema.sql`은 함께 쓰지 않습니다. Spring Boot 문서도 둘을 섞는 것을 권장하지 않습니다.

{% linkpreview "https://docs.spring.io/spring-boot/4.1/how-to/data-initialization.html" %}

### 데이터가 있는 DB를 옮길 때

Flyway 없이 만든 DB에는 이력 테이블이 없습니다. 그대로 Flyway를 켜면 무엇이 적용됐는지 알 수 없으므로, 어느 버전까지 적용된 것으로 볼지 알려줘야 합니다.

```properties
# application.properties
spring.flyway.baseline-on-migrate=true
spring.flyway.baseline-version=1.1
```

비어 있지 않은 스키마에 이력 테이블이 없으면 1.1까지 끝난 것으로 표시하고 그 다음인 `V2`부터 적용합니다. 빈 DB라면 기준점을 만들지 않고 `V1`부터 적용합니다. 기존 DB의 구조가 1.1과 같다면, 설정 하나로 신규 DB와 기존 DB가 같은 최종 스키마에 도달합니다. Flyway는 기준점을 표시할 뿐 구조가 정말 같은지 비교하지 않습니다.

이전 버전 서버(Spring Boot 3.2)로 AI 요청 1건을 처리한 DB에 새 서버(4.1) 3대를 동시에 띄워 확인했습니다. 3대가 모두 시작했고 예약 1건, 원장 4줄, 잔액 99가 그대로였습니다. Flyway 이력은 `1.1 Baseline → 2 phase2`로 남았습니다.

`V2`는 구독의 요금제 이름을 요금제 버전 ID로 바꾸므로 행이 남아 있는지만 봐서는 부족합니다. 자동 테스트에서는 1.1 상태의 DB에 "PRO를 쓰면서 BASIC으로 변경을 예약한 구독"을 넣고 이력 테이블을 지운 뒤 마이그레이션합니다. 끝난 뒤 두 요금제가 올바른 버전을 가리키고 결제 주기와 회차가 맞는지 비교합니다. 이 테스트도 두 DB에서 실행합니다.

> `baseline-on-migrate`는 엉뚱한 DB를 마이그레이션하지 않게 막는 안전장치를 없앱니다. Flyway 문서도 설정 실수에 주의하라고 경고합니다. 기존 DB를 모두 옮긴 뒤에는 끄는 편이 안전합니다.
{: .prompt-warning }

{% linkpreview "https://documentation.red-gate.com/flyway/reference/configuration/flyway-namespace/flyway-baseline-on-migrate-setting" %}

확인하지 못한 범위도 있습니다. 데이터가 거의 없는 DB였으므로 큰 테이블에서 걸리는 시간은 알 수 없습니다. 또한 `V2`는 이전 버전이 읽던 컬럼을 삭제합니다. 이전 서버와 새 서버를 함께 띄우는 배포에는 쓸 수 없으며, 그러려면 [Expand-Contract 방식](/posts/flyway-expand-contract-zero-downtime-migration/)으로 나눠야 합니다.

## 5. 서로 다른 작업을 섞어 교착 찾기

기능마다 만든 동시성 테스트는 대개 한두 가지 작업만 부딪히게 합니다. 교착은 트랜잭션들이 여러 행을 서로 다른 순서로 잠글 때 생깁니다. 같은 작업끼리도 생길 수 있지만, 여러 기능이 섞이면 잠금 순서가 어긋난 곳을 놓치기 쉽습니다. PostgreSQL 문서가 권하는 예방책도 모든 코드가 일관된 순서로 잠그는 것입니다. 예제에서 정한 순서는 [ERD와 잠금 순서 설계](/posts/ai-billing-erd-state-transitions-lock-order/)에 정리했습니다.

{% linkpreview "https://www.postgresql.org/docs/17/explicit-locking.html" %}

그래서 한 사용자에게 작업 13개를 동시에 실행하는 테스트를 만들었습니다. AI 사용, 충전, 환불, 갱신 배치, 구독 변경과 해지, 자동 충전, 카드 변경, 만료 정리를 섞습니다. 한 번 끝날 때마다 시계를 1~7일 옮겨 다음 갱신과 만료가 일어나게 하고, 이것을 40번 반복합니다.

```kotlin
// MixedWorkloadTest.kt
repeat(40) {
    val results = race(*tasks.map { (_, task) -> { task(); Unit } }.toTypedArray())
    results.forEachIndexed { i, result ->
        val e = result.exceptionOrNull()
        if (e == null) done += tasks[i].first
        else assertTrue(
            e is UsageRejectedException || e is SubscriptionConflictException || e is SubscriptionNotFoundException ||
                e is RefundRejectedException || e is IllegalHoldStateException,
            "${tasks[i].first}: ${e.stackTraceToString()}",
        )
    }
    assertLedgerMatchesLots(user)
    advance(Duration.ofDays(Random.nextLong(1, 8)))
}
```

`race`는 모든 작업을 `CyclicBarrier`에 모았다가 한꺼번에 출발시키고, 결과를 최대 60초 기다립니다. 판정에서 중요한 것은 두 가지입니다.

- **허용할 예외를 정해 둡니다.** 한도 초과나 이미 해지된 구독처럼 업무 규칙에 따른 거절만 통과시킵니다. 작업이 교착이나 잠금 대기 시간 초과 오류를 던지면 목록에 없으므로 실패합니다. 예외를 모두 무시하면 교착이 나도 테스트는 통과합니다.
- **실제로 성공한 작업을 셉니다.** 모든 요청이 거절돼도 원장은 맞습니다. 작업마다 한 번 이상 성공했는지 확인해야 부하가 걸렸다고 말할 수 있습니다. 구독 환불은 크레딧을 쓰지 않은 순간에만 가능해 이 조건에서 뺐습니다.

PostgreSQL 17에서 실행한 출력입니다.

```text
성공한 작업: {buy=40, refund=12, renew=80, subscription=37, auto-topup=40, refund-subscription=1, sweep=40, settle=36, use=71, card=28}
```

교착 오류로 실패한 작업은 없었고, PostgreSQL이 센 교착 횟수도 0이었습니다. 회차마다 원장 잔액과 크레딧 묶음의 합계가 맞았고, 끝난 뒤 DB의 결제 건수와 가짜 서버의 승인 건수도 같았습니다. 결과를 모르는 상태로 남은 주문도 없었습니다. H2에서도 허용한 거절 외의 오류는 없었고, 원장과 결제 건수가 맞았습니다.

**교착이 없다는 증명은 아닙니다.** 한 PC에서 40번 반복하는 동안 만나지 못했다는 뜻입니다. 테스트에 사각지대도 있습니다. 갱신 배치의 청구와 예약 회수는 한 건의 실패가 나머지를 막지 않도록 예외를 로그로만 남깁니다. 그 안에서 난 교착은 위의 예외 검사까지 올라오지 않습니다. 그래서 PostgreSQL에서는 테스트 전후의 `pg_stat_database.deadlocks` 값도 비교합니다. 두 트랜잭션이 서로의 잠금을 기다리게 만들어 이 값이 1 늘어나는 것을 먼저 확인했습니다. H2에는 같은 통계가 없어 이 검사를 건너뜁니다. 잠금 대기 시간 초과는 이 통계에 잡히지 않으므로 로그를 따로 봐야 합니다.

결제사 응답이 유실되는 상황은 여기에 섞지 않았습니다. 작업 선택에 쓰는 난수의 시드도 고정하지 않아, 실패하더라도 같은 순서를 그대로 재현할 수 없습니다.

## 6. 결함을 넣어 테스트 검증하기

테스트가 통과하면 코드가 맞을 수도 있고, 테스트가 아무것도 확인하지 않았을 수도 있습니다. 둘을 구분하려고 프로젝트 복사본에 결함을 넣고 관련 테스트가 실패하는지 봤습니다. 주간 한도 검사를 빼거나, 갱신할 때 최신 요금제 가격을 쓰는 식입니다. 결함 12개를 세 묶음으로 나눠 넣고 결함마다 관련 테스트가 실패하는지 확인했으며, 모두 실패로 드러났습니다. 이 실험은 H2에서 했고, 다음에 설명할 계정 잠금만 PostgreSQL에서도 확인했습니다.

### 잠금을 빼도 잔액은 음수가 되지 않는다

가장 배운 것이 많은 결함은 계정 행의 `FOR UPDATE`를 지운 것입니다. 같은 결함인데 두 테스트가 다른 방식으로 실패했습니다. 결과는 두 DB에서 같았습니다.

| 테스트 | 잠금이 있을 때 | 잠금을 뺐을 때 |
| :--- | :--- | :--- |
| 잔액 1,800에서 100씩 20건 동시 차감 | 18건 성공, 2건 잔액 부족 | 8건만 성공하고 1,000이 남음 |
| 5시간 한도 100에 60씩 2건 동시 예약 | 1건 성공, 1건 거절 | **2건 모두 성공해 한도를 넘음** |

성공한 8건은 이 실행의 결과이며 실행마다 달라질 수 있습니다. 차감 쪽은 `CHECK (remaining_amount >= 0)`가 초과 차감을 막았습니다. 대신 잔액이 있는데도 요청이 제약 위반으로 실패했습니다. 반면 한도는 여러 예약 행의 합계라서 이런 제약으로 막을 수 없었고 실제로 넘었습니다. 자세한 원인은 [원장](/posts/ai-credit-double-entry-ledger-fefo/)과 [사용 한도](/posts/ai-usage-limits-five-hour-weekly-model/) 글에 있습니다. 사용 한도 글에는 격리 수준을 Repeatable Read로 올렸을 때 이 잠금만으로 부족한 이유도 정리했습니다.

여기서 볼 것은 단언문입니다. 차감 테스트의 단언은 다음과 같습니다.

```kotlin
// C06toC09LedgerTest.kt (동시 차감 테스트의 단언 일부)
assertEquals(18, success)
assertEquals(2, insufficient)
// ... 생략: 만료순으로 차감됐는지 비교
assertEquals(0, ledger.available(user))
assertLedgerMatchesLots(user)
```

동시성 테스트를 "잔액이 음수가 아니다"로만 끝냈다면 잠금을 지워도 통과했을 것입니다. 성공해야 할 요청이 정확히 몇 건인지까지 확인했기 때문에 결함이 드러났습니다. 나쁜 일이 없었는지와 함께, 되어야 할 일이 됐는지도 단언해야 합니다.

### 한쪽 순서만 확인하던 경합 테스트

결함 주입을 준비하면서 테스트 자체의 약점도 찾았습니다. 갱신일이 된 구독에 해지와 갱신 배치를 동시에 실행하는 테스트입니다. 15번 반복하고 모두 통과했지만, 결과를 세어 보니 **15번 모두 해지가 먼저 끝났습니다.** 갱신 결제가 먼저 시작된 경우는 한 번도 확인하지 않은 것입니다.

두 작업을 동시에 출발시켜도 할 일이 적은 쪽이 거의 항상 이길 수 있습니다. 해지 요청을 회차마다 2ms씩 더 늦춰 두 순서가 모두 나오게 했습니다.

```kotlin
// SubscriptionLifecycleTest.kt
repeat(15) { round ->
    // ... 생략: 구독을 만들고 시계를 한 달 뒤로 옮긴다
    // 두 순서가 모두 나오도록 해지 요청을 회차마다 조금씩 늦춘다.
    val (cancel, _) = race({ Thread.sleep(round * 2L); lifecycle.cancel(user).status.name }, { billing.runDueCharges().toString() })
    val charged = FakeTossServer.approvals.count { order -> order.startsWith("sub-${sub.id}-c2-") }
    val after = subscriptions.find(sub.id)
    outcomes += "${after.status}(charged=$charged)"
    // 해지가 먼저면 청구 0건, 결제가 먼저면 갱신된 회차까지 쓰고 끝나거나 해지 요청이 거절된다.
    if (after.status == SubscriptionStatus.CANCELED) assertEquals(0, charged)
    else {
        assertEquals(1, charged)
        assertEquals(2, after.currentCycle)
        assertEquals(cancel.isSuccess, after.cancelAtPeriodEnd)
    }
    assertLedgerMatchesLots(user)
}
```

수정한 뒤 H2에서는 해지가 먼저인 경우가 5번, 갱신이 먼저인 경우가 10번 나왔습니다. PostgreSQL에서는 11번과 4번이었습니다. 어느 순서에서도 해지된 구독이 청구되지 않았습니다. 이때 다른 테스트가 남긴 구독의 청구까지 세던 집계도 해당 구독만 세도록 고쳤습니다. 두 순서의 처리 규칙은 [정기 구독의 갱신과 해지](/posts/billing-key-subscription-renewal-retry-cancel/)에서 다뤘습니다.

남은 약점도 있습니다. 지연 시간은 실행 환경에 따라 다르게 작용하고, 현재 테스트는 순서 분포를 출력만 합니다. 빠른 CI 서버에서 다시 한쪽으로 쏠려도 통과합니다. 두 결과가 모두 한 번 이상 나왔는지 단언하거나, 한쪽이 잠금을 얻은 뒤 다른 쪽을 출발시키면 더 확실합니다.

예약량과 정산량이 같아 결함을 가리던 테스트도 고쳤습니다. 정산할 때 현재 단가를 쓰는 결함을 넣어도 정산은 예약량을 넘지 못하므로 결과가 그대로 60이었습니다. 예약을 100으로 늘리자, 결함 코드는 120으로 계산한 뒤 상한 100에서 잘렸지만 정상값 60과는 달라 결함이 보였습니다. 상한이 있는 코드는 정상 결과가 상한보다 작은 값으로 시험해야 합니다.

## 7. H2를 남길 때의 기준

이 프로젝트는 H2 테스트를 없애지 않았습니다. Docker 없이 바로 돌릴 수 있어 개발 중에 자주 확인하기 좋습니다. 대신 **H2의 통과를 배포 기준으로 삼지 않습니다.**

| 상황 | 선택 |
| :--- | :--- |
| 개발 중 업무 규칙을 빠르게 확인 | H2 |
| 잠금, 제약, 트리거, 마이그레이션을 바꿈 | PostgreSQL에서 같은 테스트 실행 |
| 배포하기 전 | PostgreSQL 전체 테스트와 여러 서버 동시 시작 |
| PostgreSQL 전용 기능이 늘어 DB별 파일이 많아짐 | H2를 빼고 PostgreSQL만 사용 |

처음부터 Docker를 쓸 수 있고 DB도 PostgreSQL로 정해졌다면 H2를 끼울 이유는 크지 않습니다. 두 DB를 지원하면 SQL이 겹치는 문법으로 제한되고 트리거도 두 번 만들어야 합니다.

실제 운영 부하를 여러 PC에서 만드는 시험과 대용량 이전은 하지 않았습니다. 이 결과를 운영 성능이나 다른 DB의 동작으로 넓혀 해석할 수는 없습니다.

H2에서 옮기기 전에 다음을 확인합니다.

- [ ] 프로필 설정이 빠져도 PostgreSQL에 연결됐는지 확인하는 테스트가 있는가
- [ ] 빈 DB와 데이터가 있는 DB에 서버 여러 대를 동시에 띄워 봤는가
- [ ] 동시성 테스트가 허용한 예외 외에는 모두 실패로 처리하고, 로그로만 남는 오류도 확인하는가
- [ ] 성공해야 할 요청의 건수까지 단언하는가
- [ ] 잠금을 지웠을 때 테스트가 실패하는가
- [ ] 경합 테스트에서 두 순서가 모두 나왔는가
