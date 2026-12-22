---
title: "Swing에서 상세 화면을 닫아도 검색 상태 유지하기"
description: "RSIS에서 음식점 상세를 보고 돌아와도 검색 조건, 선택한 행, 스크롤 위치가 유지됩니다. Swing 패널과 목록 모델을 재사용하고 화면을 숨길 때 구독을 해제합니다."
date: 2026-11-30 00:00:07 +0900
tags: [java, swing, architecture, refactoring]
alt_url: /en/posts/java-swing-restore-list-state/
---

> RSIS에서 음식점 상세를 보고 돌아오면 검색 조건과 선택한 행, 스크롤 위치가 그대로 남습니다. `CardLayout`에 올린 탐색 패널을 재사용하고, 이전과 같은 결과를 받으면 목록 모델을 그대로 둡니다.

> 기준은 Java 17과 RSIS `refactor-v2`입니다.
{: .prompt-info }

## 목록에서 어디까지 보았는지도 작업 상태입니다

지역과 음식 종류를 좁힌 뒤 목록 중간에 있는 음식점의 메뉴를 열어 봅니다. 상세 화면을 보고 돌아올 때 필터를 다시 지정해야 하면 바로 아래 가게와 비교하기 어렵습니다. 설령 검색 조건과 결과 목록이 메모리에 그대로 남아 있더라도, 화면에 돌아오는 순간 스크롤이 맨 위로 올라가 버리면 방금 보던 행을 다시 찾아 내려가야 합니다.

이 때문에 RSIS에서는 **불필요한 재조회 방지**와 **뷰포트 스크롤 보존**을 서로 다른 문제로 나누어 다뤘습니다. 컨트롤러가 이전 검색 결과를 메모리에서 그대로 돌려주더라도, 뷰가 목록 모델을 비웠다가 다시 채우면 Swing이 레이아웃과 선택을 재계산하면서 스크롤 위치가 튈 수 있습니다. 검색 조건과 결과는 상태 객체에 두고, 결과를 그리던 패널과 뷰포트는 [사이드바를 고정한 Swing 템플릿](/posts/java-swing-ui-template/)의 `CardLayout` 안에서 재사용한 뒤 두 조건을 따로 검증합니다.

## 이전 경로로 돌아가면서 패널을 재사용합니다

`CardLayout`은 컨테이너에 추가된 패널을 이름으로 찾아 하나씩 보여줍니다. RSIS 라우터의 `navigate()`는 현재 경로를 스택에 넣고, `back()`은 그 경로를 꺼내 `show()`에 넘깁니다. 라우터는 경로의 **클래스**를 키로 화면 인스턴스를 보관합니다.

아래는 `CardLayoutRouter.show()`의 일부입니다. 서로 다른 음식점의 상세 화면도 같은 패널에서 열기 때문에 `onEnter(route)`에서 이번 음식점 ID를 읽습니다.

```java
ScreenLifecycle next = screens.computeIfAbsent(route.getClass(), this::create);
if (currentScreen != null) {
    currentScreen.onLeave();
}
next.onEnter(route);
cards.show(container, cardKey(route.getClass()));
```

