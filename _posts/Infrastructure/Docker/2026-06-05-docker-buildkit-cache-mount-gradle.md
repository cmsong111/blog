---
title: "Docker BuildKit 캐시 마운트를 활용한 Gradle 빌드 속도 개선"
description: "Dockerfile 소스 변경 시 반복되는 의존성 재다운로드 원인을 정리하고, BuildKit --mount=type=cache 실측 비교와 Gradle·GitHub Actions(type=gha) 캐시 연동 패턴을 다룹니다."
date: 2026-06-05 12:00:00 +0900
tags: [docker, caching, gradle, ci-cd]
alt_url: /en/posts/docker-buildkit-cache-mount-gradle/
mermaid: true
---

> Docker 레이어 캐시는 앞선 `COPY` 명령의 파일이 한 줄만 바뀌어도 그 아래 `RUN ./gradlew bootJar` 레이어를 통째로 무효화합니다. BuildKit의 `--mount=type=cache`를 사용하면 레이어가 깨져도 패키지·Gradle 의존성 캐시를 호스트 빌더에 그대로 유지할 수 있습니다. 캐시 마운트 적용 전후의 재빌드 시간·이미지 크기 차이와 GitHub Actions 연동 패턴을 정리했습니다.

> 본 글의 BuildKit 캐시 마운트 비교는 Docker Engine `29.9.3` (`linux/arm64`), Docker Buildx `v0.38.1`, `alpine:3.21` 환경에서 확인했습니다.
{: .prompt-info }

## 레이어 캐시가 깨질 때마다 의존성을 다시 받는 이유

Docker는 Dockerfile의 각 명령을 이전 레이어 해시와 현재 명령·입력 파일의 체크섬으로 캐싱합니다. 이 구조는 변경되지 않은 앞단 레이어를 빠르게 건너뛰게 해 주지만, 한 단계라도 입력이 달라지면 그 아래에 있는 모든 레이어의 캐시가 연쇄적으로 무효화됩니다.

Gradle 프로젝트에서 이를 피하려고 `build.gradle.kts`와 `settings.gradle.kts`만 먼저 복사한 뒤 `./gradlew dependencies`를 따로 실행하는 패턴을 자주 씁니다. 이 방식은 `src/` 아래 비즈니스 코드만 수정할 때는 의존성 레이어를 잘 재사용합니다. 하지만 의존성 라이브러리를 하나만 추가하거나 버전을 한 줄만 올려도 `build.gradle.kts`의 체크섬이 바뀌면서 `dependencies` 레이어 전체가 무효화됩니다.

문제의 본질은 **의존성 캐시(`/root/.gradle/caches`)가 이미지 레이어 내부에 묶여 있다**는 점입니다. 레이어가 무효화되어 새 컨테이너에서 `RUN` 단계가 다시 실행되면, 이전 빌드가 받아 둔 수백 MB의 JAR 캐시는 그대로 사라지고 Maven Central에서 모든 의존성을 처음부터 다시 내려받게 됩니다. 더 나아가 멀티스테이지 빌드를 쓰지 않거나 캐시 정리 단계를 빠뜨리면, 이 의존성 파일들이 최종 이미지 레이어 안에 남아 이미지 용량까지 불필요하게 키웁니다.

이 구조적 제약을 풀려면 의존성 캐시를 이미지 레이어 밖의 **BuildKit 영속 캐시 마운트**로 분리해야 합니다. 레이어가 무효화되어 `RUN` 명령이 다시 실행되더라도, BuildKit이 호스트 빌더 영역에 보관해 둔 캐시 디렉터리를 해당 단계에만 마운트해 변경된 아티팩트만 증분 다운로드하게 만듭니다.

```mermaid
flowchart TD
    A["src 또는 build.gradle.kts 변경"] --> B["COPY 레이어 체크섬 변경"]
    B --> C["RUN ./gradlew 레이어 무효화"]
    C --> D["일반 RUN: 빈 /root/.gradle에서 전체 재다운로드"]
    C --> E["--mount=type=cache: BuildKit 호스트 캐시 마운트 연결"]
    E --> F["변경된 아티팩트만 증분 다운로드 후 마운트 해제"]
```

## BuildKit 캐시 마운트(--mount=type=cache) 동작 실측

`RUN --mount=type=cache,target=...`는 해당 `RUN` 명령이 실행되는 동안에만 BuildKit이 관리하는 영속 디렉터리를 컨테이너 내부 경로에 마운트하고, 명령이 끝나 레이어를 커밋하기 직전에 마운트를 해제합니다. 결과적으로 **빌드 과정에서는 이전 실행의 캐시를 그대로 읽고 쓰면서도, 최종 이미지 레이어에는 캐시 파일이 단 1바이트도 포함되지 않습니다.**

실제 동작과 경계 조건을 확인하기 위해 Maven Central에서 `spring-core`와 `jackson-databind` JAR를 내려받는 동일 워크로드를 구성했습니다. 매 빌드마다 `stamp.txt`를 수정해 의도적으로 앞선 `COPY` 레이어를 무효화한 상태에서 일반 `RUN`과 `--mount=type=cache`의 재빌드 시간 및 최종 이미지 크기를 비교했습니다.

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

