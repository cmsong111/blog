---
title: "Vite 정적 에셋 로딩 전략과 ?raw·?url·?inline 쿼리 파라미터 활용"
description: "Vite의 정적 에셋 로딩 메커니즘과 ?raw, ?url, ?inline, ?worker 등 특수 쿼리 파라미터를 활용해 에셋을 효율적으로 번들링하고 런타임 오버헤드를 줄이는 실무 최적화 기법을 정리합니다."
date: 2026-08-14 12:00:00 +0900
tags: [vite, assets, build-tools]
alt_url: /en/posts/vite-static-assets-query-parameters/
mermaid: true
---

> 프론트엔드 프로젝트에서 이미지, GLSL 셰이더, 웹 워커, 텍스트 문서를 다룰 때 번들러가 에셋을 인라인화할지 외부 파일로 방출할지에 따라 초기 로딩 속도와 HTTP 캐시 효율이 달라집니다. 이 글에서는 Vite의 `vite:asset` 파이프라인 동작 원리를 살펴보고, `?url`·`?raw`·`?inline`·`?worker` 쿼리 파라미터 비교와 빌드·개발 서버 검증, 그리고 인라인화를 피해야 하는 운영 기준까지 정리합니다.

> 본문의 예제는 Vite, TypeScript, pnpm 환경을 기준으로 작성했으며, 프로덕션 빌드와 개발 서버 응답 검증 결과를 포함합니다.
{: .prompt-info }

---

## 1. 번들러의 정적 에셋 처리와 Vite 파이프라인

Webpack 기반 환경에서는 정적 에셋을 다루기 위해 `file-loader`, `url-loader`, `raw-loader`를 체이닝하거나 Webpack 5의 `asset/resource`, `asset/inline`, `asset/source` 규칙을 별도로 정의해야 했습니다.

Vite는 네이티브 ES 모듈(ESM) 파이프라인 안에 `vite:asset` 플러그인을 내장해 정적 파일을 기본으로 처리합니다. 소스 코드에서 지원되는 확장자의 정적 파일을 `import`하면, 개발 서버에서는 정적 경로를 반환하고 프로덕션 빌드에서는 `build.assetsInlineLimit`(기본값 4,096바이트, 4KB) 기준으로 인라인화 또는 독립 파일 방출을 결정합니다.

실무에서는 이 기본 동작 외에 에셋의 전달 방식을 코드 위치에서 명시해야 하는 상황이 자주 생깁니다.

- WebGL/Three.js에서 GLSL 셰이더(`.vert`, `.frag`)를 네트워크 요청 없이 순수 문자열로 읽어야 하는 경우
- 첫 화면(Above-the-fold)에 깜빡임 없이 표시할 브랜드 로고를 크기 제한과 무관하게 Data URI로 인라인화해야 하는 경우
- 작은 파일이지만 독립적인 HTTP 캐시 엔트리로 유지하거나 기본 에셋 목록에 없는 확장자를 URL로 가져와야 하는 경우
- 무거운 연산을 메인 스레드에서 분리하기 위해 웹 워커를 별도 청크나 인라인 Blob으로 생성해야 하는 경우

Vite는 import 경로 끝에 붙이는 **명시적 URL 쿼리 파라미터**로 이 분기를 제어합니다.

```mermaid
flowchart TD
    A["import asset from './file.ext'"] --> B{"URL 쿼리 파라미터 분기"}
    B -->|"?raw"| C["UTF-8 문자열로 주입<br/>export default '...'"]
    B -->|"?url / ?no-inline"| D["정적 에셋 URL 반환<br/>/assets/file-[hash].ext"]
    B -->|"?inline"| E["Base64 Data URI 변환<br/>data:mime;base64,..."]
    B -->|"기본 import (쿼리 없음)"| F{"크기 <= assetsInlineLimit (4KB)"}
    F -->|"Yes"| E
    F -->|"No"| D
```

기본 동작에서 4KB 미만의 파일은 Base64 데이터 URL로 자동 인라인화되어 HTTP 왕복을 줄이고, 4KB 이상인 파일은 콘텐츠 해시가 붙은 독립 파일로 `dist/assets/`에 복사됩니다. 단, 파일 유형이나 라이브러리 모드(Library Mode), 또는 함수형 `assetsInlineLimit` 콜백에 따라 결과가 달라질 수 있으므로 실제 빌드 산출물을 확인하는 것이 안전합니다.

