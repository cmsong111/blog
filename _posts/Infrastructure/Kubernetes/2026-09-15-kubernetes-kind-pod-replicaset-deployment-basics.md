---
title: "kind 로컬 클러스터로 확인하는 Kubernetes Pod·ReplicaSet·Deployment 동작"
description: "kind 3노드 로컬 클러스터에서 Deployment, ReplicaSet, Pod 소유 계층과 자가 복구, RollingUpdate 및 롤백 동작을 실측하고 Docker·Swarm과의 차이를 정리합니다."
date: 2026-09-15 09:00:00 +0900
tags: [kubernetes, docker, nginx, architecture]
alt_url: /en/posts/kubernetes-kind-pod-replicaset-deployment-basics/
mermaid: true
---

> Docker에서 단일 컨테이너를 실행하는 방식과 달리 Kubernetes는 Deployment, ReplicaSet, Pod 세 계층으로 워크로드의 수명과 배포를 분리합니다. `kind` 3노드 로컬 클러스터에서 소유 계층, Pod 삭제 후 1초 내 자가 복구, 이미지 롤링 업데이트와 롤백 동작을 직접 확인했습니다.

> 본 글의 실행 결과는 macOS(`arm64`) 호스트 위 `kind v0.33.0`, `kubectl v1.36.1`, Kubernetes `v1.37.0`(`containerd://2.3.4`) 3노드 클러스터에서 확인했습니다. 다루는 핵심 리소스 스펙(`apps/v1`, `v1`)은 Kubernetes 1.35~1.37에서 동일하게 동작합니다.
{: .prompt-info }

## Docker 컨테이너와 Kubernetes 워크로드 계층 비교

[Docker 컨테이너 실행과 볼륨·바인드 마운트·브리지 네트워크 사용법](/posts/docker-container-volumes-networks/)에서는 단일 호스트에서 `docker run`으로 컨테이너를 직접 띄우고 관리했습니다. 이 방식에서는 컨테이너가 곧 실행과 관리의 최소 단위입니다. 반면 Kubernetes는 컨테이너를 직접 스케줄링하지 않고 **Pod**, **ReplicaSet**, **Deployment**라는 세 단계 추상화로 책임을 나눕니다.

| 비교 항목 | 단일 Docker (`docker run`) | Docker Swarm | Kubernetes |
| :--- | :--- | :--- | :--- |
| **배포 최소 단위** | Container | Task (단일 Container) | Pod (1개 이상 Container) |
| **복제·자가 복구** | `--restart` (로컬 재시작) | Service 매니저가 Task 재배치 | ReplicaSet 컨트롤 루프 |
| **롤링 업데이트·이력** | 수동 중지 후 재생성 | Service `update_config` | Deployment 리비전 관리 |
| **네트워크 정체성** | 컨테이너별 브리지 IP | Overlay VIP / Task IP | Pod별 고유 IP (교체 시 변경) |

세 계층이 나뉜 이유는 변경 주기와 책임이 서로 다르기 때문입니다.

- **Pod**: Kubernetes가 스케줄링하는 최소 실행 단위입니다. 같은 Pod 안의 컨테이너들은 하나의 네트워크 네임스페이스(동일 IP, `localhost` 통신)와 볼륨을 공유합니다. 대부분 메인 앱 컨테이너 하나만 두지만, 로그 수집기나 프록시처럼 생애주기를 함께해야 하는 보조 컨테이너를 묶을 때도 사용합니다.
- **ReplicaSet**: 라벨 셀렉터(`selector`)에 일치하는 Pod 개수를 목표치(`replicas`)와 계속 대조하는 컨트롤러입니다. 실행 중인 Pod가 사라지거나 노드가 장애를 일으키면 새 Pod를 만들어 숫자를 맞춥니다.
- **Deployment**: ReplicaSet 위에서 선언적 업데이트와 배포 이력을 관리합니다. 컨테이너 이미지를 바꾸면 기존 Pod를 바로 덮어쓰지 않고 새 ReplicaSet을 만들어 점진적으로 교체(RollingUpdate)하며, 문제가 생기면 이전 ReplicaSet으로 되돌립니다.

