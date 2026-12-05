---
title: "Kubernetes ConfigMap·Secret 갱신 원리와 Native Sidecar"
description: "Kubernetes ConfigMap·Secret의 3가지 주입 방식별 갱신 차이와 ..data 심볼릭 링크 원리, K8s 1.33 GA Native Sidecar 컨테이너의 시작·종료 순서를 kind 클러스터에서 검증합니다."
date: 2026-09-10 09:00:00 +0900
tags: [kubernetes, configuration, security, linux]
alt_url: /en/posts/kubernetes-configmap-secret-native-sidecar-containers/
mermaid: true
---

> Kubernetes에서 `ConfigMap`을 수정했는데 실행 중인 Pod의 환경변수나 `subPath` 파일은 이전 값에 머물러 있거나, `batch/v1 Job`에 프록시 사이드카를 붙였더니 메인 작업이 끝난 뒤에도 Job이 `Running` 상태로 남는 문제가 자주 발생합니다. 이 글에서는 3가지 설정 주입 방식의 갱신 차이와 `..data` 심볼릭 링크 교체 원리, `Secret`의 `base64` 인코딩 주의점, 그리고 Kubernetes 1.33에서 GA로 승격된 Native Sidecar 컨테이너의 시작·종료 순서를 로컬 `kind` 클러스터에서 직접 검증합니다.

> 본문의 모든 명령과 출력은 로컬 `kind` 멀티노드 클러스터(Kubernetes `v1.37.0`, `kubectl v1.36.1`, `containerd://2.3.4`)에서 `busybox:1.36` 이미지로 실행해 확인한 결과입니다. Native Sidecar Containers는 Kubernetes `1.28` Alpha, `1.29` Beta를 거쳐 `1.33`에서 GA가 되었으며 `1.33+` 클러스터에서는 별도 기능 게이트 없이 기본 활성화됩니다.
{: .prompt-info }

---

## 1. ConfigMap·Secret 3가지 주입 방식과 갱신 반영 차이

단일 호스트 환경에서는 [Docker Compose 환경 변수 우선순위와 시크릿 관리](/posts/docker-compose-env-precedence-and-secrets/)처럼 `.env`, `env_file`, 파일 마운트로 설정을 분리합니다. Kubernetes에서는 `ConfigMap`과 `Secret`을 Pod에 연결할 때 크게 세 가지 방식을 쓰며, 리소스를 수정했을 때 실행 중인 Pod에 반영되는 동작이 완전히 다릅니다.

| 주입 방식 | 매니페스트 필드 | `kubectl patch` 후 자동 갱신 | 반영 지연 | 적합한 용도 | 피해야 할 안티패턴 |
| :--- | :--- | :---: | :--- | :--- | :--- |
| **환경변수 주입** | `envFrom`, `env[].valueFrom` | 미반영 (Pod 재시작 필요) | 해당 없음 | 포트, 프로파일 등 기동 시 고정되는 값 | 런타임 핫 리로드가 필요한 피처 플래그 |
| **디렉터리 볼륨 마운트** | `volumeMounts` (`mountPath`) | **자동 갱신** (`..data` 교체) | kubelet 동기화 주기 (~60초 내외) | 앱이 주기적으로 다시 읽는 설정 파일·인증서 | 기존 디렉터리에 있던 이미지 내 다른 파일을 보존해야 하는 경로에 덮어쓰기 |
| **단일 파일 `subPath` 마운트** | `volumeMounts` + `subPath` | 미반영 (기존 inode 고정) | 해당 없음 | 기존 디렉터리 파일을 유지하며 특정 파일 1개만 고정 주입 | 자동 갱신을 기대하고 설정 파일을 `subPath`로 마운트하는 구성 |

