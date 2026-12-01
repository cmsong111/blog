---
title: "HikariCP 커넥션 풀 크기 산정과 커넥션 대기 시간 분석"
description: "HikariCP 커넥션 풀 크기 공식의 근거와 한계, connectionTimeout과 대기 스레드 지표로 풀 고갈을 진단하는 방법, REQUIRES_NEW 중첩 트랜잭션이 만드는 풀 데드락과 그 산정식을 Spring Boot 3.1 기준으로 정리합니다."
date: 2023-10-02 10:00:00 +0900
tags: [database, jdbc, spring-boot, performance, monitoring]
alt_url: /en/posts/hikaricp-connection-pool-sizing/
mermaid: true
---

> 커넥션 풀은 크게 잡을수록 빨라질 것 같지만, 실제로는 DB가 동시에 처리할 수 있는 양을 넘기면 대기만 길어집니다. 이 글에서는 HikariCP 풀 크기 공식의 근거와 한계, 풀 고갈을 지표로 진단하는 방법, 중첩 트랜잭션이 만드는 풀 데드락을 정리합니다.

> Spring Boot 3.1.3, Java 17, HikariCP 5.0.1, PostgreSQL 15.4 기준입니다. 풀 고갈 시나리오는 재현 조건과 Actuator 지표를 설명하기 위한 예제입니다.
{: .prompt-info }

## 배경

행사 신청처럼 요청이 한꺼번에 들어오는 서비스에서는 풀의 모든 커넥션이 사용 중일 수 있습니다. 기본 대기 시간 안에 커넥션을 얻지 못하면 다음과 같은 예외가 발생할 수 있습니다.

```text
java.sql.SQLTransientConnectionException: HikariPool-1 - Connection is not available, request timed out after 30000ms.
```

풀을 늘리면 대기열이 줄 수 있습니다. 동시에 더 많은 쿼리가 DB에 들어가므로, 풀을 바꾼 전후의 획득 대기 시간과 DB 처리량·CPU를 같이 비교합니다.

## 동작 원리

HikariCP에서 커넥션을 빌리는 흐름은 단순합니다. 스레드가 `getConnection()`을 호출하면 먼저 자기 스레드가 최근 사용한 커넥션 목록(ThreadLocal)을 확인하고, 없으면 공유 목록에서 유휴 커넥션을 찾습니다. 그래도 없으면 대기열에 들어가 `connectionTimeout`(기본 30초)만큼 기다립니다.

```mermaid
flowchart TD
    A["getConnection 호출"] --> B["ThreadLocal 최근 커넥션 확인"]
    B -->|"있음"| E["커넥션 반환"]
    B -->|"없음"| C["공유 목록에서 유휴 커넥션 탐색"]
    C --> D{"유휴 커넥션 있음"}
    D -->|"예"| E["커넥션 반환"]
    D -->|"아니오"| F["대기열에서 connectionTimeout까지 대기"]
```

이 내부 구조가 `ConcurrentBag`입니다. 대기 중인 스레드 수는 `HikariPoolMXBean.getThreadsAwaitingConnection()`으로 노출되고, Micrometer에서는 `hikaricp.connections.pending` 게이지가 됩니다.

HikariCP 위키의 "About Pool Sizing" 문서는 다음 공식을 출발점으로 제시합니다.

```text
connections = (core_count * 2) + effective_spindle_count
```

DB 서버의 물리 코어 수를 사용합니다. CPU를 두고 경쟁하는 쿼리가 많아지면 컨텍스트 스위칭 비용이 늘 수 있습니다. 디스크 I/O 대기 중 다른 쿼리가 실행될 여유를 spindle 항에 반영합니다.

다만 이 공식에는 **한계**가 있습니다. 데이터가 대부분 메모리에 캐시되어 있으면 spindle 항은 0에 가깝고, SSD 환경에서는 "spindle"의 의미가 모호합니다. 또 이 값은 DB 서버에서 동시에 활성화할 커넥션 규모를 잡는 출발점입니다. 여러 인스턴스가 한 DB를 쓰면 그 부하를 서버 전체로 합산합니다. 저는 공식을 정답이 아니라 부하 테스트의 시작값으로 사용했습니다.

## 비교와 선택 기준

| 증상 | 지표 | 원인 후보 | 대응 |
| :--- | :--- | :--- | :--- |
| 30초 후 `SQLTransientConnectionException` | `pending` 증가, `active` = 최대치 | 느린 쿼리 또는 긴 트랜잭션 | 쿼리 튜닝, 트랜잭션 범위 축소 |
| 풀을 늘려도 응답 시간 증가 | DB CPU 포화 | 풀이 DB 처리량 초과 | 풀 축소, 쿼리 개선 |
| 모든 요청이 동시에 멈춤 | `active` = 최대, DB 측 쿼리 없음 | 중첩 트랜잭션 풀 데드락 | 풀 크기 재산정, 구조 변경 |
| 빌린 커넥션이 오래 유지됨 | `active`와 누수 로그 | 느린 사용 또는 반환 누락 의심 | 대여 경로 점검 |

