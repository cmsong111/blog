---
title: "Vite 환경에서 Tailwind CSS v4 아키텍처 도입 및 컴파일 성능 최적화"
description: "Rust 기반 Oxide 엔진과 CSS 우선 설정으로 개편된 Tailwind CSS v4를 Vite 프로젝트에 통합하고, @tailwindcss/vite와 Lightning CSS 기반 빌드 파이프라인의 트레이드오프와 성능을 분석합니다."
date: 2026-08-21 12:00:00 +0900
tags: [vite, css, frontend, performance]
alt_url: /en/posts/vite-tailwind-css-v4-integration/
mermaid: true
---

> Tailwind CSS v4는 기존 JavaScript 기반 PostCSS 플러그인 구조를 벗어나 Rust 기반 Oxide 엔진과 Lightning CSS, 그리고 `@tailwindcss/vite` 전용 플러그인으로 파이프라인을 재설계했습니다. 이 글에서는 Vite 프로젝트에서 Tailwind CSS v4로 마이그레이션하는 설정 절차와 v3 대비 트레이드오프, 그리고 동일 규모 프로젝트에서 측정한 빌드 속도·번들 크기 변화를 정리합니다.

> 이 글의 비교와 벤치마크는 Tailwind CSS v3(PostCSS 파이프라인)와 Tailwind CSS v4(`@tailwindcss/vite`) 구성을 기준으로 작성했습니다.
{: .prompt-info }

---

## 1. 배경: Tailwind CSS v3의 한계와 v4의 아키텍처 전환

유틸리티 퍼스트(Utility-First) CSS 프레임워크인 Tailwind CSS는 컴포넌트 스타일링 속도를 크게 높여 주었지만, 버전 3까지는 빌드 파이프라인 관점에서 구조적인 제약이 있었습니다.

- **JavaScript 런타임 기반 스캔과 JIT**: Node.js 위에서 정규표현식 기반 파서와 대량의 JS 객체를 사용해 유틸리티 클래스를 생성했기 때문에, 모듈 수가 늘어날수록 프로덕션 빌드와 초기 HMR 응답이 점차 느려졌습니다.
- **수동 `content` 경로 관리**: `tailwind.config.js`에 `content: ['./src/**/*.{html,js,ts,jsx,tsx}']`처럼 템플릿 경로를 직접 지정해야 했습니다. 모노레포나 공유 UI 패키지를 추가할 때 경로를 빠뜨리면 빌드 오류가 나지 않은 채 특정 스타일만 누락되는 문제가 자주 발생했습니다.
- **다단계 PostCSS 체인**: `tailwindcss`, `autoprefixer`, `cssnano`를 PostCSS 파이프라인으로 이어 붙여야 최종 프로덕션 CSS를 생성할 수 있었고, 각 단계마다 CSS AST를 반복 파싱하는 비용이 쌓였습니다.

Tailwind CSS v4는 이 병목을 줄이기 위해 컴파일 파이프라인의 중심을 네이티브 엔진과 번들러 통합으로 옮겼습니다.

1. **Oxide 컴파일러 엔진**: 소스 파일에서 클래스 후보를 추출하는 스캐너와 핵심 컴파일 경로를 Rust로 재작성했습니다.
2. **전용 Vite 플러그인(`@tailwindcss/vite`)**: PostCSS 래퍼를 거치지 않고 Vite의 모듈 그래프와 빌드 생명주기에 직접 연결됩니다.
3. **Lightning CSS 내장**: Rust 기반 CSS 트랜스파일러인 Lightning CSS가 벤더 프리픽스, 최신 CSS 문법 변환, 번들 압축을 한 번에 처리합니다.
4. **CSS 우선(CSS-first) 설정**: `tailwind.config.js` 대신 진입점 CSS 파일에서 `@import "tailwindcss";`와 `@theme` 블록으로 디자인 토큰을 선언합니다.

기존 CSS Modules와 스코프 스타일링 전략이 궁금하다면 [Vite 환경에서 CSS Modules 스코프 스타일링 구성](/posts/vite-css-modules-scoped-styling/) 글도 함께 참고할 수 있습니다.

---

## 2. v3 PostCSS 파이프라인과 v4 `@tailwindcss/vite` 비교

v4 파이프라인은 소스 탐지, 유틸리티 생성, CSS 최적화 단계가 단일 플러그인 흐름 안에 통합됩니다.

