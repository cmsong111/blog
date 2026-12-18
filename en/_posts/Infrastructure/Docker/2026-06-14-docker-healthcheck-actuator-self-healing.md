---
title: "Monitoring Spring Boot containers with Docker HEALTHCHECK"
description: "Detect hung Spring Boot containers with Actuator liveness probes and Docker HEALTHCHECK, and verify automatic recovery using an autoheal sidecar."
date: 2026-06-14 12:00:00 +0900
tags: [docker, healthcheck, observability, spring-boot]
alt_url: /posts/docker-healthcheck-actuator-self-healing/
mermaid: true
---

> Docker Engine only tracks whether PID 1 is alive, so a JVM container stuck in GC thrashing or thread-pool exhaustion stays marked `Up`. Pairing Docker `HEALTHCHECK` with Spring Boot Actuator's liveness probe and an `autoheal` sidecar detects hung instances and restarts them automatically.

> All commands and outputs in this post were verified on Docker Engine `29.9.3` (`linux/arm64`), `eclipse-temurin:21-jre-alpine` (`OpenJDK 21.0.12.1`), and `willfarrell/autoheal:latest`. The Actuator probe configuration applies identically across Spring Boot 3.x and 4.x.
{: .prompt-info }

## Why process survival is not service health

Running a backend container with `--restart unless-stopped` recovers from process crashes, because Docker Engine detects the non-zero exit code of PID 1 and starts the container again. It does nothing when the process stays alive while failing to serve requests. A deadlocked worker pool, an exhausted database connection pool, or severe GC pauses can leave the `java` process running while every incoming HTTP request times out.

In that state, `docker ps` reports the container as `Up`, and Docker's restart policy never fires. Any reverse proxy routing traffic to that container continues returning 502 or 504 errors until someone intervenes manually. Reliable single-host operation requires checking whether the application can actually answer requests, not merely whether its PID exists.

In [Handling service healthchecks and restarts in Docker Compose](/en/posts/docker-compose-healthcheck-restart/), I tested the basic boundary between Compose healthchecks and restart policies using Nginx. This post extends that model to Spring Boot Actuator probes, separates liveness from readiness, and verifies an end-to-end recovery loop on a single Docker host.

## Designing Docker HEALTHCHECK state transitions and parameters

Docker runs the `HEALTHCHECK` command on a schedule and maps its exit code (`0` for healthy, `1` for failure) onto three container health states: `starting`, `healthy`, and `unhealthy`.

```mermaid
stateDiagram-v2
    [*] --> starting : Container starts (--start-period)
    starting --> healthy : Check passes (exit 0)
    starting --> unhealthy : --retries consecutive failures after start-period
    healthy --> unhealthy : --retries consecutive failures (exit 1)
    unhealthy --> healthy : Check passes (exit 0)
```

For JVM services, four flags control how fast you detect failures without triggering false alarms during startup or brief GC pauses.

| Flag | Default | Recommended for JVM | Role and tuning guidance |
| :--- | :---: | :---: | :--- |
| `--interval` | `30s` | `10s ~ 15s` | Delay between checks. Very short intervals fork extra processes continuously and burn CPU. |
| `--timeout` | `30s` | `3s ~ 5s` | Per-check deadline. A local loopback health endpoint should answer in a few milliseconds. |
| `--start-period` | `0s` | `30s ~ 60s` | Startup grace window. Failures here do not increment the retry counter, while the first success immediately flips the status to `healthy`. |
| `--retries` | `3` | `3` | Consecutive failures needed to enter `unhealthy`. Prevents flapping on transient pauses. |

> Omitting `--start-period` on a slow-booting Spring Boot app causes early checks to fail and mark the container `unhealthy` before initialization finishes. Docker Engine itself does not restart an `unhealthy` container, so the real risk is breaking downstream `depends_on: service_healthy` chains or triggering premature restarts if an `autoheal` daemon is watching the container.
{: .prompt-warning }

Your `HEALTHCHECK` command must also rely only on binaries present inside the runtime image. `eclipse-temurin:21-jre-alpine` ships with BusyBox `wget` rather than `curl`:

```dockerfile
# Dockerfile
FROM eclipse-temurin:21-jre-alpine
WORKDIR /app
COPY app.jar /app/app.jar

HEALTHCHECK --interval=10s --timeout=3s --start-period=45s --retries=3 \
  CMD wget -qO- http://127.0.0.1:8080/actuator/health/liveness | grep -q '"UP"' || exit 1

ENTRYPOINT ["java", "-jar", "/app/app.jar"]
```

Targeting `127.0.0.1` instead of `localhost` avoids unnecessary IPv6 (`::1`) fallback delays inside Alpine containers. If you run a distroless image without `wget` or a shell, either bundle a tiny static healthcheck binary or delegate probing to an external orchestrator such as Kubernetes HTTP probes.

## Separating Spring Boot Actuator liveness and readiness probes

Adding Spring Boot Actuator exposes `/actuator/health`, which aggregates both the JVM's internal health and every configured external dependency indicator (PostgreSQL, Redis, message brokers). Pointing a container restart check at `/actuator/health` creates a dangerous cascading failure: a 10-second database blip causes every healthy application container to report `DOWN`, prompting an automated healer to restart the entire fleet at once.

Spring Boot avoids this by splitting health into dedicated **liveness** and **readiness** groups when probes are enabled:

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