---

## 2. 쿼리 파라미터 비교: `?url` vs `?raw` vs `?inline` vs `?worker`

각 쿼리 파라미터는 반환 타입과 프로덕션 산출물 구조가 서로 다릅니다. 프로젝트에서 어떤 쿼리를 선택할지 한눈에 비교하면 다음과 같습니다.

| 쿼리 파라미터 | 반환값(런타임 타입) | 프로덕션 빌드 산출물 | 개별 HTTP 캐싱 | 대표 사용처 |
| :--- | :--- | :--- | :--- | :--- |
| **`?url`** (및 **`?no-inline`**) | URL 문자열 (`string`) | 정적 에셋 URL 반환(`?no-inline` 병행 시 크기 무관 독립 파일 방출) | 독립 파일 방출 시 가능 | 커스텀 확장자 URL 참조, 4KB 미만 파일의 개별 캐싱 |
| **`?raw`** | 파일 원문 문자열 (`string`) | JS 번들 내부 문자열 리터럴로 인라인 | 불가 (JS 청크에 종속) | GLSL 셰이더, SQL, Markdown, 정적 텍스트 템플릿 |
| **`?inline`** | Data URI 문자열 (`string`) | 크기 제한 무시하고 `data:` URI로 JS 번들에 인라인 | 불가 (JS 청크에 종속) | 4KB 초과 핵심 UI 로고·초기 화면 아이콘 |
| **`?worker`** / **`?worker&inline`** | `Worker` 생성자 클래스 | 별도 워커 청크 방출(`&inline` 시 Blob URL 인라인) | 별도 청크일 때만 가능 | 이미지 처리, 대용량 파싱, 백그라운드 연산 |

---

## 3. 쿼리별 코드 패턴과 실무 활용

### `?raw`: 원본 파일 내용을 텍스트 문자열로 주입

`?raw`를 붙이면 Vite는 파일을 모듈로 실행하거나 URL로 바꾸지 않고, 원시 내용을 UTF-8 문자열로 읽어 `export default` 모듈을 생성합니다.

```typescript
// src/graphics/renderPipeline.ts
import waterVertexShader from './shaders/water.vert?raw';
import waterFragmentShader from './shaders/water.frag?raw';

export function createWaterProgram(gl: WebGL2RenderingContext): WebGLProgram {
  const vs = compileShader(gl, gl.VERTEX_SHADER, waterVertexShader);
  const fs = compileShader(gl, gl.FRAGMENT_SHADER, waterFragmentShader);
  return linkProgram(gl, vs, fs);
}
```

셰이더 소스가 빌드 시점에 JS 번들에 포함되므로, 런타임에 별도의 `fetch('/shaders/water.frag')` 호출과 비동기 로딩·에러 분기를 작성하지 않아도 됩니다.

### `?url`과 `?no-inline`: 정적 URL 경로 추출

기본 에셋 목록에 없는 확장자라도 `?url`을 붙이면 Vite가 정적 에셋 URL로 해석합니다. 한편 Base64 인코딩은 원본 바이너리보다 데이터 크기가 약 33% 늘어나고 브라우저의 개별 HTTP 캐시를 쓰지 못하므로, 4KB 미만 파일이라도 독립 파일 URL로 강제 방출해야 할 때는 `?url`과 함께 최신 Vite에서 지원하는 `?no-inline`을 확인해 적용하는 편이 명확합니다.

```typescript
// src/services/pdfDownloader.ts
import templateThumbnailUrl from '../assets/tiny-preview.png?url';

export function getThumbnailLink(): string {
  // 4KB 이하 파일이지만 base64가 아닌 독립 HTTP URL 반환
  return templateThumbnailUrl; 
}
```

### `?inline`: 크기 제한을 무시하고 Data URI로 번들링

파일 크기가 4KB를 넘더라도 초기 화면 렌더링(First Meaningful Paint)에서 깜빡임 없이 즉시 그려져야 하는 핵심 브랜드 로고나 소형 배지에는 `?inline`을 지정해 `assetsInlineLimit`을 우회할 수 있습니다.

```typescript
// src/components/CriticalBrandLogo.tsx
import brandLogoDataUri from '../assets/brand-logo.svg?inline';

export function BrandLogo() {
  return <img src={brandLogoDataUri} alt="Brand Logo" width={160} height={40} />;
}
```

