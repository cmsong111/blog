---
title: "vite-plugin-svg-icons를 활용한 SVG 스프라이트 자동화 및 번들 최적화"
description: "수십 개의 개별 SVG 아이콘 요청으로 인한 네트워크 병목을 해결하기 위해 vite-plugin-svg-icons를 도입하여 단일 DOM 스프라이트로 결합하고 타입 세이프한 SvgIcon 컴포넌트를 구축하는 최적화 과정을 다룹니다."
date: 2026-08-17 12:00:00 +0900
tags: [vite, assets, performance]
alt_url: /en/posts/vite-svg-icon-sprite-optimization/
mermaid: true
---

> 프론트엔드 대시보드나 관리자 화면에서 수십 개의 SVG 아이콘을 개별 파일로 불러오면 네트워크 요청이 늘어나고, 반대로 모든 아이콘을 컴포넌트 코드로 변환하면 JS 번들이 빠르게 커집니다. 이 글에서는 `vite-plugin-svg-icons`로 로컬 SVG 디렉토리를 단일 DOM 심볼 스프라이트로 자동 번들링하는 파이프라인과 Vue 3 `SvgIcon` 컴포넌트 구성, 38개 아이콘 기준 빌드 검증 결과, 그리고 스프라이트를 쓰지 말아야 할 기준까지 정리합니다.

> 본문의 예제는 Vite, Vue 3, TypeScript, `vite-plugin-svg-icons` 환경을 기준으로 작성했습니다.
{: .prompt-info }

---

## 1. 대규모 SVG 아이콘 관리 방식 비교와 트레이드오프

관리자 콘솔이나 대시보드에서는 사이드바 내비게이션, 테이블 액션 버튼, 상태 배지 등에 수십 개 이상의 SVG 아이콘을 반복해서 배치합니다. 프론트엔드에서 SVG를 서빙하는 방식은 크게 세 가지로 나뉩니다.

1. **`<img>` 태그로 개별 파일 서빙 (`<img src="/icons/user.svg">`)**: 브라우저 이미지 캐시를 그대로 활용하고 JS 번들에 벡터 데이터를 섞지 않는 장점이 있습니다. 하지만 캐시가 비어 있을 때 아이콘 수만큼 HTTP 요청이 발생하고, 외부 이미지 내부의 `<path>`에 부모 요소의 CSS `color`나 `fill`을 직접 적용할 수 없습니다.
2. **SVG를 컴포넌트로 변환 (`@svgr/rollup`, `vite-plugin-vue-svg`)**: `props`와 CSS로 색상·크기를 자유롭게 제어할 수 있습니다. 대신 아이콘 벡터 데이터가 JS 컴포넌트 코드로 트랜스파일되므로, 초기 진입 화면에서 수십 개 아이콘을 한꺼번에 import하면 JS 번들 크기와 파싱 비용이 커집니다.
3. **SVG 심볼 스프라이트 (`<svg><use href="#icon-id" /></svg>`)**: 모든 SVG를 `<symbol id="...">` 요소로 묶은 단일 스프라이트 시트를 DOM에 한 번 등록하고, 필요한 위치마다 `<use>` 태그로 참조합니다. 아이콘별 HTTP 요청을 없애면서 `currentColor`로 동적 색상 제어도 가능합니다.

세 가지 방식의 특성을 비교하면 다음과 같습니다.

| 구분 | 개별 SVG 서빙 (`<img>`) | 컴포넌트화 (`@svgr` 등) | SVG 스프라이트 (`vite-plugin-svg-icons`) |
| :--- | :--- | :--- | :--- |
| **HTTP 요청 수** | 미캐시 아이콘마다 개별 발생 | 0회 (import한 JS 청크에 포함) | **0회 (초기 등록 모듈로 일괄 주입)** |
| **JS 번들 크기 영향** | 없음 | 큼 (컴포넌트 AST 코드 누적) | **낮음 (SVGO 압축 XML 심볼 문자열)** |
| **CSS 색상 제어** | 불가 (`filter` 우회 필요) | 자유로움 (`props` / CSS) | **`currentColor` 상속으로 제어 가능** |
| **적합한 자산 성격** | 대형 일러스트, 독립 캐싱 이미지 | 희귀 라우트의 동적 애니메이션 SVG | **대시보드·네비게이션 공용 UI 아이콘 세트** |

