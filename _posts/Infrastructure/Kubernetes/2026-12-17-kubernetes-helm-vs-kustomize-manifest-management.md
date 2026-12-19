---
title: "Kubernetes Helm과 Kustomize 매니페스트 관리 비교와 선택 기준"
description: "환경별 Kubernetes YAML 중복을 해결하는 Helm v4 템플릿 패키징과 Kustomize v5.8 오버레이 패치 방식을 kind 3노드 클러스터에서 실측 비교하고 선택 기준을 정리합니다."
date: 2026-12-17 09:00:00 +0900
tags: [kubernetes, configuration, ci-cd, automation]
alt_url: /en/posts/kubernetes-helm-vs-kustomize-manifest-management/
mermaid: true
---

> 개발(`dev`)·스테이징(`stage`)·운영(`prod`) 환경마다 `Deployment`와 `Service` YAML을 복사해 관리하면 이미지 태그나 복제본 수 하나를 고칠 때마다 환경 간 설정이 어긋납니다. **Helm v4**의 템플릿·릴리스 관리와 **Kustomize v5.8**의 선언적 오버레이 패치 방식을 `kind` 3노드 클러스터에서 직접 비교하고, 팀과 워크로드에 맞는 선택 기준을 정리했습니다.

> 본 글의 명령과 출력은 `kind v0.33.0`, `Kubernetes v1.37.0` (`containerd://2.3.4`), `kubectl v1.36.1` (`Kustomize v5.8.1`), `Helm v4.3.2` 환경에서 확인했습니다.
{: .prompt-info }

## 순수 YAML 복사가 한계에 부딪히는 지점

[kind 로컬 클러스터로 확인하는 Kubernetes Pod·ReplicaSet·Deployment 동작](/posts/kubernetes-kind-pod-replicaset-deployment-basics/)처럼 학습이나 소규모 실험 단계에서는 `kubectl apply -f deployment.yaml`만으로 충분합니다. 하지만 서비스가 여러 환경으로 늘어나면 순수 YAML 복사 방식은 빠르게 관리 한계에 닿습니다.

- 환경별로 다른 값(`replicas`, `image tag`, `resources`, `ConfigMap`) 외에 동일한 구조의 대부분이 폴더마다 중복 저장됩니다.
- 운영 환경에만 적용한 보안 설정(`securityContext`)이나 `readinessProbe` 튜닝이 개발·스테이징 매니페스트에 누락되면서 **환경 드리프트(Configuration Drift)**가 누적됩니다.
- 배포가 실패했을 때 `Deployment`, `Service`, `ConfigMap`, `HTTPRoute`를 이전 배포 세트로 묶어서 되돌리거나, 서드파티 오픈소스(Envoy Gateway, Argo CD, Prometheus)를 버전 단위로 업그레이드하기 어렵습니다.

Kubernetes 생태계는 이 문제를 서로 다른 두 가지 철학으로 해결합니다. **Helm**은 Go 템플릿과 `values.yaml`로 매니페스트를 차트(Chart) 패키지로 묶어 클러스터 내부에 릴리스 이력을 관리하고, **Kustomize**는 템플릿 문법 없이 유효한 순수 YAML(`base`) 위에 환경별 변경분(`overlays`)만 선언적으로 패치합니다.

```mermaid
flowchart TD
    subgraph Kustomize["Kustomize (템플릿 없는 오버레이 패치)"]
        KB["kustomize/base/deployment.yaml<br/>(유효한 순수 YAML)"] --> KO["kustomize/overlays/prod/kustomization.yaml<br/>(namePrefix · replicas · images 패치)"]
        KO --> KA["kubectl apply -k kustomize/overlays/prod"]
    end
    subgraph Helm["Helm (패키지 · 템플릿 · 릴리스 이력)"]
        HC["templates/*.yaml + values.yaml"] --> HR["helm upgrade --install<br/>(렌더링 + 클러스터 릴리스 저장)"]
        HR --> HHist["helm history / helm rollback"]
    end
```

## Kustomize 오버레이 패치와 kubectl apply -k 실측

Kustomize는 `kubectl`에 기본 내장(`kubectl kustomize`, `kubectl apply -k`)되어 있어 별도 CLI 설치 없이 바로 쓸 수 있습니다. `base/`에는 그대로 클러스터에 적용해도 유효한 순수 YAML을 두고, `overlays/prod/`에는 운영 환경에서만 바뀌는 속성만 선언합니다.

```yaml
# kustomize/base/deployment.yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
spec:
  replicas: 1
  selector:
    matchLabels:
      app: web
  template:
    metadata:
      labels:
        app: web
    spec:
      containers:
        - name: nginx
          image: nginx:1.27-alpine
          ports:
            - containerPort: 80
```

