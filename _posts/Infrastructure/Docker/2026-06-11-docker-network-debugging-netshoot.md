---
title: "netshoot 컨테이너를 활용한 Docker 네트워크 패킷 분석 및 디버깅"
description: "curl·ping·tcpdump가 없는 경량·distroless 운영 컨테이너에 nicolaka/netshoot을 --network container:<id>로 붙여 ss, ip, curl, tcpdump 패킷 분석을 수행하는 절차를 실측합니다."
date: 2026-06-11 12:00:00 +0900
tags: [docker, networking, troubleshooting]
alt_url: /en/posts/docker-network-debugging-netshoot/
mermaid: true
---

> 프로덕션 컨테이너 이미지는 보안을 위해 경량 Alpine이나 Distroless로 빌드하므로, 네트워크 장애가 났을 때 `docker exec`로 들어가도 `curl`, `dig`, `ss`, `tcpdump`가 하나도 없습니다. 대상 컨테이너를 재시작하거나 패키지를 설치하지 않고 `nicolaka/netshoot`을 `--network container:<id>`로 붙여 소켓 상태와 실제 TCP/HTTP 패킷을 캡처하는 절차를 로컬에서 확인했습니다.

> 본 글의 명령과 출력은 Docker Engine `29.9.3` (`linux/arm64`), `nginx:1.30-alpine` (Nginx `1.30.9`), `nicolaka/netshoot:latest` 환경에서 확인했습니다.
{: .prompt-info }

## 경량 운영 컨테이너에서 네트워크 디버깅이 막히는 이유

운영 중인 컨테이너 이미지를 경량화하고 공격 표면을 줄이다 보면 `ping`, `nslookup`, `tcpdump`, 심지어 `/bin/sh`조차 없는 환경이 표준이 됩니다. 장애가 발생했을 때 `docker exec`로 들어가 `apk add tcpdump`나 `apt-get install curl`을 치는 방식은 세 가지 이유로 위험하거나 아예 불가능합니다.

1. **Non-root·`--read-only` 격리**: 보안 강화된 운영 컨테이너는 패키지 설치 권한(`uid=0`)과 루트 파일시스템 쓰기 권한이 모두 막혀 있습니다.
2. **Distroless 이미지**: 셸과 패키지 매니저 자체가 이미지에 존재하지 않습니다.
3. **상태 오염(Configuration Drift)**: 실행 중인 컨테이너에 디버깅 도구를 설치했다가 지우지 못하면 불변 인프라 원칙이 깨집니다.

해결책은 대상 컨테이너 내부를 건드리지 않고, 네트워크 디버깅 도구가 모두 들어 있는 **임시 사이드카 컨테이너(`nicolaka/netshoot`)를 대상 컨테이너의 네트워크 네임스페이스(`netns`)에 붙였다가 종료 후 즉시 삭제(`--rm`)**하는 것입니다.

## --network container:<id> 네임스페이스 공유 원리

Docker의 `--network container:<대상>` 옵션은 새 컨테이너에 별도의 `netns`와 `veth pair`를 만들지 않고, **대상 컨테이너가 사용 중인 Linux 네트워크 네임스페이스를 그대로 공유**합니다.

```mermaid
flowchart TD
    subgraph SharedNetNS["공유 Network Namespace (target 컨테이너)"]
        LO["lo (127.0.0.1)"]
        ETH["eth0 (172.17.0.2/16)"]
        T["대상 앱 컨테이너<br/>(nginx / distroless Java — 도구 없음)"]
        N["임시 netshoot 컨테이너 (--rm)<br/>ss · ip · dig · curl · tcpdump"]
        T --> LO
        T --> ETH
        N --> LO
        N --> ETH
    end
```

