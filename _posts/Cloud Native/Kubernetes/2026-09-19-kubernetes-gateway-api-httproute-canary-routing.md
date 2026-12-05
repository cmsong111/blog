---
title: "Kubernetes Gateway API와 HTTPRoute로 HTTP 및 카나리 트래픽 라우팅하기"
description: "커뮤니티 ingress-nginx 은퇴 이후 표준인 Kubernetes Gateway API와 Envoy Gateway로 역할 분리와 벤더 어노테이션 없는 경로·헤더·가중치 카나리 라우팅을 kind 클러스터에서 검증합니다."
date: 2026-09-19 09:00:00 +0900
tags: [kubernetes, networking, architecture, nginx]
alt_url: /en/posts/kubernetes-gateway-api-httproute-canary-routing/
mermaid: true
---

> 커뮤니티 `ingress-nginx`가 2026년 3월 공식 은퇴하면서 Kubernetes L7 트래픽 라우팅의 표준 축은 Gateway API로 이동했습니다. 이 글에서는 로컬 3노드 `kind` 클러스터에 Envoy Gateway를 설치해 `GatewayClass`·`Gateway`·`HTTPRoute`의 3계층 역할 분리를 확인하고, `kind` 환경의 `LoadBalancer` `<pending>` 문제를 `EnvoyProxy`로 풀어낸 뒤 벤더 어노테이션 없이 경로·헤더·80/20 가중치 카나리 라우팅을 검증합니다.

> 아래 명령과 출력은 macOS(`arm64`) 로컬 3노드 `kind` 클러스터(Kubernetes `v1.37.0`, `kubectl v1.36.1`, `helm v4.3.2`)에 Envoy Gateway `v1.10.0`(Gateway API CRD 번들 `v1.6.1`, 데이터 플레인 Envoy `distroless-v1.40.2`)과 `nginx:1.27-alpine` 백엔드 2종을 배포해 직접 확인한 결과입니다.
{: .prompt-info }

## Ingress NGINX 은퇴와 Gateway API 역할 분리

오랫동안 Kubernetes 외부 HTTP 트래픽 진입점은 `Ingress` 리소스와 커뮤니티 `ingress-nginx` 컨트롤러 조합이 사실상 기본값이었습니다. 하지만 `Ingress` 스펙 자체는 호스트와 경로 매칭 수준에 머물러 있었기 때문에, 실무에서 필요한 카나리 가중치 분기, 헤더 기반 라우팅, 경로 재작성은 모두 `nginx.ingress.kubernetes.io/canary-weight` 같은 벤더 전용 어노테이션에 의존해야 했습니다. 컨트롤러를 교체하면 어노테이션을 전부 다시 작성해야 했고, 하나의 `Ingress` 객체에 클러스터 운영자의 TLS·포트 설정과 앱 개발자의 라우팅 규칙이 뒤섞이는 권한 충돌도 잦았습니다.

2026년 3월 커뮤니티 `ingress-nginx`가 공식 은퇴(EOL)하면서 신규 클러스터나 마이그레이션 환경에서는 **Kubernetes Gateway API**를 표준 L7 라우팅 모델로 채택하는 흐름이 뚜렷해졌습니다. 기존 [Docker Swarm의 L4 Ingress Routing Mesh와 VIP/DNSRR](/posts/docker-swarm-overlay-ingress-routing-mesh-vip-dnsrr/)이 포트 단위로 트래픽을 전달한다면, Kubernetes Gateway API는 L7 HTTP 요청을 역할별로 분리된 세 리소스로 나누어 제어합니다.

- **인프라 제공자(`GatewayClass`)**: 어떤 컨트롤러 구현체가 게이트웨이를 관리할지 선언합니다. 예를 들어 Envoy Gateway는 `gateway.envoyproxy.io/gatewayclass-controller`를 지정합니다.
- **클러스터 운영자(`Gateway`)**: 리스너 포트·프로토콜, 허용할 라우트 네임스페이스(`allowedRoutes`), 데이터 플레인 노출 방식을 소유합니다.
- **애플리케이션 개발자(`HTTPRoute`)**: `parentRefs`로 운영자가 열어 둔 `Gateway`를 참조하고, 경로·헤더·가중치 같은 앱 라우팅 규칙만 선언합니다.

