---
title: "Docker Compose internal 네트워크 격리와 멀티 스택 external 연결"
description: "Docker Compose에서 external: true 공유 네트워크로 여러 스택을 서비스명으로 연결하고, internal: true로 DB 외부 아웃바운드를 차단하는 원리와 운영 함정을 실험으로 검증합니다."
date: 2026-09-29 09:00:00 +0900
tags: [docker, docker-compose, networking, dns, security]
alt_url: /en/posts/docker-compose-internal-external-network-isolation/
mermaid: true
---

> 리버스 프록시 스택과 API 스택을 별도 `compose.yaml`로 분리하면 서비스명 DNS 해석과 브리지 간 통신이 기본으로 막힙니다. `external: true` 네트워크로 필요한 스택만 연결하고 `internal: true`로 데이터베이스의 외부 아웃바운드까지 차단하는 구성과, 실무에서 자주 걸리는 `default` 네트워크 제외 동작을 로컬 실험으로 정리합니다.

> 본문의 모든 명령과 출력은 단일 호스트 Docker Engine `29.9.3`, Docker Compose `v5.7.1`의 기본 `bridge` 드라이버 환경에서 직접 실행해 확인했습니다.
{: .prompt-info }

---

## 1. 프로젝트가 다르면 기본 네트워크부터 격리됩니다

[Docker Compose 로컬 개발 환경 구축 글](/posts/docker-compose-spring-postgres-redis/)처럼 하나의 `compose.yaml` 안에서 앱과 DB를 함께 띄울 때는 서비스 이름만으로 통신이 바로 됩니다. Compose가 프로젝트마다 `<프로젝트명>_default` 브리지 네트워크를 만들고 모든 서비스를 자동으로 붙이기 때문입니다.

반면 Nginx 같은 리버스 프록시(`stack-edge`)와 백엔드 애플리케이션(`stack-api`)을 서로 다른 디렉터리와 저장소로 나누어 운영하면 상황이 달라집니다. 두 프로젝트가 각자의 기본 브리지 네트워크를 만들기 때문에 같은 호스트 위에 떠 있어도 컨테이너끼리 서로를 찾지 못합니다.

먼저 아무 네트워크 설정도 없는 최소 스택 두 개를 각각 다른 폴더에 두고 기동해 보았습니다.

```yaml
# stack-edge/compose.yaml
services:
  edge:
    image: nginx:1.27-alpine
    ports:
      - "18610:80"
```

```yaml
# stack-api/compose.yaml
services:
  api:
    image: nginx:1.27-alpine
```

두 스택을 띄운 뒤 네트워크 목록을 조회하고, `edge` 컨테이너에서 `api`로 DNS 조회와 HTTP 호출을 시도했습니다.

```text
$ docker network ls --filter "name=stack-" --format "table {{.Name}}\t{{.Driver}}\t{{.Scope}}"
NAME                 DRIVER    SCOPE
stack-api_default    bridge    local
stack-edge_default   bridge    local

$ docker compose -f stack-edge/compose.yaml exec -T edge nslookup api
Server:		127.0.0.11
Address:	127.0.0.11:53

Non-authoritative answer:

** server can't find api: NXDOMAIN
# exit code: 1

$ docker compose -f stack-edge/compose.yaml exec -T edge curl -sS -o /dev/null -w '%{http_code}\n' http://api
curl: (6) Could not resolve host: api
000
# exit code: 6

$ docker compose -f stack-edge/compose.yaml exec -T edge curl -sS --connect-timeout 2 -o /dev/null -w '%{http_code}\n' http://172.26.0.2
000
curl: (28) Connection timed out after 2008 milliseconds
# exit code: 28
```

핵심은 두 가지입니다.

1. **임베디드 DNS 범위 격리**: `edge` 컨테이너는 Docker 임베디드 DNS(`127.0.0.11`)로 자기 네트워크 안의 `edge`는 정상 해석하지만, 다른 브리지(`stack-api_default`)에 있는 `api`는 `NXDOMAIN`으로 실패합니다.
2. **직접 IP 통신 차단**: `api`의 실제 IP(`172.26.0.2`)를 직접 지정해도 `curl`이 2초 타임아웃(exit `28`)으로 막힙니다. 사용자 정의 브리지 간 트래픽을 Docker가 격리하기 때문입니다. 브리지와 `127.0.0.11` DNS의 내부 동작은 [Docker 브릿지 네트워크와 DNS 서비스 디스커버리 글](/posts/docker-network-bridge-service-discovery/)에서 자세히 다루었습니다.

