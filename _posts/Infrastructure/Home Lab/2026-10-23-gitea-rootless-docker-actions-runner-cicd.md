---
title: "Gitea와 Rootless Docker Runner를 활용한 안전한 자체 호스팅 CI/CD 환경 구축"
description: "GitHub Actions와 호환되는 경량 Git 플랫폼 Gitea를 배포하고, Authelia OIDC 단일 로그인 강제 및 루트리스(Rootless) Docker-in-Docker 러너를 결합하여 호스트 탈출 위협을 차단한 안전한 프라이빗 CI/CD 파이프라인을 구축합니다."
date: 2026-10-23 10:00:00 +0900
tags: [docker-compose, homelab, git, ci-cd, security]
alt_url: /en/posts/gitea-rootless-docker-actions-runner-cicd/
mermaid: true
---

> GitLab의 무거운 리소스 부담을 덜어내고 경량으로 구동되는 Gitea를 배포하며, 자체 패스워드 로그인을 차단해 Authelia OIDC 단일 로그인을 강제하고 Rootless Docker-in-Docker 러너로 호스트 권한 탈취 위협을 줄인 프라이빗 CI/CD 파이프라인을 구성합니다.

> 이 글은 Gitea(`gitea/gitea:latest-rootless`), Gitea Act Runner(`gitea/runner:5-dind-rootless`), PostgreSQL, Authelia OIDC 기반 Docker Compose 환경을 기준으로 작성되었습니다.
{: .prompt-info }

> 처음에는 일반 이미지인 `gitea/gitea:latest`로 적었던 예제를 볼륨 경로와 SSH 포트에 맞는 rootless 이미지로 수정했습니다. 이전 예제로 이미 설치했다면 태그를 바꾸거나 `docker compose down`을 실행하기 전에 [Gitea 볼륨 확인과 복구 방법](/posts/gitea-docker-rootless-image-volume-ssh-paths/)을 먼저 확인해 주세요.
{: .prompt-info }

---

## 1. 홈서버에 자체 Git 및 CI/CD 인프라가 필요한 이유

오픈소스 협업이나 공개 저장소는 GitHub을 그대로 쓰는 편이 합리적입니다. 그럼에도 개인 홈랩에서 자체 Git 서버와 러너를 별도로 운영하는 이유는 다음 세 가지가 뚜렷하기 때문입니다.

- 홈랩 Compose 스택, 내부 인프라 설정, 개인 스크립트를 외부 클라우드에 올리지 않고 로컬 서버에 보관할 수 있습니다.
- 대용량 저장소나 컨테이너 이미지를 기가비트 내부망 속도로 빠르게 Push/Pull하고 자체 패키지 레지스트리로 활용할 수 있습니다.
- GitHub Actions 프라이빗 저장소의 무료 실행 분(minutes) 한도를 신경 쓰지 않고 개인 빌드 파이프라인을 자유롭게 돌릴 수 있습니다.

**Gitea**는 Go 언어로 작성되어 메모리 점유가 매우 낮고, **Gitea Actions**를 통해 GitHub Actions 워크플로우 문법(`.gitea/workflows/`)을 거의 그대로 재사용할 수 있습니다. `actions/checkout` 같은 기존 액션을 최소한의 수정으로 옮겨올 수 있다는 점이 큰 장점입니다.

| 비교 항목 | Gitea + Act Runner | GitLab CE | GitHub Free / Pro |
| :--- | :--- | :--- | :--- |
| **메모리 특성** | 경량 (단일 Go 바이너리) | 무거움 (수 GB 이상 상시 점유) | 로컬 리소스 0 |
| **CI/CD 방식** | GitHub Actions 호환 워크플로우 | 자체 GitLab CI/CD + 통합 DevSecOps | 관리형 러너 (프라이빗 분 단위 제한) |
| **운영 부담** | Docker Compose 2개 컨테이너 관리 | 백업·업그레이드·튜닝 부담 큼 | 관리 불필요 (SaaS) |
| **권장 용도** | 개인 홈랩, 사설 인프라 코드, 도커 빌드 | 사내 팀 협업, 통합 보안 스캔·이슈 관리 | 공개 저장소, 외부 PR 협업, 무관리 환경 |

