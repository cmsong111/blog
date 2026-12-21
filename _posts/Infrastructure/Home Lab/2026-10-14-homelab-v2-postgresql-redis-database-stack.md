---
title: "홈랩 v2를 위한 PostgreSQL·Redis 통합 인프라와 멱등 DB 프로비저닝"
description: "홈랩 인프라 v2 리빌딩의 기초 단계로, 기존 MariaDB에서 PostgreSQL 17(SCRAM-SHA-256)과 Redis 8로 통합 데이터베이스 스택을 전환하고 멱등성을 보장하는 Bash 프로비저닝 스크립트로 개별 서비스 DB를 자동 초기화하는 방법을 다룹니다."
date: 2026-10-14 10:00:00 +0900
tags: [docker-compose, homelab, postgresql, redis, database]
alt_url: /en/posts/homelab-v2-postgresql-redis-database-stack/
mermaid: true
---

> 기존에 개별 컨테이너마다 분산되어 운영되던 데이터베이스를 고성능 PostgreSQL과 Redis 캐시 계층으로 일원화하고, 각 서비스별 격리된 계정과 데이터베이스를 멱등하게 프로비저닝하는 홈랩 v2 코어 데이터베이스 아키텍처를 정리합니다.

---

## 1. 홈랩 v1의 한계와 v2 데이터베이스 재설계 배경

홈서버를 장기간 운영하다 보면 서비스 수가 점차 늘어나면서 데이터베이스 관리 비용이 급격하게 증가합니다. 홈랩 v1에서는 [공용 MariaDB와 Redis 스택](/posts/mariadb-redis-homelab-shared-database-cache/) 하나에 여러 웹 애플리케이션의 테이블을 공용 사용자로 몰아넣거나, 일부 서비스는 자체 내장 SQLite를 사용하여 다음과 같은 문제가 발생했습니다.

1. **권한 격리 부재**: 단일 DB 유저를 여러 컨테이너가 공유하면서 특정 서비스의 설정 오류나 침해가 발생했을 때 다른 서비스 데이터까지 유출될 위험이 있었습니다.
2. **인증 표준 및 확장성 한계**: 최신 셀프 호스팅 도구(LLDAP, Authelia, Gitea, Outline 등)는 PostgreSQL의 `JSONB`, `SCRAM-SHA-256` 암호화 인증, 고도화된 트랜잭션 격리 수준을 기본 권장 사양으로 요구합니다.
3. **재배포 시 수작업 의존**: 서버를 새로 세팅하거나 컨테이너를 재생성할 때마다 각 서비스용 데이터베이스와 계정을 수동 SQL 쿼리로 직접 생성해야 해 휴먼 에러가 빈번했습니다.

이를 해결하기 위해 홈랩 v2에서는 **PostgreSQL + SCRAM-SHA-256** 및 **Redis 8(Alpine)**을 코어 공용 데이터베이스로 표준화하고, 멱등성(Idempotency)을 보장하는 쉘 스크립트를 통해 신규 서비스 추가 시 안전하게 전용 계정과 데이터베이스가 프로비저닝되도록 아키텍처를 개선했습니다.

### 1.1. 홈랩 v1(MariaDB + SQLite) vs v2(PostgreSQL + Redis 통합 스택) 비교

| 비교 항목 | 홈랩 v1 (MariaDB 공용 계정 + 분산 SQLite) | 서비스별 개별 DB 컨테이너 | 홈랩 v2 (PostgreSQL + Redis 통합 + 전용 Role) |
| :--- | :--- | :--- | :--- |
| **메모리·컨테이너 오버헤드** | 낮음 (단일 MariaDB + 파일 기반 SQLite) | 높음 (서비스 수만큼 DB 인스턴스 증식) | 낮음 (PostgreSQL 1 + Redis 1 통합) |
| **권한·장애 격리** | 취약 (공용 계정 유출 시 전 서비스 영향) | 강함 (프로세스·볼륨 완전 분리) | 강함 (서비스별 DB 소유자 Role 격리) |
| **인증 및 최신 앱 호환성** | MariaDB 기본 인증, Outline 등 일부 앱 미지원 | 앱별 요구 엔진 개별 대응 가능 | `SCRAM-SHA-256`, `JSONB`, LLDAP·Authelia·Outline 표준 호환 |
| **백업·재구축 자동화** | SQLite 파일 분산으로 백업 누락 잦음 | 컨테이너별 개별 백업·업그레이드 부담 | `pg_dumpall` 일괄 백업 + `create-databases.sh` 멱등 초기화 |

