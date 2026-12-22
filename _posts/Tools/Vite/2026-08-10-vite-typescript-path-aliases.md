---
title: "TypeScript 경로 별칭 설정과 vite-tsconfig-paths 연동"
description: "Vite와 TypeScript 환경에서 상대 경로 지옥을 탈출하고, vite-tsconfig-paths 플러그인을 통해 tsconfig.json과 번들러 간 경로 별칭 설정을 단일 진실 공급원으로 동기화하는 방법을 정리합니다."
date: 2026-08-10 12:00:00 +0900
tags: [vite, typescript, configuration]
alt_url: /en/posts/vite-typescript-path-aliases/
mermaid: true
---

> 프로젝트의 디렉토리 깊이가 깊어질수록 `../../../../components/Button`과 같은 상대 경로 참조는 파일 이동 시 쉽게 깨지고 코드 가독성을 떨어뜨립니다. 이 글에서는 TypeScript 컴파일러와 Vite 번들러가 경로 별칭을 다르게 해석하는 원인을 살펴보고, `resolve.alias`, `vite-tsconfig-paths`, Node.js Subpath Imports(`#...`)의 트레이드오프와 CI 타입 체크·모노레포 운영 기준까지 정리합니다.

> 본문의 예제는 Vite, TypeScript, pnpm 환경과 `vite-tsconfig-paths` 플러그인을 기준으로 작성했습니다.
{: .prompt-info }

---

## 1. 상대 경로 지옥과 이중 설정 불일치 원인

계층형 아키텍처나 기능 단위 폴더 구조(Feature-based structure)를 채택한 프로젝트에서는 깊은 하위 컴포넌트에서 공통 서비스나 유틸리티를 호출할 때 상위 디렉토리로 여러 단계 거슬러 올라가는 상대 경로를 작성하게 됩니다.

```typescript
// ❌ 가독성이 떨어지고 폴더 이동 시 쉽게 깨지는 상대 경로
import { UserCard } from '../../../../components/UserCard';
import { fetchUserProfile } from '../../../../services/userService';
import { formatDate } from '../../../../utils/formatDate';
```

이 방식은 두 가지 실질적인 비용을 만듭니다.

- **리팩토링 취약성**: 파일의 위치를 다른 폴더로 한 단계만 옮겨도 상위 참조(`../`)의 깊이가 달라져 관련 import 경로가 연쇄적으로 깨집니다.
- **인지 부하 증가**: 현재 파일의 위치를 기준으로 상대 거리를 계산해야 하므로, 해당 모듈이 프로젝트 루트 기준 어디에 있는지 한눈에 파악하기 어렵습니다.

이를 `@components/UserCard`나 `@/services/userService` 같은 **경로 별칭(Path Aliases)**으로 바꾸면 위치 독립적인 import가 가능합니다. 하지만 경로 별칭을 처음 도입할 때 자주 마주치는 문제가 바로 **TypeScript 컴파일러(IDE)**와 **Vite 번들러(Rollup/esbuild)**가 서로 다른 설정 파일을 읽는다는 점입니다.

```mermaid
flowchart TD
    TS["tsconfig.json (compilerOptions.paths)"] -->|"타입 경로 해석"| IDE["VS Code 타입 검사 및 자동완성 정상"]
    Vite["vite.config.ts (resolve.alias 미설정)"] -->|"모듈 해석 실패"| DevServer["Vite 개발 서버 및 빌드 실패"]
```

TypeScript의 `compilerOptions.paths`는 타입 체커와 에디터에게 모듈 위치를 알려줄 뿐, 실제 실행이나 번들링 시 경로 문자열을 다시 써 주지 않습니다.

- **`tsconfig.json`만 설정한 경우**: VS Code나 WebStorm에서는 자동완성과 타입 검사가 정상 동작하지만, 개발 서버를 띄우거나 `pnpm build`를 실행하면 Vite가 별칭을 해석하지 못해 `[plugin:vite:import-analysis] Failed to resolve import "@/components/Button"` 에러로 중단됩니다.
- **`vite.config.ts`만 설정한 경우**: Vite 런타임과 빌드는 통과하지만, 에디터와 `tsc` 단계에서 모듈을 찾을 수 없다는 `TS2307: Cannot find module` 에러가 발생합니다.

---

