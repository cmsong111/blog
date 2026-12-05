---
title: "Docker Compose .env·env_file 우선순위와 secrets 주입"
description: "Docker Compose에서 .env, env_file, environment의 2단계 우선순위와 치환 문법을 확인하고, secrets와 _FILE 패턴으로 평문 노출을 막는 방법과 한계를 정리합니다."
date: 2026-10-01 09:00:00 +0900
tags: [docker-compose, docker, configuration, security]
alt_url: /en/posts/docker-compose-env-precedence-and-secrets/
mermaid: true
---

> 프로젝트 루트의 `.env` 파일은 `compose.yaml` 변수 치환에만 쓰이며 컨테이너 환경변수로 자동 주입되지 않습니다. Docker Engine 29.9.3과 Docker Compose v5.7.1에서 `.env`·`env_file`·`environment`의 2단계 우선순위와 `secrets`의 `*_FILE` 주입 방식, 그리고 비-Swarm 환경의 바인드 마운트 한계를 직접 확인했습니다.

> 이 글의 모든 예제와 출력은 `Docker Engine 29.9.3`, `Docker Compose v5.7.1` 환경에서 `alpine:3.21`과 `postgres:16-alpine` 컨테이너를 직접 띄워 확인한 결과입니다. 예제에 사용한 `LabOnly_PgPass_2026!`은 실험용 더미 값이며 실제 자격 증명이 아닙니다.
{: .prompt-info }

---

## .env 파일이 컨테이너로 들어가지 않는 이유

Docker Compose 프로젝트를 처음 구성할 때 가장 자주 겪는 혼란 중 하나는 `.env` 파일의 역할입니다. 프로젝트 루트에 `.env` 파일을 만들어 `ONLY_IN_DOTENV=from_dotenv`를 적어 두고 `docker compose up -d`를 실행해도, 컨테이너 안에서 `env`를 조회하면 해당 변수가 보이지 않습니다.

원인은 Docker Compose가 환경변수를 **YAML 치환 단계**와 **컨테이너 주입 단계**로 나누어 처리하기 때문입니다. 프로젝트 루트의 `.env` 파일은 `compose.yaml` 안의 `${VAR}` 표현식을 채워 넣는 **치환 소스**일 뿐, 컨테이너 프로세스의 환경변수로 자동 복사되지 않습니다.

```mermaid
flowchart TD
    S1["1단계: YAML 치환\n셸 > --env-file > .env"] --> Y["compose.yaml 해석"]
    Y --> S2["2단계: 컨테이너 주입\nenvironment > env_file"]
    IMG["이미지 Dockerfile ENV"] --> S2
    S2 --> C["컨테이너 프로세스 env"]
```

실제 동작을 최소 예제로 확인해 보았습니다. 같은 디렉터리에 `.env`와 `compose.yaml`을 두고, `.env`에 정의한 두 변수 중 `SHARED_VAR`만 `environment:`에서 참조했습니다.

```env
# .env
ONLY_IN_DOTENV=from_dotenv
SHARED_VAR=from_dotenv
```

```yaml
# compose.yaml
name: env-secrets-lab

services:
  app:
    image: alpine:3.21
    command: ["sleep", "300"]
    environment:
      - SHARED_VAR=${SHARED_VAR}
```

컨테이너를 실행한 뒤 내부 환경변수를 확인하면 `compose.yaml`에서 명시적으로 참조한 `SHARED_VAR`만 존재합니다.

```bash
docker compose up -d
docker compose exec -T app env | sort
```

```text
HOME=/root
HOSTNAME=dc2a87c52947
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
SHARED_VAR=from_dotenv
```

`ONLY_IN_DOTENV`를 직접 조회하면 출력 없이 종료 코드 `1`을 반환합니다. `.env` 파일의 모든 키를 컨테이너 환경변수로 넘기고 싶다면 서비스 정의에 `env_file: .env`를 명시해야 합니다.

---

## 2단계 5계층 환경변수 우선순위 실측

실무에서는 호스트 셸 환경변수, `--env-file` 옵션, 루트 `.env`, `compose.yaml`의 `environment`, 여러 개의 `env_file`, 그리고 이미지 내부 `Dockerfile ENV`가 한 프로젝트에 동시에 섞입니다. 어느 값이 최종 승자가 되는지 5개 변수를 계층별로 배치해 직접 검증했습니다.