### 1.2. 언제 단일 PostgreSQL 통합 인스턴스를 쓰지 말아야 하는가

모든 워크로드를 무조건 하나의 PostgreSQL 인스턴스에 합치는 것이 정답은 아닙니다. 서비스마다 요구하는 PostgreSQL 메이저 버전이나 확장 모듈(`pgvector`, `TimescaleDB`, `PostGIS` 등)이 서로 다르거나, 특정 배치 작업의 디스크 I/O가 다른 서비스의 응답 지연으로 번지는 노이지 네이버(Noisy Neighbor)를 엄격히 차단해야 한다면 인스턴스를 분리해야 합니다. 또한 팀 단위로 배포·점검 창구가 다른 프로덕션 환경에서는 서비스별 독립 DB가 안전합니다. 단일 노드 홈랩처럼 메모리 예산이 제한적이고 백업·업그레이드 관리 지점을 줄여야 할 때 서비스별 전용 Role을 분리한 통합 PostgreSQL 스택이 가장 균형 잡힌 선택입니다.

---

## 2. 코어 데이터베이스 네트워크 토폴로지

보안을 위해 데이터베이스 포트를 호스트의 공인 IP나 모든 인터페이스(`0.0.0.0`)에 개방하지 않고, 호스트 내부 관리 IP 또는 사설 도커 브릿지 네트워크(`database_network`)를 통해서만 통신하도록 격리합니다.

```mermaid
flowchart TD
    subgraph Host["호스트 인프라 (Docker Host)"]
        subgraph NetDB["격리 네트워크: database_network (external)"]
            PG["PostgreSQL (latest)<br/>SCRAM-SHA-256 / Port 5432"]
            RD["Redis (8-alpine)<br/>AOF Enabled / Port 6379"]
        end

        subgraph Script["프로비저닝 자동화"]
            Shell["create-databases.sh<br/>(docker exec psql)"]
        end

        subgraph Consumers["애플리케이션 컨테이너"]
            Auth["Authelia (DB: authelia)"]
            LL["LLDAP (DB: lldap)"]
            Git["Gitea (DB: gitea)"]
            Wiki["Outline (DB: outline)"]
        end
    end

    Shell -->|"SQL 멱등 실행"| PG
    Auth -->|"전용 계정 접속"| PG
    Auth -->|"세션 저장"| RD
    LL -->|"전용 계정 접속"| PG
    Git -->|"전용 계정 접속"| PG
    Wiki -->|"전용 계정 접속"| PG
    Wiki -->|"캐시 및 큐"| RD
```

- **외부 격리 네트워크(`database_network`)**: 사전에 `docker network create database_network`로 수동 생성하여, 데이터베이스 스택이 재시작되더라도 컨테이너 간의 DNS 해석과 연결이 유지됩니다.
- **최소 권한의 법칙**: LLDAP, Authelia, Gitea, Outline은 오직 자신에게 할당된 데이터베이스의 소유권(Owner)만 가지며 다른 서비스의 DB에는 접근할 수 없습니다.

---

## 3. Docker Compose 스택 정의

데이터베이스 스택의 `docker-compose.yaml` 파일입니다. 환경 변수는 `.env` 파일로 분리하고, 변수 미지정 시 즉시 에러가 발생하도록 `:?required` 검증 문법을 적용했습니다.

```yaml
# database/docker-compose.yaml
name: database

services:
  postgres:
    image: postgres:latest
    container_name: postgres
    restart: unless-stopped
    environment:
      TZ: Asia/Seoul
      POSTGRES_USER: ${POSTGRES_USER:?required}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:?required}
      POSTGRES_DB: ${POSTGRES_DB:-postgres}
      POSTGRES_INITDB_ARGS: "--auth-host=scram-sha-256"
    ports:
      # 호스트의 바인딩 IP를 명시하여 무분별한 외부 노출 차단
      - "${SERVER_IP:?required}:5432:5432"
    volumes:
      - postgres_data:/var/lib/postgresql/data
    networks:
      - database_network
    healthcheck:
      test:
        - CMD-SHELL
        - 'pg_isready -U "$$POSTGRES_USER" -d "$$POSTGRES_DB"'
      interval: 10s
      timeout: 5s
      retries: 5
      start_period: 30s

  redis:
    image: redis:8-alpine
    container_name: redis
    restart: unless-stopped
    environment:
      TZ: Asia/Seoul
    command:
      - redis-server
      - --appendonly
      - "yes"
    ports:
      - "${SERVER_IP:?required}:6379:6379"
    volumes:
      - redis_data:/data
    networks:
      - database_network
    healthcheck:
      test:
        - CMD
        - redis-cli
        - ping
      interval: 10s
      timeout: 5s
      retries: 5
      start_period: 20s

volumes:
  postgres_data:
  redis_data:

networks:
  database_network:
    external: true
```

