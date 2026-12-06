---
title: "Kubernetes NetworkPolicy와 RBAC·SecurityContext 최소 권한 격리"
description: "기본 전체 허용 Kubernetes 클러스터에서 NetworkPolicy, RBAC, SecurityContext로 네트워크·API·런타임 권한을 격리하는 원리와 kind·Calico 실측 결과를 정리합니다."
date: 2026-09-13 09:00:00 +0900
tags: [kubernetes, security, networking, linux]
alt_url: /en/posts/kubernetes-networkpolicy-rbac-securitycontext-isolation/
mermaid: true
---

> 기본 상태의 Kubernetes 클러스터는 모든 Pod 간 네트워크 통신을 허용하고, 모든 Pod에 ServiceAccount 토큰을 자동 마운트하며, 별도 제약이 없으면 컨테이너를 root 권한으로 실행합니다. 이 글은 `NetworkPolicy`, RBAC, `SecurityContext` 세 계층으로 권한을 줄이는 구조와 `kind` + Calico 환경에서 직접 확인한 차단·허용 결과를 정리합니다.

> 본문의 모든 실습과 출력은 `kind` 2노드 로컬 클러스터(Kubernetes `v1.37.0`, `kubectl v1.36.1`, `containerd 2.3.4`, CNI `Calico v3.29.3`)의 격리 네임스페이스 `lab-d4-sec`에서 `nginx:1.27-alpine`과 `busybox:1.36` 이미지로 직접 실행해 확인했습니다. `Egress` 정책, Pod Security Admission(PSA), Kubernetes 1.36에서 GA가 된 User Namespaces(`hostUsers: false`)는 이번 실습에서 실행하지 않았으며 공식 문서 기준 개념과 참고 범위로 구분해 서술합니다.
{: .prompt-info }

## 기본 클러스터의 세 가지 보안 공백

단일 호스트 Docker 환경에서 컨테이너 이미지를 비루트 사용자로 바꾸는 방법은 [Docker 컨테이너 Non-root 사용자 격리와 Trivy 보안 스캔 적용](/posts/docker-security-non-root-trivy/)에서 다루었습니다. 하지만 워크로드가 Kubernetes 클러스터로 올라가면 컨테이너 프로세스 권한 외에 두 가지 경계가 더 생깁니다.

1. **Pod 간 평면 네트워크(Flat Network)**: `NetworkPolicy`가 없는 네임스페이스에서는 같은 클러스터의 어떤 Pod라도 다른 Pod의 서비스 포트에 직접 접근할 수 있습니다. 웹 프론트엔드나 보조 배치 Pod가 침해되면 내부 DB나 관리 API로 곧장 횡적 이동(Lateral Movement)이 가능합니다.
2. **자동 마운트되는 API 토큰과 과도한 RBAC**: Kubernetes는 별도 설정이 없으면 모든 Pod의 `/var/run/secrets/kubernetes.io/serviceaccount/token`에 API 서버 인증 토큰을 자동으로 마운트합니다. 이 계정에 넓은 `Role`이나 `ClusterRole`이 묶여 있으면 Pod 내부에서 `Secret`을 읽거나 다른 Pod를 삭제할 수 있습니다.
3. **제한 없는 컨테이너 런타임 권한**: 이미지에 `USER` 지시가 없거나 `SecurityContext`로 막지 않으면 컨테이너가 UID 0(`root`)과 기본 Linux Capabilities를 가진 채 루트 파일시스템에 자유롭게 쓸 수 있습니다.

이 세 공백은 서로 다른 계층에서 동작하므로 한 가지 설정만으로 대체할 수 없습니다. 각 계층의 역할과 강제 주체를 먼저 정리하면 다음과 같습니다.

