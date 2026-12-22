---
title: Chirpy 카테고리 페이지에 시리즈 배너와 설명 박스 추가하기
description: Jekyll Chirpy 테마의 카테고리 페이지를 단순한 글 목록에서 주제별 시리즈 배너와 설명이 담긴 풍성한 허브 페이지로 커스터마이징하는 방법을 다룹니다.
date: 2025-03-11 12:00:00 +0900
tags: [jekyll, chirpy, github-pages, css, blog]
alt_url: /en/posts/chirpy-category-banner-customize/
mermaid: true
image:
  path: /assets/images/2025-03-11/category-wanted-challenge.png
  alt: Chirpy 카테고리 배너 커스터마이징 완성 화면
---

> Jekyll Chirpy 테마의 카테고리 페이지를 단순한 글 목록 나열에서 벗어나, 주제별 대표 배너 이미지와 상세 소개글이 포함된 '시리즈 허브'로 확장하는 방법을 다룹니다.

---

## 카테고리를 '시리즈 허브'로 확장하는 이유

Jekyll Chirpy 테마의 기본 카테고리 페이지는 폴더 아이콘과 글 개수, 그리고 게시글 목록만 심플하게 보여줍니다. 

하지만 블로그에 '원티드 프리온보딩 챌린지'나 '스프링 부트 실전 프로젝트'처럼 여러 편에 걸쳐 이어지는 연재 글을 발행하다 보면, 독자가 카테고리에 들어왔을 때 해당 시리즈의 기획 배경과 대표 썸네일, 관련 링크를 한눈에 볼 수 있는 **'시리즈 메인 허브'**가 필요해집니다.

Jekyll의 **Data Files(`_data/`)** 기능과 **Liquid 템플릿 커스터마이징**을 활용하면, 카테고리가 늘어날 때마다 HTML을 직접 수정할 필요 없이 YAML 설정 파일 하나만 추가하여 배너와 설명을 깔끔하게 렌더링할 수 있습니다.

| 구성 방식 | 유지보수성 | 새 카테고리 추가 비용 | 폴백 안정성 |
| :--- | :--- | :--- | :--- |
| **Chirpy 기본 레이아웃** | 테마 업그레이드 자동 반영 | 없음 | 기본 목록만 표시 |
| **레이아웃 HTML 직접 분기 (`if/elsif`)** | 카테고리가 늘수록 템플릿 비대화 | `_layouts/category.html` 매번 수정 | 분기 누락 시 깨질 위험 |
| **`_data/tags/*.yaml` 데이터 기반** | 템플릿과 콘텐츠 관심사 분리 | YAML 파일 1개 추가 | 데이터 없으면 기본 화면 폴백 |

```mermaid
flowchart TD
    A["카테고리 페이지 접속"] --> B["_layouts/category.html"]
    B --> C{"_data/tags/*.yaml 존재?"}
    C -->|"있음"| D["배너 + 설명 박스 주입"]
    C -->|"없음"| E["기본 타이틀 렌더링"]
    D --> F["게시글 오름차순 목록"]
    E --> F
```

### 카테고리 레이아웃 커스터마이징을 피해야 하는 경우

블로그에 `Backend`, `Notes`처럼 폭넓은 일반 카테고리 몇 개만 두고 단편 글을 주로 발행한다면, 모든 카테고리 목록을 과거순(`sort: "date"`)으로 뒤집어 버리는 것은 오히려 탐색성을 해칩니다. 독자는 일반 카테고리에서 최신 글이 맨 위에 보이기를 기대하기 때문입니다. 이럴 때는 시리즈 메타데이터가 존재하는 카테고리(`{% raw %}{% if tag %}{% endraw %}`)에서만 오름차순 정렬을 적용하고, 일반 카테고리는 Chirpy 기본 최신순을 유지하는 편이 합리적입니다.

---

## Step 1: 메타데이터 구조 설계 (`_data/tags/*.yaml`)

Jekyll은 `_data/` 폴더 내의 YAML, JSON 파일을 전역 `site.data` 변수로 자동 파싱합니다. 카테고리별 정보를 독립적으로 관리하기 위해 `_data/tags/` 폴더를 만들고, 카테고리 식별자(Slug)와 일치하는 YAML 파일을 작성합니다.

```
_data/
└── tags/
    ├── wanted-be-challenge.yaml
    └── spring-boot.yaml
```

