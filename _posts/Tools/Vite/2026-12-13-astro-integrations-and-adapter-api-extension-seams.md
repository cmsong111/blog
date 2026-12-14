---
title: "Astro Integrations와 Adapter API로 사내 프레임워크 확장 경계 설계하기"
description: "withastro/astro의 integrations.ts 타입과 생명주기 훅을 분석해 injectRoute, InjectedScriptStage, setAdapter, supportedAstroFeatures, setGetEnv 기반 확장 경계 설계를 정리합니다."
date: 2026-12-13 12:00:00 +0900
tags: [vite, architecture, ssr, dx, configuration]
alt_url: /en/posts/astro-integrations-and-adapter-api-extension-seams/
mermaid: true
---

> 사내 웹 프레임워크를 10개 이상의 서비스가 쓰기 시작하면 SSO 콜백, `/health` 엔드포인트, 모니터링 스크립트, 배포 환경별 예외 처리 요구가 코어로 몰립니다. `withastro/astro`(`astro@7.5.1`)의 Integrations API와 Adapter API 소스를 바탕으로 확장 요구를 패키지로 분리하고 잘못된 조합을 빌드 시점에 차단하는 설계를 정리합니다.

> 본 문서는 2026년 12월 기준 `withastro/astro` 저장소(`astro@7.5.1`)의 `packages/astro/src/types/public/integrations.ts`, `packages/astro/src/integrations/features-validation.ts`, `packages/astro/src/env/runtime.ts` 실제 소스와 공식 문서를 바탕으로 작성했습니다.
{: .prompt-info }

## 1. 사내 공통 기능을 템플릿 복사로 배포하면 생기는 구조적 한계

사내 웹 프레임워크는 대개 스타터 템플릿 저장소 하나로 시작합니다. 템플릿 안에 SSO 로그인 콜백(`/auth/callback`), 쿠버네티스 프로브용 `/health`, RUM 스크립트, 보안 헤더 미들웨어를 넣어 두고 신규 서비스 팀이 복사해 쓰게 합니다. 서비스가 2~3개일 때는 이 방식이 가장 빠릅니다.

하지만 서비스가 10~20개로 늘어나면 6개월 만에 복사된 파일이 제각각 변형됩니다. 어떤 팀은 `/health`에 DB 체크를 덧붙이고, 다른 팀은 콜백 파라미터나 RUM 로딩 시점을 임의로 바꿉니다. 이 상태에서 OAuth 패치나 모니터링 SDK 업그레이드가 필요하면 플랫폼 팀은 수십 개 저장소에 충돌이 나는 PR을 수동으로 돌려야 합니다.

반대로 모든 공통 기능과 인프라 분기를 프레임워크 코어에 몰아넣으면 코어가 비대해집니다. 정적 S3/CDN, Node.js 컨테이너, 엣지 프록시가 공존할수록 코어 내부에 배포 타깃 분기가 쌓여 릴리스 위험이 커집니다.

Astro는 이 문제를 두 확장 경계로 나눕니다. 라우트·스크립트·미들웨어·렌더러·타입을 생명주기별로 주입하는 **Integrations API**와, 배포 타깃 진입점 및 지원 기능 매트릭스를 선언하는 **Adapter API**입니다. `astro@7.5.1`의 `integrations.ts`를 보면 각 단계의 권한 경계가 타입으로 명확히 고정되어 있습니다.

## 2. 설정 단계의 경계 분리: `astro:config:setup`과 `astro:config:done`

플러그인 시스템에서 흔한 실수는 모든 훅에 같은 가변 설정 객체를 넘기는 것입니다. A 플러그인이 설정을 검증한 뒤 B 플러그인이 같은 값을 덮어쓰면 배열 등록 순서에 따라 동작이 달라집니다.

Astro의 `BaseIntegrationHooks`는 설정 변경이 허용되는 `astro:config:setup`과 읽기 전용 확정 단계인 `astro:config:done`을 분리합니다.

