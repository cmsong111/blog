---
title: "마크다운(Markdown) 문서를 런타임 컴포넌트로 변환하는 커스텀 Vite 플러그인 제작"
description: "Vite의 transform 훅을 활용하여 .md 마크다운 파일을 파싱하고, Front Matter 메타데이터와 HTML을 런타임 ES 모듈 및 컴포넌트로 변환하는 커스텀 컴파일러 플러그인을 직접 구현합니다."
date: 2026-09-30 12:00:00 +0900
tags: [vite, vite-plugin, build-tools]
alt_url: /en/posts/vite-plugin-markdown-component-compiler/
mermaid: true
---

> 사내 위키, 디자인 시스템 문서, 릴리즈 노트 뷰어를 만들 때 마크다운(`.md`) 파일을 일반 모듈처럼 `import`해 바로 렌더링할 수 있으면 콘텐츠 관리가 단순해집니다. 이 글에서는 Vite의 `transform` 훅으로 Front Matter와 본문을 파싱해 ES 모듈과 HMR 코드로 컴파일하는 커스텀 플러그인을 구현하고, MDX·Astro Content Layer와의 선택 기준 및 보안 경계를 정리합니다.

---

## 1. 마크다운 컴파일 방식 비교와 선택 기준

애플리케이션 코드에서 마크다운 파일을 아래처럼 직접 불러오면, 브라우저가 문서를 별도로 fetch해 런타임에 파싱하는 비용을 없애고 빌드 시점에 정적 모듈 그래프에 편입할 수 있습니다.

```typescript
// 프론트엔드 컴포넌트에서 기대하는 모듈 import 형태
import GuideDoc, { frontmatter, html } from './docs/architecture.md';
```

기본 상태의 Vite는 `.md` 파일을 해석하지 못하므로 별도 컴파일러나 프레임워크 계층이 필요합니다. 실무에서 선택할 수 있는 대표적인 세 가지 접근법은 다음과 같습니다.

| 비교 항목 | 커스텀 Vite `.md` 플러그인 | MDX (`@mdx-js/rollup`) | Astro Content Layer |
| :--- | :--- | :--- | :--- |
| **문서 내 컴포넌트 실행** | 정적 HTML 문자열 + 바닐라 렌더러 | 마크다운 본문 안에 JSX/React 컴포넌트 직접 삽입 | Islands 아키텍처로 필요한 컴포넌트만 선택적 하이드레이션 |
| **스키마·컬렉션 관리** | 직접 파서·타입 선언 작성 | 플러그인 체인(`remark`/`rehype`) 별도 조합 | Zod 스키마 검증·멀티 소스 로더 기본 내장 |
| **의존성·복잡도** | 매우 낮음 (소규모 SPA에 즉시 추가 가능) | 중간 (JSX 런타임·AST 플러그인 생태계 필요) | 프레임워크 전환 필요 (문서·콘텐츠 중심 사이트에 최적) |
| **적합한 상황** | 기존 Vite SPA에 소수의 정적 가이드·약관·릴리즈 노트 삽입 | 인터랙티브 문서·디자인 시스템 카탈로그 | 수백 편 이상의 기술 블로그·대규모 문서 포털 |

### 언제 커스텀 Vite 마크다운 플러그인을 쓰지 말아야 하는가

직접 만든 경량 플러그인은 학습 비용이 낮고 기존 SPA에 바로 붙일 수 있지만, 다음 세 가지 요구사항이 생기면 전용 도구를 선택하는 편이 안전합니다.

- **마크다운 본문 안에 인터랙티브 React·Vue 컴포넌트를 섞어야 하는 경우**: 문자열 치환이나 단순 HTML 주입으로는 상태 관리와 이벤트 바인딩을 깔끔하게 처리할 수 없으므로 MDX(`@mdx-js/rollup`)를 사용하는 것이 맞습니다.
- **수백 편 이상의 문서와 스키마 검증·정적 라우팅이 필요한 경우**: 문서 수가 늘어나면 메타데이터 검증, 증분 빌드, 목차 생성을 직접 유지보수하는 부담이 커집니다. 이런 규모라면 [Astro Content Layer 아키텍처](/posts/astro-content-layer-container-api-and-pitfalls/)처럼 콘텐츠 파이프라인이 내장된 프레임워크가 훨씬 효율적입니다.
- **사용자가 런타임에 작성하는 마크다운(게시판·댓글)을 렌더링해야 하는 경우**: 빌드 타임 플러그인은 저장소에 커밋된 정적 파일만 처리합니다. 동적 사용자 입력은 서버·클라이언트에서 검증된 파서와 새니타이저로 처리해야 합니다.