| 격리 계층 | 핵심 리소스·설정 | 강제 주체 | 방어하는 위험 | 설정 누락 시 기본 동작 |
| :--- | :--- | :--- | :--- | :--- |
| **네트워크** | `NetworkPolicy` | CNI 플러그인 (Calico, Cilium 등) | 비인가 Pod의 내부 서비스·DB 접근 | 모든 Pod 간 Ingress/Egress 전체 허용 |
| **API 권한** | `ServiceAccount`, `Role`, `RoleBinding`, `automountServiceAccountToken` | `kube-apiserver` | 탈취된 Pod의 클러스터 리소스 조회·변조 | 기본 토큰 자동 마운트 (권한은 명시적 부여 전까지 거부) |
| **런타임·커널** | `Pod`/`Container` `securityContext` | `kubelet` + 컨테이너 런타임 (`containerd`) | root 실행, 권한 상승, 파일시스템 변조 | 이미지 기본 UID(흔히 0) 실행, 쓰기 가능한 루트 FS |

## NetworkPolicy로 Pod 인그레스 트래픽 격리하기

Kubernetes의 `NetworkPolicy`는 **화이트리스트(Allow-list) 모델**로 동작합니다. 특정 Pod를 선택하는 `NetworkPolicy`가 하나도 없으면 그 Pod는 모든 트래픽을 허용합니다. 반대로 하나라도 `policyTypes: [Ingress]` 정책의 대상이 되는 순간, 명시적으로 허용된 출처 외의 모든 인그레스 패킷이 차단됩니다. 여러 정책이 같은 Pod를 선택하면 허용 규칙은 합집합(OR)으로 합쳐집니다.

실무에서 가장 안전한 출발점은 네임스페이스 전체에 빈 선택자(`podSelector: {}`)로 기본 차단 정책(`default-deny-ingress`)을 걸고, 필요한 서비스 경로만 별도 정책으로 여는 패턴입니다. 이번 검증에서는 `db`(`role=db`) 앞에 `db-svc`를 두고 `api`(`role=api`)만 TCP 80 접근을 허용하며 `rogue`(`role=rogue`)를 차단했습니다.

```mermaid
flowchart TD
    API["api Pod (role=api)"] -->|"TCP 80 허용"| SVC["db-svc (ClusterIP)"]
    ROGUE["rogue Pod (role=rogue)"] -.->|"default-deny 차단"| DROP["패킷 드롭 (Timeout)"]
    SVC -->|"Calico 정책 통과"| DB["db Pod (role=db)"]
```

먼저 정책 적용 전의 기본 동작을 확인하기 위해 `db`, `db-svc`, `api`, `rogue`를 `lab-d4-sec` 네임스페이스에 배포합니다. `ClusterIP`와 CoreDNS가 서비스 이름을 Pod IP로 연결하는 흐름은 [Kubernetes Service 유형별 동작과 CoreDNS 서비스 디스커버리 원리](/posts/kubernetes-service-clusterip-nodeport-headless-coredns/)에서 확인할 수 있습니다.

```yaml
# 01-netpol-workloads.yaml (lab-d4-sec 네임스페이스 생성 후 적용)
apiVersion: v1
kind: Pod
metadata:
  name: db
  namespace: lab-d4-sec
  labels:
    role: db
spec:
  containers:
    - name: nginx
      image: nginx:1.27-alpine
      ports:
        - containerPort: 80
---
apiVersion: v1
kind: Service
metadata:
  name: db-svc
  namespace: lab-d4-sec
spec:
  selector:
    role: db
  ports:
    - protocol: TCP
      port: 80
      targetPort: 80
---
apiVersion: v1
kind: Pod
metadata:
  name: api
  namespace: lab-d4-sec
  labels:
    role: api
spec:
  containers:
    - name: client
      image: busybox:1.36
      command: ["sleep", "3600"]
---
apiVersion: v1
kind: Pod
metadata:
  name: rogue
  namespace: lab-d4-sec
  labels:
    role: rogue
spec:
  containers:
    - name: client
      image: busybox:1.36
      command: ["sleep", "3600"]
```

정책이 없는 상태에서 `api`와 `rogue`에서 각각 `wget -S -O /dev/null -T 3 http://db-svc`를 실행하면 두 Pod 모두 `HTTP/1.1 200 OK`(종료 코드 `0`)를 받습니다. 이제 네임스페이스 기본 인그레스 차단 정책과 `role=api` → `role=db` 허용 정책을 적용합니다.

