---
title: "Astro의 Vite Environment API 4개 환경 분리와 가상 모듈 설계"
description: "astro@7.5.1의 constants.ts, vite-plugin-environment, manifest/virtual-module.ts 소스를 바탕으로 4개 환경 분리, 의존성 규칙, 서버 전용 가상 모듈 차단과 Rolldown 필터 설계를 분석합니다."
date: 2026-12-10 12:00:00 +0900
tags: [vite, vite-plugin, ssr, architecture, dev-server]
alt_url: /en/posts/astro-vite-environment-api-and-virtual-modules/
mermaid: true
---

> 웹 프레임워크가 Node.js 서버, 정적 CDN, Cloudflare Workers 같은 엣지 런타임을 함께 지원하기 시작하면 "로컬 `dev`에서는 되는데 배포 환경에서 깨지는" 문제가 반복됩니다. `withastro/astro`가 Vite Environment API로 4개 실행 환경을 분리하고 가상 모듈의 서버·클라이언트 경계를 강제하는 실제 구현을 분석합니다.

> 본 문서는 2026년 12월 기준 `withastro/astro` 저장소(`astro@7.5.1`, `vite@^8.4.2`)의 실제 소스를 확인해 작성했습니다.
{: .prompt-info }

## 1. 기존 client/server 이분법이 멀티 타깃에서 무너지는 이유

Vite 5 이전의 메타 프레임워크는 브라우저 번들과 서버 렌더링을 `ssr: boolean` 플래그 하나로 구분했습니다. [Vite SSR 아키텍처와 엔트리 분리](/posts/vite-ssr-architecture-and-entry-separation/)에서 정리한 것처럼, 개발 서버는 `server.ssrLoadModule()`로 로컬 Node.js 프로세스 안에서 SSR 모듈을 실행하고 플러그인은 `options?.ssr`만 보고 분기했습니다. 단일 Node.js 서버에만 배포할 때는 이 모델로 충분했습니다.

하지만 정적 HTML 프리렌더링, Node.js 서버, Cloudflare `workerd`나 Deno 같은 비-Node 엣지 런타임을 한 프로젝트에서 지원하면 단일 `ssr` 불리언은 세 지점에서 무너집니다.

첫째는 **개발과 프로덕션의 런타임 불일치**입니다. `ssrLoadModule`은 로컬 Node.js 위에서 동작하므로 `node:fs`나 `Buffer`에 기대는 코드가 개발 중에는 통과하다가 `workerd` 배포 뒤에야 실패합니다. KV·D1 같은 엣지 바인딩을 로컬에서 재현하려면 별도 폴리필을 유지해야 합니다.

둘째는 **하이브리드 렌더링의 빌드 환경 충돌**입니다. 동적 SSR 라우트는 어댑터 규격으로 번들링해야 하고, 정적 페이지는 빌드 머신에서 실행해 HTML만 출력하면 됩니다. 둘을 한 `ssr` 환경에 섞으면 어댑터 제약이 정적 페이지 생성을 방해하거나 빌드 전용 의존성이 프로덕션 번들에 유입됩니다.

셋째는 **가상 모듈 그래프 오염**입니다. 라우트 테이블과 설정을 가상 모듈로 주입할 때 `ssr` 불리언에만 의존하면, 클라이언트 코드가 서버 전용 가상 모듈을 import해도 빌드 시점에 명확히 막기 어렵습니다.

Astro 6의 **Vite Environment API** 도입과 Astro 7의 **Vite 8(Rolldown) 훅 필터** 결합은 이 세 문제를 실행 환경 모델 단계에서 해결합니다. 실제 `astro@7.5.1` 소스를 파일 단위로 살펴보겠습니다.

## 2. Astro의 4개 Vite 환경 구조와 역할 분리

`packages/astro/src/core/constants.ts`를 보면 Astro는 실행 환경을 `client`·`ssr` 이분법이 아니라 **명시적인 4개 이름 상수**로 정의합니다.