```yaml
# kustomize/base/kustomization.yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - deployment.yaml
```

```yaml
# kustomize/overlays/prod/kustomization.yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
namespace: lab-kn1-kust
namePrefix: prod-
resources:
  - ../../base
replicas:
  - name: web
    count: 3
images:
  - name: nginx
    newTag: 1.30-alpine
```

먼저 `kubectl kustomize`로 렌더링된 결과를 검증한 뒤 `kubectl apply -k`로 `kind` 클러스터에 적용했습니다.

```bash
kubectl create ns lab-kn1-kust
kubectl kustomize kustomize/overlays/prod | grep -E 'name:|namespace:|replicas:|image:'
kubectl apply -k kustomize/overlays/prod
kubectl -n lab-kn1-kust rollout status deploy/prod-web --timeout=60s
```

```text
  name: prod-web
  namespace: lab-kn1-kust
  replicas: 3
      - image: nginx:1.30-alpine
        name: nginx
deployment.apps/prod-web created
deployment "prod-web" successfully rolled out
```

`base/deployment.yaml`을 한 줄도 수정하지 않았는데도 `prod-web` 이름 접두사, `replicas: 3`, `nginx:1.30-alpine` 태그, 대상 네임스페이스가 정확히 치환되어 배포되었습니다. Go 템플릿 문법(`{{ ... }}`)이 없으므로 IDE의 YAML 스키마 검증과 PR 코드 리뷰에서 변경 의도를 바로 파악할 수 있습니다.

또한 `kustomization.yaml`의 `patches` 블록(Strategic Merge Patch 또는 JSON 6902 Patch)을 쓰면 `base`에 없는 사이드카 컨테이너, 어노테이션, `resources` 상한도 원본을 건드리지 않고 정교하게 덧씌울 수 있습니다.

## Helm v4 차트 업그레이드와 릴리스 롤백 실측

Helm은 매니페스트를 차트(Chart) 패키지로 묶고, 클러스터 내부(기본 `Secret` 리소스)에 **릴리스 리비전 이력**을 기록합니다. 로컬에서 `helm create`로 최소 차트를 만들고 Revision 1 설치 → Revision 2 업그레이드 → Revision 1 롤백까지 순서대로 확인했습니다.

```bash
helm create mychart
kubectl create ns lab-kn1-helm

# Revision 1: nginx:1.27-alpine, replicas=2 설치
helm upgrade --install demo-web ./mychart \
  -n lab-kn1-helm \
  --set replicaCount=2 --set image.repository=nginx --set image.tag=1.27-alpine \
  --wait --timeout 60s

# Revision 2: nginx:1.30-alpine, replicas=3 업그레이드
helm upgrade demo-web ./mychart \
  -n lab-kn1-helm \
  --set replicaCount=3 --set image.repository=nginx --set image.tag=1.30-alpine \
  --wait --timeout 60s

helm history demo-web -n lab-kn1-helm

# Revision 1로 롤백 -> Revision 3 생성
helm rollback demo-web 1 -n lab-kn1-helm --wait --timeout 60s
helm history demo-web -n lab-kn1-helm
```

```text
REVISION  UPDATED                   STATUS      CHART          APP VERSION  DESCRIPTION
1         Sat Dec 19 14:39:56 2026  superseded  mychart-0.1.0  1.16.0       Install complete
2         Sat Dec 19 14:40:02 2026  superseded  mychart-0.1.0  1.16.0       Upgrade complete
3         Sat Dec 19 14:40:05 2026  deployed    mychart-0.1.0  1.16.0       Rollback to 1
```

Helm의 강점은 `Deployment` 하나만이 아니라 차트에 포함된 `Service`, `ConfigMap`, `Ingress`/`HTTPRoute`, `ServiceAccount` 전체를 **하나의 릴리스 단위로 버전 관리하고 `helm rollback` 한 번으로 되돌릴 수 있다**는 점입니다. 또한 업그레이드 중 Pod가 Ready 상태에 도달하지 못할 때 자동으로 직전 리비전으로 원복하려면 Helm v4 표준 플래그인 `--rollback-on-failure`를 사용합니다.

> **Helm v4 플래그 변경 주의**: Helm v3에서 널리 쓰이던 `helm upgrade --atomic`은 Helm v4(`v4.3.2` 기준)에서 deprecated 경고를 출력합니다(`Flag --atomic has been deprecated, use --rollback-on-failure instead`). 신규 파이프라인에서는 `--rollback-on-failure`를 사용하는 편이 안전합니다.
{: .prompt-warning }

