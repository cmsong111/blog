---
title: "그누보드5 PHP 8.5와 MariaDB·Mailpit Docker Compose 개발환경 구성"
description: "그누보드5 v5.6.58에서 PHP 8.5, MariaDB 11.8, Mailpit을 Docker Compose와 Dev Container로 구성하고 data 권한·Apache 차단·메일 발송까지 검증합니다."
date: 2026-07-24 20:00:00 +0900
tags: [docker, docker-compose, healthcheck, dx, configuration]
alt_url: /en/posts/gnuboard5-docker-compose-dev-container/
mermaid: true
---

> 그누보드5(`v5.6.58`)를 로컬에서 실행할 때 반복되는 PHP 확장 불일치, `data/` 권한 충돌, 외부 SMTP 없는 메일 테스트 문제를 Docker Compose와 VS Code Dev Container 구성으로 정리했습니다. PHP 8.5.13, MariaDB 11.8.10, Mailpit v1.34.1 컨테이너 환경에서 설치 점검부터 Apache 보안 차단, 메일 수신까지 직접 검증한 설정과 주의사항을 다룹니다.

> 이 글의 모든 명령과 검증 출력은 공개 커밋 `335783c34` 기준의 그누보드5(`v5.6.58`) 저장소와 Docker Compose(`php:8.5-apache-trixie`, `mariadb:11.8`, `axllent/mailpit:v1.34.1`) 로컬 실행 결과에 근거합니다.
{: .prompt-info }

## 그누보드5 로컬 개발환경에서 반복되는 문제

그누보드5 스킨이나 플러그인을 수정할 때 로컬 호스트에 직접 Apache, PHP, MariaDB를 설치하면 세 가지 지점에서 시간이 자주 묶입니다.

첫째, PHP 확장 구성입니다. 기본 설치 화면(`/install/`)은 `mysqli`, `json`, `iconv`, `gd`를 필수로 검사하고 `mbstring`, `openssl`, `curl`을 권장합니다. 여기에 이미지 회전 보정(`exif`), 엑셀 처리(`zip`), 일부 영카트 연동(`soap`), XML 처리(`SimpleXML`)까지 챙기려면 호스트 OS마다 패키지 이름과 GD의 FreeType·WebP 빌드 옵션이 달라 재현이 어긋납니다.

둘째, `data/` 디렉터리 권한입니다. 소스 루트를 그대로 컨테이너에 바인드 마운트하면 웹 서버(`www-data`)가 `data/dbconfig.php`와 업로드 파일을 쓰지 못해 호스트에서 `chmod 707 data` 같은 우회를 두게 됩니다. 이 방식은 호스트 파일 소유권이 섞이거나 초기화할 때마다 워킹 트리가 지저분해집니다.

셋째, 로컬 메일 발송 검증입니다. 비밀번호 찾기나 회원가입 인증 같은 보안 메일은 `config.php`의 `G5_DOMAIN`과 SMTP 설정이 맞아야 테스트할 수 있습니다. 외부 메일 계정을 연결하면 테스트 메일이 실제 수신함으로 나가거나 계정 설정을 매번 바꿔야 합니다.

## 3개 컨테이너 구성과 네트워크·헬스체크 설계

이 세 가지 문제를 한 번에 정리하기 위해 `compose.yaml`을 `web`, `db`, `mailpit` 3개 서비스로 나누었습니다. 브라우저와 DB 클라이언트는 호스트 루프백(`127.0.0.1`)으로만 진입하고, 컨테이너끼리는 Compose 내부 DNS(`db:3306`, `mailpit:1025`)로 통신합니다.

```mermaid
flowchart TD
    Host["호스트 브라우저·IDE (127.0.0.1)"] -->|"HTTP :8080"| Web["web (PHP 8.5 + Apache)"]
    Host -->|"Web UI :8025"| Mailpit["mailpit (v1.34.1)"]
    Web -->|"SQL db:3306"| DB["db (MariaDB 11.8)"]
    Web -->|"SMTP mailpit:1025"| Mailpit
    Web -->|"중첩 볼륨 /var/www/html/data"| Vol["gnuboard-data 볼륨"]
```

