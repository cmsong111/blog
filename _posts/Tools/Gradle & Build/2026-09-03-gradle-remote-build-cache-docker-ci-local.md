---
title: "Docker로 Gradle Remote Build Cache 서버 구축해 CI와 로컬 빌드 시간 줄이기"
description: "공식 gradle/build-cache-node Docker 이미지로 원격 빌드 캐시를 구성하고, CI 쓰기·로컬 읽기 권한 분리와 FROM-CACHE 실측 결과를 정리합니다."
date: 2026-09-03 10:00:00 +0900
tags: [gradle, docker, caching, ci-cd, performance]
alt_url: /en/posts/gradle-remote-build-cache-docker-ci-local/
mermaid: true
---

> CI가 이미 컴파일하고 테스트한 커밋을 개발자 로컬에서 매번 처음부터 다시 빌드하면 멀티모듈 프로젝트일수록 대기 시간이 빠르게 늘어납니다. 공식 `gradle/build-cache-node:21.2.2` 컨테이너에 CI 쓰기(`isPush = true`)와 로컬 읽기(`isPush = false`) 권한을 분리해 적용하고, 별도 작업 디렉토리와 빈 로컬 캐시 환경에서 `FROM-CACHE` 복원과 빌드 시간 단축을 검증한 과정을 정리합니다.

> 본 글의 설정과 측정 결과는 Gradle 9.9.2, OpenJDK 21.0.12.1 LTS, Docker 29.9.3, `gradle/build-cache-node:21.2.2` 환경의 5개 모듈 Java 프로젝트에서 직접 실행해 확인했습니다.
{: .prompt-info }

## 원격 빌드 캐시가 필요한 배경과 동작 원리

Gradle의 기본 로컬 빌드 캐시(`$GRADLE_USER_HOME/caches/build-cache-1`)는 한 장비 안에서 브랜치를 오갈 때 유용하지만, 다른 개발자의 PC나 임시 CI 러너와는 산출물을 공유하지 못합니다. 새로운 브랜치를 체크아웃하거나 `clean` 후 빌드를 실행하면, 방금 CI에서 통과한 동일한 코드도 로컬에서 다시 컴파일하고 테스트해야 합니다.

Gradle Build Cache는 각 `@CacheableTask`(예: `compileJava`, `compileTestJava`, `test`) 실행 직전에 **태스크 클래스, 클래스패스, 입력 파일의 정규화된 내용과 상대 경로, 컴파일러·JVM 옵션**을 해시해 32자리 16진수 캐시 키를 계산합니다. 원격 HTTP 빌드 캐시가 활성화되면 Gradle은 다음 순서로 산출물을 찾습니다.

```mermaid
flowchart TD
    CI["CI 러너 (ci-writer)"] -->|"PUT /cache/<key> (isPush=true)"| NODE["Build Cache Node (Docker)"]
    NODE -->|"config.yaml 권한 검증"| STORE["원격 캐시 스토리지"]
    DEV["개발자 로컬 (dev-reader)"] -->|"GET /cache/<key> (isPush=false)"| NODE
    NODE -->|"캐시 히트 시 tar.gz 복원"| LOCAL["로컬 캐시 & FROM-CACHE"]
```

핵심은 **경로 재배치성(relocatability)**입니다. 입력 파일이 절대 경로가 아니라 상대 경로로 정규화되어 해시되므로, CI의 작업 디렉토리와 개발자 PC의 작업 디렉토리 경로가 달라도 동일한 캐시 키가 생성됩니다. 원격 노드에서 산출물을 내려받으면 로컬 빌드 캐시에도 함께 저장되므로 이후 반복 빌드에서는 네트워크 요청조차 생략됩니다.

### 캐시 전략별 비교와 도입하지 말아야 할 상황

| 구분 | 로컬 빌드 캐시 | Self-hosted Remote Cache (Docker) | Gradle Develocity (상용) |
| :--- | :--- | :--- | :--- |
| **공유 범위** | 단일 장비 내부 | 사내 CI 러너 + 전체 개발자 | 멀티 리전·대규모 조직 |
| **인프라 비용** | 없음 | 사내 VM/컨테이너 1대 + 디스크 | 라이선스 비용 발생 |
| **권한 제어** | 파일시스템 권한 | `config.yaml` 기반 계정별 `read`/`readwrite` | SSO·세부 RBAC·복제 노드 |
| **분석 기능** | 로컬 `--info` 로그 | 기본 웹 UI(히트율·용량) | Build Scan 기반 캐시 미스 원인 추적 |

