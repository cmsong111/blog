---
title: "Gitea 일반 이미지와 rootless 이미지의 볼륨·SSH 차이"
description: "Gitea 일반 이미지에 rootless용 볼륨 경로를 연결했을 때 저장소가 익명 볼륨에 쌓이는 과정을 재현하고, 데이터 복구와 SSH 포트 수정 방법을 확인합니다."
date: 2026-12-23 10:00:00 +0900
tags: [git, docker, docker-compose, homelab, troubleshooting]
alt_url: /en/posts/gitea-docker-rootless-image-volume-ssh-paths/
mermaid: true
---

> `gitea/gitea:latest`에 `/var/lib/gitea`를 연결하면 정상으로 보이지만 저장소는 다른 볼륨에 쌓입니다. `docker compose down` 뒤 다시 실행했을 때 저장소가 사라진 것처럼 보이는 상황을 재현하고, 이전 볼륨에서 복구했습니다.

> Gitea 28.5.0의 `latest`와 `latest-rootless`, PostgreSQL 18, Docker Compose v5.8.1을 로컬에서 실행한 결과입니다.
{: .prompt-info }

---

## 1. 정상으로 보이는 잘못된 볼륨 설정

홈랩 Compose를 점검하다가 이미지와 볼륨 경로가 서로 맞지 않는 조합을 발견했습니다.

```yaml
services:
  gitea:
    image: gitea/gitea:latest
    environment:
      GITEA__server__SSH_PORT: 2222
      GITEA__server__SSH_LISTEN_PORT: 2222
    ports:
      - "2222:2222"
    volumes:
      - gitea_data:/var/lib/gitea
      - gitea_config:/etc/gitea
```

문법에는 문제가 없고 웹 화면도 열립니다. 저장소를 만들고 커밋을 올리는 것도 됩니다. 하지만 `/var/lib/gitea`와 `/etc/gitea`는 **rootless 이미지가 쓰는 경로**입니다. 일반 이미지는 `/data`에 저장합니다.

컨테이너의 실제 연결 상태를 보면 설정에 없던 볼륨이 하나 더 있습니다. 아래 출력에서는 이름 앞에 붙는 Compose 프로젝트 이름을 생략했습니다.

```bash
docker inspect gitea --format \
  '{{range .Mounts}}{{.Name}} -> {{.Destination}}{{println}}{{end}}'
```

```text
874dadc16e74ee4098430e39ae45464f… -> /data
gitea_config                       -> /etc/gitea
gitea_data                         -> /var/lib/gitea
```

일반 이미지는 `/data`를 `VOLUME`으로 선언합니다. Compose에서 이 경로를 지정하지 않았으므로 Docker가 이름 없는 볼륨을 만들어 연결했습니다. 실험용 저장소는 `/data/git/repositories/demo/hello.git`에 생겼고, 이름을 붙인 두 볼륨은 비어 있었습니다.

이 상태의 위험은 백업에서도 나타납니다. `gitea_data`를 정기적으로 백업하고 있어도 실제로는 빈 볼륨을 저장하는 셈입니다.

---

## 2. 두 이미지의 경로와 포트

두 이미지는 태그 이름이 비슷하지만 실행 사용자, 저장 위치, SSH 서버가 다릅니다.

| 항목 | `latest` | `latest-rootless` |
| :--- | :--- | :--- |
| 컨테이너 시작 사용자 | root로 시작 | `1000:1000` |
| 저장소 | `/data/git/repositories` | `/var/lib/gitea/git/repositories` |
| 설정 파일 | `/data/gitea/conf/app.ini` | `/etc/gitea/app.ini` |
| 연결할 볼륨 | `/data` | `/var/lib/gitea`, `/etc/gitea` |
| 컨테이너 SSH 포트 | 22 | 2222 |
| SSH 서버 | OpenSSH | Gitea 내장 서버 |

일반 이미지도 Gitea 프로세스 자체는 `git` 사용자로 실행하지만, 컨테이너 초기화와 OpenSSH 실행에 root가 필요합니다. rootless 이미지는 처음부터 UID 1000으로 시작합니다.