```dockerfile
# Dockerfile
FROM alpine:3.21
ENV APP_MODE=from_image \
    DB_HOST=from_image \
    LOG_LEVEL=from_image \
    IMAGE_ONLY=from_image \
    ENV_FILE_ORDER=from_image
CMD ["sleep", "300"]
```

```env
# base.env
APP_MODE=from_env_file_1
DB_HOST=from_env_file_1
LOG_LEVEL=from_env_file_1
ENV_FILE_ORDER=from_env_file_1

# override.env
LOG_LEVEL=from_env_file_2
ENV_FILE_ORDER=from_env_file_2

# .env
APP_MODE=from_dotenv
DB_HOST=from_dotenv
LOG_LEVEL=from_dotenv

# custom.env (--env-file 테스트용)
APP_MODE=from_custom_env_file
DB_HOST=from_custom_env_file
```

```yaml
# compose.yaml
name: env-secrets-lab

services:
  app:
    build: .
    env_file:
      - ./base.env
      - ./override.env
    environment:
      APP_MODE: ${APP_MODE}
      DB_HOST: from_environment

  app-list:
    build: .
    env_file:
      - ./base.env
      - ./override.env
    environment:
      - APP_MODE
      - DB_HOST=from_environment_list
```

세 가지 방식(기본 실행, `--env-file custom.env`, 셸 환경변수 `APP_MODE=from_shell` 추가)으로 기동해 `docker compose exec -T app env` 결과를 대조했습니다.

| 변수명 | 기본 실행 승자 | `--env-file custom.env` 승자 | `APP_MODE=from_shell` 승자 | 결정 계층 |
| :--- | :--- | :--- | :--- | :--- |
| `IMAGE_ONLY` | `from_image` | `from_image` | `from_image` | Dockerfile `ENV` |
| `ENV_FILE_ORDER` | `from_env_file_2` | `from_env_file_2` | `from_env_file_2` | `env_file` (뒤 파일 우선) |
| `LOG_LEVEL` | `from_env_file_2` | `from_env_file_2` | `from_env_file_2` | `env_file` (`.env` 미참조) |
| `DB_HOST` | `from_environment` | `from_environment` | `from_environment` | `environment` 리터럴 |
| `APP_MODE` | `from_dotenv` | `from_custom_env_file` | `from_shell` | 치환 소스 (`셸 > --env-file > .env`) |

```bash
APP_MODE=from_shell docker compose --env-file custom.env up -d
APP_MODE=from_shell docker compose --env-file custom.env exec -T app env \
  | grep -E '^(APP_MODE|DB_HOST|LOG_LEVEL|IMAGE_ONLY|ENV_FILE_ORDER)=' | sort
```

```text
APP_MODE=from_shell
DB_HOST=from_environment
ENV_FILE_ORDER=from_env_file_2
IMAGE_ONLY=from_image
LOG_LEVEL=from_env_file_2
```

이 결과에서 실무적으로 꼭 짚어야 할 세 가지 규칙이 드러납니다.

1. **YAML 치환 우선순위**: `셸 환경변수 > --env-file > 프로젝트 루트 .env` 순으로 값이 결정됩니다. `--env-file`을 넘기면 프로젝트 루트의 `.env`를 대체합니다.
2. **컨테이너 주입 우선순위**: `environment > env_file(목록 뒤쪽 파일 우선) > Dockerfile ENV` 순으로 덮어씌워집니다. `environment`에서 맵 문법(`APP_MODE: ${APP_MODE}`)을 쓰든 리스트 패스스루 문법(`- APP_MODE`)을 쓰든 `app-list`에서도 동일한 우선순위로 동작했습니다.
3. **`.env` 미참조 키 함정**: `.env`에 `LOG_LEVEL=from_dotenv`가 있어도 `compose.yaml`의 `environment:`에서 `${LOG_LEVEL}`을 참조하지 않으면 `override.env`의 `from_env_file_2`를 덮어쓰지 못합니다.

실행 전 최종 병합 결과를 미리 확인하려면 [Docker Compose Profiles와 Override를 활용한 로컬 개발 환경 분리](/posts/docker-compose-profiles-override/)에서도 다룬 `docker compose config`를 사용합니다. 단, `docker compose config`는 `compose.yaml`과 `env_file` 병합 결과만 렌더링하며 이미지 내부 `Dockerfile ENV`(`IMAGE_ONLY`)는 출력하지 않는다는 점을 기억해야 합니다.

