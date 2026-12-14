---
title: "Astro 아일랜드 아키텍처와 Server Islands의 Opt-in 렌더링 경계"
description: "withastro/astro의 아일랜드 하이드레이션, server-islands/endpoint.ts 암호화 엔드포인트, ClientRouter 구조를 분석하고 사내 프레임워크의 MPA·SPA 선택 기준을 정리합니다."
date: 2026-12-11 12:00:00 +0900
tags: [vite, ssr, architecture, performance, frontend]
alt_url: /en/posts/astro-islands-and-server-islands-opt-in-rendering/
mermaid: true
---

> 사내 웹 프레임워크를 설계할 때 가장 먼저 결정해야 할 기본값은 "모든 페이지를 무거운 SPA 런타임으로 감쌀 것인가, 아니면 정적 HTML을 기본으로 두고 필요한 기능만 Opt-in으로 열 것인가"입니다. Astro의 `<astro-island>` 부분 하이드레이션과 `server-islands/endpoint.ts` 내부 구조를 통해 Opt-in 렌더링 경계 설계를 살펴봅니다.

> 본 문서는 2026년 12월 기준 `withastro/astro` 저장소(`astro@7.5.1`)의 실제 소스와 공식 문서를 바탕으로 작성했습니다.
{: .prompt-info }

## 1. 기본값을 Zero JS MPA로 고정하는 설계 철학

전통적인 SPA 프레임워크는 화면 대부분이 정적 텍스트와 이미지뿐인 페이지에도 전체 프레임워크 런타임, 라우터, 상태 스토어를 브라우저로 내려보냅니다. 사내 서비스 팀이 늘어나면 성능 최적화는 각 팀의 역량에 맡겨지고, 초기 로딩 속도(LCP·TTI)는 시간이 갈수록 나빠집니다.

Astro는 이 방향을 뒤집습니다. **아무 지시어도 붙이지 않은 컴포넌트는 서버에서 순수 HTML·CSS로 렌더링하고 클라이언트 JS를 0바이트만 전송**합니다. 그 위에 세 가지 기능을 명시적 Opt-in 계층으로 얹습니다.

- **클라이언트 상호작용**: `client:*` 지시어(Client Islands)
- **캐시된 정적 페이지 내부의 동적·개인화 조각**: `server:defer` 지시어(Server Islands)
- **부드러운 페이지 전환 UX**: `<ClientRouter />` (View Transitions API)

프레임워크가 "잘 짜야 빠른 구조"가 아니라 "명시적으로 요청할 때만 비용을 지불하는 구조"를 기본값으로 강제한다는 점이 핵심입니다.

## 2. `<astro-island>` 커스텀 엘리먼트와 부분 하이드레이션

`<Counter client:visible />`처럼 클라이언트 지시어가 붙은 컴포넌트는 서버에서 초기 HTML 스냅샷으로 먼저 렌더링된 뒤, 브라우저 네이티브 커스텀 엘리먼트인 `<astro-island>` 태그로 감싸집니다.

```html
<!-- Astro가 서버에서 생성하는 <astro-island> 래퍼 구조 예시 -->
<astro-island
  uid="Z1b2C3d"
  component-url="/_astro/Counter.hash.js"
  component-export="default"
  renderer-url="/_astro/client.hash.js"
  props='{"initialCount":[0,5]}'
  opts='{"name":"Counter","client":"visible"}'
>
  <div><button>-</button><span>5</span><button>+</button></div>
</astro-island>
```

네이티브 웹 컴포넌트를 하이드레이션 경계로 삼으면 사내 프레임워크 관점에서 두 가지 큰 이점이 생깁니다.

1. **브라우저 표준 생명주기 활용**: DOM에 `<astro-island>`가 삽입되면 브라우저가 자동으로 `connectedCallback()`을 호출합니다. 거대한 전역 부트스트랩 런타임 없이 각 섬이 독립적으로 조건을 평가합니다.
2. **세밀한 지연 로딩 트리거**: `client:load`(즉시), `client:idle`(`requestIdleCallback`), `client:visible`(`IntersectionObserver`), `client:media`(`window.matchMedia`), `client:only`(SSR 생략) 조건이 충족되는 순간에만 `component-url`과 `renderer-url`을 병렬 동적 `import()`해 기존 서버 HTML 위에 이벤트 리스너만 결합합니다.

하나의 무거운 위젯이 늦게 로드되거나 오류가 나더라도 페이지의 나머지 정적 콘텐츠와 다른 섬들은 영향을 받지 않습니다.

## 3. Server Islands(`server:defer`)의 내부 엔드포인트와 보안

정적 HTML을 CDN에 강하게 캐시하면서 화면 한구석에 로그인 사용자 아바타나 장바구니 개수를 표시해야 하는 요구는 사내 포털·커머스에서 매우 흔합니다. 클라이언트에서 API를 직접 호출하면 브라우저에 인증·API 호출 로직과 번들이 늘어나고, 페이지 전체를 SSR로 돌리면 CDN 캐시를 포기해야 합니다.

Astro의 **Server Islands(`server:defer`)**는 정적 셸과 동적 조각을 분리합니다. `packages/astro/src/core/server-islands/endpoint.ts`를 보면 마법이 아니라 아주 명쾌한 내부 동적 라우트 주입으로 구현되어 있습니다.

```ts
// withastro/astro: packages/astro/src/core/server-islands/endpoint.ts (핵심 발췌)
export const SERVER_ISLAND_COMPONENT = '_server-islands.astro';

export function getServerIslandRoute(prefix: string) {
  return `${prefix}[name]`;
}

export function injectServerIslandRoute(config: ConfigFields, routeManifest: RoutesList) {
  routeManifest.routes.unshift(getServerIslandRouteData(config));
}

export type RenderOptions = {
  encryptedComponentExport: string;
  encryptedProps: string;
  encryptedSlots: string;
};
```