```mermaid
flowchart TD
    A["소스 코드 (.tsx / .vue)"] --> B["@tailwindcss/vite 플러그인"]
    B --> C["Oxide 스캐너 (자동 후보 탐지)"]
    C --> D["유틸리티 규칙 및 @theme 생성"]
    D --> E["Lightning CSS 변환·압축"]
    E --> F["최종 번들 CSS 출력"]
```

실무에서 마이그레이션을 결정할 때는 단순 빌드 속도뿐 아니라 기존 도구 체인과의 호환성, 브라우저 지원 범위를 함께 비교해야 합니다.

| 비교 항목 | Tailwind CSS v3 (PostCSS) | Tailwind CSS v4 (`@tailwindcss/vite`) |
| :--- | :--- | :--- |
| **스캐너·엔진** | Node.js 기반 JavaScript JIT | Rust 기반 Oxide 스캐너 및 엔진 |
| **Vite 연동 방식** | `postcss.config.js` 경유 | `vite.config.ts`에 `@tailwindcss/vite` 직접 등록 |
| **후처리 도구** | `autoprefixer`, `cssnano` 별도 체이닝 | Lightning CSS 내장(프리픽스·변환·압축 일괄 처리) |
| **테마 설정 위치** | `tailwind.config.js` (JS/TS 객체) | 진입점 CSS 내 `@theme`, `@utility` 선언 |
| **템플릿 경로 탐지** | `content` 글롭 수동 관리 | `.gitignore` 기반 자동 탐지 + 필요 시 `@source` 추가 |
| **브라우저 기준** | 구형 브라우저 호환 범위가 넓음 | `@layer`, `color-mix()` 등 최신 CSS 기능 기준 |

### 언제 바로 전환하지 말아야 하는가

모든 Vite 프로젝트에 Tailwind CSS v4를 즉시 적용하는 것이 정답은 아닙니다. 다음 조건에 해당한다면 마이그레이션 시점을 조정하거나 점진적으로 검토하는 편이 안전합니다.

- **구형 브라우저 지원이 필수인 서비스**: Tailwind CSS v4는 CSS Cascade Layers(`@layer`), `@property`, `color-mix()` 같은 최신 브라우저 기능에 의존합니다. 사내 레거시 환경이나 오래된 모바일 웹뷰(예: 구버전 Safari/Chrome)를 지원해야 한다면 렌더링 깨짐이 발생할 수 있습니다.
- **v3 전용 JS 플러그인·프리셋 의존도가 높은 프로젝트**: 사내 디자인 시스템이 `tailwind.config.js`의 복잡한 JavaScript 플러그인 API나 외부 v3 컴포넌트 라이브러리에 강하게 묶여 있다면, CSS 우선 설정으로 전환하는 비용을 먼저 산정해야 합니다.
- **Sass/Less 전처리기를 Tailwind와 혼용하는 경우**: Tailwind v4는 자체 전처리기 파이프라인을 전제로 하므로, 기존 Sass 믹스인과 혼용된 레거시 스타일시트는 정리 계획을 먼저 세우는 편이 유지보수에 유리합니다.

---

## 3. Vite 프로젝트에 Tailwind CSS v4 적용하기

### 3.1 패키지 설치 및 `vite.config.ts` 설정

기존 v3에서 Tailwind 전용으로만 쓰던 `postcss`, `autoprefixer` 의존성을 정리하고, v4 핵심 패키지와 공식 Vite 플러그인을 설치합니다. 다른 PostCSS 플러그인을 함께 사용 중이라면 해당 플러그인 설정만 남기면 됩니다.

```bash
# Tailwind CSS v4 핵심 및 공식 Vite 플러그인 설치
pnpm add tailwindcss@^4.0.0 @tailwindcss/vite@^4.0.0
```

`vite.config.ts`의 `plugins` 배열에 `tailwindcss()`를 등록합니다.

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import tailwindcss from '@tailwindcss/vite';

export default defineConfig({
  plugins: [
    // Tailwind CSS v4 Oxide 엔진 전용 플러그인 등록
    tailwindcss()
  ]
});
```

### 3.2 CSS 진입점 파일 작성 (`src/styles/app.css`)

기존의 `@tailwind base; @tailwind components; @tailwind utilities;` 세 줄 대신 표준 `@import "tailwindcss";`를 선언합니다. 프로젝트의 색상과 폰트 토큰은 `@theme` 블록에 CSS 커스텀 프로퍼티로 정의하고, 재사용할 커스텀 유틸리티는 `@utility` 디렉티브로 추가합니다.

```css
/* src/styles/app.css */
@import "tailwindcss";

