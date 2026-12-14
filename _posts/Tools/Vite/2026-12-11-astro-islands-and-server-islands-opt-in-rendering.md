---
title: "Astro 아일랜드 아키텍처와 Server Islands의 Opt-in 렌더링 경계"
description: "withastro/astro 7.5.1의 astro-island 커스텀 엘리먼트, 5가지 Client Directives, server-islands 암호화 엔드포인트, ClientRouter 구조를 분석하고 사내 프레임워크의 MPA·SPA 선택 기준을 정리합니다."
date: 2026-12-11 12:00:00 +0900
tags: [vite, ssr, architecture, performance, frontend]
alt_url: /en/posts/astro-islands-and-server-islands-opt-in-rendering/
mermaid: true
---

> 사내 웹 프레임워크를 설계할 때 가장 먼저 고정해야 할 기본값은 "모든 라우트를 SPA 런타임으로 감쌀 것인가, 아니면 정적 HTML을 기본으로 두고 상호작용과 동적 조각만 Opt-in으로 열 것인가"입니다. `withastro/astro`(`astro@7.5.1`)의 `astro-island.ts`, `server-islands/endpoint.ts`, `transitions/router.ts` 소스를 분석해 Opt-in 렌더링 경계와 MPA·SPA 선택 기준을 정리합니다.

> 본 문서는 2026년 12월 기준 `withastro/astro` 저장소(`astro@7.5.1`)의 실제 소스와 공식 문서를 바탕으로 작성했습니다.
{: .prompt-info }

## 1. Zero JS MPA를 기본값으로 고정하는 Opt-in 렌더링 철학

사내 웹 플랫폼을 구축할 때 React 기반 SPA 템플릿을 전사 표준으로 배포하면 초기에는 개발 속도가 빠릅니다. 하지만 서비스가 10개, 30개로 늘어나면 구조적 비용이 드러납니다. 화면 대부분이 공지사항·문서·상품 설명처럼 정적 텍스트와 이미지인 페이지에도 UI 런타임, 클라이언트 라우터, 전역 상태 스토어, 공통 디자인 시스템 전체가 브라우저로 전송됩니다.

SPA 기본값은 성능 관리를 각 제품 팀의 **Opt-out(비용 제거) 역량**에 맡깁니다. 라우트 코드 스플리팅을 빠뜨리거나 공통 헤더에 무거운 라이브러리를 한 줄 잘못 `import`하면 서비스 전체의 LCP와 INP가 함께 나빠집니다. CI 번들 게이트를 걸어도 기능이 추가될수록 초기 JS 페이로드는 다시 불어납니다.

Astro는 이 비용 구조를 뒤집습니다. **아무 지시어도 붙이지 않은 `.astro` 컴포넌트는 서버나 빌드 시점에 순수 HTML·CSS로 렌더링되고 클라이언트 JS는 0바이트만 전송**됩니다. 런타임 비용은 세 가지 Opt-in 계층을 명시할 때만 발생합니다.

- **클라이언트 상호작용 (`client:*`)**: 검색창, 캐러셀, 차트처럼 브라우저 이벤트가 필요한 컴포넌트만 독립된 아일랜드(Client Islands)로 부분 하이드레이션합니다.
- **동적 서버 조각 (`server:defer`)**: CDN에 캐시되는 정적 HTML 셸 안에 사용자 아바타·권한 배지·장바구니 개수 같은 개인화 조각만 비동기 서버 렌더링(Server Islands)으로 끼워 넣습니다.
- **클라이언트 전환 UX (`<ClientRouter />`)**: 전체 문서 새로고침 깜빡임을 줄이거나 오디오 플레이어·사이드바 스크롤 상태를 유지해야 할 때만 View Transitions API 전환 레이어를 켭니다.

이 구조는 [Astro의 Vite Environment API 4개 환경 분리](/posts/astro-vite-environment-api-and-virtual-modules/)와 맞물립니다. 빌드가 `client`, `ssr`, `astro`, `prerender`를 분리하므로 서버 코드는 브라우저 번들로 새지 않고, 명시적으로 Opt-in된 아일랜드 청크만 내려갑니다. 핵심은 "잘 짜야 빠른 구조"가 아니라 **"요청한 만큼만 비용을 지불하는 기본값"**입니다.

## 2. `<astro-island>` 커스텀 엘리먼트의 속성과 직렬화 계약