---

## 변수 치환 문법과 필수 값 검증

`compose.yaml`에서 `${VAR}` 치환을 쓸 때 기본값과 필수값 검증 문법을 구분하지 않으면 빈 문자열(`""`)이 그대로 컨테이너에 들어가 장애로 이어집니다. `:-`, `-`, `:?` 세 가지 문법을 `docker compose config`로 비교했습니다.

```yaml
# compose-default.yaml
services:
  app:
    image: alpine:3.21
    command: ["sleep", "60"]
    environment:
      COLON_DASH: ${OPT_VAR:-default_when_unset_or_empty}
      PLAIN_DASH: ${OPT_VAR-default_only_when_unset}
```

```yaml
# compose-required.yaml
services:
  app:
    image: alpine:3.21
    command: ["sleep", "60"]
    environment:
      API_KEY: ${API_KEY:?API_KEY must be set and non-empty}
```

| 문법 | 변수 미설정 시 결과 | 빈 문자열(`VAR=""`) 시 결과 | 용도 |
| :--- | :--- | :--- | :--- |
| `${VAR:-default}` | `default` | `default` | 기본 포트·로그 레벨 등 빈 값도 기본값으로 대체 |
| `${VAR-default}` | `default` | `""` (빈 문자열 유지) | 의도적으로 빈 문자열을 넘겨야 하는 옵션 |
| `${VAR:?메시지}` | 오류 종료 (`exit 1`) | 오류 종료 (`exit 1`) | API 키·필수 URL 누락 시 기동 전 즉시 차단 |

`OPT_VAR=""`를 넘겨 확인하면 `COLON_DASH`는 `default_when_unset_or_empty`로 채워지지만 `PLAIN_DASH`는 `""`가 유지됩니다. `compose-required.yaml`에서 `API_KEY`를 비우거나 설정하지 않으면 컨테이너가 생성되기 전에 Compose가 즉시 실패합니다.

```bash
docker compose -f compose-required.yaml config
```

```text
error while interpolating services.app.environment.API_KEY: required variable API_KEY is missing a value: API_KEY must be set and non-empty
```

필수 설정이 빠진 채로 컨테이너가 띄워졌다가 런타임에 `NullPointerException`이나 인증 실패를 내는 대신, `${VAR:?메시지}`로 설정 해석 단계에서 빠르게 실패시키는 편이 안전합니다.

---

## secrets와 _FILE 패턴으로 평문 노출 줄이기

데이터베이스 비밀번호나 JWT 서명 키를 `environment:`로 넘기면 편리하지만, 컨테이너 메타데이터에 평문이 그대로 남습니다. `docker compose config`, `docker inspect`, 모니터링 에이전트, 장애 분석용 컨테이너 덤프 어디에서든 비밀번호가 노출될 수 있습니다.

공식 PostgreSQL·MySQL·MariaDB·WordPress 이미지는 `POSTGRES_PASSWORD` 대신 파일 경로를 받는 `POSTGRES_PASSWORD_FILE` 패턴을 지원합니다. Compose의 최상위 `secrets:` 블록과 조합해 `db-insecure`(환경변수 방식)와 `db-secure`(시크릿 파일 방식)를 나란히 띄워 비교했습니다.

```bash
mkdir -p secrets
printf '%s' 'LabOnly_PgPass_2026!' > ./secrets/db_password.txt
chmod 600 ./secrets/db_password.txt
```

```yaml
# compose.yaml
name: env-secrets-lab

services:
  db-insecure:
    image: postgres:16-alpine
    environment:
      POSTGRES_USER: appuser
      POSTGRES_DB: appdb
      POSTGRES_PASSWORD: LabOnly_PgPass_2026!

  db-secure:
    image: postgres:16-alpine
    environment:
      POSTGRES_USER: appuser
      POSTGRES_DB: appdb
      POSTGRES_PASSWORD_FILE: /run/secrets/db_password
    secrets:
      - db_password

secrets:
  db_password:
    file: ./secrets/db_password.txt
```

두 컨테이너의 `Config.Env`를 `docker inspect`로 확인하면 차이가 분명하게 드러납니다.

