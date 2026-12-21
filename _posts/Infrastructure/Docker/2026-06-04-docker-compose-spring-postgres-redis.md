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

백엔드 팀에 신규 인원이 합류하거나 여러 프로젝트를 동시에 오갈 때 가장 먼저 시간을 잡아먹는 지점은 로컬 데이터베이스 설치입니다. 누군가는 Homebrew로 PostgreSQL 15를 깔아 두고, 다른 팀원은 PostgreSQL 17을 쓰며, Redis 비밀번호나 영속화 옵션도 제각각이면 같은 마이그레이션 스크립트와 쿼리가 특정 노트북에서만 실패합니다. 여기에 두 개 이상의 서비스가 기본 포트(`5432`, `6379`)를 서로 점유하면서 포트 충돌까지 겹치기 쉽습니다.

그렇다고 로컬 개발 단계에서 Spring Boot 애플리케이션까지 컨테이너 안에 넣어 두면 코드 한 줄을 고칠 때마다 이미지를 다시 빌드하고 컨테이너를 재기동해야 해 개발 루프가 크게 느려집니다. 반면 데이터베이스와 캐시만 Docker Compose로 띄우고 애플리케이션은 IntelliJ 같은 호스트 IDE에서 실행하는 하이브리드 구조를 쓰면 **네이티브 IDE 브레이크포인트·핫 리로드 속도**와 **팀 전체 동일한 DB·캐시 버전** 두 가지를 동시에 얻을 수 있습니다.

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
        PG -.-> V1
        RD -.-> V2
    end
    App -->|"JDBC"| PG
    App -->|"Lettuce"| RD
```

이 구성에서 핵심은 두 가지입니다. 첫째, 포트 매핑은 반드시 `127.0.0.1:${POSTGRES_HOST_PORT:-5432}:5432`처럼 루프백 주소에 바인딩해 카페 Wi-Fi나 사내 공용 망의 다른 기기에서 로컬 개발 DB에 접근하지 못하도록 차단합니다. 둘째, 데이터는 컨테이너 내부 파일시스템이 아니라 명명된 볼륨(`pg_data`, `redis_data`)에 분리해 컨테이너 이미지를 업그레이드하거나 재생성해도 개발용 시드 데이터가 유지되게 합니다.

## .env.example 분리와 포트 충돌 방지

Git 저장소에는 기본값이 담긴 `.env.example`만 커밋하고, 실제 작업용 `.env`는 `.gitignore`에 추가합니다. 이미 호스트에 `5432`·`6379` 포트를 쓰는 다른 프로젝트가 떠 있다면 `compose.yaml`을 건드리지 않고 로컬 `.env`에서 호스트 포트만 바꿔 충돌을 피할 수 있습니다.

```ini
# .env.example (Git 커밋 대상)
POSTGRES_HOST_PORT=15432
POSTGRES_DB=app_dev
POSTGRES_USER=app_user
POSTGRES_PASSWORD=local_dev_pw

