---
title: "Kubernetes HPA 오토스케일링과 PDB 무중단 가용성 설정"
description: "Metrics Server 기반 HPA(HorizontalPodAutoscaler)의 CPU 스케일아웃 동작과 kubectl drain 시 PodDisruptionBudget(PDB)의 축출 차단 동작을 kind 3노드 클러스터에서 실측합니다."
date: 2026-12-17 15:00:00 +0900
tags: [kubernetes, performance, architecture, monitoring]
alt_url: /en/posts/kubernetes-hpa-autoscaling-and-pdb-availability/
mermaid: true
---

> 트래픽이 급증할 때 복제본을 자동으로 늘리는 **HPA(HorizontalPodAutoscaler)**와, 노드 유지보수(`kubectl drain`)나 업그레이드 중 최소 가용 Pod 수를 지키는 **PDB(PodDisruptionBudget)**는 운영 클러스터 가용성의 양대 축입니다. `kind` 3노드 클러스터에 `metrics-server`를 설치해 CPU 200% 부하에서의 자동 스케일아웃과 PDB의 `drain` 차단 동작을 직접 확인했습니다.

> 본 글의 명령과 출력은 `kind v0.33.0`, `Kubernetes v1.37.0` (`containerd://2.3.4`), `Helm v4.3.2`, `metrics-server/metrics-server` 차트 `3.14.0`(app `0.9.0`) 환경에서 확인했습니다.
{: .prompt-info }

## HPA 동작 전제 조건과 스케일 계산 원리

HPA 컨트롤러는 기본적으로 15초(`--horizontal-pod-autoscaler-sync-period`)마다 Metrics API(`metrics.k8s.io`)에서 대상 Pod들의 CPU·메모리 사용량을 읽어와 목표 사용률과 비교합니다. 실무에서 HPA를 붙였는데 `TARGETS`가 `<unknown>/50%` 상태로 멈춰 스케일하지 않는 경우, 대부분은 다음 두 가지 전제 누락에서 비롯됩니다.

1. **Metrics Server 미설치**: 클러스터에 `metrics-server`가 없으면 `kubectl top`과 HPA 모두 kubelet의 리소스 사용량 지표를 얻지 못합니다.
2. **Pod `resources.requests` 누락**: HPA의 `Utilization` 백분율은 `limits`가 아니라 **`requests` 대비 현재 사용량**으로 계산합니다. `Deployment`의 컨테이너 중 하나라도 `requests.cpu`가 비어 있으면 HPA는 사용률 계산을 건너뜁니다.

목표 복제본 수는 공식 `desiredReplicas = ceil(currentReplicas × (currentMetricValue / desiredMetricValue))`로 산출됩니다. 다만 미세한 부하 흔들림마다 복제본이 오르내리지 않도록 기본 **10% 허용 오차(tolerance `0.1`)**가 적용됩니다. 즉 현재 값과 목표 값의 비율이 `0.9 ~ 1.1` 사이면 HPA는 스케일 액션을 수행하지 않고 현재 복제본 수를 유지합니다.

```mermaid
flowchart TD
    MS["Metrics Server<br/>(15s 주기 kubelet 지표 수집)"] --> HPA["HPA Controller<br/>desired = ceil(current × currentUtil / targetUtil)<br/>(기본 10% tolerance 적용)"]
    HPA -->|"CPU 200% / 50% -> replicas 상향"| Dep["Deployment (2 -> 5 replicas)"]
    Drain["kubectl drain (자발적 중단)"] --> PDB{"PodDisruptionBudget<br/>ALLOWED DISRUPTIONS > 0?"}
    PDB -->|"0 (위반)"| Block["Eviction 거부 (무중단 보호)"]
    PDB -->|"1 이상"| Evict["안전하게 다른 노드로 축출"]
```

## kind 클러스터에 Metrics Server 설치하기

로컬 `kind` 노드는 자체 서명된 kubelet 인증서를 사용하므로, `metrics-server` 인자에 `--kubelet-insecure-tls`를 추가해야 정상 수집됩니다. 공식 Helm 차트(`3.14.0`)로 설치한 뒤 `kubectl top nodes`로 지표 수집을 확인했습니다.

```bash
helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/
helm upgrade --install metrics-server metrics-server/metrics-server \
  -n kube-system \
  --set 'args={--kubelet-insecure-tls,--kubelet-preferred-address-types=InternalIP,--metric-resolution=15s}' \
  --wait --timeout 120s

kubectl top nodes
```

```text
NAME                      CPU(cores)   CPU(%)   MEMORY(bytes)   MEMORY(%)
k8s-wave5-control-plane   115m         0%       978Mi           12%
k8s-wave5-worker          173m         1%       321Mi           4%
k8s-wave5-worker2         166m         1%       263Mi           3%
```