---

## 2. external 네트워크로 멀티 스택을 연결하고 별칭을 지정하는 법

서로 다른 Compose 프로젝트가 서비스 이름으로 통신하게 하려면, 두 스택이 공통으로 참조하는 **외부 공유 네트워크**(`external: true`)를 두는 편이 깔끔합니다. 이때 가장 먼저 마주치는 실수가 네트워크를 미리 만들지 않고 `docker compose up -d`를 실행하는 경우입니다.

```text
$ docker compose -f stack-edge/compose.yaml up -d
network shared-edge-net declared as external, but could not be found
# exit code: 1
```

`external: true`는 "이 네트워크의 생성과 삭제는 현재 Compose 파일의 책임이 아니다"라는 선언입니다. 따라서 배포 스크립트나 최초 초기화 단계에서 `docker network create`로 먼저 만들어 두어야 합니다.

```bash
docker network create shared-edge-net
```

이제 양쪽 `compose.yaml`에 `shared-edge-net`을 연결합니다. 여러 스택이 하나의 공유 네트워크를 함께 쓸 때는 서비스 이름 충돌을 피하거나 호출 도메인 역할을 드러내기 위해 `aliases`를 지정해 두면 관리가 편합니다.

```yaml
# stack-edge/compose.yaml
services:
  edge:
    image: nginx:1.27-alpine
    ports:
      - "18610:80"
    networks:
      - shared-edge-net

networks:
  shared-edge-net:
    external: true
```

```yaml
# stack-api/compose.yaml
services:
  api:
    image: nginx:1.27-alpine
    networks:
      shared-edge-net:
        aliases:
          - orders-api

networks:
  shared-edge-net:
    external: true
```

두 스택을 다시 기동한 뒤 `edge`에서 `api`와 별칭 `orders-api`를 각각 조회해 보았습니다.

```text
$ docker compose -f stack-edge/compose.yaml exec -T edge getent hosts api
172.22.0.3        api  api

$ docker compose -f stack-edge/compose.yaml exec -T edge getent hosts orders-api
172.22.0.3        orders-api  orders-api

$ docker compose -f stack-edge/compose.yaml exec -T edge curl -sS -I http://api | head -n 5
HTTP/1.1 200 OK
Server: nginx/1.27.5
Date: Sat, 05 Dec 2026 05:45:57 GMT
Content-Type: text/html
Content-Length: 615
```

`docker network inspect shared-edge-net`으로 확인하면 두 프로젝트의 컨테이너가 같은 `172.22.0.0/16` 서브넷에 나란히 배치된 것을 볼 수 있습니다.

```json
{
  "Name": "shared-edge-net",
  "Scope": "local",
  "Driver": "bridge",
  "IPAM": {
    "Config": [
      {
        "Subnet": "172.22.0.0/16",
        "Gateway": "172.22.0.1"
      }
    ]
  },
  "Internal": false,
  "Containers": {
    "49382da9b947": {
      "Name": "stack-api-api-1",
      "IPv4Address": "172.22.0.3/16"
    },
    "6010c2531b77": {
      "Name": "stack-edge-edge-1",
      "IPv4Address": "172.22.0.2/16"
    }
  }
}
```

> `docker compose down -v`를 실행해도 Compose는 `external: true`로 선언된 `shared-edge-net`을 삭제하지 않습니다. 프로젝트가 소유한 네트워크만 정리하고 외부 네트워크는 그대로 남기므로, 공유 네트워크 자체를 없애려면 모든 연결 스택을 내린 뒤 `docker network rm shared-edge-net`을 직접 실행해야 합니다.
{: .prompt-info }

---

## 3. internal 네트워크로 DB를 격리하는 원리와 라우팅 차이

