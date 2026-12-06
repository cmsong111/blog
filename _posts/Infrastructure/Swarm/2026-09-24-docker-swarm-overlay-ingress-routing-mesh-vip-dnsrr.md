---
title: "Docker Swarm Overlay 네트워크와 Ingress·VIP·DNSRR 동작 확인"
description: "Docker Swarm의 VXLAN Overlay 네트워크에서 VIP와 DNSRR 서비스 디스커버리 차이를 비교하고, Ingress Routing Mesh와 mode=host의 클라이언트 IP 보존 여부를 3노드 클러스터에서 검증합니다."
date: 2026-09-24 09:00:00 +0900
tags: [docker, networking, dns, architecture]
alt_url: /en/posts/docker-swarm-overlay-ingress-routing-mesh-vip-dnsrr/
mermaid: true
---

> Docker Swarm의 사용자 정의 Overlay 네트워크는 서로 다른 호스트의 태스크를 하나의 가상 서브넷으로 묶어 서비스명 기반 DNS와 IPVS 부하 분산을 제공합니다. 이 글에서는 3노드 클러스터에서 `vip`와 `dnsrr`의 디스커버리 차이를 확인하고, `mode=ingress`의 SNAT 동작과 `mode=host`의 클라이언트 IP 보존 차이를 실측 결과로 비교합니다.

> 아래 명령과 출력은 격리된 `docker:29-dind` 3노드 클러스터(`swarm-mgr1`, `swarm-wrk1`, `swarm-wrk2`, 내부 Docker Engine `29.10.1`, `linux/arm64`)와 별도 외부 클라이언트 컨테이너(`172.22.0.5`)에서 확인했습니다. 테스트 서비스는 `traefik/whoami:v1.10.3`, DNS 조회 클라이언트는 `alpine:3.21`을 사용했습니다.
{: .prompt-info }

## Overlay 네트워크와 VXLAN 멀티 호스트 통신

단일 호스트 환경에서는 [Docker 브릿지 네트워크와 DNS 기반 서비스 디스커버리](/posts/docker-network-bridge-service-discovery/)나 [Docker Compose의 internal·external 네트워크 격리](/posts/docker-compose-internal-external-network-isolation/)만으로 컨테이너 간 통신을 구성할 수 있습니다. 하지만 호스트가 두 대 이상으로 늘어나면 각 호스트의 브리지 서브넷이 분리되므로, 다른 노드에 배치된 컨테이너에 서비스 이름만으로 접근할 수 없습니다.

Docker Swarm은 이 문제를 VXLAN(UDP 4789) 기반의 Overlay 네트워크로 해결합니다. 각 노드의 Docker 데몬이 Gossip 프로토콜(TCP/UDP 7946)로 네트워크 상태와 태스크 IP 매핑을 동기화하고, 서로 다른 노드로 향하는 컨테이너 패킷을 VXLAN 프레임으로 캡슐화해 호스트 네트워크 위로 전달합니다. 컨테이너 입장에서는 같은 가상 서브넷(이번 실험에서는 `10.0.1.0/24`)에 연결된 것처럼 통신합니다.

먼저 사용자 정의 Overlay 네트워크를 만들고, VIP·DNSRR·`mode=host` 동작을 대조할 세 서비스를 배포합니다. `--attachable` 옵션을 붙이면 Swarm 서비스 태스크뿐 아니라 디버깅용 단독 컨테이너(`docker run --network app-overlay`)도 같은 네트워크에 참여시킬 수 있습니다. 또한 모든 서비스에 `--constraint 'node.role==worker'`를 지정해 매니저 노드(`swarm-mgr1`)에는 태스크가 0개 배치되도록 구성했습니다.

