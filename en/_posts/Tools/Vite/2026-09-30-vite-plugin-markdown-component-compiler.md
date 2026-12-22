---
title: "Compiling Markdown into browser modules with Vite"
description: "Build a Vite transform plugin that exposes Markdown front matter and HTML as a typed module, then verify hot updates and production output."
date: 2026-09-30 12:00:00 +0900
tags: [vite, vite-plugin, build-tools]
alt_url: /posts/vite-plugin-markdown-component-compiler/
mermaid: true
---

> Fetching `.md` files at runtime and parsing them in every browser adds unnecessary client work to documentation pages and release notes. Instead, I built a small Vite `transform` plugin that compiles Markdown files into typed ES modules—exporting parsed front matter, HTML, a vanilla renderer, and HMR hooks—while keeping security and parser trade-offs explicit.

---

## 1. Comparing Markdown compilation strategies in Vite

My goal was to import a Markdown file from application code the same way I import any TypeScript module, letting Vite track it in the module graph and bundle it for production:

```typescript
// Module imports used by the frontend
import GuideDoc, { frontmatter, html } from './docs/architecture.md';
```

Vite doesn't compile `.md` files out of the box. Before writing a custom plugin, compare three common ways to bring Markdown into a Vite-based project:

| Dimension | Custom Vite `.md` plugin | MDX (`@mdx-js/rollup`) | Astro Content Layer |
| :--- | :--- | :--- | :--- |
| **Interactive components in docs** | Static HTML string + simple renderer | Embed JSX/React/Vue components directly inside Markdown | Selective hydration via Islands architecture |
| **Schema & collection tooling** | Hand-rolled parser and `.d.ts` contract | Composable `remark`/`rehype` plugin chain | Built-in Zod schemas and multi-source loaders |
| **Setup footprint** | Minimal; drops straight into an existing SPA | Moderate; requires JSX runtime and AST plugins | Framework-level choice suited to content-heavy sites |
| **Best suited for** | A handful of static guides, legal pages, or changelogs in a Vite SPA | Interactive design-system docs and component playgrounds | Large blogs or documentation portals with hundreds of pages |

### When not to use a custom Vite Markdown plugin

A hand-written transform plugin is quick to add to an existing SPA, but it's the wrong fit in three common cases:

- **Authors need interactive components inside Markdown**: If pages embed live tabs, charts, or interactive demos inside prose, reach for MDX (`@mdx-js/rollup`) rather than bolting JSX compilation onto a custom string plugin.
- **You manage hundreds of content entries with schema validation**: Maintaining custom front-matter validation, incremental caching, and static routing by hand doesn't scale well. A content-focused architecture like [Astro's Content Layer](/en/posts/astro-content-layer-container-api-and-pitfalls/) handles that workload out of the box.
- **Content comes from users or a CMS at runtime**: A Vite build plugin only transforms files present on disk at build time. User-submitted Markdown must be parsed and sanitized at runtime on the server or client.

---

## 2. How the `transform` hook turns Markdown into an ES module

Vite's `transform(code, id)` hook intercepts every file passing through the module graph and lets a plugin return replacement JavaScript source.

```mermaid
flowchart TD
    RawFile["Request .md file (/docs/architecture.md)"] --> FilterId{"id.endsWith('.md')?"}
    FilterId -->|"No"| PassThrough["Pass through to next plugin"]
    FilterId -->|"Yes"| Parse["Extract front matter and parse Markdown"]
    Parse --> Codegen["Emit ES module (frontmatter, html, render)"]
    Codegen --> Client["Render in client and handle HMR"]
```

The hot path rejects non-Markdown IDs immediately with `return null` so unrelated TypeScript and CSS modules pay zero overhead. For matching `.md` files, the plugin splits the leading `--- ... ---` front matter block, turns the body into HTML, and returns an ES module exporting `frontmatter`, `html`, a default `render` helper, and an `import.meta.hot.accept` block.

