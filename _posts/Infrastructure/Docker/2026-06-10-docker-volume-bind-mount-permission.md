---
title: "Docker 볼륨과 바인드 마운트 차이점 및 권한(Permission) 문제 해결"
description: "Docker Named Volume, Bind Mount, tmpfs의 차이를 정리하고, Non-root 컨테이너에서 발생하는 UID 불일치 Permission denied 오류 재현·해결 패턴과 Named Volume tar 백업·복구를 실측합니다."
date: 2026-06-10 12:00:00 +0900
tags: [docker, storage, security]
alt_url: /en/posts/docker-volume-bind-mount-permission/
mermaid: true
---

> Non-root 컨테이너에 호스트 디렉터리를 마운트하면 macOS에서는 잘 돌아가던 앱이 Linux 서버에서 `Permission denied`로 실패하는 경우가 많습니다. Linux 커널의 UID 권한 검증 원리를 로컬에서 직접 재현하고, Named Volume 소유권 자동 상속과 tar 백업·복구 절차를 확인했습니다.

> 본 글의 실행 결과는 Docker Engine `29.9.3` (`linux/arm64`), `alpine:3.21` 환경에서 확인했습니다.
{: .prompt-info }

## Docker 스토리지 3가지 유형과 선택 기준

[Docker 컨테이너 실행과 볼륨·바인드 마운트·브리지 네트워크 사용법](/posts/docker-container-volumes-networks/)에서는 컨테이너 삭제 후에도 파일이 남는 기본 수명 차이를 확인했습니다. 실무에서는 저장 대상의 성격과 운영 환경에 따라 세 가지 마운트 유형을 구분해 선택합니다.

| 구분 | 저장 위치 | 관리 주체 | 초기화 시 이미지 파일 복사 | 권장 용도 |
| :--- | :--- | :--- | :---: | :--- |
| **Named Volume** | Docker 스토리지 영역 (`/var/lib/docker/volumes/`) | Docker Engine | **예** (빈 볼륨일 때만) | PostgreSQL·Redis 데이터, 운영 영속 상태 |
| **Bind Mount** | 호스트의 임의 절대/상대 경로 | 사용자 / 호스트 OS | 아니오 (호스트가 덮어씀) | 로컬 소스 코드 핫 리로드, 읽기 전용 설정 파일(`:ro`) |
| **tmpfs Mount** | 호스트 메모리(RAM) | 커널 메모리 | 아니오 | `--read-only` 컨테이너의 `/tmp`, 임시 세션·시크릿 |

데이터베이스 영속 파일에 Bind Mount 대신 **Named Volume**을 쓰는 이유는 두 가지입니다. 첫째, macOS·Windows Docker Desktop에서 Bind Mount는 가상화 파일시스템(VirtioFS)을 거쳐 I/O 지연이 커지고 `fsync`·파일 락 동작이 깨질 수 있습니다. 둘째, Named Volume은 호스트 디렉터리 소유권에 덜 민감하며 `docker volume` 명령으로 수명을 일관되게 관리할 수 있습니다.

**언제 Named Volume을 쓰지 말아야 하는가**도 함께 짚어야 합니다. 첫째, 개발자가 IDE에서 실시간으로 편집하는 소스 코드나 Nginx·Prometheus처럼 호스트 Git 저장소와 동기화해 바로 수정해야 하는 설정 파일에는 Named Volume보다 Bind Mount(운영 설정은 `:ro`)가 훨씬 단순하고 명확합니다. 둘째, 기본 `local` 드라이버 Named Volume은 단일 호스트 디스크에 묶여 있으므로 여러 노드로 확장되는 오케스트레이터 환경에서는 그대로 공유할 수 없습니다. 멀티 노드 환경의 상태 저장 설계는 [Docker Swarm 상태 있는 서비스의 배치 제약과 외부 DB 분리 기준](/posts/docker-swarm-stateful-storage-placement-constraints/)과 [Kubernetes PV·PVC·StorageClass와 StatefulSet 상태 저장 설계](/posts/kubernetes-pv-pvc-storageclass-statefulset/)를 참고해야 합니다.

## UID/GID 불일치와 Permission denied 재현