### 핵심 설정 분석
1. `POSTGRES_INITDB_ARGS: "--auth-host=scram-sha-256"`: 기본 MD5 인증 대신 안전한 솔트 기반 해시 인증(SCRAM-SHA-256)을 강제하여 무차별 대입 공격 및 스니핑을 방어합니다.
2. `redis-server --appendonly yes`: 인메모리 휘발 방지를 위해 AOF(Append Only File)를 활성화하여 세션 데이터와 캐시 상태를 디스크에 실시간 기록합니다.
3. `healthcheck`: 각 컨테이너가 정상적으로 요청을 받을 수 있는 상태인지 검증하여, 다른 스택(`depends_on`)에서 준비 상태를 신뢰할 수 있게 합니다.

---

## 4. 멱등성을 보장하는 데이터베이스 자동 프로비저닝 스크립트

PostgreSQL 기본 컨테이너는 최초 초기화 시 단 하나의 데이터베이스와 사용자만 생성합니다. 여러 서비스가 공용 인스턴스를 공유하려면 컨테이너 기동 후 각 애플리케이션용 사용자와 데이터베이스를 추가해야 합니다.

아래는 `database/scripts/create-databases.sh` 스크립트로, 대상 사용자나 데이터베이스가 이미 존재하는지 카탈로그(`pg_roles`, `pg_database`)를 검사한 후 안전하게 생성(`\gexec`)합니다.

```bash
#!/usr/bin/env bash
# database/scripts/create-databases.sh
set -euo pipefail

# 스크립트 위치 기준으로 database 디렉터리로 이동
cd "$(dirname "$0")/.."

# .env 환경변수 로드
set -a
source .env
set +a

# 프로비저닝 대상 DB 및 사용자 목록
DB_NAMES=(lldap authelia gitea outline)
DB_USERS=(lldap_user authelia_user gitea_user outline_user)
DB_PASS_VARS=(
  LLDAP_DB_PASSWORD
  AUTHELIA_DB_PASSWORD
  GITEA_DB_PASSWORD
  OUTLINE_DB_PASSWORD
)

for i in "${!DB_NAMES[@]}"; do
  db="${DB_NAMES[$i]}"
  user="${DB_USERS[$i]}"
  pass_var="${DB_PASS_VARS[$i]}"
  password="${!pass_var:?Missing $pass_var}"

  echo "==> Creating/checking: $db (User: $user)"

  docker exec \
    -e PGPASSWORD="$POSTGRES_PASSWORD" \
    -e TARGET_DB="$db" \
    -e TARGET_USER="$user" \
    -e TARGET_PASSWORD="$password" \
    postgres sh -c '
      psql -X -v ON_ERROR_STOP=1 \
        -U "$POSTGRES_USER" -d postgres \
        -v db="$TARGET_DB" \
        -v dbuser="$TARGET_USER" \
        -v dbpass="$TARGET_PASSWORD" <<'"'"'SQL'"'"'
SELECT format(
  '"'"'CREATE ROLE %I LOGIN PASSWORD %L'"'"',
  :'"'"'dbuser'"'"', :'"'"'dbpass'"'"'
)
WHERE NOT EXISTS (
  SELECT 1 FROM pg_roles WHERE rolname = :'"'"'dbuser'"'"'
)
\gexec

SELECT format(
  '"'"'CREATE DATABASE %I OWNER %I'"'"',
  :'"'"'db'"'"', :'"'"'dbuser'"'"'
)
WHERE NOT EXISTS (
  SELECT 1 FROM pg_database WHERE datname = :'"'"'db'"'"'
)
\gexec
SQL
    '
done

echo "==> All application databases are ready."
```

### `\gexec` 메타 명령어를 활용한 멱등성 처리 원리
일반 SQL DDL 문법에는 `CREATE ROLE IF NOT EXISTS`나 `CREATE DATABASE IF NOT EXISTS`가 지원되지 않습니다. 따라서 시스템 카탈로그(`pg_roles`, `pg_database`)를 먼저 조회해 대상이 없을 때만 `format()` 함수로 DDL 문자열을 생성하고, `psql`의 `\gexec` 메타 명령어로 이전 쿼리가 반환한 문자열을 즉시 실행하는 방식을 채택했습니다. `format()`에서 `%I`(식별자 이스케이프)와 `%L`(문자열 리터럴 이스케이프)을 사용하면 비밀번호에 특수문자가 포함되어도 SQL 인젝션이나 따옴표 깨짐 없이 안전하게 처리됩니다. 이미 역할과 데이터베이스가 존재하면 `SELECT` 결과가 0행이 되어 `\gexec`가 아무 작업도 수행하지 않으므로 스크립트를 몇 번이고 반복 실행해도 중복 에러가 발생하지 않습니다.

