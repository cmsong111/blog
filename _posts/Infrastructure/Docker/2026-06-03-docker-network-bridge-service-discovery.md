---
title: "Docker 브리지 네트워크와 DNS 기반 서비스 디스커버리 동작 원리"
description: "Docker 기본 브리지(docker0)에서 컨테이너 이름 통신이 실패하는 이유와 사용자 정의 브리지의 내장 DNS(127.0.0.11), netns·veth pair 동작 원리를 로컬에서 실측합니다."
date: 2026-06-03 12:00:00 +0900
tags: [docker, networking, dns]
alt_url: /en/posts/docker-network-bridge-service-discovery/
mermaid: true
---

> 두 컨테이너를 `docker run --name`으로 띄운 뒤 서로 이름으로 통신하려 할 때, 기본 브리지(`docker0`)에서는 `NXDOMAIN`으로 실패하고 사용자 정의 브리지(User-Defined Bridge)에서만 정상 연결됩니다. 두 네트워크의 `/etc/resolv.conf`, 내장 DNS(`127.0.0.11`), `--network-alias` 동작을 로컬에서 직접 대조하고 커널 `veth pair` 구조까지 정리했습니다.

> 본 글의 명령과 출력은 Docker Engine `29.9.3` (`linux/arm64`), `nginx:1.30-alpine`, `alpine:3.21` 환경에서 확인했습니다.
{: .prompt-info }

## 컨테이너 이름으로 통신이 안 되는 이유: 기본 브리지의 한계

Docker를 처음 다룰 때 가장 자주 겪는 당황스러운 상황 중 하나는 분명 컨테이너 이름을 `--name db`나 `--name web`으로 지정했는데 다른 컨테이너에서 그 이름으로 접속하면 `bad address`나 `NXDOMAIN`이 떨어지는 문제입니다. [Docker 컨테이너 실행과 볼륨·바인드 마운트·브리지 네트워크 사용법](/posts/docker-container-volumes-networks/)에서 브리지 네트워크의 기본 사용법을 살펴봤다면, 이번에는 Docker Engine이 왜 기본 브리지와 사용자 정의 브리지에 전혀 다른 DNS 정책을 적용하는지 한 단계 더 깊게 확인합니다.

아무 `--network` 옵션 없이 컨테이너를 실행하면 Docker는 모든 컨테이너를 **기본 브리지(`bridge`, 호스트 인터페이스 `docker0`)**에 연결합니다. 기본 브리지는 하위 호환성을 유지하기 위해 레거시 동작을 그대로 남겨 두었으며, **컨테이너 이름을 해석하는 내장 DNS 서버를 제공하지 않습니다**. 따라서 같은 `172.17.0.0/16` 대역에 있더라도 IP 주소를 직접 알지 못하면 통신할 수 없고, 컨테이너가 재시작되어 IP가 바뀌는 순간 연결이 끊어집니다.

반면 `docker network create`로 만든 **사용자 정의 브리지(User-Defined Bridge)**나 Docker Compose가 프로젝트마다 자동 생성하는 전용 브리지에 연결하면 Docker Engine이 컨테이너 내부에 내장 DNS(`127.0.0.11`)를 붙여 컨테이너 이름과 별칭(Alias)을 동적으로 해석해 줍니다.

## Linux 네트워크 네임스페이스와 veth pair 동작 원리

컨테이너 간 패킷이 실제로 이동하는 경로를 이해하려면 Linux 커널의 두 가지 네트워크 프리미티브를 알아야 합니다.

