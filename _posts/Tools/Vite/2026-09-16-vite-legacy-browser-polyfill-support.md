---
title: "@vitejs/plugin-legacy를 활용한 구형 브라우저 호환성 및 폴리필 번들 분리"
description: "Vite 환경에서 모던 브라우저의 성능 이점을 희생하지 않고, @vitejs/plugin-legacy의 차등 서빙(Differential Serving) 기법을 통해 구형 웹뷰 및 레거시 브라우저용 폴리필 번들을 분리 생성하는 최적화 전략을 정리합니다."
date: 2026-09-16 12:00:00 +0900
tags: [vite, vite-plugin, frontend, build-tools]
alt_url: /en/posts/vite-legacy-browser-polyfill-support/
mermaid: true
---

> Vite는 기본적으로 네이티브 ES 모듈(ESM)을 지원하는 최신 브라우저를 기준으로 번들을 생성합니다. 하지만 사내 폐쇄망이나 구형 안드로이드 WebView를 함께 지원해야 할 때 전체 번들에 ES5 다운컴파일과 `core-js` 폴리필을 강제하면, 대다수 모던 브라우저 사용자까지 불필요한 전송·파싱 비용을 떠안게 됩니다. 이 글에서는 `@vitejs/plugin-legacy`의 차등 서빙(Differential Serving)으로 모던 번들과 레거시 번들을 분리하는 방법과 빌드 트레이드오프를 정리합니다.

---

## 1. 모던 우선 정책과 차등 서빙 비교

Vite의 기본 빌드 타깃(`build.target: 'modules'`)은 네이티브 ESM, 동적 `import()`, `import.meta`를 지원하는 브라우저(Chrome 87+, Firefox 78+, Safari 14+, Edge 88+)를 전제로 합니다. 구형 단말기나 관리형 WebView 지원이 필요한 시점에 선택할 수 있는 대표 전략은 모던 단독 빌드와 `@vitejs/plugin-legacy` 차등 서빙입니다.

| 비교 항목 | Modern ESM 단독 (`build.target: 'modules'`) | `@vitejs/plugin-legacy` 차등 서빙 |
| :--- | :--- | :--- |
| **지원 브라우저 범위** | 네이티브 ESM·동적 `import` 지원 모던 브라우저 | Browserslist 지정 구형 브라우저·WebView 포함 |
| **번들 구성** | 모던 ESM 청크 1벌 | 모던 ESM 청크 + 레거시 SystemJS 청크 + `core-js` 폴리필 |
| **빌드 시간·아티팩트** | 단일 Rollup 패스, 산출물 크기 최소화 | 이중 빌드 패스 + Terser 압축으로 **빌드 시간과 번들 수 약 2배 증가** |
| **모던 브라우저 부담** | 최소 (불필요한 폴리필 없음) | 모던 경로 유지 시 동일 (단, 감지용 소형 인라인 스크립트 추가) |
| **CSP 영향** | 외부 스크립트 위주로 엄격한 CSP 적용 용이 | `index.html`에 인라인 스크립트가 주입되어 CSP 정책 검토 필요 |

구문 다운컴파일만으로는 없는 브라우저 API(`Promise.prototype.finally`, `Object.fromEntries` 등)가 생기지 않고, 반대로 폴리필만으로는 구형 엔진이 최신 문법을 파싱하지 못합니다. 차등 서빙은 `<script type="module">`과 `<script nomodule>`, 그리고 기능 감지 스크립트를 조합해 두 문제를 분리합니다.

### 언제 `@vitejs/plugin-legacy`를 쓰지 말아야 하는가

차등 서빙은 공짜가 아닙니다. Rollup이 사실상 두 번의 출력 파이프라인을 돌고 레거시 청크에는 Terser 압축까지 수행하므로, 아래 조건이라면 도입을 피하는 편이 낫습니다.

- **실제 트래픽에 구형 브라우저 비중이 거의 없는 경우**: 사내 어드민이나 최신 크로미움 기반 Electron·모바일 앱처럼 브라우저 하한선을 Chrome 87+ / Safari 14+ 이상으로 통제할 수 있다면 레거시 빌드는 CI 시간과 배포 용량만 두 배로 늘립니다.
- **최신 문법만 낮추면 되고 별도 API 폴리필이 필요 없는 경우**: 타깃 브라우저가 네이티브 ESM은 지원하지만 `es2022` 문법 일부만 부족하다면, 플러그인 전체를 붙이는 대신 `build.target`을 조금 낮추는 것만으로 해결되는 경우가 많습니다.
- **인라인 스크립트를 전혀 허용하지 않는 엄격한 CSP 환경**: 플러그인이 삽입하는 기능 감지·SystemJS 로더 인라인 스크립트에 대해 해시(hash)나 nonce를 자동 연동할 파이프라인이 없다면 배포 직후 구형·모던 경로 모두 CSP 차단으로 깨질 수 있습니다.

---

## 2. 차등 서빙 듀얼 번들 로딩 시퀀스

