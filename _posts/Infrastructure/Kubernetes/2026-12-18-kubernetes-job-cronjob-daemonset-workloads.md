---
title: "Kubernetes Job·CronJob 배치 제어와 DaemonSet 노드 에이전트 배포"
description: "상주 Deployment와 달리 완료를 목표로 하는 Job·CronJob의 backoffLimit·parallelism·concurrencyPolicy와 노드당 1개 배치되는 DaemonSet 동작을 kind 3노드 클러스터에서 실측합니다."
date: 2026-12-18 09:00:00 +0900
tags: [kubernetes, batch, automation, architecture]
alt_url: /en/posts/kubernetes-job-cronjob-daemonset-workloads/
mermaid: true
---

> 데이터베이스 마이그레이션이나 야간 정산 배치를 일반 `Deployment`로 띄우면 작업이 끝난 뒤에도 ReplicaSet이 Pod를 계속 재시작합니다. 반대로 노드마다 로그 수집기를 1개씩 띄우려 `Deployment` 복제본 수만 늘리면 특정 노드에 몰려 배치될 수 있습니다. 완료형 배치 워크로드(**Job·CronJob**)와 노드 단위 에이전트(**DaemonSet**)의 동작 차이를 `kind` 3노드 클러스터에서 직접 확인했습니다.

> 본 글의 명령과 출력은 `kind v0.33.0`, `Kubernetes v1.37.0` (`containerd://2.3.4`), `busybox:1.37` 3노드 클러스터(컨트롤 플레인 1 + 워커 2)에서 확인했습니다.
{: .prompt-info }

## Deployment가 적합하지 않은 두 가지 워크로드

[kind 로컬 클러스터로 확인하는 Kubernetes Pod·ReplicaSet·Deployment 동작](/posts/kubernetes-kind-pod-replicaset-deployment-basics/)에서 살펴본 `Deployment`는 "지정한 개수의 무상태(Stateless) Pod를 끊임없이 유지"하는 상주 웹 서버에 최적화되어 있습니다. 하지만 운영 클러스터에는 `Deployment`의 유지 루프가 오히려 방해가 되는 두 가지 워크로드가 존재합니다.

1. **유한 실행(Run-to-Completion) 배치 작업**: 스키마 마이그레이션, 일일 집계, 대량 알림 발송처럼 목표 횟수만큼 실행하고 종료 코드 `0`으로 끝나야 하는 작업입니다. 이를 `Deployment`로 돌리면 프로세스가 정상 종료되자마자 kubelet이 재시작을 반복하며 `CrashLoopBackOff`에 빠집니다.
2. **노드당 정확히 1개가 필요한 인프라 에이전트**: 로그 수집기(Fluent Bit), 노드 메트릭 익스포터(`node_exporter`), CNI 플러그인처럼 새 워커 노드가 클러스터에 합류할 때마다 자동으로 1개씩 떠야 하는 데몬입니다.

Kubernetes는 이 두 역할을 각각 **Job / CronJob**(`batch/v1`)과 **DaemonSet**(`apps/v1`) 컨트롤러로 분리합니다.

```mermaid
flowchart TD
    CJ["CronJob (*/1 * * * *)<br/>concurrencyPolicy: Forbid"] -->|"스케줄마다 생성"| J["Job (batch/v1)<br/>completions: 3 · parallelism: 2"]
    J --> JP1["Pod 1 (Completed)"]
    J --> JP2["Pod 2 (Completed)"]
    J --> JP3["Pod 3 (Completed)"]
    DS["DaemonSet (apps/v1)<br/>노드별 NodeAffinity 주입 → kube-scheduler 바인딩"] --> N1["Worker 1 (node-agent)"]
    DS --> N2["Worker 2 (node-agent)"]
    DS -.->|"control-plane taint로 기본 제외"| CP["Control Plane"]
```

## Job의 completions·parallelism·backoffLimit·TTL 실측

`Job`은 지정한 `completions` 횟수만큼 Pod가 종료 코드 `0`으로 끝날 때까지 실행을 관리합니다. 이때 `restartPolicy`는 `Always`를 쓸 수 없으며 반드시 `Never` 또는 `OnFailure` 중 하나를 선택해야 합니다.