원격 빌드 캐시가 항상 이득을 주는 것은 아닙니다. 다음 조건에 해당한다면 도입을 보류하거나 대상 태스크를 좁혀야 합니다.

- **네트워크 대역폭이 좁고 산출물이 비대한 경우**: 수백 MB짜리 패키징 아티팩트를 VPN 너머로 내려받는 시간이 로컬 재실행 시간보다 길어지면 오히려 빌드가 느려집니다.
- **비결정적 입력이 정리되지 않은 빌드**: 컴파일·테스트 입력에 현재 시각, 절대 경로, 환경별 랜덤 값이 섞여 있으면 캐시 히트율이 떨어지고 원격 조회·업로드 오버헤드만 남습니다.

## Docker로 Build Cache Node 서버 구성하기

사내 서버에 원격 캐시를 띄우는 가장 단순한 방법은 공식 `gradle/build-cache-node` 이미지를 Docker Compose로 실행하는 것입니다. 단, `config.yaml` 없이 컨테이너를 그대로 띄우면 다음과 같은 경고와 함께 모든 캐시 요청이 차단됩니다.

```text
WARNING: This build cache is unusable as a build cache due to its access control settings - anonymous access is disabled and no users are defined.
```

따라서 실행 전에 `cache-data/conf/config.yaml`을 준비해 익명 접근을 차단(`anonymousLevel: none`)하고, CI용 쓰기 계정(`ci-writer`)과 개발자용 읽기 계정(`dev-reader`)을 분리해야 합니다. 비밀번호 해시는 이미지 내장 `hash` 서브커맨드로 생성하며, **최소 8자 이상에 숫자와 특수문자를 각각 1개 이상 포함**해야 통과합니다.

```bash
printf '%s' "$CI_CACHE_PASSWORD" \
  | docker run -i --rm --platform linux/amd64 gradle/build-cache-node:21.2.2 hash -p -
```

생성한 솔트 해시를 `config.yaml`에 넣습니다. `hash -p -` 출력에는 이미 큰따옴표가 포함되어 있으므로 따옴표를 중복으로 감싸지 않도록 주의합니다. `gradle/build-cache-node:21.2.2`는 `version: 5` 스키마를 요구하며, 존재하지 않는 버전이나 잘못된 키를 넣으면 컨테이너 기동 시 스키마 검증 오류로 즉시 종료됩니다.

```yaml
# cache-data/conf/config.yaml
version: 5
cache:
  accessControl:
    anonymousLevel: none
    users:
      ci-writer:
        password: <build-cache-node hash -p - 출력 그대로 입력>
        level: readwrite
      dev-reader:
        password: <build-cache-node hash -p - 출력 그대로 입력>
        level: read
```

이제 `docker-compose.yml`로 캐시 노드를 기동합니다. 공식 이미지가 `linux/amd64` 단일 아키텍처로 배포되므로 Apple Silicon 등 ARM64 환경에서 테스트할 때는 `platform: linux/amd64`를 명시합니다.

```yaml
# docker-compose.yml
services:
  build-cache-node:
    image: gradle/build-cache-node:21.2.2
    platform: linux/amd64
    container_name: gradle-build-cache-node
    command:
      - start
      - --data-dir=/data
      - --port=5071
    ports:
      - "15071:5071"
    volumes:
      - ./cache-data:/data
    restart: unless-stopped
```

컨테이너를 띄운 뒤 `curl`로 권한 분리가 의도대로 동작하는지 먼저 확인합니다. `/cache/<key>` 경로는 **32자리 16진수 MD5 키 형식**이 아니면 `HTTP 400`을 반환하므로, 테스트 키도 32자리 16진수로 요청해야 합니다.

```bash
KEY="0123456789abcdef0123456789abcdef"

# 1) 익명 요청 차단 확인 -> HTTP 403
curl -s -o /dev/null -w "%{http_code}\n" "http://localhost:15071/cache/$KEY"

# 2) 읽기 전용 계정의 PUT 차단 확인 -> HTTP 403
curl -s -o /dev/null -w "%{http_code}\n" -u "dev-reader:$DEV_CACHE_PASSWORD" \
  -X PUT -d "probe" "http://localhost:15071/cache/$KEY"

# 3) CI 계정의 PUT 허용 및 개발자 계정의 GET 허용 확인 -> 모두 HTTP 200
curl -s -o /dev/null -w "%{http_code}\n" -u "ci-writer:$CI_CACHE_PASSWORD" \
  -X PUT -d "probe" "http://localhost:15071/cache/$KEY"
curl -s -o /dev/null -w "%{http_code}\n" -u "dev-reader:$DEV_CACHE_PASSWORD" \
  "http://localhost:15071/cache/$KEY"
```

