---
title: "Kubernetes PV·PVC·StorageClass와 StatefulSet 상태 저장 설계"
description: "Kubernetes PV·PVC·StorageClass의 WaitForFirstConsumer 지연 바인딩, ReadWriteOnce 충돌 시점, StatefulSet volumeClaimTemplates의 영속성과 선택 기준을 kind 3노드에서 확인합니다."
date: 2026-09-20 09:00:00 +0900
tags: [kubernetes, storage, database, architecture]
alt_url: /en/posts/kubernetes-pv-pvc-storageclass-statefulset/
mermaid: true
---

> Kubernetes에서 `ReadWriteOnce` PVC 하나를 다중 복제본 `Deployment`에 연결하면 다른 노드의 Pod가 스토리지 제약에 막혀 기동하지 못합니다. `kind` 3노드 클러스터에서 `WaitForFirstConsumer` 지연 바인딩, `ReadWriteOnce` 스케줄링 실패, `StatefulSet`의 Pod별 PVC·고정 DNS와 데이터 영속성을 직접 확인하고 상태 저장 설계 기준을 정리합니다.

> 이 글의 모든 `kubectl` 명령과 출력은 로컬 `kind v0.33.0` 3노드 클러스터(Kubernetes `v1.37.0`, `kubectl v1.36.1`, `k8s-lab-control-plane`·`k8s-lab-worker`·`k8s-lab-worker2`, `arm64`, `containerd://2.3.4`)와 `busybox:1.36` 이미지에서 실행한 결과입니다. AWS EBS나 GCP Persistent Disk 같은 클라우드 블록 스토리지의 CSI `Multi-Attach error` 동작은 로컬 `kind`에서 직접 프로비저닝하지 않고 Kubernetes 공식 스토리지 아키텍처 기준으로 비교해 설명합니다.
{: .prompt-info }

## PV, PVC, StorageClass의 역할 분리와 WaitForFirstConsumer

단일 호스트 컨테이너 환경에서는 [Docker 볼륨과 바인드 마운트](/posts/docker-volume-bind-mount-permission/)처럼 호스트 디스크 경로를 직접 마운트하면 충분합니다. 하지만 노드가 여러 대인 클러스터에서는 Pod가 어느 노드에 스케줄링될지 실행 전까지 알 수 없습니다. [Docker Swarm 상태 있는 서비스](/posts/docker-swarm-stateful-storage-placement-constraints/)에서 확인했듯, 클러스터가 스토리지 위치와 컨테이너 배치를 함께 조율하지 않으면 노드가 바뀔 때 빈 볼륨이 마운트되거나 데이터가 고립됩니다.

Kubernetes는 이 문제를 세 가지 리소스로 분리해 해결합니다.

- **PersistentVolume (PV)**: 클러스터에 실제로 프로비저닝된 스토리지 조각(로컬 디스크, AWS EBS, NFS 등)입니다.
- **PersistentVolumeClaim (PVC)**: 워크로드가 필요한 용량과 접근 모드(`ReadWriteOnce` 등)를 요청하는 명세입니다.
- **StorageClass**: PVC 요청이 들어왔을 때 어떤 프로비저너로, 어떤 회수 정책(`reclaimPolicy`)과 바인딩 시점(`volumeBindingMode`)을 적용해 PV를 자동 생성할지 정의하는 템플릿입니다.

`kind` 클러스터의 기본 `StorageClass`인 `standard`를 조회하고, 100Mi 용량의 `ReadWriteOnce` PVC를 단독으로 생성해 보았습니다.

```yaml
# shared-rwo-pvc.yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: shared-rwo-pvc
  namespace: lab-d4-storage
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: standard
  resources:
    requests:
      storage: 100Mi
```