REDIS_HOST_PORT=16379
REDIS_PASSWORD=local_redis_pw
```

`.env` 파일은 `compose.yaml` 내부의 `${VAR}` 치환에 쓰이며 컨테이너 환경변수로 자동 주입되지 않습니다. 따라서 컨테이너 안에서 써야 하는 `POSTGRES_DB`, `POSTGRES_USER`, `POSTGRES_PASSWORD`는 `compose.yaml`의 `environment:` 블록에 명시적으로 전달해야 합니다. `.env`·`env_file`·`environment` 우선순위와 `secrets`의 차이는 [Docker Compose .env·env_file 우선순위와 secrets 주입](/posts/docker-compose-env-precedence-and-secrets/)에서 상세히 다뤘습니다.

> 주의: 공식 `postgres` 이미지는 데이터 디렉터리(`/var/lib/postgresql/data`)가 비어 있는 **최초 초기화 시점**에만 `POSTGRES_USER`, `POSTGRES_PASSWORD`, `POSTGRES_DB` 환경변수를 읽어 역할과 데이터베이스를 생성합니다. 이미 `pg_data` 볼륨이 만들어진 뒤에 `.env`의 비밀번호나 계정명을 바꿔 `docker compose up -d`를 다시 실행해도 기존 볼륨의 비밀번호는 바뀌지 않으므로, 자격 증명을 변경했다면 `docker compose down -v`로 볼륨을 초기화하거나 `ALTER USER`로 직접 갱신해야 합니다.
{: .prompt-warning }

## 표준 compose.yaml 구성과 로컬 기동 실측

파일명은 Compose Specification 표준인 `compose.yaml`을 사용하며, 더 이상 필요 없는 `version:` 최상위 키는 생략합니다. 두 서비스 모두 헬스체크를 넣어 두면 컨테이너 프로세스가 뜬 직후 아직 소켓을 열지 못한 상태에서 Spring Boot가 먼저 접속해 `Connection refused`를 내는 상황을 막을 수 있습니다.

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

Redis 헬스체크에서 `-a ${REDIS_PASSWORD}` 대신 `REDISCLI_AUTH=${REDIS_PASSWORD}` 환경변수를 사용한 이유는 CLI 인자에 비밀번호를 넘길 때 출력되는 경고 메시지와 프로세스 목록(`ps`) 노출을 피하기 위해서입니다. 또한 `--appendonly yes` 옵션을 켜 두어 로컬 작업 중 컨테이너를 재시작해도 캐시·세션 테스트 데이터가 `redis_data` 볼륨에 유지되도록 했습니다.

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

출력에서 두 컨테이너 모두 `127.0.0.1` 루프백에만 바인딩되었고, 3초 이내에 `healthy` 상태에 도달해 실제 SQL 쿼리와 Redis `PING` 명령을 정상 처리한 것을 확인할 수 있습니다.

## Spring Boot application-local.yml 연동과 대안 비교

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

Spring Boot에 `spring-boot-docker-compose` 의존성을 추가하면 앱 기동 시 루트의 `compose.yaml`을 자동 감지해 연결 정보를 주입할 수도 있습니다. 다만 팀에서 여러 프로젝트를 동시에 띄우거나 커스텀 포트(`.env`)를 자주 바꾼다면 위처럼 명시적인 `application-local.yml`을 유지하는 편이 어떤 포트로 붙는지 추적하기 쉽습니다.

로컬 개발용 상주 Compose 스택이 항상 최선은 아닙니다. 목적에 따라 로컬 Compose, Testcontainers, 원격 공유 Dev DB를 구분해 선택해야 합니다.

| 비교 항목 | 로컬 Docker Compose (상주 스택) | Testcontainers (`@ServiceConnection`) | 원격 공유 Dev DB |
| :--- | :--- | :--- | :--- |
| **적합한 용도** | 일상적인 로컬 기능 개발 · API 수동 확인 | JUnit 5 자동화 통합 테스트 · CI 파이프라인 | 대용량 마스킹 데이터셋 조회 · 다수 팀 공용 연동 |
| **데이터 격리 수준** | 개발자별 격리 (단, 테스트 간 잔존 데이터 주의) | **테스트 실행마다 완전 초기화** (랜덤 포트) | 여러 개발자가 같은 스키마·레코드 공유 (간섭 발생) |
| **오프라인 작업 및 속도** | 오프라인 가능 · 한 번 띄우면 즉시 접속 | 오프라인 가능 · 테스트마다 컨테이너 기동 비용 발생 | 네트워크/VPN 필수 · 초기 설치 불필요 |
| **운영·관리 부담** | `.env`·`compose.yaml`을 Git으로 간단히 관리 | 테스트 코드·Docker 데몬만 필요 | 별도 인프라 비용 및 계정·방화벽 관리 필요 |

다음 상황에서는 로컬 상주 Compose 스택 대신 다른 방식을 선택합니다.

- **자동화 통합 테스트(JUnit 5)와 CI 실행**: 로컬 상주 Compose DB를 테스트가 그대로 공유하면 이전 테스트가 남긴 레코드나 락 때문에 순서 의존적 실패(Flaky Test)가 생깁니다. 통합 테스트 격리가 목적이라면 Testcontainers로 실행마다 깨끗한 임시 컨테이너를 띄우는 편이 안전합니다.
- **수십 GB 규모의 익명화 데이터가 필요한 쿼리 튜닝**: 노트북 디스크와 메모리에 올리기 어려운 대용량 데이터셋을 다뤄야 한다면 원격 개발·스테이징 DB를 읽기 전용으로 연결하는 편이 현실적입니다.
- **컨테이너 내부 네트워크·JVM 메모리 제한 자체를 검증할 때**: 호스트 IDE에서 앱을 띄우면 `localhost` 통신만 검증되므로, 배포 전 최종 통합 검증에는 앱까지 컨테이너에 올려 Compose 브리지 통신과 리소스 제한을 확인해야 합니다.

## 운영 및 팀 협업 체크리스트

팀 저장소에 로컬 Compose 환경을 도입하기 전 아래 네 가지를 점검합니다.

- [ ] 모든 호스트 포트 매핑을 `5432:5432`가 아닌 `127.0.0.1:${POSTGRES_HOST_PORT:-5432}:5432` 형태로 루프백에 바인딩해 외부 네트워크 노출을 차단했는가?
- [ ] `.env.example`만 Git에 커밋하고 `.env`는 `.gitignore`에 등록해 개인 포트·계정 변경이 저장소에 섞이지 않도록 했는가?
- [ ] 일상 종료는 `docker compose down`(볼륨 유지), 스키마·자격 증명 초기화가 필요할 때만 `docker compose down -v`(볼륨 삭제)를 사용하도록 팀 README에 명시했는가?
- [ ] pgAdmin, Redis Insight, Prometheus 같은 보조 도구가 늘어나면 [Docker Compose Profiles와 Override를 활용한 로컬 개발 환경 분리](/posts/docker-compose-profiles-override/)처럼 `profiles`로 분리해 기본 기동 속도를 유지하고 있는가?

## 참고 자료

{% linkpreview "https://docs.docker.com/reference/compose-file/" %}
{% linkpreview "https://docs.docker.com/reference/cli/docker/compose/up/" %}
{% linkpreview "https://docs.spring.io/spring-boot/reference/features/dev-services.html#features.dev-services.docker-compose" %}