멀티 스택을 공유 네트워크로 묶을 때 흔히 하는 실수가 데이터베이스까지 같은 공유 네트워크에 넣는 것입니다. 리버스 프록시(`edge`)는 `api`만 호출하면 충분하고, `db`에 직접 닿을 이유가 없습니다. 더 나아가 DB 컨테이너가 외부 인터넷으로 임의의 아웃바운드 연결을 열지 못하게 막아 두면 침해 사고 시 피해 반경을 줄일 수 있습니다.

이때 사용하는 옵션이 `internal: true`입니다. `api`만 양쪽 네트워크(`shared-edge-net`, `backend-isolated-net`)에 걸치고, `db`는 `backend-isolated-net`에만 단독 배치합니다.

```mermaid
flowchart TD
    subgraph Shared["shared-edge-net (external)"]
        Edge["edge (stack-edge)"]
        Api["api / orders-api"]
    end
    subgraph Isolated["backend-isolated-net (internal)"]
        Db["db (Redis 7)"]
    end
    Ext["외부 인터넷 (1.1.1.1)"]

    Edge -->|"HTTP 200"| Api
    Api -->|"TCP 6379"| Db
    Api -->|"default 경로 허용"| Ext
    Db -.->|"default 경로 없음"| Ext
```

`stack-api/compose.yaml`에 격리 네트워크와 Redis 컨테이너를 추가합니다.

```yaml
# stack-api/compose.yaml
services:
  api:
    image: nginx:1.27-alpine
    networks:
      shared-edge-net:
        aliases:
          - orders-api
      backend-isolated-net:

  db:
    image: redis:7-alpine
    networks:
      - backend-isolated-net

networks:
  shared-edge-net:
    external: true
  backend-isolated-net:
    internal: true
```

적용 후 통신 경계를 확인하면 `api → db`는 열리고, `edge → db`는 이름 조회와 직접 IP 접속이 모두 차단됩니다.

```text
$ docker compose -f stack-api/compose.yaml exec -T api nc -zv db 6379
db (172.26.0.2:6379) open
# exit code: 0

$ docker compose -f stack-edge/compose.yaml exec -T edge nc -zv -w 2 db 6379
nc: bad address 'db'
# exit code: 1

$ docker compose -f stack-edge/compose.yaml exec -T edge nc -zv -w 2 172.26.0.2 6379
nc: 172.26.0.2 (172.26.0.2:6379): Operation timed out
# exit code: 1
```

여기서 한 단계 더 들어가 `docker network inspect`와 컨테이너 내부 `ip route`를 나란히 비교해 보면 흥미로운 차이를 확인할 수 있습니다.

```text
$ docker network inspect stack-api_backend-isolated-net --format 'Name={{.Name}} Internal={{.Internal}} Subnet={{(index .IPAM.Config 0).Subnet}} Gateway={{(index .IPAM.Config 0).Gateway}}'
Name=stack-api_backend-isolated-net Internal=true Subnet=172.26.0.0/16 Gateway=172.26.0.1

$ docker compose -f stack-api/compose.yaml exec -T db ip route
172.26.0.0/16 dev eth0 scope link  src 172.26.0.2

$ docker compose -f stack-api/compose.yaml exec -T api ip route
default via 172.22.0.1 dev eth0
172.22.0.0/16 dev eth0 scope link  src 172.22.0.3
172.26.0.0/16 dev eth1 scope link  src 172.26.0.3
```

`docker network inspect`의 IPAM 출력만 보면 `Gateway=172.26.0.1`이 할당되어 있어 외부로 나갈 수 있을 것처럼 보입니다. 하지만 실제 `db` 컨테이너의 라우팅 테이블에는 `default via` 경로 자체가 주입되지 않습니다. 자기 서브넷(`172.26.0.0/16`) 내부 통신만 가능하고 서브넷 밖으로 나가는 기본 게이트웨이가 없는 상태입니다.

반면 `api`는 일반 브리지인 `shared-edge-net` 인터페이스를 통해 `default via 172.22.0.1 dev eth0` 경로를 가지고 있습니다. 실제로 외부 IP(`1.1.1.1:80`)와 도메인(`https://example.com`)으로 요청을 보내면 차이가 즉시 드러납니다.