```text
$ kubectl get storageclass standard \
  -o custom-columns=NAME:.metadata.name,PROVISIONER:.provisioner,RECLAIM:.reclaimPolicy,BINDING:.volumeBindingMode
NAME       PROVISIONER             RECLAIM   BINDING
standard   rancher.io/local-path   Delete    WaitForFirstConsumer

$ kubectl get pvc -n lab-d4-storage
NAME             STATUS    VOLUME   CAPACITY   ACCESS MODES   STORAGECLASS   AGE
shared-rwo-pvc   Pending                                      standard       3s

$ kubectl describe pvc shared-rwo-pvc -n lab-d4-storage
Events:
  Type    Reason                Age              From                         Message
  ----    ------                ----             ----                         -------
  Normal  WaitForFirstConsumer  0s (x2 over 3s)  persistentvolume-controller  waiting for first consumer to be created before binding
```

PVC를 만들었는데도 `Bound`가 아니라 `Pending`으로 머무르는 이유는 `volumeBindingMode`가 `WaitForFirstConsumer`이기 때문입니다. 만약 `Immediate` 모드였다면 Pod가 생기기 전에 임의의 노드나 가용 영역(AZ)에 PV가 먼저 만들어집니다. 이후 Pod가 리소스 부족이나 Affinity 제약 때문에 다른 노드·AZ에만 배치될 수 있는 상황이라면 볼륨과 Pod의 위치가 어긋나 스케줄링이 실패합니다. `WaitForFirstConsumer`는 첫 소비자 Pod가 스케줄링되는 순간까지 PV 생성과 바인딩을 미뤄 이런 토폴로지 불일치를 막습니다.

## 단일 ReadWriteOnce PVC를 여러 Pod가 마운트할 때 생기는 충돌

이번에는 방금 만든 `shared-rwo-pvc` 하나를 `replicas: 2`인 `Deployment`에 마운트했습니다. 두 복제본이 서로 다른 워커 노드에 배치되도록 `podAntiAffinity`(`topologyKey: kubernetes.io/hostname`)를 추가해 멀티 노드 분산 상황을 강제했습니다.

```yaml
# rwo-deploy.yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: rwo-deploy
  namespace: lab-d4-storage
spec:
  replicas: 2
  selector:
    matchLabels:
      app: rwo-deploy
  template:
    metadata:
      labels:
        app: rwo-deploy
    spec:
      affinity:
        podAntiAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            - labelSelector:
                matchLabels:
                  app: rwo-deploy
              topologyKey: kubernetes.io/hostname
      containers:
        - name: app
          image: busybox:1.36
          command: ["sh", "-c", "echo \"started on $(hostname)\" >> /data/boot.log; sleep 3600"]
          volumeMounts:
            - name: shared-vol
              mountPath: /data
      volumes:
        - name: shared-vol
          persistentVolumeClaim:
            claimName: shared-rwo-pvc
```

배포 직후 PVC, PV의 `nodeAffinity`, Pod 상태와 이벤트를 확인한 결과입니다.

```text
$ kubectl get pvc -n lab-d4-storage
NAME             STATUS   VOLUME                                     CAPACITY   ACCESS MODES   STORAGECLASS   AGE
shared-rwo-pvc   Bound    pvc-7d238d37-756d-4244-9205-feee56a94f71   100Mi      RWO            standard       16s

# 동적 생성된 PV의 nodeAffinity 발췌
spec:
  accessModes:
  - ReadWriteOnce
  hostPath:
    path: /var/local-path-provisioner/pvc-7d238d37-756d-4244-9205-feee56a94f71_lab-d4-storage_shared-rwo-pvc
    type: DirectoryOrCreate
  nodeAffinity:
    required:
      nodeSelectorTerms:
      - matchExpressions:
        - key: kubernetes.io/hostname
          operator: In
          values:
          - k8s-lab-worker

$ kubectl get pods -n lab-d4-storage -l app=rwo-deploy -o wide
NAME                         READY   STATUS    RESTARTS   AGE   IP           NODE
rwo-deploy-b964fd646-f6zqc   1/1     Running   0          13s   10.244.2.9   k8s-lab-worker
rwo-deploy-b964fd646-s5xjq   0/1     Pending   0          13s   <none>       <none>

$ kubectl describe pod rwo-deploy-b964fd646-s5xjq -n lab-d4-storage
Events:
  Type     Reason            Age                From               Message
  ----     ------            ----               ----               -------
  Warning  FailedScheduling  11s (x3 over 11s)  default-scheduler  0/3 nodes are available: 1 node(s) didn't match PersistentVolume's node affinity, 1 node(s) didn't match pod anti-affinity rules, 1 node(s) had untolerated taint(s).
```

