---
title: "Astro VS Code 확장 프로그램과 Volar 기반 언어 서버 아키텍처 해부"
description: "withastro/language-tools의 astro-vscode, Volar 가상 코드, buildMappings, ts-plugin, astro-check 소스를 분석해 프레임워크 IDE 확장의 동작 원리와 사내 도입 기준을 정리합니다."
date: 2026-12-15 12:00:00 +0900
tags: [vite, typescript, architecture, dx, frontend]
alt_url: /en/posts/astro-vscode-extension-volar-language-server-architecture/
mermaid: true
---

> `.astro` 파일 하나 안에는 TypeScript 프론트매터, HTML 마크업, `<style>` CSS, `<script>` 클라이언트 코드가 동시에 공존합니다. `withastro/language-tools`의 실제 소스를 바탕으로 `astro-vscode` 확장이 Volar.js 가상 코드 분해, 소스맵 역매핑, `ts-plugin`, `astro check` CLI를 어떻게 엮어 IDE 경험을 완성하는지 해부합니다.

> 본 문서는 2026년 12월 기준 `withastro/language-tools` 저장소(`astro-vscode@2.15.5`, `@astrojs/language-server@2.15.5`, `@astrojs/ts-plugin@1.10.5`, `@astrojs/check@0.9.5`, `@astrojs/yaml2ts@0.2.2`)의 실제 소스를 바탕으로 작성했습니다.
{: .prompt-info }

## 1. 프레임워크 VS Code 확장이 단순 문법 하이라이팅이 아닌 이유

사내 웹 개발 프레임워크를 설계하면서 전용 템플릿 문법이나 커스텀 지시어를 고민할 때, 많은 팀이 "VS Code 확장 프로그램으로 문법 색칠(TextMate)만 입히면 충분하지 않을까"라고 가볍게 생각합니다. 하지만 실제 개발자가 IDE에서 기대하는 경험은 색칠에서 끝나지 않습니다. 프론트매터에서 선언한 TypeScript 변수를 HTML 표현식 안에서 자동완성하고, `<style lang="scss">` 안에서 CSS 속성 검사를 받으며, 일반 `.ts` 파일에서 `.astro` 컴포넌트를 `import`했을 때 Props 타입 오류를 즉시 확인하고, CI 파이프라인에서 IDE와 똑같은 타입 검사 결과를 얻어야 합니다.

[Astro Content Layer와 Container API 분리 및 사내 프레임워크 도입 함정](/posts/astro-content-layer-container-api-and-pitfalls/)에서 독자 템플릿 DSL을 만들 때 LSP·IDE 유지보수 비용이 초기 파서 구현의 수십 배에 달한다고 경고한 이유가 바로 여기에 있습니다. `withastro/language-tools` 저장소를 열어보면, 우리가 VS Code 마켓플레이스에서 클릭 한 번으로 설치하는 Astro 확장은 단일 스크립트가 아니라 **서로 다른 책임을 맡은 5개 패키지의 연합 아키텍처**로 동작합니다.

- **`astro-vscode` (`2.15.5`)**: VS Code 호스트 프로세스 안에서 실행되는 얇은 클라이언트 확장입니다. TextMate 문법, 스니펫, 명령어를 등록하고 LSP 클라이언트와 `tsserver` 플러그인을 연결합니다.
- **`@astrojs/language-server` (`2.15.5`)**: Volar.js 기반의 Language Server입니다. `.astro` 파일을 가상 코드(Virtual Code) 트리로 쪼개고 HTML·CSS·TypeScript·Emmet·Prettier·YAML 언어 서비스를 오케스트레이션합니다.
- **`@astrojs/ts-plugin` (`1.10.5`)**: VS Code 내장 TypeScript 서버(`tsserver`)에 주입되는 플러그인입니다. `.ts`/`.tsx` 파일에서 `.astro` 컴포넌트를 `import`할 때 타입 해석을 담당합니다.
- **`@astrojs/check` (`0.9.5`)**: `@astrojs/language-server`의 진단 엔진을 CLI로 감싼 타입 체커(`astro check`)입니다. IDE 빨간 줄과 CI 빌드 실패 기준을 하나로 통일합니다.
- **`@astrojs/yaml2ts` (`0.2.2`)**: Markdown·MDX·Markdoc(`md`, `mdx`, `mdoc`) 파일의 YAML 프론트매터를 TypeScript 코드로 변환해, IDE의 `astro.content-intellisense` 기능과 `ts-plugin`에서 콘텐츠 컬렉션 프론트매터의 자동완성과 타입 검사를 지원합니다.

