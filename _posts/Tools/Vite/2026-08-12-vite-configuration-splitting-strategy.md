---
title: "개발·스테이징·프로덕션 환경을 위한 vite.config.ts 설정 모듈화 전략"
description: "단일 vite.config.ts 파일에 집중되는 복잡한 분기 처리를 해소하고, Vite의 mergeConfig 유틸리티를 활용해 공통·개발·프로덕션 설정을 깔끔하게 분리하는 모듈화 아키텍처를 정리합니다."
date: 2026-08-12 12:00:00 +0900
tags: [vite, configuration, build-tools]
alt_url: /en/posts/vite-configuration-splitting-strategy/
mermaid: true
---

> 프로젝트가 커질수록 `vite.config.ts` 한 파일에 로컬 프록시, HMR 소켓, 소스맵 정책, Rollup 청크 분할, Terser 콘솔 제거처럼 성격이 다른 요구사항이 한꺼번에 누적됩니다. 이 글에서는 단일 설정 파일의 조건문 분기와 Vite 내장 `mergeConfig` 기반 모듈 분할을 비교하고, 공통(`base`)·개발(`dev`)·프로덕션(`prod`) 3계층 구성과 실무에서 자주 부딪히는 병합 함정까지 정리합니다.

> 본문의 빌드 예제는 Vite와 pnpm을 기준으로 작성했으며, 프로덕션 설정에는 Rollup 호환 옵션과 함께 Vite 8(Rolldown) 전환 시 참고할 주석을 포함했습니다.
{: .prompt-info }

---

## 1. 단일 `vite.config.ts`의 비대화와 분기 전략 비교

프로젝트 초기에는 단일 `vite.config.ts` 파일 하나로 충분합니다. 하지만 서비스가 운영 단계에 들어서면 환경마다 요구하는 빌드·서버 옵션이 갈라지기 시작합니다.

- **개발 환경(Dev)**: 빠른 디버깅을 위한 인라인 소스맵, 백엔드 API 로컬 프록시(Proxy), HMR WebSocket 설정, Mock 미들웨어
- **스테이징 환경(Staging)**: 프로덕션과 동일한 청크 분할 구조를 유지하면서 장애 분석용 히든(Hidden) 소스맵을 남기는 정책
- **프로덕션 환경(Prod)**: 보안과 용량 최적화를 위한 `console.log`·`debugger` 제거(Terser), 장기 캐싱용 벤더(Vendor) 청크 분리, 해시 기반 에셋 네이밍

이 요구사항을 하나의 설정 파일에 계속 쌓으면 `command`와 `mode`를 조합한 삼항 연산자가 겹겹이 중첩됩니다.

```typescript
// ❌ 단일 파일 내 조건문 누적으로 가독성이 저하된 설정 예시
export default defineConfig(({ command, mode }) => {
  const isDev = command === 'serve';
  const isProd = mode === 'production';

  return {
    server: isDev ? { proxy: { ... } } : undefined,
    build: {
      sourcemap: isDev ? 'inline' : isProd ? false : 'hidden',
      minify: isProd ? 'terser' : 'esbuild',
      terserOptions: isProd ? { compress: { drop_console: true } } : undefined
    }
  };
});
```

파일 길이가 수백 줄에 이르면 개발 프록시나 스테이징 소스맵을 고치려다 프로덕션 빌드 옵션을 건드리는 부작용이 생기기 쉽습니다. 단일 파일 분기와 모듈 분할의 트레이드오프를 비교하면 기준이 분명해집니다.

| 비교 항목 | 단일 `defineConfig(({ command, mode }))` 분기 | `mergeConfig` 기반 모듈 분할 (`base` / `dev` / `prod`) |
| :--- | :--- | :--- |
| **초기 구성 단순성** | 높음 (파일 1개, 별도 CLI 플래그 불필요) | 보통 (파일 3개 + `package.json` `--config` 연결) |
| **환경 간 부작용 격리** | 낮음 (중첩 삼항 연산자 수정 시 타 환경 영향 위험) | 높음 (개발·배포 책임이 파일 단위로 분리됨) |
| **코드 리뷰 가독성** | 설정이 100줄을 넘어가면 diff 추적 어려움 | 변경 대상 환경이 파일 경로에서 즉시 드러남 |
| **외부 도구 자동 탐색 (Vitest·IDE)** | 기본 `vite.config.ts` 자동 인식 | `--config` 생략 시 기본 파일 탐색 실패 주의 필요 |
| **권장 적용 시점** | 옵션 50줄 미만 소규모 앱, 환경 차이가 `.env`뿐인 경우 | 프록시·청크 분할·압축·플러그인 구성이 환경별로 큰 경우 |

