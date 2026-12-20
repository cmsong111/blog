---
title: "리눅스 네트워크 스택 기초와 DNS 리졸빙, ss·ip 진단"
description: "iproute2의 ip·ss 명령으로 네트워크 인터페이스·라우팅·소켓 상태를 읽는 방법, /etc/nsswitch.conf에서 /etc/hosts와 /etc/resolv.conf로 이어지는 DNS 해석 순서, 연결 실패 구간 분리 진단을 정리합니다."
date: 2024-03-18 12:00:00 +0900
tags: [linux, networking, dns, troubleshooting]
alt_url: /en/posts/linux-network-stack-sockets-dns-ss-ip/
mermaid: true
---

> 서버에서 외부 API 호출이 타임아웃 나거나 포트가 이미 사용 중이라는 오류가 떴을 때, `ifconfig`와 `netstat` 대신 현대 리눅스의 표준 도구인 `ip`와 `ss`를 쓰고 DNS 해석 경로(`/etc/nsswitch.conf` → `/etc/hosts` → `/etc/resolv.conf`)를 따라가면 원인이 빠르게 좁혀집니다. 네트워크 인터페이스·라우팅·소켓 진단과 DNS 리졸빙 구조를 정리합니다.

> 본 문서는 Linux Kernel 6.x (`iproute2` `ip`/`ss`, `glibc` NSS, Debian 12 / Ubuntu 24.04 LTS) 환경을 기준으로 정리했습니다.
{: .prompt-info }

## 1. 리눅스 네트워크 인터페이스와 `ip addr`, `ip route`

최신 Debian 12·Ubuntu 24.04·RHEL 9 배포판에서는 오래된 `net-tools`(`ifconfig`, `route`, `netstat`) 패키지가 기본 설치되어 있지 않습니다. 커널 네트워크 스택과 직접 통신하는 **`iproute2`(`ip`, `ss`)**가 공식 표준입니다.

서버나 컨테이너에서 자주 보게 되는 네트워크 인터페이스는 네 가지로 구분됩니다.

- **`lo` (Loopback, `127.0.0.1` / `::1`)**: 같은 호스트 내부 프로세스끼리 통신하는 가상 인터페이스입니다. 물리 NIC를 거치지 않고 커널 메모리 안에서 패킷이 되돌아옵니다.
- **물리/가상 NIC (`eth0`, `ens3`, `enp0s3`)**: 외부 네트워크와 연결되는 기본 인터페이스입니다.
- **`veth` (Virtual Ethernet Pair)**: 한쪽 끝으로 들어간 패킷이 반대쪽 끝으로 나오는 가상 랜선 쌍입니다. 컨테이너 네트워크 네임스페이스와 호스트 브리지를 잇는 핵심 부품입니다.
- **Bridge (`docker0`, `br-*`)**: 소프트웨어 L2 스위치 역할을 하며 여러 `veth` 인터페이스를 하나의 서브넷으로 묶습니다.

인터페이스 주소와 패킷이 실제로 어느 경로를 타는지 확인할 때는 다음 세 명령을 씁니다.

```bash
# 1. 인터페이스별 상태(UP/DOWN)와 IP 주소 확인
ip -br addr

# 2. 라우팅 테이블(기본 게이트웨이·서브넷 경로) 확인
ip route

# 3. 특정 목적지 IP로 패킷을 보낼 때 커널이 선택할 인터페이스(dev)와 출발지 IP(src) 즉시 검증
ip route get 1.1.1.1
```

특히 `ip route get <목적지IP>`는 라우팅 테이블이 여러 개이거나 VPN·Docker 브리지가 얽힌 호스트에서 "내 패킷이 실제로 어느 인터페이스로 나가는가"를 눈으로 계산하지 않고 커널 판단 결과를 그대로 받아볼 수 있어 실무에서 매우 유용합니다.

## 2. `netstat` 대신 `ss`를 써야 하는 이유와 핵심 플래그

