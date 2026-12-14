---
title: "Astro의 Vite Environment API 4개 환경 분리와 가상 모듈 설계"
description: "withastro/astro의 constants.ts, vite-plugin-environment, manifest/virtual-module.ts 소스를 분석해 client·ssr·astro·prerender 4개 환경 분리와 서버 전용 가상 모듈 격리 패턴을 정리합니다."
date: 2026-12-10 12:00:00 +0900
tags: [vite, vite-plugin, ssr, architecture, dev-server]
alt_url: /en/posts/astro-vite-environment-api-and-virtual-modules/
mermaid: true
---

> 사내 웹 프레임워크가 Node 서버, 정적 CDN, 엣지 워커처럼 여러 배포 타깃을 지원하기 시작하면 "로컬 `dev`에서는 되는데 배포 환경에서 깨지는" 문제가 반복됩니다. `withastro/astro`가 Vite Environment API로 4개 실행 환경을 분리하고 가상 모듈의 서버·클라이언트 경계를 강제하는 실제 구현을 분석합니다.

> 본 문서는 2026년 12월 기준 `withastro/astro` 저장소(`astro@7.5.1`, `vite@^8.4.2`)의 실제 소스를 바탕으로 작성했습니다.
{: .prompt-info }

## 1. 기존 client/server 이분법이 무너지는 지점

과거 Vite 기반 메타 프레임워크는 `ssrLoadModule`을 호출해 로컬 Node.js 프로세스 안에서 SSR 코드를 실행했습니다. 이 방식은 Node 서버에만 배포할 때는 무리가 없지만, 배포 타깃이 다양해지면 두 가지 구조적 문제가 생깁니다.

1. **런타임 불일치**: Cloudflare `workerd` 같은 엣지 런타임에 배포할 코드를 로컬에서는 Node.js로 시뮬레이션하다 보니 `Buffer`, `fs`, 바인딩 동작이 프로덕션에서 어긋납니다.
2. **가상 모듈 오염**: 라우트 매니페스트나 서버 설정을 담은 가상 모듈이 클라이언트 번들로 잘못 import되면 서버 전용 코드나 비밀 설정이 브라우저 번들에 섞이거나 빌드가 깨집니다.

Astro 6부터 도입된 **Vite Environment API**와 Astro 7의 **Vite 8(Rolldown) 훅 필터**는 이 두 문제를 코어 설계 단계에서 해결합니다.

## 2. Astro의 4개 Vite 환경: client, ssr, astro, prerender

`packages/astro/src/core/constants.ts`를 열어보면 Astro는 실행 환경을 단순한 2분법이 아니라 **명시적인 4개 환경**으로 정의합니다.

```ts
// withastro/astro: packages/astro/src/core/constants.ts
export const ASTRO_VITE_ENVIRONMENT_NAMES = {
  // 전통적인 서버(SSR) 런타임 환경 (Node, Cloudflare workerd 등)
  ssr: 'ssr',
  // 브라우저 번들용 클라이언트 환경
  client: 'client',
  // ssr 환경이 로컬에서 직접 실행 불가할 때(예: Edge Worker)
  // runner.import 등에 사용하는 dev 전용 runnable 환경
  astro: 'astro',
  // 프로덕션 빌드 시 정적 페이지 프리렌더링 전용 환경
  prerender: 'prerender',
} as const;
```

프레임워크 설계자 입장에서 특히 눈여겨볼 부분은 **`astro`와 `prerender`를 분리한 이유**입니다.

- **`astro` (dev 전용)**: 타깃 `ssr` 환경이 로컬에서 직접 `runner.import`를 실행할 수 없는 비실행(non-runnable) 환경일 때, 개발 서버 코어 내부 작업(예: 설정 로드, 메타데이터 해석)을 안전하게 수행할 fallback 환경입니다.
- **`prerender` (build 전용)**: 하이브리드 앱에서 동적 라우트는 `ssr` 어댑터 타깃으로 빌드하되, 정적 페이지는 빌드 시점에 별도 격리된 환경에서 HTML로 생성합니다.

```mermaid
flowchart TD
    A["Vite Dev / Build 서버"] --> B["client 환경 (브라우저 청크)"]
    A --> C["ssr 환경 (프로덕션 런타임)"]
    A --> D["astro 환경 (dev 전용 runnable fallback)"]
    A --> E["prerender 환경 (build 정적 HTML 생성)"]
```

## 3. configEnvironment 훅으로 의존성 규칙 중앙화하기

