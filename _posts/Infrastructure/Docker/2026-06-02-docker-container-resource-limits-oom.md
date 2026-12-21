---
title: "Docker 컨테이너 리소스 제한 설정과 JVM OOMKilled(137) 대응"
description: "Linux cgroup v2 기반 Docker 메모리·CPU 제한 원리를 정리하고, JVM MaxRAMPercentage 동작과 커널 OOMKilled(Exit Code 137) vs OutOfMemoryError(Exit Code 1) 차이를 로컬에서 실측합니다."
date: 2026-06-02 12:00:00 +0900
tags: [docker, performance, troubleshooting]
alt_url: /en/posts/docker-container-resource-limits-oom/
mermaid: true
---

> Docker 컨테이너에 메모리 상한을 두지 않으면 한 컨테이너의 메모리 누수가 호스트 전체를 잠식해 커널 OOM Killer가 다른 서비스나 SSH 데몬까지 종료시킬 수 있습니다. 반대로 상한을 뒀더라도 JVM 비힙(Off-heap) 메모리를 계산하지 않으면 `OOMKilled(Exit Code 137)`로 즉시 종료됩니다. cgroup v2 상한과 Java 21 `MaxRAMPercentage`, 그리고 `ExitCode=137`과 `ExitCode=1`의 차이를 로컬에서 직접 확인했습니다.

> 본 글의 실행 결과는 Docker Engine `29.9.3` (`linux/arm64`), `eclipse-temurin:21-jre-alpine` (`OpenJDK 21.0.12.1`) 환경에서 확인했습니다.
{: .prompt-info }

## 메모리 제한 없는 컨테이너가 호스트를 마비시키는 경로

Docker 컨테이너는 별도 하이퍼바이저 없이 호스트 Linux 커널을 공유합니다. `--memory`나 `--cpus` 옵션을 지정하지 않고 띄운 컨테이너는 호스트에 장착된 CPU 코어와 RAM 전체에 접근할 수 있습니다.

같은 호스트에 여러 백엔드 서비스와 DB, 프록시가 함께 떠 있을 때 특정 애플리케이션에서 메모리 누수나 대용량 응답 버퍼링이 발생하면 **이웃 간섭(Noisy Neighbor)**이 시작됩니다. 호스트의 가용 메모리가 바닥나면 리눅스 커널은 메모리를 회수하기 위해 OOM Killer를 발동하며, 점수가 높은 임의의 프로세스를 `SIGKILL`로 강제 종료합니다.

컨테이너에 메모리 상한을 설정해 두면 OOM Killer의 영향 범위가 해당 컨테이너의 cgroup 내부로 격리됩니다. 운영 환경에서 리소스 제한은 성능 최적화가 아니라 **장애 반경을 단일 컨테이너로 묶는 최소 안전장치**입니다.

## Linux cgroup v2 기반 Docker 리소스 제어 원리

Docker는 실행 옵션으로 받은 CPU·메모리 제한을 Linux 커널의 **cgroup v2** 계층(`/sys/fs/cgroup/`) 파일에 기록해 강제합니다.

| Docker 실행 옵션 | Compose 스펙 (`deploy.resources.limits`) | cgroup v2 파일 | 커널 동작 |
| :--- | :--- | :--- | :--- |
| `--memory=1g` | `memory: 1g` | `memory.max` | 상한 초과 시 커널 OOM Killer 발동 (`ExitCode=137`) |
| `--memory-swap=1g` | (`memswap_limit`) | `memory.swap.max` | `--memory`와 같은 값으로 두면 스왑 비활성화 (`0`) |
| `--memory-reservation=512m` | `reservations.memory: 512m` | `memory.low` | 호스트 메모리 경합 시 우선 보호되는 소프트 하한 |
| `--cpus="1.5"` | `cpus: "1.5"` | `cpu.max` | 주기(`100ms`)당 `150ms` 할당 초과 시 스로틀링 (종료 안 함) |

CPU는 상한을 넘겨도 스로틀링(지연)만 발생할 뿐 프로세스가 죽지 않지만, **메모리는 상한을 넘는 순간 커널이 즉시 `SIGKILL`로 종료**합니다.

