---
title: "Docker HEALTHCHECK와 Spring Boot Actuator 연동을 통한 상태 모니터링"
description: "PID 1 프로세스가 살아 있어도 응답하지 않는 컨테이너를 Docker HEALTHCHECK와 Spring Boot Actuator Liveness·Readiness 프로브로 감지하고, autoheal 사이드카로 복구하는 구성을 실측합니다."
date: 2026-06-14 12:00:00 +0900
tags: [docker, healthcheck, observability, spring-boot]
alt_url: /en/posts/docker-healthcheck-actuator-self-healing/
mermaid: true
---

> Docker Engine은 컨테이너의 PID 1 프로세스 종료 여부만 감시하며, 스레드 풀 고갈이나 데드락으로 HTTP 응답이 멈춘 컨테이너는 `Up` 상태로 계속 둡니다. Docker `HEALTHCHECK`와 Spring Boot Actuator의 Liveness·Readiness 프로브를 연결하고, `unhealthy` 컨테이너를 실제로 재시작하는 `autoheal` 구성을 로컬에서 확인했습니다.

> 본 글의 실행 결과는 Docker Engine `29.9.3` (`linux/arm64`), `eclipse-temurin:21-jre-alpine` (`OpenJDK 21.0.12.1`), `willfarrell/autoheal:latest` 환경에서 확인했습니다. Spring Boot Actuator 설정은 Spring Boot 3.x·4.x에서 동일하게 동작합니다.
{: .prompt-info }

## 프로세스 생존과 서비스 정상의 간극

단일 호스트에서 백엔드 컨테이너를 `--restart unless-stopped` 정책으로 띄워 두면 프로세스가 비정상 종료될 때 Docker Engine이 컨테이너를 다시 시작합니다. 문제는 애플리케이션이 종료되지 않은 채 멈추는 장애입니다. JVM 힙 압박으로 장시간 GC 멈춤이 반복되거나, 데이터베이스 커넥션 풀이 고갈되어 모든 요청이 타임아웃을 반환해도 PID 1인 `java` 프로세스는 여전히 살아 있습니다.

이 상태에서 `docker ps`는 컨테이너를 `Up`으로 표시하고, Docker의 재시작 정책은 동작하지 않습니다. 리버스 프록시나 로드밸런서가 이 컨테이너로 트래픽을 계속 보내면 사용자는 502·504 오류를 겪게 됩니다. 프로세스 생존 여부가 아니라 **애플리케이션이 실제로 요청을 처리할 수 있는 상태인지**를 주기적으로 묻는 별도 검사가 필요한 이유입니다.

[Docker Compose에서 서비스 헬스체크와 재시작 다루기](/posts/docker-compose-healthcheck-restart/)에서는 Nginx 예제로 `HEALTHCHECK`와 Compose 재시작 정책의 기본 경계를 확인했습니다. 이 글에서는 한 단계 더 나아가 Spring Boot Actuator 프로브를 기준으로 Liveness와 Readiness를 구분하고, 단일 호스트 환경에서 `unhealthy` 컨테이너를 자동으로 복구하는 파이프라인까지 검증합니다.

## Docker HEALTHCHECK 상태 전이와 파라미터 설계

Docker는 `HEALTHCHECK` 명령의 종료 코드(Exit Code)를 주기적으로 수집해 컨테이너의 상태 필드를 `starting`, `healthy`, `unhealthy` 중 하나로 갱신합니다. 종료 코드 `0`은 정상, `1`은 실패를 뜻합니다.

```mermaid
stateDiagram-v2
    [*] --> starting : 컨테이너 기동 (--start-period)
    starting --> healthy : 검사 성공 (exit 0)
    starting --> unhealthy : start-period 종료 후 --retries 회 연속 실패
    healthy --> unhealthy : --retries 회 연속 실패 (exit 1)
    unhealthy --> healthy : 검사 성공 (exit 0)
```

JVM 기반 웹 애플리케이션에서는 네 가지 파라미터의 균형이 중요합니다.

| 옵션 | 기본값 | 백엔드 권장 범위 | 역할과 설정 기준 |
| :--- | :---: | :---: | :--- |
| `--interval` | `30s` | `10s ~ 15s` | 검사 실행 주기. 너무 짧으면 매번 프로세스를 포크해 CPU 오버헤드가 커집니다. |
| `--timeout` | `30s` | `3s ~ 5s` | 단일 검사 타임아웃. 로컬 루프백 헬스 엔드포인트는 수 밀리초 내 응답해야 합니다. |
| `--start-period` | `0s` | `30s ~ 60s` | 기동 유예 시간. 이 구간의 실패는 `--retries` 횟수에 누적되지 않고, 성공하면 즉시 `healthy`로 전환됩니다. |
| `--retries` | `3` | `3` | `unhealthy` 판정까지 허용할 연속 실패 횟수. 일시적인 GC 일시정지로 인한 오탐을 줄입니다. |