저장소 루트의 `compose.yaml` 핵심 설정은 다음과 같습니다.

```yaml
# compose.yaml
services:
  web:
    build: .devcontainer
    command:
      - sh
      - -ec
      - |
        install -d -o www-data -g www-data -m 0755 /var/www/html/data
        exec apache2-foreground
    environment:
      G5_DOMAIN: "http://127.0.0.1:${GNUBOARD_WEB_PORT:-8080}"
      G5_SMTP: mailpit
      G5_SMTP_PORT: "1025"
    ports:
      - "127.0.0.1:${GNUBOARD_WEB_PORT:-8080}:80"
    volumes:
      - .:/var/www/html
      - gnuboard-data:/var/www/html/data
    depends_on:
      db:
        condition: service_healthy
      mailpit:
        condition: service_healthy

  db:
    image: mariadb:11.8
    environment:
      MARIADB_DATABASE: gnuboard
      MARIADB_USER: gnuboard
      MARIADB_PASSWORD: gnuboard
      MARIADB_RANDOM_ROOT_PASSWORD: "1"
    ports:
      - "127.0.0.1:${GNUBOARD_DB_PORT:-3306}:3306"
    volumes:
      - db-data:/var/lib/mysql
    healthcheck:
      test: ["CMD", "healthcheck.sh", "--connect", "--innodb_initialized"]
      interval: 5s
      timeout: 5s
      retries: 12
      start_period: 30s

  mailpit:
    image: axllent/mailpit:v1.34.1
    ports:
      - "127.0.0.1:${GNUBOARD_MAILPIT_PORT:-8025}:8025"

volumes:
  gnuboard-data:
  db-data:
```

이 구성에서 설계 의도가 분명히 드러나는 부분은 세 가지입니다.

1. **루프백 전용 바인딩과 `.env` 포트 동기화**: 모든 포트를 `127.0.0.1`에 묶어 같은 네트워크의 외부 기기에서 개발용 DB나 웹 UI에 접근하지 못하게 막습니다. 로컬에서 `8080`이나 `3306`이 이미 사용 중이라면 `compose.yaml`을 고치지 않고 저장소 루트 `.env`(Git 추적 제외)에 포트만 적습니다. `G5_DOMAIN`도 같은 `${GNUBOARD_WEB_PORT:-8080}` 변수를 참조하므로 포트와 메일 내 링크 주소가 자동으로 맞춰집니다.
2. **MariaDB 11.8 `healthcheck.sh`와 랜덤 root 비밀번호**: `db` 서비스는 단순 TCP 응답 대신 공식 이미지의 `healthcheck.sh --connect --innodb_initialized`를 사용합니다. InnoDB 엔진 초기화가 끝난 뒤에만 `healthy`가 되므로 [Docker Compose `depends_on`과 `service_healthy` 기동 순서](/posts/docker-compose-depends-on-healthy/)에서 정리한 초기 연결 실패를 피할 수 있습니다. `MARIADB_RANDOM_ROOT_PASSWORD: "1"`을 지정해 root 비밀번호를 파일에 하드코딩하지 않으면서도 앱은 `gnuboard` 계정으로 정상 접속합니다.
3. **Mailpit 이미지 내장 `HEALTHCHECK` 상속**: `mailpit` 서비스에는 `healthcheck:` 블록이 없지만 `web`의 `depends_on`에서 `condition: service_healthy`가 정상 동작합니다. `axllent/mailpit:v1.34.1` 이미지 자체에 `/mailpit readyz` 헬스체크가 정의되어 있기 때문입니다.

실제 이미지 메타데이터를 조회하면 내장 헬스체크를 바로 확인할 수 있습니다.

```bash
docker image inspect axllent/mailpit:v1.34.1 --format '{{json .Config.Healthcheck}}'
```

```json
{"Test":["CMD","/mailpit","readyz"],"Interval":15000000000,"StartPeriod":10000000000,"StartInterval":1000000000}
```