```yaml
# 02-netpol-rules.yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: lab-d4-sec
spec:
  podSelector: {}
  policyTypes:
    - Ingress
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-api-to-db
  namespace: lab-d4-sec
spec:
  podSelector:
    matchLabels:
      role: db
  policyTypes:
    - Ingress
  ingress:
    - from:
        - podSelector:
            matchLabels:
              role: api
      ports:
        - protocol: TCP
          port: 80
```

Calico `v3.29.3`이 정책을 데이터플레인에 반영한 뒤 같은 요청을 다시 실행하면 결과가 명확히 갈립니다.

```text
# [적용 전] api -> db-svc, rogue -> db-svc 모두 통과
Connecting to db-svc (10.96.111.20:80)
  HTTP/1.1 200 OK
  Server: nginx/1.27.5
  Content-Length: 615
'/dev/null' saved
exit=0

# [적용 후] api -> db-svc (허용)
Connecting to db-svc (10.96.111.20:80)
  HTTP/1.1 200 OK
  Server: nginx/1.27.5
  Content-Length: 615
'/dev/null' saved
exit=0

# [적용 후] rogue -> db-svc (차단)
Connecting to db-svc (10.96.111.20:80)
wget: download timed out
command terminated with exit code 1
```

차단된 `rogue` 요청이 `Connection refused`가 아니라 타임아웃으로 끝난 점에 주목할 필요가 있습니다. Calico 같은 CNI 데이터플레인은 정책에 맞지 않는 패킷을 응답 없이 드롭(DROP)하기 때문에, 클라이언트 쪽에서는 TCP SYN 재전송 후 타임아웃이 발생합니다.

## RBAC과 ServiceAccount 토큰 제어로 API 권한 줄이기

네트워크를 격리했더라도 Pod 내부에서 Kubernetes API 서버를 호출할 수 있다면 공격 표면이 남습니다. RBAC(`rbac.authorization.k8s.io/v1`)은 기본 거부(Deny-by-default) 구조이며, **주체(`ServiceAccount`)**, **허용 규칙(`Role` / `ClusterRole`)**, **연결(`RoleBinding` / `ClusterRoleBinding`)** 세 객체를 조합해 권한을 부여합니다.

중요한 구분은 범위입니다. `Role`과 `RoleBinding`은 선언된 네임스페이스 안에서만 효력이 있으며, 클러스터 전역 리소스나 여러 네임스페이스를 넘나드는 권한이 필요할 때만 `ClusterRole`과 `ClusterRoleBinding`을 씁니다. 또한 API 서버와 통신할 필요가 없는 일반 백엔드 Pod는 `automountServiceAccountToken: false`를 지정해 토큰 파일 자체를 마운트하지 않는 편이 안전합니다.

아래 매니페스트는 `lab-d4-sec` 네임스페이스에서 `pods`의 `get`, `list`만 허용하는 전용 `ServiceAccount`를 만들고, 토큰 자동 마운트를 끈 Pod를 함께 정의합니다.

```yaml
# 03-rbac.yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: pod-reader-sa
  namespace: lab-d4-sec
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: pod-reader-role
  namespace: lab-d4-sec
rules:
  - apiGroups: [""]
    resources: ["pods"]
    verbs: ["get", "list"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: pod-reader-binding
  namespace: lab-d4-sec
subjects:
  - kind: ServiceAccount
    name: pod-reader-sa
    namespace: lab-d4-sec
roleRef:
  kind: Role
  name: pod-reader-role
  apiGroup: rbac.authorization.k8s.io
---
apiVersion: v1
kind: Pod
metadata:
  name: sa-token-disabled
  namespace: lab-d4-sec
spec:
  serviceAccountName: pod-reader-sa
  automountServiceAccountToken: false
  containers:
    - name: app
      image: busybox:1.36
      command: ["sleep", "3600"]
```

권한 검증에는 `kubectl auth can-i --as`를 사용하면 실제 앱 코드를 띄우지 않고도 API 서버의 인가 판정을 바로 확인할 수 있습니다.

