---
title: "Docker 컨테이너 Non-root 사용자 격리와 Trivy 보안 스캔 적용"
description: "컨테이너 내부 UID 0(root)의 위험을 정리하고, Non-root 전환 시 COPY --chown 레이어 절감, read-only·cap-drop 런타임 격리, Trivy CLI 기반 CI 취약점 게이트 구성을 로컬에서 실측합니다."
date: 2026-06-09 12:00:00 +0900
tags: [docker, security, ci-cd, github-actions]
alt_url: /en/posts/docker-security-non-root-trivy/
mermaid: true
---

> Dockerfile에 `USER` 지시어를 생략하면 컨테이너 프로세스는 호스트 커널에서도 UID `0`(root)으로 실행됩니다. Non-root 계정 전환과 `COPY --chown`의 레이어 크기 차이, `--read-only`·`--cap-drop=ALL` 런타임 격리, 그리고 `trivy` CLI로 이미지 CVE를 차단하는 CI 게이트 동작을 로컬에서 직접 확인했습니다.

> 본 글의 실행 결과는 Docker Engine `29.9.3` (`linux/arm64`), `eclipse-temurin:21-jre-alpine`, `nginx:1.25-alpine`, `Trivy 0.77.0` (Vulnerability DB `2026-12-08`) 환경에서 확인했습니다.
{: .prompt-info }

## 컨테이너 내부 root(UID 0)가 위험한 이유

Docker 컨테이너는 Linux 네임스페이스(PID, Mount, Network)로 격리되어 있지만, 기본 설정(User Namespace Remapping 미사용)에서는 **호스트와 동일한 사용자 ID(UID) 공간을 공유**합니다. 즉, 컨테이너 안에서 `uid=0(root)`으로 도는 자바 프로세스는 호스트 커널 관점에서도 UID 0 프로세스입니다.

이 상태에서 두 가지 경로로 보안 사고가 확대됩니다.

1. **볼륨·바인드 마운트 권한 침해**: 호스트 디렉터리나 Docker 소켓이 잘못 마운트된 경우, 컨테이너 내부 root는 호스트의 root 소유 파일을 읽거나 변조할 수 있습니다.
2. **컨테이너 이스케이프(Container Escape) 시 권한 상승**: 런타임이나 커널 취약점으로 격리가 뚫렸을 때, 컨테이너 프로세스가 Non-root(예: UID 10001)였다면 호스트에서도 일반 사용자 권한에 묶이지만 root였다면 즉시 호스트 전체 제어권으로 이어집니다.

실제로 기본 `eclipse-temurin:21-jre-alpine` 이미지에서 `id`를 확인하면 별도 설정 없이 root로 실행됩니다.

```bash
docker run --rm eclipse-temurin:21-jre-alpine id
```

```text
uid=0(root) gid=0(root) groups=0(root),1(bin),2(daemon),3(sys),4(adm),6(disk),10(wheel),11(floppy),20(dialout),26(tape),27(video)
```

컨테이너 격리는 방어 계층 중 하나일 뿐이므로, **이미지 빌드 단계(Non-root `USER`)**, **실행 단계(`--read-only`, `--cap-drop=ALL`)**, **배포 전 게이트(Trivy CVE 스캔)** 세 계층을 함께 적용해야 합니다.

```mermaid
flowchart LR
    B["1. 이미지 빌드<br/>USER appuser · COPY --chown"] --> S["2. CI 보안 게이트<br/>Trivy CVE 스캔 (exit-code 1)"]
    S --> R["3. 런타임 최소 권한<br/>--read-only · --cap-drop=ALL"]
```

## Non-root 전환과 COPY --chown 레이어 크기 실측

Non-root 계정을 추가할 때 가장 흔히 저지르는 실수는 파일을 먼저 `COPY`한 뒤 별도 `RUN chown -R` 레이어에서 소유권을 바꾸는 것입니다. Docker의 OverlayFS(Copy-on-Write) 구조에서는 이전 레이어의 파일 메타데이터(소유자)만 바꿔도 **파일 전체가 새 레이어에 통째로 복사**되어 이미지 크기가 중복 증가합니다.

20MB 더미 아티팩트(`app.bin`)로 두 Dockerfile의 실제 이미지 크기와 레이어 히스토리를 비교했습니다.

```dockerfile
# Dockerfile.bad-chown (안티패턴: COPY 후 별도 RUN chown -R)
FROM eclipse-temurin:21-jre-alpine
RUN addgroup -S appgroup && adduser -S appuser -G appgroup
WORKDIR /app
COPY app.bin /app/app.bin
RUN chown -R appuser:appgroup /app
USER appuser
CMD ["id"]
```