```mermaid
flowchart TD
    GC["GatewayClass: eg<br/>(인프라 제공자)"]
    GW["Gateway: eg-gateway<br/>(클러스터 운영자, HTTP 80)"]
    HR["HTTPRoute: demo-route<br/>(앱 개발자, 어노테이션 0개)"]
    V1["Service: backend-v1"]
    V2["Service: backend-v2"]

    GC -->|"컨트롤러 지정"| GW
    GW -->|"allowedRoutes: Same"| HR
    HR -->|"경로·가중치 80%"| V1
    HR -->|"헤더·가중치 20%"| V2
```

이 구조 덕분에 클러스터 운영자가 게이트웨이의 노출 타입이나 리스너 정책을 조정해도, 애플리케이션 팀이 관리하는 `HTTPRoute` 매니페스트는 영향을 받지 않습니다.

## Envoy Gateway 설치와 Gateway API CRD 확인

Gateway API는 Kubernetes 코어에 내장된 리소스가 아니라 CRD(Custom Resource Definition)로 설치합니다. Envoy Gateway Helm 차트를 배포하면 컨트롤 플레인과 함께 표준 Gateway API CRD 번들이 한 번에 설치됩니다.

```bash
helm upgrade --install eg oci://docker.io/envoyproxy/gateway-helm \
  --kube-context kind-k8s-lab \
  -n envoy-gateway-system \
  --create-namespace \
  --wait \
  --timeout 180s

kubectl --context kind-k8s-lab get crd | grep gateway.networking.k8s.io
```

설치 직후 `gateway.networking.k8s.io` API 그룹을 조회하면 번들 `v1.6.1` 기준 10개 CRD가 등록되어 있습니다.

```text
backendtlspolicies.gateway.networking.k8s.io          Namespaced   v1(storage),v1alpha3
gatewayclasses.gateway.networking.k8s.io              Cluster      v1(storage),v1beta1
gateways.gateway.networking.k8s.io                    Namespaced   v1(storage),v1beta1
grpcroutes.gateway.networking.k8s.io                  Namespaced   v1(storage)
httproutes.gateway.networking.k8s.io                  Namespaced   v1(storage),v1beta1
listenersets.gateway.networking.k8s.io                Namespaced   v1(storage)
referencegrants.gateway.networking.k8s.io             Namespaced   v1,v1beta1(storage)
tcproutes.gateway.networking.k8s.io                   Namespaced   v1(storage),v1alpha2
tlsroutes.gateway.networking.k8s.io                   Namespaced   v1(storage),v1alpha2,v1alpha3
udproutes.gateway.networking.k8s.io                   Namespaced   v1(storage),v1alpha2
```

라우팅 결과를 명확히 구분하기 위해 `lab-d4-gateway` 네임스페이스에 `nginx:1.27-alpine` 기반 백엔드 두 개(`backend-v1`, `backend-v2`)를 준비합니다. 각 백엔드는 어떤 경로로 요청이 들어오든 평문 `version=v1` 또는 `version=v2`를 반환하도록 ConfigMap을 마운트합니다.

```yaml
# 01-backends.yaml (발췌: backend-v1 기준, backend-v2는 version=v2로 동일 구조)
apiVersion: v1
kind: Namespace
metadata:
  name: lab-d4-gateway
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: backend-v1-conf
  namespace: lab-d4-gateway
data:
  default.conf: |
    server {
      listen 80;
      location / {
        default_type text/plain;
        return 200 "version=v1\n";
      }
    }
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: backend-v1
  namespace: lab-d4-gateway
spec:
  replicas: 1
  selector:
    matchLabels:
      app: backend
      version: v1
  template:
    metadata:
      labels:
        app: backend
        version: v1
    spec:
      containers:
        - name: nginx
          image: nginx:1.27-alpine
          ports:
            - containerPort: 80
          volumeMounts:
            - name: conf
              mountPath: /etc/nginx/conf.d/default.conf
              subPath: default.conf
      volumes:
        - name: conf
          configMap:
            name: backend-v1-conf
---
apiVersion: v1
kind: Service
metadata:
  name: backend-v1
  namespace: lab-d4-gateway
spec:
  type: ClusterIP
  selector:
    app: backend
    version: v1
  ports:
    - name: http
      port: 80
      targetPort: 80
```

`backend-v2-conf`, `Deployment/backend-v2`, `Service/backend-v2`도 같은 형식으로 배포한 뒤 롤아웃 완료를 확인합니다.