## Helm vs Kustomize 비교와 실무 선택 기준

두 도구는 배타적인 경쟁 관계가 아니라 강점이 뚜렷하게 갈립니다.

| 비교 항목 | Helm (v4) | Kustomize (v5.8) |
| :--- | :--- | :--- |
| **핵심 메커니즘** | Go 템플릿 렌더링 + `values.yaml` 주입 | 순수 YAML `base` + 선언적 `overlays` 패치 |
| **패키지 배포·생태계** | OCI/HTTP 차트 레지스트리, 서드파티 오픈소스 표준 | 패키지 저장소·릴리스 개념 없음 (Git 저장소 중심) |
| **릴리스 이력·롤백** | 클러스터 내 리비전 저장(`helm history`/`rollback`) | 없음 (Git 커밋 히스토리 + Argo CD/Flux로 관리) |
| **YAML 가독성·디버깅** | 조건문·들여쓰기(`nindent`)가 복잡해질수록 추적 어려움 | 모든 파일이 유효한 YAML이라 리뷰·검증 단순 |
| **업스트림 차트 미세 수정** | `values.yaml`에 노출되지 않은 필드는 차트 포크 필요 | `patches`(Strategic Merge / JSON 6902)로 임의 필드 수정 가능 |

실무에서 가장 자주 채택하는 선택 기준은 다음과 같습니다.

1. **서드파티 인프라 애드온(Prometheus, Envoy Gateway, Argo CD, cert-manager)**: 업스트림 공식 차트를 **Helm**으로 설치하고 버전별로 업그레이드합니다.
2. **사내 자체 백엔드/프론트엔드 마이크로서비스**: 환경별 차이가 `replicas`, `image`, `ConfigMap`, `resources` 수준이라면 **Kustomize**가 템플릿 유지보수 비용이 훨씬 적습니다.
3. **둘을 함께 쓰는 하이브리드 패턴**: 서드파티 Helm 차트를 `helm template`(또는 Kustomize의 `helmCharts` 기능)로 렌더링한 뒤, 차트가 `values.yaml`로 노출하지 않은 어노테이션이나 사이드카만 Kustomize 패치로 덧씌우는 방식이 GitOps 환경에서 널리 쓰입니다.

반대로 **도입을 피하거나 재고해야 하는 경우**도 분명합니다.

- 서비스가 1~2개뿐이고 환경도 단일 클러스터 하나뿐이라면, 자체 Helm 차트를 새로 설계하고 템플릿을 유지하는 비용이 순수 YAML보다 큽니다. 단순 `base/overlays` 구조의 Kustomize로 시작하는 편이 유지보수가 훨씬 가볍습니다.
- Helm 차트를 수십 개 사내 서비스에 공통 "우산(Umbrella) 차트"로 묶어 `if/else` 분기를 수백 줄씩 넣기 시작하면 YAML 가독성이 급격히 무너집니다. 템플릿 로직이 복잡해지면 차트를 쪼개거나 Kustomize 오버레이로 전환하는 편이 안전합니다.

## 운영 함정과 적용 체크리스트

- **Helm `values.yaml` 드리프트 방지**: CLI에서 `--set`으로 임시 오버라이드를 반복하면 실제 클러스터 상태가 Git의 `values.yaml`과 어긋납니다. 운영 변경은 반드시 Git에 커밋된 `-f values-prod.yaml` 파일로만 적용합니다.
- **Kustomize `configMapGenerator` 해시 접미사 활용**: ConfigMap 내용을 바꿀 때 `Deployment`가 자동으로 롤링 업데이트되도록 Kustomize의 `configMapGenerator`를 사용하면 해시 접미사가 자동 부착되어 재배포가 트리거됩니다.
- **렌더링 결과 사전 검증(`helm template` / `kubectl kustomize`)**: CI 파이프라인에서 `kubectl diff -k kustomize/overlays/prod` 또는 `helm diff upgrade`로 실제 클러스터 변경분을 PR 단계에서 먼저 검토합니다.
- **Helm 릴리스 Secret 용량·권한 관리**: Helm은 기본적으로 네임스페이스 안에 `sh.helm.release.v1.*` Secret을 생성하므로, RBAC에서 최소 권한을 설계할 때 배포 계정만 해당 Secret에 접근할 수 있게 제한합니다.

## 참고 자료

{% linkpreview "https://helm.sh/docs/topics/charts/" %}

{% linkpreview "https://kubernetes.io/docs/tasks/manage-kubernetes-objects/kustomization/" %}

{% linkpreview "https://kubectl.docs.kubernetes.io/references/kustomize/" %}