```ts
// withastro/astro (astro@7.5.1): packages/astro/src/core/constants.ts
export const ASTRO_VITE_ENVIRONMENT_NAMES = {
	// 기존 Vite의 표준 서버(SSR) 런타임 환경
	ssr: 'ssr',
	// 브라우저 번들용 클라이언트 환경
	client: 'client',
	// ssr 환경이 로컬에서 직접 실행 불가(non-runnable)할 때
	// runner.import 등에 사용하는 dev 전용 runnable 환경
	astro: 'astro',
	// 프로덕션 빌드 시 정적 페이지 렌더링 전용 환경
	prerender: 'prerender',
} as const;

export type AstroEnvironmentNames =
	(typeof ASTRO_VITE_ENVIRONMENT_NAMES)[keyof typeof ASTRO_VITE_ENVIRONMENT_NAMES];
```

각 환경은 독립된 모듈 그래프, 의존성 최적화 캐시, 플러그인 범위를 가집니다.

```mermaid
flowchart TD
    A["Vite Dev / Build 서버"] --> B["client 환경 (브라우저 청크)"]
    A --> C["ssr 환경 (프로덕션 런타임)"]
    A --> D["astro 환경 (dev 전용 runnable fallback)"]
    A --> E["prerender 환경 (build 정적 HTML 생성)"]
```

핵심은 `ssr`에서 **`astro`와 `prerender`를 분리한 이유**입니다.

`astro`는 **개발 전용 runnable fallback**입니다. 어댑터가 `ssr` 환경을 `workerd` 같은 커스텀 런타임으로 교체하면 `ssr`은 로컬에서 `runner.import()`를 호출할 수 없는 non-runnable 환경이 됩니다. Astro는 이때 코어 내부 모듈과 설정을 안전하게 평가할 `astro` 환경을 따로 두고, 주석에 명시했듯 프로덕션에는 절대 쓰지 않습니다.

`prerender`는 **빌드 시점 정적 페이지 생성 전용**입니다. 하이브리드 앱 빌드에서 동적 라우트는 `ssr` 어댑터 타깃으로 묶고, 정적 페이지는 `prerender`에서 격리 렌더링합니다. `constants.ts` 주석에는 `ssr`에서 동작하는 플러그인이라면 `prerender`도 함께 등록해야 한다는 실무 주의사항이 담겨 있습니다.

| 환경 이름 | 활성 시점 | 실행 주체 / 산출물 | 분리 이유 |
| :--- | :--- | :--- | :--- |
| `client` | `dev` / `build` | 브라우저 JS·CSS 번들 | 클라이언트 아일랜드, `<script>` 번들링·HMR |
| `ssr` | `dev` / `build` | 타깃 서버(Node, `workerd` 등) | 동적 라우트·API 실행 및 어댑터 번들링 |
| `astro` | `dev` 전용 | 로컬 Node runnable runner | `ssr`이 non-runnable일 때 코어 `runner.import`용 |
| `prerender` | `build` 전용 | 정적 HTML 생성기 | 정적 페이지를 `ssr` 어댑터 제약에서 격리 |

## 3. configEnvironment로 의존성 해석과 사전 번들링 중앙화하기

환경이 넷으로 나뉘면 `noExternal`, `external`, `dedupe`, `optimizeDeps` 규칙을 일관되게 관리해야 합니다. Astro는 `packages/astro/src/vite-plugin-environment/index.ts`의 `configEnvironment` 훅에 이를 중앙화합니다.

```ts
// withastro/astro (astro@7.5.1): packages/astro/src/vite-plugin-environment/index.ts (핵심 발췌)
const ONLY_DEV_EXTERNAL = [
	'prismjs/components/index.js',
	'string-width',
];

const ALWAYS_NOEXTERNAL = [
	'astro',
	'astro/components',
	'@nanostores/preact',
	'@fontsource/*',
	'neotraverse',
];

export function vitePluginEnvironment({
	command,
	settings,
	astroPkgsConfig,
}: Payload): vite.Plugin {
	const srcDirPattern = convertPathToPattern(fileURLToPath(settings.config.srcDir));

	return {
		name: 'astro:environment',
		configEnvironment(environmentName, _options): EnvironmentOptions {
			const finalEnvironmentOptions: EnvironmentOptions = {
				optimizeDeps: { include: [], exclude: [] },
				resolve: { dedupe: ['astro'] },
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

				if (_options.optimizeDeps?.noDiscovery === false) {
					finalEnvironmentOptions.optimizeDeps = {
						entries: [`${srcDirPattern}**/*.{ts,js,mjs,mts,jsx,tsx,vue,svelte,html,astro,mdx}`],
						extensions: ['.mts'],
						include: [],
						exclude: [],
					};
				}
			}

			if (environmentName === ASTRO_VITE_ENVIRONMENT_NAMES.client) {
				finalEnvironmentOptions.optimizeDeps = {
					include: [
						'astro > html-escaper',
						'astro/runtime/client/dev-toolbar/entrypoint.js',
					],
					exclude: ['astro:*', 'virtual:astro:*', 'astro/virtual-modules/prefetch.js'],
					entries: [`${srcDirPattern}**/*.{jsx,tsx,vue,svelte,html,astro,mdx}`],
					rolldownOptions: {
						plugins: [rolldownAstroClientScanPlugin()],
					},
				};
			}

			return finalEnvironmentOptions;
		},
	};
}
```

