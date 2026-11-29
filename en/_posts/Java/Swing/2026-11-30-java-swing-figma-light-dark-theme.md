---
title: "Build Swing light and dark themes from Figma tokens"
description: "Map Figma color tokens to Swing defaults and custom painting, then compare the palette with a design snapshot and render both themes."
date: 2026-11-30 00:00:03 +0900
tags: [java, swing, configuration, testing]
alt_url: /posts/java-swing-figma-light-dark-theme/
---

> I use the same design color roles in both RSIS themes. Swing defaults and custom controls read those roles through different mechanisms, so I can keep their colors in step.

The project uses Java 17 and the Metal Look and Feel. The examples below use the palette from the RSIS `refactor-v2` branch.

## Keep color roles stable across themes

Two UI states can look alike in one mode and need different colors in another. In the RSIS light palette, the primary action and the focus border both use `#176346`. In the dark palette the action uses `#21825b` and focus uses `#4ac991`. One property for “the green” would tie those choices together. I separate the roles because the solid fill and the focus outline serve different parts of the interface. [Figma values checked into RSIS](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/resources/design/rsis-semantic-colors.tsv#L3-L20)

| Figma variable | Java accessor | Light | Dark |
| --- | --- | --- | --- |
| `color/surface/canvas` | `surface().canvas()` | `#f4f6f2` | `#101915` |
| `color/text/primary` | `text().primary()` | `#162820` | `#eef4f0` |
| `color/border/focus` | `border().focus()` | `#176346` | `#4ac991` |
| `color/action/primary` | `action().primary()` | `#176346` | `#21825b` |

`AppPalette` groups related values in records, such as `Surface`, `Text`, and `Border`. A component can ask for `palette.border().focus()` without knowing which theme it is rendering. `AppTheme.of()` selects the palette and adds typography, elevation, and the translucent focus ring. The ring derives its RGB channels from the focus border and sets the alpha channel to `0x3d`. [AppPalette](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/theme/AppPalette.java#L12-L57) · [AppTheme.of](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/theme/AppTheme.java#L25-L33)

## Install defaults for standard Swing controls

`AppThemeDefaults.install()` writes roles to the keys read by Swing's UI delegates. It maps the canvas to `Panel.background`, panel surfaces to text fields and lists, and the selection role to list and table selection backgrounds. I use the same Metal Look and Feel on each platform so those keys reach a consistent set of delegates. Check the keys and component states again if you install a different Look and Feel. [AppThemeDefaults](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/theme/AppThemeDefaults.java#L26-L100)

I wrap colors and fonts in `ColorUIResource` and `FontUIResource`. The interface tells a Swing UI delegate that a value belongs to the Look and Feel and can be replaced when the delegate installs its defaults. An ordinary color explicitly set by a component can persist as an override. For an existing window, `SwingUtilities.updateComponentTreeUI(...)` refreshes the delegates under the window after I write the defaults. It doesn't change a palette field owned by a custom component. [JDK 17 UIManager](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/UIManager.html) · [JDK 17 UIResource](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/plaf/UIResource.html)

## Pass the same palette to custom paint code

`RsisButton` computes its style from the button tone and `ButtonModel`. A primary button pulls its normal fill from `action().primary()` and its rollover or pressed fill from `action().hover()`. The disabled state reads the disabled surface and muted text. Keyboard focus adds an outline and a ring. The existing Swing button model still supplies state transitions. The custom painter maps them to a look that matches the design. [RsisButton style and paint methods](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/base/RsisButton.java#L80-L119)

| Control or requirement | Where I apply the palette |
| --- | --- |
| A stock field or list drawn by a Swing delegate | Set the relevant `UIManager` keys |
| A custom control with its own shapes and focus ring | Pass the palette to the control and repaint it |
| A utility where native appearance is the priority | Start with the system Look and Feel |

Save this demo as `PaletteDemo.java` and run `java PaletteDemo.java` on a machine with a display. Use **Switch theme** to see how the standard text field and the painted button get their colors. Press Tab until **Apply** has focus to inspect its outline.

```java
import java.awt.*;
import javax.swing.*;
import javax.swing.plaf.ColorUIResource;
import javax.swing.plaf.metal.MetalLookAndFeel;

public class PaletteDemo {
    record Palette(Color canvas, Color panel, Color text, Color action, Color focus) {}

    static final Palette LIGHT = palette(0xf4f6f2, 0xffffff, 0x162820, 0x176346, 0x176346);
    static final Palette DARK = palette(0x101915, 0x17241e, 0xeef4f0, 0x21825b, 0x4ac991);

    public static void main(String[] args) {
        SwingUtilities.invokeLater(PaletteDemo::open);
    }

    private static void open() {
        try {
            UIManager.setLookAndFeel(new MetalLookAndFeel());
        } catch (UnsupportedLookAndFeelException e) {
            throw new IllegalStateException(e);
        }
        install(LIGHT);

        JButton toggle = new JButton("Switch theme");
        JTextField field = new JTextField("Restaurant name", 16);
        PaintedButton button = new PaintedButton();
        JFrame frame = new JFrame("Swing palette demo");
        JPanel root = new JPanel(new FlowLayout(FlowLayout.LEFT, 12, 12));
        root.add(new JLabel("Search"));
        root.add(field);
        root.add(button);
        root.add(toggle);

        frame.setContentPane(root);
        frame.setDefaultCloseOperation(WindowConstants.EXIT_ON_CLOSE);
        toggle.addActionListener(e -> {
            Palette palette = button.palette == LIGHT ? DARK : LIGHT;
            install(palette);
            SwingUtilities.updateComponentTreeUI(frame);
            button.apply(palette);
        });

        frame.pack();
        frame.setLocationByPlatform(true);
        frame.setVisible(true);
    }

    static void install(Palette palette) {
        UIManager.put("Panel.background", new ColorUIResource(palette.canvas()));
        UIManager.put("Label.foreground", new ColorUIResource(palette.text()));
        UIManager.put("TextField.background", new ColorUIResource(palette.panel()));
        UIManager.put("TextField.foreground", new ColorUIResource(palette.text()));
        UIManager.put("TextField.caretForeground", new ColorUIResource(palette.text()));
    }

    private static Palette palette(int canvas, int panel, int text, int action, int focus) {
        return new Palette(new Color(canvas), new Color(panel), new Color(text),
                new Color(action), new Color(focus));
    }

    static final class PaintedButton extends JButton {
        private Palette palette = LIGHT;

        PaintedButton() {
            super("Apply");
            setBorder(BorderFactory.createEmptyBorder(8, 14, 8, 14));
            setContentAreaFilled(false);
            setOpaque(false);
            setFocusPainted(false);
            addActionListener(e -> setText("Applied"));
            apply(LIGHT);
        }

        void apply(Palette next) {
            palette = next;
            setForeground(Color.WHITE);
            repaint();
        }

        @Override
        protected void paintComponent(Graphics g) {
            Graphics2D copy = (Graphics2D) g.create();
            try {
                copy.setRenderingHint(RenderingHints.KEY_ANTIALIASING,
                        RenderingHints.VALUE_ANTIALIAS_ON);
                copy.setColor(palette.action());
                copy.fillRoundRect(1, 1, getWidth() - 2, getHeight() - 2, 10, 10);
                if (isFocusOwner()) {
                    copy.setColor(palette.focus());
                    copy.setStroke(new BasicStroke(2));
                    copy.drawRoundRect(2, 2, getWidth() - 4, getHeight() - 4, 10, 10);
                }
            } finally {
                copy.dispose();
            }
            super.paintComponent(g);
        }
    }
}
```

The demo exposes a live switch to show the two update paths. In this RSIS revision, startup resolves `-Drsis.theme=LIGHT|DARK|SYSTEM` before building the screen. The [OS theme detection walkthrough](/en/posts/java-swing-os-theme-detection/) covers how it reaches that decision. [RSIS startup](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/RsisApplication.java#L120-L148)

## Compare 37 tokens and both rendered screens

The Figma snapshot lists each token alongside its light and dark values. `AppPaletteFigmaSyncTest` checks that the snapshot contains 37 roles and resolves each role to the corresponding accessor. It compares both values, including the alpha channel on the overlay. A mismatch names the variable, mode, design value, and code value. That gives me a precise place to start when a design value changes. [Palette snapshot test](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/ui/theme/AppPaletteFigmaSyncTest.java#L23-L77)

The test verifies the palette values. I use the gallery to inspect where those values appear. A selected row can still read the wrong token even if the token table is correct. The Explore gallery draws both themes with the same data at `1440×920`, so canvas, cards, and list controls can be compared in the same positions. The [GitHub screenshot walkthrough](/en/posts/java-swing-github-theme-screenshots/) uses these files as a documentation example. [Explore gallery](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/dev/ExploreScreenGallery.java#L73-L91)

```bash
./gradlew test --tests org.example.rsis.ui.theme.AppPaletteFigmaSyncTest
./gradlew exploreGallery
```

![The RSIS Explore gallery in the light palette](/assets/images/2026-11-30/rsis-explore-light.png)
_Figure 1. The light rendering of Explore._

![The same RSIS Explore gallery with the dark palette applied](/assets/images/2026-11-30/rsis-explore-dark.png)
_Figure 2. The dark rendering keeps the same size, restaurant data, and selection. Compare the sidebar, search field, and selected row._

## Before updating a theme

- Compare roles with the design snapshot in both modes.
- Update Swing defaults and custom control state on the EDT.
- Check a selected row, a focused button, and a disabled input in each mode.
- Recheck the UI delegate mappings when changing the base Look and Feel.
