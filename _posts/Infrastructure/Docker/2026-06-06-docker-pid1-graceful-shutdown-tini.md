---
title: "Docker 컨테이너 PID 1 프로세스와 Graceful Shutdown 설정"
description: "docker stop 시 Exit Code 137(SIGKILL)로 강제 종료되는 PID 1 시그널 차단 원인을 실측하고, Exec form, exec 엔트리포인트, tini(--init), Spring Boot Graceful Shutdown 설정을 정리합니다."
date: 2026-06-06 12:00:00 +0900
tags: [docker, linux, troubleshooting]
alt_url: /en/posts/docker-pid1-graceful-shutdown-tini/
mermaid: true
---

> `docker stop`을 실행했을 때 컨테이너가 바로 내려가지 않고 정확히 10초를 기다린 뒤 `ExitCode=137`로 끝난다면, 애플리케이션이 `SIGTERM`을 받지 못한 채 `SIGKILL`로 강제 종료된 것입니다. `entrypoint.sh` 셸 래퍼, Exec form, `--init`(`tini`) 세 가지 실행 방식의 종료 시간과 종료 코드를 로컬에서 비교하고 Spring Boot 무중단 종료 연동 기준을 정리했습니다.

> 본 글의 실행 결과는 Docker Engine `29.9.3` (`linux/arm64`), `eclipse-temurin:21-jre-alpine` (`OpenJDK 21.0.12.1`) 환경에서 확인했습니다.
{: .prompt-info }

## docker stop 10초 지연과 강제 종료의 구조

`docker stop`은 컨테이너의 PID 1 프로세스에 두 단계로 종료 시그널을 보냅니다. 먼저 정상 종료를 요청하는 `SIGTERM`(15)을 전달하고, 기본 10초(`-t` 옵션으로 조정 가능) 동안 프로세스가 스스로 종료하기를 기다립니다. 10초가 지나도 PID 1이 살아 있으면 커널이 거부할 수 없는 `SIGKILL`(9)을 보내 프로세스를 즉시 죽입니다.

```mermaid
sequenceDiagram
    autonumber
    participant Docker as Docker Engine
    participant PID1 as PID 1 (sh / java / tini)
    participant App as Java App (자식 프로세스)

    Docker->>PID1: SIGTERM (15) 전송
    alt 셸 스크립트가 PID 1 (exec 누락)
        Note over PID1: 시그널 핸들러 없음 → SIGTERM 무시
        Note over Docker: 10초 타임아웃 대기
        Docker->>PID1: SIGKILL (9) 강제 종료 (Exit 137)
    else Exec form 또는 tini(--init)
        PID1->>App: SIGTERM 전달 (또는 직접 수신)
        App->>App: 진행 중 요청 드레인 & 커넥션 정리
        App-->>Docker: 정상 종료 (Exit 143 / 0)
    end
```

`SIGKILL`로 종료되면 컨테이너 종료 코드는 `128 + 9 = 137`이 됩니다. 롤링 배포나 컨테이너 재시작 시점에 이 현상이 반복되면 단순한 10초 지연을 넘어 실제 장애로 이어집니다.

- **진행 중 HTTP 요청 502 유실**: 결제 승인이나 파일 업로드처럼 수 초가 걸리는 API 요청이 처리 도중 커넥션이 끊기면서 클라이언트에 `502 Bad Gateway`가 반환됩니다.
- **데이터 정합성과 커넥션 풀 누수**: 데이터베이스 트랜잭션이 정상 커밋·롤백되지 못하고, Kafka 컨슈머는 처리 완료한 메시지의 오프셋을 커밋하기 전에 종료되어 재기동 후 중복 소비가 발생합니다.
- **배포 파이프라인 지연**: 서비스 컨테이너가 여러 개인 스택을 재배포할 때마다 컨테이너당 10초씩 불필요하게 대기해 배포와 롤백 시간이 길어집니다.

## Linux PID 1의 특수성과 셸 래퍼 함정

리눅스 커널은 PID 네임스페이스의 첫 번째 프로세스(PID 1)에 일반 프로세스와 다른 규칙을 적용합니다.

1. **기본 시그널 핸들러 무시**: 일반 프로세스는 핸들러를 등록하지 않아도 `SIGTERM`을 받으면 종료되지만, PID 1은 자신이 명시적으로 시그널 핸들러를 등록하지 않은 `SIGTERM`·`SIGINT`를 커널 레벨에서 무시합니다.
2. **고아 프로세스 회수(Zombie Reaping)**: 부모가 먼저 죽은 고아 프로세스는 PID 1에 입양되며, PID 1이 `wait()`로 회수하지 않으면 좀비 프로세스(`<defunct>`)가 PID 테이블에 누적됩니다.

컨테이너에서 가장 흔히 발생하는 문제는 **셸(`/bin/sh`)이 PID 1 자리를 차지하고 실제 애플리케이션(`java`, `node`, `python`)이 자식 프로세스로 실행되는 구조**입니다.

