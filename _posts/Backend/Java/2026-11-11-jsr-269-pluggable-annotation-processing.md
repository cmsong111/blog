---
title: "JSR-269 어노테이션 프로세싱 동작 원리와 Lombok·MapStruct·KSP 비교"
description: "javac 멀티 라운드 컴파일 파이프라인과 JSR-269 API 구조를 살펴보고, MapStruct·Lombok의 내부 구현 차이, Gradle 증분 컴파일, Kotlin KSP 전환 기준을 정리합니다."
date: 2026-11-11 09:00:00 +0900
tags: [java, jsr, gradle, kotlin, build-tools]
alt_url: /en/posts/jsr-269-pluggable-annotation-processing/
mermaid: true
---

> 자바 컴파일러(`javac`)의 멀티 라운드 파이프라인에서 동작하는 **JSR-269(Pluggable Annotation Processing API)**의 핵심 계약을 정리하고, MapStruct·QueryDSL의 표준 소스 생성과 Lombok의 내부 AST 변조, Gradle 증분 컴파일(`isolating`/`aggregating`), Kotlin KSP 전환 기준을 비교합니다.

> 본 문서는 **Java 17~25 `javac`, Gradle 8.x, Kotlin KSP 2.x** 환경을 기준으로 작성되었습니다.
{: .prompt-info }

## 1. 컴파일 타임 코드 생성이 필요한 이유와 JSR-269의 등장 배경

Spring Boot 서비스에서 DTO 매핑, 쿼리 메타모델 생성, 보일러플레이트 제거를 위해 MapStruct, QueryDSL, Lombok을 자주 도입합니다. 이 도구들이 공통으로 해결하려는 문제는 **런타임 리플렉션의 초기화 비용과 늦은 오류 발견**입니다.

리플렉션 기반 매퍼는 기동 시 클래스패스를 스캔하고 `Method`·`Field` 메타데이터로 호출 경로를 조립합니다. 엔티티와 DTO가 수백 개를 넘어가면 시작 시간이 길어지고 메타스페이스(Metaspace) 사용량이 늘어납니다. 더 큰 문제는 필드명이나 타입이 어긋나도 컴파일이 통과하고, 운영 트래픽이 해당 경로를 밟을 때 `IllegalArgumentException`이나 `NoSuchFieldException`으로 터진다는 점입니다. GraalVM Native Image나 Spring AOT처럼 정적 도달 가능성 분석에 의존하는 환경에서는 리플렉션 메타데이터를 별도로 관리해야 하는 부담도 생깁니다.

컴파일 타임 코드 생성은 검증 시점을 빌드로 당깁니다. 컴파일러가 일반 `.java` 구현체를 생성해 함께 컴파일하면 잘못된 필드 참조는 즉시 컴파일 에러로 차단되고, 런타임에는 일반 메서드 호출과 동일한 바이트코드가 실행되어 JIT 인라이닝 혜택까지 받습니다.

Java 5에는 `apt`라는 별도 CLI 도구가 있었지만 `javac`와 분리되어 있었고 `com.sun.mirror` 비표준 패키지에 묶여 있었습니다. 이를 표준화해 Java 6에 편입한 스펙이 **JSR-269**입니다. JSR-269는 `javax.annotation.processing`과 `javax.lang.model`을 `javac` 내부 파이프라인에 통합하면서 **기존 소스는 읽기 전용으로만 탐색하고 결과물은 새 파일로만 생성한다**는 원칙을 세웠습니다. 이 단일 제약이 MapStruct와 Lombok의 내부 구조를 완전히 갈라놓습니다.

## 2. javac 컴파일 파이프라인과 멀티 라운드 처리 모델

`javac`는 어노테이션 프로세서를 한 번만 호출하지 않습니다. 프로세서가 새 `.java` 파일을 생성하는 동안 파싱과 심볼 등록을 반복하는 **멀티 라운드(Multi-Round) 루프**로 동작합니다.

