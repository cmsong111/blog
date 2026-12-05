---
title: "Docker Compose include로 멀티 서비스와 모노레포 구성 모듈화하기"
description: "Docker Compose include로 모노레포 하위 파일의 상대 경로와 .env 치환을 보존하고, Compose v5.7.1 기준 서비스명 중복 병합 규칙과 path 배열 오버라이드, -f·extends 비교까지 실측 결과로 정리합니다."
date: 2026-10-03 09:00:00 +0900
tags: [docker-compose, monorepo, configuration, dx]
alt_url: /en/posts/docker-compose-include-monorepo-modularization/
mermaid: true
---

> 모노레포에서 `docker compose -f`로 하위 디렉터리의 Compose 파일을 병합하면 `build.context`, `env_file`, 바인드 마운트 경로가 모두 루트 기준으로 해석되어 설정이나 빌드가 깨집니다. 최상위 `include`를 사용하면 각 하위 파일의 디렉터리와 `.env` 치환을 유지한 채 단일 프로젝트 네트워크로 묶을 수 있으며, Docker Compose v5.7.1 기준 서비스명 중복 시 오류 대신 조용히 병합되는 우선순위까지 확인해야 안전합니다.

> 본 글의 모든 설정과 실행 결과는 `macOS (ARM64)`, `Docker Engine 29.9.3`, `Docker Compose v5.7.1` 환경에서 실제 로컬 컨테이너(`postgres:16-alpine`, `alpine:3.21` 기반 커스텀 API, `nginx:1.27-alpine`)를 띄워 검증했습니다. 원격 Git/OCI 기반 `include`와 중첩 `include`는 이번 검증 범위에서 제외했습니다.
{: .prompt-info }

---

## `-f` 다중 파일 병합에서 상대 경로가 깨지는 이유

서비스와 인프라가 늘어나면 모노레포에서 각 팀이나 도메인 디렉터리 아래에 자체 `compose.yaml`을 두고 관리하게 됩니다. 다음과 같이 `infra/`와 `services/api/`가 각각의 `Dockerfile`, `.env`, `init.sql`을 가진 구조를 가정해 보겠습니다.

```text
monorepo-shop/
├── compose.yaml                       # 루트 진입점 (name: monorepo-shop)
├── infra/
│   ├── compose.yaml                   # db (postgres:16-alpine) + ./init.sql + named volume
│   ├── init.sql                       # products 테이블 및 초기 시드 2건
│   └── observability/
│       └── compose.yaml               # metrics (nginx:1.27-alpine, profiles: [monitoring])
└── services/
    └── api/
        ├── compose.yaml               # api (build: ., env_file: .env, ${API_PORT:-18639})
        ├── compose.override.yaml      # path 배열 오버라이드용
        ├── Dockerfile                 # alpine:3.21 + psql + busybox httpd
        ├── .env                       # API_PORT=18630, APP_ENV=local, API_BANNER=monorepo-api-v1
        └── www/cgi-bin/products       # DB 조회 결과를 text/plain으로 반환
```

이 구조에서 가장 먼저 떠올리는 방법은 루트에서 `-f` 옵션을 나열해 병합하는 것입니다. 그러나 실제로 `docker compose config`를 실행하면 첫 단계부터 실패합니다.

```bash
$ docker compose -f compose.yaml -f infra/compose.yaml -f services/api/compose.yaml config
env file /tmp/compose-include-lab/.env not found: stat /tmp/compose-include-lab/.env: no such file or directory
# EXIT=1
```

Docker Compose의 `-f` 병합은 **첫 번째 `-f` 파일이 위치한 디렉터리(또는 `--project-directory`)를 전체 프로젝트의 기준 경로로 고정**합니다. 따라서 `services/api/compose.yaml`에 적은 `env_file: .env`와 `build.context: .`, `infra/compose.yaml`의 `./init.sql`이 각 하위 폴더가 아니라 모노레포 루트를 가리키게 됩니다.

루트에 빈 `.env`를 만들어 `config` 검사를 우회하더라도 근본 원인은 그대로 남습니다. `config` 출력을 보면 `build.context`가 루트(`/tmp/compose-include-lab`)로, `init.sql` 마운트 소스가 `/tmp/compose-include-lab/init.sql`로 풀려 버립니다. 이어서 빌드를 시도하면 루트에서 `Dockerfile`을 찾지 못해 곧바로 중단됩니다.