첫 번째 Pod(`rwo-deploy-b964fd646-f6zqc`)가 `k8s-lab-worker`에 배치되자 `local-path` 프로비저너가 해당 노드의 `hostPath`로 PV를 만들고 `nodeAffinity`를 `k8s-lab-worker`에 고정했습니다. 그 결과 두 번째 Pod(`rwo-deploy-b964fd646-s5xjq`)는 세 노드 중 어디에도 갈 수 없게 됩니다. 컨트롤 플레인 노드는 taint 때문에, `k8s-lab-worker`는 `podAntiAffinity` 때문에, 나머지 워커(`k8s-lab-worker2`)는 PV의 `nodeAffinity` 때문에 제외되어 **스케줄러 단계에서 `Pending`**에 멈춥니다.

여기서 로컬 프로비저너와 클라우드 블록 스토리지의 실패 시점 차이를 정확히 구분해야 합니다.

- **로컬 프로비저너(`rancher.io/local-path` 등)**: PV 자체가 특정 노드의 로컬 경로에 묶이고 `nodeAffinity`가 강제되므로, 다른 노드에 떠야 하는 두 번째 Pod는 **스케줄러 단계(`FailedScheduling`)**에서 `Pending` 상태로 차단됩니다.
- **클라우드 네트워크 블록 스토리지(AWS EBS, GCP Persistent Disk CSI)**: PV가 특정 노드가 아니라 가용 영역(AZ) 단위에 속하므로 두 번째 Pod가 같은 AZ의 다른 노드에 스케줄링될 수 있습니다. 그러나 이후 **Attach 단계(`AttachDetachController`)**에서 이미 다른 노드에 붙은 RWO 볼륨을 중복 부착하려다 **`FailedAttachVolume: Multi-Attach error for volume`**이 발생하며 Pod가 `ContainerCreating`에 묶입니다.

한 가지 더 주의할 점이 있습니다. `ReadWriteOnce`는 "Pod 1개만 접근"이 아니라 **"노드 1개에서만 읽기/쓰기 마운트"**를 뜻합니다. `podAntiAffinity`가 없다면 두 Pod가 우연히 같은 노드에 스케줄링되어 하나의 RWO 볼륨에 동시에 쓰기를 시도할 수 있고, 애플리케이션 레벨 잠금이 없다면 데이터 파일이 손상됩니다. 단일 Pod 단독 접근을 강제해야 한다면 `ReadWriteOncePod`를 써야 합니다.

## StatefulSet과 volumeClaimTemplates로 고유 스토리지와 DNS 유지하기

상태를 저장하는 워크로드는 모든 복제본이 같은 PVC를 나눠 쓰는 대신, 복제본마다 자기 전용 PVC와 고정된 네트워크 식별자를 가져야 합니다. `Deployment`와 `StatefulSet`의 스토리지 바인딩 구조 차이는 다음과 같습니다.

```mermaid
flowchart TD
    D["Deployment (2 replicas)"] --> D0["Pod A (공유 마운트)"]
    D --> D1["Pod B (충돌/Pending)"]
    D0 --> P0["단일 RWO PVC"]
    D1 -.->|"노드 불일치/Multi-Attach"| P0

    S["StatefulSet (2 replicas)"] --> S0["stateful-app-0"]
    S --> S1["stateful-app-1"]
    S0 --> PV0["data-stateful-app-0"]
    S1 --> PV1["data-stateful-app-1"]
```