## CI와 개발자 로컬의 Gradle 설정 분리

개발자 로컬에서 `isPush = true`를 열어 두면 검증되지 않은 로컬 환경 차이나 실수로 수정한 빌드가 팀 전체 캐시를 오염시킬 수 있습니다. 실무에서는 **CI 파이프라인만 쓰기(`isPush = true`)를 수행하고, 개발자 로컬은 읽기 전용(`isPush = false`)으로 고정**하는 구성이 안전합니다.

먼저 `gradle.properties`에서 빌드 캐시와 병렬 실행을 켭니다.

```properties
# gradle.properties
org.gradle.caching=true
org.gradle.parallel=true
org.gradle.jvmargs=-Xmx2g -XX:MaxMetaspaceSize=512m
```

이어서 `settings.gradle.kts`에 원격 HTTP 빌드 캐시를 선언합니다. 자격 증명과 URL은 소스 코드에 하드코딩하지 않고 환경 변수로 주입합니다. 여러 리포지토리에서 동일한 캐시·저장소 설정을 반복 관리하고 싶다면 [Gradle Settings Plugin으로 사내 설정을 통합하는 방식](/posts/gradle-settings-plugin-and-publishable-conventions/)으로 끌어올려 재사용할 수 있습니다.

```kotlin
// settings.gradle.kts
import java.net.URI

rootProject.name = "commerce-platform"

include(
    "core-domain",
    "pricing-engine",
    "inventory-service",
    "order-service",
    "billing-service",
)

val isCi = System.getenv("CI").equals("true", ignoreCase = true)
val isPushEnabled = isCi || System.getenv("GRADLE_CACHE_PUSH").equals("true", ignoreCase = true)
val remoteCacheUrl = System.getenv("GRADLE_REMOTE_CACHE_URL") ?: "http://localhost:15071/cache/"
val cacheUser = System.getenv("GRADLE_CACHE_USER")
val cachePassword = System.getenv("GRADLE_CACHE_PASSWORD")

buildCache {
    local {
        isEnabled = true
    }
    remote<HttpBuildCache> {
        url = URI.create(remoteCacheUrl)
        // 로컬 Docker HTTP 테스트 전용. 운영 환경에서는 HTTPS 사용 권장
        isAllowInsecureProtocol = remoteCacheUrl.startsWith("http://")
        isPush = isPushEnabled
        if (!cacheUser.isNullOrBlank() && !cachePassword.isNullOrBlank()) {
            credentials {
                username = cacheUser
                password = cachePassword
            }
        }
    }
}
```

서버 측에 `dev-reader: read` 권한을 걸어 두면 이중 안전장치가 됩니다. 실제로 개발자 계정(`dev-reader`)에 `GRADLE_CACHE_PUSH=true`를 강제로 켜고 빌드를 돌려보면 원격 저장 요청이 `403: Forbidden`으로 거절되며, Gradle은 원격 캐시만 비활성화한 채 로컬 빌드를 정상 완료합니다.

```text
Could not store entry 9f2769a60bdcf24e1e9eff98ef3b0982 in remote build cache: Storing entry at 'http://localhost:15071/cache/9f2769a60bdcf24e1e9eff98ef3b0982' response status 403: Forbidden
...
BUILD SUCCESSFUL in 3s
The remote build cache was disabled during the build due to errors.
```

## 실측 빌드 시간과 FROM-CACHE 검증 결과

실제 동작을 검증하기 위해 5개 모듈(`core-domain`, `pricing-engine`, `inventory-service`, `order-service`, `billing-service`)로 구성된 Java 21 + JUnit 5 프로젝트에서 CI와 개발자 환경을 완전히 분리해 측정했습니다. 의존성 다운로드 시간을 배제하기 위해 측정 전 양쪽 `GRADLE_USER_HOME`의 의존성을 워밍업했고, 개발자 로컬 측정은 **다른 프로젝트 디렉토리 사본**과 **매 회 로컬 `build-cache-1`을 삭제한 별도 `GRADLE_USER_HOME`**에서 수행했습니다.

```bash
# 1) CI 역할: 빈 원격 캐시에 첫 빌드 후 푸시
CI=true \
GRADLE_CACHE_USER=ci-writer \
GRADLE_CACHE_PASSWORD="$CI_CACHE_PASSWORD" \
./gradlew clean test --build-cache --no-daemon

# 2) 개발자 역할: 별도 디렉토리 + 로컬 빌드 캐시 비운 뒤 원격 풀
rm -rf "$DEV_GRADLE_USER_HOME/caches/build-cache-1"
GRADLE_CACHE_USER=dev-reader \
GRADLE_CACHE_PASSWORD="$DEV_CACHE_PASSWORD" \
./gradlew clean test --build-cache --no-daemon
```