/* v4 테마 토큰 선언 (tailwind.config.js 대체) */
@theme {
  --color-brand-primary: #89b4fa;
  --color-brand-surface: #1e1e2e;
  --color-brand-accent: #fab387;

  --font-sans: 'Pretendard', system-ui, -apple-system, sans-serif;
  --font-mono: 'Menlo', monospace;
}

/* 커스텀 레이어 유틸리티 추가 예시 */
@utility glass-panel {
  background-color: rgba(30, 30, 46, 0.8);
  backdrop-filter: blur(12px);
  border: 1px solid rgba(255, 255, 255, 0.1);
}
```

`@theme`에 `--color-brand-primary`를 선언하면 Tailwind v4가 `text-brand-primary`, `bg-brand-primary`, `border-brand-primary` 같은 유틸리티 클래스를 자동으로 생성합니다. 기존 `tailwind.config.js`와 Tailwind 전용 `postcss.config.js`가 더 이상 필요 없다면 빌드 검증 후 안전하게 제거합니다.

> **운영 함정 주의**: Tailwind v4의 자동 탐지는 `.gitignore`에 포함된 경로와 `node_modules`를 기본적으로 스캔에서 제외합니다. 모노레포의 워크스페이스 패키지나 외부 UI 라이브러리에서 유틸리티 클래스를 사용한다면 진입점 CSS에 `@source "../packages/ui/src";`처럼 명시적으로 경로를 추가해야 스타일 누락을 막을 수 있습니다. 또한 문자열 결합(예: `` `bg-${color}-500` ``)으로 동적 클래스명을 조합하면 스캐너가 정적으로 인식하지 못하므로 반드시 완성된 클래스 문자열을 분기해 사용해야 합니다.
{: .prompt-warning }

---

## 4. 컴포넌트 적용 및 마이그레이션 검증

마이그레이션 직후에는 표준 유틸리티 클래스, `@theme`으로 선언한 브랜드 토큰, 그리고 `@utility` 커스텀 클래스가 모두 최종 CSS에 정상 포함되는지 대표 컴포넌트로 확인합니다.

```tsx
// src/components/DashboardCard.tsx
import React from 'react';

export function DashboardCard() {
  return (
    <div className="glass-panel rounded-2xl p-6 shadow-xl transition hover:scale-[1.02]">
      <h3 className="font-sans text-xl font-bold text-brand-primary">
        시스템 리소스 모니터링
      </h3>
      <p className="mt-2 text-sm text-gray-300">
        Rust 기반 Oxide 컴파일러로 고속 스타일링을 제공합니다.
      </p>
      <button className="mt-4 rounded-lg bg-brand-accent px-4 py-2 font-semibold text-gray-950 transition hover:brightness-110">
        상세 보기
      </button>
    </div>
  );
}
```

이 컴포넌트에서 확인해야 할 검증 포인트는 세 가지입니다.

1. **커스텀 유틸리티 반영**: `glass-panel`의 `backdrop-filter`와 반투명 배경이 개발자 도구 Computed 스타일에 적용되는지 확인합니다.
2. **테마 토큰 매핑**: `text-brand-primary`와 `bg-brand-accent`가 각각 `#89b4fa`, `#fab387` 변수로 해석되는지 점검합니다.
3. **상태 변형(Variant) 동작**: `hover:scale-[1.02]`, `hover:brightness-110`처럼 임의 값(Arbitrary Value)과 인터랙션 변형이 프로덕션 번들에서도 유지되는지 확인합니다.

기존 `tailwind.config.js`를 삭제하기 전에는 프로젝트에서 사용하던 커스텀 폰트, 브레이크포인트, 애니메이션 키프레임, 서드파티 플러그인 목록을 대조해 누락된 규칙이 없는지 점검하는 편이 안전합니다. 빌드가 오류 없이 끝났더라도 특정 클래스가 빠지면 시각적으로만 깨지므로, 주요 화면의 다크/라이트 모드와 반응형 분기까지 함께 확인해야 합니다.

---