Headless Service(`clusterIP: None`)와 `StatefulSet`의 `volumeClaimTemplates`를 함께 선언해 두 복제본에 독립 PVC와 고정 DNS가 부여되는지 확인했습니다.

```yaml
# statefulset.yaml
apiVersion: v1
kind: Service
metadata:
  name: db-headless
  namespace: lab-d4-storage
spec:
  clusterIP: None
  selector:
    app: stateful-app
  ports:
    - name: web
      port: 80
---
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: stateful-app
  namespace: lab-d4-storage
spec:
  serviceName: db-headless
  replicas: 2
  selector:
    matchLabels:
      app: stateful-app
  template:
    metadata:
      labels:
        app: stateful-app
    spec:
      containers:
        - name: app
          image: busybox:1.36
          command: ["sh", "-c", "sleep 3600"]
          volumeMounts:
            - name: data
              mountPath: /data
  volumeClaimTemplates:
    - metadata:
        name: data
      spec:
        accessModes:
          - ReadWriteOnce
        storageClassName: standard
        resources:
          requests:
            storage: 100Mi
```

적용 후 생성된 Pod, PVC, Headless Service와 CoreDNS 조회 결과입니다.

```text
$ kubectl get pods,pvc,svc -n lab-d4-storage -o wide
NAME                 READY   STATUS    RESTARTS   AGE   IP            NODE
pod/stateful-app-0   1/1     Running   0          11s   10.244.1.10   k8s-lab-worker2
pod/stateful-app-1   1/1     Running   0          3s    10.244.2.13   k8s-lab-worker

NAME                                        STATUS   VOLUME                                     CAPACITY   ACCESS MODES   STORAGECLASS
persistentvolumeclaim/data-stateful-app-0   Bound    pvc-6b3f882a-0fee-42da-b07f-df8aa7ece59e   100Mi      RWO            standard
persistentvolumeclaim/data-stateful-app-1   Bound    pvc-578a79dc-cd86-4b4f-868e-067fb126b438   100Mi      RWO            standard

NAME                  TYPE        CLUSTER-IP   PORT(S)
service/db-headless   ClusterIP   None         80/TCP

$ kubectl exec -n lab-d4-storage stateful-app-0 -- nslookup stateful-app-0.db-headless.lab-d4-storage.svc.cluster.local
Server:   10.96.0.10
Address:  10.96.0.10:53
Name:     stateful-app-0.db-headless.lab-d4-storage.svc.cluster.local
Address:  10.244.1.10

$ kubectl exec -n lab-d4-storage stateful-app-0 -- nslookup stateful-app-1.db-headless.lab-d4-storage.svc.cluster.local
Name:     stateful-app-1.db-headless.lab-d4-storage.svc.cluster.local
Address:  10.244.2.13
```

`stateful-app-0`은 `k8s-lab-worker2`에, `stateful-app-1`은 `k8s-lab-worker`에 분산되면서도 각자 `<템플릿명>-<Pod명>` 규칙의 고유 PVC(`data-stateful-app-0`, `data-stateful-app-1`)를 할당받았습니다. 또한 Headless Service 덕분에 `<pod>.<service>.<namespace>.svc.cluster.local` 형식의 고정 DNS로 각 피어를 직접 찾을 수 있습니다.

이제 `stateful-app-0`의 `/data/record.txt`에 데이터를 기록한 뒤 Pod를 삭제해 재생성 시 데이터가 유지되는지 검증했습니다.

```text
# 데이터 기록 후 Pod 삭제 및 재생성 확인
BEFORE DELETE:  name=stateful-app-0 uid=df40579f-c820-4e9c-99d5-fd59b919d53d ip=10.244.1.10 node=k8s-lab-worker2

$ kubectl delete pod stateful-app-0 -n lab-d4-storage
pod "stateful-app-0" deleted from lab-d4-storage namespace

AFTER RECREATE: name=stateful-app-0 uid=4240e2ff-ce83-4460-bb60-08d24993f816 ip=10.244.1.14 node=k8s-lab-worker2

$ kubectl exec -n lab-d4-storage stateful-app-0 -- cat /data/record.txt
stateful-record-from-pod-0
```