[Docker Swarm에서 서비스 복제와 노드 재배치 확인하기](/posts/docker-swarm-service-replicas/)에서 살펴본 Swarm은 `Service → Task`의 2단계 구조로 단순하지만, Kubernetes는 복제 유지(ReplicaSet)와 배포 전략·이력(Deployment)을 분리해 컨트롤러 단위로 확장할 수 있게 설계했습니다.

```mermaid
flowchart TD
    D["Deployment<br/>(web-app)"] -->|"리비전 관리"| RS["ReplicaSet<br/>(web-app-df4446b8f)"]
    RS -->|"복제 수 유지"| P1["Pod 1<br/>(worker2)"]
    RS -->|"복제 수 유지"| P2["Pod 2<br/>(worker)"]
    P1 --> C1["nginx 컨테이너"]
    P2 --> C2["nginx 컨테이너"]
```

## kind 3노드 클러스터 준비와 Deployment 소유 계층 확인

클라우드 매니지드 클러스터 없이도 `kind`(Kubernetes IN Docker)를 사용하면 Docker 컨테이너를 노드로 삼아 멀티 노드 클러스터를 로컬에 띄울 수 있습니다. 이번 실습은 컨트롤 플레인 1대와 워커 노드 2대로 구성된 3노드 클러스터(`kind-k8s-lab`)에서 진행했습니다.

```bash
kubectl --context kind-k8s-lab wait --for=condition=Ready nodes --all --timeout=60s
kubectl --context kind-k8s-lab get nodes -o wide
```

```text
node/k8s-lab-control-plane condition met
node/k8s-lab-worker condition met
node/k8s-lab-worker2 condition met
NAME                    STATUS   ROLES           AGE   VERSION   INTERNAL-IP   EXTERNAL-IP   OS-IMAGE                       KERNEL-VERSION            CONTAINER-RUNTIME
k8s-lab-control-plane   Ready    control-plane   79s   v1.37.0   172.22.0.4    <none>        Debian GNU/Linux 13 (trixie)   7.0.14-linuxkit (arm64)   containerd://2.3.4
k8s-lab-worker          Ready    <none>          65s   v1.37.0   172.22.0.2    <none>        Debian GNU/Linux 13 (trixie)   7.0.14-linuxkit (arm64)   containerd://2.3.4
k8s-lab-worker2         Ready    <none>          65s   v1.37.0   172.22.0.3    <none>        Debian GNU/Linux 13 (trixie)   7.0.14-linuxkit (arm64)   containerd://2.3.4
```

이제 전용 네임스페이스(`lab-d4-workloads`)와 `nginx:1.27-alpine` 복제본 2개를 띄우는 최소 매니페스트를 작성합니다. `spec.selector.matchLabels`와 `spec.template.metadata.labels`가 일치해야 ReplicaSet이 자신이 관리할 Pod를 식별합니다.

```yaml
# web-app-deployment.yaml
apiVersion: v1
kind: Namespace
metadata:
  name: lab-d4-workloads
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web-app
  namespace: lab-d4-workloads
spec:
  replicas: 2
  selector:
    matchLabels:
      app: web-app
  template:
    metadata:
      labels:
        app: web-app
    spec:
      containers:
        - name: nginx
          image: nginx:1.27-alpine
          ports:
            - containerPort: 80
```

매니페스트를 적용한 뒤 Deployment, ReplicaSet, Pod 상태와 각 리소스의 `metadata.ownerReferences` 필드를 조회했습니다.

```bash
kubectl --context kind-k8s-lab apply -f web-app-deployment.yaml
kubectl --context kind-k8s-lab -n lab-d4-workloads rollout status deployment/web-app --timeout=90s
kubectl --context kind-k8s-lab -n lab-d4-workloads get deploy,rs,pod -o wide
kubectl --context kind-k8s-lab -n lab-d4-workloads get rs -o 'custom-columns=NAME:.metadata.name,OWNER_KIND:.metadata.ownerReferences[0].kind,OWNER_NAME:.metadata.ownerReferences[0].name'
kubectl --context kind-k8s-lab -n lab-d4-workloads get pod -o 'custom-columns=NAME:.metadata.name,OWNER_KIND:.metadata.ownerReferences[0].kind,OWNER_NAME:.metadata.ownerReferences[0].name,IP:.status.podIP,NODE:.spec.nodeName'
```

