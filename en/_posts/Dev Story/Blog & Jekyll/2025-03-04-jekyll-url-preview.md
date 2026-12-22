---
title: "Adding OpenGraph link previews in Jekyll without breaking TOC"
description: "Set up jekyll-linkpreview for Notion-style OpenGraph bookmark cards in Chirpy and override its Liquid templates to stop h2 headings from polluting the TOC."
date: 2025-03-04 12:00:00 +0900
tags: [jekyll, chirpy, github-pages, seo, troubleshooting]
alt_url: /posts/jekyll-url-preview/
mermaid: true
image:
  path: /assets/images/2025-03-04/linkpreview-clean-card.png
  alt: Notion-style OpenGraph link preview card rendered in Jekyll Chirpy
---

> Plain Markdown links give readers no context before they click, so I added `jekyll-linkpreview` to render Notion-style OpenGraph bookmark cards. That immediately polluted Jekyll Chirpy's right-hand table of contents with external page titles—here is why it happened and how overriding the plugin's Liquid templates fixed it.

> Verified with Jekyll 4.x, `jekyll-theme-chirpy` v7.x, and `jekyll-linkpreview` 0.3.x.
{: .prompt-info }

---

## Why plain Markdown links fall short for references

Technical posts frequently point readers to official documentation, RFCs, or GitHub repositories. Standard Markdown syntax (`[label](url)`) is fast to write, but a bare line of text gives no visual cue about the destination page.

An OpenGraph bookmark card pulls `og:title`, `og:description`, `og:image`, and the domain at build time and renders a compact preview card—similar to Notion's Web Bookmark block. Before adding a build-time crawler to a static site, it helps to weigh it directly against plain Markdown links:

| Dimension | Plain Markdown link (`[label](url)`) | OpenGraph card (`jekyll-linkpreview`) |
| :--- | :--- | :--- |
| **Visual context** | Inline text only | Title, two-line description, domain, and thumbnail card |
| **Build-time overhead** | Zero network calls | Performs HTTP GET during `jekyll build` unless cached |
| **Failure mode** | Always renders | Falls back to a bare link on 403/429 or timeout |
| **Best use case** | Inline citations and bot-gated sites | End-of-post references, official docs, GitHub repos |

```markdown
<!-- Standard Markdown link -->
[Spring Framework Reference](https://docs.spring.io)

<!-- OpenGraph bookmark card via jekyll-linkpreview -->
{% raw %}{% linkpreview "https://docs.spring.io" %}{% endraw %}
```

### When not to use build-time link previews

`jekyll-linkpreview` fetches external URLs during `jekyll build`. That comes with two real trade-offs:
- **Slower cold builds**: Every uncached URL adds an HTTP round-trip to your build time (caching `.linkpreview_cache/` in GitHub Actions mitigates this).
- **Brittle against bot protection**: Sites behind Cloudflare challenges, login walls, or strict rate limits return 403/429 responses and fall back to a bare link. Use `linkpreview` for stable documentation and GitHub links, and stick to standard Markdown links for paywalled, ephemeral, or bot-gated URLs.

---

## Step 1: Install and register `jekyll-linkpreview`

During `jekyll build`, the plugin intercepts every `linkpreview` Liquid tag, fetches the target HTML, parses OpenGraph meta tags (`og:title`, `og:description`, `og:image`), and renders them through an HTML template. When a target page does not publish OpenGraph tags, the plugin falls back to standard HTML `<title>` and `<meta name="description">` elements and switches to its non-OG template. Each successful response is also serialized as a JSON file under `.linkpreview_cache/` so repeated local builds do not hit the same external servers on every save.

```mermaid
flowchart TD
    A["linkpreview Liquid tag"] -->|"jekyll build"| B["jekyll-linkpreview plugin"]
    B -->|"HTTP GET + OG parse"| C["External website"]
    C -->|"og:title / og:image"| B
    B -->|"_includes/linkpreview.html"| D["Rendered bookmark card"]
```

### Add the gem to `Gemfile`

```ruby
# Gemfile
group :jekyll_plugins do
  gem 'jekyll-linkpreview', '~> 0.3.0'
end
```

Install the dependency:

```bash
bundle install
```

### Register the plugin in `_config.yml`

```yaml
# _config.yml
plugins:
  - jekyll-linkpreview
```

Remember that custom Jekyll plugins require deploying via **GitHub Actions** rather than GitHub Pages' legacy branch builder (covered in my [Chirpy starter setup guide](/en/posts/start-chirpy-from-template/)). The legacy builder runs Jekyll in `--safe` mode and silently ignores third-party gems outside GitHub's allowlist, which causes the `linkpreview` Liquid tag to fail with an unknown tag error during deployment.

