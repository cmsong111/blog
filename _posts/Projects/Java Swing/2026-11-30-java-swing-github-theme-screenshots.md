---
title: "Swing 화면을 캡처해 GitHub에서 라이트·다크로 보여주기"
description: "Swing 창을 띄우지 않고 같은 화면의 라이트·다크 PNG를 만듭니다. GitHub Markdown에서 테마에 맞는 이미지를 표시하는 방법도 정리합니다."
date: 2026-11-30 00:00:05 +0900
tags: [java, swing, github, documentation]
alt_url: /en/posts/java-swing-github-theme-screenshots/
---

> RSIS 탐색 화면을 창 없이 라이트·다크 PNG 두 장으로 만들었습니다. GitHub Markdown에 `<picture>`로 두 파일을 지정하면 독자의 테마에 맞는 이미지가 표시됩니다.

## 같은 데이터로 라이트·다크 화면 준비하기

음식점 선택이나 창 크기가 달라지면 목록의 강조색과 필터 배치까지 달라질 수 있습니다. RSIS의 탐색 갤러리는 같은 시드 데이터를 담은 임시 DB와 같은 화면 상태를 사용합니다. 기본 탐색 화면은 둘 다 1,440 × 920픽셀로 그리고, 실행 환경의 테마와 관계없이 팔레트를 한 장씩 직접 지정합니다.

```bash
./gradlew exploreGallery componentGallery
```

