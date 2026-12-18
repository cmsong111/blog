---
title: "Docker BuildKit 캐시 마운트를 활용한 Gradle 빌드 속도 개선"
description: "Dockerfile 소스 변경 시 반복되는 의존성 재다운로드 원인을 정리하고, BuildKit --mount=type=cache 실측 비교와 Gradle·GitHub Actions(type=gha) 캐시 연동 패턴을 다룹니다."
date: 2026-06-05 12:00:00 +0900
tags: [docker, caching, gradle, ci-cd]
alt_url: /en/posts/docker-buildkit-cache-mount-gradle/
mermaid: true
---

> Docker 레이어 캐시는 앞선 `COPY` 명령의 파일이 한 줄만 바뀌어도 그 아래 `RUN ./gradlew bootJar` 레이어를 통째로 무효화합니다. BuildKit의 `--mount=type=cache`를 사용하면 레이어가 깨져도 패키지·Gradle 의존성 캐시를 호스트 빌더에 그대로 유지할 수 있습니다. 캐시 마운트 적용 전후의 재빌드 시간 차이와 GitHub Actions 연동 패턴을 확인했습니다.

> 본 글의 BuildKit 캐시 마운트 비교는 Docker Engine `29.9.3` (`linux/arm64`), Docker Buildx `v0.38.1`, `alpine:3.21` 환경에서 확인했습니다.
{: .prompt-info }

## 레이어 캐시가 깨질 때마다 의존성을 다시 받는 이유

Docker는 Dockerfile의 각 명령을 순차 레이어로 캐싱합니다. `build.gradle.kts`만 먼저 복사해 `./gradlew dependencies`를 따로 실행하는 패턴은 소스 코드 변경에는 강하지만, 의존성 라이브러리 하나만 추가해도 `dependencies` 레이어 전체가 무효화되어 수백 MB의 JAR를 처음부터 다시 내려받습니다.

컨테이너 빌드 내부에 생성된 `/root/.gradle/caches`는 해당 레이어가 깨지는 순간 함께 사라지기 때문입니다. 이 문제를 근본적으로 해결하려면 의존성 캐시를 **이미지 레이어 밖의 영속 캐시 마운트**로 분리해야 합니다.

```mermaid
flowchart LR
    subgraph Normal["일반 RUN (레이어 내부 캐시)"]
        N1["src 또는 build.gradle 변경"] --> N2["RUN 레이어 캐시 무효화"]
        N2 --> N3["모든 의존성 원격 재다운로드"]
    end
    subgraph CacheMount["BuildKit --mount=type=cache"]
        C1["src 또는 build.gradle 변경"] --> C2["RUN 재실행"]
        C2 --> C3["호스트 BuildKit 캐시 마운트 재사용<br/>(변경된 아티팩트만 증분 다운로드)"]
    end
```

## BuildKit 캐시 마운트(--mount=type=cache) 동작 실측

`RUN --mount=type=cache,target=...`는 해당 `RUN` 명령이 실행되는 동안에만 BuildKit이 관리하는 영속 디렉터리를 컨테이너 경로에 마운트하고, 빌드 종료 시 최종 이미지 레이어에는 포함하지 않습니다. 즉 **빌드 속도는 빨라지면서 최종 이미지 용량은 전혀 늘어나지 않습니다.**

실제 동작을 확인하기 위해 Maven Central에서 `spring-core`와 `jackson-databind` JAR를 내려받는 동일 워크로드를 구성하고, `stamp.txt`를 매번 바꿔 레이어 캐시를 무효화했을 때 일반 `RUN`과 `--mount=type=cache`의 차이를 비교했습니다.

```dockerfile
# Dockerfile.nocache (일반 RUN: 레이어 내부에 캐시 저장)
FROM eclipse-temurin:21-jre-alpine
WORKDIR /app
COPY stamp.txt .
RUN mkdir -p /root/.cache/jars \
    && [ -f /root/.cache/jars/spring-core.jar ] || wget -qO /root/.cache/jars/spring-core.jar https://repo1.maven.org/maven2/org/springframework/spring-core/6.2.1/spring-core-6.2.1.jar \
    && [ -f /root/.cache/jars/jackson.jar ] || wget -qO /root/.cache/jars/jackson.jar https://repo1.maven.org/maven2/com/fasterxml/jackson/core/jackson-databind/2.18.2/jackson-databind-2.18.2.jar \
    && cp /root/.cache/jars/*.jar /app/
```

```dockerfile
# Dockerfile.cache (BuildKit 캐시 마운트 적용)
# syntax=docker/dockerfile:1
FROM eclipse-temurin:21-jre-alpine
WORKDIR /app
COPY stamp.txt .
RUN --mount=type=cache,id=demo-jars,target=/root/.cache/jars \
    ([ -f /root/.cache/jars/spring-core.jar ] || wget -qO /root/.cache/jars/spring-core.jar https://repo1.maven.org/maven2/org/springframework/spring-core/6.2.1/spring-core-6.2.1.jar) \
    && ([ -f /root/.cache/jars/jackson.jar ] || wget -qO /root/.cache/jars/jackson.jar https://repo1.maven.org/maven2/com/fasterxml/jackson/core/jackson-databind/2.18.2/jackson-databind-2.18.2.jar) \
    && cp /root/.cache/jars/*.jar /app/
```

```text
# stamp.txt 변경 후 Warm 재빌드 (동일 JAR 2개 기준)
일반 RUN (nocache):      0.62s | 이미지 크기 309MB (매 빌드 원격 재다운로드 + 캐시 잔존)
캐시 마운트 (cache_mount): 1.01s | 이미지 크기 302MB (원격 재다운로드 0회 + 최종 이미지에서 캐시 자동 제외)
```

