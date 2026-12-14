---
title: "Astro @astrojs/react 소스로 보는 UI 비종속 렌더러 아키텍처"
description: "withastro/astro의 @astrojs/react 소스를 분석해 컴파일러와 렌더러 분리, reexportRenderer, before-hydration 슬롯, 복수 JSX 경고와 ESM 래퍼 패턴을 정리합니다."
date: 2026-12-12 12:00:00 +0900
tags: [vite, vite-plugin, ssr, architecture, frontend]
alt_url: /en/posts/astro-react-integration-ui-agnostic-renderer/
mermaid: true
---

> 사내 웹 프레임워크 코어가 `react-dom/server`를 직접 import하면, React 메이저 업그레이드나 레거시 UI 통합마다 조직 전체가 멈춥니다. `withastro/astro`의 `@astrojs/react` 소스를 통해 코어에서 UI 라이브러리를 분리하는 렌더러 계약과 패키지 경계를 정리합니다.

> 본 문서는 2026년 12월 기준 `withastro/astro` 저장소(`astro@7.5.1`, `@astrojs/react@7.1.10`)의 실제 소스를 바탕으로 작성했습니다.
{: .prompt-info }

## 1. 프레임워크 코어에 UI 라이브러리를 직접 묶을 때 생기는 병목

사내 웹 프레임워크를 처음 구축할 때는 "우리 조직은 React만 쓰니까 코어에 `react`와 `react-dom/server`를 바로 넣자"는 결정을 내리기 쉽습니다. 초기 몇 달은 설정과 타입이 단순해져 속도가 빠릅니다. 하지만 서비스가 늘어나고 첫 메이저 업그레이드 주기를 맞는 순간 이 결합이 조직 전체의 병목으로 바뀝니다.

첫째, **버전 동기화가 강제됩니다.** React 18에서 19로 올릴 때 모든 프로덕트 팀이 같은 시점에 전환할 수는 없습니다. 결제·정산 같은 레거시 서비스는 구버전에 머물러야 하고, 신규 서비스는 React Compiler를 바로 도입하려 합니다. 코어가 특정 React 버전에 직접 의존하면 플랫폼 팀은 코어 안에 버전 분기를 덕지덕지 붙이거나 프레임워크 메이저 버전을 포크해 이중 유지보수해야 합니다.

둘째, **이기종 UI 공존이 막힙니다.** 인수합병으로 Vue 어드민이 편입되거나, 마케팅 페이지에서 번들 크기를 줄이려 Preact·Svelte·Solid를 시험할 때 코어가 React 컴포넌트 시그니처와 `renderToReadableStream`에 묶여 있으면 라우팅·스트리밍·하이드레이션 로더 전체를 뜯어고쳐야 합니다.

셋째, **빌드 타임 변환과 런타임 렌더링이 뒤엉킵니다.** JSX 변환과 개발 모드 Fast Refresh는 번들러(Vite)의 컴파일 책임이고, 서버 HTML 렌더링과 브라우저 하이드레이션은 런타임 렌더러의 책임입니다. 둘이 한 모듈에 섞이면 Babel에서 OXC·Rolldown으로 컴파일러를 교체하는 작업이 SSR 런타임 전체를 흔듭니다.

Astro는 코어(`astro`)가 React, Vue, Svelte 중 어느 것도 알지 못하게 설계했습니다. 코어는 표준 계약(`AstroRenderer`)만 정의하고, React 지원 전체를 외부 통합 패키지 **`@astrojs/react`**와 순수 렌더러 패키지 **`@astrojs/react-renderer`**로 분리합니다.

## 2. 컴파일러와 렌더러를 분리하는 @astrojs/react 어댑터 구조

`packages/integrations/react/src/index.ts`를 보면 `@astrojs/react`는 두 가지 독립된 책임을 Astro 생명주기 훅에 연결하는 얇은 어댑터입니다.

