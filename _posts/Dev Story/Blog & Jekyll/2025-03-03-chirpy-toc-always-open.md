---
title: Chirpy 목차(TOC) 항상 펼침 상태로 고정하기
description: 긴 기술 블로그 글에서 우측 목차(TOC)가 자동으로 접히는 현상을 해결하기 위해 Chirpy SCSS 아키텍처를 분석하고 스타일을 오버라이드한 트러블슈팅 과정을 공유합니다.
date: 2025-03-03 12:00:00 +0900
tags: [jekyll, chirpy, css, blog, troubleshooting]
alt_url: /en/posts/chirpy-toc-always-open/
mermaid: true
image:
  path: /assets/images/2025-03-02/after.png
  alt: Chirpy 우측 목차 항상 열림 적용 화면
---

> 깊이 있는 기술 포스트를 읽을 때 우측 목차(TOC)는 글의 전체 지도 역할을 합니다. 스크롤을 내릴 때마다 목차가 자동으로 접혀 독서 흐름을 방해하던 Chirpy 기본 동작을 SCSS 스타일 오버라이드로 해결한 과정을 기록합니다.

---

## 1. 문제 상황: 스크롤할 때 접혀버리는 목차 (TOC)

Chirpy 테마는 본문 내의 `<h2>`, `<h3>` 헤더 태그를 자동으로 수집하여 화면 우측에 미려한 **목차(Table of Contents, TOC)** 패널을 제공합니다.

하지만 실제로 긴 글을 작성하고 읽다 보면 한 가지 아쉬운 점이 발생했습니다:

- 스크롤을 아래로 내리면 현재 읽고 있는 섹션을 제외한 나머지 목차 항목들이 **자동으로 접히면서(Collapse)** 가려집니다.
- 글의 다른 소제목으로 이동하거나 이전 맥락을 파악하려면 목차 영역에 마우스를 다시 올리거나 클릭해야 하는 번거로움이 있었습니다.

| 적용 전 (기본값) | 적용 후 (항상 펼침 고정) |
| :---: | :---: |
| ![목차 접힘 상태](/assets/images/2025-03-02/before.png) | ![목차 항상 펼침 상태](/assets/images/2025-03-02/after.png) |
| *스크롤 시 현재 위치 외 다른 항목이 가려짐* | *글의 전체 구조가 한눈에 상시 노출됨* |

_그림 1. 우측 목차(TOC) 항상 펼침 스타일 적용 전후 비교 화면._

독자가 언제든지 글의 전체 맥락을 조망하고 원하는 섹션으로 즉시 점프할 수 있도록, **우측 목차를 항상 펼쳐진(Open) 상태로 고정**하기로 결정했습니다.

---

## 2. 원인 분석: Chirpy의 TOC 렌더링 메커니즘

브라우저 개발자 도구(F12)로 우측 TOC 영역을 정밀 분석해 보았습니다.