Linux 커널은 파일 접근 권한을 사용자 이름(`appuser`)이 아니라 **숫자 UID/GID**로 검사합니다. 호스트의 `root(0)`나 개발자 계정(`1000`)이 만든 `drwxr-xr-x(755)` 디렉터리에 컨테이너 내부 Non-root 프로세스(`UID 10001`)가 파일을 쓰려고 하면 즉시 `EACCES (Permission denied)`가 발생합니다.

```mermaid
flowchart TD
    A["호스트 / 볼륨 디렉터리<br/>소유자 UID 0 (root), 권한 755"] --> B["컨테이너 Non-root 프로세스<br/>UID 10001로 파일 쓰기 시도"]
    B --> C["Linux 커널 VFS 권한 검사"]
    C -->|"UID 불일치 & other 쓰기 권한 없음"| D["EACCES: Permission denied (Exit 1)"]
```

실제로 `root` 소유 디렉터리(`/data/sub`, `755`)가 들어 있는 볼륨에 `--user 10001:10001` 컨테이너로 쓰기를 시도해 실패를 재현했습니다.

```bash
docker run --rm -v w2-10-rootvol:/data alpine:3.21 \
  sh -c 'mkdir -p /data/sub && chmod 755 /data/sub && ls -ld /data/sub'

docker run --rm --user 10001:10001 -v w2-10-rootvol:/data alpine:3.21 \
  sh -c 'id; touch /data/sub/fail.txt 2>&1 || echo "EXIT=$?"'
```

```text
drwxr-xr-x    2 root     root          4096 Dec 18 08:32 /data/sub
uid=10001 gid=10001 groups=10001
touch: /data/sub/fail.txt: Permission denied
EXIT=1
```

> macOS Docker Desktop의 VirtioFS 바인드 마운트는 호스트 파일의 소유자를 컨테이너 프로세스 UID에 맞춰 자동 매핑해 주기 때문에, 로컬 Mac에서는 권한 오류가 숨겨졌다가 Linux CI/운영 서버에 배포하는 순간 처음 터지는 경우가 많습니다. Linux 환경 기준으로 UID 정합성을 미리 맞춰 두어야 합니다.
{: .prompt-warning }

권한 오류가 났을 때 급하게 `chmod 777`로 덮는 방식은 두 가지 이유로 피해야 합니다. 첫째, 호스트의 모든 로컬 프로세스가 해당 디렉터리 파일을 읽고 삭제할 수 있는 보안 구멍이 열립니다. 둘째, PostgreSQL(`PGDATA`)이나 OpenSSH 키 파일처럼 보안 검사가 엄격한 소프트웨어는 디렉터리 권한이 `0700` 또는 `0750`을 벗어나면 아예 기동을 거부합니다. 컨테이너 내부 `/etc/passwd`에 이름이 없더라도 커널은 숫자 UID(`10001`)만 비교하므로, `ls -nd`로 숫자 소유자를 직접 대조해 원인을 잡는 습관이 가장 빠릅니다.

## Named Volume 소유권 자동 상속과 Bind Mount 해결 전략

권한 문제를 깔끔하게 푸는 방법은 마운트 유형에 따라 달라집니다.

### 1. Named Volume: 이미지에 디렉터리와 소유권을 미리 선언

Docker는 **비어 있는 Named Volume**을 처음 컨테이너에 마운트할 때, 컨테이너 이미지 안 해당 경로의 파일과 **UID/GID 소유권을 볼륨으로 그대로 복사**합니다. Dockerfile에서 마운트 대상 디렉터리를 미리 만들고 `chown`해 두면 별도 스크립트 없이 Non-root 쓰기가 즉시 성공합니다. 단, 이미 파일이 들어 있는 기존 볼륨에는 이 자동 복사가 다시 실행되지 않으므로 기존 운영 볼륨의 UID를 바꿀 때는 별도 마이그레이션이 필요합니다.

```dockerfile
# Dockerfile
FROM alpine:3.21
RUN addgroup -g 10001 -S app && adduser -u 10001 -S app -G app \
    && mkdir -p /data && chown 10001:10001 /data
USER 10001:10001
```

```bash
docker build -t w2-10-vol .
docker run --rm -v w2-10-named:/data w2-10-vol sh -c '
  ls -ld /data
  echo "persisted-v1" > /data/app.txt
  cat /data/app.txt
'
```

```text
drwxr-xr-x    2 app      app           4096 Dec 18 08:32 /data
persisted-v1
```

