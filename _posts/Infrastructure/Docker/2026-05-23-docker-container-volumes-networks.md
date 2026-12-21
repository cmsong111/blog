---
title: "Docker 컨테이너 실행과 볼륨·바인드 마운트·브리지 네트워크 사용법"
description: "Nginx 컨테이너를 다시 시작하거나 교체하면서 쓰기 계층, 이름 있는 볼륨, 바인드 마운트에 둔 파일의 수명을 확인합니다. 호스트의 게시 포트와 브리지의 DNS 별칭으로 각각 접속합니다."
date: 2026-05-23 12:00:00 +0900
tags: [docker, nginx, networking, storage]
alt_url: /en/posts/docker-container-volumes-networks/
mermaid: true
---

> Nginx 컨테이너를 멈췄다가 다시 시작하면 내부에서 만든 파일을 계속 읽을 수 있습니다. 새 컨테이너로 교체하면 파일을 어디에 뒀는지에 따라 결과가 달라지고, 접속 주소는 요청을 보내는 위치에 따라 달라집니다.

## 공식 이미지로 Nginx 실행하기

Docker가 실행 중이고 `curl`이 설치된 컴퓨터에서 bash나 zsh 같은 POSIX 셸(Windows는 WSL)을 열고, 같은 터미널에서 명령을 순서대로 실행합니다. 실습은 로컬 Docker Desktop의 Docker Engine과 CLI 29.9.3(Linux arm64), `nginx:1.30-alpine`의 Nginx 1.30.8에서 확인했습니다. 아래 명령은 현재 디렉터리에 실습 폴더를 만들고, 폴더 이름을 컨테이너·이미지·볼륨·네트워크 이름에 붙입니다.

```bash
docker version
lab_dir=$(mktemp -d "$PWD/docker-lab.XXXXXX")
cd "$lab_dir"
lab=$(basename "$lab_dir" | tr '[:upper:]' '[:lower:]')
base_image=nginx:1.30-alpine
doc_root=/usr/share/nginx/html

docker pull "$base_image"
docker image ls "$base_image"
docker run -d --name "$lab-base" -p 127.0.0.1::80 "$base_image"
docker ps --filter "name=$lab-base"
docker port "$lab-base" 80/tcp

http() {
  curl -sS --retry 5 --retry-connrefused \
    "http://$(docker port "$1" 80/tcp)$2"
}
http "$lab-base" /
docker logs --tail 5 "$lab-base"
docker stop "$lab-base"
docker rm "$lab-base"
```