문제는 아이콘이 추가되거나 디자이너가 에셋을 수정할 때마다 스프라이트 XML을 수작업으로 합치기 어렵다는 점입니다. `vite-plugin-svg-icons`를 도입하면 이 과정을 빌드 파이프라인 안에서 자동화할 수 있습니다.

---

## 2. `vite-plugin-svg-icons` 파이프라인과 동작 원리

`vite-plugin-svg-icons`는 지정한 디렉토리의 개별 SVG 파일을 스캔해 SVGO로 불필요한 메타데이터를 제거한 뒤, `<symbol>` 스프라이트 시트를 생성해 가상 모듈(`virtual:svg-icons-register`)로 노출합니다.

```mermaid
flowchart TD
    A["로컬 SVG 디렉토리 (src/assets/icons/*.svg)"] --> B["디렉토리 스캔 및 감시 (Chokidar)"]
    B --> C["SVGO 최적화 및 불필요 속성 제거"]
    C --> D["단일 symbol 스프라이트 시트 생성"]
    D --> E["virtual:svg-icons-register DOM 마운트"]
    E --> F["SvgIcon 컴포넌트 (use 태그 참조)"]
```

개발 서버에서는 Chokidar 기반 파일 감시가 동작해 `src/assets/icons`에 새 SVG를 넣거나 기존 파일을 수정하면 가상 모듈을 무효화하고 스프라이트 시트를 즉시 갱신합니다.

---

## 3. 실무 구현: 플러그인 설정, `SvgIcon` 컴포넌트, 타입 안전성

### Step 1. 의존성 설치 및 `vite.config.ts` 등록

먼저 플러그인을 개발 의존성으로 설치합니다.

```bash
pnpm add -D vite-plugin-svg-icons
```

`vite.config.ts`에서 아이콘 디렉토리의 절대 경로, 심볼 ID 규칙(`icon-[dir]-[name]`), SVGO 옵션을 등록합니다. 하위 폴더명(`[dir]`)을 ID 패턴에 포함해 두면 서로 다른 폴더에 같은 파일명이 있어도 ID 충돌을 막을 수 있습니다.

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import path from 'path';
import { createSvgIconsPlugin } from 'vite-plugin-svg-icons';

export default defineConfig({
  plugins: [
    createSvgIconsPlugin({
      // 아이콘 파일들이 위치한 디렉토리 절대 경로 지정
      iconDirs: [path.resolve(process.cwd(), 'src/assets/icons')],
      // 생성될 symbol id 포맷 (기본: icon-[dir]-[name])
      symbolId: 'icon-[dir]-[name]',
      // SVGO 최적화 옵션 커스텀
      svgoOptions: {
        plugins: [
          {
            name: 'removeAttrs',
            params: {
              // currentColor 스타일 상속을 위해 하드코딩된 fill 속성 제거
              attrs: '(stroke|fill)'
            }
          }
        ]
      },
      // DOM에 주입될 부모 SVG 컨테이너 id
      customDomId: '__svg__icons__dom__'
    })
  ]
});
```

### Step 2. 진입점에 가상 모듈 등록

애플리케이션 진입 파일(`src/main.ts`)에서 `virtual:svg-icons-register`를 import합니다. 번들러가 이 가상 모듈을 생성된 스프라이트 등록 코드로 치환해 런타임에 `document.body`에 숨겨진 SVG 컨테이너를 마운트합니다.

```typescript
// src/main.ts
import { createApp } from 'vue';
import App from './App.vue';

// SVG 스프라이트 등록 가상 모듈 (런타임에 document.body에 마운트됨)
import 'virtual:svg-icons-register';