```ts
// withastro/astro (astro@7.5.1): packages/astro/src/types/public/integrations.ts (발췌)
export interface BaseIntegrationHooks {
  'astro:config:setup': (options: {
    config: AstroConfig;
    command: 'dev' | 'build' | 'preview' | 'sync';
    isRestart: boolean;
    updateConfig: (newConfig: DeepPartial<AstroConfig>) => AstroConfig;
    addRenderer: (renderer: AstroRenderer) => void;
    addWatchFile: (path: URL | string) => void;
    injectScript: (stage: InjectedScriptStage, content: string) => void;
    injectRoute: (injectRoute: InjectedRoute) => void;
    addClientDirective: (directive: ClientDirectiveConfig) => void;
    addDevToolbarApp: (entrypoint: DevToolbarAppEntry) => void;
    addMiddleware: (mid: AstroIntegrationMiddleware) => void;
    createCodegenDir: () => URL;
    logger: AstroIntegrationLogger;
  }) => void | Promise<void>;

  'astro:config:done': (options: {
    config: AstroConfig;
    setAdapter: (adapter: AstroAdapter) => void;
    injectTypes: (injectedType: InjectedType) => URL;
    logger: AstroIntegrationLogger;
    buildOutput: 'static' | 'server';
  }) => void | Promise<void>;
}
```

`astro:config:setup`은 구성 요소를 등록하는 유일한 창구입니다. 통합 패키지는 여기서 `updateConfig`로 Vite·Astro 설정을 병합하고, `injectRoute`·`injectScript`·`addMiddleware`(`order: 'pre' | 'post'`)로 공통 기능을 끼워 넣습니다. UI 프레임워크 독립성을 담당하는 `addRenderer`([UI-agnostic 렌더러 계약 분석](/posts/astro-react-integration-ui-agnostic-renderer/) 참고), 파일 감시용 `addWatchFile`, 코드 생성 폴더를 할당하는 `createCodegenDir`도 이 단계에 속합니다. 함께 전달되는 `command`와 `isRestart`로 빌드 전용 스크립트만 걸러 내거나 재시작 시 중복 초기화를 건너뛸 수 있습니다.

반면 `astro:config:done`에는 `updateConfig`가 없고 확정된 `config`와 최종 `buildOutput`(`'static' | 'server'`)만 전달됩니다. 핵심은 **`injectTypes`와 `setAdapter`가 `setup`이 아니라 `done`에 배치**된다는 점입니다. 가상 모듈([Vite 가상 모듈과 Environment API 구조](/posts/astro-vite-environment-api-and-virtual-modules/) 참고)의 `.d.ts` 선언은 최종 병합 설정과 `buildOutput`에 따라 달라질 수 있으므로 확정 직후 생성해야 어긋나지 않습니다. 어댑터 역시 최종 설정을 기준으로 기능 충돌을 검증해야 하므로 `done`에서 등록합니다.

```ts
// 사내 공통 플랫폼 통합 패키지 예시 (@company/platform-core)
import type { AstroIntegration } from 'astro';

export function companyPlatformIntegration(options: { serviceName: string }): AstroIntegration {
  return {
    name: '@company/platform-core',
    hooks: {
      'astro:config:setup': ({ injectRoute, injectScript, addMiddleware, command }) => {
        injectRoute({
          pattern: '/health',
          entrypoint: '@company/platform-core/routes/health.ts',
          prerender: false,
        });
        injectRoute({
          pattern: '/auth/callback',
          entrypoint: '@company/platform-core/routes/sso-callback.ts',
          prerender: false,
        });
        addMiddleware({
          order: 'pre',
          entrypoint: '@company/platform-core/middleware/trace.ts',
        });
        if (command === 'build') {
          injectScript('page', `import { initRum } from '@company/telemetry'; initRum(${JSON.stringify(options.serviceName)});`);
        }
      },
      'astro:config:done': ({ injectTypes, config, logger }) => {
        injectTypes({
          filename: 'company-platform.d.ts',
          content: `
            declare module 'virtual:company/context' {
              export const serviceName: string;
              export const siteOrigin: string | undefined;
            }
          `,
        });
        if (!config.site) {
          logger.warn('site 설정이 비어 있어 SSO 콜백 URL을 요청 Host 헤더로 대체합니다.');
        }
      },
    },
  };
}
```

서비스 저장소는 설정 배열에 이 패키지를 한 줄 등록하기만 하면 되며, 사내 공통 스펙 변경은 `package.json` 버전 업으로 전파됩니다.

