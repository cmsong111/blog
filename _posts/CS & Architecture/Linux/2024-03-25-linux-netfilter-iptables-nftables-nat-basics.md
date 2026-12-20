---
title: "리눅스 Netfilter 훅 구조와 iptables·nftables, NAT 패킷 흐름"
description: "리눅스 Netfilter 5개 훅의 패킷 경로, DNAT와 SNAT/MASQUERADE 적용 위치, iptables-nft와 nftables 관계, conntrack 상태 추적과 운영 함정을 정리합니다."
date: 2024-03-25 12:00:00 +0900
tags: [linux, networking, security, troubleshooting]
alt_url: /en/posts/linux-netfilter-iptables-nftables-nat-basics/
mermaid: true
---

> 리눅스 서버에 방화벽 규칙을 넣었는데 호스트 포트는 막히고 Docker 컨테이너로 포워딩되는 포트는 그대로 열려 있거나, 포트 포워딩(DNAT) 규칙을 `INPUT` 체인에 걸어 동작하지 않는 문제는 커널 **Netfilter**의 5개 훅 순서를 알면 단번에 풀립니다. 패킷이 커널 안에서 거치는 훅 경로, `DNAT`/`SNAT` 위치, `iptables-nft`와 `nftables`의 관계, `conntrack` 기반 방화벽 설계를 정리합니다.

> 본 문서는 Linux Kernel 6.x (`Netfilter`, `nftables` / `iptables-nft`, `conntrack`) 환경을 기준으로 정리했습니다.
{: .prompt-info }

## 1. Netfilter 5개 훅과 커널 내부 패킷 경로

`iptables`, `nftables`, `ufw`, `firewalld`는 각각 별개의 방화벽 엔진이 아닙니다. 모두 리눅스 커널 네트워크 스택 안에 심어진 **Netfilter 프레임워크**를 제어하는 사용자 공간 인터페이스입니다.

패킷이 네트워크 카드(NIC)로 들어오거나 로컬 프로세스에서 생성되어 나갈 때 커널은 다섯 지점(Hook)에서 등록된 규칙을 평가합니다.

```mermaid
flowchart TD
    A["수신 패킷 (NIC) → PREROUTING (DNAT)"] --> B{"커널 라우팅 결정"}
    B -->|"로컬 호스트 대상"| C["INPUT → 로컬 프로세스"]
    B -->|"외부·컨테이너 대상"| D["FORWARD (경유 포워딩)"]
    E["로컬 송신 → OUTPUT"] --> F["POSTROUTING (SNAT / MASQUERADE)"]
    D --> F
```

이 흐름에서 가장 중요한 갈림길이 **`라우팅 결정`**입니다.

- **로컬 수신 경로**: `PREROUTING → 라우팅 → INPUT → 로컬 프로세스`
- **포워딩(라우터·컨테이너 브리지) 경로**: `PREROUTING → 라우팅 → FORWARD → POSTROUTING`
- **로컬 송신 경로**: `로컬 프로세스 → OUTPUT → POSTROUTING`

Docker 컨테이너에 `-p 8080:80`으로 포트를 공개하면, 외부에서 호스트의 8080 포트로 들어온 패킷은 `PREROUTING`에서 목적지 IP가 컨테이너 사설 IP(`172.17.0.x:80`)로 바뀝니다. 직후 라우팅 결정에서 "로컬 호스트가 아닌 다른 대상"으로 판정되므로 **`INPUT`을 거치지 않고 `FORWARD` 체인으로 직행**합니다. `ufw`나 `INPUT` 체인에서 8080을 막아도 Docker 포트가 외부에 그대로 노출되는 이유가 바로 이 경로 차이 때문입니다. Docker 포트 매핑과 호스트 네트워크 동작은 [Docker 포트 매핑, EXPOSE, Host 네트워크 동작 원리](/posts/docker-port-mapping-expose-host-network/)에서 별도로 다뤘습니다.

