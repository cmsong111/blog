---
title: "Docker overlay2 디스크 용량 폭증 진단과 로그 로테이션·정리 전략"
description: "Docker overlay2 쓰기 계층과 무제한 컨테이너 로그로 디스크가 차는 원인을 실측으로 진단하고, 로그 로테이션 설정과 Docker 29 기준 prune 정리 전략을 정리합니다."
date: 2026-12-04 09:00:00 +0900
tags: [docker, storage, logging, linux, troubleshooting]
alt_url: /en/posts/docker-disk-bloat-overlay2-log-rotation-cleanup/
mermaid: true
---

> Docker 호스트의 `/var/lib/docker`가 디스크를 가득 채웠을 때 `overlay2` 쓰기 계층과 무제한 컨테이너 로그 중 진짜 원인을 찾는 진단 순서를 실측으로 정리합니다. 파일 삭제 후에도 용량이 남는 3가지 조건, `json-file`·`local` 로그 드라이버 비교, 그리고 Docker Engine 29 기준 `prune` 명령의 안전한 삭제 경계까지 확인합니다.

> 본문의 파일시스템 경로와 정리 명령 실측은 격리된 Linux Docker Engine `29.10.1`(`docker:29-dind`, `--storage-driver=overlay2`, 기본 `json-file` 로깅)에서 수행했습니다. 쓰기 계층과 Named Volume 대조 및 라벨 필터 정리는 macOS Docker Desktop `4.100.1`(Engine `29.9.3`, `overlayfs`)에서도 동일하게 확인했습니다.
{: .prompt-info }

---

## 디스크 점유 진단 순서와 두 가지 계측 함정

호스트 디스크 사용률이 90%를 넘어가면 무작정 `docker system prune`부터 실행하기 쉽습니다. 하지만 어떤 영역이 공간을 차지하는지 먼저 분리하지 않으면 정작 원인은 남고 필요한 빌드 캐시만 지워지는 경우가 많습니다.

실무에서는 아래 순서로 범위를 좁히는 편이 가장 빠릅니다.

```mermaid
flowchart TD
    A["호스트 디스크 경고 (df -h)"] --> B["docker system df -v"]
    B --> C{"컨테이너 크기 큰가?"}
    C -->|"예"| D["overlay2 쓰기 계층 점검"]
    C -->|"아니오"| E["containers 로그 용량 점검"]
    E --> F["빌드 캐시·볼륨·열린 FD 확인"]
```

먼저 Docker CLI와 호스트 셸에서 아래 명령을 차례로 실행해 점유 비중을 확인합니다.

```bash
# 1. 이미지·컨테이너·볼륨·빌드 캐시 전체 비중 확인
docker system df -v

# 2. 실행/중지 컨테이너별 쓰기 계층 크기 확인
docker ps -a -s --format 'table {{.Names}}\t{{.Status}}\t{{.Size}}'

# 3. 컨테이너 표준출력 로그 파일 용량 확인 (호스트 root 권한 필요)
du -sh /var/lib/docker/containers/*/*-json.log 2>/dev/null | sort -hr | head -n 10
```

이 단계에서 자주 빠지는 계측 함정이 두 가지 있습니다.

첫째, `/var/lib/docker/overlay2` 전체에 `du -sh`를 실행하면 실제 사용량의 약 2배가 나옵니다. 실행 중인 컨테이너마다 `diff/` 디렉터리와 마운트된 통합 뷰인 `merged/`가 함께 잡혀 이중 집계되기 때문입니다. 실제 50MiB 파일을 컨테이너에 쓴 직후 실험에서도 `UpperDir`(`diff/`)은 `50.0M`이었지만 `/var/lib/docker/overlay2` 전체 `du -sh`는 `8.4M`에서 `116.9M`으로 뛰었습니다. 호스트에서 쓰기 계층 크기를 잴 때는 반드시 `docker inspect`로 얻은 `UpperDir` 경로만 대상으로 삼아야 합니다.

둘째, **`docker ps -a -s`와 `docker system df`는 컨테이너 로그 파일 용량을 전혀 집계하지 않습니다.** 뒤에서 확인할 실험에서도 `5.2M`짜리 `*-json.log`가 쌓인 컨테이너가 `docker ps -a -s`와 `docker system df` 모두에서 `0B`로 표시되었습니다. `system df`가 멀쩡한데 `/var/lib/docker`가 꽉 찼다면 `/var/lib/docker/containers/`의 로그 파일이 1순위 용의자입니다.

---

## overlay2 쓰기 계층 증가와 파일 삭제 후에도 용량이 남는 3가지 조건

