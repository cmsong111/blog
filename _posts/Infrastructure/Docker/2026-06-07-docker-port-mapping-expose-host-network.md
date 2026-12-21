---
title: "Docker EXPOSE와 -p 포트 매핑 차이 및 호스트 네트워크 설정"
description: "Dockerfile EXPOSE와 docker run -p 바인딩 차이를 docker inspect로 실측하고, 0.0.0.0 바인딩이 Ubuntu UFW 방화벽을 우회하는 원리(DOCKER-USER 체인)와 --network host 선택 기준을 정리합니다."
date: 2026-06-07 12:00:00 +0900
tags: [docker, networking, linux]
alt_url: /en/posts/docker-port-mapping-expose-host-network/
mermaid: true
---

> Dockerfile에 `EXPOSE 80`을 적어 두어도 호스트에서는 컨테이너로 접속할 수 없습니다. 반대로 `-p 8080:80`만 적으면 IPv4 `0.0.0.0`과 IPv6 `::`에 모두 바인딩되어 Linux 서버의 UFW 방화벽 규칙을 우회하고 외부 인터넷에 포트가 그대로 열릴 수 있습니다. `EXPOSE`, `-p 127.0.0.1`, `-p 0.0.0.0`의 실제 메타데이터와 포트 바인딩 차이를 로컬에서 확인하고, `--network host`와 `DOCKER-USER` 방화벽 제어 기준까지 정리했습니다.

> 본 글의 `docker inspect` 및 `curl` 실행 결과는 Docker Engine `29.9.3` (`linux/arm64`), `nginx:1.30-alpine` 환경에서 확인했습니다. UFW와 `iptables` `DOCKER-USER` 체인 설명은 Linux 호스트(Ubuntu/Debian) 기준입니다.
{: .prompt-info }

## EXPOSE는 포트를 열지 않는다: 메타데이터와 바인딩 실측

Docker를 처음 사용할 때 가장 흔히 오해하는 지시어가 `EXPOSE`입니다. Dockerfile에 `EXPOSE 8080`을 넣으면 호스트의 8080 포트가 자동으로 열린다고 생각하기 쉽지만, 실제로 **`EXPOSE`는 이미지 메타데이터에 "이 컨테이너가 런타임에 8080 포트를 리스닝할 예정"이라는 문서화 정보만 기록**할 뿐 호스트 네트워크에 어떤 포트도 게시(publish)하지 않습니다.

같은 `nginx:1.30-alpine` 이미지(내부에 `EXPOSE 80` 선언됨)를 세 가지 옵션으로 띄워 `docker inspect`로 실제 바인딩 차이를 비교했습니다.

```bash
# 1) EXPOSE만 있고 -p 없음
docker run -d --name demo-expose-only nginx:1.30-alpine

# 2) 루프백(127.0.0.1)에만 게시
docker run -d --name demo-pub-loopback -p 127.0.0.1:18081:80 nginx:1.30-alpine

# 3) 호스트 IP 생략(-p 18082:80) -> 모든 인터페이스(0.0.0.0, ::)에 게시
docker run -d --name demo-pub-all -p 18082:80 nginx:1.30-alpine

docker inspect --format 'expose-only: Exposed={{json .Config.ExposedPorts}} Ports={{json .NetworkSettings.Ports}}' demo-expose-only
docker inspect --format 'pub-loopback: Ports={{json .NetworkSettings.Ports}}' demo-pub-loopback
docker inspect --format 'pub-all: Ports={{json .NetworkSettings.Ports}}' demo-pub-all
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:18081/
```

```text
expose-only:  Exposed={"80/tcp":{}} Ports={"80/tcp":null}
pub-loopback: Ports={"80/tcp":[{"HostIp":"127.0.0.1","HostPort":"18081"}]}
pub-all:      Ports={"80/tcp":[{"HostIp":"0.0.0.0","HostPort":"18082"},{"HostIp":"::","HostPort":"18082"}]}
200
```

- `demo-expose-only`는 `ExposedPorts`에 `80/tcp`가 기록되어 있지만 `NetworkSettings.Ports`는 `null`입니다. 호스트에서는 접속할 수 없고, 같은 사용자 정의 브리지에 묶인 다른 컨테이너만 컨테이너 IP 또는 DNS 이름의 80 포트로 접근할 수 있습니다.
- `demo-pub-loopback`은 `127.0.0.1:18081`에만 바인딩되어 로컬 호스트 요청에 `200`을 반환합니다.
- `demo-pub-all`은 호스트 IP를 생략했을 뿐인데 `0.0.0.0`과 IPv6 `::` 양쪽 모두에 포트가 게시되었습니다.