```bash
# 1) 사용자 정의 attachable overlay 네트워크 생성
docker network create --driver overlay --attachable app-overlay

# 2) VIP + Ingress Routing Mesh 서비스 (워커 전용 배치 → 매니저 태스크 0개)
docker service create --name who-vip \
  --network app-overlay --replicas 2 --endpoint-mode vip \
  --constraint 'node.role==worker' \
  --publish mode=ingress,published=8080,target=80 \
  traefik/whoami:v1.10.3

# 3) DNSRR 서비스 (VIP 없음; mode=ingress와 조합 불가)
docker service create --name who-dnsrr \
  --network app-overlay --replicas 2 --endpoint-mode dnsrr \
  --constraint 'node.role==worker' \
  traefik/whoami:v1.10.3

# 4) mode=host 포트 게시 서비스 (워커 전용 배치)
docker service create --name who-host \
  --network app-overlay --replicas 2 \
  --constraint 'node.role==worker' \
  --publish mode=host,published=8082,target=80 \
  traefik/whoami:v1.10.3
```

## VIP와 DNSRR 서비스 디스커버리 비교

Swarm 서비스의 엔드포인트 모드(`--endpoint-mode`)는 기본값인 `vip`와 `dnsrr`(DNS Round-Robin) 두 가지입니다.

- **`vip` 모드**: Swarm이 서비스마다 가상 IP(VIP)를 하나 할당합니다. 같은 Overlay 네트워크의 클라이언트가 서비스 이름을 조회하면 내장 DNS(`127.0.0.11`)가 단일 VIP를 반환하고, 실제 패킷은 각 노드의 커널 IPVS가 백엔드 태스크 IP로 분산합니다.
- **`dnsrr` 모드**: VIP를 할당하지 않습니다. 클라이언트가 서비스 이름을 조회할 때마다 내장 DNS가 현재 실행 중인 개별 태스크 IP 목록을 라운드로빈 순서로 직접 반환합니다.

`docker service inspect`로 `Endpoint.VirtualIPs` 필드를 비교하고, `app-overlay`에 붙인 `alpine:3.21` 컨테이너에서 `nslookup`을 실행한 결과는 다음과 같습니다.

```bash
# VirtualIPs 확인
docker service inspect who-vip --format '{{json .Endpoint.VirtualIPs}}'
docker service inspect who-dnsrr --format '{{json .Endpoint.VirtualIPs}}'

# app-overlay 내부에서 DNS 조회
docker run --rm --network app-overlay alpine:3.21 sh -c \
  'nslookup who-vip && nslookup tasks.who-vip && nslookup who-dnsrr'
```

```text
# VirtualIPs 비교
who-vip VirtualIPs:   [{"NetworkID":"ghdi5di...","Addr":"10.0.0.5/24"},{"NetworkID":"vfh5ur6...","Addr":"10.0.1.2/24"}]
who-dnsrr VirtualIPs: null

# Overlay 내부 DNS 조회 결과
Name: who-vip        Address: 10.0.1.2               # 단일 VIP
Name: tasks.who-vip  Address: 10.0.1.3, 10.0.1.4     # 개별 태스크 IP 2개
Name: who-dnsrr      Address: 10.0.1.8, 10.0.1.7     # VIP 없이 개별 태스크 IP 직접 반환
```

`who-vip`는 `ingress` 네트워크(`10.0.0.5/24`)와 `app-overlay`(`10.0.1.2/24`) 각각에 VIP를 부여받았습니다. `nslookup who-vip`는 단일 VIP(`10.0.1.2`)만 돌려주지만, 같은 컨테이너에서 `http://who-vip`로 6회 연속 요청을 보내자 커널 IPVS가 두 태스크(`10.0.1.3`, `10.0.1.4`)에 정확히 3회씩 균등 분산했습니다. `vip` 모드에서도 개별 태스크 IP 목록이 필요하다면 `tasks.<서비스명>`(`tasks.who-vip`)을 조회하면 됩니다.