```ts
// withastro/astro: packages/integrations/react/src/index.ts (핵심 발췌)
import { reexportRenderer } from '@astrojs/internal-helpers/renderer';
import viteReact, { type Options as ViteReactPluginOptions } from '@vitejs/plugin-react';
import type { AstroIntegration, AstroRenderer } from 'astro';
import react, { getReactMajorVersion } from '@astrojs/react-renderer';

const fromRendererPackage = (renderer: AstroRenderer) =>
  reexportRenderer(renderer, '@astrojs/react-renderer', '@astrojs/react');

export default function (options: ReactIntegrationOptions = {}): AstroIntegration {
  if ('babel' in options) {
    throw new Error(
      'The @astrojs/react babel option has been removed. Configure @rolldown/plugin-babel in vite.plugins for custom Babel transforms.',
    );
  }
  const { include, exclude, compiler, experimentalReactChildren, experimentalDisableStreaming } =
    options;
  const reactRenderer = fromRendererPackage(
    react({ include, exclude, experimentalReactChildren, experimentalDisableStreaming }),
  );

  return {
    name: '@astrojs/react',
    hooks: {
      'astro:config:setup': ({ command, addRenderer, updateConfig, injectScript }) => {
        // 1. SSR 및 브라우저 하이드레이션 런타임 계약 등록
        addRenderer(reactRenderer);
        // 2. JSX 컴파일과 Fast Refresh 변환은 @vitejs/plugin-react에 위임
        updateConfig({
          vite: {
            plugins: [
              viteReact({
                include,
                exclude: withDefaultExclude(exclude),
                compiler: compiler && {
                  target: `${getReactMajorVersion()}` as '17' | '18' | '19',
                  ...(typeof compiler === 'object' ? compiler : {}),
                },
              }),
            ],
          },
        });
        // 3. dev 모드 Fast Refresh 프리앰블을 하이드레이션 직전 슬롯에 주입
        if (command === 'dev') {
          injectScript('before-hydration', viteReact.preambleCode.replace(`__BASE__`, '/'));
        }
      },
    },
  };
}
```

`astro:config:setup` 훅은 정확히 세 가지만 수행합니다. `addRenderer(reactRenderer)`로 서버·클라이언트 런타임 계약을 등록하고, `updateConfig({ vite: { plugins: [...] } })`로 JSX 변환과 HMR을 공식 `@vitejs/plugin-react`에 위임하며, 개발 모드(`command === 'dev'`)에서만 `before-hydration` 슬롯에 Fast Refresh 프리앰블을 주입합니다.

```mermaid
flowchart TD
    A["@astrojs/react (통합 어댑터)"] --> B["addRenderer() (@astrojs/react-renderer 계약)"]
    A --> C["updateConfig() (@vitejs/plugin-react 위임)"]
    A --> D["injectScript('before-hydration') (Dev 프리앰블)"]
    B --> E["Astro 코어 런타임 (UI 라이브러리 비종속)"]
    C --> E
    D --> E
```

컴파일과 렌더링은 변경 주기가 다릅니다. Vite가 JSX 변환을 OXC/Rolldown으로 옮겨도 `@astrojs/react-renderer`의 SSR 코드는 거의 바뀌지 않고, 반대로 `experimentalDisableStreaming`이나 `experimentalReactChildren` 같은 렌더링 옵션을 확장할 때도 Vite 컴파일 플러그인을 건드리지 않습니다. 사내 프레임워크에서도 공식 Vite UI 플러그인을 합성하는 얇은 어댑터와 순수 런타임 렌더러를 분리해 두면 업스트림 대응 비용이 크게 줄어듭니다.

## 3. reexportRenderer와 패키지 경계: pnpm과 Container API 대응

`@astrojs/react`는 서버·클라이언트 렌더러를 직접 구현하지 않고 `@astrojs/react-renderer`에서 가져옵니다. `packages/integrations/react/src/server.ts`와 `client.ts`는 각각 한 줄짜리 재노출(re-export) 파일입니다.

