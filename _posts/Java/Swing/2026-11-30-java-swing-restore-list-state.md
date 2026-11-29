---
title: "Swing에서 상세 화면을 닫아도 검색 상태 유지하기"
description: "RSIS에서 상세 화면을 보고 돌아왔을 때 검색 조건과 선택, 스크롤 위치를 유지합니다. 화면 재사용과 목록 모델, 구독 해제의 역할을 설명합니다."
date: 2026-11-30 00:00:07 +0900
tags: [java, swing, architecture, refactoring]
alt_url: /en/posts/java-swing-restore-list-state/
---

> RSIS에서 음식점 상세를 열었다가 검색 목록으로 돌아오면 검색 조건, 선택한 행, 스크롤 위치가 이어집니다. `CardLayout`에 올린 화면을 재사용하고, 같은 검색 결과가 전달될 때 목록 모델을 건드리지 않는 구조로 만들었습니다.

> 기준은 Java 17과 RSIS `refactor-v2`입니다.
{: .prompt-info }

## 목록에서 어디까지 보았는지도 작업 상태입니다

음식점 목록에서 지역과 음식 종류를 좁힌 뒤, 화면 중간에 있는 가게의 메뉴를 비교하는 상황을 기준으로 삼았습니다. 상세에서 뒤로 왔는데 검색 조건부터 다시 지정해야 하면 비교가 끊깁니다. 검색 조건은 돌아왔더라도 목록이 맨 위로 올라가면, 보고 있던 행을 또 찾아야 합니다.

그래서 복귀 조건을 두 가지로 잡았습니다. 이전 검색의 조건과 결과를 다시 사용하고, 그 결과를 담고 있던 화면도 재사용합니다. 앞서 만든 [사이드바와 본문을 분리하는 Swing 템플릿](/posts/java-swing-ui-template/)에 검색 화면을 붙였을 때, 창이 유지되는 것과 스크롤이 유지되는 것은 각각 확인할 항목입니다.

## 이전 경로로 돌아가면서 패널을 재사용합니다

`CardLayout`은 컨테이너에 추가된 패널 중 하나를 이름으로 골라 보여줍니다. RSIS는 여기에 경로 스택을 두고 `navigate()`에서 현재 경로를 저장합니다. `back()`은 저장된 경로를 꺼내 `show()`로 넘깁니다. 화면 인스턴스는 경로의 **클래스**를 키로 보관합니다.

아래는 RSIS `CardLayoutRouter.show()` 앞부분입니다. 같은 유형의 상세 경로를 다시 열 때도 패널을 재사용하므로, `onEnter(route)`에서 이번 음식점 ID를 반영해야 합니다.

```java
ScreenLifecycle next = screens.computeIfAbsent(route.getClass(), this::create);
if (currentScreen != null) {
    currentScreen.onLeave();
}
next.onEnter(route);
cards.show(container, cardKey(route.getClass()));
```

