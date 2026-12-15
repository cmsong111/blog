---
title: "JSR-352 Jakarta Batch 표준 모델과 Spring Batch 5·6 아키텍처"
description: "JSR-352(Jakarta Batch)의 청크·Batchlet·파티셔닝 표준과 Spring Batch 5·6의 재시작, FaultTolerant 롤백 경계, Keyset 페이징, 메타데이터 운영 함정을 정리합니다."
date: 2026-11-15 09:00:00 +0900
tags: [java, jsr, jakarta-ee, spring, batch]
alt_url: /en/posts/jsr-352-jakarta-batch-and-spring-batch/
mermaid: true
---

> 대용량 정산·이관을 단순 반복문으로 돌리면 트랜잭션 잠금, 메모리 누적, 부분 재시작 문제가 한꺼번에 터집니다. JSR-352(Jakarta Batch) 표준 모델과 Spring Batch 5·6의 실행 구조, 롤백 경계, Keyset 페이징, 메타데이터 운영 함정을 정리합니다.

> 기준 환경: **Java 21, Jakarta Batch 2.1, Spring Batch 5.x 및 6.0(Spring Boot 3.x/4.x)** 공식 스펙·레퍼런스
{: .prompt-info }

## 1. 배치 프레임워크가 필요한 이유와 JSR-352 실행 모델

일 정산이나 대량 이관처럼 수십만 건 이상을 다루는 작업을 `@Scheduled`와 단일 `@Transactional` 루프로 구현하면 세 가지 한계에 부딪힙니다. 첫째, 전체 건수를 한 트랜잭션에 묶으면 DB 행 잠금과 Undo Log가 끝까지 유지되어 온라인 트래픽이 지연됩니다. 둘째, 조회 결과나 JPA 1차 캐시 엔티티가 메모리에 쌓여 `OutOfMemoryError`로 종료됩니다. 셋째, 80% 지점에서 실패했을 때 커밋된 위치가 기록되지 않아 재실행 시 중복 정산이나 수동 보정이 필요합니다.

Spring Batch는 이를 `Job`–`Step`–`Chunk` 구조와 체크포인트 모델로 풀었습니다. 이후 벤더 중립적인 자바 표준 필요성이 커지면서 Spring Batch의 핵심 개념을 흡수해 Java EE 7에 **JSR-352**를 도입했고, 현재 **Jakarta Batch 2.1**로 이어지고 있습니다.

JSR-352 스텝 모델은 **Chunk 지향 처리**와 **Batchlet 처리**로 나뉩니다. Chunk 모델은 레코드를 1건씩 읽어 가공한 뒤 지정 개수만큼 모아 일괄 쓰기와 커밋을 수행합니다. Batchlet은 반복이 필요 없는 단발성 작업용입니다.

```mermaid
flowchart TD
    Job["Job (배치 작업 단위)"] --> Batchlet["Step 1: Batchlet (단발성 작업)"]
    Job --> Chunk["Step 2: Chunk Step (반복 처리)"]
    Chunk --> Read["ItemReader (1건씩 읽기)"]
    Read --> Process["ItemProcessor (검증·가공·필터)"]
    Process -->|"Chunk 크기 누적"| Write["ItemWriter (일괄 쓰기)"]
    Write --> Commit["트랜잭션 커밋 + Checkpoint 저장"]
```

설정이 간단하다는 이유로 `Batchlet`(Spring Batch의 `Tasklet`) 안에 대용량 루프를 직접 넣으면 청크 단위 트랜잭션 분할, 스킵·재시도 격리, 체크포인트 재시작을 모두 잃게 됩니다. 임시 테이블 정리나 단일 프로시저 호출 같은 전·후처리만 `Batchlet`/`Tasklet`에 두고, 대량 레코드 처리는 반드시 Chunk 모델로 분리해야 합니다.

## 2. JSR-352 표준 구성요소: JSL, CheckpointAlgorithm, 파티셔닝

Jakarta Batch 2.1의 실행 진입점은 **`JobOperator`**입니다. `BatchRuntime.getJobOperator()`로 런타임(WildFly JBeret, Open Liberty 등)을 얻어 `start()`, `restart()`, `stop()`, `abandon()`을 호출합니다. 이력과 체크포인트는 런타임 내장 **`JobRepository`**에 저장되며, 물리 테이블 대신 `JobOperator` 조회 API로 상태를 노출합니다.