Pay close attention to Vite's query-parameter convention on `id`: imports like `./docs/architecture.md?raw` or `?url` carry suffixes that Vite's built-in loaders handle. Checking `id.endsWith('.md')` ensures your plugin only compiles plain Markdown imports and leaves `?raw` and `?url` requests alone.

Setting `enforce: 'pre'` on the plugin is equally important. It instructs Vite to run this `transform` hook before built-in JavaScript and Rollup transforms see the file; otherwise the bundler attempts to parse raw Markdown headings as JavaScript syntax and fails immediately. Returning `map: null` is fine when the generated output is a small module of JSON-serialized metadata and HTML strings, though you should generate real source maps if you later extend the compiler to emit executable JSX components whose stack traces need original line numbers.

---

## 3. Implementing and typing the Markdown compiler plugin

To keep the code-generation mechanics easy to trace, the example below embeds a minimal parser with zero external dependencies. In production, swap the internals of `parseMarkdown` to `gray-matter` plus `markdown-it` or `marked` without changing the generated ES module contract.

### 3.1 Writing `vite-plugin-markdown-compiler`

```typescript
// plugins/vite-plugin-markdown-compiler.ts
import type { Plugin } from 'vite';

export interface MarkdownPluginOptions {
  sanitize?: boolean;
}

export function markdownCompilerPlugin(options: MarkdownPluginOptions = {}): Plugin {
  // Helpers for front matter and basic Markdown
  const parseMarkdown = (rawContent: string) => {
    let frontmatter: Record<string, any> = {};
    let content = rawContent;

    // Match the front matter delimiters
    const fmRegex = /^---\r?\n([\s\S]*?)\r?\n---\r?\n/;
    const fmMatch = rawContent.match(fmRegex);

    if (fmMatch) {
      const rawFm = fmMatch[1];
      content = rawContent.slice(fmMatch[0].length);

      // Parse simple YAML key-value pairs
      rawFm.split('\n').forEach((line) => {
        const colonIdx = line.indexOf(':');
        if (colonIdx !== -1) {
          const key = line.slice(0, colonIdx).trim();
          let val: any = line.slice(colonIdx + 1).trim();
          // Read quoted values and numbers
          if (val.startsWith('"') && val.endsWith('"')) val = val.slice(1, -1);
          else if (!isNaN(Number(val))) val = Number(val);
          frontmatter[key] = val;
        }
      });
    }

    // Render common Markdown syntax as HTML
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

    // 1. Source transform hook
    transform(code: string, id: string) {
      if (!id.endsWith('.md')) {
        return null;
      }

      const { frontmatter, html } = parseMarkdown(code);

      // Generate ES module exports
      const compiledModule = `
        export const frontmatter = ${JSON.stringify(frontmatter)};
        export const html = ${JSON.stringify(html)};

        // Export a renderer for vanilla JavaScript
        export default function render(container) {
          if (typeof container === 'string') {
            container = document.querySelector(container);
          }
          if (container) {
            container.innerHTML = html;
          }
          return { frontmatter, html };
        }

        // Mark the module as HMR self-accepting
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
        map: null, // Add a source map when needed
      };
    },

    // 2. Hot update hook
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

### 3.2 Adding TypeScript ambient declarations (`src/markdown.d.ts`)

Because TypeScript doesn't know what a `.md` import exports, declare an ambient module definition and verify it is included in `tsconfig.json`.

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

## 4. Verifying HMR updates and production chunk output

Register the plugin in `vite.config.ts`, create a sample Markdown document, and import it from `src/main.ts`.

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
title: "Plugin architecture"
author: "Namju Kim"
tags: 5
---

# System architecture
These notes describe how **Vite plugins** fit into the build pipeline.
```

```typescript
// src/main.ts
import renderDoc, { frontmatter } from './docs/architecture.md';