새로 뜬 `stateful-app-0`은 UID(`df40579f...` → `4240e2ff...`)와 Pod IP(`10.244.1.10` → `10.244.1.14`)가 모두 바뀌었지만, 동일한 서수 이름과 기존 `data-stateful-app-0` PVC를 그대로 다시 마운트했습니다. 로컬 PV의 `nodeAffinity`에 따라 기존 노드(`k8s-lab-worker2`)로 복귀했고 `/data/record.txt` 내용도 유실 없이 보존되었습니다.

## AccessModes 비교와 워크로드별 상태 저장 선택 기준

스토리지 설계에서 먼저 결정해야 할 축은 볼륨의 `accessModes`입니다. 각 모드는 동시 마운트 범위와 지원하는 백엔드가 명확히 다릅니다.

| AccessMode | 약어 | 동시 마운트 범위 | 대표 백엔드 | 적합한 용도 및 주의점 |
| :--- | :---: | :--- | :--- | :--- |
| `ReadWriteOnce` | `RWO` | **단일 노드**에서 읽기/쓰기 (같은 노드 내 다중 Pod 공유 가능) | AWS EBS, GCP PD, `local-path` | 단일 복제본 워크로드, `StatefulSet` Pod별 전용 디스크 |
| `ReadWriteOncePod` | `RWOP` | 클러스터 전체에서 **단일 Pod**만 읽기/쓰기 | 지원 CSI 드라이버 (Kubernetes 1.29 GA) | 같은 노드 내 다중 Pod의 동시 쓰기 손상까지 원천 차단 |
| `ReadWriteMany` | `RWX` | **다중 노드**에서 동시 읽기/쓰기 | NFS, AWS EFS, CephFS, Azure Files | 여러 웹 Pod가 공유하는 업로드 파일·정적 산출물 (DB 데이터 디렉터리에는 부적합) |
| `ReadOnlyMany` | `ROX` | **다중 노드**에서 동시 읽기 전용 | NFS, 스냅샷 기반 읽기 볼륨 | 읽기 전용 ML 모델 가중치, 공유 설정/사전 파일 |

워크로드 계층에서는 `Deployment`, `StatefulSet`, 외부 관리형 DB 중 무엇을 고를지가 운영 복잡도를 좌우합니다.

| 비교 항목 | Deployment + PVC | StatefulSet + `volumeClaimTemplates` | 외부 관리형 DB (RDS, Cloud SQL 등) |
| :--- | :--- | :--- | :--- |
| **Pod 식별자·DNS** | 무작위 해시 이름, 고정 DNS 없음 | 순서형 이름(`-0`, `-1`), Headless 고정 DNS | 클러스터 외부 고정 엔드포인트 |
| **스토리지 연결** | 모든 복제본이 단일 PVC 공유 | Pod마다 독립 PVC 1:1 바인딩 | 클라우드 벤더가 볼륨·스냅샷 전담 |
| **수평 확장 시 RWO** | 멀티 노드에서 스케줄링/Attach 충돌 | 복제본마다 새 PVC 자동 생성 | 읽기 복제본·샤딩을 관리형 기능으로 확장 |
| **백업·장애 조치** | 직접 구성 필요 | Operator(CloudNativePG 등) 또는 직접 운영 | 자동 백업, PITR, Multi-AZ 페일오버 제공 |
| **권장 적용 대상** | 단일 복제본 도구, RWX 공유 파일 앱 | 자체 복제 프로토콜이 있는 Kafka, Redis Cluster, Zookeeper, Operator 기반 DB | 대부분의 프로덕션 OLTP 관계형 DB |