**언제 자동 갱신 볼륨을 쓰지 말아야 하는가**도 분명합니다. 디렉터리 볼륨 마운트는 kubelet의 동기화 주기(`syncFrequency`, 기본 1분)와 캐시 TTL에 따라 노드마다 반영 시점이 달라집니다. 모든 Pod가 같은 시점에 동일한 설정 버전으로 전환되어야 하거나, 설정 변경 시 롤백 이력을 남기고 싶다면 실행 중 볼륨 갱신에 의존하지 않는 편이 안전합니다. 이때는 `immutable: true`로 불변 `ConfigMap`을 버전별 이름으로 새로 만들고 Deployment의 Pod 템플릿을 갱신해 롤링 업데이트로 교체하는 방식이 예측 가능합니다.

---

## 2. `..data` 심볼릭 링크 교체 원리와 kind 실측 검증

디렉터리 볼륨 마운트만 자동 갱신되고 `subPath`와 환경변수가 갱신되지 않는 이유는 Linux 프로세스 모델과 kubelet의 `AtomicWriter` 동작 때문입니다.

- **환경변수(`envFrom`/`valueFrom`)**: POSIX 프로세스는 생성 시점에 부모로부터 환경변수 블록을 복사받습니다. 컨테이너가 뜬 뒤 Kubernetes API에서 `ConfigMap`을 수정해도 이미 실행 중인 프로세스의 메모리 안 환경변수는 바뀌지 않습니다.
- **디렉터리 볼륨 마운트**: kubelet은 마운트 디렉터리 내부에 타임스탬프가 붙은 숨김 디렉터리(`..YYYY_MM_DD_...`)를 만들고, `..data` 심볼릭 링크가 그 디렉터리를 가리키게 합니다. 실제 키 파일(`greeting`)은 `..data/greeting`을 가리키는 2단계 심볼릭 링크입니다. 설정이 바뀌면 kubelet이 새 타임스탬프 디렉터리를 만든 뒤 `..data` 링크만 원자적으로 교체(atomic rename)하고 이전 디렉터리를 삭제합니다.
- **`subPath` 마운트**: 컨테이너 런타임이 특정 파일의 inode를 컨테이너 내부 경로에 직접 바인드 마운트합니다. 이후 kubelet이 새 타임스탬프 디렉터리를 만들고 이전 디렉터리를 지워도, 바인드 마운트된 파일은 여전히 이전 inode를 붙잡고 있어 내용이 바뀌지 않습니다.

```mermaid
flowchart TD
    CM["ConfigMap 패치 (v1 -> v2)"] --> K["kubelet 동기화 주기 도달"]
    K --> NEW["새 타임스탬프 디렉터리 생성"]
    NEW --> SWAP["..data 심볼릭 링크 원자적 교체"]
    SWAP --> DIR["/etc/config/greeting -> ..data/greeting (v2 반영)"]
    SWAP --> SUB["/etc/sub/greeting 바인드 마운트 (이전 inode, v1 유지)"]
```

세 가지 방식의 차이를 한 번에 확인하기 위해 먼저 `kubectl create namespace lab-d4-config`로 전용 네임스페이스를 만든 뒤, 동일 Pod(`config-demo`)에 `envFrom`, `valueFrom`, 디렉터리 마운트(`/etc/config`), `subPath` 마운트(`/etc/sub/greeting`)를 모두 연결했습니다.

```yaml
# 01-config-secret.yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: app-config
  namespace: lab-d4-config
data:
  greeting: "v1"
  mode: "standard"
---
apiVersion: v1
kind: Secret
metadata:
  name: app-secret
  namespace: lab-d4-config
type: Opaque
stringData:
  api_key: "dummy-key-v1"
---
apiVersion: v1
kind: Pod
metadata:
  name: config-demo
  namespace: lab-d4-config
spec:
  containers:
    - name: app
      image: busybox:1.36
      command: ["sh", "-c", "sleep 3600"]
      envFrom:
        - configMapRef:
            name: app-config
      env:
        - name: GREETING_ENV
          valueFrom:
            configMapKeyRef:
              name: app-config
              key: greeting
        - name: API_KEY
          valueFrom:
            secretKeyRef:
              name: app-secret
              key: api_key
      volumeMounts:
        - name: config-vol
          mountPath: /etc/config
          readOnly: true
        - name: config-vol
          mountPath: /etc/sub/greeting
          subPath: greeting
          readOnly: true
        - name: secret-vol
          mountPath: /etc/secret
          readOnly: true
  volumes:
    - name: config-vol
      configMap:
        name: app-config
    - name: secret-vol
      secret:
        secretName: app-secret
```