With `management.endpoint.health.probes.enabled=true`, Actuator exposes two focused endpoints:

| Endpoint | What it checks | Expected action on failure | Use with Docker `HEALTHCHECK` |
| :--- | :--- | :--- | :--- |
| `/actuator/health/liveness` | Internal application state (`LivenessState`) | Process is broken; **restart the container** | **Yes (recommended)** |
| `/actuator/health/readiness` | Ability to accept traffic (`ReadinessState`) and required dependencies | Keep process alive; **stop routing traffic** | No (use for proxies/orchestrators) |

Wire Docker `HEALTHCHECK` strictly to `/actuator/health/liveness`. Reserve `/actuator/health/readiness` for reverse-proxy upstream checks or Kubernetes readiness probes so temporary downstream outages drain traffic without killing healthy JVMs.

## Verifying Docker Engine limits and autoheal recovery locally

To observe both the Engine's default behavior and `autoheal` recovery firsthand, I compiled a minimal Java 21 HTTP service (`javac HealthApp.java`) exposing `/actuator/health/liveness` and a `/fault/liveness-down` trigger that switches liveness to HTTP `503 DOWN`.

```java
// HealthApp.java (minimal HTTP probe server)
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
# Dockerfile (minimal reproduction)
FROM eclipse-temurin:21-jre-alpine
WORKDIR /app
COPY HealthApp.class .
HEALTHCHECK --interval=2s --timeout=2s --start-period=5s --retries=2 \
  CMD wget -qO- http://127.0.0.1:8080/actuator/health/liveness | grep -q '"UP"' || exit 1
CMD ["java", "HealthApp"]
```

I started the container with `--restart unless-stopped` and `--label autoheal=true`, checked its status during `--start-period` (`t=3s`) and after warm-up (`t=8s`), and then injected a liveness failure while running Docker Engine alone:

```bash
docker run -d --name w1-1-app \
  --restart unless-stopped \
  --label autoheal=true \
  -p 127.0.0.1:18080:8080 \
  w1-1-healthapp

docker inspect --format 'Health={{.State.Health.Status}} RestartCount={{.RestartCount}}' w1-1-app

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

Even after four consecutive failed checks (`FailingStreak=4`), the container remained `Status=running`, `Health=unhealthy`, and `RestartCount=0`. Standalone Docker Engine marks the failure and stops there.

Next, I started `willfarrell/autoheal` on the same host to watch containers labeled `autoheal=true`:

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

Within six seconds, `autoheal` detected the `unhealthy` state, called the Docker Engine API to restart `w1-1-app`, and the container came back `Health=healthy`. One subtle detail from the output: API-triggered restarts do not increment Docker's crash-loop `RestartCount`, which stayed at `0`. If you alert on restart storms, track `State.StartedAt` changes or `docker events --filter event=health_status` instead of relying on `RestartCount` alone.

## Compose setup and when not to use autoheal

On a single-host Docker Compose deployment, opt services in explicitly with a label rather than letting `autoheal` restart every container on the host:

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

Skip `autoheal` altogether once you run an orchestrator that already reconciles unhealthy workloads:

| Runtime | Built-in unhealthy recovery | Need `autoheal`? |
| :--- | :--- | :---: |
| Single-host Docker / Compose | None (status reporting only) | **Yes**, if automatic restart is required |
| Docker Swarm | Swarm manager replaces unhealthy tasks automatically | No |
| Kubernetes | kubelet restarts containers on `livenessProbe` failure | No |

When migrating to Kubernetes, drop Dockerfile `HEALTHCHECK` instructions and define `startupProbe`, `readinessProbe`, and `livenessProbe` in the Pod spec instead, as covered in [Configuring Kubernetes probes, resource limits, and preStop graceful shutdown](/en/posts/kubernetes-probes-resource-limits-prestop-shutdown/).

## Production pitfalls and checklist

- **Protect `/var/run/docker.sock`**: Mounting the Docker socket gives a container effective root control over the host. Pin `willfarrell/autoheal` to a specific digest or tag, never expose it on public networks, and consider placing a socket proxy (such as `tecnativa/docker-socket-proxy`) in front of it to restrict API access to container restarts.
- **Isolate Actuator endpoints**: Expose only `health` externally, keep sensitive endpoints (`env`, `heapdump`) disabled, or bind Actuator to a dedicated internal port via `management.server.port`.
- **Filter healthcheck access logs**: Polling every 10 seconds generates 8,640 requests per day per container. Exclude `/actuator/health/**` from verbose HTTP access logs so they do not bloat disk usage.
- **Monitor `health_status` events, not only `RestartCount`**: Because `autoheal` issues explicit Docker API restarts, `RestartCount` stays `0` even during repeated recovery cycles. Alert on `docker events --filter event=health_status` or container uptime drops.

## References

- [Docker Docs — Dockerfile HEALTHCHECK reference](https://docs.docker.com/reference/dockerfile/#healthcheck)
- [Docker Docs — Compose `healthcheck` specification](https://docs.docker.com/reference/compose-file/services/#healthcheck)
- [Spring Boot Reference — Actuator Kubernetes Probes (Liveness and Readiness)](https://docs.spring.io/spring-boot/reference/actuator/endpoints.html#actuator.endpoints.kubernetes-probes)
