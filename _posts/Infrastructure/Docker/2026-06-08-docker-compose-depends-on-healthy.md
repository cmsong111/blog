---
title: "Docker Compose depends_on과 healthcheck를 활용한 서비스 기동 순서 제어"
description: "Docker Compose 기본 depends_on의 기동 시점 한계를 재현하고, PostgreSQL healthcheck와 Flyway 1회성 마이그레이션(service_completed_successfully) 체이닝으로 기동 순서를 보장합니다."
date: 2026-06-08 12:00:00 +0900
tags: [docker-compose, healthcheck, postgresql, spring-boot]
alt_url: /en/posts/docker-compose-depends-on-healthy/
mermaid: true
---

> Docker Compose에서 `depends_on` 목록만 적으면 PostgreSQL이 초기화(`initdb`)를 끝내기 전에 애플리케이션 컨테이너가 먼저 연결을 시도해 `Connection refused`로 종료됩니다. `condition: service_healthy`와 Flyway 1회성 마이그레이션의 `condition: service_completed_successfully`를 연결해 `DB 준비 → 스키마 적용 → 앱 기동` 순서를 로컬에서 확인했습니다.

> 본 글의 실행 결과는 Docker Engine `29.9.3`, Docker Compose `v5.7.1`, `postgres:17-alpine` (PostgreSQL `17.12`), `flyway/flyway:11-alpine` 환경에서 확인했습니다.
{: .prompt-info }

## 기본 depends_on이 Connection refused를 막지 못하는 이유

로컬 개발 환경이나 CI 테스트에서 데이터베이스와 애플리케이션을 한 `compose.yaml`에 묶을 때 가장 먼저 쓰는 옵션이 `depends_on`입니다. 하지만 짧은 리스트 문법(`depends_on: [postgres]`)은 컨테이너의 **실행 시작(Started)**만 기다릴 뿐, 데이터베이스가 TCP 5432 포트에서 쿼리를 받을 준비가 되었는지(Ready)는 확인하지 않습니다.

특히 PostgreSQL 컨테이너는 빈 볼륨으로 처음 기동할 때 `initdb`로 데이터 디렉터리를 생성하고, 임시 서버로 초기 스크립트를 실행한 뒤, 실제 리스닝 프로세스로 재시작하는 과정을 거칩니다. 이 몇 초 사이에 애플리케이션이 먼저 떠서 연결을 시도하면 즉시 오류가 납니다.

[Docker Compose에서 서비스 헬스체크와 재시작 다루기](/posts/docker-compose-healthcheck-restart/)에서 Nginx 예제로 `service_healthy`의 기본 동작을 확인했습니다. 이번에는 실제 PostgreSQL 17 컨테이너로 기본 `depends_on` 실패를 재현하고, Flyway 스키마 마이그레이션까지 포함한 3단계 기동 체이닝으로 확장해 봅니다.

```yaml
# compose-bad.yaml (기본 depends_on 실패 재현)
services:
  postgres:
    image: postgres:17-alpine
    environment:
      POSTGRES_DB: appdb
      POSTGRES_USER: appuser
      POSTGRES_PASSWORD: secret

  app:
    image: postgres:17-alpine
    depends_on:
      - postgres
    environment:
      PGPASSWORD: secret
    command: ["psql", "-h", "postgres", "-U", "appuser", "-d", "appdb", "-c", "SELECT 1;"]
```

위 구성을 실행하면 `postgres-1` 컨테이너가 생성·시작되자마자 `app-1`이 곧바로 `postgres:5432` 접속을 시도하고, 종료 코드 2로 실패합니다.

```bash
docker compose -f compose-bad.yaml up --abort-on-container-exit --exit-code-from app
```

```text
Container w1-2-bad-app-1 Starting
app-1       | psql: error: connection to server at "postgres" (172.26.0.2), port 5432 failed: Connection refused
app-1       | 	Is the server running on that host and accepting TCP/IP connections?
app-1 exited with code 2
```

