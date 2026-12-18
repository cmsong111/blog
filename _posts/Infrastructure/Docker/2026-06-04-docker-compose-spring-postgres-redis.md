---
title: "Docker Compose를 활용한 로컬 개발 환경 구축 (Spring Boot, PostgreSQL, Redis)"
description: "팀원 간 DB 버전 불일치와 포트 충돌을 줄이기 위해 Docker Compose로 PostgreSQL 17과 Redis 7을 .env·헬스체크 기반으로 표준화하고 Spring Boot 로컬 프로파일과 연동합니다."
date: 2026-06-04 12:00:00 +0900
tags: [docker, docker-compose, spring-boot, postgresql, redis]
alt_url: /en/posts/docker-compose-spring-postgres-redis/
mermaid: true
---

> 팀원마다 로컬에 직접 설치한 PostgreSQL·Redis 버전과 포트가 다르면 SQL 문법 차이나 포트 충돌 때문에 온보딩과 테스트가 계속 어긋납니다. 애플리케이션은 IDE에서 직접 실행해 디버깅 속도를 유지하고, PostgreSQL 17과 Redis 7만 Docker Compose로 격리·표준화하는 구성을 로컬에서 확인했습니다.

> 본 글의 구성과 실행 결과는 Docker Engine `29.9.3`, Docker Compose `v5.7.1`, `postgres:17-alpine` (PostgreSQL `17.12`), `redis:7-alpine` 환경에서 확인했습니다.
{: .prompt-info }

## 로컬 인프라만 컨테이너로 분리하는 아키텍처

로컬 개발 단계에서 Spring Boot 애플리케이션까지 컨테이너 안에 넣어 두면 코드 한 줄을 고칠 때마다 이미지를 다시 빌드해야 해 개발 루프가 느려집니다. 반면 데이터베이스와 캐시만 Docker Compose로 띄우고 애플리케이션은 IntelliJ 같은 호스트 IDE에서 실행하면 **빠른 디버깅·핫 리로드**와 **팀 전체 동일한 DB 버전** 두 가지를 동시에 얻을 수 있습니다.

```mermaid
flowchart TD
    subgraph Host["호스트 머신 (IDE)"]
        App["Spring Boot (localhost:8080)"]
    end
    subgraph Compose["Docker Compose (기본 브리지 네트워크)"]
        PG["PostgreSQL 17<br/>(127.0.0.1:15432 -> 5432)"]
        RD["Redis 7<br/>(127.0.0.1:16379 -> 6379)"]
        V1[("pg_data")]
        V2[("redis_data")]
        PG --- V1
        RD --- V2
    end
    App -->|"JDBC"| PG
    App -->|"Lettuce"| RD
```

포트 매핑은 반드시 `127.0.0.1:${POSTGRES_HOST_PORT:-5432}:5432`처럼 루프백 주소에 바인딩해 같은 Wi-Fi나 사내 망의 다른 기기에서 로컬 개발 DB에 접근하지 못하도록 차단합니다.

## .env.example 분리와 포트 충돌 방지

Git 저장소에는 기본값이 담긴 `.env.example`만 커밋하고, 실제 작업용 `.env`는 `.gitignore`에 추가합니다. 이미 호스트에 5432·6379 포트를 쓰는 다른 프로젝트가 떠 있다면 `.env`에서 호스트 포트만 바꿔 충돌을 피할 수 있습니다.

```ini
# .env.example (Git 커밋 대상)
POSTGRES_HOST_PORT=15432
POSTGRES_DB=app_dev
POSTGRES_USER=app_user
POSTGRES_PASSWORD=local_dev_pw

REDIS_HOST_PORT=16379
REDIS_PASSWORD=local_redis_pw
```

`.env` 파일은 `compose.yaml` 내부의 `${VAR}` 치환에 쓰이며 컨테이너 환경변수로 자동 주입되지 않습니다. `.env`·`env_file`·`environment` 우선순위와 `secrets`의 차이는 [Docker Compose .env·env_file 우선순위와 secrets 주입](/posts/docker-compose-env-precedence-and-secrets/)에서 상세히 다뤘습니다.

## 표준 compose.yaml 구성과 로컬 기동 실측

파일명은 Compose Specification 표준인 `compose.yaml`을 사용하며, `version:` 최상위 키는 생략합니다.

