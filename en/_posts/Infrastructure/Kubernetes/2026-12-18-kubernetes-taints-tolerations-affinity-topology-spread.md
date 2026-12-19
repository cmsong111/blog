---
title: "Kubernetes scheduling with taints, affinity, and topology spread"
description: "Verify how Kubernetes Taints and Tolerations, Node Affinity, and Topology Spread Constraints work together on a 3-node kind cluster."
date: 2026-12-18 15:00:00 +0900
tags: [kubernetes, architecture, performance, troubleshooting]
alt_url: /posts/kubernetes-taints-tolerations-affinity-topology-spread/
mermaid: true
---

> Keeping general web Pods off expensive GPU or batch nodes—while spreading replicas evenly across availability zones—requires combining Kubernetes scheduling controls intentionally. Testing **Taints and Tolerations**, **Node Affinity**, and **Topology Spread Constraints** side by side on a 3-node `kind` cluster shows exactly how each rule shapes placement.

> All commands and outputs below were verified on `kind v0.33.0` and `Kubernetes v1.37.0` (`containerd://2.3.4`) across a 3-node cluster (`worker`: `zone-a`/`general`, `worker2`: `zone-b`/`batch`).
{: .prompt-info }

## Separating the three scheduling controls

Whenever a new Pod enters `Pending`, `kube-scheduler` runs a two-stage decision pipeline: **Filtering** eliminates every node that violates hard requirements, and **Scoring** ranks the remaining feasible nodes by summing plugin weights. Each scheduling primitive intervenes from a distinct direction across those two stages:

| Primitive | Direction | Primary purpose | Typical use case |
| :--- | :--- | :--- | :--- |
| **Taints & Tolerations** | **Nodes repel Pods** unless explicitly tolerated | Isolate dedicated node pools | GPU pools, batch workers, node maintenance (`NoExecute`) |
| **Node Affinity** | **Pods attract matching nodes** | Select nodes by label (`required` / `preferred`) | Pin ARM64, local NVMe, or tier-labeled nodes |
| **Topology Spread Constraints** | **Pods space themselves apart** | Balance replicas across zones or hosts (`maxSkew`) | Multi-AZ high-availability web services |

```mermaid
flowchart TD
    Pod["New Pod scheduling request"] --> Filter
    subgraph Filter["Stage 1: Filtering (Hard constraints — Pod stays Pending if none pass)"]
        F1["Taints & Tolerations (NoSchedule)<br/>Reject nodes whose taints are untolerated"]
        F2["Node Affinity (requiredDuringScheduling...)<br/>Reject nodes missing required labels"]
        F3["Topology Spread (DoNotSchedule)<br/>Reject domains that exceed maxSkew"]
    end
    Filter --> Score
    subgraph Score["Stage 2: Scoring (Soft preferences — pick highest-scoring feasible node)"]
        S1["PreferNoSchedule · preferredDuringScheduling · ScheduleAnyway"]
    end
    Score --> N1["worker (zone-a · general)"]
    Score --> N2["worker2 (zone-b · batch)"]
```

The single most common scheduling mistake is assuming that **adding a toleration forces a Pod onto the tainted node**. A toleration only grants *permission* to land on a tainted node—it does not prevent `kube-scheduler` from placing the Pod on an untainted general worker. To guarantee exclusive placement on a dedicated pool, you must pair a **node taint + Pod toleration + Node Affinity**.

## Preparing node labels and understanding Taint effects

Node taints (`key=value:effect`) support three effects with very different operational impact:

- `NoSchedule`: Blocks **new** Pods that lack a matching toleration while leaving already-running Pods untouched.
- `PreferNoSchedule`: Soft rule applied during Scoring; the scheduler avoids the node if another feasible host exists, but still schedules there when capacity runs tight.
- `NoExecute`: Blocks new Pods **and evicts already-running Pods** that lack a matching toleration (optionally after a `tolerationSeconds` grace period). Kubernetes itself uses `NoExecute` taints (`node.kubernetes.io/unreachable` and `node.kubernetes.io/not-ready`) to drain unhealthy nodes.

