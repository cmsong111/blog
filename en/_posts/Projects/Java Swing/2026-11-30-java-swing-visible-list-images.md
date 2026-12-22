---
title: "Load thumbnails for visible rows in a Swing list"
description: "Request thumbnails for the rows you can see in a Swing list, share downloads across rows, and repaint each tile as its image arrives."
date: 2026-11-30 00:00:09 +0900
tags: [java, swing, caching, performance]
alt_url: /posts/java-swing-visible-list-images/
---

> In RSIS, you can read restaurant names and addresses and scroll before the photos arrive. I request thumbnails for visible rows and have the cell renderer draw the cached image or a placeholder.

> The example uses Java 17, Swing `JList`, and the OkHttp image service in RSIS `refactor-v2`.
{: .prompt-info }

## Show the list while photos load {#let-the-list-exist-before-its-photos}

Restaurant names and addresses come from the local database. The photos come from a remote server, so I let people browse as soon as the page of results is ready. Each row reserves room for a thumbnail and shows a storefront icon until the image arrives. When the photo replaces the icon, the text stays in place and the row keeps its height.

Swing asks the cell renderer for a component to paint each row. RSIS reuses the same renderer for several rows. A scroll, a resize, or a focus change can all repaint the list. If the renderer starts a download each time it paints, those routine events can trigger extra requests. Reading a photo synchronously in that code would also block the event dispatch thread (EDT). [Java 17 JList](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/JList.html)

## Subscribe to the URLs in the viewport

When the list opens, it listens for viewport changes. Several notifications can arrive before the EDT runs the next refresh. A flag keeps them from scheduling extra work. The refresh reads the first and last visible indices and gathers the URLs between them. If two visible rows share a URL, the list subscribes once.

When the visible range changes, I keep the existing subscriptions for URLs still in view. I close subscriptions for URLs that have scrolled out and start new ones for the URLs that have scrolled in. When the user leaves the list to open details, I close the image subscriptions and [keep the list and its viewport for the return trip](/en/posts/java-swing-restore-list-state/).

`RestaurantList.refreshVisibleImages()` registers a callback for each new URL. When an image arrives, the list looks up which visible rows currently use that URL. A row index captured at the start of the request could point to another restaurant by then.

```java
urls.forEach(url -> visibleImages.computeIfAbsent(url,
        key -> images.loadAsync(key, IMAGE_PIXELS, IMAGE_PIXELS, ImageService.Priority.VISIBLE, result -> {
            if (result.isPresent()) {
                repaintImageRows(key);
            }
        })));
```

`repaintImageRows()` reads the current visible range, checks each row's URL, and passes the bounds of each match to `repaint()`. At render time, each row reads the cached photo for the URL it currently displays. [RSIS viewport and repaint code](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/widget/RestaurantList.java#L137-L198)

## Read thumbnails from the in-memory cache {#give-painting-a-memory-only-path}

The list paints a square tile 44 logical pixels wide and requests an 88×88 thumbnail so the image stays sharp on 2x HiDPI displays without decoding a full-resolution photo inside the list. The image service downloads and decodes photos on worker threads, then stores the resized images in memory. The renderer uses `getCachedSync()` to look up the URL and dimensions directly from that cache. A cache miss leaves the storefront icon in the same tile.

A missing or invalid photo still leaves a usable row. You can read the address and open the restaurant details while the icon is in place. [RSIS cell renderer](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/widget/RestaurantList.java#L247-L270) · [RSIS memory lookup](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/infrastructure/media/DefaultImageService.java#L55-L60)

> Warning: Never trigger network or disk I/O inside `ListCellRenderer.getListCellRendererComponent()`. Swing invokes the renderer on the EDT on every scroll, hover, and focus change. Likewise, never repaint a row index captured when the request started—sorting or filtering can move items while the download is in flight, so always resolve which visible rows currently match the completed URL before calling `repaint()`.
{: .prompt-warning }

## Share downloads and cache each rendered size

A single URL can serve the list and a larger tile in the detail view. I use the URL to look up a download that's already in progress. A request for a second size can join that download. The service decodes both sizes from the bytes it received and caches each image under `(URL, width, height)`. Each view can then find the thumbnail at the dimensions it asked for.

The callback runs on the service's UI executor. RSIS supplies `SwingUtilities::invokeLater` to post that callback to the EDT. The service checks whether the subscription is still open when the callback runs, since the row may have scrolled out while it waited. A shared download continues as long as it has another subscriber. When the last subscription closes, the service removes queued work or attempts to cancel the active HTTP call. [RSIS image service](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/infrastructure/media/DefaultImageService.java#L62-L117) · [Application wiring](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/RsisApplication.java#L225-L239)

| Image source | Strategy | Cost |
| --- | --- | --- |
| A few small assets shipped with the app | Load once and reuse | Little benefit from tracking the viewport |
| Remote photos in a long list | Request images in the visible range | Placeholders can appear during a fast scroll |
| Thumbnails should appear soon after scrolling | Prefetch a few rows around the viewport | Background work uses bandwidth and cache capacity |

I request images for the visible rows first. Loading only the visible range minimizes wasted bandwidth and memory, at the cost of briefly showing placeholder icons during a fast scroll. If you add prefetching to hide that gap, bound how many off-screen requests can queue and give them lower priority so thumbnails already on screen are never starved. Caching each decoded `(URL, width, height)` separately speeds up painting across list and detail views, but it also multiplies memory use per image, so pair it with an explicit cache capacity limit. For a few small icons shipped with the app, skip the remote pipeline altogether and load them once from resources.

![Placeholder icons remain visible after scrolling while the thumbnail response is blocked](/assets/images/2026-11-30/rsis-list-images-pending.png)
_Figure 1. I scrolled to the bottom of the list while the local test server held the thumbnail responses. The rows still show storefront icons._

![The same visible rows now show thumbnails returned by the local server](/assets/images/2026-11-30/rsis-list-images-loaded.png)
_Figure 2. Once the server answered, the same rows showed thumbnails. The server received one request for the URL shared by the last two rows._

## Verify the requests and then watch the list

An RSIS test holds one MockWebServer response open while two calls request the same URL at different sizes. It checks that the server receives one HTTP request and that both returned images match their requested dimensions. The test also closes a third subscription before releasing the response and confirms that the canceled subscriber receives no callback on the UI executor.

```bash
./gradlew test --tests '*DefaultImageServiceTest'
```

To see the behavior in a window, point two list rows at the same image on a local server and hold the response. Check that the text appears, then scroll down while the photos are still loading. Let the server respond and watch the tiles currently on screen. Scroll back to see whether the list already has a cached thumbnail. The Explore gallery uses `ImageService.NONE`, so use an app or test window with the real image service wired in. [RSIS image test](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/infrastructure/media/DefaultImageServiceTest.java#L34-L68) · [RSIS gallery setup](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/dev/ExploreScreenGallery.java#L103-L120)

- [ ] A missing image leaves a placeholder and preserves row size.
- [ ] The renderer reads thumbnails from memory, with no network or disk I/O.
- [ ] Viewport updates release stale subscriptions and repaint current rows.
- [ ] Check how many times the shared URL was downloaded and whether each requested size is cached.

{% linkpreview "https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/JList.html" %}

{% linkpreview "https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/ListCellRenderer.html" %}