```ts
// withastro/astro: packages/integrations/react/src/server.ts
export { default } from '@astrojs/react-renderer/server.js';

// withastro/astro: packages/integrations/react/src/client.ts
export { default } from '@astrojs/react-renderer/client.js';
```

이 간접 계층에는 두 가지 이유가 있습니다. 첫째, `packages/renderers/react/src/index.ts`의 `react()` 함수는 통합 훅에 묶이지 않은 순수 데이터 객체(`AstroRenderer`)를 반환합니다. 여기에는 버전별 진입점, 클라이언트·서버 `optimizeDeps`, `dedupe: ['react', 'react-dom']`, 그리고 MUI·`@babel/runtime`을 SSR 번들에 묶는 `noExternal` 목록이 선언적으로 담깁니다. 덕분에 `@astrojs/vite-plugin-astro`나 Container API에서도 통합 훅 없이 렌더러만 재사용할 수 있습니다.

둘째, **pnpm의 비호이스팅(non-hoisting) 격리** 때문입니다. 사용자 앱의 `package.json`에는 `@astrojs/react`만 선언되어 있고 전이 의존성인 `@astrojs/react-renderer`는 없습니다. `serverEntrypoint`가 `@astrojs/react-renderer/server.js`를 그대로 가리키면 pnpm 환경에서 프로젝트 루트 기준 모듈 해석이 실패합니다.

`@astrojs/internal-helpers/renderer`의 `reexportRenderer`가 이 경계를 메웁니다.

```ts
// withastro/astro: packages/internal-helpers/src/renderer.ts (핵심 발췌)
export function reexportRenderer<T extends RendererModuleIds>(
  renderer: T,
  rendererPackage: string,
  integrationPackage: string,
): T {
  const toIntegration = (id: string) => {
    if (id.startsWith(`${rendererPackage}/`))
      return integrationPackage + id.slice(rendererPackage.length);
    // optimizeDeps의 중첩 의존성 구문('pkg > dep') 보존
    if (id.startsWith(`${rendererPackage} > `)) return `${integrationPackage} > ${id}`;
    return id;
  };
  // clientEntrypoint, serverEntrypoint, optimizeDeps, noExternal 일괄 재매핑
  // ...
}
```

이 함수는 진입점 경로뿐 아니라 `optimizeDeps.include`의 중첩 구문(`@astrojs/react > @astrojs/react-renderer > ...`), 양쪽 이름을 모두 넣는 `optimizeDeps.exclude`, 그리고 `noExternal`까지 함께 치환합니다. [pnpm 워크스페이스 모노레포](/posts/vite-pnpm-workspaces-monorepo-setup/)에서 사내 통합 패키지가 내부 렌더러 패키지를 감쌀 때 반드시 챙겨야 할 처리입니다.

같은 원칙으로 `packages/integrations/react/src/container-renderer.ts`도 `./container-renderer` 서브패스로 분리되어 있습니다.

```ts
// withastro/astro: packages/integrations/react/src/container-renderer.ts
import { reexportRenderer } from '@astrojs/internal-helpers/renderer';
import type { AstroRenderer } from 'astro';
import {
  getContainerRenderer as getRendererPackageContainerRenderer,
  getRenderer as getRendererPackageRenderer,
} from '@astrojs/react-renderer/container-renderer';

const fromRendererPackage = (renderer: AstroRenderer) =>
  reexportRenderer(renderer, '@astrojs/react-renderer', '@astrojs/react');

export function getRenderer(...args: Parameters<typeof getRendererPackageRenderer>): AstroRenderer {
  return fromRendererPackage(getRendererPackageRenderer(...args));
}

export function getContainerRenderer(): AstroRenderer {
  return fromRendererPackage(getRendererPackageContainerRenderer());
}
```

루트 `@astrojs/react`에서 `getContainerRenderer`를 import하면 `@deprecated` 경고가 출력됩니다. 단위 테스트나 외부 서버에서 Container API로 렌더링할 때 메인 진입점을 불러오면 `@vitejs/plugin-react` 같은 빌드 타임 의존성까지 끌려오기 때문에 런타임 전용 서브패스를 `exports`로 분리한 것입니다.