`pull`은 이미지를 내려받고, `run`은 그 이미지에서 새 컨테이너를 만들어 실행합니다. `-d`를 사용하면 컨테이너가 백그라운드에서 실행됩니다. `-p 127.0.0.1::80`은 호스트 IPv4 루프백에 빈 포트를 할당해 컨테이너의 TCP 80번으로 연결합니다. `http` 함수는 `docker port`로 그 주소를 찾아 요청합니다. 실습에서 공식 이미지가 `Welcome to nginx!` 페이지를 반환했고, `docker logs`에서 `GET / HTTP/1.1`의 200 응답을 확인했습니다. [이미지 내려받기](https://docs.docker.com/reference/cli/docker/image/pull/) · [컨테이너 실행](https://docs.docker.com/reference/cli/docker/container/run/)

## HTML을 이미지에 넣고 새 컨테이너에서 읽기

실습 폴더에 `Dockerfile`과 `index.html`을 저장합니다. `COPY`는 빌드 컨텍스트에 있는 HTML을 Nginx의 문서 루트로 복사합니다. `docker build` 명령의 마지막 점은 현재 디렉터리를 빌드 컨텍스트로 지정합니다. [빌드 컨텍스트](https://docs.docker.com/build/concepts/context/)

```dockerfile
ARG BASE_IMAGE=nginx:1.30-alpine
FROM ${BASE_IMAGE}
COPY index.html /usr/share/nginx/html/index.html
```

```html
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>Hello Docker</title>
</head>
<body>
  <h1>Hello from my Docker image</h1>
  <p>version: v1</p>
</body>
</html>
```

```bash
image="$lab-hello:dev"
docker build -t "$image" .
docker run -d --name "$lab-web" -p 127.0.0.1::80 "$image"
http "$lab-web" /
```

응답 본문에서 `Hello from my Docker image`와 `version: v1`을 확인합니다. 이미지에 포함된 파일과 실행 중에 만든 파일을 구별하기 위해, 이번에는 컨테이너 안에서 `note.txt`를 만듭니다.

```bash
docker exec "$lab-web" sh -c \
  'printf "%s\n" written-in-container > /usr/share/nginx/html/note.txt'
docker inspect --format '{{.Id}}' "$lab-web"
docker stop "$lab-web"
docker ps -a --filter "name=$lab-web"
docker start "$lab-web"
docker inspect --format '{{.Id}}' "$lab-web"
http "$lab-web" /note.txt

docker run -d --name "$lab-fresh" -p 127.0.0.1::80 "$image"
http "$lab-fresh" /
curl -sS -o /dev/null -w '%{http_code}\n' \
  "http://$(docker port "$lab-fresh" 80/tcp)/note.txt"
docker stop "$lab-fresh"
docker rm "$lab-fresh"
```

`stop` 뒤에는 `docker ps -a`에 `Exited`가 표시됩니다. `start` 뒤에도 컨테이너 ID가 같았고 `/note.txt`에서 `written-in-container`를 읽었습니다. 새 컨테이너에서는 같은 경로가 HTTP 404를 반환했습니다. 컨테이너마다 이미지 위에 자기 쓰기 계층을 두므로, 마운트 없이 추가한 파일은 해당 컨테이너를 지울 때 함께 사라집니다. 멈춘 컨테이너에 쓴 파일과 설정을 이어 쓰려면 `start`를, 이미지 그대로의 깨끗한 컨테이너가 필요하면 `run`을 사용합니다. [Docker 스토리지 드라이버](https://docs.docker.com/engine/storage/drivers/)

이제 `index.html`의 `version: v1`을 `version: v2`로 바꿔 저장한 뒤 같은 태그로 빌드합니다. 기존 컨테이너와 새 컨테이너에서 이미지 ID와 응답을 확인합니다.

```bash
docker build -t "$image" .
docker image inspect --format '{{.Id}}' "$image"
docker run -d --name "$lab-v2" -p 127.0.0.1::80 "$image"
docker inspect --format '{{.Name}} {{.Image}}' "$lab-web" "$lab-v2"
http "$lab-web" /
http "$lab-v2" /

docker stop "$lab-web" "$lab-v2"
docker rm "$lab-web" "$lab-v2"
docker image inspect --format '{{.Id}}' "$image"
```

실습에서는 태그가 새 이미지 ID를 가리킨 뒤에도 기존 컨테이너는 v1을 응답했습니다. 새 컨테이너는 v2를 응답했고, 두 컨테이너를 삭제한 뒤에도 v2 이미지를 조회할 수 있었습니다. 태그는 이미지에 붙인 이름이고, 컨테이너는 생성 시 선택한 이미지를 계속 사용합니다. [이미지 태그](https://docs.docker.com/reference/cli/docker/image/tag/) · [컨테이너 삭제](https://docs.docker.com/reference/cli/docker/container/rm/)

## 컨테이너를 지운 뒤에도 남는 파일

| 저장 위치 | 컨테이너 삭제 후 | 적합한 용도 |
| --- | --- | --- |
| 컨테이너 쓰기 계층 | 파일이 컨테이너와 함께 삭제됩니다. | 재생성할 수 있는 임시 파일 |
| 이름 있는 볼륨 | Docker가 관리하는 볼륨에 파일이 남습니다. | 교체한 컨테이너에서 이어서 쓸 앱 데이터 |
| 바인드 마운트 | 호스트의 지정 경로에 파일이 남습니다. | 호스트에서 편집할 소스와 설정 |

이름 있는 볼륨은 같은 이름으로 다시 마운트할 수 있습니다. 한 컨테이너에서 `msg.txt`를 쓴 뒤 삭제하고, 다른 컨테이너에서 같은 볼륨을 읽습니다. 출력은 `saved-before-rm`입니다. [Docker 볼륨](https://docs.docker.com/engine/storage/volumes/)

```bash
docker volume create "$lab-data"
docker run --rm --mount "type=volume,src=$lab-data,dst=/data" "$base_image" \
  sh -c 'printf "%s\n" saved-before-rm > /data/msg.txt'
docker run --rm --mount "type=volume,src=$lab-data,dst=/data" "$base_image" \
  cat /data/msg.txt
```

Nginx의 문서 루트에 빈 볼륨을 연결하면 Docker는 이미지의 대상 경로에 있던 파일을 기본으로 볼륨에 복사합니다. 여기서는 v2 페이지가 응답하고 볼륨에 `index.html`이 생겼습니다. 초기 복사를 생략하려면 `--mount`의 `volume-nocopy` 옵션을 사용합니다. [기존 데이터 위에 볼륨 마운트](https://docs.docker.com/engine/storage/volumes/#mounting-a-volume-over-existing-data)

```bash
docker volume create "$lab-html"
docker run -d --name "$lab-seeded" -p 127.0.0.1::80 \
  --mount "type=volume,src=$lab-html,dst=$doc_root" "$image"
http "$lab-seeded" /
docker exec "$lab-seeded" ls "$doc_root"
docker stop "$lab-seeded"
docker rm "$lab-seeded"
```

바인드 마운트는 호스트 경로를 컨테이너의 대상 위치에 보이게 합니다. 로컬에서 편집한 파일을 바로 보려면 이 방식이 맞습니다. `readonly`는 컨테이너 안에서 마운트에 쓰는 작업을 차단합니다. 호스트에서 `index.html`을 편집하자 같은 컨테이너의 HTTP 응답이 `bind edit 1`에서 `bind edit 2`로 바뀌었습니다. [Docker 바인드 마운트](https://docs.docker.com/engine/storage/bind-mounts/)

```bash
mkdir live empty
printf '<h1>bind edit 1</h1>\n' > live/index.html
docker run -d --name "$lab-bind" -p 127.0.0.1::80 \
  --mount "type=bind,src=$PWD/live,dst=$doc_root,readonly" "$image"
http "$lab-bind" /
printf '<h1>bind edit 2</h1>\n' > live/index.html
http "$lab-bind" /
docker exec "$lab-bind" sh -c \
  'printf x > /usr/share/nginx/html/x.txt'
docker stop "$lab-bind"
docker rm "$lab-bind"
```

마지막 쓰기 명령은 실습에서 `Read-only file system` 오류를 냈습니다. 빈 호스트 폴더를 연결하면 이미지에 들어 있던 파일이 가려져 문서 루트가 비어 보입니다. 이 Nginx 설정에서는 `GET /`가 HTTP 403을 반환했습니다. 마운트한 경로에서 권한 오류가 난다면 [볼륨과 바인드 마운트의 UID/GID 권한](/posts/docker-volume-bind-mount-permission/)도 확인할 수 있습니다.

**언제 각 방식을 쓰지 말아야 하는가**: 데이터베이스 파일이나 업로드된 영구 데이터는 컨테이너 쓰기 계층에 두지 않습니다. 컨테이너를 교체(`docker rm` 후 재실행)하는 순간 데이터가 함께 사라지기 때문입니다. 반대로 바인드 마운트는 호스트 디렉터리 구조와 UID/GID 소유권에 강하게 결합되므로, 프로덕션 DB 볼륨이나 macOS·Windows Docker Desktop에서 I/O가 잦은 워크로드에 무작정 쓰면 권한 오류나 파일시스템 성능 저하를 겪기 쉽습니다. 호스트에서 직접 편집해야 하는 설정·개발 소스만 바인드 마운트로 두고, 앱이 관리하는 영속 상태는 이름 있는 볼륨(Named Volume)으로 분리하는 편이 안전합니다.

```bash
docker run -d --name "$lab-empty" -p 127.0.0.1::80 \
  --mount "type=bind,src=$PWD/empty,dst=$doc_root,readonly" "$image"
http "$lab-empty" /
curl -sS -o /dev/null -w '%{http_code}\n' \
  "http://$(docker port "$lab-empty" 80/tcp)/"
docker exec "$lab-empty" ls -A "$doc_root"
docker stop "$lab-empty"
docker rm "$lab-empty"
```

## 호스트에서는 게시 포트, 브리지에서는 별칭

호스트에서 요청할 때는 `docker port`가 표시한 `127.0.0.1:<포트>`로 접속합니다. 호스트 포트 번호는 Docker가 할당하고 컨테이너를 다시 시작하면 바뀔 수 있으므로, 재시작한 뒤에는 현재 할당을 다시 조회합니다. 실습에서도 `stop`과 `start` 뒤에 다른 포트가 할당됐습니다. 같은 사용자 정의 브리지에 붙은 컨테이너는 Docker DNS로 별칭 `web`을 찾아 컨테이너 포트 80번으로 접속할 수 있습니다. 이 실습에서는 하나의 Nginx 컨테이너에 두 경로를 모두 연결합니다. [Docker 브리지 네트워크](https://docs.docker.com/engine/network/drivers/bridge/)

```bash
docker network create "$lab-net"
docker network create "$lab-isolated"
docker run -d --name "$lab-netweb" \
  --network "$lab-net" --network-alias web \
  -p 127.0.0.1::80 "$image"
docker network inspect "$lab-net"
docker port "$lab-netweb" 80/tcp
http "$lab-netweb" /

docker run --rm --network "$lab-net" "$base_image" wget -qO- http://web:80/
docker run --rm --network "$lab-isolated" "$base_image" wget -qO- http://web:80/
```

`docker network inspect` 출력의 `Containers` 항목에는 이 네트워크에 연결된 `$lab-netweb` 컨테이너가 표시됩니다. 호스트의 `curl`과 같은 브리지의 `wget` 모두 v2 페이지를 받았습니다. 다른 브리지에서 실행한 `wget`은 `bad address 'web:80'`으로 실패했습니다. 컨테이너 안에서 `127.0.0.1`은 그 컨테이너 자신을 가리킵니다. 호출하는 곳이 호스트인지 다른 컨테이너인지에 따라 주소를 고릅니다.

Dockerfile의 `EXPOSE`는 이미지가 사용하는 포트를 기록합니다. 호스트에 포트를 게시하려면 실행할 때 `-p`를 지정합니다. Docker Engine 28.0.0 미만에서는 같은 L2 네트워크의 다른 호스트가 루프백에 게시한 포트에 접근할 수 있었으므로, 접근을 루프백으로 제한해야 한다면 28.0.0 이상을 사용합니다.

```mermaid
flowchart TD
    Host["호스트 (curl 127.0.0.1:PORT)"] -->|"-p 127.0.0.1::80"| C["컨테이너 (web:80)"]
    Peer["같은 브리지 컨테이너"] -->|"DNS 별칭 http://web:80"| C
    C -->|"임시 파일 (삭제 시 소멸)"| WL["쓰기 계층"]
    C -->|"Docker 관리 영속 저장"| NV["Named Volume"]
    C -->|"호스트 경로 직접 공유"| BM["Bind Mount"]
```

> **포트 바인딩 범위와 바인드 마운트 가림 주의**: `-p 8080:80`처럼 호스트 IP를 생략하면 Docker는 모든 인터페이스(`0.0.0.0`)에 포트를 게시하며, Linux 호스트에서는 방화벽(UFW 등) 규칙을 우회해 외부에 노출될 수 있습니다. 로컬에서만 접근할 서비스는 반드시 `-p 127.0.0.1:8080:80`처럼 루프백에 묶고, 컨테이너 간 통신만 필요한 백엔드는 `-p` 자체를 생략한 채 사용자 정의 브리지 네트워크 안에서만 호출해야 합니다. 또한 빈 호스트 디렉터리를 바인드 마운트하면 이미지 내부의 기존 파일이 그대로 가려져 403 오류나 실행 파일 누락으로 이어지므로 초기 파일이 필요한 경로에는 이름 있는 볼륨을 고려하십시오.
{: .prompt-warning }

컨테이너 스토리지와 네트워킹을 더 깊게 다루려면 [Docker 볼륨과 바인드 마운트 차이점 및 권한(Permission) 문제 해결](/posts/docker-volume-bind-mount-permission/), [Docker 브리지 네트워크와 DNS 기반 서비스 디스커버리 동작 원리](/posts/docker-network-bridge-service-discovery/), [Docker EXPOSE와 -p 포트 매핑 차이 및 호스트 네트워크 설정](/posts/docker-port-mapping-expose-host-network/)을 이어서 볼 수 있습니다.

## 실습에서 만든 리소스 정리하기

아래 명령은 마지막 컨테이너와 실습 이름이 붙은 네트워크, 볼륨, 이미지 태그를 삭제합니다. 볼륨을 삭제하면 그 안에 쓴 파일도 삭제됩니다. 내려받은 공식 이미지와 빌드 캐시는 그대로 사용할 수 있습니다. 앞 절에서 중단했다면 만든 컨테이너의 이름을 `docker ps -a --filter "name=$lab"`로 확인한 뒤 해당 컨테이너부터 정리합니다.

```bash
docker stop "$lab-netweb"
docker rm "$lab-netweb"
docker network rm "$lab-net" "$lab-isolated"
docker volume rm "$lab-data" "$lab-html"
docker image rm "$image"

: "${lab_dir:?}"
rm -- "$lab_dir/Dockerfile" "$lab_dir/index.html" "$lab_dir/live/index.html"
rmdir -- "$lab_dir/live" "$lab_dir/empty"
cd "$lab_dir/.."
rmdir -- "$lab_dir"
```

컨테이너 스토리지와 네트워크 구성을 실무에 적용하기 전에 아래 4가지 항목을 점검합니다.

- [ ] 영속 보존이 필요한 애플리케이션·DB 데이터가 컨테이너 쓰기 계층이 아닌 이름 있는 볼륨(Named Volume)에 저장되는가
- [ ] 호스트 설정 파일이나 정적 자산을 바인드 마운트할 때 컨테이너 내부 쓰기가 불필요하다면 `readonly` 옵션을 붙였는가
- [ ] 외부 노출이 불필요한 백엔드 컨테이너는 `-p` 게시를 생략하고 사용자 정의 브리지의 DNS 이름·별칭으로만 통신하는가
- [ ] 로컬 전용으로 게시하는 포트에 `127.0.0.1:` 루프백 주소를 명시하고 Docker Engine 28.0.0 이상을 사용하는가

## 참고 자료

{% linkpreview "https://docs.docker.com/engine/storage/" %}

{% linkpreview "https://docs.docker.com/engine/network/drivers/bridge/" %}

- [Docker 공식 문서 — `docker container run` 레퍼런스](https://docs.docker.com/reference/cli/docker/container/run/)