## 2. `filter` vs `nat` 테이블과 `DNAT` · `SNAT`/`MASQUERADE`

Netfilter 규칙은 역할별로 테이블을 나누어 관리합니다. 실무에서 핵심은 **`filter`**(허용/차단)와 **`nat`**(주소·포트 변환) 두 가지입니다.

| 변환 방식 | 변경 대상 | 적용 훅(체인) | 대표 사용 사례 |
| :--- | :--- | :--- | :--- |
| **`DNAT`** | 목적지 IP · 포트 | **`PREROUTING`** (로컬 발신은 `OUTPUT`) | 포트 포워딩, Docker `-p`, 로드밸런서 인입 변환 |
| **`SNAT`** | 출발지 IP · 포트 (고정 공인 IP) | **`POSTROUTING`** | 사설망 서버가 고정 공인 IP로 외부 통신 |
| **`MASQUERADE`** | 출발지 IP · 포트 (인터페이스 IP 동적 참조) | **`POSTROUTING`** | 컨테이너·DHCP 환경에서 외부 인터넷 출구 NAT |

`DNAT`가 반드시 `PREROUTING`에 있어야 하는 이유는 **목적지 주소를 먼저 바꿔야 직후의 라우팅 결정이 패킷을 올바른 대상(`FORWARD` 등)으로 보낼 수 있기 때문**입니다. 반대로 `SNAT`/`MASQUERADE`는 패킷이 어느 출력 인터페이스(`eth0` 등)로 나갈지 라우팅이 끝난 뒤 출발지 IP를 덮어써야 하므로 `POSTROUTING`에서 동작합니다.

## 3. `iptables-legacy`, `iptables-nft`, `nftables`의 관계

최신 Debian 12·Ubuntu 24.04·RHEL 9에서는 커널 내부 구현이 기존 `xtables`에서 **`nftables`**로 세대교체되었습니다. 다만 기존 스크립트와 Docker 호환성을 위해 `iptables` 명령어 자체는 유지하면서 내부 백엔드만 `nf_tables`로 연결해 둔 **`iptables-nft`**가 기본값인 경우가 많습니다.

```bash
# 1. 현재 시스템의 iptables가 legacy인지 nf_tables 백엔드인지 확인
iptables --version
# 예: iptables v1.8.9 (nf_tables)

# 2. filter / nat 테이블의 규칙과 패킷 매칭 카운터 확인
sudo iptables -L -n -v --line-numbers
sudo iptables -t nat -L -n -v --line-numbers

# 3. nftables 전체 규칙셋을 한 번에 읽기 (iptables-nft 규칙도 함께 표시됨)
sudo nft list ruleset
```

| 구분 | 커널 백엔드 | 특징 및 장점 | 주의사항 |
| :--- | :--- | :--- | :--- |
| **`iptables-legacy`** | `xtables` | 구형 커널·레거시 도구 호환 | 규칙 변경 시 전체 테이블 교체, IPv4(`iptables`)·IPv6(`ip6tables`) 분리 |
| **`iptables-nft`** | `nf_tables` | 익숙한 `iptables` CLI로 `nftables` 커널 사용 | 같은 호스트에서 `legacy`와 섞어 쓰면 규칙이 서로 안 보여 혼란 발생 |
| **`nftables` (`nft`)** | `nf_tables` | `inet` 패밀리로 IPv4/IPv6 통합, 원자적 규칙 교체, 집합(Set) 고속 조회 | 신규 서버·자동화 스크립트의 공식 표준 |

## 4. `conntrack` 상태 기반 방화벽과 규칙 설계

단순 패킷 필터링만으로는 외부 API에 요청을 보냈을 때 돌아오는 응답 패킷을 매번 포트별로 열어 주어야 해 관리가 불가능합니다. 리눅스 Netfilter는 **`conntrack`(Connection Tracking)** 모듈로 모든 TCP·UDP·ICMP 세션 상태를 커널 메모리에 추적합니다.

