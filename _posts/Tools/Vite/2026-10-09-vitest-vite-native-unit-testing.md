---
title: "Vitest 실무 설정과 모킹·워커 풀·커버리지 베스트 프랙티스"
description: "Vitest가 Vite의 ModuleRunner를 재사용하는 구조와 실행 환경, 워커 풀 격리, vi.mock 호이스팅, V8 커버리지, CI 튜닝 실무 베스트 프랙티스를 정리합니다."
date: 2026-10-09 12:00:00 +0900
tags: [vite, testing, frontend, typescript, ci-cd]
alt_url: /en/posts/vitest-vite-native-unit-testing/
mermaid: true
---

> Vite 프로젝트에 Jest를 붙이면 빌드 파이프라인과 테스트 변환기가 둘로 갈라지면서 경로 별칭, ESM 해석, 플러그인 동작이 어긋나기 쉽습니다. 이 글에서는 `vitest-dev/vitest` 소스를 기준으로 Vitest가 Vite의 `createServer()`와 `ModuleRunner`를 재사용하는 내부 구조와 실무에서 바로 적용할 환경·워커 풀·모킹·커버리지·CI 베스트 프랙티스를 정리합니다.

> 내부 구조와 기본 옵션 분석은 `vitest-dev/vitest` v4/v5 생태계(`peerDependencies.vite: "^6.4.0 || ^7.0.0 || ^8.0.0"`)와 Vite `v8.4.3` 소스를 기준으로 작성했습니다.
{: .prompt-info }

| 영역 | 실무 권장 기준 | 피해야 할 안티패턴 |
| :--- | :--- | :--- |
| **설정 구조** | `vite.config.ts`에서 `vitest/config`의 `defineConfig` 사용, 단위/UI는 `test.projects`로 분리 | 레거시 `test.workspace` / `test.poolOptions` 복사, `@vitest/*` 부속 패키지 버전 불일치 |
| **실행 환경** | 순수 로직은 `node`, 일반 컴포넌트는 `happy-dom`, 실제 레이아웃·브라우저 API는 Browser Mode | 모든 단위 테스트에 전역 `jsdom`을 적용해 스위트 기동 지연 유발 |
| **모킹 정리** | `clearMocks: true`와 함께 `restoreMocks: true` 활성화, 모듈 경계 모킹은 `vi.hoisted()` 활용 | `vi.spyOn(globalThis, 'fetch')` 후 복원 누락으로 테스트 간 상태 오염 |
| **커버리지·CI** | `provider: 'v8'` + 임계치(`thresholds`) 적용, CI는 `vitest run`과 워커 수 제한으로 OOM 방지 | 워치 모드를 그대로 두거나 무제한 병렬 워커로 CI 컨테이너 메모리 초과 |

---

## 1. Jest 이중 파이프라인의 마찰과 Vitest의 통합 아키텍처

Jest는 성숙한 테스트 프레임워크지만, Vite 프로젝트에 붙이면 두 가지 구조적 마찰이 반복됩니다. 첫째는 설정 중복입니다. Vite에서는 [TypeScript 경로 별칭 설정](/posts/vite-typescript-path-aliases/)과 CSS Modules, SVG 플러그인을 `vite.config.ts`에 선언합니다. Jest는 이를 읽지 못해 `jest.config.ts`에 `moduleNameMapper`와 `transform`을 복제해야 하므로, 설정이 조금만 어긋나도 개발 서버에서는 뜨는 모듈이 테스트에서만 깨집니다.

둘째는 트랜스파일 이원화와 ESM 마찰입니다. Vite는 네이티브 ESM 기반의 고속 변환기(Oxc/Rolldown, 이전 세대 esbuild/Rollup)로 동작하지만, Jest는 CommonJS 실행 모델을 중심으로 설계되어 `ts-jest`나 `babel-jest` 계층을 따로 거쳐야 합니다. 순수 ESM 패키지를 불러올 때도 `--experimental-vm-modules` 플래그나 `transformIgnorePatterns` 예외를 수동 관리해야 해 구동 속도와 유지보수 비용이 모두 늘어납니다.