로컬에서 `docker compose up -d --build`를 실행한 측정에서는 `mailpit`이 약 1.8초, `db`(`11.8.10-MariaDB-ubu2404`)가 약 5.7초 만에 `healthy`로 전환된 직후 `web` 컨테이너가 기동했습니다.

## PHP 8.5 필수 확장과 Apache dotfile 차단

웹 컨테이너는 `php:8.5-apache-trixie`(검증 기준 `PHP 8.5.13`, `Apache/2.4.71`, `Debian 13 trixie`)를 베이스로 삼고 필요한 확장 5개와 Apache 설정만 추가합니다.

```dockerfile
# .devcontainer/Dockerfile
FROM php:8.5-apache-trixie

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        git libfreetype-dev libjpeg62-turbo-dev libpng-dev libwebp-dev libxml2-dev libzip-dev \
    && docker-php-ext-configure gd --with-freetype --with-jpeg --with-webp \
    && docker-php-ext-install -j"$(nproc)" exif gd mysqli soap zip \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --create-home --shell /bin/bash developer

COPY gnuboard.conf /etc/apache2/conf-available/gnuboard.conf
RUN a2enmod rewrite && a2enconf gnuboard
```

그누보드5 `install/library.check.php`와 `README.md`가 요구하는 11개 확장 중 6개는 베이스 이미지에 이미 포함되어 있고, 나머지 5개만 컴파일하면 모두 충족됩니다.

| 구분 | 확장 모듈 | `php:8.5-apache-trixie` 제공 방식 | 주요 용도 |
| :--- | :--- | :--- | :--- |
| 필수 (4) | `json`, `iconv` | 기본 포함 | 설치 응답 처리, 문자열 인코딩 변환 |
| 필수 (4) | `mysqli`, `gd` | 추가 빌드 (`freetype`, `jpeg`, `webp`) | MariaDB 연결, 기본 캡차·썸네일 생성 |
| 권장 (3) | `mbstring`, `openssl`, `curl` | 기본 포함 | 다국어 문자열, 보안 통신·외부 API 연동 |
| 선택 (4) | `SimpleXML` | 기본 포함 | XML 파싱 |
| 선택 (4) | `exif`, `zip`, `soap` | 추가 빌드 | 이미지 회전 보정, 엑셀 처리, 일부 영카트 연동 |

컨테이너 빌드 후 `php -m`과 `gd_info()`를 확인하면 11개 확장이 모두 로드되고 FreeType·JPEG·WebP 지원이 활성화됩니다. 웹 브라우저로 `/install/`에 접속했을 때도 서버 환경 점검 7개 항목이 모두 **확인**으로 통과합니다.

![그누보드5 설치 1단계 서버 환경 점검 화면에서 필수 4개와 권장 3개 항목이 모두 확인으로 표시된 상태](/assets/images/2026-07-24/gnuboard5-install-env-check.png)
_그림 1. `php:8.5-apache-trixie` 기반 로컬 Docker Compose 환경에서 `/install/` 접속 시 7개 서버 환경 점검 항목이 모두 통과한 화면_

한편 소스 루트(`.`) 전체를 `/var/www/html`에 바인드 마운트하면 `.git/`, `.env`, `.devcontainer/`, `compose.yaml`도 Apache 문서 루트 아래에 놓입니다. 이를 막으면서 그누보드 짧은 주소(`.htaccess`의 Rewrite 규칙)를 함께 쓰려면 Apache 설정을 명시해야 합니다.

```apache
# .devcontainer/gnuboard.conf
ServerName localhost

<Directory /var/www/html>
    Options -Indexes
    AllowOverride All

    <FilesMatch "^\.|^compose\.yaml$">
        Require all denied
    </FilesMatch>
</Directory>

<DirectoryMatch "^/var/www/html/(?:[^/]+/)*\.">
    Require all denied
</DirectoryMatch>
```

`AllowOverride All`과 `a2enmod rewrite`로 `.htaccess` 리라이트를 켜되, `Options -Indexes`로 디렉터리 목록 노출을 막고 `<FilesMatch>`·`<DirectoryMatch>`로 숨김 파일과 `compose.yaml` 접근을 차단합니다. 로컬 컨테이너에서 `curl`로 확인한 응답 코드는 다음과 같습니다.

