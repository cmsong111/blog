---
title: "Docker 멀티스테이지 빌드를 활용한 Spring Boot 이미지 최적화"
description: "단일 단계 JDK 빌드와 멀티스테이지 JRE 빌드의 실제 이미지 크기를 비교하고, Spring Boot Layered JAR(jarmode=tools)로 레이어 캐시를 유지하는 Dockerfile 구성을 정리합니다."
date: 2026-06-01 12:00:00 +0900
tags: [docker, spring-boot, performance]
alt_url: /en/posts/docker-image-multistage-build/
mermaid: true
---

> 단일 단계(Single-stage) Dockerfile에서 JDK로 바로 빌드한 이미지를 배포하면 컴파일러, 빌드 도구, 소스 코드가 최종 런타임 이미지에 그대로 남습니다. 멀티스테이지 빌드와 Spring Boot Layered JAR를 결합했을 때 실제 이미지 크기와 레이어 캐시 동작이 어떻게 달라지는지 로컬에서 확인했습니다.

> 본 글의 이미지 크기 실측은 Docker Engine `29.9.3` (`linux/arm64`, containerd image store 활성), `eclipse-temurin:21-jdk` 및 `eclipse-temurin:21-jre-alpine` 환경에서 확인했습니다. Spring Boot 추출 명령은 Spring Boot 3.3+ 및 4.x 기준입니다.
{: .prompt-info }

## 단일 단계 JDK 빌드가 비대해지는 원인

초기 프로토타입 단계에서는 빌드와 실행을 한 `FROM` 절에 묶은 단일 단계 Dockerfile을 쓰기 쉽습니다. 문법상 문제는 없지만 최종 이미지에 런타임에 불필요한 파일이 대거 포함됩니다.

1. **JDK 전체 포함**: 애플리케이션 실행에는 JRE만 필요하지만 `javac`, 헤더 파일, 디버깅 도구가 포함된 JDK가 그대로 남습니다.
2. **소스 코드와 빌드 캐시 잔존**: `COPY . .` 이후 생성된 Gradle 캐시·중간 클래스 파일·원본 소스가 이미지 레이어에 박제됩니다.
3. **보안 공격 표면 증가**: 패키지 매니저와 컴파일 도구가 남아 CVE 스캔 경고 수가 늘어납니다.

실제 차이를 확인하기 위해 Java 21 최소 클래스(`App.java`)와 25MB 더미 의존성 JAR(`deps-mock.jar`)로 단일 단계 이미지와 멀티스테이지 이미지를 빌드해 비교했습니다.

```dockerfile
# Dockerfile.single (단일 단계 JDK 이미지)
FROM eclipse-temurin:21-jdk
WORKDIR /workspace
COPY App.java deps-mock.jar ./
RUN javac App.java
CMD ["java", "App"]
```

```dockerfile
# Dockerfile.multi (멀티스테이지: JDK 빌드 → JRE Alpine 실행)
FROM eclipse-temurin:21-jdk AS builder
WORKDIR /workspace
COPY App.java deps-mock.jar ./
RUN javac App.java

FROM eclipse-temurin:21-jre-alpine
WORKDIR /app
COPY --from=builder /workspace/deps-mock.jar /app/lib/deps-mock.jar
COPY --from=builder /workspace/App.class /app/App.class
CMD ["java", "App"]
```

```bash
docker build -t w2-01-single -f Dockerfile.single .
docker build -t w2-01-multi -f Dockerfile.multi .
docker image ls --format '{{.Repository}}:{{.Tag}} -> {{.Size}}' | grep w2-01
docker run --rm w2-01-multi
```

```text
w2-01-single:latest -> 799MB
w2-01-multi:latest  -> 347MB
Hello from Java 21.0.13.1
```

동일한 애플리케이션인데도 최종 이미지 크기가 **799MB에서 347MB로 56.6% 줄었습니다**(containerd image store 로컬 저장 기준이며, 레지스트리 전송 시 압축 크기는 더 작아집니다).

## 멀티스테이지 빌드와 Spring Boot Layered JAR 구조

멀티스테이지 빌드로 JDK를 떼어 내더라도, 60MB짜리 Spring Boot Fat JAR 하나를 `COPY --from=builder app.jar app.jar`로 통째로 복사하면 비즈니스 코드 1줄만 고쳐도 레이어 캐시가 깨집니다. Docker 이미지 레이어는 내용 기반 해시로 캐싱되기 때문에, 단일 JAR의 체크섬이 바뀌는 순간 그 레이어와 뒤따르는 모든 레이어를 다시 빌드하고 레지스트리에 통째로 푸시해야 합니다.

