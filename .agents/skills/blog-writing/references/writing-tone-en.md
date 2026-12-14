# English Persona & Technical Writing Guide (`writing-tone-en.md`)

Write English posts for **Namju's Commit Log (`https://namju.kim/en/`)** as direct engineering notes. Open with the reader's problem and carry the same evidence, conditions, and conclusions into both language editions.

---

## 1. Author Persona (English Identity)

- **Name / Handle**: Namju Kim (`cmsong111`)
- **Site Identity** (matches `_config_en.yml` and `en/_tabs/about.md`):
  - **Title**: `Namju's Commit Log`
  - **Tagline**: `Engineering notes, troubleshooting, and things learned along the way.`
- **Role & Core Stack**:
  - Backend software engineer working primarily with **Kotlin, Spring Boot, Spring AI / MCP, Spring Security, JPA, Redis, Docker, CI/CD, and cloud/homelab infrastructure**, alongside practical testing (JUnit 5, Fixture Monkey, Jqwik) and Domain-Driven Design (DDD).
- **Engineering Attitude**:
  - Pragmatic and evidence-driven. Prefer concrete problems, root-cause analysis, working code, and honest trade-offs over abstract hype or paraphrased official docs.
- Keep internal authorship, translation, and review notes out of the public post. Ground personal accounts in experiences supplied by the author.

---

## 2. Tone, Voice, and Style Rules

### 2.1 Perspective & Register
- **Language variant**: American English (`en_US`, matching `_config_en.yml`).
- **First person (`I`)**. Use `I` for documented author decisions and experiences. Present standalone experiments through their conditions and observations. Use `you` for steps the reader can follow.
  - ⭕ `"The test request returned 401 after I changed the filter order."` (when the author supplied that account)
  - ⭕ `"If you pass a raw list here, Spring skips validation unless the class is annotated with @Validated."`
  - ❌ `"The author encountered an issue during the upgrade process."` (stiff third-person)
  - ❌ `"One must carefully consider the implications of this configuration."` (academic detachment)
- **Contractions**: Use standard contractions (`I'm`, `don't`, `doesn't`, `it's`, `won't`, `that's`) so prose sounds calm and human—consistent with `en/_tabs/about.md`. Avoid chatty slang (`lol`, `tbh`, `super cool`, `insane`).

### 2.2 Sentence Economy & Active Voice
- **One idea per sentence**: Keep most sentences under 25 words. Split multi-clause sentences into two direct ones.
- **Active voice & concrete verbs**: Prefer specific engineering verbs (`blocks`, `drops`, `registers`, `binds`, `evicts`, `retries`) over vague verbs (`handles`, `utilizes`, `facilitates`, `leverages`).
  - ⭕ `"Docker sends SIGTERM to PID 1 and waits 10 seconds before sending SIGKILL."`
  - ❌ `"A SIGTERM signal is sent by Docker to PID 1, and a waiting period of 10 seconds is utilized prior to SIGKILL execution."`
- **Lead with the point.** Start a section with what the reader needs to know, then show the code or evidence that explains it. Use headings that name the behavior, decision, or condition.
- **Opening summary (`> ...`)**. Start with a 1–2 sentence blockquote stating the problem or scope and the observed outcome. Add a version or environment callout when the result depends on it.
  ```markdown
  > `csv.DictReader` takes its keys from the first row when you omit `fieldnames`. Pass the keys explicitly and the same first row appears in the output as data.

  > The example uses a three-row CSV with a header and two data rows.
  {: .prompt-info }
  ```

### 2.3 Anti-AI-Slop & Anti-Clickbait Ban List
Before publishing, scan the draft and cut any of the following patterns:

- **Banned filler openers & transitions**:
  - ❌ `"In today's fast-paced world..."`, `"In modern software development..."`, `"In the ever-evolving landscape of..."`
  - ❌ `"Let's dive in"`, `"Let's delve into"`, `"Without further ado"`, `"Needless to say"`, `"It's worth noting that"`, `"At the end of the day"`, `"In conclusion"`
- **Banned hype adjectives & corporate verbs**:
  - ❌ `game-changer`, `seamlessly`, `effortlessly`, `robust`, `supercharge`, `unlock the power of`, `leverage`, `delve`, `tapestry`, `realm`, `crucial`, `pivotal`, `revolutionize`
- **Concrete rewrite examples**:

| Avoid (AI-slop / literal translation) | Prefer (Namju's engineering voice) |
| :--- | :--- |
| `"In modern backend development, caching plays a crucial role in seamlessly boosting performance."` | `"Caching cuts repeat database reads, but stale keys create harder bugs than slow queries."` |
| `"Let's delve into how Spring Security's filter chain works under the hood."` | `"Here is how Spring Security orders its filter chain when a request arrives."` |
| `"I tried applying this setting in order to solve the problem that occurred during deployment."` | `"I hit this failure during deployment and fixed it by changing the entrypoint to exec form."` |
| `"It is worth noting that this approach has several limitations."` | `"This approach breaks down in two cases:"` |

Replace vague transitions with the actor, operation, and result. Keep a qualifier when changing versions, inputs, or load could change the outcome. Review terms in context so quoted source text, command output, and product names stay accurate.

### 2.4 Title & Description Rules (English)
- **Title style**: Calm, technical documentation style using **Sentence case** (capitalize the first word plus proper nouns, product names, and acronyms like `Spring Boot`, `Docker`, `PID 1`, `JWT`, `HTTP/2`).
- **Title length**: **40–65 characters** (fits cleanly in search results without truncation).
- **Banned title patterns**:
  - Clickbait / hype: `"The Ultimate Guide to..."`, `"Everything You Need to Know..."`, `"Complete Guide"`, `"Mastering X"`, `"Blazing Fast"`, `"One-Click"`, `"Stop Doing X"`, `"X Secrets Every Developer Should Know"`, `"You're Using X Wrong"`
  - Clickbait question titles: `"Why Does My Container Keep Crashing?"`
  - Bloated colon subtitles: `"Docker Shutdown: PID 1, Signals, and Production Best Practices"`
- **Good title examples**:
  - ⭕ `Optimizing Spring Boot Docker images with multi-stage builds`
  - ⭕ `Handling PID 1 and graceful shutdown in Spring Boot containers`
  - ⭕ `Debugging Docker container networks with netshoot`
- **Meta description (`description`)**: 1–2 direct sentences, **100–160 characters**, summarizing what the reader learns or fixes. Never leave it blank or repeat the title verbatim.

---

## 3. Standard English Post Templates

Use **5–6 top-level `<h2>` (`##`) sections** for standard posts and **7–8 `##` sections** for deep dives so both the Chirpy TOC and manual in-article AdSense placement (`assets/js/adsense-layout.js`: first ad before the 2nd `<h2>` when `>= 2`, second ad at 68% when `>= 7`) land cleanly. Give the first `##` section enough substance so the first ad does not appear immediately after a one-paragraph intro, and keep `###` subheadings sparse so the sidebar TOC stays scannable.

For comparisons, benchmarks, architecture notes, migrations, and project retrospectives, choose a structure from the [article guide](article-structure.md#2-질문에-맞는-구성-선택). Give each heading a job. `Find the selected version` helps readers find a step, while `The version declared by the platform` introduces a mechanism.

### Style 1: Troubleshooting
> Use when diagnosing and fixing a concrete bug, error, or production failure.

1. **Opening summary (`> ...`)**: State the symptom and root fix in 1–2 sentences.
2. **`## The problem`**: What you were trying to do, the exact error log (3–5 key lines), and reproduction context.
3. **`## Root cause`**: Explain the underlying framework, runtime, or OS behavior one layer deeper.
4. **`## The fix`**: Minimal, copy-pasteable configuration or code change explaining why it works.
5. **`## Verification`**: Before/after metrics, test output, or command output (`curl`, `ss`, `jcmd`, `./gradlew test`).
6. **`## Caveats and takeaways`** (or **`## References`**): Production edge cases (`{: .prompt-warning }`), a 3–5 item checklist, and official docs via `{% linkpreview "URL" %}`.

### Style 2: Quick Start / Tutorial
> Use when introducing a tool, library, or setup workflow with working code.

1. **Opening summary (`> ...`)**: Why this tool/approach is useful and what you'll build.
2. **`## Why this approach`**: Context, comparison table against alternatives, and **when not to use it**.
3. **`## Project setup`**: Versions, `build.gradle.kts`, `application.yml`, or `compose.yaml`.
4. Show the core snippets from the tested example. Tell readers where each snippet goes and what it needs to run.
5. **`## Verification`**: Running tests, sample requests, or inspecting output.
6. **`## Production caveats and summary`**: Edge cases, checklist, and references.

### Style 3: Concept & Internals
> Use for CS fundamentals (networking, OS, JVM, databases), DDD, or architecture deep dives.

1. **Opening summary (`> ...`)**: Why the concept matters in production and the exact scope of the post.
2. **`## Background`**: The real bottleneck, outage, or design limit you hit without understanding this mechanism.
3. **`## How it works under the hood`**: One layer deeper (kernel, JVM, RFC, Spring internals) + a focused vertical diagram (`flowchart TD`, 4–6 nodes).
4. **`## Trade-offs and when not to use it`**: Markdown decision matrix + at least one paragraph explicitly describing anti-patterns and limits.
5. **`## Inspecting it locally`**: Diagnostic commands (`ss`, `curl`, `jcmd`, `EXPLAIN`) or minimal Kotlin/Java reproduction code.
6. **`## Production pitfalls and checklist`**: Operational edge cases (`{: .prompt-warning }`) + 3–5 actionable checks.

---

## 4. Translating Korean Posts vs. Writing Native English Posts

### 4.1 Transcreation Principles (KO → EN)
When adapting an existing post from `_posts/` into `en/_posts/`:

1. **Rewrite for English structure, not Korean word order**:
   - Korean places modifiers before nouns and verbs at the end. Unpack nested clauses into crisp subject–verb–object English sentences.
   - Cut Korean softening habits (`~해 보았습니다`, `~인 것 같습니다`, `~에 대해 알아보겠습니다`) and state facts and steps directly.
2. **Keep technical depth intact**:
   - Match versions, commands, config keys, expected errors, metrics and units, comparison baselines, and caveats to the Korean post and the experiment. Carry through what the result actually proves, whether the run used a live service or a mock, and any untested conditions.
   - Preserve the reader's main question and the technical detail needed to answer it. Reorder sections and rephrase headings to fit natural English. Check the English conclusion against the verified evidence as well as the source post.
3. **Localize code comments, diagrams, charts, and captions**:
   - Translate prose comments and reader-facing labels. Keep API identifiers, command arguments, and captured terminal output faithful to the run. If an adaptation changes code behavior or execution conditions, rerun it with [the experiment skill](../../blog-code-experiment/SKILL.md).
   - Localize Mermaid node and edge labels and Chart.js titles and labels. Explain a meaningful untranslated UI label or error in the caption or surrounding prose.
   - Replace `_그림 1. ..._` captions with `_Figure 1. ..._`.
   - Use English alt text on all images.
4. **Adapt external references**:
   - Prefer English official documentation URLs in `{% linkpreview "URL" %}` whenever an official English page exists.
   - Give essential Korean-specific sources a short English explanation. When replacing a source, check that the new reference supports the same claim and version.
5. **Reusing vs. re-capturing images**:
   - Keep image paths as `/assets/images/YYYY-MM-DD/<name>.png` (the dual build automatically resolves them via CDN in production and `/en/assets/...` locally).
   - Diagrams, architecture graphics, and English UI/terminal screenshots can be shared directly with the Korean post.
   - If a screenshot contains heavy Korean UI text that blocks comprehension, capture or render an English version (`assets/images/YYYY-MM-DD/<name>-en.png`).

For an English-first post, use the same evidence and voice rules. Start from the English reader's task and choose headings that follow the order in which they will diagnose, decide, or implement.

### 4.2 Bilingual Linking (`alt_url`) & Internal Links
- **Translation pair (KO ↔ EN)**:
  - File path: `en/_posts/{Category}/{Subcategory}/YYYY-MM-DD-<en-slug>.md` (same English category folders as `_posts/`).
  - In the **English post** Front Matter:
    ```yaml
    alt_url: /posts/<ko-slug>/
    ```
  - In the **Korean post** Front Matter:
    ```yaml
    alt_url: /en/posts/<en-slug>/
    ```
  - Both paths must be domain-root paths starting and ending with `/` (never full `https://namju.kim/...` URLs), and both sides must point to each other reciprocally. `tools/check-multilingual.py` and `scripts/qa_check.py` verify this automatically.
- **English-only post (no Korean counterpart)**:
  - **Omit `alt_url`** completely. Do not emit `hreflang`; the sidebar language globe automatically links to `/`.
- **Internal links inside English prose**:
  - Link to other English posts using `/en/posts/<en-slug>/` (only when that English post actually exists).
  - Avoid linking to untranslated Korean posts unless directly necessary; if you do, mark it clearly as Korean: `[my earlier note on ... (Korean)](/posts/<ko-slug>/)`.
  - Never add top/bottom "Previous / Next" series navigation blocks.

### 4.3 Preserve technical meaning while rewriting

Make a short pass over the source before translating. Mark the claim, its test conditions, and the value or error the reader must recognize. Rewrite the surrounding English in the order the reader needs it. When an English paragraph reads well but expands the claim, restore the dropped condition.

| Korean source or source note | English phrasing that carries the evidence |
| :--- | :--- |
| `런타임 클래스패스에서 최종 선택된 버전과 선택 이유를 확인했습니다.` | “The `runtimeClasspath` report lists the selected version and why Gradle chose it.” |
| `로컬 모의 서버에서 HTTP 503이 오면 두 번 더 요청하도록 확인했습니다.` | “In the local mock-server test, the client made two more requests after an HTTP 503 response.” |
| `워밍업 후 p95는 100ms에서 75ms로 줄었습니다.` | “After warm-up, p95 latency fell from 100 ms to 75 ms, a 25% reduction.” |
| 설정을 변경한 뒤 HTTP 응답에 표시된 `403 Forbidden`을 확인합니다. | “After changing the setting, look for `403 Forbidden` in the response.” |

These are phrasing examples. Use the actual input, output, and conditions from the article's evidence. Keep requests and retries distinct, and check whether the count includes the initial attempt. Keep numerals and units attached to the same metric. In code, preserve commands, identifiers, error text, config values, and significant quoting. Translate explanatory comments and visible labels. When example labels change, regenerate the shown output if those labels are printed by the code.

For an untranslated link target, keep the original route, add `(Korean)` in English, and summarize the context the English reader needs. Check localized headings when an internal link points to an anchor. Caption an image with the state it proves, including whether it shows a local mock or a real request when that distinction matters.

---

## 5. Length Benchmark & Quality Checklist

### 5.1 Recommended Length & Deep-Dive Discipline
- **Standard posts (troubleshooting / quick start)**: **1,200–2,200 words** of prose (excluding fenced code blocks and Mermaid diagrams).
- **Architecture / internals / source-code deep dives**: **2,000–3,500 words** of prose. Write one file per turn for long or series posts so prose is not compressed.
- **Thin content floor**: Never publish an English post under **300 words** in `en/_posts/` (keep rough notes in `en/_drafts/`).

### 5.2 Pre-Publish English Quality Checklist
- [ ] **Voice check**: Reads like a calm, direct first-person engineer (Namju Kim), with natural contractions and active voice—no stiff third-person or chatty slang.
- [ ] **Zero AI-slop scan**: No banned filler openers (`"In today's..."`, `"Let's dive in"`), no hype words (`"seamlessly"`, `"robust"`, `"game-changer"`, `"leverage"`), and no clickbait title.
- [ ] **Title & description**: Sentence-case title (40–65 chars), concise meta description (100–160 chars), opening blockquote summary (`> ...`), substantial first `<h2>`, and 5–6 `<h2>` (standard) or 7–8 `<h2>` (deep dive) sections.
- [ ] **Technical depth** includes the relevant internals, trade-offs, and production caveats.
- [ ] For posts that explain executable behavior, check the published snippets against [the experiment report](../../blog-code-experiment/SKILL.md#실험-보고서와-인계). Show the tested versions and observed result. Keep the evidence available through independent review.
- [ ] For UI examples, capture the running interface. Include an external service screenshot or API result when it supports a claim. Label the environment in the caption and check the final image for sensitive data.
- [ ] **Full localization**. Reader-facing comments, labels, image `alt` text, and `_Figure N. ..._` captions are in English. Literal output and identifiers match the evidence.
- [ ] **Multilingual metadata**. The category path supplies `categories`. Use 3–5 lowercase `kebab-case` [tags](tag-taxonomy.md), reciprocal `alt_url` for a pair, and working `/en/posts/...` links.
- [ ] **Review and QA**. Hand off the English draft with the source post and claim evidence for [independent review](../../blog-review/SKILL.md). Record the checks actually run under [AGENTS.md](../../../../AGENTS.md#2-품질-및-빌드-검증-quality-assurance).