컨테이너에 별도 볼륨을 마운트하지 않고 내부 경로에 임시 파일, 업로드 데이터, 애플리케이션 파일 로그를 쓰면 모든 변경분이 `overlay2`의 쓰기 계층(`UpperDir`)에 쌓입니다.

`alpine:3.21` 컨테이너 내부 `/tmp/blob.bin`에 50MiB를 쓰는 경우와, Named Volume(`cn-d11-vol`)을 `/data`에 마운트해 같은 50MiB를 쓰는 경우를 대조해 보았습니다. 볼륨과 바인드 마운트의 기본 구조가 궁금하다면 [Docker 볼륨과 바인드 마운트 차이점 및 권한(Permission) 문제 해결](/posts/docker-volume-bind-mount-permission/)에서 스토리지 3축을 먼저 확인해도 좋습니다.

```bash
# 1) 볼륨 없는 컨테이너 쓰기 계층에 50MiB 생성
docker run -d --name cn-d11-rw alpine:3.21 sleep 3600
UPPER_DIR=$(docker inspect --format '{{.GraphDriver.Data.UpperDir}}' cn-d11-rw)
docker exec cn-d11-rw dd if=/dev/zero of=/tmp/blob.bin bs=1M count=50
docker ps -s --filter name=cn-d11-rw --format 'table {{.Names}}\t{{.Status}}\t{{.Size}}'
du -sh "$UPPER_DIR"

# 2) Named Volume 대조군
docker volume create cn-d11-vol
docker run -d --name cn-d11-vol-app -v cn-d11-vol:/data alpine:3.21 sleep 3600
docker exec cn-d11-vol-app dd if=/dev/zero of=/data/blob.bin bs=1M count=50
docker ps -s --filter name=cn-d11-vol-app --format 'table {{.Names}}\t{{.Status}}\t{{.Size}}'
```

실측 결과는 확연하게 갈렸습니다.

```text
# 볼륨 없는 컨테이너 (50MiB 쓰기 직후)
NAMES       STATUS                  SIZE
cn-d11-rw   Up Less than a second   52.4MB (virtual 60.6MB)
50.0M   /var/lib/docker/overlay2/6c1a2a79.../diff

# Named Volume 마운트 컨테이너 (50MiB 쓰기 직후)
NAMES            STATUS                  SIZE
cn-d11-vol-app   Up Less than a second   0B (virtual 8.13MB)
# UpperDir: 8.0K | /var/lib/docker/volumes/cn-d11-vol/_data: 50.0M
```

그렇다면 컨테이너 안에서 `rm`으로 파일을 지우면 디스크가 바로 줄어들까요? 새로 만든 파일을 어떤 프로세스도 열고 있지 않은 상태에서 `rm`하면 `UpperDir`은 실제로 `8.0K`까지 즉시 회수됩니다. 운영 환경에서 "파일을 지웠는데 디스크가 안 줄어든다"는 장애는 대부분 아래 3가지 조건 중 하나에 해당합니다.

### 1. 열린 파일 디스크립터(deleted open FD)

프로세스가 파일을 연 채로 `rm`을 실행하면 디렉터리 엔트리만 사라지고 파일시스템 블록은 프로세스가 FD를 닫을 때까지 유지됩니다. `tail -f /tmp/leak.bin`으로 FD를 잡은 상태에서 `rm /tmp/leak.bin`을 실행해 관찰했습니다.

```bash
docker exec cn-d11-rw rm -f /tmp/blob.bin
docker exec cn-d11-rw sh -c \
  'dd if=/dev/zero of=/tmp/leak.bin bs=1M count=50 2>/dev/null; \
   tail -f /tmp/leak.bin >/dev/null 2>&1 & sleep 1; rm /tmp/leak.bin'
docker ps -s --filter name=cn-d11-rw --format 'table {{.Names}}\t{{.Size}}'
df -m /var/lib/docker
docker exec cn-d11-rw pkill tail
df -m /var/lib/docker
```

`rm` 직후 `docker ps -s`는 `0B`, `du -sh "$UPPER_DIR"`는 `8.0K`로 표시되지만, 호스트 `df -m /var/lib/docker`는 `/proc/26/fd/3 -> /tmp/leak.bin (deleted)` 때문에 `42997 MB`를 그대로 점유합니다. `pkill tail`로 프로세스를 종료한 뒤에야 `42947 MB`로 정확히 50MB가 돌아왔습니다. 애플리케이션 로그 파일을 `rm`으로 지웠는데 디스크가 그대로라면 파일 핸들을 쥔 프로세스를 재시작하거나 `truncate -s 0`으로 비워야 합니다.

