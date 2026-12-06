---
title: "Kubernetes Service 유형별 동작과 CoreDNS 서비스 디스커버리 원리"
description: "Kubernetes의 ClusterIP, NodePort, Headless Service가 EndpointSlice와 CoreDNS를 통해 Pod IP 교체에도 통신을 유지하는 원리를 kind 3노드 클러스터에서 검증합니다."
date: 2026-09-17 09:00:00 +0900
tags: [kubernetes, networking, dns, architecture]
alt_url: /en/posts/kubernetes-service-clusterip-nodeport-headless-coredns/
mermaid: true
---

> Kubernetes의 Pod는 장애 복구나 배포 때마다 새 IP로 교체되므로, 클라이언트가 Pod IP를 직접 호출하면 통신이 곧바로 끊어집니다. 이 글은 `ClusterIP`, `NodePort`, Headless Service가 `EndpointSlice`와 `CoreDNS`를 거쳐 트래픽을 전달하는 내부 구조와 실측 결과를 정리합니다.

> 본문의 모든 실습과 출력은 `kind v0.33.0` 기반 3노드 로컬 클러스터(Kubernetes `v1.37.0`, `kubectl v1.36.1`, CoreDNS `v1.14.6`, `containerd 2.3.4`)에서 직접 실행해 확인했습니다. 클라우드 로드밸런서 연동이 필요한 `type: LoadBalancer`와 `externalTrafficPolicy: Local`은 로컬 `kind` 단독 환경에서 실행하지 않았으며, 개념 비교 범위로 구분해 서술합니다.
{: .prompt-info }

## Pod IP가 매번 바뀌는 환경의 통신 문제

단일 호스트 Docker 환경에서는 사용자 정의 브리지 네트워크에 내장 DNS(`127.0.0.11`)가 붙어 컨테이너 이름으로 통신할 수 있습니다. 이 구조는 이전에 정리한 [Docker 브릿지 네트워크와 DNS 기반 서비스 디스커버리 동작 원리](/posts/docker-network-bridge-service-discovery/)에서 살펴보았습니다. 하지만 여러 노드에 걸쳐 Pod가 수시로 생성되고 삭제되는 Kubernetes에서는 단일 호스트 브리지 방식만으로 통신을 유지하기 어렵습니다.

Kubernetes는 모든 Pod에 클러스터 전역에서 고유한 IP를 할당합니다. 문제는 Pod가 불멸의 서버가 아니라 일회용 실행 단위라는 점입니다. Deployment가 관리하는 Pod가 장애로 재시작되거나 롤링 업데이트로 교체되면, 기존 IP는 사라지고 새 Pod에 다른 IP가 부여됩니다. 프론트엔드나 API 게이트웨이가 백엔드 Pod IP를 설정 파일에 고정해 두면 Pod가 교체되는 순간 연결이 실패합니다.

이 문제를 풀기 위해 Kubernetes는 **고정된 진입점(`Service`)**과 **변동하는 백엔드 목록(`EndpointSlice`)**, 그리고 **이름 해석(`CoreDNS`)**을 세 계층으로 분리했습니다. 클라이언트는 변하지 않는 서비스 이름이나 가상 IP만 바라보고, 실제 Pod IP 추적과 패킷 전달은 클러스터가 자동으로 갱신합니다.

## Service, EndpointSlice, CoreDNS의 내부 동작 원리

클라이언트 Pod가 `http://echo-svc`로 요청을 보낼 때 클러스터 내부에서는 네 단계가 순서대로 동작합니다.

```mermaid
flowchart TD
    A["클라이언트 Pod"] -->|"1. DNS 질의 (10.96.0.10)"| B["CoreDNS"]
    B -->|"2. ClusterIP 반환"| A
    A -->|"3. ClusterIP 패킷 전송"| C["kube-proxy 규칙"]
    D["EndpointSlice"] -.->|"Ready Pod IP 동기화"| C
    C -->|"4. DNAT 패킷 전달"| E["워커 노드 Pod"]
```