## 로컬 kind 환경의 LoadBalancer Pending 함정과 EnvoyProxy 해결

클라우드 관리형 클러스터에서는 `GatewayClass`와 `Gateway`만 배포하면 클라우드 로드밸런서가 외부 IP를 자동 할당합니다. 하지만 클라우드 LB나 MetalLB가 없는 로컬 `kind` 클러스터에서 기본 `Gateway`를 적용하면 예상과 다른 상태를 마주합니다.

Envoy Gateway는 기본값으로 데이터 플레인 Envoy Service를 `type: LoadBalancer`로 생성합니다. `kind`에서는 이 Service의 `EXTERNAL-IP`가 `<pending>` 상태로 남기 때문에, Envoy 프록시 Pod(`2/2 Running`)와 `http` 리스너(`Programmed=True`)가 정상 기동해도 `Gateway` 최상위 상태는 `PROGRAMMED=False`(`reason: AddressNotAssigned`, `No addresses have been assigned to the Gateway`)에 머뭅니다.

이 문제는 Envoy Gateway가 제공하는 `EnvoyProxy` 커스텀 리소스로 데이터 플레인 Service 타입을 `ClusterIP`로 지정하고, `Gateway.spec.infrastructure.parametersRef`로 연결하면 즉시 해결됩니다.

```yaml
# 02-gateway.yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: EnvoyProxy
metadata:
  name: kind-clusterip-proxy
  namespace: lab-d4-gateway
spec:
  provider:
    type: Kubernetes
    kubernetes:
      envoyService:
        type: ClusterIP
---
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  name: eg
spec:
  controllerName: gateway.envoyproxy.io/gatewayclass-controller
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: eg-gateway
  namespace: lab-d4-gateway
spec:
  gatewayClassName: eg
  infrastructure:
    parametersRef:
      group: gateway.envoyproxy.io
      kind: EnvoyProxy
      name: kind-clusterip-proxy
  listeners:
    - name: http
      protocol: HTTP
      port: 80
      allowedRoutes:
        namespaces:
          from: Same
```

매니페스트를 적용하고 `Gateway` 상태를 기다리면 바로 `ClusterIP` 주소가 할당되며 `PROGRAMMED=True`로 전환됩니다.

```bash
kubectl --context kind-k8s-lab apply -f 02-gateway.yaml
kubectl --context kind-k8s-lab -n lab-d4-gateway wait gateway/eg-gateway \
  --for=condition=Programmed=True --timeout=60s
kubectl --context kind-k8s-lab -n lab-d4-gateway get gateway
```

```text
NAME         CLASS   ADDRESS        PROGRAMMED   AGE
eg-gateway   eg      10.96.52.222   True         2m20s
```

주목할 점은 데이터 플레인 노출 방식을 `LoadBalancer`에서 `ClusterIP`로 변경하는 전 과정이 인프라 계층(`EnvoyProxy`와 `Gateway`) 안에서 끝났다는 것입니다. 이어서 작성할 `HTTPRoute`는 인프라가 클라우드 LB인지 로컬 `ClusterIP`인지 전혀 알 필요가 없습니다.

## 벤더 어노테이션 없는 표준 HTTPRoute 3종 라우팅 검증

이제 애플리케이션 개발자 관점에서 `HTTPRoute`를 작성합니다. `metadata.annotations`에 벤더 전용 어노테이션을 하나도 넣지 않고, `gateway.networking.k8s.io/v1` 표준 필드만으로 경로 기반·헤더 기반·가중치 80/20 카나리 규칙을 한 파일에 선언합니다.

```yaml
# 03-httproute.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: demo-route
  namespace: lab-d4-gateway
spec:
  parentRefs:
    - name: eg-gateway
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /v1
      backendRefs:
        - name: backend-v1
          port: 80
    - matches:
        - path:
            type: PathPrefix
            value: /v2
      backendRefs:
        - name: backend-v2
          port: 80
    - matches:
        - path:
            type: PathPrefix
            value: /canary
          headers:
            - type: Exact
              name: X-Canary
              value: "true"
      backendRefs:
        - name: backend-v2
          port: 80
    - matches:
        - path:
            type: PathPrefix
            value: /canary
      backendRefs:
        - name: backend-v1
          port: 80
          weight: 80
        - name: backend-v2
          port: 80
          weight: 20
```