> `--memory=1g`만 주고 `--memory-swap`을 생략하면 Docker는 기본적으로 `--memory`의 2배(RAM 1GB + Swap 1GB)까지 스왑 사용을 허용합니다. 스왑이 켜지면 JVM GC가 디스크 스왑을 훑으며 수십 초간 멈추는 현상이 생기므로, 백엔드 컨테이너는 `--memory`와 `--memory-swap`을 같은 값으로 맞춰 스왑을 끄는 편이 예측 가능합니다.
{: .prompt-warning }

## JVM 메모리 구조와 MaxRAMPercentage 실측

1GB 메모리 제한 컨테이너에서 JVM 힙(`-Xmx`)을 1GB로 잡으면 시작 직후 또는 첫 트래픽에서 곧바로 `OOMKilled`가 발생합니다. 프로세스가 실제로 소비하는 RSS(Resident Set Size)에는 힙 외의 비힙 영역이 모두 합산되기 때문입니다.

```mermaid
flowchart TD
    C["컨테이너 cgroup memory.max (예: 1,024MB)"]
    C --> H["JVM Heap (60~75% 권장)"]
    C --> M["Metaspace (클래스 메타데이터)"]
    C --> T["Thread Stacks (스레드 수 × ~1MB)"]
    C --> D["Direct Memory (Netty / NIO 버퍼)"]
    C --> N["Code Cache · GC 오버헤드 · OS/Native"]
```

Java 10 이후부터 JVM은 컨테이너의 cgroup 메모리 제한을 자동 인식(`+UseContainerSupport` 기본 활성)하지만, 컨테이너 크기에 따라 기본 힙 비율이 달라집니다. 로컬 `eclipse-temurin:21-jre-alpine`에서 256MB와 1GB 컨테이너의 `MaxHeapSize`를 직접 확인했습니다.

```bash
# 256MB 컨테이너
docker run --rm --memory=256m --memory-swap=256m eclipse-temurin:21-jre-alpine sh -c '
  echo "cgroup memory.max: $(cat /sys/fs/cgroup/memory.max)"
  java -XX:+PrintFlagsFinal -version 2>&1 | grep -E "MaxHeapSize|MaxRAMPercentage"
  java -XX:MaxRAMPercentage=75.0 -XX:+PrintFlagsFinal -version 2>&1 | grep -E "MaxHeapSize|MaxRAMPercentage"
'

# 1GB 컨테이너
docker run --rm --memory=1g --memory-swap=1g eclipse-temurin:21-jre-alpine sh -c '
  echo "cgroup memory.max: $(cat /sys/fs/cgroup/memory.max)"
  java -XX:+PrintFlagsFinal -version 2>&1 | grep -E "MaxHeapSize|MaxRAMPercentage"
  java -XX:MaxRAMPercentage=75.0 -XX:+PrintFlagsFinal -version 2>&1 | grep -E "MaxHeapSize|MaxRAMPercentage"
'
```

```text
# 256MB 컨테이너
cgroup memory.max: 268435456
default:             MaxHeapSize = 132120576 (~126MB, 소용량 MinRAMPercentage 50% 휴리스틱 적용)
MaxRAMPercentage=75: MaxHeapSize = 201326592 (192MB)

# 1GB 컨테이너
cgroup memory.max: 1073741824
default:             MaxHeapSize = 268435456 (256MB, 기본 MaxRAMPercentage 25%)
MaxRAMPercentage=75: MaxHeapSize = 805306368 (768MB)
```

1GB 이상 컨테이너에서는 JVM 기본 `MaxRAMPercentage`가 `25.0`이므로, 아무 옵션을 주지 않으면 1GB 컨테이너에서 고작 **256MB만 힙으로 사용**하고 나머지 768MB를 놀리게 됩니다. 반대로 `-XX:MaxRAMPercentage=75.0`을 주면 768MB를 힙에 쓰고 256MB를 Metaspace·스레드 스택·Direct Memory 여유분으로 남깁니다. 컨테이너 메모리를 2GB나 4GB로 늘릴 때도 Dockerfile의 `-Xmx`를 일일이 고치지 않고 비율이 자동 조정됩니다.

## 커널 OOMKilled(137) vs JVM OutOfMemoryError(1) 실측 비교

