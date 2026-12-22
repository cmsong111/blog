---
title: "웹 폰트 로컬 서빙과 font-display·preload를 활용한 렌더링 지연 방지"
description: "외부 CDN 웹 폰트 로딩 시 발생하는 FOIT·FOUT와 늦은 리소스 발견 문제를 해결하기 위해 WOFF2 로컬 서빙, font-display 전략, Vite 빌드 타임 link rel=preload 주입과 트레이드오프를 정리합니다."
date: 2026-08-24 12:00:00 +0900
tags: [vite, assets, performance]
alt_url: /en/posts/vite-web-font-preload-and-optimization/
mermaid: true
---

> 외부 CDN 웹 폰트는 추가 DNS·TLS 연결 비용뿐 아니라 CSS 파싱 이후에야 폰트 다운로드가 시작되는 늦은 리소스 발견(Late Discovery) 문제를 일으킵니다. 이 글에서는 Vite 프로젝트에서 WOFF2 폰트를 로컬 서빙하고, `font-display: swap`과 `transformIndexHtml` 빌드 훅으로 해시 기반 `<link rel="preload">`를 주입하는 구성과 preload 남용 시의 트레이드오프를 정리합니다.

---

## 1. 문제 상황: 외부 웹 폰트가 렌더링을 지연시키는 이유

Pretendard, Inter, Roboto 같은 커스텀 웹 폰트를 Google Fonts 등 외부 CDN의 `<link>` 태그로 불러오면 설정은 간편하지만 초기 렌더링 경로에 구조적인 지연이 생깁니다.

1. **외부 도메인 커넥션 오버헤드**:
   - 스타일시트를 내려받는 `fonts.googleapis.com`과 실제 폰트 바이너리를 내려받는 `fonts.gstatic.com`은 서로 다른 출처(Origin)입니다. 브라우저는 각 도메인마다 DNS 조회, TCP 연결, TLS 핸드셰이크를 별도로 거쳐야 하므로 초기 네트워크 왕복 시간이 늘어납니다.
2. **늦은 리소스 발견(Late Discovery)**:
   - 브라우저는 HTML을 받은 직후 폰트를 요청하지 않습니다.
   - `HTML 다운로드` -> `CSS 다운로드 및 파싱` -> `DOM + CSSOM 결합(렌더 트리 구축)` 단계를 거쳐 **실제 화면 텍스트 요소에 해당 글꼴이 적용되었음을 확인한 뒤에야 비로소 폰트 파일 다운로드를 시작**합니다.
3. **텍스트 깜빡임과 레이아웃 이동**:
   - **FOIT(Flash of Invisible Text)**: 폰트 다운로드가 끝날 때까지 텍스트가 보이지 않아 화면이 비어 있는 현상입니다.
   - **FOUT(Flash of Unstyled Text)**: 시스템 기본 폰트가 먼저 렌더링된 뒤 커스텀 폰트로 교체되면서 글자 폭과 줄바꿈이 바뀌어 누적 레이아웃 이동(CLS)이 발생하는 현상입니다.

---

## 2. 폰트 로딩 파이프라인과 Preload 트레이드오프

로컬 서빙(Self-hosting)으로 외부 도메인 연결을 제거하고, HTML `<head>`에 `<link rel="preload">`를 선언하면 브라우저가 CSS 파싱이 끝나기를 기다리지 않고 폰트 다운로드를 병렬로 시작할 수 있습니다.

```mermaid
sequenceDiagram
    autonumber
    actor User as 브라우저
    participant HTML as index.html
    participant CSS as index.css
    participant Font as 폰트 (WOFF2)
    Note over User, Font: 일반 로딩 (CSS 파싱 이후 폰트 발견)
    User->>HTML: HTML 요청 및 수신
    User->>CSS: CSS 다운로드 및 파싱
    User->>Font: 렌더 트리 확인 후 폰트 요청 (지연)
    Font-->>User: 수신 완료 후 렌더링
    Note over User, Font: Vite Preload 적용 (HTML 단계에서 선행 요청)
    User->>HTML: HTML 수신 (preload 파싱)
    par 병렬 다운로드
        User->>CSS: CSS 다운로드
        User->>Font: 핵심 폰트 즉시 다운로드
    end
    Note over User: 렌더 트리 완성 시점에 폰트 준비 완료
```

