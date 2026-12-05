---
title: "Docker Swarm 상태 있는 서비스의 배치 제약과 외부 DB 분리 기준"
description: "Docker Swarm 로컬 볼륨이 노드 drain 시 빈 볼륨으로 초기화되는 원인을 확인하고, node.labels 배치 제약, 공유 스토리지, 외부 DB 분리의 선택 기준을 정리합니다."
date: 2026-09-27 09:00:00 +0900
tags: [docker, storage, database, architecture]
alt_url: /en/posts/docker-swarm-stateful-storage-placement-constraints/
mermaid: true
---

> Docker Swarm에서 기본 `local` Named Volume을 쓰는 서비스는 노드가 `drain`되면 다른 노드에서 빈 볼륨으로 다시 시작됩니다. 3노드 실험 환경에서 로컬 볼륨 고립과 `node.labels` 배치 제약을 직접 확인하고, 공유 스토리지와 외부 DB 분리의 선택 기준을 정리합니다.

> 이 글의 로컬 볼륨 재배치와 배치 제약 결과는 격리된 `docker:29-dind`(내부 Docker Engine `29.10.1`, `linux/arm64`) 3노드 클러스터(`swarm-mgr1`, `swarm-wrk1`, `swarm-wrk2`)와 `alpine:3.21` 컨테이너로 직접 확인했습니다. 외부 공유 스토리지(NFS·CephFS)와 클러스터 외부 DB 분리는 별도 부하 테스트 없이 아키텍처 트레이드오프 기준으로 정리했습니다.
{: .prompt-info }

## 로컬 Named Volume이 노드 재배치에서 비어 버리는 이유

[Docker Swarm에서 서비스 복제와 노드 재배치](/posts/docker-swarm-service-replicas/)에서 살펴본 것처럼, Stateless 웹 서비스는 워커 노드가 `drain`되거나 장애로 빠지면 매니저가 다른 노드에 태스크를 새로 띄워 트래픽을 이어갑니다. 문제는 디스크 상태를 가진 Stateful 서비스에 같은 재배치가 일어날 때 시작됩니다.

Docker의 기본 볼륨 드라이버(`local`)는 [Docker 볼륨과 바인드 마운트](/posts/docker-volume-bind-mount-permission/)에서 다루는 단일 호스트 경로(`/var/lib/docker/volumes/<볼륨명>/_data`)에 데이터를 저장합니다. Swarm에는 클러스터 노드 간 로컬 볼륨을 자동으로 복제하거나 이동하는 분산 스토리지 계층이 기본 포함되어 있지 않습니다. 따라서 배치 제약 없이 `state-data` 볼륨을 마운트한 태스크가 다른 노드로 옮겨 가면, 새 노드는 같은 이름의 **빈 로컬 볼륨**을 새로 만듭니다.

3노드 클러스터에서 배치 제약이 없는 단일 복제본 서비스를 만들고 `swarm-wrk1`에서 데이터를 쓴 뒤 해당 노드를 `drain`해 보았습니다.

```bash
# 매니저 노드에서 실행: 배치 제약 없이 Named Volume 마운트
docker service create --name stateful-unpinned \
  --replicas 1 \
  --mount type=volume,source=state-data,target=/data \
  alpine:3.21 sh -c 'sleep 3600'

# 초기 배치 노드(swarm-wrk1)의 컨테이너에서 파일 기록
docker exec <container-id-on-wrk1> \
  sh -c 'echo "order-1001:paid:created_on=swarm-wrk1" > /data/orders.log'

# 매니저 노드에서 실행: swarm-wrk1 drain
docker node update --availability drain swarm-wrk1
docker service ps stateful-unpinned
```

`swarm-wrk1`을 `drain`하자 12초 만에 태스크가 `swarm-wrk2`로 재배치되었습니다. 하지만 새 컨테이너에서 `/data/orders.log`를 읽으면 파일이 존재하지 않습니다.

