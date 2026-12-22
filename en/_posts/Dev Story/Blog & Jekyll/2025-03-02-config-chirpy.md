---
title: "Configuring Jekyll Chirpy basics in _config.yml"
description: "Configure site metadata, locale and timezone, sidebar social links, Utterances comments, and GoatCounter or GA4 analytics in Jekyll Chirpy's _config.yml."
date: 2025-03-02 12:00:00 +0900
tags: [jekyll, chirpy, github-pages, configuration, blog]
alt_url: /posts/config-chirpy/
mermaid: true
image:
  path: /assets/images/2025-03-02/sidebar-profile-config.png
  alt: Chirpy sidebar profile on the Korean edition of the blog
---

> Jekyll Chirpy controls almost all site-wide branding, localization, comments, and analytics from a single `_config.yml` file at the project root. This guide covers the four core configuration blocks you should set right after initializing your repository.

> Verified with `jekyll-theme-chirpy` v7.x and Jekyll 4.x. Remember to restart `bundle exec jekyll serve` after editing `_config.yml`, because Jekyll does not hot-reload this file.
{: .prompt-info }

---

## How Chirpy reads `_config.yml`

In Jekyll, `_config.yml` populates the global `site` Liquid object once at build startup. Chirpy's layouts, `jekyll-seo-tag` metadata templates, Atom feed generator, sidebar partials, and analytics hooks all read directly from that `site` namespace. Because Jekyll evaluates the configuration file once when the process boots, changing `_config.yml` affects every generated HTML page across the site—and requires restarting the local dev server rather than relying on live reload.

The default `_config.yml` in `chirpy-starter` spans more than 200 lines of comments, CDN toggles, PWA settings, and optional third-party integrations. Trying to tune every knob on day one usually leads to broken asset paths or half-configured widgets. Instead, I group initial setup into four high-impact areas and leave advanced options (such as image CDN overrides or custom domain routing) until the base site builds cleanly.

| Config block | Core keys | Where it applies | Operational note |
| :--- | :--- | :--- | :--- |
| **Locale & branding** | `lang`, `timezone`, `title`, `url` | `<html lang>`, post dates, canonical URLs, RSS | Omit any trailing `/` on `url` |
| **Profile & social** | `author`, `social.links`, `avatar` | Left sidebar, footer credit, JSON-LD author | First `social.links` entry is the profile link |
| **Comments** | `comments.provider`, `utterances.repo` | Post footer comment box | Requires a public repo + installed GitHub App |
| **Analytics & views** | `analytics`, `pageviews.provider` | Post header view counter, traffic scripts | Injected only when `JEKYLL_ENV=production` |

```mermaid
flowchart TD
    A["_config.yml"] --> B["1. Site metadata and locale"]
    A --> C["2. Sidebar profile and social links"]
    A --> D["3. Reader comments (Utterances)"]
    A --> E["4. Analytics (GoatCounter / GA4)"]
```

Separating configuration into these four blocks also makes troubleshooting predictable. When a canonical URL breaks, you check the branding block; when a view counter stays blank in production, you inspect the analytics block and the build environment variable rather than diffing the entire file.

---

## Step 1: Site metadata, language, and timezone

First, set the UI language, timezone, and core branding fields. These values appear in the browser title bar, OpenGraph cards, RSS feed, and structured JSON-LD data.

### Language and timezone

Chirpy ships built-in translation dictionaries under `_data/locales/`. Changing `lang` automatically localizes UI labels such as reading time, relative dates, and navigation tabs:

```yaml
# _config.yml
lang: ko # Use "en" for an English site
timezone: Asia/Seoul # Set to your IANA timezone (e.g., America/New_York, UTC)
```

- **`lang`**: Controls both `<html lang="...">` and the `_data/locales/<lang>.yml` string table. If you set a locale that Chirpy does not bundle, the theme falls back to English strings, so check the supported codes in the gem's `_data/locales/` directory first.
- **`timezone`**: Determines how Jekyll interprets post timestamps (`date`) and whether a post is considered in the future when `future: false` is active. Matching your local IANA timezone prevents a newly published morning post from being silently skipped by GitHub Actions runners running in UTC.

### Branding and canonical URL

```yaml
# _config.yml
title: Namju's Commit Log
tagline: Engineering notes, troubleshooting, and things learned along the way.
description: >-
  Backend engineering notes on Kotlin, Spring Boot, JPA, Docker, and
  running a static technical blog on GitHub Pages.
url: "https://namju.kim" # Production domain without a trailing slash
```

> Never add a trailing slash to `url` (write `"https://namju.kim"`, not `"https://namju.kim/"`). Jekyll joins `site.url` with paths that already start with `/`, so a trailing slash produces double-slash canonical URLs like `https://namju.kim//posts/...`.
{: .prompt-warning }

---

## Step 2: Sidebar profile and social links

Chirpy's left sidebar displays your avatar, site title, tagline, and social icons. You wire those up through the `author` (or `_data/authors.yml` for multi-author sites) and `social` blocks:

```yaml
# _config.yml
# Default author metadata for SEO and RSS feeds
author:
  name: Namju Kim
  twitter: # Optional X/Twitter handle without @

# Sidebar profile and social links
social:
  name: Namju Kim
  email: contact@namju.kim
  links:
    - https://github.com/cmsong111 # First link is used as the profile link
    - https://www.linkedin.com/in/kimnamju/

avatar: /assets/img/avatar.png # Local path or full image URL
```