```bash
$ touch .env
$ docker compose -f compose.yaml -f infra/compose.yaml -f services/api/compose.yaml build
failed to solve: failed to read dockerfile: open Dockerfile: no such file or directory
# EXIT=1
```

`--project-directory` 옵션을 주더라도 프로젝트 전체에 단 하나의 디렉터리만 지정할 수 있으므로, `infra/`와 `services/api/`처럼 서로 다른 하위 폴더의 상대 경로를 동시에 살릴 수는 없습니다.

---

## `include`로 하위 모듈의 경로와 `.env` 컨텍스트 보존하기

최상위 `include` 키워드는 `-f`와 처리 단계 자체가 다릅니다. Compose 엔진은 `include`에 나열된 각 항목을 **독립된 서브 프로젝트로 먼저 파싱**합니다. 이때 각 파일은 자신의 디렉터리를 기본 `project_directory`로 삼아 `build.context`, 상대 바인드 마운트, `env_file`, 그리고 해당 디렉터리의 `.env` 변수 치환을 모두 완료합니다. 그다음 해석이 끝난 서비스·볼륨·네트워크 모델을 루트 프로젝트(`monorepo-shop`)로 합칩니다.

```mermaid
flowchart TD
    Root["루트 compose.yaml"]
    SubInfra["infra/compose.yaml<br/>기준: infra/"]
    SubApi["services/api/compose.yaml<br/>기준: services/api/ + .env"]
    SubObs["observability/compose.yaml<br/>profile: monitoring"]
    Merged["monorepo-shop 통합 모델<br/>공유 네트워크 default"]

    Root --> SubInfra
    Root --> SubApi
    Root --> SubObs
    SubInfra --> Merged
    SubApi --> Merged
    SubObs --> Merged
```

### 하위 모듈과 루트 `compose.yaml` 구성

하위 파일들은 다른 모듈의 경로를 신경 쓰지 않고 자기 디렉터리 기준으로만 작성합니다. DB 초기화 시드 마운트와 헬스체크 조건은 [Docker Compose initdb.d 시드 데이터 초기화와 Compose Watch 적용](/posts/docker-compose-seed-data-watch/) 및 [Docker Compose depends_on과 healthcheck를 활용한 서비스 기동 순서 제어](/posts/docker-compose-depends-on-healthy/)에서 다룬 패턴을 그대로 적용합니다.

```yaml
# infra/compose.yaml
services:
  db:
    image: postgres:16-alpine
    environment:
      POSTGRES_DB: shop
      POSTGRES_USER: shop_user
      POSTGRES_PASSWORD: shop_dev_password
    volumes:
      - db-data:/var/lib/postgresql/data
      - ./init.sql:/docker-entrypoint-initdb.d/init.sql:ro
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U shop_user -d shop"]
      interval: 3s
      timeout: 3s
      retries: 10

volumes:
  db-data:
```

`services/api/compose.yaml`은 자기 폴더의 `Dockerfile`과 `.env`를 그대로 참조하고, `infra/compose.yaml`에 정의된 `db` 서비스를 `depends_on`으로 연결합니다.

```yaml
# services/api/compose.yaml
services:
  api:
    build:
      context: .
      dockerfile: Dockerfile
    env_file:
      - .env
    environment:
      DB_HOST: db
      DB_NAME: shop
      DB_USER: shop_user
      DB_PASSWORD: shop_dev_password
    ports:
      - "${API_PORT:-18639}:8080"
    depends_on:
      db:
        condition: service_healthy
```

```dotenv
# services/api/.env
API_PORT=18630
APP_ENV=local
API_BANNER=monorepo-api-v1
```

이제 루트 `compose.yaml`에서 단축 문자열 형태로 하위 파일을 연결합니다.

```yaml
# compose.yaml (단축형)
name: monorepo-shop

include:
  - infra/compose.yaml
  - infra/observability/compose.yaml
  - services/api/compose.yaml
```

특정 모듈의 기준 디렉터리나 변수 치환용 `.env` 파일을 별도로 바꾸고 싶다면 장문 객체형(`path`, `project_directory`, `env_file`)을 사용합니다.