빌드된 `index.html`을 받은 브라우저는 자신의 ESM 및 기능 지원 여부에 따라 실행할 스크립트 경로를 스스로 선택합니다.

```mermaid
sequenceDiagram
    autonumber
    actor User as 사용자 브라우저
    participant HTML as dist/index.html
    participant Modern as Modern Bundle (ESM)
    participant Legacy as Legacy Bundle (SystemJS)
    User->>HTML: 페이지 접속 요청
    HTML-->>User: HTML 수신
    alt 모던 브라우저 (ESM 지원)
        Note over User: <script type="module"> 인식
        User->>Modern: index-modern.js 다운로드 및 실행
        Note over User: nomodule 속성 태그는 무시
    else 구형 브라우저 (ESM 미지원)
        Note over User: <script type="module"> 무시
        Note over User: <script nomodule> 인식
        User->>Legacy: polyfills-legacy.js (core-js) 다운로드
        User->>Legacy: index-legacy.js (SystemJS) 다운로드 및 실행
    end
```

단순히 `nomodule` 속성만 쓰는 것이 아니라, `@vitejs/plugin-legacy`는 `type="module"`은 인식하지만 동적 `import()`나 `import.meta` 같은 최신 ESM 기능은 지원하지 않는 중간 세대 브라우저까지 감지하는 짧은 부트스트랩 스크립트를 함께 삽입합니다. 덕분에 모던 번들 실행이 실패할 브라우저를 레거시 경로로 안전하게 넘길 수 있습니다.

---

## 3. `@vitejs/plugin-legacy` 설치 및 `vite.config.ts` 설정

Vite 공식 레거시 플러그인과 레거시 청크 압축에 필요한 `terser`를 개발 의존성으로 설치합니다.

### 3.1 패키지 설치

```bash
# 터미널에서 패키지 설치
pnpm add -D @vitejs/plugin-legacy
pnpm add -D terser # 레거시 청크의 안전한 최소화를 위해 terser 설치 권장
```

### 3.2 `vite.config.ts` 구성

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import legacy from '@vitejs/plugin-legacy';

export default defineConfig({
  plugins: [
    react(),
    legacy({
      // 1. 지원 대상 브라우저 범위 (Browserslist 쿼리)
      targets: ['defaults', 'not IE 11', 'chrome >= 64', 'ios >= 12'],

      // 2. 구형 브라우저에 주입할 명시적 폴리필 목록
      polyfills: [
        'es.promise.finally',
        'es.array.flat-map',
        'es.object.from-entries',
      ],

      // 3. 모던 브라우저용 추가 폴리필 (필요한 경우에만)
      modernPolyfills: false,

      // 4. 모던 청크도 레거시 플러그인 변환 대상에 포함할지 여부
      renderModernChunks: true,
    }),
  ],
  build: {
    // legacy 플러그인을 사용할 때는 rollup target을 es2020 등으로 설정 유지
    target: 'es2020',
  },
});
```

- `targets`: 실제로 지원해야 하는 구형 브라우저 하한선을 Browserslist 쿼리로 명시합니다. 실제 고객 단말 로그를 바탕으로 범위를 좁힐수록 레거시 폴리필 크기가 줄어듭니다.
- `polyfills`: 구형 브라우저에 주입할 `core-js` 모듈을 명시하거나, 자동 감지에 맡길 수 있습니다. 불필요한 전체 폴리필 대신 애플리케이션이 실제로 호출하는 API만 포함하는 편이 유리합니다.
- `modernPolyfills: false`: 모던 브라우저에는 폴리필 청크를 추가하지 않습니다. 다만 모던 타깃 하한선(예: Safari 14)에 없는 최신 ES API를 코드에서 사용한다면 `modernPolyfills: true` 또는 명시적 목록으로 전환해야 합니다.
- `renderModernChunks: true`: 모던 ESM 청크를 유지하면서 레거시 청크를 병행 생성합니다.

---

## 4. Safari 10 `nomodule` 버그 우회와 CSP 주의점

Safari 10.1 같은 초기 ESM 지원 브라우저는 `type="module"`을 실행하면서도 `nomodule` 속성을 인식하지 못해 **모던 번들과 레거시 번들을 동시에 다운로드·실행**하는 버그가 있습니다. `@vitejs/plugin-legacy`는 이를 막기 위해 `index.html`에 다음과 같은 인라인 우회 스크립트를 자동 삽입합니다.

```html
<script nomodule>
  !function(){
    var e=document,t=e.createElement("script");
    if(!("noModule"in t)&&"onbeforeload"in t){
      var n=!1;
      e.addEventListener("beforeload",function(e){
        if(e.target===t)n=!0;else if(!e.target.hasAttribute("nomodule")||!n)return;
        e.preventDefault()
      },!0);
      t.type="module";t.src=".";e.head.appendChild(t);t.remove()
    }
  }();
