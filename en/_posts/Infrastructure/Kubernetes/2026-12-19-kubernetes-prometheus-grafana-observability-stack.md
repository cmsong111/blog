---
title: "Setting up Kubernetes observability with Prometheus and Grafana"
description: "Install kube-prometheus-stack on a 3-node kind cluster, verify declarative ServiceMonitor scraping, and test four production PromQL queries live."
date: 2026-12-19 13:00:00 +0900
tags: [kubernetes, observability, prometheus, grafana, monitoring]
alt_url: /posts/kubernetes-prometheus-grafana-observability-stack/
mermaid: true
---

> `kubectl top` and Metrics Server only report instantaneous CPU and memory snapshots—they cannot show you the memory leak curve leading up to last night's `OOMKilled` crash or track HTTP 5xx rates across a deployment rollout. Installing **`kube-prometheus-stack`** on a 3-node `kind` cluster lets you verify Prometheus Operator, `node-exporter`, `kube-state-metrics`, declarative `ServiceMonitor` scraping, and four high-signal PromQL queries against the live Prometheus API.

> All installation outputs, CRD checks, custom `ServiceMonitor` scrapes, and PromQL HTTP API queries below were verified on `kind v0.33.0`, `Kubernetes v1.37.0` (`containerd://2.3.4`), `Helm v4.3.2`, and `prometheus-community/kube-prometheus-stack` chart `96.8.2` (app `v0.96.0`).
{: .prompt-info }

## Metrics Server vs. kube-prometheus-stack

Cluster monitoring breaks cleanly into two separate layers, and mixing them up is a frequent source of blind spots on new clusters:

- **Metrics Server**: A lightweight, in-memory pipeline feeding `kubectl top` and HorizontalPodAutoscaler ([Configuring Kubernetes HPA autoscaling and PodDisruptionBudgets](/en/posts/kubernetes-hpa-autoscaling-and-pdb-availability/)). It only keeps roughly a minute of CPU and memory snapshots and provides no long-term storage, dashboards, or alerting.
- **kube-prometheus-stack (Prometheus Operator + Grafana)**: Combines host kernel metrics (`node-exporter`), Kubernetes object state (`kube-state-metrics`), container cgroup stats (kubelet cAdvisor), and custom application endpoints (`ServiceMonitor`) inside a time-series database (TSDB) wired directly to Grafana dashboards and Alertmanager rules.

Think of Metrics Server as the **real-time sensor that drives autoscaling**, whereas Prometheus and Grafana form the **observability platform for trend analysis, postmortems, and proactive alerting**.

```mermaid
flowchart TD
    NE["node-exporter (DaemonSet)<br/>Node CPU · RAM · disk · network"] --> Prom["Prometheus (StatefulSet)<br/>TSDB time-series storage"]
    KSM["kube-state-metrics<br/>Pod restarts · OOM · resource limits"] --> Prom
    App["App Service (port: http)<br/>/actuator/prometheus"] -->|"Discovered via ServiceMonitor CRD"| Prom
    Prom --> Graf["Grafana<br/>Dashboards & alerting"]
```

## Installing kube-prometheus-stack on kind

The `kube-prometheus-stack` Helm chart (`96.8.2`) installs the Prometheus Operator, ten `monitoring.coreos.com` CRDs, Prometheus, Grafana, `kube-state-metrics`, `node-exporter`, and default cluster dashboards in a single release. For a lightweight `kind` cluster, disable Alertmanager and keep retention short (`6h`):

```bash
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo update

helm upgrade --install kps prometheus-community/kube-prometheus-stack \
  --namespace monitoring --create-namespace \
  --set alertmanager.enabled=false \
  --set prometheus.prometheusSpec.retention=6h \
  --wait --timeout 5m

kubectl get pods -n monitoring -o wide
kubectl get crd | grep monitoring.coreos.com
kubectl get servicemonitor -n monitoring
```