Spring Boot의 **Layered JAR**는 실행 가능한 JAR 내부에 `BOOT-INF/layers.idx` 인덱스를 생성해, 변경 빈도가 낮은 외부 라이브러리와 매 커밋마다 바뀌는 애플리케이션 클래스를 네 계층으로 분리합니다.

```mermaid
flowchart TD
    B["Stage 1: JDK Builder<br/>bootJar 빌드 · jarmode=tools 추출"] --> L1["하단 레이어: dependencies · loader<br/>변경 드묾 · 캐시 재사용"]
    L1 --> L2["중단 레이어: snapshot-dependencies<br/>스냅샷 갱신 시만 재빌드"]
    L2 --> L3["상단 레이어: application<br/>코드 수정 시 이 레이어만 갱신"]
    L3 --> R["Stage 2: JRE Alpine Runtime<br/>Non-root · JarLauncher 실행"]
```

Spring Boot 3.3 이상(및 4.x)에서는 기존 `-Djarmode=layertools` 대신 통합된 **`-Djarmode=tools`** 명령으로 레이어를 추출합니다.

```bash
java -Djarmode=tools -jar app.jar extract --layers --launcher --destination extracted
```

`--launcher` 옵션을 함께 주면 실행 진입점인 `org.springframework.boot.loader.launch.JarLauncher` 클래스 파일까지 `spring-boot-loader/` 디렉터리로 함께 풀립니다. 추출된 디렉터리(`dependencies`, `spring-boot-loader`, `snapshot-dependencies`, `application`)를 변경 빈도가 낮은 순서대로 `COPY`하면, 컨트롤러나 서비스 로직을 수정해 다시 배포하더라도 앞선 세 레이어의 Docker 빌드 캐시와 레지스트리 레이어가 그대로 재사용되고 가장 작은 `application` 레이어만 전송됩니다.

## 실무용 Spring Boot 멀티스테이지 Dockerfile

Gradle 빌드, BuildKit 캐시 마운트, Layered JAR 추출, Non-root 실행을 결합한 프로덕션용 표준 Dockerfile입니다. `COPY --from=builder --chown=10001:10001`처럼 복사 시점에 소유권을 바로 지정해야 합니다. 복사 후 별도의 `RUN chown -R 10001:10001 /app`을 실행하면 overlayfs 특성상 파일 메타데이터가 바뀐 모든 의존성 JAR가 새 레이어에 통째로 복제되어 이미지 크기가 불필요하게 커집니다.

```dockerfile
# syntax=docker/dockerfile:1

# 1단계: Gradle 빌드 및 Layered JAR 추출
FROM eclipse-temurin:21-jdk AS builder
WORKDIR /workspace

COPY gradlew settings.gradle.kts build.gradle.kts ./
COPY gradle ./gradle
RUN --mount=type=cache,target=/root/.gradle/caches \
    --mount=type=cache,target=/root/.gradle/wrapper \
    ./gradlew dependencies --no-daemon

COPY src ./src
RUN --mount=type=cache,target=/root/.gradle/caches \
    --mount=type=cache,target=/root/.gradle/wrapper \
    ./gradlew bootJar --no-daemon -x test

RUN java -Djarmode=tools -jar build/libs/*.jar extract --layers --launcher --destination extracted

# 2단계: 경량 JRE 런타임
FROM eclipse-temurin:21-jre-alpine AS runner
WORKDIR /app

RUN addgroup -g 10001 -S appgroup && adduser -u 10001 -S appuser -G appgroup

COPY --from=builder --chown=10001:10001 /workspace/extracted/dependencies/ ./
COPY --from=builder --chown=10001:10001 /workspace/extracted/spring-boot-loader/ ./
COPY --from=builder --chown=10001:10001 /workspace/extracted/snapshot-dependencies/ ./
COPY --from=builder --chown=10001:10001 /workspace/extracted/application/ ./

USER 10001:10001
EXPOSE 8080

ENTRYPOINT ["java", "-XX:MaxRAMPercentage=75.0", "org.springframework.boot.loader.launch.JarLauncher"]
```

> 주의: 두 가지 실수가 프로덕션 빌드에서 반복됩니다. 첫째, Spring Boot 3.2 이상부터 `JarLauncher` 패키지 경로가 `org.springframework.boot.loader.JarLauncher`에서 **`org.springframework.boot.loader.launch.JarLauncher`**로 바뀌었으므로 구형 경로를 쓰면 기동 직후 `ClassNotFoundException`이 발생합니다. 둘째, `build.gradle.kts`에서 `plain` JAR 생성을 끄지 않으면 `build/libs/*.jar` 글롭이 실행 JAR와 `*-plain.jar` 두 파일에 동시에 매칭되어 `jarmode=tools` 추출 단계가 실패합니다.
{: .prompt-warning }

