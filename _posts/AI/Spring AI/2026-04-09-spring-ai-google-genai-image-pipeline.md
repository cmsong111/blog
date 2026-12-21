---
title: "Google GenAI ImageModel을 활용한 이미지 생성 및 스토리지 저장 파이프라인"
description: Spring AI 2.0.1의 Google GenAI ImageModel을 연동하여 텍스트 프롬프트로부터 이미지를 생성하고, @Async 비동기 큐와 로컬/S3 파일 스토리지에 영구 저장하는 엔터프라이즈 파이프라인을 구축합니다.
date: 2026-04-09 12:00:00 +0900
tags: [spring-ai, gemini, multimodal, storage]
alt_url: /en/posts/spring-ai-google-genai-image-pipeline/
mermaid: true
image:
  path: /assets/images/2026-04-09/image-job-async-worker-test-pass.png
  alt: ImageModel 비동기 생성 및 스토리지 저장 파이프라인 테스트 통과 콘솔
---

> 텍스트 프롬프트로 이미지를 생성하는 API는 요청당 보통 5~15초 이상 걸립니다. 이를 일반 동기 HTTP 엔드포인트로 처리하면 서블릿 스레드가 고갈되고 클라이언트 타임아웃이 연쇄적으로 발생합니다. 본 글에서는 Spring AI 2.0.1의 `ImageModel`과 `GoogleGenAiImageOptions`에 `202 Accepted` 비동기 작업 큐(`@Async`)와 날짜별 파일 스토리지 추상화를 결합한 이미지 생성 파이프라인을 정리합니다.

> 본 문서는 Spring Boot 4.1.1, Spring AI 2.0.1, Kotlin 2.3.21, `gemini-2.5-flash-image` 환경을 기준으로 작성되었습니다.
{: .prompt-info }

---

## 동기 블로킹 호출의 한계와 비동기 작업 큐 설계

이미지 생성 모델은 복잡한 확산(Diffusion) 연산을 거치기 때문에 텍스트 채팅보다 응답 지연이 훨씬 길고 편차도 큽니다. 이를 동기 HTTP 요청(`POST /api/images/generate`)으로 직접 처리하면 프로덕션 환경에서 두 가지 장애가 바로 나타납니다.

1. **톰캣 서블릿 스레드 풀 고갈(Starvation)**: 요청 하나가 10초 이상 서블릿 스레드를 점유하면, 동시 요청이 조금만 몰려도 로그인이나 조회처럼 빠르게 끝나야 할 다른 API까지 대기열에 묶입니다.
2. **클라이언트·게이트웨이 타임아웃과 중복 과금**: 모바일 앱, 브라우저, 리버스 프록시(Nginx, ALB, Cloudflare)는 보통 10~30초 수준의 읽기 타임아웃을 둡니다. 연결이 끊어지면 클라이언트가 자동 재시도를 보내면서 같은 프롬프트로 이미지 생성 비용이 중복 청구됩니다.

이 문제를 해결하려면 요청 접수와 실제 모델 호출을 분리해야 합니다. 컨트롤러는 DB에 `PENDING` 상태의 작업을 저장하고 즉시 `202 Accepted`를 반환하며, 백그라운드 `@Async` 워커가 Gemini를 호출해 Base64 바이트를 디코딩한 뒤 스토리지에 저장하고 상태를 `COMPLETED`로 전이합니다.

```mermaid
flowchart TD
    Submit["POST /api/images/jobs"] --> Pending["PENDING 저장 후 202 Accepted 반환"]
    Pending --> Worker["@Async ImageJobWorker (PROCESSING)"]
    Worker --> Model["GoogleGenAiImageModel (Base64 수신)"]
    Model --> Storage["Local/S3 ImageStorage 저장"]
    Storage --> Done["COMPLETED 전이 및 /download 제공"]
```

### 이미지 생성 실행 방식 비교: 동기 vs `@Async` vs 외부 메시지 브로커

트래픽 규모와 장애 복구 요구사항에 따라 비동기 실행 방식의 선택 기준이 달라집니다.