```mermaid
flowchart TD
    A["사내 플랫폼 Integration 패키지"] --> B["astro:config:setup (설정 병합 · 라우트 · 미들웨어 · 스크립트)"]
    B --> C["설정 동결 (Config Freeze)"]
    C --> D["astro:config:done (injectTypes · setAdapter · 확정 검증)"]
    D --> E["astro:build:* / astro:server:* (산출물 후처리 · 개발 서버)"]
```

## 3. `InjectedScriptStage` 4단계와 스크립트·라우트 주입 설계

스크립트 주입을 `<head>` 태그 삽입 하나로만 열어 두면 요구가 충돌합니다. 테마 깜빡임 방지 코드는 HTML 파싱 직후 인라인으로 실행되어야 하고, 에러 트래커는 Vite 번들링을 거쳐야 하며, 서버 메트릭 훅은 SSR 프론트매터에서 돌아야 합니다. `integrations.ts`는 이를 `InjectedScriptStage` 4단계로 나눕니다.

```ts
// withastro/astro (astro@7.5.1): packages/astro/src/types/public/integrations.ts
export type InjectedScriptStage =
  | 'before-hydration'
  | 'head-inline'
  | 'page'
  | 'page-ssr';
```

| 단계 | 실행 시점 | Vite 처리 | 사내 활용 예 | 주의할 함정 |
| :--- | :--- | :--- | :--- | :--- |
| **`head-inline`** | 모든 페이지 `<head>` 인라인 `<script>` | **미처리 (원문 삽입)** | 테마 초기화, 부팅 플래그, 인라인 RUM | ESM `import`·TS 문법 사용 시 런타임 구문 오류, 엄격한 CSP 해시/논스 누락 주의 |
| **`before-hydration`** | 아일랜드 하이드레이션 직전 | **처리 (Vite 번들)** | 웹 컴포넌트 폴리필, 상태 브리지 | 아일랜드가 없는 순수 정적 페이지에서는 실행되지 않을 수 있음 |
| **`page`** | 모든 페이지 클라이언트 JS 번들 | **처리 (Vite 번들)** | 에러 트래킹, 클릭 분석, 세션 유지 | Zero-JS 페이지에도 번들이 추가되므로 크기 통제 필수 |
| **`page-ssr`** | 모든 페이지 서버 프론트매터 | **처리 (Vite SSR)** | 서버 메트릭 훅, SSR 로거 바인딩 | 매 요청·렌더마다 실행되므로 전역 상태 오염 금지 |

가장 주의할 지점은 `head-inline`입니다. Vite 모듈 그래프를 거치지 않고 문자열이 그대로 삽입되므로 `import`나 TypeScript 문법이 빌드를 통과한 뒤 브라우저에서 실패합니다. 반면 `page`는 Vite 번들링 혜택을 얻지만 모든 페이지에 클라이언트 청크를 붙이므로, 꼭 전체 페이지에 필요한 스크립트인지 `before-hydration`으로 좁힐 수 있는지 리뷰해야 합니다.

라우트 주입(`injectRoute`) 뒤에는 `astro:route:setup`과 `astro:routes:resolved` 훅이 이어집니다. `astro:routes:resolved`는 최종 `IntegrationResolvedRoute` 배열(`pattern`, `entrypoint`, `isPrerendered`, `origin`, `generate()`)을 넘겨주므로, 서비스 팀이 `/health` 같은 예약 경로를 덮어썼거나 `prerender`를 잘못 지정했을 때 빌드 전에 차단할 수 있습니다.

## 4. `astro:build:*` 생명주기와 산출물·프리렌더러 확장 지점

설정이 동결되고 프로덕션 빌드가 시작되면 코어는 Vite 빌드, 정적 프리렌더링, SSR 매니페스트 생성을 순차 실행합니다. `astro@7.5.1`은 빌드 구간을 다섯 훅으로 나눠 단계별 산출물만 노출합니다.

