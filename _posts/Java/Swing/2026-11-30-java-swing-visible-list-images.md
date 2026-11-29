---
title: "Swing 목록에서 보이는 행의 이미지만 불러오기"
description: "RSIS의 JList에서 보이는 행만 골라 썸네일을 요청하고, 렌더러에서는 캐시를 읽습니다. 중복 요청 병합과 행 단위 다시 그리기를 설명합니다."
date: 2026-11-30 00:00:09 +0900
tags: [java, swing, caching, performance]
alt_url: /en/posts/java-swing-visible-list-images/
---

> RSIS의 음식점 목록은 이름과 주소를 먼저 표시하고, 보이는 행의 사진을 따로 불러옵니다. 뷰포트에서 요청을 만들고, 셀 렌더러에서는 메모리 캐시나 대체 아이콘을 그립니다.

> 기준은 Java 17과 RSIS `refactor-v2`의 `JList`, OkHttp 이미지 서비스입니다.
{: .prompt-info }

## 목록 조회와 사진의 속도가 다릅니다

음식점 이름과 주소는 로컬 DB에서 가져오고 사진은 원격 서버에서 내려받습니다. 사진 한 장을 기다리느라 목록 표시나 스크롤이 밀리지 않도록 먼저 행을 그리고, 사진이 도착한 행을 다시 그리는 구조로 잡았습니다. 사진이 늦거나 주소가 비어 있을 때는 같은 크기의 가게 아이콘을 사용합니다. 사진이 바뀌어도 행의 높이와 텍스트 위치가 유지됩니다.

`JList`는 셀마다 영구 컴포넌트를 두는 대신 렌더러를 통해 표시용 컴포넌트를 구성합니다. RSIS 렌더러도 여러 행에서 재사용됩니다. 그리기 과정에서 다운로드를 시작하면 반복해서 그리는 횟수가 요청 횟수에 영향을 주고, 동기 I/O라면 EDT가 멈출 수 있습니다. [Java 17 JList](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/JList.html)

## 뷰포트에서 현재 요청 목록을 계산합니다

목록이 활성화되면 뷰포트의 변경 이벤트를 구독합니다. 여러 이벤트가 이어져도 처리 예약이 있으면 추가로 예약하지 않습니다. 다음 EDT 작업에서 현재 화면이 표시 중인지 확인하고, `getFirstVisibleIndex()`부터 `getLastVisibleIndex()`까지 사진 URL을 수집합니다. 실제 가시 범위에 걸쳐 있는 행이 기준입니다.

이전의 활성 URL과 비교해 화면 밖으로 나간 구독은 닫고, 새로 들어온 URL만 등록합니다. 한 화면에서 두 음식점이 같은 URL을 쓰면 URL 하나를 구독합니다. [탐색 화면 복귀](/posts/java-swing-restore-list-state/)는 같은 뷰포트를 유지하되, 화면이 숨겨질 때 이 구독을 해제합니다.

아래는 `RestaurantList.refreshVisibleImages()`에서 새 요청을 등록하는 부분입니다. 완료 시점에도 가시 범위를 읽고, 현재 그 URL을 사용하는 행의 영역만 다시 그립니다.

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