환경이 넷으로 나뉘면 각 환경의 `resolve.noExternal`, `external`, `dedupe`, `optimizeDeps`를 일관되게 관리해야 합니다. Astro는 `packages/astro/src/vite-plugin-environment/index.ts`의 `configEnvironment` 훅에서 이 규칙을 한곳에 모읍니다.

```ts
// withastro/astro: packages/astro/src/vite-plugin-environment/index.ts (핵심 발췌)
export function vitePluginEnvironment({
  command,
  settings,
  astroPkgsConfig,
}: Payload): vite.Plugin {
  return {
    name: 'astro:environment',
    configEnvironment(environmentName, _options): EnvironmentOptions {
      const finalEnvironmentOptions: EnvironmentOptions = {
        optimizeDeps: { include: [], exclude: [] },
        resolve: {
          // 서드파티 패키지의 astro import가 루트와 같은 인스턴스를 가리키도록 dedupe
          dedupe: ['astro'],
        },
      };

      if (
        environmentName === ASTRO_VITE_ENVIRONMENT_NAMES.ssr ||
        environmentName === ASTRO_VITE_ENVIRONMENT_NAMES.astro ||
        environmentName === ASTRO_VITE_ENVIRONMENT_NAMES.prerender ||
        environmentName === ASTRO_VITE_ENVIRONMENT_NAMES.client
      ) {
        if (_options.resolve?.noExternal !== true) {
          finalEnvironmentOptions.resolve!.noExternal = [
            ...ALWAYS_NOEXTERNAL,
            ...astroPkgsConfig.ssr.noExternal,
          ];
          finalEnvironmentOptions.resolve!.external = [
            ...(command === 'dev' ? ONLY_DEV_EXTERNAL : []),
            ...astroPkgsConfig.ssr.external,
          ];
        }
      }
      return finalEnvironmentOptions;
    },
  };
}
```

사내 프레임워크에 적용할 때 핵심은 두 가지입니다. 첫째, 사내 코어 패키지 이름(예: `@company/framework`)을 `resolve.dedupe`에 넣어 모노레포나 호이스팅 환경에서 싱글톤 컨텍스트가 두 벌로 쪼개지는 버그를 막습니다. 둘째, CJS 전용 레거시 패키지가 `dev` 트랜스폼에서만 깨질 때는 `ONLY_DEV_EXTERNAL`처럼 개발 환경 전용 external 리스트로 격리해 프로덕션 번들에 영향을 주지 않습니다.

## 4. 가상 모듈의 환경 경계 강제와 Rolldown 훅 필터

[Vite 플러그인 가상 모듈 활용법](/posts/vite-plugin-virtual-modules-in-depth/)에서 다뤘듯, 가상 모듈(`virtual:` 또는 `astro:`)은 파일 시스템의 컨벤션(라우트, 설정, 환경 변수)을 물리 파일 생성 없이 런타임에 공급하는 접착제입니다.

그런데 사내 프레임워크에서는 **"서버 전용 가상 모듈을 클라이언트 컴포넌트가 실수로 import하는 사고"**를 반드시 막아야 합니다. `packages/astro/src/manifest/virtual-module.ts`는 이 경계를 아주 깔끔하게 구현합니다.

```ts
// withastro/astro: packages/astro/src/manifest/virtual-module.ts (핵심 발췌)
const VIRTUAL_SERVER_ID = 'astro:config/server';
const RESOLVED_VIRTUAL_SERVER_ID = '\0' + VIRTUAL_SERVER_ID;
const VIRTUAL_CLIENT_ID = 'astro:config/client';
const RESOLVED_VIRTUAL_CLIENT_ID = '\0' + VIRTUAL_CLIENT_ID;

export default function virtualModulePlugin({ settings }: { settings: AstroSettings }): Plugin {
  return {
    name: 'astro-manifest-plugin',
    resolveId: {
      filter: { id: new RegExp(`^(${VIRTUAL_SERVER_ID}|${VIRTUAL_CLIENT_ID})$`) },
      handler(id) {
        if (id === VIRTUAL_SERVER_ID) return RESOLVED_VIRTUAL_SERVER_ID;
        if (id === VIRTUAL_CLIENT_ID) return RESOLVED_VIRTUAL_CLIENT_ID;
      },
    },
    load: {
      filter: { id: new RegExp(`^(${RESOLVED_VIRTUAL_SERVER_ID}|${RESOLVED_VIRTUAL_CLIENT_ID})$`) },
      handler(id) {
        // 클라이언트 설정은 서버 매니페스트를 import하지 않고 필요한 값만 직접 인라인
        if (id === RESOLVED_VIRTUAL_CLIENT_ID) {
          return { code: clientConfigCode };
        }
        if (id === RESOLVED_VIRTUAL_SERVER_ID) {
          // client 환경에서 서버 전용 모듈 로드 시도 시 즉시 빌드/개발 에러 발생
          if (this.environment.name === ASTRO_VITE_ENVIRONMENT_NAMES.client) {
            throw new AstroError({
              ...AstroErrorData.ServerOnlyModule,
              message: AstroErrorData.ServerOnlyModule.message(VIRTUAL_SERVER_ID),
            });
          }
          return { code: serverConfigCode };
        }
      },
    },
  };
}
```