1. **Pod의 `/etc/resolv.conf`와 CoreDNS 질의**: `kubelet`은 Pod를 띄울 때 `/etc/resolv.conf`에 클러스터 DNS 주소(`kube-system/kube-dns`, 보통 `10.96.0.10`)와 `search` 도메인, `options ndots:5`를 주입합니다. 덕분에 같은 네임스페이스 안에서는 전체 도메인(`echo-svc.lab-d4-network.svc.cluster.local`) 대신 짧은 이름(`echo-svc`)만 호출해도 CoreDNS가 자동으로 완성해 조회합니다.
2. **Service의 가상 IP(`ClusterIP`)**: `Service`를 생성하면 컨트롤 플레인이 Service CIDR(`10.96.0.0/12` 등)에서 고정 가상 IP를 하나 할당합니다. 이 IP는 특정 네트워크 인터페이스에 바인딩된 실체 주소가 아니라 클러스터 내부 라우팅 규칙의 목적지 식별자입니다.
3. **EndpointSlice의 동적 추적**: `EndpointSlice` 컨트롤러(`discovery.k8s.io/v1`)는 `Service`의 `selector` 라벨과 일치하면서 `Ready` 상태인 Pod의 IP·포트를 실시간으로 수집합니다. 대규모 클러스터에서 단일 `Endpoints` 객체가 커지는 병목을 줄이기 위해 기본 조각(기본 최대 100개 엔드포인트) 단위로 나뉘어 갱신됩니다.
4. **`kube-proxy`의 패킷 전달(DNAT)**: 각 노드의 `kube-proxy`는 `Service`와 `EndpointSlice` 변경을 감시해 커널 수준 전달 규칙(`iptables`, `IPVS`, `nftables` 등)을 갱신합니다. 클라이언트 패킷이 `ClusterIP`로 향하면 커널이 목적지 IP를 `EndpointSlice`에 등록된 Ready Pod IP 중 하나로 변환(DNAT)해 해당 워커 노드로 보냅니다.

반면 `clusterIP: None`으로 선언한 **Headless Service**는 가상 IP를 할당하지 않고 `kube-proxy` 부하 분산도 거치지 않습니다. 대신 CoreDNS가 해당 `EndpointSlice`에 등록된 모든 Ready Pod의 IP를 여러 개의 A 레코드로 직접 응답합니다.

## Service 유형별 비교와 선택 기준

실무에서 자주 마주치는 네 가지 Service 유형을 구조와 선택 기준 관점으로 정리했습니다.

| 구분 | 가상 IP (`ClusterIP`) | CoreDNS A 레코드 | 접근 범위 | 트래픽 전달·SNAT | 주요 용도 |
| :--- | :---: | :--- | :--- | :--- | :--- |
| **`ClusterIP`** (기본값) | 할당됨 | 단일 `ClusterIP` 1개 | 클러스터 내부 전용 | `kube-proxy` L4 분산 | 내부 마이크로서비스 간 통신 |
| **`NodePort`** | 할당됨 + 전 노드 포트 개방 (`30000~32767`) | 단일 `ClusterIP` 1개 | 노드 IP:포트로 외부 접근 | 기본 `Cluster` 정책 시 타 노드 전달 및 SNAT 발생 | 로컬 개발·테스트, 외부 LB 앞단 백엔드 |
| **Headless (`clusterIP: None`)** | **없음 (`None`)** | 개별 Ready Pod IP 다수 | 클러스터 내부 전용 | 프록시 없음, 클라이언트가 Pod IP로 직접 연결 | StatefulSet(DB·Kafka), 클라이언트 측 로드밸런싱(gRPC) |
| **`LoadBalancer`** *(개념 비교)* | 할당됨 + 외부 IP 프로비저닝 | 단일 `ClusterIP` 1개 | 클라우드/외부 LB 경유 | 외부 LB → NodePort/직접 라우팅 | 퍼블릭 클라우드 L4 진입점, Gateway 앞단 |

선택할 때는 "어떻게 여는가"보다 **어느 유형을 쓰지 말아야 하는가**를 먼저 정해 두는 편이 안전합니다.

