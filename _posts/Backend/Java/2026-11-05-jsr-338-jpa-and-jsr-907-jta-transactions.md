---
title: "JSR-338 JPA와 JSR-907 JTA 트랜잭션 아키텍처와 Spring 연동 원리"
description: "Jakarta Persistence 3.1·3.2의 영속성 컨텍스트와 JTA 2PC 구조를 살피고, Spring 트랜잭션 매니저의 ThreadLocal 바인딩과 MSA 분산 대안을 정리합니다."
date: 2026-11-05 09:00:00 +0900
tags: [java, jsr, jakarta-ee, jpa, transaction]
alt_url: /en/posts/jsr-338-jpa-and-jsr-907-jta-transactions/
mermaid: true
---

> Spring Data JPA를 쓰면 영속성 관리와 트랜잭션 경계가 `@Transactional` 뒤에 숨어 보이지만, 실제로는 JSR-338(JPA), JSR-907(JTA), Spring 추상화가 각자 다른 책임을 맡습니다. 이 글은 두 표준의 내부 동작과 `ThreadLocal` 기반 Spring 연동 원리, `RESOURCE_LOCAL`·JTA 2PC·MSA 대안의 선택 기준을 정리합니다.

> **Spring Boot 3.x(Spring Framework 6.x), Jakarta Persistence 3.1(3.2 포함), Hibernate ORM 6.x, Jakarta Transactions 2.0** 기준입니다.
{: .prompt-info }

## 1. JSR-338과 JSR-907을 구분해야 하는 실무 배경

`spring-boot-starter-data-jpa`를 추가하면 엔티티 저장부터 롤백까지 별도 설정 없이 동작합니다. 이 편의성 때문에 실무에서는 JPA와 Hibernate, 그리고 `jakarta.transaction.Transactional`과 Spring `@Transactional`을 하나로 묶어 생각하기 쉽습니다. 하지만 이 경계를 놓치면 운영에서 원인을 찾기 어려운 장애를 겪게 됩니다.

가장 흔한 실수는 IDE 자동 완성으로 `jakarta.transaction.Transactional`을 잘못 임포트하는 경우입니다. 컴파일과 기본 트랜잭션 실행은 통과하지만, `readOnly = true`를 붙일 수 없거나 체크 예외 롤백 속성명(`rollbackOn` vs `rollbackFor`)이 달라 롤백이 누락됩니다. 또 영속성 컨텍스트의 플러시 시점과 DB 커밋 시점을 혼동하면, 수정한 데이터가 네이티브 쿼리에 보이지 않거나 예상치 못한 시점에 `UPDATE`가 실행되어 데드락이 발생합니다.

이를 피하려면 두 표준의 책임을 나눠 이해해야 합니다. **JSR-338(Jakarta Persistence / JPA)**은 객체-관계 매핑과 영속성 컨텍스트 수명주기를 정의하는 ORM 표준입니다. 반면 **JSR-907(Jakarta Transactions / JTA)**은 다중 리소스(DB, 메시지 브로커 등)에 걸친 트랜잭션 경계와 2단계 커밋 조율을 정의하는 표준입니다. Spring Framework는 두 표준 위에 `PlatformTransactionManager` 추상화를 얹어, 로컬 트랜잭션과 분산 트랜잭션을 같은 선언적 모델로 다루게 해 줍니다.

---

## 2. JSR-338 Jakarta Persistence의 영속성 컨텍스트와 플러시 메커니즘

JPA는 JSR-220(1.0)과 JSR-338(2.1·2.2)을 거쳐 **Jakarta Persistence 3.1·3.2**로 발전한 ORM 표준입니다. `jakarta.persistence`는 인터페이스·어노테이션 명세이며, 실제 SQL 생성과 JDBC 제어는 **Hibernate ORM**·**EclipseLink**가 수행합니다. Spring Data JPA는 그 위에서 `JpaRepository` 프록시로 반복 CRUD를 줄입니다.

```mermaid
flowchart TD
    App["애플리케이션 서비스"] --> SDJ["Spring Data JPA<br/>(JpaRepository 프록시)"]
    SDJ --> JPA["Jakarta Persistence API<br/>(JSR-338 / EntityManager)"]
    JPA -->|"기본 구현"| Hib["Hibernate ORM 6.x"]
    JPA -.->|"교체 가능"| EL["EclipseLink"]
    Hib --> JDBC["JDBC DataSource / 커넥션 풀"]
    EL --> JDBC
```