```mermaid
flowchart TD
    S["Java 소스 입력 (.java)"] --> P["1. Parse (구문 분석 · AST)"]
    P --> E["2. Enter (심볼 테이블 등록)"]
    E --> AP["3. Annotation Processing (JSR-269)"]
    AP -->|"새 .java 생성 (다음 라운드)"| P
    AP -->|"생성 파일 없음 (최종 라운드 종료)"| AN["4. Analyze (타입 · 흐름 분석)"]
    AN --> G["5. Generate (.class 출력)"]
```

컴파일이 시작되면 `javac`는 원본 `.java`를 파싱해 AST를 만들고(`Parse`), 선언을 심볼 테이블에 등록합니다(`Enter`). 이어 1라운드에서 프로세서를 호출합니다. 프로세서가 `Filer.createSourceFile()`로 `OrderMapperImpl.java`를 생성하면 `javac`는 새 파일을 다시 `Parse`·`Enter`에 태워 2라운드를 실행합니다. 덕분에 1라운드 생성 코드에 붙은 어노테이션을 2라운드에서 다른 프로세서가 이어 처리할 수 있습니다.

더 이상 새 파일이 생성되지 않으면 `javac`는 **최종 라운드(Final Round)**를 한 번 더 호출합니다. 이때 `RoundEnvironment.processingOver()`는 `true`를 반환합니다. 최종 라운드는 상태 정리와 지연 오류 보고 용도이며, 여기서 `Filer.createSourceFile()`을 호출하면 `FilerException`이나 미컴파일 경고가 발생합니다.

`process()`의 `boolean` 반환값도 주의해야 합니다. `true`를 반환하면 선언한 어노테이션을 독점 소비(Claim)해 같은 라운드의 후속 프로세서에게 넘기지 않습니다. `@Entity`처럼 여러 도구가 함께 읽는 공용 어노테이션이라면 `false`를 반환해야 충돌을 피할 수 있습니다.

> **JDK 23+ 암묵적 프로세싱 중단**: JDK 23(JDK-8321314)부터는 일반 `-classpath`에 프로세서 JAR이 있어도 자동 실행되지 않습니다. `-processor`, `-processorpath`, 또는 `-proc:full`을 명시해야 합니다. Gradle `annotationProcessor`는 `-processorpath`를 분리 전달해 안전하지만, `implementation`이나 `compileOnly`에만 올려둔 레거시 빌드는 JDK 23+에서 생성 코드가 조용히 사라집니다.
{: .prompt-warning }

## 3. 핵심 API 구조와 커스텀 Annotation Processor 구현

`javac`가 프로세서를 인스턴스화하면 `init(ProcessingEnvironment)`를 호출해 핵심 도구를 주입합니다.

- `Filer`: `.java` 소스, `.class`, 리소스 파일을 생성합니다. `java.io.File`로 직접 쓰면 라운드 추적과 Gradle 증분 빌드가 모두 깨집니다.
- `Messager`: `NOTE`·`WARNING`·`ERROR` 진단 메시지를 출력합니다. 원인이 된 `Element`를 함께 넘기면 IDE가 정확한 파일과 줄을 가리킵니다.
- `Elements` / `Types`: 패키지 조회와 타입 할당 가능 여부(`isAssignable`)를 판별합니다. `Element`는 선언된 구문 요소(클래스·필드), `TypeMirror`는 제네릭이 치환된 실제 타입(`List<String>`)입니다.

컴파일 타임에만 참조할 어노테이션을 `RetentionPolicy.SOURCE`로 정의합니다.

```java
// processor/src/main/java/com/example/apt/GenerateMetadata.java
package com.example.apt;

import java.lang.annotation.ElementType;
import java.lang.annotation.Retention;
import java.lang.annotation.RetentionPolicy;
import java.lang.annotation.Target;

@Target(ElementType.TYPE)
@Retention(RetentionPolicy.SOURCE)
public @interface GenerateMetadata {
}
```

다음은 `AbstractProcessor` 구현입니다. `processingOver()` 가드, `ElementKind.CLASS` 검증, 그리고 `Filer.createSourceFile()`에 원본 `typeElement`를 `originatingElement`로 전달하는 구조가 핵심입니다.