`netstat`은 `/proc/net/tcp` 같은 텍스트 파일을 읽어 파싱하므로, 동시 TCP 연결이 수만 건인 서버에서 실행하면 락 경합과 파싱 부하 때문에 명령 자체가 수 초씩 멈출 수 있습니다. 반면 **`ss`(Socket Statistics)**는 커널의 `netlink`(`tcp_diag`) 소켓 인터페이스로 이진 데이터를 직접 읽어 와 수만 개 연결에서도 밀리초 단위로 끝납니다.

| 목적 | 권장 `ss` 명령 | 주목해서 볼 열 |
| :--- | :--- | :--- |
| **열려 있는 모든 TCP/UDP 리스닝 포트와 프로세스** | `ss -lntup` (`sudo` 권장) | `Local Address:Port`, `Process` |
| **특정 포트(8080) 리스닝 큐 백로그 포화 점검** | `ss -lnt '( sport = :8080 )'` | `Recv-Q`(현재 대기) vs `Send-Q`(상한) |
| **TCP 상태별 연결 수 분포 집계** | `ss -ant \| awk 'NR>1 {print $1}' \| sort \| uniq -c` | `ESTAB`, `TIME-WAIT`, `CLOSE-WAIT` |

- **`Local Address`가 `127.0.0.1:8080` vs `0.0.0.0:8080` (`*:8080`)**: 앱이 떠 있는데 외부에서 `Connection refused`가 난다면 `ss -lntup`에서 바인딩 주소가 `127.0.0.1`(로컬 전용)으로 묶여 있지 않은지 가장 먼저 확인합니다.
- **`CLOSE-WAIT` 급증**: 상대방이 연결을 닫았는데 내 애플리케이션이 소켓을 `close()`하지 않고 방치하고 있다는 신호입니다. TCP 상태 전이와 `TIME_WAIT` 재사용 원리는 [TCP 3-Way Handshake와 TIME_WAIT, 커넥션 재사용 원리](/posts/tcp-handshake-time-wait-connection-reuse/)에서 자세히 다뤘습니다.

## 3. 도메인은 어떻게 IP가 될까: `nsswitch.conf` → `hosts` → `resolv.conf`

애플리케이션이 `api.example.com` 같은 호스트 이름으로 연결을 시도하면, `glibc`의 `getaddrinfo()`는 곧바로 외부 DNS 서버에 묻지 않고 정해진 설정 파일 순서를 따릅니다.

```mermaid
flowchart TD
    A["애플리케이션 (getaddrinfo 호출)"] --> B["/etc/nsswitch.conf (hosts: 순서 확인)"]
    B -->|"1순위: files"| C["/etc/hosts 조회"]
    C -->|"매칭 없음"| D["2순위: dns (/etc/resolv.conf)"]
    D -->|"UDP/TCP 53 질의"| E["로컬 리졸버 또는 외부 DNS 서버"]
```

실제 Debian 12 환경에서 확인한 설정 파일은 다음과 같습니다.

```bash
grep '^hosts:' /etc/nsswitch.conf
cat /etc/resolv.conf
getent hosts localhost
```

```text
hosts:          files mdns4_minimal [NOTFOUND=return] dns

nameserver 127.0.0.1

::1             localhost
```

여기서 두 가지 실무 포인트가 중요합니다.

1. **`nslookup`/`dig`와 실제 앱의 결과가 다를 때**: `dig`와 `nslookup`은 `/etc/hosts`와 `nsswitch.conf`를 건너뛰고 `/etc/resolv.conf`의 DNS 서버에만 직접 질의합니다. 반면 실제 앱(JVM, `curl`, Python 등)은 `nsswitch.conf` 순서를 따르므로, 앱과 동일한 경로로 검증하려면 **`getent hosts <도메인>`**을 써야 합니다.
2. **`/etc/resolv.conf`의 `search`와 `ndots`**: `resolv.conf`에 `search svc.cluster.local ...`과 `options ndots:5`가 들어 있으면(Kubernetes Pod 기본값), 도메인 이름에 점(`.`)이 5개 미만일 때 외부 도메인에도 내부 검색 도메인을 하나씩 붙여 먼저 질의합니다. 짧은 도메인 호출이 많을 때 DNS 지연과 `conntrack` 부하가 커지는 대표 원인입니다. Docker 브리지와 MTU·DNS 타임아웃 트러블슈팅은 [Docker 네트워크 브리지와 서비스 디스커버리](/posts/docker-network-bridge-service-discovery/) 및 [Docker MTU와 DNS 타임아웃 트러블슈팅](/posts/docker-mtu-dns-timeout-troubleshooting/)에서 이어서 다뤘습니다.

