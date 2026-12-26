---
title: "PostgreSQL 18 Docker 볼륨 경로 변경과 17 데이터 이전"
description: "postgres:18 이미지가 /var/lib/postgresql/data 마운트에서 종료되는 이유를 재현하고, pg_dumpall로 PostgreSQL 17의 역할과 데이터를 새 볼륨에 옮겨 검증합니다."
date: 2026-08-27 10:00:00 +0900
tags: [postgresql, docker, docker-compose, homelab, troubleshooting]
alt_url: /en/posts/postgresql-17-to-18-docker-volume-migration/
---

> `postgres:17`을 `postgres:18`로 바꾸면 기존 Compose 설정으로는 컨테이너가 시작되지 않습니다. 18부터 볼륨을 `/var/lib/postgresql`에 연결해야 하고, 17에서 만든 데이터는 별도로 옮겨야 합니다.

> `postgres:17`(17.12)과 `postgres:18`(18.7) 공식 Debian 이미지로 2026년 12월에 확인했습니다. 볼륨 경로 규칙은 `postgres:19`(19.0)에서도 같습니다. 역할 2개와 작은 데이터베이스 2개를 `pg_dumpall`로 옮긴 결과이며, 대용량 데이터의 소요 시간은 측정하지 않았습니다.
{: .prompt-info }

---

## 1. 태그만 18로 바꿨을 때 나타나는 오류

PostgreSQL 17까지는 아래처럼 데이터 디렉터리에 볼륨을 직접 연결하는 구성이 일반적이었습니다.

```yaml
services:
  postgres:
    image: postgres:17
    volumes:
      - postgres_data:/var/lib/postgresql/data
```

여기서 이미지 태그만 `postgres:18`로 바꾸면 컨테이너가 종료 코드 `1`로 멈춥니다. 로그의 핵심은 다음과 같습니다.

```text
Error: in 18+, these Docker images are configured to store database data in a
       format which is compatible with "pg_ctlcluster" (specifically, using
       major-version-specific directory names).
       ...
       Counter to that, there appears to be PostgreSQL data in:
         /var/lib/postgresql/data
```

`restart: unless-stopped`를 쓰고 있다면 컨테이너가 재시작을 반복하는 것처럼 보일 수 있습니다. 이때 `docker compose logs postgres`를 확인하면 위 메시지가 남아 있습니다.

원인은 두 가지가 겹쳐 있습니다. 하나는 이미지가 데이터를 저장하는 경로가 바뀐 것이고, 다른 하나는 PostgreSQL의 메이저 버전이 바뀌면 이전 버전의 데이터 디렉터리를 그대로 열 수 없다는 점입니다. 그래서 경로만 고쳐서는 해결되지 않습니다.

연결 방식별로 실행한 결과를 정리하면 차이가 분명합니다.

| 이미지 | 볼륨 상태 | 연결 위치 | 결과 |
| :--- | :--- | :--- | :--- |
| `postgres:18` | 17 데이터 | `/var/lib/postgresql/data` | 종료 코드 1 |
| `postgres:18` | 비어 있음 | `/var/lib/postgresql/data` | 종료 코드 1 |
| `postgres:18` | 17 데이터 | `/var/lib/postgresql` | 종료 코드 1 |
| `postgres:18` | 비어 있음 | `/var/lib/postgresql` | 정상 시작 |

두 번째 줄에서 보듯 **새로 설치하는 경우에도** 예전 경로를 쓰면 시작되지 않습니다. `postgres:latest`도 이제 18 이후 버전을 가리키므로, 예전 Compose 예제를 그대로 가져와 실행하면 같은 오류를 만납니다.

---

## 2. 버전별 하위 디렉터리로 바뀐 PGDATA

두 이미지의 기본값을 출력하면 바뀐 부분이 보입니다.

```bash
docker run --rm postgres:17 sh -c 'echo $PGDATA'
docker run --rm postgres:18 sh -c 'echo $PGDATA'
```

```text
/var/lib/postgresql/data
/var/lib/postgresql/18/docker
```

이미지에 선언된 `VOLUME`도 `/var/lib/postgresql/data`에서 `/var/lib/postgresql`로 올라갔습니다. 메이저 버전이 경로에 들어가면 하나의 볼륨 아래에 버전별 디렉터리를 나란히 둘 수 있습니다. `pg_upgrade --link`는 하드 링크를 사용하므로 이전 데이터와 새 데이터가 같은 파일 시스템에 있어야 하는데, 이 구조에서는 마운트 경계에 걸리지 않습니다.

반대로 **17 이하에서 `PGDATA`는 그대로 두고 볼륨만 `/var/lib/postgresql`로 옮기면 위험합니다.** 17 이미지는 여전히 `/var/lib/postgresql/data`를 볼륨으로 선언합니다. 상위 경로만 연결하면 Docker가 `data` 위치에 이름 없는 볼륨을 따로 만듭니다.

