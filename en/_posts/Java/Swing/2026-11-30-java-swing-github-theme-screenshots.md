---
title: "Publish light and dark Swing screenshots on GitHub"
description: "Render matching Swing screenshots without opening a window, then choose the light or dark image in GitHub Markdown with the picture element."
date: 2026-11-30 00:00:05 +0900
tags: [java, swing, github, documentation]
alt_url: /posts/java-swing-github-theme-screenshots/
---

> I render one Swing screen twice with the same data and dimensions, then let GitHub choose which PNG it displays. The capture code runs without opening a desktop window.

## Generate a matched pair of screenshots

For a useful light and dark comparison, I keep the restaurant data, filters, and window size fixed. A different selected row can change half the picture before a reader sees any difference in the palette. A narrow capture can also move the filter controls. I want both images to tell the same story.

The Restaurant Information System (RSIS) uses a temporary seeded database for the explore gallery. It passes explicit light and dark palettes into the same capture routine. Both initial explore screenshots are 1,440 by 920 pixels. This setup gives the capture routine control over which palette to use, even on a desktop with a different appearance setting. The [RSIS theme implementation](/en/posts/java-swing-figma-light-dark-theme/) covers how these palettes are assembled. [ExploreScreenGallery source](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/dev/ExploreScreenGallery.java#L67-L95)

```bash
./gradlew exploreGallery componentGallery
```

The explore task writes `explore-light.png` and `explore-dark.png` under `build/screen-gallery/`. The component task writes `light.png` and `dark.png` under `build/component-gallery/`. I use the former when layout matters and the latter when I need to document individual widgets or states. Both Gradle tasks set `java.awt.headless=true` and run from the test source set. [RSIS Gradle tasks](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/build.gradle#L95-L113)

![Light RSIS Explore screenshot for the GitHub Markdown example](/assets/images/2026-11-30/rsis-explore-light.png)
_Figure 1. The gallery renders the light image at 1440×920._

![Dark RSIS Explore screenshot at the same dimensions](/assets/images/2026-11-30/rsis-explore-dark.png)
_Figure 2. The dark capture uses the same Explore screen state and dimensions. Both images can go into the Markdown example below._

## Paint a panel into a PNG without a window

The gallery builds its content under a standalone `JPanel`. I give that panel explicit bounds, lay out its child containers, and call `printAll()` with the graphics context of a `BufferedImage`. The layout pass supplies the bounds that children would ordinarily receive while showing the window. Without that pass, a label or nested panel can still have a width of zero when the image is painted.

Run the Swing setup, layout, and painting on the event dispatch thread. The full explore gallery applies its theme before building components. It creates the screen in one EDT call and paints it in a later call, after the keyless map state has been applied. The gallery also runs layout twice so the wrapped labels and split pane can settle at the selected width. [RSIS capture sequence](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/dev/ExploreScreenGallery.java#L103-L150) · [Java 17 Component.printAll](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/java/awt/Component.html#printAll(java.awt.Graphics))

Save this small Java 17 example as `PanelCapture.java` to try the same painting path without the application. It renders two panels with the same bounds and label. For a larger component tree, walk each child container and call `doLayout()`, as the gallery does.

```java
import java.awt.*;
import java.awt.image.BufferedImage;
import java.io.File;
import java.io.IOException;
import java.io.UncheckedIOException;
import javax.imageio.ImageIO;
import javax.swing.*;

class PanelCapture {
    public static void main(String[] args) throws Exception {
        SwingUtilities.invokeAndWait(() -> {
            capture("explore-light.png", Color.WHITE, Color.BLACK);
            capture("explore-dark.png", new Color(32, 35, 40), Color.WHITE);
        });
    }

    private static void capture(String file, Color background, Color foreground) {
        JPanel panel = new JPanel(new BorderLayout());
        panel.setBackground(background);
        JLabel label = new JLabel("Restaurants", SwingConstants.CENTER);
        label.setForeground(foreground);
        panel.add(label);
        panel.setSize(640, 320);
        panel.doLayout();

        var image = new BufferedImage(640, 320, BufferedImage.TYPE_INT_RGB);
        Graphics2D graphics = image.createGraphics();
        try {
            panel.printAll(graphics);
        } finally {
            graphics.dispose();
        }
        try {
            ImageIO.write(image, "png", new File(file));
        } catch (IOException e) {
            throw new UncheckedIOException(e);
        }
    }
}
```

```bash
java -Djava.awt.headless=true PanelCapture.java
```

## Select the image in GitHub Markdown

I put the PNGs in a directory next to the README and add one HTML `picture` element. The `source` supplies a dark image when its media condition matches. The `img` supplies the light image as the default and carries a single description for the shared screen content. Keep the description about the screen itself so it makes sense whichever PNG is shown. [GitHub's light and dark image guide](https://github.blog/developer-skills/github/how-to-make-your-images-in-markdown-on-github-adjust-for-dark-mode-and-light-mode/) · [GitHub README relative path rules](https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/customizing-your-repository/about-readmes#relative-links-and-image-paths-in-markdown-files)

```html
<picture>
  <source media="(prefers-color-scheme: dark)"
          srcset="./screenshots/explore-dark.png">
  <img src="./screenshots/explore-light.png"
       alt="RSIS restaurant search with district filters and results">
</picture>
```

For an issue or pull request with attached PNGs, copy the image URLs that GitHub inserts in the editor. Put the uploaded dark URL in `srcset` and the uploaded light URL in `src`. Check the links with the audience in mind. An image uploaded in a private context may be inaccessible to a reader of a public document. I replace the two relative paths with the copied URLs, leaving the media condition and alt text in place. [GitHub file attachment documentation](https://docs.github.com/en/get-started/writing-on-github/working-with-advanced-formatting/attaching-files)

This rendering choice belongs to the GitHub page. RSIS chooses its own appearance at startup. The displayed image is one of two pre-rendered assets that GitHub can show while a reader browses the repository, even if the Swing application is closed.

## Choose what a screenshot can verify

| What I need to show | Capture method |
| --- | --- |
| The same layout across palettes, or a seeded empty state | Headless gallery |
| Native window decoration, live focus, or a popup opening | Screenshot or recording from the desktop app |
| The visual differences between both palettes at once | Put the screenshots side by side in the article |

The headless gallery can paint a view and its loaded state. Use a running desktop session to check keyboard traversal and native window presentation. For a paired README image, verify it in the GitHub preview and then flip between light and dark on the rendered page. If a path is wrong, opening each image directly is a faster check than editing the media query.

## Check both themes before sharing

- [ ] I used the same dataset, viewport, and selection for both images.
- [ ] The light fallback and the dark source both load for the intended reader.
- [ ] The selected image changes with the appearance on the rendered GitHub page.
- [ ] The alt text describes what the two screenshots have in common.