반면 `who-dnsrr`은 `VirtualIPs`가 `null`이며, `nslookup who-dnsrr` 자체가 두 태스크 IP(`10.0.1.8`, `10.0.1.7`)를 직접 반환했습니다. 여기서 중요한 제약이 하나 있습니다. `dnsrr` 모드에는 VIP가 없으므로 `mode=ingress` 포트 게시와 함께 사용할 수 없습니다. 실제로 두 옵션을 조합해 서비스를 생성하면 데몬이 즉시 거부합니다.

```text
# --endpoint-mode dnsrr 와 --publish mode=ingress 조합 시 오류 (종료 코드 1)
Error response from daemon: rpc error: code = InvalidArgument desc = EndpointSpec: port published with ingress mode can't be used with dnsrr mode
```

따라서 외부 포트를 게시해야 하는 서비스에 `dnsrr`를 적용하려면 `mode=host` 포트 게시와 조합하거나, 앞단에 별도 리버스 프록시(HAProxy, NGINX, Traefik 등)를 두고 프록시가 내부 `dnsrr` 백엔드로 전달하도록 구성해야 합니다.

## Ingress Routing Mesh와 mode=host의 클라이언트 IP 차이

[Docker Swarm에서 서비스 복제와 노드 재배치 확인하기](/posts/docker-swarm-service-replicas/)에서 살펴본 것처럼, `mode=ingress`로 포트를 게시하면 클러스터의 모든 노드가 해당 포트를 열어 두고 요청을 받습니다. 요청을 받은 노드에 서비스 태스크가 없더라도, 해당 노드의 `ingress` 네트워크 샌드박스가 패킷을 받아 IPVS와 VXLAN을 거쳐 워커 노드의 태스크로 전달합니다.

반면 `mode=host`는 Routing Mesh를 우회하고 태스크가 실제로 실행 중인 노드의 호스트 포트에만 직접 바인딩합니다. 두 경로의 차이는 외부 클라이언트(`172.22.0.5`)의 패킷 흐름으로 비교하면 분명합니다.

```mermaid
flowchart TD
    C["외부 클라이언트 (172.22.0.5)"]
    M["swarm-mgr1:8080 (태스크 0개)"]
    IG["ingress 샌드박스 (SNAT 10.0.0.2)"]
    W1["swarm-wrk1 태스크 (10.0.1.3)"]
    W2["swarm-wrk2 태스크 (10.0.1.4)"]
    WH["swarm-wrk1:8082 (mode=host)"]

    C -->|"Ingress :8080"| M
    M --> IG
    IG -->|"IPVS/VXLAN 분산"| W1
    IG -->|"IPVS/VXLAN 분산"| W2
    C -->|"Host :8082 직접 연결"| WH
```

실제로 외부 클라이언트 컨테이너(`172.22.0.5`)에서 매니저(`172.22.0.2`)와 워커(`172.22.0.3`, `172.22.0.4`)의 `:8080`(`mode=ingress`)과 `:8082`(`mode=host`)로 요청을 보내 응답 호스트명과 `RemoteAddr`을 확인했습니다.

```text
# [mode=ingress :8080] 태스크 0개인 swarm-mgr1(172.22.0.2:8080) 요청 4/4 성공
mgr1:8080 req#1: Hostname: 0e528cb68127 ... IP: 10.0.1.3 RemoteAddr: 10.0.0.2:42850
mgr1:8080 req#2: Hostname: 866d65d34bd8 ... IP: 10.0.1.4 RemoteAddr: 10.0.0.2:42860
wrk1:8080 req#1: Hostname: 0e528cb68127 ... IP: 10.0.1.3 RemoteAddr: 10.0.0.3:36580

# [mode=host :8082] 태스크 0개인 swarm-mgr1(172.22.0.2:8082) → 즉시 연결 거부 (종료 코드 1)
wget: can't connect to remote host (172.22.0.2): Connection refused

# [mode=host :8082] 태스크 있는 워커 직접 요청 → 해당 노드 태스크 응답 + 실제 클라이언트 IP 보존
wrk1:8082 req#1: Hostname: c0a2a6a91ad4 ... IP: 10.0.1.11 RemoteAddr: 172.22.0.5:45424
wrk2:8082 req#1: Hostname: 996c09043f3c ... IP: 10.0.1.10 RemoteAddr: 172.22.0.5:33628
```

