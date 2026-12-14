---
title: "Astro Integrations와 Adapter API로 사내 프레임워크 확장 경계 설계하기"
description: "withastro/astro의 integrations.ts 타입과 생명주기 훅을 분석해 injectRoute, InjectedScriptStage, setAdapter, supportedAstroFeatures 기반 Fail-fast 확장 경계 설계를 정리합니다."
date: 2026-12-13 12:00:00 +0900
tags: [vite, architecture, ssr, dx, configuration]
alt_url: /en/posts/astro-integrations-and-adapter-api-extension-seams/
mermaid: true
---

> 사내 웹 프레임워크를 10개 이상의 서비스가 쓰기 시작하면 "SSO 콜백 페이지 넣어주세요", "공통 헬스체크 추가해 주세요", "우리 팀 인프라 예외 처리해 주세요" 같은 요구가 코어 저장소로 몰립니다. `withastro/astro`의 Integrations API와 Adapter API가 확장 요구를 코어 밖으로 분리하고, 잘못된 조합을 빌드 시점에 차단하는 설계를 살펴봅니다.

> 본 문서는 2026년 12월 기준 `withastro/astro` 저장소(`astro@7.5.1`, `packages/astro/src/types/public/integrations.ts`)의 실제 타입 정의와 공식 문서를 바탕으로 작성했습니다.
{: .prompt-info }

## 1. 사내 공통 기능을 템플릿 복사로 배포하면 생기는 일

초기 사내 프레임워크는 스타터 템플릿 저장소에 로그인 콜백 라우트, `/health` 엔드포인트, 모니터링 스크립트, 보안 헤더 설정을 미리 넣어 두고 복사하게 만드는 경우가 많습니다. 하지만 6개월만 지나도 20개 서비스 저장소의 공통 파일이 제각각 변형되어, 보안 패치나 인증 프로토콜 변경 시 수십 개의 PR을 수동으로 돌려야 합니다.

Astro는 이런 공통 기능을 **선언적 생명주기 훅(Integrations API)**과 **배포 타깃 추상화(Adapter API)**로 분리해 코어 크기를 일정하게 유지합니다.

## 2. Integrations API: 라우트·스크립트·타입의 선언적 주입

`packages/astro/src/types/public/integrations.ts`를 보면 Astro 통합(Integration)은 단순한 콜백이 아니라, 설정(`astro:config:setup` → `astro:config:done`)과 빌드(`astro:build:start` → `astro:build:setup` → `astro:build:done`) 단계별로 정확히 정의된 주입 프리미티브를 제공합니다.

```ts
// withastro/astro: packages/astro/src/types/public/integrations.ts (핵심 타입 발췌)
export type InjectedScriptStage =
  | 'before-hydration' // 클라이언트 하이드레이션 직전 (Vite 처리)
  | 'head-inline'      // 모든 페이지 <head> 인라인 스크립트 (Vite 미처리)
  | 'page'             // 모든 페이지 JS 번들에 포함 (Vite 처리)
  | 'page-ssr';        // 모든 페이지 프론트매터에 주입 (Vite 처리)

export interface InjectedType {
  filename: string;
  content: string;
}
```

사내 플랫폼 팀이 이 프리미티브를 그대로 옮겨 오면 다음과 같은 구조가 완성됩니다.

- **`injectRoute({ pattern, entrypoint })`**: 서비스 팀의 `src/pages/` 폴더를 건드리지 않고도 `@company/auth-integration` 패키지가 `/auth/callback`이나 `/health` 라우트를 자동으로 등록합니다.
- **`injectScript(stage, content)`**: 모니터링 에이전트(RUM)는 `head-inline`으로, 공통 에러 트래커는 `page`로, 개발 도구 프리앰블은 `before-hydration`으로 주입 시점을 정확히 제어합니다.
- **`injectTypes({ filename, content })`** (`astro:config:done` 훅): 통합 패키지가 제공하는 가상 모듈이나 전역 컨텍스트의 `.d.ts`를 설정 확정 후 자동으로 `.astro/`(또는 사내 타입 디렉토리)에 써 주어 서비스 팀이 타입 선언을 수동 관리하지 않게 합니다.

```ts
// 사내 공통 인증·헬스체크 통합 패키지 예시 (Astro Integration 패턴 응용)
export function companyPlatformIntegration(): AstroIntegration {
  return {
    name: '@company/platform-core',
    hooks: {
      'astro:config:setup': ({ injectRoute, injectScript }) => {
        injectRoute({
          pattern: '/health',
          entrypoint: '@company/platform-core/routes/health.ts',
          prerender: false,
        });
        injectScript('page', "import '@company/telemetry/init';");
      },
      'astro:config:done': ({ injectTypes }) => {
        injectTypes({
          filename: 'platform.d.ts',
          content: "declare module 'virtual:company/auth' { export const tenantId: string; }",
        });
      },
    },
  };
}
```

이제 사내 공통 기능 업그레이드는 템플릿 수정이 아니라 `package.json`의 버전 올리기 한 줄로 끝납니다.