**언제 StatefulSet을 쓰지 말아야 하는가**도 분명히 정해 두어야 합니다. 팀에 데이터베이스 백업, 시점 복구(PITR), 마이너·메이저 업그레이드, 스플릿 브레인 복구를 직접 감당할 운영 여력이 없다면 핵심 관계형 DB(PostgreSQL, MySQL)를 `StatefulSet`으로 직접 올리지 않는 편이 안전합니다. `StatefulSet`은 Pod마다 디스크와 이름을 붙여 줄 뿐, 데이터베이스 복제 구성이나 프라이머리 승격(failover)을 자동으로 처리하지 않기 때문입니다. 또한 여러 웹 서버가 첨부 파일이나 이미지를 공유해야 하는 경우에도 RWX NFS를 붙이기 전에 S3·GCS 같은 오브젝트 스토리지로 상태를 분리하는 편이 스케일링과 장애 격리 면에서 유리합니다.

## 운영 함정과 정리

실제 클러스터에 스토리지를 적용할 때 자주 부딪히는 세 가지 운영 함정이 있습니다.

> **주의 1 — `reclaimPolicy: Delete`와 `StatefulSet` PVC 잔존 정책**: 기본 `StorageClass`의 `reclaimPolicy`가 `Delete`이면 PVC를 삭제하는 순간 하위 PV와 실제 디스크 데이터도 함께 삭제됩니다. 반대로 `StatefulSet`은 데이터 보호를 위해 `replicas`를 줄이거나 `StatefulSet`을 삭제해도 자동 생성된 PVC를 지우지 않습니다. 프로덕션 DB용 `StorageClass`는 `Retain`으로 두고, 임시 캐시성 `StatefulSet`은 필요에 따라 `persistentVolumeClaimRetentionPolicy`를 명시해 고아 볼륨 누수를 막아야 합니다.
{: .prompt-warning }

> **주의 2 — `Deployment`의 `RollingUpdate`와 RWO 교착**: 단일 복제본(`replicas: 1`) `Deployment`에 `ReadWriteOnce` PVC를 붙였더라도 기본 업데이트 전략인 `RollingUpdate`(`maxSurge: 25%`)가 동작하면 새 Pod를 먼저 띄우려다 기존 Pod가 점유한 RWO 볼륨과 충돌해 배포가 멈출 수 있습니다. 단일 복제본 `Deployment`에 RWO 볼륨을 써야 한다면 짧은 중단을 감수하고 `strategy.type: Recreate`로 설정해야 합니다.
{: .prompt-warning }

마지막으로 `kind`의 `local-path`나 베어메탈 로컬 NVMe처럼 노드에 묶인 로컬 PV는 해당 노드가 영구 장애를 겪으면 데이터도 함께 사라집니다. 로컬 디스크 성능을 쓰려면 애플리케이션 계층에서 다중 노드 복제(Kafka, Raft 등)가 보장되는지 반드시 확인해야 합니다.

실무 적용 전 점검할 체크리스트입니다.

- `StorageClass`의 `volumeBindingMode`가 토폴로지 불일치를 막는 `WaitForFirstConsumer`인지 확인했습니다.
- 프로덕션 영구 데이터용 `StorageClass`의 `reclaimPolicy`가 `Retain`인지, 백업·스냅샷 경로가 별도로 있는지 점검했습니다.
- `ReadWriteOnce` PVC를 `Deployment`에 연결할 때 다중 복제본이나 `RollingUpdate` 충돌이 없는지(`Recreate` 또는 `StatefulSet` 전환 필요 여부) 확인했습니다.
- 상태 저장이 필요한 워크로드를 클러스터 내부 `StatefulSet`으로 운영할지, 외부 관리형 DB나 오브젝트 스토리지로 분리할지 팀의 복구 역량 기준으로 결정했습니다.

## 참고 자료

{% linkpreview "https://kubernetes.io/docs/concepts/storage/persistent-volumes/" %}

{% linkpreview "https://kubernetes.io/docs/concepts/storage/storage-classes/" %}

{% linkpreview "https://kubernetes.io/docs/concepts/workloads/controllers/statefulset/" %}