```text
NAME                      READY   UP-TO-DATE   AVAILABLE   AGE   CONTAINERS   IMAGES              SELECTOR
deployment.apps/web-app   2/2     2            2           5s    nginx        nginx:1.27-alpine   app=web-app

NAME                                DESIRED   CURRENT   READY   AGE   CONTAINERS   IMAGES              SELECTOR
replicaset.apps/web-app-df4446b8f   2         2         2       5s    nginx        nginx:1.27-alpine   app=web-app,pod-template-hash=df4446b8f

NAME                          READY   STATUS    RESTARTS   AGE   IP           NODE              NOMINATED NODE   READINESS GATES
pod/web-app-df4446b8f-4dp46   1/1     Running   0          5s    10.244.1.2   k8s-lab-worker2   <none>           <none>
pod/web-app-df4446b8f-s9mdz   1/1     Running   0          5s    10.244.2.3   k8s-lab-worker    <none>           <none>

NAME                OWNER_KIND   OWNER_NAME
web-app-df4446b8f   Deployment   web-app

NAME                      OWNER_KIND   OWNER_NAME          IP           NODE
web-app-df4446b8f-4dp46   ReplicaSet   web-app-df4446b8f   10.244.1.2   k8s-lab-worker2
web-app-df4446b8f-s9mdz   ReplicaSet   web-app-df4446b8f   10.244.2.3   k8s-lab-worker
```

결과에서 두 가지 구조적 특징이 드러납니다. 첫째, `ownerReferences`를 따라가면 `Deployment(web-app)` → `ReplicaSet(web-app-df4446b8f)` → `Pod 2개`의 소유 사슬이 정확히 연결됩니다. ReplicaSet 이름 뒤에 붙은 `df4446b8f`는 Pod 템플릿의 해시(`pod-template-hash`)이며, 같은 해시가 셀렉터에도 자동으로 추가됩니다. 둘째, 스케줄러가 두 Pod를 서로 다른 워커 노드(`k8s-lab-worker2`, `k8s-lab-worker`)에 분산 배치해 단일 노드 장애 시 전체 중단을 피합니다.

## Pod 삭제 시 ReplicaSet 자가 복구 동작 확인

이제 실행 중인 Pod 하나(`web-app-df4446b8f-4dp46`, IP `10.244.1.2`)를 수동으로 삭제하고 ReplicaSet 컨트롤러가 어떻게 반응하는지 확인했습니다.

```bash
kubectl --context kind-k8s-lab -n lab-d4-workloads delete pod web-app-df4446b8f-4dp46
kubectl --context kind-k8s-lab -n lab-d4-workloads wait --for=condition=Ready pod -l app=web-app --timeout=90s
kubectl --context kind-k8s-lab -n lab-d4-workloads get pod -o wide
kubectl --context kind-k8s-lab -n lab-d4-workloads get events --sort-by='.lastTimestamp' --field-selector involvedObject.kind=ReplicaSet
```

```text
pod "web-app-df4446b8f-4dp46" deleted from lab-d4-workloads namespace
pod/web-app-df4446b8f-s4d9c condition met
pod/web-app-df4446b8f-s9mdz condition met

NAME                          READY   STATUS    RESTARTS   AGE   IP           NODE              NOMINATED NODE   READINESS GATES
pod/web-app-df4446b8f-s4d9c   1/1     Running   0          1s    10.244.1.3   k8s-lab-worker2   <none>           <none>
pod/web-app-df4446b8f-s9mdz   1/1     Running   0          13s   10.244.2.3   k8s-lab-worker    <none>           <none>

LAST SEEN   TYPE     REASON             OBJECT                         MESSAGE
13s         Normal   SuccessfulCreate   replicaset/web-app-df4446b8f   Created pod: web-app-df4446b8f-4dp46
13s         Normal   SuccessfulCreate   replicaset/web-app-df4446b8f   Created pod: web-app-df4446b8f-s9mdz
1s          Normal   SuccessfulCreate   replicaset/web-app-df4446b8f   Created pod: web-app-df4446b8f-s4d9c
```