`exploreGallery`는 `build/screen-gallery/`에 `explore-light.png`와 `explore-dark.png`를 저장합니다. 버튼과 필터를 따로 보여줄 때는 `componentGallery`가 `build/component-gallery/`에 만든 `light.png`와 `dark.png`를 사용합니다. 두 팔레트에 어떤 색을 넣었는지는 [Swing 테마 구현](/posts/java-swing-figma-light-dark-theme/)에 정리했습니다. [갤러리 작업과 출력 경로](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/build.gradle#L95-L113) · [탐색 갤러리 입력 데이터](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/dev/ExploreScreenGallery.java#L67-L95)

![라이트 테마가 적용된 RSIS 음식점 탐색 화면](/assets/images/2026-11-30/rsis-explore-light.png)
_그림 1. 탐색 갤러리에서 1,440 × 920픽셀로 그린 라이트 화면입니다._

![다크 테마에서 같은 결과와 선택 항목을 표시한 RSIS 음식점 탐색 화면](/assets/images/2026-11-30/rsis-explore-dark.png)
_그림 2. 검색 결과와 선택 항목을 그대로 두고 다크 팔레트로 그렸습니다._

## 창을 만들지 않고 JPanel을 PNG로 그리기

갤러리는 `JPanel`에 컴포넌트를 붙이고 패널의 크기를 지정합니다. 자식 컨테이너까지 순회하며 `doLayout()`을 호출하면 창을 표시하지 않아도 레이아웃 매니저가 각 컴포넌트의 위치와 크기를 계산합니다. RSIS는 줄바꿈과 분할 패널의 폭을 반영하기 위해 레이아웃을 한 번 더 수행합니다. 패널을 만드는 작업부터 `BufferedImage`의 그래픽 객체를 `printAll()`에 넘겨 그리기까지 Swing 이벤트 디스패치 스레드에서 실행합니다. [RSIS 렌더링 소스](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/dev/ExploreScreenGallery.java#L103-L150) · [Java 17의 Component.printAll](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/java/awt/Component.html#printAll(java.awt.Graphics))

아래 코드를 `PanelCapture.java`로 저장하고 Java 17에서 실행하면 레이블 하나를 담은 PNG 두 장이 생깁니다. 패널 안에 다른 컨테이너를 붙였다면 RSIS 갤러리처럼 자식에게도 `doLayout()`을 호출합니다.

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

> 헤드리스(`-Djava.awt.headless=true`) 환경에서는 `JFrame`이나 `JDialog` 같은 최상위 창을 생성하는 순간 `HeadlessException`이 발생하므로 반드시 창 없는 `JPanel` 계층만 렌더링해야 합니다. 또한 `setSize()`만 호출하고 자식 컨테이너까지 재귀적으로 `doLayout()`을 실행하지 않으면 중첩 패널의 크기가 `0×0`으로 남아 PNG 일부가 비어 보입니다. 비공개 저장소의 이슈 첨부 URL을 공개 README에 그대로 붙여 넣으면 외부 독자에게 이미지가 깨져 보인다는 점도 주의해야 합니다.
{: .prompt-warning }

## GitHub Markdown에서 테마에 맞는 이미지 선택하기

README와 같은 경로에 `screenshots/` 디렉터리를 두고 PNG 두 장을 넣으면 해당 브랜치의 파일을 상대 경로로 가리킬 수 있습니다. `<source>`에는 다크 모드에서 쓸 파일을 지정합니다. 조건에 맞는 `<source>`가 없으면 `<img>`의 라이트 이미지가 표시됩니다. `alt`에는 어느 쪽에도 해당하는 검색 필터와 결과 목록을 설명합니다. [GitHub의 테마 이미지 안내](https://github.blog/developer-skills/github/how-to-make-your-images-in-markdown-on-github-adjust-for-dark-mode-and-light-mode/) · [README 상대 경로 규칙](https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/customizing-your-repository/about-readmes#relative-links-and-image-paths-in-markdown-files)

```html
<picture>
  <source media="(prefers-color-scheme: dark)"
          srcset="./screenshots/explore-dark.png">
  <img src="./screenshots/explore-light.png"
       alt="지역 필터와 음식점 검색 결과가 있는 RSIS 탐색 화면">
</picture>
```

이슈나 PR에 PNG를 첨부하면 GitHub 편집기가 이미지 URL을 삽입합니다. 예제의 상대 경로 자리에 그 URL을 복사합니다. 다크 이미지는 `srcset`, 라이트 이미지는 `src`에 넣습니다. 비공개 저장소의 첨부 파일을 공개 문서에 다시 쓸 때는 독자도 URL을 열 수 있는지 확인합니다. [GitHub 파일 첨부 안내](https://docs.github.com/en/get-started/writing-on-github/working-with-advanced-formatting/attaching-files)

## 캡처 방법과 검증 범위 정하기

| 필요한 화면 | 적합한 방법 |
| --- | --- |
| 라이트·다크나 빈 목록 등 재현할 수 있는 상태 | 헤드리스 갤러리 |
| 실제 키보드 포커스, 창 장식, 열려 있는 팝업 | 데스크톱에서 앱을 띄운 뒤 캡처하거나 녹화 |
| 두 테마 차이 자체를 같이 읽어야 하는 글 | 본문에서 두 이미지를 나란히 비교 |

갤러리로는 고정된 데이터와 화면 크기에서 위젯이 어떻게 그려지는지 확인합니다. 포커스가 이동하거나 팝업이 열리는 장면은 데스크톱에서 앱을 띄워 캡처합니다. 저장소에 PNG를 직접 커밋하면 브랜치와 문서 버전이 함께 묶여 링크가 끊어지지 않는 대신 저장소 용량이 커질 수 있고, 이슈·PR 첨부 URL을 쓰면 저장소가 가벼워지는 대신 비공개 저장소 권한이나 URL 관리에 신경 써야 합니다. README는 GitHub 미리보기에서 연 뒤 페이지의 라이트와 다크를 바꿔 이미지가 교체되는지 봅니다. 이미지가 깨지면 테마 조건을 수정하기 전에 파일 URL부터 직접 열어 봅니다.

## 게시 전 확인하기

- [ ] 라이트·다크 PNG의 시드 데이터, 선택 항목, 뷰포트 크기(`1,440 × 920`)가 정확히 일치합니다.
- [ ] 헤드리스 캡처 시 중첩 컨테이너까지 `doLayout()`이 호출되어 잘리거나 빈 영역이 없는지 확인합니다.
- [ ] 상대 경로나 업로드 URL을 독자가 열 수 있고, `<source>` 조건이 맞지 않을 때도 `<img>` 라이트 이미지가 폴백으로 보입니다.
- [ ] GitHub 페이지의 라이트·다크 테마를 전환했을 때 이미지가 맞게 교체되고 대체 텍스트가 화면 내용을 설명합니다.

{% linkpreview "https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/java/awt/Component.html" %}
{% linkpreview "https://github.blog/developer-skills/github/how-to-make-your-images-in-markdown-on-github-adjust-for-dark-mode-and-light-mode/" %}