A fresh `kind` cluster has no availability-zone or custom workload-tier labels by default. First label both worker nodes (`worker` as `zone-a`/`general` and `worker2` as `zone-b`/`batch`), then taint `worker2` as a dedicated batch node:

```bash
# 1. Assign zone and workload-tier labels to both workers
kubectl label nodes k8s-wave5-worker topology.kubernetes.io/zone=zone-a workload-tier=general --overwrite
kubectl label nodes k8s-wave5-worker2 topology.kubernetes.io/zone=zone-b workload-tier=batch --overwrite

# 2. Repel general workloads from worker2 with a NoSchedule taint
kubectl taint nodes k8s-wave5-worker2 dedicated=batch:NoSchedule
```

## Verifying Taints, Topology Spread, and Node Affinity together

Deploying three contrasting workloads at the same time lets you verify every rule in a single `kubectl get pod -o wide` snapshot:

1. `general-web` (4 replicas, no tolerations): Repelled by `worker2`'s taint, so all 4 replicas must pack onto `worker`.
2. `spread-web` (4 replicas, toleration + `topologySpreadConstraints` with `maxSkew: 1` on `topology.kubernetes.io/zone`): Allowed on both nodes and forced to split evenly 2:2 across `zone-a` (`worker`) and `zone-b` (`worker2`).
3. `batch-only-pod` (toleration + required `nodeAffinity` for `workload-tier=batch`): Pinned strictly onto `worker2`.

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

Create the namespace, apply `scheduling.yaml`, wait for all Pods to become Ready, and inspect actual node bindings:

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

Every constraint behaved cleanly in one pass:

- **`general-web`**: Without a toleration, all four replicas landed on `k8s-wave5-worker`.
- **`spread-web`**: Tolerating the taint opened both workers, and `maxSkew: 1` balanced the four replicas 2:2 across `zone-a` and `zone-b`.
- **`batch-only-pod`**: Combining the toleration with `requiredDuringSchedulingIgnoredDuringExecution` pinned the Pod exclusively to `k8s-wave5-worker2`.

### How `maxSkew` and topology domains are actually calculated

Understanding the exact skew math prevents subtle surprises when clusters scale up or down. For a given `topologyKey` (such as `topology.kubernetes.io/zone` or `kubernetes.io/hostname`), `kube-scheduler` counts how many matching Pods already exist in each eligible topology domain, finds the minimum count across all matching domains (`globalMinimum`), and checks whether placing the new Pod in a candidate domain would make `domainCount - globalMinimum > maxSkew`.

Two nuances matter in production clusters with Cluster Autoscaler or Karpenter:

1. **Zero-Pod domains only exist if a matching node exists**: If a zone temporarily has zero worker nodes, `kube-scheduler` does not know that zone exists unless you declare `minDomains` (for example, `minDomains: 3` across a 3-AZ cluster). Without `minDomains`, all initial replicas can pile into the first active zone before the autoscaler provisions nodes in the other two zones.
2. **Interaction with Taints and Node Affinity (`nodeTaintsPolicy` / `nodeAffinityPolicy`)**: By default, `topologySpreadConstraints` honors Pod `nodeAffinity` (`nodeAffinityPolicy: Honor`) so ineligible pools are excluded from `globalMinimum`, while ignoring node taints (`nodeTaintsPolicy: Ignore`) unless explicitly configured to `Honor`. If you taint a dedicated GPU pool in `zone-c` while general web Pods lack that toleration, `nodeTaintsPolicy: Ignore` can trick the scheduler into treating `zone-c` as a zero-Pod domain—causing `DoNotSchedule` to block web Pods even when `zone-a` and `zone-b` are healthy. Setting `nodeTaintsPolicy: Honor` avoids that false skew trap.

