---
title: "Swing 커스텀 UI를 키보드만으로 조작하기"
description: "RSIS의 검색 필터, 음식점 목록, 상세 탭을 키보드로 조작합니다. Swing 키 바인딩과 포커스 링, 접근 가능한 이름을 연결하는 방법을 설명합니다."
date: 2026-11-30 00:00:06 +0900
tags: [java, swing, testing]
alt_url: /en/posts/java-swing-keyboard-navigation/
---

> RSIS에서 키보드로 검색하고, 지역 필터를 고르고, 음식점 상세의 탭을 옮기는 흐름을 만듭니다. Swing의 키 바인딩에 각 동작을 연결하고, 포커스 위치와 선택 상태가 화면에서 구분되게 합니다.

예제는 Java 17의 Swing을 사용합니다.

## 탐색 흐름부터 정하기

커스텀 필터 칩과 탭을 그렸다면 키보드로 화면을 어떻게 지나갈지도 정해야 합니다. 저는 음식점 이름을 입력한 뒤 지역 조건을 바꾸고, 결과 목록의 행을 열고, 상세 화면에서 다른 탭을 보는 작업을 기준으로 삼았습니다. 이 흐름에서는 `Tab`과 `Shift+Tab`으로 컴포넌트 사이를 이동합니다. 화살표나 `Enter`는 현재 포커스를 가진 위젯 안의 동작에 씁니다.

| 포커스 위치 | 키 | 동작 |
| --- | --- | --- |
| 지역 필터 칩 | `Enter`, `↓` | 메뉴 열기 |
| 음식점 결과 목록 | `↑`, `↓`, `Enter` | 행 이동, 선택한 상세 열기 |
| 상세 탭 바 | `←`, `→`, `Home`, `End` | 인접 탭, 처음 탭 또는 마지막 탭 선택 |

