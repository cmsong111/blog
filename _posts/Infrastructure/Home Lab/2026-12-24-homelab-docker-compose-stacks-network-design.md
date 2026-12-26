---
title: "Docker Compose 9개 스택으로 나눈 홈랩 구성과 네트워크 설계"
description: "게이트웨이·인증·데이터베이스·개발 도구를 9개 Compose 스택으로 나누고, Docker 네트워크별로 실제 접근 가능한 범위를 확인해 홈랩의 격리 경계를 정리합니다."
date: 2026-12-24 10:00:00 +0900
tags: [docker-compose, homelab, networking, security, architecture]
alt_url: /en/posts/homelab-docker-compose-stacks-network-design/
mermaid: true
---

> 현재 홈랩은 14개 서비스를 9개 Compose 스택으로 나누고 공유 네트워크 3개와 내부 네트워크 1개로 연결합니다. 스택을 나눈 기준과 함께, 포트를 열지 않은 컨테이너도 같은 네트워크에서는 서로 접근할 수 있다는 점을 확인했습니다.

> 네트워크 접근 결과는 실제 서비스 대신 같은 네트워크 구성을 가진 Alpine 컨테이너로 확인했습니다. Docker Engine 29.10.2와 Compose v5.8.1을 사용했습니다.
{: .prompt-info }

---

## 1. 서비스를 9개 스택으로 나눈 기준

2025년 구성에서는 [Nginx Proxy Manager](/posts/cloudflare-ddns-nginx-proxy-manager-wildcard-ssl/), [Portainer](/posts/portainer-business-docker-container-git-stacks/), [MariaDB와 Redis](/posts/mariadb-redis-homelab-shared-database-cache/)를 하나씩 추가했습니다. 지금은 공통 로그인과 PostgreSQL을 쓰는 서비스가 늘어 역할별로 Compose 파일을 나눠 관리합니다.

| 스택 | 서비스 | 역할 |
| :--- | :--- | :--- |
| `gateway` | Nginx Proxy Manager, Cloudflare DDNS | 외부 요청과 도메인 |
| `database` | PostgreSQL 18, Redis 8 | 공유 저장소와 세션 |
| `identity` | LLDAP, Authelia | 사용자와 로그인 |
| `development` | Gitea, Gitea 러너 | Git과 Actions |
| `jenkins` | Jenkins LTS | CI 서버 |
| `management` | Portainer EE LTS | Docker 관리 |
| `monitoring` | Uptime Kuma 2 | 상태 확인과 알림 |
| `knowledge` | Outline | 문서 |
| `minecraft` | Drasl, Paper | 게임 계정과 서버 |

나누는 기준은 **함께 변경하고 함께 멈춰도 되는가**입니다. LLDAP과 Authelia는 로그인이라는 한 기능을 맡고 시작 순서도 연결되어 있어 같은 스택에 둡니다. PostgreSQL은 여러 서비스가 사용하므로 Gitea를 내릴 때 함께 내려가지 않도록 분리합니다.

폴더도 같은 이름으로 맞춥니다.

```text
homelab/
├── gateway/docker-compose.yaml
├── database/docker-compose.yaml
├── identity/docker-compose.yaml
├── development/docker-compose.yaml
├── jenkins/docker-compose.yaml
├── management/docker-compose.yaml
├── monitoring/docker-compose.yaml
├── minecraft/docker-compose.yaml
└── services/knowledge/docker-compose.yaml
```

각 폴더의 `.env`는 Git에서 제외하고, Compose에는 `${POSTGRES_PASSWORD:?required}`처럼 필수 변수로 적습니다. 값이 없을 때 빈 비밀번호로 실행되는 대신 Compose가 바로 오류를 냅니다. 저장소에는 다음처럼 자리표시자만 있는 `.env.example`을 두면 어떤 값이 필요한지 알 수 있습니다.

```bash
SERVER_IP=192.0.2.10
POSTGRES_USER=postgres
POSTGRES_PASSWORD=replace-with-postgres-password
```

---

## 2. 네트워크 네 개의 역할

스택이 나뉘면 Compose가 만드는 기본 네트워크도 달라집니다. 다른 스택과 통신해야 하는 서비스는 미리 만든 외부 네트워크에 연결합니다.

```bash
docker network create proxy_network
docker network create database_network
docker network create monitoring_network
```

```mermaid
flowchart TD
    U["사용자"] --> N["Nginx Proxy Manager"]
    N -->|"proxy_network"| W["웹 서비스"]
    N -->|"proxy_network"| I["Authelia"]
    W -->|"database_network"| D["PostgreSQL / Redis"]
    I -->|"database_network"| D
    I -->|"identity_backend"| L["LLDAP"]
```

- `proxy_network`: 프록시가 웹 서비스에 요청을 전달합니다.
- `database_network`: 데이터베이스가 필요한 앱과 상태를 확인하는 Uptime Kuma를 연결합니다.
- `monitoring_network`: Uptime Kuma가 개발 도구와 게임 서버를 확인합니다.
- `identity_backend`: Authelia가 LLDAP에 사용자 정보를 조회합니다. `identity` 스택 안에서 만들며 `internal: true`를 사용합니다.