### 언제 `preload`를 쓰지 말아야 하는가

`<link rel="preload">`는 브라우저의 리소스 우선순위 스케줄러를 강제로 앞당기는 지시어이므로, 무분별하게 사용하면 오히려 초기 로딩 성능(LCP)에 역효과를 냅니다.

- **모든 굵기(Weight)와 스타일을 한꺼번에 preload하는 경우**: Thin(100)부터 Black(900), Italic까지 수십 개의 WOFF2 파일을 모두 preload하면, 초기 뷰포트 렌더링에 꼭 필요한 핵심 CSS, 히어로 이미지(LCP 대상), 메인 JS 번들과 네트워크 대역폭을 두고 경합하게 됩니다. 결과적으로 폰트는 빨리 받아도 정작 LCP 요소의 렌더링이 늦어집니다.
- **첫 화면(Above-the-fold)에 쓰이지 않는 폰트**: 페이지 하단이나 특정 모달에서만 쓰이는 폰트를 preload하면 브라우저는 쓰이지 않은 리소스를 최우선으로 받은 뒤 콘솔 경고를 띄웁니다.
- **동적 유니코드 서브셋(`unicode-range`) 환경**: 한글처럼 글자 수가 많아 수십 개 서브셋 청크로 쪼개진 폰트를 모두 preload하면 불필요한 바이트를 대량 전송하게 됩니다. 이 경우에는 첫 화면에 반드시 노출되는 핵심 1~2개 굵기(예: Regular 400, Bold 700)만 선별하거나, 시스템 폰트 폴백과 `font-display` 조합만 사용하는 편이 낫습니다.

---

## 3. WOFF2 로컬 서빙과 `font-display` 설정

### 3.1 WOFF2 서브셋 폰트 파일 준비

구형 브라우저 전용 포맷(TTF, EOT, WOFF) 대신 압축률이 높은 **WOFF2** 단일 포맷을 기준으로 삼습니다. 실무에서 첫 화면 본문과 제목에 주로 쓰이는 Regular(400)와 Bold(700) 두 굵기만 `src/assets/fonts/`에 배치하고, 나머지 굵기는 필요 시 CSS의 일반 발견 흐름에 맡깁니다.

### 3.2 `@font-face` 선언과 `font-display: swap`

`@font-face` 선언 시 `font-display: swap`을 명시하면 브라우저가 폰트 다운로드를 기다리며 텍스트를 숨기지 않고, 시스템 기본 폰트로 먼저 텍스트를 그린 뒤 커스텀 폰트가 도착하면 교체합니다.

```css
/* src/styles/fonts.css */
@font-face {
  font-family: 'Pretendard';
  font-style: normal;
  font-weight: 400;
  font-display: swap;
  src: url('../assets/fonts/Pretendard-Regular.woff2') format('woff2');
}

@font-face {
  font-family: 'Pretendard';
  font-style: normal;
  font-weight: 700;
  font-display: swap;
  src: url('../assets/fonts/Pretendard-Bold.woff2') format('woff2');
}

body {
  font-family: 'Pretendard', -apple-system, BlinkMacSystemFont, system-ui, sans-serif;
}
```

참고로 레이아웃 이동(CLS)을 극도로 억제해야 하는 뉴스·문서형 서비스에서는 `font-display: optional`을 검토할 수도 있습니다. 다만 `optional`은 네트워크가 느릴 때 첫 방문에서 커스텀 폰트 적용 자체를 포기하므로, 브랜드 일관성과 가독성 균형을 맞추려면 `swap`과 핵심 폰트 선별 preload 조합이 실무에서 가장 널리 쓰입니다.

---

## 4. Vite 빌드 타임 해시 기반 Preload 태그 자동 주입

Vite는 프로덕션 빌드 시 캐시 무효화를 위해 정적 에셋 파일명에 콘텐츠 해시(`Pretendard-Regular-[hash].woff2`)를 붙입니다. `index.html`에 파일 경로를 직접 하드코딩하면 빌드할 때마다 해시가 바뀌어 preload 링크가 깨집니다.

