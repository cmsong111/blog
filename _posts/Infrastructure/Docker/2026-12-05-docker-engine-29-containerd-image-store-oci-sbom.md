---
title: "Docker Engine 29의 containerd 이미지 스토어와 OCI 레이어·SBOM 확인하기"
description: "Docker Engine 29의 containerd image store에서 멀티 플랫폼 이미지·SBOM 로컬 저장, Lazy Unpacking 디스크 변화, OCI Image Layout 확인 방법과 overlay2 전환 시 주의사항을 정리합니다."
date: 2026-12-05 09:00:00 +0900
tags: [docker, storage, security, build-tools]
alt_url: /en/posts/docker-engine-29-containerd-image-store-oci-sbom/
mermaid: true
---

> Docker Engine 29 신규 설치부터 기본값이 된 `containerd image store`는 멀티 플랫폼 이미지와 SBOM·Provenance를 원격 푸시 없이 로컬 단일 태그에 저장합니다. 실제 Engine `29.9.3` 환경에서 압축 Blob과 Unpacked Snapshot의 이중 저장 구조, Lazy Unpacking 디스크 변화, `docker save` OCI 레이아웃 파싱 결과를 확인했습니다.

> 본 글의 모든 명령과 실측 수치는 macOS(`darwin/arm64`) 위 Docker Desktop `4.100.1`, Docker Engine `29.9.3`(`linux/arm64`), `containerd v2.4.2`, `buildx v0.38.1`(BuildKit `v0.34.2`) 환경에서 확인한 결과입니다.
{: .prompt-info }

## containerd image store 활성화 여부와 내부 구조

기존 Docker의 `overlay2` graphdriver는 이미지를 풀거나 빌드할 때 압축을 푼 파일시스템 레이어와 단일 플랫폼 매니페스트만 보관했습니다. 반면 `containerd image store`가 활성화되면 Docker는 이미지의 메타데이터·원본 압축 데이터와 실행용 파일시스템을 두 계층으로 분리해 관리합니다.

현재 Docker 데몬이 `containerd image store`를 사용하는지 확인하려면 `docker info`에서 `Storage Driver`와 `driver-type`을 조회합니다.

```bash
docker info | grep -E "Server Version|Storage Driver|driver-type"
```

```text
 Server Version: 29.9.3
 Storage Driver: overlayfs
  driver-type: io.containerd.snapshotter.v1
```

기존 `overlay2` 대신 `Storage Driver: overlayfs`와 `driver-type: io.containerd.snapshotter.v1`이 출력되면 `containerd image store`가 켜진 상태입니다. 이 구조에서 이미지는 아래 흐름으로 저장되고 실행됩니다.

```mermaid
flowchart TD
    A["buildx --load"] --> B["containerd 스토어"]
    B --> C["Content Store (압축 Blob·SBOM)"]
    B --> D["Overlayfs Snapshotter"]
    C -.->|"실행 시점 Unpack"| D
    D --> E["컨테이너 루트 파일시스템"]
```

- **Content Store**: 압축된 OCI 레이어 blob, 멀티 플랫폼 **OCI Image Index**, SBOM·Provenance 같은 **Attestation Manifest**를 원본 그대로 보관합니다.
- **Overlayfs Snapshotter**: 컨테이너를 실제로 띄울 때 필요한 플랫폼의 압축 레이어만 풀어 실행용 파일시스템 스냅샷으로 준비합니다.

이 분리 덕분에 원격 레지스트리에 올리지 않고도 로컬에서 멀티 플랫폼 이미지와 보안 증명 자료를 유지할 수 있지만, 동시에 압축본과 비압축본이 디스크에 함께 남는 구조적 특성이 생깁니다.

## 로컬 멀티 플랫폼 빌드와 OCI Image Index 저장

