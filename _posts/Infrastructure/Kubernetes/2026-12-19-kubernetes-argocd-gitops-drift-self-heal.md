---
title: "Argo CD로 구성하는 Kubernetes GitOps 배포와 Drift 자동 복구"
description: "kubectl apply 수동 배포의 환경 드리프트 문제를 정리하고, kind 클러스터에 Argo CD를 설치해 Application 동기화와 kubectl scale 드리프트의 selfHeal 자동 복구를 실측합니다."
date: 2026-12-19 09:00:00 +0900
tags: [kubernetes, ci-cd, git, automation]
alt_url: /en/posts/kubernetes-argocd-gitops-drift-self-heal/
mermaid: true
---

> CI 파이프라인이나 운영자가 터미널에서 `kubectl apply`로 클러스터를 직접 변경하는 Push 방식은 긴급 수정(`kubectl edit`·`kubectl scale`)이 한 번만 들어가도 Git 저장소와 실제 클러스터 상태가 영구히 어긋나는 **드리프트(Drift)**를 만듭니다. Pull 기반 GitOps 컨트롤러인 **Argo CD**를 `kind` 3노드 클러스터에 설치해 실제 `Application` 동기화와 수동 드리프트의 `selfHeal` 자동 복구까지 직접 검증했습니다.

> 본 글의 설치, CRD 조회, `Application` 동기화 및 `selfHeal` 드리프트 복구는 `kind v0.33.0`, `Kubernetes v1.37.0` (`containerd://2.3.4`), `Helm v4.3.2`, `argo/argo-cd` 차트 `10.20.12`(app `v3.6.6`) 환경에서 확인했습니다.
{: .prompt-info }

## Push 배포의 한계와 Pull 기반 GitOps 구조

전통적인 CI/CD(GitHub Actions, Jenkins) 파이프라인 마지막 단계에서 `kubectl apply`나 `helm upgrade`를 호출하는 **Push 배포**는 규모가 커질수록 세 가지 구조적 한계에 부딪힙니다.

1. **클러스터 관리자 자격 증명 노출**: 외부 CI 러너가 클러스터 API 서버에 쓰기 요청을 보내야 하므로 `kubeconfig`나 높은 권한의 서비스 계정 토큰을 CI 시크릿에 보관해야 합니다. CI 러너가 침해되면 운영 클러스터 전체가 노출됩니다.
2. **배포 이후 드리프트(Configuration Drift) 감지 불가**: 배포가 성공으로 끝난 뒤 누군가 장애 대응 중 터미널에서 `kubectl scale`이나 `kubectl edit`으로 리소스를 수동 수정해도 CI 파이프라인은 이를 전혀 알지 못합니다. Git 저장소는 이미 실제 운영 상태와 다른 낡은 문서로 변합니다.
3. **감사 추적(Audit Trail) 단절**: 언제, 누가, 왜 특정 `ConfigMap`이나 복제본 수를 바꿨는지 Git 커밋 이력만으로 재구성할 수 없어 동일 장애가 반복됩니다.

**Argo CD**는 이 방향을 뒤집어 클러스터 내부에서 동작하는 **Pull 기반 조정(Reconciliation) 컨트롤러**입니다. Git 저장소에 선언된 목표 상태(Desired State)를 주기적으로 읽어 와 Kubernetes API 서버의 현재 상태(Live State)와 대조하고, 차이가 감지되면 `OutOfSync`로 표시하거나 정책에 따라 자동으로 원래 상태로 되돌립니다.

```mermaid
flowchart TD
    Git["Git 저장소<br/>(Kustomize / Helm / 순수 YAML)"] -->|"1. Pull & 렌더링"| Repo["argocd-repo-server"]
    Repo -->|"2. Desired State 전달"| Ctrl["argocd-application-controller"]
    Ctrl <-->|"3. Live State 대조 (Diff)"| API["Kubernetes API Server"]
    Ctrl -->|"4. OutOfSync 감지 시 자동 동기화<br/>(prune + selfHeal)"| API
    UI["argocd-server (UI / CLI / gRPC)"] --- Ctrl
```

## kind 3노드 클러스터에 Argo CD 경량 설치와 CRD 확인

로컬 `kind` 클러스터에서는 고가용성 Redis·Dex(OIDC)·Notifications·ApplicationSet 컨트롤러를 끄고 핵심 4개 컴포넌트만 경량 설치하면 빠르게 기동됩니다. `argo/argo-cd` 차트(`10.20.12`)에서는 `applicationSet`에 `enabled` 키가 없으므로 **`applicationSet.replicas=0`**으로 비활성화해야 의도대로 Pod가 뜨지 않습니다.

```bash
helm repo add argo https://argoproj.github.io/argo-helm
helm repo update

helm upgrade --install argocd argo/argo-cd \
  --namespace argocd --create-namespace \
  --set applicationSet.replicas=0 \
  --set dex.enabled=false \
  --set notifications.enabled=false \
  --set redis-ha.enabled=false \
  --wait --timeout 5m

kubectl get pods -n argocd
kubectl get crd | grep argoproj.io
```