```java
// processor/src/main/java/com/example/apt/MetadataProcessor.java
package com.example.apt;

import java.io.IOException;
import java.io.Writer;
import java.util.Set;
import javax.annotation.processing.AbstractProcessor;
import javax.annotation.processing.Filer;
import javax.annotation.processing.Messager;
import javax.annotation.processing.RoundEnvironment;
import javax.annotation.processing.SupportedAnnotationTypes;
import javax.lang.model.SourceVersion;
import javax.lang.model.element.Element;
import javax.lang.model.element.ElementKind;
import javax.lang.model.element.TypeElement;
import javax.tools.Diagnostic;
import javax.tools.JavaFileObject;

@SupportedAnnotationTypes("com.example.apt.GenerateMetadata")
public class MetadataProcessor extends AbstractProcessor {

    @Override
    public SourceVersion getSupportedSourceVersion() {
        return SourceVersion.latestSupported();
    }

    @Override
    public boolean process(Set<? extends TypeElement> annotations, RoundEnvironment roundEnv) {
        if (roundEnv.processingOver() || annotations.isEmpty()) {
            return false;
        }

        Filer filer = processingEnv.getFiler();
        Messager messager = processingEnv.getMessager();

        for (Element element : roundEnv.getElementsAnnotatedWith(GenerateMetadata.class)) {
            if (element.getKind() != ElementKind.CLASS) {
                messager.printMessage(
                        Diagnostic.Kind.ERROR,
                        "@GenerateMetadata는 일반 클래스에만 선언할 수 있습니다.",
                        element
                );
                continue;
            }

            TypeElement typeElement = (TypeElement) element;
            String packageName = processingEnv.getElementUtils()
                    .getPackageOf(typeElement)
                    .getQualifiedName()
                    .toString();
            String className = typeElement.getSimpleName().toString();
            String generatedName = className + "Metadata";
            String qualifiedName = packageName.isEmpty()
                    ? generatedName
                    : packageName + "." + generatedName;

            try {
                // typeElement를 originatingElement로 전달해 Gradle 증분 빌드를 지원합니다.
                JavaFileObject file = filer.createSourceFile(qualifiedName, typeElement);
                try (Writer writer = file.openWriter()) {
                    if (!packageName.isEmpty()) {
                        writer.write("package " + packageName + ";\n\n");
                    }
                    writer.write("public final class " + generatedName + " {\n");
                    writer.write("    public static final String TARGET = \"" + className + "\";\n");
                    writer.write("}\n");
                }
            } catch (IOException e) {
                messager.printMessage(
                        Diagnostic.Kind.ERROR,
                        "메타데이터 소스 생성 실패: " + e.getMessage(),
                        element
                );
            }
        }
        return true;
    }
}
```

`getSupportedSourceVersion()`이 `SourceVersion.latestSupported()`를 반환하면 JDK 업그레이드마다 `less than -source` 경고가 쏟아지는 문제를 막을 수 있습니다. 프로세서를 `javac`가 발견하려면 SPI 파일(또는 `@AutoService(Processor.class)`)을 등록하고 Gradle `annotationProcessor`에 연결합니다.

```text
// processor/src/main/resources/META-INF/services/javax.annotation.processing.Processor
com.example.apt.MetadataProcessor
```

```kotlin
// app/build.gradle.kts
dependencies {
    compileOnly(project(":processor"))
    annotationProcessor(project(":processor"))
}

tasks.withType<JavaCompile>().configureEach {
    // 라운드별 처리 대상과 로드된 프로세서를 진단할 때 활성화합니다.
    // options.compilerArgs.addAll(listOf("-XprintRounds", "-XprintProcessorInfo"))
}
```

생성된 코드는 `app/build/generated/sources/annotationProcessor/java/main/`에 출력됩니다. 기대한 파일이 없다면 `-XprintRounds`와 `-XprintProcessorInfo` 옵션으로 프로세서 로드 여부와 라운드 횟수부터 확인합니다.

## 4. 표준 소스 생성(MapStruct·QueryDSL)과 비표준 AST 변조(Lombok) 비교