---

## 2. 3단계 설정 모듈화 아키텍처와 `mergeConfig` 동작 원리

설정을 역할에 따라 세 개의 모듈로 나누면 각 파일의 책임이 단순해집니다.

```mermaid
flowchart TD
    Base["vite.config.base.ts (공통 설정)<br/>React 플러그인 / tsconfigPaths / 확장자"]
    Dev["vite.config.dev.ts (개발 환경)<br/>로컬 서버 / API 프록시 / inline 소스맵"]
    Prod["vite.config.prod.ts (프로덕션 환경)<br/>Terser 압축 / manualChunks / 해시 네이밍"]
    Base -->|"mergeConfig()"| Dev
    Base -->|"mergeConfig()"| Prod
```

1. **`vite.config.base.ts`**: 모든 환경에서 공통으로 쓰는 프레임워크 플러그인, 경로 별칭, 파일 확장자 규칙을 선언합니다.
2. **`vite.config.dev.ts`**: 로컬 개발 서버 포트, 호스트 바인딩, API 프록시, 개발용 소스맵 옵션만 집중 관리합니다.
3. **`vite.config.prod.ts`**: 프로덕션 산출물 디렉토리, 난독화·압축, 벤더 청크 분할, 해시 파일명 규칙을 관리합니다.

### 왜 `Object.assign` 대신 `mergeConfig`를 써야 하는가

JavaScript의 `Object.assign`이나 전개 연산자(`{ ...base, ...prod }`)는 최상위 키만 얕게 복사(Shallow Copy)합니다. 따라서 `prod` 객체에 `build`나 `plugins` 키가 들어 있으면 `base`에 선언된 `build` 하위 옵션이나 공통 `plugins` 배열 전체를 통째로 덮어써 버립니다.

Vite가 공식 제공하는 **`mergeConfig`**는 설정 객체 구조를 인식해 깊은 병합(Deep Merge)을 수행합니다.

- **배열(`plugins` 등) 병합**: `base`의 플러그인 배열을 덮어쓰지 않고, 뒤에 오버라이드 계층의 플러그인을 순서대로 이어 붙입니다(Concat).
- **중첩 객체(`server`, `build`, `resolve`) 병합**: 하위 속성을 재귀적으로 합쳐 `base`에 있던 공통 설정을 보존하면서 필요한 키만 덮어씁니다.
- **별칭(`resolve.alias`) 정규화**: 객체 형태와 배열 형태가 섞여 있어도 내부적으로 정규화해 병합합니다.

---

## 3. 모듈별 설정 구현: `base`·`dev`·`prod`

### 공통 설정: `vite.config.base.ts`

공통 계층에는 React 플러그인과 TypeScript 경로 별칭 플러그인을 배치합니다. 경로 별칭의 `tsconfig.json` 동기화 원리는 [TypeScript 경로 별칭 설정과 vite-tsconfig-paths 연동](/posts/vite-typescript-path-aliases/)에서 자세히 다루었습니다.

```typescript
// vite.config.base.ts
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import tsconfigPaths from 'vite-tsconfig-paths';

export default defineConfig({
  plugins: [
    react(),
    tsconfigPaths()
  ],
  resolve: {
    extensions: ['.mjs', '.js', '.ts', '.jsx', '.tsx', '.json']
  }
});
```

### 개발 환경 전용: `vite.config.dev.ts`

개발 계층은 `baseConfig` 위에 로컬 포트, 네트워크 호스트 공개, 백엔드 프록시 경로 재작성 규칙을 얹습니다. 여기서 `build.sourcemap: 'inline'`은 개발 설정으로 빌드를 시험할 때의 오버라이드이며, 일반 `vite` 개발 서버 변환은 자체 소스맵을 처리합니다.

```typescript
// vite.config.dev.ts
import { defineConfig, mergeConfig } from 'vite';
import baseConfig from './vite.config.base';

export default mergeConfig(
  baseConfig,
  defineConfig({
    server: {
      port: 3000,
      host: true,
      open: false,
      proxy: {
        '/api': {
          target: 'http://localhost:8080',
          changeOrigin: true,
          rewrite: (path) => path.replace(/^\/api/, '')
        }
      }
    },
    build: {
      sourcemap: 'inline'
    }
  })
);
```

