---
title: "Docker 컨테이너 MTU 불일치 및 DNS 지연 트러블슈팅"
description: "호스트에서는 정상인데 컨테이너에서만 대용량 HTTP/TLS 요청이 멈추는 MTU 불일치(PMTU 블랙홀)를 로컬에서 재현하고, Alpine musl DNS 병렬 쿼리 지연 원인과 해결책을 정리합니다."
date: 2026-06-15 12:00:00 +0900
tags: [docker, networking, dns, troubleshooting]
alt_url: /en/posts/docker-mtu-dns-timeout-troubleshooting/
mermaid: true
---

> 호스트 OS에서 `curl`을 보내면 즉시 응답이 오는데, 컨테이너 안에서만 TLS 핸드셰이크나 대용량 JSON 응답이 멈추거나 외부 API 호출마다 정확히 5초가 지연되는 장애가 있습니다. 두 현상의 대표 원인인 **브리지 MTU 불일치(PMTU 블랙홀)**와 **Alpine(`musl libc`) DNS 병렬 쿼리 경합**을 로컬에서 직접 확인하고 진단·해결 절차를 정리했습니다.

> 본 글의 커스텀 브리지 MTU와 `ping -M do` 실측은 Docker Engine `29.9.3` (`linux/arm64`), `alpine:3.21` (`musl libc 1.2.5`), `nicolaka/netshoot:latest` 환경에서 확인했습니다.
{: .prompt-info }

## 호스트는 정상인데 컨테이너만 멈추는 두 가지 증상

컨테이너 네트워크 장애 중 원인을 찾기 가장 까다로운 유형은 **연결 자체가 거부되는(`Connection refused`) 장애가 아니라, 연결은 되지만 중간에 멈추거나 지연되는 장애**입니다. 실무에서 반복적으로 나타나는 두 가지 증상은 다음과 같습니다.

1. **MTU 불일치 (PMTU 블랙홀)**: `ping`이나 짧은 HTTP 헤더 요청은 정상 통과하는데, 인증서 크기가 큰 TLS 핸드셰이크(ServerHello)나 2KB 이상 JSON 응답에서 타임아웃으로 멈춥니다. 주로 AWS·GCP VPC, VPN(WireGuard/OpenVPN), VXLAN 오버레이처럼 호스트 인터페이스 MTU가 1500보다 작은 환경(1450, 1420, 1400 등)에서 Docker 기본 브리지 MTU(1500)를 그대로 쓸 때 발생합니다.
2. **DNS 5초 타임아웃 지연**: 외부 API나 사내 도메인 호출 시 평소엔 밀리초 단위인데 간헐적으로 정확히 5초가 추가됩니다. Alpine Linux(`musl libc`)의 병렬 A/AAAA DNS 질의가 Linux `conntrack` NAT 테이블에서 경합을 일으키거나, `ndots` 설정과 업스트림 DNS가 맞물릴 때 발생합니다.

## 원인 1: 브리지 MTU 불일치와 PMTU 블랙홀 구조