- Dockerfile을 Shell form(`CMD java -jar app.jar`)으로 쓰면 Docker가 내부적으로 `/bin/sh -c "java -jar app.jar"`로 감쌉니다.
- 혹은 초기화 스크립트(`entrypoint.sh`) 끝에서 `exec` 없이 `java -jar app.jar`를 호출하면 `entrypoint.sh`가 PID 1로 남고 `java`는 PID 7 같은 자식 프로세스가 됩니다.

> 실측에서 확인한 미묘한 차이: Alpine의 BusyBox `ash`는 `CMD java GracefulApp`처럼 후속 명령이 없는 단일 셸 명령에서 tail-call `exec` 최적화를 수행해 우연히 `java`가 PID 1이 되기도 합니다. 하지만 `entrypoint.sh` 뒤에 다른 명령이 붙거나 Debian/Ubuntu 기반 `dash`/`bash` 이미지에서는 즉시 `sh`가 PID 1로 남아 시그널 전달이 끊기므로, 셸 최적화에 의존하지 말고 반드시 Exec form이나 `exec`를 명시해야 합니다.
{: .prompt-warning }

## 셸 스크립트 vs Exec form vs --init(tini) 실측 비교

ShutdownHook에서 `SIGTERM`을 받으면 1초간 요청을 드레인하고 로그를 남기는 최소 Java 21 앱(`GracefulApp`)으로 세 가지 실행 방식을 로컬에서 비교했습니다.

```java
// GracefulApp.java
public class GracefulApp {
    public static void main(String[] args) throws Exception {
        Runtime.getRuntime().addShutdownHook(new Thread(() -> {
            System.out.println("[SHUTDOWN] SIGTERM received! Draining in-flight requests (1s)...");
            try { Thread.sleep(1000); } catch (InterruptedException ignored) {}
            System.out.println("[SHUTDOWN] Graceful shutdown complete.");
        }));
        System.out.println("[START] App running. PID=" + ProcessHandle.current().pid());
        Thread.sleep(60000);
    }
}
```

먼저 `exec`를 빠뜨린 `entrypoint.sh`로 실행한 뒤 `docker stop -t 10`을 호출했습니다.

```sh
#!/bin/sh
# entrypoint.sh (안티패턴: exec 누락)
echo "[ENTRYPOINT] Starting without exec..."
java GracefulApp
echo "[ENTRYPOINT] Done."
```

```text
# 1) exec 없는 entrypoint.sh
PID   PPID  COMMAND
    1     0 entrypoint.sh
    7     1 java
[ENTRYPOINT] Starting without exec...
[START] App running. PID=7
# (ShutdownHook 로그 없음)
Elapsed=10.13s  ExitCode=137
```

`entrypoint.sh`가 PID 1로 남아 `SIGTERM`을 무시했고, 정확히 **10.13초**가 지난 뒤 `ExitCode=137`(`SIGKILL`)로 강제 종료되었습니다.

이제 Dockerfile을 Exec form(`CMD ["java", "GracefulApp"]`)으로 바꾸거나, `docker run --init` 옵션을 붙여 같은 테스트를 실행했습니다.

```text
# 2) Exec form: CMD ["java", "GracefulApp"]
PID   PPID  COMMAND
    1     0 java
[START] App running. PID=1
[SHUTDOWN] SIGTERM received! Draining in-flight requests (1s)...
[SHUTDOWN] Graceful shutdown complete.
StopElapsed=1.14s  ExitCode=143

# 3) docker run --init (tini)
PID   PPID  COMMAND
    1     0 docker-init
    7     1 java
[START] App running. PID=7
[SHUTDOWN] SIGTERM received! Draining in-flight requests (1s)...
[SHUTDOWN] Graceful shutdown complete.
StopElapsed=1.11s  ExitCode=143
```

두 방식 모두 `SIGTERM`을 받은 즉시 1초 드레인 훅을 실행하고 **1.1초 만에 `ExitCode=143`(128 + 15, SIGTERM 정상 종료)**으로 마감했습니다.

| 실행 방식 | PID 1 | `SIGTERM` 수신 | 실측 종료 시간 | 종료 코드 | 좀비 회수 |
| :--- | :--- | :---: | :---: | :---: | :---: |
| `entrypoint.sh` (`exec` 누락) | `entrypoint.sh` | 차단됨 | `10.13s` | `137` (`SIGKILL`) | 불가 |
| Exec form (`CMD ["java", ...]`) | `java` | 직접 수신 | `1.14s` | `143` (`SIGTERM`) | 앱 책임 |
| `docker run --init` / `tini` | `docker-init` (`tini`) | 자식에 전달 | `1.11s` | `143` (`SIGTERM`) | **자동 회수** |

## Exec form과 tini(--init) 적용 표준 패턴

실무에서는 컨테이너의 실행 형태에 따라 아래 두 가지 중 하나를 선택합니다.

