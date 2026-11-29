---
title: "Java Swing에서 Lucide SVG 아이콘 사용하기"
description: "Lucide SVG를 앱 리소스에 넣고 JSVG로 읽어 Swing Icon으로 그립니다. RSIS에서 테마 색상, 논리 크기, 파싱 캐시와 접근 가능한 이름을 적용한 코드를 살펴봅니다."
date: 2026-11-30 00:00:02 +0900
tags: [java, swing, assets]
alt_url: /en/posts/java-swing-lucide-svg-icons/
---

> RSIS는 같은 Lucide 검색 SVG를 라이트·다크 테마에서 서로 다른 색으로 그립니다. SVG는 JAR에 넣고, JSVG로 읽은 뒤 Swing `Icon`으로 넘깁니다.

예제는 Java 17과 JSVG `2.2.0`을 기준으로 합니다. RSIS는 Lucide `1.82.0`의 SVG 중 실제 쓰는 파일을 리소스에 포함합니다. [Gradle 버전 카탈로그](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/gradle/libs.versions.toml#L15) · [RSIS 아이콘 리소스 안내](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/resources/icons/lucide/README.md)

## 검색 아이콘을 SVG로 담기

검색창의 배경과 글자가 테마에 맞춰 바뀌어도 돋보기 아이콘의 선 색이 그대로면 대비가 달라집니다. Lucide의 `search.svg`는 `stroke="currentColor"`를 사용합니다. 이 값을 팔레트의 보조 텍스트 색으로 바꾸면 같은 경로 데이터로 두 테마의 아이콘을 그릴 수 있습니다. [RSIS search.svg](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/resources/icons/lucide/search.svg) · [SearchField.applyTheme](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/base/SearchField.java#L94-L104)

| 필요한 이미지 | 선택 |
| --- | --- |
| 고정 크기·고정 색상의 래스터 자산 | PNG와 `ImageIcon` |
| 여러 크기나 테마 색으로 그리는 선 아이콘 | SVG와 JSVG로 구현한 `Icon` |
| 음식점 사진처럼 픽셀 자체가 콘텐츠인 이미지 | 래스터 포맷과 별도 로딩·캐시 |

SVG 리소스는 클래스패스에서 읽습니다. `src/main/resources/icons/lucide/search.svg`를 넣으면 JAR로 묶은 뒤에도 `getResourceAsStream("/icons/lucide/search.svg")`로 접근할 수 있습니다. 해당 SVG와 함께 적용되는 저작권 및 라이선스 고지를 배포물에 보관합니다. [Lucide 라이선스](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/resources/icons/lucide/LICENSE) · [Lucide 공식 라이선스](https://lucide.dev/license)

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

`src/main/java/LucideDemo.java`에 아래 코드를 저장하고 `gradle run`을 실행합니다. 새 폴더에서 실행할 때는 `settings.gradle`도 만들고 `rootProject.name = 'lucide-demo'`를 넣습니다. 두 칸의 버튼에 어울리는 선 색을 적용하고, 버튼을 누르면 입력한 내용을 아래에 표시합니다.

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

`getIconWidth()`와 `getIconHeight()`는 레이아웃에 필요한 논리 크기입니다. `paintIcon()`은 Swing이 내려준 좌표와 크기로 `ViewBox`를 구성합니다. 전달받은 `Graphics2D`를 복제하면 안티앨리어싱 설정이 이어서 그리는 컴포넌트에 남지 않습니다. [JDK 17 Icon 계약](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/Icon.html)

## 색은 캐시 키에, 크기는 그리기 단계에 두기

RSIS는 앱 시작 스레드에서 SVG 원문을 읽어 둡니다. `AppIcons.icon()`은 색을 16진수 RGB로 바꾼 뒤, 아이콘 종류와 색 조합을 키로 파싱 문서를 찾습니다. 라이트와 다크의 선 색이 다르면 문서가 각각 만들어집니다. 같은 모양을 16과 20 논리 픽셀로 그리는 경우에는 같은 문서에 다른 `ViewBox`를 적용할 수 있습니다. [AppIcons.load와 캐시](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/theme/AppIcons.java#L54-L103) · [paintIcon](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/theme/AppIcons.java#L104-L127)

RSIS는 번들에 들어 있는 파일에서 `stroke-width="2"`를 Figma에 맞춘 `1.65`로 바꿉니다. 교체하는 문자열이 알려진 자산과 함께 관리되는 경우에 적합한 방법입니다. 임의의 외부 SVG에는 스타일이 들어가는 위치나 색 표기 방식부터 확인해야 합니다. 사용자 입력 색을 매번 새로 받으면 문서 캐시도 커지므로, 공통 팔레트처럼 종류가 제한된 색을 넘기는 편이 관리하기 쉽습니다.

## 아이콘 버튼에는 동작 이름 붙이기

실습의 돋보기 버튼은 툴팁과 접근 가능한 이름을 둘 다 지정합니다. 이름은 아이콘의 모양보다 클릭했을 때 하는 일을 담습니다. RSIS 검색창의 돋보기는 장식이고, 입력할 대상인 `JTextField`에 접근 가능한 이름을 둡니다. 상세 화면의 뒤로 가기 버튼에 붙은 이름도 “검색 목록으로 돌아가기”처럼 도착 지점을 말합니다. [검색 입력 이름](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/base/SearchField.java#L57-L75) · [상세 화면의 뒤로 가기 버튼](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/detail/StoreDetailScreen.java#L122-L124)

테마 전체에서 검색 돋보기에 어떤 색을 공급하는지는 [Figma 색상 토큰을 Swing 팔레트에 적용하는 글](/posts/java-swing-figma-light-dark-theme/)에서 이어서 설명합니다.

![기본과 입력됨, 비활성 상태의 라이트 검색 필드](/assets/images/2026-11-30/rsis-search-icon-light.png)
_그림 1. 동일한 검색 SVG가 라이트 팔레트의 글자색 계열로 그려집니다._

![기본과 입력됨, 비활성 상태의 다크 검색 필드](/assets/images/2026-11-30/rsis-search-icon-dark.png)
_그림 2. 다크 팔레트의 검색 아이콘입니다. 검색 필드 갤러리의 같은 영역을 잘랐습니다._

## 갤러리와 테스트로 확인하기

RSIS에서 다음 명령을 실행하면 두 테마의 검색창이 `build/component-gallery/light.png`와 `build/component-gallery/dark.png`에 들어갑니다. 테스트는 등록한 각 아이콘을 이미지에 그려 실제 픽셀이 생기는지 검사합니다. 갤러리에서는 검색창의 기본·입력 완료·비활성 상태를 나란히 비교할 수 있습니다. [갤러리 코드](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/dev/ComponentGallery.java#L55-L89) · [아이콘 페인팅 테스트](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/ui/components/ComponentsTest.java#L45-L69)

```bash
./gradlew test --tests org.example.rsis.ui.components.ComponentsTest
./gradlew componentGallery
```

- SVG와 라이선스 고지가 배포 JAR에 함께 들어가는지 확인합니다.
- 밝고 어두운 배경에서 선 색을 확인하고, 확대 배율에서 논리 크기를 비교합니다.
- 아이콘만 있는 버튼을 키보드로 실행하고 접근 가능한 이름을 확인합니다.
