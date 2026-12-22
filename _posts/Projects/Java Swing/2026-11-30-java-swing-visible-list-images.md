---
title: "Swing 목록에서 보이는 행의 이미지만 불러오기"
description: "RSIS의 Swing 목록은 화면에 보이는 음식점의 사진을 요청하고, 사진이 도착하면 해당 행만 다시 그립니다. 같은 URL의 다운로드를 합치고 크기별 썸네일을 캐시에 저장합니다."
date: 2026-11-30 00:00:09 +0900
tags: [java, swing, caching, performance]
alt_url: /en/posts/java-swing-visible-list-images/
---

> RSIS의 음식점 목록에서는 사진을 기다리는 동안에도 이름과 주소를 읽고 스크롤할 수 있습니다. 화면에 보이는 행의 사진만 요청하고, 셀 렌더러는 캐시에 든 이미지나 대체 아이콘을 그립니다.

> 기준은 Java 17과 RSIS `refactor-v2`의 `JList` 및 OkHttp 이미지 서비스입니다.
{: .prompt-info }

## 목록 조회와 사진의 속도가 다릅니다

음식점 이름과 주소는 로컬 DB에서 가져오고 사진은 원격 서버에서 내려받습니다. 저는 목록을 먼저 그린 뒤 사진이 도착한 행만 다시 그리도록 했습니다. 사진이 늦거나 이미지 URL이 없으면 같은 자리에 가게 아이콘을 표시합니다. 나중에 사진이 나타나도 행 높이와 텍스트 위치는 그대로입니다.

`JList`는 셀을 그릴 때 렌더러에게 표시용 컴포넌트를 요청합니다. RSIS에서는 여러 행을 그릴 때 같은 렌더러 인스턴스를 씁니다. 렌더러가 다운로드를 시작하면 스크롤이나 창 크기 변경으로 다시 그릴 때 요청이 늘 수 있습니다. 그 자리에서 동기로 내려받으면 이벤트 디스패치 스레드(EDT)도 멈출 수 있습니다. [Java 17 JList](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/JList.html)

## 뷰포트에서 현재 요청 목록을 계산합니다

목록이 열리면 뷰포트 변경 이벤트를 구독합니다. 이벤트가 연달아 와도 이미 갱신을 예약했다면 그 작업에서 한꺼번에 처리합니다. EDT가 갱신 작업을 실행할 때 목록이 표시 중인지 확인하고, `getFirstVisibleIndex()`부터 `getLastVisibleIndex()`까지 사진 URL을 모읍니다.

화면에 남은 URL은 기존 구독을 유지합니다. 화면 밖으로 사라진 URL은 구독을 닫고, 새로 보이는 URL만 구독합니다. 보이는 두 행이 같은 URL을 쓰면 한 번만 구독합니다. [탐색 화면을 떠날 때](/posts/java-swing-restore-list-state/)는 뷰포트를 남겨 두고 이미지 구독을 모두 닫습니다.

`RestaurantList.refreshVisibleImages()`에서 새 URL의 로딩을 시작하는 부분입니다. 사진이 도착하면 보이는 범위를 다시 읽고, 그 URL을 쓰는 행의 영역만 다시 그립니다.

```java
urls.forEach(url -> visibleImages.computeIfAbsent(url,
        key -> images.loadAsync(key, IMAGE_PIXELS, IMAGE_PIXELS, ImageService.Priority.VISIBLE, result -> {
            if (result.isPresent()) {
                repaintImageRows(key);
            }
        })));
```