Vitest는 이 이중 파이프라인을 없애고 Vite 자체를 테스트 엔진으로 삼습니다. `packages/vitest/package.json`을 보면 `vite`가 필수 `peerDependencies`(`"^6.4.0 || ^7.0.0 || ^8.0.0"`)로 지정되어 있습니다. 실행 시 `packages/vitest/src/node/vite.ts`의 `createViteServer()`가 Vite의 `createServer(inlineConfig)`를 직접 호출해 기존 `vite.config.ts`의 `resolve.alias`, `define`, `plugins`를 그대로 상속받습니다.

테스트 전용 기능은 `packages/vitest/src/node/plugins/index.ts`의 `VitestCorePlugin`이 Vite의 [플러그인 라이프사이클 훅](/posts/vite-plugin-lifecycle-hooks-overview/) 위에 주입합니다. 내부에 `CSSEnablerPlugin`, `MocksPlugins`, `CoverageTransform`, `VitestCoreResolver`, `NormalizeURLPlugin`, `MetaEnvReplacerPlugin`, `SsrRunnerFixerPlugin`을 등록하며, `configResolved` 훅에서 `watch`가 꺼져 있으면(`vitest run`·CI) `server.watch = null`로 설정해 파일 감시 오버헤드도 제거합니다.

변환된 모듈을 워커에서 실행하는 계층은 `packages/vitest/src/runtime/moduleRunner/moduleRunner.ts`의 `VitestModuleRunner`입니다. `vite/module-runner`의 `ModuleRunner`를 직접 상속하며, `VitestTransport` RPC로 Vite 서버에서 변환 결과를 받아 `hmr: false`, `sourcemapInterceptor: 'prepareStackTrace'` 옵션으로 평가합니다. 덕분에 스택 트레이스가 원본 TypeScript 줄 번호를 정확히 가리키고, 개발 서버와 동일한 변환 결과를 테스트에서도 얻습니다.

```mermaid
flowchart TD
    Config["vite.config.ts (alias, plugins, test)"] --> Server["Vite Server (createViteServer)"]
    Server --> Plugins["VitestCorePlugin (Mocks, Coverage, Resolver)"]
    Plugins --> Transport["VitestTransport RPC"]
    Transport --> Runner["VitestModuleRunner (vite/module-runner)"]
    Runner --> Pool["Worker Pool (forks / threads / browser)"]
```

---

## 2. 단일 vite.config.ts 통합 설정과 프로젝트 분리 전략

가장 단순한 통합 방법은 `vite.config.ts`의 `defineConfig` 임포트 경로만 `vite`에서 `vitest/config`로 바꾸는 것입니다. 빌드 설정과 테스트 설정이 커져 분리해야 한다면 `vitest.config.ts`를 따로 두고 `mergeConfig(viteConfig, defineConfig({ test: ... }))`로 합칩니다. `vitest`와 `@vitest/coverage-v8`, `@vitest/ui`, `@vitest/browser-playwright` 같은 부속 패키지는 내부 RPC 프로토콜을 공유하므로 반드시 같은 메이저·마이너 버전으로 맞춰야 합니다.

```bash
# Vitest 핵심 러너, V8 커버리지, DOM 테스트 도구 설치
pnpm add -D vitest @vitest/coverage-v8 happy-dom @testing-library/react @testing-library/jest-dom
```

Vitest 4 이후 스키마 변화도 챙겨야 합니다. `packages/vitest/src/node/config/resolveConfig.ts`를 보면 `test.poolOptions`는 제거되어 모든 풀 옵션이 `test` 최상위 키로 승격되었고, `test.workspace` 역시 제거되어 `test.projects`로 통합되었습니다.

```typescript
// vite.config.ts
import { defineConfig } from 'vitest/config';
import react from '@vitejs/plugin-react';
import path from 'node:path';

export default defineConfig({
  plugins: [react()],
  resolve: {
    alias: {
      '@': path.resolve(__dirname, './src'),
    },
  },
  test: {
    globals: false,
    environment: 'happy-dom',
    setupFiles: ['./src/test/setup.ts'],
    clearMocks: true,
    restoreMocks: true,
    coverage: {
      provider: 'v8',
      reporter: ['text', 'json', 'html'],
      exclude: ['node_modules/', 'src/test/**', '**/*.d.ts'],
      thresholds: {
        statements: 80,
        branches: 80,
        functions: 80,
        lines: 80,
      },
    },
  },
});
```

