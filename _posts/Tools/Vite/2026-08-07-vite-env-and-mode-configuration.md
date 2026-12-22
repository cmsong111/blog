---
title: "Vite 환경 변수 주입 방식과 import.meta.env 모드별 분리 전략"
description: "Vite가 브라우저 환경에서 환경 변수를 정적 치환하는 원리와 .env 파일 로딩 우선순위, vite.config.ts에서의 loadEnv 활용법 및 TypeScript 타입 안전성 확보 전략을 정리합니다."
date: 2026-08-07 12:00:00 +0900
tags: [vite, configuration, frontend]
alt_url: /en/posts/vite-env-and-mode-configuration/
mermaid: true
---

> 프론트엔드 애플리케이션을 로컬, 스테이징, 프로덕션 환경에 맞춰 빌드할 때 API 엔드포인트와 기능 플래그의 주입 경로가 불분명하면 잘못된 백엔드로 요청이 흘러가거나 민감 정보가 번들에 섞일 수 있습니다. 이 글에서는 Vite의 `import.meta.env` 정적 치환 메커니즘, `.env` 파일 우선순위와 `VITE_` 노출 경계, `vite.config.ts`의 `loadEnv` 활용법, 그리고 빌드 타임 환경 변수의 한계까지 정리합니다.

> 본문의 예제는 Vite, TypeScript, pnpm 환경을 기준으로 작성했으며, 스크린샷은 예제 프로젝트의 스테이징·프로덕션 빌드 실행 결과를 담고 있습니다.
{: .prompt-info }

---

## 1. `process.env`와 `import.meta.env`의 동작 차이와 노출 경계

전통적인 Webpack 기반 프로젝트(CRA 등)에서는 Node.js 전역 객체인 `process.env`를 통해 환경 변수에 접근했습니다. 하지만 브라우저 런타임에는 본래 `process`라는 전역 객체가 존재하지 않기 때문에, 과거 번들러들은 `DefinePlugin`으로 값을 치환하거나 폴리필(Polyfill) 코드를 주입해 이를 흉내 내야 했습니다.

Vite는 브라우저의 네이티브 ES 모듈(ESM) 표준을 기반으로 설계되었으며, 표준 메타데이터 객체인 `import.meta`를 확장한 **`import.meta.env`**를 공식 인터페이스로 제공합니다. 개발 서버에서는 Vite가 모듈 변환 시점에 이 객체에 값을 공급하고, 프로덕션 빌드에서는 정적 치환을 수행합니다.

```typescript
// src/services/apiClient.ts
// 브라우저 런타임에서 환경 변수 참조
const API_BASE_URL = import.meta.env.VITE_API_BASE_URL;
const IS_DEBUG_MODE = import.meta.env.DEV;
```

### 정적 문자열 치환(Static Replacement)과 데드 코드 제거

Vite는 프로덕션 빌드 시 브라우저가 런타임 객체를 동적으로 조회하도록 두지 않습니다. esbuild와 Rollup의 코드 변환 파이프라인을 거치며 **소스 코드 상의 `import.meta.env.VITE_XXX` 표현식을 실제 문자열·불리언 리터럴로 직접 치환**합니다.

```javascript
// 빌드 전 소스 코드
if (import.meta.env.DEV) {
  console.log("Endpoint:", import.meta.env.VITE_API_BASE_URL);
}

// 빌드 후 번들 코드 (Production 모드)
if (false) {
  console.log("Endpoint:", "https://api.namju.kim");
}
```

이 정적 치환 덕분에 Rollup의 데드 코드 제거(DCE, Dead Code Elimination)와 트리쉐이킹(Tree-shaking) 엔진이 `if (false)` 블록 전체를 최종 프로덕션 번들에서 제거할 수 있습니다. 디버그 로거, 개발용 Mock 초기화 코드, 내부 진단 패널을 `import.meta.env.DEV` 분기 안에 두면 프로덕션 번들 크기에도 영향을 주지 않습니다.

### `VITE_` 접두사 필터링의 역할

클라이언트 번들에 주입된 모든 문자열은 브라우저 개발자 도구의 Sources 탭이나 네트워크 응답에서 누구나 평문으로 읽을 수 있습니다. 운영 서버의 환경 변수 목록에는 데이터베이스 접속 정보, 외부 결제 비밀키, 서명용 시크릿 등이 함께 들어 있는 경우가 많습니다.