## 4. React 17·18·19 버전 타깃팅, babel 옵션 제거, Vite 8 OXC 방어

UI 라이브러리를 코어에서 떼어내면 생태계 변화는 어댑터 계층이 흡수합니다. `index.ts`에는 현실적인 세 가지 방어 코드가 들어 있습니다.

첫째, **React 메이저 버전 자동 감지**입니다. `@astrojs/react`는 `peerDependencies`로 React `17 | 18 | 19`를 모두 지원하며 React 17용 `server-v17.js`·`client-v17.js` 경로도 따로 둡니다. React Compiler 역시 대상 메이저 버전에 따라 생성 코드가 달라지므로 `getReactMajorVersion()`으로 현재 설치된 버전을 읽어 `compiler.target`에 `'17' | '18' | '19'`를 자동 주입합니다. 사용자가 `compiler` 객체를 넘기면 기본값을 덮어쓸 수도 있습니다.

둘째, **제거된 `babel` 옵션의 Fail-Fast 가드**입니다. Vite 8과 `@vitejs/plugin-react` v6에서 기본 변환이 OXC로 넘어가면서 `react({ babel: ... })` 옵션이 제거되었습니다. `@astrojs/react`는 알 수 없는 키를 조용히 무시하지 않고 `if ('babel' in options)` 검사로 즉시 예외를 던지며, `vite.plugins`에 `@rolldown/plugin-babel`을 직접 설정하라는 대안을 메시지에 명시합니다.

셋째, **Vite 8 OXC JSX Refresh 필터로부터 `.astro` 가상 모듈을 보호하는 `withDefaultExclude`**입니다.

```ts
// withastro/astro: packages/integrations/react/src/index.ts (하단 발췌)
/**
 * Vite 8에서 @vitejs/plugin-react는 vite:oxc의 JSX refresh 필터를 설정합니다.
 * .astro를 제외하지 않으면 Foo.astro?astro&type=script&index=0&lang.ts 같은
 * 가상 모듈 스크립트가 필터에 걸려 lang이 'js'로 강제되고,
 * OXC가 `import type` 같은 TypeScript 구문 파싱에 실패합니다.
 */
function withDefaultExclude(
  exclude: ViteReactPluginOptions['exclude'],
): ViteReactPluginOptions['exclude'] {
  const defaultExclude = [/\.astro$/, /\/node_modules\//];
  if (!exclude) return defaultExclude;
  return Array.isArray(exclude) ? [...exclude, ...defaultExclude] : [exclude, ...defaultExclude];
}
```

메타 프레임워크가 자체 파일 포맷을 가상 모듈 쿼리로 쪼개 Vite에 넘길 때, 써드파티 UI 플러그인의 기본 필터가 이를 가로채 파싱 오류를 낼 수 있습니다. 사용자가 커스텀 `exclude`를 넘겨도 프레임워크 기본 제외 패턴을 항상 뒤에 병합하는 습관이 안전합니다.

## 5. 개발 모드 Fast Refresh와 before-hydration 스크립트 슬롯

일반 SPA에서는 `index.html` 하나에 `@vitejs/plugin-react`의 `transformIndexHtml`이 Fast Refresh 프리앰블을 자동으로 꽂아 줍니다. 반면 Astro처럼 서버가 요청마다 HTML을 생성하고 페이지 곳곳의 아일랜드(`client:load`, `client:visible`, `client:idle`)가 독립적으로 하이드레이션되는 구조([아일랜드 아키텍처와 선택적 하이드레이션](/posts/astro-islands-and-server-islands-opt-in-rendering/))에서는 다릅니다. 어떤 React 아일랜드라도 `window.$RefreshReg$`가 등록되기 전에 평가되면 `"@vitejs/plugin-react can't detect preamble"` 에러로 마운트가 깨집니다.