createApp(App).mount('#app');
```

### Step 3. 재사용 가능한 `SvgIcon` 컴포넌트 작성

Vue 3 기준 공용 컴포넌트 예제입니다(React 환경에서도 동일한 구조의 JSX로 작성할 수 있습니다). 이 컴포넌트는 장식용(`aria-hidden="true"`)으로 선언되어 있으므로, 아이콘만으로 동작을 전달하는 버튼에서는 바깥 `<button>`에 `aria-label`을 반드시 부여해야 합니다.

```vue
<!-- src/components/SvgIcon.vue -->
<template>
  <svg :class="['svg-icon', className]" :style="iconStyle" aria-hidden="true">
    <use :xlink:href="symbolId" :fill="color" />
  </svg>
</template>

<script setup lang="ts">
import { computed } from 'vue';

interface Props {
  // src/assets/icons 아래의 파일명 (예: 'dashboard', 'user')
  name: string;
  prefix?: string;
  color?: string;
  size?: number | string;
  className?: string;
}

const props = withDefaults(defineProps<Props>(), {
  prefix: 'icon',
  color: 'currentColor',
  size: 20,
  className: ''
});

const symbolId = computed(() => `#${props.prefix}-${props.name}`);

const iconStyle = computed(() => {
  const s = typeof props.size === 'number' ? `${props.size}px` : props.size;
  return {
    width: s,
    height: s,
    verticalAlign: '-0.15em',
    overflow: 'hidden'
  };
});
</script>

<style scoped>
.svg-icon {
  display: inline-block;
  outline: none;
}
</style>
```

### Step 4. TypeScript 유니온 타입으로 오타 차단

`<use>` 참조는 존재하지 않는 심볼 ID를 가리켜도 JavaScript 예외를 던지지 않고 빈 공간으로 조용히 실패합니다. 아래처럼 허용된 아이콘 이름을 유니온 타입으로 선언하고 `Props.name`을 `IconName`으로 좁히면 오타를 컴파일 단계에서 잡을 수 있습니다.

```typescript
// src/types/icon.d.ts
export type IconName = 
  | 'dashboard'
  | 'user-avatar'
  | 'settings'
  | 'notification'
  | 'arrow-right';