**언제 자체 호스팅하지 말아야 하는가**: 외부 기여자의 Pull Request를 받아야 하거나 GitHub Marketplace 앱·Dependabot 생태계에 크게 의존하는 프로젝트라면 자체 호스팅이 오히려 협업 장벽이 됩니다. 또한 PostgreSQL 데이터베이스와 Git 저장소 볼륨(`gitea_data`)에 대한 자동화된 외부 백업 체계가 아직 없다면, 중요한 소스 코드는 백업이 검증되기 전까지 GitHub에 두는 편이 안전합니다.

---

## 2. 보안 아키텍처와 Rootless 러너 격리 원리

자체 호스팅 CI/CD 러너를 띄울 때 가장 흔한 실수는 호스트의 도커 소켓(`/var/run/docker.sock`)을 러너 컨테이너에 그대로 마운트하거나, 루트 권한으로 동작하는 표준 `docker:dind`를 쓰는 것입니다. 호스트 도커 소켓을 마운트하면 워크플로우 안의 빌드 스크립트가 호스트의 `/` 루트 파일시스템을 마운트한 새 컨테이너를 띄울 수 있어 사실상 **호스트 root 권한을 그대로 내어주는 것과 같습니다**.

이 위험을 줄이기 위해 스택 전체에 두 가지 방어선을 함께 적용했습니다.

1. **OIDC 단일 로그인 강제**: Gitea의 로컬 비밀번호 로그인 폼, 패스키, 일반 회원가입을 모두 끄고(`ENABLE_PASSWORD_SIGNIN_FORM: "false"`), 오직 [Authelia SSO](/posts/authelia-nginx-proxy-manager-sso-forward-auth/)를 통해서만 인증하도록 제한합니다.
2. **Rootless DinD 샌드박스**: `gitea/runner:5-dind-rootless` 이미지는 컨테이너 내부의 `dockerd`를 호스트 엔진과 분리해 비특권 사용자(`UID 1000`)의 User Namespace 안에서 실행합니다. 네트워크도 `slirp4netns` 유저스페이스 스택으로 격리되므로, 빌드 잡이 생성하는 컨테이너는 러너 내부 데몬에만 머무릅니다.

```mermaid
flowchart TD
    Dev["개발자 (HTTPS / SSH 2222)"] -->|"HTTPS (git.namju.kim)"| NPM["Nginx Proxy Manager"]
    Dev -->|"SSH (Port 2222)"| Gitea["Gitea Server (Port 3000)"]
    NPM -->|"proxy_network"| Gitea
    Gitea -->|"OIDC 토큰 검증"| Auth["Authelia SSO"]
    Gitea -->|"영속 데이터 저장"| PG["PostgreSQL (gitea DB)"]
    Runner["Gitea Act Runner (Rootless dockerd)"] -->|"Job 폴링 (HTTPS/gRPC)"| Gitea
```

러너는 외부에서 들어오는 인바운드 포트를 열지 않고, `GITEA_INSTANCE_URL`을 향해 아웃바운드 폴링(gRPC)으로 대기 중인 워크플로우 잡을 가져갑니다. 이 구조 덕분에 러너 컨테이너를 별도 방화벽 규칙 없이 안전하게 격리할 수 있습니다.

---

## 3. Gitea와 Runner Docker Compose 구성

`development/docker-compose.yaml` 전체 명세입니다. 호스트 SSH 데몬(22번 포트)과의 충돌을 피하기 위해 Gitea SSH 포트를 `2222`로 매핑하고, 기존 [공유 데이터베이스 스택](/posts/homelab-v2-postgresql-redis-database-stack/)의 `database_network`에 연결합니다.