코어 HTML 렌더러에 React 전용 분기를 넣는 대신, Astro는 실행 순서가 보장된 범용 스크립트 슬롯을 열었습니다.

```ts
// withastro/astro: packages/integrations/react/src/index.ts (dev 훅 발췌)
if (command === 'dev') {
  injectScript('before-hydration', viteReact.preambleCode.replace(`__BASE__`, '/'));
}
```

`injectScript`는 `head-inline`, `before-hydration`, `page`, `page-ssr` 네 단계를 제공합니다. `before-hydration`은 페이지에 하이드레이션 대상 아일랜드가 있을 때 어떤 아일랜드 모듈보다 먼저 실행되도록 코어가 순서를 보장하는 지점입니다. `command === 'dev'` 조건 덕분에 프로덕션 빌드에는 단 1바이트도 섞이지 않으며, `viteReact.preambleCode`를 직접 재사용하므로 업스트림 런타임 심볼이 바뀌어도 코드를 복제해 관리할 필요가 없습니다.

## 6. 복수 JSX 렌더러 충돌 경고와 Node ESM jsx-runtime 래퍼

`@astrojs/react`에는 마이그레이션과 Node 런타임 호환성을 지키는 두 가지 작은 가드가 더 있습니다.

첫째는 `astro:config:done` 훅의 **복수 JSX 렌더러 충돌 경고**입니다.

```ts
// withastro/astro: packages/integrations/react/src/index.ts (하단 발췌)
'astro:config:done': ({ logger, config }) => {
  const knownJsxRenderers = ['@astrojs/react', '@astrojs/preact', '@astrojs/solid-js'];
  const enabledKnownJsxRenderers = config.integrations.filter((renderer) =>
    knownJsxRenderers.includes(renderer.name),
  );

  if (enabledKnownJsxRenderers.length > 1 && !include && !exclude) {
    logger.warn(
      'More than one JSX renderer is enabled. This will lead to unexpected behavior unless you set the `include` or `exclude` option. See https://docs.astro.build/en/guides/integrations-guide/react/#combining-multiple-jsx-frameworks for more information.',
    );
  }
},
```

`.vue`나 `.svelte`와 달리 React, Preact, SolidJS는 모두 `.jsx`·`.tsx` 확장자를 공유합니다. 마이그레이션 중 두 JSX 통합을 함께 켜고 `include`/`exclude`를 빠뜨리면 플러그인 충돌이나 엉뚱한 `jsx-runtime` 주입으로 이어집니다. 모든 통합이 병합된 직후(`astro:config:done`) 교차 검증으로 해결책과 문서 링크를 경고하는 방식([Astro Integrations 확장 경계 설계](/posts/astro-integrations-and-adapter-api-extension-seams/))은 디버깅 시간을 크게 줄여 줍니다.

둘째는 `packages/integrations/react/src/jsx-runtime.ts`의 **Node ESM 래퍼**입니다.

```ts
// withastro/astro: packages/integrations/react/src/jsx-runtime.ts
import jsxr from 'react/jsx-runtime';

const { jsx, jsxs, Fragment } = jsxr;

export { jsx, jsxs, Fragment };
```

자동 JSX 변환은 `react/jsx-runtime`처럼 확장자 없는 하위 경로 import를 생성합니다. 구형 React처럼 `exports` 맵에 `./jsx-runtime`이 명시되지 않은 환경에서는 Node의 엄격한 ESM 해석이나 CJS named export 추출이 실패할 수 있습니다. `@astrojs/react`는 자체 `exports`에 `"./jsx-runtime": "./dist/jsx-runtime.js"`를 선언하고 default import 후 구조 분해로 재노출해 앱 코드를 패키징 차이로부터 격리합니다.

## 7. 사내 멀티 UI 환경의 계약 설계 기준과 번들 함정

UI 비종속 렌더러 계약을 사내에 도입하기 전에 상황별 선택 기준부터 정리해야 합니다.