```text
$ kubectl auth can-i list pods --as=system:serviceaccount:lab-d4-sec:pod-reader-sa -n lab-d4-sec
yes   # exit=0

$ kubectl auth can-i get pods --as=system:serviceaccount:lab-d4-sec:pod-reader-sa -n lab-d4-sec
yes   # exit=0

$ kubectl auth can-i list secrets --as=system:serviceaccount:lab-d4-sec:pod-reader-sa -n lab-d4-sec
no    # exit=1

$ kubectl auth can-i delete pods --as=system:serviceaccount:lab-d4-sec:pod-reader-sa -n lab-d4-sec
no    # exit=1

$ kubectl auth can-i list pods --as=system:serviceaccount:lab-d4-sec:pod-reader-sa -n default
no    # exit=1
```

같은 네임스페이스의 `pods` 조회만 `yes`로 통과하고 `secrets` 조회, `pods` 삭제, 그리고 다른 네임스페이스(`default`) 조회는 모두 `no`(종료 코드 `1`)로 거부되었습니다.

토큰 마운트 여부도 `automountServiceAccountToken`을 생략한 기본 설정 Pod(`sa-token-default`, 앞선 `api` Pod처럼 기본값이 적용된 일반 Pod와 동일)와 `sa-token-disabled` 내부에서 직접 비교했습니다.

```text
# 기본 Pod (sa-token-default)
$ kubectl exec -n lab-d4-sec sa-token-default -- ls -la /var/run/secrets/kubernetes.io/serviceaccount/
lrwxrwxrwx    1 root     root            13 Dec  5 14:58 ca.crt -> ..data/ca.crt
lrwxrwxrwx    1 root     root            16 Dec  5 14:58 namespace -> ..data/namespace
lrwxrwxrwx    1 root     root            12 Dec  5 14:58 token -> ..data/token

# automountServiceAccountToken: false (sa-token-disabled)
$ kubectl exec -n lab-d4-sec sa-token-disabled -- ls -la /var/run/secrets/kubernetes.io/serviceaccount/token
ls: /var/run/secrets/kubernetes.io/serviceaccount/token: No such file or directory
command terminated with exit code 1
```

`automountServiceAccountToken: false`는 `ServiceAccount` 자체에도 선언할 수 있고, Pod 스펙과 둘 다 설정되면 Pod 스펙의 값이 우선합니다.

## SecurityContext로 컨테이너 런타임 권한 제한하기

세 번째 계층은 컨테이너 프로세스가 리눅스 커널과 파일시스템에서 행사할 수 있는 권한을 줄이는 `SecurityContext`입니다. `kubelet`은 컨테이너를 생성하기 직전 이미지 메타데이터와 `securityContext`를 검사하고, 조건을 어기면 아예 프로세스를 띄우지 않고 차단합니다.

먼저 기본 root 사용자 이미지(`nginx:1.27-alpine`)에 `runAsNonRoot: true`만 걸어 kubelet의 사전 차단을 확인했습니다.

```yaml
# 04-secctx-fail.yaml
apiVersion: v1
kind: Pod
metadata:
  name: secctx-root-blocked
  namespace: lab-d4-sec
spec:
  containers:
    - name: nginx
      image: nginx:1.27-alpine
      securityContext:
        runAsNonRoot: true
```

적용 직후 Pod 상태와 이벤트를 조회하면 컨테이너가 실행되지 않고 `CreateContainerConfigError`에서 멈춥니다.

```text
$ kubectl get pod secctx-root-blocked -n lab-d4-sec
NAME                  READY   STATUS                       RESTARTS   AGE
secctx-root-blocked   0/1     CreateContainerConfigError   0          4s

# Event 메시지
Warning   Failed   pod/secctx-root-blocked   Error: container has runAsNonRoot and image will run as root
```

실제 운영 워크로드에서는 비루트 실행에 더해 네 가지 설정을 함께 조합합니다.

