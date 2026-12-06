---
title: "Docker Compose, Swarm, Kubernetes 오케스트레이션 선택 기준"
description: "Docker Compose, Swarm, Kubernetes를 실측 근거로 비교합니다. 네트워킹, 스토리지, 시크릿, 복구 구조의 차이와 규모별 전환 분기점을 정리합니다."
date: 2026-09-08 09:00:00 +0900
tags: [docker, docker-compose, kubernetes, architecture, networking]
alt_url: /en/posts/docker-compose-vs-swarm-vs-kubernetes-orchestration-guide/
mermaid: true
---

> 단일 서버에서 Docker Compose로 운영하던 서비스가 커지면, 다음 단계로 Docker Swarm을 고를지 Kubernetes로 바로 넘어갈지 결정해야 합니다. 이 글은 같은 웹·DB 스택을 세 오케스트레이터에서 직접 검증한 결과를 바탕으로, 네트워킹·스토리지·시크릿·복구 구조의 차이와 규모별 전환 기준을 정리합니다.

> 본 글의 모든 동작과 수치는 로컬 격리 환경에서 직접 실측한 결과입니다. **Docker Compose**는 Docker Engine `29.9.3` · Compose `v5.7.1`, **Docker Swarm**은 3노드 DinD 클러스터(내부 Engine `29.10.1`), **Kubernetes**는 `kind v0.33.0` 3노드 클러스터(Kubernetes `v1.37.0`, Envoy Gateway `v1.10.0`) 기준으로 검증했습니다.
{: .prompt-info }

## 한눈에 보는 3가지 오케스트레이터 비교

세 도구는 모두 OCI 컨테이너 이미지를 실행하지만, 책임지는 경계가 다릅니다. Docker Compose는 **단일 호스트의 멀티 컨테이너 선언**, Docker Swarm은 **Docker Engine에 내장된 경량 멀티 노드 클러스터**, Kubernetes는 **선언적 컨트롤 루프 기반의 확장형 컨테이너 플랫폼**입니다.

같은 웹 API와 데이터베이스 스택을 운영한다고 가정하고, 실측에서 드러난 핵심 차이를 8개 축으로 정리했습니다.

| 비교 항목 | Docker Compose | Docker Swarm | Kubernetes |
| :--- | :--- | :--- | :--- |
| **실행 범위** | 단일 호스트 | 멀티 노드 (Engine 내장) | 멀티 노드 (별도 컨트롤 플레인) |
| **네트워킹·DNS** | 프로젝트별 `bridge` + `127.0.0.11` | VXLAN Overlay + VIP / DNSRR | Pod-per-IP(CNI) + `EndpointSlice` + CoreDNS |
| **외부 라우팅** | 호스트 `-p` 바인딩 (별도 리버스 프록시 필요) | Ingress Routing Mesh(SNAT) vs `mode=host` | `NodePort` / `LoadBalancer` + Gateway API(`HTTPRoute`) |
| **스토리지·Stateful** | 호스트 로컬 Named Volume / Bind Mount | 로컬 볼륨 노드 종속(`node.labels` 고정 또는 외부 DB) | `StorageClass` / `PV` / `PVC` 동적 프로비저닝 + `StatefulSet` |
| **시크릿 격리** | 호스트 파일 읽기 전용 `bind` 마운트 | Raft 암호화, 불변 `tmpfs` 메모리 마운트 | API 서버 `Secret` (KMS·External Secrets 확장) |
| **장애 복구** | 프로세스 종료 시 `restart`만 동작 (`unhealthy` 미재시작) | 노드 장애·`drain` 시 타 노드 태스크 재배치 | 컨트롤 루프 1초 자가 복구 + 3종 Probe + QoS |
| **배포·롤백** | `up -d` 재생성 (기본 무중단 롤링 미지원) | `start-first` 순차 교체 + `service rollback` | `Deployment` `RollingUpdate` + `rollout undo` + 카나리 |
| **운영 복잡도** | 매우 낮음 (`compose.yaml` 1개) | 낮음 (기존 Docker CLI 연장선) | 높음 (CNI·CSI·Gateway·RBAC·GitOps 필요) |

이 표에서 결정적인 갈림길은 **"단일 호스트를 벗어나는 순간"**과 **"L7 트래픽 제어·동적 스토리지·세밀한 수명 주기 제어가 필요해지는 순간"** 두 곳입니다. 아래에서 각 계층의 내부 동작이 실제로 어떻게 갈리는지 살펴보겠습니다.