JPA 런타임은 **스레드 안전**해 전역 공유하는 `EntityManagerFactory`와, 트랜잭션 단위로 쓰고 **스레드 안전하지 않은** `EntityManager`(영속성 컨텍스트 보유)로 나뉩니다. 영속성 컨텍스트는 엔티티의 4상태(비영속·영속·준영속·삭제)를 관리하며 세 가지 동작을 제공합니다.

1. **1차 캐시와 동일성**: 같은 컨텍스트에서 동일 PK를 재조회하면 DB 질의 없이 같은 인스턴스(`a == b`)를 반환합니다.
2. **Dirty Checking**: 영속화 스냅샷과 플러시 상태를 비교해 바뀐 컬럼의 `UPDATE` SQL을 자동 생성합니다.
3. **쓰기 지연과 `FlushModeType`**: 변경 SQL은 플러시 때 일괄 전송됩니다. 기본 `AUTO`는 커밋·JPQL 직전에 플러시해 일관성을 지키고, `COMMIT`은 쿼리 전 플러시를 생략해 부하를 줄이지만 같은 트랜잭션의 JPQL에서 수정분이 누락될 수 있습니다.

**Jakarta Persistence 3.2**(EE 11)는 `PersistenceConfiguration`, `SchemaManager`, `runInTransaction`·`callInTransaction`, `record` 지원을 추가했습니다. 실무에서는 `jakarta.persistence.*` 표준을 우선하고 `@DynamicUpdate` 같은 Hibernate 확장은 프로파일링 근거가 있을 때만 적용합니다.

```java
// src/main/java/com/example/ledger/domain/Account.java
package com.example.ledger.domain;

import jakarta.persistence.Column;
import jakarta.persistence.Entity;
import jakarta.persistence.GeneratedValue;
import jakarta.persistence.GenerationType;
import jakarta.persistence.Id;
import jakarta.persistence.Table;
import jakarta.persistence.Version;
import org.hibernate.annotations.DynamicUpdate; // Hibernate 전용 확장

@Entity
@Table(name = "accounts")
@DynamicUpdate // 컬럼이 많은 테이블에서 변경 컬럼만 UPDATE할 때 제한적 적용
public class Account {

    @Id
    @GeneratedValue(strategy = GenerationType.IDENTITY)
    private Long id;

    @Column(nullable = false, unique = true, length = 32)
    private String accountNumber;

    @Column(nullable = false)
    private long balance;

    @Version // JPA 표준 낙관적 락 버전
    private long version;

    protected Account() {}

    public Account(String accountNumber, long balance) {
        this.accountNumber = accountNumber;
        this.balance = balance;
    }

    public void withdraw(long amount) {
        if (amount <= 0) {
            throw new IllegalArgumentException("출금 금액은 0보다 커야 합니다.");
        }
        if (this.balance < amount) {
            throw new IllegalStateException("잔액이 부족합니다.");
        }
        this.balance -= amount; // 플러시 시 Dirty Checking 대상
    }
}
```

참고로 `GenerationType.IDENTITY`는 DB가 `INSERT`를 실행해야 PK를 알 수 있으므로 쓰기 지연이 적용되지 않고 `persist()` 시점에 즉시 `INSERT`가 실행됩니다.

---

## 3. JSR-907 Jakarta Transactions와 XA 2단계 커밋 구조

단일 DB는 [JSR-221 JDBC DataSource와 트랜잭션 경계](/posts/jsr-221-jdbc-datasource-and-transaction-boundary/)에서 다룬 로컬 커넥션의 `commit()`·`rollback()`으로 충분합니다. 하지만 하나의 작업이 **두 DB(주문·정산)**나 **DB와 JMS 브로커**를 원자적으로 묶어야 하면 부분 커밋을 막기 위해 **JSR-907(Jakarta Transactions / JTA)**이 필요합니다.

JTA는 세 가지 핵심 인터페이스를 정의합니다.

- **`UserTransaction`**: 애플리케이션이 `begin()`, `commit()`, `rollback()`을 직접 호출하는 진입점입니다.
- **`TransactionManager`**: 컨테이너나 Spring이 스레드와 `Transaction`을 연결하고 `suspend()`·`resume()`을 제어합니다.
- **`XAResource`**: X/Open XA 프로토콜 어댑터로, `XADataSource`나 브로커가 `prepare`, `commit`, `rollback`, `recover`를 구현합니다.

커밋 시 JTA 조율자는 등록된 모든 `XAResource`에 **2단계 커밋(2PC)**을 실행합니다.