같은 메모리 부족 장애라도 **커널 cgroup OOM Killer가 종료시킨 경우(`ExitCode=137`)**와 **JVM이 힙 상한을 감지하고 스스로 예외를 던진 경우(`ExitCode=1`)**는 원인과 진단 경로가 완전히 다릅니다.

8MB씩 메모리를 채우는 최소 Java 테스트(`OomTest.java`)를 컴파일(`javac OomTest.java`)한 뒤 128MB 컨테이너에서 두 상황을 각각 재현했습니다.

```java
// OomTest.java (direct / heap 메모리 할당 재현)
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.List;

public class OomTest {
    public static void main(String[] args) {
        String mode = args.length > 0 ? args[0] : "direct";
        List<Object> list = new ArrayList<>();
        for (int i = 1; i <= 200; i++) {
            if ("direct".equals(mode)) {
                ByteBuffer buf = ByteBuffer.allocateDirect(8 * 1024 * 1024);
                for (int j = 0; j < buf.capacity(); j += 4096) buf.put(j, (byte) 1);
                list.add(buf);
            } else {
                byte[] b = new byte[8 * 1024 * 1024];
                for (int j = 0; j < b.length; j += 4096) b[j] = 1;
                list.add(b);
            }
            System.out.println("Allocated " + (i * 8) + " MB (" + mode + ")");
        }
    }
}
```

```bash
javac OomTest.java

# 1) Direct Memory가 cgroup 128MB 상한을 초과 -> 커널 OOMKilled (137)
docker run --name w1-3-oom --memory=128m --memory-swap=128m \
  -v "$PWD:/app" -w /app eclipse-temurin:21-jre-alpine \
  java -XX:MaxDirectMemorySize=256m OomTest direct
docker inspect --format 'Status={{.State.Status}} ExitCode={{.State.ExitCode}} OOMKilled={{.State.OOMKilled}}' w1-3-oom

# 2) 힙 상한(-Xmx64m)을 컨테이너 안에 안전하게 가둠 -> JVM OutOfMemoryError (1)
docker run --name w1-3-safe --memory=128m --memory-swap=128m \
  -v "$PWD:/app" -w /app eclipse-temurin:21-jre-alpine \
  java -Xmx64m OomTest heap
docker inspect --format 'Status={{.State.Status}} ExitCode={{.State.ExitCode}} OOMKilled={{.State.OOMKilled}}' w1-3-safe
```

```text
# 케이스 1: 커널 OOMKilled (ExitCode 137)
Allocated 88 MB (direct)
Allocated 96 MB (direct)
Allocated 104 MB (direct)
Status=exited ExitCode=137 OOMKilled=true

# 케이스 2: JVM OutOfMemoryError (ExitCode 1)
Allocated 48 MB (heap)
Allocated 56 MB (heap)
Exception in thread "main" java.lang.OutOfMemoryError: Java heap space
	at OomTest.main(OomTest.java:14)
Status=exited ExitCode=1 OOMKilled=false
```

- **케이스 1 (`ExitCode=137`, `OOMKilled=true`)**: Direct Memory가 104MB를 넘겨 컨테이너 전체 RSS가 128MB에 닿자 커널이 즉시 `SIGKILL`(128 + 9 = 137)로 종료했습니다. JVM이 힙 덤프(`-XX:+HeapDumpOnOutOfMemoryError`)를 남길 기회조차 없습니다.
- **케이스 2 (`ExitCode=1`, `OOMKilled=false`)**: 힙 상한을 컨테이너 메모리의 여유분 아래로 묶어 두면, 누수가 발생하더라도 커널이 죽이기 전에 JVM이 `OutOfMemoryError`를 먼저 발생시켜 스택 트레이스와 힙 덤프를 확보할 수 있습니다.

## 트레이드오프와 Compose 리소스 제한 설정

리소스 제한을 적용할 때도 모든 워크로드에 동일한 비율이나 하드 CPU 상한을 일괄 적용하면 오히려 지연시간이 나빠질 수 있습니다. 특히 다음 두 가지는 실무에서 신중하게 판단해야 합니다.