이 5개 패키지가 어떤 경계로 통신하고 어떤 문제를 분담하는지 실제 코드를 따라가 보면, 현대 웹 프레임워크가 IDE 생태계를 지탱하기 위해 얼마나 정교한 파이프라인을 유지해야 하는지 명확히 보입니다.

## 2. astro-vscode 클라이언트와 정적 기여 지점

VS Code 확장의 진입점은 선언적 매니페스트(`packages/vscode/package.json`)와 활성화 코드(`packages/vscode/src/client.ts`) 두 축으로 나뉩니다. 먼저 `package.json`의 `contributes` 필드를 보면 확장 클라이언트가 서버를 띄우기도 전에 VS Code에 등록하는 정적 자산이 무엇인지 드러납니다.

- **`languages`와 `grammars`**: `.astro` 확장자를 언어 ID `astro`로 등록하고, TextMate 정규식 문법 파일(`syntaxes/`)로 구문 강조를 제공합니다. 이 단계는 LSP가 아직 기동되기 전에도 즉시 화면에 색을 입히는 역할을 합니다.
- **`snippets`, `commands`, `menus`, `breakpoints`, `configuration`**: 코드 스니펫, 프로젝트 리로드 명령어, 디버거 브레이크포인트 허용, `astro.language-server.runtime`이나 `astro.content-intellisense` 같은 워크스페이스 설정 스키마를 선언합니다.
- **`typescriptServerPlugins`**: `{ "name": "astro-ts-plugin-bundle", "enableForWorkspaceTypeScriptVersions": true }` 항목을 통해 VS Code 기본 TypeScript 서버가 워크스페이스 TypeScript 버전을 쓸 때도 Astro 타입 플러그인을 자동 로드하게 만듭니다.

확장이 활성화되면 `packages/vscode/src/client.ts`의 `activate()`가 실행되어 실제 언어 서버 프로세스를 IPC 채널로 띄웁니다.

```ts
// withastro/language-tools: packages/vscode/src/client.ts (핵심 발췌)
export async function activate(context: vscode.ExtensionContext): Promise<LabsInfo> {
  const lsPath = await getConfiguredServerPath(context.workspaceState);
  const serverModule = lsPath
    ? require.resolve(lsPath)
    : vscode.Uri.joinPath(context.extensionUri, 'dist/node/server.js').fsPath;

  const serverOptions: lsp.ServerOptions = {
    run: { module: serverModule, transport: lsp.TransportKind.ipc, options: { execArgv: [] } },
    debug: {
      module: serverModule,
      transport: lsp.TransportKind.ipc,
      options: { execArgv: ['--nolazy', '--inspect=' + Math.floor(Math.random() * 20000 + 10000)] },
    },
  };

  const hasContentIntellisense = vscode.workspace
    .getConfiguration('astro')
    .get('content-intellisense');

  const initializationOptions = {
    typescript: { tsdk: (await getTsdk(context))!.tsdk },
    contentIntellisense: hasContentIntellisense,
    disableAutoImportCache:
      vscode.workspace.getConfiguration('astro').get('auto-import-cache.enabled') === false,
  } satisfies InitOptions;

  const clientOptions = {
    documentSelector: [
      { language: 'astro' },
      ...(hasContentIntellisense
        ? [{ language: 'markdown' }, { language: 'mdx' }, { language: 'markdoc' }]
        : []),
    ],
    initializationOptions,
  };
  // ... LanguageClient 생성 및 @volar/vscode 보조 기능 활성화 ...
}
```

이 짧은 코드에서 주목할 실무 디테일이 세 가지 있습니다.

