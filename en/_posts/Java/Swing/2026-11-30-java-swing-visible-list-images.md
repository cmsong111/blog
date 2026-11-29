---
title: "Load thumbnails for visible rows in a Swing list"
description: "Derive image requests from the visible rows of a Swing list, coalesce duplicate loads, and repaint only the affected rows when thumbnails arrive."
date: 2026-11-30 00:00:09 +0900
tags: [java, swing, caching, performance]
alt_url: /posts/java-swing-visible-list-images/
---

> In RSIS, the restaurant list displays names and addresses before its photos arrive. I derive thumbnail requests from the viewport and let the cell renderer draw either a cached image or a placeholder.

> The implementation uses Java 17, Swing `JList`, and the OkHttp image service in RSIS `refactor-v2`.
{: .prompt-info }

## Let the list exist before its photos

The local database can return a page of restaurant names and addresses before a remote image host responds. I want the user to browse that page as soon as the data is available. Each row reserves a fixed tile for the image and draws a store icon while the thumbnail is missing. Swapping the icon for the photo leaves the text and row height in place.

A Swing list obtains a component from its cell renderer to paint a cell. In RSIS the renderer instance is reused for different rows. Painting can happen after scrolling, selecting a row, resizing the frame, or changing focus. If painting started a download, incidental repaints could generate extra work. Synchronous I/O in that path would also block the event dispatch thread (EDT). A cached image lookup leaves the renderer with a small, predictable job. [Java 17 JList](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/JList.html)

## Subscribe to the URLs in the viewport

The list attaches a change listener when the screen opens. It coalesces repeated notifications while a refresh is already queued, then reads the current first and last visible indices in the next EDT task. It collects URLs only from the rows in that range. Two visible restaurants that share a URL produce one subscription at the list level.

Each refresh compares the new URL set with its previous subscriptions. It closes subscriptions for URLs that left the viewport and starts new ones only for URLs that entered. The [return path from restaurant details](/en/posts/java-swing-restore-list-state/) keeps the list and viewport alive while closing active image subscriptions when the card is hidden.

In `RestaurantList.refreshVisibleImages()`, the subscription's completion callback asks the list to repaint current rows for its URL. A saved index could point to a different restaurant by the time the response arrives.

```java
urls.forEach(url -> visibleImages.computeIfAbsent(url,
        key -> images.loadAsync(key, IMAGE_PIXELS, IMAGE_PIXELS, ImageService.Priority.VISIBLE, result -> {
            if (result.isPresent()) {
                repaintImageRows(key);
            }
        })));
```

RSIS recalculates visibility in `repaintImageRows()`, checks the current URL, and passes the matching cell bounds to `repaint()`. A photo that completed during a fast scroll won't be painted into an unrelated row. [RSIS viewport and repaint code](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/widget/RestaurantList.java#L137-L198)

## Give painting a memory-only path

The list draws the tile at 44 logical pixels and requests an 88-pixel square thumbnail. Downloading and decoding run in the image service on worker threads. Once the image is available, the renderer calls `getCachedSync()` to look up the prepared size. This method only reads the in-memory cache. On a miss, the renderer paints a store icon in the same tile.

When a photo is missing or invalid, the placeholder gives the row a complete layout. Users can still read the address and open the detail view. [RSIS cell renderer](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/widget/RestaurantList.java#L247-L270) · [RSIS memory lookup](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/infrastructure/media/DefaultImageService.java#L55-L60)

## Share downloads and cache each rendered size

The same photo can appear in the list and in a larger detail tile. I use the URL to identify an in-flight download. While the download is active, subscribers for other sizes can join it. The worker decodes the requested sizes from those downloaded bytes and caches each result under `(URL, width, height)`. One response can therefore supply the two tiles at their respective dimensions.

The service delivers a result through its UI executor. In the running app that executor posts to Swing with `SwingUtilities::invokeLater`. It checks cancellation again when the callback runs, since a listener may have closed after the callback entered the EDT queue. Closing one subscription leaves the shared download available to other subscribers. Closing the last one lets the service remove a queued job or attempt to cancel its active HTTP call. [RSIS image service](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/infrastructure/media/DefaultImageService.java#L62-L117) · [Application wiring](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/RsisApplication.java#L225-L239)

| Image source | Strategy | Cost |
| --- | --- | --- |
| A few small assets shipped with the app | Load once and reuse | Little benefit from tracking the viewport |
| Remote photos in a long list | Request images in the visible range | Placeholders can appear during a fast scroll |
| Remote photos where early arrival matters | Prefetch a small range around the viewport | Background work competes for bandwidth and cache capacity |

I start with visible rows. Prefetching makes sense when you can bound the extra work and give the currently visible range priority. For a few bundled icons, the subscription machinery adds coordination to resources that are already cheap to reuse.

![Placeholder icons remain visible after scrolling while the thumbnail response is blocked](/assets/images/2026-11-30/rsis-list-images-pending.png)
_Figure 1. The list reaches the bottom rows while the local thumbnail server holds the responses._

![The same visible rows now show thumbnails returned by the local server](/assets/images/2026-11-30/rsis-list-images-loaded.png)
_Figure 2. Once the server releases the responses, thumbnails fill the visible rows. The server records one request for the URL shared by the final two rows._

## Verify the requests and then watch the list

The RSIS test uses MockWebServer to hold one download open while two different sizes subscribe. It checks the dimensions of both results and that the server receives one request. It also closes a third subscription before the release and checks that this listener receives no callback.

```bash
./gradlew test --tests '*DefaultImageServiceTest'
```

For a visual check, use a local test server with a deliberate response delay and point two list rows at the same image. Check that text appears immediately, scroll while the photos are pending, and watch which visible tiles update once the server responds. Scroll back to see how a cached thumbnail behaves. The existing explore gallery uses `ImageService.NONE`, so run an image-enabled application or reproduction window for this check. [RSIS image test](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/infrastructure/media/DefaultImageServiceTest.java#L34-L68) · [RSIS gallery setup](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/dev/ExploreScreenGallery.java#L103-L120)

- [ ] A missing image leaves a placeholder and preserves row size.
- [ ] The renderer reads prepared memory without network or disk I/O.
- [ ] Viewport updates release stale subscriptions and repaint current rows.
- [ ] Tests verify both duplicate downloads and size-specific cached results.