Pod가 `Ready` 상태가 된 직후 내부 값과 디렉터리 구조를 조회하면 세 방식 모두 `v1`을 반환합니다.

```bash
kubectl -n lab-d4-config exec config-demo -- sh -c '
  echo "envFrom greeting=$greeting"
  echo "valueFrom GREETING_ENV=$GREETING_ENV"
  echo "dir-mount /etc/config/greeting=$(cat /etc/config/greeting)"
  echo "subPath   /etc/sub/greeting=$(cat /etc/sub/greeting)"
  ls -la /etc/config /etc/sub
'
```

```text
envFrom greeting=v1
valueFrom GREETING_ENV=v1
dir-mount /etc/config/greeting=v1
subPath   /etc/sub/greeting=v1
--- ls -la /etc/config ---
drwxr-xr-x    2 root     root          4096 Dec  5 14:58 ..2026_12_05_14_58_20.1211798184
lrwxrwxrwx    1 root     root            32 Dec  5 14:58 ..data -> ..2026_12_05_14_58_20.1211798184
lrwxrwxrwx    1 root     root            15 Dec  5 14:58 greeting -> ..data/greeting
lrwxrwxrwx    1 root     root            11 Dec  5 14:58 mode -> ..data/mode
--- ls -la /etc/sub ---
-rw-r--r--    1 root     root             2 Dec  5 14:58 greeting
```

이제 `kubectl patch`로 `greeting` 값을 `v2`로 바꾸고 2초 간격으로 폴링해 변화 시점을 관찰했습니다.

```bash
kubectl -n lab-d4-config patch configmap app-config \
  --type merge -p '{"data":{"greeting":"v2"}}'
```

```text
Patch time: 2026-12-05T14:58:40Z
configmap/app-config patched
Detected /etc/config/greeting=v2 at +56s (2026-12-05T14:59:36Z)
=== After patch (updated=1) ===
envFrom greeting=v1
valueFrom GREETING_ENV=v1
dir-mount /etc/config/greeting=v2
subPath   /etc/sub/greeting=v1
--- ls -la /etc/config ---
drwxr-xr-x    2 root     root          4096 Dec  5 14:59 ..2026_12_05_14_59_35.3727926152
lrwxrwxrwx    1 root     root            32 Dec  5 14:59 ..data -> ..2026_12_05_14_59_35.3727926152
lrwxrwxrwx    1 root     root            15 Dec  5 14:58 greeting -> ..data/greeting
lrwxrwxrwx    1 root     root            11 Dec  5 14:58 mode -> ..data/mode
--- ls -la /etc/sub ---
-rw-r--r--    0 root     root             2 Dec  5 14:58 greeting
```

실측 결과에서 눈여겨볼 지점은 세 가지입니다.

1. 패치 후 **56초** 뒤에 `/etc/config/greeting`만 `v2`로 바뀌었고, `envFrom`, `valueFrom`, `subPath`는 모두 `v1`에 머물렀습니다.
2. `/etc/config` 안의 `greeting -> ..data/greeting` 링크 자체는 수정 시각(`14:58`)이 그대로이고, `..data`만 새 타임스탬프 디렉터리(`..2026_12_05_14_59_35.3727926152`)로 교체되었습니다.
3. `/etc/sub/greeting`은 심볼릭 링크가 아닌 일반 파일이며, 패치 후 링크 카운트가 `1`에서 **`0`**으로 줄었습니다. kubelet이 이전 타임스탬프 디렉터리를 삭제하면서 원본 경로는 언링크되었지만, 바인드 마운트가 해당 inode를 계속 붙잡고 있어 `v1` 데이터가 남아 있는 상태입니다.