기존 `overlay2` 환경에서는 [Docker Buildx 멀티 아키텍처 이미지 빌드](/posts/docker-buildx-multi-arch-arm64-amd64/)에서처럼 별도 `docker-container` 빌더를 만들고 `--push`로 원격 레지스트리에 올려야 멀티 플랫폼 매니페스트 리스트를 보존할 수 있었습니다. `--load`로 로컬에 가져오려 하면 단일 플랫폼만 허용되었기 때문입니다.

`containerd image store`가 켜져 있으면 기본 `docker` 드라이버에서 바로 멀티 플랫폼 이미지와 SBOM·Provenance를 로컬 단일 태그에 저장할 수 있습니다. 먼저 아키텍처별 실행 결과를 확인하기 위한 최소 `Dockerfile`을 작성합니다.

```dockerfile
# /tmp/cn-exp-d12/Dockerfile
FROM alpine:3.21
RUN apk add --no-cache curl \
    && mkdir -p /app \
    && echo "hello from containerd image store ($(uname -m))" > /app/info.txt
CMD ["cat", "/app/info.txt"]
```

이제 `linux/amd64`와 `linux/arm64` 두 플랫폼을 동시에 빌드하면서 `--sbom=true`, `--provenance=mode=min`, `--load` 옵션을 함께 전달합니다.

```bash
docker buildx build \
  --platform linux/amd64,linux/arm64 \
  --sbom=true \
  --provenance=mode=min \
  -t cn-d12-demo:1.0 \
  --load \
  /tmp/cn-exp-d12
```

실험 환경에서는 BuildKit이 `docker/buildkit-syft-scanner:stable-1`을 자동으로 실행해 6.6초 만에 로컬 스토어 저장을 마쳤습니다. 저장된 트리 구조는 `docker image ls --tree`로 확인합니다.

```bash
docker image ls --tree cn-d12-demo:1.0
```

```text
IMAGE                ID             DISK USAGE   CONTENT SIZE   EXTRA
cn-d12-demo:1.0      3cdac7abb5c1       26.5MB         12.5MB
├─ linux/amd64       4c430904713e       5.94MB         5.94MB
└─ linux/arm64       ba0e1b68c736       20.3MB         6.28MB
```

단일 태그 `cn-d12-demo:1.0` 아래에 `linux/amd64`와 `linux/arm64` 두 플랫폼이 함께 묶여 있습니다. 여기서 한 가지 주의할 점은 Docker `29.9.3`의 `docker image ls --tree`(실험적 옵션) 출력에는 실행 가능한 플랫폼 행만 표시되고, `unknown/unknown` 플랫폼으로 붙는 Attestation Manifest 행은 UI에서 생략된다는 사실입니다.

실제로 상단 `CONTENT SIZE`(`12.5MB`)를 보면 두 플랫폼 합계(`5.94MB + 6.28MB = 12.22MB`)보다 약 `0.24MB` 더 큽니다. 이 차이가 바로 OCI Image Index와 2개의 Attestation Manifest(SBOM·Provenance) 용량입니다.

단일 플랫폼 이미지에서도 Attestation 유무에 따라 저장 구조가 달라집니다. 같은 `Dockerfile`을 `linux/arm64` 단일 플랫폼으로 빌드해 비교해 보았습니다.

```bash
docker buildx build --platform linux/arm64 --sbom=false --provenance=false -t cn-d12-single:1.0 --load /tmp/cn-exp-d12
docker buildx build --platform linux/arm64 --sbom=true --provenance=mode=min -t cn-d12-single-att:1.0 --load /tmp/cn-exp-d12
docker image ls --tree "cn-d12-single*"
```

```text
IMAGE                   ID             DISK USAGE   CONTENT SIZE   EXTRA
cn-d12-single-att:1.0   fbd2a52f5f53       20.4MB          6.4MB
└─ linux/arm64          ba0e1b68c736       20.3MB         6.28MB

cn-d12-single:1.0       ba0e1b68c736       20.3MB         6.28MB
└─ linux/arm64          ba0e1b68c736       20.3MB         6.28MB
```