삭제 명령 직후 ReplicaSet 컨트롤러가 현재 상태(1개)와 목표 상태(2개)의 차이를 감지해 약 **1초** 만에 새 Pod(`web-app-df4446b8f-s4d9c`)를 생성했습니다. 다른 워커 노드의 기존 Pod(`web-app-df4446b8f-s9mdz`)는 중단 없이 유지되었습니다.

여기서 주의할 점은 **복구된 Pod가 이전 Pod를 재시작한 것이 아니라 완전히 새로운 이름과 새로운 IP(`10.244.1.2` → `10.244.1.3`)를 받았다는 사실**입니다. 단일 호스트에서 `docker run --name web --restart always`로 띄운 컨테이너는 같은 이름과 네트워크 설정으로 제자리에서 재시작되지만, Kubernetes의 Pod는 언제든 교체되는 일회용(ephemeral) 리소스입니다. 따라서 애플리케이션 설정이나 다른 서비스에서 Pod IP를 직접 참조하면 자가 복구 직후 통신이 끊기며, 안정적인 접속 지점을 유지하려면 별도의 Service와 CoreDNS를 앞단에 두어야 합니다.

## RollingUpdate와 Rollback 동작 및 선언적 관리 주의점

이번에는 이미지를 `nginx:1.27-alpine`에서 `nginx:1.28-alpine`으로 변경해 RollingUpdate를 관찰하고, 이어서 `kubectl rollout undo`로 이전 버전으로 되돌려 보았습니다.

```bash
# 1. 이미지 변경 (RollingUpdate)
kubectl --context kind-k8s-lab -n lab-d4-workloads set image deployment/web-app nginx=nginx:1.28-alpine
kubectl --context kind-k8s-lab -n lab-d4-workloads rollout status deployment/web-app --timeout=90s
kubectl --context kind-k8s-lab -n lab-d4-workloads rollout history deployment/web-app
kubectl --context kind-k8s-lab -n lab-d4-workloads get rs -o wide

# 2. 이전 리비전으로 롤백
kubectl --context kind-k8s-lab -n lab-d4-workloads rollout undo deployment/web-app
kubectl --context kind-k8s-lab -n lab-d4-workloads rollout status deployment/web-app --timeout=90s
kubectl --context kind-k8s-lab -n lab-d4-workloads rollout history deployment/web-app
kubectl --context kind-k8s-lab -n lab-d4-workloads get rs -o wide
kubectl --context kind-k8s-lab -n lab-d4-workloads get events --sort-by='.lastTimestamp' --field-selector involvedObject.kind=Deployment
```

먼저 RollingUpdate가 끝난 시점의 리비전과 ReplicaSet 목록입니다.

```text
deployment "web-app" successfully rolled out
REVISION  CHANGE-CAUSE
1         <none>
2         <none>

NAME                                 DESIRED   CURRENT   READY   AGE   CONTAINERS   IMAGES              SELECTOR
replicaset.apps/web-app-5d986f8566   2         2         2       10s   nginx        nginx:1.28-alpine   app=web-app,pod-template-hash=5d986f8566
replicaset.apps/web-app-df4446b8f    0         0         0       32s   nginx        nginx:1.27-alpine   app=web-app,pod-template-hash=df4446b8f
```

Deployment는 기존 ReplicaSet(`web-app-df4446b8f`)의 이미지를 직접 고치지 않고, 새 템플릿 해시를 가진 `web-app-5d986f8566`(Revision 2)을 새로 만들었습니다. 기존 ReplicaSet은 삭제되지 않고 `DESIRED: 0` 상태로 남아 롤백에 대비합니다. 이어서 `rollout undo`를 실행한 출력과 전체 `ScalingReplicaSet` 이벤트 로그입니다.