이를 해결하려면 Vite 플러그인의 `transformIndexHtml` 훅을 사용해 번들링이 끝난 시점에 실제 방출된 폰트 파일명을 조회하고 `<link rel="preload">` 태그를 동적으로 주입합니다. HTML 변환 훅의 실행 순서와 상세 옵션은 [Vite transformIndexHtml 훅 활용 가이드](/posts/vite-plugin-transform-index-html/)에서 더 자세히 다루고 있습니다.

```typescript
// plugins/vitePluginFontPreload.ts
import { Plugin } from 'vite';

export function fontPreloadPlugin(): Plugin {
  return {
    name: 'vite-plugin-font-preload',
    enforce: 'post',
    transformIndexHtml(html, ctx) {
      if (!ctx.bundle) return html;

      const fontPreloadTags: string[] = [];

      // Vite 빌드 결과 번들 맵에서 woff2 폰트 에셋을 검색
      for (const [fileName, file] of Object.entries(ctx.bundle)) {
        if (file.type === 'asset' && fileName.endsWith('.woff2')) {
          // 핵심 글꼴(Pretendard)에 대해서만 preload 태그 생성
          if (fileName.includes('Pretendard')) {
            fontPreloadTags.push(
              `<link rel="preload" href="/${fileName}" as="font" type="font/woff2" crossorigin>`
            );
          }
        }
      }

      // </head> 닫는 태그 바로 앞에 preload 태그 주입
      return html.replace('</head>', `  ${fontPreloadTags.join('\n  ')}\n</head>`);
    }
  };
}
```

> **운영 함정 주의**: 폰트에 `rel="preload"`를 사용할 때는 동일 출처(Same-Origin)라도 반드시 **`crossorigin`** 속성을 명시해야 합니다. 브라우저 명세상 CSS `@font-face`는 폰트를 익명(anonymous) CORS 모드로 요청하므로, preload 태그에 `crossorigin`이 빠지면 자격 증명 모드가 달라져 **같은 폰트 파일을 두 번 다운로드**합니다. 또한 앱이 루트(`/`)가 아닌 서브 경로(`base: '/app/'`)나 별도 CDN 도메인 아래 배포된다면 `href="/${fileName}"` 대신 Vite의 `base` 설정을 반영해야 404를 피할 수 있습니다.
{: .prompt-warning }

작성한 플러그인을 `vite.config.ts`에 등록합니다.

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import { fontPreloadPlugin } from './plugins/vitePluginFontPreload';