### `?worker` 및 `?worker&inline`: 웹 워커 인스턴스화

백그라운드 스레드에서 실행할 웹 워커 파일은 `?worker` 접미사로 import하면 Vite가 별도 엔트리 청크로 번들링하고 생성자 클래스를 반환합니다.

```typescript
// src/services/computeBridge.ts
// 별도 청크로 방출되는 워커 생성자
import ComputeWorker from '../workers/heavyComputation.worker?worker';

const worker = new ComputeWorker();
worker.postMessage({ data: [1, 2, 3] });
```

외부 워커 파일 요청 없이 단일 번들에 합쳐야 한다면 `?worker&inline`을 사용해 워커 코드를 `Blob` URL로 감싸 인라인화할 수 있습니다.

---

## 4. Vite 빌드 설정과 TypeScript 타입 선언

### Vite 빌드 설정 구성

프로젝트 전체의 기본 인라인 임계치를 조정하거나 3D 모델(`.gltf`, `.glb`, `.hdr`) 같은 커스텀 확장자를 정적 에셋으로 등록하려면 `vite.config.ts`에서 `assetsInlineLimit`과 `assetsInclude`를 설정합니다.

```typescript
// vite.config.ts
import { defineConfig } from 'vite';

export default defineConfig({
  build: {
    // 기본 4KB에서 8KB로 인라인 임계치 상향 조정
    assetsInlineLimit: 8192,
    rollupOptions: {
      output: {
        // 에셋 출력 네이밍 규칙 일관화
        assetFileNames: 'assets/[name]-[hash][extname]',
        chunkFileNames: 'assets/[name]-[hash].js',
        entryFileNames: 'assets/[name]-[hash].js'
      }
    }
  },
  // 기본 에셋 목록 외의 사용자 확장자 추가
  assetsInclude: ['**/*.gltf', '**/*.glb', '**/*.hdr']
});
```

### TypeScript 타입 선언 확장

Vite의 `vite/client` 타입이 기본 쿼리를 제공하지만, 커스텀 확장자나 특수 패턴에서 TypeScript 컴파일러가 `Cannot find module` 에러를 내지 않도록 `src/vite-env.d.ts`에 ambient module 선언을 명시해 둘 수 있습니다.

```typescript
// src/vite-env.d.ts
/// <reference types="vite/client" />

// ?raw 쿼리가 붙은 모든 파일은 string 타입을 반환
declare module '*?raw' {
  const content: string;
  export default content;
}

// ?url 쿼리가 붙은 파일은 경로 string 반환
declare module '*?url' {
  const src: string;
  export default src;
}

// ?inline 쿼리가 붙은 파일은 data:uri string 반환
declare module '*?inline' {
  const dataUri: string;
  export default dataUri;
}
```

타입 선언은 컴파일러에게 반환 형태만 알려 줄 뿐 실제 번들링 동작을 바꾸지 않으므로, 선언한 타입과 실제 쿼리 동작이 일치하는지 빌드 결과로 함께 확인해야 합니다.

---

## 5. 빌드·개발 서버 검증과 운영 함정

### 프로덕션 빌드 터미널 결과

`pnpm vite build`를 실행해 어떤 파일이 JS 번들에 인라인화되었고 어떤 파일이 `dist/assets/`로 분리되었는지 확인합니다.

![Vite 프로덕션 빌드 시 에셋 쿼리 파라미터 적용 결과 터미널 콘솔](/assets/images/2026-08-14/vite-assets-query-build-terminal.png)
_그림 1. 프로덕션 빌드에서 인라인 리소스가 포함된 JS 번들과 별도 방출된 정적 에셋 출력 비교._

출력 로그에서 확인한 결과는 다음과 같습니다.

- `?raw`로 불러온 `water.frag`와 `?inline`으로 불러온 `small-badge.svg`는 `dist/assets/`에 개별 파일로 생성되지 않고 JS 번들 안에 포함되었습니다.
- `?url`로 지정한 `banner.png`와 일반 대형 에셋은 콘텐츠 해시가 붙은 독립 파일로 방출되었습니다.

### 개발 서버 모듈 응답 검증 (`curl`)