`<Counter client:visible initialCount={5} />`처럼 지시어가 붙은 컴포넌트는 서버에서 초기 HTML 스냅샷으로 렌더링된 뒤 네이티브 커스텀 엘리먼트 `<astro-island>`로 감싸집니다. `packages/runtime/src/internal/server/astro-island.ts`를 보면 이 태그는 서버와 클라이언트 사이의 직렬화·보안·생명주기 계약 역할을 합니다.

```html
<!-- Astro 7.5.1 서버 렌더링이 생성하는 <astro-island> 래퍼 구조 예시 -->
<astro-island
  uid="Z1b2C3d"
  component-url="/_astro/Counter.hash.js"
  component-export="default"
  renderer-url="/_astro/client.hash.js"
  props='{"initialCount":[0,5],"updatedAt":[3,"2026-12-11T03:00:00.000Z"]}'
  ssr
  client="visible"
  opts='{"name":"Counter","value":{"rootMargin":"200px"}}'
  await-children
>
  <div><button>-</button><span>5</span><button>+</button></div>
  <!--astro:end-->
</astro-island>
```

`component-url`과 `renderer-url`은 컴포넌트 청크와 프레임워크 하이드레이터(React `hydrateRoot` 등)의 ESM 경로입니다. `ssr`은 하이드레이션 대기 표식, `client`는 지시어 이름, `opts`는 `rootMargin`·`timeout` 옵션을 담습니다.

첫 번째 핵심은 **`props`의 탑다운 튜플 직렬화**입니다. 일반 `JSON.stringify`는 `Date`·`RegExp`·`Map`·`Set`·`BigInt`·`URL`·`Uint8Array`를 소실시키고, `JSON.parse` 표준 `reviver`는 바텀업 방식이라 중첩 복원이 까다롭습니다. `astro-island.ts`는 모든 값을 `[typeCode, value]` 튜플로 직렬화하고 탑다운 복원기(`reviveObject`, `reviveTuple`)로 복원합니다.

```ts
// withastro/astro@7.5.1: packages/runtime/src/internal/server/astro-island.ts (핵심 발췌)
const FORBIDDEN_COMPONENT_EXPORT_KEYS = new Set(['__proto__', 'constructor', 'prototype']);

const propTypes: PropTypeSelector = {
  0: (value) => reviveObject(value),
  1: (value) => reviveArray(value),
  2: (value) => new RegExp(value),
  3: (value) => new Date(value),
  4: (value) => new Map(reviveArray(value)),
  5: (value) => new Set(reviveArray(value)),
  6: (value) => BigInt(value),
  7: (value) => new URL(value),
  8: (value) => new Uint8Array(value),
  9: (value) => new Uint16Array(value),
  10: (value) => new Uint32Array(value),
  11: (value) => Number.POSITIVE_INFINITY * value,
};
```

두 번째 핵심은 **프로토타입 오염 방어와 슬롯 격리**입니다. `component-export`가 `Tabs.Panel` 같은 점(`.`) 경로를 탐색할 때 `FORBIDDEN_COMPONENT_EXPORT_KEYS`를 차단하고 각 단계에서 `Object.hasOwn()`을 검사합니다. `<astro-slot>`과 `<template data-astro-template>`도 `closest(this.tagName)?.isSameNode(this)`로 직속 슬롯만 수집하며, `observedAttributes = ['props']`와 `attributeChangedCallback()`으로 속성 변경 시 개별 재하이드레이션을 지원합니다.

## 3. `connectedCallback` 생명주기와 5가지 Client Directives 동작

커스텀 엘리먼트를 경계로 쓰면 전역 부트스트랩 없이 `<astro-island>`가 DOM에 삽입될 때 브라우저가 `connectedCallback()`을 호출합니다. HTML 스트리밍 환경에서 `await-children`이 있고 문서가 `loading`이면 `MutationObserver`로 `<!--astro:end-->` 주석 도착을 기다리며(`DOMContentLoaded` 폴백 포함), 자식이 준비되면 `start()`가 `Astro[directive]`를 실행합니다.

트리거 시점에 `component-url`과 `renderer-url`을 `Promise.all`로 병렬 동적 `import()`합니다. `importWithRetry()`는 실패한 URL의 모듈 맵 캐시를 우회하기 위해 1초 뒤 `?astro-retry=<timestamp>`로 재시도하고, 최종 실패 시 `astro:hydration-error` 이벤트를 발행해 오류를 해당 섬에 격리합니다. 중첩 섬은 `hydrate()`에서 `closest('astro-island[ssr]')`로 미완료 부모를 확인하고 `astro:hydrate`를 기다려 탑다운 순서를 지킨 뒤 `ssr` 속성을 제거합니다.