SSH 설정에서도 같은 혼동이 생깁니다. `GITEA__server__SSH_LISTEN_PORT`는 Gitea의 `app.ini` 값을 바꿉니다. 일반 이미지에서 접속을 받는 OpenSSH는 이 값을 읽지 않고, 별도의 컨테이너 환경 변수로 만든 `sshd_config`를 사용합니다. 그래서 위 설정으로 실행했을 때 컨테이너 안에서는 22번만 열려 있었고, 호스트의 2222번에서는 SSH 응답이 오지 않았습니다. 같은 설정의 rootless 이미지는 2222번에서 정상적으로 호스트 키를 돌려줬습니다.

---

## 3. 저장소가 사라진 것처럼 보이는 시점

익명 볼륨이 있다고 항상 바로 문제가 드러나지는 않습니다. PostgreSQL을 연결한 Compose로 어떤 명령에서 차이가 나는지 확인했습니다.

| 실행한 명령 | `/data`에 연결된 볼륨 | 저장소 조회 결과 |
| :--- | :--- | :--- |
| 처음 `up -d` | 볼륨 A | HTTP 200 |
| `up -d --force-recreate gitea` | 볼륨 A | HTTP 200 |
| `down` 후 `up -d` | 새 볼륨 B | HTTP 500 |

`docker compose up`이 기존 컨테이너를 교체할 때는 이전 컨테이너의 익명 볼륨을 이어서 사용합니다. 그래서 이미지를 여러 번 업데이트해도 문제를 모를 수 있습니다. 반면 `down`은 컨테이너를 제거하므로 다음 `up`에서는 이어받을 대상이 없습니다.

```mermaid
flowchart TD
    A["첫 실행: 익명 볼륨 A"] --> B["up으로 컨테이너 교체"]
    B --> C["볼륨 A 재사용"]
    C --> D["down으로 컨테이너 제거"]
    D --> E["다시 up: 새 볼륨 B"]
    E --> F["DB에는 저장소 있음<br/>파일은 없음"]
```

HTTP 500이 나온 이유는 사용자와 저장소 목록은 PostgreSQL에 남고, Git 파일만 새 볼륨에 없기 때문입니다. 웹에서 저장소 이름은 보이는데 내용을 열 수 없다면 이 상황을 의심할 수 있습니다.

`down`만 실행했다면 볼륨 A는 아직 남아 있습니다. 다만 연결된 컨테이너가 없으므로 정리 명령의 대상이 됩니다.

> 볼륨을 확인하기 전에는 `docker compose down -v`, `docker volume prune`, `docker system prune --volumes`를 실행하지 마세요. `docker volume prune`은 기본 설정에서도 사용하지 않는 **익명 볼륨**을 삭제합니다.
{: .prompt-danger }

---

## 4. 이전 볼륨 찾기와 복구

먼저 현재 상태에 맞는 방법으로 원본 볼륨을 찾습니다. 아직 `down`을 하지 않았다면 실행 중인 컨테이너의 `/data` 볼륨이 원본입니다.

```bash
docker inspect gitea --format \
  '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Name}}{{end}}{{end}}'
```

이미 새 볼륨으로 바뀌었다면 연결되지 않은 볼륨에서 Gitea 저장소가 있는 것을 찾습니다. 아래 명령은 볼륨을 읽기 전용으로 연결합니다.

```bash
for v in $(docker volume ls -qf dangling=true); do
  docker run --rm -v "$v":/v:ro alpine \
    test -d /v/git/repositories && echo "$v"
done
```

이 명령은 현재 컨테이너에 연결된 볼륨은 보여 주지 않습니다. 찾은 볼륨과 현재 `/data` 볼륨의 저장소 이름과 수정 시각을 함께 비교합니다. 새 볼륨이 생긴 뒤에 푸시한 커밋이 있다면 두 볼륨에 데이터가 나뉘어 있을 수 있으므로 어느 쪽도 지우지 않습니다.

이제 Gitea를 멈추고 원본을 이름 있는 볼륨으로 복사합니다. 실제 볼륨 이름에는 Compose 프로젝트 이름이 앞에 붙습니다. `docker volume ls`에서 `development_gitea_data`처럼 표시되는 이름을 확인해 넣습니다.