```mermaid
sequenceDiagram
    participant App as "애플리케이션"
    participant TM as "JTA TransactionManager"
    participant DB1 as "XA Resource A"
    participant DB2 as "XA Resource B"

    App->>TM: "commit() 호출"
    TM->>DB1: "Phase 1: prepare(xid)"
    TM->>DB2: "Phase 1: prepare(xid)"
    DB1-->>TM: "XA_OK (로그 기록 및 락 유지)"
    DB2-->>TM: "XA_OK (로그 기록 및 락 유지)"
    TM->>DB1: "Phase 2: commit(xid)"
    TM->>DB2: "Phase 2: commit(xid)"
    TM-->>App: "전체 커밋 완료"
```

1단계(**Prepare**)에서 각 리소스는 로그를 디스크에 쓰고 락을 쥔 채 `XA_OK`를 응답합니다. 모두 준비되면 조율자가 복구 로그에 결정을 기록한 뒤 2단계(**Commit**)를 지시하고, 실패 시 전체에 `rollback(xid)`을 보냅니다.

운영 위험은 **1단계와 2단계 사이의 장애**에 있습니다. DB1이 락을 쥔 직후 조율자가 죽으면 DB1은 **In-doubt 상태**에 빠져 조율자가 재기동 후 `XAResource.recover()`로 정리할 때까지 락이 풀리지 않습니다. 운영자가 수동 롤백했는데 조율자가 뒤늦게 커밋을 지시하면 `HeuristicMixedException`과 함께 정합성이 깨집니다. JTA 도입은 영속 복구 로그와 장애 복구 운영까지 포함합니다.

---

## 4. Spring PlatformTransactionManager와 ThreadLocal 바인딩 원리

Spring은 **`PlatformTransactionManager`**와 **`TransactionSynchronizationManager`**의 `ThreadLocal` 바인딩으로 `JpaTransactionManager`·`JtaTransactionManager`를 같은 선언적 모델로 감쌉니다.

`@Transactional` 호출 시 AOP 프록시가 `TransactionInterceptor` → `TransactionAspectSupport.invokeWithinTransaction()`을 거쳐 `PlatformTransactionManager.getTransaction()`을 실행합니다. 기본 **`JpaTransactionManager`**의 내부 순서는 다음과 같습니다.

1. `doBegin()`이 `EntityManagerFactory`에서 새 `EntityManager`를 생성합니다.
2. `EntityManagerHolder`를 `TransactionSynchronizationManager.bindResource()`로 현재 스레드 `ThreadLocal`에 바인딩합니다.
3. `em.getTransaction().begin()`으로 Hibernate가 `DataSource` 커넥션의 `autoCommit`을 `false`로 바꿉니다.
4. 같은 커넥션을 `ConnectionHolder`로 함께 바인딩해 `JdbcTemplate`·MyBatis도 동일 트랜잭션을 공유합니다.

싱글톤 빈의 `@PersistenceContext EntityManager`가 스레드 안전한 이유도 **`SharedEntityManagerCreator`** 프록시가 호출마다 `EntityManagerFactoryUtils.doGetTransactionalEntityManager()`로 현재 스레드의 `EntityManagerHolder`를 찾아 위임하기 때문입니다. 반면 **`JtaTransactionManager`**는 JNDI·Narayana의 `UserTransaction`·`TransactionManager`에 위임하며 `JTA` 모드 `EntityManager`가 글로벌 트랜잭션에 합류합니다.

---

## 5. jakarta.transaction.Transactional과 Spring @Transactional 비교

Spring은 표준 호환을 위해 `JtaTransactionAnnotationParser`로 `jakarta.transaction.Transactional`도 인식합니다. 하지만 제어 옵션의 범위가 다릅니다.

| 항목 | `jakarta.transaction.Transactional` | Spring `@Transactional` |
| :--- | :--- | :--- |
| **전파** | `TxType` 6종 (`NESTED` 미지원) | `Propagation` 7종 (**`NESTED`** 포함) |
| **격리** | 미지원 | **`isolation`** 지원 |
| **읽기 전용** | 미지원 | **`readOnly`** 지원 |
| **타임아웃** | 미지원 | **`timeout`** (초) |
| **롤백 규칙** | `rollbackOn` / `dontRollbackOn` | `rollbackFor` / `noRollbackFor` |
| **매니저** | 미지원 | **`transactionManager`** 빈 지정 |

실무 차이는 `readOnly`와 `NESTED`에서 큽니다. `readOnly = true`일 때 `JpaTransactionManager`는 Hibernate를 `FlushMode.MANUAL`로 바꿔 스냅샷 생성과 자동 플러시를 생략하고, `AbstractRoutingDataSource` 조합에서 읽기 레플리카 라우팅 신호로 쓰입니다(단, 라우팅 설정이 없으면 자동 분기되지 않습니다). `Propagation.NESTED`는 JDBC Savepoint 기반이지만 기본 `JpaDialect`가 미지원이라 `JpaTransactionManager`에서는 `NestedTransactionNotSupportedException`이 발생합니다.