## 2. 경로 별칭 전략 비교: `resolve.alias` vs `vite-tsconfig-paths` vs Node Subpath Imports

Vite + TypeScript 프로젝트에서 경로 별칭을 구성하는 대표적인 방법은 세 가지입니다. 팀 규모, CSS 별칭 필요 여부, 그리고 패키지 배포 계획에 따라 선택이 달라집니다.

| 구분 | Vite `resolve.alias` 수동 매핑 | `vite-tsconfig-paths` 플러그인 | Node.js Subpath Imports (`package.json` `#...`) |
| :--- | :--- | :--- | :--- |
| **설정 위치** | `vite.config.ts` + `tsconfig.json` 이중 관리 | `tsconfig.json` 단일 관리 | `package.json` `"imports"` 필드 단일 관리 |
| **추가 플러그인 의존성** | 없음 (Vite 내장) | 필요 (`vite-tsconfig-paths`) | 없음 (Node.js·Vite·TS 5.4+ 표준 지원) |
| **CSS / SCSS `@import` 지원** | 안정적으로 지원 | 플러그인 제약·추가 확인 필요 | 번들러·전처리기별 지원 편차 확인 필요 |
| **모노레포 / 다중 `tsconfig`** | 패키지별 수동 매핑 부담 | `projects` 옵션으로 명시 가능 | 패키지 경계별로 자연스럽게 격리 |
| **적합한 상황** | 별칭 1~2개, CSS 별칭 필수인 소규모 앱 | 별칭이 잦게 늘고 TS 중심인 중·대규모 앱 | Node 런타임·테스트·번들러를 표준으로 통일할 때 |

`package.json`의 `"imports"` 필드(`"#components/*": "./src/components/*"`)를 쓰는 Node.js Subpath Imports는 `#` 접두사가 강제되는 대신 Node.js 런타임, TypeScript(`moduleResolution: "bundler"` 또는 `"nodenext"`), Vite가 추가 플러그인 없이 동일한 규칙을 해석합니다. 반면 기존 팀 컨벤션이 `@/`나 `@components/` 접두사를 표준으로 쓰고 있다면 아래의 두 가지 접근법 중 하나를 선택하게 됩니다.

---

## 3. 접근법 1: Vite 내장 `resolve.alias` 수동 매핑

첫 번째 방법은 `vite.config.ts`의 `resolve.alias`에 별칭을 직접 등록하고, `tsconfig.json`에도 같은 매핑을 맞춰 두는 것입니다.

Node.js의 ESM 환경에서는 CommonJS의 `__dirname` 전역 변수가 기본 제공되지 않으므로, `node:url`의 `fileURLToPath`와 `new URL(..., import.meta.url)`을 조합해 OS 독립적인 절대 경로를 만들어 넘겨야 합니다.

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import { fileURLToPath, URL } from 'node:url';

export default defineConfig({
  plugins: [react()],
  resolve: {
    alias: {
      '@': fileURLToPath(new URL('./src', import.meta.url)),
      '@components': fileURLToPath(new URL('./src/components', import.meta.url)),
      '@services': fileURLToPath(new URL('./src/services', import.meta.url)),
      '@utils': fileURLToPath(new URL('./src/utils', import.meta.url))
    }
  }
});
```

동시에 `tsconfig.json`에도 동일한 접두사 패턴을 선언합니다.

```json
// tsconfig.json
{
  "compilerOptions": {
    "baseUrl": ".",
    "paths": {
      "@/*": ["src/*"],
      "@components/*": ["src/components/*"],
      "@services/*": ["src/services/*"],
      "@utils/*": ["src/utils/*"]
    }
  }
}
```

이 방식은 외부 플러그인 의존성이 없고 CSS `@import` 경로까지 일관되게 처리된다는 장점이 있습니다. 별칭이 `@/` 하나뿐이거나 변경 빈도가 매우 낮은 프로젝트라면 수동 매핑만으로도 충분합니다. 다만 별칭이 늘어나거나 폴더 구조가 자주 바뀌면 두 파일의 동기화가 어긋나기 쉽습니다.

---

## 4. 접근법 2: `vite-tsconfig-paths`로 단일 진실 공급원 구성

별칭이 여러 개이고 TypeScript 중심으로 관리되는 프로젝트라면, 타입 정의의 기준점인 `tsconfig.json`의 `paths`를 단일 진실 공급원(Single Source of Truth)으로 두고 Vite가 이를 읽어 들이도록 구성하는 편이 유지보수에 유리합니다.

**`vite-tsconfig-paths`** 플러그인은 Vite/Rollup의 `resolveId` 훅 단계에서 `tsconfig.json`의 `baseUrl`과 `paths`를 파싱해 모듈 경로를 해석합니다.

### 플러그인 설치 및 설정

먼저 개발 의존성으로 플러그인을 설치합니다.

```bash
# bash
pnpm add -D vite-tsconfig-paths
```

`vite.config.ts`에서는 복잡한 절대 경로 매핑 대신 플러그인을 등록합니다. 설정을 환경별로 분리해 관리하고 있다면 [vite.config.ts 설정 모듈화 전략](/posts/vite-configuration-splitting-strategy/)처럼 `vite.config.base.ts`에 배치해 개발·프로덕션이 같은 별칭 규칙을 공유하도록 구성합니다.

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import tsconfigPaths from 'vite-tsconfig-paths';

export default defineConfig({
  plugins: [
    react(),
    // tsconfig.json의 baseUrl 및 paths를 Vite의 alias로 자동 변환 주입
    tsconfigPaths()
  ]
});
```