관찰 결과를 정리하면 다음과 같습니다.

1. **`mode=ingress`(`:8080`)**: 태스크가 하나도 없는 `swarm-mgr1`로 보낸 4번의 요청이 모두 성공하며 워커 두 대의 태스크(`0e528cb68127`, `866d65d34bd8`)로 번갈아 전달됐습니다. 그러나 애플리케이션이 관찰한 `RemoteAddr`은 실제 클라이언트(`172.22.0.5`)가 아니라 요청을 수신한 노드의 `ingress` 샌드박스 IP(`10.0.0.2`, 워커로 보냈을 때는 `10.0.0.3`)였습니다. Ingress Routing Mesh가 패킷을 넘기는 과정에서 출발지 IP를 변환(SNAT)하기 때문입니다.
2. **`mode=host`(`:8082`)**: 태스크가 없는 `swarm-mgr1`은 포트 자체를 열지 않으므로 즉시 `Connection refused`가 발생했습니다. 대신 태스크가 떠 있는 `swarm-wrk1`과 `swarm-wrk2`로 직접 요청하면 해당 노드의 태스크가 바로 응답했고, `RemoteAddr`에 실제 클라이언트 IP인 `172.22.0.5`가 그대로 남았습니다.

## VIP vs DNSRR 및 Ingress vs mode=host 선택 기준

네트워크 구성은 내부 서비스 디스커버리(`vip` vs `dnsrr`)와 외부 포트 게시(`mode=ingress` vs `mode=host`) 두 축으로 나눠 결정하면 혼선을 줄일 수 있습니다.

| 비교 항목 | `--endpoint-mode vip` (기본) | `--endpoint-mode dnsrr` |
| :--- | :--- | :--- |
| **VIP 할당** | 네트워크별 단일 VIP 할당 | 할당 안 함 (`VirtualIPs: null`) |
| **DNS 응답** | 서비스명 → 단일 VIP (`tasks.<이름>`으로 개별 IP 조회) | 서비스명 → 개별 태스크 IP 목록 라운드로빈 |
| **부하 분산 주체** | 각 노드의 커널 IPVS | 클라이언트 또는 외부 리버스 프록시 |
| **`mode=ingress` 조합** | 가능 | 불가 (`InvalidArgument` 오류) |
| **적합한 용도** | 일반적인 내부 HTTP/TCP 서비스, 기본 Swarm 구성 | 자체 로드밸런서(HAProxy/NGINX) 연동, L7 헬스체크가 필요한 백엔드 |

| 비교 항목 | `mode=ingress` (기본) | `mode=host` |
| :--- | :--- | :--- |
| **태스크 없는 노드 응답** | 가능 (Routing Mesh가 워커로 전달) | 불가 (`Connection refused`) |
| **실제 클라이언트 IP** | 가려짐 (`10.0.0.x`로 Ingress SNAT) | 보존됨 (외부 클라이언트 IP 그대로 수신) |
| **노드당 다중 복제본** | 같은 노드에 여러 태스크 배치 가능 | 같은 호스트 포트 충돌 (노드당 최대 1개) |
| **적합한 용도** | 단순 외부 노출, 앞단 프록시 없는 소규모 클러스터 | 실제 IP가 필요한 리버스 프록시(`global` 배치), 외부 L4/L7 LB 뒤쪽 엔드포인트 |

**언제 쓰지 말아야 하는가**도 미리 선을 그어 두어야 합니다.