- `cn-d12-single:1.0` (`--sbom=false --provenance=false`): 최상위 미디어 타입이 `application/vnd.oci.image.manifest.v1+json`(`ba0e1b68c736`)입니다.
- `cn-d12-single-att:1.0` (`--sbom=true --provenance=mode=min`): 플랫폼은 하나뿐이지만 Attestation을 함께 묶기 위해 최상위가 `application/vnd.oci.image.index.v1+json`(`fbd2a52f5f53`)으로 감싸집니다.

## 이중 저장과 Lazy Unpacking 디스크 사용량 실측

앞선 빌드 직후 출력에서 `linux/amd64`는 `DISK USAGE 5.94MB`와 `CONTENT SIZE 5.94MB`가 정확히 같았습니다. 반면 호스트 아키텍처인 `linux/arm64`는 `CONTENT SIZE 6.28MB`에 비해 `DISK USAGE`가 `20.3MB`로 약 3.2배 큽니다.

이유는 **Lazy Unpacking** 때문입니다. `containerd image store`는 비호스트 아키텍처(`linux/amd64`)의 압축된 Content Blob만 저장해 두고, 실제로 그 플랫폼의 컨테이너를 실행할 때까지 overlayfs 스냅샷을 풀지 않습니다. 두 플랫폼 컨테이너를 각각 한 번씩 실행한 뒤 디스크 사용량 변화를 확인했습니다.

```bash
docker run --rm --name cn-d12-arm64 cn-d12-demo:1.0
docker run --rm --name cn-d12-amd64 --platform linux/amd64 cn-d12-demo:1.0
docker image ls --tree cn-d12-demo:1.0
```

```text
hello from containerd image store (aarch64)
hello from containerd image store (x86_64)

IMAGE                ID             DISK USAGE   CONTENT SIZE   EXTRA
cn-d12-demo:1.0      3cdac7abb5c1         40MB         12.5MB
├─ linux/amd64       4c430904713e       19.5MB         5.94MB
└─ linux/arm64       ba0e1b68c736       20.3MB         6.28MB
```

`linux/amd64` 컨테이너를 실행하자마자 해당 플랫폼의 `DISK USAGE`가 `5.94MB`에서 `19.5MB`로 `+13.52MB` 늘었고, 전체 이미지 점유 용량도 `26.5MB`에서 `40MB`로 증가했습니다. `CONTENT SIZE`는 `12.5MB` 그대로 유지됩니다.

실제 바이트 단위로 분해해 보면 `DISK USAGE`가 압축 Content Blob과 Unpacked Snapshot의 합임을 정확히 확인할 수 있습니다.

| 구성 요소 | 압축 Content Blob (`CONTENT SIZE`) | Unpacked Snapshot (실행 후) | 합계 (`DISK USAGE`) |
| :--- | ---: | ---: | ---: |
| `linux/amd64` (manifest + config + 2 layers) | `5,937,890 B` (`5.94 MB`) | `0 B` → `13,520,896 B` (`13.52 MB`) | `5.94 MB` → `19.5 MB` |
| `linux/arm64` (manifest + config + 2 layers) | `6,283,955 B` (`6.28 MB`) | `13,991,936 B` (`13.99 MB`) | `20.3 MB` |
| OCI Image Index + Attestations 2개 (SBOM + Provenance) | `240,470 B` (`0.24 MB`) | `0 B` (언팩 대상 아님) | `0.24 MB` |
| **전체 (`cn-d12-demo:1.0`)** | **`12,462,315 B` (`12.5 MB`)** | **`13.99 MB` → `27.51 MB`** | **`26.5 MB` → `40 MB`** |

이 수치는 `alpine:3.21`에 `curl`을 추가한 최소 이미지 기준입니다. 실제 서비스 이미지에서는 레이어 압축률과 파일 구성에 따라 `CONTENT SIZE` 대비 `DISK USAGE` 배율이 달라집니다.

