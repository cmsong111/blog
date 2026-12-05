---
title: "Docker Swarm Secrets와 Configs 무중단 교체와 롤백 검증"
description: "Docker Swarm의 tmpfs 기반 Secret 마운트와 불변성 제약을 확인하고, 버전별 이름 교체와 start-first 전략으로 무중단 로테이션과 롤백을 검증합니다."
date: 2026-09-26 09:00:00 +0900
tags: [docker, security, configuration, nginx]
alt_url: /en/posts/docker-swarm-secrets-configs-zero-downtime-rotation/
mermaid: true
---

> Docker Swarm의 `secret`과 `config`는 생성 후 내용을 수정할 수 없는 불변(immutable) 객체입니다. `tmpfs` 메모리 마운트와 환경 변수 격리 동작을 확인하고, 버전 접미사 교체와 `start-first` 롤링 업데이트로 요청 실패 없이 값을 전환·롤백하는 과정을 검증했습니다.

> 본문의 명령과 출력은 격리된 3노드 DinD Swarm 클러스터(`docker:29-dind`, Docker Engine `29.10.1`, `linux/arm64`)와 `nginx:1.27-alpine`(`NGINX_VERSION=1.27.5`) 환경에서 직접 실행해 확인했습니다. 예제에 등장하는 `TEST_DUMMY_SECRET_V1_NOT_REAL`, `TEST_DUMMY_SECRET_V2_ROTATED`는 실제 자격 증명이 아닌 테스트용 더미 문자열입니다.
{: .prompt-info }

## Swarm Secrets와 Configs의 마운트 구조

단독 Docker Compose에서 `secrets`를 선언하면 호스트 파일 시스템의 파일을 컨테이너 내부 `/run/secrets/`에 읽기 전용 `bind` 마운트로 연결합니다. 설정 파일이 호스트 디스크에 평문으로 남는다는 점과 `.env`·`environment` 우선순위는 [Docker Compose 환경 변수와 시크릿 주입 글](/posts/docker-compose-env-precedence-and-secrets/)에서 다뤘습니다.

Swarm 모드는 동작 방식이 다릅니다. 매니저 노드가 `secret` 데이터를 암호화된 Raft 로그에 저장하고, 해당 시크릿이 할당된 태스크를 실행하는 워커 노드에만 상호 TLS(mTLS) 채널로 전달합니다. 워커 노드는 전달받은 시크릿을 디스크에 쓰지 않고 컨테이너 내부 `/run/secrets/<target>`에 인메모리 파일 시스템(`tmpfs`)으로 마운트합니다. 태스크가 종료되면 해당 `tmpfs` 마운트도 메모리에서 함께 해제됩니다.

반면 `config`는 민감하지 않은 설정 파일(Nginx 설정, 앱 프로퍼티 등)을 배포할 때 사용합니다. Raft 로그에 암호화 없이 저장되며, 컨테이너 내부의 원하는 절대 경로(예: `/etc/app/config.env`)에 읽기 전용 파일로 마운트할 수 있습니다.

| 구분 | 저장 위치 및 암호화 | 컨테이너 마운트 방식 | 기본 경로 및 권한 | `docker inspect` 평문 노출 |
| :--- | :--- | :--- | :--- | :--- |
| **Swarm `secret`** | 매니저 Raft 로그 (저장 시 암호화) | 인메모리 `tmpfs` (`ro`) | `/run/secrets/<name>` (`0444`) | 미노출 (메타데이터만 반환) |
| **Swarm `config`** | 매니저 Raft 로그 (비암호화) | 읽기 전용 파일 마운트 | 지정 경로 또는 `/<name>` (`0444`) | `config inspect`에서 확인 가능 |
| **단독 Compose `secrets`** | 호스트 로컬 디스크 파일 | 호스트 파일 `bind` 마운트 | `/run/secrets/<name>` | `.Config.Env` 미노출 |
| **환경 변수 (`-e`)** | 서비스 스펙 평문 | 프로세스 `env` | 없음 | `.Config.Env`에 평문 노출 |

