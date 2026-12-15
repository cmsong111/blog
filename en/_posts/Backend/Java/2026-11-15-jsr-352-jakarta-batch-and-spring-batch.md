---
title: "Jakarta Batch JSR-352 chunk model and Spring Batch 5 and 6"
description: "Compare JSR-352 Jakarta Batch and Spring Batch 5/6 across chunk checkpoints, partitioning, skip/retry rollback boundaries, keyset paging, and metadata tables."
date: 2026-11-15 09:00:00 +0900
tags: [java, jsr, jakarta-ee, spring, batch]
alt_url: /posts/jsr-352-jakarta-batch-and-spring-batch/
mermaid: true
---

> Running a half-million-row settlement inside a plain loop breaks down on long transactions, heap growth, and partial restarts. This note compares the JSR-352 (Jakarta Batch) standard with Spring Batch 5 and 6, covering checkpoints, skip/retry rollback boundaries, zero-offset keyset paging, and metadata table pitfalls.

> All examples and API references target **Java 21, Jakarta Batch 2.1, and Spring Batch 5.x / 6.0 (Spring Boot 3.x and 4.x)**.
{: .prompt-info }

## 1. Why batch frameworks exist and the JSR-352 execution model

Most backend teams write their first daily settlement, invoice run, or legacy migration as a `@Scheduled` method wrapping a `for` loop inside a single `@Transactional` block. That works fine for a few thousand rows, then fails in three predictable ways once volume reaches hundreds of thousands or millions of records. First, holding one database transaction open across the entire dataset keeps row locks and undo logs alive until the job ends, stalling live user traffic. Second, loading full result sets into memory or letting JPA accumulate managed entities in its first-level cache exhausts the heap and crashes the JVM with `OutOfMemoryError`. Third, when a network timeout or one malformed row kills the process at 80% completion, you have no durable record of what already committed, so rerunning the job either duplicates settlements or forces manual database cleanup.

Spring Batch solved these problems in the Java ecosystem by splitting work into `Job`, `Step`, and `Chunk` layers, committing bounded groups of records while saving progress checkpoints to a repository. As enterprise Java teams pushed for a vendor-neutral standard, Java EE 7 adopted much of Spring Batch's architecture as **JSR-352 (Batch Applications for the Java Platform)**, which now continues under the Eclipse Foundation as **Jakarta Batch 2.1**.

JSR-352 defines two step execution models: **chunk-oriented processing** and **Batchlet processing**. A chunk step reads records one by one, transforms or filters each item, buffers outputs until the chunk boundary is reached, writes the batch together, and commits both the business writes and the checkpoint. A `Batchlet` runs a single self-contained action without an item loop.

```mermaid
flowchart TD
    Job["Job (batch unit)"] --> Batchlet["Step 1: Batchlet (single task)"]
    Job --> Chunk["Step 2: Chunk Step (looped)"]
    Chunk --> Read["ItemReader (read 1 item)"]
    Read --> Process["ItemProcessor (validate or filter)"]
    Process -->|"Chunk size reached"| Write["ItemWriter (bulk write)"]
    Write --> Commit["Commit tx and save checkpoint"]
```

A common mistake is stuffing a large record loop inside a `Batchlet` (or a Spring Batch `Tasklet`) because the setup looks shorter. Once you open your own cursor and loop over 500,000 rows inside `Batchlet.process()`, you give up everything the framework provides: bounded chunk transactions, isolated skip and retry handling, and restart from the last committed checkpoint. Keep `Batchlet` and `Tasklet` strictly for one-shot pre- and post-processing such as cleaning staging tables, downloading an SFTP file, or invoking a single stored procedure, and put every record-level pipeline in a chunk step.

## 2. JSR-352 core components: JSL, CheckpointAlgorithm, and partitioning