```text
postgres_data                      -> /var/lib/postgresql
6e017f5c940c4354df6ed24e2275bca7…  -> /var/lib/postgresql/data
```

이 상태에서 테이블을 만들고 컨테이너를 지운 뒤 같은 설정으로 다시 실행하자, 새 익명 볼륨이 연결되면서 테이블이 보이지 않았습니다. 17에는 `/var/lib/postgresql/data`, 18에는 `/var/lib/postgresql`로 버전과 경로를 함께 맞춰야 합니다. 17에서 새 구조를 미리 쓰려면 공식 이미지 문서의 안내대로 `PGDATA=/var/lib/postgresql/17/docker`를 지정하고 기존 파일도 그 위치로 옮겨야 합니다.

---

## 3. 이전 방법 선택하기

메이저 버전 사이의 데이터를 옮기는 방법은 크게 두 가지입니다.

| 기준 | `pg_dumpall` | `pg_upgrade` |
| :--- | :--- | :--- |
| 동작 | SQL로 내보낸 뒤 새 서버에 다시 실행 | 기존 데이터 파일을 새 버전에 맞게 이전 |
| 필요한 환경 | 실행 중인 이전 서버와 새 서버 | 두 버전의 PostgreSQL 실행 파일 |
| 원본 보존 | 기존 볼륨을 건드리지 않음 | `--link`를 쓰면 새 서버 시작 후 이전 클러스터를 안전하게 쓸 수 없음 |
| 적합한 경우 | 데이터가 작고 잠시 멈춰도 되는 홈랩 | 데이터가 커서 다시 적재하는 시간이 부담되는 경우 |

공식 이미지에는 해당 메이저 버전의 실행 파일만 들어 있습니다. `pg_upgrade`를 쓰려면 두 버전을 함께 담은 이미지를 따로 준비해야 합니다. 또 18의 `initdb`는 데이터 체크섬을 기본으로 켭니다. 체크섬 없이 만든 17 클러스터를 `pg_upgrade`로 옮길 때는 두 클러스터의 체크섬 설정도 맞춰야 합니다.

홈랩의 서비스 데이터베이스는 대부분 크기가 작아 `pg_dumpall`이 간단합니다. 데이터베이스뿐 아니라 역할과 비밀번호 해시까지 한 번에 옮기고, 원본 볼륨을 그대로 남겨 되돌리기도 쉽습니다.

---

## 4. pg_dumpall로 새 볼륨에 옮기기

아래 순서는 서비스 이름과 컨테이너 이름이 모두 `postgres`인 구성을 기준으로 합니다. 먼저 데이터베이스에 쓰는 앱을 모두 멈춥니다. 덤프를 뜬 뒤에 들어온 데이터는 새 서버로 옮겨지지 않기 때문입니다.

### 17에서 내보내기

```bash
docker exec postgres pg_dumpall -U postgres > all17.sql
echo $?
tail -n 3 all17.sql
```

종료 코드가 `0`이고 파일 끝에 `PostgreSQL database cluster dump complete`가 있는지 확인합니다. 이 파일에는 역할의 비밀번호 해시와 모든 데이터가 들어 있으므로 Git 저장소에 넣지 말고 접근 권한을 제한합니다.

PostgreSQL 문서는 가능하면 새 버전의 `pg_dumpall`로 이전 서버를 덤프하도록 권장합니다. 여기서는 추가 컨테이너 없이 진행하려고 17에 들어 있는 도구를 사용했고, 아래 데이터에서는 문제없이 복원됐습니다. 확장이나 복잡한 객체가 많다면 18 이미지의 `pg_dumpall`을 17 서버에 연결해 사용하는 편이 좋습니다.

`POSTGRES_USER`를 다른 이름으로 지정했다면 이후 명령의 `-U postgres`도 그 이름으로 바꿉니다.

### Compose 설정 바꾸기

17 컨테이너를 내린 뒤 이미지, 볼륨 이름, 연결 위치를 함께 바꿉니다. `down`에 `-v`를 붙이면 기존 볼륨까지 지워지므로 사용하지 않습니다.

```bash
docker compose down
```

```diff
 services:
   postgres:
-    image: postgres:17
+    image: postgres:18
     volumes:
-      - postgres_data:/var/lib/postgresql/data
+      - postgres18_data:/var/lib/postgresql

 volumes:
-  postgres_data:
+  postgres18_data:
```

볼륨 이름을 새로 정한 이유는 원본을 보존하기 위해서입니다. 기존 이름을 재사용하면 앞에서 본 것처럼 17 데이터가 감지되어 18이 시작되지 않습니다.

### 18로 복원하기

```bash
docker compose up -d --wait postgres
until docker exec postgres pg_isready -h 127.0.0.1 -U postgres; do sleep 1; done
docker exec -i postgres psql -X -U postgres -d postgres < all17.sql > restore.log 2>&1
echo $?
grep -E 'ERROR|FATAL|error:' restore.log
```

