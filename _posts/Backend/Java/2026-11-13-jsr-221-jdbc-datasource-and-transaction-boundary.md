---
title: "JSR-221 JDBC 4.x DataSource 커넥션 풀과 트랜잭션 경계 원리"
description: "JSR-221(JDBC 4.x)의 ServiceLoader 드라이버 로딩, HikariCP 커넥션 풀, Savepoint, PreparedStatement 캐싱, LazyConnectionDataSourceProxy와 REQUIRES_NEW 데드락까지 정리합니다."
date: 2026-11-13 09:00:00 +0900
tags: [java, jsr, jdbc, database, transaction]
alt_url: /en/posts/jsr-221-jdbc-datasource-and-transaction-boundary/
mermaid: true
---

> JPA·MyBatis·JdbcClient의 최하단 표준인 **JSR-221(JDBC 4.x)**의 드라이버 SPI 로딩, `DataSource` 풀, `Savepoint`, `PreparedStatement` 캐싱, `LazyConnectionDataSourceProxy` 라우팅, `REQUIRES_NEW` 데드락을 정리합니다.

> 본 문서는 **Java 21 / JDBC 4.3 / HikariCP 6.x / Spring Framework 6.x** 기준으로 작성되었습니다.
{: .prompt-info }

## 1. JSR-221(JDBC 4.x) 표준 계층과 영속성 프레임워크의 경계

실무 백엔드에서는 JPA·MyBatis·`JdbcClient` 같은 고수준 도구를 주로 씁니다. 하지만 커넥션 풀 고갈, 대용량 조회 OOM, 읽기 전용 트랜잭션의 Primary 쏠림 같은 운영 장애는 대부분 최하단 **JDBC 계층**에서 발생합니다.

**JSR-221(JDBC 4.x)**은 애플리케이션이 특정 RDBMS 프로토콜에 종속되지 않도록 `java.sql`·`javax.sql` 표준 인터페이스를 정의한 브리지 명세입니다. PostgreSQL·MySQL·H2 같은 벤더 드라이버가 TCP 통신과 와이어 프로토콜을 구현하며, [JSR-338 JPA와 JSR-907 JTA 트랜잭션 구조](/posts/jsr-338-jpa-and-jsr-907-jta-transactions/)에서 보듯 ORM 플러시도 결국 `DataSource`의 `Connection`과 `PreparedStatement`를 통과합니다.

| 인터페이스 | 패키지 | 핵심 역할 |
| :--- | :--- | :--- |
| `Driver` | `java.sql` | JDBC URL을 해석해 벤더 프로토콜로 물리 `Connection` 생성 |
| `DataSource` | `javax.sql` | 커넥션 팩토리 표준 (HikariCP 풀·라우팅 프록시 구현 대상) |
| `Connection` | `java.sql` | DB 세션 표현, `autoCommit`·격리 수준·`commit`/`rollback` 제어 |
| `Savepoint` | `java.sql` | 단일 물리 트랜잭션 내부의 부분 롤백 지점 마커 |
| `PreparedStatement` | `java.sql` | `?` 파라미터 바인딩 기반 SQL 실행 및 실행 계획 재사용 |
| `ResultSet` | `java.sql` | 조회 결과 커서 순회 및 SQL-Java 타입 변환 |

```mermaid
flowchart TD
    APP["Application Service (@Transactional)"] --> ORM["JPA / MyBatis / JdbcClient"]
    ORM -->|"DataSourceUtils.getConnection()"| DS["DataSource (Proxy / HikariCP)"]
    DS -->|"논리 커넥션 대여·반납"| CONN["Connection & PreparedStatement"]
    CONN -->|"JDBC 4.x 표준 API"| DRV["Vendor Driver (PostgreSQL / MySQL)"]
    DRV -->|"TCP / Wire Protocol"| DB["RDBMS"]
```

---

## 2. DriverManager SPI 자동 로딩과 DataSource 커넥션 풀의 차이

JDBC 3.0 이전에는 `Class.forName("com.mysql.cj.jdbc.Driver")`로 드라이버를 강제 로드해야 `static` 블록이 `DriverManager.registerDriver()`를 호출했습니다. **JSR-221(JDBC 4.0)**부터는 `ServiceLoader` SPI가 최초 `getConnection()` 시 모든 JAR의 `META-INF/services/java.sql.Driver`를 스캔해 자동 등록합니다.