프로젝트 루트의 `tsconfig.json`은 다음과 같이 `moduleResolution: "bundler"`와 `paths`를 정의합니다.

```json
// tsconfig.json
{
  "compilerOptions": {
    "target": "ES2022",
    "lib": ["DOM", "DOM.Iterable", "ES2022"],
    "module": "ESNext",
    "moduleResolution": "bundler",
    "baseUrl": ".",
    "paths": {
      "@/*": ["src/*"],
      "@components/*": ["src/components/*"],
      "@services/*": ["src/services/*"],
      "@utils/*": ["src/utils/*"]
    },
    "strict": true,
    "skipLibCheck": true
  },
  "include": ["src"]
}
```

### 빌드 실행 및 별칭 해석 검증

설정을 적용한 뒤 `pnpm build`를 실행해 Rollup 번들링 파이프라인에서 별칭이 정상 해석되는지 확인합니다.

![Vite 경로 별칭 프로덕션 빌드 성공 콘솔 로그](/assets/images/2026-08-10/vite-path-alias-build-success.png)
_그림 1. `vite-tsconfig-paths`가 `tsconfig.json`의 4개 경로 패턴을 로드해 368ms 만에 프로덕션 빌드를 완료한 콘솔 화면._

로그에서 확인할 수 있듯이 `tsconfig.json`에 선언된 4개의 경로 패턴이 번들러 파이프라인에 자동 반영되었고, 모듈 해석 에러 없이 번들이 생성되었습니다.

---

## 5. CI 타입 체크, 모노레포 주의사항과 별칭을 쓰지 말아야 할 때

### `tsc --noEmit`을 빌드 파이프라인에 결합하기

Vite의 개발 서버와 빌드 단계에서 TypeScript를 변환하는 esbuild는 빠른 변환 속도를 위해 **타입 검사를 수행하지 않고 타입 구문만 제거(Type Stripping)**합니다. 따라서 별칭으로 가져온 모듈의 타입 시그니처가 깨졌더라도 문법 오류가 없다면 `vite build`는 성공해 버릴 수 있습니다. 배포 스크립트와 CI 파이프라인에 반드시 `tsc --noEmit`을 앞세워야 하는 이유입니다.

```json
// package.json
{
  "scripts": {
    "dev": "vite",
    "typecheck": "tsc --noEmit",
    "build": "tsc --noEmit && vite build"
  }
}
```

실제 터미널에서 타입 체크를 수행해 별칭 경로와 타입 계약이 모두 통과하는지 확인합니다.

![Vite 프로젝트의 tsc --noEmit 타입 체크 통과 검증](/assets/images/2026-08-10/vite-tsc-type-check-verification.png)
_그림 2. `pnpm exec tsc --noEmit` 실행 시 모든 경로 별칭이 정상 해석되어 0 errors로 통과된 터미널 출력._

경로 불일치를 디버깅할 때는 `tsc --noEmit --traceResolution`으로 컴파일러가 각 import를 어떤 파일로 해석했는지 추적하고, `--explainFiles`로 `@components/UserCard`나 `@services/userService` 같은 파일이 프로그램에 포함된 근거를 확인할 수 있습니다.