상세의 뒤로 가기는 `back()`을 호출합니다. 사이드바에서 최상위 항목을 열 때 사용하는 `navigateRoot()`는 경로 스택을 비웁니다. 상세에서 복귀하는 동작과 메뉴에서 새 탐색을 시작하는 동작을 구분할 수 있습니다. [Java 17 CardLayout](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/java/awt/CardLayout.html) · [RSIS 라우터](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/navigation/CardLayoutRouter.java#L48-L125)

## 검색 조건은 상태에, 스크롤은 뷰포트에 둡니다

`ExploreState`에는 검색어·지역·분류·정렬이 들어 있는 조건 객체와 페이지, 마지막 결과, 선택한 음식점이 있습니다. 목록의 스크롤은 재사용하는 `JScrollPane`의 뷰포트가 들고 있습니다. 화면이 다시 열리면 상태 구독이 현재 결과를 즉시 전달하므로, 그 시점에 목록 모델을 어떻게 갱신하는지가 중요합니다.

RSIS `RestaurantList.setItems()`에서 동일한 행을 건너뛰는 부분입니다. `DefaultListModel`을 비우고 채우면 UI가 삭제와 추가 이벤트를 받아 선택 및 배치를 다시 처리합니다. 같은 행이 같은 순서로 들어온다면 기존 모델과 뷰포트를 그대로 사용할 수 있습니다.

```java
public void setItems(List<StoreSummary> items) {
    List<StoreSummary> current = java.util.Collections.list(model.elements());
    if (current.equals(items)) {
        return;
    }
    model.clear();
    model.addAll(items);
    hoverIndex = -1;
    scheduleImageRefresh();
}
```

선택은 행 번호 대신 음식점 ID로 찾습니다. 새 결과에 이전 ID가 있으면 그 가게를 유지하고, 빠졌다면 첫 행을 선택합니다. 복귀할 때 이미 같은 행이 선택돼 있으면 `ensureIndexIsVisible()`도 건너뜁니다. 선택한 가게와 사용자가 스크롤해서 보고 있던 범위가 서로 다를 수 있기 때문입니다. [RSIS 탐색 상태](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/explore/ExploreState.java#L16-L58) · [RSIS 목록 모델과 선택](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/widget/RestaurantList.java#L125-L212)

## 화면을 숨길 때 진행 중이던 작업을 정리합니다

화면의 수명과 구독의 수명은 다르게 잡았습니다. 목록 패널은 재사용하고, 상태와 이미지 요청의 구독은 화면이 활성화된 동안만 유지합니다. `onLeave()`가 구독을 닫고, 타이머를 멈추고, 진행 중인 검색 토큰을 무효화합니다. 다시 들어왔을 때는 구독을 새로 등록합니다.

복귀 직전 이미 조회가 끝났다면 마지막 결과를 사용합니다. 처음 조회하는 중에 화면을 나갔다면 결과가 없으므로 돌아와서 동일한 조건을 조회합니다. 기존 결과를 보여주며 갱신 중이었다면, 이전 결과는 남겨 두고 중단된 갱신만 다시 제출합니다. 디바운스 타이머를 기다리던 입력도 복귀 시 타이머를 다시 시작합니다. [RSIS 화면 진입과 이탈](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/explore/ExploreScreen.java#L265-L295) · [RSIS 조회 재개 조건](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/explore/ExploreController.java#L55-L72)

## 화면의 수명에 맞는 복귀 전략

| 상황 | 가져갈 방식 | 확인할 점 |
| --- | --- | --- |
| 작은 검색 화면 사이를 자주 이동 | 패널과 목록 모델 재사용 | 화면을 숨길 때 구독 해제 |
| 수시로 바뀌는 데이터가 핵심 | 조건과 선택을 저장하고 재조회 | 결과에서 선택한 ID가 빠졌을 때의 동작 |
| 메모리가 큰 화면을 다시 생성하거나 앱을 재시작 | 조건·선택 ID·스크롤 기준 행을 따로 저장 | 레이아웃이 완료된 뒤 위치 적용 |

RSIS의 방식은 실행 중인 탐색 패널 하나를 유지할 때 적합합니다. 화면을 매번 다시 만들거나 종료 후 재시작을 지원한다면 `JViewport`의 현재 위치를 보존하는 것만으로는 부족합니다. 결과가 변경될 수 있는 목록이라면 픽셀 좌표만 저장하는 것보다 기준 행 ID와 해당 행 안에서의 오프셋을 함께 저장하는 편이 복원에 유리합니다.

![중구 필터와 목록 하단의 선택 행이 보이는 상세 진입 전 화면](/assets/images/2026-11-30/rsis-list-before-detail.png)
_그림 1. 상세를 열기 직전입니다. 중구 필터를 고른 상태로 목록 아래쪽 행을 선택했습니다._

![상세에서 돌아온 뒤 같은 필터와 선택 및 스크롤 위치를 유지한 화면](/assets/images/2026-11-30/rsis-list-after-detail.png)
_그림 2. 뒤로 가기 후 같은 음식점이 선택되어 있고, 목록 뷰포트의 세로 위치가 86픽셀로 유지됐습니다._

## 재조회와 스크롤을 따로 확인합니다

RSIS 저장소에서 컨트롤러와 라우터 테스트를 실행할 수 있습니다. 컨트롤러 테스트가 정상 복귀에서 검색 호출이 추가되지 않는 경우와, 중단된 갱신만 복귀 시 재개하는 경우를 검증합니다.

```bash
./gradlew test --tests '*ExploreControllerTest' --tests '*CardLayoutRouterTest'
```

화면에서는 결과가 여러 줄인 필터를 고른 뒤 중간까지 스크롤합니다. 상세를 열기 직전과 뒤로 가기 직후의 **첫 가시 행, 선택한 행, 스크롤바 손잡이 위치**를 비교합니다. 컨트롤러 테스트가 조회 횟수를 확인해도 뷰포트 위치까지 확인해 주지는 않으므로 이 단계가 필요합니다. [RSIS 컨트롤러 테스트](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/ui/screens/explore/ExploreControllerTest.java#L78-L97)

- [ ] 뒤로 갈 때 기존 검색 화면 인스턴스를 재사용합니다.
- [ ] 내용이 같은 결과로 목록 모델을 다시 채우지 않습니다.
- [ ] 선택은 음식점 ID로 복원하고 스크롤 보존은 별도로 검증합니다.
- [ ] 정상 복귀와 중단된 조회의 복귀를 각각 검사합니다.