## 5. 빌드 속도 벤치마크와 디버그 로그 분석

Tailwind CSS v3(PostCSS 파이프라인)와 Tailwind CSS v4(`@tailwindcss/vite`)의 차이를 확인하기 위해 동일한 컴포넌트 규모에서 프로덕션 빌드 시간과 번들 크기를 측정했습니다.

### 5.1 빌드 속도 벤치마크 (`hyperfine`)

24개 모듈과 140여 개 유틸리티 클래스로 구성된 프로젝트에서 `hyperfine`으로 프로덕션 빌드를 10회 반복 측정한 결과입니다.

![Tailwind CSS v3 대비 v4 빌드 속도 측정 터미널 화면](/assets/images/2026-08-21/vite-tailwind-v4-build-benchmark.png)
_그림 1. 동일 컴포넌트 규모(24개 모듈, 140여 개 유틸리티 클래스)에서 Tailwind v3 PostCSS와 v4 Vite 빌드를 10회 비교 측정한 `hyperfine` 결과._

- **v3 PostCSS 빌드**: 평균 **862.4ms** 소요
- **v4 Oxide 빌드**: 평균 **161.8ms** 소요 (**약 5.33배 빠른 속도**)
- **번들 크기**: Lightning CSS가 미사용 CSS 규칙과 커스텀 프로퍼티를 정리하면서 기존 22.4KB에서 **13.9KB로 약 37.9% 감소**했습니다.

이 수치는 위 테스트 프로젝트와 실행 환경에서 관찰한 결과이며, 실제 단축 폭은 프로젝트의 모듈 수, PostCSS 플러그인 구성, 하드웨어 사양에 따라 달라집니다.

### 5.2 빌드 디버그 로그 및 Lightning CSS 변환 검증

`pnpm vite build --debug vite:css` 플래그로 빌드 내부의 CSS 처리 단계를 확인했습니다.

![Tailwind CSS v4 디버그 로그 및 Lightning CSS 변환 터미널 화면](/assets/images/2026-08-21/vite-tailwind-v4-lightningcss-transform.png)
_그림 2. `vite:css` 디버그 로그로 확인한 Tailwind v4 스캐너 탐지와 Lightning CSS 변환 단계._

로그에서 확인된 핵심 동작은 다음과 같습니다.

- Oxide 엔진이 **4.8ms** 만에 모듈 스캔을 마치고 사용된 **146개**의 유틸리티 클래스를 추출했습니다.
- 내장된 Lightning CSS가 CSS Nesting 문법 언롤링(Unrolling)과 미사용 CSS 커스텀 프로퍼티 정리(1,420개 중 48개 보존)를 한 번에 처리해, 별도의 PostCSS 체인 없이 빌드가 완료되었습니다.

---

## 6. 정리 및 도입 전 체크리스트

Tailwind CSS v4와 `@tailwindcss/vite` 조합은 Rust 기반 스캐너와 Lightning CSS를 Vite 빌드 생명주기에 직접 통합해, 설정 파일과 후처리 파이프라인을 단순화하면서도 빌드 시간을 크게 줄여 줍니다. 다만 구형 브라우저 호환성과 외부 패키지 스캔 범위는 도입 전에 반드시 확인해야 합니다.

실무 프로젝트에 적용하기 전에 아래 항목을 점검해 보시기 바랍니다.

- [ ] 대상 서비스의 지원 브라우저 목록이 Tailwind CSS v4의 최신 CSS 기능(`@layer`, `color-mix()` 등)을 지원하는지 확인했는가?
- [ ] 모노레포 내부 패키지나 외부 UI 컴포넌트 경로가 `.gitignore`/`node_modules` 제외 규칙에 걸리지 않도록 `@source`를 지정했는가?
- [ ] 기존 `postcss.config.js`에 Tailwind 외의 다른 PostCSS 플러그인이 남아 있는지 확인한 뒤 불필요한 의존성만 제거했는가?
- [ ] 프로덕션 빌드(`pnpm vite build --debug vite:css`) 후 `@theme` 토큰, `@utility` 클래스, 반응형·호버 변형이 실제 화면과 번들 CSS에 누락 없이 포함되었는지 검증했는가?

{% linkpreview "https://tailwindcss.com/docs/installation/using-vite" %}

{% linkpreview "https://tailwindcss.com/docs/detecting-classes-in-source-files" %}