```text
# swarm-wrk1 drain 후 12초 만에 swarm-wrk2로 재배치
NAME                      NODE         DESIRED STATE   CURRENT STATE
stateful-unpinned.1       swarm-wrk2   Running         Running less than a second ago
 \_ stateful-unpinned.1   swarm-wrk1   Shutdown        Shutdown 1 second ago

# 새 노드(swarm-wrk2) 컨테이너에서 조회 → 빈 볼륨으로 초기화됨 (exit 1)
cat: can't open '/data/orders.log': No such file or directory

# 기존 노드(swarm-wrk1)의 state-data 로컬 볼륨 확인 → 원본 파일 잔존
order-1001:paid:created_on=swarm-wrk1
```

원본 데이터는 삭제된 것이 아니라 `swarm-wrk1`의 로컬 볼륨에 고립되어 있습니다. 단순 파일이라면 뒤늦게 발견할 수 있지만, PostgreSQL이나 MySQL 컨테이너라면 훨씬 위험합니다. 빈 데이터 디렉터리를 감지한 DB 엔트리포인트가 초기화를 다시 실행해 **빈 데이터베이스로 서비스가 정상 기동**되기 때문입니다. 애플리케이션이 그 상태로 쓰기를 시작하면 기존 노드와 새 노드의 데이터가 갈라지는 split-brain으로 이어집니다.

## node.labels 배치 제약으로 빈 볼륨 초기화 막기

로컬 볼륨을 유지하면서 빈 볼륨 초기화를 막는 가장 단순한 방법은 `node.labels`와 `--constraint`로 태스크가 실행될 노드를 고정하는 것입니다. 고정된 노드가 `drain`되거나 장애가 나면, 태스크가 엉뚱한 노드로 이동하는 대신 스케줄링 대기(`Pending`) 상태로 멈추도록 강제합니다.

```mermaid
flowchart TD
    A["swarm-wrk1 drain 발생"] --> B{"배치 제약 여부"}
    B -->|"제약 없음"| C["swarm-wrk2 재배치"]
    C --> D["빈 볼륨 생성·원본 고립"]
    B -->|"db==primary 고정"| E["Pending 대기 유지"]
    E --> F["active 복귀·원본 복구"]
```

이번에는 `swarm-wrk1`에 `db=primary` 라벨을 붙이고, 같은 라벨이 있는 노드에서만 실행되도록 제약을 걸어 동일한 `drain`과 복구 절차를 확인했습니다.

```bash
# 1. swarm-wrk1에 전용 라벨 부여 및 고정 배치 서비스 생성
docker node update --label-add db=primary swarm-wrk1

docker service create --name stateful-pinned \
  --replicas 1 \
  --constraint 'node.labels.db==primary' \
  --mount type=volume,source=pg-primary-data,target=/data \
  alpine:3.21 sh -c 'sleep 3600'

# 2. swarm-wrk1 컨테이너에 데이터 기록 후 drain
docker exec <container-id-on-wrk1> \
  sh -c 'echo "tx-2001:committed:node=swarm-wrk1" > /data/ledger.log'
docker node update --availability drain swarm-wrk1
docker service ps --no-trunc stateful-pinned

# 3. swarm-wrk1 복귀 후 기존 볼륨 데이터 확인
docker node update --availability active swarm-wrk1
```

`swarm-wrk1`을 `drain`하자 `stateful-pinned`는 `swarm-wrk2`로 이동하지 않고 `Pending` 상태로 머물렀습니다. `swarm-wrk2`에서 `docker volume ls --filter name=pg-primary-data`를 조회해도 볼륨이 하나도 생성되지 않았습니다.

```text
# swarm-wrk1 drain 직후 상태: 타 노드 이동 대신 Pending 대기
NAME                    NODE         DESIRED STATE   CURRENT STATE           ERROR
stateful-pinned.1                    Ready           Pending 4 seconds ago   "no suitable node (scheduling constraints not satisfied on 2 nodes; 1 node not available for new tasks)"
 \_ stateful-pinned.1   swarm-wrk1   Shutdown        Running 3 seconds ago

# swarm-wrk2의 pg-primary-data 볼륨 목록 → 0건 (빈 DB 초기화 차단)
DRIVER    VOLUME NAME

# swarm-wrk1 active 복귀 후 /data/ledger.log 조회 → 기존 데이터 유지
tx-2001:committed:node=swarm-wrk1
```