설정에서 자주 헷갈리는 두 가지를 구분해 두어야 합니다. 먼저 `setupFiles`는 각 테스트 파일 실행 전 워커 내부에서 매번 실행되어 매처 등록이나 `afterEach` 정리에 쓰고, `globalSetup`은 메인 프로세스에서 스위트 전후 딱 한 번 실행되어 테스트 컨테이너나 목 서버 기동에 씁니다. 다음으로 모킹 정리 옵션은 `clearMocks`(호출 기록만 삭제), `mockReset`(기록+구현 초기화), `restoreMocks`(`vi.spyOn` 원본 메서드까지 복원)로 나뉩니다. `packages/vitest/src/defaults.ts`의 기본값은 `clearMocks: true`, `restoreMocks: false`이므로 전역 `fetch` 등을 스파이할 때는 `restoreMocks: true`를 명시하는 편이 안전합니다.

```typescript
// src/test/setup.ts
import '@testing-library/jest-dom/vitest';
import { cleanup } from '@testing-library/react';
import { afterEach, vi } from 'vitest';

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});
```

순수 유틸리티와 UI 컴포넌트가 섞인 저장소라면 `test.projects`로 단위 테스트(`node`)와 UI 테스트(`happy-dom`)를 분리해 불필요한 DOM 초기화 비용을 줄입니다.

```typescript
// vitest.config.ts (프로젝트 분리 예시)
import { defineConfig, mergeConfig } from 'vitest/config';
import viteConfig from './vite.config';

export default mergeConfig(
  viteConfig,
  defineConfig({
    test: {
      projects: [
        {
          extends: true,
          test: {
            name: 'unit',
            include: ['src/**/*.unit.spec.ts'],
            environment: 'node',
          },
        },
        {
          extends: true,
          test: {
            name: 'ui',
            include: ['src/**/*.ui.spec.tsx'],
            environment: 'happy-dom',
            setupFiles: ['./src/test/setup.ts'],
          },
        },
      ],
    },
  }),
);
```

---

## 3. 실행 환경 선택 기준: node, happy-dom, jsdom, Browser Mode

Vitest의 `test.environment` 기본값은 `node`입니다. 모든 테스트에 전역 DOM 시뮬레이터를 켜 두면 순수 함수나 API 클라이언트 테스트까지 매 파일마다 가상의 `window`와 `document`를 생성하느라 속도가 떨어집니다. 테스트가 실제로 사용하는 API 계층에 맞춰 환경을 골라야 합니다.

| 실행 환경 | 패키지 | 구동 속도 | DOM·CSSOM 충실도 | 적합한 대상 |
| :--- | :--- | :--- | :--- | :--- |
| **`node` (기본값)** | Node.js 네이티브 | 가장 빠름 | 없음 | 순수 유틸리티, 도메인 로직, API 클라이언트, BFF |
| **`happy-dom`** | `happy-dom` | 빠름 | 중상 (핵심 DOM·Fetch) | 대다수 React/Vue 컴포넌트 단위 테스트 |
| **`jsdom`** | `jsdom` | 보통 | 높음 (WHATWG 표준) | Jest 마이그레이션, 세부 DOM API 의존 코드 |
| **Browser Mode** | `@vitest/browser-playwright` 등 | 느림 | 100% (실제 엔진) | 레이아웃 계산, 포커스 트랩, CSS 미디어 쿼리, Canvas |

**시뮬레이션 DOM(`happy-dom`, `jsdom`)을 쓰지 말아야 할 때**는 실제 렌더링 엔진이 필요한 검증입니다. 두 도구는 Node.js 위에서 DOM API만 JS로 흉내 낼 뿐 레이아웃·페인트 엔진이 없습니다. `getBoundingClientRect()` 좌표, `ResizeObserver`/`IntersectionObserver` 뷰포트 반응, `position: sticky`, 키보드 포커스 트랩을 `jsdom`에서 폴리필과 목으로 검증하면 테스트는 통과해도 실제 브라우저에서 깨지는 거짓 양성만 늘어납니다.