이 파일에는 사내 프레임워크에 바로 적용할 다섯 가지 패턴이 담겨 있습니다.

첫째, **`resolve.dedupe: ['astro']`**입니다. 모노레포나 pnpm 워크스페이스에서 서드파티 패키지와 루트 앱이 서로 다른 코어 인스턴스를 해석하면 싱글톤 컨텍스트가 쪼개집니다. 모든 환경의 기본값에 코어 패키지명을 넣어 중복 인스턴스를 막습니다.

둘째, **`ALWAYS_NOEXTERNAL`과 `ONLY_DEV_EXTERNAL` 분리**입니다. `astro`와 `astro/components`는 중첩 `.astro` import와 `exports` 해석 때문에, `@fontsource/*`는 CSS 처리 때문에, `neotraverse`는 프리렌더 출력이 호이스팅된 구버전 대신 Astro 자체 버전을 쓰도록 `ALWAYS_NOEXTERNAL`에 둡니다. 반면 `prismjs/components/index.js`와 `string-width`처럼 개발 모드 Vite 변환에서만 깨지는 CJS 패키지는 `command === 'dev'`일 때만 `ONLY_DEV_EXTERNAL`로 빼내 프로덕션 번들을 건드리지 않습니다.

셋째, **`_options.resolve?.noExternal !== true` 가드**입니다. 엣지 어댑터는 단일 워커 번들을 만들기 위해 `noExternal: true`를 설정합니다. 코어 플러그인이 이를 배열로 덮어쓰지 않도록 보호해야 합니다.

넷째, **서버 측 `optimizeDeps` 사전 스캔**입니다. `_options.optimizeDeps?.noDiscovery === false`인 환경(`workerd` 등)에서 요청 도중 새 의존성을 뒤늦게 발견하면 워커 모듈이 리로드되며 요청이 실패합니다. 첫 요청 전에 `srcDirPattern`과 Vite 기본 스캔에서 빠지는 `.mts` 확장자까지 미리 스캔합니다.

다섯째, **클라이언트 `optimizeDeps`와 `rolldownAstroClientScanPlugin`**입니다. `astro:*`와 `virtual:astro:*`를 `exclude`에 등록해 가상 모듈 사전 번들링을 막고, `rolldownAstroClientScanPlugin()`으로 정규식 스캐너 대신 `@astrojs/compiler-rs`가 호이스팅한 `<script>`만 추출합니다. 덕분에 초기 스캔 누락으로 인한 뒤늦은 재최적화와 `504` 모듈 오류를 방지합니다.

## 4. 서버 전용 가상 모듈 격리와 applyToEnvironment 이중 방어

[Vite 플러그인 가상 모듈 활용법](/posts/vite-plugin-virtual-modules-in-depth/)에서 다뤘듯 가상 모듈은 파일 시스템 컨벤션을 물리 파일 없이 런타임에 주입합니다. 멀티 환경에서는 클라이언트 코드가 서버 전용 가상 모듈을 import하는 사고를 막아야 합니다. Astro는 이를 **플러그인 등록(`applyToEnvironment`)**과 **모듈 로드(`this.environment.name`)**의 이중 방어로 처리합니다.

먼저 `packages/astro/src/manifest/serialized.ts`의 내부 매니페스트(`virtual:astro:manifest`)는 `applyToEnvironment`로 `client` 환경 등록 자체를 막습니다.