이 실측 결과는 실무에서 반드시 짚고 넘어가야 할 두 가지 사실을 보여 줍니다.

1. **캐시 유지와 이미지 슬림화 동시 달성**: `--mount=type=cache`를 적용하면 `stamp.txt` 변경으로 레이어가 깨져도 `/root/.cache/jars`가 그대로 남아 원격 재다운로드가 0회로 줄어들고, 최종 이미지 크기에서도 캐시 분량(7MB, `309MB` → `302MB`)이 완전히 빠집니다.
2. **소형 워크로드의 마운트 오버헤드 경계**: JAR 2개처럼 몇 MB에 불과한 파일을 빠른 회선에서 받을 때는 캐시 마운트 준비·언마운트 오버헤드 때문에 일반 `RUN`(0.62s)보다 캐시 마운트(1.01s)가 미세하게 느릴 수 있습니다. 캐시 마운트의 시간 단축 효과는 수십~수백 개의 JAR(수백 MB)와 Gradle 변환 캐시를 반복 처리하는 실제 Spring Boot 빌드에서 본격적으로 체감됩니다.

## 캐시 전략 비교와 쓰지 말아야 할 상황

Docker 빌드 캐시는 한 가지 방식만 고집하기보다 실행 환경(로컬 개발 머신, 장기 실행 Self-hosted 러너, 매번 초기화되는 GitHub Actions 호스팅 러너)에 맞춰 조합해야 합니다.

| 구분 | 일반 Docker 레이어 캐시 | BuildKit `--mount=type=cache` | 외부 캐시 (`type=gha` / `type=registry`) |
| :--- | :--- | :--- | :--- |
| **저장 위치** | 로컬 이미지 레이어 스토어 | 호스트 BuildKit 캐시 볼륨 | GitHub Actions 캐시 / 컨테이너 레지스트리 |
| **`build.gradle` 변경 시 내성** | 낮음 (하위 레이어 전체 무효화) | **높음** (변경된 의존성만 증분 다운로드) | 중간 (`mode=max`로 중간 레이어 복원) |
| **최종 이미지 용량 영향** | 정리 누락 시 캐시가 이미지에 잔존 | **0바이트** (빌드 종료 시 마운트 해제) | 0바이트 (원격 캐시 메타데이터만 별도 저장) |
| **임시 CI 러너(일회용 VM) 지속성** | 없음 (작업 종료 시 소멸) | 없음 (단독 사용 시 호스트와 함께 소멸) | **높음** (워크플로 실행 간 캐시 유지) |
| **권장 적용 대상** | 변동이 적은 베이스 OS·툴 설치 레이어 | 로컬 개발 빌드, Self-hosted 러너, Gradle/npm 의존성 | GitHub Actions 등 일회용 호스팅 CI 러너 |

**언제 `--mount=type=cache`를 쓰지 말아야 하는가**도 명확히 구분해야 합니다. 첫째, 최종 이미지 안에 실제로 남아 있어야 하는 출력 디렉터리(예: `/app/build/libs` 자체)를 `target`으로 마운트하면 안 됩니다. 빌드 종료 시 마운트가 해제되면서 해당 경로가 비어 버리므로, 캐시 마운트는 반드시 패키지·빌드 캐시 경로에만 걸고 최종 산출물은 일반 레이어 경로에 생성하거나 복사해야 합니다. 둘째, 완전한 오프라인·재현 가능(hermetic) 빌드가 강제되는 보안 검증 파이프라인에서는 이전 빌드에서 남은 캐시 상태가 빌드 결과를 오염시킬 수 있으므로, 캐시 마운트 대신 사전 벤더링된 로컬 미러나 깨끗한 격리 빌드를 우선합니다. 셋째, 위 실측처럼 다운로드 대상이 몇 MB 수준으로 작고 변경 빈도도 낮다면 마운트 오버헤드만 더해지므로 단순 레이어 캐시로 충분합니다.

## Gradle 멀티스테이지 Dockerfile 적용 패턴

Gradle은 빌드 시 주로 두 디렉터리에 외부 아티팩트를 저장합니다.

- `/root/.gradle/caches`: Maven Central 등에서 내려받은 JAR 의존성, 메타데이터, Gradle 변환 캐시
- `/root/.gradle/wrapper`: `./gradlew`가 처음 실행될 때 내려받는 Gradle 배포판 ZIP과 압축 해제 파일

두 경로를 각각 `--mount=type=cache`로 마운트하면 `build.gradle.kts`에 새 의존성을 추가하더라도 기존 JAR와 Wrapper 배포판은 그대로 재사용되고 추가된 아티팩트만 내려받습니다.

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