잡과 스텝은 `META-INF/batch-jobs/*.xml`의 **JSL(Job Specification Language)**로 선언하고, 각 아티팩트는 CDI(`@Named`, `@Dependent`)와 `@Inject @BatchProperty`로 연결합니다. 기본 커밋 기준은 `item-count`·`time-limit`이지만, 가맹점 그룹이나 메모리 크기 같은 도메인 조건이 필요하면 **`CheckpointAlgorithm`**의 `isReadyToCheckpoint()`와 `checkpointTimeout()`으로 커밋 경계를 직접 제어합니다.

병렬 처리가 필요할 때는 JSR-352 표준 파티셔닝 4종을 조합합니다.

- **`PartitionMapper`**: 실행 시점에 범위·스레드 수를 계산해 `PartitionPlan`을 생성합니다.
- **`PartitionCollector`**: 각 파티션이 청크 커밋마다 중간 상태를 마스터로 보냅니다.
- **`PartitionAnalyzer`**: 마스터에서 Collector 데이터와 `ExitStatus`를 집계해 최종 상태를 정합니다.
- **`PartitionReducer`**: 파티션 전체의 사전 준비(`beginPartitionedStep`)와 실패 보상(`rollbackPartitionedStep`)을 조율합니다.

```java
// src/main/java/com/example/batch/jakarta/OrderItemProcessor.java
package com.example.batch.jakarta;

import jakarta.batch.api.chunk.ItemProcessor;
import jakarta.enterprise.context.Dependent;
import jakarta.inject.Named;

@Dependent
@Named("orderItemProcessor")
public class OrderItemProcessor implements ItemProcessor {

    @Override
    public Object processItem(Object item) {
        OrderRecord record = (OrderRecord) item;
        if (record.amount() <= 0) {
            return null; // null 반환 시 필터링되어 ItemWriter 전달 제외
        }
        return new Settlement(record.orderId(), record.merchantId(), record.amount());
    }
}
```

```java
// src/main/java/com/example/batch/jakarta/MemoryAwareCheckpointAlgorithm.java
package com.example.batch.jakarta;

import jakarta.batch.api.chunk.AbstractCheckpointAlgorithm;
import jakarta.enterprise.context.Dependent;
import jakarta.inject.Named;

@Dependent
@Named("memoryAwareCheckpoint")
public class MemoryAwareCheckpointAlgorithm extends AbstractCheckpointAlgorithm {

    private int processedCount = 0;

    @Override
    public int checkpointTimeout() {
        return 60; // 초 단위 트랜잭션 타임아웃
    }

    @Override
    public boolean isReadyToCheckpoint() {
        processedCount++;
        if (processedCount >= 500) {
            processedCount = 0;
            return true;
        }
        return false;
    }
}
```

```xml
<!-- src/main/resources/META-INF/batch-jobs/settlement-job.xml -->
<job id="settlementJob" xmlns="https://jakarta.ee/xml/ns/jakartaee" version="2.0">
    <step id="settlementStep">
        <chunk checkpoint-policy="custom">
            <reader ref="orderKeysetReader">
                <properties>
                    <property name="minId" value="#{partitionPlan['minId']}"/>
                    <property name="maxId" value="#{partitionPlan['maxId']}"/>
                </properties>
            </reader>
            <processor ref="orderItemProcessor"/>
            <writer ref="settlementJdbcWriter"/>
            <checkpoint-algorithm ref="memoryAwareCheckpoint"/>
        </chunk>
        <partition>
            <mapper ref="orderRangePartitionMapper"/>
            <collector ref="settlementPartitionCollector"/>
            <analyzer ref="settlementPartitionAnalyzer"/>
        </partition>
    </step>
</job>
```

JSR-352는 `Object` 기반이라 형변환이 필요하고 JSL 오타가 런타임에 드러나지만, Jakarta EE 서버에서는 별도 의존성 없이 JTA·CDI·스레드 풀과 통합됩니다.

## 3. Spring Batch 5·6 아키텍처 전환과 Java Config DSL