---

## 3. Secret의 `base64` 인코딩 한계와 운영 보안 고려사항

Kubernetes `Secret`은 이름 때문에 기본적으로 암호화된다고 오해하기 쉽지만, 기본 `Opaque` Secret은 `base64` 인코딩일 뿐입니다. 앞선 `01-config-secret.yaml`에서 `stringData`로 생성한 `app-secret`을 조회해 보면 조회 권한만 있어도 즉시 평문으로 복원됩니다.

```bash
kubectl -n lab-d4-config get secret app-secret -o yaml
echo ZHVtbXkta2V5LXYx | base64 -d
```

```text
data:
  api_key: ZHVtbXkta2V5LXYx
# base64 -d 결과:
dummy-key-v1
```

실측에서 한 가지 더 확인된 주의점은 `kubectl apply`의 어노테이션입니다. `stringData`가 포함된 매니페스트를 `kubectl apply`로 배포하면, `metadata.annotations["kubectl.kubernetes.io/last-applied-configuration"]`에 **`stringData` 평문이 그대로 기록**됩니다. `data` 필드를 `base64`로 감췄더라도 `last-applied-configuration`에 평문이 남아 Secret 조회 권한을 가진 누구나 바로 읽을 수 있습니다.

> 아래 운영 보안 대안은 이번 `kind` 실험에서 직접 구성·검증하지 않은 항목이며, Kubernetes 공식 문서와 일반 운영 패턴 기준으로 정리한 참고 범위입니다.
{: .prompt-info }

- **etcd 저장 시 암호화(Encryption at Rest)**: 공식 문서에서는 API 서버에 `EncryptionConfiguration`과 외부 KMS v2 프로바이더를 연결해 etcd 디스크에 평문(base64)이 남지 않도록 구성할 것을 권장합니다.
- **최소 권한 RBAC**: Secret에 대한 `get`, `list`, `watch` 권한은 꼭 필요한 ServiceAccount와 관리자 역할로만 제한합니다.
- **외부 시크릿 저장소 및 자동 롤아웃 연동**: Git 저장소에 Secret 매니페스트를 직접 커밋하지 않기 위해 External Secrets Operator나 Secrets Store CSI Driver로 AWS Secrets Manager·Vault 등에서 동기화하는 패턴이 널리 쓰입니다. 또한 환경변수나 `subPath`로 주입된 ConfigMap·Secret 변경 시 Deployment를 자동으로 재시작해야 한다면 Stakater Reloader 같은 컨트롤러나 Helm 차트의 `sha256sum` 어노테이션 해시 패턴을 함께 검토합니다.

---

## 4. 기존 사이드카 컨테이너의 Job 종료 꼬임 재현

로그 수집기, TLS 프록시, 서비스 메시 프록시처럼 메인 애플리케이션 옆에서 함께 떠 있어야 하는 보조 프로세스는 전통적으로 같은 Pod의 `spec.containers` 배열에 나란히 배치했습니다. 이 방식은 두 가지 구조적 한계가 있습니다.

1. **시작 순서 미보장**: `spec.containers`의 컨테이너는 병렬로 시작됩니다. 프록시나 인증 에이전트가 준비되기 전에 메인 앱이 먼저 외부 연결을 시도해 초기 실패가 발생할 수 있습니다.
2. **배치 `Job` 종료 꼬임**: `batch/v1 Job`은 Pod 안의 모든 일반 컨테이너가 종료되어야 `Complete` 상태가 됩니다. 메인 배치 작업(`batch-worker`)이 정상 종료(`exit 0`)해도 옆에 있는 상주 사이드카(`proxy-sidecar`)가 계속 살아 있으면 Job은 영원히 `Running`에 머뭅니다.

`legacy-sidecar-job`으로 이 종료 꼬임을 직접 재현했습니다. `batch-worker`는 3초 뒤 `exit 0`으로 끝나고, `proxy-sidecar`는 `SIGTERM`을 기다리며 상주합니다.

