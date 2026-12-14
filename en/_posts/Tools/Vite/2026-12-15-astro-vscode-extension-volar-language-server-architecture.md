---
title: "Inside the Astro VS Code extension and Volar language server"
description: "An analysis of withastro/language-tools covering astro-vscode, Volar virtual codes, VLQ source maps, ts-plugin, and astro check for framework IDE design."
date: 2026-12-15 12:00:00 +0900
tags: [vite, typescript, architecture, dx, frontend]
alt_url: /posts/astro-vscode-extension-volar-language-server-architecture/
mermaid: true
---

> A single `.astro` file combines TypeScript frontmatter, HTML markup, scoped `<style>` blocks, and client `<script>` tags. Using `withastro/language-tools` source code, I trace how `astro-vscode`, Volar.js virtual codes, bidirectional source-map offsets, `@astrojs/ts-plugin`, and `astro check` work together—and what that cost means for internal web frameworks.

> This post references `withastro/language-tools` (`astro-vscode@2.15.5`, `@astrojs/language-server@2.15.5`, `@astrojs/ts-plugin@1.10.5`, `@astrojs/check@0.9.5`, `@astrojs/yaml2ts@0.2.2`) inspected in December 2026.
{: .prompt-info }

## 1. Why a framework VS Code extension is more than syntax highlighting

When an internal web framework team proposes a custom template syntax or custom HTML directives, a common assumption is that shipping a TextMate grammar for VS Code will cover most of the developer experience. In practice, syntax coloring is the smallest slice of what developers expect inside an editor. They expect TypeScript variables declared in frontmatter to autocomplete inside markup expressions, `<style lang="scss">` blocks to validate CSS properties, plain `.ts` files importing a `.astro` component to type-check props immediately, and CI type checks to report the exact same errors shown in the editor.

In [Astro Content Layer, Container API, and framework pitfalls](/en/posts/astro-content-layer-container-api-and-pitfalls/), I noted that sustaining an LSP and IDE ecosystem for a custom DSL costs far more than writing the initial parser. Opening `withastro/language-tools` shows the concrete shape of that investment. What users install as a single VS Code extension is actually **a coordinated five-package architecture**:

- **`astro-vscode` (`2.15.5`)**: A thin client running inside the VS Code extension host. It registers static contributions (TextMate grammars, snippets, commands), boots the LSP client, and injects the TypeScript server plugin.
- **`@astrojs/language-server` (`2.15.5`)**: A Volar.js-powered language server that splits each `.astro` file into a tree of virtual codes and orchestrates HTML, CSS, TypeScript, Emmet, Prettier, and YAML services.
- **`@astrojs/ts-plugin` (`1.10.5`)**: A TypeScript Language Service Plugin injected into VS Code's built-in `tsserver` so `.ts` and `.tsx` files can resolve `.astro` imports with full type safety.
- **`@astrojs/check` (`0.9.5`)**: The CLI type checker (`astro check`) that reuses `@astrojs/language-server`'s diagnostic engine so CI failures match VS Code squiggles.
- **`@astrojs/yaml2ts` (`0.2.2`)**: A converter that turns YAML frontmatter inside Markdown, MDX, and Markdoc (`md`, `mdx`, `mdoc`) files into TypeScript for schema-aware completions and type checking inside IDE Content Intellisense and `ts-plugin`.

Tracing how these five packages divide responsibilities clarifies both how modern editor tooling works under the hood and where an internal platform team should draw its own boundary.

## 2. The astro-vscode client and static VS Code contributions

A VS Code extension splits its work between a declarative manifest (`packages/vscode/package.json`) and an activation entry point (`packages/vscode/src/client.ts`). Before any language server process starts, `package.json` registers static capabilities under `contributes`:

- **`languages` and `grammars`**: Maps `.astro` files to the `astro` language ID and supplies TextMate regex grammars (`syntaxes/`) so syntax colors appear instantaneously before LSP startup completes.
- **`snippets`, `commands`, `menus`, `breakpoints`, and `configuration`**: Declares editor snippets, reload commands, debugger breakpoint eligibility, and workspace settings such as `astro.language-server.runtime` and `astro.content-intellisense`.
- **`typescriptServerPlugins`**: Registers `{ "name": "astro-ts-plugin-bundle", "enableForWorkspaceTypeScriptVersions": true }`, instructing VS Code's built-in TypeScript extension to load Astro's plugin even when a repository selects its workspace TypeScript version.