```text
# postgresql-42.7.x.jar 내부 경로
# META-INF/services/java.sql.Driver
org.postgresql.Driver
```

`No suitable driver found` 예외가 나면 ① 런타임 드라이버 JAR 누락, ② JDBC URL 접두사 오타(`acceptsURL()` 실패), ③ Fat JAR 빌드 시 `META-INF/services/java.sql.Driver` 덮어쓰기(`mergeServiceFiles()` 누락)를 점검합니다.

운영 서버에서 `DriverManager` 대신 **HikariCP(`DataSource`)**를 쓰는 이유는 연결 비용과 동시성 제어 때문입니다. `DriverManager`는 매 호출마다 TCP·TLS 핸드셰이크와 인증을 수행하지만, HikariCP는 `HikariProxyConnection`으로 물리 세션을 대여하고 `close()` 시 소켓을 유지한 채 `autoCommit`·`readOnly` 상태를 초기화해 `ConcurrentBag`에 반납합니다. 풀 크기 산정은 [HikariCP 커넥션 풀 사이즈 산정과 튜닝](/posts/hikaricp-connection-pool-sizing/)을 참고하면 됩니다.

| 비교 항목 | `java.sql.DriverManager` | `javax.sql.DataSource` (HikariCP) |
| :--- | :--- | :--- |
| 커넥션 생성 | 호출마다 물리 TCP·인증 수행 | 풀에서 미리 연 커넥션 즉시 대여·반납 |
| 동시 연결 상한 | 제한 없음 (트래픽 급증 시 DB 과부하) | `maximumPoolSize`로 활성 세션 상한 제어 |
| 상태 관리·DI | 정적 API, 수동 정리 | 반납 시 상태 리셋, `keepalive`, 프록시 조합 가능 |

단, 쿼리 몇 건만 실행하고 종료하는 단일 스레드 CLI 도구라면 `DriverManager`나 `SimpleDriverDataSource`가 풀 워밍업 없이 더 단순합니다.

---

## 3. autoCommit, commit, rollback과 Savepoint 물리 트랜잭션 경계

JDBC `Connection`의 기본값은 `autoCommit = true`여서 SQL 1건마다 즉시 커밋됩니다. 출금과 입금을 원자적으로 묶으려면 `conn.setAutoCommit(false)`로 물리 트랜잭션을 열고, 성공 시 `commit()`, 예외 시 `rollback()`을 호출한 뒤 `finally`에서 이전 `autoCommit` 상태를 복원합니다.

단일 물리 트랜잭션 안에서 **부분 롤백**이 필요할 때는 `java.sql.Savepoint`를 씁니다. `conn.setSavepoint("before_audit")` 이후 부가 작업이 실패하면 `conn.rollback(savepoint)`로 세이브포인트 이후 변경만 취소하고 핵심 이체는 그대로 커밋할 수 있습니다. Spring `DataSourceTransactionManager`의 `Propagation.NESTED`가 바로 이 `Savepoint`로 동작하며, 새 물리 커넥션을 열지 않아 풀 고갈 위험이 없습니다.

> `JpaTransactionManager`(Hibernate)는 기본적으로 `Propagation.NESTED`와 `Savepoint`를 지원하지 않습니다. DB 행을 되돌려도 영속성 컨텍스트(1차 캐시)의 엔티티 상태를 부분 롤백할 수 없기 때문입니다.
{: .prompt-warning }

HikariCP + H2로 전체 롤백과 `Savepoint` 부분 롤백을 함께 검증하는 최소 재현 코드입니다.

```kotlin
// build.gradle.kts
plugins {
    java
}

dependencies {
    implementation("com.zaxxer:HikariCP:6.2.1")
    runtimeOnly("com.h2database:h2:2.3.232")
    testImplementation("org.junit.jupiter:junit-jupiter:5.11.4")
}

tasks.test {
    useJUnitPlatform()
}
```

