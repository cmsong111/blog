---
title: "Swing 커스텀 UI를 키보드만으로 조작하기"
description: "검색 필터에서 음식점 목록을 거쳐 상세 탭까지 키보드로 이동합니다. RSIS에서 키를 연결한 범위와 포커스 링, 접근 가능한 이름을 살펴봅니다."
date: 2026-11-30 00:00:06 +0900
tags: [java, swing, testing]
alt_url: /en/posts/java-swing-keyboard-navigation/
---

> RSIS의 지역 필터를 열고 검색 결과에서 음식점을 고른 뒤, 상세 화면의 탭까지 키보드로 바꿀 수 있습니다. 위젯마다 필요한 키를 연결하고, 다음 키 입력을 받을 위치에 포커스 링을 표시했습니다.

예제는 Java 17의 Swing을 사용합니다.

## 탐색 흐름부터 정하기

필터 칩과 탭을 만든 뒤 키보드로 끝낼 수 있어야 할 동작을 정했습니다. 음식점 이름을 검색하고 지역을 고른 뒤, 결과 한 행을 열어 상세 화면의 다른 탭까지 이동하는 흐름입니다. `Tab`과 `Shift+Tab`은 다음이나 이전 컴포넌트로 포커스를 옮깁니다. 화살표와 `Enter`는 현재 포커스가 있는 위젯에서 동작합니다.

| 포커스 위치 | 키 | 동작 |
| --- | --- | --- |
| 지역 필터 칩 | `Enter`, `↓` | 메뉴 열기 |
| 음식점 결과 목록 | `↑`, `↓`, `Enter` | 행 이동, 선택한 상세 열기 |
| 상세 탭 바 | `←`, `→`, `Home`, `End` | 인접 탭, 처음 탭 또는 마지막 탭 선택 |