1. **`getTsdk(context)`로 워크스페이스 TypeScript SDK 동기화**: 확장에 번들된 임의의 TypeScript가 아니라 사용자가 프로젝트에 설치한 `typescript/lib` 경로를 `initializationOptions.typescript.tsdk`로 언어 서버에 넘깁니다. 프로젝트의 `tsconfig.json`과 언어 서버의 타입 해석 버전이 어긋나는 문제를 원천 차단합니다.
2. **조건부 `documentSelector` 확장**: 기본은 `{ language: 'astro' }`만 감시하지만, 사용자가 `astro.content-intellisense` 옵션을 켜면 `markdown`, `mdx`, `markdoc` 파일까지 LSP 클라이언트 구독 대상에 동적으로 추가합니다.
3. **`@volar/vscode` 표준 유틸리티 재사용**: `activateAutoInsertion`(태그 자동 닫기), `activateFindFileReferences`, `activateReloadProjects`, `activateTsConfigStatusItem`, `activateTsVersionStatusItem`처럼 IDE 상태 표시줄과 공통 명령을 직접 구현하지 않고 Volar 생태계 헬퍼로 조립합니다.

```mermaid
flowchart TD
    A["VS Code 편집기 (.astro · .ts · .md)"] --> B["astro-vscode 클라이언트 (client.ts)"]
    B -->|"IPC (LSP)"| C["@astrojs/language-server (Volar.js)"]
    B -->|"typescriptServerPlugins"| D["VS Code tsserver + @astrojs/ts-plugin"]
    C --> E["가상 코드 분해 (TSX · HTML · CSS · JS)"]
    E --> F["임베디드 서비스 (TS · HTML · CSS · Prettier)"]
```

## 3. Volar.js 기반 가상 코드 분해: .astro에서 TSX·HTML·CSS·JS 추출하기

`.astro` 파일은 표준 TypeScript 컴파일러(`tsc`)도, 표준 HTML/CSS 언어 서버도 그대로 읽을 수 없습니다. Astro 언어 서버의 핵심 해법은 **Volar.js의 `VirtualCode` 추상화**를 사용해 `.astro` 파일 하나를 메모리 안에서 여러 표준 언어의 가상 파일 트리로 분해하는 것입니다.

`packages/language-server/src/core/index.ts`의 `AstroVirtualCode`와 `getAstroLanguagePlugin()`을 보면 그 분해 과정이 매우 투명하게 드러납니다.

```ts
// withastro/language-tools: packages/language-server/src/core/index.ts (핵심 발췌)
export class AstroVirtualCode implements VirtualCode {
  id = 'root';
  languageId = 'astro';
  mappings!: CodeMapping[];
  embeddedCodes!: VirtualCode[];

  constructor(
    public fileName: string,
    public snapshot: ts.IScriptSnapshot,
  ) {
    const text = this.snapshot.getText(0, this.snapshot.getLength());
    const tsx = astro2tsx(text, this.fileName);
    const astroMetadata = getAstroMetadata(this.fileName, text);

    const { htmlDocument, virtualCode: htmlVirtualCode } = parseHTML(
      this.snapshot,
      astroMetadata.frontmatter.status === 'closed'
        ? astroMetadata.frontmatter.position.end.offset
        : 0,
    );

    this.htmlDocument = htmlDocument;
    htmlVirtualCode.embeddedCodes = [
      ...extractStylesheets(tsx.ranges.styles),
      ...extractScriptTags(tsx.ranges.scripts),
    ];

    this.astroMeta = { ...astroMetadata, tsxRanges: tsx.ranges };
    this.compilerDiagnostics = [...tsx.diagnostics, ...astroMetadata.diagnostics];
    this.embeddedCodes = [htmlVirtualCode, tsx.virtualCode];
  }
}
```

파일 하나가 열릴 때마다 메모리 안에 만들어지는 가상 코드 트리의 구조는 다음과 같습니다.