- `restartPolicy: Never`: 실패 시 새 Pod를 생성하므로 실패한 Pod와 그 로그가 그대로 남아 사후 디버깅에 유리합니다.
- `restartPolicy: OnFailure`: 같은 Pod 안에서 컨테이너만 재시작하므로 Pod 오브젝트가 늘어나지 않지만 이전 시도의 상태 추적이 상대적으로 불리합니다.
- `ttlSecondsAfterFinished`: 완료된 Job과 하위 Pod가 API 서버·etcd에 무한정 쌓이지 않도록 지정 시간(초) 뒤 자동 정리합니다.

먼저 성공하는 병렬 Job(`completions: 3`, `parallelism: 2`)과 실패하는 Job(`backoffLimit: 2`) 두 개를 `lab-kn3` 네임스페이스에 배포해 완료·재시도·중단 동작을 확인했습니다.

```yaml
# jobs.yaml
apiVersion: batch/v1
kind: Job
metadata:
  name: batch-success
  namespace: lab-kn3
spec:
  completions: 3
  parallelism: 2
  backoffLimit: 2
  ttlSecondsAfterFinished: 60
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: worker
          image: busybox:1.37
          command: ["sh", "-c", "echo done-$(hostname); sleep 1"]
---
apiVersion: batch/v1
kind: Job
metadata:
  name: batch-fail
  namespace: lab-kn3
spec:
  backoffLimit: 2
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: fail
          image: busybox:1.37
          command: ["sh", "-c", "echo 'simulated error'; exit 1"]
```

```bash
kubectl create ns lab-kn3
kubectl apply -f jobs.yaml
kubectl -n lab-kn3 wait --for=condition=complete job/batch-success --timeout=60s
kubectl -n lab-kn3 get job,pod -o wide
```

`batch-success`는 최대 2개씩 병렬 실행되어 12초 만에 3개 Pod가 모두 `Completed`로 마감되었습니다.

```text
NAME                      STATUS     COMPLETIONS   DURATION   AGE
job.batch/batch-success   Complete   3/3           12s        27s

NAME                      READY   STATUS      RESTARTS   NODE
pod/batch-success-6ltrw   0/1     Completed   0          k8s-wave5-worker
pod/batch-success-c6fql   0/1     Completed   0          k8s-wave5-worker2
pod/batch-success-hfj5v   0/1     Completed   0          k8s-wave5-worker2
```

한편 `batch-fail`은 지수 백오프(약 10초 → 20초) 간격으로 재시도를 수행하므로 최종 실패 확정까지 약 40초 이상 기다려 `kubectl get job,pod`와 `kubectl describe job batch-fail`을 확인했습니다.

```bash
kubectl -n lab-kn3 get job batch-fail
kubectl -n lab-kn3 get pod -l job-name=batch-fail -o wide
kubectl -n lab-kn3 describe job batch-fail | tail -n 8
```

```text
NAME                   STATUS   COMPLETIONS   DURATION   AGE
job.batch/batch-fail   Failed   0/1           115s       115s

NAME                   READY   STATUS   RESTARTS   AGE    NODE
pod/batch-fail-bh9gk   0/1     Error    0          81s    k8s-wave5-reverify-worker2
pod/batch-fail-cn22q   0/1     Error    0          102s   k8s-wave5-reverify-worker2
pod/batch-fail-h6mc5   0/1     Error    0          115s   k8s-wave5-reverify-worker2

Events:
  Type     Reason                Age   From            Message
  ----     ------                ----  ----            -------
  Normal   SuccessfulCreate      115s  job-controller  Created pod: batch-fail-h6mc5
  Normal   SuccessfulCreate      102s  job-controller  Created pod: batch-fail-cn22q
  Normal   SuccessfulCreate      81s   job-controller  Created pod: batch-fail-bh9gk
  Warning  BackoffLimitExceeded  78s   job-controller  Job has reached the specified backoff limit
```

여기서 눈여겨볼 점은 **`backoffLimit: 2`가 "초기 실행 1회 + 재시도 2회 = 총 3개의 Pod"를 생성한 뒤 종료**된다는 사실입니다. 이벤트 타임라인을 보면 115초 전 첫 Pod(`h6mc5`) 실패 후 약 13초 뒤 두 번째 Pod(`cn22q`), 다시 약 21초 뒤 세 번째 Pod(`bh9gk`)를 실행했고, 세 번째 실패 직후 `Warning BackoffLimitExceeded` 이벤트를 기록하며 `STATUS: Failed`로 확정되었습니다.

## CronJob 동시성 제어(concurrencyPolicy)와 실측