```text
$ docker compose -f stack-api/compose.yaml exec -T db nc -zv -w 3 1.1.1.1 80
nc: 1.1.1.1 (1.1.1.1:80): Network unreachable
# exit code: 1

$ docker compose -f stack-api/compose.yaml exec -T db wget -T 3 -qO- https://example.com
wget: bad address 'example.com'
# exit code: 1

$ docker compose -f stack-api/compose.yaml exec -T api nc -zv -w 3 1.1.1.1 80
1.1.1.1 (1.1.1.1:80) open
# exit code: 0
```

> `internal: true` 네트워크에 속한 컨테이너라도 일반(비-internal) 네트워크를 하나 더 함께 연결하면 그 인터페이스의 `default` 경로를 통해 외부 통신이 열립니다. 위 예제에서 `api`가 `1.1.1.1:80`에 연결된 이유입니다. 아웃바운드를 차단할 DB·캐시 컨테이너는 `internal: true` 네트워크에만 단독으로 두고, 불필요한 호스트 포트 바인딩(`ports:`)도 제거해야 합니다. 호스트 포트 게시의 보안 경계는 [Docker 포트 바인딩과 EXPOSE 분석 글](/posts/docker-port-mapping-expose-host-network/)을 참고해 주세요.
{: .prompt-warning }

---

## 4. networks를 명시하면 default에서 빠지는 함정

Compose에서 네트워크를 분리하기 시작하면 가장 자주 겪는 장애가 있습니다. 같은 `compose.yaml` 안에 있는데도 특정 서비스끼리 갑자기 `NXDOMAIN`이 뜨며 통신이 끊어지는 현상입니다.

원인은 Compose Specification의 기본 규칙 때문입니다. **서비스에 `networks:` 항목을 하나라도 명시하면 Compose는 그 서비스를 프로젝트의 `default` 네트워크에 자동으로 붙이지 않습니다.**

기존 `stack-api/compose.yaml`에 `networks:`를 생략한 `worker` 서비스를 추가해 확인해 보았습니다.

```yaml
# stack-api/compose.yaml (일부 발췌)
  worker:
    image: alpine:3.21
    command: ["sleep", "infinity"]
```

컨테이너별 소속 네트워크를 조회하고 `worker`에서 `api`를 찾아보면 바로 실패합니다.

```text
$ docker inspect stack-api-api-1 stack-api-db-1 stack-api-worker-1 --format '{{.Name}} -> {{range $k, $v := .NetworkSettings.Networks}}{{$k}} ({{$v.IPAddress}}) {{end}}'
/stack-api-api-1 -> shared-edge-net (172.22.0.3) stack-api_backend-isolated-net (172.26.0.3)
/stack-api-db-1 -> stack-api_backend-isolated-net (172.26.0.2)
/stack-api-worker-1 -> stack-api_default (172.28.0.2)

$ docker compose -f stack-api/compose.yaml exec -T worker nslookup api
Server:		127.0.0.11
Address:	127.0.0.11:53

Non-authoritative answer:

** server can't find api: NXDOMAIN
# exit code: 1
```

`worker`는 `networks:`를 적지 않아 `stack-api_default`에만 연결되었고, `api`는 `shared-edge-net`과 `backend-isolated-net`을 명시하면서 `stack-api_default`에서 빠졌기 때문입니다.

해결은 단순합니다. `worker`도 명시적 네트워크에 넣거나, 프로젝트 기본 네트워크를 유지해야 하는 `api`의 `networks:` 목록에 `default:`를 명시적으로 추가합니다.

```yaml
# stack-api/compose.yaml (api 서비스 수정)
  api:
    image: nginx:1.27-alpine
    networks:
      default:
      shared-edge-net:
        aliases:
          - orders-api
      backend-isolated-net:
```

다시 적용하면 `api`가 `stack-api_default`(`172.28.0.3`)에도 함께 붙으면서 `worker → api` 통신이 즉시 복구됩니다.

```text
$ docker inspect stack-api-api-1 stack-api-db-1 stack-api-worker-1 --format '{{.Name}} -> {{range $k, $v := .NetworkSettings.Networks}}{{$k}} ({{$v.IPAddress}}) {{end}}'
/stack-api-api-1 -> shared-edge-net (172.22.0.3) stack-api_backend-isolated-net (172.26.0.3) stack-api_default (172.28.0.3)
/stack-api-db-1 -> stack-api_backend-isolated-net (172.26.0.2)
/stack-api-worker-1 -> stack-api_default (172.28.0.2)

$ docker compose -f stack-api/compose.yaml exec -T worker nc -zv api 80
api (172.28.0.3:80) open
# exit code: 0
```