```yaml
# 02-legacy-sidecar-job.yaml
apiVersion: batch/v1
kind: Job
metadata:
  name: legacy-sidecar-job
  namespace: lab-d4-config
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: batch-worker
          image: busybox:1.36
          command:
            - sh
            - -c
            - |
              echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') [worker] started"
              sleep 3
              echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') [worker] finished with exit 0"
        - name: proxy-sidecar
          image: busybox:1.36
          command:
            - sh
            - -c
            - |
              trap 'echo "$(date -u "+%Y-%m-%dT%H:%M:%SZ") [sidecar] SIGTERM received"; exit 0' TERM
              echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') [sidecar] started (legacy container)"
              sleep 3600 &
              wait $!
```

배포 후 10초 시점에 Job과 Pod 상태를 확인하면 다음과 같습니다.

```text
NAME                 STATUS    COMPLETIONS   DURATION   AGE   CONTAINERS                   IMAGES
legacy-sidecar-job   Running   0/1           10s        10s   batch-worker,proxy-sidecar   busybox:1.36,busybox:1.36

NAME                       READY   STATUS     RESTARTS   AGE   IP               NODE
legacy-sidecar-job-lwg54   1/2     NotReady   0          10s   192.168.25.145   k8s-lab2-worker

--- containerStatuses ---
batch-worker:  ready=false, state={"terminated":{"exitCode":0,"finishedAt":"2026-12-05T14:58:53Z","reason":"Completed","startedAt":"2026-12-05T14:58:50Z"}}
proxy-sidecar: ready=true,  state={"running":{"startedAt":"2026-12-05T14:58:50Z"}}
```

`batch-worker`는 `14:58:53Z`에 `exitCode: 0 (Completed)`으로 끝났지만 `proxy-sidecar`가 `running` 상태를 유지하면서 Pod는 `1/2 NotReady`, Job은 `Running (0/1)`에 묶여 있습니다. 과거에는 이를 우회하려고 메인 작업이 종료 직전 공유 `emptyDir`에 마커 파일을 쓰거나 사이드카의 로컬 HTTP 종료 엔드포인트를 호출하는 스크립트를 따로 짜야 했습니다.

---

## 5. Native Sidecar Containers(GA) 시작 순서와 자동 종료 검증

Kubernetes 1.33에서 GA가 된 **Native Sidecar Containers**는 `spec.initContainers` 항목에 `restartPolicy: Always`를 선언하는 방식으로 이 문제를 플랫폼 수준에서 해결합니다. kubelet은 이 필드가 붙은 초기화 컨테이너를 다음 규칙으로 관리합니다.

- **선행 기동과 준비 확인**: `initContainers` 선언 순서대로 먼저 시작되며, `startupProbe`(지정 시)를 통과해 `started` 상태가 된 뒤에야 다음 초기화 컨테이너와 메인 `containers`를 시작합니다.
- **독립 재시작**: 일반 `initContainer`와 달리 실행 중 종료되면 `Pod`의 `restartPolicy`가 `Never`라도 사이드카 자체만 독립적으로 재시작됩니다.
- **자동 종료 순서**: 모든 메인 `containers`가 종료되면 kubelet이 Native Sidecar에 역순으로 `SIGTERM`을 전달해 정리하고, `Job`도 정상적으로 `Complete`에 도달합니다. (`startupProbe`와 `SIGTERM` 종료 흐름의 세부 동작은 [Kubernetes Probe와 리소스 제한, preStop 무중단 종료 설정](/posts/kubernetes-probes-resource-limits-prestop-shutdown/)에서 다뤘습니다.)

```mermaid
sequenceDiagram
    participant K as kubelet
    participant S as proxy-sidecar (Native)
    participant W as batch-worker (Main)
    K->>S: 14:59:00Z 시작 (워밍업 3초)
    S-->>K: 14:59:03Z startupProbe 통과
    K->>W: 14:59:04Z 메인 컨테이너 시작
    W-->>K: 14:59:07Z exit 0 종료
    K->>S: 14:59:07Z SIGTERM 전달
    S-->>K: 14:59:07Z exit 0 종료 (Job Complete)
```