console.log('Document Metadata:', frontmatter);
renderDoc('#app');
```

### 4.1 Checking development HMR updates

Run `npm run dev` and edit `docs/architecture.md` while the page is open.

![Vite hot update after an imported Markdown file changes](/assets/images/2026-09-30/vite-markdown-plugin-dev-hmr.png)
_Figure 1. Vite dev server detecting a `.md` edit and recompiling the module in 4.2 ms._

In the captured run, Vite recompiled the Markdown module in roughly 4.2 ms without triggering a full page reload. Keep in mind that emitting the custom `markdown-content-updated` event only notifies the browser; your consumer code still needs a listener (or framework HMR hook) that re-invokes the updated `render` function to patch the DOM while preserving surrounding client state.

### 4.2 Checking production bundle output

Run `npm run build` and inspect how Rollup packages the compiled Markdown module.

![Production output inspected after compiling Markdown](/assets/images/2026-09-30/vite-markdown-plugin-build-bundle.png)
_Figure 2. Production build emitting the compiled Markdown module into a dedicated JavaScript chunk._

In the production output, the compiled document lands in a separate JavaScript chunk (`dist/assets/markdown-architecture-*.js`). Using named exports (`frontmatter`, `html`) makes it easier for Rollup to tree-shake unused fields, and switching to dynamic `import('./docs/architecture.md')` splits large documentation pages on demand instead of pulling them into the main entry chunk.

---

## 5. Security boundaries and production extensions

Turning Markdown into raw HTML and assigning it to the DOM introduces clear security and parsing boundaries that must be enforced before shipping to production.

> **Security and parser pitfalls**:
> 1. **XSS through `innerHTML`**: Assigning compiled HTML via `container.innerHTML = html` is safe only for trusted, version-controlled documents. If Markdown ever comes from external contributors or unreviewed sources, sanitize it at build time with `rehype-sanitize` or in the browser with `DOMPurify` so raw `<script>` tags, inline event handlers, and `javascript:` links cannot execute.
> 2. **Regex parser limitations**: The inline regex helper above is intentionally minimal for teaching the plugin lifecycle; it does not handle fenced code blocks, nested lists, tables, or multi-line YAML arrays. Replace it with `gray-matter` plus `markdown-it` or `marked` for real documentation.
> 3. **Preserve Vite query imports (`?raw`, `?url`)**: Never strip query strings blindly before checking `.md`—matching `id.split('?')[0].endsWith('.md')` would hijack Vite's built-in `?raw` and `?url` loaders and break callers that expect raw source text.
{: .prompt-warning }

Once you swap in a real Markdown parser, you can extend the compiled module without changing how consumers import it:

- **Build-time syntax highlighting**: Integrate Shiki or PrismJS inside `transform` so highlighted code blocks ship as static HTML with zero client-side highlighting cost.
- **Generated heading anchors and `toc` export**: Collect `h2` and `h3` headings during parsing and emit `export const toc = [...]` so documentation sidebars stay in sync with the document automatically.

---

## 6. Pre-deployment checklist and summary

A Vite `transform` plugin gives a small or medium SPA typed Markdown imports, fast HMR, and Rollup tree-shaking without introducing a separate documentation framework. Before using this pattern in production, verify these four checks:

- [ ] Enforce HTML sanitization (`rehype-sanitize` or `DOMPurify`) unless every Markdown file is strictly trusted and source-controlled.
- [ ] Replace the minimal regex helper with `gray-matter` and a CommonMark-compliant parser (`markdown-it` or `marked`) before publishing complex docs.
- [ ] Verify that Vite query imports such as `import raw from './doc.md?raw'` still bypass the custom compiler cleanly.
- [ ] Test both HMR DOM updates in `vite dev` and chunk splitting in `vite build` to confirm documentation loads only where needed.

{% linkpreview "https://vite.dev/guide/api-plugin.html" %}

{% linkpreview "https://mdxjs.com/" %}
