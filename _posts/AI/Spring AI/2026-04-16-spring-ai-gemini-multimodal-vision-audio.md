---
title: "Gemini 비전 및 오디오 멀티모달을 활용한 영수증 분석과 음성 회의록 요약"
description: Spring AI 2.0.1의 Media 추상화와 Google Gemini 네이티브 멀티모달을 결합하여, 별도의 OCR이나 STT 엔진 없이 영수증 이미지와 음성 회의 녹음 파일을 구조화된 DTO로 파싱하는 엔지니어링 파이프라인을 구축합니다.
date: 2026-04-16 12:00:00 +0900
tags: [spring-ai, gemini, multimodal, structured-output]
alt_url: /en/posts/spring-ai-gemini-multimodal-vision-audio/
mermaid: true
image:
  path: /assets/images/2026-04-16/multimodal-receipt-structured-output-pass.png
  alt: Spring AI Gemini 멀티모달 비전 및 오디오 처리 테스트 통과 콘솔
---

> 영수증 사진이나 회의 녹음 파일을 DB에 적재할 정형 데이터로 바꾸려면 과거에는 OCR이나 STT 엔진을 앞단에 두고 그 출력을 다시 LLM에 넘기는 다단계 파이프라인이 필요했습니다. 이 방식은 인프라 복잡도와 전처리 지연이 늘어나고 앞단 오차가 그대로 누적됩니다. 본 글에서는 Spring AI 2.0.1의 `Media` 추상화와 Google Gemini의 네이티브 멀티모달, 그리고 Structured Output을 결합해 단일 호출로 이미지와 오디오를 Kotlin DTO로 파싱하는 방법과 MIME 정규화·페이로드 제한 대응을 정리합니다.

> 본 문서는 Spring Boot 4.1.1, Spring AI 2.0.1, Kotlin 2.3.21, Jackson 3(`tools.jackson`), `gemini-3.5-flash-lite` 환경을 기준으로 작성되었습니다.
{: .prompt-info }

---

## 전용 OCR/STT 파이프라인과 네이티브 멀티모달 비교

전통적인 문서·음성 추출 파이프라인은 LLM이 입력을 보기 전에 이미지나 오디오를 먼저 평문 텍스트로 평탄화(Flatten)합니다. 영수증 이미지의 경우 품목명·수량·단가·합계가 가로 행으로 정렬된 시각적 레이아웃이 텍스트 변환 과정에서 무너지기 쉽고, 음성 녹음은 화자의 억양·강조·대화 전환 타이밍이 전사 텍스트에서 사라집니다. 앞단 OCR이나 STT에서 숫자나 고유명사를 한 번 잘못 인식하면 뒤단 LLM이 이를 복구할 근거가 없어 오류가 그대로 최종 JSON에 전파됩니다.

반면 Google Gemini의 네이티브 멀티모달 모델은 이미지와 오디오 바이너리를 직접 어텐션 입력으로 받아들이므로, `MediaFile`에서 MIME 타입만 정규화하면 단일 `generateContent` 호출로 구조화된 Kotlin DTO까지 바로 얻을 수 있습니다.

```mermaid
flowchart TD
    Upload["멀티파트 업로드 (영수증 이미지 / 회의 오디오)"] --> Normalize["MediaFile MIME 검증 및 정규화"]
    Normalize --> Media["Spring AI Media 첨부"]
    Media --> Gemini["Gemini 단일 호출 (generateContent)"]
    Gemini --> DTO["구조화된 Kotlin DTO (Receipt / MeetingMinutes)"]
```

### 전용 OCR/STT + LLM vs Gemini 네이티브 멀티모달 비교

