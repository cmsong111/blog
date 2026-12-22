---
title: "transformIndexHtml 훅을 활용한 환경별 메타 태그 및 CDN 스크립트 동적 주입"
description: "Vite의 진입점인 index.html을 조작하는 transformIndexHtml 훅의 구조와 HtmlTagDescriptor 규격을 분석하고, 개발·스테이징·프로덕션 환경에 맞춰 SEO 메타 태그와 CDN 스크립트를 동적으로 주입하는 커스텀 플러그인을 제작합니다."
date: 2026-09-28 12:00:00 +0900
tags: [vite, vite-plugin, seo]
alt_url: /en/posts/vite-plugin-transform-index-html/
mermaid: true
---

> Vite에서 `index.html`은 단순한 결과물 템플릿이 아니라 모듈 의존성 그래프의 진입점(Entry Point)이자 검색 크롤러와 SNS 미리보기 봇이 자바스크립트 실행 전에 읽는 첫 문서입니다. 이 글에서는 `transformIndexHtml` 훅과 `HtmlTagDescriptor` 규격을 사용해 개발·스테이징·프로덕션 환경별로 메타 태그와 외부 스크립트를 안전하게 분기 주입하는 방법과 XSS·CSP 운영 함정을 정리합니다.

---

## 1. 환경별 HTML 주입 방식 비교와 선택 기준

SPA를 운영할 때는 개발 환경 경고 배너, 스테이징 `noindex` 지시자, 프로덕션 전용 OpenGraph·GTM 스크립트처럼 환경에 따라 진입점 HTML을 다르게 구성해야 하는 일이 잦습니다. 이때 선택할 수 있는 대표적인 세 가지 방식의 차이는 다음과 같습니다.

| 비교 항목 | `transformIndexHtml` 훅 | `.env` `%VITE_*%` 치환 | SSR / 엣지 템플릿 렌더링 |
| :--- | :--- | :--- | :--- |
| **처리 시점** | 개발 서버 요청 시 + `vite build` 시 | `index.html` 내 문자열 플레이스홀더 치환 | 매 HTTP 요청마다 서버·엣지에서 렌더링 |
| **조건부 태그 생성** | 환경·옵션에 따라 태그 목록을 프로그래밍으로 분기 | 단순 값 치환만 가능 (조건부 블록 불가) | 요청 헤더·경로·사용자 세션 기반 자유 분기 |
| **구조적 안전성** | `HtmlTagDescriptor`로 DOM 위치(`injectTo`) 보장 | 문자열 치환이라 빈 값일 때 깨진 속성 주의 | 템플릿 엔진 자동 이스케이프 지원 |
| **단일 아티팩트 승격** | 환경별 재빌드 필요 | 환경별 재빌드 필요 | 동일 빌드 아티팩트를 환경 변수만으로 승격 가능 |

단순한 타이틀 문자열만 바꾼다면 [Vite 환경 변수와 모드 설정](/posts/vite-env-and-mode-configuration/)의 `%VITE_APP_TITLE%` 치환으로 충분합니다. 반면 환경에 따라 `<script>`, `<meta>`, 개발 배너 태그 자체를 넣거나 빼야 한다면 `transformIndexHtml` 훅이 훨씬 깔끔합니다.

### 언제 `transformIndexHtml`을 쓰지 말아야 하는가

- **하나의 불변 아티팩트(Build Once, Deploy Anywhere)를 스테이징·프로덕션에 그대로 승격하는 경우**: `transformIndexHtml`은 빌드 타임에 결과를 고정합니다. 동일 컨테이너 이미지를 여러 환경에 배포한다면 HTML에 환경별 추적기나 API 주소를 굽지 말고, 런타임 설정 엔드포인트나 리버스 프록시·엣지 워커에서 주입해야 합니다.
- **요청 URL이나 사용자마다 동적 메타 태그가 달라져야 하는 경우**: 게시글·상품 ID별로 `og:title`과 `og:image`를 다르게 내려주어야 하는 공개 웹 서비스는 빌드 타임 SPA HTML 주입이 아니라 SSR이나 엣지 HTML 재작성이 필요합니다.

