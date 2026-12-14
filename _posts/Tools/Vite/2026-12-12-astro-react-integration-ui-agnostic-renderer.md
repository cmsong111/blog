---
title: "Astro @astrojs/react 소스로 보는 UI 비종속 렌더러 아키텍처"
description: "withastro/astro의 packages/integrations/react 소스를 분석해 컴파일러와 렌더러 분리, before-hydration 슬롯, 복수 JSX 충돌 경고, ESM jsx-runtime 래핑 패턴을 정리합니다."
date: 2026-12-12 12:00:00 +0900
tags: [vite, vite-plugin, ssr, architecture, frontend]
alt_url: /en/posts/astro-react-integration-ui-agnostic-renderer/
mermaid: true
---

> 사내에 React 18·19 서비스와 Vue·레거시 UI가 공존할 때, 웹 프레임워크 코어가 특정 UI 라이브러리를 직접 import하기 시작하면 메이저 업그레이드마다 전체 조직이 멈춥니다. `withastro/astro`의 `@astrojs/react` 소스를 통해 코어에서 UI 프레임워크를 완전히 떼어내는 렌더러 계약 설계를 분석합니다.

> 본 문서는 2026년 12월 기준 `withastro/astro` 저장소(`astro@7.5.1`, `@astrojs/react@7.1.10`)의 실제 소스를 바탕으로 작성했습니다.
{: .prompt-info }

## 1. 프레임워크 코어에 UI 라이브러리를 묶으면 생기는 일

사내 웹 프레임워크를 처음 만들 때는 대개 "우리 회사는 React만 쓰니까 코어에 `react-dom/server`를 바로 넣자"는 결정을 내리기 쉽습니다. 하지만 1~2년만 지나도 문제가 드러납니다.

- React 18에서 19로 올릴 때 서비스마다 업그레이드 시점이 달라 코어가 두 버전을 동시에 감당해야 합니다.
- 특정 팀이 경량 위젯을 위해 Preact·Solid·Svelte를 도입하거나, 인수합병·레거시 통합으로 Vue 화면을 품어야 할 때 코어 전체를 뜯어고쳐야 합니다.
- JSX 트랜스폼(Vite 플러그인)과 SSR 렌더링 로직이 한곳에 얽혀 단위 테스트와 디버깅이 어려워집니다.

Astro는 코어(`astro`)가 React를 전혀 알지 못하도록 설계하고, React 지원 전체를 외부 통합 패키지인 **`@astrojs/react`**로 밀어냈습니다.

## 2. 컴파일(Vite 플러그인)과 렌더링(Renderer)의 분리

`packages/integrations/react/src/index.ts`를 열어보면 `@astrojs/react`는 사실 두 개의 역할을 깔끔하게 조합하는 얇은 어댑터에 불과합니다.

```ts
// withastro/astro: packages/integrations/react/src/index.ts (핵심 발췌)
export default function (options: ReactIntegrationOptions = {}): AstroIntegration {
  const { include, exclude, compiler, experimentalReactChildren, experimentalDisableStreaming } =
    options;
  const reactRenderer = fromRendererPackage(
    react({ include, exclude, experimentalReactChildren, experimentalDisableStreaming }),
  );

  return {
    name: '@astrojs/react',
    hooks: {
      'astro:config:setup': ({ command, addRenderer, updateConfig, injectScript }) => {
        // 1. 서버 렌더링 및 브라우저 하이드레이션 계약 등록
        addRenderer(reactRenderer);
        // 2. JSX 변환은 기존 생태계의 @vitejs/plugin-react에 위임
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

이 구조에서 사내 프레임워크가 차용할 핵심 패턴은 세 가지입니다.

1. **JSX 변환은 기존 Vite 플러그인 재사용**: `@vitejs/plugin-react`를 직접 감싸 `updateConfig({ vite: { plugins: [...] } })`로 등록합니다. 트랜스폼 로직을 직접 구현하지 않고, 설치된 React 메이저 버전(`getReactMajorVersion()`)을 감지해 React Compiler 타깃(`'17' | '18' | '19'`)만 안전하게 맞춰 줍니다.
2. **렌더러 패키지의 독립화**: SSR(`server.ts`)과 브라우저 하이드레이션(`client.ts`)은 `@astrojs/react-renderer` 패키지로 분리하고, `reexportRenderer()`로 진입점을 재노출합니다.
3. **하이드레이션 전 스크립트 주입 슬롯**: 개발 모드의 React Fast Refresh 프리앰블처럼 하이드레이션 코드보다 반드시 먼저 실행되어야 하는 스크립트를 위해 코어가 `injectScript('before-hydration', ...)` 슬롯을 열어 줍니다.

```mermaid
flowchart TD
    A["@astrojs/react Integration"] --> B["addRenderer() (SSR · Client 하이드레이션 계약)"]
    A --> C["updateConfig() (@vitejs/plugin-react 등록)"]
    A --> D["injectScript('before-hydration') (Dev Fast Refresh)"]
    B --> E["Astro 코어 런타임 (UI 라이브러리 비종속)"]
    C --> E