**Spring Batch 5.0부터 JSR-352 지원이 제거**되고 제네릭 **Java Config DSL(`JobBuilder`, `StepBuilder`)**로 단일화되었습니다. `JobRepository`와 `PlatformTransactionManager`를 명시 주입하며, Spring Boot 3.x+에서는 `@EnableBatchProcessing`을 붙이면 `BatchAutoConfiguration`이 꺼지므로 커스터마이징이 없다면 생략합니다.

**Spring Batch 6.0(Spring Framework 7 / Boot 4)** 핵심 변화는 네 가지입니다.

- **`ChunkOrientedStep` 정식화**: `TaskletStep` 래핑을 벗어나 `ChunkOrientedStepBuilder`가 기본이 되었습니다.
- **`JobOperator` 단일화**: `JobLauncher`가 `@Deprecated` 되고 `JobOperator`·`CommandLineJobOperator`로 통합되었습니다.
- **`ResourcelessJobRepository` 주의**: 수동 `DefaultBatchConfiguration` 기본값이 인메모리이므로 JDBC 테이블은 `@EnableJdbcJobRepository`를 함께 선언해야 합니다.
- **네이티브 Retry와 `@JobParameter`**: Spring Framework 7 코어 Retry, `@JobParameter` 바인딩, Jackson 3.x를 채택했습니다.

| 구분 | JSR-352 (2.1) | Spring Batch 5.x | Spring Batch 6.x |
| :--- | :--- | :--- | :--- |
| 잡 정의 | XML JSL | `JobBuilder` / `StepBuilder` | `ChunkOrientedStepBuilder` |
| 타입 안전성 | `Object` | 제네릭 | 제네릭 + `@JobParameter` |
| 단발성 작업 | `Batchlet` | `Tasklet` | `Tasklet` |
| 실행 진입점 | `JobOperator` | `JobLauncher` | `JobOperator` (`JobLauncher` 비권장) |
| 재시도 | 런타임 자체 | Spring Retry | Spring 7 네이티브 Retry |
| 기본 저장소 | 런타임 내장 | JDBC 기본 | 수동 시 `ResourcelessJobRepository` |

```kotlin
// build.gradle.kts (Spring Boot 3.x / Spring Batch 5.x)
dependencies {
    implementation("org.springframework.boot:spring-boot-starter-batch")
    implementation("org.springframework.boot:spring-boot-starter-jdbc")
    runtimeOnly("org.postgresql:postgresql")
    testImplementation("org.springframework.batch:spring-batch-test")
}
```

```java
// src/main/java/com/example/batch/spring/SettlementJobConfig.java
package com.example.batch.spring;

import org.springframework.batch.core.Job;
import org.springframework.batch.core.Step;
import org.springframework.batch.core.job.builder.JobBuilder;
import org.springframework.batch.core.repository.JobRepository;
import org.springframework.batch.core.step.builder.StepBuilder;
import org.springframework.batch.core.step.tasklet.Tasklet;
import org.springframework.batch.item.ItemProcessor;
import org.springframework.batch.item.ItemReader;
import org.springframework.batch.item.ItemWriter;
import org.springframework.batch.repeat.RepeatStatus;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.transaction.PlatformTransactionManager;

@Configuration
public class SettlementJobConfig {

    @Bean
    public Job settlementJob(
            JobRepository jobRepository,
            Step prepareStagingStep,
            Step settlementChunkStep
    ) {
        return new JobBuilder("settlementJob", jobRepository)
                .start(prepareStagingStep)
                .next(settlementChunkStep)
                .build();
    }

    @Bean
    public Step prepareStagingStep(
            JobRepository jobRepository,
            PlatformTransactionManager transactionManager,
            StagingCleaner stagingCleaner
    ) {
        Tasklet cleanTasklet = (contribution, chunkContext) -> {
            stagingCleaner.truncateExpiredRows();
            return RepeatStatus.FINISHED;
        };
        return new StepBuilder("prepareStagingStep", jobRepository)
                .tasklet(cleanTasklet, transactionManager)
                .build();
    }

    @Bean
    public Step settlementChunkStep(
            JobRepository jobRepository,
            PlatformTransactionManager transactionManager,
            ItemReader<OrderRow> orderKeysetReader,
            ItemProcessor<OrderRow, SettlementRow> settlementProcessor,
            ItemWriter<SettlementRow> settlementJdbcWriter
    ) {
        return new StepBuilder("settlementChunkStep", jobRepository)
                .<OrderRow, SettlementRow>chunk(500, transactionManager)
                .reader(orderKeysetReader)
                .processor(settlementProcessor)
                .writer(settlementJdbcWriter)
                .build();
    }
}
```