In Jakarta Batch 2.1, **`JobOperator`** is the main control surface. Application code obtains an instance via `BatchRuntime.getJobOperator()` from the runtime implementation (such as JBeret on WildFly or Open Liberty) and calls `start()`, `restart()`, `stop()`, or `abandon()`. The runtime persists job instances, executions, and checkpoints in its internal **`JobRepository`**. Unlike Spring Batch, the JSR-352 specification doesn't mandate physical table names; callers inspect state through `JobOperator` queries like `getJobInstance()`, `getJobExecution()`, and `getStepExecutions()`.

You assemble jobs and steps in XML using **JSL (Job Specification Language)** files stored under `META-INF/batch-jobs/*.xml`. Each artifact (`ItemReader`, `ItemProcessor`, `ItemWriter`, `Batchlet`) resolves through Jakarta CDI (`@Named`, `@Dependent`) or by fully qualified class name, and receives runtime parameters through `@Inject @BatchProperty`.

By default, JSL triggers commits using `item-count` or `time-limit` attributes on `<chunk>`. When a fixed record count doesn't match your domain—for instance, flushing whenever a merchant group changes or when accumulated payload size crosses 5 MB—JSR-352 provides the **`CheckpointAlgorithm`** interface. Whenever `isReadyToCheckpoint()` returns `true`, the runtime runs `beginCheckpoint()`, invokes the writer, commits the transaction, and calls `endCheckpoint()`. You can also override `checkpointTimeout()` to tune the per-chunk transaction timeout.

When a single thread can't finish within the batch window, JSR-352 defines four standard partitioning artifacts that work together:

- **`PartitionMapper`**: Computes data ranges at runtime and builds a `PartitionPlan` specifying partition count, thread count, and per-partition `Properties[]`.
- **`PartitionCollector`**: Runs inside each partition thread after every chunk commit and sends a serializable payload back to the master thread.
- **`PartitionAnalyzer`**: Runs on the master thread, collecting payloads from every `PartitionCollector` and inspecting each partition's `BatchStatus` and `ExitStatus` to decide the step's final status.
- **`PartitionReducer`**: Coordinates cross-partition lifecycle hooks (`beginPartitionedStep`, `beforePartitionedStepCompletion`, `rollbackPartitionedStep`) when resources must be prepared or rolled back as a unit.