- **지연시간에 민감한 API에 과도하게 낮은 CPU 상한(`cpus`)을 거는 경우**: Linux cgroup v2의 `cpu.max`는 100ms 주기(period) 단위로 CPU 할당량을 강제합니다. Spring Boot 기동 직후 JIT 컴파일러가 폭주하거나 요청이 순간 몰릴 때 할당량을 소진하면, 호스트에 유휴 코어가 남아 있어도 다음 주기가 올 때까지 스레드가 통째로 멈추는 **CPU 스로틀링(Throttling)**이 발생해 p99 지연시간이 튑니다. 단독 서비스나 버스트 트래픽이 큰 API라면 `cpus` 상한을 넉넉히 두거나 `cpu_shares`(상대 가중치) 중심으로 제어하는 편이 낫습니다.
- **소용량 컨테이너(512MB 미만)나 비힙 비중이 큰 앱에 `MaxRAMPercentage=75.0`을 그대로 쓰는 경우**: 256MB 컨테이너에 75%를 적용하면 비힙 여유분이 64MB뿐이라 Metaspace와 스레드 스택만으로도 금세 `OOMKilled`에 닿습니다. 반대로 16GB 이상 대용량 컨테이너에서는 25%가 4GB나 되어 메모리가 과도하게 남습니다.

| 힙 설정 전략 | 동작 방식 | 장점 | 피해야 할 상황 |
| :--- | :--- | :--- | :--- |
| **기본값 (미지정)** | 1GB 이상에서 25%, 소용량에서 `MinRAMPercentage` 50% | 별도 설정 불필요 | 1GB 이상 프로덕션 컨테이너 (RAM 75% 유휴) |
| **`-XX:MaxRAMPercentage=65~75`** | cgroup `memory.max` 비율로 자동 계산 | 컨테이너 메모리 증설 시 Dockerfile 수정 불필요 | 512MB 미만 소용량 컨테이너, 16GB+ 대용량 |
| **고정 `-Xms` / `-Xmx`** | 절대값으로 힙 상한 고정 | 비힙 여유분을 바이트 단위로 정확히 통제 | 컨테이너 스펙이 자주 바뀌는 오토스케일링 환경 |

Docker Compose에서는 `deploy.resources` 블록으로 CPU·메모리 상한을 선언합니다. `docker compose` CLI는 Swarm 모드가 아닌 단일 호스트에서도 `limits`와 `reservations`를 컨테이너 cgroup에 적용합니다.

```yaml
# compose.yaml
services:
  api:
    image: my-org/order-service:latest
    environment:
      JAVA_TOOL_OPTIONS: >-
        -XX:MaxRAMPercentage=70.0
        -XX:InitialRAMPercentage=70.0
        -XX:+ExitOnOutOfMemoryError
        -XX:+HeapDumpOnOutOfMemoryError
        -XX:HeapDumpPath=/tmp/heapdump.hprof
    deploy:
      resources:
        limits:
          cpus: "2.0"
          memory: 1G
        reservations:
          cpus: "0.5"
          memory: 512M
    memswap_limit: 1G
```

운영 적용 전 아래 네 가지를 점검합니다.

- [ ] Netty·WebFlux·gRPC처럼 Direct Memory 사용량이 큰 서비스는 `MaxRAMPercentage`를 60~65%로 낮추고 `-XX:MaxDirectMemorySize`를 명시적으로 제한했는가?
- [ ] `memswap_limit`을 `memory`와 동일하게 맞춰 GC 중 디스크 스왑으로 인한 장시간 멈춤을 차단했는가?
- [ ] `ExitCode=137` 발생 시 `docker stop` 타임아웃 `SIGKILL`과 혼동하지 않도록 `docker inspect --format '{{.State.OOMKilled}}'`로 OOM 여부를 먼저 분리해 확인하는가?
- [ ] Kubernetes 전환 시 `requests`·`limits` 조합에 따른 QoS 클래스(`Guaranteed`/`Burstable`)와 OOM 우선순위를 [Kubernetes Probe와 리소스 제한, preStop 무중단 종료 설정](/posts/kubernetes-probes-resource-limits-prestop-shutdown/) 기준으로 맞췄는가?

## 참고 자료

{% linkpreview "https://docs.docker.com/engine/containers/resource_constraints/" %}
{% linkpreview "https://docs.docker.com/reference/compose-file/deploy/#resources" %}
{% linkpreview "https://docs.kernel.org/admin-guide/cgroup-v2.html" %}