CI 첫 빌드(`--no-daemon`)는 19개 태스크를 모두 실행하고 15개 캐시 엔트리(원격 노드 데이터 디렉토리 기준 `124K`)를 원격 노드에 업로드하며 **5.082초**가 걸렸습니다. 원격 캐시를 끈 베이스라인 중앙값(**4.037초**)보다 약 1초 느린데, 초기 캐시 조회 미스와 아티팩트 패킹·HTTP PUT 오버헤드가 반영된 결과입니다.

반면 이어진 개발자 빌드에서는 5개 모듈의 `compileJava`, `compileTestJava`, `test` **15개 태스크가 모두 `FROM-CACHE`로 복원**되었습니다. `--info` 로그에서도 로컬 캐시가 비어 있는 상태에서 `pull-only` 원격 HTTP 캐시로부터 각 태스크의 키를 내려받는 동작을 확인할 수 있습니다.

```text
Using remote HTTP build cache for the root build (pull-only, allowInsecureProtocol = true, allowUntrustedServer = false, authenticated = true, url = http://localhost:15071/cache/, useExpectContinue = false).
Loaded cache entry for task ':core-domain:compileJava' with cache key 8dfd15584f831449b31f6ead1418131a
...
> Task :core-domain:compileJava FROM-CACHE
> Task :pricing-engine:compileJava FROM-CACHE
> Task :inventory-service:compileJava FROM-CACHE
> Task :order-service:compileJava FROM-CACHE
> Task :billing-service:compileJava FROM-CACHE
...
> Task :billing-service:test FROM-CACHE

BUILD SUCCESSFUL in 2s
24 actionable tasks: 9 executed, 15 from cache
```

3회 반복 측정한 벽시계 시간 중앙값은 다음과 같습니다.

| 실행 조건 | 베이스라인 (`--no-build-cache`) | 원격 캐시 히트 (`FROM-CACHE`) | 단축률 | `FROM-CACHE` 태스크 |
| :--- | :---: | :---: | :---: | :---: |
| **`--no-daemon`** (3회 중앙값) | 4.037초 (3.973~4.229초) | **2.903초** (2.884~2.966초) | **-28.1%** | 15 / 24 |
| **Warm Daemon** (3회 중앙값) | 1.861초 (1.857~2.398초) | **0.868초** (0.486~1.065초) | **-53.4%** | 15 / 24 |

```mermaid
xychart-beta
    title "클린 빌드 중앙값 비교 (초, 낮을수록 빠름)"
    x-axis ["No-Daemon 기준", "No-Daemon 캐시", "Warm 기준", "Warm 캐시"]
    y-axis "초 (s)" 0 --> 5
    bar [4.037, 2.903, 1.861, 0.868]
```

`--no-daemon` 조건은 매번 Gradle JVM을 새로 띄우는 약 2.5초의 고정 비용이 포함되므로 단축률이 28.1%로 보이지만, 실제 개발자 로컬과 동일한 Warm Daemon 환경에서는 중앙값 기준 **53.4%**(3회차 기준 0.486초, 최대 73.8%)까지 줄어들었습니다.

## 부분 히트와 비결정적 입력으로 인한 캐시 미스

실무에서는 코드 전체가 동일한 경우보다 일부 모듈만 수정하거나 특정 설정 때문에 캐시가 깨지는 상황을 훨씬 자주 마주칩니다. 두 가지 대표 시나리오를 같은 환경에서 재현했습니다.

### 리프 모듈 1개 수정 시 부분 히트

가장 하단 모듈인 `billing-service`의 소스만 수정한 뒤 `clean test --build-cache --no-daemon`을 실행하면, 상위 4개 모듈의 12개 태스크(`compileJava`, `compileTestJava`, `test`)는 모두 원격 캐시에서 `FROM-CACHE`로 재사용되고 `billing-service`의 3개 태스크만 다시 실행됩니다(3.996초, 12 from cache / 12 executed). 반대로 `core-domain`처럼 모든 모듈이 의존하는 루트 모듈의 공개 API(ABI)를 바꾸면 하위 모듈 전체가 다시 컴파일·테스트됩니다.

### 비결정적 입력으로 인한 테스트 캐시 미스와 복구