```yaml
# compose.yaml (장문 객체형)
name: monorepo-shop

include:
  - infra/compose.yaml
  - path: services/api/compose.yaml
    project_directory: services/api
    env_file: services/api/.env.local
```

> 장문 객체의 `include.env_file`은 해당 하위 Compose 파일의 **YAML 변수 치환(`${API_PORT}` 등)에만 적용**됩니다. 실제 실험에서 `services/api/.env.local`에 `API_PORT=18635`를 두고 `docker compose config`를 확인했을 때 호스트 게시 포트는 `published: "18635"`로 바뀌었지만, 컨테이너 내부로 주입되는 `services.api.env_file: .env`의 `API_PORT` 값은 기존 `18630`이 그대로 유지되었습니다.
{: .prompt-info }

### 단일 프로젝트 네트워크 공유 실측

단축형 루트 `compose.yaml`로 스택을 기동한 뒤, API 호출과 네트워크 구성을 확인했습니다.

```bash
$ docker compose up -d --build --wait
$ docker compose ps
NAME                  IMAGE                COMMAND                  SERVICE   CREATED          STATUS                    PORTS
monorepo-shop-api-1   monorepo-shop-api    "httpd -f -p 8080 -h…"   api       1 second ago     Up Less than a second     0.0.0.0:18630->8080/tcp, [::]:18630->8080/tcp
monorepo-shop-db-1    postgres:16-alpine   "docker-entrypoint.s…"   db        14 seconds ago   Up 13 seconds (healthy)   5432/tcp

$ curl -i -sS http://localhost:18630/cgi-bin/products
HTTP/1.1 200 OK
Content-Type: text/plain

banner=monorepo-api-v1 env=local
1,Mechanical Keyboard,149000
2,USB-C Hub,59000

$ docker network inspect monorepo-shop_default --format '{{range .Containers}}{{.Name}} ({{.IPv4Address}}){{"\n"}}{{end}}'
monorepo-shop-db-1 (172.29.0.2/16)
monorepo-shop-api-1 (172.29.0.3/16)
```

별도의 `external` 네트워크를 선언하지 않았는데도 `db`와 `api`가 `monorepo-shop_default` 브리지 네트워크에 함께 붙었습니다. `services/api/.env`의 `API_PORT=18630` 치환, `infra/init.sql` 시드 적재, `api → db` 서비스명 통신이 모두 한 번에 통과했습니다.

---

## Compose v5.7.1의 이름 중복 병합 규칙과 안전한 오버라이드 패턴

### 서비스명 중복 시 오류 대신 조용히 병합되는 동작

초기 Compose v2.20 시절 문서나 소개 글에서는 루트와 `include` 파일, 또는 두 `include` 파일 사이에 같은 서비스명이 있으면 충돌 오류가 발생한다고 설명하는 경우가 많습니다. 그러나 **Docker Compose v5.7.1에서 직접 검증해 본 결과, 서비스명이 중복되어도 오류가 나지 않고 종료 코드 0으로 병합**되었습니다.

세 가지 중복 시나리오를 `docker compose config`로 대조한 우선순위는 다음과 같습니다.

1. **루트 `compose.yaml` 또는 루트 `compose.override.yaml` vs `include` 하위 파일**: 루트 측 정의가 항상 우선해 `API_BANNER` 같은 필드를 덮어씁니다.
2. **서로 다른 두 `include` 항목에 같은 서비스명(`worker`)이 중복된 경우**: **먼저 선언된 `include` 항목이 우선**합니다. 앞선 항목의 `image: alpine:3.21`과 `WHO: from-inc-a`가 유지되고, 뒤선 항목의 충돌 필드(`image: nginx:1.27-alpine`, `WHO: from-inc-b`)는 경고 없이 무시됩니다. 반면 겹치지 않는 환경변수(`ONLY_A`, `ONLY_B`)는 합쳐집니다.

즉 Compose v5.7.1의 실제 필드 결정 순서는 `루트 / compose.override.yaml > 앞선 include 항목 > 뒤선 include 항목`입니다.