Vite는 이러한 변수가 의도치 않게 브라우저 번들로 새어 나가는 사고를 막기 위해, 기본값으로 **`VITE_` 접두사가 붙은 환경 변수만 클라이언트에 노출**합니다. 접두사가 없는 변수는 `.env` 파일에 선언되어 있더라도 `import.meta.env`에 포함되지 않습니다. `vite.config.ts`의 `envPrefix` 옵션으로 접두사를 바꿀 수는 있지만, 빈 문자열(`''`)로 열어두는 설정은 서버 전용 시크릿까지 클라이언트에 노출할 위험이 크므로 피해야 합니다.

---

## 2. 모드(Mode) 시스템과 `.env` 파일 로딩 우선순위

Vite는 실행 명령에 따라 기본 모드(Mode)를 결정합니다. `vite` 개발 서버를 실행하면 `development` 모드가, `vite build`를 실행하면 `production` 모드가 적용됩니다.

실무에서는 개발과 프로덕션 사이에 사내 QA나 통합 검증을 위한 **`staging` 모드**를 두는 경우가 많습니다. 이때 `--mode` 플래그로 원하는 모드를 명시적으로 전달할 수 있습니다. 주의할 점은 `vite build --mode staging`을 실행해도 `import.meta.env.MODE`는 `'staging'`이 되지만, 빌드 자체는 여전히 프로덕션 번들 파이프라인으로 동작한다는 점입니다.

```bash
# bash
# package.json 스크립트 예시
pnpm vite build --mode staging
pnpm vite build --mode production
```

### `.env` 파일 평가 우선순위와 노출 경계 비교

Vite는 프로젝트 루트에 있는 `.env` 파일들을 정해진 순서로 읽으며, **우선순위가 높은 파일의 값이 낮은 파일의 값을 덮어씁니다**. 또한 Vite 프로세스가 시작되기 전에 이미 셸이나 CI/CD 환경에 설정되어 있는 OS 환경 변수는 모든 `.env` 파일보다 우선합니다.

```mermaid
flowchart TD
    F1[".env.[mode].local (특정 모드 로컬 오버라이드)"] -->|"우선 적용"| F2[".env.[mode] (특정 모드 공통 기본값)"]
    F2 -->|"우선 적용"| F3[".env.local (모든 모드 로컬 오버라이드)"]
    F3 -->|"우선 적용"| F4[".env (모든 모드 공통 기본값)"]
```

각 파일의 역할, Git 추적 여부, 그리고 `VITE_` 접두사에 따른 클라이언트 노출 경계를 정리하면 다음과 같습니다.

| 구분 (파일 / 변수 위치) | 로딩 우선순위 | 적용 모드 | Git 커밋 여부 | `VITE_` 변수 클라이언트 노출 | 일반 변수(접두사 없음) 노출 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **OS / CI 프로세스 환경 변수** | 1순위 (최우선) | 실행 시점 전체 | 커밋 불가 (주입값) | 노출됨 | 미노출 (`vite.config.ts` 전용) |
| **`.env.[mode].local`** | 2순위 | 지정한 `[mode]`만 | `.gitignore` 권장 | 노출됨 | 미노출 (`loadEnv` 전용) |
| **`.env.[mode]`** | 3순위 | 지정한 `[mode]`만 | 커밋 (팀 공유 기본값) | 노출됨 | 미노출 (`loadEnv` 전용) |
| **`.env.local`** | 4순위 | 모든 모드 공통 | `.gitignore` 권장 | 노출됨 | 미노출 (`loadEnv` 전용) |
| **`.env`** | 5순위 (기본값) | 모든 모드 공통 | 커밋 (공통 기본값) | 노출됨 | 미노출 (`loadEnv` 전용) |

예를 들어 `--mode staging`으로 빌드하면 OS 환경 변수 다음으로 `.env.staging.local` → `.env.staging` → `.env.local` → `.env` 순서로 평가됩니다. 팀 공통으로 쓰는 스테이징 API 주소는 `.env.staging`에 커밋하고, 개인 로컬 테스트용 엔드포인트나 임시 토글은 `.env.staging.local`에 두어 Git 이력이 오염되지 않게 분리하는 구성이 깔끔합니다. `.env` 파일을 수정한 뒤에는 개발 서버를 재시작해야 변경 사항이 반영됩니다.