## OCI Image Layout에서 SBOM과 Provenance 확인하기

멀티 플랫폼 이미지의 매니페스트나 Attestation을 확인할 때 흔히 `docker buildx imagetools inspect`나 `docker manifest inspect`를 먼저 시도합니다. 하지만 원격 레지스트리에 푸시하지 않은 로컬 전용 태그에 이 두 명령을 실행하면 원격 조회를 시도하다 `EXIT=1`(`pull access denied` 또는 `unauthorized`)로 실패합니다.

로컬 스토어에 있는 이미지의 플랫폼별 메타데이터를 보려면 `docker image inspect --platform`을 사용하고, OCI Image Index 전체와 SBOM·Provenance 원본을 꺼내려면 `docker save`로 OCI Image Layout을 내보내야 합니다.

```bash
docker image inspect --platform linux/amd64 cn-d12-demo:1.0 \
  --format 'Arch={{.Architecture}} Size={{.Size}}'

mkdir -p /tmp/cn-exp-d12/oci-export
docker save cn-d12-demo:1.0 -o /tmp/cn-exp-d12/cn-d12-demo.tar
tar -xf /tmp/cn-exp-d12/cn-d12-demo.tar -C /tmp/cn-exp-d12/oci-export
ls -la /tmp/cn-exp-d12/oci-export
```

`docker save` 아카이브를 풀면 표준 **OCI Image Layout** 디렉터리(`oci-layout`, `index.json`, 16개 파일이 담긴 `blobs/sha256/`)와 하위 호환용 `manifest.json`이 생성됩니다. `index.json`이 가리키는 OCI Image Index(`blobs/sha256/3cdac7abb5c1...`)를 열어 보면 `--tree` 출력에서는 숨겨져 있던 `unknown/unknown` Attestation Manifest 2개를 확인할 수 있습니다.

```json
{
  "schemaVersion": 2,
  "mediaType": "application/vnd.oci.image.index.v1+json",
  "manifests": [
    {
      "mediaType": "application/vnd.oci.image.manifest.v1+json",
      "digest": "sha256:4c430904713e186a3a0687be605e50c83baa7335cdebc9430867cbaf83fbc026",
      "size": 673,
      "platform": { "architecture": "amd64", "os": "linux" }
    },
    {
      "mediaType": "application/vnd.oci.image.manifest.v1+json",
      "digest": "sha256:ba0e1b68c736347f2c655e281893c9c181bd3feda13fec4c9b6412cd198ffb6a",
      "size": 673,
      "platform": { "architecture": "arm64", "os": "linux" }
    },
    {
      "mediaType": "application/vnd.oci.image.manifest.v1+json",
      "digest": "sha256:b7cd1e6b84a40cdc94799eac710ea142adfbaf88ce41c90d177f166a230c4f15",
      "size": 1109,
      "annotations": {
        "vnd.docker.reference.digest": "sha256:4c430904713e186a3a0687be605e50c83baa7335cdebc9430867cbaf83fbc026",
        "vnd.docker.reference.type": "attestation-manifest"
      },
      "platform": { "architecture": "unknown", "os": "unknown" }
    },
    {
      "mediaType": "application/vnd.oci.image.manifest.v1+json",
      "digest": "sha256:37658fd381965eb1789dfe8edb704608536e6ebe0d80a7f159d9e27ed8b11123",
      "size": 1109,
      "annotations": {
        "vnd.docker.reference.digest": "sha256:ba0e1b68c736347f2c655e281893c9c181bd3feda13fec4c9b6412cd198ffb6a",
        "vnd.docker.reference.type": "attestation-manifest"
      },
      "platform": { "architecture": "unknown", "os": "unknown" }
    }
  ]
}
```

