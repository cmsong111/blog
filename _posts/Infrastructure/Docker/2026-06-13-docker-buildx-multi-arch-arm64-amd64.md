---
title: "Docker Buildx를 활용한 멀티 아키텍처(ARM64/AMD64) 이미지 빌드"
description: "Apple Silicon(ARM64)에서 빌드한 이미지를 x86_64(AMD64) 서버에 배포할 때 발생하는 exec format error 원인을 정리하고, Docker Buildx 멀티 플랫폼 빌드와 교차 컴파일 전략을 실측합니다."
date: 2026-06-13 12:00:00 +0900
tags: [docker, ci-cd, github-actions, build-tools]
alt_url: /en/posts/docker-buildx-multi-arch-arm64-amd64/
mermaid: true
---

> Apple Silicon Mac(`arm64`)에서 기본 `docker build`로 만든 이미지를 Linux x86_64(`amd64`) 서버에 배포하면 컨테이너가 `exec format error`로 즉시 종료됩니다. Docker Buildx로 단일 태그 아래 `linux/amd64`와 `linux/arm64` 이미지를 함께 패키징하고, `$BUILDPLATFORM` 교차 빌드 패턴까지 로컬에서 확인했습니다.

> 본 글의 실행 결과는 Docker Engine `29.9.3` (`linux/arm64`, containerd image store 활성), Docker Buildx `v0.38.1`, `alpine:3.21` 환경에서 확인했습니다.
{: .prompt-info }

## exec format error와 OCI Image Index 구조

컨테이너 이미지는 호스트 커널을 공유하므로 내부 바이너리의 CPU 명령어 집합(ISA)이 호스트 CPU 아키텍처와 일치해야 합니다. `arm64` 머신에서 기본 `docker build`를 실행하면 ARM64 바이너리가 담긴 단일 아키텍처 이미지가 만들어지며, 이를 `amd64` 서버에서 실행하면 커널이 ELF 바이너리를 해석하지 못해 `exec /bin/sh: exec format error`가 발생합니다.

해결책은 하나의 이미지 태그(`my-org/app:1.0`) 뒤에 아키텍처별 이미지를 묶어 주는 **OCI Image Index(Manifest List)**입니다.

```mermaid
flowchart TD
    Tag["my-org/app:1.0<br/>(OCI Image Index / Manifest List)"]
    Tag -->|"linux/amd64"| AMD["AMD64 이미지 매니페스트<br/>(x86_64 서버 / AWS EC2)"]
    Tag -->|"linux/arm64"| ARM["ARM64 이미지 매니페스트<br/>(Apple Silicon / AWS Graviton)"]
```

클라이언트가 `docker pull my-org/app:1.0`을 호출하면 Docker Engine은 자신의 CPU 아키텍처에 맞는 매니페스트만 자동으로 내려받습니다.

## Buildx 멀티 플랫폼 빌드와 로컬 저장 실측

멀티 아키텍처 이미지를 만들 때 `FROM --platform=$BUILDPLATFORM`을 빌더 스테이지에 지정하면, 컴파일 단계는 에뮬레이션(QEMU) 없이 **호스트의 네이티브 CPU 속도로 실행**하고, `TARGETOS`·`TARGETARCH` 인자만 받아 최종 런타임 스테이지에 복사할 수 있습니다.

```dockerfile
# Dockerfile (네이티브 빌더 + 멀티 아키텍처 런타임)
FROM --platform=$BUILDPLATFORM alpine:3.21 AS builder
ARG TARGETOS TARGETARCH
RUN mkdir -p /out && printf "built for %s/%s\n" "$TARGETOS" "$TARGETARCH" > /out/arch.txt

FROM alpine:3.21
COPY --from=builder /out/arch.txt /arch.txt
CMD ["cat", "/arch.txt"]
```

Docker Engine 29의 기본 저장소인 `containerd image store`가 활성화된 환경에서는 원격 레지스트리에 `--push`하지 않고도 `--load`로 멀티 플랫폼 Manifest List를 로컬에 바로 저장해 검증할 수 있습니다.