```java
// src/main/java/com/example/ledger/service/AccountService.java
package com.example.ledger.service;

import com.example.ledger.domain.Account;
import com.example.ledger.repository.AccountRepository;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Transactional;

@Service
public class AccountService {

    private final AccountRepository accountRepository;

    public AccountService(AccountRepository accountRepository) {
        this.accountRepository = accountRepository;
    }

    // 1. Spring @Transactional: Dirty Checking 생략 및 Read Replica 라우팅 힌트
    @Transactional(readOnly = true)
    public Account findAccount(Long id) {
        return accountRepository.findById(id)
            .orElseThrow(() -> new IllegalArgumentException("계좌를 찾을 수 없습니다: " + id));
    }

    // 2. Spring @Transactional: 격리 수준, 타임아웃, 체크 예외 롤백, 매니저 지정
    @Transactional(
        transactionManager = "ledgerTransactionManager",
        isolation = Isolation.READ_COMMITTED,
        timeout = 5,
        rollbackFor = Exception.class
    )
    public void withdraw(Long id, long amount) {
        Account account = accountRepository.findById(id)
            .orElseThrow(() -> new IllegalArgumentException("계좌를 찾을 수 없습니다: " + id));
        account.withdraw(amount);
    }

    // 3. Jakarta 표준 @Transactional (프레임워크 비종속 공통 모듈 비교용)
    @jakarta.transaction.Transactional(
        value = jakarta.transaction.Transactional.TxType.REQUIRES_NEW,
        rollbackOn = Exception.class
    )
    public void recordAuditWithJakarta(Long accountId) {
        // Quarkus·WildFly·Spring 공용 모듈에서만 검토
    }
}
```

Spring Boot 프로젝트라면 **`org.springframework.transaction.annotation.Transactional`로 통일**하는 편이 안전합니다. `jakarta.transaction.Transactional`은 Quarkus·Jakarta EE·Spring에 함께 배포하는 공용 모듈에만 제한적으로 쓰고, 팀 저장소에서는 ArchUnit이나 Checkstyle로 혼용을 막아 두는 것이 좋습니다.

---

## 6. RESOURCE_LOCAL 대 JTA 2PC와 MSA 분산 트랜잭션 대안 비교

다중 저장소나 마이크로서비스 환경에서 트랜잭션 전략을 고를 때는 일관성, 락 점유 시간, 복구 비용을 함께 따져야 합니다.

| 비교 항목 | `RESOURCE_LOCAL` | `JTA` (XA 2PC) | Transactional Outbox | Saga 패턴 |
| :--- | :--- | :--- | :--- | :--- |
| **일관성 모델** | 강한 일관성 (단일 DB) | 강한 일관성 (다중 리소스) | 최종 일관성 (At-least-once) | 최종 일관성 (보상 기반) |
| **적용 대상** | 단일 RDBMS | XA 지원 RDBMS + JMS | RDBMS + Kafka/RabbitMQ/HTTP | 독립 다중 서비스 |
| **락 점유 시간** | 짧음 | **길음** (Prepare~Commit 대기) | 짧음 (로컬 커밋) | 짧음 (서비스별 로컬 커밋) |
| **장애 복구** | DB Undo/Redo | 조율자 로그 + `recover()` | 릴레이/CDC 재시도 + 멱등성 | 역순 보상 트랜잭션 |
| **주요 한계** | 단일 DB 외부 원자성 불가 | 비XA 불가, 처리량 저하, In-doubt | 전달 지연, 중복 처리 필수 | 보상 설계 복잡, 격리성 부재 |

**JTA(XA 2PC)를 피해야 하는 조건**은 명확합니다. 첫째, REST API·Kafka·Redis·DynamoDB처럼 XA 미지원 리소스가 포함된 흐름입니다(Kafka 트랜잭션은 X/Open `XAResource`가 아닙니다). 둘째, 높은 처리량이 필요한 MSA입니다. 가장 느린 참여자가 `prepare`를 마칠 때까지 모든 DB가 락을 쥐어 커넥션 풀이 포화됩니다. 셋째, Kubernetes 같은 스테이트리스 환경입니다. 파드 교체 시 복구 로그 유지가 어렵고, Spring Boot 3.x에서는 내장 JTA 스타터(`atomikos`, `bitronix`)도 제거되었습니다.