```

## 3. 복수 JSX 렌더러 충돌 감지와 Node ESM 호환성 래퍼

실제 소스를 조금 더 내려다보면 프로덕션에서 자주 터지는 두 가지 엣지 케이스를 어떻게 방어하는지 확인할 수 있습니다.

첫째, `astro:config:done` 훅에서 **복수 JSX 렌더러 충돌을 조기 경고**합니다.

```ts
// withastro/astro: packages/integrations/react/src/index.ts (하단 발췌)
'astro:config:done': ({ logger, config }) => {
  const knownJsxRenderers = ['@astrojs/react', '@astrojs/preact', '@astrojs/solid-js'];
  const enabledKnownJsxRenderers = config.integrations.filter((renderer) =>
    knownJsxRenderers.includes(renderer.name),
  );

  if (enabledKnownJsxRenderers.length > 1 && !include && !exclude) {
    logger.warn(
      'More than one JSX renderer is enabled. This will lead to unexpected behavior unless you set the `include` or `exclude` option.',
    );
  }
},
```

사내에서 React와 Preact, 혹은 구버전과 신버전 JSX 렌더러를 한 저장소에서 동시에 켤 때 `include`/`exclude` 필터가 없으면 어느 렌더러가 어떤 `.tsx` 파일을 처리할지 모호해집니다. 런타임 에러로 터지기 전에 설정 완료 훅(`astro:config:done`)에서 명확한 해결 방법(`include`/`exclude`)과 함께 경고를 띄우는 패턴은 DX를 크게 끌어올립니다.

둘째, `packages/integrations/react/src/jsx-runtime.ts`의 **Node ESM 래퍼**입니다.

```ts
// withastro/astro: packages/integrations/react/src/jsx-runtime.ts
import jsxr from 'react/jsx-runtime';

const { jsx, jsxs, Fragment } = jsxr;

export { jsx, jsxs, Fragment };
```

Node의 엄격한 ESM 해석 규칙에서는 `react/jsx-runtime`처럼 확장자 없는 하위 경로가 환경에 따라 해석에 실패할 수 있습니다. `@astrojs/react`는 5줄짜리 래퍼 모듈을 내부에 두어 자동 JSX 변환이 Node ESM에서도 깨지지 않도록 흡수합니다.

## 4. 사내 멀티 UI 환경에서의 적용 기준과 트레이드오프

UI 비종속 렌더러 계약을 도입한다고 해서 한 페이지 안에 여러 프레임워크를 마구 섞어 써도 괜찮다는 뜻은 아닙니다.

| 항목 | 단일 UI 프레임워크 고정 | UI 비종속 Renderer 계약 (Astro 패턴) |
| :--- | :--- | :--- |
| **코어 업그레이드 유연성** | UI 메이저 업그레이드 시 코어와 전 서비스가 강결합 | 렌더러 패키지 버전만 서비스별로 점진 업그레이드 가능 |
| **멀티 프레임워크 마이그레이션** | 레거시 → 신규 프레임워크 전환 시 별도 앱 분리 필요 | 한 프로젝트 안에서 `include`/`exclude`로 점진 전환 가능 |
| **번들 크기 주의점** | 단일 런타임만 로드 | 한 페이지에 React + Vue 섬을 동시에 하이드레이션하면 두 런타임이 모두 다운로드됨 |

> 주의: 멀티 UI 렌더러를 지원하더라도 사내 가이드라인에서는 **"한 페이지(라우트) 안에서는 가급적 단일 UI 프레임워크만 하이드레이션한다"**는 원칙을 함께 세워야 합니다. React와 Vue/Svelte를 같은 페이지에서 동시에 하이드레이션하면 아일랜드 아키텍처로 줄인 번들 이점이 순식간에 상쇄됩니다.
{: .prompt-warning }

사내 프레임워크에 UI 렌더러 계약을 설계할 때 아래 4가지를 확인해 보시기 바랍니다.

- [ ] 코어 패키지가 `react`나 `vue`를 직접 `dependencies`에 두지 않고 `addRenderer({ name, serverEntrypoint, clientEntrypoint })` 계약으로만 통신하는가?
- [ ] JSX·SFC 컴파일은 기존 `@vitejs/plugin-react` 같은 생태계 플러그인에 위임하고, 렌더러는 SSR/하이드레이션 어댑터 역할만 맡는가?
- [ ] 개발 모드 Fast Refresh 프리앰블을 주입할 명시적 훅(`before-hydration` 등)이 준비되어 있는가?
- [ ] 복수 JSX 렌더러가 `include`/`exclude` 없이 등록될 때 설정 완료 단계에서 조기 경고를 출력하는가?

### 참고 자료

{% linkpreview "https://github.com/withastro/astro/blob/main/packages/integrations/react/src/index.ts" %}

{% linkpreview "https://github.com/withastro/astro/blob/main/packages/integrations/react/src/jsx-runtime.ts" %}

{% linkpreview "https://docs.astro.build/en/guides/integrations-guide/react/" %}