Vite 개발 서버(`http://localhost:5173`)가 떠 있는 상태에서 `curl`로 각 쿼리 경로를 요청해 ESM 래퍼 응답을 확인했습니다.

![Vite 개발 서버 환경에서 curl을 통한 에셋 쿼리 응답 검증 터미널 화면](/assets/images/2026-08-14/vite-assets-serve-network-curl.png)
_그림 2. Vite 개발 서버에서 쿼리 파라미터별 ESM 변환 응답을 `curl`로 확인한 터미널 화면._

- `shader.frag?raw` 요청은 원본 GLSL 소스 문자열을 그대로 내보내는 JS 모듈을 반환합니다.
- `logo.svg?url` 요청은 `export default "/src/assets/logo.svg"` 형태로 정적 경로를 반환합니다.
- `badge.svg?inline` 요청은 `data:` URI 문자열을 내보내는 모듈 코드를 반환합니다.

> **주의 — Base64 용량 팽창과 CSP(`worker-src`) 차단 함정**: `?inline`으로 대용량 이미지를 번들에 넣으면 Base64 인코딩으로 원본 대비 크기가 약 33% 커질 뿐 아니라, JS 번들의 파싱·컴파일 시간이 늘고 개별 파일 HTTP 캐시도 무력화됩니다. 또한 `?worker&inline`은 런타임에 `Blob` URL로 워커를 생성하므로, 프로덕션에 엄격한 Content-Security-Policy(`worker-src 'self'`)가 걸려 있다면 워커 초기화가 차단될 수 있습니다.
{: .prompt-warning }

### 언제 `?inline`이나 `?raw`를 쓰지 말아야 하는가

쿼리 파라미터는 편리하지만 모든 리소스에 남용하면 초기 렌더링 성능이 오히려 나빠집니다.

- **여러 라우트에서 재사용되는 중·대형 이미지와 폰트**: JS 번들에 인라인화하면 앱 코드를 조금만 고쳐도 이미지까지 함께 캐시가 무효화됩니다. 해시가 붙은 독립 정적 파일로 방출해 장기 HTTP 캐시를 활용하는 편이 유리합니다.
- **수십 개의 UI SVG 아이콘**: 아이콘마다 `?raw`나 `?inline`으로 중복 인라인화하면 JS 번들이 빠르게 커집니다. 아이콘 세트가 많다면 [vite-plugin-svg-icons를 활용한 SVG 스프라이트 자동화](/posts/vite-svg-icon-sprite-optimization/)처럼 단일 DOM 심볼 스프라이트로 묶는 편이 효율적입니다.
- **런타임 변수로 파일명이 동적 결정되는 리소스**: 정적 `import` 분석이 불가능한 경로에는 쿼리 파라미터 대신 `public/` 디렉토리 서빙이나 `new URL(`./assets/${name}.png`, import.meta.url)` 패턴을 사용해야 합니다.

---

## 6. 정리

Vite의 명시적 URL 쿼리(`?raw`, `?url`, `?no-inline`, `?inline`, `?worker`)를 활용하면 별도 로더 설정 없이도 코드 위치에서 에셋의 전달 전략을 명확히 통제할 수 있습니다. 요청 수 절감과 JS 번들 크기·캐시 효율 사이의 균형을 잡기 위해 빌드 산출물과 네트워크 응답을 함께 확인하는 습관이 중요합니다.

실무 적용 전에 아래 4가지를 점검해 보시기 바랍니다.

- [ ] `?inline`을 적용한 에셋이 초기 화면에 꼭 필요한 소형 리소스로 제한되어 있으며, 대용량 이미지나 공용 자산의 캐시 효율을 해치지 않는가?
- [ ] 4KB 미만 파일을 독립 HTTP URL로 강제 방출해야 하는 경우 실제 빌드(`dist/assets/`)에서 `data:` URI로 인라인화되지 않았는지(`?no-inline` 필요 여부 포함) 확인했는가?
- [ ] `?worker&inline`을 사용할 때 운영 환경의 Content-Security-Policy(`worker-src blob:`)가 Blob 워커 생성을 허용하는지 검증했는가?
- [ ] 커스텀 확장자(`assetsInclude`)와 쿼리 접미사에 맞는 타입 선언을 `src/vite-env.d.ts`에 유지해 `tsc --noEmit` 오류가 없는가?

{% linkpreview "https://vite.dev/guide/assets.html" %}