- **운영 HTTP/HTTPS 트래픽을 `NodePort`로 직접 노출하지 않습니다.** `30000~32767` 비표준 포트 제약이 있고, 특정 노드 장애 시 클라이언트가 노드 IP를 직접 바꿔야 하며, 경로 라우팅이나 TLS 종료 기능도 없습니다. 운영 환경에서는 앞단에 로드밸런서나 Gateway API를 두고 백엔드는 `ClusterIP`로 연결합니다.
- **일반적인 무상태(Stateless) HTTP API의 부하 분산 용도로 Headless Service를 쓰지 않습니다.** Headless는 DNS 응답에 Pod IP 목록을 넘길 뿐이므로, 클라이언트 런타임(JVM DNS 캐시, HTTP Keep-Alive 커넥션 풀 등)이 첫 번째 IP만 오래 붙잡고 있으면 트래픽이 한 Pod로 심하게 쏠립니다. 개별 Pod의 고정 네트워크 정체성이 필요한 StatefulSet이나 클라이언트 측 로드밸런서를 갖춘 gRPC 환경에 적합합니다.

## kind 3노드 클러스터에서 3종 Service 직접 검증하기

실제 동작 차이를 확인하기 위해 컨트롤 플레인 1대(`k8s-lab-control-plane`, `172.22.0.4`)와 워커 2대(`k8s-lab-worker` `172.22.0.2`, `k8s-lab-worker2` `172.22.0.3`)로 구성된 `kind` 클러스터를 사용했습니다. 컨트롤 플레인 노드의 `30080` 포트는 로컬 호스트 `18880` 포트로 매핑해 두었습니다.

### 1. Deployment와 3종 Service 배포

요청을 받은 Pod의 호스트명, IP, 발신 주소(`RemoteAddr`)를 그대로 출력하는 `traefik/whoami:v1.10.3` 이미지로 복제본 2개를 띄우고, 같은 라벨(`app: echo-app`)을 가리키는 `ClusterIP`, `NodePort`, Headless Service를 함께 선언합니다.

```yaml
# service-network.yaml
apiVersion: v1
kind: Namespace
metadata:
  name: lab-d4-network
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: echo-app
  namespace: lab-d4-network
spec:
  replicas: 2
  selector:
    matchLabels:
      app: echo-app
  template:
    metadata:
      labels:
        app: echo-app
    spec:
      containers:
        - name: whoami
          image: traefik/whoami:v1.10.3
          ports:
            - containerPort: 80
---
apiVersion: v1
kind: Service
metadata:
  name: echo-svc
  namespace: lab-d4-network
spec:
  type: ClusterIP
  selector:
    app: echo-app
  ports:
    - port: 80
      targetPort: 80
---
apiVersion: v1
kind: Service
metadata:
  name: echo-nodeport
  namespace: lab-d4-network
spec:
  type: NodePort
  selector:
    app: echo-app
  ports:
    - port: 80
      targetPort: 80
      nodePort: 30080
---
apiVersion: v1
kind: Service
metadata:
  name: echo-headless
  namespace: lab-d4-network
spec:
  clusterIP: None
  selector:
    app: echo-app
  ports:
    - port: 80
      targetPort: 80
```

매니페스트를 적용하고 Pod, Service, `EndpointSlice`를 한 번에 조회합니다.

```bash
kubectl apply -f service-network.yaml
kubectl -n lab-d4-network rollout status deployment/echo-app --timeout=90s
kubectl -n lab-d4-network get pod,svc,endpointslice -o wide
```