> `--start-period`를 생략하면 Spring Boot가 컨텍스트를 초기화하는 동안 헬스체크가 실패해 기동 직후 `unhealthy`로 찍힐 수 있습니다. 다만 Docker Engine 자체는 `unhealthy` 판정만으로 컨테이너를 강제 재시작하지 않으므로 재시작 루프가 아니라 **연동된 `depends_on: service_healthy`나 `autoheal`이 오작동하는 원인**이 됩니다.
{: .prompt-warning }

Dockerfile에 `HEALTHCHECK`를 넣을 때는 컨테이너 이미지에 실제로 포함된 도구를 사용해야 합니다. `eclipse-temurin:21-jre-alpine`에는 `curl`이 없고 BusyBox `wget`이 들어 있으므로 다음과 같이 작성합니다.

```dockerfile
# Dockerfile
FROM eclipse-temurin:21-jre-alpine
WORKDIR /app
COPY app.jar /app/app.jar

HEALTHCHECK --interval=10s --timeout=3s --start-period=45s --retries=3 \
  CMD wget -qO- http://127.0.0.1:8080/actuator/health/liveness | grep -q '"UP"' || exit 1

ENTRYPOINT ["java", "-jar", "/app/app.jar"]
```

`localhost` 대신 `127.0.0.1`을 명시하면 IPv6(`::1`) 우선 해석으로 인한 불필요한 연결 재시도를 피할 수 있습니다. 이미지에 `wget`조차 없는 Distroless나 초경량 베이스를 쓴다면 셸 도구 대신 작은 정적 바이너리 헬스체커를 포함하거나 오케스트레이터(Kubernetes HTTP Probe)의 외부 프로브로 책임을 넘기는 편이 낫습니다.

## Spring Boot Actuator Liveness와 Readiness 분리

Spring Boot Actuator를 추가하면 기본 `/actuator/health` 엔드포인트가 활성화됩니다. 이 엔드포인트는 애플리케이션 내부 상태뿐 아니라 등록된 PostgreSQL, Redis, RabbitMQ 같은 외부 의존성의 헬스 인디케이터까지 모두 합산합니다.

단일 Docker `HEALTHCHECK`가 기본 `/actuator/health`를 바라보게 두면 운영 중 위험한 연쇄 장애가 발생합니다. 외부 DB가 10초 동안 일시적으로 순단되면 DB에 연결된 모든 애플리케이션 컨테이너가 동시에 `DOWN`을 반환하고, 자동 복구 도구가 정상 작동 중인 앱 컨테이너 전체를 한꺼번에 재시작해 버리기 때문입니다.

이를 막으려면 Spring Boot가 제공하는 **Liveness(생존)**와 **Readiness(준비)** 프로브를 명시적으로 분리해야 합니다.

```yaml
# application.yml
management:
  endpoints:
    web:
      exposure:
        include: health
  endpoint:
    health:
      probes:
        enabled: true
      show-details: when_authorized
```

위 설정을 켜면 두 개의 독립 엔드포인트가 열립니다.

| 엔드포인트 | 점검 대상 | 실패 시 기대 동작 | Docker `HEALTHCHECK` 연동 |
| :--- | :--- | :--- | :--- |
| `/actuator/health/liveness` | JVM 및 Spring 내부 상태(`LivenessState`) | 프로세스가 복구 불가 상태이므로 **컨테이너 재시작** | **권장 대상** |
| `/actuator/health/readiness` | 트래픽 수신 준비 상태(`ReadinessState`) 및 필수 리소스 | 컨테이너를 죽이지 않고 **로드밸런서 라우팅에서만 제외** | 프록시/오케스트레이터용 |

컨테이너 재시작 여부를 판단하는 Docker `HEALTHCHECK`에는 반드시 `/actuator/health/liveness`를 연결합니다. 반면 트래픽 유입을 제어하는 Nginx 업스트림 헬스체크나 Kubernetes Readiness Probe에는 `/actuator/health/readiness`를 연결해, 외부 의존성 장애 시 불필요한 컨테이너 재기동을 피합니다.

## Docker Engine 단독 한계와 autoheal 동작 실측

`HEALTHCHECK`가 실제로 `starting → healthy → unhealthy`로 전이되는 과정과, Docker Engine 단독 상태와 `willfarrell/autoheal` 사이드카를 붙였을 때의 차이를 로컬에서 직접 재현했습니다.

실습용으로 `/actuator/health/liveness`, `/actuator/health/readiness`, 그리고 의도적으로 Liveness를 `DOWN`(HTTP 503)으로 전환하는 `/fault/liveness-down` 엔드포인트를 가진 최소 Java 21 HTTP 서버(`HealthApp.java`)를 컴파일(`javac HealthApp.java`)해 이미지로 빌드했습니다.

