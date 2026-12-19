---
title: "Kubernetes Prometheus·Grafana 관측성과 핵심 워크로드 메트릭 수집"
description: "kube-prometheus-stack으로 kind 3노드 클러스터에 Prometheus Operator, node-exporter, kube-state-metrics, Grafana를 설치하고 ServiceMonitor 스크랩과 핵심 PromQL 4종을 실측합니다."
date: 2026-12-19 13:00:00 +0900
tags: [kubernetes, observability, prometheus, grafana, monitoring]
alt_url: /en/posts/kubernetes-prometheus-grafana-observability-stack/
mermaid: true
---

> `kubectl top`과 Metrics Server는 현재 시점의 스냅샷 CPU·메모리만 보여 주며, 어젯밤 OOMKilled 직전의 메모리 증가 추이나 API 에러율(5xx) 시계열은 저장하지 않습니다. `kind` 3노드 클러스터에 **`kube-prometheus-stack`**을 설치해 Prometheus Operator·`node-exporter`·`kube-state-metrics`·Grafana 구성을 확인하고, 커스텀 `ServiceMonitor` 스크랩과 핵심 PromQL 4종까지 직접 실행해 검증했습니다.

> 본 글의 설치, CRD·`ServiceMonitor` 조회, 커스텀 타깃 스크랩 및 PromQL HTTP API 검증은 `kind v0.33.0`, `Kubernetes v1.37.0` (`containerd://2.3.4`), `Helm v4.3.2`, `prometheus-community/kube-prometheus-stack` 차트 `96.8.2`(app `v0.96.0`) 환경에서 확인했습니다.
{: .prompt-info }

## Metrics Server와 Prometheus 관측 스택의 역할 차이

Kubernetes 클러스터에서 모니터링 도구는 용도에 따라 두 계층으로 명확히 갈립니다. 처음 클러스터를 구축할 때 `metrics-server`만 설치해 두고 장애 사후 분석까지 해결하려다 낭패를 겪는 경우가 많습니다.

- **Metrics Server**: HPA([Kubernetes HPA 오토스케일링과 PDB 무중단 가용성 설정](/posts/kubernetes-hpa-autoscaling-and-pdb-availability/))와 `kubectl top`을 위한 경량 인메모리 지표 파이프라인입니다. 최근 1분 내외의 CPU·메모리 스냅샷만 제공할 뿐 시계열 저장소, 과거 추이 조회, 알람 기능이 없습니다.
- **kube-prometheus-stack (Prometheus Operator + Grafana)**: 호스트 커널 지표(`node-exporter`), 클러스터 오브젝트 상태(`kube-state-metrics`), 컨테이너 cgroup 지표(kubelet cAdvisor), 애플리케이션 커스텀 지표(`ServiceMonitor`)를 모두 시계열 DB(TSDB)에 축적하고 PromQL 질의와 Grafana 대시보드·알람으로 연결합니다.

즉 Metrics Server는 **"지금 당장 복제본을 늘릴지 판단하는 오토스케일링 센서"**이고, Prometheus·Grafana 스택은 **"장애 원인을 시계열로 추적하고 임계치 초과를 사전에 경보하는 관측 플랫폼"**입니다.

```mermaid
flowchart TD
    NE["node-exporter (DaemonSet)<br/>노드 CPU · RAM · 디스크 · 네트워크"] --> Prom["Prometheus (StatefulSet)<br/>TSDB 시계열 저장"]
    KSM["kube-state-metrics<br/>Pod 재시작 · OOM · Limits 상태"] --> Prom
    App["App Service (port: http)<br/>/actuator/prometheus"] -->|"ServiceMonitor CRD 자동 발견"| Prom
    Prom --> Graf["Grafana<br/>대시보드 · 알림 시각화"]
```

## kind 3노드 클러스터에 kube-prometheus-stack 설치 실측

`kube-prometheus-stack` Helm 차트(`96.8.2`)는 Prometheus Operator와 10종의 `monitoring.coreos.com` CRD, 그리고 클러스터 기본 대시보드까지 한 번에 설치합니다. 로컬 `kind` 환경에서는 Alertmanager를 끄고 보존 기간을 `6h`로 짧게 잡아 설치했습니다.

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
# kubectl get crd | grep monitoring.coreos.com (10종)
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

# kubectl get servicemonitor -n monitoring (기본 12종)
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