| 빌드 훅 (순서) | 주요 전달 인자 | 변경·소비 대상 | 사내 플랫폼 활용 사례 |
| :--- | :--- | :--- | :--- |
| **`astro:build:start`** | `setPrerenderer`, `logger` | 커스텀 `AstroPrerenderer` 등록 | `workerd` 등 비-Node 런타임에서 프리렌더링 실행 |
| **`astro:build:setup`** | `vite`, `pages`, `target`, `updateConfig` | 타깃(`client`/`server`)별 Vite `InlineConfig` | `ssr.external` 제어, Rolldown 엔트리 입력 조정 |
| **`astro:build:generated`** | `dir`, `routeToHeaders` | 정적 산출물 디렉토리 후처리 | 정적 페이지 `Headers`로 CDN `_headers`·Nginx 규칙 생성 |
| **`astro:build:ssr`** | `manifest`, `middlewareEntryPoint` | `SerializedSSRManifest`·미들웨어 경로 | 사내 게이트웨이 라우트 매핑, 엣지 미들웨어 패키징 |
| **`astro:build:done`** | `pages`, `dir`, `assets`, `collections` | 최종 산출물 감사·부수 파일 생성 | 사이트맵, 사내 검색 인덱스, 자산 무결성 목록 출력 |

실무에서 특히 유용한 확장은 두 가지입니다. 첫째, `astro:build:start`의 `setPrerenderer`는 `setup`, `getStaticPaths`, `render`, `teardown` 인터페이스로 프리렌더링 엔진을 교체할 수 있게 합니다. Cloudflare `workerd`나 사내 엣지 런타임에 배포할 때 빌드 시점의 정적 렌더링도 같은 런타임에서 돌려 환경 격차를 줄일 수 있습니다.

둘째, `astro:build:generated`의 `routeToHeaders`는 `adapterFeatures.staticHeaders: true`와 짝을 이룹니다. 일반 정적 빌드에서는 페이지에서 설정한 응답 헤더가 버려지지만, 이 옵션을 켜면 라우트별 `Headers` 맵이 훅으로 전달되어 어댑터가 호스트 전용 헤더 규칙 파일을 자동 생성할 수 있습니다.

## 5. Adapter API와 `supportedAstroFeatures` 기반 빌드 타임 Fail-fast

Astro는 배포 어댑터를 별도 플러그인 체계로 만들지 않고 **`astro:config:done`에서 `setAdapter()`를 호출하는 특수한 Integration**으로 통합합니다. `astro@7.5.1`의 `AstroAdapter`는 진입점 해석(`entrypointResolution: 'auto'` 권장, 기존 `createExports()` 기반 `'explicit'`는 deprecated), 빌드 출력 형태(`adapterFeatures`: `middlewareMode`, `buildOutput`, `staticHeaders` 등), 그리고 지원 기능 매트릭스(`supportedAstroFeatures`)로 구성됩니다.

사내 프레임워크가 반드시 참고할 부분은 `AstroAdapterFeatureMap`과 `validateSupportedFeatures()`의 검증 계약입니다.

```ts
// withastro/astro (astro@7.5.1): packages/astro/src/types/public/integrations.ts (발췌)
export type AdapterSupportWithMessage = {
  support: Exclude<AdapterSupportsKind, 'stable'>;
  message: string;
  suppress?: 'all' | 'default';
};

export type AdapterSupport = AdapterSupportsKind | AdapterSupportWithMessage;

export type AstroAdapterFeatureMap = {
  staticOutput?: AdapterSupport;
  hybridOutput?: AdapterSupport;
  serverOutput?: AdapterSupport;
  i18nDomains?: AdapterSupport;
  envGetSecret?: AdapterSupport;
  sharpImageService?: AdapterSupport;
};
```

`packages/astro/src/integrations/features-validation.ts`는 다섯 안정성 등급(`stable`, `deprecated`, `unsupported`, `experimental`, `limited`)을 정의하고, **어댑터가 생략한 키의 기본값을 모두 `unsupported`로 처리**합니다.