각 Attestation Manifest 안에는 `application/vnd.in-toto+json` 레이어가 2개씩 들어 있습니다. 첫 번째 레이어(`predicateType: https://spdx.dev/Document`)에는 Syft 스캐너(`syft-v1.57.2`)가 추출한 **SPDX 2.3 SBOM**이 담겨 있으며, 이번 `linux/arm64` 이미지 기준 총 25개의 Alpine 패키지가 아키텍처별 `purl`·`cpe23Type`과 함께 기록되었습니다. 아래는 실제 `predicate` 내부의 핵심 메타데이터와 주요 패키지 5개를 요약 발췌한 구조입니다.

```json
{
  "_type": "https://in-toto.io/Statement/v1",
  "predicateType": "https://spdx.dev/Document",
  "subject": [
    {
      "name": "pkg:docker/cn-d12-demo@1.0?platform=linux%2Farm64",
      "digest": { "sha256": "ba0e1b68c736347f2c655e281893c9c181bd3feda13fec4c9b6412cd198ffb6a" }
    }
  ],
  "spdxVersion": "SPDX-2.3",
  "creationInfo": {
    "creators": [
      "Organization: Anchore, Inc",
      "Tool: syft-v1.57.2",
      "Tool: buildkit-v0.34.2"
    ]
  },
  "samplePackages": [
    { "name": "alpine-baselayout", "versionInfo": "3.6.8-r1", "purl": "pkg:apk/alpine/alpine-baselayout@3.6.8-r1?arch=aarch64&distro=alpine-3.21.10" },
    { "name": "busybox", "versionInfo": "1.37.0-r14" },
    { "name": "musl", "versionInfo": "1.2.5-r12", "purl": "pkg:apk/alpine/musl@1.2.5-r12?arch=aarch64&distro=alpine-3.21.10" },
    { "name": "curl", "versionInfo": "8.14.1-r3", "purl": "pkg:apk/alpine/curl@8.14.1-r3?arch=aarch64&distro=alpine-3.21.10" },
    { "name": "libcurl", "versionInfo": "8.14.1-r3" }
  ]
}
```

두 번째 레이어(`predicateType: https://slsa.dev/provenance/v1`)는 **SLSA v1 Provenance**로, 어떤 베이스 이미지(`alpine:3.21`의 정확한 digest)와 빌더 환경(`dockerfileVersion: 1.28.0`)에서 빌드되었는지 추적합니다.

```json
{
  "_type": "https://in-toto.io/Statement/v1",
  "predicateType": "https://slsa.dev/provenance/v1",
  "predicate": {
    "buildDefinition": {
      "buildType": "https://github.com/moby/buildkit/blob/master/docs/attestations/slsa-definitions.md",
      "resolvedDependencies": [
        {
          "uri": "pkg:docker/alpine@3.21?platform=linux%2Farm64",
          "digest": { "sha256": "bc21487101ae47172509130ee1092cc273a831968d64b617776d1f69c81e42ab" }
        }
      ],
      "internalParameters": {
        "builderPlatform": "linux/arm64",
        "dockerfileVersion": "1.28.0",
        "targetPlatform": "linux/arm64"
      }
    }
  }
}
```

이처럼 빌드 산출물 자체에 SBOM과 Provenance가 내장되면, [Docker Non-root 격리와 Trivy 보안 스캔](/posts/docker-security-non-root-trivy/) 같은 취약점 검증 파이프라인에서 이미지 외부의 별도 메타데이터 없이도 정확한 패키지 목록과 빌드 출처를 대조할 수 있습니다.

## overlay2 비교와 Engine 29 전환 시 주의사항

기존 `overlay2` graphdriver와 `containerd image store`의 구조적 차이를 정리하면 다음과 같습니다.