**MTU(Maximum Transmission Unit)**는 한 번에 전송할 수 있는 최대 IP 패킷 크기입니다. 호스트의 외부 NIC가 VPN·클라우드 캡슐화 때문에 MTU `1400`으로 제한되어 있는데 컨테이너 `eth0`와 `docker0` 브리지가 기본값 `1500`으로 설정되어 있으면, 컨테이너는 `1500`바이트 패킷에 DF(Don't Fragment) 비트를 세워 전송합니다.

```mermaid
flowchart TD
    C["컨테이너 eth0 (MTU 1500)<br/>1480B 페이로드 + 20B 헤더 = 1500B (DF=1)"] --> B["Docker 브리지 (MTU 1500)"]
    B --> H["호스트 NIC / VPN 터널 (MTU 1400)<br/>패킷 크기 초과 → 폐기"]
    H -.->|"ICMP Fragmentation Needed (방화벽 차단 시 유실)"| C
```

정상적인 네트워크라면 중간 라우터가 `ICMP Type 3 Code 4 (Fragmentation Needed)`를 되돌려 보내 송신자가 패킷 크기를 줄입니다(Path MTU Discovery). 하지만 클라우드 보안그룹이나 사내 방화벽이 ICMP를 일괄 차단하면 송신자는 패킷이 버려진 사실조차 모른 채 재전송만 반복하다 타임아웃에 빠집니다(**PMTU 블랙홀**).

## 커스텀 브리지 MTU와 ping -M do 실측

실제 MTU 경계에서 패킷이 정확히 어디서 통과하고 어디서 거부되는지, MTU `1400`짜리 사용자 정의 브리지를 만들어 확인했습니다. IP 헤더(20바이트) + ICMP 헤더(8바이트) = **28바이트**이므로, MTU `1400`에서 DF 비트를 켠 최대 ICMP 페이로드는 `1400 - 28 = 1372`바이트입니다.

```bash
docker network create --driver bridge -o com.docker.network.driver.mtu=1400 demo-mtu-net
docker run -d --name demo-mtu-srv --network demo-mtu-net alpine:3.21 sleep 30

# iputils ping(-M do 지원)이 포함된 netshoot으로 DF 경계 실측
docker run --rm --network demo-mtu-net nicolaka/netshoot sh -c '
  ip link show eth0 | head -n 2
  ping -c 1 -M do -s 1372 demo-mtu-srv | grep -E "bytes from|packets transmitted"
  ping -c 1 -M do -s 1373 demo-mtu-srv 2>&1 || echo "EXIT=$?"
'
```

```text
11: eth0@if140: <BROADCAST,MULTICAST,UP,LOWER_UP,M-DOWN> mtu 1400 qdisc noqueue state UP

# DF 페이로드 1372 (1372 + 28 = 1400 -> 통과)
1380 bytes from demo-mtu-srv.demo-mtu-net (172.26.0.2): icmp_seq=1 ttl=64 time=0.047 ms
1 packets transmitted, 1 received, 0% packet loss, time 0ms

# DF 페이로드 1373 (1373 + 28 = 1401 -> MTU 초과로 즉시 거부)
PING demo-mtu-srv (172.26.0.2) 1373(1401) bytes of data.
ping: sendmsg: Message too large
1 packets transmitted, 0 received, +1 errors, 100% packet loss, time 0ms
EXIT=1
```

> 실습에서 확인한 도구 주의사항: `alpine:3.21` 기본 BusyBox `ping`에는 `-M do` 옵션 자체가 없어 `ping: unrecognized option: M` 오류를 반환합니다. PMTU 이진 탐색 진단 시에는 [netshoot 컨테이너를 활용한 Docker 네트워크 패킷 분석 및 디버깅](/posts/docker-network-debugging-netshoot/)처럼 `iputils` `ping`이 들어 있는 `nicolaka/netshoot`을 사용해야 합니다.
{: .prompt-info }

### Docker 전역 및 네트워크별 MTU 맞추기

호스트 외부 NIC의 MTU(`ip link show eth0`로 확인, 예: `1450` 또는 `1400`)에 맞춰 Docker MTU를 낮춰 줍니다. 이때 **기본 브리지(`docker0`)**는 `/etc/docker/daemon.json`에서 설정하고, **사용자 정의 브리지와 Compose 네트워크**는 `daemon.json`의 `mtu`를 상속하지 않으므로 `driver_opts`에 `com.docker.network.driver.mtu`를 명시해야 합니다.

`/etc/docker/daemon.json` (기본 브리지 `docker0` 전용):

```json
{
  "mtu": 1400
}
```

```yaml
# compose.yaml (사용자 정의 브리지·Compose 네트워크용)
networks:
  app-net:
    driver: bridge
    driver_opts:
      com.docker.network.driver.mtu: "1400"
```

`daemon.json` 변경 후에는 `sudo systemctl restart docker`를 실행하고, Compose나 `docker network create`로 만든 기존 사용자 정의 브리지는 `driver_opts`를 추가한 뒤 네트워크를 재생성해야 새 MTU가 적용됩니다.

> 주의: `/etc/docker/daemon.json`에 `"mtu": 1400`만 넣고 Docker를 재시작해도 `docker compose`가 생성하는 사용자 정의 브리지 네트워크의 MTU는 여전히 `1500`으로 남습니다. 반대로 호스트 업링크가 정상적인 `1500`인데 근거 없이 MTU를 `1280` 이하로 과도하게 낮추면 패킷 분할 수와 헤더 오버헤드가 늘어 대용량 전송 처리량이 떨어지므로, 반드시 호스트 `ip link` 값과 `ping -M do` 실측치에 맞춰 설정해야 합니다.
{: .prompt-warning }

## 원인 2: Alpine(musl libc) DNS 병렬 쿼리와 5초 지연

Alpine 이미지(`alpine:3.21`, `musl libc 1.2.5`)에서 간헐적으로 발생하는 5초 지연은 `glibc`와 다른 **`musl` DNS 리졸버 동작**에서 비롯됩니다.

- **`musl`의 병렬 A/AAAA 쿼리**: `musl`은 호스트명을 해석할 때 IPv4(`A`)와 IPv6(`AAAA`) UDP 패킷을 **같은 출발지 포트에서 동시에** 내보냅니다.
- **Linux `conntrack` 경합**: 두 UDP 패킷이 거의 동시에 Linux 커널의 SNAT/MASQUERADE(`conntrack`) 테이블에 삽입되려 하면, 한쪽 패킷이 경합으로 드롭되고 클라이언트는 기본 DNS 타임아웃(5초)이 지난 뒤 재시도하면서 응답을 받습니다.
- **`resolv.conf` 옵션 무시**: `glibc`에서 우회책으로 쓰는 `options single-request-reopen`은 `musl` 리졸버에서 지원되지 않으므로 `/etc/resolv.conf`에 넣어도 효과가 없습니다.

실제 사용자 정의 브리지 안 `alpine:3.21`의 `/etc/resolv.conf`와 `musl` 버전을 확인하면 다음과 같습니다.

```bash
docker run --rm --network demo-mtu-net alpine:3.21 sh -c '
  ldd --version 2>&1 | head -n 2
  cat /etc/resolv.conf
'
```

```text
musl libc (aarch64)
Version 1.2.5

nameserver 127.0.0.11
options ndots:0
```

Docker Engine의 사용자 정의 브리지는 `options ndots:0`을 기본으로 넣어 불필요한 search-domain 반복 질의를 줄여 주지만, 여전히 IPv4/IPv6 병렬 쿼리와 `conntrack` 경합이 문제 되는 환경에서는 다음 대안 중 하나를 선택합니다.

| 해결 전략 | 동작 원리 | 장단점 |
| :--- | :--- | :--- |
| **Debian Slim 베이스 전환** (`eclipse-temurin:21-jre-noble` / `debian-slim`) | `glibc` 리졸버 사용 + `options single-request-reopen` 지원 | 이미지 용량이 수십 MB 늘지만 DNS·네이티브 호환성 문제 근본 해소 |
| **JVM IPv4 우선 강제** (`-Djava.net.preferIPv4Stack=true`) | IPv4만 사용하는 환경에서 불필요한 `AAAA` 병렬 질의 자체를 생략 | Alpine 이미지를 유지하면서 병렬 쿼리 경합 빈도를 크게 줄임 |
| **로컬/노드 DNS 캐시 (CoreDNS, NodeLocal DNSCache)** | `conntrack` NAT를 거치지 않는 로컬/TCP 경로로 DNS 처리 | Kubernetes 대규모 클러스터에서 표준 해법 |

이미지 크기 수십 MB를 아끼는 것보다 안정적인 DNS 해석과 네이티브 라이브러리 호환성이 중요한 운영 백엔드 서비스라면, Alpine을 고집하며 리졸버 우회 옵션을 덧붙이기보다 처음부터 `debian-slim`이나 `ubuntu-noble` 기반 `glibc` 런타임 이미지를 선택하는 편이 운영 비용을 줄입니다. 특히 외부 API 호출이 잦거나 IPv6 듀얼 스택 환경에서는 Alpine `musl` 베이스를 쓰지 않는 것이 안전한 기본값입니다.

## 장애 진단 순서와 운영 체크리스트

컨테이너 내부에서 통신 지연이나 멈춤이 발생했을 때 아래 네 가지 점검 항목을 순서대로 확인하면 원인을 빠르게 좁힐 수 있습니다.

- [ ] **구간별 시간 분해**: `curl -w 'dns=%{time_namelookup}s tcp=%{time_connect}s tls=%{time_appconnect}s ttfb=%{time_starttransfer}s\n' -o /dev/null -s https://target/`로 지연이 `dns`(5초)인지 `tls`/`ttfb`(MTU)인지 먼저 가릅니다.
- [ ] **호스트 vs 컨테이너 MTU 대조**: 호스트 `ip link`의 외부 NIC MTU와 컨테이너 `eth0` MTU가 다르면 `daemon.json`(기본 브리지)과 Compose `driver_opts`(사용자 정의 브리지)를 호스트 이하로 맞춥니다.
- [ ] **DF `ping` 경계 확인**: `netshoot`에서 `ping -c 1 -M do -s <MTU-28> <target>`으로 실제 경로의 최대 통과 크기를 확인하고, 수정 후 재검증합니다.
- [ ] **Alpine DNS 경합 대응**: `dns=5.0xxs` 패턴이 관측되면 `-Djava.net.preferIPv4Stack=true`를 적용하거나 `glibc` 기반 슬림 이미지 전환을 검토합니다.

## 참고 자료

{% linkpreview "https://docs.docker.com/engine/network/drivers/bridge/#options" %}
{% linkpreview "https://docs.docker.com/reference/cli/dockerd/#daemon-configuration-file" %}
{% linkpreview "https://wiki.musl-libc.org/functional-differences-from-glibc.html#Name-Resolver/DNS" %}