> **주의**: `-f` 병합은 뒤 파일이 앞 파일을 덮어쓰지만, 별도 `include` 항목 간 중복은 반대로 **앞선 항목이 우선하고 뒤선 항목의 충돌 필드가 경고 없이 무시**됩니다. 팀별 하위 파일에서 `worker`나 `redis`처럼 흔한 서비스명이 우연히 겹치면 의도치 않은 이미지나 환경변수가 섞일 수 있으므로, 모듈별 서비스명 네이밍 규칙을 정해 두고 `docker compose config`로 병합 결과를 반드시 확인해야 합니다.
{: .prompt-warning }

### 의도적 오버라이드를 위한 `path: [base, override]` 배열

하위 모듈의 설정을 의도적으로 덮어써야 한다면, 같은 서비스명을 다른 `include` 항목에 중복 선언하지 말고 **단일 `include` 객체의 `path` 배열**을 사용합니다.

```yaml
# services/api/compose.override.yaml
services:
  api:
    environment:
      API_BANNER: monorepo-api-override
    ports:
      - "18632:8080"
```

```yaml
# compose.yaml
name: monorepo-shop

include:
  - infra/compose.yaml
  - path:
      - services/api/compose.yaml
      - services/api/compose.override.yaml
```

`path` 배열 내부는 `-f`와 동일하게 **뒤 파일이 앞 파일을 덮어쓰는 방향**으로 병합됩니다. 단, `environment` 같은 맵 필드는 키 단위로 갱신되고 `ports` 같은 리스트 필드는 기존 값(`18630`) 뒤에 새 값(`18632`)이 누적됩니다.

```bash
$ docker compose up -d --wait
$ curl -sS http://localhost:18632/cgi-bin/products
banner=monorepo-api-override env=local
1,Mechanical Keyboard,149000
2,USB-C Hub,59000
```

### `include`와 `profiles` 조합으로 선택 기동하기

모노레포의 모든 모듈을 매번 띄울 필요는 없습니다. [Docker Compose Profiles와 Override를 활용한 로컬 개발 환경 분리](/posts/docker-compose-profiles-override/)에서 소개한 `profiles`를 하위 모듈에 선언하면 `include`와 자연스럽게 결합됩니다.

```yaml
# infra/observability/compose.yaml
services:
  metrics:
    image: nginx:1.27-alpine
    profiles:
      - monitoring
    ports:
      - "18631:80"
```

기본 `docker compose up -d`에서는 `api`와 `db` 두 컨테이너만 올라오고, `--profile monitoring`을 붙였을 때만 `metrics`가 같은 `monorepo-shop_default` 네트워크에 합류합니다.

```bash
$ docker compose --profile monitoring up -d --wait
$ docker compose --profile monitoring ps --format "table {{.Name}}\t{{.Service}}\t{{.Status}}\t{{.Ports}}"
NAME                      SERVICE   STATUS                        PORTS
monorepo-shop-api-1       api       Up 1 second                   0.0.0.0:18630->8080/tcp, [::]:18630->8080/tcp
monorepo-shop-db-1        db        Up About a minute (healthy)   5432/tcp
monorepo-shop-metrics-1   metrics   Up Less than a second         0.0.0.0:18631->80/tcp, [::]:18631->80/tcp

$ docker compose exec metrics wget -qO- http://api:8080/cgi-bin/products
banner=monorepo-api-v1 env=local
1,Mechanical Keyboard,149000
2,USB-C Hub,59000
```

`metrics` 컨테이너 안에서 `http://api:8080`으로 바로 접근해 DB 시드 2건을 받아오는 것을 확인할 수 있습니다.

---

## `-f`, `extends`, `include` 비교와 도입 기준

Compose에서 설정을 재사용하는 세 가지 방식은 겉보기에 비슷하지만 재사용 단위와 경로·리소스 처리 방식이 분명히 다릅니다.

