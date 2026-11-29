---
title: "대학 과제로 만든 Java Swing 음식점 앱 다시 설계하기"
description: "대학 과제로 만든 음식점 정보 앱을 다시 열어, 화면별 JFrame과 전역 상태를 공통 창과 화면 상태로 바꾼 과정을 정리합니다. 음식점 목록에서 상세를 열고 돌아오는 흐름을 비교합니다."
date: 2024-06-15 12:00:00 +0000
tags: [java, swing, refactoring, architecture]
alt_url: /en/posts/java-swing-refactoring-start/
image:
  path: /assets/images/2024-06-15/java-swing-thumbnail.png
  alt: Java Swing 음식점 정보 조회 프로젝트
---

> 대학 과제로 만든 음식점 정보 앱을 다시 보면서, 목록에서 상세를 열었다가 돌아오는 흐름부터 살폈습니다. 기존 코드에서는 화면을 이동할 때마다 창을 다시 만들었습니다. 리팩토링한 버전에서는 공통 창을 유지하고, 탐색 화면이 자기 검색 상태를 보관합니다.

## 과제로 만들었던 앱

2학년 2학기 Java 수업에서 Swing으로 음식점 목록과 상세 화면을 만들었습니다. 당시에는 Spring Boot를 공부하고 있어서 서버도 따로 만들고, Swing 클라이언트에서 HTTP로 호출했습니다. 화면에서 버튼을 누른 뒤 서버 응답이 어디로 돌아오는지 직접 연결해 볼 수 있는 과제였습니다. [수업 프로젝트 클라이언트](https://github.com/cmsong111/Restaurant-information-system/tree/ff4c621b6e7f216b3ef699975270d896296793fc) · [당시 Spring Boot 서버](https://github.com/cmsong111/Restaurant-information-system-server/tree/main)

2024년에 이 글을 처음 썼을 때는 대문자 패키지 이름, 반복되는 HTTP 호출, 일부 화면의 `static` 상태, 분산된 폰트 로딩, 콘솔 출력이 눈에 들어왔습니다. [로깅을 정리한 글](/posts/java-swing-refactoring-logging/)과 [Retrofit을 적용한 글](/posts/java-swing-refactoring-retrofit2/)은 그때 바꾼 부분을 다룹니다. 당시 계획에는 Kotlin 전환도 있었습니다. 이번 글에서 살펴보는 `refactor-v2`의 새 Swing 화면은 Java 17로 작성했습니다. 새 버전은 로컬 H2 카탈로그를 조회하므로, 음식점 목록의 기본 탐색 흐름은 별도 서버에 연결하지 않고 시작할 수 있습니다. [비교 기준인 RSIS 리비전](https://github.com/cmsong111/Restaurant-information-system/tree/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6)

![리팩토링 전 RSIS의 검색 홈](/assets/images/2026-11-30/rsis-legacy-home.png)
_그림 1. 기존 저장소 README에 남아 있는 검색 홈입니다._

## 상세 화면을 열면 목록의 창이 사라집니다

레거시 `StoreList`는 `JFrame`을 상속합니다. 생성자에서 레이아웃 매니저를 끄고 각 패널의 위치와 크기를 `setBounds()`에 넘깁니다. 목록의 선택이 바뀌면 리스너가 현재 창을 닫고 음식점 ID로 상세 창을 만듭니다. 아래는 이 전환에 필요한 부분을 발췌한 코드입니다. [레거시 목록의 선택 리스너](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/view/store/StoreList.java#L143-L150)

```java
int index = list.getSelectedIndex();
if (index != -1) {
    StoreHeaderDto store = (StoreHeaderDto) listvalues.getElementAt(index);
    dispose();
    new StoreDetail(store.getId());
}
```

음식점 ID는 상세를 불러오는 데 충분합니다. 탐색 화면을 되살리는 데는 검색어나 선택한 행, 스크롤 위치가 더 필요합니다. 이 코드는 목록 창을 없애므로 새 목록을 열 때 그런 상태를 전달하는 경로도 따로 만들어야 합니다. 창이 화면마다 달라지면 공통 내비게이션과 크기 정책을 적용할 곳 역시 늘어납니다.

## 공통 창과 화면별 수명을 분리했습니다

새 `MainFrame`에는 사이드바와 본문 영역을 붙였습니다. 화면 전환은 본문에 있는 `CardLayout`에서 일어납니다. 라우터는 화면 타입별로 패널을 한 번 만들고, 같은 타입을 다시 열 때 재사용합니다. 들어갈 때와 떠날 때는 각각 `onEnter()`와 `onLeave()`가 호출됩니다. 공통 창을 구성하고 화면을 등록하는 코드는 [Swing UI 템플릿 글](/posts/java-swing-ui-template/)에서 이어서 살펴봅니다. [라우터의 화면 전환](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/navigation/CardLayoutRouter.java#L106-L125)

화면을 재사용하면 검색 결과가 들어 있던 목록과 뷰포트도 그대로 둘 수 있습니다. 탐색 화면은 복귀할 때 상태를 다시 구독하고, 결과가 이전과 같으면 기존 목록 모델을 유지합니다. 결과를 표시하던 화면과 진행 중인 작업의 수명은 따로 관리합니다. 예를 들어 상세로 떠날 때 이전 탐색 요청은 취소하고, 중단된 갱신이 있으면 탐색 화면에 돌아온 뒤 다시 시작합니다. [탐색 화면의 수명 관리](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/explore/ExploreScreen.java#L266-L295)

| 작업 | 레거시 코드 | 리팩토링한 코드 |
| --- | --- | --- |
| 음식점 상세 열기 | 현재 창을 닫고 상세 창 생성 | 메인 창을 유지하고 본문 카드 전환 |
| 탐색으로 돌아가기 | 목록 창과 모델의 상태를 다시 구성할 경로 필요 | 이전 탐색 패널과 목록 모델 재사용 |
| 지금 보이는 목록 갱신 | 화면 전환과 창 생성이 같은 코드 경로에 있음 | 탐색 컨트롤러가 조건과 진행 상태로 결정 |

같은 창 안에서 계속 이어지는 작업에는 카드 전환이 맞았습니다. 독립 문서를 두 개 띄워 나란히 비교하는 도구라면 별도 창을 쓰는 편이 자연스럽습니다. 짧은 확인 작업에는 소유자가 지정된 `JDialog`가 맞습니다. 창 모델은 화면 수보다 사용자가 동시에 봐야 할 작업 단위를 기준으로 정합니다.

![공통 사이드바가 있는 RSIS 음식점 탐색 화면](/assets/images/2026-11-30/rsis-explore-light.png)
_그림 2. 리팩토링한 앱의 탐색 화면입니다. 사이드바 오른쪽에 목록과 선택한 음식점이 함께 표시됩니다._

![같은 사이드바를 사용하는 RSIS 음식점 상세 화면](/assets/images/2026-11-30/rsis-detail-menu.png)
_그림 3. 상세 미리보기입니다. 탐색 화면과 상세 화면을 각각 렌더링해 같은 본문 위치를 비교했습니다._

## 같은 탐색 흐름을 확인합니다

Java 17이 있는 환경에서 RSIS를 열고 다음 명령을 실행하면 라우터와 탐색 컨트롤러의 동작을 따로 확인할 수 있습니다. 화면은 실행한 앱에서 함께 확인합니다.

```shell
./gradlew test --tests '*CardLayoutRouterTest' --tests '*ExploreControllerTest'
./gradlew run
```

1. 탐색 화면에서 지역을 고르고 스크롤합니다. 목록 가운데에 있는 음식점의 이름을 기억합니다.
2. 음식점 상세를 열고 뒤로 갑니다. 돌아왔을 때 지역, 선택 행, 스크롤 위치를 비교합니다.
3. 검색 조건을 바꿉니다. 새 검색은 첫 페이지에서 시작하고 결과가 도착하면 목록이 교체되는지 봅니다.

화면만 보고는 복귀 중 같은 조건으로 다시 조회했는지 알기 어렵습니다. 컨트롤러 테스트는 가짜 검색의 호출 기록을 함께 검사합니다. 레이아웃과 포커스는 실제 창에서, 조회와 상태 전이는 결과 순서를 제어할 수 있는 테스트에서 확인합니다. [탐색 컨트롤러 테스트](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/ui/screens/explore/ExploreControllerTest.java#L78-L114)

## 다음 Swing 화면을 추가할 때 보는 기준

- 등록한 화면이 공통 창의 본문에 들어가는지 확인합니다.
- 검색처럼 사용자가 다시 이어갈 상태의 소유자를 정합니다.
- 화면을 떠날 때 구독과 조회를 정리하고, 돌아올 때 필요한 작업만 시작합니다.
- 목록을 지나 상세를 열고 돌아오는 동작을 같은 검색 조건으로 확인합니다.