---

## The problem: bookmark cards polluting Chirpy's TOC

Right after adding `{% raw %}{% linkpreview "https://github.com" %}{% endraw %}` to a test post, the card rendered fine in the body—but the right-hand table of contents broke completely:

![Chirpy table of contents polluted by external link titles from jekyll-linkpreview](/assets/images/2025-03-04/toc-error.png)
_Figure 1. External page titles injected into Chirpy's right-hand TOC because the default template used an h2 element._

### Root cause in the plugin's default markup

Inspecting the generated HTML in DevTools showed the culprit immediately:

```html
<!-- Default DOM generated by jekyll-linkpreview -->
<div class="jekyll-linkpreview-wrapper">
  <div class="jekyll-linkpreview-body">
    <!-- Root cause: card title is wrapped in an <h2> tag -->
    <h2 class="jekyll-linkpreview-title">
      <a href="https://github.com">GitHub: Let's build from here</a>
    </h2>
    <div class="jekyll-linkpreview-description">...</div>
  </div>
</div>
```

Chirpy's TOC script (`tocbot`) scans `.content` for every `<h2>` and `<h3>` element and treats them as section headings. Because `jekyll-linkpreview`'s built-in template renders each card title as an `<h2>`, adding two or three external references fills your outline with third-party site titles—and also breaks semantic heading hierarchy for screen readers and search engines. This becomes even more distracting if you also keep Chirpy's [table of contents permanently expanded](/en/posts/chirpy-toc-always-open/), since every injected `<h2>` stays pinned in the sidebar at all times.

---

## The fix: override the plugin's Liquid templates

`jekyll-linkpreview` checks your project's `_includes/` directory before falling back to its bundled templates. By adding `_includes/linkpreview.html`, we can replace `<h2>` with a neutral `<div>` while keeping the exact same visual styling.

### Step 1: Create `_includes/linkpreview.html`

{% raw %}
```html
<!-- _includes/linkpreview.html -->
<div class="jekyll-linkpreview-wrapper">
  <div class="jekyll-linkpreview-wrapper-inner">
    <div class="jekyll-linkpreview-content">
      <div class="jekyll-linkpreview-body">
        <!-- Replaced <h2> with <div> so Chirpy's tocbot ignores bookmark titles -->
        <div class="jekyll-linkpreview-title">
          <a href="{{ url }}" target="_blank" rel="noopener noreferrer">{{ title }}</a>
        </div>
        {% if description %}
          <div class="jekyll-linkpreview-description">{{ description }}</div>
        {% endif %}
        <div class="jekyll-linkpreview-footer">
          <a href="{{ url }}" target="_blank" rel="noopener noreferrer">{{ domain }}</a>
        </div>
      </div>
    </div>
  </div>
  {% if image %}
    <div class="jekyll-linkpreview-image" style="background-image: url('{{ image }}');"></div>
  {% endif %}
</div>
```
{% endraw %}

### Step 2: Style the card for light and dark mode