실제 동작 흐름은 다음과 같습니다.

1. 빌드 시점에 `injectServerIslandRoute()`가 라우트 매니페스트 최상단에 내부 엔드포인트(`origin: 'internal'`, `prerender: false`, `${prefix}[name]`)를 자동 주입합니다.
2. 메인 페이지 응답에는 `slot="fallback"`으로 지정한 스켈레톤 UI와 작은 fetch 스크립트만 포함되므로 **페이지 전체를 CDN에 캐시**할 수 있습니다.
3. 브라우저가 해당 엔드포인트로 비동기 요청을 보내면, 서버는 `readBodyWithLimit()`으로 요청 본문 크기를 제한(DoS 방어)한 뒤 `decryptString()`으로 암호화된 `encryptedComponentExport`, `encryptedProps`, `encryptedSlots`를 복호화해 해당 컴포넌트 HTML만 렌더링해 반환합니다.

```mermaid
flowchart TD
    A["브라우저 페이지 요청"] --> B["CDN 정적 HTML 셸 + fallback 즉시 응답"]
    B --> C["비동기 요청: /_server-islands/[name]"]
    C --> D["readBodyWithLimit 검증 및 암호화 props 복호화"]
    D --> E["개인화 컴포넌트 서버 렌더링"]
    E --> F["DOM의 fallback을 서버 HTML로 치환"]
```

사내 프레임워크에서 부분 동적 렌더링(ESI/Fragment 패턴)을 도입할 때, **props와 export 이름을 그대로 쿼리스트링에 노출하지 않고 서버 키로 암호화해 변조를 막는 설계**와 **본문 크기 제한**은 반드시 참고해야 할 보안 디테일입니다.

## 4. MPA 전환 한계를 보완하는 `<ClientRouter />`

MPA의 가장 흔한 불만은 링크 클릭 시 전체 문서가 새로고침되면서 화면이 깜빡이고, 오디오 플레이어나 사이드바 스크롤 같은 UI 상태가 초기화된다는 점입니다. Astro는 이를 위해 `<ClientRouter />`(구 `<ViewTransitions />`)를 Opt-in 컴포넌트로 제공합니다.

- 레이아웃 `<head>`에 `<ClientRouter />`를 추가하면, 브라우저의 View Transitions API를 활용해 다음 페이지 HTML을 fetch한 뒤 부드럽게 DOM을 교체합니다.
- `transition:name`으로 요소 간 모핑 애니메이션을, `transition:persist`로 페이지 이동 시에도 유지할 섬(예: 미디어 플레이어, 전역 검색창)을 지정할 수 있습니다.
- Server Islands와 함께 쓰면 페이지 전환 후에도 정적 셸이 먼저 전환되고 `server:defer` 조각이 비동기로 채워집니다.

## 5. 사내 워크로드별 MPA vs SPA 선택 기준

아일랜드 아키텍처가 모든 사내 서비스의 정답은 아닙니다. 사내 프레임워크가 대상으로 삼는 주력 서비스 성격에 따라 기본값을 결정해야 합니다.

| 비교 항목 | Zero JS MPA + 아일랜드 기본값 | 전통적 SPA 기본값 |
| :--- | :--- | :--- |
| **적합한 사내 서비스** | 사내 포털, 기술 문서, 마케팅·랜딩, 커머스 프론트엔드 | 고밀도 어드민 대시보드, 협업 에디터, 실시간 모니터링 콘솔 |
| **전역 상태 공유** | 페이지 이동 시 컨텍스트 초기화 (쿠키·스토리지·`transition:persist` 활용) | 메모리 내 전역 스토어(Zustand/Redux) 지속 유지 |
| **초기 번들·SEO** | 기본 JS 0바이트, HTML 우선으로 압도적 유리 | 초기 번들·하이드레이션 비용 큼, 별도 코드 스플리팅 관리 필요 |

> 주의: 사내 서비스의 80% 이상이 복잡한 필터·테이블·모달 상태가 화면 전체에 얽힌 백오피스 어드민이라면, Zero JS MPA를 기본값으로 강제할 경우 개발자가 거의 모든 컴포넌트에 `client:load`를 붙이게 되어 오히려 생산성이 떨어집니다. 반대로 문서·포털·고객 대면 페이지가 많다면 Opt-in 아일랜드 모델이 큰 성능 이점을 줍니다.
{: .prompt-warning }

Opt-in 렌더링 경계를 사내 프레임워크에 적용할 때 아래 항목을 점검해 보시기 바랍니다.

- [ ] 사내 주력 워크로드가 콘텐츠·포털 중심인지, 상태 밀집형 어드민인지 먼저 분류했는가?
- [ ] 부분 하이드레이션을 도입한다면 네이티브 커스텀 엘리먼트 래퍼와 지연 트리거(`visible`/`idle`)를 표준 계약으로 정의했는가?
- [ ] 정적 캐시 안에 동적 서버 조각을 끼워 넣을 때 전달되는 `props`를 서버 키로 암호화하고 요청 본문 크기를 제한했는가?
- [ ] 페이지 전환 UX나 상태 유지가 필요한 화면을 위해 `<ClientRouter />` 같은 Opt-in 전환 경로를 마련했는가?

### 참고 자료

{% linkpreview "https://github.com/withastro/astro/blob/main/packages/astro/src/core/server-islands/endpoint.ts" %}

{% linkpreview "https://docs.astro.build/en/concepts/islands/" %}

{% linkpreview "https://docs.astro.build/en/guides/server-islands/" %}
