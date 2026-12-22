---
title: "vite-plugin-checker를 활용한 빌드 타임 TypeScript·ESLint 백그라운드 검사"
description: "Vite의 esbuild 트랜스파일러가 생략하는 정적 타입 검사를 vite-plugin-checker 워커 스레드로 보완하는 구성, IDE·CI 방식과의 비교, 오버레이 튜닝과 운영 주의점을 정리합니다."
date: 2026-09-02 12:00:00 +0900
tags: [vite, vite-plugin, dx, typescript]
alt_url: /en/posts/vite-plugin-checker-fast-feedback/
mermaid: true
---

> Vite는 빠른 개발 서버 응답을 위해 esbuild로 TypeScript의 타입 구문만 제거(Type Stripping)할 뿐 정적 타입 검사를 수행하지 않습니다. 이 글에서는 HMR 속도를 유지하면서 백그라운드 워커로 TypeScript와 ESLint 오류를 터미널·브라우저에 띄워 주는 `vite-plugin-checker`의 동작 구조, IDE·CI 검사와의 비교, 그리고 운영 시 주의할 리소스 함정을 정리합니다.

---

## 1. 배경: Vite의 esbuild가 타입 검사를 건너뛰는 이유

공식 TypeScript 컴파일러(`tsc`)를 트랜스파일러로 직접 사용하면 코드 변환과 전체 프로젝트의 의미 기반 타입 분석을 한 프로세스에서 처리합니다. 파일이 수천 개로 늘어나면 타입 분석에만 수 초 이상 걸려 개발 서버의 피드백 루프가 무거워집니다.

Vite는 이 병목을 줄이기 위해 개발 및 빌드 변환 경로에서 Go 기반 **esbuild**를 사용합니다.

- **esbuild의 역할**: 파일 단위로 TypeScript 인터페이스·제네릭·타입 주석만 제거(Strip)해 JavaScript로 즉시 변환합니다.
- **한계**: 프로젝트 전체 타입 그래프를 검사하지 않으므로, **명백한 타입 불일치가 있어도 변환과 `vite build`가 경고 없이 통과**합니다.

```typescript
// src/components/UserProfile.tsx
interface UserProps {
  userId: string;
  userAge: number; // 숫자 타입 기대
}

export function UserProfile(props: UserProps) {
  return <div>{props.userId} ({props.userAge})</div>;
}

// 다른 파일에서 잘못된 호출:
<UserProfile userId="namju" userAge="thirty-two" /> 
// -> esbuild는 타입 오류를 전혀 검사하지 않고 그대로 브라우저로 내보냅니다!
```

개발자가 에디터의 빨간 밑줄을 놓치거나 다른 파일의 인터페이스를 수정한 뒤 열려 있지 않은 호출부를 확인하지 않으면, 타입 오류가 그대로 번들에 실려 런타임 `NaN`이나 렌더링 버그로 이어질 수 있습니다.

---

## 2. `vite-plugin-checker` 워커 아키텍처와 대안 비교

개발 서버 메인 스레드에 동기적으로 `tsc`를 끼워 넣으면 Vite의 빠른 HMR 반응성이 깨집니다. `vite-plugin-checker`는 파일 변경 이벤트를 받아 Node.js의 백그라운드 워커에서 `tsc --noEmit`과 ESLint를 병렬 실행하고, 결과를 터미널과 브라우저 오버레이로 전달합니다.

```mermaid
flowchart TD
    A["소스 파일 변경"] --> B["Vite 메인 스레드 (esbuild HMR)"]
    A -.-> C["백그라운드 워커 (vite-plugin-checker)"]
    C --> D["tsc --noEmit / ESLint 병렬 실행"]
    D -->|"오류 감지 시"| E["터미널 출력 및 브라우저 오버레이"]
    B --> F["@vite/client 즉시 화면 갱신"]
```

실무에서는 모든 팀원이 같은 방식으로 타입을 검사할 필요는 없습니다. 로컬 플러그인, IDE 언어 서버, CI 명령의 역할을 구분해 비교하면 도입 기준이 명확해집니다.