- **Network Namespace (`netns`)**: 각 컨테이너는 독립된 네트워크 스택(자체 `lo`, `eth0`, IP 주소, 라우팅 테이블, `iptables` 규칙)을 가집니다. 그래서 컨테이너 A의 `localhost`와 컨테이너 B의 `localhost`, 그리고 호스트의 `localhost`는 완전히 다른 공간입니다.
- **veth pair (Virtual Ethernet Pair)**: 한쪽 끝으로 들어간 패킷이 다른 쪽 끝으로 그대로 나오는 가상 랜선입니다. Docker는 컨테이너를 띄울 때마다 `veth pair` 한 쌍을 생성해 한쪽은 컨테이너 내부 `eth0`에 꽂고, 반대쪽은 호스트의 리눅스 브리지(`docker0` 또는 `br-<id>`)에 연결합니다.

```mermaid
flowchart TD
    subgraph C1["컨테이너 A (netns A)"]
        A1["eth0 (172.26.0.3)<br/>/etc/resolv.conf -> 127.0.0.11"]
    end
    subgraph Host["호스트 Linux 커널"]
        BR["사용자 정의 브리지 (br-xxxx)<br/>L2 가상 스위치"]
        DNS["Docker 내장 DNS (127.0.0.11:53)"]
    end
    subgraph C2["컨테이너 B (netns B, alias: web-api)"]
        B1["eth0 (172.26.0.2)"]
    end
    A1 -->|"1. DNS 질의 (web-api)"| DNS
    DNS -->|"2. 172.26.0.2 응답"| A1
    A1 -->|"3. veth pair L2 전달"| BR
    BR -->|"4. veth pair 수신"| B1
```

같은 브리지에 묶인 두 컨테이너가 통신할 때는 호스트의 외부 NIC를 거치지 않고 커널 메모리 안의 브리지 스위치에서 바로 프레임이 전달됩니다. 서로 다른 브리지에 속한 컨테이너는 브리지 계층에서 격리되므로, 같은 호스트에 있더라도 의도치 않은 크로스 프로젝트 접근을 차단할 수 있습니다.

## 기본 브리지 vs 사용자 정의 브리지 실측 비교

두 네트워크의 차이를 `/etc/resolv.conf`와 `nslookup`으로 로컬에서 직접 비교했습니다.

### 1. 기본 브리지(`docker0`)에서 이름 해석 실패와 IP 통신

```bash
docker run -d --name demo-def-a nginx:1.30-alpine
docker run --rm --name demo-def-b alpine:3.21 sh -c '
  cat /etc/resolv.conf
  nslookup demo-def-a 2>&1 || echo "EXIT=$?"
'
```

```text
# default bridge /etc/resolv.conf
nameserver 192.168.65.7
# Based on host file: '/etc/resolv.conf' (legacy)

# nslookup demo-def-a
Server:		192.168.65.7
Address:	192.168.65.7:53

** server can't find demo-def-a: NXDOMAIN
EXIT=1
```

기본 브리지 컨테이너의 `/etc/resolv.conf`에는 Docker 내장 DNS가 없고 호스트의 업스트림 DNS(`192.168.65.7`)가 그대로 복사되어 있습니다. 외부 DNS 서버는 로컬 컨테이너 이름 `demo-def-a`를 알지 못하므로 즉시 `NXDOMAIN`을 반환합니다. 반면 `docker inspect`로 조회한 컨테이너 IP(`172.17.0.2`)로 직접 요청하면 응답을 받을 수 있습니다.

```bash
DEF_IP=$(docker inspect -f '{{range.NetworkSettings.Networks}}{{.IPAddress}}{{end}}' demo-def-a)
docker run --rm alpine:3.21 sh -c "wget -qO- http://$DEF_IP/ | grep -o '<title>.*</title>'"
```

```text
<title>Welcome to nginx!</title>
```

### 2. 사용자 정의 브리지에서 `127.0.0.11` DNS와 별칭 해석

이제 전용 브리지 네트워크 `app-net`을 만들고 `--network-alias web-api`를 부여해 같은 조회를 반복했습니다.

```bash
docker network create --driver bridge app-net
docker run -d --name demo-usr-a --network app-net --network-alias web-api nginx:1.30-alpine
docker run --rm --name demo-usr-b --network app-net alpine:3.21 sh -c '
  cat /etc/resolv.conf
  nslookup demo-usr-a
  nslookup web-api
  wget -qO- http://web-api/ | grep -o "<title>.*</title>"
'
```