`CronJob`은 리눅스 `crontab` 표현식에 맞춰 주기적으로 `Job` 오브젝트를 생성하는 상위 컨트롤러입니다. 실무에서 가장 사고가 많이 나는 지점은 **이전 배치가 아직 끝나지 않았는데 다음 주기가 돌아오는 상황**입니다. 매분 실행되는 `cleanup-report` CronJob을 배포해 실제 스케줄 실행을 확인했습니다.

```yaml
# cronjob.yaml
apiVersion: batch/v1
kind: CronJob
metadata:
  name: cleanup-report
  namespace: lab-kn3
spec:
  schedule: "*/1 * * * *"
  # 운영 배치에서는 timeZone: "Asia/Seoul" 명시를 권장합니다.
  concurrencyPolicy: Forbid
  startingDeadlineSeconds: 120
  successfulJobsHistoryLimit: 3
  failedJobsHistoryLimit: 1
  jobTemplate:
    spec:
      backoffLimit: 1
      template:
        spec:
          restartPolicy: OnFailure
          containers:
            - name: report
              image: busybox:1.37
              command: ["sh", "-c", "echo \"report generated at $(date -u +%FT%TZ)\""]
```

약 2분간 기다린 뒤 `kubectl -n lab-kn3 get cj,job`을 조회하면 매분 새로운 `Job`이 자동 생성되어 `Complete 1/1`로 마감되는 것을 확인할 수 있습니다.

```bash
kubectl apply -f cronjob.yaml
kubectl -n lab-kn3 get cj,job
```

```text
NAME                           SCHEDULE      TIMEZONE   SUSPEND   ACTIVE   LAST SCHEDULE   AGE
cronjob.batch/cleanup-report   */1 * * * *   <none>     False     0        14s             115s

NAME                                STATUS     COMPLETIONS   DURATION   AGE
job.batch/cleanup-report-29961135   Complete   1/1           3s         74s
job.batch/cleanup-report-29961136   Complete   1/1           6s         14s
```

`CronJob`의 핵심 제어 필드는 다음과 같습니다.

| `concurrencyPolicy` | 동작 방식 | 적합한 배치 유형 |
| :--- | :--- | :--- |
| `Allow` (기본값) | 이전 Job이 실행 중이어도 새 Job을 동시에 생성 | 서로 독립적인 멱등 알림·수집 작업 |
| `Forbid` | 이전 Job이 끝나지 않았으면 새 주기를 건너뜀 | 정산, DB 집계, 중복 실행 금지 배치 |
| `Replace` | 실행 중인 이전 Job을 취소하고 새 Job으로 교체 | 최신 스냅샷만 유효한 캐시 워밍·동기화 |

- **`startingDeadlineSeconds: 120`**: 컨트롤러 일시 장애나 노드 부족 등으로 예정 시각에 Job을 띄우지 못했을 때, 예정 시각으로부터 **최대 120초 이내라면 뒤늦게라도 실행**하고 그보다 더 늦어지면 해당 주기를 누락(Missed) 처리합니다. 참고로 누락 횟수가 연속 100회를 넘기면 `CronJob` 컨트롤러가 폭주를 막기 위해 스케줄 생성을 멈추고 이벤트를 남깁니다.
- **`timeZone`**: 생략하면 컨트롤 플레인의 `kube-controller-manager` 시간대(대부분 UTC)가 적용되므로, 한국 시각 새벽 3시 배치를 돌릴 때는 `timeZone: "Asia/Seoul"`을 명시하는 편이 안전합니다.

## DaemonSet 노드별 자동 배치와 컨트롤 플레인 제외 실측

`DaemonSet`은 조건에 맞는 모든 노드에 Pod를 정확히 1개씩 유지하는 컨트롤러입니다. Kubernetes v1.17(`ScheduleDaemonSetPods` GA) 이후부터 `DaemonSet` 컨트롤러는 스케줄러를 우회하지 않고, 각 대상 노드의 호스트명을 가리키는 **`NodeAffinity` 규칙을 Pod에 주입해 생성한 뒤 기본 `kube-scheduler`가 바인딩**하도록 동작합니다. 덕분에 `DaemonSet` Pod도 일반 Pod와 동일하게 Priority, Preemption(선점), Taints/Tolerations 규칙을 일관되게 따릅니다.

```yaml
# daemonset.yaml
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: node-agent
  namespace: lab-kn3
spec:
  selector:
    matchLabels:
      app: node-agent
  template:
    metadata:
      labels:
        app: node-agent
    spec:
      containers:
        - name: agent
          image: busybox:1.37
          command: ["sh", "-c", "echo agent-on-$HOSTNAME; sleep 3600"]
```