## 네트워킹과 트래픽 라우팅 구조의 차이

단일 호스트와 멀티 노드의 첫 번째 차이는 컨테이너가 서로를 찾고 외부 트래픽을 받는 방식입니다.

**Docker Compose**는 프로젝트마다 독립된 `bridge` 네트워크를 만들고 내장 DNS(`127.0.0.11`)로 서비스명을 해석합니다. 서로 다른 프로젝트의 스택을 연결하려면 미리 만든 `external: true` 네트워크에 양쪽을 붙여야 하고, DB처럼 외부 인터넷 접근을 막아야 하는 계층은 `internal: true` 네트워크로 격리합니다. 실측에서 `internal: true` 네트워크에 단독 배치된 컨테이너는 `ip route`에 기본 게이트웨이(`default via`) 자체가 주입되지 않아 외부 아웃바운드가 `Network unreachable`로 차단되었습니다. 자세한 네트워크 격리와 멀티 스택 연결 패턴은 [Docker Compose 네트워크 격리와 멀티 스택 연결 글](/posts/docker-compose-internal-external-network-isolation/)에 정리해 두었습니다.

**Docker Swarm**은 여러 노드에 흩어진 태스크를 VXLAN 기반 Overlay 네트워크로 묶습니다. 기본 `vip` 모드는 단일 가상 IP로 IPVS 라운드로빈 분산을 수행하고, `dnsrr` 모드는 VIP 없이 개별 태스크 IP를 DNS A 레코드로 직접 반환합니다. 외부 트래픽을 받는 Ingress Routing Mesh(`mode=ingress`)는 태스크가 하나도 없는 매니저 노드로 요청이 들어와도 워커 태스크로 전달해 주지만, Ingress 샌드박스 IP로 SNAT가 발생해 실제 클라이언트 IP가 가려집니다. 반대로 `mode=host`는 실제 클라이언트 IP를 보존하지만 태스크가 없는 노드에서는 `Connection refused`가 발생합니다. 이 두 모드의 패킷 흐름은 [Docker Swarm Overlay와 Ingress Routing Mesh 분석 글](/posts/docker-swarm-overlay-ingress-routing-mesh-vip-dnsrr/)에서 확인할 수 있습니다.

**Kubernetes**는 CNI를 통해 모든 Pod에 클러스터 전역 IP를 부여하고, `Service`(`ClusterIP`, `NodePort`, `Headless`)와 `EndpointSlice`, CoreDNS(`10.96.0.10`)로 통신을 추상화합니다. Pod가 삭제되어 새 IP(`10.244.1.8` → `10.244.1.11`)로 교체되어도 `ClusterIP` 가상 주소는 변하지 않고 `EndpointSlice`만 즉시 갱신됩니다. L7 HTTP 라우팅에서는 2026년 3월 `ingress-nginx` 은퇴 이후 표준이 된 **Gateway API**(`GatewayClass`, `Gateway`, `HTTPRoute`)가 인프라와 앱 라우팅 책임을 분리합니다. Envoy Gateway `v1.10.0` 실측에서 벤더 전용 어노테이션 없이 표준 `HTTPRoute`만으로 `/v1`·`/v2` 경로 분기, `X-Canary: true` 헤더 분기, 그리고 `80:20` 가중치 카나리 분기(100회 요청 기준 1차 `80:20`, 2차 `81:19`)가 그대로 동작했습니다. 세부 매니페스트는 [Kubernetes Gateway API 카나리 라우팅 글](/posts/kubernetes-gateway-api-httproute-canary-routing/)을 참고하시면 됩니다.

## 스토리지, 시크릿, 자가 복구와 종료 제어

네트워킹 다음으로 운영 난이도를 가르는 영역은 **상태 저장(Stateful), 시크릿 보안, 장애 복구**입니다.

### 스토리지와 상태 있는 워크로드