반대로 **Browser Mode를 쓰지 말아야 할 때**는 렌더링과 무관한 순수 로직입니다. 포맷터·스키마 검증·리듀서를 브라우저에 올리면 컨텍스트 기동과 IPC 비용만 낭비합니다. 실무에서는 순수 로직은 `node`, 일반 컴포넌트는 `happy-dom`/`jsdom`(개별 파일은 `// @vitest-environment happy-dom` 주석 활용), 레이아웃·Web API 계약이 핵심인 위젯만 Browser Mode로 나누는 3단 구성이 가장 효율적입니다.

---

## 4. 워커 풀(forks·threads) 격리 구조와 성능 트레이드오프

테스트 파일이 늘어나면 속도와 안정성을 좌우하는 핵심 옵션은 `pool`과 `isolate`입니다. `packages/vitest/src/node/pools/workers/`에는 `forksWorker.ts`, `threadsWorker.ts`, `vmForksWorker.ts`, `vmThreadsWorker.ts` 4종의 실행 워커와 타입 검사용 `typecheckWorker.ts`가 구현되어 있습니다.

Vitest 4 이후 `packages/vitest/src/node/config/resolveConfig.ts`는 `resolved.pool ??= 'forks'`를 기본값으로 둡니다. 기존 기본값이던 `threads`(`node:worker_threads`)는 기동이 빠르고 메모리를 덜 쓰지만, `process.chdir()`를 지원하지 않고 네이티브 C++ 애드온(`sharp`, `canvas`, `bcrypt`, `better-sqlite3`)을 불러올 때 종료 시 세그멘테이션 폴트나 멈춤(hang)이 발생할 수 있습니다. `forks`(`node:child_process`)는 독립 OS 자식 프로세스로 실행되어 이러한 충돌을 원천 차단합니다.

| 워커 풀 (`pool`) | Node.js 기반 | 속도·메모리 | 장점 | 주의점 |
| :--- | :--- | :--- | :--- | :--- |
| **`forks` (기본값)** | `node:child_process` | 보통 | 최고 수준 격리, 네이티브 애드온·`process.chdir()` 안전 | 워커 수가 많을 때 `threads`보다 메모리 점유 높음 |
| **`threads`** | `node:worker_threads` | 빠름, 저메모리 | 순수 JS/TS 스위트에서 높은 처리량 | `process.chdir()` 미지원, 네이티브 애드온 종료 오류 가능 |
| **`vmThreads`** | `worker_threads` + `node:vm` | 매우 빠른 격리 | 파일 간 경량 VM 컨텍스트 초기화 | `vm` 메모리 누수 위험, 컨텍스트 간 `instanceof` 함정 |
| **`vmForks`** | `child_process` + `node:vm` | 빠른 격리 + 안전 | `vm` 속도와 자식 프로세스 안정성 절충 | `vm` 컨텍스트 제약 동일, 메모리 모니터링 필요 |

`isolate: false` 옵션도 자주 검토합니다. 기본값 `isolate: true`는 파일마다 모듈 그래프와 전역 상태를 초기화해 오염을 막지만, 대형 UI 라이브러리를 반복 임포트하면 평가 비용이 누적됩니다. `isolate: false`를 켜면 워커 내 모듈 캐시를 재사용해 속도가 빨라지지만, 한 파일에서 `process.env.TZ`나 싱글톤 상태를 바꾸고 복원하지 않으면 실행 순서에 따라 간헐적으로 깨지는 플레이키 테스트가 생깁니다. 상태 없는 `unit` 프로젝트에만 선별 적용하고 DOM·상태 테스트는 `isolate: true`를 유지하는 편이 안전합니다.

---

## 5. vi.mock 호이스팅 원리와 실무 모킹·인소스 테스트 패턴

