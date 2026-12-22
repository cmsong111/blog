---
title: "대학 과제로 만든 Java Swing 음식점 앱 다시 설계하기"
description: "음식점 상세를 열 때마다 목록 창을 닫던 Swing 앱을 하나의 JFrame으로 정리했습니다. CardLayout으로 화면을 바꾸고, 돌아왔을 때 검색 결과와 스크롤을 유지하는 과정을 살펴봅니다."
date: 2024-06-15 12:00:00 +0000
tags: [java, swing, refactoring, architecture]
alt_url: /en/posts/java-swing-refactoring-start/
image:
  path: /assets/images/2024-06-15/java-swing-thumbnail.png
  alt: Java Swing 음식점 정보 조회 프로젝트
---

> 대학 과제로 만든 음식점 앱은 상세를 열 때마다 목록 창을 닫았습니다. 앱을 다시 손보면서 창 하나에서 목록과 상세를 오가고, 뒤로 가면 보던 자리에서 탐색을 계속할 수 있게 바꿨습니다.

## 과제로 만들었던 앱

2학년 2학기 Java 수업에서 Swing으로 음식점 목록과 상세 화면을 만들었습니다. 마침 Spring Boot를 공부하던 때라 서버도 따로 만들었습니다. Swing에서 검색 버튼을 누르면 서버에 HTTP 요청을 보내고, 응답을 받아 목록을 채웠습니다. 과제에서는 그 흐름을 연결하는 데 집중했습니다. [수업 프로젝트 클라이언트](https://github.com/cmsong111/Restaurant-information-system/tree/ff4c621b6e7f216b3ef699975270d896296793fc) · [당시 Spring Boot 서버](https://github.com/cmsong111/Restaurant-information-system-server/tree/main)

2024년에 이 글을 처음 썼을 때는 HTTP 요청을 만드는 코드와 여러 화면에 흩어진 `static` 상태부터 눈에 들어왔습니다. 패키지 이름, 폰트 로딩, 콘솔 출력도 정리할 일이었습니다. 그때 손본 부분은 [로깅을 정리한 글](/posts/java-swing-refactoring-logging/)과 [Retrofit을 적용한 글](/posts/java-swing-refactoring-retrofit2/)에 남겼습니다.

초기 계획에는 Kotlin 전환도 적어뒀습니다. 여기서 다루는 `refactor-v2`의 새 화면은 Java 17로 만들었습니다. 앱은 함께 배포한 초기 데이터로 로컬 H2 카탈로그를 채우고, 여기서 음식점을 검색합니다. 수업 때 만든 별도 서버를 띄우지 않아도 목록을 열 수 있습니다. [비교 기준인 RSIS 리비전](https://github.com/cmsong111/Restaurant-information-system/tree/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6)

![리팩토링 전 RSIS의 검색 홈](/assets/images/2026-11-30/rsis-legacy-home.png)
_그림 1. 기존 저장소 README에 남아 있는 검색 홈입니다._

## 상세를 열면 목록 창이 닫힙니다 {#상세-화면을-열면-목록의-창이-사라집니다}

`StoreList`는 `JFrame`을 상속합니다. 생성자에서 레이아웃 매니저를 끄고 `setBounds()`로 각 패널의 위치와 크기를 정합니다. 목록에서 음식점을 선택하면 리스너가 `dispose()`를 호출하고, 음식점 ID를 넘겨 새 상세 창을 엽니다. [기존 목록의 선택 리스너](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/view/store/StoreList.java#L143-L150)

```java
int index = list.getSelectedIndex();
if (index != -1) {
    StoreHeaderDto store = (StoreHeaderDto) listvalues.getElementAt(index);
    dispose();
    new StoreDetail(store.getId());
}
```

상세는 음식점 ID로 열 수 있습니다. 뒤로 갈 때는 검색어와 선택한 행, 스크롤 위치까지 알아야 보던 자리로 돌아갈 수 있습니다. 목록 창을 닫는 구조에서는 이 값을 따로 보관했다가 새 창에 복원해야 합니다. 화면마다 창이 따로 있으니 사이드바처럼 여러 화면에 걸친 UI를 추가할 자리도 마땅치 않았습니다.

## 공통 창과 화면별 수명을 분리했습니다

새 `MainFrame`은 왼쪽에 사이드바를 두고, 가운데 패널을 `CardLayout`으로 바꿉니다. 라우터가 화면을 처음 열 때 패널을 만들고, 다시 열 때는 같은 패널을 꺼냅니다. 화면을 열고 닫을 때는 라우터가 `onEnter()`와 `onLeave()`를 각각 호출합니다. 실제로 창을 조립하고 패널을 등록하는 예제는 [Swing UI 템플릿 글](/posts/java-swing-ui-template/)에 있습니다. [라우터의 화면 전환](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/navigation/CardLayoutRouter.java#L106-L125)

탐색 패널을 재사용하면 그 안의 목록과 스크롤 창도 남습니다. 상세에서 돌아올 때 탐색 화면이 검색 상태를 다시 구독하고, 받은 결과가 기존 목록과 같으면 모델을 건드리지 않습니다. 상세를 여는 순간에도 조회가 진행 중이었다면 그 요청은 취소합니다. 돌아왔을 때 중단됐던 갱신을 다시 시작합니다. [탐색 화면의 진입과 이탈](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/explore/ExploreScreen.java#L266-L295)

| 작업 | 레거시 코드 | 리팩토링한 코드 |
| --- | --- | --- |
| 음식점 상세 열기 | 현재 창을 닫고 상세 창 생성 | 메인 창을 유지하고 본문 카드 전환 |
| 탐색으로 돌아가기 | 목록 창과 모델의 상태를 다시 구성할 경로 필요 | 이전 탐색 패널과 목록 모델 재사용 |
| 창 크기 조절 | 목록 창은 크기 고정 | 한 창에서 레이아웃 매니저가 두 영역의 크기를 조절 |

이 앱에서 상세는 음식점을 찾는 과정의 일부라 같은 창에 뒀습니다. 반면 문서 두 개를 나란히 비교해야 하는 도구라면 창을 따로 두는 편이 맞습니다. 삭제 여부처럼 현재 화면에서 확인만 받고 돌아오는 작업에는 그 창을 소유자로 지정한 `JDialog`를 쓸 수 있습니다.

패널을 캐시해 재사용하는 구조에는 분명한 트레이드오프가 있습니다. 뒤로 가기 시 스크롤 위치와 검색 결과를 별도 직렬화 없이 그대로 보존할 수 있고, 화면 전환마다 Swing 컴포넌트 트리를 다시 생성하는 비용도 줄어듭니다. 대신 한 번 열린 패널이 메모리에 계속 남고, 이전 화면에서 등록한 리스너나 진행 중이던 비동기 조회가 정리되지 않으면 숨겨진 화면이 뒤늦게 UI 모델을 덮어쓰는 문제가 생길 수 있습니다. 그래서 라우터의 `onEnter()`와 `onLeave()` 수명 주기 훅을 두고 구독 해제와 진행 중 요청 취소를 화면 전환 시점에 묶어 두었습니다.

> `CardLayout`으로 패널을 재사용할 때 `onLeave()`에서 비동기 조회나 상태 구독을 해제하지 않으면, 사용자가 이미 상세 화면으로 넘어간 뒤에 이전 탐색 응답이 도착해 숨겨진 목록 모델을 덮어쓰거나 불필요한 EDT 작업을 유발할 수 있습니다. 화면 전환과 함께 수명 주기를 반드시 짝지어 정리해야 합니다.
{: .prompt-warning }

로컬 H2 카탈로그로 기본 탐색을 옮긴 결정도 같은 맥락의 절충입니다. 수업 당시에는 별도 Spring Boot 서버를 먼저 띄워야 목록을 볼 수 있어 시연이나 테스트 준비가 번거로웠습니다. 내장 H2와 시드 데이터로 바꾸면서 클라이언트 단독 실행과 회귀 테스트는 쉬워졌지만, 여러 사용자가 동시에 데이터를 갱신하는 멀티 클라이언트 시나리오가 필요해지면 다시 원격 API 계층을 연결해야 합니다.

![공통 사이드바가 있는 RSIS 음식점 탐색 화면](/assets/images/2026-11-30/rsis-explore-light.png)
_그림 2. 리팩토링한 앱의 탐색 화면입니다. 사이드바 오른쪽에 목록과 선택한 음식점이 함께 표시됩니다._

![같은 사이드바를 사용하는 RSIS 음식점 상세 화면](/assets/images/2026-11-30/rsis-detail-menu.png)
_그림 3. 상세 화면의 메뉴와 최근 리뷰가 탐색 결과가 있던 자리에 들어갑니다. 두 화면은 갤러리에서 각각 렌더링했습니다._

## 같은 탐색 흐름을 확인합니다

Java 17 환경에서 RSIS 저장소를 열고 라우터와 탐색 컨트롤러 테스트를 실행합니다. 두 번째 명령으로 앱을 띄워 검색부터 상세까지 직접 오가 봅니다.

```shell
./gradlew test --tests '*CardLayoutRouterTest' --tests '*ExploreControllerTest'
./gradlew run
```

1. 탐색 화면에서 지역을 고르고 목록을 아래로 스크롤합니다. 화면 가운데에 보이는 음식점과 스크롤 위치를 기억합니다.
2. 음식점 상세를 열고 뒤로 갑니다. 돌아왔을 때 지역, 선택 행, 스크롤 위치를 비교합니다.
3. 검색 조건을 바꿉니다. 새 검색은 첫 페이지에서 시작하고 결과가 도착하면 목록이 교체되는지 봅니다.

돌아온 화면이 같아 보여도, 같은 조건으로 다시 조회했을 수 있습니다. 컨트롤러 테스트에서는 가짜 검색에 호출을 기록해 이미 결과가 있는 목록에 돌아왔을 때 조회 횟수가 늘지 않는지 확인합니다. [탐색 컨트롤러 테스트](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/ui/screens/explore/ExploreControllerTest.java#L78-L114)

## 다음 Swing 화면을 추가할 때 보는 기준

새 화면을 설계하거나 기존 다중 창 구조를 단일 프레임으로 옮길 때는 아래 항목을 기준으로 점검합니다.

- [ ] 새 화면에 별도 창이 필요한지, `MainFrame`의 가운데 `CardLayout` 패널에 들어갈지 먼저 정합니다.
- [ ] 뒤로 갔을 때 되살릴 검색 조건, 선택 행, 스크롤 위치를 어느 화면과 컨트롤러가 보관할지 경계를 분명히 합니다.
- [ ] 화면을 떠날 때(`onLeave`) 상태 구독과 진행 중 조회를 취소하고, 복귀할 때(`onEnter`) 중단됐던 작업만 다시 시작하는지 확인합니다.
- [ ] 재사용한 패널로 돌아왔을 때 이미 보유한 목록에 대해 불필요한 재조회가 발생하지 않는지 단위 테스트로 검증합니다.

{% linkpreview "https://docs.oracle.com/javase/tutorial/uiswing/layout/card.html" %}
{% linkpreview "https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/java/awt/CardLayout.html" %}