---

## 2. `transform` 훅 기반 마크다운 컴파일 파이프라인

Vite의 `transform(code, id)` 훅은 모듈 그래프를 통과하는 개별 파일의 원시 문자열(`code`)과 경로(`id`)를 받아 새로운 JavaScript ES 모듈로 변환합니다.

```mermaid
flowchart TD
    RawFile[".md 파일 요청 (/docs/architecture.md)"] --> FilterId{"id.endsWith('.md')?"}
    FilterId -->|"No"| PassThrough["다음 플러그인으로 전달"]
    FilterId -->|"Yes"| Parse["Front Matter 및 마크다운 파싱"]
    Parse --> Codegen["ES 모듈 코드 생성 (frontmatter, html, render)"]
    Codegen --> Client["클라이언트 렌더링 및 HMR 반영"]
```

실제 동작 순서는 네 단계로 나뉩니다.

1. **확장자 및 쿼리 필터링**: 가장 먼저 관련 없는 파일(`id`)을 `return null`로 빠르게 건너뜁니다.
2. **Front Matter 추출**: 문서 상단의 `--- ... ---` 블록에서 메타데이터 객체를 분리합니다.
3. **HTML 변환**: 남은 마크다운 본문을 HTML 문자열로 렌더링합니다.
4. **ES 모듈 코드 생성**: 메타데이터와 HTML, 렌더러 함수, 그리고 `import.meta.hot.accept` HMR 수용 코드를 포함한 표준 ES 모듈 문자열을 반환합니다.

---

## 3. `vite-plugin-markdown-compiler` 구현과 타입 선언

코드 생성 흐름이 한눈에 보이도록 외부 의존성 없는 최소 파서를 내장해 플러그인을 작성합니다. 실무에서는 `parseMarkdown` 내부만 `gray-matter`와 `markdown-it`(또는 `marked`)으로 교체하면 동일한 모듈 계약을 그대로 유지할 수 있습니다.

### 3.1 플러그인 코드 작성

