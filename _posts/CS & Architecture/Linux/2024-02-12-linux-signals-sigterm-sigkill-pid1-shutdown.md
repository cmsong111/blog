---
title: "리눅스 시그널(SIGTERM·SIGKILL)과 PID 1 Graceful Shutdown"
description: "SIGTERM·SIGKILL·SIGHUP 등 리눅스 시그널 동작, 종료 코드 143과 137의 규칙, PID 1이 기본 시그널을 무시하는 커널 예외, 셸 래퍼 대신 exec 교체와 Graceful Shutdown 설계를 정리합니다."
date: 2024-02-12 12:00:00 +0900
tags: [linux, architecture, troubleshooting, backend]
alt_url: /en/posts/linux-signals-sigterm-sigkill-pid1-shutdown/
mermaid: true
---

> 배포나 서버 재시작 중 `SIGTERM`을 보냈는데 애플리케이션이 10초 동안 아무 반응 없이 버티다 `Exit Code 137`로 강제 종료되는 장애는 리눅스 시그널 전달 규칙과 PID 1 예외를 이해하면 원인이 선명해집니다. 주요 시그널의 동작, 종료 코드 `128 + N` 규칙, PID 1의 시그널 처리, 그리고 `exec` 교체와 Graceful Shutdown 설계를 정리합니다.

> 본 문서는 Linux Kernel 6.x (`man 7 signal`, `man 2 kill`, POSIX 시그널 모델) 환경을 기준으로 정리했습니다.
{: .prompt-info }

## 1. 리눅스 시그널과 대표 시그널별 기본 동작

시그널(Signal)은 커널이나 다른 프로세스가 특정 프로세스에 비동기적으로 보내는 짧은 소프트웨어 인터럽트 알림입니다. 별도의 IPC 채널을 열지 않아도 종료 요청, 설정 리로드, 자식 종료 통지 같은 제어 이벤트를 즉시 전달할 수 있습니다.

실무에서 가장 자주 마주치는 시그널은 아래 일곱 가지입니다.