Chirpy exposes CSS custom properties (`--main-border-color`, `--card-bg`, `--text-color`, `--text-muted-color`) that switch automatically when the reader toggles dark mode. Create `assets/css/linkpreview.css` and load it through `_includes/metadata-hook.html` (never by overwriting Chirpy's `head.html`, which would freeze upstream theme updates). Keeping the card rules in a dedicated stylesheet also separates third-party plugin styling from Chirpy's main Sass entry point (`assets/css/jekyll-theme-chirpy.scss`). Because `.jekyll-linkpreview-wrapper-inner` uses a flex container, test narrow mobile viewports (`375px`–`390px`) to confirm long URLs or descriptions wrap cleanly instead of causing horizontal overflow:

```css
/* assets/css/linkpreview.css */
.jekyll-linkpreview-wrapper {
  margin: 1.5rem 0;
  border: 1px solid var(--main-border-color, #e9ecef);
  border-radius: 8px;
  overflow: hidden;
  background-color: var(--card-bg, #ffffff);
  transition: transform 0.2s ease, box-shadow 0.2s ease;
}

.jekyll-linkpreview-wrapper:hover {
  transform: translateY(-2px);
  box-shadow: 0 4px 12px rgba(0, 0, 0, 0.08);
}

.jekyll-linkpreview-wrapper-inner {
  display: flex;
  justify-content: space-between;
}

.jekyll-linkpreview-title a {
  font-weight: 600;
  color: var(--text-color, #212529);
  text-decoration: none;
}

.jekyll-linkpreview-description {
  font-size: 0.875rem;
  color: var(--text-muted-color, #6c757d);
  display: -webkit-box;
  -webkit-line-clamp: 2;
  -webkit-box-orient: vertical;
  overflow: hidden;
}
```

---

## Handling sites without OpenGraph tags (`linkpreview_nog.html`)

One production edge case shows up quickly once you start linking to older documentation sites, specification archives, or plain GitHub pages: some URLs expose no `og:*` metadata at all, or serve protocol-relative image paths (`//cdn.example.com/...`) that break naive HTML parsers. When `jekyll-linkpreview` cannot find OpenGraph tags, it renders a separate fallback template called `linkpreview_nog.html`—and its default version also wraps the card title in an `<h2>` tag.

Create `_includes/linkpreview_nog.html` with the same `<div>` substitution so non-OG links never slip `<h2>` tags back into your TOC, and omit the thumbnail container cleanly instead of rendering an empty image box:

{% raw %}
```html
<!-- _includes/linkpreview_nog.html -->
<div class="jekyll-linkpreview-wrapper">
  <div class="jekyll-linkpreview-wrapper-inner">
    <div class="jekyll-linkpreview-content">
      <div class="jekyll-linkpreview-body">
        <div class="jekyll-linkpreview-title">
          <a href="{{ url }}" target="_blank" rel="noopener noreferrer">{{ title }}</a>
        </div>
        <div class="jekyll-linkpreview-footer">
          <a href="{{ url }}" target="_blank" rel="noopener noreferrer">{{ domain }}</a>
        </div>
      </div>
    </div>
  </div>
</div>
```
{% endraw %}

---

## Verification and live result

Rebuilding locally (`bundle exec jekyll serve --livereload`) confirmed that bookmark cards render cleanly in both light and dark modes while Chirpy's right-hand TOC lists only the post's actual section headings. On the first build, `jekyll-linkpreview` populates `.linkpreview_cache/` with JSON metadata for each URL so subsequent local rebuilds finish without repeating external HTTP requests. Add `.linkpreview_cache/` to `.gitignore` locally if you prefer not to commit third-party metadata, and cache it separately in GitHub Actions.

![Clean OpenGraph link preview card with unaffected Chirpy table of contents](/assets/images/2025-03-04/linkpreview-clean-card.png)
_Figure 2. Final bookmark card rendered via the overridden Liquid template with a clean TOC._

Here is a live example rendered directly in this post:

```markdown
{% raw %}{% linkpreview "https://github.com/cmsong111/blog" %}{% endraw %}
```

{% linkpreview "https://github.com/cmsong111/blog" %}

---

## Operational caveats and checklist

> **Cache `.linkpreview_cache/` in CI.** If your blog grows to dozens of posts with external cards, fetching every URL on every push slows down GitHub Actions and risks transient network failures. Add `actions/cache` for `.linkpreview_cache` in `pages-deploy.yml`.
{: .prompt-warning }

- **Always override both templates**: Fixing `linkpreview.html` alone leaves `linkpreview_nog.html` injecting `<h2>` tags on non-OG URLs.
- **Load custom CSS via `_includes/metadata-hook.html`**: Keeps your stylesheet cleanly separated from Chirpy's upstream `head.html`.
- **Add `rel="noopener noreferrer"`**: Prevents newly opened external tabs from accessing `window.opener`.
- **Refresh stale preview metadata intentionally**: Because `.linkpreview_cache/` stores previously fetched JSON payloads, an updated external title or thumbnail will not appear until you remove that cached file locally or rotate your GitHub Actions cache key.
- **Keep `htmlproofer` happy**: The plugin writes external URLs directly into `href` attributes; running `htmlproofer` with `--disable-external` in CI prevents third-party hiccups from blocking unrelated post edits.

### Verification checklist

- [ ] `jekyll-linkpreview` added to `Gemfile` (`:jekyll_plugins` group) and `_config.yml`
- [ ] Both `_includes/linkpreview.html` and `_includes/linkpreview_nog.html` use `<div>` instead of `<h2>`
- [ ] `assets/css/linkpreview.css` uses Chirpy CSS variables for dark-mode compatibility
- [ ] Right-hand TOC verified to contain only actual post headings

### References

{% linkpreview "https://github.com/ysk24ok/jekyll-linkpreview" %}
{% linkpreview "https://ogp.me/" %}