---

## 2. `transformIndexHtml` 훅 동작 원리와 `HtmlTagDescriptor` 규격

`transformIndexHtml` 훅은 개발 서버가 `index.html`을 서빙할 때와 `vite build` 시점에 모두 실행됩니다. 반환 형태에 따라 문자열을 직접 바꿀 수도 있고, 구조화된 태그 디스크립터 배열을 돌려줘 Vite가 정확한 위치에 삽입하게 할 수도 있습니다.

```mermaid
flowchart TD
    HookCall["index.html 로드 및 transformIndexHtml 호출"] --> HeadPrepend["head-prepend (charset 등 최우선 태그)"]
    HeadPrepend --> Head["head (meta, title, CSS 링크)"]
    Head --> BodyPrepend["body-prepend (개발 배너 등 본문 상단)"]
    BodyPrepend --> Body["body (메인 모듈 및 외부 스크립트)"]
    Body --> FinalHtml["변환된 HTML 서빙 또는 dist/index.html 출력"]
```

### 2.1 문자열 치환 vs 태그 디스크립터

단순 치환은 아래처럼 짧게 쓸 수 있지만, 주석이나 속성 문자열을 오인해 치환할 위험이 있습니다.

```typescript
transformIndexHtml(html) {
  return html.replace(/<title>(.*?)<\/title>/, '<title>새로운 제목</title>');
}
```

여러 태그를 안전하게 배치하려면 Vite가 공식 제공하는 `HtmlTagDescriptor` 인터페이스를 사용합니다.

```typescript
export interface HtmlTagDescriptor {
  tag: string;
  attrs?: Record<string, string | boolean | undefined>;
  children?: string | HtmlTagDescriptor[];
  injectTo?: 'head' | 'body' | 'head-prepend' | 'body-prepend';
}
```

`order: 'pre'`를 지정하면 Vite의 기본 HTML 변환(모듈 경로 해석·에셋 해싱)보다 먼저 실행되므로, 주입한 로컬 리소스 태그도 Vite 파이프라인의 처리를 그대로 탈 수 있습니다.

---

## 3. `vite-plugin-html-env` 플러그인 구현과 등록

`configResolved` 훅에서 현재 빌드 모드를 확인한 뒤, 개발 환경에서는 `noindex` 메타 태그와 상단 경고 배너를, 프로덕션 환경에서는 OpenGraph 태그와 GTM·CDN 스크립트를 주입하는 플러그인을 구현합니다.