```bash
docker buildx version
docker buildx build --platform linux/amd64,linux/arm64 -t w2-13-multi:test --load .
docker image inspect w2-13-multi:test --format 'Id={{.Id}} Arch={{.Architecture}} Os={{.Os}}'
docker run --rm --platform linux/arm64 w2-13-multi:test
docker run --rm --platform linux/amd64 w2-13-multi:test
```

```text
github.com/docker/buildx v0.38.1
#11 exporting manifest list sha256:607efcc1484db85918e51d689df3c6d183bcec24f9f62852576ffad53f4ba22d done
Id=sha256:607efcc1484db85918e51d689df3c6d183bcec24f9f62852576ffad53f4ba22d Arch=arm64 Os=linux
# --platform linux/arm64 실행 출력
built for linux/arm64
# --platform linux/amd64 실행 출력
built for linux/amd64
```

같은 태그 `w2-13-multi:test`를 `--platform`만 바꿔 실행했을 때 각각 `built for linux/arm64`와 `built for linux/amd64`가 정확히 출력되었습니다. `containerd image store`가 로컬에서 OCI Image Index와 Attestation을 저장하는 내부 구조는 [Docker Engine 29의 containerd 이미지 스토어와 OCI 레이어·SBOM 확인하기](/posts/docker-engine-29-containerd-image-store-oci-sbom/)에서 자세히 다뤘습니다.

> 기존 `overlay2` 스토리지 드라이버(구형 Docker Engine 또는 업그레이드 환경)에서는 `docker buildx build --platform linux/amd64,linux/arm64 --load`가 실패합니다. 이 경우 `docker-container` 드라이버 빌더를 생성하고 `--push`로 원격 레지스트리에 직접 푸시해야 합니다.
{: .prompt-warning }

## JVM·Go 프로젝트의 QEMU 속도 저하 피하기

Buildx는 다른 아키텍처의 `RUN` 명령을 실행할 때 QEMU 사용자 모드 에뮬레이션을 사용합니다. JVM 기반 Gradle 빌드나 Rust 컴파일을 QEMU 위에서 돌리면 네이티브 대비 5~10배 이상 느려집니다.

언어별 권장 회피 전략은 다음과 같습니다.

| 스택 | 권장 교차 빌드 방식 | 핵심 원리 |
| :--- | :--- | :--- |
| **Java / Kotlin (Spring Boot)** | `FROM --platform=$BUILDPLATFORM eclipse-temurin:21-jdk AS builder` | 바이트코드(JAR)는 CPU 아키텍처에 무관하므로 호스트 네이티브 JDK로 1회만 빌드하고, 최종 JRE 런타임 스테이지만 `amd64`·`arm64`로 복사 |
| **Go** | `FROM --platform=$BUILDPLATFORM golang:1.24 AS builder` + `GOOS=$TARGETOS GOARCH=$TARGETARCH go build` | Go 컴파일러 자체의 교차 컴파일 기능 활용 (QEMU 불필요) |
| **C/C++ / 네이티브 확장(Python, Node)** | CI 네이티브 러너 매트릭스 (`ubuntu-latest` + `ubuntu-24.04-arm`) 후 `docker buildx imagetools create`로 병합 | 에뮬레이션 없이 양쪽 아키텍처를 네이티브 속도로 병렬 빌드 |

Spring Boot 프로젝트라면 빌더 스테이지에 `--platform=$BUILDPLATFORM` 한 줄만 붙여도 QEMU 에뮬레이션 없이 `amd64`/`arm64` 양쪽 이미지를 단 한 번의 Gradle 빌드로 패키징할 수 있습니다.

### QEMU 에뮬레이션 vs 원격 네이티브 빌더 트레이드오프

멀티 아키텍처 CI를 설계할 때는 **QEMU 에뮬레이션**, **`$BUILDPLATFORM` 교차 빌드**, **원격·매트릭스 네이티브 빌더** 중 어디까지 투자할지 판단해야 합니다.