- **Docker Compose**: 호스트 로컬 Named Volume과 Bind Mount를 사용합니다. 호스트가 하나이므로 볼륨이 노드를 따라다니지 못하는 문제 자체가 발생하지 않습니다.
- **Docker Swarm**: 기본 분산 볼륨 드라이버가 없어 로컬 Named Volume이 노드에 묶입니다. 3노드 DinD 실험에서 배치 제약 없이 Named Volume을 쓴 서비스를 `drain`하자, 12초 만에 다른 워커 노드로 재배치되었지만 `/data`는 **빈 볼륨으로 초기화**되었습니다. `--constraint 'node.labels.db==primary'`로 노드를 고정하면 장애 시 다른 노드로 이동하지 않고 `Pending`으로 대기해 빈 DB 초기화와 split-brain은 막을 수 있지만, 노드가 돌아올 때까지 다운타임이 생깁니다. 따라서 Swarm 프로덕션에서는 RDBMS를 외부 관리형 DB나 전용 서버로 분리하는 편이 안전합니다([Swarm Stateful 운영 전략 글](/posts/docker-swarm-stateful-storage-placement-constraints/) 참고).
- **Kubernetes**: `StorageClass`, `PV`, `PVC`로 스토리지 요청과 프로비저닝을 분리합니다. 다중 노드 `Deployment`에 `ReadWriteOnce`(RWO) PVC 하나를 공유하면 로컬 프로비저너에서는 `nodeAffinity` 충돌로, 클라우드 블록 스토리지(EBS 등)에서는 CSI `Multi-Attach error`로 두 번째 Pod가 막힙니다. 대신 `StatefulSet`의 `volumeClaimTemplates`를 쓰면 각 Pod(`stateful-app-0`, `stateful-app-1`)가 고유 PVC와 고정 DNS를 확보해 Pod가 삭제·재생성되어도 기존 데이터를 그대로 마운트합니다([Kubernetes PV·PVC·StatefulSet 글](/posts/kubernetes-pv-pvc-storageclass-statefulset/) 참고).

### 시크릿 격리와 교체 방식

- **Docker Compose**: 프로젝트 루트 `.env`는 `compose.yaml` 변수 치환용이며 컨테이너 환경변수로 자동 주입되지 않습니다. `secrets`와 `POSTGRES_PASSWORD_FILE` 같은 `*_FILE` 패턴을 쓰면 `docker inspect`의 `Config.Env`에 평문이 남지 않지만, 단독 Compose의 `secrets`는 내부적으로 **호스트 파일의 읽기 전용 `bind` 마운트(`Type: "bind"`, `RW: false`)**입니다([Compose `.env`와 `secrets` 우선순위 글](/posts/docker-compose-env-precedence-and-secrets/) 참고).
- **Docker Swarm**: `docker secret`은 Raft 로그에 암호화 저장되고 컨테이너 내부 `/run/secrets/`에 **`tmpfs`(메모리 파일시스템)**로 마운트됩니다. 생성 후 수정할 수 없는 불변 객체이므로 `app_secret_v2`를 새로 만든 뒤 `--secret-rm`/`--secret-add`와 `--update-order start-first`로 교체합니다. 0.5초 간격 12회 폴링 실측에서 실패 0건으로 전환되었고 `docker service rollback`으로 13초 만에 원복되었습니다.
- **Kubernetes**: `ConfigMap`과 `Secret`을 네임스페이스 단위로 분리 관리하며, 클러스터 규모가 커지면 KMS 암호화나 External Secrets Operator로 외부 금고(Vault, AWS Secrets Manager 등)와 연동하는 표준 경로가 열려 있습니다.

### 장애 감지, 자가 복구, Graceful Shutdown

- **Docker Compose**: `healthcheck`로 컨테이너가 `unhealthy`가 되어도 Compose는 컨테이너를 자동으로 재시작하지 않습니다. 프로세스가 실제로 종료되었을 때만 `restart:` 정책이 동작합니다.
- **Docker Swarm**: 매니저가 목표 복제본 수를 감시하며 노드 장애 시 태스크를 재배치하고, `start-first`와 `rollback`으로 순차 교체를 제어합니다.
- **Kubernetes**: `Deployment` → `ReplicaSet` 컨트롤 루프가 삭제된 Pod를 약 **1초** 만에 새 이름·새 IP로 복구합니다([kind 기반 Pod·Deployment 검증 글](/posts/kubernetes-kind-pod-replicaset-deployment-basics/) 참고). 여기에 세 가지 Probe가 역할을 나눕니다. `startupProbe`는 기동이 8초 걸리는 앱을 4초 임계치의 `livenessProbe`로부터 보호하고, `readinessProbe` 실패 시에는 재시작 없이(`RESTARTS=0`) `EndpointSlice`에서 트래픽만 빼며, `livenessProbe` 실패 시에만 kubelet이 컨테이너를 재시작합니다. 또한 `requests`/`limits`로 QoS(`Guaranteed`/`Burstable`/`BestEffort`)를 구분해 메모리 초과 시 `OOMKilled(137)`를 명확히 기록하고, 종료 시에는 `preStop` 훅(실측 5.013초)이 끝난 직후(+0.016초) 메인 프로세스에 `SIGTERM`을 전달해 트래픽 유실을 막습니다.

