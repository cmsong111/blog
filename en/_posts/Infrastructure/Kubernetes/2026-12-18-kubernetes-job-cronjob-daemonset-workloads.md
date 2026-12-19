---
title: "Running batch workloads with Jobs, CronJobs, and DaemonSets"
description: "Verify Kubernetes Job backoffLimit, parallelism, CronJob concurrencyPolicy, and per-node DaemonSet placement on a 3-node kind cluster."
date: 2026-12-18 09:00:00 +0900
tags: [kubernetes, batch, automation, architecture]
alt_url: /posts/kubernetes-job-cronjob-daemonset-workloads/
mermaid: true
---

> Running a database migration or nightly settlement script inside a `Deployment` causes the ReplicaSet to restart the container forever once it exits cleanly. Conversely, scaling a `Deployment` to match your node count never guarantees exactly one log shipper per host. Testing **Jobs**, **CronJobs**, and **DaemonSets** on a 3-node `kind` cluster shows how each controller manages completion, retries, and node-level scheduling.

> All commands and outputs below were verified on `kind v0.33.0`, `Kubernetes v1.37.0` (`containerd://2.3.4`), and `busybox:1.37` across a 3-node cluster (1 control plane + 2 workers).
{: .prompt-info }

## Two workloads where Deployments fall short

In [Verifying Kubernetes Pods, ReplicaSets, and Deployments on a local kind cluster](/en/posts/kubernetes-kind-pod-replicaset-deployment-basics/), `Deployment` excelled at keeping a fixed number of stateless web servers running indefinitely. Two everyday production workloads break that long-running assumption:

1. **Run-to-completion batch tasks**: Schema migrations, nightly billing rollups, and bulk notifications need to succeed a fixed number of times and terminate with exit code `0`. If you package one inside a `Deployment`, a clean exit triggers endless kubelet restarts and `CrashLoopBackOff`.
2. **Per-node infrastructure agents**: Log collectors (Fluent Bit), host metric exporters (`node_exporter`), and CNI plugins must run exactly one copy on every eligible worker node—scaling automatically as nodes join or leave the cluster.

Kubernetes splits these responsibilities into **Job / CronJob** (`batch/v1`) and **DaemonSet** (`apps/v1`).

```mermaid
flowchart TD
    CJ["CronJob (*/1 * * * *)<br/>concurrencyPolicy: Forbid"] -->|"Creates per schedule"| J["Job (batch/v1)<br/>completions: 3 · parallelism: 2"]
    J --> JP1["Pod 1 (Completed)"]
    J --> JP2["Pod 2 (Completed)"]
    J --> JP3["Pod 3 (Completed)"]
    DS["DaemonSet (apps/v1)<br/>Injects NodeAffinity → kube-scheduler binds"] --> N1["Worker 1 (node-agent)"]
    DS --> N2["Worker 2 (node-agent)"]
    DS -.->|"Skipped by control-plane taint"| CP["Control Plane"]
```

## Verifying Job completions, parallelism, backoffLimit, and TTL

A `Job` tracks Pod execution until `completions` Pods finish with exit code `0`. Because Jobs are finite, `restartPolicy: Always` is rejected at admission time—you must pick either `Never` or `OnFailure`:

- `restartPolicy: Never`: Creates a fresh Pod for each retry. Failed Pods remain visible with their logs intact, making postmortem debugging much easier.
- `restartPolicy: OnFailure`: Restarts the failing container in place inside the same Pod, keeping the Pod count down at the expense of harder multi-attempt log inspection.
- `ttlSecondsAfterFinished`: Instructs the TTL-after-finished controller to garbage-collect completed Jobs and their Pods automatically so historical batch runs never bloat etcd.

I started by deploying two Jobs into `lab-kn3`: a parallel succeeding Job (`completions: 3`, `parallelism: 2`) and a deliberately failing Job (`backoffLimit: 2`).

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

`batch-success` ran at most two Pods concurrently and finished all three completions across both worker nodes in 12 seconds:

```text
NAME                      STATUS     COMPLETIONS   DURATION   AGE
job.batch/batch-success   Complete   3/3           12s        27s

NAME                      READY   STATUS      RESTARTS   NODE
pod/batch-success-6ltrw   0/1     Completed   0          k8s-wave5-worker
pod/batch-success-c6fql   0/1     Completed   0          k8s-wave5-worker2
pod/batch-success-hfj5v   0/1     Completed   0          k8s-wave5-worker2
```

Because `batch-fail` backs off exponentially (roughly 10s, then 20s) between attempts, I waited until it reached terminal failure and inspected both the Pods and the Job events:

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

One detail that trips engineers up during incidents: **`backoffLimit: 2` creates 3 Pods total—one initial attempt plus two retries.** Looking at the timestamps, the controller launched `h6mc5` at 115s, retried with `cn22q` ~13s later, tried a final time with `bh9gk` ~21s after that, and immediately marked the Job `Failed` with `Warning BackoffLimitExceeded`.

For larger parallel batches where each worker needs a deterministic shard rather than pulling from an external queue, switch `completionMode` from the default `NonIndexed` to **`Indexed`**. Kubernetes then injects a unique `JOB_COMPLETION_INDEX` environment variable (`0` through `completions - 1`) into every Pod so each worker processes its own slice cleanly. Similarly, when a specific exit code signals a non-recoverable configuration or schema error, configuring `podFailurePolicy` lets the Job fail immediately instead of wasting minutes burning through exponential backoff retries.

## Controlling CronJob overlaps with concurrencyPolicy

`CronJob` is a higher-level controller that stamps out a new `Job` on a standard cron schedule. The most frequent production failure mode is overlap: a slow batch from the previous tick is still holding database locks when the next scheduled run fires.