```bash
docker compose stop gitea

OLD_VOLUME=replace-with-volume-id
NEW_VOLUME=development_gitea_data

docker volume inspect "$OLD_VOLUME" "$NEW_VOLUME" >/dev/null &&
docker run --rm \
  -v "$OLD_VOLUME":/from:ro \
  -v "$NEW_VOLUME":/to \
  alpine sh -c 'test -z "$(ls -A /to)" && cp -a /from/. /to/ && ls /to'
```

두 볼륨이 모두 있고 대상이 비어 있을 때만 복사합니다. 이름이 틀리면 `no such volume` 오류가 나옵니다. 성공하면 `git`, `gitea`, `ssh` 디렉터리가 출력됩니다. 오류도 출력도 없다면 대상에 이미 파일이 있는지 확인합니다.

`cp -a`로 소유자와 권한을 유지하고 원본 볼륨은 그대로 둡니다. PostgreSQL도 같은 시점에 백업해 두어야 저장소 목록과 Git 파일을 함께 되돌릴 수 있습니다.

---

## 5. 이미지에 맞춰 Compose 수정하기

이미 일반 이미지로 운영하고 있다면 이미지를 유지하고 경로와 포트를 고치는 방법이 가장 단순합니다.

```diff
 services:
   gitea:
     image: gitea/gitea:latest
     environment:
       GITEA__server__SSH_PORT: 2222
-      GITEA__server__SSH_LISTEN_PORT: 2222
     ports:
-      - "2222:2222"
+      - "2222:22"
     volumes:
-      - gitea_data:/var/lib/gitea
-      - gitea_config:/etc/gitea
+      - gitea_data:/data
```

`SSH_PORT`는 화면에 표시할 clone 주소에 쓰이므로 외부 포트인 2222로 둡니다. 컨테이너 안의 포트만 22로 바꿉니다.

아직 데이터가 없는 새 환경이라면 rootless 이미지를 선택할 수 있습니다. 이때는 처음에 본 볼륨과 포트 설정이 그대로 맞고 이미지 태그만 달라집니다.

```yaml
services:
  gitea:
    image: gitea/gitea:latest-rootless
    environment:
      GITEA__server__SSH_PORT: 2222
      GITEA__server__SSH_LISTEN_PORT: 2222
    ports:
      - "2222:2222"
    volumes:
      - gitea_data:/var/lib/gitea
      - gitea_config:/etc/gitea
```

운영 중인 일반 이미지에서 태그만 rootless로 바꾸는 방식은 권하지 않습니다. 디렉터리 구조와 `app.ini` 안의 경로가 달라 별도의 이전 작업이 필요합니다. 이 글에서는 일반 이미지를 유지하는 복구만 검증했습니다.

---

## 6. 재생성과 SSH clone으로 검증하기

수정한 뒤에는 `/data`에 이름 있는 볼륨이 연결됐는지 확인합니다. 그다음 문제가 드러났던 `down`과 `up`을 다시 실행합니다.

```bash
docker compose up -d
docker inspect gitea --format \
  '{{range .Mounts}}{{.Name}} -> {{.Destination}}{{println}}{{end}}'

docker compose down
docker compose up -d
```

실험에서는 복구 직후와 재생성 후 모두 저장소 조회가 HTTP 200이었습니다. 등록한 키로 SSH clone도 성공했습니다.

```bash
git clone ssh://git@git.example.com:2222/demo/hello.git
```

- [ ] `docker inspect`에서 데이터 경로에 이름 있는 볼륨이 보이는가
- [ ] 일반 이미지는 `/data`, rootless는 `/var/lib/gitea`와 `/etc/gitea`를 쓰는가
- [ ] 외부 SSH 포트가 컨테이너의 실제 대기 포트로 연결되는가
- [ ] `down` 후 `up`을 실행해도 저장소 파일이 열리는가
- [ ] 데이터 볼륨과 PostgreSQL을 함께 백업하는가

복구를 확인한 뒤에도 원본 익명 볼륨은 새 백업을 만들고 복원까지 확인할 때까지 남겨 두는 편이 안전합니다. Authelia 로그인과 Actions 러너를 포함한 전체 구성은 [Gitea와 rootless 러너 구축](/posts/gitea-rootless-docker-actions-runner-cicd/)에서 확인할 수 있습니다.

{% linkpreview "https://docs.gitea.com/installation/install-with-docker" %}
{% linkpreview "https://docs.gitea.com/installation/install-with-docker-rootless" %}