```java
// src/main/java/com/example/jdbc/AccountTransferService.java
package com.example.jdbc;

import javax.sql.DataSource;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Savepoint;

public class AccountTransferService {

    private final DataSource dataSource;

    public AccountTransferService(DataSource dataSource) {
        this.dataSource = dataSource;
    }

    public void transferWithOptionalAudit(
            long fromId, long toId, long amount, boolean failAudit
    ) throws SQLException {
        try (Connection conn = dataSource.getConnection()) {
            boolean previousAutoCommit = conn.getAutoCommit();
            conn.setAutoCommit(false);

            try {
                withdraw(conn, fromId, amount);
                deposit(conn, toId, amount);

                // 핵심 이체 완료 후 부가 로그 기록 지점에 Savepoint 설정
                Savepoint beforeAudit = conn.setSavepoint("before_audit");
                try {
                    recordAuditLog(conn, fromId, toId, amount, failAudit);
                    conn.releaseSavepoint(beforeAudit);
                } catch (RuntimeException auditError) {
                    // 부가 로그만 부분 롤백하고 이체 트랜잭션은 유지
                    conn.rollback(beforeAudit);
                }

                conn.commit();
            } catch (Exception e) {
                conn.rollback();
                throw e;
            } finally {
                conn.setAutoCommit(previousAutoCommit);
            }
        }
    }

    private void withdraw(Connection conn, long accountId, long amount) throws SQLException {
        String sql = "UPDATE accounts SET balance = balance - ? WHERE id = ? AND balance >= ?";
        try (PreparedStatement ps = conn.prepareStatement(sql)) {
            ps.setLong(1, amount);
            ps.setLong(2, accountId);
            ps.setLong(3, amount);
            if (ps.executeUpdate() != 1) {
                throw new IllegalStateException("잔액 부족 또는 계좌 없음: id=" + accountId);
            }
        }
    }

    private void deposit(Connection conn, long accountId, long amount) throws SQLException {
        String sql = "UPDATE accounts SET balance = balance + ? WHERE id = ?";
        try (PreparedStatement ps = conn.prepareStatement(sql)) {
            ps.setLong(1, amount);
            ps.setLong(2, accountId);
            if (ps.executeUpdate() != 1) {
                throw new IllegalStateException("입금 대상 계좌 없음: id=" + accountId);
            }
        }
    }

    private void recordAuditLog(
            Connection conn, long fromId, long toId, long amount, boolean failAudit
    ) throws SQLException {
        String sql = "INSERT INTO transfer_audits (from_id, to_id, amount) VALUES (?, ?, ?)";
        try (PreparedStatement ps = conn.prepareStatement(sql)) {
            ps.setLong(1, fromId);
            ps.setLong(2, toId);
            ps.setLong(3, amount);
            ps.executeUpdate();
        }
        if (failAudit) {
            throw new IllegalStateException("부가 감사 로그 후처리 실패");
        }
    }

    public long getBalance(long accountId) throws SQLException {
        String sql = "SELECT balance FROM accounts WHERE id = ?";
        try (Connection conn = dataSource.getConnection();
             PreparedStatement ps = conn.prepareStatement(sql)) {
            ps.setLong(1, accountId);
            try (ResultSet rs = ps.executeQuery()) {
                if (!rs.next()) {
                    throw new IllegalArgumentException("계좌 없음: id=" + accountId);
                }
                return rs.getLong("balance");
            }
        }
    }

    public long countAuditLogs() throws SQLException {
        String sql = "SELECT COUNT(*) FROM transfer_audits";
        try (Connection conn = dataSource.getConnection();
             PreparedStatement ps = conn.prepareStatement(sql);
             ResultSet rs = ps.executeQuery()) {
            rs.next();
            return rs.getLong(1);
        }
    }
}
```