```mermaid
flowchart TD
    A["사내 공통 Integration 패키지"] --> B["astro:config:setup (라우트 · 스크립트 주입)"]
    B --> C["astro:config:done (타입 주입 · Adapter 등록 · 검증)"]
    C --> D["astro:build:setup / ssr / done (산출물 후처리)"]
    D --> E["서비스 저장소는 설정 배열에 1줄 등록"]
```

## 3. Adapter API와 `supportedAstroFeatures` 기반 Fail-fast

배포 환경(사내 Kubernetes Node 컨테이너, 정적 S3/CDN, Cloudflare/Edge 프록시)이 여러 개라면 배포 어댑터를 코어에서 분리해야 합니다. Astro에서 어댑터는 `astro:config:done` 훅에서 `setAdapter()`를 호출하는 특수한 Integration입니다.

여기서 가장 배울 만한 설계가 바로 **`AstroAdapterFeatureMap`(`supportedAstroFeatures`)**입니다.

```ts
// withastro/astro: packages/astro/src/types/public/integrations.ts (실제 타입 발췌)
export type AstroAdapterFeatureMap = {
  staticOutput?: AdapterSupport;
  hybridOutput?: AdapterSupport;
  serverOutput?: AdapterSupport;
  i18nDomains?: AdapterSupport;
  envGetSecret?: AdapterSupport;
  sharpImageService?: AdapterSupport;
};
```

어댑터가 단순히 "서버 진입점 파일 경로"만 등록하는 것이 아니라, **자신이 지원하는 기능 매트릭스(`supportedAstroFeatures`)를 코어에 선언**합니다.

- 예를 들어 정적 S3 어댑터는 `serverOutput: 'unsupported'`, `envGetSecret: 'unsupported'`로 선언합니다.
- 서비스 팀이 정적 S3 어댑터를 켠 상태에서 실수로 `getSecret()`이나 서버 전용 기능을 켜면, 배포 후 프로덕션에서 `500` 에러로 터지는 대신 **빌드 시점에 명확한 오류 메시지와 함께 즉시 실패(Fail-fast)**합니다.
- 또한 `astro:env`의 `getSecret()`처럼 런타임별 비밀값 조회 구현이 다른 API도 `setGetEnv()` 브리지로 어댑터에 위임해 비즈니스 코드가 `process.env`에 직접 묶이지 않게 합니다.

## 4. 확장 훅 설계 시 주의할 점과 비교

확장 API를 너무 느슨하게 열면 내부 구현이 외부에 노출되어 코어를 고칠 수 없게 되고, 너무 닫아 두면 팀들이 프레임워크를 우회합니다.

| 설계 방식 | 장점 | 사내 운영 시 한계 |
| :--- | :--- | :--- |
| **템플릿 보일러플레이트 복사** | 초기 구축 속도 빠름 | 서비스 증가 시 보안·인증 패치 전파 불가 |
| **자유로운 내부 객체 직접 변이(Mutation)** | 급한 예외 처리에 유리 | 코어 리팩토링 시 사내 통합 패키지 전체가 깨짐 |
| **생명주기 훅 + 제한된 주입 API + 기능 매트릭스 (Astro 패턴)** | 버전 업그레이드 안전성, 빌드 타임 Fail-fast | 초기 훅 계약(Contract)과 타입 설계 비용 필요 |

> 주의: 사내 프레임워크에 `updateConfig` 같은 설정 병합 훅을 열 때는 **"어떤 훅 단계 이후에는 설정을 더 이상 수정할 수 없는가"**를 명확히 고정해야 합니다. Astro가 설정 수정은 `astro:config:setup`까지만 허용하고, `astro:config:done`에서는 읽기 전용 확정 설정을 받아 어댑터 등록과 충돌 검증만 수행하도록 나눈 이유가 바로 여기에 있습니다.
{: .prompt-warning }

사내 프레임워크의 확장 경계를 설계할 때 아래 항목을 점검해 보시기 바랍니다.

- [ ] 사내 공통 라우트·스크립트·타입을 파일 복사가 아니라 `injectRoute`·`injectScript`·`injectTypes` 같은 선언적 API로 주입할 수 있는가?
- [ ] 설정 변경 단계(`setup`)와 확정 검증 단계(`done`)를 분리해 훅 간 순서 의존성을 줄였는가?
- [ ] 배포 어댑터가 `supportedFeatures` 매트릭스를 선언해 미지원 기능 조합을 빌드 타임에 Fail-fast 차단하는가?
- [ ] 환경 변수·비밀값 조회 같은 런타임 의존 API를 어댑터 브리지로 추상화해 서비스 코드의 인프라 결합도를 낮췄는가?

### 참고 자료

{% linkpreview "https://github.com/withastro/astro/blob/main/packages/astro/src/types/public/integrations.ts" %}

{% linkpreview "https://docs.astro.build/en/reference/integrations-reference/" %}

{% linkpreview "https://docs.astro.build/en/reference/adapter-reference/" %}