1. **`tsx.virtualCode` (`astro2tsx`)**: `@astrojs/compiler`의 TSX 변환 모드를 호출해 `.astro` 프론트매터와 템플릿 표현식을 유효한 `.tsx` 코드로 변환합니다. `getAstroLanguagePlugin()`의 `typescript.getServiceScript()`가 이 가상 코드를 `extension: '.tsx'`, `scriptKind: ts.ScriptKind.TSX`로 TypeScript 서비스에 노출합니다.
2. **`htmlVirtualCode` (`parseHTML`)**: 프론트매터가 닫힌 오프셋(`frontmatter.position.end.offset`) 이후의 템플릿 영역만 HTML 가상 문서로 분리합니다. 프론트매터 안의 제네릭 문법(`<T>`)을 HTML 태그로 오인하지 않도록 오프셋을 정확히 건너뜁니다.
3. **`extractStylesheets` & `extractScriptTags`**: HTML 가상 코드의 자식으로 `<style>` 블록(CSS/SCSS/Less)과 `<script>` 블록(`.mjs`/`.mts`)을 다시 추출합니다. 특히 `<script>` 태그는 `getExtraServiceScripts()`를 통해 `fileName + '.' + code.id` 형태의 독립된 JS/TS 스크립트로 TypeScript 엔진에 등록되어, 프론트매터 서버 스코프와 브라우저 `<script>` 스코프가 섞이지 않고 각자 타입 검사를 받습니다.

여기에 `addAstroTypes()` 함수가 `ts.LanguageServiceHost`의 `getScriptFileNames`를 데코레이팅해 프로젝트에 설치된 `astro` 패키지의 `./env.d.ts`와 `./astro-jsx.d.ts`를 자동으로 타입 프로그램에 주입합니다. 덕분에 사용자가 `tsconfig.json`에 수동으로 타입 경로를 적지 않아도 `Astro.props`나 `client:load` 같은 내장 타입이 즉시 인식됩니다. 또한 `core/svelte.ts`와 `core/vue.ts` 플러그인이 함께 등록되어 `.astro` 파일 안에서 Svelte·Vue 컴포넌트를 import할 때도 Props 타입 추론이 끊어지지 않습니다.

## 4. 소스맵(VLQ)과 양방향 오프셋 역매핑 원리

가상 코드로 분해해 타입 검사와 자동완성을 돌리는 것만으로는 절반밖에 해결되지 않습니다. 진짜 까다로운 문제는 **좌표 변환**입니다. 예를 들어 `astro2tsx`가 변환한 가상 `.tsx` 파일의 48번째 줄 12번째 칸에서 `Type 'number' is not assignable to type 'string'` 에러가 발생했다면, VS Code는 이 에러를 원본 `.astro` 파일의 19번째 줄 8번째 칸에 빨간 밑줄로 그려야 합니다. 반대로 사용자가 `.astro` 파일의 19번째 줄에서 `Ctrl+Space`를 누르면 언어 서버는 이 커서 위치를 가상 `.tsx`의 48번째 줄로 정방향 매핑해 TypeScript 서비스에 질의해야 합니다.

`withastro/language-tools`는 이 양방향 매핑을 두 가지 방식으로 구축합니다.

- **컴파일러 변환 결과(`astro2tsx`)**: `@astrojs/compiler`가 생성한 VLQ 인코딩 소스맵을 `@jridgewell/sourcemap-codec`으로 디코딩해 Volar의 `CodeMapping` 배열로 변환합니다.
- **문자열 조립 기반 가상 코드(`buildMappings.ts`)**: `muggle-string`의 `Segment<T>[]` 배열로 코드를 조합할 때 각 조각이 원본의 어느 오프셋에서 왔는지 메타데이터를 함께 들고 다니다가, `buildMappings()`가 이를 한 번에 Volar `Mapping<T>[]`로 변환합니다.

```ts
// withastro/language-tools: packages/language-server/src/buildMappings.ts
import type { Mapping } from '@volar/language-core';
import type { Segment } from 'muggle-string';

export function buildMappings<T>(chunks: Segment<T>[]) {
  let length = 0;
  const mappings: Mapping<T>[] = [];
  for (const segment of chunks) {
    if (typeof segment === 'string') {
      length += segment.length;
    } else {
      mappings.push({
        sourceOffsets: [segment[2]],
        generatedOffsets: [length],
        lengths: [segment[0].length],
        data: segment[3]!,
      });
      length += segment[0].length;
    }
  }
  return mappings;
}
```