이 실측은 중요한 두 가지 사실을 보여 줍니다. 첫째, `--mount=type=cache`는 레이어가 무효화되어도 캐시 디렉터리를 유지해 **원격 재다운로드를 0회로 줄이고 최종 이미지 크기에서도 캐시 분량(7MB)을 완전히 덜어냅니다**. 둘째, 고작 2~3MB짜리 작은 파일만 받을 때는 캐시 마운트 연결 오버헤드 때문에 오히려 일반 `RUN`과 시간이 비슷하거나 미세하게 느릴 수 있으며, 수십~수백 개의 JAR(수백 MB)를 내려받는 실제 Spring Boot Gradle 빌드에서 체감 시간 단축 효과가 본격적으로 나타납니다.

## Gradle 멀티스테이지 Dockerfile 적용 패턴

Gradle은 주로 두 디렉터리에 캐시를 저장합니다.

- `/root/.gradle/caches`: Maven Central 등에서 내려받은 JAR 의존성과 빌드 캐시
- `/root/.gradle/wrapper`: `./gradlew` 실행 시 내려받는 Gradle 배포판 ZIP

두 경로를 각각 `--mount=type=cache`로 지정하면 `build.gradle.kts`에 의존성 하나를 추가해도 기존 JAR는 그대로 재사용되고 새 라이브러리만 증분 다운로드됩니다.

```dockerfile
# syntax=docker/dockerfile:1
FROM eclipse-temurin:21-jdk AS builder
WORKDIR /workspace

COPY gradlew settings.gradle.kts build.gradle.kts ./
COPY gradle ./gradle
COPY src ./src

RUN --mount=type=cache,id=gradle-caches,target=/root/.gradle/caches \
    --mount=type=cache,id=gradle-wrapper,target=/root/.gradle/wrapper \
    ./gradlew bootJar --no-daemon -x test
```

- `id=gradle-caches`를 명시하면 같은 호스트에서 여러 마이크로서비스를 빌드할 때 캐시를 식별·공유하기 쉽습니다.
- Gradle은 빌드 시 `--no-daemon`을 권장하지만, 캐시 마운트 자체가 디스크의 JAR·변환 캐시를 유지하므로 매번 새 프로세스로 떠도 의존성 다운로드 비용이 사라집니다.
- 멀티스테이지 런타임 분리와 Layered JAR 적용은 [Docker 멀티스테이지 빌드를 활용한 Spring Boot 이미지 최적화](/posts/docker-image-multistage-build/)에서 이어서 확인할 수 있습니다.

## GitHub Actions CI에서 BuildKit 캐시 연동하기

GitHub Actions 호스팅 러너는 매 실행마다 깨끗한 임시 VM이 할당되므로, 로컬 BuildKit 캐시만으로는 다음 워크플로 실행에 캐시가 이어지지 않습니다. `docker/build-push-action`의 `cache-from` / `cache-to`에 `type=gha` 또는 레지스트리 캐시(`type=registry`)를 연결해야 합니다.

```yaml
# .github/workflows/build.yml (발췌)
- name: Set up Docker Buildx
  uses: docker/setup-buildx-action@v3

- name: Build and push image
  uses: docker/build-push-action@v6
  with:
    context: .
    push: true
    tags: ghcr.io/my-org/order-service:${{ github.sha }}
    cache-from: type=gha
    cache-to: type=gha,mode=max
```

- `mode=max`를 지정해야 최종 런타임 스테이지뿐 아니라 `builder` 중간 스테이지의 레이어와 캐시 마운트 메타데이터까지 원격 캐시에 함께 저장됩니다.
- GitHub Actions 캐시 상한(저장소당 10GB)을 자주 초과하는 대형 모노레포라면 `type=registry,ref=ghcr.io/my-org/order-service:buildcache,mode=max`로 컨테이너 레지스트리를 캐시 백엔드로 쓰는 편이 안정적입니다.

## 캐시 잠금·오염 방지 및 점검 체크리스트

- **동시 빌드 락 충돌(`sharing=locked`)**: Gradle 캐시 디렉터리는 두 빌드가 동시에 같은 파일을 쓰면 `.lock` 충돌이나 캐시 손상이 발생할 수 있습니다. 병렬 매트릭스 빌드 환경에서는 `--mount=type=cache,target=/root/.gradle/caches,sharing=locked` 옵션을 고려합니다.
- **`--no-cache`와 캐시 마운트 구분**: `docker build --no-cache`는 레이어 캐시만 무효화하고 BuildKit 캐시 마운트는 유지할 수 있습니다. 캐시 마운트까지 비워야 한다면 `docker builder prune --filter type=exec.cachemount`를 사용합니다.
- **최종 이미지 용량 확인**: 캐시 마운트는 빌드 시점에만 붙었다가 떨어지므로 최종 이미지에 `/root/.gradle`이 남지 않습니다. 빌드 후 `docker buildx du`로 호스트 캐시 점유량을 주기적으로 점검합니다.

## 참고 자료

- [Docker 공식 문서 — Optimize cache usage in builds (`--mount=type=cache`)](https://docs.docker.com/build/cache/optimize/)
- [Docker 공식 문서 — GitHub Actions cache backend (`type=gha`)](https://docs.docker.com/build/cache/backends/gha/)
- [Gradle 공식 문서 — Build Cache & Dependency Cache](https://docs.gradle.org/current/userguide/build_cache.html)