```java
// src/test/java/com/example/jdbc/AccountTransferServiceTest.java
package com.example.jdbc;

import com.zaxxer.hikari.HikariConfig;
import com.zaxxer.hikari.HikariDataSource;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

import java.sql.Connection;
import java.sql.Statement;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;

class AccountTransferServiceTest {

    private HikariDataSource dataSource;
    private AccountTransferService service;

    @BeforeEach
    void setUp() throws Exception {
        HikariConfig config = new HikariConfig();
        config.setJdbcUrl("jdbc:h2:mem:jdbc_test;DB_CLOSE_DELAY=-1");
        config.setUsername("sa");
        config.setPassword("");
        config.setMaximumPoolSize(4);
        config.setLeakDetectionThreshold(3_000);

        dataSource = new HikariDataSource(config);
        service = new AccountTransferService(dataSource);

        try (Connection conn = dataSource.getConnection();
             Statement stmt = conn.createStatement()) {
            stmt.execute("DROP TABLE IF EXISTS transfer_audits");
            stmt.execute("DROP TABLE IF EXISTS accounts");
            stmt.execute("CREATE TABLE accounts (id BIGINT PRIMARY KEY, balance BIGINT NOT NULL)");
            stmt.execute("CREATE TABLE transfer_audits (from_id BIGINT, to_id BIGINT, amount BIGINT)");
            stmt.execute("INSERT INTO accounts VALUES (1, 10000), (2, 5000)");
        }
    }

    @AfterEach
    void tearDown() {
        dataSource.close();
    }

    @Test
    void 입금_계좌가_없으면_출금까지_전체_롤백된다() throws Exception {
        assertThrows(
                IllegalStateException.class,
                () -> service.transferWithOptionalAudit(1L, 999L, 3_000L, false)
        );
        assertEquals(10_000L, service.getBalance(1L));
    }

    @Test
    void 감사_로그가_실패해도_Savepoint로_부분_롤백되어_이체는_커밋된다() throws Exception {
        service.transferWithOptionalAudit(1L, 2L, 3_000L, true);
        assertEquals(7_000L, service.getBalance(1L));
        assertEquals(8_000L, service.getBalance(2L));
        assertEquals(0L, service.countAuditLogs());
    }
}
```

---

## 4. PreparedStatement 파라미터 바인딩과 서버측 실행 계획 캐싱

`PreparedStatement`는 SQL 구문과 값(`?`)을 분리해 전송하므로 리터럴 SQL 인젝션을 차단합니다. 단, **`?`는 데이터 값에만 쓸 수 있습니다.** 테이블명·컬럼명·`ORDER BY` 기준처럼 SQL 구조를 바꾸는 식별자는 화이트리스트(`Map`·`enum`)로 검증해야 합니다.

성능 면에서는 클라이언트 에뮬레이션과 **서버측 프리페어드 스테이트먼트 캐싱**을 구분해야 합니다. 서버측 캐싱은 DB 세션이 파싱·실행 계획을 재사용하고 파라미터만 바이너리 프로토콜로 받습니다.

| 드라이버 | 기본 동작 | 서버측 캐싱 조건 | 운영 주의사항 |
| :--- | :--- | :--- | :--- |
| **PostgreSQL (`pgjdbc`)** | `prepareThreshold=5` (5회 실행 후 서버 승격) | 기본 활성 | PgBouncer Transaction Pooling 환경에서는 세션 충돌 위험 → `prepareThreshold=0` 검토(1.21+ 미설정 시) |
| **MySQL (`Connector/J`)** | 클라이언트 에뮬레이션 (`useServerPrepStmts=false`) | `useServerPrepStmts=true`, `cachePrepStmts=true`, `prepStmtCacheSize=250`, `prepStmtCacheSqlLimit=2048` | 커넥션별 캐시가 DB 세션 메모리를 점유하므로 상한 설정 필수 |
| **동적 `IN` 절** | SQL 문자열별 별도 캐시 슬롯 점유 | `IN (?, ?)`와 `IN (?, ?, ?)`는 다른 SQL로 취급 | 가변 길이 `IN`이 많으면 캐시 적중률 저하 → `IN` 패딩 또는 PostgreSQL `ANY(?)` 배열 바인딩 사용 |

서버측 캐싱은 PgBouncer 풀러 구성과 동적 `IN` 절 패턴을 먼저 확인한 뒤 적용해야 메모리 낭비와 세션 충돌을 피할 수 있습니다.

---

## 5. Spring @Transactional과 DataSourceUtils의 ThreadLocal 커넥션 바인딩

서비스가 여러 리포지토리를 호출할 때 `Connection`을 매번 인자로 넘길 수 없습니다. Spring `@Transactional`은 `TransactionInterceptor`가 `DataSourceTransactionManager.doBegin()`으로 커넥션을 대여하고 `setAutoCommit(false)`를 적용한 뒤, `TransactionSynchronizationManager`의 **`ThreadLocal`**에 바인딩합니다.