```bash
# db-insecure: 평문 비밀번호가 그대로 노출됨
docker inspect env-secrets-lab-db-insecure-1 \
  --format '{{range .Config.Env}}{{println .}}{{end}}' | grep -E '^POSTGRES_' | sort
```

```text
POSTGRES_DB=appdb
POSTGRES_PASSWORD=LabOnly_PgPass_2026!
POSTGRES_USER=appuser
```

```bash
# db-secure: 파일 경로만 보이고 평문 비밀번호는 존재하지 않음
docker inspect env-secrets-lab-db-secure-1 \
  --format '{{range .Config.Env}}{{println .}}{{end}}' | grep -E '^POSTGRES_' | sort
```

```text
POSTGRES_DB=appdb
POSTGRES_PASSWORD_FILE=/run/secrets/db_password
POSTGRES_USER=appuser
```

컨테이너 내부 `/run/secrets/`를 확인하면 `db_password` 파일이 `0600`(`-rw-------`) 권한으로 마운트되어 있으며, 쓰기를 시도하면 `Read-only file system` 오류로 차단됩니다.

```bash
docker compose exec -T db-secure ls -la /run/secrets/
```

```text
total 16
drwxr-xr-x    2 root     root          4096 Dec  5 05:46 .
drwxr-xr-x    2 root     root          4096 Dec  5 05:46 ..
-rw-------    1 root     root            20 Dec  5 05:46 db_password
```

실제 DB 비밀번호가 정상 적용되었는지 확인하기 위해 Compose 네트워크를 경유해 `psql`로 접속했습니다. 올바른 비밀번호는 정상 인증(`exit 0`)되고, 오답 비밀번호는 `FATAL: password authentication failed`(종료 코드 `2`)로 거부됩니다.

```bash
# 올바른 비밀번호 -> exit code 0
docker compose run --rm --no-deps -e PGPASSWORD="$(cat ./secrets/db_password.txt)" db-secure \
  psql -h db-secure -U appuser -d appdb -tAc "SELECT current_user, current_database();"
# appuser|appdb

# 잘못된 비밀번호 -> exit code 2
docker compose run --rm --no-deps -e PGPASSWORD="WrongPassword!" db-secure \
  psql -h db-secure -U appuser -d appdb -tAc "SELECT 1;"
# psql: error: connection to server at "db-secure" (172.30.0.2), port 5432 failed: FATAL:  password authentication failed for user "appuser"
```

> `postgres:16-alpine` 컨테이너 내부에서 `psql -h 127.0.0.1`로 테스트하면 기본 `pg_hba.conf`의 로컬 `trust` 규칙 때문에 잘못된 비밀번호로도 접속이 통과합니다. 비밀번호 인증 검증은 반드시 별도 컨테이너에서 Compose 네트워크(`-h db-secure`)를 경유해 확인해야 합니다.
{: .prompt-warning }

---

## 비-Swarm Compose secrets의 한계와 선택 기준

`secrets:`라는 이름만 보면 Docker Swarm이나 Kubernetes처럼 암호화된 메모리 저장소(`tmpfs`)로 주입된다고 오해하기 쉽습니다. 하지만 단독(비-Swarm) Docker Compose에서 파일 기반 `secrets:`는 **호스트 파일의 읽기 전용 바인드 마운트**로 구현됩니다.

실제 `db-secure` 컨테이너의 마운트 메타데이터를 확인하면 `Type`이 `bind`, `RW`가 `false`입니다.

```bash
docker inspect env-secrets-lab-db-secure-1 --format '{{json .Mounts}}'
```

```json
[
  {
    "Type": "bind",
    "Source": "/tmp/compose-env-lab/exp3-secrets/secrets/db_password.txt",
    "Destination": "/run/secrets/db_password",
    "Mode": "",
    "RW": false,
    "Propagation": "rprivate"
  }
]
```

`/proc/mounts`에서도 `tmpfs`가 아닌 호스트 파일 바인드 마운트(`ro`)로 잡힙니다(macOS Docker Desktop에서는 VirtioFS `fakeowner`, 네이티브 Linux에서는 호스트 파일시스템 바인드 마운트로 표시됩니다). 즉 단독 Compose `secrets`는 컨테이너 `Config.Env` 노출과 실수로 환경변수를 로깅하는 사고를 막아 주지만, **호스트 디스크에 평문 파일이 남는 문제 자체를 해결하지는 못합니다.**