---

## 5. 네트워크 구성 선택 기준과 적용 한계

실무에서는 모든 서비스를 하나의 공유 네트워크에 몰아넣기보다 역할에 따라 네트워크 경계를 나누는 편이 안전합니다.

| 구성 방식 | 적합한 상황 | DNS·라우팅 특성 | 수명 주기 관리 |
| :--- | :--- | :--- | :--- |
| **프로젝트 `default` 네트워크** | 단일 앱의 로컬 개발, 단순한 내부 서비스 묶음 | 같은 `compose.yaml` 내 `networks:` 미지정 서비스 자동 연결 | `docker compose down` 시 자동 삭제 |
| **커스텀 브리지 (일반)** | 같은 프로젝트 내 계층 분리(예: 프론트/백엔드) | 명시한 서비스만 연결, 외부 아웃바운드 허용 | `docker compose down` 시 자동 삭제 |
| **`external: true` 공유 네트워크** | 리버스 프록시 + 여러 독립 앱 스택 연결 | 서로 다른 프로젝트 간 서비스명·`aliases` 해석 | 사전 생성 필수, `down` 후에도 유지 |
| **`internal: true` 격리 네트워크** | DB·캐시·내부 전용 워커 보호 | `default via` 경로 미주입으로 외부 아웃바운드 차단 | `docker compose down` 시 자동 삭제 |

### 언제 이 방식을 쓰지 말아야 하는가

Compose의 `external`·`internal` 브리지 구성은 **단일 호스트(Single Host) 환경**을 전제로 합니다.

- **여러 서버에 걸친 컨테이너 통신이 필요할 때**: 기본 `bridge` 드라이버는 호스트 경계를 넘지 못합니다. 멀티 노드 환경이라면 Docker Swarm의 `overlay` 네트워크나 Kubernetes의 CNI·`NetworkPolicy`로 넘어가야 합니다.
- **세밀한 L4/L7 접근 제어가 필요할 때**: Compose 네트워크 격리는 "같은 브리지에 붙었는가" 수준의 망 분리만 제공합니다. 같은 네트워크 안에서 특정 서비스의 특정 포트나 HTTP 경로만 허용해야 한다면 리버스 프록시, 방화벽 규칙, 또는 Kubernetes `NetworkPolicy`가 필요합니다.
- **외부 패키지 설치나 외부 API 호출이 필요한 컨테이너**: `internal: true` 네트워크에 단독 배치하면 DNS 외부 조회와 아웃바운드 연결이 모두 막히므로, 실행 중 외부 웹훅이나 패키지 다운로드가 필요한 컨테이너에는 적용하면 안 됩니다.

---

## 6. 정리 및 실무 체크리스트

멀티 스택 Compose 환경에서 네트워크를 설계할 때는 배포 전 아래 항목을 점검해 두면 예상치 못한 연결 실패와 과도한 노출을 줄일 수 있습니다.

- [ ] **공유 네트워크 사전 생성 자동화**: `external: true` 네트워크는 최초 기동 전 `docker network create`가 실행되도록 배포 스크립트나 인프라 초기화 단계에 포함했는가?
- [ ] **서비스명 충돌 방지용 `aliases` 지정**: 여러 스택이 같은 공유 네트워크에 붙을 때 `api`나 `app`처럼 흔한 이름 대신 도메인별 별칭(`orders-api` 등)을 지정했는가?
- [ ] **DB 컨테이너의 단일 `internal: true` 배치**: 데이터베이스나 캐시 서비스가 일반 네트워크나 불필요한 호스트 `ports:`에 함께 물려 있지 않은지 `docker inspect`와 `ip route`로 확인했는가?
- [ ] **`networks:` 명시 서비스의 `default` 누락 점검**: 일부 서비스에만 `networks:`를 추가했다가 같은 스택의 기존 워커·사이드카와 통신이 끊어지지 않는지 확인했는가?

{% linkpreview "https://docs.docker.com/compose/how-tos/networking/" %}

{% linkpreview "https://docs.docker.com/reference/compose-file/networks/" %}
