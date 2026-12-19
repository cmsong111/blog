---
title: "Configuring Kubernetes HPA autoscaling and PodDisruptionBudgets"
description: "Install Metrics Server on kind, verify CPU-driven HPA scale-out from 2 to 5 replicas, and observe PodDisruptionBudget blocking kubectl drain."
date: 2026-12-17 15:00:00 +0900
tags: [kubernetes, performance, architecture, monitoring]
alt_url: /posts/kubernetes-hpa-autoscaling-and-pdb-availability/
mermaid: true
---

> **HorizontalPodAutoscaler (HPA)** expands capacity when traffic spikes, while **PodDisruptionBudget (PDB)** protects minimum service availability during planned node drains and cluster upgrades. Installing `metrics-server` on a 3-node `kind` cluster lets you verify both CPU-driven scale-out and PDB eviction guards firsthand.

> All commands and outputs below were verified on `kind v0.33.0`, `Kubernetes v1.37.0` (`containerd://2.3.4`), `Helm v4.3.2`, and `metrics-server/metrics-server` chart `3.14.0` (app `0.9.0`).
{: .prompt-info }

## Prerequisites behind HPA scaling math

Every 15 seconds by default (`--horizontal-pod-autoscaler-sync-period`), the HPA controller polls the `metrics.k8s.io` API, aggregates current CPU or memory usage across target pods, and compares the average against your configured target. Whenever an HPA stays stuck on `<unknown>/50%` and refuses to scale, one of two prerequisites is almost always missing:

1. **Metrics Server is not running**: Without `metrics-server`, neither `kubectl top` nor the HPA controller receives kubelet utilization metrics.
2. **Missing `resources.requests`**: HPA calculates utilization percentage against **`requests`**, not `limits`. If even a single container in the target Pod omits `requests.cpu`, the HPA cannot compute CPU utilization and skips scaling.

The controller computes the desired replica count using the formula `desiredReplicas = ceil(currentReplicas × (currentMetricValue / desiredMetricValue))`. To keep minor load fluctuations from triggering constant replica churn, Kubernetes applies a default **10% tolerance (`0.1`)**: if the ratio `currentMetricValue / desiredMetricValue` sits between `0.9` and `1.1`, the HPA intentionally leaves the replica count unchanged.

When you attach multiple metrics to a single `autoscaling/v2` HPA—for example, both CPU utilization and memory utilization, or CPU alongside an external requests-per-second metric—the controller evaluates each metric independently and **picks the highest resulting replica count**. That conservative design ensures a spike on either dimension triggers scale-out immediately, while scale-down only proceeds once every configured metric drops safely below its target.

Under the hood, `metrics-server` scrapes summary metrics from every node's kubelet (`/stats/summary`) at the interval configured by `--metric-resolution` (15 seconds in this lab) and serves them through the aggregated `metrics.k8s.io` API. Because the data lives purely in memory with a short sliding window, inspecting `kubectl describe hpa <name>` is the fastest way to see the exact `Conditions` (`AbleToScale`, `ScalingActive`, `ScalingLimited`) and recent scaling events whenever an HPA behaves unexpectedly.

```mermaid
flowchart TD
    MS["Metrics Server<br/>(polls kubelet every 15s)"] --> HPA["HPA Controller<br/>desired = ceil(current × currentUtil / targetUtil)<br/>(default 10% tolerance)"]
    HPA -->|"CPU 200% / 50% -> scale out"| Dep["Deployment (2 -> 5 replicas)"]
    Drain["kubectl drain (voluntary disruption)"] --> PDB{"PodDisruptionBudget<br/>ALLOWED DISRUPTIONS > 0?"}
    PDB -->|"0 (violation)"| Block["Reject eviction (protects quorum)"]
    PDB -->|"1 or more"| Evict["Evict safely to another node"]
```

## Installing Metrics Server on kind

Local `kind` nodes run kubelets with self-signed certificates, so you must pass `--kubelet-insecure-tls` when installing `metrics-server` from its official Helm chart (`3.14.0`):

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

Once `kubectl top nodes` reports millicores (`m`) and memory (`Mi`) for every node, the Metrics API is ready to feed HPA decisions.

## Verifying PDB drain protection and HPA scale-out

Next, I deployed three resources together in a single manifest: a CPU-spinning `Deployment` (`replicas: 2`, `requests.cpu: 50m`, `limits.cpu: 100m`), an `autoscaling/v2` `HPA` targeting `50%` average CPU utilization (`minReplicas: 2`, `maxReplicas: 5`), and a `PodDisruptionBudget` requiring `minAvailable: 2`.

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

Create the namespace, apply the manifest, wait for the rollout, and check which worker nodes host the two initial pods:

```bash
kubectl create ns lab-kn2
kubectl apply -f hpa-pdb.yaml
kubectl -n lab-kn2 rollout status deploy/cpu-app --timeout=60s
kubectl -n lab-kn2 get pod -o wide
```

### 1. Observing PDB block a node drain

With `replicas: 2` and `minAvailable: 2`, running `kubectl drain` against the worker node hosting one of the pods (`k8s-wave5-worker2` in this run—substitute whichever node `-o wide` prints in your cluster) immediately hits the PDB guard:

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

Because `ALLOWED DISRUPTIONS` equals `0`, the Kubernetes API server rejects the Eviction subresource request and retries every 5 seconds until the `--timeout=15s` expires rather than dropping the service below its minimum available floor. Always run `kubectl uncordon` afterward so the node accepts newly scheduled pods again.