`packages/runtime/src/internal/client/*.ts`의 5가지 지시어는 다음과 같습니다.

| 지시어 | 내부 트리거 (`astro@7.5.1`) | SSR HTML | 적합한 사내 UI |
| :--- | :--- | :--- | :--- |
| `client:load` | DOM 연결 직후 즉시 `load()` | 포함 | 상단 검색 바, 결제·인증 폼 |
| `client:idle` | `requestIdleCallback`, 미지원 시 `setTimeout(cb, 200)` | 포함 | 헤더 알림 메뉴, 챗봇 런처 |
| `client:visible` | `display: contents` 대응 위해 `el.children`에 `IntersectionObserver` 부착 | 포함 | 하단 댓글, 리뷰 필터, 차트 |
| `client:media` | `matchMedia(query)` 평가 및 `change` 리스너(`{ once: true }`) | 포함 | 모바일 드로어, 데스크톱 툴바 |
| `client:only` | SSR 생략, 지정 렌더러로 클라이언트 단독 마운트 | 미포함 | Canvas·WebGL 시각화 도구 |

특히 `client:visible`은 커스텀 엘리먼트가 `display: contents`라 자체 레이아웃 박스가 없으므로 `el.children`을 관찰하고 첫 교차 직후 `io.disconnect()`로 정리합니다.

## 4. Server Islands(`server:defer`)의 가상 매니페스트와 내부 라우트 주입

사내 포털이나 커머스에서는 정적 HTML을 CDN에 캐시하면서 로그인 아바타나 장바구니 개수만 개인화하려는 요구가 흔합니다. 클라이언트 API 호출은 인증·번들 비용을 늘리고, 전체 SSR 전환은 CDN 캐시를 포기하게 만듭니다.

Astro의 **Server Islands(`server:defer`)**는 이를 정적 HTML 셸과 암호화된 내부 프래그먼트 엔드포인트로 분리합니다. 빌드·개발 시점의 수집은 `packages/astro/src/core/server-islands/vite-plugin-server-islands.ts`가 담당합니다.

```ts
// withastro/astro@7.5.1: packages/astro/src/core/server-islands/vite-plugin-server-islands.ts (핵심 발췌)
export const SERVER_ISLAND_MANIFEST = 'virtual:astro:server-island-manifest';
export const RESOLVED_SERVER_ISLAND_MANIFEST = '\0' + SERVER_ISLAND_MANIFEST;

for (const comp of astro.serverComponents) {
  if (!settings.adapter) {
    throw new AstroError(AstroErrorData.NoAdapterInstalledServerIslands);
  }
  const island = serverIslandsState.discover({
    resolvedPath,
    localName: comp.localName,
    specifier: comp.specifier ?? comp.resolvedPath,
    importer: id,
  });
  if (isBuildSsr && !serverIslandsState.hasReferenceId(resolvedPath)) {
    const referenceId = this.emitFile({
      type: 'chunk',
      id: island.specifier,
      importer: island.importer,
      name: island.islandName,
    });
    serverIslandsState.setReferenceId(resolvedPath, referenceId);
  }
}
```

이 플러그인은 `settings.adapter`가 없으면 빌드 단계에서 즉시 오류를 내며, 개발 서버에서는 전체 `invalidateModule()` 대신 `mod.transformResult = null`만 비워 Cloudflare 같은 사전 번들 SSR 환경의 동시 요청 경쟁 상태를 방지합니다.

런타임 라우트는 `endpoint.ts`의 `injectServerIslandRoute()`가 매니페스트 최상단에 `origin: 'internal'`, `prerender: false`, `${prefix}[name]` 경로로 주입합니다. 메인 페이지는 `slot="fallback"`과 인라인 `<script type="module" data-astro-rerun>`만 내려 CDN 캐시를 유지합니다.

```mermaid
flowchart TD
    A["브라우저 페이지 요청"] --> B["CDN: 정적 HTML 셸 + fallback 즉시 응답"]
    B --> C["인라인 스크립트: /_server-islands/[name] 요청"]
    C --> D["readBodyWithLimit 검증 및 AES-GCM 복호화"]
    D --> E["개인화 컴포넌트 서버 렌더링 (Set-Cookie 가능)"]
    E --> F["DOM의 fallback을 서버 HTML 조각으로 치환"]
```