참고로 `EXPOSE` 메타데이터가 실제 동작에 쓰이는 경우는 `docker run -P`(대문자 P) 옵션뿐입니다. `-P`를 주면 Docker가 이미지에 선언된 모든 `EXPOSE` 포트를 호스트의 임의 고번 포트(ephemeral port)에 자동 매핑합니다.

## -p 포트 매핑의 내부 경로: iptables DNAT와 docker-proxy

`-p 8080:80`처럼 포트를 게시하면 Linux 호스트에서는 두 가지 경로가 함께 구성됩니다.

1. **외부에서 들어오는 트래픽 (`iptables` NAT `PREROUTING` → `DOCKER` 체인)**: 호스트 외부 NIC로 들어온 `*:8080` 패킷은 커널 `netfilter`의 `PREROUTING` 단계에서 목적지 IP·포트가 컨테이너 브리지 IP(`172.17.0.2:80`)로 변환(DNAT)된 뒤, `FORWARD` 체인을 거쳐 `docker0`/`br-*` 인터페이스로 전달됩니다.
2. **호스트 로컬에서 보내는 트래픽 (`OUTPUT` 체인 / `docker-proxy`)**: 호스트 자체에서 `127.0.0.1:8080`으로 보낸 트래픽은 `OUTPUT` 체인의 DNAT 규칙 또는 사용자 공간 프로세스인 `docker-proxy`를 통해 컨테이너로 전달됩니다.

```mermaid
flowchart TD
    Ext["외부 클라이언트 요청<br/>(HostIP:18082)"] --> Pre["iptables PREROUTING<br/>DNAT -> 172.17.0.2:80"]
    Pre --> Fwd["iptables FORWARD 체인"]
    Fwd --> DUser["1. DOCKER-USER 체인<br/>(사용자 정의 차단 규칙 적용 지점)"]
    DUser --> Docker["2. DOCKER 체인<br/>(컨테이너 포트 허용)"]
    Docker --> Cont["컨테이너 eth0:80"]
    UFW["UFW 기본 규칙<br/>(INPUT 체인 — 우회됨!)"] -.->|"FORWARD 경로와 무관"| Pre
```

## 0.0.0.0 바인딩이 Ubuntu UFW 방화벽을 우회하는 이유

Linux 서버에서 `ufw default deny incoming`으로 80·443 포트만 열어 두고, 개발 편의상 PostgreSQL 컨테이너를 `-p 5432:5432`로 띄우는 순간 **UFW 설정과 무관하게 5432 포트가 외부 인터넷 전체에 그대로 노출**되는 사고가 매우 자주 발생합니다.

원인은 위 다이어그램의 패킷 경로 차이입니다.

- UFW가 관리하는 기본 인바운드 차단 규칙은 호스트 자체를 목적지로 하는 **`INPUT` 체인**에 걸립니다.
- 반면 Docker의 `-p 5432:5432`는 패킷이 `INPUT` 체인에 도달하기 전 `PREROUTING` 단계에서 컨테이너 IP로 DNAT해 버리고, 포워딩 경로인 **`FORWARD` 체인의 `DOCKER` 규칙**으로 바로 통과시킵니다.

이 위험을 막는 방법은 두 가지입니다.

1. **가장 안전하고 단순한 방법 — `127.0.0.1` 루프백 바인딩**: 앞단 리버스 프록시(Nginx, Caddy)나 SSH 터널을 통해 접근할 서비스, 그리고 DB·Redis는 반드시 `-p 127.0.0.1:5432:5432`처럼 호스트 IP를 `127.0.0.1`로 제한합니다.
2. **외부 접근을 특정 IP 대역에만 허용해야 할 때 — `DOCKER-USER` 체인 사용**: Docker는 `FORWARD` 체인에서 `DOCKER` 규칙보다 먼저 평가되는 **`DOCKER-USER`** 체인을 예약해 두며, 데몬이 재시작되어도 이 체인의 규칙은 덮어쓰지 않습니다.

```bash
# 예시: 외부 NIC(eth0)로 새로 유입되는(NEW) 트래픽 중 사내 망(10.0.0.0/8) 외 차단
sudo iptables -I DOCKER-USER -i eth0 -m conntrack --ctstate NEW ! -s 10.0.0.0/8 -j DROP
```

> **주의: `--ctstate NEW` 누락과 IPv6(`ip6tables`) 사각지대**
> `DOCKER-USER` 규칙에서 `-m conntrack --ctstate NEW` 조건을 빠뜨리면 컨테이너가 외부 API나 패키지 저장소로 먼저 보낸 요청의 응답(`ESTABLISHED,RELATED`) 패킷까지 모두 드롭되어 아웃바운드 통신이 끊깁니다. 또한 위 `docker inspect` 결과처럼 호스트 IP를 생략한 `-p`는 IPv6(`::`)에도 동시에 바인딩되므로, IPv6가 활성화된 Linux 서버에서는 `ip6tables`의 `DOCKER-USER` 체인도 함께 설정해야 방화벽 구멍이 남지 않습니다.
{: .prompt-warning }