실제 블로그에 적용한 `_data/tags/wanted-be-challenge.yaml` 설정 예시입니다:

```yaml
# _data/tags/wanted-be-challenge.yaml
name: Wanted BE Challenge
link: "https://www.wanted.co.kr/events/pre_challenge_be_22"
thumbnail:
  path: "https://static.wanted.co.kr/images/events/4818/6f9f8e47.jpg"
  alt: "Wanted BE Challenge"
description: |
  ### 프리온보딩 BE 챌린지

  프리온보딩 BE 챌린지 사전과제를 진행하면서 작성한 게시글입니다.

  단순한 CRUD 개발이 아닌 요구사항에 맞춰 기능을 개발하고, 단위테스트부터 통합테스트까지 진행합니다.
```

- **`name`**: 카테고리 표시 이름
- **`link`**: 공식 홈페이지나 외부 안내 페이지 URL
- **`thumbnail`**: 배너 이미지 경로(`path`)와 대체 텍스트(`alt`)
- **`description`**: YAML의 파이프(`|`) 블록을 사용해 마크다운 헤더(`###`)와 본문 줄바꿈을 온전히 기술합니다.

---

## Step 2: 레이아웃 커스터마이징 (`_layouts/category.html`)

Chirpy 테마는 프로젝트 루트의 `_layouts/category.html` 파일을 통해 테마 기본 레이아웃을 오버라이딩할 수 있습니다. 

Liquid 문법을 사용해 `site.data.tags[page.title]` 데이터를 조회하고, 메타데이터가 존재하면 배너 박스를 상단에 주입합니다.

{% raw %}
```html
<!-- _layouts/category.html -->
---
layout: page
# The Category layout
---

{% include lang.html %}

<div id="page-category">
  <h1 class="ps-lg-2">
    <i class="far fa-folder-open fa-fw text-muted"></i>
    {{ page.title }}
    <span class="lead text-muted ps-2">{{ page.posts | size }}</span>
  </h1>

  {% assign tag = site.data.tags[page.title] %}
  {% if tag %}
    <div class="tag-info py-1 px-3">
      {% if tag.thumbnail %}
        <div class="mt-3 mb-3">
          <img class="preview-img" src="{{ tag.thumbnail.path }}" alt="{{ tag.thumbnail.alt }} Thumbnail">
        </div>
      {% endif %}
      {% if tag.description %}
        <div class="tag-description">{{ tag.description | markdownify }}</div>
      {% endif %}
      {% if tag.link %}
        <a href="{{ tag.link }}" target="_blank">Learn More</a>
      {% endif %}
    </div>
  {% endif %}

  <ul class="content ps-0">
    {% assign sorted_posts = page.posts | sort: "date" %}
    {% for post in sorted_posts %}
      <li class="d-flex justify-content-between px-md-3">
        <a href="{{ post.url | relative_url }}">{{ post.title }}</a>
        <span class="dash flex-grow-1"></span>
        {% include datetime.html date=post.date class='text-muted small text-nowrap' lang=lang %}
      </li>
    {% endfor %}
  </ul>
</div>
```
{% endraw %}

### 핵심 구현 포인트
1. **동적 매핑**: `{% raw %}{% assign tag = site.data.tags[page.title] %}{% endraw %}`로 현재 카테고리명과 일치하는 YAML 데이터를 자동 매핑합니다. 메타데이터가 없으면 `tag`가 비어 기본 카테고리 화면으로 동작합니다.
2. **`markdownify` 필터**: `{% raw %}{{ tag.description | markdownify }}{% endraw %}`를 통해 YAML에 적힌 마크다운 문법을 HTML로 깔끔하게 변환하여 렌더링합니다.
3. **오름차순 정렬 (`sort: "date"`)**: 시리즈 글은 독자가 1편부터 순서대로 학습해야 하므로, 기본 최신순 대신 과거 순서대로 정렬하도록 필터를 적용했습니다.

---

## Step 3: 스타일링 및 화면 결과 확인

배너 이미지가 모바일 화면을 벗어나지 않도록 간단한 반응형 스타일을 추가합니다:

```css
/* assets/css/style.scss */
.tag-info .preview-img {
  max-width: 100%;
  height: auto;
  border-radius: 8px;
  box-shadow: 0 4px 12px rgba(0, 0, 0, 0.08);
}

.tag-description {
  margin-top: 1rem;
  line-height: 1.6;
}
```

