---
title: "Figma 디자인 토큰으로 Swing 라이트·다크 테마 만들기"
description: "Figma에 정의한 색상 토큰을 Swing 팔레트로 옮기고 UIManager와 커스텀 컴포넌트에 적용합니다. 스냅샷 테스트와 갤러리로 두 테마를 검증합니다."
date: 2026-11-30 00:00:03 +0900
tags: [java, swing, configuration, testing]
alt_url: /en/posts/java-swing-figma-light-dark-theme/
---

> RSIS의 라이트·다크 테마는 Figma에서 정한 색상 역할을 공유합니다. Swing 기본 컴포넌트에는 `UIManager`로 값을 공급하고, 직접 그리는 컴포넌트에는 같은 팔레트를 전달합니다.

Java 17과 RSIS `refactor-v2`의 Metal Look and Feel을 기준으로 설명합니다.

## 색상에 화면에서 맡는 역할 붙이기

테마마다 초록색 값을 정해 위젯에서 바로 꺼내 쓰면, 색이 같은 두 상태를 함께 바꾸기 쉽습니다. RSIS의 라이트 모드에서는 포커스 테두리와 기본 버튼이 둘 다 `#176346`입니다. 다크 모드에서는 포커스가 `#4ac991`, 버튼이 `#21825b`입니다. 역할별 토큰을 두면 라이트에서 값이 같더라도 다크에서는 따로 관리할 수 있습니다. [Figma 색상 스냅샷](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/resources/design/rsis-semantic-colors.tsv#L3-L20)

| Figma 변수 | Java에서 읽는 역할 | 라이트 | 다크 |
| --- | --- | --- | --- |
| `color/surface/canvas` | `surface().canvas()` | `#f4f6f2` | `#101915` |
| `color/text/primary` | `text().primary()` | `#162820` | `#eef4f0` |
| `color/border/focus` | `border().focus()` | `#176346` | `#4ac991` |
| `color/action/primary` | `action().primary()` | `#176346` | `#21825b` |

`AppPalette`는 색상 역할을 record로 묶습니다. `AppTheme.of()`는 선택한 팔레트에 글꼴, 그림자, 포커스 링을 더합니다. 포커스 링의 경우 테두리 색의 RGB를 가져오고 알파는 `0x3d`로 고정해 별도 색을 만듭니다. [AppPalette](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/theme/AppPalette.java#L12-L57) · [AppTheme.of](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/theme/AppTheme.java#L25-L33)

## 기본 위젯에 UIManager 기본값 적용하기

`AppThemeDefaults.install()`은 테마를 받아 `Panel.background`, `TextField.foreground`, `List.selectionBackground` 등의 키를 설정합니다. RSIS가 기본 Look and Feel로 Metal을 사용하는 이유는 이 매핑을 같은 UI 델리게이트로 확인할 수 있기 때문입니다. 다른 Look and Feel을 붙일 때는 실제 사용하는 기본값 키와 상태별 페인팅을 다시 확인해야 합니다. [AppThemeDefaults](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/theme/AppThemeDefaults.java#L26-L100)

색과 글꼴을 각각 `ColorUIResource`와 `FontUIResource`로 감싸면 Swing UI 델리게이트가 관리하는 값임을 나타낼 수 있습니다. `UIManager.put(...)`은 기본값을 등록합니다. 이미 만들어진 컴포넌트에 적용할 때는 `SwingUtilities.updateComponentTreeUI(...)`로 트리를 갱신합니다. 컴포넌트가 직접 보관하는 테마나 명시적으로 설정한 색에는 별도의 갱신이 필요할 수 있습니다. [JDK 17 UIManager](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/UIManager.html) · [JDK 17 UIResource](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/plaf/UIResource.html)

## 커스텀 버튼에 같은 팔레트 전달하기

직접 그리는 `RsisButton`은 버튼의 톤과 `ButtonModel` 상태를 보고 채움, 글자, 테두리 색을 계산합니다. 기본 버튼이 눌렸거나 포인터가 위에 있으면 `action().hover()`, 비활성이면 `surface().disabled()`와 `text().muted()`를 사용합니다. 키보드 포커스는 `border().focus()`와 포커스 링으로 드러냅니다. [RsisButton 스타일 계산](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/base/RsisButton.java#L80-L119)

| 적용 대상 | 방법 |
| --- | --- |
| `JTextField` 등 기본 UI 델리게이트가 그리는 부분 | `UIManager` 기본값과 `UIResource` |
| 모서리·채움·포커스를 직접 그리는 버튼 | 테마 전달 후 `repaint()` |
| 운영체제 기본 스타일과 동작에 맞는 도구 | 시스템 Look and Feel과 필요한 화면 설정 |

두 방식은 한 창에서 함께 쓸 수 있습니다. 아래 예제를 `PaletteDemo.java`로 저장하고 `java PaletteDemo.java`를 실행합니다. `Switch theme`을 누르면 기본 텍스트 필드와 커스텀 버튼의 배경·텍스트를 비교할 수 있습니다. `Tab`으로 커스텀 버튼에 포커스를 옮겨 테두리도 확인합니다.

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

예제에는 동작 비교를 위해 전환 버튼을 넣었습니다. 현재 RSIS는 앱 시작 시 `-Drsis.theme=LIGHT|DARK|SYSTEM` 입력을 해석하고, Swing 화면을 만들 때 결정한 테마를 사용합니다. [OS 테마 결정 흐름](/posts/java-swing-os-theme-detection/) · [RSIS 시작 코드](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/RsisApplication.java#L120-L148)

## 37개 색상과 렌더링 화면 확인하기

스냅샷 TSV에는 이름과 라이트·다크 값을 한 줄에 함께 둡니다. `AppPaletteFigmaSyncTest`는 37개 토큰을 확인하고, 각 이름을 Java 접근자에 연결해 두 모드의 값을 비교합니다. 투명한 오버레이는 알파가 포함된 8자리 값까지 확인합니다. 테스트에 통과한 뒤에도 컴포넌트가 적절한 역할을 사용하는지, 두 테마에서 포커스와 선택을 구분할 수 있는지는 화면을 확인해야 합니다. [스냅샷 비교 테스트](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/ui/theme/AppPaletteFigmaSyncTest.java#L23-L77)

```bash
./gradlew test --tests org.example.rsis.ui.theme.AppPaletteFigmaSyncTest
./gradlew exploreGallery
```

두 탐색 이미지 `explore-light.png`와 `explore-dark.png`는 같은 데이터와 `1440×920` 크기로 렌더링됩니다. 목록과 카드의 배경, 검색창의 글자, 버튼과 포커스 색을 비교합니다. 이 과정에서 만든 PNG를 문서에 사용하는 방법은 [GitHub 라이트·다크 캡처 글](/posts/java-swing-github-theme-screenshots/)에 정리했습니다. [탐색 갤러리](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/dev/ExploreScreenGallery.java#L73-L91)

![라이트 테마의 음식점 탐색 화면](/assets/images/2026-11-30/rsis-explore-light.png)
_그림 1. 탐색 갤러리에서 만든 라이트 화면입니다._

![같은 음식점 데이터와 선택 상태를 유지한 다크 화면](/assets/images/2026-11-30/rsis-explore-dark.png)
_그림 2. 같은 데이터와 크기로 만든 다크 화면입니다. 사이드바, 검색창, 선택 행에서 토큰의 효과를 비교할 수 있습니다._

## 테마 변경 전 확인할 점

- 색상은 화면에서 맡는 역할로 참조하고 두 모드의 값을 각각 확인합니다.
- 기본 위젯의 UI 갱신과 커스텀 위젯의 테마 전달을 Swing EDT에서 처리합니다.
- 디자인 값과 코드 값을 변경할 때 스냅샷 테스트를 함께 확인합니다.
- 기본·선택·포커스·비활성 상태를 두 배경에서 비교합니다.