```bash
for p in "/.env" "/.git/HEAD" "/.devcontainer/devcontainer.json" "/compose.yaml" "/img/" "/" "/install/"; do
  code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:8080${p}")
  echo "GET ${p} -> HTTP ${code}"
done
```

```text
GET /.env -> HTTP 403
GET /.git/HEAD -> HTTP 403
GET /.devcontainer/devcontainer.json -> HTTP 403
GET /compose.yaml -> HTTP 403
GET /img/ -> HTTP 403
GET / -> HTTP 200
GET /install/ -> HTTP 200
```

보호 대상 5개 경로는 모두 `403 Forbidden`으로 막히고, 정상 앱 경로(`/`, `/install/`)는 `200`으로 응답합니다.

## data 볼륨 중첩 마운트와 Mailpit 자동 연동

소스 코드는 호스트에서 바로 편집해야 하므로 `.:/var/www/html` 바인드 마운트가 필요하지만, 런타임 데이터까지 호스트에 떨어뜨리면 권한과 초기화 관리가 꼬입니다. 이 문제는 [Docker 볼륨과 바인드 마운트 권한 관리](/posts/docker-volume-bind-mount-permission/)에서 다룬 중첩 마운트 패턴으로 분리했습니다.

`compose.yaml`에서 `.:/var/www/html` 위에 `gnuboard-data:/var/www/html/data` Named Volume을 덮어씌우고, 컨테이너 기동 명령에서 `apache2-foreground` 실행 직전에 권한을 맞춥니다.

```sh
install -d -o www-data -g www-data -m 0755 /var/www/html/data
exec apache2-foreground
```

실제 설치와 재기동 테스트에서 확인한 동작은 다음과 같습니다.

- 컨테이너 내부 `/var/www/html/data`는 `www-data:www-data 755` 권한으로 초기화되며, 호스트에서 `chmod 707`을 실행하지 않아도 설치가 완료됩니다.
- 설치가 끝나면 `data/dbconfig.php`는 `gnuboard-data` 볼륨 내부에만 생성됩니다. `docker compose down && docker compose up -d`로 컨테이너를 내려도 설치 상태와 DB 데이터가 그대로 유지되고, `docker compose down -v`로 볼륨까지 지우면 초기 설치 화면으로 깔끔하게 돌아갑니다.
- 참고로 호스트에 `data/` 폴더가 원래 없었더라도, Docker가 중첩 볼륨을 마운트할 때 호스트 쪽에 빈 마운트포인트 디렉터리 `data/`를 자동으로 만듭니다. 파일은 호스트에 쓰이지 않고 `.gitignore`에 `data/`가 등록되어 있어 `git status`에는 잡히지 않습니다.

로컬 메일 테스트를 위해 `config.php`는 환경 변수가 있을 때만 값을 받아 쓰고, 없을 때는 기존 호스팅 기본값을 그대로 유지하도록 바뀌었습니다.

```php
// config.php (환경 변수 주입 변경 부분)
define('G5_DOMAIN', getenv('G5_DOMAIN') ?: '');
define('G5_SMTP',      getenv('G5_SMTP') ?: '127.0.0.1');
define('G5_SMTP_PORT', getenv('G5_SMTP_PORT') ?: '25');
```

이 방식 덕분에 컨테이너 밖의 기존 운영·호스팅 환경에는 영향이 없고, 컨테이너 내부에서는 `G5_SMTP=mailpit`, `G5_SMTP_PORT=1025`, `G5_DOMAIN=http://127.0.0.1:<포트>`가 자동으로 채워집니다. CLI에서 값을 빠르게 점검할 때는 `config.php`가 참조하는 `$g5_path`를 함께 넘겨야 경고가 나지 않습니다.