### 모드별 빌드 실행 결과 검증

실제 스테이징 모드와 프로덕션 모드로 빌드를 각각 수행했을 때 주입되는 환경 변수와 번들링 결과를 확인해 보았습니다.

![Vite staging 및 production 모드별 빌드 콘솔 로그](/assets/images/2026-08-07/vite-mode-build-staging-production.png)
_그림 1. `pnpm build --mode staging`과 `--mode production` 실행 시 모드별 API 엔드포인트 주입과 빌드 출력 비교._

로그에서 확인할 수 있듯이 `staging` 모드에서는 `https://api-staging.namju.kim`이 주입되고, `production` 모드에서는 `https://api.namju.kim`이 주입되었습니다. 또한 프로덕션 설정에서 Terser의 콘솔 제거 최적화가 함께 적용되어 번들 크기가 줄어든 점도 확인할 수 있습니다. 모드 이름 자체가 자동으로 Terser를 켜는 것은 아니므로, 빌드 옵션 분리가 필요하다면 [vite.config.ts 설정 모듈화 전략](/posts/vite-configuration-splitting-strategy/)처럼 설정 레이어를 명확히 나누는 편이 안전합니다.

---

## 3. `vite.config.ts`에서 `loadEnv`로 설정 시점 변수 읽기

실무에서 자주 겪는 실수 중 하나는 `vite.config.ts` 내부에서 `import.meta.env`나 `process.env.VITE_API_BASE_URL`을 직접 참조하는 것입니다.

Vite는 설정 파일을 먼저 평가한 뒤에야 `root` 경로와 `envDir`을 확정하고 `.env` 파일들을 로드합니다. 즉, `vite.config.ts`가 실행되는 시점에는 아직 `.env` 파일이 `process.env`에 반영되지 않았으므로, 셸에 직접 export한 변수가 아니라면 `undefined`가 반환됩니다.

이 문제를 해결하기 위해 Vite는 `defineConfig`의 콜백 인자로 `mode`를 넘겨주고, `.env` 파일을 명시적으로 읽어 오는 **`loadEnv`** 유틸리티를 제공합니다.

```typescript
// vite.config.ts
import { defineConfig, loadEnv } from 'vite';
import react from '@vitejs/plugin-react';

export default defineConfig(({ mode }) => {
  // 1. 현재 작업 디렉토리(process.cwd()) 기준으로 해당 mode에 맞는 .env 파일들을 파싱합니다.
  // 세 번째 인자로 ''를 전달하면 VITE_ 접두사뿐 아니라 모든 환경 변수를 읽어옵니다.
  const env = loadEnv(mode, process.cwd(), '');

  console.log(`[vite.config] Current Mode: ${mode}`);
  console.log(`[vite.config] Target API: ${env.VITE_API_BASE_URL}`);

  return {
    plugins: [react()],
    server: {
      port: 3000,
      // 백엔드 API 프록시 설정에 환경 변수 반영
      proxy: {
        '/api': {
          target: env.VITE_API_BASE_URL || 'http://localhost:8080',
          changeOrigin: true,
          rewrite: (path) => path.replace(/^\/api/, '')
        }
      }
    },
    define: {
      // 런타임에 추가로 주입할 글로벌 상수 정의 (선택사항)
      __BUILD_TIMESTAMP__: JSON.stringify(new Date().toISOString())
    }
  };
});
```

여기서 한 가지 경계를 명확히 구분해야 합니다. `loadEnv(mode, process.cwd(), '')`처럼 세 번째 인자에 빈 문자열을 넘기면 Node.js에서 실행되는 `vite.config.ts` 내부에서만 모든 변수를 읽을 수 있으며, 이 호출 자체가 그 변수들을 브라우저 번들에 자동으로 노출하지는 않습니다. 하지만 `loadEnv`로 읽은 비밀키를 `define` 옵션이나 가상 모듈에 실어 클라이언트로 넘기면 그대로 번들에 포함되므로, 프록시 타깃이나 빌드 도구 인증용 변수와 브라우저 노출 상수를 철저히 분리해야 합니다.