| 시그널 | 번호 | 기본 동작 | 핸들러 등록/무시 | 주요 사용 사례 |
| :--- | :--- | :--- | :--- | :--- |
| **`SIGHUP`** | `1` | 종료 | 가능 | 터미널 연결 종료 알림, NGINX·데몬의 무중단 설정 리로드 |
| **`SIGINT`** | `2` | 종료 | 가능 | 터미널에서 `Ctrl+C` 입력 시 중단 요청 |
| **`SIGQUIT`** | `3` | 종료 + 코어 덤프 | 가능 | `Ctrl+\`, JVM에서는 스레드 덤프 출력 트리거 |
| **`SIGKILL`** | `9` | 즉시 강제 종료 | **불가능** | 커널이 직접 프로세스 제거 (정리 기회 없음) |
| **`SIGTERM`** | `15` | 정상 종료 요청 | 가능 | `kill <PID>`, `systemctl stop`, `docker stop` 기본 종료 요청 |
| **`SIGCHLD`** | `17` | 무시 | 가능 | 자식 프로세스 종료 시 부모에게 `wait()` 유도 |
| **`SIGSTOP`** | `19` | 실행 일시 정지 | **불가능** | 커널이 프로세스를 `T` 상태로 멈춤 (`SIGCONT`로 재개) |

핵심 구분은 **`SIGKILL(9)`과 `SIGSTOP(19)`만 커널이 직접 집행한다**는 점입니다. 나머지 시그널은 프로세스가 핸들러를 등록해 요청을 가로채거나(`SIGTERM`을 받아 DB 커넥션을 닫고 종료), 무시하거나, 기본 동작(Default Action)에 맡길 수 있습니다.

## 2. 종료 코드 `143`과 `137`의 규칙 (`128 + 시그널 번호`)

CI 파이프라인이나 컨테이너 로그에서 `Exit Code 143` 또는 `Exit Code 137`을 자주 보게 됩니다. 리눅스 셸과 런타임은 프로세스가 시그널에 의해 종료될 때 종료 코드를 **`128 + 시그널 번호`**로 보고합니다.

실제 Debian 12(Linux 6.12) 셸에서 `sleep` 프로세스에 `SIGTERM(15)`과 `SIGKILL(9)`을 각각 보내 종료 코드를 확인해 보면 다음과 같습니다.

```bash
bash -c 'sleep 10 & pid=$!; kill -15 $pid; wait $pid; echo SIGTERM_RC=$?'
bash -c 'sleep 10 & pid=$!; kill -9 $pid; wait $pid; echo SIGKILL_RC=$?'
```

```text
SIGTERM_RC=143
SIGKILL_RC=137
```

- **`143` (`128 + 15`)**: `SIGTERM`으로 종료되었습니다. 정상 종료 요청을 받아 프로세스가 내려간 경우(또는 핸들러 없이 기본 종료된 경우)에 나타납니다.
- **`137` (`128 + 9`)**: `SIGKILL`로 강제 종료되었습니다. 운영 환경에서 `137`이 찍혔다면 두 가지 중 하나입니다. 첫째, `SIGTERM` 후 유예 시간(Docker 기본 10초, Kubernetes 기본 30초) 안에 종료하지 못해 강제 사살된 경우입니다. 둘째, 메모리 한도를 초과해 커널 **OOM Killer**가 `SIGKILL`을 보낸 경우입니다.

## 3. 왜 PID 1은 `SIGTERM`을 무시할까

일반 프로세스에 `SIGTERM`을 보내면 별도 핸들러를 등록하지 않아도 기본 동작에 따라 즉시 종료됩니다. 하지만 **PID 1 프로세스에는 리눅스 커널의 특수 예외 규칙**이 적용됩니다.

`man 2 kill`과 `man 7 pid_namespaces` 명세에 따르면, 커널은 PID 1을 시스템 전체의 핵심 초기화 프로세스로 취급해 실수로 죽는 사고를 막습니다. 따라서 PID 1은 **명시적으로 시그널 핸들러를 등록하지 않은 시그널(기본 동작 상태인 시그널)**을 커널 수준에서 무시합니다. 심지어 같은 PID 네임스페이스 내부에서는 `SIGKILL`조차 PID 1 자신을 죽이지 못합니다(부모 네임스페이스, 즉 호스트에서 보내는 `SIGKILL`은 컨테이너 PID 1을 종료할 수 있습니다).

이 때문에 컨테이너에서 단순한 셸 스크립트나 시그널 핸들러가 없는 바이너리가 PID 1로 뜨면 `docker stop`이 보낸 `SIGTERM`을 10초 내내 무시하다 결국 `SIGKILL(137)`을 맞고 강제 종료됩니다. 컨테이너 환경에서의 `tini`와 `stop_grace_period` 실전 설정은 [Docker 컨테이너 PID 1 프로세스와 Graceful Shutdown 설정](/posts/docker-pid1-graceful-shutdown-tini/)에서 자세히 다뤘습니다.

## 4. 셸 래퍼(`sh -c`) vs `exec` 교체와 Graceful Shutdown 흐름

애플리케이션 자체에 `SIGTERM` 핸들러(예: Spring Boot의 `server.shutdown=graceful`)를 구현해 두었는데도 시그널이 전달되지 않는 대표 원인이 **셸 래퍼(`sh -c`) 실행 방식**입니다.

```mermaid
flowchart TD
    A["종료 요청 (SIGTERM → PID 1)"] -->|"sh -c 래퍼 사용 시"| B["PID 1: /bin/sh (시그널 미전달)"]
    B -->|"자식 앱(PID 7)은 SIGTERM 미수신"| C["타임아웃 후 SIGKILL (Exit 137)"]
    A -->|"exec 교체 사용 시"| D["PID 1: 애플리케이션 (SIGTERM 수신)"]
    D -->|"인플라이트 요청 완료 · 커넥션 정리"| E["정상 종료 (Exit 0 / 143)"]