JSR-269 생태계 도구는 **표준 신규 소스 생성**과 **비표준 내부 AST 변조**로 나뉩니다.

```mermaid
flowchart TD
    SRC["원본 소스 (Order.java / OrderMapper.java)"] --> STD["표준 JSR-269 (MapStruct · QueryDSL)"]
    SRC --> LOM["비표준 AST 변조 (Lombok)"]
    STD --> FILER["Filer.createSourceFile 호출"]
    FILER --> NEW["새 .java 생성 (OrderMapperImpl · QOrder)"]
    LOM --> JCT["javac 내부 JCTree · TreeMaker 접근"]
    JCT --> MUT["원본 AST에 getter·builder 직접 주입"]
```

**MapStruct**와 **QueryDSL**은 JSR-269 계약을 그대로 따릅니다. 원본 파일을 수정하지 않고 `OrderMapperImpl.java`, `QOrder.java` 같은 새 `.java` 파일을 생성하므로 디버거 브레이크포인트 설정이 가능하고, IDE도 전용 플러그인 없이 생성 소스 디렉토리만 인식하면 됩니다.

반면 **Lombok**은 `@Getter`, `@Builder`를 붙인 **원본 클래스 자체에 메서드를 주입**해야 하므로 표준 API만으로는 구현할 수 없습니다. Lombok은 JSR-269 `Processor`를 진입점으로만 쓰고, 내부에서 `ProcessingEnvironment`를 `JavacProcessingEnvironment`로 언래핑한 뒤 `com.sun.tools.javac.tree.JCTree`와 `TreeMaker`로 메모리 상의 AST를 직접 바꿉니다. Java 9 이후 [JPMS의 강한 캡슐화](/posts/jsr-376-jpms-java-platform-module-system/)가 `jdk.compiler` 내부 접근을 막자 `sun.misc.Unsafe` 기반 우회 로직까지 유지하고 있습니다.

| 비교 항목 | 표준 JSR-269 (MapStruct · QueryDSL) | 비표준 AST 변조 (Lombok) |
| :--- | :--- | :--- |
| **동작 방식** | `Filer`로 새 `.java` 파일 생성 | `javac` 내부 `JCTree` AST 직접 수정 |
| **디버깅·확인** | `build/generated/...`에서 소스 직접 열람 | 생성 소스 없음 (디컴파일·Delombok 필요) |
| **IDE 호환성** | 생성 소스 디렉토리 인식만으로 동작 | IntelliJ Lombok Plugin 등 전용 플러그인 필수 |
| **JDK 업그레이드** | 공개 `java.compiler` API만 사용해 안정적 | `javac` 내부 AST 변경 시 즉시 빌드 실패 가능 |

JDK 17에서 21·25로 올릴 때 `NoSuchFieldError`로 가장 먼저 깨지는 원인이 Lombok 버전 불일치입니다. 또한 Lombok과 MapStruct를 함께 쓸 때는 `org.projectlombok:lombok-mapstruct-binding`을 `annotationProcessor`에 넣지 않으면 MapStruct가 getter/setter를 보지 못해 빈 객체로 매핑되는 버그가 발생합니다.

**언제 쓰지 말아야 하는가**도 분명합니다. Java 16+ `record`로 표현할 수 있는 순수 불변 DTO·요청/응답 모델이라면 Lombok 없이도 보일러플레이트를 없앨 수 있고 MapStruct도 `record`를 표준 지원합니다. 필드 2~3개의 단순 변환이라면 프로세서 체인을 늘리기보다 정적 팩토리 메서드(`OrderResponse.from(order)`)가 빌드 속도와 가독성 모두 유리합니다.

## 5. Gradle 증분 컴파일과 isolating·aggregating 프로세서 설계

어노테이션 프로세서를 붙인 뒤 파일 하나만 고쳐도 모듈 전체가 재컴파일된다면, Gradle의 증분 Java 컴파일(Incremental Java Compilation)이 비활성화된 상태입니다. Gradle은 프로세서가 입출력 범위를 명시하지 않으면 안전을 위해 모듈 전체를 매번 재컴파일합니다.