두 컨테이너의 파일시스템과 PID 공간은 분리된 채 유지되지만, **IP 주소, 루프백(`127.0.0.1`), 라우팅 테이블, 리스닝 소켓, `eth0` 트래픽은 100% 동일하게 공유**됩니다. 따라서 `netshoot`에서 `curl http://127.0.0.1:80/`을 치면 대상 컨테이너가 루프백에 열어 둔 포트에 바로 닿고, `tcpdump`를 켜면 대상 컨테이너를 드나드는 모든 패킷을 그대로 볼 수 있습니다. 어떤 프로세스가 특정 포트를 열었는지(`ss -tlnp`)까지 확인해야 할 때만 `--pid container:<id>`를 추가로 붙이면 됩니다.

## netshoot으로 소켓·인터페이스·로컬 응답 실측하기

최소 이미지인 `nginx:1.30-alpine` 컨테이너(`demo-target`)를 실행해 두고, `nicolaka/netshoot`으로 네트워크 네임스페이스에 진입해 리스닝 소켓(`ss`), 인터페이스(`ip`), 로컬 HTTP 응답(`curl`)을 순서대로 점검했습니다.

```bash
docker run -d --name demo-target -p 127.0.0.1:18083:80 nginx:1.30-alpine

docker run --rm --network container:demo-target nicolaka/netshoot sh -c '
  ss -tln
  ip -br addr
  curl -sS -I http://127.0.0.1:80/ | head -n 3
'
```

```text
# ss -tln (대상 컨테이너가 실제로 연 리스닝 포트 확인)
State  Recv-Q Send-Q Local Address:Port Peer Address:Port
LISTEN 0      511          0.0.0.0:80        0.0.0.0:*
LISTEN 0      511             [::]:80           [::]:*

# ip -br addr (대상 컨테이너의 eth0 IP와 인터페이스 상태)
lo               UNKNOWN        127.0.0.1/8 ::1/128
eth0@if129       UP             172.17.0.2/16

# curl -sS -I http://127.0.0.1:80/
HTTP/1.1 200 OK
Server: nginx/1.30.9
Date: Fri, 18 Dec 2026 08:44:53 GMT
```

이 3단계 점검만으로 장애 원인의 절반 이상을 즉시 좁힐 수 있습니다.

- `ss -tln`에서 앱 포트가 `127.0.0.1:8080`에만 바인딩되어 있다면, 다른 컨테이너나 호스트 `-p` 매핑에서 접속이 거부되는 원인은 방화벽이 아니라 **애플리케이션 바인딩 주소(`0.0.0.0` 누락)**입니다.
- `curl http://127.0.0.1:80/`이 `200 OK`인데 외부에서 접속이 안 된다면, 앱은 정상이고 호스트 포트 매핑이나 리버스 프록시·방화벽 구간에 문제가 있다는 뜻입니다. (호스트 포트 바인딩과 UFW/`DOCKER-USER` 방화벽 우회 원리는 [Docker EXPOSE와 -p 포트 매핑 차이 및 호스트 네트워크 설정](/posts/docker-port-mapping-expose-host-network/)에서 별도로 정리했습니다.)

## tcpdump로 실시간 TCP 핸드셰이크와 HTTP 패킷 캡처하기

소켓과 라우팅이 정상인데도 간헐적 타임아웃이나 `Connection reset by peer`가 발생한다면 실제 와이어 위의 패킷을 봐야 합니다. `netshoot` 컨테이너 안에서 `tcpdump`를 걸고 요청을 발생시켰을 때의 실제 캡처 결과입니다.

```bash
docker run --rm --network container:demo-target nicolaka/netshoot sh -c '
  (sleep 1 && curl -sS http://127.0.0.1:80/ >/dev/null) &
  tcpdump -i lo -nn -c 4 "port 80" 2>&1
'
```