| 비교 항목 | `-f` 다중 파일 병합 | `extends` (서비스 상속) | `include` (서브 프로젝트 포함) |
| :--- | :--- | :--- | :--- |
| **재사용 단위** | 같은 프로젝트의 설정 레이어 | **단일 서비스** 템플릿 | **독립 서브 프로젝트 전체** (서비스·볼륨·네트워크·시크릿) |
| **상대 경로 해석 기준** | **첫 번째 `-f` 파일**의 디렉터리 | `extends.file`이 위치한 디렉터리 | **각 `include` 파일의 `project_directory`** |
| **하위 `.env` 변수 치환** | 미적용 (루트 `.env`만 사용) | **미적용** (기본값 폴백) | **자동 적용** (`env_file:`로 교체 가능) |
| **최상위 `volumes`·`networks`** | 병합됨 | **미포함** (루트에 수동 재선언 필수) | **자동 병합** (단일 프로젝트 기본 네트워크 공유) |
| **오버라이드 방향** | 뒤 `-f` 파일 우선 | 호출한 서비스 정의 우선 | `루트/compose.override.yaml > 앞선 include > 뒤선 include` (`path` 배열 내부는 뒤 파일 우선) |
| **권장 사용처** | 같은 폴더의 환경별 분기(`compose.prod.yaml`) | 공통 로깅·리소스 제한·헬스체크 템플릿 | 모노레포·멀티 팀의 도메인/인프라별 모듈 조합 |

실제로 Compose v5.7.1에서 `extends`로 `infra/compose.yaml`의 `db`와 `services/api/compose.yaml`의 `api`를 가져와 보니, `build.context`와 `./init.sql`, `env_file`, `depends_on`은 보존되었지만 두 가지 결정적인 제약이 드러났습니다.

1. **최상위 `volumes`를 가져오지 못함**: 루트에 `volumes: db-data:`를 다시 적지 않으면 `config` 단계에서 `service "db" refers to undefined volume db-data: invalid compose project`(종료 코드 1)로 실패합니다.
2. **하위 디렉터리 `.env` 치환 누락**: 볼륨을 루트에 수동으로 재선언해 `config`를 통과시켜도, `services/api/.env`의 `API_PORT=18630`이 치환되지 않고 기본값인 `18639`로 폴백했습니다.

### 언제 `include`를 쓰지 말아야 하는가

`include`는 모노레포 모듈화에 강력하지만 모든 분리에 만능은 아닙니다.

- **같은 디렉터리의 환경별 오버라이드**: `compose.yaml` 위에 `compose.prod.yaml`이나 개인용 `compose.override.yaml`을 덧씌우는 용도라면 `-f`와 기본 오버라이드 파일이 훨씬 단순합니다.
- **여러 서비스에 공통 속성만 주입할 때**: 로깅 드라이버, 메모리 제한, 공통 헬스체크 옵션처럼 서비스 템플릿만 공유한다면 `extends`나 YAML 앵커(`x-common`)가 더 적합합니다.
- **버전 통제가 안 되는 구형 Docker 환경**: 팀원이나 CI 러너에 Compose v2.20 미만 버전이 섞여 있다면 `include` 자체가 파싱되지 않으므로 먼저 Compose 버전을 통일해야 합니다.

---

## 운영 함정과 적용 전 점검 항목

모노레포에 `include`를 도입할 때 현장에서 자주 헷갈리는 지점을 점검 목록으로 정리합니다.

- **서비스명 중복 여부 사전 검증**: Compose v5.7.1에서는 두 `include` 항목에 같은 서비스명이 있어도 오류가 나지 않고 앞선 항목이 조용히 우선합니다. `docker compose config --services`와 `docker compose config`로 의도한 이미지·환경변수가 최종 모델에 반영됐는지 확인합니다.
- **`include.env_file`과 `services.*.env_file` 구분**: 전자는 Compose YAML 파싱 시점의 `${VAR}` 치환용이고, 후자는 컨테이너 실행 시점의 환경변수 주입용입니다. 둘의 역할을 혼동하면 호스트 포트와 컨테이너 내부 환경변수가 어긋납니다.
- **`path: [base, override]`의 리스트 필드 누적 주의**: `environment` 맵은 같은 키를 덮어쓰지만, `ports`나 `volumes` 같은 리스트 필드는 기존 항목에 추가됩니다. 기존 포트를 완전히 교체하려면 `!override` 태그나 변수 치환 방식을 검토해야 합니다.
- **실습·로컬 리소스 정리 습관**: `profiles`를 포함한 스택을 내릴 때는 `docker compose --profile monitoring down -v`처럼 프로파일을 함께 넘겨야 선택 기동된 컨테이너까지 깔끔하게 정리됩니다.

---

## 참고 자료

{% linkpreview "https://docs.docker.com/compose/how-tos/multiple-compose-files/include/" %}

{% linkpreview "https://docs.docker.com/reference/compose-file/include/" %}
