---
title: "Kubernetes Taints·Tolerations, Node Affinity, Topology Spread 스케줄링 제어"
description: "전용 노드 격리(Taints·Tolerations), 조건부 노드 선호(Node Affinity), 가용영역 균등 분산(Topology Spread Constraints)의 차이와 조합을 kind 3노드 클러스터에서 실측합니다."
date: 2026-12-18 15:00:00 +0900
tags: [kubernetes, architecture, performance, troubleshooting]
alt_url: /en/posts/kubernetes-taints-tolerations-affinity-topology-spread/
mermaid: true
---

> GPU 노드나 배치 전용 노드에 일반 웹 Pod가 들어오지 못하게 막거나, 4개의 복제본이 한 가용영역(AZ)에 몰리지 않고 두 영역에 2:2로 분산되게 강제하려면 Kubernetes 스케줄러 규칙을 조합해야 합니다. **Taints·Tolerations**, **Node Affinity**, **Topology Spread Constraints** 세 메커니즘의 역할 차이와 실제 배치 결과를 `kind` 3노드 클러스터에서 확인했습니다.

> 본 글의 명령과 출력은 `kind v0.33.0`, `Kubernetes v1.37.0` (`containerd://2.3.4`) 3노드 클러스터(`worker`: `zone-a`/`general`, `worker2`: `zone-b`/`batch`)에서 확인했습니다.
{: .prompt-info }

## 세 가지 스케줄링 제어 메커니즘의 역할 분리

Kubernetes 스케줄러(`kube-scheduler`)는 새 Pod를 배치할 때 먼저 필수 조건을 만족하는 노드만 남기는 **필터링(Filtering)**을 수행하고, 남은 후보 노드들에 가중치 점수를 매겨 최적 노드를 고르는 **스코어링(Scoring)**을 수행합니다. 세 가지 제어 수단은 서로 다른 방향에서 이 두 단계에 개입합니다.

| 메커니즘 | 제어 주체와 방향 | 핵심 역할 | 대표 사용 사례 |
| :--- | :--- | :--- | :--- |
| **Taints & Tolerations** | **노드가 Pod를 밀어냄** (허용된 Pod만 입장) | 전용 노드 보호·격리 | GPU 노드, 배치 전용 노드, 노드 유지보수(`NoExecute`) |
| **Node Affinity** | **Pod가 특정 노드를 끌어당김** | 라벨 기반 노드 선택 (`required` / `preferred`) | ARM64/SSD 노드 지정, 특정 티어 노드 고정 |
| **Topology Spread Constraints** | **같은 앱의 Pod끼리 거리를 조절** | AZ·노드 간 균등 분산 (`maxSkew`) | 가용영역 장애 대비 고가용성 웹 서비스 |

```mermaid
flowchart TD
    Pod["새 Pod 스케줄링 요청"] --> Filter
    subgraph Filter["1단계: Filtering (Hard 제약 — 탈락 시 Pending)"]
        F1["Taints & Tolerations (NoSchedule)<br/>허용되지 않은 노드 제외"]
        F2["Node Affinity (requiredDuringScheduling...)<br/>라벨 불일치 노드 제외"]
        F3["Topology Spread (DoNotSchedule)<br/>maxSkew 초과 도메인 제외"]
    end
    Filter --> Score
    subgraph Score["2단계: Scoring (Soft 선호 — 점수 합산으로 최적 노드 선택)"]
        S1["PreferNoSchedule · preferredDuringScheduling · ScheduleAnyway"]
    end
    Score --> N1["worker (zone-a · general)"]
    Score --> N2["worker2 (zone-b · batch)"]
```

가장 자주 헷갈리는 오해는 **"Pod에 Toleration만 달면 해당 Taint가 있는 노드로 간다"**고 생각하는 것입니다. Toleration은 그 노드에 들어갈 **자격**을 줄 뿐이므로 일반 노드에도 자유롭게 배치될 수 있습니다. 특정 전용 노드로 **반드시 보내려면 Taint + Toleration + Node Affinity를 함께 조합**해야 합니다.

## 노드 라벨 준비와 Taint 효과 3가지

노드에 부여하는 Taint(`key=value:effect`)는 세 가지 효과를 가집니다.