`swarm-wrk1`을 다시 `active`로 되돌리자 태스크가 같은 노드로 돌아오며 기존 `pg-primary-data` 볼륨을 마운트했고, `tx-2001:committed:node=swarm-wrk1`도 손실 없이 읽혔습니다. `docker stack deploy`용 `compose.yaml`에서는 `deploy.placement.constraints`로 같은 제약을 선언합니다.

```yaml
# stack.yml (발췌: 핵심 placement 및 volume 설정)
services:
  db:
    image: postgres:17-alpine
    volumes:
      - pg-primary-data:/var/lib/postgresql/data
    deploy:
      replicas: 1
      placement:
        constraints:
          - node.labels.db == primary

volumes:
  pg-primary-data:
```

이 방식은 데이터 정합성을 지키지만 **가용성과 맞바꿉니다**. 고정 노드가 재부팅되거나 점검 중인 동안 서비스는 자동으로 다른 노드에 복구되지 않고 다운타임이 발생합니다.

## Stateful 서비스 운영 전략 3가지 비교

Swarm에서 상태를 다루는 패턴은 크게 세 가지로 나뉩니다. 로컬 볼륨 + 배치 제약만 이번 3노드 환경에서 직접 검증했고, 외부 공유 스토리지와 클러스터 외부 DB 분리는 각 스토리지 계층의 특성과 운영 트레이드오프를 기준으로 비교합니다.

| 전략 | 데이터 저장 위치 | 노드 `drain`/장애 시 동작 | 장점 | 한계·주의점 | 권장 사용처 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **1. 노드 고정 배치 제약** (`node.labels` + 로컬 볼륨) | 지정된 단일 노드의 로컬 디스크(`/var/lib/docker/volumes`) | 타 노드로 이동하지 않고 **`Pending` 대기** → 빈 DB 초기화·split-brain 차단 (실측 확인) | 추가 스토리지 불필요, 로컬 디스크 I/O 성능 유지, 설정 단순 | 고정 노드 복구까지 **다운타임 발생**(자동 failover 불가), 디스크 손실 시 별도 백업 필수 | 소규모 서비스, 홈랩, 짧은 점검 다운타임을 허용하는 내부 도구 |
| **2. 외부 공유 스토리지** (NFS, GlusterFS, CephFS, 클라우드 볼륨 플러그인) | Swarm 노드 외부의 네트워크 공유 스토리지 | 타 노드로 자동 재배치되어 동일 데이터 경로 마운트 | 노드 장애 시 자동 복구 가능, 여러 노드의 동시 파일 공유(RWX) 지원 | 네트워크 지연 및 파일 락(`flock`)·`fsync` 특성으로 **고부하 RDBMS에 부적합**, 스토리지 자체가 단일 장애점(SPOF) 위험 | 사용자 업로드 파일, 공유 정적 자산, 저빈도 설정·로그 저장소 |
| **3. 클러스터 외부 전용·관리형 DB 분리** (RDS, Cloud SQL, 전용 HA DB 서버) | Swarm 클러스터 외부의 독립 DB 서버·클러스터 | Swarm 워커 노드는 완전한 **Stateless**로 자유롭게 스케일·`drain`·교체 | 자동 백업·PITR·복제·failover를 DB 계층에 위임, Swarm 운영 단순화 | 네트워크 구간 보안(TLS·방화벽·VPC)과 별도 DB 비용·운영 필요 | **프로덕션 RDBMS(PostgreSQL·MySQL) 및 핵심 트랜잭션 워크로드 (권장)** |