Swarm 네이티브 `secret`과 `config`를 쓰지 말아야 할 상황도 분명합니다. 객체당 크기 제한(500 KB)을 넘는 대용량 바이너리나 인증서 번들, 컨테이너 재시작 없이 파일 내용만 실시간으로 덮어써야 하는 핫 리로드 전용 구성, 그리고 동적 단기 자격 증명 발급이나 세밀한 접근 감사 로그가 필요한 조직이라면 HashiCorp Vault나 클라우드 Secret Manager를 별도로 두는 편이 맞습니다.

## v1 서비스 배포와 tmpfs·환경 변수 격리 확인

먼저 테스트용 더미 시크릿(`app_secret_v1`)과 설정(`app_config_v1`)을 생성하고, 두 객체를 마운트해 응답 페이지에 출력하는 2개 복제본 서비스를 배포합니다.

```bash
# 1) v1 시크릿·컨피그 생성 (테스트용 더미 값)
printf "TEST_DUMMY_SECRET_V1_NOT_REAL" | docker secret create app_secret_v1 -
printf "APP_MODE=canary-v1;TIMEOUT=30s" | docker config create app_config_v1 -

# 2) start-first 롤링 설정으로 서비스 배포
docker service create --name secret-demo --replicas 2 \
  --publish published=8090,target=80 \
  --secret source=app_secret_v1,target=app_secret \
  --config source=app_config_v1,target=/etc/app/config.env \
  --update-order start-first --update-parallelism 1 --update-delay 2s \
  nginx:1.27-alpine sh -c 'printf "host=%s\nconfig=%s\nsecret=%s\n" "$(hostname)" "$(cat /etc/app/config.env)" "$(cat /run/secrets/app_secret)" > /usr/share/nginx/html/index.html && exec nginx -g "daemon off;"'
```

서비스의 `target`을 각각 `app_secret`과 `/etc/app/config.env`로 고정해 두는 점이 핵심입니다. 이렇게 하면 나중에 소스 객체 이름을 `app_secret_v2`로 바꾸더라도 애플리케이션이 읽는 파일 경로는 그대로 유지됩니다.

실행 중인 태스크 컨테이너 내부에서 마운트 테이블, 파일 권한, 그리고 `docker inspect`의 환경 변수 목록을 확인한 결과는 다음과 같습니다.

```text
# 컨테이너 내부 /proc/mounts 확인
$ grep '/run/secrets' /proc/mounts
tmpfs /run/secrets/app_secret tmpfs ro,relatime 0 0

# 마운트된 파일 권한 확인 (기본 root:root, 0444)
$ ls -l /run/secrets/app_secret /etc/app/config.env
-r--r--r--    1 root     root            30 Dec  5 06:48 /etc/app/config.env
-r--r--r--    1 root     root            29 Dec  5 06:48 /run/secrets/app_secret

# 컨테이너 환경 변수(.Config.Env) 확인 — 시크릿 평문 미노출
$ docker inspect <container_id> --format '{{json .Config.Env}}'
["PATH=/usr/local/sbin:...","NGINX_VERSION=1.27.5","PKG_RELEASE=1","DYNPKG_RELEASE=1","NJS_VERSION=0.8.10","NJS_RELEASE=1"]
```

`/run/secrets/app_secret`이 `tmpfs`의 읽기 전용(`ro,relatime`) 파일 시스템으로 마운트되었고, `.Config.Env` 어디에도 시크릿 문자열이 들어 있지 않습니다. `docker secret inspect app_secret_v1`을 실행해도 생성 시각과 ID 같은 메타데이터만 반환하며 평문 페이로드는 노출하지 않습니다.

## 불변성 제약과 사용 중 삭제 오류

운영 중 비밀번호나 설정을 바꿔야 할 때 기존 `app_secret_v1`을 수정하려 하면 막힙니다. `docker secret --help`와 `docker config --help`에는 `create`, `inspect`, `ls`, `rm` 네 가지 하위 명령만 존재하고 `update` 명령 자체가 없습니다.

그렇다면 기존 객체를 지우고 같은 이름으로 다시 만들면 될까요? 실행 중인 서비스가 참조하는 상태에서 삭제를 시도하면 데몬이 즉시 거부합니다.

```text
$ docker secret rm app_secret_v1
Error response from daemon: rpc error: code = InvalidArgument desc = secret 'app_secret_v1' is in use by the following service: secret-demo

$ docker config rm app_config_v1
Error response from daemon: rpc error: code = InvalidArgument desc = config 'app_config_v1' is in use by the following service: secret-demo
```