```text
# user-defined bridge /etc/resolv.conf
nameserver 127.0.0.11
options ndots:0
# Based on host file: '/etc/resolv.conf' (internal resolver)
# ExtServers: [host(192.168.65.7)]

Server:		127.0.0.11
Address:	127.0.0.11:53
Name:	demo-usr-a
Address: 172.26.0.2

Server:		127.0.0.11
Address:	127.0.0.11:53
Name:	web-api
Address: 172.26.0.2

<title>Welcome to nginx!</title>
```

`/etc/resolv.conf`의 네임서버가 `127.0.0.11`로 바뀌면서 컨테이너 이름(`demo-usr-a`)뿐 아니라 네트워크 별칭(`web-api`)까지 `172.26.0.2`로 해석되었고, HTTP 요청도 정상 응답했습니다.

## Docker 내장 DNS(127.0.0.11) 동작과 서비스 디스커버리

`127.0.0.11`은 컨테이너 내부 루프백 인터페이스에 매핑된 Docker Engine의 내장 DNS 리졸버 주소입니다. 컨테이너에서 DNS 질의가 나가면 리눅스 커널의 `iptables` 규칙이 UDP/TCP 53번 트래픽을 Docker 데몬이 열어 둔 임의 포트로 전달하고, 데몬은 다음 순서로 응답을 결정합니다.

1. **동일 사용자 정의 네트워크 내부 이름·별칭 조회**: 현재 컨테이너가 속한 사용자 정의 브리지에 등록된 컨테이너 이름, 짧은 컨테이너 ID, `--network-alias`(Compose에서는 서비스명)가 일치하면 최신 컨테이너 IP를 즉시 반환합니다.
2. **외부 도메인 포워딩**: 내부 레지스트리에 없는 도메인(`api.github.com`, `repo1.maven.org` 등)은 `ExtServers`에 기록된 호스트 업스트림 DNS로 전달합니다.
3. **다중 복제본 라운드 로빈**: 같은 `--network-alias`를 공유하는 컨테이너가 여러 개 떠 있으면 내장 DNS가 여러 개의 A 레코드를 반환해 간단한 클라이언트 측 라운드 로빈 분산이 가능합니다.

| 비교 항목 | 기본 브리지 (`docker0`) | 사용자 정의 브리지 (`docker network create`) |
| :--- | :--- | :--- |
| **자동 DNS 이름 해석** | 미지원 (`--link` 레거시만 존재, 비권장) | **지원** (`127.0.0.11`, 이름·별칭 자동 해석) |
| **네트워크 격리** | 모든 미지정 컨테이너가 한 브리지에 혼재 | 네트워크 단위로 L2/L3 격리 |
| **실행 중 연결·해제** | 컨테이너 재시작 필요 | `docker network connect/disconnect`로 무중단 연결 가능 |
| **서브넷·MTU 커스텀** | 데몬 전역 설정(`daemon.json`) 변경 필요 | 네트워크별 `--subnet`, `-o com.docker.network.driver.mtu` 지정 가능 |

## 실무 Compose 적용과 자주 만나는 함정

Docker Compose는 별도 설정이 없어도 프로젝트마다 기본 사용자 정의 브리지(`<project>_default`)를 자동 생성하고, 각 서비스 이름을 네트워크 별칭으로 등록합니다. 그래서 Spring Boot 컨테이너에서 PostgreSQL 컨테이너로 접속할 때 `localhost:5432`가 아니라 서비스명 `postgres:5432`를 사용합니다.

실무에서 자주 겪는 네트워크 함정은 세 가지입니다.