| 비교 항목 | `vite-plugin-checker` | IDE 타입 서버 (VS Code 등) | CI / CLI (`tsc --noEmit`) |
| :--- | :--- | :--- | :--- |
| **실행 시점** | `vite dev` 실행 중 상시 감시 | 에디터에서 파일을 열거나 편집할 때 | 커밋 전·PR 빌드 시 일괄 실행 |
| **검사 범위** | 지정된 `tsconfig` 전체 프로젝트 | 주로 열려 있는 파일 중심(설정 의존) | 프로젝트·워크스페이스 전체 |
| **피드백 위치** | 터미널 + 브라우저 오버레이 뱃지 | 에디터 문제(Problems) 패널 | CI 로그 및 병합 차단 게이트 |
| **로컬 리소스 비용** | 백그라운드 워커 CPU·메모리 추가 | IDE 언어 서버 단독 사용 | 로컬 개발 중 부담 없음 |
| **권장 역할** | 개발 중 즉각적인 전역 회귀 감지 | 편집 시점 자동완성·인라인 진단 | 배포·병합 전 최종 품질 게이트 |

### 언제 `vite-plugin-checker`를 쓰지 말아야 하는가

- **저사양 노트북이나 초대형 모노레포**: 백그라운드 워커가 메인 스레드를 직접 막지는 않더라도 전체 시스템 CPU와 메모리를 함께 소비합니다. 이미 IDE 언어 서버가 메모리를 많이 쓰는 초대형 프로젝트에서는 워커를 하나 더 띄울 경우 팬 소음과 전반적인 편집 지연이 커질 수 있습니다.
- **CI 게이트를 대체하려는 목적**: `vite-plugin-checker`는 개발 중 빠른 피드백 도구이지 단독 품질 게이트가 아닙니다. PR 병합 차단은 반드시 독립된 CI 잡(`tsc --noEmit`, `eslint .`)으로 강제해야 합니다.

---

## 3. `vite-plugin-checker` 설치와 오버레이 튜닝

플러그인과 검사 대상 엔진을 개발 의존성으로 설치합니다.

```bash
pnpm add -D vite-plugin-checker typescript eslint
```

### 3.1 `vite.config.ts` 통합 설정

TypeScript 검사와 ESLint 플랫 설정을 함께 활성화하고, 브라우저 화면을 가리지 않도록 오버레이 옵션을 조정합니다.

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import checker from 'vite-plugin-checker';