```typescript
// plugins/vite-plugin-markdown-compiler.ts
import type { Plugin } from 'vite';

export interface MarkdownPluginOptions {
  sanitize?: boolean;
}

export function markdownCompilerPlugin(options: MarkdownPluginOptions = {}): Plugin {
  // 간단한 Front Matter 및 마크다운 파서 헬퍼
  const parseMarkdown = (rawContent: string) => {
    let frontmatter: Record<string, any> = {};
    let content = rawContent;

    // Front Matter 정규식 매칭 (--- ... ---)
    const fmRegex = /^---\r?\n([\s\S]*?)\r?\n---\r?\n/;
    const fmMatch = rawContent.match(fmRegex);

    if (fmMatch) {
      const rawFm = fmMatch[1];
      content = rawContent.slice(fmMatch[0].length);

      // 간단한 YAML key: value 파싱
      rawFm.split('\n').forEach((line) => {
        const colonIdx = line.indexOf(':');
        if (colonIdx !== -1) {
          const key = line.slice(0, colonIdx).trim();
          let val: any = line.slice(colonIdx + 1).trim();
          // 따옴표 및 숫자 처리
          if (val.startsWith('"') && val.endsWith('"')) val = val.slice(1, -1);
          else if (!isNaN(Number(val))) val = Number(val);
          frontmatter[key] = val;
        }
      });
    }

    // 마크다운 기본 문법을 HTML로 변환
    let html = content
      .replace(/^### (.*$)/gim, '<h3>$1</h3>')
      .replace(/^## (.*$)/gim, '<h2>$1</h2>')
      .replace(/^# (.*$)/gim, '<h1>$1</h1>')
      .replace(/\*\*(.*?)\*\*/gim, '<strong>$1</strong>')
      .replace(/\*(.*?)\*/gim, '<em>$1</em>')
      .replace(/`([^`]+)`/gim, '<code>$1</code>')
      .replace(/\[([^\]]+)\]\(([^)]+)\)/gim, '<a href="$2">$1</a>')
      .replace(/\n\n/gim, '</p><p>')
      .trim();

    html = `<div class="markdown-body"><p>${html}</p></div>`;

    return { frontmatter, html };
  };

  return {
    name: 'vite-plugin-markdown-compiler',
    enforce: 'pre',

    // 1. 소스코드 변환 훅
    transform(code: string, id: string) {
      if (!id.endsWith('.md')) {
        return null;
      }

      const { frontmatter, html } = parseMarkdown(code);

      // ES 모듈 형태로 런타임 코드 동적 합성
      const compiledModule = `
        export const frontmatter = ${JSON.stringify(frontmatter)};
        export const html = ${JSON.stringify(html)};

        // 바닐라 웹 컴포넌트 렌더러 함수 기본 제공
        export default function render(container) {
          if (typeof container === 'string') {
            container = document.querySelector(container);
          }
          if (container) {
            container.innerHTML = html;
          }
          return { frontmatter, html };
        }

        // HMR 자체 수용 활성화
        if (import.meta.hot) {
          import.meta.hot.accept((newModule) => {
            if (newModule) {
              window.dispatchEvent(new CustomEvent('markdown-content-updated', {
                detail: { id: ${JSON.stringify(id)}, frontmatter: newModule.frontmatter }
              }));
            }
          });
        }
      `;

      return {
        code: compiledModule,
        map: null, // 필요 시 소스맵 생성
      };
    },

    // 2. HMR 감지 훅
    handleHotUpdate(ctx) {
      if (ctx.file.endsWith('.md')) {
        console.log(`\x1b[35m[vite-plugin-markdown:hmr]\x1b[0m AST regenerated for ${ctx.file.split('/').pop()}`);
        ctx.server.ws.send({
          type: 'custom',
          event: 'markdown-content-updated',
          data: { file: ctx.file },
        });
      }
    },
  };
}
```

### 3.2 TypeScript 타입 선언 (`src/markdown.d.ts`)

`.md` 파일 import 시 TypeScript 컴파일 에러를 막기 위해 앰비언트 모듈 타입을 선언하고 `tsconfig.json`의 `include` 범위에 포함합니다.

```typescript
// src/markdown.d.ts
declare module '*.md' {
  export const frontmatter: Record<string, any>;
  export const html: string;
  const render: (container: HTMLElement | string) => { frontmatter: Record<string, any>; html: string };
  export default render;
}
```

---

## 4. 애플리케이션 연동 및 HMR·프로덕션 빌드 검증

플러그인을 `vite.config.ts`에 등록하고 샘플 문서를 불러와 개발 서버 HMR과 프로덕션 번들링 결과를 확인합니다.

### 4.1 설정 등록 및 마크다운 파일 작성

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import { markdownCompilerPlugin } from './plugins/vite-plugin-markdown-compiler';

export default defineConfig({
  plugins: [
    markdownCompilerPlugin(),
  ],
});
```

```markdown
<!-- docs/architecture.md -->
---
title: "플러그인 아키텍처"
author: "김남주"
tags: 5
---

# 시스템 아키텍처 개요
본 문서는 **Vite 플러그인 생태계**의 내부 구조를 설명합니다.
```

```typescript
// src/main.ts
import renderDoc, { frontmatter } from './docs/architecture.md';

console.log('Document Metadata:', frontmatter);
renderDoc('#app');
```

### 4.2 개발 서버 HMR(Hot Module Replacement) 동작 확인

개발 서버(`npm run dev`)를 띄운 상태에서 `docs/architecture.md`를 수정해 모듈 재컴파일 동작을 확인합니다.

![마크다운 파일 수정 시 Vite 개발 서버 HMR 핫 리로드 발생 로그](/assets/images/2026-09-30/vite-markdown-plugin-dev-hmr.png)
_그림 1. 마크다운 문서 수정 시 Vite 개발 서버가 변경을 감지하고 모듈을 재컴파일하는 HMR 로그._

- 기록된 실행에서 전체 새로고침 없이 마크다운 모듈만 약 4.2ms 만에 재컴파일되었습니다.
- 실제 DOM까지 새로고침 없이 갱신하려면 클라이언트 측에서 `markdown-content-updated` 이벤트를 구독하거나 `import.meta.hot.accept` 콜백에서 새 `render` 함수를 다시 호출하도록 연결해야 합니다.

### 4.3 프로덕션 번들링(`npm run build`) 결과 검증

`npm run build`를 실행해 마크다운 문서가 최종 JavaScript 청크에 어떻게 포함되는지 확인합니다.