```ts
// withastro/astro (astro@7.5.1): packages/astro/src/manifest/serialized.ts (핵심 발췌)
applyToEnvironment(environment) {
	return (
		environment.name === ASTRO_VITE_ENVIRONMENT_NAMES.astro ||
		environment.name === ASTRO_VITE_ENVIRONMENT_NAMES.ssr ||
		environment.name === ASTRO_VITE_ENVIRONMENT_NAMES.prerender
	);
}
```

반면 사용자가 직접 import하는 `astro:config/server`와 `astro:config/client`는 `packages/astro/src/manifest/virtual-module.ts`의 단일 플러그인에서 처리합니다.

```ts
// withastro/astro (astro@7.5.1): packages/astro/src/manifest/virtual-module.ts (핵심 발췌)
const VIRTUAL_SERVER_ID = 'astro:config/server';
const RESOLVED_VIRTUAL_SERVER_ID = '\0' + VIRTUAL_SERVER_ID;
const VIRTUAL_CLIENT_ID = 'astro:config/client';
const RESOLVED_VIRTUAL_CLIENT_ID = '\0' + VIRTUAL_CLIENT_ID;

export default function virtualModulePlugin({ settings }: { settings: AstroSettings }): Plugin {
	const config = settings.config;
	// clientConfigCode는 base, i18n, trailingSlash, serverIslandRoutePrefix,
	// site, compressHTML, build.format, image만 settings.config에서 직렬화해 인라인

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
				if (id === RESOLVED_VIRTUAL_CLIENT_ID) {
					return { code: clientConfigCode };
				}
				if (id === RESOLVED_VIRTUAL_SERVER_ID) {
					if (this.environment.name === ASTRO_VITE_ENVIRONMENT_NAMES.client) {
						throw new AstroError({
							...AstroErrorData.ServerOnlyModule,
							message: AstroErrorData.ServerOnlyModule.message(VIRTUAL_SERVER_ID),
						});
					}
					const code = `
import { manifest } from '${SERIALIZED_MANIFEST_ID}'
import { fromRoutingStrategy } from "astro/app";
// base, build, cacheDir, outDir, publicDir, srcDir, root 등을 재노출
`;
					return { code };
				}
			},
		},
	};
}
```

여기서 배울 핵심 원칙은 세 가지입니다.

1. **`this.environment.name` 기반 즉시 차단**: `astro:config/server`까지 `applyToEnvironment`로 숨기면 잘못된 클라이언트 import 시 모호한 미해석 오류가 납니다. 대신 `load` 훅에서 `client` 환경을 감지해 `AstroErrorData.ServerOnlyModule`로 정확한 원인을 즉시 알립니다.
2. **클라이언트 값 직접 인라인**: `astro:config/server`는 `virtual:astro:manifest`를 import해 `outDir`, `srcDir`, `build.server` 등 서버 경로를 노출합니다. 반면 `astro:config/client`는 `virtual:astro:manifest`를 import하면 서버 전용 가상 모듈(`virtual:astro:routes`, `virtual:astro:pages`)이 클라이언트 그래프에 걸리므로, 안전한 필드만 `settings.config`에서 직접 인라인합니다. `i18n`은 서버와 값이 일치하도록 `toRoutingStrategy` → `toFallbackType` → `fromRoutingStrategy` 왕복 변환을 동일하게 거칩니다.
3. **`\0` 접두사 규약**: `RESOLVED_VIRTUAL_*_ID`에 널 바이트를 붙여 다른 플러그인이 가상 ID를 실제 파일 경로로 오인하지 못하게 막습니다.

## 5. Vite 8 Rolldown 훅 필터로 플러그인 호출 비용 줄이기

위 코드에서 `resolveId`와 `load`는 일반 함수가 아니라 `{ filter, handler }` 객체 형태입니다. Vite 8의 Rust 기반 번들러인 **Rolldown**에 맞춘 훅 필터 패턴입니다.

기존 JS 플러그인에서는 가상 모듈이 두 개뿐이어도 프로젝트의 수천 개 파일마다 `resolveId(id)`와 `load(id)`가 호출되어 첫 줄의 `if`에서 `undefined`를 반환했습니다. Rust 번들러에서는 매번 Rust↔JS(N-API) 브리지를 건너 문자열을 직렬화해야 하므로 불필요한 훅 호출이 빌드 지연을 키웁니다.

`filter: { id: RegExp }`를 선언하면 Rolldown이 Rust 측에서 정규식을 평가해 일치하지 않는 모듈은 JS `handler` 호출 자체를 건너뜁니다.