export default defineConfig({
  plugins: [
    checker({
      // 1. TypeScript 정적 타입 검사 활성화
      typescript: true, // 또는 { tsconfigPath: './tsconfig.app.json' }

      // 2. ESLint 플랫 설정 검사 활성화
      eslint: {
        useFlatConfig: true,
        lintCommand: 'eslint "./src/**/*.{ts,tsx}"'
      },

      // 3. 브라우저 화면 에러 오버레이 세부 설정
      overlay: {
        initialIsOpen: false, // 첫 로딩 시 화면을 가리지 않고 뱃지 형태로 유지
        position: 'tr',       // 화면 우측 상단(Top-Right)에 표시
        badge: true           // 에러 개수를 보여주는 미니 뱃지 표시
      },

      // 4. 터미널 출력 제어
      terminal: true,

      // 5. 프레임워크별 특화 옵션 (Vue 프로젝트인 경우)
      // vueTsc: true,
      
      // 6. Biome을 사용하는 경우
      // biome: true
    })
  ]
});
```

### 3.2 오버레이와 검사 범위 튜닝 포인트

기본 설정에서는 사소한 타입 오류 하나만 생겨도 전체 화면 오버레이가 UI를 가려 레이아웃 확인이 불편해집니다. `initialIsOpen: false`와 `badge: true`를 함께 두면 우측 상단에 작은 오류 개수 뱃지만 표시되고, 필요할 때 클릭해 스택 트레이스를 펼쳐 볼 수 있습니다.

또한 저장소에 테스트(`*.spec.ts`)나 스토리북 설정이 함께 있다면 `typescript: { tsconfigPath: './tsconfig.app.json' }`처럼 앱 전용 설정만 지정해 불필요한 파일 감시를 줄이는 편이 응답 속도에 유리합니다. ESLint의 `lintCommand` 역시 `eslint.config.js`의 무시 규칙과 맞추어 개발과 CI의 검사 범위를 동일하게 유지합니다.

---

## 4. 프로덕션 빌드와 CI 파이프라인 분리 전략

`enableBuild: true` 옵션을 켜면 `vite build` 실행 시에도 타입·린트 오류가 있을 때 빌드를 중단할 수 있습니다.

```typescript
// vite.config.ts
export default defineConfig({
  plugins: [
    checker({
      typescript: true,
      enableBuild: true // 프로덕션 빌드 시 타입 에러가 있으면 빌드를 중단함
    })
  ]
});
```

다만 팀 규모나 CI 파이프라인이 커지면 빌드와 정적 검사를 명시적인 스크립트로 분리하는 편이 캐싱과 실패 원인 파악에 훨씬 유리합니다.

```json
// package.json
{
  "scripts": {
    "dev": "vite",
    "type-check": "tsc --noEmit",
    "lint": "eslint .",
    "build": "tsc --noEmit && vite build"
  }
}
```

> **운영 함정 주의**: `package.json`의 빌드 스크립트에 이미 `tsc --noEmit && vite build`를 넣어 둔 상태에서 `vite.config.ts`에 `enableBuild: true`까지 켜면 **CI에서 `tsc`가 두 번 실행**되어 빌드 시간이 불필요하게 늘어나고 메모리 부족(OOM)을 유발할 수 있습니다. CI에서 독립된 `type-check`·`lint` 잡을 운영한다면 `vite-plugin-checker`는 `enableBuild: false`로 두고 로컬 개발 피드백 전용으로만 사용하는 편이 안전합니다.
{: .prompt-warning }

---

## 5. 실시간 오류 감지와 수정 후 빌드 검증

설정이 실제로 오류를 잡는지 확인하려면 의도적으로 타입 오류가 있는 컴포넌트를 넣어 두고 개발 서버와 프로덕션 빌드를 각각 확인합니다.

### 5.1 백그라운드 워커의 실시간 타입 에러 감지 검증

개발 서버가 **154ms** 만에 준비된 직후, 백그라운드 워커가 `UserProfile.tsx`의 타입 불일치(`TS2322: Type 'string' is not assignable to type 'number'`)를 감지해 터미널에 출력한 화면입니다.

![vite-plugin-checker가 워커 스레드에서 감지한 실시간 TypeScript 에러 터미널 화면](/assets/images/2026-09-02/vite-plugin-checker-terminal-error-output.png)
_그림 1. 개발 서버가 154ms 만에 준비된 뒤 백그라운드 워커가 `TS2322` 타입 불일치를 터미널에 보고하는 화면._

HMR 서빙은 지연되지 않으면서도 에디터를 보지 않은 상태에서 터미널과 브라우저 뱃지로 즉시 오류를 인지할 수 있습니다.

### 5.2 오류 수정 후 프로덕션 빌드 통과 검증

호출부의 `userAge`를 숫자형(`userAge={32}`)으로 수정한 뒤 `pnpm run build`를 실행해 TypeScript와 ESLint 검사를 0 error로 통과하고 번들이 완성되는지 확인했습니다.

![타입 수정 후 TypeScript 및 ESLint 검사를 0 error로 통과한 빌드 결과](/assets/images/2026-09-02/vite-plugin-checker-build-pass-terminal.png)
_그림 2. 타입 오류를 수정한 뒤 TypeScript·ESLint 검사를 0 error로 통과하고 프로덕션 번들을 완료한 결과._

만약 진단 워커와 무관하게 개발 서버 첫 페이지 진입 자체가 느리다면 [Vite server.warmup 초기 로딩 속도 최적화](/posts/vite-server-warmup-initial-load-tuning/)에서 다루는 모듈 사전 변환 경로를 별도로 점검해야 합니다.

---

## 6. 정리 및 실무 도입 체크리스트

`vite-plugin-checker`는 esbuild의 빠른 HMR을 해치지 않으면서 프로젝트 전역의 타입·린트 회귀를 개발 중에 바로 드러내 줍니다. 도입 전 아래 네 가지를 점검해 팀 환경에 맞게 조정하시기 바랍니다.

- [ ] `typescript` 옵션이 테스트·스토리북 파일까지 불필요하게 감시하지 않도록 `tsconfig.app.json` 등 앱 전용 설정 경로를 지정했는가?
- [ ] `overlay: { initialIsOpen: false, badge: true }` 설정으로 평소 UI 작업을 가리지 않으면서 오류 개수만 노출하도록 조정했는가?
- [ ] `enableBuild: true`와 `package.json`의 `tsc --noEmit && vite build`가 중복 실행되지 않도록 로컬 피드백과 CI 게이트 역할을 분리했는가?
- [ ] 의도적인 타입 오류(예: `TS2322`)를 넣어 로컬 워커 감지 및 CI 잡 실패(0이 아닌 종료 코드)가 실제로 동작하는지 1회 이상 검증했는가?

{% linkpreview "https://vite-plugin-checker.netlify.app/" %}

{% linkpreview "https://vite.dev/guide/features.html" %}