- **컨테이너 내부에서 `localhost`로 다른 컨테이너 호출**: 컨테이너의 `localhost`는 자기 자신(해당 `netns`)을 가리킵니다. 호스트 IDE에서 띄운 앱은 `127.0.0.1:15432`로 접속하지만, Compose 내부 컨테이너끼리는 반드시 서비스명(`postgres:5432`)과 **컨테이너 내부 포트**를 써야 합니다.
- **서로 다른 Compose 프로젝트 간 DNS 실패**: 프로젝트 A와 프로젝트 B는 각각 별도의 기본 브리지를 가지므로 서비스명이 해석되지 않습니다. 멀티 스택 간 연결과 DB 격리는 [Docker Compose internal 네트워크 격리와 멀티 스택 external 연결](/posts/docker-compose-internal-external-network-isolation/)에서 다룬 `external: true` / `internal: true` 패턴을 사용합니다.
- **JVM DNS 캐시 TTL**: 과거 Java 버전이나 보안 매니저 환경에서는 DNS 결과를 오래 캐싱해 컨테이너가 재생성되어 IP가 바뀐 뒤에도 옛 IP로 접속을 시도할 수 있습니다. 최신 OpenJDK 기본값은 `networkaddress.cache.ttl=30`초이지만, 컨테이너 IP가 자주 바뀌는 환경에서는 애플리케이션 기동 옵션으로 TTL을 짧게(`-Dsun.net.inetaddr.ttl=5` 또는 `java.security` 설정) 점검해 두는 편이 안전합니다.

> 주의: Docker 사용자 정의 브리지는 기본적으로 `172.17.0.0/16`~`172.31.0.0/16` 대역에서 서브넷을 자동 할당합니다. 사내 VPN이나 AWS VPC CIDR과 대역이 겹치면 컨테이너에서 사내망 서버로 나가는 라우팅이 브리지로 빨려 들어가 통신이 끊기므로, `daemon.json`의 `default-address-pools`나 `--subnet`으로 겹치지 않는 대역을 명시해야 합니다.
{: .prompt-warning }

사용자 정의 브리지는 단일 호스트에서 가장 기본이 되는 선택이지만, 모든 상황에 맞는 것은 아닙니다. 서로 다른 물리 호스트의 컨테이너끼리 통신해야 한다면 브리지 대신 Swarm `overlay` 네트워크나 Kubernetes CNI가 필요합니다. 또한 초당 패킷 수가 극단적으로 높아 커널 NAT(iptables/nftables) 오버헤드를 없애야 하거나 호스트 인터페이스를 직접 모니터링하는 에이전트라면 `host` 네트워크를 검토해야 합니다.

## 운영 점검 체크리스트

운영 환경에 브리지 네트워크를 적용하기 전 아래 네 가지를 점검합니다.

- [ ] 단일 호스트라도 `docker run` 시 기본 브리지(`docker0`)를 쓰지 않고 명시적인 사용자 정의 브리지나 Compose 기본 네트워크에 연결했는가?
- [ ] 컨테이너 재생성 시 `/etc/hosts` IP가 어긋나는 레거시 `--link` 옵션을 모두 제거했는가?
- [ ] 같은 사용자 정의 브리지 내부 통신만 필요한 DB·캐시 컨테이너에서 불필요한 호스트 포트 게시(`-p`)를 생략했는가? (호스트 바인딩과 포트 노출 경계는 [Docker EXPOSE와 -p 포트 매핑 차이 및 호스트 네트워크 설정](/posts/docker-port-mapping-expose-host-network/)에서 이어서 정리합니다.)
- [ ] 사내 VPN·VPC CIDR과 충돌하지 않도록 `default-address-pools` 또는 커스텀 `--subnet`을 점검하고, 컨테이너 교체에 대비해 JVM·프록시의 DNS 캐시 TTL을 확인했는가?

## 참고 자료

{% linkpreview "https://docs.docker.com/engine/network/drivers/bridge/" %}
{% linkpreview "https://docs.docker.com/engine/network/#dns-services" %}
{% linkpreview "https://docs.docker.com/compose/how-tos/networking/" %}