### 프로덕션 전용: `vite.config.prod.ts`

프로덕션 계층에서는 `dist` 출력 경로, 소스맵 비활성화, Terser 압축(`terser` 개발 의존성 설치 필요), 그리고 장기 브라우저 캐싱을 위한 벤더 청크 분할 규칙을 정의합니다.

```typescript
// vite.config.prod.ts
import { defineConfig, mergeConfig } from 'vite';
import baseConfig from './vite.config.base';

export default mergeConfig(
  baseConfig,
  defineConfig({
    build: {
      outDir: 'dist',
      sourcemap: false,
      minify: 'terser',
      terserOptions: {
        compress: {
          drop_console: true,
          drop_debugger: true
        }
      },
      // Vite 8(Rolldown)에서는 build.rolldownOptions 사용 권장 (객체형 manualChunks 미지원)
      rollupOptions: {
        output: {
          // 브라우저 장기 캐싱을 위한 서드파티 벤더 청크 분할 (Vite 7·8 공용 함수형)
          manualChunks(id) {
            if (!id.includes('node_modules')) return;
            if (id.includes('react') || id.includes('react-dom')) {
              return 'vendor-react';
            }
            if (
              id.includes('lucide-react') ||
              id.includes('clsx') ||
              id.includes('tailwind-merge')
            ) {
              return 'vendor-ui';
            }
          },
          chunkFileNames: 'assets/js/[name]-[hash].js',
          entryFileNames: 'assets/js/[name]-[hash].js',
          assetFileNames: 'assets/[ext]/[name]-[hash].[ext]'
        }
      }
    }
  })
);
```

공통 벤더 청크는 배포 후에도 파일명과 콘텐츠 해시가 유지될 때 브라우저 캐시 재사용 효과를 냅니다. 청크 규칙을 수정하면 모듈 그래프와 해시가 연쇄적으로 바뀔 수 있으므로, 변경 후에는 반드시 실제 빌드 산출물을 확인하는 습관이 필요합니다.

---

## 4. `package.json` 스크립트 연결과 실행 검증

분리한 설정 파일은 Vite CLI의 **`--config`** 플래그로 스크립트마다 명시적으로 바인딩합니다. 스테이징과 프로덕션이 같은 빌드 구조를 공유하되 환경 변수만 다르게 쓰고 싶다면 `--mode` 플래그를 함께 넘깁니다(모드별 `.env` 로딩 순서는 [Vite 환경 변수 주입 방식과 import.meta.env 모드별 분리 전략](/posts/vite-env-and-mode-configuration/) 참고).

```json
// package.json
{
  "scripts": {
    "dev": "vite --config vite.config.dev.ts",
    "build:staging": "tsc --noEmit && vite build --config vite.config.prod.ts --mode staging",
    "build:prod": "tsc --noEmit && vite build --config vite.config.prod.ts --mode production",
    "preview": "vite preview"
  }
}
```

만약 스테이징 빌드에서만 히든 소스맵(`sourcemap: 'hidden'`)이 필요하다면 `vite.config.staging.ts`를 하나 더 두거나, `vite.config.prod.ts`를 함수형 `defineConfig(({ mode }) => ...)`로 감싸 `sourcemap` 필드만 명시적으로 분기할 수 있습니다.

### 개발 서버 실행 결과

`pnpm run dev`를 실행하면 `base`와 `dev` 설정이 병합되어 로컬 프록시가 활성화된 개발 서버가 기동됩니다.

![Vite 모듈화된 개발 설정 실행 콘솔 화면](/assets/images/2026-08-12/vite-config-splitting-dev-build-console.png)
_그림 1. `pnpm dev` 실행 시 `mergeConfig`로 결합된 개발 서버와 백엔드 프록시 라우트 바인딩 콘솔 로그._

### 프로덕션 빌드 결과

`pnpm run build:prod`를 실행하면 Terser 압축과 `manualChunks` 규칙이 적용되어 청크가 분리 생성됩니다.

![Vite 모듈화된 프로덕션 빌드 및 청크 분할 콘솔 로그](/assets/images/2026-08-12/vite-config-splitting-prod-build-console.png)
_그림 2. `pnpm build:prod` 실행 시 `vendor-react`, `vendor-ui` 청크가 독립 분리된 콘솔 화면._