### 2. 이미지 하위 계층 파일 수정·삭제(Copy-up과 Whiteout)

이미지 읽기 전용 계층(`LowerDir`)에 이미 들어 있는 파일을 컨테이너에서 수정하면 OverlayFS는 **Copy-up**을 수행합니다. 파일 전체를 `UpperDir`로 복사한 뒤 변경 사항을 기록합니다.

이미지 계층에 30MB 파일(`/seed.bin`)이 들어 있는 컨테이너에서 단 **1바이트**만 추가하자 `UpperDir`이 `4.0K`에서 `30.0M`(`docker ps -s` 기준 `31.5MB`)으로 즉시 증가했습니다. 이어서 `rm /seed.bin`을 실행해도 `UpperDir`에 아래와 같은 `0, 0` 문자 장치(whiteout) 파일만 생성될 뿐 이미지가 차지하는 `39.6MB`는 전혀 회수되지 않습니다.

```text
c---------    2 root     root        0,   0 Dec  5 05:31 seed.bin
```

### 3. 중지된 컨테이너(`docker stop`)의 잔존 쓰기 계층

`docker stop`은 프로세스만 멈출 뿐 컨테이너의 `UpperDir`을 지우지 않습니다. 50MiB를 쓴 컨테이너를 중지해도 `docker system df`에는 `Containers RECLAIMABLE 52.43MB (100%)`로 그대로 남아 있으며, `docker rm`이나 `docker container prune`을 실행해야 회수됩니다.

---

## 무제한 컨테이너 로그 폭증과 드라이버별 로테이션 비교

Docker Engine의 리눅스 기본 로깅 드라이버는 `json-file`이며, 기본 설정에서는 **파일 크기 제한(`max-size`)과 개수 제한(`max-file`)이 없습니다.** 컨테이너가 `stdout`/`stderr`로 내보내는 모든 출력이 `/var/lib/docker/containers/<id>/<id>-json.log` 단일 파일에 끝없이 누적됩니다.

동일한 30,000줄(원문 약 3.15MB) 표준출력 부하를 세 가지 로깅 설정으로 실행해 실제 디스크 점유를 비교했습니다.

```bash
GEN_CMD='awk "BEGIN { s=sprintf(\"%090d\", 0); for(i=1;i<=30000;i++) printf \"line=%05d payload=%s\n\", i, s }"'

# 1) json-file 기본(무제한)
docker run --name cn-d11-log-unlim alpine:3.21 sh -c "$GEN_CMD" >/dev/null

# 2) json-file 로테이션 (max-size=1m, max-file=2)
docker run --name cn-d11-log-rot \
  --log-driver=json-file --log-opt max-size=1m --log-opt max-file=2 \
  alpine:3.21 sh -c "$GEN_CMD" >/dev/null

# 3) local 드라이버 (max-size=1m, max-file=2, 기본 gzip 압축)
docker run --name cn-d11-log-local \
  --log-driver=local --log-opt max-size=1m --log-opt max-file=2 \
  alpine:3.21 sh -c "$GEN_CMD" >/dev/null
```

| 로깅 설정 | `docker inspect .LogPath` | 생성된 로그 파일 | 실제 디스크 점유 | `docker ps -a -s` 표시 |
| :--- | :--- | :--- | ---: | :---: |
| `json-file` 기본(무제한) | `.../<id>-json.log` | 1개 (`5,400,000B`) | **5.2M** | `0B` |
| `json-file` (`1m`, `2개`) | `.../<id>-json.log` | 2개 (`399,600B` + `1,000,080B`) | **1.3M** | `0B` |
| `local` (`1m`, `2개`) | `""` (빈 문자열) | 2개 (`container.log` + `.1.gz`) | **156.0K** | `0B` |

```mermaid
xychart-beta
    title "30,000줄 로그 부하 시 드라이버별 디스크 점유 (KB)"
    x-axis ["json-file 무제한", "json-file 로테이션", "local (반복 패턴)"]
    y-axis "Disk Usage (KB)" 0 --> 6000
    bar [5400, 1400, 151]
```

세 컨테이너 모두 `docker logs --tail 2`로 마지막 로그를 정상 조회할 수 있었지만, `docker system df`와 `docker ps -a -s`에서는 셋 다 `0B`로 표시되었습니다.