신청 처리 안에서 감사 로그를 `REQUIRES_NEW`로 저장하면 바깥 트랜잭션은 커넥션을 계속 보유하고 안쪽 트랜잭션은 새 커넥션을 빌립니다. 바깥 트랜잭션 열 개가 풀의 커넥션을 모두 잡으면 안쪽 호출이 대기합니다. 한 요청이 타임아웃으로 바깥 커넥션을 반환하면 다른 요청은 진행할 수 있습니다. HikariCP의 `usage` 타이머는 커넥션을 반환할 때 기록됩니다. [Spring 트랜잭션 전파](https://docs.spring.io/spring-framework/reference/data-access/transaction/declarative/tx-propagation.html) · [HikariCP 5.0.1 풀 소스](https://github.com/brettwooldridge/HikariCP/blob/HikariCP-5.0.1/src/main/java/com/zaxxer/hikari/pool/HikariPool.java)

HikariCP 위키는 이 경우의 최소 풀 크기를 다음과 같이 제시합니다.

```text
pool size = Tn x (Cm - 1) + 1
Tn: 최대 동시 스레드 수, Cm: 스레드 하나가 동시에 잡는 최대 커넥션 수
```

스레드 8개가 각각 커넥션 2개를 잡는다면 `8 x (2 - 1) + 1 = 9`개가 있어야 최소한 한 스레드는 끝까지 진행할 수 있습니다.

**풀을 키워서 해결하지 말아야 하는 경우**도 분명합니다. 느린 쿼리나 외부 API 호출을 트랜잭션 안에서 기다리는 코드라면, 풀을 늘리는 것은 대기열 위치를 DB로 옮길 뿐입니다. 이때는 외부 호출을 트랜잭션 밖으로 빼고, REQUIRES_NEW 대신 같은 트랜잭션에서 처리하거나 이벤트로 분리하는 편이 근본 해결입니다.

## 진단과 적용

먼저 설정과 지표 노출을 정리했습니다.

```yaml
# src/main/resources/application.yml
spring:
  datasource:
    hikari:
      maximum-pool-size: 10
      connection-timeout: 3000      # 기본 30초는 장애 감지가 너무 늦음
      leak-detection-threshold: 10000
      pool-name: app-pool
  jpa:
    open-in-view: false             # Open EntityManager in View 비활성화
management:
  endpoints:
    web:
      exposure:
        include: health,metrics
```

Actuator의 metrics 엔드포인트를 노출한 실습 앱에서는 다음 명령으로 풀 상태와 커넥션 획득 지표를 조회합니다.

```bash
curl -s localhost:8080/actuator/metrics/hikaricp.connections.pending
curl -s localhost:8080/actuator/metrics/hikaricp.connections.active
curl -s localhost:8080/actuator/metrics/hikaricp.connections.acquire
curl -s localhost:8080/actuator/metrics/hikaricp.connections.timeout
```

아래는 서비스 흐름을 설명하는 발췌입니다. 풀 크기를 2로 둔 실습에서 두 바깥 트랜잭션이 먼저 SQL을 실행해 각각 커넥션을 확보하게 합니다. 그다음 배리어를 통과시켜 두 요청이 `REQUIRES_NEW`에 진입하도록 맞춥니다.

```java
// src/main/java/com/example/apply/ApplyService.java
@Service
@RequiredArgsConstructor
public class ApplyService {

    private final ApplicationRepository applicationRepository;
    private final AuditService auditService;

    @Transactional
    public void apply(Long eventId, Long memberId) {
        applicationRepository.save(new Application(eventId, memberId)); // 커넥션 1 점유
        auditService.record("APPLY", memberId);                          // 커넥션 2 요청
    }
}

// src/main/java/com/example/apply/AuditService.java
@Service
@RequiredArgsConstructor
public class AuditService {

    private final AuditLogRepository auditLogRepository;

    @Transactional(propagation = Propagation.REQUIRES_NEW)
    public void record(String action, Long memberId) {
        auditLogRepository.save(new AuditLog(action, memberId));
    }
}
```

DB 쪽에서도 `pg_stat_activity`로 애플리케이션 커넥션이 `idle in transaction` 상태로 머무는지 확인하면, 트랜잭션은 열려 있는데 쿼리는 실행하지 않는 구간을 찾을 수 있습니다. 트랜잭션 안의 잠금 대기가 커넥션 점유 시간을 늘리는 경우는 [행 잠금·갭 락과 데드락 진단](/posts/row-lock-gap-lock-deadlock-diagnosis/)에서 다뤘습니다.

## 운영 함정 및 정리

> OSIV는 웹 요청 동안 EntityManager를 열어 둡니다. 응답 렌더링 중 지연 로딩이 SQL을 실행할 수 있으며 JDBC 커넥션의 수명은 공급자의 처리 모드에 따릅니다. 롤링 배포 중에는 구·신 인스턴스의 풀 크기를 함께 계산하고, 다른 DB 클라이언트와 PostgreSQL 예약 슬롯도 예산에 포함합니다. [Spring Boot OSIV](https://docs.spring.io/spring-boot/docs/3.1.3/reference/html/data.html#data.sql.jpa-and-spring-data.open-entity-manager-in-view) · [PostgreSQL 커넥션 설정](https://www.postgresql.org/docs/15/runtime-config-connection.html)
{: .prompt-warning }

풀 크기는 공식으로 시작하고, 지표로 검증하고, 커넥션을 오래 잡는 코드를 줄이는 순서로 다루는 것이 효과적이었습니다.

- [ ] 모든 인스턴스의 풀 합계가 DB `max_connections`보다 충분히 작은가?
- [ ] `hikaricp.connections.pending`과 `acquire` 지표를 대시보드에서 보고 있는가?
- [ ] `connectionTimeout`이 상위 타임아웃보다 짧게 설정되어 있는가?
- [ ] REQUIRES_NEW처럼 한 스레드가 커넥션 두 개를 잡는 경로가 있다면 `Tn x (Cm - 1) + 1`을 만족하는가?
- [ ] 트랜잭션 안에서 외부 API 호출이나 긴 대기 작업을 하지 않는가?