| 비교 항목 | 전용 OCR / STT + LLM 조합 | Gemini 네이티브 멀티모달 |
| :--- | :--- | :--- |
| 인프라 구성 | 별도 OCR/STT 컨테이너 또는 클라우드 API 운영 | 단일 Gemini API 키로 통합 |
| 레이아웃·음성 뉘앙스 | 평문 변환 과정에서 손실 발생 | 모델 어텐션에 시각·음향 정보 직접 반영 |
| 오차 전파 | 앞단 인식 오류가 뒤단 LLM에 누적 | 단일 엔드투엔드 추출로 중간 손실 축소 |
| 초대용량 단가 | 자체 호스팅 대규모 처리 시 단가 유리 | 고해상도 이미지·장시간 오디오 누적 시 비용 증가 |
| 페이로드 크기 제한 | 스트리밍·청킹으로 유연하게 확장 | 인라인 요청 20MB 제한 (초과 시 File API 필요) |

**언제 인라인 네이티브 멀티모달을 쓰지 말아야 하는가**: 몇 시간짜리 회의 녹음이나 4K 고비트레이트 영상을 Spring MVC 멀티파트로 받아 인라인 전송하면 Gemini의 20MB 페이로드 한도를 넘기고 서블릿 힙 메모리만 소모합니다. 또한 월 수백만 분 규모의 음성에서 단어 단위 타임스탬프와 결정론적 과금이 최우선이라면 전용 스트리밍 STT 엔진을 앞단에 두는 편이 비용과 예측 가능성 모두에서 유리합니다.

---

## 프로젝트 설정 및 업로드 용량 제한

