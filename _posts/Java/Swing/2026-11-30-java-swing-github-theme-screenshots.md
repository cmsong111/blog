---
title: "Swing 화면을 캡처해 GitHub에서 라이트·다크로 보여주기"
description: "Swing 패널을 헤드리스에서 PNG로 렌더링하고, GitHub Markdown의 picture 요소로 같은 화면의 라이트·다크 스크린샷을 전환합니다."
date: 2026-11-30 00:00:05 +0900
tags: [java, swing, github, documentation]
alt_url: /en/posts/java-swing-github-theme-screenshots/
---

> 같은 Swing 화면을 라이트와 다크 PNG로 만들어 두면 GitHub에서 읽는 사람의 테마에 맞춰 한 장을 표시할 수 있습니다. RSIS의 화면 갤러리부터 Markdown의 `<picture>`까지 연결합니다.

## 같은 데이터로 라이트·다크 화면 준비하기

두 테마를 비교하려면 비교하는 화면의 조건부터 맞춰야 합니다. 목록의 검색어와 필터, 선택한 음식점, 창 크기가 바뀌면 색 변화와 상태 변화를 한눈에 분리하기 어렵습니다. 저는 RSIS의 탐색 갤러리에서 같은 시드 데이터를 담은 임시 DB와 같은 화면 상태를 사용하고, 팔레트만 바꿉니다. 두 기본 탐색 화면의 크기는 모두 `1440×920`입니다. 환경의 운영체제 테마와 무관하게 각각의 팔레트를 지정합니다.

```bash
./gradlew exploreGallery componentGallery
```

탐색 화면은 `build/screen-gallery/explore-light.png`, `build/screen-gallery/explore-dark.png`에 생성됩니다. 버튼이나 필터처럼 공통 컴포넌트를 설명할 때는 `build/component-gallery/light.png`와 `dark.png`를 사용합니다. 작업을 처음 정의할 때 팔레트에 넣은 색과 스냅샷을 비교하는 방법은 [Swing 테마 구현](/posts/java-swing-figma-light-dark-theme/)에 정리했습니다. [갤러리 작업과 출력 경로](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/build.gradle#L95-L113) · [탐색 갤러리 입력 데이터](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/dev/ExploreScreenGallery.java#L67-L95)

![GitHub Markdown에 사용할 라이트 탐색 화면](/assets/images/2026-11-30/rsis-explore-light.png)
_그림 1. 갤러리가 생성한 1440×920 라이트 이미지입니다._

![GitHub Markdown 다크 조건에 사용할 탐색 화면](/assets/images/2026-11-30/rsis-explore-dark.png)
_그림 2. 같은 장면의 다크 이미지입니다. 두 파일을 아래 Markdown 예제에 사용할 수 있습니다._

## 창을 만들지 않고 JPanel을 PNG로 그리기

갤러리의 루트는 `JFrame` 대신 `JPanel`입니다. 크기를 준 뒤 컨테이너 트리를 순회하며 `doLayout()`을 호출합니다. 네이티브 창이 없어도 레이아웃 매니저가 자식의 위치와 크기를 계산할 수 있도록 만드는 과정입니다. 화면 트리를 준비하고 그리는 작업은 Swing의 이벤트 디스패치 스레드에서 실행합니다. 마지막으로 `printAll()`에 이미지의 그래픽 객체를 전달하면 컴포넌트와 자식의 그리기 결과가 픽셀로 남습니다. RSIS의 탐색 갤러리는 줄바꿈과 분할 영역의 폭이 결정된 뒤 레이아웃을 한 번 더 수행합니다. [RSIS 렌더링 소스](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/dev/ExploreScreenGallery.java#L103-L150) · [Java 17의 Component.printAll](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/java/awt/Component.html#printAll(java.awt.Graphics))

Java 17에서 작은 예제를 실행해 그리기 경로만 확인할 수 있습니다. 중첩된 패널은 RSIS 갤러리처럼 각 자식 컨테이너에도 레이아웃을 적용합니다.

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

## GitHub Markdown에서 테마에 맞는 이미지 선택하기

README 옆 `screenshots/` 디렉터리에 PNG 두 장을 두면 현재 브랜치의 문서에서 상대 경로로 참조할 수 있습니다. `<source>`의 조건을 만족할 때는 다크 이미지를 사용하고, 나머지 경우에는 `<img>`에 지정한 라이트 이미지가 표시됩니다. 두 파일이 같은 정보를 전달하므로 대체 텍스트는 두 이미지에 공통으로 보이는 화면을 설명합니다. [GitHub의 테마 이미지 안내](https://github.blog/developer-skills/github/how-to-make-your-images-in-markdown-on-github-adjust-for-dark-mode-and-light-mode/) · [README 상대 경로 규칙](https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/customizing-your-repository/about-readmes#relative-links-and-image-paths-in-markdown-files)

```html
<picture>
  <source media="(prefers-color-scheme: dark)"
          srcset="./screenshots/explore-dark.png">
  <img src="./screenshots/explore-light.png"
       alt="지역 필터와 음식점 검색 결과가 있는 RSIS 탐색 화면">
</picture>
```

이슈나 PR에 파일을 첨부했다면 편집기가 삽입한 링크에서 이미지 URL을 확인합니다. 다크 이미지 URL은 `srcset`, 라이트 이미지 URL은 `src`에 넣습니다. 첨부 파일의 접근 범위는 저장소 공개 범위와 연결되므로, 공개 문서에 재사용할 때는 독자가 접근할 수 있는 URL인지 확인합니다. 예를 들어 예제의 상대 경로를 각각 `DARK_ATTACHMENT_URL`과 `LIGHT_ATTACHMENT_URL` 자리에 복사한 URL로 바꿉니다. [GitHub 파일 첨부 안내](https://docs.github.com/en/get-started/writing-on-github/working-with-advanced-formatting/attaching-files)

## 캡처 방법과 검증 범위 정하기

| 필요한 화면 | 적합한 방법 |
| --- | --- |
| 라이트·다크나 빈 목록 등 재현할 수 있는 상태 | 헤드리스 갤러리 |
| 실제 키보드 포커스, 창 장식, 열려 있는 팝업 | 데스크톱에서 앱을 띄운 뒤 캡처하거나 녹화 |
| 두 테마 차이 자체를 같이 읽어야 하는 글 | 본문에서 두 이미지를 나란히 비교 |

이 방법이 만드는 것은 특정 데이터와 크기에 대한 정지 이미지입니다. 실제 키보드 입력이나 운영체제별 창 동작을 증명해야 한다면 데스크톱에서 직접 검증합니다. GitHub에서는 해당 README나 작성 화면에서 미리보기로 확인한 뒤, 두 테마에서 어떤 이미지가 선택되는지 비교합니다. 앱 시작 시 팔레트를 고르는 절차와 GitHub 페이지의 이미지 선택은 각각 따로 확인할 수 있습니다.

## 게시 전 확인하기

- [ ] 라이트·다크 PNG의 데이터와 크기가 일치합니다.
- [ ] 상대 경로나 업로드 URL을 독자가 열 수 있고, 다크 조건 없이도 라이트 이미지가 보입니다.
- [ ] GitHub의 라이트와 다크에서 이미지가 맞게 선택되고 대체 텍스트가 화면 내용을 설명합니다.