Here is a minimal Jakarta Batch 2.1 example pairing an `ItemProcessor`, a custom `CheckpointAlgorithm`, and a partitioned JSL definition.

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
            return null; // Returning null filters the record out before ItemWriter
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
        return 60; // Transaction timeout in seconds
    }

    @Override
    public boolean isReadyToCheckpoint() {
        processedCount++;
        // Signal a commit boundary every 500 records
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

The downside of JSR-352 is clear in that code: raw `Object` method signatures force manual casting, and typos in JSL property expressions don't fail until runtime. The upside is zero extra vendor dependencies on Jakarta EE servers, where JTA transactions, CDI scopes, and managed executor pools already exist.

## 3. Spring Batch 5 and 6 architecture and the Java Config DSL

Spring Batch supported JSR-352 alongside its native API through version 4.x, then **removed JSR-352 support completely in Spring Batch 5.0**. Maintaining XML JSL parsers and untyped `Object` interfaces added complexity without matching how Spring Boot teams actually wrote jobs. Spring Batch 5 standardized on type-safe **Java Config (`JobBuilder`, `StepBuilder`)** with explicit `JobRepository` and `PlatformTransactionManager` injection after removing `JobBuilderFactory` and `StepBuilderFactory`.

One frequent migration trap in Spring Boot 3.x is adding `@EnableBatchProcessing` out of habit. In Boot 3+, declaring `@EnableBatchProcessing` causes `BatchAutoConfiguration` to back off, which disables automatic schema initialization and DataSource wiring unless you supply your own `DefaultBatchConfiguration`. Omit `@EnableBatchProcessing` when you want Boot's default batch infrastructure.

**Spring Batch 6.0 (built on Spring Framework 7 and Spring Boot 4)** pushes the cleanup further across four areas:

- **Native `ChunkOrientedStep`**: Through Spring Batch 5.x, chunk steps ran as a `ChunkOrientedTasklet` wrapped inside `TaskletStep`. Spring Batch 6 promotes the redesigned `ChunkOrientedStep` and `ChunkOrientedStepBuilder` to the stable default, separating chunk configuration from the older tasklet wrapper.
- **`JobLauncher` deprecated in favor of `JobOperator`**: Starting in 6.0, `JobLauncher` is deprecated because `JobOperator` now extends it and acts as the single entry point for launching and controlling jobs. On the CLI side, `CommandLineJobOperator` replaces `CommandLineJobRunner`. Interestingly, Spring Batch 6 converged back toward JSR-352's `JobOperator` naming.
- **`ResourcelessJobRepository` default on manual config**: When you extend `DefaultBatchConfiguration` in Spring Batch 6 without declaring a persistent store, it defaults to an in-memory `ResourcelessJobRepository`. If you rely on `BATCH_*` tables, pair `@EnableBatchProcessing` with `@EnableJdbcJobRepository`; otherwise jobs silently run in memory, execution IDs reset to `1` on every restart, and historical tables stop updating.
- **Core Spring Framework 7 retry and `@JobParameter`**: Retry handling moves from the external Spring Retry library into Spring Framework 7's native retry support. `@StepScope` and `@JobScope` beans can bind parameters with `@JobParameter` instead of verbose SpEL (`@Value("#{jobParameters['targetDate']}")`), and JSON serialization updates to Jackson 3.x.

Here is how the three stacks compare side by side:

| Dimension | JSR-352 (Jakarta Batch 2.1) | Spring Batch 5.x (Boot 3.x) | Spring Batch 6.x (Boot 4.x) |
| :--- | :--- | :--- | :--- |
| Core package | `jakarta.batch.api.*` | `org.springframework.batch.core.*` | `org.springframework.batch.core.*` |
| Job definition | XML JSL (`META-INF/batch-jobs/`) | Java Config (`JobBuilder`, `StepBuilder`) | Java Config (`JobBuilder`, `ChunkOrientedStepBuilder`) |
| Type safety | Raw `Object` APIs | Generics (`ItemReader<I>`, `ItemWriter<O>`) | Generics + `@JobParameter` binding |
| Single-shot step | `Batchlet` | `Tasklet` | `Tasklet` |
| Execution entry | `JobOperator` | `JobLauncher` + `JobRepository` | `JobOperator` (`JobLauncher` deprecated) |
| Retry engine | Runtime-specific | Spring Retry | Spring Framework 7 native retry |
| Default metadata store | Runtime `JobRepository` | JDBC `JobRepository` | `ResourcelessJobRepository` (manual config) |
| Typical runtime | WildFly (JBeret), Open Liberty | Spring Boot 3.x / standalone worker | Spring Boot 4.x / Java 17+ |

The following Spring Batch 5.x configuration chains a one-shot `Tasklet` cleanup step into a 500-row chunk step. On Spring Batch 6.0, swap the chunk step declaration to `ChunkOrientedStepBuilder` when migrating away from the deprecated `chunk(int, PlatformTransactionManager)` overload.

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

## 4. Checkpoints, ExecutionContext restartability, and idempotency

Checkpointing is what separates a batch framework from a cron script. In JSR-352, an `ItemReader` returns a `Serializable` marker from `checkpointInfo()` and restores it through `open(Serializable checkpoint)` on restart. In Spring Batch, **`ItemStream`** plays the same role through `open(ExecutionContext)`, `update(ExecutionContext)`, and `close()`.

Timing inside the chunk transaction is what makes restarts safe. After a step reads, processes, and calls `ItemWriter.write()` for 500 items, the framework calls `ItemStream.update(executionContext)` right before committing the transaction, writing the latest offset (such as `lastProcessedId = 15000`) to `BATCH_STEP_EXECUTION_CONTEXT`. When your business tables and Spring Batch metadata tables share the same relational `DataSource` and `PlatformTransactionManager`, **both the business writes and the checkpoint commit atomically in one ACID transaction**.

```mermaid
flowchart TD
    Start["Run with same JobParameters"] --> Open["ItemStream.open() loads Context"]
    Open --> Chunk["Read, process, and write chunk"]
    Chunk --> Update["Update ExecutionContext offset"]
    Update --> Commit["Commit business DB and metadata"]
    Commit -->|"Crash before commit"| Fail["Rollback tx and mark FAILED"]
    Fail -->|"Restart same JobInstance"| Open
```

That atomic guarantee stops at the database boundary. Suppose your `ItemWriter` calls an external payout API or publishes events to Kafka, and the process crashes before the database transaction commits. The DB rolls back, `ExecutionContext` stays at the previous chunk offset, and the next restart reprocesses those same 500 records under **at-least-once delivery semantics**.

Because of that window, every restartable writer must be **idempotent**:

- **Relational writes**: Don't rely on plain `INSERT` statements that blow up or create duplicate rows on replay. Add a unique constraint on the natural business key (for example `(settlement_date, order_id)`) and write with `INSERT ... ON CONFLICT (settlement_date, order_id) DO UPDATE` on PostgreSQL or `INSERT ... ON DUPLICATE KEY UPDATE` on MySQL.
- **External APIs and messaging**: Pass a deterministic `Idempotency-Key` built from the job instance and record key, or write records atomically into a local outbox table inside the chunk transaction and let a separate relay worker dispatch them externally.

If you're comparing this against building a custom checkpoint state machine without a full batch framework, I documented the lightweight trade-offs in [batch checkpoint and resume pattern design](/en/posts/batch-checkpoint-resume-pattern/).

## 5. FaultTolerant skip, retry boundaries, and chunk rollback

Without `faultTolerant()`, a single malformed input row or transient lock timeout out of 500,000 records fails the entire step immediately. In production, separate error handling into four explicit paths: **filter**, **retry**, **skip**, and **fail-fast**.

- **Filter**: `ItemProcessor` returns `null`. This increments `filterCount`, doesn't consume `skipLimit`, and triggers no rollback. Use it for valid business exclusions like canceled orders or zero-amount rows.
- **Retry (`retry`)**: Reserve retries for **transient failures** such as `DeadlockLoserDataAccessException`, broken sockets, or HTTP 503/429 responses. Cap attempts with `retryLimit()`. Once retries exhaust, the exception falls through to skip rules only if it's also marked skippable.
- **Skip (`skip`)**: Reserve skips for **permanent record-level defects** such as `FlatFileParseException` or missing required columns. Always enforce a tight `skipLimit()` and attach a `SkipListener` that writes the failing record ID and exception to a dead-letter table or structured log so operators can repair it later.
- **Fail-fast**: Never add expired credentials, schema mismatches, or `OutOfMemoryError` to skip or retry lists. Let the step fail fast and page on-call.

Where the exception happens inside the chunk changes rollback behavior dramatically:

1. **Exception in `ItemReader`**: Nothing has been written yet, so a skippable read error skips the bad record immediately without rolling back the chunk.
2. **Exception in `ItemProcessor`**: In Spring Batch 5's default `FaultTolerantChunkProcessor`, a skippable processor error rolls back the chunk and replays cached items one by one to isolate the failing item. In Spring Batch 6's `ChunkOrientedStep`, Spring Framework 7's stateless retry can re-invoke the processor without forcing a full chunk rollback on every retry attempt.
3. **Exception in `ItemWriter`**: This is the most expensive path. Because a bulk JDBC or API write submits all 500 items together, the framework **can't tell which single item violated a constraint**. It rolls back the entire chunk and enters **scan mode**, dropping the effective chunk size to `1` and re-running `ItemProcessor` and `ItemWriter` in **up to 500 separate transactions** to find the single bad record.

Hitting a skippable write exception turns one transaction into 500 transactions and executes `ItemProcessor` twice for every item in that chunk—a nasty surprise if your processor has side effects. Run schema and business validation in `ItemProcessor` so `ItemWriter` only receives clean records.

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
                .skipLimit(100) // Keep this tightly bounded to catch systemic bugs
                .noRollback(InvalidOrderFormatException.class) // Only safe for pure validation errors
                .listener(deadLetterSkipListener)
                .build();
    }
}
```

> Apply `noRollback(...)` only to pure validation exceptions that occur before any database writes in the chunk. Marking a write-time exception as `noRollback` leaves partial mutations committed and corrupts chunk consistency.
{: .prompt-warning }

## 6. High-volume read/write tuning: Zero-Offset keyset paging and JPA pitfalls

There's no universal chunk size. Setting a chunk size of `10–50` spends most of your wall-clock time on transaction commits and `JobRepository` metadata updates. Pushing it past `10,000` inflates heap usage, extends database row locks, bloats undo logs, and makes every rollback painful. Start between **500 and 1,000 items**, then adjust while measuring commit latency, GC pause times, and lock waits against production-like data.

The most dangerous read-side bug in database batches is **offset pagination skip**. Imagine a reader querying `WHERE status = 'PENDING' ORDER BY id ASC LIMIT 500 OFFSET 0`, while the `ItemWriter` updates each processed row to `status = 'DONE'`. When the reader fetches page two with `OFFSET 500`, the 500 rows you just updated no longer match `status = 'PENDING'`. The remaining rows shift upward, rows 501–1,000 move into slots 1–500, and `OFFSET 500` jumps straight to row 1,001—**silently skipping half the table**. Even when you don't mutate the filter column, deep offsets like `OFFSET 500000` force the database to scan and discard 500,000 rows on every page. I broke down the index-scan cost difference in [offset vs cursor keyset pagination](/en/posts/offset-vs-cursor-keyset-pagination/).

Two reader patterns avoid offset drift completely. First, use **Zero-Offset keyset paging** (`WHERE status = 'PENDING' AND id > :lastId ORDER BY id ASC LIMIT :pageSize`) and store `lastId` in `ExecutionContext` on every chunk commit. Each page seeks straight into the primary key index in constant time and restarts from the exact last processed ID. Second, use **`JdbcCursorItemReader`** to stream rows over a single server-side cursor. If you pick a cursor reader, configure driver streaming explicitly (MySQL `useCursorFetch=true` with `fetchSize`, or PostgreSQL `autoCommit=false` with `fetchSize`) and verify database connection timeouts won't sever long-running cursors.

JPA introduces two more traps at batch scale. Although `JpaPagingItemReader` flushes and clears its own `EntityManager` between pages, any extra Spring Data JPA repository queries inside `ItemProcessor` or `ItemWriter` accumulate managed entities in the chunk transaction's persistence context, driving up memory and linear dirty-checking overhead. Worse, entities using `GenerationType.IDENTITY` disable Hibernate JDBC batching altogether, turning a 500-row write into 500 individual `INSERT` round-trips. For high-throughput writes, pair a keyset or cursor reader with **`JdbcBatchItemWriter`** (enabling `rewriteBatchedStatements=true` on MySQL or `reWriteBatchedInserts=true` on PostgreSQL).

Here is a restartable Zero-Offset keyset `ItemStreamReader` that persists `lastId` in `ExecutionContext`:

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
                return null; // End of data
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
        // Persist the last consumed primary key right before chunk commit
        executionContext.putLong(LAST_ID_KEY, lastId);
    }
}
```

