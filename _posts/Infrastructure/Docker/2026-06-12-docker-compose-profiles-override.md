---
title: "Docker Compose Profiles와 Override를 활용한 로컬 개발 환경 분리"
description: "Compose profiles로 선택적 보조 서비스를 분리하고 compose.override.yaml로 개인별 포트·설정을 덮어쓰는 구조를 docker compose config 실측으로 검증합니다."
date: 2026-06-12 12:00:00 +0900
tags: [docker-compose, configuration, dx]
alt_url: /en/posts/docker-compose-profiles-override/
mermaid: true
---

> 로컬 `compose.yaml`에 PostgreSQL과 Redis 외에 pgAdmin, Prometheus, Grafana까지 모두 넣어 두면 `docker compose up` 한 번에 수 GB의 메모리가 소비됩니다. `profiles`로 선택적 서비스를 분리하고 `compose.override.yaml`로 개발자별 포트를 개인화하는 병합 동작을 로컬에서 직접 확인했습니다.

> 본 글의 `docker compose config` 병합 결과는 Docker Engine `29.9.3`, Docker Compose `v5.7.1` 환경에서 확인했습니다.
{: .prompt-info }

## 단일 compose.yaml의 비대화와 역할 분담 전략

프로젝트가 커지면 DB 관리 UI(`pgadmin`), 모니터링(`prometheus`), 로컬 메일 캐처 같은 보조 컨테이너가 하나씩 추가됩니다. 모든 서비스를 기본 기동 대상에 두면 평소 백엔드 API만 고치는 개발자의 노트북 리소스가 낭비되고, 반대로 개인 포트 수정 때문에 `compose.yaml`에 Git diff가 계속 섞입니다.

Docker Compose는 이 두 문제를 서로 다른 기능으로 깔끔하게 분리합니다.

```mermaid
flowchart LR
    Base["compose.yaml (Git 커밋)<br/>필수 서비스 + profiles 선택 서비스"] --> Merge["docker compose config 병합"]
    Override["compose.override.yaml (.gitignore)<br/>개발자 개인 포트 · 로컬 볼륨"] --> Merge
    Merge --> Run["최종 실행 스택"]
```

- **Profiles (`profiles: [...]`)**: "어떤 서비스 묶음을 켤 것인가"를 팀 공용 파일(`compose.yaml`)에서 제어합니다.
- **Override (`compose.override.yaml`)**: "내 로컬에서 포트나 바인드 마운트를 어떻게 덮어쓸 것인가"를 개인 파일(`.gitignore` 대상)에서 제어합니다.

## Compose Profiles로 서비스 선별 기동하기

`profiles` 속성이 **없는** 서비스(`postgres`, `redis`)는 항상 기본으로 기동됩니다. 반면 `profiles: ["tools"]`나 `profiles: ["monitoring"]`이 지정된 서비스는 해당 프로파일을 명시적으로 켤 때만 기동됩니다.

```yaml
# compose.yaml (Git 커밋 대상)
services:
  postgres:
    image: postgres:17-alpine
    environment:
      POSTGRES_PASSWORD: secret

  redis:
    image: redis:7-alpine

  pgadmin:
    image: dpage/pgadmin4:latest
    profiles: ["tools"]
    ports:
      - "127.0.0.1:5050:80"

  prometheus:
    image: prom/prometheus:latest
    profiles: ["monitoring"]
    ports:
      - "127.0.0.1:9090:9090"
```

## compose.override.yaml로 개인별 포트·설정 덮어쓰기

Docker Compose는 프로젝트 루트에 `compose.yaml`과 `compose.override.yaml`이 함께 있으면 별도 `-f` 플래그 없이도 **자동으로 두 파일을 순서대로 병합**합니다. `compose.override.yaml`을 `.gitignore`에 넣어 두면 Git 충돌 없이 개인 포트를 바꿀 수 있습니다.

```yaml
# compose.override.yaml (.gitignore 등록)
services:
  postgres:
    ports:
      - "127.0.0.1:25432:5432"
```