## --network host 모드의 동작과 트레이드오프

`--network host`로 컨테이너를 실행하면 별도의 네트워크 네임스페이스(`netns`)와 `veth pair`, NAT 계층을 만들지 않고 **컨테이너가 호스트의 네트워크 스택을 그대로 공유**합니다. 컨테이너 안의 앱이 `8080` 포트에 바인딩하면 `-p` 옵션 없이도 호스트의 `8080` 포트가 바로 열립니다.

| 항목 | 브리지 + `-p 127.0.0.1` | 브리지 + `-p 0.0.0.0` | `--network host` |
| :--- | :--- | :--- | :--- |
| **네트워크 격리** | 격리됨 (로컬만 허용) | 격리됨 (외부 노출) | **격리 없음** (호스트 NIC 공유) |
| **NAT 오버헤드** | `iptables` DNAT 발생 | `iptables` DNAT 발생 | **없음** (최고 처리량·최저 지연) |
| **포트 충돌 위험** | 호스트 매핑 포트로 회피 가능 | 호스트 매핑 포트로 회피 가능 | **높음** (동일 포트 컨테이너 2개 불가) |
| **UFW `INPUT` 규칙 적용** | 로컬 한정이라 안전 | **우회됨** (`DOCKER-USER` 필요) | **정상 적용** (호스트 `INPUT` 통과) |
| **Docker Desktop 지원** | 지원 | 지원 | 기본 미지원 (Linux VM 호스트 공유, 별도 옵션 필요) |

**언제 `--network host`를 쓰지 말아야 하는가**를 분명히 두어야 합니다. 일반 Spring Boot API나 PostgreSQL·Redis 컨테이너에 `--network host`를 걸면 컨테이너 간 격리가 사라지고, 같은 포트를 쓰는 두 버전을 동시에 띄우는 블루/그린 배포나 로컬 멀티 인스턴스 테스트가 불가능해집니다. 게다가 macOS·Windows Docker Desktop에서는 컨테이너가 호스트 OS가 아닌 내부 Linux VM의 네트워크를 공유하므로 개발 환경과 운영 환경의 동작이 달라집니다. `--network host`는 초당 수십만 패킷을 처리하는 모니터링 에이전트(`node_exporter`), 대규모 동적 포트 범위가 필요한 WebRTC/RTP 미디어 서버, NAT 오버헤드를 없애야 하는 Linux 전용 고성능 프록시에서만 제한적으로 사용합니다.

## 실무 포트 바인딩 점검 체크리스트

배포 후에는 `ss -tlnp`와 외부 호스트에서의 포트 스캔으로 의도하지 않은 `0.0.0.0` 바인딩이 없는지 확인합니다. 컨테이너 내부 네트워크 네임스페이스에서 실제 리스닝 포트와 패킷을 추적하는 방법은 [netshoot 컨테이너를 활용한 Docker 네트워크 패킷 분석 및 디버깅](/posts/docker-network-debugging-netshoot/)에서 이어집니다.

컨테이너 네트워크 설정을 운영에 반영하기 전에 아래 네 가지를 점검합니다.

- [ ] 같은 사용자 정의 브리지 내부의 앱만 접근하는 DB·Redis·메시지 브로커 컨테이너에서 불필요한 `-p` 포트 게시를 제거했는가?
- [ ] 호스트 로컬이나 리버스 프록시(Nginx, Caddy) 뒷단에서 받는 서비스에 `-p 8080:8080` 대신 `-p 127.0.0.1:8080:8080`으로 루프백 IP를 명시했는가?
- [ ] 외부 트래픽을 직접 받아야 하는 Linux 서버에서 `DOCKER-USER` 체인(`iptables` 및 IPv6 사용 시 `ip6tables`)에 `-m conntrack --ctstate NEW` 기반 허용 규칙을 적용했는가?
- [ ] 배포 직후 호스트에서 `ss -tlnp`와 `docker ps`로 의도하지 않은 `0.0.0.0` 또는 `::` 바인딩이 열려 있지 않은지 검증했는가?

{% linkpreview "https://docs.docker.com/reference/dockerfile/#expose" %}
{% linkpreview "https://docs.docker.com/engine/network/packet-filtering-firewalls/" %}
{% linkpreview "https://docs.docker.com/engine/network/drivers/host/" %}
