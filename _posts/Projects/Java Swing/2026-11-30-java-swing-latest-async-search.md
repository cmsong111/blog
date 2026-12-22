---
title: "Swing 비동기 검색에서 마지막 입력만 화면에 반영하기"
description: "먼저 보낸 검색 응답이 나중에 도착하면 화면의 최신 결과를 덮을 수 있습니다. RSIS에서 디바운스와 백그라운드 조회, 요청 토큰으로 늦은 응답을 걸러냅니다."
date: 2026-11-30 00:00:08 +0900
tags: [java, swing, async, concurrency]
alt_url: /en/posts/java-swing-latest-async-search/
---

> RSIS의 검색창에서 연달아 검색하면 먼저 보낸 요청의 응답이 나중에 도착할 수 있습니다. Swing 타이머로 연속 입력을 모아 작업 스레드에서 조회하고, 화면을 갱신할 때 요청 토큰을 확인합니다.

> 기준은 Java 17과 RSIS `refactor-v2`의 로컬 H2 검색입니다.
{: .prompt-info }

## 검색 A가 검색 B보다 늦게 끝나는 경우

검색창에 `국`을 입력해 조회를 시작한 뒤 곧바로 `국밥`을 입력하는 상황을 가정합니다. `국`처럼 짧은 검색어는 일치하는 행이 많아 DB 조회와 매핑에 시간이 더 걸릴 수 있고, 더 구체적인 `국밥` 조회가 먼저 끝날 수 있습니다. 이때 `국밥` 결과가 화면에 먼저 표시된 뒤 앞서 보낸 `국`의 응답이 뒤늦게 도착해 목록을 다시 채우면, 검색창에는 `국밥`이 적혀 있는데 목록에는 `국`의 결과가 뜨는 불일치가 생깁니다.

이 문제는 로컬 H2 DB뿐 아니라 원격 HTTP API를 호출하는 화면에서도 똑같이 발생합니다. 작업 스레드가 끝나는 순서는 요청을 보낸 순서와 같지 않고, 각 작업이 `SwingUtilities.invokeLater()`로 넘긴 콜백도 이벤트 디스패치 스레드(EDT) 큐에 도착하는 순서대로 실행됩니다. 따라서 RSIS에서는 입력 빈도를 줄이는 디바운스 타이머와 늦은 응답을 걸러내는 요청 토큰을 분리해 적용했습니다. 타이머는 불필요한 조회 시작을 막고, 이미 두 조회가 겹쳐 시작된 경우에는 토큰 비교로 마지막 검색의 결과만 목록에 반영합니다.

## 180ms 동안 연속 입력을 모읍니다

RSIS는 `javax.swing.Timer`를 한 번만 실행되도록 설정합니다. 검색창의 문서가 바뀔 때마다 `restart()`를 호출합니다. 입력을 멈추고 180ms가 지나면 타이머가 현재 검색어로 조회를 요청합니다.

```java
Timer debounce = new Timer(180, event -> controller.changeQuery(search.text()));
debounce.setRepeats(false);
```