Spring Boot 애플리케이션에서도 같은 시점에 HikariCP가 `postgres:5432` 연결을 시도하다가 `PSQLException: Connection to postgres:5432 refused`로 컨텍스트 기동이 중단됩니다.

## 시작(Started)과 준비(Healthy)의 시간차 구조

컨테이너 생성 직후와 애플리케이션 준비 완료 사이의 간극은 긴 형식 `depends_on`의 `condition`으로 메울 수 있습니다. 아래 흐름처럼 각 단계가 이전 단계의 실제 완료 신호를 기다리게 묶으면 기동 레이스 컨디션이 사라집니다.

```mermaid
flowchart TD
    A["1. PostgreSQL 시작 (initdb 수행)"] --> B["2. pg_isready 헬스체크 통과 (healthy)"]
    B -->|"service_healthy"| C["3. Flyway 1회성 마이그레이션 실행"]
    C -->|"service_completed_successfully (exit 0)"| D["4. 애플리케이션 컨테이너 기동"]
    D --> E["5. 스키마 조회 및 정상 서비스 시작"]
```

Compose의 긴 형식 `depends_on`은 세 가지 조건(`condition`)을 지원합니다.

| 조건(`condition`) | 대기 기준 | 적합한 대상 서비스 |
| :--- | :--- | :--- |
| `service_started` (기본값) | 컨테이너 프로세스 시작 | 순서 제약이 약한 보조 서비스 |
| `service_healthy` | 대상 `healthcheck` 성공(`healthy`) | PostgreSQL, Redis, Kafka 등 상주 인프라 |
| `service_completed_successfully` | 대상 컨테이너가 종료 코드 `0`으로 완료 | Flyway, Liquibase, 초기 시드 스크립트 같은 1회성 작업 |

**언제 `depends_on` 체이닝에 의존하지 말아야 하는가**도 미리 구분해야 합니다. 첫째, `depends_on`은 초기 기동(`docker compose up`) 시점의 순서만 제어할 뿐 런타임 중 DB가 재시작되거나 네트워크가 일시 단절되는 상황은 복구해 주지 않습니다. 둘째, 여러 마이크로서비스를 `service_healthy`로 길게 사슬처럼 엮으면 한 서비스의 느린 기동이나 일시 오류가 전체 로컬 스택 기동을 막아 개발 생산성이 떨어집니다. 상주 인프라(DB·브로커)와 1회성 마이그레이션까지만 `depends_on`으로 묶고, 서비스 간 통신과 런타임 복구는 애플리케이션의 커넥션 풀 재시도와 헬스 엔드포인트로 처리하는 편이 맞습니다.

## PostgreSQL과 Redis 헬스체크 정의 기준

`service_healthy`를 쓰려면 먼저 의존 대상 서비스에 신뢰할 수 있는 `healthcheck`를 정의해야 합니다.

- **PostgreSQL**: `pg_isready -U <user> -d <db>`를 사용합니다. `-d`로 실제 대상 데이터베이스를 함께 지정해야 초기 DB 생성이 끝나기 전에 조기 통과하는 상황을 줄일 수 있습니다.
- **Redis**: `redis-cli ping`이 `PONG`을 반환하는지 확인합니다. 비밀번호가 설정된 경우 `redis-cli -a "$REDIS_PASSWORD" ping` 대신 환경변수 `REDISCLI_AUTH`를 넘기면 프로세스 목록에 비밀번호가 노출되지 않습니다.

```yaml
# PostgreSQL / Redis 헬스체크 예시
services:
  postgres:
    image: postgres:17-alpine
    environment:
      POSTGRES_DB: appdb
      POSTGRES_USER: appuser
      POSTGRES_PASSWORD: secret
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U appuser -d appdb"]
      interval: 2s
      timeout: 3s
      retries: 10
      start_period: 5s

  redis:
    image: redis:7-alpine
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 2s
      timeout: 3s
      retries: 5
```

`CMD-SHELL`은 셸을 거쳐 환경변수 치환(`$$POSTGRES_USER` 등)이 필요할 때 쓰고, 고정 인자만 넘길 때는 `CMD` 배열 형식을 써도 됩니다.

