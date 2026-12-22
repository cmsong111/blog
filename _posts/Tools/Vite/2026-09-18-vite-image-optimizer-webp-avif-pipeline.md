---
title: "vite-plugin-image-optimizer를 활용한 빌드 타임 WebP·AVIF 이미지 변환"
description: "Vite 빌드 파이프라인에서 vite-plugin-image-optimizer와 Sharp를 활용하여 PNG, JPG, SVG 이미지를 무손실/고효율 압축하고, 차세대 이미지 포맷인 WebP 및 AVIF로 자동 변환하여 LCP를 극대화하는 방법을 다룹니다."
date: 2026-09-18 12:00:00 +0900
tags: [vite, assets, performance, compression]
alt_url: /en/posts/vite-image-optimizer-webp-avif-pipeline/
mermaid: true
---

> 랜딩 페이지나 이커머스 화면에서 초기 전송량의 상당 부분은 자바스크립트가 아니라 고해상도 히어로 이미지가 차지합니다. 원본 PNG·JPEG 파일을 그대로 배포하면 Core Web Vitals의 핵심 지표인 LCP(Largest Contentful Paint)가 크게 밀립니다. 이 글에서는 `vite-plugin-image-optimizer`, `sharp`, `svgo`를 결합해 정적 이미지를 포맷별로 압축하고 `<picture>` 요소로 AVIF·WebP·원본 폴백을 안전하게 서빙하는 파이프라인과 트레이드오프를 정리합니다.

---

## 1. 이미지 포맷 효율과 빌드 타임 최적화 vs 이미지 CDN 비교

구글 Core Web Vitals 기준에서 양호한 **LCP** 목표치는 2.5초 이내입니다. 전송량을 줄이려면 먼저 페이지에 필요한 실제 해상도로 이미지를 리사이징하고, 그다음 브라우저가 지원하는 고효율 코덱을 우선 제공해야 합니다.

| 이미지 포맷 | 주요 특징 | 주 용도 |
| :--- | :--- | :--- |
| **PNG / JPEG** | 범용 레거시 포맷, 모든 브라우저 지원 | 투명 그래픽(PNG) 및 사진(JPEG)의 호환성 폴백 |
| **WebP** | 알파 채널 투명도와 손실·무손실 압축 모두 지원 | 넓은 브라우저 호환성을 갖춘 경량 대체 포맷 |
| **AVIF** | AV1 코덱 기반 차세대 포맷, 고압축률 강점 | 목표 해상도에서 화질·용량 이점이 확인된 최우선 후보 |

정적 이미지를 최적화하는 시점은 크게 **빌드 타임 파이프라인**과 **이미지 CDN 동적 변환**으로 나뉩니다.

| 비교 항목 | 빌드 타임 최적화 (`vite-plugin-image-optimizer`) | 이미지 CDN (Cloudflare Images, Imgix 등) |
| :--- | :--- | :--- |
| **변환 시점** | CI/CD 빌드 단계에서 Sharp·SVGO가 일괄 처리 | 첫 요청 시 엣지에서 리사이징·포맷 변환 후 캐싱 |
| **인프라 비용** | 추가 월 과금 없음 (정적 호스팅만 필요) | 변환·전송량·저장 공간 기반 종량 과금 |
| **적용 대상** | 저장소에 포함된 고정 UI·브랜드·랜딩 이미지 | 사용자 업로드 이미지, 대용량 상품 카탈로그 |
| **CI 빌드 부담** | 이미지 수와 AVIF `effort`에 비례해 빌드 시간 증가 | 빌드 파이프라인 부담 없음 |

### 언제 빌드 타임 이미지 최적화를 쓰지 말아야 하는가

- **사용자 업로드나 CMS에서 동적으로 들어오는 이미지**: 빌드 시점에 파일이 존재하지 않으므로 Vite 파이프라인으로 처리할 수 없습니다. 이미지 CDN이나 백엔드 비동기 워커로 처리해야 합니다.
- **수천 장 이상의 고해상도 상품·갤러리 이미지**: 매 CI 빌드마다 Sharp로 AVIF 인코딩을 반복하면 빌드 시간과 메모리 사용량이 급증합니다. 캐시 전략이 없는 CI라면 이미지 CDN이나 별도 자산 파이프라인이 훨씬 안정적입니다.
- **뷰포트별 다중 해상도(`320w`, `640w`, `1280w`)가 즉석에서 필요한 경우**: 빌드 타임에 모든 해상도와 포맷 조합을 미리 생성하면 배포 아티팩트 파일 수가 기하급수적으로 늘어납니다.

---

## 2. 포맷 생성과 빌드 타임 최적화의 역할 분리