### 같은 웹 서비스 선언의 밀도 차이

같은 웹 서비스를 선언하더라도 세 도구가 요구하는 설정의 단위가 다릅니다(단일 호스트 포트 바인딩 특성상 Compose는 1개 인스턴스, Swarm과 Kubernetes는 2-replica 기준입니다).

```yaml
# 1) Docker Compose (compose.yaml) — 단일 호스트, include로 모듈화 가능
services:
  web:
    image: nginx:1.27-alpine
    ports: ["8080:80"]
    restart: unless-stopped
```

```bash
# 2) Docker Swarm — 단일 CLI 명령으로 멀티 노드 분산 + start-first 롤링 업데이트
docker service create --name web --replicas 2 \
  --publish mode=ingress,published=8080,target=80 \
  --update-order start-first --update-parallelism 1 \
  nginx:1.27-alpine
```

```yaml
# 3) Kubernetes — Deployment + Service (+ 별도 Gateway/HTTPRoute로 L7 라우팅 분리)
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
spec:
  replicas: 2
  selector:
    matchLabels: { app: web }
  template:
    metadata:
      labels: { app: web }
    spec:
      containers:
        - name: nginx
          image: nginx:1.27-alpine
          ports: [{ containerPort: 80 }]
---
apiVersion: v1
kind: Service
metadata:
  name: web
spec:
  selector: { app: web }
  ports: [{ port: 80, targetPort: 80 }]
```

Kubernetes는 리소스가 `Deployment`, `Service`, `HTTPRoute`로 쪼개져 초기 선언량이 가장 많습니다. 대신 각 계층을 독립적으로 교체·권한 분리·자동화할 수 있다는 점이 대규모 환경에서의 강점으로 돌아옵니다.

## 규모별 전환 분기점: Compose → Swarm vs Compose → Kubernetes

단일 서버 Compose에서 한계에 부딪혔을 때 어떤 경로를 택할지는 **"노드 수"**보다 **"팀의 운영 인력과 필요한 플랫폼 기능"**이 결정합니다.

```mermaid
flowchart TD
    A["단일 호스트로 충분한가?"] -->|"예"| B["Docker Compose"]
    A -->|"아니오 (멀티 노드 HA)"| C["카나리·StatefulSet·멀티팀 필요?"]
    C -->|"아니오 (경량 HA·외부 DB)"| D["Docker Swarm"]
    C -->|"예 (클라우드 네이티브 확장)"| E["Kubernetes (관리형 우선)"]
```

규모와 조직 상황에 따른 권장 기준은 다음과 같습니다.

| 규모 · 상황 | 권장 도구 | 핵심 선택 이유 | DB 및 상태 저장 권장 방식 |
| :--- | :--- | :--- | :--- |
| **1인·홈랩·초기 MVP** (단일 서버, 짧은 배포 중단 허용) | **Docker Compose** | `compose.yaml`과 `include` 모듈화만으로 로컬·운영 일관성 확보, 운영 오버헤드 최소 | 같은 호스트 Named Volume + 주기적 백업 |
| **소규모 팀·2~5노드 경량 HA** (전담 인프라 인력 없음) | **Docker Swarm** | 기존 Docker CLI·Compose 경험 그대로 멀티 노드 복제, `tmpfs` 시크릿, `start-first` 무중단 배포 | **클러스터 외부 관리형 DB(RDS 등) 분리** 또는 `node.labels` 고정 |
| **성장기·중대규모 멀티팀** (트래픽 변동·빈번한 배포) | **Kubernetes** (EKS/GKE/AKS) | Gateway API 카나리, 3종 Probe·`preStop`, 동적 PVC·`StatefulSet`, HPA·RBAC·GitOps 생태계 | 클라우드 관리형 DB 우선, 불가피한 분산 상태 워크로드만 `StatefulSet` |