[RSIS 가시 범위 구독과 다시 그리기](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/widget/RestaurantList.java#L137-L198)

## 렌더러에서 메모리만 읽습니다

목록은 사진을 44 논리 픽셀짜리 정사각형에 그립니다. 서비스에는 88×88 픽셀 이미지를 요청해 2배 확대 배율(HiDPI) 화면에서도 썸네일이 흐려지지 않도록 했습니다. 작업 스레드가 다운로드와 크기 변환을 마치면 결과를 메모리 캐시에 넣습니다. 렌더러의 `getCachedSync()`는 이 캐시만 조회합니다. 해당 크기의 사진이 없으면 같은 자리에 가게 아이콘을 그립니다. [RSIS 셀 렌더러](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/widget/RestaurantList.java#L247-L270) · [RSIS 메모리 조회](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/infrastructure/media/DefaultImageService.java#L55-L60)

> 주의: `ListCellRenderer.getListCellRendererComponent()` 안에서 네트워크나 디스크 I/O를 절대 실행하지 마세요. Swing은 스크롤·호버·포커스 이동마다 EDT에서 렌더러를 반복 호출합니다. 또한 비동기 완료 콜백에서 요청 시작 시점의 행 번호(index)를 그대로 다시 그리면 정렬·필터 변경 후 엉뚱한 행을 갱신할 수 있으므로, 현재 보이는 범위에서 해당 URL을 쓰는 행을 다시 찾아 `repaint()`해야 합니다.
{: .prompt-warning }

## 다운로드 병합과 이미지 캐시의 키를 구분합니다

목록과 상세에서 같은 사진을 서로 다른 크기로 표시할 수 있습니다. 다운로드가 진행 중이면 같은 URL로 들어온 요청을 그 작업에 합칩니다. 내려받은 바이트로 크기별 이미지를 만들어 `(URL, 너비, 높이)` 단위로 메모리에 저장합니다. 목록과 상세에 필요한 크기를 각각 꺼내 쓸 수 있습니다.

서비스는 `SwingUtilities::invokeLater`로 결과 콜백을 EDT에 넣습니다. 콜백이 실행될 때 구독이 아직 열려 있는지 다시 확인합니다. 같은 URL을 구독하는 다른 행이 있으면 다운로드를 계속합니다. 마지막 구독이 닫히면 대기 중인 작업을 빼거나 진행 중인 HTTP 호출의 취소를 시도합니다. [RSIS 이미지 서비스](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/infrastructure/media/DefaultImageService.java#L62-L117)

| 사진의 특성 | 선택할 방식 | 비용 |
| --- | --- | --- |
| 앱에 포함된 작은 아이콘 | 리소스에서 준비해 재사용 | 구현이 단순하고 상태 관리가 적음 |
| 결과마다 다른 원격 사진 | 보이는 행의 사진만 요청 | 스크롤이 빠르면 대체 아이콘이 보일 수 있음 |
| 스크롤 직후 사진 표시가 중요 | 보이는 범위 앞뒤의 일부 행도 미리 요청 | 메모리와 네트워크 사용량 증가 |

앱에 포함된 아이콘 몇 개는 리소스에서 한 번 읽어 재사용합니다. 보이는 행만 요청하는 방식은 네트워크 낭비와 메모리 사용량을 줄여 주지만, 사용자가 목록을 빠르게 스크롤하면 잠시 대체 아이콘이 보일 수 있다는 트레이드오프가 있습니다. 스크롤 직후 썸네일 표시 지연을 줄이려고 선행 요청(prefetch)을 도입한다면, 현재 화면에 보이는 이미지 요청이 대기열에서 밀리지 않도록 선행 범위를 제한하고 우선순위를 낮게 두어야 합니다. 또한 같은 URL을 여러 크기로 캐싱하면 각 화면의 렌더링 속도는 빨라지지만 캐시 메모리 사용량이 늘어나므로 전체 캐시 용량 상한을 함께 관리해야 합니다.

![썸네일을 받기 전에 목록 아래쪽으로 스크롤했을 때 보이는 대체 아이콘](/assets/images/2026-11-30/rsis-list-images-pending.png)
_그림 1. 로컬 서버의 응답을 늦춘 채 목록 하단까지 스크롤했습니다. 보이는 행에는 가게 아이콘이 표시됩니다._

![로컬 서버가 응답한 뒤 같은 행에 예제 썸네일이 표시된 화면](/assets/images/2026-11-30/rsis-list-images-loaded.png)
_그림 2. 서버가 응답하자 같은 행에 썸네일이 나타났습니다. 마지막 두 행이 공유한 URL로 서버에 들어온 요청은 한 건이었습니다._

## 테스트 서버와 실제 창에서 각각 확인합니다

RSIS의 MockWebServer 테스트는 같은 URL에 두 크기를 요청한 뒤 서버가 한 번만 호출됐는지 확인합니다. 두 크기의 이미지가 돌아왔는지, 응답 전에 닫은 구독은 콜백을 받지 않았는지도 검사합니다.

```bash
./gradlew test --tests '*DefaultImageServiceTest'
```

실제 창에서는 두 행에 같은 사진 URL을 쓰고 로컬 서버의 첫 응답을 늦춥니다. 이름과 주소가 먼저 보이는지 확인하고, 사진을 기다리는 동안 스크롤합니다. 서버가 답하면 현재 보이는 행에 어느 사진이 채워지는지 봅니다. 탐색 갤러리는 `ImageService.NONE`을 쓰므로 이 과정은 이미지 서비스가 연결된 앱이나 재현용 창에서 확인합니다. [RSIS 이미지 서비스 테스트](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/infrastructure/media/DefaultImageServiceTest.java#L34-L68) · [RSIS 갤러리 설정](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/dev/ExploreScreenGallery.java#L103-L120)

- [ ] 원격 사진이 없어도 같은 행 높이로 목록을 표시합니다.
- [ ] 렌더러에서 네트워크나 디스크를 읽지 않습니다.
- [ ] 화면 밖으로 나간 행의 구독을 해제하고 EDT에서 해당 사진을 쓰는 행만 다시 그립니다.
- [ ] 같은 URL의 다운로드를 합치고, 각 크기의 이미지가 캐시에서 조회되는지 따로 확인합니다.

{% linkpreview "https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/JList.html" %}

{% linkpreview "https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/ListCellRenderer.html" %}
