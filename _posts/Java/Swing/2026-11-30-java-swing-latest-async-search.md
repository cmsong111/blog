---
title: "Swing 비동기 검색에서 마지막 입력만 화면에 반영하기"
description: "RSIS의 Swing 검색에서 디바운스와 백그라운드 조회, 요청 ID 검사를 조합합니다. 이전 응답이 최신 결과를 덮는 상황을 순서를 제어해 재현합니다."
date: 2026-11-30 00:00:08 +0900
tags: [java, swing, async, concurrency]
alt_url: /en/posts/java-swing-latest-async-search/
---

> RSIS에서 두 검색이 겹치면 시작 순서와 완료 순서가 달라질 수 있습니다. 입력은 Swing 타이머로 모으고, 조회는 작업 스레드에 맡긴 뒤, 결과를 반영할 때 최신 요청 토큰을 확인합니다.

> 기준은 Java 17과 RSIS `refactor-v2`의 로컬 H2 검색입니다.
{: .prompt-info }

## 검색 A가 검색 B보다 늦게 끝나는 경우

검색창에 `국`을 입력해 조회를 시작하고, 이어서 `국밥`을 검색한다고 가정합니다. 두 번째 조회가 먼저 끝난 뒤 첫 결과가 도착하면, 도착하는 순서대로 그리는 앱은 새 검색어 아래에 이전 결과를 보여줍니다. 작업을 별도 스레드로 보낸 뒤에도 **어떤 결과를 적용할지** 결정하는 단계가 남습니다.

저는 검색 이벤트의 목적을 두 가지로 나눴습니다. 입력할 때는 불필요한 조회를 줄이고, 조회가 시작된 후에는 화면에 반영하는 순서를 보장합니다.

## 180ms 동안 연속 입력을 모읍니다

RSIS는 `javax.swing.Timer`를 한 번만 실행되도록 설정합니다. 입력이 바뀔 때마다 `restart()`를 호출하므로 연속 입력은 마지막 입력을 기준으로 모입니다. 아래는 화면의 타이머 설정을 줄인 예입니다. `restart()`는 문서 변경 이벤트를 처리하는 쪽에서 호출합니다.

```java
Timer debounce = new Timer(180, event -> controller.changeQuery(search.text()));
debounce.setRepeats(false);
```