```ts
resolveId: {
	filter: { id: new RegExp(`^(${VIRTUAL_SERVER_ID}|${VIRTUAL_CLIENT_ID})$`) },
	handler(id) {
		if (id === VIRTUAL_SERVER_ID) return RESOLVED_VIRTUAL_SERVER_ID;
		if (id === VIRTUAL_CLIENT_ID) return RESOLVED_VIRTUAL_CLIENT_ID;
	},
},
```

적용할 때는 두 가지를 지켜야 합니다. 첫째, 정규식에 `^...$` 앵커를 붙여 부분 일치를 막고, `load.filter.id`에는 `\0` 접두사가 포함된 resolved ID 패턴을 넣습니다. 둘째, `filter`는 Rust에서 정적으로 평가되므로 `this.environment.name` 같은 동적 검사는 넣을 수 없습니다. 따라서 환경 필터링은 `applyToEnvironment`, ID 필터링은 `filter: { id }`, 에러 진단은 `handler` 내부의 `this.environment.name`으로 3계층 분리하는 구성이 가장 깔끔합니다.

## 6. 가상 모듈과 .d.ts 타입 선언 자동 동기화 패턴

런타임 경계를 잘 세워도 TypeScript가 가상 모듈을 모르면 에디터에서 `TS2307` 오류가 발생하고 수동 `env.d.ts` 관리로 타입 드리프트가 쌓입니다. Astro는 `packages/astro/src/core/sync/index.ts`의 `syncInternal`에서 `settings.injectedTypes`를 모아 `.astro/types.d.ts`를 자동 생성하고 `src/env.d.ts`가 이를 참조하게 만듭니다.

사내 프레임워크도 가상 모듈 플러그인과 `.d.ts` 생성기를 한 쌍으로 묶는 편이 안전합니다.

```ts
// packages/framework/src/vite/virtual-config.ts
import { mkdir, writeFile } from 'node:fs/promises';
import path from 'node:path';
import type { Plugin } from 'vite';

const CLIENT_ID = 'company:config/client';
const SERVER_ID = 'company:config/server';

export async function syncVirtualConfigTypes(rootDir: string): Promise<void> {
	const dtsDir = path.join(rootDir, '.framework');
	await mkdir(dtsDir, { recursive: true });

	const content = `// Auto-generated by framework sync. Do not edit manually.
declare module '${CLIENT_ID}' {
	export const base: string;
	export const site: string | undefined;
}
declare module '${SERVER_ID}' {
	export const base: string;
	export const internalApiUrl: string;
}
`;
	await writeFile(path.join(dtsDir, 'types.d.ts'), content, 'utf-8');
}

export function companyConfigPlugin(
	rootDir: string,
	config: { base: string; site?: string; internalApiUrl: string },
): Plugin {
	return {
		name: 'company:virtual-config',
		async configResolved() {
			await syncVirtualConfigTypes(rootDir);
		},
		resolveId: {
			filter: { id: new RegExp(`^(${CLIENT_ID}|${SERVER_ID})$`) },
			handler(id) {
				return '\0' + id;
			},
		},
		load: {
			filter: { id: new RegExp(`^\0(${CLIENT_ID}|${SERVER_ID})$`) },
			handler(id) {
				if (id === '\0' + CLIENT_ID) {
					return `export const base = ${JSON.stringify(config.base)};\nexport const site = ${JSON.stringify(config.site)};`;
				}
				if (id === '\0' + SERVER_ID) {
					if (this.environment.name === 'client') {
						throw new Error(`[company:framework] "${SERVER_ID}"는 서버 전용 모듈입니다.`);
					}
					return `export const base = ${JSON.stringify(config.base)};\nexport const internalApiUrl = ${JSON.stringify(config.internalApiUrl)};`;
				}
			},
		},
	};
}
```

동기화는 `dev` 기동(및 설정 파일 감시), `build` 시작 직전, 그리고 CI 타입 검사용 독립 `framework sync` CLI 세 지점에 연결합니다. `.framework/`는 `.gitignore`로 제외하고 CI에서는 `framework sync && tsc --noEmit` 순서로 실행하면 됩니다.

## 7. 멀티 환경 설계 선택 기준과 운영 함정