```

- **셸 폼(`sh -c "java -jar app.jar"`)**: `/bin/sh`가 PID 1이 되고 `java`는 자식 프로세스로 실행됩니다. `/bin/sh`는 자신이 받은 `SIGTERM`을 자식에게 자동 전달하지 않으므로 JVM의 Shutdown Hook이 전혀 실행되지 않습니다.
- **`exec` 교체(`exec java -jar app.jar`)**: 셸 프로세스가 자신을 새 프로세스로 덮어쓰기(`execve`) 때문에 `java`가 직접 PID 1 자리를 차지하고 `SIGTERM`을 곧바로 수신합니다.

스크립트 기반 진입점(`entrypoint.sh`)에서 환경 변수를 초기화한 뒤 앱을 띄워야 한다면, 마지막 줄에 반드시 `exec`를 붙여야 합니다.

```bash
#!/usr/bin/env bash
set -euo pipefail

# 사전 초기화 작업 수행
export JAVA_OPTS="${JAVA_OPTS:--Xms512m -Xmx512m}"

# 셸 프로세스를 JVM으로 교체해 시그널을 직접 수신하도록 구성
exec java $JAVA_OPTS -jar /app/app.jar
```

## 5. `SIGKILL`을 쓰지 말아야 할 상황과 Graceful Shutdown 단계

운영 중 프로세스가 느리게 종료된다고 습관적으로 `kill -9`를 쓰면 진행 중이던 HTTP 응답이 `Connection reset`으로 끊기고, DB 트랜잭션 락이 타임아웃까지 남으며, 메시지 큐 컨슈머 오프셋 커밋이 누락되어 중복 처리가 발생합니다. `SIGKILL`은 프로세스가 데드락이나 무한 루프에 빠져 `SIGTERM`에 응답하지 않을 때만 최후의 수단으로 써야 합니다.

정상적인 Graceful Shutdown은 애플리케이션과 오케스트레이터가 다음 4단계를 맞추어 설계합니다.

1. **신규 트래픽 차단**: 로드밸런서·헬스 체크(`/actuator/health`)를 먼저 내려 새 요청 유입을 막습니다.
2. **`SIGTERM` 수신**: 앱이 진행 중인 요청(In-flight Request)은 계속 처리하되 새 연결 수락을 중단합니다.
3. **자원 정리**: 스레드 풀 종료 대기, DB 커넥션 풀·Kafka 컨슈머·파일 버퍼 플러시를 마칩니다.
4. **유예 시간 정렬**: `앱 종료 대기 시간 < 오케스트레이터 SIGKILL 타임아웃` 순서로 맞추어야 중간 강제 종료(`137`)를 피할 수 있습니다.

## 6. 운영 함정과 점검 체크리스트

> **종료 유예 시간(Timeout)을 거꾸로 잡지 마세요.** 예를 들어 Spring Boot의 `spring.lifecycle.timeout-per-shutdown-phase`를 `30s`로 두었는데 `docker stop` 기본값(`10s`)이나 `systemd`의 `TimeoutStopSec`을 `10s`로 두면, 앱이 요청을 정리하던 도중 10초 시점에 `SIGKILL`을 맞아 데이터가 깨집니다. 항상 외부 관리자 타임아웃을 앱 내부 종료 타임아웃보다 최소 5~10초 넉넉하게 잡아야 합니다.
{: .prompt-warning }

- [ ] **진입점 `exec` 확인**: 시작 스크립트나 Dockerfile `ENTRYPOINT`가 불필요한 `sh -c` 래퍼를 거치지 않고 `exec` 또는 JSON exec form을 사용하는가?
- [ ] **종료 코드 구분 모니터링**: 컨테이너나 서비스 종료 시 `143`(정상 `SIGTERM`)과 `137`(`SIGKILL` 또는 OOM)을 구분해 알람을 받고 있는가?
- [ ] **유예 시간 계층 정렬**: `애플리케이션 Shutdown Timeout < systemd/Docker/K8s Stop Grace Period` 관계가 유지되는가?
- [ ] **시그널 핸들러 검증**: 테스트 환경에서 실행 중인 앱에 `kill -15 <PID>`를 직접 보내 로그에 정상 종료 시퀀스가 찍히는지 확인했는가?

### 참고 자료

{% linkpreview "https://man7.org/linux/man-pages/man7/signal.7.html" %}

{% linkpreview "https://man7.org/linux/man-pages/man2/kill.2.html" %}

{% linkpreview "https://man7.org/linux/man-pages/man7/pid_namespaces.7.html" %}