```dockerfile
# Dockerfile.good-chown (권장: COPY --chown으로 단일 레이어 생성)
FROM eclipse-temurin:21-jre-alpine
RUN addgroup -S appgroup && adduser -S appuser -G appgroup
WORKDIR /app
COPY --chown=appuser:appgroup app.bin /app/app.bin
USER appuser
CMD ["id"]
```

빌드 후 `docker image ls`, `docker history`, `docker run`으로 결과를 확인했습니다.

```bash
docker image ls --format '{{.Repository}}:{{.Tag}} -> {{.Size}}' | grep -E 'w1-5-(bad|good)'
docker history --format '{{.Size}}\t{{.CreatedBy}}' w1-5-bad | head -n 5
docker history --format '{{.Size}}\t{{.CreatedBy}}' w1-5-good | head -n 5
docker run --rm w1-5-good id
```

```text
w1-5-good:latest -> 337MB
w1-5-bad:latest  -> 379MB

# w1-5-bad (RUN chown -R 사용: 21MB 레이어 2회 중복)
0B      USER appuser
21MB    RUN /bin/sh -c chown -R appuser:appgroup /app
21MB    COPY app.bin /app/app.bin

# w1-5-good (COPY --chown 사용: 21MB 레이어 1회)
0B      USER appuser
21MB    COPY --chown=appuser:appgroup app.bin /app/app.bin

# Non-root 실행 확인
uid=100(appuser) gid=101(appgroup) groups=101(appgroup)
```

20MB 파일 하나만 넣었는데도 `RUN chown -R` 방식은 레이어가 중복 기록되어 이미지가 42MB 더 커졌습니다(containerd 이미지 스토어의 압축·비압축 저장 특성 반영). 80MB짜리 Spring Boot JAR에서는 낭비가 훨씬 커지므로 반드시 `COPY --chown`을 사용합니다.

운영 이미지에서는 `addgroup -g 10001 -S appgroup && adduser -u 10001 -S appuser -G appgroup`처럼 **고정 숫자 UID/GID**를 지정하고 `USER 10001:10001`로 선언하면 Kubernetes의 `runAsNonRoot: true` 검증도 별도 수정 없이 통과합니다.

## 런타임 최소 권한: read-only와 cap-drop 실측

Non-root로 전환했더라도 컨테이너 루트 파일시스템에 쓰기 권한이 열려 있거나 불필요한 Linux Capability(`CAP_NET_RAW`, `CAP_CHOWN` 등)가 남아 있으면 공격 표면이 남습니다.

`--read-only`로 루트 파일시스템을 읽기 전용으로 잠그고, JVM 임시 파일이 필요한 `/tmp`만 메모리 기반 `--tmpfs`로 마운트한 뒤 `--cap-drop=ALL`로 모든 커널 Capability를 제거해 동작을 확인했습니다.

```bash
docker run --rm \
  --read-only \
  --tmpfs /tmp:rw,noexec,nosuid \
  --cap-drop=ALL \
  w1-5-good sh -c '
    touch /app/test 2>&1 || true
    touch /tmp/test && ls -l /tmp/test
    grep CapEff /proc/self/status
  '
```

```text
touch: cannot touch '/app/test': Read-only file system
-rw-r--r-- 1 appuser appgroup 0 Dec 18 08:20 /tmp/test
CapEff: 0000000000000000
```

`/app` 경로 쓰기는 커널이 `Read-only file system`으로 차단했고, `/tmp`만 `appuser` 소유로 임시 쓰기가 허용되었으며, 유효 Capability(`CapEff`)가 `0000000000000000`으로 완전히 비워진 것을 확인했습니다.

> Non-root 컨테이너는 1024 미만 특권 포트(80, 443)를 기본으로 바인딩할 수 없습니다. 애플리케이션은 8080 같은 비특권 포트에서 리스닝하고, 외부 80/443 포트는 호스트의 `-p 80:8080` 매핑이나 앞단 리버스 프록시(Nginx, Envoy)에서 처리합니다.
{: .prompt-info }

## Trivy로 이미지 CVE 스캔 및 CI 게이트 실측