증분 빌드를 유지하려면 `META-INF/gradle/incremental.annotation.processors` 파일(또는 `getSupportedOptions()`)에 **`isolating`** 또는 **`aggregating`**을 선언해야 합니다.

```text
// processor/src/main/resources/META-INF/gradle/incremental.annotation.processors
com.example.apt.MetadataProcessor,isolating
```

| 구분 | `isolating` | `aggregating` | 미선언 (Non-incremental) |
| :--- | :--- | :--- | :--- |
| **입출력 관계** | 원본 1개 → 생성 파일 0..N개 | 원본 N개 → 집계 파일 1..N개 | 추적 불가 |
| **`originatingElements`** | 원본 요소 **정확히 1개** 전달 필수 | 관련 요소 전달 (생략 가능) | 제약 없음 |
| **1개 파일 수정 시** | 변경 파일과 생성 결과만 재처리 | 집계 대상 전체 재처리 | **모듈 전체 재컴파일** |
| **대표 사례** | MapStruct, QueryDSL, `MetadataProcessor` | `@AutoService`, Dagger/Hilt 컴포넌트 | 구형 커스텀 프로세서 |

`isolating`은 변경된 클래스 하나와 그에 연결된 생성 파일만 다시 처리하므로 가장 빠릅니다. 단, `originatingElement`를 누락하거나 2개 이상 넘기면 증분 모드가 깨집니다. `aggregating`은 전역 어노테이션을 모아 라우터 테이블이나 서비스 레지스트리를 만들 때 사용하며, 일반 비즈니스 클래스의 전체 재컴파일은 막아줍니다.

실제 빌드가 증분 모드로 도는지 확인하려면 `--info` 로그를 조회합니다.

```bash
./gradlew :app:compileJava --info | grep -i "incremental"
```

로그에 `Full recompilation is required because '...Processor' is not incremental.`가 보인다면 해당 프로세서 하나가 모듈 전체의 증분 컴파일을 끄고 있다는 뜻입니다.

## 6. Kotlin 환경의 KAPT 한계와 KSP 전환 아키텍처

JSR-269는 `javac`의 AST만 해석하므로 `.kt` 파일을 직접 읽지 못합니다. 초기 Kotlin 생태계는 이를 메우기 위해 **KAPT**를 도입했습니다. KAPT는 `kotlinc`로 메서드 본문을 비운 가짜 `.java` 스텁을 생성한 뒤 `javac`에 JSR-269 프로세서를 태우는 우회 방식입니다.

```mermaid
flowchart TD
    KT["Kotlin 소스 (.kt)"] --> KAPT["KAPT: Java 스텁 (.java) 생성"]
    KAPT --> JAVAC["javac: JSR-269 프로세서 실행"]
    JAVAC --> OUT1["생성 소스 + Kotlin 최종 컴파일"]

    KT --> KSP["KSP: Kotlin 심볼 직접 해석"]
    KSP --> OUT2["생성 코드(.kt/.java) + 최종 컴파일"]
```

KAPT는 기존 Java 프로세서를 바로 쓸 수 있게 해 주지만 두 가지 비용이 큽니다. 첫째, 스텁 생성과 이중 파싱 때문에 **빌드 시간이 크게 늘어납니다**. 둘째, Java 스텁 변환 과정에서 `String?` nullability, `internal` 가시성, 기본 파라미터, 확장 함수, `sealed class` 같은 **Kotlin 고유 정보가 손실**됩니다.

후속 표준인 **KSP(Kotlin Symbol Processing)**는 Java 스텁 없이 Kotlin 심볼(`KSClassDeclaration`, `KSType`)을 직접 해석합니다. 특히 **KSP2**는 `kotlinc` 내부 플러그인 결합을 끊고 독립 실행형 Kotlin Analysis API 위에서 동작하므로 Kotlin K2 컴파일러와 안정적으로 호환됩니다.