`json-file` 기본 설정은 JSON 래핑(`log`, `stream`, `time` 필드) 오버헤드 때문에 3.15MB 원문이 `5.2M`까지 커졌습니다. `max-size=1m`, `max-file=2` 로테이션만 켜도 `1.3M`으로 74% 줄어듭니다. `local` 드라이버는 자체 바이너리 포맷과 로테이션 파일의 기본 gzip 압축 덕분에 `156.0K`까지 줄어들었습니다. 다만 이 수치는 `0`으로 패딩된 반복 문자열 테스트 기준이므로, 엔트로피가 높은 실제 JSON 애플리케이션 로그에서는 압축률이 이보다 낮아집니다.

운영 서버에는 `/etc/docker/daemon.json`에 전역 기본값을 지정해 새 컨테이너가 무제한 로그로 뜨지 않도록 막는 것이 좋습니다.

```json
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "50m",
    "max-file": "3"
  }
}
```

설정 파일을 수정한 뒤 `sudo systemctl reload docker`(또는 `restart`)로 데몬에 반영합니다.

> `daemon.json`의 로깅 설정은 **설정 반영 이후 새로 생성되는 컨테이너에만 적용**됩니다. 이미 실행 중인 컨테이너는 기존 `LogConfig`를 유지하므로, `docker inspect --format '{{json .HostConfig.LogConfig}}' <컨테이너>`로 확인하고 컨테이너를 재생성해야 합니다.
{: .prompt-warning }

### 언제 `local` 드라이버를 쓰지 말아야 하는가

`local` 드라이버는 I/O 효율과 압축률이 뛰어나지만 모든 환경의 정답은 아닙니다. 실험에서도 확인했듯이 `local` 드라이버는 로그를 `local-logs/` 디렉터리에 자체 바이너리 포맷으로 저장하며 `docker inspect .LogPath`가 빈 문자열(`""`)을 반환합니다. 호스트의 `/var/lib/docker/containers/*/*-json.log` 경로를 직접 tail하는 Filebeat, Promtail, Fluent Bit 에이전트나 자체 로그 수집 스크립트를 운영 중이라면 `local`로 전환하는 순간 수집이 끊깁니다. 이런 환경에서는 `json-file`을 유지하되 `max-size`와 `max-file` 로테이션 상한을 강제하는 편이 안전합니다.

---

## 안전한 정리 명령(prune) 계층과 Docker 29의 볼륨 삭제 경계

원인을 확인하고 로그 로테이션을 적용했다면 이미 쌓인 자원을 정리할 차례입니다. Docker의 `prune` 명령은 이름만 비슷할 뿐 회수 범위와 데이터 손실 위험이 크게 다릅니다. Docker Engine `29.10.1` 환경에서 중지된 컨테이너, 로컬 빌드 이미지, 외부 `pull` 이미지, BuildKit 캐시, 익명 볼륨, Named Volume을 모두 배치한 뒤 8단계로 순서대로 실행해 보았습니다.

| 순서 | 명령 | 실제 삭제 대상 | 실측 회수량 | Named Volume 영향 |
| :---: | :--- | :--- | :---: | :---: |
| 1 | `docker container prune -f` | 중지된 컨테이너 쓰기 계층(20MiB) | **20.97MB** | 보존 |
| 2 | `docker image prune -f` | `<none>:<none>` dangling 이미지 | **0B** *(BuildKit 공유)* | 보존 |
| 3 | `docker image prune -a -f` | 미사용 태그 이미지 2개 | **0B** *(pull 이미지는 4.105MB)* | 보존 |
| 4 | `docker builder prune -f` | BuildKit 빌드 캐시 객체 5개 | **47.19MB** | 보존 |
| 5 | `docker system prune -f` | 중지된 컨테이너(15MiB) | **15.73MB** | 보존 (익명도 보존) |
| 6 | `docker system prune -f --volumes` | 미사용 **익명 볼륨** 1개 | **10.49MB** | **보존** |
| 7 | `docker system prune -a -f --volumes` | 중지된 DB 컨테이너·이미지·캐시·익명 볼륨 | 0B *(익명 볼륨 없음)* | **보존** |
| 8 | `docker volume prune -a -f` | 미사용 **Named Volume** (25MiB) | **26.21MB** | **삭제됨 (주의)** |

이 실험에서 실무자가 가장 많이 놀라는 지점은 두 가지입니다.