세 전략의 차이는 **"장애가 났을 때 무엇을 포기할 것인가"**로 정리됩니다. 배치 제약은 자동 failover를 포기하는 대신 로컬 디스크 성능과 단순함을 얻고, 외부 공유 스토리지는 파일 단위 이동성을 얻는 대신 네트워크 I/O 지연과 스토리지 운영 복잡도를 떠안습니다.

## Swarm 내부에 상태를 두지 말아야 하는 기준

노드 고정 배치 제약이나 NFS 마운트로 데이터베이스까지 Swarm 안에 넣으려는 시도는 소규모 환경에서는 편리해 보이지만, 다음 조건 중 하나라도 해당하면 상태를 클러스터 밖으로 분리하는 편이 안전합니다.

- **PostgreSQL·MySQL 같은 프로덕션 RDBMS에 자동 failover와 시점 복구(PITR)가 필요한 경우**: Swarm의 스케줄러는 컨테이너 프로세스 수만 유지할 뿐, Primary 승격이나 WAL 복제 상태를 조율하지 않습니다.
- **NFS나 분산 파일시스템 위에 RDBMS 데이터 디렉터리를 올리려는 경우**: 네트워크 단절이나 캐시 지연 상황에서 파일 락(`flock`)과 `fsync` 보장이 어긋나면 데이터 손상이나 급격한 지연이 생길 수 있습니다. 공유 파일시스템은 업로드 파일이나 정적 자산처럼 파일 단위 읽기·쓰기 워크로드에 한정해 쓰는 편이 낫습니다.
- **노드 교체나 롤링 패치가 잦은 환경**: 특정 노드에 상태가 묶여 있으면 OS 보안 패치나 인스턴스 교체 때마다 서비스 중단 일정을 따로 잡아야 합니다.

핵심 트랜잭션 DB를 클러스터 외부의 관리형 서비스(RDS, Cloud SQL)나 전용 HA DB 서버로 분리하면, Swarm 워커 노드는 언제든 `drain`하고 교체할 수 있는 Stateless 풀로 유지됩니다.

## 운영 함정과 적용 전 체크리스트

> 주의: `node.labels` 배치 제약은 **노드 이동으로 인한 빈 볼륨 초기화**만 막아 줍니다. 고정된 노드의 디스크 자체가 고장 나면 로컬 볼륨 데이터는 그대로 유실되므로, 배치 제약을 쓰더라도 호스트 외부로 주기적인 덤프(`pg_dump`)나 스냅샷 백업을 반드시 분리해 두어야 합니다.
{: .prompt-warning }

실제 스택에 적용할 때 자주 부딪히는 함정과 점검 항목을 정리합니다.

- **라벨 오타로 인한 영구 `Pending` 확인**: `node.labels.db==primary`처럼 제약 조건을 잘못 적거나 노드에 라벨을 빠뜨리면 서비스가 오류 없이 계속 `Pending`에 머뭅니다. 배포 직후 `docker service ps --no-trunc <서비스명>`으로 `no suitable node` 메시지가 없는지 확인합니다.
- **볼륨과 서비스의 1:1 복제본 유지**: 로컬 볼륨이나 비공유 블록 스토리지를 쓰는 DB 서비스는 반드시 `replicas: 1`로 제한하고, 실수로 `docker service scale`이 실행되지 않도록 배포 파이프라인과 Compose 파일에서 고정합니다.
- **단일 노드 점검 절차 문서화**: 배치 제약을 쓰는 서비스는 `drain` 즉시 다운타임이 발생하므로, 점검 전 공지·백업 확인 후 `drain → 작업 → active → 데이터 확인` 순서를 팀 런북에 남겨 둡니다.
- **외부 DB 분리 시 네트워크·시크릿 경계 점검**: DB를 Swarm 외부로 뺐다면 워커 노드 대역만 허용하는 방화벽/VPC 규칙, TLS 연결 강제, 그리고 Swarm `secret`을 통한 접속 자격증명 주입을 함께 구성합니다.

## 참고 자료

{% linkpreview "https://docs.docker.com/engine/swarm/services/" %}

{% linkpreview "https://docs.docker.com/engine/storage/volumes/" %}
