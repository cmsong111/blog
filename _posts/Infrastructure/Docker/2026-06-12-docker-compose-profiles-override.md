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

프로젝트가 커지면 DB 관리 UI(`pgadmin`), 모니터링(`prometheus`, `grafana`), 로컬 메일 캐처, 메시지 브로커 콘솔 같은 보조 컨테이너가 하나씩 추가됩니다. 이 서비스를 모두 기본 기동 대상에 묶어 두면 백엔드 API 코드만 수정하려는 개발자의 노트북에서도 매번 불필요한 컨테이너가 떠서 메모리와 CPU를 점유합니다. 반대로 개발자마다 포트 충돌을 피하려고 `compose.yaml`의 호스트 포트를 직접 고치기 시작하면, PR마다 의도치 않은 설정 변경이 섞이거나 `git stash`를 반복하는 번거로움이 생깁니다.

Docker Compose는 이 두 가지 문제를 서로 다른 책임으로 분리해 해결합니다.

```mermaid
flowchart TD
    Base["compose.yaml (Git 커밋)<br/>필수 서비스 + profiles 선택 서비스"] --> Merge["docker compose config 병합"]
    Override["compose.override.yaml (.gitignore)<br/>개발자 개인 포트 · 로컬 볼륨"] --> Merge
    Merge --> Run["최종 실행 스택"]
```

- **Profiles (`profiles: [...]`)**: "팀 공용 스택에서 어떤 선택적 서비스 묶음을 켤 것인가"를 Git에 커밋된 `compose.yaml`에서 제어합니다.
- **Override (`compose.override.yaml`)**: "내 로컬 머신에서 포트나 바인드 마운트, 디버그 환경 변수를 어떻게 덮어쓸 것인가"를 `.gitignore` 대상인 개인 파일에서 제어합니다.

역할 경계를 이렇게 나누면 팀 공용 구성은 항상 깔끔하게 유지되고, 각 개발자는 자신의 로컬 환경에 맞는 포트나 마운트 경로만 격리해 관리할 수 있습니다.

## Compose Profiles로 서비스 선별 기동하기

Compose 파일에서 `profiles` 속성이 **없는** 서비스(`postgres`, `redis`)는 프로파일 지정 여부와 관계없이 항상 기본으로 기동됩니다. 반면 `profiles: ["tools"]`나 `profiles: ["monitoring"]`이 붙은 서비스는 해당 프로파일이 명시적으로 활성화될 때만 기동 대상에 포함됩니다. 하나의 서비스에 여러 프로파일을 배열로 부여할 수도 있습니다.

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

주의할 점은 `depends_on` 관계입니다. 기본 서비스가 프로파일이 붙은 서비스에 `depends_on`으로 의존하면, 해당 프로파일 없이 `docker compose up`을 실행할 때 의존 대상을 찾지 못해 오류가 납니다. 따라서 `profiles`는 핵심 런타임(`postgres`, `redis`)이 아니라 관리 UI, 관측 도구, 배치 러너처럼 **핵심 서비스에 단방향으로 의존하는 보조 서비스**에만 적용하는 것이 안전합니다.

## compose.override.yaml로 개인별 포트·설정 덮어쓰기

Docker Compose는 프로젝트 루트에 `compose.yaml`과 `compose.override.yaml`이 함께 있으면 별도 `-f` 플래그 없이도 **자동으로 두 파일을 순서대로 병합**합니다. `compose.override.yaml`을 `.gitignore`에 등록해 두면 팀원 각자가 자신의 포트 충돌을 Git 이력에 남기지 않고 회피할 수 있습니다.

```yaml
# compose.override.yaml (.gitignore 등록)
services:
  postgres:
    ports:
      - "127.0.0.1:25432:5432"
```

병합 규칙은 YAML 필드 타입에 따라 다르게 동작합니다. `image`, `command`, `restart` 같은 단일 값(스칼라)은 나중 파일의 값으로 **교체(replace)**되고, `environment`나 `labels` 같은 맵(mapping)은 키 단위로 **병합(merge)**됩니다. 반면 `ports`, `volumes`, `devices` 같은 시퀀스(배열)는 교체가 아니라 **추가(append)**됩니다. 위 예시에서도 기본 `compose.yaml`의 `postgres`에 `ports`를 비워 두고 `compose.override.yaml`에서만 호스트 포트를 선언했기 때문에 중복 바인딩 없이 `25432` 포트만 깔끔하게 열립니다.

> 주의: `-f compose.yaml`처럼 `-f` 옵션을 수동으로 하나만 지정하는 순간 Compose는 `compose.override.yaml` 자동 병합을 중단합니다. 여러 파일을 명시적으로 합칠 때는 `-f compose.yaml -f compose.override.yaml`처럼 모두 적어야 합니다.
{: .prompt-warning }