첫째, **로컬에서 BuildKit으로 빌드한 이미지는 `docker image prune -a`를 실행해도 `Total reclaimed space: 0B`가 나올 수 있습니다.** 이미지 태그가 지워져도 BuildKit 빌드 캐시가 동일 레이어를 참조하고 있기 때문입니다. 이어서 `docker builder prune -f`를 실행하자 그제야 `47.19MB`가 회수되었습니다. 반면 외부 레지스트리에서 `pull`만 한 미사용 이미지(`busybox:1.36`, `alpine:3.21`)는 `docker image prune -a`만으로 즉시 `4.105MB`가 회수되었습니다. BuildKit 캐시 구조와 CI 캐시 활용은 [Docker BuildKit 캐시 마운트를 활용한 Gradle 빌드 속도 개선](/posts/docker-buildkit-cache-mount-gradle/)에서 이어서 확인할 수 있습니다.

둘째, **Docker Engine 23 이상(현재 29.x 포함)에서는 `docker system prune --volumes`와 `docker system prune -a --volumes`가 익명 볼륨(`com.docker.volume.anonymous=`)만 삭제하고 Named Volume은 보존합니다.** 실험에서도 DB 컨테이너를 중지해 둔 상태로 `system prune -a --volumes`를 실행했을 때 `cn-d11-db-data` Named Volume은 그대로 살아남았습니다. 미사용 Named Volume까지 실제로 지우는 명령은 **`docker volume prune -a`**뿐입니다.

> Docker Engine 20.10 이하 구버전 호스트에서는 `docker volume prune`이나 `system prune --volumes`가 Named Volume까지 삭제하던 동작이 남아 있을 수 있습니다. 운영 서버에서 볼륨 정리 명령을 실행하기 전 반드시 `docker version`과 `docker volume ls`를 먼저 확인해야 합니다.
{: .prompt-warning }

### 상황별 정리 명령 선택 기준과 피해야 할 시점

| 상황 | 권장 명령 | 피해야 할 명령 및 이유 |
| :--- | :--- | :--- |
| 중지된 컨테이너만 정리 | `docker container prune --filter "until=24h"` | 최근 장애 분석용 중지 컨테이너가 있다면 필터 없이 실행 금지 |
| 오래된 빌드 캐시 정리 | `docker builder prune --filter "until=168h"` | CI 서버에서 `builder prune -a` 반복 실행 시 매 빌드 콜드 스타트 발생 |
| 미사용 이미지 일괄 정리 | `docker image prune -a --filter "until=168h"` | 롤백용 직전 태그 이미지가 필요하다면 `-a` 대신 태그 단위 삭제 |
| 고아 익명 볼륨 정리 | `docker volume prune` | Named Volume까지 지우려는 의도가 아니라면 `-a` 플래그 절대 금지 |

공격적인 일괄 `prune`을 크론탭에 그대로 걸어 두는 패턴은 피하는 편이 좋습니다. 특히 유지보수나 장애로 잠시 `stop`된 데이터베이스 컨테이너가 있을 때 `docker volume prune -a -f`가 돌면 미사용 상태로 판정된 Named Volume이 영구 삭제됩니다. 자동화 스크립트에는 항상 `--filter "until=168h"`나 `--filter "label=..."`처럼 명시적 필터를 붙이고, 볼륨 삭제는 수동 검증 후 실행하는 원칙이 안전합니다.

---

## 운영 점검 체크리스트

운영 중인 Docker 호스트의 디스크 폭증을 예방하려면 아래 다섯 가지를 순서대로 점검합니다.

- **전역 로그 로테이션 확인**: `/etc/docker/daemon.json`에 `max-size`와 `max-file`이 선언되어 있고, 기존 컨테이너도 재생성되어 `LogConfig`에 반영되었는지 확인합니다.
- **진단 맹점 보완**: 모니터링 알림이 울릴 때 `docker system df`만 보지 않고 `/var/lib/docker/containers/*/*-json.log`와 `lsof +L1`(열린 deleted FD)을 함께 점검합니다.
- **쓰기 경로 분리**: 애플리케이션 업로드 파일, 임시 대용량 파일, 파일 로그가 컨테이너 쓰기 계층이 아니라 Named Volume이나 외부 스토리지(S3 등)로 향하는지 확인합니다.
- **이미지·캐시 정리 분리**: 로컬 빌드를 수행하는 호스트라면 `image prune`과 `builder prune --filter "until=168h"`를 구분해 관리합니다.
- **볼륨 삭제 경계 준수**: `docker volume prune -a`는 자동화 크론에서 제외하고, Docker Engine 버전에 따른 `--volumes` 동작 차이를 사전 확인합니다.

### 참고 자료

{% linkpreview "https://docs.docker.com/engine/storage/drivers/overlayfs-driver/" %}

{% linkpreview "https://docs.docker.com/engine/logging/configure/" %}

{% linkpreview "https://docs.docker.com/engine/manage-resources/pruning/" %}