헬스체크 타이머 네 가지(`interval`, `timeout`, `retries`, `start_period`)는 Docker Engine의 상태 머신(`starting` → `healthy` 또는 `unhealthy`)을 직접 제어합니다.

- `start_period: 5s` 구간 안에서는 `pg_isready`가 실패해도 실패 횟수(`retries`)에 누적되지 않습니다. 반대로 `start_period`가 끝나기 전이라도 프로브가 한 번 성공하면 즉시 `healthy`로 전환되어 불필요한 대기를 줄입니다.
- `interval: 2s`와 `retries: 10`을 조합하면 `start_period` 이후 최대 20초 동안 연속 실패해야 `unhealthy`로 판정합니다. 초기 `initdb`나 대용량 디스크 복구 시간이 긴 환경에서는 `retries`보다 `start_period`를 넉넉하게 늘려 두는 편이 의도를 명확히 드러냅니다.

## Flyway 1회성 마이그레이션과 3단계 체이닝 실측

DB가 `healthy` 상태가 된 직후에도 스키마 마이그레이션이 끝나기 전에 애플리케이션이 테이블을 조회하면 `relation does not exist` 오류가 발생합니다. Flyway를 별도 1회성 컨테이너로 분리하고, 앱이 `postgres(service_healthy)`와 `flyway(service_completed_successfully)` 둘 다 기다리게 구성했습니다.

```sql
-- sql/V1__init.sql
CREATE TABLE IF NOT EXISTS orders (
    id SERIAL PRIMARY KEY,
    item_name VARCHAR(100) NOT NULL
);
INSERT INTO orders (item_name) VALUES ('sample-order');
```

```yaml
# compose-good.yaml
services:
  postgres:
    image: postgres:17-alpine
    environment:
      POSTGRES_DB: appdb
      POSTGRES_USER: appuser
      POSTGRES_PASSWORD: secret
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U appuser -d appdb"]
      interval: 2s
      timeout: 3s
      retries: 10
      start_period: 5s

  flyway:
    image: flyway/flyway:11-alpine
    depends_on:
      postgres:
        condition: service_healthy
    command:
      - -url=jdbc:postgresql://postgres:5432/appdb
      - -user=appuser
      - -password=secret
      - -connectRetries=5
      - migrate
    volumes:
      - ./sql:/flyway/sql:ro

  app:
    image: postgres:17-alpine
    depends_on:
      postgres:
        condition: service_healthy
      flyway:
        condition: service_completed_successfully
    environment:
      PGPASSWORD: secret
    command: ["psql", "-h", "postgres", "-U", "appuser", "-d", "appdb", "-c", "SELECT id, item_name FROM orders;"]
```

실제 `docker compose up -d`로 기동했을 때의 순서와 결과 로그입니다.

```bash
docker compose -f compose-good.yaml up -d
docker compose -f compose-good.yaml logs flyway
docker compose -f compose-good.yaml logs app
docker compose -f compose-good.yaml ps -a --format 'table {{.Service}}\t{{.State}}\t{{.Status}}'
```

```text
✔ Container w1-2-good-postgres-1 Healthy   5.2s
✔ Container w1-2-good-flyway-1   Exited    6.2s
✔ Container w1-2-good-app-1      Started   6.2s

flyway-1 | Database: jdbc:postgresql://postgres:5432/appdb (PostgreSQL 17.12)
flyway-1 | Migrating schema "public" to version "1 - init"
flyway-1 | Successfully applied 1 migration to schema "public", now at version v1 (execution time 00:00.004s)

app-1    |  id |  item_name
app-1    | ----+--------------
app-1    |   1 | sample-order
app-1    | (1 row)

SERVICE    STATE     STATUS
app        exited    Exited (0) 2 seconds ago
flyway     exited    Exited (0) 2 seconds ago
postgres   running   Up 8 seconds (healthy)
```