MSA에서 DB 저장과 이벤트 발행을 묶으려면 로컬 트랜잭션과 릴레이·CDC를 결합한 [Transactional Outbox 패턴](/posts/transactional-outbox-pattern/)을, 다중 서비스 연쇄 갱신에는 보상 기반 **Saga 패턴**을 선택합니다. JTA 2PC는 동일 데이터센터의 레거시 금융·ERP 모놀리스에서 XA RDBMS·JMS 간 즉시 일관성이 법적 요건일 때로 한정합니다.

---

## 7. 실무 운영 함정과 검증 체크리스트

내부 동작을 알아도 프로덕션에서는 프록시 경계와 커넥션 수명주기 때문에 다음 네 가지 함정이 자주 발생합니다.

> **운영에서 자주 발생하는 4가지 트랜잭션 함정**
> 1. **Self-Invocation**: 같은 클래스에서 `this.withdraw()`를 호출하면 AOP 프록시를 우회해 `@Transactional`과 `REQUIRES_NEW`가 무시됩니다. 별도 빈으로 분리하거나 `TransactionTemplate`을 씁니다.
> 2. **Checked Exception 미롤백**: 기본 롤백 대상은 `RuntimeException`과 `Error`입니다. `IOException` 등에서 롤백하려면 `rollbackFor = Exception.class`를 명시합니다.
> 3. **`REQUIRES_NEW` 풀 고갈**: 바깥 트랜잭션이 커넥션을 쥔 채 새 커넥션을 요청하면 스레드 하나가 커넥션 2개를 점유해 HikariCP 풀 데드락이 날 수 있습니다.
> 4. **OSIV(`spring.jpa.open-in-view`)**: 기본 `true`에서는 외부 API 호출 중에도 커넥션이 유지되므로 고트래픽 서비스에서는 `false`로 끄고 서비스 계층에서 연관 엔티티를 조회합니다.
{: .prompt-warning }

트랜잭션 경계는 테스트 메서드에 `@Transactional`을 붙이지 않고 `TransactionTemplate`으로 별도 트랜잭션에서 결과를 조회해야 프록시와 롤백을 정확히 검증할 수 있습니다.

```java
// src/test/java/com/example/ledger/service/AccountServiceTransactionTest.java
package com.example.ledger.service;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.example.ledger.domain.Account;
import com.example.ledger.repository.AccountRepository;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.transaction.support.TransactionTemplate;

@SpringBootTest
class AccountServiceTransactionTest {

    @Autowired
    private AccountService accountService;

    @Autowired
    private AccountRepository accountRepository;

    @Autowired
    private TransactionTemplate transactionTemplate;

    @Test
    void rollsBackBalanceChangeWhenWithdrawalExceedsBalance() {
        // 별도 트랜잭션으로 초기 계좌 커밋
        Long accountId = transactionTemplate.execute(status ->
            accountRepository.save(new Account("100-001", 10_000L)).getId()
        );

        // 프록시를 통과해 예외 발생 및 롤백 유도
        assertThatThrownBy(() -> accountService.withdraw(accountId, 50_000L))
            .isInstanceOf(IllegalStateException.class);

        // 새 트랜잭션에서 DB 잔액 유지 확인
        Long persistedBalance = transactionTemplate.execute(status ->
            accountRepository.findById(accountId).orElseThrow().getBalance()
        );
        assertThat(persistedBalance).isEqualTo(10_000L);
    }
}
```

신규 모듈 구성이나 기존 서비스 점검 시 아래 다섯 항목을 확인합니다.

- **어노테이션 통일**: Spring `@Transactional`로 통일하고 ArchUnit·Checkstyle로 혼용을 차단했는가?
- **읽기 전용과 OSIV**: 조회에 `readOnly = true`를 쓰고 외부 I/O 서비스에서 `open-in-view: false`를 검토했는가?
- **전파와 풀 용량**: `REQUIRES_NEW` 경로의 풀 용량이 충분하거나 `@TransactionalEventListener`로 분리했는가?
- **분산 정합성**: 다중 리소스 연동 시 JTA 2PC 대신 Outbox·Saga 전환 기준을 세웠는가?
- **경계 테스트**: 테스트 `@Transactional` 없이 별도 트랜잭션 조회로 커밋·롤백을 검증했는가?

### 참고 자료

{% linkpreview "https://jakarta.ee/specifications/persistence/3.2/" %}
{% linkpreview "https://jakarta.ee/specifications/transactions/2.0/" %}
{% linkpreview "https://docs.spring.io/spring-framework/reference/data-access/transaction.html" %}