Once activated, `packages/vscode/src/client.ts` spawns the language server over Node IPC and wires workspace configuration into `initializationOptions`:

```ts
// withastro/language-tools: packages/vscode/src/client.ts (excerpt)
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
  // ... starts LanguageClient and activates @volar/vscode helpers ...
}
```

Three practical implementation details stand out in `client.ts`:

1. **Resolving the workspace TypeScript SDK (`getTsdk`)**: Instead of hardcoding a bundled TypeScript compiler inside the extension, the client resolves the workspace's `typescript/lib` path and sends it via `initializationOptions.typescript.tsdk`. That prevents version skew between `tsconfig.json` and editor type checking.
2. **Conditional `documentSelector` registration**: By default, the client subscribes only to `astro` documents. When `astro.content-intellisense` is enabled, it dynamically extends the selector to `markdown`, `mdx`, and `markdoc` files.
3. **Reusing `@volar/vscode` UX helpers**: Features such as auto-closing tags (`activateAutoInsertion`), file reference lookup (`activateFindFileReferences`), project reload commands (`activateReloadProjects`), and status-bar indicators (`activateTsConfigStatusItem`, `activateTsVersionStatusItem`) come directly from `@volar/vscode` rather than custom boilerplate.

```mermaid
flowchart TD
    A["VS Code Editor (.astro, .ts, .md)"] --> B["astro-vscode Client (client.ts)"]
    B -->|"IPC (LSP)"| C["@astrojs/language-server (Volar.js)"]
    B -->|"typescriptServerPlugins"| D["VS Code tsserver + @astrojs/ts-plugin"]
    C --> E["Virtual Code Split (TSX, HTML, CSS, JS)"]
    E --> F["Embedded Services (TS, HTML, CSS, Prettier)"]
```

## 3. Virtual code splitting in Volar.js: extracting TSX, HTML, CSS, and JS

Neither `tsc` nor standard HTML/CSS language servers understand `.astro` syntax natively. Astro's language server solves this with **Volar.js `VirtualCode` trees**, decomposing one `.astro` file in memory into standard-language virtual documents that existing language services already know how to analyze.

`packages/language-server/src/core/index.ts` defines `AstroVirtualCode` and `getAstroLanguagePlugin()` to build that tree:

```ts
// withastro/language-tools: packages/language-server/src/core/index.ts (excerpt)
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

Whenever a developer opens or edits a `.astro` file, `AstroVirtualCode` constructs three distinct embedded code layers:

1. **`tsx.virtualCode` (`astro2tsx`)**: Calls `@astrojs/compiler` in TSX mode to transform the frontmatter and template expressions into valid `.tsx`. `getAstroLanguagePlugin().typescript.getServiceScript()` exposes this virtual file to TypeScript as `extension: '.tsx'` with `scriptKind: ts.ScriptKind.TSX`.
2. **`htmlVirtualCode` (`parseHTML`)**: Parses only the template region starting after `frontmatter.position.end.offset` when frontmatter is closed. Skipping the frontmatter ensures TypeScript generics like `<T>` are never misread as HTML tags.
3. **`extractStylesheets` and `extractScriptTags`**: Extracts `<style>` blocks (CSS/SCSS/Less) and inline `<script>` tags as children of `htmlVirtualCode`. Script blocks are exposed via `getExtraServiceScripts()` as separate `.mjs` or `.mts` scripts (`fileName + '.' + code.id`), keeping browser `<script>` scope cleanly isolated from server frontmatter scope during type checking.

To supply built-in globals without forcing manual `tsconfig.json` edits, `addAstroTypes()` wraps `ts.LanguageServiceHost.getScriptFileNames` and injects `./env.d.ts` and `./astro-jsx.d.ts` from the workspace's installed `astro` package. Alongside Astro's own plugin, `core/svelte.ts` and `core/vue.ts` register cross-framework metadata so importing Svelte or Vue components inside `.astro` files preserves prop types.

## 4. VLQ source maps and bidirectional offset mapping

Splitting a `.astro` file into virtual TSX, HTML, CSS, and JS files solves only half the problem. Every diagnostic, hover tooltip, completion list, and go-to-definition jump must translate coordinates accurately in both directions. If TypeScript reports `Type 'number' is not assignable to type 'string'` at line 48, column 12 of the generated `.tsx` virtual code, VS Code must draw the squiggle at line 19, column 8 of the original `.astro` file. Conversely, pressing `Ctrl+Space` at line 19 in `.astro` must map forward to line 48 in `.tsx` before querying TypeScript.

`withastro/language-tools` builds these bidirectional mappings through two mechanisms:

- **Compiler VLQ source maps (`astro2tsx`)**: Decodes the VLQ source map emitted by `@astrojs/compiler` using `@jridgewell/sourcemap-codec` into Volar `CodeMapping` entries.
- **Chunked string assembly (`buildMappings.ts`)**: Uses `muggle-string` `Segment<T>[]` tuples that attach source offsets and capability flags to each generated text chunk, then converts the array into Volar `Mapping<T>[]` in a single pass:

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

Volar's per-segment `data` flags (`verification`, `completion`, `semantic`, `navigation`, `structure`, `format`) give fine-grained control over generated glue code. Synthetic wrapper lines inserted solely to help TypeScript infer component types can disable `verification` so users never see confusing diagnostics on code they did not write.

For internal framework teams considering a custom syntax, offset mapping is where most long-term bugs live. Multibyte characters, CRLF line endings, and half-typed unclosed tags must all degrade gracefully without shifting error squiggles onto the wrong lines.

## 5. Embedded language services and why @astrojs/ts-plugin is separate

With virtual codes and offset mappings in place, `packages/language-server/src/languageServerPlugin.ts` composes standard Volar services with Astro-specific plugins:

- **Embedded Volar services**: `volar-service-html`, `volar-service-css`, `volar-service-typescript`, `volar-service-emmet`, `volar-service-prettier`, `volar-service-yaml`, and `volar-service-typescript-twoslash-queries`.
- **Astro-specific plugins (`src/plugins/`)**: `astro.ts` for Astro diagnostics and directives, `html.ts` + `html-data.ts` for custom attributes (`client:*`, `class:list`, `define:vars`, `set:html`, `transition:*`), `typescript/` + `typescript-addons/` for component auto-imports and prop hints, and `yaml.ts`.

For formatting, `languageServerPlugin.ts` dynamically resolves `prettier` and `prettier-plugin-astro` from the user's workspace folders. If either package is missing, it sends a one-time LSP `ShowMessageNotification` warning explaining what to install instead of failing silently.

One question comes up immediately: **if `@astrojs/language-server` already runs TypeScript, why does `withastro/language-tools` ship a separate `@astrojs/ts-plugin` package?**

The answer is VS Code's process boundary. `@astrojs/language-server` handles `.astro` files, while VS Code's built-in TypeScript extension (`tsserver`) owns `.ts` and `.tsx` files. When a developer writes `import Card from './Card.astro'` inside a `.ts` file, stock `tsserver` does not understand `.astro` and reports `Cannot find module './Card.astro'`.

`packages/ts-plugin/src/index.ts` closes that gap inside `tsserver`:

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

Because `astro-vscode` registers this bundle under `typescriptServerPlugins`, `tsserver` transforms imported `.astro` files (and `.astro/collections/collections.json` frontmatter metadata) into virtual TypeScript modules on the fly. That enables cross-file `Go to Definition` and `F2` symbol renames from `.ts` straight into `.astro` components.

## 6. Aligning IDE and CI diagnostics with @astrojs/check and @astrojs/yaml2ts

Few things erode developer trust faster than seeing zero errors in VS Code while CI fails on type checks—or the reverse. `withastro/language-tools` avoids that split by having `@astrojs/check` delegate directly to `packages/language-server/src/check.ts` instead of maintaining a second type-checking implementation.

Inside `check.ts`, `AstroCheck` passes the exact same `getAstroLanguagePlugin()`, `addAstroTypes()`, `createAstroService()`, and `createTypeScriptServices()` into `@volar/kit`'s `createTypeScriptChecker`. It also draws a pragmatic boundary around other UI frameworks:

```ts
// withastro/language-tools: packages/language-server/src/check.ts (excerpt)
let files = (fileNames !== undefined ? fileNames : this.linter.getRootFileNames()).filter(
  (file) => {
    // Delegate internal .vue and .svelte diagnostics to vue-tsc and svelte-check
    return !file.endsWith('.vue') && !file.endsWith('.svelte');
  },
);
```

`.astro` files still type-check their imports from `.vue` and `.svelte`, while internal diagnostics inside Vue and Svelte files stay with `vue-tsc` and `svelte-check`. Notice that `check.ts` registers only `getAstroLanguagePlugin()`, `getSvelteLanguagePlugin()`, `getVueLanguagePlugin()`, `createAstroService()`, and `createTypeScriptServices()`—it deliberately keeps CLI type checking focused on `.astro` and TypeScript diagnostics rather than pulling in every editor-only feature.

**`@astrojs/yaml2ts`**, by contrast, plugs into the editor Content Intellisense pipeline inside `packages/language-server/src/core/frontmatterHolders.ts` and `packages/ts-plugin/src/frontmatter.ts`. When a developer enables `astro.content-intellisense` and opens a Markdown, MDX, or Markdoc (`md`, `mdx`, `mdoc`) document, `@astrojs/yaml2ts` converts the top YAML frontmatter block into a virtual TypeScript object and pairs it with `.astro/collections/collections.json`. That gives authors schema-aware autocomplete, hover documentation, and type errors on frontmatter keys directly inside VS Code, while keeping the `astro check` CLI fast and narrowly scoped.

Separating these two concerns is another practical lesson for internal platform teams: your CI checker and your LSP server should share the core component language plugin (`AstroVirtualCode` + `addAstroTypes`) so build-breaking type errors never diverge, while editor-only conveniences—such as Markdown frontmatter autocomplete, Emmet expansion, or Prettier formatting—remain optional plugins layered on top of the language server.

## 7. Choosing the right IDE tooling tier for an internal framework

Mapping Astro's five-package stack onto an internal web framework team makes the cost-benefit trade-off concrete.

| IDE tooling tier | Required components | Best fit for internal frameworks | Maintenance cost |
| :--- | :--- | :--- | :--- |
| **Tier 1: Standard TSX/JSX + generated `.d.ts`** | Framework CLI emitting `.d.ts` (see [Vite environments and virtual modules](/en/posts/astro-vite-environment-api-and-virtual-modules/)) | Standard React/Vue syntax needing typed routes, env schemas, and virtual modules | **Very low** (no custom VS Code extension) |
| **Tier 2: Lightweight VS Code extension + `ts-plugin`** | `snippets`, `commands`, `typescriptServerPlugins` | Standard TSX/JSX plus custom file extensions or virtual module navigation inside `tsserver` | **Moderate** (track TypeScript major upgrades) |
| **Tier 3: Full Volar.js LSP + CLI checker** | `vscode` + `language-server` + `ts-plugin` + `check` + source maps | Custom single-file component (SFC) syntax like `.astro`, `.vue`, or `.svelte` | **Very high** (requires dedicated language-tooling engineers) |

> Warning: If your internal framework stays on standard TSX/JSX, you almost never need a custom Volar language server. The moment you introduce a custom SFC grammar or proprietary HTML directive syntax, a TextMate file is never enough—you inherit the full five-piece stack (`vscode` client, Volar LSP, bidirectional source maps, `ts-plugin`, and a shared CLI checker). Budget that staffing cost before approving any custom syntax.
{: .prompt-warning }

Before building IDE tooling for an internal web framework, run through these five checks:

- [ ] Can generated `.d.ts` files (Tier 1) cover 80% of your autocomplete and type-safety needs without maintaining a VS Code extension?
- [ ] If `.ts`/`.tsx` files import custom extensions, have you budgeted for a `typescriptServerPlugins` (`ts-plugin`) integration?
- [ ] If you are proposing a custom SFC syntax, do you have dedicated engineers to maintain virtual code splitting and bidirectional source-map offsets?
- [ ] Will your CLI type checker share the exact same diagnostic core (`@volar/kit` + `check.ts` pattern) as your IDE extension?
- [ ] Does your extension resolve the workspace's installed `typescript` SDK (`getTsdk`) and `prettier` package dynamically rather than hardcoding bundled versions?

### References

{% linkpreview "https://github.com/withastro/language-tools" %}

{% linkpreview "https://github.com/withastro/language-tools/blob/main/packages/vscode/src/client.ts" %}

{% linkpreview "https://github.com/withastro/language-tools/blob/main/packages/language-server/src/core/index.ts" %}

{% linkpreview "https://volarjs.dev/" %}