- **명시적 `id=` 지정**: `id=gradle-caches`처럼 캐시 ID를 고정하면 같은 호스트 빌더에서 여러 Spring Boot 마이크로서비스를 빌드할 때 캐시를 식별·공유하기 쉽습니다. 반대로 서로 다른 Gradle 버전이나 내부 저장소 인증이 섞이는 프로젝트라면 서비스명을 접두사로 붙여 캐시를 격리합니다.
- **`--no-daemon`과 캐시 마운트의 궁합**: 컨테이너 빌드에서는 빌드 종료 후 유휴 데몬 메모리가 남지 않도록 `--no-daemon`을 권장합니다. 데몬이 매번 새로 뜨더라도 디스크의 JAR와 변환 캐시가 마운트에 그대로 남아 있으므로 의존성 재다운로드 비용이 발생하지 않습니다.
- **런타임 스테이지 분리**: 위 `builder` 스테이지에서 만든 JAR를 경량 JRE 이미지로 복사하고 Layered JAR로 분리하는 구성은 [Docker 멀티스테이지 빌드를 활용한 Spring Boot 이미지 최적화](/posts/docker-image-multistage-build/)에서 이어서 확인할 수 있습니다.

## GitHub Actions CI에서 BuildKit 캐시 연동하기

GitHub Actions의 기본 호스팅 러너(`ubuntu-latest`)는 워크플로가 실행될 때마다 깨끗한 임시 VM이 새로 할당됩니다. 따라서 Dockerfile에 `--mount=type=cache`만 적어 두면 로컬 개발 환경에서는 효과가 크지만, CI에서는 매번 빈 캐시 마운트로 시작해 기대한 속도 개선이 나오지 않습니다.

임시 러너 환경에서는 `docker/build-push-action`의 `cache-from`과 `cache-to`에 원격 캐시 백엔드(`type=gha` 또는 `type=registry`)를 연결해야 합니다.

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

- **`mode=max` 필수 지정**: 기본값인 `mode=min`은 최종 런타임 스테이지에 포함된 레이어만 원격 캐시로 내보냅니다. 멀티스테이지 빌드의 `builder` 중간 레이어까지 재사용하려면 반드시 `mode=max`를 지정해야 합니다.
- **레지스트리 캐시(`type=registry`) 전환 기준**: GitHub Actions 캐시는 저장소당 10GB 용량 제한이 있습니다. 서비스 수가 많은 모노레포에서 캐시 퇴출(eviction)이 잦다면 `type=registry,ref=ghcr.io/my-org/order-service:buildcache,mode=max`처럼 컨테이너 레지스트리를 캐시 백엔드로 전환하는 편이 안정적입니다.
- **CI에서의 Gradle 캐시 보완**: `type=gha`는 Docker 레이어 캐시를 저장하는 데 강점이 있으며, `build.gradle.kts`가 바뀐 직후에도 Gradle 의존성 자체를 유지해야 한다면 워크플로에서 `gradle/actions/setup-gradle`로 호스트 캐시를 관리하거나 Self-hosted 러너의 영속 BuildKit 빌더를 함께 검토합니다.

## 운영 함정과 적용 체크리스트

> **주의: 병렬 빌드에서의 Gradle 캐시 락 충돌과 `--no-cache` 오해**
> BuildKit 캐시 마운트의 기본 공유 모드는 `sharing=shared`입니다. 같은 호스트 빌더에서 병렬 매트릭스 빌드가 동시에 같은 `id=gradle-caches` 디렉터리에 쓰기를 시도하면 Gradle `.lock` 충돌이나 캐시 손상이 발생할 수 있으므로, 병렬 빌드 환경에서는 `--mount=type=cache,id=gradle-caches,target=/root/.gradle/caches,sharing=locked`로 접근을 직렬화해야 합니다. 또한 `docker build --no-cache`는 Dockerfile 레이어 캐시만 무효화하고 캐시 마운트는 그대로 남길 수 있으므로, 손상된 캐시 마운트를 비워야 할 때는 `docker builder prune --filter type=exec.cachemount`를 명시적으로 실행해야 합니다.
{: .prompt-warning }

운영 파이프라인에 BuildKit 캐시 마운트를 도입하기 전에 아래 항목을 점검합니다.

- [ ] Dockerfile 최상단에 `# syntax=docker/dockerfile:1`을 선언하고, `/root/.gradle/caches`와 `/root/.gradle/wrapper` 두 경로를 모두 `--mount=type=cache`로 마운트했는가?
- [ ] 병렬 빌드(CI 매트릭스 또는 공용 빌더) 환경에서 Gradle `.lock` 충돌을 막기 위해 `sharing=locked` 옵션 적용 여부를 검토했는가?
- [ ] GitHub Actions 등 일회용 러너에서 `cache-to: type=gha,mode=max` 또는 `type=registry,...,mode=max`를 설정해 `builder` 스테이지 캐시가 유실되지 않도록 했는가?
- [ ] 장기 실행 빌더 호스트에서 `docker buildx du`로 캐시 점유량을 주기적으로 확인하고, 필요 시 `docker builder prune --filter type=exec.cachemount` 정리 정책을 마련했는가?

{% linkpreview "https://docs.docker.com/build/cache/optimize/" %}
{% linkpreview "https://docs.docker.com/build/cache/backends/gha/" %}
{% linkpreview "https://docs.gradle.org/current/userguide/build_cache.html" %}