```

---

## 4. 프로덕션 빌드 및 개발 서버 DOM 검증

### 프로덕션 빌드 터미널 결과

`pnpm vite build`를 실행해 스프라이트 집계와 SVGO 압축 결과를 확인했습니다.

![vite-plugin-svg-icons 적용 후 프로덕션 빌드 요약 터미널 콘솔](/assets/images/2026-08-17/vite-svg-icons-build-summary.png)
_그림 1. SVG 아이콘 38개를 SVGO로 최적화해 단일 스프라이트로 집계한 프로덕션 빌드 요약._

측정된 빌드 로그를 확인하면 다음과 같습니다.

- `src/assets/icons` 디렉토리의 **38개 개별 SVG 파일**이 빌드 파이프라인에서 집계되었습니다.
- SVGO 최적화를 거치며 원본 **48.6KB**였던 아이콘 데이터가 **14.2KB의 단일 심볼 시트로 약 70.8% 압축**되었습니다.
- `dist/assets/`에 38개의 개별 SVG 파일이 생성되지 않아 아이콘당 개별 HTTP 요청이 제거되었습니다.

### 개발 서버 DOM 및 컴포넌트 렌더링 검증

로컬 개발 서버에서 스프라이트 컨테이너 등록 상태와 `SvgIcon` 참조 구조를 확인했습니다.

![Vite 개발 서버 환경에서 SVG 스프라이트 DOM 구조 및 SvgIcon 검증 콘솔](/assets/images/2026-08-17/vite-svg-sprite-dom-inspect.png)
_그림 2. `__svg__icons__dom__` 컨테이너에 등록된 `<symbol>` 요소와 `SvgIcon` 참조 구조 확인 결과._

`document.body` 상단에 `id="__svg__icons__dom__"` 컨테이너가 마운트되고, 하위에 각 아이콘이 고유 ID를 가진 `<symbol>` 요소로 등록되었습니다. 컴포넌트는 `<use xlink:href="#icon-dashboard">` 형태로 해당 심볼을 참조합니다.

---

## 5. 운영 함정과 SVG 스프라이트를 쓰지 말아야 할 때

> **주의 — `removeAttrs: '(stroke|fill)'` 전역 적용 시 다색 아이콘 손상**: Figma 등 디자인 툴에서 내보낸 단색 아이콘은 `fill="#000000"`이 하드코딩되어 있어 CSS `color` 상속을 막습니다. 하지만 `svgoOptions`에서 `removeAttrs`를 전체 아이콘 폴더에 일괄 적용하면 다색(Multi-color) 브랜드 아이콘이나 의도적인 `fill="none"` 선형(Stroke) 아이콘까지 색상이 깨집니다. 단색 아이콘(`src/assets/icons/mono/`)과 다색 아이콘(`src/assets/icons/color/`) 디렉토리를 분리해 SVGO 규칙을 차등 적용해야 합니다.
{: .prompt-warning }

### 언제 DOM SVG 스프라이트를 쓰지 말아야 하는가

DOM 스프라이트는 공통 UI 아이콘에 강하지만 모든 SVG 자산의 정답은 아닙니다.

- **대형 일러스트·배너·복잡한 지도 SVG**: 용량이 큰 벡터 그래픽을 `virtual:svg-icons-register`에 포함하면 해당 일러스트가 없는 페이지에서도 초기 진입 JS에 포함되어 다운로드·파싱 비용을 낭비합니다. 대형 SVG는 [Vite 정적 에셋 쿼리 파라미터 활용](/posts/vite-static-assets-query-parameters/)처럼 독립 정적 파일 URL로 방출해 지연 로딩(`loading="lazy"`)과 브라우저 HTTP 캐시를 활용하는 편이 맞습니다.
- **수백 개 중 대부분이 희귀 페이지에만 쓰이는 아이콘 카탈로그**: `iconDirs`에 넣은 파일은 진입 시점에 전부 스프라이트 모듈에 실립니다. 특정 관리자 하위 화면에서만 쓰는 수십 개 아이콘은 별도 라우트 청크로 지연 로드되는 컴포넌트나 외부 이미지로 분리해야 초기 번들이 비대해지지 않습니다.
- **외부 `<img src>`나 CSS `background-image`에서 참조해야 하는 자산**: DOM 내부 `<symbol>`은 `<img>` 태그의 `src`로 직접 참조할 수 없으므로, 이메일 템플릿·OG 이미지·CSS 배경용 자산은 일반 정적 에셋으로 유지해야 합니다.

---

## 6. 정리

`vite-plugin-svg-icons`는 대시보드처럼 반복되는 UI 아이콘이 많은 프로젝트에서 HTTP 요청 수를 줄이고 `currentColor` 기반 스타일링과 HMR 편의성을 함께 확보해 줍니다. 단색·다색 아이콘 디렉토리 분리와 유니온 타입(`IconName`) 연결을 함께 적용하면 협업 시 발생하는 렌더링 누락과 색상 깨짐을 효과적으로 예방할 수 있습니다.

도입 전에 아래 4가지 항목을 점검해 보시기 바랍니다.

- [ ] 단색 아이콘과 다색·선형(`fill="none"`) 아이콘의 디렉토리 또는 SVGO `removeAttrs` 정책이 분리되어 있는가?
- [ ] `IconName` 유니온 타입을 `SvgIcon`의 `Props.name`에 연결해 오타로 인한 무음 렌더링 누락을 컴파일 단계에서 차단했는가?
- [ ] 장식용 `aria-hidden="true"` 아이콘을 감싸는 인터랙티브 버튼·링크에 적절한 `aria-label`을 부여했는가?
- [ ] 대형 일러스트나 희귀 라우트 전용 SVG가 `iconDirs`에 섞여 초기 진입 JS 번들 크기를 키우고 있지 않은가?

{% linkpreview "https://github.com/vbenjs/vite-plugin-svg-icons" %}