`server-islands.ts`의 `isWithinURLLimit()`은 암호화된 `e`·`p`·`s` 쿼리를 포함한 URL이 **2,048자 미만**이면 `GET`, 이상이면 `POST` JSON 본문을 선택합니다. `GET` 우선 덕분에 `Cache-Control`과 HTTP 캐시를 조합할 수 있고, CSP 환경에서는 스크립트 해시를 `extraScriptHashes`에 자동 등록합니다.

## 5. Server Islands 보안 모델: AES-GCM 암호화, AAD 바인딩, 본문 크기 제한

프래그먼트 엔드포인트를 사내 프레임워크로 구현할 때 가장 위험한 실수는 `props`·`slots`·`componentExport`를 평문으로 받는 것입니다. 클라이언트가 평문 파라미터를 변조하면 권한 상승, 비공개 export 호출, 슬롯 HTML을 통한 XSS가 가능해집니다.

`endpoint.ts`와 `packages/runtime/src/internal/core/encryption.ts`는 이 표면을 네 겹으로 방어합니다.

```ts
// withastro/astro@7.5.1: packages/astro/src/core/server-islands/endpoint.ts (핵심 발췌)
const DEFAULT_BODY_SIZE_LIMIT = 1024 * 1024; // 1MB

const body = await readBodyWithLimit(request, bodySizeLimit);
const data = JSON.parse(new TextDecoder().decode(body));
if (Object.hasOwn(data, 'slots') && typeof data.slots === 'object') {
  return badRequest('Plaintext slots are not allowed. Slots must be encrypted.');
}
if (Object.hasOwn(data, 'componentExport') && typeof data.componentExport === 'string') {
  return badRequest('Plaintext componentExport is not allowed. componentExport must be encrypted.');
}

componentExport = await decryptString(key, data.encryptedComponentExport, `export:${componentId}`);
const propString = await decryptString(key, encryptedProps, `props:${componentId}`);
const slotsString = await decryptString(key, encryptedSlots, `slots:${componentId}`);
```

1. **AES-GCM 256비트 인증 암호화**: `crypto.subtle` 기반 256비트 `AES-GCM`(12바이트 랜덤 IV + Base64)으로 기밀성과 무결성을 검증하며 1비트 변조에도 HTTP `400`을 반환합니다.
2. **AAD(`additionalData`) 바인딩**: `export:${componentId}`, `props:${componentId}`, `slots:${componentId}`를 AAD로 묶어 다른 섬·필드의 암호문 재사용 공격을 차단합니다.
3. **스트리밍 본문 제한(`readBodyWithLimit`)**: `request-body.ts`가 `Content-Length`와 `request.body.getReader()` 누적 바이트를 함께 검사해 기본 1MB 초과 시 HTTP `413`으로 chunked DoS를 차단합니다.
4. **크롤러 차단과 헤더 전파**: `X-Robots-Tag: noindex`로 색인을 막고, `Component.propagation = 'self'`와 `routeHasPropagation = true`로 스트리밍 플러시 전 `Set-Cookie`와 `<head>` 자산 등록을 보장합니다.

> 주의: 멀티 인스턴스 환경에서는 **`ASTRO_KEY`**를 빌드와 모든 서버에 동일하게 주입해야 합니다. 고정 키가 없으면 롤링 배포 중 구버전 정적 HTML 셸 요청이 HTTP `400` 복호화 오류를 냅니다. Astro는 `hashCryptoKey()`로 키 변경 시 증분 빌드 캐시도 무효화합니다.
{: .prompt-warning }

## 6. `<ClientRouter />`로 MPA 전환 한계 보완하기

MPA 기본값의 가장 큰 불만은 링크 클릭 시 전체 문서 새로고침으로 화면이 깜빡이고 사이드바 스크롤이나 미디어 플레이어 상태가 초기화된다는 점입니다. Astro는 이를 위해 `<ClientRouter />`(구 `<ViewTransitions />`)를 세 번째 Opt-in 계층으로 제공합니다.

레이아웃 `<head>`에 `<ClientRouter />`를 추가하면 `packages/astro/src/transitions/router.ts`가 내비게이션을 가로채 다음 HTML을 `fetch`하고 View Transitions API(`document.startViewTransition`)로 DOM을 교체합니다.