To verify scheduled execution live, I applied a per-minute `cleanup-report` CronJob:

```yaml
# cronjob.yaml
apiVersion: batch/v1
kind: CronJob
metadata:
  name: cleanup-report
  namespace: lab-kn3
spec:
  schedule: "*/1 * * * *"
  # In production, set timeZone explicitly (for example, "Asia/Seoul" or "UTC")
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

After waiting roughly two minutes, `kubectl -n lab-kn3 get cj,job` confirmed two scheduled Jobs completing cleanly on cadence:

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

Three CronJob knobs matter most in production:

| `concurrencyPolicy` | Behavior | Best fit |
| :--- | :--- | :--- |
| `Allow` (default) | Starts a new Job even while the prior Job is active | Independent, idempotent notifications or polling |
| `Forbid` | Skips the next schedule tick until the active Job finishes | Billing, financial settlement, lock-sensitive DB rollups |
| `Replace` | Cancels the running Job and replaces it with a fresh one | Cache warmers or snapshot refreshes where only the latest run matters |

- **`startingDeadlineSeconds: 120`**: Defines a grace window for late starts. If the controller was briefly unavailable or the cluster was under pressure, the CronJob can still start a missed run within 120 seconds of its scheduled timestamp; beyond that window, the run counts as missed. If a CronJob accumulates more than 100 missed schedules in a row, the controller stops scheduling it to prevent a catch-up storm.
- **`timeZone`**: If omitted, `kube-controller-manager` interprets the schedule in its own local clock (almost always UTC). Always declare `timeZone` explicitly (e.g., `"Asia/Seoul"` or `"UTC"`) so daylight-saving changes or cluster migrations never shift nightly batches unexpectedly.

## Verifying DaemonSet placement across worker nodes

A `DaemonSet` guarantees one copy of a Pod on every matching node, automatically adding a Pod when a node joins the cluster and garbage-collecting it when a node is removed. Since Kubernetes v1.17 (`ScheduleDaemonSetPods` GA), the DaemonSet controller does **not** bypass the scheduler: it creates each per-node Pod with a `NodeAffinity` rule targeting that specific node and hands binding off to the default `kube-scheduler`. As a result, DaemonSet Pods honor standard Pod Priority, Preemption, and Taints/Tolerations consistently.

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

Applying `daemonset.yaml` on the 3-node cluster (1 control plane + 2 workers):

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

Even though three nodes exist, `DESIRED` evaluated to `2`—one Pod on `worker` and one on `worker2`—because the control-plane node carries the default `node-role.kubernetes.io/control-plane:NoSchedule` taint. Only system agents that explicitly need control-plane visibility (such as `node_exporter` or CNI daemons) should declare a matching toleration.

For `DaemonSet` rollouts, also check `spec.updateStrategy`: the default `RollingUpdate` (`maxUnavailable: 1`) replaces one node at a time to protect cluster-wide logging or networking continuity. Raising `maxUnavailable` speeds up agent upgrades on large fleets, while switching to `OnDelete` gives operators manual node-by-node control during sensitive CNI or storage driver upgrades.

## Workload comparison and production checklist

| Workload | Lifecycle | Placement model | Typical use case |
| :--- | :--- | :--- | :--- |
| **Deployment** | Long-running stateless | Maintains fixed or HPA-driven `replicas` | REST APIs, web frontends |
| **Job** | One-shot completion | `completions` / `parallelism` | DB migrations, bulk processing |
| **CronJob** | Scheduled completion | Spawns a `Job` on each cron tick | Billing, backups, periodic reports |
| **DaemonSet** | Long-running per node | 1 Pod per eligible node | Log collectors, `node_exporter`, CNI |

Know when to reach for something else instead of stretching CronJob or DaemonSet:

- **Multi-step DAG pipelines with dependencies**: When step B and C must fan out only after step A succeeds—and resume from the failed step without re-running everything—chaining plain CronJobs quickly becomes fragile. Use a workflow engine such as Argo Workflows or Apache Airflow instead.
- **Horizontally scaled application servers**: Running a stateless HTTP API as a `DaemonSet` couples replica count strictly to node count and prevents HPA autoscaling. Stick to `Deployment` plus Topology Spread Constraints when you want balanced replicas across hosts.

Before shipping batch or node workloads to production, verify four safeguards:

- **Always set `ttlSecondsAfterFinished` and `activeDeadlineSeconds` on Jobs**: `activeDeadlineSeconds` kills hung batches that would otherwise hold database locks forever, while TTL prevents completed Job objects from accumulating in etcd.
- **Use Native Sidecars for Jobs that need helper containers**: A standard sidecar container stays alive after the main batch container exits `0`, trapping the Job in `Running` indefinitely. Define helpers under `initContainers` with `restartPolicy: Always` as shown in [Kubernetes ConfigMap and Secret updates with GA Native Sidecars](/en/posts/kubernetes-configmap-secret-native-sidecar-containers/).
- **Design CronJob payloads to be idempotent**: Kubernetes CronJob provides at-least-once semantics; under rare controller failovers, a single tick may create two Jobs, so use idempotency keys or database upserts.
- **Enforce strict memory limits on DaemonSets**: Because a DaemonSet runs on every node simultaneously, a single memory leak degrades the entire cluster at once.

## References

{% linkpreview "https://kubernetes.io/docs/concepts/workloads/controllers/job/" %}

{% linkpreview "https://kubernetes.io/docs/concepts/workloads/controllers/cron-jobs/" %}

{% linkpreview "https://kubernetes.io/docs/concepts/workloads/controllers/daemonset/" %}