---

## 4. TypeScript 타입 안전성 확보와 런타임 검증

기본 상태에서 `import.meta.env`는 임의의 문자열 키를 허용하는 느슨한 타입으로 취급됩니다. 변수 이름에 오타가 나더라도 에디터나 `tsc` 단계에서 잡히지 않고, 런타임에 `undefined`가 들어간 뒤에야 API 호출이 실패하는 경우가 흔합니다.

`src/vite-env.d.ts` 파일에서 Vite의 `ImportMetaEnv` 인터페이스를 **선언 병합(Declaration Merging)**으로 확장하면 자동완성과 정적 타입 검사를 함께 확보할 수 있습니다.

```typescript
// src/vite-env.d.ts
/// <reference types="vite/client" />

interface ImportMetaEnv {
  /** 백엔드 REST API 베이스 엔드포인트 */
  readonly VITE_API_BASE_URL: string;
  /** 로컬 개발용 Mock 서비스 워커 활성화 여부 */
  readonly VITE_ENABLE_MOCK: string;
  /** Sentry 에러 트래킹 DSN 키 */
  readonly VITE_SENTRY_DSN?: string;
  /** 앱 서비스 버전 */
  readonly VITE_APP_VERSION: string;
}

interface ImportMeta {
  readonly env: ImportMetaEnv;
}
```

### 타입 선언의 한계와 문자열 파싱 주의

`ImportMetaEnv` 선언은 컴파일 타임 계약일 뿐이며, 실제 배포 환경의 `.env` 파일에 해당 키가 채워져 있는지까지 보장하지는 않습니다. 또한 커스텀 환경 변수는 `.env`에서 항상 **문자열(`string`)**로 읽힙니다. 예를 들어 `VITE_ENABLE_MOCK=false`를 그대로 조건문에 넣으면 비어 있지 않은 문자열이므로 JavaScript에서 `true`로 평가됩니다.

따라서 불리언 플래그는 `import.meta.env.VITE_ENABLE_MOCK === 'true'`처럼 명시적으로 비교하고, 앱 진입 시점에 필수 환경 변수가 비어 있는지 한 번 검증하는 헬퍼를 두는 편이 안전합니다. Vite의 `strictImportMetaEnv` 옵션을 지원하는 환경이라면 알 수 없는 키 접근을 컴파일 단계에서 더 엄격하게 차단할 수도 있습니다.

### 런타임 번들 결과 검증

설정을 마친 뒤에는 실제 빌드 산출물(`dist/assets/*.js`)을 직접 확인해 기대한 값이 정확히 치환되었는지 검증합니다.

![Vite 런타임 환경 변수 치환 결과 검증 콘솔](/assets/images/2026-08-07/vite-runtime-import-meta-env-terminal.png)
_그림 2. `dist/assets/` 번들 산출물 내부의 정적 치환 문자열 확인 및 preview 서버 실행 검증 로그._

터미널에서 `grep`으로 확인한 결과, `import.meta.env.VITE_API_BASE_URL` 참조 구문은 번들에서 사라지고 빌드 시점에 확정된 URL 문자열(`https://api-staging.namju.kim`)로 인라인 치환되었습니다. 이어서 `vite preview`로 로컬 프리뷰 서버를 띄워 실제 네트워크 요청이 의도한 스테이징 엔드포인트로 나가는지까지 확인하면 배포 전 검증이 마무리됩니다.

---

## 5. 운영 함정과 빌드 타임 환경 변수를 쓰지 말아야 할 때

> **주의 — 클라이언트 번들 시크릿 노출 경고**: `VITE_` 접두사가 붙은 값과 `define`으로 주입한 상수는 최종 JavaScript 번들(`dist/assets/*.js`)에 평문 그대로 포함됩니다. AWS Access Key, 데이터베이스 비밀번호, 결제 Secret Key, 서명용 비밀 토큰은 절대로 `VITE_` 변수에 넣지 말고 백엔드 API나 BFF(Backend for Frontend) 서버를 통해 처리해야 합니다.
{: .prompt-warning }

### 정적 치환을 깨뜨리는 동적 접근 패턴