이미지 하드닝을 마쳤더라도 베이스 OS 패키지(`musl`, `openssl`, `busybox`)나 JAR 의존성에 알려진 취약점(CVE)이 남아 있으면 배포 전에 걸러야 합니다. 로컬에 설치된 `Trivy 0.77.0`으로 구형 베이스 이미지(`nginx:1.25-alpine`)와 최신 런타임 이미지(`eclipse-temurin:21-jre-alpine`)를 스캔해 종료 코드와 검출 건수를 비교했습니다.

```bash
# 1) 구형 이미지 (HIGH, CRITICAL 차단)
trivy image --quiet --severity HIGH,CRITICAL --exit-code 1 nginx:1.25-alpine
echo "exit_code=$?"

# 2) 최신 런타임 이미지 (HIGH, CRITICAL 차단)
trivy image --quiet --severity HIGH,CRITICAL --exit-code 1 eclipse-temurin:21-jre-alpine
echo "exit_code=$?"

# 3) 실무 초기 도입 기준 (수정 패치가 존재하는 CRITICAL만 우선 차단)
trivy image --quiet --severity CRITICAL --ignore-unfixed --exit-code 1 eclipse-temurin:21-jre-alpine
echo "exit_code=$?"
```

```text
# nginx:1.25-alpine (HIGH, CRITICAL)
Total: 20 (HIGH: 17, CRITICAL: 3)
exit_code=1

# eclipse-temurin:21-jre-alpine (HIGH, CRITICAL)
Total: 19 (HIGH: 19, CRITICAL: 0)
exit_code=1

# eclipse-temurin:21-jre-alpine (CRITICAL, --ignore-unfixed)
Total: 0
exit_code=0
```

주목할 지점은 최신 공식 이미지인 `eclipse-temurin:21-jre-alpine`에서도 `HIGH` 등급 취약점이 19건 검출되어 `--severity HIGH,CRITICAL --exit-code 1`을 곧바로 적용하면 CI가 실패한다는 사실입니다. 실무에서 보안 게이트를 도입할 때는 처음부터 모든 `HIGH`를 막아 배포를 중단시키기보다 다음처럼 단계적으로 강화하는 편이 현실적입니다.

- **1단계**: `--severity CRITICAL --ignore-unfixed --exit-code 1`로 패치가 나온 치명 취약점만 즉시 차단
- **2단계**: `HIGH` 등급은 SARIF 리포트로 GitHub Security 탭에 업로드해 주기적으로 베이스 이미지·의존성 갱신
- **3단계**: 안정화 후 `--severity HIGH,CRITICAL --ignore-unfixed --exit-code 1`로 게이트 상향

GitHub Actions 파이프라인에는 `aquasecurity/trivy-action`으로 동일 조건을 연결할 수 있습니다.

```yaml
# .github/workflows/ci-security.yml (발췌)
- name: Scan Docker image for fixed CRITICAL vulnerabilities
  uses: aquasecurity/trivy-action@0.28.0
  with:
    image-ref: 'my-org/order-service:${{ github.sha }}'
    format: 'table'
    exit-code: '1'
    ignore-unfixed: true
    severity: 'CRITICAL'
```

## 운영 적용 체크리스트

- **고정 숫자 UID/GID 사용**: `USER 10001:10001`처럼 숫자로 선언해 Docker와 Kubernetes `SecurityContext`([Kubernetes NetworkPolicy와 RBAC·SecurityContext 최소 권한 격리](/posts/kubernetes-networkpolicy-rbac-securitycontext-isolation/)) 양쪽에서 비루트 검증을 통과시킵니다.
- **`RUN chown -R` 대신 `COPY --chown`**: OverlayFS 중복 레이어 생성으로 인한 이미지 용량 증가를 막습니다.
- **`read_only: true` + `tmpfs` + `cap_drop: [ALL]`**: Compose나 Kubernetes 배포 매니페스트에서 루트 파일시스템 쓰기와 불필요한 커널 권한을 기본 차단합니다.
- **Trivy 게이트는 `--ignore-unfixed`와 함께 단계적 적용**: 업스트림 패치가 아직 없는 취약점 때문에 긴급 핫픽스 배포가 막히지 않도록 정책을 분리합니다.

## 참고 자료

- [Docker 공식 문서 — Dockerfile `USER` 및 `COPY --chown` 레퍼런스](https://docs.docker.com/reference/dockerfile/#copy---chown---chmod)
- [Docker 공식 문서 — Security best practices](https://docs.docker.com/build/building/best-practices/#user)
- [Aqua Security Trivy 공식 문서 — Container Image Scanning](https://trivy.dev/latest/docs/target/container_image/)