## 4. 체크포인트, ExecutionContext 기반 재시작과 멱등성

JSR-352의 `ItemReader.checkpointInfo()`/`open(Serializable)`은 Spring Batch의 `ItemStream.open(ExecutionContext)`/`update(ExecutionContext)`에 대응합니다. 청크 루프가 `ItemWriter.write()`를 마치고 커밋하기 직전, 마지막 오프셋을 `BATCH_STEP_EXECUTION_CONTEXT`에 기록합니다. 비즈니스 테이블과 메타데이터 테이블이 같은 RDBMS 트랜잭션을 공유하면 **데이터 쓰기와 체크포인트가 원자적으로 커밋**됩니다.

```mermaid
flowchart TD
    Start["동일 JobParameters로 실행"] --> Open["ItemStream.open() 직전 Context 로드"]
    Open --> Chunk["Chunk 읽기·가공·쓰기"]
    Chunk --> Update["ExecutionContext 오프셋 갱신"]
    Update --> Commit["비즈니스 DB + 메타데이터 동시 커밋"]
    Commit -->|"커밋 전 장애 발생"| Fail["트랜잭션 롤백 + FAILED 기록"]
    Fail -->|"동일 파라미터 재실행"| Open
```

단, 이 원자성은 **단일 DB 트랜잭션 안**에서만 성립합니다. `ItemWriter`에서 외부 API나 Kafka를 호출한 직후 DB 커밋 전에 죽으면 체크포인트가 롤백되어 재시작 시 **최소 1회(At-least-once) 재실행**이 발생합니다.

따라서 Writer는 반드시 **멱등성(Idempotency)**을 갖춰야 합니다. RDBMS는 자연키 유니크 인덱스와 `ON CONFLICT DO UPDATE` / `ON DUPLICATE KEY UPDATE`를 쓰며, 외부 호출은 `Idempotency-Key`나 로컬 Outbox 테이블로 분리합니다([배치 체크포인트와 재개(Resume) 패턴 설계](/posts/batch-checkpoint-resume-pattern/)).

## 5. FaultTolerant Skip·Retry 경계와 청크 롤백 동작

`faultTolerant()`가 없으면 50만 건 중 단 1건의 오류만으로 스텝 전체가 `FAILED` 됩니다. 예외는 성격에 따라 네 경로로 나눕니다.

- **필터링**: `ItemProcessor`가 `null`을 반환하면 `filterCount`만 오르고 `skipLimit`·롤백은 없습니다.
- **재시도(`retry`)**: 데드락(`DeadlockLoserDataAccessException`), 일시적 네트워크 끊김, HTTP 503에 `retryLimit`을 둡니다.
- **스킵(`skip`)**: 파싱 실패 같은 영구 데이터 결함에 엄격한 `skipLimit`과 `SkipListener` 데드레터 기록을 둡니다.
- **즉시 중단**: 인증 만료나 스키마 불일치는 스킵·재시도에서 제외해 즉시 알람을 받습니다.

발생 위치에 따라 롤백 비용이 크게 갈립니다. `ItemReader` 스킵은 롤백 없이 넘어가며, `ItemProcessor` 예외는 Spring Batch 5에서는 청크를 롤백 후 캐시된 아이템을 1건씩 재가공하지만 Spring Batch 6 `ChunkOrientedStep`은 무상태 Retry로 불필요한 롤백을 줄였습니다. 반면 **`ItemWriter` 스킵 예외**는 500건 중 원인 레코드를 알 수 없어 **청크 전체를 롤백한 뒤 청크 크기를 1로 줄이는 스캔 모드(Scan Mode)**로 최대 500회 개별 트랜잭션을 재실행합니다. 유효성 검증은 반드시 `ItemProcessor`에서 끝내야 합니다.