`kps-prometheus-node-exporter` DaemonSet은 컨트롤 플레인 taint에 대한 Toleration을 포함하고 있어 `worker`, `worker2`뿐 아니라 `control-plane`까지 3대 노드 전체에 자동 배치되었습니다. 또한 기본 `ServiceMonitor` 12종이 즉시 생성되어 API 서버, CoreDNS, kubelet, etcd, `kube-state-metrics`, `node-exporter` 메트릭을 곧바로 수집하기 시작합니다.

## ServiceMonitor로 애플리케이션 메트릭 자동 수집 실측

Prometheus Operator 환경에서는 `prometheus.yml`을 직접 수정하지 않고 **`ServiceMonitor` CRD**를 선언해 수집 대상을 추가합니다. 이때 실무에서 가장 자주 실수하는 포인트는 두 가지입니다.

1. **`endpoints[].port`는 포트 번호(`8080`)가 아니라 대상 `Service.spec.ports[].name` 문자열(`http`)과 정확히 일치**해야 합니다(Pod의 `containerPort` 이름이 아니라 `Service`의 포트 이름입니다).
2. `kube-prometheus-stack`의 기본 Prometheus 스펙은 `serviceMonitorSelector`가 헬름 릴리스 라벨(`release: kps`)을 가진 `ServiceMonitor`만 선택합니다.

Spring Boot Actuator(`/actuator/prometheus`, `micrometer-registry-prometheus`)와 동일한 포맷을 응답하는 샘플 서비스(`order-api`)와 `Service`, `ServiceMonitor`를 `lab-kn6` 네임스페이스에 배포해 실제 Prometheus Target `UP`과 메트릭 적재를 검증했습니다.