ESM의 정적 `import`는 모듈 본문보다 먼저 평가됩니다. 만약 `vi.mock('./paymentGateway')`가 작성된 위치에서 그대로 실행된다면 이미 상단 `import`가 원본 모듈을 바인딩한 뒤라 모킹이 먹히지 않습니다. Vitest는 `packages/vitest/src/node/plugins/mocks.ts`에서 `@vitest/mocker/node`의 `hoistMocksPlugin`과 `automockPlugin`을 Vite 변환 단계에 끼워 넣어 `vi.mock()`, `vi.unmock()`, `vi.hoisted()` 호출을 모든 `import` 문 위로 AST 호이스팅합니다.

이 원리 때문에 본문에 선언한 `const mockCharge = vi.fn()`을 `vi.mock` 팩토리 안에서 바로 참조하면 `ReferenceError: Cannot access 'mockCharge' before initialization`이 발생합니다. 팩토리에서 쓸 스파이는 반드시 `vi.hoisted()`로 함께 끌어올려야 합니다.

```typescript
// src/services/orderService.spec.ts (vi.hoisted + vi.mock 패턴)
import { describe, it, expect, vi } from 'vitest';

const { mockCharge } = vi.hoisted(() => ({
  mockCharge: vi.fn(),
}));

vi.mock('./paymentGateway', () => ({
  chargeCard: mockCharge,
}));

import { checkoutOrder } from './orderService';

describe('checkoutOrder', () => {
  it('결제 게이트웨이에 합산 금액을 전달한다', async () => {
    mockCharge.mockResolvedValueOnce({ approved: true, txId: 'tx_1001' });

    const receipt = await checkoutOrder([{ price: 12000, qty: 2 }]);

    expect(mockCharge).toHaveBeenCalledWith(24000);
    expect(receipt.txId).toBe('tx_1001');
  });
});
```

실무에서는 모킹 범위를 바깥쪽 경계로 좁혀야 구현 결합을 피할 수 있습니다. 순수 포맷터는 모킹 없이 입력과 폴백을 직접 검증하고, 네트워크·시간·환경 변수는 `vi.spyOn(globalThis, 'fetch')`·`vi.useFakeTimers()`·`vi.stubEnv()`로 시스템 경계만 가로챕니다. `vi.mock()`은 테스트 환경에서 초기화가 불가능한 외부 SDK에만 제한적으로 씁니다.

```typescript
// src/utils/formatters.ts
export function formatCurrency(amount: number, currency: string = 'KRW'): string {
  if (Number.isNaN(amount)) return '0 원';
  return new Intl.NumberFormat('ko-KR', {
    style: 'currency',
    currency,
  }).format(amount);
}
```

```typescript
// src/utils/formatters.spec.ts
import { describe, it, expect } from 'vitest';
import { formatCurrency } from './formatters';

describe('formatCurrency', () => {
  it('올바른 원화 포맷 문자열을 반환한다', () => {
    const result = formatCurrency(15000);
    expect(result).toMatch(/15,000/);
  });

  it('NaN 입력 시 기본 폴백 문자열을 반환한다', () => {
    expect(formatCurrency(NaN)).toBe('0 원');
  });
});
```

```typescript
// src/services/apiClient.ts
export interface UserResponse {
  id: number;
  name: string;
  role: string;
}

export async function fetchUserProfile(userId: number): Promise<UserResponse> {
  const response = await fetch(`/api/users/${userId}`, {
    headers: {
      Authorization: 'Bearer test-token',
    },
  });

  if (!response.ok) {
    throw new Error(`API error: ${response.status}`);
  }

  return response.json();
}
```

```typescript
// src/services/apiClient.spec.ts
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { fetchUserProfile } from './apiClient';

describe('apiClient', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  it('GET /api/users/{id} 정상 호출 시 파싱된 사용자 객체를 반환한다', async () => {
    const mockUser = { id: 1, name: '김남주', role: 'admin' };

    const fetchSpy = vi.spyOn(globalThis, 'fetch').mockResolvedValueOnce({
      ok: true,
      status: 200,
      json: async () => mockUser,
    } as Response);

    const data = await fetchUserProfile(1);

    expect(data).toEqual(mockUser);
    expect(fetchSpy).toHaveBeenCalledTimes(1);
    expect(fetchSpy).toHaveBeenCalledWith('/api/users/1', {
      headers: { Authorization: 'Bearer test-token' },
    });
  });

  it('응답이 실패(401 Unauthorized)할 경우 에러를 던진다', async () => {
    vi.spyOn(globalThis, 'fetch').mockResolvedValueOnce({
      ok: false,
      status: 401,
    } as Response);

    await expect(fetchUserProfile(99)).rejects.toThrow('API error: 401');
  });
});
```