```java
// src/main/java/com/example/batch/spring/FaultTolerantStepConfig.java
package com.example.batch.spring;

import org.springframework.batch.core.SkipListener;
import org.springframework.batch.core.Step;
import org.springframework.batch.core.repository.JobRepository;
import org.springframework.batch.core.step.builder.StepBuilder;
import org.springframework.batch.item.ItemProcessor;
import org.springframework.batch.item.ItemReader;
import org.springframework.batch.item.ItemWriter;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.dao.DeadlockLoserDataAccessException;
import org.springframework.dao.TransientDataAccessException;
import org.springframework.transaction.PlatformTransactionManager;

@Configuration
public class FaultTolerantStepConfig {

    @Bean
    public Step resilientSettlementStep(
            JobRepository jobRepository,
            PlatformTransactionManager transactionManager,
            ItemReader<OrderRow> reader,
            ItemProcessor<OrderRow, SettlementRow> processor,
            ItemWriter<SettlementRow> writer,
            SkipListener<OrderRow, SettlementRow> deadLetterSkipListener
    ) {
        return new StepBuilder("resilientSettlementStep", jobRepository)
                .<OrderRow, SettlementRow>chunk(500, transactionManager)
                .reader(reader)
                .processor(processor)
                .writer(writer)
                .faultTolerant()
                .retry(TransientDataAccessException.class)
                .retry(DeadlockLoserDataAccessException.class)
                .retryLimit(3)
                .skip(InvalidOrderFormatException.class)
                .skipLimit(100)
                .noRollback(InvalidOrderFormatException.class) // 순수 검증 예외에만 제한 적용
                .listener(deadLetterSkipListener)
                .build();
    }
}
```

> `noRollback(...)`은 DB 쓰기 전 순수 검증 예외에만 제한적으로 써야 합니다. 쓰기 예외에 걸면 부분 반영 상태로 이어져 정합성이 깨집니다.
{: .prompt-warning }

## 6. 대용량 읽기·쓰기 최적화: Zero-Offset Keyset 페이징과 JPA 함정

청크 크기가 `10~50`이면 커밋·메타데이터 I/O가 병목이 되고, `10,000` 이상이면 힙·Undo Log·잠금 유지 시간이 커집니다. **500~1,000건**에서 시작해 프로파일링하며 조정합니다.

읽기 단계의 대표 함정은 **OFFSET 페이징 밀림(Pagination Skip)**입니다. `WHERE status = 'PENDING' ORDER BY id LIMIT 500 OFFSET N`으로 읽으며 `Writer`가 `status = 'DONE'`으로 바꾸면 조건에서 빠진 500건만큼 행이 밀려 절반이 누락됩니다. 조건을 안 바꿔도 뒤쪽 `OFFSET`은 앞선 행을 전부 스캔합니다([Offset vs Cursor Keyset 페이징 성능 비교](/posts/offset-vs-cursor-keyset-pagination/)).

해법은 **`WHERE status = 'PENDING' AND id > :lastId ORDER BY id ASC LIMIT :pageSize`** 형태의 **Zero-Offset Keyset 페이징**(`lastId`를 `ExecutionContext`에 저장) 또는 서버 커서를 스트리밍하는 **`JdbcCursorItemReader`**(MySQL `useCursorFetch=true`, PostgreSQL `autoCommit=false` + `fetchSize`)입니다.

JPA 배치에서는 `Processor`/`Writer`의 추가 Repository 조회로 1차 캐시가 누적되어 OOM·Dirty Checking 지연이 생기고, `GenerationType.IDENTITY`는 Hibernate JDBC 배치를 끕니다. 대량 쓰기는 Keyset/Cursor Reader와 **`JdbcBatchItemWriter`**(`rewriteBatchedStatements=true` / `reWriteBatchedInserts=true`) 조합이 유리합니다.