```text
NAME                            READY   STATUS    RESTARTS   AGE   IP            NODE
pod/echo-app-5996465d86-frpm7   1/1     Running   0          4s    10.244.1.8    k8s-lab-worker2
pod/echo-app-5996465d86-xvvwv   1/1     Running   0          4s    10.244.2.10   k8s-lab-worker

NAME                    TYPE        CLUSTER-IP     EXTERNAL-IP   PORT(S)        AGE   SELECTOR
service/echo-headless   ClusterIP   None           <none>        80/TCP         4s    app=echo-app
service/echo-nodeport   NodePort    10.96.79.97    <none>        80:30080/TCP   4s    app=echo-app
service/echo-svc        ClusterIP   10.96.187.60   <none>        80/TCP         4s    app=echo-app

NAME                                                 ADDRESSTYPE   PORTS   ENDPOINTS                AGE
endpointslice.discovery.k8s.io/echo-headless-d4hrx   IPv4          80      10.244.2.10,10.244.1.8   19s
endpointslice.discovery.k8s.io/echo-nodeport-5wc8g   IPv4          80      10.244.2.10,10.244.1.8   19s
endpointslice.discovery.k8s.io/echo-svc-ddwn6        IPv4          80      10.244.1.8,10.244.2.10   19s
```

두 Pod(`10.244.1.8`, `10.244.2.10`)가 서로 다른 워커 노드에 분산 배치되었고, 3종 Service가 각각 생성한 `EndpointSlice` 모두 동일한 두 Pod IP를 추적하고 있습니다. `echo-headless`만 `CLUSTER-IP`가 `None`입니다.

### 2. CoreDNS 질의 비교(ClusterIP vs Headless)와 트래픽 분산

같은 네임스페이스에 임시 디버그 Pod(`busybox:1.36`)를 띄워 `/etc/resolv.conf`와 두 Service의 DNS 응답을 대조해 봅니다.

```bash
kubectl -n lab-d4-network run net-debug --image=busybox:1.36 --restart=Never -- sleep 300
kubectl -n lab-d4-network wait --for=condition=Ready pod/net-debug --timeout=90s

kubectl -n lab-d4-network exec net-debug -- cat /etc/resolv.conf
kubectl -n lab-d4-network exec net-debug -- nslookup echo-svc.lab-d4-network.svc.cluster.local
kubectl -n lab-d4-network exec net-debug -- nslookup echo-headless.lab-d4-network.svc.cluster.local
kubectl -n lab-d4-network exec net-debug -- sh -c \
  'for i in $(seq 1 10); do wget -qO- http://echo-svc.lab-d4-network.svc.cluster.local | grep -E "^Hostname:"; done'
```

```text
# /etc/resolv.conf
search lab-d4-network.svc.cluster.local svc.cluster.local cluster.local
nameserver 10.96.0.10
options ndots:5

# ClusterIP Service: 단일 가상 IP 1개 반환
Server:		10.96.0.10
Address:	10.96.0.10:53
Name:	echo-svc.lab-d4-network.svc.cluster.local
Address: 10.96.187.60

# Headless Service: 개별 Pod IP 2개의 A 레코드 직접 반환
Server:		10.96.0.10
Address:	10.96.0.10:53
Name:	echo-headless.lab-d4-network.svc.cluster.local
Address: 10.244.2.10
Name:	echo-headless.lab-d4-network.svc.cluster.local
Address: 10.244.1.8

# ClusterIP 10회 호출 결과 (frpm7 6회, xvvwv 4회 분산)
Hostname: echo-app-5996465d86-frpm7
Hostname: echo-app-5996465d86-xvvwv
Hostname: echo-app-5996465d86-frpm7
Hostname: echo-app-5996465d86-xvvwv
Hostname: echo-app-5996465d86-frpm7
Hostname: echo-app-5996465d86-frpm7
Hostname: echo-app-5996465d86-xvvwv
Hostname: echo-app-5996465d86-frpm7
Hostname: echo-app-5996465d86-frpm7
Hostname: echo-app-5996465d86-xvvwv
```

`echo-svc`는 단일 가상 IP `10.96.187.60`만 반환했고, 10회 `wget` 호출은 두 워커 노드의 Pod로 6:4로 분산되었습니다. 반면 `echo-headless`는 가상 IP 없이 실제 Pod IP 2개를 그대로 돌려줍니다.

### 3. 호스트에서 NodePort 호출과 SNAT 관찰