- `allowPrivilegeEscalation: false`: 커널 `PR_SET_NO_NEW_PRIVS` 비트를 설정해 `setuid` 바이너리 등으로 부모 프로세스보다 높은 권한을 얻지 못하게 막습니다.
- `capabilities.drop: ["ALL"]`: 컨테이너에 기본 부여되는 Linux Capabilities(`CAP_NET_RAW`, `CAP_CHOWN` 등)를 전부 제거합니다.
- `seccompProfile.type: RuntimeDefault`: 런타임(`containerd`)의 기본 seccomp 필터를 적용해 위험한 시스템 콜을 차단합니다.
- `readOnlyRootFilesystem: true`: 컨테이너 루트 파일시스템을 읽기 전용으로 마운트하고, 임시 파일이 필요한 경로(`/tmp` 등)만 `emptyDir` 볼륨으로 분리해 쓰기를 허용합니다.

```yaml
# 05-secctx-hardened.yaml
apiVersion: v1
kind: Pod
metadata:
  name: secctx-hardened
  namespace: lab-d4-sec
spec:
  automountServiceAccountToken: false
  securityContext:
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: busybox:1.36
      command: ["sleep", "3600"]
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        runAsGroup: 1000
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop:
            - ALL
      volumeMounts:
        - name: tmp-vol
          mountPath: /tmp
  volumes:
    - name: tmp-vol
      emptyDir: {}
```

`secctx-hardened` Pod 내부에서 프로세스 UID, `/proc/self/status` 커널 플래그, 파일시스템 쓰기 동작을 확인한 결과는 다음과 같습니다.

```text
$ kubectl exec -n lab-d4-sec secctx-hardened -- sh -c 'id; grep -E "^(CapInh|CapPrm|CapEff|CapBnd|NoNewPrivs|Seccomp):" /proc/self/status'
uid=1000 gid=1000 groups=1000
CapInh:	0000000000000000
CapPrm:	0000000000000000
CapEff:	0000000000000000
CapBnd:	0000000000000000
NoNewPrivs:	1
Seccomp:	2

$ kubectl exec -n lab-d4-sec secctx-hardened -- touch /test-ro
touch: /test-ro: Read-only file system
command terminated with exit code 1

$ kubectl exec -n lab-d4-sec secctx-hardened -- sh -c 'touch /tmp/ok && ls -l /tmp/ok'
-rw-r--r--    1 1000     1000             0 Dec  5 14:58 /tmp/ok
# exit=0
```

`CapEff`와 `CapBnd`가 모두 `0000000000000000`으로 비워졌고, `NoNewPrivs: 1`과 `Seccomp: 2`(filter 모드)가 활성화된 상태를 확인할 수 있습니다. 루트 경로(`/test-ro`) 쓰기는 `Read-only file system`으로 거부되지만 `emptyDir`을 마운트한 `/tmp/ok`는 정상 생성됩니다.

## 확장 보안 메커니즘과 과도한 적용을 피할 기준

앞에서 검증한 세 가지 설정은 개별 Pod와 네임스페이스 단위에서 바로 적용할 수 있는 기본선입니다. 실제 운영 클러스터에서는 공식 문서 기준의 세 가지 확장 메커니즘을 함께 고려합니다(아래 세 항목은 이번 실습 클러스터에서 별도 실행하지 않았으며, 공식 스펙 기준 참고 범위입니다).

- **`Egress` `NetworkPolicy`**: 인그레스뿐 아니라 외부로 나가는 트래픽도 통제해야 한다면 `policyTypes`에 `Egress`를 추가합니다. 이때 CoreDNS(`kube-system`의 UDP/TCP 53 포트) 허용 규칙을 빠뜨리면 Pod의 모든 서비스 이름 해석이 즉시 실패하므로 DNS 규칙을 반드시 같이 열어야 합니다.
- **Pod Security Admission(PSA)**: 개발자가 매니페스트에서 `securityContext`를 누락해도 클러스터 차원에서 막으려면 네임스페이스에 `pod-security.kubernetes.io/enforce: restricted` 레이블을 붙입니다. `restricted` 프로파일은 `runAsNonRoot: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: ["ALL"]`, `seccompProfile` 등을 API 서버 입구에서 강제합니다.
- **User Namespaces (`hostUsers: false`)**: Kubernetes 1.36에서 정식(GA) 기능으로 승격된 User Namespaces를 사용하면 Pod 내부의 UID/GID가 호스트의 비특권 UID 범위로 재매핑됩니다. 컨테이너 탈출 취약점이 발생하더라도 호스트 커널에서 root 권한을 얻기 어려워집니다.

