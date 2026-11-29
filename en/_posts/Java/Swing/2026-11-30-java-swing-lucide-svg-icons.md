---
title: "Render Lucide SVG icons in Java Swing with JSVG"
description: "Load Lucide SVGs from Java resources, render them as Swing icons with JSVG, and reuse parsed icons across sizes and themes."
date: 2026-11-30 00:00:02 +0900
tags: [java, swing, assets]
alt_url: /posts/java-swing-lucide-svg-icons/
---

> RSIS draws one Lucide search icon in two theme colors. I bundled the SVG files with the application and used JSVG to connect them to Swing's `Icon` interface.

The example uses Java 17 and JSVG 2.2.0. The RSIS resources include the icons used by the app from Lucide 1.82.0. [RSIS version catalog](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/gradle/libs.versions.toml#L15) · [RSIS icon inventory](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/resources/icons/lucide/README.md)

## Ship one search SVG

The search field's background and text change together when I switch palettes. I wanted its magnifier to use the same foreground role as other secondary content. The Lucide search SVG already expresses its stroke as `currentColor`. I replace that marker with the selected palette color before parsing the document. Both modes use the same SVG paths. [Bundled search.svg](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/resources/icons/lucide/search.svg) · [SearchField.applyTheme](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/base/SearchField.java#L94-L104)

| Asset requirement | Choice |
| --- | --- |
| A static picture with one color and size | PNG loaded with `ImageIcon` |
| A stroke icon drawn at several sizes and theme colors | A bundled SVG wrapped in a Swing `Icon` |
| A restaurant photo loaded at runtime | A raster image and an image loader or cache |

I put `search.svg` under `src/main/resources/icons/lucide/`. With Gradle's standard resources layout, the resulting JAR exposes the file at `/icons/lucide/search.svg`. That keeps the lookup tied to the application classpath even when the user starts it from a different working directory. I ship the copyright and license notices that apply to the bundled files. [RSIS bundled notices](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/resources/icons/lucide/LICENSE) · [Lucide license](https://lucide.dev/license)

## Connect JSVG to Swing Icon

Put the SVG at the resource path above and save this configuration as `build.gradle`. For a new directory, also save `rootProject.name = 'lucide-demo'` in `settings.gradle`. The application plugin supplies the run task and puts JSVG and the resources on the classpath. [JSVG 2.2.0 release](https://github.com/weisJ/jsvg/releases/tag/v2.2.0)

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

Save this Java file as `src/main/java/LucideDemo.java` and run `gradle run` on a machine with a display. The window places light and dark samples beside one another. Type a query and use the magnifier button to see which action it invokes. The example still uses the standard Swing text field in both samples. Its job is to make the icon color easy to compare.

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

Swing uses `getIconWidth()` and `getIconHeight()` when it lays out the button. It passes the final paint position to `paintIcon()`. The icon adapter hands those coordinates and dimensions to JSVG as a `ViewBox`. It makes a copy of the graphics context so the antialiasing hint stays inside the icon's paint operation. On a scaled display, the supplied graphics context already carries the Swing scale. I keep the requested size in logical pixels. [JDK 17 Icon documentation](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/Icon.html)

## Cache parsed documents by icon and color

The example parses two variants before opening the window. RSIS reads the bundled icon sources during startup, outside the event dispatch thread. When a component asks for a particular glyph and RGB color, `AppIcons` looks up the corresponding parsed `SVGDocument`. Calls for the same glyph and color share a document. An icon wrapper supplies the size when Swing draws it. For example, a 16-pixel and a 20-pixel icon can use the same parsed document if their stroke color matches.

The document cache holds variants for the application lifetime. The controlled palette keeps the number of variants small. A color picker that generates arbitrary colors on every movement would produce more cache entries. For that workload, I would bound the cache or choose a rendering adapter that doesn't parse a new document for each color. In RSIS, the theme uses named palette roles with a finite set of colors. [AppIcons resource loading and cache](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/theme/AppIcons.java#L54-L103)

RSIS also changes the Lucide stroke width from `2` to `1.65` in SVG units to match the Figma icons. Its source files are known and ship alongside the code. The replacement relies on their specific attributes. SVGs supplied by users may describe their paint through CSS, inherited values, or different attribute formatting. Treat that as a separate input format. [RSIS paint adapter](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/theme/AppIcons.java#L87-L127)

## Name the icon's action

The demo exposes the button as “Search restaurants.” A magnifying glass describes the shape. The accessible name describes what the focused button does. I also set a tooltip to support users who want a label when they point at the control.

In RSIS the magnifier beside the search field is decorative. The text field owns the accessible name because it receives the input. The back button in the detail screen supplies a name that describes the destination. The palette that provides the search stroke is covered in [mapping Figma color tokens to Swing](/en/posts/java-swing-figma-light-dark-theme/). [SearchField accessible name](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/base/SearchField.java#L57-L75) · [Detail back action](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/detail/StoreDetailScreen.java#L122-L124)

![Default, filled, and disabled search fields in the light palette](/assets/images/2026-11-30/rsis-search-icon-light.png)
_Figure 1. The same Lucide search SVG appears in three search-field states._

![Default, filled, and disabled search fields in the dark palette](/assets/images/2026-11-30/rsis-search-icon-dark.png)
_Figure 2. The matching crop from the dark component gallery shows the stroke color on the dark surface._

## Verify both icon variants

Run these commands in the RSIS checkout. The component test paints registered icons into images and checks for painted pixels. The gallery writes `light.png` and `dark.png` under `build/component-gallery`. Look at the SearchField row in both files to compare its default, filled, and disabled states. [Component gallery](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/dev/ComponentGallery.java#L55-L89) · [Icon paint test](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/ui/components/ComponentsTest.java#L45-L69)

```bash
./gradlew test --tests org.example.rsis.ui.components.ComponentsTest
./gradlew componentGallery
```

- Check that the JAR includes the SVG and the accompanying notices.
- Inspect the stroke on the light and dark surfaces and at a scaled display setting.
- Tab to each icon-only button and trigger it through the keyboard.