감시 모드 없이 1회 일괄 실행할 때는 `pnpm vitest run`을 사용합니다.

```bash
# 전체 테스트 스위트 1회 일괄 실행 (비대화형 모드)
pnpm vitest run
```

![Vitest 단위 테스트 및 Mocking 스위트 실행 결과](/assets/images/2026-10-09/vitest-run-terminal-pass.png)
_그림 1. `pnpm vitest run` 실행으로 4개 테스트 파일(18개 테스트)이 312ms 만에 통과한 기록_

비공개 헬퍼를 export하지 않고 바로 검증하고 싶다면 **인소스 테스트(In-Source Testing)**를 활용할 수 있습니다. `test.includeSource: ['src/**/*.{js,ts}']`와 `define: { 'import.meta.vitest': 'undefined' }`를 설정하면 프로덕션 빌드 시 해당 블록이 데드 코드로 제거됩니다. 다만 컴포넌트 테스트나 긴 모킹까지 소스 파일에 넣으면 가독성이 떨어지므로 작은 순수 헬퍼에만 제한해 씁니다.

```typescript
// src/utils/slugify.ts (인소스 테스트 예시)
function normalizeSpaces(input: string): string {
  return input.trim().replace(/\s+/g, '-');
}

export function toSlug(title: string): string {
  return normalizeSpaces(title).toLowerCase();
}

if (import.meta.vitest) {
  const { it, expect } = import.meta.vitest;
  it('연속 공백을 단일 하이픈으로 치환한다', () => {
    expect(normalizeSpaces('  hello   vitest  ')).toBe('hello-vitest');
  });
}
```

---

## 6. 코드 커버리지(v8 vs istanbul) 동작 원리와 품질 게이트

Vitest는 `@vitest/coverage-v8`과 `@vitest/coverage-istanbul` 두 프로바이더를 공식 지원하며, `coverageConfigDefaults`(`packages/vitest/src/defaults.ts`)의 기본값은 `v8`입니다. **`v8`**은 Node.js 내장 V8 프로파일러로 바이트코드 실행 범위를 수집한 뒤 소스맵과 AST(`ast-v8-to-istanbul`)로 리매핑하므로 사전 계측 오버헤드가 없어 빠릅니다. **`istanbul`**은 `CoverageTransform` 단계에서 AST에 카운터 코드를 직접 삽입해 다소 느리지만, Firefox·WebKit 같은 비-V8 Browser Mode 환경에서도 동작합니다.

| 비교 항목 | `@vitest/coverage-v8` (기본값) | `@vitest/coverage-istanbul` |
| :--- | :--- | :--- |
| **계측 방식** | V8 네이티브 프로파일러 + AST 리매핑 | 실행 전 Babel AST 카운터 삽입 |
| **속도·메모리** | 빠름, 오버헤드 낮음 | 상대적으로 느림 |
| **지원 런타임** | Node.js, Chromium Browser Mode | Node.js 및 모든 브라우저(Firefox·WebKit 포함) |
| **권장 사용처** | 대다수 Node·DOM·Chromium CI 환경 | 크로스 브라우저 커버리지 또는 레거시 Istanbul 일치 필요 시 |

```bash
# v8 커버리지 측정 및 임계치(80%) 품질 게이트 검증
pnpm vitest run --coverage
```

![Vitest v8 커버리지 리포트 테이블 및 임계치 통과 검증](/assets/images/2026-10-09/vitest-coverage-v8-report.png)
_그림 2. `@vitest/coverage-v8` 측정 결과(구문 94.82%, 분기 91.66%, 함수 95.23%, 라인 94.82%) 및 80% 임계치 통과 화면_

