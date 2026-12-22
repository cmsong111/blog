---
title: "Publish light and dark Swing screenshots on GitHub"
description: "Capture light and dark versions of a Swing screen without opening a window. Use the HTML picture element to show the matching PNG on GitHub."
date: 2026-11-30 00:00:05 +0900
tags: [java, swing, github, documentation]
alt_url: /posts/java-swing-github-theme-screenshots/
---

> I rendered the same Swing screen in light and dark mode without opening a window. GitHub Markdown can use a `<picture>` element to show the PNG that matches the reader's theme.

## Generate a matched pair of screenshots

I keep the restaurant data, filters, selection, and viewport the same across both screenshots. Select a different restaurant and both the highlighted row and the detail panel change. Capture a narrower window and the filter controls can move. Keeping those inputs fixed lets a reader compare colors in the same spots on both images.

The Explore gallery in the Restaurant Information System (RSIS) seeds a temporary database once and uses it for both captures. It calls the same render method twice at 1,440 by 920 pixels and passes the palette explicitly on each call. That makes the images reproducible even on a machine with a different desktop theme. I covered where those colors come from in the [RSIS theme implementation](/en/posts/java-swing-figma-light-dark-theme/). [ExploreScreenGallery source](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/dev/ExploreScreenGallery.java#L67-L95)

```bash
./gradlew exploreGallery componentGallery
```

`exploreGallery` writes `explore-light.png` and `explore-dark.png` to `build/screen-gallery/`. I use those files whenever a README or pull request needs to show the full search workflow and split-pane balance. When the review focuses on individual buttons, filter chips, or hover and disabled states, I use `light.png` and `dark.png` from `componentGallery` in `build/component-gallery/`. Both Gradle tasks run from the test source set with `java.awt.headless=true`, so they execute on Linux CI runners without an X11 display server or virtual framebuffer. Separating the two tasks also keeps feedback fast: tweaking button padding only requires re-rendering the component sheet instead of seeding and drawing the entire screen. [RSIS Gradle tasks](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/build.gradle#L95-L113)

![RSIS Explore in light mode with district filters and restaurant search results](/assets/images/2026-11-30/rsis-explore-light.png)
_Figure 1. The light Explore screenshot at 1,440 by 920 pixels._

![RSIS Explore in dark mode with the same results and selected restaurant](/assets/images/2026-11-30/rsis-explore-dark.png)
_Figure 2. The dark capture keeps the search results, selection, and dimensions from Figure 1._

## Paint a panel into a PNG without a window

Capturing a live desktop window works once, but it breaks down in CI or whenever your desktop theme, DPI scaling, or window decorations differ from the last run. Instead, the gallery builds the screen inside a standalone `JPanel` without creating any top-level `JFrame`. I set the outer panel's exact size, walk down the container tree calling `doLayout()` on each child container, and then paint the hierarchy into a `BufferedImage` with `printAll()`. Calling `setSize()` gives layout managers bounds to work with; walking every nested container ensures labels, scroll panes, and split panes don't remain stuck at `0×0` pixels when painted.

All Swing setup, layout, and painting must run on the Event Dispatch Thread (EDT), even in headless mode. The gallery installs the target palette before constructing any components. It builds the screen in one EDT block and paints it in a second pass so asynchronous placeholders—such as the map panel's no-API-key fallback—settle first. Running two layout passes lets wrapped labels and the split pane converge at the exact capture width. [RSIS capture sequence](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/dev/ExploreScreenGallery.java#L103-L150) · [Java 17 Component.printAll](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/java/awt/Component.html#printAll(java.awt.Graphics))

Save this standalone Java 17 example as `PanelCapture.java` and run it with `-Djava.awt.headless=true` to verify headless PNG export on your machine. It renders a single centered label on light and dark backgrounds into two PNG files without opening a window. When your own screen uses nested panels, apply `doLayout()` recursively down the container tree just like the RSIS gallery does.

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

> Under `-Djava.awt.headless=true`, instantiating a top-level `JFrame` or `JDialog` immediately throws `HeadlessException`, so headless capture must stay strictly within a detached `JPanel` tree. Skipping recursive `doLayout()` on nested containers leaves inner panels at `0×0` and produces blank patches in the PNG. Likewise, pasting an image URL uploaded to a private repository issue into a public README breaks the image for external readers.
{: .prompt-warning }

## Select the image in GitHub Markdown

GitHub deprecated its older `#gh-dark-mode-only` and `#gh-light-mode-only` URL fragments in favor of the standard HTML `<picture>` element. Putting both PNGs in a `screenshots/` folder next to `README.md` lets you reference them with relative paths that stay tied to the branch or tag being viewed. Inside `<picture>`, `<source media="(prefers-color-scheme: dark)">` points to the dark PNG, and the fallback `<img>` serves the light PNG whenever the media query doesn't match. Write one `alt` attribute that describes the actual content visible in both modes, such as the district filters and restaurant list. [GitHub's light and dark image guide](https://github.blog/developer-skills/github/how-to-make-your-images-in-markdown-on-github-adjust-for-dark-mode-and-light-mode/) · [GitHub README relative path rules](https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/customizing-your-repository/about-readmes#relative-links-and-image-paths-in-markdown-files)

```html
<picture>
  <source media="(prefers-color-scheme: dark)"
          srcset="./screenshots/explore-dark.png">
  <img src="./screenshots/explore-light.png"
       alt="RSIS restaurant search with district filters and results">
</picture>
```

For PNGs attached to an issue or pull request, copy the URLs GitHub inserts in the editor, placing the dark URL in `srcset` and the light URL in `src`. Both hosting options have trade-offs: committing PNGs into the repository keeps images versioned alongside the code and guaranteed to load on every branch, at the cost of adding binary blobs to Git history; hosting via issue attachments keeps the repository lean, but requires checking visibility permissions if the original issue lives in a private repository. [GitHub file attachment documentation](https://docs.github.com/en/get-started/writing-on-github/working-with-advanced-formatting/attaching-files)

RSIS chooses its palette once at startup, whereas GitHub swaps between the two pre-rendered PNGs whenever the viewer toggles GitHub's own appearance setting or switches OS-level dark mode. Because the browser handles `<source media="(prefers-color-scheme: dark)">` directly, you can verify the `<picture>` markup in GitHub's preview tab even with the Swing app closed.

## Choose what a screenshot can verify

Headless panel rendering is fast and deterministic, which makes it ideal for CI checks and README previews. Its trade-off is that a detached `JPanel` doesn't have an OS window frame, active keyboard focus owner, or heavyweight popup windows. Knowing where headless capture stops saves time when deciding which method to use:

| What I need to show | Capture method |
| --- | --- |
| The same layout across palettes, or a seeded empty state | Headless gallery |
| Native window decoration, live focus, or a popup opening | Screenshot or recording from the desktop app |
| A direct comparison of the two palettes | Side-by-side screenshots in the article |

If the goal is to demonstrate a dropdown menu opening, a hover tooltip, or a focus ring moving from a filter chip to a search result, launch the real desktop app and capture it live—a headless `JPanel` never receives native OS focus events. For a README image pair, preview the Markdown on GitHub and toggle your account appearance between light and dark. When an image fails to appear, open its raw file URL directly before touching the `<source>` media query—that immediately separates broken relative paths or repository visibility issues from HTML syntax mistakes. Also verify the PNG dimensions with a quick viewer check so both themes align cleanly when GitHub swaps them without causing layout jumps.

## Check both themes before sharing

- [ ] Capture both images with the same seed data, viewport (`1,440 × 920`), and selected restaurant.
- [ ] Verify that recursive `doLayout()` ran cleanly and no nested panel rendered blank or clipped.
- [ ] Check that the intended reader can open both URLs and that `<img>` displays the light PNG as a fallback.
- [ ] Toggle light and dark appearance on the rendered GitHub page to confirm the image swaps and the `alt` text fits both views.

{% linkpreview "https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/java/awt/Component.html" %}
{% linkpreview "https://github.blog/developer-skills/github/how-to-make-your-images-in-markdown-on-github-adjust-for-dark-mode-and-light-mode/" %}