```text
listening on lo, link-type EN10MB (Ethernet), snapshot length 262144 bytes
08:45:12.645778 IP 127.0.0.1.42490 > 127.0.0.1.80: Flags [S], seq 4187959281, win 65495, options [mss 65495,sackOK,TS val 3725187279 ecr 0,nop,wscale 10], length 0
08:45:12.645793 IP 127.0.0.1.80 > 127.0.0.1.42490: Flags [S.], seq 3520600569, ack 4187959282, win 65483, options [mss 65495,sackOK,TS val 2882060698 ecr 3725187279,nop,wscale 10], length 0
08:45:12.645803 IP 127.0.0.1.42490 > 127.0.0.1.80: Flags [.], ack 1, win 64, options [nop,nop,TS val 3725187279 ecr 2882060698], length 0
08:45:12.645859 IP 127.0.0.1.42490 > 127.0.0.1.80: Flags [P.], seq 1:74, ack 1, win 64, options [nop,nop,TS val 3725187279 ecr 2882060698], length 73: HTTP: GET / HTTP/1.1
4 packets captured
```

패킷 플래그만 읽어도 장애 지점이 명확히 갈립니다.

| `tcpdump` 관측 패턴 | 의미와 1차 의심 지점 |
| :--- | :--- |
| `Flags [S]`만 반복되고 `[S.]` 응답 없음 | 방화벽(`DROP`), 잘못된 라우팅, 또는 다운된 목적지 IP |
| `Flags [S]` 직후 `Flags [R.]` (`RST`) 반환 | 목적지 호스트는 도달했으나 해당 포트에 리스닝 프로세스 없음 |
| 3-way handshake(`[S]→[S.]→[.]`) 후 `GET` 뒤 무응답 | 네트워크는 정상; 애플리케이션 스레드 고갈·DB 락·MTU 블랙홀 의심 |
| DNS(`port 53`) 질의 후 응답 5초 지연 | 업스트림 DNS 장애 또는 Alpine `musl` 병렬 쿼리 경합 |

외부 컨테이너나 호스트와 주고받는 트래픽을 캡처할 때는 `-i lo` 대신 `-i eth0` 또는 `-i any`를 사용하고, 패킷을 Wireshark로 정밀 분석해야 할 때는 `-w /tmp/capture.pcap`에 볼륨 마운트를 붙여 파일로 뽑아냅니다.

## 상황별 netshoot 진단 명령 치트시트

| 확인 목적 | `netshoot` 내부 실행 명령 |
| :--- | :--- |
| 리스닝 포트·소켓 상태 확인 | `ss -tln` (`--pid container:<id>` 병행 시 `ss -tlnp`로 프로세스명 표시) |
| 인터페이스·IP·MTU 확인 | `ip -br addr`, `ip link show eth0` |
| 라우팅 테이블·기본 게이트웨이 확인 | `ip route` |
| Docker 내장 DNS(`127.0.0.11`) 해석 점검 | `dig +short postgres`, `nslookup api-server` |
| DNS·TLS·TTFB 구간별 지연 측정 | `curl -w 'dns=%{time_namelookup}s tcp=%{time_connect}s ttfb=%{time_starttransfer}s\n' -o /dev/null -s http://target/` |
| 특정 포트 패킷 20개 캡처 | `tcpdump -i eth0 -nn -c 20 "port 5432"` |

### 도구별 선택 기준과 `netshoot`을 쓰지 말아야 하는 경우

모든 네트워크 장애에 `netshoot`을 띄울 필요는 없습니다. 호스트 접근 권한과 오케스트레이터 환경에 따라 더 가볍거나 안전한 대안을 선택합니다.