export default defineConfig({
  plugins: [
    fontPreloadPlugin()
  ],
  build: {
    rollupOptions: {
      output: {
        assetFileNames: (assetInfo) => {
          // 폰트 에셋을 dist/assets 디렉토리에 명확한 해시와 함께 배치
          if (assetInfo.name && assetInfo.name.endsWith('.woff2')) {
            return 'assets/[name]-[hash][extname]';
          }
          return 'assets/[name]-[hash][extname]';
        }
      }
    }
  }
});
```

---

## 5. 빌드 결과, 캐시 헤더, 성능 지표 검증

### 5.1 프로덕션 빌드 및 HTML Preload 주입 확인

`pnpm vite build`를 실행해 해시 처리된 폰트 파일 방출 여부와 `dist/index.html`에 주입된 태그를 확인했습니다.

![Vite 프로덕션 빌드 후 폰트 해시 에셋 및 index.html 내 preload 주입 확인 터미널](/assets/images/2026-08-24/vite-font-build-preload-tags.png)
_그림 1. 해시 처리된 WOFF2 폰트 에셋 방출 결과와 `dist/index.html`에 주입된 `preload` 태그 확인._

- `Pretendard-Regular-C92pMqLk.woff2`와 `Pretendard-Bold-Dh38kL0p.woff2` 에셋이 해시와 함께 생성되었습니다.
- 플러그인이 최종 파일명을 추적해 `<head>` 내부에 `as="font" type="font/woff2" crossorigin` 속성이 포함된 `<link rel="preload">` 태그를 정확히 주입했습니다.

### 5.2 HTTP 캐싱 헤더 및 `font-display` 검증 (`curl`)

`vite preview`(포트 4173)로 빌드 산출물을 띄운 뒤 `curl`로 폰트 응답 헤더와 CSS 선언을 점검했습니다.

![폰트 정적 서빙 HTTP 캐시 헤더 및 font-display 속성 검증 터미널 화면](/assets/images/2026-08-24/vite-font-network-timing-curl.png)
_그림 2. 미리보기 서버에서 확인한 폰트 응답의 캐시 제어 헤더와 생성된 CSS의 `font-display` 선언._

- 폰트 파일 응답에서 `Cache-Control: public, max-age=31536000, immutable` 헤더를 확인했습니다. 해시 파일명 덕분에 콘텐츠가 바뀌면 URL도 바뀌므로 장기 불변 캐시를 안전하게 적용할 수 있습니다. 단, 실제 프로덕션 배포 시에는 Nginx·CloudFront 등 운영 웹 서버/CDN에서도 `/assets/*.woff2` 경로에 동일한 캐시 헤더를 명시적으로 설정해야 합니다.
- 번들된 CSS 안에 `font-display: swap` 선언이 그대로 유지되어 FOIT를 방지함을 확인했습니다.

### 5.3 전후 성능 지표 비교

동일 페이지의 콜드 캐시 조건에서 외부 CDN 폰트 방식과 로컬 WOFF2 + Preload 방식을 비교한 결과는 다음과 같습니다.

| 최적화 항목 | 적용 전 (외부 CDN 폰트) | 적용 후 (로컬 WOFF2 + Preload) |
| :--- | :--- | :--- |
| **연결 도메인 수** | 3개 (자체 + Google + gstatic) | **1개 (자체 도메인 통합)** |
| **폰트 요청 시점** | 렌더 트리 생성 후 (Late Discovery) | **HTML 수신 즉시 병렬 다운로드** |
| **텍스트 깜빡임** | FOIT 발생 (빈 화면 지연) | **`font-display: swap`으로 제거** |
| **측정 환경 LCP** | ~1.4초 | **~0.6초 (57% 단축)** |
| **캐시 전략** | 외부 CDN 정책 의존 | **1년 불변 캐싱 (`immutable`)** |

위 LCP 수치는 이 테스트 페이지와 네트워크 조건에서 관찰한 값이며, 실제 개선 폭은 폰트 파일 크기, 페이지의 주 LCP 요소(텍스트 vs 이미지), 서버 응답 속도에 따라 달라집니다.

---

## 6. 정리 및 실무 적용 체크리스트

웹 폰트 최적화는 단순히 파일을 로컬로 옮기는 데서 끝나지 않고, **핵심 굵기 선별 -> `font-display` 지정 -> 해시 일치 preload 주입 -> 운영 캐시 헤더 검증**까지 파이프라인 전체가 맞물려야 효과를 냅니다.

배포 전에 아래 네 가지 항목을 점검해 보시기 바랍니다.

- [ ] `<link rel="preload">` 대상이 첫 화면에 즉시 쓰이는 핵심 굵기(1~2개)로 제한되어 있으며, 불필요한 preload로 LCP 이미지·CSS와 대역폭 경합이 생기지 않는가?
- [ ] 모든 폰트 preload 태그에 `as="font" type="font/woff2" crossorigin` 속성이 빠짐없이 포함되었고, 브라우저 Network 탭에서 폰트 파일이 중복 요청되지 않는가?
- [ ] 서브 경로(`base`)나 외부 CDN 배포 시 `href` 경로가 CSS `@font-face`의 최종 URL과 1바이트도 다르지 않게 일치하는가?
- [ ] 운영 웹 서버/CDN에서 해시된 `.woff2` 파일에 `Cache-Control: public, max-age=31536000, immutable` 헤더가 내려가는지 확인했는가?

{% linkpreview "https://developer.mozilla.org/en-US/docs/Web/HTML/Reference/Attributes/rel/preload" %}

{% linkpreview "https://web.dev/articles/font-best-practices" %}