`vite-plugin-image-optimizer`는 빌드 입력에 포함된 이미지를 `sharp`와 `svgo` 옵션에 맞춰 포맷별로 압축합니다. 원본 PNG 한 장에서 `.avif`와 `.webp` 파생 파일을 새로 만들어 함께 배포하려면, 빌드 직전 스크립트(`sharp(input).avif(...).toFile(...)` 등)로 포맷별 파생본을 생성해 두고 Vite 빌드 단계에서 일괄 최적화하는 흐름으로 역할을 나누는 것이 명확합니다.

```mermaid
flowchart TD
    SRC["원본 이미지 (PNG / JPG / SVG)"] --> GEN["WebP·AVIF 파생 포맷 생성"]
    GEN --> OPT["Sharp·SVGO 포맷별 압축"]
    SRC --> OPT
    OPT --> DIST["dist/assets/images 산출물 배포"]
    DIST --> B["브라우저 picture 요소로 최적 포맷 선택"]
```

이렇게 역할을 분리하면 원본 폴백 파일과 차세대 포맷 파생본이 동일한 빌드 산출물 디렉토리에 함께 놓이고, SVGO는 벡터 로고의 불필요한 메타데이터만 안전하게 정리합니다.

---

## 3. `vite-plugin-image-optimizer` 설치 및 설정

Node.js 환경에서 래스터 이미지를 처리하는 `sharp`와 SVG 최적화 엔진 `svgo`를 플러그인과 함께 설치합니다.

### 3.1 패키지 설치

```bash
# 터미널에서 패키지 설치
pnpm add -D vite-plugin-image-optimizer sharp svgo
```

### 3.2 `vite.config.ts` 파이프라인 구성

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import { ViteImageOptimizer } from 'vite-plugin-image-optimizer';

export default defineConfig({
  plugins: [
    react(),
    ViteImageOptimizer({
      // 대상 파일 확장자 정규식
      test: /\.(jpe?g|png|gif|tiff|webp|svg|avif)$/i,
      includePublic: true, // public 폴더의 정적 이미지도 최적화 대상에 포함
      logStats: true,      // 빌드 콘솔에 압축률 통계 상세 출력

      // 포맷별 최적화 파라미터 세부 설정
      png: {
        quality: 85,
        compressionLevel: 8,
      },
      jpeg: {
        quality: 80,
        progressive: true,
      },
      webp: {
        lossless: false,
        quality: 80,
      },
      avif: {
        lossless: false,
        quality: 75,
        effort: 5, // 압축 알고리즘 연산 깊이 (0~9)
      },
      svg: {
        multipass: true,
        plugins: [
          {
            name: 'preset-default',
            params: {
              overrides: {
                removeViewBox: false, // 반응형 크기 조절을 위해 viewBox는 유지
              },
            },
          },
          'sortAttrs',
          {
            name: 'addAttributesToSVGElement',
            params: {
              attributes: [{ xmlns: 'http://www.w3.org/2000/svg' }],
            },
          },
        ],
      },
    }),
  ],
});
```

- `includePublic: true`: `src/assets/`뿐 아니라 `public/` 아래 정적 이미지까지 최적화 범위에 포함합니다.
- `avif.effort: 5`: AVIF 인코더 연산 깊이(0~9)는 높을수록 용량이 미세하게 줄지만 CPU 시간이 급격히 늘어납니다. 4~5 수준에서 시작해 빌드 시간과 용량 절감 폭을 비교하는 편이 실용적입니다.
- `removeViewBox: false`: SVGO 기본 프리셋에서 `viewBox`를 제거하면 CSS로 반응형 크기를 조절할 때 SVG 비율이 깨지므로 반드시 유지합니다.

---

## 4. `<picture>` 태그 마크업과 LCP 로딩 주의점

생성한 AVIF·WebP·원본 폴백을 브라우저 지원 여부에 따라 선택하게 하려면 HTML5 `<picture>` 요소를 사용합니다.

```tsx
// src/components/OptimizedImage.tsx
import React from 'react';

interface OptimizedImageProps {
  name: string; // 예: 'hero-banner'
  alt: string;
  className?: string;
}