```text
NAME                                 READY   STATUS    RESTARTS   AGE
argocd-application-controller-0      1/1     Running   0          108s
argocd-redis-864694766-s866m         1/1     Running   0          108s
argocd-repo-server-7fbcfbc7b-jldbg   1/1     Running   0          108s
argocd-server-6448f47c96-fdc7d       1/1     Running   0          108s

applications.argoproj.io                    Namespaced   v1alpha1(storage)   2026-12-19T08:14:41Z
applicationsets.argoproj.io                 Namespaced   v1alpha1(storage)   2026-12-19T08:14:41Z
appprojects.argoproj.io                     Namespaced   v1alpha1(storage)   2026-12-19T08:14:41Z
```

핵심 컴포넌트와 CRD의 역할은 명확히 분리됩니다.

- `argocd-repo-server`: Git 저장소를 클론하고 [Kubernetes Helm과 Kustomize 매니페스트 관리 비교와 선택 기준](/posts/kubernetes-helm-vs-kustomize-manifest-management/)에서 다룬 Kustomize 오버레이나 Helm 차트를 순수 Kubernetes YAML로 렌더링합니다.
- `argocd-application-controller`: 렌더링된 목표 상태와 클러스터 Live State를 비교하고 실제 동기화(Sync)를 수행합니다.
- `argocd-server`: 웹 UI, REST/gRPC API, `argocd` CLI 요청을 처리합니다.
- `argocd-redis`: 저장소 렌더링 결과와 애플리케이션 상태 캐시를 저장해 API 서버 부하를 줄입니다.

## Application 동기화와 kubectl scale 드리프트 selfHeal 실측

실제 드리프트 감지와 자동 복구 동작을 검증하기 위해 Argo CD 공식 예제 저장소(`argoproj/argocd-example-apps`, `guestbook` 경로)를 바라보는 `Application`을 `prune: true`, `selfHeal: true` 정책으로 배포했습니다.

```yaml
# guestbook-app.yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: guestbook
  namespace: argocd
  finalizers:
    - resources-finalizer.argocd.argoproj.io
spec:
  project: default
  source:
    repoURL: https://github.com/argoproj/argocd-example-apps.git
    targetRevision: HEAD
    path: guestbook
  destination:
    server: https://kubernetes.default.svc
    namespace: lab-kn5-guestbook
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - CreateNamespace=true
```

> **`resources-finalizer.argocd.argoproj.io` 주의**: `metadata.finalizers`에 이 항목을 넣으면 `Application` 오브젝트를 삭제할 때 Argo CD가 클러스터에 배포해 둔 `Deployment`·`Service` 등 하위 리소스까지 **연쇄 삭제(Cascade Delete)**합니다. 실습 정리에는 편리하지만, 운영 클러스터에서 실수로 `kubectl delete app`을 실행하면 운영 워크로드가 통째로 지워질 수 있으므로 권한 통제가 필수입니다.
{: .prompt-warning }

먼저 `Application`을 적용하고 초기 동기화 완료(`Synced` / `Healthy`)를 확인했습니다.

```bash
kubectl apply -f guestbook-app.yaml
kubectl get app guestbook -n argocd
kubectl get deploy,svc,pods -n lab-kn5-guestbook
```

```text
NAME        SYNC STATUS   HEALTH STATUS
guestbook   Synced        Healthy

NAME                           READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/guestbook-ui   1/1     1            1           25s

NAME                   TYPE        CLUSTER-IP     EXTERNAL-IP   PORT(S)   AGE
service/guestbook-ui   ClusterIP   10.96.185.72   <none>        80/TCP    25s

NAME                                READY   STATUS    RESTARTS   AGE
pod/guestbook-ui-6d476cf4df-xb2lq   1/1     Running   0          25s
```

이제 누군가 터미널에서 수동으로 복제본을 3개로 늘려 **드리프트를 주입**해 보겠습니다.

```bash
kubectl scale deployment guestbook-ui -n lab-kn5-guestbook --replicas=3
kubectl get deploy guestbook-ui -n lab-kn5-guestbook

# 약 4~5초 뒤 selfHeal 복구 결과와 이벤트 확인
sleep 5
kubectl get deploy guestbook-ui -n lab-kn5-guestbook
kubectl get app guestbook -n argocd
kubectl get events -n argocd --field-selector involvedObject.name=guestbook --sort-by='.lastTimestamp'
```

```text
deployment.apps/guestbook-ui scaled
NAME           READY   UP-TO-DATE   AVAILABLE   AGE
guestbook-ui   1/3     3            1           25s

# 약 4초 후 selfHeal 자동 원복 직후
NAME           READY   UP-TO-DATE   AVAILABLE   AGE
guestbook-ui   1/1     1            1           30s

NAME        SYNC STATUS   HEALTH STATUS
guestbook   Synced        Healthy

LAST SEEN   TYPE     REASON               OBJECT                  MESSAGE
5s          Normal   OperationStarted     application/guestbook   Initiated automated sync to '8088f4c0d970abb09e250248cc97e35623447cb5'
5s          Normal   ResourceUpdated      application/guestbook   Updated sync status: Synced -> OutOfSync
5s          Normal   ResourceUpdated      application/guestbook   Updated health status: Healthy -> Progressing (Caused by apps/Deployment:lab-kn5-guestbook/guestbook-ui)
5s          Normal   OperationCompleted   application/guestbook   Partial sync operation to 8088f4c0d970abb09e250248cc97e35623447cb5 succeeded
5s          Normal   ResourceUpdated      application/guestbook   Updated sync status: OutOfSync -> Synced
5s          Normal   ResourceUpdated      application/guestbook   Updated health status: Progressing -> Healthy
```