## 4. 연결 실패 구간을 4단계로 분리해 진단하기

"외부 서버에 접속이 안 된다"는 증상은 계층을 나누어 확인해야 5분 안에 원인이 좁혀집니다.

```bash
# 1단계: DNS 해석이 되는지 (nsswitch + hosts + resolv.conf 전체 경로)
getent hosts api.example.com

# 2단계: 커널 라우팅 경로가 존재하는지
ip route get <해석된_IP>

# 3단계: TCP 3-Way Handshake가 성립하는지 (3초 타임아웃)
nc -vz -w 3 <해석된_IP> 443

# 4단계: 로컬 소켓 상태와 응답 지연 확인
ss -ant '( dport = :443 )'
```

- 1단계 실패 → `/etc/resolv.conf`의 `nameserver` 도달성 또는 방화벽 UDP 53 차단 점검
- 2단계 실패 → 기본 게이트웨이 누락 또는 서브넷 라우팅 충돌 점검
- 3단계 `Connection refused` → 상대 호스트까지 패킷은 닿았으나 대상 포트에서 프로세스가 리스닝하지 않음(또는 `REJECT`)
- 3단계 `Timed out` → 중간 방화벽·보안 그룹 `DROP`, 비대칭 라우팅, 또는 MTU 블랙홀 의심

## 5. `ping`만 믿고 진단하면 안 되는 이유

장애가 나면 습관적으로 `ping`부터 쳐 보고 "응답이 없으니 네트워크가 끊겼다"고 단정 짓기 쉽습니다. 하지만 클라우드 로드밸런서, 보안 그룹, 외부 API 게이트웨이는 보안 정책상 **ICMP Echo(`ping`)만 차단하고 TCP 443은 정상 허용**하는 경우가 매우 많습니다. 반대로 ICMP는 열려 있어도 TCP 대상 포트만 방화벽에 막혀 있을 수 있습니다. 따라서 서비스 연결성은 `ping`이 아니라 실제 프로토콜 포트(`nc -vz`, `curl -v --connect-timeout 3`)로 검증해야 합니다.

## 6. 운영 함정과 점검 체크리스트

> **`systemd-resolved`나 NetworkManager가 관리하는 서버에서 `/etc/resolv.conf`를 직접 편집하지 마세요.** `/etc/resolv.conf`가 `/run/systemd/resolve/stub-resolv.conf`를 가리키는 심볼릭 링크인 경우, 수동으로 수정해도 네트워크 재연결이나 재부팅 시 원래 값으로 덮어씌워집니다. `ls -l /etc/resolv.conf`로 관리 주체를 먼저 확인한 뒤 `netplan`이나 `resolved.conf`에서 변경해야 합니다.
{: .prompt-warning }

- [ ] **바인딩 주소 확인**: 서비스 기동 후 `ss -lntup`에서 의도한 주소(`0.0.0.0` vs `127.0.0.1`)와 포트로 리스닝 중인지 확인했는가?
- [ ] **앱과 동일한 DNS 경로 테스트**: `dig`만 보지 않고 `getent hosts`로 `/etc/hosts`와 `nsswitch.conf`가 반영된 실제 결과를 확인했는가?
- [ ] **프로토콜 기반 헬스 검증**: `ping` 대신 실제 서비스 포트(`nc -vz` / `curl`)와 `ip route get`으로 경로를 검증했는가?
- [ ] **`CLOSE-WAIT`·`Recv-Q` 모니터링**: `ss -lnt`의 `Recv-Q` 포화와 소켓 누수(`CLOSE-WAIT`)를 정기 점검 항목에 넣었는가?

### 참고 자료

{% linkpreview "https://man7.org/linux/man-pages/man8/ss.8.html" %}

{% linkpreview "https://man7.org/linux/man-pages/man8/ip-route.8.html" %}

{% linkpreview "https://man7.org/linux/man-pages/man5/nsswitch.conf.5.html" %}