```typescript
// plugins/vite-plugin-html-env.ts
import type { Plugin, HtmlTagDescriptor, IndexHtmlTransformContext } from 'vite';

export interface HtmlEnvOptions {
  siteTitle: string;
  canonicalUrl?: string;
  gtmId?: string;
  enableCdn?: boolean;
}

export function htmlEnvPlugin(options: HtmlEnvOptions): Plugin {
  let isProduction = false;

  return {
    name: 'vite-plugin-html-env',

    configResolved(config) {
      isProduction = config.mode === 'production';
    },

    transformIndexHtml: {
      order: 'pre', // 다른 HTML 변환 플러그인보다 먼저 실행
      handler(html: string, ctx: IndexHtmlTransformContext): HtmlTagDescriptor[] {
        const tags: HtmlTagDescriptor[] = [];

        // 1. 공통 타이틀 태그 설정
        const titleText = isProduction ? options.siteTitle : `[DEV] ${options.siteTitle}`;
        tags.push({
          tag: 'title',
          children: titleText,
          injectTo: 'head',
        });

        if (!isProduction) {
          // 2. 개발 환경 전용: noindex 및 디버그 메타 태그, 경고 배너 주입
          tags.push(
            {
              tag: 'meta',
              attrs: { name: 'robots', content: 'noindex, nofollow' },
              injectTo: 'head',
            },
            {
              tag: 'meta',
              attrs: { name: 'app:env', content: 'development' },
              injectTo: 'head',
            },
            {
              tag: 'meta',
              attrs: { name: 'app:git-branch', content: 'feature/seo-transform' },
              injectTo: 'head',
            },
            {
              tag: 'div',
              attrs: {
                id: 'dev-banner',
                style: 'background:#f38ba8;color:#11111b;text-align:center;font-size:12px;padding:4px;font-weight:bold;',
              },
              children: '⚠️ LOCAL DEVELOPMENT ENVIRONMENT - DO NOT USE FOR PROD DATA',
              injectTo: 'body-prepend',
            }
          );
        } else {
          // 3. 프로덕션 환경 전용: OpenGraph 메타 태그 및 CDN, GTM 주입
          tags.push(
            {
              tag: 'meta',
              attrs: { property: 'og:title', content: options.siteTitle },
              injectTo: 'head',
            },
            {
              tag: 'meta',
              attrs: { property: 'og:type', content: 'website' },
              injectTo: 'head',
            },
            {
              tag: 'meta',
              attrs: { property: 'og:url', content: options.canonicalUrl || 'https://namju.kim' },
              injectTo: 'head',
            },
            {
              tag: 'meta',
              attrs: { property: 'og:image', content: `${options.canonicalUrl}/assets/images/og-main.png` },
              injectTo: 'head',
            }
          );

          if (options.gtmId) {
            tags.push({
              tag: 'script',
              attrs: {
                src: `https://www.googletagmanager.com/gtag/js?id=${options.gtmId}`,
                async: true,
              },
              injectTo: 'head',
            });
          }

          if (options.enableCdn) {
            tags.push({
              tag: 'script',
              attrs: {
                src: 'https://esm.sh/react@18.3.1',
                crossorigin: true,
              },
              injectTo: 'head',
            });
          }
        }

        return tags;
      },
    },
  };
}
```

이제 `vite.config.ts`에 플러그인을 등록합니다.

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import { htmlEnvPlugin } from './plugins/vite-plugin-html-env';

export default defineConfig({
  plugins: [
    htmlEnvPlugin({
      siteTitle: '커밋로그 대시보드',
      canonicalUrl: 'https://namju.kim',
      gtmId: 'G-TRACKER99',
      enableCdn: true,
    }),
  ],
});
```

참고로 `vite build --mode staging`처럼 스테이징 빌드를 별도로 수행한다면 `config.mode === 'production'` 분기 덕분에 프로덕션 GTM이 스테이징에 섞이지 않습니다. 단, 스테이징이 외부에 열려 있다면 `noindex` 메타 태그만으로 접근을 막을 수 없으므로 서버 측 인증(Basic Auth 또는 VPN)을 별도로 두어야 합니다.

---

## 4. 환경별 동작 검증

개발 서버 응답과 프로덕션 빌드 결과물 `dist/index.html`을 각각 열어 태그 주입 결과를 확인합니다.

### 4.1 개발 서버(`npm run dev`)에서의 주입 결과

![Vite 개발 서버 환경에서 transformIndexHtml을 통해 동적 주입된 HTML 태그 확인](/assets/images/2026-09-28/vite-html-transform-dev-inspect.png)
_그림 1. 개발 서버 응답 HTML에 동적 주입된 환경 메타 태그와 디버그 배너 확인 화면._

- `<head>` 영역에 `robots: noindex, nofollow`와 `app:env: development` 메타 태그가 주입되었습니다.
- `<body>` 최상단(`body-prepend`)에 개발 환경 경고 배너 `<div>`가 배치되었습니다.

### 4.2 프로덕션 빌드(`npm run build --mode production`) 검증