`HTTPRoute`를 적용하면 `status.parents`에 `Accepted=True`, `ResolvedRefs=True`가 기록되고, `Gateway/eg-gateway`의 `attachedRoutes`도 `1`로 갱신됩니다. 요청이 들어왔을 때 Envoy가 규칙을 평가하는 흐름은 다음과 같습니다.

```mermaid
flowchart TD
    REQ["HTTP 요청<br/>(eg-gateway:80)"]
    P1["/v1 또는 /v2"]
    HDR["/canary +<br/>X-Canary: true"]
    WGT["/canary<br/>(기본 가중치)"]
    V1["backend-v1"]
    V2["backend-v2"]

    REQ --> P1
    REQ --> HDR
    REQ --> WGT
    P1 -->|"/v1"| V1
    P1 -->|"/v2"| V2
    HDR -->|"100% 분기"| V2
    WGT -->|"weight: 80"| V1
    WGT -->|"weight: 20"| V2
```

Gateway API 스펙은 더 구체적인 매칭 조건에 높은 우선순위를 부여합니다. 따라서 같은 `/canary` 경로라도 `X-Canary: true` 헤더를 포함한 요청은 세 번째 규칙이 먼저 선택되어 `backend-v2`로 100% 전달되고, 헤더가 없는 일반 `/canary` 요청만 네 번째 규칙의 80/20 가중치 분기를 탑니다.

Envoy Gateway가 `envoy-gateway-system` 네임스페이스에 생성한 데이터 플레인 Service로 포트 포워딩을 연결해 세 가지 라우팅을 순서대로 확인합니다.

```bash
ENVOY_SVC=$(kubectl --context kind-k8s-lab -n envoy-gateway-system get svc \
  -l gateway.envoyproxy.io/owning-gateway-name=eg-gateway,gateway.envoyproxy.io/owning-gateway-namespace=lab-d4-gateway \
  -o jsonpath='{.items[0].metadata.name}')

kubectl --context kind-k8s-lab -n envoy-gateway-system port-forward "svc/${ENVOY_SVC}" 18882:80 &
PF_PID=$!

curl -sS -w " [HTTP %{http_code}]\n" http://127.0.0.1:18882/v1
curl -sS -w " [HTTP %{http_code}]\n" http://127.0.0.1:18882/v2
curl -sS -w " [HTTP %{http_code}]\n" http://127.0.0.1:18882/unknown

for i in $(seq 1 10); do
  curl -sS -H "X-Canary: true" http://127.0.0.1:18882/canary
done | sort | uniq -c

for i in $(seq 1 100); do
  curl -sS http://127.0.0.1:18882/canary
done | sort | uniq -c

kill "$PF_PID"
```

실제 두 차례 반복 측정한 결과는 아래와 같습니다.

```text
=== 1. Path-based routing (/v1, /v2, /unknown) ===
GET /v1 -> version=v1  [HTTP 200]
GET /v2 -> version=v2  [HTTP 200]
GET /unknown ->  [HTTP 404]

=== 1b. Path-based consistency (5x each) ===
/v1 (5x):
   5 version=v1
/v2 (5x):
   5 version=v2

=== 2. Header-based routing (/canary + X-Canary: true, 10x) ===
  10 version=v2

=== 3. Weighted canary routing (/canary without header, 100x) ===
# 1차 실행
  80 version=v1
  20 version=v2
# 2차 실행
  81 version=v1
  19 version=v2
```

벤더 어노테이션을 전혀 쓰지 않은 `HTTPRoute` 하나만으로 `/v1`·`/v2` 경로 분기(각 5/5), 미매칭 경로 `/unknown`의 `404` 차단, `X-Canary: true` 헤더의 10/10 `v2` 고정, 그리고 일반 `/canary` 100회 요청의 `80:20`(1차) 및 `81:19`(2차) 가중치 분기가 기대대로 동작했습니다.

## Ingress와 Gateway API 비교 및 도입 기준

기존 `Ingress`와 `Gateway API`의 구조적 차이를 실무 선택 기준으로 정리하면 다음과 같습니다.