```mermaid
sequenceDiagram
    participant Proxy as "@Transactional Proxy"
    participant TM as "DataSourceTransactionManager"
    participant Pool as "HikariDataSource"
    participant TSM as "TSM (ThreadLocal) & Repo"

    Proxy->>TM: "getTransaction() 호출"
    TM->>Pool: "getConnection() 및 setAutoCommit(false)"
    TM->>TSM: "bindResource(dataSource, ConnectionHolder)"
    Proxy->>TSM: "Repo A·B 실행 → DataSourceUtils.getConnection()"
    TSM-->>Proxy: "동일 Connection으로 SQL 실행"
    Proxy->>TM: "성공 시 commit() / 예외 시 rollback()"
    TM->>TSM: "unbindResource(dataSource)"
    TM->>Pool: "autoCommit 원복 후 close()로 풀 반납"
```

핵심은 **`DataSourceUtils.getConnection(dataSource)`**입니다. `JdbcTemplate`·`JdbcClient`·MyBatis·Hibernate는 이를 통해 현재 스레드의 동일 커넥션을 재사용합니다. 반면 `@Transactional` 안에서 `dataSource.getConnection()`을 직접 호출하면 `ThreadLocal`을 우회해 **별도 커넥션(`autoCommit=true`)**을 빌립니다.

```java
// 잘못된 예: @Transactional 컨텍스트를 우회해 별도 물리 커넥션을 대여함
@Transactional
public void processOrder(long orderId) throws SQLException {
    orderRepository.markPaid(orderId); // ThreadLocal 커넥션 #1 (미커밋)

    try (Connection rawConn = dataSource.getConnection();
         PreparedStatement ps = rawConn.prepareStatement(
                 "INSERT INTO order_events (order_id) VALUES (?)")) {
        ps.setLong(1, orderId);
        ps.executeUpdate(); // 커넥션 #2 (autoCommit=true)에서 즉시 커밋
    }

    throw new IllegalStateException("검증 실패"); // 커넥션 #1만 롤백, 이벤트는 커밋 유지
}
```

`DataSourceUtils.getConnection()`을 직접 불렀다면 `finally`에서 `DataSourceUtils.releaseConnection(conn, dataSource)`로 반납해야 조기 종료나 누수를 막습니다. 또한 `ThreadLocal`은 `@Async`·`CompletableFuture` 스레드로 전파되지 않으므로 비동기 후처리는 `@TransactionalEventListener(phase = TransactionPhase.AFTER_COMMIT)`으로 분리해야 안전합니다.

---

## 6. LazyConnectionDataSourceProxy로 읽기/쓰기 라우팅과 지연 점유 구현

기본 `DataSourceTransactionManager.doBegin()`은 `@Transactional` 진입 즉시 `getConnection()`을 호출합니다. 이 즉시 점유 방식은 두 가지 문제를 낳습니다. 첫째, Redis 캐시 히트나 검증 실패로 SQL을 실행하지 않고 반환해도 풀 슬롯을 점유합니다. 둘째, `AbstractRoutingDataSource`가 `readOnly` 동기화 플래그 반영 전에 `getConnection()`을 먼저 호출해 `@Transactional(readOnly = true)` 요청까지 Primary DB로 흘러갑니다.

**`LazyConnectionDataSourceProxy`**로 라우팅 `DataSource`를 감싸 `@Primary`로 등록하면 `doBegin()` 시점에 프록시 `Connection`만 반환해 `autoCommit`·`readOnly` 설정을 기록해 두고, 첫 `Statement`/`PreparedStatement` 생성 시점에 실제 커넥션을 대여합니다. 이때 이미 `isCurrentTransactionReadOnly()`가 `true`여서 Replica가 정확히 선택됩니다.

```java
// src/main/java/com/example/jdbc/DataSourceRoutingConfig.java
package com.example.jdbc;

import org.springframework.beans.factory.annotation.Qualifier;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.context.annotation.Primary;
import org.springframework.jdbc.datasource.LazyConnectionDataSourceProxy;
import org.springframework.jdbc.datasource.lookup.AbstractRoutingDataSource;
import org.springframework.transaction.support.TransactionSynchronizationManager;

import javax.sql.DataSource;
import java.util.Map;

@Configuration
public class DataSourceRoutingConfig {

    enum DbRole { PRIMARY, REPLICA }

    @Bean
    public DataSource routingDataSource(
            @Qualifier("primaryDataSource") DataSource primary,
            @Qualifier("replicaDataSource") DataSource replica
    ) {
        AbstractRoutingDataSource routing = new AbstractRoutingDataSource() {
            @Override
            protected Object determineCurrentLookupKey() {
                return TransactionSynchronizationManager.isCurrentTransactionReadOnly()
                        ? DbRole.REPLICA
                        : DbRole.PRIMARY;
            }
        };
        routing.setTargetDataSources(Map.of(
                DbRole.PRIMARY, primary,
                DbRole.REPLICA, replica
        ));
        routing.setDefaultTargetDataSource(primary);
        routing.afterPropertiesSet();
        return routing;
    }

    @Bean
    @Primary
    public DataSource dataSource(@Qualifier("routingDataSource") DataSource routingDataSource) {
        // 첫 SQL 실행 시점까지 물리 커넥션 대여와 라우팅 키 평가를 지연
        return new LazyConnectionDataSourceProxy(routingDataSource);
    }
}
```