| 실행 방식 | 서블릿 스레드 영향 | 프로세스 재시작 시 복구 | 운영 복잡도 | 적합한 상황 |
| :--- | :--- | :--- | :--- | :--- |
| 동기 HTTP 호출 | 높음 (5~15초 블로킹) | 불가 | 가장 낮음 | 내부 관리 도구, 단일 사용자 프로토타입 |
| Spring `@Async` + DB 작업 테이블 | 낮음 (즉시 `202` 반환) | 부분적 (처리 중 작업 복구 배치 필요) | 낮음 | 중소 규모 트래픽, 소수 인스턴스 |
| 외부 큐 (Kafka / SQS / Redis Streams) | 낮음 | 높음 (영속 재시도 및 DLQ 지원) | 높음 | 대규모 트래픽, 엄격한 재시도 SLA, 다중 워커 확장 |

**언제 `@Async`만으로 충분하지 않은가**: 오토스케일링으로 파드(Pod)가 수시로 종료되거나 JVM 장애 이후에도 생성 요청을 단 한 건도 유실하지 않고 자동 재시도해야 한다면 프로세스 내부 `@Async` 스레드 풀만으로는 부족합니다. 이 경우 `ImageGenerationService`와 `ImageStorage` 인터페이스는 그대로 유지한 채 작업 트리거만 SQS, Kafka, 혹은 Transactional Outbox 폴러로 옮겨야 합니다.

---

## 프로젝트 환경 및 의존성 설정