## 7. Metadata table pitfalls, selection criteria, and rollout checklist

Spring Batch's metadata tables (`BATCH_JOB_INSTANCE`, `BATCH_JOB_EXECUTION`, `BATCH_JOB_EXECUTION_PARAMS`, `BATCH_STEP_EXECUTION`, and `BATCH_STEP_EXECUTION_CONTEXT`) power restartability and audit trails, but mismanaging them causes recurring production incidents:

- **Breaking restartability with identifying `JobParameters`**: Spring Batch identifies a `JobInstance` by combining the job name and its identifying `JobParameters`. If you attach a `timestamp` or `RunIdIncrementer` blindly to every launch, retrying yesterday's failed job creates a **brand-new `JobInstance`** and starts from row 1 instead of resuming from the failed checkpoint. Use business-scoped keys (like `settlementDate=2026-11-15`) as identifying parameters, and pass operational metadata with `identifying=false`. Conversely, launching a `COMPLETED` instance with the same identifying parameters raises `JobInstanceAlreadyCompleteException`, protecting against duplicate runs.
- **Stuck `STARTED` or `UNKNOWN` executions after `SIGKILL` / OOMKill**: If Kubernetes OOMKills a pod or a node drops power, the JVM dies before marking `BATCH_JOB_EXECUTION` as `FAILED`. Subsequent restarts refuse to run because the repository still sees an active `STARTED` or `UNKNOWN` execution. Configure graceful shutdown hooks, and keep an operational runbook for verifying process death and transitioning stuck rows to `ABANDONED` or `FAILED`.
- **`ExecutionContext` bloat and serialization drift**: Putting domain lists or large strings into `ExecutionContext` overflows `SHORT_CONTEXT` (2,500 chars by default) into `SERIALIZED_CONTEXT` CLOB writes on every chunk. Worse, refactoring a serialized class or upgrading Jackson (such as Jackson 2 to 3 in Spring Batch 6) breaks deserialization of a previously failed job's context, blocking recovery. Store only primitives and short cursor strings (`lastId`, line number, partition bounds).
- **Unbounded metadata growth**: High-frequency micro-batches running every few minutes insert millions of rows into `BATCH_STEP_EXECUTION` and `BATCH_JOB_EXECUTION` over a few months, slowing down `JobRepository` queries on every commit. Schedule periodic archival or pruning of `COMPLETED` history older than your retention window (typically 30–90 days).