| 비교 항목 | 코어에 단일 UI 고정 | UI 비종속 Renderer 계약 (Astro 패턴) |
| :--- | :--- | :--- |
| **UI 메이저 업그레이드** | 코어와 전 서비스가 동시 이동 | 서비스별 렌더러 버전만 점진 업그레이드 |
| **이기종 UI 마이그레이션** | 별도 앱 분리 또는 iframe 우회 | 한 저장소에서 `include`/`exclude`로 점진 전환 |
| **컴파일러 교체 비용** | 코어 변환 코드까지 동반 수정 | 공식 Vite 플러그인과 어댑터 옵션으로 격리 |
| **초기 아키텍처 복잡도** | 낮음 (단일 렌더 경로) | 중간 (`AstroRenderer`, `reexportRenderer`, 충돌 가드) |
| **클라이언트 번들 리스크** | 단일 런타임만 전송 | 한 라우트에 복수 프레임워크 하이드레이션 시 중복 다운로드 |

**언제 쓰지 말아야 하는가**도 명확합니다. 소규모 팀이 단일 프로덕트만 운영하고 앞으로 1~2년 안에 React 외 UI 라이브러리나 복수 React 메이저 버전을 동시 지원할 계획이 없다면, 추상 렌더러 계약과 `reexportRenderer` 계층을 직접 만드는 것은 과설계입니다. 이 경우에는 Next.js나 단일 Vite+React SSR 스택이 디버깅 경로도 짧고 생산성도 높습니다.

멀티 UI 계약을 채택하더라도 **혼합 런타임 번들 함정**과 **컨텍스트 단절**을 반드시 관리해야 합니다.

> 주의: 한 페이지 안에서 Vue 헤더 아일랜드와 React 필터 아일랜드를 동시에 하이드레이션하면 브라우저가 두 프레임워크 런타임을 모두 내려받아 파싱합니다. 부분 하이드레이션으로 줄인 번들 이점이 사라지므로 사내 가이드라인에서는 **"라우트당 단일 UI 프레임워크 하이드레이션"**을 기본 원칙으로 두고, 혼합 라우트는 마이그레이션 과도기에만 허용해야 합니다.
{: .prompt-warning }

또한 같은 페이지의 React 아일랜드끼리도 각자 독립된 `createRoot`로 마운트되므로 React Context가 공유되지 않습니다. 아일랜드 간 상태 공유는 `CustomEvent`, URL 쿼리 파라미터, 혹은 Nano Stores 같은 프레임워크 비종속 스토어로 표준화해야 합니다.

사내 렌더러 계약을 설계할 때 아래 다섯 가지를 점검해 보시기 바랍니다.

- [ ] 코어 `dependencies`에서 `react`·`vue`를 제거하고 `addRenderer({ name, serverEntrypoint, clientEntrypoint })` 계약으로만 통신하는가?
- [ ] JSX·SFC 변환은 공식 Vite 플러그인에 위임하고, 렌더러 패키지는 SSR과 하이드레이션 어댑터 역할에 집중하는가?
- [ ] pnpm 비호이스팅 환경과 Container API를 위해 `reexportRenderer` 수준의 모듈 ID 재매핑과 서브패스 `exports`를 제공하는가?
- [ ] `before-hydration` 같은 개발용 스크립트 슬롯과 자체 가상 모듈 보호용 기본 `exclude` 병합 로직이 준비되어 있는가?
- [ ] 복수 JSX 렌더러의 `include`/`exclude` 누락을 `astro:config:done`에서 경고하고, 라우트당 단일 UI 하이드레이션 원칙을 CI 번들 점검으로 확인하는가?

### 참고 자료

{% linkpreview "https://github.com/withastro/astro/blob/main/packages/integrations/react/src/index.ts" %}

{% linkpreview "https://github.com/withastro/astro/blob/main/packages/integrations/react/src/container-renderer.ts" %}

{% linkpreview "https://github.com/withastro/astro/blob/main/packages/integrations/react/src/jsx-runtime.ts" %}

{% linkpreview "https://docs.astro.build/en/guides/integrations-guide/react/" %}