```ts
// withastro/astro (astro@7.5.1): packages/astro/src/integrations/features-validation.ts (발췌)
export const AdapterFeatureStability = {
  STABLE: 'stable',
  DEPRECATED: 'deprecated',
  UNSUPPORTED: 'unsupported',
  EXPERIMENTAL: 'experimental',
  LIMITED: 'limited',
} as const;

export function validateSupportedFeatures(
  adapterName: string,
  featureMap: AstroAdapterFeatureMap,
  settings: AstroSettings,
  logger: AstroLogger,
): ValidationResult {
  const {
    serverOutput = AdapterFeatureStability.UNSUPPORTED,
    staticOutput = AdapterFeatureStability.UNSUPPORTED,
    hybridOutput = AdapterFeatureStability.UNSUPPORTED,
    i18nDomains = AdapterFeatureStability.UNSUPPORTED,
    envGetSecret = AdapterFeatureStability.UNSUPPORTED,
    sharpImageService = AdapterFeatureStability.UNSUPPORTED,
  } = featureMap;
  // 활성화된 사용자 설정과 featureMap을 대조해 미지원 조합이면 즉시 실패
}
```

이 **기본 거부(Deny-by-default)** 원칙 덕분에 코어 팀이 새 기능을 추가해도 구버전 어댑터로 미지원 기능이 조용히 배포되지 않습니다. 또한 `AdapterSupportWithMessage`로 사내 맥락에 맞는 대체 어댑터 안내 문구를 바로 띄울 수 있습니다.

```ts
// 사내 정적 S3/CDN 어댑터 예시 (@company/adapter-s3-static)
import type { AstroIntegration } from 'astro';

export function companyS3StaticAdapter(): AstroIntegration {
  return {
    name: '@company/adapter-s3-static',
    hooks: {
      'astro:config:done': ({ setAdapter }) => {
        setAdapter({
          name: '@company/adapter-s3-static',
          entrypointResolution: 'auto',
          adapterFeatures: { buildOutput: 'static', staticHeaders: true },
          supportedAstroFeatures: {
            staticOutput: 'stable',
            hybridOutput: {
              support: 'unsupported',
              message: 'S3 정적 어댑터는 SSR을 지원하지 않습니다. @company/adapter-k8s-node로 전환하세요.',
            },
            serverOutput: {
              support: 'unsupported',
              message: 'output: "server"는 S3 버킷에 배포할 수 없습니다.',
            },
            envGetSecret: {
              support: 'unsupported',
              message: '정적 빌드에서는 getSecret()을 사용할 수 없습니다.',
            },
            sharpImageService: 'stable',
          },
        });
      },
    },
  };
}
```

서비스 팀이 정적 S3 어댑터에서 실수로 SSR 라우트나 서버 비밀값을 켜면 프로덕션 500 장애 대신 CI 빌드 단계에서 안내 메시지와 함께 즉시 실패합니다.

## 6. `setGetEnv()` 브리지로 비밀값 조회를 런타임에서 분리하기

서비스 코드에 `process.env.PAYMENT_API_KEY`를 직접 쓰면 Node.js 컨테이너 외의 환경(엣지 `env` 바인딩, Kubernetes 시크릿 파일 마운트, Vault/KMS)으로 옮길 때마다 비즈니스 코드를 고쳐야 합니다. Astro는 `astro/env/setup`의 `setGetEnv()` 브리지로 이 의존성을 어댑터로 넘깁니다.

```ts
// withastro/astro (astro@7.5.1): packages/astro/src/env/runtime.ts (발췌)
export type GetEnv = (key: string) => string | undefined;
let _getEnv: GetEnv = (key) => process.env[key];

export function setGetEnv(fn: GetEnv) {
  _getEnv = fn;
  _onSetGetEnv();
}

export function getEnv(...args: Parameters<GetEnv>) {
  return _getEnv(...args);
}
```

기본값은 `process.env[key]`이지만, 배포 어댑터의 `serverEntrypoint`가 서버 부팅 직후 `setGetEnv()`를 호출해 타깃 런타임의 조회 전략으로 교체합니다. 동시에 빌드 시점에는 `supportedAstroFeatures.envGetSecret`이 해당 어댑터의 지원 여부를 검증합니다.

```ts
// 사내 K8s 어댑터 서버 진입점 예시 (@company/adapter-k8s-node/server.ts)
import fs from 'node:fs';
import { setGetEnv } from 'astro/env/setup';

const secretCache = new Map<string, string>();

setGetEnv((key) => {
  if (secretCache.has(key)) return secretCache.get(key);
  const mountedPath = `/var/run/secrets/company/${key}`;
  if (fs.existsSync(mountedPath)) {
    const value = fs.readFileSync(mountedPath, 'utf8').trim();
    secretCache.set(key, value);
    return value;
  }
  return process.env[key];
});
```

