---
title: "Docker Swarm에서 서비스 복제와 노드 재배치 확인하기"
description: "Nginx 서비스를 두 복제본으로 배포하고 Docker Swarm이 종료된 task를 교체하는 과정을 확인합니다. 워커 drain과 ingress, 배치 대기, 순차 갱신과 롤백도 실습합니다."
date: 2026-05-30 12:00:00 +0900
tags: [docker, nginx, healthcheck, networking]
alt_url: /en/posts/docker-swarm-service-replicas/
mermaid: true
---

> Docker Swarm에 Nginx 복제본 두 개를 요청하면 매니저가 그 수를 유지합니다. 한 노드에서 task가 교체되는 경우와 다른 노드로 재배치되는 경우를 비교하고, 서비스가 실행되지 않는 노드에서도 ingress로 페이지를 받아 봅니다.

## 매니저 한 대에서 복제본 두 개 배포하기

서비스는 이미지, 복제본 수, 배치 조건을 담은 명세입니다. 매니저는 명세에 따라 task를 만들고 실행할 노드를 정합니다. 할당받은 노드가 task의 컨테이너를 실행합니다. `replicated` 서비스는 클러스터 전체에서 지정한 개수를 맞추고, `global` 서비스는 실행 조건을 만족하는 노드마다 하나씩 배치합니다. [Docker의 서비스와 task 설명](https://docs.docker.com/engine/swarm/how-swarm-mode-works/services/)

기본 실습에는 전용 Linux 호스트 한 대가 필요합니다. 뒤의 재배치까지 따라 하려면 사설 네트워크에서 서로 통신할 수 있는 워커 두 대를 추가로 준비합니다. 아래 결과는 Docker Desktop의 Linux VM 한 대에서 독립 Docker Engine 29.5.2 데몬 세 개로 관찰했습니다. 각 데몬은 Linux/arm64에서 동작했고, 컨테이너는 Nginx 1.30.8을 실행했습니다. HTTP 요청은 격리된 네트워크 안에서 보냈습니다.

> ingress 모드로 게시한 포트는 노드에 할당된 모든 IP 주소에서 열립니다. 단일 컨테이너에서 `-p 127.0.0.1:8080:80`처럼 루프백에만 게시하던 방식과 다르므로, 공인 IP가 있는 호스트라면 사설망·클라우드 방화벽이나 `DOCKER-USER` 체인으로 실습망 밖의 접근을 막습니다. Docker가 게시한 포트의 트래픽은 ufw 규칙을 거치기 전에 전달되므로 ufw만으로는 막히지 않습니다. [Ingress routing mesh](https://docs.docker.com/engine/swarm/ingress/) · [Docker와 ufw](https://docs.docker.com/engine/network/packet-filtering-firewalls/#docker-and-ufw) · [Docker와 iptables](https://docs.docker.com/engine/network/firewall-iptables/)
{: .prompt-warning }

매니저의 한 디렉터리에 `index.html`과 `stack.yml`을 저장합니다. `docker stack deploy`는 기존 Compose v3 파일 형식을 사용하고 `build`를 무시합니다. 예제는 레지스트리에서 가져올 수 있는 Nginx 이미지를 지정하고, Swarm config로 HTML을 각 task의 같은 경로에 넣습니다. [Stack 배포 문서](https://docs.docker.com/engine/swarm/stack-deploy/) · [Swarm config 문서](https://docs.docker.com/engine/swarm/configs/)

```html
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>Hello Docker</title>
</head>
<body>
  <h1>Hello from my Docker image</h1>
</body>
</html>
```

```yaml
version: "3.8"

services:
  web:
    image: nginx:1.30-alpine
    configs:
      - source: index_html
        target: /usr/share/nginx/html/index.html
    ports:
      - target: 80
        published: 8080
        protocol: tcp
        mode: ingress
    deploy:
      replicas: 2
      restart_policy:
        condition: any
        delay: 3s
      update_config:
        parallelism: 1
        delay: 2s
        order: stop-first
      rollback_config:
        parallelism: 1

configs:
  index_html:
    file: ./index.html
```

매니저에서 `MANAGER_IP`를 해당 호스트의 사설 IP로 바꾼 뒤 실행합니다. `docker stack services`가 `2/2`가 될 때까지 다시 조회하고, `docker service ps`의 `NODE` 열과 HTTP 응답을 확인합니다.

```bash
MANAGER_IP=192.168.50.10
docker swarm init --advertise-addr "$MANAGER_IP"
docker stack config -c stack.yml
docker stack deploy -c stack.yml hello
docker stack services hello
docker service ps hello_web
curl -fsS "http://${MANAGER_IP}:8080/"
```

실습에서는 두 task 모두 매니저에 배치됐고, HTTP 응답에 `<h1>Hello from my Docker image</h1>`가 들어 있었습니다. `2/2`의 앞 숫자는 실행 중인 복제본 수, 뒤 숫자는 목표 복제본 수입니다. 실행 위치는 별도로 확인해야 합니다.

## 복제본 수 변경과 task 교체 구분하기

매니저에서 서비스의 목표 수를 바꿉니다. 첫 명령 뒤 `3/3`을 확인한 다음 두 번째 명령을 실행하면 실습에서처럼 `2/2 → 3/3 → 2/2`를 볼 수 있습니다. `docker service scale`은 실행 중인 서비스의 명세를 바꿉니다. 파일에는 여전히 `replicas: 2`가 있으므로 같은 스택을 다시 배포하면 파일 값이 적용됩니다. [서비스 복제본 수 변경](https://docs.docker.com/engine/swarm/swarm-tutorial/scale-service/)

```bash
docker service scale hello_web=3
docker stack services hello
# 3/3 확인 후 실행
docker service scale hello_web=2
docker stack services hello
```

다음은 복제본 목표를 2로 둔 채 컨테이너 하나만 종료하는 실험입니다. 두 task가 매니저에서 실행 중인 상태에서 컨테이너 ID를 조회하고, 그중 하나를 아래 값에 넣습니다. Nginx의 PID 1에 `QUIT`를 보내면 정상 종료합니다. `docker ps`의 컨테이너 이름 끝부분이 task ID입니다. 교체는 몇 초 뒤에 나타날 수 있으므로, 그 task가 `Shutdown`·`Complete`가 되고 새 task ID가 `Running`이 될 때까지 `docker service ps hello_web`을 다시 실행합니다.

```bash
docker ps --filter label=com.docker.swarm.service.name=hello_web
CONTAINER_ID='replace-with-one-container-id'
docker exec "$CONTAINER_ID" kill -QUIT 1
docker service ps hello_web
docker stack services hello
```

실습에서 기존 task `8zd8bis540r9`는 종료 코드 0으로 끝났습니다. `restart_policy.condition: any`가 적용돼 새 task `eage40x27dqw`가 생겼고, 다른 task `o4lf48z5c268`은 그대로 실행됐습니다. 매니저는 같은 노드에서 서비스를 다시 `2/2`로 맞췄습니다.

### HTTP 헬스체크 실패로 task 교체하기

워커를 추가하기 전에 매니저에서 `stack.yml`을 `stack-health.yml`로 복사합니다. `services.web`의 `ports`와 `deploy`의 `update_config`, `rollback_config`를 지웁니다. 아래 두 키는 `services.web`에 넣고 기존 `replicas`와 `restart_policy`는 유지합니다.

```yaml
command: ["sh", "-c", "echo ok > /usr/share/nginx/html/healthz && exec /docker-entrypoint.sh nginx -g 'daemon off;'"]
healthcheck:
  test: ["CMD", "wget", "-q", "-T", "2", "-O", "/dev/null", "http://127.0.0.1/healthz"]
  interval: 3s
  timeout: 3s
  retries: 2
  start_period: 5s
```

매니저에서 `docker stack deploy -c stack-health.yml hz`를 실행합니다. `docker ps --filter label=com.docker.swarm.service.name=hz_web`에 두 컨테이너가 모두 `healthy`로 표시되면 그중 하나의 ID를 `HEALTH_CONTAINER_ID`에 넣습니다.

```bash
HEALTH_CONTAINER_ID='replace-with-one-healthy-container-id'
docker service ps hz_web
docker exec "$HEALTH_CONTAINER_ID" rm /usr/share/nginx/html/healthz
docker exec "$HEALTH_CONTAINER_ID" wget -q -T 2 -O /dev/null http://127.0.0.1/healthz
docker exec "$HEALTH_CONTAINER_ID" wget -qO- http://127.0.0.1/
docker service ps hz_web
```

블록 끝의 `docker service ps` 출력에는 아직 변화가 없을 수 있습니다. 파일을 지운 컨테이너의 task가 `Shutdown`·`Complete`가 되고 새 task가 `Running`이 될 때까지 `docker service ps hz_web`을 다시 실행합니다. 새 컨테이너가 `docker ps`에서 `healthy`로 표시되고 `docker stack services hz`가 `2/2`가 되면 매니저에서 `docker stack rm hz`를 실행합니다.

별도 헬스체크 실험에서는 각 task가 시작할 때 자기 컨테이너에 `/healthz` 파일을 만들고 HTTP로 검사하도록 설정했습니다. 한 컨테이너의 파일을 지우자 검사는 404와 종료 코드 1을 반환했습니다. 그 직후 같은 컨테이너에서 `/`는 응답했지만, 헬스체크 실패가 누적되자 해당 task가 교체됐습니다. 다른 task ID는 유지됐고, 새 task는 검사에 통과해 서비스가 `2/2`로 돌아왔습니다. 이전 task의 기록은 `complete`였고 오류 필드는 비어 있었습니다. 이 경우 `docker service ps`에서 task ID와 교체 이력을 확인합니다. [Swarm task의 실행과 종료](https://docs.docker.com/engine/swarm/how-swarm-mode-works/services/)

이 교체는 `restart_policy.condition: any`에서 관찰한 결과입니다. Nginx 이미지의 정지 신호는 `SIGQUIT`이고, 컨테이너가 종료 코드 0으로 끝나 이전 task가 `complete`로 기록됐습니다. `on-failure`는 0이 아닌 종료 코드로 끝난 컨테이너만 재시작하므로 조건을 바꿀 때는 이 차이를 함께 확인합니다. 독립 컨테이너로 실행한 Compose에서는 HTTP 헬스체크 실패가 재시작으로 이어지지 않습니다. [restart_policy](https://docs.docker.com/reference/compose-file/deploy/#restart_policy) · [Compose 헬스체크와 재시작](/posts/docker-compose-healthcheck-restart/)

## 한 번에 한 task를 갱신하고 롤백하기

Swarm config 내용은 생성한 뒤 바꿀 수 없습니다. 아래 페이지를 `index.html` 옆에 `index-v2.html`로 저장합니다. 롤백에는 기존 config `hello_index_html`이 필요하므로 지우지 않습니다. YAML의 `update_config.parallelism: 1`은 한 번에 task 하나씩 갱신하고, `stop-first`는 교체할 기존 task를 먼저 멈춥니다. [Swarm config 교체 예제](https://docs.docker.com/engine/swarm/configs/#example-rotate-a-config)

```html
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>Hello Docker</title>
</head>
<body>
  <h1>Hello from my Docker image</h1>
  <p>version 2</p>
</body>
</html>
```

아래 명령은 매니저에서 실행합니다. `docker service update`가 수렴을 알린 직후에도 `update_config.delay`의 2초 동안 상태가 `updating`으로 보일 수 있습니다. 상태 조회를 반복해 `completed`이고 복제본이 `2/2`로 수렴한 뒤 페이지를 확인합니다. 이어서 롤백하고 상태가 `rollback_completed`가 되면 다시 페이지를 확인합니다.

```bash
docker config create hello_index_v2 index-v2.html
docker service update \
  --config-rm hello_index_html \
  --config-add source=hello_index_v2,target=/usr/share/nginx/html/index.html \
  --update-parallelism 1 hello_web
docker service ps hello_web
docker service inspect --format '{{.UpdateStatus.State}}' hello_web
curl -fsS "http://${MANAGER_IP}:8080/"

docker service rollback hello_web
docker service ps hello_web
docker service inspect --format '{{.UpdateStatus.State}}' hello_web
curl -fsS "http://${MANAGER_IP}:8080/"
```

실습에서는 갱신 완료 뒤 요청 6개 모두에서 v2를 받았습니다. 수동 롤백이 완료된 뒤에는 요청 6개 모두에서 v1을 받았습니다. 두 확인 구간은 각각 전환이 끝난 시점부터 시작했습니다.

## 워커에서 task를 옮기고 ingress 확인하기

노드끼리 TCP 2377, TCP·UDP 7946, UDP 4789로 통신할 수 있는 전용 사설망에서 진행합니다. 8080과 8081도 앞에서 설명한 방화벽으로 실습망에서만 접근하도록 제한합니다. 매니저에서 `docker swarm join-token worker`로 등록 명령을 확인한 뒤 워커 두 대에서 각각 실행합니다. 토큰은 등록할 워커에만 전달합니다. 매니저의 `docker node ls`에서 두 워커가 `Ready`, `Active`인지 확인합니다. [Swarm 노드 간 포트](https://docs.docker.com/engine/swarm/swarm-tutorial/#open-protocols-and-ports-between-the-hosts) · [Swarm 네트워크 요구사항](https://docs.docker.com/engine/swarm/ingress/)

매니저에 다음 `stack-worker.yml`을 저장합니다. 배포 뒤 `docker stack services wk`에서 `1/1`을 확인하고 `docker service ps wk_web`에서 워커 배치를 확인한 다음 요청합니다. `node.role == worker` 제약이 있으므로 매니저의 사설 IP에서 8081번 포트로 연 페이지는 워커의 task에서 제공한 응답입니다. ingress routing mesh가 요청을 그 task로 전달합니다. [Ingress routing mesh](https://docs.docker.com/engine/swarm/ingress/)

```yaml
version: "3.8"

# 같은 페이지를 제공하되 task는 워커 노드에서만 실행합니다.
services:
  web:
    image: nginx:1.30-alpine
    configs:
      - source: index_html
        target: /usr/share/nginx/html/index.html
    ports:
      - target: 80
        published: 8081
        protocol: tcp
        mode: ingress
    deploy:
      replicas: 1
      placement:
        constraints:
          - node.role == worker
      restart_policy:
        condition: any
        delay: 3s

configs:
  index_html:
    file: ./index.html
```

```bash
docker stack deploy -c stack-worker.yml wk
docker stack services wk
docker service ps wk_web
curl -fsS "http://${MANAGER_IP}:8081/"
```

매니저에서 `docker service ps wk_web`의 `NODE` 값을 확인합니다. 현재 task가 있는 워커 이름을 `FIRST_WORKER`에, 나머지 워커 이름을 `SECOND_WORKER`에 넣습니다. 첫 drain 뒤 `1/1`과 다른 워커의 새 task가 확인되면 HTTP를 요청합니다. 두 번째 drain 뒤에는 `Pending`을 확인한 다음 워커를 복구합니다. [노드 drain 문서](https://docs.docker.com/engine/swarm/swarm-tutorial/drain-node/)

```bash
FIRST_WORKER='replace-with-worker-running-the-task'
SECOND_WORKER='replace-with-other-worker'
docker node update --availability drain "$FIRST_WORKER"
docker stack services wk
docker service ps wk_web
curl -fsS "http://${MANAGER_IP}:8081/"

docker node update --availability drain "$SECOND_WORKER"
docker stack services wk
docker service ps --no-trunc wk_web

docker node update --availability active "$FIRST_WORKER"
docker node update --availability active "$SECOND_WORKER"
docker stack services wk
```

| 매니저에서 바꾼 조건 | 실습 관찰 |
| --- | --- |
| task가 있는 워커만 drain | `yqnigwtwad4t`가 다른 워커의 `zj056682xnvc`로 교체됐습니다. `1/1`로 돌아왔고 매니저의 8081번 포트에서 페이지를 받았습니다. |
| 워커 두 대 모두 drain | `0/1`이 됐고, 새 task는 배치할 수 있는 노드가 없어 `Pending`에 머물렀습니다. |
| 워커 두 대 모두 active | 서비스가 다시 `1/1`이 됐습니다. |

```mermaid
flowchart TD
    Client["클라이언트 요청 (매니저 :8081)"] --> Mesh["Ingress Routing Mesh"]
    Mesh --> W1["Worker 1 (drain 시 재배치)"]
    Mesh --> W2["Worker 2 (새 Task 배치)"]
    Mgr["Swarm Manager<br/>(Raft 쿼럼 · Service 상태 조정)"] --> W1
    Mgr --> W2
```

Swarm의 네트워킹, 시크릿 무중단 교체, 상태 저장 설계는 [Docker Swarm Overlay 네트워크와 Ingress·VIP·DNSRR 동작 확인](/posts/docker-swarm-overlay-ingress-routing-mesh-vip-dnsrr/), [Docker Swarm Secrets와 Configs 무중단 교체와 롤백 검증](/posts/docker-swarm-secrets-configs-zero-downtime-rotation/), [Docker Swarm 상태 있는 서비스의 배치 제약과 외부 DB 분리 기준](/posts/docker-swarm-stateful-storage-placement-constraints/)에서 이어서 다룹니다.

## 저장소와 매니저 쿼럼은 따로 확인하기

기본 `local` 볼륨은 노드별로 관리됩니다. 다른 노드에서 같은 이름의 볼륨을 마운트해도 데이터는 자동으로 따라오지 않습니다. 이 예제는 Swarm config로 정적 HTML을 배포합니다. 쓰기 데이터가 있는 서비스라면 task의 실행 위치가 바뀔 때 데이터를 어떻게 읽을지 별도로 설계해야 합니다. [Swarm 서비스의 볼륨 마운트](https://docs.docker.com/engine/swarm/services/#give-a-service-access-to-volumes-or-bind-mounts)

매니저 쿼럼은 전체 **매니저**의 과반수입니다. 매니저가 세 대면 두 대가 서로 통신할 수 있어야 합니다. 쿼럼을 잃으면 기존 task는 계속 실행될 수 있지만 매니저가 서비스 변경이나 새 task 배치를 처리할 수 없습니다. 이번 실습은 한 VM에서 워커의 배치 가능 여부를 계획적으로 바꾼 결과입니다. 물리 호스트 장애와 쿼럼 상실은 실험 범위 밖입니다. [Swarm 매니저 관리 가이드](https://docs.docker.com/engine/swarm/admin_guide/)

정리할 때는 매니저에서 만든 스택만 삭제합니다. 워커 실습을 건너뛰었다면 `wk` 삭제도 건너뜁니다. 서비스 제거가 끝난 뒤, v2 config를 만들었다면 별도로 지웁니다.

```bash
docker stack rm wk
docker stack rm hello
docker service ls
docker config rm hello_index_v2
```

전용 Swarm까지 해제하려면 실습 워커에서 각각 `docker swarm leave`를 실행한 뒤, 마지막으로 실습 매니저에서 `docker swarm leave --force`를 실행합니다.

## 언제 Docker Swarm 대신 Compose나 Kubernetes를 선택할 것인가

Docker Swarm은 별도 컨트롤 플레인 바이너리를 설치하지 않고 `docker swarm init`만으로 다중 노드 복제, 롤링 업데이트, `ingress` 라우팅 메시를 바로 쓸 수 있다는 점이 강점입니다. 하지만 다음 상황에서는 Swarm을 억지로 확장하기보다 다른 도구를 선택하는 편이 운영 비용이 낮습니다.

- **단일 호스트로 충분한 소규모 서비스·로컬 개발**: 노드가 한 대뿐이라면 오버레이 네트워크와 Raft 쿼럼, Compose v3 제약(`build` 미지원 등)을 감수할 이유가 없습니다. 단독 Docker Compose가 훨씬 단순합니다.
- **CPU/메모리·커스텀 지표 기반 자동 스케일링(HPA)이나 복잡한 워크로드가 필요한 경우**: Swarm에는 내장 Horizontal Pod Autoscaler가 없고, `CronJob`·`StatefulSet`·CRD 기반 오퍼레이터 생태계도 지원하지 않습니다.
- **멀티 팀 RBAC, 세밀한 네트워크 정책(NetworkPolicy), 클라우드 관리형 제어 플레인이 필요한 경우**: 보안 격리와 생태계 확장이 핵심이라면 처음부터 Kubernetes(EKS/GKE/k3s)를 검토하는 편이 안전합니다.

| 비교 항목 | 단독 Docker Compose | Docker Swarm | Kubernetes |
| :--- | :--- | :--- | :--- |
| **적합한 규모** | 단일 호스트 · 로컬 개발 | 2~수십 대 소규모 멀티 노드 | 중·대규모 클러스터 · 멀티 팀 |
| **다중 노드 스케줄링 · 자동 복구** | 미지원 | **내장** (매니저 Raft 쿼럼) | **내장** (etcd · kube-scheduler) |
| **자동 스케일링 (HPA) · 오퍼레이터** | 미지원 | 미지원 (외부 스크립트 필요) | **네이티브 지원** (HPA · CRD) |
| **스토리지 마이그레이션** | 단일 호스트 로컬 볼륨 | 외부 볼륨 드라이버·DB 분리 필요 | CSI 드라이버 · PVC/StatefulSet |
| **초기 학습·운영 복잡도** | 매우 낮음 | 낮음 (`docker` CLI 그대로 사용) | 높음 (컨트롤 플레인·애드온 관리) |

운영 환경에 Swarm 스택을 배포하기 전 아래 네 가지를 점검합니다.

- [ ] 매니저 노드를 홀수(3대 또는 5대)로 구성해 단일 매니저 장애 시에도 Raft 쿼럼을 유지할 수 있는가?
- [ ] `mode: ingress`로 게시한 포트가 `ufw`를 우회해 외부에 노출되지 않도록 사설망·클라우드 방화벽 또는 `DOCKER-USER` 체인을 설정했는가?
- [ ] `restart_policy.condition`과 이미지의 기본 정지 신호(`SIGQUIT` 등) 조합이 의도한 종료 코드에서 task 교체를 일으키는지 확인했는가?
- [ ] 쓰기 데이터가 있는 서비스에 기본 `local` 볼륨을 그대로 붙이지 않고, 노드 배치 제약(`placement.constraints`)이나 외부 스토리지·관리형 DB로 분리했는가?

## 참고 자료

{% linkpreview "https://docs.docker.com/engine/swarm/how-swarm-mode-works/services/" %}
{% linkpreview "https://docs.docker.com/engine/swarm/manage-nodes/" %}
{% linkpreview "https://docs.docker.com/engine/swarm/admin_guide/" %}
