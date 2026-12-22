---
title: "Java Swing에서 Lucide SVG 아이콘 사용하기"
description: "Lucide SVG를 JSVG로 읽어 Swing Icon으로 그립니다. RSIS에서 테마에 맞춰 아이콘 선 색을 바꾸고, 크기가 달라져도 파싱한 문서를 재사용하는 방법을 설명합니다."
date: 2026-11-30 00:00:02 +0900
tags: [java, swing, assets]
alt_url: /en/posts/java-swing-lucide-svg-icons/
---

> RSIS 검색창의 돋보기는 Lucide SVG 한 장으로 그립니다. JAR에 담은 SVG를 JSVG로 읽고, 테마에 맞는 선 색을 적용해 Swing `Icon`으로 표시합니다.

예제는 Java 17과 JSVG `2.2.0`을 기준으로 합니다. RSIS는 Lucide `1.82.0`의 SVG 중 실제 쓰는 파일을 리소스에 포함합니다. [Gradle 버전 카탈로그](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/gradle/libs.versions.toml#L15) · [RSIS 아이콘 리소스 안내](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/resources/icons/lucide/README.md)

## 검색 아이콘을 SVG로 담기

돋보기 선도 테마가 바뀔 때 검색창 색에 맞춰야 합니다. Lucide의 `search.svg`에는 `stroke="currentColor"`가 들어 있습니다. 파싱 전에 `currentColor`를 팔레트의 보조 텍스트 색으로 바꾸면 SVG 한 장을 두 테마에 쓸 수 있습니다. [RSIS search.svg](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/resources/icons/lucide/search.svg) · [SearchField.applyTheme](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/base/SearchField.java#L94-L104)

| 필요한 이미지 | 선택 |
| --- | --- |
| 고정 크기·고정 색상의 래스터 자산 | PNG와 `ImageIcon` |
| 여러 크기나 테마 색으로 그리는 선 아이콘 | SVG와 JSVG로 구현한 `Icon` |
| 음식점 사진처럼 픽셀 자체가 콘텐츠인 이미지 | 래스터 포맷과 별도 로딩·캐시 |

`search.svg`를 `src/main/resources/icons/lucide/`에 두면 Gradle이 JAR에 담습니다. 실행할 때는 `getResourceAsStream("/icons/lucide/search.svg")`로 읽습니다. 배포 JAR에는 SVG에 적용되는 저작권과 라이선스 고지도 함께 넣습니다. [Lucide 라이선스](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/resources/icons/lucide/LICENSE) · [Lucide 공식 라이선스](https://lucide.dev/license)

## JSVG 문서를 Swing Icon으로 연결하기

실습 폴더에서 `search.svg`를 위 리소스 경로에 두고, 다음 내용을 `build.gradle`로 저장합니다. 기존 Gradle 프로젝트에 붙일 때는 `implementation` 의존성만 더하면 됩니다. [JSVG 2.2.0 릴리스](https://github.com/weisJ/jsvg/releases/tag/v2.2.0)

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

`src/main/java/LucideDemo.java`에 아래 코드를 저장하고 `gradle run`을 실행합니다. 새 폴더에서 실행할 때는 `settings.gradle`도 만들고 `rootProject.name = 'lucide-demo'`를 넣습니다. 밝은 배경과 어두운 배경에 각각 검색 버튼을 그립니다. 버튼을 누르면 아래에 검색창에 입력한 문구가 표시됩니다.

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

Swing은 `getIconWidth()`와 `getIconHeight()`에서 논리 픽셀 단위의 아이콘 크기를 읽습니다. `paintIcon()`은 Swing이 넘긴 좌표와 아이콘 크기로 `ViewBox`를 만듭니다. 안티앨리어싱 설정은 `Graphics2D`의 복사본에만 적용합니다. [JDK 17 Icon 계약](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/Icon.html)

## 색은 캐시 키에, 크기는 그리기 단계에 두기

RSIS는 앱 시작 스레드에서 SVG 원문을 읽어 둡니다. `AppIcons.icon()`은 아이콘 종류와 16진수 RGB를 키로 써서 캐시에서 파싱한 SVG 문서를 찾습니다. 라이트와 다크의 선 색이 다르면 문서가 각각 만들어집니다. 같은 모양을 16과 20 논리 픽셀로 그리는 경우에는 같은 문서에 다른 `ViewBox`를 적용할 수 있습니다. [AppIcons.load와 캐시](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/theme/AppIcons.java#L54-L103) · [paintIcon](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/theme/AppIcons.java#L104-L127)

RSIS는 앱에 포함한 SVG의 `stroke-width="2"`도 Figma에 맞춰 `1.65`로 바꿉니다. 이 치환은 배포 파일에서 사용하는 속성 표기에 맞춘 코드입니다. 외부 SVG를 받는 앱이라면 CSS나 상속으로 정한 선 색도 고려해야 합니다. 색상 선택기처럼 새 색이 계속 들어오면 캐시 항목도 늘어나므로 캐시에 상한을 두는 편이 좋습니다.

이 방식의 트레이드오프도 분명합니다. 단순한 단색 선 아이콘에는 JSVG와 문자열 치환이 가볍고 유지보수하기 쉽지만, 그라데이션·다중 색상 일러스트나 사용자가 업로드한 임의의 SVG에는 맞지 않습니다. 색상이 제한된 앱 테마 팔레트가 아니라 동적으로 수백 가지 색을 조합하는 UI라면 문서 캐시 크기를 제한하거나 그리기 시점에 색을 주입하는 별도 어댑터를 검토해야 합니다.

> 주의: `paintIcon()`에서 Swing이 넘긴 `Graphics` 인스턴스에 직접 안티앨리어싱을 켜고 `dispose()`하지 않으면 같은 컨테이너의 다른 컴포넌트 렌더링 상태까지 오염될 수 있습니다. 반드시 `(Graphics2D) g.create()`로 복사본을 만든 뒤 `finally` 블록에서 `dispose()`하세요. 또한 `currentColor` 단순 문자열 치환은 앱에 직접 번들한 일관된 SVG 파일에만 안전합니다.
{: .prompt-warning }

## 아이콘 버튼에는 동작 이름 붙이기

예제의 돋보기 버튼에는 툴팁과 접근 가능한 이름을 각각 지정합니다. 이름에 “음식점 검색”처럼 버튼을 실행했을 때 하는 일을 적습니다. RSIS 검색창에서 돋보기는 장식이고, 접근 가능한 이름은 입력을 받는 `JTextField`에 붙입니다. 상세 화면의 뒤로 가기 버튼에는 “검색 목록으로 돌아가기”처럼 이동할 곳을 적었습니다. [검색 입력 이름](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/base/SearchField.java#L57-L75) · [상세 화면의 뒤로 가기 버튼](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/detail/StoreDetailScreen.java#L122-L124)

돋보기 선에 쓰는 보조 텍스트 색도 [Figma 색상 토큰을 옮긴 Swing 팔레트](/posts/java-swing-figma-light-dark-theme/)에 들어 있습니다.

![기본과 입력됨, 비활성 상태의 라이트 검색 필드](/assets/images/2026-11-30/rsis-search-icon-light.png)
_그림 1. 라이트 테마의 검색창입니다. 왼쪽부터 빈 입력란, 문구를 입력한 상태, 비활성 상태입니다._

![기본과 입력됨, 비활성 상태의 다크 검색 필드](/assets/images/2026-11-30/rsis-search-icon-dark.png)
_그림 2. 같은 검색창을 다크 테마로 그렸습니다. 어두운 배경에 맞춰 돋보기 선 색이 바뀝니다._

## 갤러리와 테스트로 확인하기

아래 테스트는 등록한 아이콘을 이미지에 그려 픽셀이 생기는지 확인합니다. 갤러리는 `build/component-gallery/light.png`와 `build/component-gallery/dark.png`를 저장합니다. 두 파일의 검색창을 나란히 보면 빈 입력란, 문구를 입력한 상태, 비활성 상태를 비교할 수 있습니다. [갤러리 코드](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/dev/ComponentGallery.java#L55-L89) · [아이콘 페인팅 테스트](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/ui/components/ComponentsTest.java#L45-L69)

```bash
./gradlew test --tests org.example.rsis.ui.components.ComponentsTest
./gradlew componentGallery
```

- [ ] SVG 파일과 Lucide 라이선스 고지가 배포 JAR에 함께 포함되는지 확인합니다.
- [ ] 밝은 배경과 어두운 배경, 그리고 확대 배율(HiDPI)에서 아이콘 선 색과 논리 크기를 비교합니다.
- [ ] `paintIcon()`이 `Graphics2D` 복사본을 생성해 사용하고 `finally`에서 해제하는지 확인합니다.
- [ ] 아이콘만 있는 버튼을 키보드로 탐색·실행하고 접근 가능한 이름이 동작을 설명하는지 확인합니다.

{% linkpreview "https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/Icon.html" %}

{% linkpreview "https://github.com/weisJ/jsvg" %}