반대로, 최소 권한 설정을 무작정 일괄 적용하지 말아야 하는 상황도 분명히 존재합니다.

- **쓰기 경로 파악 없이 `readOnlyRootFilesystem: true` 일괄 적용**: Nginx(`/var/cache/nginx`, `/var/run`), JVM(`/tmp` 및 힙 덤프 경로), Spring Boot 임베디드 톰캣 작업 디렉터리처럼 런타임 쓰기가 필요한 경로를 `emptyDir`로 분리하지 않으면 배포 직후 `CrashLoopBackOff`가 발생합니다.
- **모니터링·헬스체크 경로 누락 상태에서 `default-deny-ingress` 배포**: Prometheus 스크래퍼나 Ingress/Gateway 컨트롤러 네임스페이스에서 들어오는 트래픽을 허용 목록에 넣지 않으면 메트릭 수집과 외부 라우팅이 동시에 끊어집니다.
- **불필요한 `ClusterRole` 남용**: 네임스페이스 안에서만 동작하는 앱에 관리 편의를 이유로 `ClusterRoleBinding`을 붙이면 단일 네임스페이스 침해가 클러스터 전체로 번집니다.

## 운영 함정과 적용 체크리스트

> 주의: `NetworkPolicy` 객체는 CNI가 지원하지 않아도 `kubectl apply` 시 오류 없이 생성됩니다. 예를 들어 `kind` 기본 CNI인 `kindnet`은 `NetworkPolicy`를 시행하지 않으므로, 정책이 실제로 패킷을 막는지 반드시 비인가 Pod에서 차단 테스트로 확인해야 합니다.
{: .prompt-warning }

운영 환경에 세 계층 격리를 도입하기 전 아래 다섯 가지를 점검합니다.

1. **CNI 정책 시행 여부 확인**: 클러스터에 설치된 CNI(Calico, Cilium 등)가 `NetworkPolicy`를 지원하는지 확인하고, `default-deny-ingress` 적용 후 비인가 Pod에서 타임아웃이 나는지 직접 검증합니다.
2. **네임스페이스별 전용 `ServiceAccount` 분리**: `default` 계정에 권한을 붙이지 않고 워크로드별 `ServiceAccount`와 최소 `Role`을 만들고, API 호출이 없는 Pod는 `automountServiceAccountToken: false`를 기본값으로 둡니다.
3. **`kubectl auth can-i --as`로 권한 감사**: 배포 파이프라인이나 변경 리뷰 단계에서 해당 `ServiceAccount`가 `secrets` 조회나 타 네임스페이스 접근이 `no`로 막히는지 확인합니다.
4. **비루트 이미지와 `emptyDir` 쓰기 경로 사전 검증**: `runAsNonRoot: true`, `capabilities.drop: ["ALL"]`, `readOnlyRootFilesystem: true`, `seccompProfile: RuntimeDefault` 조합을 스테이징 환경에서 먼저 띄워 쓰기 오류가 나는 경로만 `emptyDir`로 분리합니다.
5. **신규 네임스페이스 PSA 단계적 적용**: 기존 워크로드에 `enforce`를 바로 걸기 부담스럽다면 `pod-security.kubernetes.io/warn: restricted`와 `audit: restricted`를 먼저 붙여 위반 매니페스트를 정리한 뒤 `enforce`로 전환합니다.

### 참고 자료

{% linkpreview "https://kubernetes.io/docs/concepts/services-networking/network-policies/" %}

{% linkpreview "https://kubernetes.io/docs/reference/access-authn-authz/rbac/" %}

{% linkpreview "https://kubernetes.io/docs/tasks/configure-pod-container/security-context/" %}

{% linkpreview "https://kubernetes.io/docs/concepts/workloads/pods/user-namespaces/" %}
