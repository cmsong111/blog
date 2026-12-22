---
title: "Java Swing에서 사이드바와 본문을 재사용하는 UI 템플릿 만들기"
description: "RSIS에서 사이드바를 공통 JFrame에 두고 CardLayout으로 본문을 바꿉니다. 새 메뉴에 패널을 연결하는 과정을 실행 예제로 정리합니다."
date: 2026-11-30 00:00:01 +0900
tags: [java, swing, architecture, refactoring]
alt_url: /en/posts/java-swing-ui-template/
---

> RSIS에서는 목록과 상세 화면을 각각 다른 창에서 열었습니다. 한 창에 탐색 메뉴를 두고 본문 패널만 바꾸도록 고치니, 화면을 등록하는 곳에서 새 메뉴와 패널을 함께 추가할 수 있었습니다.

Java 17과 RSIS의 `refactor-v2`를 기준으로 설명합니다. 실습 코드는 JDK만 있으면 됩니다.

## 화면마다 창을 만들던 구조

기존 `StoreList`는 `JFrame`을 상속하고 `setBounds()`로 검색창과 목록을 배치했습니다. 음식점을 선택하면 `StoreDetail`을 새 창으로 열었습니다. 제목 표시줄과 닫기 동작을 창마다 관리했습니다. 여러 화면에서 같은 탐색 메뉴를 쓰려면 창마다 다시 넣어야 했습니다. [이전 StoreList](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/view/store/StoreList.java#L130-L150)

RSIS에서는 음식점 탐색, 추천, 설정을 하나의 창에서 오갑니다. 사이드바는 왼쪽에 두고, 메뉴를 고르면 가운데 패널을 교체합니다. 짧은 확인이나 입력에는 메인 창을 소유자로 지정한 `JDialog`를 사용할 수 있습니다.

| 화면 요구 | 적합한 구조 |
| --- | --- |
| 서로 관련된 화면을 공통 메뉴로 이동 | `JFrame` 하나와 본문 `CardLayout` |
| 짧은 확인이나 입력을 끝내고 원래 작업에 복귀 | 소유 창을 둔 `JDialog` |
| 두 문서를 나란히 두고 서로 다른 창으로 작업 | 문서마다 독립 `JFrame` |

## 공통 창과 본문 나누기

`MainFrame`은 루트 패널에 `BorderLayout`을 설치합니다. `WEST`에는 `AppShellSidebar`, `CENTER`에는 라우터의 카드 컨테이너를 넣습니다. `BorderLayout`이 사이드바와 본문의 자리를 잡고, 본문 안의 `CardLayout`이 표시할 패널을 고릅니다. 새 화면을 만들 때는 본문에서 쓸 컴포넌트만 구성합니다. [MainFrame](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/navigation/MainFrame.java#L33-L41)

`CardLayout`에는 이름을 붙인 컴포넌트 여러 개를 넣을 수 있습니다. `show(container, key)`는 같은 부모 안에서 해당 카드를 표시하고 이전 카드를 숨깁니다. 숨겨진 패널은 부모에 남기 때문에 생성과 표시 시점을 따로 정할 수 있습니다. 화면에서 시작한 타이머나 리스너의 수명은 애플리케이션에서 관리합니다. [JDK 17 CardLayout 문서](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/java/awt/CardLayout.html)

## 라우터에서 화면 생성과 전환 맡기기

RSIS는 시작할 때 라우트 타입별 화면 팩토리를 등록합니다. 라우터는 처음 방문한 타입의 팩토리를 호출하고, 패널을 한 번만 카드 컨테이너에 추가합니다. 이후 방문에서는 저장된 화면 인스턴스에 현재 라우트를 넘깁니다. 예를 들어 서로 다른 음식점 ID를 열어도 상세 카드 한 개가 두 라우트를 처리합니다. [화면 등록](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/RsisApplication.java#L267-L285) · [CardLayoutRouter](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/navigation/CardLayoutRouter.java#L106-L125)

전환 순서는 이전 화면의 `onLeave()`, 다음 화면의 `onEnter(route)`, `cards.show(...)`, 경로 변경 알림입니다. 화면은 진입과 이탈 시점에 구독을 시작하거나 해제합니다. 사이드바는 경로 변경 알림을 받아 선택 표시를 갱신합니다. 화면을 다시 만들지 않고 목록으로 돌아가는 과정은 [검색 상태를 유지하는 글](/posts/java-swing-restore-list-state/)에 따로 정리했습니다.

이 단일 창 구조에도 트레이드오프가 있습니다. 라우터에 등록한 카드가 많아지고 각 화면이 무거운 리소스를 오래 쥐고 있으면 숨긴 패널이 메모리를 계속 차지합니다. 또한 사용자가 두 음식점이나 두 문서를 나란히 비교해야 하는 작업 흐름이라면 `CardLayout` 한 장에 모든 화면을 묶기보다 독립 `JFrame`이나 분할 창을 제공해야 합니다. RSIS는 한 번에 하나의 탐색·상세 흐름에 집중하는 앱이므로 단일 `JFrame`과 지연 생성 라우터가 관리 복잡도를 가장 잘 낮춰 주었습니다.

> 주의: `CardLayout`은 숨겨진 카드를 포함해 등록된 모든 카드 중 가장 큰 `preferredSize`를 기준으로 컨테이너 크기를 계산합니다. 카드를 지연 생성하면 첫 `pack()` 이후에 더 큰 카드가 추가될 때 창 크기나 내부 배치가 달라질 수 있으므로, 프레임의 최소 크기(`setMinimumSize`)와 본문 스크롤 정책을 함께 설계해야 합니다. 또한 숨겨진 카드의 타이머·구독을 `onLeave()`에서 멈추지 않으면 백그라운드 이벤트가 계속 쌓입니다.
{: .prompt-warning }

## 작은 예제에 메뉴 하나 더 붙이기

다음 코드를 `SwingShell.java`로 저장하고 `java SwingShell.java`를 실행합니다. 첫 화면에 몇 글자를 입력한 뒤 설정으로 갔다가 돌아옵니다. 패널을 재사용하므로 입력이 그대로 보입니다. `Page`에 메뉴 이름, 카드 키, 패널 생성 함수를 함께 둡니다.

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

세 번째 메뉴를 만들려면 아래 항목을 `List.of(...)`에 추가합니다. 공통 코드가 버튼을 만들고 해당 카드를 연결합니다. 새 화면에는 고유한 키를 지정합니다.

```java
new Page("about", "About", () -> page("About this application"))
```

![공통 사이드바를 유지하며 음식점 탐색, 추천, 시스템 설정 순으로 바뀌는 RSIS](/assets/images/2026-11-30/rsis-shell-navigation.gif)
_그림 1. 탐색, 추천, 설정을 차례로 연 RSIS 창입니다. 사이드바 오른쪽 패널이 바뀝니다._

## 작은 창에서 본문이 줄어드는 방식 확인하기

RSIS의 탐색 화면은 본문이 좁거나 낮을 때 카드 여백과 분할 패널 간격을 줄입니다. 여백을 줄인 뒤에도 콘텐츠가 넘치면 본문을 세로로 스크롤할 수 있습니다. 공통 프레임이 사이드바 너비를 정하고, 탐색 패널이 내부 여백을 조절합니다. [탐색 화면의 크기 대응](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/explore/ExploreScreen.java#L179-L262)

RSIS 저장소에서 `./gradlew exploreGallery`를 실행하면 `build/screen-gallery`에 `explore-light.png`와 `explore-compact-1024.png`가 생성됩니다. 두 이미지에서 필터와 목록의 위치를 비교합니다. 앱에서도 탐색, 추천, 설정을 차례로 열어 같은 창과 사이드바 안에서 전환되는지 확인합니다. 라우터의 화면 재사용과 뒤로 가기는 아래 테스트로 확인할 수 있습니다. [라우터 테스트](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/ui/navigation/CardLayoutRouterTest.java#L36-L72)

```bash
./gradlew test --tests org.example.rsis.ui.navigation.CardLayoutRouterTest
```

![넓은 RSIS 탐색 화면과 왼쪽 사이드바](/assets/images/2026-11-30/rsis-explore-light.png)
_그림 2. 여유가 있는 창에서는 필터 아래에 검색 결과와 음식점 미리보기를 나란히 표시합니다._

![1024×680 탐색 화면에서 검색 필터와 결과 목록이 보이는 모습](/assets/images/2026-11-30/rsis-explore-compact.png)
_그림 3. 1024×680 화면에서는 본문 여백을 줄였습니다. 이 캡처에는 해운대구 필터가 적용되어 있습니다._

## 적용 전 확인할 점

- [ ] 창 닫기와 최소 크기 정책은 공통 프레임이 맡고, 화면 전환과 이력 관리는 라우터가 담당합니다.
- [ ] 화면 키를 중복 없이 배정하고, 숨겨진 화면의 타이머와 구독은 `onLeave()`에서 종료합니다.
- [ ] 화면 팩토리와 전환을 Swing EDT에서 실행하고, 디스크나 네트워크 작업은 해당 스레드 밖에서 수행합니다.
- [ ] 최소 창 크기에서도 본문 여백 축소와 스크롤을 통해 주요 입력과 목록에 접근할 수 있는지 확인합니다.

{% linkpreview "https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/java/awt/CardLayout.html" %}

{% linkpreview "https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/java/awt/BorderLayout.html" %}