```text
NAME                                                  READY   STATUS    RESTARTS   AGE     NODE
kps-grafana-7b97c8f695-cvz5h                          3/3     Running   0          3m3s    k8s-wave5-reverify-worker2
kps-kube-prometheus-stack-operator-656fc698db-rf96t   1/1     Running   0          3m3s    k8s-wave5-reverify-worker2
kps-kube-state-metrics-5cd88566fb-bj5jt               1/1     Running   0          3m3s    k8s-wave5-reverify-worker
kps-prometheus-node-exporter-2mxl6                    1/1     Running   0          3m3s    k8s-wave5-reverify-worker
kps-prometheus-node-exporter-lnsp5                    1/1     Running   0          3m3s    k8s-wave5-reverify-control-plane
kps-prometheus-node-exporter-ph8jj                    1/1     Running   0          3m3s    k8s-wave5-reverify-worker2
prometheus-kps-kube-prometheus-stack-prometheus-0     2/2     Running   0          2m49s   k8s-wave5-reverify-worker
```

```text
# kubectl get crd | grep monitoring.coreos.com (10 CRDs)
alertmanagerconfigs.monitoring.coreos.com   Namespaced   v1alpha1(storage)   2026-12-19T08:15:13Z
alertmanagers.monitoring.coreos.com         Namespaced   v1(storage)         2026-12-19T08:15:13Z
podmonitors.monitoring.coreos.com           Namespaced   v1(storage)         2026-12-19T08:15:13Z
probes.monitoring.coreos.com                Namespaced   v1(storage)         2026-12-19T08:15:13Z
prometheusagents.monitoring.coreos.com      Namespaced   v1alpha1(storage)   2026-12-19T08:15:14Z
prometheuses.monitoring.coreos.com          Namespaced   v1(storage)         2026-12-19T08:15:14Z
prometheusrules.monitoring.coreos.com       Namespaced   v1(storage)         2026-12-19T08:15:14Z
scrapeconfigs.monitoring.coreos.com         Namespaced   v1alpha1(storage)   2026-12-19T08:15:14Z
servicemonitors.monitoring.coreos.com       Namespaced   v1(storage)         2026-12-19T08:15:14Z
thanosrulers.monitoring.coreos.com          Namespaced   v1(storage)         2026-12-19T08:15:14Z

# kubectl get servicemonitor -n monitoring (12 default ServiceMonitors)
NAME                                                AGE
kps-grafana                                         3m3s
kps-kube-prometheus-stack-apiserver                 3m3s
kps-kube-prometheus-stack-coredns                   3m3s
kps-kube-prometheus-stack-kube-controller-manager   3m3s
kps-kube-prometheus-stack-kube-etcd                 3m3s
kps-kube-prometheus-stack-kube-proxy                3m3s
kps-kube-prometheus-stack-kube-scheduler            3m3s
kps-kube-prometheus-stack-kubelet                   3m3s
kps-kube-prometheus-stack-operator                  3m3s
kps-kube-prometheus-stack-prometheus                3m3s
kps-kube-state-metrics                              3m3s
kps-prometheus-node-exporter                        3m3s
```

Notice that `kps-prometheus-node-exporter` runs on all three nodes—including `control-plane`—because its DaemonSet includes control-plane tolerations. Out of the box, 12 default `ServiceMonitor` resources begin scraping the API server, CoreDNS, kubelet, etcd, `kube-state-metrics`, and `node-exporter` immediately.

## Scraping application metrics declaratively with ServiceMonitor

With Prometheus Operator, you never hand-edit `prometheus.yml`—you declare **`ServiceMonitor` CRDs** that select Kubernetes `Service` objects by label. Two details trip up teams most often when wiring up a Spring Boot Actuator (`/actuator/prometheus`) or custom metrics service:

1. **`endpoints[].port` must match `Service.spec.ports[].name` (a string such as `http`)**, not a numeric port like `8080` and not the Pod's `containerPort` name.
2. By default, `kube-prometheus-stack` configures Prometheus with a `serviceMonitorSelector` matching the Helm release label (`release: kps`). Without that label (or disabling `serviceMonitorSelectorNilUsesHelmValues`), Prometheus ignores your `ServiceMonitor` silently.

To verify target discovery end to end, I deployed a lightweight `order-api` workload in `lab-kn6` serving Prometheus exposition format on `/actuator/prometheus`, fronted by a named-port `Service` and a matching `ServiceMonitor`:

```yaml
# kn6-servicemonitor.yaml (Service + ServiceMonitor excerpt)
apiVersion: v1
kind: Service
metadata:
  name: order-api
  namespace: lab-kn6
  labels:
    app: order-api
spec:
  selector:
    app: order-api
  ports:
    - name: http        # Must match endpoints[].port in ServiceMonitor
      port: 8080
      targetPort: http
---
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: order-api-monitor
  namespace: monitoring
  labels:
    release: kps        # Matches default kube-prometheus-stack serviceMonitorSelector
spec:
  namespaceSelector:
    matchNames:
      - lab-kn6
  selector:
    matchLabels:
      app: order-api
  endpoints:
    - port: http
      path: /actuator/prometheus
      interval: 15s
```

About 30 seconds after applying the manifests, querying Prometheus directly through the Kubernetes API proxy (`kubectl get --raw`) confirmed both target health and scraped custom metrics:

```bash
BASE="/api/v1/namespaces/monitoring/services/kps-kube-prometheus-stack-prometheus:9090/proxy"
kubectl get --raw "${BASE}/api/v1/targets" | grep -o '"scrapePool":"serviceMonitor/monitoring/order-api-monitor/0"[^}]*}'
kubectl get --raw "${BASE}/api/v1/query?query=http_server_requests_seconds_count"
```

```json
{
  "scrapePool": "serviceMonitor/monitoring/order-api-monitor/0",
  "scrapeUrl": "http://10.244.1.13:8080/actuator/prometheus",
  "health": "up",
  "lastError": ""
}
```

```text
http_server_requests_seconds_count{job="order-api", method="GET", namespace="lab-kn6", status="200", uri="/api/orders"} => 42
http_server_requests_seconds_count{job="order-api", method="POST", namespace="lab-kn6", status="500", uri="/api/orders"} => 2
```

> **Prometheus v3 strict `Content-Type` validation**: During this run, when a minimal static HTTP server omitted the `Content-Type` header on `/actuator/prometheus`, Prometheus v3 marked the target `down` with `non-compliant scrape target sending blank Content-Type`. Spring Boot Micrometer sets `text/plain; version=0.0.4; charset=utf-8` automatically, but if you write a lightweight custom exporter, always set the response header explicitly.
{: .prompt-warning }

## Four high-signal PromQL queries verified live

Before building dozens of decorative Grafana panels, wire up four queries that map directly to production incidents. Pay close attention to **Query #3 (memory working set vs. limits)**: because `container_memory_working_set_bytes` comes from kubelet cAdvisor and `kube_pod_container_resource_limits` comes from `kube-state-metrics`, their label sets differ (`job`, `instance`, `endpoint`, `id`, `image`, `uid`, `resource`, `unit`). Dividing them directly without aligning labels returns **zero rows**—silently disabling your pre-OOM alert.

Aggregating both sides with `sum by (namespace, pod, container)` aligns the label vectors cleanly:

| Signal | Verified PromQL expression | What it catches |
| :--- | :--- | :--- |
| **1. Pod restart spikes (1h)** | `sum by (namespace, pod) (increase(kube_pod_container_status_restarts_total[1h]))` | Early `CrashLoopBackOff` alerts |
| **2. Top 5 Pod CPU usage** | `topk(5, sum by (namespace, pod) (rate(container_cpu_usage_seconds_total{container!="", image!=""}[5m])))` | Runaway CPU consumers |
| **3. Memory working-set ratio** | `sum by (namespace, pod, container) (container_memory_working_set_bytes{container!="", image!=""}) / sum by (namespace, pod, container) (kube_pod_container_resource_limits{resource="memory"})` | Pre-OOM warning (e.g., > 0.85) |
| **4. CPU throttling ratio** | `sum by (namespace, pod) (rate(container_cpu_cfs_throttled_periods_total{container!=""}[5m])) / sum by (namespace, pod) (rate(container_cpu_cfs_periods_total{container!=""}[5m]))` | Tail latency caused by tight `limits.cpu` |

Running all four queries—plus the broken unaligned version of Query #3—against `/api/v1/query` in the live `kind` cluster confirmed the exact difference:

```text
Q1 (restarts 1h)          : status=success, count=33 (kube-apiserver => 0, kube-proxy => 0 ...)
Q2 (cpu usage top5)       : status=success, count=5  (kube-apiserver => 0.0456, kps-grafana => 0.0206, etcd => 0.0191)
Q3_OLD (unaligned divide) : status=success, count=0  (empty result — silently breaks alerts)
Q3_FIXED (working_set/lim): status=success, count=3  (coredns => 0.1260, coredns => 0.1180, order-api => 0.0408)
Q4_FIXED (cpu throttle)   : status=success, count=1  (order-api => 0)
```

To alert specifically on completed OOM kills, pair Query #3 with `kube_pod_container_status_last_terminated_reason{reason="OOMKilled"} == 1` inside a **`PrometheusRule` CRD**—cutting triage time alongside the CLI runbook in [Diagnosing Kubernetes CrashLoopBackOff, Pending, and OOMKilled](/en/posts/kubernetes-crashloopbackoff-imagepullbackoff-pending-oomkilled/). Just like `ServiceMonitor`, a `PrometheusRule` must carry the matching release label (`release: kps`) so Prometheus Operator loads the rule group automatically into Prometheus and evaluates it every scrape cycle without restarting the Prometheus pod.

Two additional Operator patterns round out day-two observability as clusters mature:

- **`PodMonitor` when there is no `Service`**: Batch `Job` workers, queue consumers, and internal message-broker consumers often expose `/metrics` without fronting a Kubernetes `Service`. Use `PodMonitor` instead of creating a dummy `Service` just to satisfy `ServiceMonitor`.
- **Recording rules and Grafana ConfigMap sidecars**: Heavy PromQL expressions that scan hundreds of containers across 24-hour dashboards can slow down Grafana queries and spike Prometheus memory. Pre-computing expensive aggregations as Prometheus **recording rules** keeps dashboards snappy, while `kube-prometheus-stack`'s Grafana sidecar automatically imports any `ConfigMap` labeled `grafana_dashboard: "1"`, letting you version dashboards in Git alongside your Argo CD applications.

## Production checklist and when the full stack is too heavy

Running the full `kube-prometheus-stack` inside every cluster is not always the right answer. On a memory-constrained single-node homelab or edge cluster (< 4 GB RAM), Prometheus TSDB, Grafana, and the Operator can consume a large slice of available memory. In those environments, consider VictoriaMetrics Single or running a lightweight Prometheus Agent that forwards metrics via `remote_write` to a central backend. For multi-cluster production setups, centralizing long-term metrics in Thanos or Mimir keeps individual cluster Prometheus instances stateless and lightweight while preserving global PromQL queries across regions.

When you do run `kube-prometheus-stack` in production, verify four guardrails:

- **Back Prometheus TSDB with persistent storage and size caps**: Configure `storageSpec` with a dedicated StorageClass PVC plus both `retention` (e.g., `15d`) and `retentionSize` so TSDB never fills the underlying node disk.
- **Guard against high-cardinality labels**: Never expose raw user IDs, request IDs, or order UUIDs inside metric labels (normalize `/orders/12345` to `/orders/{id}`), or Prometheus itself will be `OOMKilled` under unbounded series explosion.
- **Always filter `container!=""` and `image!=""` on cAdvisor metrics**: cAdvisor emits pod-level cgroup summary rows with an empty `container` label; omitting those filters double-counts CPU and memory usage across your dashboards.
- **Unify metrics, logs, and traces in Grafana**: When metrics show a latency spike without pinning down the slow SQL query or downstream call, connect Loki (logs) and OpenTelemetry Collector + Tempo (distributed traces) as additional data sources in the same Grafana instance.
- **Inspect target discovery before debugging PromQL**: Whenever a new dashboard panel comes up empty, check the Prometheus `/targets` page (or `/api/v1/targets` via `kubectl get --raw`) first. Nine times out of ten, an empty chart traces back to a missing `release` label on the `ServiceMonitor`, a mismatched `Service` port name, or a `NetworkPolicy` blocking Prometheus scrapes rather than a bug in your PromQL expression.

## References

{% linkpreview "https://prometheus-operator.dev/docs/getting-started/design/" %}

{% linkpreview "https://github.com/prometheus-community/helm-charts/tree/main/charts/kube-prometheus-stack" %}

{% linkpreview "https://docs.spring.io/spring-boot/reference/actuator/metrics.html#actuator.metrics.export.prometheus" %}