출력 로그에서 React 코어 패키지(`vendor-react`)와 UI 유틸리티(`vendor-ui`)가 애플리케이션 코드와 분리된 별도 해시 파일로 방출된 것을 확인할 수 있습니다.

---

## 5. 운영 함정과 설정을 분할하지 말아야 할 때

> **주의 — `mergeConfig` 함수형 설정 오류와 플러그인 중복 등록**: Vite의 `mergeConfig(defaults, overrides)`는 **일반 설정 객체(Plain Object)**만 병합할 수 있으며, `defineConfig(({ mode }) => ({ ... }))`처럼 함수형 설정을 그대로 넘기면 런타임에 에러가 발생합니다. `mode`나 `loadEnv`가 필요하다면 바깥에서 `defineConfig((env) => mergeConfig(baseConfig, prodOverrides(env)))` 형태로 먼저 객체를 평가한 뒤 병합해야 합니다. 또한 같은 플러그인을 `base`와 `prod` 양쪽에 등록하면 배열이 이어 붙으면서 플러그인이 두 번 실행되므로, 한쪽 계층에만 선언해야 합니다.
{: .prompt-warning }

### 루트 `vite.config.ts` 부재 시 도구 호환성 문제

`vite.config.ts`를 아예 지우고 `vite.config.dev.ts`·`vite.config.prod.ts`만 남겨 두면 `vite preview`, Vitest, Storybook, 일부 IDE 확장 프로그램이 기본 설정 파일을 찾지 못해 별칭이나 플러그인 없이 실행될 수 있습니다. 이런 도구를 함께 쓴다면 루트에 얇은 진입점 `vite.config.ts`를 두고 `command`에 따라 `devConfig` 또는 `prodConfig`를 반환하거나, 각 도구 설정에 `--config` 경로를 명시해 두어야 합니다.

### 언제 설정 파일을 분할하지 말아야 하는가

설정 모듈화는 복잡도를 줄이기 위한 수단이지, 모든 프로젝트에 필수로 적용할 규칙은 아닙니다.

- **전체 설정이 50줄 미만인 소규모 프로젝트**: 플러그인 2~3개와 간단한 프록시만 있는 저장소에서 파일을 3개로 쪼개면 오히려 설정을 파악하기 위해 파일을 오가야 하는 비용이 더 커집니다.
- **환경 차이가 API URL이나 기능 플래그뿐인 경우**: 빌드 방식(압축, 청크 분할, 소스맵)이 환경마다 동일하다면 설정 파일을 나누지 말고 `.env.staging`·`.env.production`과 `--mode`만으로 해결하는 편이 단순합니다.
- **Vite 설정을 자동으로 읽는 메타프레임워크 환경**: 프레임워크가 자체 설정 파일 안에서 Vite 옵션을 래핑하는 구조라면, 임의로 `--config` 파일을 여러 개 두기보다 프레임워크가 권장하는 설정 훅 안에서 함수를 분리하는 편이 안전합니다.

---

## 6. 정리

단일 `vite.config.ts`가 조건문으로 비대해지기 시작할 때 `base`, `dev`, `prod` 계층으로 책임을 나누고 `mergeConfig`로 조합하면 환경별 변경의 영향 범위를 명확히 통제할 수 있습니다. `base`를 수정한 뒤에는 개발 프록시와 프로덕션 청크 출력을 모두 한 번씩 검증해 병합 순서나 중복 플러그인으로 인한 부작용을 CI 이전에 잡아내는 것이 중요합니다.

설정 모듈화를 적용하기 전 아래 4가지를 점검해 보시기 바랍니다.

- [ ] `mergeConfig`에 함수형 설정이 아니라 평가된 설정 객체만 전달되도록 구성했는가?
- [ ] `base`와 `dev`/`prod` 사이에 동일한 플러그인이 중복 등록되어 두 번 실행되는 구간이 없는가?
- [ ] `vite preview`, Vitest 등 외부 도구가 참조할 기본 `vite.config.ts` 진입점 또는 명시적 `--config` 경로가 마련되어 있는가?
- [ ] `base` 설정을 변경한 뒤 `pnpm dev`(프록시 동작)와 `pnpm build:prod`(청크·소스맵 산출물)를 모두 실행해 의도한 대로 병합되었는지 검증했는가?

{% linkpreview "https://vite.dev/config/" %}
