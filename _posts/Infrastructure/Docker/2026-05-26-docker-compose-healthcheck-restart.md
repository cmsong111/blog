---
title: "Docker Compose에서 서비스 헬스체크와 재시작 다루기"
description: "Nginx 두 대로 Compose의 기동 대기, 실행 중 헬스체크 실패, 프로세스 종료를 재현합니다. 환경 변수를 바꾼 뒤 restart와 up -d가 각 컨테이너에 어떻게 반영되는지도 비교합니다."
date: 2026-05-26 12:00:00 +0900
tags: [docker, docker-compose, healthcheck, nginx]
alt_url: /en/posts/docker-compose-healthcheck-restart/
mermaid: true
---

> Docker Compose 실습에서 `/healthz`가 503을 반환하자 `web`은 `running/unhealthy`가 됐고, Nginx의 주 프로세스가 종료됐을 때는 Engine이 같은 컨테이너를 다시 시작했습니다. Compose의 시작 조건과 Engine의 재시작 정책을 구분하면 두 결과를 설명할 수 있습니다.

## Nginx 웹 서버와 프록시 구성

Docker Engine 29.9.3(linux/arm64), Docker Compose 5.7.1, 두 서비스 모두 Nginx 1.30.8에서 확인했습니다. 실습에는 Docker, Compose, `curl`과 비어 있는 로컬 포트 8080이 필요합니다. `nginx:1.30-alpine`은 계열 태그이므로 가져오는 시점에 따라 패치 버전이 달라질 수 있습니다.