### 2. Bind Mount: 실행 시 호스트 UID 전달 또는 사전 소유권 맞춤

로컬 개발용 Bind Mount는 `docker run --user "$(id -u):$(id -g)"` (Compose에서는 `user: "${UID:-1000}:${GID:-1000}"`)로 호스트 계정 UID를 맞추거나, 운영 서버에서 바인드 경로를 미리 `chown -R 10001:10001 /srv/app/data`로 준비해 둡니다. 읽기만 필요한 설정 파일은 반드시 `:ro` 옵션을 붙여 컨테이너 측 변조를 막습니다. 또한 RHEL·Fedora·Rocky Linux처럼 SELinux가 Enforcing 모드로 켜진 호스트에서는 UID가 일치해도 컨텍스트 라벨 때문에 `Permission denied`가 날 수 있으므로, 전용 바인드 마운트에는 `:Z`, 여러 컨테이너가 공유하는 경로에는 `:z` 마운트 옵션을 함께 지정해야 합니다.

## Named Volume tar 백업과 복구 실측

Named Volume은 호스트 파일시스템(`/var/lib/docker/volumes/...`)에 직접 손대지 않고, 임시 `alpine` 컨테이너에 볼륨을 읽기 전용(`:ro`)으로 마운트해 `tar`로 안전하게 백업·복구합니다.

```bash
# 1) 기존 Named Volume -> 호스트 tar.gz 백업
docker run --rm \
  -v w2-10-named:/from:ro \
  -v "$PWD:/backup" \
  alpine:3.21 tar -czf /backup/data-backup.tar.gz -C /from .
ls -lh data-backup.tar.gz

# 2) 새 Named Volume으로 복구 및 검증
docker run --rm \
  -v w2-10-restored:/to \
  -v "$PWD:/backup:ro" \
  alpine:3.21 sh -c 'tar -xzf /backup/data-backup.tar.gz -C /to && cat /to/app.txt'
```

```text
-rw-r--r--  1 user  staff   145B Dec 18 17:32 data-backup.tar.gz
persisted-v1
```

단, 실행 중인 PostgreSQL이나 MySQL 볼륨을 `tar`로 그대로 복사하면 트랜잭션 중간 상태가 찍혀 데이터 파일이 손상될 수 있습니다. 운영 DB 백업은 반드시 `pg_dump`·`pg_basebackup` 같은 논리/물리 백업 도구를 사용하거나 컨테이너를 중지한 뒤 수행해야 합니다. 참고로 위 복구 명령에서 `alpine` 보조 컨테이너는 기본 `root`로 실행되므로 `tar -xzf`가 아카이브에 기록된 원래의 숫자 UID/GID(`10001:10001`)와 퍼미션 비트를 그대로 복원해 줍니다. 복구 후 별도 `chown` 없이도 Non-root 앱 컨테이너가 곧바로 이어서 쓸 수 있습니다. 또한 Compose에서 `docker compose down -v`를 실행하면 선언된 Named Volume이 확인 없이 삭제되므로, 운영 DB 볼륨은 `external: true`로 분리하거나 정기 백업을 선행해야 합니다.

## 운영 적용 체크리스트

컨테이너 스토리지와 파일 권한 설정을 운영에 반영하기 전 아래 네 가지를 점검합니다.

- [ ] 데이터베이스·상태 파일은 Named Volume에 두고, 호스트 설정 파일 마운트에는 `:ro`(읽기 전용) 옵션을 명시했는가?
- [ ] Dockerfile에서 마운트 대상 디렉터리를 미리 생성하고 `chown 10001:10001`을 적용해 빈 Named Volume이 Non-root 소유권을 자동 상속하도록 구성했는가?
- [ ] 권한 오류를 덮으려고 `chmod 777`을 사용하는 대신, Linux 서버 기준으로 호스트 경로 소유권(`chown`) 또는 실행 UID(`--user`)를 일치시켰는가?
- [ ] 실행 중인 운영 DB 볼륨을 직접 `tar`로 묶지 않고, `pg_dump`/`pg_basebackup` 또는 컨테이너 중지 후 스냅샷으로 백업·복구 절차를 검증했는가?

{% linkpreview "https://docs.docker.com/engine/storage/" %}
{% linkpreview "https://docs.docker.com/engine/storage/volumes/#back-up-restore-or-migrate-data-volumes" %}