### 브라우저 렌더링 결과

로컬 서버(`http://localhost:4000`)를 실행하여 적용된 카테고리 화면을 확인해 보았습니다.

![프리온보딩 BE 챌린지 카테고리 배너 및 설명 박스 적용 화면](/assets/images/2025-03-11/category-wanted-challenge.png)
_그림 1. 상단 배너와 마크다운 설명, 포스트 목록이 결합된 커스텀 카테고리 페이지._

원티드 프리온보딩 BE 챌린지 페이지 상단에 대표 이벤트 배너와 마크다운 설명, 그리고 'Learn More' 외부 링크가 미려하게 렌더링되었습니다.

![카테고리 상단 배너 및 설명 영역 상세 화면](/assets/images/2025-03-11/category-banner-detail.png)
_그림 2. 카테고리 상단 배너 이미지와 마크다운 설명 박스, 외부 참고 링크 상세 영역._

배너와 설명 박스가 제목 상단과 자연스럽게 어우러지며, 시리즈를 처음 접하는 독자에게 명확한 가이드를 제공합니다.

![메타데이터가 없는 일반 카테고리의 기본 화면](/assets/images/2025-03-11/category-default-view.png)
_그림 3. 별도 메타데이터(`_data/tags/`)가 없는 일반 카테고리에서 Chirpy 기본 레이아웃으로 폴백된 화면._

메타데이터(`_data/tags/*.yaml`)를 정의하지 않은 일반 카테고리(예: `Development`)의 경우, 조건문(`{% raw %}{% if tag %}{% endraw %}`)에 의해 불필요한 빈 영역이나 깨진 이미지 없이 Chirpy 테마 본연의 깔끔한 목록으로 자연스럽게 폴백(Fallback)됩니다.

---

## 실무 팁 및 유의사항

> **YAML 파일명과 카테고리 Slug 일치**  
> `site.data.tags[page.title]`는 파일명을 키로 탐색합니다. 대소문자와 하이픈(`-`)이 카테고리 영문 Slug와 정확히 일치해야 데이터가 정상 바인딩됩니다.
{: .prompt-warning }

> **Liquid 태그 이스케이프 (`raw`)**  
> 마크다운 본문에 Liquid 코드를 예시로 작성할 때는 반드시 `{% raw %}`와 `{% endraw %}`로 감싸야 빌드 시 파싱 오류를 방지할 수 있습니다.
{: .prompt-info }

---

## 정리

지금까지 Jekyll Chirpy 테마의 `_data/` 시스템과 `_layouts/category.html` 템플릿을 확장하여 주제별 시리즈 허브를 구축하는 방법을 살펴보았습니다.

- **관심사 분리**: 템플릿 코드 수정 없이 YAML 데이터만 추가하여 새 카테고리 배너 관리
- **풍부한 표현력**: `markdownify` 필터를 활용한 다채로운 서식 지원
- **사용자 경험 향상**: 시리즈물의 순차적 학습을 돕는 오름차순 정렬 적용

연재형 콘텐츠를 자주 다루신다면 카테고리 허브화를 통해 방문자의 탐색 만족도를 높여보시길 권장합니다. 스타일시트는 [Chirpy 목차 커스터마이징 글](/posts/chirpy-toc-always-open/)에서 다룬 공식 확장 파일 `assets/css/jekyll-theme-chirpy.scss`에 함께 모아 두면 테마 업그레이드 관리가 수월합니다.

### 적용 확인 체크리스트

- [ ] `_data/tags/` 아래에 카테고리 키와 일치하는 YAML 메타데이터 파일 배치 완료
- [ ] `_layouts/category.html` 오버라이드 후 메타데이터가 없는 카테고리에서 기본 레이아웃 폴백 확인
- [ ] 배너 이미지와 설명 박스 반응형 스타일이 모바일 폭에서도 깨지지 않는지 확인
- [ ] `bundle exec jekyll serve`로 배너 적용 카테고리와 일반 카테고리 양쪽 렌더링 확인

### 참고 자료

{% linkpreview "https://jekyllrb.com/docs/datafiles/" %}
{% linkpreview "https://jekyllrb.com/docs/liquid/filters/" %}
{% linkpreview "https://github.com/cotes2020/jekyll-theme-chirpy" %}