```yaml
# kn6-servicemonitor.yaml (핵심 Service + ServiceMonitor 발췌)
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
    - name: http        # ServiceMonitor endpoints[].port 와 반드시 일치해야 함
      port: 8080
      targetPort: http
---
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: order-api-monitor
  namespace: monitoring
  labels:
    release: kps        # kube-prometheus-stack 기본 serviceMonitorSelector 매칭 라벨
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

약 30초 뒤 Kubernetes API 프록시(`kubectl get --raw`)로 Prometheus HTTP API의 `/api/v1/targets`와 `/api/v1/query`를 직접 조회한 결과입니다.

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

> **Prometheus v3 `Content-Type` 엄격 검증 주의**: 이번 검증 중 샘플 HTTP 서버가 `Content-Type` 헤더 없이 메트릭 본문을 반환했을 때 Prometheus v3가 `non-compliant scrape target sending blank Content-Type` 오류로 타깃을 `down` 처리했습니다. Spring Boot Micrometer는 기본적으로 `text/plain; version=0.0.4; charset=utf-8`을 반환하지만, 직접 작성한 커스텀 익스포터나 경량 스크립트를 붙일 때는 반드시 `Content-Type` 헤더를 명시해야 합니다.
{: .prompt-warning }

## 운영에서 가장 먼저 확인하는 핵심 PromQL 4가지와 실측 검증

대시보드에 수십 개 패널을 띄우기 전에, 장애 대응에 직결되는 네 가지 지표를 우선 구성합니다. 특히 **3번 메모리 Limits 대비 사용률**은 서로 다른 출처의 메트릭(`cAdvisor` vs `kube-state-metrics`)을 나누기 때문에 라벨 집합을 맞춰 집계하지 않으면 Prometheus에서 **항상 빈 결과(`count=0`)**를 반환합니다.

실제로 `container_memory_working_set_bytes / kube_pod_container_resource_limits{resource="memory"}`를 그대로 실행하자 라벨 불일치(`job`, `instance`, `endpoint`, `id`, `image`, `uid`, `resource`, `unit` 등)로 `result: []`가 반환되었고, 아래와 같이 `sum by (namespace, pod, container)`로 공통 라벨만 남겨 집계하자 정상 비율이 계산되었습니다.

| 확인 항목 | 검증된 핵심 PromQL | 진단 목적 |
| :--- | :--- | :--- |
| **1. Pod 재시작 급증 (1h)** | `sum by (namespace, pod) (increase(kube_pod_container_status_restarts_total[1h]))` | `CrashLoopBackOff` 조기 감지 |
| **2. Pod CPU 사용량 상위 5** | `topk(5, sum by (namespace, pod) (rate(container_cpu_usage_seconds_total{container!="", image!=""}[5m])))` | CPU 급증 워크로드 즉시 식별 |
| **3. 메모리 Limits 대비 사용률** | `sum by (namespace, pod, container) (container_memory_working_set_bytes{container!="", image!=""}) / sum by (namespace, pod, container) (kube_pod_container_resource_limits{resource="memory"})` | OOMKilled 직전 사전 경보(예: > 0.85) |
| **4. CPU 스로틀링 비율** | `sum by (namespace, pod) (rate(container_cpu_cfs_throttled_periods_total{container!=""}[5m])) / sum by (namespace, pod) (rate(container_cpu_cfs_periods_total{container!=""}[5m]))` | `limits.cpu` 과소 설정으로 인한 지연 파악 |

4개 쿼리를 모두 클러스터 내 Prometheus `/api/v1/query`로 직접 실행해 확인한 실측 결과 요약입니다.

```text
Q1 (restarts 1h)         : status=success, count=33 (kube-apiserver => 0, kube-proxy => 0 ...)
Q2 (cpu usage top5)      : status=success, count=5  (kube-apiserver => 0.0456, kps-grafana => 0.0206, etcd => 0.0191)
Q3_OLD (라벨 미정렬 나눗셈): status=success, count=0  (빈 결과 — 실무 알람 무력화)
Q3_FIXED (working_set/lim): status=success, count=3  (coredns => 0.1260, coredns => 0.1180, order-api => 0.0408)
Q4_FIXED (cpu throttle)  : status=success, count=1  (order-api => 0)
```

OOMKilled 종료 사유 자체를 추적할 때는 `kube_pod_container_status_last_terminated_reason{reason="OOMKilled"} == 1` 쿼리를 함께 Alerting 규칙(`PrometheusRule`)으로 걸어 두면 [Kubernetes CrashLoopBackOff·Pending·OOMKilled 진단 순서](/posts/kubernetes-crashloopbackoff-imagepullbackoff-pending-oomkilled/)에서 다룬 사후 분석 시간을 크게 줄일 수 있습니다.

## 운영 함정과 적용 체크리스트

전체 `kube-prometheus-stack`이 항상 정답은 아닙니다. 메모리가 4GB 미만인 초소형 단일 노드 홈랩이나 소규모 테스트 클러스터에 풀 스택을 올리면 Prometheus TSDB·Grafana·Operator 자체가 상당한 메모리를 점유하므로, 이럴 때는 VictoriaMetrics Single이나 매니지드 모니터링 서비스로 외부 Remote Write를 보내는 편이 가볍습니다.

직접 운영할 때는 다음 네 가지를 반드시 챙깁니다.

- **Prometheus TSDB 영속 볼륨(PVC)과 보존 기간 산정**: 로컬 실습은 임시 스토리지 + `retention: 6h`로 충분하지만, 운영에서는 `storageSpec`에 전용 StorageClass PVC를 붙이고 보존 기간(예: `15d`)과 최대 용량(`retentionSize`)을 함께 제한해 디스크 풀 장애를 막습니다.
- **고카디널리티(High Cardinality) 라벨 금지**: HTTP 경로에 사용자 ID나 주문 UUID가 그대로 들어간 라벨(`/orders/12345`)을 노출하면 시계열 수가 기하급수적으로 늘어나 Prometheus 자체가 `OOMKilled` 됩니다. 반드시 템플릿 경로(`/orders/{id}`)로 정규화합니다.
- **다중 컨테이너 Pod 필터(`container!=""`, `image!=""`) 습관화**: cAdvisor 메트릭에는 Pod 전체를 감싸는 Pause/cgroup 요약 행(`container=""`)이 섞여 있어, 이 필터를 빠뜨리면 CPU·메모리 사용량이 실제의 2배로 중복 합산됩니다.
- **로그·트레이싱 확장 경로**: 메트릭(Prometheus)만으로 특정 요청의 병목 구간을 찾기 어렵다면 로그(Loki / Fluent Bit)와 분산 트레이싱(OpenTelemetry Collector + Tempo)을 같은 Grafana에 데이터소스로 통합합니다.

## 참고 자료

{% linkpreview "https://prometheus-operator.dev/docs/getting-started/design/" %}

{% linkpreview "https://github.com/prometheus-community/helm-charts/tree/main/charts/kube-prometheus-stack" %}

{% linkpreview "https://docs.spring.io/spring-boot/reference/actuator/metrics.html#actuator.metrics.export.prometheus" %}