원격 캐시를 도입했는데도 `:test` 태스크가 매번 `FROM-CACHE`가 아닌 일반 실행으로 떨어진다면, 태스크 입력에 실행마다 달라지는 값이 섞였을 가능성이 높습니다. `build.gradle.kts`의 `Test` 태스크에 현재 시각 시스템 프로퍼티를 주입해 같은 문제를 재현했습니다.

```kotlin
// build.gradle.kts (비결정적 입력 재현 예시)
tasks.withType<Test>().configureEach {
    if (providers.gradleProperty("breakCacheWithTimestamp").map(String::toBoolean).getOrElse(false)) {
        // 매 실행마다 다른 값이 태스크 입력 해시에 포함되어 캐시 미스 유발
        systemProperty("build.timestamp", java.time.Instant.now().toString())
    }
}
```

`-PbreakCacheWithTimestamp=true`를 켜고 실행하면 컴파일 10개 태스크는 `FROM-CACHE`를 유지하지만, **5개 `:test` 태스크가 전부 캐시 미스**로 재실행됩니다(3.891초, 10 from cache / 14 executed).

```text
> Task :core-domain:compileJava FROM-CACHE
> Task :billing-service:compileTestJava FROM-CACHE
> Task :order-service:test
> Task :inventory-service:test
> Task :billing-service:test
> Task :core-domain:test
> Task :pricing-engine:test

BUILD SUCCESSFUL in 3s
24 actionable tasks: 14 executed, 10 from cache
```

해당 플래그를 제거하자 다음 실행에서 곧바로 15개 태스크 전체가 `FROM-CACHE`로 복구되었습니다(2.875초). 실제 프로젝트에서도 `systemProperty`에 타임스탬프·Git 커밋 해시·로컬 절대 경로를 넣거나, 생성 파일에 빌드 시각 주석을 기록하는 습관이 캐시 히트율을 떨어뜨리는 가장 흔한 원인입니다.

## 운영 환경 적용 시 주의사항과 정리

이번 측정에는 몇 가지 전제와 한계가 있습니다.

> 운영 환경에 적용할 때는 로컬 Docker 테스트에서 사용한 `isAllowInsecureProtocol = true`를 제거하고, Nginx나 Kubernetes Ingress 앞단에서 TLS(HTTPS)를 종단한 뒤 기본값(`false`)을 유지해야 합니다. HTTP Basic Auth 자격 증명이 평문으로 전송되는 것을 막기 위한 필수 조치입니다.
{: .prompt-warning }

- **네트워크 환경 차이**: 본 측정은 로컬 루프백(`localhost:15071`) 기준입니다. 사내 LAN이나 원격 VPN 환경에서는 RTT와 대역폭에 따라 대용량 캐시 엔트리의 전송 시간이 달라지므로, 팀 네트워크에서 직접 체감 시간을 확인하는 편이 안전합니다.
- **아키텍처와 워크로드 규모**: `gradle/build-cache-node:21.2.2`는 `linux/amd64` 단일 이미지라 Apple Silicon 환경에서는 에뮬레이션 오버헤드가 포함되었습니다. 네이티브 `x86_64` Linux 서버와 수십 개 모듈 규모의 테스트 스위트에서는 체감 단축 폭이 더 크게 나타날 수 있습니다.
- **보안과 캐시 격리**: PR 브랜치의 신뢰할 수 없는 외부 기여 코드가 `ci-writer` 자격 증명으로 메인 캐시를 덮어쓰지 않도록, CI에서는 보호된 브랜치(예: `main`, `release/*`)에서만 `isPush = true`를 허용하는 정책이 안전합니다.

### 사내 도입 전 점검 체크리스트

- [ ] `config.yaml`에 `anonymousLevel: none`과 계정별 권한(`readwrite` / `read`)을 분리해 설정했는가?
- [ ] 리버스 프록시에서 HTTPS(TLS)를 종단하고 `settings.gradle.kts`의 `isAllowInsecureProtocol`을 기본값(`false`)으로 두었는가?
- [ ] CI의 보호된 브랜치에서만 `isPush = true`를 켜고, 개발자 로컬은 `isPush = false`로 고정했는가?
- [ ] 컴파일·테스트 태스크 입력에 현재 시각, 절대 경로, 환경별 랜덤 값이 섞여 있지 않은지 `--info` 로그로 확인했는가?
- [ ] 캐시 노드 볼륨의 디스크 용량 한도와 백업 불필요(재생성 가능 데이터) 정책을 정리했는가?

### 참고 자료

{% linkpreview "https://docs.gradle.org/current/userguide/build_cache.html" %}

{% linkpreview "https://docs.gradle.com/build-cache-node/" %}