RSIS의 목록 타일은 44 논리 픽셀로 그리고, 요청은 88×88 픽셀로 보냅니다. 작업 스레드에서 다운로드와 변환을 마친 이미지는 메모리 캐시에 들어갑니다. 렌더러는 `getCachedSync()`로 그 결과를 읽습니다. 이름의 `Sync`는 즉시 읽는 **메모리 조회**를 뜻합니다. 캐시가 비어 있으면 대체 아이콘을 그립니다. [RSIS 셀 렌더러](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/widget/RestaurantList.java#L247-L270) · [RSIS 메모리 조회](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/infrastructure/media/DefaultImageService.java#L55-L60)

## 다운로드 병합과 이미지 캐시의 키를 구분합니다

목록과 상세에서 같은 URL을 서로 다른 크기로 사용할 수 있습니다. 진행 중인 다운로드는 URL로 합칩니다. 그 작업이 받은 바이트에서 요청 크기별 이미지를 만들어, 메모리에는 `(URL, 너비, 높이)`로 저장합니다. 이 구분 덕분에 목록용 이미지와 상세용 이미지가 같은 키를 덮어쓰지 않습니다.

서비스는 지정된 UI 실행기에 결과를 넘깁니다. RSIS에서 이 실행기는 `SwingUtilities::invokeLater`입니다. 콜백이 EDT에서 실행될 때도 구독 취소 여부를 확인합니다. 같은 URL의 다른 구독자가 남아 있으면 로딩은 계속되고, 마지막 구독이 닫히면 대기 작업을 제거하거나 진행 중인 HTTP 호출의 취소를 시도합니다. [RSIS 이미지 서비스](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/infrastructure/media/DefaultImageService.java#L62-L117)

| 사진의 특성 | 선택할 방식 | 비용 |
| --- | --- | --- |
| 앱에 포함된 작은 아이콘 | 리소스에서 준비해 재사용 | 구현이 단순하고 상태 관리가 적음 |
| 결과마다 다른 원격 사진 | 가시 행만 요청 | 빠르게 스크롤하면 대체 아이콘이 보일 수 있음 |
| 연속 스크롤 중 첫 사진의 표시가 중요 | 현재 행 주변의 제한된 선행 요청 | 메모리와 네트워크 사용량 증가 |

로컬 리소스에 포함된 아이콘 몇 개에는 뷰포트 구독까지 둘 필요가 없습니다. 선행 요청은 가시 행의 다운로드를 늦추지 않을 정도로 대기열을 제어할 수 있을 때 검토할 만합니다.

![느린 이미지 요청 중 스크롤해 도달한 예제 음식점 목록의 대체 아이콘](/assets/images/2026-11-30/rsis-list-images-pending.png)
_그림 1. 로컬 응답을 지연시킨 상태로 목록 하단까지 이동했습니다. 보이는 행에는 대체 아이콘이 표시됩니다._

![같은 예제 음식점 행에 로컬 서버가 보낸 썸네일이 표시된 모습](/assets/images/2026-11-30/rsis-list-images-loaded.png)
_그림 2. 응답을 풀자 같은 행에 예제 썸네일이 나타났습니다. 마지막 두 행이 공유한 URL은 서버에서 한 번 요청받았습니다._

## 테스트 서버와 실제 창에서 각각 확인합니다

RSIS에는 MockWebServer로 동일 URL의 서로 다른 크기 요청을 검증하는 테스트가 있습니다. 서버 요청 횟수는 한 번이어야 하고, 크기별 결과와 활성 구독자의 콜백을 확인합니다. 대기 중 닫은 구독에는 결과가 전달되지 않아야 합니다.

```bash
./gradlew test --tests '*DefaultImageServiceTest'
```

실제 창에서는 같은 사진 URL을 가진 두 행을 준비하고 로컬 서버의 첫 응답을 늦춰 봅니다. 음식점 텍스트가 먼저 표시되는지, 스크롤이 가능한지, 도착한 사진이 현재 가시 행에 표시되는지 순서대로 확인합니다. 탐색 갤러리는 `ImageService.NONE`을 사용하므로, 사진 도착과 스크롤을 확인할 때는 이미지 서비스가 연결된 실제 앱이나 별도 재현 창을 사용합니다. [RSIS 이미지 서비스 테스트](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/infrastructure/media/DefaultImageServiceTest.java#L34-L68) · [RSIS 갤러리 설정](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/dev/ExploreScreenGallery.java#L103-L120)

- [ ] 원격 사진이 없어도 같은 행 높이로 목록을 표시합니다.
- [ ] 렌더러에서 네트워크나 디스크를 읽지 않습니다.
- [ ] 화면 밖 구독을 해제하고 EDT에서 필요한 행만 다시 그립니다.
- [ ] 중복 다운로드와 크기별 캐시 동작을 따로 검증합니다.