클러스터 전 노드의 CPU와 메모리 사용량이 밀리코어(`m`)와 `Mi` 단위로 반환되면 Metrics API가 정상 동작하는 상태입니다.

## PDB의 kubectl drain 차단과 HPA 스케일아웃 실측

CPU 부하를 발생시키는 `Deployment` (`replicas: 2`, `requests.cpu: 50m`, `limits.cpu: 100m`), 목표 CPU 사용률 `50%`의 `HPA`(`minReplicas: 2`, `maxReplicas: 5`), 그리고 최소 가용 Pod `2`개를 요구하는 `PodDisruptionBudget`을 함께 배포했습니다.

```yaml
# hpa-pdb.yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: cpu-app
  namespace: lab-kn2
spec:
  replicas: 2
  selector:
    matchLabels:
      app: cpu-app
  template:
    metadata:
      labels:
        app: cpu-app
    spec:
      containers:
        - name: busy
          image: busybox:1.37
          command: ["sh", "-c", "while true; do :; done"]
          resources:
            requests:
              cpu: 50m
              memory: 32Mi
            limits:
              cpu: 100m
              memory: 64Mi
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: cpu-app-hpa
  namespace: lab-kn2
spec:
  scaleTargetRef:
    apiVersion: apps/v1
    kind: Deployment
    name: cpu-app
  minReplicas: 2
  maxReplicas: 5
  metrics:
    - type: Resource
      resource:
        name: cpu
        target:
          type: Utilization
          averageUtilization: 50
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: cpu-app-pdb
  namespace: lab-kn2
spec:
  minAvailable: 2
  selector:
    matchLabels:
      app: cpu-app
```

먼저 네임스페이스를 만들고 매니페스트를 적용한 뒤, `cpu-app` Pod가 어느 워커 노드에 배치되었는지 `-o wide`로 확인합니다.

```bash
kubectl create ns lab-kn2
kubectl apply -f hpa-pdb.yaml
kubectl -n lab-kn2 rollout status deploy/cpu-app --timeout=60s
kubectl -n lab-kn2 get pod -o wide
```

### 1. PDB가 노드 드레인(Eviction)을 차단하는 동작 확인

`replicas: 2`이고 `minAvailable: 2`인 상태에서 `cpu-app` Pod가 배치된 워커 노드(`k8s-wave5-worker2`)에 `kubectl drain`을 실행했습니다. (실습 환경에서 Pod가 다른 노드에 떴다면 `-o wide`에 표시된 노드 이름을 지정합니다.)

```bash
kubectl -n lab-kn2 get pdb
kubectl drain k8s-wave5-worker2 --ignore-daemonsets --delete-emptydir-data --timeout=15s
kubectl uncordon k8s-wave5-worker2
```

```text
NAME          MIN AVAILABLE   MAX UNAVAILABLE   ALLOWED DISRUPTIONS   AGE
cpu-app-pdb   2               N/A               0                     1s

error when evicting pods/"cpu-app-775d7b4f89-82jd8" -n "lab-kn2" (will retry after 5s):
  Cannot evict pod as it would violate the pod's disruption budget.
```

`ALLOWED DISRUPTIONS`가 `0`이므로 Kubernetes API 서버가 Eviction 요청을 거부하고 5초 간격으로 재시도하며 기존 Pod를 보호합니다. 테스트가 끝난 뒤 반드시 `kubectl uncordon`으로 노드의 스케줄링 가능 상태를 복구해야 이후 스케일아웃 Pod가 정상 배치됩니다.

### 2. CPU 부하 기반 HPA 자동 스케일아웃 확인

`drain` 테스트와 `uncordon`을 마치고 배포 후 약 51초(`AGE 51s`) 시점에 `hpa`와 `deploy` 상태를 조회했습니다.

```bash
kubectl -n lab-kn2 get hpa,deploy
```

```text
NAME                                              REFERENCE            TARGETS         MINPODS   MAXPODS   REPLICAS   AGE
horizontalpodautoscaler.autoscaling/cpu-app-hpa   Deployment/cpu-app   cpu: 200%/50%   2         5         4          51s

NAME                      READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/cpu-app   5/5     5            5           51s
```

Pod가 `requests.cpu: 50m` 대비 `limits.cpu: 100m`(200%)을 모두 사용하면서 HPA가 `cpu: 200%/50%`를 관측했고, `Deployment` 복제본을 `2 → 5`(`maxReplicas`)까지 확장했습니다. 위 출력에서 `HPA REPLICAS: 4`와 `Deployment 5/5` 사이에 1개 차이가 보이는 이유는, HPA가 방금 목표치를 5로 상향해 `Deployment`가 5개까지 확장된 직후 HPA의 `status.currentReplicas` 필드가 다음 동기화 주기에 반영되는 짧은 시차 때문입니다.