상황에 따라 어떤 방식을 고르고 언제 피해야 하는지 정리하면 다음과 같습니다.

| 주입 방식 | 주요 용도 | `docker inspect` 평문 노출 | 언제 쓰지 말아야 하는가 |
| :--- | :--- | :---: | :--- |
| `.env` (치환 전용) | 이미지 태그, 포트, 프로젝트 공통 변수 | 치환 후 `environment`에 들어가면 노출 | 컨테이너 내부로 자동 주입되길 기대하는 경우 |
| `env_file` | 다수의 비민감 앱 설정(로컬·스테이징 분리) | 노출됨 | 비밀번호·토큰 등 자격 증명 저장 |
| `environment` | 서비스별 고정 옵션, 소수 키 오버라이드 | 노출됨 | 팀 저장소에 커밋하는 `compose.yaml`에 민감값 직접 기재 |
| `secrets` + `*_FILE` | DB 비밀번호, API 키, 인증서 파일 | 미노출 (`/run/secrets/` 경로만 표시) | 다중 노드 중앙 암호화·자동 로테이션이 필요한 프로덕션 |

단독 서버를 넘어 여러 노드에서 암호화된 시크릿을 배포하거나 중앙 키 관리·자동 로테이션이 필요하다면 단독 Compose 파일 기반 `secrets`를 확장하려 들기보다 Docker Swarm의 Raft 암호화 시크릿, Vault, 또는 클라우드 KMS/Secret Manager로 넘어가야 합니다.

---

## 운영 함정과 정리

단독 Compose 환경에서 환경변수와 시크릿을 다룰 때 현장에서 자주 놓치는 함정은 네 가지입니다.

1. **`.env`와 `secrets/`의 Git 커밋 사고**: 저장소에는 `.env.example`과 `secrets/.gitkeep`만 두고, 실제 `.env`와 `secrets/*.txt`는 `.gitignore`에 반드시 등록합니다.
2. **시크릿 파일 끝에 붙는 개행 문자(`\n`)**: `echo "secret" > db_password.txt`처럼 개행이 들어가면 일부 앱이나 드라이버가 개행까지 비밀번호로 읽어 인증에 실패합니다. `printf '%s' '...'`로 개행 없이 저장하거나 앱 코드에서 `trim()` 처리합니다.
3. **Non-root 컨테이너와 파일 권한 충돌**: [Docker 컨테이너 Non-root 사용자 격리와 Trivy 보안 스캔 적용](/posts/docker-security-non-root-trivy/)처럼 컨테이너 프로세스를 비루트 UID로 실행할 때, 호스트 시크릿 파일이 `root:root 0600`이면 앱이 `/run/secrets/`를 읽지 못해 기동에 실패합니다. `secrets` 긴 문법의 `uid`/`gid`/`mode` 옵션이나 실행 UID에 맞춘 권한 조정이 필요합니다.
4. **`docker compose config` 출력 공유 주의**: `environment:`에 `${DB_PASSWORD}`를 치환해 쓰는 경우 `docker compose config` 출력에 실제 비밀번호가 그대로 펼쳐집니다. 이슈 트래커나 메신저에 설정 덤프를 공유하기 전에 민감값을 반드시 마스킹해야 합니다.

### 실무 적용 전 점검 체크리스트

- [ ] `.env`는 `compose.yaml` 치환 전용으로 두고, 컨테이너에 넘길 설정 파일은 `env_file`로 명시적으로 분리했는가?
- [ ] 필수 환경변수에 `${VAR:?에러 메시지}`를 적용해 누락 시 기동 전에 실패하도록 막았는가?
- [ ] 비밀번호·토큰을 `environment` 대신 `secrets`와 `*_FILE` 패턴으로 옮기고 `docker inspect`의 `Config.Env`에 평문이 남지 않는지 확인했는가?
- [ ] 호스트의 `secrets/` 파일 권한을 `chmod 600`으로 제한하고 `.gitignore`에 `.env`와 `secrets/`를 등록했는가?
- [ ] 배포 전 `docker compose config`로 `environment`와 `env_file` 병합 결과를 확인했는가?

---

## 참고 자료

{% linkpreview "https://docs.docker.com/compose/how-tos/environment-variables/variable-interpolation/" %}

{% linkpreview "https://docs.docker.com/compose/how-tos/use-secrets/" %}