```text
Warning: resource deployments/web-app was previously managed with 'kubectl apply'. Rolling back will not update the kubectl.kubernetes.io/last-applied-configuration annotation, which may cause unexpected behavior on future 'kubectl apply' operations. Consider using 'kubectl apply' with your previous configuration file instead.
deployment.apps/web-app rolled back
deployment "web-app" successfully rolled out
REVISION  CHANGE-CAUSE
2         <none>
3         <none>

NAME                                 DESIRED   CURRENT   READY   AGE   CONTAINERS   IMAGES              SELECTOR
replicaset.apps/web-app-5d986f8566   0         0         0       11s   nginx        nginx:1.28-alpine   app=web-app,pod-template-hash=5d986f8566
replicaset.apps/web-app-df4446b8f    2         2         2       33s   nginx        nginx:1.27-alpine   app=web-app,pod-template-hash=df4446b8f

LAST SEEN   TYPE     REASON              OBJECT               MESSAGE
33s         Normal   ScalingReplicaSet   deployment/web-app   Scaled up replica set web-app-df4446b8f from 0 to 2
11s         Normal   ScalingReplicaSet   deployment/web-app   Scaled up replica set web-app-5d986f8566 from 0 to 1
7s          Normal   ScalingReplicaSet   deployment/web-app   Scaled down replica set web-app-df4446b8f from 2 to 1
7s          Normal   ScalingReplicaSet   deployment/web-app   Scaled up replica set web-app-5d986f8566 from 1 to 2
1s          Normal   ScalingReplicaSet   deployment/web-app   Scaled down replica set web-app-df4446b8f from 1 to 0
1s          Normal   ScalingReplicaSet   deployment/web-app   Scaled up replica set web-app-df4446b8f from 0 to 1
0s          Normal   ScalingReplicaSet   deployment/web-app   Scaled down replica set web-app-5d986f8566 from 2 to 1
0s          Normal   ScalingReplicaSet   deployment/web-app   Scaled up replica set web-app-df4446b8f from 1 to 2
0s          Normal   ScalingReplicaSet   deployment/web-app   Scaled down replica set web-app-5d986f8566 from 1 to 0
```

이벤트 순서를 보면 기본 `RollingUpdate` 전략(`maxSurge: 25%`는 올림해 1개, `maxUnavailable: 25%`는 내림해 0개 — 복제본 2개 기준 최대 3개까지 늘리며 가용 Pod 2개를 유지)이 그대로 드러납니다. 업데이트 시 구 RS를 먼저 줄이지 않고 신 RS를 `0 → 1`로 먼저 늘린 뒤, 구 RS를 `2 → 1`로 줄이고, 이어서 신 RS `1 → 2`와 구 RS `1 → 0`을 순차 완료했습니다. 롤백 시에도 기존 RS(`web-app-df4446b8f`)가 Revision 3으로 번호를 갱신하며 동일한 교차 스케일링으로 복원되었습니다.

> `kubectl apply`로 관리하는 리소스에 `kubectl set image`나 `kubectl rollout undo` 같은 명령형(imperative) 명령을 섞어 쓰면 위 경고처럼 `kubectl.kubernetes.io/last-applied-configuration` 어노테이션이 최신 상태와 어긋납니다. 이후 다시 `kubectl apply`를 실행할 때 3-way merge 결과가 의도와 달라질 수 있으므로, 매니페스트를 Git으로 관리하는 실무 환경에서는 이전 버전 YAML을 되돌린 뒤 `kubectl apply`로 선언적 롤백을 수행하는 편이 안전합니다.
{: .prompt-warning }

또한 이번 최소 예제는 `readinessProbe`를 생략했기 때문에 컨테이너 프로세스가 시작되자마자 Ready로 간주되었습니다. Spring Boot처럼 기동 시간이 필요한 애플리케이션을 무중단으로 교체하려면 `readinessProbe`와 종료 훅(`preStop`)을 함께 설정해야 트래픽 유실을 막을 수 있습니다.