타이머의 리스너는 Swing의 이벤트 디스패치 스레드(EDT)에서 실행됩니다. 컨트롤러는 검색 조건과 요청 토큰을 갱신하고 H2 조회를 실행기에 넘깁니다. 작업 스레드에서 조회를 마치면 `SwingUtilities.invokeLater()`로 결과를 EDT에 전달합니다. 입력을 180ms 쉬었다가 다시 타이핑하면 첫 조회가 진행 중일 때 두 번째 조회가 시작될 수 있습니다. [Java 17 Swing Timer](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/Timer.html) · [RSIS 검색 타이머](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/explore/ExploreScreen.java#L185-L194)

## 최신 요청만 결과와 오류를 반영합니다

검색을 시작할 때 `RequestGate.nextToken()`은 이전 작업의 취소를 시도한 뒤 카운터를 올려 토큰을 발급합니다. 응답을 받으면 **EDT에서 목록을 바꾸기 직전**에 저장해 둔 토큰으로 최신 요청인지 확인합니다. 작업 스레드에서 먼저 비교해도 콜백이 EDT 큐에서 기다리는 동안 새 검색이 시작될 수 있습니다.

아래는 RSIS 컨트롤러가 검색 결과를 반영하는 부분입니다. 실제 코드에서는 요청한 페이지가 결과 범위를 벗어나면 마지막 페이지를 다시 조회합니다.

```java
if (!gate.isLatest(token)) {
    return;
}
store.update(s -> s.loaded(result));
```

실패 콜백에서도 토큰을 확인합니다. 이전 요청에서 뒤늦게 오류가 나도 최신 결과 위에 오류 카드가 뜨는 일을 막습니다. 화면을 벗어나면 토큰을 한 번 더 올려 남은 콜백을 무효화합니다. RSIS는 H2 파일 DB를 읽는 스레드를 인터럽트하지 않도록 `cancel(false)`를 사용합니다. 이미 시작한 조회는 끝까지 실행될 수 있고, EDT 큐에 들어간 콜백도 실행될 수 있습니다. [Java 17 Future.cancel](https://docs.oracle.com/en/java/javase/17/docs/api/java.base/java/util/concurrent/Future.html#cancel(boolean)) · [RSIS RequestGate](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/state/RequestGate.java#L23-L63) · [RSIS 결과 반영](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/explore/ExploreController.java#L124-L165)

토큰은 마지막으로 **제출한 검색**을 가리킵니다. 새 검색어가 아직 디바운스 타이머를 기다리고 있으면 앞선 조회 결과가 목록에 표시될 수 있습니다. 새 글자를 입력하는 순간부터 이전 결과를 막아야 한다면 문서 변경 이벤트에서 토큰을 무효화합니다.

> 주의: 최신 토큰 여부는 작업 스레드가 아니라 **EDT에서 UI 상태를 바꾸기 직전**에 확인해야 합니다. 작업 스레드에서 토큰을 통과했더라도 콜백이 EDT 큐에서 대기하는 사이에 새 검색이 시작될 수 있습니다. 또한 검색과 저장·수정 요청이 같은 `RequestGate`를 공유하면 일반 타이핑이 저장 완료나 오류 알림을 덮어씌울 수 있으므로, 조회용 게이트와 쓰기 작업의 결과 추적은 분리해야 합니다.
{: .prompt-warning }

## 기다리는 동안 이전 결과를 보여줍니다

첫 조회에 표시할 결과가 없으면 목록 자리에 스켈레톤을 보여줍니다. 이미 결과가 있으면 `REFRESHING` 상태에서 목록을 유지하고 그 위에 갱신 배너를 표시합니다. 새 조회가 성공한 뒤에 목록을 교체합니다. 검색 중 상세를 열었다가 돌아오는 처리는 [목록 복귀 글](/posts/java-swing-restore-list-state/)에 정리했습니다.

| 상황 | 선택 | 이유 |
| --- | --- | --- |
| 입력마다 H2나 HTTP를 조회 | 디바운스 + 백그라운드 조회 + 토큰 | 입력 빈도와 늦은 응답을 각각 제어 |
| 메모리에 있는 짧은 목록 필터링 | EDT에서 필터링 후 반영 | 작업을 넘기는 데 조회보다 더 오래 걸릴 수 있음 |
| 모든 작업의 결과를 저장해야 하는 처리 | 작업별 ID와 완료 기록 | 마지막 검색어만 남기는 규칙은 데이터 기록에 맞지 않음 |

갱신 중에 목록을 클릭하면 화면에 보이는 이전 결과의 음식점 ID로 상세를 엽니다. 현재 검색 조건과 결과가 일치해야 실행할 수 있는 동작이라면, 갱신 중에는 해당 동작을 잠글 수 있습니다.

이 방식에도 트레이드오프가 있습니다. 디바운스 지연 시간을 너무 길게 잡으면 검색 반응이 둔하게 느껴지고, 너무 짧게 잡으면 입력 도중 불필요한 쿼리가 늘어나 `cancel(false)`로 인터럽트하지 않은 이전 조회가 백그라운드 스레드 풀을 잠시 점유할 수 있습니다. 또한 "마지막 결과만 남기고 이전 응답은 버린다"는 규칙은 읽기 전용 검색에는 잘 맞지만, 사용자가 실행한 저장·삭제처럼 모든 요청의 성공과 실패를 빠짐없이 기록해야 하는 작업에는 적용하지 말아야 합니다.

![국밥을 조회하는 동안 이전 음식점 목록과 갱신 배너를 표시하는 화면](/assets/images/2026-11-30/rsis-async-search-refresh.png)
_그림 1. `국밥` 조회를 기다리는 동안 이전 목록과 파란 갱신 배너가 보입니다._

![느린 이전 요청이 끝난 뒤에도 국밥 검색 결과를 표시하는 화면](/assets/images/2026-11-30/rsis-async-search-latest.png)
_그림 2. `국밥` 응답을 먼저 반영했습니다. 앞서 시작한 `국` 조회가 더 늦게 끝났지만 화면에는 `국밥` 결과가 남았습니다._

## 완료 순서를 고정해 확인합니다

RSIS 테스트에서는 A가 `CountDownLatch`에서 기다리게 합니다. B의 콜백을 EDT에 먼저 넣고 래치를 풀어 A의 콜백도 큐에 넣습니다. EDT가 두 콜백을 처리한 뒤 상태에 B의 결과가 남았는지 확인합니다. 스레드가 어느 순서로 실행될지에 기대지 않고 늦은 응답을 재현할 수 있습니다.

```bash
./gradlew test --tests '*RequestGateTest' --tests '*ExploreControllerTest'
```

화면에서 재현하려면 응답을 원하는 순서로 돌려주는 가짜 조회를 연결합니다. A를 입력하고 디바운스 타이머가 조회를 제출하면 B를 입력합니다. 갱신 배너 아래에 이전 결과가 보이는지 확인하고, B의 응답을 먼저 돌려줍니다. B의 결과가 표시된 다음 A의 응답을 돌려줘도 목록에는 B가 남아 있어야 합니다. [RSIS 완료 순서 테스트](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/ui/state/RequestGateTest.java#L22-L51)

- [ ] 타이머 핸들러에서 DB나 네트워크를 기다리지 않습니다.
- [ ] 성공과 실패 모두 EDT에서 최신 토큰을 확인합니다.
- [ ] 첫 로딩과 기존 결과가 있는 갱신을 구분합니다.
- [ ] 테스트에서 이전 응답을 마지막에 전달합니다.

{% linkpreview "https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/Timer.html" %}

{% linkpreview "https://docs.oracle.com/en/java/javase/17/docs/api/java.base/java/util/concurrent/Future.html" %}