3노드 클러스터(컨트롤 플레인 1 + 워커 2)에 배포한 결과입니다.

```bash
kubectl apply -f daemonset.yaml
kubectl -n lab-kn3 get ds,pod -l app=node-agent -o wide
```

```text
NAME                        DESIRED   CURRENT   READY   UP-TO-DATE   AVAILABLE
daemonset.apps/node-agent   2         2         2       2            2

NAME                 READY   STATUS    NODE
pod/node-agent-jdhxw 1/1     Running   k8s-wave5-worker2
pod/node-agent-mdjkd 1/1     Running   k8s-wave5-worker
```

노드는 총 3대지만 `DESIRED`는 `2`로 계산되어 `worker`와 `worker2`에만 1개씩 배치되었습니다. 컨트롤 플레인 노드에는 기본으로 `node-role.kubernetes.io/control-plane:NoSchedule` taint가 걸려 있기 때문입니다. `node_exporter`처럼 컨트롤 플레인까지 포함해야 하는 `DaemonSet`이라면 `spec.template.spec.tolerations`에 해당 taint 허용을 명시해야 합니다.

## 워크로드 4종 선택 기준과 운영 체크리스트

| 워크로드 | 수명 모델 | 배치 단위 | 대표 용도 |
| :--- | :--- | :--- | :--- |
| **Deployment** | 상주 무상태 | `replicas` 개수 유지 | REST API, 웹 프론트엔드 |
| **Job** | 1회 완료형 | `completions` / `parallelism` | DB 마이그레이션, 일괄 처리 |
| **CronJob** | 주기적 완료형 | 스케줄별 `Job` 생성 | 정산, 백업, 정기 리포트 |
| **DaemonSet** | 노드 종속 상주형 | 대상 노드당 1개 | 로그 수집기, `node_exporter`, CNI |

반대로 아래 상황에서는 `CronJob`이나 `DaemonSet` 대신 다른 아키텍처를 선택하는 편이 낫습니다.

- **단계 간 의존성(DAG)이 복잡한 데이터 파이프라인**: A 배치 성공 후 B·C를 병렬 실행하고 실패한 스텝만 재개해야 하는 작업은 순수 `CronJob` 여러 개로 엮기보다 Argo Workflows나 Airflow 같은 워크플로 엔진을 써야 합니다.
- **수평 확장이 필요한 일반 애플리케이션**: 요청 트래픽에 따라 Pod 수를 탄력적으로 늘려야 하는 API 서버를 `DaemonSet`으로 띄우면 노드 수와 복제본 수가 강하게 결합되어 HPA 오토스케일링이 불가능해집니다.

운영 적용 전 아래 네 가지를 점검합니다.

- **Job의 `ttlSecondsAfterFinished`와 `activeDeadlineSeconds` 필수 설정**: 무한 실행에 빠진 배치를 강제 종료(`activeDeadlineSeconds`)하고, 완료된 Pod가 클러스터에 쌓이지 않도록 TTL을 지정합니다.
- **Job + 사이드카 컨테이너 종료 꼬임 방지**: 배치 Job에 로그·프록시 사이드카를 붙일 때는 일반 컨테이너가 아니라 [Kubernetes ConfigMap·Secret 갱신 원리와 Native Sidecar](/posts/kubernetes-configmap-secret-native-sidecar-containers/)의 Native Sidecar(`initContainers` + `restartPolicy: Always`)를 써야 메인 컨테이너 종료 후 Job이 `Running`에 영원히 묶이지 않습니다.
- **CronJob 멱등성 보장**: Kubernetes CronJob은 공식적으로 "at least once" 실행을 지향하므로 장애 복구 중 드물게 두 번 실행되어도 데이터가 깨지지 않게 배치 로직을 멱등하게 작성합니다.
- **DaemonSet 리소스 상한 지정**: 모든 노드에 1개씩 뜨므로 `node-agent` 하나의 메모리 누수가 클러스터 전체 노드를 동시에 압박할 수 있습니다.

## 참고 자료

{% linkpreview "https://kubernetes.io/docs/concepts/workloads/controllers/job/" %}

{% linkpreview "https://kubernetes.io/docs/concepts/workloads/controllers/cron-jobs/" %}

{% linkpreview "https://kubernetes.io/docs/concepts/workloads/controllers/daemonset/" %}