- `NoSchedule`: 일치하는 Toleration이 없는 **새 Pod의 스케줄링만 차단**합니다(이미 돌고 있는 Pod는 유지).
- `PreferNoSchedule`: 가능하면 배치를 피하지만, 다른 노드에 자리가 없으면 스코어링 단계에서 감점만 적용하고 배치합니다.
- `NoExecute`: 새 Pod 차단뿐 아니라 **이미 실행 중인 Pod 중 Toleration이 없는 Pod를 즉시 축출(Evict)**합니다(`tolerationSeconds`로 유예 시간 지정 가능).

기본 `kind` 클러스터에는 가용영역(`topology.kubernetes.io/zone`)과 커스텀 티어 라벨이 없으므로, 먼저 두 워커 노드에 라벨을 부여한 뒤 `worker2`에 `dedicated=batch:NoSchedule` Taint를 걸었습니다.

```bash
# 1. 워커 노드별 가용영역(zone) 및 워크로드 티어 라벨 부여
kubectl label nodes k8s-wave5-worker topology.kubernetes.io/zone=zone-a workload-tier=general --overwrite
kubectl label nodes k8s-wave5-worker2 topology.kubernetes.io/zone=zone-b workload-tier=batch --overwrite

# 2. worker2를 배치 전용 노드로 격리하는 Taint 적용
kubectl taint nodes k8s-wave5-worker2 dedicated=batch:NoSchedule
```

## Taint 격리 · Topology Spread · Node Affinity 동시 실측

세 가지 조건이 실제 Pod 배치에 어떻게 작용하는지 한 번에 대조하기 위해 세 워크로드를 동시에 배포했습니다.

1. `general-web` (4 replicas, Toleration 없음): `worker2`의 Taint에 막혀 전부 `worker`로만 몰려야 함.
2. `spread-web` (4 replicas, Toleration + `topologySpreadConstraints` `maxSkew: 1`, `topologyKey: topology.kubernetes.io/zone`): `zone-a`(`worker`)와 `zone-b`(`worker2`)에 정확히 2:2로 분산되어야 함.
3. `batch-only-pod` (Toleration + `nodeAffinity` `workload-tier=batch`): 반드시 `worker2`에만 배치되어야 함.

```yaml
# scheduling.yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: general-web
  namespace: lab-kn4
spec:
  replicas: 4
  selector:
    matchLabels:
      app: general-web
  template:
    metadata:
      labels:
        app: general-web
    spec:
      containers:
        - name: nginx
          image: nginx:1.27-alpine
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: spread-web
  namespace: lab-kn4
spec:
  replicas: 4
  selector:
    matchLabels:
      app: spread-web
  template:
    metadata:
      labels:
        app: spread-web
    spec:
      tolerations:
        - key: dedicated
          operator: Equal
          value: batch
          effect: NoSchedule
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: topology.kubernetes.io/zone
          whenUnsatisfiable: DoNotSchedule
          labelSelector:
            matchLabels:
              app: spread-web
      containers:
        - name: nginx
          image: nginx:1.27-alpine
---
apiVersion: v1
kind: Pod
metadata:
  name: batch-only-pod
  namespace: lab-kn4
spec:
  tolerations:
    - key: dedicated
      operator: Equal
      value: batch
      effect: NoSchedule
  affinity:
    nodeAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
        nodeSelectorTerms:
          - matchExpressions:
              - key: workload-tier
                operator: In
                values: ["batch"]
  containers:
    - name: worker
      image: busybox:1.37
      command: ["sleep", "300"]
```

네임스페이스를 생성해 매니페스트를 적용한 뒤 `kubectl -n lab-kn4 get pod -o wide`로 실제 노드 배치를 확인했습니다.

```bash
kubectl create ns lab-kn4
kubectl apply -f scheduling.yaml
kubectl -n lab-kn4 wait --for=condition=ready pod --all --timeout=60s
kubectl -n lab-kn4 get pod -o wide
```

```text
NAME                           READY   STATUS    NODE
batch-only-pod                 1/1     Running   k8s-wave5-worker2
general-web-7bc845d6c9-8mbvg   1/1     Running   k8s-wave5-worker
general-web-7bc845d6c9-fjnkj   1/1     Running   k8s-wave5-worker
general-web-7bc845d6c9-ncxtt   1/1     Running   k8s-wave5-worker
general-web-7bc845d6c9-xj8pj   1/1     Running   k8s-wave5-worker
spread-web-7f5d5679b4-5v5j2    1/1     Running   k8s-wave5-worker
spread-web-7f5d5679b4-k2jjn    1/1     Running   k8s-wave5-worker2
spread-web-7f5d5679b4-wgtvs    1/1     Running   k8s-wave5-worker2
spread-web-7f5d5679b4-zsptd    1/1     Running   k8s-wave5-worker
```