```bash
# 컨테이너 내부 (compose.yaml 환경 변수 적용)
docker compose exec web php -r '$g5_path=["path"=>"."]; require "config.php"; echo G5_DOMAIN, " / ", G5_SMTP, ":", G5_SMTP_PORT, "\n";'

# 환경 변수를 비운 상태 (기존 호스팅 기본값 호환 확인)
docker compose exec -e G5_DOMAIN= -e G5_SMTP= -e G5_SMTP_PORT= web php -r '$g5_path=["path"=>"."]; require "config.php"; var_dump(G5_DOMAIN, G5_SMTP, G5_SMTP_PORT);'
```

```text
# 컨테이너 내부 (Compose 환경 변수 적용)
http://127.0.0.1:8080 / mailpit:1025

# 환경 변수를 비운 상태 (기본값)
string(0) ""
string(9) "127.0.0.1"
string(2) "25"
```

특히 `G5_DOMAIN`은 단순 편의 설정이 아닙니다. 비밀번호 찾기 같은 보안 메일 발송 로직(`g5_security_mail_base_url()`)은 유효한 `G5_DOMAIN`이 없으면 발송을 거부하고 PHP 오류 로그에 `[g5 security mail] Valid G5_DOMAIN is required.`를 남깁니다. 실제 테스트에서도 `G5_DOMAIN=""`로 비웠을 때 `g5_security_mail_base_url()`이 `false`를 반환하고 Mailpit 수신 건수가 늘지 않았습니다.

반대로 기본 Compose 환경이나 `.env`로 포트를 바꾼 환경(`GNUBOARD_WEB_PORT=18081` 예시)에서 메일을 보내면, `mailpit:1025`를 통해 로컬 Mailpit 웹 UI에 즉시 수신되고 본문의 인증 링크 주소도 현재 포트에 맞춰 생성됩니다.

![Mailpit 웹 UI에서 그누보드5 비밀번호 찾기 테스트 메일과 G5_DOMAIN 링크가 수신된 화면](/assets/images/2026-07-24/gnuboard5-mailpit-received.png)
_그림 2. `.env`로 포트를 `18081`/`18026`으로 지정한 로컬 Docker Compose 환경에서 Mailpit `v1.34.1` 웹 UI에 수신된 테스트 메일과 `G5_DOMAIN` 링크_

## VS Code Dev Container 연계와 권한 분리

CLI에서 `docker compose up -d --build`로 쓰는 구성을 VS Code에서도 그대로 열 수 있도록 `.devcontainer/devcontainer.json`은 같은 `compose.yaml`을 가리킵니다.

```json
// .devcontainer/devcontainer.json
{
    "name": "그누보드5",
    "dockerComposeFile": "../compose.yaml",
    "service": "web",
    "workspaceFolder": "/var/www/html",
    "remoteUser": "developer",
    "overrideCommand": false,
    "shutdownAction": "stopCompose"
}
```

세 가지 옵션이 개발 셸과 웹 서버 프로세스를 깔끔하게 분리합니다.

- **`overrideCommand: false`**: Dev Containers는 기본값(`true`)일 때 컨테이너의 원래 명령을 `sleep infinity`로 덮어씁니다. 이 옵션을 `false`로 꺼 두어야 `compose.yaml`의 `install -d ... && exec apache2-foreground`가 그대로 실행되어 Apache가 PID 1로 유지됩니다.
- **`remoteUser: "developer"`**: 컨테이너 내부를 확인하면 Apache 마스터 프로세스는 `root`(PID 1), 워커 프로세스는 `www-data`(UID 33)로 동작하고, 개발자 셸은 Dockerfile에서 만든 비루트 계정 `developer`(UID 1000, `/bin/bash`)로 분리됩니다.
- **`shutdownAction: "stopCompose"`**: VS Code 창을 닫을 때 `web`만 남기지 않고 `db`·`mailpit`까지 Compose 스택 전체를 정리합니다.