반면 DB 장애 시 즉시 실패(Fail-Fast)해야 하거나, 단일 DB에서 매 트랜잭션마다 SQL을 실행하는 단순 CRUD 서비스라면 프록시 간접 호출을 굳이 추가하지 않아도 됩니다.

---

## 7. 커넥션 누수, REQUIRES_NEW 풀 데드락과 운영 점검 체크리스트

운영 환경에서 JDBC 계층 때문에 반복되는 대표 장애는 세 가지입니다.

**첫째, `REQUIRES_NEW` 풀 데드락입니다.** 외부 `@Transactional`이 커넥션 1개를 쥔 채 내부 `Propagation.REQUIRES_NEW`를 호출하면 기존 커넥션을 반납하지 않고 보류(suspend)한 채 두 번째 커넥션을 요청합니다. `maximumPoolSize=10` 풀에 동시 요청 10개가 들어와 모두 `REQUIRES_NEW`를 호출하면 남은 커넥션이 0개가 되어 전 스레드가 교착 상태에 빠지고, `connectionTimeout`(기본 30초) 후 일제히 `Connection is not available` 예외가 터집니다. 풀 크기를 `T * (C - 1) + 1` 이상으로 확보하거나, 고트래픽 경로의 중첩 `REQUIRES_NEW`를 순차 분리·Outbox·`Savepoint`로 전환해야 합니다.

**둘째, 커넥션 누수와 외부 I/O·OSIV 점유입니다.** `try-with-resources`나 `releaseConnection()` 누락은 `leak-detection-threshold: 5000`으로 대여 스택을 추적합니다. `@Transactional` 내부의 외부 HTTP·PG 호출은 외부 지연을 그대로 풀 고갈로 전이시킵니다.

> API 서버에서는 기본값 `spring.jpa.open-in-view: true`(OSIV)를 `false`로 끄고, 필요한 데이터를 서비스 트랜잭션 안에서 조회해 응답 렌더링 중 커넥션이 묶이지 않게 해야 합니다.
{: .prompt-warning }

**셋째, `fetchSize` 미설정 OOM입니다.** PostgreSQL(`pgjdbc`)은 `fetchSize=0`일 때 결과 전체를 힙에 올리므로 대용량 배치에서 `setAutoCommit(false)`와 양수 `setFetchSize(1000)`을 함께 지정해야 합니다. MySQL은 `setFetchSize(Integer.MIN_VALUE)` 스트리밍 또는 `useCursorFetch=true` + 양수 `fetchSize`가 필요합니다.

배포 전 아래 5가지를 점검합니다.

- **누수 탐지·메트릭**: `leak-detection-threshold` 설정과 HikariCP `active`·`idle`·`pending` 관측.
- **외부 I/O·OSIV 분리**: `@Transactional` 내 동기 HTTP 호출 제거 및 `open-in-view: false` 적용.
- **`REQUIRES_NEW` 감사**: 고트래픽 중첩 호출을 순차 분리·`AFTER_COMMIT` 이벤트·`Savepoint`로 대체.
- **라우팅 검증**: `LazyConnectionDataSourceProxy` `@Primary` 등록과 `readOnly = true` Replica 라우팅 테스트.
- **캐시·커서 옵션**: PgBouncer `prepareThreshold`, MySQL `useServerPrepStmts`/`cachePrepStmts`, 배치 `fetchSize` 확인.

### 참고 자료

{% linkpreview "https://jcp.org/en/jsr/detail?id=221" %}

{% linkpreview "https://github.com/brettwooldridge/HikariCP" %}

{% linkpreview "https://docs.spring.io/spring-framework/reference/data-access/transaction/declarative.html" %}