Chirpy는 [tocbot](https://tscanlin.github.io/tocbot/) 라이브러리를 기반으로 목차를 동적으로 제어합니다:

```html
<!-- Chirpy 우측 목차 DOM 구조 -->
<nav id="toc">
  <ul class="toc-list is-collapsible is-collapsed">
    <li class="toc-list-item">...</li>
  </ul>
</nav>
```

1. 스크롤 위치가 변경되면 활성화되지 않은 하위 리스트(`<ul class="toc-list">`)에 **`.is-collapsed`** 클래스가 동적으로 부여됩니다.
2. Chirpy의 기본 스타일시트는 `.is-collapsed` 클래스에 다음과 같은 CSS 규칙을 적용하고 있었습니다:

```css
/* Chirpy 테마 기본 스타일 */
.is-collapsed {
  max-height: 0;
  overflow: hidden;
  transition: all 0.2s ease-in-out;
}
```

결국 `.is-collapsed` 상태일 때 `max-height`를 `0`으로 제한하여 숨기는 것이 핵심 원인이었습니다.

따라서 자바스크립트 번들을 건드리지 않고도, `.is-collapsed` 클래스가 붙었을 때 **`max-height: none !important;`** 속성을 주어 높이 제한만 해제하면 `tocbot`의 현재 위치 하이라이트와 부드러운 스크롤 기능은 그대로 유지한 채 전체 목록을 항상 노출할 수 있습니다.

### 항상 펼침을 피해야 하는 경우

목차를 항상 펼쳐 두는 설정은 본문에 **`<h2>`가 4~7개, 전체 목차 항목(`<h2>`+`<h3>`)이 10~25개 내외**일 때 가장 효과적입니다. 만약 한 글에 40개 이상의 소제목이 깊게 중첩된다면, 모든 항목이 펼쳐진 목차가 뷰포트 높이를 넘겨 우측 패널 내부에서 별도 스크롤을 해야 하므로 오히려 탐색성이 떨어집니다. 이런 백과사전형 문서에서는 `tocbot`의 기본 자동 접힘을 유지하는 편이 낫습니다.

---

## 3. 해결 과정과 시행착오

단순한 CSS 속성 한 줄이지만, **Chirpy 테마가 Gem 기반으로 패키징되어 배포된다는 점** 때문에 적용 위치를 찾는 데 시행착오가 있었습니다. 적용 방식별 차이는 아래와 같습니다.

| 적용 방식 | 유지보수성 | 테마 업그레이드 영향 | 권장 여부 |
| :--- | :--- | :--- | :---: |
| `_site/assets/css/` 직접 수정 | 빌드마다 덮어씌워져 유실 | 즉시 초기화됨 | 비권장 |
| `tocbot.init` JS 옵션 포크 | 테마 JS 번들 별도 관리 필요 | 업그레이드 시 번들 충돌 위험 | 비권장 |
| `assets/css/jekyll-theme-chirpy.scss` 오버라이드 | 커스텀 규칙만 하단에 격리 | `@use 'main'`으로 자동 병합 | **권장** |

```mermaid
flowchart TD
    A["시행착오: style.css 직접 수정"] -->|"Gem 빌드 시 파괴"| B["모든 테마 스타일 유실!"]
    C["정석 해결: assets/css/jekyll-theme-chirpy.scss"] -->|"Sass 파이프라인 컴파일"| D["안전한 커스텀 오버라이드 성공"]
```

### ❌ 시행착오: `style.css` 또는 `style.scss` 직접 생성
초기에 생성된 `_site/assets/css/style.css` 파일에 직접 코드를 추가하거나 임의의 CSS 파일을 생성해 보았습니다.

하지만 Jekyll이 사이트를 다시 빌드하는 순간 Chirpy의 원본 스타일 번들이 깨지거나, 배포 환경에서 덮어씌워져 모든 CSS가 유실되는 문제가 발생했습니다. Chirpy는 테마의 SCSS를 Sass 컴파일 파이프라인(`@use`)을 통해 하나로 묶기 때문입니다.

### ✅ 정석 해결: `assets/css/jekyll-theme-chirpy.scss` 오버라이드

Chirpy 공식 문서에서 권장하는 커스텀 CSS 엔트리포인트는 **`assets/css/jekyll-theme-chirpy.scss`**입니다.

이 파일에 코드를 작성하면 upstream 테마의 기본 스타일을 그대로 불러온 뒤, 내가 작성한 커스텀 스타일을 마지막에 병합하여 안전하게 오버라이드합니다.

#### 1) 파일 생성 및 기본 구조 확인
프로젝트 루트에 `assets/css/jekyll-theme-chirpy.scss` 파일을 생성하고 아래 기본 헤더를 유지합니다:

{% raw %}
```scss
---
---

@use 'main
{%- if jekyll.environment == 'production' -%}
  .bundle
{%- endif -%}
';

/* append your custom style below */
```
{% endraw %}

> **주의사항**: 파일 상단의 빈 프론트매터 구분선(`---`)과 `@use 'main...'` 구문은 Jekyll Sass 컴파일러가 Chirpy 테마 코어 번들을 불러오는 필수 선언문이므로 절대 삭제하거나 수정해서는 안 됩니다. 또한 향후 `bundle update jekyll-theme-chirpy`로 테마 메이저 버전을 업그레이드할 때 upstream의 SCSS 모듈 구조(`@use` 경로)나 `#toc` DOM 클래스명이 바뀌면 컴파일 오류가 발생할 수 있으므로, 업그레이드 직후 반드시 로컬 빌드에서 스타일 적용 여부를 다시 확인합니다.
{: .prompt-warning }

#### 2) 목차 고정 CSS 추가
파일 최하단에 `.is-collapsed`의 높이 제한을 푸는 코드를 추가합니다:

```scss
// assets/css/jekyll-theme-chirpy.scss
/* 우측 목차(TOC) 항상 펼침 상태 유지 */
.is-collapsed {
  max-height: none !important;
}
```

만약 블로그에 `.is-collapsed` 클래스를 공유하는 다른 접이식 UI 컴포넌트를 추가할 계획이라면, 선택자를 `#toc .is-collapsed`로 좁혀 목차 영역에만 영향이 미치도록 범위를 제한하는 편이 안전합니다.

---

## 4. 최종 검증 및 반응형 동작 확인

로컬 개발 서버(`bundle exec jekyll serve`)를 실행하여 동작을 확인했습니다.

1. **데스크톱 환경**: 
   - 긴 글을 읽으며 페이지 최하단까지 스크롤을 내려도, 우측 패널의 모든 `<h2>`, `<h3>` 목록이 시원하게 펼쳐진 상태를 유지합니다.
   - 현재 읽고 있는 위치는 강조 색상(Highlight)으로 정확하게 트래킹되어 가독성이 대폭 향상되었습니다.
2. **모바일/태블릿 환경**:
   - 화면 폭이 좁은 모바일에서는 우측 목차가 화면을 가리지 않고, 상단의 플로팅 TOC 버튼(`toc-solo-trigger`)을 눌렀을 때만 모달 팝업으로 나타나므로 레이아웃 간섭이 전혀 없음을 확인했습니다.
3. **프로덕션 빌드 확인**:
   - `jekyll-theme-chirpy.scss`는 `jekyll.environment == 'production'`일 때 `main.bundle`을 불러오므로, 로컬에서 `JEKYLL_ENV=production bundle exec jekyll build`를 실행해 `_site/assets/css/jekyll-theme-chirpy.css` 끝부분에 오버라이드 규칙이 정상 컴파일되었는지까지 점검합니다.

---

## 5. 운영 시 주의사항과 체크리스트

테마의 오픈소스 코드를 무작정 뜯어고치지 않고, 테마가 공식 지원하는 **SCSS 확장 파이프라인(`jekyll-theme-chirpy.scss`)**을 통해 단 세 줄의 코드로 독서 편의성을 개선할 수 있었습니다. 적용 후에는 아래 항목을 함께 점검해 두는 것이 좋습니다.

- **외부 플러그인의 헤딩 태그 오염 주의**: 모든 목차가 항상 펼쳐지면 서드파티 플러그인이 본문에 삽입한 불필요한 `<h2>` 태그도 즉시 눈에 띄게 됩니다. 실제로 링크 프리뷰 플러그인 도입 시 같은 문제를 겪어 [OpenGraph URL 미리보기 카드와 TOC 충돌 해결 글](/posts/jekyll-url-preview/)에서 Liquid 템플릿으로 정리했습니다.
- **`!important` 남용 제한**: `tocbot`의 기본 스타일보다 높은 우선순위를 확보하기 위해 여기서는 `!important`가 필요하지만, 다른 커스텀 스타일에서는 가능한 한 선택자 명시도로 해결합니다.

### 적용 확인 체크리스트

- [ ] `assets/css/jekyll-theme-chirpy.scss` 상단에 빈 `---` 프론트매터와 `@use 'main...'` 선언 유지
- [ ] 파일 최하단에 `.is-collapsed`(또는 `#toc .is-collapsed`)의 `max-height: none !important;` 규칙 추가
- [ ] 개발 서버(`jekyll serve`)와 프로덕션 빌드(`JEKYLL_ENV=production bundle exec jekyll build`) 양쪽에서 컴파일 확인
- [ ] 데스크톱 스크롤 하이라이트 추적과 모바일 TOC 팝업 모달 동작 확인

### 참고 자료

{% linkpreview "https://tscanlin.github.io/tocbot/" %}
{% linkpreview "https://github.com/cotes2020/jekyll-theme-chirpy" %}