덕분에 제품 코드는 `import { getSecret } from 'astro:env/server'`만 호출하면 로컬 `.env`, Kubernetes 시크릿 볼륨, 엣지 바인딩을 코드 수정 없이 오갈 수 있습니다.

## 7. 사내 프레임워크 확장 경계 비교와 도입 전 체크리스트

확장 경계를 도입하기 전에 조직 규모와 배포 타깃 수에 맞는 전략인지 비교해야 합니다.

| 확장 설계 방식 | 장점 | 사내 운영 시 한계 | 적합한 규모 |
| :--- | :--- | :--- | :--- |
| **스타터 템플릿 복사** | 초기 구축 속도 빠름 | 서비스 10개 이상에서 보안·공통 패치 전파 불가 | 서비스 1~3개 |
| **내부 객체 직접 변이** | 단기 예외 처리 빠름 | 코어 리팩토링 시 사내 플러그인 전체 연쇄 파손 | 비권장 |
| **생명주기 훅 + 제한된 주입 + 기능 매트릭스** | 안전한 업그레이드, 선언적 배포, 빌드 타임 Fail-fast | 초기 훅 계약·타입·호환성 테스트 비용 필요 | 서비스 5~10개+ 또는 배포 타깃 2개+ |

**언제 쓰지 말아야 하는가**: 사내 웹 서비스가 2~3개뿐이고 배포 환경도 단일 Kubernetes Node.js 컨테이너로 고정되어 있다면, 기능 매트릭스나 커스텀 프리렌더러 추상화는 과설계입니다. 이 단계에서는 공통 npm 유틸리티와 단일 설정 프리셋만으로 충분합니다. 확장 경계는 여러 팀의 요구나 배포 타깃이 코어에서 실제로 충돌하기 시작할 때 여는 편이 안전합니다.

> 주의: `updateConfig` 같은 설정 병합 훅을 열 때는 반드시 **설정 동결 시점**을 강제해야 합니다. `done`이나 `build` 단계에서 설정을 다시 바꿀 수 있으면 앞서 실행된 어댑터 검증과 `injectTypes` 결과가 무효화됩니다. 또한 `head-inline`처럼 번들러를 우회하는 원시 주입은 CSP와 문법 검증 사각지대가 되므로, 플랫폼 패키지 CI에서 실제 HTML 출력과 브라우저 콘솔을 함께 검증해야 합니다.
{: .prompt-warning }

사내 프레임워크 확장 경계를 설계할 때 아래 다섯 항목을 점검해 보시기 바랍니다.

- [ ] 공통 라우트·미들웨어·스크립트·가상 모듈 `.d.ts`를 템플릿 복사가 아니라 선언적 훅(`injectRoute`, `addMiddleware`, `injectScript`, `injectTypes`)으로 주입하는가?
- [ ] 설정 변경(`setup`)과 읽기 전용 확정·타입 생성·어댑터 등록(`done`)을 분리해 훅 순서 레이스를 차단했는가?
- [ ] 번들러 미처리(`head-inline`)와 Vite 처리(`before-hydration`, `page`, `page-ssr`) 스크립트 단계를 분리해 Zero-JS 페이지 오염을 막는가?
- [ ] 배포 어댑터가 기본 거부(Deny-by-default) 기능 매트릭스를 선언해 미지원 조합을 빌드 타임에 Fail-fast 차단하는가?
- [ ] 비밀값 조회(`setGetEnv`), 프리렌더링(`setPrerenderer`), 정적 헤더(`routeToHeaders`)를 어댑터 브리지로 분리해 서비스 코드의 인프라 결합도를 낮췄는가?

### 참고 자료

{% linkpreview "https://github.com/withastro/astro/blob/main/packages/astro/src/types/public/integrations.ts" %}

{% linkpreview "https://docs.astro.build/en/reference/integrations-reference/" %}

{% linkpreview "https://docs.astro.build/en/reference/adapter-reference/" %}