Vite의 정적 치환 엔진은 소스 코드에서 `import.meta.env.VITE_XXX` 형태의 정적 멤버 접근 패턴을 찾아 리터럴로 바꿉니다. 구조 분해 할당이나 동적 키 조회를 사용하면 의도한 대로 치환되지 않거나 프로덕션에서 `undefined`가 될 수 있습니다.

```typescript
// ❌ 비권장: 정적 치환 파서가 감지하지 못할 수 있음
const { VITE_API_BASE_URL } = import.meta.env;

// ⭕ 권장: 전체 식별자를 명시하여 안전하게 치환되도록 작성
const apiUrl = import.meta.env.VITE_API_BASE_URL;
```

마찬가지로 `import.meta.env[dynamicKey]`처럼 키를 런타임 변수로 조합하는 방식도 빌드 타임 정적 치환의 대상에서 벗어나기 쉽습니다. 키 매핑이 필요하다면 명시적인 객체 맵이나 `switch` 문에서 각 정적 멤버를 직접 참조해야 합니다.

### 언제 Vite 빌드 타임 환경 변수를 쓰지 말아야 하는가

Vite의 `import.meta.env`는 **빌드 산출물이 환경마다 따로 생성되는 파이프라인**에 최적화되어 있습니다. 반대로 다음과 같은 상황에서는 빌드 타임 환경 변수를 쓰지 않는 편이 맞습니다.

- **단일 컨테이너 이미지 승격(Build Once, Deploy Many) 구조**: Docker 이미지를 한 번 빌드해 스테이징에서 검증한 뒤, 같은 이미지 다이제스트를 그대로 프로덕션에 배포해야 하는 환경에서는 빌드 시점에 API URL이 번들에 박혀 있으면 이미지를 다시 빌드해야 합니다. 이 경우에는 컨테이너 기동 시 Nginx나 엔트리포인트 스크립트가 `/config.json`이나 `window.__APP_CONFIG__`를 주입하는 **런타임 설정 방식**을 선택해야 합니다.
- **실시간 변경이 필요한 기능 플래그나 운영 설정**: 배포 없이 즉시 토글해야 하는 A/B 테스트 플래그, 점검 배너 문구, 서킷 브레이커 설정은 빌드 타임 `.env`가 아니라 백엔드 설정 API나 전용 Feature Flag 서비스에서 런타임에 조회해야 합니다.
- **접근 권한이 필요한 모든 인증 정보**: 브라우저에 전달되는 순간 공개 정보로 간주해야 하므로, 클라이언트 토큰 교환이 필요한 경우에도 OAuth PKCE나 서버 측 세션·프록시 구조로 분리해야 합니다.

---

## 6. 정리

Vite의 `import.meta.env`와 모드 시스템은 브라우저 표준을 따르면서도 빌드 타임 정적 치환과 데드 코드 제거를 깔끔하게 결합합니다. 환경별 `.env` 파일 계층을 팀 규칙으로 고정하고, `vite.config.ts`에서는 `loadEnv`로 설정 시점 값을 분리해 읽으며, TypeScript 선언 병합과 빌드 산출물 검증을 루틴으로 두면 환경 변수 오설정으로 인한 배포 장애를 크게 줄일 수 있습니다.

배포 전에 아래 항목을 점검해 보시기 바랍니다.

- [ ] `.env.local` 및 `.env.*.local` 파일이 `.gitignore`에 등록되어 개인 로컬 설정이 저장소에 커밋되지 않는가?
- [ ] `VITE_` 접두사 변수와 `vite.config.ts`의 `define` 항목에 비밀키·인증 토큰 등 민감 정보가 포함되어 있지 않은가?
- [ ] `import.meta.env.VITE_XXX`를 구조 분해 할당이나 동적 키 조회 없이 정적 멤버 접근으로 참조하고, 불리언 문자열을 명시적으로 파싱했는가?
- [ ] 빌드 후 `dist/assets/*.js`에서 대상 환경의 엔드포인트가 정확히 치환되었는지 확인하고, 단일 이미지 재사용이 필요한 파이프라인이라면 런타임 설정 주입으로 분리했는가?

{% linkpreview "https://vite.dev/guide/env-and-mode.html" %}