## docker compose config로 병합 결과 실측하기

실제로 컨테이너를 띄우기 전에 `docker compose config --services`와 `docker compose config`를 실행하면, 최종적으로 어떤 서비스가 활성화되고 포트·환경 변수가 어떻게 합쳐졌는지 부작용 없이 즉시 검증할 수 있습니다.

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

출력에서 볼 수 있듯 기본 실행에서는 `postgres`와 `redis`만 올라오고, `--profile tools`를 주면 `pgadmin`이 추가되며, `COMPOSE_PROFILES=tools,monitoring`을 넘기면 두 보조 프로파일이 모두 합쳐집니다. `COMPOSE_PROFILES=tools,monitoring`을 로컬 `.env` 파일에 적어 두면 매번 `--profile` 옵션을 타이핑하지 않고도 자주 쓰는 프로파일 조합을 개인 기본값으로 고정할 수 있습니다.

## Profiles·Override와 include 선택 기준

서비스 개수가 10개를 넘어 멀티 서비스·모노레포 단위로 커지면 단일 `compose.yaml`에 프로파일을 계속 쌓는 것보다 `include`로 하위 스택을 파일 단위로 나누는 편이 유지보수에 유리합니다.

| 방식 | 적합한 규모 | 장점 | 한계 |
| :--- | :--- | :--- | :--- |
| **`profiles`** | 단일 프로젝트 내 보조 도구 선택 | 한 파일에서 선택적 기동 제어 | 서비스가 많아지면 단일 파일이 길어짐 |
| **`compose.override.yaml`** | 개발자별 로컬 포트·볼륨 개인화 | Git diff 없이 자동 병합 | `-f` 명시 시 자동 병합 해제, 배열은 추가(append) 동작 |
| **`include`** | 멀티 서비스·모노레포 모듈화 | 하위 디렉터리 상대 경로·`.env` 컨텍스트 보존 | 소규모 단일 앱에는 과한 구조 |

**`profiles`와 `compose.override.yaml`을 쓰지 말아야 하는 경우**도 명확히 구분해야 합니다. 첫째, 스테이징·프로덕션 배포 설정을 `compose.override.yaml`에 의존하는 구성은 위험합니다. 서버에 실수로 로컬용 `compose.override.yaml`이 남아 있으면 `-f` 없이 `docker compose up`을 실행했을 때 개발용 포트나 바인드 마운트가 운영에 그대로 섞여 들어갑니다. 운영 환경은 항상 `docker compose -f compose.yaml -f compose.prod.yaml up -d`처럼 명시적 파일 조합으로 실행해야 합니다. 둘째, 팀별로 독립 배포되는 마이크로서비스가 늘어나 단일 파일이 수백 줄을 넘어가면 `profiles` 대신 `include` 기반 모듈화로 전환하는 편이 낫습니다. 모노레포 모듈화 패턴은 [Docker Compose include로 멀티 서비스와 모노레포 구성 모듈화하기](/posts/docker-compose-include-monorepo-modularization/)에서 실측으로 확인할 수 있습니다.

## 팀 협업 운영 체크리스트

새 프로젝트에 `profiles`와 `compose.override.yaml` 구조를 도입할 때는 아래 네 가지 항목을 팀 규칙으로 맞춰 두는 것이 안전합니다.

- [ ] **`compose.override.yaml`은 `.gitignore`에 추가하고 예시 파일만 커밋**: `compose.override.yaml.example`을 저장소에 남겨 신규 합류자가 복사해 바로 개인화할 수 있게 안내합니다.
- [ ] **`ports`·`volumes` 배열 병합 충돌 방지**: 리스트 필드는 덮어쓰기가 아니라 추가(append)되므로, 기본 `compose.yaml`에 고정 호스트 포트를 박지 말고 `.env` 변수(`${PG_PORT:-5432}:5432`) 또는 `override` 한쪽에서만 관리합니다.
- [ ] **프로파일 서비스까지 빠짐없이 종료**: 선택 프로파일로 띄운 컨테이너를 정리할 때는 `docker compose --profile '*' down`을 사용해 `tools`·`monitoring` 컨테이너가 잔류하지 않게 합니다.
- [ ] **운영 배포 명령에 `-f` 명시 고정**: CI/CD나 운영 스크립트에서는 `docker compose -f compose.yaml -f compose.prod.yaml`처럼 파일을 명시해 의도치 않은 `compose.override.yaml` 자동 병합을 차단합니다.

## 참고 자료

{% linkpreview "https://docs.docker.com/compose/how-tos/profiles/" %}
{% linkpreview "https://docs.docker.com/compose/how-tos/multiple-compose-files/merge/" %}