100% 라인 커버리지를 강제하면 단순 보일러플레이트까지 형식적인 테스트가 붙어 리팩토링 비용만 커집니다. 실무에서는 에러 응답(`!response.ok`)과 폴백이 몰려 있는 **분기(Branches) 지표**를 우선 보고, `*.d.ts`·테스트 헬퍼·단순 배럴 파일은 `coverage.exclude`로 제외하며, 레거시 저장소는 `thresholds.autoUpdate: true`나 `perFile: true`로 점진적 하한선을 두는 편이 효과적입니다.

---

## 7. CI 파이프라인 튜닝과 실무 운영 체크리스트

Vitest는 CI 환경에서 기본값을 자동 조정합니다. `packages/vitest/src/defaults.ts`에서 `watch`는 `!isCI && process.stdin.isTTY && !isAgent`, `allowOnly`는 `!isCI`로 계산되므로 CI에서는 감시 모드가 꺼지고(`server.watch = null`), 실수로 커밋된 `it.only`가 있으면 빌드를 실패시킵니다. `engines.node`가 `"^22.12.0 || ^24.0.0 || >=26.0.0"`이므로 워크플로우도 Node.js 22 LTS 이상으로 맞추고, 2 vCPU 러너에서 스위트가 커지면 `maxWorkers` 제한이나 `--shard=1/3` + `--merge-reports` 분할 실행을 적용합니다.

```yaml
# .github/workflows/test.yml
name: Unit Test & Coverage

on:
  push:
    branches: [main]
  pull_request:
    branches: [main]

jobs:
  test:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: pnpm/action-setup@v4
        with:
          version: 9
      - uses: actions/setup-node@v4
        with:
          node-version: 22
          cache: 'pnpm'

      - run: pnpm install --frozen-lockfile
      - name: Run Vitest with Coverage
        run: pnpm vitest run --coverage --reporter=default --reporter=github-actions
```

> **실무 운영 시 자주 터지는 함정 3가지**:
> 1. **개발 전용 플러그인 간섭**: 로컬 HTTPS, 번들 분석기, PWA 플러그인이 `vite.config.ts`에 그대로 있으면 테스트 기동 시 함께 로드됩니다. `!process.env.VITEST` 분기로 제외하세요.
> 2. **가짜 타이머 누수**: `vi.useFakeTimers()` 후 `vi.useRealTimers()`로 복원하지 않으면 후속 테스트의 `setTimeout`이나 `waitFor`가 타임아웃으로 멈춥니다.
> 3. **패키지 버전 불일치**: `vitest`와 `@vitest/coverage-v8`·`@vitest/browser-playwright`의 마이너 버전이 어긋나면 RPC 직렬화 오류가 발생합니다.
{: .prompt-warning }

팀 저장소에 Vitest를 도입하거나 Jest에서 전환할 때는 아래 다섯 항목을 점검합니다.

- [ ] `vitest`와 `@vitest/*` 부속 패키지 버전을 동일하게 고정하고 `vite`(`^6.4 || ^7 || ^8`) 및 Node.js(22+) 호환성을 확인했는가?
- [ ] `vite.config.ts`의 별칭·필수 플러그인은 공유하되 개발 전용 플러그인은 `!process.env.VITEST`로 제외했는가?
- [ ] 순수 로직(`node`), 컴포넌트 단위(`happy-dom`/`jsdom`), 레이아웃 검증(Browser Mode)을 `test.projects` 또는 `@vitest-environment`로 분리했는가?
- [ ] `vi.mock()` 팩토리의 참조 변수는 `vi.hoisted()`로 선언하고 `restoreMocks: true`와 타이머 복원으로 상태 누수를 차단했는가?
- [ ] CI에서 `vitest run --coverage`로 임계치 미달 시 `exit 1`을 반환하게 두고 브랜치 보호 규칙에 연결했는가?

### 참고 자료

{% linkpreview "https://vitest.dev/guide/" %}

{% linkpreview "https://vitest.dev/config/" %}

{% linkpreview "https://vitest.dev/guide/mocking" %}

{% linkpreview "https://vitest.dev/guide/coverage" %}