```yaml
# development/docker-compose.yaml
name: development

services:
  gitea:
    image: gitea/gitea:latest-rootless
    container_name: gitea
    restart: unless-stopped
    environment:
      TZ: Asia/Seoul

      # PostgreSQL 데이터베이스 연동
      GITEA__database__DB_TYPE: postgres
      GITEA__database__HOST: postgres:5432
      GITEA__database__NAME: gitea
      GITEA__database__USER: gitea_user
      GITEA__database__PASSWD: ${GITEA_DB_PASSWORD:?required}
      GITEA__database__SSL_MODE: disable

      # 서버 및 URL 기본 설정
      GITEA__server__DOMAIN: git.namju.kim
      GITEA__server__ROOT_URL: https://git.namju.kim/
      GITEA__server__PROTOCOL: http
      GITEA__server__HTTP_PORT: 3000

      # Git SSH 포트 (호스트 충돌 방지를 위해 2222 사용)
      GITEA__server__SSH_DOMAIN: git.namju.kim
      GITEA__server__SSH_PORT: 2222
      GITEA__server__SSH_LISTEN_PORT: 2222

      # 사용자 등록 및 로그인 보안 통제
      GITEA__service__DISABLE_REGISTRATION: "false"
      GITEA__service__ALLOW_ONLY_EXTERNAL_REGISTRATION: "true"
      GITEA__service__SHOW_REGISTRATION_BUTTON: "false"
      GITEA__service__ENABLE_PASSWORD_SIGNIN_FORM: "false"
      GITEA__service__ENABLE_PASSKEY_AUTHENTICATION: "false"
      GITEA__service__REQUIRE_SIGNIN_VIEW: "true"

      # OIDC 자동 가입 매핑
      GITEA__oauth2_client__ENABLE_AUTO_REGISTRATION: "true"
      GITEA__oauth2_client__USERNAME: preferred_username

      # 패키지 레지스트리 및 Actions 활성화
      GITEA__packages__ENABLED: "true"
      GITEA__actions__ENABLED: "true"

    ports:
      - "${SERVER_IP:?required}:2222:2222"

    volumes:
      - gitea_data:/var/lib/gitea
      - gitea_config:/etc/gitea

    networks:
      - proxy_network
      - database_network
      - monitoring_network

  runner:
    image: gitea/runner:5-dind-rootless
    container_name: gitea-runner
    restart: unless-stopped
    privileged: true
    environment:
      TZ: Asia/Seoul
      GITEA_INSTANCE_URL: https://git.namju.kim
      GITEA_RUNNER_REGISTRATION_TOKEN: ${GITEA_RUNNER_TOKEN:?required}
      GITEA_RUNNER_NAME: homelab-runner
      GITEA_RUNNER_LABELS: "ubuntu-latest:docker://node:22-bookworm,docker:docker://docker:dind"
      CONFIG_FILE: /config.yaml
      DOCKERD_ROOTLESS_ROOTLESSKIT_NET: slirp4netns
      DOCKERD_ROOTLESS_ROOTLESSKIT_MTU: "65520"
    volumes:
      - runner_data:/data
      - runner_docker:/home/rootless/.local/share/docker
      - ./gitea/config.yaml:/config.yaml:ro
    networks:
      - proxy_network
      - monitoring_network

volumes:
  gitea_data:
  gitea_config:
  runner_data:
  runner_docker:

networks:
  proxy_network:
    external: true
  database_network:
    external: true
  monitoring_network:
    external: true
```

주요 환경 변수의 동작 원리를 정리하면 다음과 같습니다.

- **`ALLOW_ONLY_EXTERNAL_REGISTRATION: "true"` + `ENABLE_AUTO_REGISTRATION: "true"`**: 일반 회원가입 폼은 차단하면서도, Authelia OIDC 인증을 통과한 사용자는 첫 로그인 시 자동으로 Gitea 계정이 생성되도록 연결합니다.
- **`REQUIRE_SIGNIN_VIEW: "true"`**: 미인증 방문자가 저장소 목록이나 사용자 프로필을 탐색할 수 없게 모든 공개 뷰를 로그인 화면 뒤로 숨깁니다.
- **`GITEA_RUNNER_LABELS`**: 워크플로우의 `runs-on: ubuntu-latest` 요청을 `node:22-bookworm` 컨테이너 이미지로 매핑합니다.
- **`DOCKERD_ROOTLESS_ROOTLESSKIT_NET: slirp4netns` + `MTU: "65520"`**: RootlessKit 환경에서 중첩 컨테이너가 외부 레지스트리와 패키지 저장소로 안정적으로 통신할 수 있게 유저스페이스 네트워킹을 지정합니다.

---

## 4. Authelia OIDC 인증 연동 및 초기 관리자 부트스트랩

Gitea 관리자 콘솔(`https://git.namju.kim/admin/auths`)에서 신규 **OAuth2** 인증 소스를 추가합니다.

- **인증 이름**: `Authelia`
- **OAuth2 Provider**: `OpenID Connect`
- **클라이언트 ID**: `gitea`
- **클라이언트 시크릿**: Authelia에 등록한 PBKDF2 해시의 원문 시크릿
- **OpenID Connect Discovery URL**: `https://auth.namju.kim/.well-known/openid-configuration`