본 실습 코드는 [spring-ai-examples (multimodal)](https://github.com/cmsong111/spring-ai-examples/tree/master/multimodal) 모듈을 기반으로 합니다.

### `build.gradle.kts`

```kotlin
plugins {
    kotlin("jvm") version "2.3.21"
    kotlin("plugin.spring") version "2.3.21"
    id("org.springframework.boot") version "4.1.1"
    id("io.spring.dependency-management") version "1.1.7"
}

dependencies {
    implementation("org.springframework.boot:spring-boot-starter-web")
    implementation("org.springframework.ai:spring-ai-starter-model-google-genai")
    implementation("tools.jackson.module:jackson-module-kotlin")

    testImplementation("org.springframework.boot:spring-boot-starter-test")
    testImplementation("org.jetbrains.kotlin:kotlin-test-junit5")
}
```

### `application.yaml`

Gemini의 인라인(Base64) 요청 페이로드는 단일 요청당 20MB 이하로 제한됩니다. Base64 인코딩은 원본 바이너리 크기를 약 33% 늘리므로, 원본 파일이 15MB만 넘어가도 실제 전송 페이로드가 20MB 한계에 도달합니다. 서블릿 멀티파트 한도를 15MB로 먼저 잠가 두면 대용량 파일이 Gemini까지 왕복하기 전에 HTTP 경계에서 빠르게 차단할 수 있습니다.

```yaml
server:
  port: 8086

spring:
  application:
    name: multimodal
  servlet:
    multipart:
      # Gemini 인라인 데이터 요청 한도(20MB)를 고려해 업로드 용량을 15MB로 제한
      max-file-size: 15MB
      max-request-size: 15MB
  ai:
    google:
      genai:
        api-key: ${SPRING_AI_GOOGLE_GENAI_API_KEY:demo-key}
        chat:
          model: gemini-3.5-flash-lite
```

---

## Spring AI `Media` 추상화와 MIME 정규화

Spring AI는 `org.springframework.ai.content.Media`를 통해 멀티미디어 바이너리를 `UserMessage`에 직접 첨부할 수 있게 해 줍니다. 하지만 실무에서 브라우저, `curl`, 모바일 SDK가 올려 보내는 `Content-Type` 헤더는 OS와 클라이언트 구현에 따라 비표준 별칭으로 들어오는 경우가 잦습니다.

- MP3 오디오: `audio/mpeg` → Gemini 정규 규격: `audio/mp3`
- WAV 오디오: `audio/x-wav`, `audio/wave`, `audio/vnd.wave` → 정규 규격: `audio/wav`
- JPEG 이미지: `image/jpg` → 정규 규격: `image/jpeg`
- 일반 클라이언트: `application/octet-stream` → 파일 확장자 기반 추론 필요

이 별칭을 그대로 넘기면 Gemini API가 `400 INVALID_ARGUMENT: Unsupported MIME type`으로 요청을 거절합니다. 이를 막기 위해 `Media` 생성 전에 포맷 검증과 별칭 정규화를 담당하는 `MediaFile` 래퍼를 두었습니다.

### `support/MediaFile.kt`

```kotlin
package io.github.cmsong111.multimodal.support

import org.springframework.ai.content.Media
import org.springframework.util.MimeType
import org.springframework.web.multipart.MultipartFile

class MediaFile(
    val name: String,
    val mimeType: MimeType,
    val bytes: ByteArray,
) {

    fun toMedia(): Media {
        return Media.builder()
            .mimeType(mimeType)
            .data(bytes)
            .name(name)
            .build()
    }

    companion object {
        val SUPPORTED_IMAGE_TYPES = setOf("image/png", "image/jpeg", "image/webp", "image/heic", "image/heif")
        val SUPPORTED_AUDIO_TYPES = setOf("audio/wav", "audio/mp3", "audio/aiff", "audio/aac", "audio/ogg", "audio/flac")

        private val ALIASES = mapOf(
            "image/jpg" to "image/jpeg",
            "audio/mpeg" to "audio/mp3",
            "audio/x-wav" to "audio/wav",
            "audio/wave" to "audio/wav",
            "audio/vnd.wave" to "audio/wav",
            "audio/x-aiff" to "audio/aiff",
            "audio/x-flac" to "audio/flac",
            "audio/x-aac" to "audio/aac",
        )

        private val EXTENSIONS = mapOf(
            "png" to "image/png", "jpg" to "image/jpeg", "jpeg" to "image/jpeg",
            "webp" to "image/webp", "heic" to "image/heic", "heif" to "image/heif",
            "wav" to "audio/wav", "mp3" to "audio/mp3", "aiff" to "audio/aiff",
            "aac" to "audio/aac", "ogg" to "audio/ogg", "flac" to "audio/flac",
        )

        fun image(file: MultipartFile): MediaFile = of(file, SUPPORTED_IMAGE_TYPES)
        fun audio(file: MultipartFile): MediaFile = of(file, SUPPORTED_AUDIO_TYPES)

        fun of(file: MultipartFile, supportedTypes: Set<String>): MediaFile {
            if (file.isEmpty) {
                throw UnsupportedMediaException("빈 파일은 처리할 수 없습니다.")
            }
            val name = file.originalFilename ?: "upload"
            val mimeType = resolveMimeType(file.contentType, name)
            if (mimeType == null || mimeType !in supportedTypes) {
                throw UnsupportedMediaException(
                    "지원하지 않는 파일 형식입니다: ${file.contentType ?: name} (지원 형식: ${supportedTypes.joinToString()})"
                )
            }
            return MediaFile(name, MimeType.valueOf(mimeType), file.bytes)
        }

        fun resolveMimeType(contentType: String?, fileName: String): String? {
            val declared = contentType?.substringBefore(';')?.trim()?.lowercase()
            if (!declared.isNullOrBlank() && declared != "application/octet-stream") {
                return ALIASES[declared] ?: declared
            }
            return EXTENSIONS[fileName.substringAfterLast('.', "").lowercase()]
        }
    }
}

class UnsupportedMediaException(message: String) : RuntimeException(message)
```

![MIME 정규화 및 미디어 파이프라인 디버그 로그](/assets/images/2026-04-16/multimodal-mime-normalization-debug.png)
_그림 1. 인바운드 MIME 타입 정규화(`audio/mpeg` → `audio/mp3`) 및 미지원 포맷 415 차단 로그._

---

## 영수증 비전 분석, 음성 회의록 요약과 컨트롤러 구현

`MediaFile`이 입력 정규화를 담당하므로, 비전 분석과 오디오 요약은 모두 같은 `ChatClient` 패턴을 따릅니다. `.user { ... }` 블록에 텍스트 지시와 `.media(file.toMedia())`를 함께 묶고 `.entity(...)`로 Kotlin DTO에 바인딩합니다(엄격한 중첩 스키마 강제가 필요하면 [Spring AI BeanOutputConverter와 Gemini Provider-Native JSON Schema](/posts/spring-ai-gemini-structured-output-json-schema/)의 네이티브 옵션 방식과 결합할 수 있습니다).

### 영수증 DTO와 `analyzeReceipt` 구현

`@field:JsonPropertyDescription`으로 선택적 타임스탬프의 `null` 허용 조건과 정수 금액 형식을 명시해 주면 모델이 임의의 문자열이나 통화 기호를 섞는 빈도가 크게 줄어듭니다.

```kotlin
package io.github.cmsong111.multimodal.dto

import com.fasterxml.jackson.annotation.JsonPropertyDescription

data class Receipt(
    @field:JsonPropertyDescription("상호명")
    val storeName: String,

    @field:JsonPropertyDescription("결제 일시 (ISO-8601, 예: 2026-10-11T12:30:00). 영수증에 없으면 null")
    val purchasedAt: String?,

    @field:JsonPropertyDescription("구매 품목 목록")
    val items: List<ReceiptItem>,

    @field:JsonPropertyDescription("최종 결제 금액")
    val totalAmount: Long,

    @field:JsonPropertyDescription("통화 코드 (ISO-4217, 예: KRW, USD)")
    val currency: String,
)

data class ReceiptItem(
    @field:JsonPropertyDescription("품목명")
    val name: String,

    @field:JsonPropertyDescription("수량")
    val quantity: Int,

    @field:JsonPropertyDescription("단가")
    val unitPrice: Long,

    @field:JsonPropertyDescription("품목 합계 금액 (수량 x 단가)")
    val amount: Long,
)
```

```kotlin
fun analyzeReceipt(image: MediaFile): Receipt {
    return chatClient.prompt()
        .user { user ->
            user.text(
                """
                첨부한 영수증 이미지에서 상호명, 결제 일시, 품목(이름/수량/단가/금액), 최종 결제 금액, 통화를 추출하세요.
                금액은 통화 기호와 쉼표를 제외한 정수로 표기하세요.
                """.trimIndent()
            ).media(image.toMedia())
        }
        .call()
        .entity(Receipt::class.java)
        ?: throw IllegalStateException("영수증 분석 결과가 비어 있습니다.")
}
```

### 음성 회의록 DTO와 `summarizeMeeting` 구현

음성 회의록 역시 별도의 STT 전사 단계 없이 오디오 바이너리를 그대로 첨부해 요약, 참석자, 결정 사항, 담당자·기한이 포함된 액션 아이템을 한 번에 추출합니다.

```kotlin
package io.github.cmsong111.multimodal.dto

import com.fasterxml.jackson.annotation.JsonPropertyDescription

data class MeetingMinutes(
    @field:JsonPropertyDescription("회의 주제를 나타내는 한 줄 제목")
    val title: String,

    @field:JsonPropertyDescription("회의 내용 요약 (3문장 이내)")
    val summary: String,

    @field:JsonPropertyDescription("발언자 또는 언급된 참석자 이름 목록")
    val participants: List<String>,

    @field:JsonPropertyDescription("결정 사항 목록")
    val decisions: List<String>,

    @field:JsonPropertyDescription("후속 조치 목록")
    val actionItems: List<ActionItem>,
)

data class ActionItem(
    @field:JsonPropertyDescription("담당자 이름. 알 수 없으면 null")
    val owner: String?,

    @field:JsonPropertyDescription("해야 할 일")
    val task: String,

    @field:JsonPropertyDescription("기한 (언급된 표현 그대로, 예: 수요일까지). 없으면 null")
    val dueDate: String?,
)
```

```kotlin
fun summarizeMeeting(audio: MediaFile): MeetingMinutes {
    return chatClient.prompt()
        .user { user ->
            user.text(
                """
                첨부한 회의 녹음을 듣고 회의록을 작성하세요.
                요약, 참석자, 결정 사항, 담당자와 기한이 있는 액션 아이템을 한국어로 정리하세요.
                """.trimIndent()
            ).media(audio.toMedia())
        }
        .call()
        .entity(MeetingMinutes::class.java)
        ?: throw IllegalStateException("회의록 생성 결과가 비어 있습니다.")
}
```

### 멀티파트 HTTP 컨트롤러

Spring MVC의 `@RequestPart`로 멀티파트 파일을 수신하고, 지원되지 않는 미디어 형식은 `@ExceptionHandler`에서 `415 Unsupported Media Type`으로 명확히 응답합니다.

```kotlin
package io.github.cmsong111.multimodal.controller

import io.github.cmsong111.multimodal.dto.MeetingMinutes
import io.github.cmsong111.multimodal.dto.Receipt
import io.github.cmsong111.multimodal.service.MultimodalService
import io.github.cmsong111.multimodal.support.MediaFile
import io.github.cmsong111.multimodal.support.UnsupportedMediaException
import org.springframework.http.HttpStatus
import org.springframework.http.MediaType
import org.springframework.http.ResponseEntity
import org.springframework.web.bind.annotation.*
import org.springframework.web.multipart.MultipartFile

@RestController
@RequestMapping("/api/multimodal")
class MultimodalController(
    private val multimodalService: MultimodalService
) {

    @PostMapping("/describe", consumes = [MediaType.MULTIPART_FORM_DATA_VALUE])
    fun describe(
        @RequestPart file: MultipartFile,
        @RequestParam(defaultValue = "이 이미지를 자세히 설명해줘.") question: String,
    ): Map<String, String> {
        return mapOf("result" to multimodalService.describeImage(MediaFile.image(file), question))
    }

    @PostMapping("/receipt", consumes = [MediaType.MULTIPART_FORM_DATA_VALUE])
    fun receipt(@RequestPart file: MultipartFile): Receipt {
        return multimodalService.analyzeReceipt(MediaFile.image(file))
    }

    @PostMapping("/meeting", consumes = [MediaType.MULTIPART_FORM_DATA_VALUE])
    fun meeting(@RequestPart file: MultipartFile): MeetingMinutes {
        return multimodalService.summarizeMeeting(MediaFile.audio(file))
    }

    @ExceptionHandler(UnsupportedMediaException::class)
    fun handleUnsupportedMedia(e: UnsupportedMediaException): ResponseEntity<Map<String, String?>> {
        return ResponseEntity.status(HttpStatus.UNSUPPORTED_MEDIA_TYPE).body(mapOf("error" to e.message))
    }
}
```

---

## Gradle 테스트 및 cURL 동작 검증

`FakeChatModel` 기반 단위 테스트와, Java2D로 렌더링한 영수증 PNG 및 한국어 회의 녹음 WAV 샘플을 사용한 통합 테스트로 전체 파이프라인을 검증했습니다.

```bash
./gradlew :multimodal:test
```

![멀티모달 영수증 및 오디오 요약 테스트 통과 화면](/assets/images/2026-04-16/multimodal-receipt-structured-output-pass.png)
_그림 2. 영수증 이미지 비전 분석 및 회의 녹음 오디오 요약 통합 테스트 통과 콘솔._

실행 중인 API 서버의 `/api/multimodal/meeting` 엔드포인트에 `curl`로 WAV 파일을 업로드해 JSON 응답을 직접 확인합니다.

```bash
curl -s -X POST -F "file=@multimodal/src/test/resources/samples/meeting.wav" \
  http://localhost:8086/api/multimodal/meeting | jq .
```

![회의 녹음 오디오 요약 API curl 호출 결과](/assets/images/2026-04-16/multimodal-audio-meeting-minutes-curl.png)
_그림 3. 음성 파일 업로드 시 Gemini가 요약, 참석자, 액션 아이템을 추출해 반환한 JSON 응답._

---

## 대용량 미디어 선택 기준, 운영 함정과 체크리스트

멀티모달 바이너리를 서버로 받아 Gemini에 넘길 때는 파일 크기와 재사용 여부에 따라 인라인 첨부와 File API를 명확히 구분해야 합니다.

### 멀티모달 입력 전달 방식 선택 기준

| 비교 항목 | 인라인 `Media` (Base64 `inlineData`) | Google AI File API (파일 URI 참조) |
| :--- | :--- | :--- |
| 요청 크기 한도 | 총 요청 20MB (원본 파일 기준 약 15MB 권장) | 대용량 오디오·비디오·문서 지원 |
| Base64 오버헤드 | 약 33% 크기 증가 및 JVM 힙 점유 | 별도 업로드 후 가벼운 URI만 프롬프트에 전달 |
| 반복 질의 효율 | 같은 파일로 재질의할 때마다 재전송 필요 | 업로드된 파일 URI를 여러 요청에서 재사용 가능 |
| 구현 복잡도 | 가장 단순 (단일 `ChatClient` 호출) | 업로드·상태 확인·만료 정리 단계 추가 |
| 적합한 워크로드 | 영수증·단일 이미지·짧은 음성 클립 | 장시간 회의 녹음, 고해상도 비디오, 반복 질의 문서 |

> Spring AI의 `Media`는 내부적으로 바이너리를 Base64 인코딩해 Gemini API의 `inlineData`로 직렬화합니다. 원본 파일이 15MB를 넘으면 Base64 팽창(약 33%) 때문에 Gemini의 20MB 요청 한도에 걸려 `400 INVALID_ARGUMENT`가 발생하므로, 대용량 오디오·비디오는 반드시 Google AI File API로 업로드한 뒤 URI를 참조하는 방식으로 전환해야 합니다.
{: .prompt-warning }

- **이미지 리사이징으로 토큰·지연 절감**: 스마트폰 원본 영수증 사진(4000×3000, 약 8MB)을 그대로 보내기보다 긴 변 기준 1200~1600px로 리사이징해 전송하면 인식 품질을 유지하면서도 업로드 시간과 이미지 토큰 사용량을 크게 줄일 수 있습니다.
- **오디오 다운샘플링(16kHz 모노)**: 회의 음성 인식에는 48kHz 스테레오 WAV가 불필요합니다. 16kHz 모노 MP3나 Opus로 전처리하면 1시간 분량 음성도 10MB 이내로 압축되어 인라인 한도 안에서 안정적으로 처리할 수 있습니다.
- **신뢰할 수 없는 업로드 검증과 안전성 가드레일**: 공개 API에서는 확장자·헤더뿐 아니라 파일 시그니처(매직 바이트) 검사를 추가하고, 유해 이미지·음성 유입에 대비해 [Google Gemini SafetySettings 설정과 유해성 차단 가드레일](/posts/spring-ai-gemini-safety-settings-guardrails/)을 함께 적용합니다.

### 배포 전 점검 체크리스트

- [ ] 인라인 `Media` 엔드포인트에 `spring.servlet.multipart.max-file-size`를 15MB 이하로 제한했는가?
- [ ] 클라이언트별 비표준 MIME 별칭(`audio/mpeg`, `image/jpg`, `audio/x-wav`)을 Gemini 규격으로 정규화했는가?
- [ ] 고해상도 이미지는 1200~1600px로 리사이징하고, 장시간 오디오는 16kHz 모노 변환 또는 File API 경로로 분리했는가?
- [ ] 미지원 파일 형식을 `500`이 아닌 `415 Unsupported Media Type`으로 반환하도록 예외 핸들러를 구성했는가?

### 참고 자료

{% linkpreview "https://docs.spring.io/spring-ai/reference/api/multimodality.html" %}
{% linkpreview "https://ai.google.dev/gemini-api/docs/audio" %}

> 본 포스트의 전체 실습 코드는 [GitHub 저장소 (cmsong111/spring-ai-examples/multimodal)](https://github.com/cmsong111/spring-ai-examples/tree/master/multimodal)에서 확인하실 수 있습니다.