`postgres`가 5.2초 시점에 `Healthy`로 전환된 뒤 `flyway`가 1초 만에 `V1__init.sql`을 적용하고 종료 코드 0으로 끝났으며, 그 직후 `app`이 시작되어 `orders` 테이블에서 `sample-order` 행을 오류 없이 읽어 들였습니다.

구성에서 눈에 띄지 않지만 중요한 세부 옵션이 두 가지 있습니다. 첫째, `flyway` 명령에 `-connectRetries=5`를 함께 남겨 두어 `pg_isready` 통과 직후 순간적인 커넥션 거부에도 방어적으로 재시도하게 했고, 마이그레이션 SQL 디렉터리는 `./sql:/flyway/sql:ro`로 읽기 전용 마운트해 컨테이너가 호스트 SQL 파일을 변조하지 못하게 막았습니다. 둘째, 1회성 마이그레이션 서비스에는 `restart: always`를 절대 붙이지 않습니다. SQL 문법 오류나 체크섬 불일치로 Flyway가 0이 아닌 코드로 종료되면 Compose가 즉시 `app` 기동을 멈추고 오류를 드러내야 하기 때문입니다.

## CI와 운영에서 자주 밟는 함정 및 체크리스트

> **주의: CI에서 `--exit-code-from`과 1회성 마이그레이션 컨테이너 충돌**
> CI 스크립트에서 `docker compose up --exit-code-from app`을 실행하면 Compose가 암묵적으로 `--abort-on-container-exit`를 활성화합니다. 이때 1회성 `flyway` 컨테이너가 정상 종료(`exit 0`)하는 순간 Compose가 전체 스택(`postgres` 포함)을 중단시켜 버려, 직후 실행되는 `app`이 `could not translate host name "postgres"` 오류로 실패합니다. 1회성 마이그레이션이 포함된 스택을 CI에서 검증할 때는 `docker compose up -d`로 먼저 띄운 뒤 테스트 컨테이너를 `docker compose run --rm`으로 실행하거나 `docker wait`으로 종료 코드를 회수해야 합니다.
{: .prompt-warning }

추가로 두 가지 경계 조건을 함께 챙겨야 합니다.

- **초기화 중 임시 서버가 `pg_isready`에 응답하는 경계**: PostgreSQL 공식 이미지는 초기 `initdb` 과정에서 임시 서버를 유닉스 소켓으로 잠시 띄웁니다. `pg_isready -h 127.0.0.1 -U appuser -d appdb`처럼 TCP 루프백과 대상 DB를 함께 지정하면 임시 초기화 단계의 조기 통과 가능성을 더 확실히 줄일 수 있습니다.
- **런타임 재연결 보완**: Compose `depends_on`은 초기 기동 순서만 제어하므로, Spring Boot 애플리케이션 자체의 커넥션 풀 설정(HikariCP `initialization-fail-timeout`, `connection-timeout`) 및 재시도 로직과 함께 설계해야 합니다.

Docker Compose 기동 순서를 적용하기 전 아래 네 가지를 점검합니다.

- [ ] PostgreSQL·Redis 같은 상주 인프라의 `healthcheck`에 대상 DB(`-d`)와 TCP 루프백(`-h 127.0.0.1`) 등 실제 준비 상태를 반영하는 명령을 지정했는가?
- [ ] Flyway·Liquibase 같은 1회성 마이그레이션 작업은 `condition: service_completed_successfully`로 연결하고, 앱이 DB와 마이그레이션 완료를 모두 기다리게 구성했는가?
- [ ] CI 파이프라인에서 1회성 컨테이너가 포함된 스택에 `--exit-code-from` 대신 `up -d` + `run --rm` 또는 `docker wait` 패턴을 사용하고 있는가?
- [ ] 런타임 중 DB 재시작이나 일시적 네트워크 단절을 대비해 애플리케이션 커넥션 풀 타임아웃과 재시도 설정을 별도로 갖췄는가?

{% linkpreview "https://docs.docker.com/reference/compose-file/services/#depends_on" %}
{% linkpreview "https://docs.docker.com/compose/how-tos/startup-order/" %}
{% linkpreview "https://www.postgresql.org/docs/current/app-pg-isready.html" %}