이 코드에서 배울 설계 디테일이 세 가지 있습니다.

1. **`this.environment.name` 기반 즉시 차단**: `load` 훅에서 현재 환경이 `client`인지 검사해 서버 전용 모듈(`astro:config/server`) 접근을 런타임이 아닌 **모듈 해석 시점에 명시적 에러**로 차단합니다.
2. **클라이언트 모듈의 값 직접 인라인**: `astro:config/client`가 내부적으로 서버 매니페스트(`virtual:astro:manifest`)를 import하면 서버 전용 가상 모듈까지 클라이언트 그래프로 딸려 들어옵니다. Astro는 클라이언트에 필요한 안전한 필드(`base`, `site`, `i18n` 등)만 빌드 설정에서 미리 직렬화해 인라인합니다.
3. **Vite 8 / Rolldown `filter` 객체 활용**: `resolveId`와 `load`에 `filter: { id: RegExp }`를 선언해 두면, Rolldown이 Rust 레이어에서 매칭되지 않는 수천 개의 파일에 대해 JS 훅 호출 자체를 건너뛰어 빌드 성능이 크게 개선됩니다.

여기에 가상 모듈과 짝을 이루는 `.d.ts` 선언 파일(예: `.astro/types.d.ts`)을 프레임워크 CLI가 자동 생성해 주면, 서비스 개발자는 별도 설정 없이도 TypeScript 자동완성과 타입 검사를 그대로 누릴 수 있습니다.

## 5. 환경 분리 설계 체크리스트와 주의사항

| 설계 항목 | 단일 SSR 환경 방식 | 멀티 Environment API 방식 |
| :--- | :--- | :--- |
| **로컬 Edge/Worker 재현** | Node.js 시뮬레이션·폴리필 필요 | 프로덕션과 동일한 런타임 환경 직접 연결 |
| **서버 전용 모듈 보호** | 런타임 오류나 번들 사후 검사에 의존 | `this.environment.name` 기반 즉시 차단 |
| **빌드 시 정적 프리렌더링** | SSR 번들과 뒤섞여 플러그인 분기 복잡 | `prerender` 환경으로 격리 실행 |

> 주의: Vite Environment API에서 커스텀 서버 러너를 운영할 때 파일이 수정되면, 표준 Vite `moduleGraph`뿐 아니라 각 환경 러너의 평가 캐시(`evaluatedModules`)도 함께 무효화해야 합니다. 이를 놓치면 로컬 개발 중 라우트나 설정이 이전 버전으로 고정되는 유령 캐시 버그가 발생합니다.
{: .prompt-warning }

사내 프레임워크에 멀티 환경과 가상 모듈을 도입하기 전 아래 항목을 점검해 보시기 바랍니다.

- [ ] 배포 타깃(Node, Static, Edge)과 `dev` fallback을 명확한 환경 이름으로 분리했는가?
- [ ] `configEnvironment`에서 프레임워크 코어 패키지의 `resolve.dedupe`를 지정했는가?
- [ ] 클라이언트용 가상 모듈과 서버 전용 가상 모듈을 분리하고, `this.environment.name === 'client'` 접근을 즉시 차단하는가?
- [ ] 가상 모듈을 추가할 때 대응하는 `.d.ts` 타입 선언 자동 생성 경로를 함께 설계했는가?

### 참고 자료

{% linkpreview "https://github.com/withastro/astro/blob/main/packages/astro/src/vite-plugin-environment/index.ts" %}

{% linkpreview "https://github.com/withastro/astro/blob/main/packages/astro/src/manifest/virtual-module.ts" %}

{% linkpreview "https://vite.dev/guide/api-environment.html" %}