특히 Volar 매핑의 `data` 객체(`CodeInformation`)가 강력합니다. `AstroVirtualCode`에서 보듯 매핑 구간마다 `verification`(진단), `completion`(자동완성), `semantic`(시맨틱 하이라이팅), `navigation`(정의 이동), `structure`(아웃라인), `format`(포매팅) 플래그를 개별적으로 켜고 끌 수 있습니다. 예를 들어 컴파일러가 타입 추론을 돕기 위해 몰래 끼워 넣은 보조 래퍼 코드에는 `verification: false`를 걸어, 사용자가 작성하지도 않은 생성 코드 때문에 엉뚱한 타입 에러가 뜨는 현상을 막습니다.

사내 프레임워크에서 독자 문법을 도입할 때 가장 많은 버그가 쏟아지는 곳이 바로 이 오프셋 매핑입니다. 멀티바이트 문자(한글 주석), CRLF 줄바꿈, 닫히지 않은 불완전한 태그를 타이핑하는 도중에도 매핑이 어긋나지 않아야 자동완성과 에러 밑줄이 엉뚱한 위치에 찍히지 않습니다.

## 5. 임베디드 언어 서비스 조합과 @astrojs/ts-plugin이 따로 필요한 이유

가상 코드 트리와 양방향 매핑이 준비되면 `@astrojs/language-server`는 `languageServerPlugin.ts`에서 여러 표준 언어 서비스를 플러그인 파이프라인으로 조립합니다.

- **표준 임베디드 서비스**: `volar-service-html`, `volar-service-css`, `volar-service-typescript`, `volar-service-emmet`, `volar-service-prettier`, `volar-service-yaml`, `volar-service-typescript-twoslash-queries`
- **Astro 전용 플러그인(`src/plugins/`)**: `astro.ts`(Astro 전용 진단·지시어), `html.ts` + `html-data.ts`(`client:*`, `class:list`, `define:vars`, `set:html`, `transition:*` 같은 커스텀 HTML 속성 자동완성), `typescript/` 및 `typescript-addons/`(Astro 컴포넌트 자동 import·Props 보강), `yaml.ts`

여기서 흥미로운 디테일 하나가 포매팅(`volar-service-prettier`) 처리 방식입니다. `languageServerPlugin.ts`는 워크스페이스 폴더에서 사용자가 설치한 `prettier`와 `prettier-plugin-astro`를 동적으로 찾아 로드하고, 둘 중 하나라도 누락되었을 때는 조용히 실패하는 대신 LSP `ShowMessageNotification`으로 명확한 설치 안내 경고를 한 번만 띄웁니다.

그렇다면 질문이 하나 남습니다. **이미 `@astrojs/language-server`가 TypeScript 서비스까지 돌리고 있는데, 왜 별도의 `@astrojs/ts-plugin` 패키지가 필요할까요?**

이유는 VS Code의 프로세스 경계 때문입니다. 사용자가 `.astro` 파일을 편집할 때는 `astro-vscode`가 띄운 `@astrojs/language-server`가 요청을 받습니다. 하지만 사용자가 **일반 `.ts`나 `.tsx` 파일**을 열면 그 파일의 소유권은 VS Code에 내장된 공식 TypeScript 확장(`tsserver`)에게 있습니다. 이 상태에서 `.ts` 파일에 `import Card from './Card.astro'`를 적으면 기본 `tsserver`는 `.astro` 확장자를 모르기 때문에 `Cannot find module './Card.astro'` 오류를 뱉습니다.

이를 해결하는 것이 `packages/ts-plugin/src/index.ts`입니다.