덕분에 `INPUT`과 `FORWARD` 상단에 "이미 성립된 연결(`ESTABLISHED,RELATED`)은 즉시 허용" 규칙 하나만 두면, 내가 밖으로 연 연결의 응답 패킷은 별도 포트 개방 없이 안전하게 통과합니다. 아래는 `nftables` 기준 최소한의 상태 기반 호스트 방화벽 뼈대입니다.

```nft
# /etc/nftables.conf (예시)
table inet filter {
    chain input {
        type filter hook input priority 0; policy drop;

        # 1. 루프백 및 기존 성립 연결 허용
        iif "lo" accept
        ct state established,related accept
        ct state invalid drop

        # 2. 필요한 서비스 포트만 최소 개방
        tcp dport { 22, 80, 443 } accept
    }

    chain forward {
        type filter hook forward priority 0; policy drop;
    }

    chain output {
        type filter hook output priority 0; policy accept;
    }
}
```

## 5. 방화벽 규칙 적용 시 피해야 할 패턴

- **`iptables-legacy`와 `iptables-nft` 혼용 금지**: 한 도구는 `legacy`에 규칙을 넣고 다른 도구(Docker 등)는 `nf_tables`에 규칙을 넣으면 `iptables -L`에서 일부 규칙이 보이지 않아 디버깅이 매우 어려워집니다. `update-alternatives --display iptables`로 호스트 전체 백엔드를 하나로 통일해야 합니다.
- **원격 SSH 작업 시 즉시 `policy drop` 적용 금지**: 원격 서버에서 `tcp dport 22 accept` 규칙이 먼저 들어가기 전에 기본 정책을 `drop`으로 바꾸면 그 즉시 SSH 세션이 끊겨 서버에서 영구 잠깁니다. 새 규칙을 적용할 때는 반드시 테스트 타이머(예: `at`으로 2분 뒤 롤백)나 `nft -c -f /etc/nftables.conf`(문법 사전 검사)를 거쳐야 합니다.

## 6. 운영 함정과 점검 체크리스트

> **대규모 트래픽 프록시·NAT 서버에서는 `nf_conntrack: table full, dropping packet` 오류를 조심하세요.** `conntrack` 테이블에는 기본 상한(`net.netfilter.nf_conntrack_max`)이 있어 초당 수만 건의 짧은 연결이 쏟아지면 테이블이 가득 차 신규 패킷이 조용히 드롭됩니다. `dmesg`와 `/proc/sys/net/netfilter/nf_conntrack_count`를 함께 관측하고 필요 시 상한을 조정해야 합니다.
{: .prompt-warning }

- [ ] **백엔드 통일 확인**: `iptables --version`과 `nft list ruleset`으로 호스트에 `legacy`와 `nf_tables` 규칙이 섞여 있지 않은지 확인했는가?
- [ ] **훅 위치 검증**: 호스트 자체 차단(`INPUT`)과 컨테이너·라우터 경유 트래픽(`FORWARD`)의 차이를 구분해 방화벽을 설계했는가?
- [ ] **패킷 카운터로 디버깅**: 규칙이 안 먹힐 때 `iptables -L -n -v` 또는 `nft`의 `counter`로 어느 규칙에서 패킷 수가 증가하는지 실측했는가?
- [ ] **`conntrack` 포화 감시**: NAT·컨테이너 호스트에서 `nf_conntrack_count / nf_conntrack_max` 비율을 모니터링하고 있는가?

### 참고 자료

{% linkpreview "https://wiki.nftables.org/wiki-nftables/index.php/Netfilter_hooks" %}

{% linkpreview "https://man7.org/linux/man-pages/man8/iptables.8.html" %}

{% linkpreview "https://docs.kernel.org/networking/nf_conntrack-sysctl.html" %}
