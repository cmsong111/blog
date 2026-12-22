---
title: "Figma 디자인 토큰으로 Swing 라이트·다크 테마 만들기"
description: "Figma의 색상 토큰을 Swing 팔레트로 옮겨 기본 위젯과 직접 그리는 버튼에 적용합니다. 두 테마의 색상은 스냅샷 테스트와 미리보기로 확인합니다."
date: 2026-11-30 00:00:03 +0900
tags: [java, swing, configuration, testing]
alt_url: /en/posts/java-swing-figma-light-dark-theme/
---

> RSIS에서 Figma의 라이트·다크 색을 팔레트에 옮겼습니다. 기본 위젯은 `UIManager`에서 색을 읽고, 직접 그리는 컴포넌트는 같은 팔레트에서 색을 가져옵니다.

Java 17과 RSIS `refactor-v2`의 Metal Look and Feel을 기준으로 설명합니다.

## 색상에 화면에서 맡는 역할 붙이기

RSIS의 라이트 테마에서 포커스 테두리와 기본 버튼은 둘 다 `#176346`을 씁니다. 다크 테마에서는 테두리가 `#4ac991`, 버튼이 `#21825b`입니다. 한 토큰에 묶으면 두 요소가 같은 색을 쓰게 되므로, 포커스와 버튼에 각각 이름을 붙였습니다. [Figma 색상 스냅샷](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/resources/design/rsis-semantic-colors.tsv#L3-L20)

| Figma 변수 | Java에서 읽는 역할 | 라이트 | 다크 |
| --- | --- | --- | --- |
| `color/surface/canvas` | `surface().canvas()` | `#f4f6f2` | `#101915` |
| `color/text/primary` | `text().primary()` | `#162820` | `#eef4f0` |
| `color/border/focus` | `border().focus()` | `#176346` | `#4ac991` |
| `color/action/primary` | `action().primary()` | `#176346` | `#21825b` |

`AppPalette`는 관련 색을 `Surface`, `Text`, `Border` 같은 레코드로 묶습니다. `AppTheme.of()`는 선택한 팔레트에 글꼴, 그림자, 포커스 링을 더합니다. 포커스 링에는 테두리의 RGB에 알파 `0x3d`를 더한 반투명 색을 씁니다. [AppPalette](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/theme/AppPalette.java#L12-L57) · [AppTheme.of](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/theme/AppTheme.java#L25-L33)

## 기본 위젯에 UIManager 기본값 적용하기

`AppThemeDefaults.install()`은 테마를 받아 `Panel.background`, `TextField.foreground`, `List.selectionBackground` 등의 키를 설정합니다. RSIS는 플랫폼마다 같은 UI 델리게이트가 색을 읽도록 Metal Look and Feel을 사용합니다. Look and Feel을 바꿀 때는 새 델리게이트가 어떤 키를 읽고 각 상태를 어떻게 그리는지 확인합니다. [AppThemeDefaults](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/theme/AppThemeDefaults.java#L26-L100)

색과 글꼴을 `ColorUIResource`, `FontUIResource`로 감싸면 UI 델리게이트가 기본값을 설치할 때 교체할 수 있습니다. `UIManager.put(...)`으로 값을 등록하고, 이미 띄운 창에는 `SwingUtilities.updateComponentTreeUI(...)`로 새 기본값을 적용합니다. 컴포넌트가 자기 필드에 팔레트를 보관한다면 새 값을 따로 넘깁니다. [JDK 17 UIManager](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/UIManager.html) · [JDK 17 UIResource](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/plaf/UIResource.html)

Metal Look and Feel을 기본으로 고정한 결정에는 트레이드오프가 있습니다. Windows, macOS, Linux 어디서 실행하든 같은 UI 델리게이트가 동일한 `UIManager` 키를 읽으므로 Figma 토큰과 렌더링 결과의 일관성을 검증하기 쉽습니다. 반면 운영체제 네이티브 메뉴바나 스크롤바 감각을 그대로 살려야 하는 유틸리티라면 시스템 Look and Feel이나 FlatLaf 같은 현대적 Look and Feel을 도입하는 편이 유지보수 비용을 줄여 줍니다.

> `UIManager`에 등록하는 색을 `ColorUIResource`로 감싸지 않고 일반 `Color` 인스턴스로 컴포넌트에 직접 `setBackground()`/`setForeground()`해 두면, 이후 `SwingUtilities.updateComponentTreeUI()`를 호출해도 UI 델리게이트가 이를 "개발자가 명시적으로 덮어쓴 값"으로 간주해 새 테마 색으로 교체하지 않습니다. 또한 모든 테마 설치와 컴포넌트 트리 갱신은 반드시 Swing EDT에서 실행해야 레이스 컨디션을 피할 수 있습니다.
{: .prompt-warning }

## 커스텀 버튼에 같은 팔레트 전달하기

직접 그리는 `RsisButton`은 버튼의 톤과 `ButtonModel` 상태를 보고 채움, 글자, 테두리 색을 계산합니다. 기본 버튼이 눌렸거나 포인터가 위에 있으면 `action().hover()`, 비활성이면 `surface().disabled()`와 `text().muted()`를 사용합니다. 키보드 포커스는 `border().focus()`와 포커스 링으로 드러냅니다. [RsisButton 스타일 계산](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/base/RsisButton.java#L80-L119)

| 적용 대상 | 방법 |
| --- | --- |
| `JTextField` 등 기본 UI 델리게이트가 그리는 부분 | `UIManager` 기본값과 `UIResource` |
| 모서리·채움·포커스를 직접 그리는 버튼 | 테마 전달 후 `repaint()` |
| 운영체제 기본 스타일과 동작에 맞는 도구 | 시스템 Look and Feel과 필요한 화면 설정 |

두 방식의 결과를 한 창에서 비교할 수 있습니다. 예제를 `PaletteDemo.java`로 저장하고 `java PaletteDemo.java`를 실행합니다. `Switch theme`을 누르면 기본 텍스트 필드와 커스텀 버튼의 배경·텍스트를 비교할 수 있습니다. `Tab`으로 커스텀 버튼에 포커스를 옮겨 테두리도 확인합니다.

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

예제에는 동작 비교를 위해 전환 버튼을 넣었습니다. RSIS는 시작할 때 `-Drsis.theme=LIGHT|DARK|SYSTEM` 옵션을 읽고, 여기서 고른 테마로 화면을 만듭니다. [OS 테마 결정 흐름](/posts/java-swing-os-theme-detection/) · [RSIS 시작 코드](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/RsisApplication.java#L120-L148)

## 37개 색상과 렌더링 화면 확인하기

스냅샷 TSV에는 토큰 이름과 두 테마의 값을 한 줄에 적었습니다. `AppPaletteFigmaSyncTest`는 37개 토큰 이름을 Java 접근자와 연결해 색을 비교합니다. 반투명 오버레이는 알파가 포함된 8자리 값까지 확인합니다. 선택 행이 의도한 토큰을 쓰는지, 선택된 상태와 포커스를 구분할 수 있는지는 화면을 보고 확인합니다. [스냅샷 비교 테스트](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/ui/theme/AppPaletteFigmaSyncTest.java#L23-L77)

```bash
./gradlew test --tests org.example.rsis.ui.theme.AppPaletteFigmaSyncTest
./gradlew exploreGallery
```

탐색 갤러리는 같은 데이터로 `1440×920` 크기의 `explore-light.png`와 `explore-dark.png`를 만듭니다. 같은 위치의 목록 배경, 검색창 글자와 버튼을 비교할 수 있습니다. 이 과정에서 만든 PNG를 문서에 사용하는 방법은 [GitHub 라이트·다크 캡처 글](/posts/java-swing-github-theme-screenshots/)에 정리했습니다. [탐색 갤러리](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/dev/ExploreScreenGallery.java#L73-L91)

![라이트 테마의 음식점 탐색 화면](/assets/images/2026-11-30/rsis-explore-light.png)
_그림 1. 라이트 테마에서는 검색 결과 카드 배경이 흰색이고, 선택한 행에 연한 녹색이 들어갑니다._

![같은 음식점 데이터와 선택 상태를 유지한 다크 화면](/assets/images/2026-11-30/rsis-explore-dark.png)
_그림 2. 같은 탐색 화면의 다크 테마입니다. 검색창과 목록 배경은 어두워지고 선택 행에는 더 밝은 테두리가 나타납니다._

## 테마 변경 전 확인할 점

- [ ] 컴포넌트가 원시 HEX 값 대신 화면의 역할(시맨틱 토큰)에 맞는 `AppPalette` 접근자를 읽는지 확인합니다.
- [ ] 기본 위젯의 `UIManager` 갱신(`ColorUIResource`)과 커스텀 위젯의 테마 전달을 모두 Swing EDT에서 처리합니다.
- [ ] Figma 색을 변경했으면 `rsis-semantic-colors.tsv` 스냅샷과 팔레트를 함께 갱신하고 `AppPaletteFigmaSyncTest`를 실행합니다.
- [ ] `exploreGallery`로 생성한 라이트·다크 PNG에서 기본·선택·포커스·비활성 상태의 대비를 두 배경에서 비교합니다.

{% linkpreview "https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/UIManager.html" %}
{% linkpreview "https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/plaf/UIResource.html" %}