두 명령 모두 종료 코드 `1`로 실패합니다. Swarm이 실행 중인 태스크의 파일 시스템을 보호하고, 추후 `docker service rollback` 시 이전 버전 객체로 되돌릴 수 있게 참조 무결성을 강제하기 때문입니다.

## 버전 접미사와 start-first 무중단 교체

불변 객체를 서비스 중단 없이 교체하는 표준 패턴은 단순합니다. 새 버전 접미사(`_v2`)를 붙인 객체를 먼저 만들고, 단일 `docker service update` 명령에서 `--secret-rm`/`--secret-add`와 `--config-rm`/`--config-add`를 함께 전달합니다. 이때 컨테이너 내부의 `target` 경로는 기존과 동일하게 유지합니다.

```mermaid
flowchart TD
    A["v1 태스크 2개 실행 중"] --> B["v2 시크릿·컨피그 생성"]
    B --> C["service update (start-first)"]
    C --> D["v2 새 태스크 먼저 기동"]
    D --> E["v1/v2 공존 후 구 태스크 종료"]
```

Swarm의 기본 업데이트 순서는 `stop-first`입니다. 기존 태스크를 먼저 내린 뒤 새 태스크를 띄우므로, 복제본 수가 적을수록 교체 순간 가용 용량이 줄어듭니다. `--update-order start-first`와 `--update-parallelism 1`을 함께 지정하면 새 태스크가 `Running` 상태에 도달한 뒤에야 기존 태스크를 종료합니다. Swarm의 기본 순차 갱신과 태스크 교체 흐름은 [Docker Swarm 서비스 복제와 노드 재배치 글](/posts/docker-swarm-service-replicas/)에서도 확인할 수 있습니다.

실제 교체 명령을 실행하면서 0.5초 간격으로 12회 HTTP 폴링을 동시에 수행했습니다.

```bash
# 1) v2 시크릿·컨피그 생성 (테스트용 더미 값)
printf "TEST_DUMMY_SECRET_V2_ROTATED" | docker secret create app_secret_v2 -
printf "APP_MODE=stable-v2;TIMEOUT=15s" | docker config create app_config_v2 -

# 2) 동일 target 경로로 v1 제거 + v2 추가 (start-first)
docker service update \
  --secret-rm app_secret_v1 --secret-add source=app_secret_v2,target=app_secret \
  --config-rm app_config_v1 --config-add source=app_config_v2,target=/etc/app/config.env \
  --update-order start-first --update-parallelism 1 --update-delay 2s \
  secret-demo
```

교체 도중 수집한 HTTP 응답과 `docker service ps secret-demo` 출력은 다음과 같습니다.

```text
# 0.5초 간격 12회 HTTP 폴링 발췌 (실패 0건, v1/v2 공존 구간 관찰)
sample#9:  host=6c299d3846f8 config=APP_MODE=canary-v1;TIMEOUT=30s secret=TEST_DUMMY_SECRET_V1_NOT_REAL
sample#10: host=c5f87161b70b config=APP_MODE=stable-v2;TIMEOUT=15s secret=TEST_DUMMY_SECRET_V2_ROTATED
sample#11: host=6c299d3846f8 config=APP_MODE=canary-v1;TIMEOUT=30s secret=TEST_DUMMY_SECRET_V1_NOT_REAL
sample#12: host=c5f87161b70b config=APP_MODE=stable-v2;TIMEOUT=15s secret=TEST_DUMMY_SECRET_V2_ROTATED
TOTAL_FAILS=0

# 교체 시점 docker service ps — 새 태스크가 Running 된 뒤 기존 태스크 Shutdown
NAME                NODE         DESIRED STATE   CURRENT STATE
secret-demo.1       swarm-wrk2   Running         Running 2 seconds ago
 \_ secret-demo.1   swarm-wrk1   Shutdown        Running 2 seconds ago
secret-demo.2       swarm-wrk1   Running         Running less than a second ago
 \_ secret-demo.2   swarm-mgr1   Shutdown        Running less than a second ago
```