본 실습 코드는 [spring-ai-examples (image-generation)](https://github.com/cmsong111/spring-ai-examples/tree/master/image-generation) 모듈을 기반으로 합니다.

### `build.gradle.kts`

작업 상태 저장을 위해 `spring-boot-starter-data-jpa`와 H2 데이터베이스를 추가하고, 이미지 모델 연동을 위해 `spring-ai-starter-model-google-genai`를 선언합니다.

```kotlin
plugins {
    kotlin("jvm") version "2.3.21"
    kotlin("plugin.spring") version "2.3.21"
    id("org.springframework.boot") version "4.1.1"
    id("io.spring.dependency-management") version "1.1.7"
}

dependencies {
    implementation("org.springframework.boot:spring-boot-starter-web")
    implementation("org.springframework.boot:spring-boot-starter-data-jpa")
    implementation("org.springframework.ai:spring-ai-starter-model-google-genai")
    runtimeOnly("com.h2database:h2")

    testImplementation("org.springframework.boot:spring-boot-starter-test")
    testImplementation("org.jetbrains.kotlin:kotlin-test-junit5")
}
```

### `application.yaml` 설정

`gemini-2.5-flash-image` 모델과 기본 가로세로 비율(`aspect-ratio: "1:1"`), 로컬 파일 저장 기준 디렉터리를 지정합니다.

```yaml
server:
  port: 8085

spring:
  application:
    name: image-generation
  ai:
    google:
      genai:
        api-key: ${SPRING_AI_GOOGLE_GENAI_API_KEY}
        image:
          model: gemini-2.5-flash-image
          aspect-ratio: "1:1"
  datasource:
    url: jdbc:h2:mem:image-generation
  jpa:
    hibernate:
      ddl-auto: create-drop

image:
  storage:
    local:
      base-dir: ./generated-images
```

> `person-generation` 옵션(인물 생성 허용/차단 정책)은 Google Cloud Vertex AI 모드에서만 지원됩니다. 일반 Google AI Studio API 키 모드에서 해당 옵션을 설정하면 `IllegalArgumentException`이 발생하므로 생략해야 합니다.
{: .prompt-tip }

---

## `ImageModel` 연동 및 Base64 디코딩

Google GenAI의 이미지 모델은 생성된 바이너리를 Base64 문자열(`b64Json`)로 반환합니다. `ImageGenerationService`는 요청별 `GoogleGenAiImageOptions`를 조립해 `ImageModel`을 호출하고, `GoogleGenAiImageGenerationMetadata`에서 MIME 타입을 꺼낸 뒤 바이트 배열로 디코딩합니다.

```kotlin
package io.github.cmsong111.image_generation.service

import io.github.cmsong111.image_generation.dto.GeneratedImage
import io.github.cmsong111.image_generation.dto.ImageGenerationRequest
import org.springframework.ai.google.genai.image.GoogleGenAiImageGenerationMetadata
import org.springframework.ai.google.genai.image.GoogleGenAiImageOptions
import org.springframework.ai.image.ImageModel
import org.springframework.ai.image.ImagePrompt
import org.springframework.stereotype.Service
import java.util.Base64

@Service
class ImageGenerationService(
    private val imageModel: ImageModel,
) {

    fun generate(request: ImageGenerationRequest): GeneratedImage {
        val options = GoogleGenAiImageOptions.builder()
            .aspectRatio(request.aspectRatio)
            .imageSize(request.imageSize)
            .build()

        val response = imageModel.call(ImagePrompt(request.prompt, options))
        val modelText = response.metadata.get<String>("text")

        val generation = response.results.firstOrNull { it.output.b64Json != null }
            ?: throw ImageGenerationException("이미지가 생성되지 않았습니다: ${modelText ?: "응답 없음"}")

        val mimeType = (generation.metadata as? GoogleGenAiImageGenerationMetadata)?.mimeType 
            ?: "image/png"

        return GeneratedImage(
            bytes = Base64.getDecoder().decode(generation.output.b64Json),
            mimeType = mimeType,
            modelText = modelText,
        )
    }
}
```

여기서 `response.metadata.get<String>("text")`를 함께 읽어 두는 것이 실무 디버깅에 매우 유용합니다. 모델이 정책 위반이나 모호한 프롬프트 때문에 이미지를 생성하지 않고 텍스트 안내만 돌려보낼 때, 이 필드를 예외 메시지와 작업 실패 사유에 기록해 두면 원인 파악이 훨씬 빠릅니다.

---

## 영구 저장소와 `@Async` 비동기 워커 파이프라인

생성된 이미지를 DB BLOB 컬럼에 직접 넣으면 백업 크기와 커넥션 점유 시간이 빠르게 커집니다. 대신 `ImageStorage` 인터페이스로 저장 계층을 추상화해 두고, 개발 환경에서는 날짜별 로컬 디렉터리 구현체를, 운영 환경에서는 오브젝트 스토리지 구현체를 교체할 수 있게 구성합니다.

### 저장 및 전달 방식 선택 기준

| 저장·전달 방식 | 다중 파드 공유 | 백엔드 대역폭 부담 | 권장 환경 |
| :--- | :--- | :--- | :--- |
| 로컬 파일시스템 + MVC 스트리밍 | 불가 (단일 노드 전용) | 높음 (앱 서버가 바이너리 중계) | 로컬 개발, 단일 서버 사내 도구 |
| S3/GCS + Presigned URL | 가능 | 낮음 (클라이언트가 스토리지 직접 다운로드) | 다중 인스턴스 운영 환경 |
| S3/GCS + CDN (CloudFront 등) | 가능 | 최소 (엣지 캐싱) | 공개 썸네일·반복 조회 트래픽 |

### 1. 날짜별 로컬 파일 스토리지 컴포넌트

`YYYY-MM-DD/<uuid>.<ext>` 구조로 파일을 분산하면 단일 디렉터리에 수십만 개 파일이 쌓여 파일시스템 성능이 떨어지는 문제를 피할 수 있고, 보관 주기(Retention)가 지난 날짜 폴더를 배치로 정리하기도 쉽습니다.

```kotlin
package io.github.cmsong111.image_generation.storage

import org.springframework.beans.factory.annotation.Value
import org.springframework.stereotype.Component
import java.nio.file.Files
import java.nio.file.Path
import java.time.LocalDate

@Component
class LocalFileSystemImageStorage(
    @Value("\${image.storage.local.base-dir}") baseDir: String
) : ImageStorage {
    private val root: Path = Path.of(baseDir).toAbsolutePath().normalize()

    override fun store(bytes: ByteArray, extension: String): String {
        val today = LocalDate.now().toString()
        val dir = root.resolve(today)
        Files.createDirectories(dir)

        val filename = "${java.util.UUID.randomUUID()}.$extension"
        val target = dir.resolve(filename)
        Files.write(target, bytes)

        return "$today/$filename"
    }

    override fun load(storedPath: String): ByteArray {
        return Files.readAllBytes(root.resolve(storedPath))
    }
}
```

### 2. 전용 스레드 풀을 사용하는 비동기 워커 (`@Async`)

워커 메서드에는 `@Async("imageJobExecutor")`처럼 전용 실행기 이름을 명시해, 느린 이미지 생성 작업이 스프링의 기본 `applicationTaskExecutor`를 점유하지 않도록 격리합니다. 작업 상태는 `PENDING` → `PROCESSING` → `COMPLETED`(또는 `FAILED`) 순서로 기록해 클라이언트의 상태 폴링이 멱등하게 동작하도록 만듭니다.

```kotlin
@Component
class ImageJobWorker(
    private val imageGenerationService: ImageGenerationService,
    private val imageStorage: ImageStorage,
    private val jobRepository: ImageJobRepository,
) {
    private val log = LoggerFactory.getLogger(javaClass)

    @Async("imageJobExecutor")
    fun process(jobId: String) {
        val job = jobRepository.findById(jobId).orElse(null) ?: return
        job.markProcessing()
        jobRepository.save(job)

        try {
            val generated = imageGenerationService.generate(
                ImageGenerationRequest(prompt = job.prompt, aspectRatio = job.aspectRatio)
            )
            val extension = if (generated.mimeType.contains("jpeg")) "jpg" else "png"
            val storedPath = imageStorage.store(generated.bytes, extension)

            job.markCompleted(storedPath, generated.mimeType, generated.modelText)
            jobRepository.save(job)
            log.info("Image job {} completed: {}", jobId, storedPath)
        } catch (ex: Exception) {
            log.error("Image job {} failed", jobId, ex)
            job.markFailed(ex.message ?: "알 수 없는 오류")
            jobRepository.save(job)
        }
    }
}
```

---

## 동작 검증 및 엔드투엔드 테스트 결과

`@MockitoBean`으로 `ImageModel`을 대체한 `ImageJobFlowTests`에서 비동기 작업의 상태 전이(`PENDING` → `PROCESSING` → `COMPLETED`)와 실제 파일 저장 결과를 검증합니다.

```kotlin
@SpringBootTest(properties = ["image.storage.local.base-dir=build/test-generated-images"])
class ImageJobFlowTests {

    @MockitoBean
    private lateinit var imageModel: ImageModel

    @Autowired
    private lateinit var imageJobService: ImageJobService

    @Test
    fun `작업 접수 후 비동기로 이미지를 생성하고 저장한다`() {
        val submitted = imageJobService.submit(ImageGenerationRequest(prompt = "썸네일"))
        assertThat(submitted.status).isEqualTo(ImageJobStatus.PENDING)

        val completed = awaitTerminalState(submitted.id)
        assertThat(completed.status).isEqualTo(ImageJobStatus.COMPLETED)
        assertThat(completed.mimeType).isEqualTo("image/png")
    }
}
```

### 테스트 실행 콘솔

![ImageJob 비동기 워커 테스트 통과 콘솔](/assets/images/2026-04-09/image-job-async-worker-test-pass.png)
_그림 1. JUnit 5 테스트 통과 콘솔: 백그라운드 워커에서 이미지를 생성하고 스토리지에 영구 저장한 결과._

### cURL 비동기 작업 및 상태 폴링

클라이언트는 `POST /api/images/jobs` 호출 직후 `202 Accepted`와 작업 ID를 받고, `GET /api/images/jobs/{id}`를 폴링해 상태가 `COMPLETED`가 되면 다운로드 URL을 얻습니다.

![cURL 이미지 작업 폴링 콘솔](/assets/images/2026-04-09/image-generation-job-status-flow.png)
_그림 2. REST 엔드포인트 폴링 흐름: `202 Accepted` 접수 후 `COMPLETED` 상태로 전이되는 응답 확인._

### 생성 이미지 웹 브라우저 프리뷰

다운로드 URL(`/api/images/jobs/{id}/download`)을 브라우저에서 열면 로컬 스토리지에 저장된 16:9 비율의 `image/png` 바이너리가 그대로 스트리밍됩니다.

![생성 이미지 브라우저 뷰어 프리뷰](/assets/images/2026-04-09/generated-image-storage-browser-preview.png)
_그림 3. 웹 브라우저 이미지 프리뷰: 프롬프트에 맞춰 16:9 비율로 생성해 로컬 파일 시스템에 저장한 결과._

---

## 운영 함정과 마무리 체크리스트

이 파이프라인을 실제 운영 환경에 올리기 전에는 다음 네 가지 함정을 반드시 보완해야 합니다.

> **`@Transactional` 내부에서 `@Async`를 바로 호출하는 레이스 컨디션**: `ImageJobService.submit()`이 트랜잭션 안에서 `PENDING` 레코드를 저장하고 커밋 전에 `worker.process(jobId)`를 호출하면, 비동기 워커 스레드가 아직 커밋되지 않은 행을 조회해 `null`을 받고 조용히 종료될 수 있습니다. 워커 호출은 반드시 `TransactionSynchronization.afterCommit` 콜백이나 `@TransactionalEventListener(phase = AFTER_COMMIT)` 이후에 실행해야 합니다.
{: .prompt-warning }

- **`load(storedPath)` 경로 탐색(Path Traversal) 방어**: 외부에서 경로 문자열이 유입될 가능성을 차단하기 위해 `root.resolve(storedPath).normalize()`가 `root`로 시작하는지(`resolved.startsWith(root)`) 항상 검증해야 합니다.
- **`imageJobExecutor` 풀·큐 상한 설정**: 큐 크기를 무제한(`Integer.MAX_VALUE`)으로 두면 트래픽 급증 시 Base64 버퍼와 작업 객체가 힙에 쌓여 OOM으로 이어집니다. `corePoolSize`, `maxPoolSize`, `queueCapacity`를 명시하고 초과 요청은 `AbortPolicy`로 거절해 `429 Too Many Requests`를 반환하는 편이 안전합니다.
- **멀티 파드 환경에서는 오브젝트 스토리지로 전환**: 로컬 디스크는 파드 간 공유되지 않으므로 운영에서는 S3/GCS 구현체로 교체하고 짧은 만료 시간의 Presigned URL을 발급해 웹 서버 대역폭 부담을 제거합니다. 반대로 사용자가 업로드한 이미지나 음성을 Gemini로 분석하는 파이프라인이 필요하다면 [Gemini 비전 및 오디오 멀티모달 영수증·회의록 파싱](/posts/spring-ai-gemini-multimodal-vision-audio/)을 참고할 수 있습니다.

### 배포 전 점검 체크리스트

- [ ] `imageJobExecutor`에 상한이 명시된 전용 `ThreadPoolTaskExecutor`와 거절 정책을 설정했는가?
- [ ] `PENDING` 작업 레코드의 DB 트랜잭션 커밋 이후(`AFTER_COMMIT`)에만 비동기 워커를 실행하도록 분리했는가?
- [ ] Google AI Studio API 키 모드에서 `person-generation` 옵션을 제외했는가?
- [ ] 저장소 경로 검증(`startsWith(root)`)을 추가하거나 다중 파드 환경에 맞게 S3/GCS + Presigned URL로 전환했는가?

### 참고 자료

{% linkpreview "https://docs.spring.io/spring-ai/reference/api/imageclient.html" %}
{% linkpreview "https://ai.google.dev/gemini-api/docs/image-generation" %}

> 본 포스트의 전체 실습 코드는 [GitHub 저장소 (cmsong111/spring-ai-examples/image-generation)](https://github.com/cmsong111/spring-ai-examples/tree/master/image-generation)에서 확인하실 수 있습니다.