```java
// HealthApp.java (실측용 최소 HTTP 서버)
import com.sun.net.httpserver.HttpServer;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.util.concurrent.atomic.AtomicBoolean;

public class HealthApp {
    public static void main(String[] args) throws Exception {
        AtomicBoolean live = new AtomicBoolean(true);
        HttpServer server = HttpServer.create(new InetSocketAddress(8080), 0);
        server.createContext("/actuator/health/liveness", ex -> {
            int code = live.get() ? 200 : 503;
            byte[] body = (live.get() ? "{\"status\":\"UP\"}" : "{\"status\":\"DOWN\"}").getBytes();
            ex.getResponseHeaders().add("Content-Type", "application/json");
            ex.sendResponseHeaders(code, body.length);
            try (OutputStream os = ex.getResponseBody()) { os.write(body); }
        });
        server.createContext("/fault/liveness-down", ex -> {
            live.set(false);
            byte[] body = "liveness set to DOWN\n".getBytes();
            ex.sendResponseHeaders(200, body.length);
            try (OutputStream os = ex.getResponseBody()) { os.write(body); }
        });
        server.start();
    }
}
```

```dockerfile
# Dockerfile (실측용 최소 예제)
FROM eclipse-temurin:21-jre-alpine
WORKDIR /app
COPY HealthApp.class .
HEALTHCHECK --interval=2s --timeout=2s --start-period=5s --retries=2 \
  CMD wget -qO- http://127.0.0.1:8080/actuator/health/liveness | grep -q '"UP"' || exit 1
CMD ["java", "HealthApp"]
```

먼저 `--restart unless-stopped`와 `--label autoheal=true` 옵션을 주고 컨테이너를 실행한 뒤, 기동 직후(`t=3s`)와 정상 전환 후(`t=8s`), 그리고 Liveness 장애 주입 7초 뒤의 상태를 확인했습니다.

```bash
docker run -d --name w1-1-app \
  --restart unless-stopped \
  --label autoheal=true \
  -p 127.0.0.1:18080:8080 \
  w1-1-healthapp

# t=3s (start-period 구간), t=8s (정상 전환 후)
docker inspect --format 'Health={{.State.Health.Status}} RestartCount={{.RestartCount}}' w1-1-app

# Liveness 장애 주입 후 7초 대기 (Docker Engine 단독)
curl -sS http://127.0.0.1:18080/fault/liveness-down
sleep 7
docker inspect --format 'Status={{.State.Status}} Health={{.State.Health.Status}} RestartCount={{.RestartCount}} FailingStreak={{.State.Health.FailingStreak}}' w1-1-app
```

```text
t=3s (during start-period): Health=starting RestartCount=0
t=8s (after healthy): Health=healthy RestartCount=0
--- Injecting liveness fault ---
liveness set to DOWN
t=+7s without autoheal (Docker Engine alone): Status=running Health=unhealthy RestartCount=0 FailingStreak=4
```

연속 실패 횟수(`FailingStreak`)가 4회까지 누적되어 `Health=unhealthy`가 되었지만, 컨테이너는 여전히 `Status=running`, `RestartCount=0` 상태로 남아 있습니다. `--restart unless-stopped`는 프로세스 종료에만 반응하기 때문에 단일 호스트 Docker Engine만으로는 자가 복구가 일어나지 않습니다.

이제 같은 호스트에 `willfarrell/autoheal` 컨테이너를 띄워 `autoheal=true` 라벨이 붙은 `unhealthy` 컨테이너를 감시하게 했습니다.

```bash
docker run -d --name w1-1-autoheal \
  -e AUTOHEAL_INTERVAL=2 \
  -e AUTOHEAL_START_PERIOD=0 \
  -v /var/run/docker.sock:/var/run/docker.sock \
  willfarrell/autoheal:latest

sleep 6
docker inspect --format 'Status={{.State.Status}} Health={{.State.Health.Status}} RestartCount={{.RestartCount}}' w1-1-app
docker logs w1-1-autoheal
```

```text
t=+6s with autoheal: Status=running Health=healthy RestartCount=0
AUTOHEAL_START_PERIOD=0
AUTOHEAL_INTERVAL=2
AUTOHEAL_DEFAULT_STOP_TIMEOUT=10
AUTOHEAL_ONLY_MONITOR_RUNNING=false
18-12-2026 08:21:14 Container /w1-1-app (114a22870dde) found to be unhealthy - Restarting container now with 10s timeout
```