멀티 환경 분리는 배포 타깃이 다양할 때 가치가 큽니다. 기존 단일 SSR 구조와 비교해 도입 여부를 판단해야 합니다.

| 비교 항목 | 단일 SSR 환경 (`ssrLoadModule`) | Vite Environment API 멀티 환경 |
| :--- | :--- | :--- |
| **로컬 엣지·워커 재현** | Node.js 시뮬레이션·폴리필 필요 | 타깃 런타임(`workerd` 등) 직접 연결 |
| **서버 전용 모듈 보호** | 런타임 오류·번들 사후 검사 의존 | `applyToEnvironment` + `this.environment.name` 즉시 차단 |
| **하이브리드 프리렌더링** | SSR 어댑터 분기와 충돌 가능 | `prerender` 빌드 환경으로 완전 격리 |
| **의존성 규칙 제어** | 전역 `ssr.noExternal` 집중 | `configEnvironment`에서 환경별 분리 |
| **유지보수 비용** | 낮음 (단일 그래프) | 중간 이상 (러너 생명주기·캐시 관리) |

**도입하지 말아야 하는 기준**: 서비스가 단일 Node.js 서버나 클라이언트 전용 SPA로만 배포되고 엣지 런타임이나 빌드 시점 프리렌더링 계획이 없다면 4개 환경을 직접 나눌 필요가 없습니다. 불필요한 멀티 환경은 플러그인 분기와 HMR 캐시 관리 비용만 늘립니다.

도입 시 자주 겪는 운영 함정은 네 가지입니다.

> 주의: Vite Environment API에서 커스텀 모듈 러너를 운영할 때 파일이 수정되면 표준 Vite `moduleGraph`만 무효화해서는 부족합니다. 각 환경 러너의 평가 캐시(`evaluatedModules`)도 함께 비워야 이전 라우트나 매니페스트가 남는 유령 캐시 버그를 막을 수 있습니다.
{: .prompt-warning }

1. **`moduleGraph`와 `evaluatedModules` 불일치**: 가상 모듈 갱신 시 영향받는 서버 환경(`ssr`, `astro`)의 그래프 노드와 러너 캐시를 함께 무효화해야 합니다.
2. **`prerender` 환경 누락**: `environment.name === 'ssr'`만 허용하면 `dev`와 동적 서버는 통과하지만 정적 빌드(`prerender`)에서 플러그인이 빠져 실패합니다.
3. **어댑터 `noExternal: true` 덮어쓰기**: `configEnvironment`에서 `_options.resolve?.noExternal !== true` 검사를 누락하면 엣지 워커의 전체 번들링이 깨집니다.
4. **클라이언트 `optimizeDeps.exclude` 누락**: 커스텀 가상 모듈 접두사(`company:*`)를 제외하지 않으면 Vite 사전 번들러가 `node_modules`에서 찾으려다 기동 오류를 냅니다.

사내 프레임워크 환경 계층을 설계할 때 아래 다섯 항목을 점검해 보시기 바랍니다.

- [ ] 배포 타깃(`client`, `ssr`, `prerender`)과 `dev` fallback(`astro`)을 상수·유니온 타입으로 중앙 정의했는가?
- [ ] `configEnvironment`에서 코어 `resolve.dedupe`를 지정하고 `noExternal === true` 어댑터 설정을 보호했는가?
- [ ] 내부 서버 가상 모듈은 `applyToEnvironment`, 사용자 대면 서버 모듈은 `this.environment.name === 'client'`로 차단하는가?
- [ ] 가상 모듈 훅에 Rolldown `filter: { id }`를 적용하고 클라이언트 `optimizeDeps.exclude`에 접두사를 등록했는가?
- [ ] `dev`, `build`, 독립 `sync` CLI에서 `.d.ts` 선언 파일을 자동 생성하는가?

### 참고 자료

{% linkpreview "https://github.com/withastro/astro/blob/astro%407.5.1/packages/astro/src/core/constants.ts" %}

{% linkpreview "https://github.com/withastro/astro/blob/astro%407.5.1/packages/astro/src/vite-plugin-environment/index.ts" %}

{% linkpreview "https://github.com/withastro/astro/blob/astro%407.5.1/packages/astro/src/manifest/virtual-module.ts" %}

{% linkpreview "https://vite.dev/guide/api-environment.html" %}