빈 디렉터리에 아래 여섯 파일을 저장합니다. Compose는 `web`과 `proxy`를 같은 기본 네트워크에 연결합니다. 브라우저는 호스트의 `127.0.0.1:8080`으로 접속하고, `proxy`는 서비스 이름으로 `web:80`에 요청을 보냅니다. `web`에는 호스트 포트를 게시하지 않습니다. [Compose 네트워크](https://docs.docker.com/compose/how-tos/networking/)

**`compose.yaml`**

```yaml
name: hello-compose

services:
  web:
    build: .
    restart: unless-stopped
    environment:
      # 설정 변경이 컨테이너에 반영됐는지 확인하는 값입니다.
      WEB_REVISION: ${WEB_REVISION:-1}
    healthcheck:
      test: ["CMD", "wget", "-q", "-T", "2", "-O", "/dev/null", "http://127.0.0.1/healthz"]
      interval: 3s
      timeout: 3s
      retries: 3
      start_period: 10s

  proxy:
    image: nginx:1.30-alpine
    volumes:
      - ./proxy.conf:/etc/nginx/conf.d/default.conf:ro
    ports:
      - "127.0.0.1:8080:80"
    depends_on:
      web:
        condition: service_healthy
        restart: true
```

**`Dockerfile`**

```dockerfile
FROM nginx:1.30-alpine

COPY web.conf /etc/nginx/conf.d/default.conf
COPY health-marker.sh /docker-entrypoint.d/40-health-marker.sh
RUN chmod 0755 /docker-entrypoint.d/40-health-marker.sh
COPY index.html /usr/share/nginx/html/index.html
```

**`index.html`**

```html
<!doctype html>
<html>
  <head><meta charset="utf-8"><title>Hello</title></head>
  <body>Hello from my Docker image</body>
</html>
```

**`web.conf`**

```nginx
server {
    listen 80;
    root /usr/share/nginx/html;

    location / {
        index index.html;
    }

    # /var/lib/web-health/ready가 있으면 200, 없으면 503을 반환합니다.
    location = /healthz {
        access_log off;
        default_type text/plain;
        root /var/lib/web-health;
        try_files /ready =503;
    }
}
```

**`proxy.conf`**

```nginx
server {
    listen 80;

    location / {
        # Nginx가 설정을 읽을 때 web을 조회합니다. web의 IP가 바뀌면
        # 프록시를 재시작하거나 설정을 다시 읽을 때까지 이전 주소를 사용합니다.
        proxy_pass http://web:80;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    }
}
```

**`health-marker.sh`**

```sh
#!/bin/sh
# Nginx 이미지의 진입점이 컨테이너를 시작할 때마다 실행합니다.
# /healthz가 검사할 준비 파일을 만듭니다.
# 실습에서 WEB_START_UNREADY=1이면 파일 없이 시작합니다.
set -eu
mkdir -p /var/lib/web-health
if [ "${WEB_START_UNREADY:-0}" = "1" ]; then
  rm -f /var/lib/web-health/ready
else
  echo ok > /var/lib/web-health/ready
fi
```

`/`는 정적 페이지를 제공합니다. `/healthz`는 준비를 나타내는 파일이 있으면 200, 없으면 503을 반환합니다. 이미지의 진입점이 컨테이너를 시작할 때마다 `health-marker.sh`를 실행합니다. 헬스체크는 `web` 내부에서 `wget`의 종료 코드로 판정하므로 프록시를 경유하지 않습니다.

이 구성의 검사 간격은 3초이고, 한 번의 검사가 3초를 넘으면 실패로 처리합니다. 연속 실패 3회가 `unhealthy`의 기준입니다. 시작 유예 10초 동안의 실패는 횟수에 포함하지 않습니다. 유예 중 성공한 뒤에는 후속 실패를 집계합니다. [Dockerfile HEALTHCHECK](https://docs.docker.com/reference/dockerfile/#healthcheck)

## `service_healthy`로 최초 요청 받을 시점 맞추기

아래 두 파일을 `overrides/`에 저장합니다. 첫 파일은 준비 표시 없이 `web`을 시작하고 검사 실패를 집계하기 전까지 120초를 둡니다. 두 번째 파일은 프록시 시작 조건을 `service_started`로 바꿉니다.

**`overrides/unready.yaml`**

```yaml
# 준비 파일 없이 web을 시작합니다. start_period를 늘려 헬스 상태가
# starting인 동안 준비 파일을 만들 시간을 확보합니다.
services:
  web:
    environment:
      WEB_START_UNREADY: "1"
    healthcheck:
      start_period: 120s
```

**`overrides/started-only.yaml`**

```yaml
# web이 시작되면 proxy가 실행됩니다.
services:
  proxy:
    depends_on:
      web:
        condition: service_started
        restart: true
```

세 실습은 모두 8080을 사용하므로 순서대로 실행합니다. 아래 프로젝트 이름이 이미 쓰이고 있다면 실습 전용 이름으로 바꿉니다. 첫 프로젝트에서는 프록시가 먼저 요청을 받는 동안 두 URL의 상태 코드를 확인합니다.

```bash
docker compose -p hello-started -f compose.yaml -f overrides/unready.yaml \
  -f overrides/started-only.yaml up -d --build
docker compose -p hello-started ps -a
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8080/
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8080/healthz
docker compose -p hello-started -f compose.yaml -f overrides/unready.yaml \
  -f overrides/started-only.yaml down
```

실습에서 `proxy`는 `running`, `web`의 헬스 상태는 `starting`이었습니다. 첫 페이지는 200, 헬스 경로는 503을 응답했습니다.

이번에는 `service_healthy`가 적용된 프로젝트를 시작합니다.

```bash
docker compose -p hello-healthy -f compose.yaml -f overrides/unready.yaml up -d --build
```

첫 터미널에서 `up`이 대기하는 동안 같은 디렉터리의 두 번째 터미널에서 상태를 조회합니다. `web`이 실행 중인 것을 확인한 뒤 유예 시간이 지나기 전에 준비 파일을 만듭니다.

```bash
docker compose -p hello-healthy -f compose.yaml -f overrides/unready.yaml ps -a
docker compose -p hello-healthy -f compose.yaml -f overrides/unready.yaml \
  exec web sh -c 'echo ok > /var/lib/web-health/ready'
```

준비 파일을 만들기 전 10회(약 10초)의 조회에서 `web`은 `running/starting`, `proxy`는 `created`였습니다. 파일을 추가한 뒤 검사를 통과하자 `proxy`가 시작되고 `up`이 종료 코드 0을 반환했습니다. 첫 터미널에서 다음 명령으로 이 프로젝트를 정리합니다.

```bash
docker compose -p hello-healthy -f compose.yaml -f overrides/unready.yaml down
```

`service_started`는 의존 컨테이너가 실행되면 시작을 허용합니다. `service_healthy`는 시작에 헬스체크 성공을 요구합니다. 같은 시작 순서를 DB를 기다리는 마이그레이션에 적용할 수 있습니다. [Compose 시작 순서](https://docs.docker.com/compose/how-tos/startup-order/) · [Flyway 시작 순서 실습](/posts/docker-compose-depends-on-healthy/)

## 실행 중 헬스체크만 실패시키기

오버라이드 없이 새 프로젝트를 시작합니다. `config`는 보간이 끝난 설정을, `ps`와 `logs`는 실행 상태와 요청 기록을 보여줍니다.

```bash
lab() { docker compose -p hello-restart "$@"; }

WEB_REVISION=1 lab config
WEB_REVISION=1 lab up -d --build
lab ps
curl -sS http://127.0.0.1:8080/
lab logs --tail=5 proxy
```

`proxy`를 거친 요청은 HTTP 200과 `Hello from my Docker image`가 들어 있는 HTML을 반환했습니다. 상태를 비교하기 위해 `inspect`에서 `web`의 컨테이너 ID, 실행 상태, 헬스 상태, 재시작 횟수, 시작 시각을 읽습니다. 프록시에서는 시작 시각만 기록합니다.

```bash
web_state() {
  docker inspect --format '{{.Id}} {{.State.Status}} {{with .State.Health}}{{.Status}}{{else}}-{{end}} {{.RestartCount}} {{.State.StartedAt}}' "$(lab ps -aq web)"
}
proxy_started() {
  docker inspect --format '{{.State.StartedAt}}' "$(lab ps -q proxy)"
}

web_state
proxy_started
lab exec web rm -f /var/lib/web-health/ready
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8080/
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8080/healthz
```

`web_state`는 컨테이너 ID, 실행 상태, 헬스 상태, 재시작 횟수, 시작 시각을 차례로 출력합니다. 몇 초 간격으로 다시 실행해 헬스 상태가 `unhealthy`로 바뀔 때까지 확인합니다. 실습에서는 연속 실패가 쌓인 뒤 `running unhealthy 0`이 표시됐습니다. 컨테이너 ID와 재시작 횟수는 그대로였고 `proxy`의 시작 시각도 같았습니다. 이때도 첫 페이지는 200, 헬스 경로는 503을 응답했습니다.

`wget` 검사는 실패했지만 Nginx의 주 프로세스는 계속 요청을 처리했습니다. Engine의 재시작 정책은 프로세스 종료에 반응합니다. 이 구성에서 실행 중 헬스체크가 실패해도 `proxy`는 계속 동작합니다. 다음 실습 전에 준비 파일을 복원하고 `web_state`에 `healthy`가 나올 때까지 기다립니다. [Engine 재시작 정책](https://docs.docker.com/engine/containers/start-containers-automatically/)

> 주의: 단독 Docker Compose 환경에서 `healthcheck`가 `unhealthy`로 바뀌더라도 Docker Engine은 해당 컨테이너를 자동으로 재시작하지 않습니다. `restart: unless-stopped`나 `on-failure`는 PID 1 프로세스가 종료될 때만 동작하므로, JVM 데드락이나 커넥션 풀 고갈처럼 프로세스가 살아 있는 채로 응답만 멈추는 장애는 별도 복구 수단(`autoheal` 사이드카나 Swarm·Kubernetes 같은 오케스트레이터)이 없으면 그대로 방치됩니다.
{: .prompt-warning }

```bash
lab exec web sh -c 'echo ok > /var/lib/web-health/ready'
```

## PID 1 종료와 Compose 재시작 비교

`web`이 10초 넘게 실행됐는지 `lab ps`에서 확인합니다. 재시작 정책은 컨테이너가 최소 10초 동안 실행돼 Docker가 감시를 시작한 뒤에 적용됩니다. 실습 컨테이너에서 `nginx -s quit`을 실행하면 Nginx의 마스터 프로세스인 PID 1이 정상 종료합니다. [재시작 정책 세부 사항](https://docs.docker.com/engine/containers/start-containers-automatically/#restart-policy-details)

```bash
web_state
proxy_started
lab exec web nginx -s quit
```

`web`이 다시 `healthy`가 된 뒤 `web_state`와 `proxy_started`를 확인합니다. `restart: unless-stopped`에 따라 Engine이 같은 `web` 컨테이너를 시작했습니다. 재시작 횟수는 `0 → 1`이었고 `proxy`의 시작 시각은 그대로였습니다.

서비스의 `restart` 값은 Engine의 자동 재시작 조건을 정합니다. 아래 동작은 Docker 공식 문서 기준이며, 이 실습에서 사용한 정책은 `unless-stopped`입니다. [Engine 재시작 정책](https://docs.docker.com/engine/containers/start-containers-automatically/)

| 설정 | 동작 |
| --- | --- |
| `restart: "no"` | 기본값입니다. 자동 재시작을 비활성화합니다. |
| `on-failure[:max-retries]` | 종료 코드가 0이 아닐 때 재시작합니다. 최대 재시작 횟수를 지정할 수 있습니다. |
| `always` | 종료 후 재시작합니다. 수동 정지 후에도 Docker 데몬이 다시 시작되면 컨테이너를 시작할 수 있습니다. |
| `unless-stopped` | 종료 후 재시작합니다. 수동 정지 후에는 Docker 데몬이 다시 시작돼도 정지 상태를 유지합니다. |

이번에는 환경 변수를 바꿔 Compose에 재시작을 요청합니다. 이어서 같은 환경 변수로 `up -d`를 실행하고 실제 컨테이너에 들어간 값을 각각 읽습니다.

```bash
WEB_REVISION=2 lab restart web
web_state
proxy_started
lab exec web printenv WEB_REVISION

WEB_REVISION=2 lab up -d
web_state
proxy_started
lab exec web printenv WEB_REVISION
```

| 실행 | `web` ID | `WEB_REVISION` | `proxy` 시작 시각 |
| --- | --- | --- | --- |
| `WEB_REVISION=2 lab restart web` | `3e1e63f1015e` 유지 | `1` | 갱신 |
| `WEB_REVISION=2 lab up -d` | `7cb8043d2153`으로 변경 | `2` | 갱신 |

`depends_on.web.restart: true`는 Compose가 의존 대상인 `web`을 명시적으로 재시작하거나 갱신할 때 `proxy`도 다시 시작하게 합니다. `restart`는 기존 컨테이너의 설정을 유지합니다. `up -d`는 바뀐 서비스 설정을 적용하기 위해 컨테이너를 새로 만들 수 있습니다. [Compose 시작 순서](https://docs.docker.com/compose/how-tos/startup-order/) · [restart](https://docs.docker.com/reference/cli/docker/compose/restart/) · [up](https://docs.docker.com/reference/cli/docker/compose/up/)

재생성 후 `web`의 IP는 이번 실습에서 그대로였고 프록시를 통과한 요청은 200을 반환했습니다. Compose 네트워크에서 서비스 이름은 유지되지만 컨테이너의 주소는 달라질 수 있습니다. 이 예제의 Nginx는 설정을 불러올 때 `web`을 조회하므로, 주소가 바뀌면 프록시 재시작이나 설정 다시 읽기가 필요합니다. [Compose 네트워크에서 컨테이너 갱신](https://docs.docker.com/compose/how-tos/networking/#updating-containers-on-the-network)

재생성과 헬스체크·재시작 정책의 경계를 한눈에 정리하면 다음과 같습니다.

```mermaid
flowchart TD
    Up["docker compose up -d"] --> HC{"web healthcheck"}
    HC -->|"healthy (exit 0)"| Proxy["proxy 시작 (service_healthy 충족)"]
    HC -->|"unhealthy (실행 중 실패)"| NoRestart["Engine 자동 재시작 안 함<br/>(autoheal 등 별도 도구 필요)"]
    Crash["web PID 1 비정상 종료"] --> Restart["restart 정책 동작<br/>(unless-stopped / on-failure)"]
```

PostgreSQL·Flyway 1회성 마이그레이션 체이닝은 [Docker Compose depends_on과 healthcheck를 활용한 서비스 기동 순서 제어](/posts/docker-compose-depends-on-healthy/)에서, Spring Boot Actuator와 `autoheal` 자동 복구는 [Docker HEALTHCHECK와 Spring Boot Actuator 연동을 통한 상태 모니터링](/posts/docker-healthcheck-actuator-self-healing/)에서 이어서 확인할 수 있습니다.

## 수동으로 정지하고 실습 정리하기

```bash
lab stop web
sleep 12
lab ps -a
web_state
lab down
```

`web`은 `exited`로 남았고 재시작 횟수는 12초 동안 그대로였습니다. 같은 재시작 정책에서도 수동 정지와 PID 1 종료의 결과가 달랐습니다. `down`은 실습 프로젝트의 컨테이너와 기본 네트워크를 제거합니다. 실습에서 빌드한 이미지는 기본적으로 남습니다. [Engine 재시작 정책](https://docs.docker.com/engine/containers/start-containers-automatically/) · [Compose down](https://docs.docker.com/reference/cli/docker/compose/down/)

세 프로젝트가 빌드한 이미지는 Compose가 `<프로젝트>-<서비스>` 형식으로 이름을 붙입니다. 실습 이미지까지 지우려면 아래 명령을 실행합니다. 프로젝트 이름을 바꿨다면 그 이름에 맞춥니다. 공식 `nginx:1.30-alpine` 이미지는 남습니다.

```bash
docker image rm hello-started-web hello-healthy-web hello-restart-web
```

## Compose 헬스체크·재시작 정책의 한계와 선택 기준

단일 호스트에서 개발 환경이나 소규모 내부 서비스를 운영할 때는 Compose의 `healthcheck`와 `restart` 정책만으로 기동 순서 제어와 비정상 종료 복구를 단순하게 해결할 수 있습니다. 하지만 다음과 같은 조건이라면 단독 Compose의 헬스체크·재시작 정책에만 의존하지 말아야 합니다.

- **실행 중 hang/데드락 자동 복구가 필요한 프로덕션 서비스**: Compose는 `unhealthy` 상태를 감지해 표시할 뿐 컨테이너를 교체하지 않습니다. 프로세스가 죽지 않고 응답만 멈추면 장애가 지속됩니다.
- **무중단 롤링 업데이트와 다중 복제본 트래픽 차단이 필요한 경우**: Compose의 `up -d`는 컨테이너를 재생성하는 동안 짧은 단절이 생기며, `unhealthy` 컨테이너를 로드밸런서 풀에서 자동으로 빼주는 내장 라우팅 메시가 없습니다.
- **단일 호스트 장애 허용(HA)이 필요한 경우**: `restart` 정책은 같은 호스트의 Docker 데몬 안에서만 동작하므로 호스트 자체나 디스크가 죽으면 복구할 수 없습니다.

| 운영 요구사항 | 단독 Docker Compose | Compose + `autoheal` | Docker Swarm / Kubernetes |
| :--- | :--- | :--- | :--- |
| **초기 기동 순서 제어** | `depends_on: service_healthy`로 충족 | 동일 | 오케스트레이터 프로브 + init 컨테이너로 제어 |
| **PID 1 비정상 종료 복구** | `restart: unless-stopped` / `on-failure` | 동일 | Task / Pod 자동 재생성 |
| **실행 중 `unhealthy` 자동 재시작** | **미지원** (상태 표시만 수행) | 라벨 기반으로 `unhealthy` 컨테이너 재시작 | **내장 지원** (Swarm task 교체 / K8s livenessProbe) |
| **비정상 인스턴스 트래픽 격리** | 미지원 (외부 프록시 헬스체크 필요) | 재시작 중 단절 발생 | **내장 지원** (Routing Mesh / readinessProbe) |

운영 적용 전 아래 네 가지를 점검합니다.

- [ ] `depends_on`에 `condition: service_healthy`를 지정할 때 대상 서비스의 `start_period`가 실제 초기화 시간보다 넉넉한지 확인했는가?
- [ ] `healthcheck` 명령의 `timeout`과 `interval`이 짧아져 애플리케이션에 불필요한 부하나 타임아웃 연쇄 실패를 일으키지 않는지 점검했는가?
- [ ] `proxy_pass http://web:80`처럼 정적 업스트림을 참조하는 프록시가 대상 컨테이너 재생성 시 IP 변경을 따라갈 수 있도록 `depends_on.<service>.restart: true` 또는 동적 `resolver`를 구성했는가?
- [ ] 실행 중 `unhealthy` 상태에 빠졌을 때 자동 복구가 필요한 서비스라면 `autoheal`이나 오케스트레이터(Swarm/Kubernetes) 도입 여부를 결정했는가?

## 참고 자료

{% linkpreview "https://docs.docker.com/compose/how-tos/startup-order/" %}
{% linkpreview "https://docs.docker.com/engine/containers/start-containers-automatically/" %}
{% linkpreview "https://docs.docker.com/reference/compose-file/services/#healthcheck" %}