`--wait`는 헬스체크가 없으면 컨테이너가 실행됐는지만 확인합니다. 초기화가 끝나기 전에 복원하지 않도록 `pg_isready`로 TCP 접속까지 기다립니다. 이 단계가 끝나지 않으면 `Ctrl+C`로 멈추고 `docker compose logs postgres`를 확인합니다.

종료 코드는 `0`이어야 하고, 실험에서는 아래 메시지가 한 건만 남았습니다.

```text
ERROR:  role "postgres" already exists
```

새 컨테이너가 `postgres` 역할을 이미 만들었기 때문에 나오는 메시지이며, 다음 문장부터는 계속 실행됩니다. 다른 오류가 있다면 앱을 연결하기 전에 원인을 확인해야 합니다. 종료 코드가 `0`이 아니면 복원이 실패한 것입니다. 반대로 `psql`은 SQL 오류가 나도 계속 진행하고 `0`을 돌려줄 수 있으므로 **종료 코드와 로그를 함께 확인해야 합니다.** 위 메시지가 아예 없다면 덤프가 실행되지 않았을 가능성이 있습니다.

덤프에는 이전 관리자 역할의 비밀번호도 들어 있습니다. 새 `.env`에 다른 관리자 비밀번호를 적었더라도 복원 뒤에는 17에서 쓰던 비밀번호가 적용됩니다.

마지막으로 쿼리 플래너가 사용할 통계를 만듭니다.

```bash
docker exec postgres vacuumdb -U postgres --all --analyze-in-stages
```

---

## 5. 데이터와 권한 확인하기

컨테이너가 실행된다는 사실만으로는 이전이 끝났다고 볼 수 없습니다. 실험에서는 아래 항목을 원본과 비교했습니다.

| 확인 항목 | 17 원본 | 18 복원 결과 |
| :--- | :--- | :--- |
| `gitea.repo` 행 수 | 1,000 | 1,000 |
| 시퀀스의 다음 번호 | 1,001 | 1,001 |
| `outline.doc` 행 수 | 250 | 250 |
| 데이터베이스 소유자 | 서비스별 역할 | 동일 |
| 기존 비밀번호 로그인 | 성공 | 성공 |

서버에서 데이터베이스 소유자와 저장 위치를 확인하는 명령은 다음과 같습니다.

```bash
docker exec postgres psql -U postgres -Atc \
  "select datname, pg_get_userbyid(datdba) from pg_database where not datistemplate"
docker exec postgres psql -U postgres -Atc "show data_directory"
```

두 번째 명령은 `/var/lib/postgresql/18/docker`를 출력해야 합니다.

그다음 컨테이너를 한 번 재생성하고 같은 데이터를 다시 조회합니다. 볼륨을 잘못 연결한 문제는 처음 실행할 때가 아니라 컨테이너를 다시 만들 때 드러나기 때문입니다.

```bash
docker compose down
docker compose up -d --wait postgres
```

비밀번호 로그인은 컨테이너 밖이나 다른 컨테이너에서 확인하는 편이 정확합니다. 공식 이미지의 기본 `pg_hba.conf`는 컨테이너 안의 로컬 접속을 비밀번호 없이 허용합니다.

---

## 6. 되돌리기와 운영 체크리스트

문제가 생기면 18을 멈추고 Compose를 `postgres:17`과 `postgres_data:/var/lib/postgresql/data`로 되돌립니다. 실험에서도 이전이 끝난 뒤 17 볼륨을 다시 연결해 1,000행을 조회할 수 있었습니다. 다만 18로 전환한 뒤 앱이 새로 쓴 데이터는 17에 없습니다. 되돌릴 가능성이 있다면 쓰기를 열기 전에 검증을 마쳐야 합니다.

> `postgres:latest`는 새 메이저 버전이 나오면 가리키는 이미지가 바뀝니다. 데이터베이스는 `postgres:18`처럼 메이저 버전을 고정하고, 다음 메이저 업그레이드는 백업과 함께 계획해서 진행하세요.
{: .prompt-warning }

- [ ] 앱을 멈춘 뒤 덤프했고, 파일 끝의 완료 문구를 확인했는가
- [ ] 17은 `/var/lib/postgresql/data`, 18은 `/var/lib/postgresql`에 연결했는가
- [ ] 복원 종료 코드가 `0`이고 `restore.log`의 오류가 `role "postgres" already exists` 한 건뿐인가
- [ ] 행 수, 소유자, 앱 계정 로그인을 원본과 비교했는가
- [ ] 컨테이너를 재생성한 뒤에도 데이터가 남아 있는가
- [ ] 17 볼륨과 덤프 파일의 보관 기간을 정했는가

여러 앱이 PostgreSQL 하나를 함께 쓰는 구성과 역할 분리는 [홈랩 PostgreSQL·Redis 통합 스택](/posts/homelab-v2-postgresql-redis-database-stack/)에서 다룹니다.

{% linkpreview "https://github.com/docker-library/postgres/pull/1259" %}
{% linkpreview "https://www.postgresql.org/docs/18/upgrading.html" %}