타이머 핸들러는 Swing의 이벤트 디스패치 스레드(EDT)에서 실행됩니다. 컨트롤러는 여기서 조건을 받아 상태와 요청 토큰을 갱신하고, 실제 H2 검색은 조회 실행기에 제출합니다. 작업 스레드에서 받은 결과는 `SwingUtilities.invokeLater()`를 거쳐 EDT로 돌아옵니다. 180ms는 RSIS가 정한 입력 간격이며, 먼저 시작한 조회가 그 안에 끝난다는 의미는 없습니다. [Java 17 Swing Timer](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/Timer.html) · [RSIS 검색 타이머](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/explore/ExploreScreen.java#L185-L194)

## 최신 요청만 결과와 오류를 반영합니다

검색을 시작할 때 `RequestGate.nextToken()`으로 이전 작업의 취소를 시도하고, 증가하는 토큰을 발급합니다. 작업이 결과를 들고 돌아오면 **EDT 위에서** 현재 토큰과 비교합니다. 작업 스레드에서 비교하고 바로 게시하기만 하면, EDT 큐에서 기다리는 동안 새 검색이 시작될 수 있습니다.

아래는 RSIS 컨트롤러의 결과 반영 조건을 보여주는 요약 코드입니다. 실제 성공 경로에는 페이지가 범위를 벗어났을 때 마지막 페이지를 다시 조회하는 분기도 있습니다.

```java
if (!gate.isLatest(token)) {
    return;
}
store.update(s -> s.loaded(result));
```

실패 처리에도 같은 조건을 둡니다. 이전 요청의 오류가 뒤늦게 오더라도 최신 검색 결과 위에 오류 카드가 나타나지 않습니다. 화면을 벗어날 때는 토큰을 한 번 더 증가시켜 돌아오는 콜백을 무효화합니다. H2 파일 DB를 사용하는 RSIS는 조회 스레드를 인터럽트하지 않도록 `cancel(false)`를 사용합니다. 이미 실행 중인 작업의 코드와 큐에 들어간 콜백을 다루려면 토큰 확인이 필요합니다. [Java 17 Future.cancel](https://docs.oracle.com/en/java/javase/17/docs/api/java.base/java/util/concurrent/Future.html#cancel(boolean)) · [RSIS RequestGate](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/state/RequestGate.java#L23-L63) · [RSIS 결과 반영](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/explore/ExploreController.java#L124-L165)

토큰의 기준은 마지막으로 **제출한 검색**입니다. 입력이 디바운스 타이머를 기다리는 동안에는 이전 조회가 화면에 반영될 수 있습니다. 새 글자가 입력되는 즉시 이전 조회의 반영을 막아야 하는 화면이라면, 토큰을 무효화하는 시점을 문서 변경 이벤트로 앞당길 수 있습니다.

## 기다리는 동안 이전 결과를 보여줍니다

첫 조회에서 표시할 결과가 없으면 스켈레톤을 보여줍니다. 이미 조회한 페이지가 있을 때는 `REFRESHING` 상태로 바꾸고, 기존 목록 위에 갱신 배너를 표시합니다. 새 검색이 성공한 시점에 목록을 교체합니다. 검색 중 상세로 이동했을 때의 처리 기준은 [목록 복귀 상태를 유지한 글](/posts/java-swing-restore-list-state/)에서 이어집니다.

| 상황 | 선택 | 이유 |
| --- | --- | --- |
| 입력마다 H2나 HTTP를 조회 | 디바운스 + 백그라운드 조회 + 토큰 | 입력 빈도와 늦은 응답을 각각 제어 |
| 이미 메모리에 있는 작은 목록 필터링 | EDT에서 짧게 필터링하고 반영 | 조회 작업을 별도로 관리할 필요가 적음 |
| 모든 작업의 결과를 저장해야 하는 처리 | 작업별 ID와 완료 기록 | 마지막 검색어만 남기는 규칙은 데이터 기록에 맞지 않음 |

이 패턴에서 최신 요청은 **현재 보이는 검색 화면**의 기준입니다. 갱신 중에도 선택할 수 있는 행은 이전 결과에 속하므로, 상세 이동은 검색어가 아니라 실제로 클릭한 음식점 ID를 사용합니다. 결과를 다른 조건의 값으로 오해할 수 있는 작업이라면 갱신 동안 선택을 잠그는 방식도 검토할 수 있습니다.

![국밥을 조회하는 동안 이전 음식점 목록과 갱신 배너를 표시하는 화면](/assets/images/2026-11-30/rsis-async-search-refresh.png)
_그림 1. 응답을 제어하는 예제에서 새 검색을 기다리는 동안 기존 목록과 파란 배너가 보입니다._

![느린 이전 요청이 끝난 뒤에도 국밥 검색 결과를 표시하는 화면](/assets/images/2026-11-30/rsis-async-search-latest.png)
_그림 2. 국밥 응답을 먼저 반영했습니다. 앞서 시작한 국 조회가 나중에 끝난 뒤에도 화면에는 국밥 결과가 남았습니다._

## 완료 순서를 고정해 확인합니다

RSIS의 테스트는 A가 결과를 게시하기 전에 `CountDownLatch`로 기다리게 합니다. B의 콜백을 먼저 EDT에 넣고 래치를 해제해 A의 콜백을 뒤에 보냅니다. EDT 작업을 비운 후 최종 상태가 B인지 확인하므로 스레드가 우연히 원하는 순서로 실행되기를 기다릴 필요가 없습니다.

```bash
./gradlew test --tests '*RequestGateTest' --tests '*ExploreControllerTest'
```

화면을 재현할 때는 입력 간격을 디바운스보다 길게 두고 가짜 조회에서 응답 순서를 제어합니다. 첫 결과, 갱신 배너, B의 결과를 순서대로 확인한 뒤 A를 해제합니다. 정상이라면 마지막 단계에서도 B의 목록이 그대로 보입니다. [RSIS 완료 순서 테스트](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/ui/state/RequestGateTest.java#L22-L51)

- [ ] 타이머 핸들러에서 DB나 네트워크를 기다리지 않습니다.
- [ ] 성공과 실패 모두 EDT에서 최신 토큰을 확인합니다.
- [ ] 첫 로딩과 기존 결과가 있는 갱신을 구분합니다.
- [ ] 테스트에서 이전 응답을 마지막에 전달합니다.