| 빌드 전략 | 구성 복잡도 | 빌드 속도 | 적합한 상황 |
| :--- | :---: | :---: | :--- |
| **QEMU 단일 러너** | 낮음 | 느림 (에뮬레이션 대상이 클수록 지연) | 셸 스크립트·단순 복사 위주의 경량 이미지 |
| **`$BUILDPLATFORM` 교차 빌드** | 낮음 | 빠름 (네이티브 컴파일) | Java/Kotlin, Go, 정적 프론트엔드 번들 |
| **네이티브 빌더 매트릭스 / 원격 Buildx 노드** | 중간~높음 | 가장 빠름 (양쪽 네이티브) | C/C++, Rust, 네이티브 확장이 많은 Python/Node 이미지 |

**QEMU 기반 멀티 아키텍처 빌드를 쓰지 말아야 하는 경우**도 명확합니다. 첫째, 로컬 개발·테스트 환경과 운영 서버가 모두 단일 아키텍처(`linux/amd64`)로 완전히 통일되어 있고 Graviton이나 ARM 개발 머신을 쓸 계획이 없다면, 불필요하게 양쪽 플랫폼을 빌드해 CI 시간과 레지스트리 저장 공간을 두 배로 늘릴 필요가 없습니다. 둘째, C/C++이나 Rust처럼 네이티브 컴파일 비용이 큰 프로젝트는 QEMU 위에서 돌리면 타임아웃과 메모리 부족이 잦아지므로, GitHub Actions의 ARM 네이티브 러너(`ubuntu-24.04-arm`)나 원격 Buildx 빌더 노드로 네이티브 빌드 후 `imagetools create`로 인덱스를 합치는 편이 안정적입니다.

## GitHub Actions 멀티 아키텍처 CI 파이프라인

GitHub Actions에서 `docker/setup-qemu-action`과 `docker/setup-buildx-action`을 조합해 멀티 아키텍처 이미지를 자동 푸시하는 표준 구성입니다.

```yaml
# .github/workflows/multi-arch.yml (발췌)
- name: Set up QEMU
  uses: docker/setup-qemu-action@v3

- name: Set up Docker Buildx
  uses: docker/setup-buildx-action@v3

- name: Build and push multi-arch image
  uses: docker/build-push-action@v6
  with:
    context: .
    platforms: linux/amd64,linux/arm64
    push: true
    tags: ghcr.io/my-org/order-service:${{ github.sha }}
    cache-from: type=gha
    cache-to: type=gha,mode=max
```

## 운영 점검 체크리스트

멀티 아키텍처 파이프라인을 배포 경로에 올리기 전에 아래 네 가지를 순서대로 확인합니다.

- [ ] **베이스 이미지의 멀티 아키텍처 지원 확인**: `docker buildx imagetools inspect eclipse-temurin:21-jre-alpine`으로 사용할 베이스 이미지가 `linux/amd64`와 `linux/arm64`를 모두 제공하는지 사전 확인합니다.
- [ ] **빌더 스테이지 `$BUILDPLATFORM` 고정**: Java/Kotlin·Go·프론트엔드 정적 빌드는 반드시 `FROM --platform=$BUILDPLATFORM`을 붙여 QEMU 병목을 없앱니다.
- [ ] **레지스트리 푸시 후 인덱스 검증**: 배포 전 `docker buildx imagetools inspect <image>:<tag>`로 양쪽 플랫폼 다이제스트가 모두 등록되었는지 확인합니다.
- [ ] **네이티브 확장 의존성 분리 검토**: C/C++·Rust·네이티브 Python/Node 패키지가 포함된 서비스는 QEMU 대신 네이티브 러너 매트릭스와 `imagetools create` 병합 전략으로 전환합니다.

## 참고 자료

{% linkpreview "https://docs.docker.com/build/building/multi-platform/" %}
{% linkpreview "https://docs.docker.com/reference/cli/docker/buildx/build/" %}
{% linkpreview "https://docs.docker.com/engine/storage/containerd/" %}