### 모노레포 환경에서의 `projects` 범위 지정

pnpm 워크스페이스, Nx, Turborepo처럼 여러 `tsconfig.json`이 공존하는 모노레포에서는 자동 탐색이 의도하지 않은 상위·하위 설정 파일을 물고 들어갈 수 있습니다. 이럴 때는 `projects` 옵션으로 대상 `tsconfig.json` 경로를 명시해 경계를 고정합니다.

```typescript
// vite.config.ts (모노레포 환경)
import { defineConfig } from 'vite';
import tsconfigPaths from 'vite-tsconfig-paths';

export default defineConfig({
  plugins: [
    tsconfigPaths({
      projects: ['./tsconfig.json', '../../packages/*/tsconfig.json']
    })
  ]
});
```

> **주의 — CSS 파일 별칭과 npm 라이브러리 `.d.ts` 배포 함정**: `vite-tsconfig-paths`는 TypeScript/JavaScript 모듈 해석을 중심으로 동작하므로, CSS/SCSS의 `@import`나 `url()`에서 별칭을 써야 한다면 `resolve.alias`를 함께 지정하거나 상대 경로를 유지해야 합니다. 또한 npm 패키지로 배포하는 라이브러리에서 `tsconfig.json`의 `@/` 별칭을 그대로 쓰면 생성된 `.d.ts` 파일에도 `@/` 문자열이 남아 소비 프로젝트에서 타입 해석이 깨집니다.
{: .prompt-warning }

### 언제 경로 별칭이나 `vite-tsconfig-paths`를 쓰지 말아야 하는가

경로 별칭은 애플리케이션 내부의 폴더 깊이를 숨겨 주는 도구이지, 모든 프로젝트의 기본값이 아닙니다.

- **외부 배포용 라이브러리(Library Mode)**: npm으로 발행하는 SDK나 UI 컴포넌트 라이브러리라면 별칭이 `.d.ts` 산출물에 남지 않도록 상대 경로나 Node Subpath Imports를 쓰거나, 별도 타입 번들링 파이프라인을 검증한 뒤에만 도입해야 합니다.
- **별칭이 1~2개뿐인 소규모 단일 앱**: `@/` 하나만 쓰는 작은 프로젝트라면 플러그인 의존성을 추가하기보다 Vite 내장 `resolve.alias` 3줄로 끝내는 편이 업그레이드와 디버깅 비용이 낮습니다.
- **모노레포 공유 패키지 경계 침범**: 공유 라이브러리(`packages/ui`)가 특정 앱(`apps/web`)의 `@/` 별칭을 참조하는 구조가 되면 패키지 독립성이 무너집니다. 패키지 간 참조는 항상 워크스페이스 패키지명(`@org/ui`)으로 명시해야 합니다.

---

## 6. 정리

경로 별칭을 도입할 때 핵심은 에디터(`tsc`)와 번들러(`vite`)가 같은 규칙을 바라보게 만드는 것입니다. 규모가 커질수록 `tsconfig.json`을 단일 진실 공급원으로 삼고 `vite-tsconfig-paths`로 동기화한 뒤, `tsc --noEmit && vite build`를 CI 기본 관문으로 두면 리팩토링 내성과 타입 안전성을 함께 확보할 수 있습니다.

도입 및 점검 시 아래 4가지를 확인해 보시기 바랍니다.

- [ ] `package.json`의 `build` 스크립트와 CI 파이프라인에 `tsc --noEmit`이 포함되어 타입 오류를 배포 전에 차단하는가?
- [ ] CSS/SCSS 파일에서 경로 별칭을 참조하는 경우 실제 프로덕션 빌드까지 정상 해석되는지 확인했는가?
- [ ] 모노레포 환경이라면 `vite-tsconfig-paths`의 `projects` 범위를 명시하고, 공유 패키지가 특정 앱 전용 별칭에 의존하지 않도록 격리했는가?
- [ ] 외부로 배포하는 라이브러리 패키지라면 `.d.ts` 타입 선언 파일에 미치환 `@/` 별칭이 남지 않는지 검증했는가?

{% linkpreview "https://vite.dev/config/shared-options.html#resolve-alias" %}

{% linkpreview "https://github.com/aleclarson/vite-tsconfig-paths" %}
