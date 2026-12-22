---
title: "Adding series banners and descriptions to Chirpy category pages"
description: "Turn Jekyll Chirpy category pages into series hubs with banners, Markdown descriptions, and chronological sorting using _data YAML files and a layout override."
date: 2025-03-11 12:00:00 +0900
tags: [jekyll, chirpy, github-pages, css, blog]
alt_url: /posts/chirpy-category-banner-customize/
mermaid: true
image:
  path: /assets/images/2025-03-11/category-wanted-challenge.png
  alt: Customized Jekyll Chirpy category page displaying a series banner and description
---

> Jekyll Chirpy's default category page only renders a folder icon, post count, and reverse-chronological list of titles. When you publish multi-part series, readers landing on a category page need context—what the series covers, where to start, and any related project links. This post shows how to turn Chirpy category pages into data-driven series hubs using `_data/` YAML files and a layout override.

> Verified with Jekyll 4.x and `jekyll-theme-chirpy` v7.x.
{: .prompt-info }

---

## Why turn category pages into series hubs

For standalone notes, a plain chronological list works fine. Once I began publishing multi-part series—such as backend challenge write-ups or Spring Boot implementation guides—the default category page felt bare:

- First-time visitors landing on a category from search had no summary of what the series was about.
- Posts appeared newest-first by default, forcing readers to scroll to the bottom to find Part 1.
- Hardcoding HTML banners into a layout template does not scale once you maintain more than two or three categories.

Jekyll's built-in **Data Files (`_data/`)** solve the maintenance problem cleanly. By placing one YAML file per featured category under `_data/tags/` and reading `site.data.tags[page.title]` inside `_layouts/category.html`, adding a new series banner takes a single YAML file with zero template edits.

| Approach | Maintainability | Cost to add a new series | Fallback behavior |
| :--- | :--- | :--- | :--- |
| **Default Chirpy layout** | Auto-updates with theme gem | None | Plain title + post list only |
| **Hardcoded `if/elsif` blocks in layout** | Template grows brittle over time | Edit `_layouts/category.html` every time | Easy to miss branches or break HTML |
| **Data-driven `_data/tags/*.yaml`** | Separates content from layout markup | Drop in one YAML file | Falls back cleanly when no file matches |

```mermaid
flowchart TD
    A["Category page request"] --> B["_layouts/category.html"]
    B --> C{"_data/tags/*.yaml exists?"}
    C -->|"Yes"| D["Render banner + description box"]
    C -->|"No"| E["Render default header only"]
    D --> F["Chronological post list"]
    E --> F
```

### When not to customize category layouts

If your blog has only a handful of broad categories (`Backend`, `Notes`) with unrelated one-off posts, reversing the sort order to oldest-first hurts discoverability—readers expect the newest posts at the top. In that case, apply chronological sorting only when a series metadata file exists (`{% raw %}{% if tag %}{% endraw %}`), and keep reverse-chronological order for general categories. Similarly, if you rarely publish multi-part series, keeping Chirpy's default `_layouts/category.html` avoids carrying a custom layout file across future gem upgrades.

---

## Step 1: Design the metadata schema (`_data/tags/*.yaml`)

Jekyll automatically parses every YAML and JSON file inside `_data/` and exposes it under the global `site.data` object. Subdirectories become nested hashes, and file extensions (`.yaml` or `.yml`) are stripped to form each key—so `_data/tags/spring-boot.yaml` is accessible in Liquid as `site.data.tags["spring-boot"]`. To keep each category's metadata isolated and predictable across builds, create a `_data/tags/` directory and name each file to match the category key:

```text
_data/
└── tags/
    ├── wanted-be-challenge.yaml
    └── spring-boot.yaml
```

Here is a real example I used for a backend engineering challenge series (the Wanted Pre-Onboarding Backend Challenge in Korea):

```yaml
# _data/tags/wanted-be-challenge.yaml
name: Wanted BE Challenge
link: "https://www.wanted.co.kr/events/pre_challenge_be_22"
thumbnail:
  path: "/assets/images/2025-03-11/wanted-banner.png"
  alt: "Wanted Pre-Onboarding Backend Challenge banner"
description: |
  ### Pre-Onboarding Backend Challenge

  Engineering notes and implementation write-ups from the Pre-Onboarding Backend Challenge pre-assignment.

  Instead of stopping at basic CRUD endpoints, this series covers domain modeling, unit testing, and integration testing against concrete requirements.
```

Each field maps cleanly to a section of the hub header:

- **`name`**: Display label for the series.
- **`link`**: Optional external reference URL (official event page, GitHub repo, or documentation).
- **`thumbnail`**: Banner image `path` (prefer a local `/assets/images/...` path over external hotlinks) and `alt` text.
- **`description`**: Multi-line Markdown block using YAML's literal scalar (`|`) so headings and paragraph breaks survive parsing intact.

---

## Step 2: Override `_layouts/category.html`

Because Chirpy is installed as a gem, creating `_layouts/category.html` in your repository root overrides the theme's built-in category layout without touching gem internals.

Inside the template, look up `site.data.tags[page.title]`. When a matching YAML file exists, render the banner, Markdown description, and external link above the post list:

{% raw %}
```html
<!-- _layouts/category.html -->
---
layout: page
# The Category layout
---

{% include lang.html %}

<div id="page-category">
  <h1 class="ps-lg-2">
    <i class="far fa-folder-open fa-fw text-muted"></i>
    {{ page.title }}
    <span class="lead text-muted ps-2">{{ page.posts | size }}</span>
  </h1>

  {% assign tag = site.data.tags[page.title] %}
  {% if tag %}
    <div class="tag-info py-1 px-3">
      {% if tag.thumbnail %}
        <div class="mt-3 mb-3">
          <img class="preview-img" src="{{ tag.thumbnail.path }}" alt="{{ tag.thumbnail.alt }}">
        </div>
      {% endif %}
      {% if tag.description %}
        <div class="tag-description">{{ tag.description | markdownify }}</div>
      {% endif %}
      {% if tag.link %}
        <a href="{{ tag.link }}" target="_blank" rel="noopener noreferrer">Learn More</a>
      {% endif %}
    </div>
  {% endif %}

  <ul class="content ps-0">
    {% assign sorted_posts = page.posts | sort: "date" %}
    {% for post in sorted_posts %}
      <li class="d-flex justify-content-between px-md-3">
        <a href="{{ post.url | relative_url }}">{{ post.title }}</a>
        <span class="dash flex-grow-1"></span>
        {% include datetime.html date=post.date class='text-muted small text-nowrap' lang=lang %}
      </li>
    {% endfor %}
  </ul>
</div>
```
{% endraw %}

Three Liquid details make this layout work cleanly:

1. **Graceful fallback**: When no YAML file matches `page.title`, `tag` evaluates to `nil` and the entire `.tag-info` block is skipped. General categories keep Chirpy's clean default header with no empty containers or broken image elements.
2. **`markdownify` filter**: `{% raw %}{{ tag.description | markdownify }}{% endraw %}` runs Jekyll's Kramdown parser on the YAML string, turning `###` headings, bullet lists, and inline links into proper HTML without embedding raw HTML tags inside your data files.
3. **Chronological ordering (`sort: "date"`)**: Sorting ascending lets readers work through a multi-part series from Part 1 onward instead of reading backwards. If you want chronological ordering only for featured series while keeping newest-first for general categories, assign `sorted_posts` inside the `{% raw %}{% if tag %}{% endraw %}` branch and fall back to `page.posts` otherwise.

---

## Step 3: Add responsive styling and verify the output

Add a few rules to `assets/css/jekyll-theme-chirpy.scss` (the official SCSS override file in Chirpy v7+, as covered in my [TOC customization post](/en/posts/chirpy-toc-always-open/)) so banner images scale down cleanly on mobile screens:

```scss
// assets/css/jekyll-theme-chirpy.scss
.tag-info .preview-img {
  max-width: 100%;
  height: auto;
  border-radius: 8px;
  box-shadow: 0 4px 12px rgba(0, 0, 0, 0.08);
}

.tag-description {
  margin-top: 1rem;
  line-height: 1.6;
}
```

### Inspecting the rendered pages

Run `bundle exec jekyll serve --livereload` and check both a category with metadata and one without:

![Customized category page displaying the challenge banner and Markdown description](/assets/images/2025-03-11/category-wanted-challenge.png)
_Figure 1. Category page rendered as a series hub with a top banner, Markdown summary, and chronological post list._

![Close-up of the category banner and description box](/assets/images/2025-03-11/category-banner-detail.png)
_Figure 2. Banner image, rendered Markdown heading, and external reference link above the post list._

![Default category page without a YAML metadata file](/assets/images/2025-03-11/category-default-view.png)
_Figure 3. A standard category without a `_data/tags/` file falls back cleanly to Chirpy's default layout._

---

## Operational caveats

Before rolling this layout out to production, check four common pitfalls:

> **Key lookup is case-sensitive.** `site.data.tags[page.title]` looks up the YAML filename stem verbatim. If your category name contains spaces or uppercase letters (such as `Spring Boot`), either normalize the key with `page.title | slugify` in Liquid (`{% raw %}{% assign key = page.title | slugify %}{% endraw %}`) or match the filename casing exactly.
{: .prompt-warning }

> **Host banner images locally.** External event banners often expire after an event ends and break `htmlproofer` or leave dead `<img>` elements. Copy banner assets into `assets/images/YYYY-MM-DD/` so they stay under version control and load from your CDN.
{: .prompt-tip }

- **Watch Chirpy theme upgrades**: Overriding `_layouts/category.html` means you own that template file. Whenever you bump `jekyll-theme-chirpy`, diff your override against the gem's upstream `_layouts/category.html` so you don't miss accessibility or class-name updates.
- **Escape Liquid examples in posts**: If you document Liquid snippets in your own blog posts, wrap them in Liquid `raw` / `endraw` tags so Jekyll doesn't evaluate them during build.

---

## Summary and checklist

Separating series metadata into `_data/tags/*.yaml` and reading it from `_layouts/category.html` turns bare Jekyll category listings into structured landing pages without hardcoding HTML per category:

- **Clean separation of concerns**: Add or update a series banner by editing a single YAML file.
- **Rich Markdown formatting**: Use Jekyll's `markdownify` filter to render headings, summaries, and links directly from YAML.
- **Predictable fallback**: Categories without a matching data file continue rendering Chirpy's standard layout unchanged.

### Verification checklist

- [ ] YAML metadata file placed in `_data/tags/` matching the category key (or `slugify` lookup applied)
- [ ] `_layouts/category.html` overrides the default layout and falls back cleanly when metadata is absent
- [ ] Banner styles appended to `assets/css/jekyll-theme-chirpy.scss` and checked on mobile widths
- [ ] Both featured and non-featured category pages verified in `bundle exec jekyll serve`

### References

{% linkpreview "https://jekyllrb.com/docs/datafiles/" %}
{% linkpreview "https://jekyllrb.com/docs/liquid/filters/" %}
{% linkpreview "https://github.com/cotes2020/jekyll-theme-chirpy" %}