`kubectl scale --replicas=3`으로 복제본을 늘리자마자 `argocd-application-controller`가 Kubernetes Watch 이벤트로 `Synced -> OutOfSync`를 감지했고, 수 초 만에 자동 동기화를 수행해 `guestbook-ui`를 Git에 선언된 `1/1` 상태로 원복했습니다.

`syncPolicy.automated`의 두 옵션은 역할과 위험 요소가 다릅니다.

| 옵션 | 기본값 | 동작 방식 | 주의할 점 |
| :--- | :---: | :--- | :--- |
| `prune: true` | `false` | Git에서 삭제된 리소스를 클러스터에서도 자동 삭제 | PVC·DB 리소스 실수 삭제 방지를 위해 `argocd.argoproj.io/sync-options: Prune=false` 어노테이션 보호 권장 |
| `selfHeal: true` | `false` | 누군가 `kubectl edit`/`scale`로 수동 변경하면 Git 상태로 즉시 자동 원복 | HPA가 관리하는 `replicas`와 충돌하지 않도록 Git 매니페스트에서 `spec.replicas` 생략 필수 |

## App-of-Apps vs ApplicationSet과 도입 경계

관리할 마이크로서비스와 클러스터가 10개 이상으로 늘어나면 `Application` YAML을 수동으로 하나씩 관리하기 번거로워집니다.

- **App-of-Apps 패턴**: 루트 `Application` 하나가 다른 `Application` YAML들이 들어 있는 Git 폴더를 바라보게 구성합니다. 단순하고 직관적이지만 환경·클러스터 조합이 많아지면 중복 파일 수가 급증합니다.
- **ApplicationSet (`applicationsets.argoproj.io`)**: Git 디렉터리 구조(`git` generator)나 클러스터 라벨(`clusters` generator)을 스캔해 여러 `Application`을 템플릿으로 자동 생성합니다. 멀티 클러스터·멀티 환경 운영에서는 `ApplicationSet`이 표준입니다(로컬 경량 설치에서 끈 `applicationSet.replicas`를 `1` 이상으로 켜서 사용합니다).

반대로 **Argo CD 도입이 과도할 수 있는 경우**도 있습니다. 단일 개발 클러스터에 1~2개 토이 서비스만 운영하거나, 매니페스트 변경 빈도가 월 1회 미만이라면 Argo CD 컨트롤 플레인(컨트롤러·Redis·repo-server)을 상시 띄우고 업그레이드하는 운영 비용이 이득보다 클 수 있습니다. 팀 단위 협업, 멀티 환경 승격(dev → stage → prod), 감사 추적 요구가 생기는 시점에 도입하는 편이 현실적입니다.

## 운영 함정과 보안 체크리스트

- **앱 코드 저장소와 매니페스트 저장소 분리**: 소스 코드 레포와 배포 매니페스트 레포를 분리해야 CI가 이미지 태그만 커밋할 때 무한 빌드 루프를 막고, 인프라 변경 승인 권한(`CODEOWNERS`)을 별도로 통제할 수 있습니다.
- **Git에 평문 Secret 커밋 금지**: GitOps 저장소에는 평문 `Secret`을 넣지 않고 External Secrets Operator(ESO)나 Sealed Secrets로 외부 참조·암호화 객체만 선언합니다.
- **HPA·Mutating Webhook과의 `ignoreDifferences` 설정**: 방금 실측했듯 `selfHeal: true`가 켜져 있으면 HPA가 늘린 `replicas`도 드리프트로 간주해 되돌릴 수 있습니다. HPA 대상 `Deployment`에서는 `spec.replicas`를 매니페스트에서 제거하거나 `spec.ignoreDifferences`로 예외 경로를 명시합니다([Kubernetes HPA 오토스케일링과 PDB 무중단 가용성 설정](/posts/kubernetes-hpa-autoscaling-and-pdb-availability/) 참고).
- **AppProject로 테넌트 격리**: 운영 환경에서는 기본 `default` 프로젝트 대신 팀별 `AppProject`를 만들어 허용된 `sourceRepos`와 `destinations`(네임스페이스)를 엄격히 제한합니다.

## 참고 자료

{% linkpreview "https://argo-cd.readthedocs.io/en/stable/operator-manual/architecture/" %}

{% linkpreview "https://argo-cd.readthedocs.io/en/stable/user-guide/auto_sync/" %}

{% linkpreview "https://argo-cd.readthedocs.io/en/stable/user-guide/application-set/" %}