```ts
// withastro/language-tools: packages/ts-plugin/src/index.ts
import type { LanguagePlugin } from '@volar/language-core';
import { createLanguageServicePlugin } from '@volar/typescript/lib/quickstart/createLanguageServicePlugin.js';
import type { CollectionConfig } from './frontmatter.js';
import { getFrontmatterLanguagePlugin } from './frontmatter.js';
import { getLanguagePlugin } from './language.js';

export = createLanguageServicePlugin((ts, info) => {
  let collectionConfig = undefined;

  try {
    const currentDir = info.project.getCurrentDirectory();
    const fileContent = ts.sys.readFile(currentDir + '/.astro/collections/collections.json');
    if (fileContent) {
      collectionConfig = {
        folder: currentDir,
        config: JSON.parse(fileContent) as CollectionConfig['config'],
      };
    }
  } catch (err) {
    if (err && (err as any).code !== 'ENOENT') console.error(err);
  }

  let languagePlugins: LanguagePlugin<string>[] = [getLanguagePlugin()];
  if (collectionConfig) {
    languagePlugins.push(getFrontmatterLanguagePlugin([collectionConfig]));
  }

  return { languagePlugins };
});
```

`astro-vscode`가 `package.json`의 `typescriptServerPlugins`로 이 플러그인을 등록해 두면, `tsserver` 프로세스 내부에서 `@volar/typescript`의 `createLanguageServicePlugin`이 `.astro` 파일과 `.astro/collections/collections.json` 기반 프론트매터를 즉석에서 가상 TypeScript 모듈로 변환해 줍니다. 덕분에 `.ts` 파일에서 `.astro` 컴포넌트로 `Go to Definition`을 누르거나 Props 이름을 `F2`로 일괄 리네이밍하는 작업이 자연스럽게 이어집니다.

## 6. IDE와 CI 진단을 일치시키는 @astrojs/check와 @astrojs/yaml2ts

프레임워크 생태계에서 개발자가 가장 불신하는 상황은 **"VS Code에서는 에러가 없는데 CI 빌드에서 타입 에러가 터지거나, 반대로 CI는 통과했는데 IDE에 빨간 줄이 가득한 상태"**입니다. `withastro/language-tools`는 `@astrojs/check`가 독립된 타입 체커를 새로 구현하지 않고, **`@astrojs/language-server`가 노출하는 `check.ts`를 그대로 호출**하게 설계해 이 괴리를 없앴습니다.

`packages/language-server/src/check.ts`의 `AstroCheck` 클래스를 보면 `@volar/kit`의 `createTypeScriptChecker`에 IDE 언어 서버와 완전히 동일한 `getAstroLanguagePlugin()`, `addAstroTypes()`, `createAstroService()`, `createTypeScriptServices()`를 그대로 꽂아 넣습니다. 여기에 한 가지 현실적인 경계 설정도 눈에 띕니다.

```ts
// withastro/language-tools: packages/language-server/src/check.ts (핵심 발췌)
let files = (fileNames !== undefined ? fileNames : this.linter.getRootFileNames()).filter(
  (file) => {
    // Svelte와 Vue 파일은 각자의 공식 도구(vue-tsc, svelte-check)가 더 정확하므로
    // astro check의 진단 대상에서 명시적으로 제외
    return !file.endsWith('.vue') && !file.endsWith('.svelte');
  },
);
```

`.astro` 파일이 `.vue`나 `.svelte`를 import할 때 타입 참조는 유지하되, `.vue`/`.svelte` 파일 자체의 내부 진단은 각 생태계의 전문 체커(`vue-tsc`, `svelte-check`)에 위임하는 책임 분리입니다.

한편 **`@astrojs/yaml2ts`**는 `check.ts` CLI 파이프라인이 아니라, IDE의 Content Intellisense 경로인 `packages/language-server/src/core/frontmatterHolders.ts`와 `packages/ts-plugin/src/frontmatter.ts`에 연결되어 동작합니다. 사용자가 `astro.content-intellisense`를 켜고 Markdown·MDX·Markdoc(`md`, `mdx`, `mdoc`) 파일을 편집할 때, 상단 YAML 프론트매터를 `@astrojs/yaml2ts`가 가상 TypeScript 객체로 변환해 `.astro/collections/collections.json` 스키마와 대조함으로써 프론트매터 필드 자동완성과 타입 검사를 제공합니다. 즉, `astro check`는 `.astro` 및 TypeScript 진단을 IDE와 통일하는 역할을 맡고, `@astrojs/yaml2ts`는 편집기 안의 콘텐츠 프론트매터 DX를 전담하는 구조로 책임이 나뉘어 있습니다.