| 비교 항목 | Kubernetes Ingress | Kubernetes Gateway API |
| :--- | :--- | :--- |
| **역할·권한 분리** | 단일 `Ingress` 객체에 인프라·앱 설정 혼재 | `GatewayClass` / `Gateway` / `HTTPRoute` 3계층 분리 |
| **고급 라우팅(헤더·가중치)** | 벤더 전용 어노테이션 의존(비표준) | 표준 스펙(`headers`, `weight`, `filters`)으로 선언 |
| **프로토콜 범위** | HTTP/HTTPS 중심 | HTTP, gRPC, TLS, TCP, UDP 확장 리소스 지원 |
| **컨트롤러 이식성** | 컨트롤러 교체 시 어노테이션 재작성 필요 | 표준 `HTTPRoute` 유지, `GatewayClass`만 교체 |
| **크로스 네임스페이스 보안** | 컨트롤러별 설정 또는 제한적 | `allowedRoutes` + `ReferenceGrant`로 명시적 허용 |
| **2026년 생태계 상태** | 커뮤니티 `ingress-nginx` 2026년 3월 EOL | SIG-Network 표준, Envoy Gateway·Cilium·Istio 등 지원 |

그렇다고 모든 클러스터가 당장 오늘 Gateway API로 전환해야 하는 것은 아닙니다. 이미 `ingress-nginx`가 아닌 유지보수 중인 Ingress 컨트롤러(Traefik, HAProxy 등)로 단순한 호스트·경로 매칭만 운영 중이고 팀 규모가 작아 역할 분리 요구가 없다면, CRD 추가와 마이그레이션 비용을 서둘러 감수할 필요는 없습니다. 반면 커뮤니티 `ingress-nginx`를 운영 중이라면 2026년 3월 이후 보안 패치가 중단되었으므로 전환 일정을 잡아야 하며, 신규 클러스터라면 처음부터 Gateway API로 표준화하는 편이 추후 비용이 적습니다.

> 이번 검증은 단일 네임스페이스(`allowedRoutes.namespaces.from: Same`) 내 HTTP(80) 리스너와 로컬 `kind` `ClusterIP` + `port-forward` 경로만 다루었습니다. TLS 종료(HTTPS 443 + `Secret`), 다른 네임스페이스 백엔드 참조(`ReferenceGrant`), 클라우드 `LoadBalancer`/MetalLB 연동, `URLRewrite`·`RequestHeaderModifier` 필터는 별도 환경에서 추가 검증이 필요합니다.
{: .prompt-info }

## 운영 주의사항과 점검 체크리스트

로컬 검증 구성을 그대로 운영 클러스터에 올릴 때는 두 가지 경계를 먼저 분리해야 합니다.

> 주의: 로컬 `kind`용으로 추가한 `EnvoyProxy(type: ClusterIP)`와 `Gateway.spec.infrastructure.parametersRef`를 클라우드 운영 환경에 그대로 배포하면 외부 로드밸런서 IP가 할당되지 않습니다. 운영 환경에서는 `parametersRef`를 제거해 기본 `LoadBalancer`를 사용하거나, 클라우드 LB 전용 어노테이션을 담은 별도 `EnvoyProxy` 리소스로 분리해야 합니다.
{: .prompt-warning }

실무 클러스터에 Gateway API를 도입하기 전 아래 항목을 점검하면 시행착오를 줄일 수 있습니다.

1. **CRD 버전과 컨트롤러 호환성 확인**: 클러스터에 이미 다른 도구(Istio, Cilium 등)가 설치한 Gateway API CRD가 있다면 버전 충돌 여부를 먼저 확인합니다.
2. **`Gateway`와 `HTTPRoute` 상태 조건 모니터링**: 리소스가 적용되었더라도 `Gateway`의 `Programmed=True`와 `HTTPRoute`의 `Accepted=True`, `ResolvedRefs=True`를 모두 확인해야 실제 트래픽이 전달됩니다.
3. **네임스페이스 경계 정책 명시**: 기본값 `allowedRoutes.namespaces.from: Same`을 유지하고, 다른 네임스페이스의 `Service`를 참조해야 할 때만 대상 네임스페이스에 `ReferenceGrant`를 최소 범위로 허용합니다.
4. **카나리 규칙 순서와 우선순위 검증**: 헤더·쿼리 매칭과 가중치 분기를 같은 경로에 섞어 쓸 때는 `curl`로 헤더 유무에 따른 응답 분포를 배포 파이프라인에서 자동 검증합니다.

{% linkpreview "https://gateway-api.sigs.k8s.io/" %}
{% linkpreview "https://kubernetes.io/docs/concepts/services-networking/gateway/" %}
{% linkpreview "https://gateway.envoyproxy.io/" %}