### 2. Observing CPU-driven HPA scale-out

After uncordoning the node and letting `metrics-server` aggregate CPU samples—51 seconds after the initial deployment (`AGE 51s`)—checking `hpa` and `deploy` showed the HPA driving a full scale-out:

```bash
kubectl -n lab-kn2 get hpa,deploy
```

```text
NAME                                              REFERENCE            TARGETS         MINPODS   MAXPODS   REPLICAS   AGE
horizontalpodautoscaler.autoscaling/cpu-app-hpa   Deployment/cpu-app   cpu: 200%/50%   2         5         4          51s

NAME                      READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/cpu-app   5/5     5            5           51s
```

Each busy loop pinned its container to the `100m` CPU limit—`200%` of the `50m` CPU request—so the HPA pushed the Deployment straight to `maxReplicas: 5`. Notice the brief one-replica discrepancy between `HPA REPLICAS: 4` and `Deployment 5/5`: the HPA had just raised the target to 5 and the Deployment controller had already brought the fifth pod ready, while the HPA's `status.currentReplicas` field updates on the next sync tick.

Also keep in mind how HPA interacts with `PodDisruptionBudget` during real traffic spikes and cluster upgrades. When HPA expands a 2-replica Deployment to 5 replicas under heavy load, a static `minAvailable: 1` PDB suddenly allows up to 4 concurrent evictions—far too aggressive if a rolling node upgrade happens at peak traffic. In production, percentage-based budgets such as `minAvailable: 80%` or `maxUnavailable: 25%` scale proportionally with HPA replica counts so node drains stay fast without collapsing peak capacity.

## Preventing thrashing and avoiding PDB deadlocks

Default HPA scale-up reacts quickly, while scale-down waits through a 5-minute (`300s`) stabilization window to avoid tearing down pods right before the next burst of traffic. In production, make that policy explicit with `autoscaling/v2` `spec.behavior` rules (the scale-down window below follows the `autoscaling/v2` specification rather than being waited out for 5 minutes in the short local run):

```yaml
# HorizontalPodAutoscaler spec.behavior excerpt (fast scale-up, gradual scale-down)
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

This lets capacity double every 30 seconds during traffic spikes while shedding at most one pod per minute after five stable minutes of lower load.

> **Avoid PDB drain deadlocks**: Setting `minAvailable: 2` on a 2-replica Deployment leaves `ALLOWED DISRUPTIONS: 0` permanently. While great for demonstrating eviction rejection in a lab, that exact configuration stalls rolling node upgrades and Cluster Autoscaler scale-down indefinitely in production. Always leave at least one disruption slot (`minAvailable: 1` or `maxUnavailable: 1` on `replicas >= 2`, or a percentage such as `maxUnavailable: 25%`).
{: .prompt-warning }

Know **when CPU-based HPA or strict PDBs are the wrong tool**:

- **I/O-bound services waiting on databases or external APIs**: A thread pool can saturate and send p99 latency sky-high while CPU utilization hovers at 15–20%. CPU-only HPA will never trigger under those conditions; use KEDA or Prometheus Adapter to scale on request rate (RPS), in-flight connections, or message queue depth instead.
- **Single-replica workloads with `minAvailable: 1`**: Protecting a 1-replica service with a strict PDB blocks every routine node patch or drain. If zero-downtime maintenance is required, make the workload multi-replica first and then attach a PDB.

## Production checklist

- **Omit `spec.replicas` in Git when HPA owns scaling**: Leaving a fixed `replicas` count in GitOps manifests makes Argo CD fight the HPA on every sync cycle. Either drop `spec.replicas` from the Deployment YAML or ignore `/spec/replicas` in Argo CD `ignoreDifferences`.
- **Remember PDB only guards voluntary disruptions**: PDB protects against `kubectl drain`, planned node upgrades, and Cluster Autoscaler consolidation, but it cannot stop hardware failures, kernel panics, or `OOMKilled` crashes. Pair PDB with liveness/readiness probes, resource limits, and `preStop` hooks covered in [Configuring Kubernetes probes, resource limits, and preStop graceful shutdown](/en/posts/kubernetes-probes-resource-limits-prestop-shutdown/).
- **Account for JVM and cold-start CPU spikes**: Services like Spring Boot often spike CPU during class loading and JIT warmup right after startup. Configure `startupProbe` and `readinessProbe` properly—and tune `--horizontal-pod-autoscaler-cpu-initialization-period` if needed—so startup bursts do not cause cascading over-scaling.
- **Keep `requests` realistic**: Setting artificially tiny `requests.cpu` causes premature scaling and noisy neighbor throttling, while inflating `requests.cpu` wastes cluster capacity and prevents HPA from kicking in when actual load climbs.
- **Set `unhealthyPodEvictionPolicy: AlwaysAllow` for crash-looping Pods**: By default (`IfHealthyBudget`), a broken Pod stuck in `CrashLoopBackOff` can still block a node drain when the PDB has zero allowed disruptions left. Setting `unhealthyPodEvictionPolicy: AlwaysAllow` on `policy/v1` PDBs lets Kubernetes evict already-unhealthy Pods cleanly during node maintenance without lowering healthy capacity.

## References

{% linkpreview "https://kubernetes.io/docs/tasks/run-application/horizontal-pod-autoscale/" %}

{% linkpreview "https://kubernetes.io/docs/tasks/run-application/configure-pdb/" %}

{% linkpreview "https://github.com/kubernetes-sigs/metrics-server" %}