이번에는 클러스터 외부(로컬 호스트)에서 `kind` 컨트롤 플레인에 매핑된 `localhost:18880`(`→ 30080`)으로 6회 요청을 보냅니다. 컨트롤 플레인 노드(`172.22.0.4`)에는 `echo-app` Pod가 하나도 떠 있지 않은 상태입니다.

```bash
for i in $(seq 1 6); do
  curl -sS http://localhost:18880 | grep -E "^(Hostname|IP|RemoteAddr):"
  echo "---"
done
```

```text
Hostname: echo-app-5996465d86-xvvwv
IP: 10.244.2.10
RemoteAddr: 172.22.0.4:47043
---
... (6회 모두 HTTP 200: xvvwv 5회, frpm7 1회 응답) ...
---
Hostname: echo-app-5996465d86-frpm7
IP: 10.244.1.8
RemoteAddr: 172.22.0.4:26342
```

Pod가 없는 컨트롤 플레인 노드로 요청이 들어왔는데도 두 워커 노드의 Pod가 모두 정상 응답했습니다. 주목할 지점은 `RemoteAddr`에 실제 클라이언트 IP 대신 컨트롤 플레인 노드의 내부 IP(`172.22.0.4`)가 찍힌다는 점입니다. NodePort의 기본 `externalTrafficPolicy: Cluster` 설정이 타 노드 Pod로 패킷을 넘길 때 응답 경로를 보장하기 위해 SNAT(Source NAT)를 수행하기 때문입니다. 이 동작은 [Docker Swarm Overlay 네트워크와 Ingress Routing Mesh 동작 확인하기](/posts/docker-swarm-overlay-ingress-routing-mesh-vip-dnsrr/)에서 살펴본 Ingress 모드의 SNAT와 원리가 같습니다.

### 4. Pod 삭제·교체 후 EndpointSlice와 DNS 자동 갱신

이제 실행 중인 Pod 중 하나(`echo-app-5996465d86-frpm7`, `10.244.1.8`)를 수동 삭제한 뒤 Service와 DNS, HTTP 호출이 어떻게 변하는지 확인합니다.

```bash
kubectl -n lab-d4-network delete pod echo-app-5996465d86-frpm7
kubectl -n lab-d4-network wait --for=condition=Ready pod -l app=echo-app --timeout=90s
kubectl -n lab-d4-network get pod,svc,endpointslice -o wide
kubectl -n lab-d4-network exec net-debug -- nslookup echo-headless.lab-d4-network.svc.cluster.local
kubectl -n lab-d4-network exec net-debug -- sh -c \
  'for i in $(seq 1 6); do wget -qO- http://echo-svc | grep -E "^Hostname:"; done'
```

```text
# Pod 교체 완료: 10.244.1.8(frpm7) → 10.244.1.11(4z6ng)
NAME                            READY   STATUS    RESTARTS   AGE   IP            NODE
pod/echo-app-5996465d86-4z6ng   1/1     Running   0          1s    10.244.1.11   k8s-lab-worker2
pod/echo-app-5996465d86-xvvwv   1/1     Running   0          33s   10.244.2.10   k8s-lab-worker

# ClusterIP(10.96.187.60) 불변, EndpointSlice는 10.244.1.11로 자동 갱신
NAME                    TYPE        CLUSTER-IP     PORT(S)
service/echo-svc        ClusterIP   10.96.187.60   80/TCP

NAME                                                 ADDRESSTYPE   PORTS   ENDPOINTS
endpointslice.discovery.k8s.io/echo-headless-d4hrx   IPv4          80      10.244.2.10,10.244.1.11
endpointslice.discovery.k8s.io/echo-nodeport-5wc8g   IPv4          80      10.244.2.10,10.244.1.11
endpointslice.discovery.k8s.io/echo-svc-ddwn6        IPv4          80      10.244.2.10,10.244.1.11

# Headless DNS도 새 Pod IP로 즉시 갱신
Name:	echo-headless.lab-d4-network.svc.cluster.local
Address: 10.244.1.11
Name:	echo-headless.lab-d4-network.svc.cluster.local
Address: 10.244.2.10

# 짧은 서비스명(http://echo-svc) 6회 호출: 새 Pod 포함 무중단 분산 응답
Hostname: echo-app-5996465d86-xvvwv
Hostname: echo-app-5996465d86-4z6ng
Hostname: echo-app-5996465d86-xvvwv
Hostname: echo-app-5996465d86-4z6ng
Hostname: echo-app-5996465d86-xvvwv
Hostname: echo-app-5996465d86-xvvwv
```