1. **초기화 스크립트가 없다면 Exec form + `--init` 조합**: Dockerfile에는 JSON 배열 형식의 `ENTRYPOINT`를 두고, 실행 시 `--init`(Compose에서는 `init: true`)을 켭니다. Docker Engine에 내장된 `docker-init`(`tini`)이 PID 1을 맡아 시그널 전달과 좀비 프로세스 회수를 동시에 처리합니다.
2. **환경변수 치환 등 초기화 스크립트가 필요하다면 마지막 줄에 `exec` 사용**: `exec`는 현재 셸 프로세스를 새 프로세스로 교체하므로 자식 프로세스를 만들지 않습니다.

```sh
#!/bin/sh
# entrypoint.sh (권장 패턴)
set -e
exec java ${JAVA_OPTS} -jar /app/app.jar "$@"
```

```yaml
# compose.yaml
services:
  api:
    image: my-org/order-service:latest
    init: true
    stop_grace_period: 35s
```

Docker Compose의 `stop_grace_period`는 기본 10초이므로, Spring Boot의 드레인 타임아웃보다 최소 5~10초 이상 넉넉하게 잡아야 정상 종료 도중에 `SIGKILL`을 맞지 않습니다.

**언제 `--init`이나 별도 `tini` 바이너리를 쓰지 말아야 하는가**도 짚어 둘 필요가 있습니다. 첫째, 단일 정적 바이너리(Go, Rust)나 외부 서브프로세스를 전혀 포크하지 않는 순수 JVM 서비스가 `distroless`처럼 셸조차 없는 최소 이미지 위에서 Exec form으로 직접 실행된다면, 자체 시그널 핸들러만으로 충분하므로 이미지에 별도 `tini` 바이너리를 굳이 추가하지 않아도 됩니다. 둘째, Kubernetes 환경에서는 Docker의 `--init` 플래그가 그대로 전달되지 않으므로, 좀비 프로세스를 회수해야 하는 워크로드(PDF 변환·FFmpeg·헤드리스 브라우저 호출 등)라면 Pod 스펙의 `shareProcessNamespace: true`를 활용하거나 이미지 안에 `tini`를 직접 포함해 `ENTRYPOINT ["/sbin/tini", "--"]`로 감싸는 편이 이식성이 높습니다.

## Spring Boot Graceful Shutdown 연동과 운영 체크리스트

컨테이너 레벨에서 `SIGTERM` 전달이 보장되었다면, 이제 애플리케이션이 시그널을 받았을 때 신규 요청을 거절하고 진행 중인 요청만 안전하게 마무리하도록 설정합니다.

```yaml
# application.yml (Spring Boot 3.x / 4.x)
server:
  shutdown: graceful

spring:
  lifecycle:
    timeout-per-shutdown-phase: 30s
```

Spring Boot 3.4부터 `server.shutdown` 기본값이 `graceful`로 바뀌었지만, 명시적으로 `timeout-per-shutdown-phase`를 선언하고 인프라 타임아웃과 맞추는 것이 안전합니다. 또한 `SIGTERM` 전달과 동시에 리버스 프록시 라우팅 제거가 겹치면 찰나의 502 오류가 날 수 있습니다. Kubernetes에서는 `preStop` 훅으로 짧은 유예 시간을 두며, 상세 흐름은 [Kubernetes Probe와 리소스 제한, preStop 무중단 종료 설정](/posts/kubernetes-probes-resource-limits-prestop-shutdown/)에서 확인할 수 있습니다.

프로덕션 컨테이너에 무중단 종료를 적용하기 전 아래 네 가지를 점검합니다.

- [ ] Dockerfile의 `ENTRYPOINT`/`CMD`가 JSON 배열 Exec form이거나, `entrypoint.sh` 마지막 줄에 `exec`가 명시되어 `java` 프로세스가 시그널을 직접 받는가?
- [ ] 서브프로세스를 생성하는 워크로드라면 Compose `init: true` (`docker run --init`) 또는 이미지 내 `tini`를 통해 좀비 프로세스를 회수하도록 구성했는가?
- [ ] 타임아웃 계층이 `spring.lifecycle.timeout-per-shutdown-phase`(예: `30s`) < Compose `stop_grace_period`(예: `35s`) 순서로 정렬되어 드레인 도중 `SIGKILL`을 맞지 않는가?
- [ ] 모니터링·배치 스크립트에서 정상 `SIGTERM` 종료 코드(`143`)와 강제 `SIGKILL` 종료 코드(`137`)를 구분해 알람 오탐이나 장애 누락을 막고 있는가?

{% linkpreview "https://docs.docker.com/reference/cli/docker/container/stop/" %}
{% linkpreview "https://docs.docker.com/reference/compose-file/services/#init" %}
{% linkpreview "https://docs.spring.io/spring-boot/reference/web/graceful-shutdown.html" %}