상세 화면에서 뒤로 가면 `back()`이 스택의 이전 경로를 엽니다. 사이드바에서 최상위 메뉴를 선택할 때는 `navigateRoot()`가 스택을 비워 해당 메뉴에서 탐색을 시작합니다. [Java 17 CardLayout](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/java/awt/CardLayout.html) · [RSIS 라우터](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/navigation/CardLayoutRouter.java#L48-L125)

## 검색 조건은 상태에, 스크롤은 뷰포트에 둡니다

`ExploreState`는 검색어, 지역, 분류, 정렬 조건과 페이지, 마지막 결과, 선택한 음식점을 보관합니다. 스크롤 위치는 재사용하는 `JScrollPane`의 뷰포트에 남습니다. 화면으로 돌아오면 상태 구독에서 현재 결과를 즉시 받습니다.

이때 `DefaultListModel`을 비웠다가 같은 행을 채우면 삭제와 추가 이벤트가 발생합니다. 목록이 그 이벤트에 맞춰 선택과 배치를 다시 처리할 수 있습니다. `RestaurantList.setItems()`는 행의 내용과 순서가 이전과 같으면 모델을 그대로 둡니다.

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

정렬이나 결과가 바뀌면 같은 행 번호에 다른 가게가 올 수 있습니다. RSIS는 음식점 ID로 선택을 복원합니다. 새 결과에 이전 ID가 있으면 그 가게를 유지하고, 빠졌다면 첫 행을 선택합니다. 이미 선택한 행이 맞으면 `ensureIndexIsVisible()` 호출을 건너뜁니다. 선택한 행이 화면 밖에 있어도 복귀할 때 스크롤 위치가 그 행으로 바뀌지 않습니다. [RSIS 탐색 상태](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/explore/ExploreState.java#L16-L58) · [RSIS 목록 모델과 선택](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/widget/RestaurantList.java#L125-L212)

## 화면을 숨길 때 진행 중이던 작업을 정리합니다

목록 패널을 남겨 두고 상태와 이미지 요청을 구독하는 기간은 화면이 열려 있을 때로 한정했습니다. `onLeave()`는 구독을 닫고 타이머를 멈춘 뒤, 진행 중인 검색의 토큰을 무효화합니다. 다시 열면 상태와 이미지 요청을 새로 구독합니다.

이미 끝난 조회는 마지막 결과를 다시 보여줍니다. 첫 조회 도중에 나갔다면 표시할 결과가 없으므로 돌아와서 같은 조건으로 조회합니다. 갱신 도중에 나갔다면 이전 결과를 남겨 두고 중단된 조회만 다시 제출합니다. 입력을 받은 뒤 디바운스 타이머가 아직 끝나지 않았다면 복귀할 때 타이머를 다시 시작합니다. [RSIS 화면 진입과 이탈](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/explore/ExploreScreen.java#L265-L295) · [RSIS 조회 재개 조건](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/explore/ExploreController.java#L55-L72)

> 주의: `CardLayout`에 숨긴 패널을 유지할 때 `onLeave()`에서 상태 구독·이미지 요청·디바운스 타이머를 정리하지 않으면 보이지 않는 화면이 백그라운드에서 계속 이벤트를 받아 메모리 누수나 불필요한 리페인트가 쌓입니다. 반대로 복귀할 때 같은 결과를 `model.clear()`로 다시 채우거나 선택이 바뀌지 않았는데도 `ensureIndexIsVisible()`을 호출하면 사용자가 맞춰 둔 스크롤 위치가 의도치 않게 이동합니다.
{: .prompt-warning }

## 화면의 수명에 맞는 복귀 전략

| 상황 | 가져갈 방식 | 확인할 점 |
| --- | --- | --- |
| 가벼운 목록 화면과 상세 화면을 자주 오감 | 패널과 목록 모델 재사용 | 화면을 숨길 때 구독 해제 |
| 수시로 바뀌는 데이터가 핵심 | 조건과 선택을 저장하고 재조회 | 결과에서 선택한 ID가 빠졌을 때의 동작 |
| 메모리를 많이 쓰는 화면을 다시 만들거나 앱을 재시작 | 조건·선택 ID·스크롤 기준 행을 따로 저장 | 목록을 배치한 뒤 스크롤 위치 적용 |

RSIS는 앱이 실행되는 동안 탐색 패널 하나를 보관합니다. 패널 재사용은 즉각적인 복귀와 단순한 구현이 장점이지만, 화면이 많아지거나 각 화면이 대용량 이미지·테이블 데이터를 오래 쥐고 있어야 하는 앱에서는 숨긴 패널이 메모리를 계속 점유하는 트레이드오프가 생깁니다. 또한 상세 화면에서 데이터를 수정한 뒤 돌아왔을 때 최신 값이 반드시 즉시 반영돼야 한다면, 재사용만 고집하지 말고 무효화 플래그를 두어 복귀 시 재조회해야 합니다. 화면을 새로 만들거나 앱 재시작 뒤에도 위치를 복원해야 한다면, 기준 행의 ID와 뷰포트 안에서 그 행이 있던 위치를 함께 저장합니다. 행이 추가되거나 글꼴이 바뀌어도 ID로 기준 행을 다시 찾을 수 있습니다.

![중구 필터를 적용하고 목록 하단의 음식점을 선택한 화면](/assets/images/2026-11-30/rsis-list-before-detail.png)
_그림 1. 상세 화면을 열기 전에 중구 필터를 적용하고 목록 아래쪽 행을 선택했습니다._

![상세에서 돌아온 뒤 중구 필터와 선택한 음식점, 스크롤 위치가 그대로인 화면](/assets/images/2026-11-30/rsis-list-after-detail.png)
_그림 2. 뒤로 가기 후에도 같은 음식점이 선택돼 있습니다. 뷰포트의 세로 위치는 86픽셀로 유지됐습니다._

## 재조회와 스크롤을 따로 확인합니다

RSIS 저장소에서 아래 테스트를 실행합니다. 컨트롤러 테스트는 조회가 끝난 목록으로 돌아오면 검색을 다시 호출하지 않는지, 갱신 도중 나갔으면 돌아와서 조회를 재개하는지 확인합니다.

```bash
./gradlew test --tests '*ExploreControllerTest' --tests '*CardLayoutRouterTest'
```

목록에 행이 충분한 필터를 고른 뒤 중간까지 스크롤합니다. 상세를 열기 직전과 뒤로 가기 직후의 **첫 번째로 보이는 행, 선택한 행, 스크롤바 손잡이 위치**를 비교합니다. 컨트롤러 테스트에서는 조회 횟수를, 앱 화면에서는 뷰포트 위치를 확인합니다. [RSIS 컨트롤러 테스트](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/ui/screens/explore/ExploreControllerTest.java#L78-L97)

- [ ] 뒤로 갈 때 기존 검색 화면 인스턴스를 재사용합니다.
- [ ] 내용이 같은 결과로 목록 모델을 다시 채우지 않습니다.
- [ ] 선택은 음식점 ID로 복원하고 스크롤 보존은 별도로 검증합니다.
- [ ] 조회가 끝난 뒤 돌아오는 경우와 조회 도중 나갔다 돌아오는 경우를 확인합니다.

{% linkpreview "https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/java/awt/CardLayout.html" %}

{% linkpreview "https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/DefaultListModel.html" %}
