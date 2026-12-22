---
title: "Six APIs for placeholder images and profile avatars"
description: "Choose a placeholder image API for avatars, feed thumbnails, wireframes, or domain icons, with sample URLs that keep test layouts easy to reproduce."
date: 2024-09-02 12:00:00 +0000
tags: [rest-api, mock-data, assets]
alt_url: /posts/image-dummy-api/
---

> I use placeholder image endpoints to test avatar sizes, thumbnails, and card layouts before the application has real uploads. The choice depends on whether the test needs a predictable identity, a named image size, or a realistic photograph.

## 1. DiceBear for repeatable illustrated avatars

When you build a backend API or collaborate on a frontend layout before real user uploads exist, realistic mock images expose spacing, aspect ratio, and alignment bugs much faster than blank boxes. Instead of uploading test assets into local folders or an S3 bucket on every project, you can generate them on the fly through URL parameters.

[DiceBear](https://www.dicebear.com/how-to-use/http-api/) is my default choice for illustrated profile avatars because it generates images **deterministically** from a seed. Passing the same style, API version, and seed always returns the exact same avatar. That consistency matters when a user appears in a feed list, a comment thread, and a profile detail screen at the same time. Because the request hits a third-party server, I pass an opaque test UUID or non-sensitive fixture ID rather than a real email address.

> `https://api.dicebear.com/9.x/{style}/{svg|png}?seed={seed}`
{: .prompt-info }

| Style | Typical use | Example |
| :--- | :--- | :--- |
| **Lorelei** | Clean illustrated portrait for general user profiles | [Open sample](https://api.dicebear.com/9.x/lorelei/svg?seed=Namju&size=72) |
| **Bottts** | Modular robot illustration for bots and system accounts | [Open sample](https://api.dicebear.com/9.x/bottts/svg?seed=Namju&size=72) |
| **Avataaars** | Flat cartoon portrait for casual community apps | [Open sample](https://api.dicebear.com/9.x/avataaars/svg?seed=Namju&size=72) |
| **Notionists** | Monochrome sketch style for minimal productivity UIs | [Open sample](https://api.dicebear.com/9.x/notionists/svg?seed=Namju&size=72) |
| **Identicon** | Geometric hash pattern similar to GitHub defaults | [Open sample](https://api.dicebear.com/9.x/identicon/svg?seed=Namju&size=72) |
| **Initials** | Compact text initials badge | [Open sample](https://api.dicebear.com/9.x/initials/svg?seed=Namju&size=72) |

In a Kotlin and Spring Boot prototype, you can assign a default avatar URL when seeding test users who haven't uploaded a profile photo yet. Notice that the snippet uses the opaque `id` as the seed rather than leaking personal fields.

```kotlin
data class User(
    val id: java.util.UUID,
    val email: String,
    val nickname: String,
    // Use a stable avatar for a test user without a profile image
    val profileImageUrl: String = "https://api.dicebear.com/9.x/lorelei/svg?seed=$id"
)
```

DiceBear serves both `.svg` and `.png` by changing the path segment. Use SVG when the avatar scales across responsive cards and high-DPI screens, and switch to PNG when an older client or email template requires a raster format. Query parameters such as `backgroundColor=b6e3f4,c0aede` and `radius=50` let you adjust background palettes and circular rounding without touching CSS.

## 2. UI Avatars for text-based initials badges

[UI Avatars](https://ui-avatars.com/) turns a display name or nickname into a crisp initials badge, similar to the default avatars in Slack or Notion. When an interface calls for a quiet, typography-first look without illustrations, initials keep dense tables and member pickers easy to scan.

> `https://ui-avatars.com/api/?name={Name}&background={color}&color={fontColor}&rounded=true`
{: .prompt-info }

| Variant | Example |
| :--- | :--- |
| **Default English initials** | [Open sample](https://ui-avatars.com/api/?name=Namju+Kim&size=64) |
| **Round with a random background** | [Open sample](https://ui-avatars.com/api/?name=Namju+Kim&rounded=true&background=random&size=64) |
| **Korean initial with explicit colors** | [Open sample](https://ui-avatars.com/api/?name=%ED%99%8D%EA%B8%B8%EB%8F%99&rounded=true&background=0D8ABC&color=fff&size=64) |

UI Avatars handles non-Latin scripts cleanly as well—passing a Korean name extracts the first syllable without garbled glyphs. Add `rounded=true` for a circular badge, `bold=true` to increase contrast at small sizes, and always URL-encode spaces or non-ASCII characters in query strings.

## 3. Lorem Picsum for photos and thumbnails

[Lorem Picsum](https://picsum.photos/) serves real Unsplash photography cropped to whatever width and height you specify in the path. I reach for it when prototyping blog feeds, e-commerce product grids, and media galleries where real photographic texture makes card padding and text overlays much easier to evaluate.

> `https://picsum.photos/{width}/{height}`<br>
> `https://picsum.photos/id/{id}/{width}/{height}`<br>
> `https://picsum.photos/seed/{seed}/{width}/{height}`
{: .prompt-info }

| Request | Result |
| :--- | :--- |
| [250 × 160](https://picsum.photos/250/160) | Random landscape thumbnail |
| [160 × 160](https://picsum.photos/160) | Random square thumbnail (height omitted) |
| [ID 237 at 250 × 160](https://picsum.photos/id/237/250/160) | Fixed photo by numeric ID (a dog) |
| [Seed spring at 250 × 160](https://picsum.photos/seed/spring/250/160) | Fixed photo selected by a deterministic seed string |

Append `?grayscale` for monochrome cards or `?blur` when testing frosted overlays and background banners. During layout reviews, prefer `/id/{id}` or `/seed/{seed}` over the random endpoint so refreshing the page doesn't swap the photo and mask a CSS regression.

## 4. Placehold.co for UI wireframes and dimension slots

During early wireframing—before final photography or banner crops exist—seeing the exact pixel dimensions inside the box is more useful than a random photo. After `via.placeholder.com` became unreliable, [Placehold.co](https://placehold.co/) became the fast, dependable replacement.

> `https://placehold.co/{width}x{height}/{backgroundColor}/{textColor}?text={customText}`
{: .prompt-info }

| Variant | Example |
| :--- | :--- |
| **Basic dimension box** | [240 × 120](https://placehold.co/240x120) |
| **Custom text label in PNG** | [Main Banner](https://placehold.co/240x120/png?text=Main+Banner) |
| **Dark-theme color pair** | [Card View](https://placehold.co/240x120/212529/ffffff?text=Card+View) |

Pass hex colors without the `#` prefix (`212529/ffffff`) to match light and dark themes. Placehold.co returns lightweight SVG by default, and you can append `.png`, `.webp`, or `.jpg` whenever a downstream library requires a specific raster format.

## 5. Pravatar for photographic profile portraits

Illustrations and initials don't always reveal how a circular mask or `object-fit: cover` behaves on real human faces. [Pravatar](https://pravatar.cc/) returns real portrait photographs sized to the pixel value in the path.

> `https://i.pravatar.cc/{size}?img={id}`
{: .prompt-info }

| Variant | Example |
| :--- | :--- |
| **Random portrait** | [250 px random](https://i.pravatar.cc/250) |
| **Fixed portrait (`img=1..70`)** | [250 px fixed ID 12](https://i.pravatar.cc/250?img=12) |

Pass `?img=` with an integer from `1` to `70` to pin a specific portrait across test runs. Pinning the ID makes it obvious if a change to avatar sizing or border radius shifts the crop unexpectedly.

## 6. Google Favicon API for domain icons

Partner lists, OAuth provider buttons (Google, GitHub, Naver, Kakao), and link preview cards often need a recognizable icon for an external domain.

> `img.logo.dev/{domain}` now requires an API token, so unauthenticated requests fail with `404 Not Found` or an invalid-token error.
{: .prompt-warning }

When you need a quick domain icon without managing API keys, Google's favicon endpoint accepts a domain and pixel size (`sz=32`, `64`, or `128`) and serves cached icons over Google's global CDN.

> `https://www.google.com/s2/favicons?domain={domain}&sz={size}`
{: .prompt-info }

For example, `https://www.google.com/s2/favicons?domain=github.com&sz=128` fetches GitHub's icon, and the same pattern works for [Google](https://www.google.com/s2/favicons?domain=google.com&sz=128), [Naver](https://www.google.com/s2/favicons?domain=naver.com&sz=128), and [Apple](https://www.google.com/s2/favicons?domain=apple.com&sz=128). Keep in mind that some sites only publish a 16 px or 32 px favicon regardless of the `sz` parameter, so always pair it with a local fallback icon.

## 7. Choosing an endpoint and when not to use one

| Test fixture | Recommended API | Key strength |
| :--- | :--- | :--- |
| **Illustrated member avatar** | **DiceBear** (`lorelei`, `bottts`) | Deterministic style and seed, SVG and PNG support |
| **Initials badge** | **UI Avatars** | Clean text-first avatar with Korean character support |
| **Photographic profile** | **Pravatar** | Real human portraits with pinned `img` IDs |
| **Feed or product thumbnail** | **Lorem Picsum** | Custom aspect ratios, grayscale/blur, fixed ID or seed |
| **Wireframe or banner slot** | **Placehold.co** | Explicit pixel labels, custom hex colors, tiny SVG payloads |
| **Partner or domain icon** | **Google Favicon API** | No API key required, served via global CDN |

### When not to use external placeholder APIs

Public image endpoints speed up local development and staging demos, but they are the wrong tool in three situations:

1. **Never hotlink them in production**: Free public endpoints can apply rate limits (`429 Too Many Requests`), change URL policies, or go down without notice. Host production fallback avatars and default thumbnails on your own CDN or inside static application assets.
2. **Never send PII in `seed` or query parameters**: Passing real customer emails, full names, or phone numbers in a URL leaks personal data into third-party access logs. Use hashed values or opaque test UUIDs instead.
3. **Avoid external dependencies in CI visual regression tests**: Network jitter or upstream image changes can flake automated screenshot diffs. Commit a small set of licensed local fixture images—or generate local SVGs—for deterministic CI runs.

> Hotlinking free placeholder services in production exposes your UI to rate limits, CORS changes, and third-party outages. Keep these URLs strictly in local or staging seed data and serve production defaults from your own storage.
{: .prompt-warning }

### Practical checklist

- [ ] External placeholder URLs are restricted to local development or staging fixtures and never hotlinked as production fallback assets.
- [ ] `seed` and `name` parameters receive opaque test IDs or hashes instead of real customer emails or personal names.
- [ ] Layout comparisons and screenshot checks use fixed `id`/`seed` parameters or local fixture files instead of random endpoints.
- [ ] Domain icons fetched from Google's favicon endpoint include a frontend `onError` fallback for missing or low-resolution icons.

{% linkpreview "https://www.dicebear.com/how-to-use/http-api/" %}

{% linkpreview "https://picsum.photos/" %}

{% linkpreview "https://placehold.co/" %}