- **전환 방향과 스크롤 복원**: `currentHistoryIndex`로 앞/뒤 방향(`data-astro-transition`)을 판별하고 엔트리별 `scrollX`/`scrollY`를 복원합니다.
- **스크린 리더 알림**: `.astro-route-announcer`(`aria-live="assertive"`)에 60ms 지연 뒤 새 제목이나 첫 `<h1>`을 기록합니다.
- **상태 유지(`transition:persist`)**: 이식된 섬은 `AstroIsland.disconnectedCallback()`의 `astro:after-swap` 검사(`!this.isConnected`) 덕분에 `astro:unmount` 없이 상태를 보존합니다.

Server Islands의 인라인 스크립트에는 `data-astro-rerun`이 붙어 전환 직후 `server:defer` 조각도 다시 불러옵니다. 단, 전역 JS 컨텍스트가 유지되므로 일반 `<script>`의 이벤트 리스너는 `astro:page-load`와 `astro:before-swap`에 맞춰 정리해야 합니다.

## 7. 사내 워크로드별 MPA vs SPA 선택 기준과 도입 체크리스트

아일랜드 아키텍처가 모든 사내 서비스의 정답은 아닙니다. 조직이 실제로 운영하는 워크로드 분포에 맞춰 프레임워크 기본값을 결정해야 합니다.

| 비교 항목 | Zero JS MPA + 아일랜드 | 전통적 SPA |
| :--- | :--- | :--- |
| **적합 서비스** | 포털, 기술 문서, 마케팅·랜딩, 커머스 | 백오피스 어드민, 모니터링 콘솔, 협업 에디터 |
| **전역 상태** | 이동 시 초기화(URL·쿠키·`transition:persist`) | 메모리 전역 스토어(Zustand·TanStack Query) 유지 |
| **번들·SEO** | 기본 JS 0바이트, 초기 페인트·SEO 유리 | 초기 런타임 비용 존재, 스플리팅 관리 필요 |
| **CDN·개인화** | 정적 셸 CDN 캐시 + `server:defer` 분리 | 앱 셸 + 클라이언트 API, 전체 SSR 시 캐시 복잡 |
| **학습 곡선** | 서버·클라이언트 직렬화 경계 이해 필요 | 단일 UI 프레임워크 모델로 합성 자유로움 |

> 주의: 사내 서비스 대부분이 필터·테이블·모달·WebSocket 상태가 얽힌 백오피스 어드민이라면 Zero JS MPA를 기본값으로 강제하지 않는 편이 낫습니다. 거의 모든 컴포넌트에 `client:load`를 붙이고 섬 간 전역 스토어 브리지까지 도입하면서 SPA보다 유지보수 비용이 커집니다. 포털·문서·고객 대면 비중이 높을 때 Opt-in 아일랜드가 효과적입니다.
{: .prompt-warning }

두 워크로드가 공존한다면 프리셋을 이원화하는 편이 현실적입니다. 포털·문서용은 Zero JS MPA + 아일랜드로, 백오피스용은 [Vite 기반 SPA 라우트 코드 스플리팅](/posts/vite-dynamic-import-route-splitting/)과 공통 API 클라이언트로 제공합니다.

- [ ] 주력 워크로드가 콘텐츠·포털 중심인지 상태 밀집형 어드민인지 분류했는가?
- [ ] 커스텀 엘리먼트 래퍼, 탑다운 직렬화, `el.children` 관찰 `IntersectionObserver`를 표준화했는가?
- [ ] 서버 조각의 `props`·`slots`·`export`를 AES-GCM + AAD로 암호화하고 `readBodyWithLimit`를 적용했는가?
- [ ] 멀티 인스턴스 환경에 암호화 키(`ASTRO_KEY`)를 일관 주입하고 키 교체 시 캐시 무효화 절차를 마련했는가?
- [ ] `<ClientRouter />`·`transition:persist` 전환 경로와 이벤트 리스너 정리 규칙을 문서화했는가?

### 참고 자료

{% linkpreview "https://github.com/withastro/astro/blob/astro%407.5.1/packages/astro/src/core/server-islands/endpoint.ts" %}

{% linkpreview "https://github.com/withastro/astro/blob/astro%407.5.1/packages/astro/src/core/server-islands/vite-plugin-server-islands.ts" %}

{% linkpreview "https://docs.astro.build/en/concepts/islands/" %}

{% linkpreview "https://docs.astro.build/en/guides/server-islands/" %}