## Docker Compose·Swarm·Kubernetes 선택 기준과 도입 보류 조건

Kubernetes의 자가 복구와 롤링 업데이트는 강력하지만, 모든 서비스에 기본 선택지는 아닙니다. 팀 규모와 인프라 요구사항에 따라 도구별 운영 비용 차이가 크게 벌어집니다.

| 판단 기준 | Docker / Compose | Docker Swarm | Kubernetes |
| :--- | :--- | :--- | :--- |
| **적합한 호스트 수** | 단일 서버 1대 | 소규모 멀티 노드 (2~10대) | 멀티 노드 및 탄력적 확장 |
| **핵심 강점** | 설정 단순, 로컬·소규모 배포 빠름 | Docker Engine 내장, 낮은 학습 곡선 | 표준 API, 생태계·자동화·세밀한 제어 |
| **자가 복구·무중단 배포** | 단일 호스트 재시작만 지원 | 노드 장애 재배치·순차 갱신 지원 | 컨트롤 루프·전략·프로브 정교 제어 |
| **운영 복잡도** | 낮음 | 중간 | 높음 (컨트롤 플레인·CNI·스토리지 관리) |

다음 조건에 해당한다면 **Kubernetes 도입을 보류**하는 편이 합리적입니다.

- 단일 서버 한 대에서 트래픽을 충분히 감당할 수 있는 사이드 프로젝트나 내부 도구라면 Docker Compose로 충분합니다.
- 클러스터 업그레이드, CNI 네트워크, 스토리지 클래스, RBAC 보안을 전담하거나 학습할 운영 여력이 없는 소규모 팀이 무리하게 Kubernetes를 올리면 애플리케이션 개발보다 클러스터 유지보수 비용이 더 커집니다.
- 멀티 노드 고가용성만 빠르게 필요하고 Docker 생태계에 익숙하다면, 관리형 Kubernetes 비용과 복잡도를 감수하기 전에 Docker Swarm이나 클라우드 매니지드 컨테이너 서비스(ECS, Cloud Run 등)가 현실적인 대안이 될 수 있습니다.

반대로 여러 팀이 공통 플랫폼 위에서 다수의 마이크로서비스를 배포하거나, 트래픽에 따른 자동 스케일링(HPA), 세밀한 트래픽 라우팅(Gateway API), 선언적 GitOps 파이프라인이 필요하다면 Kubernetes의 계층 구조가 확실한 이점을 줍니다.

## 실무 적용 전 점검 사항

이번 실습처럼 `kind` 로컬 클러스터에서 워크로드 동작을 익힌 뒤 실제 환경에 Deployment를 적용할 때는 아래 네 가지를 함께 점검합니다.

1. **Pod를 불변·일회용 단위로 설계했는가**: Pod 이름과 IP는 자가 복구와 업데이트 때마다 바뀝니다. 로컬 파일시스템에 상태를 저장하거나 Pod IP를 하드코딩하지 않고, 외부 스토리지와 Service DNS를 통해 통신하도록 구성합니다.
2. **선언적 관리 방식을 하나로 통일했는가**: `kubectl apply` 또는 GitOps 도구로 관리하는 Deployment에는 긴급 상황을 제외하고 `set image`·`rollout undo`를 섞지 않으며, 어쩔 수 없이 긴급 롤백했다면 Git 매니페스트도 즉시 동기화합니다.
3. **롤링 업데이트의 실제 준비 완료 조건을 정의했는가**: `readinessProbe` 없이 RollingUpdate를 실행하면 앱이 초기화되기 전에 이전 Pod가 내려갈 수 있습니다.
4. **리소스 정리와 네임스페이스 격리를 지켰는가**: 로컬 `kind` 실습이 끝나면 전용 네임스페이스를 삭제(`kubectl delete namespace lab-d4-workloads`)해 클러스터 상태를 깔끔하게 유지합니다.

{% linkpreview "https://kubernetes.io/docs/concepts/workloads/controllers/deployment/" %}

{% linkpreview "https://kind.sigs.k8s.io/docs/user/quick-start/" %}