![프로덕션 빌드 후 dist/index.html에 최적화 주입된 OpenGraph 및 CDN 스크립트 검증](/assets/images/2026-09-28/vite-html-transform-dist-output.png)
_그림 2. 프로덕션 빌드 결과물 `dist/index.html`에 반영된 OpenGraph 메타 태그와 외부 스크립트._

- 개발 전용 배너와 `noindex` 태그는 모두 제거되었습니다.
- `og:title`, `og:image`, `og:url` 메타 태그와 GTM·CDN 스크립트가 `<head>`에 의도대로 배치되었습니다.

---

## 5. 보안(XSS·CSP) 및 외부 CDN 연동 주의사항

HTML 진입점에 태그를 프로그래밍 방식으로 주입할 때는 보안 정책과 번들러 설정이 어긋나지 않는지 반드시 점검해야 합니다.

> **XSS 및 CSP 운영 함정 주의**:
> 1. **`children` 미이스케이프 XSS 위험**: `HtmlTagDescriptor`의 `children` 문자열은 HTML 이스케이프 없이 그대로 삽입됩니다. 신뢰할 수 없는 쿼리 파라미터, 외부 입력, 검증되지 않은 환경 변수를 `children`이나 인라인 `<script>` 안에 직접 보간하면 즉시 XSS 취약점으로 이어집니다.
> 2. **엄격한 CSP와 인라인 스타일·스크립트 충돌**: 위 예제의 개발 배너처럼 `style="..."` 인라인 속성이나 인라인 `<script>`를 주입하면 `style-src` / `script-src`에서 `'unsafe-inline'`을 차단하는 CSP 환경에서 위반 로그가 발생합니다. 또한 CSP 자체는 `<meta>` 태그보다 웹 서버의 HTTP 응답 헤더로 내려주는 편이 `frame-ancestors`나 `report-uri` 지시자까지 온전히 지원합니다.
> 3. **CDN 스크립트와 `rollupOptions.external` 불일치**: HTML에 CDN `<script>` 태그만 추가한다고 해서 해당 라이브러리가 번들에서 자동으로 빠지지 않습니다. `build.rollupOptions.external`과 브라우저 모듈 해석 방식(Import Map 또는 글로벌 매핑)을 함께 맞추지 않으면 라이브러리가 이중 로드됩니다.
{: .prompt-warning }

그 밖에 `<meta charset="UTF-8">`처럼 브라우저 파서가 문서 최상단에서 즉시 읽어야 하는 태그는 `injectTo: 'head-prepend'`로 우선순위를 보장하고, 여러 플러그인이 동시에 `<title>`을 주입해 중복 태그가 생기지 않도록 소유권을 한 플러그인으로 명확히 한정해야 합니다.

---

## 6. 적용 체크리스트와 정리

`transformIndexHtml`과 `HtmlTagDescriptor`를 활용하면 환경별 HTML 분기를 정규식 치환 없이 안전하게 관리할 수 있습니다. 배포 전 아래 네 가지를 확인합니다.

- [ ] `dev`, `staging`, `production` 각 모드로 실행·빌드해 `noindex`, 개발 배너, GTM, OpenGraph URL이 의도한 환경에만 들어가는지 확인했습니다.
- [ ] `HtmlTagDescriptor`의 `attrs`와 `children`에 신뢰할 수 없는 동적 입력이 보간되지 않으며, 외부 스크립트 도메인이 CSP `script-src` 허용 목록과 일치합니다.
- [ ] CDN 스크립트를 주입하는 경우 `build.rollupOptions.external`과 런타임 로딩 방식이 일치해 이중 번들링이 발생하지 않음을 확인했습니다.
- [ ] 원본 `index.html`과 플러그인 사이에 `<title>`이나 동일 메타 태그가 중복 생성되지 않도록 소유권을 단일화했습니다.

{% linkpreview "https://vite.dev/guide/api-plugin.html" %}

{% linkpreview "https://vite.dev/guide/env-and-mode.html" %}