---

## 5. 실행 및 정상 프로비저닝 검증

외부 네트워크를 먼저 생성하고 컨테이너를 기동한 뒤 프로비저닝 스크립트를 실행합니다.

```bash
# 1. 공용 데이터베이스 네트워크 생성
docker network create database_network

# 2. 데이터베이스 스택 기동
docker compose up -d

# 3. 헬스체크 정상 통과 확인
docker compose ps

# 4. DB 자동 프로비저닝 스크립트 실행
chmod +x scripts/create-databases.sh
./scripts/create-databases.sh
```

실행 후 생성된 데이터베이스와 소유자를 확인합니다:

```bash
docker exec -it postgres psql -U postgres -c "\l"
```

출력 결과에서 `lldap`, `authelia`, `gitea`, `outline` 데이터베이스가 각각의 소유자(`lldap_user`, `authelia_user`, `gitea_user`, `outline_user`)로 격리 생성된 것을 확인할 수 있습니다. 이어서 `./scripts/create-databases.sh`를 한 번 더 실행했을 때 오류 없이 종료 코드 `0`으로 끝나면 멱등성까지 검증된 것입니다.

---

## 6. 운영 함정 및 마무리 체크리스트

통합 데이터베이스 스택을 장기 운영할 때는 업그레이드와 인증 변경 시 발생하는 실무 함정을 미리 막아 두어야 합니다.

> **운영 함정 주의:** 예제 `docker-compose.yaml`에서는 간결함을 위해 `postgres:latest`를 표기했지만, 실제 운영 중 새 메이저 버전(예: 17 → 18)이 배포되면 기존 `PG_VERSION` 데이터 디렉터리와 호환되지 않아 컨테이너가 기동에 실패합니다. 실제 운영 환경에서는 `postgres:17`처럼 메이저 버전을 고정하고 `pg_dumpall` 또는 `pg_upgrade` 절차를 거쳐 계획적으로 업그레이드해야 합니다. 또한 `create-databases.sh`는 이미 존재하는 Role을 건너뛰므로 `.env`에서 비밀번호를 바꿨을 때는 `ALTER ROLE <user> WITH PASSWORD '...'`를 별도로 실행해야 하며, 여러 서비스가 기본 `max_connections = 100`을 공유하므로 각 앱의 커넥션 풀 상한을 보수적으로(예: 앱당 5~10개) 제한하는 편이 안전합니다. `SERVER_IP`가 LAN 내 다른 기기에서 접근 가능하다면 Redis에도 `--requirepass`를 추가하거나 호스트 `ports:` 바인딩 자체를 제거하는 것을 권장합니다.
{: .prompt-warning }

서비스 연결 전 아래 4가지 항목을 최종 점검합니다.

- [ ] **외부 네트워크 사전 생성 및 인증 강화**: `database_network`를 외부 브릿지 네트워크로 생성하고, `POSTGRES_INITDB_ARGS`에 `--auth-host=scram-sha-256`이 적용되었는가?
- [ ] **메이저 버전 고정 및 포트 노출 제한**: 운영 파일에서 `postgres` 이미지의 메이저 버전을 고정하고, `5432`·`6379` 포트를 사설 `SERVER_IP`에만 바인딩(또는 미노출)했는가?
- [ ] **멱등 프로비저닝 반복 검증**: `./scripts/create-databases.sh`를 연속 2회 실행했을 때 오류 없이 통과하고 `\l` 출력에서 각 DB 소유자가 정확히 분리되었는가?
- [ ] **오프호스트 백업 계획**: 단일 통합 인스턴스 장애에 대비해 `pg_dumpall` 정기 백업과 Redis AOF 볼륨 백업 경로를 서버 외부에 확보했는가?

코어 영속성 계층이 준비되었다면, 다음 단계로 홈랩 계정을 중앙에서 통합 관리하는 [LLDAP 경량 디렉터리 서비스 구축](/posts/lldap-lightweight-directory-service-homelab/)을 연결할 수 있습니다.

### 참고 자료

{% linkpreview "https://www.postgresql.org/docs/current/app-psql.html" %}

{% linkpreview "https://redis.io/docs/latest/operate/oss_and_stack/management/persistence/" %}