```yaml
# compose.yaml
services:
  postgres:
    image: postgres:17-alpine
    ports:
      - "127.0.0.1:${POSTGRES_HOST_PORT:-5432}:5432"
    environment:
      POSTGRES_DB: ${POSTGRES_DB}
      POSTGRES_USER: ${POSTGRES_USER}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -h 127.0.0.1 -U ${POSTGRES_USER} -d ${POSTGRES_DB}"]
      interval: 2s
      timeout: 3s
      retries: 10
    volumes:
      - pg_data:/var/lib/postgresql/data

  redis:
    image: redis:7-alpine
    ports:
      - "127.0.0.1:${REDIS_HOST_PORT:-6379}:6379"
    command: ["redis-server", "--requirepass", "${REDIS_PASSWORD}", "--appendonly", "yes"]
    healthcheck:
      test: ["CMD-SHELL", "REDISCLI_AUTH=${REDIS_PASSWORD} redis-cli ping | grep -q PONG"]
      interval: 2s
      timeout: 3s
      retries: 5
    volumes:
      - redis_data:/data

volumes:
  pg_data:
  redis_data:
```

`docker compose up -d --wait`를 실행하면 Compose가 두 서비스의 `healthcheck`가 모두 `healthy`가 될 때까지 기다린 뒤 프롬프트를 반환합니다.

```bash
cp .env.example .env
docker compose up -d --wait
docker compose ps --format 'table {{.Service}}\t{{.Status}}\t{{.Ports}}'
docker compose exec -T postgres psql -U app_user -d app_dev -c "SELECT version();"
docker compose exec -T -e REDISCLI_AUTH=local_redis_pw redis redis-cli ping
```

```text
✔ Container w2-04-redis-1    Healthy   2.2s
✔ Container w2-04-postgres-1 Healthy   2.7s

SERVICE    STATUS                   PORTS
postgres   Up 2 seconds (healthy)   127.0.0.1:15432->5432/tcp
redis      Up 2 seconds (healthy)   127.0.0.1:16379->6379/tcp

PostgreSQL 17.12 on aarch64-unknown-linux-musl, compiled by gcc (Alpine 15.2.0) 15.2.0, 64-bit
PONG
```

## Spring Boot application-local.yml 연동

호스트 IDE에서 실행하는 Spring Boot(`local` 프로파일)는 `.env`와 동일한 기본값·환경변수 치환을 사용해 `127.0.0.1` 포트로 접속합니다.

```yaml
# src/main/resources/application-local.yml
spring:
  datasource:
    url: jdbc:postgresql://127.0.0.1:${POSTGRES_HOST_PORT:15432}/${POSTGRES_DB:app_dev}
    username: ${POSTGRES_USER:app_user}
    password: ${POSTGRES_PASSWORD:local_dev_pw}
  data:
    redis:
      host: 127.0.0.1
      port: ${REDIS_HOST_PORT:16379}
      password: ${REDIS_PASSWORD:local_redis_pw}
```

Spring Boot에 `spring-boot-docker-compose` 의존성을 추가하면 앱 기동 시 루트의 `compose.yaml`을 자동 감지해 연결 정보를 주입할 수도 있습니다. 다만 팀에서 여러 프로젝트를 동시에 띄우거나 커스텀 포트(`.env`)를 자주 바꾼다면 위처럼 명시적인 `application-local.yml`을 유지하는 편이 동작 예측에 유리합니다.

반대로 자동화 통합 테스트(JUnit 5)에서는 로컬 상주 Compose 스택을 그대로 공유하면 이전 테스트가 남긴 레코드 때문에 테스트 간 간섭이 생기기 쉽습니다. CI와 통합 테스트 격리가 목적이라면 상주 Compose 대신 Testcontainers(`@ServiceConnection`)로 테스트 실행마다 깨끗한 임시 컨테이너를 띄우는 편이 안전합니다.

## 운영 및 팀 협업 체크리스트

- **루프백(`127.0.0.1`) 바인딩 기본화**: `5432:5432` 대신 `127.0.0.1:15432:5432`로 열어 외부 네트워크 노출을 차단합니다.
- **데이터 초기화 명령 구분**: 단순 종료는 `docker compose down`(볼륨 유지), 스키마·테스트 데이터를 처음부터 초기화할 때만 `docker compose down -v`(볼륨 삭제)를 사용합니다.
- **보조 도구(pgAdmin, Prometheus 등) 분리**: 로컬 스택이 무거워지면 [Docker Compose Profiles와 Override를 활용한 로컬 개발 환경 분리](/posts/docker-compose-profiles-override/)처럼 `profiles`로 선택적 기동을 분리합니다.

## 참고 자료

- [Docker 공식 문서 — Compose File Reference](https://docs.docker.com/reference/compose-file/)
- [Docker 공식 문서 — `docker compose up --wait`](https://docs.docker.com/reference/cli/docker/compose/up/)
- [Spring Boot 공식 문서 — Docker Compose Support](https://docs.spring.io/spring-boot/reference/features/dev-services.html#features.dev-services.docker-compose)