> 검증 범위 안내: 컨테이너 내부에서 Apache(`root`/`www-data`)와 `developer`(UID 1000)의 프로세스·계정 분리 및 `/var/www/html` 쓰기 동작은 macOS Docker Desktop(VirtioFS) 환경에서 직접 확인했습니다. 다만 VS Code GUI에서 **Reopen in Container**를 클릭해 창을 닫을 때의 `shutdownAction` 동작과 네이티브 Linux 호스트(호스트 UID가 1000이 아닌 경우)의 `updateRemoteUserUID` 자동 매핑 동작은 CLI 실험 범위 밖이므로 공식 Dev Containers 스펙 기준으로 정리했습니다.
{: .prompt-info }

## 운영 적용 금지 범위와 선택 기준 정리

그누보드5 로컬 개발 방식은 팀과 작업 성격에 따라 선택 기준이 다릅니다.

| 방식 | 적합한 상황 | 장점 | 한계 |
| :--- | :--- | :--- | :--- |
| 호스트 직접 설치 (APM/Homebrew) | 단일 PHP 버전만 오래 유지하는 개인 환경 | 컨테이너 오버헤드 없음 | PHP 8.5 확장 재현·`data/` 초기화·메일 테스트 번거로움 |
| Docker Compose CLI (`compose.yaml`) | 호스트 IDE(PhpStorm, Vim 등)를 그대로 쓰며 런타임만 격리 | 명령 한 줄로 PHP·MariaDB·Mailpit 기동, `.env` 포트 전환 간편 | 호스트와 컨테이너 간 CLI 도구 버전 분리 필요 |
| VS Code Dev Container | 신규 합류자 온보딩, 팀 전체 PHP CLI·Git 환경 통일 | 컨테이너 내부 `php`·`git`·확장까지 동일하게 공유 | 초기 이미지 빌드 및 VS Code Remote 확장 의존 |

> 이 `compose.yaml`과 `.devcontainer` 구성은 **로컬 개발·검증 전용**입니다. 프로덕션 서버에 그대로 배포해서는 안 됩니다.
{: .prompt-warning }

운영 환경에서 쓰지 말아야 하는 이유는 분명합니다. `compose.yaml`에는 고정된 개발용 DB 비밀번호(`gnuboard`)가 들어 있고, `G5_DOMAIN`이 평문 HTTP(`http://127.0.0.1:...`)로 설정되어 있습니다. 또한 소스 루트 전체를 바인드 마운트하고 모든 발송 메일을 외부로 보내지 않고 Mailpit이 가로채므로, 실제 서비스에서는 전용 빌드 이미지, HTTPS 리버스 프록시, 시크릿 관리, 실제 SMTP/메일 릴레이로 별도 구성해야 합니다.

로컬 개발에 이 구성을 도입하거나 유지할 때는 다음 항목을 점검하면 시행착오를 줄일 수 있습니다.

- 기본 포트(`8080`, `3306`, `8025`)가 이미 사용 중이라면 `compose.yaml`을 수정하지 말고 저장소 루트 `.env`에 `GNUBOARD_WEB_PORT`, `GNUBOARD_DB_PORT`, `GNUBOARD_MAILPIT_PORT`를 지정합니다.
- 웹 설치 화면(`/install/`)에서 DB 호스트는 `localhost`가 아니라 Compose 서비스 이름인 `db`를, 사용자·비밀번호·DB 이름은 모두 `gnuboard`를 입력합니다.
- 설치를 처음부터 다시 테스트해야 할 때는 `docker compose down`이 아니라 `docker compose down -v`로 `gnuboard-data`와 `db-data` 볼륨을 함께 비웁니다.
- PHP 8.5 계열의 새 보안·버그 패치가 올라오면 `docker compose build --pull web && docker compose up -d`로 베이스 이미지를 갱신합니다.
- 네이티브 Linux 호스트에서 UID가 1000이 아닌 계정을 쓴다면, CLI `docker compose`만 사용할 때 파일 소유권 차이를 확인하고 필요 시 Dev Container의 `updateRemoteUserUID` 동작이나 호스트 권한 정책을 맞춥니다.

## 참고 자료

{% linkpreview "https://github.com/gnuboard/gnuboard5" %}

{% linkpreview "https://containers.dev/implementors/json_reference/" %}

{% linkpreview "https://mailpit.axllent.org/docs/install/docker/" %}