export const OptimizedImage: React.FC<OptimizedImageProps> = ({
  name,
  alt,
  className,
}) => {
  return (
    <picture className={className}>
      {/* 1순위: 최신 브라우저용 고압축 AVIF */}
      <source
        type="image/avif"
        srcSet={`/assets/images/${name}.avif`}
      />
      {/* 2순위: 대부분의 모던 브라우저용 WebP */}
      <source
        type="image/webp"
        srcSet={`/assets/images/${name}.webp`}
      />
      {/* 3순위: 구형 브라우저 fallback용 기본 원본 이미지 */}
      <img
        src={`/assets/images/${name}.png`}
        alt={alt}
        loading="lazy"
        decoding="async"
      />
    </picture>
  );
};
```

브라우저는 위에서 아래로 `<source>`의 `type`을 검사해 자신이 디코딩할 수 있는 첫 번째 후보만 내려받습니다. AVIF를 지원하면 248KB의 `hero-banner.avif`를, WebP만 지원하면 384KB의 `hero-banner.webp`를, 둘 다 지원하지 않으면 `<img>`의 원본 PNG를 요청합니다.

> **LCP 지연 및 경로 함정 주의**:
> 1. **LCP 히어로 이미지에 `loading="lazy"` 금지**: 위 재사용 컴포넌트는 본문 하단 이미지를 기준으로 `loading="lazy"`를 적용했습니다. 첫 화면(Above-the-fold)의 LCP 후보 배너에 `loading="lazy"`를 그대로 두면 브라우저가 레이아웃 계산 후 요청을 지연시켜 오히려 LCP가 악화됩니다. 히어로 이미지에는 `loading="eager"`와 `fetchPriority="high"`를 사용하세요.
> 2. **서브 경로 배포 시 절대 경로 주의**: `/assets/images/...` 경로는 사이트가 도메인 루트(`/`)에서 서빙된다고 가정합니다. Vite `base` 옵션으로 서브 디렉토리에 배포한다면 `import.meta.env.BASE_URL`을 접두사로 조합해야 404를 피할 수 있습니다.
> 3. **손실 압축 화질 점검**: 위 설정은 WebP(`quality: 80`)와 AVIF(`quality: 75`)에 손실 압축(`lossless: false`)을 사용합니다. 텍스트가 포함된 UI 스크린샷이나 날카로운 로고는 아티팩트가 생길 수 있으므로 사진과 그래픽의 압축 기준을 따로 검증해야 합니다.
{: .prompt-warning }

---

## 5. 프로덕션 빌드 및 산출물 검증

빌드 콘솔 리포트와 실제 `dist/assets/images` 디렉토리 산출물, 그리고 브라우저의 선택 결과를 함께 확인합니다.

### 5.1 빌드 콘솔 통계 리포트

`pnpm build`를 실행해 이미지 최적화 파이프라인이 각 파일에서 줄인 용량을 확인합니다.

![vite-plugin-image-optimizer 압축 결과 콘솔 화면](/assets/images/2026-09-18/vite-image-optimizer-terminal-summary.png)
_그림 1. Sharp 및 SVGO 엔진을 통해 빌드 타임에 감축된 이미지 용량 통계 콘솔 화면._

- `hero-banner.png`: 2,450.12 kB → **384.20 kB (-84.32%)**
- `feature-mockup.jpg`: 1,280.40 kB → **192.10 kB (-85.00%)**
- `app-logo.svg`: 68.50 kB → **21.30 kB (-68.91%)**
- `partner-brands.png`: 840.20 kB → **145.80 kB (-82.65%)**

기록된 빌드 기준으로 전체 4.64MB였던 정적 이미지 에셋이 **743.4kB**로 약 3.9MB 줄어들었습니다.

### 5.2 `dist` 디렉토리 산출물 확인

터미널에서 `dist/assets/images`를 조회해 파생 포맷 파일이 정상 생성되었는지 점검합니다.

![dist 산출물 WebP 및 AVIF 파일 용량 CLI 점검 화면](/assets/images/2026-09-18/image-assets-dist-verification-terminal.png)
_그림 2. `dist/assets/images` 디렉토리에 생성된 AVIF, WebP, SVG 산출물 확인 화면._

- `hero-banner.avif`: 248KB
- `hero-banner.webp`: 384KB
- `app-logo.min.svg`: 21KB

`file` 명령어로 메타데이터를 확인하면 `hero-banner.avif`가 10-bit AVIF 컨테이너로 정상 인코딩된 것을 볼 수 있습니다. 배포 후에는 브라우저 DevTools에서 `document.querySelector('picture img').currentSrc`와 네트워크 워터폴을 확인해 실제 지원 브라우저가 의도한 AVIF·WebP 파일을 선택하는지 검증합니다.

---

## 6. 운영 체크리스트와 정리

정적 브랜드·랜딩 이미지를 Vite 빌드 단계에서 최적화하면 별도 이미지 CDN 비용 없이도 초기 전송량을 크게 줄일 수 있습니다. 배포 전 아래 네 가지를 점검합니다.

- [ ] 원본 이미지의 해상도가 실제 렌더링 크기에 맞는지 먼저 점검하고, 손실 압축 후 텍스트·로고 화질 저하가 없는지 육안 확인했습니다.
- [ ] 첫 화면 LCP 후보 이미지에는 `loading="lazy"` 대신 `loading="eager"`(필요 시 `fetchPriority="high"`)가 적용되어 있습니다.
- [ ] `dist/assets/images`에 `.avif`, `.webp`, 원본 폴백 파일이 모두 존재하고, 웹 서버가 `image/avif`와 `image/webp` MIME 타입으로 응답합니다.
- [ ] CI 빌드 시간과 메모리 사용량이 `avif.effort` 설정 때문에 과도하게 늘어나지 않는지 확인했습니다.

{% linkpreview "https://github.com/FatehAK/vite-plugin-image-optimizer" %}

{% linkpreview "https://sharp.pixelplumbing.com/" %}