`native-sidecar-job` 매니페스트에서는 `proxy-sidecar`를 `initContainers`로 옮기고 `restartPolicy: Always`와 `startupProbe`를 추가했습니다. 사이드카가 3초 워밍업 후 `/tmp/proxy-ready`를 생성해야 메인 `batch-worker`가 뜨도록 구성했습니다.

```yaml
# 03-native-sidecar-job.yaml
apiVersion: batch/v1
kind: Job
metadata:
  name: native-sidecar-job
  namespace: lab-d4-config
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      initContainers:
        - name: proxy-sidecar
          image: busybox:1.36
          restartPolicy: Always
          command:
            - sh
            - -c
            - |
              trap 'echo "$(date -u "+%Y-%m-%dT%H:%M:%SZ") [sidecar] SIGTERM received, exiting cleanly"; exit 0' TERM
              echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') [sidecar] starting warm-up (3s)..."
              sleep 3
              touch /tmp/proxy-ready
              echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') [sidecar] ready (/tmp/proxy-ready created)"
              sleep 3600 &
              wait $!
          startupProbe:
            exec:
              command: ["test", "-f", "/tmp/proxy-ready"]
            periodSeconds: 1
            failureThreshold: 15
      containers:
        - name: batch-worker
          image: busybox:1.36
          command:
            - sh
            - -c
            - |
              echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') [worker] started (after sidecar startupProbe passed)"
              sleep 3
              echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') [worker] finished with exit 0"
```

`kubectl wait --for=condition=Complete job/native-sidecar-job --timeout=90s` 실행 결과와 두 컨테이너의 타임스탬프 로그는 다음과 같습니다.

```text
job.batch/native-sidecar-job condition met

NAME                 STATUS     COMPLETIONS   DURATION   AGE   CONTAINERS     IMAGES
native-sidecar-job   Complete   1/1           10s        10s   batch-worker   busybox:1.36

NAME                       READY   STATUS      RESTARTS   AGE   IP               NODE
native-sidecar-job-n74cb   0/2     Completed   0          10s   192.168.25.146   k8s-lab2-worker

--- logs (proxy-sidecar) ---
2026-12-05T14:59:00Z [sidecar] starting warm-up (3s)...
2026-12-05T14:59:03Z [sidecar] ready (/tmp/proxy-ready created)
2026-12-05T14:59:07Z [sidecar] SIGTERM received, exiting cleanly

--- logs (batch-worker) ---
2026-12-05T14:59:04Z [worker] started (after sidecar startupProbe passed)
2026-12-05T14:59:07Z [worker] finished with exit 0
```

로그 타임스탬프가 모든 순서를 그대로 증명합니다. `proxy-sidecar`가 `14:59:00Z`에 시작해 3초 워밍업 후 `14:59:03Z`에 `startupProbe`를 통과하자, `14:59:04Z`에 비로소 `batch-worker`가 시작되었습니다. 이어 `14:59:07Z`에 `batch-worker`가 `exit 0`으로 끝나자 kubelet이 같은 초(`14:59:07Z`)에 `proxy-sidecar`로 `SIGTERM`을 보냈고, 별도 종료 스크립트 없이 Job이 `Complete (1/1)`, 총 `10s`로 깔끔하게 마무리되었습니다.

| 비교 항목 | 기존 `containers` 사이드카 | Native Sidecar (`initContainers` + `restartPolicy: Always`) |
| :--- | :--- | :--- |
| **메인 대비 시작 순서** | 보장 안 됨 (병렬 시작) | `startupProbe` 통과 후 메인 시작 보장 |
| **메인 종료 시 동작 (`Job`)** | 사이드카가 계속 실행되어 Job 미완료 | 모든 메인 종료 후 kubelet이 `SIGTERM` 자동 전달, Job 정상 완료 |
| **Pod 종료 시 순서** | 메인과 동시 `SIGTERM` (로그 유실 위험) | 메인 컨테이너가 먼저 종료된 뒤 사이드카 종료 |
| **지원 버전** | 모든 Kubernetes 버전 | Kubernetes `1.29` Beta(기본 활성화), `1.33+` GA |