필터가 열리면 RSIS는 현재 선택한 항목을 Swing 메뉴의 선택 경로에 올립니다. 목록에서는 기존 `JList`가 행 이동을 맡고 `Enter`만 추가합니다. 상세 탭은 한 개의 컴포넌트가 여러 탭을 그리므로, 화살표를 눌렀을 때 선택 인덱스를 직접 바꿉니다. [필터 칩](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/base/FilterChip.java#L44-L67) · [메뉴 선택 경로](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/base/DropdownMenu.java#L67-L94)

## InputMap과 ActionMap으로 키를 연결하기

`InputMap`은 `KeyStroke`를 동작 이름에 연결하고, `ActionMap`은 그 이름에 해당하는 `Action`을 찾습니다. 같은 동작을 다른 키에서도 호출할 수 있습니다. 필터의 `Enter`와 `↓`가 같은 `open` 동작에 연결되는 이유입니다. 범위는 현재 위젯이 포커스를 가진 `WHEN_FOCUSED`로 제한합니다. 그래야 검색창에서 화살표를 쓰거나 다른 버튼에서 `Enter`를 눌렀을 때 각 위젯의 동작이 유지됩니다.

포커스를 가진 위젯에 적절한 바인딩이 없다면 Swing은 상위 컨테이너와 포커스된 창 범위도 확인합니다. 자식 여러 개에 공통으로 적용해야 하는 동작에는 상위 컨테이너 바인딩을 고려하고, 창 전체에서 쓰는 단축키에는 충돌이 없는 조합을 고릅니다. 기존 `JList`나 `JTabbedPane`의 키 동작으로 요구사항을 충족한다면 기본 동작을 유지하는 게 좋습니다. [Oracle Swing 키 바인딩 문서](https://docs.oracle.com/javase/tutorial/uiswing/misc/keybinding.html)

아래를 `ListKeys.java`로 저장해 `java ListKeys.java`로 실행합니다. 목록에 포커스를 두고 위아래 화살표로 행을 바꾼 뒤 `Enter`를 누르면 상태 레이블이 바뀝니다. 목록의 선택이 비어 있으면 아무 음식점도 열지 않습니다.

```java
import java.awt.BorderLayout;
import java.awt.event.ActionEvent;
import java.awt.event.KeyEvent;
import javax.swing.*;

class ListKeys {
    public static void main(String[] args) {
        SwingUtilities.invokeLater(() -> {
            var list = new JList<>(new String[]{"봄 식당", "강변 식당"});
            var status = new JLabel("상세를 열 음식점을 고르세요");
            list.getAccessibleContext().setAccessibleName("음식점 검색 결과");
            list.getInputMap(JComponent.WHEN_FOCUSED)
                    .put(KeyStroke.getKeyStroke(KeyEvent.VK_ENTER, 0), "open");
            list.getActionMap().put("open", new AbstractAction() {
                @Override
                public void actionPerformed(ActionEvent event) {
                    String selected = list.getSelectedValue();
                    if (selected != null) {
                        status.setText("열린 상세 · " + selected);
                    }
                }
            });

            var frame = new JFrame("키보드 음식점 탐색");
            frame.setDefaultCloseOperation(WindowConstants.EXIT_ON_CLOSE);
            var search = new JTextField();
            search.getAccessibleContext().setAccessibleName("음식점 이름 검색");
            frame.add(search, BorderLayout.NORTH);
            frame.add(new JScrollPane(list), BorderLayout.CENTER);
            frame.add(status, BorderLayout.SOUTH);
            frame.setSize(360, 220);
            frame.setVisible(true);
        });
    }
}
```

## 선택과 포커스를 각각 표시하기

선택은 어느 데이터가 활성 상태인지 나타내고, 포커스는 다음 키 입력이 어디로 갈지 나타냅니다. 상세 탭에서 다른 버튼으로 `Tab` 이동했을 때, 선택한 탭은 그대로 보이면서 탭의 포커스 링은 사라져야 합니다. RSIS의 `TabBar`는 포커스를 얻거나 잃을 때 다시 그립니다. 링을 그리는 기준은 실제 포커스 소유 여부라 마우스 클릭으로 포커스를 받은 경우에도 표시될 수 있습니다.

탭 이름과 순서도 접근성 정보에 반영합니다. RSIS는 탭 바에 `PAGE_TAB_LIST` 역할을 지정하고 현재 탭 이름과 위치를 접근 가능한 이름으로 제공하며, 필터 칩에는 필터의 이름과 현재 값을 붙입니다. 코드로 이 값들을 확인할 수 있고, 보조 기술이 실제로 어떻게 읽는지는 사용 환경에서 확인합니다. [TabBar 접근성 컨텍스트](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/base/TabBar.java#L164-L180)

![키보드로 열어 첫 항목에 포커스가 있는 RSIS 구·군 필터](/assets/images/2026-11-30/rsis-keyboard-filter.png)
_그림 1. Enter를 눌렀을 때 구·군 선택지가 열린 실제 창입니다._

![오른쪽 화살표로 이동한 RSIS 리뷰 탭에 포커스 링이 표시된 화면](/assets/images/2026-11-30/rsis-keyboard-review-tab.png)
_그림 2. 목록에서 Enter로 상세를 열고, 탭에 포커스를 둔 뒤 오른쪽 화살표로 리뷰 탭을 선택했습니다._

## 로직 테스트와 데스크톱 동작 확인하기

아래 테스트는 선택한 행을 열도록 `ActionMap`의 동작을 직접 호출합니다. 이렇게 하면 데스크톱 없이 콜백을 확인할 수 있습니다. 실제 키가 그 동작에 도달하는지, 필터를 닫은 뒤 탐색을 계속할 수 있는지, 화면을 바꾼 뒤 포커스 링이 보이는지는 앱을 열고 별도로 확인합니다. [RSIS 컴포넌트 테스트](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/ui/components/ComponentsTest.java#L109-L124)

```bash
./gradlew test --tests 'org.example.rsis.ui.components.ComponentsTest.restaurantListSelectsByIdAndOpensOnEnter'
```

- [ ] 검색창에서 필터로 이동해 `Enter`로 열고, 화살표로 값을 선택합니다. 다시 열어 `Escape`로 닫는 경로도 확인합니다.
- [ ] 목록에서 행을 바꾼 뒤 `Enter`로 상세를 열고, 탭 바에 포커스를 둔 다음 화살표로 탭을 옮깁니다.
- [ ] `Shift+Tab`으로도 되돌아갈 수 있고, 포커스가 떠나면 선택 표시만 남습니다.