- `general-web`: Toleration이 없어 4개 Pod 모두 `k8s-wave5-worker`에만 배치되었습니다.
- `spread-web`: Toleration으로 두 노드 모두 입장 자격을 얻은 뒤, `maxSkew: 1` 제약에 따라 `worker`(zone-a) 2개 · `worker2`(zone-b) 2개로 정확히 균등 분산되었습니다.
- `batch-only-pod`: Taint 허용과 `requiredDuringSchedulingIgnoredDuringExecution` Affinity가 결합되어 `k8s-wave5-worker2`에 고정 배치되었습니다.

## required vs preferred와 whenUnsatisfiable 선택 기준

스케줄링 제약은 강제성(Hard vs Soft)에 따라 장애 시 동작이 크게 달라집니다.

| 옵션 | 강제성 | 조건 불충족 시 동작 | 권장 사용 상황 |
| :--- | :---: | :--- | :--- |
| `requiredDuringScheduling...` / `DoNotSchedule` | **강제 (Hard)** | Pod가 `Pending` 상태로 대기 | GPU 필수 워크로드, 라이선스·보안 격리 노드 |
| `preferredDuringScheduling...` / `ScheduleAnyway` | **선호 (Soft)** | 조건을 깨더라도 가용 노드에 우선 배치 | AZ 일부 장애 시에도 서비스 가용성이 최우선인 웹 API |

> `topologySpreadConstraints`에 `whenUnsatisfiable: DoNotSchedule`과 `maxSkew: 1`을 걸어 둔 상태에서 특정 AZ가 통째로 장애를 일으키면, 다른 AZ에 여유 자원이 남아 있어도 새 Pod가 `Pending`에 묶여 오토스케일링이 막힐 수 있습니다. 고가용성 웹 서비스라면 `ScheduleAnyway`를 선택해 평소에는 균등 분산하고 AZ 장애 시에는 살아 있는 AZ로 스케일 아웃할 수 있게 여지를 남기는 편이 안전합니다.
{: .prompt-warning }

또한 **과도한 스케줄링 제약을 피해야 하는 경우**도 분명합니다. 소규모 2~3노드 클러스터에서 서비스마다 서로 다른 전용 Taint 풀을 잘게 쪼개면 노드 단편화(Bin-packing 실패)가 심해져 전체 CPU·메모리는 여유가 있는데도 신규 Pod가 `Pending`에 빠집니다. 하드웨어 특성(GPU, 로컬 NVMe)이나 보안 격리 목적이 뚜렷할 때만 전용 풀을 나누는 편이 효율적입니다.

## 운영 함정과 적용 체크리스트

- **RollingUpdate 중 오래된 Pod가 `labelSelector`에 함께 집계되는 문제**: `Deployment`가 롤링 업데이트를 수행할 때 새 ReplicaSet과 기존 ReplicaSet이 같은 `app: spread-web` 라벨을 공유하므로, `matchLabelKeys: [pod-template-hash]`를 함께 지정하면 새 버전 Pod끼리만 정확히 균등 분산됩니다.
- **Taint 제거 문법 확인**: 실습이나 유지보수 후 Taint를 해제할 때는 끝에 하이픈(`-`)을 붙입니다(`kubectl taint nodes k8s-wave5-worker2 dedicated=batch:NoSchedule-`).
- **스케줄링 실패(`Pending`) 진단**: `Node Affinity`나 `DoNotSchedule` 조건에 맞는 노드가 없어 `Pending`이 뜨면 [Kubernetes CrashLoopBackOff·Pending·OOMKilled 진단 순서](/posts/kubernetes-crashloopbackoff-imagepullbackoff-pending-oomkilled/)의 `kubectl describe pod` Events에서 `0/3 nodes are available: ... didn't match Pod's node affinity/selector` 메시지를 바로 확인할 수 있습니다.

## 참고 자료

{% linkpreview "https://kubernetes.io/docs/concepts/scheduling-eviction/taint-and-toleration/" %}

{% linkpreview "https://kubernetes.io/docs/concepts/scheduling-eviction/assign-pod-node/" %}

{% linkpreview "https://kubernetes.io/docs/concepts/scheduling-eviction/topology-spread-constraints/" %}