**언제 Native Sidecar를 쓰지 말아야 하는가**도 구분해야 합니다. 첫째, DB 마이그레이션이나 설정 파일 다운로드처럼 메인 컨테이너 시작 전에 **1회성으로 실행되고 끝나야 하는 작업**에는 `restartPolicy: Always`를 붙이지 않고 일반 `initContainer`로 둡니다. 둘째, 운영 중인 클러스터가 Kubernetes `1.28` 이하(또는 `SidecarContainers` 게이트가 비활성화된 구버전)라면 API 서버가 `initContainers[].restartPolicy` 필드를 거부하므로 업그레이드 전에는 적용할 수 없습니다.

---

## 6. 운영 함정 및 체크리스트

> **프로덕션에서 자주 겪는 세 가지 함정**
> 1. **볼륨은 갱신되었는데 앱이 예전 값을 읽는 경우**: 디렉터리 마운트로 `..data`가 바뀌어도 애플리케이션이 기동 시 파일을 1회만 읽고 메모리에 캐시하면 반영되지 않습니다. 파일 감시(`inotify`)를 붙일 때도 개별 파일이 아니라 디렉터리 또는 `..data` 교체 이벤트를 감시해야 합니다.
> 2. **`kubectl apply`로 배포한 Secret의 평문 잔존**: `stringData`를 포함한 Secret 매니페스트를 `kubectl apply`하면 `last-applied-configuration` 어노테이션에 평문이 남습니다. CI/CD에서는 외부 시크릿 동기화 도구를 쓰거나 최소한 `kubectl create --dry-run=client` 파이프라인과 RBAC 격리를 병행하는 편이 안전합니다.
> 3. **Native Sidecar의 `SIGTERM` 미처리**: 사이드카 컨테이너가 `SIGTERM`을 무시하면 메인 컨테이너 종료 후에도 `terminationGracePeriodSeconds`(기본 30초) 동안 대기하다 `SIGKILL`로 강제 종료됩니다. 셸 래퍼를 쓴다면 `exec`나 `trap`으로 시그널을 명시적으로 전달해야 합니다.
{: .prompt-warning }

실무 적용 전에 아래 5가지를 점검해 두면 설정 반영 누락과 사이드카 종료 꼬임을 대부분 예방할 수 있습니다.

- [ ] 런타임에 바뀌어야 하는 설정 파일은 `subPath`를 쓰지 않고 디렉터리 `volumeMounts`로 마운트했는가?
- [ ] 모든 Pod에 설정을 일관된 시점에 반영해야 하는 경우, 불변(`immutable: true`) ConfigMap과 Deployment 롤링 업데이트 전략을 택했는가?
- [ ] Secret 조회 RBAC 범위를 최소화했고, `stringData` 평문이 `last-applied-configuration`이나 Git 저장소에 남지 않도록 관리하고 있는가?
- [ ] Kubernetes `1.33+` 환경의 로그 수집기·프록시 사이드카(특히 `Job`/`CronJob`)를 `initContainers` + `restartPolicy: Always` + `startupProbe`로 전환했는가?
- [ ] Native Sidecar 프로세스가 `SIGTERM` 수신 시 버퍼를 비우고 `exit 0`으로 정상 종료하는지 로그로 확인했는가?

---

## 참고 자료

{% linkpreview "https://kubernetes.io/docs/concepts/configuration/configmap/" %}

{% linkpreview "https://kubernetes.io/docs/concepts/configuration/secret/" %}

{% linkpreview "https://kubernetes.io/docs/concepts/workloads/pods/sidecar-containers/" %}