등록을 마치면 `https://git.namju.kim` 접속 시 로컬 아이디·비밀번호 입력창 대신 **"Authelia로 로그인" 버튼만 노출**됩니다. 버튼을 누르면 Authelia SSO 인증을 거쳐 OIDC 토큰의 `preferred_username` 클레임이 Gitea 사용자 이름으로 매핑되고 즉시 계정이 프로비저닝됩니다.

> **초기 관리자 부트스트랩 주의**: 첫 관리자 계정을 만들기 전에 `ENABLE_PASSWORD_SIGNIN_FORM: "false"`를 먼저 적용하면 `/admin/auths` 화면에 들어갈 수 없게 됩니다. 최초 설치 시점에는 잠시 패스워드 로그인을 열어 두고 Authelia OIDC 인증 소스를 등록한 뒤 끄거나, CLI(`docker exec -u git gitea gitea admin user ...`)로 초기 관리자 권한을 부여해야 합니다.
{: .prompt-info }

---

## 5. Actions Runner 등록 및 CI 파이프라인 검증

Gitea와 OIDC 연동이 정상 동작하면 아래 순서로 러너를 등록합니다.

1. Gitea 관리자 화면(**Site Administration → Actions → Runners**)에서 **Registration Token**을 복사합니다.
2. `development/.env`에 `GITEA_RUNNER_TOKEN=<토큰>`을 기입합니다.
3. 러너 컨테이너를 기동하고 `docker logs gitea-runner`로 `homelab-runner` 등록 완료 로그를 확인합니다.

```bash
docker compose up -d runner
```

### 샘플 워크플로우 테스트 (`.gitea/workflows/build-test.yaml`)

테스트 저장소 루트에 최소 워크플로우를 추가해 Rootless 환경에서 잡이 정상 실행되는지 검증합니다.

```yaml
name: Rootless Docker Build Test

on: [push]

jobs:
  test-build:
    runs-on: ubuntu-latest
    steps:
      - name: Checkout Code
        uses: actions/checkout@v4

      - name: Check User and Environment
        run: |
          whoami
          docker version
          id
```

커밋을 Push한 뒤 Gitea **Actions** 탭을 열면 `ubuntu-latest` 라벨을 잡은 `homelab-runner`가 컨테이너 내부에서 체크아웃과 셸 명령을 수행하고 녹색 체크로 완료되는 것을 확인할 수 있습니다. 호스트 도커 소켓을 전혀 건드리지 않고도 격리된 컨테이너 빌드 파이프라인이 동작합니다.

---

## 6. 운영 함정과 배포 전 체크리스트

Rootless 러너 구성은 호스트 소켓 마운트보다 훨씬 안전하지만, 운영 시 알아두어야 할 한계와 관리 포인트가 있습니다.

> **`privileged: true` 설정의 의미와 빌드 캐시 관리**: `gitea/runner:5-dind-rootless`에 여전히 `privileged: true`가 붙는 이유는 컨테이너 내부에서 RootlessKit이 User Namespace 생성과 마운트 시스템 콜을 수행해야 하기 때문입니다. 내부 `dockerd` 자체는 비특권 UID `1000`으로 권한을 낮춰 실행되므로 호스트 소켓 마운트보다 격리 수준이 높지만, 신뢰할 수 없는 외부 공개 PR 코드를 홈랩 러너에서 자동 실행하는 것은 여전히 피해야 합니다. 또한 `runner_docker` 볼륨에는 빌드 레이어와 이미지 캐시가 계속 쌓이므로 주기적으로 사용량을 점검하고 정리해야 합니다.
{: .prompt-warning }

운영에 투입하기 전 아래 4가지 항목을 점검합니다.

- [ ] `gitea_data` 볼륨과 PostgreSQL `gitea` 데이터베이스가 정기 백업 대상에 포함되어 있는가
- [ ] Git SSH 포트(`2222`)가 `${SERVER_IP}`에 바인딩되어 있고, 불필요한 외부 노출 범위가 없는가
- [ ] 미인증 브라우저로 `https://git.namju.kim` 접속 시 저장소가 숨겨지고(`REQUIRE_SIGNIN_VIEW: "true"`) Authelia 로그인 버튼만 표시되는가
- [ ] `runner_docker` 볼륨의 디스크 사용량을 모니터링하고 빌드 캐시 정리 주기를 정해 두었는가

{% linkpreview "https://docs.gitea.com/usage/actions/overview" %}
