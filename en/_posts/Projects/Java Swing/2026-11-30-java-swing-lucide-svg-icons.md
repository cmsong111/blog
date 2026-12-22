---
title: "Render Lucide SVG icons in Java Swing with JSVG"
description: "Render bundled Lucide SVGs as Swing icons with JSVG. Apply theme colors and reuse the parsed document when you draw an icon at a different size."
date: 2026-11-30 00:00:02 +0900
tags: [java, swing, assets]
alt_url: /posts/java-swing-lucide-svg-icons/
---

> RSIS draws one Lucide search icon in two theme colors. I bundle the SVG with the app and use JSVG to draw it through Swing’s `Icon` interface.

The example uses Java 17 and JSVG 2.2.0. RSIS bundles the Lucide 1.82.0 SVGs that appear in the app. [RSIS version catalog](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/gradle/libs.versions.toml#L15) · [RSIS icon inventory](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/resources/icons/lucide/README.md)

## Ship one search SVG

When I switch palettes, the search field changes its background and text color, and the magnifier needs to follow suit. Shipping separate PNGs for light, dark, and multiple display scales quickly multiplies asset files for a single UI glyph. Lucide sets the search SVG’s stroke to `currentColor`, so replacing that token with the palette’s secondary text color before parsing lets one bundled SVG serve both themes cleanly. [Bundled search.svg](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/resources/icons/lucide/search.svg) · [SearchField.applyTheme](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/base/SearchField.java#L94-L104)

| Asset requirement | Choice |
| --- | --- |
| A static picture with one color and size | PNG loaded with `ImageIcon` |
| A stroke icon drawn at several sizes and theme colors | A bundled SVG wrapped in a Swing `Icon` |
| A restaurant photo loaded at runtime | A raster image and an image loader or cache |

I put `search.svg` under `src/main/resources/icons/lucide/`. With Gradle's standard resources layout, the resulting JAR exposes the file at `/icons/lucide/search.svg`. Loading it from the classpath works regardless of the current working directory and avoids fragile filesystem paths. Because Lucide icons are third-party assets, I also bundle the copyright and license notices alongside the SVGs in the JAR. [RSIS bundled notices](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/resources/icons/lucide/LICENSE) · [Lucide license](https://lucide.dev/license)

## Connect JSVG to Swing Icon

Put the SVG at the resource path above and save this configuration as `build.gradle`. For a new directory, also save `rootProject.name = 'lucide-demo'` in `settings.gradle`. The application plugin supplies the run task and puts JSVG and the resources on the classpath. I picked JSVG over heavier SVG toolkits like Apache Batik because RSIS only needs fast rendering of simple monochrome UI glyphs, and JSVG renders directly onto Swing's `Graphics2D` through a compact `ViewBox` API without pulling in a full XML/DOM stack. [JSVG 2.2.0 release](https://github.com/weisJ/jsvg/releases/tag/v2.2.0)

```groovy
plugins {
    id 'application'
}

repositories {
    mavenCentral()
}

dependencies {
    implementation 'com.github.weisj:jsvg:2.2.0'
}

application {
    mainClass = 'LucideDemo'
}
```

Save this Java file as `src/main/java/LucideDemo.java` and run `gradle run` on a machine with a display. The window shows the light and dark samples side by side. Both use a standard Swing text field, so you can compare the magnifier against the two backgrounds. Type a query and press the magnifier button to display it below the field.

```java
import com.github.weisj.jsvg.SVGDocument;
import com.github.weisj.jsvg.parser.LoaderContext;
import com.github.weisj.jsvg.parser.SVGLoader;
import com.github.weisj.jsvg.view.ViewBox;
import java.awt.*;
import java.io.*;
import java.nio.charset.StandardCharsets;
import java.util.Objects;
import javax.swing.*;

public class LucideDemo {
    public static void main(String[] args) throws IOException {
        String svg;
        try (InputStream in = Objects.requireNonNull(
                LucideDemo.class.getResourceAsStream("/icons/lucide/search.svg"),
                "Missing search.svg")) {
            svg = new String(in.readAllBytes(), StandardCharsets.UTF_8);
        }

        Icon light = icon(svg, "#505e55", 20);
        Icon dark = icon(svg, "#b5c7bd", 20);
        SwingUtilities.invokeLater(() -> show(light, dark));
    }

    private static void show(Icon light, Icon dark) {
        JPanel samples = new JPanel(new GridLayout(1, 2));
        samples.add(sample(light, new Color(0xffffff), new Color(0x162820)));
        samples.add(sample(dark, new Color(0x17241e), new Color(0xeef4f0)));

        JFrame frame = new JFrame("Lucide search icon");
        frame.setDefaultCloseOperation(WindowConstants.EXIT_ON_CLOSE);
        frame.setContentPane(samples);
        frame.pack();
        frame.setLocationByPlatform(true);
        frame.setVisible(true);
    }

    private static JPanel sample(Icon icon, Color background, Color foreground) {
        JTextField query = new JTextField(9);
        JLabel result = new JLabel(" ");
        JButton search = new JButton(icon);
        search.setContentAreaFilled(false);
        search.setToolTipText("Search restaurants");
        search.getAccessibleContext().setAccessibleName("Search restaurants");
        search.addActionListener(e -> result.setText("Search: " + query.getText()));
        query.getAccessibleContext().setAccessibleName("Restaurant query");
        result.setForeground(foreground);

        JPanel searchRow = new JPanel();
        searchRow.setOpaque(false);
        searchRow.add(query);
        searchRow.add(search);

        JPanel panel = new JPanel(new BorderLayout());
        panel.setBackground(background);
        panel.setBorder(BorderFactory.createEmptyBorder(10, 10, 10, 10));
        panel.add(searchRow, BorderLayout.CENTER);
        panel.add(result, BorderLayout.SOUTH);
        return panel;
    }

    static Icon icon(String svg, String hex, int size) {
        byte[] bytes = svg.replace("currentColor", hex).getBytes(StandardCharsets.UTF_8);
        SVGDocument document = new SVGLoader().load(
                new ByteArrayInputStream(bytes), null, LoaderContext.createDefault());
        return new SvgIcon(Objects.requireNonNull(document), size);
    }

    private record SvgIcon(SVGDocument document, int size) implements Icon {
        @Override public int getIconWidth() { return size; }
        @Override public int getIconHeight() { return size; }

        @Override
        public void paintIcon(Component c, Graphics g, int x, int y) {
            Graphics2D copy = (Graphics2D) g.create();
            try {
                copy.setRenderingHint(RenderingHints.KEY_ANTIALIASING,
                        RenderingHints.VALUE_ANTIALIAS_ON);
                document.render(c, copy, new ViewBox(x, y, size, size));
            } finally {
                copy.dispose();
            }
        }
    }
}
```

Swing uses `getIconWidth()` and `getIconHeight()` when it lays out the button, then passes the final paint position to `paintIcon()`. The icon adapter hands those coordinates and dimensions to JSVG as a `ViewBox`. Because Swing components share a `Graphics` context during a paint pass, the adapter copies it with `g.create()` so antialiasing applies only to the icon and disposes the copy in a `finally` block. On a scaled HiDPI display, Swing already attaches the display scale transform to the graphics context, so keeping the icon size in logical pixels lets JSVG render crisp vector strokes without shipping `@2x` bitmaps. [JDK 17 Icon documentation](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/Icon.html)

## Cache parsed documents by icon and color

The example parses two variants before opening the window. RSIS reads the bundled icon sources during startup, outside the event dispatch thread, so XML parsing and classpath I/O never stall the initial paint. When a component requests an icon, `AppIcons` looks up the parsed `SVGDocument` by glyph and RGB color. The wrapper supplies the size when Swing paints it, meaning a 16-pixel search icon and a 20-pixel search icon share one parsed document whenever they use the same stroke color.

RSIS keeps the parsed documents for the life of the app. Its palettes supply a fixed set of colors, so each icon needs only a few cache entries. A color picker can add an entry on every drag. I’d cap the cache in that case or pick an adapter that can apply a stroke color at draw time. [AppIcons resource loading and cache](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/theme/AppIcons.java#L54-L103)

RSIS also changes the Lucide stroke width from `2` to `1.65` in SVG units to match the Figma icons. That string replacement works because RSIS controls the exact attribute formatting in its bundled files. External or user-supplied SVGs can define strokes through CSS classes, inherited attributes, or different whitespace, so string replacement is not a general SVG styling engine.

This design comes with clear boundaries. JSVG plus pre-parse token substitution works well for monochrome UI icons drawn in a small, fixed palette. It is a poor fit for complex multi-color illustrations, arbitrary user-uploaded SVGs, or interfaces that generate hundreds of distinct colors dynamically—in those cases, cap the cache size or switch to an adapter that applies paint attributes at draw time instead of caching a parsed document per color. [RSIS paint adapter](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/theme/AppIcons.java#L87-L127)

> Warning: Never mutate rendering hints directly on the `Graphics` instance Swing passes into `paintIcon()`. Always work on a `(Graphics2D) g.create()` copy and release it in a `finally` block so antialiasing settings don't leak into sibling components. Likewise, limit `currentColor` string substitution to bundled SVGs whose markup you control, and bound the parsed-document cache if your UI accepts dynamic user colors.
{: .prompt-warning }

## Name the icon's action

I give the demo button the accessible name “Search restaurants” so screen readers announce the action when the button receives focus, and I reuse the same wording in the tooltip for pointer users. Treating icon-only buttons this way keeps the UI compact without hiding what the control does.

In RSIS, the magnifier beside the search field is decorative rather than clickable, so I put the accessible name on the `JTextField` where users type instead of duplicating announcements on a static icon. The detail screen’s Back button names its destination so users know it returns them to the search results. The magnifier’s stroke comes from the secondary text color in the [Swing palette mapped from Figma](/en/posts/java-swing-figma-light-dark-theme/), keeping icon contrast aligned with the surrounding input text in both light and dark modes. [SearchField accessible name](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/base/SearchField.java#L57-L75) · [Detail back action](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/detail/StoreDetailScreen.java#L122-L124)

![Default, filled, and disabled search fields in the light palette](/assets/images/2026-11-30/rsis-search-icon-light.png)
_Figure 1. The light theme shows the Lucide magnifier beside an empty field, a filled field, and a disabled field._

![Default, filled, and disabled search fields in the dark palette](/assets/images/2026-11-30/rsis-search-icon-dark.png)
_Figure 2. The same search fields in the dark theme use a lighter stroke for the magnifier._

## Verify both icon variants

Run these commands in the RSIS checkout. The component test renders each registered icon to an image and checks that it paints visible pixels, catching missing classpath resources or SVG parsing regressions during headless builds. The gallery writes `light.png` and `dark.png` under `build/component-gallery` so you can inspect contrast, stroke weight, and vertical alignment visually—things a non-empty-pixel assertion cannot judge. Compare the empty, filled, and disabled search fields in the two files. [Component gallery](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/dev/ComponentGallery.java#L55-L89) · [Icon paint test](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/ui/components/ComponentsTest.java#L45-L69)

```bash
./gradlew test --tests org.example.rsis.ui.components.ComponentsTest
./gradlew componentGallery
```

- [ ] Check that the JAR includes both the bundled SVG files and the Lucide license notices.
- [ ] Compare the stroke color against light and dark backgrounds at standard and HiDPI display scales.
- [ ] Verify that `paintIcon()` uses a `Graphics2D` copy and disposes it in a `finally` block.
- [ ] Tab to each icon-only button, activate it with the keyboard, and confirm its accessible name describes the action.

{% linkpreview "https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/Icon.html" %}

{% linkpreview "https://github.com/weisJ/jsvg" %}