**Compose → Swarm** 전환은 기존 `compose.yaml` 구조를 거의 유지한 채 `docker stack deploy`로 넘어갈 수 있어 마찰이 가장 적습니다. 이미 DB를 RDS 같은 외부 관리형 서비스로 분리해 둔 소규모 백엔드 팀이라면, 웹·API 계층만 Swarm 3노드로 묶어 최소 비용으로 고가용성을 얻을 수 있습니다.

반면 **Compose → Kubernetes** 전환은 단순 배포 도구 교체가 아니라 운영 모델의 전환입니다. 처음부터 자체 구축(Self-hosted)하기보다 EKS·GKE·AKS 같은 관리형 컨트롤 플레인을 선택해 업그레이드·etcd 백업 부담을 덜고, 로컬에서는 `kind`로 매니페스트와 Gateway API·Probe 동작을 미리 검증하는 흐름이 현실적입니다.

## 각 도구를 쓰지 말아야 할 경우

도구의 장점보다 **"지금 이 도구를 선택하면 안 되는 조건"**을 먼저 확인하는 편이 잘못된 마이그레이션을 막아 줍니다.

- **Docker Compose를 쓰지 말아야 할 때**: 서버 1대가 죽어도 서비스가 멈추면 안 되거나(멀티 노드 HA 필수), 수직 확장(Scale-up)만으로 트래픽을 감당할 수 없을 때입니다. 또한 `healthcheck`가 실패해도 Compose는 컨테이너를 자동 재시작하지 않으므로, 별도 감시 도구 없이 자가 복구를 기대하는 프로덕션 환경에는 맞지 않습니다.
- **Docker Swarm을 쓰지 말아야 할 때**: 클러스터 내부에서 동적 볼륨 프로비저닝 기반의 HA RDBMS를 직접 운영해야 하거나, 헤더·가중치 기반 L7 카나리 라우팅, 네임스페이스 단위 RBAC, 트래픽 기반 오토스케일링(HPA)이 필수일 때입니다. 이미 팀에 관리형 Kubernetes 운영 경험과 CI/CD 파이프라인이 있다면 굳이 Swarm을 중간 단계로 거칠 이유가 없습니다.
- **Kubernetes를 쓰지 말아야 할 때**: 백엔드 개발자 1~2명이 단일 서버로 충분한 MVP, 사내 관리 도구, 개인 홈랩을 운영할 때입니다. 컨트롤 플레인, CNI, CSI 스토리지, Gateway 컨트롤러, 보안 패치를 유지하는 비용이 실제 비즈니스 코드 개발 시간보다 커집니다.

> 가장 흔한 실수는 단일 서버로 충분한 초기 서비스에 자체 구축 Kubernetes를 도입해 운영 부담을 키우거나, 반대로 분산 스토리지가 없는 Docker Swarm에 배치 제약 없이 RDBMS를 올려 노드 장애 시 빈 볼륨으로 초기화되는 사고를 겪는 것입니다.
{: .prompt-warning }

## 정리

오케스트레이션 도구는 "가장 유명한 기술"이 아니라 **현재 팀이 감당할 수 있는 운영 복잡도의 상한선**에 맞춰 고르는 편이 안전합니다. 전환을 결정하기 전에 아래 4가지를 먼저 점검해 보시기 바랍니다.

1. **다운타임과 호스트 수**: 단일 호스트의 짧은 재시작을 허용할 수 있다면 Compose에 머무는 것이 가장 생산적입니다.
2. **상태 저장 분리 여부**: 멀티 노드로 넘어가기 전에 DB를 외부 관리형 서비스로 분리할 수 있는지 확인합니다. 분리할 수 있다면 Swarm의 선택 폭이 넓어집니다.
3. **트래픽·배포 요구사항**: 단순 롤링 업데이트(`start-first`)로 충분한지, Gateway API 수준의 가중치 카나리와 3종 Probe·`preStop` 제어가 필요한지 구분합니다.
4. **팀의 인프라 역량**: Kubernetes를 선택한다면 자체 클러스터 구축보다 관리형 서비스(EKS/GKE/AKS)와 선언적 GitOps 도입 비용까지 일정에 포함해 판단합니다.

## 참고 자료

{% linkpreview "https://docs.docker.com/compose/" %}

{% linkpreview "https://docs.docker.com/engine/swarm/" %}

{% linkpreview "https://kubernetes.io/docs/concepts/" %}