## Choosing between Hard and Soft constraints

Enforcement strictness (Hard vs. Soft) determines whether your cluster prioritizes exact placement or service availability during outages:

| Setting | Enforcement | Behavior when unsatisfied | Best fit |
| :--- | :---: | :--- | :--- |
| `requiredDuringScheduling...` / `DoNotSchedule` | **Hard** | Pod stays `Pending` indefinitely | Mandatory GPU hardware, compliance or licensing isolation |
| `preferredDuringScheduling...` / `ScheduleAnyway` | **Soft** | Breaks preference and schedules onto feasible nodes | Customer-facing APIs that must stay scalable during a zone outage |

> Setting `whenUnsatisfiable: DoNotSchedule` with `maxSkew: 1` can backfire during an availability-zone outage: once one zone goes offline, new scale-out Pods stay stuck in `Pending` even while healthy zones still have ample spare CPU and memory. For user-facing web APIs, prefer `ScheduleAnyway` so the scheduler spreads evenly during normal operation while allowing failover scale-out during zone disruptions.
{: .prompt-warning }

It is also important to know **when strict scheduling rules hurt more than help**. On small 2-to-4-node clusters, carving nodes into separate tainted pools per team or microservice severely fragments bin-packing—leaving Pods stuck in `Pending` even when cluster-wide CPU and memory look mostly idle. Reserve dedicated tainted node groups for genuine hardware differences (GPUs, ARM64, local NVMe) or strict security/compliance boundaries. When you only want mild separation between teams or tiers, prefer soft `preferredDuringSchedulingIgnoredDuringExecution` weights over hard taints so idle cluster capacity remains usable during traffic bursts.

## Production pitfalls and checklist

- **Include `matchLabelKeys: [pod-template-hash]` during rolling updates**: While a `Deployment` rolls out a new version, old and new ReplicaSet Pods share the same `app` label. Adding `matchLabelKeys: [pod-template-hash]` tells Topology Spread to calculate skew separately per revision so new Pods spread evenly without being skewed by terminating old Pods.
- **Remove taints cleanly with a trailing hyphen**: After maintenance or experiments, remove a taint by appending `-` (`kubectl taint nodes k8s-wave5-worker2 dedicated=batch:NoSchedule-`).
- **Diagnose `Pending` scheduling failures quickly**: When a Pod refuses to schedule, inspect `kubectl describe pod` Events for lines like `0/3 nodes are available: ... didn't match Pod's node affinity/selector` or untolerated taint messages—see [Diagnosing Kubernetes CrashLoopBackOff, Pending, and OOMKilled](/en/posts/kubernetes-crashloopbackoff-imagepullbackoff-pending-oomkilled/).
- **Prefer Topology Spread over legacy PodAntiAffinity for multi-AZ balance**: Classic `podAntiAffinity` only supports all-or-nothing separation (at most one Pod per zone or host), whereas `topologySpreadConstraints` scales smoothly from 2 replicas to 200 across 3 zones.
- **Keep cluster-wide default spread constraints in mind**: Managed Kubernetes distributions and custom `kube-scheduler` profiles often apply default spread rules (`maxSkew: 3` across `hostname` and `zone`) automatically when a Pod defines no `topologySpreadConstraints` of its own. The moment you declare even a single explicit entry in `spec.topologySpreadConstraints`, Kubernetes stops applying those cluster defaults for that Pod—so include both `topology.kubernetes.io/zone` and `kubernetes.io/hostname` constraints explicitly whenever you need both multi-AZ resilience and per-node spreading.

## References

{% linkpreview "https://kubernetes.io/docs/concepts/scheduling-eviction/taint-and-toleration/" %}

{% linkpreview "https://kubernetes.io/docs/concepts/scheduling-eviction/assign-pod-node/" %}

{% linkpreview "https://kubernetes.io/docs/concepts/scheduling-eviction/topology-spread-constraints/" %}