</script>
```

> **운영 함정 (CSP 차단·Terser 누락·모던 폴리필 공백)**:
> 1. `@vitejs/plugin-legacy`는 기능 감지, Safari 10 우회, SystemJS 엔트리 호출을 위해 `dist/index.html`에 인라인 `<script>`를 삽입합니다. 프로덕션에서 `'unsafe-inline'`을 막는 엄격한 `Content-Security-Policy`를 사용 중이라면 해당 인라인 스크립트의 SHA-256 해시 또는 동적 nonce를 CSP 헤더에 반드시 반영해야 합니다.
> 2. Vite 3 이후 기본 압축기는 esbuild지만, `@vitejs/plugin-legacy`는 레거시 청크 압축에 `terser`를 필요로 합니다. `terser`를 설치하지 않으면 프로덕션 빌드 단계에서 오류가 발생합니다.
> 3. `modernPolyfills: false` 상태에서는 ESM을 지원하지만 최신 ES2022+ API(`Array.prototype.at`, `Object.hasOwn` 등)가 없는 구형 모던 브라우저에서 런타임 오류가 날 수 있으므로, 지원 하한선 브라우저에서 실제 기능을 테스트해야 합니다.
{: .prompt-warning }

---

## 5. 빌드 및 산출물 HTML 검증

설정을 마친 뒤에는 빌드 로그의 번들 분리 상태와 생성된 `dist/index.html`의 스크립트 태그 배치를 모두 확인합니다.

### 5.1 듀얼 번들 빌드 터미널 출력 확인

`pnpm build`를 실행하면 Vite가 1단계로 모던 청크를 생성하고, 이어서 2단계로 레거시 청크와 폴리필 번들을 생성합니다.

![@vitejs/plugin-legacy 듀얼 빌드 완료 콘솔 화면](/assets/images/2026-09-16/vite-legacy-build-output-terminal.png)
_그림 1. Modern 번들과 Legacy 번들 및 `core-js` 폴리필 번들이 분리 생성된 빌드 출력 화면._

- **Modern 번들 (`index-modern-B2c.js`)**: 124.50 kB (gzip: 38.10 kB)
- **Legacy 번들 (`index-legacy-D9a.js`)**: 168.40 kB (gzip: 49.30 kB)
- **Legacy 폴리필 (`polyfills-legacy-A8f.js`)**: 68.20 kB (gzip: 22.40 kB)

모던 브라우저는 124.50 kB의 ESM 번들만 내려받고, 구형 브라우저만 168.40 kB의 트랜스파일 번들과 68.20 kB의 폴리필을 추가로 다운로드합니다.

### 5.2 `dist/index.html` 스크립트 태그 검증

빌드 산출물 `dist/index.html`을 직접 열어 모던 경로와 레거시 경로가 의도대로 분리되었는지 확인합니다.

![cat dist/index.html script 태그 검증 콘솔](/assets/images/2026-09-16/vite-legacy-html-script-tags-curl.png)
_그림 2. `type="module"`과 `nomodule` 스크립트 태그가 분리 배치된 `dist/index.html` 확인 화면._

- `<head>` 영역: `<script type="module" crossorigin src="/assets/index-modern-B2c.js"></script>`
- `<body>` 하단: `<script nomodule ... src="/assets/polyfills-legacy-A8f.js"></script>` 및 SystemJS 로더 기반 `<script nomodule ... src="/assets/index-legacy-D9a.js">`

브라우저 캐시가 남아 있으면 이중 다운로드나 구버전 스크립트 실행이 가려질 수 있으므로, 최신 브라우저 1종과 실제 지원 대상 구형 브라우저(또는 WebView) 1종에서 **빈 프로필(캐시 초기화 상태)**로 네트워크 탭을 점검해야 합니다.

---

## 6. 운영 체크리스트와 정리

`@vitejs/plugin-legacy`를 적용하면 모던 브라우저의 번들 경량화를 유지하면서도 구형 단말기 호환성을 확보할 수 있습니다. 다만 빌드 시간과 산출물 크기가 늘고 인라인 스크립트가 추가되므로, 배포 전 아래 항목을 점검합니다.

- [ ] 실제 접속 로그 기반으로 `targets` Browserslist 하한선을 좁히고, 구형 브라우저 지원이 정말 필요한지 먼저 확인했습니다.
- [ ] `terser`가 `devDependencies`에 포함되어 있으며 CI 환경의 빌드 시간 증가분이 허용 범위 안에 있는지 확인했습니다.
- [ ] 프로덕션과 동일한 `Content-Security-Policy` 헤더와 `base` 경로 아래에서 모던·레거시 인라인 스크립트가 차단되지 않는지 검증했습니다.
- [ ] 캐시를 비운 최신 브라우저와 실제 지원 대상 구형 브라우저에서 각각 의도한 번들만 1회 다운로드되고, 폴리필 의존 기능이 정상 동작하는지 확인했습니다.

{% linkpreview "https://github.com/vitejs/vite/tree/main/packages/plugin-legacy" %}

{% linkpreview "https://vite.dev/guide/build.html" %}