```java
// src/main/java/com/example/batch/spring/OrderKeysetItemReader.java
package com.example.batch.spring;

import java.util.ArrayDeque;
import java.util.Deque;
import java.util.List;
import org.springframework.batch.item.ExecutionContext;
import org.springframework.batch.item.ItemStreamReader;
import org.springframework.jdbc.core.JdbcTemplate;

public class OrderKeysetItemReader implements ItemStreamReader<OrderRow> {

    private static final String LAST_ID_KEY = "order.keyset.lastId";

    private final JdbcTemplate jdbcTemplate;
    private final int pageSize;
    private final Deque<OrderRow> buffer = new ArrayDeque<>();
    private long lastId = 0L;

    public OrderKeysetItemReader(JdbcTemplate jdbcTemplate, int pageSize) {
        this.jdbcTemplate = jdbcTemplate;
        this.pageSize = pageSize;
    }

    @Override
    public void open(ExecutionContext executionContext) {
        this.lastId = executionContext.getLong(LAST_ID_KEY, 0L);
        this.buffer.clear();
    }

    @Override
    public OrderRow read() {
        if (buffer.isEmpty()) {
            List<OrderRow> rows = jdbcTemplate.query(
                    """
                    SELECT id, merchant_id, amount
                    FROM orders
                    WHERE status = 'PENDING' AND id > ?
                    ORDER BY id ASC
                    LIMIT ?
                    """,
                    (rs, rowNum) -> new OrderRow(
                            rs.getLong("id"),
                            rs.getLong("merchant_id"),
                            rs.getBigDecimal("amount")
                    ),
                    lastId,
                    pageSize
            );
            if (rows.isEmpty()) {
                return null;
            }
            buffer.addAll(rows);
        }
        OrderRow next = buffer.pollFirst();
        if (next != null) {
            lastId = next.id();
        }
        return next;
    }

    @Override
    public void update(ExecutionContext executionContext) {
        executionContext.putLong(LAST_ID_KEY, lastId);
    }
}
```

## 7. 메타데이터 테이블 운영 함정과 실무 선택 기준

`BATCH_JOB_INSTANCE`, `BATCH_JOB_EXECUTION`, `BATCH_STEP_EXECUTION_CONTEXT` 운영 시 네 가지 함정을 주의해야 합니다.

- **식별 `JobParameters` 남용**: `timestamp`나 `RunIdIncrementer`를 매번 붙이면 실패 재실행 시 **새 `JobInstance`**가 생겨 처음부터 다시 돕니다. `settlementDate` 같은 업무 키만 식별 파라미터로 두고 추적 값은 `identifying=false`로 넘깁니다(`COMPLETED` 재호출은 `JobInstanceAlreadyCompleteException`으로 차단).
- **`SIGKILL`/OOMKill 후 `STARTED`/`UNKNOWN` 고착**: 강제 종료 시 상태가 갱신되지 않아 재시작이 거부되므로 Graceful Shutdown과 `ABANDONED`/`FAILED` 정리 런북이 필요합니다.
- **`ExecutionContext` 비대화·직렬화 깨짐**: 도메인 리스트는 `SHORT_CONTEXT`(2,500자) 초과 CLOB I/O와 배포·Jackson 3.x 전환 시 역직렬화 실패를 유발하므로 `lastId` 같은 원시 타입만 저장합니다.
- **메타데이터 비대화**: 마이크로 배치는 수백만 행을 쌓아 커밋을 지연시키므로 30~90일 지난 `COMPLETED` 이력은 주기적으로 정리합니다.

> `BATCH_*` 테이블에 보존 정책이 없으면 비즈니스 테이블보다 메타데이터 인덱스가 먼저 부풀어 청크 커밋 지연을 유발합니다.
{: .prompt-warning }

Jakarta EE 서버(WildFly/Open Liberty)의 CDI·JTA 통합이 필요하면 **JSR-352**를, Spring Boot·독립 워커라면 **Spring Batch 5·6**을 고릅니다. 반면 **실시간 스트리밍**(Kafka Streams/Flink), **수백 건 미만 작업**(`@Scheduled` + ShedLock), **단일 DB 순수 SQL 집계**(`INSERT ... SELECT`/dbt)에는 배치 프레임워크를 쓰지 않는 편이 낫습니다.

배포 전 스테이징 점검 항목입니다.

- **중단·재시작**: 청크 커밋 후 강제 실패 시 동일 식별 파라미터로 재실행해 건수·합계 일치 확인
- **멱등성**: `COMPLETED` 재호출 차단 및 동일 청크 중복 쓰기 시 중복 행 미발생 확인
- **FaultTolerant 경계**: Skip 1건, Retry 성공, `skipLimit` 초과 시 `FAILED` 및 데드레터 확인
- **프로파일링**: 운영 규모에서 청크 크기(500 vs 1,000)별 커밋 시간·힙·잠금 대기 측정

### 참고 자료

{% linkpreview "https://jakarta.ee/specifications/batch/2.1/" %}
{% linkpreview "https://docs.spring.io/spring-batch/reference/index.html" %}