> 주의: `-f compose.yaml`처럼 `-f` 옵션을 수동으로 하나만 지정하는 순간 Compose는 `compose.override.yaml` 자동 병합을 중단합니다. 여러 파일을 명시적으로 합칠 때는 `-f compose.yaml -f compose.override.yaml`처럼 모두 적어야 합니다.
{: .prompt-warning }

## docker compose config로 병합 결과 실측하기

실제로 컨테이너를 띄우기 전에 `docker compose config --services`와 `docker compose config`로 프로파일 필터링과 포트 병합이 의도대로 적용되었는지 검증했습니다.

```bash
# 1) 기본 프로파일 없음
docker compose config --services

# 2) tools 프로파일 추가
docker compose --profile tools config --services

# 3) 환경변수 COMPOSE_PROFILES로 복수 프로파일 활성화
COMPOSE_PROFILES=tools,monitoring docker compose config --services

# 4) compose.override.yaml의 포트 병합 결과 확인
docker compose config | grep -A 6 'published:'
```

```text
# 1) 기본 (프로파일 없음)
postgres
redis

# 2) --profile tools
pgadmin
postgres
redis

# 3) COMPOSE_PROFILES=tools,monitoring
postgres
prometheus
redis
pgadmin

# 4) override 병합 결과
        published: "25432"
```

`COMPOSE_PROFILES=tools,monitoring`을 로컬 `.env` 파일에 적어 두면 매번 `--profile` 옵션을 타이핑하지 않고도 원하는 프로파일 조합을 기본값으로 고정할 수 있습니다.

## Profiles·Override와 include 선택 기준

서비스 개수가 10개를 넘어 멀티 서비스·모노레포 단위로 커지면 단일 `compose.yaml`에 프로파일을 계속 쌓는 것보다 `include`로 하위 스택을 파일 단위로 나누는 편이 유지보수에 유리합니다.

| 방식 | 적합한 규모 | 장점 | 한계 |
| :--- | :--- | :--- | :--- |
| **`profiles`** | 단일 프로젝트 내 보조 도구 선택 | 한 파일에서 선택적 기동 제어 | 서비스가 많아지면 단일 파일이 길어짐 |
| **`compose.override.yaml`** | 개발자별 로컬 포트·볼륨 개인화 | Git diff 없이 자동 병합 | `-f` 명시 시 자동 병합 해제 주의 |
| **`include`** | 멀티 서비스·모노레포 모듈화 | 하위 디렉터리 상대 경로·`.env` 컨텍스트 보존 | 소규모 단일 앱에는 과한 구조 |

모노레포 모듈화 패턴은 [Docker Compose include로 멀티 서비스와 모노레포 구성 모듈화하기](/posts/docker-compose-include-monorepo-modularization/)에서 실측으로 확인할 수 있습니다.

## 팀 협업 운영 체크리스트

- **`compose.override.yaml`은 `.gitignore`에 추가하고 `compose.override.yaml.example`만 커밋**: 신규 입사자가 예시를 복사해 개인화하도록 유도합니다.
- **배열 병합 동작 이해**: `ports`와 `volumes` 같은 리스트 필드는 덮어쓰기가 아니라 **추가(append)**됩니다. 기본 `compose.yaml`에 `5432:5432`가 이미 들어 있다면 `override`에 `25432:5432`를 적을 때 두 포트가 동시에 열리므로, 포트 바인딩은 `.env` 변수 치환 또는 `override` 한쪽에서만 관리합니다.
- **`down` 시 `--profile '*'` 주의**: 특정 프로파일로 띄운 컨테이너를 정리할 때 `docker compose --profile '*' down`을 써야 프로파일이 지정된 컨테이너까지 빠짐없이 종료됩니다.

## 참고 자료

- [Docker 공식 문서 — Using profiles with Compose](https://docs.docker.com/compose/how-tos/profiles/)
- [Docker 공식 문서 — Merge Compose files (`compose.override.yaml`)](https://docs.docker.com/compose/how-tos/multiple-compose-files/merge/)