| 비교 항목 | 기존 `overlay2` graphdriver | `containerd image store` (`overlayfs`) |
| :--- | :--- | :--- |
| **로컬 멀티 플랫폼 저장 (`--load`)** | 불가 (단일 플랫폼만 허용, 원격 푸시 필요) | 가능 (단일 태그 아래 OCI Image Index 유지) |
| **로컬 SBOM·Provenance 보존** | 불가 (로컬 로드 시 Attestation 유실) | 가능 (Content Store에 `in-toto` blob 보존) |
| **디스크 저장 방식** | 비압축 레이어 중심 저장 | 압축 Content Blob + Unpacked Snapshot 이중 저장 |
| **비호스트 플랫폼 전개** | 해당 없음 | Lazy Unpacking (실행 시점까지 압축본만 유지) |
| **`docker save` 출력 포맷** | 레거시 Docker save tar (`manifest.json`) | 표준 OCI Image Layout (`oci-layout`, `index.json`, `blobs/`) |

모든 환경에서 즉시 전환하는 것이 항상 유리하지는 않습니다. 디스크 여유 공간이 빠듯한 소형 VPS나 임시 CI 러너에서는 압축 Blob과 Unpacked Snapshot의 이중 저장 때문에 이미지당 로컬 디스크 점유가 늘어납니다. 또한 `/var/lib/docker/overlay2` 내부 경로를 직접 훑는 레거시 백업·모니터링 스크립트가 운영 중이라면 경로 구조 변경으로 스크립트가 깨지므로 사전 점검이 필요합니다.

> **Engine 29 신규 설치 vs 업그레이드 기본값과 전환 시 격리 주의 (공식 문서 기준)**
> 본 글의 실험 환경은 Docker Desktop에서 이미 `containerd image store`가 활성화된 상태여서 `overlay2`에서의 수동 전환 테스트는 직접 실행하지 않았습니다. Docker Engine 29 공식 문서에 따르면 29.0 **신규 설치**는 `containerd image store`가 기본값이지만, 기존 `overlay2` 서버에서 **업그레이드**한 환경은 호환성을 위해 `overlay2`를 유지합니다.
>
> 기존 리눅스 서버에서 `/etc/docker/daemon.json`에 `{"features": {"containerd-snapshotter": true}}`를 추가해 전환하면 저장소 백엔드가 분리되므로 **전환 직후 기존 `overlay2` 이미지와 컨테이너가 목록에 보이지 않습니다.** 설정을 되돌리면 기존 목록이 다시 나타나지만, 운영 서버 전환 전에는 반드시 이미지 재배포 및 볼륨 백업 계획을 세워야 합니다.
{: .prompt-warning }

## 정리

`containerd image store`는 로컬 빌드·검증 흐름을 OCI 표준에 맞추는 대신 디스크 이중 저장이라는 트레이드오프를 동반합니다. 운영 서버나 CI 환경에 적용하기 전에 아래 항목을 먼저 점검하면 안전합니다.

- `docker info`에서 `Storage Driver: overlayfs`와 `driver-type: io.containerd.snapshotter.v1` 출력 여부 확인
- 로컬 전용 멀티 플랫폼 이미지의 매니페스트·SBOM 검증이 필요할 때 `imagetools inspect` 대신 `docker image inspect --platform`과 `docker save` 경로 준비
- CI 러너와 개발 장비의 디스크 여유 용량을 압축 Blob + Unpacked Snapshot 기준으로 산정하고 주기적 `docker image prune` 정책 수립
- 기존 `overlay2` 리눅스 서버를 수동 전환할 경우 기존 이미지·컨테이너가 분리되는 점을 반영해 유지보수 창구와 롤백 절차 확보

멀티 플랫폼 이미지 빌드 파이프라인과 `$BUILDPLATFORM` 교차 컴파일 전략은 [Docker Buildx를 활용한 멀티 아키텍처(ARM64/AMD64) 이미지 빌드](/posts/docker-buildx-multi-arch-arm64-amd64/)에서 이어서 확인할 수 있습니다.

{% linkpreview "https://docs.docker.com/engine/storage/containerd/" %}

{% linkpreview "https://docs.docker.com/engine/release-notes/29.0/" %}

{% linkpreview "https://docs.docker.com/build/metadata/attestations/" %}