외부 네트워크는 Compose 프로젝트가 소유하지 않습니다. 따라서 한 스택에서 `docker compose down`을 실행해도 네트워크가 지워지지 않고, 다른 스택의 연결도 유지됩니다. 대신 새 서버에서는 스택을 실행하기 전에 먼저 만들어야 합니다.

컨테이너끼리는 `postgres:5432`, `redis:6379`처럼 이름으로 접근합니다. 웹 서비스는 호스트 포트를 열지 않고 Nginx Proxy Manager에서 `authelia:9091`, `outline:3000`으로 연결합니다. 호스트에 공개하는 포트는 HTTP(S), Git SSH, 게임 서버처럼 외부에서 직접 받아야 하는 것으로 줄어듭니다.

---

## 3. 같은 네트워크에서 실제로 접근되는 범위

`ports`를 생략하면 호스트의 포트로 공개되지 않아 LAN이나 인터넷에서 바로 접속할 수 없습니다. 다만 리눅스 호스트 자신은 컨테이너 IP로 접속할 수 있고, **같은 Docker 네트워크의 컨테이너는 여전히 모든 대기 포트에 접근할 수 있습니다.** `expose`도 문서 역할을 할 뿐 접근을 제한하지 않습니다.

현재 네트워크 구성을 그대로 옮긴 모의 컨테이너에서 TCP 연결을 시도한 결과입니다. O는 연결됨, X는 연결되지 않음을 뜻합니다.

| 출발 | PostgreSQL | Redis | LLDAP | Portainer | Jenkins |
| :--- | :---: | :---: | :---: | :---: | :---: |
| Nginx Proxy Manager | X | X | O | O | O |
| Jenkins | X | X | O | O | - |
| Minecraft | X | X | O | O | O |
| Gitea 러너 | X | X | O | O | O |
| Outline | O | O | O | O | O |

`database_network`는 의도대로 동작했습니다. Jenkins와 게임 서버는 데이터베이스에 연결할 수 없습니다. 반면 `proxy_network`에 있는 서비스끼리는 서로 모두 연결됩니다. 프록시와 각 서비스 사이의 연결만 필요하더라도, 하나의 공유 네트워크로는 서비스 사이의 접근을 막지 못합니다.

이 차이는 Authelia를 붙일 때 중요합니다. Nginx Proxy Manager에서 로그인을 요구하도록 설정해도 이미 `proxy_network` 안에 있는 컨테이너가 `http://uptime-kuma:3001`로 직접 요청하면 프록시를 거치지 않습니다. 앱 자체의 로그인도 유지하고, 외부 코드를 실행하는 CI 러너는 별도 네트워크로 옮기는 편이 안전합니다.

---

## 4. LLDAP을 internal 네트워크에 둬도 남는 경로

`identity_backend`에는 `internal: true`를 설정했습니다. 이 네트워크에만 속한 컨테이너는 외부 주소로 연결하지 못했습니다. 그러나 LLDAP은 관리 화면을 제공하려고 `proxy_network`에도 연결되어 있습니다.

```yaml
services:
  lldap:
    networks:
      - proxy_network
      - identity_backend
      - database_network
```

그래서 LLDAP은 다른 네트워크를 통해 외부로 나갈 수 있고, `proxy_network`의 컨테이너도 LLDAP의 포트에 닿습니다. `internal`은 **그 네트워크의 경로에만 적용되는 설정**이며, 여러 네트워크에 연결된 컨테이너 전체를 격리하지는 않습니다. 호스트에 LDAP 포트 3890을 공개하지 않은 것과 다른 컨테이너의 접근을 막은 것은 구분해야 합니다.

LLDAP 관리 화면을 계속 프록시로 제공하려면 Nginx Proxy Manager와 LLDAP만 연결하는 네트워크를 따로 만들 수 있습니다.

```yaml
# identity/docker-compose.yaml
services:
  lldap:
    networks:
      - lldap_web
      - identity_backend
      - database_network

networks:
  lldap_web:
    external: true
```

`docker network create lldap_web`으로 네트워크를 만든 뒤 `gateway` 스택의 Nginx Proxy Manager에도 연결합니다. 같은 구조의 모의 환경에서는 Nginx Proxy Manager와 Authelia가 LLDAP에 연결됐고, `proxy_network`에만 있는 Jenkins는 연결되지 않았습니다.

다만 `database_network`에 있는 앱은 여전히 LLDAP에 닿습니다. 여기까지 막으려면 데이터베이스 네트워크도 서비스별로 나눠야 합니다. 모든 서비스에 네트워크를 따로 만들면 설정이 빠르게 늘어나므로, 인증 서버와 외부 코드를 실행하는 러너부터 분리하는 편이 현실적입니다.

---

