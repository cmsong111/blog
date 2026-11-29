---
title: "Java Swing에서 사이드바와 본문을 재사용하는 UI 템플릿 만들기"
description: "RSIS의 단일 JFrame에 사이드바와 화면 영역을 배치하고, CardLayout과 화면 팩토리로 새 패널을 붙이는 과정을 실행 가능한 예제로 설명합니다."
date: 2026-11-30 00:00:01 +0900
tags: [java, swing, architecture, refactoring]
alt_url: /en/posts/java-swing-ui-template/
---

> RSIS의 목록과 상세 화면은 각각 창을 열었습니다. 창을 하나로 합치고 사이드바와 본문의 경계를 정한 뒤, 화면 등록 한 곳에서 새 패널을 붙일 수 있게 바꿨습니다.

Java 17과 RSIS의 `refactor-v2`를 기준으로 설명합니다. 실습 코드는 JDK만 있으면 됩니다.

## 화면마다 창을 만들던 구조

이전 `StoreList`는 직접 `JFrame`을 만들고 `setBounds()`로 검색창과 목록을 배치했습니다. 음식점을 열 때는 `StoreDetail`을 새로 생성했습니다. 화면마다 제목 표시줄과 창 닫기 동작이 생겼고, 탐색 메뉴를 공통으로 쓰려면 각 창에 같은 구성을 심어야 했습니다. [이전 StoreList](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/view/store/StoreList.java#L130-L150)

RSIS에서는 음식점 탐색, 추천, 설정을 하나의 창에서 오갑니다. 메뉴는 그 자리에 두고 눌렀을 때 가운데 본문만 교체하는 구조가 필요했습니다. 창이 따로 필요한 작업은 소유 창을 가진 `JDialog`로 열 수 있습니다.

| 화면 요구 | 적합한 구조 |
| --- | --- |
| 서로 관련된 화면을 공통 메뉴로 이동 | `JFrame` 하나와 본문 `CardLayout` |
| 짧은 확인이나 입력을 끝내고 원래 작업에 복귀 | 소유 창을 둔 `JDialog` |
| 두 문서를 나란히 두고 서로 다른 창으로 작업 | 문서마다 독립 `JFrame` |

## 공통 창과 본문 나누기

`MainFrame`은 루트 패널에 `BorderLayout`을 설치합니다. `WEST`에는 `AppShellSidebar`, `CENTER`에는 라우터의 카드 컨테이너를 넣습니다. 메뉴와 본문은 같은 창에 있지만 레이아웃이 맡는 범위는 다릅니다. 바깥 레이아웃이 둘의 위치와 너비를 정하면, 안쪽 레이아웃은 주어진 본문 영역에서 어떤 패널을 표시할지 결정합니다. 새 화면은 자기 본문을 구성하므로 메뉴 코드를 끌어올 필요가 없습니다. [MainFrame](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/navigation/MainFrame.java#L33-L41)

`CardLayout`에는 이름을 붙인 컴포넌트 여러 개를 넣을 수 있습니다. `show(container, key)`는 같은 부모 안에서 해당 카드를 표시하고 이전 카드를 숨깁니다. 숨겨진 패널은 부모에 남기 때문에 생성과 표시 시점을 따로 정할 수 있습니다. 화면에서 시작한 타이머나 리스너의 수명은 애플리케이션에서 관리합니다. [JDK 17 CardLayout 문서](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/java/awt/CardLayout.html)

## 라우터에서 화면 생성과 전환 맡기기

RSIS는 시작할 때 라우트 타입별 화면 팩토리를 등록합니다. 라우터는 처음 방문한 타입의 팩토리를 호출하고, 패널을 한 번만 카드 컨테이너에 추가합니다. 이후 방문에서는 저장된 화면 인스턴스에 현재 라우트를 넘깁니다. 예를 들어 서로 다른 음식점 ID를 열어도 상세 카드 한 개가 두 라우트를 처리합니다. [화면 등록](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/RsisApplication.java#L267-L285) · [CardLayoutRouter](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/navigation/CardLayoutRouter.java#L106-L125)

전환 순서는 이전 화면의 `onLeave()`, 다음 화면의 `onEnter(route)`, `cards.show(...)`, 경로 변경 알림입니다. 이 순서를 정해 두면 화면이 구독을 시작하거나 해제할 지점을 알 수 있고, 사이드바도 현재 경로에 맞춰 선택 표시를 바꿀 수 있습니다. 화면을 다시 만들지 않고 목록으로 돌아가는 과정은 [검색 상태를 유지하는 글](/posts/java-swing-restore-list-state/)에 따로 정리했습니다.

## 작은 예제에 메뉴 하나 더 붙이기

다음 코드를 `SwingShell.java`로 저장하고 `java SwingShell.java`를 실행합니다. 첫 화면 입력란에 몇 글자를 작성하고 설정으로 이동한 뒤 돌아오면, 같은 패널 인스턴스에 입력이 남아 있습니다. `Page`에 문자열 키와 생성 함수를 두어 화면 생성과 표시에 쓰는 키를 함께 관리했습니다.

```java
import java.awt.BorderLayout;
import java.awt.CardLayout;
import java.awt.Dimension;
import java.awt.GridLayout;
import java.util.HashSet;
import java.util.List;
import java.util.Set;
import java.util.function.Supplier;
import javax.swing.*;

public class SwingShell {
    record Page(String id, String label, Supplier<JPanel> create) {}

    public static void main(String[] args) {
        SwingUtilities.invokeLater(SwingShell::open);
    }

    private static void open() {
        List<Page> pages = List.of(
                new Page("explore", "Explore", () -> page("Find a restaurant")),
                new Page("settings", "Settings", () -> page("Application settings"))
        );

        CardLayout cards = new CardLayout();
        JPanel content = new JPanel(cards);
        JPanel sidebar = new JPanel(new GridLayout(0, 1, 0, 6));
        JPanel navigation = new JPanel(new BorderLayout());
        navigation.add(sidebar, BorderLayout.NORTH);
        Set<String> mounted = new HashSet<>();

        for (Page page : pages) {
            JButton button = new JButton(page.label());
            button.addActionListener(e -> show(page, content, cards, mounted));
            sidebar.add(button);
        }

        JPanel root = new JPanel(new BorderLayout(12, 0));
        root.setBorder(BorderFactory.createEmptyBorder(12, 12, 12, 12));
        root.add(navigation, BorderLayout.WEST);
        root.add(content, BorderLayout.CENTER);
        show(pages.get(0), content, cards, mounted);

        JFrame frame = new JFrame("Restaurant information");
        frame.setDefaultCloseOperation(WindowConstants.EXIT_ON_CLOSE);
        frame.setContentPane(root);
        frame.setMinimumSize(new Dimension(440, 240));
        frame.pack();
        frame.setLocationByPlatform(true);
        frame.setVisible(true);
    }

    private static void show(Page page, JPanel content, CardLayout cards, Set<String> mounted) {
        if (!mounted.contains(page.id())) {
            content.add(page.create().get(), page.id());
            mounted.add(page.id());
        }
        cards.show(content, page.id());
    }

    private static JPanel page(String title) {
        JPanel panel = new JPanel(new BorderLayout(0, 8));
        panel.setPreferredSize(new Dimension(460, 260));
        JPanel form = new JPanel(new BorderLayout(0, 8));
        form.add(new JLabel(title), BorderLayout.NORTH);
        form.add(new JTextField(18), BorderLayout.CENTER);
        panel.add(form, BorderLayout.NORTH);
        return panel;
    }
}
```

세 번째 메뉴를 만들려면 아래 항목을 `List.of(...)`에 추가합니다. 버튼 리스너와 카드 전환은 기존 공통 코드가 처리합니다. 키는 각 화면에 고유하게 두어야 합니다.

```java
new Page("about", "About", () -> page("About this application"))
```

![공통 사이드바를 유지하며 음식점 탐색, 추천, 시스템 설정 순으로 바뀌는 RSIS](/assets/images/2026-11-30/rsis-shell-navigation.gif)
_그림 1. 실행 중인 RSIS 창에서 본문을 바꾼 장면입니다. 전환한 순서대로 캡처를 연결했습니다._

## 작은 창에서 본문이 줄어드는 방식 확인하기

공통 창을 만들고 나면 화면 크기 변경도 같은 기준으로 확인할 수 있습니다. RSIS의 탐색 화면은 본문이 좁거나 낮을 때 카드 여백과 분할창 간격을 줄입니다. 높이가 더 부족하면 본문에 세로 스크롤을 허용합니다. 사이드바 너비와 탐색 화면 내부 여백이 서로 다른 계층에 있어, 탐색 화면의 밀도를 낮춰도 다른 패널의 배치는 그대로 관리할 수 있습니다. [탐색 화면의 크기 대응](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/explore/ExploreScreen.java#L179-L262)

RSIS 저장소에서 `./gradlew exploreGallery`를 실행하면 `build/screen-gallery`에 `explore-light.png`와 `explore-compact-1024.png`가 생성됩니다. 작은 이미지에서 필터와 목록이 배치되는 위치를 비교합니다. 실제 창에서는 탐색, 추천, 설정을 클릭하며 제목 표시줄과 사이드바가 한 창에 남는지 확인합니다. 라우터의 화면 재사용과 뒤로 가기는 아래 테스트로 확인할 수 있습니다. [라우터 테스트](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/ui/navigation/CardLayoutRouterTest.java#L36-L72)

```bash
./gradlew test --tests org.example.rsis.ui.navigation.CardLayoutRouterTest
```

![넓은 RSIS 탐색 화면과 왼쪽 사이드바](/assets/images/2026-11-30/rsis-explore-light.png)
_그림 2. 탐색 화면의 넓은 레이아웃입니다._

![1024×680 탐색 화면에서 검색 필터와 결과 목록이 보이는 모습](/assets/images/2026-11-30/rsis-explore-compact.png)
_그림 3. 작은 화면에서는 사이드바와 본문의 간격이 줄어듭니다. 갤러리는 이 장면에서 해운대구 필터도 적용합니다._

## 적용 전 확인할 점

- 창 닫기는 공통 프레임이 맡고, 화면 이동은 라우터가 담당합니다.
- 화면 키를 중복 없이 배정하고, 숨겨진 화면의 구독은 종료합니다.
- 화면 팩토리와 전환을 Swing EDT에서 실행하고, 디스크나 네트워크 작업은 해당 스레드 밖에서 수행합니다.
- 최소 창 크기에서도 필요한 입력과 목록에 접근할 수 있는지 확인합니다.