> Leaving `BATCH_*` tables in your primary transactional database without a retention policy often bloats metadata indexes faster than business tables and adds measurable latency to every chunk commit.
{: .prompt-warning }

Choosing between the two frameworks comes down to runtime ownership. Pick **JSR-352 (Jakarta Batch 2.1)** when you deploy to a Jakarta EE application server (WildFly/JBeret or Open Liberty) and need vendor-neutral CDI and JTA integration. Pick **Spring Batch 5.x or 6.x** for Spring Boot services, standalone batch workers, and Kubernetes CronJobs where generic type safety, built-in readers/writers, and Java Config pay off immediately.

Just as important is knowing **when not to use a batch framework at all**:

- **Real-time event streams**: If you need sub-second continuous aggregation over incoming events, use Kafka Streams or Apache Flink instead of periodic chunk jobs.
- **Tiny scheduled jobs under a few hundred rows**: Adding six metadata tables and step builders for a two-second cleanup job is unnecessary overhead. `@Scheduled` paired with a distributed lock like ShedLock is simpler and easier to operate.
- **Pure in-database SQL ETL**: When a job only aggregates tables inside the same database without external APIs or complex Java domain logic, pulling rows into the JVM and pushing them back wastes network and CPU. A single `INSERT ... SELECT` query or a dbt model finishes faster with less operational surface area.

Before rolling a new batch job to production, run these four checks in staging:

- [ ] **Interrupt-and-restart test**: Force a failure right after at least one chunk commits, restart with the same identifying `JobParameters`, and verify final row counts and totals match a clean single run.
- [ ] **Idempotency replay test**: Verify that re-running a `COMPLETED` instance is blocked, and that feeding the same chunk to `ItemWriter` twice produces zero duplicate rows or double payouts.
- [ ] **FaultTolerant boundary test**: Exercise one malformed record (skip), one transient failure (retry), and one failure past `skipLimit` (step `FAILED`), confirming dead-letter records are captured.
- [ ] **Production-scale profiling**: Benchmark candidate chunk sizes (such as 500 vs. 1,000) against production-like row counts and indexes, watching commit latency, heap usage, and database lock waits.

### References

{% linkpreview "https://jakarta.ee/specifications/batch/2.1/" %}

{% linkpreview "https://docs.spring.io/spring-batch/reference/index.html" %}