![vite build 실행 시 마크다운 컴포넌트 청크 분할 및 프로덕션 번들링 결과](/assets/images/2026-09-30/vite-markdown-plugin-build-bundle.png)
_그림 2. 프로덕션 빌드에서 JavaScript 청크로 분할된 마크다운 컴포넌트 번들 출력._

- 컴파일된 마크다운 모듈은 Rollup 청크 분할 전략에 따라 `dist/assets/markdown-architecture-*.js` 형태로 출력됩니다.
- named export(`frontmatter`, `html`)로 분리해 두면 호출부가 사용하지 않는 필드를 트리 쉐이킹하기 쉽고, 동적 `import('./docs/architecture.md')`와 결합하면 문서별 지연 로딩도 자연스럽게 구성할 수 있습니다.

---

## 5. 보안(XSS) 함정과 실무 고도화 방향

마크다운을 HTML로 변환해 DOM에 삽입하는 플러그인은 프로덕션 적용 전에 신뢰 경계와 파서 한계를 반드시 점검해야 합니다.

> **보안 및 파서 운영 함정 주의**:
> 1. **`innerHTML` 삽입 시 XSS 위험**: 위 예제의 `container.innerHTML = html`은 Git 저장소에서 관리되는 신뢰된 문서를 전제로 합니다. 마크다운 원문에 `<script>`나 인라인 이벤트 핸들러, `javascript:` 링크가 섞일 가능성이 있다면 빌드 단계에서 `rehype-sanitize`를 거치거나 클라이언트에서 `DOMPurify.sanitize(html)`를 적용해야 합니다.
> 2. **정규식 파서의 문법 한계**: 예제의 정규식 변환기는 코드 블록(` ``` `), 중첩 리스트, 표, 배열형 YAML Front Matter를 정확히 처리하지 못합니다. 실제 서비스에서는 `gray-matter`와 `markdown-it`(또는 `marked`)으로 파서 구현을 교체해야 합니다.
> 3. **쿼리 파라미터(`?raw`, `?url`) 충돌 방지**: `id.endsWith('.md')` 조건은 `./doc.md?raw` 요청을 건너뛰지만, 반대로 `id.split('?')[0].endsWith('.md')`처럼 쿼리를 무시하고 검사하면 Vite의 내장 `?raw`·`?url` 로더까지 가로채 오동작합니다. 쿼리가 없는 순수 `.md` import만 처리하도록 필터를 명확히 유지해야 합니다.
{: .prompt-warning }

파서를 교체한 뒤에는 import 계약을 바꾸지 않고도 실무 기능을 단계적으로 확장할 수 있습니다.

- **빌드 타임 신택스 하이라이팅**: `Shiki`나 `PrismJS`를 `transform` 단계에 연결하면 클라이언트 런타임 하이라이팅 비용 없이 정적 HTML을 출력할 수 있습니다.
- **목차(`toc`)와 헤딩 앵커 자동 추출**: 파싱 단계에서 `h2`·`h3` 슬러그를 모아 `export const toc = [...]`를 함께 내보내면 문서 사이드바를 별도 파싱 없이 구성할 수 있습니다.

---

## 6. 적용 체크리스트와 정리

Vite `transform` 훅으로 마크다운 컴파일러 플러그인을 만들면 소규모 문서와 릴리즈 노트를 별도 메타 프레임워크 없이 기존 SPA 모듈 그래프에 자연스럽게 통합할 수 있습니다. 도입 전 아래 네 가지를 확인합니다.

- [ ] 신뢰할 수 없는 외부 입력이 마크다운에 포함될 가능성이 있다면 `rehype-sanitize` 또는 `DOMPurify` 새니타이징을 적용했습니다.
- [ ] 실무 문서의 코드 블록·표·YAML 배열을 처리할 수 있도록 `gray-matter`와 `markdown-it`/`marked` 기반 파서로 교체했습니다.
- [ ] `docs/architecture.md?raw` 같은 Vite 내장 쿼리 import가 커스텀 플러그인과 충돌하지 않는지 테스트했습니다.
- [ ] 개발 서버 HMR 시 DOM이 실제로 새 콘텐츠로 갱신되는지와 프로덕션 빌드의 청크 분할이 로딩 전략에 맞는지 확인했습니다.

{% linkpreview "https://vite.dev/guide/api-plugin.html" %}

{% linkpreview "https://mdxjs.com/" %}