![Chirpy sidebar showing the avatar, Korean title, and Korean tagline](/assets/images/2025-03-02/sidebar-profile-config.png)
_Figure 1. The sidebar on the Korean edition after I configured the author metadata, avatar, and social links._

Two small details to keep in mind:
- The first entry in `social.links` becomes the default target when a reader clicks your name in the footer or JSON-LD author schema.
- Store the avatar locally under `assets/` (or serve it via your image CDN) rather than hotlinking an external profile picture that may change URLs or rate-limit requests.

---

## Step 3: Reader comments with Utterances

Chirpy supports three comment providers out of the box: **Disqus**, **Giscus**, and **Utterances**. Here is how they compare for a developer blog:

| Provider | Storage backend | Pros | Trade-offs |
| :--- | :--- | :--- | :--- |
| **Utterances** | GitHub Issues | Lightweight, zero ads, easy setup, Markdown + code blocks | Readers need a GitHub account; mixes comments with repo Issues |
| **Giscus** | GitHub Discussions | Threaded replies and emoji reactions, separate from Issues | Readers need a GitHub account; requires Discussions enabled |
| **Disqus** | Third-party SaaS | Non-GitHub readers can comment via social login | Heavy scripts, tracking cookies, ads on free tier |

### When not to use Utterances

If your audience is mostly non-developers who do not have GitHub accounts, Utterances creates too much friction. Likewise, if you already use GitHub Issues heavily to track blog bugs and want threaded replies, **Giscus** is usually the better fit.

### Install the Utterances GitHub App

1. Open the [Utterances GitHub App](https://github.com/apps/utterances) page and click **`Install`**.
2. Grant access to the **public** repository where comment issues should live (private repositories cannot render Utterances threads to visitors).

### Enable Utterances in `_config.yml`

```yaml
# _config.yml
comments:
  provider: utterances # [disqus | giscus | utterances]
  utterances:
    repo: cmsong111/blog # [owner/repo]
    issue_term: pathname # Maps each post's URL path to a GitHub Issue
```

Using `issue_term: pathname` ties each thread to the post's URL path (`/posts/<slug>/`), so editing a post title later will not orphan existing comments.

![Utterances comment widget rendered at the bottom of a Chirpy post](/assets/images/2025-03-02/utterances-comments-widget.png)
_Figure 2. Utterances comment box rendered below a post with GitHub sign-in._

---

## Step 4: Analytics and pageviews (GoatCounter and GA4)

Knowing which posts bring organic search traffic helps decide what to write or update next. Chirpy supports both privacy-friendly pageview counters and full web analytics.

### Lightweight pageviews with GoatCounter

[GoatCounter](https://www.goatcounter.com/) tracks pageviews without tracking cookies or GDPR consent banners, and Chirpy integrates it directly into the post header to display per-post view counts:

```yaml
# _config.yml
analytics:
  goatcounter:
    id: cmsong111 # Your GoatCounter site code

pageviews:
  provider: goatcounter # Displays view counts at the top of each post
```

### Detailed traffic analysis with Google Analytics 4

If you want search query funnels, retention reports, or AdSense integration, you can run GA4 alongside GoatCounter:

```yaml
# _config.yml
analytics:
  google:
    id: G-XXXXXXXXXX # Replace with your GA4 Measurement ID
```

Note that Chirpy only injects analytics scripts when `JEKYLL_ENV=production` is set. You will not see analytics network requests during local `bundle exec jekyll serve` runs, which keeps your own local previews from skewing traffic counts. To verify that the GoatCounter or GA4 script tags actually render before you push, run a production build locally (`JEKYLL_ENV=production bundle exec jekyll build`) and grep for your tracking ID inside `_site/index.html`.

When deciding between running GoatCounter alone or pairing it with GA4, consider what questions you actually need answered. If you only want per-post view counts in the header and a lightweight daily referrer summary without cookie banners, GoatCounter is enough. Add GA4 only if you plan to inspect search landing funnels, compare reader retention across series, or link traffic metrics with Google Search Console and AdSense.

---

## Caveats and verification checklist

A few operational gotchas come up frequently right after editing `_config.yml`:

- **Restart the dev server**: `jekyll serve --livereload` watches Markdown and SCSS files, not `_config.yml`. Stop the server with `Ctrl+C` and start it again to see configuration changes.
- **Check `JEKYLL_ENV=production` before debugging missing scripts**: If analytics or comment widgets appear missing locally, verify how the built HTML looks with `JEKYLL_ENV=production bundle exec jekyll build`.
- **Keep custom domains and SEO separate**: Once the base `_config.yml` works, you can move on to [connecting a custom domain with HTTPS](/en/posts/github-pages-custom-domain-https/), [setting up search consoles and social preview cards](/en/posts/jekyll-seo-search-consoles-social-preview/), or [keeping Chirpy's table of contents expanded](/en/posts/chirpy-toc-always-open/).

### Configuration checklist

- [ ] `lang`, `timezone`, `title`, `tagline`, `description`, and `url` (no trailing slash) set
- [ ] `author`, `social.links`, and `avatar` configured and verified in the sidebar
- [ ] Utterances GitHub App installed on a public repository with `issue_term: pathname`
- [ ] GoatCounter and/or GA4 IDs added and verified in a production build

### References

{% linkpreview "https://jekyllrb.com/docs/configuration/options/" %}
{% linkpreview "https://utteranc.es/" %}
{% linkpreview "https://www.goatcounter.com/" %}