## 7. 사내 웹 프레임워크를 위한 IDE 도구 선택 기준과 체크리스트

지금까지 해부한 5개 패키지 구조를 사내 웹 프레임워크 팀 관점으로 옮겨 보면, **"우리 사내 프레임워크에 정말 VS Code 확장 프로그램과 LSP가 필요한가?"**에 대한 명확한 투자 기준이 나옵니다.

| IDE 지원 수준 | 필요한 구성 요소 | 적합한 사내 프레임워크 | 유지보수 비용 |
| :--- | :--- | :--- | :--- |
| **1단계: 표준 TSX/JSX + `.d.ts` 자동 생성** | 프레임워크 CLI의 `.d.ts` 생성([가상 모듈 설계](/posts/astro-vite-environment-api-and-virtual-modules/) 참조) | 표준 React/Vue 문법을 쓰고 가상 모듈·라우트 타입만 제공하면 될 때 | **매우 낮음** (별도 VS Code 확장 불필요) |
| **2단계: 경량 VS Code 확장 + `ts-plugin`** | `snippets`, `commands`, `typescriptServerPlugins` | 표준 TSX/JSX 위에서 커스텀 파일 확장자나 사내 가상 모듈의 정의 이동·자동완성을 보강할 때 | **보통** (TypeScript 메이저 업그레이드 추적 필요) |
| **3단계: Volar.js 기반 풀스택 LSP + CLI 체커** | `vscode` + `language-server` + `ts-plugin` + `check` + 소스맵 | Astro·Vue·Svelte처럼 **독자 단일 파일 컴포넌트(SFC) 문법**을 직접 정의했을 때 | **매우 높음** (전담 언어 도구 엔지니어 필수) |

> 주의: 사내 프레임워크가 표준 TSX/JSX 문법을 유지한다면 Volar 기반 커스텀 언어 서버를 직접 구축할 이유가 거의 없습니다. 반대로 사내 전용 SFC 문법이나 커스텀 HTML 지시어 문법을 도입하는 순간, TextMate 문법 파일 하나로는 끝나지 않고 **`astro-vscode` + Volar LSP + VLQ 소스맵 + `ts-plugin` + CLI 체커의 5종 세트 전체를 떠안게 된다**는 점을 기획 단계에서 반드시 비용으로 계산해야 합니다.
{: .prompt-warning }

사내 웹 프레임워크의 IDE 개발자 경험(DX)을 설계할 때 아래 5가지를 점검해 보시기 바랍니다.

- [ ] 사내 프레임워크의 자동완성과 타입 검사가 별도 VS Code 확장 없이 `.d.ts` 자동 생성(1단계)만으로 80% 이상 해결되는지 먼저 검토했는가?
- [ ] `.ts`/`.tsx` 파일에서 사내 커스텀 확장자 모듈을 import해야 한다면 `typescriptServerPlugins`(`ts-plugin`) 연동을 설계에 포함했는가?
- [ ] 독자 템플릿 문법을 도입할 경우 가상 코드 분해(HTML/CSS/JS/TS)와 양방향 소스맵 오프셋 매핑을 유지보수할 전담 인력이 있는가?
- [ ] IDE 진단과 CI 타입 검사가 어긋나지 않도록 `@volar/kit` 기반 `check.ts` 패턴처럼 단일 진단 코어를 공유할 계획이 있는가?
- [ ] 확장을 배포할 때 워크스페이스에 설치된 `typescript` SDK(`getTsdk`)와 `prettier` 버전을 존중하도록 동적 해석 경로를 두었는가?

### 참고 자료

{% linkpreview "https://github.com/withastro/language-tools" %}

{% linkpreview "https://github.com/withastro/language-tools/blob/main/packages/vscode/src/client.ts" %}

{% linkpreview "https://github.com/withastro/language-tools/blob/main/packages/language-server/src/core/index.ts" %}

{% linkpreview "https://volarjs.dev/" %}