Pod가 삭제되고 약 1초 만에 새 Pod(`4z6ng`, `10.244.1.11`)가 떴지만, `echo-svc`의 `ClusterIP`(`10.96.187.60`)는 바뀌지 않았습니다. 세 `EndpointSlice`와 `echo-headless`의 CoreDNS A 레코드가 모두 `10.244.1.11`로 자동 교체되었고, 짧은 이름(`http://echo-svc`)으로 보낸 6회 요청 역시 끊김 없이 새 Pod까지 포함해 분산 응답했습니다.

## 운영 환경에서 자주 만나는 함정과 정리

로컬 실습을 넘어 프로덕션 클러스터에 Service를 올릴 때는 아래 두 가지 특성을 미리 점검해야 합니다.

> **`ndots:5`로 인한 외부 DNS 질의 증폭**: 기본 `/etc/resolv.conf`의 `options ndots:5` 때문에 점(`.`)이 5개 미만인 외부 도메인(예: `api.example.com`)을 조회하면, 리졸버가 먼저 `lab-d4-network.svc.cluster.local`, `svc.cluster.local`, `cluster.local` 접미사를 차례로 붙여 CoreDNS에 최대 3회 `NXDOMAIN` 질의를 보낸 뒤에야 외부 DNS를 찾습니다. 외부 API 호출량이 많은 워크로드는 FQDN 끝에 마침표(`api.example.com.`)를 붙이거나 Pod `dnsConfig`에서 `ndots` 값을 낮추는 방안을 검토합니다.
{: .prompt-warning }

> **`ClusterIP`는 L4(TCP 커넥션) 단위 분산**: `kube-proxy`는 패킷이나 연결 수립 시점에 백엔드 Pod를 고릅니다. HTTP/1.1 Keep-Alive나 gRPC처럼 하나의 TCP 연결을 오래 재사용하는 클라이언트는, 뒤늦게 스케일 아웃된 새 Pod로 트래픽이 분산되지 않을 수 있습니다. 이 경우 L7 프록시(Gateway API, Service Mesh)나 Headless Service + 클라이언트 측 로드밸런싱을 조합합니다.
{: .prompt-warning }

실무 적용 전 아래 체크리스트를 확인해 두면 네트워킹 장애의 상당수를 예방할 수 있습니다.

- [ ] **Service `selector`와 Pod `template.metadata.labels` 일치 여부**: 라벨 오타가 있으면 `EndpointSlice`의 `ENDPOINTS`가 `<none>`으로 비어 연결이 거부됩니다.
- [ ] **실제 클라이언트 IP 보존 필요 여부**: 감사 로그나 IP 기반 접근 제어가 필요하다면 NodePort/LoadBalancer의 `externalTrafficPolicy: Cluster`(SNAT) 대신 `Local` 정책과 앞단 로드밸런서 헬스체크 연동을 함께 설계합니다.
- [ ] **무상태 vs 상태 저장 워크로드 구분**: 일반 REST API는 `ClusterIP`, 개별 Pod 식별이 필요한 DB·메시지 브로커는 StatefulSet + Headless Service로 나눕니다.
- [ ] **외부 도메인 DNS 지연 점검**: 외부 API 호출 빈도가 높은 서비스는 CoreDNS QPS와 `ndots:5` 설정을 함께 모니터링합니다.

## 참고 자료

{% linkpreview "https://kubernetes.io/docs/concepts/services-networking/service/" %}

{% linkpreview "https://kubernetes.io/docs/concepts/services-networking/dns-pod-service/" %}

{% linkpreview "https://kubernetes.io/docs/concepts/services-networking/endpoint-slices/" %}