## 베이스 이미지 선택 기준과 멀티스테이지 빌드를 쓰지 말아야 하는 경우

런타임 베이스 이미지는 크기만 보고 고르면 안 됩니다. 애플리케이션이 호출하는 네이티브 라이브러리와 운영 디버깅 방식을 기준으로 선택합니다.

| 베이스 이미지 | 장점 | 주의할 한계 | 적합한 상황 |
| :--- | :--- | :--- | :--- |
| `eclipse-temurin:21-jre-alpine` | 용량이 가장 작고 빌드·전송이 빠름 | `musl libc` 기반(일부 네이티브 라이브러리·DNS 동작 차이) | 일반 REST API, 마이크로서비스 |
| `eclipse-temurin:21-jre-noble` (Debian/Ubuntu) | `glibc` 호환성 100%, 디버깅 도구 풍부 | Alpine 대비 이미지 크기 증가 | JNI·네이티브 라이브러리 의존 앱 |
| `gcr.io/distroless/java21-debian12` | 셸·패키지 매니저 제거로 CVE 최소화 | 컨테이너 내부 `sh` 진입 불가(`kubectl debug` 필요) | 보안 컴플라이언스가 엄격한 프로덕션 |

또한 모든 Spring Boot 프로젝트가 직접 멀티스테이지 Dockerfile을 유지해야 하는 것은 아닙니다. 다음 상황에서는 멀티스테이지 Dockerfile보다 다른 패키징 방식을 검토하는 편이 낫습니다.

- **CI 파이프라인에서 이미 서명·검증된 JAR를 별도 단계로 빌드하는 경우**: CI 잡에서 테스트·정적 분석·`bootJar`까지 끝내고 아티팩트를 넘긴다면, 컨테이너 빌드 단계에서 다시 Gradle을 돌릴 필요 없이 아티팩트만 추출·복사하는 경량 Dockerfile이 빌드 시간을 줄여 줍니다.
- **조직 전체의 베이스 이미지와 보안 패치를 표준화해야 하는 경우**: 서비스마다 Dockerfile을 따로 관리하면 JRE 버전과 레이어 규칙이 제각각 벌어집니다. 이럴 때는 Cloud Native Buildpacks(`./gradlew bootBuildImage`)나 Google Jib처럼 Dockerfile 없이 계층화된 이미지를 생성하는 도구가 유지보수 부담이 적습니다.

Gradle 의존성 다운로드 시간까지 줄이려면 [Docker BuildKit 캐시 마운트를 활용한 Gradle 빌드 속도 개선](/posts/docker-buildkit-cache-mount-gradle/)의 캐시 마운트 전략을 함께 적용합니다. Non-root `USER`와 `COPY --chown`의 레이어 크기 차이는 [Docker 컨테이너 Non-root 사용자 격리와 Trivy 보안 스캔 적용](/posts/docker-security-non-root-trivy/)에서 실측으로 확인할 수 있습니다.

## 실무 적용 시 점검 항목

프로덕션 이미지를 배포하기 전 아래 네 가지를 확인합니다.

- [ ] `.dockerignore`에 `.git`, `build/`, `.gradle/`, `.idea/`를 제외해 불필요한 컨텍스트 전송과 캐시 무효화를 막았는가?
- [ ] `build.gradle.kts`에 `tasks.named<Jar>("jar") { enabled = false }`를 설정해 `build/libs/`에 실행 불가 plain JAR가 섞이지 않도록 했는가?
- [ ] Alpine 이미지를 사용할 때 `tzdata` 누락으로 `TZ=Asia/Seoul`이 무시되거나 폰트 누락으로 PDF·이미지 렌더링이 깨지지 않는지 확인했는가?
- [ ] `ENTRYPOINT`가 Spring Boot 3.2+ 기준 `org.springframework.boot.loader.launch.JarLauncher` 경로와 exec form 배열을 사용하고 있는가?

## 참고 자료

{% linkpreview "https://docs.docker.com/build/building/multi-stage/" %}
{% linkpreview "https://docs.spring.io/spring-boot/reference/packaging/container-images/efficient-images.html" %}
{% linkpreview "https://hub.docker.com/_/eclipse-temurin" %}