필터 메뉴를 열 때는 현재 값에 해당하는 항목을 Swing의 메뉴 선택 경로에 넣습니다. 그러면 그 항목부터 화살표로 이동할 수 있습니다. 결과 목록은 `JList`의 행 이동을 그대로 쓰고 `Enter`에 상세 열기를 연결합니다. 상세 탭은 컴포넌트 하나가 모두 그리므로 화살표를 누를 때 선택 인덱스를 직접 바꿉니다. [필터 칩](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/base/FilterChip.java#L44-L67) · [메뉴 선택 경로](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/base/DropdownMenu.java#L67-L94)

## InputMap과 ActionMap으로 키를 연결하기

Swing은 `InputMap`에서 `KeyStroke`에 연결된 이름을 찾고, 그 이름으로 `ActionMap`의 `Action`을 실행합니다. 필터에서는 `Enter`와 `↓`를 둘 다 `open`에 연결했습니다. `WHEN_FOCUSED`에 등록하면 필터에 포커스가 있을 때만 메뉴가 열립니다. 검색창의 화살표나 다른 버튼의 `Enter`는 각 컴포넌트에서 원래 동작대로 처리합니다.

Swing은 포커스가 있는 컴포넌트에서 키를 처리하지 못하면 상위 컨테이너와 현재 창의 바인딩도 검색합니다. 여러 자식이 공유하는 동작이라면 상위 컨테이너(`WHEN_ANCESTOR_OF_FOCUSED_COMPONENT`)를, 어느 컴포넌트에서든 실행할 단축키라면 창 범위(`WHEN_IN_FOCUSED_WINDOW`)를 사용합니다. 같은 창에서 여러 위젯이 동일한 키를 등록하면 충돌할 수 있습니다. `JList`나 `JTabbedPane`에 필요한 동작이 이미 있다면 그 바인딩을 그대로 씁니다. [Oracle Swing 키 바인딩 문서](https://docs.oracle.com/javase/tutorial/uiswing/misc/keybinding.html)

키 이벤트를 직접 다루는 `KeyListener` 대신 `InputMap`과 `ActionMap`을 고른 이유는 두 가지입니다. 첫째, `KeyListener`는 포커스가 자식 컴포넌트로 넘어가면 이벤트를 놓치기 쉽고 Look and Feel 기본 단축키와 충돌할 여지가 큽니다. 둘째, `ActionMap`에 동작을 분리해 두면 창을 띄우지 않는 헤드리스 단위 테스트에서도 액션 이름으로 로직을 직접 실행해 검증할 수 있습니다. 반대로 커스텀 `TabBar`처럼 표준 `JTabbedPane`을 쓰지 않고 직접 그리는 컴포넌트를 만들면 디자인 토큰과 포커스 링을 원하는 대로 통제할 수 있는 대신, 방향키·`Home`·`End` 바인딩과 접근성 역할(`PAGE_TAB_LIST`)까지 직접 책임져야 합니다.

> `Enter`나 화살표 키처럼 텍스트 입력·목록 이동과 겹치는 키를 `WHEN_IN_FOCUSED_WINDOW` 범위에 등록하면, 사용자가 검색창(`JTextField`)에서 커서를 옮기거나 다른 버튼을 누를 때도 전역 바인딩이 가로채 의도치 않은 화면 전환이 일어날 수 있습니다. 위젯 고유 동작은 반드시 `WHEN_FOCUSED`에 한정해 바인딩해야 합니다.
{: .prompt-warning }

아래 코드를 `ListKeys.java`로 저장하고 `java ListKeys.java`로 실행합니다. 목록에 포커스를 옮기고 화살표로 음식점을 고릅니다. `Enter`를 누르면 하단 레이블에 선택한 이름이 표시됩니다. 선택한 행이 없으면 레이블은 그대로입니다.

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

리뷰 탭을 연 채 `Tab`으로 다른 버튼에 이동해도 리뷰는 계속 보입니다. 탭에서 사라지는 것은 다음 키 입력 위치를 표시하던 포커스 링입니다. RSIS의 `TabBar`는 포커스를 받거나 잃을 때 화면을 다시 그립니다. 마우스로 탭을 눌러 포커스를 받아도 링이 표시됩니다.

RSIS는 탭 바의 접근성 역할을 `PAGE_TAB_LIST`로 지정합니다. 접근 가능한 이름에는 선택한 탭의 이름과 순서를 넣고, 필터 칩에는 필터 이름과 현재 값을 넣습니다. 코드에서는 그 값이 설정됐는지 확인하고, 스크린 리더가 실제로 어떻게 읽는지는 데스크톱에서 확인합니다. [TabBar 접근성 컨텍스트](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/base/TabBar.java#L164-L180)

![RSIS 구·군 메뉴가 열리고 첫 선택지가 강조된 화면](/assets/images/2026-11-30/rsis-keyboard-filter.png)
_그림 1. 구·군 필터에서 `Enter`로 메뉴를 열었습니다._

![RSIS 상세 화면에서 리뷰 탭을 둘러싼 포커스 링](/assets/images/2026-11-30/rsis-keyboard-review-tab.png)
_그림 2. 목록에서 `Enter`로 상세를 열었습니다. 탭에 포커스를 둔 다음 `→`로 리뷰를 선택했습니다._

## 로직 테스트와 데스크톱 동작 확인하기

테스트는 행을 선택하고 `ActionMap`에서 `open`을 직접 실행합니다. 창을 띄우지 않고도 콜백이 선택한 음식점을 받는지 확인할 수 있습니다. 실제 창에서는 `Enter`가 그 동작을 호출하는지 살핍니다. 필터를 닫은 뒤 키보드 탐색을 이어갈 수 있는지, 상세 화면에서 포커스 링이 보이는지도 확인합니다. [RSIS 컴포넌트 테스트](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/ui/components/ComponentsTest.java#L109-L124)

```bash
./gradlew test --tests 'org.example.rsis.ui.components.ComponentsTest.restaurantListSelectsByIdAndOpensOnEnter'
```

## 적용 전 확인 체크리스트

커스텀 Swing 위젯에 키보드 탐색과 접근성 속성을 붙인 뒤에는 헤드리스 테스트와 실제 데스크톱 실행에서 아래 네 가지를 함께 확인합니다.

- [ ] `Tab`과 `Shift+Tab`으로 검색창, 필터 칩, 결과 목록, 상세 탭 사이를 양방향으로 막힘없이 이동할 수 있습니다.
- [ ] 필터 칩에서 `Enter` 또는 `↓`로 메뉴를 열고 화살표로 값을 고르며, `Escape`로 닫은 뒤에도 키보드 탐색을 이어갈 수 있습니다.
- [ ] 결과 목록에서 화살표로 행을 바꾸고 `Enter`로 상세를 열며, 상세 탭 바에서 `←`/`→`/`Home`/`End`로 탭이 전환됩니다.
- [ ] 포커스 이동에 따라 포커스 링이 또렷하게 따라오고, 포커스가 떠나도 선택 상태 표시는 유지됩니다.

{% linkpreview "https://docs.oracle.com/javase/tutorial/uiswing/misc/keybinding.html" %}
{% linkpreview "https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/accessibility/AccessibleContext.html" %}