| 비교 항목 | KAPT (`kotlin-kapt`) | KSP (`com.google.devtools.ksp`) |
| :--- | :--- | :--- |
| **동작 방식** | `.kt` → Java 스텁 → `javac` JSR-269 | 스텁 없이 Kotlin 심볼 직접 해석 (KSP2: Analysis API) |
| **빌드 성능** | 스텁 생성·이중 분석으로 느림 | 스텁 제거로 처리 시간 대폭 단축 |
| **Kotlin 정보** | nullability·확장 함수 정보 손실 | nullability·`internal`·`sealed` 원형 보존 |
| **출력·호환** | 주로 `.java` 생성 / 기존 JSR-269 호환 | `.kt`·`.java` 생성 / KSP 전용 프로세서 필요 |

Room, Moshi, Dagger/Hilt, Kotshi처럼 KSP를 공식 지원하는 도구는 KSP2로 전환하는 것이 유리합니다. MapStruct나 전통적 QueryDSL JPA처럼 JSR-269 전용 도구가 남아 있다면 해당 모듈만 KAPT로 격리하거나 Kotlin JDSL·Exposed·확장 함수 매핑으로 점진 교체하는 전략이 현실적입니다. 모듈에 `kapt(...)`가 하나라도 남아 있으면 스텁 생성 비용은 그대로 유지됩니다.

## 7. 실무 운영 함정과 도입 전 점검 체크리스트

컴파일 파이프라인에 개입하는 도구인 만큼 설정 누락이 무음 버그나 갑작스러운 업그레이드 장애로 이어지기 쉽습니다.

> **실무에서 자주 만나는 4가지 어노테이션 프로세싱 함정**
> 1. **`lombok-mapstruct-binding` 누락**: 컴파일은 통과하지만 MapStruct가 Lombok getter/setter를 읽지 못해 필드가 `null`로 매핑됩니다.
> 2. **최종 라운드 파일 생성**: `roundEnv.processingOver()` 체크 없이 `Filer.createSourceFile()`을 호출하면 `FilerException`이 발생합니다.
> 3. **비증분 프로세서 1개의 전파**: `incremental.annotation.processors`가 빠진 프로세서 하나가 모듈 전체의 Java 증분 컴파일을 끕니다.
> 4. **JDK 23+ 암묵적 실행 중단**: `compileOnly`·`implementation`에만 올려둔 프로세서가 JDK 23부터 실행되지 않아 `cannot find symbol` 오류가 납니다.
{: .prompt-warning }

프로세서를 도입하거나 JDK·Kotlin을 업그레이드하기 전 아래 5가지를 점검합니다.

- **언어 기본 기능 우선 검토**: 단순 DTO·값 객체라면 Lombok 대신 Java 16+ `record`나 Kotlin `data class`를 우선 적용합니다.
- **프로세서 경로 분리**: Gradle에서 `compileOnly`와 `annotationProcessor`(또는 `ksp`)를 명확히 분리해 JDK 23+ 호환성과 런타임 JAR 오염을 함께 방어합니다.
- **복수 프로세서 결과물 직접 확인**: Lombok + MapStruct 조합에서는 `lombok-mapstruct-binding` 선언과 `build/generated/sources/annotationProcessor/` 내부 매핑 코드를 직접 확인합니다.
- **증분 컴파일 검증**: `./gradlew compileJava --info | grep -i "incremental"`로 폴백 경고가 없는지 확인하고, 커스텀 프로세서에는 `isolating`/`aggregating`과 `originatingElements`를 필수화합니다.
- **KAPT 제거 계획 수립**: Kotlin 모듈의 `kapt(...)` 의존성을 목록화해 KSP2 전환과 미지원 도구의 모듈 격리를 단계적으로 진행합니다.

### 참고 자료

{% linkpreview "https://docs.oracle.com/en/java/javase/21/docs/api/java.compiler/javax/annotation/processing/package-summary.html" %}

{% linkpreview "https://docs.gradle.org/current/userguide/java_plugin.html#sec:incremental_annotation_processing" %}

{% linkpreview "https://kotlinlang.org/docs/ksp-overview.html" %}