| 진단 방식 | 적합한 상황 | 장점 | 한계 |
| :--- | :--- | :--- | :--- |
| **`docker exec`** | 개발 환경·디버그 도구가 포함된 일반 이미지 | 별도 이미지 풀 없이 즉시 실행 | Non-root·`--read-only`·Distroless 운영 컨테이너에서 사용 불가 |
| **`netshoot` (`--network container:`)** | 단일 호스트 Docker의 경량·Distroless 운영 컨테이너 | 대상 컨테이너 무변경, `ss`/`dig`/`tcpdump` 등 종합 도구 제공 | 수백 MB 이미지 사전 미러링 필요, `CAP_NET_RAW` 권한 요구 |
| **호스트 `nsenter -t <pid> -n`** | Docker 이미지를 추가로 내려받을 수 없는 폐쇄망 리눅스 호스트 | 추가 컨테이너 생성 없이 호스트 바이너리로 `netns` 진입 | 호스트 root 권한과 호스트 측 도구 설치가 전제됨 |
| **`kubectl debug` 임시 컨테이너** | Kubernetes 클러스터의 Pod 네트워크 진단 | RBAC·감사 로그 체계 안에서 표준 Ephemeral Container 실행 | 단일 Docker 호스트에서는 사용할 수 없음 |

**`netshoot`을 쓰지 말아야 하는 경우**도 분명합니다. 대상 컨테이너가 `--network host`로 실행 중이라면 호스트와 네트워크 네임스페이스가 이미 같으므로 별도 `netshoot` 컨테이너를 띄우지 않고 호스트에서 바로 `ss`와 `tcpdump`를 실행하는 편이 안전합니다. 또한 간헐적 지연이나 에러율을 장시간 추적해야 하는 상황에서 `netshoot`으로 `tcpdump`를 상시 켜 두면 디스크와 CPU를 잠식합니다. 지속적인 트래픽 관측은 Prometheus 메트릭이나 eBPF 기반 관측 도구로 넘기고, `netshoot`은 **단기 재현과 패킷 수준 원인 확증**에만 한정해 사용하는 것이 원칙입니다.

## 운영 주의사항 및 점검 체크리스트

> 주의: 트래픽이 몰리는 운영 컨테이너의 네트워크 네임스페이스에 BPF 필터나 `-c` 패킷 수 제한 없이 `tcpdump`를 실행하면 `CAP_NET_RAW` 캡처 처리와 표준 출력 I/O가 급증해 서비스 지연이 악화될 수 있습니다. 또한 `--rm`을 빠뜨리면 디버깅 도구와 권한이 포함된 컨테이너가 호스트에 그대로 남게 됩니다.
{: .prompt-warning }

운영 호스트에서 `netshoot`을 붙이기 전과 종료 직후에는 아래 네 가지를 반드시 점검합니다.

- [ ] **일회성 실행(`--rm`) 지정**: 디버깅 셸을 종료하는 즉시 `netshoot` 컨테이너가 자동 삭제되도록 항상 `--rm`을 포함합니다.
- [ ] **패킷 캡처 범위 제한(`-c` + BPF 필터 + `-nn`)**: `tcpdump` 실행 시 `-c <개수>`로 상한을 두고 `"host 10.0.1.5 and port 5432"`처럼 구체적인 BPF 필터와 `-nn`(역방향 DNS 조회 비활성화)을 함께 적습니다.
- [ ] **폐쇄망 사전 미러링 및 태그 고정**: 장애 직전에 외부 Docker Hub에서 수백 MB 이미지를 받지 못할 수 있으므로, 사내 프라이빗 레지스트리에 검증된 버전 태그로 미리 미러링해 둡니다.
- [ ] **Kubernetes 환경은 `kubectl debug` 사용**: Kubernetes 클러스터에서는 호스트 Docker CLI 대신 `kubectl debug -it <pod> --image=nicolaka/netshoot` 임시 컨테이너로 동일한 네임스페이스 공유 디버깅을 수행합니다([Kubernetes CrashLoopBackOff·Pending·OOMKilled 진단 순서](/posts/kubernetes-crashloopbackoff-imagepullbackoff-pending-oomkilled/) 참고).

## 참고 자료

{% linkpreview "https://docs.docker.com/reference/cli/docker/container/run/#network" %}
{% linkpreview "https://github.com/nicolaka/netshoot" %}
{% linkpreview "https://www.tcpdump.org/manpages/tcpdump.1.html" %}