12회 폴링 전체에서 요청 실패는 `0`건(`TOTAL_FAILS=0`)이었습니다. `secret-demo.1`이 먼저 `v2`로 전환되는 동안 `secret-demo.2`는 `v1`으로 트래픽을 받아 `v1/v2` 공존 구간을 거쳤고, 이어 두 번째 복제본까지 `v2`로 전환되며 무중단 교체가 마무리되었습니다.

## 장애 시 rollback 원복과 미사용 버전 정리

새 설정이나 시크릿에 문제가 생겼을 때 이전 버전을 삭제하지 않고 남겨 두었다면 `docker service rollback` 한 줄로 직전 스펙으로 되돌릴 수 있습니다.

```bash
# 1) 이전 스펙(v1)으로 롤백
docker service rollback secret-demo

# 2) 어떤 서비스도 참조하지 않게 된 v2 객체 삭제
docker secret rm app_secret_v2
docker config rm app_config_v2
```

실제 롤백 실행 후 13초 만에 `rollback_completed` 상태에 도달했고, 두 복제본 모두 `v1` 설정과 시크릿을 다시 응답했습니다.

```text
# rollback 완료 후 HTTP 응답 확인
post-rollback#1: host=0d03ba0d8ce1 config=APP_MODE=canary-v1;TIMEOUT=30s secret=TEST_DUMMY_SECRET_V1_NOT_REAL
post-rollback#2: host=514979d56aca config=APP_MODE=canary-v1;TIMEOUT=30s secret=TEST_DUMMY_SECRET_V1_NOT_REAL
```

서비스가 다시 `app_secret_v1`과 `app_config_v1`을 참조하게 되면서 `app_secret_v2`와 `app_config_v2`는 미사용 상태가 되었고, 이어서 실행한 `rm` 명령도 오류 없이 완료되었습니다.

## 운영 함정과 적용 체크리스트

> **주의할 운영 함정 3가지**
> 1. **구버전 조기 삭제 금지**: 교체 직후 `app_secret_v1`을 지워 버리면 장애 발생 시 `docker service rollback`이 이전 객체를 찾지 못해 실패합니다. 최소한 안정화 검증이 끝날 때까지 직전 버전 1개는 클러스터에 남겨 둡니다.
> 2. **`v1/v2` 공존 구간의 자격 증명 호환**: `start-first` 교체 중에는 구버전 태스크와 신버전 태스크가 동시에 실행됩니다. DB 비밀번호나 API 키를 교체할 때는 기존 키를 즉시 폐기하지 말고, 새 키와 기존 키가 동시에 유효한 유예 구간을 둔 뒤 교체가 완료된 다음 구 키를 폐기해야 합니다.
> 3. **Non-root 컨테이너 권한(`mode`, `uid`, `gid`)**: Swarm 시크릿 기본 권한은 `root:root`의 `0444`입니다. 민감 파일의 읽기 권한을 특정 비루트 사용자만 허용하도록 줄이려면 `--secret source=app_secret_v2,target=app_secret,uid=1000,gid=1000,mode=0400`처럼 명시합니다.
{: .prompt-warning }

실무 서비스에 Swarm Secrets와 Configs 교체를 적용하기 전에 아래 항목을 점검합니다.

- 서비스 스펙의 `target` 경로를 고정하고, 소스 객체 이름에만 버전이나 해시 접미사(`_v2`, `_20260926`)를 붙였는가?
- 애플리케이션이 환경 변수 대신 `/run/secrets/<target>` 파일 경로(또는 `*_FILE` 규칙)에서 시크릿을 읽도록 구성했는가?
- `--update-order start-first`와 적절한 `--update-parallelism`, `--update-delay`, 그리고 컨테이너 `HEALTHCHECK`를 함께 설정했는가? (앱이 기동 시 설정을 읽는 구조라면 `HEALTHCHECK`가 통과한 뒤 구 태스크가 내려가도록 맞춰야 안전합니다.)
- 롤백 가능 상태를 유지하기 위해 직전 버전 객체를 안정화 확인 전까지 삭제하지 않도록 배포 파이프라인을 분리했는가?

## 참고 자료

{% linkpreview "https://docs.docker.com/engine/swarm/secrets/" %}

{% linkpreview "https://docs.docker.com/engine/swarm/configs/" %}