## 스케일 변동(Thrashing) 방지와 PDB 설계 함정

운영 환경에서는 트래픽이 잠깐 꺾였을 때 Pod를 성급하게 줄였다가 다시 늘리는 현상(Flapping/Thrashing)을 막기 위해 `autoscaling/v2`의 `spec.behavior` 블록으로 안정화 윈도우를 조정합니다. 아래 설정은 확장(`scaleUp`)은 지연 없이 빠르게 반응하고, 축소(`scaleDown`)는 5분(`300`초) 동안 최고 권장치 기준으로 관망한 뒤 분당 1개씩만 완만하게 줄이는 패턴입니다(스케일인 동작은 5분 대기 대신 공식 `autoscaling/v2` 스펙 기준으로 정리합니다).

```yaml
# HorizontalPodAutoscaler spec.behavior 발췌 (빠른 확장, 완만한 축소)
spec:
  behavior:
    scaleUp:
      stabilizationWindowSeconds: 0
      policies:
        - type: Percent
          value: 100
          periodSeconds: 30
    scaleDown:
      stabilizationWindowSeconds: 300
      policies:
        - type: Pods
          value: 1
          periodSeconds: 60
```

> **PDB 교착(Deadlock) 주의**: 방금 실습처럼 `replicas: 2`에 `minAvailable: 2`를 걸면 `ALLOWED DISRUPTIONS`가 항상 `0`이 되어 노드 업그레이드나 클러스터 오토스케일러의 노드 축소가 영원히 막힙니다. 운영 서비스에서는 `replicas >= 2`에 `minAvailable: 1`(또는 `maxUnavailable: 1`, `maxUnavailable: 25%`)처럼 **항상 최소 1개의 허용 중단 여유분**을 남기도록 설계해야 합니다.
{: .prompt-warning }

또한 **CPU 기반 HPA나 경직된 PDB를 그대로 쓰면 안 되는 상황**도 구분해야 합니다.

- **I/O 바운드·외부 API 대기 비중이 큰 서비스**: DB 락이나 외부 API 지연으로 스레드 풀이 고갈돼도 CPU 사용률은 15~20%에 머물 수 있습니다. 이런 서비스에 CPU HPA만 걸면 응답 지연이 터져도 스케일이 일어나지 않으므로 KEDA나 Prometheus Adapter로 요청 수(RPS)나 큐 깊이 기반 확장을 써야 합니다.
- **단일 복제본(`replicas: 1`) 상태 저장 워크로드에 `minAvailable: 1` PDB 적용**: 노드를 비울 수 있는 여유분이 0이 되어 클러스터 보안 패치와 노드 교체가 매번 중단됩니다. 단기 점검 중단을 허용할 수 없다면 먼저 다중 복제본(HA) 구조로 전환한 뒤 PDB를 걸어야 합니다.

## 운영 점검 체크리스트

- **HPA와 GitOps `replicas` 충돌 방지**: HPA가 관리하는 `Deployment`의 `spec.replicas`를 Git 매니페스트에 고정해 두면 Argo CD가 동기화할 때마다 복제본 수를 되돌려 버립니다. HPA 대상 `Deployment`에서는 `spec.replicas` 필드를 생략하거나 Argo CD `ignoreDifferences`에 등록합니다.
- **PDB는 자발적 중단(Voluntary Disruption)만 보호**: `kubectl drain`, 노드 업그레이드, Cluster Autoscaler 축소는 막아 주지만, 하드웨어 고장이나 OOMKilled 같은 비자발적 중단(Involuntary Disruption)은 막지 못합니다. 리소스 상한과 무중단 종료는 [Kubernetes Probe와 리소스 제한, preStop 무중단 종료 설정](/posts/kubernetes-probes-resource-limits-prestop-shutdown/)과 함께 적용해야 합니다.
- **JVM 워밍업 시간 고려**: Spring Boot처럼 기동 직후 클래스 로딩과 JIT 컴파일로 CPU가 일시적으로 치솟는 앱은 `startupProbe`와 `readinessProbe`를 정확히 설정해야 초기 부하가 HPA의 과도한 연쇄 확장을 유발하지 않습니다.

## 참고 자료

{% linkpreview "https://kubernetes.io/docs/tasks/run-application/horizontal-pod-autoscale/" %}

{% linkpreview "https://kubernetes.io/docs/tasks/run-application/configure-pdb/" %}

{% linkpreview "https://github.com/kubernetes-sigs/metrics-server" %}