- **`mode=ingress`를 피해야 하는 경우**: IP 기반 Rate Limiting, 접근 제어, 감사 로그에서 실제 클라이언트 IP가 필수인데 앞단에 `X-Forwarded-For`나 PROXY protocol을 주입하는 외부 프록시가 없다면 `mode=ingress`를 쓰면 안 됩니다. 모든 요청이 `10.0.0.x` 내부 IP로 기록되어 정상 사용자까지 한꺼번에 차단될 수 있습니다.
- **`mode=host`를 피해야 하는 경우**: 외부 로드밸런서 없이 클러스터의 아무 노드로 들어오는 요청을 자동 분산해야 하거나, `replicated` 서비스에서 노드 수보다 많은 복제본을 띄워야 한다면 `mode=host`는 맞지 않습니다. 같은 노드에 두 번째 태스크가 스케줄링되는 순간 호스트 포트 충돌로 배치가 막히므로, 실무에서는 주로 `global` 모드 리버스 프록시(Traefik, NGINX 등)에만 `mode=host`를 부여하고 뒤쪽 백엔드는 Overlay 내부 통신으로 연결합니다.
- **`dnsrr`를 피해야 하는 경우**: 클라이언트가 JVM 기본 DNS 캐시처럼 DNS 조회 결과를 오래 캐싱한다면 태스크가 재배치된 뒤에도 종료된 IP로 요청을 보낼 수 있습니다. 별도 프록시나 짧은 TTL 갱신 로직이 없다면 기본 `vip` 모드를 유지하는 편이 안전합니다.

## 운영 함정과 적용 전 점검 항목

> **멀티 호스트 방화벽과 암호화 오버헤드 주의**: Swarm Overlay 네트워크가 노드 간에 정상 동작하려면 클러스터 노드 사이에 **TCP 2377**(매니저 관리), **TCP/UDP 7946**(Gossip 제어 평면), **UDP 4789**(VXLAN 데이터 평면)가 모두 열려 있어야 합니다. UDP 4789만 막혀 있으면 `docker service ls`는 `2/2` 정상으로 보이는데 다른 노드 태스크로 보내는 트래픽만 타임아웃이 발생합니다. 또한 `--opt encrypted`로 Overlay IPsec 암호화를 켜면 CPU 오버헤드와 VXLAN+IPsec 헤더로 인한 MTU 축소가 생기므로, 사설 VPC 내부인지 공용망 구간인지에 따라 선택해야 합니다.
{: .prompt-warning }

운영 환경에 Overlay와 포트 게시를 적용하기 전에 아래 네 가지를 점검합니다.

1. **노드 간 필수 포트 확인**: 모든 클러스터 노드 간 TCP/UDP 7946과 UDP 4789 통신이 보안 그룹이나 호스트 방화벽에서 허용되어 있는지 확인합니다.
2. **Ingress 포트 노출 범위 통제**: `mode=ingress`로 게시한 포트는 노드의 모든 IP에 열리고 Ubuntu UFW 규칙보다 앞선 iptables 체인을 탑니다. 공인 IP가 붙은 노드라면 클라우드 방화벽이나 `DOCKER-USER` 체인으로 외부 접근을 제한합니다.
3. **실제 클라이언트 IP 경로 설계**: 접근 로그나 IP 차단이 필요하다면 엣지 리버스 프록시(`global` 서비스)만 `mode=host`로 노출해 원본 IP를 받고, 내부 앱 서비스는 `app-overlay`로만 연결해 `X-Forwarded-For` 헤더를 전달합니다.
4. **긴 TCP 연결과 VIP 편중 점검**: `vip` 모드의 IPVS 분산은 연결(L4) 단위입니다. HTTP Keep-Alive를 오래 유지하거나 gRPC 단일 TCP 스트림을 쓰는 서비스는 새 태스크가 늘어나도 트래픽이 기존 태스크에 쏠릴 수 있으므로, 필요 시 커넥션 수명 제한이나 L7 프록시 + `dnsrr` 조합을 검토합니다.

## 참고 자료

{% linkpreview "https://docs.docker.com/engine/network/drivers/overlay/" %}

{% linkpreview "https://docs.docker.com/engine/swarm/ingress/" %}

{% linkpreview "https://docs.docker.com/engine/swarm/networking/" %}