## 5. 호스트에 공개한 포트와 Docker 소켓

네트워크를 나눠도 우회할 수 있는 경로가 두 가지 있습니다.

첫 번째는 호스트에 공개한 포트입니다. PostgreSQL과 Redis는 `${SERVER_IP}:5432:5432`처럼 특정 주소에 연결했지만, 그 주소에 접근할 수 있는 LAN 기기에는 공개됩니다. Redis에 비밀번호가 없다면 네트워크를 나눈 효과가 크게 줄어듭니다. 모든 사용처가 `database_network` 안에 있다면 `ports`를 제거하는 것이 가장 간단합니다. 관리용으로 필요할 때는 `127.0.0.1:5432:5432`로 연결하고 SSH 터널을 사용할 수 있습니다.

```diff
   redis:
-    ports:
-      - "${SERVER_IP:?required}:6379:6379"
     networks:
       - database_network
```

두 번째는 Docker 소켓입니다. Portainer와 Uptime Kuma에는 `/var/run/docker.sock`을 연결합니다. 이 소켓의 API를 사용할 수 있으면 호스트 디렉터리를 연결한 컨테이너를 새로 만들 수 있어 사실상 호스트 관리자 권한에 가깝습니다. `:ro`는 소켓 파일을 바꾸지 못하게 할 뿐 API의 쓰기 요청을 막지 않습니다.

> Portainer와 Uptime Kuma에는 별도의 강한 비밀번호를 사용하고, 외부 공개가 필요하지 않다면 VPN 안에서만 접근하세요. 상태 조회만 필요한 Uptime Kuma에는 읽기 요청만 허용하는 소켓 프록시를 둘 수 있습니다.
{: .prompt-warning }

---

## 6. 시작 순서와 스택별 확인

`depends_on`은 같은 Compose 프로젝트의 서비스에만 적용됩니다. `identity` 스택에서 `database` 스택의 PostgreSQL을 기다리게 할 수는 없습니다. 그래서 처음 실행하거나 서버를 옮길 때는 의존하는 순서대로 시작합니다. 아래 내용을 `start-stacks.sh`로 저장하고 `bash start-stacks.sh`로 실행합니다.

```bash
set -e

docker compose -f database/docker-compose.yaml up -d --wait
docker compose -f identity/docker-compose.yaml up -d
docker compose -f gateway/docker-compose.yaml up -d

for stack in development services/knowledge management \
  monitoring jenkins minecraft; do
  docker compose -f "$stack/docker-compose.yaml" up -d
done
```

`--wait`는 PostgreSQL과 Redis의 헬스체크가 통과할 때까지 기다립니다. 처음 설치할 때는 `database`를 실행한 뒤 앱별 계정과 데이터베이스를 만드는 단계가 더 필요합니다. 이 과정은 [PostgreSQL·Redis 통합 스택](/posts/homelab-v2-postgresql-redis-database-stack/)에서 다룹니다.

호스트를 재부팅하면 위 스크립트가 아니라 Docker의 재시작 정책이 컨테이너를 실행하므로 순서가 보장되지 않습니다. 앱이 데이터베이스 연결을 다시 시도하는지 확인하고, 재부팅 후에도 모든 서비스가 정상으로 돌아오는지 한 번은 시험해 봐야 합니다.

변경하기 전에는 모든 파일의 변수와 문법을 먼저 검사합니다.

```bash
for file in */docker-compose.yaml services/*/docker-compose.yaml; do
  docker compose -f "$file" config --quiet || echo "확인 필요: $file"
done
```

---

## 7. 다음에 서비스를 추가할 때 확인할 것

새 서비스를 추가할 때는 이미지보다 먼저 어떤 네트워크가 필요한지 정합니다.

- [ ] 다른 서비스와 수명이 다르면 별도 스택으로 나눴는가
- [ ] 데이터베이스에 접근해야 하는 서비스만 `database_network`에 연결했는가
- [ ] 같은 네트워크의 다른 컨테이너가 접근해도 괜찮은가
- [ ] 호스트 포트가 꼭 필요한가, 필요하다면 어느 주소에 연결했는가
- [ ] Docker 소켓을 사용한다면 관리자 권한으로 보고 보호했는가
- [ ] 비밀값은 `.env`에 두고 예제에는 자리표시자만 적었는가
- [ ] 이름 있는 볼륨과 데이터베이스를 함께 백업하는가

인증 스택의 구체적인 설정은 [LLDAP 구축](/posts/lldap-lightweight-directory-service-homelab/)과 [Authelia 연동](/posts/authelia-nginx-proxy-manager-sso-forward-auth/)에서, Gitea의 볼륨 경로는 [일반 이미지와 rootless 이미지 비교](/posts/gitea-docker-rootless-image-volume-ssh-paths/)에서 이어서 확인할 수 있습니다.

{% linkpreview "https://docs.docker.com/engine/network/drivers/bridge/" %}
{% linkpreview "https://docs.docker.com/reference/compose-file/networks/" %}