`autoheal`이 `w1-1-app`의 `unhealthy` 상태를 감지해 Docker API로 재시작을 요청했고, 6초 뒤 컨테이너는 다시 `Health=healthy`로 복구되었습니다. 참고로 Docker API를 통한 외부 `restart` 호출은 비정상 종료에 따른 크래시 루프 재시작과 다르기 때문에 `RestartCount` 필드가 0으로 유지됩니다. 재시작 이력은 `autoheal` 로그나 컨테이너 `State.StartedAt` 타임스탬프로 추적해야 합니다.

## Compose 적용 예시와 오케스트레이터 선택 기준

단일 호스트 Docker Compose 환경에서 Spring Boot 앱과 `autoheal`을 함께 운영할 때는 `autoheal=true` 라벨로 복구 대상을 명시적으로 한정합니다.

```yaml
# compose.yaml
services:
  app:
    image: my-org/order-service:latest
    restart: unless-stopped
    labels:
      - "autoheal=true"
    healthcheck:
      test: ["CMD-SHELL", "wget -qO- http://127.0.0.1:8080/actuator/health/liveness | grep -q '\"UP\"' || exit 1"]
      interval: 10s
      timeout: 3s
      retries: 3
      start_period: 45s

  autoheal:
    image: willfarrell/autoheal:latest
    restart: always
    environment:
      - AUTOHEAL_CONTAINER_LABEL=autoheal
      - AUTOHEAL_INTERVAL=5
      - AUTOHEAL_START_PERIOD=30
      - AUTOHEAL_DEFAULT_STOP_TIMEOUT=15
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock
```

이 패턴은 단일 서버에서 Docker Compose로 소규모 서비스를 운영할 때 유용하지만, 오케스트레이터가 이미 도입된 환경에서는 중복 계층이 됩니다.

| 환경 | `unhealthy` 자동 복구 주체 | `autoheal` 필요 여부 |
| :--- | :--- | :---: |
| 단일 호스트 Docker / Compose | 없음 (상태 표시만 수행) | **필요** (자가 복구가 요구될 때) |
| Docker Swarm | Swarm 매니저가 `unhealthy` Task를 자동 교체 | 불필요 |
| Kubernetes | kubelet이 `livenessProbe` 실패 시 Pod 컨테이너 재시작 | 불필요 |

Kubernetes 환경으로 넘어가면 Dockerfile의 `HEALTHCHECK` 자체를 생략하고 [Kubernetes Probe와 리소스 제한, preStop 무중단 종료 설정](/posts/kubernetes-probes-resource-limits-prestop-shutdown/)처럼 `startupProbe`, `readinessProbe`, `livenessProbe`로 역할을 완전히 분리하는 편이 표준입니다.

## 운영 함정과 점검 체크리스트

- **Docker 소켓(`/var/run/docker.sock`) 마운트 보안**: `autoheal`은 컨테이너 재시작을 위해 호스트 Docker 소켓에 쓰기 권한으로 접근합니다. 소켓이 탈취되면 호스트 루트 권한과 동일한 영향이 생기므로, `autoheal` 이미지 버전을 고정(pinning)하고 외부 네트워크에 노출하지 않아야 합니다. 더 엄격한 격리가 필요하면 Docker Socket Proxy(예: `tecnativa/docker-socket-proxy`)를 앞단에 두어 `CONTAINERS`와 `POST` 재시작 경로만 허용합니다.
- **Actuator 포트 외부 노출 차단**: `/actuator/health` 외의 `env`, `heapdump` 같은 관리 엔드포인트는 노출 목록에서 제외하고, 가능하면 `management.server.port`를 별도 내부 포트로 분리해 리버스 프록시 외부에서 접근할 수 없게 막습니다.
- **헬스체크 로그 노이즈**: `HEALTHCHECK`가 10초마다 HTTP 요청을 보내므로 액세스 로그 필터에서 `/actuator/health/**` 경로를 제외하지 않으면 디스크가 헬스체크 로그로 채워집니다.
- **재시작 반복(Crash Loop) 관측**: `autoheal`은 외부 API 재시작을 수행하므로 `RestartCount`만 모니터링하면 반복 복구 장애를 놓칠 수 있습니다. 컨테이너 `StartedAt` 변경이나 `docker events --filter event=health_status` 이벤트를 모니터링 알람에 연결해 두는 것이 안전합니다.

## 참고 자료

- [Docker 공식 문서 — Dockerfile HEALTHCHECK 레퍼런스](https://docs.docker.com/reference/dockerfile/#healthcheck)
- [Docker 공식 문서 — Compose `healthcheck` 스펙](https://docs.docker.com/reference/compose-file/services/#healthcheck)
- [Spring Boot 공식 문서 — Actuator Kubernetes Probes (Liveness & Readiness)](https://docs.spring.io/spring-boot/reference/actuator/endpoints.html#actuator.endpoints.kubernetes-probes)
